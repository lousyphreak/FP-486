// A texture unit: four bilinear samples a clock, one quad. Trilinear quads
// take two.
//
//   Coordinates   (perspective) s/w and t/w through a reciprocal per pixel,
//                 the level of detail from the differences within the quad
//   Addresses     a quad's 16 texels lie in 4x4 texel blocks. Blocks with
//                 even and odd coordinates are in different tag banks, so
//                 that any 2x2 neighbours are looked up in one clock. Quads
//                 whose pixels are further apart take several.
//   Cache         128 blocks of texels in 32 bits. A miss is requested when
//                 it is found; the quads wait in a queue until its texels
//                 are there, and others are looked up in the meantime.
//   Filter        three steps of linear interpolation
//
// A Voodoo's textures (`voodoo`) differ in the coordinates, the level (between
// two limits, the next smaller one if only every other level is there) and the
// place of the texels: sim/g3d_voodoo_tex.h describes it. Their levels are not
// blended; the level's fraction, or a factor for detail textures, goes along
// with the texels instead.
module g3d_tmu #(
    parameter int UNIT = 0,
    parameter int SETB = 4                 // log2 of a bank's sets of two blocks
) (
    input  wire clk, reset,
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::tstate_t ctx,
    input  wire palette_we,
    input  wire [9:0] palette_addr,         // bank, entry
    input  wire [31:0] palette_data,
    input  wire invalidate,                // while empty
    // Quads
    output wire in_room,
    input  wire in_accept,                 // one has been promised; it comes a few clocks later
    input  wire in_valid,
    input  wire [g3d_pkg::CTXW-1:0] in_ctx,
    input  wire [3:0] in_cov,
    input  wire [3:0][3:0][25:0] in_coord,
    input  wire [3:0][25:0] in_w,
    input  wire [7:0] in_exp, in_exp_q, in_exp_w,         // of s, t and r; of q as a divisor of its own; of w
    output wire out_valid,
    output wire [3:0][31:0] out_texel,
    output wire [7:0] out_factor,          // of the quad: the level's fraction or the detail's
    input  wire out_pop,
    // Memory
    output logic rd_valid,
    input  wire rd_ready,
    output logic [27:4] rd_line,
    output logic [4:0] rd_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    output wire looked_up, missed,         // for the counters: a quad's texels, not all in the cache
    output wire idle
);
    import g3d_pkg::*;
    typedef logic signed [31:0] coord_t;   // texels, 24.8

    wire tstate_t s0;
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(in_ctx), .q(s0));

    // ======================================================== coordinates
    //   1 inputs      2 magnitudes    3 divisor chosen   4 its top bit    5 normalized
    //   6-7 table     8 product       9 reciprocal       10-13 products   14-15 shifted    16 cube centre
    //   17 pairs      18 differences  19 magnitudes      20 sorted        21 lengths       22 longest
    //   23 top bit    24 lod          25 biased          26 limited           27 level        28-29 detail factor
    localparam int CP = 29;
    logic [CP:1] cv;
    tstate_t s1;
    logic [3:0] cov1;
    logic [3:0][3:0][25:0] a1;
    logic [3:0][25:0] w1;
    logic signed [9:0] de1, deq1;
    always_ff @(posedge clk) begin
        cv <= reset ? '0 : {cv[CP-1:1], in_valid};
        s1 <= s0;
        cov1 <= in_cov;
        a1 <= in_coord;
        w1 <= in_w;
        de1 <= $signed({2'b0, in_exp}) - $signed({2'b0, in_exp_w});
        deq1 <= $signed({2'b0, in_exp}) - $signed({2'b0, in_exp_q});
    end
    wire tstate_t s2, s5, s12, s15, s24;
    tstate_t s2x, s25, s26, s27, s28;
    always_comb begin
        s2x = s2;
        if (s2.voodoo) {s2x.logw, s2x.logh} = '0;          // its coordinates are in texels already
    end
    g3d_delay #(.W($bits(tstate_t)), .N(1)) sd2 (.clk, .d(s1), .q(s2));
    g3d_delay #(.W($bits(tstate_t)), .N(3)) sd5 (.clk, .d(s2x), .q(s5));
    g3d_delay #(.W($bits(tstate_t)), .N(7)) sd12 (.clk, .d(s5), .q(s12));
    g3d_delay #(.W($bits(tstate_t)), .N(3)) sd15 (.clk, .d(s12), .q(s15));
    g3d_delay #(.W($bits(tstate_t)), .N(9)) sd24 (.clk, .d(s15), .q(s24));
    always_ff @(posedge clk) {s25, s26, s27, s28} <= {s24, s25, s26, s27};
    wire [CTXW-1:0] ctx_end;
    g3d_delay #(.W(CTXW), .N(CP)) xd (.clk, .d(in_ctx), .q(ctx_end));
    wire [3:0] cov_end;
    g3d_delay #(.W(4), .N(CP)) vd (.clk, .d(in_cov), .q(cov_end));

    coord_t u16 [4], v16 [4];
    logic [3:0][2:0] face3;
    wire [3:0][2:0] face16;
    g3d_delay #(.W(12), .N(13)) fd (.clk, .d(face3), .q(face16));
    wire [3:0][9:0] m5_index;
    wire [3:0][31:0] reciprocal7;
    for (genvar i = 0; i < 4; i += 2) begin : reciprocals
        g3d_reciprocals rom (.clk, .a0(m5_index[i]), .a1(m5_index[i + 1]), .q0(reciprocal7[i]), .q1(reciprocal7[i + 1]));
    end
    for (genvar i = 0; i < 4; i++) begin : pixel
        // 2, 3: the divisor and the cube's face
        logic [25:0] as, at, ar;
        logic signed [25:0] s_2, t_2, r_2, w_2;
        logic signed [9:0] de2, de3, de4, de5;
        logic signed [26:0] sc3, tc3;
        logic [24:0] den3, den4, m5;
        logic [4:0] top4, top5;
        wire signed [25:0] q_or_w = s1.proj || s1.own_q ? $signed(a1[i][3]) : $signed(w1[i]);
        function automatic logic [25:0] magnitude(input logic signed [25:0] x);
            return x[25] ? -x : x;
        endfunction
        function automatic logic [24:0] limited(input logic [25:0] x);       // unsigned
            return x[25] ? 25'h1ffffff : x == 0 ? 25'd1 : x[24:0];
        endfunction
        logic [4:0] top3;
        always_comb begin
            top3 = '0;
            for (int k = 0; k < 25; k++) if (den3[k]) top3 = 5'(k);
        end
        always_ff @(posedge clk) begin
            as <= magnitude(a1[i][0]);
            at <= magnitude(a1[i][1]);
            ar <= magnitude(a1[i][2]);
            {s_2, t_2, r_2} <= {a1[i][0], a1[i][1], a1[i][2]};
            w_2 <= q_or_w;
            de2 <= s1.own_q ? deq1 : s1.cube || s1.proj ? '0 : de1;
            // 3
            de3 <= de2;
            if (!s2.cube) begin
                den3 <= w_2[25] ? 25'd1 : limited(w_2);
                {sc3, tc3} <= s2.positive && w_2[25] ? '0 : {27'(s_2), 27'(t_2)};
                face3[i] <= '0;
            end else if (ar >= as && ar >= at) begin
                den3 <= limited(ar);
                face3[i] <= r_2[25] ? 3'd5 : 3'd4;
                sc3 <= r_2[25] ? -27'(s_2) : 27'(s_2);
                tc3 <= -27'(t_2);
            end else if (at >= as) begin
                den3 <= limited(at);
                face3[i] <= t_2[25] ? 3'd3 : 3'd2;
                sc3 <= 27'(s_2);
                tc3 <= t_2[25] ? -27'(r_2) : 27'(r_2);
            end else begin
                den3 <= limited(as);
                face3[i] <= s_2[25] ? 3'd1 : 3'd0;
                sc3 <= s_2[25] ? 27'(r_2) : -27'(r_2);
                tc3 <= -27'(t_2);
            end
            // 4, 5
            {den4, top4, de4} <= {den3, top3, de3};
            m5 <= den4 << (5'd24 - top4);
            {top5, de5} <= {top4, de4};
        end
        // 6, 7: 1 / m
        wire [31:0] t7 = reciprocal7[i];
        assign m5_index[i] = m5[23:14];
        wire [9:0] f7;
        g3d_delay #(.W(10), .N(2)) f7d (.clk, .d(m5[13:4]), .q(f7));
        (* use_dsp = "yes" *) logic [20:0] p8;
        logic [20:0] r8, r9;
        always_ff @(posedge clk) begin
            p8 <= t7[10:0] * f7;
            r8 <= t7[31:11];
            r9 <= r8 - 21'(p8[20:10]);
        end
        // 10-13: times the coordinate
        wire signed [26:0] sc9, tc9;
        g3d_delay #(.W(54), .N(6)) cd9 (.clk, .d({sc3, tc3}), .q({sc9, tc9}));
        wire signed [47:0] ps13, pt13;
        g3d_mul27x21 ms (.clk, .a(sc9), .b(r9), .q(ps13));
        g3d_mul27x21 mt (.clk, .a(tc9), .b(r9), .q(pt13));
        // 14, 15: shifted to texels
        wire [4:0] top12;
        wire signed [9:0] de12;
        g3d_delay #(.W(15), .N(7)) td12 (.clk, .d({top5, de5}), .q({top12, de12}));
        logic signed [10:0] shu13, shv13;
        logic [5:0] nu14, nv14;
        coord_t u15, v15;
        logic signed [47:0] u14, v14;
        logic [1:0] ru14, rv14;
        logic [1:0] su14, sv14;
        function automatic logic [5:0] shift_of(input logic signed [10:0] x);
            return x < 0 ? 6'd0 : x > 47 ? 6'd47 : x[5:0];
        endfunction
        wire [5:0] nu13 = shift_of(shu13), nv13 = shift_of(shv13);
        always_ff @(posedge clk) begin
            shu13 <= 11'sd12 + 11'($signed({1'b0, top12})) - 11'(de12) - 11'($signed({1'b0, s12.logw})) + 11'($signed({1'b0, s12.cube}));
            shv13 <= 11'sd12 + 11'($signed({1'b0, top12})) - 11'(de12) - 11'($signed({1'b0, s12.logh})) + 11'($signed({1'b0, s12.cube}));
            u14 <= ps13 >>> {nu13[5:3], 3'b0};
            v14 <= pt13 >>> {nv13[5:3], 3'b0};
            {nu14, nv14} <= {nu13, nv13};
            u15 <= 32'(u14 >>> nu14[2:0]);
            v15 <= 32'(v14 >>> nv14[2:0]);
            u16[i] <= u15 + (s15.cube ? 32'd128 << s15.logw : 32'd0);
            v16[i] <= v15 + (s15.cube ? 32'd128 << s15.logh : 32'd0);
        end
    end

    // Level of detail. Differences count only within one face of a cube.
    logic [3:0][31:0] from17, to17, d19;   // u along x, v along x, u along y, v along y
    logic signed [31:0] d18 [4];
    logic [3:0] on17, on18;
    logic [1:0][31:0] hi20, lo20;
    logic [1:0][30:0] len21;
    logic [30:0] rho22, rho23;
    logic [4:0] top22, top23;
    logic signed [14:0] lod24, lod25;
    logic none23;
    always_comb begin
        top22 = '0;
        for (int k = 0; k < 31; k++) if (rho22[k]) top22 = 5'(k);
    end
    wire [30:0] mantissa23 = rho23 << (5'd30 - top23);
    logic [11:0] low25, high25, lod26;
    wire below25 = lod25 < $signed({3'b0, low25}), above25 = lod25 > $signed({3'b0, high25});
    logic linear26, linear27, two27, turn27;
    logic [3:0] level27;
    logic [7:0] frac27;
    wire [3:0] nearest26 = 4'((12'(lod26[11:7]) + 12'd1) >> 1);
    wire missing26 = s26.split && lod26[8] != s26.odd;
    logic signed [14:0] near27;            // how much nearer than the detail's limit
    logic [12:0] near28;
    logic turn28;
    logic [7:0] frac28, frac29;
    logic [5:0] side28, side29;
    function automatic logic [11:0] limit(input logic [5:0] l);            // 4.2, at most 8
        return l > 6'd32 ? 12'h800 : {l, 6'b0};
    endfunction
    always_ff @(posedge clk) begin
        automatic logic px, py;
        px = face16[0] == face16[1];
        py = face16[0] == face16[2];
        from17 <= {py ? v16[0] : v16[1], py ? u16[0] : u16[1], px ? v16[0] : v16[2], px ? u16[0] : u16[2]};
        to17 <= {py ? v16[2] : v16[3], py ? u16[2] : u16[3], px ? v16[1] : v16[3], px ? u16[1] : u16[3]};
        on17 <= {{2{py || face16[1] == face16[3]}}, {2{px || face16[2] == face16[3]}}};
        on18 <= on17;
        for (int k = 0; k < 4; k++) begin
            d18[k] <= to17[k] - from17[k];
            d19[k] <= !on18[k] ? '0 : d18[k][31] ? -d18[k] : d18[k];
        end
        for (int k = 0; k < 2; k++) begin
            automatic logic more;
            automatic logic [32:0] sum;
            more = d19[2*k] > d19[2*k + 1];
            hi20[k] <= more ? d19[2*k] : d19[2*k + 1];
            lo20[k] <= more ? d19[2*k + 1] : d19[2*k];
            sum = 33'(hi20[k]) + 33'((34'(lo20[k]) + {1'b0, lo20[k], 1'b0}) >> 3);
            len21[k] <= sum[32:31] != 0 ? '1 : sum[30:0];
        end
        rho22 <= len21[0] > len21[1] ? len21[0] : len21[1];
        {rho23, top23, none23} <= {rho22, top22, rho22 == 0};
        lod24 <= none23 ? -15'sd2048 : $signed({2'b0, top23, mantissa23[29:22]}) - 15'sd2048;
        lod25 <= lod24 + 15'($signed({s24.bias, 4'b0}));
        low25 <= s24.voodoo ? limit(s24.lodmin) : '0;
        high25 <= s24.voodoo ? limit(s24.lodmax) : {s24.maxlevel, 8'b0};
        // 26
        lod26 <= below25 ? low25 : above25 ? high25 : lod25[11:0];
        linear26 <= (s25.voodoo ? below25 : lod25 <= 0) ? s25.maglin : s25.minlin;
        // 27
        linear27 <= linear26;
        level27 <= s26.voodoo ? lod26[11:8] + 4'(missing26) : s26.mip == 2'd0 ? '0 : s26.mip == 2'd1 ? nearest26 : lod26[11:8];
        two27 <= !s26.voodoo && s26.mip == 2'd2 && lod26[7:0] != 0;
        turn27 <= s26.flip && lod26[8];
        frac27 <= s26.voodoo || s26.mip == 2'd2 ? lod26[7:0] : '0;
        near27 <= $signed({s26.tdetail[13], s26.tdetail[13:8], 8'b0}) - $signed({3'b0, lod26});
        // 28, 29
        near28 <= near27 < 0 ? '0 : 13'((20'(near27[12:0]) << s27.tdetail[16:14]) >> 8);
        {frac28, turn28} <= {frac27, turn27};
        frac29 <= (!s28.voodoo || !s28.detail ? frac28 : near28 > 13'(s28.tdetail[7:0]) ? s28.tdetail[7:0] : near28[7:0]) ^ {8{s28.voodoo && turn28}};
        {side29, side28} <= {side28, level27, linear27, two27};
    end

    // The queue between the coordinates and the addresses holds all quads
    // that were let in.
    typedef struct packed {
        logic [CTXW-1:0] ctx;
        logic [3:0] cov;
        logic [3:0][31:0] u, v;
        logic [3:0][2:0] face;
        logic [3:0] level;
        logic [7:0] frac;                  // to the next level, or the factor for the combiners
        logic linear;
        logic two;                         // levels
    } sample_t;
    localparam int QD = 64;
    sample_t sample_in;
    wire sample_t sample;
    wire sample_valid;
    logic sample_pop;
    logic [6:0] promised;
    assign in_room = promised < 7'(QD - 1);
    logic [3:0][31:0] u16p, v16p;
    always_comb for (int i = 0; i < 4; i++) {u16p[i], v16p[i]} = {u16[i], v16[i]};
    g3d_delay #(.W(268), .N(CP - 16)) uvd (.clk, .d({u16p, v16p, face16}), .q({sample_in.u, sample_in.v, sample_in.face}));
    assign {sample_in.ctx, sample_in.cov, sample_in.level, sample_in.linear, sample_in.two, sample_in.frac} = {ctx_end, cov_end, side29, frac29};
    g3d_fifo #(.W($bits(sample_t)), .DEPTH(QD)) samples (
        .clk, .reset, .push(cv[CP]), .din(sample_in), .pop(sample_pop), .dout(sample), .valid(sample_valid), .full(), .count()
    );
    always_ff @(posedge clk)
        if (reset) promised <= '0;
        else promised <= promised + 7'(in_accept) - 7'(sample_pop);

    // =========================================================== addresses
    //   1 level sizes   2 scaled   3 half a texel back   4 wrapped   5 bank's coordinates
    //   6 pixels compared   7 (loop) pixels that go together   8-9 address   10 tags
    wire adv;                              // the pipeline from 1 to 7 moves
    logic second;                          // the quad's second level is next
    assign sample_pop = adv && sample_valid && (!sample.two || second);
    typedef struct packed {
        logic [CTXW-1:0] ctx;
        logic [3:0] cov;
        logic [3:0][2:0] face;
        logic linear;
        logic two, second;                 // of two levels
        logic [7:0] frac;
        logic [3:0] ba, bb;                // log2 of the level's size in blocks
        logic [4:0] top;                   // and of a face with all levels, less one
        logic [24:0] first;                // the level's first block
    } side_t;
    // A level of a Voodoo texture
    typedef struct packed {
        logic on;
        logic narrow;                      // less than 4 texels wide
        logic half;                        // in the upper half of 8 bytes
        logic [1:0] size;                  // of a block: 8 bytes << size
        logic [14:0] first;                // block
    } vlevel_t;
    logic [6:1] av;
    side_t b1, b2, b3, b4, b5, b6;
    tstate_t t1, t2, t3, t4;
    logic [3:0] level1, lw1, lh1, lw2, lh2, lw3, lh3, su1, sv1;
    logic [3:0][31:0] u1, v1;
    logic signed [31:0] u2 [4], v2 [4], u3 [4], v3 [4];
    logic [3:0][14:0] uu0, uu1, vv0, vv1;  // wrapped texel coordinates
    logic [3:0][7:0] fu4, fv4, fu5, fv5, fu6, fv6;
    logic [7:0] before2;                   // larger levels that are there
    logic [1:0] aspect2;
    logic [16:0] start3, start_of2;        // of the level, in texels
    vlevel_t vl3, vl4, vl5, vl6, vl8;
    always_comb begin
        start_of2 = '0;
        for (int a = 0; a < 4; a++) for (int k = 0; k < 8; k++)
            if (aspect2 == 2'(a) && before2[k]) start_of2 |= level_size(2'(a), 4'(k));
    end
    function automatic logic two_bytes(input tstate_t x);
        return x.fmt4 ? x.fmt[3:0] == 4'd3 || x.fmt[3:0] == 4'd4 || x.fmt[3:0] == 4'd5
                      : x.fmt == 4'd1 || x.fmt == 4'd2 || x.fmt == 4'd3 || x.fmt == 4'd6;
    endfunction
    function automatic logic [3:0] less(input logic [3:0] a, input logic [4:0] b);
        return 5'(a) > b ? 4'(5'(a) - b) : 4'd0;
    endfunction
    function automatic logic [14:0] wrap(input logic signed [24:0] c, input logic [3:0] lg, input logic [1:0] how);
        logic [14:0] mask;
        logic [24:0] top;
        mask = 15'((16'd1 << lg) - 16'd1);
        top = 25'(c) >> lg;                // what lies above the size
        if (how == 2'd1) return c < 0 ? 15'd0 : top != 0 ? mask : c[14:0];
        if (how == 2'd2 && top[0]) return ~c[14:0] & mask;
        return c[14:0] & mask;
    endfunction
    // 5: per pixel, the texels in the even and odd columns and rows
    logic [3:0][1:0][14:0] col5, row5, col6, row6;
    logic [3:0][1:0] sx5, sy5, sx6, sy6;   // parity of the two columns and rows that are filtered
    logic [3:0][1:0] bxu5, byu5;           // the even or odd block column (row) is in use
    logic [3:0][1:0][12:0] bx5, by5, bx6, by6;
    logic [3:0][3:0] use6;
    logic [3:0][3:0][3:0] same6;           // pixels i and j want the same block of a bank
    wire tstate_t sample_ctx;
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(sample.ctx), .q(sample_ctx));
    wire [4:0] level0 = 5'(sample.level) + 5'(second);
    always_ff @(posedge clk) if (adv) begin
        // 1
        t1 <= sample_ctx;
        lw1 <= less(sample_ctx.logw, level0);
        lh1 <= less(sample_ctx.logh, level0);
        su1 <= !sample_ctx.voodoo && level0 > 5'(sample_ctx.logw) ? sample_ctx.logw : level0[3:0];
        sv1 <= !sample_ctx.voodoo && level0 > 5'(sample_ctx.logh) ? sample_ctx.logh : level0[3:0];
        level1 <= level0[3:0];
        {u1, v1} <= {sample.u, sample.v};
        b1 <= '{ctx: sample.ctx, cov: sample.cov, face: sample.face, linear: sample.linear, two: sample.two, second: second,
                frac: sample.frac, ba: '0, bb: '0, top: '0, first: '0};
        // 2
        for (int i = 0; i < 4; i++) begin
            u2[i] <= $signed(u1[i]) >>> su1;
            v2[i] <= $signed(v1[i]) >>> sv1;
        end
        b2 <= b1;
        b2.ba <= less(lw1, 5'd2);
        b2.bb <= less(lh1, 5'd2);
        b2.top <= 5'(less(t1.logw, 5'd2)) + 5'(less(t1.logh, 5'd2));
        {t2, lw2, lh2} <= {t1, lw1, lh1};
        for (int k = 0; k < 8; k++) before2[k] <= 4'(k) < level1 && (!t1.split || k[0] == t1.odd);
        aspect2 <= -(t1.logw[3] ? t1.logh[1:0] : t1.logw[1:0]);            // one of them is 8
        // 3
        for (int i = 0; i < 4; i++) begin
            u3[i] <= u2[i] - (b2.linear ? 32'sd128 : 32'sd0);
            v3[i] <= v2[i] - (b2.linear ? 32'sd128 : 32'sd0);
        end
        {b3, t3, lw3, lh3} <= {b2, t2, lw2, lh2};
        start3 <= start_of2;
        vl3.on <= t2.voodoo;
        vl3.narrow <= t2.voodoo && lw2 < 4'd2;
        vl3.size <= two_bytes(t2) ? 2'(lh2 >= 4'd2) + 2'(lw2 >= 4'd2) : 2'(lh2 >= 4'd2 && lw2 >= 4'd2);
        {vl3.half, vl3.first} <= '0;
        // 4
        for (int i = 0; i < 4; i++) begin
            automatic logic [1:0] ws, wt;
            {ws, wt} = t3.cube ? 4'b0101 : {t3.wraps, t3.wrapt};
            uu0[i] <= wrap(25'(u3[i] >>> 8), lw3, ws);
            uu1[i] <= wrap(25'(u3[i] >>> 8) + 25'(b3.linear), lw3, ws);
            vv0[i] <= wrap(25'(v3[i] >>> 8), lh3, wt);
            vv1[i] <= wrap(25'(v3[i] >>> 8) + 25'(b3.linear), lh3, wt);
            fu4[i] <= b3.linear ? u3[i][7:0] : 8'd0;
            fv4[i] <= b3.linear ? v3[i][7:0] : 8'd0;
        end
        {b4, t4} <= {b3, t3};
        vl4 <= vl3;
        vl4.half <= vl3.on && !two_bytes(t3) && start3[2];
        vl4.first <= 15'(start3 >> (two_bytes(t3) ? 3'd2 + 3'(vl3.size) : 3'd3 + 3'(vl3.size)));
        // 5
        for (int i = 0; i < 4; i++) begin
            sx5[i] <= {uu1[i][0], uu0[i][0]};
            sy5[i] <= {vv1[i][0], vv0[i][0]};
            for (int k = 0; k < 2; k++) begin
                col5[i][k] <= uu0[i][0] == 1'(k) ? uu0[i] : uu1[i];
                row5[i][k] <= vv0[i][0] == 1'(k) ? vv0[i] : vv1[i];
                bx5[i][k] <= uu0[i][2] == 1'(k) ? uu0[i][14:2] : uu1[i][14:2];
                by5[i][k] <= vv0[i][2] == 1'(k) ? vv0[i][14:2] : vv1[i][14:2];
                bxu5[i][k] <= uu0[i][2] == 1'(k) || uu1[i][2] == 1'(k);
                byu5[i][k] <= vv0[i][2] == 1'(k) || vv1[i][2] == 1'(k);
            end
        end
        {fu5, fv5, b5} <= {fu4, fv4, b4};
        vl5 <= vl4;
        // 6
        for (int i = 0; i < 4; i++)
            for (int b = 0; b < 4; b++) begin
                use6[i][b] <= bxu5[i][b & 1] && byu5[i][b >> 1];
                for (int j = 0; j < 4; j++)
                    same6[i][j][b] <= bx5[i][b & 1] == bx5[j][b & 1] && by5[i][b >> 1] == by5[j][b >> 1] && b5.face[i] == b5.face[j];
            end
        {col6, row6, sx6, sy6, bx6, by6, fu6, fv6, b6} <= {col5, row5, sx5, sy5, bx5, by5, fu5, fv5, b5};
        vl6 <= vl5;
        b6.first <= vl5.on ? 25'(vl5.first) : 25'd1 << (5'(b5.ba) + 5'(b5.bb));
    end
    always_ff @(posedge clk)
        if (reset) {av, second} <= '0;
        else if (adv) begin
            av <= {av[5:1], sample_valid};
            if (sample_valid) second <= sample.two && !second;
        end

    // 7: each bank takes the block of the first pixel that needs one; the
    // pixels that are content with that go. (Pixels that are not covered
    // are not sampled.)
    logic [3:0] gone;                      // pixels of the quad in 6 that went before
    wire [3:0] todo = b6.cov & ~gone;
    logic [3:0] goes, bank_on;
    logic [3:0][1:0] lead;
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            lead[b] = '0;
            bank_on[b] = 1'b0;
            for (int i = 3; i >= 0; i--) if (todo[i] && use6[i][b]) begin
                lead[b] = 2'(i);
                bank_on[b] = 1'b1;
            end
        end
        for (int i = 0; i < 4; i++) begin
            goes[i] = todo[i];
            for (int b = 0; b < 4; b++) goes[i] &= !use6[i][b] || same6[lead[b]][i][b];
        end
    end
    wire last_part = todo == goes;
    wire a10_go;
    wire step8;                            // stages 8 to 10 move
    assign adv = !av[6] || (step8 && last_part);
    typedef struct packed {                // what the filter has to know
        logic [3:0] goes;
        logic last, two, second;
        logic [7:0] frac;
        logic [3:0][1:0][1:0] col, row;    // {block's parity, the block's first or second texel of the parity}
        logic [3:0][1:0] sx, sy;
        logic [3:0][7:0] fu, fv;
    } part_t;
    part_t part8, part9, part10;
    logic a8_valid, a9_valid, a10_valid;
    logic [3:0] on8, on9, on10;
    logic [3:0][12:0] x8, y8;
    logic [3:0][2:0] f8;
    side_t b8;
    tstate_t t8, t9;
    wire tstate_t t7;
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_c (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(b6.ctx), .q(t7));
    logic [3:0][24:0] block9;
    logic [3:0][SETB-1:0] set8, set9, set10;
    localparam int TW = 32;
    typedef struct packed {
        logic [4:0] fmt;                   // see fmt_of
        logic narrow, half;                // see vlevel_t
        logic [27:3] at;
    } tag_t;
    tag_t [3:0] tag10;
    logic [4:0] fmt9;
    logic [1:0] size9;                     // of a block: 8 bytes << size
    logic narrow9, half9;
    // As in the register, but 24 + bank for P8 and YIQ422, 28 + bank for AP88
    // and AYIQ8422: they only differ in who has filled the palette.
    function automatic logic [4:0] fmt_of(input tstate_t x);
        logic [4:0] f;
        f = {x.fmt4, x.fmt};
        return f == 5'd7 || f == 5'd17 ? {3'b110, x.bank} : f == 5'd20 || f == 5'd21 ? {3'b111, x.bank} : f;
    endfunction
    logic [3:0][24:0] at10;
    always_comb for (int b = 0; b < 4; b++) at10[b] = t9.base + 25'(block9[b] << size9);
    always_ff @(posedge clk) begin
        if (reset || adv) gone <= '0;
        else if (step8) gone <= gone | goes;
        if (step8) begin
            a8_valid <= av[6];
            part8.goes <= goes;
            {part8.last, part8.two, part8.second, part8.frac} <= {last_part, b6.two, b6.second, b6.frac};
            for (int i = 0; i < 4; i++) for (int k = 0; k < 2; k++) begin
                part8.col[i][k] <= col6[i][k][2:1];
                part8.row[i][k] <= row6[i][k][2:1];
            end
            {part8.sx, part8.sy, part8.fu, part8.fv} <= {sx6, sy6, fu6, fv6};
            on8 <= bank_on;
            for (int b = 0; b < 4; b++) begin
                x8[b] <= bx6[lead[b]][b & 1];
                y8[b] <= by6[lead[b]][b >> 1];
                f8[b] <= b6.face[lead[b]];
                set8[b] <= SETB'({by6[lead[b]][b >> 1][2:1], bx6[lead[b]][b & 1][3:1]}) ^ SETB'({b6.ba[1:0], b6.bb[1:0]}) ^ SETB'(b6.face[lead[b]]);
            end
            b8 <= b6;
            t8 <= t7;
            vl8 <= vl6;
            // 9: the block's number
            a9_valid <= a8_valid;
            {part9, on9, t9, set9} <= {part8, on8, t8, set8};
            for (int b = 0; b < 4; b++)
                block9[b] <= (25'(y8[b]) << b8.ba) + 25'(x8[b]) + b8.first + (25'(f8[b]) << (b8.top + 5'd1));
            fmt9 <= fmt_of(t8);
            size9 <= vl8.on ? vl8.size : {t8.fmt4, t8.fmt} == 5'd0 ? 2'd3 : {t8.fmt4, t8.fmt} == 5'd8 ? 2'd0 : two_bytes(t8) ? 2'd2 : 2'd1;
            {narrow9, half9} <= {vl8.narrow, vl8.half};
            // 10: its address
            a10_valid <= a9_valid;
            {part10, on10, set10} <= {part9, on9, set9};
            for (int b = 0; b < 4; b++)
                tag10[b] <= {fmt9, narrow9, half9, t9.voodoo ? t9.base[27:22] : at10[b][24:19], at10[b][18:0]};
        end
        if (reset) {a8_valid, a9_valid, a10_valid} <= '0;
    end

    // ================================================================ tags
    localparam int SETS = 1 << SETB;
    localparam int PARTS = 256;            // that wait for texels
    // Long enough that a block from long ago seldom looks as if it was used just now
    localparam int SEQ = 14;
    logic [SEQ-1:0] part_seq, part_done;   // parts given to the filter, and read by it
    logic [3:0] hit, way, miss_room;
    logic [3:0][SEQ-1:0] victim_after;
    logic [3:0] victim_unused;
    wire parts_room;
    assign a10_go = a10_valid && parts_room && &(hit | ~on10 | miss_room);
    assign step8 = !a10_valid || a10_go;
    // Lines of a block. It may start in the middle of one, except with 32 bits a texel.
    function automatic logic [2:0] block_lines(input tag_t x);
        casez (x.fmt)
            5'd0: return 3'd4;
            5'd1, 5'd2, 5'd3, 5'd6, 5'd19, 5'b111??: return (x.narrow ? 3'd1 : 3'd2) + 3'(x.at[3]);
            5'd8: return 3'd1;
            default: return x.narrow ? 3'd1 : 3'd1 + 3'(x.at[3]);
        endcase
    endfunction
    typedef struct packed {
        tag_t tag;
        logic [2:0] lines;
        logic [SETB-1:0] set;
        logic way;
        logic unused;
        logic [SEQ-1:0] after;
    } miss_t;
    wire [3:0] mq_valid;
    wire miss_t [3:0] mq;
    logic [3:0] mq_pop;
    for (genvar b = 0; b < 4; b++) begin : bank
        (* ram_style = "distributed" *) logic [TW-1:0] tag0 [SETS], tag1 [SETS];
        (* ram_style = "distributed" *) logic [SEQ-1:0] use0 [SETS], use1 [SETS];
        initial for (int i = 0; i < SETS; i++) begin use0[i] = '0; use1[i] = '0; end
        logic [SETS-1:0] valid0, valid1, recent;       // way used last
        wire [SETB-1:0] s = set10[b];
        wire hit0 = valid0[s] && tag0[s] == tag10[b], hit1 = valid1[s] && tag1[s] == tag10[b];
        assign hit[b] = hit0 || hit1;
        assign way[b] = hit[b] ? hit1 : !recent[s];
        wire uses = a10_go && on10[b];
        wire [SEQ-1:0] after = way[b] ? use1[s] : use0[s];
        wire [SEQ-1:0] age = part_seq - after;
        always_ff @(posedge clk) begin
            if (uses) begin
                recent[s] <= way[b];
                if (way[b]) begin
                    tag1[s] <= tag10[b];
                    valid1[s] <= 1'b1;
                    use1[s] <= part_seq + 1'b1;
                end else begin
                    tag0[s] <= tag10[b];
                    valid0[s] <= 1'b1;
                    use0[s] <= part_seq + 1'b1;
                end
            end
            if (reset || invalidate) {valid0, valid1} <= '0;
        end
        wire full;
        assign miss_room[b] = !full;
        g3d_fifo #(.W($bits(miss_t)), .DEPTH(8)) misses (
            .clk, .reset, .push(uses && !hit[b]), .din(miss_t'{tag: tag10[b], lines: block_lines(tag10[b]), set: s, way: way[b], unused: age >= SEQ'(PARTS + 64), after: after}),
            .pop(mq_pop[b]), .dout(mq[b]), .valid(mq_valid[b]), .full, .count()
        );
    end
    typedef struct packed {
        part_t p;
        logic [3:0] waits;                 // for a block of these banks
        logic [3:0][SETB:0] block;         // {set, way}
    } wait_t;
    wire parts_valid, parts_full;
    wire wait_t head;
    logic part_go;
    wire [$clog2(PARTS):0] parts_count;
    logic parts_full_q;
    always_ff @(posedge clk) parts_full_q <= parts_count >= ($clog2(PARTS)+1)'(PARTS - 4);
    assign parts_full = parts_full_q;
    assign parts_room = !parts_full;
    wait_t wait_in;
    always_comb begin
        wait_in.p = part10;
        wait_in.waits = on10 & ~hit;
        for (int b = 0; b < 4; b++) wait_in.block[b] = {set10[b], way[b]};
    end
    g3d_bfifo #(.W($bits(wait_t)), .DEPTH(PARTS)) parts (
        .clk, .reset, .push(a10_go), .din(wait_in), .pop(part_go), .dout(head), .valid(parts_valid), .count(parts_count)
    );

    // =============================================================== misses
    typedef struct packed {
        logic [1:0] bank;
        logic [4:0] fmt;
        logic narrow, half;
        logic upper;                       // the block starts in the upper half of its line
        logic [2:0] lines;
        logic [SETB-1:0] set;
        logic way;
        logic unused;
        logic [SEQ-1:0] after;
    } fill_t;
    // The blocks are requested in the order of the parts: a block may have to
    // wait until the parts before have read what it replaces, and those must
    // not wait for a block behind it.
    wire order_valid;
    wire [3:0] order;
    logic [3:0] asked;                     // banks of the part at the head that are done
    wire [3:0] order_left = order & ~asked;
    wire [3:0] order_rest = order_left & (order_left - 4'd1);
    logic [1:0] pick;
    always_comb begin
        pick = '0;
        for (int i = 3; i >= 0; i--) if (order_left[i]) pick = 2'(i);
    end
    wire ask;
    g3d_fifo #(.W(4), .DEPTH(32)) orders (
        .clk, .reset, .push(a10_go && (on10 & ~hit) != 0), .din(on10 & ~hit), .pop(ask && order_rest == 0), .dout(order), .valid(order_valid),
        .full(), .count()
    );
    wire miss_t m = mq[pick];
    wire [2:0] m_lines = m.lines;
    localparam int LINES = 64;             // on their way from memory
    logic [6:0] line_room;
    wire fills_full, line_pop;
    assign ask = order_valid && (!rd_valid || rd_ready) && !fills_full && line_room >= 7'(m_lines);
    always_comb begin
        mq_pop = '0;
        mq_pop[pick] = ask;
    end
    always_ff @(posedge clk) begin
        if (rd_ready) rd_valid <= 1'b0;
        if (ask) begin
            rd_valid <= 1'b1;
            rd_line <= m.tag.at[27:4];
            rd_count <= 5'(m_lines);
            asked <= order_rest == 0 ? '0 : asked | (4'd1 << pick);
        end
        line_room <= line_room - (ask ? 7'(m_lines) : 7'd0) + 7'(line_pop);
        if (reset) begin
            {rd_valid, asked} <= '0;
            line_room <= 7'(LINES);
        end
    end
    wire fill_valid;
    wire fill_t fill;
    wire fill_pop;
    g3d_fifo #(.W($bits(fill_t)), .DEPTH(32)) fills (
        .clk, .reset, .push(ask), .din(fill_t'{bank: pick, fmt: m.tag.fmt, narrow: m.tag.narrow, half: m.tag.half, upper: m.tag.at[3] && m.tag.fmt != 0, lines: m.lines, set: m.set, way: m.way, unused: m.unused, after: m.after}),
        .pop(fill_pop), .dout(fill), .valid(fill_valid), .full(fills_full), .count()
    );
    wire [127:0] line;
    wire line_valid;
    g3d_fifo #(.W(128), .DEPTH(LINES)) lines (
        .clk, .reset, .push(rsp_valid), .din(rsp_data), .pop(line_pop), .dout(line), .valid(line_valid), .full(), .count()
    );
    // A block's lines, then its texels: 2x2 of the same parity class a clock
    logic l_full;                          // the block is complete
    logic [1:0] l_count;
    logic [3:0][127:0] l_data;
    fill_t l;
    logic d_valid;
    logic [1:0] d_step;
    logic [3:0][127:0] d_data;
    fill_t d;
    wire [SEQ-1:0] l_distance = l.after - part_done;
    wire l_through = l.unused || l_distance == 0 || l_distance[SEQ-1];
    wire l_go = l_full && l_through && (!d_valid || d_step == 2'd3);
    assign line_pop = fill_valid && line_valid && (!l_full || l_go);
    assign fill_pop = line_pop && 3'(l_count) + 3'd1 == fill.lines;
    always_ff @(posedge clk) begin
        if (l_go) l_full <= 1'b0;
        if (line_pop) begin
            l_data[l_count][63:0] <= fill.upper ? line[127:64] : line[63:0];
            for (int i = 0; i < 4; i++)
                if (2'(i) == (fill.upper ? l_count - 2'd1 : l_count)) l_data[i][127:64] <= fill.upper ? line[63:0] : line[127:64];
            l_count <= fill_pop ? '0 : l_count + 1'b1;
            if (fill_pop) begin
                l_full <= 1'b1;
                l <= fill;
            end
        end
        if (d_valid) d_step <= d_step + 1'b1;
        if (d_valid && d_step == 2'd3) d_valid <= 1'b0;
        if (l_go) begin
            {d_valid, d_step} <= 3'b100;
            d <= l;
            d_data <= l_data;
        end
        if (reset) {l_full, l_count, d_valid} <= '0;
    end

    // =============================================================== decode
    //   1 the texel's bits   2-3 palette, blend of the compressed colours   4 in 32 bits
    function automatic logic [23:0] rgb565(input logic [15:0] c);
        return {c[15:11], c[15:13], c[10:5], c[10:9], c[4:0], c[4:2]};
    endfunction
    function automatic logic [23:0] rgb332(input logic [7:0] c);
        return {{2{c[7:5]}}, c[7:6], {2{c[4:2]}}, c[4:3], {4{c[1:0]}}};
    endfunction
    function automatic logic [7:0] third(input logic [7:0] p, input logic [7:0] q);       // (2p + q) / 3
        logic [17:0] x;
        x = (18'({p, 1'b0}) + 18'(q)) * 18'd171;
        return x[16:9];
    endfunction
    logic [3:0] dv;
    fill_t d1, d2, d3, d4;
    logic [1:0] st1, st2, st3, st4;
    // Compressed colours: the ends and the two between them
    logic [23:0] ca1, cb1;
    logic four1;
    logic [3:0][23:0] mix2, mix3;
    logic clear2, clear3;
    logic [3:0][31:0] raw1, raw2, raw3;    // per texel: as many bits as the format has
    logic [3:0][1:0] ci1, ci2, ci3;
    logic [3:0][2:0] ai1, ai2;
    logic [7:0] a0_1, a1_1, a0_2, a1_2;
    logic [3:0][10:0] mix_a2;
    logic [3:0][7:0] alpha3;
    logic six2;
    logic [3:0][31:0] texel4;
    wire [3:0][31:0] pal3;
    wire [127:0] code = d_data[0];
    wire [63:0] color_half = d.fmt == 5'd8 ? code[63:0] : code[127:64];
    always_ff @(posedge clk) begin
        dv <= reset ? '0 : {dv[2:0], d_valid};
        {d1, st1} <= {d, d_step};
        for (int k = 0; k < 4; k++) begin  // the texel in column {step[0], k[0]}, row {step[1], k[1]}
            automatic logic [3:0] n;
            automatic logic [127:0] row;
            n = d.narrow ? {1'b0, d_step[1] || d.half, k[1], k[0]} : {d_step[1], k[1], d_step[0], k[0]};
            row = d_data[n[3:2]];
            casez (d.fmt)
                5'd0: raw1[k] <= row[32*n[1:0] +: 32];
                5'd1, 5'd2, 5'd3, 5'd6, 5'd19, 5'b111??: raw1[k] <= {16'b0, d_data[{1'b0, n[3]}][16*n[2:0] +: 16]};
                5'd9: raw1[k] <= {28'b0, code[4*n +: 4]};
                default: raw1[k] <= {24'b0, code[8*n +: 8]};
            endcase
            ci1[k] <= color_half[32 + 2*n +: 2];
            ai1[k] <= code[16 + 3*n +: 3];
        end
        {ca1, cb1} <= {rgb565(color_half[15:0]), rgb565(color_half[31:16])};
        four1 <= color_half[15:0] > color_half[31:16] || d.fmt != 5'd8;
        {a1_1, a0_1} <= code[15:0];
        // 2
        {d2, st2, raw2, ci2, ai2} <= {d1, st1, raw1, ci1, ai1};
        {a0_2, a1_2} <= {a0_1, a1_1};
        mix2[0] <= ca1;
        mix2[1] <= cb1;
        for (int c = 0; c < 3; c++) begin
            automatic logic [8:0] h;
            h = 9'(ca1[8*c +: 8]) + 9'(cb1[8*c +: 8]);
            mix2[2][8*c +: 8] <= four1 ? third(ca1[8*c +: 8], cb1[8*c +: 8]) : h[8:1];
            mix2[3][8*c +: 8] <= third(cb1[8*c +: 8], ca1[8*c +: 8]);
        end
        clear2 <= !four1;
        six2 <= a0_1 <= a1_1;
        for (int k = 0; k < 4; k++)
            mix_a2[k] <= a0_1 > a1_1 ? 11'((4'd8 - 4'(ai1[k])) * a0_1) + 11'((4'(ai1[k]) - 4'd1) * a1_1)
                                     : 11'((4'd6 - 4'(ai1[k])) * a0_1) + 11'((4'(ai1[k]) - 4'd1) * a1_1);
        // 3
        {d3, st3, raw3, ci3, mix3, clear3} <= {d2, st2, raw2, ci2, mix2, clear2};
        // Formats that take no more than this are done.
        if (d2.fmt == 5'd16 || d2.fmt == 5'd18 || d2.fmt == 5'd19) d3.fmt <= 5'd0;
        for (int k = 0; k < 4; k++)
            case (d2.fmt)
                5'd16: raw3[k] <= {8'hff, rgb332(raw2[k][7:0])};
                5'd18: raw3[k] <= {{2{raw2[k][7:4]}}, {6{raw2[k][3:0]}}};
                5'd19: raw3[k] <= {raw2[k][15:8], rgb332(raw2[k][7:0])};
                default: ;
            endcase
        for (int k = 0; k < 4; k++) begin
            automatic logic [22:0] sevenths, fifths;
            sevenths = mix_a2[k] * 23'd2341;
            fifths = mix_a2[k] * 23'd3277;
            alpha3[k] <= ai2[k] == 3'd0 ? a0_2 : ai2[k] == 3'd1 ? a1_2 : !six2 ? sevenths[21:14] :
                         ai2[k] == 3'd6 ? 8'h00 : ai2[k] == 3'd7 ? 8'hff : fifths[21:14];
        end
        // 4
        {d4, st4} <= {d3, st3};
        for (int k = 0; k < 4; k++) begin
            automatic logic [31:0] r;
            automatic logic [23:0] mix;
            r = raw3[k];
            mix = mix3[ci3[k]];
            casez (d3.fmt)
                5'd0: texel4[k] <= r;
                5'd1: texel4[k] <= {8'hff, rgb565(r[15:0])};
                5'd2: texel4[k] <= {{8{r[15]}}, r[14:10], r[14:12], r[9:5], r[9:7], r[4:0], r[4:2]};
                5'd3: texel4[k] <= {{2{r[15:12]}}, {2{r[11:8]}}, {2{r[7:4]}}, {2{r[3:0]}}};
                5'd4: texel4[k] <= {8'hff, {3{r[7:0]}}};
                5'd5: texel4[k] <= {r[7:0], 24'hffffff};
                5'd6: texel4[k] <= {r[15:8], {3{r[7:0]}}};
                5'b11???: texel4[k] <= {d3.fmt[2] ? r[15:8] : pal3[k][31:24], pal3[k][23:0]};
                5'd8: texel4[k] <= clear3 && ci3[k] == 2'd3 ? 32'd0 : {8'hff, mix};
                5'd9: texel4[k] <= {{2{r[3:0]}}, mix};
                5'd10: texel4[k] <= {alpha3[k], mix};
                default: texel4[k] <= {4{r[7:0]}};
            endcase
        end
    end
    // Four banks of 256 colours. They are only written while nothing is drawn.
    for (genvar k = 0; k < 2; k++) begin : palette
        g3d_ram2 #(.W(32), .DEPTH(1024)) ram (
            .clk, .we(palette_we), .a0(palette_we ? palette_addr : {d1.fmt[1:0], raw1[2*k][7:0]}), .d(palette_data), .q0(pal3[2*k]),
            .a1({d1.fmt[1:0], raw1[2*k + 1][7:0]}), .q1(pal3[2*k + 1])
        );
    end
    // The filter may read a block once its last texels are in.
    logic [3:0][6:0] arrived;
    logic [3:0] done5;

    // =============================================================== filter
    //   1 addresses   2-3 texels read   4 texels in place   then 3 times 4 clocks of interpolation
    wire [5:0] out_count;
    logic [5:0] results;                   // promised to the output queue
    assign part_go = parts_valid && results < 6'd32 &&
                     &({arrived[3] != 0, arrived[2] != 0, arrived[1] != 0, arrived[0] != 0} | ~head.waits);
    wire quad_ends = part_go && head.p.last && (!head.p.two || head.p.second);
    logic r3v;
    always_ff @(posedge clk) begin
        for (int b = 0; b < 4; b++) begin
            done5[b] <= dv[3] && st4 == 2'd3 && d4.bank == 2'(b);
            arrived[b] <= arrived[b] + 7'(done5[b]) - 7'(part_go && head.waits[b]);
        end
        part_done <= part_done + SEQ'(r3v);
        part_seq <= part_seq + SEQ'(a10_go);
        results <= results + 6'(quad_ends) - 6'(out_pop);
        if (reset) {arrived, done5, part_done, part_seq, results} <= '0;
    end
    logic r1v, r2v, r4v;
    part_t r1, r2, r3;
    logic [3:0][3:0][SETB+4:0] ra1;        // pixel, parity {row, column}: {bank, set, way, texel's place in its block}
    wire [3:0][3:0][31:0] tq3;
    always_ff @(posedge clk) begin
        {r1v, r2v, r3v} <= reset ? '0 : {part_go, r1v, r2v};
        r1 <= head.p;
        {r2, r3} <= {r1, r2};
        for (int i = 0; i < 4; i++) for (int k = 0; k < 4; k++) begin
            automatic logic [1:0] c, r, b;
            c = head.p.col[i][k & 1];
            r = head.p.row[i][k >> 1];
            b = {r[1], c[1]};
            ra1[i][k] <= {b, head.block[b], r[0], c[0]};
        end
    end
    for (genvar i = 0; i < 4; i++) begin : copy
        for (genvar k = 0; k < 4; k++) begin : parity
            g3d_ram #(.W(32), .DEPTH(1 << (SETB + 5))) ram (.clk, .we(dv[3]), .wa({d4.bank, d4.set, d4.way, st4}), .d(texel4[k]),
                                                           .ra(ra1[i][k]), .q(tq3[i][k]));
        end
    end
    logic [3:0][3:0][31:0] tx4;            // pixel, {row, column}
    logic [3:0][7:0] fu4f, fv4f;
    logic [7:0] frac4;
    logic two4, second4;
    always_ff @(posedge clk) begin
        r4v <= r3v && r3.last && !reset;
        for (int i = 0; i < 4; i++) if (r3v && r3.goes[i])
            for (int k = 0; k < 4; k++) tx4[i][k] <= tq3[i][{r3.sy[i][k >> 1], r3.sx[i][k & 1]}];
        {fu4f, fv4f} <= {r3.fu, r3.fv};
        {frac4, two4, second4} <= {r3.frac, r3.two, r3.second};
    end
    wire v8, v12, v16f;
    wire [3:0][7:0] fv8;
    wire [7:0] frac12;
    wire two12, second12;
    g3d_valid #(.N(4)) fv1 (.clk, .reset, .d(r4v), .q(v8), .any());
    g3d_valid #(.N(4)) fv2 (.clk, .reset, .d(v8), .q(v12), .any());
    // The first level waits for the second.
    g3d_valid #(.N(4)) fv3 (.clk, .reset, .d(v12 && (!two12 || second12)), .q(v16f), .any());
    g3d_delay #(.W(32), .N(4)) fd8 (.clk, .d(fv4f), .q(fv8));
    g3d_delay #(.W(10), .N(8)) fd12 (.clk, .d({frac4, two4, second4}), .q({frac12, two12, second12}));
    wire [3:0][31:0] out16;
    wire [7:0] frac16;
    g3d_delay #(.W(8), .N(4)) fd16 (.clk, .d(frac12), .q(frac16));
    for (genvar i = 0; i < 4; i++) begin : filter
        for (genvar c = 0; c < 4; c++) begin : channel
            wire [7:0] up8, down8, level12;
            logic [7:0] first;
            g3d_lerp8 l0 (.clk, .a(tx4[i][0][8*c +: 8]), .b(tx4[i][1][8*c +: 8]), .f(fu4f[i]), .q(up8));
            g3d_lerp8 l1 (.clk, .a(tx4[i][2][8*c +: 8]), .b(tx4[i][3][8*c +: 8]), .f(fu4f[i]), .q(down8));
            g3d_lerp8 l2 (.clk, .a(up8), .b(down8), .f(fv8[i]), .q(level12));
            always_ff @(posedge clk) if (v12 && !second12) first <= level12;
            g3d_lerp8 l3 (.clk, .a(second12 ? first : level12), .b(level12), .f(frac12), .q(out16[i][8*c +: 8]));
        end
    end
    g3d_fifo #(.W(136), .DEPTH(32)) results_queue (
        .clk, .reset, .push(v16f), .din({frac16, out16}), .pop(out_pop), .dout({out_factor, out_texel}), .valid(out_valid), .full(), .count(out_count)
    );
    assign looked_up = a10_go;
    assign missed = a10_go && (on10 & ~hit) != 0;
    assign idle = promised == 0 && av == 0 && !a8_valid && !a9_valid && !a10_valid && parts_count == 0 && results == 0 && !fill_valid && !l_full && !d_valid && dv == 0;
