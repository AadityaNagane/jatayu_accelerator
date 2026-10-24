Qwen2.5-0.5B, decode, context 512 tokens

- matmul MACs/token (24 layers): 357.8 M
- LM head MACs/token: 136.1 M
- attention MACs/token: 22.02 M
- weight bytes/token: 494 MB at INT8, 247 MB at INT4
- KV-cache bytes/token (INT8): 3.15 MB
- floor at a perfect 64 MAC/cycle, 1 GHz: 7.72 ms/token (README claims 4.76 us)


FPGA Zynq-7020 @150 MHz, DDR3 4.2 GB/s

| Design | Weights | Compute ms | DRAM ms | Token ms | tok/s | Bound |
|---|---|---|---|---|---|---|
| Current RTL (garuda systolic_array.sv) | INT8 | 1749.45 | 118.36 | 1749.45 | 0.6 | compute |
| Current RTL (garuda systolic_array.sv) | INT4 | 1749.45 | 59.55 | 1749.45 | 0.6 | compute |
| New output-stationary 8x8, batch-1 decode | INT8 | 417.72 | 118.36 | 417.72 | 2.4 | compute |
| New output-stationary 8x8, batch-1 decode | INT4 | 417.72 | 59.55 | 417.72 | 2.4 | compute |
| Output-stationary 16x16, batch-1 decode | INT8 | 211.90 | 118.36 | 211.90 | 4.7 | compute |
| Output-stationary 16x16, batch-1 decode | INT4 | 211.90 | 59.55 | 211.90 | 4.7 | compute |
| Proposed GEMV mode, 64 lanes | INT8 | 51.45 | 118.36 | 118.36 | 8.4 | DRAM |
| Proposed GEMV mode, 64 lanes | INT4 | 51.45 | 59.55 | 59.55 | 16.8 | DRAM |
| Proposed GEMV mode, 256 lanes | INT8 | 12.86 | 118.36 | 118.36 | 8.4 | DRAM |
| Proposed GEMV mode, 256 lanes | INT4 | 12.86 | 59.55 | 59.55 | 16.8 | DRAM |

ASIC @1 GHz, LPDDR4x 17 GB/s

| Design | Weights | Compute ms | DRAM ms | Token ms | tok/s | Bound |
|---|---|---|---|---|---|---|
| Current RTL (garuda systolic_array.sv) | INT8 | 262.42 | 29.24 | 262.42 | 3.8 | compute |
| Current RTL (garuda systolic_array.sv) | INT4 | 262.42 | 14.71 | 262.42 | 3.8 | compute |
| New output-stationary 8x8, batch-1 decode | INT8 | 62.66 | 29.24 | 62.66 | 16.0 | compute |
| New output-stationary 8x8, batch-1 decode | INT4 | 62.66 | 14.71 | 62.66 | 16.0 | compute |
| Output-stationary 16x16, batch-1 decode | INT8 | 31.78 | 29.24 | 31.78 | 31.5 | compute |
| Output-stationary 16x16, batch-1 decode | INT4 | 31.78 | 14.71 | 31.78 | 31.5 | compute |
| Proposed GEMV mode, 64 lanes | INT8 | 7.72 | 29.24 | 29.24 | 34.2 | DRAM |
| Proposed GEMV mode, 64 lanes | INT4 | 7.72 | 14.71 | 14.71 | 68.0 | DRAM |
| Proposed GEMV mode, 256 lanes | INT8 | 1.93 | 29.24 | 29.24 | 34.2 | DRAM |
| Proposed GEMV mode, 256 lanes | INT4 | 1.93 | 14.71 | 14.71 | 68.0 | DRAM |

ASIC @1 GHz, LPDDR5 51 GB/s

| Design | Weights | Compute ms | DRAM ms | Token ms | tok/s | Bound |
|---|---|---|---|---|---|---|
| Current RTL (garuda systolic_array.sv) | INT8 | 262.42 | 9.71 | 262.42 | 3.8 | compute |
| Current RTL (garuda systolic_array.sv) | INT4 | 262.42 | 4.89 | 262.42 | 3.8 | compute |
| New output-stationary 8x8, batch-1 decode | INT8 | 62.66 | 9.71 | 62.66 | 16.0 | compute |
| New output-stationary 8x8, batch-1 decode | INT4 | 62.66 | 4.89 | 62.66 | 16.0 | compute |
| Output-stationary 16x16, batch-1 decode | INT8 | 31.78 | 9.71 | 31.78 | 31.5 | compute |
| Output-stationary 16x16, batch-1 decode | INT4 | 31.78 | 4.89 | 31.78 | 31.5 | compute |
| Proposed GEMV mode, 64 lanes | INT8 | 7.72 | 9.71 | 9.71 | 103.0 | DRAM |
| Proposed GEMV mode, 64 lanes | INT4 | 7.72 | 4.89 | 7.72 | 129.6 | compute |
| Proposed GEMV mode, 256 lanes | INT8 | 1.93 | 9.71 | 9.71 | 103.0 | DRAM |
| Proposed GEMV mode, 256 lanes | INT4 | 1.93 | 4.89 | 4.89 | 204.7 | DRAM |
