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
//
// Without FULL there are only these, with the formats of the Voodoo: no
// cubes, no compressed textures or 32 bits a texel, no trilinear filter.
module g3d_tmu #(
    parameter bit FULL = 1,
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
    // What the addresses need of one: textures have up to 2048 texels. Beyond
    // that it repeats, or is limited where the texture ends at its edge.
    localparam int UW = FULL ? 21 : 18;    // (a Voodoo's: 256)

    wire tstate_t s0_q;
    wire tstate_t s0 = t_part(s0_q, FULL);
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(in_ctx), .q(s0_q));

    // ======================================================== coordinates
    //   1 inputs      2 compared      3 divisor chosen   4 its top bit    5 normalized
    //   6-7 table     8 product       9 reciprocal       10-13 products   14-15 shifted
    //   16 cube centre, limited
    //   16 differences   17 sorted    18 lengths         19 longest       20 top bit
    //   21 lod        22 biased       23 limited         24 level         25-26 detail factor
    localparam int CP = 26;
    logic [CP:1] cv;
    tstate_t s1;
    logic [3:0][3:0][25:0] a1;
    logic [3:0][25:0] w1;
    logic signed [9:0] de1, deq1;
    always_ff @(posedge clk) begin
        cv <= reset ? '0 : {cv[CP-1:1], in_valid};
        s1 <= s0;
        a1 <= in_coord;
        w1 <= in_w;
        de1 <= $signed({2'b0, in_exp}) - $signed({2'b0, in_exp_w});
        deq1 <= $signed({2'b0, in_exp}) - $signed({2'b0, in_exp_q});
    end
    wire tstate_t s2_q, s5_q, s15_q, s21_q;
    wire tstate_t s2 = t_part(s2_q, FULL), s5 = t_part(s5_q, FULL), s15 = t_part(s15_q, FULL), s21 = t_part(s21_q, FULL);
    tstate_t s22, s23, s24, s25;
    g3d_delay #(.W($bits(tstate_t)), .N(1)) sd2 (.clk, .d(s1), .q(s2_q));
    g3d_delay #(.W($bits(tstate_t)), .N(3)) sd5 (.clk, .d(s2), .q(s5_q));
    g3d_delay #(.W($bits(tstate_t)), .N(10)) sd15 (.clk, .d(s5), .q(s15_q));
    g3d_delay #(.W($bits(tstate_t)), .N(6)) sd21 (.clk, .d(s15), .q(s21_q));
    always_ff @(posedge clk) {s22, s23, s24, s25} <= {s21, s22, s23, s24};
    wire [CTXW-1:0] ctx_end;
    g3d_delay #(.W(CTXW), .N(CP)) xd (.clk, .d(in_ctx), .q(ctx_end));
    wire [3:0] cov_end;
    g3d_delay #(.W(4), .N(CP)) vd (.clk, .d(in_cov), .q(cov_end));

    logic [3:0][31:0] u15, v15;
    logic [3:0][UW-1:0] u16, v16;
    logic [3:0][2:0] face3, face16;
    wire [3:0][2:0] face15;
    g3d_delay #(.W(12), .N(12)) fd (.clk, .d(face3), .q(face15));
    wire [3:0][9:0] m5_index;
    wire [3:0][31:0] reciprocal7;
    for (genvar i = 0; i < 4; i += 2) begin : reciprocals
        g3d_reciprocals rom (.clk, .a0(m5_index[i]), .a1(m5_index[i + 1]), .q0(reciprocal7[i]), .q1(reciprocal7[i + 1]));
    end
    for (genvar i = 0; i < 4; i++) begin : pixel
        // 2, 3: the divisor and the cube's face. A negative number's magnitude
        // is its complement, one less than it should be: that needs no adder.
        logic signed [25:0] s_2, t_2, r_2;
        logic [24:0] w_2;
        logic negative2, r_most2, t_most2;
        logic signed [9:0] de2, de3, de4;
        logic signed [25:0] sc3, tc3;
        logic [24:0] den3, den4, m5;
        logic [4:0] top3, top4;
        wire signed [25:0] q_or_w = !FULL || s1.proj || s1.own_q ? $signed(a1[i][3]) : $signed(w1[i]);
        function automatic logic [24:0] magnitude(input logic signed [25:0] x);
            return x[24:0] ^ {25{x[25]}};
        endfunction
        always_comb begin
            top3 = '0;
            for (int k = 0; k < 25; k++) if (den3[k]) top3 = 5'(k);
        end
        wire on_s = s2.cube && !r_most2 && !t_most2, on_t = s2.cube && !r_most2 && t_most2, on_r = s2.cube && r_most2;
        wire den_minus = on_s ? s_2[25] : on_t ? t_2[25] : on_r && r_2[25];
        always_ff @(posedge clk) begin
            r_most2 <= magnitude(a1[i][2]) >= magnitude(a1[i][0]) && magnitude(a1[i][2]) >= magnitude(a1[i][1]);
            t_most2 <= magnitude(a1[i][1]) >= magnitude(a1[i][0]);
            {s_2, t_2, r_2} <= {a1[i][0], a1[i][1], a1[i][2]};
            negative2 <= q_or_w[25];
            w_2 <= q_or_w[25] ? '0 : q_or_w[24:0];         // 0 is like 1 to what follows
            de2 <= !FULL || s1.own_q ? deq1 : s1.cube || s1.proj ? '0 : de1;
            // 3
            de3 <= de2;
            case ({on_s || on_t, on_s || on_r})
                2'b00: den3 <= w_2;
                2'b01: den3 <= r_2[24:0] ^ {25{den_minus}};
                2'b10: den3 <= t_2[24:0] ^ {25{den_minus}};
                default: den3 <= s_2[24:0] ^ {25{den_minus}};
            endcase
            face3[i] <= on_s ? {2'd0, s_2[25]} : on_t ? {2'd1, t_2[25]} : on_r ? {2'd2, r_2[25]} : 3'd0;
            sc3 <= (on_s ? r_2 : s_2) ^ {26{on_s ? !s_2[25] : on_r && r_2[25]}};
            tc3 <= (on_t ? r_2 : t_2) ^ {26{on_t ? t_2[25] : s2.cube}};
            if (s2.positive && negative2 && !s2.cube) {sc3, tc3} <= '0;
            // 4, 5
            {den4, top4, de4} <= {den3, top3, de3};
            m5 <= den4 << (5'd24 - top4);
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
        wire signed [25:0] sc9, tc9;
        g3d_delay #(.W(52), .N(6)) cd9 (.clk, .d({sc3, tc3}), .q({sc9, tc9}));
        wire signed [47:0] ps13, pt13;
        g3d_mul27x21 ms (.clk, .a(27'(sc9)), .b(r9), .q(ps13));
        g3d_mul27x21 mt (.clk, .a(27'(tc9)), .b(r9), .q(pt13));
        // 14, 15: shifted to texels. By how much is worked out along the way.
        logic signed [10:0] sh5, shu6, shv6;
        logic [5:0] nu7, nv7;
        wire [5:0] nu13, nv13;
        logic [2:0] nu14, nv14;
        logic signed [47:0] u14, v14;
        function automatic logic [5:0] shift_of(input logic signed [10:0] x);
            return x < 0 ? 6'd0 : x > 47 ? 6'd47 : x[5:0];
        endfunction
        always_ff @(posedge clk) begin
            sh5 <= 11'sd12 + 11'($signed({1'b0, top4})) - 11'(de4);
            shu6 <= sh5 - 11'($signed({1'b0, s5.voodoo ? 4'd0 : s5.logw})) + 11'($signed({1'b0, s5.cube}));    // (a Voodoo's are in texels already)
            shv6 <= sh5 - 11'($signed({1'b0, s5.voodoo ? 4'd0 : s5.logh})) + 11'($signed({1'b0, s5.cube}));
            {nu7, nv7} <= {shift_of(shu6), shift_of(shv6)};
        end
        g3d_delay #(.W(12), .N(6)) nd13 (.clk, .d({nu7, nv7}), .q({nu13, nv13}));
        // A cube's faces go from -1 to 1: no more than the texture's size
        function automatic logic [UW-1:0] limited(input logic signed [31:0] x, input logic clamps, input logic cube, input logic [3:0] lg);
            logic over;
            over = clamps && x[31:UW-2] != {(34-UW){x[31]}};
            return (over ? {x[31], 1'b1, {(UW-2){!x[31]}}} : x[UW-1:0]) + (cube ? UW'(128) << lg : '0);
        endfunction
        always_ff @(posedge clk) begin
            u14 <= ps13 >>> {nu13[5:3], 3'b0};
            v14 <= pt13 >>> {nv13[5:3], 3'b0};
            {nu14, nv14} <= {nu13[2:0], nv13[2:0]};
            u15[i] <= 32'(u14 >>> nu14);
            v15[i] <= 32'(v14 >>> nv14);
            u16[i] <= limited(u15[i], s15.wraps == 2'd1, s15.cube, s15.logw);
            v16[i] <= limited(v15[i], s15.wrapt == 2'd1, s15.cube, s15.logh);
        end
    end
    always_ff @(posedge clk) face16 <= face15;

    // Level of detail. Differences count only within one face of a cube.
    // Magnitudes are complements here, too.
    logic [1:0][1:0][31:0] d16;            // along x, y; of u, v
    logic [1:0] on16;
    logic [1:0][30:0] hi17, lo17, len18;
    logic [30:0] rho19, rho20;
    logic [4:0] top19, top20;
    logic signed [14:0] lod21, lod22;
    logic none20;
    always_comb begin
        top19 = '0;
        for (int k = 0; k < 31; k++) if (rho19[k]) top19 = 5'(k);
    end
    wire [30:0] mantissa20 = rho20 << (5'd30 - top20);
    logic [11:0] low22, high22, lod23;
    wire below22 = lod22 < $signed({3'b0, low22}), above22 = lod22 > $signed({3'b0, high22});
    logic linear23, linear24, two24, turn24;
    logic [3:0] level24;
    logic [7:0] frac24;
    wire [3:0] nearest23 = 4'((12'(lod23[11:7]) + 12'd1) >> 1);
    wire missing23 = s23.split && lod23[8] != s23.odd;
    logic signed [14:0] near24;            // how much nearer than the detail's limit
    logic [12:0] near25;
    logic turn25;
    logic [7:0] frac25, frac26;
    logic [5:0] side25, side26;
    function automatic logic [11:0] limit(input logic [5:0] l);            // 4.2, at most 8
        return l > 6'd32 ? 12'h800 : {l, 6'b0};
    endfunction
    wire same_x = face15[0] == face15[1], same_y = face15[0] == face15[2];
    always_ff @(posedge clk) begin
        d16[0][0] <= (same_x ? u15[1] : u15[3]) - (same_x ? u15[0] : u15[2]);
        d16[0][1] <= (same_x ? v15[1] : v15[3]) - (same_x ? v15[0] : v15[2]);
        d16[1][0] <= (same_y ? u15[2] : u15[3]) - (same_y ? u15[0] : u15[1]);
        d16[1][1] <= (same_y ? v15[2] : v15[3]) - (same_y ? v15[0] : v15[1]);
        on16 <= {same_y || face15[1] == face15[3], same_x || face15[2] == face15[3]};
        for (int k = 0; k < 2; k++) begin
            automatic logic [30:0] a, b;
            automatic logic [34:0] sum;
            a = d16[k][0][30:0] ^ {31{d16[k][0][31]}};
            b = d16[k][1][30:0] ^ {31{d16[k][1][31]}};
            {hi17[k], lo17[k]} <= a > b ? {a, b} : {b, a};
            if (!on16[k]) {hi17[k], lo17[k]} <= '0;
            sum = 35'({hi17[k], 3'b0}) + 35'({lo17[k], 1'b0}) + 35'(lo17[k]);  // the longer one and 3/8 of the other
            len18[k] <= sum[34] ? '1 : sum[33:3];
        end
        rho19 <= len18[0] > len18[1] ? len18[0] : len18[1];
        {rho20, top20, none20} <= {rho19, top19, rho19 == 0};
        lod21 <= none20 ? -15'sd2048 : $signed({2'b0, top20, mantissa20[29:22]}) - 15'sd2048;
        lod22 <= lod21 + 15'($signed({s21.bias, 4'b0}));
        low22 <= s21.voodoo ? limit(s21.lodmin) : '0;
        high22 <= s21.voodoo ? limit(s21.lodmax) : {s21.maxlevel, 8'b0};
        // 23
        lod23 <= below22 ? low22 : above22 ? high22 : lod22[11:0];
        linear23 <= (!FULL || s22.voodoo ? below22 : lod22 <= 0) ? s22.maglin : s22.minlin;
        // 24
        linear24 <= linear23;
        level24 <= !FULL || s23.voodoo ? lod23[11:8] + 4'(missing23) : s23.mip == 2'd0 ? '0 : s23.mip == 2'd1 ? nearest23 : lod23[11:8];
        two24 <= FULL && !s23.voodoo && s23.mip == 2'd2 && lod23[7:0] != 0;
        turn24 <= s23.flip && lod23[8];
        frac24 <= !FULL || s23.voodoo || s23.mip == 2'd2 ? lod23[7:0] : '0;
        near24 <= $signed({s23.tdetail[13], s23.tdetail[13:8], 8'b0}) - $signed({3'b0, lod23});
        // 25, 26
        near25 <= near24 < 0 ? '0 : 13'((20'(near24[12:0]) << s24.tdetail[16:14]) >> 8);
        {frac25, turn25} <= {frac24, turn24};
        frac26 <= ((FULL && !s25.voodoo) || !s25.detail ? frac25 : near25 > 13'(s25.tdetail[7:0]) ? s25.tdetail[7:0] : near25[7:0]) ^ {8{(!FULL || s25.voodoo) && turn25}};
        {side26, side25} <= {side25, level24, linear24, two24};
    end

    // The queue between the coordinates and the addresses holds all quads
    // that were let in.
    typedef struct packed {
        logic [CTXW-1:0] ctx;
        logic [3:0] cov;
        logic [3:0][UW-1:0] u, v;
        logic [3:0][2:0] face;
        logic [3:0] level;
        logic [7:0] frac;                  // to the next level, or the factor for the combiners
        logic linear;
        logic two;                         // levels
    } sample_t;
    localparam int QD = 64;
    sample_t sample_in;
    wire sample_t sample_q;
    sample_t sample;
    always_comb begin
        sample = sample_q;
        if (!FULL) {sample.face, sample.two} = '0;
    end
    wire sample_valid;
    logic sample_pop;
    logic [6:0] promised;
    assign in_room = promised < 7'(QD - 1);
    g3d_delay #(.W(8 * UW + 12), .N(CP - 16)) uvd (.clk, .d({u16, v16, face16}), .q({sample_in.u, sample_in.v, sample_in.face}));
    assign {sample_in.ctx, sample_in.cov, sample_in.level, sample_in.linear, sample_in.two, sample_in.frac} = {ctx_end, cov_end, side26, frac26};
    g3d_fifo #(.W($bits(sample_t)), .DEPTH(QD)) samples (
        .clk, .reset, .push(cv[CP]), .din(sample_in), .pop(sample_pop), .dout(sample_q), .valid(sample_valid), .full(), .count()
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
    logic [3:0][UW-1:0] u1, v1;
    logic signed [UW-1:0] u2 [4], v2 [4], u3 [4], v3 [4];
    logic [3:0][10:0] uu0, uu1, vv0, vv1;  // wrapped texel coordinates
    logic [3:0][7:0] fu4, fv4, fu5, fv5;
    logic [3:0][8:0] fu6, fv6;             // the odd texel's part, 0 to 256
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
    function automatic logic [10:0] wrap(input logic signed [UW-8:0] c, input logic [3:0] lg, input logic [1:0] how);
        logic [10:0] mask;
        logic [UW-8:0] top;
        mask = 11'((12'd1 << lg) - 12'd1);
        if (!FULL) mask[10:8] = '0;
        top = c >>> lg;                    // what lies above the size
        if (how == 2'd1) return c < 0 ? 11'd0 : top != 0 ? mask : c[10:0];
        return (c[10:0] ^ {11{how == 2'd2 && top[0]}}) & mask;
    endfunction
    function automatic logic [8:0] odd_part(input logic [7:0] f, input logic [1:0] parity);     // of the first and the second texel
        return 9'((parity[0] != parity[1] ? f : 8'd0) ^ {8{parity[0]}}) + 9'(parity[0]);
    endfunction
    // 5: per pixel, the texels in the even and odd columns and rows
    logic [3:0][1:0][10:0] col5, row5, col6, row6;
    logic [3:0][1:0] sx5, sy5;             // parity of the two columns and rows that are filtered
    logic [3:0][1:0] bxu5, byu5;           // the even or odd block column (row) is in use
    logic [3:0][1:0][8:0] bx5, by5, bx6, by6;
    logic [3:0][3:0] use6;
    logic [3:0][3:0][3:0] same6;           // pixels i and j want the same block of a bank
    wire tstate_t sample_ctx_q;
    wire tstate_t sample_ctx = t_part(sample_ctx_q, FULL);
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(sample.ctx), .q(sample_ctx_q));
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
            u3[i] <= u2[i] - (b2.linear ? UW'(128) : UW'(0));
            v3[i] <= v2[i] - (b2.linear ? UW'(128) : UW'(0));
        end
        {b3, t3, lw3, lh3} <= {b2, t2, lw2, lh2};
        start3 <= start_of2;
        vl3.on <= !FULL || t2.voodoo;
        vl3.narrow <= (!FULL || t2.voodoo) && lw2 < 4'd2;
        vl3.size <= two_bytes(t2) ? 2'(lh2 >= 4'd2) + 2'(lw2 >= 4'd2) : 2'(lh2 >= 4'd2 && lw2 >= 4'd2);
        {vl3.half, vl3.first} <= '0;
        // 4
        for (int i = 0; i < 4; i++) begin
            automatic logic [1:0] ws, wt;
            {ws, wt} = t3.cube ? 4'b0101 : {t3.wraps, t3.wrapt};
            uu0[i] <= wrap((UW-7)'(u3[i] >>> 8), lw3, ws);
            uu1[i] <= wrap((UW-7)'(u3[i] >>> 8) + (UW-7)'({1'b0, b3.linear}), lw3, ws);
            vv0[i] <= wrap((UW-7)'(v3[i] >>> 8), lh3, wt);
            vv1[i] <= wrap((UW-7)'(v3[i] >>> 8) + (UW-7)'({1'b0, b3.linear}), lh3, wt);
            fu4[i] <= b3.linear ? u3[i][7:0] : 8'd0;
            fv4[i] <= b3.linear ? v3[i][7:0] : 8'd0;
        end
        {b4, t4} <= {b3, t3};
        vl4 <= vl3;
        vl4.half <= (!FULL || vl3.on) && !two_bytes(t3) && start3[2];
        vl4.first <= 15'(start3 >> (two_bytes(t3) ? 3'd2 + 3'(vl3.size) : 3'd3 + 3'(vl3.size)));
        // 5
        for (int i = 0; i < 4; i++) begin
            sx5[i] <= {uu1[i][0], uu0[i][0]};
            sy5[i] <= {vv1[i][0], vv0[i][0]};
            for (int k = 0; k < 2; k++) begin
                col5[i][k] <= uu0[i][0] == 1'(k) ? uu0[i] : uu1[i];
                row5[i][k] <= vv0[i][0] == 1'(k) ? vv0[i] : vv1[i];
                bx5[i][k] <= uu0[i][2] == 1'(k) ? uu0[i][10:2] : uu1[i][10:2];
                by5[i][k] <= vv0[i][2] == 1'(k) ? vv0[i][10:2] : vv1[i][10:2];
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
        {col6, row6, bx6, by6, b6} <= {col5, row5, bx5, by5, b5};
        for (int i = 0; i < 4; i++) {fu6[i], fv6[i]} <= {odd_part(fu5[i], sx5[i]), odd_part(fv5[i], sy5[i])};
        vl6 <= vl5;
        b6.first <= !FULL || vl5.on ? 25'(vl5.first) : 25'd1 << (5'(b5.ba) + 5'(b5.bb));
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
        logic [3:0][8:0] fu, fv;           // the odd column's and row's part
    } part_t;
    part_t part8, part9, part10;
    logic a8_valid, a9_valid, a10_valid;
    logic [3:0] on8, on9, on10;
    logic [3:0][8:0] x8, y8;
    logic [3:0][2:0] f8;
    side_t b8;
    tstate_t t8, t9;
    wire tstate_t t7_q;
    wire tstate_t t7 = t_part(t7_q, FULL);
    g3d_table #(.W($bits(tstate_t)), .DEPTH(CTX)) contexts_c (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(b6.ctx), .q(t7_q));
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
            {part8.fu, part8.fv} <= {fu6, fv6};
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
            // 9: the block's number. Nothing carries: a level begins at a multiple
            // of its size, and so do the faces.
            a9_valid <= a8_valid;
            {part9, on9, t9, set9} <= {part8, on8, t8, set8};
            for (int b = 0; b < 4; b++)
                block9[b] <= (25'(y8[b]) << b8.ba) | 25'(x8[b]) | b8.first | (25'(f8[b]) << (b8.top + 5'd1));
            fmt9 <= fmt_of(t8);
            size9 <= !FULL || vl8.on ? vl8.size : {t8.fmt4, t8.fmt} == 5'd0 ? 2'd3 : {t8.fmt4, t8.fmt} == 5'd8 ? 2'd0 : two_bytes(t8) ? 2'd2 : 2'd1;
            {narrow9, half9} <= {vl8.narrow, vl8.half};
            // 10: its address
            a10_valid <= a9_valid;
            {part10, on10, set10} <= {part9, on9, set9};
            for (int b = 0; b < 4; b++)
                tag10[b] <= {fmt9, narrow9, half9, !FULL || t9.voodoo ? t9.base[27:22] : at10[b][24:19], at10[b][18:0]};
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
            5'd0: return FULL ? 3'd4 : 'x;
            5'd1, 5'd2, 5'd3, 5'd6, 5'd19, 5'b111??: return (x.narrow ? 3'd1 : 3'd2) + 3'(x.at[3]);
            5'd8: return FULL ? 3'd1 : 'x;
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
        wire [SEQ-1:0] used = way[b] ? use1[s] : use0[s];
        wire [SEQ-1:0] age = part_seq - used;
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
            .clk, .reset, .push(uses && !hit[b]), .din(miss_t'{tag: tag10[b], lines: block_lines(tag10[b]), set: s, way: way[b], unused: age >= SEQ'(PARTS + 64), after: used}),
            .pop(mq_pop[b]), .dout(mq[b]), .valid(mq_valid[b]), .full, .count()
        );
    end
    typedef struct packed {
        part_t p;
        logic [3:0] waits;                 // for a block of these banks
        logic [3:0][SETB:0] block;         // {set, way}
    } wait_t;
    wire parts_valid, parts_full;
    wire wait_t head_q;
    wait_t head;
    always_comb begin
        head = head_q;
        if (!FULL) {head.p.two, head.p.second} = '0;
    end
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
        .clk, .reset, .push(a10_go), .din(wait_in), .pop(part_go), .dout(head_q), .valid(parts_valid), .count(parts_count)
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
    wire fills_full;
    logic [2:0] lines_popped;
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
        line_room <= line_room - (ask ? 7'(m_lines) : 7'd0) + 7'(lines_popped);
        if (reset) begin
            {rd_valid, asked} <= '0;
            line_room <= 7'(LINES);
        end
    end
    wire fill_valid;
    wire fill_t fill;
    wire fill_pop;
    g3d_fifo #(.W($bits(fill_t)), .DEPTH(32)) fills (
        .clk, .reset, .push(ask), .din(fill_t'{bank: pick, fmt: m.tag.fmt, narrow: m.tag.narrow, half: m.tag.half, upper: m.tag.at[3] && (!FULL || m.tag.fmt != 0), lines: m.lines, set: m.set, way: m.way, unused: m.unused, after: m.after}),
        .pop(fill_pop), .dout(fill), .valid(fill_valid), .full(fills_full), .count()
    );
    // The lines, the lower and upper halves in memories of their own. A block
    // begins with either one. Its halves are taken from there as they are
    // needed: 2x2 texels of the same parity class a clock. With 32 bits a texel
    // these are in two lines; the odd rows start with the other half, so that
    // one is always a lower and one an upper half.
    logic [$clog2(LINES)-1:0] line_in, line_out;
    logic [$clog2(LINES):0] lines_there;
    logic [1:0] f_step;
    wire [SEQ-1:0] f_distance = fill.after - part_done;
    wire f_through = fill.unused || f_distance == 0 || f_distance[SEQ-1];
    wire f_go = f_step != 0 || (fill_valid && lines_there >= 7'(fill.lines) && f_through);
    assign fill_pop = f_go && f_step == 2'd3;
    assign lines_popped = fill_pop ? fill.lines : 3'd0;
    wire f_wide = FULL && fill.fmt == 0, f_rows = two_byte_format(fill.fmt) && !fill.narrow;           // two halves for all, or for every two rows
    wire [5:0] lower_at = line_out + (f_wide ? 6'({f_step[1], f_step[0]}) : 6'(f_rows && f_step[1]) + 6'(fill.upper));
    wire [5:0] upper_at = line_out + (f_wide ? 6'({f_step[1], !f_step[0]}) : 6'(f_rows && f_step[1]));
    wire [63:0] lower, upper;
    g3d_table #(.W(64), .DEPTH(LINES)) lower_halves (.clk, .we(rsp_valid), .wa(line_in), .d(rsp_data[63:0]), .ra(lower_at), .q(lower));
    g3d_table #(.W(64), .DEPTH(LINES)) upper_halves (.clk, .we(rsp_valid), .wa(line_in), .d(rsp_data[127:64]), .ra(upper_at), .q(upper));
    logic d_valid;
    logic [1:0] d_step;
    logic [63:0] d_first, d_second;        // halves
    fill_t d;
    always_ff @(posedge clk) begin
        {d_second, d_first} <= fill.upper ? {lower, upper} : {upper, lower};
        {d, d_step, d_valid} <= {fill, f_step, f_go && !reset};
        f_step <= f_step + 2'(f_go);
        line_in <= line_in + 6'(rsp_valid);
        line_out <= line_out + 6'(lines_popped);
        lines_there <= lines_there + 7'(rsp_valid) - 7'(lines_popped);
        if (reset) {f_step, line_in, line_out, lines_there} <= '0;
    end

    // =============================================================== decode
    function automatic logic two_byte_format(input logic [4:0] f);
        return f == 5'd1 || f == 5'd2 || f == 5'd3 || f == 5'd6 || f == 5'd19 || f[4:2] == 3'b111;
    endfunction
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
    logic wide2, wide3, wide4;             // 32 bits a texel: other steps in the odd rows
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
    wire [127:0] code = {d_second, d_first};
    wire [63:0] color_half = d.fmt == 5'd8 ? d_first : d_second;
    always_ff @(posedge clk) begin
        dv <= reset ? '0 : {dv[2:0], d_valid};
        {d1, st1} <= {d, d_step};
        for (int k = 0; k < 4; k++) begin  // the texel in column {step[0], k[0]}, row {step[1], k[1]}
            automatic logic [3:0] n;
            automatic logic half;
            n = d.narrow ? {1'b0, d_step[1] || d.half, k[1], k[0]} : {d_step[1], k[1], d_step[0], k[0]};
            half = FULL && d.fmt == 0 ? d_step[0] ^ k[1] : n[2];
            raw1[k][31:16] <= code[64*(d_step[0] ^ k[1]) + 32*k[0] + 16 +: 16];
            raw1[k][15:0] <= code[64*half + 16*(FULL && d.fmt == 0 ? {k[0], 1'b0} : n[1:0]) +: 16];
            if ((!FULL || d.fmt != 0) && !two_byte_format(d.fmt)) raw1[k][7:0] <= FULL && d.fmt == 5'd9 ? {4'b0, code[4*n +: 4]} : code[8*n +: 8];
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
        {wide2, wide3, wide4} <= {FULL && d1.fmt == 0, wide2, wide3};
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
                5'd5: texel4[k] <= FULL ? {r[7:0], 24'hffffff} : 'x;
                5'd6: texel4[k] <= {r[15:8], {3{r[7:0]}}};
                5'b11???: texel4[k] <= {d3.fmt[2] ? r[15:8] : pal3[k][31:24], pal3[k][23:0]};
                5'd8: texel4[k] <= !FULL ? 'x : clear3 && ci3[k] == 2'd3 ? 32'd0 : {8'hff, mix};
                5'd9: texel4[k] <= FULL ? {{2{r[3:0]}}, mix} : 'x;
                5'd10: texel4[k] <= FULL ? {alpha3[k], mix} : 'x;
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
    //   1 addresses   2-3 texels read   4 texels in place   then 3 times 2 clocks of interpolation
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
            g3d_ram #(.W(32), .DEPTH(1 << (SETB + 5))) ram (.clk, .we(dv[3]), .wa({d4.bank, d4.set, d4.way, st4[1], st4[0] ^ (wide4 && k >= 2)}), .d(texel4[k]),
                                                           .ra(ra1[i][k]), .q(tq3[i][k]));
        end
    end
    // Even and odd columns and rows stay where they are: only the parts of
    // the two in the result depend on which one is first.
    logic [3:0][3:0][31:0] tx4;            // pixel, parity {row, column}
    logic [3:0][8:0] fu4f, fv4f, fv5f, fv6f;
    logic [7:0] frac4;
    logic two4, second4;
    always_ff @(posedge clk) begin
        r4v <= r3v && r3.last && !reset;
        for (int i = 0; i < 4; i++) if (r3v && r3.goes[i]) tx4[i] <= tq3[i];
        {fu4f, fv4f} <= {r3.fu, r3.fv};
        {fv6f, fv5f} <= {fv5f, fv4f};
        {frac4, two4, second4} <= {r3.frac, r3.two, r3.second};
    end
    wire v8, v10;
    wire [7:0] frac8, frac10;
    wire two8, second8;
    g3d_valid #(.N(4)) fv1 (.clk, .reset, .d(r4v), .q(v8), .any());
    // The first level waits for the second.
    g3d_valid #(.N(2)) fv2 (.clk, .reset, .d(v8 && (!two8 || second8)), .q(v10), .any());
    g3d_delay #(.W(10), .N(4)) fd8 (.clk, .d({frac4, two4, second4}), .q({frac8, two8, second8}));
    g3d_delay #(.W(8), .N(2)) fd10 (.clk, .d(frac8), .q(frac10));
    wire [8:0] part8f = second8 ? 9'(frac8) : 9'd256;      // of the level that comes last
    wire [3:0][31:0] out10;
    for (genvar i = 0; i < 4; i++) begin : filter
        for (genvar c = 0; c < 4; c++) begin : channel
            wire [7:0] up6, down6, level8;
            logic [7:0] first;
            g3d_lerp8 l0 (.clk, .a(tx4[i][0][8*c +: 8]), .b(tx4[i][1][8*c +: 8]), .f(fu4f[i]), .q(up6));
            g3d_lerp8 l1 (.clk, .a(tx4[i][2][8*c +: 8]), .b(tx4[i][3][8*c +: 8]), .f(fu4f[i]), .q(down6));
            g3d_lerp8 l2 (.clk, .a(up6), .b(down6), .f(fv6f[i]), .q(level8));
            always_ff @(posedge clk) if (v8 && !second8) first <= level8;
            if (FULL) g3d_lerp8 l3 (.clk, .a(first), .b(level8), .f(part8f), .q(out10[i][8*c +: 8]));
            else g3d_delay #(.W(8), .N(2)) l3 (.clk, .d(level8), .q(out10[i][8*c +: 8]));
        end
    end
    g3d_fifo #(.W(136), .DEPTH(32)) results_queue (
        .clk, .reset, .push(v10), .din({frac10, out10}), .pop(out_pop), .dout({out_factor, out_texel}), .valid(out_valid), .full(), .count(out_count)
    );
    assign looked_up = a10_go;
    assign missed = a10_go && (on10 & ~hit) != 0;
    assign idle = promised == 0 && av == 0 && !a8_valid && !a9_valid && !a10_valid && parts_count == 0 && results == 0 && !fill_valid && !d_valid && dv == 0;
endmodule

// a + (b - a) * f / 256, rounded, f from 0 to 256: 2 clocks, all of it in a
// DSP slice. Vivado does not find the slice's subtraction ahead of the
// multiplier by itself: the slice is written out for it.
module g3d_lerp8 (
    input  wire clk,
    input  wire [7:0] a, b,
    input  wire [8:0] f,
    output wire [7:0] q
);
`ifdef SYNTHESIS
    wire [47:0] p;
    DSP48E1 #(
        .USE_DPORT("TRUE"), .AREG(0), .ACASCREG(0), .BREG(0), .BCASCREG(0), .DREG(0), .ADREG(0), .CREG(1), .MREG(1), .PREG(1),
        .INMODEREG(0), .OPMODEREG(0), .ALUMODEREG(0), .CARRYINREG(0), .CARRYINSELREG(0)
    ) slice (
        .CLK(clk), .A({22'b0, a}), .D({17'b0, b}), .B({9'b0, f}), .C({32'b0, a, 8'h80}), .P(p),
        .INMODE(5'b01100), .OPMODE(7'b0110101), .ALUMODE(4'b0000),         // (D - A) * B + C
        .CARRYIN(1'b0), .CARRYINSEL(3'b000), .CEC(1'b1), .CEM(1'b1), .CEP(1'b1),
        .CEA1(1'b0), .CEA2(1'b0), .CEB1(1'b0), .CEB2(1'b0), .CED(1'b0), .CEAD(1'b0), .CECTRL(1'b0), .CEALUMODE(1'b0), .CEINMODE(1'b0), .CECARRYIN(1'b0),
        .RSTA(1'b0), .RSTB(1'b0), .RSTC(1'b0), .RSTD(1'b0), .RSTM(1'b0), .RSTP(1'b0), .RSTCTRL(1'b0), .RSTALUMODE(1'b0), .RSTINMODE(1'b0),
        .RSTALLCARRYIN(1'b0), .ACIN(30'b0), .BCIN(18'b0), .PCIN(48'b0), .CARRYCASCIN(1'b0), .MULTSIGNIN(1'b0),
        .ACOUT(), .BCOUT(), .PCOUT(), .CARRYCASCOUT(), .MULTSIGNOUT(), .CARRYOUT(), .OVERFLOW(), .UNDERFLOW(), .PATTERNDETECT(), .PATTERNBDETECT()
    );
    assign q = p[15:8];
`else
    logic signed [19:0] m1, c1, p2;
    always_ff @(posedge clk) begin
        m1 <= ($signed({2'b0, b}) - $signed({2'b0, a})) * $signed({1'b0, f});
        c1 <= {4'b0, a, 8'h80};
        p2 <= m1 + c1;
    end
    assign q = p2[15:8];
`endif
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
