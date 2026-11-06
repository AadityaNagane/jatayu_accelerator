`timescale 1ns/1ps
// Replays every case from model/vpu_golden.py --vectors build/vpu_vec through the
// vector unit's command port and compares every output word bit for bit.
module tb_vpu;
  localparam int LANES = 64;
  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic        cmd_valid, cmd_ready, resp_valid, resp_we, x_we;
  logic [2:0]  cmd_sub;
  logic [31:0] cmd_rs1, cmd_rs2, resp_data, x_data;
  logic [10:0] x_addr;
  logic [LANES*32-1:0] gy;
  logic [2*LANES*32-1:0] epi;

  vpu #(.DEPTH(8192), .LANES(LANES)) dut (
    .clk_i(clk), .rst_ni(rst_n), .cmd_valid_i(cmd_valid), .cmd_ready_o(cmd_ready),
    .cmd_sub_i(cmd_sub), .cmd_rs1_i(cmd_rs1), .cmd_rs2_i(cmd_rs2),
    .resp_valid_o(resp_valid), .resp_data_o(resp_data), .resp_we_o(resp_we),
    .gv_y_i(gy), .gv_epi_i(epi), .x_we_o(x_we), .x_addr_o(x_addr), .x_data_o(x_data));

  logic [31:0] xbuf [2048];
  always @(posedge clk) if (x_we) xbuf[x_addr] <= x_data;

  logic [31:0] cases [0:4095];
  logic [31:0] memv  [0:65535];
  logic [31:0] expv  [0:65535];
  logic [31:0] gyv   [0:4095];
  logic [31:0] tabv  [0:4095];
  logic [31:0] epiv  [0:4095];

  // one command; returns the response word
  task automatic cmd(input logic [2:0] sub, input logic [31:0] r1, input logic [31:0] r2,
                     output logic [31:0] rd);
    @(negedge clk);
    while (!cmd_ready) @(negedge clk);
    cmd_valid = 1; cmd_sub = sub; cmd_rs1 = r1; cmd_rs2 = r2;
    @(negedge clk);
    cmd_valid = 0;
    while (!resp_valid) @(negedge clk);
    rd = resp_data;
  endtask

  int b, op, n;
  int ncase, errors, total_words, case_err, cyc;
  logic [31:0] r, got, want;
  string names [64];
  string line;
  int fd;
  int op_cycles [8], op_elems [8];

  initial begin
    $readmemh("build/vpu_vec/cases.hex", cases);
    $readmemh("build/vpu_vec/mem.hex", memv);
    $readmemh("build/vpu_vec/exp.hex", expv);
    $readmemh("build/vpu_vec/gy.hex", gyv);
    $readmemh("build/vpu_vec/tab.hex", tabv);
    $readmemh("build/vpu_vec/epi.hex", epiv);
    fd = $fopen("build/vpu_vec/names.txt", "r");
    ncase = 0;
    while (!$feof(fd) && ncase < 64) begin
      if ($fgets(line, fd)) begin names[ncase] = line; ncase++; end
    end
    $fclose(fd);
    cmd_valid = 0; cmd_sub = 0; cmd_rs1 = 0; cmd_rs2 = 0; gy = '0; epi = '0;
    errors = 0; total_words = 0;
    for (int k = 0; k < 8; k++) begin op_cycles[k] = 0; op_elems[k] = 0; end
    repeat (3) @(posedge clk); rst_n = 1;

    for (int c = 0; c < ncase; c++) begin
      b = c * 16; op = cases[b]; n = cases[b+1];
      case_err = 0;
      for (int j = 0; j < cases[b+9]; j++)
        cmd(3'd3, memv[2*(cases[b+8]+j)+1], memv[2*(cases[b+8]+j)], r);
      if (cases[b+12] != 32'hFFFFFFFF)
        for (int l = 0; l < LANES; l++) gy[l*32 +: 32] = gyv[cases[b+12] + l];
      if (cases[b+14] != 32'hFFFFFFFF)
        for (int l = 0; l < 2*LANES; l++) epi[l*32 +: 32] = epiv[cases[b+14] + l];
      if (cases[b+13] != 32'hFFFFFFFF)
        for (int t = 0; t < 32; t++) cmd(3'd5, tabv[cases[b+13] + t], t, r);
      cmd(3'd0, {cases[b+3][15:0], cases[b+2][15:0]}, {cases[b+4][15:0], cases[b+1][15:0]}, r);
      cmd(3'd1, cases[b+6], cases[b+5], r);
      cmd(3'd2, cases[b+7], 0, r);
      cmd(3'd6, op, 0, r);
      if (r !== 0) begin $display("[FAIL] %0s: RUN status %0d", names[c], r); errors++; continue; end
      cmd(3'd7, 0, 0, r); cyc = r;
      for (int j = 0; j < cases[b+11]; j++) begin
        want = expv[cases[b+10] + j];
        if (cases[b+5][8]) got = xbuf[cases[b+4] + j];
        else cmd(3'd4, cases[b+4] + j, 0, got);
        if (got !== want) begin
          if (case_err < 4) $display("  word %0d: got %08h want %08h", j, got, want);
          case_err++;
        end
      end
      total_words += cases[b+11];
      op_cycles[op] += cyc; op_elems[op] += n;
      $write("%s n=%-4d cycles=%-5d %0d mismatches  %0s", case_err ? "[FAIL]" : "[ OK ]", n, cyc, case_err, names[c]);
      errors += case_err;
    end

    // a bad configuration must be refused, not hang
    cmd(3'd0, 0, 0, r);                 // len = 0
    cmd(3'd6, 0, 0, r);
    if (r !== 1) begin $display("[FAIL] len=0 not refused (status %0d)", r); errors++; end
    cmd(3'd0, 0, {16'd0, 16'd96}, r);   // RoPE length not a multiple of the head
    cmd(3'd1, 0, 32'h6000, r);
    cmd(3'd6, 5, 0, r);
    if (r !== 1) begin $display("[FAIL] bad RoPE length not refused"); errors++; end

    $display("cycles per element: add %.2f mul %.2f silu %.2f rmsnorm %.2f softmax %.2f rope %.2f quant8 %.2f",
             $itor(op_cycles[0])/op_elems[0], $itor(op_cycles[1])/op_elems[1], $itor(op_cycles[2])/op_elems[2],
             $itor(op_cycles[3])/op_elems[3], $itor(op_cycles[4])/op_elems[4], $itor(op_cycles[5])/op_elems[5],
             $itor(op_cycles[6])/op_elems[6]);
    if (errors == 0) $display("PASS vpu: %0d cases, %0d words bit-exact", ncase, total_words);
    else $display("[FAIL] vpu: %0d mismatching words", errors);
    $finish;
  end

  initial begin #20ms; $display("[FAIL] watchdog"); $finish; end
endmodule
