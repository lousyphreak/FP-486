set project_dir [file normalize [file join [file dirname [info script]] ..]]
set rtl [lassign $argv wb_mhz cpu_div allow_overclock uberddr3_dir ram_cache]
source [file join $project_dir tools clock_config.tcl]
lassign [dict get {none {0 1 0} line {2 1 0} wt {1024 1 0} combine {1024 1 1} assoc {16384 2 1}} $ram_cache] cache_lines cache_ways combine_writes
lappend clock_generics RAM_CACHE_LINES=$cache_lines RAM_CACHE_WAYS=$cache_ways RAM_COMBINE_WRITES=$combine_writes

foreach file $rtl {
    if {[file extension $file] eq ".v"} {
        read_verilog $file
    } else {
        read_verilog -sv $file
    }
}
foreach file {ddr3_top.v ddr3_controller.v ddr3_phy.v} {
    read_verilog [file join $uberddr3_dir rtl $file]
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

# The last completed checkpoints guide this run. A missing or unreadable
# reference, such as in a fresh checkout or after a Vivado update, runs the
# full flow.
file mkdir reference
foreach checkpoint {synth.dcp routed.dcp} {
    if {[file exists $checkpoint]} {
        file rename -force $checkpoint reference/$checkpoint
    }
}
set synth_args {}
if {[file exists reference/synth.dcp]} {
    if {[catch {read_checkpoint -incremental reference/synth.dcp} message]} {
        puts "Incremental synthesis unavailable: $message"
    } else {
        set synth_args {-incremental_mode default}
    }
}
synth_design -top qmtech_486 -part xc7k325tffg676-1 -generic $clock_generics {*}$synth_args
write_checkpoint -force synth.dcp
reset_param general.maxThreads
set_false_path -from [get_ports {pico_data[*]}]
set_false_path -to [get_ports {pico_sck pico_cs_n pico_data[*]}]
# The flash loader paces the flash in fabric logic: each signal holds for at
# least a full wb_clk period around the SCK edges it serves.
set_false_path -from [get_ports flash_miso]
set_false_path -to [get_ports {flash_cs_n flash_mosi}]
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
# The Pico link is the only logic on the 200 MHz reference clock. It hands
# buffers to and from the fabric with toggles synchronized in two registers,
# and the data that goes with a toggle holds until the next one. Bound each
# crossing by one period of the receiving clock.
set ref_clock [get_clocks -of_objects [get_pins clocks/generate_ref_clock.ref_clock_buffer/O]]
set_max_delay -datapath_only $wb_period -from $ref_clock -to $wb_clock
set_max_delay -datapath_only [get_property PERIOD $ref_clock] -from $wb_clock -to $ref_clock
opt_design
write_checkpoint -force opt.dcp

proc timing_met {} {
    foreach check {max min} {
        if {[llength [get_timing_paths -quiet -delay_type $check -slack_lesser_than 0 -max_paths 1]] != 0} {
            return 0
        }
    }
    return 1
}
# The default directives close timing in one pass while the design keeps its
# margin. The exploring directives take about twice as long and run only
# when the default pass misses.
proc place_and_route {effort} {
    if {$effort eq "default"} {
        place_design
        phys_opt_design
        route_design
    } else {
        place_design -directive WLDrivenBlockPlacement
        phys_opt_design -directive AggressiveExplore
        route_design -directive Explore
    }
    if {[llength [get_timing_paths -quiet -delay_type max -slack_lesser_than 0 -max_paths 1]] != 0} {
        phys_opt_design -directive AggressiveExplore
    }
}

# Incremental place and route reuses the previous routed design where the
# netlist matches. Vivado falls back to the full algorithms when the reuse
# would be low; if the result misses timing, the exploring flow runs from
# the optimized netlist.
set incremental 0
if {[file exists reference/routed.dcp]} {
    if {[catch {read_checkpoint -auto_incremental -directive TimingClosure reference/routed.dcp} message]} {
        puts "Incremental implementation unavailable: $message"
    } else {
        set incremental 1
    }
}
place_and_route default
if {![timing_met]} {
    puts "The default pass missed timing, running the exploring flow."
    close_design
    open_checkpoint opt.dcp
    place_and_route explore
}
report_timing_summary -file timing.rpt
report_utilization -file utilization.rpt
if {$incremental} {
    report_incremental_reuse -file incremental_reuse.rpt
}
if {![timing_met]} {
    error "The routed design failed timing. See timing.rpt."
}
write_checkpoint -force routed.dcp
file delete -force opt.dcp
