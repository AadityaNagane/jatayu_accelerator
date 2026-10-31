// weight_stream_dma feeding gemv_engine. x[k] comes from a small local buffer.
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
    parameter int X_DEPTH    = 8192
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
    output logic                     busy_o,
    output logic                     done_o,
    output logic                     error_o,
    output logic [LANES*AW-1:0]      y_o,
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
  logic [31:0] x_mem [X_DEPTH/4];
  logic [KW-1:0] k_q;
  logic valid, ready, gemv_busy, gemv_done, dma_busy, dma_done;
  logic [LANES*WBITS-1:0] row;
  logic [31:0] gemv_perf, x_word;
  assign x_word = x_mem[k_q[$clog2(X_DEPTH)-1:2]];

  always_ff @(posedge clk_i) if (x_we_i) x_mem[x_addr_i] <= x_data_i;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)                k_q <= '0;
    else if (start_i && !busy_o) k_q <= '0;
    else if (valid && ready && !hold_i) k_q <= k_q + 1'b1;
  end

  logic [7:0] x_byte;
  assign x_byte = x_word[8*k_q[1:0] +: 8];

  assign busy_o = gemv_busy || dma_busy;
  // The DMA finishes before the engine's last add, so its done only counts for a refused start.
  assign done_o = gemv_done || (dma_done && !gemv_busy);

  // The DMA refuses an empty or unaligned job, so the engine must not wait for its data.
  logic go;
  assign go = start_i && !busy_o && (k_len_i != '0)
              && (base_addr_i[$clog2(AXI_DW/8)-1:0] == '0);

  weight_stream_dma #(.LANES(LANES), .WBITS(WBITS), .AXI_DW(AXI_DW), .ADDR_W(ADDR_W), .KW(KW),
                      .MAX_BURST(MAX_BURST), .MAX_OUT(MAX_OUT), .FIFO_DEPTH(FIFO_DEPTH)) u_dma (
    .clk_i, .rst_ni, .start_i, .base_addr_i, .k_len_i, .busy_o(dma_busy), .done_o(dma_done), .error_o,
    .axi_arvalid_o, .axi_arready_i, .axi_araddr_o, .axi_arlen_o, .axi_arsize_o, .axi_arburst_o,
    .axi_rvalid_i, .axi_rready_o, .axi_rdata_i, .axi_rresp_i, .axi_rlast_i,
    .out_valid_o(valid), .out_ready_i(ready && !hold_i), .out_row_o(row),
    .perf_busy_cycles_o, .perf_starved_cycles_o);

  gemv_engine #(.LANES(LANES), .WBITS(WBITS), .AW(AW), .KW(KW)) u_gemv (
    .clk_i, .rst_ni, .start_i(go), .k_len_i, .busy_o(gemv_busy), .done_o(gemv_done),
    .in_valid_i(valid && !hold_i), .in_ready_o(ready), .x_i($signed(x_byte)), .w_i(row),
    .y_o, .perf_busy_cycles_o(gemv_perf));
endmodule
