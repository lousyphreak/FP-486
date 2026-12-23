// SPDX-License-Identifier: GPL-2.0-or-later AND BSD-3-Clause
// Derived from the MCS-96 core of MAME, Copyright (C) Olivier Galibert,
// BSD-3-Clause (COPYING.BSD-3-Clause).
//
// Time base and on-chip peripherals of the 8098 in the MT-32 family, as
// modelled by the MAME i8x9x core that Nuked-MT32 uses.
//
// Time counts 12 MHz oscillator periods. The reference advances the CPU in
// chunks: after every LA32 partial it calls clock(target), which runs whole
// instructions until the periods up to the target are used up. An
// instruction that overruns its chunk keeps its effects, but the overrun is
// discarded, and the next chunk starts at the old chunk end. The target
// advances by 375/32 periods per partial, so a chunk is always 11 or 12
// periods and ends exactly at the target (the reference's limits of 4 and 33
// periods never apply). Peripheral state is brought up to date by
// internal_update() at the start of each chunk, at the event times it
// predicts, and when the program commits an HSO entry or starts a conversion.
//
// All times are therefore kept relative to the start of the current chunk:
// the timers as quotient and remainder of 24, the timer prescale, at the
// chunk start, the end of an A/D conversion and of a serial transmission as
// periods left, and the current instruction and update times as small
// offsets. Only an event inside the chunk matters, because the next chunk
// start updates and predicts again. Within 12 periods each timer ticks at
// most once, so the only HSO entries that can cause an event are those due at
// the timer's next tick. The overflow events that the reference adds lie at
// least 24 periods after the current instruction and never fall in a chunk.
// The absolute time exists once, in cycles, for the board.
//
// The HSO CAM is a small RAM that an update scans one active entry a clock,
// for entries that are due and for the next event. Only when an entry was due
// does it scan again for the next event, with the state that left. One adder
// compares the entries with the timers and serves the timer reads. An
// entry that starts a conversion re-enters internal_update() in the
// reference; a return stack follows it. The update at the start of the next
// chunk runs as soon as a step ends, while busy is low. Its time is known by
// then, and the only inputs that can change before the next step, EXTINT
// edges and received bytes, set request and status bits that the update only
// ORs into. A step therefore starts its first instruction at once.
module mt32_mcs96_io #(
    parameter int TIME_BITS = 48
) (
    input  wire        clk, reset,
    input  wire        core_ready,
    // One request per LA32 partial. busy stays high until the CPU has run to
    // the partial's target.
    input  wire        step,
    output logic       busy,
    output logic [TIME_BITS-1:0] cycles,
    // Instruction requests to the CPU core. exec_states is the state count
    // that the instruction passed to next().
    output logic       exec_start,
    input  wire        exec_done,
    input  wire [5:0]  exec_states,
    // Special function registers 00h-17h except 08h, which the core keeps.
    // The core holds sfr_req until sfr_ack, a clock later or after the
    // internal_update() that a write runs.
    input  wire        sfr_req, sfr_write,
    input  wire [4:0]  sfr_addr,
    input  wire [7:0]  sfr_wdata,
    output logic       sfr_ack,
    output logic [7:0] sfr_rdata,
    output logic [7:0] pending,
    input  wire        irq_ack,
    input  wire [2:0]  irq_level,
    // Board connections.
    input  wire        extint, la32_sh3,
    input  wire [9:0]  knob,
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    output logic       tx_valid,
    output logic [7:0] tx_data,
    output logic [7:0] pwm
);
    localparam logic [7:0] IRQ_TIMER = 8'h01, IRQ_AD = 8'h02, IRQ_HSO = 8'h08,
                           IRQ_SOFT = 8'h20, IRQ_SERIAL = 8'h40, IRQ_EXTINT = 8'h80;
    localparam logic [9:0] AD_PERIODS = 10'd504;        // 168 states
    localparam logic [13:0] TX_PERIODS = 14'd9600;

    typedef enum logic [3:0] {
        IDLE, RUN, ACCOUNT, NEXT,
        U_TIMER1, U_TIMER2, U_SLOT, U_LEVEL_END, U_RETURN, U_NEXT_SCAN, U_NEXT_SLOT, U_AD, U_SERIAL
    } state_t;
    state_t state;

    // stepping marks a step in progress, step_held a step that arrived while
    // the update for the next chunk start was still running.
    logic stepping, step_held;
    assign busy = stepping || step_held || !core_ready;

    // A time as quotient and remainder of 24, the quotient modulo 2^16.
    typedef struct packed {
        logic [15:0] q;
        logic [4:0]  r;
    } timer_t;
    function automatic timer_t advance(input timer_t t, input logic [3:0] periods);
        logic [5:0] r;
        r = 6'(t.r) + 6'(periods);
        return r >= 6'd24 ? '{q: t.q + 1'b1, r: 5'(r - 6'd24)} : '{q: t.q, r: r[4:0]};
    endfunction

    // The target advances by 11 + 23/32 periods.
    logic [4:0] fraction;       // of the target, in 1/32 periods
    logic [3:0] chunk;          // length of the current chunk, 11 or 12
    wire  [3:0] next_chunk = 4'd11 + 4'(fraction >= 5'd9);
    timer_t timer1, timer2;     // at the chunk start
    // Offset of the running instruction or of the update in progress, and of
    // the next event, or the chunk length when none falls in the chunk.
    logic [3:0] at, limit;
    logic [7:0] elapsed;        // periods used in the chunk
    // cycles is the current instruction time in a step; between steps it is
    // what total_cycles() returns between clock() calls, the last
    // instruction's end plus the chunk length. The next step takes elapsed
    // off again, which gives the new chunk start.
    logic [8:0] advance_by;
    // Nearly every instruction fills its chunk: it takes at least 12 periods
    // and no event is due. Its time and the chunk length are then added
    // together.
    logic fills_chunk;
    wire  [7:0] instruction_periods = 8'(exec_states) * 8'd3;

    // Conversion and transmission end, relative to the chunk start.
    logic ad_busy, tx_busy;
    logic [9:0] ad_left;
    logic [13:0] tx_left;

    // HSO CAM: seven command bits and the time. Entry 8 is the holding
    // register for a command that arrives with the CAM full.
    logic [22:0] cam [0:15];
    logic [7:0] active;
    logic [3:0] cam_waddr;
    wire  [3:0] cam_raddr;
    logic cam_we;
    wire  [22:0] entry = cam[cam_raddr];
    wire  [6:0] entry_cmd = entry[22:16];
    logic [6:0] hso_command;
    logic [7:0] hso_time_low;

    // The A/D channel, IOC1 bits 1-3 (EXTINT routing and the timer overflow
    // interrupt enables). IOC0, SP_CON, HSI_MODE and the baud rate have no
    // effect in the reference and are not stored.
    logic [2:0] ad_channel, ad_result_channel, ioc1;
    logic [9:0] ad_value;
    logic [7:0] ios0, ios1, sbuf, sp_stat;
    logic [1:0] port2;          // bits 5 and 0
    logic extint_q;
    wire [9:0] knob_value = knob > 10'd1020 ? 10'd1020 : knob;
    wire [2:0] convert_channel = state == RUN ? sfr_wdata[2:0] : ad_channel;

    // Update in progress. chunk_update marks the one at a chunk start and
    // sfr_update one that an SFR write waits for. An entry can reset timer 2
    // while the rest of the pass still uses its old value, so the reset is
    // noted and applied before the search for the next event. fresh_timer2
    // says that this level started after the reset and sees timer 2 at 0.
    // triggered says that an entry was due, which invalidates the next event
    // found so far.
    logic chunk_update, sfr_update, timer2_reset, fresh_timer2, triggered;
    logic [2:0] slot;
    logic [3:0] scan_from;
    logic [3:0] depth;
    logic [3:0] stack [0:15];
    wire [3:0] stack_top = stack[depth - 1'b1];
    wire [7:0] scan_mask = active & ~8'((9'd1 << scan_from) - 9'd1);
    logic [2:0] scan_slot, free_slot;
    always_comb begin
        scan_slot = 3'd0;
        free_slot = 3'd0;
        for (int i = 7; i >= 0; --i) begin
            if (scan_mask[i]) scan_slot = 3'(i);
            if (!active[i]) free_slot = 3'(i);
        end
    end
    wire last_free = &(active | (8'h01 << free_slot));
    wire refill = state == U_LEVEL_END && ios0[7] && active != 8'hff;

    // The timer adder. The timer ticks once at offset 24 - r; ticked says
    // that this has happened at the offset in question. The adder gives
    // time - timer, or with ticked in place of the time the inverted current
    // timer value for the SFR reads. An overflow check looks for time 0.
    wire slot_state = state == U_SLOT || state == U_NEXT_SLOT;
    wire use_timer2 = state == U_TIMER2 || (slot_state ? entry_cmd[6] : state == RUN && sfr_addr[2]);
    wire timer2_zero = use_timer2 && fresh_timer2 && (state == U_TIMER2 || state == U_SLOT);
    wire timer_t timer = use_timer2 ? timer2 : timer1;
    wire ticked = !timer2_zero && 6'(timer.r) + 6'(at) >= 6'd24;
    wire [4:0] tick_offset = 5'd24 - timer.r;
    wire [15:0] adder_time = state == RUN ? {16{ticked}} : slot_state ? entry[15:0] : 16'h0000;
    wire [15:0] adder_timer = timer2_zero ? 16'h0000 : timer.q;
    wire [15:0] difference = adder_time + ~adder_timer + 16'(state != RUN);
    wire none_apart = difference[15:1] == 0;
    wire due = none_apart && difference[0] == ticked;
    wire due_next = none_apart && difference[0] && !ticked;

    // Candidates for the next event.
    logic candidate;
    logic [3:0] candidate_at;
    always_comb begin
        case (state)
            // Ends that the update itself is about to process do not count.
            U_TIMER1, U_AD: begin
                candidate = ad_busy && ad_left[9:4] == 0 && ad_left[3:0] > at;
                candidate_at = ad_left[3:0];
            end
            U_TIMER2, U_SERIAL: begin
                candidate = tx_busy && tx_left[13:4] == 0 && tx_left[3:0] != at;
                candidate_at = tx_left[3:0];
            end
            default: begin
                candidate = slot_state && due_next && !tick_offset[4];
                candidate_at = tick_offset[3:0];
            end
        endcase
    end

    // The end of internal_update()'s slot loop.
    wire ad_finished = ad_busy && ad_left <= 10'(at);
    wire tx_finished = tx_busy && tx_left == 14'(at);

    // SFR accesses.
    wire sfr_access = state == RUN && sfr_req && !sfr_ack;
    wire sfr_store = sfr_access && sfr_write;
    wire start_command = sfr_store && sfr_addr == 5'h02 && sfr_wdata[3];
    wire commit = sfr_store && sfr_addr == 5'h05;
    wire cam_full = active == 8'hff;
    logic [7:0] sfr_value;
    always_comb begin
        case (sfr_addr)
            5'h02: sfr_value = {ad_value[1:0], 2'b00, ad_busy, ad_result_channel};
            5'h03: sfr_value = ad_value[9:2];
            5'h06: sfr_value = 8'h00;  // HSI status, no HSI input is connected.
            5'h07: sfr_value = sbuf;
            5'h09: sfr_value = pending;
            5'h0a, 5'h0c: sfr_value = ~difference[7:0];
            5'h0b, 5'h0d: sfr_value = ~difference[15:8];
            5'h0e: sfr_value = {3'b000, la32_sh3, 4'b0000};
            5'h0f: sfr_value = 8'hff;  // The 8098 has no port 1.
            5'h10: sfr_value = 8'hfd & ({2'b00, port2[1], 4'b0000, port2[0]} | (extint ? 8'h1e : 8'h1a));
            5'h11: sfr_value = sp_stat;
            5'h15: sfr_value = ios0;
            5'h16: sfr_value = ios1;
            default: sfr_value = 8'h00;
        endcase
    end

    // trigger_cam() for the entry in U_SLOT. The interrupt of an entry that
    // starts a conversion follows after the re-entered update, from the
    // entry's command at that time, which a held command may have replaced.
    wire trigger = state == U_SLOT && due;
    wire convert = trigger && entry_cmd[3:0] == 4'hf;
    wire entry_irq = ((trigger && !convert) || state == U_RETURN) && entry_cmd[4];

    // One write port: a commit goes to the first free entry or the holding
    // register, and the holding register moves to the first free entry.
    assign cam_raddr = state == U_LEVEL_END ? 4'd8 : {1'b0, slot};
    assign cam_we = commit || refill;
    assign cam_waddr = commit && cam_full ? 4'd8 : {1'b0, free_slot};
    always_ff @(posedge clk) begin
        if (cam_we) cam[cam_waddr] <= refill ? entry : {hso_command, sfr_wdata, hso_time_low};
        // Counts only when convert raises depth.
        if (state == U_SLOT) stack[depth] <= {fresh_timer2, slot};
    end

    // INT_PENDING and SP_STAT.
    always_ff @(posedge clk) begin
        logic [7:0] pending_next, sp_stat_next;
        pending_next = pending;
        sp_stat_next = sp_stat;
        if (sfr_store && sfr_addr == 5'h09) pending_next = sfr_wdata;
        if (sfr_access && !sfr_write && sfr_addr == 5'h11) sp_stat_next &= 8'h80;
        if ((state == U_TIMER1 && due && !ios1[5] && ioc1[1]) || (state == U_TIMER2 && due && !ios1[4] && ioc1[2]))
            pending_next |= IRQ_TIMER;
        if (entry_irq) pending_next |= entry_cmd[3] ? IRQ_SOFT : IRQ_HSO;
        if (state == U_LEVEL_END && ad_finished) pending_next |= IRQ_AD;
        if (state == U_LEVEL_END && tx_finished) begin
            pending_next |= IRQ_SERIAL;
            sp_stat_next |= 8'h20;
        end
        // Interrupt sources outside the CPU's instruction stream. The board
        // changes extint and delivers serial bytes between steps.
        if (extint && !extint_q && !ioc1[0]) pending_next |= IRQ_EXTINT;
        if (rx_valid) begin
            sp_stat_next |= 8'h40;
            pending_next |= IRQ_SERIAL;
        end
        if (irq_ack) pending_next[irq_level] = 1'b0;
        pending <= reset ? 8'h00 : pending_next;
        sp_stat <= reset ? 8'h00 : sp_stat_next;
        if (rx_valid) sbuf <= rx_data;
        if (reset) sbuf <= '0;
        extint_q <= extint && !reset;
    end

    always_ff @(posedge clk) begin
        exec_start <= 1'b0;
        tx_valid <= 1'b0;
        sfr_ack <= 1'b0;
        if (step) step_held <= 1'b1;

        case (state)
            // A step starts the chunk that the prepared update belongs to,
            // and with it the first instruction, which always precedes the
            // next event.
            IDLE: if ((step || step_held) && core_ready) begin
                step_held <= 1'b0;
                stepping <= 1'b1;
                cycles <= cycles + TIME_BITS'($signed(advance_by));
                elapsed <= '0;
                exec_start <= 1'b1;
                state <= RUN;
            end
            RUN: begin
                sfr_rdata <= sfr_value;
                fills_chunk <= limit == chunk && exec_states >= 6'd4;
                advance_by <= 9'(instruction_periods) + (limit == chunk && exec_states >= 6'd4 ? 9'(chunk) : 9'd0);
                if (exec_done) begin
                    elapsed <= elapsed + instruction_periods;
                    state <= ACCOUNT;
                end
                if (sfr_access) begin
                    if (start_command || (commit && !cam_full)) begin
                        sfr_update <= 1'b1;
                        limit <= chunk;
                        state <= U_TIMER1;
                    end else sfr_ack <= 1'b1;
                end
            end
            ACCOUNT: begin
                cycles <= cycles + TIME_BITS'($signed(advance_by));
                advance_by <= 9'(chunk);
                state <= NEXT;
                if (fills_chunk) end_chunk();
            end
            // The execute_run() loop: run an instruction while the current
            // time is before the next event in the chunk or the chunk end,
            // otherwise process that event or end the chunk.
            NEXT: if (elapsed < 8'(limit)) begin
                at <= elapsed[3:0];
                exec_start <= 1'b1;
                state <= RUN;
            end else if (limit != chunk) begin
                at <= limit;
                limit <= chunk;
                state <= U_TIMER1;
            end else begin
                cycles <= cycles + TIME_BITS'($signed(advance_by));
                end_chunk();
            end

            // internal_update() at the offset at. It starts with the timer
            // overflow flags. The conversion and the transmission are
            // checked for the next event at the same time.
            U_TIMER1: begin
                if (due) ios1[5] <= 1'b1;
                scan_from <= '0;
                state <= U_TIMER2;
            end
            U_TIMER2: begin
                if (due) ios1[4] <= 1'b1;
                scan(U_SLOT, U_LEVEL_END);
            end
            // The slot loop: entries that are due, and the next event as long
            // as none is.
            U_SLOT: begin
                scan(U_SLOT, U_LEVEL_END);
                if (due) begin
                    triggered <= 1'b1;
                    if (cam_full && !ios0[7]) ios0[6] <= 1'b0;
                    active[slot] <= 1'b0;
                    case (entry_cmd[3:0])
                        4'h0, 4'h1, 4'h2, 4'h3, 4'h4, 4'h5: ios0[entry_cmd[2:0]] <= entry_cmd[5];
                        4'h6: ios0[1:0] <= {2{entry_cmd[5]}};
                        4'h7: ios0[3:2] <= {2{entry_cmd[5]}};
                        4'h8, 4'h9, 4'ha, 4'hb: ios1[{1'b0, entry_cmd[1:0]}] <= 1'b1;
                        4'he: timer2_reset <= 1'b1;
                        4'hf: begin
                            // internal_update() again from its start.
                            fresh_timer2 <= timer2_reset;
                            depth <= depth + 1'b1;
                            state <= U_TIMER1;
                        end
                        default: begin end
                    endcase
                end
            end
            // A/D completion, serial transmission and the move of a held
            // command into the first free slot. A re-entered update then
            // returns to its caller's slot loop.
            U_LEVEL_END: begin
                if (ad_finished) ad_busy <= 1'b0;
                if (tx_finished) begin
                    tx_busy <= 1'b0;
                    tx_valid <= 1'b1;
                end
                if (refill) begin
                    active[free_slot] <= 1'b1;
                    ios0[7] <= 1'b0;
                    if (last_free) ios0[6] <= 1'b1;
                end
                {fresh_timer2, slot} <= stack_top;
                scan_from <= 4'(stack_top[2:0]) + 1'b1;
                if (depth != 0) begin
                    depth <= depth - 1'b1;
                    state <= U_RETURN;
                end else begin
                    fresh_timer2 <= 1'b0;
                    scan_from <= '0;
                    triggered <= 1'b0;
                    if (triggered) begin
                        limit <= chunk;
                        state <= U_NEXT_SCAN;
                    end else end_update();
                end
            end
            U_RETURN: scan(U_SLOT, U_LEVEL_END);
            // The next event after entries were due: other entries due at the
            // next tick of their timer, the conversion and the transmission.
            U_NEXT_SCAN, U_NEXT_SLOT: scan(U_NEXT_SLOT, U_AD);
            U_AD: state <= U_SERIAL;
            U_SERIAL: end_update();
            default: state <= IDLE;
        endcase
        if (candidate && candidate_at < limit) limit <= candidate_at;

        // Timer 2 restarts at the current offset.
        if (sfr_store && sfr_addr == 5'h15 && sfr_wdata[1]) timer2_reset <= 1'b1;
        if (timer2_reset && ((state == U_LEVEL_END && depth == 0) || state == RUN)) begin
            timer2_reset <= 1'b0;
            timer2 <= at == 0 ? '0 : '{q: 16'hffff, r: 5'd24 - 5'(at)};
        end

        // ad_start(), from an AD_COMMAND write or an HSO entry.
        if (start_command || convert) begin
            ad_busy <= 1'b1;
            ad_left <= AD_PERIODS + 10'(at);
            ad_result_channel <= convert_channel;
            ad_value <= convert_channel == 3'd7 ? knob_value : 10'd0;
        end

        if (sfr_store) begin
            case (sfr_addr)
                5'h02: ad_channel <= sfr_wdata[2:0];
                5'h04: hso_time_low <= sfr_wdata;
                // The command goes to the first free slot.
                5'h05: if (!cam_full) begin
                    active[free_slot] <= 1'b1;
                    if (last_free) ios0[6] <= 1'b1;
                end else ios0[7:6] <= 2'b11;
                5'h06: hso_command <= sfr_wdata[6:0];
                5'h07: begin
                    tx_data <= sfr_wdata;
                    tx_busy <= 1'b1;
                    tx_left <= TX_PERIODS + 14'(at);
                end
                5'h10: port2 <= {sfr_wdata[5], sfr_wdata[0]};
                5'h16: ioc1 <= sfr_wdata[3:1];
                5'h17: pwm <= sfr_wdata;
                default: begin end
            endcase
        end else if (sfr_access && sfr_addr == 5'h16) ios1[5:0] <= '0;

        if (reset) begin
            // The first chunk is prepared like any other, from offset 0.
            state <= U_TIMER1;
            {stepping, step_held, cycles, elapsed, advance_by, at} <= '0;
            fraction <= 5'd23;
            chunk <= 4'd11;
            limit <= 4'd11;
            {timer1, timer2, ad_busy} <= '0;
            // The reference's transmission end is 0 after reset, which the
            // update at time 0 takes for a transmission that has ended.
            tx_busy <= 1'b1;
            {tx_left, tx_data} <= '0;
            {active, hso_command, hso_time_low} <= '0;
            {ad_channel, ad_result_channel, ad_value, ioc1, ios0, ios1, pwm} <= '0;
            port2 <= 2'b01;
            chunk_update <= 1'b1;
            {sfr_update, timer2_reset, fresh_timer2, triggered, depth} <= '0;
        end
    end

    // Moves the start of the time base to the next chunk and starts the
    // internal_update() there. elapsed is up to date and still counts from
    // the old start.
    task automatic end_chunk();
        timer1 <= advance(timer1, chunk);
        timer2 <= advance(timer2, chunk);
        ad_left <= ad_left - 10'(chunk);
        tx_left <= tx_left - 14'(chunk);
        advance_by <= -9'(elapsed);
        fraction <= fraction + 5'd23;
        chunk <= next_chunk;
        limit <= next_chunk;
        at <= '0;
        stepping <= 1'b0;
        chunk_update <= 1'b1;
        state <= U_TIMER1;
    endtask

    task automatic end_update();
        chunk_update <= 1'b0;
        sfr_update <= 1'b0;
        sfr_ack <= sfr_update;
        state <= chunk_update ? IDLE : sfr_update ? RUN : NEXT;
    endtask

    // Selects the next active entry for the state found, or ends the scan.
    task automatic scan(input state_t found, input state_t finished);
        slot <= scan_slot;
        scan_from <= 4'(scan_slot) + 1'b1;
        state <= scan_mask != 0 ? found : finished;
    endtask
endmodule
