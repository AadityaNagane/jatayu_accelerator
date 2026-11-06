#!/usr/bin/env python3
"""One Qwen2.5 decoder layer (decode, one token) as a coprocessor instruction program.

Writes, for tb/tb_qwen_layer.sv:
  prog.hex   5 words per entry: ctrl, rs1, rs2, expect, arg
             ctrl = kind << 16 | funct7 << 3 | funct3
             kind 0 issue, 1 issue and check rd == expect,
                  2 issue, check, store the 4 result bytes at DRAM arg (contiguous),
                  3 issue, check, store them at arg, arg+64, arg+128, arg+192 (K^T column),
                  4 phase marker (arg = phase index, nothing issued)
                  5 DRAM preload: 4 bytes of rs1 at arg (model data, nothing issued)
  phases.txt phase names
It also runs the same layer in floating point with the same INT8 weights and reports
how far the fixed-point result is from it.

Weights and the past KV cache are the hash bytes the testbench memory returns
(mem_byte below), with per-channel scales chosen here. They are random, not Qwen
weights: this checks the datapath and the schedule, not model accuracy.
"""
import argparse
import math
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import vpu_golden as G  # noqa: E402

ONE = G.ONE
F7_MM, F7_VEC = 0b0001011, 0b0001101
GV_RUN, GV_READ = 6, 7
V_CFG0, V_CFG1, V_CFG2, V_WR, V_RD, V_TAB, V_RUN = range(7)
LANES = 64

# scratchpad map (words)
X, XN, Q, K, V, S = 0, 1024, 2048, 3072, 3200, 3328
ATT, O, GT, UP, SCL, BIAS, GAM, KQ, VQ, H = 4096, 5120, 6144, 6272, 6400, 6528, 6656, 7680, 7744, 8192


def mem_bytes(addr, n):
    """Signed bytes of the testbench memory: h = (a+7)*2654435761 mod 2^64, h[31:24]^h[15:8]."""
    a = np.arange(addr, addr + n, dtype=np.uint64)
    h = (a + np.uint64(7)) * np.uint64(2654435761)
    b = ((h >> np.uint64(24)) & np.uint64(0xFF)) ^ ((h >> np.uint64(8)) & np.uint64(0xFF))
    return b.astype(np.int64) - ((b.astype(np.int64) & 0x80) << 1)


class Prog:
    def __init__(self):
        self.words, self.phases, self.n_issue = [], [], 0

    def op(self, f7, f3, rs1=0, rs2=0, kind=0, expect=0, arg=0):
        self.words += [(kind << 16) | (f7 << 3) | f3, rs1 & 0xFFFFFFFF, rs2 & 0xFFFFFFFF,
                       expect & 0xFFFFFFFF, arg & 0xFFFFFFFF]
        self.n_issue += 1

    def preload(self, addr, words):
        """Model data that sits in DRAM next to the weights (not an instruction)."""
        for i, w in enumerate(words):
            self.words += [5 << 16, w & 0xFFFFFFFF, 0, 0, addr + 4 * i]

    def phase(self, name):
        self.words += [4 << 16, 0, 0, 0, len(self.phases)]
        self.phases.append(name)

    # vector unit helpers
    def wr(self, addr, vals):
        for i, v in enumerate(vals):
            self.op(F7_VEC, V_WR, v, addr + i)

    def run(self, op, n, a=0, b=0, dst=0, shift=0, scal=0, scal2=0, a_gemv=0, b_scalar=0, q_to_x=0, hd_log2=0):
        flags = shift | (a_gemv << 6) | (b_scalar << 7) | (q_to_x << 8) | (hd_log2 << 12)
        self.op(F7_VEC, V_CFG0, (b << 16) | a, (dst << 16) | n)
        self.op(F7_VEC, V_CFG1, scal, flags)
        if op == G.OP_RMS:
            self.op(F7_VEC, V_CFG2, scal2)
        self.op(F7_VEC, V_RUN, op, 0, kind=1, expect=0)

    def check(self, addr, vals):
        for i, v in enumerate(vals):
            self.op(F7_VEC, V_RD, addr + i, 0, kind=1, expect=v)


def q16(x):
    return int(math.floor(x * ONE + 0.5))


def quant_params(absmax, sh=30):
    """INT8 scale s with absmax -> 127, and the Q16.16 -> INT8 multiplier at shift sh."""
    s = max(absmax, 1e-9) / 127.0
    return s, int(round(2 ** sh / (s * ONE)))


