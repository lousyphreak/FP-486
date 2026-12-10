// S3d 3D unit, texturing (databook 15.4.8, 19.4): the colour of each pixel
// of the textured triangle commands (1, 2, 5, 6) from its texels, lit,
// with source alpha and fog, bit for bit as sim/virge_s3d_model.c's
// sample() and pixel() work it out. Every pixel of the unit passes through
// in order; only the drawn pixels of textured commands read texels.
//
//   A   a fixed pipeline: Q = 2^46 / W in a restoring divider (two quotient
//       bits a stage), U and V times Q in DSPs, the mip level from D and
//       the border test. The pixels then wait in a queue.
//   P   one pass per mip level a pixel samples (two when it filters
//       between levels): the addresses of its 2x2 texel block and the
//       cache lines they lie in.
//   T   four caches of 16-byte lines, by the parity of the texel row in
//       its level and of the line, so the up to four lines of a 2x2 block
//       are looked up in one clock. The tags (virge_s3d_tags, 512 sets
//       each) are looked up in pass order. A group (a pass's line in one
//       cache) keeps its set until it has been read. A row whose two lines
//       have the same parity (the wrap of a row that does not start on a
//       line) takes two groups in one cache, read one after the other.
//   R   reads a pass's groups once their fills are in and picks the taps.
//   F   decodes the taps, filters (bilinear as two lerps, which is exact),
//       blends the two levels, generates Blend4 colours, lights, takes the
//       source alpha and fogs.
//
// Fill reads take turns between the caches; where a row's even and odd
// caches both miss, on neighbouring lines, the two go out as one run. The
// idea of keeping the command's settings per slot, so commands overlap
// here as everywhere else in the unit, and of merging adjacent misses into
// runs, follows zSST's TMU (nand2mario); its cache and arithmetic do not carry over (its
// data is copied four times, its 1/W is a table).
//
// The caches flush when the unit drains and when another client writes
// memory. A command that samples texels the commands before it are still
// drawing reads them as memory holds them when its fill goes out:
// software waits for the engine to idle before it textures with what it
// drew.
module virge_s3d_tex #(
    parameter int PW = 47,             // the pixel's other bits, passed through
    parameter int OUT_DEPTH = 32       // the pixel FIFO the unit feeds
) (
    input  wire clk, clear,
    input  wire flush,
    input  wire launch,
    input  wire [1:0] launch_slot,
    input  virge_pkg::s3d_regs_t regs,
    // Pixels in, one a clock at most.
    input  wire in_valid,
    input  wire [1:0] in_slot,
    input  wire in_draw,
    input  wire [31:0] in_rgba,        // the source colour {r, g, b, a}
    input  wire [31:0] in_u, in_v, in_w, in_d,
    input  wire [PW-1:0] in_pay,
    output wire in_room,               // takes a pixel the clock after next
    // Pixels out.
    output logic out_valid,
    output logic [31:0] out_rgba,
    output wire [PW-1:0] out_pay,
    input  wire [5:0] out_count,       // pixels in the FIFO after the unit
    // Fill reads.
    output wire run_valid,
    output wire run_bank,
    output virge_pkg::line_t run_line,
    output wire [4:0] run_count,
    input  wire run_pop,
    input  wire fill_valid,
    input  wire fill_bank,
    input  wire [9:0] fill_set,
    input  wire [127:0] fill_data,
    output wire idle
);
    import virge_pkg::*;

    localparam int TQ_DEPTH = 64;      // pixels in A and the queue after it
    localparam int PQ_DEPTH = 8;       // passes in P and the queue after it
    localparam int RQ_DEPTH = 127;     // passes waiting for their texels
    localparam int DONE_DEPTH = 256;   // groups decided and not read (at most 2 * RQ_DEPTH + 2)
    localparam int DS = 16;            // divider stages
    localparam int MS = 4;             // multiplier stages

    // ========================================================== contexts
    typedef struct packed {
        logic textured, lit, persp, fog, abc3;
        logic [2:0] fmt;
        logic [1:0] lb;                // log2 of the texel bytes
        logic [2:0] filter;
        logic [3:0] s;                 // log2 of the largest level's size
        logic wrap;
        logic [1:0] bmode;
        logic [21:0] base;
        logic [11:0] fstride;          // flat textures' row stride
        logic [31:0] tbu, tbv;
        logic [23:0] bdr, c0, c1, fc;
    } tctx_t;
    tctx_t ctx [4];
    wire [31:0] cmd = regs.cmd;
    wire [3:0] command = cmd[30:27];
    wire textured = command == 4'd1 || command == 4'd2 || command == 4'd5 || command == 4'd6;
    wire [2:0] fmt = cmd[7:5];
    always_ff @(posedge clk)
        if (launch)
            ctx[launch_slot] <= '{
                textured: textured, lit: command == 4'd1 || command == 4'd5,
                persp: command == 4'd5 || command == 4'd6,
                fog: textured && cmd[17] && cmd[19:18] != 2'd3, abc3: cmd[19:18] == 2'd3,
                fmt: fmt, lb: fmt == 3'd0 ? 2'd2 : fmt == 3'd1 || fmt == 3'd2 || fmt == 3'd7 ? 2'd1 : 2'd0,
                filter: cmd[14:12], s: cmd[11:8], wrap: cmd[26], bmode: cmd[16:15],
                base: {regs.tex_base[21:3], 3'b000}, fstride: {regs.stride[11:3], 3'b000},
                tbu: {1'b0, regs.triangle[2][19:0], 11'd0}, tbv: {1'b0, regs.triangle[1][19:0], 11'd0},
                bdr: regs.tex_bdr[23:0], c0: regs.color0[23:0], c1: regs.color1[23:0], fc: regs.fog[23:0]};

    // A pixel that reads no texels skips the unit while no pixel is in it.
    logic [7:0] in_unit;               // pixels in the unit
    wire tctx_t ic = ctx[in_slot];
    wire skip = in_valid && in_unit == '0 && !(ic.textured && in_draw);
    wire enter = in_valid && !skip;

    // ================================================================= A
    // Q = 2^46 / W in 31 bits, the remainder before the first starting at
    // 2^15. W <= 0 gives 0. For W <= 2^15 the remainder never falls below
    // W, so every bit is 1 and Q is the largest, 2^31 - 1, as it must be.
    logic [30:0] dv_r [DS], dv_w [DS], dv_q [DS];
    logic dv_zero [DS];
    wire in_zero = $signed(in_w) <= 0;
    always_ff @(posedge clk)
        for (int j = 0; j < DS; j++) begin
            automatic logic [30:0] r, w, q;
            automatic logic z;
            r = j == 0 ? 31'h8000 : dv_r[j == 0 ? 0 : j - 1];
            w = j == 0 ? in_w[30:0] : dv_w[j == 0 ? 0 : j - 1];
            q = j == 0 ? 31'd0 : dv_q[j == 0 ? 0 : j - 1];
            z = j == 0 ? in_zero : dv_zero[j == 0 ? 0 : j - 1];
            for (int k = 0; k < 2; k++)
                if (2 * j + k < 31) begin
                    automatic logic [31:0] r2;
                    r2 = {r, 1'b0};
                    if (r2 >= {1'b0, w}) begin
                        r = 31'(r2 - {1'b0, w});
                        q = {q[29:0], 1'b1};
                    end else begin
                        r = r2[30:0];
                        q = {q[29:0], 1'b0};
                    end
                end
            dv_r[j] <= r;
            dv_w[j] <= w;
            dv_q[j] <= q;
            dv_zero[j] <= z;
        end
    wire [30:0] dq = dv_zero[DS-1] ? 31'd0 : dv_q[DS-1];

    // What travels beside the arithmetic.
    typedef struct packed {
        logic [31:0] u, v, d;
        logic [1:0] slot;
        logic draw;
        logic [31:0] rgba;
        logic [PW-1:0] pay;
    } side_t;
    side_t side1, side2;
    wire side_t side0 = '{u: in_u, v: in_v, d: in_d, slot: in_slot, draw: in_draw, rgba: in_rgba, pay: in_pay};
    virge_delay #(.W($bits(side_t)), .N(DS)) side_d1 (.clk, .d(side0), .q(side1));
    virge_delay #(.W($bits(side_t)), .N(MS)) side_d2 (.clk, .d(side1), .q(side2));

    // U and V times Q (a 32 x 32 multiply each, in DSP cascades).
    logic signed [31:0] m_u, m_v;
    logic [30:0] m_q;
    logic signed [63:0] p_u [MS-1], p_v [MS-1];
    always_ff @(posedge clk) begin
        m_u <= side1.u;
        m_v <= side1.v;
        m_q <= dq;
        p_u[0] <= m_u * $signed({1'b0, m_q});
        p_v[0] <= m_v * $signed({1'b0, m_q});
        for (int i = 1; i < MS - 1; i++) begin
            p_u[i] <= p_u[i-1];
            p_v[i] <= p_v[i-1];
        end
    end

    // Valid bits along A: stage i is valid in a_v[i - 1].
    localparam int AL = DS + MS + 2;
    logic [AL-1:0] a_v;
    always_ff @(posedge clk)
        if (clear) a_v <= '0;
        else a_v <= {a_v[AL-2:0], enter};

    // S: the texture coordinates.
    side_t s_side;
    logic [31:0] s_u, s_v;
    wire tctx_t sc = ctx[side2.slot];
    always_ff @(posedge clk) begin
        automatic logic [63:0] pu, pv;
        pu = p_u[MS-2];
        pv = p_v[MS-2];
        s_side <= side2;
        s_u <= (sc.persp ? pu[5'd8 + 6'(sc.s) +: 32] : side2.u) + sc.tbu;
        s_v <= (sc.persp ? pv[5'd8 + 6'(sc.s) +: 32] : side2.v) + sc.tbv;
    end

    // L: the level, the number of passes and taps, the border.
    typedef struct packed {
        logic fetch;                   // reads texels
        logic bdr;                     // takes the border colour
        logic two;                     // two passes (levels L and L - 1)
        logic [3:0] lvl;
        logic [7:0] frac;
        logic [1:0] taps;              // 0: 1, 1: 2 (one above the other), 2: 4
        logic [31:0] u, v;
        logic [1:0] slot;
        logic [31:0] rgba;
        logic [PW-1:0] pay;
    } tq_t;
    tq_t l_out;
    wire tctx_t lc = ctx[s_side.slot];
    always_ff @(posedge clk) begin
        automatic logic [4:0] diff;
        automatic logic [3:0] lvl;
        automatic logic [7:0] frac;
        automatic logic flat, border, sampled;
        flat = lc.filter[2];
        lvl = lc.s;
        frac = 8'd0;
        diff = {1'b0, lc.s} - {1'b0, s_side.d[30:27]};
        if (!flat && !s_side.d[31]) begin
            lvl = diff[4] ? 4'd0 : diff[3:0];
            frac = diff[4] ? 8'd0 : s_side.d[26:19];
        end
        border = !lc.wrap && (s_u[31:27] | s_v[31:27]) != 5'd0;
        sampled = lc.textured && s_side.draw;
        l_out <= '{fetch: sampled && !border, bdr: sampled && border,
                   two: sampled && !border && lc.filter[0] && !flat && lvl != 4'd0 && frac != 8'd0,
                   lvl: lvl, frac: frac, taps: lc.filter[1] ? 2'd2 : lc.filter == 3'd5 ? 2'd1 : 2'd0,
                   u: s_u, v: s_v, slot: s_side.slot, rgba: s_side.rgba, pay: s_side.pay};
    end

    tq_t th;
    wire tq_empty;
    logic tq_pop;
    virge_fifo #(.WIDTH($bits(tq_t)), .DEPTH(TQ_DEPTH)) tq (
        .clk, .reset(clear), .push(a_v[AL-1]), .push_data(l_out), .full(),
        .pop(tq_pop), .pop_data(th), .empty(tq_empty), .count()
    );
    // Pixels in A and the queue.
    logic [6:0] inflight;
    assign in_room = 7'(inflight) + 7'(in_valid) < 7'(TQ_DEPTH);

    // ================================================================= P
    // Four caches: {the row's bank (row parity), the line's parity}.
    typedef struct packed {
        logic [1:0] n;                 // lines to look up: 0-2 (two: a group each)
        line_t l0, l1;
        logic [8:0] a0, a1;            // where their data is
    } cache_t;
    typedef struct packed {
        logic [1:0] c;                 // the cache
        logic step;                    // in the cache's second group
        logic [3:0] off;               // byte in the line
    } tap_t;
    typedef struct packed {
        logic hold, second, last, bdr; // a first level, the second, the pixel's last pass
        logic [7:0] du, dv, frac;
        logic [1:0] slot;
        logic [31:0] rgba;
        logic [PW-1:0] pay;
    } pinfo_t;
    typedef struct packed {
        cache_t [3:0] c;
        tap_t [3:0] tap;
        pinfo_t i;
    } pass_t;

    logic pg_p;                        // the pass of the queue's head
    logic [3:0] pg_cnt;                // passes in P and its queue
    wire pq_pop_w;
    wire pg_issue = !tq_empty && pg_cnt < 4'(PQ_DEPTH);
    assign tq_pop = pg_issue && (pg_p || !th.two);

    // P0: the texel coordinates in the level.
    logic g1_valid;
    logic [14:0] g1_ui, g1_vi, g1_m;
    logic [3:0] g1_lv;
    logic [1:0] g1_taps;
    logic [21:0] g1_lbo;
    logic g1_fetch;
    pinfo_t g1_i;
    wire tctx_t gc = ctx[th.slot];
    always_ff @(posedge clk) begin
        automatic logic [3:0] lv;
        automatic logic [4:0] sh;
        automatic logic [31:0] us, vs;
        automatic logic [15:0] m;
        automatic logic [1:0] taps;
        automatic logic [31:0] hi, lo;
        lv = th.lvl - 4'(pg_p);
        sh = 5'd19 - 5'(lv);
        us = $signed(th.u) >>> sh;
        vs = $signed(th.v) >>> sh;
        m = (16'd1 << lv) - 16'd1;
        // (A level of one texel, and the border colour, take one tap.)
        taps = lv == 4'd0 || !th.fetch ? 2'd0 : th.taps;
        hi = (32'd2 << {gc.s, 1'b0}) - 32'd1;
        lo = ~((32'd4 << {lv, 1'b0}) - 32'd1);
        g1_valid <= pg_issue && !clear;
        g1_ui <= us[22:8] & m[14:0];
        g1_vi <= vs[22:8] & m[14:0];
        g1_m <= m[14:0];
        g1_lv <= lv;
        g1_taps <= taps;
        g1_lbo <= 22'(32'h55555555 & hi & lo);
        g1_fetch <= th.fetch;
        g1_i <= '{hold: th.two && !pg_p, second: th.two && pg_p, last: !th.two || pg_p, bdr: th.bdr,
                  du: taps == 2'd2 ? us[7:0] : 8'd0, dv: taps != 2'd0 ? vs[7:0] : 8'd0, frac: th.frac,
                  slot: th.slot, rgba: th.rgba, pay: th.pay};
    end
    always_ff @(posedge clk)
        if (clear)
            pg_p <= 1'b0;
        else if (pg_issue)
            pg_p <= th.two && !pg_p;

    // P1: row offset, columns, the level's base.
    logic g2_valid, g2_flat, g2_vwrap, g2_vi0, g2_fetch;
    logic [21:0] g2_prod;
    logic [21:0] g2_mrow, g2_pitch, g2_lbase;
    logic [16:0] g2_col0, g2_col1;
    logic [1:0] g2_taps;
    pinfo_t g2_i;
    wire tctx_t g1c = ctx[g1_i.slot];
    always_ff @(posedge clk) begin
        automatic logic [4:0] rs;
        rs = 5'(g1_lv) + 5'(g1c.lb);
        g2_valid <= g1_valid && !clear;
        g2_flat <= g1c.filter[2];
        g2_prod <= 22'(27'(g1_vi) * 27'(g1c.fstride));
        g2_mrow <= 22'({17'd0, g1_vi} << rs);
        g2_pitch <= g1c.filter[2] ? 22'(g1c.fstride) : 22'(32'd1 << rs);
        g2_lbase <= g1c.base + 22'({1'b0, g1_lbo} << g1c.lb);
        g2_col0 <= 17'({2'd0, g1_ui} << g1c.lb);
        g2_col1 <= g1_ui == g1_m ? 17'd0 : 17'({2'd0, g1_ui + 15'd1} << g1c.lb);
        g2_vwrap <= g1_vi == g1_m;
        g2_vi0 <= g1_vi[0];
        g2_fetch <= g1_fetch;
        g2_taps <= g1_taps;
        g2_i <= g1_i;
    end

    // P2: the four texel addresses.
    logic g3_valid, g3_vi0, g3_fetch;
    logic [21:0] g3_a [4];             // rows 0 and 1, columns 0 and 1: {row, column}
    logic [1:0] g3_taps;
    pinfo_t g3_i;
    always_ff @(posedge clk) begin
        automatic logic [21:0] row0, row1;
        row0 = g2_flat ? g2_prod[21:0] : g2_mrow;
        row1 = g2_vwrap ? 22'd0 : row0 + g2_pitch;
        g3_valid <= g2_valid && !clear;
        g3_a[0] <= g2_lbase + row0 + 22'(g2_col0);
        g3_a[1] <= g2_lbase + row0 + 22'(g2_col1);
        g3_a[2] <= g2_lbase + row1 + 22'(g2_col0);
        g3_a[3] <= g2_lbase + row1 + 22'(g2_col1);
        g3_vi0 <= g2_vi0;
        g3_fetch <= g2_fetch;
        g3_taps <= g2_taps;
        g3_i <= g2_i;
    end

    // P3: lines, groups and taps. Row 0 goes to the bank of its parity,
    // row 1 to the other; a line to the cache of the bank and its parity.
    // A row whose two lines have the same parity takes two groups there.
    logic g4_valid;
    pass_t g4;
    always_ff @(posedge clk) begin
        automatic line_t la [2], lb [2];
        automatic logic used [2], two [2], split [2], bank [2];
        automatic logic [9:0] sa [2], sb [2];
        automatic pass_t np;
        for (int r = 0; r < 2; r++) begin
            la[r] = g3_a[2 * r][21:4];
            lb[r] = g3_a[2 * r + 1][21:4];
            used[r] = g3_fetch && (r == 0 || g3_taps != 2'd0);
            two[r] = g3_taps == 2'd2 && la[r] != lb[r];
            split[r] = two[r] && la[r][0] == lb[r][0];
            sa[r] = s3d_set(la[r]);
            sb[r] = s3d_set(lb[r]);
            bank[r] = r == 0 ? g3_vi0 : !g3_vi0;
        end
        np = '0;
        for (int r = 0; r < 2; r++)
            if (used[r]) begin
                np.c[{bank[r], la[r][0]}] = '{n: split[r] ? 2'd2 : 2'd1, l0: la[r], l1: lb[r], a0: sa[r][9:1],
                                              a1: sb[r][9:1]};
                if (two[r] && !split[r])
                    np.c[{bank[r], lb[r][0]}] = '{n: 2'd1, l0: lb[r], l1: lb[r], a0: sb[r][9:1], a1: sb[r][9:1]};
            end
        for (int t = 0; t < 4; t++) begin
            automatic int r, c;
            r = t / 2;
            c = t % 2;
            np.tap[t] = '{c: {bank[r], c == 1 ? lb[r][0] : la[r][0]}, step: c == 1 && split[r], off: g3_a[t][3:0]};
        end
        np.i = g3_i;
        g4_valid <= g3_valid && !clear;
        g4 <= np;
    end

    pass_t ph;
    wire pq_empty;
    virge_fifo #(.WIDTH($bits(pass_t)), .DEPTH(PQ_DEPTH)) pq (
        .clk, .reset(clear), .push(g4_valid), .push_data(g4), .full(),
        .pop(pq_pop_w), .pop_data(ph), .empty(pq_empty), .count()
    );
    always_ff @(posedge clk)
        if (clear) pg_cnt <= '0;
        else pg_cnt <= pg_cnt + 4'(pg_issue) - 4'(pq_pop_w);

    // ================================================================= T
    // The feeder hands each cache its lines of the pass at the queue's
    // head (a line a clock, all four at once); the pass goes on to the read
    // queue once all have them.
    logic [1:0] fk [4];
    logic [15:0] seq [4], req_total [4], landed [4], ret_seq [4];
    wire [3:0] tin_valid, tin_ready, tacc, fed;
    line_t tin_line [4];
    wire rq_full;
    wire [3:0] dec_valid, dec_fill, dec_last, run_v;
    logic [3:0] run_p;
    wire [15:0] done_head [4];
    wire [3:0] done_empty;
    logic [3:0] done_pop;
    line_t run_l [4];
    logic t_flush;
    for (genvar c = 0; c < 4; c++) begin : g_bank
        wire cache_t pc = ph.c[c];
        assign tin_valid[c] = !pq_empty && fk[c] < pc.n;
        assign tin_line[c] = fk[c] == 2'd0 ? pc.l0 : pc.l1;
        assign tacc[c] = tin_valid[c] && tin_ready[c];
        assign fed[c] = fk[c] >= pc.n || (tacc[c] && fk[c] + 2'd1 == pc.n);
        virge_s3d_tags #(.SET_BITS(9)) tag (
            .clk, .clear, .flush(t_flush),
            .in_valid(tin_valid[c]), .in_line(tin_line[c]), .in_fill(1'b1), .in_last(1'b1),
            .in_seq(seq[c]), .in_ready(tin_ready[c]), .ret_seq(ret_seq[c]),
            .probe_set(), .probe_hit(1'b0),
            .dec_valid(dec_valid[c]), .dec_fill(dec_fill[c]), .dec_last(dec_last[c]), .dec_seq(), .dec_hit(),
            .blocked(),
            .run_valid(run_v[c]), .run_line(run_l[c]), .run_count(), .run_seq(), .run_pop(run_p[c]),
            .cov_lo(), .cov_hi(), .cov_valid()
        );
        // The fills each group waits for.
        virge_fifo #(.WIDTH(16), .DEPTH(DONE_DEPTH)) done (
            .clk, .reset(clear), .push(dec_valid[c] && dec_last[c]),
            .push_data(req_total[c] + 16'(dec_fill[c])), .full(), .pop(done_pop[c]),
            .pop_data(done_head[c]), .empty(done_empty[c]), .count()
        );
    end
    wire pq_go = !pq_empty && &fed && !rq_full;
    assign pq_pop_w = pq_go;
    always_ff @(posedge clk)
        for (int c = 0; c < 4; c++)
            if (clear) begin
                fk[c] <= '0;
                seq[c] <= '0;
                req_total[c] <= '0;
                landed[c] <= '0;
                ret_seq[c] <= '0;
            end else begin
                if (pq_go) fk[c] <= '0;
                else if (tacc[c]) fk[c] <= fk[c] + 2'd1;
                if (tacc[c]) seq[c] <= seq[c] + 16'd1;
                req_total[c] <= req_total[c] + 16'(dec_fill[c]);
                if (fill_valid && {fill_bank, fill_set[0]} == 2'(c)) landed[c] <= landed[c] + 16'd1;
                if (done_pop[c]) ret_seq[c] <= ret_seq[c] + 16'd1;
            end

    // Fill runs (a line each) take turns; a bank's even and odd caches
    // missing neighbouring lines in one 2 KiB row read them as one run.
    // Picked runs wait in a two-entry queue, so the memory request starts
    // from registers and its acceptance does not reach back into the pick.
    typedef struct packed {
        logic bank;
        line_t line;
        logic pair;
    } run_t;
    logic [1:0] rr;
    logic [1:0] pick;
    logic pair;
    wire run_full, run_empty;
    run_t run_head;
    wire pick_go = |run_v && !run_full;
    always_comb begin
        line_t mine, other;
        pick = rr;
        for (int k = 3; k >= 0; k--)
            if (run_v[2'(rr + 2'(k))]) pick = 2'(rr + 2'(k));
        mine = run_l[pick];
        other = run_l[pick ^ 2'd1];
        pair = run_v[pick ^ 2'd1] && (other == mine + 1'b1 ? mine[6:0] != 7'h7f : mine == other + 1'b1 && other[6:0] != 7'h7f);
        run_p = '0;
        if (pick_go) begin
            run_p[pick] = 1'b1;
            if (pair) run_p[pick ^ 2'd1] = 1'b1;
        end
    end
    wire run_t run_in = '{bank: pick[1], pair: pair,
                          line: pair && run_l[pick ^ 2'd1] < run_l[pick] ? run_l[pick ^ 2'd1] : run_l[pick]};
    virge_fifo #(.WIDTH($bits(run_t)), .DEPTH(2)) picked (
        .clk, .reset(clear), .push(pick_go), .push_data(run_in), .full(run_full),
        .pop(run_pop), .pop_data(run_head), .empty(run_empty), .count()
    );
    assign run_valid = !run_empty;
    assign run_bank = run_head.bank;
    assign run_line = run_head.line;
    assign run_count = run_head.pair ? 5'd2 : 5'd1;
    always_ff @(posedge clk)
        if (clear) rr <= '0;
        else if (pick_go) rr <= pick + 2'd1;

    // The caches drop their lines when the unit drains and when another
    // client writes memory.
    always_ff @(posedge clk)
        t_flush <= clear || flush;

    // ================================================================= R
    typedef struct packed {
        logic [1:0] g;                 // groups: 0-2
        logic [8:0] a0, a1;
    } rcache_t;
    typedef struct packed {
        rcache_t [3:0] c;
        tap_t [3:0] tap;
        pinfo_t i;
    } rpass_t;
    rpass_t rq_in;
    always_comb begin
        for (int c = 0; c < 4; c++) rq_in.c[c] = '{g: ph.c[c].n, a0: ph.c[c].a0, a1: ph.c[c].a1};
        rq_in.tap = ph.tap;
        rq_in.i = ph.i;
    end
    rpass_t rh;
    wire rq_empty;
    logic rq_pop;
    virge_fifo #(.WIDTH($bits(rpass_t)), .DEPTH(RQ_DEPTH)) rq (
        .clk, .reset(clear), .push(pq_go), .push_data(rq_in), .full(rq_full),
        .pop(rq_pop), .pop_data(rh), .empty(rq_empty), .count()
    );

    logic rk;                          // the group being read: first or second
    logic [5:0] opipe;                 // pixels between here and the output
    wire [3:0] need, rdy;
    for (genvar c = 0; c < 4; c++) begin : g_read
        wire [15:0] wait_fills = landed[c] - done_head[c];
        assign need[c] = rh.c[c].g > {1'b0, rk};
        assign rdy[c] = !need[c] || (!done_empty[c] && !wait_fills[15]);
    end
    wire last_step = rk || (rh.c[0].g != 2'd2 && rh.c[1].g != 2'd2 && rh.c[2].g != 2'd2 && rh.c[3].g != 2'd2);
    wire credit = 7'(opipe) + 7'(out_count) < 7'(OUT_DEPTH);
    wire r_go = !rq_empty && &rdy && (!(last_step && rh.i.last) || credit);
    assign rq_pop = r_go && last_step;
    always_comb
        for (int c = 0; c < 4; c++)
            done_pop[c] = r_go && need[c];
    always_ff @(posedge clk)
        if (clear) rk <= 1'b0;
        else if (r_go) rk <= !last_step;

    // The data, a RAM per cache.
    logic [127:0] cq [4];
    for (genvar c = 0; c < 4; c++) begin : g_data
        (* ram_style = "block" *) logic [127:0] ram [512];
        always_ff @(posedge clk)
            if (fill_valid && {fill_bank, fill_set[0]} == 2'(c)) ram[fill_set[9:1]] <= fill_data;
        always_ff @(posedge clk)
            cq[c] <= ram[rk ? rh.c[c].a1 : rh.c[c].a0];
    end

    // R1: the taps out of the lines read.
    logic r1_valid, r1_k, r1_last;
    rpass_t r1;
    always_ff @(posedge clk) begin
        r1_valid <= r_go && !clear;
        r1_k <= rk;
        r1_last <= last_step;
        r1 <= rh;
    end
    typedef struct packed {
        logic odd;                     // the odd 16-bit texel of its doubleword
        logic [31:0] val;
    } texel_t;
    texel_t tv [4];                    // taps read so far
    texel_t tn [4];
    wire tctx_t rc = ctx[r1.i.slot];
    always_comb
        for (int t = 0; t < 4; t++) begin
            logic [127:0] ln;
            logic [31:0] dw;
            tap_t tp;
            tp = r1.tap[t];
            ln = cq[tp.c];
            dw = ln[{tp.off[3:2], 5'd0} +: 32];
            tn[t] = tv[t];
            if (r1.i.bdr) begin
                if (t == 0) tn[t] = '{odd: 1'b0, val: {8'd0, rc.bdr}};
            end else if (tp.step == r1_k)
                tn[t] = '{odd: rc.lb == 2'd1 && tp.off[1],
                          val: rc.lb == 2'd0 ? {24'd0, dw[{tp.off[1:0], 3'd0} +: 8]} : dw};
        end
    always_ff @(posedge clk)
        if (r1_valid)
            for (int t = 0; t < 4; t++) tv[t] <= tn[t];

    // ================================================================= F
    // F0 holds a pass's taps, F1 and F2 decode the texels (YUV's products
    // in F1), F3 the horizontal lerps, F4 the vertical one, F5 the level
    // blend, F6 and F7 generation, F8 lighting and source alpha, F9 the fog
    // products; the output register divides.
    typedef logic [3:0][7:0] rgba_t;   // [3] r, [2] g, [1] b, [0] a
    function automatic logic [7:0] clamp8(input logic signed [19:0] x);
        return x < 0 ? 8'd0 : x > 20'sd255 ? 8'd255 : x[7:0];
    endfunction
    function automatic logic [7:0] div255(input logic [15:0] x);
        logic [16:0] s;
        s = 17'(x) + 17'd1 + 17'(x[15:8]);
        return s[15:8];
    endfunction
    function automatic logic [7:0] x17(input logic [3:0] n);
        return {n, n};
    endfunction
    function automatic rgba_t decode(input texel_t t, input logic [2:0] f);
        logic [15:0] w;
        logic [31:0] v;
        rgba_t o;
        v = t.val;
        w = t.odd ? v[31:16] : v[15:0];
        case (f)
            3'd0: o = {v[23:16], v[15:8], v[7:0], v[31:24]};
            3'd1: o = {x17(w[11:8]), x17(w[7:4]), x17(w[3:0]), x17(w[15:12])};
            3'd2: o = {w[14:10], w[14:12], w[9:5], w[9:7], w[4:0], w[4:2], w[15] ? 8'd255 : 8'd0};
            3'd3: o = {x17(v[3:0]), x17(v[3:0]), x17(v[3:0]), x17(v[7:4])};
            3'd4: o = {x17(v[3:0]), x17(v[3:0]), x17(v[3:0]), 8'd255};
            3'd5: o = {x17(v[7:4]), x17(v[7:4]), x17(v[7:4]), 8'd255};
            3'd6: o = {8'd0, 8'd0, v[7:0], 8'd255};
            default: o = '0;          // YUV: see F1 and F2
        endcase
        return o;
    endfunction

    // YUV texels: the products in F1, the sums in F2.
    typedef struct packed {
        logic signed [19:0] y, rv, gu, gv, bu;
    } yuv_t;
    function automatic yuv_t yuv_prod(input logic [31:0] v, input logic odd);
        logic signed [19:0] y, u, vv;
        yuv_t p;
        y = 20'(odd ? v[23:16] : v[7:0]) - 20'sd16;
        u = 20'(v[15:8]) - 20'sd128;
        vv = 20'(v[31:24]) - 20'sd128;
        p.y = 20'sd298 * y;
        p.rv = 20'sd409 * vv;
        p.gu = 20'sd100 * u;
        p.gv = 20'sd208 * vv;
        p.bu = 20'sd516 * u;
        return p;
    endfunction

    logic f0_v;
    texel_t f0_t [4];
    pinfo_t f0_i;
    always_ff @(posedge clk) begin
        f0_v <= r1_valid && r1_last && !clear;
        for (int t = 0; t < 4; t++) f0_t[t] <= tn[t];
        f0_i <= r1.i;
    end
    // The rest of the pixel, beside F.
    wire [PW-1:0] f_pay;
    virge_delay #(.W(PW), .N(10)) pay_d (.clk, .d(f0_i.pay), .q(f_pay));
    logic skipped;
    logic [PW-1:0] skip_pay;
    always_ff @(posedge clk) begin
        skipped <= skip && !clear;
        skip_pay <= in_pay;
    end
    assign out_pay = skipped ? skip_pay : f_pay;

    // Flags, slot and source colour along F.
    typedef struct packed {
        logic hold, second, last;
        logic [7:0] du, dv, frac;
        logic [1:0] slot;
        logic [31:0] rgba;
    } fside_t;
    wire fside_t f0_s = '{hold: f0_i.hold, second: f0_i.second, last: f0_i.last, du: f0_i.du, dv: f0_i.dv,
                          frac: f0_i.frac, slot: f0_i.slot, rgba: f0_i.rgba};
    logic [9:1] f_v;
    fside_t f_s [9:1];
    always_ff @(posedge clk) begin
        f_v[1] <= f0_v && !clear;
        f_s[1] <= f0_s;
        for (int i = 2; i <= 9; i++) begin
            // A first level's pass ends at F5, where it waits for the second.
            f_v[i] <= f_v[i-1] && !(i == 6 && f_s[5].hold) && !clear;
            f_s[i] <= f_s[i-1];
        end
    end

    rgba_t f1_d [4], f2_c [4];
    yuv_t f1_y [4];
    wire tctx_t f0c = ctx[f0_i.slot];
    wire tctx_t f1c = ctx[f_s[1].slot];
    always_ff @(posedge clk)
        for (int t = 0; t < 4; t++) begin
            automatic yuv_t y;
            f1_d[t] <= decode(f0_t[t], f0c.fmt);
            f1_y[t] <= yuv_prod(f0_t[t].val, f0_t[t].odd);
            y = f1_y[t];
            f2_c[t] <= f1c.fmt != 3'd7 ? f1_d[t] :
                       {clamp8((y.y + y.rv + 20'sd128) >>> 8), clamp8((y.y - y.gu - y.gv + 20'sd128) >>> 8),
                        clamp8((y.y + y.bu + 20'sd128) >>> 8), 8'd255};
        end

    logic [15:0] f3_h0 [4], f3_h1 [4];
    always_ff @(posedge clk)
        for (int ch = 0; ch < 4; ch++) begin
            // (Two's complement differences: the results fit, so the low
            // bits are exact.)
            automatic logic [17:0] e0, e1;
            e0 = 18'(f2_c[1][ch]) - 18'(f2_c[0][ch]);
            e1 = 18'(f2_c[3][ch]) - 18'(f2_c[2][ch]);
            f3_h0[ch] <= 16'({2'd0, f2_c[0][ch], 8'd0} + 18'(f_s[2].du) * e0);
            f3_h1[ch] <= 16'({2'd0, f2_c[2][ch], 8'd0} + 18'(f_s[2].du) * e1);
        end

    rgba_t f4_o;
    always_ff @(posedge clk)
        for (int ch = 0; ch < 4; ch++) begin
            automatic logic [23:0] e, s;
            e = 24'(f3_h1[ch]) - 24'(f3_h0[ch]);
            s = {f3_h0[ch], 8'd0} + 24'(f_s[3].dv) * e;
            f4_o[ch] <= s[23:16];
        end

    rgba_t f5_o, f5_hold;
    always_ff @(posedge clk) begin
        if (f_v[4] && f_s[4].hold) f5_hold <= f4_o;
        for (int ch = 0; ch < 4; ch++) begin
            // (Two's complement: the low bits of the product are exact.)
            automatic logic [17:0] p;
            p = (18'(f4_o[ch]) - 18'(f5_hold[ch])) * 18'(f_s[4].frac);
            f5_o[ch] <= f_s[4].second ? f5_hold[ch] + p[15:8] : f4_o[ch];
        end
    end

    rgba_t f6_o;
    logic signed [16:0] f6_p [3];
    wire tctx_t f5c = ctx[f_s[5].slot];
    always_ff @(posedge clk) begin
        f6_o <= f5_o;
        for (int ch = 0; ch < 3; ch++)
            f6_p[ch] <= (17'(f5c.c1[ch*8 +: 8]) - 17'(f5c.c0[ch*8 +: 8])) * 17'(f5_o[1]);
    end

    rgba_t f7_o;
    wire tctx_t f6c = ctx[f_s[6].slot];
    always_ff @(posedge clk) begin
        f7_o <= f6_o;
        if (f6c.fmt >= 3'd3 && f6c.fmt <= 3'd5)
            for (int ch = 0; ch < 3; ch++) begin
                automatic logic [7:0] q;
                q = div255(f6_p[ch][16] ? 16'(-f6_p[ch]) : f6_p[ch][15:0]);
                f7_o[ch + 1] <= f6c.c0[ch*8 +: 8] + (f6_p[ch][16] ? -q : q);
            end
    end

    rgba_t f8_o;
    wire tctx_t f7c = ctx[f_s[7].slot];
    wire rgba_t f7_src = f_s[7].rgba;
    always_ff @(posedge clk) begin
        f8_o <= f7_o;
        if (f7c.lit)
            for (int ch = 1; ch < 4; ch++)
                case (f7c.bmode)
                    2'd0: f8_o[ch] <= 9'(f7_o[ch]) + 9'(f7_src[ch]) > 9'd255 ? 8'd255 : f7_o[ch] + f7_src[ch];
                    2'd1: f8_o[ch] <= 8'((16'(f7_o[ch]) * 16'(f7_src[ch])) >> 8);
                    default: ;
                endcase
        if (f7c.abc3) f8_o[0] <= f7_src[0];
    end

    rgba_t f9_o;
    logic [15:0] f9_p [3];
    wire tctx_t f8c = ctx[f_s[8].slot];
    wire rgba_t f8_src = f_s[8].rgba;
    always_ff @(posedge clk) begin
        f9_o <= f8_o;
        for (int ch = 0; ch < 3; ch++)
            f9_p[ch] <= 16'(f8_o[ch + 1]) * 16'(f8_src[0]) + 16'(f8c.fc[ch*8 +: 8]) * 16'(8'd255 - f8_src[0]);
    end

    wire tctx_t f9c = ctx[f_s[9].slot];
    always_ff @(posedge clk) begin
        out_valid <= (f_v[9] || skip) && !clear;
        if (skip)
            out_rgba <= in_rgba;
        else if (!f9c.textured)
            out_rgba <= f_s[9].rgba;
        else if (f9c.fog)
            out_rgba <= {div255(f9_p[2]), div255(f9_p[1]), div255(f9_p[0]), f9_o[0]};
        else
            out_rgba <= f9_o;
    end

    // ============================================================ counts
    always_ff @(posedge clk)
        if (clear) begin
            inflight <= '0;
            opipe <= '0;
            in_unit <= '0;
        end else begin
            inflight <= inflight + 7'(enter) - 7'(tq_pop);
            opipe <= opipe + 6'(r_go && last_step && rh.i.last) - 6'(out_valid && !skipped);
            in_unit <= in_unit + 8'(enter) - 8'(out_valid && !skipped);
        end
    assign idle = in_unit == '0 && !in_valid;
    wire unused = &{1'b0, f_s[9].hold, f_s[9].last};
endmodule

// A fixed delay of N clocks, without reset (shift register LUTs).
/* verilator lint_off DECLFILENAME */
module virge_delay #(
    parameter int W = 1,
    parameter int N = 1
) (
    input  wire clk,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    logic [W-1:0] sr [N];
    always_ff @(posedge clk) begin
        sr[0] <= d;
        for (int i = 1; i < N; i++) sr[i] <= sr[i-1];
    end
    assign q = sr[N-1];
endmodule
