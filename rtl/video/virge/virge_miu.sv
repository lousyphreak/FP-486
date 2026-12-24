// Memory interface unit and memory port controller (databook 7.5, MM8200-
// MM820C). Clients hand in read runs of 1-16 consecutive 16-byte lines or
// single-line writes with byte enables. The arbiter grants one client at a
// time. Once another client waits, the owner keeps the grant until its
// timeout (MM8208/MM820C, in clocks) expires; the next owner is the
// highest-priority waiter: CPU, S3d engine, then command DMA. The primary
// stream has its own port to memory (virge_display.sv). Grants change only
// between requests, so a client's replies stay in order. Granted requests
// pass through a two-entry queue, so the DDR3 stall never reaches a client
// combinationally. The issue stage expands runs into consecutive lines, keeps
// up to OUTSTANDING lines in flight and routes each acknowledge back through
// a tag queue.
//
// Memory is the board's shared DDR3: video memory is its 4 MiB page VRAM_PAGE,
// and the command DMA reads the system's, with full addresses.
module virge_miu #(
    parameter int OUTSTANDING = 64,
    parameter logic [27:22] VRAM_PAGE = 6'h3e
) (
    input  wire clk, reset,
    input  wire [virge_pkg::CLIENTS-1:0] req_valid,
    output logic [virge_pkg::CLIENTS-1:0] req_ready,
    input  virge_pkg::mem_request_t req [virge_pkg::CLIENTS],
    input  wire [7:0] timeout [virge_pkg::CLIENTS],
    // Command DMA: read runs in system memory.
    input  wire dma_valid,
    output logic dma_ready,
    input  wire [27:4] dma_line,
    input  wire [4:0] dma_count,
    output logic dma_rsp_valid,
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
    output wire [27:22] mem_page,
    output virge_pkg::line_t mem_addr,
    output wire [15:0] mem_sel,
    output wire [127:0] mem_wdata,
    input  wire mem_stall, mem_ack,
    input  wire [127:0] mem_rdata
);
    import virge_pkg::*;
    // Who a request is from: the command DMA, or else a client.
    typedef struct packed {
        logic dma;
        client_t client;
    } source_t;
    localparam source_t SOURCE_DMA = '{dma: 1'b1, client: CLIENT_CPU};

    // ---------------------------------------------------------------- grant
    source_t owner;
    logic owner_valid;
    logic [7:0] grant_clocks;
    wire [CLIENTS:0] valid = {dma_valid, req_valid};
    logic [CLIENTS:0] others;               // the DMA last
    always_comb begin
        others = valid;
        if (owner_valid) others[owner.dma ? CLIENTS : int'(owner.client)] = 1'b0;
    end
    wire owner_requests = owner.dma ? dma_valid : req_valid[owner.client];
    // The command DMA gives way after each run.
    wire timed_out = owner.dma || grant_clocks >= timeout[owner.client];
    wire owner_continues = owner_valid && owner_requests && !(|others && timed_out);

    // A timed-out owner gives the grant up to the waiters, even when it has
    // the highest priority; otherwise priority decides.
    source_t pick;
    logic pick_valid;
    logic [CLIENTS:0] candidates;
    always_comb begin
        candidates = owner_valid && owner_requests && |others && timed_out ? others : valid;
        pick_valid = |valid;
        if (owner_continues) pick = owner;
        else if (candidates[CLIENT_CPU]) pick = '{dma: 1'b0, client: CLIENT_CPU};
        else if (candidates[CLIENT_S3D]) pick = '{dma: 1'b0, client: CLIENT_S3D};
        else pick = SOURCE_DMA;
    end

    typedef struct packed {
        source_t source;
        logic [27:22] page;
        mem_request_t request;
    } granted_t;
    granted_t grant_in, grant_head;
    wire grant_full, grant_empty;
    logic grant_pop;
    wire grant_push = pick_valid && !grant_full;
    always_comb begin
        grant_in = '{source: pick, page: VRAM_PAGE, request: req[pick.client]};
        if (pick.dma) begin
            grant_in.page = dma_line[27:22];
            grant_in.request.we = 1'b0;
            grant_in.request.line = dma_line[21:4];
            grant_in.request.count = dma_count;
        end
        {dma_ready, req_ready} = '0;
        if (grant_push && pick.dma) dma_ready = 1'b1;
        else if (grant_push) req_ready[pick.client] = 1'b1;
    end
    virge_fifo #(.WIDTH($bits(granted_t)), .DEPTH(2)) grant_queue (
        .clk, .reset, .push(grant_push), .push_data(grant_in), .full(grant_full),
        .pop(grant_pop), .pop_data(grant_head), .empty(grant_empty), .count()
    );

    always_ff @(posedge clk) begin
        if (reset) begin
            owner <= '{dma: 1'b0, client: CLIENT_CPU};
            owner_valid <= 1'b0;
            grant_clocks <= '0;
        end else if (grant_push) begin
            if (!owner_valid || pick != owner) begin
                owner <= pick;
                owner_valid <= 1'b1;
                grant_clocks <= '0;
            end else if (|others && grant_clocks != 8'hff)
                grant_clocks <= grant_clocks + 1'b1;
        end else if (owner_valid && !owner_requests) begin
            // The owner went idle: the next request is granted afresh.
            owner_valid <= 1'b0;
        end else if (owner_valid && |others && grant_clocks != 8'hff)
            grant_clocks <= grant_clocks + 1'b1;
    end

    // ---------------------------------------------------------------- issue
    logic issue_valid, issue_we;
    source_t issue_source;
    logic [27:22] issue_page;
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
            issue_source <= grant_head.source;
            issue_we <= grant_head.request.we;
            issue_page <= grant_head.page;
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
    assign mem_page = issue_page;
    assign mem_addr = issue_line;
    assign mem_sel = issue_we ? issue_sel : 16'hffff;
    assign mem_wdata = issue_data;
    assign mem_cyc = issue_valid || !tags_empty;

    // ------------------------------------------------------------ responses
    wire tag_we;
    wire source_t tag_source;
    virge_fifo #(.WIDTH(1 + $bits(source_t)), .DEPTH(OUTSTANDING)) tags (
        .clk, .reset, .push(accepted), .push_data({issue_we, issue_source}), .full(tags_full),
        .pop(mem_ack), .pop_data({tag_we, tag_source}), .empty(tags_empty), .count()
    );

    always_ff @(posedge clk) begin
        rsp_data <= mem_rdata;
        snoop_client <= issue_source.client;
        snoop_line <= issue_line;
        if (reset) begin
            rsp_valid <= '0;
            dma_rsp_valid <= 1'b0;
            write_done <= '0;
            snoop_valid <= 1'b0;
        end else begin
            for (int c = 0; c < CLIENTS; c++) begin
                rsp_valid[c] <= mem_ack && !tag_we && !tag_source.dma && tag_source.client == client_t'(c);
                write_done[c] <= mem_ack && tag_we && !tag_source.dma && tag_source.client == client_t'(c);
            end
            dma_rsp_valid <= mem_ack && tag_source.dma;
            snoop_valid <= accepted && issue_we;
        end
    end
endmodule
