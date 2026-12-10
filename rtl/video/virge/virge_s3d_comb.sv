// Write combining for the S3d 3D unit: the bytes of a stream of pixels
// collect in whole memory lines, which leave for memory with byte enables
// through a write queue. The destination is never read just to merge into
// it.
//
// Two accumulators hold one line each, by line parity, so a pixel that
// straddles two lines lands in both. A line is finished once a pixel
// arrives that touches neither of the lines it holds, or when the stream
// runs dry. Pixels that do not write still move the stream on.
//
// A finished line also goes to the unit's cache (line_*), in the clock it
// enters the queue; the cache may refuse lines for a while (push_ok).
// What has not reached the cache yet (the accumulators and the line on its
// way) is visible for forwarding, and probe_hit tells whether any line
// still held, on its way or queued for memory falls in a given cache set.
module virge_s3d_comb (
    input  wire clk, clear,
    // The pixel of the stage feeding the combiner, taken when take is set
    // (only while ready).
    input  wire in_valid,
    input  wire in_take,
    input  wire in_write,
    input  virge_pkg::line_t in_line,
    input  wire [3:0] in_byte,
    input  wire [1:0] in_bytes,        // 1-3
    input  wire [23:0] in_data,
    output wire ready,
    input  wire dry,                   // no pixel will come for now
    input  wire push_ok,               // the cache takes a line next clock
    // Write queue head.
    output wire out_valid,
    output virge_pkg::line_t out_line,
    output wire [15:0] out_sel,
    output wire [127:0] out_data,
    input  wire out_pop,
    output wire empty,                 // nothing held or queued
    output wire [4:0] count,           // lines queued
    // Lines with bytes still on their way to memory: the two accumulators,
    // and a range covering every line queued since the queue was last
    // empty (for read-after-write checks).
    output virge_pkg::line_t held_line [2],
    output wire [1:0] held_valid,
    output virge_pkg::line_t queued_lo, queued_hi,
    output logic queued_valid,
    // The accumulators (sel is zero where nothing is held).
    output wire [15:0] acc_sel_out [2],
    output wire [127:0] acc_data_out [2],
    // The line entering the queue (and the cache) this clock.
    output wire line_valid,
    output virge_pkg::line_t line_line,
    output wire [15:0] line_sel,
    output wire [127:0] line_data,
    input  wire [9:0] probe_set,
    output logic probe_hit
);
    import virge_pkg::*;

    typedef struct packed {
        line_t line;
        logic [15:0] sel;
        logic [127:0] data;
    } write_t;
    write_t wq_in, wq_head;
    logic wq_push;
    wire wq_empty;
    wire [4:0] wq_count;
    virge_fifo #(.WIDTH($bits(write_t)), .DEPTH(16)) write_queue (
        .clk, .reset(clear), .push(wq_push), .push_data(wq_in), .full(),
        .pop(out_pop), .pop_data(wq_head), .empty(wq_empty), .count(wq_count)
    );
    assign out_valid = !wq_empty;
    assign out_line = wq_head.line;
    assign out_sel = wq_head.sel;
    assign out_data = wq_head.data;
    assign count = wq_count;

    line_t acc_line [2];
    logic [9:0] acc_set [2];        // their cache sets
    logic [9:0] wq_set;
    logic [15:0] acc_sel [2];
    logic [127:0] acc_data [2];
    logic [1:0] acc_used;

    wire [4:0] last_byte = {1'b0, in_byte} + 5'(in_bytes) - 5'd1;
    wire line_t l0 = in_line;
    wire line_t l1 = last_byte[4] ? in_line + 1'b1 : in_line;
    logic [1:0] stale;
    always_comb
        for (int k = 0; k < 2; k++)
            stale[k] = acc_used[k] && acc_line[k] != l0 && acc_line[k] != l1;
    // Two finished lines with data cannot both leave in one clock.
    wire conflict = in_valid && stale[0] && stale[1] && acc_sel[0] != '0 && acc_sel[1] != '0;
    // The queue push is registered: keep room for it.
    wire room = wq_count <= 5'd13;
    wire go = room && push_ok;
    // A pixel that finishes a line waits while the cache cannot take it.
    wire finishes = (stale[0] && acc_sel[0] != '0) || (stale[1] && acc_sel[1] != '0);
    assign ready = room && !conflict && (push_ok || !finishes);
    assign empty = acc_used == 2'b00 && wq_empty && !wq_push;
    assign held_line = acc_line;
    assign held_valid = {acc_used[1] && acc_sel[1] != '0, acc_used[0] && acc_sel[0] != '0};
    for (genvar k = 0; k < 2; k++) begin : gen_acc
        assign acc_sel_out[k] = acc_used[k] ? acc_sel[k] : '0;
        assign acc_data_out[k] = acc_data[k];
    end
    assign line_valid = wq_push;
    assign line_line = wq_in.line;
    assign line_sel = wq_in.sel;
    assign line_data = wq_in.data;

    // The cache sets of the queued lines, by queue slot.
    logic [9:0] q_set [16];
    logic [15:0] q_used;
    logic [3:0] q_wp, q_rp;
    always_ff @(posedge clk)
        if (clear) begin
            q_used <= '0;
            q_wp <= '0;
            q_rp <= '0;
        end else begin
            if (out_pop && !wq_empty) begin
                q_used[q_rp] <= 1'b0;
                q_rp <= q_rp + 1'b1;
            end
            if (wq_push) begin
                q_set[q_wp] <= wq_set;
                q_used[q_wp] <= 1'b1;
                q_wp <= q_wp + 1'b1;
            end
        end
    always_comb begin
        probe_hit = wq_push && wq_set == probe_set;
        for (int k = 0; k < 2; k++)
            probe_hit |= held_valid[k] && acc_set[k] == probe_set;
        for (int k = 0; k < 16; k++)
            probe_hit |= q_used[k] && q_set[k] == probe_set;
    end

    // The line leaving for the queue this clock, if any.
    logic push_now;
    line_t push_line;
    always_comb begin
        push_now = 1'b0;
        push_line = acc_line[0];
        if (in_take && in_valid) begin
            for (int k = 0; k < 2; k++)
                if (stale[k] && acc_sel[k] != '0) begin
                    push_now = 1'b1;
                    push_line = acc_line[k];
                end
        end else if (go && (conflict || (dry && acc_used != 2'b00))) begin
            push_now = acc_sel[!acc_used[0]] != '0;
            push_line = acc_line[!acc_used[0]];
        end
    end
    always_ff @(posedge clk)
        if (clear)
            queued_valid <= 1'b0;
        else if (push_now) begin
            queued_lo <= !queued_valid || push_line < queued_lo ? push_line : queued_lo;
            queued_hi <= !queued_valid || push_line > queued_hi ? push_line : queued_hi;
            queued_valid <= 1'b1;
        end else if (wq_empty && !wq_push)
            queued_valid <= 1'b0;

    always_ff @(posedge clk) begin
        wq_push <= 1'b0;
        if (clear)
            acc_used <= '0;
        else if (in_take && in_valid) begin
            for (int k = 0; k < 2; k++)
                if (stale[k]) begin
                    acc_used[k] <= 1'b0;
                    if (acc_sel[k] != '0) begin
                        wq_push <= 1'b1;
                        wq_in <= '{line: acc_line[k], sel: acc_sel[k], data: acc_data[k]};
                        wq_set <= acc_set[k];
                    end
                end
            for (int k = 0; k < 2; k++) begin
                automatic line_t l;
                l = k[0] == l0[0] ? l0 : l1;
                if (l[0] == k[0]) begin
                    automatic logic [15:0] sel;
                    automatic logic [127:0] bytes;
                    automatic logic keep;
                    keep = acc_used[k] && acc_line[k] == l;
                    sel = keep ? acc_sel[k] : '0;
                    bytes = keep ? acc_data[k] : '0;
                    for (int b = 0; b < 3; b++) begin
                        automatic logic [4:0] o;
                        o = {1'b0, in_byte} + 5'(b);
                        if (b < 32'(in_bytes) && (o[4] ? l1 : l0) == l && in_write) begin
                            sel[o[3:0]] = 1'b1;
                            bytes[{o[3:0], 3'b000} +: 8] = in_data[b*8 +: 8];
                        end
                    end
                    acc_line[k] <= l;
                    acc_set[k] <= s3d_set(l);
                    acc_sel[k] <= sel;
                    acc_data[k] <= bytes;
                    acc_used[k] <= 1'b1;
                end
            end
        end else if (go && (conflict || (dry && acc_used != 2'b00))) begin
            // One line leaves: the first of two that must (the pixel waits),
            // or what is left once the stream runs dry.
            automatic logic k;
            k = !acc_used[0];
            acc_used[k] <= 1'b0;
            if (acc_sel[k] != '0) begin
                wq_push <= 1'b1;
                wq_in <= '{line: acc_line[k], sel: acc_sel[k], data: acc_data[k]};
                wq_set <= acc_set[k];
            end
        end
    end
endmodule
