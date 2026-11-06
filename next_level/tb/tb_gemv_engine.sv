// Self-checking testbench for gemv_engine (INT8 and INT4 builds via +define+INT4).
`timescale 1ns/1ps
module tb_gemv_engine;
// +define+PS: precision-scalable build, 128 INT4 lanes or 64 INT8 lanes chosen per run.
`ifdef PS
  localparam int WBITS = 4, LANES = 128;
  localparam bit PSB = 1;
`elsif INT4
  localparam int WBITS = 4, LANES = 64;
  localparam bit PSB = 0;
`else
  localparam int WBITS = 8, LANES = 64;
  localparam bit PSB = 0;
`endif
  localparam int AW = 32, KMAX = 4864;
  logic int4 = 1;
  logic clk = 0, rst_n = 0; always #1 clk = ~clk;
  logic start, busy, done, in_valid, in_ready;
  logic [15:0] k_len;
  logic signed [7:0] x;
  logic [LANES*WBITS-1:0] w;
  logic [LANES*AW-1:0] y;
  logic [31:0] perf;
  gemv_engine #(.LANES(LANES), .WBITS(WBITS), .PS(PSB)) dut(.clk_i(clk), .rst_ni(rst_n), .start_i(start),
    .k_len_i(k_len), .int4_i(int4), .busy_o(busy), .done_o(done), .in_valid_i(in_valid), .in_ready_o(in_ready),
    .x_i(x), .w_i(w), .y_o(y), .perf_busy_cycles_o(perf));

  int X [KMAX];
  int W [KMAX][LANES];
  int ref_y [LANES];
  int errors = 0, runs = 0;

  task automatic run(input int K, input int stall_pct);
    int k, cyc, lim, lanes;
    if (PSB) int4 = $urandom % 2;
    lim = (PSB && !int4) ? 128 : 1 << (WBITS - 1);
    lanes = (PSB && !int4) ? LANES / 2 : LANES;
    for (int kk = 0; kk < K; kk++) begin
      X[kk] = int'($urandom % 256) - 128;
      for (int n = 0; n < LANES; n++) W[kk][n] = (n < lanes) ? int'($urandom % (2*lim)) - lim : 0;
    end
    for (int n = 0; n < LANES; n++) begin
      ref_y[n] = 0;
      for (int kk = 0; kk < K; kk++) ref_y[n] += X[kk] * W[kk][n];
    end
    @(negedge clk); start = 1; k_len = K; @(negedge clk); start = 0;
    k = 0; cyc = 1;
    while (!done) begin
      if (in_ready && k < K && ($urandom % 100) >= stall_pct) begin
        in_valid = 1; x = X[k];
        if (PSB && !int4) for (int n = 0; n < LANES / 2; n++) w[n*8 +: 8] = W[k][n];
        else for (int n = 0; n < LANES; n++) w[n*WBITS +: WBITS] = W[k][n];
      end else begin in_valid = 0; x = 'x; w = 'x; end
      @(posedge clk); if (in_valid && in_ready) k++; @(negedge clk); cyc++;
    end
    in_valid = 0;
    for (int n = 0; n < LANES; n++) if ($signed(y[n*AW +: AW]) != ref_y[n]) begin
      if (errors < 5) $display("MISMATCH K=%0d lane %0d got %0d exp %0d", K, n, $signed(y[n*AW +: AW]), ref_y[n]);
      errors++;
    end
    runs++;
    $display("gemv %0s K=%4d stall=%2d%% : %5d cycles -> %6.2f MAC/cycle", (PSB && !int4) ? "PS INT8" : (PSB ? "PS INT4" : (WBITS == 4 ? "INT4" : "INT8")),
             K, stall_pct, cyc, real'(lanes*K)/real'(cyc));
  endtask

  initial begin
    start = 0; in_valid = 0; k_len = 0; x = 0; w = 0;
    repeat (3) @(negedge clk); rst_n = 1;
    run(1, 0); run(896, 0); run(4864, 0); run(896, 25);
    for (int i = 0; i < 10; i++) run(1 + $urandom % 1000, $urandom % 40);
    if (errors == 0) $display("PASS: %0s %0d runs, %0d lane results bit-exact", PSB ? "precision-scalable INT4/INT8" : (WBITS == 4 ? "INT4" : "INT8"), runs, runs*LANES);
    else $display("FAIL: %0d mismatches", errors);
    $finish;
  end
endmodule
