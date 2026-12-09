// Roland TC24SC201AF (GP). A frame consists of the DAC, effects and voice
// phases. The voice engine fetches the packed wave data over one ROM port.
// Each phase spreads its arithmetic over several fabric clocks. Every
// multiplier product and every pair of saturating additions is registered,
// and a step reads only state that the phase's earlier steps left unchanged.
module sc55_gp (
    input  wire        clk, reset, sample_tick, gp4,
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
    output wire        wave_valid,
    output wire [21:0] wave_address,
    input  wire        wave_ready,
    input  wire [7:0]  wave_data,
    output logic       pcm_valid,
    input  wire        pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right,
    output logic signed [17:0] dac_left, dac_right
);
    import sc55_gp_math::*;

    typedef enum logic [3:0] {CLEAR_DELAY, IDLE, DIAGNOSTIC, FRAME_HEAD,
                              EFFECT_ADDRESS, EFFECT_RUN, VOICE_ADDRESS,
                              VOICE_FETCH, VOICE_DECODE, VOICE_FILTER, VOICE_MIX} state_t;
    // state and step enable most GP registers. Replicate them so their nets
    // stay short.
    (* max_fanout = 64 *) state_t state;
    (* max_fanout = 64 *) logic [2:0] step;
    // The H8 register decode (bank_a and bank_b below) reaches only voice_a
    // words 0-5 and voice_b words 0-11, and the DSP phases use no others.
    logic [19:0] voice_a [0:31][0:5];
    logic [15:0] voice_b [0:31][0:11];
    // GP4 keeps the filter band and low-pass state beyond 20 bits. These are
    // bits 31:20 of voice_a words 1 and 3.
    logic [11:0] filter_high [0:31][0:1];
    logic [15:0] delay_ram [0:16383];
    logic [13:0] clear_address, envelope_count;
    logic [27:0] enable_mask, pending_mask;
    logic enable_changed;
    logic [4:0] channel, irq_channel, effect_slot, slot;
    logic [7:0] config_dac, config_voice;
    // write_latch and the H8 write data drive every voice word. Replicate
    // them so their nets stay short.
    (* max_fanout = 64 *) logic [19:0] write_latch;
    logic [19:0] read_latch;
    logic [23:0] diag_address;
    logic [7:0] diag_byte;
    logic running, half_frame, second_pending;
    logic signed [17:0] second_left, second_right;
    logic [19:0] accum_left, accum_right, send_reverb, send_chorus;
    logic [19:0] dac_sum_left, dac_sum_right;
    // Effect returns for the mix, the products scaled by 1/32. The mix adds
    // them halved, which reads bits 20:0.
    logic signed [20:0] effect_left [0:5], effect_right [0:5];

    logic [13:0] tap_address_a, tap_address_b;
    logic [15:0] tap_read_a, tap_read_b, tap_a, tap_b;
    logic delay_write_a, delay_write_b;
    logic [13:0] delay_address_a, delay_address_b;
    logic [15:0] delay_word_a, delay_word_b;
    logic store_a, store_b, stored_a, stored_b;
    logic [13:0] store_address_a, store_address_b, stored_address_a, stored_address_b;
    logic [19:0] store_value_a, store_value_b;
    logic [15:0] stored_word_a, stored_word_b;
    // Effect step registers: products, the intermediate node, the chorus
    // fade envelope and the chorus oscillator advance. A gp_multiply product
    // has 26 significant bits.
    logic signed [25:0] effect_product [0:3];
    logic [19:0] op_value [0:3];
    logic [7:0] op_weight [0:3];
    logic [3:0] op_delayed;
    logic [19:0] effect_node;
    ramp_step_t fade_step;
    logic [14:0] fade_level;
    logic [20:0] chorus_step;
    logic [16:0] chorus_sum;

    // Voice operands, latched from the slot's registers in the first step.
    logic voice_previous_key, voice_next_key;
    logic [15:0] voice_control, voice_phase;
    logic [19:0] voice_start, voice_stop, voice_loop, voice_history;
    logic [31:0] voice_band, voice_low;
    logic [15:0] voice_pan, voice_sends, voice_filter;
    logic [14:0] voice_response;
    logic [15:0] voice_adjust [0:2];
    logic [14:0] voice_level [0:2];
    logic [13:0] phase_low;
    logic [20:0] walk [0:4];
    logic [2:0] walk_count;
    logic [21:0] exponent_address;
    // 4.6 Kib of interpolation coefficients fit in LUTs. Left to inference,
    // Vivado places three replicated copies in 18 Kib block RAMs.
    (* rom_style = "distributed" *) logic [11:0] coefficient [0:2];
    logic [3:0] tap_shift [0:3];
    // The sums add these terms halved, which reads bits 20:0.
    logic signed [20:0] difference [0:3], scaled [0:2];
    logic [19:0] history_sum, interpolation_sum;
    int filter_product [0:2];
    logic [31:0] filter_lowpass, filter_feedback, filter_highpass;
    ramp_step_t lane_step [0:2];
    // Envelope lanes 0 and 1 give the voice gains. Lane 2, the filter
    // envelope, gives only a level.
    ramp_t lane [0:1];
    logic [14:0] filter_level;
    logic signed [25:0] mix_product [0:3];
    logic [19:0] mix_gain, mix_sample, mix_left, mix_right, mix_wet0, mix_wet1;

    logic [2:0] fetch_index;
    logic signed [7:0] samples [0:3];
    logic [3:0] old_shift, new_shift;
    logic exponent_high, next_exponent, voice_active, voice_key, voice_edge;
    logic [2:0] whole_steps;
    logic [19:0] filtered;

    wire frame_due = sample_tick && !half_frame && (!pcm_valid || pcm_ready);
    assign frame_missed = !reset && sample_tick && !half_frame && state != CLEAR_DELAY &&
                          !(state == IDLE && frame_due);
    wire diagnostic_write = reg_valid && reg_write && reg_address == 6'h23;
    wire [21:0] diag_location = wave_location(diag_address, config_voice[5], gp4);
    // Tap k of the voice reads the wave at the address k steps from its start.
    wire [21:0] tap_location = wave_location({voice_control[11:8], walk[fetch_index - 1'b1][19:0]},
                                             config_voice[5], gp4);
    wire [21:0] current_location = state == DIAGNOSTIC ? diag_location :
                                   fetch_index == 0 ? exponent_address : tap_location;
    wire wave_selected = current_location != 22'h3fffff;
    assign wave_valid = (state == VOICE_FETCH || state == DIAGNOSTIC) && wave_selected;
    assign wave_address = current_location;
    wire wave_done = !wave_selected || wave_ready;
    wire [7:0] wave_byte = wave_selected ? wave_data : 8'b0;
    assign reg_ready = (state == IDLE && !frame_due && !diagnostic_write) ||
                       (state == DIAGNOSTIC && wave_done);
    assign oversampling = config_dac[6];
    assign last_voice_slot = config_voice[4:0];
    assign pcm_left = dac_word(dac_left);
    assign pcm_right = dac_word(dac_right);

    function automatic logic bank_a(input logic [5:0] address);
        return (address >= 6'h04 && address < 6'h10) || (address >= 6'h24 && address < 6'h30);
    endfunction

    function automatic logic bank_b(input logic [5:0] address);
        return (address >= 6'h10 && address < 6'h20) || (address >= 6'h30 && address < 6'h38);
    endfunction

    function automatic logic [13:0] delay_address(input int bank, index);
        return voice_b[bank][index][13:0] + envelope_count;
    endfunction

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

    // Two independent reads feed the effects arithmetic on the next clock.
    // Each phase names physical delay taps through the GP's programmable RAM.
    always_comb begin
        tap_address_a = 0;
        tap_address_b = 0;
        case (effect_slot)
            1, 2: tap_address_a = delay_address(28, int'(effect_slot));
            3: begin tap_address_a = delay_address(28, 3); tap_address_b = delay_address(28, 5); end
            4: begin tap_address_a = delay_address(28, 4); tap_address_b = delay_address(29, 1); end
            5: tap_address_a = delay_address(29, 0);
            6: tap_address_a = delay_address(29, 8);
            8: tap_address_a = delay_address(28, 9);
            9: tap_address_a = delay_address(29, 5);
            10: tap_address_a = delay_address(28, 8);
            11: tap_address_a = delay_address(29, 4);
            12: tap_address_a = delay_address(28, 6);
            13: begin tap_address_a = delay_address(28, 10); tap_address_b = delay_address(29, 2); end
            14: begin tap_address_a = delay_address(29, 6); tap_address_b = delay_address(28, 7); end
            15: begin tap_address_a = delay_address(28, 11); tap_address_b = delay_address(29, 3); end
            16: tap_address_a = delay_address(29, 7);
            17: tap_address_a = delay_address(29, 10) + 1'b1;
            18: tap_address_a = delay_address(29, 11) + 1'b1;
            19: tap_address_a = delay_address(29, 10);
            20: tap_address_a = delay_address(29, 11);
            default: begin end
        endcase
    end

    function automatic logic [19:0] allpass_node(input int source,
                                                    input logic [15:0] delay_word,
                                                    input logic include_half);
        return add_clip(source, (include_half ? unpack_delay(delay_word, 1'b1) : 0) ^ 'hfffff, 1'b1);
    endfunction

    // Sum of two products scaled by 1/32 and halved with rounding.
    function automatic logic [19:0] blend(input int first, second);
        int m1, m2;
        m1 = first >>> 5;
        m2 = second >>> 5;
        return add_clip(m1 >>> 1, m2 >>> 1, 1'(m1 | m2));
    endfunction

    // The delay writes of an effect phase. Its first step registers them,
    // before the phase updates any register, and the second step performs
    // them. The second write wins when the programmed tap addresses alias.
    always_comb begin
        {store_a, store_address_a, store_value_a} = {1'b0, 14'b0, 20'b0};
        {store_b, store_address_b, store_value_b} = {1'b0, 14'b0, 20'b0};
        case (effect_slot)
            5: {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 0), voice_a[29][4]};
            6: begin
                {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 1), voice_a[29][5]};
                {store_b, store_address_b, store_value_b} = {1'b1, delay_address(28, 2), voice_a[28][0]};
            end
            7: {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 3), voice_a[28][1]};
            10: {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 4), voice_a[28][3]};
            11: begin
                {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 5), voice_a[28][2]};
                {store_b, store_address_b, store_value_b} = {1'b1, delay_address(29, 0), voice_a[28][5]};
            end
            16: begin
                {store_a, store_address_a, store_value_a} = {1'b1, delay_address(29, 1), voice_a[28][4]};
                {store_b, store_address_b, store_value_b} = {1'b1, delay_address(28, 8), voice_a[28][1]};
            end
            17: {store_a, store_address_a, store_value_a} = {1'b1, delay_address(28, 9), voice_a[29][5]};
            19: {store_a, store_address_a, store_value_a} = {1'b1, delay_address(29, 4), voice_a[29][4]};
            20: begin
                {store_a, store_address_a, store_value_a} = {1'b1, delay_address(29, 5), voice_a[28][0]};
                {store_b, store_address_b, store_value_b} = {1'b1, delay_address(29, 9), voice_a[29][1]};
            end
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin
        if (state == EFFECT_RUN && step == 0) begin
            stored_a <= store_a && !(store_b && store_address_a == store_address_b);
            stored_b <= store_b;
        end else {stored_a, stored_b} <= '0;
        {stored_address_a, stored_word_a} <= {store_address_a, pack_delay(store_value_a)};
        {stored_address_b, stored_word_b} <= {store_address_b, pack_delay(store_value_b)};
    end

    // Each delay port performs at most one access on a clock.
    always_comb begin
        {delay_write_a, delay_address_a, delay_word_a} = {1'b0, tap_address_a, 16'b0};
        {delay_write_b, delay_address_b, delay_word_b} = {1'b0, tap_address_b, 16'b0};
        if (state == CLEAR_DELAY)
            {delay_write_a, delay_address_a} = {1'b1, clear_address};
        else begin
            if (stored_a) {delay_write_a, delay_address_a, delay_word_a} = {1'b1, stored_address_a, stored_word_a};
            if (stored_b) {delay_write_b, delay_address_b, delay_word_b} = {1'b1, stored_address_b, stored_word_b};
        end
    end

    // One process per port, as in the Xilinx true dual-port RAM template. The
    // ports never write the same address on one clock, so their order is moot.
    // A read takes the two EFFECT_ADDRESS clocks, and tap_a and tap_b map to
    // the block RAM output registers.
    always @(posedge clk) begin
        if (delay_write_a) delay_ram[delay_address_a] <= delay_word_a;
        else if (state == EFFECT_ADDRESS) tap_read_a <= delay_ram[delay_address_a];
        if (state == EFFECT_ADDRESS && step == 1) tap_a <= tap_read_a;
    end

    always @(posedge clk) begin
        if (delay_write_b) delay_ram[delay_address_b] <= delay_word_b;
        else if (state == EFFECT_ADDRESS) tap_read_b <= delay_ram[delay_address_b];
        if (state == EFFECT_ADDRESS && step == 1) tap_b <= tap_read_b;
    end

    // Second EFFECT_ADDRESS clock: the multiplier operands of the phase,
    // selected while the delay memory read completes. A product of the delay
    // tap uses the tap value at effect step 0.
    task automatic effect_operands;
        logic [15:0] weights, gain;
        logic [19:0] value;
        op_delayed <= '0;
        for (int i = 0; i < 4; ++i) begin
            op_value[i] <= '0;
            op_weight[i] <= '0;
        end
        case (effect_slot)
            0: begin
                {op_value[0], op_weight[0]} <= {voice_a[29][1], voice_b[31][1][15:8]};
                {op_value[1], op_weight[1]} <= {send_chorus, voice_b[31][1][7:0]};
                {op_value[2], op_weight[2]} <= {voice_a[29][0], voice_b[30][1][15:8]};
                {op_value[3], op_weight[3]} <= {send_reverb, voice_b[30][1][7:0]};
                fade_step <= ramp_start(1, voice_b[30][0], voice_b[30][9], voice_b[31][7][5],
                                        running, envelope_count);
            end
            1: {op_value[0], op_weight[0]} <= {voice_a[29][0], voice_b[30][4][15:8]};
            5, 6: begin
                weights = voice_b[30][effect_slot == 5 ? 7 : 8];
                {op_value[0], op_weight[0]} <= {voice_a[29][effect_slot == 5 ? 2 : 3], weights[15:8]};
                op_weight[1] <= weights[7:0];
                op_delayed[1] <= 1'b1;
            end
            7: begin
                {op_value[0], op_weight[0]} <= {voice_a[29][2], voice_b[30][9][15:8]};
                {op_value[1], op_weight[1]} <= {voice_a[29][3], voice_b[30][9][15:8]};
            end
            8, 9: {op_value[0], op_weight[0]} <= {voice_a[28][effect_slot == 8 ? 2 : 4], voice_b[30][6][15:8]};
            10, 11: {op_value[0], op_weight[0]} <= {effect_slot == 10 ? voice_a[28][1] : voice_a[29][4],
                                                    voice_b[30][6][15:8]};
            17, 18, 21, 22, 23, 24: begin
                case (effect_slot)
                    17: begin value = voice_a[28][5]; gain = voice_b[30][2]; end
                    18: begin value = voice_a[28][2]; gain = voice_b[30][3]; end
                    21: begin value = voice_a[29][5]; gain = voice_b[31][2]; end
                    22: begin value = voice_a[29][5]; gain = voice_b[31][3]; end
                    23: begin value = voice_a[28][1]; gain = voice_b[31][4]; end
                    default: begin value = voice_a[28][1]; gain = voice_b[31][5]; end
                endcase
                {op_value[0], op_weight[0]} <= {value, gain[15:8]};
                {op_value[1], op_weight[1]} <= {value, gain[7:0]};
                if (effect_slot == 24) begin
                    chorus_step <= wave_step(voice_a[31][4], voice_a[31][0], voice_a[31][2],
                                             voice_b[31][7][6], voice_b[31][7][7], voice_b[31][8][15]);
                    chorus_sum <= 17'(voice_b[31][8][13:0]) + 17'(voice_b[voice_b[31][7][4:0]][0]);
                end
            end
            19, 20: begin
                weights = voice_b[31][effect_slot == 19 ? 9 : 10];
                op_weight[0] <= weights[15:8];
                op_delayed[0] <= 1'b1;
                {op_value[1], op_weight[1]} <= {effect_slot == 19 ? voice_a[29][5] : voice_a[28][1], weights[15:8]};
            end
            default: begin end
        endcase
    endtask

    // Effect step 0: the products of the selected operands.
    task automatic effect_multiply;
        int delayed;
        delayed = unpack_delay(tap_a);
        for (int i = 0; i < 4; ++i)
            effect_product[i] <= 26'(gp_multiply(op_delayed[i] ? delayed : int'(op_value[i]), int'(op_weight[i])));
    endtask

    // Effect step 1: the intermediate node of the phase.
    task automatic effect_sum;
        int delayed;
        delayed = unpack_delay(tap_a);
        case (effect_slot)
            0: fade_step <= ramp_level(fade_step);
            1: effect_node <= allpass_node(int'(effect_product[0]) >>> 6, tap_a, |voice_b[30][4][5:4]);
            2: effect_node <= allpass_node(int'(voice_a[29][5]), tap_a, |voice_b[30][4][5:4]);
            3: effect_node <= allpass_node(int'(voice_a[28][0]), tap_a, |voice_b[30][4][5:4]);
            4: effect_node <= allpass_node(int'(voice_a[28][1]), tap_a, |voice_b[30][5][5:4]);
            8, 9: effect_node <= add_scaled(int'(voice_a[28][effect_slot == 8 ? 3 : 5]), int'(effect_product[0]), 6);
            10, 11: effect_node <= add_scaled(delayed, int'(effect_product[0]), 6);
            14, 16: effect_node <= add_clip(delayed, int'(voice_a[28][2]));
            19, 20: effect_node <= add_clip(delayed, ((int'(effect_product[0]) >>> 5) >>> 1) ^ 'hfffff, 1'b1);
            24: effect_node <= running && chorus_sum[16:14] != 0 && voice_b[31][7][5] ?
                               chorus_step[19:0] : voice_a[31][4];
            default: begin end
        endcase
    endtask

    // Effect step 2: products of the node.
    task automatic effect_node_multiply;
        case (effect_slot)
            0: fade_level <= ramp_finish(fade_step, 1'b1).level;
            1, 2, 3, 4: effect_product[1] <= 26'(gp_multiply(int'(effect_node),
                                                             int'(voice_b[30][effect_slot == 4 ? 5 : 4][7:0])));
            8, 9, 10, 11: effect_product[1] <= 26'(gp_multiply(int'(effect_node), int'(voice_b[30][6][7:0])));
            default: begin end
        endcase
    endtask

    task automatic effect_output(input int index);
        effect_left[index] <= 21'(int'(effect_product[0]) >>> 5);
        effect_right[index] <= 21'(int'(effect_product[1]) >>> 5);
    endtask

    // Effect step 3: register updates of the phase.
    task automatic effect_commit;
        int delayed, chorus_phase;
        logic [19:0] allpass_out;
        delayed = unpack_delay(tap_a);
        allpass_out = add_scaled(delayed, int'(effect_product[1]), 6);
        case (effect_slot)
            0: begin
                chorus_phase = int'(voice_b[31][8]);
                if (chorus_phase[15]) voice_b[31][9] <= 16'(chorus_phase & 'h7fff);
                else voice_b[31][10] <= 16'(chorus_phase & 'h7fff);
                chorus_phase = 'h4000 - chorus_phase;
                if (chorus_phase[15]) voice_b[31][10] <= 16'(chorus_phase & 'h7fff);
                else voice_b[31][9] <= 16'(chorus_phase & 'h7fff);
                voice_a[29][1] <= blend(int'(effect_product[0]), int'(effect_product[1]));
                voice_b[30][9] <= 16'(fade_level);
                voice_a[29][0] <= blend(int'(effect_product[2]), int'(effect_product[3]));
            end
            1: begin voice_a[29][4] <= effect_node; voice_a[29][5] <= allpass_out; end
            2: begin voice_a[29][5] <= effect_node; voice_a[28][0] <= allpass_out; end
            3: begin
                voice_a[28][0] <= effect_node;
                voice_a[28][1] <= allpass_out;
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            4: begin
                voice_a[28][1] <= effect_node;
                voice_a[28][3] <= allpass_out;
                voice_a[28][4] <= 20'(unpack_delay(tap_b));
            end
            5: voice_a[29][2] <= blend(int'(effect_product[0]), int'(effect_product[1]));
            6: voice_a[29][3] <= blend(int'(effect_product[0]), int'(effect_product[1]));
            7: begin
                voice_a[28][3] <= add_scaled(int'(voice_a[28][3]), int'(effect_product[0]), 6);
                voice_a[28][5] <= add_scaled(int'(voice_a[28][3]), int'(effect_product[1]), 6);
            end
            8: begin
                voice_a[28][3] <= effect_node;
                voice_a[28][2] <= add_scaled(int'(voice_a[28][2]), int'(effect_product[1]), 6);
                voice_a[28][1] <= 20'(delayed);
            end
            9: begin
                voice_a[28][5] <= effect_node;
                voice_a[28][4] <= add_scaled(int'(voice_a[28][4]), int'(effect_product[1]), 6);
                voice_a[29][4] <= 20'(delayed);
            end
            10: begin
                voice_a[28][1] <= effect_node;
                voice_a[29][5] <= add_scaled(int'(voice_a[28][1]), int'(effect_product[1]), 6);
            end
            11: begin
                voice_a[29][4] <= effect_node;
                voice_a[28][0] <= add_scaled(int'(voice_a[29][4]), int'(effect_product[1]), 6);
            end
            12: voice_a[28][5] <= 20'(delayed);
            13: begin
                voice_a[28][5] <= add_clip(int'(voice_a[28][5]), delayed);
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            14: begin
                voice_a[28][5] <= add_clip(int'(effect_node), int'(voice_a[28][5]));
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            15: begin
                voice_a[28][2] <= add_clip(int'(voice_a[28][2]), delayed);
                voice_a[28][3] <= 20'(unpack_delay(tap_b));
            end
            16: voice_a[28][2] <= add_clip(int'(effect_node), int'(voice_a[28][3]));
            17: begin effect_output(0); voice_a[29][5] <= 20'(delayed); end
            18: begin effect_output(1); voice_a[28][1] <= 20'(delayed); end
            19: voice_a[29][5] <= add_scaled(int'(effect_node), int'(effect_product[1]) >>> 5, 1);
            20: voice_a[28][1] <= add_scaled(int'(effect_node), int'(effect_product[1]) >>> 5, 1);
            21: effect_output(2);
            22: effect_output(3);
            23: effect_output(4);
            24: begin
                effect_output(5);
                if (running) begin
                    voice_b[31][8][13:0] <= chorus_sum[13:0];
                    if (chorus_sum[16:14] != 0) begin
                        voice_b[31][8][15] <= chorus_step[20];
                        if (voice_b[31][7][5]) voice_a[31][4] <= chorus_step[19:0];
                    end
                end
                voice_b[29][10] <= 16'(voice_a[31][0] - (effect_node - voice_a[31][2]));
                voice_b[29][11] <= effect_node[15:0];
                voice_a[31][1] <= 0;
                voice_a[31][3] <= 0;
                send_reverb <= 0;
                send_chorus <= 0;
            end
            default: begin end
        endcase
    endtask

    // Voice step 0: latch the slot's registers.
    task automatic latch_voice;
        voice_previous_key <= voice_b[slot][7][5];
        voice_next_key <= slot < 28 && enable_mask[slot] && pending_mask[slot];
        voice_control <= voice_b[slot][7];
        voice_phase <= voice_b[slot][8];
        voice_start <= voice_a[slot][4];
        voice_stop <= voice_a[slot][0];
        voice_loop <= voice_a[slot][2];
        voice_history <= voice_a[slot][5];
        voice_band <= {filter_high[slot][0], voice_a[slot][1]};
        voice_low <= {filter_high[slot][1], voice_a[slot][3]};
        voice_pan <= voice_b[slot][1];
        voice_sends <= voice_b[slot][2];
        voice_response <= voice_b[slot][6][14:0];
        voice_filter <= voice_b[slot][11];
        for (int i = 0; i < 3; ++i) begin
            voice_adjust[i] <= voice_b[slot][3 + i];
            voice_level[i] <= voice_b[slot][9 + i][14:0];
        end
    endtask

    // Voice step 1: the exponent fetch, pitch phase and envelope operands.
    task automatic prepare_voice;
        logic key, previous_key, active, key_on, backwards, alternate, reverse;
        logic [19:0] exponent_position, packed_address;
        logic [3:0] bank;
        logic [16:0] phase_sum;
        logic end_group, bit_four, add_exponent, subtract_exponent;
        logic [20:0] edge_test;
        previous_key = voice_previous_key;
        key = voice_next_key;
        active = previous_key && key;
        key_on = key && !previous_key;
        backwards = voice_phase[15];
        alternate = voice_control[6];
        reverse = voice_control[7];
        bank = voice_control[11:8];
        exponent_position = backwards ? voice_loop : voice_stop;
        end_group = exponent_position[19:4] == voice_start[19:4];
        edge_test = key_on ? 21'(exponent_position) + 21'(voice_loop) :
                    21'(voice_start) + 21'(20'(-voice_loop));
        voice_edge <= edge_test[20] ^ reverse;
        exponent_position = !alternate && end_group ? voice_loop : voice_start;
        bit_four = exponent_position[4];
        packed_address = exponent_position >> 5;
        add_exponent = (bit_four ^ reverse) && active &&
                       (alternate ? backwards ^ !end_group : !end_group);
        subtract_exponent = alternate && !(backwards ^ !end_group) && active && !(bit_four ^ reverse);
        if (add_exponent != subtract_exponent)
            packed_address = (add_exponent ^ reverse) ? packed_address + 1'b1 : packed_address - 1'b1;
        exponent_address <= wave_location({bank, packed_address}, config_voice[5], gp4);
        exponent_high <= bit_four ^ ((alternate || !end_group) && previous_key);
        old_shift <= voice_control[15:12];

        phase_sum = {3'b0, voice_phase[13:0]} + 17'(voice_b[voice_control[4:0]][0]);
        for (int tap = 0; tap < 3; ++tap)
            coefficient[tap] <= INTERPOLATION[tap][voice_phase[13:7]];
        whole_steps <= phase_sum[16:14];
        phase_low <= phase_sum[13:0];
        walk[0] <= {backwards, voice_start};
        walk_count <= 0;
        voice_active <= active;
        voice_key <= key;
        fetch_index <= 0;
        for (int i = 0; i < 3; ++i)
            lane_step[i] <= ramp_start(i, voice_adjust[i], 16'(voice_level[i]), active, running, envelope_count);
    endtask

    // During the fetch, one wave step per clock yields the next tap address.
    task automatic walk_voice;
        if (walk_count != 4) begin
            walk[walk_count + 1'b1] <= wave_step(walk[walk_count][19:0], voice_stop, voice_loop,
                                                voice_control[6], voice_control[7], walk[walk_count][20]);
            walk_count <= walk_count + 1'b1;
        end
    endtask

    // Decode step 0: the next playback position and the tap exponent shifts.
    task automatic advance_voice;
        logic [2:0] last, turn;
        logic [19:0] next_address;
        logic next_direction, next_group;
        last = whole_steps > 4 ? 3'd4 : whole_steps;
        turn = whole_steps > 3 ? 3'd3 : whole_steps;
        next_address = whole_steps == 0 ? voice_start : walk[last][19:0];
        next_group = whole_steps != 0 && voice_start[19:4] != walk[last][19:4];
        next_direction = whole_steps == 0 ? voice_phase[15] : walk[turn][20];
        if (running) begin
            voice_b[slot][8][13:0] <= phase_low;
            voice_b[slot][8][15] <= next_direction;
            if (voice_active) voice_a[slot][4] <= next_address;
        end
        next_exponent <= next_group || (voice_key && !voice_previous_key);
        for (int tap = 0; tap < 4; ++tap)
            tap_shift[tap] <= 4'(10 - (voice_start[19:4] == walk[tap][19:4] ? int'(old_shift) : int'(new_shift)));
    endtask

    // Decode step 1: tap differences and interpolation terms. The filter's
    // feedback path depends only on its state and starts here as well.
    task automatic decode_terms;
        int term, coarse, fine, resonance;
        for (int tap = 0; tap < 4; ++tap) begin
            difference[tap] <= 21'((32'($signed(samples[tap])) <<< 11) >>> tap_shift[tap]);
            if (tap < 3) begin
                term = gp_multiply(int'(coefficient[tap]) << 6, 32'($signed(samples[tap]))) >>> 8;
                scaled[tap] <= 21'((term <<< 1) >>> tap_shift[tap]);
            end
        end
        coarse = int'(voice_filter[15:8]);
        fine = int'(voice_filter[7:1]);
        resonance = int'(voice_response[14:8]);
        if (gp4) begin
            filter_product[0] <= int'(voice_band) * int'($signed(voice_filter[15:8]));
            filter_product[1] <= int'(voice_band) * fine;
            filter_product[2] <= int'(voice_band) * resonance;
        end else begin
            filter_product[0] <= gp_multiply(int'(voice_band[19:0]), coarse);
            filter_product[1] <= gp_multiply(int'(voice_band[19:0]), fine);
            filter_product[2] <= gp_multiply(int'(voice_band[19:0]), resonance);
        end
    endtask

    // Decode steps 2 and 3: two taps of the history and interpolation sums.
    task automatic decode_sum(input int first);
        logic [19:0] history, sum;
        history = first == 0 ? voice_history : history_sum;
        sum = first == 0 ? voice_history : interpolation_sum;
        for (int tap = first; tap < first + 2; ++tap) begin
            if (int'(whole_steps) > tap) history = add_scaled(int'(history), int'(difference[tap]), 1);
            if (tap < 3) sum = add_scaled(int'(sum), int'(scaled[tap]), 1);
        end
        history_sum <= history;
        interpolation_sum <= sum;
    endtask

    // Filter step 2: the band state from the high-pass products.
    function automatic logic [31:0] filter_band();
        logic [19:0] band;
        if (gp4) return voice_band + 32'(gp4_round(filter_product[0], 6) + gp4_round(filter_product[1], 13));
        band = add_scaled(int'(voice_band[19:0]), filter_product[0], 6);
        return {12'b0, add_scaled(int'(band), filter_product[1], 13)};
    endfunction

    function automatic logic [19:0] voice_gain(input int coarse, fine);
        return add_clip(coarse >>> 6, fine >>> 13, 1'((coarse >>> 5) | (fine >>> 12)));
    endfunction

    wire last_slot = slot == config_voice[4:0];

    // Mix step 4: products of the voice sample and the next slot's effect
    // returns, added before the voice's own contribution.
    task automatic mix_multiply;
        logic [19:0] left, right, wet0, wet1;
        logic [15:0] pan, sends;
        logic [4:0] next_slot;
        pan = voice_active ? voice_pan : 16'b0;
        sends = voice_active ? voice_sends : 16'b0;
        mix_product[0] <= 26'(gp_multiply(int'(mix_sample), int'(pan[15:8])));
        mix_product[1] <= 26'(gp_multiply(int'(mix_sample), int'(pan[7:0])));
        mix_product[2] <= 26'(gp_multiply(int'(mix_sample), int'(sends[15:8])));
        mix_product[3] <= 26'(gp_multiply(int'(mix_sample), int'(sends[7:0])));
        left = voice_a[31][1];
        right = voice_a[31][3];
        wet0 = send_reverb;
        wet1 = send_chorus;
        next_slot = last_slot ? 5'd31 : slot + 1'b1;
        case (next_slot)
            17: begin left = add_scaled(int'(left), int'(effect_left[0]), 1); wet1 = add_scaled(int'(wet1), int'(effect_right[0]), 1); end
            18: begin right = add_scaled(int'(right), int'(effect_left[1]), 1); wet1 = add_scaled(int'(wet1), int'(effect_right[1]), 1); end
            21: begin left = add_scaled(int'(left), int'(effect_left[2]), 1); wet0 = add_scaled(int'(wet0), int'(effect_right[2]), 1); end
            22: begin right = add_scaled(int'(right), int'(effect_left[3]), 1); wet1 = add_scaled(int'(wet1), int'(effect_right[3]), 1); end
            23: begin left = add_scaled(int'(left), int'(effect_left[4]), 1); wet0 = add_scaled(int'(wet0), int'(effect_right[4]), 1); end
            31: begin right = add_scaled(int'(right), int'(effect_left[5]), 1); wet1 = add_scaled(int'(wet1), int'(effect_right[5]), 1); end
            default: begin end
        endcase
        mix_left <= left;
        mix_right <= right;
        mix_wet0 <= wet0;
        mix_wet1 <= wet1;
    endtask

    // Mix step 5: the voice's register updates and mix contribution.
    task automatic mix_commit;
        logic [19:0] left, right;
        if (voice_active && voice_response[0] && !voice_b[slot][8][14] && !irq && voice_edge) begin
            if (running) voice_b[slot][8][14] <= 1'b1;
            irq_channel <= slot;
            irq <= 1'b1;
        end
        voice_b[slot][9] <= voice_active ? 16'(lane[0].level) : 16'b0;
        voice_b[slot][10] <= voice_active ? 16'(lane[1].level) : 16'b0;
        voice_b[slot][11] <= 16'(filter_level);
        left = add_scaled(int'(mix_left), int'(mix_product[0]), 6);
        right = add_scaled(int'(mix_right), int'(mix_product[1]), 6);
        send_reverb <= add_scaled(int'(mix_wet0), int'(mix_product[2]), 6);
        send_chorus <= add_scaled(int'(mix_wet1), int'(mix_product[3]), 6);
        if (last_slot) begin
            accum_left <= left;
            accum_right <= right;
        end else begin
            voice_a[31][1] <= left;
            voice_a[31][3] <= right;
        end
        if (running && voice_key) begin
            voice_b[slot][7][15:12] <= next_exponent ? new_shift : old_shift;
            voice_b[slot][7][5] <= 1'b1;
        end
        if (!voice_active) begin
            voice_b[slot][8] <= 0;
            if (running) begin
                voice_a[slot][1] <= 0;
                voice_a[slot][3] <= 0;
                voice_a[slot][5] <= 0;
                filter_high[slot][0] <= 0;
                filter_high[slot][1] <= 0;
            end
        end
    endtask

    function automatic logic [15:0] lfsr_step(input logic [15:0] bits_in);
        return {bits_in[0] ^ bits_in[1] ^ bits_in[7] ^ bits_in[12], bits_in[15:1]};
    endfunction

    // Second step of the DAC output: dither, noise shaping and oversampling.
    task automatic mix_dac;
        logic [19:0] noise_mask, bias, mask, left, right, shaped_left, shaped_right;
        logic [15:0] lfsr;
        if (|config_dac[5:4]) begin
            case (config_dac[3:2])
                1: noise_mask = 3;
                2: noise_mask = 7;
                3: noise_mask = 15;
                default: noise_mask = 0;
            endcase
            bias = config_dac[1:0] == 1 ? 20'd256 : config_dac[1:0] == 2 ? 20'd1024 : 0;
            mask = 15;
        end else begin
            noise_mask = config_dac[3:2] == 2 ? 20'd1 : config_dac[3:2] == 3 ? 20'd3 : 0;
            bias = config_dac[1:0] == 1 ? 20'd64 : config_dac[1:0] == 2 ? 20'd256 : 0;
            mask = 3;
        end
        if (!config_dac[7]) mask = 0;
        if (&config_dac[5:4]) bias[12] = 1'b1;
        lfsr = lfsr_step(voice_b[30][10]);
        voice_b[30][10] <= lfsr;
        left = dac_sum_left;
        right = dac_sum_right;
        shaped_left = add_clip(int'(left), (int'(bias) | (int'(lfsr) & int'(noise_mask))));
        shaped_right = add_clip(int'(right), (int'(bias) | (int'(lfsr) & int'(noise_mask))));
        voice_a[30][0] <= left & mask;
        voice_a[30][1] <= right & mask;
        voice_a[30][2] <= shaped_left;
        voice_a[30][4] <= shaped_right;
        dac_left <= 18'((shaped_left & ~mask) >> 2);
        dac_right <= 18'((shaped_right & ~mask) >> 2);
        pcm_valid <= 1'b1;
        lfsr = lfsr_step(lfsr);
        left = add_clip(int'(left), (int'(left) & int'(mask)));
        right = add_clip(int'(right), (int'(right) & int'(mask)));
        shaped_left = add_clip(int'(left), (int'(bias) | (int'(lfsr) & int'(noise_mask))));
        shaped_right = add_clip(int'(right), (int'(bias) | (int'(lfsr) & int'(noise_mask))));
        voice_a[30][3] <= shaped_left;
        voice_a[30][5] <= shaped_right;
        if (oversampling) begin
            voice_b[30][10] <= lfsr;
            voice_a[30][0] <= left & mask;
            voice_a[30][1] <= right & mask;
        end
        second_left <= 18'((shaped_left & ~mask) >> 2);
        second_right <= 18'((shaped_right & ~mask) >> 2);
        second_pending <= oversampling;
    endtask

    always_ff @(posedge clk) begin : gp_clock
        automatic logic [2:0] bank_a_index;
        automatic logic [3:0] bank_b_index;
        if (reset) begin
            state <= CLEAR_DELAY;
            step <= 0;
            clear_address <= 0;
            running <= 1'b0;
            half_frame <= 1'b0;
            second_pending <= 1'b0;
            pcm_valid <= 1'b0;
            {dac_left, dac_right, second_left, second_right} <= '0;
            {enable_mask, pending_mask, enable_changed, channel, config_dac, config_voice} <= '0;
            {write_latch, read_latch, diag_address, diag_byte, irq, irq_channel} <= '0;
            {accum_left, accum_right, send_reverb, send_chorus, envelope_count} <= '0;
            for (int i = 0; i < 32; ++i) begin
                for (int j = 0; j < 6; ++j) voice_a[i][j] <= 0;
                for (int j = 0; j < 12; ++j) voice_b[i][j] <= 0;
                filter_high[i][0] <= 0;
                filter_high[i][1] <= 0;
            end
        end else begin
            if (pcm_valid && pcm_ready) pcm_valid <= 1'b0;
            if (sample_tick) begin
                half_frame <= !half_frame;
                if (half_frame) begin
                    second_pending <= 1'b0;
                    if (second_pending && (!pcm_valid || pcm_ready)) begin
                        dac_left <= second_left;
                        dac_right <= second_right;
                        pcm_valid <= 1'b1;
                    end
                end
            end
            step <= step + 1'b1;
            case (state)
                CLEAR_DELAY: begin
                    clear_address <= clear_address + 1'b1;
                    if (&clear_address) state <= IDLE;
                end
                IDLE: begin
                    step <= 0;
                    if (frame_due) state <= FRAME_HEAD;
                    else if (diagnostic_write) begin
                        diag_address[7:0] <= reg_wdata;
                        state <= DIAGNOSTIC;
                    end else if (reg_valid) begin
                        bank_a_index = {!reg_address[3], !reg_address[2], reg_address[5]};
                        bank_b_index = {reg_address[5], reg_address[3:1]};
                        if (reg_write) begin
                            if (reg_address < 4) begin
                                case (reg_address[1:0])
                                    0: pending_mask[27:24] <= reg_wdata[3:0];
                                    1: pending_mask[23:16] <= reg_wdata;
                                    2: pending_mask[15:8] <= reg_wdata;
                                    3: pending_mask[7:0] <= reg_wdata;
                                endcase
                                enable_changed <= 1'b1;
                            end else if (bank_a(reg_address)) begin
                                case (reg_address[1:0])
                                    1: write_latch[19:16] <= reg_wdata[3:0];
                                    2: write_latch[15:8] <= reg_wdata;
                                    3: begin
                                        write_latch[7:0] <= reg_wdata;
                                        voice_a[channel][bank_a_index] <= {write_latch[19:8], reg_wdata};
                                        if (bank_a_index == 1 || bank_a_index == 3)
                                            filter_high[channel][bank_a_index[1]] <= 0;
                                    end
                                    default: begin end
                                endcase
                            end else if (bank_b(reg_address)) begin
                                if (reg_address[0]) begin
                                    write_latch[7:0] <= reg_wdata;
                                    voice_b[channel][bank_b_index] <= {write_latch[15:8], reg_wdata};
                                end else write_latch[15:8] <= reg_wdata;
                            end else case (reg_address)
                                6'h21: diag_address[23:16] <= reg_wdata;
                                6'h22: diag_address[15:8] <= reg_wdata;
                                6'h3c: config_dac <= reg_wdata;
                                6'h3d: config_voice <= reg_wdata;
                                6'h3e: channel <= reg_wdata[4:0];
                                default: begin end
                            endcase
                        end else begin
                            if (reg_address < 4 && enable_changed) begin
                                enable_mask <= pending_mask;
                                enable_changed <= 1'b0;
                            end
                            if (reg_address == 6'h3e) irq <= 1'b0;
                            if (bank_a(reg_address) && reg_address[1:0] == 1)
                                read_latch <= voice_a[channel][bank_a_index];
                            if (bank_b(reg_address) && !reg_address[0])
                                read_latch <= {4'b0, voice_b[channel][bank_b_index]};
                        end
                    end
                end
                DIAGNOSTIC: if (wave_done) begin diag_byte <= wave_byte; state <= IDLE; end
                FRAME_HEAD: if (step == 0) begin
                    dac_sum_left <= add_clip(int'(accum_left), int'(voice_a[30][0]));
                    dac_sum_right <= add_clip(int'(accum_right), int'(voice_a[30][1]));
                    envelope_count <= (running ? envelope_count : voice_b[31][8][13:0]) - 1'b1;
                    effect_slot <= 0;
                end else begin
                    mix_dac();
                    step <= 0;
                    state <= EFFECT_ADDRESS;
                end
                EFFECT_ADDRESS: if (step == 1) begin effect_operands(); step <= 0; state <= EFFECT_RUN; end
                EFFECT_RUN: case (step)
                    0: effect_multiply();
                    1: effect_sum();
                    2: effect_node_multiply();
                    default: begin
                        effect_commit();
                        effect_slot <= effect_slot + 1'b1;
                        step <= 0;
                        if (effect_slot == 24) begin slot <= 0; state <= VOICE_ADDRESS; end
                        else state <= EFFECT_ADDRESS;
                    end
                endcase
                VOICE_ADDRESS: if (step == 0) latch_voice();
                else begin
                    prepare_voice();
                    state <= VOICE_FETCH;
                end
                VOICE_FETCH: begin
                    walk_voice();
                    step <= 0;
                    if (wave_done) begin
                        if (fetch_index == 0) new_shift <= exponent_high ? wave_byte[7:4] : wave_byte[3:0];
                        else samples[2'(fetch_index - 1'b1)] <= $signed(wave_byte);
                        fetch_index <= fetch_index + 1'b1;
                        if (fetch_index == 4) state <= VOICE_DECODE;
                    end
                end
                VOICE_DECODE: case (step)
                    0: begin
                        advance_voice();
                        for (int i = 0; i < 3; ++i) lane_step[i] <= ramp_level(lane_step[i]);
                    end
                    1: begin
                        decode_terms();
                        for (int i = 0; i < 2; ++i) lane[i] <= ramp_finish(lane_step[i], i == 1);
                        filter_level <= ramp_finish(lane_step[2], 1'b0).level;
                    end
                    2: begin
                        decode_sum(0);
                        if (gp4) filter_lowpass <= voice_low + 32'(gp4_round(filter_product[0], 6) +
                                                                  gp4_round(filter_product[1], 13));
                        else filter_lowpass <= {12'b0, add_scaled(int'(add_scaled(int'(voice_low[19:0]),
                                                                                    filter_product[0], 6)),
                                                                  filter_product[1], 13)};
                    end
                    default: begin
                        decode_sum(2);
                        if (gp4) filter_feedback <= filter_lowpass + 32'(gp4_round(filter_product[2], 6));
                        else filter_feedback <= {12'b0, add_scaled(int'(filter_lowpass[19:0]), filter_product[2], 6)};
                        step <= 0;
                        state <= VOICE_FILTER;
                    end
                endcase
                VOICE_FILTER: case (step)
                    0: begin
                        // The decoded sample is complete on this clock.
                        voice_a[slot][5] <= history_sum;
                        if (gp4) filter_highpass <= 32'($signed(interpolation_sum)) - filter_feedback;
                        else filter_highpass <= {12'b0, add_clip(int'(interpolation_sum),
                                                                 int'(filter_feedback[19:0]) ^ 'hfffff, 1'b1)};
                    end
                    1: begin
                        if (gp4) begin
                            filter_product[0] <= int'(filter_highpass) * int'($signed(voice_filter[15:8]));
                            filter_product[1] <= int'(filter_highpass) * int'(voice_filter[7:1]);
                        end else begin
                            filter_product[0] <= gp_multiply(int'(filter_highpass[19:0]), int'(voice_filter[15:8]));
                            filter_product[1] <= gp_multiply(int'(filter_highpass[19:0]), int'(voice_filter[7:1]));
                        end
                    end
                    default: begin
                        // Mk I results have zero high bits, matching its unused filter_high.
                        {filter_high[slot][0], voice_a[slot][1]} <= filter_band();
                        {filter_high[slot][1], voice_a[slot][3]} <= filter_lowpass;
                        filtered <= voice_response[1] ? filter_highpass[19:0] : filter_lowpass[19:0];
                        step <= 0;
                        state <= VOICE_MIX;
                    end
                endcase
                VOICE_MIX: case (step)
                    0: begin
                        mix_product[0] <= 26'(gp_multiply(int'(filtered), int'(lane[0].gain[15:8])));
                        mix_product[1] <= 26'(gp_multiply(int'(filtered), int'(lane[0].gain[7:1])));
                    end
                    1: mix_gain <= voice_gain(int'(mix_product[0]), int'(mix_product[1]));
                    2: begin
                        mix_product[0] <= 26'(gp_multiply(int'(mix_gain), int'(lane[1].gain[15:8])));
                        mix_product[1] <= 26'(gp_multiply(int'(mix_gain), int'(lane[1].gain[7:1])));
                    end
                    3: mix_sample <= voice_gain(int'(mix_product[0]), int'(mix_product[1]));
                    4: mix_multiply();
                    default: begin
                        mix_commit();
                        step <= 0;
                        if (last_slot) begin
                            if (running) voice_b[31][7][5] <= 1'b1;
                            running <= 1'b1;
                            state <= IDLE;
                        end else begin slot <= slot + 1'b1; state <= VOICE_ADDRESS; end
                    end
                endcase
                default: state <= CLEAR_DELAY;
            endcase
        end
    end
endmodule
