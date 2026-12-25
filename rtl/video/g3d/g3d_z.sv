// Depth and stencil. Works on tiles of 8x4 pixels, 128 bytes: a line of 16
// bytes holds a quad, {stencil, 24 bits of depth} per pixel.
//
//   Hi-Z    the tile store has the largest depth of every tile. Triangles
//           that lie behind it are dropped a tile a clock, with nothing read.
//   Cache   256 tiles, 4 ways. Tags are looked up when a tile enters the
//           queue and missing ones are requested right away, so that they
//           have arrived when the queue gets there.
//   Test    a quad a clock, always before texturing.
//
// The tile store also knows how a tile is kept in memory: as cleared (not at
// all), compressed to a plane with differences of 5 bits (2 lines) or 13
// bits (4 lines), or as it is (8 lines). It is written back in the smallest
// form that fits.
//
// With the alpha test (`late` contexts), pixels that pass the depth test are
// written when the colour unit knows whether they stay. Until then their
// quad is locked.
//
// Without FULL there are neither Hi-Z nor stencil, tiles are always kept as
// they are, and depths have 16 bits, in bits 23-8. The others are written as 0.
module g3d_z #(
    parameter bit FULL = 1,
    parameter int STORE_BITS = 15          // log2 of the tiles in the store
) (
    input  wire clk, reset,
    input  wire tile_valid,
    input  wire g3d_pkg::tile_t tile,
    output wire tile_ready,
    // Setup and contexts
    input  wire plane_we,
    input  wire [g3d_pkg::TRIW-1:0] plane_tri,
    input  wire g3d_pkg::plane_t plane,
    input  wire plane_steep,               // no Hi-Z: the plane may overflow in the tile
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::zstate_t ctx,
    // To the pixel pipeline
    output wire quad_valid,
    output wire g3d_pkg::quad_t quad,
    input  wire quad_ready,
    // The colour unit has finished a quad of a late context
    input  wire late_valid,
    input  wire [3:0] late_mask,
    // Flush: writes everything back and forgets it. With `expand`, first
    // loads the tiles of the rectangle and then writes them uncompressed.
    input  wire flush_start, flush_expand,
    input  wire [8:0] expand_x0, expand_x1,        // tiles, x1 and y1 exclusive
    input  wire [9:0] expand_y0, expand_y1,
    input  wire g3d_pkg::zstate_t expand_ctx,
    output wire flush_done,
    // The clear unit writes the store while this one is empty
    input  wire store_we,
    input  wire [STORE_BITS-1:0] store_addr,
    input  wire [15:0] store_data,
    input  wire [31:0] clear_value,        // of the tiles marked as cleared
    // Memory
    output logic rd_valid,
    input  wire rd_ready,
    output logic [27:4] rd_line,
    output logic [4:0] rd_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    output wire wr_valid,
    input  wire wr_ready,
    output wire [27:4] wr_line,
    output wire [15:0] wr_sel,
    output wire [127:0] wr_data,
    output wire wr_mark,                   // the last of a tile
    input  wire wr_marked,                 // such a one has left for memory
    // For the counters: a tile gets past Hi-Z, looks for a slot, has none, a quad is tested
    output wire tile_kept, looked_up, missed, tested,
    output wire [3:0] tested_cov,
    output wire idle
);
    import g3d_pkg::*;
    localparam int IW = 18;                // tiles on a surface
    localparam int SW = 8;                 // slots: {set, way}
    typedef logic [IW-1:0] index_t;

    (* ram_style = "distributed" *) logic [108:0] planes_a [TRIS], planes_b [TRIS];
    always_ff @(posedge clk) if (plane_we) begin
        planes_a[plane_tri] <= {plane_steep, plane};
        planes_b[plane_tri] <= {plane_steep, plane};
    end
    wire zstate_t c0_q;
    wire zstate_t c0 = z_part(c0_q, FULL);
    g3d_table #(.W($bits(zstate_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(tile.ctx), .q(c0_q));

    // =============================================================== Hi-Z
    //   1 plane and state   2-3 products   4 sums   5 nearest depth, store   6 compared
    typedef struct packed {
        tile_t t;
        index_t index;
        logic [35:0] z;                    // at the tile's first pixel
        logic needs;                       // goes through the cache
        logic hiz;
        logic [27:7] base;
        logic late;
    } hq_t;
    localparam int HD = 16;
    wire [4:0] hq_count;
    wire hq_valid, hq_pop;
    wire hq_t hq;
    logic [6:1] hv;
    wire [3:0] h_flying = 4'(hv[1]) + 4'(hv[2]) + 4'(hv[3]) + 4'(hv[4]) + 4'(hv[5]) + 4'(hv[6]);
    logic flushing;
    assign tile_ready = hq_count + 5'(h_flying) < 5'(HD - 1) && !flushing;
    wire h_take = tile_valid && tile_ready;
    always_ff @(posedge clk) hv <= reset ? '0 : {hv[5:1], h_take};

    tile_t h1;
    plane_t p1;
    logic steep1;
    zstate_t c1;
    wire tile_t h6;
    wire zstate_t c4, c5, c6;
    g3d_delay #(.W($bits(tile_t)), .N(5)) htd (.clk, .d(h1), .q(h6));
    g3d_delay #(.W($bits(zstate_t)), .N(3)) hcd (.clk, .d(c1), .q(c4));
    g3d_delay #(.W($bits(zstate_t)), .N(1)) hcd5 (.clk, .d(c4), .q(c5));
    g3d_delay #(.W($bits(zstate_t)), .N(1)) hcd6 (.clk, .d(c5), .q(c6));
    // 36 bit gradients times the distance: both halves
    (* use_dsp = "yes" *) logic signed [29:0] xl2, xh2, yl2, yh2, xl3, xh3, yl3, yh3;
    (* use_dsp = "yes" *) logic [17:0] i2, i3;
    logic [35:0] z4, z5, z6, dx4, dy4;
    logic steep4, steep5;
    wire [72:0] pd;                        // {steep, dx, dy}
    wire [35:0] base3;
    wire [35:0] dx3, dy3;
    g3d_delay #(.W(109), .N(2)) hpd (.clk, .d({steep1, p1.base, p1.dx, p1.dy}), .q({pd[72], base3, dx3, dy3}));
    logic raised;
    logic signed [36:0] near5;             // not above any depth in the tile
    logic behind6;
    index_t index6;
    wire [15:0] store_q;
    g3d_delay #(.W(18), .N(3)) idd (.clk, .d(i3), .q(index6));
    always_ff @(posedge clk) begin
        h1 <= tile;
        if (c0.stippled) h1.cov <= tile.cov & c0.stipple;
        {steep1, p1} <= planes_a[tile.tri_id];
        c1 <= c0;
        // 2, 3
        xl2 <= $signed({1'b0, p1.dx[17:0]}) * $signed({1'b0, h1.dx, 3'b0});
        xh2 <= $signed(p1.dx[35:18]) * $signed({1'b0, h1.dx, 3'b0});
        yl2 <= $signed({1'b0, p1.dy[17:0]}) * $signed({1'b0, h1.dy, 2'b0});
        yh2 <= $signed(p1.dy[35:18]) * $signed({1'b0, h1.dy, 2'b0});
        {xl3, xh3, yl3, yh3} <= {xl2, xh2, yl2, yh2};
        i2 <= h1.ty * c1.pitch + 18'(h1.tx);
        i3 <= i2;
        // 4
        z4 <= base3 + 36'(xl3) + {xh3[17:0], 18'b0} + 36'(yl3) + {yh3[17:0], 18'b0};
        {dx4, dy4, steep4} <= {dx3, dy3, pd[72]};
        // 5
        near5 <= 37'($signed(z4)) + (dx4[35] ? 37'($signed(dx4)) <<< 3 : 37'sd0) + (dy4[35] ? 37'($signed(dy4)) <<< 2 : 37'sd0);
        z5 <= z4;
        steep5 <= steep4;
        // 6
        z6 <= z5;
        behind6 <= FULL && c5.hiz && !c5.wide16 && c5.ztest && !c5.stencil && !c5.zfunc[2] && c5.zfunc[0] && !steep5 && !raised &&
                   near5[36:34] == 0 && near5[33:20] > store_q[13:0];      // (from 1 on it could overflow in the tile)
    end
    // Once a test lets depth grow, the store may be behind the cache until the next flush.
    logic c2_raises;
    always_ff @(posedge clk)
        if (reset || flush_done) raised <= 1'b0;
        else if (hv[2] && c2_raises) raised <= 1'b1;
    always_ff @(posedge clk) c2_raises <= c1.ztest && c1.zwrite && c1.zfunc[2] && !h1.marker;

    wire needs6 = (c6.ztest || (FULL && c6.stencil)) && !h6.marker && h6.cov != 0 && !behind6;
    hq_t hq_in;
    always_comb begin
        hq_in = '{t: h6, index: index6, z: z6, needs: needs6, hiz: c6.hiz, base: c6.base, late: c6.late};
        if (behind6 && !h6.marker) hq_in.t.cov = '0;
    end
    g3d_fifo #(.W($bits(hq_t)), .DEPTH(HD)) hi_queue (
        .clk, .reset, .push(hv[6] && (hq_in.t.cov != 0 || h6.last || h6.marker)), .din(hq_in), .pop(hq_pop), .dout(hq), .valid(hq_valid),
        .full(), .count(hq_count)
    );

    // ============================================================== store
    // {state, 14 bits of the largest depth}. Port A reads for Hi-Z, port B
    // belongs to the miss unit.
    localparam logic [1:0] CLEARED = 2'd0, RAW = 2'd1, SMALL = 2'd2, MEDIUM = 2'd3;
    logic [15:0] sa2, sb2;
    logic sb_we;
    logic [STORE_BITS-1:0] sb_addr;
    logic [15:0] sb_data;
    if (FULL) begin : tile_store
        (* ram_style = "block" *) logic [15:0] store [1 << STORE_BITS];
        logic [15:0] sa1, sb1;
        always_ff @(posedge clk) begin
            sa1 <= store[i3[STORE_BITS-1:0]];
            sa2 <= sa1;
        end
        always_ff @(posedge clk) begin
            if (sb_we) store[sb_addr] <= sb_data;
            sb1 <= store[sb_addr];
            sb2 <= sb1;
        end
    end else begin : no_store
        assign {sa2, sb2} = '0;
    end
    assign store_q = sa2;
    logic done_we;                         // an evicted tile's new state
    index_t done_index;
    logic [15:0] done_state;
    index_t miss_index;
    always_comb begin
        sb_we = store_we || done_we;
        sb_addr = store_we ? store_addr : done_we ? done_index[STORE_BITS-1:0] : miss_index[STORE_BITS-1:0];
        sb_data = store_we ? store_data : done_state;
    end


    // ============================================================== flush
    typedef enum logic [2:0] {F_RESET, F_IDLE, F_LOAD, F_SETTLE, F_SLOTS, F_DRAIN} flush_t;
    flush_t fstate;
    logic [8:0] fx;
    logic [9:0] fy;
    index_t f_row;
    logic [SW-1:0] f_slot;
    logic flush_early;                     // asked for while still in F_RESET
    logic raw_only;                        // no compression, from the expansion to the end of its flush
    wire f_tile = FULL && fstate == F_LOAD;
    wire drained;
    assign flushing = fstate != F_IDLE;
    assign flush_done = fstate == F_DRAIN && drained;

    // =============================================================== tags
    typedef struct packed {
        logic valid;
        logic [IW-7:0] tag;
    } tag_t;
    typedef struct packed {
        logic [SW-1:0] slot;
        logic fill;
        index_t index;
        logic victim;
        index_t victim_index;
        logic unused;                      // no tile in the queue uses the slot
        logic [6:0] after;                 // otherwise this many have to be through before it is free
        logic hiz;
        logic [27:7] base;
    } miss_t;
    logic t_valid;
    hq_t t;
    wire t_go;
    wire t_room = !t_valid || t_go;
    wire f_take = f_tile && t_room;
    assign hq_pop = hq_valid && t_room;
    always_ff @(posedge clk)
        if (reset) t_valid <= 1'b0;
        else if (t_room) begin
            t_valid <= hq_pop || f_take;
            t <= f_take ? '{t: '0, index: f_row + 18'(fx), z: '0, needs: 1'b1, hiz: expand_ctx.hiz, base: expand_ctx.base, late: 1'b0} : hq;
        end
    wire [5:0] set = t.index[5:0];
    logic [3:0] way_hit;
    tag_t tag_q [4];
    logic [3:0] tag_we;
    tag_t tag_d;
    wire [5:0] tag_a = fstate == F_RESET || fstate == F_SLOTS ? f_slot[SW-1:2] : set;
    for (genvar w = 0; w < 4; w++) begin : ways
        (* ram_style = "distributed" *) logic [IW-6:0] tags [64];
        assign tag_q[w] = tags[tag_a];
        always_ff @(posedge clk) if (tag_we[w]) tags[tag_a] <= tag_d;
        assign way_hit[w] = tag_q[w].valid && tag_q[w].tag == t.index[IW-1:6];
    end
    (* ram_style = "distributed" *) logic [1:0] next_way [64];
    initial for (int i = 0; i < 64; i++) next_way[i] = '0;
    wire hit = |way_hit;
    wire [1:0] victim_way = next_way[set];
    wire [1:0] way = way_hit[0] ? 2'd0 : way_hit[1] ? 2'd1 : way_hit[2] ? 2'd2 : way_hit[3] ? 2'd3 : victim_way;
    wire [SW-1:0] t_slot = {set, way};
    localparam int NW = 10;                 // serial numbers: a very old one may seem new and makes wait for nothing
    logic [NW-1:0] tile_seq, tile_done;     // tiles that use the cache: given out, through
    (* ram_style = "distributed" *) logic [NW-1:0] last_use [256];
    wire tq_room, miss_room;
    assign t_go = t_valid && tq_room && (!t.needs || hit || miss_room);
    wire t_uses = t_go && t.needs;
    wire t_miss = t_uses && !hit;
    wire f_evict = fstate == F_SLOTS && miss_room && tag_q[f_slot[1:0]].valid;
    always_comb begin
        tag_we = '0;
        if (t_miss) tag_we[victim_way] = 1'b1;
        if (f_evict) tag_we[f_slot[1:0]] = 1'b1;
        if (fstate == F_RESET) tag_we = '1;
        tag_d = '{valid: t_miss, tag: t.index[IW-1:6]};
    end
    wire [NW-1:0] use_q = last_use[t_slot];
    wire [NW-1:0] use_age = tile_seq - use_q;
    miss_t miss_in;
    always_comb begin
        miss_in = '{slot: t_slot, fill: 1'b1, index: t.index, victim: tag_q[victim_way].valid,
                    victim_index: {tag_q[victim_way].tag, set}, unused: use_age >= NW'(64), after: use_q[6:0], hiz: t.hiz, base: t.base};
        if (fstate == F_SLOTS) begin
            miss_in.slot = f_slot;
            miss_in.fill = 1'b0;
            miss_in.victim = 1'b1;
            miss_in.victim_index = {tag_q[f_slot[1:0]].tag, f_slot[SW-1:2]};
            miss_in.unused = 1'b1;
        end
    end
    always_ff @(posedge clk) begin
        if (t_miss) next_way[set] <= victim_way + 1'b1;
        if (t_uses) last_use[t_slot] <= tile_seq + 1'b1;
        if (reset) tile_seq <= '0;
        else tile_seq <= tile_seq + NW'(t_uses);
    end
    always_ff @(posedge clk) begin
        case (fstate)
            F_RESET: begin
                f_slot <= f_slot + 1'b1;
                if (flush_start) flush_early <= 1'b1;
                if (&f_slot) fstate <= F_IDLE;
            end
            F_IDLE: if (flush_start || flush_early) begin
                flush_early <= 1'b0;
                raw_only <= FULL && flush_expand;
                fstate <= FULL && flush_expand && expand_x0 < expand_x1 && expand_y0 < expand_y1 ? F_LOAD : F_SLOTS;
                {fx, fy} <= {expand_x0, expand_y0};
                f_row <= expand_y0 * expand_ctx.pitch;
                f_slot <= '0;
            end
            F_LOAD: if (f_take) begin
                fx <= fx + 1'b1;
                if (fx + 9'd1 == expand_x1) begin
                    fx <= expand_x0;
                    fy <= fy + 1'b1;
                    f_row <= f_row + 18'(expand_ctx.pitch);
                    if (fy + 10'd1 == expand_y1) fstate <= F_SETTLE;
                end
            end
            F_SETTLE: if (!t_valid && tile_seq == tile_done) fstate <= F_SLOTS;
            F_SLOTS: if (miss_room || !tag_q[f_slot[1:0]].valid) begin
                f_slot <= f_slot + 1'b1;
                if (&f_slot) fstate <= F_DRAIN;
            end
            default: if (drained) fstate <= F_IDLE;
        endcase
        if (reset) begin
            fstate <= F_RESET;
            {f_slot, raw_only, flush_early} <= '0;
        end
    end

    typedef struct packed {
        tile_t t;
        logic [35:0] z;
        logic needs, miss, dummy;
        logic [SW-1:0] slot;
    } tq_t;
    localparam int TD = 32;
    wire tq_valid, tq_full;
    wire tq_t tq;
    typedef struct packed {                // what the depth needs of the state
        logic wide16, float;
        logic signed [15:0] bias;
    } form_t;
    form_t form_in;
    assign form_in = '{wide16: ctx.wide16, float: ctx.float, bias: ctx.bias ? ctx.offset[15:0] : 16'd0};
    wire form_t tq_form_q;
    form_t tq_form;
    always_comb begin
        tq_form = tq_form_q;
        if (!FULL) tq_form.wide16 = 1'b1;
    end
    g3d_table #(.W($bits(form_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(form_in), .ra(tq.t.ctx), .q(tq_form_q));
    logic tq_pop;
    assign tq_room = !tq_full;
    g3d_fifo #(.W($bits(tq_t)), .DEPTH(TD)) tile_queue (
        .clk, .reset, .push(t_go), .din(tq_t'{t: t.t, z: t.z, needs: t.needs, miss: t_miss, dummy: flushing, slot: t_slot}),
        .pop(tq_pop), .dout(tq), .valid(tq_valid), .full(tq_full), .count()
    );

    // ============================================================= misses
    wire mq_full, mq_valid;
    wire miss_t mq;
    assign miss_room = !mq_full;
    wire m_ask;
    g3d_fifo #(.W($bits(miss_t)), .DEPTH(16)) miss_queue (
        .clk, .reset, .push(t_miss || f_evict), .din(miss_in), .pop(m_ask), .dout(mq), .valid(mq_valid), .full(mq_full), .count()
    );
    assign miss_index = mq.index;
    // Tiles on their way out: their address must not be read before they are
    // there. A slot has one at most, the next one waits. Whether it has is
    // the XOR of three marks: asked for, written, found to be as in memory.
    localparam int OUT = 32;
    logic [$clog2(OUT):0] leaving;
    logic marked, skipped;
    logic [SW-1:0] marked_slot, skipped_slot;
    logic [3:0] way_conflict;
    wire conflict = |way_conflict;
    wire clear_marks = fstate == F_RESET;
    wire [SW-3:0] m_set = clear_marks ? f_slot[SW-1:2] : mq.slot[SW-1:2];
    wire [SW-3:0] marked_set = clear_marks ? f_slot[SW-1:2] : marked_slot[SW-1:2];
    wire [SW-3:0] skipped_set = clear_marks ? f_slot[SW-1:2] : skipped_slot[SW-1:2];
    for (genvar w = 0; w < 4; w++) begin : leave
        wire [IW-7:0] tag;
        wire here = mq.victim && mq.slot[1:0] == 2'(w);
        (* ram_style = "distributed" *) logic mark_a [64], mark_b [64], mark_c [64];
        always_ff @(posedge clk) begin
            if (clear_marks || (m_ask && here)) mark_a[m_set] <= !clear_marks && !mark_a[m_set];
            if (clear_marks || (marked && marked_slot[1:0] == 2'(w))) mark_b[marked_set] <= !clear_marks && !mark_b[marked_set];
            if (clear_marks || (skipped && skipped_slot[1:0] == 2'(w))) mark_c[skipped_set] <= !clear_marks && !mark_c[skipped_set];
        end
        g3d_table #(.W(IW - 6), .DEPTH(64)) tags (.clk, .we(m_ask && here), .wa(mq.slot[SW-1:2]), .d(mq.victim_index[IW-1:6]), .ra(mq.slot[SW-1:2]), .q(tag));
        assign way_conflict[w] = (mark_a[m_set] ^ mark_b[m_set] ^ mark_c[m_set]) && (here || (mq.fill && tag == mq.index[IW-1:6]));
    end
    // Look the state up, request the lines, hand the job on
    typedef struct packed {
        logic [SW-1:0] slot;
        logic fill;
        logic [1:0] state;
        logic victim;
        index_t victim_index;
        logic unused;
        logic [6:0] after;
        logic hiz;
        logic [27:7] base;
    } job_t;
    typedef enum logic [1:0] {M_IDLE, M_READ, M_STATE, M_ASK} mstate_t;
    mstate_t ms;
    logic [1:0] m_read;
    wire [1:0] m_state = FULL ? m_read : RAW;
    logic [5:0] line_room;                 // in the queue for lines from memory
    wire jq_full, jq_valid;
    wire job_t jq;
    wire jq_pop, line_pop;
    wire [3:0] m_lines = m_state == RAW ? 4'd8 : m_state == SMALL ? 4'd2 : m_state == MEDIUM ? 4'd4 : 4'd0;
    assign m_ask = ms == M_ASK && !jq_full && !leaving[$clog2(OUT)] &&
                 (!mq.fill || m_state == CLEARED || ((!rd_valid || rd_ready) && line_room >= 6'(m_lines)));
    always_ff @(posedge clk) begin
        if (rd_ready) rd_valid <= 1'b0;
        case (ms)
            M_IDLE: begin
                m_read <= RAW;
                if (mq_valid && !conflict)
                    if (!FULL || !mq.fill || !mq.hiz) ms <= M_ASK;
                    else if (!sb_we) ms <= M_READ;
            end
            M_READ: ms <= M_STATE;
            M_STATE: begin
                m_read <= sb2[15:14];
                ms <= M_ASK;
            end
            default: if (m_ask) begin
                ms <= M_IDLE;
                if (mq.fill && m_state != CLEARED) begin
                    rd_valid <= 1'b1;
                    rd_line <= {21'(mq.base + 21'(mq.index)), 3'b0};
                    rd_count <= 5'(m_lines);
                end
            end
        endcase
        line_room <= line_room - (m_ask && mq.fill ? 6'(m_lines) : 6'd0) + 6'(line_pop);
        leaving <= leaving + 6'(m_ask && mq.victim) - 6'(marked) - 6'(skipped);
        if (reset) begin
            ms <= M_IDLE;
            {rd_valid, leaving} <= '0;
            line_room <= 6'd32;
        end
    end
    g3d_fifo #(.W($bits(job_t)), .DEPTH(8)) job_queue (
        .clk, .reset, .push(m_ask), .din(job_t'{slot: mq.slot, fill: mq.fill, state: m_state, victim: mq.victim,
                                               victim_index: mq.victim_index, unused: mq.unused, after: mq.after, hiz: mq.hiz, base: mq.base}),
        .pop(jq_pop), .dout(jq), .valid(jq_valid), .full(jq_full), .count()
    );
    wire [127:0] line;
    wire line_valid;
    g3d_fifo #(.W(128), .DEPTH(32)) lines (
        .clk, .reset, .push(rsp_valid), .din(rsp_data), .pop(line_pop), .dout(line), .valid(line_valid), .full(), .count()
    );

    // ========================================================== data banks
    // A quad is {slot, y, x}: x is the bank.
    logic [3:0] rb_en;                     // reads of the evictor, one per bank
    logic [3:0] rb_y;
    logic test_wants;                      // a quad may be read in this clock
    logic [SW-1:0] test_slot;
    logic [2:0] test_quad;
    logic [3:0] bank_we [4];
    logic [8:0] bank_wa [4];
    logic [127:0] bank_wd [4];
    wire [3:0][127:0] bank_q;
    wire [3:0] bank_test;                  // the test reads this bank
    for (genvar b = 0; b < 4; b++) begin : bank
        assign bank_test[b] = test_wants && test_quad[1:0] == 2'(b);
        wire [8:0] ra = bank_test[b] ? {test_slot, test_quad[2]} : {jq.slot, rb_y[b]};
        if (FULL) for (genvar p = 0; p < 4; p++) begin : pixel
            g3d_ram #(.W(32), .DEPTH(512)) ram (.clk, .we(bank_we[b][p]), .wa(bank_wa[b]), .d(bank_wd[b][32*p +: 32]), .ra, .q(bank_q[b][32*p +: 32]));
        end else for (genvar p = 0; p < 4; p += 2) begin : pixels
            wire [31:0] q;
            g3d_lane_ram #(.LANES(4), .W(8), .DEPTH(512)) ram (
                .clk, .we({{2{bank_we[b][p + 1]}}, {2{bank_we[b][p]}}}), .wa(bank_wa[b]), .d({bank_wd[b][32*p + 40 +: 16], bank_wd[b][32*p + 8 +: 16]}), .ra, .q
            );
            assign bank_q[b][32*p +: 64] = {8'h00, q[31:16], 8'h00, 8'h00, q[15:0], 8'h00};
        end
    end
    // The write bus of the test and the late writes
    logic w_valid;
    logic [SW-1:0] w_slot;
    logic [2:0] w_quad;
    logic [3:0] w_mask;
    logic [127:0] w_data;
    // The filler's: a quad, or the same for a row of four. The banks that the
    // test does not write take it.
    logic [3:0] d_banks;                   // that have not got it
    logic d_row, d_last;
    logic [SW-1:0] d_slot;
    logic [127:0] d_data;
    wire [3:0] w_bank = w_valid ? 4'b0001 << w_quad[1:0] : 4'b0000;
    wire d_room = (d_banks & w_bank) == '0;
    always_comb
        for (int b = 0; b < 4; b++) begin
            bank_we[b] = w_bank[b] ? w_mask : {4{d_banks[b]}};
            bank_wa[b] = w_bank[b] ? {w_slot, w_quad[2]} : {d_slot, d_row};
            bank_wd[b] = w_bank[b] ? w_data : d_data;
        end

    // Quads that differ from memory. The test's writes come first; what they
    // keep from being cleared is cleared a clock later. Nobody uses the slot then.
    logic undirty;
    logic [7:0] undirty_left;
    logic [SW-1:0] undirty_last;
    wire [7:0] undirty_now = undirty ? '1 : undirty_left;
    wire [SW-1:0] undirty_slot = fstate == F_RESET ? f_slot : undirty ? jq.slot : undirty_last;
    always_ff @(posedge clk) begin
        undirty_last <= undirty_slot;
        for (int q = 0; q < 8; q++) undirty_left[q] <= undirty_now[q] && w_valid && w_quad == 3'(q) && !reset;
    end
    wire [7:0] v_dirty;
    for (genvar q = 0; q < 8; q++) begin : dirty_bit
        (* ram_style = "distributed" *) logic flag [256];
        assign v_dirty[q] = flag[jq.slot];
        always_ff @(posedge clk)
            if (w_valid && w_quad == 3'(q)) flag[w_slot] <= 1'b1;
            else if (undirty_now[q]) flag[undirty_slot] <= 1'b0;
    end

    // ============================================================= victims
    // Copies the victim into one of four buffers, the banks independently of
    // each other. The slot can be filled then.
    typedef struct packed {
        logic raw;                         // as it is in memory
        logic hiz;
        logic [27:7] base;
    } info_t;
    typedef struct packed {
        logic [7:0] dirty;
        info_t info;
        index_t index;
        logic [SW-1:0] slot;
    } victim_t;
    typedef enum logic [1:0] {V_IDLE, V_DECIDE, V_READ} vstate_t;
    vstate_t vs;
    logic [3:0][1:0] v_todo;
    logic [2:0] buffers_free;
    logic [1:0] buffer_in;
    logic buffer_freed;
    wire [6:0] v_distance = jq.after - tile_done[6:0];
    wire v_through = jq.unused || v_distance == 0 || v_distance[6];
    logic [NW-1:0] late_issued, late_done;
    (* ram_style = "distributed" *) logic [NW-1:0] slot_late [256];
    wire [NW-1:0] late_out = late_issued - late_done;
    wire [NW-1:0] v_late_age = late_issued - slot_late[jq.slot];
    logic v_late_ok;
    logic info_we;
    logic [SW-1:0] info_slot;
    info_t info_new;
    wire info_t v_info;
    g3d_ram #(.W($bits(info_t)), .DEPTH(512)) slot_info (.clk, .we(info_we), .wa({1'b0, info_slot}), .d(info_new), .ra({1'b0, jq.slot}), .q(v_info));
    wire must_write = v_dirty != 0 || (raw_only && !v_info.raw);
    wire fq_full;
    wire f_room = !jq.fill || !fq_full;
    logic v_late_seen;                     // v_late_ok is from after the slot's last tile, v_info is there
    wire v_decide = vs == V_DECIDE && v_late_ok && v_late_seen;
    wire v_start = v_decide && must_write && buffers_free != 0 && undirty_left == '0;
    wire v_skip = v_decide && !must_write && f_room;
    logic [3:0][1:0] v_left;               // rows still to read after this clock
    wire v_copied = vs == V_READ && v_left == '0 && f_room;
    assign jq_pop = v_copied || v_skip || (vs == V_IDLE && jq_valid && !jq.victim && f_room);
    assign undirty = v_start || fstate == F_RESET;
    always_comb
        for (int b = 0; b < 4; b++) begin
            rb_en[b] = vs == V_READ && v_todo[b] != 0 && !bank_test[b];
            rb_y[b] = !v_todo[b][0];
            v_left[b] = !rb_en[b] ? v_todo[b] : v_todo[b][0] ? 2'b10 : 2'b00;
        end
    logic [3:0] rb1, rb2, rby1, rby2;
    logic [1:0] rbuf1, rbuf2;
    logic copied;
    logic [1:0] v_buffer;
    always_ff @(posedge clk) begin
        copied <= 1'b0;
        v_late_ok <= late_out == 0 || v_late_age >= late_out;
        case (vs)
            V_IDLE: if (jq_valid && jq.victim && v_through) vs <= V_DECIDE;
            V_DECIDE: begin
                if (v_skip) vs <= V_IDLE;
                if (v_start) begin
                    vs <= V_READ;
                    v_todo <= '1;
                    v_buffer <= buffer_in;
                    buffer_in <= buffer_in + 1'b1;
                end
            end
            default: begin
                v_todo <= v_left;
                if (v_copied) begin
                    vs <= V_IDLE;
                    copied <= 1'b1;
                end
            end
        endcase
        buffers_free <= buffers_free - 3'(v_start) + 3'(buffer_freed);
        if (reset) begin
            vs <= V_IDLE;
            buffers_free <= 3'd4;
            buffer_in <= '0;
        end
    end
    always_ff @(posedge clk) v_late_seen <= vs == V_DECIDE;

    // The buffers. Depths at (0,0), (4,0) and (0,2) make the plane that the
    // others are compared to.
    logic [1:0] c_buffer, o_buffer;        // that is compressed, written
    wire victim_t o_v;
    g3d_table #(.W($bits(victim_t)), .DEPTH(4)) victims (
        .clk, .we(v_start), .wa(buffer_in), .d(victim_t'{dirty: v_dirty, info: v_info, index: jq.victim_index, slot: jq.slot}), .ra(o_buffer), .q(o_v)
    );
    logic [3:0] buffer_hiz;
    wire [1:0] read_buffer;
    wire [2:0] read_quad;
    wire [3:0][127:0] buffer_q;
    for (genvar b = 0; b < 4; b++) begin : buffers
        g3d_table #(.W(128), .DEPTH(8)) quads (
            .clk, .we(rb2[b]), .wa({rbuf2, rby2[b]}), .d(bank_q[b]), .ra({read_buffer, read_quad[2]}), .q(buffer_q[b])
        );
    end
    localparam logic [127:0] KEPT = FULL ? '1 : {4{32'h00ffff00}};          // the bits that there are
    wire [127:0] buffer_quad = buffer_q[read_quad[1:0]] & KEPT;
    wire [7:0] corners;
    wire [23:0] corner0, cornerx, cornery;
    g3d_table #(.W(32), .DEPTH(4)) corner_0 (.clk, .we(rb2[0] && !rby2[0]), .wa(rbuf2), .d(bank_q[0][31:0]), .ra(c_buffer), .q({corners, corner0}));
    g3d_table #(.W(24), .DEPTH(4)) corner_x (.clk, .we(rb2[2] && !rby2[2]), .wa(rbuf2), .d(bank_q[2][23:0]), .ra(c_buffer), .q(cornerx));
    g3d_table #(.W(24), .DEPTH(4)) corner_y (.clk, .we(rb2[0] && rby2[0]), .wa(rbuf2), .d(bank_q[0][23:0]), .ra(c_buffer), .q(cornery));
    wire copied_q;
    g3d_valid #(.N(2)) cpv (.clk, .reset, .d(copied), .q(copied_q), .any());
    always_ff @(posedge clk) begin
        {rb2, rb1} <= {rb1, rb_en};
        {rby2, rby1} <= {rby1, rb_y};
        {rbuf2, rbuf1} <= {rbuf1, v_buffer};
        if (v_start) buffer_hiz[buffer_in] <= v_info.hiz;
    end

    // ============================================================ compress
    // A quad a clock, as the test writes them: the difference between depth and
    // plane. A tile without Hi-Z stays as it is and only passes through.
    //   1 quad, plane at it   2 plane at the pixels   3 differences
    //   4 whether the quad's fit   5 the tile's
    localparam int DW = 14;                // of the depths in the store
    typedef logic signed [28:0] pred_t;
    logic [2:0] c0_quad;
    logic [2:0] c_waiting, o_waiting;      // buffers to compress, to write
    logic o_busy, o_packed;
    wire o_raw = o_busy && !o_packed;      // reads the buffers
    wire c0_go = c_waiting != 0 && !o_raw;
    wire c0_last = c0_quad == 3'd7 || !buffer_hiz[c_buffer];
    wire signed [24:0] gx0 = 25'(cornerx) - 25'(corner0);
    wire signed [24:0] gy0 = 25'(cornery) - 25'(corner0);
    function automatic pred_t times(input logic signed [24:0] g, input logic [1:0] n);     // 2 n g
        return (n[0] ? pred_t'(g) <<< 1 : '0) + (n[1] ? pred_t'(g) <<< 2 : '0);
    endfunction
    function automatic logic [DW-1:0] larger(input logic [DW-1:0] a, input logic [DW-1:0] b);
        return a > b ? a : b;
    endfunction
    logic [5:1] cv, c_last;
    logic [1:0] cb [1:5];
    logic [2:0] cq [1:4];
    logic [127:0] c1_data, c2_data;
    logic [7:0] c1_s, c2_s;
    logic [23:0] c1_z0;
    logic signed [24:0] gx1, gy1;
    pred_t c1_base;
    pred_t c2_pred [4];
    logic signed [25:0] c3_diff [4];
    logic [3:0] c3_same;
    logic [1:0][DW-1:0] c3_max;
    logic [DW-1:0] c4_max, c5_max;
    logic c4_fits5, c4_fits13, c5_fits5, c5_fits13;
    logic a5, a13;
    always_comb begin
        a5 = &c3_same;
        a13 = &c3_same;
        for (int p = 0; p < 4; p++) begin
            a5 &= c3_diff[p][25:4] == '0 || &c3_diff[p][25:4];
            a13 &= c3_diff[p][25:12] == '0 || &c3_diff[p][25:12];
        end
    end
    always_ff @(posedge clk) begin
        if (c0_go) c0_quad <= c0_last ? '0 : c0_quad + 1'b1;
        if (c0_go && c0_last) c_buffer <= c_buffer + 1'b1;
        c_waiting <= c_waiting + 3'(copied_q) - 3'(c0_go && c0_last);
        cv <= {cv[4:1], c0_go};
        c_last <= {c_last[4:1], c0_last};
        cb[1] <= c_buffer;
        cq[1] <= c0_quad;
        for (int i = 2; i <= 5; i++) cb[i] <= cb[i-1];
        for (int i = 2; i <= 4; i++) cq[i] <= cq[i-1];
        c1_data <= buffer_quad;
        {c1_s, c1_z0} <= {corners, corner0};
        {gx1, gy1} <= {gx0, gy0};
        c1_base <= pred_t'({3'b0, corner0, 2'b0}) + times(gx0, c0_quad[1:0]) + (c0_quad[2] ? pred_t'(gy0) <<< 2 : '0);
        {c2_data, c2_s} <= {c1_data, c1_s};
        for (int p = 0; p < 4; p++) begin
            c2_pred[p] <= c1_base + (p[0] ? pred_t'(gx1) : '0) + (p[1] ? pred_t'(gy1) <<< 1 : '0);
            c3_diff[p] <= $signed({2'b0, c2_data[32*p +: 24]}) - 26'(c2_pred[p] >>> 2);
            c3_same[p] <= c2_data[32*p + 24 +: 8] == c2_s;
        end
        for (int i = 0; i < 2; i++) c3_max[i] <= larger(c2_data[64*i + 24 - DW +: DW], c2_data[64*i + 56 - DW +: DW]);
        {c4_fits5, c4_fits13} <= {a5, a13};
        c4_max <= larger(c3_max[0], c3_max[1]);
        if (cv[4]) begin
            c5_fits5 <= c4_fits5 && (cq[4] == 0 || c5_fits5);
            c5_fits13 <= c4_fits13 && (cq[4] == 0 || c5_fits13);
            c5_max <= cq[4] == 0 ? c4_max : larger(c4_max, c5_max);
        end
        if (reset) {cv, c0_quad, c_buffer, c_waiting} <= '0;
    end
    // What a buffer's tile is packed to. The lines:
    //   0  {q1, q0: 5 bits a pixel, plane}   1  {q3, q2, q7..q4: the same}
    //   2  q3..q0, 8 more bits a pixel       3  q7..q4
    logic [1:0] o_line;
    logic [19:0] c3_low;
    logic [31:0] c3_high;
    always_comb
        for (int p = 0; p < 4; p++) {c3_high[8*p +: 8], c3_low[5*p +: 5]} = c3_diff[p][12:0];
    wire [81:0] o_plane;
    wire [1:0][19:0] o_low;               // q1, q0 or q3, q2
    wire [3:0][19:0] o_low4;
    wire [3:0][31:0] o_high;
    wire o_fits5, o_fits13;
    wire [DW-1:0] o_max;
    g3d_table #(.W(82), .DEPTH(4)) planes_out (.clk, .we(cv[1] && cq[1] == 0), .wa(cb[1]), .d({c1_s, gy1, gx1, c1_z0}), .ra(o_buffer), .q(o_plane));
    for (genvar i = 0; i < 2; i++) begin : packed_first
        g3d_table #(.W(20), .DEPTH(8)) low (
            .clk, .we(cv[3] && !cq[3][2] && cq[3][0] == 1'(i)), .wa({cb[3], cq[3][1]}), .d(c3_low), .ra({o_buffer, o_line[0]}), .q(o_low[i])
        );
    end
    for (genvar i = 0; i < 4; i++) begin : packed_quads
        wire here = cv[3] && cq[3][1:0] == 2'(i);
        g3d_table #(.W(20), .DEPTH(4)) low4 (.clk, .we(here && cq[3][2]), .wa(cb[3]), .d(c3_low), .ra(o_buffer), .q(o_low4[i]));
        g3d_table #(.W(32), .DEPTH(8)) high (.clk, .we(here), .wa({cb[3], cq[3][2]}), .d(c3_high), .ra({o_buffer, o_line[0]}), .q(o_high[i]));
    end
    g3d_table #(.W(DW + 2), .DEPTH(4)) results (.clk, .we(cv[5]), .wa(cb[5]), .d({c5_fits5, c5_fits13, c5_max}), .ra(o_buffer), .q({o_fits5, o_fits13, o_max}));

    // =============================================================== write
    // A clock to decide on the form, then its lines
    logic o_small;
    logic [7:0] o_todo;                    // quads of a tile that goes as it is
    logic [2:0] o_quad;
    wire o_decide = o_waiting != 0 && !o_busy;
    wire o_pack = FULL && o_v.info.hiz && !raw_only && o_fits13;
    assign done_we = FULL && o_decide && o_v.info.hiz;
    assign done_index = o_v.index;
    assign done_state = {o_pack ? (o_fits5 ? SMALL : MEDIUM) : RAW, o_max};
    always_comb begin
        o_quad = '0;
        for (int i = 7; i >= 0; i--) if (o_todo[i]) o_quad = 3'(i);
    end
    wire [7:0] o_rest = o_todo & (o_todo - 8'd1);
    assign read_buffer = !FULL || o_raw ? o_buffer : c_buffer;
    assign read_quad = !FULL || o_raw ? o_quad : c0_quad;
    wire wr_go = wr_valid && wr_ready;
    assign wr_valid = o_busy;
    assign wr_sel = '1;
    assign wr_line = {21'(o_v.info.base + 21'(o_v.index)), o_packed ? {1'b0, o_line} : o_quad};
    assign wr_data = !o_packed ? buffer_quad : o_line[1] ? o_high : {6'b0, o_low, o_line[0] ? {2'b0, o_low4} : o_plane};
    assign wr_mark = o_packed ? o_line == {!o_small, 1'b1} : o_rest == 0;
    assign buffer_freed = wr_go && wr_mark;
    always_ff @(posedge clk) begin
        if (o_decide) begin
            o_busy <= 1'b1;
            o_packed <= o_pack;                                                    // (0 without FULL)
            o_small <= o_fits5;
            o_line <= '0;
            o_todo <= !FULL || o_v.info.raw ? o_v.dirty : 8'hff;
        end else if (wr_go) begin
            o_line <= o_line + 1'b1;
            o_todo <= o_rest;
            if (wr_mark) begin
                o_busy <= 1'b0;
                o_buffer <= o_buffer + 1'b1;
            end
        end
        o_waiting <= o_waiting + 3'(FULL ? cv[5] && c_last[5] : copied_q) - 3'(o_decide);
        if (reset) {o_busy, o_buffer, o_waiting} <= '0;
    end
    g3d_fifo #(.W(SW), .DEPTH(OUT)) written (
        .clk, .reset, .push(buffer_freed), .din(o_v.slot), .pop(wr_marked), .dout(marked_slot), .valid(), .full(), .count()
    );
    assign marked = wr_marked;
    assign skipped = v_skip;
    assign skipped_slot = jq.slot;
    assign drained = !mq_valid && ms == M_IDLE && !jq_valid && leaving == 0;

    // ================================================================ fill
    typedef struct packed {
        logic [SW-1:0] slot;
        logic [1:0] state;
        logic hiz;
        logic [27:7] base;
    } fill_t;
    wire fq_valid;
    wire fill_t fq;
    wire fq_pop;
    g3d_fifo #(.W($bits(fill_t)), .DEPTH(4)) fill_queue (
        .clk, .reset, .push(jq_pop && jq.fill), .din(fill_t'{slot: jq.slot, state: jq.state, hiz: jq.hiz, base: jq.base}), .pop(fq_pop), .dout(fq),
        .valid(fq_valid), .full(fq_full), .count()
    );
    // A quad a clock. Of a compressed tile the first two lines are kept, the
    // others stay in the queue while they are used.
    logic x_valid;                         // the tile that is being unpacked
    logic [SW-1:0] x_slot;
    logic [1:0] x_state_q;
    wire [1:0] x_state = FULL ? x_state_q : RAW;
    logic [2:0] x_quad;
    logic [1:0] x_got;                     // lines it has
    logic [81:0] x_plane;
    logic [7:0][19:0] x_low;
    logic u1_valid, u2_valid;
    wire x_adv = d_room;                   // the unpacker's pipeline moves
    wire x_have = x_got[1] || (x_got[0] && x_quad[2:1] == 0);
    logic x_ready, x_uses;                 // x_uses: the line at the queue's end
    always_comb
        case (x_state)
            CLEARED: {x_ready, x_uses} = {!u1_valid && !u2_valid, 1'b0};
            RAW: {x_ready, x_uses} = {!u1_valid && !u2_valid && line_valid, 1'b1};
            SMALL: {x_ready, x_uses} = {x_have, 1'b0};
            default: {x_ready, x_uses} = {x_got[1] && line_valid, 1'b1};
        endcase
    wire x_step = x_valid && x_adv && x_ready;
    wire x_end = x_step && x_quad[2] && (x_state == CLEARED || x_quad[1:0] == 2'd3);
    wire x_drop = x_step && x_uses && (x_state == RAW || x_quad[1:0] == 2'd3);
    assign fq_pop = fq_valid && (!x_valid || x_end);
    wire x_load = line_valid && x_valid && x_state[1] && !x_got[1];                       // a line for this tile
    wire x_first = line_valid && fq_pop && FULL && fq.state[1] && !(x_valid && x_uses);           // and for the next one
    assign line_pop = x_drop || x_load || x_first;
    always_ff @(posedge clk) begin
        if (x_first || (x_load && !x_got[0])) {x_low[1:0], x_plane} <= line[121:0];
        if (x_load && x_got[0]) {x_low[3:2], x_low[7:4]} <= {line[121:82], line[79:0]};
        if (x_step) x_quad <= x_quad + (x_state == CLEARED ? 3'd4 : 3'd1);
        if (x_load) x_got <= {x_got[0], 1'b1};
        if (x_end) x_valid <= 1'b0;
        if (fq_pop) begin
            x_valid <= 1'b1;
            {x_slot, x_state_q} <= {fq.slot, fq.state};
            x_got <= {1'b0, x_first};
        end
        if (reset) {x_valid, x_quad} <= '0;
    end
    assign info_we = fq_pop;
    assign info_slot = fq.slot;
    assign info_new = '{raw: !FULL || fq.state == RAW, hiz: fq.hiz, base: fq.base};
    // 1 the plane at the quad   2 at the pixels   3 and the difference: to the
    // banks. Others go there at once.
    wire signed [24:0] xgx = x_plane[48:24], xgy = x_plane[73:49];
    typedef struct packed {
        logic [SW-1:0] slot;
        logic [2:0] quad;
    } unpack_t;
    unpack_t u1, u2;
    pred_t u1_base;
    pred_t u2_pred [4];
    logic signed [24:0] u1_gx, u1_gy;
    logic [3:0][12:0] u1_diff, u2_diff;
    logic [7:0] u1_s, u2_s;
    wire [127:0] direct = x_state == RAW ? line : {4{clear_value}};
    wire [31:0] x_high = line[32*x_quad[1:0] +: 32];
    wire [19:0] x_low_q = x_low[x_quad];
    always_ff @(posedge clk) begin
        if (x_adv) begin
            u1_valid <= x_step && x_state[1];
            u1 <= '{slot: x_slot, quad: x_quad};
            u1_base <= pred_t'({3'b0, x_plane[23:0], 2'b0}) + times(xgx, x_quad[1:0]) + (x_quad[2] ? pred_t'(xgy) <<< 2 : '0);
            {u1_gx, u1_gy, u1_s} <= {xgx, xgy, x_plane[81:74]};
            for (int p = 0; p < 4; p++) u1_diff[p] <= {x_state == MEDIUM ? x_high[8*p +: 8] : {8{x_low_q[5*p + 4]}}, x_low_q[5*p +: 5]};
            {u2_valid, u2, u2_diff, u2_s} <= {u1_valid, u1, u1_diff, u1_s};
            for (int p = 0; p < 4; p++) begin
                u2_pred[p] <= u1_base + (p[0] ? pred_t'(u1_gx) : '0) + (p[1] ? pred_t'(u1_gy) <<< 1 : '0);
                d_data[32*p + 24 +: 8] <= u2_valid ? u2_s : direct[32*p + 24 +: 8];
                d_data[32*p +: 24] <= (u2_valid ? 24'(u2_pred[p] >>> 2) : direct[32*p +: 24]) + (u2_valid ? 24'($signed(u2_diff[p])) : 24'd0);
            end
        end
        d_banks <= d_banks & w_bank;
        if (x_adv) begin
            if (u2_valid) begin
                {d_slot, d_row, d_last} <= {u2.slot, u2.quad[2], &u2.quad};
                d_banks <= 4'b0001 << u2.quad[1:0];
            end else begin
                {d_slot, d_row, d_last} <= {x_slot, x_quad[2], x_end};
                d_banks <= !(x_step && !x_state[1]) ? '0 : x_state == CLEARED ? '1 : 4'b0001 << x_quad[1:0];
            end
        end
        if (reset) {u1_valid, u2_valid, d_banks} <= '0;
    end
    wire tile_filled = d_banks != 0 && d_room && d_last;

    // =============================================================== depth
    // Chooses the next quad of the tile in hand and works out its depths:
    //   1 at the quad   2 at the pixels   3 bits in front of the first one counted
    //   4 clamped, or the float's fraction   5 with the bias   6 clamped
    // They wait in a queue for the test.
    typedef struct packed {
        logic [TRIW-1:0] tri_id;           // of the tile
        logic [CTXW-1:0] ctx;
        logic [7:0] tx, dx;
        logic [8:0] ty, dy;
        logic marker;
        logic [2:0] n;                     // the quad in it
        logic [3:0] cov;
        logic last, needs, tile_end;
        logic [SW-1:0] slot;
    } side_t;
    logic q_valid;
    tq_t q0;
    logic [35:0] q_dx, q_dy;
    form_t q_form;
    logic [7:0] q_todo;
    logic [2:0] n;
    logic [5:0] fills;                     // tiles that have arrived, but not been waited for
    logic [7:0] tq_quads;
    always_comb begin
        for (int i = 0; i < 8; i++) tq_quads[i] = tq.t.cov[(i / 4) * 16 + (i % 4) * 2] || tq.t.cov[(i / 4) * 16 + (i % 4) * 2 + 1] ||
                                                  tq.t.cov[(i / 4) * 16 + (i % 4) * 2 + 8] || tq.t.cov[(i / 4) * 16 + (i % 4) * 2 + 9];
        n = '0;
        for (int i = 7; i >= 0; i--) if (q_todo[i]) n = 3'(i);
    end
    wire [7:0] q_rest = q_todo & (q_todo - 8'd1);
    logic [4:0] iq_left;                   // room in the queue that no quad under way takes
    logic iq_room;
    wire d_go = q_valid && iq_room;
    wire q_last = q_rest == 0;
    wire q_next = !q_valid || (d_go && q_last);
    wire tile_there = tq_valid && (!tq.miss || fills != 0);
    wire dummy_pop = FULL && tile_there && tq.dummy;
    assign tq_pop = tile_there && (dummy_pop || q_next);
    localparam int G = 6;
    wire gv, g_any;
    side_t g0;
    wire side_t g6;
    always_comb begin
        g0 = '{tri_id: q0.t.tri_id, ctx: q0.t.ctx, tx: q0.t.tx, dx: q0.t.dx, ty: q0.t.ty, dy: q0.t.dy, marker: q0.t.marker, n: n, cov: '0, last: q0.t.last && q_last, needs: q0.needs, tile_end: q0.needs && q_last, slot: q0.slot};
        for (int i = 0; i < 4; i++) g0.cov[i] = q0.t.cov[{n[2], i[1], n[1:0], i[0]}];
    end
    g3d_valid #(.N(G)) gvd (.clk, .reset, .d(d_go), .q(gv), .any(g_any));
    g3d_delay #(.W($bits(side_t)), .N(G)) gsd (.clk, .d(g0), .q(g6));
    wire form_t form2, form3, form4, form5;
    g3d_delay #(.W($bits(form_t)), .N(2)) fd2 (.clk, .d(q_form), .q(form2));
    g3d_delay #(.W($bits(form_t)), .N(1)) fd3 (.clk, .d(form2), .q(form3));
    g3d_delay #(.W($bits(form_t)), .N(1)) fd4 (.clk, .d(form3), .q(form4));
    g3d_delay #(.W($bits(form_t)), .N(1)) fd5 (.clk, .d(form4), .q(form5));
    logic [35:0] d1_z, d1_dx, d1_dy;
    always_ff @(posedge clk) begin
        d1_z <= q0.z + (n[0] ? {q_dx[34:0], 1'b0} : '0) + (n[1] ? {q_dx[33:0], 2'b0} : '0) + (n[2] ? {q_dy[34:0], 1'b0} : '0);
        {d1_dx, d1_dy} <= {q_dx, q_dy};
    end
    logic [3:0][23:0] d6_z;
    wire [3:0] d6_out;                     // beyond the far plane
    for (genvar i = 0; i < 4; i++) begin : depth
        logic [35:0] z2;
        logic [33:0] z3;
        logic neg3, over3, zero3;
        logic [3:0] zeros, zeros3;
        logic [23:0] z4, z5;
        logic [15:0] a4;
        logic signed [17:0] s5;
        logic out3;
        wire [31:0] shifted = z3[33:2] << zeros3;            // its first one is on top
        logic below4;                      // 1 is not reached: the float is one more
        g3d_delay #(.W(1), .N(3)) od (.clk, .d(out3), .q(d6_out[i]));
        always_comb begin
            zeros = 4'd15;
            for (int k = 0; k < 15; k++) if (z2[19 + k]) zeros = 4'(14 - k);
        end
        always_ff @(posedge clk) begin
            z2 <= d1_z + (i[0] ? d1_dx : '0) + (i[1] ? d1_dy : '0);
            z3 <= z2[33:0];
            {neg3, over3} <= {z2[35], z2[35:34] == 2'b01};
            zero3 <= z2[33:18] == 0;
            zeros3 <= zeros;
            out3 <= z2[35:34] == 2'b01 && z2[33:16] != 0 && FULL && !form2.wide16;
            z4 <= neg3 ? '0 : over3 ? '1 : z3[33:10];
            a4 <= neg3 ? '0 : over3 ? {16{!form3.float}} : !form3.float ? z3[33:18] : zero3 ? 16'hf000 : {zeros3, ~shifted[30:19]};
            below4 <= form3.float && !neg3 && !over3;
            z5 <= z4;
            s5 <= 18'(a4) + 18'(form4.bias) + 18'({1'b0, below4 && a4 != 16'hffff});
            d6_z[i] <= FULL && !form5.wide16 ? z5 : {s5[17] ? 16'h0000 : s5[16] ? 16'hffff : s5[15:0], 8'h00};
        end
    end
    wire iq_valid, issue;
    wire side_t iq;
    wire [3:0][23:0] iq_zq;
    wire [3:0][23:0] iq_z = iq_zq & {4{KEPT[23:0]}};
    side_t iq_in;
    always_comb begin
        iq_in = g6;
        iq_in.cov = g6.cov & ~d6_out;
    end
    g3d_fifo #(.W($bits(side_t) + 96), .DEPTH(16)) depths (
        .clk, .reset, .push(gv), .din({iq_in, d6_z}), .pop(issue), .dout({iq, iq_zq}), .valid(iq_valid), .full(), .count()
    );
    wire [4:0] iq_next = iq_left - 5'(d_go) + 5'(issue);
    always_ff @(posedge clk) begin
        iq_left <= iq_next;
        iq_room <= iq_next != 0;
        if (reset) begin
            iq_left <= 5'd16;
            iq_room <= 1'b0;
        end
        if (q_next) begin
            q_valid <= tq_pop && !dummy_pop;
            q0 <= tq;
            {q_dx, q_dy} <= planes_b[tq.t.tri_id][71:0];
            q_form <= tq_form;
            q_todo <= tq_quads;
        end else if (d_go) q_todo <= q_rest;
        fills <= fills + 6'(tile_filled) - 6'(tq_pop && tq.miss);
        if (reset) {q_valid, fills} <= '0;
    end

    // ================================================================ test
    //   0 a quad's line is read   3 it is there   4 compared   5 written
    typedef struct packed {                // what the test needs of the state
        logic ztest, zwrite;
        logic [2:0] zfunc;
        logic stencil;
        logic [2:0] sfunc, sfail, zfail, zpass;
        logic [7:0] sref, smask, swmask;
        logic late, konst;
        logic [15:0] value;                // to compare
    } rule_t;
    rule_t rule_in;
    assign rule_in = '{ztest: ctx.ztest, zwrite: ctx.zwrite, zfunc: ctx.zfunc, stencil: ctx.stencil, sfunc: ctx.sfunc, sfail: ctx.sfail, zfail: ctx.zfail,
                       zpass: ctx.zpass, sref: ctx.sref, smask: ctx.smask, swmask: ctx.swmask, late: ctx.late, konst: ctx.konst, value: ctx.offset[31:16]};
    wire rule_t iq_rule_q;
    rule_t iq_rule;
    always_comb begin
        iq_rule = iq_rule_q;
        if (!FULL) {iq_rule.stencil, iq_rule.sfunc, iq_rule.sfail, iq_rule.zfail, iq_rule.zpass, iq_rule.sref, iq_rule.smask, iq_rule.swmask} = '0;
    end
    g3d_table #(.W($bits(rule_t)), .DEPTH(CTX)) contexts_c (.clk, .we(ctx_we), .wa(ctx_id), .d(rule_in), .ra(iq.ctx), .q(iq_rule_q));
    localparam int R = 5;
    typedef struct packed {
        side_t s;
        rule_t c;
        logic [3:0][23:0] z;
    } test_t;
    logic [R:1] rv;
    test_t r [1:R];
    // Quads on their way through: neither read nor passed again before they are written.
    logic hazard;
    always_comb begin
        hazard = 1'b0;
        for (int i = 1; i <= R; i++) hazard |= rv[i] && r[i].s.needs && r[i].s.slot == iq.slot && r[i].s.n == iq.n;
    end
    (* ram_style = "distributed" *) logic [NW-1:0] quad_late [512];
    wire [8:0] late_hash = {iq.slot[7:2] ^ {4'b0, iq.slot[1:0]}, iq.n};
    wire [NW-1:0] q_late_age = late_issued - quad_late[late_hash];
    wire locked = late_out != 0 && q_late_age < late_out;
    wire [4:0] oq_count;
    wire [2:0] r_flying = 3'(rv[1]) + 3'(rv[2]) + 3'(rv[3]) + 3'(rv[4]) + 3'(rv[5]);
    wire oq_room = oq_count + 5'(r_flying) < 5'd15;
    wire [4:0] ack_count;
    wire late_room = late_out < NW'(500) && ack_count < 5'd4;
    // The copying of victims gives way without waiting for `locked`, which comes late.
    assign test_wants = iq_valid && oq_room && late_room && iq.needs && !hazard;
    assign issue = iq_valid && oq_room && late_room && !(iq.needs && (hazard || locked));
    assign test_slot = iq.slot;
    assign test_quad = iq.n;
    logic [3:0][23:0] r3_z;                // to compare
    logic [3:0][31:0] r3_old, r4_old;
    logic [3:0] r4_lt, r4_eq, r4_slt, r4_seq;
    logic [3:0] r5_pass, r5_write;
    logic [3:0][31:0] r5_new;
    always_ff @(posedge clk) begin
        r[1] <= '{s: iq, c: iq_rule, z: iq_z};
        // 3
        r3_z <= r[2].c.konst ? {4{r[2].c.value, 8'h00}} : r[2].z;
        r3_old <= bank_q[r[2].s.n[1:0]];
        // 4
        for (int i = 0; i < 4; i++) begin
            automatic logic [7:0] a, b;
            r4_lt[i] <= r3_z[i] < r3_old[i][23:0];
            r4_eq[i] <= r3_z[i] == r3_old[i][23:0];
            a = r[3].c.sref & r[3].c.smask;
            b = r3_old[i][31:24] & r[3].c.smask;
            r4_slt[i] <= a < b;
            r4_seq[i] <= a == b;
        end
        r4_old <= r3_old;
        // 5
        for (int i = 0; i < 4; i++) begin
            automatic logic sp, zp;
            automatic logic [2:0] op;
            automatic logic [7:0] s, w;
            sp = !r[4].c.stencil || compare(r[4].c.sfunc, r4_slt[i], r4_seq[i]);
            zp = !r[4].c.ztest || compare(r[4].c.zfunc, r4_lt[i], r4_eq[i]);
            op = !sp ? r[4].c.sfail : !zp ? r[4].c.zfail : r[4].c.zpass;
            s = r4_old[i][31:24];
            case (op)
                3'd1: w = '0;
                3'd2: w = r[4].c.sref;
                3'd3: w = &s ? s : s + 8'd1;
                3'd4: w = s == 0 ? s : s - 8'd1;
                3'd5: w = ~s;
                3'd6: w = s + 8'd1;
                3'd7: w = s - 8'd1;
                default: w = s;
            endcase
            r5_new[i][31:24] <= r[4].c.stencil ? (s & ~r[4].c.swmask) | (w & r[4].c.swmask) : s;
            r5_new[i][23:0] <= sp && zp && r[4].c.ztest && r[4].c.zwrite ? r[4].z[i] : r4_old[i][23:0];
            r5_pass[i] <= sp && zp && r[4].s.cov[i];
            r5_write[i] <= r[4].s.cov[i] && ((sp && zp && r[4].c.ztest && r[4].c.zwrite) || (r[4].c.stencil && op != 0));
        end
        for (int i = 2; i <= R; i++) r[i] <= r[i-1];
        rv <= {rv[R-1:1], issue};
        if (reset) begin
            rv <= '0;
        end
    end

    // ============================================================= results
    wire test_t r5 = r[5];
    quad_t out;
    wire emit = rv[5] && (r5_pass != 0 || r5.s.last || r5.s.marker);
    wire emit_late = rv[5] && r5.c.late && r5_pass != 0;
    always_comb
        out = '{tri_id: r5.s.tri_id, ctx: r5.s.ctx, qx: {r5.s.tx, r5.s.n[1:0]}, qy: {r5.s.ty, r5.s.n[2]}, dqx: {r5.s.dx, r5.s.n[1:0]}, dqy: {r5.s.dy, r5.s.n[2]},
                cov: r5_pass, last: r5.s.last, marker: r5.s.marker};
    g3d_fifo #(.W($bits(quad_t)), .DEPTH(16)) quads (
        .clk, .reset, .push(emit), .din(out), .pop(quad_ready), .dout(quad), .valid(quad_valid), .full(), .count(oq_count)
    );
    // Late writes wait here for the alpha test.
    wire [142:0] late_q;
    wire late_there;
    wire [3:0] ack_mask;
    wire ack_there;
    wire test_writes = rv[5] && r5.s.needs && (r5.c.late ? r5_write & ~r5_pass : r5_write) != 0;
    wire late_go = ack_there && late_there && !test_writes;
    g3d_bfifo #(.W(143), .DEPTH(512)) late_queue (
        .clk, .reset, .push(emit_late), .din({r5.s.slot, r5.s.n, r5_write & r5_pass, r5_new}), .pop(late_go), .dout(late_q), .valid(late_there), .count()
    );
    g3d_fifo #(.W(4), .DEPTH(16)) acks (
        .clk, .reset, .push(late_valid), .din(late_mask), .pop(late_go), .dout(ack_mask), .valid(ack_there), .full(), .count(ack_count)
    );
    always_comb begin
        w_slot = test_writes ? r5.s.slot : late_q[142:135];
        w_quad = test_writes ? r5.s.n : late_q[134:132];
        w_mask = test_writes ? (r5.c.late ? r5_write & ~r5_pass : r5_write) : late_q[131:128] & ack_mask;
        w_data = (test_writes ? r5_new : late_q[127:0]) & KEPT;
        w_valid = test_writes || (late_go && w_mask != 0);
    end
    always_ff @(posedge clk) begin
        if (emit_late) begin
            quad_late[{r5.s.slot[7:2] ^ {4'b0, r5.s.slot[1:0]}, r5.s.n}] <= late_issued + 1'b1;
            slot_late[r5.s.slot] <= late_issued + 1'b1;
        end
        late_issued <= late_issued + NW'(emit_late);
        late_done <= late_done + NW'(late_go);
        tile_done <= tile_done + NW'(rv[5] && r5.s.tile_end) + NW'(dummy_pop);
        if (reset) {late_issued, late_done, tile_done} <= '0;
    end
    initial for (int i = 0; i < 256; i++) begin slot_late[i] = '0; last_use[i] = '0; end
    initial for (int i = 0; i < 512; i++) quad_late[i] = '0;
    assign tile_kept = t_go && fstate == F_IDLE;
    assign looked_up = t_uses;
    assign missed = t_miss;
    assign tested = issue;
    assign tested_cov = iq.cov;
    assign idle = !tile_valid && hv == 0 && !hq_valid && !t_valid && !tq_valid && !q_valid && !g_any && !iq_valid && rv == 0 && !quad_valid && late_out == 0 && fstate == F_IDLE;
endmodule
