`timescale 1ns/1ps

// Cache Management Unit (CMU): two-entry First-Hit/INT4-center cache.  Cache state is updated as a narrow row
// stream: UPDATE_LANES features per clock, rather than as a 64-feature-wide
// register write.  A hit keeps first_q4 and writes
// center_q4=(first_q4+row_q4)>>>1; a miss stores row_q4 in both fields.
// The router starts the next match only after the Stage-2 norm is committed.
module paper_anchor_mru_cache #(
  parameter int unsigned FEATURE_COUNT = 64,
  parameter int unsigned UPDATE_LANES = 4,
  parameter int unsigned TOKEN_ID_WIDTH = 11,
  parameter int unsigned CLUSTER_ID_WIDTH = 11,
  parameter int unsigned UPDATE_GROUP_COUNT = FEATURE_COUNT / UPDATE_LANES,
  parameter int unsigned UPDATE_GROUP_INDEX_WIDTH =
    (UPDATE_GROUP_COUNT <= 1) ? 1 : $clog2(UPDATE_GROUP_COUNT)
) (
  output logic update_way_o,
  output logic signed [3:0] update_center_q4_o [0:UPDATE_LANES-1],
  input  logic                                 clk_i,
  input  logic                                 rst_n_i,

  input  logic                                 layer_clear_valid_i,
  output logic                                 layer_clear_ready_o,

  // Stable snapshot interface for the preceding compare transaction.
  input  logic                                 snapshot_valid_i,
  output logic                                 snapshot_ready_o,
  output logic                                 way0_valid_o,
  output logic                                 way0_accept_o,
  output logic [CLUSTER_ID_WIDTH-1:0]          way0_cluster_id_o,
  output logic signed [3:0]                    way0_first_q4_o [0:FEATURE_COUNT-1],
  output logic signed [3:0]                    way0_center_q4_o [0:FEATURE_COUNT-1],
  output logic                                 way1_valid_o,
  output logic                                 way1_accept_o,
  output logic [CLUSTER_ID_WIDTH-1:0]          way1_cluster_id_o,
  output logic signed [3:0]                    way1_first_q4_o [0:FEATURE_COUNT-1],
  output logic signed [3:0]                    way1_center_q4_o [0:FEATURE_COUNT-1],
  output logic                                 mru_way_o,
  output logic [CLUSTER_ID_WIDTH-1:0]          cluster_count_o,

  // Decision start.  The following UPDATE_GROUP_COUNT narrow row transfers
  // commit the chosen hit/miss cache update.
  input  logic                                 update_valid_i,
  output logic                                 update_ready_o,
  input  logic [1:0]                           update_op_i,
  input  logic [TOKEN_ID_WIDTH-1:0]            update_token_i,
  input  logic                                 update_row_valid_i,
  output logic                                 update_row_ready_o,
  input  logic signed [3:0]                    update_row_q4_i [0:UPDATE_LANES-1],

  output logic                                 assignment_valid_o,
  input  logic                                 assignment_ready_i,
  output logic [TOKEN_ID_WIDTH-1:0]            assignment_token_o,
  output logic [CLUSTER_ID_WIDTH-1:0]          assignment_cluster_id_o
);

  localparam logic [1:0] UPDATE_MISS = 2'd0;
  localparam logic [1:0] UPDATE_HIT_WAY0 = 2'd1;
  localparam logic [1:0] UPDATE_HIT_WAY1 = 2'd2;

  typedef enum logic [1:0] {
    CACHE_IDLE   = 2'd0,
    CACHE_UPDATE = 2'd1,
    CACHE_ASSIGN = 2'd2
  } cache_state_t;

  cache_state_t state_q;
  logic                                 way0_valid_q;
  logic [CLUSTER_ID_WIDTH-1:0]          way0_cluster_id_q;
  logic signed [3:0]                    way0_first_q4_q [0:FEATURE_COUNT-1];
  logic signed [3:0]                    way0_center_q4_q [0:FEATURE_COUNT-1];
  logic                                 way1_valid_q;
  logic [CLUSTER_ID_WIDTH-1:0]          way1_cluster_id_q;
  logic signed [3:0]                    way1_first_q4_q [0:FEATURE_COUNT-1];
  logic signed [3:0]                    way1_center_q4_q [0:FEATURE_COUNT-1];
  logic [CLUSTER_ID_WIDTH-1:0]          next_cluster_id_q;
  logic                                 mru_way_q;
  // Reserve the incoming member at update START, before the next overlapped
  // compare snapshots metadata. Incrementing only at assignment commit would
  // let token 256 observe the stale size 254 and join an already-full group.
  logic [7:0]                           way0_size_q;
  logic [7:0]                           way1_size_q;

  logic [1:0]                           update_op_q;
  logic                                 update_target_way_q;
  logic [UPDATE_GROUP_INDEX_WIDTH-1:0]  update_group_q;
  logic [TOKEN_ID_WIDTH-1:0]            assignment_token_q;
  logic [CLUSTER_ID_WIDTH-1:0]          assignment_cluster_id_q;
  logic                                 miss_target_way;
  logic                                 update_target_way;
  logic                                 updated_group_full;
  logic [CLUSTER_ID_WIDTH-1:0]          update_cluster_id;
  logic                                 update_start_fire;
  logic                                 update_row_fire;

  // Anchor-half averager: five-bit signed sum, arithmetic right shift to INT4.
  function automatic logic signed [3:0] updated_center_of(
    input logic signed [3:0] first_q4, row_q4
  );
    logic signed [4:0] sum;
    begin sum = {first_q4[3],first_q4} + {row_q4[3],row_q4};
      updated_center_of = sum[4:1]; // Explicit arithmetic-shift result, including negative odd sums.
    end
  endfunction

  assign miss_target_way = !way0_valid_q ? 1'b0 :
                           !way1_valid_q ? 1'b1 : ~mru_way_q;
  always_comb begin
    update_target_way = miss_target_way;
    update_cluster_id = next_cluster_id_q;
    case (update_op_i)
      UPDATE_HIT_WAY0: begin
        update_target_way = 1'b0;
        update_cluster_id = way0_cluster_id_q;
      end
      UPDATE_HIT_WAY1: begin
        update_target_way = 1'b1;
        update_cluster_id = way1_cluster_id_q;
      end
      default: begin
      end
    endcase
  end

  assign layer_clear_ready_o = (state_q == CACHE_IDLE);
  assign update_ready_o = (state_q == CACHE_IDLE) && !layer_clear_valid_i &&
                          !snapshot_valid_i;
  assign snapshot_ready_o = ((state_q == CACHE_IDLE) && !layer_clear_valid_i &&
                             !update_valid_i) || (state_q == CACHE_UPDATE);
  assign update_start_fire = update_valid_i && update_ready_o;
  assign update_row_ready_o = (state_q == CACHE_UPDATE);
  assign update_row_fire = update_row_valid_i && update_row_ready_o;

  assign way0_valid_o = ((state_q == CACHE_UPDATE) && (update_op_q == UPDATE_MISS) &&
                         !update_target_way_q) ? 1'b1 : way0_valid_q;
  assign way0_cluster_id_o = ((state_q == CACHE_UPDATE) &&
                              (update_op_q == UPDATE_MISS) && !update_target_way_q) ?
                             assignment_cluster_id_q : way0_cluster_id_q;
  assign way1_valid_o = ((state_q == CACHE_UPDATE) && (update_op_q == UPDATE_MISS) &&
                         update_target_way_q) ? 1'b1 : way1_valid_q;
  assign way1_cluster_id_o = ((state_q == CACHE_UPDATE) &&
                              (update_op_q == UPDATE_MISS) && update_target_way_q) ?
                             assignment_cluster_id_q : way1_cluster_id_q;
  assign mru_way_o = (state_q == CACHE_UPDATE) ? update_target_way_q : mru_way_q;
  assign way0_accept_o = way0_valid_o && (way0_size_q != 8'hff);
  assign way1_accept_o = way1_valid_o && (way1_size_q != 8'hff);
  assign cluster_count_o = next_cluster_id_q;
  assign assignment_valid_o = (state_q == CACHE_ASSIGN);
  assign assignment_token_o = assignment_token_q;
  assign assignment_cluster_id_o = assignment_cluster_id_q;

  assign update_way_o = update_target_way_q;
  assign updated_group_full = update_target_way_q ? (way1_size_q == 8'hff) :
                                                    (way0_size_q == 8'hff);
  for (genvar u=0;u<UPDATE_LANES;u++) begin : g_averager_stream
    assign update_center_q4_o[u] = update_op_q == UPDATE_MISS ? update_row_q4_i[u] :
      updated_center_of(update_target_way_q ? way1_first_q4_q[update_group_q*UPDATE_LANES+u] :
          way0_first_q4_q[update_group_q*UPDATE_LANES+u], update_row_q4_i[u]);
  end
  genvar gen_feature_index;
  generate
    for (gen_feature_index = 0;
         gen_feature_index < FEATURE_COUNT;
         gen_feature_index = gen_feature_index + 1) begin : g_snapshot_output
      assign way0_first_q4_o[gen_feature_index] = way0_first_q4_q[gen_feature_index];
      assign way0_center_q4_o[gen_feature_index] =
        way0_center_q4_q[gen_feature_index];
      assign way1_first_q4_o[gen_feature_index] = way1_first_q4_q[gen_feature_index];
      assign way1_center_q4_o[gen_feature_index] = way1_center_q4_q[gen_feature_index];
    end
  endgenerate

  always_ff @(posedge clk_i or negedge rst_n_i) begin
    if (!rst_n_i) begin
      state_q <= CACHE_IDLE;
      way0_valid_q <= 1'b0;
      way0_cluster_id_q <= '0;
      way1_valid_q <= 1'b0;
      way1_cluster_id_q <= '0;
      next_cluster_id_q <= '0;
      mru_way_q <= 1'b0;
      way0_size_q <= '0;
      way1_size_q <= '0;
      update_op_q <= UPDATE_MISS;
      update_target_way_q <= 1'b0;
      update_group_q <= '0;
      assignment_token_q <= '0;
      assignment_cluster_id_q <= '0;
      for (int feature_index = 0;
           feature_index < FEATURE_COUNT;
           feature_index = feature_index + 1) begin
        way0_first_q4_q[feature_index] <= '0;
        way0_center_q4_q[feature_index] <= '0;
        way1_first_q4_q[feature_index] <= '0;
        way1_center_q4_q[feature_index] <= '0;
      end
    end else begin
      case (state_q)
        CACHE_IDLE: begin
          if (layer_clear_valid_i && layer_clear_ready_o) begin
            way0_valid_q <= 1'b0;
            way0_cluster_id_q <= '0;
            way1_valid_q <= 1'b0;
            way1_cluster_id_q <= '0;
            next_cluster_id_q <= '0;
            mru_way_q <= 1'b0;
            way0_size_q <= '0;
            way1_size_q <= '0;
          end else if (update_start_fire) begin
            if (!update_target_way)
              way0_size_q <= (update_op_i == UPDATE_MISS) ? 8'd1 : way0_size_q + 8'd1;
            else
              way1_size_q <= (update_op_i == UPDATE_MISS) ? 8'd1 : way1_size_q + 8'd1;
            update_op_q <= update_op_i;
            update_target_way_q <= update_target_way;
            update_group_q <= '0;
            assignment_token_q <= update_token_i;
            assignment_cluster_id_q <= update_cluster_id;
            state_q <= CACHE_UPDATE;
          end
        end

        CACHE_UPDATE: begin
          if (update_row_fire) begin
            for (int lane_index = 0;
                 lane_index < UPDATE_LANES;
                 lane_index = lane_index + 1) begin
              if (update_op_q == UPDATE_MISS) begin
                if (!update_target_way_q) begin
                  way0_first_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <= update_row_q4_i[lane_index];
                  way0_center_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <=
                    update_row_q4_i[lane_index];
                end else begin
                  way1_first_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <= update_row_q4_i[lane_index];
                  way1_center_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <=
                    update_row_q4_i[lane_index];
                end
              end else if (!update_target_way_q) begin
                way0_center_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <= updated_center_of(
                  way0_first_q4_q[(update_group_q * UPDATE_LANES) + lane_index], update_row_q4_i[lane_index]
                );
              end else begin
                way1_center_q4_q[(update_group_q * UPDATE_LANES) + lane_index] <= updated_center_of(
                  way1_first_q4_q[(update_group_q * UPDATE_LANES) + lane_index], update_row_q4_i[lane_index]
                );
              end
            end

            if (update_group_q == UPDATE_GROUP_INDEX_WIDTH'(UPDATE_GROUP_COUNT - 1)) begin
              // Size was reserved at update start. Release a 255-member group
              // now so the next miss keeps the other active group in cache.
              mru_way_q <= updated_group_full ? ~update_target_way_q : update_target_way_q;
              if (updated_group_full) begin
                if (update_target_way_q) way1_valid_q <= 1'b0;
                else                     way0_valid_q <= 1'b0;
              end else if (update_op_q == UPDATE_MISS) begin
                next_cluster_id_q <= next_cluster_id_q + 1'b1;
                if (!update_target_way_q) begin
                  way0_valid_q <= 1'b1;
                  way0_cluster_id_q <= assignment_cluster_id_q;
                end else begin
                  way1_valid_q <= 1'b1;
                  way1_cluster_id_q <= assignment_cluster_id_q;
                end
              end
              state_q <= CACHE_ASSIGN;
            end else begin
              update_group_q <= update_group_q + 1'b1;
            end
          end
        end

        CACHE_ASSIGN: begin
          if (assignment_ready_i) begin
            state_q <= CACHE_IDLE;
          end
        end

        default: state_q <= CACHE_IDLE;
      endcase
    end
  end

endmodule
