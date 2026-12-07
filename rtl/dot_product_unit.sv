`timescale 1ns/1ps

// Dot-Product Unit (DPU): the same four multipliers execute either a dot or a norm.
// Products, balanced reduction, and accumulation have separate clock edges.
// The fixed pipeline accepts four features on every valid input cycle.
module paper_dot_product_unit #(
  parameter int unsigned LANES = 4
) (
  // Clock and reset.
  input  logic               clk_i,
  input  logic               rst_n_i,

  // Packet control. START precedes the first valid beat; LAST marks its end.
  input  logic               start_i,
  input  logic               valid_i,
  input  logic               last_i,
  input  logic signed [3:0]  a_i [0:LANES-1],
  input  logic signed [3:0]  b_i [0:LANES-1],

  // Result remains stable until the next packet starts.
  output logic               valid_o,
  output logic signed [14:0] result_o
);

  localparam int unsigned PRODUCT_BITS = 8;
  localparam int unsigned PAIR_BITS    = 9;
  localparam int unsigned GROUP_BITS   = 10;
  localparam int unsigned ACC_BITS     = 15;

  logic signed [PRODUCT_BITS-1:0] product_reg [0:LANES-1];
  logic signed [PAIR_BITS-1:0]    pair_reg [0:1];
  logic signed [GROUP_BITS-1:0]   group_reg;
  logic signed [ACC_BITS-1:0]     accumulator_reg;
  logic [2:0]                   valid_pipe_reg;
  logic [2:0]                   last_pipe_reg;
  logic signed [ACC_BITS-1:0]    group_extended;
  logic signed [ACC_BITS-1:0]    accumulator_next;

  assign group_extended   = {{(ACC_BITS-GROUP_BITS){group_reg[GROUP_BITS-1]}}, group_reg};
  assign accumulator_next = accumulator_reg + group_extended;

  // Payload registers are owned exclusively by valid_pipe_reg. They are never
  // observed before a valid beat, so no data reset or power-on init is needed.
  for (genvar lane = 0; lane < LANES; lane++) begin : g_product
    always_ff @(posedge clk_i) begin
      if (valid_i) begin
        product_reg[lane] <= a_i[lane] * b_i[lane];
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (valid_pipe_reg[0]) begin
      pair_reg[0] <= $signed({product_reg[0][PRODUCT_BITS-1], product_reg[0]}) +
                     $signed({product_reg[1][PRODUCT_BITS-1], product_reg[1]});
      pair_reg[1] <= $signed({product_reg[2][PRODUCT_BITS-1], product_reg[2]}) +
                     $signed({product_reg[3][PRODUCT_BITS-1], product_reg[3]});
    end
    if (valid_pipe_reg[1]) begin
      group_reg <= $signed({pair_reg[0][PAIR_BITS-1], pair_reg[0]}) +
                   $signed({pair_reg[1][PAIR_BITS-1], pair_reg[1]});
    end
  end

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      valid_pipe_reg <= '0;
      last_pipe_reg  <= '0;
      accumulator_reg <= '0;
      valid_o        <= 1'b0;
      result_o       <= '0;
    end else if (start_i) begin
      valid_pipe_reg <= '0;
      last_pipe_reg  <= '0;
      accumulator_reg <= '0;
      valid_o        <= 1'b0;
    end else begin
      valid_pipe_reg <= {valid_pipe_reg[1:0], valid_i};
      last_pipe_reg  <= {last_pipe_reg[1:0], valid_i && last_i};
      if (valid_pipe_reg[2]) begin
        accumulator_reg <= accumulator_next;
        if (last_pipe_reg[2]) begin
          result_o <= accumulator_next;
          valid_o  <= 1'b1;
        end
      end
    end
  end

`ifndef SYNTHESIS
  initial begin
    if (LANES != 4) $fatal(1, "The paper DPU implements exactly four feature lanes");
  end
`endif
endmodule
