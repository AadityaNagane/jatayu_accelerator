`timescale 1ns / 1ps

// One Qwen2.5 decoder layer run as an instruction program (model/qwen_layer_prog.py)
// through CVXIF, with weights and the KV cache in an AXI memory model.
// Plusargs: +LAT=<cycles> read latency (default 100), +GAP=<percent> R-beat gaps
// (default 0; 73 approximates 17 GB/s at 1 GHz on the 64-byte bus).
module tb_qwen_layer;
  import int8_mac_instr_pkg::*;

  localparam int unsigned XLEN = 32;

  typedef logic [XLEN-1:0] cvxif_reg_t;
  typedef logic [4:0] cvxif_rd_t;
  typedef logic [1:0] cvxif_hartid_t;
  typedef logic [4:0] cvxif_id_t;

  typedef struct packed {
    logic [XLEN-1:0] instr;
    cvxif_hartid_t hartid;
    cvxif_id_t id;
  } cvxif_issue_req_t;

  typedef struct packed {
    logic accept;
    logic writeback;
    logic [2:0] register_read;
  } cvxif_issue_resp_t;

  typedef struct packed {
    logic [1:0] rs_valid;
    logic [1:0][XLEN-1:0] rs;
  } cvxif_register_t;

  typedef struct packed {
    cvxif_hartid_t hartid;
    cvxif_id_t id;
    logic [31:0] data;
    cvxif_rd_t rd;
    logic we;
  } cvxif_result_t;

  typedef struct packed {
    cvxif_issue_resp_t issue_resp;
    logic issue_ready;
    logic compressed_ready;
    logic [XLEN-1:0] compressed_resp;
    cvxif_result_t result;
    logic result_valid;
    logic register_ready;
  } cvxif_resp_t;

  typedef struct packed {
    cvxif_issue_req_t issue_req;
    logic issue_valid;
    cvxif_register_t register;
    logic register_valid;
    logic compressed_valid;
    logic [15:0] compressed_req;
  } cvxif_req_t;

  logic clk, rst_n;
  cvxif_req_t  cvxif_req;
  cvxif_resp_t cvxif_resp;



  task automatic issue_one(input logic [31:0] instr, input logic [31:0] rs1, input logic [31:0] rs2);
    @(negedge clk);
    cvxif_req.issue_req.instr  = instr;
    cvxif_req.issue_req.hartid = '0;
    cvxif_req.issue_req.id     = 5'd1;
    cvxif_req.issue_valid      = 1'b1;
    cvxif_req.register_valid   = 1'b1;
    cvxif_req.register.rs_valid = 2'b11;
    cvxif_req.register.rs[0] = rs1;
    cvxif_req.register.rs[1] = rs2;
    #1;
    while (!cvxif_resp.issue_ready) begin @(negedge clk); #1; end
    @(posedge clk);
    @(negedge clk);
    cvxif_req.issue_valid    = 1'b0;
    cvxif_req.register_valid = 1'b0;
  endtask

  task automatic wait_result(output cvxif_result_t r);
    while (!cvxif_resp.result_valid) @(posedge clk);
    r = cvxif_resp.result;
    @(posedge clk);
  endtask

  initial begin clk = 1'b0; forever #5 clk = ~clk; end
  initial begin rst_n = 1'b0; #50; rst_n = 1'b1; end

  localparam int BYTES = 64;
  logic arvalid, arready = 0, rvalid = 0, rready, rlast = 0;
  logic [39:0] araddr; logic [7:0] arlen; logic [2:0] arsize; logic [1:0] arburst, rresp = 0;
  logic [511:0] rdata = '0;

  int8_mac_coprocessor #(
    .NrRgprPorts(2), .XLEN(XLEN), .readregflags_t(logic), .writeregflags_t(logic),
    .id_t(cvxif_id_t), .hartid_t(cvxif_hartid_t),
    .x_compressed_req_t(logic [15:0]), .x_compressed_resp_t(logic [XLEN-1:0]),
    .x_issue_req_t(cvxif_issue_req_t), .x_issue_resp_t(cvxif_issue_resp_t),
    .x_register_t(cvxif_register_t), .x_commit_t(logic), .x_result_t(cvxif_result_t),
    .cvxif_req_t(cvxif_req_t), .cvxif_resp_t(cvxif_resp_t)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .cvxif_req_i(cvxif_req), .cvxif_resp_o(cvxif_resp),
    .gv_axi_arvalid_o(arvalid), .gv_axi_arready_i(arready), .gv_axi_araddr_o(araddr),
    .gv_axi_arlen_o(arlen), .gv_axi_arsize_o(arsize), .gv_axi_arburst_o(arburst),
    .gv_axi_rvalid_i(rvalid), .gv_axi_rready_o(rready), .gv_axi_rdata_i(rdata),
    .gv_axi_rresp_i(rresp), .gv_axi_rlast_i(rlast)
  );

  // memory: hash bytes, overridden by bytes the "CPU" stored (KV-cache append)
  logic [7:0] overlay [longint];
  function automatic logic [7:0] mem_byte(input longint a);
    longint h;
    if (overlay.exists(a)) return overlay[a];
    h = (a + 7) * 64'd2654435761;
    return h[31:24] ^ h[15:8];
  endfunction

  int LAT = 100, GAP = 0;
  localparam int QN = 32;
  longint q_addr [QN]; int q_len [QN]; longint q_time [QN];
  int q_wr = 0, q_rd = 0, q_cnt = 0, beat = 0;
  longint now = 0, beats = 0;
  always @(posedge clk) begin
    longint a; logic [511:0] d;
    now = now + 1;
    if (arvalid && arready) begin
      q_addr[q_wr] = araddr; q_len[q_wr] = int'(arlen) + 1; q_time[q_wr] = now + LAT;
      q_wr = (q_wr + 1) % QN; q_cnt++;
    end
    arready <= q_cnt < QN - 1;
    if (!rvalid || rready) begin
      if (rvalid && rlast) begin q_rd = (q_rd + 1) % QN; q_cnt--; beat = 0; end
      else if (rvalid) beat++;
      if (rvalid) beats++;
      if (q_cnt > 0 && now >= q_time[q_rd] && $urandom_range(99) >= GAP) begin
        a = q_addr[q_rd] + longint'(beat) * BYTES;
        for (int i = 0; i < BYTES; i++) d[i*8 +: 8] = mem_byte(a + i);
        rdata <= d; rvalid <= 1'b1; rlast <= (beat == q_len[q_rd] - 1);
      end else rvalid <= 1'b0;
    end
  end

  logic [31:0] prog [0:524287];
  string phases [32];
  string line, dir;
  int fd, nph, errors = 0, checks = 0, issued = 0, kind, pc;
  longint t_ph, t0, b_ph; int i_ph;
  cvxif_result_t r;
  logic [31:0] ctrl;

  initial begin #200ms; $display("[FAIL] watchdog expired"); $finish; end

  initial begin
    void'($value$plusargs("LAT=%d", LAT));
    void'($value$plusargs("GAP=%d", GAP));
    for (int i = 0; i < 524288; i++) prog[i] = 32'hFFFFFFFF;
    if (!$value$plusargs("PROG=%s", dir)) dir = "build/qwen_layer";
    $readmemh({dir, "/prog.hex"}, prog);
    fd = $fopen({dir, "/phases.txt"}, "r");
    nph = 0;
    while (!$feof(fd) && nph < 32) if ($fgets(line, fd)) begin phases[nph] = line; nph++; end
    $fclose(fd);
    cvxif_req = '0;
    @(posedge rst_n); @(posedge clk);
    $display("memory: %0d cycles latency, %0d%% beat gaps", LAT, GAP);
    t0 = now; t_ph = now; b_ph = 0; i_ph = 0;
    pc = 0;
    while (prog[pc] !== 32'hFFFFFFFF) begin
      ctrl = prog[pc]; kind = ctrl[23:16];
      if (kind == 4) begin
        if (prog[pc+4] > 0)
          $display("  %-28s %8d cycles %6d instr %8d weight beats", phases[prog[pc+4]-1].substr(0, phases[prog[pc+4]-1].len()-2),
                   now - t_ph, issued - i_ph, beats - b_ph);
        t_ph = now; i_ph = issued; b_ph = beats;
      end else if (kind == 5) begin
        for (int b = 0; b < 4; b++) overlay[longint'(prog[pc+4]) + b] = prog[pc+1][8*b +: 8];
      end else begin
        issue_one({ctrl[9:3], 5'd0, 5'd0, ctrl[2:0], 5'd10, 7'b1111011}, prog[pc+1], prog[pc+2]);
        wait_result(r);
        issued++;
        if (kind >= 1) begin
          checks++;
          if (r.data !== prog[pc+3]) begin
            errors++;
            if (errors <= 10) $display("[FAIL] entry %0d (f7=%b f3=%0d rs1=%h): got %h expected %h",
                                       pc / 5, ctrl[9:3], ctrl[2:0], prog[pc+1], r.data, prog[pc+3]);
          end
        end
        if (kind == 2) for (int b = 0; b < 4; b++) overlay[longint'(prog[pc+4]) + b] = r.data[8*b +: 8];
        if (kind == 3) for (int b = 0; b < 4; b++) overlay[longint'(prog[pc+4]) + 64 * b] = r.data[8*b +: 8];
      end
      pc += 5;
    end
    $display("layer: %0d cycles, %0d instructions, %0d weight beats (%0d bytes), %0d checks",
             now - t0, issued, beats, beats * 64, checks);
    if (errors == 0) $display("PASS qwen_layer: all %0d checked words bit-exact", checks);
    else $display("[FAIL] qwen_layer: %0d of %0d checks wrong", errors, checks);
    $finish;
  end
endmodule
