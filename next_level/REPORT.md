# JATAYU next level: session report (2026-10-24)

The 8x8 array in `garuda/rtl/systolic_array.sv` does 1.88 MACs per cycle, not 64. This branch replaces it with a real output-stationary systolic array that sustains 62.9 MAC/cycle, and adds a weight-streaming GEMV engine that runs at 63.99 MAC/cycle in INT8 or INT4. Both are verified bit-exact against a reference on two simulators, and the array is also verified as 16x16 (247.2 MAC/cycle). A per-token model for Qwen2.5-0.5B, built from the measured cycle counts, puts the current RTL at 3.8 tok/s and the new GEMV path at 34 to 205 tok/s depending on DRAM. All of the new work is in `next_level/` on branch `next-level`; nothing under `garuda/` was modified.

Run everything with:

```
cd next_level && ./run_all.sh
```

Expected: `16 passed, 0 failed`, plus the old-array measurement and the model tables.

![Old vs new array](docs/diagrams/01_old_vs_new_array.svg)

## 1. What the audit found

These come from reading the RTL and then measuring it in simulation.

| Claim (README / SemiconTantra deck) | What the RTL does | Evidence |
|---|---|---|
| 8x8 systolic array, 64 MACs per cycle | One combinational 8x8 matrix-vector product using only activation column 0. `systolic_pe.sv` is never instantiated. Columns 1 to 7 are loaded and discarded. | `systolic_array.sv:96`, `tb/tb_old_array_cycles.sv`: 34 cycles per tile, 1.88 MAC/cycle |
| 34-cycle attention at K=128 | One Q.K dot product at 4 MACs per cycle (32 run cycles + 2). No softmax, no multiply by V. | `attention_microkernel_engine.sv` |
| 4.76 us per token | A hand-written sum in the README table. Qwen2.5-0.5B needs 494 M MACs per token, so even a perfect 64 MAC/cycle at 1 GHz takes 7.72 ms. | `model/perf_model.py` |
| Qwen2.5 inference | Qwen2.5 uses SwiGLU/SiLU, RMSNorm, RoPE and grouped-query attention (14 Q heads, 2 KV heads). The RTL has a GELU LUT and LayerNorm. | Qwen2.5-0.5B config |
| Synthesised design | Only `int8_mac_unit` is in the Vivado script. | `garuda/synth/run_vivado.tcl` |

The DMA engines, KV cache buffer, CVXIF decode path and UVM environment are real and reusable. The plan below builds on them.

## 2. New output-stationary systolic array

Files: `rtl/systolic_pe_os.sv`, `rtl/systolic_array_os.sv`, `tb/tb_systolic_array_os.sv`.

Each PE holds its own 32-bit accumulator. Activations move east and weights move south through one register per PE. The caller gives the array one aligned column of A and one aligned row of B per beat. Triangular delay lines inside the array add the diagonal skew, so element k of row i and column j meet in PE(i,j) at step k+i+j. After K beats the array flushes itself with zeros for ROWS+COLS-2 beats and pulses `done_o`. Dropping `in_valid_i` freezes the whole array, so a slow DMA can't corrupt a tile. Busy and stall cycles are counted in hardware (`perf_busy_cycles_o`, `perf_stall_cycles_o`).

![PE and timeline](docs/diagrams/02_pe_and_dataflow.svg)

Measured cycles per tile are K + 16 (the start beat plus 15 flush/drain beats):

| K | Cycles | MAC/cycle | Utilisation |
|---|---|---|---|
| 1 | 17 | 3.76 | 5.9% |
| 128 | 144 | 56.89 | 88.9% |
| 896 (Qwen hidden) | 912 | 62.88 | 98.2% |
| 128, 30% input stalls | 199 | 41.17 | stalls counted by perf counter |

The testbench runs 29 tiles: fixed K of 1, 8, 37, 64, 128, 896 and 1000, plus 20 random K up to 300 with random input stalls up to 50%. Two tiles use only -128 and 127 to stress sign extension. Every one of the 1856 outputs matches the reference on both Icarus Verilog 13 and Verilator 5.052.

The same RTL built as 16x16 (`-DSA_N=16`) passes the same 29 tiles, 7424 outputs bit-exact, at K + 32 cycles per tile: 928 cycles at K=896, which is 247.2 MAC/cycle (96.5% of 256). The 16x16 rows in the model use exactly this cycle count.

