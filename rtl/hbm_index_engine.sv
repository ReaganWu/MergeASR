`timescale 1ns/1ps

// Key input to two AXI4 write ports, using the OpenTPU dual-HBM BO layout.
module tm_hbm_index_engine (
  input  logic clk_i, rst_n_i,
  input  logic start_valid_i,
  output logic start_ready_o,
  input  logic [10:0] token_count_i,
  input  logic [15:0] threshold_sq_q0_16_i,
  input  logic [31:0] reps_base_i, groups_base_i, reloads_base_i,
  input  logic [1:0][63:0] dram_base_i,
  input  logic key_valid_i,
  output logic key_ready_o,
  input  logic signed [3:0] key_i [0:3],
  // Exactly one terminal status is held until result_ready_i. M is valid on success.
  output logic done_valid_o, error_valid_o,
  input  logic result_ready_i,
  output logic [10:0] group_count_o,
  output logic [1:0][63:0]  m_axi_awaddr,
  output logic [1:0][7:0]   m_axi_awlen,
  output logic [1:0][2:0]   m_axi_awsize,
  output logic [1:0][1:0]   m_axi_awburst,
  output logic [1:0]        m_axi_awvalid,
  input  logic [1:0]        m_axi_awready,
  output logic [1:0][511:0] m_axi_wdata,
  output logic [1:0][63:0]  m_axi_wstrb,
  output logic [1:0]        m_axi_wlast, m_axi_wvalid,
  input  logic [1:0]        m_axi_wready,
  input  logic [1:0][1:0]   m_axi_bresp,
  input  logic [1:0]        m_axi_bvalid,
  output logic [1:0]        m_axi_bready
);
  // Single-beat, single-ID writes. A credit covers the buffered word through its B response.
  localparam int MAX_OUTSTANDING = 8;
  logic [3:0] pending_b [0:1];
  logic aw_pending, w_pending, bank_q, bus_error_q, bad_alignment_q;
  logic [24:0] line_q;
  logic [3:0] lane_q;
  logic [31:0] data_q, word_addr, word_data;
  logic [1:0][63:0] dram_base_q;
  logic word_valid, word_ready, index_done, index_error;
  logic [10:0] index_groups;

  wire start = start_valid_i && start_ready_o;
  // OpenTPU CHASH: bit 6 XOR parity of chunk[31:7]. The BO offset omits bit 6.
  wire word_bank = ^word_addr[31:6];
  assign word_ready = bad_alignment_q || (!aw_pending && !w_pending && pending_b[word_bank] < MAX_OUTSTANDING);
  wire enqueue = word_valid && word_ready && !bad_alignment_q;
  wire drained = pending_b[0] == 0 && pending_b[1] == 0;
  wire failed = index_error || bus_error_q || bad_alignment_q;
  assign done_valid_o = index_done && drained && !failed;
  assign error_valid_o = index_done && drained && failed;
  assign group_count_o = done_valid_o ? index_groups : '0;

  tm_index_engine indices (
    .clk_i, .rst_n_i, .start_valid_i, .start_ready_o, .token_count_i, .threshold_sq_q0_16_i,
    .reps_base_i, .groups_base_i, .reloads_base_i, .key_valid_i, .key_ready_o, .key_i,
    .write_valid_o(word_valid), .write_ready_i(word_ready), .write_addr_o(word_addr), .write_data_o(word_data),
    .done_valid_o(index_done), .done_ready_i(result_ready_i && drained), .error_o(index_error),
    .group_count_o(index_groups)
  );

  for (genvar c=0; c<2; c++) begin : channel
    assign m_axi_awaddr[c]  = dram_base_q[c] + {33'd0, line_q, 6'd0};
    assign m_axi_awlen[c]   = 8'd0;
    assign m_axi_awsize[c]  = 3'd6;
    assign m_axi_awburst[c] = 2'b01;
    assign m_axi_awvalid[c] = aw_pending && bank_q == c;
    assign m_axi_wdata[c]   = {16{data_q}};
    assign m_axi_wstrb[c]   = 64'hf << {lane_q, 2'b00};
    assign m_axi_wlast[c]   = 1'b1;
    assign m_axi_wvalid[c]  = w_pending && bank_q == c;
    assign m_axi_bready[c]  = pending_b[c] != 0;
    wire reserve_word = enqueue && word_bank == c;
    wire return_credit = m_axi_bvalid[c] && m_axi_bready[c];
    always_ff @(posedge clk_i or negedge rst_n_i) begin
      if (!rst_n_i) pending_b[c] <= '0;
      else case ({reserve_word, return_credit})
        2'b10: pending_b[c] <= pending_b[c] + 1'b1;
        2'b01: pending_b[c] <= pending_b[c] - 1'b1;
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      aw_pending <= 1'b0;
      w_pending <= 1'b0;
      bus_error_q <= 1'b0;
      bad_alignment_q <= 1'b0;
    end else begin
      if (start) begin
        bus_error_q <= 1'b0;
        bad_alignment_q <= |{dram_base_i[0][5:0], dram_base_i[1][5:0],
                             reps_base_i[1:0], groups_base_i[1:0], reloads_base_i[1:0]};
      end
      for (int c=0; c<2; c++)
        if (m_axi_bvalid[c] && m_axi_bready[c] && m_axi_bresp[c] != 2'b00) bus_error_q <= 1'b1;
      if (enqueue) begin
        aw_pending <= 1'b1;
        w_pending <= 1'b1;
      end else begin
        if (|(m_axi_awvalid & m_axi_awready)) aw_pending <= 1'b0;
        if (|(m_axi_wvalid & m_axi_wready))   w_pending <= 1'b0;
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (start) dram_base_q <= dram_base_i;
    if (enqueue) begin
      bank_q <= word_bank;
      line_q <= word_addr[31:7];
      lane_q <= word_addr[5:2];
      data_q <= word_data;
    end
  end
endmodule
