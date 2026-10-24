#!/usr/bin/env bash
# Generic Yosys synthesis of the old and new 8x8 arrays (same tool, same flow) for a
# like-for-like cell count. Not a timing/area signoff: that needs LibreLane + sky130.
set -u
cd "$(dirname "$0")"
OLD=../../garuda/rtl/systolic_array.sv
NEW_PE=../rtl/systolic_pe_os.sv
NEW=../rtl/systolic_array_os.sv
# The old array has simulation-only $display/$realtime/static-int debug code in its
# always_ff; strip those lines into a temp copy so Yosys can read it.
python3 strip_debug.py "$OLD" old_systolic_array_nodebug.sv
yosys -q -l old.log -p "read_verilog -sv old_systolic_array_nodebug.sv; synth -flatten -top systolic_array; tee -o old_stat.txt stat" || echo "old synth failed"
[ "${1:-}" = old ] && exit 0
yosys -q -l new.log -p "read_verilog -sv $NEW_PE $NEW; synth -flatten -top systolic_array_os; tee -o new_stat.txt stat" || echo "new synth failed"
