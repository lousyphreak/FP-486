// The core's memory port: six readers, three writers, one 16-byte line a
// clock. Requests are pipelined; replies come in order. Writes are collected
// and sent together, as every change between reading and writing costs the
// DDR3 a few clocks, and they are sent when nothing is to be read.
//
// Nothing here compares addresses. Who writes a line and wants to read it
// again waits for the `marked` of the write, or until its queue is empty.
module g3d_mem #(
    parameter logic [g3d_pkg::READERS-1:0] READ = '1,      // the readers and writers that there are
    parameter logic [g3d_pkg::WRITERS-1:0] WRITE = '1
) (
    input  wire clk, reset,
    // Runs of 1 to 16 lines within 2 KiB. The reader has room for them.
    input  wire [g3d_pkg::READERS-1:0] rd_valid,
    output wire [g3d_pkg::READERS-1:0] rd_ready,
    input  wire [g3d_pkg::READERS-1:0][27:4] rd_line,
    input  wire [g3d_pkg::READERS-1:0][4:0] rd_count,
    output logic [g3d_pkg::READERS-1:0] rsp_valid,
    output logic [g3d_pkg::READERS-1:0][127:0] rsp_data,   // the same for all, in a register for every two
    input  wire [g3d_pkg::WRITERS-1:0] wr_valid,
    output wire [g3d_pkg::WRITERS-1:0] wr_ready,
    input  wire g3d_pkg::write_t [g3d_pkg::WRITERS-1:0] wr,
    output logic [g3d_pkg::WRITERS-1:0] wr_marked,
    output logic [g3d_pkg::WRITERS-1:0] wr_empty,
    input  wire wr_urgent,                 // someone waits for a queue to be empty
    // Wishbone
    output wire mem_cyc, mem_stb, mem_we,
    output wire [27:4] mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire mem_stall, mem_ack,
    input  wire [127:0] mem_rdata,
    output wire idle
);
    import g3d_pkg::*;
    localparam int WD = 64, WA = $clog2(WD);
    localparam int READ_BATCH = 63;

    wire [WRITERS-1:0] wq_valid, wq_full;
    logic [WRITERS-1:0] wq_pop;
    wire write_t [WRITERS-1:0] wq;
    wire [WRITERS-1:0][WA:0] wq_count;
    for (genvar i = 0; i < WRITERS; i++) begin : writers
        localparam int D = i == 2 ? WD / 2 : WD;                 // the clear unit's needs no patience
        wire [$clog2(D):0] count;
        assign wq_count[i] = (WA+1)'(count);
        if (WRITE[i])
            g3d_fifo #(.W($bits(write_t)), .DEPTH(D)) queue (
                .clk, .reset, .push(wr_valid[i] && !wq_full[i]), .din(wr[i]), .pop(wq_pop[i]), .dout(wq[i]), .valid(wq_valid[i]), .full(wq_full[i]), .count
            );
        else assign {wq[i], wq_valid[i], wq_full[i], count} = '0;
        assign wr_ready[i] = !wq_full[i];
    end

    // The output register, and the replies that are due. A second register
    // takes what comes while the first one is stalled, so that the stall goes
    // no further.
    typedef struct packed {
        logic stb, we;                     // a line that writes nothing is not sent
        logic [WRITERS-1:0] mark;
        logic [27:4] addr;
        logic [15:0] sel;
        logic [127:0] data;
    } out_t;
    out_t out, spare, out_in;
    logic out_valid, spare_valid;
    wire out_go = !out_valid || !out.stb || !mem_stall;
    wire out_free = !spare_valid;
    typedef struct packed {
        logic write;
        logic [2:0] who;
    } due_t;
    localparam int DD = 128;
    wire due_t due;
    wire [$clog2(DD):0] due_count;
    logic due_push;
    due_t due_in;
    wire due_room = due_count < ($clog2(DD)+1)'(DD - 2);
    g3d_fifo #(.W($bits(due_t)), .DEPTH(DD)) dues (
        .clk, .reset, .push(due_push), .din(due_in), .pop(mem_ack), .dout(due), .valid(), .full(), .count(due_count)
    );

    // Reads: a run at a time, the readers in turn. A reader goes on while it
    // asks for the same 2 KiB, for a while. Runs queue up here while others
    // are served, so that many go out together.
    localparam int RQ = 8;
    logic [READERS-1:0] rq_pop;
    wire [READERS-1:0] rq_valid, rq_full;
    wire [READERS-1:0][27:4] rq_line;
    wire [READERS-1:0][4:0] rq_count;
    for (genvar i = 0; i < READERS; i++) begin : readers
        if (READ[i])
            g3d_fifo #(.W(29), .DEPTH(RQ)) queue (
                .clk, .reset, .push(rd_valid[i] && !rq_full[i]), .din({rd_line[i], rd_count[i]}), .pop(rq_pop[i]), .dout({rq_line[i], rq_count[i]}),
                .valid(rq_valid[i]), .full(rq_full[i]), .count()
            );
        else assign {rq_line[i], rq_count[i], rq_valid[i], rq_full[i]} = '0;
        assign rd_ready[i] = !rq_full[i];
    end
    logic run_valid;
    logic [2:0] who, last;
    logic [27:4] line;
    logic [4:0] left;
    logic [2:0] stay;
    logic [2:0] pick;
    logic any;
    always_comb begin
        any = 1'b0;
        pick = last;
        for (int i = READERS; i >= 1; i--) begin
            automatic int n;
            n = int'(last) + i;
            if (n >= READERS) n -= READERS;
            if (rq_valid[n]) begin
                pick = 3'(n);
                any = 1'b1;
            end
        end
        if (rq_valid[last] && rq_line[last][27:11] == line[27:11] && stay != 0) pick = last;
    end
    // Writes: when enough have come together and enough was read, or there is
    // nothing to read
    logic writing;
    logic [1:0] writer;
    logic [5:0] burst;                     // lines written, or read, since the last change
    logic want_write, high;
    logic [1:0] fullest;
    wire next_writer = wq_count[fullest] >= (WA+1)'(WD / 4);
    logic [3:0] quiet;                     // clocks without reads
    always_comb begin
        want_write = wq_valid != '0;
        for (int i = 0; i < WRITERS; i++) wr_empty[i] = wq_count[i] == '0;
        fullest = 2'd0;
        for (int i = 1; i < WRITERS; i++) if (wq_count[i] > wq_count[fullest]) fullest = 2'(i);
        high = wr_urgent && want_write;
        for (int i = 0; i < WRITERS; i++) high |= wq_count[i] >= (WA+1)'(WD / 2);
    end
    wire run_end = run_valid && !writing && out_free && due_room && left == 5'd1;
    wire turn = high && (burst >= 6'(READ_BATCH) || !any || wr_urgent);      // to writes
    wire take_run = any && (!run_valid || run_end) && !turn && !writing;
    wire send_read = run_valid && !writing && out_free && due_room;
    wire send_write = writing && wq_valid[writer] && out_free && due_room;
    always_comb begin
        rq_pop = '0;
        if (take_run) rq_pop[pick] = 1'b1;
        wq_pop = '0;
        if (send_write) wq_pop[writer] = 1'b1;
        due_push = send_read || (send_write && wq[writer].sel != 0);
        due_in = '{write: writing, who: who};
    end
    always_comb begin
        out_in = '{stb: due_push, we: writing, mark: '0, addr: writing ? wq[writer].line : line, sel: writing ? wq[writer].sel : '1, data: wq[writer].data};
        out_in.mark[writer] = send_write && wq[writer].mark;
    end
    wire out_push = send_read || send_write;
    (* keep = "true" *) logic [127:0] reply;
    (* keep = "true" *) logic [(READERS+1)/2-1:0][127:0] replies;
    logic [READERS-1:0] reply_to;
    always_comb for (int i = 0; i < READERS; i++) rsp_data[i] = replies[i / 2];
    always_ff @(posedge clk) begin
        if (out_go) begin
            out <= spare_valid ? spare : out_in;
            out_valid <= spare_valid || out_push;
            spare_valid <= 1'b0;
        end else if (out_push) begin
            spare <= out_in;
            spare_valid <= 1'b1;
        end
        if (send_read) begin
            line <= line + 1'b1;
            left <= left - 1'b1;
            if (run_end) run_valid <= 1'b0;
        end
        if (take_run) begin
            run_valid <= 1'b1;
            who <= pick;
            last <= pick;
            line <= rq_line[pick];
            left <= rq_count[pick];
            stay <= pick == last ? stay - 3'(stay != 0) : 3'd7;
        end
        quiet <= run_valid || any ? '0 : quiet + 4'(!(&quiet));
        if (!writing) begin
            if (send_read && !(&burst)) burst <= burst + 1'b1;
            writer <= fullest;
            // Between runs only: a write must not come between a run's lines
            if (want_write && (turn || (&quiet[2:0] && !any)) && (!run_valid || run_end)) begin
                writing <= 1'b1;
                burst <= '0;
            end
        end else begin
            if (send_write) burst <= burst + 1'b1;
            if (!wq_valid[writer] || (send_write && &burst)) begin
                writer <= fullest;         // another queue may be full as well
                if (!wq_valid[writer] ? !next_writer : 1'b1) begin
                    writing <= 1'b0;
                    burst <= '0;
                end
            end
        end
        reply <= mem_rdata;
        for (int i = 0; i < READERS; i++) begin
            reply_to[i] <= mem_ack && !due.write && due.who == 3'(i) && !reset;
        end
        for (int i = 0; i < (READERS + 1) / 2; i++) replies[i] <= reply;
        rsp_valid <= reset ? '0 : reply_to;
        if (reset) begin
            {out_valid, spare_valid, run_valid, writing, last, stay, burst} <= '0;
        end
    end
    // A mark is the line's own acceptance.
    assign wr_marked = out.mark & {WRITERS{out_valid && out_go}};
    assign mem_stb = out_valid && out.stb;
    assign mem_cyc = mem_stb || due_count != 0;
    assign mem_we = out.we;
    assign mem_addr = out.addr;
    assign mem_sel = out.sel;
    assign mem_wdata = out.data;
    assign idle = !out_valid && !spare_valid && due_count == 0 && !run_valid && rq_valid == '0 && wq_valid == '0;
endmodule
