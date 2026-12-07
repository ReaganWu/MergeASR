"""Standalone reference implementation of MergeASR cache-based token merging.

Implements the exact core algorithm described in MergeASR:
  1. Head-averaged acoustic Key extraction (`head_mean_keys`)
  2. Prefix-16 second-channel-absmax scalar Q4 quantization (`quantize_prefix_scalar_q4`)
  3. Online 2-entry MRU cache matching with Anchor-Half center updates and
     temporal-middle representative selection (`assign_anchor_half_cache`)
  4. Gather-compute-scatter wrapper for Encoder MLP / Decoder Cross-KV sharing
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Callable, List, Sequence

import torch


@dataclass
class AnchorEntry:
    group_id: int
    first_key: List[float]
    center_key: List[float]
    center_norm_sq: float


@dataclass
class MergeRoutingResult:
    assignments: List[int]
    representative_indices: List[int]
    token_count: int
    representative_count: int
    merging_ratio: float
    cache_probes: int
    cache_hits: int
    q4_scale: float


def head_mean_keys(keys: torch.Tensor, n_head: int) -> torch.Tensor:
    """Average multi-head Keys across heads: [B, T, D] or [T, D] -> [T, D // n_head]."""
    if keys.ndim == 3:
        if keys.shape[0] != 1:
            raise ValueError(f"Expected batch size 1, got shape {tuple(keys.shape)}")
        keys = keys[0]
    if keys.ndim != 2:
        raise ValueError(f"Expected 2D/3D tensor, got shape {tuple(keys.shape)}")
    t_len, hidden = keys.shape
    if hidden % n_head != 0:
        raise ValueError(f"Hidden dim {hidden} is not divisible by n_head={n_head}")
    return keys.float().reshape(t_len, n_head, hidden // n_head).mean(dim=1)


def quantize_prefix_scalar_q4(
    rows: torch.Tensor,
    prefix_tokens: int = 16,
) -> tuple[torch.Tensor, float]:
    """Symmetric signed INT4 quantization using one prefix scalar scale.

    Derives a single scalar scale from the second-largest channel absmax across
    the first `prefix_tokens` rows (eliminating single-channel outliers while
    enabling streaming online quantization).
    """
    work = rows.detach().float().cpu()
    if work.ndim != 2 or work.shape[1] < 2:
        raise ValueError(f"Expected [T, C>=2] rows, got {tuple(work.shape)}")
    qmax = 7.0  # signed 4-bit range [-7, 7]
    prefix = min(int(prefix_tokens), int(work.shape[0]))
    channel_absmax = work[:prefix].abs().amax(dim=0)
    second_absmax = torch.topk(channel_absmax, k=2, largest=True, sorted=True).values[1]
    raw_scale = second_absmax / qmax
    scale = float(raw_scale.item()) if float(raw_scale.item()) > 0.0 else 1.0
    q4 = torch.round(work / scale).clamp(-qmax, qmax).to(dtype=torch.int8)
    return q4, scale


def assign_anchor_half_cache(
    q4_rows: torch.Tensor,
    cosine_threshold: float,
    cache_size: int = 2,
    q4_scale: float = 1.0,
) -> MergeRoutingResult:
    """Online 2-entry MRU cache token matching with Anchor-Half center updates.

    Matches each incoming token sequentially against up to `cache_size` recently
    used candidate centers using exact squared-cosine comparisons:
        dot(k, c) > 0  and  dot(k, c)^2 >= threshold^2 * ||k||^2 * ||c||^2
    On a hit, updates the cached center via `0.5 * (first_key + current_key)`
    and promotes the entry to MRU position. After scanning all tokens, selects
    the later temporal-middle member (`count // 2`, 0-indexed) as each group's
    representative.
    """
    if q4_rows.ndim != 2 or q4_rows.dtype != torch.int8:
        raise ValueError(f"Expected int8 [T, C] tensor, got {q4_rows.dtype} {tuple(q4_rows.shape)}")
    if cache_size < 1:
        raise ValueError("cache_size must be >= 1")

    rows_list: List[List[float]] = q4_rows.detach().cpu().to(torch.float32).tolist()
    n_tokens = len(rows_list)
    dim = len(rows_list[0]) if n_tokens else 0
    threshold_sq = float(cosine_threshold) * float(cosine_threshold)
    row_norms_sq = [sum(v * v for v in row) for row in rows_list]

    assignments = [-1] * n_tokens
    rep_indices: List[int] = []
    cache: List[AnchorEntry] = []
    probes = 0
    hits = 0

    for idx, row in enumerate(rows_list):
        rn = row_norms_sq[idx]
        matched_pos = -1
        for pos, entry in enumerate(cache):
            probes += 1
            dot = sum(a * b for a, b in zip(row, entry.center_key))
            if dot > 0.0 and (dot * dot) >= threshold_sq * rn * entry.center_norm_sq:
                matched_pos = pos
                break

        if matched_pos < 0:
            gid = len(rep_indices)
            rep_indices.append(idx)
            assignments[idx] = gid
            entry = AnchorEntry(
                group_id=gid,
                first_key=list(row),
                center_key=list(row),
                center_norm_sq=rn,
            )
            cache.insert(0, entry)
            if len(cache) > cache_size:
                cache.pop()
        else:
            entry = cache.pop(matched_pos)
            updated = [0.5 * (entry.first_key[d] + row[d]) for d in range(dim)]
            entry.center_key = updated
            entry.center_norm_sq = sum(v * v for v in updated)
            assignments[idx] = entry.group_id
            cache.insert(0, entry)
            hits += 1

    # Select later temporal-middle representative per group (0-indexed: size // 2).
    n_groups = len(rep_indices)
    counts = [0] * n_groups
    for gid in assignments:
        counts[gid] += 1
    target_ord = [c // 2 for c in counts]
    seen = [0] * n_groups
    for idx, gid in enumerate(assignments):
        if seen[gid] == target_ord[gid]:
            rep_indices[gid] = idx
        seen[gid] += 1

    merging_ratio = (1.0 - n_groups / n_tokens) if n_tokens > 0 else 0.0
    return MergeRoutingResult(
        assignments=assignments,
        representative_indices=rep_indices,
        token_count=n_tokens,
        representative_count=n_groups,
        merging_ratio=merging_ratio,
        cache_probes=probes,
        cache_hits=hits,
        q4_scale=q4_scale,
    )


def route_acoustic_tokens(
    keys: torch.Tensor,
    n_head: int,
    cosine_threshold: float,
    cache_size: int = 2,
    prefix_tokens: int = 16,
) -> MergeRoutingResult:
    """End-to-end routing from multi-head Keys to representative indices & assignments."""
    hm = head_mean_keys(keys, n_head=n_head)
    q4, scale = quantize_prefix_scalar_q4(hm, prefix_tokens=prefix_tokens)
    return assign_anchor_half_cache(
        q4,
        cosine_threshold=cosine_threshold,
        cache_size=cache_size,
        q4_scale=scale,
    )


def apply_token_merging(
    x: torch.Tensor,
    module_fn: Callable[[torch.Tensor], torch.Tensor],
    representative_indices: Sequence[int],
    assignments: Sequence[int],
) -> torch.Tensor:
    """Gather M representatives -> apply `module_fn` -> scatter back to full T sequence."""
    rep_idx = torch.as_tensor(representative_indices, device=x.device, dtype=torch.long)
    assign_idx = torch.as_tensor(assignments, device=x.device, dtype=torch.long)
    seq_dim = 1 if x.ndim == 3 else 0
    compact = x.index_select(seq_dim, rep_idx)
    compact_out = module_fn(compact)
    return compact_out.index_select(seq_dim, assign_idx)
