// Time base and on-chip peripherals of the 8098 in the MT-32 family, as
// modelled by the MAME i8x9x core that Nuked-MT32 uses.
//
// Time counts 12 MHz oscillator periods. The reference advances the CPU in
// chunks: after every LA32 partial it calls clock(target), which repeatedly
// takes a chunk of clamp(target - totalcycles, 4, 33) periods and runs whole
// instructions until the chunk is used up. An instruction that overruns its
// chunk keeps its effects, but the overrun is discarded, and the next chunk
// starts at the old chunk end. Peripheral state is brought up to date by
// internal_update() at the start of each chunk, at the event times it
// predicts, and when the program commits an HSO entry or starts a
// conversion. This module schedules the same chunks, asks the CPU core for
// one instruction at a time and recomputes the same events.
//
// The update at the start of the next chunk runs as soon as a step ends,
// while busy is low. Its time is known by then, and the only inputs that
// can change before the next step, EXTINT edges and received bytes, set
// request and status bits that the update only ORs into. A step therefore
// starts its first instruction at once, and a chunk that ends without an
// event in it ends the step in the clock after its last instruction. An HSO entry
// that starts a conversion re-enters internal_update() in the reference;
// such updates step through the CAM slots one at a time, otherwise all slots
// are evaluated at once.
//
// Times that the timers see are kept as a quotient and remainder of 24, the
// timer prescale, so that timer values, event times and comparisons need
// only additions. The binary count is kept for the board. TIME_BITS = 48
// keeps the reference's 64-bit times exact for 2^48 periods, 271 days.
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
    // The core holds sfr_req until sfr_ack, which answers in the same clock
    // unless the write first runs internal_update().
    input  wire        sfr_req, sfr_write,
    input  wire [4:0]  sfr_addr,
    input  wire [7:0]  sfr_wdata,
    output wire        sfr_ack,
    output wire  [7:0] sfr_rdata,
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
    localparam int QB = TIME_BITS - 4;
    // A time as quotient and remainder of 24. Packed with the remainder in the
    // low bits, the vector compares like the time itself.
    typedef struct packed {
        logic [QB-1:0] q;
        logic [4:0]    r;
    } qtime_t;
    // An event as the offset from the tick at which internal_update was
    // called: whole ticks and the remainder of the event time.
    typedef struct packed {
        logic [17:0] ticks;
        logic [4:0]  r;
    } offset_t;

    localparam logic [7:0] IRQ_TIMER = 8'h01, IRQ_AD = 8'h02, IRQ_HSO = 8'h08,
                           IRQ_SOFT = 8'h20, IRQ_SERIAL = 8'h40, IRQ_EXTINT = 8'h80;

    function automatic qtime_t qadd(input qtime_t t, input logic [7:0] d);
        logic [3:0] dq;
        logic [5:0] r;
        dq = 4'(d / 8'd24);
        r = 6'(t.r) + 6'(d % 8'd24);
        if (r >= 6'd24) return '{q: t.q + QB'(dq) + 1'b1, r: 5'(r - 6'd24)};
        return '{q: t.q + QB'(dq), r: r[4:0]};
    endfunction

    function automatic logic [16:0] until_match(input logic [15:0] target, now);
        logic [15:0] d;
        d = target - now;
        return d == 0 ? 17'h10000 : {1'b0, d};
    endfunction

    function automatic offset_t min_offset(input offset_t a, b);
        return b < a ? b : a;
    endfunction

    typedef enum logic [3:0] {
        IDLE, PREPARE, CHECK, NEXT, EXECUTE,
        U_TIMERS, U_TRIGGER, U_SLOT, U_LEVEL_END, U_HOLD, U_CANDIDATES, U_MIN4, U_MIN, U_CHUNK
    } state_t;
    state_t state, update_return;

    // Clock bookkeeping: target is the oscillator count that the next clock()
    // call runs to, total the chunk start, now the current instruction time,
    // elapsed the distance between them. idle_cycles is what total_cycles()
    // returns between clock() calls.
    logic [TIME_BITS-1:0] target, target_next, total_bin, now_bin, idle_cycles, chunk_end_bin;
    logic [4:0] target_fraction;
    qtime_t total, now, chunk_end;
    logic [5:0] chunk;
    logic [7:0] elapsed;
    // The next event and whether it falls before the chunk end, which is
    // what a nonzero bcount means in the reference. event_ahead is its
    // distance from the tick of the last update in periods, saturated.
    qtime_t event_time;
    logic event_in_chunk;
    logic [7:0] event_ahead;
    // stepping marks a step in progress, step_held a step that arrived while
    // the update for the next chunk start was still running. prepared says
    // that update is done: between steps nothing that the reference does at
    // the start of clock() depends on the extint or serial input, so the
    // update runs as soon as the previous step ends.
    logic stepping, step_held, prepared;
    // internal_update() working registers.
    qtime_t update_time;
    logic [15:0] timer1_at, timer2_at;
    logic timer2_borrow;
    offset_t candidates [0:11];
    offset_t partial_min [0:2];

    // Peripheral registers.
    logic [7:0] hso_cmd [0:7];
    logic [15:0] hso_time [0:7];
    logic [7:0] hso_active, hold_cmd, hso_command;
    logic [15:0] hold_time;
    logic [7:0] hso_time_low;
    qtime_t timer2_base, ad_done, serial_timer;
    logic [15:0] ad_result;
    // The A/D channel, IOC1 bits 1-3 (EXTINT routing and the timer overflow
    // interrupt enables). IOC0, SP_CON, HSI_MODE and the baud rate have no
    // effect in the reference and are not stored.
    logic [2:0] ad_channel, ioc1;
    logic [7:0] ios0, ios1, sbuf, sp_stat, port2, serial_buf;
    logic extint_q;
    // An SFR write that calls internal_update() is acknowledged afterwards.
    logic sfr_pending;
    wire sfr_updates = sfr_write && ((sfr_addr == 5'h02 && sfr_wdata[3]) ||
                                     (sfr_addr == 5'h05 && hso_active != 8'hff));
    assign sfr_ack = sfr_req && state == EXECUTE && (sfr_pending || !sfr_updates);

    wire [9:0] knob_value = knob > 10'd1020 ? 10'd1020 : knob;
    wire [15:0] timer1_now = now.q[15:0];
    wire [15:0] timer2_now = now.q[15:0] - timer2_base.q[15:0] - 16'(now.r < timer2_base.r);

    assign busy = stepping || step_held || !core_ready;
    assign cycles = stepping ? now_bin : idle_cycles;

    // internal_update() starts with the timer overflow flags.
    typedef struct packed {
        logic [7:0] ios1, pending;
    } flags_t;
    function automatic flags_t timer_flags(input logic [15:0] timer1, timer2, input logic [7:0] ios1_in,
                                           input logic [1:0] enables);
        flags_t f;
        f = '{ios1: ios1_in, pending: 8'h00};
        if (timer1 == 0 && !f.ios1[5]) begin
            f.ios1[5] = 1'b1;
            if (enables[0]) f.pending |= IRQ_TIMER;
        end
        if (timer2 == 0 && !f.ios1[4]) begin
            f.ios1[4] = 1'b1;
            if (enables[1]) f.pending |= IRQ_TIMER;
        end
        return f;
    endfunction

    // trigger_cam() for one CAM slot.
    typedef struct packed {
        logic [7:0] ios0, ios1, active, pending;
        logic timer2_reset, ad_start;
    } cam_t;
    function automatic cam_t cam_trigger(input cam_t s_in, input logic [2:0] slot, input logic [5:0] cmd);
        cam_t s;
        s = s_in;
        if (s.active == 8'hff && !s.ios0[7]) s.ios0[6] = 1'b0;
        s.active[slot] = 1'b0;
        case (cmd[3:0])
            4'h0, 4'h1, 4'h2, 4'h3, 4'h4, 4'h5: s.ios0[cmd[2:0]] = cmd[5];
            4'h6: s.ios0[1:0] = {2{cmd[5]}};
            4'h7: s.ios0[3:2] = {2{cmd[5]}};
            4'h8, 4'h9, 4'ha, 4'hb: s.ios1[{1'b0, cmd[1:0]}] = 1'b1;
            4'he: s.timer2_reset = 1'b1;
            4'hf: s.ad_start = 1'b1;
            default: begin end
        endcase
        if (cmd[4]) s.pending |= cmd[3] ? IRQ_SOFT : IRQ_HSO;
        return s;
    endfunction

    // All slots at once. This equals the reference's slot loop unless a
    // matching slot starts a conversion, because ad_start() re-enters
    // internal_update(); U_SLOT then steps through the slots one at a time.
    flags_t first_flags;
    cam_t all_slots;
    logic [7:0] trig;
    logic reenter;
    always_comb begin
        first_flags = timer_flags(timer1_at, timer2_at, ios1, ioc1[2:1]);
        all_slots = '{ios0: ios0, ios1: first_flags.ios1, active: hso_active, pending: first_flags.pending,
                      timer2_reset: 1'b0, ad_start: 1'b0};
        for (int i = 0; i < 8; ++i) begin
            trig[i] = hso_active[i] && hso_time[i] == (hso_cmd[i][6] ? timer2_at : timer1_at);
            if (trig[i]) all_slots = cam_trigger(all_slots, 3'(i), hso_cmd[i][5:0]);
        end
        reenter = all_slots.ad_start;
    end

    // The end of internal_update(): A/D completion, serial transmit and the
    // move of a held command into the first free slot.
    wire ad_finished = ad_done != 0 && update_time >= ad_done;
    wire serial_finished = update_time == serial_timer;
    logic [2:0] free_slot;
    logic refill;
    always_comb begin
        free_slot = 3'd0;
        refill = 1'b0;
        for (int i = 7; i >= 0; --i) if (!hso_active[i]) begin
            free_slot = 3'(i);
            refill = ios0[7];
        end
    end

    // Return stack of the re-entered updates: the slot that started the
    // conversion and that level's timer 2 value.
    logic [2:0] slot;
    logic [15:0] slot_timer2;
    logic [3:0] depth;
    logic [2:0] stack_slot [0:9];
    logic [15:0] stack_timer2 [0:9];
    wire [15:0] timer2_update = 16'(update_time.q - timer2_base.q - QB'(update_time.r < timer2_base.r));

    // Event candidates relative to update_time's tick.
    offset_t cand [0:11];
    always_comb begin
        logic [17:0] since;
        for (int i = 0; i < 8; ++i) begin
            if (!hso_active[i]) cand[i] = '1;
            else if (hso_cmd[i][6])
                cand[i] = '{ticks: 18'(until_match(hso_time[i], timer2_at)) - 18'(timer2_borrow),
                            r: timer2_base.r};
            else cand[i] = '{ticks: 18'(until_match(hso_time[i], timer1_at)), r: 5'd0};
        end
        cand[8] = ad_done == 0 ? '1 : '{ticks: ad_done.q[17:0] - update_time.q[17:0], r: ad_done.r};
        cand[9] = serial_timer == 0 ? '1 :
                  '{ticks: serial_timer.q[17:0] - update_time.q[17:0], r: serial_timer.r};
        // The overflow events use total_cycles(), the current instruction time,
        // with the timer values at the update time.
        since = now.q[17:0] - update_time.q[17:0];
        cand[10] = '{ticks: since + 18'h10000 - 18'(timer1_at), r: now.r};
        cand[11] = '{ticks: since + 18'h10000 - 18'(timer2_at), r: now.r};
    end

    // Chunk length clamp(target - total_cycles(), 4, 33) for the first chunk
    // of a step and for a further one.
    function automatic logic [5:0] chunk_length(input logic [TIME_BITS-1:0] diff);
        return diff > 33 ? 6'd33 : diff < 4 ? 6'd4 : diff[5:0];
    endfunction
    wire [5:0] first_len = chunk_length(target_next - total_bin);
    wire [5:0] next_len = chunk_length(target - total_bin);

    // The periods that the finished instruction charged.
    wire [7:0] spent = 8'(exec_states) * 8'd3;
    wire [7:0] elapsed_next = elapsed + spent;

    // One slot of the stepped slot loop, and internal_update() from its start
    // when that slot starts a conversion.
    wire slot_match = hso_active[slot] && hso_time[slot] == (hso_cmd[slot][6] ? slot_timer2 : timer1_at);
    cam_t slot_cam;
    flags_t slot_flags;
    assign slot_cam = cam_trigger('{ios0: ios0, ios1: ios1, active: hso_active, pending: 8'h00,
                                    timer2_reset: 1'b0, ad_start: 1'b0}, slot, hso_cmd[slot][5:0]);
    assign slot_flags = timer_flags(timer1_at, timer2_update, slot_cam.ios1, ioc1[2:1]);
    wire nested = slot_match && slot_cam.ad_start;

    // The interrupt of the caller's slot after a re-entered update, see
    // U_LEVEL_END.
    wire [1:0] irq_select = refill && free_slot == stack_slot[depth - 1] ? hold_cmd[4:3] :
                            hso_cmd[stack_slot[depth - 1]][4:3];

    // The next event among the candidates.
    offset_t event_offset;
    assign event_offset = min_offset(min_offset(partial_min[0], partial_min[1]), partial_min[2]);

    // The end of internal_update() in U_TRIGGER without re-entry and in
    // U_LEVEL_END (finish_update).
    wire finishing = (state == U_TRIGGER && !reenter) || state == U_LEVEL_END;

    // INT_PENDING and SP_STAT after this clock.
    logic [7:0] pending_next, sp_stat_next;
    always_comb begin
        pending_next = pending;
        sp_stat_next = sp_stat;
        if (reset) begin
            pending_next = '0;
            sp_stat_next = '0;
        end else begin
            case (state)
                EXECUTE: if (!sfr_pending && sfr_req) begin
                    if (!sfr_write) begin
                        if (sfr_addr == 5'h11) sp_stat_next &= 8'h80;
                    end else if (sfr_addr == 5'h09) pending_next = sfr_wdata;
                end
                U_TRIGGER: pending_next |= reenter ? first_flags.pending : all_slots.pending;
                U_SLOT: if (slot_match) pending_next |= slot_cam.ad_start ? slot_flags.pending : slot_cam.pending;
                U_LEVEL_END: if (depth != 0 && irq_select[1]) pending_next |= irq_select[0] ? IRQ_SOFT : IRQ_HSO;
                default: begin end
            endcase
            if (finishing && ad_finished) pending_next |= IRQ_AD;
            if (finishing && serial_finished) begin
                pending_next |= IRQ_SERIAL;
                sp_stat_next |= 8'h20;
            end
            // Interrupt sources outside the CPU's instruction stream. The
            // board changes extint and delivers serial bytes between steps.
            if (extint && !extint_q && !ioc1[0]) pending_next |= IRQ_EXTINT;
            if (rx_valid) begin
                sp_stat_next |= 8'h40;
                pending_next |= IRQ_SERIAL;
            end
            if (irq_ack) pending_next[irq_level] = 1'b0;
        end
    end

    logic [7:0] sfr_value;
    assign sfr_rdata = sfr_value;
    always_comb begin
        case (sfr_addr)
            5'h02: sfr_value = ad_result[7:0];
            5'h03: sfr_value = ad_result[15:8];
            5'h06: sfr_value = 8'h00;  // HSI status, no HSI input is connected.
            5'h07: sfr_value = sbuf;
            5'h09: sfr_value = pending;
            5'h0a: sfr_value = timer1_now[7:0];
            5'h0b: sfr_value = timer1_now[15:8];
            5'h0c: sfr_value = timer2_now[7:0];
            5'h0d: sfr_value = timer2_now[15:8];
            5'h0e: sfr_value = {3'b000, la32_sh3, 4'b0000};
            5'h0f: sfr_value = 8'hff;  // The 8098 has no port 1.
            5'h10: sfr_value = 8'hfd & (port2 | (extint ? 8'h1e : 8'h1a));
            5'h11: sfr_value = sp_stat;
            5'h15: sfr_value = ios0;
            5'h16: sfr_value = ios1;
            default: sfr_value = 8'h00;
        endcase
    end

    always_ff @(posedge clk) begin
        exec_start <= 1'b0;
        tx_valid <= 1'b0;
        if (step) step_held <= 1'b1;

        if (reset) begin
            state <= PREPARE;
            stepping <= 1'b0;
            step_held <= 1'b0;
            prepared <= 1'b0;
            target <= '0;
            target_next <= TIME_BITS'(11);
            chunk_end_bin <= '0;
            event_ahead <= '0;
            target_fraction <= '0;
            total_bin <= '0;
            now_bin <= '0;
            idle_cycles <= '0;
            total <= '0;
            now <= '0;
            chunk_end <= '0;
            chunk <= '0;
            elapsed <= '0;
            event_time <= '0;
            event_in_chunk <= 1'b0;
            update_time <= '0;
            for (int i = 0; i < 8; ++i) begin
                hso_cmd[i] <= '0;
                hso_time[i] <= '0;
            end
            hso_active <= '0;
            hold_cmd <= '0;
            hold_time <= '0;
            hso_command <= '0;
            hso_time_low <= '0;
            timer2_base <= '0;
            ad_done <= '0;
            serial_timer <= '0;
            ad_result <= '0;
            ad_channel <= '0;
            ios0 <= '0;
            ios1 <= '0;
            ioc1 <= 3'b000;
            sbuf <= '0;
            port2 <= 8'h01;
            serial_buf <= '0;
            pwm <= '0;
            extint_q <= 1'b0;
            sfr_pending <= 1'b0;
            tx_data <= '0;
        end else begin
            case (state)
                // A step starts the chunk that the prepared update belongs
                // to, and with it the first instruction, which always
                // precedes the next event.
                IDLE: if ((step || step_held) && core_ready && prepared) begin
                    step_held <= 1'b0;
                    // clock((la32_cycles * 375) >> 8) with la32_cycles
                    // advancing by 8: 11 + 23/32 periods per partial.
                    target <= target_next;
                    target_fraction <= target_fraction + 5'd23;
                    target_next <= target_next + TIME_BITS'(11) + TIME_BITS'(target_fraction + 5'd23 >= 5'd9);
                    if (total_bin < target_next) begin
                        chunk <= first_len;
                        chunk_end <= qadd(total, 8'(first_len));
                        chunk_end_bin <= total_bin + TIME_BITS'(first_len);
                        now_bin <= total_bin;
                        elapsed <= '0;
                        event_in_chunk <= event_ahead < 8'(total.r) + 8'(first_len);
                        prepared <= 1'b0;
                        stepping <= 1'b1;
                        exec_start <= 1'b1;
                        state <= EXECUTE;
                    end
                end
                // internal_update() at the start of the next chunk.
                PREPARE: begin
                    now <= total;
                    update_time <= total;
                    update_return <= IDLE;
                    prepared <= 1'b1;
                    state <= U_TIMERS;
                end
                // A further chunk within the same clock() call.
                CHECK: if (total_bin < target) begin
                    chunk <= next_len;
                    chunk_end <= qadd(total, 8'(next_len));
                    chunk_end_bin <= total_bin + TIME_BITS'(next_len);
                    now <= total;
                    now_bin <= total_bin;
                    elapsed <= '0;
                    update_time <= total;
                    update_return <= NEXT;
                    state <= U_TIMERS;
                end else begin
                    stepping <= 1'b0;
                    state <= PREPARE;
                end
                // The execute_run() loop: run an instruction while the current
                // time is before the next event in the chunk (or the chunk end
                // when there is none), otherwise process that event.
                NEXT: if (event_in_chunk ? now < event_time : elapsed < 8'(chunk)) begin
                    exec_start <= 1'b1;
                    state <= EXECUTE;
                end else if (event_in_chunk) begin
                    update_time <= event_time;
                    update_return <= NEXT;
                    state <= U_TIMERS;
                end else begin
                    idle_cycles <= now_bin + TIME_BITS'(chunk);
                    total_bin <= chunk_end_bin;
                    total <= chunk_end;
                    state <= CHECK;
                end
                EXECUTE: begin
                    if (sfr_pending) begin
                        // Return from an internal_update() that an SFR write
                        // started; sfr_ack answers now.
                        if (sfr_req) sfr_pending <= 1'b0;
                    end else if (sfr_req) begin
                        if (!sfr_write) begin
                            if (sfr_addr == 5'h16) ios1 <= ios1 & 8'hc0;
                        end else case (sfr_addr)
                            5'h02: begin
                                ad_channel <= sfr_wdata[2:0];
                                if (sfr_wdata[3]) begin
                                    ad_result <= {sfr_wdata[2:0] == 3'd7 ? knob_value : 10'd0, 6'(8 | sfr_wdata[2:0])};
                                    ad_done <= '{q: now.q + QB'(21), r: now.r};
                                    update_time <= now;
                                    update_return <= EXECUTE;
                                    sfr_pending <= 1'b1;
                                    state <= U_TIMERS;
                                end
                            end
                            5'h04: hso_time_low <= sfr_wdata;
                            5'h05: begin
                                // The command goes to the first free slot.
                                if (hso_active != 8'hff) begin
                                    hso_active[free_slot] <= 1'b1;
                                    hso_cmd[free_slot] <= hso_command;
                                    hso_time[free_slot] <= {sfr_wdata, hso_time_low};
                                    if ((hso_active | (8'h01 << free_slot)) == 8'hff) ios0[6] <= 1'b1;
                                    update_time <= now;
                                    update_return <= EXECUTE;
                                    sfr_pending <= 1'b1;
                                    state <= U_TIMERS;
                                end else begin
                                    ios0[7:6] <= 2'b11;
                                    hold_cmd <= hso_command;
                                    hold_time <= {sfr_wdata, hso_time_low};
                                end
                            end
                            5'h06: hso_command <= sfr_wdata;
                            5'h07: begin
                                serial_buf <= sfr_wdata;
                                serial_timer <= '{q: now.q + QB'(400), r: now.r};
                            end
                            5'h10: port2 <= sfr_wdata & 8'h21;
                            5'h15: if (sfr_wdata[1]) timer2_base <= now;
                            5'h16: ioc1 <= sfr_wdata[3:1];
                            5'h17: pwm <= sfr_wdata;
                            default: begin end
                        endcase
                    end
                    if (exec_done) begin
                        now <= qadd(now, spent);
                        now_bin <= now_bin + TIME_BITS'(spent);
                        elapsed <= elapsed_next;
                        // Without an event in the chunk, the next instruction
                        // or the chunk end follows directly.
                        if (event_in_chunk) state <= NEXT;
                        else if (elapsed_next < 8'(chunk)) exec_start <= 1'b1;
                        else begin
                            idle_cycles <= now_bin + TIME_BITS'(spent) + TIME_BITS'(chunk);
                            total_bin <= chunk_end_bin;
                            total <= chunk_end;
                            if (chunk_end_bin < target) state <= CHECK;
                            else begin
                                stepping <= 1'b0;
                                state <= PREPARE;
                            end
                        end
                    end
                end
                // internal_update(update_time). The instruction time now is
                // what the reference calls total_cycles().
                U_TIMERS: begin
                    timer1_at <= update_time.q[15:0];
                    timer2_at <= 16'(update_time.q - timer2_base.q - QB'(update_time.r < timer2_base.r));
                    state <= U_TRIGGER;
                end
                U_TRIGGER: begin
                    if (reenter) begin
                        ios1 <= first_flags.ios1;
                        slot <= 3'd0;
                        slot_timer2 <= timer2_at;
                        depth <= 4'd0;
                        state <= U_SLOT;
                    end else begin
                        ios0 <= all_slots.ios0;
                        ios1 <= all_slots.ios1;
                        hso_active <= all_slots.active;
                        if (all_slots.timer2_reset) timer2_base <= update_time;
                        finish_update();
                        state <= U_HOLD;
                    end
                end
                // The slot loop of the reference with its re-entry.
                U_SLOT: begin
                    if (slot_match) begin
                        ios0 <= slot_cam.ios0;
                        ios1 <= slot_cam.ios1;
                        hso_active <= slot_cam.active;
                        if (slot_cam.timer2_reset) timer2_base <= update_time;
                        if (slot_cam.ad_start) begin
                            ad_result <= {ad_channel == 3'd7 ? knob_value : 10'd0, 6'(8 | ad_channel)};
                            ad_done <= '{q: update_time.q + QB'(21), r: update_time.r};
                            // internal_update() again from its start.
                            ios1 <= slot_flags.ios1;
                            stack_slot[depth] <= slot;
                            stack_timer2[depth] <= slot_timer2;
                            depth <= depth + 1'b1;
                            slot <= 3'd0;
                            slot_timer2 <= timer2_update;
                        end
                    end
                    if (!nested) begin
                        slot <= slot + 1'b1;
                        if (slot == 3'd7) state <= U_LEVEL_END;
                    end
                end
                U_LEVEL_END: begin
                    finish_update();
                    if (depth != 0) begin
                        // The re-entered update moves a held command before
                        // its caller continues with the next slot. The
                        // caller's trigger_cam() then picks the interrupt
                        // from the slot's command, which the move may have
                        // replaced (irq_select).
                        if (refill) move_hold();
                        slot <= stack_slot[depth - 1] + 1'b1;
                        slot_timer2 <= stack_timer2[depth - 1];
                        depth <= depth - 1'b1;
                        if (stack_slot[depth - 1] != 3'd7) state <= U_SLOT;
                    end else state <= U_HOLD;
                end
                U_HOLD: begin
                    if (refill) move_hold();
                    // Timer 2 again, the trigger may have reset it.
                    timer2_at <= timer2_update;
                    timer2_borrow <= update_time.r < timer2_base.r;
                    state <= U_CANDIDATES;
                end
                U_CANDIDATES: begin
                    candidates <= cand;
                    state <= U_MIN4;
                end
                U_MIN4: begin
                    for (int g = 0; g < 3; ++g)
                        partial_min[g] <= min_offset(min_offset(candidates[4 * g], candidates[4 * g + 1]),
                                                     min_offset(candidates[4 * g + 2], candidates[4 * g + 3]));
                    state <= U_MIN;
                end
                U_MIN: begin
                    event_time <= '{q: update_time.q + QB'(event_offset.ticks), r: event_offset.r};
                    event_ahead <= event_offset.ticks >= 18'd3 ? 8'hff :
                                   8'(event_offset.ticks[1:0]) * 8'd24 + 8'(event_offset.r);
                    state <= U_CHUNK;
                end
                U_CHUNK: begin
                    event_in_chunk <= event_time < chunk_end;
                    state <= update_return;
                end
                default: state <= IDLE;
            endcase

            // The board delivers serial bytes between steps; the requests
            // they raise are in pending_next.
            extint_q <= extint;
            if (rx_valid) sbuf <= rx_data;
        end
        pending <= pending_next;
        sp_stat <= sp_stat_next;
    end

    // finish_update(); its interrupt requests and status bits are in
    // pending_next and sp_stat_next.
    task automatic finish_update;
        if (ad_finished) begin
            ad_done <= '0;
            ad_result[3] <= 1'b0;
        end
        if (serial_finished) begin
            serial_timer <= '0;
            tx_valid <= 1'b1;
            tx_data <= serial_buf;
        end
    endtask

    task automatic move_hold;
        hso_active[free_slot] <= 1'b1;
        hso_cmd[free_slot] <= hold_cmd;
        hso_time[free_slot] <= hold_time;
        ios0[7] <= 1'b0;
        if ((hso_active | (8'h01 << free_slot)) == 8'hff) ios0[6] <= 1'b1;
    endtask
endmodule
