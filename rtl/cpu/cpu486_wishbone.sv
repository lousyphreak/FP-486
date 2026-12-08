module cpu486_wishbone #(
    parameter bit REGISTER_CPU_INPUTS = 1'b0,
    parameter bit FAST_KEN = 1'b1,
    parameter bit KEN_EXTRA_CYCLE = 1'b1
) (
    input  wire         clk, reset, memory_reset,
    input  wire         sample_address, sample_write, launch_reply, complete_reply,
    input  wire         pin_update,
    input  wire         cpu_ads_n, cpu_mem, cpu_dc, cpu_write, cpu_blast_n, cpu_lock_n,
    input  wire         cpu_cache_n,
    input  wire         force_read_burst, memory_cacheable, memory_writeback, post_memory_write,
    input  wire [31:2]  cpu_addr,
    input  wire [3:0]   cpu_be_n,
    input  wire [31:0]  cpu_data_in,
    input  wire         cpu_hlda, cpu_hitm_n, dma_snoop_req, dma_snoop_write,
    input  wire [23:4]  dma_snoop_addr,
    output wire         cpu_hold, cpu_eads_n, cpu_inv, cpu_addr_oe, dma_snoop_grant,
    output logic [31:4] cpu_snoop_addr,
    output logic        cpu_rdy_n = 1'b1, cpu_brdy_n = 1'b1,
    output wire         cpu_ken_n,
    output logic        cpu_wb_wt = 1'b1,
    input  wire         irq,
    input  wire [7:0]   irq_vector,
    output wire         cpu_intr, inta_start, inta_first, inta_second,
    output logic        cpu_data_oe = 1'b0,
    output logic [31:0] cpu_data_out,
    output wire         mem_cyc, mem_stb, mem_lock, mem_we, mem_addr_stable,
    output wire [31:2]  mem_addr,
    output wire [3:0]   mem_sel,
    output wire [31:0]  mem_wdata,
    input  wire [31:0]  mem_rdata,
    input  wire         mem_stall, mem_ack,
    output wire         io_cyc, io_stb, io_we,
    output wire [15:2]  io_addr,
    output wire [3:0]   io_sel,
    output wire [31:0]  io_wdata,
    input  wire [31:0]  io_rdata,
    input  wire         io_stall, io_ack,
    input  wire         trace_hold,
    output wire         cycle_start, cycle_pending, beat_done, cycle_done, lock_released,
    output wire         beat_burst,
    output wire         read_wait_slot, read_reply_held, post_wait_slot
);
    typedef enum logic [3:0] {
        IDLE, WRITE_DATA, ISSUE, WAIT_ACK, REPLY, WAIT_CPU_EDGE,
        CPU_COMPLETE, CPU_COMPLETE_WAIT_ACK, CPU_COMPLETE_REPLY, RELEASE_BUS,
        POST_WRITE, WAIT_POSTED_EDGE
    } state_t;
    state_t state = IDLE;
    logic burst = 1'b0, last_beat, wait_for_ken = 1'b0;
    logic [1:0] first_word, beat;
    logic request_locked, lock_held = 1'b0;
    logic wb_special, post_write_cycle;
    logic wb_we, wb_io, wb_writeback;
    logic [31:2] wb_addr;
    logic [3:0] wb_sel;
    logic [31:0] wb_wdata;
    logic [31:0] reply_data;
    logic posted_valid = 1'b0, posted_wait_ack = 1'b0;
    logic [31:2] posted_addr;
    logic [3:0] posted_sel;
    logic [31:0] posted_data;
    wire posted_busy = posted_valid || posted_wait_ack;
    wire posted_stb = posted_valid && !posted_wait_ack;
    wire posted_accept = posted_stb && !mem_stall;

    typedef enum logic [3:0] {
        SNOOP_IDLE, SNOOP_HOLD, SNOOP_ADDRESS, SNOOP_STROBE, SNOOP_WAIT,
        SNOOP_RESULT, SNOOP_CHECK, SNOOP_WRITEBACK, SNOOP_DMA, SNOOP_RELEASE
    } snoop_state_t;
    snoop_state_t snoop_state = SNOOP_IDLE;
    logic hold_acknowledged = 1'b0;
    logic hitm_n_sampled, invalidate;

    always_ff @(posedge clk)
        if (sample_address) begin
            hold_acknowledged <= cpu_hlda;
            hitm_n_sampled <= cpu_hitm_n;
        end

    wire hitm_n = REGISTER_CPU_INPUTS ? cpu_hitm_n : hitm_n_sampled;
    assign cpu_hold = snoop_state != SNOOP_IDLE && snoop_state != SNOOP_WRITEBACK &&
                      snoop_state != SNOOP_RELEASE;
    assign cpu_addr_oe = snoop_state == SNOOP_ADDRESS || snoop_state == SNOOP_STROBE;
    assign cpu_inv = invalidate && snoop_state == SNOOP_STROBE;
    assign cpu_eads_n = snoop_state != SNOOP_STROBE;
    assign dma_snoop_grant = snoop_state == SNOOP_DMA;

    always_ff @(posedge clk) begin
        if (reset)
            snoop_state <= SNOOP_IDLE;
        else if (pin_update)
            case (snoop_state)
                SNOOP_IDLE: if (dma_snoop_req)
                    snoop_state <= SNOOP_HOLD;
                SNOOP_HOLD: if (hold_acknowledged && state == IDLE && !posted_busy) begin
                    // CPU I/O can still change the DMA address until HLDA.
                    cpu_snoop_addr <= {8'b0, dma_snoop_addr};
                    invalidate <= dma_snoop_write;
                    snoop_state <= dma_snoop_req ? SNOOP_ADDRESS : SNOOP_RELEASE;
                end
                SNOOP_ADDRESS: snoop_state <= SNOOP_STROBE;
                // HITM# becomes valid two CPU clocks after EADS# is sampled.
                SNOOP_STROBE: snoop_state <= SNOOP_WAIT;
                SNOOP_WAIT: snoop_state <= SNOOP_RESULT;
                SNOOP_RESULT: snoop_state <= SNOOP_CHECK;
                SNOOP_CHECK: snoop_state <= hitm_n ? SNOOP_DMA : SNOOP_WRITEBACK;
                // Return the bus for the dirty-line burst. Request it back
                // once ADS# has been sampled and retry the snoop after HLDA.
                SNOOP_WRITEBACK: if (state != IDLE && wb_we && !wb_io && burst &&
                                     wb_addr[31:4] == cpu_snoop_addr)
                    snoop_state <= SNOOP_HOLD;
                SNOOP_DMA: if (!dma_snoop_req)
                    snoop_state <= SNOOP_RELEASE;
                SNOOP_RELEASE: if (!hold_acknowledged)
                    snoop_state <= SNOOP_IDLE;
                default: snoop_state <= SNOOP_IDLE;
            endcase
    end

    assign cycle_start = state == IDLE && sample_address && !cpu_ads_n && !cpu_hlda && !reset;
    assign cycle_pending = state != IDLE && state != RELEASE_BUS;
    wire completing = state == CPU_COMPLETE || state == CPU_COMPLETE_WAIT_ACK || state == CPU_COMPLETE_REPLY;
    assign beat_done = completing && complete_reply;
    assign cycle_done = beat_done && last_beat;
    assign beat_burst = burst;
    if (REGISTER_CPU_INPUTS) begin : phase_irq
        logic intr = 1'b0;
        always_ff @(posedge clk)
            if (reset || pin_update)
                intr <= !reset && irq;
        assign cpu_intr = intr;
    end else begin : direct_irq
        assign cpu_intr = irq && !reset;
    end
    wire inta_cycle = wb_special && !wb_we;
    assign inta_first = beat_done && inta_cycle && wb_addr[2];
    assign inta_second = beat_done && inta_cycle && !wb_addr[2];

    wire unlocked_read = cpu_mem && !cpu_write && cpu_lock_n;
    wire allow_cache = unlocked_read && memory_cacheable;
    wire cache_fill = allow_cache && (force_read_burst || !cpu_cache_n);
    wire burst_read = (unlocked_read && force_read_burst) || cache_fill;
    wire burst_write = cpu_mem && cpu_write && !cpu_cache_n;
    wire post_write = cpu_write && post_memory_write && cpu_lock_n && !lock_held;
    wire deny_cache_fill = unlocked_read && !cpu_cache_n && !memory_cacheable;
    wire defer_reply_for_ken = FAST_KEN ? deny_cache_fill : KEN_EXTRA_CYCLE && cache_fill;

    if (FAST_KEN) begin : fast_ken
        // Allow fills by default. Defer ready for an uncached address until
        // the CPU has sampled the registered denial.
        logic inhibit_fill = 1'b0;
        always_ff @(posedge clk)
            if (pin_update)
                inhibit_fill <= !reset && (cycle_pending || (REGISTER_CPU_INPUTS && cycle_start)) &&
                                !cycle_done && deny_cache_fill;
        assign cpu_ken_n = inhibit_fill;
    end else begin : decoded_ken
        assign cpu_ken_n = !allow_cache;
    end

    wire special_cycle = !cpu_mem && !cpu_dc;
    assign inta_start = cycle_start && special_cycle && !cpu_write && cpu_addr[2];
    wire capture_write = state == WRITE_DATA && sample_write;
    // Begin the next read when BLAST# is sampled at the acceptance boundary.
    // Keep the previous CPU data and ready stable until complete_reply.
    // The pins carry a stable address on the sample edge unless a snoop can
    // float or drive the bus. A read that starts during a snoop goes
    // through ISSUE from the captured address instead.
    wire pins_steady = REGISTER_CPU_INPUTS || snoop_state == SNOOP_IDLE;
    wire first_read = cycle_start && cpu_mem && !cpu_write && !lock_held && pins_steady;
    // Carry LOCK# alongside the request, outside the address and enable muxes.
    wire issue_lock = first_read ? !cpu_lock_n : request_locked;
    wire next_read = state == WAIT_CPU_EDGE && sample_address && burst && cpu_blast_n && !wb_we;
    wire retry_read = state == CPU_COMPLETE && beat_done && !last_beat && !wb_we;
    wire [1:0] next_word = first_word ^ (beat + 2'd1);
    wire request_io = !first_read && wb_io;
    wire issue = (state == ISSUE || capture_write || first_read || next_read || retry_read) &&
                 !posted_busy && !trace_hold && !reset;
    wire waiting_ack = state == WAIT_ACK || state == CPU_COMPLETE_WAIT_ACK;
    wire active_request = issue || (waiting_ack && !reset);
    assign mem_stb = posted_busy ? posted_stb : issue && !request_io;
    assign io_stb = issue && request_io;
    // Reserve ownership from the first accepted memory request through the
    // CPU's last locked transfer, including idle fabric ticks between requests.
    assign mem_lock = !reset && (lock_held || (issue && !request_io && issue_lock));
    assign mem_cyc = posted_busy || (active_request && !request_io) || (lock_held && !reset);
    assign io_cyc = active_request && request_io;
    // Issue on the write-data sampling edge. Retain the sampled word if the slave stalls.
    wire [31:0] request_wdata = capture_write ? cpu_data_in : wb_wdata;
    // mem_addr_stable comes from registers only. It tells the RAM cache when
    // mem_addr meets the RAMs' setup: always when it comes from registers,
    // and on the sample edge when it comes from steady pins. The cache may
    // read its RAMs whenever it is high.
    wire addr_from_pins = !REGISTER_CPU_INPUTS && !posted_busy && state == IDLE && !lock_held;
    assign mem_addr_stable = !addr_from_pins || (sample_address && pins_steady);
    assign mem_addr = posted_busy ? posted_addr : (state == IDLE && !lock_held) ? cpu_addr :
                      state == WAIT_CPU_EDGE ? {wb_addr[31:4], next_word} : wb_addr;
    assign mem_sel = posted_busy ? posted_sel : first_read ? (cache_fill ? 4'hf : ~cpu_be_n) :
                     next_read ? 4'hf : wb_sel;
    assign mem_we = posted_busy || (!first_read && wb_we);
    assign mem_wdata = posted_busy ? posted_data : request_wdata;
    assign {io_addr, io_sel, io_we, io_wdata} = {wb_addr[15:2], wb_sel, wb_we, request_wdata};

    assign lock_released = lock_held && state == IDLE && sample_address && (cpu_lock_n || cpu_hlda);
    wire request_accepted = issue && !(request_io ? io_stall : mem_stall);
    wire ack = (request_io ? io_ack : mem_ack) && (waiting_ack || request_accepted);
    wire [31:0] read_response = request_io ? io_rdata : mem_rdata;
    wire reply_pending = state == REPLY || (beat_done && state == CPU_COMPLETE_REPLY);
    wire reply_slot = launch_reply && !trace_hold;
    wire next_write = beat_done && !last_beat && wb_we;
    wire post_reply_now = reply_slot && (state == POST_WRITE || (next_write && post_write_cycle)) &&
                          (!posted_valid || posted_accept);
    // A cache hit's ACK arrives late in the clock. Everything else in the
    // launch decision comes from registers, so keep those terms as separate
    // nets and let the slave ACK enter the last LUT.
    wire reply_gate = reply_slot && !posted_busy && !wait_for_ken && !first_read && !next_read;
    wire ack_expected = (waiting_ack || request_accepted) && (!completing || beat_done);
    (* keep = "true" *) wire reply_held = reply_gate && reply_pending;
    (* keep = "true" *) wire reply_on_mem_ack = reply_gate && !wb_io && ack_expected;
    (* keep = "true" *) wire reply_on_io_ack = reply_gate && wb_io && ack_expected;
    wire reply_now = reply_held || (reply_on_mem_ack && mem_ack) || (reply_on_io_ack && io_ack);
    wire state_t read_progress = ack ? REPLY : request_accepted ? WAIT_ACK : ISSUE;

    // Read data registers load in every slot while a read waits, so their
    // enables do not depend on the ACK. The CPU ignores the data bus until
    // ready, and a launched reply holds them through WAIT_CPU_EDGE.
    wire read_waiting = state == ISSUE || state == WAIT_ACK || state == REPLY ||
                        state == CPU_COMPLETE || state == CPU_COMPLETE_WAIT_ACK ||
                        state == CPU_COMPLETE_REPLY;
    wire load_cpu_data = reply_slot && !wb_we && read_waiting;
    // reply_data takes the slave data until a reply is held in it.
    wire load_reply_data = state == IDLE || (!wb_we && state != REPLY && state != CPU_COMPLETE_REPLY);

    // Report a launch slot one clock late, as missed unless the reply went
    // out, to keep the counters off the ACK path.
    logic read_slot_q = 1'b0, reply_held_q = 1'b0;
    always_ff @(posedge clk) begin
        read_slot_q <= launch_reply && !wb_we &&
                       (state == ISSUE || state == WAIT_ACK || state == REPLY || (beat_done && !last_beat));
        reply_held_q <= reply_pending || ack;
    end
    assign read_wait_slot = read_slot_q && state != WAIT_CPU_EDGE;
    assign read_reply_held = reply_held_q;
    assign post_wait_slot = launch_reply && !post_reply_now &&
                            (state == POST_WRITE || (next_write && post_write_cycle));

    // Reserve the empty slot when launching RDY#. The CPU holds write data
    // through the accepting edge, when it is captured for the Wishbone bus.
    // Reuse its data slot once Wishbone accepts it. Keep the bus cycle open
    // until ACK before issuing the following request.
    always_ff @(posedge clk) begin
        if (memory_reset) begin
            posted_valid <= 1'b0;
            posted_wait_ack <= 1'b0;
        end else begin
            if (state == WAIT_POSTED_EDGE && sample_address) begin
                posted_addr <= wb_addr;
                posted_sel <= wb_sel;
                posted_data <= cpu_data_in;
                posted_valid <= 1'b1;
            end else if (posted_accept) begin
                posted_valid <= 1'b0;
            end
            if (posted_accept)
                posted_wait_ack <= !mem_ack;
            else if (mem_ack)
                posted_wait_ack <= 1'b0;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            cpu_rdy_n <= 1'b1;
            cpu_brdy_n <= 1'b1;
            cpu_wb_wt <= 1'b1;
            cpu_data_oe <= 1'b0;
            lock_held <= 1'b0;
            wait_for_ken <= 1'b0;
        end else begin
            if (sample_address) begin
                last_beat <= !burst || !cpu_blast_n;
                wait_for_ken <= 1'b0;
            end
            // With registered pins, release ready before accounting for
            // the completed transfer on the following fabric edge.
            if (REGISTER_CPU_INPUTS ? pin_update && (state == WAIT_CPU_EDGE || state == WAIT_POSTED_EDGE)
                                    : beat_done) begin
                cpu_rdy_n <= 1'b1;
                cpu_brdy_n <= 1'b1;
            end

            if (request_accepted && issue_lock)
                lock_held <= 1'b1;
            else if (lock_released)
                lock_held <= 1'b0;

            if (load_reply_data)
                reply_data <= read_response;
            // In these states first_read is low, so wb_io selects the slave.
            if (load_cpu_data)
                cpu_data_out <= reply_pending ? reply_data : wb_io ? io_rdata : mem_rdata;

            case (state)
                IDLE: if (cycle_start) begin
                    wait_for_ken <= defer_reply_for_ken;
                    wb_addr <= cpu_addr;
                    wb_sel <= cache_fill || burst_write ? 4'hf : ~cpu_be_n;
                    wb_io <= !cpu_mem;
                    wb_we <= cpu_write;
                    wb_writeback <= memory_writeback;
                    wb_special <= special_cycle;
                    post_write_cycle <= post_write;
                    request_locked <= cpu_mem && !cpu_lock_n;
                    burst <= burst_read || burst_write;
                    first_word <= cpu_addr[3:2];
                    beat <= '0;
                    if (special_cycle) begin
                        // A2 is high on the first INTA cycle. Only the second supplies data.
                        if (!cpu_write && !cpu_addr[2])
                            reply_data <= {24'b0, irq_vector};
                        state <= REPLY;
                    end else if (post_write)
                        state <= POST_WRITE;
                    else if (cpu_write)
                        state <= WRITE_DATA;
                    else
                        state <= read_progress;
                end
                WRITE_DATA, ISSUE, WAIT_ACK: begin
                    if (capture_write) begin
                        wb_wdata <= cpu_data_in;
                        state <= ISSUE;
                    end
                    if (ack) begin
                        state <= REPLY;
                    end else if (request_accepted) begin
                        state <= WAIT_ACK;
                    end
                end
                REPLY, POST_WRITE: begin end
                WAIT_CPU_EDGE, WAIT_POSTED_EDGE: if (sample_address) begin
                    state <= CPU_COMPLETE;
                    if (next_read) begin
                        beat <= beat + 2'd1;
                        wb_addr[3:2] <= next_word;
                        wb_sel <= 4'hf;
                        if (ack)
                            state <= CPU_COMPLETE_REPLY;
                        else if (request_accepted)
                            state <= CPU_COMPLETE_WAIT_ACK;
                    end
                end
                CPU_COMPLETE, CPU_COMPLETE_WAIT_ACK, CPU_COMPLETE_REPLY: if (beat_done) begin
                    if (cycle_done) begin
                        state <= RELEASE_BUS;
                    end else if (wb_we) begin
                        // The 486 visits the other words in XOR order within the line.
                        beat <= beat + 2'd1;
                        wb_addr[3:2] <= next_word;
                        wb_sel <= 4'hf;
                        state <= post_write_cycle ? POST_WRITE : WRITE_DATA;
                    end else if (state == CPU_COMPLETE_REPLY) begin
                        state <= REPLY;
                    end else if (state == CPU_COMPLETE_WAIT_ACK) begin
                        state <= ack ? REPLY : WAIT_ACK;
                    end else begin
                        state <= read_progress;
                    end
                end
                RELEASE_BUS: begin
                    cpu_data_oe <= 1'b0;
                    state <= IDLE;
                end
            endcase

            if (reply_now || post_reply_now) begin
                cpu_data_oe <= !wb_we && !(inta_cycle && wb_addr[2]);
                cpu_rdy_n <= burst;
                cpu_brdy_n <= !burst;
                // The CPU samples the cache policy with the first ready of a fill.
                cpu_wb_wt <= wb_writeback;
                // A launch can share the address sample phase. Complete at
                // the next CPU sampling boundary, after this reply was driven.
                state <= post_reply_now ? WAIT_POSTED_EDGE : WAIT_CPU_EDGE;
            end
        end
    end
endmodule
