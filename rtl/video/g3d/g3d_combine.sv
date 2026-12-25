// The register combiners. Each pixel has registers of four values from -1
// to 1 (-256 to 256): the interpolated colours, the textures and two spares.
// A stage reads five of them as A to E and writes AB, CD and AB + CD + E
// back. The final combiner works out A * B + (1 - A) * C + D.
//
// There is one general stage. A quad a clock goes through it in 11 clocks; the
// quads of a material with two or three stages go round again, so these get
// a half or a third of the rate. The final combiner takes 10 more. What the
// four pixels have in common, all that follows from the state, is worked out
// once and a clock ahead.
//
// Without FULL there is what the Voodoo's settings are translated to: only
// the sum is written, as it is, to a texture's register or spare 0. There
// are no dot products and no E * F, and the secondary colour is grey. With
// one texture unit there are two stages at most.
module g3d_combine #(
    parameter bit FULL = 1,
    parameter int UNITS = 2
) (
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
    // 1: registers   11: after the stage, for the final combiner it is clock 19
    localparam int ST = 11;                // clocks of a round
    typedef struct packed {
        logic valid, more, more2;          // rounds that follow: one at least, two
        logic [1:0] stage;
    } round_t;
    round_t [ST:1] p;
    wire cquad_t quad10;
    cquad_t quad11;
    wire val_t [3:0] fog10;                 // the fog's alpha
    val_t [3:0] fog1, fog11;
    wire back = p[ST].more;
    wire leaves = p[ST].valid && !back;
    wire cstate_t c0_q, c10_q;
    wire cstate_t c0 = c_part(c0_q, FULL, UNITS), c10 = c_part(c10_q, FULL, UNITS);
    g3d_table #(.W($bits(cstate_t)), .DEPTH(CTX)) contexts (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(back ? quad11.q.ctx : in_quad.q.ctx), .q(c0_q));
    g3d_table #(.W($bits(cstate_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(quad10.q.ctx), .q(c10_q));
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
    wire regs_t [3:0] r11;
    cquad_t quad1;
    always_ff @(posedge clk) begin
        p[ST:2] <= p[ST-1:1];
        p[1] <= back ? round_t'{valid: 1'b1, more: p[ST].more2, more2: 1'b0, stage: p[ST].stage + 2'd1} :
                       round_t'{valid: in_valid, more: in_valid && c0.stages != 0, more2: in_valid && c0.stages[1], stage: 2'd0};
        quad1 <= back ? quad11 : in_quad;
        quad11 <= quad10;
        fog11 <= fog10;
        for (int i = 0; i < 4; i++) begin
            automatic logic [31:0] t0, t1;
            automatic logic half;          // texture 0's alpha is a half or more
            t0 = c0.tex[0] ? in_texel[0][i] : '0;
            t1 = c0.tex[1] ? in_texel[1][i] : '0;
            half = back ? !r11[i].tex0[3][9] && r11[i].tex0[3][8:7] != 0 : t0[31];
            if (back) r1[i] <= r11[i];
            else begin
                r1[i].primary <= color({in_color[i][3], in_color[i][0], in_color[i][1], in_color[i][2]});
                r1[i].secondary <= color({c0.factors && c0.tex[0] ? in_factor[0] : 8'h00, in_color[i][4], in_color[i][5], in_color[i][6]});
                r1[i].tex0 <= color(t0);
                r1[i].tex1 <= color(t1);
                r1[i].spare0 <= {up(t0[31:24]), 30'b0};
                r1[i].spare1 <= {c0.factors && c0.tex[1] ? up(in_factor[1]) : 10'd0, 30'b0};
            end
            if (UNITS == 1) {r1[i].tex1, r1[i].spare1} <= '0;
            if (c0.override && last && half) r1[i].primary[2:0] <= const0[2:0];
            fog1[i] <= back ? fog11[i] : up(in_color[i][7]);
        end
        if (reset) p <= '0;
    end
    g3d_delay #(.W($bits(cquad_t) + 40), .N(ST - 2)) round (.clk, .d({quad1, fog1}), .q({quad10, fog10}));
    g3d_stage #(.FULL(FULL)) stage (.clk, .s(c0.stage[back ? p[ST].stage + 2'd1 : 2'd0]), .const0(c0.const0), .const1(c0.const1), .fogc(c0.fog), .fog(fog1), .r(r1), .q(r11));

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
    wire [3:0] kill29;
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
    g3d_delay #(.W(4), .N(ST + 7)) kd (.clk, .d(kill3), .q(kill29));

    // Final: 20 E, F, G, A to D and the sum of the colours chosen   21 not below 0, E to G or 1 - x
    //        22 E * F   23 rounded   24 A to D: x, that or the sum, or 1 - x of it   25 B - C, C + D
    //        26 times A   27 sum   28 limited   29 8 bits
    arg_t [3:0] af19, af20;                // A to D
    arg_t [2:0] ag19, ag20;                // E F G
    logic [6:0] inv19, inv20;              // G F E D C B A
    logic [3:0] ef19, ef20, sum19, sum20;  // E * F or the sum goes here
    always_ff @(posedge clk) begin
        for (int k = 0; k < 4; k++) begin
            af19[k] <= decode({2'b0, c10.fin0[k][5:0]}, c10.const0, c10.const1, c10.fog);
            inv19[k] <= c10.fin0[k][5];
            ef19[k] <= FULL && c10.fin0[k][4:0] == 5'd15;
            sum19[k] <= FULL && c10.fin0[k][4:0] == 5'd14;
        end
        for (int k = 0; k < 3; k++) begin
            ag19[k] <= decode({2'b0, c10.fin1[k][5:0]}, c10.const0, c10.const1, c10.fog);
            inv19[4 + k] <= c10.fin1[k][5];
        end
        {af20, ag20, inv20, ef20, sum20} <= {af19, ag19, inv19, ef19, sum19};
    end
    wire [3:0] ef23, sum23, inv23;
    wire [3:0] ef23_q, sum23_q;
    assign {ef23, sum23} = {ef23_q & {4{FULL}}, sum23_q & {4{FULL}}};
    g3d_delay #(.W(12), .N(3)) xd (.clk, .d({ef20, sum20, inv20[3:0]}), .q({ef23_q, sum23_q, inv23}));
    wire cquad_t q28;
    g3d_delay #(.W($bits(cquad_t)), .N(9)) qd (.clk, .d(quad11), .q(q28));
    // x or 256 - x, for 0 to 256: this, and `less` added by g3d_plus1
    function automatic logic [8:0] or_not(input logic [8:0] x, input logic less);
        return {x[8], x[7:0] ^ {8{less}}};
    endfunction
    function automatic logic [7:0] byte_of(input logic [8:0] x);
        return 8'(x - 9'(x > 9'd128));
    endfunction
    wire [3:0][3:0][7:0] out_argb;
    cquad_t out_c;
    assign out = '{c: out_c, argb: out_argb, kill: kill29};
    for (genvar i = 0; i < 4; i++) begin : pixel
        wire val_t [3:0][3:0] ya;          // A to D: b g r a
        wire val_t [2:0][3:0] yg;          // E F G
        for (genvar k = 0; k < 4; k++) begin : abcd
            g3d_pick p (.clk, .a(af19[k]), .r(r11[i]), .fog(fog11[i]), .y(ya[k]));
        end
        for (genvar k = 0; k < 3; k++) begin : efg
            g3d_pick p (.clk, .a(ag19[k]), .r(r11[i]), .fog(fog11[i]), .y(yg[k]));
        end
        function automatic logic [8:0] positive(input val_t x);
            return x[8:0] & {9{!x[9]}};
        endfunction
        logic signed [10:0] sum20s [3];
        logic [3:0][7:0] argb;
        assign out_argb[i] = argb;
        logic [2:0][8:0] sum21, e21, f21;
        logic [3:0][2:0][8:0] x21, x24;
        wire [3:0][2:0][8:0] x23;
        wire [2:0][8:0] sum23v;
        logic [8:0] g21;
        wire [8:0] g28;
        (* use_dsp = "yes" *) logic [17:0] ef22 [3], ef23p [3];
        logic [2:0][8:0] s28;
        logic [9:0] cd25 [3];
        g3d_delay #(.W(108), .N(2)) x23d (.clk, .d(x21), .q(x23));
        g3d_delay #(.W(27), .N(2)) s23d (.clk, .d(sum21), .q(sum23v));
        g3d_delay #(.W(9), .N(7)) gd (.clk, .d(g21), .q(g28));
        logic signed [20:0] s27 [3];
        logic [2:0][8:0] e20, f20;
        logic [3:0][2:0][8:0] x23n;
        wire [2:0][8:0] e20p, f20p;
        wire [3:0][2:0][8:0] x23p;
        wire [8:0] g20p;
        always_comb
            for (int l = 0; l < 3; l++) begin
                e20[l] = or_not(positive(ag20[0].alpha ? yg[0][3] : yg[0][l]), inv20[4]);
                f20[l] = or_not(positive(ag20[1].alpha ? yg[1][3] : yg[1][l]), inv20[5]);
                for (int k = 0; k < 4; k++) x23n[k][l] = or_not(ef23[k] ? ef23p[l][16:8] : sum23[k] ? sum23v[l] : x23[k][l], inv23[k]);
            end
        g3d_plus1 #(.W(9)) gp (.d(or_not(positive(ag20[2].alpha ? yg[2][3] : yg[2][0]), inv20[6])), .one(inv20[6]), .q(g20p));
        for (genvar l = 0; l < 3; l++) begin : products
            g3d_plus1 #(.W(9)) ep (.d(e20[l]), .one(inv20[4]), .q(e20p[l]));
            g3d_plus1 #(.W(9)) fp (.d(f20[l]), .one(inv20[5]), .q(f20p[l]));
            for (genvar k = 0; k < 4; k++) begin : args
                g3d_plus1 #(.W(9)) xp (.d(x23n[k][l]), .one(inv23[k]), .q(x23p[k][l]));
            end
            always_ff @(posedge clk) begin
                ef22[l] <= e21[l] * f21[l];
                ef23p[l] <= ef22[l] + 18'd128;
            end
            g3d_presub #(.W(21), .INPUT(0)) p (
                .clk, .d(11'(x24[1][l])), .a(11'(x24[2][l])), .minus(1'b1), .zero(1'b0), .b(10'(x24[0][l])), .c({3'b0, cd25[l], 8'd128}), .q(s27[l])
            );
        end
        always_ff @(posedge clk) begin
            for (int l = 0; l < 3; l++) begin
                sum20s[l] <= 11'($signed({1'b0, positive(r11[i].spare0[l])})) + 11'($signed({1'b0, positive(r11[i].secondary[l])}));
                sum21[l] <= sum20s[l] > 11'sd256 ? 9'd256 : sum20s[l][8:0];
                {e21[l], f21[l]} <= {e20p[l], f20p[l]};
                for (int k = 0; k < 4; k++) begin
                    x21[k][l] <= positive(af20[k].alpha ? ya[k][3] : ya[k][l]);
                    x24[k][l] <= x23p[k][l];
                end
                cd25[l] <= 10'(x24[2][l]) + 10'(x24[3][l]);
                s28[l] <= s27[l][20] ? 9'd0 : s27[l][19:16] != 0 ? 9'd256 : {1'b0, s27[l][15:8]};
                argb[l] <= byte_of(s28[l]);
            end
            g21 <= g20p;
            argb[3] <= byte_of(g28);
        end
    end
    always_ff @(posedge clk) out_c <= q28;
    logic [28:20] v;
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
            case (l == 3 ? a.asel : a.sel)
                3'd0: y[l] <= r.primary[l];
                3'd1: y[l] <= r.secondary[l];
                3'd2: y[l] <= r.tex0[l];
                3'd3: y[l] <= r.tex1[l];
                3'd4: y[l] <= r.spare0[l];
                3'd5: y[l] <= r.spare1[l];
                3'd6: y[l] <= a.k[l];
                default: y[l] <= l == 3 ? fog : 'x;
            endcase
endmodule

// A general stage for the four pixels, 10 clocks from r to q:
//   1 sources   2 alpha instead, times 2   3 mapped   4 products   5 rounded
//   6 dot products   7 sums, bias   8 scaled   9 limited   10 written
// A sum that is AB or CD, whichever spare 0's alpha chooses, is not worked
// out: the register takes that product instead.
// The state comes a clock before the registers.
module g3d_stage #(
    parameter bit FULL = 1
) (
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
    logic [19:0] ro0, ao0;
    arg_t [4:0] rgb0, rgb1, rgb2, alpha0, alpha1, alpha2;           // A to E
    wire [4:0][7:0] rgbin = {s.rgbplus, s.rgbin}, ain = {s.aplus, s.ain};
    always_ff @(posedge clk) begin
        for (int n = 0; n < 5; n++) begin
            rgb0[n] <= decode(rgbin[n], const0, const1, fogc);
            alpha0[n] <= decode(ain[n], const0, const1, fogc);
        end
        {rgb2, rgb1, alpha2, alpha1} <= {rgb1, rgb0, alpha1, alpha0};
        // The bias of 1/2 for the sum is taken off E
        rgb1[4].offset <= rgb0[4].offset - {2'b0, ro0[14], 7'b0};
        alpha1[4].offset <= alpha0[4].offset - {2'b0, ao0[14], 7'b0};
    end
    always_ff @(posedge clk) {ro0, ao0} <= {s.rgbout, s.aout};
    localparam logic [39:0] KEPT = FULL ? '1 : {2{20'h00f00}};             // only the sum's register
    wire [39:0] side3_q, side5_q, side6_q, side7_q;
    wire [19:0] ro3, ao3, ro5, ao5, ro6, ao6, ro7, ao7;
    assign {ro3, ao3} = side3_q & KEPT;
    assign {ro5, ao5} = side5_q & KEPT;
    assign {ro6, ao6} = side6_q & KEPT;
    assign {ro7, ao7} = side7_q & KEPT;
    g3d_delay #(.W(40), .N(3)) side3 (.clk, .d({ro0, ao0}), .q(side3_q));
    g3d_delay #(.W(40), .N(2)) side5 (.clk, .d({ro3, ao3}), .q(side5_q));
    g3d_delay #(.W(40), .N(1)) side6 (.clk, .d({ro5, ao5}), .q(side6_q));
    g3d_delay #(.W(40), .N(1)) side7 (.clk, .d({ro6, ao6}), .q(side7_q));
    // Which value a register takes: 0 its old one, 1 AB, 2 CD, 3 the sum
    localparam logic [5:0][3:0] NUMBER = {4'd13, 4'd12, 4'd9, 4'd8, 4'd5, 4'd4};
    logic [5:0][1:0] put_rgb8, put_alpha8;
    logic either_rgb8, either_alpha8;
    function automatic logic [1:0] put(input logic [3:0] me, input logic [19:0] o);
        return o[11:8] == me ? 2'd3 : o[7:4] == me ? 2'd2 : o[3:0] == me ? 2'd1 : 2'd0;
    endfunction
    always_ff @(posedge clk) begin
        for (int k = 0; k < 6; k++) begin
            put_rgb8[k] <= put(NUMBER[k], ro7);
            put_alpha8[k] <= put(NUMBER[k], ao7);
            if (!FULL && (k < 2 || k == 5)) {put_rgb8[k], put_alpha8[k]} <= '0;
        end
        {either_rgb8, either_alpha8} <= {ro7[15], ao7[15]};
    end

    for (genvar i = 0; i < 4; i++) begin : pixel
        wire val_t [4:0][3:0] yc, ya;      // argument, channel
        for (genvar n = 0; n < 5; n++) begin : arg
            g3d_pick pc (.clk, .a(rgb0[n]), .r(r[i]), .fog(fog[i]), .y(yc[n]));
            g3d_pick pa (.clk, .a(alpha0[n]), .r(r[i]), .fog(fog[i]), .y(ya[n]));      // (green and red are not used)
        end
        // A and C are mapped in the DSP slice that multiplies them by B or D
        logic [4:0][3:0][9:0] v1, w2, x2;
        logic [4:0][3:0] zero1, zero2;
        logic [3:0][9:0] e3;
        wire [3:0][9:0] e6;
        wire signed [20:0] ab5 [4], cd5 [4];
        logic signed [10:0] ab6 [4], cd6 [4], ab7 [4], cd7 [4];
        logic signed [11:0] sum7 [4];
        logic signed [13:0] ab8 [4], cd8 [4], sum8 [4];
        val_t ab9 [4], cd9 [4], sum9 [4];
        wire regs_t r9;
        reg_t [5:0] q10;                   // in the order of NUMBER
        wire reg_t secondary9 = FULL ? r9.secondary : {r9.secondary[3], {3{r9.secondary[0]}}};
        wire reg_t [5:0] old9 = {r9.spare1, r9.spare0, r9.tex1, r9.tex0, secondary9, r9.primary};
        assign q[i] = '{primary: q10[0], secondary: q10[1], tex0: q10[2], tex1: q10[3], spare0: q10[4], spare1: q10[5]};
        wire cd_instead8;                  // where spare 0's alpha is below a half
        logic [5:0][1:0] put_rgb, put_alpha;
        function automatic logic [1:0] choose(input logic [1:0] p, input logic either, input logic cd);
            return p == 2'd3 && either ? (cd ? 2'd2 : 2'd1) : p;
        endfunction
        g3d_delay #(.W($bits(regs_t)), .N(9)) rd (.clk, .d(r[i]), .q(r9));
        g3d_delay #(.W(1), .N(8)) md (.clk, .d(r[i].spare0[3] < 10'sd128), .q(cd_instead8));
        g3d_delay #(.W(40), .N(3)) ed (.clk, .d(e3), .q(e6));
        for (genvar l = 0; l < 4; l++) begin : products
            // The rounding of a dot product comes with the first of its three
            wire [19:0] o3 = l == 3 ? ao3 : ro3;
            wire arg_t a1 = l == 3 ? alpha1[0] : rgb1[0], c1 = l == 3 ? alpha1[2] : rgb1[2];
            wire [10:0] a = a1.twice ? {v1[0][l], 1'b0} : 11'($signed(v1[0][l])), c = c1.twice ? {v1[2][l], 1'b0} : 11'($signed(v1[2][l]));
            g3d_presub #(.W(21), .INPUT(1)) ab (
                .clk, .a, .d(11'($signed(a1.offset))), .minus(a1.minus), .zero(zero1[0][l]), .b(x2[1][l]), .c(21'(l == 1 || l == 2 ? !o3[16] : 1'b1) << 7), .q(ab5[l])
            );
            g3d_presub #(.W(21), .INPUT(1)) cd (
                .clk, .a(c), .d(11'($signed(c1.offset))), .minus(c1.minus), .zero(zero1[2][l]), .b(x2[3][l]), .c(21'(l == 1 || l == 2 ? !o3[17] : 1'b1) << 7), .q(cd5[l])
            );
        end
        function automatic logic signed [13:0] scale(input logic signed [11:0] v, input logic [1:0] by);
            case (by)
                2'd1: return 14'(v) <<< 1;
                2'd2: return 14'(v) <<< 2;
                2'd3: return 14'(v) >>> 1;
                default: return 14'(v);
            endcase
        endfunction
        function automatic val_t limit(input logic signed [13:0] w);           // to -256 and 256
            logic over;
            over = w[13:8] != {6{w[13]}};
            return {w[13], w[13] || over, over ? 8'd0 : w[7:0]};
        endfunction
        always_comb
            for (int n = 0; n < 5; n++)
                for (int l = 0; l < 4; l++) begin
                    automatic logic minus;
                    automatic logic [9:0] offset;
                    v1[n][l] = l == 3 ? (alpha1[n].alpha ? ya[n][3] : ya[n][0]) : rgb1[n].alpha ? yc[n][3] : yc[n][l];
                    zero1[n][l] = !(l == 3 ? alpha1[n].signs : rgb1[n].signs) && v1[n][l][9];
                    minus = l == 3 ? alpha2[n].minus : rgb2[n].minus;
                    offset = l == 3 ? alpha2[n].offset : rgb2[n].offset;
                    x2[n][l] = 10'(({(w2[n][l] & ~{10{zero2[n][l]}}) ^ {10{minus}}, minus} + {offset[9:7], 7'b0, minus}) >> 1);
                end
        always_ff @(posedge clk) begin
            automatic logic signed [20:0] dot_ab, dot_cd;
            for (int n = 0; n < 5; n++)
                for (int l = 0; l < 4; l++) begin
                    w2[n][l] <= (l == 3 ? alpha1[n].twice : rgb1[n].twice) ? {v1[n][l][8:0], 1'b0} : v1[n][l];
                    zero2[n][l] <= zero1[n][l];
                end
            e3 <= x2[4];
            dot_ab = ab5[0] + ab5[1] + ab5[2];
            dot_cd = cd5[0] + cd5[1] + cd5[2];
            for (int l = 0; l < 4; l++) begin
                automatic logic [19:0] o5, o6, o7;
                {o5, o6, o7} = l == 3 ? {ao5, ao6, ao7} : {ro5, ro6, ro7};
                ab6[l] <= o5[16] && l != 3 ? dot_ab[18:8] : ab5[l][18:8];
                cd6[l] <= o5[17] && l != 3 ? dot_cd[18:8] : cd5[l][18:8];
                ab7[l] <= {ab6[l][10:7] - 4'(o6[14]), ab6[l][6:0]};
                cd7[l] <= {cd6[l][10:7] - 4'(o6[14]), cd6[l][6:0]};
                sum7[l] <= 12'(ab6[l]) + 12'(cd6[l]) + 12'($signed(e6[l]));
                ab8[l] <= scale(12'(ab7[l]), o7[13:12]);
                cd8[l] <= scale(12'(cd7[l]), o7[13:12]);
                sum8[l] <= scale(sum7[l], o7[13:12]);
                {ab9[l], cd9[l], sum9[l]} <= {limit(ab8[l]), limit(cd8[l]), limit(sum8[l])};
            end
            for (int k = 0; k < 6; k++) begin
                put_rgb[k] <= choose(put_rgb8[k], either_rgb8, cd_instead8);
                put_alpha[k] <= choose(put_alpha8[k], either_alpha8, cd_instead8);
            end
            for (int k = 0; k < 6; k++)
                for (int l = 0; l < 4; l++)
                    case (l == 3 ? put_alpha[k] : put_rgb[k])
                        2'd0: q10[k][l] <= old9[k][l];
                        2'd1: q10[k][l] <= ab9[l];
                        2'd2: q10[k][l] <= cd9[l];
                        default: q10[k][l] <= sum9[l];
                    endcase
        end
    end
endmodule
