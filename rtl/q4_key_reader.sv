`timescale 1ns/1ps

// A 64-byte line holds two 32-byte Keys. Each handshake supplies four nibbles.
module tm_q4_key_reader (
  input  logic clk_i, rst_n_i, start_i,
  input  logic [10:0] token_count_i,
  input  logic [31:0] keys_base_i,
  input  logic [1:0][63:0] dram_base_i,
  output logic key_valid_o,
  input  logic key_ready_i,
  output logic signed [3:0] key_o [0:3],
  output logic error_o,
  output logic [1:0][63:0] m_axi_araddr,
  output logic [1:0][7:0]  m_axi_arlen,
  output logic [1:0][2:0]  m_axi_arsize,
  output logic [1:0][1:0]  m_axi_arburst,
  output logic [1:0] m_axi_arvalid,
  input  logic [1:0] m_axi_arready,
  input  logic [1:0][511:0] m_axi_rdata,
  input  logic [1:0][1:0] m_axi_rresp,
  input  logic [1:0] m_axi_rlast, m_axi_rvalid,
  output logic [1:0] m_axi_rready
);
  typedef enum logic [2:0] {IDLE, ADDRESS, RESPONSE, STREAM, DRAIN, FILL} state_t;
  state_t state;
  logic [25:0] line_q;
  logic [4:0] slice_q;
  logic [14:0] remaining_q;
  logic [511:0] data_q;
  wire bank = ^line_q;
  wire [15:0] slice = state == FILL ? 16'd0 : data_q[16*slice_q +: 16];
  for (genvar j=0; j<4; j++) assign key_o[j] = slice[4*j +: 4];
  assign key_valid_o = state == STREAM || state == FILL;

  for (genvar c=0; c<2; c++) begin : channel
    // dram_base_i is the active command's snapshot, stable until completion.
    assign m_axi_araddr[c] = dram_base_i[c] + {33'd0, line_q[25:1], 6'd0};
    assign m_axi_arlen[c] = 8'd0;
    assign m_axi_arsize[c] = 3'd6;
    assign m_axi_arburst[c] = 2'b01;
    assign m_axi_arvalid[c] = state == ADDRESS && bank == c;
    assign m_axi_rready[c] = (state == RESPONSE || state == DRAIN) && bank == c;
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      state <= IDLE;
      error_o <= 1'b0;
    end else case (state)
      IDLE: if (start_i) begin
        error_o <= 1'b0;
        line_q <= keys_base_i[31:6];
        slice_q <= {keys_base_i[5], 4'b0};
        remaining_q <= {token_count_i, 4'b0};
        if (token_count_i != 0) state <= ADDRESS;
      end
      ADDRESS: if (m_axi_arready[bank]) state <= RESPONSE;
      RESPONSE: if (m_axi_rvalid[bank]) begin
        if (m_axi_rresp[bank] == 0 && m_axi_rlast[bank]) state <= STREAM;
        else begin
          error_o <= 1'b1;
          state <= m_axi_rlast[bank] ? FILL : DRAIN;
        end
      end
      DRAIN: if (m_axi_rvalid[bank] && m_axi_rlast[bank]) state <= FILL;
      // On a read error, finish the matcher's input with zeros and let all its
      // writes drain. The host sees an error and must discard these tables.
      STREAM, FILL: if (key_ready_i) begin
        remaining_q <= remaining_q - 1'b1;
        slice_q <= slice_q + 1'b1;
        if (remaining_q == 1) state <= IDLE;
        else if (state == STREAM && slice_q == 31) begin
          line_q <= line_q + 1'b1;
          state <= ADDRESS;
        end
      end
      default: state <= IDLE;
    endcase
  end
  always_ff @(posedge clk_i)
    if (state == RESPONSE && m_axi_rvalid[bank]) data_q <= m_axi_rdata[bank];
endmodule
