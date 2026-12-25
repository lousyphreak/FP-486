// Single precision arithmetic for the vertex engine and the setup unit. There
// are no denormals (they are zero), no infinities (results saturate) and no
// NaN, and results are truncated. All units take an operation every clock and
// never stall. sim/g3d_model.cpp has the same functions, bit for bit.

// a * b, 4 clocks; 0 with `zero`
module g3d_fmul (
    input  wire clk, zero,
    input  wire [31:0] a, b,
    output logic [31:0] q
);
    logic [23:0] ma, mb;
    (* use_dsp = "yes" *) logic [47:0] p2, p3;
    logic s1, s2, s3, z1, z2, z3;
    logic signed [9:0] e1, e2, e3;
    wire signed [9:0] e = e3 + 10'(p3[47]);
    always_ff @(posedge clk) begin
        {ma, mb} <= {1'b1, a[22:0], 1'b1, b[22:0]};
        s1 <= a[31] ^ b[31];
        z1 <= a[30:23] == 0 || b[30:23] == 0 || zero;
        e1 <= $signed({2'b0, a[30:23]}) + $signed({2'b0, b[30:23]}) - 10'sd127;
        p2 <= ma * mb;
        {s2, z2, e2} <= {s1, z1, e1};
        {p3, s3, z3, e3} <= {p2, s2, z2, e2};
        if (z3 || e <= 0) q <= {s3, 31'b0};
        else if (e >= 255) q <= {s3, 31'h7f7fffff};
        else q <= {s3, e[7:0], p3[47] ? p3[46:24] : p3[45:23]};
    end
endmodule

// a + b, 5 clocks
module g3d_fadd (
    input  wire clk,
    input  wire [31:0] a, b,
    output logic [31:0] q
);
    wire swap = a[30:0] < b[30:0];
    logic [31:0] x1, y1;
    logic [7:0] d1, e2, e3;
    logic [26:0] mx2, my2;
    logic [27:0] r3, n4;
    logic s2, s3, s4, sub2, zero4;
    logic signed [9:0] e4;
    logic [4:0] lz;
    always_comb begin
        lz = 5'd28;
        for (int i = 0; i < 28; i++) if (r3[i]) lz = 5'(27 - i);
    end
    always_ff @(posedge clk) begin
        {x1, y1} <= swap ? {b, a} : {a, b};
        d1 <= swap ? b[30:23] - a[30:23] : a[30:23] - b[30:23];
        mx2 <= x1[30:23] != 0 ? {1'b1, x1[22:0], 3'b0} : '0;
        my2 <= d1 > 8'd26 || y1[30:23] == 0 ? '0 : {1'b1, y1[22:0], 3'b0} >> d1[4:0];
        {e2, s2, sub2} <= {x1[30:23], x1[31], x1[31] ^ y1[31]};
        r3 <= sub2 ? {1'b0, mx2} - {1'b0, my2} : {1'b0, mx2} + {1'b0, my2};
        {e3, s3} <= {e2, s2};
        n4 <= r3 << lz;
        e4 <= $signed({2'b0, e3}) + 10'sd1 - $signed({5'b0, lz});
        zero4 <= r3 == 0;
        s4 <= s3;
        if (zero4 || e4 <= 0) q <= '0;
        else if (e4 >= 255) q <= {s4, 31'h7f7fffff};
        else q <= {s4, e4[7:0], n4[26:4]};
    end
endmodule

// v / 2^frac, 3 clocks
module g3d_i2f #(
    parameter int W = 36
) (
    input  wire clk,
    input  wire signed [W-1:0] v,
    input  wire [4:0] frac,
    output logic [31:0] q
);
    logic [W-1:0] m1, m2;
    logic s1, s2, zero2;
    logic [4:0] frac1;
    logic [5:0] lz;
    logic [7:0] e2;
    always_comb begin
        lz = '0;
        for (int i = 0; i < W; i++) if (m1[i]) lz = 6'(W - 1 - i);
    end
    wire [W+23:0] padded = {m2, 24'b0};
    always_ff @(posedge clk) begin
        m1 <= v[W-1] ? -v : v;
        {s1, frac1} <= {v[W-1], frac};
        m2 <= m1 << lz;
        zero2 <= m1 == 0;
        e2 <= 8'(126 + W) - 8'(lz) - 8'(frac1);
        s2 <= s1;
        q <= zero2 ? '0 : {s2, e2, padded[W+22 -: 23]};
    end
endmodule

// a * 2^(32 - (e - 127)) mod 2^36, 2 clocks. A negative one is the ones'
// complement of its magnitude. The top 26 bits of a value whose exponent is
// e at most are what the interpolators take; the 10 below are the fraction
// that long gradients need.
module g3d_f2fix (
    input  wire clk,
    input  wire [31:0] a,
    input  wire [7:0] e,
    output wire [35:0] q
);
    logic [23:0] m1;
    logic signed [9:0] sh1;
    logic s1, s2, zero1;
    logic [59:0] wide;
    logic [35:0] m2;
    assign wide = 60'(m1) << sh1[5:0];
    assign q = m2 ^ {36{s2}};
    always_ff @(posedge clk) begin
        m1 <= {1'b1, a[22:0]};
        s1 <= a[31];
        zero1 <= a[30:23] == 0;
        sh1 <= $signed({2'b0, a[30:23]}) - $signed({2'b0, e}) + 10'sd33;
        m2 <= zero1 || sh1 < 0 || sh1 > 59 ? '0 : wide[59:24];
        s2 <= s1;
    end
endmodule

// x * p + y * q, 6 clocks: four multipliers in a row, the lower 17 bits of
// x and y first
module g3d_dot #(
    parameter int W = 33,                  // 42 at most
    parameter int OW = 51
) (
    input  wire clk,
    input  wire signed [W-1:0] x, y,
    input  wire signed [17:0] p, q,
    output wire [OW-1:0] r
);
    localparam int H = W - 17;
    logic signed [17:0] xl1, yl1, yl2, p1, p2, p3, q1, q2, q3, q4;
    logic signed [H-1:0] xh1, xh2, xh3, yh1, yh2, yh3, yh4;
    (* use_dsp = "yes" *) logic signed [42:0] m0, m1, m2, m3;
    (* use_dsp = "yes" *) logic signed [47:0] s0, s1, s2, s3;
    logic [16:0] l5, l6;
    assign r = OW'({s3, l6});
    always_ff @(posedge clk) begin
        {xl1, yl1, yl2} <= {1'b0, x[16:0], 1'b0, y[16:0], yl1};
        {xh3, xh2, xh1} <= {xh2, xh1, x[W-1:17]};
        {yh4, yh3, yh2, yh1} <= {yh3, yh2, yh1, y[W-1:17]};
        {p3, p2, p1} <= {p2, p1, p};
        {q4, q3, q2, q1} <= {q3, q2, q1, q};
        m0 <= xl1 * p1;
        s0 <= 48'(m0);
        m1 <= yl2 * q2;
        s1 <= s0 + 48'(m1);
        m2 <= xh3 * p3;
        s2 <= (s1 >>> 17) + 48'(m2);
        m3 <= yh4 * q4;
        s3 <= s2 + 48'(m3);
        {l6, l5} <= {l5, s1[16:0]};
    end
endmodule

// n * v >> 16, 5 clocks: three multipliers in a row. For synthesis the slices
// are written out: Vivado 2026.2 infers them without the registers of v2 and v3
// when it optimizes across this module's borders, and says nothing.
module g3d_quotient (
    input  wire clk,
    input  wire signed [50:0] n,
    input  wire signed [24:0] v,
    output wire [59:0] r
);
    logic l4, l5;
    logic [16:0] h5;
`ifdef SYNTHESIS
    logic [16:0] c1;
    wire [47:0] s0, s1, s2, sum0, sum1;
    wire [29:0] v1, v2;
    g3d_mac17 #(.FIRST(1), .BREG(1)) p0 (.clk, .a(30'(v)), .b({1'b0, n[16:0]}), .sum(48'b0), .a_next(v1), .sum_next(sum0), .p(s0));
    g3d_mac17 #(.FIRST(0), .BREG(2)) p1 (.clk, .a(v1), .b({1'b0, n[33:17]}), .sum(sum0), .a_next(v2), .sum_next(sum1), .p(s1));
    g3d_mac17 #(.FIRST(0), .BREG(2)) p2 (.clk, .a(v2), .b({c1[16], c1}), .sum(sum1), .a_next(), .sum_next(), .p(s2));
    always_ff @(posedge clk) c1 <= n[50:34];
`else
    logic signed [17:0] a1, b1, b2;
    logic signed [16:0] c1, c2, c3;
    logic signed [24:0] v1, v2, v3;
    logic signed [42:0] m0, m1, m2;
    logic signed [47:0] s0, s1, s2;
    always_ff @(posedge clk) begin
        a1 <= {1'b0, n[16:0]};
        {b2, b1} <= {b1, 1'b0, n[33:17]};
        {c3, c2, c1} <= {c2, c1, n[50:34]};
        {v3, v2, v1} <= {v2, v1, v};
        m0 <= a1 * v1;
        s0 <= 48'(m0);
        m1 <= b2 * v2;
        s1 <= (s0 >>> 17) + 48'(m1);
        m2 <= c3 * v3;
        s2 <= (s1 >>> 17) + 48'(m2);
    end
`endif
    assign r = {s2[41:0], h5, l5};
    always_ff @(posedge clk) begin
        {l5, l4} <= {l4, s0[16]};
        h5 <= s1[16:0];
    end
endmodule

`ifdef SYNTHESIS
// One of the DSP slices above: a register at a, BREG of them at b, the product,
// and it plus the slice before >> 17.
module g3d_mac17 #(
    parameter int FIRST = 1,               // a comes from outside, there is no slice before
    parameter int BREG = 1
) (
    input  wire clk,
    input  wire [29:0] a,
    input  wire [17:0] b,
    input  wire [47:0] sum,
    output wire [29:0] a_next,
    output wire [47:0] sum_next, p
);
    DSP48E1 #(
        .A_INPUT(FIRST != 0 ? "DIRECT" : "CASCADE"), .AREG(1), .ACASCREG(1), .BREG(BREG), .BCASCREG(BREG), .CREG(1), .DREG(1), .ADREG(1),
        .MREG(1), .PREG(1), .USE_DPORT("FALSE"), .INMODEREG(0), .OPMODEREG(0), .ALUMODEREG(0), .CARRYINREG(0), .CARRYINSELREG(0)
    ) slice (
        .CLK(clk), .A(FIRST != 0 ? a : 30'b0), .ACIN(FIRST != 0 ? 30'b0 : a), .B(b), .C('1), .D('0), .PCIN(sum), .P(p), .ACOUT(a_next), .PCOUT(sum_next),
        .INMODE(5'b0), .OPMODE(FIRST != 0 ? 7'b0000101 : 7'b1010101), .ALUMODE(4'b0), .CARRYIN(1'b0), .CARRYINSEL(3'b0),
        .CEA1(1'b0), .CEA2(1'b1), .CEB1(1'(BREG == 2)), .CEB2(1'b1), .CEC(1'b0), .CED(1'b0), .CEAD(1'b0), .CEM(1'b1), .CEP(1'b1), .CECTRL(1'b0),
        .CEALUMODE(1'b0), .CEINMODE(1'b0), .CECARRYIN(1'b0), .RSTA(1'b0), .RSTB(1'b0), .RSTC(1'b0), .RSTD(1'b0), .RSTM(1'b0), .RSTP(1'b0), .RSTCTRL(1'b0),
        .RSTALUMODE(1'b0), .RSTINMODE(1'b0), .RSTALLCARRYIN(1'b0), .BCIN(18'b0), .CARRYCASCIN(1'b0), .MULTSIGNIN(1'b0),
        .BCOUT(), .CARRYCASCOUT(), .MULTSIGNOUT(), .CARRYOUT(), .OVERFLOW(), .UNDERFLOW(), .PATTERNDETECT(), .PATTERNBDETECT()
    );
endmodule
`endif

// 1 / a, 5 clocks: 512 values with the difference to the next
module g3d_rcp (
    input  wire clk,
    input  wire [31:0] a,
    output logic [31:0] q
);
    (* rom_style = "block" *) logic [39:0] rom [512];
    initial $readmemh("g3d_rcp.mem", rom);
    logic [39:0] t1, t2;
    logic [13:0] f1, f2;
    logic [8:0] se1, se2, se3, se4;
    (* use_dsp = "yes" *) logic [29:0] p3;
    logic [23:0] v3, v4;
    wire signed [9:0] e = $signed({2'b0, 8'd254}) - $signed({2'b0, se4[7:0]}) - 10'(!v4[23]);
    always_ff @(posedge clk) begin
        {t1, f1, se1} <= {rom[a[22:14]], a[13:0], a[31:23]};
        {t2, f2, se2} <= {t1, f1, se1};
        p3 <= t2[15:0] * f2;
        {v3, se3} <= {t2[39:16], se2};
        {v4, se4} <= {v3 - 24'(p3[29:14]), se3};
        if (se4[7:0] == 0) q <= {se4[8], 31'h7f7fffff};
        else if (e <= 0) q <= {se4[8], 31'b0};
        else q <= {se4[8], e[7:0], v4[23] ? v4[22:0] : {v4[21:0], 1'b0}};
    end
endmodule

// The vertex engine's scalar functions, 9 clocks: 0 1/a, 1 1/sqrt|a|,
// 2 log2|a|, 3 2^a. The tables are g3d_tables.py's.
module g3d_sfu (
    input  wire clk,
    input  wire [1:0] op,
    input  wire [31:0] a,
    output logic [31:0] q
);
    (* rom_style = "block" *) logic [39:0] rom [2048];
    initial $readmemh("g3d_sfu.mem", rom);
    // 1-2: 2^a's fixed point argument, s8.23
    logic [31:0] a1, a2;
    logic [1:0] op1, op2, op3, op4, op5, op6, op7, op8;
    logic signed [9:0] sh1;
    logic [31:0] x2;
    logic [32:0] x3;
    wire [31:0] shifted = {1'b1, a1[22:0], 8'b0} >> sh1[4:0];
    // 3: the table's index
    logic [31:0] a3;
    logic [10:0] index;
    logic [13:0] f3, f4, f5;
    logic [39:0] t4, t5;
    logic [31:0] a4, a5, a6;
    logic signed [9:0] i3, i4, i5, i6;
    // 6-7: value
    (* use_dsp = "yes" *) logic [29:0] p6;
    logic [23:0] v6, v7;
    logic s7, zero7, big7;
    logic signed [10:0] e7;
    logic [31:0] log_sum;
    wire [8:0] unbiased6 = {1'b0, a6[30:23]} - 9'd127;
    // log2 takes three more steps to become a float
    logic [31:0] m8;
    logic s8;
    logic [31:0] other8;
    logic [4:0] lz;
    always_comb begin
        lz = '0;
        for (int i = 0; i < 32; i++) if (m8[i]) lz = 5'(31 - i);
    end
    wire [31:0] norm8 = m8 << lz;
    wire signed [32:0] x = a2[31] ? -$signed({1'b0, x2}) : $signed({1'b0, x2});
    always_ff @(posedge clk) begin
        {a1, op1} <= {a, op};
        sh1 <= 10'sd135 - $signed({2'b0, a[30:23]});
        {a2, op2} <= {a1, op1};
        x2 <= sh1 <= 0 ? '1 : sh1 > 31 ? '0 : shifted;
        {a3, op3} <= {a2, op2};
        i3 <= 10'(x >>> 23);
        case (op2)
            2'd1: {index, f3} <= {2'd1, !a2[23], a2[22:15], a2[14:1]};
            2'd3: {index, f3} <= {2'd3, x[22:0]};
            default: {index, f3} <= {op2, a2[22:0]};
        endcase
        {t4, f4, a4, i4, op4} <= {rom[index], f3, a3, i3, op3};
        {t5, f5, a5, i5, op5} <= {t4, f4, a4, i4, op4};
        p6 <= t5[15:0] * f5;
        {v6, a6, i6, op6} <= {t5[39:16], a5, i5, op5};
        op7 <= op6;
        v7 <= op6[1] ? v6 + 24'(p6[29:14]) : v6 - 24'(p6[29:14]);
        s7 <= op6 == 2'd0 && a6[31];
        zero7 <= 1'b0;
        big7 <= a6[30:23] == 0 && !op6[1];
        case (op6)
            2'd0: e7 <= 11'sd254 - $signed({3'b0, a6[30:23]});
            2'd1: e7 <= 11'sd127 - 11'($signed(unbiased6[8:1]));   // (e - odd) / 2
            default: e7 <= 11'sd127 + i6;
        endcase
        log_sum <= {unbiased6, 23'b0};
        // 8
        op8 <= op7;
        begin
            automatic logic signed [10:0] e;
            automatic logic [31:0] sum;
            e = e7 - 11'(!v7[23]);
            if (op7 == 2'd3)
                other8 <= e7 <= 0 ? '0 : e7 >= 255 ? 32'h7f7fffff : {1'b0, e7[7:0], v7[23] ? 23'h7fffff : v7[22:0]};
            else
                other8 <= big7 ? {s7, 31'h7f7fffff} : e <= 0 ? {s7, 31'b0} : e >= 255 ? {s7, 31'h7f7fffff} :
                          {s7, e[7:0], v7[23] ? v7[22:0] : {v7[21:0], 1'b0}};
            sum = log_sum + (log_sum == {9'h181, 23'b0} ? 32'd0 : 32'(v7));   // (log2 0 is -127)
            s8 <= sum[31];
            m8 <= sum[31] ? -sum : sum;
        end
        q <= op8 != 2'd2 ? other8 : m8 == 0 ? '0 : {s8, 8'd135 - 8'(lz), norm8[30:8]};
    end
endmodule
