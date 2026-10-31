`timescale 1ns / 1ps
// Exact check of the attention scale and clip path against a 48-bit golden model.
module tb_attention_scale;
  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  logic cfg_valid = 0, en_scale = 0, en_clip = 0, start = 0, busy, done, rv;
  logic [8:0] cfg_k = 4; logic signed [15:0] scale = 0; logic [3:0] shift = 0;
  logic signed [31:0] clip_min = -32'sd32768, clip_max = 32'sd32767, res;
  logic lq = 0, lk = 0; logic [6:0] idx = 0; logic [31:0] qw = 0, kw = 0;

  attention_microkernel_engine dut (
    .clk_i(clk), .rst_ni(rst_n), .cfg_valid_i(cfg_valid), .cfg_k_i(cfg_k), .cfg_scale_i(scale),
    .cfg_shift_i(shift), .cfg_clip_min_i(clip_min), .cfg_clip_max_i(clip_max),
    .cfg_enable_scale_i(en_scale), .cfg_enable_clip_i(en_clip),
    .load_q_valid_i(lq), .load_q_idx_i(idx), .load_q_word_i(qw),
    .load_k_valid_i(lk), .load_k_idx_i(idx), .load_k_word_i(kw),
    .start_i(start), .busy_o(busy), .done_o(done), .result_valid_o(rv), .result_o(res));

  int errors = 0, runs = 0;

  // One word q = {0,0,0,a}, k = {0,0,0,b} gives dot = a*b, which is enough to walk acc.
  task automatic run(input int words, input logic [31:0] q, input logic [31:0] k,
                     input logic signed [15:0] sc, input logic [3:0] sh, input bit es, input bit ec);
    longint dot = 0, v; int a, b, pa, pb; logic signed [31:0] got, want;
    for (int w = 0; w < words; w++) begin
      @(negedge clk); lq = 1; lk = 1; idx = 7'(w); qw = q; kw = k;
      for (int i = 0; i < 4; i++) begin
        a = int'($signed(q[i*8 +: 8])); b = int'($signed(k[i*8 +: 8]));
        pa = a * b;
        dot += pa;
      end
    end
    @(negedge clk); lq = 0; lk = 0; cfg_valid = 1; cfg_k = 9'(words * 4); scale = sc; shift = sh;
    en_scale = es; en_clip = ec;
    @(negedge clk); cfg_valid = 0; start = 1;
    @(negedge clk); start = 0;
    while (!rv) begin #1; if (rv) break; @(negedge clk); end
    got = res;
    v = dot;
    if (es) begin
      v = v * longint'(sc);
      v = v >> 0;
      v = v / 1;
      for (int i = 0; i < 8 + int'(sh); i++) v = (v - ((v % 2 + 2) % 2)) / 2;
      v = longint'(int'(v));
    end
    want = 32'(v);
    if (ec) begin
      if (want > clip_max) want = clip_max;
      else if (want < clip_min) want = clip_min;
    end
    runs++;
    if (got !== want) begin
      errors++;
      if (errors < 8) $display("[FAIL] dot=%0d scale=%0d shift=%0d got %0d want %0d", dot, sc, sh, got, want);
    end
    @(negedge clk);
  endtask

  initial begin #10ms; $display("[FAIL] watchdog"); $finish; end

  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);
    run(1, 32'h0404_0404, 32'h0303_0303, 16'sh0100, 0, 1, 0);           // scale 1.0
    run(1, 32'h0404_0404, 32'h0303_0303, -16'sh0100, 0, 1, 0);          // scale -1.0
    run(32, 32'h7F7F_7F7F, 32'h7F7F_7F7F, 16'sh7FFF, 4'd15, 1, 0);      // largest positive
    run(32, 32'h8080_8080, 32'h7F7F_7F7F, 16'sh7FFF, 4'd15, 1, 0);      // negative dot
    run(32, 32'h8080_8080, 32'h7F7F_7F7F, -16'sh8000, 0, 1, 0);         // most negative scale
    run(32, 32'h8080_8080, 32'h8080_8080, -16'sh8000, 4'd3, 1, 0);
    run(4, 32'h7F00_0000, 32'h7F7F_0000, 16'sh00FF, 0, 1, 0);           // carry across pieces
    run(4, 32'hFF00_0000, 32'h7F00_0000, 16'sh01FF, 4'd1, 1, 0);
    for (int i = 0; i < 400; i++)
      run(1 + $urandom_range(31), $urandom, $urandom, 16'($urandom), 4'($urandom_range(15)),
          $urandom_range(3) != 0, $urandom_range(1));
    if (errors == 0) $display("PASS attention_scale: %0d runs", runs);
    else $display("[FAIL] attention_scale: %0d errors in %0d", errors, runs);
    $finish;
  end
endmodule
