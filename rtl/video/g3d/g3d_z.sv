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
module g3d_z #(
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
    wire zstate_t c0;
    g3d_table #(.W($bits(zstate_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(tile.ctx), .q(c0));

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
    logic signed [36:0] near5;             // the lowest depth of the tile's pixels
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
        near5 <= 37'($signed(z4)) + (dx4[35] ? 37'($signed(dx4)) * 37'sd7 : 37'sd0) + (dy4[35] ? 37'($signed(dy4)) * 37'sd3 : 37'sd0);
        z5 <= z4;
        steep5 <= steep4;
        // 6
        z6 <= z5;
        behind6 <= c5.hiz && !c5.wide16 && c5.ztest && !c5.stencil && !c5.zfunc[2] && c5.zfunc[0] && !steep5 && !raised &&
                   near5[36:34] == 0 && near5[33:20] > store_q[13:0];      // (from 1 on it could overflow in the tile)
    end
    // Once a test lets depth grow, the store may be behind the cache until the next flush.
    logic c2_raises;
    always_ff @(posedge clk)
        if (reset || flush_done) raised <= 1'b0;
        else if (hv[2] && c2_raises) raised <= 1'b1;
    always_ff @(posedge clk) c2_raises <= c1.ztest && c1.zwrite && c1.zfunc[2] && !h1.marker;

    wire needs6 = (c6.ztest || c6.stencil) && !h6.marker && h6.cov != 0 && !behind6;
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
    (* ram_style = "block" *) logic [15:0] store [1 << STORE_BITS];
    logic [15:0] sa1, sa2, sb1, sb2;
    logic sb_we;
    logic [STORE_BITS-1:0] sb_addr;
    logic [15:0] sb_data;
    always_ff @(posedge clk) begin
        sa1 <= store[i3[STORE_BITS-1:0]];
        sa2 <= sa1;
    end
    always_ff @(posedge clk) begin
        if (sb_we) store[sb_addr] <= sb_data;
        sb1 <= store[sb_addr];
        sb2 <= sb1;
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
    wire f_tile = fstate == F_LOAD;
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
    logic [11:0] tile_seq, tile_done;       // tiles that use the cache: given out, through
    (* ram_style = "distributed" *) logic [11:0] last_use [256];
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
    wire [11:0] use_q = last_use[t_slot];
    wire [11:0] use_age = tile_seq - use_q;
    miss_t miss_in;
    always_comb begin
        miss_in = '{slot: t_slot, fill: 1'b1, index: t.index, victim: tag_q[victim_way].valid,
                    victim_index: {tag_q[victim_way].tag, set}, unused: use_age >= 12'd64, after: use_q[6:0], hiz: t.hiz, base: t.base};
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
        else tile_seq <= tile_seq + 12'(t_uses);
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
                raw_only <= flush_expand;
                fstate <= flush_expand && expand_x0 < expand_x1 && expand_y0 < expand_y1 ? F_LOAD : F_SLOTS;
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
    wire form_t tq_form;
    g3d_table #(.W($bits(form_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(form_in), .ra(tq.t.ctx), .q(tq_form));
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
    // Tiles on their way out: their address must not be read before they are there.
    localparam int OUT = 32;
    logic [OUT-1:0] leaving, left;
    index_t leaving_index [OUT];
    logic [$clog2(OUT)-1:0] leave_in;
    logic conflict;
    always_comb begin
        conflict = 1'b0;
        for (int i = 0; i < OUT; i++) conflict |= leaving[i] && leaving_index[i] == mq.index;
    end
    // Look the state up, request the lines, hand the job on
    typedef struct packed {
        logic [SW-1:0] slot;
        logic fill;
        logic [1:0] state;
        logic victim;
        logic [$clog2(OUT)-1:0] leave;
        index_t victim_index;
        logic unused;
        logic [6:0] after;
        logic hiz;
        logic [27:7] base;
    } job_t;
    typedef enum logic [1:0] {M_IDLE, M_READ, M_STATE, M_ASK} mstate_t;
    mstate_t ms;
    logic [1:0] m_state;
    logic [5:0] line_room;                 // in the queue for lines from memory
    wire jq_full, jq_valid;
    wire job_t jq;
    wire jq_pop, line_pop;
    wire [3:0] m_lines = m_state == RAW ? 4'd8 : m_state == SMALL ? 4'd2 : m_state == MEDIUM ? 4'd4 : 4'd0;
    assign m_ask = ms == M_ASK && !jq_full && (!mq.victim || !leaving[leave_in]) &&
                 (!mq.fill || m_state == CLEARED || ((!rd_valid || rd_ready) && line_room >= 6'(m_lines)));
    always_ff @(posedge clk) begin
        if (rd_ready) rd_valid <= 1'b0;
        case (ms)
            M_IDLE: begin
                m_state <= RAW;
                if (mq_valid)
                    if (!mq.fill) ms <= M_ASK;
                    else if (!conflict)
                        if (!mq.hiz) ms <= M_ASK;
                        else if (!sb_we) ms <= M_READ;
            end
            M_READ: ms <= M_STATE;
            M_STATE: begin
                m_state <= sb2[15:14];
                ms <= M_ASK;
            end
            default: if (m_ask) begin
                ms <= M_IDLE;
                if (mq.fill && m_state != CLEARED) begin
                    rd_valid <= 1'b1;
                    rd_line <= {21'(mq.base + 21'(mq.index)), 3'b0};
                    rd_count <= 5'(m_lines);
                end
                if (mq.victim) begin
                    leaving_index[leave_in] <= mq.victim_index;
                    leave_in <= leave_in + 1'b1;
                end
            end
        endcase
        line_room <= line_room - (m_ask && mq.fill ? 6'(m_lines) : 6'd0) + 6'(line_pop);
        leaving <= leaving & ~left;
        if (m_ask && mq.victim) leaving[leave_in] <= 1'b1;
        if (reset) begin
            ms <= M_IDLE;
            {rd_valid, leaving, leave_in} <= '0;
            line_room <= 6'd32;
        end
    end
    g3d_fifo #(.W($bits(job_t)), .DEPTH(8)) job_queue (
        .clk, .reset, .push(m_ask), .din(job_t'{slot: mq.slot, fill: mq.fill, state: m_state, victim: mq.victim, leave: leave_in,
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
        for (genvar p = 0; p < 4; p++) begin : pixel
            g3d_ram #(.W(32), .DEPTH(512)) ram (.clk, .we(bank_we[b][p]), .wa(bank_wa[b]), .d(bank_wd[b][32*p +: 32]), .ra, .q(bank_q[b][32*p +: 32]));
        end
    end
    // The write bus of the test and the late writes
    logic w_valid;
    logic [SW-1:0] w_slot;
    logic [2:0] w_quad;
    logic [3:0] w_mask;
    logic [127:0] w_data;
    // The filler's: two quads or a row of four at once, into a queue per bank.
    // The test leaves each bank three clocks of four.
    logic d_valid, d_all;
    logic [1:0] d_pair;                    // {lower row, right half}
    logic [SW-1:0] d_slot;
    logic [1:0][127:0] d_data;
    wire [3:0] dq_valid, dq_full, dq_last;
    wire d_room = dq_full == '0;
    wire [3:0] dq_pop;
    for (genvar b = 0; b < 4; b++) begin : filler
        wire w_here = w_valid && w_quad[1:0] == 2'(b);
        wire [SW-1:0] slot;
        wire row;
        wire [127:0] data;
        g3d_fifo #(.W(SW + 129), .DEPTH(16)) queue (
            .clk, .reset, .push(d_valid && d_room && (d_all || d_pair[0] == 1'(b >> 1))), .din({d_slot, d_pair[1], d_data[b & 1]}),
            .pop(dq_pop[b]), .dout({slot, row, data}), .valid(dq_valid[b]), .full(dq_full[b]), .count()
        );
        assign dq_pop[b] = dq_valid[b] && !w_here;
        assign dq_last[b] = dq_pop[b] && row;                  // the tile is there as far as this bank goes
        always_comb
            if (w_here) begin
                bank_we[b] = w_mask;
                bank_wa[b] = {w_slot, w_quad[2]};
                bank_wd[b] = w_data;
            end else begin
                bank_we[b] = {4{dq_valid[b]}};
                bank_wa[b] = {slot, row};
                bank_wd[b] = data;
            end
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
        logic [1:0] buffer;
        logic [7:0] dirty;
        info_t info;
        index_t index;
        logic [$clog2(OUT)-1:0] leave;
    } victim_t;
    typedef enum logic [1:0] {V_IDLE, V_DECIDE, V_READ} vstate_t;
    vstate_t vs;
    logic [3:0][1:0] v_todo;
    logic [2:0] buffers_free;
    logic [1:0] buffer_in;
    logic buffer_freed;
    wire [6:0] v_distance = jq.after - tile_done[6:0];
    wire v_through = jq.unused || v_distance == 0 || v_distance[6];
    logic [11:0] late_issued, late_done;
    (* ram_style = "distributed" *) logic [11:0] slot_late [256];
    wire [11:0] late_out = late_issued - late_done;
    wire [11:0] v_late_age = late_issued - slot_late[jq.slot];
    logic v_late_ok;
    logic info_we;
    logic [SW-1:0] info_slot;
    info_t info_new;
    wire info_t v_info;
    g3d_table #(.W($bits(info_t)), .DEPTH(256)) slot_info (.clk, .we(info_we), .wa(info_slot), .d(info_new), .ra(jq.slot), .q(v_info));
    wire must_write = v_dirty != 0 || (raw_only && !v_info.raw);
    wire fq_full;
    wire f_room = !jq.fill || !fq_full;
    logic v_late_seen;                     // v_late_ok is from after the slot's last tile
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
    victim_t v_now;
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
                    v_now <= '{buffer: buffer_in, dirty: v_dirty, info: v_info, index: jq.victim_index, leave: jq.leave};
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

    (* ram_style = "distributed" *) logic [127:0] buf0 [8], buf1 [8], buf2 [8], buf3 [8];
    // Depths at (0,0), (4,0) and (0,2) make the plane that the others are compared to.
    logic [3:0][23:0] corner0, cornerx, cornery;
    logic [3:0][7:0] corners;
    always_ff @(posedge clk) begin
        {rb2, rb1} <= {rb1, rb_en};
        {rby2, rby1} <= {rby1, rb_y};
        {rbuf2, rbuf1} <= {rbuf1, v_now.buffer};
        if (rb2[0]) buf0[{rbuf2, rby2[0]}] <= bank_q[0];
        if (rb2[1]) buf1[{rbuf2, rby2[1]}] <= bank_q[1];
        if (rb2[2]) buf2[{rbuf2, rby2[2]}] <= bank_q[2];
        if (rb2[3]) buf3[{rbuf2, rby2[3]}] <= bank_q[3];
        if (rb2[0] && !rby2[0]) {corners[rbuf2], corner0[rbuf2]} <= bank_q[0][31:0];
        if (rb2[2] && !rby2[2]) cornerx[rbuf2] <= bank_q[2][23:0];
        if (rb2[0] && rby2[0]) cornery[rbuf2] <= bank_q[0][23:0];
    end
    wire vq_valid, vq_pop;
    wire victim_t vq;
    wire copied_q;
    wire victim_t copied_v;
    g3d_valid #(.N(2)) cpv (.clk, .reset, .d(copied), .q(copied_q), .any());
    g3d_delay #(.W($bits(victim_t)), .N(2)) cpd (.clk, .d(v_now), .q(copied_v));
    g3d_fifo #(.W($bits(victim_t)), .DEPTH(4)) victim_queue (
        .clk, .reset, .push(copied_q), .din(copied_v), .pop(vq_pop), .dout(vq), .valid(vq_valid), .full(), .count()
    );

    // ============================================================ compress
    // Two quads a clock: the difference between depth and plane. The planes of
    // two tiles may be in the pipeline, their results come in order.
    //   1 quads, plane at each   2 plane at the pixels   3 differences   4 collected   5 decided
    // A tile only starts its last step when it will find room behind.
    logic [1:0] c0_pair;
    logic raw_wait;                        // a tile goes out as it is: reads the buffers
    logic pack_busy;
    logic d_full;                          // a tile is decided, but the packer has not got it
    logic [2:0] raw_quad;
    victim_t raw_v;
    logic [1:0] c_tiles;                   // between here and the end of the packer
    wire c0_go = vq_valid && !raw_wait && (c0_pair != 2'd3 || c_tiles != 2'd2);
    assign vq_pop = c0_go && c0_pair == 2'd3;
    wire [1:0] read_buffer = raw_wait ? raw_v.buffer : vq.buffer;
    wire read_row = raw_wait ? raw_quad[2] : c0_pair[1];
    wire [3:0][127:0] buffer_row = {buf3[{read_buffer, read_row}], buf2[{read_buffer, read_row}], buf1[{read_buffer, read_row}], buf0[{read_buffer, read_row}]};
    typedef logic signed [28:0] pred_t;
    wire signed [24:0] gx0 = 25'(cornerx[vq.buffer]) - 25'(corner0[vq.buffer]);
    wire signed [24:0] gy0 = 25'(cornery[vq.buffer]) - 25'(corner0[vq.buffer]);
    function automatic pred_t times(input logic signed [24:0] g, input logic [1:0] n);     // 2 n g
        return (n[0] ? pred_t'(g) <<< 1 : '0) + (n[1] ? pred_t'(g) <<< 2 : '0);
    endfunction
    logic c1_valid, c2_valid, c3_valid, c4_valid;
    logic [1:0] c1_pair, c2_pair, c3_pair, c4_pair;
    logic [1:0][127:0] c1_data, c2_data;
    logic [7:0] c1_s, c2_s;
    logic signed [24:0] gx1, gy1;
    pred_t c1_base [2];
    pred_t c2_pred [8];
    logic signed [25:0] c3_diff [8];
    logic [7:0] c3_same;
    logic [3:0][23:0] c3_max;
    logic [1:0][23:0] c4_max;
    logic [159:0] low;                     // of the differences
    logic [255:0] high;
    logic fits5, fits13, same;
    logic [23:0] c_max, c1_z0, c2_z0, c3_z0, c4_z0;
    logic signed [24:0] gx2, gy2, gx3, gy3, gx4, gy4;
    logic [7:0] c3_s, c4_s;
    victim_t c1_v, c2_v, c3_v, c4_v;
    function automatic logic [23:0] larger(input logic [23:0] a, input logic [23:0] b);
        return a > b ? a : b;
    endfunction
    logic decided;
    always_ff @(posedge clk) begin
        if (c0_go) c0_pair <= c0_pair + 1'b1;
        c1_valid <= c0_go;
        c1_pair <= c0_pair;
        c1_data <= c0_pair[0] ? buffer_row[3:2] : buffer_row[1:0];
        c1_s <= corners[vq.buffer];
        c1_z0 <= corner0[vq.buffer];
        {gx1, gy1} <= {gx0, gy0};
        for (int q = 0; q < 2; q++)
            c1_base[q] <= pred_t'({3'b0, corner0[vq.buffer], 2'b0}) + times(gx0, {c0_pair[0], 1'(q)}) + (c0_pair[1] ? pred_t'(gy0) <<< 2 : '0);
        c1_v <= vq;

        {c2_valid, c2_pair, c2_data, c2_s, c2_z0, gx2, gy2, c2_v} <= {c1_valid, c1_pair, c1_data, c1_s, c1_z0, gx1, gy1, c1_v};
        for (int p = 0; p < 8; p++)
            c2_pred[p] <= c1_base[p / 4] + (p[0] ? pred_t'(gx1) : '0) + (p[1] ? pred_t'(gy1) <<< 1 : '0);

        {c3_valid, c3_pair, c3_s, c3_z0, gx3, gy3, c3_v} <= {c2_valid, c2_pair, c2_s, c2_z0, gx2, gy2, c2_v};
        for (int p = 0; p < 8; p++) begin
            c3_diff[p] <= $signed({2'b0, c2_data[p / 4][32*(p % 4) +: 24]}) - 26'(c2_pred[p] >>> 2);
            c3_same[p] <= c2_data[p / 4][32*(p % 4) + 24 +: 8] == c2_s;
        end
        for (int q = 0; q < 4; q++) c3_max[q] <= larger(c2_data[q / 2][64*(q % 2) +: 24], c2_data[q / 2][64*(q % 2) + 32 +: 24]);

        {c4_valid, c4_pair, c4_s, c4_z0, gx4, gy4, c4_v} <= {c3_valid, c3_pair, c3_s, c3_z0, gx3, gy3, c3_v};
        if (c3_valid) begin
            automatic logic a5, a13;
            a5 = 1'b1;
            a13 = 1'b1;
            for (int p = 0; p < 8; p++) begin
                a5 &= c3_diff[p][25:4] == '0 || &c3_diff[p][25:4];
                a13 &= c3_diff[p][25:12] == '0 || &c3_diff[p][25:12];
                low[5*{c3_pair, 3'(p)} +: 5] <= c3_diff[p][4:0];
                high[8*{c3_pair, 3'(p)} +: 8] <= c3_diff[p][12:5];
            end
            fits5 <= a5 && (c3_pair == 0 || fits5);
            fits13 <= a13 && (c3_pair == 0 || fits13);
            same <= &c3_same && (c3_pair == 0 || same);
        end
        for (int q = 0; q < 2; q++) c4_max[q] <= larger(c3_max[2*q], c3_max[2*q + 1]);
        if (c4_valid) c_max <= c4_pair == 0 ? larger(c4_max[0], c4_max[1]) : larger(c_max, larger(c4_max[0], c4_max[1]));
        decided <= c4_valid && c4_pair == 2'd3;
        if (reset) {c1_valid, c2_valid, c3_valid, c4_valid, decided, c0_pair} <= '0;
    end
    // A clock after a tile's last pair was collected its results are taken
    // over. They stay until the packer is free.
    victim_t d_v;
    logic [23:0] d_z0;
    logic signed [24:0] d_gx, d_gy;
    logic [7:0] d_s;
    logic d_fits5, d_fits13;
    logic [159:0] d_low;
    logic [255:0] d_high;
    wire deciding = d_full && !pack_busy && !raw_wait;
    wire tile_out;
    always_ff @(posedge clk) begin
        if (c4_valid && c4_pair == 2'd3) begin
            {d_v, d_z0, d_gx, d_gy, d_s} <= {c4_v, c4_z0, gx4, gy4, c4_s};
            d_fits5 <= fits5 && same;
            d_fits13 <= fits13 && same;
            {d_low, d_high} <= {low, high};
            d_full <= 1'b1;
        end else if (deciding) d_full <= 1'b0;
        c_tiles <= c_tiles + 2'(vq_pop) - 2'(tile_out);
        if (reset) {d_full, c_tiles} <= '0;
    end
    wire pack = deciding && d_v.info.hiz && !raw_only && d_fits13;
    logic [511:0] packed_lines;
    logic [2:0] pack_left;                 // lines
    logic [1:0] pack_line;
    victim_t pack_v;
    logic [7:0] raw_todo;
    // (c_max is the tile's in the clock of `decided`)
    logic [23:0] d_max;
    always_ff @(posedge clk) if (decided) d_max <= c_max;
    assign done_we = deciding && d_v.info.hiz;
    assign done_index = d_v.index;
    assign done_state = {pack ? (d_fits5 ? SMALL : MEDIUM) : RAW, decided ? c_max[23:10] : d_max[23:10]};
    always_comb begin
        raw_quad = '0;
        for (int i = 7; i >= 0; i--) if (raw_todo[i]) raw_quad = 3'(i);
    end
    wire [7:0] raw_rest = raw_todo & (raw_todo - 8'd1);
    wire wr_go = wr_valid && wr_ready;
    assign wr_valid = pack_busy || raw_wait;
    assign wr_sel = '1;
    assign wr_line = pack_busy ? {21'(pack_v.info.base + 21'(pack_v.index)), 1'b0, pack_line} : {21'(raw_v.info.base + 21'(raw_v.index)), raw_quad};
    assign wr_data = pack_busy ? packed_lines[127:0] : buffer_row[raw_quad[1:0]];
    assign tile_out = wr_go && wr_mark;
    assign wr_mark = pack_busy ? pack_left == 3'd1 : raw_rest == 0;
    assign buffer_freed = pack || (wr_go && !pack_busy && raw_rest == 0);
    always_ff @(posedge clk) begin
        if (wr_go && pack_busy) begin
            packed_lines <= packed_lines >> 128;
            pack_line <= pack_line + 1'b1;
            pack_left <= pack_left - 1'b1;
            if (pack_left == 3'd1) pack_busy <= 1'b0;
        end
        if (wr_go && !pack_busy) begin
            raw_todo <= raw_rest;
            if (raw_rest == 0) raw_wait <= 1'b0;
        end
        if (pack) begin
            packed_lines <= {d_high, 14'b0, d_low, d_s, d_gy, d_gx, d_z0};
            pack_line <= '0;
            pack_left <= d_fits5 ? 3'd2 : 3'd4;
            pack_busy <= 1'b1;
            pack_v <= d_v;
        end else if (deciding) begin
            raw_v <= d_v;
            raw_todo <= d_v.info.raw ? d_v.dirty : 8'hff;
            raw_wait <= 1'b1;
        end
        if (reset) {pack_busy, raw_wait} <= '0;
    end
    wire [$clog2(OUT)-1:0] marked_leave;
    g3d_fifo #(.W($clog2(OUT)), .DEPTH(OUT)) written (
        .clk, .reset, .push(wr_go && wr_mark), .din(pack_busy ? pack_v.leave : raw_v.leave), .pop(wr_marked), .dout(marked_leave), .valid(), .full(), .count()
    );
    always_comb begin
        left = '0;
        if (wr_marked) left[marked_leave] = 1'b1;
        if (v_skip) left[jq.leave] = 1'b1;
    end
    assign drained = !mq_valid && ms == M_IDLE && !jq_valid && leaving == '0;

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
    // First the lines of a compressed tile
    logic l_valid;
    fill_t l;
    logic [511:0] l_lines;
    logic [1:0] l_count;
    logic x_valid;                         // the tile that is being unpacked
    fill_t x;
    logic [511:0] x_lines;
    logic [2:0] x_quad;                    // the first of this step
    wire l_go;
    wire l_room = !l_valid || l_go;
    wire l_direct = fq.state == CLEARED || fq.state == RAW;
    wire raw_owner = (x_valid && x.state == RAW) || (l_valid && l.state == RAW);      // the lines are its own
    wire l_take = fq_valid && !l_direct && !l_valid && !raw_owner && line_valid;
    wire l_last = l_count == (fq.state == SMALL ? 2'd1 : 2'd3);
    assign fq_pop = (fq_valid && l_direct && !l_valid) || (l_take && l_last);
    wire x_adv;                            // the unpacker's pipeline moves
    wire x_step = x_valid && x_adv && (x.state != RAW || line_valid);
    wire x_end = x_step && (x.state == RAW ? x_quad == 3'd7 : x.state == CLEARED ? x_quad[2] : x_quad == 3'd6);
    assign l_go = l_valid && (!x_valid || x_end);
    wire x_line = x_step && x.state == RAW;
    assign line_pop = l_take || x_line;
    always_ff @(posedge clk) begin
        if (l_go) l_valid <= 1'b0;
        if (l_take) begin
            l_lines[128*l_count +: 128] <= line;
            l_count <= l_last ? '0 : l_count + 1'b1;
        end
        if (fq_pop) begin
            l_valid <= 1'b1;
            l <= fq;
        end
        if (x_step) x_quad <= x_quad + (x.state == CLEARED ? 3'd4 : x.state == RAW ? 3'd1 : 3'd2);
        if (x_end) x_valid <= 1'b0;
        if (l_go) begin
            x_valid <= 1'b1;
            x <= l;
            x_lines <= l_lines;
            x_quad <= '0;
        end
        if (reset) {l_valid, l_count, x_valid} <= '0;
    end
    // 1 the plane at the quads   2 at the pixels   3 and the difference: to the banks.
    // Lines that were not compressed are collected in pairs.
    wire signed [24:0] xgx = x_lines[48:24], xgy = x_lines[73:49];
    logic u1_valid, u2_valid;
    typedef struct packed {
        fill_t f;
        logic [1:0] pair;
        logic last;
    } unpack_t;
    unpack_t u1, u2, u3;
    pred_t u1_base [2];
    pred_t u2_pred [8];
    logic signed [24:0] u1_gx, u1_gy;
    logic [7:0][12:0] u1_diff, u2_diff;
    logic [1:0][127:0] u1_raw, u2_raw;
    logic [7:0] u1_s, u2_s;
    logic [127:0] first_line;
    assign x_adv = !d_valid || d_room;
    assign d_all = u3.f.state == CLEARED;
    assign d_pair = u3.pair;
    assign d_slot = u3.f.slot;
    always_ff @(posedge clk) begin
        if (x_adv) begin
            u1_valid <= x_step && (x.state != RAW || x_quad[0]);
            u1 <= '{f: x, pair: x_quad[2:1], last: x_end};
            for (int q = 0; q < 2; q++)
                u1_base[q] <= pred_t'({3'b0, x_lines[23:0], 2'b0}) + times(xgx, {x_quad[1], 1'(q)}) + (x_quad[2] ? pred_t'(xgy) <<< 2 : '0);
            {u1_gx, u1_gy, u1_s} <= {xgx, xgy, x_lines[81:74]};
            if (x_step) first_line <= line;
            u1_raw <= x.state == CLEARED ? {8{clear_value}} : {line, first_line};
            for (int p = 0; p < 8; p++) begin
                automatic logic [4:0] lo;
                automatic logic [7:0] hi;
                lo = x_lines[82 + 5*{x_quad[2:1], 3'(p)} +: 5];
                hi = x_lines[256 + 8*{x_quad[2:1], 3'(p)} +: 8];
                u1_diff[p] <= {x.state == MEDIUM ? hi : {8{lo[4]}}, lo};
            end
            {u2_valid, u2, u2_diff, u2_raw, u2_s} <= {u1_valid, u1, u1_diff, u1_raw, u1_s};
            for (int p = 0; p < 8; p++)
                u2_pred[p] <= u1_base[p / 4] + (p[0] ? pred_t'(u1_gx) : '0) + (p[1] ? pred_t'(u1_gy) <<< 1 : '0);
            {d_valid, u3} <= {u2_valid, u2};
            for (int p = 0; p < 8; p++)
                d_data[p / 4][32*(p % 4) +: 32] <= !u2.f.state[1] ? u2_raw[p / 4][32*(p % 4) +: 32] : {u2_s, 24'(u2_pred[p] >>> 2) + 24'($signed(u2_diff[p]))};
        end
        if (reset) {u1_valid, u2_valid, d_valid} <= '0;
    end
    assign info_we = d_valid && d_room && u3.last;
    assign info_slot = u3.f.slot;
    assign info_new = '{raw: u3.f.state == RAW, hiz: u3.f.hiz, base: u3.f.base};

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
    logic [3:0][5:0] fills;                // that have arrived in each bank, but not been waited for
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
    wire tile_there = tq_valid && (!tq.miss || (fills[0] != 0 && fills[1] != 0 && fills[2] != 0 && fills[3] != 0));
    wire dummy_pop = tile_there && tq.dummy;
    assign tq_pop = tile_there && (tq.dummy || q_next);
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
            out3 <= z2[35:34] == 2'b01 && z2[33:16] != 0 && !form2.wide16;
            z4 <= neg3 ? '0 : over3 ? '1 : z3[33:10];
            a4 <= neg3 ? '0 : over3 ? {16{!form3.float}} : !form3.float ? z3[33:18] : zero3 ? 16'hf000 : {zeros3, ~shifted[30:19]};
            below4 <= form3.float && !neg3 && !over3;
            z5 <= z4;
            s5 <= 18'(a4) + 18'(form4.bias) + 18'({1'b0, below4 && a4 != 16'hffff});
            d6_z[i] <= !form5.wide16 ? z5 : {s5[17] ? 16'h0000 : s5[16] ? 16'hffff : s5[15:0], 8'h00};
        end
    end
    wire iq_valid, issue;
    wire side_t iq;
    wire [3:0][23:0] iq_z;
    side_t iq_in;
    always_comb begin
        iq_in = g6;
        iq_in.cov = g6.cov & ~d6_out;
    end
    g3d_fifo #(.W($bits(side_t) + 96), .DEPTH(16)) depths (
        .clk, .reset, .push(gv), .din({iq_in, d6_z}), .pop(issue), .dout({iq, iq_z}), .valid(iq_valid), .full(), .count()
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
            q_valid <= tq_pop && !tq.dummy;
            q0 <= tq;
            {q_dx, q_dy} <= planes_b[tq.t.tri_id][71:0];
            q_form <= tq_form;
            q_todo <= tq_quads;
        end else if (d_go) q_todo <= q_rest;
        for (int b = 0; b < 4; b++) fills[b] <= fills[b] + 6'(dq_last[b]) - 6'(tq_pop && tq.miss);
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
    wire rule_t iq_rule;
    g3d_table #(.W($bits(rule_t)), .DEPTH(CTX)) contexts_c (.clk, .we(ctx_we), .wa(ctx_id), .d(rule_in), .ra(iq.ctx), .q(iq_rule));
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
    (* ram_style = "distributed" *) logic [11:0] quad_late [512];
    wire [8:0] late_hash = {iq.slot[7:2] ^ {4'b0, iq.slot[1:0]}, iq.n};
    wire [11:0] q_late_age = late_issued - quad_late[late_hash];
    wire locked = late_out != 0 && q_late_age < late_out;
    wire [4:0] oq_count;
    wire [2:0] r_flying = 3'(rv[1]) + 3'(rv[2]) + 3'(rv[3]) + 3'(rv[4]) + 3'(rv[5]);
    wire oq_room = oq_count + 5'(r_flying) < 5'd15;
    wire [4:0] ack_count;
    wire late_room = late_out < 12'd500 && ack_count < 5'd4;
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
        w_data = test_writes ? r5_new : late_q[127:0];
        w_valid = test_writes || (late_go && w_mask != 0);
    end
    always_ff @(posedge clk) begin
        if (emit_late) begin
            quad_late[{r5.s.slot[7:2] ^ {4'b0, r5.s.slot[1:0]}, r5.s.n}] <= late_issued + 1'b1;
            slot_late[r5.s.slot] <= late_issued + 1'b1;
        end
        late_issued <= late_issued + 12'(emit_late);
        late_done <= late_done + 12'(late_go);
        tile_done <= tile_done + 12'(rv[5] && r5.s.tile_end) + 12'(dummy_pop);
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
