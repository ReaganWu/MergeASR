`ifndef PAPER_CLUSTER_GLOBAL_DEFS_SVH
`define PAPER_CLUSTER_GLOBAL_DEFS_SVH

// Cluster routing/Q4 storage architecture defaults.  Override these defines
// in the synthesis or simulation file list only when every connected module
// uses the same configuration.
`ifndef PAPER_CLUSTER_Q4_TILE_TOKENS
`define PAPER_CLUSTER_Q4_TILE_TOKENS          16
`endif
`ifndef PAPER_CLUSTER_Q4_HEAD_DIM
`define PAPER_CLUSTER_Q4_HEAD_DIM              64
`endif
`ifndef PAPER_CLUSTER_Q4_QUANT_LANES
`define PAPER_CLUSTER_Q4_QUANT_LANES           4
`endif
`ifndef PAPER_CLUSTER_Q4_READ_FEATURE_LANES
`define PAPER_CLUSTER_Q4_READ_FEATURE_LANES    4
`endif
// Number of successive quantizer token-groups assembled into one SRAM word.
// It must divide PAPER_CLUSTER_Q4_TILE_TOKENS / PAPER_CLUSTER_Q4_QUANT_LANES.
`ifndef PAPER_CLUSTER_Q4_BANK_FILL_CYCLES
`define PAPER_CLUSTER_Q4_BANK_FILL_CYCLES      4
`endif
`ifndef PAPER_CLUSTER_Q4_TILE_FIFO_DEPTH
`define PAPER_CLUSTER_Q4_TILE_FIFO_DEPTH       2
`endif
`ifndef PAPER_CLUSTER_Q4_BITS
`define PAPER_CLUSTER_Q4_BITS                  4
`endif
`ifndef PAPER_CLUSTER_TOKEN_ID_WIDTH
`define PAPER_CLUSTER_TOKEN_ID_WIDTH           11
`endif

// Bank-local member-count read/modify/write shortens the standard-cell path.
`ifndef PAPER_CLUSTER_MEMBER_COUNT_BANKS
`define PAPER_CLUSTER_MEMBER_COUNT_BANKS      16
`endif

`endif
