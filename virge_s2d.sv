// S3d engine, 2D unit (databook 19.3): BitBLT (screen or image transfer
// source, colour or mono, colour or mono pattern), rectangle fill, line and
// polygon, at 8, 16 and 24 bpp, with all 256 ROPs, clipping and
// transparency.
//
// The unit works in spans: one row of a BitBLT or rectangle (split where X
// wraps at 2048), or one scan line of a line or polygon. Three units run
// concurrently, joined by small queues:
//
//   walker   steps the command's coordinates and emits span descriptors.
//   fetch    reads the span's source and destination lines into one of two
//            span slots, as runs of up to 16 lines that never cross a 2 KiB
//            DDR3 row, and only what the ROP uses. It may run a span ahead
//            of the pixel unit, unless that span's reads overlap lines a
//            span before it has not yet written (read after write).
//   pixel    walks the span's pixels in drawing order, one per clock:
//            source (screen, image data or mono), pattern, destination, ROP,
//            clip, transparency, then collects the bytes into whole lines
//            that go to memory with byte enables. The destination is never
//            read just to merge into it.
//
// Registers do not change while the unit is busy (the S3d FIFO holds the
// writes back), so the unit reads them live. Its working state (the line's
// X accumulator, the polygon edges) is its own; only PYSTART is written back
// after a polygon, so trapezoids can be chained.
module virge_s2d (
    input  wire clk, reset,
    input  wire engine_reset,
    input  wire launch,
    input  virge_pkg::s3d_regs_t regs,
    input  wire [31:0] pattern [48],
    output logic busy,
    output logic done_event,
    output logic regs_update,
    output virge_pkg::s3d_regs_t regs_out,
    // Image transfer data from the S3d FIFO.
    input  wire data_valid,
    input  wire [31:0] data,
    input  wire [3:0] data_sel,
    output logic data_ready,
    // MIU client.
    output logic req_valid,
    input  wire req_ready,
    output virge_pkg::mem_request_t req,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    input  wire write_done
);
    import virge_pkg::*;

    localparam logic [3:0] C_BITBLT = 4'd0, C_RECT = 4'd2, C_LINE = 4'd3, C_POLY = 4'd5;
    wire clear = reset || engine_reset;
    wire pixel_free;               // the pixel unit has finished its slot
    logic pixel_slot;

    // ============================================================ command
    wire [31:0] cmd = regs.cmd;
    wire [3:0] command = cmd[30:27];
    wire [7:0] rop = cmd[24:17];
    wire hc = cmd[1], de = cmd[5], ms = cmd[6], ids = cmd[7], mp = cmd[8], tp = cmd[9];
    wire [1:0] ita = cmd[11:10];
    wire [1:0] fdo = cmd[13:12];
    wire xp = cmd[25], yp = cmd[26];
    wire [1:0] bpp = cmd[4:2] == 3'd0 ? 2'd1 : cmd[4:2] == 3'd1 ? 2'd2 : 2'd3;
    // Which operands the ROP depends on (Appendix A: bit index P*4+S*2+D).
    wire uses_s = ((rop ^ (rop >> 2)) & 8'h33) != 8'h00;
    wire uses_d = ((rop ^ (rop >> 1)) & 8'h55) != 8'h00;
    wire is_blit = command == C_BITBLT;
    wire is_line = command == C_LINE;
    wire screen_source = is_blit && !ids && uses_s;

    wire [10:0] clip_l = regs.clip_lr[26:16], clip_r = regs.clip_lr[10:0];
    wire [10:0] clip_t = regs.clip_tb[26:16], clip_b = regs.clip_tb[10:0];
    wire [11:0] dest_stride = regs.stride[27:16], src_stride = regs.stride[11:0];
    wire [10:0] lxend0 = regs.lxend[26:16], lxend1 = regs.lxend[10:0];
    wire line_dir = regs.lycnt[31];

    function automatic logic [12:0] times_bpp(input logic [12:0] v, input logic [1:0] b);
        return b == 2'd1 ? v : b == 2'd2 ? {v[11:0], 1'b0} : {v[11:0], 1'b0} + v;
    endfunction
    // Byte offset of pixel X (signed) in a row; memory wraps.
    function automatic logic [21:0] x_bytes(input logic signed [12:0] x, input logic [1:0] b);
        logic [21:0] v;
        v = 22'(x);
        return b == 2'd1 ? v : b == 2'd2 ? {v[20:0], 1'b0} : {v[20:0], 1'b0} + v;
    endfunction

    // ============================================================= spans
    typedef struct packed {
        logic [11:0] n;            // pixels, 1-2048
        logic [12:0] bytes;        // n * bytes per pixel
        logic dir;                 // 1: X increases
        logic signed [12:0] x;     // first pixel drawn
        logic signed [12:0] y;
        logic [21:0] d_lo;         // byte address of the lowest destination pixel
        logic [21:0] s_lo;         // and of the lowest source pixel
        logic first_line, last_line;  // a line's first (LYCNT) and last scan line
        logic cont;                // continues the scan line of the span before
        logic row_end;             // the last span of a BitBLT row
        logic last;                // the command's last span
    } span_t;

    span_t walk_span, span_q;
    logic walk_push, push_q;
    wire span_empty;
    wire [2:0] span_count;
    span_t span_head;
    wire span_pop;
    // A register between the walker and the queue; the walker steps only
    // while the queue has room for that span and its own.
    wire walk_go = 3'(span_count + 3'(push_q)) < 3'd4;
    always_ff @(posedge clk) begin
        push_q <= !clear && walk_push;
        span_q <= walk_span;
    end
    virge_fifo #(.WIDTH($bits(span_t)), .DEPTH(4)) spans (
        .clk, .reset(clear), .push(push_q), .push_data(span_q), .full(),
        .pop(span_pop), .pop_data(span_head), .empty(span_empty), .count(span_count)
    );

    // ============================================================ walker
    typedef enum logic [2:0] {W_IDLE, W_SETUP, W_BLIT, W_LINE_A, W_LINE_B, W_POLY, W_DONE} walk_state_t;
    walk_state_t walk;
    logic [11:0] rows;             // BitBLT rows or line/polygon scan lines left
    logic [11:0] rem;              // pixels left in the BitBLT row
    logic [10:0] xd, xs;
    logic signed [12:0] yd;
    logic [21:0] row_d, row_s;     // byte address of X = 0 in the row
    logic [31:0] line_x;           // the line's X accumulator (S11.20)
    logic [31:0] edge_l, edge_r;   // polygon edges (S11.20), kept between commands
    logic [10:0] poly_y;
    logic signed [12:0] lx, lnew;  // a line's scan line, from W_LINE_A
    logic lskip, lcont;
    logic any_span;                // the command emitted a span

    // Rows start at base + Y * stride; the products are formed once per
    // command (Y is 13 bits signed, the stride 12 bits).
    logic signed [12:0] setup_y;
    logic [21:0] setup_base_d, setup_base_s;
    wire signed [25:0] product_d = setup_y * $signed({1'b0, dest_stride});
    wire signed [25:0] product_s = $signed({2'b00, regs.rsrc[10:0]}) * $signed({1'b0, src_stride});

    // BitBLT and rectangle spans.
    wire [11:0] dist_d = xp ? 12'd2048 - {1'b0, xd} : {1'b0, xd} + 12'd1;
    wire [11:0] dist_s = !screen_source ? 12'd2048 : xp ? 12'd2048 - {1'b0, xs} : {1'b0, xs} + 12'd1;
    wire [11:0] blit_n0 = rem < dist_d ? rem : dist_d;
    wire [11:0] blit_n = blit_n0 < dist_s ? blit_n0 : dist_s;
    wire [10:0] blit_low_d = xp ? xd : xd - 11'(blit_n - 12'd1);
    wire [10:0] blit_low_s = xp ? xs : xs - 11'(blit_n - 12'd1);
    wire blit_row_end = blit_n == rem;

    // Line scan line (86Box's per-line loop, which the databook formulas
    // describe): X from the accumulator, the first line clamped to LXEND0,
    // the run ending before the next line's X or past LXEND1 on the last.
    wire signed [12:0] acc_x = 13'($signed(line_x[31:20]));
    wire [31:0] next_line_x = line_x + regs.ldx;
    wire signed [12:0] next_acc_x = 13'($signed(next_line_x[31:20]));
    wire signed [12:0] end0 = $signed({2'b00, lxend0}), end1 = $signed({2'b00, lxend1});
    wire first_scan = rows == regs.lycnt[11:0];
    wire signed [12:0] clamped_x = first_scan && (line_dir ? acc_x > end0 : acc_x < end0) ? end0 : acc_x;
    wire signed [12:0] new_x = rows == 12'd1 ? (line_dir ? end1 + 13'sd1 : end1 - 13'sd1) : next_acc_x;
    wire signed [12:0] line_span = lnew - lx;
    wire [12:0] line_n = lnew == lx ? 13'd1 : line_span < 0 ? 13'(-line_span) : 13'(line_span);
    // A scan line can reach 4096 pixels (X is 12 bits signed); it goes out
    // in spans of at most 2048.
    wire line_up = lnew >= lx;
    wire line_chunk = line_n > 13'd2048;
    wire [12:0] line_part = line_chunk ? 13'd2048 : line_n;
    wire signed [12:0] line_low = line_up ? lx : lx - $signed(line_part) + 13'sd1;

    // Polygon scan line: from the left edge's X to the right edge's,
    // inclusive, either way round.
    wire signed [12:0] px0 = $signed({2'b00, edge_l[30:20]}), px1 = $signed({2'b00, edge_r[30:20]});
    wire poly_dir = px0 < px1;
    wire [12:0] poly_n = (poly_dir ? 13'(px1 - px0) : 13'(px0 - px1)) + 13'd1;
    wire signed [12:0] poly_low = poly_dir ? px0 : px1;

    always_comb begin
        walk_span = '0;
        walk_push = 1'b0;
        case (walk)
            W_BLIT: begin
                walk_span.n = blit_n;
                walk_span.bytes = times_bpp({1'b0, blit_n}, bpp);
                walk_span.dir = xp;
                walk_span.x = $signed({2'b00, xd});
                walk_span.y = yd;
                walk_span.d_lo = row_d + 22'(times_bpp({2'b00, blit_low_d}, bpp));
                walk_span.s_lo = row_s + 22'(times_bpp({2'b00, blit_low_s}, bpp));
                walk_span.row_end = blit_row_end;
                walk_span.last = blit_row_end && rows == 12'd1;
                walk_push = walk_go;
            end
            W_LINE_B: begin
                walk_span.n = line_part[11:0];
                walk_span.bytes = times_bpp(line_part, bpp);
                walk_span.dir = line_up;
                walk_span.x = lx;
                walk_span.y = yd;
                walk_span.d_lo = row_d + x_bytes(line_low, bpp);
                walk_span.first_line = first_scan;
                walk_span.last_line = rows == 12'd1;
                walk_span.cont = lcont;
                walk_span.last = rows == 12'd1 && !line_chunk;
                walk_push = walk_go && !lskip;
            end
            W_POLY: begin
                walk_span.n = poly_n[11:0];
                walk_span.bytes = times_bpp(poly_n, bpp);
                walk_span.dir = poly_dir;
                walk_span.x = px0;
                walk_span.y = $signed({2'b00, poly_y});
                walk_span.d_lo = row_d + x_bytes(poly_low, bpp);
                walk_span.last = rows == 12'd1;
                walk_push = walk_go;
            end
            default: ;
        endcase
    end

    logic walk_done;               // pulses when the walker has emitted everything
    logic [1:0] setup_step;
    always_ff @(posedge clk) begin
        walk_done <= 1'b0;
        if (clear) begin
            walk <= W_IDLE;
            edge_l <= '0;
            edge_r <= '0;
            any_span <= 1'b0;
        end else case (walk)
            W_IDLE:
                if (launch) begin
                    setup_step <= 2'd0;
                    any_span <= 1'b0;
                    case (cmd[30:27])
                        C_BITBLT, C_RECT: begin
                            setup_y <= $signed({2'b00, regs.rdest[10:0]});
                            rows <= {1'b0, regs.rwh[10:0]};
                            walk <= W_SETUP;
                        end
                        C_LINE: begin
                            setup_y <= $signed({2'b00, regs.lystart[10:0]});
                            rows <= {1'b0, regs.lycnt[10:0]};
                            line_x <= regs.lxstart;
                            walk <= W_SETUP;
                        end
                        C_POLY: begin
                            setup_y <= $signed({2'b00, regs.pystart[10:0]});
                            rows <= {1'b0, regs.pycnt[10:0]};
                            poly_y <= regs.pystart[10:0];
                            if (regs.pycnt[28]) edge_r <= regs.prxstart;
                            if (regs.pycnt[29]) edge_l <= regs.plxstart;
                            walk <= W_SETUP;
                        end
                        default: walk <= W_DONE;   // NOP; 3D commands are not built
                    endcase
                end
            W_SETUP: begin
                // Two steps: the products, then the row addresses.
                setup_step <= setup_step + 1'b1;
                if (setup_step == 2'd0) begin
                    setup_base_d <= regs.dest_base[21:0] + 22'(product_d);
                    setup_base_s <= regs.src_base[21:0] + 22'(product_s);
                end else begin
                    row_d <= setup_base_d;
                    row_s <= setup_base_s;
                    yd <= setup_y;
                    xd <= regs.rdest[26:16];
                    xs <= regs.rsrc[26:16];
                    rem <= {1'b0, regs.rwh[26:16]} + 12'd1;
                    if (rows == 12'd0)
                        walk <= W_DONE;
                    else
                        walk <= command == C_LINE ? W_LINE_A : command == C_POLY ? W_POLY : W_BLIT;
                end
            end
            W_BLIT:
                if (walk_go) begin
                    any_span <= 1'b1;
                    if (blit_row_end) begin
                        xd <= regs.rdest[26:16];
                        xs <= regs.rsrc[26:16];
                        rem <= {1'b0, regs.rwh[26:16]} + 12'd1;
                        yd <= yp ? yd + 13'sd1 : yd - 13'sd1;
                        row_d <= yp ? row_d + 22'(dest_stride) : row_d - 22'(dest_stride);
                        row_s <= yp ? row_s + 22'(src_stride) : row_s - 22'(src_stride);
                        rows <= rows - 1'b1;
                        if (rows == 12'd1) walk <= W_DONE;
                    end else begin
                        xd <= xp ? xd + 11'(blit_n) : xd - 11'(blit_n);
                        xs <= xp ? xs + 11'(blit_n) : xs - 11'(blit_n);
                        rem <= rem - blit_n;
                    end
                end
            W_LINE_A: begin
                lx <= clamped_x;
                lnew <= new_x;
                lskip <= line_dir ? clamped_x > new_x : clamped_x < new_x;
                lcont <= 1'b0;
                walk <= W_LINE_B;
            end
            W_LINE_B:
                if (!lskip && walk_go && line_chunk) begin
                    lx <= line_up ? lx + 13'sd2048 : lx - 13'sd2048;
                    lcont <= 1'b1;
                end else if (lskip || walk_go) begin
                    if (!lskip) any_span <= 1'b1;
                    line_x <= line_x + regs.ldx;
                    yd <= yd - 13'sd1;
                    row_d <= row_d - 22'(dest_stride);
                    rows <= rows - 1'b1;
                    walk <= rows == 12'd1 ? W_DONE : W_LINE_A;
                end
            W_POLY:
                if (walk_go) begin
                    any_span <= 1'b1;
                    edge_l <= edge_l + regs.pldx;
                    edge_r <= edge_r + regs.prdx;
                    poly_y <= poly_y - 11'd1;
                    // Y wraps at 2048 (0 - 1 = 2047).
                    row_d <= poly_y == 11'd0 ? row_d - 22'(dest_stride) + 22'({dest_stride, 11'h000})
                                             : row_d - 22'(dest_stride);
                    rows <= rows - 1'b1;
                    if (rows == 12'd1) walk <= W_DONE;
                end
            W_DONE: begin
                walk_done <= 1'b1;
                walk <= W_IDLE;
            end
            default: walk <= W_IDLE;
        endcase
    end

    // ============================================================= slots
    // Two span slots, each with source and destination line buffers of 512
    // lines (2048 pixels at 24 bpp, plus alignment). Each buffer is split
    // into even and odd lines so a pixel crossing a line reads both at once.
    typedef struct packed {
        span_t s;
        logic fetch_s, fetch_d;
        logic [9:0] expected;      // lines to receive
    } slot_t;
    slot_t slot [2];
    logic [1:0] slot_busy;
    logic [9:0] slot_received [2];
    wire [1:0] slot_ready;
    for (genvar k = 0; k < 2; k++) begin : ready_bits
        assign slot_ready[k] = slot_busy[k] && slot_received[k] == slot[k].expected;
    end

    function automatic logic [9:0] span_lines(input logic [21:0] lo, input logic [12:0] bytes);
        return 10'((14'(lo[3:0]) + 14'(bytes) + 14'd15) >> 4);
    endfunction

    // ======================================================= write queue
    typedef struct packed {
        line_t line;
        logic [15:0] sel;
        logic [127:0] data;
    } write_t;
    write_t wq_in, wq_head;
    logic wq_push;
    wire wq_full, wq_empty, wq_pop;
    wire [4:0] wq_count;
    virge_fifo #(.WIDTH($bits(write_t)), .DEPTH(16)) write_queue (
        .clk, .reset(clear), .push(wq_push), .push_data(wq_in), .full(wq_full),
        .pop(wq_pop), .pop_data(wq_head), .empty(wq_empty), .count(wq_count)
    );
    // The span of lines the queued writes cover, for the read-after-write
    // check (cleared whenever the queue runs empty).
    line_t wq_lo, wq_hi;
    always_ff @(posedge clk) begin
        if (wq_push) begin
            if (wq_empty && !(wq_pop && wq_count == 5'd1)) begin
                wq_lo <= wq_in.line;
                wq_hi <= wq_in.line;
            end else begin
                if (wq_in.line < wq_lo) wq_lo <= wq_in.line;
                if (wq_in.line > wq_hi) wq_hi <= wq_in.line;
            end
        end else if (wq_empty) begin
            wq_lo <= '1;
            wq_hi <= '0;
        end
    end

    // ============================================================= fetch
    // Lines of a range [lo, lo + n - 1], wrapping at the end of memory.
    function automatic logic overlaps(input line_t a_lo, input logic [9:0] a_n,
                                      input line_t b_lo, input line_t b_hi);
        logic [18:0] a_hi;
        a_hi = {1'b0, a_lo} + 19'(a_n) - 19'd1;
        if (a_hi[18]) return 1'b1;          // wraps: assume the worst
        return a_lo <= b_hi && b_lo <= a_hi[17:0];
    endfunction

    logic fetch_slot;
    wire head_fetch_s = screen_source;
    wire head_fetch_d = uses_d;
    wire [9:0] head_s_lines = span_lines(span_head.s_lo, span_head.bytes);
    wire [9:0] head_d_lines = span_lines(span_head.d_lo, span_head.bytes);
    wire line_t head_s_line = span_head.s_lo[21:4];
    wire line_t head_d_line = span_head.d_lo[21:4];
    // The other slot's span will write its destination lines; queued writes
    // cover [wq_lo, wq_hi].
    wire other_busy = slot_busy[!fetch_slot];
    wire line_t other_lo = slot[!fetch_slot].s.d_lo[21:4];
    wire [18:0] other_hi_full = {1'b0, other_lo} +
                                19'(span_lines(slot[!fetch_slot].s.d_lo, slot[!fetch_slot].s.bytes)) - 19'd1;
    wire line_t other_hi = other_hi_full[18] ? '1 : other_hi_full[17:0];
    wire line_t other_lo_safe = other_hi_full[18] ? '0 : other_lo;
    wire hazard =
        (head_fetch_s && ((other_busy && overlaps(head_s_line, head_s_lines, other_lo_safe, other_hi)) ||
                          (!wq_empty && overlaps(head_s_line, head_s_lines, wq_lo, wq_hi)))) ||
        (head_fetch_d && ((other_busy && overlaps(head_d_line, head_d_lines, other_lo_safe, other_hi)) ||
                          (!wq_empty && overlaps(head_d_line, head_d_lines, wq_lo, wq_hi))));

    // Issue: the source runs, then the destination runs, of the slot being
    // filled.
    logic issuing, issue_d;
    logic [9:0] issue_done, issue_total;
    line_t issue_base;
    logic issue_slot;
    wire line_t issue_line = issue_base + line_t'(issue_done);
    wire [9:0] issue_left = issue_total - issue_done;
    wire [7:0] to_row_end = 8'd128 - {1'b0, issue_line[6:0]};
    logic [4:0] run;
    always_comb begin
        run = 5'd16;
        if (issue_left < 10'd16) run = issue_left[4:0];
        if (to_row_end < 8'(run)) run = to_row_end[4:0];
    end

    // Responses come back in request order; each run's destination is kept
    // in a routing queue.
    typedef struct packed {
        logic dest;
        logic slot;
        logic [8:0] line;          // first buffer line of the run
        logic [4:0] count;
    } route_t;
    route_t route_head;
    wire route_t route_in = '{dest: issue_d, slot: issue_slot, line: 9'(issue_done), count: run};
    wire route_full, route_empty;
    logic read_accept;
    logic [4:0] route_got;
    // A response with no run routed is one an engine reset cut off: the
    // unit stays busy until it arrives and drops it.
    wire rsp_take = rsp_valid && !route_empty;
    wire route_pop = rsp_take && route_got + 5'd1 == route_head.count;
    virge_fifo #(.WIDTH($bits(route_t)), .DEPTH(64)) routes (
        .clk, .reset(clear), .push(read_accept),
        .push_data(route_in),
        .full(route_full), .pop(route_pop), .pop_data(route_head), .empty(route_empty), .count()
    );

    // Lines still due from memory and writes not yet acknowledged; the unit
    // is busy until both are zero, after an engine reset too.
    logic [9:0] reads_out;
    logic [9:0] writes_out;
    logic write_accept;

    wire take_span = !span_empty && !issuing && !slot_busy[fetch_slot] && !hazard;
    assign span_pop = take_span;

    always_ff @(posedge clk) begin
        if (clear) begin
            issuing <= 1'b0;
            fetch_slot <= 1'b0;
            slot_busy <= '0;
            slot_received[0] <= '0;
            slot_received[1] <= '0;
            route_got <= '0;
        end else begin
            if (take_span) begin
                slot[fetch_slot] <= '{s: span_head, fetch_s: head_fetch_s, fetch_d: head_fetch_d,
                                      expected: (head_fetch_s ? head_s_lines : 10'd0) +
                                                (head_fetch_d ? head_d_lines : 10'd0)};
                slot_busy[fetch_slot] <= 1'b1;
                slot_received[fetch_slot] <= '0;
                issue_slot <= fetch_slot;
                issue_done <= '0;
                if (head_fetch_s) begin
                    issuing <= 1'b1;
                    issue_d <= 1'b0;
                    issue_base <= head_s_line;
                    issue_total <= head_s_lines;
                end else if (head_fetch_d) begin
                    issuing <= 1'b1;
                    issue_d <= 1'b1;
                    issue_base <= head_d_line;
                    issue_total <= head_d_lines;
                end
                fetch_slot <= !fetch_slot;
            end else if (issuing && read_accept) begin
                if (issue_done + 10'(run) == issue_total) begin
                    if (!issue_d && slot[issue_slot].fetch_d) begin
                        issue_d <= 1'b1;
                        issue_base <= slot[issue_slot].s.d_lo[21:4];
                        issue_total <= span_lines(slot[issue_slot].s.d_lo, slot[issue_slot].s.bytes);
                        issue_done <= '0;
                    end else
                        issuing <= 1'b0;
                end else
                    issue_done <= issue_done + 10'(run);
            end
            if (rsp_take) begin
                slot_received[route_head.slot] <= slot_received[route_head.slot] + 1'b1;
                route_got <= route_pop ? 5'd0 : route_got + 5'd1;
            end
            if (pixel_free) slot_busy[pixel_slot] <= 1'b0;
        end
    end

    // Line buffers.
    (* ram_style = "block" *) logic [127:0] src_even [512];
    (* ram_style = "block" *) logic [127:0] src_odd [512];
    (* ram_style = "block" *) logic [127:0] dst_even [512];
    (* ram_style = "block" *) logic [127:0] dst_odd [512];
    wire [8:0] fill_line = route_head.line + 9'(route_got);
    wire [8:0] fill_addr = {route_head.slot, fill_line[8:1]};
    always_ff @(posedge clk)
        if (rsp_take) begin
            case ({route_head.dest, fill_line[0]})
                2'b00: src_even[fill_addr] <= rsp_data;
                2'b01: src_odd[fill_addr] <= rsp_data;
                2'b10: dst_even[fill_addr] <= rsp_data;
                default: dst_odd[fill_addr] <= rsp_data;
            endcase
        end

    // ======================================================== image data
    // Image transfer data, consumed in order across rows and clipping.
    // Colour data is little-endian, mono data MSB first in address order.
    // All image transfers are doublewords (19.3, ITA); the byte enables are
    // not looked at. The command's first one skips FDO bytes. At the end of
    // each row the rest of the current doubleword is dropped down to the ITA
    // boundary (byte, word or doubleword), along with a pixel's bits carried
    // over from an earlier doubleword.
    logic img_active;              // the running command takes image data
    logic img_first;               // the next write is the command's first
    logic [31:0] img_word;         // colour: LSB first; mono: MSB first
    logic [5:0] img_bits;          // bits left in img_word
    logic [23:0] img_carry;        // colour: a pixel's low bits from an earlier write
    logic [4:0] img_carried;
    wire [5:0] pixel_bits = ms ? 6'd1 : {1'b0, bpp, 3'b000};
    wire img_avail = ms ? img_bits != 6'd0 : 6'(img_carried) + img_bits >= pixel_bits;
    wire [23:0] img_pixel = 24'((img_word << img_carried) | 32'(img_carry));
    wire img_mono_bit = img_word[31];
    assign data_ready = img_active && running && img_bits == 6'd0;

    wire [31:0] data_mono = {data[7:0], data[15:8], data[23:16], data[31:24]};
    wire [5:0] skip_bits = img_first ? {1'b0, fdo, 3'b000} : 6'd0;

    // ======================================================== pixel unit
    // A: address the line buffers and take the image data; B: pick the
    // bytes out of the lines; C: ROP, clip and transparency; D: collect the
    // bytes into lines for the write queue.
    typedef enum logic [1:0] {P_WAIT, P_SETUP, P_RUN, P_FLUSH} pixel_state_t;
    pixel_state_t pstate;
    span_t ps;                     // the span being drawn
    logic [11:0] pi;               // pixels issued
    logic [12:0] doff, soff;       // buffer byte offsets of the next pixel
    logic signed [12:0] px;
    logic [191:0] pat_row;         // the pattern's row for this span (colour)
    logic [7:0] mono_row;
    line_t ps_base;                // memory line of buffer line 0

    // The write queue keeps room for what the pipeline holds.
    wire adv = wq_count <= 5'd11;
    wire need_data = ids && is_blit;
    wire issue = pstate == P_RUN && pi != ps.n && adv && (!need_data || img_avail);
    wire last_pixel = pi + 12'd1 == ps.n;

    // Buffer reads: lines l and l + 1 of the slot (even and odd banks).
    function automatic logic [17:0] pair_addr(input logic slot_i, input logic [12:0] off);
        logic [8:0] l;
        l = off[12:4];
        // {even address, odd address}
        return {slot_i, l[0] ? l[8:1] + 8'd1 : l[8:1], slot_i, l[8:1]};
    endfunction
    wire [17:0] d_pair = pair_addr(pixel_slot, doff), s_pair = pair_addr(pixel_slot, soff);
    logic [127:0] d_even_q, d_odd_q, s_even_q, s_odd_q;
    always_ff @(posedge clk)
        if (adv) begin
            d_even_q <= dst_even[d_pair[17:9]];
            d_odd_q <= dst_odd[d_pair[8:0]];
            s_even_q <= src_even[s_pair[17:9]];
            s_odd_q <= src_odd[s_pair[8:0]];
        end

    // Stage B inputs (registered at issue).
    logic b_valid, b_last, b_first;
    logic [12:0] b_doff, b_soff;
    logic signed [12:0] b_x;
    logic [23:0] b_img;
    logic b_mono;
    // Stage C inputs.
    logic c_valid, c_last, c_mask;
    logic [12:0] c_doff;
    logic [23:0] c_s, c_p, c_d;
    logic c_key_hit;
    // Stage D inputs.
    logic d_valid, d_last, d_mask;
    logic [12:0] d_doff;
    logic [23:0] d_out;

    // Three bytes at a byte offset of the line pair {line l + 1, line l}.
    function automatic logic [23:0] window(input logic [127:0] even_q, input logic [127:0] odd_q,
                                           input logic [12:0] off);
        logic [255:0] pair;
        pair = off[4] ? {even_q, odd_q} : {odd_q, even_q};
        return pair[{1'b0, off[3:0], 3'b000} +: 24];
    endfunction

    function automatic logic [23:0] rop3(input logic [7:0] r, input logic [23:0] p, input logic [23:0] s,
                                         input logic [23:0] d);
        logic [23:0] o;
        for (int b = 0; b < 24; b++) o[b] = r[{p[b], s[b], d[b]}];
        return o;
    endfunction

    wire signed [12:0] clip_lx = $signed({2'b00, clip_l}), clip_rx = $signed({2'b00, clip_r});
    wire signed [12:0] clip_ty = $signed({2'b00, clip_t}), clip_by = $signed({2'b00, clip_b});
    wire y_inside = ps.y >= clip_ty && ps.y <= clip_by;

    // Pattern: screen aligned, entry (X mod 8, Y mod 8). Mono: MSB leftmost.
    wire [2:0] pat_col = b_x[2:0];
    wire [23:0] pattern_pixel =
        !is_blit ? regs.pat_fg[23:0] :
        mp ? (mono_row[3'd7 - pat_col] ? regs.pat_fg[23:0] : regs.pat_bg[23:0]) :
        pat_row[(bpp == 2'd1 ? {2'b00, pat_col, 3'b000} : bpp == 2'd2 ? {1'b0, pat_col, 4'b0000} :
                 {2'b00, pat_col, 3'b000} + {1'b0, pat_col, 4'b0000}) +: 24];

    wire [23:0] fmt_mask = bpp == 2'd1 ? 24'h0000FF : bpp == 2'd2 ? 24'h00FFFF : 24'hFFFFFF;

    // Line endpoint masks (per pixel; the first pixel of a scan line only
    // on the first and last scan lines).
    wire before0 = line_dir ? b_x < $signed({2'b00, lxend0}) : b_x > $signed({2'b00, lxend0});
    wire after1 = line_dir ? b_x > $signed({2'b00, lxend1}) : b_x < $signed({2'b00, lxend1});
    wire line_masked = is_line && (b_first ? (ps.first_line && before0) || (ps.last_line && after1)
                                           : before0 || after1);
    wire clip_masked = hc && !(y_inside && b_x >= clip_lx && b_x <= clip_rx);

    // Source for stage C.
    wire [23:0] b_source = !is_blit ? regs.pat_fg[23:0] :
                           ids ? (ms ? (b_mono ? regs.src_fg[23:0] : regs.src_bg[23:0]) : b_img) :
                           window(s_even_q, s_odd_q, b_soff);
    // Colour key (TP, image transfer at 8 and 16 bpp): the 8 bpp comparator
    // takes the key byte of the pixel's byte lane in a 16-bit word.
    wire [7:0] key_byte = b_doff[0] ? regs.src_fg[15:8] : regs.src_fg[7:0];
    wire key_hit = tp && need_data && (ms ? !b_mono :
                                 bpp == 2'd1 ? b_img[7:0] == key_byte :
                                 bpp == 2'd2 && b_img[15:0] == regs.src_fg[15:0]);

    // The span is done once its last lines are in the write queue.
    wire flush_step = pstate == P_FLUSH && !(adv && d_valid) && !wq_full && !wq_push;
    assign pixel_free = flush_step && acc_used == 2'b00;

    // Accumulators: one line per parity.
    logic [8:0] acc_line [2];
    logic [15:0] acc_sel [2];
    logic [127:0] acc_data [2];
    logic [1:0] acc_used;

    // The lines stage D's pixel touches.
    wire [12:0] d_end = d_doff + 13'(bpp) - 13'd1;
    wire [8:0] d_l0 = d_doff[12:4], d_l1 = d_end[12:4];

    always_ff @(posedge clk) begin
        wq_push <= 1'b0;
        if (clear) begin
            pstate <= P_WAIT;
            pixel_slot <= 1'b0;
            b_valid <= 1'b0;
            c_valid <= 1'b0;
            d_valid <= 1'b0;
            acc_used <= '0;
        end else begin
            case (pstate)
                P_WAIT:
                    if (slot_ready[pixel_slot]) begin
                        ps <= slot[pixel_slot].s;
                        pstate <= P_SETUP;
                    end
                P_SETUP: begin
                    pi <= '0;
                    px <= ps.x;
                    doff <= {9'h0, ps.d_lo[3:0]} + (ps.dir ? 13'd0 : ps.bytes - 13'(bpp));
                    soff <= {9'h0, ps.s_lo[3:0]} + (ps.dir ? 13'd0 : ps.bytes - 13'(bpp));
                    ps_base <= ps.d_lo[21:4];
                    for (int k = 0; k < 6; k++)
                        pat_row[k*32 +: 32] <= pattern[6'(k) + (bpp == 2'd1 ? {3'b000, ps.y[2:0]} << 1 :
                                                                 bpp == 2'd2 ? {3'b000, ps.y[2:0]} << 2 :
                                                                 6'({ps.y[2:0], 1'b0}) + 6'({ps.y[2:0], 2'b00}))];
                    mono_row <= ps.y[2] ? regs.mono1[{ps.y[1:0], 3'b000} +: 8] : regs.mono0[{ps.y[1:0], 3'b000} +: 8];
                    pstate <= P_RUN;
                end
                P_RUN:
                    if (issue) begin
                        pi <= pi + 12'd1;
                        px <= ps.dir ? px + 13'sd1 : px - 13'sd1;
                        doff <= ps.dir ? doff + 13'(bpp) : doff - 13'(bpp);
                        soff <= ps.dir ? soff + 13'(bpp) : soff - 13'(bpp);
                    end
                P_FLUSH: ;
                default: ;
            endcase

            if (adv) begin
                // A -> B
                b_valid <= issue;
                b_last <= last_pixel;
                b_first <= pi == 12'd0 && !ps.cont;
                b_doff <= doff;
                b_soff <= soff;
                b_x <= px;
                b_img <= img_pixel & fmt_mask;
                b_mono <= img_mono_bit;
                // B -> C
                c_valid <= b_valid;
                c_last <= b_last;
                c_doff <= b_doff;
                c_s <= b_source & fmt_mask;
                c_p <= pattern_pixel & fmt_mask;
                c_d <= window(d_even_q, d_odd_q, b_doff) & fmt_mask;
                c_key_hit <= key_hit;
                c_mask <= !de || line_masked || clip_masked;
                // C -> D
                d_valid <= c_valid;
                d_last <= c_last;
                d_doff <= c_doff;
                d_out <= rop3(rop, c_p, c_s, c_d);
                d_mask <= c_mask || c_key_hit;
            end

            // D: collect. Lines the pixel does not touch are complete.
            if (adv && d_valid) begin
                for (int k = 0; k < 2; k++)
                    if (acc_used[k] && acc_line[k] != d_l0 && acc_line[k] != d_l1) begin
                        acc_used[k] <= 1'b0;
                        if (acc_sel[k] != '0) begin
                            wq_push <= 1'b1;
                            wq_in <= '{line: ps_base + line_t'(acc_line[k]), sel: acc_sel[k], data: acc_data[k]};
                        end
                    end
                // Each accumulator holds lines of its parity; a pixel
                // touches one line, or two neighbours.
                for (int k = 0; k < 2; k++) begin
                    logic [8:0] l;
                    l = k[0] == d_l0[0] ? d_l0 : d_l1;
                    if (l[0] == k[0]) begin
                        logic [15:0] sel;
                        logic [127:0] bytes;
                        logic keep;
                        keep = acc_used[k] && acc_line[k] == l;
                        sel = keep ? acc_sel[k] : '0;
                        bytes = keep ? acc_data[k] : '0;
                        for (int b = 0; b < 3; b++) begin
                            logic [12:0] o;
                            o = d_doff + 13'(b);
                            if (b < 32'(bpp) && o[12:4] == l && !d_mask) begin
                                sel[o[3:0]] = 1'b1;
                                bytes[{o[3:0], 3'b000} +: 8] = d_out[b*8 +: 8];
                            end
                        end
                        acc_line[k] <= l;
                        acc_sel[k] <= sel;
                        acc_data[k] <= bytes;
                        acc_used[k] <= 1'b1;
                    end
                end
                if (d_last) pstate <= P_FLUSH;
            end

            // Flush: the span's last lines, one per clock.
            if (flush_step) begin
                if (acc_used[0]) begin
                    acc_used[0] <= 1'b0;
                    if (acc_sel[0] != '0) begin
                        wq_push <= 1'b1;
                        wq_in <= '{line: ps_base + line_t'(acc_line[0]), sel: acc_sel[0], data: acc_data[0]};
                    end
                end else if (acc_used[1]) begin
                    acc_used[1] <= 1'b0;
                    if (acc_sel[1] != '0) begin
                        wq_push <= 1'b1;
                        wq_in <= '{line: ps_base + line_t'(acc_line[1]), sel: acc_sel[1], data: acc_data[1]};
                    end
                end else begin
                    pixel_slot <= !pixel_slot;
                    pstate <= P_WAIT;
                end
            end
        end
    end

    // =================================================== image data state
    always_ff @(posedge clk) begin
        if (clear) begin
            img_active <= 1'b0;
            img_bits <= '0;
            img_carried <= '0;
            img_carry <= '0;
        end else begin
            if (launch) begin
                img_active <= cmd[30:27] == C_BITBLT && cmd[7] && regs.rwh[10:0] != 11'd0;
                img_first <= 1'b1;
                img_bits <= '0;
                img_carried <= '0;
                img_carry <= '0;
            end else if (data_valid && data_ready) begin
                img_first <= 1'b0;
                img_bits <= 6'd32 - skip_bits;
                img_word <= ms ? data_mono << skip_bits : data >> skip_bits;
            end else if (issue && need_data) begin
                logic [5:0] left;
                if (ms) begin
                    left = img_bits - 6'd1;
                    img_word <= img_word << 1;
                end else begin
                    left = img_bits - (pixel_bits - 6'(img_carried));
                    img_word <= img_word >> (pixel_bits - 6'(img_carried));
                    img_carried <= '0;
                    img_carry <= '0;
                end
                img_bits <= left;
                if (ps.row_end && last_pixel) begin
                    // Drop to the ITA boundary; the next row starts with
                    // what is left, even if it is less than a pixel.
                    logic [5:0] kept;
                    kept = ita == 2'd0 ? {left[5:3], 3'b000} : ita == 2'd1 ? {left[5:4], 4'b0000} :
                           {left[5], 5'b00000};
                    img_bits <= kept;
                    if (ms) img_word <= (img_word << 1) << (left - kept);
                    else img_word <= (img_word >> (pixel_bits - 6'(img_carried))) >> (left - kept);
                    if (ps.last) img_active <= 1'b0;
                end
            end else if (img_active && !ms && img_bits != 6'd0 && !img_avail) begin
                // Too few bits for a pixel: carry them over to the next write.
                img_carry <= 24'(img_word << img_carried) | img_carry;
                img_carried <= img_carried + 5'(img_bits);
                img_bits <= '0;
            end
        end
    end

    // ========================================================= memory port
    wire want_write = !wq_empty;
    wire want_read = issuing && !route_full;
    assign req_valid = want_write || want_read;
    always_comb begin
        if (want_write)
            req = '{we: 1'b1, line: wq_head.line, count: 5'd1, sel: wq_head.sel, data: wq_head.data};
        else
            req = '{we: 1'b0, line: issue_line, count: run, sel: '0, data: '0};
    end
    assign wq_pop = want_write && req_ready;
    assign write_accept = want_write && req_ready;
    assign read_accept = !want_write && want_read && req_ready;

    always_ff @(posedge clk) begin
        if (reset) begin
            reads_out <= '0;
            writes_out <= '0;
        end else begin
            reads_out <= reads_out + (read_accept ? 10'(run) : 10'd0) - (rsp_valid ? 10'd1 : 10'd0);
            writes_out <= writes_out + (write_accept ? 10'd1 : 10'd0) - (write_done ? 10'd1 : 10'd0);
        end
    end

    // ============================================================= status
    // Busy from launch until every span is drawn and its writes have reached
    // memory.
    logic running, walked;
    wire drained = walked && span_empty && !issuing && slot_busy == 2'b00 && wq_empty &&
                   writes_out == '0 && !wq_push && !walk_push && !push_q;
    wire finish = running && drained && !launch;
    // PYSTART goes back on the clock busy falls, before the register file
    // takes the next write.
    assign regs_update = finish && command == C_POLY;
    always_comb begin
        regs_out = regs;
        regs_out.pystart = {21'h0, poly_y};
    end
    always_ff @(posedge clk) begin
        done_event <= 1'b0;
        if (clear) begin
            running <= 1'b0;
            walked <= 1'b0;
        end else begin
            if (launch) begin
                running <= 1'b1;
                walked <= 1'b0;
            end else if (walk_done)
                walked <= 1'b1;
            if (finish) begin
                running <= 1'b0;
                walked <= 1'b0;
                if (command == C_BITBLT || command == C_RECT || command == C_LINE || command == C_POLY)
                    done_event <= 1'b1;
            end
        end
    end
    // Busy from the launch pulse on, so the S3d FIFO never shows idle
    // between taking a command and starting it.
    assign busy = launch || running || reads_out != '0 || writes_out != '0;
    wire unused = &{1'b0, any_span, data_sel};
endmodule
