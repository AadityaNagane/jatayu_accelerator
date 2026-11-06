// weight_stream_dma feeding gemv_engine. x[k] comes from a small local buffer.
//
// Job queue: up to two jobs may be outstanding. The DMA fetches the second job's
// rows while the engine still works on the first, so DMA latency between chunks
// is hidden. A job is K weight rows followed by E epilogue rows (k_len_i, epi_rows_i).
// Epilogue rows are captured, not multiplied: by convention they hold LANES 32-bit
// dequantisation scales followed by LANES 32-bit biases.
//
// When a job's engine run and epilogue are both finished, its result waits in the
// engine until commit_i copies y and the epilogue into y_hold_o / epi_hold_o. The
// next job starts only after that commit. With commit_i tied high (the default)
// results are committed as soon as they finish, which is the old single-job behaviour.
module gemv_stream_top #(
    parameter int LANES      = 64,
    parameter int WBITS      = 8,
    parameter int AW         = 32,
    parameter int KW         = 16,
    parameter int AXI_DW     = 512,
    parameter int ADDR_W     = 40,
    parameter int MAX_BURST  = 16,
    parameter int MAX_OUT    = 8,
    parameter int FIFO_DEPTH = 128,
    parameter int X_DEPTH    = 8192,
    parameter bit PS         = 0,                  // precision-scalable engine, see gemv_engine
    localparam int EPI_W     = 2 * LANES * 32        // scales + biases
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,
    input  logic                     x_we_i,
    input  logic [$clog2(X_DEPTH)-3:0] x_addr_i,     // word index
    input  logic [31:0]              x_data_i,        // x[4i] in the low byte
    input  logic                     hold_i,          // pause the engine, DMA keeps its place
    input  logic                     start_i,
    input  logic [ADDR_W-1:0]        base_addr_i,
    input  logic [KW-1:0]            k_len_i,
    input  logic [4:0]               epi_rows_i = '0,
    input  logic                     int4_i = 1'b0,   // PS: this job's weights are INT4
    input  logic                     commit_i = 1'b1,
    output logic                     can_start_o,
    output logic [1:0]               outstanding_o,   // accepted jobs not yet committed
    output logic                     result_ready_o,  // oldest job finished, waiting for commit
    output logic                     busy_o,
    output logic                     done_o,          // pulse: a job finished (or was refused)
    output logic                     error_o,
    output logic [LANES*AW-1:0]      y_o,             // live accumulators
    output logic [LANES*AW-1:0]      y_hold_o,        // last committed result
    output logic [EPI_W-1:0]         epi_hold_o,
    output logic                     axi_arvalid_o,
    input  logic                     axi_arready_i,
    output logic [ADDR_W-1:0]        axi_araddr_o,
    output logic [7:0]               axi_arlen_o,
    output logic [2:0]               axi_arsize_o,
    output logic [1:0]               axi_arburst_o,
    input  logic                     axi_rvalid_i,
    output logic                     axi_rready_o,
    input  logic [AXI_DW-1:0]        axi_rdata_i,
    input  logic [1:0]               axi_rresp_i,
    input  logic                     axi_rlast_i,
    output logic [31:0]              perf_busy_cycles_o,
    output logic [31:0]              perf_starved_cycles_o
);
  localparam int ROW_W    = LANES * WBITS;
  localparam int EPI_ROWS = EPI_W / ROW_W;

  logic [31:0] x_mem [X_DEPTH/4];
  always_ff @(posedge clk_i) if (x_we_i) x_mem[x_addr_i] <= x_data_i;

  // descriptor queue: [0] is the job whose rows are being consumed
  logic [KW-1:0] dk_q [2];
  logic [4:0]    de_q [2];
  logic          di_q [2];
  logic [1:0]    cnt_q;
  logic [KW-1:0] rc_q;            // rows of job 0 consumed so far
  logic          eng_started_q, eng_fin_q, refused_q, ready_d_q;

  logic valid, gemv_ready, gemv_busy, gemv_done, dma_busy, dma_done, dma_ready, dma_err;
  logic [ROW_W-1:0] row;
  logic [31:0] gemv_perf, x_word;
  logic [7:0]  x_byte;
  logic [EPI_W-1:0] epi_q;

  wire head      = (cnt_q != 0);
  wire in_k      = head && (rc_q < dk_q[0]);
  wire in_epi    = head && !in_k && (rc_q < dk_q[0] + KW'(de_q[0]));
  wire take_eng  = valid && in_k && eng_started_q && gemv_ready && !hold_i;
  wire take_epi  = valid && in_epi;
  wire finished  = head && eng_fin_q && !in_k && !in_epi;
  wire commit    = finished && commit_i;
  wire aligned   = (base_addr_i[$clog2(AXI_DW/8)-1:0] == '0);
  wire nonempty  = (k_len_i != '0);
  wire room      = (cnt_q < 2) && dma_ready;
  wire accept    = start_i && room && aligned && nonempty;
  wire eng_go    = head && !eng_started_q && !gemv_busy;

  assign can_start_o    = room;
  assign outstanding_o  = cnt_q;
  assign result_ready_o = finished;
  assign busy_o         = head || dma_busy;
  assign error_o        = dma_err || refused_q;
  assign x_word         = x_mem[rc_q[$clog2(X_DEPTH)-1:2]];
  assign x_byte         = x_word[8*rc_q[1:0] +: 8];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      cnt_q <= 0; rc_q <= 0; eng_started_q <= 0; eng_fin_q <= 0; refused_q <= 0; ready_d_q <= 0;
      dk_q[0] <= 0; dk_q[1] <= 0; de_q[0] <= 0; de_q[1] <= 0; di_q[0] <= 0; di_q[1] <= 0;
      epi_q <= '0; y_hold_o <= '0; epi_hold_o <= '0; done_o <= 1'b0;
    end else begin
      ready_d_q <= finished;
      // done: a job became ready, or a start was refused
      done_o <= (finished && !ready_d_q) || (start_i && room && !(aligned && nonempty));
      if (start_i && room && !aligned) refused_q <= 1'b1;   // sticky until a clean idle start
      else if (accept && !busy_o)      refused_q <= 1'b0;

      if (eng_go) eng_started_q <= 1'b1;
      if (gemv_done) eng_fin_q <= 1'b1;
      if (take_eng || take_epi) rc_q <= rc_q + 1'b1;
      if (take_epi && (rc_q - dk_q[0]) < KW'(EPI_ROWS))
        epi_q[(rc_q - dk_q[0]) * ROW_W +: ROW_W] <= row;

      if (commit) begin
        y_hold_o <= y_o; epi_hold_o <= epi_q;
        rc_q <= 0; eng_started_q <= 0; eng_fin_q <= 0;
        dk_q[0] <= dk_q[1]; de_q[0] <= de_q[1]; di_q[0] <= di_q[1];
      end
      // enqueue (slot depends on whether a commit frees slot 0 this cycle)
      if (accept) begin
        if (commit) begin
          if (cnt_q == 2) begin dk_q[1] <= k_len_i; de_q[1] <= epi_rows_i; di_q[1] <= int4_i; end
          else            begin dk_q[0] <= k_len_i; de_q[0] <= epi_rows_i; di_q[0] <= int4_i; end
        end else begin
          dk_q[cnt_q[0]] <= k_len_i; de_q[cnt_q[0]] <= epi_rows_i; di_q[cnt_q[0]] <= int4_i;
        end
      end
      cnt_q <= cnt_q + 2'(accept) - 2'(commit);
    end
  end

  weight_stream_dma #(.LANES(LANES), .WBITS(WBITS), .AXI_DW(AXI_DW), .ADDR_W(ADDR_W), .KW(KW),
                      .MAX_BURST(MAX_BURST), .MAX_OUT(MAX_OUT), .FIFO_DEPTH(FIFO_DEPTH)) u_dma (
    .clk_i, .rst_ni, .start_i(accept), .base_addr_i, .k_len_i(k_len_i + KW'(epi_rows_i)),
    .busy_o(dma_busy), .ready_o(dma_ready), .done_o(dma_done), .error_o(dma_err),
    .axi_arvalid_o, .axi_arready_i, .axi_araddr_o, .axi_arlen_o, .axi_arsize_o, .axi_arburst_o,
    .axi_rvalid_i, .axi_rready_o, .axi_rdata_i, .axi_rresp_i, .axi_rlast_i,
    .out_valid_o(valid), .out_ready_i(take_eng || take_epi), .out_row_o(row),
    .perf_busy_cycles_o, .perf_starved_cycles_o);

  gemv_engine #(.LANES(LANES), .WBITS(WBITS), .AW(AW), .KW(KW), .PS(PS)) u_gemv (
    .clk_i, .rst_ni, .start_i(eng_go), .k_len_i(dk_q[0]), .int4_i(di_q[0]), .busy_o(gemv_busy), .done_o(gemv_done),
    .in_valid_i(valid && in_k && eng_started_q && !hold_i), .in_ready_o(gemv_ready),
    .x_i($signed(x_byte)), .w_i(row), .y_o, .perf_busy_cycles_o(gemv_perf));
endmodule
