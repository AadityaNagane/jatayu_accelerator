#!/usr/bin/env python3
"""Generates the JATAYU next-level diagrams as draw.io (.drawio) files plus SVG copies.

Open the .drawio files in diagrams.net / draw.io desktop to edit. The SVGs are the same
drawings for embedding in the report. Re-run after editing this script.
"""
from xml.sax.saxutils import escape

C = dict(  # fill, stroke
    ctrl=("#fff2cc", "#d6b656"), comp=("#ffe6cc", "#d79b00"), mem=("#dae8fc", "#6c8ebf"),
    move=("#d5e8d4", "#82b366"), ext=("#f5f5f5", "#666666"), bad=("#f8cecc", "#b85450"),
    host=("#e1d5e7", "#9673a6"), new=("#d5e8d4", "#82b366"), note=("#ffffff", "#999999"),
)


class D:
    def __init__(self, name, w, h, title):
        self.name, self.w, self.h = name, w, h
        self.boxes, self.edges, self.texts = {}, [], []
        self.text(w / 2, 22, title, 18, bold=True)

    def box(self, id, x, y, w, h, label, kind="comp", fs=12, bold=False, dashed=False):
        self.boxes[id] = (x, y, w, h, label, kind, fs, bold, dashed)

    def edge(self, a, b, label="", dashed=False, color="#333333"):
        self.edges.append((a, b, label, dashed, color))

    def text(self, x, y, s, fs=12, bold=False, anchor="middle", color="#222222"):
        self.texts.append((x, y, s, fs, bold, anchor, color))

    # ---- geometry: connect nearest sides
    def _ports(self, a, b):
        ax, ay, aw, ah = self.boxes[a][:4]
        bx, by, bw, bh = self.boxes[b][:4]
        acx, acy, bcx, bcy = ax + aw / 2, ay + ah / 2, bx + bw / 2, by + bh / 2
        if bx >= ax + aw:   return (ax + aw, acy), (bx, bcy) if abs(acy - bcy) > ah else (bx, acy if by <= acy <= by + bh else bcy)
        if bx + bw <= ax:   return (ax, acy), (bx + bw, bcy if abs(acy - bcy) > ah else (acy if by <= acy <= by + bh else bcy))
        if by >= ay + ah:   return (acx if bx <= acx <= bx + bw else acx, ay + ah), (acx if bx <= acx <= bx + bw else bcx, by)
        return (acx if bx <= acx <= bx + bw else acx, ay), (acx if bx <= acx <= bx + bw else bcx, by + bh)

    def svg(self):
        o = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" height="{self.h}" '
             f'viewBox="0 0 {self.w} {self.h}" font-family="Helvetica, Arial, sans-serif">',
             '<defs><marker id="ar" markerWidth="10" markerHeight="8" refX="9" refY="4" orient="auto">'
             '<path d="M0,0 L10,4 L0,8 z" fill="#333"/></marker></defs>',
             f'<rect width="{self.w}" height="{self.h}" fill="#ffffff"/>']
        for id, (x, y, w, h, label, kind, fs, bold, dashed) in self.boxes.items():
            f, s = C[kind]
            da = ' stroke-dasharray="6,4"' if dashed else ""
            o.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="6" fill="{f}" stroke="{s}" stroke-width="1.5"{da}/>')
            lines = label.split("\n")
            y0 = y + h / 2 - (len(lines) - 1) * fs * 0.6
            for i, ln in enumerate(lines):
                fw = "bold" if (bold and i == 0) else "normal"
                o.append(f'<text x="{x + w / 2}" y="{y0 + i * fs * 1.2 + fs * 0.35}" font-size="{fs}" '
                         f'font-weight="{fw}" text-anchor="middle" fill="#222">{escape(ln)}</text>')
        for a, b, label, dashed, color in self.edges:
            (x1, y1), (x2, y2) = self._ports(a, b)
            da = ' stroke-dasharray="5,4"' if dashed else ""
            o.append(f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{color}" stroke-width="1.5" marker-end="url(#ar)"{da}/>')
            if label:
                o.append(f'<text x="{(x1 + x2) / 2 + 4}" y="{(y1 + y2) / 2 - 4}" font-size="10" fill="#444">{escape(label)}</text>')
        for x, y, s, fs, bold, anchor, color in self.texts:
            for i, ln in enumerate(s.split("\n")):
                o.append(f'<text x="{x}" y="{y + i * fs * 1.25}" font-size="{fs}" font-weight="{"bold" if bold else "normal"}" '
                         f'text-anchor="{anchor}" fill="{color}">{escape(ln)}</text>')
        o.append("</svg>")
        return "\n".join(o)

    def drawio(self):
        cells = ['<mxCell id="0"/>', '<mxCell id="1" parent="0"/>']
        for id, (x, y, w, h, label, kind, fs, bold, dashed) in self.boxes.items():
            f, s = C[kind]
            st = (f"rounded=1;whiteSpace=wrap;html=1;fillColor={f};strokeColor={s};fontSize={fs};"
                  f"{'fontStyle=1;' if bold else ''}{'dashed=1;' if dashed else ''}")
            v = escape(label).replace("\n", "&lt;br&gt;")
            cells.append(f'<mxCell id="{id}" value="{v}" style="{st}" vertex="1" parent="1">'
                         f'<mxGeometry x="{x}" y="{y}" width="{w}" height="{h}" as="geometry"/></mxCell>')
        for i, (a, b, label, dashed, color) in enumerate(self.edges):
            st = (f"edgeStyle=orthogonalEdgeStyle;rounded=0;html=1;endArrow=block;strokeColor={color};fontSize=10;"
                  f"{'dashed=1;' if dashed else ''}")
            cells.append(f'<mxCell id="e{i}" value="{escape(label)}" style="{st}" edge="1" parent="1" source="{a}" target="{b}">'
                         f'<mxGeometry relative="1" as="geometry"/></mxCell>')
        for i, (x, y, s, fs, bold, anchor, color) in enumerate(self.texts):
            w = max(len(l) for l in s.split("\n")) * fs * 0.6 + 10
            h = len(s.split("\n")) * fs * 1.3 + 6
            x0 = x - w / 2 if anchor == "middle" else x
            st = f"text;html=1;align={'center' if anchor == 'middle' else 'left'};verticalAlign=top;fontSize={fs};{'fontStyle=1;' if bold else ''}fontColor={color};"
            v = escape(s).replace("\n", "&lt;br&gt;")
            cells.append(f'<mxCell id="t{i}" value="{v}" style="{st}" vertex="1" parent="1">'
                         f'<mxGeometry x="{x0}" y="{y - fs}" width="{w}" height="{h}" as="geometry"/></mxCell>')
        return (f'<mxfile host="jatayu-make_diagrams"><diagram name="{escape(self.name)}" id="{self.name}">'
                f'<mxGraphModel dx="1200" dy="800" grid="1" gridSize="10" page="1" pageWidth="{self.w}" pageHeight="{self.h}">'
                f'<root>{"".join(cells)}</root></mxGraphModel></diagram></mxfile>')

    def save(self):
        open(f"{self.name}.drawio", "w").write(self.drawio())
        open(f"{self.name}.svg", "w").write(self.svg())


# ---------------------------------------------------------------- 1. old vs new array
d = D("01_old_vs_new_array", 1240, 640, "Systolic array: what the RTL did vs what it does now (8x8, INT8)")
d.text(300, 60, "BEFORE: garuda/rtl/systolic_array.sv", 14, True)
d.box("ow", 40, 90, 200, 70, "weights_a[8][8]\nloaded 1 row/cycle (8 cyc)", "mem")
d.box("oa", 360, 90, 200, 70, "acts_b[8][8]\nloaded 1 col/cycle (8 cyc)", "mem")
d.box("om", 140, 220, 320, 90, "64 multipliers + adder tree\n(combinational, one shot)\nuses acts_b[k][0] ONLY", "bad", 13, True)
d.box("ow2", 360, 175, 200, 32, "columns 1..7: loaded, never used", "bad", 11)
d.box("oc", 140, 360, 320, 60, "16-cycle COMPUTE wait\nthen 8 results: C[*][0]", "ctrl")
d.box("ope", 40, 460, 240, 46, "systolic_pe.sv: never instantiated", "bad", 11)
d.edge("ow", "om"); d.edge("oa", "om"); d.edge("om", "oc")
d.text(300, 548, "Measured: 34 cycles per tile, 64 MACs -> 1.88 MAC/cycle\nClaimed:  64 MAC/cycle", 13, color="#b85450")

d.text(930, 60, "AFTER: next_level/rtl/systolic_array_os.sv", 14, True)
x0, y0, s = 760, 150, 46
for j in range(8):
    d.box(f"bs{j}", x0 + 40 + j * s, 92, 38, 30, f"z^{j}" if j else "B", "move", 10)
for i in range(8):
    d.box(f"as{i}", 680, y0 + 30 + i * s, 70, 34, f"A row {i}\nz^{i}" if i else "A row 0", "move", 9)
    for j in range(8):
        d.box(f"pe{i}{j}", x0 + 40 + j * s, y0 + 30 + i * s, 38, 34, "PE", "new", 10)
for i in range(8):
    d.edge(f"as{i}", f"pe{i}0")
    for j in range(7):
        d.edge(f"pe{i}{j}", f"pe{i}{j+1}")
for j in range(8):
    d.edge(f"bs{j}", f"pe0{j}")
    for i in range(7):
        d.edge(f"pe{i}{j}", f"pe{i+1}{j}")
d.text(1170, 150, "acc stays\nin each PE\n(output-\nstationary)", 11, anchor="start")
d.text(930, 580, "Skew lines (z^n = n-cycle delay) align A[i][k] and B[k][j] in PE(i,j) at step k+i+j.\n"
       "Measured: K + 16 cycles per tile; K=896 -> 912 cycles -> 62.9 MAC/cycle, all 64 outputs", 12, color="#2d6a2d")
d.save()

# ---------------------------------------------------------------- 2. PE + timing
d = D("02_pe_and_dataflow", 1100, 520, "Output-stationary PE and the per-tile timeline")
d.box("ain", 40, 140, 120, 44, "a from west", "move")
d.box("bin", 260, 60, 120, 44, "b from north", "move")
d.box("mul", 240, 140, 160, 44, "16-bit signed multiply", "comp")
d.box("acc", 240, 230, 160, 50, "32-bit accumulator\n(clr on start, hold on stall)", "mem")
d.box("aout", 480, 140, 120, 44, "a to east (reg)", "move")
d.box("bout", 260, 330, 120, 44, "b to south (reg)", "move")
d.edge("ain", "mul"); d.edge("bin", "mul"); d.edge("mul", "acc"); d.edge("mul", "aout"); d.edge("acc", "bout", "b passes down", True)
d.text(320, 430, "Bug found while bringing this up: AW'(a_i * b_i) sizes the multiply at 8 bits\n"
       "before the cast. Fixed with an explicit 16-bit product.", 11, color="#b85450")
d.box("t0", 680, 90, 360, 44, "start: clear accumulators, latch K", "ctrl")
d.box("t1", 680, 160, 360, 54, "FEED: K beats, one A column + one B row each\n(in_valid low = whole array freezes)", "move")
d.box("t2", 680, 240, 360, 44, "FLUSH: ROWS+COLS-2 beats of zeros", "ctrl")
d.box("t3", 680, 310, 360, 44, "done pulse, 64 results on c_o", "new")
d.edge("t0", "t1"); d.edge("t1", "t2"); d.edge("t2", "t3")
d.text(860, 400, "cycles/tile = K + 16  ->  utilisation = K / (K + 16)\nK=128: 88.9%   K=896: 98.2%   K=4864: 99.7%", 12)
d.save()

# ---------------------------------------------------------------- 3. architecture next level
d = D("03_jatayu_next_level_architecture", 1300, 760, "JATAYU next level: decode path vs prefill path")
d.box("cpu", 40, 80, 200, 70, "CVA6 RISC-V core\n(runtime, tokenizer)", "host", 12, True)
d.box("cvx", 40, 200, 200, 60, "CVXIF custom instr.\n(existing decoder)", "host")
d.box("ddr", 40, 560, 200, 110, "DRAM\nINT4/INT8 weights\nINT8 KV cache", "ext", 13, True)
d.box("dma", 330, 560, 230, 70, "Weight-stream DMA (PLANNED)\nAXI bursts, double buffer\nbase: existing dma_engine", "ctrl", 12, True, dashed=True)
d.box("ctl", 330, 200, 230, 60, "Layer sequencer (PLANNED)\n(per-GEMM K, N, tile loop)", "ctrl", 12, True, dashed=True)
d.box("gemv", 660, 110, 270, 90, "GEMV engine (NEW, verified)\n64 lanes x INT8/INT4\n64 MAC/cycle at batch 1", "new", 12, True)
d.box("sa", 660, 250, 270, 90, "Systolic array OS 8x8 (NEW, verified)\nprefill / batched decode\n62.9 MAC/cycle at K=896", "new", 12, True)
d.box("att", 660, 390, 270, 80, "Attention engine (PLANNED)\nQK^T -> online softmax -> PV\nGQA: 2 KV heads shared by 14 Q", "comp", 12, True, dashed=True)
d.box("nl", 660, 510, 270, 70, "Qwen ops (PLANNED)\nRMSNorm, RoPE, SiLU-gate", "comp", 12, True, dashed=True)
d.box("kv", 1020, 390, 230, 80, "KV cache SRAM\n(existing kv_cache_buffer)", "mem")
d.box("act", 1020, 180, 230, 80, "Activation / output\nbuffers (existing)", "mem")
d.box("rq", 1020, 530, 230, 60, "Requantise\nscale, shift, clip", "comp", dashed=True)
d.edge("cpu", "cvx"); d.edge("cvx", "ctl"); d.edge("ctl", "gemv"); d.edge("ctl", "sa")
d.edge("ddr", "dma", "weights"); d.edge("dma", "gemv", "64 B/cycle"); d.edge("dma", "sa")
d.edge("gemv", "act"); d.edge("sa", "act"); d.edge("att", "kv"); d.edge("act", "att", "", True)
d.edge("nl", "rq", "", True)
d.text(650, 700, "Green = built and verified in this session.  Dashed = planned next.  Grey/blue/purple = existing JATAYU blocks.", 12)
d.save()

# ---------------------------------------------------------------- 4. per-token picture
d = D("04_tokens_per_second", 1100, 560, "Qwen2.5-0.5B decode, tokens/s from the model (ASIC 1 GHz, LPDDR4x 17 GB/s)")
bars = [("Current RTL", 3.8, "bad"), ("New OS 8x8", 16.0, "new"), ("OS 16x16", 31.5, "new"),
        ("GEMV 64, INT8", 34.2, "new"), ("GEMV 64, INT4", 68.0, "new")]
base, scale = 470, 5.2
for i, (name, v, kind) in enumerate(bars):
    x = 120 + i * 190
    h = v * scale
    d.box(f"b{i}", x, base - h, 120, h, "", kind)
    d.text(x + 60, base - h - 10, f"{v:g} tok/s", 13, True)
    d.text(x + 60, base + 24, name, 12)
d.text(550, 528, "Compute-bound until GEMV mode; after that DRAM sets the speed, so INT4 weights double it.\n"
       "README claim of 4.76 us/token = 210,000 tok/s is not reachable: weights alone are 494 MB/token at INT8.", 11)
d.save()

# ---------------------------------------------------------------- 5. roadmap
d = D("05_roadmap", 1300, 420, "Roadmap")
ph = [("P0 Measure", "perf counters, golden\nmodel, real synth\n[partly done]", "new"),
      ("P1 Compute", "OS array + GEMV\nINT4 weights\n[RTL done, verified]", "new"),
      ("P2 Attention", "QK^T, online softmax,\nPV, GQA, RoPE,\nRMSNorm, SiLU", "comp"),
      ("P3 Memory", "AXI burst DMA,\ndouble buffering,\nINT8 KV cache", "move"),
      ("P4 System", "CVA6 + JATAYU layer\nbit-exact in Verilator;\nFPGA tok/s", "ctrl"),
      ("P5 Silicon", "LibreLane sky130,\nreduced config,\nshuttle", "host")]
for i, (t, b, k) in enumerate(ph):
    d.box(f"p{i}", 30 + i * 212, 110, 190, 150, f"{t}\n\n{b}", k, 12, True)
    if i: d.edge(f"p{i-1}", f"p{i}")
d.save()
print("ok")
