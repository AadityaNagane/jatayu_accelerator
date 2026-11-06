#!/usr/bin/env python3
"""Measure one Qwen2.5-0.5B decoder layer in RTL simulation and extrapolate to a token.

Runs tb_qwen_layer (build/ql must be built, see run_all.sh) for both schedules, two
memory speeds and two context lengths. Layer cycles are measured. The per-token
figure is modelled: 24 x the measured layer plus the LM head, which is not simulated
and is counted as its weight bytes at the same bus rate (pure streaming, no overhead).

Usage: python3 model/layer_measure.py [--md model/layer_results.md]
"""
import argparse
import json
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
LAYERS, HIDDEN, VOCAB = 24, 896, 151936
BUS_BYTES = 64                     # one 512-bit AXI beat per cycle at full rate
MEMS = [("64 B/cycle (on-chip or HBM class)", 0, 1.0),
        ("about 17 GB/s at 1 GHz (LPDDR4x)", 73, 0.27)]


def run(schedule, wbits, pos, gap):
    out = os.path.join(ROOT, "build", f"ql_{schedule}_w{wbits}_p{pos}")
    gen = subprocess.run(["python3", os.path.join(HERE, "qwen_layer_prog.py"), "--schedule", schedule,
                          "--wbits", str(wbits), "--pos", str(pos), "--out", out],
                         capture_output=True, text=True, check=True)
    sim = subprocess.run([os.path.join(ROOT, "build", "ql", "Vtb_qwen_layer"), f"+PROG={out}", f"+GAP={gap}"],
                         capture_output=True, text=True, cwd=ROOT, check=True).stdout
    m = re.search(r"layer: (\d+) cycles, (\d+) instructions, (\d+) weight beats", sim)
    phases = dict((name.strip(), int(c)) for name, c in re.findall(r"^  (.+?)\s{2,}(\d+)\s+cycles", sim, re.M))
    return dict(schedule=schedule, wbits=wbits, pos=pos, gap=gap, ok="PASS qwen_layer" in sim,
                cycles=int(m.group(1)), instr=int(m.group(2)), beats=int(m.group(3)), phases=phases,
                gen=gen.stdout.strip().splitlines()[-1])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--md", default=os.path.join(HERE, "layer_results.md"))
    ap.add_argument("--json", default=os.path.join(HERE, "layer_results.json"))
    args = ap.parse_args()
    rows = []
    for pos in (100, 500):
        for sch, wb in (("v1", 8), ("v2", 8), ("v2", 4)):
            for name, gap, rate in MEMS:
                r = run(sch, wb, pos, gap)
                r["mem"], r["rate"] = name, rate
                rows.append(r)
                print(f"{sch} INT{wb} pos={pos} gap={gap}: {r['cycles']} cycles, ok={r['ok']}")
    # LM head streamed at the projections' precision (INT4 halves its bytes)
    lm_cycles = {(rate, wb): HIDDEN * VOCAB * wb / 8 / BUS_BYTES / rate for _, _, rate in MEMS for wb in (8, 4)}
    md = ["# One Qwen2.5-0.5B decoder layer in RTL simulation", "",
          "Measured with `tb_qwen_layer` (CVXIF + AXI memory model, 100-cycle read latency) on the",
          "program from `model/qwen_layer_prog.py`. Every run is checked bit-exact against the golden",
          "model. INT8 weights and KV cache. Instruction issue is back to back: the testbench is the",
          "CPU, so real CVA6 issue overhead is not included.", "",
          "v1: each GEMV chunk blocks, scales and biases written with V_WR.  ",
          "v2: GEMV jobs queued two deep, scales and biases streamed as epilogue rows, fused `deq`.  ",
          "INT4: projection weights INT4 (128-lane jobs on the precision-scalable engine), KV cache INT8.",
          "Per-channel INT4 scales only; group-wise INT4 is not implemented, and per-channel INT4 is",
          "known to cost accuracy on real LLMs. Not measured here: the weights are random.", "",
          "| Context | Schedule | Weights | Memory | Layer cycles (measured) | Instructions | Weight+KV beats | Bus busy | Bit-exact |",
          "|---|---|---|---|---|---|---|---|---|"]
    for r in rows:
        busy = r["beats"] / (r["cycles"] * r["rate"])
        md.append(f"| {r['pos'] + 1} | {r['schedule']} | INT{r['wbits']} | {r['mem']} | {r['cycles']:,} | {r['instr']:,} | "
                  f"{r['beats']:,} | {100 * busy:.0f}% | {'yes' if r['ok'] else 'NO'} |")
    md += ["", "Bus busy = beats / (cycles x beat rate), so 100% means the layer ran at the memory bound.", "",
           "## Per token at 1 GHz (modelled from the measured layer)", "",
           "24 x measured layer + LM head (896 x 151936 weights at the same precision, streamed at the bus rate, not",
           "simulated). Context as in the run. 1 GHz is a reference clock, not a reached one: the",
           "sky130 block estimates (synth/timing_sky130.sh) are about 3 to 4 ns. The layer cycles also",
           "include the test's own input load and read back (about 3,600 cycles).", "",
           "| Context | Schedule | Weights | Memory | ms/token | tok/s |", "|---|---|---|---|---|---|"]
    for r in rows:
        cyc = LAYERS * r["cycles"] + lm_cycles[(r["rate"], r["wbits"])]
        r["token_ms"] = cyc / 1e6
        md.append(f"| {r['pos'] + 1} | {r['schedule']} | INT{r['wbits']} | {r['mem']} | {cyc / 1e6:.1f} | {1e3 / (cyc / 1e6):.1f} |")
    md += ["", "## Phase breakdown, context 101, v2, 64 B/cycle", "", "| Phase | INT8 cycles | INT4 cycles |",
           "|---|---|---|"]
    r8, r4 = (next(r for r in rows if r["pos"] == 100 and r["schedule"] == "v2" and r["wbits"] == wb and r["gap"] == 0)
              for wb in (8, 4))
    for k, v in r8["phases"].items():
        md.append(f"| {k} | {v:,} | {r4['phases'].get(k, 0):,} |")
    md += ["", "Fixed point vs float with the same quantised weights (generator, seed 3). The weights",
           "are hash bytes, which differ between v1 and v2 because the chunk stride differs. Across",
           "seeds 1 to 5 the relative error ranges from about 3% to 18% for both schedules, so these",
           "numbers say the datapath is sane, not how accurate a real model would be:", ""]
    md += [f"- {r['schedule']} INT{r['wbits']}, context {r['pos'] + 1}: {r['gen'].split(': ', 1)[1]}" for r in rows if r["gap"] == 0]
    with open(args.md, "w") as f:
        f.write("\n".join(md) + "\n")
    with open(args.json, "w") as f:
        json.dump(rows, f, indent=1)
    print("wrote", args.md)


if __name__ == "__main__":
    main()
