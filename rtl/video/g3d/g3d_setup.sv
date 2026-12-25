// Triangle setup. The first stage takes a triangle a clock: it rounds the
// corners to 1/16 pixel, works out the area and the pixels the triangle can
// touch, and drops what faces away or covers nothing. The second stage works
// out the planes of the attributes, two a clock:
//
//   d1 = a1 - a0, d2 = a2 - a0
//   gx = d1 * p - d2 * q      p = dy2 / area    q = dy1 / area
//   gy = d2 * r - d1 * s      r = dx1 / area    s = dx2 / area
//   base = a0 + (gx * fx + gy * fy)     from corner 0 to the reference
//
// in floating point, then in fixed point relative to the largest value at
// the corners. The reference is the centre of the first pixel of the 8x4
// tile in which the triangle's pixels start.
//
// Triangles with gradients (g3d_grad) bring gx and gy along. Their largest
// values are those at the first corner and the changes to the other two:
//
//   to 1 = gx * dx1 + gy * dy1, to 2 = gx * dx2 + gy * dy2
//
// which the multipliers for d1 and d2 work out.
//
// A triangle takes as many clocks as it has pairs of attributes, 4 at least.
// The raster jobs overtake the arithmetic in their queue, but are only
// released once all planes are written.
module g3d_setup (
    input  wire clk, reset,
    input  wire job_valid,
    input  wire g3d_pkg::sjob_t job,
    output wire job_ready,
    output logic slots_released,
    // Contexts
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::sctx_t ctx_data,
    // Vertex buffer: written by the vertex engine, lent to the clipper
    input  wire vs_valid,
    input  wire [g3d_pkg::SLOTW-1:0] vs_slot,
    input  wire [2:0] vs_reg,
    input  wire [3:0] vs_mask,
    input  wire [3:0][31:0] vs_data,
    input  wire vb_take,
    input  wire [g3d_pkg::SLOTW-1:0] vb_slot,
    input  wire [2:0] vb_reg,
    output wire [127:0] vb_data,
    // Planes
    output logic plane_we_a, plane_we_b,
    output logic [g3d_pkg::TRIW-1:0] plane_tri,
    output logic [3:0] plane_pair,
    output g3d_pkg::plane_t plane_a, plane_b,
    output logic [7:0] plane_exp,
    output logic plane_steep,              // plane_a changes by 1/16 or more a pixel
    input  wire tri_free,                  // the interpolators are through with one
    // To the rasterizer
    output wire raster_valid,
    output wire g3d_pkg::rjob_t raster,
    input  wire raster_ready,
    output wire idle
);
    import g3d_pkg::*;

    (* ram_style = "distributed" *) logic [31:0] vx [1 << SLOTW], vy [1 << SLOTW];
    always_ff @(posedge clk)
        if (vs_valid && vs_reg == 3'd1) begin
            if (vs_mask[0]) vx[vs_slot] <= vs_data[0];
            if (vs_mask[1]) vy[vs_slot] <= vs_data[1];
        end

    // ============================================================= stage 1
    localparam int FD = 16;
    localparam int S1 = 8;                 // clocks
    typedef struct packed {
        sjob_t j;
        logic [10:0] px0, py0, px1, py1;
        logic signed [17:0] dx1, dy1, dx2, dy2;
        logic signed [18:0] fx, fy;        // from corner 0 to the reference, in 1/16 pixels
        logic signed [36:0] area;
    } front_t;
    wire [4:0] f_count;
    logic [4:0] f_reserved;
    wire f_pop;
    assign job_ready = job_valid && f_reserved < 5'(FD);
    wire [S1:0] sv;
    logic [S1-1:0] svr;
    assign sv = {svr, job_ready};
    always_ff @(posedge clk)
        if (reset) {svr, f_reserved} <= '0;
        else begin
            svr <= sv[S1-1:0];
            f_reserved <= f_reserved + 5'(job_ready) - 5'(f_pop);
        end

    function automatic logic [23:0] to_fixed(input logic [31:0] a);         // magnitude in 1/256
        logic signed [9:0] sh;
        sh = 10'sd142 - $signed({2'b0, a[30:23]});
        return a[30:23] == 0 || sh > 24 ? 24'd0 : sh <= 0 ? 24'hffffff : {1'b1, a[22:0]} >> sh[4:0];
    endfunction
    function automatic logic signed [16:0] rounded(input logic sign, input logic [23:0] m);
        logic signed [25:0] v;
        v = (sign ? -$signed({2'b0, m}) : $signed({2'b0, m})) + 26'sd8;
        return v[20:4];
    endfunction
    function automatic logic signed [16:0] min3(input logic signed [16:0] a, input logic signed [16:0] b, input logic signed [16:0] c);
        logic signed [16:0] m;
        m = a < b ? a : b;
        return m < c ? m : c;
    endfunction
    function automatic logic signed [16:0] max3(input logic signed [16:0] a, input logic signed [16:0] b, input logic signed [16:0] c);
        logic signed [16:0] m;
        m = a > b ? a : b;
        return m > c ? m : c;
    endfunction
    logic [5:0][31:0] c1;                  // x0 y0 x1 y1 x2 y2
    logic [5:0][23:0] c2;
    logic [5:0] sign2;
    logic signed [16:0] c3 [6];
    logic signed [16:0] lox4, hix4, loy4, hiy4, x04, y04, x05, y05;
    logic signed [17:0] dx14, dy14, dx24, dy24;
    logic signed [12:0] px05, px15, py05, py15;
    (* use_dsp = "yes" *) logic signed [35:0] ma6, mb6;
    logic signed [17:0] ma5a, ma5b, mb5a, mb5b;
    logic signed [36:0] area7;
    logic [10:0] px06, px16, py06, py16;
    logic empty6, empty7;
    logic signed [16:0] x06, y06;
    logic signed [18:0] fx7, fy7;
    wire sjob_t j1, j4, j5, j7;
    wire sctx_t sc5, sc7;
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(j5.ctx), .q(sc5));
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(j7.ctx), .q(sc7));
    g3d_delay #(.W($bits(sjob_t)), .N(1)) jd1 (.clk, .d(job), .q(j1));
    g3d_delay #(.W($bits(sjob_t)), .N(4)) jd2 (.clk, .d(j1), .q(j5));
    wire rect4;
    g3d_delay #(.W(1), .N(3)) rd4 (.clk, .d(j1.rect), .q(rect4));
    g3d_delay #(.W($bits(sjob_t)), .N(2)) jd3 (.clk, .d(j5), .q(j7));
    wire [71:0] d7;
    g3d_delay #(.W(72), .N(3)) dd (.clk, .d({dx14, dy14, dx24, dy24}), .q(d7));
    wire [43:0] box7;
    g3d_delay #(.W(44), .N(1)) bd (.clk, .d({px06, py06, px16, py16}), .q(box7));
    front_t f_in;
    always_ff @(posedge clk) begin
        c1 <= {vy[job.c], vx[job.c], vy[job.b], vx[job.b], vy[job.a], vx[job.a]};
        for (int i = 0; i < 6; i++) begin
            c2[i] <= to_fixed(c1[i]);
            sign2[i] <= c1[i][31];
            c3[i] <= rounded(sign2[i], c2[i]);
        end
        // 4: differences and extent
        dx14 <= c3[2] - c3[0];
        dy14 <= c3[3] - c3[1];
        dx24 <= c3[4] - c3[0];
        dy24 <= c3[5] - c3[1];
        lox4 <= min3(c3[0], c3[2], c3[4]);
        hix4 <= max3(c3[0], c3[2], c3[4]);
        loy4 <= min3(c3[1], c3[3], c3[5]);
        hiy4 <= max3(c3[1], c3[3], c3[5]);
        {x04, y04} <= {c3[0], c3[1]};
        // 5: the pixels whose centres are inside, the products
        px05 <= 13'((18'(lox4) + 18'sd7) >>> 4);
        px15 <= 13'((18'(hix4) - 18'sd9 + 18'({1'b0, !rect4})) >>> 4);     // (rectangles do not include their far sides)
        py05 <= 13'((18'(loy4) + 18'sd7) >>> 4);
        py15 <= 13'((18'(hiy4) - 18'sd9 + 18'({1'b0, !rect4})) >>> 4);
        {ma5a, ma5b, mb5a, mb5b} <= {dx14, dy24, dx24, dy14};
        {x05, y05} <= {x04, y04};
        // 6: within the scissor
        ma6 <= ma5a * ma5b;
        mb6 <= mb5a * mb5b;
        px06 <= px05 < $signed({2'b0, sc5.x0}) ? sc5.x0 : px05[10:0];
        py06 <= py05 < $signed({2'b0, sc5.y0}) ? sc5.y0 : py05[10:0];
        px16 <= px15 > $signed({2'b0, sc5.x1}) ? sc5.x1 : px15[10:0];
        py16 <= py15 > $signed({2'b0, sc5.y1}) ? sc5.y1 : py15[10:0];
        empty6 <= px05 > $signed({2'b0, sc5.x1}) || py05 > $signed({2'b0, sc5.y1}) ||
                  px15 < $signed({2'b0, sc5.x0}) || py15 < $signed({2'b0, sc5.y0}) || px05 > px15 || py05 > py15;
        {x06, y06} <= {x05, y05};
        // 7
        area7 <= 37'(ma6) - 37'(mb6);
        empty7 <= empty6;
        fx7 <= 19'($signed({4'b0, px06[10:3], 7'd8})) - 19'(x06);
        fy7 <= 19'($signed({4'b0, py06[10:2], 6'd8})) - 19'(y06);
        // 8
        f_in.j <= j7;
        f_in.j.null_job <= j7.null_job || empty7 || area7 == 0 ||
                              (!j7.grad && ((sc7.cull == 2'd1 && !area7[36]) || (sc7.cull == 2'd2 && area7[36])));
        {f_in.px0, f_in.py0, f_in.px1, f_in.py1} <= box7;
        {f_in.dx1, f_in.dy1, f_in.dx2, f_in.dy2} <= d7;
        {f_in.fx, f_in.fy, f_in.area} <= {fx7, fy7, area7};
    end
    wire f_valid;
    wire front_t f;
    g3d_fifo #(.W($bits(front_t)), .DEPTH(FD)) front (
        .clk, .reset, .push(svr[S1-1]), .din(f_in), .pop(f_pop), .dout(f), .valid(f_valid), .full(), .count(f_count)
    );

    // ============================================================= stage 2
    localparam int T = 44;                 // from a beat to its planes
    logic [9:0] beats;                     // pairs still to do of the current triangle
    logic [1:0] gap;
    logic [TRIW-1:0] next_tri, tri_now;
    logic [TRIW:0] tris_live;
    logic [4:0] raster_live;
    wire sctx_t fc;
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_c (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(f.j.ctx), .q(fc));
    wire [9:0] all_beats = {fc.secondary && fc.flat && !f.j.grad, {2{fc.secondary}}, {2{fc.primary}}, fc.rq[1], fc.tex[1], fc.rq[0], fc.tex[0], 1'b1};
    wire raster_room = raster_live != 5'd16;
    wire hold = vb_take;
    wire can_start = f_valid && beats == 0 && gap == 0 && raster_room && !hold;
    wire start = can_start && !f.j.null_job && tris_live != (TRIW+1)'(TRIS);
    wire skip_job = can_start && f.j.null_job;
    wire [9:0] doing = start ? all_beats : beats;
    logic [3:0] pair;
    always_comb begin
        pair = '0;
        for (int i = 9; i >= 0; i--) if (doing[i]) pair = 4'(i);
    end
    wire beat = start || (beats != 0 && !hold);
    wire [9:0] rest = doing & (doing - 10'd1);
    wire last_beat = beat && rest == 0;
    sjob_t cur;
    wire sjob_t now = start ? f.j : cur;
    wire sctx_t nc;
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_d (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(now.ctx), .q(nc));
    wire flat_now = nc.flat && !now.grad;
    // The queue's head goes with the first beat: what the later ones need is kept.
    assign f_pop = start || skip_job;
    wire [TRIW-1:0] tri_id = start ? next_tri : tri_now;
    always_ff @(posedge clk) begin
        slots_released <= (last_beat && now.release_slots) || (skip_job && f.j.release_slots);
        if (beat) beats <= rest;
        if (start) begin
            cur <= f.j;
            tri_now <= next_tri;
            next_tri <= next_tri + 1'b1;
            gap <= 2'd3;
        end else if (gap != 0) gap <= gap - 1'b1;
        tris_live <= tris_live + (TRIW+1)'(start) - (TRIW+1)'(tri_free);
        raster_live <= raster_live + 5'(start || (skip_job && f.j.marker)) - 5'(raster_valid && raster_ready);
        if (reset) {beats, gap, next_tri, tris_live, raster_live, slots_released} <= '0;
    end

    // ----------------------------------------------------- vertex attributes
    logic [2:0] vreg;
    always_comb
        case (pair)
            P_ZW: vreg = 3'd1;
            P_ST0, P_RQ0: vreg = 3'd4;
            P_ST1, P_RQ1: vreg = 3'd5;
            P_RG, P_BA: vreg = 3'd2;
            default: vreg = 3'd3;
        endcase
    wire use_prov = (flat_now && (pair == P_RG || pair == P_BA || pair == P_SRG)) || pair == P_SB;
    wire [SLOTW-1:0] va = vb_take ? vb_slot : use_prov ? now.prov : now.a;
    wire [SLOTW-1:0] vb = use_prov ? now.prov : now.b;
    wire [SLOTW-1:0] vc = use_prov ? now.prov : now.c;
    wire [2:0] vra = vb_take ? vb_reg : vreg;
    wire [3:0][31:0] qa, qb, qc;
    for (genvar l = 0; l < 4; l++) begin : vertex_buffer
        wire we = vs_valid && vs_mask[l];
        g3d_ram #(.W(32), .DEPTH(8 << SLOTW)) ra (.clk, .we, .wa({vs_slot, vs_reg}), .d(vs_data[l]), .ra({va, vra}), .q(qa[l]));
        g3d_ram #(.W(32), .DEPTH(8 << SLOTW)) rb (.clk, .we, .wa({vs_slot, vs_reg}), .d(vs_data[l]), .ra({vb, vreg}), .q(qb[l]));
        g3d_ram #(.W(32), .DEPTH(8 << SLOTW)) rc (.clk, .we, .wa({vs_slot, vs_reg}), .d(vs_data[l]), .ra({vc, vreg}), .q(qc[l]));
    end
    assign vb_data = qa;
    wire [3:0] pair2;
    g3d_delay #(.W(4), .N(2)) pd2 (.clk, .d(pair), .q(pair2));
    wire upper2 = pair2 == P_ZW || pair2 == P_RQ0 || pair2 == P_RQ1 || pair2 == P_BA || pair2 == P_SBF || pair2 == P_SB;
    logic [1:0][31:0] a0, a1, a2;          // clock 3, [0] the pair's first
    // Whether the triangle has gradients, some clocks after the beat
    wire grad3, grad4, grad6, grad8, grad21, grad26, grad28, grad29;
    g3d_delay #(.W(1), .N(3)) gd3 (.clk, .d(now.grad), .q(grad3));
    g3d_delay #(.W(1), .N(1)) gd4 (.clk, .d(grad3), .q(grad4));
    g3d_delay #(.W(1), .N(2)) gd6 (.clk, .d(grad4), .q(grad6));
    g3d_delay #(.W(1), .N(2)) gd8 (.clk, .d(grad6), .q(grad8));
    g3d_delay #(.W(1), .N(13)) gd21 (.clk, .d(grad8), .q(grad21));
    g3d_delay #(.W(1), .N(5)) gd26 (.clk, .d(grad21), .q(grad26));
    g3d_delay #(.W(1), .N(2)) gd28 (.clk, .d(grad26), .q(grad28));
    g3d_delay #(.W(1), .N(1)) gd29 (.clk, .d(grad28), .q(grad29));
    always_ff @(posedge clk) begin
        a0 <= upper2 ? qa[3:2] : qa[1:0];
        a1 <= upper2 ? qb[3:2] : qb[1:0];
        a2 <= upper2 ? qc[3:2] : qc[1:0];
    end

    // Largest exponents: of 1/w alone, of all coordinates of a texture
    function automatic logic [7:0] top3(input logic [31:0] x, input logic [31:0] y, input logic [31:0] z);
        logic [7:0] m;
        m = x[30:23] > y[30:23] ? x[30:23] : y[30:23];
        return m > z[30:23] ? m : z[30:23];
    endfunction
    wire [3:0] pair3, pair6;
    g3d_delay #(.W(4), .N(1)) pd3 (.clk, .d(pair2), .q(pair3));
    g3d_delay #(.W(4), .N(3)) pd6 (.clk, .d(pair3), .q(pair6));
    logic [7:0] ta4, tb4, tm5, tm6, tm7, exp7;
    logic [3:0] pair4, pair5, pair7;
    wire [7:0] tm4 = pair4 == P_ZW ? tb4 : ta4 > tb4 ? ta4 : tb4;
    wire next_rq5;
    always_ff @(posedge clk) begin
        ta4 <= top3(a0[0], grad3 ? '0 : a1[0], grad3 ? '0 : a2[0]);
        tb4 <= top3(a0[1], grad3 ? '0 : a1[1], grad3 ? '0 : a2[1]);
        {pair4, pair5, pair7} <= {pair3, pair4, pair6};
        {tm5, tm6, tm7} <= {tm4, tm5, tm6};
        // In clock 6, clock 5 has the next pair and clock 7 the one before.
        case (pair6)
            P_ST0, P_ST1: exp7 <= next_rq5 && !grad6 && tm5 > tm6 ? tm5 : tm6;
            P_RQ0, P_RQ1: exp7 <= !grad6 && tm7 > tm6 ? tm7 : tm6;
            default: exp7 <= tm6;
        endcase
    end
    wire beat5;
    g3d_valid #(.N(5)) bv5 (.clk, .reset, .d(beat), .q(beat5), .any());
    assign next_rq5 = beat5 && ((pair6 == P_ST0 && pair5 == P_RQ0) || (pair6 == P_ST1 && pair5 == P_RQ1));

    // ------------------------------------------------------- the triangle's own
    logic [1:0] phase;
    wire params = start || phase != 0;
    logic signed [36:0] ia;
    logic [4:0] ia_frac;
    logic signed [17:0] ib;
    front_t fk;
    wire [1:0] ph = start ? 2'd0 : phase;
    always_comb begin
        ia = ph == 2'd0 ? f.area : 37'(ph == 2'd1 ? fk.fx : fk.fy);
        ia_frac = ph == 2'd0 ? 5'd8 : 5'd4;
        case (ph)
            2'd0: ib = f.j.grad ? f.dx1 : f.dy2;
            2'd1: ib = fk.dy1;
            2'd2: ib = fk.j.grad ? fk.dy2 : fk.dx1;
            default: ib = fk.dx2;
        endcase
    end
    always_ff @(posedge clk) begin
        if (start) begin
            fk <= f;
            phase <= 2'd1;
        end else if (phase != 0) phase <= phase + 1'b1;
        if (reset) phase <= '0;
    end
    wire start3, start8, start12, start16;
    g3d_valid #(.N(3)) sv3 (.clk, .reset, .d(start), .q(start3), .any());
    g3d_valid #(.N(5)) sv8 (.clk, .reset, .d(start3), .q(start8), .any());
    g3d_valid #(.N(8)) sv16 (.clk, .reset, .d(start8), .q(start16), .any());
    wire [31:0] fa, fb, fb9, oa8, pq;
    g3d_i2f #(.W(37)) cva (.clk, .v(ia), .frac(ia_frac), .q(fa));
    g3d_i2f #(.W(18)) cvb (.clk, .v(ib), .frac(5'd4), .q(fb));
    g3d_rcp reciprocal (.clk, .a(fa), .q(oa8));
    g3d_delay #(.W(32), .N(6)) fbd (.clk, .d(fb), .q(fb9));
    logic [31:0] oa9;
    always_ff @(posedge clk) if (start8) oa9 <= grad8 ? 32'h3f800000 : oa8;
    g3d_fmul mpq (.clk, .a(fb9), .b(oa9), .q(pq));      // p, q, r, s in clocks 13 to 16
    logic [31:0] n1, n2, n3, p, q, r, s;
    always_ff @(posedge clk) begin
        {n1, n2, n3} <= {n2, n3, pq};
        if (start16) {p, q, r, s} <= {n1, n2, n3, pq};
    end
    // fx and fy leave their converter in clocks 4 and 5
    logic [31:0] fx, fy, fx4;
    logic start4, start5;
    always_ff @(posedge clk) begin
        {start5, start4} <= {start4, start3};
        if (start4) fx4 <= fa;
        if (start5) {fx, fy} <= {fx4, fa};
    end
    logic [31:0] fxk, fyk;
    wire [31:0] fx16, fy16;                // (up to three triangles are between the converter and here)
    g3d_delay #(.W(64), .N(10)) fd0 (.clk, .d({fx, fy}), .q({fx16, fy16}));
    always_ff @(posedge clk) if (start16) {fxk, fyk} <= {fx16, fy16};
    wire [31:0] fx26, fy26;
    g3d_delay #(.W(64), .N(9)) fd (.clk, .d({fxk, fyk}), .q({fx26, fy26}));

    // --------------------------------------------------------------- planes
    plane_t [1:0] plane44;
    wire [7:0] exp40;
    wire [3:0] pair40;
    wire [3:0] pair27;
    g3d_delay #(.W(4), .N(20)) ed27 (.clk, .d(pair7), .q(pair27));
    g3d_delay #(.W(4), .N(13)) ed40 (.clk, .d(pair27), .q(pair40));
    // Of triangles with gradients, exp7 is only the first corner's.
    wire [1:0][31:0] to1, to2;
    logic [1:0][7:0] change27;
    logic [7:0] change28, largest29, exp30;
    wire [7:0] exp28;
    g3d_delay #(.W(8), .N(21)) ed28 (.clk, .d(exp7), .q(exp28));
    always_ff @(posedge clk) begin
        for (int k = 0; k < 2; k++) change27[k] <= to1[k][30:23] > to2[k][30:23] ? to1[k][30:23] : to2[k][30:23];
        change28 <= pair27 == P_ZW || change27[1] > change27[0] ? change27[1] : change27[0];
        largest29 <= grad28 && change28 > exp28 ? change28 : exp28;
        exp30 <= largest29 + 8'(grad29);
    end
    g3d_delay #(.W(8), .N(10)) ed (.clk, .d(exp30), .q(exp40));
    wire [23:0] zoffset;
    logic [23:0] zoffset0;
    assign zoffset0 = nc.zoffset;
    g3d_delay #(.W(24), .N(43)) zd (.clk, .d(zoffset0), .q(zoffset));
    wire [3:0] pair43;
    g3d_delay #(.W(4), .N(3)) pd43 (.clk, .d(pair40), .q(pair43));
    for (genvar k = 0; k < 2; k++) begin : attribute
        wire [31:0] d1, d2, d1k, d2k, m0, m1, m2, m3, gx, gy, a1k, a2k, mx, my, offset, ref_value, a035, gx40, gy40;
        g3d_fadd s1 (.clk, .a(a1[k]), .b(grad3 ? '0 : a0[k] ^ 32'h80000000), .q(d1));
        g3d_fadd s2 (.clk, .a(a2[k]), .b(grad3 ? '0 : a0[k] ^ 32'h80000000), .q(d2));
        g3d_delay #(.W(64), .N(9)) dk (.clk, .d({d1, d2}), .q({d1k, d2k}));
        g3d_fmul f0 (.clk, .a(d1k), .b(p), .q(m0));
        g3d_fmul f1 (.clk, .a(d2k), .b(q), .q(m1));
        g3d_fmul f2 (.clk, .a(d2k), .b(r), .q(m2));
        g3d_fmul f3 (.clk, .a(d1k), .b(s), .q(m3));
        g3d_fadd g0 (.clk, .a(m0), .b(m1 ^ {!grad21, 31'b0}), .q(to1[k]));
        g3d_fadd g1 (.clk, .a(m2), .b(m3 ^ {!grad21, 31'b0}), .q(to2[k]));
        g3d_delay #(.W(64), .N(23)) gk (.clk, .d({a1[k], a2[k]}), .q({a1k, a2k}));
        assign {gx, gy} = grad26 ? {a1k, a2k} : {to1[k], to2[k]};
        g3d_fmul o0 (.clk, .a(gx), .b(fx26), .q(mx));
        g3d_fmul o1 (.clk, .a(gy), .b(fy26), .q(my));
        g3d_fadd o2 (.clk, .a(mx), .b(my), .q(offset));
        g3d_delay #(.W(32), .N(32)) ad (.clk, .d(a0[k]), .q(a035));
        g3d_fadd o3 (.clk, .a(a035), .b(offset), .q(ref_value));
        g3d_delay #(.W(64), .N(14)) gd (.clk, .d({gx, gy}), .q({gx40, gy40}));
        if (k == 0) begin : steepness
            logic steep41;
            always_ff @(posedge clk) steep41 <= gx40[30:23] >= 8'd123 || gy40[30:23] >= 8'd123;
            g3d_delay #(.W(1), .N(3)) std (.clk, .d(steep41), .q(plane_steep));
        end
        // Colours and depth have a fixed scale, the others their exponent.
        wire scaled = k == 1 ? pair40 >= P_ZW && pair40 <= P_RQ1 : pair40 >= P_ST0 && pair40 <= P_RQ1;
        logic [7:0] e;
        assign e = scaled ? exp40 : 8'd125;
        wire [35:0] base43, dx43, dy43;
        g3d_f2fix c0 (.clk, .a(ref_value), .e, .q(base43));
        g3d_f2fix c1 (.clk, .a(gx40), .e, .q(dx43));
        g3d_f2fix c2 (.clk, .a(gy40), .e, .q(dy43));
        always_ff @(posedge clk)
            plane44[k] <= '{base: base43 + (k == 0 && pair43 == P_ZW ? {{2{zoffset[23]}}, zoffset, 10'b0} : 36'd0), dx: dx43, dy: dy43};
    end

    // --------------------------------------------------------------- results
    wire [9:0] side44;
    wire flat44, commit;
    g3d_delay #(.W(10), .N(T)) sided (.clk, .d({flat_now, tri_id, pair}), .q(side44));
    wire beat44;
    wire any_beat, any_commit;
    g3d_valid #(.N(T)) bv (.clk, .reset, .d(beat), .q(beat44), .any(any_beat));
    g3d_valid #(.N(T + 1)) cv (.clk, .reset, .d(last_beat || (skip_job && f.j.marker)), .q(commit), .any(any_commit));
    wire [7:0] exp44;
    g3d_delay #(.W(8), .N(4)) e44 (.clk, .d(exp40), .q(exp44));
    assign {flat44, plane_tri} = side44[9:4];
    assign plane_pair = side44[3:0] == P_SB ? P_SBF : side44[3:0];
    assign plane_we_a = beat44 && !(flat44 && side44[3:0] == P_SBF);
    assign plane_we_b = beat44 && side44[3:0] != P_SB;
    assign plane_a = plane44[0];
    assign plane_b = plane44[1];
    assign plane_exp = exp44;

    // ================================================================ edges
    // One a clock: the vector, its corner's distance to the reference, two
    // products.
    logic [2:0] ev1, ev2, ev3;             // which edge
    logic signed [17:0] ex1, ey1, ex2, ey2, ex3, ey3;
    logic signed [18:0] ox1, oy1;
    logic signed [18:0] ox2, oy2, ox3, oy3;
    wire flip = start ? f.area[36] : fk.area[36];
    logic flip1, inclusive3;
    wire front_t fe = start ? f : fk;
    logic [2:0] ev4, ev5;
    (* use_dsp = "yes" *) logic signed [36:0] pe4, qe4;
    logic signed [37:0] sum5;
    logic inclusive4;
    logic [35:0] step4, step5;
    always_ff @(posedge clk) begin
        ev1 <= !params ? 3'b0 : ph == 2'd0 ? 3'b001 : ph == 2'd1 ? 3'b010 : ph == 2'd2 ? 3'b100 : 3'b0;
        flip1 <= flip;
        {ox1, oy1} <= ph == 2'd1 ? {19'(fe.fx - fe.dx1), 19'(fe.fy - fe.dy1)} : {fe.fx, fe.fy};
        case (ph)
            2'd0: {ex1, ey1} <= {fe.dx1, fe.dy1};
            2'd1: {ex1, ey1} <= {18'(fe.dx2 - fe.dx1), 18'(fe.dy2 - fe.dy1)};
            default: {ex1, ey1} <= {18'(-fe.dx2), 18'(-fe.dy2)};
        endcase
        if (fe.j.rect) {ex1, ey1} <= '0;   // everywhere inside
        ev2 <= ev1;
        {ex2, ey2} <= flip1 ? {18'(-ex1), 18'(-ey1)} : {ex1, ey1};
        {ox2, oy2} <= {ox1, oy1};
        {ev3, ex3, ey3, ox3, oy3} <= {ev2, ex2, ey2, ox2, oy2};
        inclusive3 <= (ey2 == 0 && !ex2[17]) || ey2[17];
        ev4 <= ev3;
        pe4 <= ex3 * oy3;
        qe4 <= ey3 * ox3;
        inclusive4 <= inclusive3;
        step4 <= {18'(-ey3), ex3};
        ev5 <= ev4;
        sum5 <= 38'(pe4) - 38'(qe4) - 38'(!inclusive4);
        step5 <= step4;
        if (reset) {ev1, ev2, ev3, ev4, ev5} <= '0;
    end
    // The job is complete with its third edge. A marker waits for a triangle before it.
    rjob_t building, waiting_job;
    wire marker5;
    g3d_valid #(.N(8)) mv (.clk, .reset, .d(skip_job && f.j.marker), .q(marker5), .any());
    wire [2:0] mctx;
    g3d_delay #(.W(3), .N(8)) md (.clk, .d(f.j.ctx), .q(mctx));
    wire [$bits(rjob_t)-1:0] head_d;
    logic [51:0] h [6];
    wire [51:0] h0 = {tri_id, f.j.ctx, f.px0, f.py0, f.px1, f.py1};
    logic [51:0] hk;
    logic edges_done;
    always_ff @(posedge clk) begin
        if (start) h[0] <= h0;
        if (ev1[0]) h[1] <= h[0];          // (starts are 4 clocks apart)
        for (int k = 0; k < 3; k++)
            if (ev5[k]) {building.e[k], building.ex[k], building.ey[k]} <= {sum5[37:4], step5};
        if (ev5[0]) {building.tri_id, building.ctx, building.x0, building.y0, building.x1, building.y1} <= h[1];
        building.marker <= 1'b0;
        edges_done <= ev5[2] && !reset;
    end
    always_comb begin
        waiting_job = building;
        waiting_job.marker = 1'b0;
        if (marker5) begin
            waiting_job.marker = 1'b1;
            waiting_job.ctx = mctx;
        end
    end
    wire rq_valid;
    g3d_fifo #(.W($bits(rjob_t)), .DEPTH(16)) raster_queue (
        .clk, .reset, .push(edges_done || marker5), .din(waiting_job), .pop(raster_valid && raster_ready), .dout(raster),
        .valid(rq_valid), .full(), .count()
    );
    logic [4:0] committed;
    assign raster_valid = rq_valid && committed != 0;
    always_ff @(posedge clk)
        if (reset) committed <= '0;
        else committed <= committed + 5'(commit) - 5'(raster_valid && raster_ready);
    assign idle = !job_valid && svr == 0 && !f_valid && beats == 0 && raster_live == 0;
endmodule
