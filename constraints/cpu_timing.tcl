# The 292.5° MMCM output leads the 100 MHz sample edge by 1.875 ns.
# The ODDR forwards a 30 ns clock with its first rise on source edge 5.
create_generated_clock -name cpu_bus -source [get_pins clocks/cpu_clock_out/C] -edges {5 8 11} [get_ports cpu_clk]
# Enhanced Am486DX data sheet t6, t8a, t10, t14–t17 and t20–t23.
# Bound input flight with the carrier stress estimates. Keep 2 ns of output skew.
set cpu_clock [get_clocks cpu_bus]
set wb_clock [get_clocks -of_objects [get_pins clocks/wb_clock_buffer/O]]
set cpu_data [get_ports cpu_data*]
set cpu_control [get_ports {cpu_addr* cpu_be_n* cpu_ads_n cpu_mem cpu_dc cpu_write cpu_blast_n cpu_lock_n cpu_cache_n cpu_hlda cpu_hitm_n}]
set cpu_inputs [concat $cpu_control $cpu_data]
set cpu_reply [concat [get_ports {cpu_rdy_n cpu_brdy_n cpu_wb_wt}] $cpu_data]
set cpu_ken [get_ports cpu_ken_n]
set cpu_pin_update_ports {cpu_a20m_n cpu_hold cpu_eads_n cpu_inv}
for {set bit 4} {$bit <= 31} {incr bit} {
    lappend cpu_pin_update_ports [format {cpu_addr[%d]} $bit]
}
set cpu_pin_update [get_ports $cpu_pin_update_ports]
set bus_registers [all_registers -cells]

set_input_delay -clock $cpu_clock -max 17.000 $cpu_inputs
set_input_delay -clock $cpu_clock -min 1.500 $cpu_inputs
set_output_delay -clock $cpu_clock -max 7.000 [concat $cpu_reply $cpu_ken]
set_output_delay -clock $cpu_clock -min -5.000 [concat $cpu_reply $cpu_ken]
set_output_delay -clock $cpu_clock -max 7.000 $cpu_pin_update
set_output_delay -clock $cpu_clock -max 8.000 [get_ports cpu_hold]
set_output_delay -clock $cpu_clock -min -5.000 $cpu_pin_update

# Sample address and write data 31.875 ns after the CPU launch edge.
set_multicycle_path -setup -end 4 -from $cpu_inputs -to $bus_registers
set_multicycle_path -hold -end 2 -from $cpu_inputs -to $bus_registers

# Reply at phase 2, 8.125 ns before the next CPU edge.
set_multicycle_path -setup -start 1 -from $wb_clock -to $cpu_reply
set_multicycle_path -hold -start 1 -from $wb_clock -to $cpu_reply
# Update snoop pins, A20M# and registered KEN# at phase 1.
set_multicycle_path -setup -start 2 -from $wb_clock -to [concat $cpu_pin_update $cpu_ken]
set_multicycle_path -hold -start 2 -from $wb_clock -to [concat $cpu_pin_update $cpu_ken]

# Only the first of every two 200 MHz rising edges can select CPU pins.
set command_out [get_cells -hier -filter {REF_NAME == ODDR && NAME =~ *command_out*}]
set_multicycle_path -setup -end 7 -from $cpu_control -to $command_out
set_multicycle_path -hold -end 5 -from $cpu_control -to $command_out

# ACT controls only apply to slot zero at the next 100 MHz edge.
# The intervening 200 MHz edge always selects slots 2 and 3.
set act_controls [get_nets -hier -filter {NAME =~ */memory/activate || NAME =~ */memory/act_slot}]
set_multicycle_path -setup -end 2 -from $wb_clock -through $act_controls -to $command_out
set_multicycle_path -hold -end 1 -from $wb_clock -through $act_controls -to $command_out
