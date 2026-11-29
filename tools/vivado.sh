#!/usr/bin/env bash
# Synthesise, place and route the core (rtl/g3core_top.sv) out of context in
# Vivado and report resources and real (routed) timing.
#
#   tools/vivado.sh                          # xc7a100tcsg324-1, 15 ns target
#   PART=xc7a200tfbg484-2 PERIOD_NS=12 tools/vivado.sh
#   PLACE_DIRECTIVE=Explore tools/vivado.sh  # another placer strategy
#   POST_ROUTE_PHYSOPT=1 tools/vivado.sh     # extra pass after routing (can crash Vivado 2026.2)
#
# Needs Vivado with Artix-7 devices; found under /opt/Xilinx unless VIVADO_SETTINGS
# points at a settings64.sh. Outputs in build/vivado/: summary.txt (WNS and Fmax),
# util_route.txt, timing_summary.txt, timing_paths.txt, logic_levels.txt, vivado.log.
# Fmax is derived from the worst slack at the target period; rerun with a
# target near the reported figure for a tighter answer.
set -euo pipefail
cd "$(dirname "$0")/.."
SETTINGS=${VIVADO_SETTINGS:-$(ls -d /opt/Xilinx/*/Vivado/settings64.sh /opt/Xilinx/Vivado/*/settings64.sh 2>/dev/null | sort | tail -1 || true)}
[ -f "$SETTINGS" ] || { echo "Vivado settings64.sh not found (set VIVADO_SETTINGS)"; exit 1; }
set +u; . "$SETTINGS"; set -u
export PART=${PART:-xc7a100tcsg324-1}
export PERIOD_NS=${PERIOD_NS:-15}
export OUT=${OUT:-build/vivado}
mkdir -p "$OUT"
exec vivado -mode batch -nojournal -log "$OUT/vivado.log" -source tools/vivado_ooc.tcl
