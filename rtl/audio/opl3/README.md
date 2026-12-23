# OPL3 FPGA

This directory contains the synthesizer, timers and support RTL from Greg Taylor's
[opl3_fpga](https://github.com/gtaylormb/opl3_fpga/tree/491a4dc9bb25c33e0183caaf683102b9ce273bc1).
The FPGA build uses the lookup tables embedded in the RTL.

The local package selects the board's OPL clock, 16-bit stereo output and
the sample synchronizer to the Wishbone clock. `sbpro_fm.sv` makes the sample tick at the
YMF262's rate, which replaces upstream's `clk_div.sv`. The timers use elapsed time, with the
host port paced by the Wishbone slave in `rtl/io/sbpro_fm.sv`.
The timer IRQ-reset write clears the overflow flags and leaves the start
and mask bits intact.

The upstream copyright notices and license texts are included here.
