# MergeASR Algorithm & Whisper-Medium Offline Runner

This folder provides a clean, standalone PyTorch implementation of MergeASR that
attaches directly onto official [`openai-whisper`](https://github.com/openai/whisper)
for **offline Whisper-Medium** inference — using the exact 24-layer thresholds from
our Alveo U55C FPGA prototype.

## Files

- `mergeasr_core.py`: Core Q4 prefix-16 quantization, 2-entry MRU Anchor-Half
  online token matching, and temporal-middle representative selection.
- `thresholds.py`: Whisper-Medium 24-layer encoder thresholds (`0.9100–0.9479`)
  and decoder cross-KV threshold (`0.9270`), plus FPGA `Q0.16` register helper.
- `whisper_patch.py`: Runtime patch attaching MergeASR onto standard
  `openai-whisper` (`off`, `mlp`, `mergeasr`, `full`).
- `run_whisper_medium.py`: End-to-end **offline Whisper-Medium** CLI.
- `test_core.py`: Self-contained unit tests (no Whisper checkpoint download required).
- `print_fpga_thresholds.py`: Print or export (`--json`) Whisper-Medium encoder/decoder
  thresholds and their FPGA `Q0.16` register values.

## Usage

```bash
pip install -r algorithm/requirements.txt

# 1. Core algorithm unit tests (CPU, no model download)
python algorithm/test_core.py

# 2. Run offline Whisper-Medium on the bundled sample audio
#    comparing Original (off) vs. Enc MLP-only (mlp) vs. MergeASR (mergeasr) vs. Full (full)
python algorithm/run_whisper_medium.py --merge-mode compare

# 3. Run on your own 16 kHz audio file (with optional local checkpoint)
python algorithm/run_whisper_medium.py \
  --audio path/to/audio.wav \
  --model-path medium \
  --merge-mode mergeasr

# 4. Print or export Whisper-Medium thresholds as FPGA Q0.16 register values
python algorithm/print_fpga_thresholds.py
python algorithm/print_fpga_thresholds.py --json
```
