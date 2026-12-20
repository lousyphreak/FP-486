set project_dir [file normalize [file join [file dirname [info script]] ..]]
set rtl [lassign $argv video sc55 mt32 virge_3d]

foreach file $rtl {
    if {[file extension $file] eq ".v"} {
        read_verilog $file
    } else {
        read_verilog -sv $file
    }
}
read_xdc [file join $project_dir constraints pins.xdc]
read_xdc [file join $project_dir constraints ddr3_pins.xdc]
read_xdc [file join $project_dir constraints hdmi_pins_pico.xdc]
read_xdc [file join $project_dir constraints pico_link.xdc]

# Synthesis gets every thread, up to Vivado's limit of 32 on Linux.
# Implementation keeps the default: more threads made phys_opt_design slower.
set threads 8
catch {set threads [exec nproc]}
set_param general.maxThreads [expr {min($threads, 32)}]

source [file join $project_dir tools messages.tcl]
set core_options {}
if {!$sc55} { lappend core_options -verilog_define NO_SC55 }
if {!$mt32} { lappend core_options -verilog_define NO_MT32 }
if {!$sc55 && !$mt32} { lappend core_options -verilog_define NO_SYNTH }
if {!$virge_3d} { lappend core_options -verilog_define NO_VIRGE_3D }
synth_design -top qmtech_486 -part xc7k325tffg676-1 -generic VIRGE=[expr {$video eq "virge"}] {*}$core_options
reset_param general.maxThreads
set_false_path -from [get_ports {pico_data[*]}]
set_false_path -to [get_ports {pico_sck pico_cs_n pico_data[*]}]
# The flash loader paces the flash in fabric logic: each signal holds for at
# least a full wb_clk period around the SCK edges it serves.
set_false_path -from [get_ports flash_miso]
set_false_path -to [get_ports {flash_cs_n flash_mosi}]
source [file join $project_dir constraints cpu_timing.tcl]
source [file join $project_dir constraints cpu_placement.tcl]
if {$sc55} {
    source [file join $project_dir rtl audio sc55 sc55_timing.tcl]
    sc55_timing synth/sc55_synth
}
# 48 kHz. Vivado keeps periods in single precision, which holds 20833.334
# to within a picosecond but not 20833.333.
create_clock -name audio_sample -period 20833.334 [get_pins -hier -filter {NAME =~ */audio_clock_q_reg/Q}]
set pixel_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */pixel_buffer/O}]]
set opl_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */opl_buffer/O}]]
set_clock_groups -asynchronous -group [get_clocks audio_sample] -group $pixel_clock
# The config and row buses stay stable across a full CDC handshake.
# Bound their routing time independently of the unrelated clock edges.
set wb_period [get_property PERIOD $wb_clock]
set_max_delay -datapath_only $wb_period -from $wb_clock -to $pixel_clock
set_max_delay -datapath_only $wb_period -from $pixel_clock -to $wb_clock
set_max_delay -datapath_only $wb_period -from $wb_clock -to $opl_clock
set_max_delay -datapath_only $wb_period -from $opl_clock -to $wb_clock
set_max_delay -datapath_only [get_property PERIOD $pixel_clock] -from $opl_clock -to $pixel_clock
# The Pico link is the only logic on the 200 MHz reference clock. It hands
# buffers to and from the fabric with toggles synchronized in two registers,
# and the data that goes with a toggle holds until the next one. Bound each
# crossing by one period of the receiving clock.
set ref_clock [get_clocks -of_objects [get_pins clocks/ref_clock_buffer/O]]
set_max_delay -datapath_only $wb_period -from $ref_clock -to $wb_clock
set_max_delay -datapath_only [get_property PERIOD $ref_clock] -from $wb_clock -to $ref_clock
opt_design

place_design
phys_opt_design
route_design
report_timing_summary -file timing.rpt
report_utilization -file utilization.rpt
foreach check {max min} {
    if {[llength [get_timing_paths -quiet -delay_type $check -slack_lesser_than 0 -max_paths 1]]} {
        error "The routed design failed timing. See timing.rpt."
    }
}
write_checkpoint -force routed.dcp