Two bugs came up during bring-up, and both are worth knowing about for the rest of the codebase:

1. `acc + AW'(a_i * b_i)` is wrong. The cast sizes the product at 8 bits before widening it, so every product over 127 wraps around. The PE now forms an explicit 16-bit product first.
2. Icarus 13 loses operand signedness in `ref += A[i][k] * B[k][j]` inside an automatic task, even with `$signed()`. Verilator was right, and so was the DUT. I confirmed this by dumping a failing case: 36 x -19 gave -684 from the hardware, while the Icarus reference used 36 x 237. The testbench now goes through `int` temporaries. Older Garuda testbenches written in this style may be checking against wrong references on Icarus.

## 3. The batch-1 problem, and the GEMV engine

Generating one token at a time is a matrix-vector product: one activation row against every weight matrix. An output-stationary array at batch 1 has only one useful row of PEs, so an 8x8 array effectively becomes 8 MACs per cycle. A bigger systolic array doesn't fix that. The model shows a 16x16 array is still compute-bound at 31.5 tok/s.

`rtl/gemv_engine.sv` handles decode differently. Every beat broadcasts one activation x[k] to all lanes, and each lane gets its own weight W[k][n] straight from the stream. All 64 lanes do useful work every cycle. `WBITS=4` takes signed INT4 weights, which halves DRAM traffic. On batch-1 decode that's the bottleneck once compute is fixed.

| Build | K | Cycles | MAC/cycle |
|---|---|---|---|
| INT8, 64 lanes | 896 | 897 | 63.93 |
| INT8, 64 lanes | 4864 (Qwen FFN) | 4865 | 63.99 |
| INT4, 64 lanes | 4864 | 4865 | 63.99 |

14 runs per build, including random K and up to 40% random stalls, all bit-exact on both simulators.

## 4. Synthesis (generic Yosys, same flow for all)

`synth/synth_compare.sh` runs `synth -flatten` in Yosys 0.66. These are generic gate counts, not sky130 area or timing.

| Design | Generic cells |
|---|---|
| Old `systolic_array` (debug code stripped) | did not finish (stopped after 18 min in ABC) |
| New `systolic_array_os` 8x8 | 63,700 |
| `gemv_engine` 64 lanes INT8 | 60,603 |
| `gemv_engine` 64 lanes INT4 | 38,122 |

The old array never finished: ABC was still mapping its single-cycle tree of 64 multipliers and adders after 18 minutes, when I stopped it. Each of the new designs finished in under a minute. That cone is one long combinational path, so timing would also have been poor. The INT4 GEMV engine is 37% smaller than the INT8 one, because a 4x8 multiplier is about half of an 8x8. A tapeout or FPGA build can afford roughly 1.6x the lanes for the same logic.

## 5. Per-token model for Qwen2.5-0.5B

`model/perf_model.py` uses the Qwen2.5-0.5B shapes (24 layers, hidden 896, FFN 4864, 14/2 heads, head_dim 64, vocab 151936, tied embeddings) and the cycle counts measured above. Token time is max(compute time, DRAM time). Full tables are in `model/perf_results.md`.

Per decode token at context 512: 357.8 M matmul MACs, 136.1 M for the LM head, 22.0 M for attention, 494 MB of weights at INT8 (247 MB at INT4) and 3.15 MB of KV cache reads.

![Tokens per second](docs/diagrams/04_tokens_per_second.svg)

| Design | Zynq-7020, 150 MHz, 4.2 GB/s | ASIC 1 GHz, 17 GB/s | ASIC 1 GHz, 51 GB/s |
|---|---|---|---|
| Current RTL | 0.6 tok/s | 3.8 | 3.8 |
| New OS array 8x8 | 2.4 | 16.0 | 16.0 |
| OS array 16x16 | 4.7 | 31.5 | 31.5 |
| GEMV 64 lanes, INT8 | 8.4 | 34.2 | 103.0 |
| GEMV 64 lanes, INT4 | 16.8 | 68.0 | 129.6 |
| GEMV 256 lanes, INT4 | 16.8 | 68.0 | 204.7 |

Once GEMV mode is in, more lanes buy nothing unless DRAM gets faster. That's why INT4 weights and the weight-stream DMA are the next most valuable pieces of work. On the Zynq-7020, a real board measurement should land around 8 to 17 tok/s.

