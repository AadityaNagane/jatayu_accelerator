#!/usr/bin/env bash
# Runs every next_level check: both new blocks on Icarus and Verilator, the old-array
# cycle measurement, and the performance model. Synthesis is separate (synth/).
set -u
cd "$(dirname "$0")"; mkdir -p build/integ
pass=0; fail=0
check() { if grep -q PASS "$2" && ! grep -q "\[FAIL\]" "$2"; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 ($2)"; fail=$((fail+1)); fi; }

iverilog -g2012 -o build/sa_os.vvp ../garuda/rtl/systolic_pe_os.sv ../garuda/rtl/systolic_array_os.sv tb/tb_systolic_array_os.sv \
  && vvp -n build/sa_os.vvp > build/iverilog_sa_os.log; check "systolic_array_os (Icarus)" build/iverilog_sa_os.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH --top-module tb_systolic_array_os -Mdir build/vl \
  ../garuda/rtl/systolic_pe_os.sv ../garuda/rtl/systolic_array_os.sv tb/tb_systolic_array_os.sv > build/verilator_build.log 2>&1 \
  && ./build/vl/Vtb_systolic_array_os > build/verilator_sa_os.log; check "systolic_array_os (Verilator)" build/verilator_sa_os.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -DSA_N=16 --top-module tb_systolic_array_os -Mdir build/vl16 \
  ../garuda/rtl/systolic_pe_os.sv ../garuda/rtl/systolic_array_os.sv tb/tb_systolic_array_os.sv > /dev/null 2>&1 \
  && ./build/vl16/Vtb_systolic_array_os > build/verilator_sa_os_16.log; check "systolic_array_os 16x16 (Verilator)" build/verilator_sa_os_16.log
for v in INT8 INT4; do
  D=""; [ $v = INT4 ] && D="-DINT4"
  iverilog -g2012 $D -o build/gemv_$v.vvp ../garuda/rtl/gemv_engine.sv tb/tb_gemv_engine.sv \
    && vvp -n build/gemv_$v.vvp > build/iverilog_gemv_$v.log; check "gemv_engine $v (Icarus)" build/iverilog_gemv_$v.log
  verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH $D --top-module tb_gemv_engine -Mdir build/vg_$v \
    ../garuda/rtl/gemv_engine.sv tb/tb_gemv_engine.sv > /dev/null 2>&1 \
    && ./build/vg_$v/Vtb_gemv_engine > build/verilator_gemv_$v.log; check "gemv_engine $v (Verilator)" build/verilator_gemv_$v.log
done
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -DPS --top-module tb_gemv_engine -Mdir build/vg_PS \
  ../garuda/rtl/gemv_engine.sv tb/tb_gemv_engine.sv > /dev/null 2>&1 \
  && ./build/vg_PS/Vtb_gemv_engine > build/verilator_gemv_PS.log; check "gemv_engine precision-scalable INT4/INT8 (Verilator)" build/verilator_gemv_PS.log
iverilog -g2012 -DPS -o build/gemv_PS.vvp ../garuda/rtl/gemv_engine.sv tb/tb_gemv_engine.sv \
  && vvp -n build/gemv_PS.vvp > build/iverilog_gemv_PS.log; check "gemv_engine precision-scalable INT4/INT8 (Icarus)" build/iverilog_gemv_PS.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH --top-module tb_systolic_array_compat -Mdir build/vc \
  ../garuda/rtl/systolic_pe_os.sv ../garuda/rtl/systolic_array_os.sv ../garuda/rtl/systolic_array.sv tb/tb_systolic_array_compat.sv > /dev/null 2>&1 \
  && ./build/vc/Vtb_systolic_array_compat > build/verilator_compat.log; check "systolic_array compat adapter (Verilator)" build/verilator_compat.log
G=../garuda/rtl
STREAM="../garuda/rtl/weight_stream_dma.sv ../garuda/rtl/gemv_engine.sv ../garuda/rtl/gemv_stream_top.sv tb/tb_gemv_stream.sv"
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_gemv_stream -Mdir build/gs $STREAM > /dev/null 2>&1 \
  && ./build/gs/Vtb_gemv_stream > build/gemv_stream.log 2>&1; check "weight DMA + GEMV, INT8 (Verilator)" build/gemv_stream.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint -DWBITS_V=4 -DAXI_DW_V=256 --top-module tb_gemv_stream -Mdir build/gs4 $STREAM > /dev/null 2>&1 \
  && ./build/gs4/Vtb_gemv_stream > build/gemv_stream4.log 2>&1; check "weight DMA + GEMV, INT4 (Verilator)" build/gemv_stream4.log
iverilog -g2012 -o build/gs.vvp $STREAM && vvp -n build/gs.vvp > build/gemv_stream_iv.log 2>&1; check "weight DMA + GEMV, INT8 (Icarus)" build/gemv_stream_iv.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_matmul_drain64 -Mdir build/drain64 \
  $G/int8_mac_instr_pkg.sv $G/int8_mac_decoder.sv $G/int8_mac_unit.sv $G/attention_microkernel_engine.sv \
  $G/systolic_pe_os.sv $G/systolic_array_os.sv $G/systolic_array.sv $G/weight_stream_dma.sv $G/gemv_engine.sv $G/gemv_stream_top.sv $G/vpu_lut_pkg.sv $G/vpu.sv $G/gelu8_rom.sv \
  $G/int8_mac_coprocessor.sv tb/tb_matmul_drain64.sv > build/drain64_build.log 2>&1 \
  && ./build/drain64/Vtb_matmul_drain64 > build/drain64.log 2>&1; check "MM_DRAIN reads all 64 results" build/drain64.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_gemv_cvxif -Mdir build/gv \
  $G/int8_mac_instr_pkg.sv $G/int8_mac_decoder.sv $G/int8_mac_unit.sv $G/attention_microkernel_engine.sv \
  $G/systolic_pe_os.sv $G/systolic_array_os.sv $G/systolic_array.sv $G/weight_stream_dma.sv $G/gemv_engine.sv $G/gemv_stream_top.sv $G/vpu_lut_pkg.sv $G/vpu.sv $G/gelu8_rom.sv \
  $G/int8_mac_coprocessor.sv tb/tb_gemv_cvxif.sv > build/gemv_cvxif_build.log 2>&1 \
  && ./build/gv/Vtb_gemv_cvxif > build/gemv_cvxif.log 2>&1; check "GEMV over CVXIF and AXI" build/gemv_cvxif.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_attention_scale -Mdir build/as $G/attention_microkernel_engine.sv tb/tb_attention_scale.sv > /dev/null 2>&1 \
  && ./build/as/Vtb_attention_scale > build/attention_scale.log 2>&1; check "attention scale and clip, exact" build/attention_scale.log
for tb in tb_matmul_ctrl_fsm tb_matmul_gelu_sandwich; do
  verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module $tb -Mdir build/integ/$tb \
    $G/int8_mac_instr_pkg.sv $G/int8_mac_decoder.sv $G/int8_mac_unit.sv $G/attention_microkernel_engine.sv \
    ../garuda/rtl/systolic_pe_os.sv ../garuda/rtl/systolic_array_os.sv ../garuda/rtl/systolic_array.sv $G/weight_stream_dma.sv $G/gemv_engine.sv $G/gemv_stream_top.sv $G/vpu_lut_pkg.sv $G/vpu.sv $G/gelu8_rom.sv \
    $G/int8_mac_coprocessor.sv ../garuda/tb/$tb.sv > build/integ_${tb}_build.log 2>&1 \
    && (cd .. && ./next_level/build/integ/$tb/V$tb > next_level/build/integ_$tb.log 2>&1)
  if grep -q '\[PASS\]' build/integ_$tb.log && ! grep -q '\[FAIL\]' build/integ_$tb.log; then
    echo "PASS  $tb on coprocessor with new array"; pass=$((pass+1)); else echo "FAIL  $tb"; fail=$((fail+1)); fi
done
VPU="../garuda/rtl/vpu_lut_pkg.sv ../garuda/rtl/vpu.sv tb/tb_vpu.sv"
python3 model/vpu_golden.py --vectors build/vpu_vec > /dev/null
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_vpu -Mdir build/vpu $VPU > /dev/null 2>&1 \
  && ./build/vpu/Vtb_vpu > build/vpu.log 2>&1; check "vector unit, bit-exact vs golden (Verilator)" build/vpu.log
iverilog -g2012 -o build/vpu.vvp $VPU 2>/dev/null && vvp -n build/vpu.vvp > build/vpu_iv.log 2>&1; check "vector unit, bit-exact vs golden (Icarus)" build/vpu_iv.log
python3 model/qwen_layer_prog.py --out build/qwen_layer > build/qwen_layer_gen.log
verilator --binary -j 8 --timing -Wno-fatal -Wno-WIDTH -Wno-lint --top-module tb_qwen_layer -Mdir build/ql \
  $G/int8_mac_instr_pkg.sv $G/int8_mac_decoder.sv $G/int8_mac_unit.sv $G/attention_microkernel_engine.sv \
  $G/systolic_pe_os.sv $G/systolic_array_os.sv $G/systolic_array.sv $G/weight_stream_dma.sv $G/gemv_engine.sv $G/gemv_stream_top.sv $G/vpu_lut_pkg.sv $G/vpu.sv $G/gelu8_rom.sv \
  $G/int8_mac_coprocessor.sv tb/tb_qwen_layer.sv > build/qwen_layer_build.log 2>&1 \
  && ./build/ql/Vtb_qwen_layer > build/qwen_layer.log 2>&1; check "Qwen2.5-0.5B decoder layer, INT8, bit-exact" build/qwen_layer.log
python3 model/qwen_layer_prog.py --wbits 4 --out build/qwen_layer_w4 > build/qwen_layer_w4_gen.log
./build/ql/Vtb_qwen_layer +PROG=build/qwen_layer_w4 > build/qwen_layer_w4.log 2>&1; check "Qwen2.5-0.5B decoder layer, INT4 weights, bit-exact" build/qwen_layer_w4.log
iverilog -g2012 -o build/old.vvp legacy/systolic_array_legacy.sv tb/tb_old_array_cycles.sv 2>/dev/null \
  && vvp -n build/old.vvp | grep OLD_ARRAY
python3 model/perf_model.py --md model/perf_results.md --json model/perf_results.json > /dev/null && echo "perf model -> model/perf_results.md"
echo "$pass passed, $fail failed"; [ $fail -eq 0 ]
