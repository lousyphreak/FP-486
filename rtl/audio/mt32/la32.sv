// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-MT32, Copyright (C) 2024-2026 nukeykt.
//
// Roland LA32 synthesis chip, after Nuked-MT32's model of John McMaster's
// die decap. The chip computes 32 partials per 32 kHz sample.
//
// The core computes the next partial ahead, while it waits for the start
// pulse, from the register file, its envelope and phase state and the chip
// registers, without changing any of them. A register write that could
// change the result (an odd register-file address or a control register)
// restarts that computation. The start pulse commits the partial: the
// envelope, phase and ring state, the reset shift register, the interrupt,
// the slope registers and the output accumulators change on the start
// clock, or once the computation reaches the end, so writes made between
// two starts act exactly between those partials. PCM partials read their
// two PCM words only after the start; pcm_valid may rise in the start clock
// itself. busy covers the clocks from an accepted start to the commit.
//
// The computation steps through a fixed schedule of fabric clocks: 20 clocks
// (21 with ring modulation) for a synthesized partial and 6 for a PCM
// partial up to its PCM reads. From the start clock a PCM partial then takes
// 6 clocks (7 when interpolated or ring modulated) when each PCM word comes
// in the clock it is requested. Each clock performs at most a table read
// with an add, a multiplier product or two adds. One exponent unit, one log-sine
// port, one envelope unit and one read port of register row 5 serve their
// users in turn. The clock after partial 31 clamps the accumulators.
module la32 (
    input  wire        clk, reset,
    // 1 MiB PCM ROM (CM-32L, LAPC-I). Otherwise the ROM has 512 KiB and the
    // upper half reads as zero without a request.
    input  wire        pcm_1mib,
    input  wire        start,
    output wire        busy,
    output logic [4:0] partial,
    // CPU writes, at most one per clock, only while not busy.
    input  wire        reg_write,
    input  wire [8:0]  reg_address,
    input  wire [7:0]  reg_wdata,
    output logic       irq,
    output logic [7:0] irq_status,
    // PCM words: pcm_data[7:0] is the byte at pcm_address (always even),
    // pcm_data[15:8] the next one. pcm_valid holds with a steady address
    // until pcm_ready, which may come on the same clock.
    output wire         pcm_valid,
    output wire  [19:0] pcm_address,
    input  wire         pcm_ready,
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire  [15:0] pcm_data,       // bit 15 is not used
    /* verilator lint_on UNUSEDSIGNAL */
    // Clamped accumulators of the last complete sample: channels 2, 3, 6, 7.
    output logic signed [15:0] dry [4]
);
    import la32_tables::*;

    typedef enum logic [4:0] {
        CLEAR, S0, S1, S2, S3, S3B, S4, PW, P1, P2, P3, P4, PMODE,
        Y5, Y6, Y7, Y7B, Y8, Y9, Y10, Y11, Y12, Y13, Y14, Y15, MIX, RING, FINAL
    } state_t;
    typedef enum logic [1:0] {F_NONE, F_W1, F_W2, F_DONE} fetch_t;

    (* max_fanout = 64 *) state_t state;
    logic accepted;
    logic sample_done;        // the accumulators hold a complete sample,
    logic [1:0] emit;         // which leaves them one channel per clock
    assign busy = accepted || state == CLEAR || sample_done;
    wire go = accepted || start;

    // Many datapath values keep the reference's width, and a step reads only
    // some of their bits.
    /* verilator lint_off UNUSEDSIGNAL */
    // CPU-visible registers. reg_1c2 has no function in the model.
    logic [7:0] reg_1c0, reg_1c1, reg_1c3, data_low;
    // The register file, one LUT RAM per row, and the envelope and phase
    // state (ram2 in the reference).
    logic [15:0] rf0 [32], rf1 [32], rf2 [32], rf3 [32], rf4 [32], rf5 [32];
    // The replay can load a starting state here.
    logic [25:0] env0 [32] /* verilator public_flat_rw */;
    logic [25:0] env1 [32] /* verilator public_flat_rw */;
    logic [25:0] phase_ram [32] /* verilator public_flat_rw */;
    logic [4:0] clear_index;

    // Committed state.
    logic [7:0] w46;
    logic [14:0] w186, w187, w188;
    logic int_state;
    logic signed [23:0] acc [4];
    logic signed [17:0] prev;

    // Operands of the partial.
    logic [15:0] r0, r1, r2, r3, ctrl;
    logic [25:0] a0, a1, ph_old;
    logic [15:0] row5;
    logic [14:0] load1, load2, load3;
    logic [7:0] w46n;
    logic [25:0] env_rate;
    logic [26:0] env_sum;
    logic [25:0] tvv0, tvv1, phase;
    logic status0, status1, sign_flip;
    logic [14:0] slope_sum;
    logic [14:0] slope_t5;
    wire wave = ctrl[7], mode = ctrl[6], ring = ctrl[5];

    // PCM path.
    logic [19:0] wa1, wa2;
    fetch_t fetch;
    logic s1_have, s2_have;
    logic [14:0] s1, s2;      // bit 15 of a PCM word is not used
    logic end1, end2;
    logic [13:0] t27, t22;

    // Synthesis path, named after the reference.
    logic [14:0] t3, t8, t11;
    logic [12:0] t12;         // bit 13 of the reference's value is always set
    logic [13:0] t5, t9, t30, t32, t34, t50, t52, t53, t56, t46, t48, m1;
    logic [12:0] t31;
    logic t14c, w467;
    logic [15:0] l1;
    logic [16:0] l2;
    logic [16:0] l3, l4;
    logic [18:0] l3w, l4w;
    logic w403, w408, w404, w409;
    logic signed [21:0] m2, m4, t42, mo1, mo2, mr5, mr6, ot1;
    logic signed [20:0] m3, m5;

    // Output.
    logic signed [17:0] prev_n;
    logic signed [23:0] accb_oo;

    // ---------------------------------------------------------------------
    // Combinational helpers.

    // Shift register of envelope resets (w46 in the reference).
    function automatic logic [7:0] next_w46(input logic [4:0] i, input logic [7:0] c0, c1,
                                            input logic [15:0] pitch, input logic [7:0] w);
        logic w49, w50, w51, w52, w53, w64, w65, w66, w70, w63, bit_in;
        logic [1:0] w47, w48;
        w50 = c0[{i[4:3], 1'b0}];
        w49 = c0[{i[4:3], 1'b1}];
        case (c1[5:4])
            2'd0: begin w51 = !w50; w52 = !w49; w53 = 1'b1; end
            2'd1: begin w51 = !c1[2]; w52 = !c1[3]; w53 = i[4:3] == 2'b00; end
            2'd2: begin w51 = !c1[2]; w52 = !c1[3]; w53 = !i[3]; end
            default: begin w51 = c1[2]; w52 = !(c1[2] ^ c1[3]); w53 = !i[4]; end
        endcase
        w47 = w53 ? 2'd3 : c1[3:2];
        w48 = w49 ? 2'd0 : w47 ^ 2'd3;
        w65 = i[1] || i[0];
        w66 = i[2] || i[1] || i[0];
        w64 = !((w65 && w47 == 2'd2) || w47 == 2'd3 || (i[0] && w47 == 2'd1));
        w70 = !((!w51 && w52 && i[0]) || (w51 && !w52 && w65) || (!w51 && !w52 && w66));
        w63 = !((w64 && !w53) || (w70 && w53));
        case (w48)
            2'd0: bit_in = pitch[15:12] == 4'hf;
            2'd1: bit_in = w[1];
            2'd2: bit_in = w[3];
            default: bit_in = w[7];
        endcase
        return w63 ? w : {w[6:0], bit_in};
    endfunction

    // Wave bank mask of a PCM wave configuration (w271 in the reference).
    function automatic logic [6:0] bank_mask(input logic [2:0] cfg);
        logic w278, w283, w284;
        {w284, w283, w278} = cfg;
        return {!(w284 && w283 && w278), !(w284 && w283), !(w284 && w278) && !(w284 && w283),
                !w284, !(w283 && w278) && !w284, !(w284 || w283), !w278 && !(w284 || w283)};
    endfunction

    // a + b + 1 keeping only a carry-out result (the reference's
    // "x = c ? x & 0x3fff : 0" pattern).
    function automatic logic [13:0] add1_carry(input logic [13:0] a, b);
        logic [14:0] s;
        s = {1'b0, a} + {1'b0, b} + 15'd1;
        return s[14] ? s[13:0] : 14'd0;
    endfunction

    // The envelope (tva/tvf) step: new state and stop status.
    function automatic logic [26:0] envelope(input logic [26:0] sum, input logic [15:0] r,
                                             input logic reset_env, input logic is_tvf,
                                             input logic [3:0] tvf_init);
        logic cmp, neg, stop, status;
        logic [25:0] value;
        cmp = sum[25:18] >= r[15:8];
        neg = r[7] && r[6:0] != 0;
        stop = neg ? (!sum[26] || !cmp) : (sum[26] || cmp);
        status = !reset_env && r[6:0] != 0 && stop;
        if (reset_env) value = {is_tvf ? tvf_init : 4'd0, 6'd0, sum[15:0]};
        else if (status) value = {r[15:8], 18'd0};
        else value = sum[25:0];
        return {status, value};
    endfunction

    // The envelope rate: calc_pow(r << 9), negated for a falling envelope.
    // Only eight exponent table entries (POW[64 * k]) are reachable.
    function automatic logic [11:0] envelope_pow(input logic [2:0] k);
        case (k)
            3'd0: return 12'h000; 3'd1: return 12'h173; 3'd2: return 12'h307; 3'd3: return 12'h4c0;
            3'd4: return 12'h6a1; 3'd5: return 12'h8ad; 3'd6: return 12'hae9; default: return 12'hd58;
        endcase
    endfunction

    function automatic logic [25:0] envelope_step(input logic [15:0] r);
        logic [27:0] shifted;
        shifted = 28'({1'b1, envelope_pow(r[2:0])}) << r[6:3];
        if (r[6:0] == 0) return 26'd0;
        return r[7] ? {7'h7f, ~shifted[27:9]} : {7'd0, shifted[27:9]};
    endfunction

    // 8-entry ring modulation (t44) table.
    function automatic logic [7:0] ring_level(input logic [2:0] k);
        case (k)
            3'd0: return 8'd127; 3'd1: return 8'd64; 3'd2: return 8'd48; 3'd3: return 8'd32;
            3'd4: return 8'd20; 3'd5: return 8'd12; 3'd6: return 8'd8; default: return 8'd4;
        endcase
    endfunction

    function automatic logic signed [15:0] clamp16(input logic signed [23:0] v);
        if (v > 24'sd32767) return 16'sd32767;
        if (v < -24'sd32768) return -16'sd32768;
        return v[15:0];
    endfunction

    // Sign-extended 14 x 8 product (mul in the reference).
    function automatic logic signed [21:0] mul(input logic [13:0] a, input logic [7:0] b);
        return $signed(a) * $signed(b);
    endfunction

    // ---------------------------------------------------------------------
    // The exponent and log-sine tables, one block RAM each.
    (* rom_style = "block" *) logic [15:0] pow_rom [0:511];
    (* rom_style = "block" *) logic [12:0] logsin_rom [0:511];
    initial for (int k = 0; k < 512; k++) begin
        pow_rom[k] = POW[k];
        logsin_rom[k] = LOGSIN[k];
    end

    // Exponent unit (calc_pow, optionally inverted): a table read, then the
    // slope and the shift. A request in clock c for result u is ready in
    // pw[u] in c + 2, and holds until the next request for u.
    logic pow_go, pow_unit, pow_inv;
    logic [15:0] pow_arg;
    logic [15:0] pow_q;
    logic [3:0] pow_hi;
    logic [2:0] pow_lo;
    logic pow_v, pow_unit1, pow_inv1;
    logic [19:0] pw [2];
    wire [12:0] pow_p = {1'b1, pow_q[11:0] + 12'((7'(pow_q[15:12]) * 7'(pow_lo)) >> 3)};
    wire [27:0] pow_shifted = 28'(pow_p) << pow_hi;
    always_ff @(posedge clk) begin
        pow_q <= pow_rom[pow_arg[11:3]];
        pow_v <= pow_go;
        {pow_hi, pow_lo} <= {pow_arg[15:12], pow_arg[2:0]};
        {pow_unit1, pow_inv1} <= {pow_unit, pow_inv};
        if (pow_v) pw[pow_unit1] <= {1'b0, pow_shifted[27:9]} ^ {20{pow_inv1}};
    end
    wire [19:0] pw_a = pw[0], pw_b = pw[1];

    // Log-sine reads. A read in clock c is in ls_q from c + 1 and moves to
    // ls_prev with the next read.
    logic ls_go;
    logic [8:0] ls_addr;
    logic [12:0] ls_q, ls_prev;
    always_ff @(posedge clk) if (ls_go) begin
        ls_q <= logsin_rom[ls_addr];
        ls_prev <= ls_q;
    end

    // ---------------------------------------------------------------------
    // Values the steps read.
    wire [4:0] i = partial;
    // The TVA envelope in S1-S3, the TVF envelope a clock behind it.
    wire env_tvf = state == S3B;
    wire [26:0] env_next = envelope(env_sum, env_tvf ? r2 : r0, w46n[0], env_tvf, reg_1c3[7:4]);
    wire [13:0] t10 = tvv0[25:12], t17 = tvv1[25:12];
    wire [17:0] ph = phase[25:8];
    wire [6:0] mask_a = bank_mask(ctrl[14:12]);
    wire [6:0] mask_b = mode ? mask_a : bank_mask(ctrl[10:8]);
    wire stop_b = mode ? ctrl[15] : ctrl[11];
    wire [17:0] ph2 = mode ? ph + 18'd1 : ph;
    wire [7:0] base_h = r1[15:8], base_l = r1[7:0];
    wire [7:0] base2 = mode ? base_h : base_l;
    wire end_a = |(ph[17:11] & mask_a) && !ctrl[15];
    wire end_b = |(ph2[17:11] & mask_b) && !stop_b;
    wire [19:0] wa1_next = {base_h[7], (mask_a & base_h[6:0]) | (~mask_a & ph[17:11]), ph[10:0], 1'b0};
    wire [19:0] wa2_next = {base2[7], (mask_b & base2[6:0]) | (~mask_b & ph2[17:11]), ph2[10:0], 1'b0};
    wire [6:0] interp = phase[7:1];

    // Sign flip of the partial (from slot i + 2).
    wire [4:0] slot = i + 5'd2;
    wire w60 = slot[4:1] != 0;
    wire w61 = !slot[4] || slot[3:1] == 0;
    wire w59 = !((w60 && w61) || !reg_1c1[5] || !reg_1c1[4]);
    wire w62 = slot[2] ^ slot[1];
    wire sign_flip_next = !((w59 || w62) && (!w59 || slot[1]));

    // PCM words to exponents.
    wire [13:0] s1d = end1 ? 14'd0 : reg_1c1[6] ? {s1[14], s1[6:0], s1[13:8]} :
                      (s1[5:0] != 0 ? 14'h2000 : 14'd0);
    wire [13:0] s2d = end2 ? 14'd0 : reg_1c1[6] ? {s2[14], s2[6:0], s2[13:8]} :
                      (s2[5:0] != 0 ? 14'h2000 : 14'd0);
    wire [14:0] t23 = {1'b0, s1d} + {1'b0, t27} + 15'd1;
    wire [14:0] t25 = {1'b0, s2d} + {1'b0, mode ? t27 : t22} + 15'd1;
    wire [13:0] t24 = t23[14] ? t23[13:0] : 14'd0;
    wire [13:0] t26 = t25[14] ? t25[13:0] : 14'd0;
    wire zero1 = (t23[13:11] == 0 || !t23[14]) && mode;
    wire zero2 = t25[13:11] == 0 || !t25[14];

    // Synthesis path combinational terms.
    wire [15:0] l1_next = ~phase[18:3];
    wire [13:0] t18 = (ring && i[0]) ? 14'h3ffe : {w188[14:2], 1'b0};
    wire [13:0] t4 = t3[14] ? (t3[13] ? 14'h3fff : {1'b1, t3[12:0]}) : (t3[13] ? {1'b0, t3[12:0]} : 14'd0);
    wire [13:0] t9_next = t8[14] ? (t8[13] ? 14'h3fff : {1'b1, t8[12:0]}) : (t8[13] ? {1'b0, t8[12:0]} : 14'd0);
    // In Y7 the reads of S4 and Y6, in Y11 that of Y10, in Y12 those of Y10
    // and Y11.
    wire [12:0] ls1 = ls_prev, ls2 = ls_q, ls3 = ls_prev, ls4 = ls_q;
    wire w326 = l2[16];
    wire w417 = !w326 && !w403, w402 = w326 || !w403;
    wire w419 = w326 && !w408, w407 = !(w326 && w408);
    wire w418 = !w326 && !w404, w429 = w326 || !w404;
    wire w413 = w326 && !w409, w430 = !(w326 && w409);
    wire [13:0] ls3x = {1'b1, ~ls3}, ls4x = {1'b1, ~ls4};
    wire [13:0] t40 = w419 ? 14'h3fff : w417 ? {1'b1, ~ls_q} : (!w407 || !w402) ? {~ls_q, 1'b0} : 14'd0;
    wire [13:0] t55 = (!(w429 && w430) ? ls4x : 14'd0) | (!(w402 && w407) ? ls3x : 14'd0) |
                      (((w417 && w418) || (w419 && w413)) ? 14'h3fff : 14'd0);
    wire [13:0] t48_next = w413 ? ls4x : ((!(w430 && w429) ? {~ls4, 1'b0} : 14'd0) | (w418 ? 14'h3fff : 14'd0));
    wire [7:0] t44 = ring_level(ctrl[15:13]) ^ {8{w326}};
    wire w352 = !(m5[20] ^ m4[21]);
    wire w354 = !(w352 && !l4w[18]) && m5[19];
    wire w355 = !(l3w[18] || m3[19]);
    wire [13:0] t45 = w326 ? {1'b1, w354 ? l4w[17:14] : 4'd0, l4w[13:5]}
                           : {1'b0, w355 ? l3w[17:14] : 4'hf, l3w[13:5]};
    wire [31:0] t42u = 32'(t42);
    wire [31:0] t42n = ~t42u;
    wire [13:0] t43 = {(t42u[31:15] == 0) ? t42n[14:11] : 4'd0, t42n[10:1]};
    wire w464 = w326 ? (w467 ^ !l4[11]) : (w467 ^ !l3[11]);
    wire [14:0] t47 = {1'b0, t46} + {1'b0, t48} + 15'd1;
    wire [13:0] t49 = t47[14] ? t47[13:0] : 14'd0;
    wire t47_zero = t47[13:11] == 0 || !t47[14];

    // The output stage: two exponent results to a sample, ring modulation,
    // pan and the accumulators.
    wire signed [14:0] ot4 = pw_a[19:5], ot3 = pw_b[19:5];
    wire signed [17:0] oo_sum = 18'(ot3) + 18'(ot4 >>> 1) + 18'(ot4[0]);
    wire [7:0] ot8 = {oo_sum[13], oo_sum[13:7]};
    wire signed [17:0] oo_ring = 18'(mr5 >>> 6) + 18'(mr6 >>> 13);
    wire signed [17:0] oo_mode = 18'(mo1 >>> 7) + 18'(mo2 >>> 7);
    wire signed [17:0] oo_now = state == RING ? oo_ring : state == PMODE ? oo_mode : oo_sum;
    // 0x49, 0x24 and 0x12 for control bits 2, 1 and 0.
    wire [7:0] pan = {1'b0, ctrl[2], ctrl[1], ctrl[0], ctrl[2], ctrl[1], ctrl[0], ctrl[2]};
    wire accumulate = !(ring && !i[0]) && ctrl[4];
    wire [1:0] acc_a = sample_done ? emit : {1'b0, ctrl[3]}, acc_b = ctrl[3] ? 2'd3 : 2'd2;
    wire signed [23:0] ot1_7 = 24'(ot1 >>> 7);
    // ot2 = oo + (~ot1 >> 7) + ((~ot1 >> 6) & 1) = oo - (ot1 >> 7) - ot1[6]
    wire signed [23:0] acc_a_next = acc[acc_a] + ot1_7;
    wire signed [23:0] acc_b_next = accb_oo - ot1_7 - 24'(ot1[6]);

    // Slope registers (row 5) for partials 1-3 of each group of eight, and the
    // slope reload at partial 7.
    wire [4:0] prev_i = i - 5'd1;
    wire [4:0] slope_read = {prev_i[4:3], 1'b0, prev_i[1:0]};
    wire [4:0] slope_write = {i[4:3], 1'b1, i[1:0]};
    wire [4:0] load_base = {i[4] ^ i[3], !i[3], 3'b100};
    wire [14:0] slope_c1 = i[2:0] == 3'd1 ? w186 : i[2:0] == 3'd2 ? w187 : w188;
    wire [15:0] slope_t4 = {slope_sum[14] ? 8'h00 : 8'hff, slope_sum[13:6]};
    wire slope_partial = i[2:0] >= 3'd1 && i[2:0] <= 3'd3;
    wire load_partial = i[2:0] == 3'd7;
    // Row 5 reads: the slope entry in S0, or the three reload values in S0-S2.
    wire [4:0] row5_read = slope_partial ? slope_read : load_base | (state == S0 ? 5'd1 : state == S1 ? 5'd2 : 5'd3);

    // ---------------------------------------------------------------------
    // Table and exponent requests, decoded from the state.
    always_comb begin
        pow_go = 1'b0;
        pow_unit = 1'b0;
        pow_arg = r3;
        pow_inv = 1'b0;
        ls_go = 1'b0;
        ls_addr = 9'd0;
        case (state)
            S1: pow_go = 1'b1;
            S4: begin
                ls_go = !wave;
                ls_addr = l1_next[14] ? l1_next[13:5] : ~l1_next[13:5];
            end
            P1: begin
                pow_go = s1_have;
                pow_arg = {t24, 2'b00};
                pow_inv = !zero1 && (sign_flip ^ s1[7]);
            end
            P2: begin
                pow_go = s2_have;
                pow_unit = 1'b1;
                pow_arg = {t26, 2'b00};
                pow_inv = !zero2 && (sign_flip ^ s2[7]);
            end
            Y6: begin
                pow_go = 1'b1;
                pow_arg = {1'b1, t12[12:0], 2'b00};
                ls_go = 1'b1;
                ls_addr = t12[12:10] == 0 ? t12[9:1] : 9'h1ff;
            end
            Y7: begin
                pow_go = 1'b1;
                pow_unit = 1'b1;
                pow_arg = {2'b11, t14c ? ~t5[11:0] : ~t12[11:0], 2'b11};
            end
            Y10: begin ls_go = 1'b1; ls_addr = l3[10] ? ~l3[9:1] : l3[9:1]; end
            Y11: begin ls_go = 1'b1; ls_addr = l4[10] ? ~l4[9:1] : l4[9:1]; end
            Y13: begin
                pow_go = 1'b1;
                pow_arg = {t56, 2'b00};
                pow_inv = sign_flip ^ (w467 ^ w326);
            end
            Y14: begin
                pow_go = 1'b1;
                pow_unit = 1'b1;
                pow_arg = {t49, 2'b00};
                pow_inv = !t47_zero && (sign_flip ^ !w464);
            end
            default: ;
        endcase
    end

    // ---------------------------------------------------------------------
    // PCM reads after the start: the word at wa1, then the word at wa2.
    wire fetch_begin = state == PW && go && fetch == F_NONE;
    fetch_t fetch_now;
    assign fetch_now = fetch_begin ? F_W1 : fetch;
    assign pcm_address = fetch_now == F_W2 ? wa2 : wa1;
    assign pcm_valid = (fetch_now == F_W1 && (pcm_1mib || !wa1[19])) ||
                       (fetch_now == F_W2 && (pcm_1mib || !wa2[19]));
    wire fetch_step = !pcm_valid || pcm_ready;

    // ---------------------------------------------------------------------
    // Register file and state memories (LUT RAM, one write port each).
    wire clearing = state == CLEAR;
    wire commit = state == FINAL && go;
    wire cpu_reg = reg_write && !busy && reg_address[8:6] != 3'b111 && reg_address[0];
    wire [15:0] cpu_word = {reg_wdata, data_low};
    wire [4:0] cpu_index = reg_address[5:1];
    always_ff @(posedge clk) begin
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd0)) rf0[clearing ? clear_index : cpu_index] <= clearing ? 16'd0 : cpu_word;
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd1)) rf1[clearing ? clear_index : cpu_index] <= clearing ? 16'd0 : cpu_word;
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd2)) rf2[clearing ? clear_index : cpu_index] <= clearing ? 16'd0 : cpu_word;
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd3)) rf3[clearing ? clear_index : cpu_index] <= clearing ? 16'd0 : cpu_word;
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd4)) rf4[clearing ? clear_index : cpu_index] <= clearing ? 16'd0 : cpu_word;
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd5) || (commit && slope_partial))
            rf5[clearing ? clear_index : commit ? slope_write : cpu_index] <=
                clearing ? 16'd0 : commit ? {1'b0, slope_t5} : cpu_word;
        if (clearing || commit) env0[clearing ? clear_index : i] <= clearing ? 26'd0 : tvv0;
        if (clearing || commit) env1[clearing ? clear_index : i] <= clearing ? 26'd0 : tvv1;
        if (clearing || commit) phase_ram[clearing ? clear_index : i] <= clearing ? 26'd0 : phase;
    end

    // A write that may change the partial being computed restarts it.
    wire restart = reg_write && !busy && (reg_address[0] || reg_address[8:6] == 3'b111);

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= CLEAR;
            clear_index <= 5'd0;
            accepted <= 1'b0;
            sample_done <= 1'b0;
            emit <= '0;
            partial <= 5'd0;
            {reg_1c0, reg_1c1, reg_1c3, data_low} <= '0;
            w46 <= 8'd0;
            {w186, w187, w188} <= '0;
            int_state <= 1'b0;
            irq_status <= 8'd0;
            acc <= '{default: '0};
            dry <= '{default: '0};
            prev <= '0;
            fetch <= F_NONE;
        end else begin
            if (start) accepted <= 1'b1;
            row5 <= rf5[row5_read];
            if (sample_done) begin
                dry[emit] <= clamp16(acc[acc_a]);
                acc[acc_a] <= '0;
                emit <= emit + 1'b1;
                sample_done <= emit != 2'd3;
            end
            // CPU writes, between partials.
            if (reg_write && !busy) begin
                if (reg_address[8:6] == 3'b111) begin
                    case (reg_address[1:0])
                        2'd0: reg_1c0 <= reg_wdata;
                        2'd1: reg_1c1 <= reg_wdata;
                        2'd3: reg_1c3 <= reg_wdata & 8'hf3;
                        default: ;
                    endcase
                end else if (!reg_address[0]) data_low <= reg_wdata;
                else int_state <= 1'b0;
            end

            if (fetch_now == F_W1 && fetch_step) begin
                s1 <= pcm_valid ? pcm_data[14:0] : 15'd0;
                s1_have <= 1'b1;
                fetch <= F_W2;
            end else if (fetch_now == F_W2 && fetch_step) begin
                s2 <= pcm_valid ? pcm_data[14:0] : 15'd0;
                s2_have <= 1'b1;
                fetch <= F_DONE;
            end else begin
                fetch <= fetch_now;
            end

            case (state)
                CLEAR: begin
                    clear_index <= clear_index + 1'b1;
                    if (&clear_index) state <= S0;
                end
                S0: begin
                    r0 <= rf0[i];
                    r1 <= rf1[i];
                    r2 <= rf2[i];
                    r3 <= rf3[i];
                    ctrl <= rf4[i];
                    a0 <= env0[i];
                    a1 <= env1[i];
                    ph_old <= phase_ram[i];
                    s1_have <= 1'b0;
                    s2_have <= 1'b0;
                    fetch <= F_NONE;
                    state <= S1;
                end
                S1: begin
                    w46n <= next_w46(i, reg_1c0, reg_1c1, r3, w46);
                    env_rate <= envelope_step(r0);
                    load1 <= row5[14:0];
                    slope_sum <= {1'b0, ~slope_c1[14:1]} + {1'b0, row5[15:3], 1'b0} + 15'd1;
                    t3 <= {1'b0, r1[7:0], 6'd0} + {1'b0, w186[14:2], 1'b0};
                    t8 <= {1'b0, r1[15:8], 6'd0} + {1'b0, w187[14:2], 1'b0};
                    sign_flip <= sign_flip_next;
                    state <= S2;
                end
                S2: begin
                    env_sum <= {1'b0, a0} + {1'b0, env_rate};
                    env_rate <= envelope_step(r2);
                    load2 <= row5[14:0];
                    slope_t5 <= 15'({1'b0, slope_c1} + slope_t4 + 16'(slope_sum[14]));
                    t5 <= {2'b10, t4[13:2]};
                    t9 <= t9_next;
                    state <= S3;
                end
                S3: begin
                    {status0, tvv0} <= env_next;
                    env_sum <= {1'b0, a1} + {1'b0, env_rate};
                    load3 <= row5[14:0];
                    phase <= w46n[0] ? 26'd0 : ph_old + 26'(pw_a[18:0]);
                    state <= S3B;
                end
                S3B: begin
                    {status1, tvv1} <= env_next;
                    state <= S4;
                end
                S4: begin
                    if (wave) begin
                        end1 <= end_a;
                        end2 <= end_b;
                        wa1 <= wa1_next;
                        wa2 <= wa2_next;
                        t27 <= add1_carry(t10, 14'h3ffe);
                        t22 <= add1_carry(t17, 14'h3ffe);
                        state <= PW;
                    end else begin
                        t11 <= {1'b0, t9} + {1'b0, t10};
                        t30 <= add1_carry(t17, t18);
                        m1 <= {phase[18], phase[18], phase[17:6]};
                        l1 <= l1_next;
                        w467 <= mode && (l1_next[15] ^ l1_next[14]);
                        state <= Y5;
                    end
                end

                // PCM partials: wait for the start, then the two words.
                PW: if (go) state <= P1;
                P1: if (s1_have) state <= P2;
                P2: if (s2_have) state <= P3;
                P3: begin
                    mo1 <= mul(pw_a[19:6], {1'b0, ~interp});
                    state <= mode ? P4 : MIX;
                end
                P4: begin
                    mo2 <= mul(pw_b[19:6], {1'b0, interp});
                    state <= PMODE;
                end

                // Synthesized partials.
                Y5: begin
                    t31 <= (t11[13] || t11[14]) ? 13'h1fff : t11[12:0];
                    if (!t11[14] && !t11[13]) t12 <= 13'h0000;
                    else if (t11[14] || t11[13:10] == 4'hf) t12 <= 13'h1bff;
                    else t12 <= t11[12:0];
                    if (!t11[14] && !t11[13]) t14c <= ({1'b0, t5 ^ 14'h3fff} + 15'h2000 + 15'd1) >> 14 != 0;
                    else if (t11[14] || t11[13:10] == 4'hf) t14c <= ({1'b0, t5 ^ 14'h3fff} + 15'h3bff + 15'd1) >> 14 != 0;
                    else t14c <= ({1'b0, t5 ^ 14'h3fff} + {2'b01, t11[12:0]} + 15'd1) >> 14 != 0;
                    state <= Y6;
                end
                Y6: begin
                    t32 <= add1_carry(t30, {t31, 1'b0});
                    state <= Y7;
                end
                Y7: begin
                    t34 <= add1_carry(mode ? {1'b1, ~ls1} : 14'h3fff, t32);
                    t50 <= add1_carry({ctrl[12:8] != 0, ctrl[12:8], 8'd0}, {1'b1, ~ls2});
                    state <= Y7B;
                end
                Y7B: state <= Y8;
                Y8: begin
                    m2 <= mul(m1, {1'b0, pw_a[10:4]});
                    m3 <= 21'(mul(m1, {1'b0, pw_a[17:11]}));
                    l2 <= {1'b0, l1} + {2'b0, pw_b[18:4]} + 17'h10001;
                    t52 <= add1_carry(t50, t34);
                    state <= Y9;
                end
                Y9: begin
                    m4 <= mul(l2[16:3], {1'b0, pw_a[10:4]});
                    m5 <= 21'(mul(l2[16:3], {1'b0, pw_a[17:11]}));
                    l3 <= {1'b0, m2[21], m2[21], m2[21:8]} + {1'b0, m3[16:1]};
                    l3w <= {1'b0, {4{m2[21]}}, m2[21:8]} + {1'b0, m3[18:1]};
                    state <= Y10;
                end
                Y10: begin
                    l4 <= {1'b0, m4[21], m4[21], m4[21:8]} + {1'b0, m5[16:1]};
                    l4w <= {1'b0, {4{m4[21]}}, m4[21:8]} + {1'b0, m5[18:1]};
                    w403 <= !(l3[16] || l3[15:10] != 0 || m3[20:17] != 0);
                    w408 <= (l3[16] || (m3[20] ^ m2[21])) && m3[20:17] == 4'hf && l3[15:10] == 6'h3f;
                    state <= Y11;
                end
                Y11: begin
                    w404 <= !(l4[16] || l4[15:10] != 0 || m5[20:17] != 0);
                    w409 <= (l4[16] || (m5[20] ^ m4[21])) && m5[20:17] == 4'hf && l4[15:10] == 6'h3f;
                    t53 <= add1_carry(t52, t40);
                    t42 <= mul(t45, t44);
                    state <= Y12;
                end
                Y12: begin
                    t56 <= add1_carry(t34, t55);
                    t48 <= t48_next;
                    t46 <= add1_carry(t53, t43);
                    state <= Y13;
                end
                Y13: state <= Y14;
                Y14: state <= Y15;
                Y15: state <= MIX;

                // Output: ring modulation and the pan product.
                MIX: begin
                    prev_n <= oo_sum;
                    if (ring) begin
                        mr5 <= mul(prev[13:0], ot8);
                        mr6 <= mul(prev[13:0], {1'b0, oo_sum[6:0]});
                        state <= RING;
                    end else begin
                        state <= FINAL;
                    end
                end
                RING: begin
                    state <= FINAL;
                end
                PMODE: begin
                    prev_n <= oo_mode;
                    state <= FINAL;
                end

                // Commit when started.
                FINAL: if (go) begin
                    accepted <= 1'b0;
                    w46 <= w46n;
                    prev <= prev_n;
                    if (!int_state) begin
                        if (status0) {int_state, irq_status} <= {1'b1, 3'b100, i};
                        else if (status1) {int_state, irq_status} <= {1'b1, 3'b101, i};
                        else if (wave && end1) {int_state, irq_status} <= {1'b1, 3'b000, i + 5'd1};
                        else if (wave && end2) {int_state, irq_status} <= {1'b1, 3'b001, i + 5'd1};
                    end
                    if (load_partial) begin
                        w186 <= load1;
                        w187 <= load2;
                        w188 <= load3;
                    end
                    sample_done <= &i;
                    if (accumulate) begin
                        acc[acc_a] <= acc_a_next;
                        if (ctrl[2:0] != 3'd7) acc[acc_b] <= acc_b_next;
                    end
                    partial <= partial + 1'b1;
                    state <= S0;
                end
                default: state <= S0;
            endcase

            // The pan product of the sample, from the state that sets oo.
            if (state == MIX || state == RING || state == PMODE) begin
                ot1 <= mul(oo_now[13:0], pan);
                accb_oo <= acc[acc_b] + 24'(oo_now);
            end

            if (restart && state != CLEAR) state <= S0;
        end
    end

    assign irq = int_state;

`ifndef SYNTHESIS
    // The partial's output sample (oo in the reference), only for the replay
    // test, which compares it with the reference trace.
    logic signed [17:0] oo;
    always_ff @(posedge clk)
        if (!reset && (state == RING || state == PMODE || (state == MIX && !ring))) oo <= oo_now;
`endif
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
