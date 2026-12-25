// The colour buffer. Its cache has 32 sectors of 512 bytes: 4 rows of 8
// lines, 64x4 pixels of 16 bits or 32x4 of 32. A sector is looked up when a
// quad has passed the depth test, long before its colour is known, so that
// what blending needs has arrived by then and what a sector held before is
// on its way out.
//
// Without blending nothing is read. The cache knows for every byte whether
// it was written, and memory gets just these. A sector goes out row by row,
// in runs of up to 8 lines, as the rows lie in different pages of the DDR3.
//
//   quads from the depth test > tags > [texturing, combiners] > test, blend, write
module g3d_color #(
    parameter bit FULL = 1                 // otherwise only 565, and the Voodoo's dither
) (
    input  wire clk, reset,
    input  wire quad_valid,
    input  wire g3d_pkg::quad_t quad,
    output wire quad_ready,
    output wire cquad_valid,
    output wire g3d_pkg::cquad_t cquad,
    input  wire cquad_ready,
    input  wire pixel_valid,
    input  wire g3d_pkg::pixel_t pixel,
    output wire pixel_ready,
    input  wire ctx_we,
    input  wire [g3d_pkg::CTXW-1:0] ctx_id,
    input  wire g3d_pkg::rstate_t ctx,
    output logic ctx_free,                 // a marker has come through
    output logic late_valid,               // to the depth unit
    output logic [3:0] late_mask,
    input  wire flush_start,
    output wire flush_done,
    output logic rd_valid,
    input  wire rd_ready,
    output logic [27:4] rd_line,
    output logic [4:0] rd_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    output wire wr_valid,
    input  wire wr_ready,
    output g3d_pkg::write_t wr,
    input  wire wr_marked,
    output wire looked_up, missed,         // for the counters: a quad has its slot, one is given out
    output wire idle
);
    import g3d_pkg::*;
    localparam int SECTORS = 32;

    surface_t surface;                     // the same for all quads: it only changes after a flush
    wire rstate_t ctx_in = r_part(ctx, FULL);
    always_ff @(posedge clk) if (ctx_we) surface <= ctx_in.surface;

    // =============================================================== tags
    typedef struct packed {
        logic [8:0] ty;
        logic [5:0] sx;
    } sector_t;
    sector_t tag [SECTORS];
    logic [SECTORS-1:0] tag_valid, used;
    // 1: compare
    logic c1_valid, c2_valid;
    quad_t c1, c2;
    logic c1_color, c1_blend, c2_color, c2_blend;
    sector_t c1_sector, c2_sector;
    logic [3:0] c1_at, c2_at;              // {lower rows, line}
    logic [SECTORS-1:0] match2;
    wire c2_go;
    wire c2_room = !c2_valid || c2_go;
    wire c1_room = !c1_valid || c2_room;
    logic flushing;
    assign quad_ready = c1_room && !flushing;
    wire rstate_t qc_q;
    wire rstate_t qc = r_part(qc_q, FULL);
    g3d_table #(.W($bits(rstate_t)), .DEPTH(CTX)) contexts_a (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(quad.ctx), .q(qc_q));
    wire allocate;
    wire [4:0] victim;
    always_ff @(posedge clk) begin
        if (c1_room) begin
            c1_valid <= quad_valid && quad_ready;
            c1 <= quad;
            c1_color <= quad.cov != 0 && !quad.marker && qc.mask != 0;
            c1_blend <= qc.blend;
            c1_sector <= {quad.qy[9:1], qc.surface.wide ? quad.qx[9:4] : {1'b0, quad.qx[9:5]}};
            c1_at <= {quad.qy[0], qc.surface.wide ? quad.qx[3:1] : quad.qx[4:2]};
        end
        if (c2_room) begin
            c2_valid <= c1_valid;
            {c2, c2_color, c2_blend, c2_sector, c2_at} <= {c1, c1_color, c1_blend, c1_sector, c1_at};
            for (int i = 0; i < SECTORS; i++) match2[i] <= tag_valid[i] && tag[i] == c1_sector;
        end else if (allocate) match2 <= SECTORS'(1) << victim;
        if (reset) {c1_valid, c2_valid} <= '0;
    end

    // 2: the slot, new if need be
    logic [4:0] hit_slot;
    always_comb begin
        hit_slot = '0;
        for (int i = 0; i < SECTORS; i++) if (match2[i]) hit_slot |= 5'(i);
    end
    wire hit = |match2;
    // Lines (pairs of rows) that hold something, and those that were read.
    // Blending in a line that was written without being read first sends the
    // sector out and starts anew.
    (* ram_style = "distributed" *) logic [15:0] touched [SECTORS], filled [SECTORS];
    wire [15:0] touched_q = touched[hit_slot], filled_q = filled[hit_slot];
    wire want = c2_blend && !filled_q[c2_at];
    wire clash = hit && want && touched_q[c2_at];
    logic [4:0] hand;                      // victims in turn, except for sectors used since the last round
    assign victim = clash ? hit_slot : hand;
    wire out_room, evict_room;
    // The fill that is being collected: the lines of a sector
    logic g_valid;
    logic [4:0] g_slot;
    sector_t g_sector;
    logic [15:0] g_lines;
    logic [3:0] g_idle;
    logic [NW-1:0] fills_asked, evicts_asked;              // so many
    wire fill_room;
    wire g_other = g_valid && g_slot != hit_slot;
    wire g_other_wants;
    wire need_new;
    wire g_send = g_valid && fill_room && (g_other_wants || g_idle >= 4'd7 || (g_lines == '1) || need_new);
    assign g_other_wants = c2_valid && c2_color && hit && want && g_other;
    assign need_new = c2_valid && c2_color && (!hit || clash);
    assign allocate = need_new && !g_valid && evict_room && (clash || !used[hand]);
    assign c2_go = c2_valid && out_room && (!c2_color || (hit && !clash && !(want && (g_other || g_send))));
    wire c2_uses = c2_go && c2_color;
    wire c2_wants = c2_uses && want;
    wire [NW-1:0] fill_number = fills_asked + NW'(c2_wants || (g_valid && c2_blend));
    logic [15:0] quad_seq, quads_through;  // of quads with colour
    (* ram_style = "distributed" *) logic [15:0] last_use [SECTORS];
    initial for (int i = 0; i < SECTORS; i++) last_use[i] = '0;
    wire [15:0] victim_age = quad_seq - last_use[victim];

    typedef enum logic [1:0] {F_IDLE, F_SECTORS, F_DRAIN, F_RESET} flush_t;
    flush_t fstate;
    logic flush_asked;                     // while the marks are cleared after a reset
    logic [8:0] f_line;
    logic [4:0] f_slot;
    assign flushing = fstate != F_IDLE;
    typedef struct packed {
        logic [4:0] slot;
        sector_t sector;
        logic unused;
        logic [15:0] after;
        logic [15:0] lines;                // pairs of rows that hold something
    } evict_t;
    evict_t evict_in;
    wire f_evict = fstate == F_SECTORS && evict_room && tag_valid[f_slot];
    wire evict_push = (allocate && tag_valid[victim]) || f_evict;
    always_comb begin
        evict_in = '{slot: victim, sector: tag[victim], unused: victim_age >= 16'd1024, after: last_use[victim], lines: clash && !flushing ? touched_q : touched[flushing ? f_slot : hand]};
        if (f_evict) {evict_in.slot, evict_in.sector, evict_in.unused, evict_in.after} = {f_slot, tag[f_slot], 1'b1, 16'd0};
    end
    always_ff @(posedge clk) begin
        if (allocate) begin
            tag[victim] <= c2_sector;
            tag_valid[victim] <= 1'b1;
            used[victim] <= 1'b1;
        end
        if (need_new && !clash && !g_valid && evict_room) begin
            hand <= hand + 1'b1;
            if (used[hand]) used[hand] <= 1'b0;
        end
        if (c2_uses) begin
            used[hit_slot] <= 1'b1;
            last_use[hit_slot] <= quad_seq + 1'b1;
            quad_seq <= quad_seq + 1'b1;
        end
        if (allocate || c2_uses) begin
            touched[allocate ? victim : hit_slot] <= allocate ? '0 : touched_q | (16'd1 << c2_at);
            filled[allocate ? victim : hit_slot] <= allocate ? '0 : filled_q | (16'(want) << c2_at);
        end
        evicts_asked <= evicts_asked + NW'(evict_push);
        // Collecting
        g_idle <= c2_wants ? '0 : g_idle + 4'(!(&g_idle));
        if (g_send) begin
            g_valid <= 1'b0;
            fills_asked <= fills_asked + 1'b1;
        end
        if (c2_wants) begin
            g_valid <= 1'b1;
            {g_slot, g_sector} <= {hit_slot, c2_sector};
            g_lines <= (g_valid ? g_lines : 16'd0) | (16'd1 << c2_at);
        end
        case (fstate)
            F_IDLE: if (flush_start) fstate <= F_SECTORS;
            F_SECTORS: if (evict_room || !tag_valid[f_slot]) begin
                tag_valid[f_slot] <= 1'b0;
                f_slot <= f_slot + 1'b1;
                if (&f_slot) fstate <= F_DRAIN;
            end
            F_DRAIN: if (flush_done) fstate <= F_IDLE;
            default: begin
                f_line <= f_line + 1'b1;
                if (&f_line) fstate <= flush_asked || flush_start ? F_SECTORS : F_IDLE;
            end
        endcase
        flush_asked <= fstate == F_RESET && (flush_asked || flush_start);
        if (reset) begin
            {tag_valid, used, hand, g_valid, fills_asked, evicts_asked, quad_seq, f_slot, f_line, flush_asked} <= '0;
            fstate <= F_RESET;
        end
    end
    // The tags run ahead of the pixels by more than the memory takes to answer.
    localparam int AHEAD = 256;
    logic out_push;
    cquad_t out_in;
    always_ff @(posedge clk) begin
        out_push <= c2_go && !reset;
        out_in <= cquad_t'{q: c2, color: c2_color, slot: hit_slot, filled: c2_blend || filled_q[c2_at], evict: evicts_asked, fill: fill_number};
    end
    wire [$clog2(AHEAD):0] out_count;
    logic out_has_room;
    assign out_room = out_has_room;
    always_ff @(posedge clk) out_has_room <= out_count < ($clog2(AHEAD)+1)'(AHEAD - 4);
    g3d_bfifo #(.W($bits(cquad_t)), .DEPTH(AHEAD)) out_queue (
        .clk, .reset, .push(out_push), .din(out_in),
        .pop(cquad_ready), .dout(cquad), .valid(cquad_valid), .count(out_count)
    );

    // =============================================================== banks
    // A bank has the even rows, the other the odd ones: {slot, lower rows,
    // line}. Every byte has a bit that tells whether it differs from memory.
    logic e_read;                          // the evictor's
    logic [8:0] e_addr;
    logic p_read;
    logic [8:0] p_addr;
    logic [1:0][8:0] bank_wa;
    logic [1:0][15:0] bank_en;
    logic [1:0][127:0] bank_wd;
    logic [1:0][15:0] bank_dirty;
    wire [1:0][143:0] bank_q;
    for (genvar b = 0; b < 2; b++) begin : bank
        wire [143:0] d;
        for (genvar i = 0; i < 16; i++) assign d[9*i +: 9] = {bank_dirty[b][i], bank_wd[b][8*i +: 8]};
        g3d_lane_ram #(.LANES(16), .W(9), .DEPTH(512)) ram (.clk, .we(bank_en[b]), .wa(bank_wa[b]), .d, .ra(p_read ? p_addr : e_addr), .q(bank_q[b]));
    end
    // Lines that pixels have written since their sector was given out: the
    // first write also sets the bytes it does not have to unwritten. The
    // pixels mark a line and the evictor takes the mark away, each in a memory
    // of its own: a line has a mark where the two differ.
    logic w10;
    logic [8:0] addr10;
    logic [1:0][15:0] en10;
    wire [1:0] marked10, marked_e;
    logic e_read_bank;
    for (genvar b = 0; b < 2; b++) begin : marks
        (* ram_style = "distributed" *) logic given [512], taken [512];
        initial for (int i = 0; i < 512; i++) {given[i], taken[i]} = '0;
        wire [8:0] at = fstate == F_RESET ? f_line : e_addr;
        assign marked10[b] = given[addr10] != taken[addr10];
        assign marked_e[b] = given[at] != taken[at];
        always_ff @(posedge clk) begin
            if (w10 && en10[b] != 0) given[addr10] <= !taken[addr10];
            if (fstate == F_RESET || (e_read && e_read_bank == 1'(b))) taken[at] <= given[at];
        end
    end

    // =============================================================== evict
    localparam int ED = 8;
    wire eq_valid;
    wire evict_t eq;
    logic eq_pop;
    logic [NW-1:0] evicts_through;
    logic [ED-1:0] leaving;                // from the queue until all is written
    sector_t leaving_sector [ED];
    logic [2:0] leave_in, leave_out;
    logic eq_push;
    evict_t eq_in;
    always_ff @(posedge clk) begin
        eq_push <= evict_push && !reset;
        eq_in <= evict_in;
    end
    assign evict_room = !leaving[leave_in];         // the queue has a place for each
    g3d_fifo #(.W($bits(evict_t)), .DEPTH(ED)) evict_queue (
        .clk, .reset, .push(eq_push), .din(eq_in), .pop(eq_pop), .dout(eq), .valid(eq_valid), .full(), .count()
    );
    typedef enum logic [2:0] {E_IDLE, E_ADDRESS, E_LINES, E_ROW, E_LAST} estate_t;
    estate_t es;
    logic [1:0] e_row;
    logic [7:0] e_todo;
    logic [27:4] e_base;
    (* use_dsp = "yes" *) logic [23:0] e_product;
    wire [15:0] e_distance = eq.after - quads_through;
    wire e_through = eq.unused || e_distance == 0 || e_distance[15];
    logic [2:0] e_line;
    always_comb begin
        e_line = '0;
        for (int i = 7; i >= 0; i--) if (e_todo[i]) e_line = 3'(i);
    end
    wire [7:0] e_rest = e_todo & (e_todo - 8'd1);
    wire [5:0] eo_count;
    wire e_room = eo_count < 6'd28;
    assign e_addr = {eq.slot, e_row[1], e_line};
    assign e_read = es == E_LINES && e_todo != 0 && e_room && !p_read;
    assign e_read_bank = e_row[0];
    typedef struct packed {
        logic [27:4] line;
        logic odd, holds, last;
    } eside_t;
    eside_t es1, es2;
    logic e1, e2;
    always_ff @(posedge clk) begin
        e_product <= {eq.sector.ty, 2'b0} * surface.pitch;
        eq_pop <= 1'b0;
        case (es)
            E_IDLE: if (eq_valid && !eq_pop && e_through) es <= E_ADDRESS;
            E_ADDRESS: begin
                e_base <= surface.base + e_product + {eq.sector.sx, 3'b0};
                e_row <= '0;
                es <= E_ROW;
            end
            E_ROW: begin
                e_todo <= eq.lines[8*e_row[1] +: 8];
                es <= E_LINES;
            end
            E_LINES: begin
                if (e_read) e_todo <= e_rest;
                if (e_todo == 0 || (e_read && e_rest == 0)) begin
                    e_base <= e_base + 24'(surface.pitch);
                    e_row <= e_row + 1'b1;
                    es <= e_row == 2'd3 ? E_LAST : E_ROW;
                    if (e_row == 2'd3) eq_pop <= 1'b1;
                end
            end
            default: if (e_room) es <= E_IDLE;      // the mark goes into the queue
        endcase
        e1 <= e_read || (es == E_LAST && e_room);
        es1 <= '{line: e_base + 24'(e_line), odd: e_row[0], holds: marked_e[e_row[0]], last: es == E_LAST};
        {e2, es2} <= {e1, es1};
        if (eq_pop) evicts_through <= evicts_through + 1'b1;
        if (evict_push) begin
            leaving[leave_in] <= 1'b1;
            leaving_sector[leave_in] <= evict_in.sector;
            leave_in <= leave_in + 1'b1;
        end
        if (wr_marked) begin
            leaving[leave_out] <= 1'b0;
            leave_out <= leave_out + 1'b1;
        end
        if (reset) begin
            es <= E_IDLE;
            {eq_pop, evicts_through, leaving, leave_in, leave_out, e1, e2} <= '0;
        end
    end
    wire write_t eo;
    write_t eo_in;
    always_comb begin
        automatic logic [143:0] q;
        q = bank_q[es2.odd];
        eo_in.line = es2.line;
        eo_in.mark = es2.last;
        for (int i = 0; i < 16; i++) begin
            eo_in.data[8*i +: 8] = q[9*i +: 8];
            eo_in.sel[i] = q[9*i + 8] && es2.holds && !es2.last;
        end
    end
    g3d_fifo #(.W($bits(write_t)), .DEPTH(32)) evict_out (
        .clk, .reset, .push(e2 && (es2.last || eo_in.sel != 0)), .din(eo_in), .pop(wr_ready), .dout(wr), .valid(wr_valid), .full(), .count(eo_count)
    );
    assign flush_done = fstate == F_DRAIN && leaving == '0 && !eq_valid && es == E_IDLE && !eq_pop;

    // ================================================================ fill
    typedef struct packed {
        logic [4:0] slot;
        sector_t sector;
        logic [15:0] lines;
        logic [NW-1:0] evict;
    } fill_t;
    wire fq_valid, fq_full;
    wire fill_t fq;
    logic fq_pop;
    assign fill_room = !fq_full;
    g3d_fifo #(.W($bits(fill_t)), .DEPTH(4)) fill_queue (
        .clk, .reset, .push(g_send), .din(fill_t'{slot: g_slot, sector: g_sector, lines: g_lines, evict: evicts_asked}), .pop(fq_pop), .dout(fq),
        .valid(fq_valid), .full(fq_full), .count()
    );
    typedef enum logic [1:0] {R_IDLE, R_ADDRESS, R_RUNS} rstate2_t;
    rstate2_t rs;
    logic [27:4] r_base;
    (* use_dsp = "yes" *) logic [23:0] r_product;
    logic [1:0] r_row;
    logic [7:0] r_todo;
    // The sector may still be on its way out. Only evictions from before the
    // fill count: a later one waits for the pixels that need the fill.
    logic r_conflict;
    logic [NW-1:0] evicts_written;
    wire [NW-1:0] r_before = fq.evict - evicts_written;
    always_ff @(posedge clk)
        if (reset) evicts_written <= '0;
        else if (wr_marked) evicts_written <= evicts_written + 1'b1;
    always_comb begin
        r_conflict = 1'b0;
        for (int i = 0; i < ED; i++) begin
            automatic logic [2:0] position;                // among those on their way
            position = 3'(i) - leave_out;
            r_conflict |= leaving[i] && leaving_sector[i] == fq.sector && !r_before[NW-1] && {{(NW-3){1'b0}}, position} < r_before;
        end
    end
    // The next run of the row
    logic [2:0] r_first;
    logic [3:0] r_length;
    logic [7:0] r_after;
    always_comb begin
        automatic logic open;
        r_first = '0;
        for (int i = 7; i >= 0; i--) if (r_todo[i]) r_first = 3'(i);
        r_length = '0;
        open = 1'b1;
        r_after = r_todo;
        for (int i = 0; i < 8; i++)
            if (4'(i) >= {1'b0, r_first}) begin
                open &= r_todo[i];
                r_length += 4'(open);
                if (open) r_after[i] = 1'b0;
            end
    end
    typedef struct packed {
        logic [4:0] slot;
        logic [1:0] row;
        logic [2:0] first;
        logic [3:0] length;
        logic last;
        logic [NW-1:0] evict;
    } run_t;
    wire run_full, run_valid;
    wire run_t run;
    logic run_pop;
    localparam int LINES = 64;             // on their way from memory
    logic [6:0] line_room;
    wire line_pop;
    wire [27:4] r_line = r_base + 24'(r_first);
    // Rows need not begin at a page: a run may have to be split.
    wire [7:0] to_page = 8'd128 - {1'b0, r_line[10:4]};
    wire splits = 8'(r_length) > to_page;
    wire [3:0] r_count = splits ? to_page[3:0] : r_length;
    wire r_ask = rs == R_RUNS && r_todo != 0 && !run_full && (!rd_valid || rd_ready) && line_room >= 7'(r_length);
    logic [7:0] r_left;
    always_comb begin
        r_left = r_after;
        if (splits) for (int i = 0; i < 8; i++) r_left[i] = r_todo[i] && 4'(i) >= {1'b0, r_first} + r_count;
    end
    wire row_end = r_todo == 0 || (r_ask && r_left == 0);
    wire r_last = r_row == 2'd3 || (r_row == 2'd1 && fq.lines[15:8] == 0);
    always_ff @(posedge clk) begin
        r_product <= {fq.sector.ty, 2'b0} * surface.pitch;
        if (rd_ready) rd_valid <= 1'b0;
        fq_pop <= 1'b0;
        case (rs)
            R_IDLE: if (fq_valid && !fq_pop && !r_conflict) rs <= R_ADDRESS;
            R_ADDRESS: begin
                r_base <= surface.base + r_product + {fq.sector.sx, 3'b0};
                r_row <= '0;
                r_todo <= fq.lines[7:0];
                rs <= R_RUNS;
            end
            default: begin
                if (r_ask) begin
                    rd_valid <= 1'b1;
                    rd_line <= r_line;
                    rd_count <= 5'(r_count);
                    r_todo <= r_left;
                end
                if (row_end) begin
                    r_row <= r_row + 1'b1;
                    r_base <= r_base + 24'(surface.pitch);
                    r_todo <= r_row == 2'd0 ? fq.lines[7:0] : fq.lines[15:8];
                    if (r_last) begin
                        rs <= R_IDLE;
                        fq_pop <= 1'b1;
                    end
                end
            end
        endcase
        line_room <= line_room - (r_ask ? 7'(r_count) : 7'd0) + 7'(line_pop);
        if (reset) begin
            rs <= R_IDLE;
            {rd_valid, fq_pop} <= '0;
            line_room <= 7'(LINES);
        end
    end
    // The end of a fill is its last run's: rows without lines come first or in the middle only,
    // as rows go in pairs.
    g3d_fifo #(.W($bits(run_t)), .DEPTH(16)) runs (
        .clk, .reset, .push(r_ask), .din(run_t'{slot: fq.slot, row: r_row, first: r_first, length: r_count, last: r_last && r_left == 0, evict: fq.evict}),
        .pop(run_pop), .dout(run), .valid(run_valid), .full(run_full), .count()
    );
    wire [127:0] line;
    wire line_valid;
    g3d_fifo #(.W(128), .DEPTH(LINES)) lines (
        .clk, .reset, .push(rsp_valid), .din(rsp_data), .pop(line_pop), .dout(line), .valid(line_valid), .full(), .count()
    );
    logic [2:0] run_at;
    wire bank_busy;                        // the pixels' write
    wire [NW-1:0] evict_gap = evicts_through - run.evict;
    wire slot_free = !evict_gap[NW-1];
    assign line_pop = run_valid && line_valid && slot_free && !bank_busy;
    assign run_pop = line_pop && 4'(run_at) + 4'd1 == run.length;
    logic [NW-1:0] fills_through;
    always_ff @(posedge clk) begin
        if (line_pop) run_at <= run_pop ? '0 : run_at + 1'b1;
        if (run_pop && run.last) fills_through <= fills_through + 1'b1;
        if (reset) {run_at, fills_through} <= '0;
    end
    wire [8:0] fill_addr = {run.slot, run.row[1], run.first + run_at};

    // ============================================================== pixels
    //   0 chosen, lines read   1 alpha test, kill   2 lines there   3 destination colours   4 factors
    //   5-8 products and sum   9 limited, dithered, packed   10 which bytes   11 collected
    // Quads of the same line that follow each other make one write, and one read.
    localparam int P = 11;
    typedef struct packed {
        logic color, blend, marker, late, same, filled;
        logic [4:0] slot;
        logic [9:0] qx, qy;
        logic [3:0] cov;
        logic [CTXW-1:0] ctx;
    } pside_t;
    logic [P:1] pv;
    pside_t ps [1:P];
    logic [3:0][3:0][7:0] p1_argb, p2_argb;
    logic [3:0] p1_kill;
    wire rstate_t pc_q;
    wire rstate_t pc = r_part(pc_q, FULL);
    g3d_table #(.W($bits(rstate_t)), .DEPTH(CTX)) contexts_b (.clk, .we(ctx_we), .wa(ctx_id), .d(ctx), .ra(pixel.c.q.ctx), .q(pc_q));
    logic hazard;
    wire [NW-1:0] p_evict_gap = evicts_through - pixel.c.evict, p_fill_gap = fills_through - pixel.c.fill;
    wire p_ready = !pixel.c.color || (!p_evict_gap[NW-1] && (!pc.blend || (!p_fill_gap[NW-1] && !hazard)));
    logic [8:0] h_addr;
    logic [3:0] h_quads;
    logic h_valid;
    wire [1:0] p_quad;
    always_comb begin
        hazard = 1'b0;
        for (int i = 1; i <= P; i++)
            hazard |= pv[i] && ps[i].color && ps[i].slot == pixel.c.slot && ps[i].qx[4:0] == pixel.c.q.qx[4:0] && ps[i].qy[0] == pixel.c.q.qy[0];
        hazard |= h_valid && h_addr == p_addr && h_quads[p_quad];
    end
    assign pixel_ready = pixel_valid && p_ready;
    assign p_quad = surface.wide ? {1'b0, pixel.c.q.qx[0]} : pixel.c.q.qx[1:0];     // in its line
    wire [2:0] p_line = surface.wide ? pixel.c.q.qx[3:1] : pixel.c.q.qx[4:2];
    wire p_needs = pixel_ready && pixel.c.color && pc.blend;
    assign p_addr = {pixel.c.slot, pixel.c.q.qy[0], p_line};
    // The line that was read for the quad in the clock before still holds what
    // this one needs, unless the line was written meanwhile.
    logic p_before;
    logic [8:0] p_addr_before;
    wire p_same = p_before && p_addr_before == p_addr;
    assign p_read = p_needs && !p_same;
    always_ff @(posedge clk) begin
        p_before <= p_needs && !(bank_busy && h_addr == p_addr) && !reset;
        p_addr_before <= p_addr;
    end
    rstate_t c1s, c2s, c3s, c4s;           // state along the way
    logic [3:0][3:0][7:0] dst3;
    logic [3:0][3:0][7:0] src3, src4, dst4;
    logic [3:0][3:0][7:0] fs4, fd4;
    // A factor f of 0 to 256 is held as f - 1 above 128: y + y[7]. So 256 - f
    // is the complement of y. What is chosen does not depend on the pixel: {of
    // the pixel's alphas, of the channel, the second one of them, complement}
    typedef struct packed {
        logic alpha, channel, second, minus;
    } choice_t;
    function automatic choice_t choice(input logic [3:0] n);
        return '{alpha: n[3:1] == 3'd2 || n[3:1] == 3'd3, channel: n[3:1] == 3'd1 || n[3:1] == 3'd4, second: n[3:1] == 3'd3 || n[3:1] == 3'd4, minus: n[0]};
    endfunction
    function automatic logic [7:0] factor(input choice_t n, input logic [7:0] s, input logic [7:0] sa, input logic [7:0] d, input logic [7:0] da);
        logic [7:0] a;
        a = (!n.alpha ? 8'd0 : n.second ? da : sa) ^ {8{n.minus}};       // the same for all channels
        return !n.channel ? a : (n.second ? d : s) ^ {8{n.minus}};
    endfunction
    choice_t src_choice, dst_choice;       // in clock 3
    logic [3:0][31:0] old2;                // as stored
    logic [1:0][127:0] old_lines, old_kept;
    always_ff @(posedge clk) old_kept <= old_lines;
    always_comb
        for (int b = 0; b < 2; b++)
            for (int k = 0; k < 16; k++) old_lines[b][8*k +: 8] = ps[2].same ? old_kept[b][8*k +: 8] : bank_q[b][9*k +: 8];
    always_comb
        for (int i = 0; i < 4; i++) begin
            automatic logic [127:0] d;
            d = old_lines[i[1]];
            old2[i] = surface.wide ? d[32*{ps[2].qx[0], i[0]} +: 32] : {16'b0, d[16*{ps[2].qx[1:0], i[0]} +: 16]};
        end
    always_ff @(posedge clk) begin
        pv <= reset ? '0 : {pv[P-1:1], pixel_ready};
        ps[1] <= '{color: pixel.c.color, blend: pc.blend, marker: pixel.c.q.marker, late: pc.late && pixel.c.q.cov != 0 && !pixel.c.q.marker,
                   slot: pixel.c.slot, qx: pixel.c.q.qx, qy: pixel.c.q.qy, cov: pixel.c.q.cov, ctx: pixel.c.q.ctx, same: p_same, filled: pixel.c.filled};
        for (int i = 2; i <= P; i++) ps[i] <= ps[i-1];
        c1s <= pc;
        p1_argb <= pixel.argb;
        p1_kill <= pixel.kill;
        for (int i = 0; i < 4; i++)
            ps[2].cov[i] <= ps[1].cov[i] && !(c1s.kill && p1_kill[i]) && (!c1s.atest || compare(c1s.afunc, p1_argb[i][3] < c1s.aref, p1_argb[i][3] == c1s.aref));
        {c2s, c3s, c4s} <= {c1s, c2s, c3s};
        p2_argb <= p1_argb;
        late_valid <= pv[2] && ps[2].late;
        late_mask <= ps[2].cov;
        // 3
        src3 <= p2_argb;
        for (int i = 0; i < 4; i++) begin
            automatic logic [31:0] o;
            o = old2[i];
            if (surface.wide) dst3[i] <= o;
            else if (surface.rgb555) dst3[i] <= {8'hff, o[14:10], o[14:12], o[9:5], o[9:7], o[4:0], o[4:2]};
            else dst3[i] <= {8'hff, o[15:11], o[15:13], o[10:5], o[10:9], o[4:0], o[4:2]};
        end
        src_choice <= choice(c2s.blend ? c2s.src : 4'd1);
        dst_choice <= choice(c2s.blend ? c2s.dst : 4'd0);
        // 4
        {src4, dst4} <= {src3, dst3};
        for (int i = 0; i < 4; i++) for (int l = 0; l < 4; l++) begin
            fs4[i][l] <= factor(src_choice, src3[i][l], src3[i][3], dst3[i][l], dst3[i][3]);
            fd4[i][l] <= factor(dst_choice, src3[i][l], src3[i][3], dst3[i][l], dst3[i][3]);
        end
    end
    rstate_t c8s;
    wire rstate_t c7s;
    g3d_delay #(.W($bits(rstate_t)), .N(3)) csd (.clk, .d(c4s), .q(c7s));
    always_ff @(posedge clk) c8s <= c7s;
    logic [3:0][3:0][7:0] res8;
    logic [3:0][3:0][3:0] take8;           // for dithering, see below
    for (genvar i = 0; i < 4; i++) begin : pixel_blend
        for (genvar l = 0; l < 4; l++) begin : channel
            logic [7:0] d5, fd5;
            // 1 to 256, or 0, in the slices' own first adder
            (* use_dsp = "yes" *) wire signed [9:0] fs = $signed({2'b0, fs4[i][l]}) + $signed({9'b0, fs4[i][l][7]});
            (* use_dsp = "yes" *) wire signed [9:0] fd = $signed({2'b0, fd5}) + $signed({9'b0, fd5[7]});
            (* use_dsp = "yes" *) logic signed [18:0] m5, m6a, sum7;
            (* use_dsp = "yes" *) logic signed [18:0] n6;
            always_ff @(posedge clk) begin
                m5 <= $signed({1'b0, src4[i][l]}) * fs;
                {d5, fd5} <= {dst4[i][l], fd4[i][l]};
                m6a <= m5 + 19'sd128;
                n6 <= $signed({1'b0, d5}) * fd;
                sum7 <= m6a + n6;
                res8[i][l] <= sum7[17:16] != 0 ? 8'hff : sum7[15:8];
                take8[i][l] <= take(sum7[17:16] != 0 ? 4'hf : sum7[15:12], c7s, l == 1);
            end
        end
    end
    // 9: packed. A channel becomes (2v - s + d) / 16 for 5 bits and
    // (4v - s + d) / 16 for 6, where d is the matrix. s makes 255 the last step:
    // for the Voodoo's dither v / 16 - v / 128 or v / 16 - v / 64, otherwise the
    // step's upper bits, and d without what is below v's own steps.
    function automatic logic [3:0] bayer(input logic [1:0] y, input logic [1:0] x);
        case ({y, x})
            4'd0: return 4'd0;
            4'd1: return 4'd8;
            4'd2: return 4'd2;
            4'd3: return 4'd10;
            4'd4: return 4'd12;
            4'd5: return 4'd4;
            4'd6: return 4'd14;
            4'd7: return 4'd6;
            4'd8: return 4'd3;
            4'd9: return 4'd11;
            4'd10: return 4'd1;
            4'd11: return 4'd9;
            4'd12: return 4'd15;
            4'd13: return 4'd7;
            4'd14: return 4'd13;
            default: return 4'd5;
        endcase
    endfunction
    function automatic logic [3:0] take(input logic [3:0] v, input rstate_t s, input logic green);       // v: bits 7-4
        if (!s.dither) return 4'd0;
        if (green && !surface.rgb555) return s.matrix ? v - 4'(v[3:2]) : {v[3:2], 2'b00};
        return s.matrix ? v - 4'(v[3]) : {v[3:1], 1'b0};
    endfunction
    logic [3:0][3:0] d8, dg8;              // of the pixels, for 5 and 6 bits
    always_ff @(posedge clk)
        for (int i = 0; i < 4; i++) begin
            automatic logic [1:0] x, y;
            automatic logic [3:0] d;
            x = {ps[7].qx[0], i[0]};
            y = {ps[7].qy[0], i[1]};
            d = !c7s.dither ? 4'd0 : c7s.matrix && c7s.two ? {y[0] ^ x[0], y[0], 2'b10} : bayer(y, x);
            d8[i] <= {d[3:1], d[0] && c7s.matrix};
            dg8[i] <= {d[3:2], c7s.matrix ? d[1:0] : 2'b00};
        end
    function automatic logic [4:0] five(input logic [7:0] v, input logic [3:0] s, input logic [3:0] d);
        return 5'(({v, 1'b0} - 9'(s) + 9'(d)) >> 4);
    endfunction
    function automatic logic [5:0] six(input logic [7:0] v, input logic [3:0] s, input logic [3:0] d);
        return 6'(({v, 2'b0} - 10'(s) + 10'(d)) >> 4);
    endfunction
    logic [3:0][31:0] out9;
    logic [3:0] mask9;
    // 10: the lines, and whether they are new
    logic [1:0][127:0] data10, data11;
    logic [1:0][15:0] en11;
    logic [1:0] fresh11;
    logic [8:0] addr11;
    logic w11;
    logic [1:0] quad11;
    // The write that is being collected
    logic [1:0] h_fresh;
    logic [1:0][15:0] h_en;
    logic [1:0][127:0] h_data;
    wire h_join = w11 && h_valid && h_addr == addr11;
    assign bank_busy = h_valid && !h_join;
    always_ff @(posedge clk) begin
        for (int i = 0; i < 4; i++) begin
            automatic logic [4:0] r, b;
            r = five(res8[i][2], take8[i][2], d8[i]);
            b = five(res8[i][0], take8[i][0], d8[i]);
            out9[i] <= surface.wide ? res8[i] :
                       surface.rgb555 ? {2{res8[i][3][7], r, five(res8[i][1], take8[i][1], d8[i]), b}} : {2{r, six(res8[i][1], take8[i][1], dg8[i]), b}};
        end
        mask9 <= surface.wide ? c8s.mask : {4{c8s.mask != 0}};
        // 10
        w10 <= pv[9] && ps[9].color && ps[9].cov != 0 && !reset;
        addr10 <= {ps[9].slot, ps[9].qy[0], surface.wide ? ps[9].qx[3:1] : ps[9].qx[4:2]};
        for (int b = 0; b < 2; b++) begin
            data10[b] <= surface.wide ? {2{out9[2*b + 1], out9[2*b]}} : {4{out9[2*b + 1][15:0], out9[2*b][15:0]}};
            for (int k = 0; k < 16; k++)
                en10[b][k] <= surface.wide ? k[3] == ps[9].qx[0] && ps[9].cov[2*b + ((k >> 2) & 1)] && mask9[k & 3] :
                                             2'(k >> 2) == ps[9].qx[1:0] && ps[9].cov[2*b + ((k >> 1) & 1)] && mask9[0];
        end
        // 11
        w11 <= w10;
        quad11 <= surface.wide ? {1'b0, ps[10].qx[0]} : ps[10].qx[1:0];
        {data11, en11, addr11} <= {data10, en10, addr10};
        for (int b = 0; b < 2; b++) fresh11[b] <= !marked10[b] && !ps[10].filled;
        // collected
        h_valid <= w11 && !reset;
        h_addr <= addr11;
        h_quads <= (h_join ? h_quads : 4'd0) | 4'(w11) << quad11;
        h_en <= h_join ? h_en | en11 : en11;
        for (int b = 0; b < 2; b++) begin
            h_fresh[b] <= fresh11[b] || (h_join && h_fresh[b]);
            for (int k = 0; k < 16; k++) if (en11[b][k] || !h_join) h_data[b][8*k +: 8] <= data11[b][8*k +: 8];
        end
        ctx_free <= pv[10] && ps[10].marker && !reset;
        quads_through <= quads_through + 16'(pv[P] && ps[P].color);
        if (reset) quads_through <= '0;
    end
    always_comb
        for (int b = 0; b < 2; b++) begin
            if (bank_busy) begin
                bank_wa[b] = h_addr;
                bank_wd[b] = h_data[b];
                bank_dirty[b] = h_en[b];
                bank_en[b] = h_en[b] == 0 ? '0 : h_fresh[b] ? '1 : h_en[b];
            end else begin
                bank_wa[b] = fill_addr;
                bank_wd[b] = line;
                bank_dirty[b] = '0;
                bank_en[b] = {16{line_pop && run.row[0] == 1'(b)}};
            end
        end
    assign looked_up = c2_uses;
    assign missed = allocate;
    assign idle = !quad_valid && !c1_valid && !c2_valid && out_count == 0 && pv == 0 && !pixel_valid && fstate == F_IDLE && !g_valid && !fq_valid && !run_valid;
endmodule