endmodule

// a + (b - a) * f / 256, rounded: 4 clocks, one DSP slice
module g3d_lerp8 (
    input  wire clk,
    input  wire [7:0] a, b, f,
    output wire [7:0] q
);
    logic signed [8:0] d1, f1, f2;
    logic [7:0] a1, a2, a3;
    (* use_dsp = "yes" *) logic signed [17:0] m3, p4;
    logic signed [8:0] d2;
    always_ff @(posedge clk) begin
        d1 <= $signed({1'b0, b}) - $signed({1'b0, a});
        {f1, a1} <= {1'b0, f, a};
        {d2, f2, a2} <= {d1, f1, a1};
        m3 <= d2 * f2;
        a3 <= a2;
        p4 <= m3 + $signed({2'b0, a3, 8'h80});
    end
    assign q = p4[15:8];
endmodule

// Signed 27 bits times unsigned 21, 4 clocks, two DSP slices
module g3d_mul27x21 (
    input  wire clk,
    input  wire signed [26:0] a,
    input  wire [20:0] b,
    output logic signed [47:0] q
);
    logic signed [26:0] a1;
    logic [20:0] b1;
    (* use_dsp = "yes" *) logic signed [47:0] low2, low3, high2, high3;
    wire signed [17:0] a_high = a1[26:9];
    wire signed [9:0] a_low = {1'b0, a1[8:0]};
    wire signed [21:0] bs = {1'b0, b1};
    always_ff @(posedge clk) begin
        {a1, b1} <= {a, b};
        low2 <= 48'(a_low * bs);
        high2 <= 48'(a_high * bs);
        {low3, high3} <= {low2, high2};
        q <= low3 + (high3 <<< 9);
    end
endmodule

// The table of reciprocals for two pixels, read in two clocks. As a module of
// its own it stays one block RAM: Vivado may divide it otherwise.
(* keep_hierarchy = "yes" *) module g3d_reciprocals (
    input  wire clk,
    input  wire [9:0] a0, a1,
    output logic [31:0] q0, q1
);
    (* rom_style = "block" *) logic [31:0] rom [1024];
    initial $readmemh("g3d_trc.mem", rom);
    logic [31:0] r0, r1;
    always_ff @(posedge clk) begin
        r0 <= rom[a0];
        r1 <= rom[a1];
        {q0, q1} <= {r0, r1};
    end
endmodule
