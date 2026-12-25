module g3d_fp_tb (
    input  wire clk,
    input  wire [31:0] a, b,
    input  wire signed [35:0] v,
    input  wire [4:0] frac,
    input  wire [7:0] e,
    input  wire [1:0] op,
    output wire [31:0] mul, add, i2f, rcp, sfu,
    output wire [35:0] fix
);
    g3d_fmul u0 (.clk, .zero(1'b0), .a, .b, .q(mul));
    g3d_fadd u1 (.clk, .a, .b, .q(add));
    g3d_i2f u2 (.clk, .v, .frac, .q(i2f));
    g3d_f2fix u3 (.clk, .a, .e, .q(fix));
    g3d_rcp u4 (.clk, .a, .q(rcp));
    g3d_sfu u5 (.clk, .op, .a, .q(sfu));
endmodule
