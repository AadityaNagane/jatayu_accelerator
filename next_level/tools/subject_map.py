"""Community-to-subject map for the Graphify graph of JATAYU."""
SUBJECTS = {
    "Verification": [0,1,3,5,6,7,10,12,16,18,19,20,21,25,28,30,32,33,39,42,49,50,54,56,58,
                     59,60,61,62,63,65,70,71,80,82,85,91,92,*range(95,109),110],
    "Digital Design": [8,15,22,23,43,47,52,66,109],
    "Computer Architecture": [17,29,36,51],
    "Memory Systems": [27,37,41,53],
    "Machine Learning": [26,38,45,46],
    "Quantization and Numerics": [11,34,35,48,68],
    "Performance Modelling": [24,40,44,55],
    "Tooling and Build": [2,4,9,13,14,31,57,67,69,72,73,74,75,76,77,78,79,81,83,84,86,87,88,89,90,93,94],
}
NAMES = {0:"UVM attention suite",1:"UVM register rename suite",2:"Runtime and C API",3:"Coprocessor directed tests",
 4:"Python utilities",5:"UVM DMA suite",6:"UVM coprocessor suite",7:"UVM MATMUL control suite",8:"On-chip buffers",
 9:"Instruction API and CI timing",10:"Directed MAC tests",11:"Qwen INT8 quantizer",12:"UVM KV cache tests",13:"CI workflow",
 14:"Verilator C++ harness",15:"Output-stationary systolic array",16:"UVM KV cache sequences",17:"CVA6 integration",
 18:"UVM regression status",19:"UVM suites and stubs",20:"Verification methods",21:"UVM KV cache agent",22:"Legacy systolic array",
 23:"Attention microkernel",24:"Runtime latency claims",25:"Cocotb tests",26:"Qwen software inference",27:"DMA engines",
 28:"UVM systolic tests",29:"RISC-V and CVXIF",30:"UVM systolic agent",31:"Diagram generator",32:"KV scoreboard",33:"UVM systolic sequences",
 34:"GELU ROM generator",35:"GEMV and INT4 weights",36:"Transformer architecture",37:"Memory hierarchy",38:"LLM and KV concepts",
 39:"Systolic scoreboard",40:"Per-token performance model",41:"KV cache",42:"DMA test harness",43:"Instruction decoders",
 44:"Synthesis comparison",45:"Qwen hardware support gaps",46:"Attention latency claims",47:"NORM_ACT operations",48:"Fixed-point numerics",
 49:"UVM systolic package",50:"KV cache directed test",51:"Project overview",52:"Register renaming",53:"GEMV and DRAM bottleneck",54:"UVM systolic driver",
 55:"Performance report",56:"UVM attention top",57:"Icarus CI runner",58:"Verilator run modes",59:"UVM CVXIF top",60:"UVM KV environment",61:"UVM KV top",
 62:"UVM MATMUL top",63:"UVM systolic environment",64:"Full attention baseline",65:"Memory model",66:"Systolic compatibility adapter",68:"Weight size claims",70:"UVM KV sequencer",71:"CVXIF dot-product test"}
SUBJECTS["Machine Learning"].append(64)
def subject_of(cid):
    return next((s for s, ids in SUBJECTS.items() if cid in ids), "Tooling and Build")
