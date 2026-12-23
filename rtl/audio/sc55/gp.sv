// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// Roland TC24SC201AF (GP). Voice and effect state lives in two block RAMs,
// the register file that the H8 programs, and two units work on it:
//
// - The address unit walks the voices of a frame in slot order. It reads a
//   voice's addresses and pitch, fetches its exponent nibble and four wave
//   samples, advances its playback position and raises the loop interrupt.
//   Slot 31 is the chorus oscillator, which it steps last. Samples wait in a
//   small RAM, so wave reads continue while the arithmetic works on earlier
//   voices or on the effects.
// - The arithmetic unit runs the microprogram in gp_microcode.sv: DAC output,
//   effects, one pass per voice and the chorus delay taps. It has one
//   multiplier, one saturating adder, one shifter and an envelope unit.
//
// A frame takes 131 clocks plus 39 for each sounding and 10 for each silent
// voice, or longer if the wave reads take longer. The H8 reaches the state
// between frames. Its writes wait in a queue, so only reads stall it.
//
// Reset clears the voice state, and clear_address must take every value while
// it lasts. The delay memory is cleared outside.
//
// Block RAM port 1 belongs to the arithmetic unit. Port 2 serves the address
// unit during a frame and the H8 between frames.
module sc55_gp (
    input  wire        clk, reset, sample_tick, gp4,
    input  wire [8:0]  clear_address,
    input  wire        reg_valid, reg_write,
    input  wire [5:0]  reg_address,
    input  wire [7:0]  reg_wdata,
    output wire        reg_ready,
    output logic [7:0] reg_rdata,
    output logic       irq,
    output wire        oversampling,
    output wire [4:0]  last_voice_slot,
    // A sample tick that should start a frame found the GP busy or its
    // output still pending, so the frame is skipped.
    output wire        frame_missed,
    output logic       wave_valid,
    output logic [21:0] wave_address,
    input  wire        wave_ready,
    input  wire [7:0]  wave_data,
    // Effect delay memory, 16K x 16. One access per clock; read data arrives
    // two clocks after its address.
    output logic [13:0] delay_address,
    output logic        delay_write,
    output logic [15:0] delay_wdata,
    input  wire  [15:0] delay_rdata,
    output logic       pcm_valid,
    input  wire        pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right,
    output logic signed [17:0] dac_left, dac_right
);
    import sc55_gp_math::*;
    import sc55_gp_microcode::*;

    typedef enum logic [1:0] {CLEAR, IDLE, DIAGNOSTIC, FRAME} state_t;
    state_t state;
    logic [13:0] envelope_count;
    logic [27:0] enable_mask, pending_mask;
    logic enable_changed;
    logic [4:0] channel, irq_channel;
    logic [7:0] config_dac, config_voice;
    logic [19:0] write_latch, read_latch;
    logic [23:0] diag_address;
    logic [7:0] diag_byte;
    logic running, half_frame, second_pending;
    logic signed [17:0] second_left, second_right;

    wire frame_due = sample_tick && !half_frame && (!pcm_valid || pcm_ready);
    wire frame_start = state == IDLE && frame_due;
    assign frame_missed = !reset && sample_tick && !half_frame && state != CLEAR && !frame_start;
    assign oversampling = config_dac[6];
    assign last_voice_slot = config_voice[4:0];
    assign pcm_left = dac_word(dac_left);
    assign pcm_right = dac_word(dac_right);

    // Voice state. Bank A holds 20-bit words 0-5 of each slot; GP4 extends
    // the filter band (1) and low-pass state (3) to 32 bits. Bank B holds
    // 16-bit words 0-11.
    logic        a1_enable, a1_write, a2_write, b1_enable, b1_write, b2_write;
    logic [7:0]  a1_address, a2_address;
    logic [8:0]  b1_address, b2_address;
    logic [31:0] a2_wdata;
    logic [15:0] b1_wdata, b2_wdata;
    wire  [31:0] a1_data, a2_data;
    wire  [15:0] b1_data, b2_data;
    logic [31:0] sum;
    sc55_gp_ram #(.WIDTH(32), .ADDRESS_BITS(8)) bank_a (
        .clk, .enable_1(a1_enable), .write_1(a1_write), .address_1(a1_address), .wdata_1(sum), .rdata_1(a1_data),
        .write_2(a2_write), .address_2(a2_address), .wdata_2(a2_wdata), .rdata_2(a2_data)
    );
    sc55_gp_ram #(.WIDTH(16), .ADDRESS_BITS(9)) bank_b (
        .clk, .enable_1(b1_enable), .write_1(b1_write), .address_1(b1_address), .wdata_1(b1_wdata), .rdata_1(b1_data),
        .write_2(b2_write), .address_2(b2_address), .wdata_2(b2_wdata), .rdata_2(b2_data)
    );

    // ---------------------------------------------------------------- H8 port
    // Writes are queued and take effect in order once the GP is between
    // frames. A read waits for the queue; one that returns the read latch
    // (39h-3Bh) does not wait for the frame.
    logic [13:0] write_queue [0:15];
    logic [3:0] queue_head, queue_tail;
    wire queue_empty = queue_head == queue_tail;
    wire queue_full = queue_tail + 1'b1 == queue_head;
    logic latch_a, latch_b;   // a RAM read for the read latch is in progress
    wire latch_read = reg_address == 6'h39 || reg_address == 6'h3a || reg_address == 6'h3b;
    wire between_frames = state == IDLE && !frame_due;
    assign reg_ready = reg_write ? !queue_full && state != CLEAR :
                       queue_empty && !latch_a && !latch_b && (between_frames || (latch_read && state != CLEAR));
    wire read_accept = reg_valid && !reg_write && reg_ready;
    wire queue_pop = between_frames && !queue_empty;
    wire [5:0] pop_address;
    wire [7:0] pop_data;
    assign {pop_address, pop_data} = write_queue[queue_head];
    wire [5:0] host_address = queue_empty ? reg_address : pop_address;
    wire host_a = (host_address >= 6'h04 && host_address < 6'h10) || (host_address >= 6'h24 && host_address < 6'h30);
    wire host_b = (host_address >= 6'h10 && host_address < 6'h20) || (host_address >= 6'h30 && host_address < 6'h38);
    wire [2:0] host_a_word = {!host_address[3], !host_address[2], host_address[5]};
    wire [3:0] host_b_word = {host_address[5], host_address[3:1]};
    always_ff @(posedge clk) begin
        if (reg_valid && reg_write && reg_ready) write_queue[queue_tail] <= {reg_address, reg_wdata};
        if (reset) {queue_head, queue_tail} <= '0;
        else begin
            queue_tail <= queue_tail + 4'(reg_valid && reg_write && reg_ready);
            queue_head <= queue_head + 4'(queue_pop);
        end
    end

    always_comb begin
        case (reg_address)
            6'h39: reg_rdata = {4'b0, read_latch[19:16]};
            6'h3a: reg_rdata = read_latch[15:8];
            6'h3b: reg_rdata = read_latch[7:0];
            6'h3c, 6'h3e: reg_rdata = {2'b0, enable_changed, irq_channel};
            6'h3f: reg_rdata = diag_byte;
            default: reg_rdata = 0;
        endcase
    end

    // ----------------------------------------------------------- Address unit
    typedef enum logic [3:0] {U_IDLE, U_CONTROL, U_PHASE, U_PITCH, U_RESPONSE, U_PREPARE, U_EXPONENT,
                              U_FETCH, U_DRAIN, U_STORE, U_STORE_CONTROL, U_WAIT, U_CHORUS} unit_state_t;
    unit_state_t unit_state;
    logic [4:0] unit_slot;
    logic [5:0] fetched;         // voices whose samples are ready
    logic effects_done;          // the effects no longer need slots 29 and 31
    logic [15:0] control, phase;
    logic [19:0] start, stop, loop;
    logic [16:0] phase_sum;
    logic response;
    logic [20:0] walk;           // direction and address of the next tap
    logic [2:0] walk_index;
    logic [19:0] next_position;
    logic next_direction;
    logic end_group;
    logic exponent_high;
    logic [2:0] fetch_index;
    logic wave_mapped;
    logic same_group;            // the requested tap is in the start's group

    logic chorus, chorus_done;   // the oscillator's turn, and its end
    logic diag_requested;
    logic key;                   // the voice is on; valid from U_PHASE
    always_ff @(posedge clk)
        key <= chorus || (unit_slot < 28 && enable_mask[unit_slot] && pending_mask[unit_slot]);
    wire previous_key = control[5];
    wire sounding = key && previous_key;
    wire backwards = phase[15], alternate = control[6], reverse = control[7];
    wire [2:0] whole_steps = phase_sum[16:14];
    wire [20:0] walk_next = wave_step(walk[19:0], stop, loop, alternate, reverse, walk[20]);

    // The exponent nibble covers 16 samples. It precedes the group that the
    // voice enters next.
    wire [19:0] exponent_position = !alternate && end_group ? loop : start;
    wire bit_four = exponent_position[4];
    wire group_up = (bit_four ^ reverse) && sounding && (alternate ? backwards ^ !end_group : !end_group);
    wire group_down = alternate && !(backwards ^ !end_group) && sounding && !(bit_four ^ reverse);
    wire [19:0] packed_address = 20'(exponent_position[19:5]) +
        (group_up == group_down ? 20'd0 : (group_up ^ reverse) ? 20'd1 : 20'hfffff);
    wire past_loop = start >= loop && loop != 0;
    wire voice_edge = past_loop ^ reverse;

    wire wave_done = !wave_mapped || wave_ready;
    wire [7:0] wave_byte = wave_mapped ? wave_data : 8'b0;
    logic [23:0] location;
    always_comb begin
        if (state == DIAGNOSTIC) location = diag_address;
        else if (unit_state == U_EXPONENT) location = {control[11:8], packed_address};
        else location = {control[11:8], walk[19:0]};
    end
    wire [21:0] mapped = wave_location(location, config_voice[5], gp4);

    // Returned bytes, one clock later.
    logic byte_valid, byte_exponent, byte_same, byte_used;
    logic [1:0] byte_tap;
    logic [7:0] byte_data;
    logic [3:0] new_shift;
    // Per tap: played past, exponent shift, sample. Per voice: sounding,
    // interpolation phase.
    logic [12:0] taps [0:127];
    logic [6:0] tap_phase [0:31];
    logic voice_sounding [0:31];
    always_ff @(posedge clk) begin
        byte_valid <= unit_state == U_FETCH && wave_done;
        byte_exponent <= fetch_index == 0;
        byte_tap <= 2'(fetch_index - 1'b1);
        byte_same <= same_group;
        byte_used <= whole_steps >= fetch_index;
        byte_data <= wave_byte;
        if (byte_valid && byte_exponent) new_shift <= exponent_high ? byte_data[7:4] : byte_data[3:0];
        if (byte_valid && !byte_exponent)
            taps[{unit_slot, byte_tap}] <= {byte_used, 4'd10 - (byte_same ? control[15:12] : new_shift), byte_data};
        if (unit_state == U_STORE) begin
            tap_phase[unit_slot] <= phase[13:7];
            voice_sounding[unit_slot] <= sounding;
        end
    end

    // Address unit and H8 accesses share port 2.
    always_comb begin
        a2_write = 1'b0;
        b2_write = 1'b0;
        a2_address = {unit_slot, 3'd4};
        b2_address = {unit_slot, 4'd7};
        a2_wdata = 32'(next_position);
        b2_wdata = {next_direction, phase[14], phase_sum[13:0]};
        if (state == CLEAR) begin
            a2_write = 1'b1;
            b2_write = 1'b1;
            a2_address = clear_address[7:0];
            b2_address = clear_address[8:0];
            a2_wdata = '0;
            b2_wdata = '0;
        end else if (state == FRAME) begin
            case (unit_state)
                U_PHASE: begin
                    a2_address = {unit_slot, 3'd0};
                    b2_address = {unit_slot, 4'd8};
                end
                U_PITCH: begin
                    a2_address = {unit_slot, 3'd2};
                    b2_address = {control[4:0], 4'd0};
                end
                U_RESPONSE: b2_address = {unit_slot, 4'd6};
                U_STORE: begin
                    a2_write = running && sounding;
                    b2_address = {unit_slot, 4'd8};
                    b2_write = chorus ? running : running || !sounding;
                    if (!chorus && !sounding) b2_wdata = '0;
                    else if (!chorus && response && !phase[14] && !irq && voice_edge) b2_wdata[14] = 1'b1;
                end
                U_STORE_CONTROL: begin
                    b2_write = running && key;
                    b2_wdata = control;
                    b2_wdata[5] = 1'b1;
                    if (!chorus && (next_position[19:4] != start[19:4] || !previous_key))
                        b2_wdata[15:12] = new_shift;
                end
                default: begin end
            endcase
        end else begin
            a2_address = {channel, host_a_word};
            b2_address = {channel, host_b_word};
            a2_wdata = 32'({write_latch[19:8], pop_data});
            b2_wdata = {write_latch[15:8], pop_data};
            a2_write = queue_pop && host_a && host_address[1:0] == 3;
            b2_write = queue_pop && host_b && host_address[0];
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            unit_state <= U_IDLE;
            {wave_valid, irq, irq_channel, fetched, unit_slot, chorus, chorus_done, diag_requested} <= '0;
        end else begin
            if (read_accept && reg_address == 6'h3e) irq <= 1'b0;
            case (unit_state)
                U_IDLE: begin
                    unit_slot <= '0;
                    if (frame_start) begin
                        {fetched, chorus, chorus_done} <= '0;
                        unit_state <= U_CONTROL;
                    end
                end
                U_CONTROL: unit_state <= U_PHASE;
                U_PHASE: begin
                    start <= a2_data[19:0];
                    control <= b2_data;
                    unit_state <= U_PITCH;
                end
                U_PITCH: begin
                    stop <= a2_data[19:0];
                    phase <= b2_data;
                    // A silent voice keeps no position and needs no samples.
                    unit_state <= key ? U_RESPONSE : U_STORE;
                end
                U_RESPONSE: begin
                    loop <= a2_data[19:0];
                    phase_sum <= 17'(phase[13:0]) + 17'(b2_data);
                    unit_state <= U_PREPARE;
                end
                U_PREPARE: begin
                    response <= b2_data[0];
                    end_group <= (backwards ? loop[19:4] : stop[19:4]) == start[19:4];
                    walk <= {backwards, start};
                    walk_index <= 3'd1;
                    next_position <= start;
                    next_direction <= backwards;
                    fetch_index <= '0;
                    unit_state <= chorus ? U_CHORUS : U_EXPONENT;
                end
                U_EXPONENT: begin
                    {wave_address, wave_mapped} <= {mapped, mapped != '1};
                    wave_valid <= mapped != '1;
                    exponent_high <= bit_four ^ ((alternate || !end_group) && previous_key);
                    unit_state <= U_FETCH;
                end
                // The walk stays one tap ahead of the read in progress.
                U_FETCH: if (wave_done) begin
                    fetch_index <= fetch_index + 1'b1;
                    if (fetch_index == 4 || !sounding) begin
                        wave_valid <= 1'b0;
                        unit_state <= U_DRAIN;
                    end else begin
                        {wave_address, wave_mapped} <= {mapped, mapped != '1};
                        wave_valid <= mapped != '1;
                        same_group <= walk[19:4] == start[19:4];
                        walk_voice(3'd4);
                    end
                end
                // The last byte reaches the sample RAM.
                U_DRAIN: unit_state <= U_STORE;
                // The chorus oscillator moves one step at most.
                U_CHORUS: begin
                    walk_voice(3'd1);
                    unit_state <= U_STORE;
                end
                U_STORE: begin
                    if (!chorus && sounding && response && !phase[14] && !irq && voice_edge) begin
                        irq <= 1'b1;
                        irq_channel <= unit_slot;
                    end
                    if (key) unit_state <= U_STORE_CONTROL;
                    else next_voice();
                end
                U_STORE_CONTROL: if (chorus) begin
                    chorus_done <= 1'b1;
                    unit_state <= U_IDLE;
                end else next_voice();
                // Slot 31 follows once the effects have used its state.
                default: if (effects_done) begin
                    chorus <= 1'b1;
                    unit_slot <= 5'd31;
                    unit_state <= U_CONTROL;
                end
            endcase
            diag_requested <= state == DIAGNOSTIC && !(diag_requested && wave_done);
            if (state == DIAGNOSTIC) begin
                if (!diag_requested) begin
                    {wave_address, wave_mapped} <= {mapped, mapped != '1};
                    wave_valid <= mapped != '1;
                end else if (wave_done) wave_valid <= 1'b0;
            end
        end
    end

    task automatic walk_voice(input logic [2:0] last);
        walk <= walk_next;
        walk_index <= walk_index + 1'b1;
        if (whole_steps >= walk_index && walk_index <= last) begin
            next_position <= walk_next[19:0];
            if (walk_index != 4) next_direction <= walk_next[20];
        end
    endtask

    task automatic next_voice;
        fetched <= fetched + 1'b1;
        if (unit_slot == last_voice_slot) unit_state <= U_WAIT;
        else begin
            unit_slot <= unit_slot + 1'b1;
            unit_state <= U_CONTROL;
        end
    endtask

    // -------------------------------------------------------- Arithmetic unit
    // Each microinstruction addresses the RAMs at stage 0, selects its
    // operands at stage 1, multiplies or adds at stage 2 and has its sum at
    // stage 3 or its product at stage 4.
    logic [7:0] pc;
    logic [5:0] next_slot;       // the voice that the microprogram takes next
    logic [4:0] slot;
    op_t op;                     // stage 0
    wire voice_ready = fetched > next_slot;

    // Effect returns that a voice pass adds to the mix.
    logic return_valid, return_right, return_chorus;
    logic [7:0] return_a;
    logic [8:0] return_b;
    wire [4:0] return_slot = slot == last_voice_slot ? 5'd31 : slot + 1'b1;
    always_ff @(posedge clk) begin
        return_valid <= 1'b1;
        case (return_slot)
            17: {return_a, return_b, return_right, return_chorus} <= {5'd28, 3'd5, 5'd30, 4'd2, 2'b01};
            18: {return_a, return_b, return_right, return_chorus} <= {5'd28, 3'd2, 5'd30, 4'd3, 2'b11};
            21: {return_a, return_b, return_right, return_chorus} <= {5'd29, 3'd5, 5'd31, 4'd2, 2'b00};
            22: {return_a, return_b, return_right, return_chorus} <= {5'd29, 3'd5, 5'd31, 4'd3, 2'b11};
            23: {return_a, return_b, return_right, return_chorus} <= {5'd28, 3'd1, 5'd31, 4'd4, 2'b00};
            31: {return_a, return_b, return_right, return_chorus} <= {5'd28, 3'd1, 5'd31, 4'd5, 2'b11};
            default: begin
                return_valid <= 1'b0;
                {return_a, return_b, return_right, return_chorus} <= {5'd28, 3'd1, 5'd31, 4'd5, 2'b00};
            end
        endcase
    end

    always_ff @(posedge clk) begin
        if (state != FRAME) begin
            pc <= '0;
            next_slot <= '0;
            effects_done <= 1'b0;
            op <= NOP;
        end else begin
            op <= microcode(pc);
            case (pc)
                DISPATCH: begin
                    effects_done <= 1'b1;
                    if (next_slot > 6'(last_voice_slot)) begin
                        if (chorus_done) pc <= TAIL;
                    end else if (voice_ready) begin
                        slot <= next_slot[4:0];
                        next_slot <= next_slot + 1'b1;
                        pc <= voice_sounding[next_slot[4:0]] ? VOICE : SILENT;
                    end
                end
                VOICE_END, SILENT_END: pc <= DISPATCH;
                TAIL_END: begin end
                default: pc <= pc + 1'b1;
            endcase
        end
    end

    function automatic logic [4:0] unit_of(input slot_t select, input logic [4:0] voice);
        return select[2] ? {3'b111, select[1:0]} : voice;
    endfunction

    logic response_highpass;
    ramp_result_t envelope;
    logic [15:0] lfsr, voice_gain, filter_gain;
    logic [3:0] dac_mask;
    logic [3:0] temp_read, temp_write;
    always_comb begin
        // Stage 0: RAM accesses. sum holds the result written here.
        a1_enable = op.a.access != OFF && !(op.a.when_more && slot == last_voice_slot);
        a1_write = op.a.access == WRITE;
        a1_address = {unit_of(op.a.slot, slot), op.a.word};
        if (op.a.returned) a1_address = op.a.access == WRITE ? {5'd31, 1'b0, return_right, 1'b1} : return_a;
        b1_enable = op.b.access != OFF && !(op.b.when_oversampling && !oversampling);
        b1_write = op.b.access == WRITE;
        b1_address = {unit_of(op.b.slot, slot), op.b.word};
        if (op.b.returned) b1_address = return_b;
        case (op.b.source)
            B_SUM: b1_wdata = sum[15:0];
            B_LEVEL: b1_wdata = {1'b0, envelope.level};
            B_LFSR: b1_wdata = lfsr;
            // The chorus phase goes to the fade gain of its half period.
            default: begin
                b1_wdata = {1'b0, sum[14:0]};
                b1_address[3:0] = sum[15] ^ op.b.word[0] ? 4'd9 : 4'd10;
            end
        endcase
        temp_read = op.temp;
        case (op.temp_by)
            T_FILTER: temp_read[0] = response_highpass;
            T_OVERSAMPLING: temp_read[0] = oversampling;
            T_RETURN: temp_read[0] = op.temp[1] ? return_chorus : return_right;
            default: begin end
        endcase
        temp_write = op.temp_by == T_RETURN ? temp_read : op.add.to;
    end

    // Stage 1 registers.
    op_t op1;
    logic [3:0] temp_read_1, temp_write_1;
    logic return_mute_1;
    logic tap_used;
    logic [3:0] tap_shift;
    logic signed [7:0] tap_sample;
    logic [11:0] coefficient;
    always_ff @(posedge clk) begin
        op1 <= state == FRAME ? op : NOP;
        temp_read_1 <= temp_read;
        temp_write_1 <= temp_write;
        return_mute_1 <= op.b.returned && !return_valid;
        {tap_used, tap_shift, tap_sample} <= taps[{slot, op.tap}];
        coefficient <= interpolation(op.tap, tap_phase[slot]);
    end

    // Values shared by the operand selections.
    logic signed [31:0] product_raw, product, product_before;
    logic signed [19:0] tap_value;    // the last delay memory word read
    logic round_before;
    wire signed [19:0] tap_half = tap_value >>> 1;
    logic half_enable, fade_active;
    logic [31:0] temp [0:15];
    wire [31:0] temp_data = temp[temp_read_1];
    logic [20:0] shifted;             // shifter output with a rounding bit
    ramp_step_t ramp;
    logic [15:0] adjust;
    logic [3:0] shift_2, shift_3, shift_4;

    // Dither and noise shaping of the DAC output.
    logic [3:0] noise_mask;
    logic [12:0] bias;
    always_comb begin
        if (|config_dac[5:4]) begin
            noise_mask = config_dac[3:2] == 1 ? 4'd3 : config_dac[3:2] == 2 ? 4'd7 : config_dac[3:2] == 3 ? 4'd15 : 4'd0;
            bias = config_dac[1:0] == 1 ? 13'd256 : config_dac[1:0] == 2 ? 13'd1024 : 13'd0;
            dac_mask = 4'd15;
        end else begin
            noise_mask = config_dac[3:2] == 2 ? 4'd1 : config_dac[3:2] == 3 ? 4'd3 : 4'd0;
            bias = config_dac[1:0] == 1 ? 13'd64 : config_dac[1:0] == 2 ? 13'd256 : 13'd0;
            dac_mask = 4'd3;
        end
        if (!config_dac[7]) dac_mask = '0;
        if (&config_dac[5:4]) bias[12] = 1'b1;
    end

    // Multiplier: a 32-bit value (20 bits outside the GP4 filter) times a
    // signed 8-bit gain. The operand and two product registers are the DSP
    // slice's own.
    logic signed [31:0] multiplicand, factor;
    logic signed [7:0] multiplier, gain;
    logic wide_2, wide_3, wide_4;
    logic signed [31:0] product_stage;
    wire wide_multiply = gp4 && op1.mul.filter;
    always_comb begin
        case (op1.mul.value)
            M_A: factor = a1_data;
            M_TEMP: factor = temp_data;
            M_TAP: factor = 32'(tap_value);
            M_SUM: factor = sum;
            default: factor = 32'({coefficient, 6'b0});
        endcase
        if (!wide_multiply) factor = 32'($signed(factor[19:0]));
        case (op1.mul.gain)
            G_HIGH: gain = b1_data[15:8];
            G_LOW: gain = b1_data[7:0];
            G_RESONANCE: gain = {1'b0, b1_data[14:8]};
            G_FILTER_HIGH: gain = filter_gain[15:8];
            G_FILTER_FINE: gain = {1'b0, filter_gain[7:1]};
            G_VOICE_HIGH: gain = voice_gain[15:8];
            G_VOICE_FINE: gain = {1'b0, voice_gain[7:1]};
            default: gain = tap_sample;
        endcase
        if (return_mute_1) gain = '0;
    end
    always_ff @(posedge clk) begin
        if (op1.mul.value != M_HOLD) multiplicand <= factor;
        multiplier <= return_hold && op1.mul.value == M_HOLD ? 8'b0 : gain;
        product_stage <= 32'(multiplicand * multiplier);
        product_raw <= product_stage;
        {wide_4, wide_3, wide_2} <= {wide_3, wide_2, wide_multiply};
        product_before <= product;
    end
    // The second product of a muted return has no RAM access of its own.
    logic return_hold;
    always_ff @(posedge clk)
        if (op1.mul.value != M_HOLD) return_hold <= return_mute_1;
    // Outside the GP4 filter a product keeps its sign and low 25 bits.
    assign product = wide_4 ? product_raw : {{7{product_raw[27]}}, product_raw[24:0]};

    // Shifter: tap differences, interpolation terms and envelope steps. Its
    // output has one bit below the adder's, for rounding.
    logic signed [20:0] shift_in;
    logic [3:0] shift_by;
    always_comb begin
        case (op1.shift)
            H_SAMPLE: {shift_in, shift_by} = {21'(tap_sample) <<< 11, tap_shift};
            H_PRODUCT: {shift_in, shift_by} = {{{2{product[25]}}, product[25:8], 1'b0}, shift_4};
            default: {shift_in, shift_by} = {ramp_source(ramp), 1'b0, ramp.shift};
        endcase
    end
    always_ff @(posedge clk) begin
        if (op1.shift != H_NONE)
            shifted <= op1.shift == H_SAMPLE && !tap_used ? '0 : 21'(shift_in >>> shift_by);
        {shift_4, shift_3, shift_2} <= {shift_3, shift_2, tap_shift};
    end

    // Adder: saturates to 20 bits, or wraps for the GP4 filter, envelopes and
    // address arithmetic.
    logic signed [31:0] left_value, right_value, add_left, add_right;
    logic round, carry_value, add_carry, add_active, add_clips, temp_enable_2, temp_enable_3;
    logic [3:0] temp_write_2, temp_write_3;
    always_comb begin
        case (op1.add.x)
            X_ZERO: left_value = '0;
            X_A: left_value = a1_data;
            X_B: left_value = 32'(b1_data);
            X_TEMP: left_value = temp_data;
            X_SUM: left_value = sum;
            X_TAP: left_value = 32'(tap_value);
            X_PRODUCT: left_value = product_before >>> 6;
            X_ENVELOPE: left_value = 32'(ramp.addend);
            default: left_value = 32'h4000;
        endcase
        round = 1'b0;
        case (op1.add.y)
            Y_TAP: right_value = 32'(tap_value);
            Y_NOT_HALF: right_value = half_enable ? ~32'(tap_half) : '1;
            Y_PRODUCT: {right_value, round} = {product >>> 6, product[5]};
            Y_NOT_PRODUCT: right_value = ~(product >>> 6);
            Y_FINE: {right_value, round} = {product >>> 13, product[12]};
            Y_SHIFTED: {right_value, round} = {32'($signed(shifted[20:1])), shifted[0]};
            Y_SUM: right_value = sum;
            Y_NOT_SUM: right_value = ~sum;
            Y_SUM_MASKED: right_value = 32'(sum[3:0] & dac_mask);
            Y_DITHER: right_value = {19'b0, bias[12:4], bias[3:0] | (lfsr[3:0] & noise_mask)};
            default: right_value = '0;
        endcase
        case (op1.add.carry)
            C_ROUND: carry_value = round;
            C_ROUND_BOTH: carry_value = round | round_before;
            C_ONE: carry_value = 1'b1;
            default: carry_value = 1'b0;
        endcase
    end
    wire [31:0] total = add_left + add_right + 32'(add_carry);
    wire overflow = add_left[19] == add_right[19] && total[19] != add_left[19];
    always_ff @(posedge clk) begin
        round_before <= product[5];
        add_active <= op1.add.x != X_NONE;
        {add_left, add_right, add_carry} <= {left_value, right_value, carry_value};
        add_clips <= op1.add.mode == CLIP || (op1.add.mode == FILTER && !gp4);
        {temp_enable_2, temp_write_2} <= {op1.add.x != X_NONE && op1.add.keep, temp_write_1};
        {temp_enable_3, temp_write_3} <= {temp_enable_2, temp_write_2};
        if (state == CLEAR) begin
            sum <= '0;
            {temp_enable_3, temp_write_3} <= {1'b1, clear_address[3:0]};
        end else if (add_active) begin
            if (!add_clips) sum <= total;
            else if (overflow) sum <= {{13{add_left[19]}}, {19{!add_left[19]}}};
            else sum <= 32'($signed(total[19:0]));
        end
        if (temp_enable_3) temp[temp_write_3] <= sum;
    end

    // Envelopes: the setting and level are read in turn, the shifter and the
    // adder advance the level, and the result is stored from sum.
    assign envelope = ramp_finish(ramp, sum[19:4], op.b.word[1:0] == 2'd2);
    always_ff @(posedge clk) begin
        case (op1.act)
            ACT_ADJUST: adjust <= b1_data;
            ACT_LEVEL: ramp <= ramp_start(adjust, b1_data[14:0], 1'b1, 1'b1, running, envelope_count);
            ACT_LEVEL_SILENT: ramp <= ramp_start(adjust, b1_data[14:0], 1'b0, 1'b0, running, envelope_count);
            ACT_LEVEL_FADE: ramp <= ramp_start(adjust, b1_data[14:0], fade_active, 1'b1, running, envelope_count);
            ACT_FADE: fade_active <= b1_data[5];
            ACT_FILTER: filter_gain <= b1_data;
            ACT_RESPONSE: response_highpass <= b1_data[1];
            ACT_HALF: half_enable <= |b1_data[5:4];
            default: begin end
        endcase
        // Words 9 and 10 are the two gain envelopes of a voice.
        if (op.b.access == WRITE && op.b.source == B_LEVEL && op.b.word[1:0] != 2'd3) voice_gain <= envelope.gain;
        if (op1.act == ACT_LFSR) lfsr <= lfsr_step(b1_data);
        else if (op1.act == ACT_LFSR_STEP) lfsr <= lfsr_step(lfsr);
    end

    // Delay memory: bank B holds the tap offsets. The address leaves two
    // clocks after the microinstruction and the word returns two later.
    logic [2:0] tap_pending;
    always_ff @(posedge clk) begin
        delay_write <= 1'b0;
        if (op1.delay != D_NONE) begin
            delay_write <= op1.delay == D_WRITE;
            delay_address <= b1_data[13:0] + envelope_count + 14'(op1.delay == D_READ_NEXT);
            delay_wdata <= pack_delay(a1_data[19:0]);
        end
        tap_pending <= {tap_pending[1:0], op1.delay == D_READ || op1.delay == D_READ_NEXT};
        if (tap_pending[2]) tap_value <= unpack_delay(delay_rdata);
    end

    // ---------------------------------------------------------- Frame control
    // The second sample of a frame leaves as long after its tick as the first,
    // which the microprogram computes.
    logic [11:0] second_due;
    always_ff @(posedge clk) second_due <= {second_due[10:0], sample_tick && half_frame};
    wire [17:0] dac_value = {sum[19:4], sum[3:2] & ~dac_mask[3:2]};
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= CLEAR;
            {running, half_frame, second_pending, pcm_valid} <= '0;
            {dac_left, dac_right, second_left, second_right} <= '0;
            {enable_mask, pending_mask, enable_changed, channel, config_dac, config_voice} <= '0;
            {write_latch, read_latch, diag_address, diag_byte, envelope_count} <= '0;
            {latch_a, latch_b} <= '0;
        end else begin
            if (pcm_valid && pcm_ready) pcm_valid <= 1'b0;
            if (sample_tick) half_frame <= !half_frame;
            if (second_due[11]) begin
                second_pending <= 1'b0;
                if (second_pending && (!pcm_valid || pcm_ready)) begin
                    dac_left <= second_left;
                    dac_right <= second_right;
                    pcm_valid <= 1'b1;
                end
            end
            case (op.act)
                ACT_DAC_LEFT: dac_left <= dac_value;
                ACT_DAC_RIGHT: begin
                    dac_right <= dac_value;
                    pcm_valid <= 1'b1;
                end
                ACT_SECOND_LEFT: second_left <= dac_value;
                ACT_SECOND_RIGHT: begin
                    second_right <= dac_value;
                    second_pending <= oversampling;
                end
                default: begin end
            endcase
            if (op1.act == ACT_COUNT)
                envelope_count <= (running ? envelope_count : b1_data[13:0]) - 1'b1;

            {latch_a, latch_b} <= '0;
            if (latch_a) read_latch <= a2_data[19:0];
            if (latch_b) read_latch <= {4'b0, b2_data};
            case (state)
                CLEAR: state <= IDLE;
                IDLE: if (frame_due) state <= FRAME;
                else if (queue_pop) begin
                    if (pop_address < 4) begin
                        case (pop_address[1:0])
                            0: pending_mask[27:24] <= pop_data[3:0];
                            1: pending_mask[23:16] <= pop_data;
                            2: pending_mask[15:8] <= pop_data;
                            3: pending_mask[7:0] <= pop_data;
                        endcase
                        enable_changed <= 1'b1;
                    end else if (host_a) begin
                        case (pop_address[1:0])
                            1: write_latch[19:16] <= pop_data[3:0];
                            2: write_latch[15:8] <= pop_data;
                            3: write_latch[7:0] <= pop_data;
                            default: begin end
                        endcase
                    end else if (host_b) begin
                        if (pop_address[0]) write_latch[7:0] <= pop_data;
                        else write_latch[15:8] <= pop_data;
                    end else case (pop_address)
                        6'h21: diag_address[23:16] <= pop_data;
                        6'h22: diag_address[15:8] <= pop_data;
                        6'h23: begin
                            diag_address[7:0] <= pop_data;
                            state <= DIAGNOSTIC;
                        end
                        6'h3c: config_dac <= pop_data;
                        6'h3d: config_voice <= pop_data;
                        6'h3e: channel <= pop_data[4:0];
                        default: begin end
                    endcase
                end else if (read_accept) begin
                    if (reg_address < 4 && enable_changed) begin
                        enable_mask <= pending_mask;
                        enable_changed <= 1'b0;
                    end
                    latch_a <= host_a && reg_address[1:0] == 1;
                    latch_b <= host_b && !reg_address[0];
                end
                DIAGNOSTIC: if (diag_requested && wave_done) begin
                    diag_byte <= wave_byte;
                    state <= IDLE;
                end
                FRAME: if (pc == TAIL_END) begin
                    running <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule

// A true dual-port state RAM. Read data arrives one clock after the address.
// Port 1 keeps its read data while it is not enabled.
module sc55_gp_ram #(
    parameter int WIDTH = 16,
    parameter int ADDRESS_BITS = 9
) (
    input  wire  clk,
    input  wire  enable_1, write_1, write_2,
    input  wire  [ADDRESS_BITS-1:0] address_1, address_2,
    input  wire  [WIDTH-1:0] wdata_1, wdata_2,
    output logic [WIDTH-1:0] rdata_1, rdata_2
);
    (* ram_style = "block" *) logic [WIDTH-1:0] memory [0:2**ADDRESS_BITS-1];
    always @(posedge clk) if (enable_1) begin
        if (write_1) memory[address_1] <= wdata_1;
        else rdata_1 <= memory[address_1];
    end
    always @(posedge clk) begin
        if (write_2) memory[address_2] <= wdata_2;
        else rdata_2 <= memory[address_2];
    end
endmodule
