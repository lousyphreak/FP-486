// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// Mitsubishi MELPS 740 CPU, using the M37409's page-zero stack and 13-bit bus.
// The instruction decoder covers the SC-55 secondary firmware's instruction set.
//
// A bus access takes one enable. The CPU samples the read data with enable and
// works on it in the three clocks that follow, with one 8-bit ALU and one
// address adder. It drives the next access from then until the next enable,
// so enables must be at least five clocks apart.
module sc55_melps740 (
    input  wire        clk, reset, enable,
    output logic       bus_valid, bus_write,
    output logic [12:0] bus_addr,
    output wire [7:0]  bus_wdata,
    input  wire [7:0]  bus_rdata,
    input  wire        irq_valid,
    input  wire [12:0] irq_vector,
    input  wire        stop_release,
    output wire        irq_ack,
    output wire        clock_stopped,
    output wire        stop_wake,
    output logic       illegal,
    output logic [12:0] illegal_pc
);
    typedef enum logic [4:0] {
        FETCH, OPERAND, ABS_HIGH, POINTER_LOW, POINTER_HIGH, READ_DATA,
        WRITE_DATA, BIT_DISPLACE, TRANSFER_ALU, LDM_ADDRESS,
        PUSH_HIGH, PUSH_LOW, PUSH_STATUS, POP_STATUS, POP_LOW, POP_HIGH,
        VECTOR_LOW, VECTOR_HIGH, WAIT_IRQ, STOP_CLOCK, STOPPED
    } state_t;
    typedef enum logic [4:0] {
        INVALID, SIMPLE, LDA, LDX, LDY, STA, STX, STY, AND, ORA, EOR,
        CMP, CPX, CPY, INC, DEC, CHANGE_BIT, BRANCH_BIT, BRANCH, JMP, JSR, LDM
    } operation_t;
    typedef enum logic [3:0] {
        IMPLIED, IMMEDIATE, ZERO, ZERO_X, ZERO_Y, ABSOLUTE, ABS_X, ABS_Y,
        INDIRECT_X, INDIRECT_Y, INDIRECT_ZERO, INDIRECT_ABS, SPECIAL_PAGE
    } address_mode_t;
    typedef struct packed {
        operation_t operation;
        address_mode_t mode;
    } instruction_t;

    state_t state, next_state;
    instruction_t instruction;
    logic [15:0] pc, effective;
    logic [7:0] a, x, y, sp, status, opcode, data_latch;
    // The byte read at the last enable and the one before it. A 16-bit value
    // always arrives in consecutive accesses, low byte first.
    logic [7:0] data, low_byte;
    logic bit_condition, interrupt_entry;
    // One bit for each of the three clocks after enable.
    logic [3:1] step;

    function automatic instruction_t decode(input logic [7:0] code);
        operation_t operation;
        address_mode_t mode;
        if (code[1:0] == 2'b11) begin
            if (code[3]) return {CHANGE_BIT, code[2] ? ZERO : IMPLIED};
            return {BRANCH_BIT, code[2] ? ZERO : IMMEDIATE};
        end
        if (code[1:0] == 2'b01) begin
            case (code[7:5])
                0: operation = ORA;
                1: operation = AND;
                2: operation = EOR;
                4: operation = STA;
                5: operation = LDA;
                6: operation = CMP;
                default: operation = INVALID;
            endcase
            case (code[4:2])
                0: mode = INDIRECT_X;
                1: mode = ZERO;
                2: mode = IMMEDIATE;
                3: mode = ABSOLUTE;
                4: mode = INDIRECT_Y;
                5: mode = ZERO_X;
                6: mode = ABS_Y;
                default: mode = ABS_X;
            endcase
            if (operation == INVALID || (operation == STA && mode == IMMEDIATE)) return {INVALID, IMPLIED};
            return {operation, mode};
        end
        case (code)
            8'h10, 8'h30, 8'h50, 8'h70, 8'h80, 8'h90, 8'hb0, 8'hd0, 8'hf0:
                return {BRANCH, IMMEDIATE};
            8'h02: return {JSR, INDIRECT_ZERO};
            8'h20: return {JSR, ABSOLUTE};
            8'h22: return {JSR, SPECIAL_PAGE};
            8'h4c: return {JMP, ABSOLUTE};
            8'h6c: return {JMP, INDIRECT_ABS};
            8'hb2: return {JMP, INDIRECT_ZERO};
            8'ha0: return {LDY, IMMEDIATE};
            8'ha4: return {LDY, ZERO};
            8'hac: return {LDY, ABSOLUTE};
            8'hb4: return {LDY, ZERO_X};
            8'hbc: return {LDY, ABS_X};
            8'ha2: return {LDX, IMMEDIATE};
            8'ha6: return {LDX, ZERO};
            8'hae: return {LDX, ABSOLUTE};
            8'hb6: return {LDX, ZERO_Y};
            8'hbe: return {LDX, ABS_Y};
            8'h84: return {STY, ZERO};
            8'h8c: return {STY, ABSOLUTE};
            8'h94: return {STY, ZERO_X};
            8'h86: return {STX, ZERO};
            8'h8e: return {STX, ABSOLUTE};
            8'h96: return {STX, ZERO_Y};
            8'hc0: return {CPY, IMMEDIATE};
            8'hc4: return {CPY, ZERO};
            8'hcc: return {CPY, ABSOLUTE};
            8'he0: return {CPX, IMMEDIATE};
            8'he4: return {CPX, ZERO};
            8'hec: return {CPX, ABSOLUTE};
            8'hc6: return {DEC, ZERO};
            8'hce: return {DEC, ABSOLUTE};
            8'hd6: return {DEC, ZERO_X};
            8'hde: return {DEC, ABS_X};
            8'he6: return {INC, ZERO};
            8'hee: return {INC, ABSOLUTE};
            8'hf6: return {INC, ZERO_X};
            8'hfe: return {INC, ABS_X};
            8'h3c: return {LDM, IMMEDIATE};
            8'h08, 8'h12, 8'h18, 8'h1a, 8'h28, 8'h32, 8'h38, 8'h3a,
            8'h40, 8'h42, 8'h48, 8'h58, 8'h60, 8'h68, 8'h78, 8'h88, 8'h8a,
            8'h98, 8'h9a, 8'haa, 8'ha8, 8'hb8, 8'hba, 8'hc2, 8'hc8, 8'hca,
            8'hd8, 8'he8, 8'hea, 8'hf8: return {SIMPLE, IMPLIED};
            default: return {INVALID, IMPLIED};
        endcase
    endfunction

    assign clock_stopped = state == STOP_CLOCK;
    // After STP, an acceptable interrupt restarts the oscillator. The CPU clock
    // resumes once the peripheral timer reports the oscillator settling time.
    assign stop_wake = clock_stopped && irq_valid && !status[2];
    wire take_irq = irq_valid && !status[2] &&
                    (state == FETCH || state == WAIT_IRQ || (clock_stopped && stop_release));
    assign irq_ack = enable && take_irq;

    // Bus.
    assign bus_wdata = data_latch;
    always_comb begin
        bus_valid = enable;
        bus_write = 1'b0;
        bus_addr = pc[12:0];
        case (state)
            READ_DATA, POINTER_LOW, POINTER_HIGH, TRANSFER_ALU, VECTOR_LOW, VECTOR_HIGH: bus_addr = effective[12:0];
            WRITE_DATA: begin bus_addr = effective[12:0]; bus_write = 1'b1; end
            PUSH_HIGH, PUSH_LOW, PUSH_STATUS: begin bus_addr = {5'b0, sp}; bus_write = 1'b1; end
            POP_STATUS, POP_LOW, POP_HIGH: bus_addr = {5'b0, sp};
            FETCH: bus_valid = enable && !take_irq;
            OPERAND: bus_valid = enable && instruction.mode != IMPLIED;
            WAIT_IRQ, STOP_CLOCK, STOPPED: bus_valid = 1'b0;
            default: begin end
        endcase
    end

    // What the completed access does. interrupt_entry is set at the enable
    // that accepts an interrupt.
    wire implied = state == OPERAND && instruction.mode == IMPLIED;
    wire simple = implied && instruction.operation == SIMPLE;
    wire immediate = state == OPERAND && instruction.mode == IMMEDIATE;
    wire use_operand = state == READ_DATA || (immediate && !(instruction.operation inside {BRANCH, LDM}));
    wire is_logic = instruction.operation inside {AND, ORA, EOR};
    wire transfer = use_operand && status[5] && (is_logic || instruction.operation == LDA);
    logic arrived;                      // the operand address is complete
    always_comb begin
        case (state)
            OPERAND: arrived = instruction.mode inside {ZERO, ZERO_X, ZERO_Y, SPECIAL_PAGE};
            ABS_HIGH: arrived = instruction.mode != INDIRECT_ABS;
            POINTER_HIGH: arrived = 1'b1;
            default: arrived = 1'b0;
        endcase
    end
    wire is_push = state inside {PUSH_HIGH, PUSH_LOW, PUSH_STATUS};
    wire simple_push = simple && opcode inside {8'h08, 8'h48};

    always_comb begin
        next_state = FETCH;
        case (state)
            FETCH: next_state = interrupt_entry ? PUSH_HIGH : OPERAND;
            WAIT_IRQ, STOP_CLOCK: next_state = interrupt_entry ? PUSH_HIGH : state;
            OPERAND, READ_DATA: begin
                if (use_operand) begin
                    case (instruction.operation)
                        LDA: if (status[5]) next_state = WRITE_DATA;
                        AND, ORA, EOR: if (status[5]) next_state = TRANSFER_ALU;
                        INC, DEC, CHANGE_BIT: next_state = WRITE_DATA;
                        BRANCH_BIT: if (state == READ_DATA) next_state = BIT_DISPLACE;
                        default: begin end
                    endcase
                end else case (instruction.mode)
                    IMPLIED: begin
                        if (instruction.operation == INVALID) next_state = STOPPED;
                        else if (simple) case (opcode)
                            8'h08, 8'h48: next_state = WRITE_DATA;
                            8'h28, 8'h40: next_state = POP_STATUS;
                            8'h42: next_state = STOP_CLOCK;
                            8'h60, 8'h68: next_state = POP_LOW;
                            8'hc2: next_state = WAIT_IRQ;
                            default: begin end
                        endcase
                    end
                    IMMEDIATE: if (instruction.operation == LDM) next_state = LDM_ADDRESS;
                    INDIRECT_X, INDIRECT_Y, INDIRECT_ZERO: next_state = POINTER_LOW;
                    default: next_state = ABS_HIGH;
                endcase
            end
            ABS_HIGH: next_state = POINTER_LOW;
            POINTER_LOW: next_state = POINTER_HIGH;
            LDM_ADDRESS, TRANSFER_ALU: next_state = WRITE_DATA;
            PUSH_HIGH: next_state = PUSH_LOW;
            PUSH_LOW: if (interrupt_entry) next_state = PUSH_STATUS;
            PUSH_STATUS: next_state = VECTOR_LOW;
            POP_STATUS: if (opcode[6]) next_state = POP_LOW;
            POP_LOW: if (!opcode[3]) next_state = POP_HIGH;
            VECTOR_LOW: next_state = VECTOR_HIGH;
            STOPPED: next_state = STOPPED;
            default: begin end
        endcase
        if (arrived) case (instruction.operation)
            JMP: next_state = FETCH;
            JSR: next_state = PUSH_HIGH;
            STA, STX, STY: next_state = WRITE_DATA;
            default: next_state = READ_DATA;
        endcase
    end

    // ALU. Step 1 registers the operands and step 2 the result.
    typedef enum logic [2:0] {FROM_A, FROM_X, FROM_Y, FROM_SP, FROM_DATA, FROM_PCH, FROM_PCL, FROM_STATUS} source_t;
    typedef enum logic [1:0] {ADD, LOGIC_AND, LOGIC_OR, LOGIC_XOR} function_t;
    typedef enum logic [1:0] {ZEROS, LATCH, MEMORY, MASK} right_t;
    source_t source;
    function_t alu_function;
    right_t right_source;
    logic invert, carry_in;
    logic write_a, write_x, write_y, write_sp, write_latch, write_nz;
    always_comb begin
        source = FROM_DATA;
        alu_function = LOGIC_OR;
        right_source = ZEROS;
        {invert, carry_in} = 2'b00;
        {write_a, write_x, write_y, write_sp, write_latch, write_nz} = '0;
        if (use_operand || (implied && instruction.operation == CHANGE_BIT)) begin
            write_nz = 1'b1;
            case (instruction.operation)
                LDA: {write_a, write_latch} = {!status[5], status[5]};
                LDX: write_x = 1'b1;
                LDY: write_y = 1'b1;
                AND, ORA, EOR: begin
                    if (status[5]) {write_latch, write_nz} = 2'b10;
                    else begin source = FROM_A; right_source = MEMORY; write_a = 1'b1; end
                end
                CMP, CPX, CPY: begin
                    source = instruction.operation == CMP ? FROM_A : instruction.operation == CPX ? FROM_X : FROM_Y;
                    alu_function = ADD;
                    right_source = MEMORY;
                    {invert, carry_in} = 2'b11;
                end
                INC, DEC: begin
                    alu_function = ADD;
                    {invert, carry_in} = instruction.operation == INC ? 2'b01 : 2'b10;
                    write_latch = 1'b1;
                end
                CHANGE_BIT: begin
                    right_source = MASK;
                    if (opcode[4]) begin alu_function = LOGIC_AND; invert = 1'b1; end
                    write_nz = 1'b0;
                    if (implied) begin source = FROM_A; write_a = 1'b1; end
                    else write_latch = 1'b1;
                end
                default: begin          // BRANCH_BIT tests the bit in the result
                    if (immediate) source = FROM_A;
                    alu_function = LOGIC_AND;
                    right_source = MASK;
                    write_nz = 1'b0;
                end
            endcase
            if (is_logic && !status[5])
                alu_function = instruction.operation == AND ? LOGIC_AND : instruction.operation == ORA ? LOGIC_OR : LOGIC_XOR;
        end else if (simple) begin
            case (opcode)
                8'h08: begin source = FROM_STATUS; write_latch = 1'b1; end
                8'h48: begin source = FROM_A; write_latch = 1'b1; end
                8'h1a, 8'h3a, 8'h88, 8'hc8, 8'hca, 8'he8: begin
                    write_nz = 1'b1;
                    alu_function = ADD;
                    if (!opcode[6]) begin
                        if (opcode[7]) begin source = FROM_Y; write_y = 1'b1; end
                        else begin source = FROM_A; write_a = 1'b1; end
                    end else if (opcode[5] || opcode[1]) begin source = FROM_X; write_x = 1'b1; end
                    else begin source = FROM_Y; write_y = 1'b1; end
                    {invert, carry_in} = opcode inside {8'h1a, 8'h88, 8'hca} ? 2'b10 : 2'b01;
                end
                8'h8a: begin source = FROM_X; {write_a, write_nz} = 2'b11; end
                8'h98: begin source = FROM_Y; {write_a, write_nz} = 2'b11; end
                8'h9a: begin source = FROM_X; write_sp = 1'b1; end
                8'hba: begin source = FROM_SP; {write_x, write_nz} = 2'b11; end
                8'ha8: begin source = FROM_A; {write_y, write_nz} = 2'b11; end
                8'haa: begin source = FROM_A; {write_x, write_nz} = 2'b11; end
                default: begin end
            endcase
        end else if (state == TRANSFER_ALU) begin
            right_source = LATCH;
            alu_function = instruction.operation == AND ? LOGIC_AND : instruction.operation == ORA ? LOGIC_OR : LOGIC_XOR;
            {write_latch, write_nz} = 2'b11;
        end else if (state == POP_LOW) {write_a, write_nz} = {2{opcode[3]}};
        else if (immediate) write_latch = 1'b1;     // LDM
        else if (next_state == PUSH_HIGH) begin source = FROM_PCH; write_latch = 1'b1; end
        else if (state == PUSH_HIGH) begin source = FROM_PCL; write_latch = 1'b1; end
        else if (state == PUSH_LOW) begin source = FROM_STATUS; write_latch = 1'b1; end
        else if (arrived) begin
            source = instruction.operation == STA ? FROM_A : instruction.operation == STX ? FROM_X : FROM_Y;
            write_latch = 1'b1;
        end
    end

    logic [7:0] left, right, result;
    logic [1:0] alu_select;
    logic alu_carry, carry_out;
    wire [7:0] operand_b = alu_select == LOGIC_AND ? left & right : alu_select == LOGIC_OR ? left | right : left ^ right;
    wire [8:0] sum = {1'b0, alu_select == ADD ? left : 8'h00} + {1'b0, alu_select == ADD ? right : operand_b} + 9'(alu_carry);
    always_ff @(posedge clk) begin
        case (source)
            FROM_A: left <= a;
            FROM_X: left <= x;
            FROM_Y: left <= y;
            FROM_SP: left <= sp;
            FROM_DATA: left <= data;
            FROM_PCH: left <= pc[15:8];
            FROM_PCL: left <= pc[7:0];
            FROM_STATUS: left <= {status[7:5], simple, status[3:0]};
        endcase
        case (right_source)
            ZEROS: right <= {8{invert}};
            LATCH: right <= data_latch;
            MEMORY: right <= data ^ {8{invert}};
            MASK: right <= (8'b1 << opcode[7:5]) ^ {8{invert}};
        endcase
        alu_select <= alu_function;
        alu_carry <= carry_in;
        {carry_out, result} <= sum;
    end
    wire result_zero = result == 0;

    // Address adder. Step 1 advances the PC past the byte just read, step 2
    // forms the address of a later access, step 3 adds a displacement. The
    // return address of a call is that of the last instruction byte, so a call
    // leaves the PC there.
    logic taken;
    always_comb begin
        case (opcode[7:6])
            0: taken = status[7] == opcode[5];
            1: taken = status[6] == opcode[5];
            2: taken = opcode[5:4] == 0 || status[0] == opcode[5];
            3: taken = status[1] == opcode[5];
        endcase
        if (state == BIT_DISPLACE) taken = bit_condition;
        else if (instruction.operation == BRANCH_BIT) taken = result_zero == opcode[4];
    end
    wire branch = state == BIT_DISPLACE || (immediate && instruction.operation inside {BRANCH, BRANCH_BIT});
    logic advance;
    always_comb begin
        case (state)
            FETCH: advance = !interrupt_entry;
            OPERAND: advance = instruction.mode != IMPLIED && !(instruction.operation == JSR && instruction.mode != ABSOLUTE);
            ABS_HIGH: advance = instruction.operation != JSR;
            LDM_ADDRESS, BIT_DISPLACE: advance = 1'b1;
            default: advance = 1'b0;
        endcase
    end
    wire load_pc = (arrived && instruction.operation == JMP) || (state == PUSH_LOW && !interrupt_entry) ||
                   state == POP_HIGH || state == VECTOR_HIGH;
    wire to_index = transfer || simple_push;    // the next address is X or SP
    wire next_byte = state == POINTER_LOW || state == VECTOR_LOW;
    wire load_effective = (state == OPERAND && !implied && !immediate) || to_index || next_byte ||
                          state inside {ABS_HIGH, POINTER_HIGH, LDM_ADDRESS, POP_HIGH, VECTOR_HIGH};
    logic [15:0] base, offset;
    wire [15:0] address_sum = base + offset;
    always_comb begin
        base = pc;
        offset = step[1] ? 16'd1 : {{8{data[7]}}, data};
        if (step[2]) begin
            if (to_index) base = 16'h0000;
            else if (next_byte) base = effective;
            else if (state inside {OPERAND, LDM_ADDRESS}) base = {{8{instruction.mode == SPECIAL_PAGE}}, data};
            else base = {data, low_byte};
            offset = 16'h0000;
            if (next_byte) offset[0] = 1'b1;
            else if (state == POP_HIGH) offset[0] = opcode[5];
            else if (simple_push) offset[7:0] = sp;
            else if (transfer) offset[7:0] = x;
            else if (state == OPERAND ? instruction.mode inside {ZERO_X, INDIRECT_X} :
                     state == ABS_HIGH && instruction.mode == ABS_X) offset[7:0] = x;
            else if (state == OPERAND ? instruction.mode == ZERO_Y :
                     state == ABS_HIGH ? instruction.mode == ABS_Y :
                     state == POINTER_HIGH && instruction.mode == INDIRECT_Y) offset[7:0] = y;
        end
    end
    // Zero-page addresses wrap within the page.
    wire zero_page = (state == OPERAND && instruction.mode != SPECIAL_PAGE) || state == LDM_ADDRESS || to_index ||
                     (state == POINTER_LOW && instruction.mode != INDIRECT_ABS);

    wire pop_next = next_state inside {POP_STATUS, POP_LOW, POP_HIGH};
    always_ff @(posedge clk) begin
        step <= reset ? 3'b000 : {step[2:1], enable};
        if (enable) begin
            data <= bus_rdata;
            low_byte <= data;
        end
        if (reset) begin
            state <= VECTOR_LOW;
            instruction <= {INVALID, IMPLIED};
            effective <= 16'h1ffe;
            status <= 8'h04;
            {pc, a, x, y, sp, opcode, data_latch} <= '0;
            {bit_condition, interrupt_entry, illegal, illegal_pc} <= '0;
        end else begin
            if (enable) begin
                if (take_irq) begin
                    interrupt_entry <= 1'b1;
                    effective <= {3'b000, irq_vector};
                end else if (state == FETCH) begin
                    opcode <= bus_rdata;
                    illegal_pc <= pc[12:0];     // valid once illegal is set
                end
            end
            if (step[2] && load_effective) effective <= {zero_page ? 8'h00 : address_sum[15:8], address_sum[7:0]};
            if (step[3] && load_pc) pc <= effective;
            else if ((step[1] && advance) || (step[3] && branch && taken)) pc <= address_sum;
            if (step[3]) begin
                state <= next_state;
                if (state == FETCH) instruction <= decode(opcode);
                if (write_a) a <= result;
                if (write_x) x <= result;
                if (write_y) y <= result;
                if (write_latch) data_latch <= result;
                if (write_sp) sp <= result;
                else if (is_push || simple_push) sp <= sp - 1'b1;
                else if (pop_next) sp <= sp + 1'b1;
                if (write_nz) {status[7], status[1]} <= {result[7], result_zero};
                if (use_operand) begin
                    if (instruction.operation inside {CMP, CPX, CPY}) status[0] <= carry_out;
                    bit_condition <= result_zero == opcode[4];
                end
                if (simple) case (opcode)
                    8'h12, 8'h32: status[5] <= opcode[5];
                    8'h18, 8'h38: status[0] <= opcode[5];
                    8'h58, 8'h78: status[2] <= opcode[5];
                    8'hd8, 8'hf8: status[3] <= opcode[5];
                    8'hb8: status[6] <= 1'b0;
                    default: begin end
                endcase
                if (state == POP_STATUS) status <= data;
                if (state == PUSH_STATUS) begin
                    status[2] <= 1'b1;
                    interrupt_entry <= 1'b0;
                end
                if (implied && instruction.operation == INVALID) illegal <= 1'b1;
            end
        end
    end
endmodule
