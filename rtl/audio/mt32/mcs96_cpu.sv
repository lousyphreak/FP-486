// Instruction engine of the 8098 (MCS-96) as modelled by the MAME mcs96 core
// that Nuked-MT32 runs, including its quirks. Each exec_start runs one
// do_exec_full() fetch and instruction: the interrupt entry if one is
// requested, the opcode fetch and the instruction body. The accesses happen
// in the order of the reference code. exec_done returns the state count that
// the instruction charged; the time base in mt32_mcs96_io converts it to
// oscillator periods. Instruction timing therefore never depends on how long
// the board takes to answer the bus.
//
// The internal register file holds 18h-FFh as 16-bit words in distributed
// RAM, read without a clock of latency. Addresses 00h-17h are special
// function registers that are accessed a byte at a time, low byte first,
// because reads and writes of several of them have side effects.
//
// External, register and SFR accesses start in the state that needs them.
// The operand bytes of an instruction are fetched as one burst after the
// opcode (after the first operand byte for indexed forms, whose length it
// selects), and a state that completes the operands, the second ALU operand
// or the stack pointer update also starts the next step of the body. Because
// the bytes are fetched in order and the internal reads in between have no
// external effect, the bus sees exactly the reference's sequence.
module mt32_mcs96_cpu (
    input  wire        clk, reset,
    output logic       ready,
    input  wire        exec_start,
    output logic       exec_done,
    output logic [5:0] exec_states,
    // External bus, one byte per transfer. Requests hold until bus_ready.
    output logic       bus_valid, bus_write,
    output logic [15:0] bus_addr,
    output logic [7:0] bus_wdata,
    input  wire        bus_ready,
    input  wire [7:0]  bus_rdata,
    // Special function registers in mt32_mcs96_io.
    output logic       sfr_req, sfr_write,
    output logic [4:0] sfr_addr,
    output logic [7:0] sfr_wdata,
    input  wire        sfr_ack,
    input  wire [7:0]  sfr_rdata,
    input  wire [7:0]  pending,
    output logic       irq_ack,
    output logic [2:0] irq_level,
    // Instruction and interrupt trace for co-simulation.
    output logic       trace_insn,
    output logic [15:0] trace_pc, trace_psw,
    output logic       trace_irq,
    output logic       halted
);
    localparam int F_Z = 15, F_N = 14, F_V = 13, F_VT = 12, F_C = 11, F_I = 9, F_ST = 8;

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
        logic [5:0] cycles, cycles_inc;
    } decode_t;
    // An opcode that the reference does not execute is not valid.
    typedef struct packed {
        logic       valid;
        decode_t    d;
    } decoded_t;

    // Base state counts for the direct, immediate, indirect, indirect with
    // increment and indexed forms of the 40h-CFh groups.
    typedef struct packed {
        logic [5:0] dir, imm, ind, ind_inc, idx;
    } timing_t;

    function automatic timing_t group_timing(input logic signed_op, input logic [5:0] op);
        case (op)
            6'h10, 6'h11, 6'h12: return '{5, 6, 7, 8, 7};
            6'h13: return signed_op ? '{30, 31, 32, 33, 32} : '{26, 27, 28, 29, 28};
            6'h14, 6'h15, 6'h16: return '{5, 5, 7, 8, 7};
            6'h17: return signed_op ? '{22, 22, 24, 25, 24} : '{18, 18, 20, 21, 20};
            6'h18, 6'h19, 6'h1a, 6'h20, 6'h21, 6'h22, 6'h28, 6'h29, 6'h2a:
                return '{4, 5, 6, 7, 6};
            6'h1b: return signed_op ? '{29, 30, 31, 32, 31} : '{25, 26, 27, 28, 27};
            6'h1c, 6'h1d, 6'h1e, 6'h24, 6'h25, 6'h26, 6'h2b, 6'h2c, 6'h2d, 6'h2e, 6'h2f:
                return '{4, 4, 6, 7, 6};
            6'h1f: return signed_op ? '{21, 21, 23, 24, 23} : '{17, 17, 19, 20, 19};
            6'h23: return signed_op ? '{30, 30, 32, 33, 32} : '{25, 26, 28, 29, 28};
            6'h27: return signed_op ? '{21, 21, 24, 25, 1} : '{17, 17, 20, 21, 20};
            6'h30, 6'h31: return '{4, 4, 7, 8, 7};
            6'h32: return '{8, 8, 11, 12, 11};
            default: return '{12, 12, 14, 14, 14};  // POP
        endcase
    endfunction

    function automatic decoded_t decode(input logic [8:0] ist);
        decode_t d;
        logic valid;
        timing_t t;
        logic [7:0] op;
        op = ist[7:0];
        d = '0;
        valid = 1'b1;
        d.ea = EA_NONE;
        d.cycles = 6'd4;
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
                    d.ea = EA_IMMREG;
                    d.operands = 2;
                    d.a_word = !op[4];
                end
                4'hc, 4'hd, 4'he: begin
                    valid = !op[4];
                    d.cls = C_SHIFT;
                    d.ea = EA_IMMREG;
                    d.operands = 2;
                    d.a_word = 1'b1;
                end
                4'hf: begin
                    valid = !op[4];
                    d.cls = C_NORML;
                    d.ea = EA_BYTES;
                    d.operands = 2;
                end
                default: valid = 1'b0;  // XCH, XCHB and holes
            endcase
        end else if (op < 8'h30) begin
            d.cls = op[3] ? C_SCALL : C_SJMP;
            d.ea = EA_REL11;
            d.cycles = op[3] ? 6'd13 : 6'd8;
        end else if (op < 8'h40) begin
            d.cls = C_JBIT;
            d.ea = EA_RREL8;
        end else if (op < 8'hd0) begin
            t = group_timing(ist[8], ist[7:2]);
            d.operands = op < 8'h60 ? 2'd3 : op < 8'hc8 ? 2'd2 : 2'd1;
            d.three = op < 8'h60;
            // Row 4x/6x/8x/Ax are word operations, 5x/7x/9x/Bx byte ones.
            d.a_word = !op[4];
            d.d_word = !op[4];
            d.sgn = ist[8];
            case ({op[7:2], 2'b00})
                8'h40, 8'h60, 8'h50, 8'h70: begin d.cls = C_ALU; d.alu = OP_AND; end
                8'h44, 8'h64, 8'h54, 8'h74: begin d.cls = C_ALU; d.alu = OP_ADD; end
                8'h48, 8'h68, 8'h58, 8'h78: begin d.cls = C_ALU; d.alu = OP_SUB; end
                8'h4c, 8'h6c, 8'h5c, 8'h7c: begin
                    d.cls = C_MUL;
                    d.d_word = 1'b1;
                    d.a_read16 = ist == 9'h17f;
                    d.b_read16 = ist == 9'h17c;
                end
                8'h80, 8'h90: begin d.cls = C_ALU; d.alu = OP_OR; end
                8'h84, 8'h94: begin d.cls = C_ALU; d.alu = OP_XOR; end
                8'h88, 8'h98: begin d.cls = C_ALU; d.alu = OP_CMP; end
                8'h8c, 8'h9c: d.cls = C_DIV;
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
                2'b00: begin d.ea = EA_BYTES; d.cycles = t.dir; end
                2'b01: begin d.ea = d.a_word ? EA_IMMW : EA_BYTES; d.cycles = t.imm; end
                2'b10: begin
                    d.ea = EA_IND;
                    d.cycles = t.ind;
                    d.cycles_inc = t.ind_inc;
                    d.indirect = 1'b1;
                    // SUB indirect with three operands uses the indexed tail,
                    // which charges the same states but leaves the pointer.
                    d.autoinc = op != 8'h4a;
                end
                default: begin d.ea = EA_IDX; d.cycles = t.idx; end
            endcase
        end else if (op < 8'he0) begin
            d.cls = C_JCC;
            d.ea = EA_REL8;
        end else begin
            case (op)
                8'he0: begin d.cls = C_DJNZ; d.ea = EA_RREL8; end
                8'he3: begin d.cls = C_BR; d.ea = EA_IND1N; d.operands = 1; d.cycles = 6'd8; end
                8'he7: begin d.cls = C_LJMP; d.ea = EA_REL16; d.cycles = 6'd8; end
                8'hef: begin d.cls = C_LCALL; d.ea = EA_REL16; d.cycles = 6'd13; end
                8'hf0: begin d.cls = C_RET; d.cycles = 6'd12; end
                8'hf2: begin d.cls = C_PUSHF; d.cycles = 6'd8; end
                8'hf3: begin d.cls = C_POPF; d.cycles = 6'd9; end
                8'hf7: begin d.cls = C_TRAP; d.cycles = 6'd21; end
                8'hf8, 8'hf9, 8'hfa, 8'hfb, 8'hfc, 8'hfd, 8'hff: d.cls = C_FLAG;
                default: valid = 1'b0;
            endcase
        end
        return '{valid: valid, d: d};
    endfunction

    typedef enum logic [2:0] {A_FETCH, A_RREG, A_WREG, A_RANY, A_WANY} access_t;
    typedef enum logic [5:0] {
        INIT, IDLE, IRQ_SP, IRQ_PUSH, IRQ_VECTOR, IRQ_PC, OPCODE, PREFIXED, IDX_REST, OPERANDS,
        EA_POINTER, EA_INDEX_ADD, EA_COUNT_READ,
        X_START, X_A, X_B, X_B_HIGH, X_COMPUTE, X_MUL, X_DIV, X_DIV_SIGNED, X_WRITE_HIGH,
        X_POST, X_UNARY, X_SHIFT_HIGH, X_SHIFT, X_NORML, X_NORML_WRITE, X_NORML_WRITE2,
        X_JBIT, X_DJNZ, X_STACK, X_STACK_WRITE, X_STACK_DATA, X_STACK_STORE, X_POP_READ, X_POP_STORE,
        X_RET, X_POPF, X_TRAP, DONE,
        ACC_BUS, ACC_SFR
    } state_t;
    state_t state, ret_state;

    // Register file 18h-FFh as two byte lanes with asynchronous reads; words
    // 0-11 are unused. A write is requested in one clock and lands at the end
    // of the next, before any read that a later state starts can be used.
    // Distributed RAM: a read starts the effective address and access decode
    // in the same clock, which block RAM's slower output would not leave
    // time for.
    (* ram_style = "distributed" *) logic [7:0] rf_lo [0:127];
    (* ram_style = "distributed" *) logic [7:0] rf_hi [0:127];
    logic [15:0] rf_wdata;
    logic [6:0] rf_waddr, rf_raddr, init_count;
    logic rf_we_lo, rf_we_hi;
    wire [15:0] rf_rdata = {rf_hi[rf_raddr], rf_lo[rf_raddr]};
    always_ff @(posedge clk) begin
        if (rf_we_lo) rf_lo[rf_waddr] <= rf_wdata[7:0];
        if (rf_we_hi) rf_hi[rf_waddr] <= rf_wdata[15:8];
    end

    logic [15:0] pc, psw, op1, tmp16, va, vb, vb_high;
    logic [31:0] tmp;
    logic [7:0] op2, op3, opi;
    logic [3:0] ist;   // low opcode bits that select the operation in a class
    decode_t dec;
    logic next_noirq;
    logic [5:0] states;

    // Access engine. A register file read returns its data combinationally
    // in the state that follows the request; bus and SFR reads return it in
    // acc_reg. Instruction bytes go to ob[] in fetch order.
    access_t acc_kind;
    logic acc_word, acc_second, acc_ram, acc_ram_word, acc_ram_odd;
    logic [15:0] acc_reg;
    logic [7:0] acc_wdata_high;
    logic [7:0] ob [0:3];
    logic [1:0] fetch_index;
    logic [2:0] fetch_count;
    wire [15:0] acc_rdata = !acc_ram ? acc_reg :
                            acc_ram_word ? rf_rdata : {8'h00, acc_ram_odd ? rf_rdata[15:8] : rf_rdata[7:0]};

    // Multiplier and divider.
    logic signed [16:0] mul_a, mul_b;
    logic [31:0] mul_p;
    logic [1:0] mul_wait;
    logic [31:0] div_n, div_q;
    logic [15:0] div_d;
    logic [16:0] div_r;
    logic [4:0] div_count;
    logic div_second;

    wire [7:0] irq_pending = psw[7:0] & pending;
    wire irq_requested = psw[F_I] && irq_pending != 0;
    // After the body, indirect forms update their pointer.
    wire state_t post_next = dec.indirect ? X_POST : DONE;

    assign trace_psw = psw;
    assign trace_irq = irq_ack;
    assign exec_states = states;

    // Multiplier with registered operands and product.
    always_ff @(posedge clk) mul_p <= 32'(mul_a * mul_b);

    // Operand bytes after the opcode, except the first byte of an indexed
    // form, which decides how many follow.
    function automatic logic [2:0] operand_bytes(input ea_t ea, input logic [1:0] operands);
        case (ea)
            EA_REL8, EA_REL11, EA_IND1N: return 3'd1;
            EA_REL16, EA_RREL8, EA_IMMREG: return 3'd2;
            EA_IMMW: return 3'(operands) + 3'd1;
            default: return 3'(operands);  // EA_BYTES, EA_IND
        endcase
    endfunction

    function automatic logic [15:0] sext8(input logic [7:0] v);
        return {{8{v[7]}}, v};
    endfunction

    // do_add, do_sub and their byte and carry forms: v1 + v2 + carry or
    // v1 - v2 - borrow. They replace Z, N, C and V. Subtraction sets C when
    // nothing is borrowed, and only addition sets VT on overflow.
    function automatic logic [31:0] arith(input logic word, sub, carry, input logic [15:0] v1, v2,
                                          input logic [15:0] psw_in);
        logic [16:0] sum;
        logic [15:0] r, p;
        logic ovf, top_v1, top_v2, top_r, out;
        if (word) begin
            sum = sub ? {1'b0, v1} - {1'b0, v2} - 17'(carry) : {1'b0, v1} + {1'b0, v2} + 17'(carry);
            r = sum[15:0];
            {top_v1, top_v2, top_r, out} = {v1[15], v2[15], r[15], sum[16]};
        end else begin
            sum = sub ? {9'b0, v1[7:0]} - {9'b0, v2[7:0]} - 17'(carry) : {9'b0, v1[7:0]} + {9'b0, v2[7:0]} + 17'(carry);
            r = {8'h00, sum[7:0]};
            {top_v1, top_v2, top_r, out} = {v1[7], v2[7], r[7], sum[8]};
        end
        ovf = sub ? (top_v1 ^ top_v2) & (top_v1 ^ top_r) : ~(top_v1 ^ top_v2) & (top_v1 ^ top_r);
        p = psw_in;
        p[F_Z] = word ? r == 0 : r[7:0] == 0;
        p[F_N] = top_r;
        p[F_C] = sub ? !out : out;
        p[F_V] = ovf;
        if (ovf && !sub) p[F_VT] = 1'b1;
        return {p, r};
    endfunction

    // Two steps of the restoring division: {dividend and quotient, remainder}.
    function automatic logic [48:0] div_step(input logic [31:0] n, input logic [16:0] r,
                                             input logic [15:0] d);
        logic [31:0] lv;
        logic [16:0] rr;
        lv = n;
        rr = r;
        for (int k = 0; k < 2; ++k) begin
            rr = {rr[15:0], lv[31]};
            lv = {lv[30:0], 1'b0};
            if (rr >= {1'b0, d}) begin
                rr = rr - {1'b0, d};
                lv[0] = 1'b1;
            end
        end
        return {lv, rr};
    endfunction

    // NOT, NEG, DEC, INC, EXT and their byte forms: {PSW, result}.
    function automatic logic [31:0] unary(input logic [2:0] op, input logic word, input logic [15:0] v1,
                                          input logic [15:0] psw_in);
        logic [15:0] r16, p;
        p = psw_in;
        r16 = v1;
        case (op)
            3'h2: begin  // NOT
                r16 = ~v1;
                p[F_Z] = word ? r16 == 0 : r16[7:0] == 0;
                p[F_N] = word ? r16[15] : r16[7];
                p[F_V] = 1'b0;
                p[F_C] = 1'b0;
            end
            3'h6: begin  // EXT, EXTB
                p[F_Z] = word ? v1 == 0 : v1[7:0] == 0;
                p[F_N] = word ? v1[15] : v1[7];
                p[F_V] = 1'b0;
                p[F_C] = 1'b0;
                r16 = word ? {16{v1[15]}} : sext8(v1[7:0]);
            end
            default: begin  // NEG, DEC, INC
                if (op == 3'h3) {p, r16} = arith(word, 1'b1, 1'b0, 16'h0000, v1, psw_in);
                else {p, r16} = arith(word, op != 3'h7, 1'b0, v1, 16'h0001, psw_in);
            end
        endcase
        return {p, r16};
    endfunction

    // SHR, SHL, SHRA and their byte and long forms by n.
    typedef struct packed {
        logic [15:0] p;     // PSW
        logic [31:0] lr;    // long result
        logic [15:0] r16;   // word or byte result
    } shift_t;
    function automatic shift_t shift(input logic [2:0] op, input logic word, input logic [5:0] n,
                                     input logic [15:0] high, low, input logic [15:0] psw_in);
        logic [15:0] v1, r16, p;
        logic [31:0] lv, lr;
        p = psw_in;
        p[F_Z] = 1'b0;
        p[F_N] = 1'b0;
        p[F_C] = 1'b0;
        p[F_V] = 1'b0;
        p[F_ST] = 1'b0;
        r16 = 16'h0000;
        if (op[2]) begin
            lv = {high, low};
            case (op[1:0])
                2'b00: begin
                    if (n >= 2 && (lv & (32'hffffffff >> (33 - n))) != 0) p[F_ST] = 1'b1;
                    if (n >= 1 && lv[n - 1]) p[F_C] = 1'b1;
                    lr = lv >> n;
                end
                2'b01: begin
                    if (n >= 2 && (lv & (32'hffffffff << (33 - n))) != 0) p[F_ST] = 1'b1;
                    if (n >= 1 && lv[32 - n]) p[F_C] = 1'b1;
                    lr = lv << n;
                end
                default: begin
                    if (n >= 2 && (lv & (32'hffffffff >> (33 - n))) != 0) p[F_ST] = 1'b1;
                    if (n >= 1 && lv[n - 1]) p[F_C] = 1'b1;
                    lr = 32'($signed(lv) >>> n);
                end
            endcase
            p[F_Z] = lr == 0;
            p[F_N] = lr[31];
        end else begin
            v1 = word ? high : {8'h00, high[7:0]};
            if (word) begin
                case (op[1:0])
                    2'b01: begin
                        if (n >= 2 && (32'(v1) & (32'h0000ffff << (n <= 16 ? 17 - n : 0))) != 0) p[F_ST] = 1'b1;
                        if (n >= 1 && n <= 16 && v1[16 - n]) p[F_C] = 1'b1;
                        lr = 32'(v1) << n;
                        r16 = lr[15:0];
                    end
                    default: begin
                        if (n >= 2 && (v1 & (16'hffff >> (n <= 16 ? 17 - n : 0))) != 0) p[F_ST] = 1'b1;
                        if (n >= 1 && n <= 16 && v1[n - 1]) p[F_C] = 1'b1;
                        lr = op[1] ? 32'($signed({{16{v1[15]}}, v1}) >>> n) : 32'(v1) >> n;
                        r16 = lr[15:0];
                    end
                endcase
                p[F_Z] = r16 == 0;
                p[F_N] = r16[15];
            end else begin
                case (op[1:0])
                    2'b01: begin
                        if (n >= 2 && (32'(v1) & (32'h000000ff << (n <= 8 ? 9 - n : 0))) != 0) p[F_ST] = 1'b1;
                        if (n >= 1 && n <= 8 && v1[8 - n]) p[F_C] = 1'b1;
                        lr = 32'(v1) << n;
                    end
                    default: begin
                        if (n >= 2 && (v1 & (16'h00ff >> (n <= 8 ? 9 - n : 0))) != 0) p[F_ST] = 1'b1;
                        if (n >= 1 && n <= 8 && v1[n - 1]) p[F_C] = 1'b1;
                        lr = op[1] ? 32'($signed({{24{v1[7]}}, v1[7:0]}) >>> n) : 32'(v1) >> n;
                    end
                endcase
                r16 = {8'h00, lr[7:0]};
                p[F_Z] = r16[7:0] == 0;
                p[F_N] = r16[7];
            end
        end
        return '{p: p, lr: lr, r16: r16};
    endfunction

    // NORML: the shift that brings the top set bit to bit 31, at most 31.
    function automatic logic [4:0] norml_count(input logic [31:0] lv);
        logic [4:0] cnt;
        cnt = 5'd31;
        for (int k = 30; k >= 0; --k) if (lv[31 - k]) cnt = 5'(k);
        return cnt;
    endfunction

    // Results of the multi-clock bodies, from the registered operands and
    // the access data of this clock.
    wire [48:0] div_next = div_step(div_n, div_r, div_d);
    wire [31:0] unary_result = unary(ist[2:0], dec.a_word, acc_rdata, psw);
    wire [5:0] shift_n = op1[5:0];
    shift_t shift_result;
    assign shift_result = shift(ist[2:0], dec.a_word, shift_n, acc_rdata, vb, psw);
    wire [31:0] norml_lv = {acc_rdata, vb};
    wire [4:0] norml_cnt = norml_count(norml_lv);
    wire [31:0] norml_lr = norml_lv << norml_cnt;
    wire jbit_taken = acc_rdata[{1'b0, ist[2:0]}] == ist[3];
    wire [7:0] djnz_count = acc_rdata[7:0] - 8'd1;

    // Signs, quotient, remainder and overflow of a finished division.
    wire neg_n = dec.a_word ? vb_high[15] : vb[15];
    wire neg_d = dec.a_word ? va[15] : va[7];
    // The overflow checks look at the full quotient; the results keep the
    // low 16 bits. A negative divisor converts to 2^32 - |d|, so the
    // remainder subtracts it at most once.
    wire [31:0] div_quotient = div_second ? div_q : div_n;
    wire [31:0] div_signed = neg_n != neg_d ? -div_quotient : div_quotient;
    // Only the carry and the low half of the sum are read.
    /* verilator lint_off UNUSEDSIGNAL */
    wire [32:0] div_wide = {1'b0, vb_high, vb} + {17'h00000, -va};
    /* verilator lint_on UNUSEDSIGNAL */
    wire [15:0] div_lq = dec.sgn ? div_signed[15:0] : div_quotient[15:0];
    wire [15:0] div_lr = !dec.sgn ? div_r[15:0] :
                         dec.a_word ? (neg_d ? (div_wide[32] ? div_wide[15:0] : vb[15:0]) : div_r[15:0]) :
                         neg_n ? -div_r[15:0] : div_r[15:0];
    wire div_ovf = !dec.sgn ? (dec.a_word ? div_quotient > 32'h0000ffff : div_quotient > 32'h000000ff) :
                   dec.a_word ? $signed(div_signed) > 32'sd32767 || $signed(div_signed) < -32'sd32768 :
                   $signed(div_signed[15:0]) > 16'sd127 || $signed(div_signed[15:0]) < -16'sd128;

    // The operands of the body, the last ALU operand or the new stack pointer
    // of a call or push are complete in this clock, and the next step starts
    // in the same clock (see the end of the state machine).
    wire [15:0] offset = opi[0] ? {ob[1], ob[0]} : sext8(ob[0]);
    logic body, alu, stack;
    logic [15:0] body1, alu_a, alu_b, stack_addr;
    logic [7:0] body2, body3;
    always_comb begin
        stack = 1'b0;
        stack_addr = tmp16;
        alu = 1'b0;
        alu_a = va;
        alu_b = vb;
        body = 1'b0;
        body1 = op1;
        body2 = op2;
        body3 = op3;
        case (state)
            OPERANDS: case (dec.ea)
                EA_REL8: begin body = 1'b1; body1 = sext8(ob[0]); body2 = op2; body3 = op3; end
                EA_REL11: begin body = 1'b1; body1 = {{5{ist[2]}}, ist[2:0], ob[0]}; body2 = op2; body3 = op3; end
                EA_REL16: begin body = 1'b1; body1 = {ob[1], ob[0]}; body2 = op2; body3 = op3; end
                EA_RREL8: begin body = 1'b1; body1 = sext8(ob[1]); body2 = ob[0]; body3 = op3; end
                EA_BYTES: begin body = 1'b1; body1 = {8'h00, ob[0]}; body2 = ob[1]; body3 = ob[2]; end
                // A count below 10h is immediate.
                EA_IMMREG: if (ob[0] < 8'h10) begin body = 1'b1; body1 = {8'h00, ob[0]}; body2 = ob[1]; body3 = op3; end
                EA_IMMW: begin body = 1'b1; body1 = {ob[1], ob[0]}; body2 = ob[2]; body3 = ob[3]; end
                EA_IND, EA_IND1N: begin end
                default: if (opi[7:1] == 0) begin  // EA_IDX without an index register
                    body = 1'b1;
                    body1 = offset;
                    body2 = opi[0] ? ob[2] : ob[1];
                    body3 = opi[0] ? ob[3] : ob[2];
                end
            endcase
            EA_POINTER: begin body = 1'b1; body1 = acc_rdata; body2 = op2; body3 = op3; end
            EA_INDEX_ADD: begin body = 1'b1; body1 = op1 + acc_rdata; body2 = op2; body3 = op3; end
            EA_COUNT_READ: begin body = 1'b1; body1 = {11'b0, acc_rdata[4:0]}; body2 = op2; body3 = op3; end
            X_START: begin body = 1'b1; body1 = op1; body2 = op2; body3 = op3; end
            // The loads need no B operand.
            X_A: if (dec.cls == C_ALU && (dec.alu == OP_LD || dec.alu == OP_LDZE || dec.alu == OP_LDSE)) begin
                alu = 1'b1;
                alu_a = dec.a_word ? acc_rdata : {8'h00, acc_rdata[7:0]};
            end
            X_B: if (dec.cls == C_ALU) begin
                alu = 1'b1;
                alu_b = acc_rdata;
            end
            // A call's or PUSHF's external stack write needs nothing that the
            // SP write changes, so it starts at once.
            X_STACK: if (dec.cls != C_PUSH && acc_rdata - 16'd2 >= 16'h0100) begin
                stack = 1'b1;
                stack_addr = acc_rdata - 16'd2;
            end
            X_STACK_WRITE: stack = 1'b1;
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin
        exec_done <= 1'b0;
        irq_ack <= 1'b0;
        trace_insn <= 1'b0;
        rf_we_lo <= 1'b0;
        rf_we_hi <= 1'b0;

        if (reset) begin
            state <= INIT;
            init_count <= 7'd0;
            ready <= 1'b0;
            pc <= 16'h2080;
            psw <= '0;
            next_noirq <= 1'b0;
            halted <= 1'b0;
            bus_valid <= 1'b0;
            bus_write <= 1'b0;
            bus_addr <= '0;
            bus_wdata <= '0;
            sfr_req <= 1'b0;
            acc_ram <= 1'b0;
            states <= 6'd4;
        end else begin
            case (state)
                // The reference fills the internal RAM with FFh at reset.
                INIT: begin
                    rf_we_lo <= 1'b1;
                    rf_we_hi <= 1'b1;
                    rf_waddr <= init_count;
                    rf_wdata <= 16'hffff;
                    init_count <= init_count + 1'b1;
                    if (init_count == 7'd127) begin
                        ready <= 1'b1;
                        state <= IDLE;
                    end
                end
                // fetch_full(): the interrupt entry if one is due, then the
                // opcode.
                IDLE: if (exec_start) begin
                    if (halted) begin
                        states <= 6'd4;
                        finish();
                    end else if (!next_noirq && irq_requested) begin
                        for (int l = 0; l < 8; ++l) if (irq_pending[l]) irq_level <= 3'(l);
                        irq_ack <= 1'b1;
                        read_reg(1'b1, 8'h18, IRQ_SP);
                    end else begin
                        trace_insn <= 1'b1;
                        trace_pc <= pc;
                        fetch(3'd1, OPCODE);
                    end
                end
                IRQ_SP: begin
                    tmp16 <= acc_rdata - 16'd2;
                    write_reg(1'b1, 8'h18, acc_rdata - 16'd2, IRQ_PUSH);
                end
                IRQ_PUSH: write_any(1'b1, tmp16, pc, IRQ_VECTOR);
                IRQ_VECTOR: read_any(1'b1, {12'h200, irq_level, 1'b0}, IRQ_PC);
                IRQ_PC: begin
                    pc <= acc_rdata;
                    trace_insn <= 1'b1;
                    trace_pc <= acc_rdata;
                    start_fetch(acc_rdata, 3'd1, OPCODE);
                end
                OPCODE: if (ob[0] == 8'hfe) fetch(3'd1, PREFIXED);
                    else begin_operands({1'b0, ob[0]});
                PREFIXED: begin_operands({1'b1, ob[0]});
                IDX_REST: begin
                    // The pointer byte selects a one- or two-byte offset.
                    opi <= ob[0];
                    fetch(3'(dec.operands) + (ob[0][0] ? 3'd1 : 3'd0), OPERANDS);
                end
                OPERANDS: begin
                    case (dec.ea)
                        // The body starts at once (body).
                        EA_REL8, EA_REL11, EA_REL16, EA_RREL8, EA_BYTES, EA_IMMW: begin end
                        EA_IMMREG: begin
                            // A count of 10h or more names the register that
                            // holds it.
                            op1 <= {8'h00, ob[0]};
                            op2 <= ob[1];
                            if (ob[0] >= 8'h10) read_reg(1'b0, ob[0], EA_COUNT_READ);
                        end
                        EA_IND, EA_IND1N: begin
                            opi <= dec.ea == EA_IND1N ? {ob[0][7:1], 1'b0} : ob[0];
                            op2 <= ob[1];
                            op3 <= ob[2];
                            read_reg(1'b1, ob[0], EA_POINTER);
                        end
                        default: begin  // EA_IDX
                            op1 <= offset;
                            op2 <= opi[0] ? ob[2] : ob[1];
                            op3 <= opi[0] ? ob[3] : ob[2];
                            opi[0] <= 1'b0;
                            if (opi[7:1] != 0) read_reg(1'b1, {opi[7:1], 1'b0}, EA_INDEX_ADD);
                        end
                    endcase
                end
                // The operands are complete; the body starts (body).
                EA_POINTER, EA_INDEX_ADD, EA_COUNT_READ, X_START: begin end

                // ALU, multiply, divide and store bodies.
                X_A: begin
                    va <= dec.a_word ? acc_rdata : {8'h00, acc_rdata[7:0]};
                    if (dec.cls == C_ST) begin
                        read_reg(dec.a_word, op2, X_COMPUTE);
                    end else if (dec.cls == C_DIV && (dec.a_word ? acc_rdata == 0 : acc_rdata[7:0] == 0)) begin
                        go(post_next);
                    end else if (dec.cls == C_ALU && (dec.alu == OP_LD || dec.alu == OP_LDZE || dec.alu == OP_LDSE)) begin
                        // The loads go straight to the ALU (alu).
                    end else if (dec.cls == C_DIV) begin
                        read_reg(1'b1, op2, dec.a_word ? X_B_HIGH : X_B);
                    end else begin
                        read_reg(dec.a_word || dec.b_read16, op2, X_B);
                    end
                end
                X_B_HIGH: begin
                    vb <= acc_rdata;
                    read_reg(1'b1, op2 + 8'd2, X_B);
                end
                X_B: begin
                    if (dec.cls == C_DIV && dec.a_word) vb_high <= acc_rdata;
                    else vb <= acc_rdata;
                    // The ALU operations start at once (alu).
                    if (dec.cls != C_ALU) state <= X_COMPUTE;
                end
                X_COMPUTE: begin
                    case (dec.cls)
                        C_ST: begin
                            if (ist[1:0] == 2'b00) write_reg(dec.a_word, op1[7:0], acc_rdata, post_next);
                            else write_any(dec.a_word, op1, acc_rdata, post_next);
                        end
                        C_MUL: begin
                            if (dec.a_word) begin
                                mul_a <= dec.sgn ? {va[15], va} : {1'b0, va};
                                mul_b <= dec.sgn ? {vb[15], vb} : {1'b0, vb};
                            end else begin
                                mul_a <= dec.sgn ? 17'(signed'(va[7:0])) : {9'b0, va[7:0]};
                                mul_b <= dec.sgn ? 17'(signed'(vb[7:0])) : {9'b0, vb[7:0]};
                            end
                            mul_wait <= 2'd1;
                            state <= X_MUL;
                        end
                        C_DIV: begin
                            // Unsigned magnitudes; the signs are applied after.
                            if (dec.a_word) begin
                                div_n <= dec.sgn && vb_high[15] ? -{vb_high, vb} : {vb_high, vb};
                                div_d <= dec.sgn && va[15] ? -va : va;
                            end else begin
                                div_n <= {16'b0, dec.sgn && vb[15] ? -vb : vb};
                                div_d <= {8'b0, dec.sgn && va[7] ? -va[7:0] : va[7:0]};
                            end
                            div_r <= '0;
                            div_count <= 5'd0;
                            div_second <= 1'b0;
                            state <= X_DIV;
                        end
                        default: begin end
                    endcase
                end
                X_MUL: if (mul_wait != 0) mul_wait <= mul_wait - 1'b1;
                    else begin
                        tmp <= mul_p[31:0];
                        write_reg(1'b1, dec.three ? op3 : op2, mul_p[15:0],
                                  dec.a_word ? X_WRITE_HIGH : post_next);
                    end
                // Restoring division of magnitudes, two quotient bits per
                // clock. div_n turns into the quotient. Instruction timing
                // comes from the state count, so the clocks spent here only
                // use the CPU's share of fabric time.
                X_DIV: begin
                    {div_n, div_r} <= div_next;
                    div_count <= div_count + 1'b1;
                    if (div_count == 5'd15) state <= X_DIV_SIGNED;
                end
                X_DIV_SIGNED: begin
                    if (dec.sgn && dec.a_word && !div_second && neg_n && !neg_d) begin
                        // DIV takes the remainder of the unsigned dividend
                        // by the sign-extended divisor, which for a positive
                        // divisor needs a second division.
                        div_q <= div_n;
                        div_n <= {vb_high, vb};
                        div_r <= '0;
                        div_count <= 5'd0;
                        div_second <= 1'b1;
                        state <= X_DIV;
                    end else begin
                        if (div_ovf) begin
                            psw[F_V] <= 1'b1;
                            psw[F_VT] <= 1'b1;
                        end
                        if (dec.a_word) begin
                            tmp <= {div_lr[15:0], div_lq[15:0]};
                            write_reg(1'b1, op2, div_lq[15:0], X_WRITE_HIGH);
                        end else write_reg(1'b1, op2, {div_lr[7:0], div_lq[7:0]}, post_next);
                    end
                end
                X_WRITE_HIGH: write_reg(1'b1, (dec.three ? op3 : op2) + 8'd2, tmp[31:16], post_next);
                X_POST: begin
                    if (dec.indirect && opi[0]) begin
                        states <= dec.cycles_inc;
                        if (dec.autoinc) write_reg(1'b1, opi, op1 + (dec.a_word ? 16'd2 : 16'd1), DONE);
                        else finish();
                    end else finish();
                end

                X_UNARY: begin
                    psw <= unary_result[31:16];
                    if (ist[2:0] == 3'h6 && dec.a_word) write_reg(1'b1, op1[7:0] + 8'd2, unary_result[15:0], DONE);
                    else write_reg(dec.a_word || ist[2:0] == 3'h6, op1[7:0], unary_result[15:0], DONE);
                end
                X_SHIFT_HIGH: begin
                    vb <= acc_rdata;
                    read_reg(1'b1, op2 + 8'd2, dec.cls == C_NORML ? X_NORML : X_SHIFT);
                end
                X_SHIFT: begin
                    psw <= shift_result.p;
                    if (ist[2]) begin
                        tmp <= shift_result.lr;
                        write_reg(1'b1, op2, shift_result.lr[15:0], X_WRITE_HIGH);
                    end else write_reg(dec.a_word, op2, shift_result.r16, DONE);
                    states <= shift_n != 0 ? 6'd7 + shift_n : 6'd8;
                end
                X_NORML: begin
                    tmp <= norml_lr;
                    psw[F_Z] <= norml_lr == 0;
                    psw[F_N] <= 1'b0;
                    psw[F_C] <= 1'b0;
                    states <= 6'd11 + 6'(norml_cnt);
                    write_reg(1'b0, op1[7:0], {11'b0, norml_cnt}, X_NORML_WRITE);
                end
                X_NORML_WRITE: write_reg(1'b1, op2, tmp[15:0], X_NORML_WRITE2);
                X_NORML_WRITE2: write_reg(1'b1, op2 + 8'd2, tmp[31:16], DONE);
                X_JBIT: begin
                    if (jbit_taken) pc <= pc + op1;
                    states <= jbit_taken ? 6'd9 : 6'd5;
                    finish();
                end
                X_DJNZ: begin
                    if (djnz_count != 0) pc <= pc + op1;
                    states <= djnz_count != 0 ? 6'd9 : 6'd5;
                    write_reg(1'b0, op2, {8'h00, djnz_count}, DONE);
                end

                // Stack: push forms, calls, PUSHF and TRAP.
                X_STACK: begin
                    tmp16 <= acc_rdata - 16'd2;
                    write_reg(1'b1, 8'h18, acc_rdata - 16'd2, X_STACK_WRITE);
                end
                // The external stack access starts (stack).
                X_STACK_WRITE: begin end
                X_STACK_DATA: begin
                    op1 <= acc_rdata;
                    write_any(1'b1, tmp16, acc_rdata, post_next);
                end
                X_TRAP: read_any(1'b1, 16'h2010, X_RET);
                X_POP_READ: begin
                    tmp16 <= acc_rdata;
                    write_reg(1'b1, 8'h18, acc_rdata + 16'd2, X_STACK_STORE);
                    // An external stack read starts with the SP write.
                    if (acc_rdata >= 16'h0100)
                        read_any(1'b1, acc_rdata, dec.cls == C_POP ? X_POP_STORE : dec.cls == C_RET ? X_RET : X_POPF);
                end
                X_STACK_STORE: read_any(1'b1, tmp16, dec.cls == C_POP ? X_POP_STORE : dec.cls == C_RET ? X_RET : X_POPF);
                X_POP_STORE: begin
                    case (ist[1:0])
                        2'b00: write_reg(1'b1, op1[7:0], acc_rdata, DONE);
                        2'b10: begin
                            if (opi[7:1] == 7'h0c) begin
                                op1 <= op1 + 16'd2;
                                write_any(1'b1, op1 + 16'd2, acc_rdata, post_next);
                            end else write_any(1'b1, op1, acc_rdata, post_next);
                        end
                        default: write_any(1'b1, op1, acc_rdata, DONE);
                    endcase
                end
                X_RET: begin
                    pc <= acc_rdata;
                    if (dec.cls == C_TRAP) next_noirq <= 1'b1;
                    finish();
                end
                X_POPF: begin
                    psw <= acc_rdata;
                    next_noirq <= 1'b1;
                    finish();
                end


                ACC_BUS: if (bus_ready) begin
                    if (acc_kind == A_FETCH) begin
                        ob[fetch_index] <= bus_rdata;
                        fetch_index <= fetch_index + 1'b1;
                        pc <= pc + 1'b1;
                        if (fetch_count == 3'd1) begin
                            bus_valid <= 1'b0;
                            go(ret_state);
                        end else begin
                            bus_addr <= bus_addr + 1'b1;
                            fetch_count <= fetch_count - 1'b1;
                        end
                    end else if (acc_word && !acc_second) begin
                        acc_reg <= {8'h00, bus_rdata};
                        acc_ram <= 1'b0;
                        acc_second <= 1'b1;
                        bus_addr[0] <= 1'b1;
                        bus_wdata <= acc_wdata_high;
                    end else begin
                        if (acc_second) acc_reg[15:8] <= bus_rdata;
                        else acc_reg <= {8'h00, bus_rdata};
                        acc_ram <= 1'b0;
                        bus_valid <= 1'b0;
                        go(ret_state);
                    end
                end
                ACC_SFR: if (sfr_ack) begin
                    if (acc_second) acc_reg[15:8] <= sfr_rdata;
                    else acc_reg <= {8'h00, sfr_rdata};
                    acc_ram <= 1'b0;
                    if (acc_word && !acc_second) begin
                        acc_second <= 1'b1;
                        sfr_addr[0] <= 1'b1;
                        sfr_wdata <= acc_wdata_high;
                    end else begin
                        sfr_req <= 1'b0;
                        go(ret_state);
                    end
                end
                default: state <= IDLE;
            endcase
            // The operands are complete: the body starts in the same clock.
            if (body) operands_done(body1, body2, body3);
            // The last ALU operand has arrived.
            if (alu) alu_op(alu_a, alu_b);
            if (stack) stack_store(stack_addr);
        end
    end

    // The instruction body from its operands. Operand values arrive as
    // arguments so that the clock that completes them can start it.
    task automatic start_body(input logic [15:0] o1, input logic [7:0] o2);
        logic taken;
            states <= dec.cycles;
            next_noirq <= 1'b0;
            case (dec.cls)
                C_SKIP: finish();
                C_UNARY: begin
                    case (ist[2:0])
                        3'h1: write_reg(dec.a_word, o1[7:0], 16'h0000, DONE);
                        3'h6: begin
                            // EXT and EXTB align their operand first.
                            if (dec.a_word) begin
                                op1[1:0] <= 2'b00;
                                read_reg(1'b1, {o1[7:2], 2'b00}, X_UNARY);
                            end else begin
                                op1[0] <= 1'b0;
                                read_reg(1'b0, {o1[7:1], 1'b0}, X_UNARY);
                            end
                        end
                        default: read_reg(dec.a_word, o1[7:0], X_UNARY);
                    endcase
                end
                C_SHIFT: begin
                    if (ist[2]) begin
                        op2[1:0] <= 2'b00;
                        read_reg(1'b1, {o2[7:2], 2'b00}, X_SHIFT_HIGH);
                    end else read_reg(dec.a_word, o2, X_SHIFT);
                end
                C_NORML: begin
                    op2[1:0] <= 2'b00;
                    read_reg(1'b1, {o2[7:2], 2'b00}, X_SHIFT_HIGH);
                end
                C_SJMP: begin pc <= pc + o1; finish(); end
                C_LJMP: begin pc <= pc + o1; finish(); end
                C_BR: begin pc <= o1; finish(); end
                C_JBIT, C_DJNZ: read_reg(1'b0, o2, C_JBIT == dec.cls ? X_JBIT : X_DJNZ);
                C_JCC: begin
                    taken = 1'b0;
                    case (ist[3:0])
                        4'h0: begin taken = !psw[F_ST]; if (!taken) psw[F_VT] <= 1'b0; end
                        4'h1: taken = !(psw[F_C] && !psw[F_Z]);
                        4'h2: taken = !(psw[F_Z] || psw[F_N]);
                        4'h3: taken = !psw[F_C];
                        4'h4: begin taken = !psw[F_VT]; if (!taken) psw[F_VT] <= 1'b0; end
                        4'h5: taken = !psw[F_V];
                        4'h6: taken = !psw[F_N];
                        4'h7: taken = !psw[F_Z];
                        4'h8: begin taken = psw[F_ST]; if (!taken) psw[F_VT] <= 1'b0; end
                        4'h9: taken = psw[F_C] && !psw[F_Z];
                        4'ha: taken = psw[F_Z] || psw[F_N];
                        4'hb: taken = psw[F_C];
                        4'hc: begin taken = psw[F_VT]; if (taken) psw[F_VT] <= 1'b0; end
                        4'hd: taken = psw[F_V];
                        4'he: taken = psw[F_N];
                        default: taken = psw[F_Z];
                    endcase
                    if (taken) pc <= pc + o1;
                    states <= taken ? 6'd8 : 6'd4;
                    finish();
                end
                C_FLAG: begin
                    case (ist[2:0])
                        3'h0: psw[F_C] <= 1'b0;
                        3'h1: psw[F_C] <= 1'b1;
                        3'h2: begin psw[F_I] <= 1'b0; next_noirq <= 1'b1; end
                        3'h3: begin psw[F_I] <= 1'b1; next_noirq <= 1'b1; end
                        3'h4: psw[F_VT] <= 1'b0;
                        3'h7: pc <= 16'h2080;
                        default: begin end
                    endcase
                    finish();
                end
                C_ALU, C_MUL, C_DIV, C_ST: begin
                    // Operand alignment and V clear happen first.
                    if (dec.cls == C_MUL && !dec.three) begin
                        if (dec.a_word) op2[1:0] <= 2'b00; else op2[0] <= 1'b0;
                    end
                    if (dec.cls == C_MUL && dec.three && dec.a_word) op3[1:0] <= 2'b00;
                    if (dec.cls == C_DIV) begin
                        psw[F_V] <= 1'b0;
                        if (dec.a_word) op2[1:0] <= 2'b00;
                    end
                    if (dec.cls == C_ST) state <= X_A;
                    else case (ist[1:0])
                        2'b00: read_reg(dec.a_word || dec.a_read16, o1[7:0], X_A);
                        2'b01: begin
                            acc_reg <= o1;
                            acc_ram <= 1'b0;
                            state <= X_A;
                        end
                        default: read_any(dec.a_word || dec.a_read16, o1, X_A);
                    endcase
                end
                C_PUSH, C_SCALL, C_LCALL, C_PUSHF, C_TRAP:
                    read_reg(1'b1, 8'h18, X_STACK);
                C_POP, C_RET, C_POPF: read_reg(1'b1, 8'h18, X_POP_READ);
                default: finish();
            endcase
    endtask

    task automatic operands_done(input logic [15:0] o1, input logic [7:0] o2, o3);
        op1 <= o1;
        op2 <= o2;
        op3 <= o3;
        start_body(o1, o2);
    endtask

    // AND, ADD, SUB, OR, XOR, CMP, ADDC, SUBC and the loads: A from the
    // source operand, B from the destination register.
    task automatic alu_op(input logic [15:0] a, b);
        logic [15:0] v1, v2, r16, p;
        logic word, sub, carry_in;
                word = dec.a_word;
                v1 = b;
                v2 = a;
                p = psw;
                r16 = 16'h0000;
                case (dec.alu)
                    OP_AND, OP_OR, OP_XOR: begin
                        r16 = dec.alu == OP_AND ? v1 & v2 : dec.alu == OP_OR ? v1 | v2 : v1 ^ v2;
                        p[F_Z] = word ? r16 == 0 : r16[7:0] == 0;
                        p[F_N] = word ? r16[15] : r16[7];
                        p[F_V] = 1'b0;
                        p[F_C] = 1'b0;
                    end
                    OP_LD: r16 = a;
                    OP_LDZE: r16 = {8'h00, a[7:0]};
                    OP_LDSE: r16 = sext8(a[7:0]);
                    default: begin
                        sub = dec.alu == OP_SUB || dec.alu == OP_CMP || dec.alu == OP_SUBC;
                        carry_in = (dec.alu == OP_ADDC) ? psw[F_C] : (dec.alu == OP_SUBC) ? !psw[F_C] : 1'b0;
                        {p, r16} = arith(word, sub, carry_in, v1, v2, psw);
                    end
                endcase
                psw <= p;
                if (dec.alu == OP_CMP) go(post_next);
                else write_reg(dec.d_word, dec.three ? op3 : op2, r16, post_next);
    endtask

    // The stack access of a push form, call, PUSHF or TRAP at the new SP.
    task automatic stack_store(input logic [15:0] where);
        case (dec.cls)
            C_PUSH: case (ist[1:0])
                2'b00: read_reg(1'b1, op1[7:0], X_STACK_DATA);
                2'b01: begin
                    acc_reg <= op1;
                    acc_ram <= 1'b0;
                    state <= X_STACK_DATA;
                end
                default: read_any(1'b1, op1, X_STACK_DATA);
            endcase
            C_PUSHF: begin
                write_any(1'b1, where, psw, DONE);
                psw <= 16'h0000;
                next_noirq <= 1'b1;
            end
            C_TRAP: write_any(1'b1, where, pc, X_TRAP);
            default: begin  // SCALL, LCALL
                write_any(1'b1, where, pc, DONE);
                pc <= pc + op1;
            end
        endcase
    endtask

    task automatic finish;
        exec_done <= 1'b1;
        state <= IDLE;
    endtask

    task automatic go(input state_t next);
        if (next == DONE) finish();
        else state <= next;
    endtask

    // Decode the opcode and fetch the operand bytes that follow it.
    task automatic begin_operands(input logic [8:0] code);
        decoded_t x;
        decode_t d;
        x = decode(code);
        d = x.d;
        ist <= code[3:0];
        dec <= d;
        if (!x.valid) begin
            // The reference loops forever on these opcodes.
            halted <= 1'b1;
            states <= 6'd4;
            finish();
        end else if (d.ea == EA_NONE) state <= X_START;
        else if (d.ea == EA_IDX) fetch(3'd1, IDX_REST);
        else fetch(operand_bytes(d.ea, d.operands), OPERANDS);
    endtask

    task automatic start_fetch(input logic [15:0] from, input logic [2:0] count, input state_t continuation);
        acc_kind <= A_FETCH;
        fetch_count <= count;
        fetch_index <= 2'd0;
        bus_valid <= 1'b1;
        bus_write <= 1'b0;
        bus_addr <= from;
        ret_state <= continuation;
        state <= ACC_BUS;
    endtask

    task automatic fetch(input logic [2:0] count, input state_t continuation);
        start_fetch(pc, count, continuation);
    endtask

    // Starts an access in the requesting state. Register file accesses
    // complete there; the others continue in ACC_BUS or ACC_SFR.
    task automatic start_access(input access_t kind, input logic word, input logic [15:0] addr,
                                input logic [15:0] data, input state_t continuation);
        logic [15:0] a;
        logic writes;
        a = word ? {addr[15:1], 1'b0} : addr;
        writes = kind == A_WREG || kind == A_WANY;
        acc_kind <= kind;
        acc_word <= word;
        acc_second <= 1'b0;
        acc_wdata_high <= data[15:8];
        ret_state <= continuation;
        if (a >= 16'h0100) begin
            bus_valid <= 1'b1;
            bus_write <= writes;
            bus_addr <= a;
            bus_wdata <= data[7:0];
            state <= ACC_BUS;
        end else if (a[7:0] >= 8'h18) begin
            if (writes) begin
                rf_we_lo <= word || !a[0];
                rf_we_hi <= word || a[0];
                rf_waddr <= a[7:1];
                rf_wdata <= word ? data : {data[7:0], data[7:0]};
            end else begin
                rf_raddr <= a[7:1];
                acc_ram <= 1'b1;
                acc_ram_word <= word;
                acc_ram_odd <= a[0];
            end
            go(continuation);
        end else if (a[4:0] == 5'h08) begin
            // INT_MASK is the low byte of the PSW; INT_PENDING follows.
            if (writes) psw[7:0] <= data[7:0];
            else begin
                acc_reg <= {8'h00, psw[7:0]};
                acc_ram <= 1'b0;
            end
            if (word) begin
                acc_second <= 1'b1;
                sfr_req <= 1'b1;
                sfr_write <= writes;
                sfr_addr <= 5'h09;
                sfr_wdata <= data[15:8];
                state <= ACC_SFR;
            end else go(continuation);
        end else begin
            sfr_req <= 1'b1;
            sfr_write <= writes;
            sfr_addr <= a[4:0];
            sfr_wdata <= data[7:0];
            state <= ACC_SFR;
        end
    endtask

    task automatic read_reg(input logic word, input logic [7:0] addr, input state_t continuation);
        start_access(A_RREG, word, {8'h00, addr}, 16'h0000, continuation);
    endtask
    task automatic write_reg(input logic word, input logic [7:0] addr, input logic [15:0] data,
                             input state_t continuation);
        start_access(A_WREG, word, {8'h00, addr}, data, continuation);
    endtask
    task automatic read_any(input logic word, input logic [15:0] addr, input state_t continuation);
        start_access(A_RANY, word, addr, 16'h0000, continuation);
    endtask
    task automatic write_any(input logic word, input logic [15:0] addr, input logic [15:0] data,
                             input state_t continuation);
        start_access(A_WANY, word, addr, data, continuation);
    endtask
endmodule
