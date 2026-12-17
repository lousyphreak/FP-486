// Roland MPU-401 at 330h (data) and 331h (status and command), in UART mode
// and in intelligent mode. It follows the MPU-401 model of DOSBox Staging
// (src/hardware/audio/mpu401.cpp, release v0.83.1, GPL-2.0-or-later), the
// emulation DOS games are known to work with: the same commands and replies,
// IRQ 9 and status bits, and the same sequencer with its quirks. A reset puts
// it in intelligent mode, and command 3Fh selects UART mode.
//
// UART mode sends every data byte to the MIDI port. Only a reset (FFh) is
// recognized, and it sends no acknowledge. A data byte of FFh is followed by
// DOSBox's device reset, as is every reset command: All Notes Off and Reset
// All Controllers on each channel.
//
// In intelligent mode the host plays up to eight tracks and a conductor. When
// the MPU wants data for track n it queues F0h+n, and the host answers with a
// timing byte and a MIDI message, a mark (F8h–FFh; FCh ends the track) or, for
// the conductor (request F9h), a command and its data byte. The MPU clock
// counts the timing bytes down at tempo x timebase ticks per minute, sends each
// message when its count runs out and asks for the next one. FCh in the queue
// means all tracks have ended, FDh is the clock-to-host tick. A timing byte of
// zero sends the message 0.06 ms later. Commands D0h–D7h and DFh send a MIDI
// or system message at once. Version (ACh), revision (ADh), tempo (AFh), the
// recording counter (ABh) and play counters (A0h–A7h) are answered, and the
// metronome, MIDI-thru and relative-tempo settings are accepted without
// effect, as in DOSBox. The board has no MIDI input, so recording finds no
// data. IRQ 9 rises when a byte enters the empty reply queue and falls when a
// read leaves it empty. When play (08h) empties the queue under a raised IRQ,
// its acknowledge drops the IRQ for one clock, so that the edge-triggered PIC
// sees a new request, as DOSBox's PIC would. Reading the data port with the
// queue empty returns FEh, which DOSBox also treats as an acknowledge. After a
// reset, commands are held for 14 ms and the output-busy bit stays set while
// one waits.
//
// Time: one MPU tick takes ceil(60 x CLOCK_HZ / (tempo x timebase)) clocks,
// the first clock at or after DOSBox's event delay of 60,000 / (tempo x
// timebase) ms. Like DOSBox, each tick is timed from when the previous one was
// handled, using the tempo at that moment. The 0.06 ms and 14 ms delays are
// rounded to the nearest clock.
//
// Differences from DOSBox: MIDI bytes pass through a 256-byte buffer to the
// 31,250-baud port, which DOSBox never needs. In intelligent mode the
// output-busy bit is also set while the buffer is half full, so it takes a
// burst from one tick or command at any fill below half. In UART mode the bit
// keeps the manual's meaning, that the MPU cannot take a byte: it is set only
// while the buffer is full, and a burst goes into the buffer at once, as the
// MPU's firmware moves each host byte into its RAM. Pacing the host to the
// port would break drivers that wait for the bit only briefly and drop the
// byte (Monkey Island polls 200 times, less than one 320 us MIDI byte). If the
// host ignores the busy bit until the buffer is full, the MPU holds its
// acknowledge until there is room, and no byte is lost. A reset
// command drops the bytes still waiting in the buffer, and its device reset
// goes into the MIDI stream, where DOSBox hands it to the synth beside the
// stream. The reset fills less than half the buffer, so the output-busy bit
// stays clear across back-to-back resets; DMX (Doom) gives up on the MPU if
// it is still set about 10 ms after its second reset. Power-on sends no
// device reset. At most 32 delayed end-of-input events wait at once, and tracks
// keep at most eight message bytes, where DOSBox overruns its buffers.
module mpu401 #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire        clk, reset, cyc, stb, we,
    input  wire [1:0]  sel,
    input  wire [15:0] wdata,
    output logic       ack,
    output logic [31:0] rdata,
    // IRQ 9.
    output logic       irq,
    output logic       midi_valid,
    output logic [7:0] midi_data,
    input  wire        midi_ready
);
    localparam longint MINUTE = 64'(CLOCK_HZ) * 60;
    localparam int MW = $clog2(MINUTE + 1);
    localparam longint EOI_CLOCKS = (64'(CLOCK_HZ) * 6 + 50_000) / 100_000;
    localparam longint RESET_CLOCKS = (64'(CLOCK_HZ) * 14 + 500) / 1000;
    localparam int RW = $clog2(RESET_CLOCKS + 1);
    localparam int MIDI_DEPTH = 256, EOI_DEPTH = 32, QUEUE_DEPTH = 32;
    if (MINUTE < 64'd96_000 || EOI_CLOCKS < 1 || EOI_CLOCKS >= 64'd1 << 23) begin : clock_check
        $error("mpu401: CLOCK_HZ out of range");
    end

    localparam logic [7:0] ACK = 8'hfe;
    // Message types, as in DOSBox.
    localparam logic [1:0] T_OVERFLOW = 2'd0, T_MARK = 2'd1, T_SYSTEM = 2'd2, T_MIDI = 2'd3;
    // DOSBox's data_onoff: -1 (ignore data), timing byte, message bytes.
    localparam logic [1:0] D_OFF = 2'd3, D_TIME = 2'd0, D_MSG = 2'd1, D_MSG2 = 2'd2;

    typedef enum logic [4:0] {
        S_IDLE, S_READ, S_COND_DATA, S_WD, S_OUT1, S_OUT2, S_DISPATCH, S_EOI, S_EOI_TAIL,
        S_UT, S_UT_OUT, S_UT_TAIL, S_EV_TRACK, S_EV_COND, S_EV_CTH,
        S_WC, S_WC_RT, S_NOTES, S_WC_Q1, S_WC_Q2
    } state_t;
    // Kinds of operation, for the testbench.
    localparam logic [1:0] OP_HOST = 2'd0, OP_TICK = 2'd1, OP_EOI = 2'd2, OP_RESET_DONE = 2'd3;

    state_t state;
    // Host access waiting to be handled, one lane at a time, data port first.
    logic host_active, host_started, host_we;
    logic [1:0] host_lanes;
    logic [7:0] host_data, host_cmd, read_data, read_status;

    // Reply queue.
    logic [7:0] queue [0:QUEUE_DEPTH-1];
    logic [4:0] queue_pos;
    logic [5:0] queue_used;

    // Device state, named after DOSBox's.
    logic uart_mode, reset_wait, block_ack, playing, conductor, cond_req, cond_set;
    logic wsd, wsm, wsd_start, irq_pending, send_now, eoi_scheduled, clock_to_host, irq_raise;
    logic [1:0] data_onoff;
    logic [7:0] command_byte, cmd_pending, tmask, cmask, amask;
    logic [15:0] req_mask;
    logic [2:0] channel, old_chan;
    logic [7:0] tempo, timebase, cth_counter, cth_savecount;
    logic [5:0] cth_rate;
    // Tracks. The message bytes live in a 64-byte memory.
    logic [7:0] counter [0:7];
    logic [3:0] vlength [0:7];
    logic [1:0] msg_length [0:7], msg_type [0:7];
    logic [7:0] mark_end;
    // Zero at configuration, like DOSBox's at start.
    /* verilator lint_off PROCASSINIT */
    logic [7:0] values [0:63] = '{default: 8'h00};
    /* verilator lint_on PROCASSINIT */
    logic value_we;
    logic [5:0] value_waddr;
    logic [7:0] value_wdata;
    // Conductor. Only its first two bytes are ever read.
    logic [7:0] cond_counter, cond_value0, cond_value1;
    logic [1:0] cond_vlength;
    logic cond_command;
    // DOSBox's function-static message length and byte count, which the
    // send-data commands and track data share.
    logic [1:0] seq_length;
    logic [2:0] seq_cnt;

    // Sequencing registers.
    logic [7:0] wc_val, wd_val, ret_byte, rt_byte, q1_byte, q2_byte, out1, out2;
    logic wc_to_cond, notes_send, notes_reset, q1_send, q2_send, out2_send, ut_from_tick;
    logic [2:0] ut_ch, notes_phase;
    logic [3:0] ut_k, ev_i, notes_ch;

    // Timers. The tick timer runs while playing or sending clock-to-host.
    logic [MW-1:0] tick_left;
    logic [15:0] tick_step;
    logic tick_pending;
    wire [15:0] tick_rate = tempo * timebase;
    wire running = (playing || clock_to_host) && !uart_mode;
    logic [RW-1:0] reset_left;
    wire reset_done = reset_wait && reset_left == 0;
    logic [23:0] now;
    logic [23:0] eoi_times [0:EOI_DEPTH-1];
    logic [4:0] eoi_head, eoi_tail;
    logic [5:0] eoi_count;
    wire [23:0] eoi_age = now - eoi_times[eoi_head];
    wire eoi_due = eoi_count != 0 && eoi_age >= 24'(EOI_CLOCKS);

    // MIDI output buffer.
    logic [7:0] midi_buffer [0:MIDI_DEPTH-1];
    logic [7:0] midi_head, midi_tail;
    logic [8:0] midi_count;
    wire midi_full = midi_count == 9'(MIDI_DEPTH);

    wire [7:0] status = {queue_used == 0, cmd_pending != 0 ||
                         (uart_mode ? midi_full : midi_count >= 9'(MIDI_DEPTH / 2)), 6'h3f};
    // A reset command that runs now (not one held during the reset wait)
    // empties the buffer before queueing the device reset.
    wire midi_flush = state == S_WC && wc_val == 8'hff && !(reset_wait && cmd_pending != 0);
    // A UART-mode byte goes straight to the port while the buffer is empty.
    wire uart_direct = state == S_WD && uart_mode && midi_count == 0 && !midi_valid && midi_ready;
    wire [7:0] value_read = values[state == S_WD ? {channel, 3'd0} : {ut_ch, ut_k[2:0]}];
    wire [3:0] ut_last = vlength[ut_ch] > 8 ? 4'd8 : vlength[ut_ch];

    function automatic logic [3:0] lowest(input logic [15:0] mask);
        lowest = 4'd0;
        for (int i = 15; i >= 0; --i)
            if (mask[i]) lowest = 4'(i);
    endfunction

    // Bytes for the MIDI buffer and the reply queue, one each per clock.
    logic midi_want, midi_push, queue_want, queue_push;
    logic [7:0] midi_byte, queue_byte;
    always_comb begin
        midi_want = 1'b0;
        midi_byte = rt_byte;
        case (state)
            S_WC_RT: midi_want = 1'b1;
            S_NOTES: begin
                midi_want = 1'b1;
                case (notes_phase)
                    3'd0, 3'd3: midi_byte = {4'hb, notes_ch};
                    3'd1: midi_byte = 8'h7b;
                    3'd4: midi_byte = 8'h79;
                    default: midi_byte = 8'h00;
                endcase
            end
            S_UT: begin
                midi_want = msg_type[ut_ch] == T_MARK && mark_end[ut_ch];
                midi_byte = 8'hfc;
            end
            S_UT_OUT: begin midi_want = 1'b1; midi_byte = value_read; end
            S_OUT1: begin midi_want = 1'b1; midi_byte = out1; end
            S_OUT2: begin midi_want = 1'b1; midi_byte = out2; end
            S_COND_DATA: begin midi_want = uart_mode && command_byte != 0; midi_byte = cond_value1; end
            S_WD: begin midi_want = uart_mode && !uart_direct; midi_byte = wd_val; end
            default: ;
        endcase
        midi_push = midi_want && !midi_full;
        queue_want = state == S_WC_Q1 || state == S_WC_Q2 || (state == S_EOI_TAIL && req_mask != 0);
        queue_byte = state == S_WC_Q1 ? q1_byte : state == S_WC_Q2 ? q2_byte : 8'hf0 + 8'(lowest(req_mask));
        queue_push = queue_want && !block_ack && queue_used < 6'(QUEUE_DEPTH);
    end

    always_ff @(posedge clk) begin
        if (queue_push) queue[queue_pos + queue_used[4:0]] <= queue_byte;
        if (midi_push) midi_buffer[midi_tail] <= midi_byte;
        if (state == S_DISPATCH && send_now && eoi_count != 6'(EOI_DEPTH)) eoi_times[eoi_tail] <= now;
        if (value_we) values[value_waddr] <= value_wdata;
    end

    // DOSBox's QueueByte, for the byte in queue_byte.
    task automatic queue_reply();
        if (block_ack) block_ack <= 1'b0;
        else begin
            // DOSBox raises the IRQ for every byte that enters the empty
            // queue. One that is still high drops for a clock first.
            if (queue_used == 0) begin
                irq_pending <= 1'b1;
                irq <= !irq;
                irq_raise <= irq;
            end
            if (queue_used < 6'(QUEUE_DEPTH)) queue_used <= queue_used + 1'b1;
        end
    endtask

    // Data byte of commands E0h–EFh.
    task automatic set_parameter(input logic [7:0] x);
        case (command_byte)
            8'he0: tempo <= x < 4 ? 8'd4 : x > 250 ? 8'd250 : x;
            8'he7: cth_rate <= x[7:2];
            8'hec: tmask <= x;
            8'hed: cmask <= x;
            default: ;
        endcase
        command_byte <= 8'h00;
    endtask

    task automatic update_conductor();
        if (cond_value0 == 8'hfc) begin
            cond_value0 <= 8'h00;
            conductor <= 1'b0;
            req_mask[9] <= 1'b0;
            if (amask == 0) req_mask[12] <= 1'b1;
        end else begin
            cond_vlength <= 2'd0;
            cond_counter <= 8'hf0;
            req_mask[9] <= 1'b1;
        end
    endtask

    // DOSBox's MPU401_Reset, also the state after power-on.
    task automatic mpu_reset();
        irq <= 1'b0;
        irq_raise <= 1'b0;
        uart_mode <= 1'b0;
        eoi_count <= '0;
        eoi_head <= eoi_tail;
        {eoi_scheduled, wsd, wsm, conductor, cond_req, cond_set, playing, irq_pending} <= '0;
        cmask <= 8'hff;
        amask <= 8'h00;
        tmask <= 8'h00;
        data_onoff <= D_OFF;
        command_byte <= 8'h00;
        block_ack <= 1'b0;
        tempo <= 8'd100;
        timebase <= 8'd120;
        clock_to_host <= 1'b0;
        cth_rate <= 6'd60;
        cth_counter <= 8'd0;
        cth_savecount <= 8'd0;
        req_mask <= '0;
        cond_counter <= 8'd0;
        cond_command <= 1'b0;
        for (int i = 0; i < 8; ++i) begin
            msg_type[i] <= T_OVERFLOW;
            counter[i] <= 8'd0;
        end
    endtask

    // After a command: all-notes-off or the device reset, then the replies,
    // then return.
    function automatic state_t command_next(input logic notes, q1, q2, to_cond);
        return notes ? S_NOTES : q1 ? S_WC_Q1 : q2 ? S_WC_Q2 : to_cond ? S_COND_DATA : S_IDLE;
    endfunction

    always_ff @(posedge clk) begin : control
        automatic logic [7:0] v, c;
        automatic logic [3:0] posd;
        automatic logic [2:0] cnt, t;
        automatic logic [1:0] len;
        automatic logic [15:0] r;
        automatic logic rt, notes, reset_notes, q1, q2, o1, o2, done, tick_reload, eoi_pop;
        ack <= 1'b0;
        value_we <= 1'b0;
        tick_reload = 1'b0;
        eoi_pop = 1'b0;
        if (cyc && stb && !reset && !host_active) begin
            host_active <= 1'b1;
            host_we <= we;
            host_lanes <= sel;
            host_data <= wdata[7:0];
            host_cmd <= wdata[15:8];
            read_data <= 8'hff;
            read_status <= 8'hff;
        end
        if (reset_wait && reset_left != 0) reset_left <= reset_left - 1'b1;
        now <= now + 1'b1;
        if (irq_raise) begin
            irq <= 1'b1;
            irq_raise <= 1'b0;
        end

        // The MIDI buffer drains one byte every second clock at most, so with
        // the Sound Blaster DSP at most two bytes reach the port after it
        // reports busy.
        midi_valid <= 1'b0;
        if (midi_count != 0 && midi_ready && !midi_valid) begin
            midi_valid <= 1'b1;
            midi_data <= midi_buffer[midi_head];
            midi_head <= midi_head + 1'b1;
        end
        midi_count <= midi_count + 9'(midi_push) - 9'(midi_count != 0 && midi_ready && !midi_valid);
        if (midi_push) midi_tail <= midi_tail + 1'b1;
        // A byte taken from the buffer this clock still reaches the port.
        if (midi_flush) begin
            midi_head <= midi_tail;
            midi_count <= '0;
        end

        case (state)
            S_IDLE:
                if (host_active && (host_started || !(reset_done || eoi_due || tick_pending))) begin
                    host_started <= 1'b1;
                    if (host_lanes[0]) begin
                        host_lanes[0] <= 1'b0;
                        if (host_we) begin
                            wd_val <= host_data;
                            state <= S_WD;
                        end else begin
                            // DOSBox's MPU401_ReadData.
                            v = queue_used != 0 ? queue[queue_pos] : ACK;
                            if (queue_used != 0) begin
                                queue_pos <= queue_pos + 1'b1;
                                queue_used <= queue_used - 1'b1;
                            end
                            if (queue_used <= 1) irq <= 1'b0;
                            read_data <= v;
                            ret_byte <= v;
                            state <= S_READ;
                        end
                    end else if (host_lanes[1]) begin
                        host_lanes[1] <= 1'b0;
                        if (host_we) begin
                            wc_val <= host_cmd;
                            wc_to_cond <= 1'b0;
                            state <= S_WC;
                        end else read_status <= status;
                    end else begin
                        ack <= 1'b1;
                        rdata <= {16'hffff, read_status, read_data};
                        host_active <= 1'b0;
                        host_started <= 1'b0;
                    end
                end else if (reset_done) begin
                    // DOSBox's MPU401_ResetDone runs a command held during
                    // the reset.
                    reset_wait <= 1'b0;
                    if (cmd_pending != 0) begin
                        wc_val <= cmd_pending - 1'b1;
                        cmd_pending <= 8'h00;
                        wc_to_cond <= 1'b0;
                        state <= S_WC;
                    end
                end else if (eoi_due) begin
                    eoi_pop = 1'b1;
                    state <= S_EOI;
                end else if (tick_pending) begin
                    // DOSBox's MPU401_Event. It waits while a request is
                    // pending.
                    tick_reload = 1'b1;
                    ev_i <= 4'd0;
                    if (!irq_pending) state <= playing ? S_EV_TRACK : S_EV_CTH;
                end

            S_READ: begin
                // A read of a request or acknowledge selects what data
                // writes mean next.
                state <= S_IDLE;
                if (ret_byte[7:3] == 5'b11110) begin
                    channel <= ret_byte[2:0];
                    data_onoff <= D_TIME;
                    cond_req <= 1'b0;
                end else if (ret_byte == 8'hf9) begin
                    // The conductor's command runs now, without its
                    // acknowledge.
                    data_onoff <= D_TIME;
                    cond_req <= 1'b1;
                    if (cond_command) begin
                        block_ack <= 1'b1;
                        wc_val <= cond_value0;
                        wc_to_cond <= 1'b1;
                        state <= S_WC;
                    end
                end else if (ret_byte == 8'hfc || ret_byte == 8'hfd || ret_byte == ACK) begin
                    data_onoff <= D_OFF;
                    state <= S_DISPATCH;
                end
            end

            S_COND_DATA:
                if (!midi_want || midi_push) begin
                    if (command_byte != 0 && !uart_mode) set_parameter(cond_value1);
                    cond_command <= 1'b0;
                    state <= S_IDLE;
                    if (midi_want && cond_value1 == 8'hff) begin
                        {notes_reset, q1_send, q2_send, wc_to_cond} <= 4'b1000;
                        notes_ch <= 4'd0;
                        notes_phase <= 3'd0;
                        state <= S_NOTES;
                    end
                end

            S_WD: begin
                // DOSBox's MPU401_WriteData.
                v = wd_val;
                state <= S_IDLE;
                if (uart_mode) begin
                    // The byte goes to the port, or to the buffer while
                    // anything waits there or the port is busy.
                    if (uart_direct) begin
                        midi_valid <= 1'b1;
                        midi_data <= v;
                    end
                    if (!uart_direct && !midi_push) state <= S_WD;
                    else if (v == 8'hff) begin
                        {notes_reset, q1_send, q2_send, wc_to_cond} <= 4'b1000;
                        notes_ch <= 4'd0;
                        notes_phase <= 3'd0;
                        state <= S_NOTES;
                    end
                end else if (command_byte != 0) set_parameter(v);
                else if (wsd) begin
                    // Send a MIDI message now. A data byte repeats the last
                    // status of that track.
                    cnt = wsd_start ? 3'd0 : seq_cnt;
                    len = seq_length;
                    o1 = 1'b0;
                    o2 = 1'b0;
                    done = 1'b0;
                    out1 <= value_read;
                    if (wsd_start) begin
                        wsd_start <= 1'b0;
                        case (v[7:4])
                            4'hc, 4'hd, 4'h8, 4'h9, 4'ha, 4'hb, 4'he: begin
                                value_we <= 1'b1;
                                value_waddr <= {channel, 3'd0};
                                value_wdata <= v;
                                len = v[7:5] == 3'b110 ? 2'd2 : 2'd3;
                            end
                            4'hf: begin
                                wsd <= 1'b0;
                                channel <= old_chan;
                                done = 1'b1;
                            end
                            default: begin
                                cnt = 3'd1;
                                o1 = 1'b1;
                            end
                        endcase
                    end
                    if (!done) begin
                        if (cnt < 3'(len)) begin
                            o2 = 1'b1;
                            cnt = cnt + 1'b1;
                        end
                        if (cnt == 3'(len)) begin
                            wsd <= 1'b0;
                            channel <= old_chan;
                        end
                    end
                    seq_cnt <= cnt;
                    seq_length <= len;
                    out2 <= v;
                    out2_send <= o2;
                    state <= o1 ? S_OUT1 : o2 ? S_OUT2 : S_IDLE;
                end else if (wsm) begin
                    // Send a system message now, or system exclusive data
                    // up to F7h.
                    out2 <= v;
                    if (v == 8'hf7) begin
                        wsm <= 1'b0;
                        state <= S_OUT2;
                    end else begin
                        cnt = wsd_start ? 3'd0 : seq_cnt;
                        len = seq_length;
                        if (wsd_start) begin
                            wsd_start <= 1'b0;
                            len = v == 8'hf2 ? 2'd3 : v == 8'hf3 ? 2'd2 : v == 8'hf6 ? 2'd1 : 2'd0;
                        end
                        if (len == 0 || cnt < 3'(len)) begin
                            state <= S_OUT2;
                            if (cnt != 3'd7) cnt = cnt + 1'b1;
                        end
                        if (cnt == 3'(len)) wsm <= 1'b0;
                        seq_cnt <= cnt;
                        seq_length <= len;
                    end
                end else if (cond_req) begin
                    // Conductor data: a timing byte, then a command and
                    // perhaps its data byte.
                    case (data_onoff)
                        D_TIME: begin
                            cond_vlength <= 2'd0;
                            if (v < 8'hf0) begin
                                data_onoff <= D_MSG;
                                send_now <= v == 0;
                                cond_counter <= v;
                            end else begin
                                data_onoff <= D_OFF;
                                state <= S_DISPATCH;
                            end
                        end
                        D_MSG, D_MSG2: begin
                            if (data_onoff == D_MSG) cond_command <= v != 8'hf8 && v != 8'hf9;
                            if (cond_vlength == 0) cond_value0 <= v;
                            if (cond_vlength == 1) cond_value1 <= v;
                            if (cond_vlength != 2) cond_vlength <= cond_vlength + 1'b1;
                            if (data_onoff == D_MSG && v[7:4] == 4'he) data_onoff <= D_MSG2;
                            else state <= S_DISPATCH;
                        end
                        default: ;
                    endcase
                end else begin
                    // Track data: a timing byte, then a MIDI message, a
                    // running-status message or a mark.
                    case (data_onoff)
                        D_TIME:
                            if (v < 8'hf0) begin
                                data_onoff <= D_MSG;
                                send_now <= v == 0;
                                counter[channel] <= v;
                            end else begin
                                data_onoff <= D_OFF;
                                state <= S_DISPATCH;
                            end
                        D_MSG: begin
                            posd = vlength[channel] + 1'b1;
                            len = seq_length;
                            if (posd == 1) begin
                                case (v[7:4])
                                    4'hf: begin
                                        msg_type[channel] <= v > 8'hf7 ? T_MARK : T_SYSTEM;
                                        mark_end[channel] <= v == 8'hfc;
                                        len = 2'd1;
                                    end
                                    4'hc, 4'hd, 4'h8, 4'h9, 4'ha, 4'hb, 4'he: begin
                                        msg_type[channel] <= T_MIDI;
                                        len = v[7:5] == 3'b110 ? 2'd2 : 2'd3;
                                        msg_length[channel] <= len;
                                    end
                                    default: begin
                                        posd = 4'd2;
                                        msg_type[channel] <= T_MIDI;
                                        len = msg_length[channel];
                                    end
                                endcase
                            end
                            if (!(posd == 1 && v >= 8'hf0) && posd != 0 && posd <= 8) begin
                                value_we <= 1'b1;
                                value_waddr <= {channel, 3'(posd - 1'b1)};
                                value_wdata <= v;
                            end
                            vlength[channel] <= posd;
                            seq_length <= len;
                            if (posd == 4'(len)) state <= S_DISPATCH;
                        end
                        default: ;
                    endcase
                end
            end

            S_OUT1: if (midi_push) state <= out2_send ? S_OUT2 : S_IDLE;
            S_OUT2: if (midi_push) state <= S_IDLE;

            S_DISPATCH:
                // DOSBox's MPU401_EOIHandlerDispatch: a timing byte of zero
                // delays the end of input.
                if (send_now) begin
                    eoi_scheduled <= 1'b1;
                    if (eoi_count != 6'(EOI_DEPTH)) begin
                        eoi_tail <= eoi_tail + 1'b1;
                        eoi_count <= eoi_count + 1'b1;
                    end
                    state <= S_IDLE;
                end else state <= eoi_scheduled ? S_IDLE : S_EOI;

            S_EOI: begin
                // DOSBox's MPU401_EOIHandler: play a message sent with
                // timing byte zero, then request the next data.
                eoi_scheduled <= 1'b0;
                state <= S_EOI_TAIL;
                if (send_now) begin
                    send_now <= 1'b0;
                    if (cond_req) update_conductor();
                    else begin
                        ut_ch <= channel;
                        ut_from_tick <= 1'b0;
                        state <= S_UT;
                    end
                end
            end
            S_EOI_TAIL: begin
                irq_pending <= 1'b0;
                if (req_mask != 0) begin
                    req_mask[lowest(req_mask)] <= 1'b0;
                    queue_reply();
                end
                state <= S_IDLE;
            end

            S_UT:
                // DOSBox's UpdateTrack and MPU401_IntelligentOut.
                if (!midi_want || midi_push) begin
                    ut_k <= 4'd0;
                    state <= S_UT_TAIL;
                    if (midi_want) begin
                        amask[ut_ch] <= 1'b0;
                        req_mask[{1'b0, ut_ch}] <= 1'b0;
                    end
                    if (msg_type[ut_ch] == T_MIDI && vlength[ut_ch] != 0) state <= S_UT_OUT;
                end
            S_UT_OUT:
                if (midi_push) begin
                    ut_k <= ut_k + 1'b1;
                    if (ut_k + 1'b1 == ut_last) state <= S_UT_TAIL;
                end
            S_UT_TAIL: begin
                if (amask[ut_ch]) begin
                    vlength[ut_ch] <= 4'd0;
                    msg_type[ut_ch] <= T_OVERFLOW;
                    counter[ut_ch] <= 8'hf0;
                    req_mask[{1'b0, ut_ch}] <= 1'b1;
                end else if (amask == 0 && !conductor) req_mask[12] <= 1'b1;
                state <= ut_from_tick ? S_EV_TRACK : S_EOI_TAIL;
            end

            S_EV_TRACK:
                if (ev_i[3]) state <= S_EV_COND;
                else begin
                    t = ev_i[2:0];
                    ev_i <= ev_i + 1'b1;
                    if (amask[t]) begin
                        c = counter[t];
                        if (c != 0) c = c - 1'b1;
                        counter[t] <= c;
                        if (c == 0) begin
                            ut_ch <= t;
                            ut_from_tick <= 1'b1;
                            state <= S_UT;
                        end
                    end
                end
            S_EV_COND: begin
                state <= S_EV_CTH;
                if (conductor) begin
                    c = cond_counter;
                    if (c != 0) c = c - 1'b1;
                    cond_counter <= c;
                    if (c == 0) update_conductor();
                end
            end
            S_EV_CTH: begin
                r = req_mask;
                if (clock_to_host) begin
                    c = cth_counter + 1'b1;
                    if (c >= {2'b00, cth_rate}) begin
                        c = 8'd0;
                        r[13] = 1'b1;
                    end
                    cth_counter <= c;
                end
                req_mask <= r;
                state <= !irq_pending && r != 0 ? S_EOI : S_IDLE;
            end

            S_WC: begin
                // DOSBox's MPU401_WriteCommand.
                v = wc_val;
                if (uart_mode && v != 8'hff) state <= wc_to_cond ? S_COND_DATA : S_IDLE;
                else if (reset_wait && (cmd_pending != 0 || v != 8'hff)) begin
                    cmd_pending <= v + 1'b1;
                    state <= wc_to_cond ? S_COND_DATA : S_IDLE;
                end else begin
                    rt = 1'b0;
                    notes = 1'b0;
                    reset_notes = 1'b0;
                    q1 = 1'b0;
                    q2 = 1'b1;
                    q1_byte <= ACK;
                    q2_byte <= ACK;
                    if (v <= 8'h2f) begin
                        // MIDI stop, start and continue, then the sequencer.
                        rt = v[1:0] != 0;
                        case (v[1:0])
                            2'd1: begin
                                rt_byte <= 8'hfc;
                                cth_savecount <= cth_counter;
                            end
                            2'd2: begin
                                rt_byte <= 8'hfa;
                                cth_counter <= 8'd0;
                                cth_savecount <= 8'd0;
                            end
                            2'd3: begin
                                rt_byte <= 8'hfb;
                                cth_counter <= cth_savecount;
                            end
                            default: ;
                        endcase
                        case (v[3:2])
                            2'd1: begin
                                playing <= 1'b0;
                                notes = 1'b1;
                            end
                            2'd2: begin
                                playing <= 1'b1;
                                queue_used <= '0;
                                queue_pos <= '0;
                            end
                            default: ;
                        endcase
                    end else if (v[7:3] == 5'b10100) begin
                        q1 = cmask[v[2:0]];
                        q1_byte <= counter[v[2:0]];
                    end else if (v[7:3] == 5'b11010) begin
                        old_chan <= channel;
                        channel <= v[2:0];
                        wsd <= 1'b1;
                        wsm <= 1'b0;
                        wsd_start <= 1'b1;
                    end else
                        case (v)
                            8'hdf: begin
                                wsd <= 1'b0;
                                wsm <= 1'b1;
                                wsd_start <= 1'b1;
                            end
                            8'h8e: cond_set <= 1'b0;
                            8'h8f: cond_set <= 1'b1;
                            8'h94: clock_to_host <= 1'b0;
                            8'h95: clock_to_host <= 1'b1;
                            8'hc2, 8'hc3, 8'hc4, 8'hc5, 8'hc6, 8'hc7, 8'hc8:
                                timebase <= 8'd48 + 8'd24 * (v - 8'hc2);
                            8'he0, 8'he1, 8'he2, 8'he4, 8'he6, 8'he7, 8'hec, 8'hed, 8'hee, 8'hef:
                                command_byte <= v;
                            8'hab, 8'hac, 8'had, 8'haf: begin
                                q1 = 1'b1;
                                q2_byte <= v == 8'hab ? 8'h00 : v == 8'hac ? 8'h15 :
                                           v == 8'had ? 8'h01 : tempo;
                            end
                            8'hb8, 8'hb9: begin
                                // Clear the play counters and map.
                                notes = 1'b1;
                                for (int i = 0; i < 8; ++i) begin
                                    counter[i] <= 8'd0;
                                    msg_type[i] <= T_OVERFLOW;
                                end
                                cond_counter <= 8'd0;
                                cond_command <= 1'b0;
                                conductor <= cond_set;
                                if (!cond_set) cond_req <= 1'b0;
                                amask <= tmask;
                                req_mask <= '0;
                                irq_pending <= 1'b1;
                            end
                            8'hff: begin
                                reset_wait <= 1'b1;
                                reset_left <= RW'(RESET_CLOCKS - 1);
                                mpu_reset();
                                notes = 1'b1;
                                reset_notes = 1'b1;
                                q2 = !uart_mode;
                            end
                            8'h3f: uart_mode <= 1'b1;
                            default: ;
                        endcase
                    notes_send <= notes;
                    notes_reset <= reset_notes;
                    q1_send <= q1;
                    q2_send <= q2;
                    notes_ch <= 4'd0;
                    notes_phase <= 3'd0;
                    state <= rt ? S_WC_RT : command_next(notes, q1, q2, wc_to_cond);
                end
            end
            S_WC_RT: if (midi_push) state <= command_next(notes_send, q1_send, q2_send, wc_to_cond);
            S_NOTES:
                // Bn 7Bh 00h on each channel, followed by Bn 79h 00h for the
                // device reset.
                if (midi_push) begin
                    done = notes_phase == (notes_reset ? 3'd5 : 3'd2);
                    notes_phase <= done ? 3'd0 : notes_phase + 1'b1;
                    if (done) notes_ch <= notes_ch + 1'b1;
                    if (done && notes_ch == 15)
                        state <= command_next(1'b0, q1_send, q2_send, wc_to_cond);
                end
            S_WC_Q1: begin
                queue_reply();
                state <= command_next(1'b0, 1'b0, q2_send, wc_to_cond);
            end
            S_WC_Q2: begin
                queue_reply();
                state <= command_next(1'b0, 1'b0, 1'b0, wc_to_cond);
            end
            default: state <= S_IDLE;
        endcase

        if (eoi_pop) begin
            eoi_head <= eoi_head + 1'b1;
            eoi_count <= eoi_count - 1'b1;
        end
        // The next tick is timed from when this one is handled.
        if (!running || tick_reload) begin
            tick_pending <= 1'b0;
            tick_left <= MW'(MINUTE) - MW'(tick_rate);
            tick_step <= tick_rate;
        end else if (!tick_pending) begin
            if (tick_left <= MW'(tick_step)) tick_pending <= 1'b1;
            else tick_left <= tick_left - MW'(tick_step);
        end

        if (reset) begin
            state <= S_IDLE;
            {host_active, host_started, ack, midi_valid} <= '0;
            queue_used <= '0;
            queue_pos <= '0;
            {reset_wait, wsd_start, send_now, notes_reset} <= '0;
            cmd_pending <= 8'h00;
            channel <= 3'd0;
            old_chan <= 3'd0;
            seq_length <= 2'd0;
            seq_cnt <= 3'd0;
            mark_end <= '0;
            for (int i = 0; i < 8; ++i) begin
                vlength[i] <= 4'd0;
                msg_length[i] <= 2'd0;
            end
            cond_value0 <= 8'h00;
            cond_value1 <= 8'h00;
            cond_vlength <= 2'd0;
            midi_count <= '0;
            midi_head <= '0;
            midi_tail <= '0;
            mpu_reset();
            eoi_head <= '0;
            eoi_tail <= '0;
        end
    end

`ifndef SYNTHESIS
    // Testbench view: an operation starts, as the idle state takes up a host
    // access, the end of a reset, an end of input or a tick.
    /* verilator lint_off UNUSEDSIGNAL */
    logic op_begin;
    logic [1:0] op_kind;
    /* verilator lint_on UNUSEDSIGNAL */
    wire idle_host = host_active && (host_started || !(reset_done || eoi_due || tick_pending));
    always_ff @(posedge clk) begin
        op_begin <= 1'b0;
        if (state == S_IDLE) begin
            if (idle_host) begin
                if (!host_started) begin
                    op_begin <= 1'b1;
                    op_kind <= OP_HOST;
                end
            end else if (reset_done || eoi_due || tick_pending) begin
                op_begin <= 1'b1;
                op_kind <= reset_done ? OP_RESET_DONE : eoi_due ? OP_EOI : OP_TICK;
            end
        end
    end
`endif
endmodule
