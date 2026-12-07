# MergeASR Token-Merging (TM) Engine RTL

This directory contains the standalone, synthesizable SystemVerilog RTL for the
**MergeASR Token-Merging (TM) Engine**, verified on a **Xilinx Alveo U55C** FPGA
at **130 MHz** (133 MHz timing-closed, WNS `+0.003 ns`, WHS `+0.009 ns`) alongside
an OpenTPU compute core.

## Module Hierarchy

| File | Top Module | Role |
| --- | --- | --- |
| `dot_product_unit.sv` | `paper_dot_product_unit` | 4-lane signed INT4 dot-product unit (16 active cycles per 64-dim Key; computes Key-center dot products and squared norms). |
| `anchor_key_buffer_pingpong.sv` | `paper_anchor_key_buffer_pingpong` | Ping-pong buffer allowing current-Key readback while streaming in the next Key. |
| `anchor_compare_engine.sv` | `paper_anchor_compare_engine` | Dual-DPU similarity engine comparing an incoming Key against both active cache centers in parallel, followed by squared-norm update. |
| `anchor_mru_cache.sv` | `paper_anchor_mru_cache` | 2-entry MRU active cache storing `(first_key, center_key, group_id, count)` with anchor-half center updates `(first_key + current_key) >>> 1` (max group length 255). |
| `cluster_member_count_sram.sv` | `paper_cluster_member_count_sram` | Single-port 2,048 × 8-bit group member counter SRAM. |
| `anchor_compare_mru.sv` | `paper_anchor_compare_mru` | Standalone online matcher top (`T <= 1500`, 64-dim signed Q4 Keys, Q0.16 squared cosine threshold). |
| `merge_rep_queue.sv` | `paper_merge_rep_queue` | Countdown scanner selecting the later temporal-middle representative (`(size >> 1) + 1`, 1-based) per group. |
| `representative_selector.sv` | `tm_representative_selector` | Representative selector top owning the 2,048 × 11-bit token-to-group SRAM. |
| `index_engine.sv` | `tm_index_engine` | Core plug-and-play engine: streams 4-lane INT4 Keys in and emits `M` (representative count) plus three `uint32` index tables (`representatives`, `assignments`, `reloads`). |
| `hbm_index_engine.sv` | `tm_hbm_index_engine` | Dual 512-bit AXI4 write wrapper mapping index tables into shared HBM buffers (used in our U55C + OpenTPU prototype). |
| `q4_key_reader.sv` | `tm_q4_key_reader` | Dual-HBM 512-bit AXI4 reader unpacking 64-dim INT4 Keys (32 B/Key) into the 4-lane matcher stream. |
| `include/paper_cluster_global_defs.svh` | — | Shared bitwidth and global parameter definitions. |

## Plug-and-Play Interface Summary

To attach the TM Engine to your own NPU/TPU accelerator:

1. **Direct Streaming Attachment (`tm_index_engine`):**
   - Assert `start_valid_i && start_ready_o` once per layer with `token_count` ($0 \le T \le 1500$), `threshold_sq_q0_16` ($\lfloor \tau^2 \cdot 2^{16} \rfloor$), and logical base addresses for the three output tables.
   - Stream each 64-dim Q4 Key over 16 cycles (4 signed INT4 elements per beat).
   - Consume the emitted index words (`representatives[0..M-1]`, `assignments[0..T-1]`, `reloads[0..T-1]`) and read `group_count_o = M` on `done_valid_o`.
2. **Shared-Memory / HBM Attachment (`tm_hbm_index_engine` + `tm_q4_key_reader`):**
   - Connect the two 512-bit AXI4 ports to the same shared HBM/DRAM buffers used by your compute core (e.g., OpenTPU), plus a thin AXI-Lite control wrapper to expose `AP_START`, layer parameters, and `RESULT` (`M`).

A flat compile filelist is provided in `tm_engine.f`.
