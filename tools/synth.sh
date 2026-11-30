#!/usr/bin/env bash
# Synthesise the core (rtl/g3core_top.sv: pipeline + I/D caches) for Artix-7
# with Yosys and report resources and logic depth.
#
#   tools/dev.sh tools/synth.sh          # on macOS, inside the dev container
#   tools/synth.sh                       # on Linux with OSS CAD Suite installed
#
# Needs a recent Yosys with the slang SystemVerilog frontend (the OSS CAD
# Suite has both; Ubuntu's Yosys 0.33 cannot parse the RTL). Set YOSYS to
# override; the default is the copy in the dev container's tools volume:
#
#   docker volume create g3core-tools
#   docker run --rm -v g3core-tools:/opt/tools g3core-dev bash -c 'cd /opt/tools && \
#     python3 -c "import urllib.request as u; u.urlretrieve(\"https://github.com/YosysHQ/\
#   oss-cad-suite-build/releases/download/2026-11-14/oss-cad-suite-linux-arm64-20261114.tgz\", \"o.tgz\")" \
#     && tar xzf o.tgz && rm o.tgz'
#
# Outputs in build/syn/: hier_stat.txt (per-module resources; constants are
# not propagated across module boundaries, so e.g. the read-only I-cache
# looks like the D-cache), flat_stat.txt (whole design flattened) and
# flat_sta.txt (longest logic path). Yosys has no placement or routing and
# its cell library gives flip-flops and LUT RAM no timing arcs, so the delay
# is logic-only and a lower bound; real Fmax needs place and route (Vivado).
# (Yosys's 'ltp' is no use here: it walks through mapped flip-flops.)
set -euo pipefail
cd "$(dirname "$0")/.."
YOSYS=${YOSYS:-/opt/tools/oss-cad-suite/bin/yosys}
[ -x "$YOSYS" ] || YOSYS=yosys
OUT=build/syn
mkdir -p $OUT

SRC="rtl/ppc_pkg.sv rtl/ppc_fpu.sv rtl/ppc_div.sv rtl/ppc_mul.sv rtl/ppc_ridx.sv rtl/ppc_alu2.sv rtl/ppc_pair.sv rtl/ppc_exec.sv rtl/ppc_mmu.sv rtl/ppc_pipe.sv rtl/cache.sv rtl/g3core_top.sv"
READ="read_slang --top g3core_top $SRC"

# read_slang flattens the design unless asked to keep the hierarchy. Ports are
# not given I/O buffers (-noiopad): in the FPGA the buses connect to on-chip
# logic (memory controller), as in an out-of-context run.
# The two passes are independent and run in parallel (about 2-4 GB of memory each).
echo "== hierarchical synthesis (per-module resources) -> $OUT/hier.log"
$YOSYS -m slang -l $OUT/hier.log -q -p "
    read_slang --best-effort-hierarchy --top g3core_top $SRC
    synth_xilinx -family xc7 -top g3core_top -noiopad
    tee -o $OUT/hier_stat.txt stat
" > /dev/null &
H=$!

echo "== flattened synthesis (whole design, timing-driven mapping) -> $OUT/flat.log"
$YOSYS -m slang -l $OUT/flat.log -q -p "
    $READ
    synth_xilinx -family xc7 -top g3core_top -flatten -noiopad
    tee -o $OUT/flat_stat.txt stat
    read_verilog -lib -specify +/xilinx/cells_sim.v
    tee -o $OUT/flat_sta.txt sta
" > /dev/null &
F=$!
rc=0; wait $H || rc=1; wait $F || rc=1
echo "== done; summaries in $OUT/{hier_stat,flat_stat,flat_sta}.txt"
exit $rc
