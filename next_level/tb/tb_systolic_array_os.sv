// Self-checking testbench for systolic_array_os.
// Random A/B tiles, several K values, with and without input stalls.
// Reports cycles per tile and achieved MACs/cycle.
`timescale 1ns/1ps
module tb_systolic_array_os;
`ifndef SA_N
  `define SA_N 8
`endif
  localparam int ROWS = `SA_N, COLS = `SA_N, DW = 8, AW = 32, KMAX = 1024;

  logic clk = 0, rst_n = 0;
  always #1 clk = ~clk;

  logic start, busy, done, in_valid, in_ready;
  logic [15:0] k_len;
  logic [ROWS*DW-1:0] a_col;
  logic [COLS*DW-1:0] b_row;
  logic [ROWS*COLS*AW-1:0] c;
  logic [31:0] perf_busy, perf_stall;

  systolic_array_os #(.ROWS(ROWS), .COLS(COLS), .DW(DW), .AW(AW)) dut (
    .clk_i(clk), .rst_ni(rst_n), .start_i(start), .k_len_i(k_len),
    .busy_o(busy), .done_o(done), .in_valid_i(in_valid), .in_ready_o(in_ready),
    .a_col_i(a_col), .b_row_i(b_row), .c_o(c),
    .perf_busy_cycles_o(perf_busy), .perf_stall_cycles_o(perf_stall));

  logic signed [7:0]  A [ROWS][KMAX];
  logic signed [7:0]  B [KMAX][COLS];
  logic signed [31:0] ref_c [ROWS][COLS];
  int errors = 0, tiles = 0;

  task automatic run_tile(input int K, input int stall_pct, input bit extreme);
    int k, cyc;
    // random operands (optionally saturated -128/127 to stress sign handling)
    for (int i = 0; i < ROWS; i++) for (int kk = 0; kk < K; kk++)
      A[i][kk] = extreme ? (($urandom & 1) ? -128 : 127) : $urandom;
    for (int kk = 0; kk < K; kk++) for (int j = 0; j < COLS; j++)
      B[kk][j] = extreme ? (($urandom & 1) ? -128 : 127) : $urandom;
    for (int i = 0; i < ROWS; i++) for (int j = 0; j < COLS; j++) begin
      ref_c[i][j] = 0;
      // via int temporaries: Icarus 13 loses operand signedness in this expression
      for (int kk = 0; kk < K; kk++) begin
        int av, bv;
        av = A[i][kk]; bv = B[kk][j];
        ref_c[i][j] += av * bv;
      end
    end

    @(negedge clk); start = 1; k_len = K;
    @(negedge clk); start = 0;
    k = 0; cyc = 1;
    while (!done) begin
      if (in_ready && k < K && ($urandom % 100) >= stall_pct) begin
        in_valid = 1;
        for (int i = 0; i < ROWS; i++) a_col[i*DW +: DW] = A[i][k];
        for (int j = 0; j < COLS; j++) b_row[j*DW +: DW] = B[k][j];
      end else begin
        in_valid = 0;
        a_col = 'x; b_row = 'x;            // garbage must be ignored
      end
      @(posedge clk);
      if (in_valid && in_ready) k++;
      @(negedge clk);
      cyc++;
    end
    in_valid = 0;
    for (int i = 0; i < ROWS; i++) for (int j = 0; j < COLS; j++)
      if ($signed(c[(i*COLS+j)*AW +: AW]) !== ref_c[i][j]) begin
        if (errors < 10) $display("MISMATCH K=%0d C[%0d][%0d] got %0d exp %0d",
                                  K, i, j, $signed(c[(i*COLS+j)*AW +: AW]), ref_c[i][j]);
        errors++;
      end
    tiles++;
    $display("tile K=%4d stall=%2d%% extreme=%0d : %5d cycles (perf busy=%0d stall=%0d) -> %6.2f MAC/cycle",
             K, stall_pct, extreme, cyc, perf_busy, perf_stall,
             real'(ROWS*COLS*K) / real'(cyc));
  endtask

  initial begin
    start = 0; in_valid = 0; k_len = 0; a_col = 0; b_row = 0;
    repeat (3) @(negedge clk); rst_n = 1;
    run_tile(1,    0, 0);
    run_tile(8,    0, 0);
    run_tile(37,   0, 0);
    run_tile(64,   0, 1);
    run_tile(128,  0, 0);
    run_tile(128, 30, 0);
    run_tile(896,  0, 0);
    run_tile(896,  0, 1);
    run_tile(1000, 20, 0);
    for (int n = 0; n < 20; n++) run_tile(1 + $urandom % 300, $urandom % 50, 0);
    if (errors == 0) $display("PASS: %0d tiles, all %0d outputs bit-exact", tiles, tiles*ROWS*COLS);
    else             $display("FAIL: %0d mismatches", errors);
    $finish;
  end

  initial begin #20000000; $display("FAIL: timeout"); $finish; end
endmodule
