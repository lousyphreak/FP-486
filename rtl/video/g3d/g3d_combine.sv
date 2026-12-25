// The register combiners. Each pixel has registers of four values from -1
// to 1 (-256 to 256): the interpolated colours, the textures and two spares.
// A stage reads five of them as A to E and writes AB, CD and AB + CD + E
// back. The final combiner works out A * B + (1 - A) * C + D.
//
// There is one general stage. A quad a clock goes through it in 10 clocks; the
// quads of a material with two or three stages go round again, so these get
// a half or a third of the rate. The final combiner takes 12 more. What the
// four pixels have in common, all that follows from the state, is worked out
// once and a clock ahead.
module g3d_combine (
    input  wire clk, reset,
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::cstate_t ctx,
    input  wire in_valid,                  // only while in_ready
    output wire in_ready,
    input  wire g3d_pkg::cquad_t in_quad,
    input  wire [3:0][7:0][7:0] in_color,          // pixel: r g b a, sr sg sb f
    input  wire [1:0][3:0][31:0] in_texel,
    input  wire [1:0][7:0] in_factor,
    output logic out_valid,
    output g3d_pkg::pixel_t out,
    output wire idle
);
    import g3d_pkg::*;
    // 1: registers   10: after the stage, for the final combiner it is clock 19
    localparam int ST = 10;                // clocks of a round
    typedef struct packed {
        logic valid, more, more2;          // rounds that follow: one at least, two
        logic [1:0] stage;
    } round_t;
    round_t [ST:1] p;
    wire cquad_t quad9;
    cquad_t quad10;
    wire val_t [3:0] fog9;                 // the fog's alpha
    val_t [3:0] fog1, fog10;
    wire back = p[ST].more;
    wire leaves = p[ST].valid && !back;
    wire cstate_t c0, c9;
    g3d_table #(.W($bits(cstate_t)), .DEPTH(CTX)) contexts (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(back ? quad10.q.ctx : in_quad.q.ctx), .q(c0));
    g3d_table #(.W($bits(cstate_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(quad9.q.ctx), .q(c9));
    // A quad must not overtake one that has more rounds to go
    logic waiting, waiting2;
    always_comb begin
        {waiting, waiting2} = '0;
        for (int i = 1; i <= ST; i++) begin
            waiting |= p[i].more;
            waiting2 |= p[i].more2;
        end
    end
    assign in_ready = !back && (c0.stages[1] || (c0.stages[0] ? !waiting2 : !waiting));
    wire last = back ? !p[ST].more2 : c0.stages == 0;       // the round that starts
    wire reg_t const0 = color(c0.const0);
    regs_t [3:0] r1;
    wire regs_t [3:0] r10;
    cquad_t quad1;
    always_ff @(posedge clk) begin
        p[ST:2] <= p[ST-1:1];
        p[1] <= back ? round_t'{valid: 1'b1, more: p[ST].more2, more2: 1'b0, stage: p[ST].stage + 2'd1} :
                       round_t'{valid: in_valid, more: in_valid && c0.stages != 0, more2: in_valid && c0.stages[1], stage: 2'd0};
        quad1 <= back ? quad10 : in_quad;
        quad10 <= quad9;
        fog10 <= fog9;
        for (int i = 0; i < 4; i++) begin
            automatic logic [31:0] t0, t1;
            automatic logic half;          // texture 0's alpha is a half or more
            t0 = c0.tex[0] ? in_texel[0][i] : '0;
            t1 = c0.tex[1] ? in_texel[1][i] : '0;
            half = back ? !r10[i].tex0[3][9] && r10[i].tex0[3][8:7] != 0 : t0[31];
            if (back) r1[i] <= r10[i];
            else begin
                r1[i].primary <= color({in_color[i][3], in_color[i][0], in_color[i][1], in_color[i][2]});
                r1[i].secondary <= color({c0.factors && c0.tex[0] ? in_factor[0] : 8'h00, in_color[i][4], in_color[i][5], in_color[i][6]});
                r1[i].tex0 <= color(t0);
                r1[i].tex1 <= color(t1);
                r1[i].spare0 <= {up(t0[31:24]), 30'b0};
                r1[i].spare1 <= {c0.factors && c0.tex[1] ? up(in_factor[1]) : 10'd0, 30'b0};
            end
            if (c0.override && last && half) r1[i].primary[2:0] <= const0[2:0];
            fog1[i] <= back ? fog10[i] : up(in_color[i][7]);
        end
        if (reset) p <= '0;
    end
    g3d_delay #(.W($bits(cquad_t) + 40), .N(ST - 2)) round (.clk, .d({quad1, fog1}), .q({quad9, fog9}));
    g3d_stage stage (.clk, .s(c0.stage[back ? p[ST].stage + 2'd1 : 2'd0]), .const0(c0.const0), .const1(c0.const1), .fogc(c0.fog), .fog(fog1), .r(r1), .q(r10));

    // The colour key and the alpha mask look at what the last round starts with:
    //   1 registers   2 each channel compared   3 all of it
    // Register values are 0 to 256 without 128: up() of the 8 bits. After a
    // calculation they can be 128, which means the same as 129, or negative.
    logic [30:0] key1;
    logic [24:0] const1_1;
    logic [2:0][8:0] want1;
    logic [2:0] zero1, half1;              // the key's channel is 0 or 128
    logic key2, mask2, key_const2, mask_const2, const_equal2, const_odd2;
    logic [3:0][2:0] equal2;
    logic [3:0] odd2, kill3;
    wire [3:0] kill31;
    always_ff @(posedge clk) begin
        key1 <= c0.key;
        const1_1 <= c0.const1[24:0];
        for (int l = 0; l < 3; l++) begin
            want1[l] <= 9'(up(c0.key[8*l +: 8]));
            zero1[l] <= c0.key[8*l +: 8] == 8'd0;
            half1[l] <= c0.key[8*l +: 8] == 8'd128;
        end
        {mask2, key2} <= key1[25:24];
        {mask_const2, key_const2} <= {key1[29:28] == 2'd2, key1[27:26] == 2'd2};
        const_equal2 <= const1_1[23:0] == key1[23:0];
        const_odd2 <= const1_1[24];
        for (int i = 0; i < 4; i++) begin
            automatic val_t a;
            for (int l = 0; l < 3; l++) begin
                automatic val_t v;
                v = key1[27:26] == 2'd1 ? r1[i].tex0[l] : r1[i].primary[l];
                equal2[i][l] <= v[9] ? zero1[l] : v[8:1] == want1[l][8:1] && (v[0] == want1[l][0] || half1[l]);
            end
            a = key1[29:28] == 2'd1 ? r1[i].tex0[3] : r1[i].primary[3];
            odd2[i] <= !a[9] && (a[0] ^ (a[8] || (a[7] && a[6:0] != 0)));
            kill3[i] <= (key2 && (key_const2 ? const_equal2 : &equal2[i])) || (mask2 && !(mask_const2 ? const_odd2 : odd2[i]));
        end
    end
    g3d_delay #(.W(4), .N(19)) kd (.clk, .d(kill3), .q(kill31));

    // Final: 20 E, F, G, A to D and the sum of the colours chosen   21 not below 0   22 1 - x
    //        23 E * F   24 rounded   25 A to D: that or the sum instead   26 1 - x   27 B - C
    //        28 times A   29 + C   30 + D, limited   31 8 bits
    arg_t [3:0] af19, af20;                // A to D
    arg_t [2:0] ag19, ag20;                // E F G
    logic [6:0] inv19, inv20, inv21;       // G F E D C B A
    logic [3:0] ef19, ef20, sum19, sum20;  // E * F or the sum goes here
    always_ff @(posedge clk) begin
        for (int k = 0; k < 4; k++) begin
            af19[k] <= decode({2'b0, c9.fin0[k][5:0]}, c9.const0, c9.const1, c9.fog);
            inv19[k] <= c9.fin0[k][5];
            ef19[k] <= c9.fin0[k][4:0] == 5'd15;
            sum19[k] <= c9.fin0[k][4:0] == 5'd14;
        end
        for (int k = 0; k < 3; k++) begin
            ag19[k] <= decode({2'b0, c9.fin1[k][5:0]}, c9.const0, c9.const1, c9.fog);
            inv19[4 + k] <= c9.fin1[k][5];
        end
        {af20, ag20, inv21, inv20, ef20, sum20} <= {af19, ag19, inv20, inv19, ef19, sum19};
    end
    wire [3:0] ef24, sum24;
    wire [3:0] inv25;
    g3d_delay #(.W(8), .N(4)) xd (.clk, .d({ef20, sum20}), .q({ef24, sum24}));
    g3d_delay #(.W(4), .N(4)) vd (.clk, .d(inv21[3:0]), .q(inv25));
    wire cquad_t q30;
    g3d_delay #(.W($bits(cquad_t)), .N(11)) qd (.clk, .d(quad10), .q(q30));
    function automatic logic [7:0] byte_of(input logic [8:0] x);
        return 8'(x - 9'(x > 9'd128));
    endfunction
    wire [3:0][3:0][7:0] out_argb;
    cquad_t out_c;
    assign out = '{c: out_c, argb: out_argb, kill: kill31};
    for (genvar i = 0; i < 4; i++) begin : pixel
        wire val_t [3:0][3:0] ya;          // A to D: b g r a
        wire val_t [2:0][3:0] yg;          // E F G
        for (genvar k = 0; k < 4; k++) begin : abcd
            g3d_pick p (.clk, .a(af19[k]), .r(r10[i]), .fog(fog10[i]), .y(ya[k]));
        end
        for (genvar k = 0; k < 3; k++) begin : efg
            g3d_pick p (.clk, .a(ag19[k]), .r(r10[i]), .fog(fog10[i]), .y(yg[k]));
        end
        function automatic logic [8:0] positive(input val_t x);
            return x[8:0] & {9{!x[9]}};
        endfunction
        logic signed [10:0] sum20s [3];
        logic [3:0][7:0] argb;
        assign out_argb[i] = argb;
        logic [2:0][8:0] sum21, e21, f21, e22, f22;
        logic [3:0][2:0][8:0] x21, x25, x26;
        wire [3:0][2:0][8:0] x24;
        wire [2:0][8:0] sum24v;
        logic [8:0] g21, g22;
        wire [8:0] g30;
        (* use_dsp = "yes" *) logic [17:0] ef23 [3];
        logic [2:0][8:0] ef24v, a27, c27, d27, c28, d28, d29, s30;
        logic signed [9:0] bc27 [3];
        (* use_dsp = "yes" *) logic signed [19:0] m28 [3];
        logic signed [11:0] t29 [3];
        g3d_delay #(.W(108), .N(3)) x24d (.clk, .d(x21), .q(x24));
        g3d_delay #(.W(27), .N(3)) s24d (.clk, .d(sum21), .q(sum24v));
        g3d_delay #(.W(9), .N(8)) gd (.clk, .d(g22), .q(g30));
        always_ff @(posedge clk) begin
            for (int l = 0; l < 3; l++) begin
                automatic logic signed [12:0] s;
                sum20s[l] <= 11'($signed({1'b0, positive(r10[i].spare0[l])})) + 11'($signed({1'b0, positive(r10[i].secondary[l])}));
                sum21[l] <= sum20s[l] > 11'sd256 ? 9'd256 : sum20s[l][8:0];
                e21[l] <= positive(ag20[0].alpha ? yg[0][3] : yg[0][l]);
                f21[l] <= positive(ag20[1].alpha ? yg[1][3] : yg[1][l]);
                e22[l] <= inv21[4] ? 9'd256 - e21[l] : e21[l];
                f22[l] <= inv21[5] ? 9'd256 - f21[l] : f21[l];
                ef23[l] <= e22[l] * f22[l];
                ef24v[l] <= 9'((ef23[l] + 18'd128) >> 8);
                for (int k = 0; k < 4; k++) begin
                    x21[k][l] <= positive(af20[k].alpha ? ya[k][3] : ya[k][l]);
                    x25[k][l] <= ef24[k] ? ef24v[l] : sum24[k] ? sum24v[l] : x24[k][l];
                    x26[k][l] <= inv25[k] ? 9'd256 - x25[k][l] : x25[k][l];
                end
                bc27[l] <= $signed({1'b0, x26[1][l]}) - $signed({1'b0, x26[2][l]});
                {a27[l], c27[l], d27[l]} <= {x26[0][l], x26[2][l], x26[3][l]};
                m28[l] <= $signed({1'b0, a27[l]}) * bc27[l];
                {c28[l], d28[l]} <= {c27[l], d27[l]};
                t29[l] <= 12'((m28[l] + 20'sd128) >>> 8) + 12'($signed({1'b0, c28[l]}));
                d29[l] <= d28[l];
                s = 13'(t29[l]) + 13'($signed({1'b0, d29[l]}));
                s30[l] <= s < 0 ? 9'd0 : s > 13'sd256 ? 9'd256 : s[8:0];
                argb[l] <= byte_of(s30[l]);
            end
            g21 <= positive(ag20[2].alpha ? yg[2][3] : yg[2][0]);
            g22 <= inv21[6] ? 9'd256 - g21 : g21;
            argb[3] <= byte_of(g30);
        end
    end
    always_ff @(posedge clk) out_c <= q30;
    logic [30:20] v;
    always_ff @(posedge clk) {out_valid, v} <= reset ? '0 : {v, leaves};
    assign idle = p == '0 && v == '0 && !out_valid;
endmodule

// One argument of one pixel: its colour and alpha
module g3d_pick (
    input  wire clk,
    input  wire g3d_pkg::arg_t a,
    input  wire g3d_pkg::regs_t r,
    input  wire g3d_pkg::val_t fog,
    output g3d_pkg::val_t [3:0] y
);
    import g3d_pkg::*;
    always_ff @(posedge clk)
        for (int l = 0; l < 4; l++)
            case (l == 3 && a.fog ? 3'd7 : a.sel)
                3'd0: y[l] <= r.primary[l];
                3'd1: y[l] <= r.secondary[l];
                3'd2: y[l] <= r.tex0[l];
                3'd3: y[l] <= r.tex1[l];
                3'd4: y[l] <= r.spare0[l];
                3'd5: y[l] <= r.spare1[l];
                3'd6: y[l] <= a.k[l];
                default: y[l] <= fog;
            endcase
endmodule

// A general stage for the four pixels, 9 clocks from r to q:
//   1 sources   2 alpha instead, times 2   3 mapped   4-5 products
//   6 rounded, E added to AB   7 sums   8 scaled   9 written
// The state comes a clock before the registers.
module g3d_stage (
    input  wire clk,
    input  wire g3d_pkg::stage_t s,
    input  wire [31:0] const0, const1,
    input  wire [23:0] fogc,
    input  wire g3d_pkg::val_t [3:0] fog,
    input  wire g3d_pkg::regs_t [3:0] r,
    output g3d_pkg::regs_t [3:0] q
);
    import g3d_pkg::*;
    // Controls: the number is the clock in which they are used
    arg_t [4:0] rgb0, rgb1, rgb2, alpha0, alpha1, alpha2;           // A to E
    wire [4:0][7:0] rgbin = {s.rgbplus, s.rgbin}, ain = {s.aplus, s.ain};
    always_ff @(posedge clk) begin
        for (int n = 0; n < 5; n++) begin
            rgb0[n] <= decode(rgbin[n], const0, const1, fogc);
            alpha0[n] <= decode(ain[n], const0, const1, fogc);
        end
        {rgb2, rgb1, alpha2, alpha1} <= {rgb1, rgb0, alpha1, alpha0};
    end
    logic [19:0] ro0, ao0;
    always_ff @(posedge clk) {ro0, ao0} <= {s.rgbout, s.aout};
    wire [19:0] ro4, ao4, ro5, ao5, ro6, ao6, ro7, ao7;
    g3d_delay #(.W(40), .N(4)) side4 (.clk, .d({ro0, ao0}), .q({ro4, ao4}));
    g3d_delay #(.W(40), .N(1)) side5 (.clk, .d({ro4, ao4}), .q({ro5, ao5}));
    g3d_delay #(.W(40), .N(1)) side6 (.clk, .d({ro5, ao5}), .q({ro6, ao6}));
    g3d_delay #(.W(40), .N(1)) side7 (.clk, .d({ro6, ao6}), .q({ro7, ao7}));
    // Which value a register takes: 0 its old one, 1 AB, 2 CD, 3 the sum
    localparam logic [5:0][3:0] NUMBER = {4'd13, 4'd12, 4'd9, 4'd8, 4'd5, 4'd4};
    logic [5:0][1:0] put_rgb, put_alpha;
    function automatic logic [1:0] put(input logic [3:0] me, input logic [19:0] o);
        return o[11:8] == me ? 2'd3 : o[7:4] == me ? 2'd2 : o[3:0] == me ? 2'd1 : 2'd0;
    endfunction
    always_ff @(posedge clk)
        for (int k = 0; k < 6; k++) begin
            put_rgb[k] <= put(NUMBER[k], ro7);
            put_alpha[k] <= put(NUMBER[k], ao7);
        end

    for (genvar i = 0; i < 4; i++) begin : pixel
        wire val_t [4:0][3:0] yc, ya;      // argument, channel
        for (genvar n = 0; n < 5; n++) begin : arg
            g3d_pick pc (.clk, .a(rgb0[n]), .r(r[i]), .fog(fog[i]), .y(yc[n]));
            g3d_pick pa (.clk, .a(alpha0[n]), .r(r[i]), .fog(fog[i]), .y(ya[n]));      // (green and red are not used)
        end
        val_t [4:0][3:0] w2, x3;
        logic [4:0][3:0] zero2;
        val_t e4 [4];
        logic signed [10:0] e5 [4];        // what is added to the sum, the bias as well
        (* use_dsp = "yes" *) logic signed [19:0] ab4 [4], cd4 [4];
        logic signed [18:0] ab5 [4], cd5 [4];
        logic signed [10:0] ab6 [4], cd6 [4], ab7 [4], cd7 [4];
        logic signed [11:0] abe6 [4], sum7 [4];
        val_t ab8 [4], cd8 [4], sum8 [4];
        wire regs_t r8;
        reg_t [5:0] q9;                    // in the order of NUMBER
        wire reg_t [5:0] old8 = {r8.spare1, r8.spare0, r8.tex1, r8.tex0, r8.secondary, r8.primary};
        assign q[i] = '{primary: q9[0], secondary: q9[1], tex0: q9[2], tex1: q9[3], spare0: q9[4], spare1: q9[5]};
        wire cd_instead5;                  // where spare 0's alpha is below a half
        logic cd_instead6;
        g3d_delay #(.W($bits(regs_t)), .N(8)) rd (.clk, .d(r[i]), .q(r8));
        g3d_delay #(.W(1), .N(5)) md (.clk, .d(r[i].spare0[3] < 10'sd128), .q(cd_instead5));
        function automatic val_t scale(input logic signed [11:0] v, input logic [1:0] by);
            logic signed [13:0] w;
            case (by)
                2'd1: w = 14'(v) <<< 1;
                2'd2: w = 14'(v) <<< 2;
                2'd3: w = 14'(v) >>> 1;
                default: w = 14'(v);
            endcase
            return w < -14'sd256 ? -10'sd256 : w > 14'sd256 ? 10'sd256 : w[9:0];
        endfunction
        always_ff @(posedge clk) begin
            automatic logic signed [18:0] dot_ab, dot_cd;
            for (int n = 0; n < 5; n++)
                for (int l = 0; l < 4; l++) begin
                    automatic logic [9:0] v;
                    automatic logic twice, signs, minus;
                    automatic logic [9:0] offset;
                    v = l == 3 ? (alpha1[n].alpha ? ya[n][3] : ya[n][0]) : rgb1[n].alpha ? yc[n][3] : yc[n][l];
                    twice = l == 3 ? alpha1[n].twice : rgb1[n].twice;
                    signs = l == 3 ? alpha1[n].signs : rgb1[n].signs;
                    minus = l == 3 ? alpha2[n].minus : rgb2[n].minus;
                    offset = l == 3 ? alpha2[n].offset : rgb2[n].offset;
                    w2[n][l] <= twice ? {v[8:0], 1'b0} : v;
                    zero2[n][l] <= !signs && v[9];
                    x3[n][l] <= ((w2[n][l] & ~{10{zero2[n][l]}}) ^ {10{minus}}) + offset + 10'(minus);
                end
            dot_ab = 19'(ab4[0]) + 19'(ab4[1]) + 19'(ab4[2]);
            dot_cd = 19'(cd4[0]) + 19'(cd4[1]) + 19'(cd4[2]);
            for (int l = 0; l < 4; l++) begin
                automatic logic [19:0] o4, o5, o6, o7;
                {o4, o5, o6, o7} = l == 3 ? {ao4, ao5, ao6, ao7} : {ro4, ro5, ro6, ro7};
                ab4[l] <= $signed(x3[0][l]) * $signed(x3[1][l]);
                cd4[l] <= $signed(x3[2][l]) * $signed(x3[3][l]);
                ab5[l] <= o4[16] && l != 3 ? dot_ab : 19'(ab4[l]);
                cd5[l] <= o4[17] && l != 3 ? dot_cd : 19'(cd4[l]);
                e4[l] <= x3[4][l];
                e5[l] <= 11'(o4[15] ? 10'sd0 : e4[l]) - (o4[14] ? 11'sd128 : 11'sd0);
                abe6[l] <= 12'((20'(o5[15] && cd_instead5 ? 19'sd0 : ab5[l]) + $signed({e5[l][10], e5[l], 8'd128})) >>> 8);
                // The bias of 1/2 is taken off AB right here, off CD in the next step.
                ab6[l] <= 11'((ab5[l] + (o5[14] ? 19'sd128 - 19'sd32768 : 19'sd128)) >>> 8);
                cd6[l] <= 11'((cd5[l] + 19'sd128) >>> 8);
                ab7[l] <= ab6[l];
                cd7[l] <= cd6[l] - (o6[14] ? 11'sd128 : 11'sd0);
                sum7[l] <= abe6[l] + (o6[15] && !cd_instead6 ? 12'sd0 : 12'(cd6[l]));
                ab8[l] <= scale(12'(ab7[l]), o7[13:12]);
                cd8[l] <= scale(12'(cd7[l]), o7[13:12]);
                sum8[l] <= scale(sum7[l], o7[13:12]);
            end
            cd_instead6 <= cd_instead5;
            for (int k = 0; k < 6; k++)
                for (int l = 0; l < 4; l++)
                    case (l == 3 ? put_alpha[k] : put_rgb[k])
                        2'd0: q9[k][l] <= old8[k][l];
                        2'd1: q9[k][l] <= ab8[l];
                        2'd2: q9[k][l] <= cd8[l];
                        default: q9[k][l] <= sum8[l];
                    endcase
        end
    end
endmodule
