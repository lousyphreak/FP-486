// Attributes at the pixels: every quad takes its triangle's planes and works
// out texture coordinates, 1/w and colours. The first go to the texture
// units, the colours wait next to them.
//
//   0 planes read   1-3 products with the distance   4 at the quad's first pixel   5 at all four
//
// The colours start 6 clocks after the coordinates: so long takes the fog's
// alpha that comes from the table and the pixel's 1/w.
module g3d_interp (
    input  wire clk, reset,
    input  wire plane_we_a, plane_we_b,
    input  wire [g3d_pkg::TRIW-1:0] plane_tri,
    input  wire [3:0] plane_pair,
    input  wire g3d_pkg::plane_t plane_a, plane_b,
    input  wire [7:0] plane_exp,
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::ctx_t ctx,
    output logic tri_free,
    input  wire fog_we,
    input  wire [5:0] fog_addr,
    input  wire [15:0] fog_data,           // the change to the next entry, the entry
    input  wire quad_valid,
    input  wire g3d_pkg::cquad_t quad,
    output wire quad_ready,
    // To the texture units, which have room for what `tex_room` allowed
    output logic [1:0] tex_valid,
    output logic [g3d_pkg::CTXW-1:0] tex_ctx,
    output logic [3:0] tex_cov,
    output logic [1:0][3:0][3:0][25:0] tex_coord,          // unit, pixel, s t r q
    output logic [3:0][25:0] tex_w,
    output logic [1:0][7:0] tex_exp, tex_exp_q,            // of s, t and r; of q
    output logic [7:0] tex_exp_w,
    input  wire [1:0] tex_room,
    output wire [1:0] tex_accept,
    // To the combiners: colours r g b a, sr sg sb f
    output logic out_valid,
    output g3d_pkg::cquad_t out_quad,
    output logic [1:0] out_tex,
    output logic [3:0][7:0][7:0] out_color,
    input  wire out_room,
    output wire idle
);
    import g3d_pkg::*;

    // Every plane has a RAM of its own, 9 for textures and 8 for colours.
    // Wide ones: s0 t0 r0 q0 s1 t1 r1 q1 w
    plane_t wide_q [9];
    cplane_t color_q [8];
    logic [7:0] exp_q [5];                 // of s0 t0, s1 t1, w, q0, q1
    localparam int LATER = 6;              // the colours
    wire [TRIW-1:0] color_tri;
    g3d_delay #(.W(TRIW), .N(LATER)) ctd (.clk, .d(quad.q.tri_id), .q(color_tri));
    logic [1:0] tex_on [CTX];
    always_ff @(posedge clk) if (ctx_we) tex_on[ctx_id] <= {ctx.t[1].en, ctx.t[0].en};
    wire [1:0] on = tex_on[quad.q.ctx];
    wire pixels = quad.q.cov != 0 && !quad.q.marker;
    wire go = quad_valid && out_room && &(tex_room | ~on);
    assign quad_ready = go;
    assign tex_accept = {2{go && pixels}} & on;
    for (genvar i = 0; i < 9; i++) begin : wide
        (* ram_style = "distributed" *) logic [107:0] ram [TRIS];
        wire second = i == 8 || i % 2 == 1;
        localparam logic [3:0] PAIR = i == 8 ? P_ZW : i < 2 ? P_ST0 : i < 4 ? P_RQ0 : i < 6 ? P_ST1 : P_RQ1;
        always_ff @(posedge clk) begin
            if ((second ? plane_we_b : plane_we_a) && plane_pair == PAIR) ram[plane_tri] <= second ? plane_b : plane_a;
            wide_q[i] <= ram[quad.q.tri_id];
        end
    end
    for (genvar i = 0; i < 8; i++) begin : color
        (* ram_style = "distributed" *) logic [71:0] ram [TRIS];
        localparam logic [3:0] PAIR = i < 2 ? P_RG : i < 4 ? P_BA : i < 6 ? P_SRG : P_SBF;
        wire plane_t p = i % 2 == 1 ? plane_b : plane_a;
        always_ff @(posedge clk) begin
            if ((i % 2 == 1 ? plane_we_b : plane_we_a) && plane_pair == PAIR) ram[plane_tri] <= {p.base[35:12], p.dx[35:12], p.dy[35:12]};
            color_q[i] <= ram[color_tri];
        end
    end
    for (genvar i = 0; i < 5; i++) begin : exponent
        (* ram_style = "distributed" *) logic [7:0] ram [TRIS];
        localparam logic [3:0] PAIR = i == 0 ? P_ST0 : i == 1 ? P_ST1 : i == 2 ? P_ZW : i == 3 ? P_RQ0 : P_RQ1;
        always_ff @(posedge clk) begin
            if (plane_we_b && plane_pair == PAIR) ram[plane_tri] <= plane_exp;
            exp_q[i] <= ram[quad.q.tri_id];
        end
    end

    // The side information
    logic [LATER+5:0] v;
    cquad_t q1;
    logic [1:0] on1;
    wire cquad_t q11;
    wire [1:0] on5, on11;
    wire [CTXW-1:0] ctx5;
    wire [3:0] cov5;
    wire [39:0] e5;
    logic [10:0] x1, y1;
    wire [10:0] xc, yc;                    // for the colours
    g3d_delay #(.W(20), .N(LATER)) xd (.clk, .d({x1[10:1], y1[10:1]}), .q({xc[10:1], yc[10:1]}));
    assign {xc[0], yc[0]} = 2'b0;
    always_ff @(posedge clk) begin
        q1 <= quad;
        on1 <= pixels ? on : '0;
        x1 <= {quad.q.dqx, 1'b0};
        y1 <= {quad.q.dqy, 1'b0};
        v <= reset ? '0 : {v[LATER+4:0], go};
        tri_free <= v[LATER-1] && last_later && !reset;
    end
    wire last_later;                       // the planes can go once the colours' have been read
    g3d_delay #(.W(1), .N(LATER)) ld (.clk, .d(quad.q.last), .q(last_later));
    g3d_delay #(.W(CTXW + 4 + 2), .N(4)) td (.clk, .d({q1.q.ctx, q1.q.cov, on1}), .q({ctx5, cov5, on5}));
    g3d_delay #(.W($bits(cquad_t) + 2), .N(4 + LATER)) sd (.clk, .d({q1, on1}), .q({q11, on11}));
    g3d_delay #(.W(40), .N(4)) ed (.clk, .d({exp_q[4], exp_q[3], exp_q[2], exp_q[1], exp_q[0]}), .q(e5));

    logic [3:0][25:0] wide5 [9];
    for (genvar i = 0; i < 9; i++) begin : wide_plane
        (* use_dsp = "yes" *) logic signed [29:0] xl2, xh2, yl2, yh2, xl3, xh3, yl3, yh3;
        logic [35:0] at4;
        wire [35:0] base3, dx3, dy3;
        logic [35:0] dx4, dy4;
        g3d_delay #(.W(108), .N(2)) pd (.clk, .d(wide_q[i]), .q({base3, dx3, dy3}));
        always_ff @(posedge clk) begin
            xl2 <= $signed({1'b0, wide_q[i].dx[17:0]}) * $signed({1'b0, x1});
            xh2 <= $signed(wide_q[i].dx[35:18]) * $signed({1'b0, x1});
            yl2 <= $signed({1'b0, wide_q[i].dy[17:0]}) * $signed({1'b0, y1});
            yh2 <= $signed(wide_q[i].dy[35:18]) * $signed({1'b0, y1});
            {xl3, xh3, yl3, yh3} <= {xl2, xh2, yl2, yh2};
            at4 <= base3 + 36'(xl3) + {xh3[17:0], 18'b0} + 36'(yl3) + {yh3[17:0], 18'b0};
            {dx4, dy4} <= {dx3, dy3};
            for (int p = 0; p < 4; p++) wide5[i][p] <= 26'((at4 + (p[0] ? dx4 : 36'd0) + (p[1] ? dy4 : 36'd0)) >> 10);
        end
    end
    logic [23:0] color5 [8][4];
    for (genvar i = 0; i < 8; i++) begin : color_plane
        (* use_dsp = "yes" *) logic signed [35:0] x2, y2, x3, y3;
        logic [23:0] at4, dx4, dy4;
        wire [23:0] base3, dx3, dy3;
        g3d_delay #(.W(72), .N(2)) pd (.clk, .d(color_q[i]), .q({base3, dx3, dy3}));
        always_ff @(posedge clk) begin
            x2 <= $signed(color_q[i].dx) * $signed({1'b0, xc});
            y2 <= $signed(color_q[i].dy) * $signed({1'b0, yc});
            {x3, y3} <= {x2, y2};
            at4 <= base3 + x3[23:0] + y3[23:0];
            {dx4, dy4} <= {dx3, dy3};
            for (int p = 0; p < 4; p++) color5[i][p] <= at4 + (p[0] ? dx4 : 24'd0) + (p[1] ? dy4 : 24'd0);
        end
    end
    always_comb begin
        tex_valid = {2{v[4]}} & on5;
        tex_ctx = ctx5;
        tex_cov = cov5;
        for (int k = 0; k < 2; k++) for (int p = 0; p < 4; p++) for (int l = 0; l < 4; l++) tex_coord[k][p][l] = wide5[4*k + l][p];
        tex_w = wide5[8];
        tex_exp = {e5[15:8], e5[7:0]};
        tex_exp_w = e5[23:16];
        tex_exp_q = {e5[39:32], e5[31:24]};
    end

    // Fog from the table. 1/w becomes a float of 4.12 bits as the Voodoo's:
    // zeros in front, then the inverted bits behind the first one, plus 1.
    //   6 first one found   7 shifted   8 float   9 table read   10-11 product
    logic [CTX-1:0] table_fog;
    always_ff @(posedge clk) if (ctx_we) table_fog[ctx_id] <= ctx.c.table_fog;
    logic from_table;
    wire [CTXW-1:0] ctx10;
    always_ff @(posedge clk) from_table <= table_fog[ctx10];
    g3d_delay #(.W(CTXW), .N(5)) cd10 (.clk, .d(ctx5), .q(ctx10));
    wire [7:0] ew6;
    g3d_delay #(.W(8), .N(1)) wd6 (.clk, .d(e5[23:16]), .q(ew6));
    logic [3:0][7:0] fog12;
    for (genvar p = 0; p < 4; p++) begin : fog
        (* ram_style = "distributed" *) logic [15:0] ram [64];
        logic [25:0] w6;
        logic [4:0] zeros, zeros6;
        logic [24:0] m7;
        logic signed [9:0] e7;             // zeros in front of a fraction of 32 bits
        logic none7, neg7;
        logic [15:0] d8;
        logic [7:0] fog9, delta9, part9, fog10, fog11;
        (* use_dsp = "yes" *) logic [15:0] p10, p11;
        always_comb begin
            zeros = 5'd25;
            for (int i = 0; i < 25; i++) if (wide5[8][p][i]) zeros = 5'(24 - i);
        end
        wire [15:0] packed7 = {e7[3:0], ~m7[23:12]};
        always_ff @(posedge clk) begin
            if (fog_we) ram[fog_addr] <= fog_data;
            {w6, zeros6} <= {wide5[8][p], zeros};
            m7 <= w6[24:0] << zeros6;
            e7 <= 10'sd124 + $signed({5'b0, zeros6}) - $signed({2'b0, ew6});
            {none7, neg7} <= {zeros6 == 5'd25, w6[25]};
            d8 <= neg7 || (!none7 && e7 < 0) ? '0 : none7 || e7 > 15 ? 16'hf001 : &packed7 ? '1 : packed7 + 16'd1;
            {delta9, fog9} <= ram[d8[15:10]];
            part9 <= d8[9:2];
            p10 <= delta9 * part9;
            p11 <= p10;
            {fog11, fog10} <= {fog10, fog9};
        end
        wire [8:0] sum = {1'b0, fog11} + 9'(p11[15:10]);
        assign fog12[p] = sum[8] ? 8'hff : sum[7:0];
    end
    always_ff @(posedge clk) begin
        out_valid <= v[LATER+4] && !reset;
        out_quad <= q11;
        out_tex <= on11;
        for (int i = 0; i < 8; i++) for (int p = 0; p < 4; p++)
            out_color[p][i] <= color5[i][p][23] ? 8'h00 : color5[i][p][22] ? 8'hff : color5[i][p][21:14];
        if (from_table) for (int p = 0; p < 4; p++) out_color[p][7] <= fog12[p];
    end
    assign idle = !quad_valid && v == 0 && !out_valid;
endmodule