## 5b. Integration into the coprocessor (step 1, started)

`rtl/systolic_array_compat.sv` is a drop-in `systolic_array` with the original module name, ports and handshake, built on `systolic_array_os`. `int8_mac_coprocessor.sv` and its MATMUL_CTRL FSM build against it unchanged. Where the original computed only column 0, the adapter computes the full 8x8 product W x ACT on the real array. `result_row_o` still carries C[*][0] for the existing 32-bit writeback, and all 64 results come out on a new `tile_o` port for a wider writeback later.

- `tb_systolic_array_compat`: 5 random tiles through the old handshake, 320 tile outputs + 40 result_row outputs bit-exact.
- The existing `tb_matmul_ctrl_fsm` and `tb_matmul_gelu_sandwich` (CVXIF issue/response through the full coprocessor) pass 14/14 each with the new array, the same as with the old one. Those two testbenches only check the protocol (busy, IDs, writeback strobes), not computed values, which is why the adapter has its own value test.

## 5c. Migration finished (2026-10-31)

`garuda/rtl/systolic_array.sv` is now the real array. The old one moved to `next_level/legacy/systolic_array_legacy.sv`, kept only for the cycle measurement. `MM_DRAIN` takes an index in rs1 (r*8 + c) and reads any of the 64 results. Out-of-range indices read 0.

`tb_matmul_drain64` checks 1,584 reads over 24 tiles through CVXIF against a golden model, including saturated operands. Reversing the index in the RTL makes it fail, so the test can see this class of error.

Bugs this work found:

1. `MM_RUN` declared `register_read = 3'b010` (rs2) but takes its activation from rs1, so the activation input was always 0. Now `3'b001`. No earlier test checked data values through this path.
2. The "+1 accumulation offset" recorded in `tb_systolic_array` never existed. The testbench changed inputs on the sampling clock edge, so Verilator captured the next column, and the expected values had been shifted to match. Inputs now change at negedge and the `+1` is gone. Both simulators return the correct 0 to 7.
3. `tb_multi_issue_rename_integration` had the same race and failed 3 of 11 checks on Verilator. That stopped `ci/run_verilator_sims.sh`, so `tb_attention_microkernel_cvxif`, `tb_matmul_ctrl_fsm`, `tb_norm_act_ctrl` and `tb_matmul_gelu_sandwich` were not reached in that nightly run.

`tb_attention_microkernel_cvxif` had never compiled. Fixing it took struct, syntax and timing repairs plus two protocol fixes: registers must arrive with the request, because the decoder holds `issue_ready` low until they are valid, and the SETUP instruction must not carry K in its encoding, because that overwrote `funct3`. It now passes 3 of 3 with assertions on, and dropping one byte from the dot product makes CI fail. A complete K=128 dot product over CVXIF measures 97 cycles from first issue to result in this testbench, including operand staging, against the 34-cycle engine-only figure.

The UVM suites were not rerun on the new array.

## 5d. Weight-stream DMA (measured)

`rtl/weight_stream_dma.sv` reads weight rows over AXI4 and feeds `gemv_engine` through `rtl/gemv_stream_top.sv`. It issues bursts ahead of demand, reserves FIFO space before each burst so the R channel never blocks, splits at 4 KB boundaries, and latches bad RRESP or an unaligned base in `error_o`.

`tb/tb_gemv_stream.sv` runs it against a timing AXI memory: 20 runs per build, up to K=4864, with random latency, AR stalls, R gaps and a slow consumer. All outputs are exact on Verilator and Icarus, for INT8 at 512 and 256 bits and INT4 at 256 bits. Removing the 4 KB split, the outstanding limit, the credit check or the error latch each makes the test fail.

Sustained MAC/cycle, 64 lanes, 512-bit AXI, 16-beat bursts, one R beat per cycle:

| Bursts in flight | Latency 0 | 40 cycles | 100 cycles | 200 cycles |
|---|---|---|---|---|
| 1 | 53.87 | 17.35 | 8.60 | 4.68 |
| 2 | 63.92 | 34.63 | 17.19 | 9.35 |
| 4 | 63.92 | 63.30 | 34.20 | 18.64 |
| 8 | 63.92 | 63.30 | 62.40 | 36.81 |

