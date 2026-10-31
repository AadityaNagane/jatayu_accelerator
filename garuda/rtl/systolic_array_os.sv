// Output-stationary ROWS x COLS INT8 systolic array (JATAYU next-level core).
//
// Computes one output tile C[ROWS][COLS] = A[ROWS][K] * B[K][COLS] for any K.
// Every step the caller presents one aligned column of A (a_col_i = A[*][k]) and
// one aligned row of B (b_row_i = B[k][*]). Internal triangular delay lines add the
// diagonal skew, so element k of row i and column j meet in PE(i,j) at step k+i+j.
// After the K-th vector the array flushes itself for ROWS+COLS-1 steps and pulses
// done_o; c_o then holds the tile until the next start_i.
//
// Cost per tile: K + ROWS + COLS cycles for ROWS*COLS*K MACs, so utilisation
// approaches 100% as K grows (K = 896 for Qwen2.5-0.5B hidden size -> ~98%).
// Holding in_valid_i low stalls the whole array without losing state.
module systolic_array_os #(
    parameter int ROWS = 8,
    parameter int COLS = 8,
    parameter int DW   = 8,
    parameter int AW   = 32,
    parameter int KW   = 16          // width of the K counter
) (
    input  logic                       clk_i,
    input  logic                       rst_ni,
    // tile control
    input  logic                       start_i,      // clears accumulators, latches k_len_i
    input  logic [KW-1:0]              k_len_i,      // reduction length K (>= 1)
    output logic                       busy_o,
    output logic                       done_o,       // 1-cycle pulse, c_o valid from here
    // operand stream (one k-slice per accepted beat)
    input  logic                       in_valid_i,
    output logic                       in_ready_o,
    input  logic [ROWS*DW-1:0]         a_col_i,      // A[i][k] at bits i*DW
    input  logic [COLS*DW-1:0]         b_row_i,      // B[k][j] at bits j*DW
    // result tile, C[i][j] at bits (i*COLS+j)*AW
    output logic [ROWS*COLS*AW-1:0]    c_o,
    // performance counters (cleared on start)
    output logic [31:0]                perf_busy_cycles_o,
    output logic [31:0]                perf_stall_cycles_o
);
  localparam int FLUSH = ROWS + COLS - 1;  // skew, plus one for the PE product register

  typedef enum logic [1:0] {S_IDLE, S_FEED, S_FLUSH} state_t;
  state_t state_q;
  logic [KW-1:0] k_len_q, k_cnt_q;
  logic [KW-1:0] fl_cnt_q;

  // One "step" moves every operand one PE forward.
  logic step;
  assign in_ready_o = (state_q == S_FEED);
  assign step       = (state_q == S_FEED && in_valid_i) || (state_q == S_FLUSH);
  assign busy_o     = (state_q != S_IDLE);

  // During flush, zeros are injected so the tail drains without adding anything.
  logic feeding;
  assign feeding = (state_q == S_FEED);

  // ---------------------------------------------------------------- control
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q  <= S_IDLE;
      k_len_q  <= '0;
      k_cnt_q  <= '0;
      fl_cnt_q <= '0;
      done_o   <= 1'b0;
      perf_busy_cycles_o  <= '0;
      perf_stall_cycles_o <= '0;
    end else begin
      done_o <= 1'b0;
      if (busy_o) perf_busy_cycles_o <= perf_busy_cycles_o + 1;
      if (state_q == S_FEED && !in_valid_i) perf_stall_cycles_o <= perf_stall_cycles_o + 1;
      case (state_q)
        S_IDLE: if (start_i) begin
          state_q  <= S_FEED;
          k_len_q  <= k_len_i;
          k_cnt_q  <= '0;
          perf_busy_cycles_o  <= '0;
          perf_stall_cycles_o <= '0;
        end
        S_FEED: if (in_valid_i) begin
          if (k_cnt_q == k_len_q - 1) begin
            state_q  <= S_FLUSH;
            fl_cnt_q <= '0;
          end
          k_cnt_q <= k_cnt_q + 1;
        end
        S_FLUSH: begin
          if (fl_cnt_q == KW'(FLUSH)) begin
            state_q <= S_IDLE;
            done_o  <= 1'b1;
          end
          fl_cnt_q <= fl_cnt_q + 1;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

  logic clr;
  assign clr = (state_q == S_IDLE) && start_i;

  // ---------------------------------------------------------------- skew lines
  // Row i of A is delayed i steps; column j of B is delayed j steps.
  logic signed [DW-1:0] a_edge [ROWS];
  logic signed [DW-1:0] b_edge [COLS];

  genvar i, j, d;
  generate
    for (i = 0; i < ROWS; i++) begin : g_askew
      logic signed [DW-1:0] in_val;
      assign in_val = feeding ? $signed(a_col_i[i*DW +: DW]) : '0;
      if (i == 0) begin : g_nodelay
        assign a_edge[i] = in_val;
      end else begin : g_delay
        logic signed [DW-1:0] sr [i];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            for (int t = 0; t < i; t++) sr[t] <= '0;
          end else if (clr) begin
            for (int t = 0; t < i; t++) sr[t] <= '0;
          end else if (step) begin
            sr[0] <= in_val;
            for (int t = 1; t < i; t++) sr[t] <= sr[t-1];
          end
        end
        assign a_edge[i] = sr[i-1];
      end
    end
    for (j = 0; j < COLS; j++) begin : g_bskew
      logic signed [DW-1:0] in_val;
      assign in_val = feeding ? $signed(b_row_i[j*DW +: DW]) : '0;
      if (j == 0) begin : g_nodelay
        assign b_edge[j] = in_val;
      end else begin : g_delay
        logic signed [DW-1:0] sr [j];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            for (int t = 0; t < j; t++) sr[t] <= '0;
          end else if (clr) begin
            for (int t = 0; t < j; t++) sr[t] <= '0;
          end else if (step) begin
            sr[0] <= in_val;
            for (int t = 1; t < j; t++) sr[t] <= sr[t-1];
          end
        end
        assign b_edge[j] = sr[j-1];
      end
    end
  endgenerate

  // ---------------------------------------------------------------- PE mesh
  logic signed [DW-1:0] a_w [ROWS][COLS+1];   // a_w[i][j] feeds PE(i,j) from the west
  logic signed [DW-1:0] b_n [ROWS+1][COLS];   // b_n[i][j] feeds PE(i,j) from the north
  logic signed [AW-1:0] acc [ROWS][COLS];

  generate
    for (i = 0; i < ROWS; i++) begin : g_west
      assign a_w[i][0] = a_edge[i];
    end
    for (j = 0; j < COLS; j++) begin : g_north
      assign b_n[0][j] = b_edge[j];
    end
    for (i = 0; i < ROWS; i++) begin : g_row
      for (j = 0; j < COLS; j++) begin : g_col
        systolic_pe_os #(.DW(DW), .AW(AW)) u_pe (
          .clk_i, .rst_ni,
          .en_i (step),
          .clr_i(clr),
          .a_i  (a_w[i][j]),
          .b_i  (b_n[i][j]),
          .a_o  (a_w[i][j+1]),
          .b_o  (b_n[i+1][j]),
          .acc_o(acc[i][j])
        );
        assign c_o[(i*COLS+j)*AW +: AW] = acc[i][j];
      end
    end
  endgenerate

endmodule
