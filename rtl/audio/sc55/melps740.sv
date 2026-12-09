// Mitsubishi MELPS 740 CPU, using the M37409's page-zero stack and 13-bit bus.
// The instruction decoder covers the SC-55 secondary firmware's instruction set.
module sc55_melps740 (
    input  wire        clk, reset, enable,
    output logic       bus_valid, bus_write,
    output logic [12:0] bus_addr,
    output logic [7:0] bus_wdata,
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

    state_t state;
    instruction_t instruction;
    logic [15:0] pc, effective, stacked_pc;
    logic [7:0] a, x, y, sp, status, opcode, low_byte, data_latch;
    logic [12:0] vector_address;
    logic bit_condition, interrupt_entry;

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

    always_comb begin
        bus_addr = pc[12:0];
        bus_valid = enable;
        bus_write = 1'b0;
        bus_wdata = data_latch;
        case (state)
            READ_DATA, POINTER_LOW: bus_addr = effective[12:0];
            POINTER_HIGH: begin
                bus_addr = effective[12:0] + 1'b1;
                if (instruction.mode != INDIRECT_ABS) bus_addr[12:8] = 0;
            end
            WRITE_DATA: begin
                bus_addr = effective[12:0];
                bus_write = 1'b1;
            end
            TRANSFER_ALU: bus_addr = {5'b0, x};
            PUSH_HIGH, PUSH_LOW, PUSH_STATUS: begin
                bus_addr = {5'b0, sp};
                bus_write = 1'b1;
                case (state)
                    PUSH_HIGH: bus_wdata = stacked_pc[15:8];
                    PUSH_LOW: bus_wdata = stacked_pc[7:0];
                    default: bus_wdata = status & 8'hef;
                endcase
            end
            POP_STATUS, POP_LOW, POP_HIGH: bus_addr = {5'b0, 8'(sp + 1'b1)};
            VECTOR_LOW: bus_addr = vector_address;
            VECTOR_HIGH: bus_addr = vector_address + 1'b1;
            FETCH: bus_valid = enable && !take_irq;
            OPERAND: bus_valid = enable && instruction.mode != IMPLIED;
            WAIT_IRQ, STOP_CLOCK, STOPPED: bus_valid = 1'b0;
            default: begin end
        endcase
    end

    task automatic set_nz(input logic [7:0] result);
        status[7] <= result[7];
        status[1] <= result == 0;
    endtask

    task automatic access_address(input logic [15:0] address);
        effective <= address;
        case (instruction.operation)
            JMP: begin pc <= address; state <= FETCH; end
            JSR: state <= PUSH_HIGH;
            STA, STX, STY: begin
                case (instruction.operation)
                    STA: data_latch <= a;
                    STX: data_latch <= x;
                    default: data_latch <= y;
                endcase
                state <= WRITE_DATA;
            end
            default: state <= READ_DATA;
        endcase
    endtask

    function automatic logic [7:0] logic_result(input logic [7:0] left, right);
        case (instruction.operation)
            ORA: return left | right;
            AND: return left & right;
            default: return left ^ right;
        endcase
    endfunction

    task automatic use_operand(input logic [7:0] operand);
        logic [7:0] left, result;
        logic [7:0] mask;
        mask = 8'b1 << opcode[7:5];
        state <= FETCH;
        case (instruction.operation)
            LDA: begin
                set_nz(operand);
                if (status[5]) begin
                    effective <= {8'b0, x};
                    data_latch <= operand;
                    state <= WRITE_DATA;
                end else a <= operand;
            end
            LDX: begin x <= operand; set_nz(operand); end
            LDY: begin y <= operand; set_nz(operand); end
            AND, ORA, EOR: begin
                if (status[5]) begin
                    data_latch <= operand;
                    state <= TRANSFER_ALU;
                end else begin
                    result = logic_result(a, operand);
                    a <= result;
                    set_nz(result);
                end
            end
            CMP, CPX, CPY: begin
                case (instruction.operation)
                    CMP: left = a;
                    CPX: left = x;
                    default: left = y;
                endcase
                status[0] <= left >= operand;
                set_nz(left - operand);
            end
            INC, DEC: begin
                result = instruction.operation == INC ? operand + 1'b1 : operand - 1'b1;
                set_nz(result);
                data_latch <= result;
                state <= WRITE_DATA;
            end
            CHANGE_BIT: begin
                data_latch <= opcode[4] ? operand & ~mask : operand | mask;
                state <= WRITE_DATA;
            end
            BRANCH_BIT: begin
                bit_condition <= operand[opcode[7:5]] != opcode[4];
                state <= BIT_DISPLACE;
            end
            default: begin end
        endcase
    endtask

    function automatic logic branch_taken;
        case (opcode)
            8'h10: return !status[7];
            8'h30: return status[7];
            8'h50: return !status[6];
            8'h70: return status[6];
            8'h80: return 1'b1;
            8'h90: return !status[0];
            8'hb0: return status[0];
            8'hd0: return !status[1];
            default: return status[1];
        endcase
    endfunction

    always_ff @(posedge clk) begin : core
        automatic logic [15:0] address;
        if (reset) begin
            state <= VECTOR_LOW;
            instruction <= {INVALID, IMPLIED};
            vector_address <= 13'h1ffe;
            status <= 8'h04;
            {pc, effective, stacked_pc, a, x, y, sp, opcode, low_byte, data_latch} <= '0;
            {bit_condition, interrupt_entry, illegal, illegal_pc} <= '0;
        end else if (enable) begin
            case (state)
                FETCH, WAIT_IRQ, STOP_CLOCK: begin
                    if (take_irq) begin
                        stacked_pc <= pc;
                        interrupt_entry <= 1'b1;
                        vector_address <= irq_vector;
                        state <= PUSH_HIGH;
                    end else if (state == FETCH) begin
                        instruction <= decode(bus_rdata);
                        opcode <= bus_rdata;
                        pc <= pc + 1'b1;
                        state <= OPERAND;
                    end
                end
                OPERAND: begin
                    if (instruction.mode != IMPLIED) begin
                        stacked_pc <= pc;
                        pc <= pc + 1'b1;
                    end
                    case (instruction.mode)
                        IMPLIED: begin
                            state <= FETCH;
                            if (instruction.operation == INVALID) begin
                                illegal <= 1'b1;
                                illegal_pc <= 13'(pc - 1'b1);
                                state <= STOPPED;
                            end else if (instruction.operation == CHANGE_BIT) begin
                                a[opcode[7:5]] <= !opcode[4];
                            end else case (opcode)
                                8'h08, 8'h48: begin
                                    effective <= {8'b0, sp};
                                    data_latch <= opcode[6] ? a : status | 8'h10;
                                    sp <= sp - 1'b1;
                                    state <= WRITE_DATA;
                                end
                                8'h12: status[5] <= 1'b0;
                                8'h18: status[0] <= 1'b0;
                                8'h1a: begin a <= a - 1'b1; set_nz(a - 1'b1); end
                                8'h28, 8'h40: state <= POP_STATUS;
                                8'h32: status[5] <= 1'b1;
                                8'h38: status[0] <= 1'b1;
                                8'h3a: begin a <= a + 1'b1; set_nz(a + 1'b1); end
                                8'h42: state <= STOP_CLOCK;
                                8'h58: status[2] <= 1'b0;
                                8'h60, 8'h68: state <= POP_LOW;
                                8'h78: status[2] <= 1'b1;
                                8'h88: begin y <= y - 1'b1; set_nz(y - 1'b1); end
                                8'h8a: begin a <= x; set_nz(x); end
                                8'h98: begin a <= y; set_nz(y); end
                                8'h9a: sp <= x;
                                8'hb8: status[6] <= 1'b0;
                                8'hba: begin x <= sp; set_nz(sp); end
                                8'ha8: begin y <= a; set_nz(a); end
                                8'haa: begin x <= a; set_nz(a); end
                                8'hc2: state <= WAIT_IRQ;
                                8'hc8: begin y <= y + 1'b1; set_nz(y + 1'b1); end
                                8'hca: begin x <= x - 1'b1; set_nz(x - 1'b1); end
                                8'hd8: status[3] <= 1'b0;
                                8'he8: begin x <= x + 1'b1; set_nz(x + 1'b1); end
                                8'hf8: status[3] <= 1'b1;
                                default: begin end
                            endcase
                        end
                        IMMEDIATE: begin
                            case (instruction.operation)
                                BRANCH, BRANCH_BIT: begin
                                    if (instruction.operation == BRANCH ? branch_taken() :
                                        a[opcode[7:5]] != opcode[4])
                                        pc <= pc + 1'b1 + 16'($signed(bus_rdata));
                                    state <= FETCH;
                                end
                                LDM: begin data_latch <= bus_rdata; state <= LDM_ADDRESS; end
                                default: use_operand(bus_rdata);
                            endcase
                        end
                        SPECIAL_PAGE: access_address({8'hff, bus_rdata});
                        ZERO: access_address({8'b0, bus_rdata});
                        ZERO_X: access_address({8'b0, 8'(bus_rdata + x)});
                        ZERO_Y: access_address({8'b0, 8'(bus_rdata + y)});
                        INDIRECT_X, INDIRECT_Y, INDIRECT_ZERO: begin
                            effective <= {8'b0, 8'(bus_rdata + (instruction.mode == INDIRECT_X ? x : 8'd0))};
                            state <= POINTER_LOW;
                        end
                        default: begin low_byte <= bus_rdata; state <= ABS_HIGH; end
                    endcase
                end
                ABS_HIGH: begin
                    pc <= pc + 1'b1;
                    stacked_pc <= pc;
                    address = {bus_rdata, low_byte};
                    case (instruction.mode)
                        INDIRECT_ABS: begin effective <= address; state <= POINTER_LOW; end
                        ABS_X: access_address(address + 16'(x));
                        ABS_Y: access_address(address + 16'(y));
                        default: access_address(address);
                    endcase
                end
                POINTER_LOW: begin low_byte <= bus_rdata; state <= POINTER_HIGH; end
                POINTER_HIGH: begin
                    address = {bus_rdata, low_byte};
                    access_address(address + (instruction.mode == INDIRECT_Y ? 16'(y) : 16'd0));
                end
                READ_DATA: use_operand(bus_rdata);
                WRITE_DATA: state <= FETCH;
                LDM_ADDRESS: begin
                    pc <= pc + 1'b1;
                    effective <= {8'b0, bus_rdata};
                    state <= WRITE_DATA;
                end
                BIT_DISPLACE: begin
                    pc <= pc + 1'b1 + (bit_condition ? 16'($signed(bus_rdata)) : 16'd0);
                    state <= FETCH;
                end
                TRANSFER_ALU: begin
                    effective <= {8'b0, x};
                    data_latch <= logic_result(bus_rdata, data_latch);
                    set_nz(logic_result(bus_rdata, data_latch));
                    state <= WRITE_DATA;
                end
                PUSH_HIGH: begin sp <= sp - 1'b1; state <= PUSH_LOW; end
                PUSH_LOW: begin
                    sp <= sp - 1'b1;
                    if (interrupt_entry) state <= PUSH_STATUS;
                    else begin pc <= effective; state <= FETCH; end
                end
                PUSH_STATUS: begin
                    sp <= sp - 1'b1;
                    status[2] <= 1'b1;
                    interrupt_entry <= 1'b0;
                    state <= VECTOR_LOW;
                end
                POP_STATUS: begin
                    status <= bus_rdata;
                    sp <= sp + 1'b1;
                    state <= opcode == 8'h40 ? POP_LOW : FETCH;
                end
                POP_LOW: begin
                    sp <= sp + 1'b1;
                    if (opcode == 8'h68) begin
                        a <= bus_rdata;
                        set_nz(bus_rdata);
                        state <= FETCH;
                    end else begin
                        low_byte <= bus_rdata;
                        state <= POP_HIGH;
                    end
                end
                POP_HIGH: begin
                    sp <= sp + 1'b1;
                    pc <= {bus_rdata, low_byte} + (opcode == 8'h60 ? 16'd1 : 16'd0);
                    state <= FETCH;
                end
                VECTOR_LOW: begin low_byte <= bus_rdata; state <= VECTOR_HIGH; end
                VECTOR_HIGH: begin pc <= {bus_rdata, low_byte}; state <= FETCH; end
                default: begin end
            endcase
        end
    end
endmodule
