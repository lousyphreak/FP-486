// SPDX-License-Identifier: GPL-2.0-or-later
//
// Rate generator for clock enables: over CLOCK_HZ enabled clocks, tick is
// high on RATE_0 (or with select high RATE_1) of them, evenly spread. The
// phase counts in units of the rates' greatest common divisor, so it is only
// as wide as the ratio needs. tick is combinational and ignores enable.
module synth_rate #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int RATE_0 = 1,
    parameter int RATE_1 = RATE_0
) (
    input  wire clk, reset, enable, select,
    output wire tick
);
    function automatic int divisor(input int a, b);
        while (b != 0) {a, b} = {b, a % b};
        return a;
    endfunction
    localparam int UNIT = divisor(divisor(CLOCK_HZ, RATE_0), RATE_1);
    localparam int MODULUS = CLOCK_HZ / UNIT;
    localparam int BITS = $clog2(MODULUS + 1);
    if (RATE_0 > CLOCK_HZ || RATE_1 > CLOCK_HZ)
        $error("synth_rate: a rate must not exceed CLOCK_HZ");

    logic [BITS-1:0] phase;
    wire [BITS:0] next_phase = {1'b0, phase} + (select ? (BITS+1)'(RATE_1 / UNIT) : (BITS+1)'(RATE_0 / UNIT));
    assign tick = next_phase >= (BITS+1)'(MODULUS);
    always_ff @(posedge clk) begin
        if (reset) phase <= '0;
        else if (enable) phase <= BITS'(tick ? next_phase - (BITS+1)'(MODULUS) : next_phase);
    end
endmodule
