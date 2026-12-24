module ram_cache #(parameter int LINES = 16384) (
    input  wire         clk, reset,
    input  wire         cyc, stb, we, lock,
    // addr meets the RAMs' setup in this clock. It comes from registers and
    // must be high whenever stb is.
    input  wire         addr_stable,
    input  wire [27:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output wire         stall, ack,
    output wire [31:0]  rdata,
    output wire         ddr_cyc, ddr_stb, ddr_offer, ddr_we,
    output wire [1:0]   ddr_id,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire [31:0]  critical_word,
    input  wire [127:0] aligned,
    input  wire         ddr_stall, ddr_ack, critical,
    input  wire [1:0]   first_half,
    input  wire [1:0]   ddr_ack_id,
    input  wire [127:0] ddr_rdata,
    // sync_done follows sync once DDR3 has all writes acknowledged before it.
    input  wire         sync,
    output wire         sync_done,
    output wire         perf_hit, perf_fill, perf_read_drain, perf_write_drain
);
    localparam int WAYS = 2;
    localparam int SETS = LINES / WAYS;
    localparam int INDEX_BITS = $clog2(SETS);
    localparam logic [1:0] DEMAND_READ = 2'b00,
                           DEMAND_WRITE = 2'b10, WRITE_DRAIN = 2'b11;
    typedef enum logic [1:0] {IDLE, LOOKUP, RESPONSE} state_t;
    state_t state;

    logic [27:2] request_addr;
    logic request_write, request_lock;
    logic ddr_lock;
    logic [3:0] request_sel;
    logic [31:0] request_data;
    wire [27:4] line_addr = request_addr[27:4];
    wire [INDEX_BITS-1:0] new_index = addr[INDEX_BITS+3:4];
    wire [INDEX_BITS-1:0] index = line_addr[INDEX_BITS+3:4];
    wire [27:4+INDEX_BITS] tag = line_addr[27:4+INDEX_BITS];

    localparam int TAG_BITS = 24 - INDEX_BITS;
    wire [WAYS-1:0] way_hit, way_valid;
    (* keep = "true" *) wire [31:0] way_word [0:WAYS-1];
    logic [INDEX_BITS:0] clear_index;
    wire clearing = !clear_index[INDEX_BITS];
    wire hit = |way_hit;
    wire [31:0] cache_word = way_hit[1] ? way_word[1] : way_word[0];
    wire access = cyc && stb && !stall;
    // The tag and data RAMs read on every idle clock with a stable address,
    // so their enables stay off the request decode. A read without a
    // request only replaces outputs that no lookup is using.
    wire read_rams = addr_stable && state == IDLE && !clearing;

    wire [15:0] request_mask = {12'b0, request_sel} << {request_addr[3:2], 2'b00};
    wire [127:0] request_line = {4{request_data}};
    wire [27:4] drain_addr;
    wire [15:0] drain_mask;
    wire [127:0] drain_data;
    wire buffer_pending, next_store_ready, next_dependency, drain_ready;
    // Whether the read in lookup must wait for a buffered store. Registered
    // from the buffer's prediction to keep the comparison off the path from
    // the lookup decision to the controller.
    logic read_dependency;
    // Whether the write in lookup can enter the buffer, registered from the
    // buffer's prediction to keep its address compare off the controller's
    // inputs. A store is never followed directly by a lookup.
    logic store_ready;

    // A resident line already includes all posted stores. A miss need only
    // wait for older stores to reach the controller, which orders its commands.
    wire lookup = state == LOOKUP;
    wire unlocked_read = lookup && !request_write && !request_lock;
    wire read_hit = unlocked_read && hit;
    wire post_write = lookup && request_write && !request_lock && store_ready;
    wire needs_drain = request_lock ? buffer_pending :
                       request_write ? !store_ready : read_dependency;
    // Select the demand address in LOOKUP before the hit decision. Background
    // selection stays off the tag-to-controller address path.
    wire select_demand = lookup && !needs_drain;
    wire demand = select_demand && !read_hit && !post_write;
    wire drain = drain_ready && !select_demand;
    wire accepted = ddr_stb && !ddr_stall;
    wire completed = ddr_ack && (ddr_ack_id == DEMAND_READ || ddr_ack_id == DEMAND_WRITE);

    assign stall = state != IDLE || clearing;
    // Reply once. Keep the port busy until the complete line is in BRAM.
    wire early = critical || first_half[request_addr[3]];
    logic replied;
    always_ff @(posedge clk)
        replied <= early;
    assign ack = read_hit || post_write || early || (completed && !replied);
    wire [1:0] word_index = {early || request_addr[3], request_addr[2]};
    assign rdata = critical ? critical_word : lookup ? cache_word : aligned[32 * word_index +: 32];

    // Background drains wait for acceptance so they cannot hold up a demand.
    assign ddr_offer = demand || drain;
    assign ddr_stb = demand || (drain && !ddr_stall);
    // Keep the controller occupied until the last buffered store drains.
    // A speculative ACT would delay a dependent read behind auto-precharge.
    assign ddr_cyc = state != IDLE || buffer_pending || ddr_lock;
    assign ddr_id = select_demand ? (request_write ? DEMAND_WRITE : DEMAND_READ) : WRITE_DRAIN;
    assign ddr_we = ddr_id[1];
    assign ddr_addr = select_demand ? line_addr : drain_addr;
    assign ddr_sel = drain ? drain_mask : request_mask;
    assign ddr_wdata = drain ? drain_data : request_line;

    ddr_write_buffer buffer (
        .clk, .reset, .store(post_write), .addr(line_addr),
        .next_addr(state == IDLE ? addr[27:4] : line_addr),
        .sel(request_mask), .wdata(request_line),
        .force_drain(lookup && (request_lock || (!request_write && read_dependency))),
        .drain_start(accepted && drain), .drain_done(ddr_ack && ddr_ack_id == WRITE_DRAIN),
        .drain(sync), .drained(sync_done),
        .ready(), .next_ready(next_store_ready), .pending(buffer_pending), .submitted(),
        .next_dependency, .drain_ready,
        .drain_addr, .drain_sel(drain_mask), .drain_data
    );

    wire fill_line = completed && !request_write && !request_lock;
    assign perf_hit = read_hit;
    assign perf_fill = fill_line;
    assign perf_read_drain = lookup && !request_write && !read_hit && needs_drain;
    assign perf_write_drain = lookup && request_write && needs_drain;
    wire [127:0] update_data = request_write ? request_line : ddr_rdata;
    wire invalidate_line = completed && request_write && request_lock && hit;
    wire [INDEX_BITS-1:0] clear_addr = clear_index[INDEX_BITS-1:0];
    wire [INDEX_BITS-1:0] tag_write_index = clearing ? clear_addr : index;
    wire [TAG_BITS:0] tag_write_data = fill_line && !clearing ? {1'b1, tag} : '0;

    logic recent [0:SETS-1];
    logic last_way;
    wire fill_way = way_valid[0] && (!way_valid[1] || !last_way);

    always_ff @(posedge clk) begin
        if (read_rams)
            last_way <= recent[new_index];
        if (fill_line || read_hit || (post_write && hit))
            recent[index] <= fill_line ? fill_way : way_hit[1];
    end

    for (genvar way = 0; way < WAYS; way++) begin : ways
        logic [TAG_BITS:0] cache_tags [0:SETS-1];
        logic [TAG_BITS:0] lookup_tag;
        wire replace_tag = fill_line && fill_way == (way != 0);
        wire [15:0] write_mask = {16{replace_tag}} |
                                 (request_mask & {16{post_write && way_hit[way]}});

        assign way_valid[way] = lookup_tag[TAG_BITS];
        assign way_hit[way] = way_valid[way] && lookup_tag[TAG_BITS-1:0] == tag;

        always_ff @(posedge clk) begin
            if (read_rams)
                lookup_tag <= cache_tags[new_index];
            if (clearing || replace_tag || (invalidate_line && way_hit[way]))
                cache_tags[tag_write_index] <= tag_write_data;
        end

        if (SETS > 1024) begin : banked_data
            localparam int BANKS = SETS / 1024;
            wire [31:0] bank_word [0:BANKS-1];
            logic [BANKS-1:0] lookup_bank;
            logic [31:0] data_word;

            // The live CPU address meets setup only when addr_stable is high.
            // An enabled BRAM port can corrupt data if its address misses setup or hold.
            for (genvar bank = 0; bank < BANKS; bank++) begin : banks
                wire read_bank = new_index[INDEX_BITS-1:10] == (INDEX_BITS-10)'(bank);
                wire write_bank = index[INDEX_BITS-1:10] == (INDEX_BITS-10)'(bank);
                always_ff @(posedge clk)
                    if (read_rams)
                        lookup_bank[bank] <= read_bank;
                xpm_memory_sdpram #(
                    .MEMORY_SIZE(1024 * 128), .MEMORY_PRIMITIVE("block"),
                    .USE_MEM_INIT(0), .MEMORY_INIT_PARAM(""),
                    .CLOCKING_MODE("common_clock"), .WRITE_MODE_B("no_change"),
                    .WRITE_DATA_WIDTH_A(128), .BYTE_WRITE_WIDTH_A(8), .ADDR_WIDTH_A(10),
                    .READ_DATA_WIDTH_B(32), .ADDR_WIDTH_B(12), .READ_LATENCY_B(1)
                ) data_ram (
                    .clka(clk), .ena(write_bank), .wea(write_mask), .addra(index[9:0]), .dina(update_data),
                    .clkb(clk), .enb(read_rams), .addrb({new_index[9:0], addr[3:2]}),
                    .doutb(bank_word[bank]), .regceb(1'b1), .rstb(1'b0), .sleep(1'b0),
                    .injectsbiterra(1'b0), .injectdbiterra(1'b0), .sbiterrb(), .dbiterrb()
                );
            end
            always_comb begin
                data_word = '0;
                for (int bank = 0; bank < BANKS; bank++)
                    data_word |= bank_word[bank] & {32{lookup_bank[bank]}};
            end
            assign way_word[way] = data_word;
        end else begin : small_data
            logic [127:0] cache_data [0:SETS-1];
            logic [127:0] lookup_data;
            always_ff @(posedge clk) begin
                if (read_rams)
                    lookup_data <= cache_data[new_index];
                for (int lane = 0; lane < 16; lane++)
                    if (write_mask[lane])
                        cache_data[index][8 * lane +: 8] <= update_data[8 * lane +: 8];
            end
            assign way_word[way] = lookup_data[32 * request_addr[3:2] +: 32];
        end
    end

    always_ff @(posedge clk) begin
        if (access) begin
            request_addr <= addr;
            request_data <= wdata;
            request_sel <= sel;
            request_write <= we;
            request_lock <= lock;
        end
    end

    always_ff @(posedge clk) begin
        read_dependency <= !reset && next_dependency;
        store_ready <= reset || next_store_ready;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            clear_index <= '0;
            ddr_lock <= 1'b0;
        end else begin
            // Register the reservation at the same boundary as the request.
            // The earliest downstream STB is the following lookup cycle.
            ddr_lock <= cyc && lock;
            if (clearing)
                clear_index <= clear_index + 1'b1;

            unique case (state)
                IDLE: if (access) state <= LOOKUP;
                LOOKUP: begin
                    if (ack)
                        state <= IDLE;
                    else if (accepted && demand)
                        state <= RESPONSE;
                end
                RESPONSE: if (completed) state <= IDLE;
            endcase
        end
    end
endmodule
