// SPDX-License-Identifier: GPL-2.0-or-later AND BSD-3-Clause
// Derived from the MCS-96 core of MAME, Copyright (C) Olivier Galibert,
// BSD-3-Clause (COPYING.BSD-3-Clause).
//
// Instruction engine of the 8098 (MCS-96) as modelled by the MAME mcs96 core
// that Nuked-MT32 runs, including its quirks. Each exec_start runs one
// do_exec_full() fetch and instruction: the interrupt entry if one is
// requested, the opcode fetch and the instruction body. The accesses happen
// in the order of the reference code. exec_done returns the state count that
// the instruction charged; the time base in mt32_mcs96_io converts it to
// oscillator periods. Instruction timing therefore never depends on how long
// the board takes to answer the bus or on the clocks spent here, and the
// engine runs one instruction per LA32 partial, 97 clocks at 100 MHz. It
// uses that time to share one adder, one data register and one 32-bit shift
// register among all instructions.
//
// The datapath: data holds the last value read and the next value to write,
// a the source operand, shift the 32-bit operand of the shifts, NORML and
// the division. The adder computes the ALU results, addresses, stack
// pointers and jump targets, and the trial subtraction of the division.
// Shifts and divisions take a clock per bit. addr addresses every access. An
// access starts by loading addr, and data for a write, and ACCESS decodes
// the registered address in the next clock: the internal register file
// answers there, the bus and the special function registers a byte at a
// time, low byte first, because reads and writes of several of the latter
// have side effects.
//
// The internal register file holds 18h-FFh as 16-bit words in distributed
// RAM. The operand bytes of an instruction are fetched as one burst after the
// opcode, each into the register that its position names.
module mt32_mcs96_cpu (
    input  wire        clk, reset,
    output logic       ready,
    input  wire        exec_start,
    output wire        exec_done,
    output wire  [5:0] exec_states,
    // External bus, one byte per transfer. Requests hold until bus_ready.
    output logic       bus_valid, bus_write,
    output wire  [15:0] bus_addr,
    output wire  [7:0] bus_wdata,
    input  wire        bus_ready,
    input  wire [7:0]  bus_rdata,
    // Special function registers in mt32_mcs96_io.
    output logic       sfr_req,
    output wire        sfr_write,
    output wire  [4:0] sfr_addr,
    output wire  [7:0] sfr_wdata,
    input  wire        sfr_ack,
    input  wire [7:0]  sfr_rdata,
    input  wire [7:0]  pending,
    output logic       irq_ack,
    output logic [2:0] irq_level,
    // Instruction and interrupt trace for co-simulation.
    output logic       trace_insn,
    output logic [15:0] trace_pc,
    output wire  [15:0] trace_psw,
    output logic       trace_irq,
    output logic       halted
);
    localparam int F_Z = 15, F_N = 14, F_V = 13, F_VT = 12, F_C = 11, F_I = 9, F_ST = 8;
    localparam logic [7:0] SP = 8'h18;

    typedef enum logic [3:0] {
        EA_NONE, EA_REL8, EA_REL11, EA_REL16, EA_RREL8, EA_BYTES, EA_IMMREG, EA_IMMW,
        EA_IND, EA_IND1N, EA_IDX
    } ea_t;
    typedef enum logic [4:0] {
        C_SKIP, C_UNARY, C_SHIFT, C_NORML, C_SJMP, C_SCALL, C_JBIT, C_ALU, C_MUL, C_DIV,
        C_ST, C_PUSH, C_POP, C_JCC, C_DJNZ, C_BR, C_LJMP, C_LCALL, C_RET, C_PUSHF, C_POPF,
        C_TRAP, C_FLAG
    } class_t;
    typedef enum logic [3:0] {
        OP_AND, OP_ADD, OP_SUB, OP_OR, OP_XOR, OP_CMP, OP_ADDC, OP_SUBC, OP_LD, OP_LDZE, OP_LDSE
    } alu_t;

    typedef struct packed {
        ea_t        ea;
        logic [1:0] operands;   // operand bytes after the effective address part
        class_t     cls;
        alu_t       alu;
        logic       a_word;     // A operand (and immediate) is a word
        logic       a_read16;   // A is read as a word even though it is a byte
        logic       b_read16;   // B is read as a word even though it is a byte
        logic       d_word;     // ALU result is written as a word
        logic       three;      // destination is OP3
        logic       sgn;        // signed multiply or divide
        logic       indirect;   // indirect form of the 40h-CFh groups
        logic       autoinc;    // that form increments an odd pointer
    } decode_t;
    typedef struct packed {
        logic       valid;      // the reference executes the opcode
        logic [5:0] cycles;     // base state count
        decode_t    d;
    } decoded_t;

    // Base state counts for the direct, immediate, indirect and indexed forms
    // of the 40h-CFh groups. The indirect form with increment charges one
    // state more, except POP.
    typedef struct packed {
        logic [5:0] dir, imm, ind, idx;
    } timing_t;

    function automatic timing_t group_timing(input logic signed_op, input logic [5:0] op);
        case (op)
            6'h10, 6'h11, 6'h12: return '{5, 6, 7, 7};
            6'h13: return signed_op ? '{30, 31, 32, 32} : '{26, 27, 28, 28};
            6'h14, 6'h15, 6'h16: return '{5, 5, 7, 7};
            6'h17: return signed_op ? '{22, 22, 24, 24} : '{18, 18, 20, 20};
            6'h18, 6'h19, 6'h1a, 6'h20, 6'h21, 6'h22, 6'h28, 6'h29, 6'h2a:
                return '{4, 5, 6, 6};
            6'h1b: return signed_op ? '{29, 30, 31, 31} : '{25, 26, 27, 27};
            6'h1c, 6'h1d, 6'h1e, 6'h24, 6'h25, 6'h26, 6'h2b, 6'h2c, 6'h2d, 6'h2e, 6'h2f:
                return '{4, 4, 6, 6};
            6'h1f: return signed_op ? '{21, 21, 23, 23} : '{17, 17, 19, 19};
            6'h23: return signed_op ? '{30, 30, 32, 32} : '{25, 26, 28, 28};
            6'h27: return signed_op ? '{21, 21, 24, 1} : '{17, 17, 20, 20};
            6'h30, 6'h31: return '{4, 4, 7, 7};
            6'h32: return '{8, 8, 11, 11};
            default: return '{12, 12, 14, 14};  // POP
        endcase
    endfunction

    function automatic decoded_t decode(input logic [8:0] ist);
        decode_t d;
        logic valid;
        logic [5:0] cycles;
        timing_t t;
        logic [7:0] op;
        op = ist[7:0];
        d = '0;
        valid = 1'b1;
        d.ea = EA_NONE;
        cycles = 6'd4;
        if (op < 8'h20) begin
            case (op[3:0])
                4'h0: if (op[4]) valid = 1'b0; else begin d.cls = C_SKIP; d.ea = EA_BYTES; d.operands = 1; end
                4'h1, 4'h2, 4'h3, 4'h5, 4'h6, 4'h7: begin
                    d.cls = C_UNARY;
                    d.ea = EA_BYTES;
                    d.operands = 1;
                    d.a_word = !op[4];
                end
                4'h8, 4'h9, 4'ha: begin
                    d.cls = C_SHIFT;
                    cycles = 6'd7;
                    d.ea = EA_IMMREG;
                    d.operands = 2;
                    d.a_word = !op[4];
                end
                4'hc, 4'hd, 4'he: begin
                    valid = !op[4];
                    d.cls = C_SHIFT;
                    cycles = 6'd7;
                    d.ea = EA_IMMREG;
                    d.operands = 2;
                    d.a_word = 1'b1;
                end
                4'hf: begin
                    valid = !op[4];
                    d.cls = C_NORML;
                    cycles = 6'd11;
                    d.ea = EA_BYTES;
                    d.operands = 2;
                end
                default: valid = 1'b0;  // XCH, XCHB and holes
            endcase
        end else if (op < 8'h30) begin
            d.cls = op[3] ? C_SCALL : C_SJMP;
            d.ea = EA_REL11;
            cycles = op[3] ? 6'd13 : 6'd8;
        end else if (op < 8'h40) begin
            d.cls = C_JBIT;
            cycles = 6'd5;
            d.ea = EA_RREL8;
        end else if (op < 8'hd0) begin
            t = group_timing(ist[8], ist[7:2]);
            d.operands = op < 8'h60 ? 2'd3 : op < 8'hc8 ? 2'd2 : 2'd1;
            d.three = op < 8'h60;
            // Row 4x/6x/8x/Ax are word operations, 5x/7x/9x/Bx byte ones.
            d.a_word = !op[4];
            d.d_word = !op[4];
            case ({op[7:2], 2'b00})
                8'h40, 8'h60, 8'h50, 8'h70: begin d.cls = C_ALU; d.alu = OP_AND; end
                8'h44, 8'h64, 8'h54, 8'h74: begin d.cls = C_ALU; d.alu = OP_ADD; end
                8'h48, 8'h68, 8'h58, 8'h78: begin d.cls = C_ALU; d.alu = OP_SUB; end
                8'h4c, 8'h6c, 8'h5c, 8'h7c: begin
                    d.cls = C_MUL;
                    d.sgn = ist[8];
                    d.d_word = 1'b1;
                    d.a_read16 = ist == 9'h17f;
                    d.b_read16 = ist == 9'h17c;
                end
                8'h80, 8'h90: begin d.cls = C_ALU; d.alu = OP_OR; end
                8'h84, 8'h94: begin d.cls = C_ALU; d.alu = OP_XOR; end
                8'h88, 8'h98: begin d.cls = C_ALU; d.alu = OP_CMP; end
                8'h8c, 8'h9c: begin d.cls = C_DIV; d.sgn = ist[8]; end
                8'ha0, 8'hb0: begin d.cls = C_ALU; d.alu = OP_LD; end
                8'ha4, 8'hb4: begin d.cls = C_ALU; d.alu = OP_ADDC; end
                8'ha8, 8'hb8: begin d.cls = C_ALU; d.alu = OP_SUBC; end
                8'hac: begin d.cls = C_ALU; d.alu = OP_LDZE; d.a_word = 1'b0; d.d_word = 1'b1; end
                8'hbc: begin d.cls = C_ALU; d.alu = OP_LDSE; d.a_word = 1'b0; d.d_word = 1'b1; end
                8'hc0, 8'hc4: begin
                    d.cls = C_ST;
                    d.a_word = !op[2];
                    d.d_word = !op[2];
                    valid = op[1:0] != 2'b01;
                end
                8'hc8: begin d.cls = C_PUSH; d.a_word = 1'b1; end
                default: begin d.cls = C_POP; d.a_word = 1'b1; valid = op[1:0] != 2'b01; end
            endcase
            case (op[1:0])
                2'b00: begin d.ea = EA_BYTES; cycles = t.dir; end
                2'b01: begin d.ea = d.a_word ? EA_IMMW : EA_BYTES; cycles = t.imm; end
                2'b10: begin
                    d.ea = EA_IND;
                    cycles = t.ind;
                    d.indirect = 1'b1;
                    // SUB indirect with three operands uses the indexed tail,
                    // which charges the same states but leaves the pointer.
                    d.autoinc = op != 8'h4a;
                end
                default: begin d.ea = EA_IDX; cycles = t.idx; end
            endcase
        end else if (op < 8'he0) begin
            d.cls = C_JCC;
            d.ea = EA_REL8;
        end else begin
            case (op)
                8'he0: begin d.cls = C_DJNZ; d.ea = EA_RREL8; cycles = 6'd5; end
                8'he3: begin d.cls = C_BR; d.ea = EA_IND1N; d.operands = 1; cycles = 6'd8; end
                8'he7: begin d.cls = C_LJMP; d.ea = EA_REL16; cycles = 6'd8; end
                8'hef: begin d.cls = C_LCALL; d.ea = EA_REL16; cycles = 6'd13; end
                8'hf0: begin d.cls = C_RET; cycles = 6'd12; end
                8'hf2: begin d.cls = C_PUSHF; cycles = 6'd8; end
                8'hf3: begin d.cls = C_POPF; cycles = 6'd9; end
                8'hf7: begin d.cls = C_TRAP; cycles = 6'd21; end
                8'hf8, 8'hf9, 8'hfa, 8'hfb, 8'hfc, 8'hfd, 8'hff: d.cls = C_FLAG;
                default: valid = 1'b0;
            endcase
        end
        return '{valid: valid, cycles: cycles, d: d};
    endfunction

    typedef enum logic [5:0] {
        INIT, IDLE, ACCESS, BUS, SFR, DONE,
        F_OPCODE, F_POINTER, F_ONE, F_ONE_HIGH, F_TWO, F_THREE, EA_START, EA_DATA, BODY,
        X_A, X_B, X_STORE, X_MUL, X_MUL_LOW, X_HIGH, X_POST, X_UNARY,
        X_SHIFT_LOW, X_SHIFT_HIGH, X_SHIFT, X_NORML_LOW, X_JBIT, X_DJNZ, X_DJNZ_JUMP,
        X_DIV_LOW, X_DIV_HIGH, X_DIV_SIGNS, X_DIV_NEGATIVE, X_DIV_REMAINDER, X_DIV_LOAD,
        X_DIV_NEG_LOW, X_DIV_NEG_HIGH, X_DIV, X_DIV_QUOTIENT, X_DIV_SIGNED, X_DIV_WRITE,
        S_POINTER, S_DATA, S_PUSH, S_PUSHED, S_VECTOR, S_POPPED, S_POP_STORE
    } state_t;
    state_t state, after;

    logic [15:0] pc, psw, op1, tmp;
    logic [7:0] op2, op3, opi;
    logic [8:0] ir;             // opcode; bit 8 marks the FE prefix
    decode_t dec;
    wire decoded_t decoded = decode(ir);
    logic [5:0] states;
    logic next_noirq, in_irq;
    wire irq_requested = psw[F_I] && (psw[7:0] & pending) != 0;
    logic [2:0] irq_highest;
    always_comb begin
        irq_highest = '0;
        for (int l = 0; l < 8; ++l) if (psw[l] && pending[l]) irq_highest = 3'(l);
    end

    logic [15:0] addr, data, a;
    logic [31:0] shift;
    logic [15:0] remainder;
    logic [4:0] count;
    logic access_word, access_write, access_high;

    assign exec_states = states;
    assign exec_done = state == DONE;
    assign trace_psw = psw;
    assign trace_irq = irq_ack;

    // The destination, and the register pair that long operations align.
    wire [7:0] dest = dec.three ? op3 : op2;
    wire long_op = dec.cls == C_NORML || (dec.cls == C_SHIFT ? ir[2] : dec.a_word);
    wire two_op_mul = dec.cls == C_MUL && !dec.three;

    // Register file 18h-FFh as two byte lanes; words 0-11 are unused.
    (* ram_style = "distributed" *) logic [7:0] rf_lo [0:127];
    (* ram_style = "distributed" *) logic [7:0] rf_hi [0:127];
    wire lane = access_word ? access_high : addr[0];
    wire on_bus = addr[15:8] != 0;
    wire in_file = !on_bus && addr[7:3] >= 5'd3;
    wire in_psw = !on_bus && {addr[7:1], lane} == 8'h08;    // INT_MASK
    wire last_byte = !access_word || access_high;
    wire file_write = (state == ACCESS && access_write && in_file) || state == INIT;
    wire [15:0] file_data = {rf_hi[addr[7:1]], rf_lo[addr[7:1]]};
    always_ff @(posedge clk) begin
        if (file_write && (access_word || !addr[0])) rf_lo[addr[7:1]] <= data[7:0];
        if (file_write && (access_word || addr[0])) rf_hi[addr[7:1]] <= access_word ? data[15:8] : data[7:0];
    end

    // Fetches keep access_word low, so that addr passes through.
    wire [7:0] data_byte = access_word && access_high ? data[15:8] : data[7:0];
    assign bus_addr = {addr[15:1], lane};
    assign bus_wdata = data_byte;
    assign sfr_write = access_write;
    assign sfr_addr = {addr[4:1], lane};
    assign sfr_wdata = data_byte;

    // The adder: x + y or x - y, with a borrow or carry in. Bit 16 of the
    // sum is the carry or borrow out of a word, bit 8 that of a byte, and bit
    // 17 the borrow of a division step.
    typedef enum logic [2:0] {XS_ZERO, XS_ONE, XS_ADDR, XS_DATA, XS_PC, XS_REMAINDER} x_select_t;
    typedef enum logic [1:0] {YS_A, YS_OP1, YS_DATA, YS_CONST} y_select_t;
    x_select_t x_select;
    y_select_t y_select;
    logic [1:0] y_const;
    logic subtract, carry_in;
    logic [16:0] x;
    logic [15:0] y;
    wire [17:0] sum = {1'b0, x} + ({2'b00, y} ^ {18{subtract}}) + 18'(carry_in ^ subtract);
    always_comb begin
        case (x_select)
            XS_ONE: x = 17'd1;
            XS_ADDR: x = {1'b0, addr};
            XS_DATA: x = {1'b0, data};
            XS_PC: x = {1'b0, pc};
            XS_REMAINDER: x = {remainder, shift[31]};
            default: x = '0;
        endcase
        case (y_select)
            YS_A: y = a;
            YS_OP1: y = op1;
            YS_DATA: y = data;
            default: y = {14'b0, y_const};
        endcase
    end

    logic borrow;
    wire alu_subtract = dec.alu == OP_SUB || dec.alu == OP_CMP || dec.alu == OP_SUBC;
    always_comb begin
        x_select = XS_DATA;
        y_select = YS_OP1;
        y_const = 2'd1;
        subtract = 1'b0;
        carry_in = 1'b0;
        case (state)
            // The next instruction byte.
            INIT, F_OPCODE, F_POINTER, F_ONE, F_ONE_HIGH, F_TWO, F_THREE: begin
                x_select = XS_ADDR;
                y_select = YS_CONST;
                y_const = state == INIT ? 2'd2 : 2'd1;
            end
            // Jump targets; BR jumps to op1 itself.
            BODY, X_JBIT, X_DJNZ_JUMP, S_PUSHED: x_select = state == BODY && dec.cls == C_BR ? XS_ZERO : XS_PC;
            X_B: begin
                y_select = YS_A;
                subtract = alu_subtract;
                carry_in = dec.alu == OP_ADDC ? psw[F_C] : dec.alu == OP_SUBC && !psw[F_C];
            end
            X_UNARY: begin
                // NEG, DEC and INC
                x_select = ir[2:0] == 3'h3 ? XS_ZERO : XS_DATA;
                y_select = ir[2:0] == 3'h3 ? YS_DATA : YS_CONST;
                subtract = ir[2:0] != 3'h7;
            end
            X_DJNZ: begin y_select = YS_CONST; subtract = 1'b1; end
            // The pointer increment: 1, or 2 for words.
            X_POST: begin x_select = XS_ONE; carry_in = dec.a_word; end
            S_POPPED: begin y_select = YS_OP1; x_select = XS_ONE; carry_in = 1'b1; end
            S_POINTER: begin
                y_select = YS_CONST;
                y_const = 2'd2;
                subtract = !pops;
            end
            X_DIV_SIGNS: begin x_select = XS_ZERO; y_select = YS_A; subtract = 1'b1; end
            X_DIV_NEGATIVE: y_select = YS_A;
            X_DIV_NEG_LOW, X_DIV_SIGNED: begin x_select = XS_ZERO; y_select = YS_DATA; subtract = 1'b1; end
            X_DIV_NEG_HIGH: begin x_select = XS_ZERO; y_select = YS_DATA; subtract = 1'b1; carry_in = borrow; end
            X_DIV, X_DIV_REMAINDER: begin x_select = XS_REMAINDER; y_select = YS_A; subtract = 1'b1; end
            default: begin end     // EA_DATA: index + offset
        endcase
    end

    // Results and flags. An operation leaves its result in data, and the
    // flags follow from data in the next clock (flags_due), with the carry
    // and overflow noted with the result.
    logic flags_due, flags_arith, flag_carry, flag_overflow, flag_add;
    wire data_zero = data[7:0] == 0 && (!dec.a_word || data[15:8] == 0);
    wire data_negative = dec.a_word ? data[15] : data[7];
    wire top_x = dec.a_word ? x[15] : x[7];
    wire top_y = dec.a_word ? y[15] : y[7];
    wire top_sum = dec.a_word ? sum[15] : sum[7];
    wire carry_out = dec.a_word ? sum[16] : sum[8];
    wire overflow = subtract ? (top_x ^ top_y) & (top_x ^ top_sum) : ~(top_x ^ top_y) & (top_x ^ top_sum);
    wire extend = state == X_UNARY && ir[2:0] == 3'h6;

    // The shift register: C is the last bit shifted out, ST the OR of the
    // bits before it. Words and bytes use the upper end.
    wire right = dec.cls == C_SHIFT && ir[1:0] != 2'b01;
    wire fill = ir[1] && shift[31];
    wire shift_out = !right ? shift[31] : ir[2] ? shift[0] : dec.a_word ? shift[16] : shift[24];
    logic shift_carry, shift_sticky;
    // A short arithmetic shift by more than the width leaves C clear in the
    // reference.
    wire shift_over = ir[2:1] == 2'b01 && (dec.a_word ? op1[4:0] > 5'd16 : op1[4:0] > 5'd8);
    wire shift_zero = shift == 0;
    wire shift_done = count == 0 || (dec.cls == C_NORML && shift[31]);

    // Multiplier with registered operands and product. X_A extended the
    // bytes of a signed multiplication.
    logic signed [16:0] mul_a, mul_b;
    logic signed [31:0] mul_p;
    always_ff @(posedge clk) begin
        if (state == X_B) begin
            mul_a <= {dec.sgn && a[15], a};
            mul_b <= dec.a_word ? {dec.sgn && data[15], data} : {{9{dec.sgn && data[7]}}, data[7:0]};
        end
        mul_p <= 32'(mul_a * mul_b);
    end

    // Division of magnitudes. negative_n and negative_d are the signs of a
    // signed division, own_remainder says that tmp has the remainder already.
    logic negative_n, negative_d, own_remainder, quotient_wide;
    wire step_fits = !sum[17];
    wire last_step = count == 0;
    wire quotient_negative = negative_n != negative_d;
    // The quotient's low part with its sign is in data.
    wire quotient_overflow = quotient_wide ||
                             (dec.sgn && (quotient_negative ? !data_zero && !data_negative : data_negative));
    wire [7:0] remainder_byte = negative_n ? -tmp[7:0] : tmp[7:0];

    // Jump conditions.
    logic taken;
    wire clears_vt = dec.cls == C_JCC && ((ir[2:0] == 3'h0 && !taken) || (ir[3:0] == 4'h4 && !taken) ||
                                          (ir[3:0] == 4'hc && taken));
    always_comb begin
        case (ir[2:0])
            3'h0: taken = psw[F_ST];
            3'h1: taken = psw[F_C] && !psw[F_Z];
            3'h2: taken = psw[F_Z] || psw[F_N];
            3'h3: taken = psw[F_C];
            3'h4: taken = psw[F_VT];
            3'h5: taken = psw[F_V];
            3'h6: taken = psw[F_N];
            default: taken = psw[F_Z];
        endcase
        taken = taken == ir[3];
    end
    wire jbit_taken = data[{1'b0, ir[2:0]}] == ir[3];

    wire pops = !in_irq && (dec.cls == C_POP || dec.cls == C_RET || dec.cls == C_POPF);
    wire to_vector = in_irq || dec.cls == C_TRAP;
    wire load = dec.alu == OP_LD || dec.alu == OP_LDZE || dec.alu == OP_LDSE;
    wire state_t post = dec.indirect ? X_POST : DONE;
    wire fetching = state == F_OPCODE || state == F_POINTER || state == F_ONE || state == F_ONE_HIGH ||
                    state == F_TWO || state == F_THREE;

    // Where the operand byte sequence goes from here.
    wire state_t operands_end = dec.ea == EA_IMMREG || dec.ea == EA_IND || dec.ea == EA_IND1N || dec.ea == EA_IDX ?
                                EA_START : BODY;
    wire state_t after_first = dec.operands[1] ? F_TWO : operands_end;
    state_t next_byte;
    always_comb begin
        case (state)
            F_POINTER: next_byte = dec.ea == EA_IDX ? F_ONE : after_first;
            F_ONE: next_byte = dec.ea == EA_IMMW || dec.ea == EA_REL16 || (dec.ea == EA_IDX && opi[0]) ?
                               F_ONE_HIGH : after_first;
            F_ONE_HIGH: next_byte = after_first;
            F_TWO: next_byte = dec.ea == EA_RREL8 ? F_ONE : dec.operands[0] ? F_THREE : operands_end;
            default: next_byte = operands_end;
        endcase
    end

    // The value that data takes, and the address of the next access. Each has
    // one multiplexer whose selection follows from the state.
    typedef enum logic [3:0] {
        D_SUM, D_LOGIC, D_SHIFT_LOW, D_SHIFT_HIGH, D_SHIFT_TOP, D_PRODUCT_LOW, D_PRODUCT_HIGH, D_TMP,
        D_OP1, D_PC, D_PSW, D_FILE, D_BYTE, D_FILL, D_COUNT
    } data_select_t;
    typedef enum logic [2:0] {A_SUM, A_PC, A_DATA, A_OP1, A_TMP, A_VECTOR, A_PAGE} address_select_t;
    typedef enum logic [1:0] {P_OP2, P_DEST, P_POINTER, P_STACK} page_select_t;
    data_select_t data_select;
    address_select_t address_select;
    page_select_t page_select;
    logic load_low, load_high, load_address;
    logic clear_bit0, clear_bit1, set_bit1; // of addr: aligned long operands and their high words
    wire alu_logic = dec.alu == OP_AND || dec.alu == OP_OR || dec.alu == OP_XOR;
    wire push_operand = !to_vector && dec.cls == C_PUSH && ir[1:0] != 2'b01;
    wire [7:0] byte_value = state == BUS ? bus_rdata : state == SFR ? sfr_rdata : psw[7:0];
    // EXT and EXTB, LDSE; zero for CLR.
    wire fill_bit = state != BODY && (state == X_UNARY && dec.a_word ? data[15] : data[7]);
    logic [15:0] logic_value, data_value, address_value;
    logic [7:0] page_value;
    always_comb begin
        // Only NOT comes from a state without a second operand.
        if (state == X_UNARY) logic_value = ~data;
        else logic_value = dec.alu == OP_AND ? data & a : dec.alu == OP_OR ? data | a : data ^ a;
        case (data_select)
            D_LOGIC: data_value = logic_value;
            D_SHIFT_LOW: data_value = shift[15:0];
            D_SHIFT_HIGH: data_value = shift[31:16];
            D_SHIFT_TOP: data_value = {8'h00, shift[31:24]};
            D_PRODUCT_LOW: data_value = mul_p[15:0];
            D_PRODUCT_HIGH: data_value = mul_p[31:16];
            D_TMP: data_value = tmp;
            D_OP1: data_value = op1;
            D_PC: data_value = pc;
            D_PSW: data_value = psw;
            D_FILE: data_value = access_word ? file_data : {8'h00, addr[0] ? file_data[15:8] : file_data[7:0]};
            D_BYTE: data_value = {access_high ? byte_value : 8'h00, byte_value};
            D_FILL: data_value = {16{fill_bit}};
            // Also the remainder of a byte division, for the high byte.
            D_COUNT: data_value = {state == X_DIV_WRITE ? remainder_byte : 8'h00, 3'b000, ~count};
            default: data_value = sum[15:0];
        endcase
        case (page_select)
            P_DEST: page_value = dest;
            P_POINTER: page_value = opi;
            P_STACK: page_value = SP;
            default: page_value = op2;
        endcase
        case (address_select)
            A_PC: address_value = pc;
            A_DATA: address_value = data;
            A_OP1: address_value = op1;
            A_TMP: address_value = tmp;
            A_VECTOR: address_value = in_irq ? {12'h200, irq_level, 1'b0} : 16'h2010;
            A_PAGE: address_value = {8'h00, page_value};
            default: address_value = sum[15:0];
        endcase
    end

    always_comb begin
        data_select = D_SUM;
        {load_low, load_high} = 2'b00;
        case (state)
            ACCESS: if (in_psw) begin
                data_select = D_BYTE;
                {load_low, load_high} = {!access_write && !access_high, !access_write};
            end else begin
                data_select = D_FILE;
                {load_low, load_high} = {2{in_file && !access_write}};
            end
            BUS, SFR: begin
                data_select = D_BYTE;
                load_high = !access_write && (state == BUS ? bus_ready : sfr_ack);
                load_low = load_high && !access_high;
            end
            BODY: if (dec.cls == C_UNARY) begin
                data_select = D_FILL;
                {load_low, load_high} = {2{ir[2:0] == 3'h1}};
            end else begin
                data_select = D_OP1;
                {load_low, load_high} = {2{(dec.cls == C_ALU || dec.cls == C_MUL || dec.cls == C_DIV) && ir[1:0] == 2'b01}};
            end
            X_A: begin
                // LDSE; a byte read has cleared the high byte for LDZE.
                data_select = D_FILL;
                load_high = dec.cls == C_ALU && dec.alu == OP_LDSE;
            end
            X_B: begin
                data_select = alu_logic ? D_LOGIC : D_SUM;
                {load_low, load_high} = 2'b11;
            end
            X_MUL_LOW: begin data_select = D_PRODUCT_LOW; {load_low, load_high} = 2'b11; end
            X_HIGH: begin
                data_select = dec.cls == C_MUL ? D_PRODUCT_HIGH : dec.cls == C_DIV ? D_TMP : D_SHIFT_HIGH;
                {load_low, load_high} = 2'b11;
            end
            X_UNARY: begin
                data_select = extend ? D_FILL : ir[2:0] == 3'h2 ? D_LOGIC : D_SUM;
                {load_low, load_high} = {!extend || dec.a_word, 1'b1};
            end
            X_SHIFT: begin
                data_select = dec.cls == C_NORML ? D_COUNT : ir[2] ? D_SHIFT_LOW : dec.a_word ? D_SHIFT_HIGH : D_SHIFT_TOP;
                {load_low, load_high} = {2{shift_done}};
            end
            X_NORML_LOW, X_DIV_SIGNS, X_DIV_LOAD, X_DIV_QUOTIENT: begin
                data_select = D_SHIFT_LOW;
                {load_low, load_high} = 2'b11;
            end
            X_DIV_NEG_LOW: begin data_select = D_SHIFT_HIGH; {load_low, load_high} = 2'b11; end
            X_DIV_SIGNED: {load_low, load_high} = {2{quotient_negative}};
            X_DIV_WRITE: begin data_select = D_COUNT; load_high = !dec.a_word; end
            X_POST: {load_low, load_high} = {2{opi[0]}};
            X_DJNZ, S_POINTER: {load_low, load_high} = 2'b11;
            S_DATA: begin
                data_select = to_vector || dec.cls != C_PUSH ? (!in_irq && dec.cls == C_PUSHF ? D_PSW : D_PC) : D_OP1;
                {load_low, load_high} = {2{!pops && !push_operand}};
            end
            default: begin end
        endcase
    end

    always_comb begin
        address_select = A_PAGE;
        page_select = P_OP2;
        load_address = 1'b0;
        {clear_bit0, clear_bit1, set_bit1} = 3'b000;
        case (state)
            INIT: begin address_select = A_SUM; load_address = 1'b1; end
            IDLE: begin
                page_select = P_STACK;
                if (next_noirq || !irq_requested) address_select = A_PC;
                load_address = exec_start && !halted;
            end
            F_OPCODE, F_POINTER, F_ONE, F_ONE_HIGH, F_TWO, F_THREE: begin
                address_select = A_SUM;
                load_address = bus_valid && bus_ready;
            end
            EA_START: begin
                page_select = P_POINTER;
                if (dec.ea == EA_IMMREG) address_select = A_OP1;
                load_address = dec.ea == EA_IMMREG ? op1[7:4] != 0 : dec.ea != EA_IDX || opi[7:1] != 0;
            end
            BODY: case (dec.cls)
                // Register operands arrive in op1 with a zero high byte.
                C_UNARY: begin
                    address_select = A_OP1;
                    load_address = 1'b1;
                    // EXT and EXTB align their operand first.
                    clear_bit0 = ir[2:0] == 3'h6;
                    clear_bit1 = ir[2:0] == 3'h6 && dec.a_word;
                end
                C_SHIFT, C_NORML: begin
                    load_address = 1'b1;
                    clear_bit1 = long_op;
                end
                C_JBIT, C_DJNZ, C_ST: load_address = 1'b1;
                C_ALU, C_MUL, C_DIV: begin
                    address_select = A_OP1;
                    load_address = ir[1:0] != 2'b01;
                end
                C_PUSH, C_SCALL, C_LCALL, C_PUSHF, C_TRAP, C_POP, C_RET, C_POPF: begin
                    page_select = P_STACK;
                    load_address = 1'b1;
                end
                default: begin end
            endcase
            X_A: begin
                if (dec.cls == C_ALU && load) page_select = P_DEST;
                load_address = !(dec.cls == C_DIV && data_zero);
                // A two-operand multiplication aligns its destination.
                clear_bit0 = two_op_mul;
                clear_bit1 = (two_op_mul || dec.cls == C_DIV) && dec.a_word;
            end
            X_B: begin
                page_select = P_DEST;
                load_address = dec.cls != C_MUL && dec.alu != OP_CMP;
            end
            X_MUL_LOW: begin
                page_select = P_DEST;
                load_address = 1'b1;
                clear_bit1 = dec.a_word;
            end
            X_HIGH, X_SHIFT_LOW, X_DIV_LOW: set_bit1 = 1'b1;
            X_UNARY: set_bit1 = extend && dec.a_word;
            X_STORE, S_POP_STORE: begin address_select = A_OP1; load_address = 1'b1; end
            X_POST: begin page_select = P_POINTER; load_address = opi[0] && dec.autoinc; end
            X_SHIFT: begin
                if (dec.cls == C_NORML) address_select = A_OP1;
                load_address = shift_done;
                clear_bit1 = shift_done && dec.cls != C_NORML && ir[2];
            end
            X_NORML_LOW: {load_address, clear_bit1} = 2'b11;
            X_DIV_WRITE: begin load_address = 1'b1; clear_bit1 = dec.a_word; end
            S_DATA: begin
                address_select = pops ? A_TMP : A_OP1;
                load_address = pops || push_operand;
            end
            S_PUSH: begin address_select = A_TMP; load_address = 1'b1; end
            S_PUSHED: begin address_select = A_VECTOR; load_address = to_vector; end
            S_VECTOR: begin address_select = A_DATA; load_address = in_irq; end
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin
        if (load_low) data[7:0] <= data_value[7:0];
        if (load_high) data[15:8] <= data_value[15:8];
        if (load_address) addr <= address_value;
        if (clear_bit0) addr[0] <= 1'b0;
        if (clear_bit1) addr[1] <= 1'b0;
        if (set_bit1) addr[1] <= 1'b1;
        if (reset) begin
            addr <= '0;
            data <= 16'hffff;
        end
    end

    always_ff @(posedge clk) begin
        irq_ack <= 1'b0;
        trace_insn <= 1'b0;
        flags_due <= 1'b0;

        if (flags_due) begin
            psw[F_Z] <= data_zero;
            psw[F_N] <= data_negative;
            psw[F_C] <= flags_arith && flag_carry;
            psw[F_V] <= flags_arith && flag_overflow;
            if (flags_arith && flag_overflow && flag_add) psw[F_VT] <= 1'b1;
        end

        case (state)
            // The reference fills the internal RAM with FFh at reset.
            INIT: begin
                if (&addr[7:1]) begin
                    ready <= 1'b1;
                    state <= IDLE;
                end
            end
            // fetch_full(): the interrupt entry if one is due, then the
            // opcode.
            IDLE: if (exec_start) begin
                if (halted) begin
                    states <= 6'd4;
                    state <= DONE;
                end else if (!next_noirq && irq_requested) begin
                    irq_level <= irq_highest;
                    irq_ack <= 1'b1;
                    in_irq <= 1'b1;
                    read(1'b1, S_POINTER);
                end else fetch_opcode(pc);
            end

            // The register file and INT_MASK, the low byte of the PSW, answer
            // here.
            ACCESS: begin
                if (on_bus) begin
                    bus_valid <= 1'b1;
                    bus_write <= access_write;
                    state <= BUS;
                end else if (in_file) begin
                    state <= after;
                end else if (in_psw) begin
                    if (access_write) psw[7:0] <= data[7:0];
                    byte_done();
                end else begin
                    sfr_req <= 1'b1;
                    state <= SFR;
                end
            end
            BUS: if (bus_ready) begin
                if (last_byte) bus_valid <= 1'b0;
                byte_done();
            end
            SFR: if (sfr_ack) begin
                if (last_byte) sfr_req <= 1'b0;
                byte_done();
            end
            DONE: state <= IDLE;

            F_OPCODE: if (!bus_valid) begin
                // The opcode is in ir.
                dec <= decoded.d;
                states <= decoded.cycles;
                if (!decoded.valid) begin
                    // The reference loops forever on these opcodes.
                    halted <= 1'b1;
                    states <= 6'd4;
                    state <= DONE;
                end else begin
                    bus_valid <= decoded.d.ea != EA_NONE;
                    case (decoded.d.ea)
                        EA_NONE: state <= BODY;
                        EA_IND, EA_IND1N, EA_IDX: state <= F_POINTER;
                        EA_RREL8: state <= F_TWO;
                        default: state <= F_ONE;
                    endcase
                end
            end else if (bus_ready) begin
                ir <= {ir[8] || bus_rdata == 8'hfe, bus_rdata};
                if (bus_rdata != 8'hfe || ir[8]) bus_valid <= 1'b0;
            end
            F_POINTER: if (bus_ready) opi <= dec.ea == EA_IND1N ? {bus_rdata[7:1], 1'b0} : bus_rdata;
            F_ONE: if (bus_ready) begin
                op1[7:0] <= bus_rdata;
                case (dec.ea)
                    EA_REL8, EA_RREL8, EA_IDX: op1[15:8] <= {8{bus_rdata[7]}};
                    EA_REL11: op1[15:8] <= {{5{ir[2]}}, ir[2:0]};
                    default: op1[15:8] <= 8'h00;
                endcase
            end
            F_ONE_HIGH: if (bus_ready) op1[15:8] <= bus_rdata;
            F_TWO: if (bus_ready) op2 <= bus_rdata;
            F_THREE: if (bus_ready) op3 <= bus_rdata;

            // The pointer, the index register or a shift count of 10h or
            // more, which names the register that holds it.
            EA_START: begin
                state <= BODY;
                if (dec.ea == EA_IMMREG) begin
                    if (op1[7:4] != 0) read(1'b0, EA_DATA);
                end else if (dec.ea != EA_IDX || opi[7:1] != 0) read(1'b1, EA_DATA);
            end
            EA_DATA: begin
                op1 <= dec.ea == EA_IMMREG ? {11'b0, data[4:0]} : dec.ea == EA_IDX ? sum[15:0] : data;
                state <= BODY;
            end

            BODY: begin
                next_noirq <= 1'b0;
                state <= DONE;
                case (dec.cls)
                    // Register operands arrive in op1 with a zero high byte.
                    C_UNARY: begin
                        if (ir[2:0] == 3'h1) write(dec.a_word, DONE);
                        else read(dec.a_word, X_UNARY);
                    end
                    C_SHIFT, C_NORML: begin
                        read(dec.a_word || dec.cls == C_NORML, long_op ? X_SHIFT_LOW : X_SHIFT_HIGH);
                    end
                    C_SJMP, C_LJMP, C_BR: pc <= sum[15:0];
                    C_JBIT: read(1'b0, X_JBIT);
                    C_DJNZ: read(1'b0, X_DJNZ);
                    C_JCC: begin
                        if (taken) begin
                            pc <= sum[15:0];
                            states <= 6'd8;
                        end
                        if (clears_vt) psw[F_VT] <= 1'b0;
                    end
                    C_FLAG: case (ir[2:0])
                        3'h0: psw[F_C] <= 1'b0;
                        3'h1: psw[F_C] <= 1'b1;
                        3'h2: begin psw[F_I] <= 1'b0; next_noirq <= 1'b1; end
                        3'h3: begin psw[F_I] <= 1'b1; next_noirq <= 1'b1; end
                        3'h4: psw[F_VT] <= 1'b0;
                        3'h7: pc <= 16'h2080;
                        default: begin end
                    endcase
                    C_ALU, C_MUL, C_DIV: begin
                        if (dec.cls == C_DIV) psw[F_V] <= 1'b0;
                        if (ir[1:0] == 2'b01) state <= X_A;
                        else read(dec.a_word || dec.a_read16, X_A);
                    end
                    C_ST: read(dec.a_word, X_STORE);
                    C_PUSH, C_SCALL, C_LCALL, C_PUSHF, C_TRAP, C_POP, C_RET, C_POPF:
                        read(1'b1, S_POINTER);
                    default: begin end  // SKIP
                endcase
            end

            // ALU, multiply, divide and store bodies.
            X_A: begin
                a <= {dec.a_word ? data[15:8] : {8{dec.sgn && data[7]}}, data[7:0]};
                if (dec.cls == C_ALU && load) begin
                    write(dec.d_word, post);
                end else if (dec.cls == C_DIV) begin
                    if (data_zero) state <= post;
                    else read(1'b1, dec.a_word ? X_DIV_LOW : X_DIV_HIGH);
                end else begin
                    read(dec.a_word || dec.b_read16, X_B);
                end
            end
            X_B: begin
                note_flags(!alu_logic);
                if (dec.cls == C_MUL) begin
                    flags_due <= 1'b0;
                    state <= X_MUL;
                end else if (dec.alu == OP_CMP) state <= post;
                else write(dec.d_word, post);
            end
            X_MUL: state <= X_MUL_LOW;
            X_MUL_LOW: write(1'b1, dec.a_word ? X_HIGH : post);
            // The high word of a long result, after the low one.
            X_HIGH: write(1'b1, post);
            X_STORE: write(dec.a_word, post);
            X_POST: begin
                state <= DONE;
                if (opi[0]) begin
                    if (dec.cls != C_POP) states <= states + 1'b1;
                    if (dec.autoinc) write(1'b1, DONE);
                end
            end

            X_UNARY: begin
                // EXT writes the sign to the high word, EXTB the whole word.
                write(dec.a_word || extend, DONE);
                note_flags(ir[2:0] != 3'h2);
                if (extend) begin
                    flags_due <= 1'b0;
                    psw[F_Z] <= data_zero;
                    psw[F_N] <= data_negative;
                    psw[F_V] <= 1'b0;
                    psw[F_C] <= 1'b0;
                end
            end

            X_SHIFT_LOW: begin
                shift[15:0] <= data;
                read(1'b1, X_SHIFT_HIGH);
            end
            X_SHIFT_HIGH: begin
                shift[31:16] <= dec.a_word || dec.cls == C_NORML ? data : {data[7:0], 8'h00};
                if (!long_op) shift[15:0] <= 16'h0000;
                count <= dec.cls == C_NORML ? 5'd31 : op1[4:0];
                {shift_carry, shift_sticky} <= 2'b00;
                if (dec.cls == C_SHIFT && op1[4:0] == 0) states <= 6'd8;
                state <= X_SHIFT;
            end
            // SHR, SHL and SHRA by count, NORML until the top bit is set but
            // at most 31 times.
            X_SHIFT: if (!shift_done) begin
                count <= count - 1'b1;
                states <= states + 1'b1;
                shift_carry <= shift_out;
                shift_sticky <= shift_sticky || shift_carry;
                shift <= right ? {fill, shift[31:25], shift[24] && (dec.a_word || ir[2]), shift[23:17],
                                  shift[16] && ir[2], shift[15:1]} : {shift[30:0], 1'b0};
            end else begin
                psw[F_Z] <= shift_zero;
                psw[F_N] <= dec.cls == C_SHIFT && shift[31];
                psw[F_C] <= dec.cls == C_SHIFT && shift_carry && !shift_over;
                if (dec.cls == C_NORML) begin
                    // The count goes to the register that op1 names.
                    write(1'b0, X_NORML_LOW);
                end else begin
                    psw[F_V] <= 1'b0;
                    psw[F_ST] <= shift_sticky;
                    write(dec.a_word, ir[2] ? X_HIGH : DONE);
                end
            end
            X_NORML_LOW: write(1'b1, X_HIGH);

            X_JBIT: begin
                if (jbit_taken) begin
                    pc <= sum[15:0];
                    states <= 6'd9;
                end
                state <= DONE;
            end
            X_DJNZ: state <= X_DJNZ_JUMP;
            X_DJNZ_JUMP: begin
                if (data[7:0] != 0) begin
                    pc <= sum[15:0];
                    states <= 6'd9;
                end
                write(1'b0, DONE);
            end

            // Division. DIV takes the remainder of the unsigned dividend by
            // the sign-extended divisor. For a negative divisor that is one
            // conditional addition (X_DIV_NEGATIVE), for a positive one and a
            // negative dividend a division of its own (X_DIV_REMAINDER),
            // which rotates the dividend so that it is intact afterwards.
            X_DIV_LOW: begin
                shift[15:0] <= data;
                read(1'b1, X_DIV_HIGH);
            end
            X_DIV_HIGH: begin
                shift[31:16] <= data;
                if (!dec.a_word) shift[15:0] <= 16'h0000;
                state <= X_DIV_SIGNS;
            end
            X_DIV_SIGNS: begin
                negative_n <= dec.sgn && shift[31];
                negative_d <= dec.sgn && a[15];
                if (dec.sgn && a[15]) a <= sum[15:0];
                own_remainder <= dec.sgn && dec.a_word && (shift[31] || a[15]);
                remainder <= '0;
                count <= {dec.a_word, 4'hf};
                if (dec.sgn && dec.a_word && a[15]) state <= X_DIV_NEGATIVE;
                else if (dec.sgn && dec.a_word && shift[31]) state <= X_DIV_REMAINDER;
                else state <= dec.sgn && shift[31] ? X_DIV_NEG_LOW : X_DIV;
            end
            X_DIV_NEGATIVE: begin
                tmp <= &shift[31:16] && sum[16] ? sum[15:0] : data;
                state <= negative_n ? X_DIV_NEG_LOW : X_DIV;
            end
            X_DIV_REMAINDER: begin
                remainder <= step_fits ? sum[15:0] : x[15:0];
                shift <= {shift[30:0], shift[31]};
                count <= count - 1'b1;      // to 31 for the quotient
                if (last_step) state <= X_DIV_LOAD;
            end
            X_DIV_LOAD: begin
                tmp <= remainder;
                remainder <= '0;
                state <= X_DIV_NEG_LOW;
            end
            X_DIV_NEG_LOW: begin
                shift[15:0] <= sum[15:0];
                borrow <= sum[16];
                state <= X_DIV_NEG_HIGH;
            end
            X_DIV_NEG_HIGH: begin
                shift[31:16] <= sum[15:0];
                state <= X_DIV;
            end
            // The dividend turns into the quotient.
            X_DIV: begin
                remainder <= step_fits ? sum[15:0] : x[15:0];
                shift <= {shift[30:0], step_fits};
                count <= count - 1'b1;
                if (last_step) state <= X_DIV_QUOTIENT;
            end
            X_DIV_QUOTIENT: begin
                quotient_wide <= dec.a_word ? shift[31:16] != 0 : shift[15:8] != 0;
                if (!own_remainder) tmp <= remainder;
                state <= X_DIV_SIGNED;
            end
            X_DIV_SIGNED: state <= X_DIV_WRITE;
            X_DIV_WRITE: begin
                if (quotient_overflow) begin
                    psw[F_V] <= 1'b1;
                    psw[F_VT] <= 1'b1;
                end
                write(1'b1, dec.a_word ? X_HIGH : post);
            end

            // Stack: push forms, calls, interrupts, pops and returns. tmp has
            // the address of the stack access.
            S_POINTER: begin
                tmp <= pops ? data : sum[15:0];
                write(1'b1, S_DATA);
            end
            S_DATA: begin
                state <= S_PUSH;
                if (pops) read(1'b1, S_POPPED);
                else if (push_operand) read(1'b1, S_PUSH);
            end
            S_PUSH: write(1'b1, S_PUSHED);
            S_PUSHED: begin
                state <= DONE;
                if (to_vector) read(1'b1, S_VECTOR);
                else if (dec.cls == C_PUSH) begin
                    // The reference increments the pushed value and not the
                    // pointer, and stores that as the new pointer.
                    op1 <= data;
                    state <= post;
                end
                else if (dec.cls == C_PUSHF) begin
                    psw <= 16'h0000;
                    next_noirq <= 1'b1;
                end else pc <= sum[15:0];
            end
            S_VECTOR: begin
                pc <= data;
                in_irq <= 1'b0;
                state <= DONE;
                if (in_irq) fetch_opcode(data);
                else next_noirq <= 1'b1;
            end
            S_POPPED: begin
                state <= DONE;
                case (dec.cls)
                    C_RET: pc <= data;
                    C_POPF: begin
                        psw <= data;
                        next_noirq <= 1'b1;
                    end
                    default: begin
                        // The reference pops before it uses SP as a pointer.
                        if (dec.indirect && opi[7:1] == SP[7:1]) op1 <= sum[15:0];
                        state <= S_POP_STORE;
                    end
                endcase
            end
            S_POP_STORE: write(1'b1, post);
            default: state <= IDLE;
        endcase

        if (fetching && bus_valid && bus_ready) begin
            pc <= sum[15:0];
            if (state != F_OPCODE) begin
                state <= next_byte;
                if (next_byte == EA_START || next_byte == BODY) bus_valid <= 1'b0;
            end
        end

        if (reset) begin
            state <= INIT;
            access_word <= 1'b1;
            ready <= 1'b0;
            pc <= 16'h2080;
            psw <= '0;
            {next_noirq, in_irq, halted, bus_valid, bus_write, sfr_req} <= '0;
        end
    end

    // Notes the carry and overflow of the operation in this clock and has
    // the next clock update the flags. The logical operations clear both.
    task automatic note_flags(input logic arith);
        flags_due <= 1'b1;
        flags_arith <= arith;
        flag_carry <= carry_out ^ subtract;
        flag_overflow <= overflow;
        flag_add <= !subtract;
    endtask

    task automatic fetch_opcode(input logic [15:0] from);
        trace_insn <= 1'b1;
        trace_pc <= from;
        ir[8] <= 1'b0;
        access_word <= 1'b0;
        bus_write <= 1'b0;
        bus_valid <= 1'b1;
        state <= F_OPCODE;
    endtask

    // One byte of a bus or special function register access.
    task automatic byte_done();
        access_high <= 1'b1;
        if (last_byte) state <= after;
    endtask

    task automatic access(input logic word, input state_t continuation);
        access_word <= word;
        access_high <= 1'b0;
        after <= continuation;
        state <= ACCESS;
    endtask
    task automatic read(input logic word, input state_t continuation);
        access_write <= 1'b0;
        access(word, continuation);
    endtask
    task automatic write(input logic word, input state_t continuation);
        access_write <= 1'b1;
        access(word, continuation);
    endtask
endmodule
