// Tags of one of the S3d 3D unit's line caches (Z words, destination
// pixels): 1024 direct-mapped sets of one 16-byte line, looked up one line
// per clock in span order, and the fill reads the misses need, gathered
// into runs.
//
// A set's entry holds the tag, whether the line's data is in the cache
// (a span that only writes a line takes the set without reading it), and
// the sequence number of the last span that used it. A set is in use while
// that span has not retired (ret_seq: every span before it has); its line
// stays until then. A lookup:
//
//   hit      the line is there (with data, if the span reads it): the span
//            takes the set too.
//   miss     the set is taken for the line, once no span still uses it and,
//            when the line is to be read, once no write to the set waits in
//            the combiner (the cache and memory would disagree): the read
//            would miss that write, or the write would land on the new line.
//
// Lookups finish in order, so a later span's hit never runs ahead of the
// fill an earlier one started; the unit counts fills per cache. The valid
// bits clear at once (flush); the data of sets still in use stays.
//
// With SET_BITS 9 the cache holds lines of one parity only (the texture
// caches): its 512 sets are the 1024-set hash without its lowest bit,
// which is the line's.
module virge_s3d_tags #(
    parameter int SET_BITS = 10
) (
    input  wire clk, clear,
    input  wire flush,
    // The line to look up.
    input  wire in_valid,              // (taken while in_ready)
    input  virge_pkg::line_t in_line,
    input  wire in_fill,               // read the line on a miss
    input  wire in_last,               // the span's last line in this cache
    input  wire [15:0] in_seq,         // the span's sequence number
    output wire in_ready,
    input  wire [15:0] ret_seq,        // the oldest span still in use
    output wire [9:0] probe_set,       // the set being decided
    input  wire probe_hit,             // writes to it wait in the combiner
    // The decision.
    output wire dec_valid,
    output wire dec_fill,              // a fill read for the line
    output wire dec_last,
    output wire [15:0] dec_seq,
    output wire dec_hit,
    output wire blocked,
    // Fill runs, oldest first.
    output wire run_valid,
    output virge_pkg::line_t run_line,
    output wire [4:0] run_count,
    output wire [15:0] run_seq,
    input  wire run_pop,
    // A range covering every line that may be valid.
    output virge_pkg::line_t cov_lo, cov_hi,
    output logic cov_valid
);
    import virge_pkg::*;

    typedef struct packed {
        logic [7:0] tag;
        logic data;
        logic [15:0] seq;
    } entry_t;
    localparam int SETS = 1 << SET_BITS;
    // One word per set, so the entry is one block RAM rather than one per
    // field.
    (* ram_style = "block" *) logic [$bits(entry_t)-1:0] tags [SETS];
    logic [SETS-1:0] valid;
    function automatic logic [SET_BITS-1:0] set_of(input line_t l);
        logic [9:0] s;
        s = s3d_set(l);
        return s[9:10-SET_BITS];
    endfunction

    // Lines wait in a short queue, so taking them depends on no decision.
    typedef struct packed {
        line_t line;
        logic fill, last;
        logic [15:0] seq;
    } look_t;
    look_t q_head;
    wire q_empty, q_full;
    wire take;
    wire look_t q_in = '{line: in_line, fill: in_fill, last: in_last, seq: in_seq};
    virge_fifo #(.WIDTH($bits(look_t)), .DEPTH(4)) queue (
        .clk, .reset(clear), .push(in_valid && !q_full), .push_data(q_in), .full(q_full),
        .pop(take), .pop_data(q_head), .empty(q_empty), .count()
    );
    assign in_ready = !q_full;

    // B holds the line being decided, with its entry as read in the clock
    // it came in (or as B wrote it then).
    logic b_valid, b_fill, b_last, b_vbit, b_fwd;
    line_t b_line;
    logic [15:0] b_seq;
    entry_t b_read, b_fwd_ent;
    wire entry_t ent = b_fwd ? b_fwd_ent : b_read;

    wire match = b_vbit && ent.tag == b_line[17:10];
    wire hit = match && (ent.data || !b_fill);
    wire [15:0] age = ent.seq - ret_seq, window = b_seq - ret_seq;
    wire in_use = age < window;
    wire [4:0] run_used;
    // (Room for this fill's run and the one being gathered.)
    assign blocked = b_valid && !hit && (in_use || (b_fill && (probe_hit || run_used >= 5'd14)));
    wire go = b_valid && !blocked;
    wire entry_t w_ent = '{tag: b_line[17:10], data: hit ? ent.data : b_fill, seq: b_seq};
    logic [SET_BITS-1:0] b_set;
    wire [SET_BITS-1:0] in_set = set_of(q_head.line);
    if (SET_BITS == 10) begin : g_probe
        assign probe_set = 10'(b_set);
    end else begin : g_probe_half
        assign probe_set = {b_set, b_line[0]};
    end

    assign dec_valid = go;
    assign dec_fill = go && !hit && b_fill;
    assign dec_last = b_last;
    assign dec_seq = b_seq;
    assign dec_hit = hit;

    assign take = !q_empty && (!b_valid || go);
    always_ff @(posedge clk) begin
        if (go) tags[b_set] <= w_ent;
        if (take) b_read <= tags[in_set];
    end

    always_ff @(posedge clk) begin
        if (clear) begin
            b_valid <= 1'b0;
            valid <= '0;
            cov_valid <= 1'b0;
        end else begin
            if (flush)
                valid <= '0;
            else if (go)
                valid[b_set] <= 1'b1;
            if (flush)
                cov_valid <= 1'b0;
            else if (go && !hit) begin
                cov_lo <= !cov_valid || b_line < cov_lo ? b_line : cov_lo;
                cov_hi <= !cov_valid || b_line > cov_hi ? b_line : cov_hi;
                cov_valid <= 1'b1;
            end
            if (take) begin
                b_valid <= 1'b1;
                b_line <= q_head.line;
                b_set <= in_set;
                b_fill <= q_head.fill;
                b_last <= q_head.last;
                b_seq <= q_head.seq;
                b_fwd <= go && b_set == in_set;
                b_fwd_ent <= w_ent;
                b_vbit <= !flush && ((go && b_set == in_set) || valid[in_set]);
            end else begin
                if (go) b_valid <= 1'b0;
                if (flush) b_vbit <= 1'b0;
            end
        end
    end

    // Runs: consecutive fills in consecutive clocks, up to 16 lines inside
    // a 2 KiB row.
    logic r_valid;
    line_t r_line;
    logic [4:0] r_count;
    logic [15:0] r_seq;
    wire extend = r_valid && dec_fill && b_line == r_line + line_t'(r_count) && r_count != 5'd16 &&
                  b_line[6:0] != 7'd0;
    wire r_push = r_valid && !extend;
    typedef struct packed {
        line_t line;
        logic [4:0] count;
        logic [15:0] seq;
    } run_t;
    run_t run_head;
    wire run_t r_run = '{line: r_line, count: r_count, seq: r_seq};
    wire run_empty;
    virge_fifo #(.WIDTH($bits(run_t)), .DEPTH(16)) runs (
        .clk, .reset(clear), .push(r_push), .push_data(r_run), .full(),
        .pop(run_pop), .pop_data(run_head), .empty(run_empty), .count(run_used)
    );
    assign run_valid = !run_empty;
    assign run_line = run_head.line;
    assign run_count = run_head.count;
    assign run_seq = run_head.seq;
    always_ff @(posedge clk)
        if (clear)
            r_valid <= 1'b0;
        else if (extend)
            r_count <= r_count + 5'd1;
        else if (dec_fill) begin
            r_valid <= 1'b1;
            r_line <= b_line;
            r_count <= 5'd1;
            r_seq <= b_seq;
        end else
            r_valid <= 1'b0;
endmodule
