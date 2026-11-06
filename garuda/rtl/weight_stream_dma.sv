// AXI4 read engine that streams weight rows to gemv_engine (JATAYU next-level).
//
// Reads k_len_i rows of LANES*WBITS bits from base_addr_i. Bursts are issued ahead of
// demand, up to MAX_OUT at once, so DRAM latency does not stall the lanes. A burst is
// only issued when the FIFO has room for all of it, so R data never waits for space.
// Bursts never cross a 4 KB boundary. The row width must be a multiple of AXI_DW.
module weight_stream_dma #(
    parameter int LANES      = 64,
    parameter int WBITS      = 8,
    parameter int AXI_DW     = 512,
    parameter int ADDR_W     = 40,
    parameter int KW         = 16,
    parameter int MAX_BURST  = 16,   // beats per burst
    parameter int MAX_OUT    = 8,    // bursts in flight, see REPORT section 5d
    parameter int FIFO_DEPTH = 128   // AXI words, at least MAX_BURST * MAX_OUT
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    start_i,
    input  logic [ADDR_W-1:0]       base_addr_i,    // aligned to AXI_DW
    input  logic [KW-1:0]           k_len_i,        // rows
    output logic                    busy_o,
    output logic                    ready_o,        // can take a start, also while running
    output logic                    done_o,         // 1-cycle pulse
    output logic                    error_o,        // sticky: bad RRESP or unaligned base
    // AXI4 read
    output logic                    axi_arvalid_o,
    input  logic                    axi_arready_i,
    output logic [ADDR_W-1:0]       axi_araddr_o,
    output logic [7:0]              axi_arlen_o,
    output logic [2:0]              axi_arsize_o,
    output logic [1:0]              axi_arburst_o,
    input  logic                    axi_rvalid_i,
    output logic                    axi_rready_o,
    input  logic [AXI_DW-1:0]       axi_rdata_i,
    input  logic [1:0]              axi_rresp_i,
    input  logic                    axi_rlast_i,
    // weight rows
    output logic                    out_valid_o,
    input  logic                    out_ready_i,
    output logic [LANES*WBITS-1:0]  out_row_o,
    // cycles while running, and cycles the consumer waited for data
    output logic [31:0]             perf_busy_cycles_o,
    output logic [31:0]             perf_starved_cycles_o
);
  localparam int ROW_W     = LANES * WBITS;
  localparam int WORDS     = ROW_W / AXI_DW;          // AXI words per row
  localparam int BYTES     = AXI_DW / 8;
  localparam int BYTE_BITS = $clog2(BYTES);
  localparam int FIFO_AW   = $clog2(FIFO_DEPTH);
  localparam int CNT_W     = FIFO_AW + 2;
  localparam int WCNT_W    = $bits(WORDS) > 0 ? $clog2(WORDS + 1) : 1;

  logic                run_q;
  logic [ADDR_W-1:0]   addr_q;
  logic [31:0]         ar_left_q;     // AXI words not yet requested (current job)
  logic                nxt_valid_q;   // one job queued behind the current one
  logic [ADDR_W-1:0]   nxt_addr_q;
  logic [31:0]         nxt_words_q;
  logic [KW-1:0]       rows_left_q;   // rows not yet taken by the consumer
  logic [CNT_W-1:0]    fifo_cnt_q, inflight_q;
  logic [$clog2(MAX_OUT+1)-1:0] out_cnt_q;

  // FIFO. Memory is written only when a word is accepted.
  logic [AXI_DW-1:0]   mem [FIFO_DEPTH];
  logic [FIFO_AW-1:0]  wr_q, rd_q;
  logic [WCNT_W-1:0]   wcnt_q;
  logic [ROW_W-1:0]    row_q;
  logic                row_valid_q;

  assign axi_rready_o  = run_q && (fifo_cnt_q != CNT_W'(FIFO_DEPTH));
  assign axi_arsize_o  = 3'(BYTE_BITS);
  assign axi_arburst_o = 2'b01;
  assign busy_o        = run_q;
  assign ready_o       = !nxt_valid_q;
  assign out_valid_o   = row_valid_q;
  assign out_row_o     = row_q;

  logic r_fire, pop, row_taken, ar_fire, issue, last_word;
  assign r_fire    = axi_rvalid_i && axi_rready_o;
  assign row_taken = row_valid_q && out_ready_i;
  assign pop       = run_q && (fifo_cnt_q != 0) && (!row_valid_q || out_ready_i);
  assign ar_fire   = axi_arvalid_o && axi_arready_i;
  assign last_word = (wcnt_q == WCNT_W'(WORDS - 1));

  // Next burst: limited by what is left, MAX_BURST and the 4 KB boundary.
  logic [31:0] to_4k, capped, len;
  assign to_4k  = (32'd4096 - 32'(addr_q[11:0])) >> BYTE_BITS;
  assign capped = (ar_left_q < 32'(MAX_BURST)) ? ar_left_q : 32'(MAX_BURST);
  assign len    = (to_4k < capped) ? to_4k : capped;
  assign issue = run_q && (ar_left_q != 0) && (!axi_arvalid_o || ar_fire)
                 && (out_cnt_q != $bits(out_cnt_q)'(MAX_OUT))
                 && (32'(fifo_cnt_q) + 32'(inflight_q) + len <= 32'(FIFO_DEPTH));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      run_q <= 1'b0; done_o <= 1'b0; error_o <= 1'b0;
      addr_q <= '0; ar_left_q <= '0; rows_left_q <= '0;
      nxt_valid_q <= 1'b0; nxt_addr_q <= '0; nxt_words_q <= '0;
      fifo_cnt_q <= '0; inflight_q <= '0; out_cnt_q <= '0;
      wr_q <= '0; rd_q <= '0; wcnt_q <= '0; row_q <= '0; row_valid_q <= 1'b0;
      axi_arvalid_o <= 1'b0; axi_araddr_o <= '0; axi_arlen_o <= '0;
      perf_busy_cycles_o <= '0; perf_starved_cycles_o <= '0;
    end else begin
      done_o <= 1'b0;

      // A start while running is queued: its bursts follow the current job's and
      // its rows follow in the FIFO, so the consumer sees one continuous stream.
      if (start_i && !run_q) begin
        wr_q <= '0; rd_q <= '0; wcnt_q <= '0; row_valid_q <= 1'b0;
        fifo_cnt_q <= '0; inflight_q <= '0; out_cnt_q <= '0;
        perf_busy_cycles_o <= '0; perf_starved_cycles_o <= '0;
        if (BYTE_BITS != 0 && base_addr_i[BYTE_BITS-1:0] != '0) begin
          error_o <= 1'b1;
          done_o  <= 1'b1;
        end else if (k_len_i == '0) begin
          done_o <= 1'b1;
        end else begin
          error_o     <= 1'b0;
          run_q       <= 1'b1;
          addr_q      <= base_addr_i;
          ar_left_q   <= 32'(k_len_i) * 32'(WORDS);
          rows_left_q <= k_len_i;
        end
      end else if (start_i && run_q && !nxt_valid_q) begin
        if (BYTE_BITS != 0 && base_addr_i[BYTE_BITS-1:0] != '0) error_o <= 1'b1;
        else if (k_len_i != '0) begin
          nxt_valid_q <= 1'b1;
          nxt_addr_q  <= base_addr_i;
          nxt_words_q <= 32'(k_len_i) * 32'(WORDS);
        end
      end
      if (run_q && nxt_valid_q && ar_left_q == 0) begin
        addr_q      <= nxt_addr_q;
        ar_left_q   <= nxt_words_q;
        nxt_valid_q <= 1'b0;
      end

      if (run_q) begin
        perf_busy_cycles_o <= perf_busy_cycles_o + 1;
        if (!row_valid_q && out_ready_i) perf_starved_cycles_o <= perf_starved_cycles_o + 1;

        // Request side
        if (ar_fire) axi_arvalid_o <= 1'b0;
        if (issue) begin
          axi_arvalid_o <= 1'b1;
          axi_araddr_o  <= addr_q;
          axi_arlen_o   <= 8'(len - 1);
          addr_q        <= addr_q + (ADDR_W'(len) << BYTE_BITS);
          ar_left_q     <= ar_left_q - len;
        end
        out_cnt_q  <= out_cnt_q + $bits(out_cnt_q)'(issue)
                      - $bits(out_cnt_q)'(r_fire && axi_rlast_i);
        inflight_q <= inflight_q + (issue ? CNT_W'(len) : CNT_W'(0)) - CNT_W'(r_fire);
        fifo_cnt_q <= fifo_cnt_q + CNT_W'(r_fire) - CNT_W'(pop);

        // Data side
        if (r_fire) begin
          mem[wr_q] <= axi_rdata_i;
          wr_q      <= (wr_q == FIFO_AW'(FIFO_DEPTH - 1)) ? '0 : wr_q + 1'b1;
          if (axi_rresp_i != 2'b00) error_o <= 1'b1;
        end
        if (row_taken) row_valid_q <= 1'b0;
        if (pop) begin
          row_q[wcnt_q * AXI_DW +: AXI_DW] <= mem[rd_q];
          rd_q   <= (rd_q == FIFO_AW'(FIFO_DEPTH - 1)) ? '0 : rd_q + 1'b1;
          wcnt_q <= last_word ? '0 : wcnt_q + 1'b1;
          if (last_word) row_valid_q <= 1'b1;
        end
        rows_left_q <= rows_left_q - KW'(row_taken)
                       + ((start_i && !nxt_valid_q && (k_len_i != '0)
                           && (BYTE_BITS == 0 || base_addr_i[BYTE_BITS-1:0] == '0)) ? k_len_i : '0);
        if (row_taken && rows_left_q == KW'(1) && !(start_i && !nxt_valid_q && k_len_i != '0)
            && !nxt_valid_q) begin
          run_q  <= 1'b0;
          done_o <= 1'b1;
        end
      end
    end
  end
endmodule
