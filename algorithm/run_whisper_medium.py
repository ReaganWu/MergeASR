"""Run offline Whisper-Medium transcription with MergeASR.

Attaches directly onto official `openai-whisper` (no forked Whisper required),
using the exact 24-layer Whisper-Medium thresholds from our Alveo U55C FPGA demo.

Examples:
  # Compare Dense vs. MLP-only vs. MergeASR (MLP+Dec) vs. Full (SA+MLP+Dec)
  python algorithm/run_whisper_medium.py --merge-mode compare

  # Single run with a local Whisper-Medium checkpoint
  python algorithm/run_whisper_medium.py --model-path /path/to/medium.pt --merge-mode mergeasr
"""
from __future__ import annotations

import argparse
from pathlib import Path
import time

import numpy as np
import soundfile as sf
import torch
import whisper
from whisper.audio import SAMPLE_RATE

from thresholds import WHISPER_MEDIUM_DECODER_THRESHOLD, WHISPER_MEDIUM_ENCODER_THRESHOLDS
from whisper_patch import VALID_MODES, attach_mergeasr, set_mergeasr_mode

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_AUDIO = REPO_ROOT / "assets" / "sample_librispeech.flac"


def load_audio_16k(path: Path) -> np.ndarray:
    try:
        audio, sr = sf.read(str(path), dtype="float32")
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if sr == SAMPLE_RATE:
            return np.ascontiguousarray(audio, dtype=np.float32)
    except Exception:
        pass
    return np.ascontiguousarray(whisper.load_audio(str(path)), dtype=np.float32)


def run_offline(model, audio: np.ndarray, language: str = "en") -> dict:
    cfg = model._mergeasr_cfg
    cfg["stats"].reset()

    t0 = time.perf_counter()
    with torch.inference_mode():
        result = model.transcribe(
            audio,
            language=language,
            task="transcribe",
            temperature=0.0,
            beam_size=None,
            best_of=None,
            fp16=(model.device.type == "cuda"),
            condition_on_previous_text=True,
            verbose=None,
        )
    elapsed = time.perf_counter() - t0
    stats = cfg["stats"]
    return {
        "merge_mode": cfg["mode"],
        "text": result["text"].strip(),
        "elapsed_sec": elapsed,
        "encoder_calls": stats.encoder_calls,
        "encoder_merging_pct": stats.encoder_merging_ratio_pct,
        "decoder_merging_pct": stats.decoder_merging_ratio_pct,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="MergeASR Whisper-Medium Offline Runner")
    parser.add_argument("--audio", type=Path, default=DEFAULT_AUDIO, help="Path to audio file (16 kHz WAV/FLAC, or any ffmpeg-readable audio)")
    parser.add_argument("--model-path", type=str, default="medium", help="'medium' or path to local medium.pt")
    parser.add_argument(
        "--merge-mode",
        choices=(*VALID_MODES, "compare"),
        default="compare",
        help="off | mlp | mergeasr (Enc MLP + Dec Cross-KV) | full (Enc SA + MLP + Dec Cross-KV) | compare",
    )
    parser.add_argument("--language", default="en")
    parser.add_argument("--device", default="auto", choices=("auto", "cuda", "cpu"))
    args = parser.parse_args()

    device = (
        "cuda"
        if (args.device == "auto" and torch.cuda.is_available())
        else ("cpu" if args.device == "auto" else args.device)
    )
    audio = load_audio_16k(args.audio)
    dur = len(audio) / SAMPLE_RATE
    print(f"Audio: {args.audio} ({dur:.2f} s) | Device: {device} | Model: {args.model_path}")

    model = whisper.load_model(args.model_path, device=device)
    model.eval()
    attach_mergeasr(
        model,
        mode="off",
        encoder_thresholds=WHISPER_MEDIUM_ENCODER_THRESHOLDS,
        decoder_threshold=WHISPER_MEDIUM_DECODER_THRESHOLD,
        cache_size=2,
    )

    merge_modes = ("off", "mlp", "mergeasr", "full") if args.merge_mode == "compare" else (args.merge_mode,)
    for mm in merge_modes:
        set_mergeasr_mode(model, mm)
        res = run_offline(model, audio, language=args.language)
        print(
            f"[offline | {mm:8s}] EncMerge={res['encoder_merging_pct']:5.2f}% | "
            f"DecMerge={res['decoder_merging_pct']:5.2f}% | Time={res['elapsed_sec']:5.2f}s"
        )
        print(f"  Transcript: {res['text']}")


if __name__ == "__main__":
    main()
