// Command DMA (databook 15.6.2 and 23.2, MM8590-MM859C): reads S3d register
// writes and image data from a 4 or 64 KiB ring in system memory and passes
// them to the S3d FIFO, as if the CPU had written them.
//
// The CPU fills the ring from the write pointer on, then writes the new write
// pointer with bit 16 (WPU) set. The core reads up to it and advances the read
// pointer. The ring holds blocks: a header, then its data.
//   bits 15-0   doublewords that follow
//   bits 29-16  bits 15-2 of the first register's MMIO offset
//   bit 31      image data, not registers
// A block may go on past an update of the write pointer.
//
// The system may still hold ring data in a cache or a write buffer when the
// write pointer arrives. Before the core reads up to a new write pointer, it
// raises sync_req and waits for sync_ack: from then on, reads return all that
// the CPU wrote before. sync_fault with it says that the ring is not in
// memory; nothing is read then, as after a PCI master abort.
//
// Memory is read in runs of up to 16 lines inside a 256-byte block, never past
// the write pointer's line. Writing the base, the read pointer or the enable
// drops what was read ahead and starts again at the read pointer.
module virge_cmd_dma (
    input  wire clk, reset,
    input  wire write,
    input  wire [3:2] addr,                 // offset bits 3-2 within 8590h-859Fh
    input  wire [3:0] sel,
    input  wire [31:0] wdata,
    output logic [31:0] rdata,
    input  wire master_enable,              // PCI command bit 2
    output wire [31:12] ring_base,
    output wire ring_large,                 // 64 KiB rather than 4 KiB
    output logic sync_req,                  // until sync_ack
    input  wire sync_ack, sync_fault,
    output logic req_valid,
    input  wire req_ready,
    output logic [31:4] req_line,
    output logic [4:0] req_count,
    input  wire rsp_valid,
    input  wire [127:0] rsp_data,
    output wire out_valid,
    output virge_pkg::s3d_write_t out,
    input  wire out_ready,
    output wire busy,                       // published data not yet passed on
    output logic done_event                 // the read pointer reached the write pointer
);
    import virge_pkg::*;
    localparam int ROOM = 32;               // lines read ahead
    typedef logic [15:2] ptr_t;

    // ============================================================ registers
    logic [31:12] base;
    logic big, enable, active;
    ptr_t write_ptr, read_ptr;
    ptr_t published;                        // the write pointer as of its last update
    wire ptr_t mask = {{4{big}}, 10'h3ff};
    assign ring_base = {base[31:16], base[15:12] & {4{!big}}};
    assign ring_large = big;

    wire write_base = write && addr == 2'd0;
    wire write_wp = write && addr == 2'd1;
    wire write_rp = write && addr == 2'd2;
    wire write_enable = write && addr == 2'd3 && sel[0];
    wire [31:0] wp_merged = merge32({16'h0, write_ptr, 2'b00}, wdata, sel);
    wire [31:0] rp_merged = merge32({16'h0, read_ptr, 2'b00}, wdata, sel);
    wire [31:0] base_merged = merge32({base, 10'h0, big, 1'b0}, wdata, sel);
    // While the DMA is off, the pointers are being set up: no WPU needed.
    wire publish = write_wp && ((sel[2] && wdata[16]) || !enable);

    wire allowed = enable && master_enable;
    logic restart, flushing;                // the clock after a change, and until the reads are back
    wire stopped = restart || flushing;
    logic update_pending, sync_stale;
    ptr_t sync_ptr, limit;                  // reads may go up to limit
    wire word_accept;

    always_ff @(posedge clk) begin
        if (reset) begin
            base <= '0;
            big <= 1'b0;
            enable <= 1'b0;
            active <= 1'b0;
            write_ptr <= '0;
            read_ptr <= '0;
            published <= '0;
            restart <= 1'b0;
        end else begin
            active <= allowed;
            restart <= write_base || write_rp || active != allowed;
            if (write_base) {base, big} <= {base_merged[31:12], base_merged[1]};
            if (write_enable) enable <= wdata[0];
            if (write_wp) write_ptr <= wp_merged[15:2];
            if (publish) published <= wp_merged[15:2];
            if (write_rp) read_ptr <= rp_merged[15:2];
            else if (word_accept) read_ptr <= (read_ptr + 1'b1) & mask;
            else if (restart) read_ptr <= read_ptr & mask;
        end
    end

    // The write pointer takes effect once the system has caught up.
    always_ff @(posedge clk) begin
        if (reset) begin
            update_pending <= 1'b0;
            sync_req <= 1'b0;
            sync_stale <= 1'b0;
            limit <= '0;
        end else begin
            if (sync_req) begin
                if (restart) sync_stale <= 1'b1;
                if (sync_ack) begin
                    sync_req <= 1'b0;
                    if (!sync_stale && !sync_fault) limit <= sync_ptr;
                end
            end else if (active && update_pending && !restart) begin
                sync_req <= 1'b1;
                sync_stale <= 1'b0;
                sync_ptr <= published & mask;
                update_pending <= 1'b0;
            end
            if (publish || (restart && active)) update_pending <= 1'b1;
            if (restart) limit <= read_ptr & mask;
        end
    end

    // ================================================================ reads
    // One run at a time, inside a 256-byte block of the ring.
    ptr_t fetch_ptr;
    wire in_block = limit[15:8] == fetch_ptr[15:8] && limit[7:2] > fetch_ptr[7:2];
    wire [6:0] run_end = in_block ? {1'b0, limit[7:2]} : 7'd64;     // doubleword in the block
    wire [6:0] run_last = run_end - 7'd1;
    wire [4:0] run_lines = {1'b0, run_last[5:2]} - {1'b0, fetch_ptr[7:4]} + 5'd1;
    logic [5:0] reserved, outstanding;      // lines with a place in the FIFO, lines still to come
    wire ends_full, ends_empty, lines_empty;
    wire plan = active && !stopped && !req_valid && fetch_ptr != limit && !ends_full &&
                reserved <= 6'(ROOM - 16);
    wire line_pop, end_pop;
    wire [6:0] run_end_head;
    wire [127:0] line_head;

    always_ff @(posedge clk) begin
        if (reset) begin
            req_valid <= 1'b0;
            reserved <= '0;
            outstanding <= '0;
            flushing <= 1'b0;
            fetch_ptr <= '0;
        end else begin
            outstanding <= outstanding + (plan ? 6'(run_lines) : 6'd0) - 6'(rsp_valid);
            reserved <= reserved + (plan ? 6'(run_lines) : 6'd0) - 6'(line_pop);
            if (plan) begin
                req_valid <= 1'b1;
                req_line <= {base[31:16], (base[15:12] & {4{!big}}) | fetch_ptr[15:12], fetch_ptr[11:4]};
                req_count <= run_lines;
                fetch_ptr <= in_block ? limit : {fetch_ptr[15:8] + 1'b1, 6'h00} & mask;
            end else if (req_ready)
                req_valid <= 1'b0;
            if (restart) begin
                flushing <= 1'b1;
                reserved <= '0;
                fetch_ptr <= read_ptr & mask;
            end else if (outstanding == 0)
                flushing <= 1'b0;
        end
    end

    virge_fifo #(.WIDTH(128), .DEPTH(ROOM)) lines (
        .clk, .reset(reset || stopped), .push(rsp_valid), .push_data(rsp_data), .full(),
        .pop(line_pop), .pop_data(line_head), .empty(lines_empty), .count()
    );
    virge_fifo #(.WIDTH(7), .DEPTH(4)) ends (
        .clk, .reset(reset || stopped), .push(plan), .push_data(run_end), .full(ends_full),
        .pop(end_pop), .pop_data(run_end_head), .empty(ends_empty), .count()
    );

    // ========================================================== doublewords
    logic [5:0] take;                       // the next one, in its 256-byte block
    logic word_valid;
    logic [31:0] word;
    wire out_full;
    assign word_accept = word_valid && !out_full && !stopped;
    wire take_word = !lines_empty && !ends_empty && (!word_valid || word_accept) && !stopped;
    wire run_done = {1'b0, take} + 7'd1 == run_end_head;
    assign line_pop = take_word && (take[1:0] == 2'd3 || run_done);
    assign end_pop = take_word && run_done;
    always_ff @(posedge clk) begin
        if (take_word) begin
            word <= line_head[take[1:0] * 32 +: 32];
            take <= take + 1'b1;
        end
        if (reset || stopped) begin
            word_valid <= 1'b0;
            take <= read_ptr[7:2];
        end else if (take_word) word_valid <= 1'b1;
        else if (word_accept) word_valid <= 1'b0;
    end

    // =============================================================== blocks
    logic [15:0] left;                      // doublewords of the block, 0 before a header
    logic [15:2] offset;
    logic image;
    wire header = left == 0;
    // The windows of the host's address decode. Others hold nothing that a
    // block can reach; their data is dropped.
    wire to_image = image || !offset[15] || offset[15:12] == 4'hD || offset[15:12] == 4'hE;
    wire to_s3d = offset[15:13] == 3'b101;
    logic passed;                           // a doubleword passed in the last clock
    always_ff @(posedge clk) begin
        passed <= word_accept && !reset;
        done_event <= passed && !stopped && read_ptr == limit;
        if (reset || write_base || write_rp)
            left <= '0;
        else if (word_accept) begin
            if (header) begin
                left <= word[15:0];
                offset <= word[29:16];
                image <= word[31];
            end else begin
                left <= left - 1'b1;
                offset <= offset + 1'b1;
            end
        end
    end

    s3d_write_t out_in;
    wire out_empty;
    assign out_in = '{image: to_image, reg_addr: offset[12:2], sel: 4'hf, data: word};
    virge_fifo #(.WIDTH($bits(s3d_write_t)), .DEPTH(4)) output_queue (
        .clk, .reset, .push(word_accept && !header && (to_image || to_s3d)), .push_data(out_in), .full(out_full),
        .pop(out_ready), .pop_data(out), .empty(out_empty), .count()
    );
    assign out_valid = !out_empty;
    assign busy = (allowed && (!active || stopped || update_pending || sync_req || read_ptr != limit)) || !out_empty;

    always_comb
        case (addr)
            2'd0: rdata = {base, 10'h0, big, 1'b0};
            2'd1: rdata = {15'h0, update_pending || sync_req, write_ptr, 2'b00};
            2'd2: rdata = {16'h0, read_ptr & mask, 2'b00};
            default: rdata = {31'h0, enable};
        endcase
endmodule
