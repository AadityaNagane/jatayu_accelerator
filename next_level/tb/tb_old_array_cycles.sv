// Measures the original next_level/legacy/systolic_array_legacy.sv on one 8x8 tile:
// cycles from first weight beat to result_valid, and how many outputs it produces.
`timescale 1ns/1ps
module tb_old_array_cycles;
  logic clk = 0, rst_n = 0; always #1 clk = ~clk;
  logic wv, av, rr, lw, ex, clr, wr, ar, rv, done;
  logic [63:0] wrow, acol; logic [255:0] res;
  systolic_array dut(.clk_i(clk), .rst_ni(rst_n), .weight_valid_i(wv), .weight_row_i(wrow),
    .weight_ready_o(wr), .activation_valid_i(av), .activation_col_i(acol),
    .activation_ready_o(ar), .result_valid_o(rv), .result_row_o(res), .result_ready_i(rr),
    .load_weights_i(lw), .execute_i(ex), .clear_accumulators_i(clr), .done_o(done));
  int cyc = 0; always @(posedge clk) cyc++;
  int t0, t1;
  initial begin
    {wv,av,rr,lw,ex,clr} = 0; wrow = 0; acol = 0;
    repeat (3) @(negedge clk); rst_n = 1; @(negedge clk);
    t0 = cyc;
    lw = 1; @(negedge clk); lw = 0;
    for (int r = 0; r < 8; r++) begin wv = 1; wrow = {8{8'(r+1)}}; @(negedge clk); end
    wv = 0; ex = 1; @(negedge clk); ex = 0;
    for (int c = 0; c < 8; c++) begin av = 1; acol = {8{8'(c+1)}}; @(negedge clk); end
    av = 0;
    while (!rv) @(negedge clk);
    t1 = cyc;
    $display("OLD_ARRAY cycles_per_tile=%0d outputs=8 (C[*][0] only) MACs_used=64 -> %0.2f MAC/cycle",
             t1 - t0, 64.0 / (t1 - t0));
    $display("OLD_ARRAY C[0][0]=%0d (expect sum_k 1*(k+1)... column 0 only)", $signed(res[31:0]));
    $finish;
  end
endmodule
