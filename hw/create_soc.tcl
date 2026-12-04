# =============================================================================
# create_soc.tcl - build the whole Zynq SoC with the SIMD processor, from scratch
#
#   Zynq PS7 (board preset: original Zybo by default, see BOARD)
#     M_AXI_GP0 --> SmartConnect --> simd_top/s_axil   (registers, program)  0x43C0_0000, 8 KB
#     S_AXI_HP0 <-- SmartConnect <-- simd_top/m_axi    (DMA to DDR, 64-bit)
#     IRQ_F2P   <-- simd_top/irq
#     FCLK_CLK0 (50 MHz) --> everything;  Processor System Reset --> rstn
#
# Then: validate, HDL wrapper, synthesis, implementation, bitstream, and
#   hw/simd_soc.xsa             (for Vitis: hardware + bitstream)
#   hw/simd_soc_bd.tcl          (the block design as a script, for Git)
#   results/vivado/soc/*.rpt    (timing + utilisation of the full SoC)
#
# Run from the Vivado Tcl console (no project needs to be open):
#     source D:/University/Semester-7/EN4021-Advanced-Digital-Systems/SIMD_processor/hw/create_soc.tcl
# Optional before sourcing:  set FCLK_MHZ 50   (default 50)
#                            set BOARD zybo    (default; or zybo-z7-10)
#                            set BUILD 0       (stop after the block design, no bitstream)
# Takes about 15-25 minutes. The project goes to Vivado/simd_soc/ (not in Git).
# =============================================================================
if {![info exists FCLK_MHZ]} { set FCLK_MHZ 50 }
if {![info exists BUILD]}    { set BUILD 1 }

set root     [file normalize [file join [file dirname [info script]] ..]]
set proj_dir [file join $root Vivado simd_soc]
set src      [file join $root rtl src]
set rpt      [file join $root results vivado soc]
file mkdir $rpt

proc latest {vlnv} {
  set l [lsort -dictionary [get_ipdefs -all $vlnv]]
  if {[llength $l] == 0} { error "IP $vlnv not found in this Vivado" }
  return [lindex $l end]
}
proc need {what objs} {
  if {[llength $objs] == 0} { error "create_soc.tcl: $what not found" }
  return $objs
}

# ------------------------------------------------------------------ project
close_project -quiet
# Board files copied by hand into <Vivado>/data/boards are not searched by default
# (only the Board Store in AppData is). Add that folder to the search path.
set extra_boards [file join $::env(XILINX_VIVADO) data boards]
if {[file isdirectory $extra_boards]} {
  set_param board.repoPaths [lsort -unique [concat [get_param board.repoPaths] [list $extra_boards]]]
}
create_project simd_soc $proj_dir -part xc7z010clg400-1 -force
# Which board? The lab board is the ORIGINAL Zybo (VGA port, 50 MHz PS clock, DDR3).
# The Zybo Z7-10 has a 33.33 MHz PS clock and DDR3L: using its preset on the
# original Zybo runs every PS clock 1.5x too fast (CPU, DDR, UART) and the ARM hangs.
#   set BOARD zybo        (default, original Zybo)
#   set BOARD zybo-z7-10  (Zybo Z7-10)
if {![info exists BOARD]} { set BOARD zybo }
set bp [lindex [lsort -dictionary [get_board_parts -quiet "*:${BOARD}:*"]] end]
if {$bp ne ""} {
  set_property board_part $bp [current_project]
  puts "board: $bp"
} else {
  puts "Zybo board parts Vivado can see: [get_board_parts -quiet *zybo*]"
  puts "board repository paths: [get_param board.repoPaths]"
  error "board files for '$BOARD' not found - the PS7 preset (clocks, DDR, MIO) would be wrong"
}

add_files -norecurse [list \
  $src/simd_pkg.sv $src/simd_pe.sv $src/simd_vrf.sv $src/simd_redtree.sv \
  $src/simd_vdp.sv $src/simd_imem.sv $src/simd_lsu.sv $src/simd_core.sv \
  $src/simd_csr.sv $src/simd_dma.sv $src/simd_top.v]
set_property file_type SystemVerilog [get_files -filter {NAME =~ *.sv}]
update_compile_order -fileset sources_1

# ------------------------------------------------------------ block design
create_bd_design simd_soc

set ps [create_bd_cell -type ip -vlnv [latest xilinx.com:ip:processing_system7:*] ps7]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
  -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} $ps
