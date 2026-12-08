set project_dir [file normalize [file join [file dirname [info script]] ..]]
set rtl [lassign $argv wb_mhz cpu_div allow_overclock uberddr3_dir ram_cache]
source [file join $project_dir tools clock_config.tcl]
lassign [dict get {none {0 1 0} line {2 1 0} wt {1024 1 0} combine {1024 1 1} assoc {16384 2 1}} $ram_cache] cache_lines cache_ways combine_writes
lappend clock_generics RAM_CACHE_LINES=$cache_lines RAM_CACHE_WAYS=$cache_ways RAM_COMBINE_WRITES=$combine_writes

foreach file $rtl {
    read_verilog -sv $file
}
foreach file {ddr3_top.v ddr3_controller.v ddr3_phy.v} {
    read_verilog [file join $uberddr3_dir rtl $file]
}
read_xdc [file join $project_dir constraints pins.xdc]
read_xdc [file join $project_dir constraints ddr3_pins.xdc]
read_xdc [file join $project_dir constraints hdmi_pins_pico.xdc]
read_xdc [file join $project_dir constraints pico_link.xdc]

set_param general.maxThreads 1
synth_design -top qmtech_486 -part xc7k325tffg676-1 -generic $clock_generics
reset_param general.maxThreads
set_false_path -from [get_ports {pico_data[*]}]
set_false_path -to [get_ports {pico_sck pico_cs_n pico_data[*]}]
set cpu_clock_source [get_pins clocks/cpu_clock_out/C]
create_generated_clock -name cpu_bus -source $cpu_clock_source -edges $cpu_edges [get_ports cpu_clk]
source [file join $project_dir constraints cpu_timing.tcl]
source [file join $project_dir constraints cpu_placement.tcl]
source [file join $project_dir rtl audio sc55 sc55_timing.tcl]
sc55_timing video.synth/sc55_synth
create_clock -name audio_sample -period 20833.333 [get_pins -hier -filter {NAME =~ */audio_clock_q_reg/Q}]
set pixel_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */pixel_buffer/O}]]
set opl_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */opl_buffer/O}]]
set wb_clock [get_clocks -of_objects $cpu_clock_source]
set_clock_groups -asynchronous -group [get_clocks audio_sample] -group $pixel_clock
# The config and row buses stay stable across a full CDC handshake.
# Bound their routing time independently of the unrelated clock edges.
set_max_delay -datapath_only $wb_period -from $wb_clock -to $pixel_clock
set_max_delay -datapath_only $wb_period -from $pixel_clock -to $wb_clock
set_max_delay -datapath_only $wb_period -from $wb_clock -to $opl_clock
set_max_delay -datapath_only $wb_period -from $opl_clock -to $wb_clock
set_max_delay -datapath_only [get_property PERIOD $pixel_clock] -from $opl_clock -to $pixel_clock
opt_design
place_design -directive WLDrivenBlockPlacement
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
if {[llength [get_timing_paths -quiet -delay_type max -slack_lesser_than 0 -max_paths 1]] != 0} {
    phys_opt_design -directive AggressiveExplore
}
report_timing_summary -file timing.rpt
report_utilization -file utilization.rpt
foreach check {max min} {
    if {[llength [get_timing_paths -quiet -delay_type $check -slack_lesser_than 0 -max_paths 1]] != 0} {
        error "The routed design failed $check timing. See timing.rpt."
    }
}
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# The carrier pull-up holds Pico CS# inactive during bring-up.
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLNONE [current_design]
write_bitstream -force qmtech_486.bit
