# JATAYU

[![ci-next-level](https://github.com/AadityaNagane/jatayu_accelerator/actions/workflows/ci-next-level.yml/badge.svg)](https://github.com/AadityaNagane/jatayu_accelerator/actions/workflows/ci-next-level.yml)

JATAYU is a research prototype of an INT8 and INT4 accelerator for LLM inference, attached to a RISC-V CVA6 core through the CVXIF coprocessor interface. It extends [Garuda](https://github.com/certainly-param/garuda-accelerator). The target model is Qwen2.5-0.5B.

It has only been run in simulation. It has not run on an FPGA or in silicon, and it has not run a real model. One full Qwen2.5-0.5B decoder layer, at the real dimensions but with random weights, runs through CVXIF in simulation and matches a bit-exact golden model.

## Status

Working and tested in simulation:

- A real 8x8 output-stationary systolic array, reachable through `MATMUL_CTRL`. All 64 results can be read back.
- A GEMV engine with 128 accumulators: each job runs as 128 INT4 lanes or 64 INT8 lanes on the same 512-bit weight rows. An AXI4 weight-stream DMA queues two jobs, so the next chunk is fetched while the current one finishes. Per-channel scales and biases ride in the weight stream.
- A vector unit (`VEC` instructions) with RMSNorm, SiLU, softmax, RoPE, add, multiply, INT8 quantise and fused dequantise. It reads GEMV results and writes the GEMV input buffer directly.
- One Qwen2.5-0.5B decoder layer (GQA attention with a KV cache in memory, SwiGLU FFN) run as a CVXIF program, checked bit-exact against `next_level/model`. See `next_level/model/layer_results.md`.
- An INT8 dot-product attention microkernel, reachable through CVXIF.
- GELU ROM, layer norm operations, KV cache buffers and DMA engines, tested at block level.

Not done:

- CVA6 is not connected. `cva6/` is an unfetched submodule, and every test drives CVXIF from a testbench.
- No real weights. The layer test uses hash-generated weights, so accuracy on Qwen is unmeasured. INT4 has per-channel scales only, no group-wise scales.
- Grouped-query attention streams each KV head once per query head (7 times), not once.
- Timing is a per-block sky130 estimate with no wires. The scratchpad and FIFOs are flip-flops, not SRAM macros. The full coprocessor has not been timed.
- The UVM suites have not been rerun since the array was replaced.

## Measured performance

All numbers are cycles in simulation. None come from hardware.

| Block | Condition | Result |
|---|---:|---:|
| Original `systolic_array`, kept in `next_level/legacy` | 8x8 tile, column 0 only | 1.88 MAC/cycle |
| New `systolic_array`, 8x8 | K=896 | 62.8 MAC/cycle |
| New `systolic_array_os`, 16x16 | K=896 | 246.9 MAC/cycle |
| GEMV with ideal input | K=4864 | 63.97 MAC/cycle |
| GEMV through CVXIF and AXI | K=8192, 30 cycles latency, 20% read gaps | 51.4 MAC/cycle |
| GEMV and DMA | 100 cycles latency, 8 bursts in flight | 62.4 MAC/cycle |
| GEMV and DMA | limited to the equivalent of 17 GB/s | 17.25 MAC/cycle |
| Attention dot product, engine alone | K=128, no scale | 38 cycles |
| Attention dot product, engine alone | K=128, with scale | 54 cycles |
| Attention dot product, through CVXIF | K=128, including operand staging | 101 cycles, 118 with scale |
| Vector unit, single-pass ops | per element | about 1.05 cycles |
| Vector unit, RMSNorm / softmax | per element | 2.24 / 3.48 cycles |
| Qwen2.5-0.5B layer, INT8 weights, context 101 | 64 B/cycle memory | 276,558 cycles |
| same | about 17 GB/s at 1 GHz | 924,054 cycles (bus busy 96%) |
| Qwen2.5-0.5B layer, INT4 weights, context 101 | 64 B/cycle memory | 158,616 cycles |
| same | about 17 GB/s at 1 GHz | 484,770 cycles |

The memory in these tests is a timing model of an AXI slave, not a DRAM controller.

## Timing estimate

Worst logic delay per block in sky130 hd at the typical corner, from Yosys and ABC with no wire load (`next_level/synth/timing_sky130.sh`). Add about 0.5 ns for flip-flop overhead. Routing will cost more, so these rank paths and are not a clock frequency.

Yosys maps adders as ripple carry by default, which a production flow would not do: a registered 64-bit add estimates 5.7 ns that way and 2.5 ns with Kogge-Stone adders (`ADDER=ks`). Both columns are shown.

| Block | Default Yosys adders | Kogge-Stone adders |
|---|---:|---:|
| Systolic PE | 2.8 ns (4.4 before pipelining) | 2.1 ns |
| GEMV lane, INT8 | 2.9 ns (4.5 before) | 2.3 ns |
| GEMV lane pair, INT4/INT8 | 2.8 ns (3.1 before) | 2.3 ns |
| Weight-stream DMA | 3.0 ns | 2.6 ns |
| Attention | 3.9 ns (7.7 before) | 2.6 ns |
| Vector unit | 7.2 ns (8.6 before) | 4.2 ns |

The vector unit is the slowest block. Its remaining paths are a 49-bit rounding increment and a 32x17 multiply in one stage each. Booth multipliers (`MULT=booth`) did not help. The full coprocessor has not been timed. The scratchpad, attention operands and DMA FIFO are flip-flops in these runs and need SRAM macros, so the areas are not meaningful yet.

## Estimated tokens per second

These figures are modelled, not measured. `next_level/model/perf_model.py` applies the measured cycle counts to Qwen2.5-0.5B shapes at context 512: about 494 M MACs and 494 MB of INT8 weights per decode token. Attention, RoPE and normalization costs are not fully covered, because that hardware does not exist yet.

| Design | Zynq-7020, 150 MHz, 4.2 GB/s | ASIC 1 GHz, 17 GB/s | ASIC 1 GHz, 51 GB/s |
|---|---:|---:|---:|
| Original array | 0.6 tok/s | 3.8 | 3.8 |
| New 8x8 array | 2.4 | 16.0 | 16.0 |
| GEMV, INT8 | 8.4 | 34.2 | 103.0 |
| GEMV, INT4 | 16.8 | 68.0 | 129.6 |

The 17 GB/s GEMV INT8 estimate agrees with the 17.25 MAC/cycle measurement, which works out to about 35 tok/s for weights alone. A perfect 64 MAC/cycle at 1 GHz would still take 7.72 ms per token, so earlier claims of 4.76 µs per token were wrong by more than three orders of magnitude.

Modelled from the measured layer instead (24 layers plus an LM head streamed at the bus rate, context 101, 17 GB/s at 1 GHz): about 33 tok/s with INT8 weights and 64 tok/s with INT4. The layer cycles include attention, normalisation and all control instructions, issued back to back by the testbench. Real CVA6 issue overhead is not included, and 1 GHz has not been reached.

## Software model

`garuda/examples/garuda_qwen_inference.c` is a demonstration of the runtime API, not inference. It uses a mock 8-layer model, and its next-token output comes from a hash of the prompt and earlier tokens. The text it prints is not generated by a neural network.

`scripts/quantize_qwen_weights.py` only generates mock weights. `data/qwen_weights_int8.bin` should be treated as synthetic until real weights are quantized. Accuracy has not been measured, for INT8 or INT4.

## Running the tests

You need Verilator 5, Icarus Verilog 12 or newer, and Python 3. Yosys is optional.

```bash
cd next_level && ./run_all.sh          # 22 suites, expected: 22 passed, 0 failed (also run in CI)
cd ..
bash ci/run_verilator_sims.sh          # 8 testbenches
bash ci/run_iverilog_sims.sh           # 4 testbenches
bash ci/run_systolic_cosim.sh          # C++ co-simulation
```

The UVM suites under `garuda/dv/` need a UVM-capable simulator and `UVM_HOME`. See `garuda/dv/UVM_REGRESSION.md`.

## GEMV instructions

These use the `MATMUL_CTRL` opcode group. C encoders are in `garuda/include/garuda_api.h`.

| Instruction | funct3 | rs1 | rs2 | rd |
|---|---|---|---|---|
| `MM_DRAIN` | 100 | result index, r*8 + c | | result |
| `MM_GV_X` | 101 | 4 activation bytes | word index | |
| `MM_GV_RUN` | 110 | weight base address, 64-byte aligned | [15:0] K, [20:16] epilogue rows, [21] INT4, [30] wait only, [31] async | 0 ok, 1 DMA error, 2 K too large |
| `MM_GV_READ` | 111 | lane | | y[lane] from the hold register |

A synchronous `MM_GV_RUN` responds when the run finishes. With rs2[31] set it queues the job and responds once the previous job's result is in the hold register, so the next chunk streams while the vector unit works. Weights are read over the `gv_axi_*` port.

The `VEC` group (funct7 `0001101`) drives the vector unit: `V_CFG0` to `V_CFG2` set lengths, addresses, shift, scalars and flags, `V_WR` and `V_RD` access the scratchpad, `V_TAB` loads the RoPE table, `V_RUN` starts an op and `V_PERF` returns its cycle count. The field layout is in the header of `garuda/rtl/vpu.sv`.

## Layout

```
garuda/rtl/       coprocessor, arrays, GEMV, DMA, attention, buffers
garuda/tb/        directed testbenches
garuda/dv/        UVM suites
garuda/include/   C API and mock runtime
ci/               regression scripts
next_level/       report, performance model, new testbenches
scripts/          quantization and LUT generation
```

`next_level/REPORT.md` has the full audit and measurements. Files in `docs/` and the older reports at the repo root are historical, and many of their figures are wrong.

## Citation

```bibtex
@misc{jatayu2026,
  title  = {JATAYU: a RISC-V coprocessor prototype for LLM inference},
  author = {Aditya Nagane and Ameya Joshi},
  year   = {2026},
  url    = {https://github.com/AadityaNagane/jatayu_accelerator}
}
```

## License

Apache 2.0. See [LICENSE](LICENSE). JATAYU builds on Garuda, and [GARUDA_vs_JATAYU_COMPARISON.md](GARUDA_vs_JATAYU_COMPARISON.md) records how the two relate, although its performance figures are out of date.
