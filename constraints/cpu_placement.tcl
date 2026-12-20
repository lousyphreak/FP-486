# Keep the 486 bus bridge, the RAM arbiter and decode, and the cache tag
# RAMs in the left-middle clock regions, between the CPU pin banks (12-16)
# and the cache data RAMs. A cache hit has one fabric clock from the tag
# RAM to the bridge's reply registers. The pin side has two clocks.
create_pblock cpu_path
# In the ViRGE build the memory decode keeps no register of its own and
# synthesis merges it into its neighbours, so it may not exist as a cell.
add_cells_to_pblock cpu_path [get_cells bridge]
add_cells_to_pblock cpu_path [get_cells ram_access]
set memory_bus [get_cells -quiet memory_bus]
if {[llength $memory_bus] != 0} {
    add_cells_to_pblock cpu_path $memory_bus
}
set cache_tags [get_cells -quiet -hier -filter {NAME =~ ram/cache/ways[*].cache_tags_reg*}]
if {[llength $cache_tags] != 0} {
    add_cells_to_pblock cpu_path $cache_tags
}
resize_pblock cpu_path -add {SLICE_X0Y50:SLICE_X79Y149 RAMB36_X0Y10:RAMB36_X2Y29 RAMB18_X0Y20:RAMB18_X2Y59}

set_property IOB TRUE [get_ports {cpu_data[*] cpu_rdy_n cpu_brdy_n cpu_wb_wt}]
