# Writes qmtech_486.bit from the routed checkpoint of tools/build.tcl, so
# configuration options change without a new implementation run.
open_checkpoint routed.dcp
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# The carrier pull-up holds Pico CS# inactive during bring-up.
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLNONE [current_design]
# The core board's S25FL256L connects all four data lines to D00-D03. After
# the header the FPGA reads the flash four bits at a time at a nominal
# 50 MHz from its internal oscillator, which loads the compressed image in
# well under a second. Quad reads need the flash's QE bit, which QMTECH sets
# at the factory; openFPGALoader cannot set it on this flash.
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 50 [current_design]
write_bitstream -force qmtech_486.bit
