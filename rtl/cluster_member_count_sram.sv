`timescale 1ns/1ps

// Logical-cluster member counters used by Anchor-half compaction.  The cleared
// MRU cache allocates every layer's logical IDs from zero.  Its first
// assignment to an ID is a MISS and explicitly writes one; later HITs add
// one.  Stale count memory is therefore never consumed as a valid count.
module paper_cluster_member_count_sram #(
  parameter int unsigned CLUSTER_ID_WIDTH = 11,
  parameter int unsigned COUNT_WIDTH = 8,
  parameter int unsigned DEPTH = (1 << CLUSTER_ID_WIDTH)
) (
  input  logic                              clk_i,
  input  logic                              rst_n_i,
  input  logic                              clear_valid_i,
  output logic                              clear_ready_o,
  input  logic                              increment_valid_i,
  output logic                              increment_ready_o,
  input  logic                              increment_initialize_i,
  input  logic [CLUSTER_ID_WIDTH-1:0]       increment_cluster_id_i,
  output logic                              increment_done_o,
  input  logic                              rewrite_valid_i,
  output logic                              rewrite_ready_o,
  input  logic [CLUSTER_ID_WIDTH-1:0]       rewrite_cluster_i,
  input  logic [COUNT_WIDTH-1:0]            rewrite_count_i,
  input  logic                              read_en_i,
  input  logic [CLUSTER_ID_WIDTH-1:0]       read_cluster_id_i,
  output logic [COUNT_WIDTH-1:0]            read_count_o
);


  // One physical table; prefetch the candidate count before assignment.
  // Routing holds the cluster ID while ready is low. Initialization needs
  // no read. Compaction/countdown consumers explicitly wait one read cycle.
  localparam integer AW=$clog2(DEPTH);
  (* ram_style = "block" *) logic [COUNT_WIDTH-1:0] counts [0:DEPTH-1];
  logic [COUNT_WIDTH-1:0] q;
  reg candidate_valid;
  reg [CLUSTER_ID_WIDTH-1:0] candidate_id;
  wire increment_fire=increment_valid_i && increment_ready_o;
  wire write_enable=rst_n_i && !clear_valid_i && (rewrite_valid_i || increment_fire);
  wire [AW-1:0] write_address=rewrite_valid_i ? rewrite_cluster_i : increment_cluster_id_i;
  wire [COUNT_WIDTH-1:0] write_value=rewrite_valid_i ? rewrite_count_i :
    increment_initialize_i ? {{(COUNT_WIDTH-1){1'b0}},1'b1} : q+1'b1;
  wire [AW-1:0] read_address=read_en_i ? read_cluster_id_i : increment_cluster_id_i;
  wire read_enable=rst_n_i && !clear_valid_i && !write_enable;
  assign clear_ready_o=1'b1;
  assign rewrite_ready_o=1'b1;
  assign increment_ready_o=rst_n_i && !clear_valid_i && !rewrite_valid_i && !read_en_i &&
    (increment_initialize_i || (candidate_valid && candidate_id==increment_cluster_id_i && q!={COUNT_WIDTH{1'b1}}));
  assign increment_done_o=increment_fire;
  assign read_count_o=q;
  // Synchronous FPGA single-port RAM. The first assignment initializes each new ID.
  always_ff @(posedge clk_i) begin
    if (write_enable) counts[write_address] <= write_value;
    else if (read_enable) q <= counts[read_address];
  end
  always @(posedge clk_i or negedge rst_n_i)begin
    if(!rst_n_i)begin candidate_valid<=0;candidate_id<=0;end
    else begin
      candidate_valid<=read_enable && !read_en_i;
      if(read_enable)candidate_id<=increment_cluster_id_i;
    end
  end
// read_en_i is a phase-level prefetch enable, not an accepted read pulse.
  // Consumers wait in READ_COUNT before using q; PREPARE/COMMIT only write.
  // Suppress all prefetches in a write cycle to implement a true 1RW port.
endmodule
