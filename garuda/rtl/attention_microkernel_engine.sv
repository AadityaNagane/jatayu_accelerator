// Attention Microkernel Engine (latency mode)
// Goal: minimize batch-1 tail latency for dot-product heavy workloads by
// running short K-loops internally (single kick) instead of CPU issuing per-step ops.
//
// This module is intentionally Icarus-friendly and self-contained:
// - operands are staged via explicit load ports (modeling cache-coherent fills)
// - computation is a deterministic 1-word-per-cycle loop (4 INT8 MACs per cycle)
//
`timescale 1ns / 1ps

module attention_microkernel_engine #(
    parameter int unsigned XLEN      = 32,
    parameter int unsigned MAX_K     = 256,  // maximum dot length (elements)
    parameter int unsigned WORD_ELEMS = 4    // 4 int8 per 32-bit word
) (
    input  logic                   clk_i,
    input  logic                   rst_ni,

    // Configuration (latched on cfg_valid_i)
    input  logic                   cfg_valid_i,
    input  logic [$clog2(MAX_K+1)-1:0] cfg_k_i,        // number of int8 elements (multiple of 4 recommended)
    input  logic signed [15:0]      cfg_scale_i,       // fixed-point multiplier (Q8.8 style)
    input  logic [3:0]             cfg_shift_i,       // right shift after scaling
    input  logic signed [31:0]      cfg_clip_min_i,
    input  logic signed [31:0]      cfg_clip_max_i,
    input  logic                   cfg_enable_scale_i,
    input  logic                   cfg_enable_clip_i,

    // Operand staging (packed 4x int8 per 32-bit word)
    input  logic                   load_q_valid_i,
    input  logic [$clog2((MAX_K+WORD_ELEMS-1)/WORD_ELEMS)-1:0] load_q_idx_i,
    input  logic [31:0]            load_q_word_i,

    input  logic                   load_k_valid_i,
    input  logic [$clog2((MAX_K+WORD_ELEMS-1)/WORD_ELEMS)-1:0] load_k_idx_i,
    input  logic [31:0]            load_k_word_i,

    // Execute
    input  logic                   start_i,
    output logic                   busy_o,
    output logic                   done_o,

    // Result
    output logic                   result_valid_o,
    output logic signed [31:0]      result_o
);

  localparam int unsigned MAX_WORDS = (MAX_K + WORD_ELEMS - 1) / WORD_ELEMS;
  localparam int unsigned WORD_W    = $clog2(MAX_WORDS);

  // Staging RAMs (modeled as regs/arrays for simulation simplicity)
  logic [31:0] q_words [0:MAX_WORDS-1];
  logic [31:0] k_words [0:MAX_WORDS-1];

  // Latched config
  logic [$clog2(MAX_K+1)-1:0] k_q;
  logic signed [15:0]         scale_q;
  logic [3:0]                 shift_q;
  logic signed [31:0]         clip_min_q, clip_max_q;
  logic                       en_scale_q, en_clip_q;

  // Engine state
  // RUN reads operands into registers, the next stages multiply and add, DRAIN finishes the sum, MUL and COMBINE apply the
  // optional scale, and FINALIZE clips and responds. No stage holds a multiply and an add.
  typedef enum logic [2:0] {IDLE, RUN, DRAIN, MUL, COMBINE, FINALIZE} state_t;
  state_t state_q, state_d;

  logic [WORD_W-1:0] word_idx_q, word_idx_d;
  logic [WORD_W-1:0] k_words_q;

  logic signed [31:0] acc_q, acc_d;
  logic signed [15:0] p_d [4], p_q [4];     // the four products of one word
  logic [31:0]        q_rd_q, k_rd_q;       // operands read this word
  logic               rd_valid_q;
  logic               p_valid_q;
  logic signed [17:0] sum_q;                // four products added together
  logic               sum_valid_q;
  // Serial multiply for acc * scale: one 34-bit adder over 16 cycles. Scaling runs once per
  // dot product, so four multipliers would cost more and limit the clock.
  logic signed [33:0] mul_hi_q, mul_sum;
  logic [15:0]        mul_lo_q;
  logic [3:0]         mul_cnt_q;
  logic signed [31:0] value_q;              // scaled value, before clipping
  logic signed [47:0] scaled;
  logic signed [31:0] clipped;

  // Four independent 8x8 multiplies, same form as systolic_pe_os.
  for (genvar b = 0; b < 4; b++) begin : g_mul
    logic signed [7:0] qb, kb;
    assign qb     = q_rd_q[8*b +: 8];
    assign kb     = k_rd_q[8*b +: 8];
    assign p_d[b] = qb * kb;
  end

  // Derive number of words from k_q (ceil(k/4))
  always_comb begin
    k_words_q = WORD_W'((k_q + (WORD_ELEMS-1)) / WORD_ELEMS);
  end

  // Right-shift multiply. The sign bit of scale has negative weight, so bit 15 subtracts.
  always_comb begin
    mul_sum = mul_hi_q;
    if (mul_lo_q[0]) begin
      if (mul_cnt_q == 4'd15) mul_sum = mul_hi_q - 34'(acc_q);
      else                    mul_sum = mul_hi_q + 34'(acc_q);
    end
  end
  assign scaled  = 48'({mul_hi_q[31:0], mul_lo_q});
  assign clipped = (value_q > clip_max_q) ? clip_max_q :
                   (value_q < clip_min_q) ? clip_min_q : value_q;

  // Default outputs
  always_comb begin
    state_d = state_q;
    word_idx_d = word_idx_q;
    acc_d = acc_q;

    busy_o = (state_q != IDLE);
    done_o = 1'b0;
    result_valid_o = 1'b0;
    result_o = '0;

    if (sum_valid_q) acc_d = acc_q + 32'(sum_q);

    case (state_q)
      IDLE: begin
        acc_d = '0;
        word_idx_d = '0;
        if (start_i) begin
          state_d = RUN;
        end
      end

      RUN: begin
        // 1 word per cycle (4 multiplies) deterministic loop
        if (word_idx_q == (k_words_q - 1)) begin
          state_d = DRAIN;
        end else begin
          word_idx_d = word_idx_q + 1;
        end
      end

      DRAIN: begin
        // The last products reach acc_q on this edge.
        if (!rd_valid_q && !p_valid_q && !sum_valid_q) begin
          if (en_scale_q) state_d = MUL;
          else            state_d = FINALIZE;
        end
      end

      MUL: if (mul_cnt_q == 4'd15) state_d = COMBINE;

      COMBINE: state_d = FINALIZE;

      FINALIZE: begin
        result_o = en_clip_q ? clipped : value_q;
        result_valid_o = 1'b1;
        done_o = 1'b1;
        state_d = IDLE;
      end

      default: begin
        state_d = IDLE;
      end
    endcase
  end

  // Sequential
  integer i_init;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= IDLE;
      word_idx_q <= '0;
      acc_q <= '0;
      p_valid_q <= 1'b0;
      for (int i = 0; i < 4; i++) p_q[i] <= '0;
      rd_valid_q <= 1'b0;
      sum_valid_q <= 1'b0;
      sum_q <= '0;
      q_rd_q <= '0;
      k_rd_q <= '0;
      mul_hi_q <= '0;
      mul_lo_q <= '0;
      mul_cnt_q <= '0;
      value_q <= '0;

      k_q <= '0;
      scale_q <= '0;
      shift_q <= '0;
      clip_min_q <= '0;
      clip_max_q <= '0;
      en_scale_q <= 1'b0;
      en_clip_q <= 1'b0;

      for (i_init = 0; i_init < MAX_WORDS; i_init = i_init + 1) begin
        q_words[i_init] <= '0;
        k_words[i_init] <= '0;
      end
    end else begin
      state_q <= state_d;
      word_idx_q <= word_idx_d;
      acc_q <= acc_d;

      rd_valid_q <= (state_q == RUN);
      if (state_q == RUN) begin
        q_rd_q <= q_words[word_idx_q];
        k_rd_q <= k_words[word_idx_q];
      end
      p_valid_q <= rd_valid_q;
      if (rd_valid_q) for (int i = 0; i < 4; i++) p_q[i] <= p_d[i];
      sum_valid_q <= p_valid_q;
      if (p_valid_q) sum_q <= 18'(p_q[0]) + 18'(p_q[1]) + 18'(p_q[2]) + 18'(p_q[3]);
      if (state_q == DRAIN) begin
        mul_hi_q  <= '0;
        mul_lo_q  <= scale_q;
        mul_cnt_q <= '0;
      end else if (state_q == MUL) begin
        mul_hi_q  <= mul_sum >>> 1;
        mul_lo_q  <= {mul_sum[0], mul_lo_q[15:1]};
        mul_cnt_q <= mul_cnt_q + 1'b1;
      end
      if (state_q == COMBINE)    value_q <= 32'(scaled >>> (8 + shift_q));
      else if (state_q == DRAIN) value_q <= acc_q;

      // latch config
      if (cfg_valid_i) begin
        k_q <= cfg_k_i;
        scale_q <= cfg_scale_i;
        shift_q <= cfg_shift_i;
        clip_min_q <= cfg_clip_min_i;
        clip_max_q <= cfg_clip_max_i;
        en_scale_q <= cfg_enable_scale_i;
        en_clip_q <= cfg_enable_clip_i;
      end

      // operand staging writes
      if (load_q_valid_i) begin
        q_words[load_q_idx_i] <= load_q_word_i;
      end
      if (load_k_valid_i) begin
        k_words[load_k_idx_i] <= load_k_word_i;
      end
    end
  end

endmodule

