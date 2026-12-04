# =============================================================================
# create_soc.tcl - build the complete Zynq system for the Zybo:
#                  ARM (PS) + SIMD processor (PL) -> bitstream -> simd_soc.xsa
#
# Vivado 2025.x, Tcl console (bottom of the Vivado window), no project open:
#     set BOARD z7-10                 ;# Zybo Z7-10      (or: set BOARD zybo  for the original Zybo)
#     source {C:/work/simd/hw/create_soc.tcl}
# or from a command prompt in the repository folder:
#     vivado -mode batch -source hw/create_soc.tcl -tclargs z7-10
#
# Result:
#     hw/build/simd_soc.xpr   Vivado project (not committed; can be opened to look at the design)
#     hw/simd_soc.xsa         bitstream + PS settings + address map  ->  Vitis (hw/README.md, Part B)
#
# Optional settings (set them before `source`):
#     FCLK_MHZ  PL clock, default 50. If you change it, also change FREQ_HZ in
#               rtl/src/simd_top.v and SIMD_CLK_MHZ in sw/apps/simd_demo.c.
#     BUILD     1 (default) = run all the way to the .xsa; 0 = only create the block design
#     PROJ_DIR  where the Vivado project goes, default hw/build
#
# Full guide: hw/README.md
# =============================================================================

# ------------------------------------------------------------- settings
if {[llength $argv] > 0}            { set BOARD [lindex $argv 0] }
if {![info exists BOARD]}           { set BOARD z7-10 }
if {![info exists FCLK_MHZ]}        { set FCLK_MHZ 50 }
if {![info exists BUILD]}           { set BUILD 1 }

set root [file normalize [file join [file dirname [info script]] ..]]
set src  [file join $root rtl src]
if {![info exists PROJ_DIR]}        { set PROJ_DIR [file join $root hw build] }
set XSA  [file join $root hw simd_soc.xsa]

if {[string first " " $PROJ_DIR] >= 0} {
  puts "WARNING: the project path contains a space: $PROJ_DIR"
  puts "         Vivado usually copes, but if a step fails with a path error, copy the"
  puts "         repository to a folder without spaces (e.g. C:/work/simd) and run again."
}

# ------------------------------------------------------------- board
switch -- $BOARD {
  z7-10   { set pat "*:zybo-z7-10:*" }
  zybo    { set pat "*:zybo:*" }
  default { error "BOARD must be 'z7-10' (Zybo Z7-10) or 'zybo' (original Zybo), not '$BOARD'" }
}
set board_part [lindex [lsort -dictionary [get_board_parts -quiet $pat]] end]
if {$board_part eq ""} {
  error "Board files for '$BOARD' are not installed.\
         In Vivado: Tools > Vivado Store > Boards tab > search 'Zybo' > Install, then run this again."
}
puts "Board: $board_part   PL clock: $FCLK_MHZ MHz"

# latest version of an IP in this Vivado
proc ipdef {name} {
  set d [lindex [lsort -dictionary [get_ipdefs -all -filter "NAME == $name"]] end]
  if {$d eq ""} { error "IP '$name' not found in this Vivado installation" }
  return $d
}

# ------------------------------------------------------------- project + RTL
close_project -quiet
create_project simd_soc $PROJ_DIR -part xc7z010clg400-1 -force
set_property board_part $board_part [current_project]
set_property target_language Verilog [current_project]

# Every RTL file except simd_top_stub.v (the fake core used before the real one existed)
add_files -norecurse [list \
  $src/simd_pkg.sv $src/simd_pe.sv $src/simd_vrf.sv $src/simd_redtree.sv \
  $src/simd_vdp.sv $src/simd_imem.sv $src/simd_lsu.sv $src/simd_core.sv \
  $src/simd_csr.sv $src/simd_dma.sv $src/simd_top.v]
update_compile_order -fileset sources_1

# ------------------------------------------------------------- block design
create_bd_design simd_soc

# Zynq PS with the board preset (DDR, UART, MIO pins, clocks)
set ps [create_bd_cell -type ip -vlnv [ipdef processing_system7] ps7]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
  -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} $ps

# The PS ports the SIMD processor needs
set_property -dict [list \
  CONFIG.PCW_USE_M_AXI_GP0             {1} \
  CONFIG.PCW_USE_S_AXI_HP0             {1} \
  CONFIG.PCW_S_AXI_HP0_DATA_WIDTH      {64} \
  CONFIG.PCW_EN_CLK0_PORT              {1} \
  CONFIG.PCW_EN_RST0_PORT              {1} \
  CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ  $FCLK_MHZ \
  CONFIG.PCW_USE_FABRIC_INTERRUPT      {1} \
  CONFIG.PCW_IRQ_F2P_INTR              {1} \
] $ps

