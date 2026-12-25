// Where a dword of a texture goes that the CPU writes to the texture memory
// aperture: see g3d/sim/g3d_voodoo_tex.h for the arrangement. Three clocks.
module voodoo_texture (
    input  wire clk,
    input  wire [20:2] addr,               // 20-17 the level, 16-9 T, below S
    input  wire [31:0] tlod,
    input  wire [18:0] base,               // in 8 bytes
    input  wire wide, sequential,          // 16 bits a texel; 8-bit texels at every address, not every other
    output logic [21:2] at,
    output logic [1:0] half,               // bytes 1-0 and 3-2 are written
    output logic low,                      // both halves take the lower one's data
    output logic present                   // the level is one of the texture's
);
    // Texels before each level, in fours: {split, odd, aspect, level}
    function automatic logic [255:0][15:0] starts();
        logic [255:0][15:0] r;
        for (int i = 0; i < 256; i++) r[i] = 16'(g3d_pkg::level_start(2'(i >> 4), 4'(i), 1'(i >> 7), 1'(i >> 6)) >> 2);
        return r;
    endfunction
    localparam logic [255:0][15:0] START = starts();

    wire [3:0] level = addr[20:17];
    wire [1:0] aspect = tlod[22:21];
    wire s_wider = tlod[20], odd = tlod[18], split = tlod[19];
    function automatic logic [3:0] less(input logic [3:0] a, input logic [3:0] b);
        return a > b ? a - b : 4'd0;
    endfunction
    logic [15:0] start1;
    logic [3:0] lw1, lh1;
    logic [7:0] s1, t1;
    logic wide1, wide2, thin2, t2;
    logic [18:0] base1, base2;
    logic present1, present2;
    logic [18:0] n2;                       // texels from the base, in twos
    // Dwords of 8-bit texels: the blocks before, in twos of texels
    wire [13:0] row = 14'(t1[7:2]) << (lw1 - 4'd2);                         // blocks in the rows above
    wire [13:0] blocks = row + 14'(s1[7:2]);
    always_ff @(posedge clk) begin
        start1 <= START[{split, odd, aspect, level}];
        lw1 <= less(4'd8 - (s_wider ? 4'd0 : 4'(aspect)), level);
        lh1 <= less(4'd8 - (s_wider ? 4'(aspect) : 4'd0), level);
        s1 <= wide ? {addr[8:2], 1'b0} : sequential ? {addr[7:2], 2'b0} : {addr[8:3], 2'b0};
        t1 <= addr[16:9];
        present1 <= level <= 4'd8 && (!split || level[0] == odd);
        {wide1, base1} <= {wide, base};

        thin2 <= lw1 < 4'd2;
        n2 <= {2'b0, start1, 1'b0} +
              (lw1 < 4'd2 ? 19'({t1[7:2], t1[1:0]}) :
               lh1 < 4'd2 ? 19'({blocks, t1[0], s1[1]}) : 19'({blocks, t1[1:0], s1[1]}));
        t2 <= t1[0];
        {wide2, base2, present2} <= {wide1, base1, present1};

        // Two 16-bit texels are a dword, two 8-bit ones half of it
        at <= 20'({base2, 1'b0}) + (wide2 ? 20'(n2) : 20'(n2[18:1]));
        half <= wide2 || !thin2 ? 2'b11 : t2 ? 2'b10 : 2'b01;
        low <= !wide2 && thin2;
        present <= present2;
    end
endmodule
