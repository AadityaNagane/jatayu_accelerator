`timescale 1ns / 1ps

// GEMV through the real instruction path: CVXIF for control, AXI for weights.
module tb_gemv_cvxif;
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

  int test_count, pass_count, fail_count;

  function automatic logic [31:0] mk_matmul_instr(input logic [2:0] funct3, input logic [4:0] rd);
    mk_matmul_instr = {7'b0001011, 5'd0, 5'd0, funct3, rd, 7'b1111011};
  endfunction

  task automatic issue_one(
    input logic [31:0] instr,
    input logic [31:0] rs1,
    input logic [31:0] rs2,
    input cvxif_hartid_t hartid,
    input cvxif_id_t id
  );
    // Inputs change at negedge. Valid drops right after the accepting edge: holding it
    // longer makes the instruction run again when the coprocessor next goes ready.
    @(negedge clk);
    cvxif_req.issue_req.instr  = instr;
    cvxif_req.issue_req.hartid = hartid;
    cvxif_req.issue_req.id     = id;
    cvxif_req.issue_valid      = 1'b1;
    cvxif_req.register_valid   = 1'b1;
    cvxif_req.register.rs_valid[0] = 1'b1;
    cvxif_req.register.rs_valid[1] = 1'b1;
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

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  initial begin
    rst_n = 1'b0;
    #50;
    rst_n = 1'b1;
  end

  localparam int LANES = 64, BYTES = 64;
  logic arvalid, arready = 0, rvalid = 0, rready, rlast = 0;
  logic [39:0] araddr; logic [7:0] arlen; logic [2:0] arsize; logic [1:0] arburst, rresp = 0;
  logic [511:0] rdata = '0;

  int8_mac_coprocessor #(
    .NrRgprPorts(2),
    .XLEN(XLEN),
    .readregflags_t(logic),
    .writeregflags_t(logic),
    .id_t(cvxif_id_t),
    .hartid_t(cvxif_hartid_t),
    .x_compressed_req_t(logic [15:0]),
    .x_compressed_resp_t(logic [XLEN-1:0]),
    .x_issue_req_t(cvxif_issue_req_t),
    .x_issue_resp_t(cvxif_issue_resp_t),
    .x_register_t(cvxif_register_t),
    .x_commit_t(logic),
    .x_result_t(cvxif_result_t),
    .cvxif_req_t(cvxif_req_t),
    .cvxif_resp_t(cvxif_resp_t)
  ) dut (
    .clk_i(clk),
    .rst_ni(rst_n),
    .cvxif_req_i(cvxif_req),
    .cvxif_resp_o(cvxif_resp),
    .gv_axi_arvalid_o(arvalid), .gv_axi_arready_i(arready), .gv_axi_araddr_o(araddr),
    .gv_axi_arlen_o(arlen), .gv_axi_arsize_o(arsize), .gv_axi_arburst_o(arburst),
    .gv_axi_rvalid_i(rvalid), .gv_axi_rready_o(rready), .gv_axi_rdata_i(rdata),
    .gv_axi_rresp_i(rresp), .gv_axi_rlast_i(rlast)
  );

  function automatic logic [7:0] mem_byte(input longint a);
    longint h = (a + 7) * 64'd2654435761;
    return h[31:24] ^ h[15:8];
  endfunction

  // AXI memory: 30 cycles latency, 20% R gaps.
  localparam int QN = 32;
  longint q_addr [QN]; int q_len [QN]; longint q_time [QN];
  int q_wr = 0, q_rd = 0, q_cnt = 0, beat = 0;
  longint now = 0;
  always @(posedge clk) begin
    longint a; logic [511:0] d;
    now = now + 1;
    if (arvalid && arready) begin
      q_addr[q_wr] = araddr; q_len[q_wr] = int'(arlen) + 1; q_time[q_wr] = now + 30;
      q_wr = (q_wr + 1) % QN; q_cnt++;
    end
    arready <= q_cnt < QN - 1;
    if (!rvalid || rready) begin
      if (rvalid && rlast) begin q_rd = (q_rd + 1) % QN; q_cnt--; beat = 0; end
      else if (rvalid) beat++;
      if (q_cnt > 0 && now >= q_time[q_rd] && $urandom_range(99) >= 20) begin
        a = q_addr[q_rd] + longint'(beat) * BYTES;
        for (int i = 0; i < BYTES; i++) d[i*8 +: 8] = mem_byte(a + i);
        rdata <= d; rvalid <= 1'b1; rlast <= (beat == q_len[q_rd] - 1);
      end else rvalid <= 1'b0;
    end
  end

  int errors = 0, reads = 0;
  cvxif_result_t r;
  task automatic fail(input string s);
    errors++;
    if (errors < 8) $display("[FAIL] %s", s);
  endtask

  task automatic gemv(input longint b, input int k);
    int exp_y [LANES]; int xv, wv, tmp; logic [31:0] word = 0; logic [7:0] xs; longint t0;
    for (int n = 0; n < LANES; n++) exp_y[n] = 0;
    for (int i = 0; i < k; i++) begin
      xs = 8'($urandom);
      word[8*(i%4) +: 8] = xs;
      xv = int'($signed(xs));
      for (int n = 0; n < LANES; n++) begin
        wv = int'($signed(mem_byte(b + longint'(i) * BYTES + n)));
        tmp = xv * wv;
        exp_y[n] = exp_y[n] + tmp;
      end
      if (i % 4 == 3 || i == k - 1) begin
        issue_one(mk_matmul_instr(3'b101, 5'd0), word, 32'(i / 4), 2'd0, 5'd1);
        wait_result(r);
      end
    end
    t0 = now;
    issue_one(mk_matmul_instr(3'b110, 5'd9), 32'(b), 32'(k), 2'd0, 5'd2);
    wait_result(r);
    if (r.data !== 0 || r.we !== 1'b1 || r.rd !== 5'd9) fail("run status");
    $display("  K=%0d: %0d cycles issue to response, %0.2f MAC/cycle", k, now - t0,
             real'(k * LANES) / real'(now - t0));
    for (int n = 0; n < LANES; n++) begin
      issue_one(mk_matmul_instr(3'b111, 5'd10), 32'(n), 32'h0, 2'd0, 5'd3);
      wait_result(r);
      reads++;
      if ($signed(r.data) !== exp_y[n]) fail($sformatf("K=%0d y[%0d]=%0d expected %0d", k, n, $signed(r.data), exp_y[n]));
    end
  endtask

  initial begin
    #20ms;
    $display("[FAIL] watchdog expired");
    $finish;
  end

  initial begin
    int ready_low = 0;
    cvxif_req = '0;
    @(posedge rst_n);
    @(posedge clk);
    gemv(64'h1000_0000, 896);
    gemv(64'h2000_0000 + 4096 - 3 * BYTES, 64);
    gemv(64'h3000_0000, 1);
    gemv(64'h3800_0000, 4864);
    gemv(64'h4000_0000, 8192);

    // The coprocessor must stay busy until the run finishes.
    issue_one(mk_matmul_instr(3'b110, 5'd9), 32'h5000_0000, 32'd500, 2'd0, 5'd4);
    for (int i = 0; i < 100; i++) begin @(posedge clk); if (!cvxif_resp.issue_ready) ready_low++; end
    if (ready_low != 100) fail("issue_ready high during a run");
    wait_result(r);
    if (r.data !== 0) fail("status after busy check");

    // Bad jobs must report status and leave the block usable.
    issue_one(mk_matmul_instr(3'b110, 5'd9), 32'h1000_0001, 32'd8, 2'd0, 5'd5);
    wait_result(r);
    if (r.data !== 1) fail($sformatf("unaligned status %0d", r.data));
    issue_one(mk_matmul_instr(3'b110, 5'd9), 32'h1000_0000, 32'd8193, 2'd0, 5'd6);
    wait_result(r);
    if (r.data !== 2) fail($sformatf("oversize status %0d", r.data));
    issue_one(mk_matmul_instr(3'b111, 5'd10), 32'd64, 32'h0, 2'd0, 5'd7);
    wait_result(r);
    if (r.data !== 0 || r.we !== 1'b1) fail("out-of-range lane");
    gemv(64'h6000_0000, 32);

    // The other MATMUL path must still work after GEMV.
    issue_one(mk_matmul_instr(3'b001, 5'd0), 32'h0101_0101, 32'h0, 2'd1, 5'd1);
    wait_result(r);
    issue_one(mk_matmul_instr(3'b011, 5'd0), 32'h0202_0202, 32'h0, 2'd1, 5'd2);
    wait_result(r);
    issue_one(mk_matmul_instr(3'b100, 5'd11), 32'd0, 32'h0, 2'd1, 5'd3);
    wait_result(r);
    if (r.data !== 16) fail($sformatf("MM_DRAIN after GEMV %0d", r.data));

    if (errors == 0) $display("PASS gemv_cvxif: %0d lane reads", reads);
    else $display("[FAIL] gemv_cvxif: %0d errors", errors);
    $finish;
  end
endmodule
