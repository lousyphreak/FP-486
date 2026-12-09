// H8/500 CPU in maximum mode, as used by the SC-55's H8/532.
// Instruction encodings and architectural state follow the Hitachi manual.
module sc55_h8_532 (
    input  wire        clk, reset, enable,
    output wire        bus_valid, bus_write,
    output logic [23:0] bus_addr,
    output wire [7:0]  bus_wdata,
    input  wire        bus_ready,
    input  wire [7:0]  bus_rdata,
    input  wire [5:0]  irq_vector,
    input  wire [2:0]  irq_level,
    output logic       illegal,
    output logic [23:0] illegal_pc
);
    typedef enum logic [5:0] {
        RESET_VECTOR, BUS_READ, BUS_WRITE, FETCH, DECODE, SHORT_ARG, FRAME_LOAD,
        COUNT_BRANCH, GENERAL_ARG, GENERAL_CODE, GENERAL_EXT, GENERAL_MEMORY,
        GENERAL_LITERAL, GENERAL_ALU, INDIRECT_JUMP, INDIRECT_DISP,
        LINK_FRAME, UNLINK_FRAME, ENTER, PUSH_PC, PUSH_CP,
        PUSH_SR, VECTOR, VECTOR_LOAD, POP_SR, POP_CP, RETURN_PC,
        MULTIPLE, MULTIPLE_READ, DIVIDE
    } state_t;
    typedef enum logic [1:0] {REGISTER, MEMORY, IMMEDIATE} mode_t;
    state_t state, bus_next;
    mode_t mode;

    logic [15:0] r [0:7];
    logic [15:0] pc, sr;
    logic [7:0] cp, dp, ep, tp, br;
    logic sleep, inhibit_irq;
    logic [23:0] instruction_pc;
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
    logic [31:0] read_value;
    logic [15:0] write_value;
    logic [31:0] dividend;
    logic [16:0] remainder;
    logic [15:0] divisor;
    logic [5:0] divide_count;

    assign bus_valid = (state == BUS_READ || state == BUS_WRITE) && !bus_response;
    assign bus_write = state == BUS_WRITE;
    assign bus_wdata = bus_bytes == 2 ? write_value[15:8] : write_value[7:0];

    function automatic logic [15:0] sext8(input logic [7:0] value);
        return {{8{value[7]}}, value};
    endfunction

    function automatic logic [15:0] sized(input logic word_size, input logic [15:0] value);
        return word_size ? value : {8'b0, value[7:0]};
    endfunction

    function automatic logic [3:0] logic_flags(input logic word_size, input logic [15:0] value,
                                                input logic carry);
        return {word_size ? value[15] : value[7], sized(word_size, value) == 0, 1'b0, carry};
    endfunction

    // Arithmetic uses a 17th bit for carry/borrow and a separate signed
    // result for overflow. The low byte and low word share the same adder.
    function automatic logic [19:0] arithmetic(
        input logic word_size, subtract, carry_in,
        input logic [15:0] lhs, rhs
    );
        logic [16:0] a, b, result;
        logic signed [16:0] signed_a, signed_b, signed_result;
        logic ov, carry;
        a = {1'b0, sized(word_size, lhs)};
        b = {1'b0, sized(word_size, rhs)};
        result = subtract ? a - b - 17'(carry_in) : a + b + 17'(carry_in);
        signed_a = word_size ? $signed({lhs[15], lhs}) : $signed({{9{lhs[7]}}, lhs[7:0]});
        signed_b = word_size ? $signed({rhs[15], rhs}) : $signed({{9{rhs[7]}}, rhs[7:0]});
        signed_result = subtract ? signed_a - signed_b - $signed({16'b0, carry_in}) :
                                   signed_a + signed_b + $signed({16'b0, carry_in});
        ov = word_size ? signed_result[16] != signed_result[15] :
                         signed_result[8] != signed_result[7];
        carry = word_size ? result[16] : result[8];
        return {logic_flags(word_size, result[15:0], carry) | {2'b0, ov, 1'b0},
                sized(word_size, result[15:0])};
    endfunction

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

    function automatic logic [7:0] register_page(input logic [2:0] index);
        if (index[2:1] == 2'b11) return tp;
        if (index[2]) return ep;
        return dp;
    endfunction

    function automatic logic [15:0] control_read(input logic [2:0] index, input logic word_size);
        case (index)
            3'd0, 3'd1: return sr & 16'h870f;
            3'd3: return word_size ? {br, br} : {8'b0, br};
            3'd4: return word_size ? {ep, ep} : {8'b0, ep};
            3'd5: return word_size ? {dp, dp} : {8'b0, dp};
            3'd7: return {8'b0, tp};
            default: return 0;
        endcase
    endfunction

    task automatic control_write(input logic [2:0] index, input logic word_size,
                                 input logic [15:0] value);
        case (index)
            3'd0: sr <= value & 16'h870f;
            3'd1: sr[7:0] <= value[7:0] & 8'h0f;
            3'd3: br <= value[7:0];
            3'd4: ep <= value[7:0];
            3'd5: dp <= value[7:0];
            3'd7: tp <= value[7:0];
            default: begin end
        endcase
        inhibit_irq <= 1'b1;
    endtask

    task automatic read_bus(input logic [23:0] address, input logic [2:0] count,
                            input state_t continuation);
        bus_addr <= address;
        bus_bytes <= count;
        bus_next <= continuation;
        read_value <= '0;
        state <= BUS_READ;
    endtask

    task automatic fetch_bytes(input logic [2:0] count, input state_t continuation);
        read_bus({cp, pc}, count, continuation);
        pc <= pc + 16'(count);
    endtask

    task automatic write_bus(input logic [23:0] address, input logic word_size,
                             input logic [15:0] value, input state_t continuation);
        bus_addr <= address;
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
        illegal_pc <= instruction_pc;
        take_vector(6'd2, 1'b0, 3'd0);
    endtask

    task automatic set_register(input logic [2:0] index, input logic word_size,
                                input logic [15:0] value);
        if (word_size) r[index] <= value;
        else r[index][7:0] <= value[7:0];
    endtask

    task automatic write_operand(input logic [15:0] value);
        case (mode)
            REGISTER: set_register(prefix[2:0], word_op, value);
            MEMORY: begin
                if (word_op && operand_address[0]) take_vector(6'd8, 1'b0, 3'd0);
                else write_bus(operand_address, word_op, value, FETCH);
            end
            IMMEDIATE: bad_instruction();
            default: bad_instruction();
        endcase
    endtask

    task automatic push(input logic [15:0] value, input state_t continuation);
        logic [15:0] address;
        address = r[7] - 16'd2;
        r[7] <= address;
        write_bus({tp, address}, 1'b1, value, continuation);
    endtask

    task automatic pop(input state_t continuation);
        read_bus({tp, r[7]}, 3'd2, continuation);
        r[7] <= r[7] + 16'd2;
    endtask

    always_ff @(posedge clk) begin : execute
        automatic logic [7:0] code;
        automatic logic [2:0] index;
        automatic logic [4:0] major;
        automatic logic [15:0] value, lhs, rhs, address, step_size;
        automatic logic [19:0] alu;
        automatic logic [3:0] flags, bit_index;
        automatic logic [31:0] product, quotient;
        automatic logic [16:0] trial;
        automatic logic signed [5:0] decimal_low, decimal_high;
        automatic logic carry, word_size;

        if (reset) begin
            state <= RESET_VECTOR;
            pc <= '0;
            sr <= 16'h0700;
            cp <= '0;
            dp <= '0;
            ep <= '0;
            tp <= '0;
            br <= '0;
            sleep <= 1'b0;
            inhibit_irq <= 1'b0;
            illegal <= 1'b0;
            illegal_pc <= '0;
            bus_response <= 1'b0;
            for (int i = 0; i < 8; ++i) r[i] <= '0;
        end else if (!enable) begin
            if (bus_valid && bus_ready) begin
                bus_response <= 1'b1;
                bus_reply <= bus_rdata;
            end
        end else begin
            code = read_value[7:0];
            index = prefix[2:0];
            word_size = prefix[3];
            major = operation[7:3];
            case (state)
                RESET_VECTOR: read_bus(24'b0, 3'd4, VECTOR_LOAD);
                // A transfer completes on the phi edge after its response
                // was captured, so the execute logic never sees the bus
                // combinationally. A response on this clock waits one phi.
                BUS_READ, BUS_WRITE: if (!bus_response) begin
                    if (bus_ready) begin
                        bus_response <= 1'b1;
                        bus_reply <= bus_rdata;
                    end
                end else begin
                    if (state == BUS_READ) read_value <= {read_value[23:0], bus_reply};
                    bus_response <= 1'b0;
                    bus_bytes <= bus_bytes - 1'b1;
                    bus_addr[15:0] <= bus_addr[15:0] + 1'b1;
                    if (bus_bytes == 1) state <= bus_next;
                end
                FETCH: begin
                    if (!inhibit_irq && irq_level > sr[10:8])
                        take_vector(irq_vector, 1'b1, irq_level);
                    else if (!sleep) begin
                        instruction_pc <= {cp, pc};
                        inhibit_irq <= 1'b0;
                        fetch_bytes(3'd1, DECODE);
                    end
                end
                DECODE: begin
                    prefix <= code;
                    casez (code)
                        8'h00: state <= FETCH;
                        8'h1a: begin sleep <= 1'b1; state <= FETCH; end
                        8'h19: begin literal <= '0; pop(RETURN_PC); end
                        8'h09: begin
                            if (sr[1]) take_vector(6'd4, 1'b0, 3'd0);
                            else state <= FETCH;
                        end
                        8'h0a: pop(POP_SR);
                        8'h0f: begin
                            read_bus({tp, r[6]}, 3'd2, UNLINK_FRAME);
                            r[7] <= r[6] + 16'd2;
                        end
                        8'h03, 8'h13: fetch_bytes(3'd3, SHORT_ARG);
                        8'h10, 8'h18, 8'h1e, 8'h1c, 8'h1f: fetch_bytes(3'd2, SHORT_ARG);
                        8'h01, 8'h06, 8'h07: fetch_bytes(3'd2, COUNT_BRANCH);
                        8'h11: fetch_bytes(3'd1, INDIRECT_JUMP);
                        8'h02, 8'h08, 8'h0e, 8'h12, 8'h14, 8'h17: fetch_bytes(3'd1, SHORT_ARG);
                        8'b0011????: fetch_bytes(3'd2, SHORT_ARG);
                        8'b0010????: fetch_bytes(3'd1, SHORT_ARG);
                        8'b010?1???: fetch_bytes(3'd2, SHORT_ARG);
                        8'b010?0???, 8'b011?????, 8'b100?????: fetch_bytes(3'd1, SHORT_ARG);
                        8'h04, 8'h05, 8'b1110????: fetch_bytes(3'd1, GENERAL_ARG);
                        8'h0c, 8'h15, 8'h1d, 8'b1111????: fetch_bytes(3'd2, GENERAL_ARG);
                        8'h0d: fetch_bytes(3'd1, GENERAL_ARG);
                        8'b101?????, 8'b110?????: begin
                            mode <= code[7:4] == 4'ha ? REGISTER : MEMORY;
                            word_op <= code[3];
                            step_size = (code[3] || code[2:0] == 7) ? 16'd2 : 16'd1;
                            address = r[code[2:0]];
                            if (code[7:4] == 4'hb) begin
                                address = address - step_size;
                                r[code[2:0]] <= address;
                            end else if (code[7:4] == 4'hc) r[code[2:0]] <= address + step_size;
                            if (code[7:4] != 4'hd && !code[3] && code[2:0] == 7)
                                address = address + 1'b1;
                            operand_address <= {register_page(code[2:0]), address};
                            fetch_bytes(3'd1, GENERAL_CODE);
                        end
                        default: bad_instruction();
                    endcase
                end
                SHORT_ARG: begin
                    state <= FETCH;
                    casez (prefix)
                        8'b001?????: if (branch_condition(prefix[3:0], sr[3:0]))
                            pc <= pc + (prefix[4] ? read_value[15:0] : sext8(code));
                        8'b0100????: begin
                            alu = arithmetic(word_size, 1'b1, 1'b0, r[index], read_value[15:0]);
                            sr[3:0] <= alu[19:16];
                        end
                        8'b0101????: begin
                            set_register(index, word_size, read_value[15:0]);
                            sr[3:0] <= logic_flags(word_size, read_value[15:0], sr[0]);
                        end
                        8'b011?????, 8'b100?????: begin
                            address = prefix[7] ? r[6] + sext8(code) : {br, code};
                            word_op <= word_size;
                            if (word_size && address[0]) take_vector(6'd8, 1'b0, 3'd0);
                            else if (prefix[4]) begin
                                sr[3:0] <= logic_flags(word_size, r[index], sr[0]);
                                write_bus({prefix[7] ? tp : 8'b0, address}, word_size, r[index], FETCH);
                            end else read_bus({prefix[7] ? tp : 8'b0, address}, word_size ? 3'd2 : 3'd1, FRAME_LOAD);
                        end
                        8'h03, 8'h18, 8'h0e, 8'h1e: begin
                            jump_pc <= prefix == 8'h0e ? pc + sext8(code) :
                                       prefix == 8'h1e ? pc + read_value[15:0] : read_value[15:0];
                            jump_page <= read_value[23:16];
                            far_call <= prefix == 8'h03;
                            exception_entry <= 1'b0;
                            state <= PUSH_PC;
                        end
                        8'h10, 8'h13: begin
                            pc <= read_value[15:0];
                            if (prefix == 8'h13) cp <= read_value[23:16];
                        end
                        8'h14: begin literal <= sext8(code); pop(RETURN_PC); end
                        8'h1c: begin literal <= read_value[15:0]; pop(RETURN_PC); end
                        8'h17, 8'h1f: begin
                            literal <= prefix[3] ? read_value[15:0] : sext8(code);
                            push(r[6], LINK_FRAME);
                        end
                        8'h02, 8'h12: begin register_list <= code; state <= MULTIPLE; end
                        8'h08: if (code[7:4] == 4'h1) take_vector({2'b01, code[3:0]}, 1'b0, 3'd0);
                               else bad_instruction();
                        default: bad_instruction();
                    endcase
                end
                FRAME_LOAD: begin
                    set_register(index, word_op, read_value[15:0]);
                    sr[3:0] <= logic_flags(word_op, read_value[15:0], sr[0]);
                    state <= FETCH;
                end
                COUNT_BRANCH: begin
                    index = read_value[10:8];
                    state <= FETCH;
                    if (read_value[15:11] != 5'h17) bad_instruction();
                    else if (prefix == 1 || sr[2] == (prefix == 6)) begin
                        r[index] <= r[index] - 1'b1;
                        if (r[index] != 0) pc <= pc + sext8(code);
                    end
                end
                GENERAL_ARG: begin
                    mode <= prefix[2:0] == 4 && prefix[7:4] == 0 ? IMMEDIATE : MEMORY;
                    word_op <= word_size;
                    operand <= read_value[15:0];
                    case (prefix[7:4])
                        4'h0: operand_address <= {8'b0, br, code};
                        4'h1: operand_address <= {dp, read_value[15:0]};
                        4'he: operand_address <= {register_page(index), 16'(r[index] + sext8(code))};
                        4'hf: operand_address <= {register_page(index), 16'(r[index] + read_value[15:0])};
                        default: operand_address <= '0;
                    endcase
                    fetch_bytes(3'd1, GENERAL_CODE);
                end
                GENERAL_CODE: begin
                    operation <= code;
                    peripheral_move <= 1'b0;
                    if (code == 0) fetch_bytes(3'd1, GENERAL_EXT);
                    else if (code[7:3] == 0) fetch_bytes(code[0] ? 3'd2 : 3'd1, GENERAL_LITERAL);
                    else if (code[7:3] == 5'h12 || code[7:3] == 5'h13 || code == 8'h13)
                        state <= GENERAL_ALU;
                    else if (mode == MEMORY) begin
                        if (word_op && operand_address[0]) take_vector(6'd8, 1'b0, 3'd0);
                        else read_bus(operand_address, word_op ? 3'd2 : 3'd1, GENERAL_MEMORY);
                    end else state <= GENERAL_ALU;
                end
                GENERAL_EXT: begin
                    index = code[2:0];
                    state <= FETCH;
                    case (code[7:3])
                        5'h10, 5'h12: if (mode == MEMORY && !word_op) begin
                            operation <= code;
                            peripheral_move <= 1'b1;
                            if (code[4]) write_operand(r[index]);
                            else read_bus(operand_address, 3'd1, GENERAL_MEMORY);
                        end else bad_instruction();
                        5'h14, 5'h16: if (mode == REGISTER && !word_op) begin
                            lhs = r[index];
                            rhs = r[prefix[2:0]];
                            decimal_low = $signed({2'b0, lhs[3:0]});
                            decimal_high = $signed({2'b0, lhs[7:4]});
                            if (code[4]) begin
                                decimal_low = decimal_low - $signed({2'b0, rhs[3:0]}) - $signed({5'b0, sr[0]});
                                decimal_high = decimal_high - $signed({2'b0, rhs[7:4]}) - $signed({5'b0, decimal_low[5]});
                                if (decimal_low[5]) decimal_low = decimal_low + 6'sd10;
                                carry = decimal_high[5];
                                if (carry) decimal_high = decimal_high + 6'sd10;
                            end else begin
                                decimal_low = decimal_low + $signed({2'b0, rhs[3:0]}) + $signed({5'b0, sr[0]});
                                decimal_high = decimal_high + $signed({2'b0, rhs[7:4]}) + $signed({5'b0, decimal_low > 9});
                                if (decimal_low > 9) decimal_low = decimal_low - 6'sd10;
                                carry = decimal_high > 9;
                                if (carry) decimal_high = decimal_high - 6'sd10;
                            end
                            value = {8'b0, decimal_high[3:0], decimal_low[3:0]};
                            set_register(index, 1'b0, value);
                            sr[2] <= sr[2] && value == 0;
                            sr[0] <= carry;
                        end else bad_instruction();
                        default: bad_instruction();
                    endcase
                end
                GENERAL_LITERAL: begin
                    literal <= operation[0] ? read_value[15:0] : sext8(code);
                    if (operation[2:0] == 6 || operation[2:0] == 7) state <= GENERAL_ALU;
                    else if (mode == MEMORY) begin
                        if (word_op && operand_address[0]) take_vector(6'd8, 1'b0, 3'd0);
                        else read_bus(operand_address, word_op ? 3'd2 : 3'd1, GENERAL_MEMORY);
                    end else state <= GENERAL_ALU;
                end
                GENERAL_MEMORY: begin operand <= read_value[15:0]; state <= GENERAL_ALU; end
                GENERAL_ALU: begin
                    index = operation[2:0];
                    lhs = r[index];
                    rhs = mode == REGISTER ? sized(word_op, r[prefix[2:0]]) : sized(word_op, operand);
                    value = '0;
                    carry = sr[0];
                    flags = sr[3:0];
                    state <= FETCH;
                    case (major)
                        5'h00: begin
                            if (index == 6 || index == 7) begin
                                write_operand(literal);
                                sr[3:0] <= logic_flags(word_op, literal, carry);
                            end else if (index == 4 || index == 5) begin
                                alu = arithmetic(word_op, 1'b1, 1'b0, rhs, literal);
                                sr[3:0] <= alu[19:16];
                            end else bad_instruction();
                        end
                        5'h01: begin
                            value = index[2] ? (index[0] ? 16'hfffe : 16'hffff) : (index[0] ? 16'd2 : 16'd1);
                            alu = arithmetic(word_op, 1'b0, 1'b0, rhs, value);
                            sr[3:0] <= alu[19:16];
                            write_operand(alu[15:0]);
                        end
                        5'h02: begin
                            case (index)
                                0, 1, 2: begin
                                    value = index == 0 ? {r[prefix[2:0]][7:0], r[prefix[2:0]][15:8]} :
                                            index == 1 ? sext8(rhs[7:0]) : {8'b0, rhs[7:0]};
                                    r[prefix[2:0]] <= value;
                                    sr[3:0] <= logic_flags(1'b1, value, index == 0 && carry);
                                end
                                3: begin write_operand(0); sr[3:0] <= 4'b0100; end
                                4: begin
                                    alu = arithmetic(word_op, 1'b1, 1'b0, 0, rhs);
                                    write_operand(alu[15:0]);
                                    sr[3:0] <= alu[19:16];
                                end
                                5: begin write_operand(~rhs); sr[3:0] <= logic_flags(word_op, ~rhs, carry); end
                                6: sr[3:0] <= logic_flags(word_op, rhs, 1'b0);
                                7: begin write_operand(rhs | 16'h0080); sr[3:0] <= logic_flags(1'b0, rhs, 1'b0); end
                            endcase
                        end
                        5'h03: begin
                            flags[0] = index[0] ? rhs[0] : word_op ? rhs[15] : rhs[7];
                            value = index[0] ? rhs >> 1 : rhs << 1;
                            if (index[0]) begin
                                if (word_op) value[15] = index == 1 ? rhs[15] : index == 5 ? flags[0] : index == 7 && carry;
                                else value[7] = index == 1 ? rhs[7] : index == 5 ? flags[0] : index == 7 && carry;
                            end else value[0] = index == 4 ? flags[0] : index == 6 && carry;
                            flags = logic_flags(word_op, value, flags[0]);
                            if (index == 0) flags[1] = flags[3] ^ flags[0];
                            sr[3:0] <= flags;
                            write_operand(value);
                        end
                        5'h04, 5'h06, 5'h0e, 5'h14, 5'h16: begin
                            alu = arithmetic(word_op, major == 5'h06 || major == 5'h0e || major == 5'h16,
                                             major[4] && carry, lhs, rhs);
                            if (major == 5'h14) alu[18] = alu[18] && sr[2];
                            sr[3:0] <= alu[19:16];
                            if (major != 5'h0e) set_register(index, word_op, alu[15:0]);
                        end
                        5'h05, 5'h07: begin
                            value = word_op ? rhs : sext8(rhs[7:0]);
                            r[index] <= major[1] ? lhs - value : lhs + value;
                        end
                        5'h08, 5'h0a, 5'h0c: begin
                            case (major)
                                5'h08: value = lhs | rhs;
                                5'h0a: value = lhs & rhs;
                                default: value = lhs ^ rhs;
                            endcase
                            set_register(index, word_op, value);
                            sr[3:0] <= logic_flags(word_op, value, carry);
                        end
                        5'h09, 5'h0b, 5'h0d, 5'h0f, 5'h18, 5'h19, 5'h1a, 5'h1b, 5'h1c, 5'h1d, 5'h1e, 5'h1f: begin
                            if (mode == IMMEDIATE && !major[4] && major != 5'h0f) begin
                                value = control_read(index, word_op);
                                case (major)
                                    5'h09: value = value | rhs;
                                    5'h0b: value = value & rhs;
                                    default: value = value ^ rhs;
                                endcase
                                control_write(index, word_op, value);
                                if (index >= 2) sr[3:0] <= logic_flags(word_op, value, carry);
                            end else begin
                                bit_index = major[4] ? {major[0], index} : lhs[3:0];
                                sr[2] <= !rhs[bit_index];
                                case (major)
                                    5'h09, 5'h18, 5'h19: begin rhs[bit_index] = 1'b1; write_operand(rhs); end
                                    5'h0b, 5'h1a, 5'h1b: begin rhs[bit_index] = 1'b0; write_operand(rhs); end
                                    5'h0d, 5'h1c, 5'h1d: begin rhs[bit_index] = !rhs[bit_index]; write_operand(rhs); end
                                    default: begin end
                                endcase
                            end
                        end
                        5'h10: begin
                            set_register(index, word_op, rhs);
                            if (!peripheral_move) sr[3:0] <= logic_flags(word_op, rhs, carry);
                        end
                        5'h11: control_write(index, word_op, rhs);
                        5'h12: if (mode == REGISTER) begin
                                   r[index] <= r[prefix[2:0]];
                                   r[prefix[2:0]] <= lhs;
                               end else begin
                                   write_operand(lhs);
                                   sr[3:0] <= logic_flags(word_op, lhs, carry);
                               end
                        5'h13: write_operand(control_read(index, word_op));
                        5'h15: begin
                            product = 32'(sized(word_op, lhs)) * 32'(rhs);
                            if (word_op) begin
                                r[{index[2:1], 1'b0}] <= product[31:16];
                                r[{index[2:1], 1'b1}] <= product[15:0];
                            end else r[index] <= product[15:0];
                            sr[3:0] <= {word_op ? product[31] : product[15], product == 0, 2'b00};
                        end
                        5'h17: if (rhs == 0) begin
                                   sr[3:0] <= 4'b0100;
                                   take_vector(6'd3, 1'b0, 3'd0);
                               end
                               else begin
                                   dividend <= word_op ? {r[{index[2:1], 1'b0}], r[{index[2:1], 1'b1}]} : {16'b0, lhs};
                                   divisor <= rhs;
                                   remainder <= 0;
                                   divide_count <= 32;
                                   state <= DIVIDE;
                               end
                        default: bad_instruction();
                    endcase
                end
                DIVIDE: begin
                    trial = {remainder[15:0], dividend[31]};
                    carry = trial >= {1'b0, divisor};
                    if (carry) trial = trial - {1'b0, divisor};
                    quotient = {dividend[30:0], carry};
                    dividend <= quotient;
                    remainder <= trial;
                    divide_count <= divide_count - 1'b1;
                    if (divide_count == 1) begin
                        index = operation[2:0];
                        if ((word_op && |quotient[31:16]) || (!word_op && |quotient[31:8])) sr[3:0] <= 4'b0010;
                        else begin
                            if (word_op) begin
                                r[{index[2:1], 1'b0}] <= trial[15:0];
                                r[{index[2:1], 1'b1}] <= quotient[15:0];
                            end else r[index] <= {trial[7:0], quotient[7:0]};
                            sr[3:0] <= logic_flags(word_op, quotient[15:0], 1'b0);
                        end
                        state <= FETCH;
                    end
                end
                INDIRECT_JUMP: begin
                    index = code[2:0];
                    casez (code)
                        8'h19: begin literal <= '0; pop(POP_CP); end
                        8'h14, 8'h1c, 8'b111?????: begin
                            operation <= code;
                            fetch_bytes((code[7] ? code[4] : code[3]) ? 3'd2 : 3'd1, INDIRECT_DISP);
                        end
                        8'b11000???: begin
                            cp <= r[{index[2:1], 1'b0}][7:0];
                            pc <= r[{index[2:1], 1'b1}];
                            state <= FETCH;
                        end
                        8'b11001???: begin
                            jump_page <= r[{index[2:1], 1'b0}][7:0];
                            jump_pc <= r[{index[2:1], 1'b1}];
                            far_call <= 1'b1;
                            exception_entry <= 1'b0;
                            state <= PUSH_PC;
                        end
                        8'b11010???: begin pc <= r[index]; state <= FETCH; end
                        8'b11011???: begin
                            jump_pc <= r[index]; far_call <= 1'b0; exception_entry <= 1'b0;
                            state <= PUSH_PC;
                        end
                        default: bad_instruction();
                    endcase
                end
                INDIRECT_DISP: begin
                    value = operation[7] ?
                            r[operation[2:0]] + (operation[4] ? read_value[15:0] : sext8(code)) :
                            operation[3] ? read_value[15:0] : sext8(code);
                    if (!operation[7]) begin literal <= value; pop(POP_CP); end
                    else if (operation[3]) begin
                        jump_pc <= value;
                        far_call <= 1'b0;
                        exception_entry <= 1'b0;
                        state <= PUSH_PC;
                    end else begin pc <= value; state <= FETCH; end
                end
                LINK_FRAME: begin r[6] <= r[7]; r[7] <= r[7] + literal; state <= FETCH; end
                UNLINK_FRAME: begin r[6] <= read_value[15:0]; state <= FETCH; end
                PUSH_PC: push(pc, (exception_entry || far_call) ? PUSH_CP : ENTER);
                PUSH_CP: push({8'b0, cp}, exception_entry ? PUSH_SR : ENTER);
                PUSH_SR: begin
                    push(sr, VECTOR);
                    sr[15] <= 1'b0;
                    if (vector_mask) sr[10:8] <= vector_priority;
                end
                VECTOR: read_bus({16'b0, vector_number, 2'b0}, 3'd4, VECTOR_LOAD);
                VECTOR_LOAD: begin cp <= read_value[23:16]; pc <= read_value[15:0]; state <= FETCH; end
                ENTER: begin
                    if (far_call) cp <= jump_page;
                    pc <= jump_pc;
                    state <= FETCH;
                end
                POP_SR: begin sr <= read_value[15:0] & 16'h870f; literal <= '0; pop(POP_CP); end
                POP_CP: begin cp <= code; pop(RETURN_PC); end
                RETURN_PC: begin
                    pc <= read_value[15:0];
                    r[7] <= r[7] + literal;
                    if (prefix == 8'h0a) inhibit_irq <= 1'b1;
                    state <= FETCH;
                end
                MULTIPLE: begin
                    if (register_list == 0) state <= FETCH;
                    else begin
                        index = 0;
                        if (prefix == 8'h02) begin
                            for (int i = 7; i >= 0; --i)
                                if (register_list[i]) index = 3'(i);
                            pop(MULTIPLE_READ);
                        end else begin
                            for (int i = 0; i < 8; ++i)
                                if (register_list[i]) index = 3'(i);
                            push(index == 7 ? r[7] - 16'd2 : r[index], MULTIPLE);
                        end
                        register_list[index] <= 1'b0;
                        multiple_register <= index;
                    end
                end
                MULTIPLE_READ: begin
                    if (multiple_register != 7) r[multiple_register] <= read_value[15:0];
                    state <= MULTIPLE;
                end
                default: state <= RESET_VECTOR;
            endcase
        end
    end
endmodule
