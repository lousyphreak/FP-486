// Fixed-point datapath operations and ROM interpolation coefficients of the
// TC24SC201AF. Chip behavior follows the Nuked-SC55 decap reference (GPL-2+).
package sc55_gp_math;
    function automatic logic [19:0] add_clip(input int left, right,
                                                input logic carry = 1'b0);
        logic [19:0] sum;
        sum = 20'(left + right + int'(carry));
        if (left[19] == right[19] && sum[19] != left[19])
            return left[19] ? 20'h80000 : 20'h7ffff;
        return sum;
    endfunction

    function automatic int gp_multiply(input int value, coefficient);
        logic signed [27:0] product;
        product = $signed(value[19:0]) * $signed(coefficient[7:0]);
        return $signed({{7{product[27]}}, product[24:0]});
    endfunction

    function automatic logic [19:0] add_scaled(input int sum, scaled,
                                                   input int shift);
        return add_clip(sum, scaled >>> shift, 1'(scaled >>> (shift - 1)));
    endfunction

    function automatic int unpack_delay(input logic [15:0] packed_word,
                                         input logic half_scale = 1'b0);
        int mantissa;
        mantissa = 32'($signed(packed_word[13:0]));
        return (mantissa <<< {packed_word[15:14], 1'b0}) >>> int'(half_scale);
    endfunction

    function automatic logic [15:0] pack_delay(input logic [19:0] value);
        logic [6:0] magnitude;
        logic [1:0] scale;
        magnitude = value[19:13] ^ {7{value[19]}};
        scale = magnitude >= 16 ? 2'd3 : magnitude >= 4 ? 2'd2 : magnitude >= 1 ? 2'd1 : 2'd0;
        return {scale, 14'(value >> {scale, 1'b0})};
    endfunction

    function automatic logic [21:0] wave_location(input logic [23:0] address,
                                                  input logic map_high, gp4);
        logic [2:0] bank;
        bank = map_high ? address[23:21] : address[21:19];
        if (gp4) begin
            case (bank)
                0: return {1'b0, address[20:0]};
                1: return {2'b10, address[19:0]};
                default: return 22'h3fffff;
            endcase
        end
        return bank < 3 ? {bank[1:0], address[19:0]} : 22'h3fffff;
    endfunction

    // Next wave address and loop direction. A forward loop jumps to LOOP;
    // a bidirectional loop reverses at the selected endpoint.
    function automatic logic [20:0] wave_step(input logic [19:0] address, endpoint, loop_start,
                                               input logic alternate, reverse, backwards);
        logic match_end, advance, retreat;
        logic [19:0] next_address;
        match_end = address == (backwards ? loop_start : endpoint);
        next_address = !alternate && match_end ? loop_start : address;
        advance = !match_end && (!alternate || !backwards);
        retreat = !match_end && alternate && backwards;
        if (advance != retreat)
            next_address = (advance ^ reverse) ? next_address + 1'b1 : next_address - 1'b1;
        return {alternate && (backwards ^ match_end), next_address};
    endfunction

    typedef struct packed {
        logic [31:0] band, low;
        logic [19:0] out;
    } gp4_filter_t;

    // Rounded arithmetic shift of a GP4 filter product.
    function automatic int gp4_round(input int product, input int shift);
        return (product >>> shift) + ((product >>> (shift - 1)) & 1);
    endfunction

    // Non-Mk I voice filter. Products and sums use 32-bit wrapping arithmetic
    // without 20-bit saturation, following the reference's separate GP4 path.
    function automatic gp4_filter_t gp4_filter(input logic [31:0] band_in, low_in,
                                               input logic [19:0] sample,
                                               input logic [7:0] coarse_in,
                                               input logic [6:0] fine_in, resonance_in,
                                               input logic select_highpass);
        gp4_filter_t result;
        int band, coarse, fine, resonance, product_coarse, product_fine, product_resonance;
        int lowpass, feedback, highpass;
        band = int'(band_in);
        coarse = int'($signed(coarse_in));
        fine = int'(fine_in);
        resonance = int'(resonance_in);
        product_coarse = band * coarse;
        product_fine = band * fine;
        product_resonance = band * resonance;
        lowpass = int'(low_in) + gp4_round(product_coarse, 6) + gp4_round(product_fine, 13);
        feedback = lowpass + gp4_round(product_resonance, 6);
        highpass = int'($signed(sample)) - feedback;
        product_coarse = highpass * coarse;
        product_fine = highpass * fine;
        band = band + gp4_round(product_coarse, 6) + gp4_round(product_fine, 13);
        result.band = band;
        result.low = lowpass;
        result.out = 20'(select_highpass ? highpass : lowpass);
        return result;
    endfunction

    typedef struct packed {
        logic [14:0] level;
        logic [15:0] gain;
    } ramp_t;

    // Envelope ramp in three steps: operand selection, the shifted sum and
    // the final comparison. Each step is registered in the voice pipeline.
    typedef struct packed {
        logic w3, update, error_sign;
        logic [3:0] shift;
        logic [31:0] source, addend, level;
        logic [7:0] target;
        logic [14:0] prior;
    } ramp_step_t;

    function automatic ramp_step_t ramp_start(input int lane, input logic [15:0] adjust, current_level,
                                              input logic active, running, input logic [13:0] counter);
        ramp_step_t result;
        logic w1, w2, w3, slope, update_level;
        int speed, target, kind, phase_shift, jitter, prior, error, delta;
        speed = int'(adjust[7:0]);
        target = int'(adjust[15:8]);
        prior = int'(current_level[14:0]);
        w1 = (speed & 'hf0) == 0;
        w2 = w1 || adjust[4];
        w3 = running && (!adjust[7] || (!adjust[6] && (!w2 || !adjust[5])));
        kind = (int'(adjust[5]) << 1) | int'(w2);
        slope = !adjust[7] || !adjust[6];
        phase_shift = slope ? 0 : kind == 3 ? 7 : (kind + 1) * 2;
        update_level = !active || (int'(counter) & ((1 << phase_shift) - 1)) == 0;
        jitter = {28'b0, counter[phase_shift], counter[phase_shift + 1],
                            counter[phase_shift + 2], counter[phase_shift + 3]};
        if (!slope && kind == 3)
            jitter = {28'b0, counter[8], counter[9], counter[10], counter[11]};
        error = (target << 11) - ((lane != 2 || active) ? prior << 4 : 0);
        result.w3 = w3;
        result.update = update_level && running;
        result.error_sign = error[19];
        result.target = adjust[15:8];
        result.prior = current_level[14:0];
        result.level = 0;
        if (!w3) begin
            result.shift = 4'(10 - (speed & 15));
            result.source = error;
            result.addend = (target << 11) + jitter - error;
        end else begin
            result.shift = 4'(10 - (((speed >> 4) & 14) | int'(w2)));
            delta = ((speed & 15) << 9) | (w1 ? 0 : 'h2000);
            if (error[19]) delta ^= ~'h3f;
            result.source = delta;
            result.addend = (lane != 2 || active) ? ((prior << 4) | jitter) : 0;
        end
        return result;
    endfunction

    function automatic ramp_step_t ramp_level(input ramp_step_t step);
        ramp_step_t result;
        result = step;
        result.level = (int'(step.addend) + (int'(step.source) >>> step.shift)) >>> 4;
        return result;
    endfunction

    // Lane 1 gain jumps to the target once the level has passed it.
    function automatic ramp_t ramp_finish(input ramp_step_t step, input logic lane1);
        ramp_t result;
        int level, target;
        logic approach;
        level = int'(step.level);
        target = int'(step.target);
        result.level = step.prior;
        if (!step.w3) begin
            if (step.update) result.level = 15'(level & 'h7fff);
            result.gain = 16'(level & 'h7ffe);
        end else begin
            approach = 1'(((target << 11) - (level << 4)) >> 19) == step.error_sign;
            if (step.update) result.level = 15'(approach ? level & 'h7fff : target << 7);
            result.gain = 16'(lane1 && !approach ? target << 7 : level & 'h7ffe);
        end
        return result;
    endfunction

    function automatic ramp_t ramp(input int lane, input logic [15:0] adjust, current_level,
                                    input logic active, running, input logic [13:0] counter);
        return ramp_finish(ramp_level(ramp_start(lane, adjust, current_level, active, running, counter)), lane == 1);
    endfunction

    function automatic logic [15:0] dac_word(input logic signed [17:0] value);
        int sample;
        sample = 32'(value) >>> 1;
        return sample > 32767 ? 16'h7fff : sample < -32768 ? 16'h8000 : 16'(sample);
    endfunction

    localparam logic [11:0] INTERPOLATION [0:2][0:127] = '{
        '{
            12'd3385, 12'd3401, 12'd3417, 12'd3432, 12'd3448, 12'd3463, 12'd3478, 12'd3492,
            12'd3506, 12'd3521, 12'd3535, 12'd3548, 12'd3562, 12'd3575, 12'd3588, 12'd3601,
            12'd3614, 12'd3626, 12'd3638, 12'd3650, 12'd3662, 12'd3673, 12'd3685, 12'd3696,
            12'd3707, 12'd3718, 12'd3728, 12'd3739, 12'd3749, 12'd3759, 12'd3768, 12'd3778,
            12'd3787, 12'd3796, 12'd3805, 12'd3814, 12'd3823, 12'd3831, 12'd3839, 12'd3847,
            12'd3855, 12'd3863, 12'd3870, 12'd3878, 12'd3885, 12'd3892, 12'd3899, 12'd3905,
            12'd3912, 12'd3918, 12'd3924, 12'd3930, 12'd3936, 12'd3942, 12'd3948, 12'd3953,
            12'd3958, 12'd3963, 12'd3968, 12'd3973, 12'd3978, 12'd3983, 12'd3987, 12'd3991,
            12'd3995, 12'd4000, 12'd4004, 12'd4007, 12'd4011, 12'd4015, 12'd4018, 12'd4022,
            12'd4025, 12'd4028, 12'd4031, 12'd4034, 12'd4037, 12'd4040, 12'd4042, 12'd4045,
            12'd4047, 12'd4050, 12'd4052, 12'd4054, 12'd4057, 12'd4059, 12'd4061, 12'd4063,
            12'd4064, 12'd4066, 12'd4068, 12'd4070, 12'd4071, 12'd4073, 12'd4074, 12'd4076,
            12'd4077, 12'd4078, 12'd4079, 12'd4081, 12'd4082, 12'd4083, 12'd4084, 12'd4085,
            12'd4086, 12'd4086, 12'd4087, 12'd4088, 12'd4089, 12'd4089, 12'd4090, 12'd4091,
            12'd4091, 12'd4092, 12'd4092, 12'd4093, 12'd4093, 12'd4094, 12'd4094, 12'd4094,
            12'd4094, 12'd4095, 12'd4095, 12'd4095, 12'd4095, 12'd4095, 12'd4095, 12'd4095
        },
        '{
            12'd710, 12'd726, 12'd742, 12'd758, 12'd775, 12'd792, 12'd809, 12'd826,
            12'd844, 12'd861, 12'd879, 12'd897, 12'd915, 12'd933, 12'd952, 12'd971,
            12'd990, 12'd1009, 12'd1028, 12'd1047, 12'd1067, 12'd1087, 12'd1106, 12'd1126,
            12'd1147, 12'd1167, 12'd1188, 12'd1208, 12'd1229, 12'd1250, 12'd1271, 12'd1292,
            12'd1314, 12'd1335, 12'd1357, 12'd1379, 12'd1400, 12'd1423, 12'd1445, 12'd1467,
            12'd1489, 12'd1512, 12'd1534, 12'd1557, 12'd1580, 12'd1602, 12'd1625, 12'd1648,
            12'd1671, 12'd1695, 12'd1718, 12'd1741, 12'd1764, 12'd1788, 12'd1811, 12'd1835,
            12'd1858, 12'd1882, 12'd1906, 12'd1929, 12'd1953, 12'd1977, 12'd2000, 12'd2024,
            12'd2048, 12'd2071, 12'd2095, 12'd2119, 12'd2143, 12'd2166, 12'd2190, 12'd2214,
            12'd2237, 12'd2261, 12'd2284, 12'd2308, 12'd2331, 12'd2355, 12'd2378, 12'd2401,
            12'd2425, 12'd2448, 12'd2471, 12'd2494, 12'd2517, 12'd2539, 12'd2562, 12'd2585,
            12'd2607, 12'd2630, 12'd2652, 12'd2674, 12'd2696, 12'd2718, 12'd2740, 12'd2762,
            12'd2783, 12'd2805, 12'd2826, 12'd2847, 12'd2868, 12'd2889, 12'd2910, 12'd2931,
            12'd2951, 12'd2971, 12'd2991, 12'd3011, 12'd3031, 12'd3051, 12'd3070, 12'd3089,
            12'd3108, 12'd3127, 12'd3146, 12'd3164, 12'd3182, 12'd3200, 12'd3218, 12'd3236,
            12'd3253, 12'd3271, 12'd3288, 12'd3304, 12'd3321, 12'd3338, 12'd3354, 12'd3370
        },
        '{
            12'd0, 12'd0, 12'd0, 12'd1, 12'd1, 12'd1, 12'd2, 12'd2,
            12'd3, 12'd3, 12'd3, 12'd4, 12'd4, 12'd5, 12'd5, 12'd6,
            12'd6, 12'd7, 12'd8, 12'd8, 12'd9, 12'd10, 12'd10, 12'd11,
            12'd12, 12'd13, 12'd14, 12'd15, 12'd16, 12'd17, 12'd18, 12'd19,
            12'd20, 12'd22, 12'd23, 12'd24, 12'd26, 12'd27, 12'd29, 12'd30,
            12'd32, 12'd34, 12'd36, 12'd38, 12'd40, 12'd42, 12'd44, 12'd46,
            12'd49, 12'd51, 12'd53, 12'd56, 12'd59, 12'd62, 12'd65, 12'd68,
            12'd71, 12'd74, 12'd77, 12'd81, 12'd84, 12'd88, 12'd92, 12'd96,
            12'd100, 12'd104, 12'd109, 12'd113, 12'd118, 12'd122, 12'd127, 12'd132,
            12'd137, 12'd143, 12'd148, 12'd154, 12'd160, 12'd165, 12'd171, 12'd178,
            12'd184, 12'd191, 12'd197, 12'd204, 12'd211, 12'd219, 12'd226, 12'd234,
            12'd241, 12'd249, 12'd257, 12'd266, 12'd274, 12'd283, 12'd292, 12'd301,
            12'd310, 12'd319, 12'd329, 12'd339, 12'd349, 12'd359, 12'd369, 12'd380,
            12'd391, 12'd402, 12'd413, 12'd424, 12'd436, 12'd448, 12'd460, 12'd472,
            12'd484, 12'd497, 12'd510, 12'd523, 12'd536, 12'd549, 12'd563, 12'd577,
            12'd591, 12'd605, 12'd619, 12'd634, 12'd648, 12'd663, 12'd679, 12'd694
        }
    };
endpackage
