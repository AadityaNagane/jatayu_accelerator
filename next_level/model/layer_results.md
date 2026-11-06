# One Qwen2.5-0.5B decoder layer in RTL simulation

Measured with `tb_qwen_layer` (CVXIF + AXI memory model, 100-cycle read latency) on the
program from `model/qwen_layer_prog.py`. Every run is checked bit-exact against the golden
model. INT8 weights and KV cache. Instruction issue is back to back: the testbench is the
CPU, so real CVA6 issue overhead is not included.

v1: each GEMV chunk blocks, scales and biases written with V_WR.  
v2: GEMV jobs queued two deep, scales and biases streamed as epilogue rows, fused `deq`.  
INT4: projection weights INT4 (128-lane jobs on the precision-scalable engine), KV cache INT8.
Per-channel INT4 scales only; group-wise INT4 is not implemented, and per-channel INT4 is
known to cost accuracy on real LLMs. Not measured here: the weights are random.

| Context | Schedule | Weights | Memory | Layer cycles (measured) | Instructions | Weight+KV beats | Bus busy | Bit-exact |
|---|---|---|---|---|---|---|---|---|
| 101 | v1 | INT8 | 64 B/cycle (on-chip or HBM class) | 352,562 | 19,158 | 236,166 | 67% | yes |
| 101 | v1 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 992,092 | 19,158 | 236,166 | 88% | yes |
| 101 | v2 | INT8 | 64 B/cycle (on-chip or HBM class) | 275,871 | 5,312 | 239,334 | 87% | yes |
| 101 | v2 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 923,437 | 5,312 | 239,334 | 96% | yes |
| 101 | v2 | INT4 | 64 B/cycle (on-chip or HBM class) | 157,929 | 4,688 | 121,270 | 77% | yes |
| 101 | v2 | INT4 | about 17 GB/s at 1 GHz (LPDDR4x) | 484,153 | 4,688 | 121,270 | 93% | yes |
| 501 | v1 | INT8 | 64 B/cycle (on-chip or HBM class) | 402,122 | 19,494 | 247,142 | 61% | yes |
| 501 | v1 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 1,071,673 | 19,494 | 247,142 | 85% | yes |
| 501 | v2 | INT8 | 64 B/cycle (on-chip or HBM class) | 314,805 | 5,648 | 250,310 | 80% | yes |
| 501 | v2 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 987,045 | 5,648 | 250,310 | 94% | yes |
| 501 | v2 | INT4 | 64 B/cycle (on-chip or HBM class) | 196,863 | 5,024 | 132,246 | 67% | yes |
| 501 | v2 | INT4 | about 17 GB/s at 1 GHz (LPDDR4x) | 547,514 | 5,024 | 132,246 | 89% | yes |

Bus busy = beats / (cycles x beat rate), so 100% means the layer ran at the memory bound.

## Per token at 1 GHz (modelled from the measured layer)

24 x measured layer + LM head (896 x 151936 weights at the same precision, streamed at the bus rate, not
simulated). Context as in the run. 1 GHz is a reference clock, not a reached one: the
sky130 block estimates (synth/timing_sky130.sh) are about 3 to 4 ns. The layer cycles also
include the test's own input load and read back (about 3,600 cycles).

| Context | Schedule | Weights | Memory | ms/token | tok/s |
|---|---|---|---|---|---|
| 101 | v1 | INT8 | 64 B/cycle (on-chip or HBM class) | 10.6 | 94.4 |
| 101 | v1 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 31.7 | 31.6 |
| 101 | v2 | INT8 | 64 B/cycle (on-chip or HBM class) | 8.7 | 114.3 |
| 101 | v2 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 30.0 | 33.3 |
| 101 | v2 | INT4 | 64 B/cycle (on-chip or HBM class) | 4.9 | 206.0 |
| 101 | v2 | INT4 | about 17 GB/s at 1 GHz (LPDDR4x) | 15.6 | 64.3 |
| 501 | v1 | INT8 | 64 B/cycle (on-chip or HBM class) | 11.8 | 84.9 |
| 501 | v1 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 33.6 | 29.8 |
| 501 | v2 | INT8 | 64 B/cycle (on-chip or HBM class) | 9.7 | 103.3 |
| 501 | v2 | INT8 | about 17 GB/s at 1 GHz (LPDDR4x) | 31.6 | 31.7 |
| 501 | v2 | INT4 | 64 B/cycle (on-chip or HBM class) | 5.8 | 172.8 |
| 501 | v2 | INT4 | about 17 GB/s at 1 GHz (LPDDR4x) | 17.1 | 58.6 |

## Phase breakdown, context 101, v2, 64 B/cycle

| Phase | INT8 cycles | INT4 cycles |
|---|---|---|
| load input and gamma | 1,792 | 1,792 |
| rmsnorm 1 | 3,652 | 3,652 |
| q, k, v projections | 17,557 | 9,395 |
| rope and kv-cache append | 1,532 | 1,532 |
| attention, 14 heads | 16,654 | 16,654 |
| o projection and residual | 14,812 | 8,478 |
| rmsnorm 2 | 3,644 | 3,644 |
| ffn gate, up, silu | 140,112 | 70,776 |
| ffn down and residual | 74,324 | 40,214 |
| read back | 1,792 | 1,792 |

Fixed point vs float with the same quantised weights (generator, seed 3). The weights
are hash bytes, which differ between v1 and v2 because the chunk stride differs. Across
seeds 1 to 5 the relative error ranges from about 3% to 18% for both schedules, so these
numbers say the datapath is sane, not how accurate a real model would be:

- v1 INT8, context 101: |out-ref|/|ref-in| = 3.767e-02, cosine(layer update) = 0.999356
- v2 INT8, context 101: |out-ref|/|ref-in| = 5.731e-02, cosine(layer update) = 0.998360
- v2 INT4, context 101: |out-ref|/|ref-in| = 5.202e-02, cosine(layer update) = 0.999164
- v1 INT8, context 501: |out-ref|/|ref-in| = 9.653e-02, cosine(layer update) = 0.995442
- v2 INT8, context 501: |out-ref|/|ref-in| = 7.214e-02, cosine(layer update) = 0.997435
- v2 INT4, context 501: |out-ref|/|ref-in| = 8.816e-02, cosine(layer update) = 0.996320
