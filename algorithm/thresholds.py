"""Whisper-Medium layer-wise thresholds used in the Alveo U55C FPGA demo and paper."""
from __future__ import annotations

from typing import Dict

# Per-layer encoder cosine similarity thresholds (24 layers, range 0.9100 - 0.9479).
# Matches the runtime threshold configuration in the Alveo U55C FPGA prototype.
WHISPER_MEDIUM_ENCODER_THRESHOLDS: Dict[int, float] = {
    0: 0.9100,
    1: 0.9148,
    2: 0.9196,
    3: 0.9277,
    4: 0.9363,
    5: 0.9387,
    6: 0.9397,
    7: 0.9429,
    8: 0.9468,
    9: 0.9479,
    10: 0.9474,
    11: 0.9446,
    12: 0.9399,
    13: 0.9384,
    14: 0.9408,
    15: 0.9414,
    16: 0.9388,
    17: 0.9368,
    18: 0.9364,
    19: 0.9360,
    20: 0.9360,
    21: 0.9360,
    22: 0.9355,
    23: 0.9350,
}

# Fixed decoder cross-attention K/V cosine threshold (reused from decoder layer 0).
WHISPER_MEDIUM_DECODER_THRESHOLD: float = 0.9270


def threshold_to_fpga_q0_16(cosine_threshold: float) -> int:
    """Convert a cosine similarity threshold to the FPGA TM-engine Q0.16 register value.

    The hardware comparator checks `dot^2 >= threshold_sq_q0_16 / 2^16 * ||k||^2 * ||c||^2`.
    """
    return min(65535, max(0, int(round((float(cosine_threshold) ** 2) * 65536.0))))
