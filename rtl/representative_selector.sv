`timescale 1ns/1ps

// Record matcher assignments, then select the upper middle member of each group.
module tm_representative_selector (
  input  logic        clk_i, rst_n_i,
  input  logic        assignment_valid_i,
  output logic        assignment_ready_o,
  input  logic [10:0] assignment_token_i, assignment_group_i,
  // Issue after the matching layer. All counts are in tokens or groups.
  input  logic        start_valid_i,
  output logic        start_ready_o,
  input  logic [10:0] token_count_i, group_count_i,
  // Phase-exclusive read/rewrite ports of the matcher's single-port size RAM.
  output logic        count_read_en_o,
  output logic [10:0] count_read_group_o,
  input  logic [7:0]  count_read_data_i,
  output logic        count_write_valid_o,
  input  logic        count_write_ready_i,
  output logic [10:0] count_write_group_o,
  output logic [7:0]  count_write_data_o,
  // The original token index is the data; the group ID is its compact-row address.
  output logic        rep_valid_o,
  input  logic        rep_ready_i,
  output logic [10:0] rep_group_o, rep_token_o,
  output logic        done_valid_o, error_o,
  input  logic        done_ready_i,
  // Synchronous readback of the immutable map while done_valid_o is high.
  input  logic        map_read_en_i,
  input  logic [10:0] map_read_token_i,
  output logic [10:0] map_read_group_o
);
  typedef enum logic [2:0] {COLLECT, READ_SIZE, WRITE_COUNTDOWN, START_SCAN, SCAN, DONE} phase_t;
  phase_t phase;
  logic [10:0] captured_q, tokens_q, groups_q, prep_group_q;
  logic scan_start_ready, scan_done, scan_error;
  logic scan_map_req, scan_map_ready, scan_data_valid_q, scan_data_ready;
  logic [10:0] scan_token, scan_read_group, scan_write_group;
  logic scan_write_valid;
  logic [7:0] scan_write_data;
  (* ram_style = "block" *) logic [10:0] token_map [0:2047];

  assign assignment_ready_o = rst_n_i && phase == COLLECT;
  assign start_ready_o = assignment_ready_o && !assignment_valid_i && captured_q == token_count_i;
  assign done_valid_o = phase == DONE;
  assign error_o = (phase == SCAN || phase == DONE) && scan_error;
  assign scan_map_ready = phase == SCAN && (!scan_data_valid_q || scan_data_ready);

  // The map has one synchronous port. A held response keeps its data until accepted.
  wire scan_read = scan_map_req && scan_map_ready;
  wire readback = done_valid_o && map_read_en_i;
  wire [10:0] map_read_address = readback ? map_read_token_i : scan_token;
  always_ff @(posedge clk_i) begin
    if (assignment_valid_i && assignment_ready_o)
      token_map[assignment_token_i] <= assignment_group_i;
    else if (scan_read || readback)
      map_read_group_o <= token_map[map_read_address];
  end
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) scan_data_valid_q <= 1'b0;
    else if (scan_read) scan_data_valid_q <= 1'b1;
    else if (scan_data_ready) scan_data_valid_q <= 1'b0;
  end

  // Hold the size address through a stalled rewrite. A write takes priority in the RAM.
  assign count_read_en_o = phase == READ_SIZE || phase == WRITE_COUNTDOWN || phase == SCAN;
  assign count_read_group_o = phase == SCAN ? scan_read_group : prep_group_q;
  assign count_write_valid_o = phase == WRITE_COUNTDOWN || (phase == SCAN && scan_write_valid);
  assign count_write_group_o = phase == SCAN ? scan_write_group : prep_group_q;
  // floor(size/2) + 1 is the one-based rank of members[size/2]; 255 gives 128.
  assign count_write_data_o = phase == SCAN ? scan_write_data : {1'b0, count_read_data_i[7:1]} + 8'd1;

  paper_merge_rep_queue u_scan (
    .clk_i, .rst_n_i, .start_valid_i(phase == START_SCAN), .start_ready_o(scan_start_ready),
    .token_count_i(tokens_q), .map_rd_valid_o(scan_map_req), .map_rd_ready_i(scan_map_ready),
    .map_rd_token_o(scan_token), .map_rd_data_valid_i(scan_data_valid_q),
    .map_rd_data_ready_o(scan_data_ready), .map_rd_data_i({5'b0, map_read_group_o}),
    .count_read_cluster_o(scan_read_group), .count_read_data_i,
    .count_write_valid_o(scan_write_valid), .count_write_ready_i,
    .count_write_cluster_o(scan_write_group), .count_write_data_o(scan_write_data),
    .job_valid_o(rep_valid_o), .job_ready_i(rep_ready_i),
    .job_token_o(rep_token_o), .job_dense_m_o(rep_group_o),
    .scan_done_o(scan_done), .error_o(scan_error)
  );

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      phase <= COLLECT;
      captured_q <= '0;
      tokens_q <= '0;
      groups_q <= '0;
      prep_group_q <= '0;
    end else begin
      case (phase)
        COLLECT: begin
          if (assignment_valid_i && assignment_ready_o) captured_q <= captured_q + 11'd1;
          if (start_valid_i && start_ready_o) begin
            tokens_q <= token_count_i;
            groups_q <= group_count_i;
            prep_group_q <= '0;
            phase <= group_count_i == 0 ? START_SCAN : READ_SIZE;
          end
        end
        READ_SIZE: phase <= WRITE_COUNTDOWN;
        WRITE_COUNTDOWN: if (count_write_ready_i) begin
          if (prep_group_q + 11'd1 == groups_q) phase <= START_SCAN;
          else begin
            prep_group_q <= prep_group_q + 11'd1;
            phase <= READ_SIZE;
          end
        end
        START_SCAN: if (scan_start_ready) phase <= SCAN;
        SCAN: if (scan_done) phase <= DONE;
        DONE: if (done_ready_i) begin
          captured_q <= '0;
          phase <= COLLECT;
        end
        default: phase <= COLLECT;
      endcase
    end
  end
endmodule
