`timescale 1ns/1ps
// Representative selector: a single ordered Mapping Table scan decrements the half-size table.
// A zero transition emits that token directly, using group ID as compact row.
module paper_merge_rep_queue (
  // Clock and reset.
  input  logic        clk_i,
  input  logic        rst_n_i,
  // Scan command.
  input  logic        start_valid_i,
  output logic        start_ready_o,
  input  logic [10:0] token_count_i,
  // Immutable Mapping Table read port.
  output logic        map_rd_valid_o,
  input  logic        map_rd_ready_i,
  output logic [10:0] map_rd_token_o,
  input  logic        map_rd_data_valid_i,
  output logic        map_rd_data_ready_o,
  input  logic [15:0] map_rd_data_i,
  // Shared Group Size Table, reused as an 8-bit countdown table.
  output logic [10:0] count_read_cluster_o,
  input  logic [7:0]  count_read_data_i,
  output logic        count_write_valid_o,
  input  logic        count_write_ready_i,
  output logic [10:0] count_write_cluster_o,
  output logic [7:0]  count_write_data_o,
  // One representative descriptor, held until accepted.
  output logic        job_valid_o,
  input  logic        job_ready_i,
  output logic [10:0] job_token_o,
  output logic [10:0] job_dense_m_o,
  output logic        scan_done_o,
  output logic        error_o
);

  typedef enum logic [2:0] {
    IDLE     = 3'd0,
    MAP_REQ  = 3'd1,
    MAP_WAIT = 3'd2,
    COUNT    = 3'd3,
    COMMIT   = 3'd4,
    JOB      = 3'd5,
    DONE     = 3'd6,
    READ_COUNT = 3'd7
  } state_t;

  state_t state_reg, state_next;
  logic [10:0] tokens_reg, token_reg, group_reg;
  logic [7:0] remainder_reg;
  logic selected_reg;
  logic last_token, start_fire, map_response_fire, map_entry_ok, count_write_fire, job_fire;

  assign last_token = (token_reg + 11'd1 == tokens_reg);
  assign start_ready_o = (state_reg == IDLE) || (state_reg == DONE);
  assign start_fire = start_valid_i && start_ready_o;
  assign scan_done_o = (state_reg == DONE);
  assign map_rd_valid_o = (state_reg == MAP_REQ) && !error_o;
  assign map_rd_token_o = token_reg;
  assign map_rd_data_ready_o = (state_reg == MAP_WAIT);
  assign map_response_fire = map_rd_data_valid_i && map_rd_data_ready_o;
  assign map_entry_ok = (map_rd_data_i[15:11] == 5'd0) && (map_rd_data_i[10:0] < tokens_reg);
  assign count_read_cluster_o = group_reg;
  assign count_write_valid_o = (state_reg == COMMIT);
  assign count_write_cluster_o = group_reg;
  assign count_write_data_o = remainder_reg;
  assign count_write_fire = count_write_valid_o && count_write_ready_i;
  assign job_valid_o = (state_reg == JOB);
  assign job_token_o = token_reg;
  assign job_dense_m_o = group_reg;
  assign job_fire = job_valid_o && job_ready_i;

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) state_reg <= IDLE;
    else          state_reg <= state_next;
  end

  always_comb begin
    state_next = state_reg;
    unique case (state_reg)
      IDLE, DONE: if (start_fire) state_next = (token_count_i == 0) ? DONE : MAP_REQ;
      MAP_REQ: if (map_rd_valid_o && map_rd_ready_i) state_next = MAP_WAIT;
      MAP_WAIT: if (map_response_fire) state_next = map_entry_ok ? READ_COUNT : DONE;
      READ_COUNT: state_next = COUNT;
      COUNT: begin
        if (count_read_data_i == 8'd0) state_next = last_token ? DONE : MAP_REQ;
        else                          state_next = COMMIT;
      end
      COMMIT: if (count_write_fire) begin
        if (selected_reg) state_next = JOB;
        else              state_next = last_token ? DONE : MAP_REQ;
      end
      JOB: if (job_fire) state_next = last_token ? DONE : MAP_REQ;
      default: state_next = IDLE;
    endcase
  end

  // The pending job is a single registered descriptor, not a second table.
  // Neither countdown nor token cursor advances while its consumer stalls.
  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      tokens_reg    <= '0;
      token_reg     <= '0;
      group_reg     <= '0;
      remainder_reg <= '0;
      selected_reg  <= 1'b0;
      error_o       <= 1'b0;
    end else if (start_fire) begin
      tokens_reg <= token_count_i;
      token_reg  <= '0;
      error_o    <= 1'b0;
    end else begin
      if (map_response_fire) begin
        if (map_entry_ok) group_reg <= map_rd_data_i[10:0];
        else              error_o <= 1'b1;
      end
      if (state_reg == COUNT) begin
        selected_reg <= (count_read_data_i == 8'd1);
        remainder_reg <= (count_read_data_i == 8'd0) ? 8'd0 : count_read_data_i - 8'd1;
      end
      if (!last_token && (
          ((state_reg == COUNT) && count_read_data_i == 8'd0) ||
          ((state_reg == COMMIT) && count_write_fire && !selected_reg) ||
          ((state_reg == JOB) && job_fire))) begin
        token_reg <= token_reg + 11'd1;
      end
    end
  end
endmodule
