// Triangle setup. The first stage takes a triangle a clock: it rounds the
// corners to 1/16 pixel, works out the area and the pixels the triangle can
// touch, and drops what faces away or covers nothing. The second stage works
// out the planes of the attributes, two a clock:
//
//   d1 = a1 - a0, d2 = a2 - a0
//   gx = (d1 * dy2 - d2 * dy1) / area
//   gy = (d2 * dx1 - d1 * dx2) / area
//   base = a0 + gx * fx + gy * fy       from corner 0 to the reference
//
// in fixed point relative to the largest value at the corners: multipliers
// in a row, exact up to the quotient. The reference is the centre of the
// first pixel of the 8x4 tile in which the triangle's pixels start.
//
// Triangles with gradients (g3d_grad) bring gx and gy along, and the
// multipliers pass them on. Their largest values are those at the first
// corner and the changes to the other two:
//
//   to 1 = gx * dx1 + gy * dy1, to 2 = gx * dx2 + gy * dy2
//
// They go through the same multipliers before, with the attributes that
// need it, to find the exponents of these.
//
// A triangle takes as many clocks as it has pairs of attributes, 4 at least.
// The raster jobs overtake the arithmetic in their queue, but are only
// released once all planes are written.
//
// Without FULL there are only triangles with gradients. They need no
// division, and of the secondary colour, which is grey, only blue is worked
// out.
module g3d_setup #(
    parameter bit FULL = 1,
    parameter int UNITS = 2
) (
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

    // The positions in 1/16 pixels, two clocks after the vertex engine has them
    function automatic logic [23:0] to_fixed(input logic [31:0] a);         // magnitude in 1/256
        logic signed [9:0] sh;
        sh = 10'sd142 - $signed({2'b0, a[30:23]});
        return a[30:23] == 0 || sh > 24 ? 24'd0 : sh <= 0 ? 24'hffffff : {1'b1, a[22:0]} >> sh[4:0];
    endfunction
    typedef logic signed [16:0] pos_t;
    function automatic pos_t rounded(input logic sign, input logic [23:0] m);
        logic signed [25:0] v;
        v = (sign ? -$signed({2'b0, m}) : $signed({2'b0, m})) + 26'sd8;
        return v[20:4];
    endfunction
    pos_t [1:0] p0, p1, p2;                // {y, x} of the corners, clock 2
    logic [1:0] xy_we1, xy_we2;
    logic [SLOTW-1:0] xy_slot1, xy_slot2;
    logic [1:0] xy_sign1;
    logic [1:0][23:0] xy_mag1;
    pos_t [1:0] xy2;
    wire sjob_t j1;
    always_ff @(posedge clk) begin
        xy_we1 <= vs_valid && vs_reg == 3'd1 ? vs_mask[1:0] : 2'b00;
        {xy_we2, xy_slot2, xy_slot1} <= {xy_we1, xy_slot1, vs_slot};
        for (int i = 0; i < 2; i++) begin
            xy_mag1[i] <= to_fixed(vs_data[i]);
            xy_sign1[i] <= vs_data[i][31];
            xy2[i] <= rounded(xy_sign1[i], xy_mag1[i]);
        end
    end
    for (genvar i = 0; i < 2; i++) begin : axis
        (* ram_style = "distributed" *) pos_t pos [1 << SLOTW];
        always_ff @(posedge clk) begin
            if (xy_we2[i]) pos[xy_slot2] <= xy2[i];
            p0[i] <= pos[j1.a];
            p1[i] <= pos[j1.b];
            p2[i] <= pos[j1.c];
        end
    end

    // ============================================================= stage 1
    localparam int FD = 16;
    localparam int S1 = 8;                 // clocks
    typedef struct packed {
        sjob_t j;
        logic [10:0] px0, py0, px1, py1;
        logic signed [17:0] dx1, dy1, dx2, dy2;
        logic signed [17:0] fx, fy;        // from corner 0 to the reference, in 1/16 pixels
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

    pos_t [1:0] a3, b3, c3, a6, lo4, hi4;
    logic signed [1:0][17:0] d13, d23, m4a, m4b, m5a, m5b;           // corners 1 and 2 from corner 0
    logic [1:0] swap3;                     // corner 1 is beyond corner 2
    logic signed [1:0][12:0] first5, last5;
    (* use_dsp = "yes" *) logic signed [35:0] ma6, mb6;
    logic signed [36:0] area7;
    logic [1:0][10:0] first6, last6;
    logic out6, empty7;
    logic signed [1:0][17:0] f7;
    wire sjob_t j5, j7;
    wire sctx_t sc5_q;
    wire sctx_t sc5 = s_part(sc5_q, FULL, UNITS);
    wire [1:0] cull7;
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(j5.ctx), .q(sc5_q));
    g3d_delay #(.W(2), .N(2)) cud (.clk, .d(sc5.cull), .q(cull7));
    wire [1:0][10:0] sc_first = {sc5.y0, sc5.x0}, sc_last = {sc5.y1, sc5.x1};
    g3d_delay #(.W($bits(sjob_t)), .N(1)) jd1 (.clk, .d(job), .q(j1));
    g3d_delay #(.W($bits(sjob_t)), .N(4)) jd2 (.clk, .d(j1), .q(j5));
    wire rect4;
    g3d_delay #(.W(1), .N(3)) rd4 (.clk, .d(j1.rect), .q(rect4));
    g3d_delay #(.W($bits(sjob_t)), .N(2)) jd3 (.clk, .d(j5), .q(j7));
    wire [71:0] d7;
    g3d_delay #(.W(72), .N(4)) dd (.clk, .d({d13, d23}), .q(d7));
    wire [43:0] box7;
    g3d_delay #(.W(44), .N(1)) bd (.clk, .d({first6, last6}), .q(box7));
    g3d_delay #(.W(34), .N(4)) ad6 (.clk, .d(p0), .q(a6));
    front_t f_in;
    always_ff @(posedge clk) begin
        {a3, b3, c3} <= {p0, p1, p2};
        for (int i = 0; i < 2; i++) begin
            // 3, 4: differences and extent
            d13[i] <= 18'($signed(p1[i])) - 18'($signed(p0[i]));
            d23[i] <= 18'($signed(p2[i])) - 18'($signed(p0[i]));
            swap3[i] <= $signed(p1[i]) > $signed(p2[i]);
            lo4[i] <= swap3[i] ? (d23[i][17] ? c3[i] : a3[i]) : (d13[i][17] ? b3[i] : a3[i]);
            hi4[i] <= swap3[i] ? (d13[i][17] ? a3[i] : b3[i]) : (d23[i][17] ? a3[i] : c3[i]);
            // 5: the pixels whose centres are inside
            first5[i] <= 13'((18'($signed(lo4[i])) + 18'sd7) >>> 4);
            last5[i] <= 13'((18'($signed(hi4[i])) - 18'sd9 + 18'($signed({1'b0, !rect4}))) >>> 4);      // (rectangles do not include their far sides)
            // 6: within the scissor
            first6[i] <= $signed(first5[i]) < $signed({2'b0, sc_first[i]}) ? sc_first[i] : first5[i][10:0];
            last6[i] <= $signed(last5[i]) > $signed({2'b0, sc_last[i]}) ? sc_last[i] : last5[i][10:0];
        end
        out6 <= last5[0][12] || last5[1][12] || first5[0][12:11] == 2'b01 || first5[1][12:11] == 2'b01;
        // The products
        {m4a, m4b} <= {d13[0], d23[0], d23[1], d13[1]};
        {m5a, m5b} <= {m4a, m4b};
        ma6 <= $signed(m5a[1]) * $signed(m5b[1]);
        mb6 <= $signed(m5a[0]) * $signed(m5b[0]);
        // 7
        area7 <= 37'(ma6) - 37'(mb6);
        empty7 <= out6 || first6[0] > last6[0] || first6[1] > last6[1];
        f7[0] <= {3'b0, first6[0][10:3], 7'd8} - 18'($signed(a6[0]));
        f7[1] <= {3'b0, first6[1][10:2], 6'd8} - 18'($signed(a6[1]));
        // 8
        f_in.j <= j7;
        f_in.j.null_job <= j7.null_job || empty7 || area7 == 0 ||
                              (FULL && !j7.grad && !j7.rect && ((cull7 == 2'd1 && !area7[36]) || (cull7 == 2'd2 && area7[36])));
        {f_in.py0, f_in.px0, f_in.py1, f_in.px1} <= box7;
        {f_in.dy1, f_in.dx1, f_in.dy2, f_in.dx2} <= d7;
        {f_in.fy, f_in.fx, f_in.area} <= {f7, area7};
    end
    wire f_valid;
    wire front_t f;
    g3d_fifo #(.W($bits(front_t)), .DEPTH(FD)) front (
        .clk, .reset, .push(svr[S1-1]), .din(f_in), .pop(f_pop), .dout(f), .valid(f_valid), .full(), .count(f_count)
    );

    // ============================================================= stage 2
    localparam int T = 31;                 // from a beat to its planes
    localparam int PROBE = 14;             // from an attribute's first pass to the second
    logic [9:0] beats;                     // pairs still to do of the current triangle
    logic [1:0] gap;
    logic probing;                         // the first pass of a triangle with gradients
    logic [3:0] pause;                     // before the second
    logic [TRIW-1:0] next_tri, tri_now;
    logic [TRIW:0] tris_live;
    logic [4:0] raster_live;
    front_t fk;                            // the current triangle, from its second clock on
    wire raster_room = raster_live != 5'd16;
    wire hold = vb_take;
    wire can_start = f_valid && beats == 0 && gap == 0 && raster_room && !hold;
    wire start = can_start && !f.j.null_job && tris_live != (TRIW+1)'(TRIS);
    wire skip_job = can_start && f.j.null_job;
    wire sjob_t now = start ? f.j : fk.j;
    wire sctx_t nc_q;
    wire sctx_t nc = s_part(nc_q, FULL, UNITS);
    g3d_table #(.W($bits(sctx_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx_data), .ra(now.ctx), .q(nc_q));
    wire gradients = !FULL || now.grad || now.rect;
    wire [9:0] all_beats = {nc.secondary && nc.flat && !gradients, nc.secondary, FULL && nc.secondary, {2{nc.primary}}, nc.rq[1], nc.tex[1], nc.rq[0], nc.tex[0], 1'b1};
    wire probe = start ? f.j.grad : probing;               // (pixels have no texture, and their 1/w does not change)
    wire [9:0] doing = start ? (f.j.grad ? all_beats & 10'h1f : all_beats) : beats;
    logic [3:0] pair;
    always_comb begin
        pair = '0;
        for (int i = 9; i >= 0; i--) if (doing[i]) pair = 4'(i);
    end
    wire beat = start || (beats != 0 && !hold && (probing || pause == 0));
    wire [9:0] rest = doing & (doing - 10'd1);
    wire last_beat = beat && rest == 0 && !probe;
    wire flat_now = nc.flat && !gradients;
    // The queue's head goes with the first beat: what the later ones need is kept.
    assign f_pop = start || skip_job;
    wire [TRIW-1:0] tri_id = start ? next_tri : tri_now;
    always_ff @(posedge clk) begin
        slots_released <= (last_beat && now.release_slots) || (skip_job && f.j.release_slots);
        if (beat) begin
            beats <= probe && rest == 0 ? all_beats : rest;
            probing <= probe && rest != 0;
        end
        if (start) pause <= f.j.grad ? 4'(PROBE - 1) : 4'd0;
        else if (pause != 0 && !hold) pause <= pause - 1'b1;
        if (start || skip_job) fk <= f;
        if (start) begin
            tri_now <= next_tri;
            next_tri <= next_tri + 1'b1;
            gap <= 2'd3;
        end else if (gap != 0) gap <= gap - 1'b1;
        tris_live <= tris_live + (TRIW+1)'(start) - (TRIW+1)'(tri_free);
        raster_live <= raster_live + 5'(start || (skip_job && f.j.marker)) - 5'(raster_valid && raster_ready);
        if (reset) {beats, gap, probing, pause, next_tri, tris_live, raster_live, slots_released} <= '0;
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
    wire use_prov = FULL && ((flat_now && (pair == P_RG || pair == P_BA || pair == P_SRG)) || pair == P_SB);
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
    // Whether the triangle has gradients, and this is the first pass, some clocks after the beat
    wire grad3, probe3, grad6, grad7, probe7, grad9, grad10, probe10;
    g3d_delay #(.W(1), .N(3)) pbd3 (.clk, .d(probe), .q(probe3));
    g3d_delay #(.W(1), .N(4)) pbd7 (.clk, .d(probe3), .q(probe7));
    g3d_delay #(.W(1), .N(3)) pbd10 (.clk, .d(probe7), .q(probe10));
    if (FULL) begin : kinds
        g3d_delay #(.W(1), .N(3)) gd3 (.clk, .d(gradients), .q(grad3));
        g3d_delay #(.W(1), .N(3)) gd6 (.clk, .d(grad3), .q(grad6));
        g3d_delay #(.W(1), .N(1)) gd7 (.clk, .d(grad6), .q(grad7));
        g3d_delay #(.W(1), .N(2)) gd9 (.clk, .d(grad7), .q(grad9));
        g3d_delay #(.W(1), .N(1)) gd10 (.clk, .d(grad9), .q(grad10));
    end else begin : kinds
        assign {grad3, grad6, grad7, grad9, grad10} = '1;
    end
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
    wire second3 = grad3 && !probe3;
    wire [7:0] tm4 = pair4 == P_ZW ? tb4 : ta4 > tb4 ? ta4 : tb4;
    wire next_rq5;
    always_ff @(posedge clk) begin
        ta4 <= top3(probe3 ? '0 : a0[0], second3 ? '0 : a1[0], second3 ? '0 : a2[0]);
        tb4 <= top3(probe3 ? '0 : a0[1], second3 ? '0 : a1[1], second3 ? '0 : a2[1]);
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

    // The exponents that the first pass has found
    logic [7:0] exp8, change;
    wire [7:0] change7;
    wire change_we;
    wire [3:0] change_pair;
    g3d_table #(.W(8), .DEPTH(8)) changes (.clk, .we(change_we), .wa(change_pair[2:0]), .d(change), .ra(pair7[2:0]), .q(change7));
    wire probed7;
    g3d_delay #(.W(1), .N(7)) prd (.clk, .d(now.grad), .q(probed7));
    always_ff @(posedge clk) exp8 <= (probed7 && !probe7 && change7 > exp7 ? change7 : exp7) + 8'(grad7 && !probe7);
    logic [3:0] pair8;
    always_ff @(posedge clk) pair8 <= pair7;

    // ------------------------------------------------------- the triangle's own
    // They follow the attributes: valid from a triangle's first pair to its last.
    wire signed [17:0] dx1, dy1, dx2, dy2;                       // clock 10
    g3d_delay #(.W(72), .N(9)) vd (.clk, .d({fk.dx1, fk.dy1, fk.dx2, fk.dy2}), .q({dx1, dy1, dx2, dy2}));
    logic signed [17:0] fp, fq, fr, fs;                          // factors, clock 11
    always_ff @(posedge clk) begin
        fp <= probe10 ? dx1 : grad10 ? 18'sd1 : dy2;             // to 1 = d1 fp + d2 fq
        fq <= probe10 ? dy1 : grad10 ? 18'sd0 : -dy1;
        fr <= probe10 ? dy2 : grad10 ? 18'sd1 : dx1;             // to 2 = d2 fr + d1 fs
        fs <= probe10 ? dx2 : grad10 ? 18'sd0 : -dx2;
    end
    wire signed [24:0] inverse17;
    wire [5:0] shift22;                    // of the products by it: 16 more
    if (FULL) begin : division
        wire [31:0] farea4, inverse9;
        g3d_i2f #(.W(37)) cva (.clk, .v(fk.area), .frac(5'd0), .q(farea4));
        g3d_rcp reciprocal (.clk, .a(farea4), .q(inverse9));
        logic signed [24:0] inverse10;
        logic [5:0] shift10;
        always_ff @(posedge clk) begin
            inverse10 <= inverse9[31] ? -$signed({2'b01, inverse9[22:0]}) : $signed({2'b01, inverse9[22:0]});
            shift10 <= 6'(8'd127 - inverse9[30:23]);
            if (grad9) {inverse10, shift10} <= {25'sh0800000, 6'd4};                      // (1/16: 1/16 pixels to pixels)
        end
        g3d_delay #(.W(25), .N(7)) ivd (.clk, .d(inverse10), .q(inverse17));
        g3d_delay #(.W(6), .N(12)) shd (.clk, .d(shift10), .q(shift22));
    end else begin : no_division
        assign {inverse17, shift22} = {25'sh0800000, 6'd4};
    end
    wire signed [17:0] fx24, fy24;
    g3d_delay #(.W(36), .N(23)) fd (.clk, .d({fk.fx, fk.fy}), .q({fx24, fy24}));

    // --------------------------------------------------------------- planes
    plane_t [1:0] planes;
    wire [23:0] zoffset;
    wire [3:0] pair30;
    g3d_delay #(.W(24), .N(T-1)) zd (.clk, .d(nc.zoffset), .q(zoffset));
    g3d_delay #(.W(4), .N(T-9)) pd30 (.clk, .d(pair8), .q(pair30));
    wire signed [1:0][50:0] to1, to2;      // clock 17
    for (genvar k = 0; k < 2; k++) begin : attribute
        // Colours and depth have a fixed scale, the others their exponent.
        wire scaled = k == 1 ? pair8 >= P_ZW && pair8 <= P_RQ1 : pair8 >= P_ST0 && pair8 <= P_RQ1;
        wire [7:0] e = scaled ? exp8 : 8'd125;
        wire [2:0][31:0] a8;
        wire [2:0][35:0] v10;
        g3d_delay #(.W(96), .N(5)) ad (.clk, .d({a2[k], a1[k], a0[k]}), .q(a8));
        for (genvar i = 0; i < 3; i++) begin : corner
            g3d_f2fix c (.clk, .a(a8[i]), .e, .q(v10[i]));
        end
        logic signed [32:0] d1, d2;        // the lowest bits would not count
        always_ff @(posedge clk) begin
            d1 <= v10[1][35:3] - (grad10 ? 33'd0 : v10[0][35:3]);
            d2 <= v10[2][35:3] - (grad10 ? 33'd0 : v10[0][35:3]);
        end
        g3d_dot #(.W(33), .OW(51)) n1 (.clk, .x(d1), .y(d2), .p(fp), .q(fq), .r(to1[k]));
        g3d_dot #(.W(33), .OW(51)) n2 (.clk, .x(d2), .y(d1), .p(fr), .q(fs), .r(to2[k]));
        // Over the area: the product in 60 bits, of which the shift chooses 36
        wire [1:0][59:0] product;
        logic [1:0][51:0] part23;
        logic [1:0][3:0] over23, over24;
        logic [1:0][35:0] g24;
        wire [3:0] shift23;
        if (FULL) begin : quotients
            g3d_quotient m1 (.clk, .n(to1[k]), .v(inverse17), .r(product[0]));
            g3d_quotient m2 (.clk, .n(to2[k]), .v(inverse17), .r(product[1]));
            g3d_delay #(.W(4), .N(1)) sh (.clk, .d(shift22[3:0]), .q(shift23));
        end else begin : quotients         // times 2^23, without the last 16 bits
            wire [1:0][50:0] to22;
            g3d_delay #(.W(102), .N(5)) td (.clk, .d({to2[k], to1[k]}), .q(to22));
            assign product = {{{2{to22[1][50]}}, to22[1], 7'b0}, {{2{to22[0][50]}}, to22[0], 7'b0}};
            assign shift23 = shift22[3:0];
        end
        always_ff @(posedge clk) begin
            for (int i = 0; i < 2; i++) begin
                part23[i] <= 52'($signed(product[i]) >>> {shift22[5:4], 4'b0});
                g24[i] <= 36'(part23[i] >> shift23);
            end
        end
        if (k == 0) begin : steepness      // 1/16 or more: from bit 30 on it is not all sign
            logic [1:0] sign23, beyond23, steep24;
            always_ff @(posedge clk)
                for (int i = 0; i < 2; i++) begin
                    automatic logic any;
                    sign23[i] <= product[i][59];
                    beyond23[i] <= shift22[5:4] == 0 && product[i][58:52] != {7{product[i][59]}};
                    any = beyond23[i];
                    for (int b = 30; b < 52; b++) any |= part23[i][b] != sign23[i] && 5'(b - 30) >= 5'(shift23);
                    steep24[i] <= any;
                end
            g3d_delay #(.W(1), .N(T-24)) std (.clk, .d(|steep24), .q(plane_steep));
        end
        wire [39:0] offset;
        wire [35:0] a30;
        g3d_dot #(.W(36), .OW(40)) o (.clk, .x(g24[0]), .y(g24[1]), .p(fx24), .q(fy24), .r(offset));
        g3d_delay #(.W(36), .N(20)) a0d (.clk, .d(v10[0]), .q(a30));
        g3d_delay #(.W(72), .N(T-24)) gd (.clk, .d(g24), .q({planes[k].dy, planes[k].dx}));
        always_ff @(posedge clk)
            planes[k].base <= a30 + offset[39:4] + (k == 0 && pair30 == P_ZW ? {{2{zoffset[23]}}, zoffset, 10'b0} : 36'd0);
    end
    // Of the first pass: the exponent of the larger change. Depth has none.
    logic [26:0] size18;
    logic [4:0] top19;
    wire [7:0] exp19;
    wire [3:0] pair17;
    g3d_delay #(.W(8), .N(11)) ed19 (.clk, .d(exp8), .q(exp19));
    g3d_delay #(.W(4), .N(9)) pd17 (.clk, .d(pair8), .q(pair17));
    g3d_delay #(.W(4), .N(3)) pd20 (.clk, .d(pair17), .q(change_pair));
    always_ff @(posedge clk) begin
        for (int b = 0; b < 27; b++)
            size18[b] <= to1[1][24 + b] != to1[1][50] || to2[1][24 + b] != to2[1][50] ||
                         (pair17 != P_ZW && (to1[0][24 + b] != to1[0][50] || to2[0][24 + b] != to2[0][50]));
        top19 <= '0;
        for (int b = 0; b < 27; b++) if (size18[b]) top19 <= 5'(b);
        change <= exp19 + 8'(top19) < 8'd9 ? 8'd0 : exp19 + 8'(top19) - 8'd9;
    end
    g3d_valid #(.N(20)) cwv (.clk, .reset, .d(beat && probe), .q(change_we), .any());

    // --------------------------------------------------------------- results
    wire [9:0] side;
    wire flat_out, commit;
    g3d_delay #(.W(10), .N(T)) sided (.clk, .d({flat_now, tri_id, pair}), .q(side));
    wire beat_out;
    wire any_beat, any_commit;
    g3d_valid #(.N(T)) bv (.clk, .reset, .d(beat && !probe), .q(beat_out), .any(any_beat));
    g3d_valid #(.N(T + 1)) cv (.clk, .reset, .d(last_beat || (skip_job && f.j.marker)), .q(commit), .any(any_commit));
    g3d_delay #(.W(8), .N(T-8)) ed (.clk, .d(exp8), .q(plane_exp));
    assign {flat_out, plane_tri} = {FULL && side[9], side[8:4]};
    assign plane_pair = FULL && side[3:0] == P_SB ? P_SBF : side[3:0];
    assign plane_we_a = beat_out && !(flat_out && side[3:0] == P_SBF);
    assign plane_we_b = beat_out && !(FULL && side[3:0] == P_SB);
    assign plane_a = planes[0];
    assign plane_b = planes[1];

    // ================================================================ edges
    // One a clock: the vector, its corner's distance to the reference, two
    // products. They go to the queue one by one. A marker is a third edge.
    localparam int RD = 16;
    logic [2:0] edge1, edge2, edge3, edge4, edge5, edge6, edge7;
    logic signed [17:0] fromx2, fromy2, tox2, toy2, ex3, ey3, ex4, ey4, ox2, oy2, ox3, oy3, ox4;
    logic rect2, inclusive4, inclusive5, inclusive6;
    (* use_dsp = "yes" *) logic signed [35:0] pe4, pe5, qe5;
    (* use_dsp = "yes" *) logic signed [37:0] sum6;
    logic signed [37:0] sum7;
    logic [35:0] step4;
    wire [35:0] step7;
    g3d_delay #(.W(36), .N(3)) st7 (.clk, .d(step4), .q(step7));
    wire flip = fk.area[36];
    logic marker1;
    always_ff @(posedge clk) begin
        edge1 <= {edge1[1] || (skip_job && f.j.marker), edge1[0], start};
        marker1 <= skip_job && f.j.marker;
        // from corner 0 to 1, from 1 to 2, from 2 to 0; the other way round if the area is negative
        {tox2, toy2} <= (flip ? edge1[1] : edge1[0]) ? {fk.dx1, fk.dy1} : (flip ? edge1[2] : edge1[1]) ? {fk.dx2, fk.dy2} : '0;
        {fromx2, fromy2} <= (flip ? edge1[0] : edge1[1]) ? {fk.dx1, fk.dy1} : (flip ? edge1[1] : edge1[2]) ? {fk.dx2, fk.dy2} : '0;
        if (fk.j.rect) {tox2, toy2, fromx2, fromy2} <= '0;       // everywhere inside
        ox2 <= fk.fx - (edge1[1] ? fk.dx1 : 18'sd0);
        oy2 <= fk.fy - (edge1[1] ? fk.dy1 : 18'sd0);
        {ex3, ey3, ox3, oy3} <= {18'(tox2 - fromx2), 18'(toy2 - fromy2), ox2, oy2};
        pe4 <= ex3 * oy3;
        {ey4, ox4} <= {ey3, ox3};
        inclusive4 <= (ey3 == 0 && !ex3[17]) || ey3[17];
        step4 <= {18'(-ey3), ex3};
        pe5 <= pe4;
        qe5 <= ey4 * ox4;
        inclusive5 <= inclusive4;
        sum6 <= 38'(pe5) - 38'(qe5);
        inclusive6 <= inclusive5;
        sum7 <= sum6 - 38'({1'b0, !inclusive6});
        {edge7, edge6, edge5, edge4, edge3, edge2} <= {edge6, edge5, edge4, edge3, edge2, edge1};
        if (reset) {edge1, edge2, edge3, edge4, edge5, edge6, edge7} <= '0;
    end
    logic [$clog2(RD)-1:0] head_in, edges_in, rq_out;
    wire head_we = edge1[0] || marker1;
    g3d_table #(.W(TRIW + CTXW + 45), .DEPTH(RD)) heads (
        .clk, .we(head_we), .wa(head_in), .d({tri_now, fk.j.ctx, fk.px0, fk.py0, fk.px1, fk.py1, marker1}), .ra(rq_out),
        .q({raster.tri_id, raster.ctx, raster.x0, raster.y0, raster.x1, raster.y1, raster.marker})
    );
    for (genvar k = 0; k < 3; k++) begin : edges
        g3d_table #(.W(70), .DEPTH(RD)) queue (
            .clk, .we(edge7[k]), .wa(edges_in), .d({sum7[37:4], step7}), .ra(rq_out), .q({raster.e[k], raster.ex[k], raster.ey[k]})
        );
    end
    // (long there when the planes are)
    logic [4:0] committed;
    assign raster_valid = committed != 0;
    always_ff @(posedge clk) begin
        head_in <= head_in + 4'(head_we);
        edges_in <= edges_in + 4'(edge7[2]);
        rq_out <= rq_out + 4'(raster_valid && raster_ready);
        committed <= committed + 5'(commit) - 5'(raster_valid && raster_ready);
        if (reset) {head_in, edges_in, rq_out, committed} <= '0;
    end
    assign idle = !job_valid && svr == 0 && !f_valid && beats == 0 && raster_live == 0;
endmodule