set_property -dict [list \
  CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $FCLK_MHZ \
  CONFIG.PCW_USE_M_AXI_GP0            {1} \
  CONFIG.PCW_USE_S_AXI_HP0            {1} \
  CONFIG.PCW_S_AXI_HP0_DATA_WIDTH     {64} \
  CONFIG.PCW_USE_FABRIC_INTERRUPT     {1} \
  CONFIG.PCW_IRQ_F2P_INTR             {1} ] $ps

set simd [create_bd_cell -type module -reference simd_top simd_0]
need "simd_0/s_axil (AXI-Lite interface)" [get_bd_intf_pins simd_0/s_axil]
need "simd_0/m_axi (AXI4 interface)"      [get_bd_intf_pins simd_0/m_axi]

set rst   [create_bd_cell -type ip -vlnv [latest xilinx.com:ip:proc_sys_reset:*] rst_0]
set scgp0 [create_bd_cell -type ip -vlnv [latest xilinx.com:ip:smartconnect:*]   sc_gp0]
set schp0 [create_bd_cell -type ip -vlnv [latest xilinx.com:ip:smartconnect:*]   sc_hp0]
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] $scgp0
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] $schp0

# clock and reset
connect_bd_net [get_bd_pins ps7/FCLK_CLK0] \
  [get_bd_pins ps7/M_AXI_GP0_ACLK] [get_bd_pins ps7/S_AXI_HP0_ACLK] \
  [get_bd_pins rst_0/slowest_sync_clk] [get_bd_pins sc_gp0/aclk] [get_bd_pins sc_hp0/aclk] \
  [get_bd_pins simd_0/clk]
connect_bd_net [get_bd_pins ps7/FCLK_RESET0_N] [get_bd_pins rst_0/ext_reset_in]
connect_bd_net [get_bd_pins rst_0/peripheral_aresetn] \
  [get_bd_pins sc_gp0/aresetn] [get_bd_pins sc_hp0/aresetn] [get_bd_pins simd_0/rstn]

# buses and interrupt
connect_bd_intf_net [get_bd_intf_pins ps7/M_AXI_GP0]  [get_bd_intf_pins sc_gp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_gp0/M00_AXI] [get_bd_intf_pins simd_0/s_axil]
connect_bd_intf_net [get_bd_intf_pins simd_0/m_axi]   [get_bd_intf_pins sc_hp0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_hp0/M00_AXI] [get_bd_intf_pins ps7/S_AXI_HP0]
connect_bd_net [get_bd_pins simd_0/irq] [get_bd_pins ps7/IRQ_F2P]

# addresses: registers at 0x43C0_0000 (8 KB); the DMA sees DDR through HP0
assign_bd_address
set seg [need "address segment of simd_0/s_axil" \
  [get_bd_addr_segs -of_objects [get_bd_addr_spaces ps7/Data] -filter {NAME =~ "*simd_0*"}]]
set_property range  8K         $seg
set_property offset 0x43C00000 $seg
puts "address map:"
catch {
  foreach s [get_bd_addr_segs -of_objects [get_bd_addr_spaces {ps7/Data simd_0/m_axi}]] {
    puts "  [get_property NAME $s]  [get_property OFFSET $s]  [get_property RANGE $s]"
  }
}

regenerate_bd_layout
validate_bd_design
save_bd_design
write_bd_tcl -force [file join $root hw simd_soc_bd.tcl]

set bdf [get_files simd_soc.bd]
add_files -norecurse [make_wrapper -files $bdf -top]
set_property top simd_soc_wrapper [current_fileset]
update_compile_order -fileset sources_1

if {!$BUILD} { puts "Block design done (BUILD = 0: no bitstream)."; return }

# ------------------------------------------------------ build + export
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
  error "implementation failed - open the project in Vivado/simd_soc and look at the impl_1 log"
}
open_run impl_1
report_timing_summary -file [file join $rpt timing_summary.rpt]
report_utilization    -file [file join $rpt utilization.rpt]
report_utilization -hierarchical -file [file join $rpt utilization_hier.rpt]
set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]

write_hw_platform -fixed -include_bit -force -file [file join $root hw simd_soc.xsa]

puts "=================================================="
puts " SoC built at FCLK_CLK0 = $FCLK_MHZ MHz"
puts " Worst setup slack (WNS): $wns ns   ([expr {$wns >= 0 ? "MET" : "FAILED"}])"
puts " Hardware for Vitis : [file join $root hw simd_soc.xsa]"
puts " Block design script: [file join $root hw simd_soc_bd.tcl]"
puts " Reports            : $rpt"
puts "=================================================="
