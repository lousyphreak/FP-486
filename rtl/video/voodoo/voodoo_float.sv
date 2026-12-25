// A number for the core, in three clocks: from two's complement with
// `fraction` bits after the point, or a float that is divided by
// 2^fraction. Truncated; what is too small becomes 0.
module voodoo_float (
    input  wire clk,
    input  wire is_float,
    input  wire [4:0] fraction,
    input  wire [31:0] d,
    output logic [31:0] q
);
    logic float1, float2, sign1, sign2, zero2;
    logic [31:0] mag1;
    logic [31:0] mag2;
    logic [7:0] exp1, exp2;
    logic [4:0] lz;
    always_comb begin
        lz = '0;
        for (int i = 0; i < 32; i++) if (mag1[i]) lz = 5'(31 - i);
    end
    wire [31:0] coarse = mag1 << {lz[4:3], 3'b0};
    logic [2:0] fine2;
    wire [31:0] norm = mag2 << fine2;
    always_ff @(posedge clk) begin
        float1 <= is_float;
        sign1 <= d[31];
        mag1 <= is_float ? {1'b0, d[30:0]} : d[31] ? -d : d;
        // The exponent if the leading one were bit 31
        exp1 <= is_float ? d[30:23] - 8'(fraction) : 8'd158 - 8'(fraction);
        if (is_float && d[30:23] <= 8'(fraction)) mag1 <= '0;

        float2 <= float1;
        sign2 <= sign1;
        zero2 <= mag1 == 0;
        mag2 <= float1 ? mag1 : coarse;
        fine2 <= float1 ? 3'd0 : lz[2:0];
        exp2 <= float1 ? exp1 : exp1 - 8'(lz);

        q <= zero2 ? '0 : {sign2, exp2, float2 ? mag2[22:0] : norm[30:8]};
    end
endmodule

// A float as a coordinate of 12.4 bits, in two clocks, truncated towards 0
module voodoo_coordinate (
    input  wire clk,
    input  wire is_float,
    input  wire [31:0] d,
    output logic [15:0] q
);
    logic float1, sign1, big1;
    logic [15:0] fixed1;
    logic [23:0] mant1;
    logic [4:0] shift1;                    // to the right, of 24 bits
    wire [7:0] e = d[30:23];
    wire [23:0] shifted = mant1 >> shift1;
    wire [15:0] low = big1 ? '0 : shifted[15:0];
    always_ff @(posedge clk) begin
        float1 <= is_float;
        sign1 <= d[31];
        fixed1 <= d[15:0];
        mant1 <= {1'b1, d[22:0]};
        // 2^(e-127) * 16: the leading one, bit 23, becomes bit e - 123
        shift1 <= 5'(8'd146 - e);
        big1 <= e < 8'd123 || e > 8'd146;
        q <= !float1 ? fixed1 : sign1 ? -low : low;
    end
endmodule
