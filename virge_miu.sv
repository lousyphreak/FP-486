// Memory interface unit and memory port controller (databook 7.5, MM8200-
// MM820C). Clients hand in read runs of 1-16 consecutive 16-byte lines or
// single-line writes with byte enables. The arbiter grants one client at a
// time. Once another client waits, the owner keeps the grant until its
// timeout (MM8208/MM820C, in clocks) expires; the next owner is the
// highest-priority waiter: primary stream when urgent, CPU, S3d engine, then
// primary stream. Grants change only between requests, so a client's replies
// stay in order. Granted requests pass through a two-entry queue, so the
// DDR3 stall never reaches a client combinationally. The issue stage expands
// runs into consecutive lines, keeps up to OUTSTANDING lines in flight and
// routes each acknowledge back through a tag queue. 64 lines cover a 32 bpp
// 640-pixel row inside one HDMI line even at 400 clocks of DDR3 latency.
module virge_miu #(
    parameter int OUTSTANDING = 64
) (
    input  wire clk, reset,
    input  wire [virge_pkg::CLIENTS-1:0] req_valid,
    output logic [virge_pkg::CLIENTS-1:0] req_ready,
    input  virge_pkg::mem_request_t req [virge_pkg::CLIENTS],
    input  wire stream_urgent,
    input  wire [7:0] timeout [virge_pkg::CLIENTS],
    // Read data returns in request order per client. Clients reserve room
    // for a run before requesting it, so these are never refused.
    output logic [virge_pkg::CLIENTS-1:0] rsp_valid,
    output logic [127:0] rsp_data,
    // A write from this client was acknowledged by memory.
    output logic [virge_pkg::CLIENTS-1:0] write_done,
    // Every line write as it is issued, for caches that must drop the line.
    output logic snoop_valid,
    output virge_pkg::client_t snoop_client,
    output virge_pkg::line_t snoop_line,
    output wire mem_cyc, mem_stb, mem_we,
    output virge_pkg::line_t mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire mem_stall, mem_ack,
    input  wire [127:0] mem_rdata
);
    import virge_pkg::*;
    localparam int TAG_WIDTH = 3;

    // ---------------------------------------------------------------- grant
    client_t owner;
    logic owner_valid;
    logic [7:0] grant_clocks;
    logic [CLIENTS-1:0] others;
    always_comb begin
        others = req_valid;
        if (owner_valid) others[owner] = 1'b0;
    end
    wire timed_out = grant_clocks >= timeout[owner];
    wire owner_continues = owner_valid && req_valid[owner] && !(|others && timed_out);

    // A timed-out owner gives the grant up to the waiters, even when it has
    // the highest priority; otherwise priority decides.
    client_t pick;
    logic pick_valid;
    logic [CLIENTS-1:0] candidates;
    always_comb begin
        candidates = owner_valid && req_valid[owner] && |others && timed_out ? others : req_valid;
        pick_valid = |req_valid;
        if (owner_continues) pick = owner;
        else if (candidates[CLIENT_STREAM] && stream_urgent) pick = CLIENT_STREAM;
        else if (candidates[CLIENT_CPU]) pick = CLIENT_CPU;
        else if (candidates[CLIENT_S3D]) pick = CLIENT_S3D;
        else pick = CLIENT_STREAM;
    end

    typedef struct packed {
        client_t client;
        mem_request_t request;
    } granted_t;
    granted_t grant_in, grant_head;
    wire grant_full, grant_empty;
    logic grant_pop;
    wire grant_push = pick_valid && !grant_full;
    assign grant_in = '{client: pick, request: req[pick]};
    always_comb begin
        req_ready = '0;
        if (grant_push) req_ready[pick] = 1'b1;
    end
    virge_fifo #(.WIDTH($bits(granted_t)), .DEPTH(2)) grant_queue (
        .clk, .reset, .push(grant_push), .push_data(grant_in), .full(grant_full),
        .pop(grant_pop), .pop_data(grant_head), .empty(grant_empty), .count()
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            owner <= CLIENT_CPU;
            owner_valid <= 1'b0;
            grant_clocks <= '0;
        end else if (grant_push) begin
            if (!owner_valid || pick != owner) begin
                owner <= pick;
                owner_valid <= 1'b1;
                grant_clocks <= '0;
            end else if (|others && grant_clocks != 8'hff)
                grant_clocks <= grant_clocks + 1'b1;
        end else if (owner_valid && !req_valid[owner]) begin
            // The owner went idle: the next request is granted afresh.
            owner_valid <= 1'b0;
        end else if (owner_valid && |others && grant_clocks != 8'hff)
            grant_clocks <= grant_clocks + 1'b1;
    end

    // ---------------------------------------------------------------- issue
    logic issue_valid, issue_we;
    client_t issue_client;
    line_t issue_line;
    logic [4:0] issue_remaining;
    logic [15:0] issue_sel;
    logic [127:0] issue_data;
    wire tags_full, tags_empty;
    assign mem_stb = issue_valid && !tags_full;
    wire accepted = mem_stb && !mem_stall;
    wire issue_last = issue_we || issue_remaining <= 5'd1;
    assign grant_pop = !grant_empty && (!issue_valid || (accepted && issue_last));

    always_ff @(posedge clk) begin
        if (reset)
            issue_valid <= 1'b0;
        else if (grant_pop) begin
            issue_valid <= 1'b1;
            issue_client <= grant_head.client;
            issue_we <= grant_head.request.we;
            issue_line <= grant_head.request.line;
            issue_remaining <= grant_head.request.we ? 5'd1 : grant_head.request.count;
            issue_sel <= grant_head.request.sel;
            issue_data <= grant_head.request.data;
        end else if (accepted) begin
            if (issue_last)
                issue_valid <= 1'b0;
            else begin
                issue_line <= issue_line + 1'b1;
                issue_remaining <= issue_remaining - 1'b1;
            end
        end
    end
    assign mem_we = issue_we;
    assign mem_addr = issue_line;
    assign mem_sel = issue_we ? issue_sel : 16'hffff;
    assign mem_wdata = issue_data;
    assign mem_cyc = issue_valid || !tags_empty;

    // ------------------------------------------------------------ responses
    wire [TAG_WIDTH-1:0] tag_head;
    virge_fifo #(.WIDTH(TAG_WIDTH), .DEPTH(OUTSTANDING)) tags (
        .clk, .reset, .push(accepted), .push_data({issue_we, issue_client}), .full(tags_full),
        .pop(mem_ack), .pop_data(tag_head), .empty(tags_empty), .count()
    );
    wire tag_we = tag_head[2];
    wire [1:0] tag_client = tag_head[1:0];

    always_ff @(posedge clk) begin
        rsp_data <= mem_rdata;
        snoop_client <= issue_client;
        snoop_line <= issue_line;
        if (reset) begin
            rsp_valid <= '0;
            write_done <= '0;
            snoop_valid <= 1'b0;
        end else begin
            for (int c = 0; c < CLIENTS; c++) begin
                rsp_valid[c] <= mem_ack && !tag_we && tag_client == 2'(c);
                write_done[c] <= mem_ack && tag_we && tag_client == 2'(c);
            end
            snoop_valid <= accepted && issue_we;
        end
    end
endmodule
