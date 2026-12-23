// Written by crt.py: the gains that crt_look.sv starts with, in 1/128.
package crt_pkg;
    // Index: {distance from the middle of the row in eighths, brightness}. Each has the gain for
    // the stripes of the other colours, then that for the own stripe. Dark rows are narrow lines
    // with gaps, bright rows nearly fill them.
    localparam logic [15:0] GAINS [32] = '{
        16'h81b0, 16'h81b1, 16'h82b1, 16'h82b1, 16'h82b2, 16'h82b2, 16'h82b2, 16'h82b2,
        16'h739c, 16'h76a0, 16'h78a3, 16'h7aa6, 16'h7ba8, 16'h7ca9, 16'h7dab, 16'h7eac,
        16'h5d7d, 16'h6385, 16'h688c, 16'h6c92, 16'h6f96, 16'h719a, 16'h749d, 16'h759f,
        16'h4a61, 16'h506a, 16'h5673, 16'h5b7a, 16'h6081, 16'h6487, 16'h678b, 16'h6a8f};
endpackage
