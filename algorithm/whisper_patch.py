"""Runtime attachment of MergeASR onto an upstream `openai-whisper` Whisper-Medium model.

Supports four offline execution modes without requiring a forked Whisper codebase:
  - `off`      : Dense Original Whisper baseline
  - `mlp`      : Encoder MLP token merging only (per-layer matching)
  - `mergeasr` : Paper default — Encoder MLP (per-layer) + Decoder Cross-KV (first-layer reuse)
  - `full`     : Full token merging — Encoder SA + Encoder MLP (shared per-layer) + Decoder Cross-KV
"""
from __future__ import annotations

from dataclasses import dataclass, field
from types import MethodType
from typing import Dict, Optional

import torch
import torch.nn.functional as F

from mergeasr_core import route_acoustic_tokens
from thresholds import WHISPER_MEDIUM_DECODER_THRESHOLD, WHISPER_MEDIUM_ENCODER_THRESHOLDS

VALID_MODES = ("off", "mlp", "mergeasr", "full")


@dataclass
class MergeASRStats:
    encoder_calls: int = 0
    encoder_total_rows: int = 0
    encoder_total_reps: int = 0
    encoder_layer_rows: Dict[int, int] = field(default_factory=dict)
    encoder_layer_reps: Dict[int, int] = field(default_factory=dict)
    decoder_prefill_calls: int = 0
    decoder_total_rows: int = 0
    decoder_total_reps: int = 0

    def reset(self) -> None:
        self.encoder_calls = 0
        self.encoder_total_rows = 0
        self.encoder_total_reps = 0
        self.encoder_layer_rows.clear()
        self.encoder_layer_reps.clear()
        self.decoder_prefill_calls = 0
        self.decoder_total_rows = 0
        self.decoder_total_reps = 0

    def record_encoder_layer(self, layer_id: int, rows: int, reps: int) -> None:
        if layer_id == 0:
            self.encoder_calls += 1
        self.encoder_total_rows += rows
        self.encoder_total_reps += reps
        self.encoder_layer_rows[layer_id] = self.encoder_layer_rows.get(layer_id, 0) + rows
        self.encoder_layer_reps[layer_id] = self.encoder_layer_reps.get(layer_id, 0) + reps

    def record_decoder_prefill(self, rows: int, reps: int) -> None:
        self.decoder_prefill_calls += 1
        self.decoder_total_rows += rows
        self.decoder_total_reps += reps

    @property
    def encoder_merging_ratio_pct(self) -> float:
        if self.encoder_total_rows == 0:
            return 0.0
        return 100.0 * (1.0 - self.encoder_total_reps / self.encoder_total_rows)

    @property
    def decoder_merging_ratio_pct(self) -> float:
        if self.decoder_total_rows == 0:
            return 0.0
        return 100.0 * (1.0 - self.decoder_total_reps / self.decoder_total_rows)


def _representative_self_attention(attn_mod, q, k, v, cluster_sizes):
    b, m, d = q.shape
    n_head = attn_mod.n_head
    head_dim = d // n_head
    qh = q.reshape(b, m, n_head, head_dim).transpose(1, 2)
    kh = k.reshape(b, m, n_head, head_dim).transpose(1, 2)
    vh = v.reshape(b, m, n_head, head_dim).transpose(1, 2)
    bias = cluster_sizes.to(q.dtype).clamp_min(1).log().reshape(1, 1, 1, m)
    out = F.scaled_dot_product_attention(
        qh, kh, vh, attn_mask=bias, dropout_p=0.0, scale=head_dim ** -0.5
    )
    return out.transpose(1, 2).reshape(b, m, d)


def _folded_cross_attention(attn_mod, q, k_rep, v_rep, cluster_sizes):
    b, q_len, d = q.shape
    n_head = attn_mod.n_head
    head_dim = d // n_head
    scale = head_dim ** -0.25
    qh = q.reshape(b, q_len, n_head, head_dim).permute(0, 2, 1, 3) * scale
    kh = k_rep.reshape(b, k_rep.shape[1], n_head, head_dim).permute(0, 2, 3, 1) * scale
    vh = v_rep.reshape(b, v_rep.shape[1], n_head, head_dim).permute(0, 2, 1, 3)
    qk = qh @ kh  # [B, H, Q, M]
    bias = cluster_sizes.to(qk.dtype).clamp_min(1).log().reshape(1, 1, 1, -1)
    w = F.softmax((qk + bias).float(), dim=-1).to(qk.dtype)
    wv = (w @ vh).permute(0, 2, 1, 3).reshape(b, q_len, d)
    return wv


def _patched_encoder_block_forward(block, x, xa=None, mask=None, kv_cache=None):
    cfg = block._mergeasr_cfg
    mode = cfg["mode"]
    stats: MergeASRStats = cfg["stats"]
    layer_id: int = block._mergeasr_layer_id
    t_len = int(x.shape[1])

    if mode == "off" or x.shape[0] != 1:
        out = block._mergeasr_orig_forward(x, xa=xa, mask=mask, kv_cache=kv_cache)
        if x.shape[0] == 1:
            stats.record_encoder_layer(layer_id, t_len, t_len)
        return out

    a = block.attn
    z = block.attn_ln(x)
    k = a.key(z)
    tau = float(cfg["encoder_thresholds"][layer_id])
    route = route_acoustic_tokens(k, n_head=a.n_head, cosine_threshold=tau, cache_size=cfg["cache_size"])
    m = route.representative_count
    rep_idx = torch.tensor(route.representative_indices, device=x.device, dtype=torch.long)
    assign_idx = torch.tensor(route.assignments, device=x.device, dtype=torch.long)
    stats.record_encoder_layer(layer_id, t_len, m)

    if mode == "full" and m < t_len:
        compact_z = z.index_select(1, rep_idx)
        q = a.query(compact_z)
        v = a.value(compact_z)
        k_rep = k.index_select(1, rep_idx)
        sizes = torch.bincount(assign_idx, minlength=m)
        attn_out = a.out(_representative_self_attention(a, q, k_rep, v, sizes))
        y = x + attn_out.index_select(1, assign_idx)
    else:
        q = a.query(z)
        v = a.value(z)
        wv, _ = a.qkv_attention(q, k, v, mask)
        y = x + a.out(wv)

    mlp_in = block.mlp_ln(y)
    mlp_compact = block.mlp(mlp_in.index_select(1, rep_idx))
    return y + mlp_compact.index_select(1, assign_idx)


