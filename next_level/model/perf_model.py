#!/usr/bin/env python3
"""Per-token performance model for JATAYU running Qwen2.5-0.5B.

Every number here is derived from (a) the public Qwen2.5-0.5B config and (b) cycle
counts measured in RTL simulation (tb_old_array_cycles, tb_systolic_array_os).
Token time = max(compute time, DRAM time): batch-1 decode has to stream every
weight from DRAM once per token, so it is usually bandwidth bound.

Usage: python3 perf_model.py [--md out.md] [--json out.json]
"""
import json, sys

# Qwen2.5-0.5B (config.json on Hugging Face)
CFG = dict(layers=24, hidden=896, heads=14, kv_heads=2, head_dim=64,
           ffn=4864, vocab=151936, tied_embeddings=True)

# Measured in simulation (see ../build/*.log)
OLD_CYCLES_PER_TILE = 34          # 8x8 weights x 8-vector -> 8 outputs (64 MACs)
OLD_MACS_PER_TILE = 64


def layer_gemms(c):
    h, kv = c["hidden"], c["kv_heads"] * c["head_dim"]
    return {  # name: (K, N) for y[1xN] = x[1xK] W[KxN]
        "q_proj": (h, h), "k_proj": (h, kv), "v_proj": (h, kv), "o_proj": (h, h),
        "gate_proj": (h, c["ffn"]), "up_proj": (h, c["ffn"]), "down_proj": (c["ffn"], h),
    }


def token_work(c, ctx):
    """MACs and weight bytes (per byte-per-weight) for one decode token at context ctx."""
    gemm_macs = sum(k * n for k, n in layer_gemms(c).values()) * c["layers"]
    lm_head = c["hidden"] * c["vocab"]
    attn_macs = 2 * c["heads"] * c["head_dim"] * ctx * c["layers"]       # QK^T and P.V
    kv_bytes_int8 = 2 * c["kv_heads"] * c["head_dim"] * ctx * c["layers"]  # read K and V
    return dict(gemm_macs=gemm_macs, lm_head_macs=lm_head, attn_macs=attn_macs,
                weights=gemm_macs + lm_head, kv_bytes=kv_bytes_int8)


def os_tile_cycles(K, rows=8, cols=8):
    # measured: K + ROWS + COLS cycles per tile incl. start beat (912 for K=896)
    return K + rows + cols


def compute_cycles(design, c, w):
    """Cycles to do one decode token's matmuls on each engine."""
    macs = w["weights"]
    if design == "old_8x8":
        return macs / OLD_MACS_PER_TILE * OLD_CYCLES_PER_TILE
    if design.startswith("os_"):           # output-stationary array, batch-1 GEMV
        n = int(design.split("_")[1].split("x")[0])
        # batch 1: only one of the n token rows is real, so each tile yields n outputs
        cyc = 0
        for K, N in list(layer_gemms(c).values()) * c["layers"] + [(c["hidden"], c["vocab"])]:
            cyc += -(-N // n) * os_tile_cycles(K, n, n)
        return cyc
    if design.startswith("gemv_"):         # proposed: every PE gets its own weight
        lanes = int(design.split("_")[1])
        return macs / lanes
    raise ValueError(design)


DESIGNS = [
    ("old_8x8",  "Current RTL (garuda systolic_array.sv)"),
    ("os_8x8",   "New output-stationary 8x8, batch-1 decode"),
    ("os_16x16", "Output-stationary 16x16, batch-1 decode"),
    ("gemv_64",  "Proposed GEMV mode, 64 lanes"),
    ("gemv_256", "Proposed GEMV mode, 256 lanes"),
]

PLATFORMS = [  # name, clock Hz, DRAM bytes/s
    ("FPGA Zynq-7020 @150 MHz, DDR3 4.2 GB/s", 150e6, 4.2e9),
    ("ASIC @1 GHz, LPDDR4x 17 GB/s", 1e9, 17e9),
    ("ASIC @1 GHz, LPDDR5 51 GB/s", 1e9, 51.2e9),
]


def run(ctx=512):
    c = CFG
    w = token_work(c, ctx)
    rows = []
    for pname, f, bw in PLATFORMS:
        for d, dname in DESIGNS:
            cyc = compute_cycles(d, c, w)
            t_comp = cyc / f
            for wbits in (8, 4):
                t_mem = (w["weights"] * wbits / 8 + w["kv_bytes"]) / bw
                t = max(t_comp, t_mem)
                rows.append(dict(platform=pname, design=d, design_name=dname, wbits=wbits,
                                 compute_ms=t_comp * 1e3, dram_ms=t_mem * 1e3, token_ms=t * 1e3,
                                 tok_s=1 / t, bound="compute" if t_comp > t_mem else "DRAM"))
    return dict(config=c, ctx=ctx, work=w, rows=rows,
                readme_claim_us=4.76,
                claim_vs_minimum=dict(
                    min_ms_at_64mac_1ghz=w["weights"] / 64 / 1e9 * 1e3))


def to_md(r):
    w = r["work"]
    out = [f"Qwen2.5-0.5B, decode, context {r['ctx']} tokens\n",
           f"- matmul MACs/token (24 layers): {w['gemm_macs']/1e6:.1f} M",
           f"- LM head MACs/token: {w['lm_head_macs']/1e6:.1f} M",
           f"- attention MACs/token: {w['attn_macs']/1e6:.2f} M",
           f"- weight bytes/token: {w['weights']/1e6:.0f} MB at INT8, {w['weights']/2e6:.0f} MB at INT4",
           f"- KV-cache bytes/token (INT8): {w['kv_bytes']/1e6:.2f} MB",
           f"- floor at a perfect 64 MAC/cycle, 1 GHz: {r['claim_vs_minimum']['min_ms_at_64mac_1ghz']:.2f} ms/token "
           f"(README claims {r['readme_claim_us']} us)\n"]
    cur = None
    for x in r["rows"]:
        if x["platform"] != cur:
            cur = x["platform"]
            out += [f"\n{cur}\n", "| Design | Weights | Compute ms | DRAM ms | Token ms | tok/s | Bound |",
                    "|---|---|---|---|---|---|---|"]
        out.append(f"| {x['design_name']} | INT{x['wbits']} | {x['compute_ms']:.2f} | {x['dram_ms']:.2f} | "
                   f"{x['token_ms']:.2f} | {x['tok_s']:.1f} | {x['bound']} |")
    return "\n".join(out)


if __name__ == "__main__":
    r = run()
    a = sys.argv
    if "--json" in a: json.dump(r, open(a[a.index("--json") + 1], "w"), indent=1)
    md = to_md(r)
    if "--md" in a: open(a[a.index("--md") + 1], "w").write(md + "\n")
    print(md)