def scale_shift(vals):
    """Largest shift that keeps every round(v * 2^sh) below 2^30."""
    sh = 0
    while sh < 40 and max(abs(v) for v in vals) * 2 ** (sh + 1) < 2 ** 30:
        sh += 1
    return sh


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="build/qwen_layer")
    ap.add_argument("--d", type=int, default=896)
    ap.add_argument("--heads", type=int, default=14)
    ap.add_argument("--kv-heads", type=int, default=2)
    ap.add_argument("--ffn", type=int, default=4864)
    ap.add_argument("--pos", type=int, default=100)
    ap.add_argument("--seed", type=int, default=3)
    ap.add_argument("--wbits", type=int, choices=[8, 4], default=8,
                    help="projection weights: 8 = 64-lane INT8 jobs, 4 = 128-lane INT4 jobs (v2 only)")
    ap.add_argument("--schedule", choices=["v1", "v2"], default="v2",
                    help="v1: blocking GEMV, scales written by V_WR. v2: queued GEMV, scales in epilogue rows")
    args = ap.parse_args()
    d, nh, nkv, hd, ffn, pos = args.d, args.heads, args.kv_heads, 64, args.ffn, args.pos
    T = pos + 1
    assert d % 128 == 0 and ffn % 128 == 0 and T <= 512
    rng = np.random.default_rng(args.seed)
    P = Prog()

    # DRAM layout (byte addresses)
    WQ, WK, WV, WO = 0x0100_0000, 0x0200_0000, 0x0280_0000, 0x0300_0000
    WG, WU, WD = 0x0400_0000, 0x0600_0000, 0x0800_0000
    KC, VC = 0x0A00_0000, 0x0B00_0000          # K^T and V caches
    KST, VST = 0x10_0000, 0x10_0000             # per KV head

    v2 = args.schedule == "v2"
    assert v2 or args.wbits == 8
    W4 = args.wbits == 4
    CL = 128 if W4 else 64                       # output channels per GEMV job
    EPI = 16 if v2 else 0                        # epilogue rows: 128 scale words, then 128 bias words

    def wmat(base, k, n):
        """Weights W[k][n] as CL-lane chunks of K 64-byte rows (plus EPI epilogue rows in v2).
        INT4: lane 2m is the low nibble of byte m, lane 2m+1 the high nibble, both signed."""
        m = np.zeros((k, n), dtype=np.int64)
        for j in range(n // CL):
            rows = mem_bytes(base + j * (k + EPI) * LANES, k * LANES).reshape(k, LANES)
            if W4:
                u = rows & 0xFF
                lo, hi = u & 0xF, u >> 4
                lo, hi = lo - ((lo & 8) << 1), hi - ((hi & 8) << 1)
                rows = np.stack([lo, hi], axis=2).reshape(k, 2 * LANES)
            m[:, j * CL:(j + 1) * CL] = rows
        return m

    WSTD = 4.6 if W4 else 74.0                   # std of a uniform INT4 / INT8 weight

    def wscale(k, n, out_std):
        return rng.uniform(0.5, 1.5, n) * out_std / (WSTD * math.sqrt(k))

    Wq, Wk, Wv, Wo = wmat(WQ, d, nh * hd), wmat(WK, d, nkv * hd), wmat(WV, d, nkv * hd), wmat(WO, nh * hd, d)
    Wg, Wu, Wd = wmat(WG, d, ffn), wmat(WU, d, ffn), wmat(WD, ffn, d)
    sq, sk, sv = wscale(d, nh * hd, 2.0), wscale(d, nkv * hd, 2.0), wscale(d, nkv * hd, 1.0)
    so, sg, su, sd = wscale(nh * hd, d, 0.5), wscale(d, ffn, 2.0), wscale(d, ffn, 1.0), wscale(ffn, d, 0.3)
    bq, bk, bv = rng.normal(0, 0.3, nh * hd), rng.normal(0, 0.3, nkv * hd), rng.normal(0, 0.1, nkv * hd)
    g1, g2 = rng.uniform(0.5, 2.0, d), rng.uniform(0.5, 2.0, d)
    x_in = rng.normal(0, 1.0, d)
    x_in[rng.choice(d, 4, replace=False)] *= 20       # a few large residual channels, as in real LLMs

    def gemv_int(x8, Wm):
        return [int(v) for v in (np.array(x8, dtype=np.int64) @ Wm)]

    def pipe(jobs):
        """jobs: (address, K, epilogue rows, post[, int4]) where post() emits the ops that use the result.
        v1 runs each job and waits. v2 queues job i+1 before running job i's post ops, so the
        DMA fetches the next chunk while the vector unit works and the engine computes."""
        def rs2(job):
            return job[1] | (job[2] << 16) | ((job[4] if len(job) > 4 else 0) << 21)
        if not v2:
            for job in jobs:
                P.op(F7_MM, GV_RUN, job[0], rs2(job), kind=1, expect=0)
                job[3]()
            return
        for i, job in enumerate(jobs):
            P.op(F7_MM, GV_RUN, job[0], rs2(job) | (1 << 31), kind=1, expect=0)
            if i:
                jobs[i - 1][3]()
        P.op(F7_MM, GV_RUN, 0, 1 << 30, kind=1, expect=0)      # wait for the last job
        jobs[-1][3]()

    # ------------------------------------------------------------------ fixed point
    x = [q16(v) for v in x_in]
    P.phase("load input and gamma")
    P.wr(X, x)

    def rmsnorm_phase(g, name):
        P.phase(name)
        gq = [q16(v) for v in g]
        P.wr(GAM, gq)
        P.run(G.OP_RMS, d, a=X, b=GAM, dst=XN, scal=(1 << 32) // d, scal2=1)
        return G.rmsnorm(x, gq, (1 << 32) // d, 1)

    def quant_to_x(vals_q16, addr, n):
        s, m = quant_params(max(abs(v) for v in vals_q16) / ONE)
        P.run(G.OP_QUANT, n, a=addr, dst=0, shift=30, scal=m, b_scalar=1, q_to_x=1)
        return s, G.quant8(vals_q16, [m] * n, 30)

    def chunk_job(base, k, j, y, scale, sh, bias, dst, out, extra=None):
        """One CL-lane chunk: GEMV, then dequantise (+bias) into dst. Returns a pipe() job."""
        sl = slice(j * CL, (j + 1) * CL)
        sc = [int(round(v * 2 ** sh)) for v in scale[sl]]
        bb = [q16(v) for v in bias[sl]] if bias is not None else [0] * CL
        addr = base + j * (k + EPI) * LANES
        if v2:
            pad = [0] * (128 - CL)
            P.preload(addr + k * LANES, sc + pad + bb + pad)

        def post():
            if v2:
                P.run(G.OP_DEQ, CL, dst=dst, shift=sh)
                out[j] = G.deq(y[sl], sc, bb, sh)
            else:
                P.wr(SCL, sc)
                P.run(G.OP_MUL, CL, a=0, b=SCL, dst=dst, shift=sh, a_gemv=1)
                part = G.vmul(y[sl], sc, sh)
                if bias is not None:
                    P.wr(BIAS, bb)
                    P.run(G.OP_ADD, CL, a=dst, b=BIAS, dst=dst)
                    part = G.vadd(part, bb)
                out[j] = part
            if extra:
                extra()
        return (addr, k, EPI, post, int(W4))

    def proj_jobs(x8, s_x, Wm, base, s_w, bias, dst, out):
        k, n = Wm.shape
        y = gemv_int(x8, Wm)
        scale = [s_x * s_w[i] * ONE for i in range(n)]
        sh = scale_shift(scale)
        return [chunk_job(base, k, j, y, scale, sh, bias, dst + j * CL, out) for j in range(n // CL)]

    def flat(chunks):
        return [v for c in chunks for v in c]

    xn = rmsnorm_phase(g1, "rmsnorm 1")
    P.check(XN, xn[:4])

    P.phase("q, k, v projections")
    s_xn, xn8 = quant_to_x(xn, XN, d)
    qo, ko, vo = [None] * (nh * hd // CL), [None] * (nkv * hd // CL), [None] * (nkv * hd // CL)
    pipe(proj_jobs(xn8, s_xn, Wq, WQ, sq, bq, Q, qo) + proj_jobs(xn8, s_xn, Wk, WK, sk, bk, K, ko)
         + proj_jobs(xn8, s_xn, Wv, WV, sv, bv, V, vo))
    q, k, v = flat(qo), flat(ko), flat(vo)
    P.check(Q, q[:4])

    P.phase("rope and kv-cache append")
    tab = [(int(math.floor(16384 * math.cos(pos * 1e6 ** (-2 * j / hd)) + 0.5)),
            int(math.floor(16384 * math.sin(pos * 1e6 ** (-2 * j / hd)) + 0.5))) for j in range(hd // 2)]
    for j, (c, s) in enumerate(tab):
        P.op(F7_VEC, V_TAB, ((s & 0xFFFF) << 16) | (c & 0xFFFF), j)
    P.run(G.OP_ROPE, nh * hd, a=Q, dst=ATT, hd_log2=6)      # rotated q lands in ATT for now
    qr = G.rope(q, tab, hd)
    P.run(G.OP_ROPE, nkv * hd, a=K, dst=S, hd_log2=6)
    kr = G.rope(k, tab, hd)
    # KV-cache scales: calibrated so the new token fits; the past entries (hash bytes) share them
    s_kc = max(abs(t) for t in kr) / ONE / 127
    s_vc = max(abs(t) for t in v) / ONE / 127
    mk = int(round(2 ** 30 / (s_kc * ONE)))
    mv = int(round(2 ** 30 / (s_vc * ONE)))
    P.run(G.OP_QUANT, nkv * hd, a=S, dst=KQ, shift=30, scal=mk, b_scalar=1)
    P.run(G.OP_QUANT, nkv * hd, a=V, dst=VQ, shift=30, scal=mv, b_scalar=1)
    k8, v8 = G.quant8(kr, [mk] * len(kr), 30), G.quant8(v, [mv] * len(v), 30)
    kw, vw = G.pack8(k8), G.pack8(v8)
    blk, tin = pos // 64, pos % 64
    for g in range(nkv):
        for w in range(hd // 4):
            P.op(F7_VEC, V_RD, KQ + g * 16 + w, 0, kind=3, expect=kw[g * 16 + w],
                 arg=KC + g * KST + blk * 4096 + (4 * w) * 64 + tin)
            P.op(F7_VEC, V_RD, VQ + g * 16 + w, 0, kind=2, expect=vw[g * 16 + w],
                 arg=VC + g * VST + pos * 64 + 4 * w)
    # cache contents as the hardware will read them
    Kc = np.zeros((nkv, T, hd), dtype=np.int64)
    Vc = np.zeros((nkv, T, hd), dtype=np.int64)
    for g in range(nkv):
        for b in range((T + 63) // 64):
            kt = mem_bytes(KC + g * KST + b * 4096, 4096).reshape(hd, 64)
            for t in range(64):
                if b * 64 + t < T:
                    Kc[g, b * 64 + t] = kt[:, t]
        Vc[g] = mem_bytes(VC + g * VST, T * 64).reshape(T, hd)
        Kc[g, pos] = k8[g * hd:(g + 1) * hd]
        Vc[g, pos] = v8[g * hd:(g + 1) * hd]

    P.phase("attention, 14 heads")
    att = []
    for h in range(nh):
        g = h // (nh // nkv)
        qh = qr[h * hd:(h + 1) * hd]
        s_q, mq = quant_params(max(abs(v) for v in qh) / ONE)
        P.run(G.OP_QUANT, hd, a=ATT + h * hd, dst=0, shift=30, scal=mq, b_scalar=1, q_to_x=1)
        q8 = G.quant8(qh, [mq] * hd, 30)
        ssc = s_q * s_kc / math.sqrt(hd) * ONE
        shs = scale_shift([ssc])
        msc = int(round(ssc * 2 ** shs))
        sblk = [None] * ((T + 63) // 64)

        def score_job(b):
            n = min(64, T - 64 * b)
            y = gemv_int(q8, Kc[g, 64 * b:64 * b + 64].T)

            def post():
                P.run(G.OP_MUL, n, a=0, dst=S + 64 * b, shift=shs, scal=msc, a_gemv=1, b_scalar=1)
                sblk[b] = G.vmul(y, [msc] * n, shs)
            return (KC + g * KST + b * 4096, hd, 0, post)
        pipe([score_job(b) for b in range(len(sblk))])
        scores = flat(sblk)
        P.run(G.OP_SOFTMAX, T, a=S, dst=S)
        p = G.softmax(scores)
        P.run(G.OP_QUANT, T, a=S, dst=0, shift=16, scal=127, b_scalar=1, q_to_x=1)
        p8 = G.quant8(p, [127] * T, 16)
        osc = s_vc / 127 * ONE
        sho = scale_shift([osc])
        mo = int(round(osc * 2 ** sho))
        res = []

        def pv_post():
            P.run(G.OP_MUL, hd, a=0, dst=O + h * hd, shift=sho, scal=mo, a_gemv=1, b_scalar=1)
            res.append(G.vmul(gemv_int(p8, Vc[g]), [mo] * hd, sho))
        pipe([(VC + g * VST, T, 0, pv_post)])
        att += res[0]
    P.check(O, att[:4])

    P.phase("o projection and residual")
    s_a, a8 = quant_to_x(att, O, nh * hd)
    oo = [None] * (d // CL)
    pipe(proj_jobs(a8, s_a, Wo, WO, so, None, ATT, oo))
    P.run(G.OP_ADD, d, a=X, b=ATT, dst=X)
    x = G.vadd(x, flat(oo))
    P.check(X, x[:4])

    xn2 = rmsnorm_phase(g2, "rmsnorm 2")

    P.phase("ffn gate, up, silu")
    s_x2, x28 = quant_to_x(xn2, XN, d)
    yg, yu = gemv_int(x28, Wg), gemv_int(x28, Wu)
    scg = [s_x2 * sg[i] * ONE for i in range(ffn)]
    scu = [s_x2 * su[i] * ONE for i in range(ffn)]
    shg, shu = scale_shift(scg), scale_shift(scu)
    nch = ffn // CL
    gto, upo, hch = [None] * nch, [None] * nch, [None] * nch
    jobs = []
    for j in range(nch):
        def silu_g(j=j):
            P.run(G.OP_SILU, CL, a=GT, dst=GT)
            gto[j] = [G.silu(t) for t in gto[j]]

        def mul_gu(j=j):
            P.run(G.OP_MUL, CL, a=GT, b=UP, dst=H + j * CL, shift=16)
            hch[j] = G.vmul(gto[j], upo[j], 16)
        jobs.append(chunk_job(WG, d, j, yg, scg, shg, None, GT, gto, silu_g))
        jobs.append(chunk_job(WU, d, j, yu, scu, shu, None, UP, upo, mul_gu))
    pipe(jobs)
    hval = flat(hch)
    P.check(H, hval[:4])

    P.phase("ffn down and residual")
    s_h, h8 = quant_to_x(hval, H, ffn)
    do = [None] * (d // CL)
    pipe(proj_jobs(h8, s_h, Wd, WD, sd, None, ATT, do))
    P.run(G.OP_ADD, d, a=X, b=ATT, dst=X)
    x = G.vadd(x, flat(do))

    P.phase("read back")
    P.check(X, x)
    P.phase("end")

    # ------------------------------------------------------------------ float reference
    def rms_f(v, g):
        return v / math.sqrt(float(np.mean(v * v)) + 1e-6) * g

    def rope_f(v):
        out = v.copy()
        for hh in range(len(v) // hd):
            seg = v[hh * hd:(hh + 1) * hd]
            for i in range(hd):
                j = i % (hd // 2)
                th = pos * 1e6 ** (-2 * j / hd)
                rot = -seg[i + hd // 2] if i < hd // 2 else seg[i - hd // 2]
                out[hh * hd + i] = seg[i] * math.cos(th) + rot * math.sin(th)
        return out

    xf = x_in.copy()
    n1 = rms_f(xf, g1)
    qf = n1 @ (Wq * sq) + bq
    kf = n1 @ (Wk * sk) + bk
    vf = n1 @ (Wv * sv) + bv
    qf, kf = rope_f(qf), rope_f(kf)
    Kf = Kc.astype(float) * s_kc
    Vf = Vc.astype(float) * s_vc
    for g in range(nkv):
        Kf[g, pos] = kf[g * hd:(g + 1) * hd]
        Vf[g, pos] = vf[g * hd:(g + 1) * hd]
    attf = np.zeros(nh * hd)
    for h in range(nh):
        g = h // (nh // nkv)
        sc = Kf[g] @ qf[h * hd:(h + 1) * hd] / math.sqrt(hd)
        e = np.exp(sc - sc.max())
        attf[h * hd:(h + 1) * hd] = (e / e.sum()) @ Vf[g]
    xf = xf + attf @ (Wo * so)
    n2 = rms_f(xf, g2)
    gf, uf = n2 @ (Wg * sg), n2 @ (Wu * su)
    xf = xf + (gf / (1 + np.exp(-gf)) * uf) @ (Wd * sd)

    xo = np.array(x) / ONE
    delta = np.linalg.norm(xf - x_in)
    err = np.linalg.norm(xo - xf)
    os.makedirs(args.out, exist_ok=True)
    with open(os.path.join(args.out, "prog.hex"), "w") as f:
        f.write("\n".join(f"{w:08x}" for w in P.words) + "\n")
    with open(os.path.join(args.out, "phases.txt"), "w") as f:
        f.write("\n".join(P.phases) + "\n")
    summary = (f"schedule {args.schedule} INT{args.wbits}, layer d={d} heads={nh}/{nkv} ffn={ffn} pos={pos}: {P.n_issue} instructions, "
               f"{len(x)} output words\n"
               f"fixed point vs float (same quantised weights): |out-ref|/|ref-in| = {err / delta:.3e}, "
               f"cosine(layer update) = {float(np.dot(xo - x_in, xf - x_in) / (np.linalg.norm(xo - x_in) * delta)):.6f}")
    with open(os.path.join(args.out, "summary.txt"), "w") as f:
        f.write(summary + "\n")
    print(summary)


if __name__ == "__main__":
    main()
