// The core's registers from the Voodoo's: the value of number `state` (see
// voodoo_pkg) two clocks later. The modes have to be stable for six clocks
// before. The pixel part is g3d/sim/g3d_voodoo_combine.h, which explains it.
module voodoo_state #(
    parameter bit TWO_TMUS = 0,
    parameter logic [27:0] COLOR = 28'he400000,
    parameter logic [27:0] BUFFER_BYTES = 28'h180000,
    parameter logic [27:0] DEPTH = 28'he880000,
    parameter logic [1:0][27:0] TEXELS = {28'hf000000, 28'hec00000}
) (
    input  wire clk,
    input  voodoo_pkg::regs_t regs,
    input  voodoo_pkg::mode_t mode,
    input  wire raw_color, raw_depth,      // what RAW writes
    input  wire fill,                      // RAW, within the clip window
    input  wire lfb,                       // the pixels are the CPU's: lfbMode chooses the buffer
    input  wire [1:0] front, back,
    input  wire [9:0] origin,
    input  wire no_texture,
    input  wire [5:0] state,
    output logic [31:0] value,
    // The Voodoo's register 40h + n, in the same clock
    output logic [4:0] stored_n,
    input  wire [31:0] stored,
    // Which attributes a triangle needs
    output logic [1:0] use_texture,
    output logic use_color, use_z,
    output logic [1:0][1:0] use_bank       // of the palettes: 0 the palette, or the NCC tables; for a texture that needs one
);
    import voodoo_pkg::*;
    localparam logic [7:0] ZERO = 8'h00, C0 = 8'h01, C1 = 8'h02, FOG = 8'h03, ITER = 8'h04, Z = 8'h05, T0 = 8'h08, T1 = 8'h09, OUT = 8'h0c,
                           A = 8'h10, FACTOR0 = 8'h15, FACTOR1 = 8'h1d, INV = 8'h20, NEG = 8'he0;

    // ------------------------------------------------- the modes that count
    logic [27:0] cp;
    logic [5:0] fm;
    logic [31:0] am;
    logic [20:0] fz;
    logic cpu, id;
    logic [31:0] tm, tm1;
    logic textured;
    always_ff @(posedge clk) begin
        cp <= mode == RAW ? '0 : regs.color_path;
        fm <= mode == RAW ? '0 : regs.fog_mode;
        am <= mode == RAW ? '0 : regs.alpha_mode;
        fz <= regs.fbz_mode;
        if (mode == RAW) begin
            {fz[20:12], fz[7:0]} <= '0;
            {fz[10], fz[9]} <= {raw_depth, raw_color};
        end
        cpu <= mode != TRIANGLE;
        id <= mode == TRIANGLE && regs.identify;
        tm <= regs.unit[0].texture_mode;
        tm1 <= regs.unit[1].texture_mode;
        textured <= mode == TRIANGLE && regs.color_path[27] && !no_texture && !regs.identify;
    end

    // ------------------------------------------------------ texture combine
    // Every stage is a * f + c * f + e, for rgb and alpha
    function automatic logic [31:0] terms(input logic [7:0] a, input logic [7:0] f, input logic [7:0] c);
        return {f, c, f, a};
    endfunction
    function automatic logic [31:0] sum(input logic [7:0] to, input logic [7:0] e);
        return {e, 8'b0, to, 8'b0};
    endfunction
    typedef logic [3:0][31:0] stage_t;     // inputs of rgb and alpha, outputs
    typedef struct packed {
        logic needed;
        logic detail, flip;
        logic inv_c, inv_a;                // whoever reads the result inverts it
        stage_t s;
    } combine_t;
    // A unit's: own is its texture, others what the unit before it delivers
    function automatic combine_t texture_combine(input logic [31:0] m, input logic [7:0] own, input logic [7:0] factor,
                                                 input logic [7:0] other_rgb, input logic [7:0] other_alpha,
                                                 input logic [7:0] other_factor);
        combine_t r;
        logic [2:0] mc, ma;
        logic [7:0] fc, fa, oc, oa;
        r = '0;
        mc = m[16:14];
        ma = m[25:23];
        oc = m[12] ? ZERO : other_rgb;
        oa = m[21] ? ZERO : other_alpha;
        case (mc)
            3'd1: fc = own;
            3'd2: fc = other_factor;
            3'd3: fc = own | A;
            3'd4, 3'd5: fc = factor;
            default: fc = ZERO;
        endcase
        case (ma)
            3'd1, 3'd3: fa = own | A;
            3'd2: fa = other_factor;
            3'd4, 3'd5: fa = factor;
            default: fa = ZERO;
        endcase
        if (!m[17]) fc ^= INV;
        if (!m[26]) fa ^= INV;
        r.needed = !(oc == ZERO && !m[13] && m[18] && !m[20] && oa == ZERO && !m[22] && (m[27] || m[28]) && !m[29]);
        // There is one factor for both
        r.detail = (m[13] || oc != ZERO) && (mc == 3'd4 || mc == 3'd5) ? mc == 3'd4 : ma == 3'd4;
        r.flip = m[30];
        {r.inv_c, r.inv_a} = {m[20], m[29]};
        r.s[0] = terms(oc, fc, m[13] ? own | NEG : ZERO);
        r.s[1] = terms(oa, fa, m[22] ? own | A | NEG : ZERO);
        r.s[2] = sum(own, m[18] ? own : m[19] ? own | A : ZERO);
        r.s[3] = sum(own, m[27] || m[28] ? own | A : ZERO);
        return r;
    endfunction
    combine_t tc, tc_next, tc1, tc1_next;
    always_comb begin
        tc1_next = texture_combine(tm1, T1, FACTOR1, ZERO, ZERO, ZERO);
        if (!TWO_TMUS || !textured) tc1_next = '0;
        tc_next = texture_combine(tm, T0, FACTOR0, !TWO_TMUS ? ZERO : tc1_next.inv_c ? T1 | INV : T1,
                                  !TWO_TMUS ? ZERO : tc1_next.inv_a ? T1 | A | INV : T1 | A, tc1_next.inv_a ? T1 | A | INV : T1 | A);
        if (cpu || !cp[27]) tc_next = '0;
        if (id) begin
            tc_next = '0;
            tc_next.needed = 1'b1;
            tc_next.s[2] = sum(T0, FOG);
            tc_next.s[3] = sum(T0, ZERO);
        end
    end

    // -------------------------------------------------------- colour combine
    logic [1:0] rs, as;
    logic [7:0] texrgb, texa, cother, aother, clocal, alocal;
    logic override;
    logic textured2;
    always_ff @(posedge clk) begin
        tc <= tc_next;
        tc1 <= tc1_next;
        rs <= cpu ? 2'd0 : cp[1:0] == 2'd3 ? 2'd0 : cp[1:0];
        as <= cpu ? 2'd0 : cp[3:2] == 2'd3 ? 2'd0 : cp[3:2];
        texrgb <= cpu ? ITER : tc_next.inv_c ? T0 | INV : T0;
        texa <= cpu ? ITER | A : tc_next.inv_a ? T0 | A | INV : T0 | A;
        override <= cp[7];
        clocal <= !cp[7] && cp[4] ? C0 : ITER;
        alocal <= cp[6:5] == 2'd1 ? C0 | A : cp[6:5] == 2'd2 ? Z : ITER | A;
        textured2 <= textured;
    end
    assign cother = rs == 2'd1 ? texrgb : rs == 2'd2 ? C1 : ITER;
    assign aother = as == 2'd1 ? texa : as == 2'd2 ? C1 | A : ITER | A;
    function automatic logic [7:0] source(input logic [3:0] f);     // blend factors: what the core calls them
        case (f)
            4'd1: return 8'd4;
            4'd2: return 8'd8;
            4'd3: return 8'd6;
            4'd4: return 8'd1;
            4'd5: return 8'd5;
            4'd6: return 8'd9;
            4'd7: return 8'd7;
            default: return 8'd0;
        endcase
    endfunction
    function automatic logic [3:0] target(input logic [3:0] f);
        case (f)
            4'd2, 4'd15: return 4'd2;
            4'd6: return 4'd3;
            default: return 4'(source(f));
        endcase
    endfunction
    stage_t cc;
    logic [31:0] final0, final1, blend;
    logic [7:0] key;
    logic inv_key, fog_table;
    logic [7:0] fc, fa;
    always_comb begin
        case (cp[12:10])
            3'd1: fc = clocal;
            3'd2: fc = aother;
            3'd3: fc = alocal;
            3'd4: fc = texa;
            3'd5: fc = texrgb;
            default: fc = ZERO;
        endcase
        case (cp[21:19])
            3'd1, 3'd3: fa = alocal;
            3'd2: fa = aother;
            3'd4: fa = texa;
            default: fa = ZERO;
        endcase
        if (!cp[13]) fc ^= INV;
        if (!cp[22]) fa ^= INV;
    end
    wire fogged = fm[0] && !id, mixed = fogged && !fm[5];
    wire [1:0] fog_from = fm[4:3];
    wire blends = am[4] && !(am[11:8] == 4'd4 && am[15:12] == 4'd0);
    wire [7:0] result = cp[16] ? OUT | INV : OUT;
    wire keyed = fz[1], masked = fz[13];
    always_ff @(posedge clk) begin
        cc[0] <= terms(cp[8] ? ZERO : cother, fc, cp[9] ? clocal | NEG : ZERO);
        cc[1] <= terms(cp[17] ? ZERO : aother, fa, cp[18] ? alocal | NEG : ZERO);
        cc[2] <= sum(OUT, cp[15:14] == 2'd1 ? clocal : cp[15:14] == 2'd2 ? alocal : ZERO);
        cc[3] <= sum(OUT, cp[23] || cp[24] ? alocal : ZERO);
        final0 <= {fogged && fm[5] ? FOG : ZERO, mixed && fm[2] ? ZERO : result, mixed && !fm[1] ? FOG : ZERO,
                   !mixed ? ZERO : fog_from == 2'd0 ? FOG | A : fog_from == 2'd1 ? ITER | A : Z};
        fog_table <= mixed && fog_from == 2'd0;
        final1 <= {4'b0, override, 1'b1, 2'b0, OUT | A | (cp[25] ? INV : ZERO), 16'b0};
        key <= {2'b0, as, rs, masked, keyed};
        inv_key <= rs == 2'd1 && tc.inv_c;
        blend <= {am[31:24], am[3:1], am[0], {4{fz[9]}}, 3'b0, fz[8], target(am[15:12]), 4'(source(am[11:8])), fz[11], 1'b1, keyed || masked, blends};
    end
    // The attributes that all this reads
    function automatic logic reads(input logic [7:0] x, input logic [7:0] what);
        return x[3:0] == what[3:0];
    endfunction
    logic looks_at_texture, looks_at_color;        // the key, the mask and the override
    always_ff @(posedge clk) begin
        looks_at_texture <= override || (keyed && rs == 2'd1) || (masked && as == 2'd1);
        looks_at_color <= (keyed && rs == 2'd0) || (masked && as == 2'd0);
    end
    always_ff @(posedge clk) begin
        automatic logic t, c, z;
        {t, c, z} = {looks_at_texture, looks_at_color, 1'b0};
        for (int i = 0; i < 2; i++) begin
            for (int j = 0; j < 4; j++) begin
                t |= reads(cc[i][8*j +: 8], T0);
                c |= reads(cc[i][8*j +: 8], ITER);
                z |= reads(cc[i][8*j +: 8], Z);
            end
            t |= reads(cc[2 + i][31:24], T0);
            c |= reads(cc[2 + i][31:24], ITER);
            z |= reads(cc[2 + i][31:24], Z);
        end
        use_texture <= {TWO_TMUS && t && textured2, t && textured2};
        use_color <= c || reads(final0[7:0], ITER);
        use_z <= z || reads(final0[7:0], Z);
    end

    // ------------------------------------------------- where pixels are drawn
    logic [1:0] buffer;
    logic flipped;
    logic [10:0] x0, x1, y0, y1;
    logic [1:0] select;
    wire [10:0] bottom = 11'(origin) + 11'd1;
    always_ff @(posedge clk) begin
        select <= lfb ? regs.lfb_mode[5:4] : regs.fbz_mode[15:14];
        buffer <= select == 0 ? front : back;
        x0 <= '0;
        x1 <= 11'd1024;
        y0 <= '0;
        y1 <= 11'd768;
        flipped <= regs.fbz_mode[17];
        if (fill || (mode != RAW && regs.fbz_mode[0])) begin
            {x0, x1} <= {11'(regs.clip_left), 11'(regs.clip_right)};
            // With the origin at the bottom, rows are counted from there
            y0 <= flipped ? (bottom >= 11'(regs.clip_high) ? bottom - 11'(regs.clip_high) : '0) : 11'(regs.clip_low);
            y1 <= flipped ? (bottom >= 11'(regs.clip_low) ? bottom - 11'(regs.clip_low) : '0) : 11'(regs.clip_high);
        end
    end
    logic nothing;
    logic [10:0] y1_cut;
    always_ff @(posedge clk) begin
        nothing <= x0 >= x1 || y0 >= y1;
        y1_cut <= y1 > 11'd768 ? 11'd768 : y1;
    end

    // -------------------------------------------------------------- textures
    // Voodoo format to the core's
    function automatic logic [4:0] format(input logic [3:0] f);
        case (f)
            4'd0: return 5'd16;
            4'd1: return 5'd17;
            4'd2: return 5'd11;            // alpha in all channels
            4'd3: return 5'd4;
            4'd4: return 5'd18;
            4'd5, 4'd6: return 5'd7;
            4'd8: return 5'd19;
            4'd9: return 5'd20;
            4'd10: return 5'd1;
            4'd11: return 5'd2;
            4'd12: return 5'd3;
            4'd13: return 5'd6;
            4'd14: return 5'd21;
            default: return 5'd1;
        endcase
    endfunction
    logic [1:0][4:0][31:0] unit;
    logic [1:0][1:0] bank;
    always_ff @(posedge clk) use_bank <= bank;
    always_comb
        for (int k = 0; k < 2; k++) begin
            automatic logic [31:0] m, l;
            automatic logic [4:0] f;
            automatic logic ncc;
            unit[k] = '0;
            bank[k] = '0;
            if (k == 1 && !TWO_TMUS) continue;
            m = regs.unit[k].texture_mode;
            l = regs.unit[k].tlod;
            f = format(m[11:8]);
            ncc = m[11:8] == 4'd1 || m[11:8] == 4'd9;
            bank[k] = ncc ? (m[5] ? 2'd2 : 2'd1) : 2'd0;
            unit[k][0] = 32'(regs.unit[k].tdetail);
            unit[k][1] = {4'b0, TEXELS[k][27:22], regs.unit[k].base, 3'b0};
            unit[k][2] = {7'b0, use_texture[k], 4'd8, 2'b01, m[1], m[2], 1'b0, m[7], 1'b0, m[6],
                           4'd8 - (l[20] ? 4'(l[22:21]) : 4'd0), 4'd8 - (l[20] ? 4'd0 : 4'(l[22:21])), f[3:0]};
            // The level's dither (0 to 3/4) becomes its average, 6/16
            unit[k][3] = {24'b0, !m[4] ? {l[17:12], 2'b0} : l[17:12] == 6'd31 ? 8'h7f : {l[17:12], 2'b0} + 8'd6};
            unit[k][4] = {10'b0, m[3] && m[0], k == 0 ? tc.detail : tc1.detail, k == 0 ? tc.flip : tc1.flip, 1'b1,
                           bank[k], l[18], l[19], l[11:6] > 6'd32 ? 6'd32 : l[11:6], l[5:0], 1'b1, f[4]};
        end

    // ---------------------------------------------------------------- choice
    // Stages: the texture units' combines, if they do anything, then the
    // colour's. Registers 20-23, 24-27 and 18-1B are the first to the third.
    logic [31:0] stipple;                  // the leftmost pixel is bit 7 of a row's byte
    always_comb for (int i = 0; i < 32; i++) stipple[i] = stored[i ^ 7];
    always_comb
        case (state)
            6'd8: stored_n = 5'h0c;
            6'd9: stored_n = 5'h10;
            6'd11: stored_n = 5'h0d;
            6'd13: stored_n = 5'h11;
            6'd14: stored_n = 5'h12;
            default: stored_n = 5'h0b;
        endcase
    wire depth_on = fz[4] || (cpu && fz[10]);
    logic [31:0] target_value, unit_value, combine_value, pixel_value;
    logic [5:0] state1;
    wire [1:0] part = state >= 6'd25 ? 2'(state - 6'd25) : state[1:0];
    always_ff @(posedge clk) begin
        state1 <= state;
        case (state)
            6'd0: target_value <= 32'd2048;
            6'd1: target_value <= 32'(DEPTH);
            6'd2: target_value <= 32'd128;
            6'd3: target_value <= 32'(COLOR + (buffer[1] ? BUFFER_BYTES << 1 : buffer[0] ? BUFFER_BYTES : 28'd0));
            6'd4: target_value <= nothing ? 32'h00010001 : {5'b0, y0, 5'b0, x0};
            6'd5: target_value <= nothing ? 32'h00010001 : {5'b0, y1_cut, 5'b0, x1};
            6'd6: target_value <= {25'b0, fz[2], 1'b0, 1'b1, 4'b0};
            6'd7: target_value <= {23'b0, !cpu && fz[20], !cpu && fz[16], !cpu && fz[3], 1'b1, fz[10] && depth_on, fz[4] ? fz[7:5] : 3'd7, depth_on};
            6'd8: target_value <= {2{stored[15:0]}};
            default: target_value <= stipple;
        endcase
        case (state)
            6'd10: pixel_value <= blend;
            6'd11: pixel_value <= {key, stored[23:0] ^ {24{inv_key}}};
            6'd12: pixel_value <= final0;
            6'd13, 6'd14: pixel_value <= stored;
            6'd15: pixel_value <= {7'b0, fog_table, id ? 24'(TWO_TMUS ? 8'hc1 : 8'h01) : stored[23:0]};
            default: pixel_value <= final1 | {6'b0, 2'(tc.needed) + 2'(tc1.needed), 24'b0};
        endcase
        case (state >= 6'd25 ? 2'd2 : {1'b0, state[2]})
            2'd0: combine_value <= tc1.needed ? tc1.s[part] : tc.needed ? tc.s[part] : cc[part];
            2'd1: combine_value <= tc1.needed && tc.needed ? tc.s[part] : tc1.needed || tc.needed ? cc[part] : '0;
            default: combine_value <= tc1.needed && tc.needed ? cc[part] : '0;
        endcase
        unit_value <= unit[state >= 6'd34][3'(state >= 6'd34 ? state - 6'd34 : state - 6'd29)];
        value <= state1 < 6'd10 ? target_value : state1 < 6'd16 || state1 == 6'd24 ? pixel_value :
                 state1 < 6'd29 ? combine_value : unit_value;
    end
endmodule
