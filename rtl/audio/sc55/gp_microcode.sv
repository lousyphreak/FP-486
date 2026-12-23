// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// Microprogram of the GP's arithmetic unit (gp.sv).
//
// Timing, for a microinstruction in clock i:
//   a, b     RAM access in i. Read data is an operand of the same
//            instruction and stays on the port until its next access. A
//            write in i stores sum as it is in i.
//   add      operands selected in i+1, sum valid from i+3 until the next
//            add's: the operand X_SUM or Y_SUM of an instruction in i+2, a
//            RAM write in i+3. keep also stores it in temporary "to", which
//            instructions from i+3 on can read.
//   mul      operands selected in i+1, product valid in i+4 only: Y_PRODUCT
//            or Y_FINE of an add in i+3, or X_PRODUCT of one in i+4.
//   shift    input selected in i+1, output for an add in i+1. H_PRODUCT takes
//            the product of a mul in i-3, H_ENVELOPE the level read in i-1.
//   delay    delay memory access at the tap offset read from bank B. A read
//            gives the tap value for instructions from i+4 on, until four
//            clocks after the next read. Accesses happen in program order.
package sc55_gp_microcode;
    typedef enum logic [1:0] {OFF, READ, WRITE} access_t;
    // The slot of the current voice, or one of the four slots that hold the
    // effect and output state.
    typedef enum logic [2:0] {V = 3'b000, S28 = 3'b100, S29 = 3'b101, S30 = 3'b110, S31 = 3'b111} slot_t;
    typedef struct packed {
        access_t    access;
        slot_t      slot;
        logic [2:0] word;
        logic       returned;   // the effect return of this slot, see gp.sv
        logic       when_more;  // not in the last voice of a frame
    } bank_a_t;
    typedef enum logic [1:0] {B_SUM, B_LEVEL, B_LFSR, B_PHASE} source_t;
    typedef struct packed {
        access_t    access;
        slot_t      slot;
        logic [3:0] word;
        source_t    source;
        logic       returned, when_oversampling;
    } bank_b_t;

    typedef enum logic [2:0] {M_HOLD, M_A, M_TEMP, M_TAP, M_SUM, M_COEFFICIENT} value_t;
    typedef enum logic [2:0] {G_HIGH, G_LOW, G_RESONANCE, G_FILTER_HIGH, G_FILTER_FINE,
                              G_VOICE_HIGH, G_VOICE_FINE, G_SAMPLE} gain_t;
    typedef struct packed {
        value_t value;
        gain_t  gain;
        logic   filter;         // 32-bit value and product on GP4
    } mul_t;

    typedef enum logic [3:0] {X_NONE, X_ZERO, X_A, X_B, X_TEMP, X_SUM, X_TAP, X_PRODUCT, X_ENVELOPE,
                              X_HALF_PERIOD} left_t;
    // The products are scaled by 1/64, or by 1/8192 for Y_FINE. X_PRODUCT is
    // the product before the one that Y_PRODUCT and Y_FINE take.
    typedef enum logic [3:0] {Y_ZERO, Y_TAP, Y_NOT_HALF, Y_PRODUCT, Y_NOT_PRODUCT, Y_FINE, Y_SHIFTED,
                              Y_SUM, Y_NOT_SUM, Y_SUM_MASKED, Y_DITHER} right_t;
    typedef enum logic [1:0] {C_ZERO, C_ONE, C_ROUND, C_ROUND_BOTH} carry_t;
    // FILTER clips on Mk I and wraps at 32 bits on GP4.
    typedef enum logic [1:0] {CLIP, WRAP, FILTER} mode_t;
    typedef struct packed {
        left_t      x;
        right_t     y;
        carry_t     carry;
        mode_t      mode;
        logic       keep;
        logic [3:0] to;
    } add_t;

    typedef enum logic [1:0] {H_NONE, H_SAMPLE, H_PRODUCT, H_ENVELOPE} shift_t;
    typedef enum logic [1:0] {D_NONE, D_READ, D_READ_NEXT, D_WRITE} delay_t;
    typedef enum logic [1:0] {T_FIXED, T_FILTER, T_OVERSAMPLING, T_RETURN} temp_by_t;
    typedef enum logic [4:0] {
        ACT_NONE, ACT_COUNT, ACT_LFSR, ACT_LFSR_STEP, ACT_HALF, ACT_FADE, ACT_FILTER, ACT_RESPONSE,
        ACT_ADJUST, ACT_LEVEL, ACT_LEVEL_SILENT, ACT_LEVEL_FADE,
        ACT_DAC_LEFT, ACT_DAC_RIGHT, ACT_SECOND_LEFT, ACT_SECOND_RIGHT
    } act_t;

    typedef struct packed {
        bank_a_t    a;
        bank_b_t    b;
        mul_t       mul;
        add_t       add;
        shift_t     shift;
        delay_t     delay;
        logic [1:0] tap;        // wave sample for the multiplier or shifter
        logic [3:0] temp;       // temporary to read
        temp_by_t   temp_by;    // condition that selects between two
        act_t       act;
    } op_t;
    localparam op_t NOP = '0;

    // Temporaries. The mix of a frame collects in the first four; the dry mix
    // goes out in the next frame and the sends feed its effects.
    localparam logic [3:0] LEFT = 0, RIGHT = 1, REVERB = 2, CHORUS = 3;
    localparam logic [3:0] OUT_LEFT = 4, TWICE_LEFT = 5, OUT_RIGHT = 6, TWICE_RIGHT = 7;
    localparam logic [3:0] LOWPASS = 8, HIGHPASS = 9, SAMPLE = 10, HISTORY = 11;
    localparam logic [3:0] E0 = 8, E1 = 9, E2 = 10, E3 = 11, E4 = 12, E5 = 13, E6 = 14, E7 = 15;

    function automatic bank_a_t ra(input slot_t slot, input int word);
        return '{READ, slot, 3'(word), 1'b0, 1'b0};
    endfunction
    function automatic bank_a_t wa(input slot_t slot, input int word, input logic when_more = 1'b0);
        return '{WRITE, slot, 3'(word), 1'b0, when_more};
    endfunction
    function automatic bank_b_t rb(input slot_t slot, input int word);
        return '{READ, slot, 4'(word), B_SUM, 1'b0, 1'b0};
    endfunction
    function automatic bank_b_t wb(input slot_t slot, input int word, input source_t source = B_SUM,
                                   input logic when_oversampling = 1'b0);
        return '{WRITE, slot, 4'(word), source, 1'b0, when_oversampling};
    endfunction
    function automatic mul_t mul(input value_t value, input gain_t gain, input logic filter = 1'b0);
        return '{value, gain, filter};
    endfunction
    function automatic add_t add(input left_t x, input right_t y, input carry_t carry = C_ZERO,
                                 input mode_t mode = CLIP);
        return '{x, y, carry, mode, 1'b0, 4'd0};
    endfunction
    function automatic add_t keep(input logic [3:0] to, input add_t from);
        keep = from;
        keep.keep = 1'b1;
        keep.to = to;
    endfunction

    // The frame starts at 0. DISPATCH waits for the next voice's samples and
    // runs VOICE or SILENT for it, then TAIL after the last voice.
    localparam logic [7:0] DISPATCH = 8'd121, VOICE = 8'd128, VOICE_END = 8'd165,
                           SILENT = 8'd168, SILENT_END = 8'd176, TAIL = 8'd180, TAIL_END = 8'd188;

    function automatic op_t microcode(input logic [7:0] pc);
        op_t o;
        o = NOP;
        case (pc)
            // DAC output: the residue of the last frame, then dither and
            // shaping, twice for oversampling.
            0: begin o.a = ra(S30, 0); o.add = add(X_A, Y_ZERO); o.b = rb(S31, 8); o.act = ACT_COUNT; end
            1: begin o.a = ra(S30, 1); o.add = add(X_A, Y_ZERO); o.b = rb(S30, 10); o.act = ACT_LFSR; end
            2: begin o.temp = LEFT; o.add = keep(OUT_LEFT, add(X_TEMP, Y_SUM)); end
            3: begin o.temp = RIGHT; o.add = keep(OUT_RIGHT, add(X_TEMP, Y_SUM)); end
            4: begin o.add = keep(TWICE_LEFT, add(X_SUM, Y_SUM_MASKED)); o.b = wb(S30, 10, B_LFSR); end
            5: o.add = keep(TWICE_RIGHT, add(X_SUM, Y_SUM_MASKED));
            6: begin o.temp = OUT_LEFT; o.add = add(X_TEMP, Y_DITHER); end
            7: begin o.temp = OUT_RIGHT; o.add = add(X_TEMP, Y_DITHER); o.act = ACT_LFSR_STEP; end
            8: begin o.temp = TWICE_LEFT; o.add = add(X_TEMP, Y_DITHER); end
            9: begin o.temp = TWICE_RIGHT; o.add = add(X_TEMP, Y_DITHER); o.a = wa(S30, 2); o.act = ACT_DAC_LEFT; end
            10: begin
                o.temp = OUT_LEFT; o.temp_by = T_OVERSAMPLING; o.add = add(X_TEMP, Y_ZERO);
                o.a = wa(S30, 4); o.act = ACT_DAC_RIGHT; o.b = wb(S30, 10, B_LFSR, 1'b1);
            end
            11: begin
                o.temp = OUT_RIGHT; o.temp_by = T_OVERSAMPLING; o.add = add(X_TEMP, Y_ZERO);
                o.a = wa(S30, 3); o.act = ACT_SECOND_LEFT;
            end
            12: begin o.add = add(X_ZERO, Y_SUM_MASKED); o.a = wa(S30, 5); o.act = ACT_SECOND_RIGHT; end
            13: begin o.add = add(X_ZERO, Y_SUM_MASKED); o.b = rb(S28, 1); o.delay = D_READ; end

            // Effect inputs: the filtered chorus and reverb sends, the fade
            // envelope and the gains of the two chorus taps.
            14: begin o.a = ra(S29, 1); o.b = rb(S31, 1); o.mul = mul(M_A, G_HIGH); end
            15: begin o.temp = CHORUS; o.mul = mul(M_TEMP, G_LOW); o.a = wa(S30, 0); end
            16: begin o.temp = REVERB; o.b = rb(S30, 1); o.mul = mul(M_TEMP, G_LOW); o.a = wa(S30, 1); end
            17: begin o.a = ra(S29, 0); o.mul = mul(M_A, G_HIGH); end
            18: begin o.add = add(X_PRODUCT, Y_PRODUCT, C_ROUND_BOTH); o.b = rb(S31, 7); o.act = ACT_FADE; end
            19: begin o.b = rb(S30, 0); o.act = ACT_ADJUST; end
            20: begin
                o.add = add(X_PRODUCT, Y_PRODUCT, C_ROUND_BOTH);
                o.b = rb(S30, 9); o.act = ACT_LEVEL_FADE;
            end
            21: begin
                o.a = wa(S29, 1); o.shift = H_ENVELOPE;
                o.b = rb(S31, 8); o.add = add(X_B, Y_ZERO, C_ZERO, WRAP);
            end
            22: begin
                o.add = add(X_ENVELOPE, Y_SHIFTED, C_ZERO, WRAP);
                o.b = rb(S30, 4); o.act = ACT_HALF; o.mul = mul(M_SUM, G_HIGH);
            end
            23: begin o.add = add(X_HALF_PERIOD, Y_NOT_SUM, C_ONE, WRAP); o.a = wa(S29, 0); end
            24: o.b = wb(S31, 10, B_PHASE);
            25: o.b = wb(S30, 9, B_LEVEL);
            // Four allpass stages in series, each a node and an output.
            26: begin o.b = wb(S31, 9, B_PHASE); o.add = add(X_PRODUCT, Y_NOT_HALF, C_ONE); end
            28: begin o.b = rb(S30, 4); o.mul = mul(M_SUM, G_LOW); end
            29: begin o.a = wa(S29, 4); o.b = rb(S28, 2); o.delay = D_READ; end
            31: o.add = add(X_TAP, Y_PRODUCT, C_ROUND);
            33: o.add = add(X_SUM, Y_NOT_HALF, C_ONE);
            35: begin o.b = rb(S30, 4); o.mul = mul(M_SUM, G_LOW); end
            36: begin o.a = wa(S29, 5); o.b = rb(S28, 3); o.delay = D_READ; end
            38: o.add = add(X_TAP, Y_PRODUCT, C_ROUND);
            40: o.add = add(X_SUM, Y_NOT_HALF, C_ONE);
            42: begin o.b = rb(S30, 4); o.mul = mul(M_SUM, G_LOW); end
            43: begin o.a = wa(S28, 0); o.b = rb(S28, 4); o.delay = D_READ; end
            45: o.add = add(X_TAP, Y_PRODUCT, C_ROUND);
            46: begin o.b = rb(S30, 5); o.act = ACT_HALF; end
            47: o.add = add(X_SUM, Y_NOT_HALF, C_ONE);
            49: begin o.b = rb(S30, 5); o.mul = mul(M_SUM, G_LOW); end
            50: begin o.a = wa(S28, 1); o.b = rb(S28, 5); o.delay = D_READ; end
            51: begin o.b = rb(S29, 1); o.delay = D_READ; end
            52: begin o.add = keep(E0, add(X_TAP, Y_PRODUCT, C_ROUND)); o.b = rb(S29, 0); o.delay = D_READ; end
            // Reverb: two damped feedback taps, then two pairs of allpass
            // stages with the outputs summed from eight taps.
            53: begin o.a = ra(S29, 4); o.b = rb(S28, 0); o.delay = D_WRITE; end
            54: begin o.add = add(X_TAP, Y_ZERO); o.b = rb(S29, 8); o.delay = D_READ; end
            55: begin o.add = add(X_TAP, Y_ZERO); o.a = ra(S29, 2); o.b = rb(S30, 7); o.mul = mul(M_A, G_HIGH); end
            56: o.mul = mul(M_TAP, G_LOW);
            57: o.a = wa(S28, 2);
            58: begin o.a = wa(S28, 4); o.b = rb(S30, 8); o.mul = mul(M_TAP, G_LOW); end
            59: begin
                o.add = add(X_PRODUCT, Y_PRODUCT, C_ROUND_BOTH);
                o.a = ra(S29, 3); o.mul = mul(M_A, G_HIGH);
            end
            60: begin o.a = ra(S29, 5); o.b = rb(S28, 1); o.delay = D_WRITE; end
            61: begin o.b = rb(S30, 9); o.mul = mul(M_SUM, G_HIGH); end
            62: begin o.add = add(X_PRODUCT, Y_PRODUCT, C_ROUND_BOTH); o.a = wa(S29, 2); end
            63: begin o.a = ra(S28, 0); o.b = rb(S28, 2); o.delay = D_WRITE; end
            64: begin
                o.temp = E0; o.add = keep(E1, add(X_TEMP, Y_PRODUCT, C_ROUND));
                o.b = rb(S30, 9); o.mul = mul(M_SUM, G_HIGH);
            end
            65: o.a = wa(S29, 3);
            66: begin o.a = ra(S28, 1); o.b = rb(S28, 3); o.delay = D_WRITE; end
            67: begin
                o.temp = E0; o.add = keep(E2, add(X_TEMP, Y_PRODUCT, C_ROUND));
                o.b = rb(S28, 9); o.delay = D_READ;
            end
            68: begin o.a = ra(S28, 2); o.b = rb(S30, 6); o.mul = mul(M_A, G_HIGH); end
            69: begin o.a = ra(S28, 4); o.mul = mul(M_A, G_HIGH); end
            70: begin o.b = rb(S29, 5); o.delay = D_READ; end
            71: begin o.temp = E1; o.add = add(X_TEMP, Y_PRODUCT, C_ROUND); end
            72: begin
                o.temp = E2; o.add = add(X_TEMP, Y_PRODUCT, C_ROUND);
                o.b = rb(S28, 8); o.delay = D_READ;
            end
            73: begin o.add = keep(E3, add(X_TAP, Y_ZERO)); o.b = rb(S30, 6); o.mul = mul(M_SUM, G_LOW); end
            74: begin o.a = wa(S28, 3); o.mul = mul(M_SUM, G_LOW); end
            75: begin o.a = wa(S28, 5); o.add = keep(E4, add(X_TAP, Y_ZERO)); end
            76: begin
                o.a = ra(S28, 2); o.add = add(X_A, Y_PRODUCT, C_ROUND);
                o.temp = E3; o.b = rb(S30, 6); o.mul = mul(M_TEMP, G_HIGH);
            end
            77: begin o.a = ra(S28, 4); o.add = add(X_A, Y_PRODUCT, C_ROUND); end
            78: begin o.a = ra(S28, 3); o.b = rb(S28, 4); o.delay = D_WRITE; end
            79: begin
                o.add = add(X_TAP, Y_PRODUCT, C_ROUND); o.a = wa(S28, 2);
                o.b = rb(S29, 4); o.delay = D_READ;
            end
            80: begin o.a = wa(S28, 4); o.temp = E4; o.b = rb(S30, 6); o.mul = mul(M_TEMP, G_HIGH); end
            81: o.mul = mul(M_SUM, G_LOW);
            82: o.a = wa(S28, 1);
            83: begin
                o.add = add(X_TAP, Y_PRODUCT, C_ROUND);
                o.a = ra(S28, 2); o.b = rb(S28, 5); o.delay = D_WRITE;
            end
            84: begin
                o.temp = E3; o.add = add(X_TEMP, Y_PRODUCT, C_ROUND);
                o.a = ra(S28, 5); o.b = rb(S29, 0); o.delay = D_WRITE;
            end
            85: begin o.b = rb(S30, 6); o.mul = mul(M_SUM, G_LOW); end
            86: begin o.a = wa(S29, 4); o.b = rb(S28, 6); o.delay = D_READ; end
            87: begin o.a = wa(S29, 5); o.b = rb(S29, 2); o.delay = D_READ; end
            88: begin
                o.temp = E4; o.add = add(X_TEMP, Y_PRODUCT, C_ROUND);
                o.b = rb(S28, 10); o.delay = D_READ;
            end
            89: begin o.b = rb(S29, 6); o.delay = D_READ; end
            90: begin o.add = add(X_TAP, Y_ZERO); o.b = rb(S28, 7); o.delay = D_READ; end
            91: begin o.add = add(X_TAP, Y_ZERO); o.a = wa(S28, 0); end
            92: begin o.add = keep(E5, add(X_SUM, Y_TAP)); o.b = rb(S28, 11); o.delay = D_READ; end
            93: o.add = add(X_SUM, Y_TAP);
            94: begin o.add = add(X_TAP, Y_ZERO); o.b = rb(S29, 7); o.delay = D_READ; end
            95: begin o.temp = E5; o.add = add(X_TEMP, Y_SUM); end
            96: begin o.add = add(X_SUM, Y_TAP); o.b = rb(S29, 3); o.delay = D_READ; end
            97: begin o.a = ra(S28, 4); o.b = rb(S29, 1); o.delay = D_WRITE; end
            98: begin o.add = add(X_SUM, Y_TAP); o.a = wa(S28, 5); end
            99: begin o.a = ra(S28, 1); o.b = rb(S28, 8); o.delay = D_WRITE; end
            // Chorus: two taps, each interpolated between two words.
            100: begin o.add = add(X_SUM, Y_TAP); o.b = rb(S29, 10); o.delay = D_READ_NEXT; end
            101: begin o.add = add(X_TAP, Y_ZERO); o.a = ra(S29, 5); o.b = rb(S28, 9); o.delay = D_WRITE; end
            102: begin o.b = rb(S29, 11); o.delay = D_READ_NEXT; end
            103: begin o.a = wa(S28, 2); o.b = rb(S29, 10); o.delay = D_READ; end
            104: begin o.a = wa(S28, 3); o.add = keep(E6, add(X_TAP, Y_ZERO)); end
            105: begin o.a = ra(S29, 4); o.b = rb(S29, 4); o.delay = D_WRITE; end
            106: o.add = keep(E7, add(X_TAP, Y_ZERO));
            107: begin o.b = rb(S31, 9); o.mul = mul(M_TAP, G_HIGH); end
            108: begin o.b = rb(S29, 11); o.delay = D_READ; end
            109: begin o.temp = E6; o.b = rb(S31, 9); o.mul = mul(M_TEMP, G_HIGH); end
            110: begin
                o.add = add(X_TAP, Y_NOT_PRODUCT, C_ONE);
                o.a = ra(S28, 0); o.b = rb(S29, 5); o.delay = D_WRITE;
            end
            111: begin o.a = ra(S29, 1); o.b = rb(S29, 9); o.delay = D_WRITE; end
            112: begin
                o.add = add(X_SUM, Y_PRODUCT, C_ROUND);
                o.b = rb(S31, 10); o.mul = mul(M_TAP, G_HIGH);
            end
            // Clear the mix.
            113: o.add = keep(LEFT, add(X_ZERO, Y_ZERO));
            114: begin o.add = keep(RIGHT, add(X_ZERO, Y_ZERO)); o.temp = E7; o.mul = mul(M_TEMP, G_HIGH); end
            115: begin o.a = wa(S29, 5); o.add = add(X_TAP, Y_NOT_PRODUCT, C_ONE); end
            116: begin o.a = wa(S31, 1); o.add = keep(REVERB, add(X_ZERO, Y_ZERO)); end
            117: begin o.a = wa(S31, 3); o.add = add(X_SUM, Y_PRODUCT, C_ROUND); end
            118: o.add = keep(CHORUS, add(X_ZERO, Y_ZERO));
            120: o.a = wa(S28, 1);

            // One sounding voice. Interpolate the sample: the history adds
            // the exact differences of the taps played past, the output adds
            // three weighted taps.
            VOICE + 0: begin o.tap = 0; o.shift = H_SAMPLE; o.mul = mul(M_COEFFICIENT, G_SAMPLE); end
            VOICE + 1: begin o.a = ra(V, 5); o.add = add(X_A, Y_SHIFTED, C_ROUND); end
            VOICE + 2: begin o.tap = 1; o.shift = H_SAMPLE; o.mul = mul(M_COEFFICIENT, G_SAMPLE); end
            VOICE + 3: begin o.shift = H_PRODUCT; o.add = add(X_SUM, Y_SHIFTED, C_ROUND); end
            VOICE + 4: begin
                o.tap = 2; o.shift = H_SAMPLE; o.mul = mul(M_COEFFICIENT, G_SAMPLE);
                o.a = ra(V, 5); o.add = add(X_A, Y_SHIFTED, C_ROUND);
            end
            VOICE + 5: begin
                o.shift = H_PRODUCT; o.add = add(X_SUM, Y_SHIFTED, C_ROUND);
                o.b = rb(V, 11); o.act = ACT_FILTER;
            end
            // Filter, with the three envelopes in the gaps.
            VOICE + 6: begin
                o.tap = 3; o.shift = H_SAMPLE; o.add = add(X_SUM, Y_SHIFTED, C_ROUND);
                o.a = ra(V, 1); o.mul = mul(M_A, G_FILTER_HIGH, 1'b1);
            end
            VOICE + 7: begin
                o.shift = H_PRODUCT; o.add = keep(HISTORY, add(X_SUM, Y_SHIFTED, C_ROUND));
                o.b = rb(V, 3); o.act = ACT_ADJUST;
            end
            VOICE + 8: begin
                o.add = keep(SAMPLE, add(X_SUM, Y_SHIFTED, C_ROUND));
                o.a = ra(V, 1); o.mul = mul(M_A, G_FILTER_FINE, 1'b1);
                o.b = rb(V, 9); o.act = ACT_LEVEL;
            end
            VOICE + 9: begin
                o.a = ra(V, 3); o.add = add(X_A, Y_PRODUCT, C_ROUND, FILTER);
                o.shift = H_ENVELOPE;
            end
            VOICE + 10: begin
                o.add = add(X_ENVELOPE, Y_SHIFTED, C_ZERO, WRAP);
                o.a = ra(V, 1); o.b = rb(V, 6); o.mul = mul(M_A, G_RESONANCE, 1'b1); o.act = ACT_RESPONSE;
            end
            VOICE + 11: begin
                o.add = keep(LOWPASS, add(X_SUM, Y_FINE, C_ROUND, FILTER));
                o.b = rb(V, 5); o.act = ACT_ADJUST;
            end
            VOICE + 12: begin o.b = rb(V, 11); o.act = ACT_LEVEL; end
            VOICE + 13: begin
                o.add = add(X_SUM, Y_PRODUCT, C_ROUND, FILTER);
                o.b = wb(V, 9, B_LEVEL); o.shift = H_ENVELOPE;
            end
            VOICE + 14: begin o.add = add(X_ENVELOPE, Y_SHIFTED, C_ZERO, WRAP); o.a = wa(V, 3); end
            VOICE + 15: begin
                o.temp = SAMPLE; o.add = keep(HIGHPASS, add(X_TEMP, Y_NOT_SUM, C_ONE, FILTER));
                o.b = rb(V, 4); o.act = ACT_ADJUST;
            end
            VOICE + 16: begin
                o.temp = HISTORY; o.add = add(X_TEMP, Y_ZERO);
                o.b = rb(V, 10); o.act = ACT_LEVEL;
            end
            VOICE + 17: begin
                o.mul = mul(M_SUM, G_FILTER_HIGH, 1'b1);
                o.shift = H_ENVELOPE; o.b = wb(V, 11, B_LEVEL);
            end
            VOICE + 18: begin
                o.temp = LOWPASS; o.temp_by = T_FILTER; o.mul = mul(M_TEMP, G_VOICE_HIGH);
                o.add = add(X_ENVELOPE, Y_SHIFTED, C_ZERO, WRAP);
            end
            VOICE + 19: begin o.mul = mul(M_HOLD, G_VOICE_FINE); o.a = wa(V, 5); end
            VOICE + 20: begin
                o.a = ra(V, 1); o.add = add(X_A, Y_PRODUCT, C_ROUND, FILTER);
                o.temp = HIGHPASS; o.mul = mul(M_TEMP, G_FILTER_FINE, 1'b1);
            end
            VOICE + 21: o.b = wb(V, 10, B_LEVEL);
            VOICE + 22: o.add = add(X_PRODUCT, Y_FINE, C_ROUND_BOTH);
            VOICE + 23: o.add = add(X_SUM, Y_FINE, C_ROUND, FILTER);
            VOICE + 24: o.mul = mul(M_SUM, G_VOICE_HIGH);
            VOICE + 25: o.mul = mul(M_HOLD, G_VOICE_FINE);
            // Mix: the effect return of this slot, then the voice.
            VOICE + 26: begin
                o.a = ra(V, 0); o.a.returned = 1'b1; o.b = rb(V, 0); o.b.returned = 1'b1;
                o.mul = mul(M_A, G_HIGH);
            end
            VOICE + 27: o.mul = mul(M_HOLD, G_LOW);
            VOICE + 28: begin o.add = add(X_PRODUCT, Y_FINE, C_ROUND_BOTH); o.a = wa(V, 1); end
            VOICE + 29: begin
                o.temp = LEFT; o.temp_by = T_RETURN; o.add = keep(LEFT, add(X_TEMP, Y_PRODUCT, C_ROUND));
            end
            VOICE + 30: begin
                o.temp = REVERB; o.temp_by = T_RETURN; o.add = keep(REVERB, add(X_TEMP, Y_PRODUCT, C_ROUND));
                o.b = rb(V, 1); o.mul = mul(M_SUM, G_HIGH);
            end
            VOICE + 31: o.mul = mul(M_HOLD, G_LOW);
            VOICE + 32: begin o.b = rb(V, 2); o.mul = mul(M_HOLD, G_HIGH); end
            VOICE + 33: begin
                o.mul = mul(M_HOLD, G_LOW);
                o.temp = LEFT; o.add = keep(LEFT, add(X_TEMP, Y_PRODUCT, C_ROUND));
            end
            VOICE + 34: begin o.temp = RIGHT; o.add = keep(RIGHT, add(X_TEMP, Y_PRODUCT, C_ROUND)); end
            VOICE + 35: begin o.temp = REVERB; o.add = keep(REVERB, add(X_TEMP, Y_PRODUCT, C_ROUND)); end
            VOICE + 36: begin
                o.temp = CHORUS; o.add = keep(CHORUS, add(X_TEMP, Y_PRODUCT, C_ROUND));
                o.a = wa(S31, 1, 1'b1);
            end
            VOICE + 37: o.a = wa(S31, 3, 1'b1);

            // One silent voice: clear its state, follow the filter envelope
            // and add the effect return.
            SILENT + 0: begin o.add = add(X_ZERO, Y_ZERO); o.b = rb(V, 5); o.act = ACT_ADJUST; end
            SILENT + 1: begin o.b = rb(V, 11); o.act = ACT_LEVEL_SILENT; end
            SILENT + 2: begin
                o.shift = H_ENVELOPE;
                o.a = ra(V, 0); o.a.returned = 1'b1; o.b = rb(V, 0); o.b.returned = 1'b1;
                o.mul = mul(M_A, G_HIGH);
            end
            SILENT + 3: begin
                o.add = add(X_ENVELOPE, Y_SHIFTED, C_ZERO, WRAP); o.mul = mul(M_HOLD, G_LOW);
                o.a = wa(V, 1);
            end
            SILENT + 4: begin o.a = wa(V, 3); o.b = wb(V, 9); end
            SILENT + 5: begin
                o.a = wa(V, 5); o.b = wb(V, 10);
                o.temp = LEFT; o.temp_by = T_RETURN; o.add = keep(LEFT, add(X_TEMP, Y_PRODUCT, C_ROUND));
            end
            SILENT + 6: begin
                o.b = wb(V, 11, B_LEVEL);
                o.temp = REVERB; o.temp_by = T_RETURN; o.add = keep(REVERB, add(X_TEMP, Y_PRODUCT, C_ROUND));
            end
            SILENT + 8: begin o.a = wa(S31, 1, 1'b1); o.a.returned = 1'b1; end

            // The chorus oscillator's new position gives the two tap offsets
            // of the next frame.
            TAIL + 0: begin o.a = ra(S31, 4); o.add = add(X_A, Y_ZERO, C_ZERO, WRAP); end
            TAIL + 2: begin o.a = ra(S31, 0); o.add = add(X_A, Y_NOT_SUM, C_ONE, WRAP); end
            TAIL + 3: o.b = wb(S29, 11);
            TAIL + 4: begin o.a = ra(S31, 2); o.add = add(X_A, Y_SUM, C_ZERO, WRAP); end
            TAIL + 7: o.b = wb(S29, 10);
            default: begin end
        endcase
        return o;
    endfunction
endpackage
