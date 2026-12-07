`timescale 1ns/1ps
module paper_anchor_key_buffer_pingpong #(
  parameter int unsigned FEATURE_COUNT=64, LANES=4, TOKEN_ID_WIDTH=11,
  parameter int unsigned GROUPS=FEATURE_COUNT/LANES,
  parameter int unsigned GROUP_W=(GROUPS<=1)?1:$clog2(GROUPS)
) (
  input logic clk_i,rst_n_i,
  input logic wr_valid_i, output logic wr_ready_o,
  input logic [TOKEN_ID_WIDTH-1:0] wr_token_i, input logic [15:0] wr_threshold_i,
  input logic [GROUP_W-1:0] wr_group_i, input logic signed [3:0] wr_q4_i[0:LANES-1], input logic wr_last_i,
  output logic process_valid_o, input logic process_start_i, output logic process_active_o,
  output logic idle_o,
  output logic [TOKEN_ID_WIDTH-1:0] process_token_o, output logic [15:0] process_threshold_o,
  input logic [GROUP_W-1:0] rd_group_i, output logic signed [3:0] rd_q4_o[0:LANES-1],
  input logic process_release_i,
  output logic secondary_valid_o,
  output logic [TOKEN_ID_WIDTH-1:0] secondary_token_o,
  output logic [15:0] secondary_threshold_o,
  input logic [GROUP_W-1:0] secondary_rd_group_i,
  output logic signed [3:0] secondary_rd_q4_o[0:LANES-1],
  input logic process_advance_i
);
  logic signed [3:0] data_q[0:1][0:FEATURE_COUNT-1];
  logic [TOKEN_ID_WIDTH-1:0] token_q[0:1]; logic [15:0] threshold_q[0:1];
  logic full_q[0:1],fill_active_q,fill_bank_q,active_q,active_bank_q;
  logic select_bank;
  // With an active row, fill only the opposite bank to preserve the bank being replayed.
  assign select_bank = active_q ? ~active_bank_q : (!full_q[0] ? 1'b0 : 1'b1);
  wire write_bank = fill_active_q ? fill_bank_q : select_bank;
  wire write_fire = wr_valid_i && wr_ready_o;
  assign wr_ready_o=fill_active_q || (!full_q[0] || !full_q[1]);
  assign process_valid_o=!active_q && (full_q[0]||full_q[1]);
  // Token/threshold are a valid/ready payload.  Drive known zeros while no
  // completed bank is available instead of exposing an uninitialized bank.
  assign process_token_o=process_valid_o ?
                         (full_q[0] ? token_q[0] : token_q[1]) : '0;
  assign process_threshold_o=process_valid_o ?
                             (full_q[0] ? threshold_q[0] : threshold_q[1]) : '0;
  assign process_active_o=active_q;
  assign idle_o=!full_q[0]&&!full_q[1]&&!fill_active_q&&!active_q;
  always_comb for(int read_lane=0;read_lane<LANES;read_lane=read_lane+1)
    rd_q4_o[read_lane]=data_q[active_bank_q][rd_group_i*LANES+read_lane];
  assign secondary_valid_o=active_q && full_q[~active_bank_q];
  assign secondary_token_o=secondary_valid_o ? token_q[~active_bank_q] : '0;
  assign secondary_threshold_o=secondary_valid_o ? threshold_q[~active_bank_q] : '0;
  always_comb for(int read_lane=0;read_lane<LANES;read_lane=read_lane+1)
    secondary_rd_q4_o[read_lane]=data_q[~active_bank_q][secondary_rd_group_i*LANES+read_lane];
  // The bank is visible only after its last beat. Payload needs a clocked
  // write enable; only the bank ownership flags need asynchronous reset.
  always_ff @(posedge clk_i) begin
    if (rst_n_i && write_fire) begin
      if (!fill_active_q) begin
        token_q[write_bank] <= wr_token_i;
        threshold_q[write_bank] <= wr_threshold_i;
      end
      for (int lane = 0; lane < LANES; lane++)
        data_q[write_bank][wr_group_i*LANES + lane] <= wr_q4_i[lane];
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      full_q[0] <= 0;
      full_q[1] <= 0;
      fill_active_q <= 0;
      active_q <= 0;
      fill_bank_q <= 0;
      active_bank_q <= 0;
    end else begin
      if (write_fire) begin
        if (!fill_active_q) fill_bank_q <= select_bank;
        fill_active_q <= !wr_last_i;
        if (wr_last_i) full_q[write_bank] <= 1;
      end
      if(process_start_i&&process_valid_o) begin active_q<=1;active_bank_q<=full_q[0]?0:1;end
      if(process_advance_i&&secondary_valid_o) begin
        full_q[active_bank_q]<=0;
        active_bank_q<=~active_bank_q;
      end else if(process_release_i&&active_q) begin
        full_q[active_bank_q]<=0;
        active_q<=0;
      end
    end
  end
endmodule
