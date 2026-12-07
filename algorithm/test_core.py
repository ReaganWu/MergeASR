"""Self-contained unit tests and minimal Whisper-Medium-shaped demo for MergeASR."""
from __future__ import annotations

import torch
import torch.nn as nn

from mergeasr_core import (
    apply_token_merging,
    assign_anchor_half_cache,
    quantize_prefix_scalar_q4,
    route_acoustic_tokens,
)
from thresholds import (
    WHISPER_MEDIUM_DECODER_THRESHOLD,
    WHISPER_MEDIUM_ENCODER_THRESHOLDS,
    threshold_to_fpga_q0_16,
)


def test_identical_tokens_collapse() -> None:
    rows = torch.tensor([[3, -5, 2, 7]] * 6, dtype=torch.int8)
    res = assign_anchor_half_cache(rows, cosine_threshold=0.95, cache_size=2)
    assert res.representative_count == 1
    assert res.assignments == [0] * 6
    # Even count 6 -> later temporal middle is 0-indexed 6 // 2 = 3.
    assert res.representative_indices == [3]


def test_two_entry_mru_alternating_pattern() -> None:
    a = [7, 0, 0, 0]
    b = [0, 7, 0, 0]
    rows = torch.tensor([a, b, a, b, a], dtype=torch.int8)
    res = assign_anchor_half_cache(rows, cosine_threshold=0.95, cache_size=2)
    assert res.representative_count == 2
    assert res.assignments == [0, 1, 0, 1, 0]
    # Group 0 members [0, 2, 4] -> middle index 2; Group 1 members [1, 3] -> later middle 3.
    assert res.representative_indices == [2, 3]
    assert res.cache_hits == 3


def test_prefix_q4_outlier_robustness() -> None:
    torch.manual_seed(0)
    rows = torch.randn(32, 64)
    rows[0, 0] = 500.0  # Single-channel outlier should be ignored by second-channel absmax.
    q4, scale = quantize_prefix_scalar_q4(rows, prefix_tokens=16)
    assert q4.dtype == torch.int8
    assert int(q4.min()) >= -7 and int(q4.max()) <= 7
    assert scale < 10.0


def test_whisper_medium_layer_demo() -> None:
    """Run a realistic Whisper-Medium encoder MLP gather/scatter pass (T=1500, D=1024)."""
    torch.manual_seed(42)
    t_len, d_model, n_head = 1500, 1024, 16
    # Build piecewise-smooth acoustic Keys mimicking locally correlated speech + silence spans.
    keys = torch.zeros(1, t_len, d_model)
    cur = torch.randn(d_model)
    for t in range(t_len):
        if t % 8 == 0:
            cur = torch.randn(d_model)
        keys[0, t] = cur + 0.08 * torch.randn(d_model)

    routing = route_acoustic_tokens(keys, n_head=n_head, cosine_threshold=0.93, cache_size=2)
    assert routing.token_count == t_len
    assert routing.representative_count < t_len

    mlp = nn.Sequential(nn.Linear(d_model, 4 * d_model), nn.GELU(), nn.Linear(4 * d_model, d_model))
    x = torch.randn(1, t_len, d_model)
    with torch.no_grad():
        out = apply_token_merging(x, mlp, routing.representative_indices, routing.assignments)
    assert out.shape == (1, t_len, d_model)
    assert torch.isfinite(out).all()
    print(
        f"[demo] Whisper-Medium synthetic layer (T={t_len}): "
        f"M={routing.representative_count} representatives "
        f"({100.0 * routing.merging_ratio:.2f}% merged), "
        f"cache_hits={routing.cache_hits}/{routing.cache_probes} probes"
    )


def test_whisper_medium_thresholds() -> None:
    assert len(WHISPER_MEDIUM_ENCODER_THRESHOLDS) == 24
    assert min(WHISPER_MEDIUM_ENCODER_THRESHOLDS.values()) == 0.9100
    assert max(WHISPER_MEDIUM_ENCODER_THRESHOLDS.values()) == 0.9479
    assert WHISPER_MEDIUM_DECODER_THRESHOLD == 0.9270
    q16 = threshold_to_fpga_q0_16(WHISPER_MEDIUM_ENCODER_THRESHOLDS[0])
    assert q16 == int(round((0.9100 ** 2) * 65536.0))


if __name__ == "__main__":
    test_identical_tokens_collapse()
    test_two_entry_mru_alternating_pattern()
    test_prefix_q4_outlier_robustness()
    test_whisper_medium_thresholds()
    test_whisper_medium_layer_demo()
    print("All MergeASR core algorithm checks passed.")
