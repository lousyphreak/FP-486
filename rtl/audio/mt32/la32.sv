// Roland LA32 synthesis chip, after Nuked-MT32's model of John McMaster's
// die decap. The chip computes 32 partials per 32 kHz sample. Each start
// pulse computes the next partial, from its register file entry, its
// envelope and phase state and, for PCM partials, two 16-bit words of the
// PCM ROM. A start is accepted only while the core is idle, and register
// writes are applied only while it is idle, so writes made between two
// partials act exactly between them however long the PCM reads take.
//
// The partial steps through a fixed schedule of fabric clocks. A shared
// exponent unit (three clocks), log-sine table (two clocks) and 14 x 8
// multiplier (three clocks) deliver their results into named registers, and
// every step reads only results that earlier steps requested at least that
// many clocks before. The two PCM reads wait for the ROM port. From start to
// idle a synthesized partial takes 37 to 45 clocks and a PCM partial 20 to 30
// clocks plus the PCM wait; 97.7 clocks per partial keep real time at 100 MHz.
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
    output logic        pcm_valid,
    output logic [19:0] pcm_address,
    input  wire         pcm_ready,
    input  wire  [15:0] pcm_data,
    // Clamped accumulators of the last complete sample: channels 2, 3, 6, 7.
    output logic signed [15:0] dry [4]
);
    import la32_tables::*;

    typedef enum logic [6:0] {
        CLEAR, IDLE, READ, SHIFT, ISSUE_TVF, ISSUE_PITCH, TVA_SUM, TVA_DONE, PHASE, WAVE,
        P1, P2, P3, P4, P5, P6, P7, P8, P9, P10,
        Y1, Y2, Y3, Y4, Y5, Y6, Y7, Y8, Y9, Y10, Y11, Y12, Y13, Y14, Y15, Y16, Y17, Y18,
        Y19, Y20, Y21,
        MIX, RING1, RING2, RING3, RING4, RING5, PAN, PAN1, PAN2, ACC, ACC2,
        SLOPE0, SLOPE1, SLOPE2, LOAD0, LOAD1, LOAD2, DONE
    } state_t;
    typedef enum logic [2:0] {PD_TVA, PD_TVF, PD_PITCH, PD_W1, PD_W2, PD_P1, PD_P2} pow_dest_t;
    typedef enum logic [1:0] {LD_1, LD_2, LD_3, LD_4} ls_dest_t;
    typedef enum logic [3:0] {MD_O1, MD_O2, MD_R5, MD_R6, MD_M2, MD_M3, MD_M4, MD_M5, MD_T42, MD_PAN} mul_dest_t;

    (* max_fanout = 64 *) state_t state;
    assign busy = state != IDLE;

    // Many datapath values keep the reference's width, and a step reads only
    // some of their bits.
    /* verilator lint_off UNUSEDSIGNAL */
    // CPU-visible registers. reg_1c2 has no function in the model.
    logic [7:0] reg_1c0, reg_1c1, reg_1c3, data_low;
    // The register file, one LUT RAM per row, and the envelope and phase
    // state (ram2 in the reference).
    logic [15:0] rf0 [32], rf1 [32], rf2 [32], rf3 [32], rf4 [32], rf5 [32];
    // The replay loads the reference's (uninitialized) starting state here.
    logic [25:0] env0 [32] /* verilator public_flat_rw */;
    logic [25:0] env1 [32] /* verilator public_flat_rw */;
    logic [25:0] phase_ram [32] /* verilator public_flat_rw */;
    logic [4:0] clear_index;

    logic [7:0] w46;
    logic [14:0] w186, w187, w188;
    logic int_state;
    logic signed [23:0] acc [4];

    // Partial operands.
    logic [15:0] r0, r1, r2, r3, ctrl;
    logic [25:0] a0, a1, ph_old;
    logic [26:0] sum0, sum1;
    logic [25:0] tvv0, tvv1, phase;
    logic status0, status1, sign_flip;
    wire wave = ctrl[7], mode = ctrl[6], ring = ctrl[5];

    // Exponent unit results (calc_pow, optionally inverted).
    logic [19:0] pw_tva, pw_tvf, pw_pitch, pw_w1, pw_w2, pw_p1, pw_p2;
    // Log-sine results.
    logic [12:0] ls1, ls2, ls3, ls4;
    // Multiplier results.
    logic signed [21:0] mo1, mo2, mr5, mr6, m2, m3, m4, m5, t42, ot1;

    // PCM path.
    logic [19:0] wa2;
    logic fetch_second, fetching, s1_have, s2_have;
    logic [15:0] s1, s2;
    logic end1, end2;
    logic [13:0] t27, t22, t24, t26;
    logic zero1, zero2, sign1, sign2;

    // Synthesis path, named after the reference.
    logic [14:0] t3, t8, t11;
    logic [13:0] t5, t12, t30, t32, t34, t50, t52, t53, t56, t46, t49, t48, m1;
    logic [12:0] t31;
    logic t14c, t47_zero, w467;
    logic [15:0] l1;
    logic [16:0] l2;
    logic [16:0] l3, l4;
    logic [18:0] l3w, l4w;
    logic w403, w408, w404, w409;

    // Output.
    logic signed [17:0] oo, prev, oo_mix;
    logic signed [17:0] ot2;
    logic [15:0] slope_entry;
    logic [14:0] slope_sum;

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

    function automatic logic [25:0] envelope_step(input logic [19:0] pw, input logic [15:0] r);
        return r[6:0] == 0 ? 26'd0 : {{6{pw[19]}}, pw};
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

    // ---------------------------------------------------------------------
    // Values the steps read.
    wire [4:0] i = partial;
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

    // Synthesis path combinational terms.
    wire [15:0] l1_next = ~phase[18:3];
    wire [13:0] t18 = (ring && i[0]) ? 14'h3ffe : {w188[14:2], 1'b0};
    wire [13:0] t4 = t3[14] ? (t3[13] ? 14'h3fff : {1'b1, t3[12:0]}) : (t3[13] ? {1'b0, t3[12:0]} : 14'd0);
    wire [13:0] t9 = t8[14] ? (t8[13] ? 14'h3fff : {1'b1, t8[12:0]}) : (t8[13] ? {1'b0, t8[12:0]} : 14'd0);
    wire w326 = l2[16];
    wire w417 = !w326 && !w403, w402 = w326 || !w403;
    wire w419 = w326 && !w408, w407 = !(w326 && w408);
    wire w418 = !w326 && !w404, w429 = w326 || !w404;
    wire w413 = w326 && !w409, w430 = !(w326 && w409);
    wire [13:0] ls3x = {1'b1, ~ls3}, ls4x = {1'b1, ~ls4};
    wire [13:0] t40 = w419 ? 14'h3fff : w417 ? ls3x : (!w407 || !w402) ? {~ls3, 1'b0} : 14'd0;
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

    // The output stage: two exponent results to a sample.
    wire signed [14:0] ot4 = pw_w1[19:5], ot3 = pw_w2[19:5];
    wire signed [17:0] oo_sum = 18'(ot3) + 18'(ot4 >>> 1) + 18'(ot4[0]);
    wire [7:0] ot8 = {oo_mix[13], oo_mix[13:7]};
    // 0x49, 0x24 and 0x12 for control bits 2, 1 and 0.
    wire [7:0] pan = {1'b0, ctrl[2], ctrl[1], ctrl[0], ctrl[2], ctrl[1], ctrl[0], ctrl[2]};
    wire accumulate = !(ring && !i[0]);
    wire signed [21:0] ot1_inv = ~ot1;

    // Slope registers (row 5) for partials 1-3 of each group of eight, and the
    // slope reload at partial 7.
    wire [4:0] prev_i = i - 5'd1;
    wire [4:0] slope_read = {prev_i[4:3], 1'b0, prev_i[1:0]};
    wire [4:0] slope_write = {i[4:3], 1'b1, i[1:0]};
    wire [4:0] load_base = {i[4] ^ i[3], !i[3], 3'b100};
    wire [14:0] slope_c1 = i[2:0] == 3'd1 ? w186 : i[2:0] == 3'd2 ? w187 : w188;
    wire [15:0] slope_t4 = {slope_sum[14] ? 8'h00 : 8'hff, slope_sum[13:6]};
    wire [15:0] slope_t5 = {1'b0, slope_c1} + slope_t4 + 16'(slope_sum[14]);
    logic [4:0] rf5_raddr;
    always_comb begin
        case (state)
            LOAD0: rf5_raddr = load_base | 5'd1;
            LOAD1: rf5_raddr = load_base | 5'd2;
            LOAD2: rf5_raddr = load_base | 5'd3;
            default: rf5_raddr = slope_read;
        endcase
    end
    wire [15:0] rf5_q = rf5[rf5_raddr];

    // ---------------------------------------------------------------------
    // Shared units. Requests are decoded from the state.
    logic pow_go;
    logic [15:0] pow_arg;
    logic pow_inv;
    pow_dest_t pow_dst;
    logic ls_go;
    logic [8:0] ls_addr;
    ls_dest_t ls_dst;
    logic mul_go;
    logic [13:0] mul_a_in;
    logic [7:0] mul_b_in;
    mul_dest_t mul_dst;

    always_comb begin
        pow_go = 1'b1;
        pow_arg = 16'd0;
        pow_inv = 1'b0;
        pow_dst = PD_TVA;
        case (state)
            SHIFT: begin pow_arg = {r0[6:0], 9'd0}; pow_inv = r0[7] && r0[6:0] != 0; pow_dst = PD_TVA; end
            ISSUE_TVF: begin pow_arg = {r2[6:0], 9'd0}; pow_inv = r2[7] && r2[6:0] != 0; pow_dst = PD_TVF; end
            ISSUE_PITCH: begin pow_arg = r3; pow_dst = PD_PITCH; end
            P2: begin pow_arg = {t24, 2'b00}; pow_inv = !zero1 && (sign_flip ^ sign1); pow_dst = PD_W1; end
            P4: begin pow_arg = {t26, 2'b00}; pow_inv = !zero2 && (sign_flip ^ sign2); pow_dst = PD_W2; end
            Y3: begin pow_arg = {1'b1, t12[12:0], 2'b00}; pow_dst = PD_P1; end
            Y4: begin pow_arg = {2'b11, t14c ? ~t5[11:0] : ~t12[11:0], 2'b11}; pow_dst = PD_P2; end
            Y16: begin pow_arg = {t56, 2'b00}; pow_inv = sign_flip ^ (w467 ^ w326); pow_dst = PD_W1; end
            Y19: begin pow_arg = {t49, 2'b00}; pow_inv = !t47_zero && (sign_flip ^ !w464); pow_dst = PD_W2; end
            default: pow_go = 1'b0;
        endcase
    end

    always_comb begin
        ls_go = 1'b1;
        ls_addr = 9'd0;
        ls_dst = LD_1;
        case (state)
            WAVE: begin ls_addr = l1_next[14] ? l1_next[13:5] : ~l1_next[13:5]; ls_dst = LD_1; end
            Y3: begin ls_addr = t12[12:10] == 0 ? t12[9:1] : 9'h1ff; ls_dst = LD_2; end
            Y11: begin ls_addr = l3[10] ? ~l3[9:1] : l3[9:1]; ls_dst = LD_3; end
            Y13: begin ls_addr = l4[10] ? ~l4[9:1] : l4[9:1]; ls_dst = LD_4; end
            default: ls_go = 1'b0;
        endcase
    end

    always_comb begin
        mul_go = 1'b1;
        mul_a_in = 14'd0;
        mul_b_in = 8'd0;
        mul_dst = MD_O1;
        case (state)
            P5: begin mul_go = mode; mul_a_in = pw_w1[19:6]; mul_b_in = {1'b0, ~interp}; mul_dst = MD_O1; end
            P7: begin mul_go = mode; mul_a_in = pw_w2[19:6]; mul_b_in = {1'b0, interp}; mul_dst = MD_O2; end
            Y6: begin mul_a_in = m1; mul_b_in = {1'b0, pw_p1[10:4]}; mul_dst = MD_M2; end
            Y7: begin mul_a_in = m1; mul_b_in = {1'b0, pw_p1[17:11]}; mul_dst = MD_M3; end
            Y8: begin mul_a_in = l2[16:3]; mul_b_in = {1'b0, pw_p1[10:4]}; mul_dst = MD_M4; end
            Y9: begin mul_a_in = l2[16:3]; mul_b_in = {1'b0, pw_p1[17:11]}; mul_dst = MD_M5; end
            Y14: begin mul_a_in = t45; mul_b_in = t44; mul_dst = MD_T42; end
            RING1: begin mul_a_in = prev[13:0]; mul_b_in = ot8; mul_dst = MD_R5; end
            RING2: begin mul_a_in = prev[13:0]; mul_b_in = {1'b0, oo_mix[6:0]}; mul_dst = MD_R6; end
            PAN: begin mul_go = accumulate; mul_a_in = oo[13:0]; mul_b_in = pan; mul_dst = MD_PAN; end
            default: mul_go = 1'b0;
        endcase
    end

    // Exponent: ROM read, slope, shift.
    logic [15:0] pow_q;
    logic [3:0] pow_hi1, pow_hi2;
    logic [2:0] pow_lo1;
    logic pow_v1, pow_v2, pow_inv1, pow_inv2;
    pow_dest_t pow_dst1, pow_dst2;
    logic [12:0] pow_p;
    wire [27:0] pow_shift = 28'(pow_p) << pow_hi2;
    wire [19:0] pow_result = {1'b0, pow_shift[27:9]} ^ {20{pow_inv2}};
    always_ff @(posedge clk) pow_q <= POW[pow_arg[11:3]];
    always_ff @(posedge clk) begin
        pow_v1 <= pow_go;
        pow_hi1 <= pow_arg[15:12];
        pow_lo1 <= pow_arg[2:0];
        pow_inv1 <= pow_inv;
        pow_dst1 <= pow_dst;
        pow_v2 <= pow_v1;
        pow_hi2 <= pow_hi1;
        pow_inv2 <= pow_inv1;
        pow_dst2 <= pow_dst1;
        pow_p <= {1'b1, pow_q[11:0] + 12'((7'(pow_q[15:12]) * 7'(pow_lo1)) >> 3)};
        if (pow_v2) begin
            case (pow_dst2)
                PD_TVA: pw_tva <= pow_result;
                PD_TVF: pw_tvf <= pow_result;
                PD_PITCH: pw_pitch <= pow_result;
                PD_W1: pw_w1 <= pow_result;
                PD_W2: pw_w2 <= pow_result;
                PD_P1: pw_p1 <= pow_result;
                default: pw_p2 <= pow_result;
            endcase
        end
    end

    // Log-sine table.
    logic [12:0] ls_q;
    logic ls_v1;
    ls_dest_t ls_dst1;
    always_ff @(posedge clk) ls_q <= LOGSIN[ls_addr];
    always_ff @(posedge clk) begin
        ls_v1 <= ls_go;
        ls_dst1 <= ls_dst;
        if (ls_v1) begin
            case (ls_dst1)
                LD_1: ls1 <= ls_q;
                LD_2: ls2 <= ls_q;
                LD_3: ls3 <= ls_q;
                default: ls4 <= ls_q;
            endcase
        end
    end

    // 14 x 8 signed multiplier (mul in the reference).
    logic signed [13:0] mul_a;
    logic signed [7:0] mul_b;
    logic signed [21:0] mul_p;
    logic mul_v1, mul_v2;
    mul_dest_t mul_dst1, mul_dst2;
    always_ff @(posedge clk) begin
        mul_v1 <= mul_go;
        mul_a <= mul_a_in;
        mul_b <= mul_b_in;
        mul_dst1 <= mul_dst;
        mul_v2 <= mul_v1;
        mul_p <= mul_a * mul_b;
        mul_dst2 <= mul_dst1;
        if (mul_v2) begin
            case (mul_dst2)
                MD_O1: mo1 <= mul_p;
                MD_O2: mo2 <= mul_p;
                MD_R5: mr5 <= mul_p;
                MD_R6: mr6 <= mul_p;
                MD_M2: m2 <= mul_p;
                MD_M3: m3 <= mul_p;
                MD_M4: m4 <= mul_p;
                MD_M5: m5 <= mul_p;
                MD_T42: t42 <= mul_p;
                default: ot1 <= mul_p;
            endcase
        end
    end

    wire [26:0] env_a = envelope(sum0, r0, w46[0], 1'b0, reg_1c3[7:4]);
    wire [26:0] env_b = envelope(sum1, r2, w46[0], 1'b1, reg_1c3[7:4]);
    wire [25:0] tvv0_next = env_a[25:0], tvv1_next = env_b[25:0];

    // ---------------------------------------------------------------------
    // Register file and state memories (LUT RAM, one write port each).
    wire cpu_reg = reg_write && state == IDLE && reg_address[8:6] != 3'b111 && reg_address[0];
    wire clearing = state == CLEAR;
    always_ff @(posedge clk) begin
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd0)) rf0[clearing ? clear_index : reg_address[5:1]] <= clearing ? 16'd0 : {reg_wdata, data_low};
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd1)) rf1[clearing ? clear_index : reg_address[5:1]] <= clearing ? 16'd0 : {reg_wdata, data_low};
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd2)) rf2[clearing ? clear_index : reg_address[5:1]] <= clearing ? 16'd0 : {reg_wdata, data_low};
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd3)) rf3[clearing ? clear_index : reg_address[5:1]] <= clearing ? 16'd0 : {reg_wdata, data_low};
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd4)) rf4[clearing ? clear_index : reg_address[5:1]] <= clearing ? 16'd0 : {reg_wdata, data_low};
        if (clearing || (cpu_reg && reg_address[8:6] == 3'd5) || state == SLOPE2)
            rf5[clearing ? clear_index : state == SLOPE2 ? slope_write : reg_address[5:1]] <=
                clearing ? 16'd0 : state == SLOPE2 ? {1'b0, slope_t5[14:0]} : {reg_wdata, data_low};
        if (clearing || state == TVA_DONE) env0[clearing ? clear_index : i] <= clearing ? 26'd0 : tvv0_next;
        if (clearing || state == PHASE) env1[clearing ? clear_index : i] <= clearing ? 26'd0 : tvv1_next;
        if (clearing || state == WAVE) phase_ram[clearing ? clear_index : i] <= clearing ? 26'd0 : phase;
    end

    // Sign flip of the partial (from slot i + 2).
    wire [4:0] slot = i + 5'd2;
    wire w60 = slot[4:1] != 0;
    wire w61 = !slot[4] || slot[3:1] == 0;
    wire w59 = !((w60 && w61) || !reg_1c1[5] || !reg_1c1[4]);
    wire w62 = slot[2] ^ slot[1];
    wire sign_flip_next = !((w59 || w62) && (!w59 || slot[1]));

    wire pcm_in_range1 = pcm_1mib || !wa1_next[19];
    wire [15:0] s1x = s1, s2x = s2;
    wire [13:0] s1d = end1 ? 14'd0 : reg_1c1[6] ? {s1x[14], s1x[6:0], s1x[13:8]} :
                      (s1x[5:0] != 0 ? 14'h2000 : 14'd0);
    wire [13:0] s2d = end2 ? 14'd0 : reg_1c1[6] ? {s2x[14], s2x[6:0], s2x[13:8]} :
                      (s2x[5:0] != 0 ? 14'h2000 : 14'd0);
    wire [14:0] t23 = {1'b0, s1d} + {1'b0, t27} + 15'd1;
    wire [14:0] t25 = {1'b0, s2d} + {1'b0, mode ? t27 : t22} + 15'd1;

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= CLEAR;
            clear_index <= 5'd0;
            partial <= 5'd0;
            {reg_1c0, reg_1c1, reg_1c3, data_low} <= '0;
            w46 <= 8'd0;
            {w186, w187, w188} <= '0;
            int_state <= 1'b0;
            irq_status <= 8'd0;
            acc <= '{default: '0};
            dry <= '{default: '0};
            prev <= '0;
            pcm_valid <= 1'b0;
            fetching <= 1'b0;
        end else begin
            // PCM fetcher: the word at wa1, then the word at wa2.
            if (fetching && (!pcm_valid || pcm_ready)) begin
                if (!fetch_second) begin
                    s1 <= pcm_valid ? pcm_data : 16'd0;
                    s1_have <= 1'b1;
                    fetch_second <= 1'b1;
                    pcm_address <= wa2;
                    pcm_valid <= pcm_1mib || !wa2[19];
                end else begin
                    s2 <= pcm_valid ? pcm_data : 16'd0;
                    s2_have <= 1'b1;
                    pcm_valid <= 1'b0;
                    fetching <= 1'b0;
                end
            end

            case (state)
                CLEAR: begin
                    clear_index <= clear_index + 1'b1;
                    if (&clear_index) state <= IDLE;
                end
                IDLE: begin
                    if (reg_write) begin
                        if (reg_address[8:6] == 3'b111) begin
                            case (reg_address[1:0])
                                2'd0: reg_1c0 <= reg_wdata;
                                2'd1: reg_1c1 <= reg_wdata;
                                2'd3: reg_1c3 <= reg_wdata & 8'hf3;
                                default: ;
                            endcase
                        end else if (!reg_address[0]) data_low <= reg_wdata;
                        else int_state <= 1'b0;
                    end else if (start) state <= READ;
                end
                READ: begin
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
                    state <= SHIFT;
                end
                SHIFT: begin
                    w46 <= next_w46(i, reg_1c0, reg_1c1, r3, w46);
                    state <= ISSUE_TVF;
                end
                ISSUE_TVF: state <= ISSUE_PITCH;
                ISSUE_PITCH: state <= TVA_SUM;
                TVA_SUM: begin
                    sum0 <= {1'b0, a0} + {1'b0, envelope_step(pw_tva, r0)};
                    state <= TVA_DONE;
                end
                TVA_DONE: begin
                    tvv0 <= tvv0_next;
                    status0 <= env_a[26];
                    sum1 <= {1'b0, a1} + {1'b0, envelope_step(pw_tvf, r2)};
                    state <= PHASE;
                end
                PHASE: begin
                    tvv1 <= tvv1_next;
                    status1 <= env_b[26];
                    phase <= w46[0] ? 26'd0 : ph_old + 26'(pw_pitch[18:0]);
                    state <= WAVE;
                end
                WAVE: begin
                    sign_flip <= sign_flip_next;
                    if (!int_state) begin
                        if (status0) {int_state, irq_status} <= {1'b1, 3'b100, i};
                        else if (status1) {int_state, irq_status} <= {1'b1, 3'b101, i};
                        else if (wave && end_a) {int_state, irq_status} <= {1'b1, 3'b000, i + 5'd1};
                        else if (wave && end_b) {int_state, irq_status} <= {1'b1, 3'b001, i + 5'd1};
                    end
                    if (wave) begin
                        end1 <= end_a;
                        end2 <= end_b;
                        wa2 <= wa2_next;
                        pcm_address <= wa1_next;
                        pcm_valid <= pcm_in_range1;
                        fetching <= 1'b1;
                        fetch_second <= 1'b0;
                        t27 <= add1_carry(t10, 14'h3ffe);
                        t22 <= add1_carry(t17, 14'h3ffe);
                        state <= P1;
                    end else begin
                        t3 <= {1'b0, r1[7:0], 6'd0} + {1'b0, w186[14:2], 1'b0};
                        t8 <= {1'b0, r1[15:8], 6'd0} + {1'b0, w187[14:2], 1'b0};
                        t30 <= add1_carry(t17, t18);
                        m1 <= {phase[18], phase[18], phase[17:6]};
                        l1 <= l1_next;
                        w467 <= mode && (l1_next[15] ^ l1_next[14]);
                        state <= Y1;
                    end
                end

                // PCM partials.
                P1: if (s1_have) begin
                    t24 <= t23[14] ? t23[13:0] : 14'd0;
                    zero1 <= (t23[13:11] == 0 || !t23[14]) && mode;
                    sign1 <= s1x[7];
                    state <= P2;
                end
                P2: state <= P3;
                P3: if (s2_have) begin
                    t26 <= t25[14] ? t25[13:0] : 14'd0;
                    zero2 <= t25[13:11] == 0 || !t25[14];
                    sign2 <= s2x[7];
                    state <= P4;
                end
                P4: state <= P5;
                P5: state <= P6;
                P6: state <= P7;
                P7: state <= mode ? P8 : MIX;
                P8: state <= P9;
                P9: state <= P10;
                P10: begin
                    oo <= 18'(mo1 >>> 7) + 18'(mo2 >>> 7);
                    prev <= 18'(mo1 >>> 7) + 18'(mo2 >>> 7);
                    state <= PAN;
                end

                // Synthesized partials.
                Y1: begin
                    t5 <= {2'b10, t4[13:2]};
                    t11 <= {1'b0, t9} + {1'b0, t10};
                    state <= Y2;
                end
                Y2: begin
                    t31 <= (t11[13] || t11[14]) ? 13'h1fff : t11[12:0];
                    if (!t11[14] && !t11[13]) t12 <= 14'h2000;
                    else if (t11[14] || t11[13:10] == 4'hf) t12 <= 14'h3bff;
                    else t12 <= {1'b1, t11[12:0]};
                    state <= Y3;
                end
                Y3: begin
                    t14c <= ({1'b0, t5 ^ 14'h3fff} + {1'b0, t12} + 15'd1) >> 14 != 0;
                    t32 <= add1_carry(t30, {t31, 1'b0});
                    state <= Y4;
                end
                Y4: begin
                    t34 <= add1_carry(mode ? {1'b1, ~ls1} : 14'h3fff, t32);
                    state <= Y5;
                end
                Y5: begin
                    t50 <= add1_carry({ctrl[12:8] != 0, ctrl[12:8], 8'd0}, {1'b1, ~ls2});
                    state <= Y6;
                end
                Y6: begin
                    t52 <= add1_carry(t50, t34);
                    state <= Y7;
                end
                Y7: begin
                    l2 <= {1'b0, l1} + {2'b0, pw_p2[18:4]} + 17'h10001;
                    state <= Y8;
                end
                Y8: state <= Y9;
                Y9: state <= Y10;
                Y10: begin
                    l3 <= {1'b0, m2[21], m2[21], m2[21:8]} + {1'b0, m3[16:1]};
                    l3w <= {1'b0, {4{m2[21]}}, m2[21:8]} + {1'b0, m3[18:1]};
                    state <= Y11;
                end
                Y11: begin
                    w403 <= !(l3[16] || l3[15:10] != 0 || {m3[20:19], m3[18:17]} != 0);
                    w408 <= (l3[16] || (m3[20] ^ m2[21])) && m3[20:17] == 4'hf && l3[15:10] == 6'h3f;
                    state <= Y12;
                end
                Y12: begin
                    l4 <= {1'b0, m4[21], m4[21], m4[21:8]} + {1'b0, m5[16:1]};
                    l4w <= {1'b0, {4{m4[21]}}, m4[21:8]} + {1'b0, m5[18:1]};
                    state <= Y13;
                end
                Y13: begin
                    w404 <= !(l4[16] || l4[15:10] != 0 || m5[20:17] != 0);
                    w409 <= (l4[16] || (m5[20] ^ m4[21])) && m5[20:17] == 4'hf && l4[15:10] == 6'h3f;
                    state <= Y14;
                end
                Y14: begin
                    t53 <= add1_carry(t52, t40);
                    state <= Y15;
                end
                Y15: begin
                    t56 <= add1_carry(t34, t55);
                    t48 <= t48_next;
                    state <= Y16;
                end
                Y16: state <= Y17;
                Y17: begin
                    t46 <= add1_carry(t53, t43);
                    state <= Y18;
                end
                Y18: begin
                    t49 <= t47[14] ? t47[13:0] : 14'd0;
                    t47_zero <= t47[13:11] == 0 || !t47[14];
                    state <= Y19;
                end
                Y19: state <= Y20;
                Y20: state <= Y21;
                Y21: state <= MIX;

                // Output and ring modulation.
                MIX: begin
                    oo_mix <= oo_sum;
                    if (ring) state <= RING1;
                    else begin
                        oo <= oo_sum;
                        prev <= oo_sum;
                        state <= PAN;
                    end
                end
                RING1: state <= RING2;
                RING2: begin
                    prev <= oo_mix;
                    state <= RING3;
                end
                RING3: state <= RING4;
                RING4: state <= RING5;
                RING5: begin
                    oo <= 18'(mr5 >>> 6) + 18'(mr6 >>> 13);
                    state <= PAN;
                end
                PAN: state <= accumulate ? PAN1 : SLOPE0;
                PAN1: state <= PAN2;
                PAN2: state <= ACC;
                ACC: begin
                    if (ctrl[4]) acc[ctrl[3] ? 1 : 0] <= acc[ctrl[3] ? 1 : 0] + 24'(ot1 >>> 7);
                    ot2 <= oo + 18'(ot1_inv >>> 7) + 18'(ot1_inv[6]);
                    state <= ACC2;
                end
                ACC2: begin
                    if (ctrl[4] && ctrl[2:0] != 3'd7)
                        acc[ctrl[3] ? 3 : 2] <= acc[ctrl[3] ? 3 : 2] + 24'(ot2);
                    state <= SLOPE0;
                end

                // Slope registers.
                SLOPE0: begin
                    slope_entry <= rf5_q;
                    if (i[2:0] == 3'd7) state <= LOAD0;
                    else if (i[2:0] >= 3'd1 && i[2:0] <= 3'd3) state <= SLOPE1;
                    else state <= DONE;
                end
                SLOPE1: begin
                    slope_sum <= {1'b0, ~slope_c1[14:1]} + {1'b0, slope_entry[15:3], 1'b0} + 15'd1;
                    state <= SLOPE2;
                end
                SLOPE2: state <= DONE;
                LOAD0: begin w186 <= rf5_q[14:0]; state <= LOAD1; end
                LOAD1: begin w187 <= rf5_q[14:0]; state <= LOAD2; end
                LOAD2: begin w188 <= rf5_q[14:0]; state <= DONE; end
                DONE: begin
                    partial <= partial + 1'b1;
                    if (&partial) begin
                        for (int k = 0; k < 4; k++) begin
                            dry[k] <= clamp16(acc[k]);
                            acc[k] <= '0;
                        end
                    end
                    state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end

    assign irq = int_state;
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
