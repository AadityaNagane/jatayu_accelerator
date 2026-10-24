# Remove simulation-only debug code from the old systolic_array.sv so Yosys can parse it.
# Only $display statements, $realtime guards and the debug clock counter are touched.
import re, sys
s = open(sys.argv[1]).read()
s = re.sub(r"\$display\(.*?\);", "", s, flags=re.S)
s = re.sub(r"\(\$realtime[^)]*\)", "(1'b0)", s)
s = re.sub(r".*clock_count.*\n", "", s)
open(sys.argv[2], "w").write(s)
