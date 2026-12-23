// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// H8/500 CPU in maximum mode, as used by the SC-55's H8/532.
// Instruction encodings and architectural state follow the Hitachi manual.
//
// The instruction state advances on enable (phi). The inputs of a state hold
// from one phi to the next, so its arithmetic is sequenced over the fabric
// clocks in between and shares one register file read, one ALU and one write
// port. The steps after a phi edge are:
//   0  decode the state into a micro-operation, read two registers
//   1  select the ALU operands
//   2  ALU
//   3  write the result, select the operands of a second addition
//   4  second addition
//   5  write the second result; the next phi may commit the state
// enable must therefore be at least six clocks apart. Multiply and divide
// results use steps 3 to 5 for their two words. Reset clears the register
// file, and clear_index must take every value while it lasts.
module sc55_h8_532 (
    input  wire        clk, reset, enable,
    input  wire [2:0]  clear_index,
    output wire        bus_valid, bus_write,
    output logic [23:0] bus_addr,
    output wire [7:0]  bus_wdata,
    input  wire        bus_ready,
    input  wire [7:0]  bus_rdata,
    input  wire [5:0]  irq_vector,
    input  wire [2:0]  irq_level,
    output logic       illegal,
    output wire  [23:0] illegal_pc          // valid once illegal is set
);
    typedef enum logic [4:0] {
        BUS_READ, BUS_WRITE, FETCH, DECODE, SHORT_ARG, FRAME_LOAD,
        COUNT_BRANCH, GENERAL_ARG, GENERAL_CODE, GENERAL_EXT, GENERAL_MEMORY,
        GENERAL_LITERAL, GENERAL_ALU, INDIRECT_JUMP, INDIRECT_DISP,
        LINK_FRAME, UNLINK_FRAME, ENTER, PUSH_PC, PUSH_CP,
        PUSH_SR, VECTOR, VECTOR_LOAD, POP_SR, POP_CP, RETURN_PC,
        MULTIPLE, MULTIPLE_READ, DIVIDE
    } state_t;
    typedef enum logic [1:0] {REGISTER, MEMORY, IMMEDIATE} mode_t;
    state_t state, bus_next;
    mode_t mode;

    logic [15:0] pc;
    // Status register bits 15 (T), 10:8 (interrupt mask) and 3:0 (NZVC).
    logic trace_bit;
    logic [2:0] irq_mask;
    logic [3:0] ccr;
    wire [15:0] sr = {trace_bit, 4'b0, irq_mask, 4'b0, ccr};
    logic [7:0] cp, dp, ep, tp, br;
    logic sleep, inhibit_irq;
    // Address of the instruction, or of the first illegal one.
    logic [23:0] instruction_pc;
    assign illegal_pc = instruction_pc;
    logic [7:0] prefix, operation;
    logic word_op;
    logic peripheral_move;
    logic [23:0] operand_address;
    logic [15:0] operand, literal;
    logic [15:0] jump_pc;
    logic [7:0] jump_page;
    logic [5:0] vector_number;
    logic [2:0] vector_priority;
    logic vector_mask, far_call, exception_entry;
    logic [7:0] register_list;
    logic [2:0] multiple_register;
    logic [2:0] bus_bytes;
    logic bus_response;
    logic [7:0] bus_reply;
    logic [23:0] read_value;
    logic [15:0] write_value;
    logic [31:0] dividend;
    logic [15:0] remainder;
    logic [15:0] divisor;
    logic [5:0] divide_count;

    assign bus_valid = (state == BUS_READ || state == BUS_WRITE) && !bus_response;
    assign bus_write = state == BUS_WRITE;
    assign bus_wdata = bus_bytes == 2 ? write_value[15:8] : write_value[7:0];

    wire [7:0] code = read_value[7:0];
    wire [4:0] major = operation[7:3];

    // Micro-operation of a state.
    typedef enum logic [2:0] {X_A, X_RHS, X_CONTROL, X_BIT, X_ZERO, X_RESULT} x_t;
    typedef enum logic [2:0] {Y_RHS, Y_MOVED, Y_CONST, Y_DISP, Y_LITERAL} y_t;
    typedef enum logic [1:0] {M_SWAP, M_SIGN, M_ZERO, M_RIGHT} moved_t;
    typedef enum logic [2:0] {ADD, AND, OR, XOR, CLEAR, PASS_X, PASS_Y, DECIMAL} alu_t;
    localparam logic [2:0] P1 = 3'b001, P2 = 3'b010, N1 = 3'b111, N2 = 3'b110;
    typedef struct packed {
        x_t         x;
        y_t         y;
        moved_t     moved;
        logic [2:0] constant;               // sign, bits 1:0
        alu_t       alu;
        logic       subtract, carry_in;
        logic       rotate_left;            // carry in from the operand's top bit
        logic       rhs_register, rhs_word; // right operand: register B or operand
        logic       word;                   // size of the flags
        logic       flag_nv, flag_z, flag_c;
        logic       alu_c, alu_v;           // C and V from the adder
        logic       keep_c;                 // C keeps its value, otherwise 0
        logic       z_bit, z_and;           // Z of a bit test, Z ANDed with Z
        logic       set_top;                // TAS writes bit 7 set
        logic       write1, write1_word;
        logic [2:0] write1_index;
        logic       again;                  // second addition
        x_t         x2;
        y_t         y2;
        logic       increment2;
        logic       write2;
        logic [2:0] write2_index;
        logic       pair;                   // multiply or divide results
    } micro_t;
    micro_t next, u;
    logic [2:0] t;

    // Register file, two reads and one write.
    (* ram_style = "distributed" *) logic [7:0] r_low [0:7], r_high [0:7];
    logic [2:0] index_a, index_b, write_index;
    logic [15:0] a, b;
    logic write_low, write_high;
    logic [15:0] result, write_data;
    wire [15:0] read_a = {r_high[index_a], r_low[index_a]};
    wire [15:0] read_b = {r_high[index_b], r_low[index_b]};
    always_ff @(posedge clk) begin
        if (write_low) r_low[write_index] <= write_data[7:0];
        if (write_high) r_high[write_index] <= write_data[15:8];
    end

    // LDM pops the lowest listed register first, STM pushes the highest.
    logic [2:0] list_index;
    always_comb begin
        list_index = 0;
        if (prefix[4]) begin
            for (int i = 0; i < 8; ++i) if (register_list[i]) list_index = 3'(i);
        end else
            for (int i = 7; i >= 0; --i) if (register_list[i]) list_index = 3'(i);
    end

    // Displacement or immediate data that the state takes from read_value.
    logic wide_data, base_data;
    always_comb begin
        wide_data = 1'b1;
        base_data = 1'b0;
        case (state)
            SHORT_ARG: begin
                base_data = prefix[7:5] == 3'b011;
                wide_data = !(prefix[7:4] == 4'h2 || prefix[7] ||
                              prefix == 8'h0e || prefix == 8'h14 || prefix == 8'h17);
            end
            COUNT_BRANCH: wide_data = 1'b0;
            GENERAL_ARG: begin
                base_data = prefix[7:4] == 4'h0;
                wide_data = prefix[4];
            end
            GENERAL_LITERAL: wide_data = operation[0];
            INDIRECT_DISP: wide_data = operation[7] ? operation[4] : operation[3];
            default: begin end
        endcase
    end
    wire [15:0] data = {base_data ? br : wide_data ? read_value[15:8] : {8{code[7]}}, code};

    // Program counter: past the bytes that the state fetches, by its
    // displacement, or its absolute address.
    logic [1:0] fetch_count;
    logic pc_data, pc_absolute;
    always_comb begin
        fetch_count = 2'd1;
        case (state)
            DECODE: casez (code)
                8'h03, 8'h13: fetch_count = 2'd3;
                8'h10, 8'h18, 8'h1e, 8'h1c, 8'h1f, 8'h01, 8'h06, 8'h07, 8'b0011????, 8'b010?1???,
                8'h0c, 8'h15, 8'h1d, 8'b1111????: fetch_count = 2'd2;
                default: begin end
            endcase
            GENERAL_CODE: if (code != 0 && code[0]) fetch_count = 2'd2;
            INDIRECT_JUMP: if (code[7] ? code[4] : code[3]) fetch_count = 2'd2;
            default: begin end
        endcase
        pc_data = state == SHORT_ARG || state == COUNT_BRANCH || state == RETURN_PC || state == VECTOR_LOAD;
        pc_absolute = state == RETURN_PC || state == VECTOR_LOAD ||
                      (state == SHORT_ARG && (prefix == 8'h03 || prefix == 8'h18 || prefix[7:2] == 6'b000100));
    end
    wire [15:0] pc_sum = (pc_absolute ? 16'd0 : pc) + (pc_data ? data : 16'(fetch_count));

    // Step 0: the micro-operation and its registers.
    always_comb begin : decode_state
        automatic logic to_operand;
        next = '0;
        next.x = X_A;
        next.y = Y_CONST;
        next.alu = ADD;
        next.rhs_register = 1'b1;
        next.rhs_word = 1'b1;
        next.word = 1'b1;
        next.write1_word = 1'b1;
        next.write1_index = 3'd7;
        next.x2 = X_A;
        next.y2 = Y_CONST;
        next.keep_c = 1'b1;
        index_a = 3'd7;
        index_b = prefix[2:0];
        to_operand = 1'b0;
        case (state)
            DECODE: if (code[7]) begin
                index_a = code[2:0];
                next.write1 = code[7:4] == 4'hb || code[7:4] == 4'hc;
                next.write1_index = code[2:0];
                next.constant = code[3] || code[2:0] == 7 ? P2 : P1;
                if (code[4]) next.constant = code[3] || code[2:0] == 7 ? N2 : N1;
                next.again = 1'b1;
                next.x2 = code[7:4] == 4'hb ? X_RESULT : X_A;
                next.increment2 = code[7:4] != 4'hd && !code[3] && code[2:0] == 7;
            end else begin
                // 19, 0A and 0F pop.
                index_a = code == 8'h0f ? 3'd6 : 3'd7;
                pop(code == 8'h19 || code == 8'h0a || code == 8'h0f);
            end
            SHORT_ARG: casez (prefix)
                8'b0100????: begin
                    index_a = prefix[2:0];
                    next.y = Y_DISP;
                    next.word = prefix[3];
                    subtract();
                    arithmetic_flags();
                end
                8'b0101????: begin
                    next.y = Y_DISP;
                    next.word = prefix[3];
                    next.alu = PASS_Y;
                    write_first(prefix[2:0], prefix[3]);
                    logic_flags();
                end
                // The flags of the stored register, then its address.
                8'b011?????, 8'b100?????: begin
                    index_a = 3'd6;
                    next.y = Y_RHS;
                    next.word = prefix[3];
                    next.alu = PASS_Y;
                    logic_flags();
                    next.again = 1'b1;
                    next.x2 = prefix[7] ? X_A : X_ZERO;
                    next.y2 = Y_DISP;
                end
                8'h14, 8'h1c: pop(1'b1);
                8'h17, 8'h1f: begin index_b = 3'd6; push(1'b1); end
                default: begin end
            endcase
            FRAME_LOAD: begin
                next.y = Y_DISP;
                next.word = word_op;
                next.alu = PASS_Y;
                write_first(prefix[2:0], word_op);
                logic_flags();
            end
            // The carry of this decrement tells that the count was not zero.
            COUNT_BRANCH: begin
                index_a = read_value[10:8];
                next.constant = N1;
                next.alu_c = 1'b1;
                write_first(read_value[10:8], 1'b1);
                next.write1 = read_value[15:11] == 5'h17 && (prefix == 1 || ccr[2] == (prefix == 6));
            end
            GENERAL_ARG: begin
                index_a = prefix[2:0];
                next.x = prefix[7] ? X_A : X_ZERO;
                next.y = Y_DISP;
            end
            GENERAL_EXT: begin
                index_a = code[2:0];
                next.word = 1'b0;
                if (code[5]) begin
                    next.alu = DECIMAL;
                    next.subtract = code[4];
                    next.flag_z = 1'b1;
                    next.flag_c = 1'b1;
                    next.z_and = 1'b1;
                    write_first(code[2:0], 1'b0);
                    next.write1 = (code[7:3] == 5'h14 || code[7:3] == 5'h16) && mode == REGISTER && !word_op;
                end else next.alu = PASS_X;
            end
            GENERAL_ALU: begin
                index_a = operation[2:0];
                next.y = Y_RHS;
                next.rhs_register = mode == REGISTER;
                next.rhs_word = word_op;
                next.word = word_op;
                write_first(operation[2:0], word_op);
                next.write1 = 1'b0;
                case (major)
                    5'h00: begin
                        next.y = Y_LITERAL;
                        if (!operation[2]) begin
                        end else if (operation[1]) begin
                            next.alu = PASS_Y;
                            logic_flags();
                            to_operand = 1'b1;
                        end else begin
                            next.x = X_RHS;
                            subtract();
                            arithmetic_flags();
                        end
                    end
                    5'h01: begin
                        next.x = X_RHS;
                        next.y = Y_CONST;
                        case ({operation[2], operation[0]})
                            2'b00: next.constant = P1;
                            2'b01: next.constant = P2;
                            2'b10: next.constant = N1;
                            2'b11: next.constant = N2;
                        endcase
                        arithmetic_flags();
                        to_operand = 1'b1;
                    end
                    5'h02: case (operation[2:0])
                        0, 1, 2: begin
                            next.y = Y_MOVED;
                            next.moved = operation[1:0] == 0 ? M_SWAP : operation[0] ? M_SIGN : M_ZERO;
                            next.alu = PASS_Y;
                            next.word = 1'b1;
                            logic_flags();
                            next.keep_c = operation[1:0] == 0;
                            write_first(prefix[2:0], 1'b1);
                            // SWAP exchanges the bytes of the full register.
                            if (operation[1:0] == 0) begin
                                next.rhs_register = 1'b1;
                                next.rhs_word = 1'b1;
                            end
                        end
                        3: begin
                            next.y = Y_CONST;
                            next.alu = PASS_Y;
                            logic_flags();
                            next.keep_c = 1'b0;
                            to_operand = 1'b1;
                        end
                        4: begin
                            next.x = X_ZERO;
                            subtract();
                            arithmetic_flags();
                            to_operand = 1'b1;
                        end
                        5: begin
                            next.x = X_RHS;
                            next.y = Y_CONST;
                            next.constant = N1;
                            next.alu = XOR;
                            logic_flags();
                            to_operand = 1'b1;
                        end
                        6, 7: begin
                            next.alu = PASS_Y;
                            logic_flags();
                            next.keep_c = 1'b0;
                            next.set_top = operation[0];
                            to_operand = operation[0];
                            if (operation[0]) next.word = 1'b0;
                        end
                    endcase
                    5'h03: begin
                        if (operation[0]) begin
                            next.y = Y_MOVED;
                            next.moved = M_RIGHT;
                            next.alu = PASS_Y;
                        end else begin
                            // A left shift adds the operand to itself.
                            next.x = X_RHS;
                            next.rotate_left = operation[2:1] == 2;
                            next.carry_in = operation[2:1] == 3 && ccr[0];
                            next.alu_c = 1'b1;
                            next.alu_v = operation[2:1] == 0;
                        end
                        logic_flags();
                        next.flag_c = 1'b1;
                        to_operand = 1'b1;
                    end
                    5'h04, 5'h14: begin
                        next.carry_in = major[4] && ccr[0];
                        next.z_and = major[4];
                        arithmetic_flags();
                        next.write1 = 1'b1;
                    end
                    5'h06, 5'h0e, 5'h16: begin
                        subtract();
                        next.carry_in = !(major[4] && ccr[0]);
                        arithmetic_flags();
                        next.write1 = major != 5'h0e;
                    end
                    5'h05, 5'h07: begin
                        if (!word_op) begin next.y = Y_MOVED; next.moved = M_SIGN; end
                        if (major[1]) subtract();
                        write_first(operation[2:0], 1'b1);
                    end
                    5'h08, 5'h0a, 5'h0c: begin
                        next.alu = major[2] ? XOR : major[1] ? AND : OR;
                        logic_flags();
                        next.write1 = 1'b1;
                    end
                    5'h09, 5'h0b, 5'h0d, 5'h0f, 5'h18, 5'h19, 5'h1a, 5'h1b, 5'h1c, 5'h1d, 5'h1e, 5'h1f:
                        if (mode == IMMEDIATE && !major[4] && major != 5'h0f) begin
                            next.x = X_CONTROL;
                            next.alu = major[2] ? XOR : major[1] ? AND : OR;
                            logic_flags();
                            if (operation[2:1] == 0) {next.flag_nv, next.flag_z, next.flag_c} = '0;
                        end else begin
                            next.x = X_BIT;
                            next.alu = major[2] ? XOR : major[1] ? CLEAR : OR;
                            next.flag_z = 1'b1;
                            next.z_bit = 1'b1;
                            to_operand = !(major[2] && major[1]);
                        end
                    5'h10: begin
                        next.alu = PASS_Y;
                        if (!peripheral_move) logic_flags();
                        next.write1 = 1'b1;
                    end
                    5'h11: next.alu = PASS_Y;
                    5'h12: if (mode == REGISTER) begin
                        next.rhs_word = 1'b1;
                        next.alu = PASS_Y;
                        write_first(operation[2:0], 1'b1);
                        next.again = 1'b1;
                        next.write2 = 1'b1;
                        next.write2_index = prefix[2:0];
                    end else begin
                        next.alu = PASS_X;
                        logic_flags();
                    end
                    5'h13: begin
                        next.x = X_CONTROL;
                        next.alu = PASS_X;
                        to_operand = 1'b1;
                    end
                    5'h15: begin
                        next.pair = 1'b1;
                        next.write1_word = 1'b1;
                        next.write1 = 1'b1;
                        if (word_op) next.write1_index[0] = 1'b1;
                        next.write2 = word_op;
                        next.write2_index = {operation[2:1], 1'b0};
                        next.word = 1'b1;
                    end
                    // The divisor passes the ALU for its zero check.
                    5'h17: next.alu = PASS_Y;
                endcase
                if (to_operand) begin
                    next.write1 = mode == REGISTER;
                    next.write1_index = prefix[2:0];
                end
            end
            DIVIDE: begin
                next.pair = 1'b1;
                next.write1 = divide_count == 1;
                next.write1_index = {operation[2:1], word_op || operation[0]};
                next.write2 = divide_count == 1 && word_op;
                next.write2_index = {operation[2:1], 1'b0};
                next.word = word_op;
            end
            INDIRECT_JUMP: begin
                // Page and address from a register pair, or an address.
                index_b = {code[2:1], code[0] || !code[4]};
                if (code[7]) begin
                    index_a = {code[2:1], 1'b0};
                    next.y = Y_RHS;
                    next.alu = PASS_Y;
                end else pop(code == 8'h19);
            end
            INDIRECT_DISP: if (operation[7]) begin
                index_a = operation[2:0];
                next.y = Y_DISP;
            end else pop(1'b1);
            LINK_FRAME: begin
                next.y = Y_LITERAL;
                next.write1 = 1'b1;
                next.again = 1'b1;
                next.write2 = 1'b1;
                next.write2_index = 3'd6;
            end
            UNLINK_FRAME: begin
                next.y = Y_DISP;
                next.alu = PASS_Y;
                write_first(3'd6, 1'b1);
            end
            PUSH_PC, PUSH_CP, PUSH_SR: push(1'b1);
            POP_SR, POP_CP: pop(1'b1);
            RETURN_PC: begin next.y = Y_LITERAL; next.write1 = 1'b1; end
            MULTIPLE: begin
                index_b = list_index;
                if (prefix[4]) push(register_list != 0);
                else pop(register_list != 0);
            end
            MULTIPLE_READ: begin
                next.y = Y_DISP;
                next.alu = PASS_Y;
                write_first(multiple_register, 1'b1);
                next.write1 = multiple_register != 7;
            end
            default: begin end
        endcase
        // The divide reads its dividend's register pair in step 1.
        if (t != 0) begin
            index_a = {operation[2:1], 1'b0};
            index_b = {operation[2:1], 1'b1};
        end
    end

    function automatic void write_first(input logic [2:0] index, input logic word_size);
        next.write1 = 1'b1;
        next.write1_index = index;
        next.write1_word = word_size;
    endfunction

    function automatic void subtract();
        next.subtract = 1'b1;
        next.carry_in = 1'b1;
    endfunction

    function automatic void arithmetic_flags();
        {next.flag_nv, next.flag_z, next.flag_c, next.alu_c, next.alu_v} = '1;
    endfunction

    function automatic void logic_flags();
        {next.flag_nv, next.flag_z, next.flag_c} = '1;
    endfunction

    // R7 <= A - 2. The result is the new stack address.
    function automatic void push(input logic valid);
        next.constant = N2;
        next.write1 = valid;
    endfunction

    // R7 <= A + 2. The second result is A, the address to read.
    function automatic void pop(input logic valid);
        next.constant = P2;
        next.write1 = valid;
        next.again = 1'b1;
    endfunction

    // Step 1: operand selection.
    wire [15:0] rhs_full = u.rhs_register ? b : operand;
    wire [15:0] rhs = {u.rhs_word ? rhs_full[15:8] : 8'h00, rhs_full[7:0]};
    wire rhs_top = word_op ? rhs[15] : rhs[7];
    wire [3:0] bit_index = major[4] ? {major[0], operation[2:0]} : a[3:0];
    logic [15:0] control_value, moved_value, x, y;
    logic right_in;
    always_comb begin
        case (operation[2:0])
            3'd0, 3'd1: control_value = sr;
            3'd3: control_value = {word_op ? br : 8'h00, br};
            3'd4: control_value = {word_op ? ep : 8'h00, ep};
            3'd5: control_value = {word_op ? dp : 8'h00, dp};
            3'd7: control_value = {8'h00, tp};
            default: control_value = '0;
        endcase
        case (operation[2:1])
            2'd0: right_in = rhs_top;
            2'd1: right_in = 1'b0;
            2'd2: right_in = rhs[0];
            2'd3: right_in = ccr[0];
        endcase
        case (u.moved)
            M_SWAP: moved_value = {rhs[7:0], rhs[15:8]};
            M_SIGN: moved_value = {{8{rhs[7]}}, rhs[7:0]};
            M_ZERO: moved_value = {8'h00, rhs[7:0]};
            M_RIGHT: moved_value = {right_in && word_op, rhs[15:9], word_op ? rhs[8] : right_in, rhs[7:1]};
        endcase
    end

    function automatic logic [15:0] select_x(input x_t choice);
        case (choice)
            X_A: return {word_op || !u.pair ? a[15:8] : 8'h00, a[7:0]};
            X_RHS: return rhs;
            X_CONTROL: return control_value;
            X_BIT: return 16'h0001 << bit_index;
            X_RESULT: return result;
            default: return '0;
        endcase
    endfunction

    function automatic logic [15:0] select_y(input y_t choice);
        case (choice)
            Y_RHS: return rhs;
            Y_MOVED: return moved_value;
            Y_DISP: return data;
            Y_LITERAL: return literal;
            default: return {{14{u.constant[2]}}, u.constant[1:0]};
        endcase
    endfunction

    // Step 2: ALU. The carries out of bits 7 and 15 read as borrows of a
    // subtraction.
    logic subtracting, carry_in, plain_c, bit_clear;
    wire [16:0] sum = {1'b0, x} + {subtracting, y ^ {16{subtracting}}} + 17'(carry_in);
    wire sum_carry = u.word ? sum[16] : sum[8] ^ x[8] ^ y[8];
    wire sum_overflow = u.word ? (x[15] ^ sum[15]) & (y[15] ^ subtracting ^ sum[15]) :
                                 (x[7] ^ sum[7]) & (y[7] ^ subtracting ^ sum[7]);

    // Decimal add and subtract of bytes A and B.
    logic [7:0] decimal;
    logic decimal_carry;
    always_comb begin
        automatic logic [4:0] low, high;
        automatic logic adjust;
        if (u.subtract) begin
            low = {1'b0, a[3:0]} - {1'b0, b[3:0]} - 5'(ccr[0]);
            adjust = low[4];
            high = {1'b0, a[7:4]} - {1'b0, b[7:4]} - 5'(adjust);
            decimal_carry = high[4];
            decimal = {high[3:0] + (decimal_carry ? 4'd10 : 4'd0), low[3:0] + (adjust ? 4'd10 : 4'd0)};
        end else begin
            low = {1'b0, a[3:0]} + {1'b0, b[3:0]} + 5'(ccr[0]);
            adjust = low > 5'd9;
            high = {1'b0, a[7:4]} + {1'b0, b[7:4]} + 5'(adjust);
            decimal_carry = high > 5'd9;
            decimal = {high[3:0] - (decimal_carry ? 4'd10 : 4'd0), low[3:0] - (adjust ? 4'd10 : 4'd0)};
        end
    end

    logic [15:0] alu_result;
    always_comb begin
        case (u.alu)
            AND: alu_result = x & y;
            OR: alu_result = x | y;
            XOR: alu_result = x ^ y;
            CLEAR: alu_result = ~x & y;
            PASS_X: alu_result = x;
            PASS_Y: alu_result = y;
            DECIMAL: alu_result = {8'h00, decimal};
            default: alu_result = sum[15:0];
        endcase
    end

    // Multiply, and one restoring division step per phi.
    logic [31:0] product;
    logic divide_overflow;
    always_ff @(posedge clk) product <= x * y;
    wire dividing = state == DIVIDE;
    wire [16:0] trial = {remainder, dividend[31]};
    wire [16:0] trial_difference = trial - {1'b0, divisor};
    wire [15:0] pair_low = !dividing ? product[15:0] :
                           {word_op ? dividend[15:8] : remainder[7:0], dividend[7:0]};
    wire [15:0] pair_high = dividing ? remainder : product[31:16];

    // Flags of the first result, or of a pair's low word.
    logic flag_n, flag_z, flag_v, flag_c;
    always_ff @(posedge clk) begin : micro_steps
        t <= reset || enable ? 3'd0 : t == 3'd6 ? t : t + 1'b1;
        if (t == 0) begin
            u <= next;
            a <= read_a;
            b <= read_b;
            multiple_register <= state == MULTIPLE ? list_index : multiple_register;
        end
        if (t == 1) begin
            x <= select_x(u.x);
            y <= select_y(u.y);
            subtracting <= u.subtract;
            carry_in <= u.rotate_left ? rhs_top : u.carry_in;
            plain_c <= u.moved == M_RIGHT && u.y == Y_MOVED ? rhs[0] : u.keep_c && ccr[0];
            bit_clear <= !rhs[bit_index];
            divide_overflow <= (word_op && dividend[31:16] != 0) || (!word_op && dividend[31:8] != 0);
        end
        if (t == 2) begin
            result <= alu_result;
            flag_c <= u.alu == DECIMAL ? decimal_carry : u.alu_c ? sum_carry : plain_c;
            flag_v <= u.alu_v && sum_overflow;
        end
        if (t == 3) begin
            if (u.pair) result <= pair_low;
            if (u.again) begin
                x <= select_x(u.x2);
                y <= u.y2 == Y_DISP ? data : 16'd0;
                subtracting <= 1'b0;
                carry_in <= u.increment2;
            end
        end
        if (t == 4) begin
            if (u.pair) result <= pair_high;
            if (u.again) result <= sum[15:0];
        end
        if (t == (u.pair ? 3'd4 : 3'd3)) begin
            flag_n <= u.word ? result[15] : result[7];
            flag_z <= result[7:0] == 0 && (!u.word || result[15:8] == 0);
        end

        if (dividing) begin
            if (t == 0) begin
                dividend <= {dividend[30:0], !trial_difference[16]};
                remainder <= trial_difference[16] ? trial[15:0] : trial_difference[15:0];
            end
        end else if (t == 1) begin
            dividend <= word_op ? {read_a, read_b} : {16'b0, a};
            remainder <= '0;
        end
    end

    wire first_write = t == (u.pair ? 3'd4 : 3'd3) && u.write1 && !(dividing && divide_overflow);
    wire second_write = t == 5 && u.write2 && !(dividing && divide_overflow);
    always_comb begin
        write_low = reset || first_write || second_write;
        write_high = reset || (first_write && u.write1_word) || second_write;
        write_index = reset ? clear_index : t == 5 ? u.write2_index : u.write1_index;
        write_data = reset ? 16'd0 : {result[15:8], result[7] || u.set_top, result[6:0]};
    end

    function automatic logic branch_condition(input logic [3:0] condition, flags);
        logic n, z, v, c;
        {n, z, v, c} = flags;
        case (condition[3:1])
            3'd0: return !condition[0];
            3'd1: return (c || z) == condition[0];
            3'd2: return c == condition[0];
            3'd3: return z == condition[0];
            3'd4: return v == condition[0];
            3'd5: return n == condition[0];
            3'd6: return (n ^ v) == condition[0];
            3'd7: return (z || (n ^ v)) == condition[0];
        endcase
    endfunction

    function automatic logic [7:0] register_page(input logic [2:1] index);
        if (index == 2'b11) return tp;
        if (index[2]) return ep;
        return dp;
    endfunction

    task automatic control_write;
        case (operation[2:0])
            3'd0: {trace_bit, irq_mask, ccr} <= {result[15], result[10:8], result[3:0]};
            3'd1: ccr <= result[3:0];
            3'd3: br <= result[7:0];
            3'd4: ep <= result[7:0];
            3'd5: dp <= result[7:0];
            3'd7: tp <= result[7:0];
            default: begin end
        endcase
        inhibit_irq <= 1'b1;
    endtask

    // The bus address follows from the state that starts the access. A state
    // that starts none may leave any address here.
    typedef enum logic [1:0] {A_RESULT, A_PC, A_OPERAND, A_NEXT} address_t;
    address_t address_select;
    always_comb begin
        case (state)
            BUS_READ, BUS_WRITE: address_select = A_NEXT;
            FETCH, GENERAL_ARG: address_select = A_PC;
            DECODE: address_select = code == 8'h19 || code == 8'h0a || code == 8'h0f ? A_RESULT : A_PC;
            INDIRECT_JUMP: address_select = code == 8'h19 ? A_RESULT : A_PC;
            GENERAL_CODE: address_select = code[7:3] == 0 ? A_PC : A_OPERAND;
            GENERAL_EXT, GENERAL_LITERAL, GENERAL_ALU: address_select = A_OPERAND;
            default: address_select = A_RESULT;
        endcase
    end
    logic [23:0] address_base;
    always_comb begin
        case (address_select)
            // A stack access, or the operand of a short instruction.
            A_RESULT: address_base = {state == SHORT_ARG && !prefix[7] && prefix[6] ? 8'b0 : tp, result};
            A_PC: address_base = {cp, pc};
            A_OPERAND: address_base = operand_address;
            A_NEXT: address_base = bus_addr;
        endcase
    end
    always_ff @(posedge clk)
        if (enable && ((state != BUS_READ && state != BUS_WRITE) || bus_response)) begin
            if (state == VECTOR) bus_addr <= {16'b0, vector_number, 2'b0};
            else bus_addr <= {address_base[23:16], address_base[15:0] + 16'(address_select == A_NEXT)};
        end

    task automatic read_bus(input logic [2:0] count, input state_t continuation);
        bus_bytes <= count;
        bus_next <= continuation;
        read_value <= '0;
        state <= BUS_READ;
    endtask

    task automatic fetch_bytes(input state_t continuation);
        read_bus({1'b0, fetch_count}, continuation);
        pc <= pc_sum;
    endtask

    task automatic write_bus(input logic word_size, input logic [15:0] value, input state_t continuation);
        bus_bytes <= word_size ? 3'd2 : 3'd1;
        write_value <= value;
        bus_next <= continuation;
        state <= BUS_WRITE;
    endtask

    task automatic take_vector(input logic [5:0] number, input logic change_mask,
                               input logic [2:0] priority_level);
        vector_number <= number;
        vector_mask <= change_mask;
        vector_priority <= priority_level;
        exception_entry <= 1'b1;
        sleep <= 1'b0;
        state <= PUSH_PC;
    endtask

    task automatic bad_instruction;
        illegal <= 1'b1;
        take_vector(6'd2, 1'b0, 3'd0);
    endtask

    // The register file write of a register operand is step 3.
    task automatic write_operand;
        case (mode)
            REGISTER: begin end
            MEMORY: begin
                if (word_op && operand_address[0]) take_vector(6'd8, 1'b0, 3'd0);
                else write_bus(word_op, write_data, FETCH);
            end
            default: bad_instruction();
        endcase
    endtask

    task automatic read_operand;
        if (word_op && operand_address[0]) take_vector(6'd8, 1'b0, 3'd0);
        else read_bus(word_op ? 3'd2 : 3'd1, GENERAL_MEMORY);
    endtask

    task automatic push_word(input logic [15:0] value, input state_t continuation);
        write_bus(1'b1, value, continuation);
    endtask

    task automatic pop_word(input state_t continuation);
        read_bus(3'd2, continuation);
    endtask

    task automatic call(input logic [15:0] address, input logic far);
        jump_pc <= address;
        far_call <= far;
        exception_entry <= 1'b0;
        state <= PUSH_PC;
    endtask

    task automatic update_flags;
        if (u.flag_nv) {ccr[3], ccr[1]} <= {flag_n, flag_v};
        if (u.flag_z) ccr[2] <= u.z_bit ? bit_clear : flag_z && (!u.z_and || ccr[2]);
        if (u.flag_c) ccr[0] <= flag_c;
    endtask

    always_ff @(posedge clk) begin : execute
        if (reset) begin
            // Exception vector 0 holds the start address.
            state <= VECTOR;
            vector_number <= '0;
            pc <= '0;
            {trace_bit, irq_mask, ccr} <= 8'h70;
            cp <= '0;
            dp <= '0;
            ep <= '0;
            tp <= '0;
            br <= '0;
            sleep <= 1'b0;
            inhibit_irq <= 1'b0;
            illegal <= 1'b0;
            bus_response <= 1'b0;
        end else if (!enable) begin
            if (bus_valid && bus_ready) begin
                bus_response <= 1'b1;
                bus_reply <= bus_rdata;
            end
        end else begin
            case (state)
                // A transfer completes on the phi edge after its response
                // was captured, so the execute logic never sees the bus
                // combinationally. A response on this clock waits one phi.
                BUS_READ, BUS_WRITE: if (!bus_response) begin
                    if (bus_ready) begin
                        bus_response <= 1'b1;
                        bus_reply <= bus_rdata;
                    end
                end else begin
                    if (state == BUS_READ) read_value <= {read_value[15:0], bus_reply};
                    bus_response <= 1'b0;
                    bus_bytes <= bus_bytes - 1'b1;
                    if (bus_bytes == 1) state <= bus_next;
                end
                FETCH: begin
                    if (!inhibit_irq && irq_level > irq_mask)
                        take_vector(irq_vector, 1'b1, irq_level);
                    else if (!sleep) begin
                        if (!illegal) instruction_pc <= {cp, pc};
                        inhibit_irq <= 1'b0;
                        fetch_bytes(DECODE);
                    end
                end
                DECODE: begin
                    prefix <= code;
                    casez (code)
                        8'h00: state <= FETCH;
                        8'h1a: begin sleep <= 1'b1; state <= FETCH; end
                        8'h19: begin literal <= '0; pop_word(RETURN_PC); end
                        8'h09: begin
                            if (ccr[1]) take_vector(6'd4, 1'b0, 3'd0);
                            else state <= FETCH;
                        end
                        8'h0a: pop_word(POP_SR);
                        8'h0f: pop_word(UNLINK_FRAME);
                        8'h01, 8'h06, 8'h07: fetch_bytes(COUNT_BRANCH);
                        8'h11: fetch_bytes(INDIRECT_JUMP);
                        8'h02, 8'h03, 8'h08, 8'h0e, 8'h10, 8'h12, 8'h13, 8'h14, 8'h17, 8'h18, 8'h1c, 8'h1e, 8'h1f,
                        8'b001?????, 8'b01??????, 8'b100?????: fetch_bytes(SHORT_ARG);
                        8'h04, 8'h05, 8'h0c, 8'h0d, 8'h15, 8'h1d, 8'b111?????: fetch_bytes(GENERAL_ARG);
                        8'b101?????, 8'b110?????: begin
                            mode <= code[7:4] == 4'ha ? REGISTER : MEMORY;
                            word_op <= code[3];
                            operand_address <= {register_page(code[2:1]), result};
                            fetch_bytes(GENERAL_CODE);
                        end
                        default: bad_instruction();
                    endcase
                end
                SHORT_ARG: begin
                    state <= FETCH;
                    casez (prefix)
                        8'b001?????: if (branch_condition(prefix[3:0], ccr)) pc <= pc_sum;
                        8'b010?????: update_flags();
                        8'b011?????, 8'b100?????: begin
                            word_op <= prefix[3];
                            if (prefix[3] && result[0]) take_vector(6'd8, 1'b0, 3'd0);
                            else if (prefix[4]) begin
                                update_flags();
                                write_bus(prefix[3], b, FETCH);
                            end else read_bus(prefix[3] ? 3'd2 : 3'd1, FRAME_LOAD);
                        end
                        8'h03, 8'h18, 8'h0e, 8'h1e: begin
                            jump_page <= read_value[23:16];
                            call(pc_sum, prefix == 8'h03);
                        end
                        8'h10, 8'h13: begin
                            pc <= pc_sum;
                            if (prefix[0]) cp <= read_value[23:16];
                        end
                        8'h14, 8'h1c: begin literal <= data; pop_word(RETURN_PC); end
                        8'h17, 8'h1f: begin literal <= data; push_word(b, LINK_FRAME); end
                        8'h02, 8'h12: begin register_list <= code; state <= MULTIPLE; end
                        8'h08: if (code[7:4] == 4'h1) take_vector({2'b01, code[3:0]}, 1'b0, 3'd0);
                               else bad_instruction();
                        default: bad_instruction();
                    endcase
                end
                FRAME_LOAD: begin update_flags(); state <= FETCH; end
                COUNT_BRANCH: begin
                    state <= FETCH;
                    if (read_value[15:11] != 5'h17) bad_instruction();
                    else if (u.write1 && flag_c) pc <= pc_sum;
                end
                GENERAL_ARG: begin
                    mode <= prefix[2:0] == 4 && prefix[7:4] == 0 ? IMMEDIATE : MEMORY;
                    word_op <= prefix[3];
                    operand <= read_value[15:0];
                    operand_address <= {prefix[7] ? register_page(prefix[2:1]) : prefix[4] ? dp : 8'b0, result};
                    fetch_bytes(GENERAL_CODE);
                end
                GENERAL_CODE: begin
                    operation <= code;
                    peripheral_move <= 1'b0;
                    if (code == 0) fetch_bytes(GENERAL_EXT);
                    else if (code[7:3] == 0) fetch_bytes(GENERAL_LITERAL);
                    else if (code[7:3] == 5'h12 || code[7:3] == 5'h13 || code == 8'h13 || mode != MEMORY)
                        state <= GENERAL_ALU;
                    else read_operand();
                end
                GENERAL_EXT: begin
                    state <= FETCH;
                    case (code[7:3])
                        5'h10, 5'h12: if (mode == MEMORY && !word_op) begin
                            operation <= code;
                            peripheral_move <= 1'b1;
                            if (code[4]) write_operand();
                            else read_operand();
                        end else bad_instruction();
                        5'h14, 5'h16: if (mode == REGISTER && !word_op) update_flags();
                                      else bad_instruction();
                        default: bad_instruction();
                    endcase
                end
                GENERAL_LITERAL: begin
                    literal <= data;
                    if (operation[2:1] == 3 || mode != MEMORY) state <= GENERAL_ALU;
                    else read_operand();
                end
                GENERAL_MEMORY: begin operand <= read_value[15:0]; state <= GENERAL_ALU; end
                GENERAL_ALU: begin
                    state <= FETCH;
                    update_flags();
                    case (major)
                        5'h00: if (!operation[2]) bad_instruction();
                               else if (operation[1]) write_operand();
                        5'h01, 5'h03, 5'h13: write_operand();
                        5'h02: if (operation[2:0] == 3 || operation[2:0] == 4 || operation[2:0] == 5 ||
                                   operation[2:0] == 7) write_operand();
                        5'h09, 5'h0b, 5'h0d: if (mode == IMMEDIATE) control_write();
                                             else write_operand();
                        5'h18, 5'h19, 5'h1a, 5'h1b, 5'h1c, 5'h1d: write_operand();
                        5'h11: control_write();
                        5'h12: if (mode != REGISTER) write_operand();
                        // N and Z of the full product: the low word's flags
                        // and the high word, which is the result now.
                        5'h15: ccr <= {word_op ? result[15] : flag_n, flag_z && result == 0, 2'b00};
                        5'h17: if (flag_z) begin
                            ccr <= 4'b0100;
                            take_vector(6'd3, 1'b0, 3'd0);
                        end else begin
                            divisor <= result;
                            divide_count <= 32;
                            state <= DIVIDE;
                        end
                        default: begin end
                    endcase
                end
                DIVIDE: begin
                    divide_count <= divide_count - 1'b1;
                    if (divide_count == 1) begin
                        ccr <= divide_overflow ? 4'b0010 : {flag_n, flag_z, 2'b00};
                        state <= FETCH;
                    end
                end
                INDIRECT_JUMP: begin
                    casez (code)
                        8'h19: begin literal <= '0; pop_word(POP_CP); end
                        8'h14, 8'h1c, 8'b111?????: begin
                            operation <= code;
                            fetch_bytes(INDIRECT_DISP);
                        end
                        8'b11000???, 8'b11010???: begin
                            if (!code[4]) cp <= a[7:0];
                            pc <= result;
                            state <= FETCH;
                        end
                        8'b11001???, 8'b11011???: begin
                            jump_page <= a[7:0];
                            call(result, !code[4]);
                        end
                        default: bad_instruction();
                    endcase
                end
                INDIRECT_DISP: begin
                    if (!operation[7]) begin literal <= data; pop_word(POP_CP); end
                    else if (operation[3]) call(result, 1'b0);
                    else begin pc <= result; state <= FETCH; end
                end
                LINK_FRAME, UNLINK_FRAME: state <= FETCH;
                PUSH_PC: push_word(pc, (exception_entry || far_call) ? PUSH_CP : ENTER);
                PUSH_CP: push_word({8'b0, cp}, exception_entry ? PUSH_SR : ENTER);
                PUSH_SR: begin
                    push_word(sr, VECTOR);
                    trace_bit <= 1'b0;
                    if (vector_mask) irq_mask <= vector_priority;
                end
                VECTOR: read_bus(3'd4, VECTOR_LOAD);
                VECTOR_LOAD: begin cp <= read_value[23:16]; pc <= pc_sum; state <= FETCH; end
                ENTER: begin
                    if (far_call) cp <= jump_page;
                    pc <= jump_pc;
                    state <= FETCH;
                end
                POP_SR: begin
                    {trace_bit, irq_mask, ccr} <= {read_value[15], read_value[10:8], read_value[3:0]};
                    literal <= '0;
                    pop_word(POP_CP);
                end
                POP_CP: begin cp <= code; pop_word(RETURN_PC); end
                RETURN_PC: begin
                    pc <= pc_sum;
                    if (prefix == 8'h0a) inhibit_irq <= 1'b1;
                    state <= FETCH;
                end
                MULTIPLE: begin
                    if (register_list == 0) state <= FETCH;
                    else begin
                        if (prefix[4]) push_word(multiple_register == 7 ? result : b, MULTIPLE);
                        else pop_word(MULTIPLE_READ);
                        register_list[multiple_register] <= 1'b0;
                    end
                end
                MULTIPLE_READ: state <= MULTIPLE;
                default: state <= VECTOR;
            endcase
        end
    end
endmodule
