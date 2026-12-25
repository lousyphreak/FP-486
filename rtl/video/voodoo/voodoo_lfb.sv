// What the CPU writes to the frame buffer aperture as one or two pixels, by
// lfbMode. Three clocks.
module voodoo_lfb (
    input  wire clk,
    input  wire [21:2] addr,
    input  wire [3:0] sel,
    input  wire [31:0] data,
    input  wire [16:0] mode,               // lfbMode
    input  wire bottom,                    // fbzMode bit 17, which counts in the pipeline
    input  wire [9:0] origin,
    input  wire [31:0] za_color, color1,
    output logic [9:0] x, y,               // of the first pixel that is written
    output logic any, two,
    output logic has_color, has_depth,
    output logic [1:0][31:0] color,        // ARGB
    output logic [1:0][15:0] depth
);
    wire [3:0] format = mode[3:0];
    wire [1:0] lanes = mode[10:9];         // ARGB, ABGR, RGBA, BGRA
    function automatic logic [7:0] wide(input logic [4:0] v);
        return {v, v[4:2]};
    endfunction
    function automatic logic [31:0] order(input logic swap, input logic [7:0] a, input logic [7:0] r, input logic [7:0] g, input logic [7:0] b);
        return swap ? {a, b, g, r} : {a, r, g, b};
    endfunction
    logic [31:0] d1;
    logic [3:0] s1;
    logic [21:2] a1;
    logic [1:0][31:0] color2;
    logic [31:0] d2;
    logic [21:2] a2;
    logic [3:0] s2;
    wire single = format[2] && format != 4'd15;    // a pixel is 32 bits
    wire [9:0] row = single ? a2[21:12] : a2[20:11];
    wire flip = mode[8] ? bottom : mode[13];
    wire [10:0] mirrored = {1'b0, origin} - {1'b0, row};
    wire [1:0] halves = {|s2[3:2], |s2[1:0]};
    always_ff @(posedge clk) begin
        automatic logic [31:0] v;
        automatic logic [3:0] s;
        // 1: byte lanes
        v = mode[12] ? {data[7:0], data[15:8], data[23:16], data[31:24]} : data;
        s = mode[12] ? {sel[0], sel[1], sel[2], sel[3]} : sel;
        if (mode[11] && format != 4'd4 && format != 4'd5) begin
            v = {v[15:0], v[31:16]};
            s = {s[1:0], s[3:2]};
        end
        {d1, s1, a1} <= {v, s, addr};
        // 2: colours
        for (int i = 0; i < 2; i++) begin
            automatic logic [15:0] h;
            automatic logic [7:0] alpha;
            h = d1[16*i +: 16];
            alpha = format[1:0] == 2'd2 ? {8{lanes[1] ? h[0] : h[15]}} : za_color[31:24];
            if (format[1:0] == 2'd0) color2[i] <= order(lanes[0], za_color[31:24], wide(h[15:11]), {h[10:5], h[10:9]}, wide(h[4:0]));
            else if (lanes[1]) color2[i] <= order(lanes[0], alpha, wide(h[15:11]), wide(h[10:6]), wide(h[5:1]));
            else color2[i] <= order(lanes[0], alpha, wide(h[14:10]), wide(h[9:5]), wide(h[4:0]));
        end
        if (format[3:1] == 3'b010) begin
            color2[0] <= lanes[1] ? order(lanes[0], d1[7:0], d1[31:24], d1[23:16], d1[15:8]) : order(lanes[0], d1[31:24], d1[23:16], d1[15:8], d1[7:0]);
            if (!format[0]) color2[0][31:24] <= za_color[31:24];
        end
        if (format == 4'd15) color2 <= {2{za_color[31:24], color1[23:0]}};
        {d2, s2, a2} <= {d1, s1, a1};
        // 3: place
        // A pixel that is written alone is the first
        color <= {color2[1], color2[!single && !halves[0]]};
        depth <= {2{za_color[15:0]}};
        if (format == 4'd15) depth <= {d2[31:16], halves[0] ? d2[15:0] : d2[31:16]};
        else if (format[3:2] == 2'b11) depth[0] <= d2[31:16];
        x <= single ? a2[11:2] : {a2[10:2], !halves[0]};
        two <= !single && halves == 2'b11;
        y <= flip ? mirrored[9:0] : row;
        any <= !(flip && mirrored[10]) && halves != 0 && (format <= 4'd2 || format == 4'd4 || format == 4'd5 || format >= 4'd12);
        has_color <= format != 4'd15 && (format[3:2] != 2'b11 || halves[0]);
        has_depth <= format == 4'd15 || (format[3:2] == 2'b11 && halves[1]);
    end
endmodule
