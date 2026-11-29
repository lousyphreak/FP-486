# Multicycle paths of the SC-55 CPU cores, for a design that contains the
# sc55 module. Each core changes its registers only on its clock enable. The
# sc55 module asserts the H8 enable at most once every four fabric clocks and
# the sub-CPU enable at most once every sixteen. The H8 records a bus response
# on any clock in bus_response and bus_reply, so those paths stay single-cycle.
#
#   source rtl/audio/sc55/sc55_timing.tcl
#   sc55_cpu_multicycle path/to/sc55_instance
#
# Pass an empty instance path when sc55 is the top module.
proc sc55_cpu_multicycle {instance} {
    set prefix [expr {$instance eq "" ? "" : "$instance/"}]
    foreach core [list ${prefix}h8 ${prefix}subcpu/cpu] {
        set cells [get_cells -hier -filter "IS_SEQUENTIAL && NAME =~ $core/* && NAME !~ $core/bus_response* && NAME !~ $core/bus_reply*"]
        if {[llength $cells] == 0} { error "sc55_cpu_multicycle: no registers under $core" }
        set_multicycle_path -setup 4 -from $cells -to $cells
        set_multicycle_path -hold 3 -from $cells -to $cells
    }
}
