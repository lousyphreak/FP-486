// S3d engine, 3D unit (databook 15.4.5-15.4.8, 19.4): 3D lines and
// Gouraud shaded triangles, with Z buffering (all compare modes, Z update)
// and MUX buffering, alpha blending and hardware clipping, into 8, 16 and
// 24 bpp destinations. sim/virge_s3d_model.c is the specification, down
// to the bit.
//
// The unit works in spans, one scan line each, and runs like the 2D unit:
//
//   walker   steps a triangle's edges and attributes one scan line per
//            clock and works out the span: its first pixel, length and
//            the attributes there (the sub-pixel prestep and the clipping
//            offset are products of the X deltas, formed in a multiplier
//            pipeline). A line walks like a 2D line.
//   fetch    looks each span's Z words and destination pixels up in two
//            line caches, a line per clock in each, and reads the misses
//            as runs of up to 16 lines that never cross a 2 KiB DDR3 row.
//            Up to 32 spans wait on memory at once.
//   front    walks the pixels one per clock without a gap between spans,
//            stepping the attributes, and tests Z; Z writes collect into
//            whole lines.
//   back     colours the pixels (alpha blending against the destination),
//            one per clock, and collects them into whole lines.
//
// A FIFO joins front and back. The walker reads the registers live (the
// S3d FIFO holds writes back while it runs); what the later stages need of
// a command is captured at launch into one of four slots, so the next
// commands are set up and walked while earlier ones are still drawing.
// The finished Z and colour lines go to the caches as well as to memory,
// so a command reads what the ones before it drew without waiting for
// memory (see "caches" below).
module virge_s3d (
    input  wire clk, reset,
    input  wire engine_reset,
    input  wire launch,
    input  virge_pkg::s3d_regs_t regs,
    output logic busy,                 // anything still to do
    output logic regs_busy,            // register writes must wait
    output logic done_event,
    // MIU client.
    output logic req_valid,
    input  wire req_ready,
    output virge_pkg::mem_request_t req,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    input  wire write_done,
    input  wire ext_write              // another client wrote memory
);
    import virge_pkg::*;

    wire clear = reset || engine_reset;
    wire take_span;
    wire quiet;

    // ============================================================ command
    wire [31:0] cmd = regs.cmd;
    wire [3:0] command = cmd[30:27];
    wire is_line = command == 4'd8;
    wire is_tri = command == 4'd0 || command == 4'd1 || command == 4'd2 || command == 4'd5 ||
                  command == 4'd6;
    wire fmt_ok = cmd[4:2] <= 3'd2;
    wire [1:0] bpp = cmd[4:2] == 3'd0 ? 2'd1 : cmd[4:2] == 3'd1 ? 2'd2 : 2'd3;
    wire hc = cmd[1];
    wire [1:0] zmode = cmd[25:24];
    wire [2:0] zcomp = cmd[22:20];
    wire zup = cmd[23];
    wire [1:0] abc = cmd[19:18];
    wire mux = zmode == 2'd1 || zmode == 2'd2;
    wire z_test = zmode == 2'd0 && zcomp != 3'd0;
    // What the command reads and writes.
    wire z_read = z_test || mux;
    wire z_write = zup && (z_test || zmode == 2'd1);
    wire color_write = zmode != 2'd1;
    wire blend = abc[1] && color_write;

    wire [10:0] clip_l = regs.clip_lr[26:16], clip_r = regs.clip_lr[10:0];
    wire [10:0] clip_t = regs.clip_tb[26:16], clip_b = regs.clip_tb[10:0];
    wire signed [12:0] clip_lx = $signed({2'b00, clip_l}), clip_rx = $signed({2'b00, clip_r});
    wire signed [12:0] clip_ty = $signed({2'b00, clip_t}), clip_by = $signed({2'b00, clip_b});
    wire [11:0] dest_stride = regs.stride[27:16];
    // The Z words: the Z buffer, or the destination for MUX buffering.
    wire [21:0] zb_base = mux ? regs.dest_base[21:0] : regs.z_base[21:0];
    wire [11:0] zb_stride = mux ? dest_stride : regs.z_stride[11:0];

    function automatic logic [13:0] times_bpp(input logic [12:0] v, input logic [1:0] b);
        return b == 2'd1 ? 14'(v) : b == 2'd2 ? {v, 1'b0} : {v, 1'b0} + 14'(v);
    endfunction
    function automatic logic [21:0] x_bytes(input logic signed [12:0] x, input logic [1:0] b);
        logic [21:0] v;
        v = 22'(x);
        return b == 2'd1 ? v : b == 2'd2 ? {v[20:0], 1'b0} : {v[20:0], 1'b0} + v;
    endfunction

    // ========================================================= attributes
    // Red, green, blue and alpha (S8.7, sign extended), Z (S16.15), U, V,
    // W and D; all accumulate in 32 bits.
    typedef struct packed {
        logic [31:0] r, g, b, a, z, u, v, w, d;
    } attr_t;
    localparam int NATTR = 9;
    function automatic logic [31:0] attr_get(input attr_t a, input int i);
        case (i)
            0: return a.r;
            1: return a.g;
            2: return a.b;
            3: return a.a;
            4: return a.z;
            5: return a.u;
            6: return a.v;
            7: return a.w;
            default: return a.d;
        endcase
    endfunction
    function automatic attr_t attr_add(input attr_t a, input attr_t d);
        return '{r: a.r + d.r, g: a.g + d.g, b: a.b + d.b, a: a.a + d.a, z: a.z + d.z,
                 u: a.u + d.u, v: a.v + d.v, w: a.w + d.w, d: a.d + d.d};
    endfunction
    function automatic logic [31:0] lo16(input logic [31:0] v);
        return {{16{v[15]}}, v[15:0]};
    endfunction
    function automatic logic [31:0] hi16(input logic [31:0] v);
        return {{16{v[31]}}, v[31:16]};
    endfunction
    wire [31:0] t [32];
    for (genvar i = 0; i < 32; i++) begin : gen_tri
        assign t[i] = regs.triangle[i];
    end
    wire [31:0] l [16];
    for (genvar i = 0; i < 16; i++) begin : gen_l3d
        assign l[i] = regs.l3d[i];
    end
    wire attr_t tri_base = '{r: lo16(t[20]), g: hi16(t[19]), b: lo16(t[19]), a: hi16(t[20]), z: t[23],
                             u: t[14], v: t[13], w: t[5], d: t[12]};
    wire attr_t tri_dx = '{r: lo16(t[16]), g: hi16(t[15]), b: lo16(t[15]), a: hi16(t[16]), z: t[21],
                           u: t[8], v: t[7], w: t[3], d: t[6]};
    wire attr_t tri_dy = '{r: lo16(t[18]), g: hi16(t[17]), b: lo16(t[17]), a: hi16(t[18]), z: t[22],
                           u: t[11], v: t[10], w: t[4], d: t[9]};
    wire attr_t line_base = '{r: lo16(l[4]), g: hi16(l[3]), b: lo16(l[3]), a: hi16(l[4]), z: l[7],
                              u: '0, v: '0, w: '0, d: '0};
    wire attr_t line_d = '{r: lo16(l[2]), g: hi16(l[1]), b: lo16(l[1]), a: hi16(l[2]), z: l[6],
                           u: '0, v: '0, w: '0, d: '0};
    // The per-pixel step.
    wire attr_t pixel_d = is_line ? line_d : tri_dx;

    // ========================================================== contexts
    // A command's settings for the stages after the walker. A slot is in
    // use from launch until the last pixel of its last span has left the
    // back end (use counts spans pushed by the walker and not yet left).
    localparam int NSLOT = 4;
    typedef logic [1:0] slot_t;
    typedef struct packed {
        logic [1:0] bpp;
        logic [1:0] zmode;
        logic [2:0] zcomp;
        logic zup, z_test, z_read, z_write, color_write, blend;
        logic is_line, hc, line_dir;
        logic signed [12:0] end0, end1, clip_lx, clip_rx, clip_ty, clip_by;
        attr_t pixel_d;
    } ctx_t;
    ctx_t ctx [NSLOT];
    slot_t wslot;                  // the last launched command's slot
    logic [7:0] use_count [NSLOT];
    always_ff @(posedge clk)
        if (clear)
            wslot <= '0;
        else if (launch) begin
            wslot <= wslot + 1'b1;
            ctx[wslot + 1'b1] <= '{bpp: bpp, zmode: zmode, zcomp: zcomp, zup: zup, z_test: z_test, z_read: z_read,
                                   z_write: z_write, color_write: color_write, blend: blend, is_line: is_line,
                                   hc: hc, line_dir: l[15][31], end0: $signed({2'b00, l[11][26:16]}),
                                   end1: $signed({2'b00, l[11][10:0]}), clip_lx: clip_lx, clip_rx: clip_rx,
                                   clip_ty: clip_ty, clip_by: clip_by, pixel_d: pixel_d};
        end

    // ============================================================= spans
    typedef struct packed {
        logic [12:0] n;            // pixels, 1-4096
        logic dir;                 // 1: X increases
        logic signed [12:0] x;     // first pixel
        logic signed [12:0] y;
        logic [21:0] d_lo;         // byte address of the lowest destination pixel
        logic [21:0] z_lo;         // and of the lowest Z word
        logic load;                // starts with attr (else the attributes run on)
        attr_t attr;
        logic first_line, last_line;  // a line's first and last scan line
        slot_t slot;
    } span_t;

    span_t walk_span;
    logic walk_push;
    wire span_empty;
    wire [3:0] span_count;
    span_t span_head;
    wire span_pop;
    virge_fifo #(.WIDTH($bits(span_t)), .DEPTH(8)) spans (
        .clk, .reset(clear), .push(walk_push), .push_data(walk_span), .full(),
        .pop(span_pop), .pop_data(span_head), .empty(span_empty), .count(span_count)
    );

    // ============================================================ walker
    typedef enum logic [2:0] {W_IDLE, W_SETUP, W_TRI, W_LINE_A, W_LINE_B, W_DONE} walk_state_t;
    walk_state_t walk;
    logic [3:0] tri_flight;        // scan lines in the span pipeline
    wire walk_go = 5'(span_count) + 5'(tri_flight) < 5'd7;

    // Setup: rows start at base + Y * stride.
    logic signed [12:0] setup_y;
    logic [1:0] setup_step;
    wire signed [25:0] product_d = setup_y * $signed({1'b0, dest_stride});
    wire signed [25:0] product_z = setup_y * $signed({1'b0, zb_stride});
    logic [21:0] row_d, row_z;
    logic signed [12:0] yd;

    // Triangle: the edges (S11.20) and the attributes on edge 02.
    wire ltr = t[31][31];
    logic [31:0] x1, x2;
    attr_t base;
    logic half;                    // 0: from vertex 0 to 1, 1: from 1 to 2
    logic [10:0] lines;            // scan lines left in this half

    // The scan line: the first pixel at or past edge 02, the one past the
    // last at or past the other edge, and the prestep from edge 02 to the
    // first pixel in 1/32 pixel.
    // xa and xb are kept beside x1 and x2, so the clipping and the skip
    // decision start from registers.
    function automatic logic signed [12:0] edge_pixel(input logic [31:0] x, input logic left_to_right);
        logic [31:0] r;
        r = x + 32'h000F_FFFF;
        return $signed({r[31], r[31:20]}) - (left_to_right ? 13'sd0 : 13'sd1);
    endfunction
    wire [31:0] x1m = x1 - 32'd1;
    logic signed [12:0] xa, xb;
    wire [5:0] prestep = ltr ? 6'd32 - {1'b0, x1m[19:15]} : {1'b0, x1m[19:15]};
    wire empty0 = ltr ? xa >= xb : xa <= xb;
    // Hardware clipping.
    wire y_out = yd < clip_ty || yd > clip_by;
    wire x_out = ltr ? xa > clip_rx || xb < clip_lx : xa < clip_lx || xb > clip_rx;
    wire signed [12:0] xs_c = ltr ? (xa < clip_lx ? clip_lx : xa) : (xa > clip_rx ? clip_rx : xa);
    wire signed [12:0] xe_c = ltr ? (xb > clip_rx ? clip_rx + 13'sd1 : xb) : (xb < clip_lx ? clip_lx - 13'sd1 : xb);
    wire signed [12:0] clip_dx = ltr ? (xa < clip_lx ? clip_lx - xa : 13'sd0) : (xa > clip_rx ? xa - clip_rx : 13'sd0);
    wire empty_c = ltr ? xs_c >= xe_c : xs_c <= xe_c;
    wire scan_skip = empty0 || (hc && (y_out || x_out || empty_c));
    wire signed [12:0] scan_x = hc ? xs_c : xa;
    wire signed [12:0] scan_e = hc ? xe_c : xb;
    wire [12:0] scan_n = ltr ? 13'(scan_e - scan_x) : 13'(scan_x - scan_e);
    wire [17:0] scan_p = {(hc ? clip_dx[12:0] : 13'd0), 5'd0} + 18'(prestep);

    // Span pipeline: s1 holds the scan line, s2 the products, s3 the sums.
    logic s1_valid, s2_valid, s3_valid;
    span_t s1, s2, s3;
    logic [17:0] s1_p;
    logic [36:0] s2_prod [NATTR];
    attr_t s1_base, s2_base;
    logic [21:0] s1_row_d, s1_row_z;

    // Line scan line (as the 2D unit's): X from the accumulator, the first
    // line clamped to END0, the run ending before the next line's X or
    // past END1 on the last.
    wire [10:0] end0_reg = l[11][26:16], end1_reg = l[11][10:0];
    wire line_dir = l[15][31];
    logic [31:0] line_x, line_nx;
    logic [11:0] rows;
    logic signed [12:0] lx, lnew;
    logic lskip, lfirst;
    wire signed [12:0] acc_x = 13'($signed(line_x[31:20]));
    wire [31:0] next_line_x = line_x + l[12];
    wire signed [12:0] next_acc_x = 13'($signed(next_line_x[31:20]));
    wire signed [12:0] end0 = $signed({2'b00, end0_reg}), end1 = $signed({2'b00, end1_reg});
    wire first_scan = rows == {1'b0, l[15][10:0]};
    wire signed [12:0] clamped_x = first_scan && (line_dir ? acc_x > end0 : acc_x < end0) ? end0 : acc_x;
    wire signed [12:0] end1_past = line_dir ? end1 + 13'sd1 : end1 - 13'sd1;
    wire signed [12:0] new_x = rows == 12'd1 ? end1_past : next_acc_x;
    wire signed [12:0] line_span = lnew - lx;
    wire [12:0] line_n = lnew == lx ? 13'd1 : line_span < 0 ? 13'(-line_span) : 13'(line_span);
    wire line_up = lnew >= lx;
    wire [31:0] line_nx2 = line_nx + l[12];
    wire signed [12:0] nx_acc_x = 13'($signed(line_nx[31:20]));
    wire signed [12:0] nx_new_x = rows == 12'd2 ? end1_past : 13'($signed(line_nx2[31:20]));
    wire signed [12:0] line_low = line_up ? lx : lx - $signed(line_n) + 13'sd1;

    always_comb begin
        walk_span = '0;
        walk_push = 1'b0;
        if (walk == W_LINE_B) begin
            walk_span.n = line_n;
            walk_span.dir = line_up;
            walk_span.x = lx;
            walk_span.y = yd;
            walk_span.d_lo = row_d + x_bytes(line_low, bpp);
            walk_span.z_lo = row_z + x_bytes(line_low, 2'd2);
            walk_span.load = lfirst;
            walk_span.attr = line_base;
            walk_span.first_line = first_scan;
            walk_span.last_line = rows == 12'd1;
            walk_span.slot = wslot;
            walk_push = walk_go && !lskip;
        end else if (s3_valid) begin
            walk_span = s3;
            walk_push = 1'b1;
        end
    end

    // Products of the X deltas and the prestep, then the sums.
    always_ff @(posedge clk) begin
        for (int i = 0; i < NATTR; i++)
            s2_prod[i] <= 37'($signed(attr_get(pixel_d, i)) * $signed({1'b0, s1_p}));
        s2 <= s1;
        s2_base <= s1_base;
        s3 <= s2;
        s3.attr.r <= s2_base.r + s2_prod[0][36:5];
        s3.attr.g <= s2_base.g + s2_prod[1][36:5];
        s3.attr.b <= s2_base.b + s2_prod[2][36:5];
        s3.attr.a <= s2_base.a + s2_prod[3][36:5];
        s3.attr.z <= s2_base.z + s2_prod[4][36:5];
        s3.attr.u <= s2_base.u + s2_prod[5][36:5];
        s3.attr.v <= s2_base.v + s2_prod[6][36:5];
        s3.attr.w <= s2_base.w + s2_prod[7][36:5];
        s3.attr.d <= s2_base.d + s2_prod[8][36:5];
    end

    always_ff @(posedge clk) begin
        if (clear) begin
            walk <= W_IDLE;
            s1_valid <= 1'b0;
            s2_valid <= 1'b0;
            s3_valid <= 1'b0;
            tri_flight <= '0;
        end else begin
            s2_valid <= s1_valid;
            s3_valid <= s2_valid;
            s1_valid <= 1'b0;
            tri_flight <= tri_flight + 4'(walk == W_TRI && walk_go && lines != 11'd0 && !scan_skip)
                          - 4'(s3_valid);
            case (walk)
                W_IDLE:
                    if (launch) begin
                        setup_step <= 2'd0;
                        if (cmd[31] && fmt_ok && is_tri) begin
                            setup_y <= $signed({2'b00, t[30][10:0]});
                            walk <= W_SETUP;
                        end else if (cmd[31] && fmt_ok && is_line) begin
                            setup_y <= $signed({2'b00, l[14][10:0]});
                            rows <= {1'b0, l[15][10:0]};
                            line_x <= l[13];
                            walk <= W_SETUP;
                        end else
                            walk <= W_DONE;
                    end
                W_SETUP: begin
                    setup_step <= setup_step + 1'b1;
                    if (setup_step == 2'd0) begin
                        row_d <= regs.dest_base[21:0] + 22'(product_d);
                        row_z <= zb_base + 22'(product_z);
                    end else begin
                        yd <= setup_y;
                        x1 <= t[29];
                        x2 <= t[27];
                        xa <= edge_pixel(t[29], ltr);
                        xb <= edge_pixel(t[27], ltr);
                        base <= tri_base;
                        half <= 1'b0;
                        lines <= t[31][26:16];
                        lfirst <= 1'b1;
                        if (is_line)
                            walk <= rows == 12'd0 ? W_DONE : W_LINE_A;
                        else
                            walk <= W_TRI;
                    end
                end
                W_TRI:
                    if (lines == 11'd0) begin
                        // On to the second half, or done.
                        if (!half) begin
                            half <= 1'b1;
                            lines <= t[31][10:0];
                            x2 <= t[25];
                            xb <= edge_pixel(t[25], ltr);
                        end else if (tri_flight == 4'd0 && !s1_valid)
                            walk <= W_DONE;
                    end else if (walk_go) begin
                        // A scan line per clock, drawn or not.
                        s1_valid <= !scan_skip;
                        s1.n <= scan_n;
                        s1.dir <= ltr;
                        s1.x <= scan_x;
                        s1.y <= yd;
                        s1.d_lo <= row_d + x_bytes(ltr ? scan_x : scan_e + 13'sd1, bpp);
                        s1.z_lo <= row_z + x_bytes(ltr ? scan_x : scan_e + 13'sd1, 2'd2);
                        s1.load <= 1'b1;
                        s1.first_line <= 1'b0;
                        s1.last_line <= 1'b0;
                        s1.slot <= wslot;
                        s1.attr <= '0;
                        s1_base <= base;
                        s1_p <= scan_p;
                        x1 <= x1 + t[28];
                        x2 <= x2 + (half ? t[24] : t[26]);
                        xa <= edge_pixel(x1 + t[28], ltr);
                        xb <= edge_pixel(x2 + (half ? t[24] : t[26]), ltr);
                        base <= attr_add(base, tri_dy);
                        yd <= yd - 13'sd1;
                        row_d <= row_d - 22'(dest_stride);
                        row_z <= row_z - 22'(zb_stride);
                        lines <= lines - 11'd1;
                    end
                W_LINE_A: begin
                    lx <= clamped_x;
                    lnew <= new_x;
                    lskip <= line_dir ? clamped_x > new_x : clamped_x < new_x;
                    line_nx <= next_line_x;
                    walk <= W_LINE_B;
                end
                W_LINE_B:
                    if (lskip || walk_go) begin
                        if (!lskip) lfirst <= 1'b0;
                        lx <= nx_acc_x;
                        lnew <= nx_new_x;
                        lskip <= line_dir ? nx_acc_x > nx_new_x : nx_acc_x < nx_new_x;
                        line_nx <= line_nx2;
                        yd <= yd - 13'sd1;
                        row_d <= row_d - 22'(dest_stride);
                        row_z <= row_z - 22'(zb_stride);
                        rows <= rows - 1'b1;
                        if (rows == 12'd1) walk <= W_DONE;
                    end
                W_DONE: walk <= W_IDLE;
                default: walk <= W_IDLE;
            endcase
        end
    end

    // ============================================================ caches
    // Z words and destination pixels come from two line caches of 1024
    // lines (virge_s3d_tags.sv); the destination's is split into even and
    // odd lines, as a 24 bpp pixel can straddle two. A span looks up its
    // lines in order, one per clock in each cache at once: its Z lines if
    // it reads Z, its destination lines if it draws (read only for alpha
    // blending; a span that just draws takes the sets, so later readers
    // find its writes). Misses go to memory as runs of up to 16 lines that
    // never cross a 2 KiB DDR3 row. Up to 32 looked-up spans wait for their
    // fills at once.
    //
    // The Z and the colour combiners write their finished lines into the
    // caches as well as to memory, and the pixel stages forward what the
    // combiners still hold, so every read sees the pixels before it, also
    // across commands drawing at the same time.
    typedef logic [15:0] seq_t;
    typedef struct packed {
        span_t s;
        logic z_look, d_look;              // the span has lines in the cache
    } flight_t;
    flight_t flight_in, flight_head;
    logic flight_push;
    wire flight_full, flight_empty, flight_pop;
    virge_fifo #(.WIDTH($bits(flight_t)), .DEPTH(32)) flights (
        .clk, .reset(clear), .push(flight_push), .push_data(flight_in), .full(flight_full),
        .pop(flight_pop), .pop_data(flight_head), .empty(flight_empty), .count()
    );
    logic [15:0] z_req_total, d_req_total, z_fill_total, d_fill_total;
    seq_t z_ret_seq, d_ret_seq;    // spans out of the Z / colour combiner

    // The even and the odd set of a line and the next.
    function automatic logic [17:0] pair_addr(input line_t ln);
        logic [9:0] s, n;
        s = s3d_set(ln);
        n = s + (ln[9:0] == 10'h3FF ? 10'd109 : 10'd1);
        return ln[0] ? {n[9:1], s[9:1]} : {s[9:1], n[9:1]};
    endfunction
    function automatic logic [9:0] span_lines(input logic [21:0] lo, input logic [13:0] bytes);
        return 10'((15'(lo[3:0]) + 15'(bytes) + 15'd15) >> 4);
    endfunction

    // ============================================================= fetch
    // The span at the head (hd), with its lines worked out.
    logic hd_valid;
    span_t hd;
    logic hd_z_read, hd_z_write, hd_color_write, hd_blend;
    logic [9:0] look_z, look_d;
    line_t head_z_line, head_d_line;
    logic [18:0] head_z_hi, head_d_hi;
    wire hd_load = !span_empty && (!hd_valid || take_span);
    assign span_pop = hd_load;
    always_ff @(posedge clk)
        if (clear)
            hd_valid <= 1'b0;
        else if (hd_load) begin
            ctx_t hx;
            logic [9:0] zl, dl;
            hx = ctx[span_head.slot];
            zl = span_lines(span_head.z_lo, {span_head.n, 1'b0});
            dl = span_lines(span_head.d_lo, times_bpp(span_head.n, hx.bpp));
            hd_valid <= 1'b1;
            hd <= span_head;
            hd_z_read <= hx.z_read;
            hd_z_write <= hx.z_write;
            hd_color_write <= hx.color_write;
            hd_blend <= hx.blend;
            look_z <= hx.z_read ? zl : 10'd0;
            look_d <= hx.color_write ? dl : 10'd0;
            head_z_line <= span_head.z_lo[21:4];
            head_d_line <= span_head.d_lo[21:4];
            head_z_hi <= {1'b0, span_head.z_lo[21:4]} + 19'(zl) - 19'd1;
            head_d_hi <= {1'b0, span_head.d_lo[21:4]} + 19'(dl) - 19'd1;
        end else if (take_span)
            hd_valid <= 1'b0;

    // Read after write across the caches. A taken span's Z lines (when it
    // writes Z) and destination lines (when it draws) join its slot's two
    // ranges, which hold until the last pixel of every span the slot has
    // taken has reached the Z or the colour combiner (z_count, d_count);
    // the combiners then report the lines they hold and a range over what
    // they have queued. A span's Z reads wait while they meet a colour
    // write, and its destination reads while they meet a Z write.
    logic [NSLOT-1:0] pz_valid, pd_valid;
    line_t pz_lo [NSLOT], pz_hi [NSLOT], pd_lo [NSLOT], pd_hi [NSLOT];
    logic [6:0] z_count [NSLOT], d_count [NSLOT];
    logic z_retire, c_retire;      // a span's last pixel enters the combiner
    slot_t z_retire_slot, c_retire_slot;
    line_t z_held [2], c_held [2], z_queued_lo, z_queued_hi, c_queued_lo, c_queued_hi;
    wire [1:0] z_held_valid, c_held_valid;
    wire [4:0] z_queued_count, c_queued_count;
    wire z_queued_valid, c_queued_valid;
    function automatic logic meets(input line_t a_lo, input logic [18:0] a_hi, input line_t b_lo,
                                   input line_t b_hi);
        // [a_lo, a_hi] past the end of memory meets everything.
        return a_hi[18] || (a_lo <= b_hi && b_lo <= a_hi[17:0]);
    endfunction
    logic hazard_z, hazard_d;      // the head span's Z / destination lines
    always_comb begin
        hazard_z = 1'b0;
        hazard_d = 1'b0;
        for (int k = 0; k < NSLOT; k++) begin
            if (pd_valid[k]) hazard_z |= meets(head_z_line, head_z_hi, pd_lo[k], pd_hi[k]);
            if (pz_valid[k]) hazard_d |= meets(head_d_line, head_d_hi, pz_lo[k], pz_hi[k]);
        end
        for (int k = 0; k < 2; k++) begin
            if (c_held_valid[k]) hazard_z |= meets(head_z_line, head_z_hi, c_held[k], c_held[k]);
            if (z_held_valid[k]) hazard_d |= meets(head_d_line, head_d_hi, z_held[k], z_held[k]);
        end
        if (c_queued_valid) hazard_z |= meets(head_z_line, head_z_hi, c_queued_lo, c_queued_hi);
        if (z_queued_valid) hazard_d |= meets(head_d_line, head_d_hi, z_queued_lo, z_queued_hi);
    end
    wire hazard = (look_z != 10'd0 && hazard_z) || (hd_blend && hazard_d);

    // The span handing its lines to the caches (cs). It joins the flights
    // once it has; each cache then notes, at the span's last line, the
    // fills the span must wait for (z_done, d_done, in span order).
    logic cs_valid;
    span_t cs_s;
    seq_t cs_seq, seq_next;
    line_t cs_z_line, cs_d_line;
    logic [9:0] cs_z_left, cs_d_left;
    logic cs_fill, cs_z_look, cs_d_look;

    wire z_in_ready, d_in_ready;
    wire z_dec_valid, z_dec_fill, z_dec_last, z_dec_hit, z_blocked;
    wire d_dec_valid, d_dec_fill, d_dec_last, d_dec_hit, d_blocked;
    seq_t z_dec_seq, d_dec_seq;
    wire [9:0] z_probe_set, d_probe_set;
    wire z_probe_hit, d_probe_hit;
    wire z_run_valid, d_run_valid, z_run_pop, d_run_pop;
    line_t z_run_line, d_run_line;
    wire [4:0] z_run_count, d_run_count;
    seq_t z_run_seq, d_run_seq;
    line_t z_cov_lo, z_cov_hi, d_cov_lo, d_cov_hi;
    wire z_cov_valid, d_cov_valid;
    logic z_flush, d_flush;
    wire z_feed = cs_valid && cs_z_left != 10'd0 && z_in_ready;
    wire d_feed = cs_valid && cs_d_left != 10'd0 && d_in_ready;
    virge_s3d_tags z_tags (
        .clk, .clear, .flush(z_flush),
        .in_valid(cs_valid && cs_z_left != 10'd0), .in_line(cs_z_line), .in_fill(1'b1),
        .in_last(cs_z_left == 10'd1), .in_seq(cs_seq), .in_ready(z_in_ready), .ret_seq(z_ret_seq),
        .probe_set(z_probe_set), .probe_hit(z_probe_hit),
        .dec_valid(z_dec_valid), .dec_fill(z_dec_fill), .dec_last(z_dec_last), .dec_seq(z_dec_seq),
        .dec_hit(z_dec_hit), .blocked(z_blocked),
        .run_valid(z_run_valid), .run_line(z_run_line), .run_count(z_run_count), .run_seq(z_run_seq),
        .run_pop(z_run_pop), .cov_lo(z_cov_lo), .cov_hi(z_cov_hi), .cov_valid(z_cov_valid)
    );
    virge_s3d_tags d_tags (
        .clk, .clear, .flush(d_flush),
        .in_valid(cs_valid && cs_d_left != 10'd0), .in_line(cs_d_line), .in_fill(cs_fill),
        .in_last(cs_d_left == 10'd1), .in_seq(cs_seq), .in_ready(d_in_ready), .ret_seq(d_ret_seq),
        .probe_set(d_probe_set), .probe_hit(d_probe_hit),
        .dec_valid(d_dec_valid), .dec_fill(d_dec_fill), .dec_last(d_dec_last), .dec_seq(d_dec_seq),
        .dec_hit(d_dec_hit), .blocked(d_blocked),
        .run_valid(d_run_valid), .run_line(d_run_line), .run_count(d_run_count), .run_seq(d_run_seq),
        .run_pop(d_run_pop), .cov_lo(d_cov_lo), .cov_hi(d_cov_hi), .cov_valid(d_cov_valid)
    );

    // The fills each span waits for, per cache (for every span in the
    // flights and the one in cs, whose last line may be decided first).
    wire [15:0] z_done_head, d_done_head;
    wire z_done_empty, d_done_empty;
    wire flight_z_pop, flight_d_pop;
    virge_fifo #(.WIDTH(16), .DEPTH(64)) z_done (
        .clk, .reset(clear), .push(z_dec_valid && z_dec_last), .push_data(z_req_total + 16'(z_dec_fill)),
        .full(), .pop(flight_z_pop), .pop_data(z_done_head), .empty(z_done_empty), .count()
    );
    virge_fifo #(.WIDTH(16), .DEPTH(64)) d_done (
        .clk, .reset(clear), .push(d_dec_valid && d_dec_last), .push_data(d_req_total + 16'(d_dec_fill)),
        .full(), .pop(flight_d_pop), .pop_data(d_done_head), .empty(d_done_empty), .count()
    );
    // cs has handed both caches its last line (this clock at the latest).
    wire cs_fed = cs_valid && (cs_z_left == 10'd0 || (cs_z_left == 10'd1 && z_in_ready)) &&
                  (cs_d_left == 10'd0 || (cs_d_left == 10'd1 && d_in_ready));
    wire cs_move = cs_fed && !flight_full;
    always_comb begin
        flight_push = cs_move;
        flight_in = '{s: cs_s, z_look: cs_z_look, d_look: cs_d_look};
    end
    assign take_span = hd_valid && !hazard && (!cs_valid || cs_move);

    always_ff @(posedge clk) begin
        if (clear) begin
            cs_valid <= 1'b0;
            seq_next <= '0;
            z_req_total <= '0;
            d_req_total <= '0;
            pz_valid <= '0;
            pd_valid <= '0;
            for (int k = 0; k < NSLOT; k++) begin
                z_count[k] <= '0;
                d_count[k] <= '0;
            end
        end else begin
            z_req_total <= z_req_total + 16'(z_dec_fill);
            d_req_total <= d_req_total + 16'(d_dec_fill);
            if (z_feed) begin
                cs_z_line <= cs_z_line + 1'b1;
                cs_z_left <= cs_z_left - 10'd1;
            end
            if (d_feed) begin
                cs_d_line <= cs_d_line + 1'b1;
                cs_d_left <= cs_d_left - 10'd1;
            end
            if (take_span) begin
                cs_valid <= 1'b1;
                cs_s <= hd;
                cs_seq <= seq_next;
                seq_next <= seq_next + 1'b1;
                cs_z_line <= head_z_line;
                cs_z_left <= look_z;
                cs_d_line <= head_d_line;
                cs_d_left <= look_d;
                cs_fill <= hd_blend;
                cs_z_look <= look_z != 10'd0;
                cs_d_look <= look_d != 10'd0;
            end else if (cs_move)
                cs_valid <= 1'b0;

            for (int k = 0; k < NSLOT; k++) begin
                automatic logic taken;
                automatic logic [6:0] zn, dn;
                taken = take_span && hd.slot == slot_t'(k);
                zn = z_count[k] + 7'(taken) - 7'(z_retire && z_retire_slot == slot_t'(k));
                dn = d_count[k] + 7'(taken) - 7'(c_retire && c_retire_slot == slot_t'(k));
                z_count[k] <= zn;
                d_count[k] <= dn;
                if (taken && hd_z_write) begin
                    if (head_z_hi[18]) begin
                        pz_lo[k] <= '0;
                        pz_hi[k] <= '1;
                    end else begin
                        pz_lo[k] <= !pz_valid[k] || head_z_line < pz_lo[k] ? head_z_line : pz_lo[k];
                        pz_hi[k] <= !pz_valid[k] || head_z_hi[17:0] > pz_hi[k] ? head_z_hi[17:0] : pz_hi[k];
                    end
                    pz_valid[k] <= 1'b1;
                end else if (zn == '0)
                    pz_valid[k] <= 1'b0;
                if (taken && hd_color_write) begin
                    if (head_d_hi[18]) begin
                        pd_lo[k] <= '0;
                        pd_hi[k] <= '1;
                    end else begin
                        pd_lo[k] <= !pd_valid[k] || head_d_line < pd_lo[k] ? head_d_line : pd_lo[k];
                        pd_hi[k] <= !pd_valid[k] || head_d_hi[17:0] > pd_hi[k] ? head_d_hi[17:0] : pd_hi[k];
                    end
                    pd_valid[k] <= 1'b1;
                end else if (dn == '0)
                    pd_valid[k] <= 1'b0;
            end
        end
    end

    // The texture unit's fill reads.
    wire t_run_valid, t_run_bank, t_run_pop;
    line_t t_run_line;
    wire [4:0] t_run_count;
    wire t_fill_valid;

    // Fill reads, the older span's first, taking turns with the texture
    // unit's; replies in order of the runs. Destinations: 0 Z, 1 colour,
    // 2 and 3 the texture caches.
    wire pick_d = d_run_valid && (!z_run_valid || $signed(d_run_seq - z_run_seq) < 0);
    logic t_turn;
    wire pick_t = t_run_valid && (!(z_run_valid || d_run_valid) || t_turn);
    wire line_t read_line = pick_t ? t_run_line : pick_d ? d_run_line : z_run_line;
    typedef struct packed {
        logic [1:0] dest;
        logic [9:0] set;
        logic [4:0] count;
    } route_t;
    route_t route_head;
    wire route_t route_in = '{dest: pick_t ? {1'b1, t_run_bank} : {1'b0, pick_d}, set: s3d_set(read_line),
                              count: pick_t ? t_run_count : pick_d ? d_run_count : z_run_count};
    wire route_full, route_empty;
    logic read_accept;
    logic [4:0] route_got;
    wire rsp_take = rsp_valid && !route_empty;
    wire route_pop = rsp_take && route_got + 5'd1 == route_head.count;
    virge_fifo #(.WIDTH($bits(route_t)), .DEPTH(64)) routes (
        .clk, .reset(clear), .push(read_accept), .push_data(route_in),
        .full(route_full), .pop(route_pop), .pop_data(route_head), .empty(route_empty), .count()
    );
    assign z_run_pop = read_accept && !pick_t && !pick_d;
    assign d_run_pop = read_accept && !pick_t && pick_d;
    assign t_run_pop = read_accept && pick_t;
    always_ff @(posedge clk)
        if (clear) t_turn <= 1'b0;
        else if (read_accept) t_turn <= !pick_t;

    logic [11:0] reads_out;
    logic [9:0] writes_out;
    logic write_accept;

    // Replies wait in a short queue for their cache's write port, which
    // the combiners' lines take first; the combiners hold their lines back
    // while it fills.
    typedef struct packed {
        logic [1:0] dest;
        logic [9:0] set;
        logic [127:0] data;
    } fill_t;
    fill_t fill_head;
    wire fill_t fill_in = '{dest: route_head.dest, set: route_head.set + 10'(route_got), data: rsp_data};
    wire fill_empty;
    wire [3:0] fill_count;
    wire z_line_valid, c_line_valid;
    line_t z_line_line, c_line_line;
    wire [15:0] z_line_sel, c_line_sel;
    wire [127:0] z_line_data, c_line_data;
    wire fill_go = !fill_empty && (fill_head.dest[1] || (fill_head.dest[0] ? !c_line_valid : !z_line_valid));
    assign t_fill_valid = fill_go && fill_head.dest[1];
    wire line_ok = fill_count < 4'd4;
    virge_fifo #(.WIDTH($bits(fill_t)), .DEPTH(8)) fills (
        .clk, .reset(clear), .push(rsp_take),
        .push_data(fill_in),
        .full(), .pop(fill_go), .pop_data(fill_head), .empty(fill_empty), .count(fill_count)
    );
    always_ff @(posedge clk)
        if (clear) begin
            route_got <= '0;
            z_fill_total <= '0;
            d_fill_total <= '0;
        end else begin
            if (rsp_take) route_got <= route_pop ? 5'd0 : route_got + 5'd1;
            if (fill_go && fill_head.dest == 2'd0) z_fill_total <= z_fill_total + 16'd1;
            if (fill_go && fill_head.dest == 2'd1) d_fill_total <= d_fill_total + 16'd1;
        end

    // The data.
    (* ram_style = "block" *) logic [127:0] z_data [1024];
    (* ram_style = "block" *) logic [127:0] d_even [512];
    (* ram_style = "block" *) logic [127:0] d_odd [512];
    wire [9:0] zw_set = z_line_valid ? s3d_set(z_line_line) : fill_head.set;
    wire [15:0] zw_sel = z_line_valid ? z_line_sel : {16{fill_go && fill_head.dest == 2'd0}};
    wire [127:0] zw_data = z_line_valid ? z_line_data : fill_head.data;
    wire [9:0] dw_set = c_line_valid ? s3d_set(c_line_line) : fill_head.set;
    wire [15:0] dw_sel = c_line_valid ? c_line_sel : {16{fill_go && fill_head.dest == 2'd1}};
    wire [127:0] dw_data = c_line_valid ? c_line_data : fill_head.data;
    always_ff @(posedge clk)
        for (int b = 0; b < 16; b++) begin
            if (zw_sel[b]) z_data[zw_set][b*8 +: 8] <= zw_data[b*8 +: 8];
            if (dw_sel[b] && !dw_set[0]) d_even[dw_set[9:1]][b*8 +: 8] <= dw_data[b*8 +: 8];
            if (dw_sel[b] && dw_set[0]) d_odd[dw_set[9:1]][b*8 +: 8] <= dw_data[b*8 +: 8];
        end
    // The combiners' lines written last clock (a read in that clock missed
    // them).
    logic z_prev_valid, c_prev_valid;
    line_t z_prev_line, c_prev_line;
    logic [15:0] z_prev_sel, c_prev_sel;
    logic [127:0] z_prev_data, c_prev_data;
    always_ff @(posedge clk) begin
        z_prev_valid <= z_line_valid && !clear;
        z_prev_line <= z_line_line;
        z_prev_sel <= z_line_sel;
        z_prev_data <= z_line_data;
        c_prev_valid <= c_line_valid && !clear;
        c_prev_line <= c_line_line;
        c_prev_sel <= c_line_sel;
        c_prev_data <= c_line_data;
    end
    wire [15:0] z_acc_sel [2], c_acc_sel [2];
    wire [127:0] z_acc_data [2], c_acc_data [2];
    // A line as the pixels before see it: the cache's copy, then what the
    // combiner wrote last clock, writes this clock, and holds.
    function automatic logic [127:0] latest(input logic [127:0] q, input line_t ln,
            input logic pv, input line_t pl, input logic [15:0] ps, input logic [127:0] pd,
            input logic lv, input line_t ll, input logic [15:0] ls, input logic [127:0] ld,
            input line_t al, input logic [15:0] as, input logic [127:0] ad);
        logic [127:0] r;
        r = q;
        for (int b = 0; b < 16; b++) begin
            if (pv && pl == ln && ps[b]) r[b*8 +: 8] = pd[b*8 +: 8];
            if (lv && ll == ln && ls[b]) r[b*8 +: 8] = ld[b*8 +: 8];
            if (al == ln && as[b]) r[b*8 +: 8] = ad[b*8 +: 8];
        end
        return r;
    endfunction

    // ======================================================== front end
    // Gapless spans, as in the 2D unit: the next span is set up while the
    // one before is drawn. P0 steps the pixel and reads its Z line, P1
    // picks the Z word (forwarding the Z combiner's writes), P2 tests Z,
    // writes it and hands the pixel on. A pixel waits at P0 while the one
    // in P1 may write its Z word.
    typedef struct packed {
        logic draw;                // colour this pixel
        logic [21:0] daddr;        // destination byte address
        logic [7:0] r, g, b, a;    // source colour, clamped
        logic last;                // the span's last pixel
        logic [17:0] pair;         // the destination cache sets of its line pair
        slot_t slot;
        logic [1:0] bpp;
        logic blend;
    } pixel_t;
    localparam int PF_DEPTH = 32;
    pixel_t pf_in, pf_head;
    wire pf_push;
    wire pf_empty, pf_pop;
    wire [5:0] pf_count;
    virge_fifo #(.WIDTH($bits(pixel_t)), .DEPTH(PF_DEPTH)) pixels (
        .clk, .reset(clear), .push(pf_push), .push_data(pf_in), .full(),
        .pop(pf_pop), .pop_data(pf_head), .empty(pf_empty), .count(pf_count)
    );

    logic nx_valid;
    span_t nx_s;
    logic [21:0] nx_daddr, nx_zaddr;
    logic nx_yin;

    logic p_act;
    span_t ps;
    logic [12:0] pi;
    logic signed [12:0] px;
    logic [21:0] daddr, zaddr;
    attr_t cur;
    logic p_yin;

    wire z_ready;                  // the Z combiner takes P2's pixel
    wire t_room;                   // the texture unit takes P2's pixel
    // The FIFO keeps room for the pixels in P2 and the texture unit's
    // input and output, which skip the unit while it is empty.
    wire adv_f = z_ready && t_room && pf_count <= 6'(PF_DEPTH - 3);
    wire last_pixel = pi + 13'd1 == ps.n;
    wire [15:0] z_ready_diff = z_fill_total - z_done_head;
    wire [15:0] d_ready_diff = d_fill_total - d_done_head;
    wire head_ready = !flight_empty && (!flight_head.z_look || (!z_done_empty && !z_ready_diff[15])) &&
                      (!flight_head.d_look || (!d_done_empty && !d_ready_diff[15]));

    // The command of the span being drawn.
    wire ctx_t pc = ctx[ps.slot];

    // P1 and P2.
    logic p1_valid, p2_valid;
    logic p1_mask, p2_mask;
    logic [15:0] p1_zs, p2_zs;
    logic [7:0] p1_r, p1_g, p1_b, p1_a;
    logic [21:0] p1_daddr, p1_zaddr;
    logic [31:0] p1_u, p1_v, p1_w, p1_d, p2_u, p2_v, p2_w, p2_d;
    logic p1_last;
    slot_t p1_slot, p2_slot;
    wire ctx_t p1x = ctx[p1_slot];

    // The pixel waits while the one in P1 may write its Z word (that one is
    // in the combiner by the time this one picks it).
    wire z_lock = pc.z_read && p1_valid && !p1_mask && p1x.z_write && p1_zaddr[21:1] == zaddr[21:1];
    wire issue = p_act && adv_f && !z_lock;
    wire span_end = issue && last_pixel;
    wire load_act = nx_valid && (!p_act || span_end);
    wire load_nx = head_ready && (!nx_valid || load_act);
    assign flight_pop = load_nx;
    assign flight_z_pop = load_nx && flight_head.z_look;
    assign flight_d_pop = load_nx && flight_head.d_look;

    // The Z line of the pixel entering P1, or again of the one waiting
    // there.
    logic [127:0] z_q;
    always_ff @(posedge clk)
        z_q <= z_data[s3d_set(adv_f ? zaddr[21:4] : p1_zaddr[21:4])];
    wire line_t p1_line = p1_zaddr[21:4];
    wire [127:0] z_now = latest(z_q, p1_line, z_prev_valid, z_prev_line, z_prev_sel, z_prev_data,
                                z_line_valid, z_line_line, z_line_sel, z_line_data,
                                z_held[p1_line[0]], z_acc_sel[p1_line[0]], z_acc_data[p1_line[0]]);
    logic p2_last;
    pixel_t p2_px;
    logic [15:0] p2_zword;
    logic [21:0] p2_zaddr;

    function automatic logic [7:0] clamp8(input logic [31:0] v);
        // v >> 7, clamped to 0-255
        if (v[31]) return 8'd0;
        if (v[30:15] != '0) return 8'hFF;
        return v[14:7];
    endfunction
    function automatic logic zpass(input logic [2:0] c, input logic [15:0] zs, input logic [15:0] zb);
        case (c)
            3'd0: return 1'b0;
            3'd1: return zs > zb;
            3'd2: return zs == zb;
            3'd3: return zs >= zb;
            3'd4: return zs < zb;
            3'd5: return zs != zb;
            3'd6: return zs <= zb;
            default: return 1'b1;
        endcase
    endfunction

    // Line endpoint masks and clipping, per pixel (P0).
    wire before0 = pc.line_dir ? px < pc.end0 : px > pc.end0;
    wire after1 = pc.line_dir ? px > pc.end1 : px < pc.end1;
    wire p_first = pi == 13'd0;
    wire line_masked = pc.is_line && (p_first ? (ps.first_line && before0) || (ps.last_line && after1)
                                              : before0 || after1);
    wire clip_masked = pc.is_line && pc.hc && !(p_yin && px >= pc.clip_lx && px <= pc.clip_rx);

    // P2: the Z test.
    wire ctx_t zx = ctx[p2_slot];
    wire [15:0] zb_word = p2_zword;
    logic p2_draw, p2_zw;
    logic [15:0] p2_zdata;
    always_comb begin
        p2_draw = 1'b1;
        p2_zw = 1'b0;
        p2_zdata = p2_zs;
        case (zx.zmode)
            2'd0:
                if (zx.z_test) begin
                    p2_draw = zpass(zx.zcomp, p2_zs, zb_word);
                    p2_zw = p2_draw && zx.zup;
                end
            2'd1: begin
                p2_draw = 1'b0;
                p2_zw = zx.zup && (!zb_word[15] || zpass(zx.zcomp, {1'b0, p2_zs[15:1]}, {1'b0, zb_word[14:0]}));
                p2_zdata = {1'b1, p2_zs[15:1]};
            end
            2'd2: p2_draw = zb_word[15] && zb_word[14:0] == p2_zs[15:1];
            default: ;
        endcase
        if (p2_mask) begin
            p2_draw = 1'b0;
            p2_zw = 1'b0;
        end
    end

    // The pixel into the texture unit, which hands it to the FIFO.
    typedef struct packed {
        logic draw;
        logic [21:0] daddr;
        logic last;
        logic [17:0] pair;
        slot_t slot;
        logic [1:0] bpp;
        logic blend;
    } tpay_t;
    logic t_in_valid;
    tpay_t t_in;
    wire t_out_valid, t_idle;
    wire [31:0] t_out_rgba;
    tpay_t t_out;
    logic [31:0] t_in_rgba, t_in_u, t_in_v, t_in_w, t_in_d;
    always_ff @(posedge clk) begin
        t_in_valid <= 1'b0;
        if (clear) begin
            nx_valid <= 1'b0;
            p_act <= 1'b0;
            p1_valid <= 1'b0;
            p2_valid <= 1'b0;
        end else begin
            if (load_nx) begin
                automatic logic [13:0] start_d, start_z;
                automatic span_t h;
                automatic ctx_t hcx;
                h = flight_head.s;
                hcx = ctx[h.slot];
                start_d = h.dir ? 14'd0 : times_bpp(h.n - 13'd1, hcx.bpp);
                start_z = h.dir ? 14'd0 : {h.n - 13'd1, 1'b0};
                nx_s <= h;
                nx_daddr <= h.d_lo + 22'(start_d);
                nx_zaddr <= h.z_lo + 22'(start_z);
                nx_yin <= h.y >= hcx.clip_ty && h.y <= hcx.clip_by;
                nx_valid <= 1'b1;
            end else if (load_act)
                nx_valid <= 1'b0;

            if (load_act) begin
                p_act <= 1'b1;
                ps <= nx_s;
                pi <= '0;
                px <= nx_s.x;
                daddr <= nx_daddr;
                zaddr <= nx_zaddr;
                p_yin <= nx_yin;
            end else if (span_end)
                p_act <= 1'b0;
            else if (issue) begin
                pi <= pi + 13'd1;
                px <= ps.dir ? px + 13'sd1 : px - 13'sd1;
                daddr <= ps.dir ? daddr + 22'(pc.bpp) : daddr - 22'(pc.bpp);
                zaddr <= ps.dir ? zaddr + 22'd2 : zaddr - 22'd2;
            end
            // The attributes step every pixel, across spans of a line too;
            // a triangle's span brings its own.
            if (load_act && nx_s.load) cur <= nx_s.attr;
            else if (issue) cur <= attr_add(cur, pc.pixel_d);

            if (adv_f) begin
                // P0 -> P1
                p1_valid <= issue;
                p1_mask <= line_masked || clip_masked;
                p1_zs <= cur.z[31] ? 16'd0 : cur.z[30:15];
                p1_r <= clamp8(cur.r);
                p1_g <= clamp8(cur.g);
                p1_b <= clamp8(cur.b);
                p1_a <= clamp8(cur.a);
                p1_daddr <= daddr;
                p1_zaddr <= zaddr;
                p1_last <= last_pixel;
                p1_slot <= ps.slot;
                p1_u <= cur.u;
                p1_v <= cur.v;
                p1_w <= cur.w;
                p1_d <= cur.d;
                p2_u <= p1_u;
                p2_v <= p1_v;
                p2_w <= p1_w;
                p2_d <= p1_d;
                // P1 -> P2
                p2_valid <= p1_valid;
                p2_mask <= p1_mask;
                p2_zs <= p1_zs;
                p2_zword <= z_now[{p1_zaddr[3:1], 4'b0000} +: 16];
                p2_zaddr <= p1_zaddr;
                p2_slot <= p1_slot;
                p2_last <= p1_last;
                p2_px <= '{draw: 1'b1, daddr: p1_daddr, r: p1_r, g: p1_g, b: p1_b, a: p1_a,
                           last: p1_last, pair: '0, slot: p1_slot, bpp: 2'd0, blend: 1'b0};
                // P2 -> texture unit
                if (p2_valid) begin
                    t_in_valid <= 1'b1;
                    t_in <= '{draw: p2_draw && zx.color_write, daddr: p2_px.daddr, last: p2_px.last,
                              pair: pair_addr(p2_px.daddr[21:4]), slot: p2_px.slot, bpp: zx.bpp, blend: zx.blend};
                    t_in_rgba <= {p2_px.r, p2_px.g, p2_px.b, p2_px.a};
                    t_in_u <= p2_u;
                    t_in_v <= p2_v;
                    t_in_w <= p2_w;
                    t_in_d <= p2_d;
                end
            end
        end
    end

    // Z writes.
    wire zq_valid, z_empty;
    line_t zq_line;
    wire [15:0] zq_sel;
    wire [127:0] zq_data;
    logic zq_pop;
    wire front_dry = !p_act && !nx_valid && !p1_valid && !p2_valid;
    assign z_retire = adv_f && p2_valid && p2_last;
    assign z_retire_slot = p2_slot;
    virge_s3d_comb z_comb (
        .clk, .clear,
        .in_valid(p2_valid), .in_take(adv_f), .in_write(p2_zw), .in_line(p2_zaddr[21:4]), .in_byte(p2_zaddr[3:0]),
        .in_bytes(2'd2), .in_data({8'h00, p2_zdata}), .ready(z_ready), .dry(front_dry),
        .out_valid(zq_valid), .out_line(zq_line), .out_sel(zq_sel), .out_data(zq_data), .out_pop(zq_pop),
        .empty(z_empty), .count(z_queued_count), .held_line(z_held), .held_valid(z_held_valid), .queued_lo(z_queued_lo),
        .queued_hi(z_queued_hi), .queued_valid(z_queued_valid), .push_ok(line_ok),
        .acc_sel_out(z_acc_sel), .acc_data_out(z_acc_data), .line_valid(z_line_valid), .line_line(z_line_line),
        .line_sel(z_line_sel), .line_data(z_line_data), .probe_set(z_probe_set), .probe_hit(z_probe_hit)
    );

    // ========================================================= back end
    // B0 reads the destination line pair, B1 picks the pixel (forwarding
    // the colour combiner's writes), BX forms the blend products, B2
    // divides and packs, B3 collects into lines. A blended pixel waits at
    // B0 while one in B1, BX or B2 draws over it.
    wire c_ready;
    wire adv_b = c_ready;
    function automatic logic overlap(input logic [21:0] a, input logic [1:0] an, input logic [21:0] b,
                                     input logic [1:0] bn);
        return a < b + 22'(bn) && b < a + 22'(an);
    endfunction
    logic d_lock;
    assign pf_pop = adv_b && !pf_empty && !d_lock;

    function automatic logic [23:0] window(input logic [127:0] even_q, input logic [127:0] odd_q,
                                           input logic [4:0] off);
        logic [255:0] pair;
        pair = off[4] ? {even_q, odd_q} : {odd_q, even_q};
        return pair[{1'b0, off[3:0], 3'b000} +: 24];
    endfunction
    // x / 255 for 0 <= x <= 65025.
    function automatic logic [7:0] div255(input logic [15:0] x);
        logic [16:0] s;
        s = 17'(x) + 17'd1 + 17'(x[15:8]);
        return s[15:8];
    endfunction

    logic b1_valid, bx_valid, b2_valid, b3_valid;
    pixel_t b1, bx;
    line_t b1_even, b1_odd;        // B1's line pair
    // The line pair of the pixel entering B1, or again of the one waiting
    // there.
    wire [17:0] b_pair = adv_b ? pf_head.pair : b1.pair;
    logic [127:0] d_even_q, d_odd_q;
    always_ff @(posedge clk) begin
        d_even_q <= d_even[b_pair[17:9]];
        d_odd_q <= d_odd[b_pair[8:0]];
    end
    wire line_t b0_line = pf_head.daddr[21:4];
    wire line_t b0_next = b0_line + 1'b1;
    wire [127:0] d_even_now = latest(d_even_q, b1_even, c_prev_valid, c_prev_line, c_prev_sel, c_prev_data,
                                     c_line_valid, c_line_line, c_line_sel, c_line_data,
                                     c_held[0], c_acc_sel[0], c_acc_data[0]);
    wire [127:0] d_odd_now = latest(d_odd_q, b1_odd, c_prev_valid, c_prev_line, c_prev_sel, c_prev_data,
                                    c_line_valid, c_line_line, c_line_sel, c_line_data,
                                    c_held[1], c_acc_sel[1], c_acc_data[1]);
    logic [4:0] b1_off;
    logic b2_draw, b3_draw;
    logic [21:0] b2_daddr, b3_daddr;
    logic [1:0] b2_bpp, b3_bpp;
    logic b2_blend, b2_last, b3_last;
    slot_t b2_slot, b3_slot;
    logic [7:0] b2_r, b2_g, b2_b, bx_dr, bx_dg, bx_db;
    logic [15:0] b2_pr, b2_pg, b2_pb;     // blend sums
    logic [23:0] b3_data;

    // The destination pixel as 8-bit channels.
    wire [23:0] dpix = window(d_even_now, d_odd_now, b1_off);
    always_comb
        d_lock = !pf_empty && pf_head.blend &&
                 ((b1_valid && b1.draw && overlap(pf_head.daddr, pf_head.bpp, b1.daddr, b1.bpp)) ||
                  (bx_valid && bx.draw && overlap(pf_head.daddr, pf_head.bpp, bx.daddr, bx.bpp)) ||
                  (b2_valid && b2_draw && overlap(pf_head.daddr, pf_head.bpp, b2_daddr, b2_bpp)));
    logic [7:0] dr, dg, db;
    always_comb begin
        case (b1.bpp)
            2'd1: begin dr = 8'd0; dg = 8'd0; db = dpix[7:0]; end
            2'd2: begin
                db = {dpix[4:0], dpix[4:2]};
                dg = {dpix[9:5], dpix[9:7]};
                dr = {dpix[14:10], dpix[14:12]};
            end
            default: begin db = dpix[7:0]; dg = dpix[15:8]; dr = dpix[23:16]; end
        endcase
    end

    always_ff @(posedge clk) begin
        if (clear) begin
            b1_valid <= 1'b0;
            bx_valid <= 1'b0;
            b2_valid <= 1'b0;
            b3_valid <= 1'b0;
        end else if (adv_b) begin
            // B0 -> B1
            b1_valid <= !pf_empty && !d_lock;
            b1 <= pf_head;
            b1_off <= pf_head.daddr[4:0];
            b1_even <= b0_line[0] ? b0_next : b0_line;
            b1_odd <= b0_line[0] ? b0_line : b0_next;
            // B1 -> BX
            bx_valid <= b1_valid;
            bx <= b1;
            bx_dr <= dr;
            bx_dg <= dg;
            bx_db <= db;
            // BX -> B2
            b2_valid <= bx_valid;
            b2_draw <= bx.draw;
            b2_daddr <= bx.daddr;
            b2_bpp <= bx.bpp;
            b2_blend <= bx.blend;
            b2_last <= bx.last;
            b2_slot <= bx.slot;
            b2_r <= bx.r;
            b2_g <= bx.g;
            b2_b <= bx.b;
            b2_pr <= 16'(bx.r) * 16'(bx.a) + 16'(bx_dr) * 16'(8'd255 - bx.a);
            b2_pg <= 16'(bx.g) * 16'(bx.a) + 16'(bx_dg) * 16'(8'd255 - bx.a);
            b2_pb <= 16'(bx.b) * 16'(bx.a) + 16'(bx_db) * 16'(8'd255 - bx.a);
            // B2 -> B3
            begin
                automatic logic [7:0] r, g, b;
                r = b2_blend ? div255(b2_pr) : b2_r;
                g = b2_blend ? div255(b2_pg) : b2_g;
                b = b2_blend ? div255(b2_pb) : b2_b;
                b3_valid <= b2_valid;
                b3_draw <= b2_draw;
                b3_daddr <= b2_daddr;
                b3_bpp <= b2_bpp;
                b3_last <= b2_last;
                b3_slot <= b2_slot;
                case (b2_bpp)
                    2'd1: b3_data <= {16'h0000, b};
                    2'd2: b3_data <= {8'h00, 1'b0, r[7:3], g[7:3], b[7:3]};
                    default: b3_data <= {r, g, b};
                endcase
            end
        end
    end

    wire cq_valid, c_empty;
    line_t cq_line;
    wire [15:0] cq_sel;
    wire [127:0] cq_data;
    logic cq_pop;
    wire back_dry = front_dry && !t_in_valid && t_idle && pf_empty && !pf_push && !b1_valid && !bx_valid && !b2_valid && !b3_valid;
    virge_s3d_comb c_comb (
        .clk, .clear,
        .in_valid(b3_valid), .in_take(adv_b), .in_write(b3_draw), .in_line(b3_daddr[21:4]), .in_byte(b3_daddr[3:0]),
        .in_bytes(b3_bpp), .in_data(b3_data), .ready(c_ready), .dry(back_dry),
        .out_valid(cq_valid), .out_line(cq_line), .out_sel(cq_sel), .out_data(cq_data), .out_pop(cq_pop),
        .empty(c_empty), .count(c_queued_count), .held_line(c_held), .held_valid(c_held_valid), .queued_lo(c_queued_lo),
        .queued_hi(c_queued_hi), .queued_valid(c_queued_valid), .push_ok(line_ok),
        .acc_sel_out(c_acc_sel), .acc_data_out(c_acc_data), .line_valid(c_line_valid), .line_line(c_line_line),
        .line_sel(c_line_sel), .line_data(c_line_data), .probe_set(d_probe_set), .probe_hit(d_probe_hit)
    );
    assign c_retire = adv_b && b3_valid && b3_last;
    assign c_retire_slot = b3_slot;

    assign quiet = back_dry && flight_empty && z_empty && c_empty;

    // Spans out of each combiner (their cache sets free up).
    always_ff @(posedge clk)
        if (clear) begin
            z_ret_seq <= '0;
            d_ret_seq <= '0;
        end else begin
            if (z_retire) z_ret_seq <= z_ret_seq + 1'b1;
            if (c_retire) d_ret_seq <= d_ret_seq + 1'b1;
        end

    // ========================================================= memory port
    // Reads first, as the pixels wait for them; writes when no read is
    // waiting or once a write queue fills (Z before colour). A read never
    // needs a queued write: a fill waits until its set has none, and a span
    // reading across the caches until no such write is held or queued.
    wire want_read = (z_run_valid || d_run_valid || t_run_valid) && !route_full;
    wire write_urgent = z_queued_count >= 5'd8 || c_queued_count >= 5'd8;
    wire want_write = (zq_valid || cq_valid) && (!want_read || write_urgent);
    assign req_valid = want_write || want_read;
    always_comb begin
        if (want_write && zq_valid)
            req = '{we: 1'b1, line: zq_line, count: 5'd1, sel: zq_sel, data: zq_data};
        else if (want_write)
            req = '{we: 1'b1, line: cq_line, count: 5'd1, sel: cq_sel, data: cq_data};
        else
            req = '{we: 1'b0, line: read_line, count: route_in.count, sel: '0, data: '0};
    end
    assign zq_pop = want_write && zq_valid && req_ready;
    assign cq_pop = want_write && !zq_valid && cq_valid && req_ready;
    assign write_accept = want_write && req_ready;
    assign read_accept = !want_write && want_read && req_ready;

    always_ff @(posedge clk) begin
        if (reset) begin
            reads_out <= '0;
            writes_out <= '0;
        end else begin
            reads_out <= reads_out + (read_accept ? 12'(route_in.count) : 12'd0) - (rsp_valid ? 12'd1 : 12'd0);
            writes_out <= writes_out + (write_accept ? 10'd1 : 10'd0) - (write_done ? 10'd1 : 10'd0);
        end
    end

    // ============================================================= status
    // Slots in use: spans pushed by the walker and not yet out of the back
    // end.
    always_ff @(posedge clk)
        for (int k = 0; k < NSLOT; k++)
            if (clear)
                use_count[k] <= '0;
            else
                use_count[k] <= use_count[k] + 8'(walk_push && walk_span.slot == slot_t'(k))
                                - 8'(c_retire && c_retire_slot == slot_t'(k));

    // Done once everything launched is in memory (one event for commands
    // that ran overlapped).
    logic drawing;                 // a command the unit draws has launched since
    wire drained = walk == W_IDLE && !walk_push && tri_flight == 4'd0 && !s1_valid && span_empty && !hd_valid &&
                   !cs_valid && quiet && writes_out == '0;
    always_ff @(posedge clk) begin
        done_event <= 1'b0;
        if (clear)
            drawing <= 1'b0;
        else if (launch) begin
            if (cmd[31] && (is_tri || is_line)) drawing <= 1'b1;
        end else if (drawing && drained) begin
            drawing <= 1'b0;
            done_event <= 1'b1;
        end
    end
    assign busy = launch || !drained || reads_out != '0 || writes_out != '0;
    // The next launch takes the slot after the walker's.
    assign regs_busy = launch || walk != W_IDLE || use_count[wslot + 1'b1] != '0;

    // The caches hold lines only while the unit is busy and no other
    // client writes memory. A write of colour into a line the Z cache may
    // hold clears it, as does a Z write for the destination cache (the
    // spans reading those lines waited for the writes).
    always_ff @(posedge clk) begin
        z_flush <= drained || ext_write ||
                   (cq_pop && z_cov_valid && cq_line >= z_cov_lo && cq_line <= z_cov_hi);
        d_flush <= drained || ext_write ||
                   (zq_pop && d_cov_valid && zq_line >= d_cov_lo && zq_line <= d_cov_hi);
    end
    // ============================================================ texture
    virge_s3d_tex #(.PW($bits(tpay_t)), .OUT_DEPTH(PF_DEPTH)) tex (
        .clk, .clear, .flush(drained || ext_write), .launch, .launch_slot(wslot + 1'b1), .regs,
        .in_valid(t_in_valid), .in_slot(t_in.slot), .in_draw(t_in.draw), .in_rgba(t_in_rgba),
        .in_u(t_in_u), .in_v(t_in_v), .in_w(t_in_w), .in_d(t_in_d), .in_pay(t_in), .in_room(t_room),
        .out_valid(t_out_valid), .out_rgba(t_out_rgba), .out_pay(t_out), .out_count(pf_count),
        .run_valid(t_run_valid), .run_bank(t_run_bank), .run_line(t_run_line), .run_count(t_run_count),
        .run_pop(t_run_pop), .fill_valid(t_fill_valid), .fill_bank(fill_head.dest[0]), .fill_set(fill_head.set),
        .fill_data(fill_head.data), .idle(t_idle)
    );
    assign pf_push = t_out_valid;
    assign pf_in = '{draw: t_out.draw, daddr: t_out.daddr, r: t_out_rgba[31:24], g: t_out_rgba[23:16],
                     b: t_out_rgba[15:8], a: t_out_rgba[7:0], last: t_out.last, pair: t_out.pair, slot: t_out.slot,
                     bpp: t_out.bpp, blend: t_out.blend};

    wire unused = &{1'b0, s2_valid};
endmodule
