# Timing exceptions for a design that contains the sc55 module.
#
#   source rtl/audio/sc55/sc55_timing.tcl
#   sc55_timing path/to/sc55_instance
#
# Pass an empty instance path when sc55 is the top module.
proc sc55_timing {instance} {
    set prefix [expr {$instance eq "" ? "" : "$instance/"}]

    # Each CPU core changes its registers only on its clock enable. The sc55
    # module asserts the H8 enable at most once every four fabric clocks and
    # the sub-CPU enable at most once every sixteen. The H8 records a bus
    # response on any clock in bus_response and bus_reply, so those paths stay
    # single-cycle.
    foreach core [list ${prefix}h8 ${prefix}subcpu/cpu] {
        set cells [get_cells -hier -filter "IS_SEQUENTIAL && NAME =~ $core/* && NAME !~ $core/bus_response* && NAME !~ $core/bus_reply*"]
        if {[llength $cells] == 0} { error "sc55_timing: no registers under $core" }
        set_multicycle_path -setup 4 -from $cells -to $cells
        set_multicycle_path -hold 3 -from $cells -to $cells
    }

    # The GP reset lasts at least the 32,768-clock SRAM clear. The GP then
    # spends 16,384 clocks clearing its delay memory, and nothing writes its
    # voice registers until it is idle. Applying or releasing their reset a
    # clock later leaves every value unchanged.
    set reset [get_cells -hier -filter "NAME =~ ${prefix}gp_reset_reg*"]
    set voices [get_cells -hier -filter "IS_SEQUENTIAL && (NAME =~ ${prefix}gp/voice_a_reg* || NAME =~ ${prefix}gp/voice_b_reg* || NAME =~ ${prefix}gp/filter_high_reg*)"]
    if {[llength $reset] == 0 || [llength $voices] == 0} { error "sc55_timing: no GP reset or voice registers under $instance" }
    set_multicycle_path -setup 2 -from $reset -to $voices
    set_multicycle_path -hold 1 -from $reset -to $voices
}
