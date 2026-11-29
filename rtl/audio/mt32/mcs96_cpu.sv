// Instruction engine of the 8098 (MCS-96) as modelled by the MAME mcs96 core
// that Nuked-MT32 runs, including its quirks. Each exec_start runs one
// do_exec_full() fetch and instruction: the interrupt entry if one is
// requested, the opcode fetch and the instruction body. The accesses happen
// in the order of the reference code. exec_done returns the state count that
// the instruction charged; the time base in mt32_mcs96_io converts it to
// oscillator periods. Instruction timing therefore never depends on how long
// the board takes to answer the bus.
//
// The internal register file holds 18h-FFh as 16-bit words. Addresses 00h-17h
// are special function registers that are accessed a byte at a time, low
// byte first, because reads and writes of several of them have side effects.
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
        logic       valid;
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

    function automatic decode_t decode(input logic [8:0] ist);
        decode_t d;
        timing_t t;
        logic [7:0] op;
        op = ist[7:0];
        d = '0;
        d.valid = 1'b1;
        d.ea = EA_NONE;
        d.cycles = 6'd4;
        if (op < 8'h20) begin
            case (op[3:0])
                4'h0: if (op[4]) d.valid = 1'b0; else begin d.cls = C_SKIP; d.ea = EA_BYTES; d.operands = 1; end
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
                    d.valid = !op[4];
                    d.cls = C_SHIFT;
                    d.ea = EA_IMMREG;
                    d.operands = 2;
                    d.a_word = 1'b1;
                end
                4'hf: begin
                    d.valid = !op[4];
                    d.cls = C_NORML;
                    d.ea = EA_BYTES;
                    d.operands = 2;
                end
                default: d.valid = 1'b0;  // XCH, XCHB and holes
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
                    d.valid = op[1:0] != 2'b01;
                end
                8'hc8: begin d.cls = C_PUSH; d.a_word = 1'b1; end
                default: begin d.cls = C_POP; d.a_word = 1'b1; d.valid = op[1:0] != 2'b01; end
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
                default: d.valid = 1'b0;
            endcase
        end
        return d;
    endfunction

    typedef enum logic [2:0] {A_FETCH, A_RREG, A_WREG, A_RANY, A_WANY} access_t;
    typedef enum logic [6:0] {
        INIT, IDLE, F_IRQ, IRQ_SP, IRQ_PUSH, IRQ_VECTOR, IRQ_PC, F_OPCODE, F_PREFIX, F_PREFIXED,
        DECODE, EA, EA_FIRST, EA_HIGH, EA_REL, EA_POINTER, EA_INDEX, EA_INDEX_HIGH, EA_INDEX_BASE,
        EA_INDEX_ADD, EA_SECOND, EA_THIRD, EA_COUNT, EA_COUNT_READ,
        X_START, X_A, X_B, X_B_HIGH, X_COMPUTE, X_MUL, X_DIV, X_DIV_SIGNED, X_WRITE_HIGH,
        X_POST, X_UNARY, X_SHIFT_HIGH, X_SHIFT, X_NORML, X_NORML_WRITE, X_NORML_WRITE2,
        X_JBIT, X_DJNZ, X_STACK, X_STACK_WRITE, X_STACK_DATA, X_STACK_STORE, X_POP_READ, X_POP_STORE,
        X_RET, X_POPF, X_TRAP, DONE,
        ACCESS, ACC_BUS, ACC_RAM, ACC_SFR
    } state_t;
    state_t state, ret_state;

    // Register file 18h-FFh as two byte lanes; words 0-11 are unused.
    logic [7:0] rf_lo [0:127];
    logic [7:0] rf_hi [0:127];
    logic [15:0] rf_q, rf_wdata;
    logic [6:0] rf_waddr, init_count;
    logic rf_we_lo, rf_we_hi;

    logic [15:0] pc, psw, op1, tmp16, va, vb, vb_high;
    logic [31:0] tmp;
    logic [7:0] op2, op3, opi;
    logic [8:0] ist;
    decode_t dec;
    logic noirq, next_noirq;
    logic [5:0] states;

    // Access engine request and result.
    access_t acc_kind;
    logic acc_word, acc_second, acc_internal;
    logic [15:0] acc_addr, acc_wdata, acc_rdata;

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

    assign trace_psw = psw;

    // The register file reads and writes one word per clock. The access
    // engine holds its address in ACCESS, and the read data is ready in
    // ACC_RAM.
    wire acc_writes = acc_kind == A_WREG || acc_kind == A_WANY;
    always_comb begin
        rf_waddr = acc_addr[7:1];
        rf_wdata = acc_word ? acc_wdata : {acc_wdata[7:0], acc_wdata[7:0]};
        rf_we_lo = 1'b0;
        rf_we_hi = 1'b0;
        if (state == INIT) begin
            rf_waddr = init_count;
            rf_wdata = 16'hffff;
            rf_we_lo = 1'b1;
            rf_we_hi = 1'b1;
        end else if (state == ACCESS && acc_internal && acc_addr[7:0] >= 8'h18 && acc_writes) begin
            rf_we_lo = acc_word || !acc_addr[0];
            rf_we_hi = acc_word || acc_addr[0];
        end
    end
    always_ff @(posedge clk) begin
        if (rf_we_lo) rf_lo[rf_waddr] <= rf_wdata[7:0];
        if (rf_we_hi) rf_hi[rf_waddr] <= rf_wdata[15:8];
        rf_q <= {rf_hi[acc_addr[7:1]], rf_lo[acc_addr[7:1]]};
    end

    // Multiplier with registered operands and product.
    always_ff @(posedge clk) mul_p <= 32'(mul_a * mul_b);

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

    always_ff @(posedge clk) begin
        logic [7:0] b;
        logic [15:0] v1, v2, r16, p;
        logic [31:0] lv, lr;
        logic [5:0] n;
        logic ovf, taken, word, sub, carry_in;
        logic [4:0] cnt;
        logic [16:0] rr;
        logic [31:0] lq;
        logic [32:0] wide;
        logic neg_n, neg_d;

        exec_done <= 1'b0;
        sfr_req <= 1'b0;
        irq_ack <= 1'b0;
        trace_insn <= 1'b0;
        trace_irq <= 1'b0;

        if (reset) begin
            state <= INIT;
            init_count <= 7'd0;
            ready <= 1'b0;
            pc <= 16'h2080;
            psw <= '0;
            noirq <= 1'b0;
            halted <= 1'b0;
            bus_valid <= 1'b0;
            bus_write <= 1'b0;
            bus_addr <= '0;
            bus_wdata <= '0;
        end else begin
            case (state)
                // The reference fills the internal RAM with FFh at reset.
                INIT: begin
                    init_count <= init_count + 1'b1;
                    if (init_count == 7'd127) begin
                        ready <= 1'b1;
                        state <= IDLE;
                    end
                end
                IDLE: if (exec_start) begin
                    if (halted) begin
                        exec_states <= 6'd4;
                        exec_done <= 1'b1;
                    end else state <= F_IRQ;
                end
                F_IRQ: if (!noirq && irq_requested) begin
                    for (int l = 0; l < 8; ++l) if (irq_pending[l]) irq_level <= 3'(l);
                    irq_ack <= 1'b1;
                    trace_irq <= 1'b1;
                    read_reg(1'b1, 8'h18, IRQ_SP);
                end else state <= F_OPCODE;
                IRQ_SP: begin
                    tmp16 <= acc_rdata - 16'd2;
                    write_reg(1'b1, 8'h18, acc_rdata - 16'd2, IRQ_PUSH);
                end
                IRQ_PUSH: write_any(1'b1, tmp16, pc, IRQ_VECTOR);
                IRQ_VECTOR: read_any(1'b1, {12'h200, irq_level, 1'b0}, IRQ_PC);
                IRQ_PC: begin
                    pc <= acc_rdata;
                    state <= F_OPCODE;
                end
                F_OPCODE: begin
                    trace_insn <= 1'b1;
                    trace_pc <= pc;
                    fetch(F_PREFIX);
                end
                F_PREFIX: if (acc_rdata[7:0] == 8'hfe) fetch(F_PREFIXED);
                    else begin
                        ist <= {1'b0, acc_rdata[7:0]};
                        state <= DECODE;
                    end
                F_PREFIXED: begin
                    ist <= {1'b1, acc_rdata[7:0]};
                    state <= DECODE;
                end
                DECODE: begin
                    dec <= decode(ist);
                    state <= EA;
                end
                EA: if (!dec.valid) begin
                    // The reference loops forever on these opcodes.
                    halted <= 1'b1;
                    exec_states <= 6'd4;
                    exec_done <= 1'b1;
                    state <= IDLE;
                end else if (dec.ea == EA_NONE) state <= X_START;
                else fetch(EA_FIRST);
                EA_FIRST: begin
                    b = acc_rdata[7:0];
                    case (dec.ea)
                        EA_REL8: begin op1 <= sext8(b); state <= X_START; end
                        EA_REL11: begin
                            op1 <= {{5{ist[2]}}, ist[2:0], b};
                            state <= X_START;
                        end
                        EA_REL16, EA_IMMW: begin op1[7:0] <= b; fetch(EA_HIGH); end
                        EA_RREL8: begin op2 <= b; fetch(EA_REL); end
                        EA_BYTES, EA_IMMREG: begin
                            op1 <= {8'h00, b};
                            if (dec.operands >= 2) fetch(EA_SECOND); else state <= X_START;
                        end
                        EA_IND, EA_IND1N: begin
                            opi <= dec.ea == EA_IND1N ? {b[7:1], 1'b0} : b;
                            read_reg(1'b1, b, EA_POINTER);
                        end
                        default: begin opi <= b; fetch(EA_INDEX); end  // EA_IDX
                    endcase
                end
                EA_HIGH: begin
                    op1[15:8] <= acc_rdata[7:0];
                    if (dec.operands >= 2) fetch(EA_SECOND); else state <= X_START;
                end
                EA_REL: begin op1 <= sext8(acc_rdata[7:0]); state <= X_START; end
                EA_POINTER: begin
                    op1 <= acc_rdata;
                    if (dec.operands >= 2) fetch(EA_SECOND); else state <= X_START;
                end
                EA_INDEX: begin
                    if (opi[0]) begin
                        op1 <= {8'h00, acc_rdata[7:0]};
                        opi[0] <= 1'b0;
                        fetch(EA_INDEX_HIGH);
                    end else begin
                        op1 <= sext8(acc_rdata[7:0]);
                        state <= EA_INDEX_BASE;
                    end
                end
                EA_INDEX_HIGH: begin
                    op1[15:8] <= acc_rdata[7:0];
                    state <= EA_INDEX_BASE;
                end
                EA_INDEX_BASE: if (opi != 0) read_reg(1'b1, opi, EA_INDEX_ADD);
                    else if (dec.operands >= 2) fetch(EA_SECOND);
                    else state <= X_START;
                EA_INDEX_ADD: begin
                    op1 <= op1 + acc_rdata;
                    if (dec.operands >= 2) fetch(EA_SECOND); else state <= X_START;
                end
                EA_SECOND: begin
                    op2 <= acc_rdata[7:0];
                    if (dec.operands == 3) fetch(EA_THIRD);
                    else if (dec.ea == EA_IMMREG && op1[7:0] >= 8'h10) state <= EA_COUNT;
                    else state <= X_START;
                end
                EA_THIRD: begin op3 <= acc_rdata[7:0]; state <= X_START; end
                EA_COUNT: read_reg(1'b0, op1[7:0], EA_COUNT_READ);
                EA_COUNT_READ: begin op1 <= {11'b0, acc_rdata[4:0]}; state <= X_START; end

                X_START: begin
                    states <= dec.cycles;
                    next_noirq <= 1'b0;
                    case (dec.cls)
                        C_SKIP: state <= DONE;
                        C_UNARY: begin
                            case (ist[2:0])
                                3'h1: write_reg(dec.a_word, op1[7:0], 16'h0000, DONE);
                                3'h6: begin
                                    // EXT and EXTB align their operand first.
                                    if (dec.a_word) begin
                                        op1[1:0] <= 2'b00;
                                        read_reg(1'b1, {op1[7:2], 2'b00}, X_UNARY);
                                    end else begin
                                        op1[0] <= 1'b0;
                                        read_reg(1'b0, {op1[7:1], 1'b0}, X_UNARY);
                                    end
                                end
                                default: read_reg(dec.a_word, op1[7:0], X_UNARY);
                            endcase
                        end
                        C_SHIFT: begin
                            if (ist[2]) begin
                                op2[1:0] <= 2'b00;
                                read_reg(1'b1, {op2[7:2], 2'b00}, X_SHIFT_HIGH);
                            end else read_reg(dec.a_word, op2, X_SHIFT);
                        end
                        C_NORML: begin
                            op2[1:0] <= 2'b00;
                            read_reg(1'b1, {op2[7:2], 2'b00}, X_SHIFT_HIGH);
                        end
                        C_SJMP: begin pc <= pc + op1; state <= DONE; end
                        C_LJMP: begin pc <= pc + op1; state <= DONE; end
                        C_BR: begin pc <= op1; state <= DONE; end
                        C_JBIT, C_DJNZ: read_reg(1'b0, op2, C_JBIT == dec.cls ? X_JBIT : X_DJNZ);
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
                            if (taken) pc <= pc + op1;
                            states <= taken ? 6'd8 : 6'd4;
                            state <= DONE;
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
                            state <= DONE;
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
                                2'b00: read_reg(dec.a_word || dec.a_read16, op1[7:0], X_A);
                                2'b01: begin acc_rdata <= op1; state <= X_A; end
                                default: read_any(dec.a_word || dec.a_read16, op1, X_A);
                            endcase
                        end
                        C_PUSH, C_SCALL, C_LCALL, C_PUSHF, C_TRAP:
                            read_reg(1'b1, 8'h18, X_STACK);
                        C_POP, C_RET, C_POPF: read_reg(1'b1, 8'h18, X_POP_READ);
                        default: state <= DONE;
                    endcase
                end

                // ALU, multiply, divide and store bodies.
                X_A: begin
                    va <= dec.a_word ? acc_rdata : {8'h00, acc_rdata[7:0]};
                    if (dec.cls == C_ST) begin
                        read_reg(dec.a_word, op2, X_COMPUTE);
                    end else if (dec.cls == C_DIV && (dec.a_word ? acc_rdata == 0 : acc_rdata[7:0] == 0)) begin
                        state <= X_POST;
                    end else if (dec.cls == C_ALU && (dec.alu == OP_LD || dec.alu == OP_LDZE || dec.alu == OP_LDSE)) begin
                        state <= X_COMPUTE;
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
                    state <= X_COMPUTE;
                end
                X_COMPUTE: begin
                    case (dec.cls)
                        C_ST: begin
                            if (ist[1:0] == 2'b00) write_reg(dec.a_word, op1[7:0], acc_rdata, X_POST);
                            else write_any(dec.a_word, op1, acc_rdata, X_POST);
                        end
                        C_MUL: begin
                            if (dec.a_word) begin
                                mul_a <= dec.sgn ? {va[15], va} : {1'b0, va};
                                mul_b <= dec.sgn ? {vb[15], vb} : {1'b0, vb};
                            end else begin
                                mul_a <= dec.sgn ? 17'(signed'(va[7:0])) : {9'b0, va[7:0]};
                                mul_b <= dec.sgn ? 17'(signed'(vb[7:0])) : {9'b0, vb[7:0]};
                            end
                            mul_wait <= 2'd2;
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
                        default: begin  // C_ALU
                            word = dec.a_word;
                            v1 = vb;
                            v2 = va;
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
                                OP_LD: r16 = va;
                                OP_LDZE: r16 = {8'h00, va[7:0]};
                                OP_LDSE: r16 = sext8(va[7:0]);
                                default: begin
                                    sub = dec.alu == OP_SUB || dec.alu == OP_CMP || dec.alu == OP_SUBC;
                                    carry_in = (dec.alu == OP_ADDC) ? psw[F_C] : (dec.alu == OP_SUBC) ? !psw[F_C] : 1'b0;
                                    {p, r16} = arith(word, sub, carry_in, v1, v2, psw);
                                end
                            endcase
                            psw <= p;
                            if (dec.alu == OP_CMP) state <= X_POST;
                            else write_reg(dec.d_word, dec.three ? op3 : op2, r16, X_POST);
                        end
                    endcase
                end
                X_MUL: if (mul_wait != 0) mul_wait <= mul_wait - 1'b1;
                    else begin
                        tmp <= mul_p[31:0];
                        write_reg(1'b1, dec.three ? op3 : op2, mul_p[15:0],
                                  dec.a_word ? X_WRITE_HIGH : X_POST);
                    end
                // Restoring division of magnitudes, two quotient bits per
                // clock. div_n turns into the quotient.
                X_DIV: begin
                    lv = div_n;
                    rr = div_r;
                    for (int k = 0; k < 2; ++k) begin
                        rr = {rr[15:0], lv[31]};
                        lv = {lv[30:0], 1'b0};
                        if (rr >= {1'b0, div_d}) begin
                            rr = rr - {1'b0, div_d};
                            lv[0] = 1'b1;
                        end
                    end
                    div_n <= lv;
                    div_r <= rr;
                    div_count <= div_count + 1'b1;
                    if (div_count == 5'd15) state <= X_DIV_SIGNED;
                end
                X_DIV_SIGNED: begin
                    neg_n = dec.a_word ? vb_high[15] : vb[15];
                    neg_d = dec.a_word ? va[15] : va[7];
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
                        lq = div_second ? div_q : div_n;
                        lr = {16'h0000, div_r[15:0]};
                        ovf = 1'b0;
                        if (!dec.sgn) begin
                            ovf = dec.a_word ? lq > 32'h0000ffff : lq > 32'h000000ff;
                        end else if (dec.a_word) begin
                            if (neg_n != neg_d) lq = -lq;
                            ovf = $signed(lq) > 32'sd32767 || $signed(lq) < -32'sd32768;
                            // A negative divisor converts to 2^32 - |d|, so the
                            // remainder subtracts it at most once.
                            if (neg_d) begin
                                wide = {1'b0, vb_high, vb} + {17'h00000, -va};
                                lr = wide[32] ? wide[31:0] : {vb_high, vb};
                            end
                        end else begin
                            if (neg_n != neg_d) lq = -lq;
                            ovf = $signed(lq[15:0]) > 16'sd127 || $signed(lq[15:0]) < -16'sd128;
                            if (neg_n) lr = -lr;
                        end
                        if (ovf) begin
                            psw[F_V] <= 1'b1;
                            psw[F_VT] <= 1'b1;
                        end
                        if (dec.a_word) begin
                            tmp <= {lr[15:0], lq[15:0]};
                            write_reg(1'b1, op2, lq[15:0], X_WRITE_HIGH);
                        end else write_reg(1'b1, op2, {lr[7:0], lq[7:0]}, X_POST);
                    end
                end
                X_WRITE_HIGH: write_reg(1'b1, (dec.three ? op3 : op2) + 8'd2, tmp[31:16], X_POST);
                X_POST: begin
                    if (dec.indirect && opi[0]) begin
                        states <= dec.cycles_inc;
                        if (dec.autoinc) write_reg(1'b1, opi, op1 + (dec.a_word ? 16'd2 : 16'd1), DONE);
                        else state <= DONE;
                    end else state <= DONE;
                end

                X_UNARY: begin
                    v1 = acc_rdata;
                    p = psw;
                    r16 = v1;
                    word = dec.a_word;
                    case (ist[2:0])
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
                            if (ist[2:0] == 3'h3) {p, r16} = arith(word, 1'b1, 1'b0, 16'h0000, v1, psw);
                            else {p, r16} = arith(word, ist[2:0] != 3'h7, 1'b0, v1, 16'h0001, psw);
                        end
                    endcase
                    psw <= p;
                    if (ist[2:0] == 3'h6 && word) write_reg(1'b1, op1[7:0] + 8'd2, r16, DONE);
                    else write_reg(word || ist[2:0] == 3'h6, op1[7:0], r16, DONE);
                end
                X_SHIFT_HIGH: begin
                    vb <= acc_rdata;
                    read_reg(1'b1, op2 + 8'd2, dec.cls == C_NORML ? X_NORML : X_SHIFT);
                end
                X_SHIFT: begin
                    n = op1[5:0];
                    p = psw;
                    p[F_Z] = 1'b0;
                    p[F_N] = 1'b0;
                    p[F_C] = 1'b0;
                    p[F_V] = 1'b0;
                    p[F_ST] = 1'b0;
                    if (ist[2]) begin
                        lv = {acc_rdata, vb};
                        case (ist[1:0])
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
                        tmp <= lr;
                        psw <= p;
                        write_reg(1'b1, op2, lr[15:0], X_WRITE_HIGH);
                    end else begin
                        v1 = dec.a_word ? acc_rdata : {8'h00, acc_rdata[7:0]};
                        if (dec.a_word) begin
                            case (ist[1:0])
                                2'b01: begin
                                    if (n >= 2 && (32'(v1) & (32'h0000ffff << (n <= 16 ? 17 - n : 0))) != 0) p[F_ST] = 1'b1;
                                    if (n >= 1 && n <= 16 && v1[16 - n]) p[F_C] = 1'b1;
                                    lr = 32'(v1) << n;
                                    r16 = lr[15:0];
                                end
                                default: begin
                                    if (n >= 2 && (v1 & (16'hffff >> (n <= 16 ? 17 - n : 0))) != 0) p[F_ST] = 1'b1;
                                    if (n >= 1 && n <= 16 && v1[n - 1]) p[F_C] = 1'b1;
                                    lr = ist[1] ? 32'($signed({{16{v1[15]}}, v1}) >>> n) : 32'(v1) >> n;
                                    r16 = lr[15:0];
                                end
                            endcase
                            p[F_Z] = r16 == 0;
                            p[F_N] = r16[15];
                        end else begin
                            case (ist[1:0])
                                2'b01: begin
                                    if (n >= 2 && (32'(v1) & (32'h000000ff << (n <= 8 ? 9 - n : 0))) != 0) p[F_ST] = 1'b1;
                                    if (n >= 1 && n <= 8 && v1[8 - n]) p[F_C] = 1'b1;
                                    lr = 32'(v1) << n;
                                end
                                default: begin
                                    if (n >= 2 && (v1 & (16'h00ff >> (n <= 8 ? 9 - n : 0))) != 0) p[F_ST] = 1'b1;
                                    if (n >= 1 && n <= 8 && v1[n - 1]) p[F_C] = 1'b1;
                                    lr = ist[1] ? 32'($signed({{24{v1[7]}}, v1[7:0]}) >>> n) : 32'(v1) >> n;
                                end
                            endcase
                            r16 = {8'h00, lr[7:0]};
                            p[F_Z] = r16[7:0] == 0;
                            p[F_N] = r16[7];
                        end
                        psw <= p;
                        write_reg(dec.a_word, op2, r16, DONE);
                    end
                    states <= n != 0 ? 6'd7 + n : 6'd8;
                end
                X_NORML: begin
                    lv = {acc_rdata, vb};
                    cnt = 5'd31;
                    for (int k = 30; k >= 0; --k) if (lv[31 - k]) cnt = 5'(k);
                    lr = lv << cnt;
                    tmp <= lr;
                    psw[F_Z] <= lr == 0;
                    psw[F_N] <= 1'b0;
                    psw[F_C] <= 1'b0;
                    states <= 6'd11 + 6'(cnt);
                    write_reg(1'b0, op1[7:0], {11'b0, cnt}, X_NORML_WRITE);
                end
                X_NORML_WRITE: write_reg(1'b1, op2, tmp[15:0], X_NORML_WRITE2);
                X_NORML_WRITE2: write_reg(1'b1, op2 + 8'd2, tmp[31:16], DONE);
                X_JBIT: begin
                    taken = acc_rdata[{1'b0, ist[2:0]}] == ist[3];
                    if (taken) pc <= pc + op1;
                    states <= taken ? 6'd9 : 6'd5;
                    state <= DONE;
                end
                X_DJNZ: begin
                    b = acc_rdata[7:0] - 8'd1;
                    if (b != 0) pc <= pc + op1;
                    states <= b != 0 ? 6'd9 : 6'd5;
                    write_reg(1'b0, op2, {8'h00, b}, DONE);
                end

                // Stack: push forms, calls, PUSHF and TRAP.
                X_STACK: begin
                    tmp16 <= acc_rdata - 16'd2;
                    write_reg(1'b1, 8'h18, acc_rdata - 16'd2, X_STACK_WRITE);
                end
                X_STACK_WRITE: begin
                    case (dec.cls)
                        C_PUSH: case (ist[1:0])
                            2'b00: read_reg(1'b1, op1[7:0], X_STACK_DATA);
                            2'b01: begin acc_rdata <= op1; state <= X_STACK_DATA; end
                            default: read_any(1'b1, op1, X_STACK_DATA);
                        endcase
                        C_PUSHF: begin
                            write_any(1'b1, tmp16, psw, DONE);
                            psw <= 16'h0000;
                            next_noirq <= 1'b1;
                        end
                        C_TRAP: write_any(1'b1, tmp16, pc, X_TRAP);
                        default: begin  // SCALL, LCALL
                            write_any(1'b1, tmp16, pc, DONE);
                            pc <= pc + op1;
                        end
                    endcase
                end
                X_STACK_DATA: begin
                    op1 <= acc_rdata;
                    write_any(1'b1, tmp16, acc_rdata, X_POST);
                end
                X_TRAP: read_any(1'b1, 16'h2010, X_RET);
                X_POP_READ: begin
                    tmp16 <= acc_rdata;
                    write_reg(1'b1, 8'h18, acc_rdata + 16'd2, X_STACK_STORE);
                end
                X_STACK_STORE: read_any(1'b1, tmp16, dec.cls == C_POP ? X_POP_STORE : dec.cls == C_RET ? X_RET : X_POPF);
                X_POP_STORE: begin
                    case (ist[1:0])
                        2'b00: write_reg(1'b1, op1[7:0], acc_rdata, DONE);
                        2'b10: begin
                            if (opi[7:1] == 7'h0c) begin
                                op1 <= op1 + 16'd2;
                                write_any(1'b1, op1 + 16'd2, acc_rdata, X_POST);
                            end else write_any(1'b1, op1, acc_rdata, X_POST);
                        end
                        default: write_any(1'b1, op1, acc_rdata, DONE);
                    endcase
                end
                X_RET: begin
                    pc <= acc_rdata;
                    if (dec.cls == C_TRAP) next_noirq <= 1'b1;
                    state <= DONE;
                end
                X_POPF: begin
                    psw <= acc_rdata;
                    next_noirq <= 1'b1;
                    state <= DONE;
                end

                DONE: begin
                    exec_states <= states;
                    noirq <= next_noirq;
                    exec_done <= 1'b1;
                    state <= IDLE;
                end

                // Access engine. ACCESS starts the request that a task set up
                // and returns to ret_state with acc_rdata.
                ACCESS: begin
                    if (!acc_internal) begin
                        bus_valid <= 1'b1;
                        bus_write <= acc_kind == A_WANY;
                        bus_addr <= acc_addr;
                        bus_wdata <= acc_wdata[7:0];
                        if (acc_kind == A_FETCH) pc <= pc + 1'b1;
                        state <= ACC_BUS;
                    end else if (acc_addr[7:0] >= 8'h18) begin
                        state <= acc_writes ? ret_state : ACC_RAM;
                    end else if (acc_addr[4:0] == 5'h08) begin
                        // INT_MASK is the low byte of the PSW.
                        if (acc_writes) psw[7:0] <= acc_wdata[7:0];
                        else acc_rdata <= {8'h00, psw[7:0]};
                        sfr_done();
                    end else begin
                        sfr_req <= 1'b1;
                        sfr_write <= acc_writes;
                        sfr_addr <= acc_addr[4:0];
                        sfr_wdata <= acc_wdata[7:0];
                        state <= ACC_SFR;
                    end
                end
                ACC_BUS: if (bus_ready) begin
                    if (acc_second) begin
                        acc_rdata[15:8] <= bus_rdata;
                        bus_valid <= 1'b0;
                        state <= ret_state;
                    end else begin
                        acc_rdata <= {8'h00, bus_rdata};
                        if (acc_word) begin
                            acc_second <= 1'b1;
                            bus_addr[0] <= 1'b1;
                            bus_wdata <= acc_wdata[15:8];
                        end else begin
                            bus_valid <= 1'b0;
                            state <= ret_state;
                        end
                    end
                end
                ACC_RAM: begin
                    acc_rdata <= acc_word ? rf_q : acc_addr[0] ? {8'h00, rf_q[15:8]} : {8'h00, rf_q[7:0]};
                    state <= ret_state;
                end
                ACC_SFR: if (sfr_ack) begin
                    if (acc_second) acc_rdata[15:8] <= sfr_rdata;
                    else acc_rdata <= {8'h00, sfr_rdata};
                    sfr_done();
                end
                default: state <= IDLE;
            endcase
        end
    end

    // Second byte of a word SFR access, or return.
    task automatic sfr_done;
        if (acc_word && !acc_second) begin
            acc_second <= 1'b1;
            acc_addr[0] <= 1'b1;
            acc_wdata <= {8'h00, acc_wdata[15:8]};
            state <= ACCESS;
        end else state <= ret_state;
    endtask

    task automatic start_access(input access_t kind, input logic word, input logic [15:0] addr,
                                input logic [15:0] data, input state_t continuation);
        logic [15:0] a;
        a = word ? {addr[15:1], 1'b0} : addr;
        acc_kind <= kind;
        acc_word <= word;
        acc_second <= 1'b0;
        acc_addr <= kind == A_FETCH ? pc : a;
        acc_wdata <= data;
        acc_internal <= kind != A_FETCH && a < 16'h0100;
        ret_state <= continuation;
        state <= ACCESS;
    endtask

    task automatic fetch(input state_t continuation);
        start_access(A_FETCH, 1'b0, pc, 16'h0000, continuation);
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
