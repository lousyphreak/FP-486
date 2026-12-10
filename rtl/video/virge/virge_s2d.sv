// S3d engine, 2D unit (databook 19.3): BitBLT (screen or image transfer
// source, colour or mono, colour or mono pattern), rectangle fill, line and
// polygon, at 8, 16 and 24 bpp, with all 256 ROPs, clipping and
// transparency.
//
// The unit works in spans: one row of a BitBLT or rectangle (split where X
// wraps at 2048), or one scan line of a line or polygon. Three units run
// concurrently, joined by small queues:
//
//   walker   steps the command's coordinates and emits a span per clock.
//   fetch    reads each span's source and destination lines into ring
//            buffers, as runs of up to 16 lines that never cross a 2 KiB
//            DDR3 row, and only what the ROP uses. Up to 32 spans wait on
//            memory at once, unless a span's reads overlap lines a span
//            before it has not yet written (read after write).
//   pixel    walks the pixels in drawing order, one per clock, from span to
//            span without a gap: source (screen, image data or mono),
//            pattern, destination, ROP, clip, transparency, then collects
//            the bytes into whole lines that go to memory with byte
//            enables. The destination is never read just to merge into it.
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
    wire take_span;                // fetch takes the span queue's head
    wire quiet;                    // nothing taken is left to draw or write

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
    // Everything but lines and image transfers draws a destination line
    // (16 bytes) a clock; those two go pixel by pixel.
    wire need_data = ids && is_blit;
    wire wide = !is_line && !need_data;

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
        logic signed [12:0] x_lo;  // lowest pixel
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
    logic [31:0] line_x;           // the line's X accumulator (S11.20), first scan line
    logic [31:0] edge_l, edge_r;   // polygon edges (S11.20), kept between commands
    logic [10:0] poly_y;
    logic [31:0] line_nx;          // the accumulator one scan line on
    logic signed [12:0] lx, lnew;  // the scan line being emitted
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
    wire signed [12:0] end1_past = line_dir ? end1 + 13'sd1 : end1 - 13'sd1;
    wire signed [12:0] new_x = rows == 12'd1 ? end1_past : next_acc_x;
    // The scan line's length and direction are registered with lx and lnew,
    // so the span's address starts from them.
    function automatic logic [13:0] line_extent(input logic signed [12:0] from, input logic signed [12:0] to);
        logic signed [12:0] d;
        d = to - from;
        return {to >= from, to == from ? 13'd1 : d < 0 ? 13'(-d) : 13'(d)};
    endfunction
    logic [12:0] line_n;
    logic line_up;
    // A scan line can reach 4096 pixels (X is 12 bits signed); it goes out
    // in spans of at most 2048.
    // The scan line after: never the first, so never clamped.
    wire [31:0] line_nx2 = line_nx + regs.ldx;
    wire signed [12:0] nx_acc_x = 13'($signed(line_nx[31:20]));
    wire signed [12:0] nx_new_x = rows == 12'd2 ? end1_past : 13'($signed(line_nx2[31:20]));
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
                walk_span.x_lo = $signed({2'b00, blit_low_d});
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
                walk_span.x_lo = line_low;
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
                walk_span.x_lo = poly_low;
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
                {line_up, line_n} <= line_extent(clamped_x, new_x);
                lskip <= line_dir ? clamped_x > new_x : clamped_x < new_x;
                lcont <= 1'b0;
                line_nx <= next_line_x;
                walk <= W_LINE_B;
            end
            W_LINE_B:
                if (!lskip && walk_go && line_chunk) begin
                    lx <= line_up ? lx + 13'sd2048 : lx - 13'sd2048;
                    {line_up, line_n} <= line_extent(line_up ? lx + 13'sd2048 : lx - 13'sd2048, lnew);
                    lcont <= 1'b1;
                end else if (lskip || walk_go) begin
                    // On to the next scan line, set up in the same clock.
                    if (!lskip) any_span <= 1'b1;
                    lx <= nx_acc_x;
                    lnew <= nx_new_x;
                    {line_up, line_n} <= line_extent(nx_acc_x, nx_new_x);
                    lskip <= line_dir ? nx_acc_x > nx_new_x : nx_acc_x < nx_new_x;
                    lcont <= 1'b0;
                    line_nx <= line_nx2;
                    yd <= yd - 13'sd1;
                    row_d <= row_d - 22'(dest_stride);
                    rows <= rows - 1'b1;
                    if (rows == 12'd1) walk <= W_DONE;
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

    // ============================================================= rings
    // Source and destination line buffers are rings of 1024 lines (each
    // split into even and odd lines, so a pixel crossing a line reads both
    // at once). Spans take the lines they need in order and give them back
    // in order once their last pixel has read them, so many short spans can
    // wait on memory at once. A span takes up to 385 lines (2048 pixels at
    // 24 bpp, plus alignment).
    typedef logic [10:0] ring_ptr_t;   // line count, one bit wider than the ring
    ring_ptr_t s_wp, s_rp, d_wp, d_rp;

    function automatic logic [9:0] span_lines(input logic [21:0] lo, input logic [12:0] bytes);
        return 10'((14'(lo[3:0]) + 14'(bytes) + 14'd15) >> 4);
    endfunction

    // Spans whose reads are issued, waiting for their lines and the pixel
    // unit. A span is ready once the responses received reach ready_at.
    typedef struct packed {
        span_t s;
        logic [9:0] s_ring, d_ring;    // first ring line
        ring_ptr_t s_end, d_end;       // ring pointers once the span is done
        logic [15:0] ready_at;
    } flight_t;
    flight_t flight_in, flight_head;
    wire flight_full, flight_empty, flight_pop;
    virge_fifo #(.WIDTH($bits(flight_t)), .DEPTH(32)) flights (
        .clk, .reset(clear), .push(take_span), .push_data(flight_in), .full(flight_full),
        .pop(flight_pop), .pop_data(flight_head), .empty(flight_empty), .count()
    );
    logic [15:0] req_total, rsp_total;     // lines asked for and received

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

    // ============================================================= fetch
    // Lines of a range [lo, lo + n - 1], wrapping at the end of memory.
    function automatic logic overlaps(input line_t a_lo, input logic [9:0] a_n,
                                      input line_t b_lo, input line_t b_hi);
        logic [18:0] a_hi;
        a_hi = {1'b0, a_lo} + 19'(a_n) - 19'd1;
        if (a_hi[18]) return 1'b1;          // wraps: assume the worst
        return a_lo <= b_hi && b_lo <= a_hi[17:0];
    endfunction

    wire head_fetch_s = screen_source;
    wire head_fetch_d = uses_d;
    wire [9:0] head_s_lines = span_lines(span_head.s_lo, span_head.bytes);
    wire [9:0] head_d_lines = span_lines(span_head.d_lo, span_head.bytes);
    wire [9:0] need_s = head_fetch_s ? head_s_lines : 10'd0;
    wire [9:0] need_d = head_fetch_d ? head_d_lines : 10'd0;
    wire line_t head_s_line = span_head.s_lo[21:4];
    wire line_t head_d_line = span_head.d_lo[21:4];
    wire [18:0] head_d_hi = {1'b0, head_d_line} + 19'(head_d_lines) - 19'd1;

    // Read after write: the destination lines of every span taken and not
    // yet in memory lie inside [pend_lo, pend_hi]. The range only grows
    // until the unit has written everything, which a driver's scan
    // direction never runs into.
    logic pend_valid;
    line_t pend_lo, pend_hi;
    wire hazard = pend_valid &&
        ((head_fetch_s && overlaps(head_s_line, head_s_lines, pend_lo, pend_hi)) ||
         (head_fetch_d && overlaps(head_d_line, head_d_lines, pend_lo, pend_hi)));
    wire ring_room = 11'(need_s) <= 11'd1024 - (s_wp - s_rp) && 11'(need_d) <= 11'd1024 - (d_wp - d_rp);

    // Issue: the source runs, then the destination runs, of one span at a
    // time; spans that read nothing pass while another span issues.
    logic issuing, issue_d;
    logic [9:0] issue_done, issue_total, issue_ring;
    line_t issue_base;
    logic issue_then_d;            // destination runs follow the source ones
    line_t then_d_line;
    logic [9:0] then_d_lines, then_d_ring;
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
        logic [9:0] line;          // first ring line of the run
        logic [4:0] count;
    } route_t;
    route_t route_head;
    wire route_t route_in = '{dest: issue_d, line: issue_ring + issue_done, count: run};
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
    logic [11:0] reads_out;
    logic [9:0] writes_out;
    logic write_accept;

    assign take_span = !span_empty && !flight_full && ring_room && !hazard &&
                       (!issuing || (need_s == 10'd0 && need_d == 10'd0));
    assign span_pop = take_span;
    always_comb begin
        flight_in.s = span_head;
        flight_in.s_ring = s_wp[9:0];
        flight_in.d_ring = d_wp[9:0];
        flight_in.s_end = s_wp + 11'(need_s);
        flight_in.d_end = d_wp + 11'(need_d);
        flight_in.ready_at = req_total + 16'(need_s) + 16'(need_d);
    end

    always_ff @(posedge clk) begin
        if (clear) begin
            issuing <= 1'b0;
            s_wp <= '0;
            d_wp <= '0;
            req_total <= '0;
            rsp_total <= '0;
            route_got <= '0;
            pend_valid <= 1'b0;
        end else begin
            if (take_span) begin
                s_wp <= flight_in.s_end;
                d_wp <= flight_in.d_end;
                req_total <= flight_in.ready_at;
                if (need_s != 10'd0) begin
                    issuing <= 1'b1;
                    issue_d <= 1'b0;
                    issue_base <= head_s_line;
                    issue_total <= need_s;
                    issue_ring <= s_wp[9:0];
                    issue_done <= '0;
                end else if (need_d != 10'd0) begin
                    issuing <= 1'b1;
                    issue_d <= 1'b1;
                    issue_base <= head_d_line;
                    issue_total <= need_d;
                    issue_ring <= d_wp[9:0];
                    issue_done <= '0;
                end
                issue_then_d <= need_s != 10'd0 && need_d != 10'd0;
                then_d_line <= head_d_line;
                then_d_lines <= need_d;
                then_d_ring <= d_wp[9:0];
                // The span's destination joins the pending range.
                if (head_d_hi[18]) begin
                    pend_lo <= '0;
                    pend_hi <= '1;
                end else begin
                    pend_lo <= !pend_valid || head_d_line < pend_lo ? head_d_line : pend_lo;
                    pend_hi <= !pend_valid || head_d_hi[17:0] > pend_hi ? head_d_hi[17:0] : pend_hi;
                end
                pend_valid <= 1'b1;
            end else if (quiet)
                pend_valid <= 1'b0;
            if (issuing && read_accept) begin
                if (issue_done + 10'(run) == issue_total) begin
                    if (!issue_d && issue_then_d) begin
                        issue_d <= 1'b1;
                        issue_base <= then_d_line;
                        issue_total <= then_d_lines;
                        issue_ring <= then_d_ring;
                        issue_done <= '0;
                    end else
                        issuing <= 1'b0;
                end else
                    issue_done <= issue_done + 10'(run);
            end
            if (rsp_take) begin
                rsp_total <= rsp_total + 16'd1;
                route_got <= route_pop ? 5'd0 : route_got + 5'd1;
            end
        end
    end

    // Line buffers.
    (* ram_style = "block" *) logic [127:0] src_even [512];
    (* ram_style = "block" *) logic [127:0] src_odd [512];
    (* ram_style = "block" *) logic [127:0] dst_even [512];
    (* ram_style = "block" *) logic [127:0] dst_odd [512];
    wire [9:0] fill_line = route_head.line + 10'(route_got);
    wire [8:0] fill_addr = fill_line[9:1];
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
    logic running;                 // a command is being carried out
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
    // Spans follow each other without a gap: the next one is set up while
    // the one before is drawn. A: address the line buffers, take the image
    // data and the pattern; B: pick the bytes out of the lines; C: ROP, clip
    // and transparency; D: collect the bytes into lines for the write queue.
    //
    // Wide commands (all but lines and image transfers) step a destination
    // line at a time instead of a pixel, through the same stages: A takes
    // the line's pattern bytes and which of its bytes the span and the clip
    // rectangle cover; B shifts the 16 source bytes out of the line pair
    // the span's ring holds (the span's whole source is in the ring before
    // it draws, so the order of its lines does not matter); C applies the
    // ROP to all 128 bits; D sends the line to the write queue. The pattern
    // is screen aligned: a register of its row's bytes, turned at the start
    // so that byte 0 falls on the first line's byte 0, and turned on by 16
    // bytes a line (24 bpp; 8 and 16 bpp rows repeat within a line).

    // Setup of the next span: buffer offsets (ring byte offsets for the
    // buffers, the byte address for the writes), pattern row, clip row.
    logic nx_valid;
    span_t nx_s;
    logic [13:0] nx_doff, nx_soff;
    logic [21:0] nx_daddr;
    logic [191:0] nx_pat_row;
    logic [7:0] nx_mono_row;
    logic nx_yin;
    ring_ptr_t nx_s_end, nx_d_end;
    logic [191:0] nx_wrow;         // wide: the pattern row as bytes, 8 pixels
    logic [4:0] nx_phase;          // its byte under the first line's byte 0
    logic [11:0] nx_lines;         // destination lines
    logic signed [13:0] nx_cl, nx_cr;  // clip left, right + 1, from the lowest pixel

    // The span being drawn.
    logic p_act;
    span_t ps;
    logic [11:0] pi;               // pixels issued
    logic [13:0] doff, soff;       // ring byte offsets of the next pixel
    logic [21:0] daddr;            // its destination byte address
    logic signed [12:0] px;
    logic [191:0] pat_row;         // the pattern's row for this span (colour)
    logic [7:0] mono_row;
    logic p_yin;                   // the span's row is inside the clip rectangle
    ring_ptr_t p_s_end, p_d_end;
    logic [11:0] p_lines;
    logic [191:0] wpat;            // wide: the pattern bytes from this line's byte 0
    // Wide: byte bounds of the span [r0, r1) and the clip rectangle [r2, r3)
    // from this line's byte 0.
    logic signed [15:0] r0, r1, r2, r3;

    // The write queue keeps room for what the pipeline holds; stage D stops
    // for a clock when two finished lines must leave at once.
    logic conflict;
    wire adv = wq_count <= 5'd11 && !conflict;
    wire issue = p_act && adv && (!need_data || img_avail);
    wire last_pixel = pi + 12'd1 == (wide ? p_lines : ps.n);
    wire span_end = issue && last_pixel;
    wire load_act = nx_valid && (!p_act || span_end);
    wire [15:0] ready_diff = rsp_total - flight_head.ready_at;
    wire head_ready = !flight_empty && !ready_diff[15];
    wire load_nx = head_ready && (!nx_valid || load_act);
    assign flight_pop = load_nx;

    // The pattern row of the span at the queue's head (colour and mono).
    wire signed [12:0] hy = flight_head.s.y;
    logic [191:0] head_pat_row;
    always_comb
        for (int k = 0; k < 6; k++)
            head_pat_row[k*32 +: 32] = pattern[6'(k) + (bpp == 2'd1 ? {3'b000, hy[2:0]} << 1 :
                                                       bpp == 2'd2 ? {3'b000, hy[2:0]} << 2 :
                                                       6'({hy[2:0], 1'b0}) + 6'({hy[2:0], 2'b00}))];
    wire [7:0] head_mono_row = hy[2] ? regs.mono1[{hy[1:0], 3'b000} +: 8] : regs.mono0[{hy[1:0], 3'b000} +: 8];

    // Wide: the row as bytes for 8 pixels (pixel k at byte k * bpp). A
    // rectangle or polygon is solid in the foreground colour.
    function automatic logic [191:0] pattern_bytes(input logic [191:0] colour, input logic [7:0] mono,
                                                   input logic solid, input logic use_mono,
                                                   input logic [23:0] fg, input logic [23:0] bg,
                                                   input logic [1:0] b);
        logic [191:0] o;
        logic [23:0] c;
        if (!solid && !use_mono) return colour;
        o = '0;
        for (int k = 0; k < 8; k++) begin
            c = solid || mono[7 - k] ? fg : bg;
            case (b)
                2'd1: o[k*8 +: 8] = c[7:0];
                2'd2: o[k*16 +: 16] = c[15:0];
                default: o[k*24 +: 24] = c;
            endcase
        end
        return o;
    endfunction
    // Byte j of the result is byte (j + ph) mod (8 * bpp) of the row.
    function automatic logic [191:0] pattern_turn(input logic [191:0] row, input logic [4:0] ph,
                                                  input logic [1:0] b);
        logic [191:0] o;
        logic [5:0] i;
        for (int j = 0; j < 24; j++) begin
            i = 6'(j) + 6'(ph);
            if (b == 2'd1) i = {3'b000, i[2:0]};
            else if (b == 2'd2) i = {2'b00, i[3:0]};
            else if (i >= 6'd24) i = i - 6'd24;
            o[j*8 +: 8] = row[{i[4:0], 3'b000} +: 8];
        end
        return o;
    endfunction
    // Bytes ((x_lo mod 8) * bpp - the first byte's place in its line) mod
    // (8 * bpp): the pattern byte under the first line's byte 0.
    function automatic logic [4:0] pattern_phase(input logic [2:0] x, input logic [3:0] lo,
                                                 input logic [1:0] b);
        logic signed [6:0] v;
        v = 7'(times_bpp({10'd0, x}, b)) - 7'(lo);
        if (b == 2'd1) return {2'b00, v[2:0]};
        if (b == 2'd2) return {1'b0, v[3:0]};
        return v < 0 ? 5'(v + 7'sd24) : 5'(v);
    endfunction
    // A signed pixel count in bytes.
    function automatic logic signed [15:0] bytes_of(input logic signed [13:0] v, input logic [1:0] b);
        logic signed [15:0] w;
        w = 16'(v);
        return b == 2'd1 ? w : b == 2'd2 ? w <<< 1 : (w <<< 1) + w;
    endfunction
    // Lane i lies in [lo, hi).
    function automatic logic [15:0] lanes(input logic signed [15:0] lo, input logic signed [15:0] hi);
        logic [15:0] o;
        for (int i = 0; i < 16; i++) o[i] = lo <= $signed(16'(i)) && $signed(16'(i)) < hi;
        return o;
    endfunction

    // Buffer reads: ring lines l and l + 1 (even and odd banks).
    function automatic logic [17:0] pair_addr(input logic [13:0] off);
        logic [9:0] l;
        l = off[13:4];
        // {even address, odd address}
        return {l[0] ? l[9:1] + 9'd1 : l[9:1], l[9:1]};
    endfunction
    wire [17:0] d_pair = pair_addr(doff), s_pair = pair_addr(soff);
    logic [127:0] d_even_q, d_odd_q, s_even_q, s_odd_q;
    always_ff @(posedge clk)
        if (adv) begin
            d_even_q <= dst_even[d_pair[17:9]];
            d_odd_q <= dst_odd[d_pair[8:0]];
            s_even_q <= src_even[s_pair[17:9]];
            s_odd_q <= src_odd[s_pair[8:0]];
        end

    // Stage B inputs (registered at issue).
    logic b_valid, b_first, b_first_line, b_last_line, b_yin;
    logic [4:0] b_doff, b_soff;    // ring line parity and byte in the line
    line_t b_dline;
    logic signed [12:0] b_x;
    logic [23:0] b_img, b_pat;
    logic b_mono;
    // Stage C inputs.
    logic c_valid, c_mask;
    line_t c_dline;
    logic [3:0] c_dbyte;
    logic [23:0] c_s, c_p, c_d;
    logic c_key_hit;
    // Wide stages.
    logic [127:0] b_wpat;
    logic [15:0] b_wsel;
    logic [127:0] c_ws, c_wp, c_wd;
    logic [15:0] c_wsel;
    logic [127:0] d_wout;
    logic [15:0] d_wsel;
    // Stage D inputs.
    logic d_valid, d_mask;
    line_t d_dline;
    logic [3:0] d_dbyte;
    logic [23:0] d_out;

    // Three bytes at a byte offset of the line pair {line l + 1, line l};
    // off[4] is line l's parity.
    function automatic logic [23:0] window(input logic [127:0] even_q, input logic [127:0] odd_q,
                                           input logic [4:0] off);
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
    function automatic logic [127:0] rop3_line(input logic [7:0] r, input logic [127:0] p,
                                               input logic [127:0] s, input logic [127:0] d);
        logic [127:0] o;
        for (int b = 0; b < 128; b++) o[b] = r[{p[b], s[b], d[b]}];
        return o;
    endfunction
    // 16 bytes at a byte offset of the line pair, as window() takes three.
    function automatic logic [127:0] window_line(input logic [127:0] even_q, input logic [127:0] odd_q,
                                                 input logic [4:0] off);
        logic [255:0] pair;
        pair = off[4] ? {even_q, odd_q} : {odd_q, even_q};
        return pair[{1'b0, off[3:0], 3'b000} +: 128];
    endfunction

    wire signed [12:0] clip_lx = $signed({2'b00, clip_l}), clip_rx = $signed({2'b00, clip_r});
    wire signed [12:0] clip_ty = $signed({2'b00, clip_t}), clip_by = $signed({2'b00, clip_b});

    // Pattern: screen aligned, entry (X mod 8, Y mod 8). Mono: MSB leftmost.
    wire [2:0] pat_col = px[2:0];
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
    wire line_masked = is_line && (b_first ? (b_first_line && before0) || (b_last_line && after1)
                                           : before0 || after1);
    wire clip_masked = hc && !(b_yin && b_x >= clip_lx && b_x <= clip_rx);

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

    // Accumulators: one memory line per parity. A line is finished once a
    // pixel arrives that does not touch it, or when the unit runs dry.
    line_t acc_line [2];
    logic [15:0] acc_sel [2];
    logic [127:0] acc_data [2];
    logic [1:0] acc_used;

    // The lines stage D's pixel touches.
    wire [4:0] d_end = {1'b0, d_dbyte} + 5'(bpp) - 5'd1;
    wire line_t d_l0 = d_dline;
    wire line_t d_l1 = d_end[4] ? d_dline + 1'b1 : d_dline;
    logic [1:0] stale;
    always_comb
        for (int k = 0; k < 2; k++)
            stale[k] = acc_used[k] && acc_line[k] != d_l0 && acc_line[k] != d_l1;
    assign conflict = !wide && d_valid && stale[0] && stale[1] && acc_sel[0] != '0 && acc_sel[1] != '0;
    // Room for a line leaving outside the pipeline's own allowance.
    wire flush_room = wq_count <= 5'd13;
    wire dry = !p_act && !nx_valid && !b_valid && !c_valid && !d_valid;
    assign quiet = dry && flight_empty && acc_used == 2'b00 && wq_empty && !wq_push;

    always_ff @(posedge clk) begin
        wq_push <= 1'b0;
        if (clear) begin
            nx_valid <= 1'b0;
            p_act <= 1'b0;
            s_rp <= '0;
            d_rp <= '0;
            b_valid <= 1'b0;
            c_valid <= 1'b0;
            d_valid <= 1'b0;
            acc_used <= '0;
        end else begin
            if (load_nx) begin
                automatic logic [12:0] start;
                automatic span_t h;
                h = flight_head.s;
                start = h.dir ? 13'd0 : h.bytes - 13'(bpp);
                nx_s <= h;
                if (wide) begin
                    // Whole lines from the one holding the lowest byte; the
                    // source byte under its byte 0 (maybe before the ring's
                    // first line: that lane is never drawn).
                    nx_doff <= {flight_head.d_ring, 4'h0};
                    nx_soff <= {flight_head.s_ring, h.s_lo[3:0]} - 14'(h.d_lo[3:0]);
                    nx_daddr <= {h.d_lo[21:4], 4'h0};
                end else begin
                    nx_doff <= {flight_head.d_ring, h.d_lo[3:0]} + 14'(start);
                    nx_soff <= {flight_head.s_ring, h.s_lo[3:0]} + 14'(start);
                    nx_daddr <= h.d_lo + 22'(start);
                end
                nx_pat_row <= head_pat_row;
                nx_mono_row <= head_mono_row;
                nx_wrow <= pattern_bytes(head_pat_row, head_mono_row, !is_blit, mp,
                                         regs.pat_fg[23:0], regs.pat_bg[23:0], bpp);
                nx_phase <= pattern_phase(h.x_lo[2:0], h.d_lo[3:0], bpp);
                nx_lines <= {2'b00, span_lines(h.d_lo, h.bytes)};
                nx_cl <= $signed({3'b000, clip_l}) - 14'(h.x_lo);
                nx_cr <= $signed({3'b000, clip_r}) + 14'sd1 - 14'(h.x_lo);
                nx_yin <= h.y >= clip_ty && h.y <= clip_by;
                nx_s_end <= flight_head.s_end;
                nx_d_end <= flight_head.d_end;
                nx_valid <= 1'b1;
            end else if (load_act)
                nx_valid <= 1'b0;

            // The span gives its ring lines back once its last pixel has
            // read them.
            if (span_end) begin
                s_rp <= p_s_end;
                d_rp <= p_d_end;
            end
            if (load_act) begin
                p_act <= 1'b1;
                ps <= nx_s;
                pi <= '0;
                px <= nx_s.x;
                doff <= nx_doff;
                soff <= nx_soff;
                daddr <= nx_daddr;
                pat_row <= nx_pat_row;
                mono_row <= nx_mono_row;
                p_yin <= nx_yin;
                p_s_end <= nx_s_end;
                p_d_end <= nx_d_end;
                p_lines <= nx_lines;
                wpat <= pattern_turn(nx_wrow, nx_phase, bpp);
                r0 <= 16'(nx_s.d_lo[3:0]);
                r1 <= 16'(nx_s.d_lo[3:0]) + 16'(nx_s.bytes);
                r2 <= bytes_of(nx_cl, bpp) + 16'(nx_s.d_lo[3:0]);
                r3 <= bytes_of(nx_cr, bpp) + 16'(nx_s.d_lo[3:0]);
            end else if (span_end)
                p_act <= 1'b0;
            else if (issue && wide) begin
                pi <= pi + 12'd1;
                doff <= doff + 14'd16;
                soff <= soff + 14'd16;
                daddr <= daddr + 22'd16;
                r0 <= r0 - 16'sd16;
                r1 <= r1 - 16'sd16;
                r2 <= r2 - 16'sd16;
                r3 <= r3 - 16'sd16;
                if (bpp == 2'd3) wpat <= {wpat[127:0], wpat[191:128]};
            end else if (issue) begin
                pi <= pi + 12'd1;
                px <= ps.dir ? px + 13'sd1 : px - 13'sd1;
                doff <= ps.dir ? doff + 14'(bpp) : doff - 14'(bpp);
                soff <= ps.dir ? soff + 14'(bpp) : soff - 14'(bpp);
                daddr <= ps.dir ? daddr + 22'(bpp) : daddr - 22'(bpp);
            end

            if (adv) begin
                // A -> B
                b_valid <= issue;
                b_first <= pi == 12'd0 && !ps.cont;
                b_first_line <= ps.first_line;
                b_last_line <= ps.last_line;
                b_yin <= p_yin;
                b_doff <= doff[4:0];
                b_soff <= soff[4:0];
                b_dline <= daddr[21:4];
                b_x <= px;
                b_img <= img_pixel & fmt_mask;
                b_mono <= img_mono_bit;
                b_pat <= pattern_pixel;
                b_wpat <= wpat[127:0];   // at 8 bpp the turn already repeats the row
                b_wsel <= de && (!hc || p_yin) ? lanes(r0, r1) & (hc ? lanes(r2, r3) : 16'hffff) : 16'h0000;
                // B -> C
                c_valid <= b_valid;
                c_dline <= b_dline;
                c_dbyte <= b_doff[3:0];
                c_s <= b_source & fmt_mask;
                c_p <= b_pat & fmt_mask;
                c_d <= window(d_even_q, d_odd_q, b_doff) & fmt_mask;
                c_key_hit <= key_hit;
                c_mask <= !de || line_masked || clip_masked;
                c_ws <= is_blit ? window_line(s_even_q, s_odd_q, b_soff) : b_wpat;
                c_wp <= b_wpat;
                c_wd <= b_doff[4] ? d_odd_q : d_even_q;
                c_wsel <= b_wsel;
                // C -> D
                d_valid <= c_valid;
                d_dline <= c_dline;
                d_dbyte <= c_dbyte;
                d_out <= rop3(rop, c_p, c_s, c_d);
                d_mask <= c_mask || c_key_hit;
                d_wout <= rop3_line(rop, c_wp, c_ws, c_wd);
                d_wsel <= c_wsel;
            end

            if (adv && d_valid && wide) begin
                // D: the line goes to memory, with the bytes drawn.
                if (d_wsel != '0) begin
                    wq_push <= 1'b1;
                    wq_in <= '{line: d_dline, sel: d_wsel, data: d_wout};
                end
            end else if (adv && d_valid) begin
                // D: lines the pixel does not touch are finished.
                for (int k = 0; k < 2; k++)
                    if (stale[k]) begin
                        acc_used[k] <= 1'b0;
                        if (acc_sel[k] != '0) begin
                            wq_push <= 1'b1;
                            wq_in <= '{line: acc_line[k], sel: acc_sel[k], data: acc_data[k]};
                        end
                    end
                // Each accumulator holds lines of its parity; a pixel
                // touches one line, or two neighbours.
                for (int k = 0; k < 2; k++) begin
                    automatic line_t l;
                    l = k[0] == d_l0[0] ? d_l0 : d_l1;
                    if (l[0] == k[0]) begin
                        automatic logic [15:0] sel;
                        automatic logic [127:0] bytes;
                        automatic logic keep;
                        keep = acc_used[k] && acc_line[k] == l;
                        sel = keep ? acc_sel[k] : '0;
                        bytes = keep ? acc_data[k] : '0;
                        for (int b = 0; b < 3; b++) begin
                            automatic logic [4:0] o;
                            o = {1'b0, d_dbyte} + 5'(b);
                            if (b < 32'(bpp) && (o[4] ? d_l1 : d_l0) == l && !d_mask) begin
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
            end else if (flush_room && (conflict || (dry && acc_used != 2'b00))) begin
                // One line leaves: the first of two that must (stage D
                // waits), or what is left once the unit runs dry.
                automatic logic k;
                k = !acc_used[0];
                acc_used[k] <= 1'b0;
                if (acc_sel[k] != '0) begin
                    wq_push <= 1'b1;
                    wq_in <= '{line: acc_line[k], sel: acc_sel[k], data: acc_data[k]};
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
                automatic logic [5:0] left;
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
                    automatic logic [5:0] kept;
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
            reads_out <= reads_out + (read_accept ? 12'(run) : 12'd0) - (rsp_valid ? 12'd1 : 12'd0);
            writes_out <= writes_out + (write_accept ? 10'd1 : 10'd0) - (write_done ? 10'd1 : 10'd0);
        end
    end

    // ============================================================= status
    // Busy from launch until every span is drawn and its writes have reached
    // memory.
    logic walked;
    wire drained = walked && span_empty && !issuing && quiet && writes_out == '0 &&
                   !walk_push && !push_q;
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
