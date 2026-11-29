# Out-of-context synthesis, place and route of g3core_top in Vivado (non-project mode).
# Run through tools/vivado.sh, which sets PART, PERIOD_NS and OUT.
#
# Out of context: the top-level buses get no I/O buffers, because in the FPGA
# they connect to on-chip logic (memory controller). Paths to and from the
# ports are therefore unconstrained; the timing reported is register to
# register inside the core and caches.
set part   $::env(PART)
set period $::env(PERIOD_NS)
set out    $::env(OUT)
file mkdir $out

read_verilog -sv {
    rtl/ppc_pkg.sv rtl/ppc_fpu.sv rtl/ppc_div.sv rtl/ppc_mul.sv rtl/ppc_ridx.sv rtl/ppc_exec.sv rtl/ppc_mmu.sv
    rtl/ppc_pipe.sv rtl/cache.sv rtl/g3core_top.sv
}

synth_design -top g3core_top -part $part -mode out_of_context
create_clock -name clk -period $period [get_ports clk]
write_checkpoint -force $out/post_synth.dcp
report_utilization -file $out/util_synth.txt
report_utilization -hierarchical -file $out/util_synth_hier.txt

opt_design
place_design
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design
write_checkpoint -force $out/post_route.dcp

report_utilization -file $out/util_route.txt
report_timing_summary -file $out/timing_summary.txt
report_timing -max_paths 10 -nworst 1 -file $out/timing_paths.txt
report_design_analysis -logic_level_distribution -file $out/logic_levels.txt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set fmax [expr {1000.0 / ($period - $wns)}]
set fh [open $out/summary.txt w]
puts $fh [format "part %s  target period %.3f ns  WNS %.3f ns  Fmax %.1f MHz" $part $period $wns $fmax]
close $fh
puts [format "== part %s  target period %.3f ns  WNS %.3f ns  Fmax %.1f MHz" $part $period $wns $fmax]
