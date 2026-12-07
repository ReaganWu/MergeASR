`timescale 1ns/1ps

// One layer of signed INT4 Keys in, three raw uint32 OpenTPU index tables out.
module tm_index_engine (
  input  logic        clk_i, rst_n_i,
  input  logic        start_valid_i,
  output logic        start_ready_o,
  input  logic [10:0] token_count_i,
  input  logic [15:0] threshold_sq_q0_16_i,
  input  logic [31:0] reps_base_i, groups_base_i, reloads_base_i,
  input  logic        key_valid_i,
  output logic        key_ready_o,
  input  logic signed [3:0] key_i [0:3],
  // One aligned word in the OpenTPU logical byte-address space per handshake.
  output logic        write_valid_o,
  input  logic        write_ready_i,
  output logic [31:0] write_addr_o, write_data_o,
  output logic        done_valid_o, error_o,
  input  logic        done_ready_i,
  output logic [10:0] group_count_o
);
  typedef enum logic [1:0] {EMPTY, GROUP_WORD, RELOAD_WORD, REP_WORD} word_state_t;
  word_state_t word_state;
  logic active_q;
  logic [10:0] tokens_q, input_token_q;
  logic [3:0] beat_q;
  logic [15:0] threshold_q;
  logic [31:0] reps_base_q, groups_base_q, reloads_base_q, write_base;
  logic [10:0] word_index_q, word_value_q, previous_group_q;
  logic reload_q;

  logic clear_ready, row_ready, route_valid, capture_ready;
  logic [10:0] route_token, route_group;
  logic size_read, size_write, size_ready;
  logic [10:0] size_rd_group, size_wr_group, size_q;
  logic [7:0] size_wr_data;
  logic rep_valid, selection_done, selection_error;
  logic [10:0] rep_group, rep_token;

  assign start_ready_o = rst_n_i && !active_q && clear_ready;
  wire start = start_valid_i && start_ready_o;
  wire accepting_keys = active_q && input_token_q < tokens_q;
  assign key_ready_o = accepting_keys && row_ready;
  wire slot_free = active_q && word_state == EMPTY;
  // One matcher handshake commits the same assignment to the map BRAM and writer.
  wire assignment_fire = route_valid && capture_ready && slot_free;
  wire rep_fire = rep_valid && slot_free;
  assign done_valid_o = selection_done && slot_free;
  assign error_o = active_q && selection_error;
  wire finish = done_valid_o && done_ready_i;

  paper_anchor_compare_mru matcher (
    .clk_i, .rst_n_i, .layer_clear_valid_i(start), .layer_clear_ready_o(clear_ready),
    .row_valid_i(key_valid_i && accepting_keys), .row_ready_o(row_ready),
    .row_token_i(input_token_q), .threshold_sq_q0_16_i(threshold_q),
    .row_feature_group_i(beat_q), .row_q4_i(key_i), .row_last_i(beat_q == 4'd15),
    .assignment_valid_o(route_valid), .assignment_ready_i(capture_ready && slot_free),
    .assignment_token_o(route_token), .assignment_cluster_id_o(route_group),
    .member_count_write_valid_i(size_write), .member_count_write_ready_o(size_ready),
    .member_count_write_cluster_i(size_wr_group), .member_count_write_count_i(size_wr_data),
    .cluster_count_o(group_count_o), .member_count_read_en_i(size_read),
    .member_count_read_cluster_id_i(size_rd_group), .member_count_read_count_o(size_q),
    .decision_op_o(), .busy_o()
  );

  tm_representative_selector selector (
    .clk_i, .rst_n_i, .assignment_valid_i(route_valid && slot_free),
    .assignment_ready_o(capture_ready), .assignment_token_i(route_token),
    .assignment_group_i(route_group), .start_valid_i(active_q), .start_ready_o(),
    .token_count_i(tokens_q), .group_count_i(group_count_o),
    .count_read_en_o(size_read), .count_read_group_o(size_rd_group), .count_read_data_i(size_q[7:0]),
    .count_write_valid_o(size_write), .count_write_ready_i(size_ready),
    .count_write_group_o(size_wr_group), .count_write_data_o(size_wr_data),
    .rep_valid_o(rep_valid), .rep_ready_i(slot_free), .rep_group_o(rep_group), .rep_token_o(rep_token),
    .done_valid_o(selection_done), .done_ready_i(finish), .error_o(selection_error),
    .map_read_en_i(1'b0), .map_read_token_i(11'd0), .map_read_group_o()
  );

  assign write_valid_o = word_state != EMPTY;
  always_comb begin
    case (word_state)
      REP_WORD:    write_base = reps_base_q;
      RELOAD_WORD: write_base = reloads_base_q;
      default:     write_base = groups_base_q;
    endcase
  end
  assign write_addr_o = write_base + {19'd0, word_index_q, 2'b0};
  assign write_data_o = word_state == RELOAD_WORD ? {31'd0, reload_q} : {21'd0, word_value_q};

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      active_q <= 1'b0;
      input_token_q <= '0;
      beat_q <= '0;
      word_state <= EMPTY;
    end else begin
      if (start) begin
        active_q <= 1'b1;
        input_token_q <= '0;
        beat_q <= '0;
      end else if (finish) active_q <= 1'b0;
      if (key_valid_i && key_ready_o) begin
        beat_q <= beat_q + 4'd1;
        if (beat_q == 4'd15) input_token_q <= input_token_q + 11'd1;
      end
      case (word_state)
        EMPTY: if (assignment_fire) word_state <= GROUP_WORD;
               else if (rep_fire) word_state <= REP_WORD;
        GROUP_WORD: if (write_ready_i) word_state <= RELOAD_WORD;
        RELOAD_WORD, REP_WORD: if (write_ready_i) word_state <= EMPTY;
      endcase
    end
  end

  always_ff @(posedge clk_i) begin
    if (start) begin
      tokens_q <= token_count_i;
      threshold_q <= threshold_sq_q0_16_i;
      reps_base_q <= reps_base_i;
      groups_base_q <= groups_base_i;
      reloads_base_q <= reloads_base_i;
    end
    if (assignment_fire) begin
      word_index_q <= route_token;
      word_value_q <= route_group;
      reload_q <= (route_token == 0) || (route_group != previous_group_q);
      previous_group_q <= route_group;
    end else if (rep_fire) begin
      word_index_q <= rep_group;
      word_value_q <= rep_token;
    end
  end
endmodule
