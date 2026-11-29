// Exposes the GP4 voice filter function for the reference comparison.
module sc55_gp4_filter_tb (
    input  wire [31:0] band_in, low_in,
    input  wire [19:0] sample,
    input  wire [7:0]  coarse,
    input  wire [6:0]  fine, resonance,
    input  wire        select_highpass,
    output wire [31:0] band, low,
    output wire [19:0] out
);
    import sc55_gp_math::*;
    gp4_filter_t result;
    assign result = gp4_filter(band_in, low_in, sample, coarse, fine, resonance, select_highpass);
    assign {band, low, out} = result;
endmodule
