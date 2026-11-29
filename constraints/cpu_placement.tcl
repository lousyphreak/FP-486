# Keep the 486 bus bridge, the RAM arbiter and decode, and the cache tag
# RAMs in the left-middle clock regions, between the CPU pin banks (12-16)
# and the cache data RAMs. A cache hit has one fabric clock from the tag
# RAM to the bridge's reply registers. The pin side has two clocks.
create_pblock cpu_path
add_cells_to_pblock cpu_path [get_cells {bridge ram_access memory_bus}]
set cache_tags [get_cells -quiet -hier -filter {NAME =~ ram/generate_ram.cached.cache/ways[*].cache_tags_reg*}]
if {[llength $cache_tags] != 0} {
    add_cells_to_pblock cpu_path $cache_tags
}
resize_pblock cpu_path -add {SLICE_X0Y50:SLICE_X79Y149 RAMB36_X0Y10:RAMB36_X2Y29 RAMB18_X0Y20:RAMB18_X2Y59}
