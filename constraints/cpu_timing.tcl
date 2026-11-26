# Enhanced Am486DX data sheet t6, t8a, t10, t14–t17 and t22–t23.
# Include 2 ns of board allowance for input flight and output skew.
set cpu_clock [get_clocks cpu_bus]
set wb_clock [get_clocks -of_objects $cpu_clock_source]
set cpu_data [get_ports cpu_data*]
set cpu_control [get_ports {cpu_addr* cpu_be_n* cpu_ads_n cpu_mem cpu_dc cpu_write cpu_blast_n cpu_lock_n cpu_cache_n cpu_hlda cpu_hitm_n}]
set cpu_inputs [concat $cpu_control $cpu_data]
set cpu_reply [concat [get_ports {cpu_rdy_n cpu_brdy_n cpu_wb_wt}] $cpu_data]
set cpu_ken [get_ports cpu_ken_n]
set cpu_pin_update_ports {cpu_flush_n cpu_hold cpu_eads_n cpu_inv}
for {set bit 4} {$bit <= 31} {incr bit} {
    lappend cpu_pin_update_ports [format {cpu_addr[%d]} $bit]
}
if {$staged_input} {
    # INTR and FLUSH# both update on the reply launch edge.
    lappend cpu_pin_update_ports cpu_intr
}
set cpu_pin_update [get_ports $cpu_pin_update_ports]
set bus_registers [all_registers -cells]

set_input_delay -clock $cpu_clock -max 16.000 $cpu_inputs
set_input_delay -clock $cpu_clock -min 3.000 $cpu_inputs
set_output_delay -clock $cpu_clock -max 7.000 [concat $cpu_reply $cpu_ken]
set_output_delay -clock $cpu_clock -min -5.000 [concat $cpu_reply $cpu_ken]
set_output_delay -clock $cpu_clock -max 7.000 $cpu_pin_update
set_output_delay -clock $cpu_clock -max 8.000 [get_ports cpu_hold]
set_output_delay -clock $cpu_clock -min -5.000 $cpu_pin_update

foreach {pins steps} [list $cpu_control $address_steps $cpu_data $write_steps] {
    set_multicycle_path -setup -end $steps -from $pins -to $bus_registers
    set_multicycle_path -hold -end [expr {min($steps, $cpu_div) - 1}] -from $pins -to $bus_registers
}

# Replies launch at REPLY_PHASE and hold until the fabric edge after the
# address/BLAST sample. Even a shifted CPU clock gets one full fabric tick
# after the first fabric edge on or after acceptance before a reply changes.
set_multicycle_path -setup -start $reply_steps -from $wb_clock -to $cpu_reply
set_multicycle_path -hold -start $reply_steps -from $wb_clock -to $cpu_reply
# Snoop pins, FLUSH# and registered KEN# change on the pin-update phase.
set post_sample_steps [expr {$cpu_div - 1}]
set_multicycle_path -setup -start $post_sample_steps -from $wb_clock -to $cpu_pin_update
set_multicycle_path -hold -start $post_sample_steps -from $wb_clock -to $cpu_pin_update
if {$fast_ken} {
    # The registered KEN# changes one fabric tick after the CPU edge and
    # must settle before the next edge. Its previous value holds across the edge.
    set_multicycle_path -setup -start $post_sample_steps -from $wb_clock -to $cpu_ken
    set_multicycle_path -hold -start $post_sample_steps -from $wb_clock -to $cpu_ken
} else {
    set_multicycle_path -setup -end $ken_cycles -from $cpu_control -to $cpu_ken
    set_multicycle_path -hold -end [expr {$ken_cycles - 1}] -from $cpu_control -to $cpu_ken
}
