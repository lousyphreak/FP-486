// Roland TC24SC201AF (GP). A frame consists of the DAC, effects and voice
// phases. The voice engine fetches the packed wave data over one ROM port.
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
    state_t state;
    logic [19:0] voice_a [0:31][0:7];
    logic [15:0] voice_b [0:31][0:15];
    // GP4 keeps the filter band and low-pass state beyond 20 bits. These are
    // bits 31:20 of voice_a words 1 and 3.
    logic [11:0] filter_high [0:31][0:1];
    logic [15:0] delay_ram [0:16383];
    logic [13:0] clear_address, envelope_count;
    logic [27:0] enable_mask, pending_mask;
    logic enable_changed;
    logic [4:0] channel, irq_channel, effect_slot, slot;
    logic [7:0] config_dac, config_voice;
    logic [19:0] write_latch, read_latch;
    logic [23:0] diag_address;
    logic [7:0] diag_byte;
    logic running, half_frame, second_pending;
    logic signed [17:0] second_left, second_right;
    logic [19:0] accum_left, accum_right, send_reverb, send_chorus;
    int effect_left [0:5], effect_right [0:5];

    logic [13:0] tap_address_a, tap_address_b;
    logic [15:0] tap_a, tap_b;
    logic delay_write_a, delay_write_b;
    logic [13:0] delay_address_a, delay_address_b;
    logic [19:0] delay_value_a, delay_value_b;
    logic [2:0] fetch_index;
    logic [21:0] fetch_addresses [0:4];
    logic signed [7:0] samples [0:3];
    logic [3:0] old_shift, new_shift;
    logic [3:0] old_exponent_tap;
    logic exponent_high, next_exponent, voice_active, voice_key, voice_edge;
    logic [6:0] interpolation_phase;
    logic [2:0] whole_steps;
    logic [19:0] interpolation, filtered;

    wire frame_due = sample_tick && !half_frame && (!pcm_valid || pcm_ready);
    wire diagnostic_write = reg_valid && reg_write && reg_address == 6'h23;
    wire [21:0] diag_location = wave_location(diag_address, config_voice[5], gp4);
    wire [21:0] current_location = state == DIAGNOSTIC ? diag_location : fetch_addresses[fetch_index];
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

    function automatic logic [19:0] allpass_output(input int node, coefficient,
                                                      input logic [15:0] delay_word);
        return add_scaled(unpack_delay(delay_word), gp_multiply(node, coefficient), 6);
    endfunction

    task automatic effect_output(input int index, value, input logic [15:0] gain);
        effect_left[index] <= gp_multiply(value, int'(gain[15:8])) >>> 5;
        effect_right[index] <= gp_multiply(value, int'(gain[7:0])) >>> 5;
    endtask

    // Each delay port performs at most one access on a clock. The second
    // write wins when the programmed tap addresses alias.
    always_comb begin
        {delay_write_a, delay_address_a, delay_value_a} = {1'b0, tap_address_a, 20'b0};
        {delay_write_b, delay_address_b, delay_value_b} = {1'b0, tap_address_b, 20'b0};
        if (state == CLEAR_DELAY)
            {delay_write_a, delay_address_a, delay_value_a} = {1'b1, clear_address, 20'b0};
        else if (state == EFFECT_RUN) begin
            case (effect_slot)
                5: {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 0), voice_a[29][4]};
                6: begin
                    {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 1), voice_a[29][5]};
                    {delay_write_b, delay_address_b, delay_value_b} = {1'b1, delay_address(28, 2), voice_a[28][0]};
                end
                7: {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 3), voice_a[28][1]};
                10: {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 4), voice_a[28][3]};
                11: begin
                    {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 5), voice_a[28][2]};
                    {delay_write_b, delay_address_b, delay_value_b} = {1'b1, delay_address(29, 0), voice_a[28][5]};
                end
                16: begin
                    {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(29, 1), voice_a[28][4]};
                    {delay_write_b, delay_address_b, delay_value_b} = {1'b1, delay_address(28, 8), voice_a[28][1]};
                end
                17: {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(28, 9), voice_a[29][5]};
                19: {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(29, 4), voice_a[29][4]};
                20: begin
                    {delay_write_a, delay_address_a, delay_value_a} = {1'b1, delay_address(29, 5), voice_a[28][0]};
                    {delay_write_b, delay_address_b, delay_value_b} = {1'b1, delay_address(29, 9), voice_a[29][1]};
                end
                default: begin end
            endcase
        end
        if (delay_write_b && delay_address_a == delay_address_b) delay_write_a = 1'b0;
    end

    always_ff @(posedge clk) begin
        if (delay_write_a) delay_ram[delay_address_a] <= pack_delay(delay_value_a);
        else if (state == EFFECT_ADDRESS) tap_a <= delay_ram[delay_address_a];

        if (delay_write_b) delay_ram[delay_address_b] <= pack_delay(delay_value_b);
        else if (state == EFFECT_ADDRESS) tap_b <= delay_ram[delay_address_b];
    end

    task automatic effect_phase;
        logic [15:0] coefficient;
        logic [19:0] node, value;
        int delayed, m1, m2;
        logic [20:0] phase;
        coefficient = voice_b[30][4];
        delayed = unpack_delay(tap_a);
        case (effect_slot)
            0: begin
                int chorus_phase;
                ramp_t fade;
                chorus_phase = int'(voice_b[31][8]);
                if (chorus_phase[15]) voice_b[31][9] <= 16'(chorus_phase & 'h7fff);
                else voice_b[31][10] <= 16'(chorus_phase & 'h7fff);
                chorus_phase = 'h4000 - chorus_phase;
                if (chorus_phase[15]) voice_b[31][10] <= 16'(chorus_phase & 'h7fff);
                else voice_b[31][9] <= 16'(chorus_phase & 'h7fff);
                m1 = gp_multiply(int'(voice_a[29][1]), int'(voice_b[31][1][15:8])) >>> 5;
                m2 = gp_multiply(int'(send_chorus), int'(voice_b[31][1][7:0])) >>> 5;
                voice_a[29][1] <= add_clip(m1 >>> 1, m2 >>> 1, 1'(m1 | m2));
                fade = ramp(1, voice_b[30][0], voice_b[30][9], voice_b[31][7][5], running, envelope_count);
                voice_b[30][9] <= fade.level;
                m1 = gp_multiply(int'(voice_a[29][0]), int'(voice_b[30][1][15:8])) >>> 5;
                m2 = gp_multiply(int'(send_reverb), int'(voice_b[30][1][7:0])) >>> 5;
                voice_a[29][0] <= add_clip(m1 >>> 1, m2 >>> 1, 1'(m1 | m2));
            end
            1: begin
                m1 = gp_multiply(int'(voice_a[29][0]), int'(coefficient[15:8])) >>> 6;
                node = allpass_node(m1, tap_a, |coefficient[5:4]);
                voice_a[29][4] <= node;
                voice_a[29][5] <= allpass_output(int'(node), int'(coefficient[7:0]), tap_a);
            end
            2: begin
                node = allpass_node(int'(voice_a[29][5]), tap_a, |coefficient[5:4]);
                voice_a[29][5] <= node;
                voice_a[28][0] <= allpass_output(int'(node), int'(coefficient[7:0]), tap_a);
            end
            3: begin
                node = allpass_node(int'(voice_a[28][0]), tap_a, |coefficient[5:4]);
                voice_a[28][0] <= node;
                voice_a[28][1] <= allpass_output(int'(node), int'(coefficient[7:0]), tap_a);
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            4: begin
                coefficient = voice_b[30][5];
                node = allpass_node(int'(voice_a[28][1]), tap_a, |coefficient[5:4]);
                voice_a[28][1] <= node;
                voice_a[28][3] <= allpass_output(int'(node), int'(coefficient[7:0]), tap_a);
                voice_a[28][4] <= 20'(unpack_delay(tap_b));
            end
            5, 6: begin
                coefficient = voice_b[30][effect_slot == 5 ? 7 : 8];
                value = voice_a[29][effect_slot == 5 ? 2 : 3];
                m1 = gp_multiply(int'(value), int'(coefficient[15:8])) >>> 5;
                m2 = gp_multiply(delayed, int'(coefficient[7:0])) >>> 5;
                voice_a[29][effect_slot == 5 ? 2 : 3] <= add_clip(m1 >>> 1, m2 >>> 1, 1'(m1 | m2));
            end
            7: begin
                coefficient = voice_b[30][9];
                value = voice_a[28][3];
                voice_a[28][3] <= add_scaled(int'(value), gp_multiply(int'(voice_a[29][2]), int'(coefficient[15:8])), 6);
                voice_a[28][5] <= add_scaled(int'(value), gp_multiply(int'(voice_a[29][3]), int'(coefficient[15:8])), 6);
            end
            8, 9: begin
                coefficient = voice_b[30][6];
                value = voice_a[28][effect_slot == 8 ? 2 : 4];
                node = add_scaled(int'(voice_a[28][effect_slot == 8 ? 3 : 5]), gp_multiply(int'(value), int'(coefficient[15:8])), 6);
                voice_a[28][effect_slot == 8 ? 3 : 5] <= node;
                voice_a[28][effect_slot == 8 ? 2 : 4] <= add_scaled(int'(value), gp_multiply(int'(node), int'(coefficient[7:0])), 6);
                if (effect_slot == 8) voice_a[28][1] <= 20'(delayed);
                else voice_a[29][4] <= 20'(delayed);
            end
            10, 11: begin
                coefficient = voice_b[30][6];
                value = effect_slot == 10 ? voice_a[28][1] : voice_a[29][4];
                node = add_scaled(delayed, gp_multiply(int'(value), int'(coefficient[15:8])), 6);
                if (effect_slot == 10) begin
                    voice_a[28][1] <= node;
                    voice_a[29][5] <= add_scaled(int'(value), gp_multiply(int'(node), int'(coefficient[7:0])), 6);
                end else begin
                    voice_a[29][4] <= node;
                    voice_a[28][0] <= add_scaled(int'(value), gp_multiply(int'(node), int'(coefficient[7:0])), 6);
                end
            end
            12: voice_a[28][5] <= 20'(delayed);
            13: begin
                voice_a[28][5] <= add_clip(int'(voice_a[28][5]), delayed);
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            14: begin
                node = add_clip(delayed, int'(voice_a[28][2]));
                voice_a[28][5] <= add_clip(int'(node), int'(voice_a[28][5]));
                voice_a[28][2] <= 20'(unpack_delay(tap_b));
            end
            15: begin
                voice_a[28][2] <= add_clip(int'(voice_a[28][2]), delayed);
                voice_a[28][3] <= 20'(unpack_delay(tap_b));
            end
            16: begin
                node = add_clip(delayed, int'(voice_a[28][2]));
                voice_a[28][2] <= add_clip(int'(node), int'(voice_a[28][3]));
            end
            17: begin
                effect_output(0, int'(voice_a[28][5]), voice_b[30][2]);
                voice_a[29][5] <= 20'(delayed);
            end
            18: begin
                effect_output(1, int'(voice_a[28][2]), voice_b[30][3]);
                voice_a[28][1] <= 20'(delayed);
            end
            19, 20: begin
                coefficient = voice_b[31][effect_slot == 19 ? 9 : 10];
                value = effect_slot == 19 ? voice_a[29][5] : voice_a[28][1];
                m1 = gp_multiply(delayed, int'(coefficient[15:8])) >>> 5;
                m2 = gp_multiply(int'(value), int'(coefficient[15:8])) >>> 5;
                node = add_clip(delayed, (m1 >>> 1) ^ 'hfffff, 1'b1);
                if (effect_slot == 19) voice_a[29][5] <= add_scaled(int'(node), m2, 1);
                else voice_a[28][1] <= add_scaled(int'(node), m2, 1);
            end
            21: effect_output(2, int'(voice_a[29][5]), voice_b[31][2]);
            22: effect_output(3, int'(voice_a[29][5]), voice_b[31][3]);
            23: effect_output(4, int'(voice_a[28][1]), voice_b[31][4]);
            24: begin
                effect_output(5, int'(voice_a[28][1]), voice_b[31][5]);
                phase = wave_step(voice_a[31][4], voice_a[31][0], voice_a[31][2],
                                  voice_b[31][7][6], voice_b[31][7][7], voice_b[31][8][15]);
                node = voice_a[31][4];
                if (running) begin
                    value = 20'(voice_b[31][8][13:0]) + 20'(voice_b[voice_b[31][7][4:0]][0]);
                    voice_b[31][8][13:0] <= value[13:0];
                    if (value[16:14] != 0) begin
                        voice_b[31][8][15] <= phase[20];
                        if (voice_b[31][7][5]) begin
                            voice_a[31][4] <= phase[19:0];
                            node = phase[19:0];
                        end
                    end
                end
                voice_b[29][10] <= 16'(voice_a[31][0] - (node - voice_a[31][2]));
                voice_b[29][11] <= node[15:0];
                voice_a[31][1] <= 0;
                voice_a[31][3] <= 0;
                send_reverb <= 0;
                send_chorus <= 0;
            end
            default: begin end
        endcase
    endtask

    task automatic prepare_voice;
        logic key, previous_key, active, key_on, backwards, alternate, reverse;
        logic [19:0] start_address, stop_address, loop_address, exponent_position, packed_address;
        logic [19:0] next_address;
        logic [3:0] bank;
        logic [16:0] phase_sum;
        logic [20:0] step;
        logic end_group, bit_four, add_exponent, subtract_exponent, next_group, next_direction;
        logic [20:0] edge_test;
        previous_key = voice_b[slot][7][5];
        key = slot < 28 && enable_mask[slot] && pending_mask[slot];
        active = previous_key && key;
        key_on = key && !previous_key;
        backwards = voice_b[slot][8][15];
        alternate = voice_b[slot][7][6];
        reverse = voice_b[slot][7][7];
        bank = voice_b[slot][7][11:8];
        start_address = voice_a[slot][4];
        stop_address = voice_a[slot][0];
        loop_address = voice_a[slot][2];
        exponent_position = backwards ? loop_address : stop_address;
        end_group = exponent_position[19:4] == start_address[19:4];
        edge_test = key_on ? 21'(exponent_position) + 21'(loop_address) :
                    21'(start_address) + 21'(20'(-loop_address));
        voice_edge <= edge_test[20] ^ reverse;
        exponent_position = !alternate && end_group ? loop_address : start_address;
        bit_four = exponent_position[4];
        packed_address = exponent_position >> 5;
        add_exponent = (bit_four ^ reverse) && active &&
                       (alternate ? backwards ^ !end_group : !end_group);
        subtract_exponent = alternate && !(backwards ^ !end_group) && active && !(bit_four ^ reverse);
        if (add_exponent != subtract_exponent)
            packed_address = (add_exponent ^ reverse) ? packed_address + 1'b1 : packed_address - 1'b1;
        fetch_addresses[0] <= wave_location({bank, packed_address}, config_voice[5], gp4);
        exponent_high <= bit_four ^ ((alternate || !end_group) && previous_key);
        old_shift <= voice_b[slot][7][15:12];

        phase_sum = {3'b0, voice_b[slot][8][13:0]} + 17'(voice_b[voice_b[slot][7][4:0]][0]);
        interpolation_phase <= voice_b[slot][8][13:7];
        whole_steps <= phase_sum[16:14];
        step = {backwards, start_address};
        next_address = start_address;
        next_group = 1'b0;
        next_direction = backwards;
        for (int tap = 0; tap < 4; ++tap) begin
            fetch_addresses[tap + 1] <= wave_location({bank, step[19:0]}, config_voice[5], gp4);
            old_exponent_tap[tap] <= start_address[19:4] == step[19:4];
            step = wave_step(step[19:0], stop_address, loop_address, alternate, reverse, step[20]);
            if (int'(phase_sum[16:14]) > tap) begin
                next_address = step[19:0];
                next_group = start_address[19:4] != step[19:4];
                if (tap != 3) next_direction = step[20];
            end
        end
        if (running) begin
            voice_b[slot][8][13:0] <= phase_sum[13:0];
            voice_b[slot][8][15] <= next_direction;
            if (active) voice_a[slot][4] <= next_address;
        end
        next_exponent <= next_group || key_on;
        voice_active <= active;
        voice_key <= key;
        fetch_index <= 0;
    endtask

    task automatic decode_voice;
        logic [19:0] history, sum;
        int shift, difference, term;
        history = voice_a[slot][5];
        sum = history;
        for (int tap = 0; tap < 4; ++tap) begin
            shift = (10 - (old_exponent_tap[tap] ? int'(old_shift) : int'(new_shift))) & 15;
            difference = (32'($signed(samples[tap])) <<< 11) >>> shift;
            if (int'(whole_steps) > tap)
                history = add_scaled(int'(history), difference, 1);
            if (tap < 3) begin
                term = gp_multiply(int'(INTERPOLATION[tap][interpolation_phase]) << 6,
                                  32'($signed(samples[tap]))) >>> 8;
                sum = add_scaled(int'(sum), (term <<< 1) >>> shift, 1);
            end
        end
        voice_a[slot][5] <= history;
        interpolation <= sum;
    endtask

    task automatic filter_voice_gp4;
        gp4_filter_t result;
        result = gp4_filter({filter_high[slot][0], voice_a[slot][1]},
                            {filter_high[slot][1], voice_a[slot][3]}, interpolation,
                            voice_b[slot][11][15:8], voice_b[slot][11][7:1],
                            voice_b[slot][6][14:8], voice_b[slot][6][1]);
        {filter_high[slot][0], voice_a[slot][1]} <= result.band;
        {filter_high[slot][1], voice_a[slot][3]} <= result.low;
        filtered <= result.out;
    endtask

    task automatic filter_voice;
        logic [19:0] lowpass, bandpass, highpass;
        int coarse, fine, resonance, prior_band;
        coarse = int'(voice_b[slot][11][15:8]);
        fine = int'(voice_b[slot][11][7:1]);
        resonance = int'(voice_b[slot][6][14:8]);
        prior_band = int'(voice_a[slot][1]);
        lowpass = add_scaled(int'(voice_a[slot][3]), gp_multiply(prior_band, coarse), 6);
        lowpass = add_scaled(int'(lowpass), gp_multiply(prior_band, fine), 13);
        bandpass = add_scaled(int'(lowpass), gp_multiply(prior_band, resonance), 6);
        highpass = add_clip(int'(interpolation), int'(bandpass) ^ 'hfffff, 1'b1);
        bandpass = add_scaled(prior_band, gp_multiply(int'(highpass), coarse), 6);
        bandpass = add_scaled(int'(bandpass), gp_multiply(int'(highpass), fine), 13);
        voice_a[slot][3] <= lowpass;
        voice_a[slot][1] <= bandpass;
        filtered <= voice_b[slot][6][1] ? highpass : lowpass;
    endtask

    function automatic logic [19:0] voice_gain(input logic [19:0] value,
                                                input logic [15:0] gain);
        int coarse, fine;
        coarse = gp_multiply(int'(value), int'(gain[15:8]));
        fine = gp_multiply(int'(value), int'(gain[7:1]));
        return add_clip(coarse >>> 6, fine >>> 13, 1'((coarse >>> 5) | (fine >>> 12)));
    endfunction

    wire last_slot = slot == config_voice[4:0];
    task automatic mix_voice;
        ramp_t level0, level1, level2;
        logic [19:0] sample, left, right, wet0, wet1;
        logic [15:0] pan, sends;
        logic [4:0] next_slot;
        if (voice_active && voice_b[slot][6][0] && !voice_b[slot][8][14] && !irq && voice_edge) begin
            if (running) voice_b[slot][8][14] <= 1'b1;
            irq_channel <= slot;
            irq <= 1'b1;
        end
        level0 = ramp(0, voice_b[slot][3], voice_b[slot][9], voice_active, running, envelope_count);
        level1 = ramp(1, voice_b[slot][4], voice_b[slot][10], voice_active, running, envelope_count);
        level2 = ramp(2, voice_b[slot][5], voice_b[slot][11], voice_active, running, envelope_count);
        voice_b[slot][9] <= voice_active ? level0.level : 16'b0;
        voice_b[slot][10] <= voice_active ? level1.level : 16'b0;
        voice_b[slot][11] <= level2.level;
        sample = voice_gain(voice_gain(filtered, level0.gain), level1.gain);
        pan = voice_active ? voice_b[slot][1] : 16'b0;
        sends = voice_active ? voice_b[slot][2] : 16'b0;
        left = voice_a[31][1];
        right = voice_a[31][3];
        wet0 = send_reverb;
        wet1 = send_chorus;
        next_slot = last_slot ? 5'd31 : slot + 1'b1;
        case (next_slot)
            17: begin left = add_scaled(int'(left), effect_left[0], 1); wet1 = add_scaled(int'(wet1), effect_right[0], 1); end
            18: begin right = add_scaled(int'(right), effect_left[1], 1); wet1 = add_scaled(int'(wet1), effect_right[1], 1); end
            21: begin left = add_scaled(int'(left), effect_left[2], 1); wet0 = add_scaled(int'(wet0), effect_right[2], 1); end
            22: begin right = add_scaled(int'(right), effect_left[3], 1); wet1 = add_scaled(int'(wet1), effect_right[3], 1); end
            23: begin left = add_scaled(int'(left), effect_left[4], 1); wet0 = add_scaled(int'(wet0), effect_right[4], 1); end
            31: begin right = add_scaled(int'(right), effect_left[5], 1); wet1 = add_scaled(int'(wet1), effect_right[5], 1); end
            default: begin end
        endcase
        left = add_scaled(int'(left), gp_multiply(int'(sample), int'(pan[15:8])), 6);
        right = add_scaled(int'(right), gp_multiply(int'(sample), int'(pan[7:0])), 6);
        send_reverb <= add_scaled(int'(wet0), gp_multiply(int'(sample), int'(sends[15:8])), 6);
        send_chorus <= add_scaled(int'(wet1), gp_multiply(int'(sample), int'(sends[7:0])), 6);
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
        left = add_clip(int'(accum_left), int'(voice_a[30][0]));
        right = add_clip(int'(accum_right), int'(voice_a[30][1]));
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
        logic [2:0] bank_a_index;
        logic [3:0] bank_b_index;
        if (reset) begin
            state <= CLEAR_DELAY;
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
                for (int j = 0; j < 8; ++j) voice_a[i][j] <= 0;
                for (int j = 0; j < 16; ++j) voice_b[i][j] <= 0;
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
            case (state)
                CLEAR_DELAY: begin
                    clear_address <= clear_address + 1'b1;
                    if (&clear_address) state <= IDLE;
                end
                IDLE: begin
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
                FRAME_HEAD: begin
                    mix_dac();
                    envelope_count <= (running ? envelope_count : voice_b[31][8][13:0]) - 1'b1;
                    effect_slot <= 0;
                    state <= EFFECT_ADDRESS;
                end
                EFFECT_ADDRESS: state <= EFFECT_RUN;
                EFFECT_RUN: begin
                    effect_phase();
                    effect_slot <= effect_slot + 1'b1;
                    if (effect_slot == 24) begin slot <= 0; state <= VOICE_ADDRESS; end
                    else state <= EFFECT_ADDRESS;
                end
                VOICE_ADDRESS: begin prepare_voice(); state <= VOICE_FETCH; end
                VOICE_FETCH: if (wave_done) begin
                    if (fetch_index == 0) new_shift <= exponent_high ? wave_byte[7:4] : wave_byte[3:0];
                    else samples[2'(fetch_index - 1'b1)] <= $signed(wave_byte);
                    fetch_index <= fetch_index + 1'b1;
                    if (fetch_index == 4) state <= VOICE_DECODE;
                end
                VOICE_DECODE: begin decode_voice(); state <= VOICE_FILTER; end
                VOICE_FILTER: begin
                    if (gp4) filter_voice_gp4();
                    else filter_voice();
                    state <= VOICE_MIX;
                end
                VOICE_MIX: begin
                    mix_voice();
                    if (last_slot) begin
                        if (running) voice_b[31][7][5] <= 1'b1;
                        running <= 1'b1;
                        state <= IDLE;
                    end else begin slot <= slot + 1'b1; state <= VOICE_ADDRESS; end
                end
                default: state <= CLEAR_DELAY;
            endcase
        end
    end
endmodule
