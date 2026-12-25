// Primitive assembly, after the vertex engine: takes triangles and state
// changes in order from the primitive queue. It rejects triangles outside
// the view, clips those that cross the near plane or leave the guard band
// of twice the view, and gives the rest to the setup unit.
//
// Pixel state is collected in registers and becomes a context when the next
// triangle needs it. Every unit behind keeps CTX contexts, so a change of
// state does not empty the pipeline. A marker that follows the last triangle
// of a context through the whole pipeline frees it. When no context is left,
// everything has been drawn: fences, clears, new surfaces and palette changes
// wait for that.
//
// The clipper cuts the polygon by one plane after the other
// (Sutherland-Hodgman). New vertices are made by the vertex engine, with the
// program at CLIP_PC, in ten slots of the vertex buffer kept for them.
//
// Without FULL all triangles are g3d_grad's: they are complete when they
// come, and nothing is clipped or cleared.
module g3d_prim #(
    parameter bit FULL = 1,
    parameter int UNITS = 2
) (
    input  wire clk, reset,
    // State changes from the command processor, triangles from the index stage
    input  wire state_valid,
    input  wire [g3d_pkg::SAW-1:0] state_addr,
    input  wire [31:0] state_data,
    output wire state_ready,
    input  wire tri_valid,
    input  wire [4*g3d_pkg::SLOTW-1:0] tri_slots,
    input  wire tri_grad, tri_rect,        // it is one of g3d_grad's (see sjob_t): not clipped
    input  wire [g3d_pkg::VERW-1:0] tri_version,       // of the constants, for the clipper
    output wire tri_left,                  // a triangle will not be clipped any more
    output wire [g3d_pkg::VERW-1:0] tri_left_version,
    output wire tri_ready,
    // Vertex buffer
    input  wire alloc_valid,
    input  wire [g3d_pkg::SLOTW-1:0] alloc_slot,
    input  wire vs_valid,
    input  wire [g3d_pkg::SLOTW-1:0] vs_slot,
    input  wire [2:0] vs_reg,
    input  wire [3:0] vs_mask,
    input  wire [3:0][31:0] vs_data,
    input  wire vs_done,
    input  wire [g3d_pkg::SLOTW-1:0] vs_done_slot,
    // Clipper to the loader
    output logic clip_valid,
    input  wire clip_take,
    output logic [g3d_pkg::SLOTW-1:0] clip_slot,
    output logic [2:0] clip_plane,
    output wire [g3d_pkg::VERW-1:0] clip_version,
    output logic clip_data_valid, clip_data_second, clip_data_last,
    output logic [2:0] clip_data_reg,
    output wire [127:0] clip_data,
    input  wire clip_data_ready,
    // The buffer's block RAM, which the setup unit reads otherwise
    output logic vb_take,
    output logic [g3d_pkg::SLOTW-1:0] vb_slot,
    output logic [2:0] vb_reg,
    input  wire [127:0] vb_data,
    // Contexts
    output logic ctx_we,
    output logic [g3d_pkg::CTXW-1:0] ctx_id,
    output wire g3d_pkg::ctx_t ctx,
    output g3d_pkg::sctx_t sctx,
    input  wire ctx_free,
    // Work for the setup unit
    output wire job_valid,
    output g3d_pkg::sjob_t job,
    input  wire job_ready,
    input  wire slots_released,
    // Synchronization
    output logic flush_start,
    input  wire flush_done,
    output logic texture_invalidate,
    output logic clear_start,
    output logic [3:0] clear_what,         // colour, depth, all of it; or write depth uncompressed
    output logic [31:0] clear_from, clear_to, clear_color, clear_z,
    input  wire clear_done,
    output logic [1:0] palette_we,          // of the texture units
    output logic fog_we,                   // the fog table
    output logic [9:0] palette_addr,
    output logic [31:0] palette_data,
    output logic [31:0] fence,
    output wire idle, quiet                // quiet: no triangle can still go to the clipper
);
    import g3d_pkg::*;

    // ============================================================== queue
    wire q_valid, q_full;
    logic [32+SAW:0] q;                    // the head, in a register
    logic q_there;
    wire [32+SAW:0] next_q;
    wire next_valid;
    logic q_pop;
    assign state_ready = !q_full;
    assign tri_ready = !q_full && !state_valid;     // a register written before the draw comes first
    g3d_fifo #(.W(33 + SAW), .DEPTH(64)) queue (
        .clk, .reset, .push(state_valid || tri_valid),
        .din(state_valid ? {1'b0, state_addr, state_data} : {1'b1, (32+SAW)'({tri_rect, tri_grad, tri_version, tri_slots})}),
        .pop(!q_there || q_pop), .dout(next_q), .valid(next_valid), .full(q_full), .count()
    );
    assign q_valid = q_there;
    always_ff @(posedge clk) begin
        if (!q_there || q_pop) begin
            q_there <= next_valid;
            q <= next_q;
        end
        if (reset) q_there <= 1'b0;
    end
    wire q_tri = q_valid && q[32+SAW];
    wire [SLOTW-1:0] qa = q[0 +: SLOTW], qb = q[SLOTW +: SLOTW], qc = q[2*SLOTW +: SLOTW];

    // ===================================================== vertex buffer
    // Of a vertex that is done the position is looked at once.
    logic [(1 << SLOTW)-1:0] made;
    wire [(1 << SLOTW)-1:0] ready = FULL ? made : '1;
    logic coded;
    logic [SLOTW-1:0] coded_slot;
    logic clip_alloc;
    logic [SLOTW-1:0] clip_alloc_slot;
    always_ff @(posedge clk)
        if (reset) {made, coded} <= '0;
        else begin
            coded <= vs_done;
            if (coded) made[coded_slot] <= 1'b1;
            if (alloc_valid) made[alloc_slot] <= 1'b0;
            if (clip_alloc) made[clip_alloc_slot] <= 1'b0;
        end

    // Outcodes: 4-0 clipping planes, 9-5 outside the view itself
    function automatic logic [9:0] outcode(input logic [31:0] x, input logic [31:0] y, input logic [31:0] z, input logic [31:0] w);
        logic near, behind, x1, x2, y1, y2;
        logic [30:0] w2;
        behind = w[31] || w[30:23] == 0;
        near = (z[30:23] != 0 && z[31]) || behind;
        w2 = w[30:23] != 0 ? w[30:0] + 31'h00800000 : w[30:0];
        x1 = !behind && x[30:0] > w[30:0];
        y1 = !behind && y[30:0] > w[30:0];
        x2 = behind || x[30:0] > w2;
        y2 = behind || y[30:0] > w2;
        return {y1 && !y[31], y1 && y[31], x1 && !x[31], x1 && x[31], near,
                y2 && !y[31], y2 && y[31], x2 && !x[31], x2 && x[31], near};
    endfunction

    wire [3:0][31:0] position;
    for (genvar l = 0; l < 4; l++) begin : coordinate
        g3d_table #(.W(32), .DEPTH(1 << SLOTW)) clip (
            .clk, .we(vs_valid && vs_reg == 3'd0 && vs_mask[l]), .wa(vs_slot), .d(vs_data[l]), .ra(vs_done_slot), .q(position[l])
        );
    end
    logic [9:0] code;
    (* ram_style = "distributed" *) logic [9:0] codes [1 << SLOTW];
    always_ff @(posedge clk) begin
        code <= outcode(position[0], position[1], position[2], position[3]);
        coded_slot <= vs_done_slot;
        if (coded) codes[coded_slot] <= code;
    end

    typedef enum logic [3:0] {RUN, DRAIN, FLUSH, CLEAR, C_WAIT, C_PLANE, C_READ, C_EDGE, C_JOB, C_DATA, C_NEXT, C_EMIT} state_t;
    state_t state;
    logic [SLOTW-1:0] poly [10], fresh [10];     // the polygon, and the one being made
    logic [3:0] n, m, i;
    wire [SLOTW-1:0] pu = poly[i], pv = i + 4'd1 == n ? poly[0] : poly[i + 4'd1];
    wire clipping = FULL && state >= C_WAIT;
    wire [SLOTW-1:0] ra = clipping ? pu : qa, rb = clipping ? pv : qb;
    logic [9:0] oa, ob, oc;                // of the triangle in stage 1, or the edge
    wire t0_take;
    always_ff @(posedge clk)
        if (t0_take || clipping) begin
            oa <= codes[ra];
            ob <= codes[rb];
            oc <= codes[qc];
        end

    // ============================================================== state
    logic [31:0] r [64];
    logic open, dirty;                     // a context is in use; the registers have changed since
    logic [CTXW-1:0] current;
    logic [CTXW:0] live;
    logic no_clip;
    assign no_clip = r[R_RASTER[5:0]][4];
    wire [31:0] r_blend = r[R_BLEND[5:0]], r_zmode = r[R_ZMODE[5:0]], r_st0 = r[R_STENCIL0[5:0]], r_st1 = r[R_STENCIL1[5:0]];
    wire [31:0] r_pitch = r[R_COLOR_PITCH[5:0]], r_raster = r[R_RASTER[5:0]];
    wire [1:0] stages = r[R_FINAL1[5:0]][25:24];
    wire [31:0] r_key = r[R_KEY[5:0]];
    function automatic tstate_t texture(input logic [31:0] base, input logic [31:0] mode, input logic [31:0] bias, input logic [31:0] more, input logic [31:0] detail);
        return '{base: base[27:3], fmt: mode[3:0], logw: mode[7:4], logh: mode[11:8], wraps: mode[13:12], wrapt: mode[15:14],
                 maglin: mode[16], minlin: mode[17], mip: mode[19:18], maxlevel: mode[23:20], en: mode[24], cube: mode[25],
                 proj: mode[26], bias: bias[7:0], fmt4: more[0], voodoo: more[1], lodmin: more[7:2], lodmax: more[13:8], split: more[14],
                 odd: more[15], bank: more[17:16], own_q: more[18], flip: more[19], detail: more[20], positive: more[21], tdetail: detail[16:0]};
    endfunction
    wire late = (r_blend[20] || r_blend[1]) && ((r_zmode[0] && r_zmode[4]) || r_st0[0]);
    wire plane_fog = !r[R_FOG[5:0]][24];   // the fog's alpha comes with the vertices
    ctx_t next_ctx;
    sctx_t next_sctx;
    always_comb begin
        automatic logic [31:0] b0, b1;
        next_ctx.z = '{base: r[R_Z_BASE[5:0]][27:7], pitch: r[R_Z_PITCH[5:0]][8:0], hiz: r_raster[5], ztest: r_zmode[0], zwrite: r_zmode[4],
                       zfunc: r_zmode[3:1], stencil: r_st0[0], sfunc: r_st0[3:1], sfail: r_st0[6:4], zfail: r_st0[9:7],
                       zpass: r_st0[12:10], sref: r_st0[23:16], smask: r_st1[7:0], swmask: r_st1[15:8], late: late,
                       wide16: r_zmode[5], float: r_zmode[6] && r_zmode[5], bias: r_zmode[7] && r_zmode[5], konst: r_zmode[8] && r_zmode[5], offset: r[R_ZOFFSET[5:0]],
                       stippled: r_raster[6], stipple: r[R_STIPPLE[5:0]]};
        for (int k = 0; k < 2; k++)
            next_ctx.t[k] = texture(r[6'h10 + 6'(4 * k)], r[6'h11 + 6'(4 * k)], r[6'h12 + 6'(4 * k)], r[6'h13 + 6'(4 * k)], r[R_DETAIL0[5:0] + 6'(k)]);
        for (int k = 0; k < 3; k++) begin
            automatic logic [5:0] at;
            at = k == 2 ? R_COMB2[5:0] : 6'h20 + 6'(4 * k);
            next_ctx.c.stage[k] = '{rgbin: r[at], ain: r[at + 6'd1], rgbout: r[at + 6'd2][19:0], aout: r[at + 6'd3][19:0],
                                    rgbplus: r[at + 6'd2][31:24], aplus: r[at + 6'd3][31:24]};
        end
        next_ctx.c.stages = stages;
        next_ctx.c.factors = r[R_FINAL1[5:0]][26];
        next_ctx.c.override = r[R_FINAL1[5:0]][27];
        next_ctx.c.key = r_key[30:0];
        next_ctx.c.table_fog = r[R_FOG[5:0]][24];
        next_ctx.c.fin0 = r[R_FINAL0[5:0]];
        next_ctx.c.fin1 = r[R_FINAL1[5:0]][23:0];
        next_ctx.c.const0 = r[R_CONST0[5:0]];
        next_ctx.c.const1 = r[R_CONST1[5:0]];
        next_ctx.c.fog = r[R_FOG[5:0]][23:0];
        next_ctx.c.tex = {next_ctx.t[1].en, next_ctx.t[0].en};
        next_ctx.r = '{surface: '{base: r[R_COLOR_BASE[5:0]][27:4], pitch: r_pitch[15:4], wide: r_pitch[16], rgb555: r_pitch[17]},
                       blend: r_blend[0], src: r_blend[7:4], dst: r_blend[11:8], dither: r_blend[12], mask: r_blend[19:16],
                       atest: r_blend[20], afunc: r_blend[23:21], aref: r_blend[31:24], late: late,
                       kill: r_blend[1], matrix: r_blend[2], two: r_blend[3]};
        // Which colours do the combiners read?
        next_sctx = '0;
        for (int k = 0; k < 3; k++)
            if (2'(k) <= stages && (k < 2 || UNITS == 2)) begin
                b0 = r[k == 2 ? R_COMB2[5:0] : 6'h20 + 6'(4 * k)];
                b1 = r[(k == 2 ? R_COMB2[5:0] : 6'h20 + 6'(4 * k)) + 6'd1];
                for (int j = 2; j < 4; j++) begin
                    automatic logic [3:0] e;
                    e = r[(k == 2 ? R_COMB2[5:0] : 6'h20 + 6'(4 * k)) + 6'(j)][27:24];
                    next_sctx.primary |= e == 4'd4;
                    next_sctx.secondary |= e == 4'd5 || (e == 4'd3 && plane_fog);
                end
                for (int j = 0; j < 4; j++) begin
                    next_sctx.primary |= b0[8*j +: 4] == 4'd4 || b1[8*j +: 4] == 4'd4;
                    next_sctx.secondary |= b0[8*j +: 4] == 4'd5 || b1[8*j +: 4] == 4'd5 || ((b0[8*j +: 4] == 4'd3 || b1[8*j +: 4] == 4'd3) && plane_fog);
                end
            end
        b0 = r[R_FINAL0[5:0]];
        b1 = r[R_FINAL1[5:0]];
        for (int j = 0; j < 4; j++) begin
            next_sctx.primary |= b0[8*j +: 4] == 4'd4 || (j < 3 && b1[8*j +: 4] == 4'd4);
            next_sctx.secondary |= b0[8*j +: 4] == 4'd5 || (b0[8*j +: 4] == 4'd3 && plane_fog) || b0[8*j +: 4] == 4'd14 ||
                                   (j < 3 && (b1[8*j +: 4] == 4'd5 || (b1[8*j +: 4] == 4'd3 && plane_fog) || b1[8*j +: 4] == 4'd14));
        end
        if (r_key[24]) next_sctx.primary |= r_key[27:26] == 2'd0;
        if (r_key[25]) next_sctx.primary |= r_key[29:28] == 2'd0;
        next_sctx.cull = r_raster[1:0];
        next_sctx.flat = r_raster[2];
        next_sctx.tex = next_ctx.c.tex;
        for (int k = 0; k < 2; k++) next_sctx.rq[k] = next_ctx.t[k].en && (next_ctx.t[k].cube || next_ctx.t[k].proj || next_ctx.t[k].own_q);
        next_sctx.zoffset = r_zmode[5] ? '0 : r[R_ZOFFSET[5:0]][23:0];
        next_sctx.x0 = r[R_SCISSOR0[5:0]][10:0];
        next_sctx.y0 = r[R_SCISSOR0[5:0]][26:16];
        next_sctx.x1 = 11'(r[R_SCISSOR1[5:0]][11:0] - 12'd1);
        next_sctx.y1 = 11'(r[R_SCISSOR1[5:0]][27:16] - 12'd1);
    end
    // The registers settle a clock before a triangle can use them. They stay
    // for two clocks from ctx_we on at least.
    assign ctx = next_ctx;
    logic settled;
    always_ff @(posedge clk) begin
        sctx <= next_sctx;
        settled <= !(q_pop && !q_tri);
    end

    // =========================================================== triangles
    // Stage 0 reads the positions, stage 1 decides.
    logic t1_valid;
    logic [SLOTW-1:0] a1, b1, c1, p1;
    logic [VERW-1:0] version1;
    logic grad1, rect1;
    assign clip_version = version1;
    assign tri_left_version = version1;
    wire t0_ready = q_tri && ready[qa] && ready[qb] && ready[qc] && state == RUN;
    wire t1_done;
    assign t0_take = t0_ready && (!t1_valid || t1_done);
    wire whole = !FULL || no_clip || grad1 || rect1;
    wire reject = !whole && (oa[9:5] & ob[9:5] & oc[9:5]) != 0;
    wire [4:0] planes1 = oa[4:0] | ob[4:0] | oc[4:0];
    wire clip = !whole && !reject && planes1 != 0;
    // A triangle needs a context: the old one is closed by a marker, then
    // the new one opened.
    wire close = open && dirty;
    wire t1_go = t1_valid && !clip && state == RUN && settled;
    wire need_ctx = !reject && (dirty || !open);
    wire out_room;
    wire issue = t1_go && !need_ctx && out_room;
    assign t1_done = issue;
    logic drain;                           // something waits for the pipeline
    wire want_ctx = ((t1_valid && state == RUN && !reject) || 1'b0) && settled && (dirty || !open);
    wire send_marker = out_room && close && (want_ctx || (state == DRAIN));
    wire open_ctx = want_ctx && !open && live != (CTXW+1)'(CTX) && !ctx_we;

    logic emit;
    sjob_t out_job;
    wire job_full;
    assign out_room = !job_full;
    always_comb begin
        out_job = '{null_job: reject, marker: 1'b0, release_slots: 1'b1, grad: grad1, rect: rect1, ctx: current, prov: p1, c: c1, b: b1, a: a1};
        if (send_marker) out_job = '{null_job: 1'b1, marker: 1'b1, release_slots: 1'b0, ctx: current, default: '0};
        else if (emit) out_job = '{null_job: n < 4'd3, marker: 1'b0, release_slots: n < 4'd3 || i + 4'd2 == n, grad: 1'b0, rect: 1'b0, ctx: current,
                                   prov: p1, c: poly[i + 4'd1], b: poly[i], a: poly[0]};
    end
    // (the last corners may still be in the vertex engine)
    assign emit = clipping && state == C_EMIT && out_room && (n < 4'd3 || (ready[poly[0]] && ready[pu] && ready[pv]));
    g3d_fifo #(.W($bits(sjob_t)), .DEPTH(8)) out_queue (
        .clk, .reset, .push(send_marker || emit || issue), .din(out_job), .pop(job_ready), .dout(job), .valid(job_valid),
        .full(job_full), .count()
    );

    // ======================================================= queue control
    wire q_state = q_valid && !q[32+SAW];
    wire [SAW-1:0] qr = q[32 +: SAW];
    wire is_table = qr[SAW-1:8] != K_REG;
    // The caches only know tiles of the current surfaces: they are emptied
    // when one moves, or when its depth enters or leaves the tile store.
    wire moves = !is_table && ((qr[5:0] < 6'd4 && r[qr[5:0]] != q[31:0]) || (FULL && qr[5:0] == R_RASTER[5:0] && q[5] != r[R_RASTER[5:0]][5]));
    logic clean, is_fence;                 // nothing drawn since the last flush
    wire special = is_table || qr[5:0] >= 6'h34 || moves;
    wire drained = !open && live == 0;
    always_comb begin
        q_pop = t0_take;
        if (q_state && state == RUN && !t1_valid) q_pop = !special;
        if (state == DRAIN && drained) q_pop = 1'b1;
    end

    // ============================================================== clipper
    logic [9:0] clip_used, dropped;        // the last ten slots
    logic [6:0] waiting;                   // triangles the setup unit has not finished
    logic [4:0] planes;
    logic [2:0] plane;
    logic [SLOTW-1:0] src_in, src_out;
    logic edge_in, edge_out;
    logic [3:0] beat;
    logic [2:0] settle;
    logic [3:0] free_clip;
    always_comb begin
        free_clip = '0;
        for (int k = 9; k >= 0; k--) if (!clip_used[k]) free_clip = 4'(k);
    end
    localparam logic [SLOTW-1:0] FIRST = SLOTW'(SLOTS);
    wire [SLOTW-1:0] free_slot = FIRST + SLOTW'(free_clip);
    // Vectors 0, 2, 3, 4 and 5, first of the vertex
    // inside, then of the one outside
    logic data_phase;                      // address, then two clocks of latency
    logic [1:0] lat;
    wire [2:0] vec = beat[3:1];
    wire [SLOTW-1:0] beat_slot = beat[0] ? src_out : src_in;
    assign vb_take = clipping && (state == C_JOB || state == C_DATA);
    assign vb_slot = beat_slot;
    assign vb_reg = vec == 0 ? 3'd0 : vec + 3'd1;
    assign clip_data = vb_data;
    assign clip_data_valid = state == C_DATA && lat == 2'd3;
    assign clip_data_second = beat[0];
    assign clip_data_reg = vec;
    assign clip_data_last = beat == 4'd9;
    assign clip_plane = plane;

    // Registers are written as they leave the queue, those from 34h on are commands.
    logic [63:0] r_we;
    always_comb begin
        r_we = '0;
        r_we[qr[5:0]] = q_pop && q_state && !is_table;
    end
    always_ff @(posedge clk)
        for (int k = 0; k < 6'h34; k++)
            if (reset) r[k] <= '0;
            else if (r_we[k]) r[k] <= q[31:0];
    logic [31:0] fence_next;
    logic [4:0] planes1_q;
    always_ff @(posedge clk) begin
        ctx_we <= 1'b0;
        flush_start <= 1'b0;
        texture_invalidate <= 1'b0;
        clear_start <= 1'b0;
        palette_we <= '0;
        fog_we <= 1'b0;
        clip_alloc <= 1'b0;
        if (t0_take) begin
            t1_valid <= 1'b1;
            {rect1, grad1, version1, p1, c1, b1, a1} <= q[4*SLOTW+VERW+1:0];
        end else if (t1_done) t1_valid <= 1'b0;
        if (send_marker) open <= 1'b0;
        if (open_ctx) begin
            {open, dirty, ctx_we} <= 3'b101;
            clean <= 1'b0;
            current <= current + 1'b1;
            ctx_id <= current + 1'b1;
        end
        live <= live + (CTXW+1)'(open_ctx) - (CTXW+1)'(ctx_free);
        if (q_pop && q_state && !special) dirty <= 1'b1;
        waiting <= waiting + 7'((issue || emit) && out_job.release_slots) - 7'(slots_released);

        case (state)
            RUN: begin
                is_fence <= 1'b0;
                if (q_state && special && !t1_valid) begin
                    state <= DRAIN;
                    dirty <= 1'b1;         // closes the context
                end
                if (t1_valid && clip && open && !dirty && settled) state <= C_WAIT;
            end
            DRAIN: if (drained) begin
                state <= RUN;
                if (is_table) begin
                    fog_we <= qr[SAW-1:8] == K_FOG;
                    palette_we <= qr[SAW-1:8] == K_PAL ? 2'b11 : qr[SAW-1:10];
                    palette_addr <= {qr[SAW-1:8] == K_PAL ? 2'd0 : qr[9:8], qr[7:0]};
                    palette_data <= q[31:0];
                    texture_invalidate <= qr[SAW-1:8] != K_FOG;
                end else if (moves) begin
                    flush_start <= !clean;
                    clear_what <= '0;
                    state <= clean ? RUN : FLUSH;
                end else if (FULL && qr[5:0] == 6'h34) begin
                    clear_what <= q[3:0];
                    flush_start <= 1'b1;
                    state <= FLUSH;
                end else if (qr[5:0] == 6'h3f) begin
                    flush_start <= 1'b1;
                    clear_what <= '0;
                    fence_next <= q[31:0];
                    is_fence <= 1'b1;
                    state <= FLUSH;
                end
            end
            // The caches are written back and emptied.
            FLUSH: if (flush_done && !flush_start) begin
                texture_invalidate <= 1'b1;
                if (FULL && clear_what[1:0] != 0) begin
                    clear_start <= 1'b1;
                    state <= CLEAR;
                end else begin
                    if (is_fence) fence <= fence_next;
                    state <= RUN;
                end
                clean <= 1'b1;
            end
            CLEAR: if (clear_done && !clear_start) state <= RUN;
            default: if (FULL) case (state)
            // The clip slots are free once the setup unit is through.
            C_WAIT: if (waiting == 0) begin
                poly[0] <= a1;
                poly[1] <= b1;
                poly[2] <= c1;
                n <= 4'd3;
                planes <= planes1_q;
                plane <= '0;
                clip_used <= '0;
                state <= C_PLANE;
            end
            C_PLANE: begin
                i <= '0;
                m <= '0;
                dropped <= '0;
                if (n < 4'd3 || planes == 0) begin
                    i <= 4'd1;
                    state <= C_EMIT;
                end else if (planes[0]) state <= C_READ;
                else plane <= plane + 1'b1;
                planes <= planes >> 1;
            end
            C_READ: if (ready[pu] && ready[pv] && !clip_alloc) state <= C_EDGE;     // outcodes follow
            C_EDGE: begin
                // inside: the bit of this plane is clear
                automatic logic iu, iv;
                iu = !oa[plane];
                iv = !ob[plane];
                if (iu) fresh[m] <= pu;
                else if (pu >= FIRST) dropped[4'(pu - FIRST)] <= 1'b1;   // (its last edge may come later)
                {src_in, src_out} <= iu ? {pu, pv} : {pv, pu};
                m <= m + 4'(iu);
                state <= iu != iv ? C_JOB : C_NEXT;
                clip_valid <= iu != iv;
                clip_slot <= free_slot;
                beat <= '0;
                lat <= '0;
            end
            C_JOB: if (clip_take) begin
                clip_valid <= 1'b0;
                clip_used[4'(clip_slot - FIRST)] <= 1'b1;
                clip_alloc <= 1'b1;
                clip_alloc_slot <= clip_slot;
                fresh[m] <= clip_slot;
                m <= m + 1'b1;
                state <= C_DATA;
            end
            C_DATA:
                if (lat != 2'd3) lat <= lat + 1'b1;
                else if (clip_data_ready) begin
                    lat <= '0;
                    beat <= beat + 1'b1;
                    if (clip_data_last) state <= C_NEXT;
                end
            C_NEXT:
                if (i + 4'd1 == n) begin
                    for (int k = 0; k < 10; k++) poly[k] <= fresh[k];
                    n <= m;
                    clip_used <= clip_used & ~dropped;
                    plane <= plane + 1'b1;
                    state <= C_PLANE;
                end else begin
                    i <= i + 1'b1;
                    state <= C_READ;
                end
            C_EMIT: if (emit) begin
                i <= i + 1'b1;
                if (n < 4'd3 || i + 4'd2 == n) begin
                    state <= RUN;
                    t1_valid <= 1'b0;
                end
            end
            default: state <= RUN;
            endcase
        endcase
        planes1_q <= state == RUN ? planes1 : planes1_q;
        if (reset) begin
            state <= RUN;
            {t1_valid, open, live, current, waiting, clip_valid, fence, ctx_we} <= '0;
            {dirty, clean} <= 2'b11;
        end
    end
    assign tri_left = (issue && !grad1 && !rect1) || (emit && (n < 4'd3 || i + 4'd2 == n));
    assign clear_from = r[6'h32];
    assign clear_to = r[6'h33];
    assign clear_color = r[R_CLEAR_COLOR[5:0]];
    assign clear_z = r[R_CLEAR_Z[5:0]];
    logic [6:0] queued;                    // triangles in the queue
    always_ff @(posedge clk)
        if (reset) queued <= '0;
        else queued <= queued + 7'(tri_valid && tri_ready) - 7'(q_pop && q[32+SAW]);
    assign quiet = queued == 0 && !t1_valid && !clipping;
    assign idle = !q_valid && !next_valid && !t1_valid && state == RUN && live == 0;
endmodule
