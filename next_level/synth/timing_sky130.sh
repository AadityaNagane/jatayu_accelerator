#!/usr/bin/env bash
# Worst register-to-register logic delay per block, sky130 hd, typical corner, no wires.
# For ranking paths only: add about 0.5 ns for clock-to-Q and setup, and expect routing
# to cost more. Blocks made of identical lanes are synthesised small.
# ADDER=ks maps adders to Kogge-Stone (Yosys +/choices/kogge-stone.v). The default
# Yosys map is ripple carry, which no production flow would use for wide adders:
# a registered 64-bit add estimates 5.7 ns ripple, 2.5 ns Kogge-Stone.
# MULT=booth uses Yosys Booth multipliers instead of the default array multiplier.
set -u
cd "$(dirname "$0")"
LIB=$(ls ~/.ciel/ciel/sky130/versions/*/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib | head -1)
R=../../garuda/rtl
OUT=${OUT:-build_timing}; mkdir -p "$OUT"
run() { # name top "chparams" files...
  local name=$1 top=$2 chp=$3; shift 3
  local reads=""; for f in "$@"; do reads="$reads read_verilog -sv $f;"; done
  local abc="$OUT/$name.abc"
  printf 'strash\ndch\nmap -B 0.9\ntopo\nstime -p\nbuffer -p\nupsize\ndnsize\nstime -p\n' > "$abc"
  local syn="synth -flatten -top $top"
  local bo=""; [ "${MULT:-}" = booth ] && bo="-booth"
  syn="synth -flatten $bo -top $top"
  [ "${ADDER:-}" = ks ] && syn="synth -flatten $bo -top $top -run :fine; techmap -map +/techmap.v -map +/choices/kogge-stone.v; synth $bo -top $top -run fine:"
  timeout ${TMO:-600} yosys -p "$reads hierarchy -top $top $chp; $syn; dfflibmap -liberty $LIB; abc -liberty $LIB -script $abc -showtmp; stat -liberty $LIB" > "$OUT/$name.log" 2>&1
  local d a
  d=$(grep -oE 'Delay = +[0-9.]+ ps' "$OUT/$name.log" | tail -1 | grep -oE '[0-9.]+')
  a=$(grep -E 'Chip area' "$OUT/$name.log" | tail -1 | grep -oE '[0-9.]+' | tail -1)
  printf '%-30s %9s ps  %12s um2\n' "$name" "${d:-none}" "${a:-none}"
}
run pe_os          systolic_pe_os "" $R/systolic_pe_os.sv
run gemv_int8_x4   gemv_engine "-chparam LANES 4 -chparam WBITS 8" $R/gemv_engine.sv
run gemv_int4_x4   gemv_engine "-chparam LANES 4 -chparam WBITS 4" $R/gemv_engine.sv
run gemv_ps_x8     gemv_engine "-chparam LANES 8 -chparam WBITS 4 -chparam PS 1" $R/gemv_engine.sv
run dma_small      weight_stream_dma "-chparam LANES 4 -chparam WBITS 8 -chparam AXI_DW 32 -chparam FIFO_DEPTH 16 -chparam MAX_BURST 4 -chparam MAX_OUT 2" $R/weight_stream_dma.sv
run attention      attention_microkernel_engine "" $R/attention_microkernel_engine.sv
run int8_mac_unit  int8_mac_unit "" $R/int8_mac_instr_pkg.sv $R/int8_mac_unit.sv
run vpu_d64       vpu "-chparam DEPTH 64 -chparam LANES 4 -chparam TAB_N 32 -chparam XW 4" $R/vpu_lut_pkg.sv $R/vpu.sv
