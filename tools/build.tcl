set project_dir [file normalize [file join [file dirname [info script]] ..]]
set rtl [lassign $argv video sc55 mt32 virge_3d virge_fifo g3d voodoo voodoo_tmus]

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
if {$g3d} { lappend core_options -verilog_define G3D }
if {$voodoo} { lappend core_options -verilog_define VOODOO }
if {$voodoo_tmus == 2} { lappend core_options -verilog_define VOODOO_TWO_TMUS }
if {$g3d || $voodoo} { lappend core_options -verilog_define G3D_CORE }
synth_design -top qmtech_486 -part xc7k325tffg676-1 -generic VIRGE=[expr {$video eq "virge"}] -generic VIRGE_FIFO=$virge_fifo {*}$core_options
reset_param general.maxThreads
set_false_path -from [get_ports {pico_data[*]}]
set_false_path -to [get_ports {pico_sck pico_cs_n pico_data[*]}]
# The flash loader paces the flash in fabric logic: each signal holds for at
# least a full wb_clk period around the SCK edges it serves.
set_false_path -from [get_ports flash_miso]
set_false_path -to [get_ports {flash_cs_n flash_mosi}]
source [file join $project_dir constraints cpu_timing.tcl]
source [file join $project_dir constraints cpu_placement.tcl]
# 48 kHz. Vivado keeps periods in single precision, which holds 20833.334
# to within a picosecond but not 20833.333.
create_clock -name audio_sample -period 20833.334 [get_pins -hier -filter {NAME =~ */audio_clock_q_reg/Q}]
# The serial clock of 1920x1200 is faster than BUFIO's 1.408 ns rating. It works
# on this board up to 770 MHz, so accept it up to there. No paths are timed with
# this clock, only that rating, so declaring it at the rating hides nothing else.
set serial_pin [get_pins hdmi_output/clocks/mmcm/CLKOUT0]
set serial_period [get_property PERIOD [get_clocks -of_objects $serial_pin]]
if {$serial_period < 1.298} {
    error "The serial clock period of $serial_period ns is shorter than what was tested (1.299 ns)"
}
# Vivado warns that this replaces the clock it derived.
set_msg_config -id {Constraints 18-1056} -string {{serial_clock}} -suppress
set_msg_config -id {Timing 38-3} -string {{hdmi_output/clocks/mmcm/CLKOUT0}} -suppress
create_clock -name serial_clock -period 1.409 $serial_pin
set pixel_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */pixel_buffer/O}]]
set opl_clock [get_clocks -of_objects [get_pins -hier -filter {NAME =~ */opl_buffer/O}]]
# The samples change half a period before the clock edge that takes them.
set_clock_groups -asynchronous -group [get_clocks audio_sample]
set_false_path -to [get_pins {hdmi_output/clocks/pixel_reset_sync_reg[*]/PRE hdmi_output/clocks/locked_sync_reg[0]/D}]
# The config and row buses stay stable across a full CDC handshake.
# Bound their routing time independently of the unrelated clock edges.
set wb_period [get_property PERIOD $wb_clock]
set_max_delay -datapath_only $wb_period -from $wb_clock -to $pixel_clock
set_max_delay -datapath_only $wb_period -from $pixel_clock -to $wb_clock
set_max_delay -datapath_only $wb_period -from $wb_clock -to $opl_clock
set_max_delay -datapath_only $wb_period -from $opl_clock -to $wb_clock
# The Pico link is the only logic on the 200 MHz reference clock. It hands
# buffers to and from the fabric with toggles synchronized in two registers,
# and the data that goes with a toggle holds until the next one. Bound each
# crossing by one period of the receiving clock.
set ref_clock [get_clocks -of_objects [get_pins clocks/ref_clock_buffer/O]]
set_max_delay -datapath_only $wb_period -from $ref_clock -to $wb_clock
set_max_delay -datapath_only [get_property PERIOD $ref_clock] -from $wb_clock -to $ref_clock
if {$g3d || $voodoo} {
    # The counters' JTAG register (rtl/debug/g3d_counters_jtag.sv)
    create_clock -name counters_shift -period 62.5 [get_pins -hier -filter {NAME =~ *counters/jtag/DRCK}]
    create_clock -name counters_update -period 62.5 [get_pins -hier -filter {NAME =~ *counters/jtag/UPDATE}]
    set_clock_groups -asynchronous -group [get_clocks {counters_shift counters_update}]
}
# ONE PASS ONLY. DO NOT ADD RETRIES, whatever a build misses:
#   - no phys_opt_design, place_design or route_design after route_design
#   - no loops over directives, seeds or strategies, no second attempt
# They run for hours and hide the cause. The first pass has to work. If it
# does not, the build stops with timing.rpt: find the slowest paths there and
# change the design. (The project's owner has asked for this twice.)
proc check_timing {step checks} {
    foreach check $checks {
        if {[llength [get_timing_paths -quiet -delay_type $check -slack_lesser_than 0 -max_paths 1]]} {
            report_timing_summary -max_paths 20 -file timing.rpt
            report_utilization -file utilization.rpt
            error "The design is short of time after $step. See timing.rpt and change the design; do not add another pass."
        }
    }
}
opt_design
place_design
# Part of the one pass, a few minutes: the default directive left the CPU's
# cache hit path just short of 10 ns.
phys_opt_design -directive AggressiveExplore
# The router tries for a long time on a design that is short of time already.
# Hold is its own job.
check_timing placement max
route_design
check_timing routing {max min}
report_timing_summary -file timing.rpt
report_utilization -file utilization.rpt
write_checkpoint -force routed.dcp
