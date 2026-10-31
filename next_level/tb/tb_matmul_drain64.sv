`timescale 1ns / 1ps

// All 64 results of an 8x8 tile read through MM_DRAIN over CVXIF, against a golden model.
module tb_matmul_drain64;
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

  int ready_low_cycles;
  cvxif_result_t r;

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
    .cvxif_resp_o(cvxif_resp)
  );

  // MM_LOAD_W repeats {rs1,rs1} into all 8 rows; MM_RUN adds the column index to each byte.
  function automatic int golden(input logic [31:0] w, input logic [31:0] a, input int c);
    logic [63:0] wb = {w, w}, ab = {a, a};
    int sum = 0;
    for (int k = 0; k < 8; k++) begin
      byte wk = byte'(wb[k*8 +: 8]);
      byte ak = byte'(ab[k*8 +: 8] + 8'(c));
      int pw = wk, pa = ak;
      sum += pw * pa;
    end
    return sum;
  endfunction

  int errors = 0, checked = 0;

  task automatic drain(input int idx, input int expect_val);
    issue_one(mk_matmul_instr(3'b100, 5'd11), 32'(idx), 32'h0, 2'd1, 5'd12);
    wait_result(r);
    checked++;
    if ($signed(r.data) !== expect_val || r.we !== 1'b1) begin
      errors++;
      if (errors < 8) $display("[FAIL] idx=%0d got %0d expected %0d", idx, $signed(r.data), expect_val);
    end
  endtask

  initial begin
    #5ms;
    $display("[FAIL] watchdog expired");
    $finish;
  end

  initial begin
    logic [31:0] w, a;
    cvxif_req = '0;
    @(posedge rst_n);
    @(posedge clk);
    for (int t = 0; t < 24; t++) begin
      w = (t == 0) ? 32'h8080_8080 : (t == 1) ? 32'h7F7F_7F7F : $urandom;
      a = (t == 0) ? 32'h8080_8080 : (t == 1) ? 32'h7F7F_7F7F : $urandom;
      issue_one(mk_matmul_instr(3'b000, 5'd0), 32'h0, 32'h0, 2'd1, 5'd1);
      wait_result(r);
      issue_one(mk_matmul_instr(3'b001, 5'd0), w, 32'h0, 2'd1, 5'd2);
      wait_result(r);
      issue_one(mk_matmul_instr(3'b011, 5'd0), a, 32'h0, 2'd1, 5'd3);
      wait_result(r);
      for (int i = 0; i < 64; i++) drain(i, golden(w, a, i % 8));
      drain(64, 0);
      drain(1000, 0);
    end
    if (errors == 0 && checked == 24 * 66) $display("PASS drain64: %0d reads over 24 tiles", checked);
    else $display("[FAIL] drain64: %0d errors in %0d reads", errors, checked);
    $finish;
  end
endmodule
