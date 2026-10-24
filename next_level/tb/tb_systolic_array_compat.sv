// Value check for the drop-in adapter: old handshake in, full W x ACT out.
`timescale 1ns/1ps
module tb_systolic_array_compat;
  logic clk = 0, rst_n = 0; always #1 clk = ~clk;
  logic wv=0, av=0, lw=0, ex=0, clr=0, wr, ar, rv, done;
  logic [63:0] wrow=0, acol=0; logic [255:0] res; logic [2047:0] tile;
  systolic_array dut(.clk_i(clk), .rst_ni(rst_n), .weight_valid_i(wv), .weight_row_i(wrow), .weight_ready_o(wr),
    .activation_valid_i(av), .activation_col_i(acol), .activation_ready_o(ar), .result_valid_o(rv),
    .result_row_o(res), .result_ready_i(1'b1), .load_weights_i(lw), .execute_i(ex),
    .clear_accumulators_i(clr), .done_o(done), .tile_o(tile));
  int W[8][8], A[8][8], errors = 0, cyc;
  initial begin
    repeat (3) @(negedge clk); rst_n = 1;
    for (int t = 0; t < 5; t++) begin
      for (int i = 0; i < 8; i++) for (int j = 0; j < 8; j++) begin W[i][j] = int'($urandom%256)-128; A[i][j] = int'($urandom%256)-128; end
      @(negedge clk); lw = 1; @(negedge clk); lw = 0;
      for (int r = 0; r < 8; r++) begin wv = 1; for (int k = 0; k < 8; k++) wrow[k*8 +: 8] = W[r][k]; while (!wr) @(negedge clk); @(negedge clk); end
      wv = 0; @(negedge clk); ex = 1; @(negedge clk); ex = 0; cyc = 0;
      for (int c = 0; c < 8; c++) begin av = 1; for (int k = 0; k < 8; k++) acol[k*8 +: 8] = A[k][c]; while (!ar) @(negedge clk); @(negedge clk); end
      av = 0;
      while (!rv) begin @(negedge clk); cyc++; end
      for (int r = 0; r < 8; r++) for (int c = 0; c < 8; c++) begin
        int e; e = 0; for (int k = 0; k < 8; k++) e += W[r][k] * A[k][c];
        if ($signed(tile[(r*8+c)*32 +: 32]) != e) errors++;
        if (c == 0 && $signed(res[r*32 +: 32]) != e) errors++;
      end
      @(negedge clk);
    end
    $display("compat: %0d cycles from last activation to result", cyc);
    if (errors == 0) $display("PASS: 5 tiles, 320 tile outputs + 40 result_row outputs bit-exact"); else $display("FAIL: %0d", errors);
    $finish;
  end
endmodule