# The SIMD processor (RTL module reference)
set simd [create_bd_cell -type module -reference simd_top simd]
catch { set_property CONFIG.FREQ_HZ [expr {$FCLK_MHZ * 1000000}] [get_bd_pins simd/clk] }

# Reset synchroniser and the two AXI SmartConnects
set rst [create_bd_cell -type ip -vlnv [ipdef proc_sys_reset] rst_fclk0]
set sc_gp0 [create_bd_cell -type ip -vlnv [ipdef smartconnect] sc_gp0]
set sc_hp0 [create_bd_cell -type ip -vlnv [ipdef smartconnect] sc_hp0]
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] $sc_gp0
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] $sc_hp0

# Clock: FCLK_CLK0 drives everything in the PL and both PS AXI ports
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
  [get_bd_pins ps7/M_AXI_GP0_ACLK] [get_bd_pins ps7/S_AXI_HP0_ACLK] \
  [get_bd_pins simd/clk] [get_bd_pins sc_gp0/aclk] [get_bd_pins sc_hp0/aclk] \
  [get_bd_pins rst_fclk0/slowest_sync_clk]

# Reset: PS reset -> synchroniser -> active-low reset for the PL
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_fclk0/ext_reset_in]
connect_bd_net [get_bd_pins rst_fclk0/peripheral_aresetn] \
  [get_bd_pins simd/rstn] [get_bd_pins sc_gp0/aresetn] [get_bd_pins sc_hp0/aresetn]

# ARM -> registers + instruction memory (AXI4-Lite)
connect_bd_intf_net [get_bd_intf_pins ps7/M_AXI_GP0]   [get_bd_intf_pins sc_gp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_gp0/M00_AXI]  [get_bd_intf_pins simd/s_axil]

# DMA -> DDR (AXI4, 64-bit)
connect_bd_intf_net [get_bd_intf_pins simd/m_axi]      [get_bd_intf_pins sc_hp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_hp0/M00_AXI]  [get_bd_intf_pins ps7/S_AXI_HP0]

# Interrupt -> IRQ_F2P[0] (GIC ID 61)
connect_bd_net [get_bd_pins simd/irq] [get_bd_pins ps7/IRQ_F2P]

# ------------------------------------------------------------- addresses
# The driver expects the registers at 0x43C0_0000 (SIMD_BASE in sw/driver/simd.h)
assign_bd_address
set arm_space [get_bd_addr_spaces ps7/Data]
foreach seg [get_bd_addr_segs -quiet -of_objects $arm_space] {
  if {[string match -nocase "*simd*" $seg]} {
    set_property offset 0x43C00000 $seg
    set_property range  8K         $seg
  }
}
puts "Address map seen by the ARM:"
foreach seg [get_bd_addr_segs -quiet -of_objects $arm_space] {
  puts "  $seg   offset [get_property OFFSET $seg]   range [get_property RANGE $seg]"
}

regenerate_bd_layout
validate_bd_design
save_bd_design

# HDL wrapper = the top level of the FPGA design
set bd_file [get_files simd_soc.bd]
# "Global" synthesis: the whole design in one synthesis run, instead of one run
# per IP in parallel (that ran a 16 GB PC out of memory)
set_property synth_checkpoint_mode None $bd_file
add_files -norecurse [make_wrapper -files $bd_file -top]
set_property top simd_soc_wrapper [current_fileset]
update_compile_order -fileset sources_1

if {!$BUILD} {
  puts "Block design created (BUILD = 0). Open it with: Flow Navigator > Open Block Design."
  return
}

# ------------------------------------------------------------- build + export
# 2 parallel jobs: each IP synthesis run needs 1-2 GB, and more jobs ran a 16 GB PC out of memory
launch_runs impl_1 -to_step write_bitstream -jobs 2
if {[llength [info commands wait_on_runs]]} { wait_on_runs impl_1 } else { wait_on_run impl_1 }

if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
  error "Build failed. Look at $PROJ_DIR/simd_soc.runs/impl_1/runme.log\
         (and synth_1/runme.log) for the first ERROR line."
}

open_run impl_1
report_timing_summary -file [file join $PROJ_DIR timing_summary.rpt]
report_utilization    -file [file join $PROJ_DIR utilization.rpt]
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]

write_hw_platform -fixed -include_bit -force -file $XSA

puts "=================================================================="
puts " Done. Board $BOARD, PL clock $FCLK_MHZ MHz"
puts " Worst setup slack (WNS): $wns ns   [expr {$wns >= 0 ? "TIMING MET" : "TIMING FAILED - see hw/README.md, Part E"}]"
puts " Hardware for Vitis:  $XSA"
puts " Reports:             $PROJ_DIR/timing_summary.rpt, utilization.rpt"
puts "=================================================================="
