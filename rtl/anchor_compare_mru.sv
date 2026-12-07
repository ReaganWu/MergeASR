`timescale 1ns/1ps
`include "paper_cluster_global_defs.svh"
// Online token-matching router: dot stage, then parallel center/next-key norm stage.
module paper_anchor_compare_mru #(
  parameter int unsigned FEATURE_COUNT = `PAPER_CLUSTER_Q4_HEAD_DIM,
  parameter int unsigned READ_FEATURE_LANES = `PAPER_CLUSTER_Q4_READ_FEATURE_LANES,
  parameter int unsigned TOKEN_ID_WIDTH = `PAPER_CLUSTER_TOKEN_ID_WIDTH,
  parameter int unsigned CLUSTER_ID_WIDTH = 11
) (
  input  logic                                 clk_i,
  input  logic                                 rst_n_i,

  // Clears both active ways and restarts logical-cluster numbering at a layer
  // boundary.  It is accepted only while no row transaction is active.
  input  logic                                 layer_clear_valid_i,
  output logic                                 layer_clear_ready_o,

  // Q4 FIFO-compatible row stream. The Key Buffer reconstructs one row for
  // cache update, then replays the same width to the compare MAC.
  input  logic                                 row_valid_i,
  output logic                                 row_ready_o,
  input  logic [TOKEN_ID_WIDTH-1:0]            row_token_i,
  input  logic [15:0]                          threshold_sq_q0_16_i,
  input  logic [((FEATURE_COUNT / READ_FEATURE_LANES) <= 1 ? 1 :
                 $clog2(FEATURE_COUNT / READ_FEATURE_LANES))-1:0] row_feature_group_i,
  input  logic signed [3:0]                    row_q4_i [0:READ_FEATURE_LANES-1],
  input  logic                                 row_last_i,

  // One logical-cluster assignment is emitted after MRU update.
  output logic                                 assignment_valid_o,
  input  logic                                 assignment_ready_i,
  output logic [TOKEN_ID_WIDTH-1:0]            assignment_token_o,
  output logic [CLUSTER_ID_WIDTH-1:0]          assignment_cluster_id_o,

  // Phase-exclusive Group Size Table access after routing has drained.
  input logic member_count_write_valid_i,
  output logic member_count_write_ready_o,
  input logic [10:0] member_count_write_cluster_i,
  input logic [7:0] member_count_write_count_i,
  output logic [CLUSTER_ID_WIDTH-1:0]          cluster_count_o,
  input  logic                                 member_count_read_en_i,
  input  logic [CLUSTER_ID_WIDTH-1:0]          member_count_read_cluster_id_i,
  output logic [TOKEN_ID_WIDTH-1:0]            member_count_read_count_o,

  // Observable result for verification and waveform inspection.
  output logic [1:0]                           decision_op_o,
  output logic                                 busy_o
);

  localparam int unsigned GROUPS = FEATURE_COUNT/READ_FEATURE_LANES;
  localparam int unsigned GW = (GROUPS<=1)?1:$clog2(GROUPS);
  typedef enum logic [3:0] {
    IDLE          = 4'd0,
    BOOT_START    = 4'd1,
    BOOT_FEED     = 4'd2,
    BOOT_WAIT     = 4'd3,
    COMPARE_START = 4'd4,
    COMPARE_FEED  = 4'd5,
    COMPARE_WAIT  = 4'd6,
    UPDATE_START  = 4'd7,
    UPDATE_FEED   = 4'd8,
    UPDATE_WAIT   = 4'd9,
    ASSIGNMENT    = 4'd10
  } state_t;
  state_t state_reg, state_next;
  logic [GW-1:0] group_reg;
  logic [TOKEN_ID_WIDTH-1:0] token_reg, key_token, secondary_token, next_norm_token_reg;
  logic [15:0] threshold_reg, key_threshold, secondary_threshold;
  logic key_wr_ready, key_valid, key_idle, key_start, key_release, key_advance;
  logic secondary_valid, next_norm_valid_reg, update_has_next_reg;
  logic signed [3:0] key_row[0:READ_FEATURE_LANES-1], secondary_row[0:READ_FEATURE_LANES-1];
  logic [12:0] current_norm_reg, next_norm_reg, center_norm_reg[0:1];
  logic cache_clear_ready, cache_snapshot_ready, cache_update_ready, cache_row_ready;
  logic cache0_accept, cache1_accept, mru_way, update_way;
  logic signed [3:0] center0[0:FEATURE_COUNT-1], center1[0:FEATURE_COUNT-1];
  logic signed [3:0] candidate0[0:FEATURE_COUNT-1], candidate1[0:FEATURE_COUNT-1];
  logic signed [3:0] updated_center[0:READ_FEATURE_LANES-1];
  logic cache_assignment_valid, cache_assignment_ready, assignment_fire;
  logic cache_update_valid, cache_row_valid;
  logic [1:0] compare_op, cache_update_op, decision_reg;
  logic cmp_start_ready, cmp_row_ready, cmp_result_valid;
  logic norm_start_ready, norm_row_ready, norm_done_valid;
  logic norm_start, norm_row_valid, norm_done_ready;
  logic [12:0] norm_center, norm_next;
  logic signed [3:0] norm_next_row[0:READ_FEATURE_LANES-1];
  logic count_clear_ready, count_increment_ready;
  logic [7:0] count_read;
  wire clear_fire = layer_clear_valid_i && layer_clear_ready_o;
  wire last_group = group_reg == GW'(GROUPS-1);
  assign row_ready_o = key_wr_ready && !layer_clear_valid_i;
  assign layer_clear_ready_o = state_reg==IDLE && key_idle && cache_clear_ready && count_clear_ready;
  assign busy_o = state_reg!=IDLE || !key_idle;
  assign decision_op_o = decision_reg;
  assign key_start = state_reg==IDLE && key_valid && !layer_clear_valid_i;
  assign key_release = assignment_fire && !secondary_valid;
  assign key_advance = assignment_fire && secondary_valid;
  assign cache_update_valid = state_reg==COMPARE_WAIT && cmp_result_valid;
  assign cache_row_valid = state_reg==UPDATE_FEED && norm_row_ready;
  assign assignment_valid_o = state_reg==ASSIGNMENT && cache_assignment_valid && count_increment_ready;
  assign cache_assignment_ready = state_reg==ASSIGNMENT && assignment_ready_i && count_increment_ready;
  assign assignment_fire = assignment_valid_o && assignment_ready_i;
  assign member_count_read_count_o = {{(TOKEN_ID_WIDTH-8){1'b0}},count_read};
  assign cache_update_op = compare_op==0 ? 2'd0 : compare_op==1 ?
      (mru_way ? 2'd2 : 2'd1) : (mru_way ? 2'd1 : 2'd2);
  for (genvar f=0;f<FEATURE_COUNT;f++) begin
    assign candidate0[f] = mru_way ? center1[f] : center0[f];
    assign candidate1[f] = mru_way ? center0[f] : center1[f];
  end
  for (genvar l=0;l<READ_FEATURE_LANES;l++) begin
    assign norm_next_row[l] = state_reg==BOOT_FEED ? key_row[l] : secondary_row[l];
  end
  assign norm_start = state_reg==BOOT_START || state_reg==UPDATE_START;
  assign norm_row_valid = state_reg==BOOT_FEED || (state_reg==UPDATE_FEED && cache_row_ready);
  assign norm_done_ready = state_reg==BOOT_WAIT || state_reg==UPDATE_WAIT;

  paper_anchor_key_buffer_pingpong #(.FEATURE_COUNT(FEATURE_COUNT),
      .LANES(READ_FEATURE_LANES),.TOKEN_ID_WIDTH(TOKEN_ID_WIDTH)) u_key_buffer_pingpong (
    .clk_i,.rst_n_i,.wr_valid_i(row_valid_i && !layer_clear_valid_i),.wr_ready_o(key_wr_ready),
    .wr_token_i(row_token_i),.wr_threshold_i(threshold_sq_q0_16_i),
    .wr_group_i(row_feature_group_i),.wr_q4_i(row_q4_i),.wr_last_i(row_last_i),
    .process_valid_o(key_valid),.process_start_i(key_start),.process_active_o(),
    .idle_o(key_idle),.process_token_o(key_token),.process_threshold_o(key_threshold),
    .rd_group_i(group_reg),.rd_q4_o(key_row),.process_release_i(key_release),
    .secondary_valid_o(secondary_valid),.secondary_token_o(secondary_token),
    .secondary_threshold_o(secondary_threshold),.secondary_rd_group_i(group_reg),
    .secondary_rd_q4_o(secondary_row),.process_advance_i(key_advance));

  paper_anchor_mru_cache #(.FEATURE_COUNT(FEATURE_COUNT),.UPDATE_LANES(READ_FEATURE_LANES),
      .TOKEN_ID_WIDTH(TOKEN_ID_WIDTH),.CLUSTER_ID_WIDTH(CLUSTER_ID_WIDTH)) u_mru_cache (
    .clk_i,.rst_n_i,.layer_clear_valid_i(clear_fire),.layer_clear_ready_o(cache_clear_ready),
    .snapshot_valid_i(state_reg==COMPARE_START && cmp_start_ready),.snapshot_ready_o(cache_snapshot_ready),
    .way0_valid_o(),.way0_accept_o(cache0_accept),.way0_cluster_id_o(),
    .way0_first_q4_o(),.way0_center_q4_o(center0),
    .way1_valid_o(),.way1_accept_o(cache1_accept),.way1_cluster_id_o(),
    .way1_first_q4_o(),.way1_center_q4_o(center1),
    .mru_way_o(mru_way),.cluster_count_o,.update_valid_i(cache_update_valid),
    .update_ready_o(cache_update_ready),.update_op_i(cache_update_op),.update_token_i(token_reg),
    .update_row_valid_i(cache_row_valid),.update_row_ready_o(cache_row_ready),
    .update_row_q4_i(key_row),.update_way_o(update_way),.update_center_q4_o(updated_center),
    .assignment_valid_o(cache_assignment_valid),.assignment_ready_i(cache_assignment_ready),
    .assignment_token_o,.assignment_cluster_id_o);

  paper_anchor_compare_engine #(.FEATURE_COUNT(FEATURE_COUNT),
      .READ_FEATURE_LANES(READ_FEATURE_LANES)) u_compare (
    .clk_i,.rst_n_i,.start_valid_i(state_reg==COMPARE_START && cache_snapshot_ready),
    .start_ready_o(cmp_start_ready),.threshold_sq_q0_16_i(threshold_reg),
    .anchor0_valid_i(mru_way ? cache1_accept : cache0_accept),
    .anchor1_valid_i(mru_way ? cache0_accept : cache1_accept),
    .anchor0_q4_i(candidate0),.anchor1_q4_i(candidate1),
    .row_norm_i(current_norm_reg),
    .anchor0_norm_i(mru_way ? center_norm_reg[1] : center_norm_reg[0]),
    .anchor1_norm_i(mru_way ? center_norm_reg[0] : center_norm_reg[1]),
    .row_valid_i(state_reg==COMPARE_FEED),.row_ready_o(cmp_row_ready),
    .row_feature_group_i(group_reg),.row_q4_i(key_row),.row_last_i(last_group),
    .result_valid_o(cmp_result_valid),.result_ready_i(state_reg==COMPARE_WAIT && cache_update_ready),
    .result_op_o(compare_op),.row_norm_o(),.dot0_o(),.dot1_o(),.center_norm0_o(),.center_norm1_o(),
    .norm_start_valid_i(norm_start),.norm_start_ready_o(norm_start_ready),
    .norm_center_enable_i(state_reg==UPDATE_START),
    .norm_next_enable_i(state_reg==BOOT_START || secondary_valid),
    .norm_row_valid_i(norm_row_valid),.norm_row_ready_o(norm_row_ready),
    .norm_center_i(updated_center),.norm_next_i(norm_next_row),.norm_last_i(last_group),
    .norm_done_valid_o(norm_done_valid),.norm_done_ready_i(norm_done_ready),
    .norm_center_o(norm_center),.norm_next_o(norm_next));

  paper_cluster_member_count_sram #(.CLUSTER_ID_WIDTH(CLUSTER_ID_WIDTH),.COUNT_WIDTH(8)) u_member_count (
    .clk_i,.rst_n_i,.clear_valid_i(clear_fire),.clear_ready_o(count_clear_ready),
    .increment_valid_i(assignment_fire),.increment_ready_o(count_increment_ready),
    .increment_initialize_i(decision_reg==0),.increment_cluster_id_i(assignment_cluster_id_o),
    .increment_done_o(),.read_en_i(member_count_read_en_i),
    .read_cluster_id_i(member_count_read_cluster_id_i),.read_count_o(count_read),
    .rewrite_valid_i(member_count_write_valid_i),.rewrite_ready_o(member_count_write_ready_o),
    .rewrite_cluster_i(member_count_write_cluster_i),.rewrite_count_i(member_count_write_count_i));

  // State register.
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) state_reg <= IDLE;
    else          state_reg <= state_next;
  end

  // Phase scheduling is independent of payload register updates.
  always_comb begin
    state_next = state_reg;
    unique case (state_reg)
      IDLE:          if (key_start) state_next = BOOT_START;
      BOOT_START:    if (norm_start_ready) state_next = BOOT_FEED;
      BOOT_FEED:     if (norm_row_ready && last_group) state_next = BOOT_WAIT;
      BOOT_WAIT:     if (norm_done_valid) state_next = COMPARE_START;
      COMPARE_START: if (cmp_start_ready && cache_snapshot_ready) state_next = COMPARE_FEED;
      COMPARE_FEED:  if (cmp_row_ready && last_group) state_next = COMPARE_WAIT;
      COMPARE_WAIT:  if (cache_update_valid && cache_update_ready) state_next = UPDATE_START;
      UPDATE_START:  if (norm_start_ready) state_next = UPDATE_FEED;
      UPDATE_FEED:   if (norm_row_ready && cache_row_ready && last_group) state_next = UPDATE_WAIT;
      UPDATE_WAIT:   if (norm_done_valid) state_next = ASSIGNMENT;
      ASSIGNMENT: begin
        if (assignment_fire) begin
          if (!secondary_valid) begin
            state_next = IDLE;
          end else if (next_norm_valid_reg && next_norm_token_reg == secondary_token) begin
            state_next = COMPARE_START;
          end else begin
            state_next = BOOT_START;
          end
        end
      end
      default: state_next = IDLE;
    endcase
  end

  // Scalar Register ownership: norms are committed before the associated Key
  // can enter Stage 1. A token tag prevents a prefetched norm from being reused
  // for a late or different Key under ingress/assignment backpressure.
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      group_reg          <= '0;
      token_reg          <= '0;
      threshold_reg      <= '0;
      decision_reg       <= '0;
      current_norm_reg   <= '0;
      next_norm_reg      <= '0;
      next_norm_valid_reg <= 1'b0;
      next_norm_token_reg <= '0;
      update_has_next_reg <= 1'b0;
      center_norm_reg[0] <= '0;
      center_norm_reg[1] <= '0;
    end else if (clear_fire) begin
      next_norm_valid_reg <= 1'b0;
      current_norm_reg    <= '0;
      center_norm_reg[0]  <= '0;
      center_norm_reg[1]  <= '0;
    end else begin
      unique case (state_reg)
        IDLE: if (key_start) begin
          token_reg     <= key_token;
          threshold_reg <= key_threshold;
        end
        BOOT_START: if (norm_start_ready) group_reg <= '0;
        BOOT_FEED:  if (norm_row_ready && !last_group) group_reg <= group_reg + 1'b1;
        BOOT_WAIT:  if (norm_done_valid) current_norm_reg <= norm_next;
        COMPARE_START: if (cmp_start_ready && cache_snapshot_ready) group_reg <= '0;
        COMPARE_FEED:  if (cmp_row_ready && !last_group) group_reg <= group_reg + 1'b1;
        COMPARE_WAIT: if (cache_update_valid && cache_update_ready) begin
          decision_reg <= compare_op;
        end
        UPDATE_START: if (norm_start_ready) begin
          group_reg           <= '0;
          update_has_next_reg <= secondary_valid;
          next_norm_token_reg <= secondary_token;
        end
        UPDATE_FEED: if (norm_row_ready && cache_row_ready && !last_group) begin
          group_reg <= group_reg + 1'b1;
        end
        UPDATE_WAIT: if (norm_done_valid) begin
          center_norm_reg[update_way] <= norm_center;
          next_norm_reg              <= norm_next;
          next_norm_valid_reg        <= update_has_next_reg;
        end
        ASSIGNMENT: if (assignment_fire) begin
          next_norm_valid_reg <= 1'b0;
          if (secondary_valid) begin
            token_reg     <= secondary_token;
            threshold_reg <= secondary_threshold;
            if (next_norm_valid_reg && next_norm_token_reg == secondary_token) begin
              current_norm_reg <= next_norm_reg;
            end
          end
        end
        default: begin end
      endcase
    end
  end
endmodule
