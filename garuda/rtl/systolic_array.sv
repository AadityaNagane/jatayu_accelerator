// Drop-in replacement for garuda/rtl/systolic_array.sv, built on systolic_array_os.
//
// Same module name, ports and handshake as the original, so int8_mac_coprocessor.sv
// and its MATMUL_CTRL FSM work unchanged: 8 weight rows, then 8 activation columns,
// then result_valid_o with result_row_o = C[*][0], C = W x ACT.
// Unlike the original, the whole 8x8 product is computed on the real systolic array,
// and all 64 results are available on tile_o for a future wider writeback.
module systolic_array #(
    parameter int unsigned ROW_SIZE      = 8,
    parameter int unsigned COL_SIZE      = 8,
    parameter int unsigned DATA_WIDTH    = 8,
    parameter int unsigned ACC_WIDTH     = 32,
    parameter int unsigned WEIGHT_BUF_DEPTH = 256
) (
    input  logic                        clk_i,
    input  logic                        rst_ni,
    input  logic                        weight_valid_i,
    input  logic [ROW_SIZE*DATA_WIDTH-1:0] weight_row_i,
    output logic                        weight_ready_o,
    input  logic                        activation_valid_i,
    input  logic [COL_SIZE*DATA_WIDTH-1:0] activation_col_i,
    output logic                        activation_ready_o,
    output logic                        result_valid_o,
    output logic [ROW_SIZE*ACC_WIDTH-1:0] result_row_o,
    input  logic                        result_ready_i,
    input  logic                        load_weights_i,
    input  logic                        execute_i,
    input  logic                        clear_accumulators_i,
    output logic                        done_o,
    output logic [ROW_SIZE*COL_SIZE*ACC_WIDTH-1:0] tile_o
);
  localparam int DW = DATA_WIDTH, AW = ACC_WIDTH, K = COL_SIZE;  // W is ROWxK, ACT is KxCOL

  typedef enum logic [2:0] {IDLE, LOAD_W, LOAD_A, START, FEED, WAIT, OUT} st_t;
  st_t st_q;
  logic [7:0] cnt_q;
  // Packed storage: Icarus does not reliably propagate writes to 2-D unpacked arrays.
  logic [ROW_SIZE*K*DW-1:0] w_q;               // W[r][k] at (r*K + k)*DW, from weight_row_i
  logic [K*COL_SIZE*DW-1:0] a_q;               // A[k][c] at (k*COL_SIZE + c)*DW, from activation_col_i

  logic os_start, os_busy, os_done, os_valid, os_ready;
  logic [ROW_SIZE*DW-1:0] os_a;
  logic [COL_SIZE*DW-1:0] os_b;
  logic [ROW_SIZE*COL_SIZE*AW-1:0] os_c;
  logic [31:0] perf_b, perf_s;

  systolic_array_os #(.ROWS(ROW_SIZE), .COLS(COL_SIZE), .DW(DW), .AW(AW)) u_os (
    .clk_i, .rst_ni, .start_i(os_start), .k_len_i(16'(K)), .busy_o(os_busy), .done_o(os_done),
    .in_valid_i(os_valid), .in_ready_o(os_ready), .a_col_i(os_a), .b_row_i(os_b), .c_o(os_c),
    .perf_busy_cycles_o(perf_b), .perf_stall_cycles_o(perf_s));

  assign weight_ready_o     = (st_q == LOAD_W);
  assign activation_ready_o = (st_q == LOAD_A);
  assign result_valid_o     = (st_q == OUT);
  assign done_o             = (st_q == OUT) && result_ready_i;
  assign os_start           = (st_q == START);
  assign os_valid           = (st_q == FEED);
  assign tile_o             = os_c;

  for (genvar r = 0; r < ROW_SIZE; r++) begin : g_row
    assign os_a[r*DW +: DW] = w_q[(r*K + cnt_q[2:0])*DW +: DW];
    assign result_row_o[r*AW +: AW] = os_c[(r*COL_SIZE + 0)*AW +: AW];
  end
  for (genvar c = 0; c < COL_SIZE; c++) begin : g_col
    assign os_b[c*DW +: DW] = a_q[(cnt_q[2:0]*COL_SIZE + c)*DW +: DW];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= IDLE; cnt_q <= '0;
      w_q <= '0;
      a_q <= '0;
    end else begin
      case (st_q)
        IDLE: if (load_weights_i || weight_valid_i) begin st_q <= LOAD_W; cnt_q <= '0; end
              else if (execute_i || activation_valid_i) begin st_q <= LOAD_A; cnt_q <= '0; end
        LOAD_W: if (weight_valid_i) begin
          w_q[cnt_q[2:0]*K*DW +: K*DW] <= weight_row_i;
          if (cnt_q == ROW_SIZE - 1) begin st_q <= IDLE; cnt_q <= '0; end else cnt_q <= cnt_q + 1;
        end
        LOAD_A: if (activation_valid_i) begin
          for (int k = 0; k < K; k++) a_q[(k*COL_SIZE + cnt_q[2:0])*DW +: DW] <= activation_col_i[k*DW +: DW];
          if (cnt_q == COL_SIZE - 1) begin st_q <= START; cnt_q <= '0; end else cnt_q <= cnt_q + 1;
        end
        START: st_q <= FEED;
        FEED: if (os_ready) begin
          if (cnt_q == K - 1) begin st_q <= WAIT; cnt_q <= '0; end else cnt_q <= cnt_q + 1;
        end
        WAIT: if (os_done) st_q <= OUT;
        OUT:  if (result_ready_i) st_q <= IDLE;
        default: st_q <= IDLE;
      endcase
    end
  end
endmodule
