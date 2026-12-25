// Attributes at the pixels: every quad takes its triangle's planes and works
// out texture coordinates, 1/w and colours. The first go to the texture
// units, the colours wait next to them.
//
//   0 planes read   1-5 at the quad's first pixel, in a row of multipliers   6 at all four
//
// Colours take two clocks less. They start 8 clocks after the coordinates:
// so long takes the fog's alpha that comes from the table and the pixel's 1/w.
//
// Without FULL there is no r, the secondary colour is grey, and fog always
// comes from the table.
module g3d_interp #(
    parameter bit FULL = 1,
    parameter int UNITS = 2
) (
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
    function automatic logic wide_there(input int i);
        return i == 8 || (i / 4 < UNITS && (FULL || i % 4 != 2));
    endfunction
    function automatic logic color_there(input int i);
        return FULL || i < 4 || i == 6;
    endfunction
    plane_t wide_q [9];
    cplane_t color_q [8];
    logic [7:0] exp_q [5];                 // of s0 t0, s1 t1, w, q0, q1
    localparam int LATER = 8;              // the colours
    wire [TRIW-1:0] color_tri;
    g3d_delay #(.W(TRIW), .N(LATER)) ctd (.clk, .d(quad.q.tri_id), .q(color_tri));
    logic [1:0] tex_on [CTX];
    always_ff @(posedge clk) if (ctx_we) tex_on[ctx_id] <= {ctx.t[1].en, ctx.t[0].en};
    wire [1:0] on = tex_on[quad.q.ctx];
    wire pixels = quad.q.cov != 0 && !quad.q.marker;
    wire go = quad_valid && out_room && &(tex_room | ~on);
    assign quad_ready = go;
    assign tex_accept = {2{go && pixels}} & on;
    for (genvar i = 0; i < 9; i++) if (wide_there(i)) begin : wide
        (* ram_style = "distributed" *) logic [107:0] ram [TRIS];
        wire second = i == 8 || i % 2 == 1;
        localparam logic [3:0] PAIR = i == 8 ? P_ZW : i < 2 ? P_ST0 : i < 4 ? P_RQ0 : i < 6 ? P_ST1 : P_RQ1;
        always_ff @(posedge clk) begin
            if ((second ? plane_we_b : plane_we_a) && plane_pair == PAIR) ram[plane_tri] <= second ? plane_b : plane_a;
            wide_q[i] <= ram[quad.q.tri_id];
        end
    end
    for (genvar i = 0; i < 8; i++) if (color_there(i)) begin : color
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
    wire cquad_t q_later;
    wire [1:0] on7, on_later;
    wire [CTXW-1:0] ctx7;
    wire [3:0] cov7;
    wire [39:0] e7;
    logic [10:0] x1, y1;
    wire [10:0] xc, yc;                    // for the colours
    g3d_delay #(.W(20), .N(LATER)) xd (.clk, .d({x1[10:1], y1[10:1]}), .q({xc[10:1], yc[10:1]}));
    assign {xc[0], yc[0]} = 2'b0;
    wire last_later;                       // the planes can go once the colours' have been read
    always_ff @(posedge clk) begin
        q1 <= quad;
        on1 <= pixels ? on : '0;
        x1 <= {quad.q.dqx, 1'b0};
        y1 <= {quad.q.dqy, 1'b0};
        v <= reset ? '0 : {v[LATER+4:0], go};
        tri_free <= v[LATER-1] && last_later && !reset;
    end
    g3d_delay #(.W(1), .N(LATER)) ld (.clk, .d(quad.q.last), .q(last_later));
    g3d_delay #(.W(CTXW + 4 + 2), .N(6)) td (.clk, .d({q1.q.ctx, q1.q.cov, on1}), .q({ctx7, cov7, on7}));
    g3d_delay #(.W($bits(cquad_t) + 2), .N(4 + LATER)) sd (.clk, .d({q1, on1}), .q({q_later, on_later}));
    g3d_delay #(.W(40), .N(6)) ed (.clk, .d({exp_q[4], exp_q[3], exp_q[2], exp_q[1], exp_q[0]}), .q(e7));

    // From the quad's first pixel to the others with 4 bits of fraction
    logic [3:0][25:0] wide7 [9];
    for (genvar i = 0; i < 9; i++) if (!wide_there(i)) begin : no_wide_plane
        for (genvar p = 0; p < 4; p++) begin : pixel
            assign wide7[i][p] = '0;
        end
    end else begin : wide_plane
        (* use_dsp = "yes" *) logic signed [36:0] m2, m3, m4, m5;
        (* use_dsp = "yes" *) logic signed [47:0] s3, s4, s5, s6;
        logic signed [35:0] base2;
        logic signed [17:0] yl2;
        logic signed [18:0] xh2, xh3, yh2, yh3, yh4;
        logic signed [11:0] xs1, xs2, xs3, ys1, ys2, ys3, ys4;
        logic [10:0] low5, low6;
        wire [29:0] at6 = {s6[18:0], low6};
        wire [29:0] dx6, dy6;
        assign {xs1, ys1} = {1'b0, x1, 1'b0, y1};
        g3d_delay #(.W(60), .N(5)) pd (.clk, .d({wide_q[i].dx[35:6], wide_q[i].dy[35:6]}), .q({dx6, dy6}));
        always_ff @(posedge clk) begin
            base2 <= wide_q[i].base;
            m2 <= $signed({1'b0, wide_q[i].dx[16:0]}) * xs1;
            s3 <= 48'(m2) + 48'(base2);
            yl2 <= {1'b0, wide_q[i].dy[16:0]};
            {ys4, ys3, ys2} <= {ys3, ys2, ys1};
            m3 <= yl2 * ys2;
            s4 <= s3 + 48'(m3);
            {xs3, xs2} <= {xs2, xs1};
            {xh3, xh2} <= {xh2, wide_q[i].dx[35:17]};
            m4 <= xh3 * xs3;
            s5 <= (s4 >>> 17) + 48'(m4);
            {yh4, yh3, yh2} <= {yh3, yh2, wide_q[i].dy[35:17]};
            m5 <= yh4 * ys4;
            s6 <= s5 + 48'(m5);
            {low6, low5} <= {low5, s4[16:6]};
            for (int p = 0; p < 4; p++) wide7[i][p] <= 26'((at6 + (p[0] ? dx6 : 30'd0) + (p[1] ? dy6 : 30'd0)) >> 4);
        end
    end
    logic [15:0] color5 [8][4];            // 6 bits of fraction
    for (genvar i = 0; i < 8; i++) if (!color_there(i)) begin : no_color_plane
        for (genvar p = 0; p < 4; p++) begin : pixel
            assign color5[i][p] = i == 7 ? '0 : color5[6][p];
        end
    end else begin : color_plane
        (* use_dsp = "yes" *) logic signed [35:0] m2, m3;
        (* use_dsp = "yes" *) logic signed [47:0] s3, s4;
        logic signed [23:0] base2, y2;
        logic signed [11:0] yc2;
        wire [15:0] at4 = s4[23:8];
        wire [15:0] dx4, dy4;
        g3d_delay #(.W(32), .N(3)) pd (.clk, .d({color_q[i].dx[23:8], color_q[i].dy[23:8]}), .q({dx4, dy4}));
        always_ff @(posedge clk) begin
            base2 <= color_q[i].base;
            m2 <= $signed(color_q[i].dx) * $signed({1'b0, xc});
            s3 <= 48'(m2) + 48'(base2);
            y2 <= color_q[i].dy;
            yc2 <= {1'b0, yc};
            m3 <= y2 * yc2;
            s4 <= s3 + 48'(m3);
            for (int p = 0; p < 4; p++) color5[i][p] <= at4 + (p[0] ? dx4 : 16'd0) + (p[1] ? dy4 : 16'd0);
        end
    end
    always_comb begin
        tex_valid = {2{v[6]}} & on7;
        tex_ctx = ctx7;
        tex_cov = cov7;
        for (int k = 0; k < 2; k++) for (int p = 0; p < 4; p++) for (int l = 0; l < 4; l++) tex_coord[k][p][l] = wide7[4*k + l][p];
        tex_w = wide7[8];
        tex_exp = {e7[15:8], e7[7:0]};
        tex_exp_w = e7[23:16];
        tex_exp_q = {e7[39:32], e7[31:24]};
    end

    // Fog from the table. 1/w becomes a float of 4.12 bits as the Voodoo's:
    // zeros in front, then the inverted bits behind the first one, plus 1.
    //   8 first one found   9 shifted   10 float   11 table read   12-13 product
    logic [CTX-1:0] table_fog;
    always_ff @(posedge clk) if (ctx_we) table_fog[ctx_id] <= ctx.c.table_fog;
    logic from_table;
    wire [CTXW-1:0] ctx12;
    always_ff @(posedge clk) from_table <= table_fog[ctx12];
    g3d_delay #(.W(CTXW), .N(5)) cd12 (.clk, .d(ctx7), .q(ctx12));
    wire [7:0] ew8;
    g3d_delay #(.W(8), .N(1)) wd8 (.clk, .d(e7[23:16]), .q(ew8));
    logic [3:0][7:0] fog14;
    for (genvar p = 0; p < 4; p++) begin : fog
        (* ram_style = "distributed" *) logic [15:0] ram [64];
        logic [25:0] w8;
        logic [4:0] zeros, zeros8;
        logic [24:0] m9;
        logic signed [9:0] e9;             // zeros in front of a fraction of 32 bits
        logic none9, neg9;
        logic [15:0] d10;
        logic [7:0] fog11, delta11, part11, fog12, fog13;
        (* use_dsp = "yes" *) logic [15:0] p12, p13;
        always_comb begin
            zeros = 5'd25;
            for (int i = 0; i < 25; i++) if (wide7[8][p][i]) zeros = 5'(24 - i);
        end
        wire [15:0] packed9 = {e9[3:0], ~m9[23:12]};
        always_ff @(posedge clk) begin
            if (fog_we) ram[fog_addr] <= fog_data;
            {w8, zeros8} <= {wide7[8][p], zeros};
            m9 <= w8[24:0] << zeros8;
            e9 <= 10'sd124 + $signed({5'b0, zeros8}) - $signed({2'b0, ew8});
            {none9, neg9} <= {zeros8 == 5'd25, w8[25]};
            d10 <= neg9 || (!none9 && e9 < 0) ? '0 : none9 || e9 > 15 ? 16'hf001 : &packed9 ? '1 : packed9 + 16'd1;
            {delta11, fog11} <= ram[d10[15:10]];
            part11 <= d10[9:2];
            p12 <= delta11 * part11;
            p13 <= p12;
            {fog13, fog12} <= {fog12, fog11};
        end
        wire [8:0] sum = {1'b0, fog13} + 9'(p13[15:10]);
        assign fog14[p] = sum[8] ? 8'hff : sum[7:0];
    end
    always_ff @(posedge clk) begin
        out_valid <= v[LATER+4] && !reset;
        out_quad <= q_later;
        out_tex <= on_later;
        for (int i = 0; i < 8; i++) for (int p = 0; p < 4; p++)
            out_color[p][i] <= color5[i][p][15] ? 8'h00 : color5[i][p][14] ? 8'hff : color5[i][p][13:6];
        if (!FULL || from_table) for (int p = 0; p < 4; p++) out_color[p][7] <= fog14[p];
    end
    assign idle = !quad_valid && v == 0 && !out_valid;
endmodule
