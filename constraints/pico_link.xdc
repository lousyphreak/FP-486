# FP-486 carrier. D0 is shared with the Pico's frame-ready indication.
set_property -dict {PACKAGE_PIN B12 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW FAST DRIVE 8} [get_ports {pico_data[0]}]
set_property -dict {PACKAGE_PIN B11 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW FAST DRIVE 8} [get_ports {pico_data[1]}]
set_property -dict {PACKAGE_PIN E10 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW FAST DRIVE 8} [get_ports {pico_data[2]}]
set_property -dict {PACKAGE_PIN D10 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW FAST DRIVE 8} [get_ports {pico_data[3]}]
set_property -dict {PACKAGE_PIN A10 IOSTANDARD LVCMOS33 SLEW FAST DRIVE 8} [get_ports pico_sck]
set_property -dict {PACKAGE_PIN B10 IOSTANDARD LVCMOS33 SLEW FAST DRIVE 8} [get_ports pico_cs_n]
