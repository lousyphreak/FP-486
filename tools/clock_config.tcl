# 83 and 133 are shorthand for the corresponding repeating DDR clock rates.
switch -- $wb_mhz {
    83 - 83.3 - 83.33 - 83.333 {set wb_mhz [expr {250.0 / 3}]}
    133 - 133.3 - 133.33 - 133.333 {set wb_mhz [expr {400.0 / 3}]}
}
if {![string is double -strict $wb_mhz] || $wb_mhz < 250.0 / 3 || $wb_mhz > 400.0 / 3} {
    error "WB_MHZ must be between 83 1/3 and 133 1/3"
}
if {![string is integer -strict $cpu_div] || $cpu_div < 3 || $cpu_div > 16} {
    error "CPU_DIV must be between 3 and 16"
}

# Kintex-7 -1 MMCM VCO range is 600–1200 MHz. An integer output divider
# keeps the fabric clock symmetrical. Select the closest rate at or below the request.
set divider_step 4
set clock_input_mhz 200.0
set max_input_div [expr {int($clock_input_mhz / 10)}]
set actual_wb 50.0
set input_div 1
set feedback_eighths 160
set output_div 10
if {$wb_mhz > 50} {
    for {set divided_by 1} {$divided_by <= $max_input_div} {incr divided_by} {
        for {set feedback 16} {$feedback <= 512} {incr feedback} {
            set vco [expr {$clock_input_mhz * $feedback / (8 * $divided_by)}]
            if {$vco < 600 || $vco > 1200} {continue}
            # UberDDR3 uses a 4:1 ratio between DDR3 and Wishbone clocks.
            set divided_out [expr {$divider_step * int(ceil($vco / ($wb_mhz * $divider_step) - 1e-9))}]
            set rate [expr {$vco / $divided_out}]
            if {$rate <= $actual_wb + 1e-9} {continue}
            set actual_wb $rate
            set input_div $divided_by
            set feedback_eighths $feedback
            set output_div $divided_out
        }
    }
}
set wb_hz [expr {round($actual_wb * 1e6)}]
set wb_period [expr {1000.0 / $actual_wb}]
set ddr3_period_ps [expr {int(floor($wb_period * 250.0 + 1e-8))}]
set cpu_period [expr {$cpu_div * $wb_period}]
if {$cpu_period < 25 - 1e-8 || $cpu_period > 125 + 1e-8} {
    error "The selected CPU clock must have a 25–125 ns period"
}
if {$cpu_period < 30 - 1e-8 && $allow_overclock ne "1"} {
    error "CPU clock exceeds 33 1/3 MHz. Set ALLOW_OVERCLOCK=1 to build it."
}

# Use the next CPU edge to capture address, control and BLAST#. A half-tick
# shift moves the fabric capture later for the shortest CPU periods.
# At 120/40, capture pins at the CPU edge and run the bridge from
# the captured values one Wishbone tick later.
set staged_input [expr {$wb_hz == 120000000 && $cpu_div == 3}]
set half_shift [expr {$cpu_period < 29.0 && !$staged_input}]
set address_steps [expr {$cpu_div + $half_shift}]
set write_steps [expr {int(ceil(28.0 / $wb_period + 0.5 * $half_shift - 1e-9))}]
set reply_steps [expr {$staged_input ? $cpu_div - 1 : int(ceil(20.0 / $wb_period + 0.5 * $half_shift - 1e-9))}]
set write_phase [expr {$write_steps % $cpu_div}]
set reply_phase [expr {($cpu_div + $half_shift - $reply_steps) % $cpu_div}]
if {$staged_input} {
    set write_phase 1
    set write_steps $cpu_div
}
set ken_cycles [expr {$cpu_period >= 40.0 ? 1 : 2}]
set fast_ken [expr {$ken_cycles == 2}]
set first_edge [expr {1 + $half_shift}]
set cpu_edges [list $first_edge [expr {$first_edge + $cpu_div}] [expr {$first_edge + 2 * $cpu_div}]]

set clock_generics [list WB_HZ=$wb_hz CPU_DIV=$cpu_div MMCM_INPUT_DIV=$input_div \
    MMCM_FEEDBACK_EIGHTHS=$feedback_eighths MMCM_OUTPUT_DIV=$output_div \
    REGISTER_CPU_INPUTS=$staged_input CPU_HALF_SHIFT=$half_shift WRITE_PHASE=$write_phase REPLY_PHASE=$reply_phase \
    FAST_KEN=$fast_ken KEN_EXTRA_CYCLE=[expr {$ken_cycles - 1}] DDR3_PERIOD_PS=$ddr3_period_ps]
puts [format "Wishbone %.6f MHz, CPU %.6f MHz, divider %d" $actual_wb [expr {$actual_wb/$cpu_div}] $cpu_div]
puts [format "DDR3 %.6f MHz" [expr {4 * $actual_wb}]]
puts [format "CPU phases in ns: address +%.3f, write +%.3f, reply -%.3f" \
    [expr {($address_steps - 0.5 * $half_shift) * $wb_period}] \
    [expr {($write_steps - 0.5 * $half_shift) * $wb_period}] \
    [expr {($reply_steps - 0.5 * $half_shift) * $wb_period}]]
