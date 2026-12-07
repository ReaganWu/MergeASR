`timescale 1ns/1ps
`include "paper_cluster_global_defs.svh"

// Similarity Matching Unit (SMU). Stage 1 uses two DPUs for the two candidate dot products.
// Stage 2 reuses those DPUs for updated-center and next-Key squared norms.
// Candidate priority precedes one shared square/threshold comparison path.
module paper_anchor_compare_engine #(
  parameter int unsigned FEATURE_COUNT       = 64,
  parameter int unsigned READ_FEATURE_LANES  = 4,
  localparam int unsigned FEATURE_GROUP_COUNT = FEATURE_COUNT / READ_FEATURE_LANES,
  localparam int unsigned FEATURE_GROUP_INDEX_WIDTH =
      (FEATURE_GROUP_COUNT <= 1) ? 1 : $clog2(FEATURE_GROUP_COUNT)
) (
  // Clock and reset.
  input  logic clk_i,
  input  logic rst_n_i,

  // Stage-1 command and cached scalar values.
  input  logic        start_valid_i,
  output logic        start_ready_o,
  input  logic [15:0] threshold_sq_q0_16_i,
  input  logic        anchor0_valid_i,
  input  logic        anchor1_valid_i,
  input  logic signed [3:0] anchor0_q4_i [0:FEATURE_COUNT-1],
  input  logic signed [3:0] anchor1_q4_i [0:FEATURE_COUNT-1],
  input  logic [12:0] row_norm_i,
  input  logic [12:0] anchor0_norm_i,
  input  logic [12:0] anchor1_norm_i,

  // Stage-1 Key stream.
  input  logic        row_valid_i,
  output logic        row_ready_o,
  input  logic [FEATURE_GROUP_INDEX_WIDTH-1:0] row_feature_group_i,
  input  logic signed [3:0] row_q4_i [0:READ_FEATURE_LANES-1],
  input  logic        row_last_i,

  // Decision remains stable under result backpressure.
  output logic        result_valid_o,
  input  logic        result_ready_i,
  output logic [1:0]  result_op_o,
  output logic [12:0] row_norm_o,
  output logic signed [14:0] dot0_o,
  output logic signed [14:0] dot1_o,
  output logic [14:0] center_norm0_o,
  output logic [14:0] center_norm1_o,

  // Stage-2 command. Enables also permit a first-Key norm warm-up.
  input  logic        norm_start_valid_i,
  output logic        norm_start_ready_o,
  input  logic        norm_center_enable_i,
  input  logic        norm_next_enable_i,
  input  logic        norm_row_valid_i,
  output logic        norm_row_ready_o,
  input  logic signed [3:0] norm_center_i [0:READ_FEATURE_LANES-1],
  input  logic signed [3:0] norm_next_i [0:READ_FEATURE_LANES-1],
  input  logic        norm_last_i,
  output logic        norm_done_valid_o,
  input  logic        norm_done_ready_i,
  output logic [12:0] norm_center_o,
  output logic [12:0] norm_next_o
);

  typedef enum logic [3:0] {
    IDLE        = 4'd0,
    DOT         = 4'd1,
    DOT_WAIT    = 4'd2,
    SQUARE      = 4'd3,
    THRESHOLD   = 4'd4,
    DECIDE      = 4'd5,
    RESULT      = 4'd6,
    NORM        = 4'd7,
    NORM_WAIT   = 4'd8,
    NORM_RESULT = 4'd9
  } state_t;

  state_t state_reg, state_next;
  logic anchor0_valid_reg, anchor1_valid_reg, candidate_reg;
  logic center_enable_reg, next_enable_reg;
  logic [15:0] threshold_reg;
  logic [12:0] row_norm_reg, center_norm0_reg, center_norm1_reg;
  logic [29:0] dot_square_reg;
  logic [25:0] norm_product_reg;
  logic [41:0] threshold_product_reg;
  logic signed [14:0] dpu0_result, dpu1_result, selected_dot;
  logic [12:0] selected_center_norm;
  logic dpu0_valid, dpu1_valid, selected_valid, candidate_match;
  logic dot_start, norm_start, dpu_start, dot_fire, norm_fire, dpu_last;
  logic signed [3:0] dpu0_a [0:READ_FEATURE_LANES-1];
  logic signed [3:0] dpu0_b [0:READ_FEATURE_LANES-1];
  logic signed [3:0] dpu1_a [0:READ_FEATURE_LANES-1];
  logic signed [3:0] dpu1_b [0:READ_FEATURE_LANES-1];
  logic [FEATURE_COUNT*4-1:0] center0_packed, center1_packed;

  assign start_ready_o      = (state_reg == IDLE);
  assign norm_start_ready_o = (state_reg == IDLE) && !start_valid_i;
  assign row_ready_o        = (state_reg == DOT);
  assign norm_row_ready_o   = (state_reg == NORM);
  assign result_valid_o     = (state_reg == RESULT);
  assign norm_done_valid_o  = (state_reg == NORM_RESULT);
  assign dot_start          = start_valid_i && start_ready_o;
  assign norm_start         = norm_start_valid_i && norm_start_ready_o;
  assign dpu_start          = dot_start || norm_start;
  assign dot_fire           = row_valid_i && row_ready_o;
  assign norm_fire          = norm_row_valid_i && norm_row_ready_o;
  assign dpu_last           = (state_reg == DOT) ? row_last_i : norm_last_i;
  assign row_norm_o         = row_norm_reg;
  assign center_norm0_o     = {2'b0, center_norm0_reg};
  assign center_norm1_o     = {2'b0, center_norm1_reg};
  assign selected_dot       = candidate_reg ? dot1_o : dot0_o;
  assign selected_center_norm = candidate_reg ? center_norm1_reg : center_norm0_reg;
  assign selected_valid     = candidate_reg ? anchor1_valid_reg : anchor0_valid_reg;
  assign candidate_match    = selected_valid && (selected_dot > 15'sd0) &&
      ({dot_square_reg, 16'b0} >= {4'b0, threshold_product_reg});

  for (genvar feature_index = 0; feature_index < FEATURE_COUNT; feature_index++) begin : g_center_pack
    assign center0_packed[feature_index*4 +: 4] = anchor0_q4_i[feature_index];
    assign center1_packed[feature_index*4 +: 4] = anchor1_q4_i[feature_index];
  end
  for (genvar lane = 0; lane < READ_FEATURE_LANES; lane++) begin : g_dpu_input
    assign dpu0_a[lane] = (state_reg == DOT) ? row_q4_i[lane] : norm_center_i[lane];
    assign dpu0_b[lane] = (state_reg == DOT) ?
        $signed(center0_packed[(row_feature_group_i*READ_FEATURE_LANES+lane)*4 +: 4]) : norm_center_i[lane];
    assign dpu1_a[lane] = (state_reg == DOT) ? row_q4_i[lane] : norm_next_i[lane];
    assign dpu1_b[lane] = (state_reg == DOT) ?
        $signed(center1_packed[(row_feature_group_i*READ_FEATURE_LANES+lane)*4 +: 4]) : norm_next_i[lane];
  end

  paper_dot_product_unit #(.LANES(READ_FEATURE_LANES)) u_dpu0 (
    .clk_i,
    .rst_n_i,
    .start_i(dpu_start),
    .valid_i(dot_fire || (norm_fire && center_enable_reg)),
    .last_i(dpu_last),
    .a_i(dpu0_a),
    .b_i(dpu0_b),
    .valid_o(dpu0_valid),
    .result_o(dpu0_result)
  );
  paper_dot_product_unit #(.LANES(READ_FEATURE_LANES)) u_dpu1 (
    .clk_i,
    .rst_n_i,
    .start_i(dpu_start),
    .valid_i(dot_fire || (norm_fire && next_enable_reg)),
    .last_i(dpu_last),
    .a_i(dpu1_a),
    .b_i(dpu1_b),
    .valid_o(dpu1_valid),
    .result_o(dpu1_result)
  );

  // State register.
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) state_reg <= IDLE;
    else          state_reg <= state_next;
  end

  // Next state; every branch has an explicit default hold/recovery.
  always_comb begin
    state_next = state_reg;
    unique case (state_reg)
      IDLE: begin
        if (dot_start)       state_next = DOT;
        else if (norm_start) state_next = NORM;
      end
      DOT:       if (dot_fire && row_last_i) state_next = DOT_WAIT;
      DOT_WAIT:  if (dpu0_valid && dpu1_valid) state_next = SQUARE;
      SQUARE:    state_next = THRESHOLD;
      THRESHOLD: state_next = DECIDE;
      DECIDE:    state_next = (candidate_match || candidate_reg) ? RESULT : SQUARE;
      RESULT:    if (result_ready_i) state_next = IDLE;
      NORM:      if (norm_fire && norm_last_i) state_next = NORM_WAIT;
      NORM_WAIT: if ((!center_enable_reg || dpu0_valid) &&
                     (!next_enable_reg || dpu1_valid)) state_next = NORM_RESULT;
      NORM_RESULT: if (norm_done_ready_i) state_next = IDLE;
      default:   state_next = IDLE;
    endcase
  end

  // Scalar and result registers. The shared comparison path has a register
  // between norm multiplication and threshold multiplication.
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      anchor0_valid_reg    <= 1'b0;
      anchor1_valid_reg    <= 1'b0;
      candidate_reg        <= 1'b0;
      center_enable_reg    <= 1'b0;
      next_enable_reg      <= 1'b0;
      threshold_reg        <= '0;
      row_norm_reg         <= '0;
      center_norm0_reg     <= '0;
      center_norm1_reg     <= '0;
      dot0_o               <= '0;
      dot1_o               <= '0;
      dot_square_reg       <= '0;
      norm_product_reg     <= '0;
      threshold_product_reg <= '0;
      result_op_o          <= '0;
      norm_center_o        <= '0;
      norm_next_o          <= '0;
    end else begin
      unique case (state_reg)
        IDLE: begin
          if (dot_start) begin
            anchor0_valid_reg <= anchor0_valid_i;
            anchor1_valid_reg <= anchor1_valid_i;
            row_norm_reg      <= row_norm_i;
            center_norm0_reg  <= anchor0_norm_i;
            center_norm1_reg  <= anchor1_norm_i;
            threshold_reg     <= threshold_sq_q0_16_i;
            candidate_reg     <= 1'b0;
          end else if (norm_start) begin
            center_enable_reg <= norm_center_enable_i;
            next_enable_reg   <= norm_next_enable_i;
          end
        end
        DOT_WAIT: if (dpu0_valid && dpu1_valid) begin
          dot0_o <= dpu0_result;
          dot1_o <= dpu1_result;
        end
        SQUARE: begin
          dot_square_reg   <= selected_dot * selected_dot;
          norm_product_reg <= row_norm_reg * selected_center_norm;
        end
        THRESHOLD: threshold_product_reg <= threshold_reg * norm_product_reg;
        DECIDE: begin
          if (candidate_match) result_op_o <= candidate_reg ? 2'd2 : 2'd1;
          else if (!candidate_reg) candidate_reg <= 1'b1;
          else result_op_o <= 2'd0;
        end
        NORM_WAIT: if (state_next == NORM_RESULT) begin
          norm_center_o <= center_enable_reg ? dpu0_result[12:0] : 13'd0;
          norm_next_o   <= next_enable_reg ? dpu1_result[12:0] : 13'd0;
        end
        default: begin end
      endcase
    end
  end
endmodule
