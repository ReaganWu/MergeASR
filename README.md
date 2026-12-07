<div align="center">

# MergeASR

### Efficient Automatic Speech Recognition with Lightweight Cache-Based Token Merging

[![arXiv](https://img.shields.io/badge/arXiv-2611.39333-b31b1b.svg)](https://arxiv.org/abs/2611.39333)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[Live FPGA Demos](#live-fpga-demos) · [FPGA Implementation](#fpga-implementation) · [Hardware Integration](#hardware-integration) · [Quick Start](#quick-start) · [Citation](#citation)

</div>

<br>

This repository accompanies our paper **MergeASR: Efficient Automatic Speech Recognition with Lightweight Cache-Based Token Merging** ([arXiv:2611.39333](https://arxiv.org/abs/2611.39333), currently under peer review). It releases the standalone offline Whisper-Medium algorithm and layer-wise thresholds ([`algorithm/`](algorithm/)), the synthesizable Token-Merging Engine RTL ([`rtl/`](rtl/)), and an on-board Xilinx Alveo U55C FPGA demonstration ([`assets/`](assets/)).

> [!NOTE]
> The Alveo U55C FPGA design (130 MHz) is a compact prototype built around a single-slice OpenTPU core (266 GOPS INT8 peak) to validate functional correctness, low hardware overhead, and plug-and-play integration of the TM Engine RTL. End-to-end ASIC speedup, area, and energy results in the paper are evaluated on the full-scale 28 nm architecture (1 GHz, 8.2 TOPS INT8).

## Live FPGA Demos

On-board measured replays (1× real-time) on a **Xilinx Alveo U55C** (130 MHz) running end-to-end **Whisper-Medium** transcription, comparing dense execution against MergeASR full token merging (Encoder Self-Attention + Encoder MLP + Decoder Cross-KV) with identical transcripts.

| Demo | Utterance | Original (Dense) | MergeASR (Full) | Measured Improvement | Transcript |
| --- | --- | ---: | ---: | ---: | :---: |
| Demo 1 | Coastal Dispatch (10 tokens) | 15.39 s | 4.24 s | −72.5% latency · −73.5% est. energy | Exact match |
| Demo 2 | David's Task (29 tokens) | 16.99 s | 7.82 s | −54.0% latency · −54.6% est. energy | Exact match |

<p align="center">
  <img src="assets/mergeasr_u55c_demo.gif" alt="MergeASR Alveo U55C Demo — Coastal Dispatch" width="96%">
  <br>
  <em>Demo 1 (Coastal Dispatch): 15.39 s → 4.24 s (−72.5% latency) with exact transcript match.</em>
</p>

<p align="center">
  <img src="assets/mergeasr_u55c_demo_task2.gif" alt="MergeASR Alveo U55C Demo — David's Task" width="96%">
  <br>
  <em>Demo 2 (David's Task): 16.99 s → 7.82 s (−54.0% latency, −54.6% estimated board energy) with exact transcript match.</em>
</p>

## FPGA Implementation

<p align="center">
  <img src="assets/u55c_fpga_layout.png" alt="MergeASR Alveo U55C Routed FPGA Layout" width="96%">
  <br>
  <em>Post-implementation Vivado layout on Xilinx Alveo U55C (130 MHz on-board, 133 MHz timing-closed; WNS +0.003 ns, WHS +0.009 ns). The standalone MergeASR TM Engine (magenta, SLR0) uses 1.42% of user LUTs and 0.22% of user DSPs alongside the OpenTPU compute core (cyan).</em>
</p>

### Post-Implementation Resource Breakdown

Despite cutting end-to-end Whisper-Medium latency by **54.0%–72.5%** with exact transcript match, the standalone **MergeASR TM Engine** adds negligible hardware overhead: only **1.42% of user LUTs**, **1.98% of FFs**, **0.22% of DSPs** (just 3 DSP48E2 slices), **0.34% of BRAMs** (1.5 BRAM36 blocks), and **0 URAM** — under **0.25%** of total Alveo U55C device resources across every category. Its compact footprint sits cleanly inside SLR0 right next to HBM with timing closure at 133 MHz, demonstrating that cache-based token merging can be bolted onto existing NPU/TPU accelerators at virtually zero area cost.

| Module / Region | LUTs (% User / % Device) | FFs (% User / % Device) | DSP48E2 (% User / % Device) | BRAM36* (% User / % Device) | URAM |
| --- | ---: | ---: | ---: | ---: | ---: |
| **MergeASR TM Engine** | **3,196** (1.42% / 0.25%) | **4,170** (1.98% / 0.16%) | **3** (0.22% / 0.03%) | **1.5** (0.34% / 0.07%) | **0** |
| OpenTPU Compute Core | 190,464 (84.90% / 14.61%) | 155,074 (73.63% / 5.95%) | 1,381 (99.78% / 15.30%) | 434.0 (99.20% / 21.53%) | 0 |
| HBM Interconnect & Misc User Logic | 30,679 (13.68% / 2.35%) | 51,359 (24.39% / 1.97%) | 0 (0.00% / 0.00%) | 2.0 (0.46% / 0.10%) | 0 |
| **Total User Region** | **224,339** (100% / 17.21%) | **210,603** (100% / 8.08%) | **1,384** (100% / 15.34%) | **437.5** (100% / 21.70%) | **0** |
| Full Device (incl. Static Shell) | 332,228 (— / 25.48%) | 346,719 (— / 13.30%) | 1,388 (— / 15.38%) | 633.5 (— / 31.42%) | 0 |
| *Alveo U55C Capacity* | *1,303,680* | *2,607,360* | *9,024* | *2,016* | *960* |

<sub>*BRAM36 equivalent blocks (BRAM18 counted as 0.5).</sub>

<details>
<summary><strong>Prototype Hardware Configuration</strong></summary>

<br>

| Component | Parameter | Specification |
| --- | --- | --- |
| FPGA Platform | Device & Clock | Xilinx Alveo U55C (`xcu55c-fsvh2892-2L-e`) · 133 MHz target / 130 MHz on-board (WNS +0.003 ns, WHS +0.009 ns) |
| MergeASR TM Engine | Compute Units | 2 parallel INT4 dot-product units (4 lanes/DPU, 16 active cycles per 64-dim Q4 Key) |
| MergeASR TM Engine | Matching & Cache | 2-entry MRU cache · Anchor-Half center update · temporal-middle representative · up to 1,500 tokens/layer, max group size 255 |
| MergeASR TM Engine | Memory & Control | Dual 512-bit AXI4 HBM ports (`HBM[0:3]`, `HBM[4:7]`) + AXI-Lite control (squared threshold in Q0.16) |
| OpenTPU Compute Core | Compute Array | Single-slice core (MXU 128×8, VPU 16 lanes, 512 KiB TMEM, 266.24 GOPS INT8 peak at 130 MHz) |

</details>

## Hardware Integration

The standalone TM Engine RTL ([`rtl/`](rtl/)) is decoupled from the matrix compute array and supports two integration modes:

- **On-Chip Streaming (`tm_index_engine`) — Paper Architecture:** Directly streams 64-dimensional signed INT4 head-averaged Keys into the matcher (4 elements/cycle) and emits compact representative and assignment index tables to on-chip SRAM without off-chip memory round-trips.
- **Shared-HBM Wrapper (`tm_hbm_index_engine` + `tm_q4_key_reader`) — FPGA Prototype:** Wraps the same `tm_index_engine` core with dual 512-bit AXI4 adapters to exchange quantized Keys and index tables through shared HBM, enabling non-invasive plug-and-play attachment to an unmodified OpenTPU core.

See [`rtl/README.md`](rtl/README.md) for the module hierarchy and interface protocol. *(The pre-built Alveo U55C FPGA demo bitstream is available upon reasonable request.)*

## Quick Start

Our offline **Whisper-Medium** runner attaches directly onto official [`openai-whisper`](https://github.com/openai/whisper) using the exact 24-layer encoder thresholds (0.9100–0.9479) and decoder cross-KV threshold (0.9270) deployed in the U55C prototype (see [`algorithm/thresholds.py`](algorithm/thresholds.py)).

```bash
pip install -r algorithm/requirements.txt

# 1. Run core algorithm & threshold unit tests (CPU, no checkpoint download required)
python algorithm/test_core.py

# 2. Run offline Whisper-Medium on the bundled LibriSpeech clip
#    Compares Original (off), Enc MLP-only (mlp), MergeASR (mergeasr), and Full (full)
python algorithm/run_whisper_medium.py --merge-mode compare
```

See [`algorithm/README.md`](algorithm/README.md) for running on custom audio files or local `medium.pt` checkpoints.

<details>
<summary><strong>Repository Structure</strong></summary>

```text
.
├── README.md
├── LICENSE
├── assets/
│   ├── mergeasr_u55c_demo.gif        # Measured Alveo U55C demo 1 (Coastal Dispatch)
│   ├── mergeasr_u55c_demo_task2.gif  # Measured Alveo U55C demo 2 (David's Task)
│   ├── u55c_fpga_layout.png          # Post-implementation U55C routed floorplan
│   └── sample_librispeech.flac       # Public-domain 6.0 s clip for offline Whisper-Medium
├── algorithm/
│   ├── README.md
│   ├── requirements.txt
│   ├── mergeasr_core.py              # Standalone Q4 + 2-entry MRU Anchor-Half matching
│   ├── thresholds.py                 # Whisper-Medium 24-layer thresholds (0.9100–0.9479 / 0.9270)
│   ├── whisper_patch.py              # Runtime attachment onto official openai-whisper
│   ├── run_whisper_medium.py         # End-to-end offline Whisper-Medium runner
│   └── test_core.py                  # Core algorithm & threshold unit tests
└── rtl/
    ├── README.md                     # Module hierarchy & integration guide
    ├── tm_engine.f                   # Flat RTL compile filelist
    ├── include/
    │   └── paper_cluster_global_defs.svh
    └── *.sv                          # 11 standalone synthesizable SystemVerilog modules
```

</details>

## Citation

If you find MergeASR useful in your research, please cite our preprint ([arXiv:2611.39333](https://arxiv.org/abs/2611.39333)). This work is currently under peer review, and the citation below will be updated upon publication.

```bibtex
@article{ou2026mergeasr,
  title   = {MergeASR: Efficient Automatic Speech Recognition with Lightweight Cache-Based Token Merging},
  author  = {Ou, Wenhui and Zheng, Qiawei and Dong, Pingcheng and Wu, Zhuoyu and Wu, Dongjun and Wu, Yijian and To, Yu Sen and Wang, Zheng and Yue, C. Patrick},
  journal = {arXiv preprint arXiv:2611.39333},
  year    = {2026},
  url     = {https://arxiv.org/abs/2611.39333}
}
```