def _patched_decoder_cross_attn_forward(attn, x, xa=None, mask=None, kv_cache=None):
    cfg = attn._mergeasr_cfg
    mode = cfg["mode"]
    stats: MergeASRStats = cfg["stats"]
    layer_id: int = attn._mergeasr_layer_id

    if xa is None:
        return attn._mergeasr_orig_forward(x, xa=xa, mask=mask, kv_cache=kv_cache)

    use_dec_merge = mode in ("mergeasr", "full") and xa.shape[0] == 1
    if not use_dec_merge:
        if kv_cache is None or attn.key not in kv_cache:
            if layer_id == 0 and xa.shape[0] == 1:
                stats.record_decoder_prefill(int(xa.shape[1]), int(xa.shape[1]))
        return attn._mergeasr_orig_forward(x, xa=xa, mask=mask, kv_cache=kv_cache)

    # Decoder Cross-KV merging with first-layer matching reuse.
    q = attn.query(x)
    fold_key = f"_mergeasr_dec_fold_{layer_id}"
    shared_key = "_mergeasr_dec_layer0_route"
    cached_fold = kv_cache.get(fold_key) if kv_cache is not None else None

    if cached_fold is not None and attn.key in kv_cache and attn.value in kv_cache:
        k_rep = kv_cache[attn.key]
        v_rep = kv_cache[attn.value]
        folding = cached_fold
    else:
        shared = kv_cache.get(shared_key) if kv_cache is not None else None
        if shared is None:
            k_full = attn.key(xa)
            route = route_acoustic_tokens(
                k_full,
                n_head=attn.n_head,
                cosine_threshold=float(cfg["decoder_threshold"]),
                cache_size=cfg["cache_size"],
            )
            rep_idx = torch.tensor(route.representative_indices, device=xa.device, dtype=torch.long)
            assign_idx = torch.tensor(route.assignments, device=xa.device, dtype=torch.long)
            sizes = torch.bincount(assign_idx, minlength=route.representative_count)
            shared = {
                "rep_idx": rep_idx,
                "sizes": sizes,
                "rows": int(xa.shape[1]),
                "reps": int(route.representative_count),
            }
            if kv_cache is not None:
                kv_cache[shared_key] = shared
            stats.record_decoder_prefill(shared["rows"], shared["reps"])
            k_rep = k_full.index_select(1, rep_idx)
        else:
            rep_idx = shared["rep_idx"]
            k_rep = attn.key(xa.index_select(1, rep_idx))
        v_rep = attn.value(xa.index_select(1, rep_idx))
        folding = shared
        if kv_cache is not None:
            kv_cache[attn.key] = k_rep
            kv_cache[attn.value] = v_rep
            kv_cache[fold_key] = folding

    wv = _folded_cross_attention(attn, q, k_rep, v_rep, cluster_sizes=folding["sizes"])
    return attn.out(wv), None


def attach_mergeasr(
    model,
    mode: str = "mergeasr",
    encoder_thresholds: Optional[Dict[int, float]] = None,
    decoder_threshold: float = WHISPER_MEDIUM_DECODER_THRESHOLD,
    cache_size: int = 2,
) -> dict:
    """Attach MergeASR hooks to a loaded `openai-whisper` Whisper-Medium model."""
    if mode not in VALID_MODES:
        raise ValueError(f"mode must be one of {VALID_MODES}, got {mode!r}")
    n_enc = len(model.encoder.blocks)
    thresholds = dict(encoder_thresholds or WHISPER_MEDIUM_ENCODER_THRESHOLDS)
    if mode != "off" and len(thresholds) < n_enc:
        raise ValueError(
            f"Provided {len(thresholds)} encoder thresholds, but model has {n_enc} encoder layers. "
            "Default preset targets Whisper-Medium (24 layers)."
        )

    cfg = {
        "mode": mode,
        "encoder_thresholds": thresholds,
        "decoder_threshold": float(decoder_threshold),
        "cache_size": int(cache_size),
        "stats": MergeASRStats(),
    }
    model._mergeasr_cfg = cfg

    for i, block in enumerate(model.encoder.blocks):
        if not hasattr(block, "_mergeasr_orig_forward"):
            block._mergeasr_orig_forward = block.forward
        block._mergeasr_layer_id = i
        block._mergeasr_cfg = cfg
        block.forward = MethodType(_patched_encoder_block_forward, block)

    for i, block in enumerate(model.decoder.blocks):
        ca = block.cross_attn
        if not hasattr(ca, "_mergeasr_orig_forward"):
            ca._mergeasr_orig_forward = ca.forward
        ca._mergeasr_layer_id = i
        ca._mergeasr_cfg = cfg
        ca.forward = MethodType(_patched_decoder_cross_attn_forward, ca)

    return cfg


def set_mergeasr_mode(model, mode: str) -> None:
    if mode not in VALID_MODES:
        raise ValueError(f"mode must be one of {VALID_MODES}, got {mode!r}")
    model._mergeasr_cfg["mode"] = mode
    model._mergeasr_cfg["stats"].reset()
