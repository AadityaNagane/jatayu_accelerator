`timescale 1ns / 1ps
// gemv_stream_top against an AXI memory with latency, stalls and gaps.
// Plusargs: +lat=N first-word latency, +arstall=P and +rgap=P percent, +sweep=1 prints one line.
`ifndef AXI_DW_V
 `define AXI_DW_V 512
`endif
`ifndef MAX_OUT_V
 `define MAX_OUT_V 8
`endif
`ifndef WBITS_V
 `define WBITS_V 8
`endif
module tb_gemv_stream;
  localparam int LANES = 64, WBITS = `WBITS_V, AW = 32, AXI_DW = `AXI_DW_V, ADDR_W = 40;
  localparam int MAX_BURST = 16, MAX_OUT = `MAX_OUT_V, FIFO_DEPTH = MAX_BURST * MAX_OUT;
  localparam int BYTES = AXI_DW / 8, ROW_BYTES = LANES * WBITS / 8;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic hold = 0; int holdp = 0;
  always @(negedge clk) hold = ($urandom_range(99) < holdp);
  logic x_we = 0; logic [10:0] x_addr = 0; logic [31:0] x_data = 0;
  logic start = 0; logic [ADDR_W-1:0] base = 0; logic [15:0] k_len = 0;
  logic busy, done, error;
  logic [LANES*AW-1:0] y;
  logic arvalid, arready, rvalid, rready, rlast;
  logic [ADDR_W-1:0] araddr; logic [7:0] arlen; logic [2:0] arsize; logic [1:0] arburst, rresp;
  logic [AXI_DW-1:0] rdata;
  logic [31:0] perf_b, perf_s;

  gemv_stream_top #(.LANES(LANES), .WBITS(WBITS), .AW(AW), .AXI_DW(AXI_DW), .ADDR_W(ADDR_W),
                    .MAX_BURST(MAX_BURST), .MAX_OUT(MAX_OUT), .FIFO_DEPTH(FIFO_DEPTH)) dut (
    .clk_i(clk), .rst_ni(rst_n), .x_we_i(x_we), .x_addr_i(x_addr), .x_data_i(x_data),
    .hold_i(hold), .start_i(start), .base_addr_i(base), .k_len_i(k_len), .busy_o(busy), .done_o(done), .error_o(error),
    .y_o(y), .axi_arvalid_o(arvalid), .axi_arready_i(arready), .axi_araddr_o(araddr), .axi_arlen_o(arlen),
    .axi_arsize_o(arsize), .axi_arburst_o(arburst), .axi_rvalid_i(rvalid), .axi_rready_o(rready),
    .axi_rdata_i(rdata), .axi_rresp_i(rresp), .axi_rlast_i(rlast),
    .perf_busy_cycles_o(perf_b), .perf_starved_cycles_o(perf_s));

  // Memory contents are a function of the byte address.
  function automatic logic [7:0] mem_byte(input longint a);
    longint h = (a + 7) * 64'd2654435761;
    return h[31:24] ^ h[15:8];
  endfunction

  // AXI slave. All outputs change through NBAs at posedge.
  int lat = 0, arstall = 0, rgap = 0, sweep = 0;
  longint err_addr = -1;
  localparam int QN = 64;
  longint q_addr [QN]; int q_len [QN]; longint q_time [QN];
  int q_wr = 0, q_rd = 0, q_cnt = 0, beat = 0;
  longint now = 0, expect_addr = -1;
  int protocol_errors = 0, out_now = 0, out_peak = 0, r_blocked = 0, r_held = 0;

  task automatic bad(input string s);
    protocol_errors++;
    if (protocol_errors < 6) $display("[FAIL] protocol: %s at %0d", s, now);
  endtask

  initial begin arready = 0; rvalid = 0; rlast = 0; rdata = '0; rresp = 0; end

  always @(posedge clk) begin
    longint a; logic [AXI_DW-1:0] d;
    now = now + 1;
    if (arvalid && arready) begin
      if (arburst != 2'b01) bad("arburst");
      if (int'(arsize) != $clog2(BYTES)) bad("arsize");
      if (arlen >= MAX_BURST) bad("arlen");
      if (araddr[$clog2(BYTES)-1:0] != 0) bad("unaligned AR");
      if ((longint'(araddr) & 4095) + (longint'(arlen) + 1) * BYTES > 4096) bad("4K crossing");
      if (expect_addr >= 0 && longint'(araddr) != expect_addr) bad("address order");
      expect_addr = longint'(araddr) + (longint'(arlen) + 1) * BYTES;
      q_addr[q_wr] = araddr; q_len[q_wr] = int'(arlen) + 1; q_time[q_wr] = now + lat;
      q_wr = (q_wr + 1) % QN; q_cnt++;
      out_now++; if (out_now > out_peak) out_peak = out_now;
      if (out_now > MAX_OUT) bad("too many bursts in flight");
    end
    arready <= (q_cnt < QN - 1) && ($urandom_range(99) >= arstall);

    if (rvalid && !rready) r_blocked++;
    if (!rvalid || rready) begin
      if (rvalid && rlast) begin
        out_now--; q_rd = (q_rd + 1) % QN; q_cnt--; beat = 0;
      end else if (rvalid) beat++;
      if (q_cnt > 0 && now >= q_time[q_rd] && $urandom_range(99) >= rgap) begin
        a = q_addr[q_rd] + longint'(beat) * BYTES;
        for (int i = 0; i < BYTES; i++) d[i*8 +: 8] = mem_byte(a + i);
        rdata <= d; rvalid <= 1'b1; rlast <= (beat == q_len[q_rd] - 1);
        rresp <= (err_addr >= a && err_addr < a + BYTES) ? 2'b10 : 2'b00;
      end else rvalid <= 1'b0;
    end
  end

  int errors = 0, runs = 0;
  longint total_macs = 0, total_cycles = 0;

  task automatic run(input longint b, input int k, input int seed_x);
    int exp_y [LANES]; int nib, xv, wv, tmp; logic [7:0] bv, xs; longint t0; logic [31:0] word = 0;
    for (int n = 0; n < LANES; n++) exp_y[n] = 0;
    for (int i = 0; i < k; i++) begin
      xs = 8'($urandom);
      if (seed_x == 1) xs = 8'h80;
      word[8*(i%4) +: 8] = xs;
      if (i % 4 == 3 || i == k - 1) begin
        @(negedge clk); x_we = 1; x_addr = 11'(i / 4); x_data = word;
      end
      xv = int'($signed(xs));
      for (int n = 0; n < LANES; n++) begin
        bv = mem_byte(b + longint'(i) * ROW_BYTES + longint'(n * WBITS / 8));
        if (WBITS == 8) wv = int'($signed(bv));
        else begin
          nib = (n % 2 == 0) ? int'(bv[3:0]) : int'(bv[7:4]);
          wv = (nib >= 8) ? nib - 16 : nib;
        end
        tmp = xv * wv;
        exp_y[n] = exp_y[n] + tmp;
      end
    end
    @(negedge clk); x_we = 0; base = b; k_len = 16'(k); start = 1; expect_addr = -1; t0 = now;
    @(negedge clk); start = 0;
    while (!done) @(negedge clk);
    total_cycles += now - t0; total_macs += longint'(k) * LANES; runs++;
    for (int n = 0; n < LANES; n++)
      if ($signed(y[n*AW +: AW]) != exp_y[n]) begin
        errors++;
        if (errors < 6) $display("[FAIL] k=%0d y[%0d]=%0d expected %0d", k, n, $signed(y[n*AW +: AW]), exp_y[n]);
      end
    if (!sweep) $display("  k=%0d base=%0h cycles=%0d mac/cycle=%0.2f starved=%0d", k, b, now - t0,
                         real'(k * LANES) / real'(now - t0), perf_s);
    repeat (3) @(negedge clk);
  endtask

  initial begin
    #1s; $display("[FAIL] watchdog"); $finish;
  end

  initial begin
    bit e0;
    void'($value$plusargs("lat=%d", lat)); void'($value$plusargs("arstall=%d", arstall));
    void'($value$plusargs("rgap=%d", rgap)); void'($value$plusargs("sweep=%d", sweep));
    repeat (5) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);
    if (sweep) begin
      run(64'h1000_0000, 4096, 0);
      $display("SWEEP axi=%0d out=%0d lat=%0d rgap=%0d mac_per_cycle=%0.2f errors=%0d", AXI_DW, MAX_OUT, lat, rgap,
               real'(total_macs) / real'(total_cycles), errors + protocol_errors);
      $finish;
    end
    run(64'h1000_0000, 896, 0);
    run(64'h1000_0000, 1, 0);                                  // shortest run
    run(64'h2000_0000 + 4096 - 3 * BYTES, 200, 0);             // crosses 4 KB soon after start
    run(64'h3000_0000, 300, 1);                                // saturated x = -128
    run(64'h1_8000_0000 - 64 * BYTES, 4864, 0);                // longest, Qwen FFN K, crosses 2 GB
    for (int i = 0; i < 12; i++) begin
      arstall = $urandom_range(60); rgap = $urandom_range(40); lat = $urandom_range(120);
      run(64'h4000_0000 + longint'($urandom_range(100000)) * BYTES, 1 + $urandom_range(1500), 0);
    end
    arstall = 0; rgap = 0; lat = 0;

    // Slow consumer: the FIFO fills, and credits must keep R flowing without backpressure.
    holdp = 90;
    run(64'h6000_0000, 800, 0);
    holdp = 0;

    // Bad RRESP must latch error_o, and a clean run must clear it.
    err_addr = 64'h5000_0000 + 40 * ROW_BYTES;
    run(64'h5000_0000, 100, 0);
    e0 = error;
    err_addr = -1;
    if (!e0) begin errors++; $display("[FAIL] error_o not set by bad RRESP"); end
    run(64'h5000_0000, 10, 0);
    if (error) begin errors++; $display("[FAIL] error_o stuck after clean run"); end

    // Unaligned base must refuse to start.
    if (BYTES > 1) begin
      @(negedge clk); base = 64'h1000_0001; k_len = 4; start = 1;
      @(negedge clk); start = 0;
      repeat (3) @(negedge clk);
      if (!error || busy) begin errors++; $display("[FAIL] unaligned base accepted"); end
    end

    // An empty job must finish at once and leave the block idle.
    @(negedge clk); base = 64'h1000_0000; k_len = 0; start = 1;
    @(negedge clk); start = 0;
    repeat (3) @(negedge clk);
    if (busy) begin errors++; $display("[FAIL] k_len=0 left the block busy"); end

    if (r_blocked != 0) begin errors++; $display("[FAIL] R channel blocked %0d cycles", r_blocked); end
    if (errors == 0 && protocol_errors == 0)
      $display("PASS gemv_stream: %0d runs, peak %0d bursts in flight", runs, out_peak);
    else $display("[FAIL] gemv_stream: %0d data, %0d protocol errors", errors, protocol_errors);
    $finish;
  end
endmodule
