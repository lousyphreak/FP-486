set root [file normalize [file join [file dirname [info script]] ..]]
lassign [dict get {200 {20 5} 225 {18 4} 240 {24 5}} [lindex $argv 0]] pll_mult pll_div
set_param general.maxThreads 24
read_verilog -sv [list $root/rtl/debug/pico_link_bringup.sv $root/rtl/board/pico_link_phy.sv]
read_xdc $root/constraints/pico_link.xdc
synth_design -top pico_link_bringup -part xc7k325tffg676-1 -generic [list PLL_MULT=$pll_mult PLL_DIV=$pll_div]
set_property -dict {PACKAGE_PIN F22 IOSTANDARD LVCMOS33} [get_ports clk50]
create_clock -name clk50 -period 20 [get_ports clk50]
create_clock -name jtag_user1 -period 62.5 [get_pins status_jtag/DRCK]
create_clock -name jtag_user2 -period 62.5 [get_pins command_jtag/DRCK]
create_clock -name jtag_update -period 62.5 [get_pins command_jtag/UPDATE]
set_clock_groups -asynchronous -group [get_clocks -of_objects [get_pins clk_buffer/O]] \
    -group [get_clocks {jtag_user1 jtag_user2 jtag_update}]
set_false_path -from [get_ports {pico_data[*]}]
set_false_path -to [get_ports {pico_sck pico_cs_n pico_data[*]}]
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -file timing.rpt
if {[llength [get_timing_paths -quiet -slack_lesser_than 0 -max_paths 1]]} {
    error "Link bring-up bitstream failed timing"
}
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLNONE [current_design]
write_bitstream -force pico_link_bringup.bit
