// JATAYU vector unit: the Qwen2.5 decode operators that are not matrix-vector products.
//
// Ops (V_RUN rs1[3:0]):  0 add  1 mul  2 silu  3 rmsnorm  4 softmax  5 rope  6 quant8
//                        7 deq: d = sat(sat(rnd(y*scale, shift)) + bias), y from the GEMV
//                          result, scale and bias from the GEMV epilogue (per lane)
// Every op streams one element per cycle through a 7-stage pipeline with a 2-read,
// 1-write scratchpad. rmsnorm takes 2 passes and softmax 3; between passes a short
// sequencer computes the scalar (1/rms or 1/sum) with serial arithmetic.
// The bit-exact reference is next_level/model/vpu_golden.py.
//
// Datapath: unit X  = rnd(xa*xb + x2a*x2b, shx) then sat32      (stages 2-4)
//           unit Y  = rnd(ya*yb, shy) then sat32 or clip8          (stages 5-7)
// Source a may come from the GEMV accumulators (a_gemv), source b may be a scalar
// (b_scalar), and quant8 may write packed bytes into the GEMV activation buffer (q_to_x).
//
// Commands (cmd_sub_i = funct3), each answered by one resp_valid_o pulse:
//   0 CFG0  rs1 = {src_b, src_a}   rs2 = {dst, len}
//   1 CFG1  rs1 = scal             rs2 = flags: [5:0] shift [6] a_gemv [7] b_scalar
//                                               [8] q_to_x  [15:12] log2(head dim)
//   2 CFG2  rs1 = scal2
//   3 WR    rs1 = data             rs2 = address
//   4 RD    rs1 = address          rd  = word
//   5 TAB   rs1 = {sin, cos} Q1.14 rs2 = index (RoPE table)
//   6 RUN   rs1 = op               rd  = 0 ok, 1 bad configuration
//   7 PERF  rd = cycles taken by the last RUN
module vpu #(
    parameter int DEPTH   = 16384,  // scratchpad words
    parameter int LANES   = 64,     // GEMV accumulators visible as source a
    parameter int TAB_N   = 64,     // RoPE table entries (head dim up to 2*TAB_N)
    parameter int XW      = 11      // GEMV activation buffer word address width
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    cmd_valid_i,
    output logic                    cmd_ready_o,
    input  logic [2:0]              cmd_sub_i,
    input  logic [31:0]             cmd_rs1_i,
    input  logic [31:0]             cmd_rs2_i,
    output logic                    resp_valid_o,
    output logic [31:0]             resp_data_o,
    output logic                    resp_we_o,
    input  logic [LANES*32-1:0]     gv_y_i,
    input  logic [2*LANES*32-1:0]   gv_epi_i = '0,  // LANES scales, then LANES biases
    output logic                    x_we_o,
    output logic [XW-1:0]           x_addr_o,
    output logic [31:0]             x_data_o
);
  localparam int AW = $clog2(DEPTH);
  localparam logic signed [33:0] ONE = 34'sd65536;
  localparam logic [3:0] OP_ADD = 0, OP_MUL = 1, OP_SILU = 2, OP_RMS = 3, OP_SM = 4,
                         OP_ROPE = 5, OP_QUANT = 6, OP_DEQ = 7;

  // ------------------------------------------------------------ configuration
  logic [15:0] len_q, src_a_q, src_b_q, dst_q;
  logic [5:0]  shift_q;
  logic        a_gemv_q, b_scalar_q, q_to_x_q;
  logic [3:0]  hd_log2_q, op_q;
  logic [31:0] scal_q, scal2_q, perf_q, cyc_q;
  logic [31:0] tab_q [TAB_N];

  // ------------------------------------------------------------ scratchpad
  logic [31:0] mem [DEPTH];
  logic [AW-1:0] ra_addr, rb_addr, w_addr;
  logic [31:0]   ra_q, rb_q, w_data;
  logic          w_en;
  always_ff @(posedge clk_i) begin
    ra_q <= mem[ra_addr];
    rb_q <= mem[rb_addr];
    if (w_en) mem[w_addr] <= w_data;
  end

  // ------------------------------------------------------------ control
  typedef enum logic [3:0] {S_IDLE, S_PASS, S_DRAIN, S_MEAN, S_NORM, S_RSQ, S_DIV, S_INV, S_RESP} st_t;
  st_t st_q;
  logic [1:0]  pass_q;
  logic [15:0] i_q;            // issue index
  logic [5:0]  ser_q;          // serial step counter
  logic [31:0] resp_data_q;
  logic        resp_we_q, resp_rd_q;

  // scalars produced between passes
  logic [63:0]  acc_q;         // rmsnorm sum of squares
  logic [95:0]  mul_q;         // serial product acc * inv_n
  logic [63:0]  m_q;           // mean + eps
  logic signed [7:0] e_q;      // normalisation exponent
  logic [8:0]   rsq_i_q;
  logic [15:0]  rsq_f_q;
  logic [16:0]  r_q;           // 1/sqrt mantissa, Q.16
  logic [5:0]   sh_rms_q;
  logic signed [31:0] max_q;   // softmax max
  logic [40:0]  sum_q;         // softmax sum of Q.24 terms
  logic [41:0]  rem_q;
  logic [56:0]  quo_q;
  logic [32:0]  inv_q;         // 2^56 / sum

  wire is_rms1 = (op_q == OP_RMS) && (pass_q == 0);
  wire is_rms2 = (op_q == OP_RMS) && (pass_q == 1);
  wire is_sm1  = (op_q == OP_SM)  && (pass_q == 0);
  wire is_sm2  = (op_q == OP_SM)  && (pass_q == 1);
  wire is_sm3  = (op_q == OP_SM)  && (pass_q == 2);
  wire [15:0] half = 16'd1 << (hd_log2_q - 1);
  wire        writes = !(is_rms1 || is_sm1);

  // pipeline valid and index per stage (1..7)
  logic        v [1:7];
  logic [15:0] ix [1:7];
  wire pipe_empty = !(v[1] || v[2] || v[3] || v[4] || v[5] || v[6] || v[7]);
  wire issuing    = (st_q == S_PASS);

  assign cmd_ready_o  = (st_q == S_IDLE);
  assign resp_valid_o = (st_q == S_RESP);
  assign resp_data_o  = resp_rd_q ? ra_q : resp_data_q;
  assign resp_we_o    = resp_we_q;

  // read address selection
  always_comb begin
    ra_addr = AW'(cmd_rs1_i);
    rb_addr = '0;
    if (st_q != S_IDLE) begin
      ra_addr = AW'((is_sm3 ? dst_q : src_a_q) + i_q);
      rb_addr = (op_q == OP_ROPE) ? AW'(src_a_q + (i_q ^ half)) : AW'(src_b_q + i_q);
    end
  end

  // side operands that arrive with the RAM data in stage 1
  logic [31:0] gy_q, tb_q, es_q, ec_q;
  always_ff @(posedge clk_i) begin
    gy_q <= gv_y_i[i_q[$clog2(LANES)-1:0]*32 +: 32];
    es_q <= gv_epi_i[i_q[$clog2(LANES)-1:0]*32 +: 32];
    ec_q <= gv_epi_i[(LANES + 32'(i_q[$clog2(LANES)-1:0]))*32 +: 32];
    tb_q <= tab_q[i_q[$clog2(TAB_N)-1:0] & (half[$clog2(TAB_N)-1:0] - 1'b1)];
  end

  // ------------------------------------------------------------ stage 1: operand select
  logic signed [31:0] a1, b1;
  assign a1 = (a_gemv_q || op_q == OP_DEQ) ? $signed(gy_q) : $signed(ra_q);
  assign b1 = (op_q == OP_DEQ) ? $signed(es_q) : b_scalar_q ? $signed(scal_q) : $signed(rb_q);
  logic signed [31:0] c2, c3, c4, c5;   // deq bias, carried to stage 5
  always_ff @(posedge clk_i) begin c2 <= ec_q; c3 <= c2; c4 <= c3; c5 <= c4; end
  wire lo1 = (ix[1] & half) == 0;

  logic signed [33:0] xa2, xb2;
  logic signed [31:0] x2a2, a2, b2;
  logic signed [16:0] x2b2;
  logic [5:0]         shx2;
  logic [8:0]         sidx2;
  logic [11:0]        sfr2;
  logic               sneg2, sbig2;
  logic signed [32:0] zd;
  logic [32:0]        ax;
  always_comb begin
    zd = 33'(a1) - 33'(max_q);
    ax = a1[31] ? 33'(-(34'(a1))) : 33'(a1);
  end

  always_ff @(posedge clk_i) begin
    a2 <= a1; b2 <= b1;
    xa2 <= 34'(a1); xb2 <= '0; x2a2 <= '0; x2b2 <= '0; shx2 <= 0;
    sneg2 <= a1[31]; sbig2 <= (ax >= 33'(16 * 65536));
    sidx2 <= 9'(ax >> 12); sfr2 <= ax[11:0];
    unique case (op_q)
      OP_ADD:   begin xb2 <= 34'sd1; x2a2 <= b1; x2b2 <= 17'sd1; end
      OP_MUL, OP_QUANT, OP_DEQ: begin xb2 <= 34'(b1); shx2 <= shift_q; end
      OP_RMS:   if (pass_q == 0) begin xb2 <= 34'(a1); shx2 <= 6'd16; end
                else begin xb2 <= $signed({17'b0, r_q}); shx2 <= sh_rms_q; end
      OP_SM:    if (pass_q == 1) begin
                  xa2 <= (zd < -33'sd2097152) ? -34'sd2097152 : 34'(zd);
                  xb2 <= 34'sd94548; shx2 <= 6'd16;
                end else begin xb2 <= $signed({1'b0, inv_q}); shx2 <= 6'd40; end
      OP_ROPE:  begin xb2 <= 34'($signed(tb_q[15:0])); x2a2 <= b1;
                  x2b2 <= lo1 ? -(17'($signed(tb_q[31:16]))) : 17'($signed(tb_q[31:16]));
                  shx2 <= 6'd14; end
      default:  ;
    endcase
  end

  // ------------------------------------------------------------ stage 2: multiply
  logic signed [67:0] px3;
  logic [5:0]  shx3;
  logic signed [31:0] a3, b3;
  logic [16:0] l0_3, dl_3;
  logic [11:0] sfr3;
  logic        sneg3, sbig3;
  always_ff @(posedge clk_i) begin
    px3  <= 68'(xa2 * xb2) + 68'(x2a2 * x2b2);
    shx3 <= shx2; a3 <= a2; b3 <= b2;
    l0_3 <= vpu_lut_pkg::sig_lut(sidx2);
    dl_3 <= vpu_lut_pkg::sig_lut(sidx2 + 9'd1) - vpu_lut_pkg::sig_lut(sidx2);
    sfr3 <= sfr2; sneg3 <= sneg2; sbig3 <= sbig2;
  end

  // ------------------------------------------------------------ stage 3: round
  function automatic logic signed [67:0] rnd68(input logic signed [67:0] x, input logic [5:0] s);
    rnd68 = (s == 0) ? x : ((x + (68'sd1 <<< (s - 1))) >>> s);
  endfunction
  logic signed [67:0] rx4;
  logic signed [31:0] a4, b4;
  logic [16:0] sp4;
  logic        sneg4, sbig4;
  always_ff @(posedge clk_i) begin
    rx4 <= rnd68(px3, shx3);
    a4 <= a3; b4 <= b3;
    sp4 <= l0_3 + 17'((30'(dl_3) * 30'(sfr3)) >> 12);
    sneg4 <= sneg3; sbig4 <= sbig3;
  end

  // ------------------------------------------------------------ stage 4: saturate
  function automatic logic signed [31:0] sat32(input logic signed [67:0] x);
    if (x > 68'sd2147483647)       sat32 = 32'sh7fffffff;
    else if (x < -68'sd2147483648) sat32 = 32'sh80000000;
    else                           sat32 = x[31:0];
  endfunction
  logic signed [31:0] sx5, a5, b5;
  logic [16:0] sg5;
  always_ff @(posedge clk_i) begin
    sx5 <= sat32(rx4);
    a5 <= a4; b5 <= b4;
    sg5 <= sneg4 ? (17'd65536 - (sbig4 ? 17'd65536 : sp4)) : (sbig4 ? 17'd65536 : sp4);
  end

  // ------------------------------------------------------------ stage 5: second multiply
  logic signed [64:0] py6;
  logic [5:0]  shy6;
  logic signed [15:0] ip6;
  logic [17:0] e0_6, de_6;
  logic [7:0]  efr6;
  always_ff @(posedge clk_i) begin
    unique case (op_q)
      OP_SILU: begin py6 <= 65'(a5 * $signed({1'b0, sg5})); shy6 <= 6'd16; end
      OP_RMS:  begin py6 <= 65'(sx5 * b5);                  shy6 <= 6'd16; end
      OP_DEQ:  begin py6 <= 65'(sx5) + 65'(c5);             shy6 <= 6'd0;  end
      default: begin py6 <= 65'(sx5);                       shy6 <= 6'd0;  end
    endcase
    ip6  <= 16'(sx5 >>> 16);
    e0_6 <= vpu_lut_pkg::exp2_lut({1'b0, sx5[15:8]});
    de_6 <= vpu_lut_pkg::exp2_lut({1'b0, sx5[15:8]} + 9'd1) - vpu_lut_pkg::exp2_lut({1'b0, sx5[15:8]});
    efr6 <= sx5[7:0];
  end

  // ------------------------------------------------------------ stage 6: round
  logic signed [64:0] ry7;
  logic [17:0] t7;
  logic [5:0]  esh7;
  always_ff @(posedge clk_i) begin
    ry7  <= (shy6 == 0) ? py6 : ((py6 + (65'sd1 <<< (shy6 - 1))) >>> shy6);
    t7   <= e0_6 + 18'((26'(de_6) * 26'(efr6)) >> 8);
    esh7 <= (-ip6 > 16'sd63) ? 6'd63 : 6'(-ip6);
  end

  // ------------------------------------------------------------ stage 7: result
  logic [31:0] res7, ex7;
  logic [7:0]  q7;
  logic [31:0] pk_q;
  always_comb begin
    ex7 = (esh7 == 0) ? 32'({t7, 8'b0})
                      : 32'((64'({t7, 8'b0}) + (64'd1 << (esh7 - 1))) >> esh7);
    q7  = (ry7 > 65'sd127) ? 8'h7f : (ry7 < -65'sd128) ? 8'h80 : ry7[7:0];
    res7 = is_sm2 ? ex7 : sat32(68'(ry7));
  end
  wire [31:0] pk_word = (ix[7][1:0] == 0) ? {24'b0, q7} : (pk_q | (32'(q7) << (8 * ix[7][1:0])));
  wire        pk_last = (ix[7][1:0] == 2'd3) || (ix[7] == len_q - 1);

  // ------------------------------------------------------------ write port and x port
  always_comb begin
    w_en = 1'b0; w_addr = AW'(cmd_rs2_i); w_data = cmd_rs1_i;
    x_we_o = 1'b0; x_addr_o = XW'(dst_q + (ix[7] >> 2)); x_data_o = pk_word;
    if (st_q == S_IDLE) begin
      w_en = cmd_valid_i && (cmd_sub_i == 3'd3);
    end else if (v[7] && writes) begin
      if (op_q == OP_QUANT) begin
        w_addr = AW'(dst_q + (ix[7] >> 2)); w_data = pk_word;
        w_en   = pk_last && !q_to_x_q;
        x_we_o = pk_last && q_to_x_q;
      end else begin
        w_en = 1'b1; w_addr = AW'(dst_q + ix[7]); w_data = res7;
      end
    end
  end

  // ------------------------------------------------------------ sequencer
  logic [6:0] p_msb;
  always_comb begin
    p_msb = 0;
    for (int b = 0; b < 64; b++) if (m_q[b]) p_msb = 7'(b);
  end
  wire signed [7:0] e_n = (((p_msb - 7'd30) & 7'd1) == 0) ? 8'(p_msb) - 8'sd30 : 8'(p_msb) - 8'sd31;
  wire [63:0] mn_n = (e_n >= 0) ? (m_q >> e_n) : (m_q << (-e_n));
  wire [63:0] m_sum = 64'(mul_q >> 32) + 64'(scal2_q);
  logic signed [39:0] r0_s, dr_s, f_s;
  always_comb begin
    r0_s = 40'(vpu_lut_pkg::rsq_lut(rsq_i_q));
    dr_s = 40'(vpu_lut_pkg::rsq_lut(rsq_i_q + 9'd1)) - r0_s;
    f_s  = 40'(rsq_f_q);
  end

  logic cfg_bad;
  always_comb begin
    cfg_bad = (len_q == 0) || (cmd_rs1_i[3:0] > OP_DEQ)
           || ((a_gemv_q || cmd_rs1_i[3:0] == OP_DEQ) && (32'(len_q) > LANES))
           || ((cmd_rs1_i[3:0] == OP_ROPE) && ((hd_log2_q == 0) || (half > TAB_N)
               || ((len_q & ((16'd1 << hd_log2_q) - 1)) != 0)));
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= S_IDLE; pass_q <= 0; i_q <= 0; ser_q <= 0;
      len_q <= 0; src_a_q <= 0; src_b_q <= 0; dst_q <= 0; shift_q <= 0;
      a_gemv_q <= 0; b_scalar_q <= 0; q_to_x_q <= 0; hd_log2_q <= 0; op_q <= 0;
      scal_q <= 0; scal2_q <= 0; perf_q <= 0; cyc_q <= 0;
      resp_data_q <= 0; resp_we_q <= 0; resp_rd_q <= 0;
      acc_q <= 0; mul_q <= 0; m_q <= 0; e_q <= 0; rsq_i_q <= 0; rsq_f_q <= 0;
      r_q <= 0; sh_rms_q <= 0; max_q <= 0; sum_q <= 0; rem_q <= 0; quo_q <= 0; inv_q <= 0;
      pk_q <= 0;
      for (int k = 1; k <= 7; k++) begin v[k] <= 1'b0; ix[k] <= '0; end
    end else begin
      // pipeline advance
      v[1] <= issuing && (i_q < len_q); ix[1] <= i_q;
      for (int k = 2; k <= 7; k++) begin v[k] <= v[k-1]; ix[k] <= ix[k-1]; end
      if (st_q != S_IDLE && st_q != S_RESP) cyc_q <= cyc_q + 1;

      // reductions
      if (v[1] && is_sm1) max_q <= ($signed(a1) > max_q) ? a1 : max_q;
      if (v[4] && is_rms1) acc_q <= acc_q + 64'(rx4);
      if (v[7] && is_sm2) sum_q <= sum_q + 41'(ex7);
      if (v[7] && op_q == OP_QUANT) pk_q <= pk_word;

      unique case (st_q)
        S_IDLE: if (cmd_valid_i) begin
          resp_we_q <= 1'b0; resp_rd_q <= 1'b0; resp_data_q <= 0;
          st_q <= S_RESP;
          unique case (cmd_sub_i)
            3'd0: begin src_a_q <= cmd_rs1_i[15:0]; src_b_q <= cmd_rs1_i[31:16];
                        len_q <= cmd_rs2_i[15:0]; dst_q <= cmd_rs2_i[31:16]; end
            3'd1: begin scal_q <= cmd_rs1_i; shift_q <= cmd_rs2_i[5:0]; a_gemv_q <= cmd_rs2_i[6];
                        b_scalar_q <= cmd_rs2_i[7]; q_to_x_q <= cmd_rs2_i[8];
                        hd_log2_q <= cmd_rs2_i[15:12]; end
            3'd2: scal2_q <= cmd_rs1_i;
            3'd3: ;  // write handled by the write port
            3'd4: begin resp_rd_q <= 1'b1; resp_we_q <= 1'b1; end
            3'd5: tab_q[cmd_rs2_i[$clog2(TAB_N)-1:0]] <= cmd_rs1_i;
            3'd6: begin
              resp_we_q <= 1'b1;
              if (cfg_bad) resp_data_q <= 32'd1;
              else begin
                op_q <= cmd_rs1_i[3:0]; pass_q <= 0; i_q <= 0; cyc_q <= 0;
                acc_q <= 0; sum_q <= 0; max_q <= 32'sh80000000;
                st_q <= S_PASS;
              end
            end
            3'd7: begin resp_we_q <= 1'b1; resp_data_q <= perf_q; end
            default: ;
          endcase
        end

        S_PASS: begin
          i_q <= i_q + 1;
          if (i_q == len_q - 1) st_q <= S_DRAIN;
        end

        S_DRAIN: if (pipe_empty && !v[1]) begin
          i_q <= 0;
          if (is_rms1) begin
            st_q <= S_MEAN; ser_q <= 0; mul_q <= 0;
          end else if (is_sm1) begin
            pass_q <= 1; st_q <= S_PASS;
          end else if (is_sm2) begin
            st_q <= S_DIV; ser_q <= 0; rem_q <= 0; quo_q <= 0;
          end else begin
            perf_q <= cyc_q + 1; st_q <= S_RESP;
          end
        end

        S_MEAN: begin   // mul = acc * inv_n, one bit of inv_n per cycle, MSB first
          mul_q <= (mul_q << 1) + (scal_q[31 - ser_q] ? 96'(acc_q) : 96'd0);
          ser_q <= ser_q + 1;
          if (ser_q == 31) st_q <= S_NORM;
        end

        S_NORM: begin   // m = mean + eps, then normalise
          if (ser_q == 32) begin
            m_q <= (m_sum == 0) ? 64'd1 : m_sum;
            ser_q <= 33;
          end else begin
            e_q <= e_n;
            rsq_i_q <= 9'((mn_n[31:0] >> 23) - 32'd128);
            rsq_f_q <= mn_n[22:7];
            st_q <= S_RSQ;
          end
        end

        S_RSQ: begin
          r_q <= 17'(r0_s + ((dr_s * f_s) >>> 16));
          sh_rms_q <= 6'(8'sd16 + ((e_q + 8'sd14) >>> 1));
          pass_q <= 1; st_q <= S_PASS;
        end

        S_DIV: begin    // inv = floor(2^56 / sum), restoring, one quotient bit per cycle
          if (({rem_q[40:0], (ser_q == 0)}) >= 42'(sum_q)) begin
            rem_q <= {rem_q[40:0], (ser_q == 0)} - 42'(sum_q);
            quo_q <= {quo_q[55:0], 1'b1};
          end else begin
            rem_q <= {rem_q[40:0], (ser_q == 0)};
            quo_q <= {quo_q[55:0], 1'b0};
          end
          ser_q <= ser_q + 1;
          if (ser_q == 56) st_q <= S_INV;
        end

        S_INV: begin
          inv_q <= quo_q[32:0];
          pass_q <= 2; st_q <= S_PASS;
        end
        S_RESP: st_q <= S_IDLE;
        default: st_q <= S_IDLE;
      endcase
    end
  end
endmodule
