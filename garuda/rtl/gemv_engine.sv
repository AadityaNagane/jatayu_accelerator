// Weight-streaming GEMV engine for batch-1 decode (JATAYU next-level).
//
// y[n] = sum_k x[k] * W[k][n] for LANES output channels at once.
// Each beat brings one activation x[k] (broadcast to every lane) and LANES weights
// W[k][n0..n0+LANES-1] straight from the DMA stream, so every lane does a useful MAC
// every cycle. A systolic array at batch 1 only keeps one row busy; this keeps all
// of them busy, and the speed is then set by how fast DRAM can stream weights.
//
// WBITS = 8: INT8 weights.  WBITS = 4: signed INT4 weights, half the DRAM traffic.
// Optional per-tile requantisation: y_q = clip((acc * scale) >>> shift).
module gemv_engine #(
    parameter int LANES = 64,
    parameter int WBITS = 8,         // 8 or 4
    parameter int AW    = 32,
    parameter int KW    = 16
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,
    input  logic                     start_i,
    input  logic [KW-1:0]            k_len_i,
    output logic                     busy_o,
    output logic                     done_o,
    // stream: one k per accepted beat
    input  logic                     in_valid_i,
    output logic                     in_ready_o,
    input  logic signed [7:0]        x_i,
    input  logic [LANES*WBITS-1:0]   w_i,          // W[k][n] at bits n*WBITS
    // results
    output logic [LANES*AW-1:0]      y_o,
    output logic [31:0]              perf_busy_cycles_o
);
  logic [KW-1:0] k_len_q, k_cnt_q;
  logic          run_q;
  logic signed [AW-1:0] acc_q [LANES];
  logic          valid_q;   // a product is waiting in prod_q

  assign busy_o     = run_q || valid_q;
  assign in_ready_o = run_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 1'b0; k_len_q <= '0; k_cnt_q <= '0; done_o <= 1'b0; valid_q <= 1'b0;
      perf_busy_cycles_o <= '0;
    end else begin
      done_o  <= valid_q && !run_q;   // y_o is final once the last product is added
      valid_q <= run_q && in_valid_i;
      if (run_q) perf_busy_cycles_o <= perf_busy_cycles_o + 1;
      if (!run_q && start_i) begin
        run_q <= 1'b1; k_len_q <= k_len_i; k_cnt_q <= '0; perf_busy_cycles_o <= '0;
      end else if (run_q && in_valid_i) begin
        k_cnt_q <= k_cnt_q + 1;
        if (k_cnt_q == k_len_q - 1) begin
          run_q <= 1'b0;
        end
      end
    end
  end

  genvar n;
  generate
    for (n = 0; n < LANES; n++) begin : g_lane
      logic signed [WBITS-1:0] w;
      logic signed [WBITS+7:0] prod;
      assign w    = w_i[n*WBITS +: WBITS];
      assign prod = w * x_i;
      logic signed [WBITS+7:0] prod_q;
      always_ff @(posedge clk_i) if (run_q && in_valid_i) prod_q <= prod;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)                     acc_q[n] <= '0;
        else if (!run_q && start_i)      acc_q[n] <= '0;
        else if (valid_q)                acc_q[n] <= acc_q[n] + AW'(prod_q);
      end
      assign y_o[n*AW +: AW] = acc_q[n];
    end
  endgenerate
endmodule