The rule is bursts in flight x 16 >= latency + 16. The default is 8, with a 128-word FIFO, which covers about 100 cycles of latency.

Bandwidth-limited runs at 100 cycles latency: 17.32 MAC/cycle at the 17 GB/s equivalent and 47.84 at 48 GB/s. At 494 M MAC per token and 1 GHz, 17.32 is about 35 tok/s for weights alone. The model's 34.2 tok/s also includes KV-cache traffic, so the two agree closely.

Limits: this block is not connected to the coprocessor or CVA6 yet. The memory model is a timing abstraction, not a DRAM controller. Generic Yosys gives 200,142 cells because the 65,536-bit FIFO becomes flip-flops there, so that is not an area figure; a real build needs an SRAM or BRAM macro. AXI_DW must divide the row width.

## 5e. Timing optimization (sky130 estimate)

`synth/timing_sky130.sh` reports the worst logic delay per block with Yosys and ABC, sky130 hd typical corner, no wire load. Before this work attention took 7.7 ns, a GEMV lane 4.5 ns and a PE 4.4 ns. They now take 3.9, 2.9 and 2.8 ns.

The PE and GEMV lanes register the product before the add. Attention registers operands, products and their sum in separate stages. Its 32x16 scale multiply became a serial shift-add unit with one 34-bit adder, which also cut area by about 19,000 um2. `tb_attention_scale` checks this against a 48-bit golden model over 408 runs, including the most negative scale.

The cost is latency per run, not throughput. A tile takes K + ROWS + COLS cycles, up by one. GEMV adds one cycle per run. K=128 attention goes from 34 to 38 cycles, or 54 with scale. With 0.5 ns of flip-flop overhead that is about 279 ns before and 167 ns or 238 ns now, assuming attention sets the clock.

The DMA finishes before the last GEMV add now, so `gemv_stream_top` takes done from the engine. Not measured: the full coprocessor, wire delay, and the top-level x buffer path.

## 6. Where this goes next

![Architecture](docs/diagrams/03_jatayu_next_level_architecture.svg)

![Roadmap](docs/diagrams/05_roadmap.svg)

In priority order:

1. Wire `gemv_engine` and `systolic_array_os` into `int8_mac_coprocessor.sv` behind the existing MATMUL_CTRL opcode group, then replace `garuda/rtl/systolic_array.sv`. The CVXIF UVM tests should then run against the new datapath.
2. Build a weight-stream DMA around `dma_engine_advanced.sv` that issues AXI bursts and double-buffers, so the GEMV lanes never wait.
3. Add an attention engine: QK^T over every cached position, an online (running-max) softmax with an exp LUT, then PV. Add native grouped-query attention, so each of the 2 KV heads is read once for its 7 query heads.
4. Replace GELU/LayerNorm with what Qwen actually uses: RMSNorm, RoPE and the SiLU-gated FFN.
5. Run one Qwen layer end to end on CVA6 + JATAYU in Verilator against a numpy golden model, then measure tok/s on the Zynq board.
6. Harden a reduced configuration with LibreLane on sky130 to get real area, fmax and power to replace the "7 nm example" numbers.

The README has been corrected. The SemiconTantra deck still has the old claims. The measured numbers in this report are the ones that will hold up to review.

## 7. Files added

```
next_level/
  REPORT.md                      this report
  run_all.sh                     all simulations + model, one command
  rtl/systolic_pe_os.sv          output-stationary PE
  rtl/systolic_array_os.sv       ROWSxCOLS array, skew lines, stall, perf counters
  rtl/gemv_engine.sv             LANES-wide weight-streaming GEMV, INT8/INT4
  tb/tb_systolic_array_os.sv     29 random tiles, stalls, saturated operands
  tb/tb_gemv_engine.sv           INT8 and INT4 builds (+define+INT4)
  tb/tb_old_array_cycles.sv      measures the original array
  model/perf_model.py            Qwen2.5-0.5B per-token model
  model/perf_results.{md,json}   model output
  synth/synth_compare.sh         Yosys comparison; strip_debug.py prepares the old file
  docs/diagrams/*.drawio         editable in diagrams.net / draw.io desktop
  docs/diagrams/*.svg, *.png     same drawings for embedding
  docs/diagrams/make_diagrams.py regenerates all of them
```
