"""Export Whisper-Medium cosine thresholds and FPGA Q0.16 register values."""
from __future__ import annotations

import argparse
import json
from typing import Any, Dict, List

try:
    from thresholds import (
        WHISPER_MEDIUM_DECODER_THRESHOLD,
        WHISPER_MEDIUM_ENCODER_THRESHOLDS,
        threshold_to_fpga_q0_16,
    )
except ImportError:
    from algorithm.thresholds import (
        WHISPER_MEDIUM_DECODER_THRESHOLD,
        WHISPER_MEDIUM_ENCODER_THRESHOLDS,
        threshold_to_fpga_q0_16,
    )


def build_threshold_table() -> Dict[str, Any]:
    encoder_entries: List[Dict[str, Any]] = []
    for layer in sorted(WHISPER_MEDIUM_ENCODER_THRESHOLDS):
        cosine = WHISPER_MEDIUM_ENCODER_THRESHOLDS[layer]
        q0_16 = threshold_to_fpga_q0_16(cosine)
        encoder_entries.append(
            {
                "layer": layer,
                "cosine_threshold": cosine,
                "fpga_q0_16": q0_16,
                "fpga_q0_16_hex": f"0x{q0_16:04X}",
            }
        )

    decoder_q0_16 = threshold_to_fpga_q0_16(WHISPER_MEDIUM_DECODER_THRESHOLD)
    decoder_entry: Dict[str, Any] = {
        "cosine_threshold": WHISPER_MEDIUM_DECODER_THRESHOLD,
        "fpga_q0_16": decoder_q0_16,
        "fpga_q0_16_hex": f"0x{decoder_q0_16:04X}",
    }

    return {
        "encoder": encoder_entries,
        "decoder": decoder_entry,
    }


def print_table(data: Dict[str, Any]) -> None:
    print(f"{'Layer':<9}  {'Cosine':>8}  {'Q0.16 (dec)':>11}  {'Q0.16 (hex)':>11}")
    print(f"{'-' * 9}  {'-' * 8}  {'-' * 11}  {'-' * 11}")
    for entry in data["encoder"]:
        print(
            f"enc_{entry['layer']:02d}     "
            f"{entry['cosine_threshold']:>8.4f}  "
            f"{entry['fpga_q0_16']:>11d}  "
            f"{entry['fpga_q0_16_hex']:>11}"
        )
    dec = data["decoder"]
    print(
        f"{'decoder':<9}  "
        f"{dec['cosine_threshold']:>8.4f}  "
        f"{dec['fpga_q0_16']:>11d}  "
        f"{dec['fpga_q0_16_hex']:>11}"
    )


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Print Whisper-Medium thresholds and FPGA Q0.16 register values."
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output thresholds in JSON format.",
    )
    args = parser.parse_args()

    data = build_threshold_table()
    if args.json:
        print(json.dumps(data, indent=2))
    else:
        print_table(data)


if __name__ == "__main__":
    main()
