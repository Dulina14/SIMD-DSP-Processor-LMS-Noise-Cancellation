# =============================================================================
# build_ooc.tcl - synthesise, place and route simd_top on its own at 100 MHz
#                 and write utilisation + timing reports.
#
# From the Vivado Tcl console (any project, or none):
#     set LANES 8
#     source D:/University/Semester-7/EN4021-Advanced-Digital-Systems/SIMD_processor/hw/build_ooc.tcl
# or from a command prompt:
#     vivado -mode batch -source hw/build_ooc.tcl -tclargs 8
#
# Reports go to results/vivado/N<lanes>/. Run it with LANES = 4, 8, 16 for the
# throughput-vs-resources study. (DMA needs N >= 4.)
# =============================================================================
if {[llength $argv] > 0} { set LANES [lindex $argv 0] }
if {![info exists LANES]} { set LANES 8 }

set root [file normalize [file join [file dirname [info script]] ..]]
set src  [file join $root rtl src]
set out  [file join $root results vivado N$LANES]
file mkdir $out

close_project -quiet
create_project -in_memory -part xc7z010clg400-1

read_verilog -sv [list \
  $src/simd_pkg.sv $src/simd_pe.sv $src/simd_vrf.sv $src/simd_redtree.sv \
  $src/simd_vdp.sv $src/simd_imem.sv $src/simd_lsu.sv $src/simd_core.sv \
  $src/simd_csr.sv $src/simd_dma.sv]
read_verilog [file join $src simd_top.v]
read_xdc -mode out_of_context [file join $root rtl constraints simd_top_ooc.xdc]

synth_design -top simd_top -part xc7z010clg400-1 -mode out_of_context -generic N=$LANES
report_utilization    -file $out/utilization_synth.rpt
opt_design
place_design
route_design
report_utilization     -file $out/utilization.rpt
report_utilization -hierarchical -file $out/utilization_hier.rpt
report_timing_summary  -file $out/timing_summary.rpt
report_timing -max_paths 10 -file $out/timing_worst10.rpt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "=================================================="
puts " simd_top  N = $LANES lanes, 100 MHz target"
puts " Worst setup slack (WNS): $wns ns   ([expr {$wns >= 0 ? "MET" : "FAILED"}])"
puts " Estimated Fmax: [format %.1f [expr {1000.0 / (10.0 - $wns)}]] MHz"
puts " Reports: $out"
puts "=================================================="
