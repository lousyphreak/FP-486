# Out-of-context implementation of the ViRGE/DX core on the board's
# XC7K325T at 100 MHz (the Wishbone clock) and 154 MHz (HDMI pixels at 1920x1200).
#
#   vivado -mode batch -source virge_ooc.tcl -tclargs <virge dir> <rtl files...>
#
# Reports land in the current directory: timing.rpt, utilization.rpt,
# paths.rpt. The run fails if the routed design misses 100 MHz.

set dir [lindex $argv 0]
set files {}
foreach f [lrange $argv 1 end] { lappend files [file join $dir $f] }

read_verilog -sv $files
synth_design -top virge -part xc7k325tffg676-1 -mode out_of_context -flatten_hierarchy rebuilt
create_clock -period 10.000 -name clk [get_ports clk]
# The HDMI pixel clock at 1920x1200. The two domains meet only in the
# synchronisers and handshakes of display_sync.sv.
create_clock -period 6.493 -name pixel_clk [get_ports pixel_clk]
set_clock_groups -asynchronous -group clk -group pixel_clk
report_utilization -file utilization_synth.rpt
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -max_paths 20 -file timing.rpt
report_timing -max_paths 20 -nworst 1 -file paths.rpt
report_utilization -hierarchical -file utilization.rpt
report_utilization -file utilization_flat.rpt

set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
puts "VIRGE OOC: WNS $wns ns, WHS $whs ns"
if {$wns < 0 || $whs < 0} {
    puts "VIRGE OOC: timing not met"
    exit 1
}
