// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// The H8/532 timers, interrupt controller, SCI and ADC. Register offsets are
// relative to FF80. The board supplies the external GP and gate-array IRQs.
// Mk I clocks the external timer inputs at phi/4. Mk II and ST clock TMCI
// from a 74HC74 dividing phi by two (IC23A in the Mk II service notes).
//
// The CPU selects a register only in the first clock after a phi edge. The
// three free-running timers share one incrementer and comparator pair, which
// prepares their next counts in the three clocks after that and raises their
// flags at the next phi. phi must be at least five clocks apart. Reset
// initializes the register memory, and clear_address must take every value
// while it lasts.
module sc55_h8_peripherals (
    input  wire        clk, reset, phi, gp4,
    input  wire [6:0]  clear_address,
    input  wire        select, write,
    input  wire [6:0]  address,
    input  wire [7:0]  wdata,
    output logic [7:0] rdata,
    input  wire        gp_irq, gate_irq,
    output logic [5:0] irq_vector,
    output logic [2:0] irq_level,
    output logic       ram_enable,
    input  wire [7:0]  p9_input,
    input  wire [9:0]  analog_7,
    input  wire        sci_rx_valid,
    input  wire [7:0]  sci_rx_data
);
    localparam logic [6:0] SCI_SMR = 7'h58, SCI_BRR = 7'h59, SCI_SCR = 7'h5a, SCI_TDR = 7'h5b,
                           SCI_SSR = 7'h5c, SCI_RDR = 7'h5d, ADCSR = 7'h68, RAMCR = 7'h79;

    // Every register reads back from this memory unless rdata below replaces
    // it. The bits that control hardware are also kept in flip-flops.
    (* ram_style = "distributed" *) logic [7:0] registers [0:127];
    wire [6:0] register_address = reset ? clear_address : address;
    wire [7:0] register_value = registers[address];
    logic [7:0] initial_value;
    always_comb begin
        case (clear_address)
            SCI_SMR: initial_value = 8'h04;
            7'h52, 7'h53, SCI_BRR, SCI_TDR: initial_value = 8'hff;
            SCI_SCR: initial_value = 8'h0c;
            RAMCR: initial_value = 8'h80;
            default: initial_value = 8'h00;
        endcase
    end
    wire write_register = select && write;
    always_ff @(posedge clk)
        if (reset || write_register) registers[register_address] <= reset ? initial_value : wdata;

    logic [2:0] level [0:7];            // priority registers FF70-FF73
    logic [1:0] irq_enable;             // P1CR IRQ1E, IRQ0E
    logic [1:0] sci_clock;
    logic [7:0] sci_bit_rate, sci_control, p9_direction, adc_control;
    always_ff @(posedge clk) begin
        if (reset) begin
            for (int index = 0; index < 8; ++index) level[index] <= '0;
            irq_enable <= '0;
            sci_clock <= '0;
            sci_bit_rate <= 8'hff;
            sci_control <= 8'h0c;
            p9_direction <= '0;
            ram_enable <= 1'b1;
        end else if (write_register) begin
            if (address[6:2] == 5'h1c) {level[{address[1:0], 1'b0}], level[{address[1:0], 1'b1}]} <= {wdata[6:4], wdata[2:0]};
            case (address)
                SCI_SMR: sci_clock <= wdata[1:0];
                SCI_BRR: sci_bit_rate <= wdata;
                SCI_SCR: sci_control <= wdata;
                RAMCR: ram_enable <= wdata[7];
                7'h7c: irq_enable <= wdata[6:5];
                7'h7e: p9_direction <= wdata;
                default: begin end
            endcase
        end
    end

    logic [9:0] prescale;
    logic [7:0] frt_control [0:2];
    logic [6:0] frt_status [0:2];
    logic [6:4] frt_seen [0:2], frt_raise [0:2];
    logic [7:0] frt_latch;
    logic [7:0] tcr, tcsr, t_seen, t_count, t_a, t_b;
    logic [7:0] sci_status, sci_seen, rdr;
    // A transmitted byte takes tx_count periods of 64, 256, 1024 or 4096 phi.
    logic [10:0] tx_count;
    logic [11:0] tx_prescale;
    logic [1:0] tx_clock;
    logic tx_carry;
    always_comb begin
        case (tx_clock)
            0: tx_carry = &tx_prescale[5:0];
            1: tx_carry = &tx_prescale[7:0];
            2: tx_carry = &tx_prescale[9:0];
            3: tx_carry = &tx_prescale[11:0];
        endcase
    end
    logic [7:0] adc_cycles;
    logic adc_seen;
    // Conversion results replace the ADDR bytes until the CPU writes them.
    // Only channel 7 has an input, which channel register D reports.
    logic [7:0] adc_valid;
    logic [9:0] adc_result;
    wire frt_sel = address >= 7'h10 && address < 7'h40;
    wire [1:0] frt_bank = address[5:4] - 1'b1;

    // Free-running timer words. turn 1 to 3 advance the timers.
    (* ram_style = "distributed" *) logic [15:0] frt_count [0:3], frt_a [0:3], frt_b [0:3], frt_capture [0:3];
    logic [2:0] turn;
    wire frt_turn = !select && turn[2] == 0 && turn != 0;
    wire [1:0] frt_index = frt_turn ? turn[1:0] - 1'b1 : frt_bank;
    wire [15:0] count_value = frt_count[frt_index], a_value = frt_a[frt_index],
                b_value = frt_b[frt_index], capture_value = frt_capture[frt_index];
    wire match_frt_a = count_value == a_value;
    wire match_frt_b = count_value == b_value;
    logic frt_advance;
    always_comb begin
        case (frt_control[frt_index][1:0])
            0: frt_advance = prescale[1:0] == 0;
            1: frt_advance = prescale[2:0] == 0;
            2: frt_advance = prescale[4:0] == 0;
            3: frt_advance = gp4 ? prescale[0] == 0 : prescale[1:0] == 0;
        endcase
    end
    wire write_frt = select && write && frt_sel;
    wire [1:0] frt_write_index = reset ? clear_address[1:0] : frt_index;
    wire [15:0] frt_word = {frt_latch, wdata};
    always_ff @(posedge clk) begin
        // Reset leaves the count that the first phi would produce.
        if (reset || (frt_turn && frt_advance) || (write_frt && address[3:0] == 3))
            frt_count[frt_write_index] <= reset ? 16'd1 : !frt_turn ? frt_word :
                                          match_frt_a && frt_status[frt_index][0] ? 16'd0 : count_value + 1'b1;
        if (reset || (write_frt && address[3:0] == 5)) frt_a[frt_write_index] <= reset ? 16'hffff : frt_word;
        if (reset || (write_frt && address[3:0] == 7)) frt_b[frt_write_index] <= reset ? 16'hffff : frt_word;
        if (reset || (write_frt && address[3:0] == 9)) frt_capture[frt_write_index] <= reset ? 16'h0000 : frt_word;
    end

    // The requests and the highest-priority request are registered in turn.
    // The CPU samples the result at phi, so a request raised on one of the two
    // clocks before phi is taken one phi later. The sources of a peripheral
    // share a level, so each peripheral first selects its own request. The
    // lowest-numbered source wins among those with the highest level.
    typedef struct packed {
        logic [2:0] level;
        logic [5:0] vector;
    } request_t;
    request_t requests [0:7], sources [0:7];

    function automatic request_t request(input logic [2:0] pending, priority_level,
                                         input logic [5:0] first, second, third);
        return {pending != 0 ? priority_level : 3'd0, pending[0] ? first : pending[1] ? second : third};
    endfunction

    function automatic request_t higher(input request_t first, second);
        return second.level > first.level ? second : first;
    endfunction

    always_comb begin
        sources[0] = request({2'b0, gp_irq && irq_enable[0]}, level[0], 6'd32, 6'd32, 6'd32);
        sources[1] = request({2'b0, gate_irq && irq_enable[1]}, level[1], 6'd33, 6'd33, 6'd33);
        for (int index = 0; index < 3; ++index)
            sources[2 + index] = request({frt_status[index][4] && frt_control[index][4],
                                          frt_status[index][6] && frt_control[index][6],
                                          frt_status[index][5] && frt_control[index][5]}, level[2 + index],
                                         6'(37 + index * 4), 6'(38 + index * 4), 6'(39 + index * 4));
        sources[5] = request({tcsr[5] && tcr[5], tcsr[7] && tcr[7], tcsr[6] && tcr[6]}, level[5], 6'd48, 6'd49, 6'd50);
        sources[6] = request({sci_status[7] && sci_control[7], sci_status[6] && sci_control[6],
                              (|sci_status[5:3]) && sci_control[6]}, level[6], 6'd52, 6'd53, 6'd54);
        sources[7] = request({2'b0, adc_control[7] && adc_control[6]}, level[7], 6'd56, 6'd56, 6'd56);
    end

    request_t highest;
    assign highest = higher(higher(higher(requests[0], requests[1]), higher(requests[2], requests[3])),
                            higher(higher(requests[4], requests[5]), higher(requests[6], requests[7])));
    always_ff @(posedge clk) begin
        for (int index = 0; index < 8; ++index) requests[index] <= reset ? '0 : sources[index];
        {irq_level, irq_vector} <= reset || highest.level == 0 ? 9'd0 : highest;
    end

    always_comb begin
        rdata = register_value;
        if (frt_sel) begin
            case (address[3:0])
                0: rdata = register_value;
                1: rdata = {1'b0, frt_status[frt_bank]};
                2: rdata = count_value[15:8];
                4: rdata = a_value[15:8];
                6: rdata = b_value[15:8];
                8: rdata = capture_value[15:8];
                3, 5, 7, 9: rdata = frt_latch;
                default: rdata = 8'hff;
            endcase
        end else if (address[6:3] == 4'hc && adc_valid[address[2:0]])
            rdata = address[2:1] != 3 ? 8'h00 : address[0] ? {adc_result[1:0], 6'b0} : adc_result[9:2];
        else case (address)
            7'h00, 7'h0e: rdata = 8'hff;
            7'h51: rdata = tcsr | 8'h10;
            7'h54: rdata = t_count;
            SCI_SSR: rdata = sci_status | 8'h07;
            SCI_RDR: rdata = rdr;
            ADCSR: rdata = adc_control;
            7'h7f: rdata = (register_value & p9_direction) | (p9_input & ~p9_direction);
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin : peripheral_registers
        automatic logic advance, match_a, match_b;
        if (reset) begin
            for (int index = 0; index < 3; ++index) begin
                frt_control[index] <= '0;
                frt_status[index] <= '0;
                frt_seen[index] <= '0;
                frt_raise[index] <= '0;
            end
            turn <= 3'd4;
            {tcr, tcsr, t_seen, t_count, frt_latch} <= '0;
            {t_a, t_b} <= 16'hffff;
            sci_status <= 8'h80;
            {sci_seen, rdr, tx_count, tx_prescale, tx_clock, adc_cycles, adc_seen, prescale} <= '0;
            {adc_control, adc_valid, adc_result} <= '0;
        end else begin
            if (phi) turn <= 3'd0;
            else if (!turn[2] && !(select && turn != 0)) turn <= turn + 1'b1;
            if (frt_turn && frt_advance)
                frt_raise[frt_index] <= {match_frt_b, match_frt_a, &count_value};
            if (phi) begin
                prescale <= prescale + 1'b1;
                for (int index = 0; index < 3; ++index) begin
                    frt_status[index][6:4] <= frt_status[index][6:4] | frt_raise[index];
                    frt_raise[index] <= '0;
                end
                case (tcr[2:0])
                    1: advance = prescale[2:0] == 0;
                    2: advance = prescale[5:0] == 0;
                    3: advance = prescale == 0;
                    5, 6, 7: advance = gp4 ? prescale[0] == 0 : prescale[1:0] == 0;
                    default: advance = 1'b0;
                endcase
                if (advance) begin
                    match_a = t_count == t_a;
                    match_b = t_count == t_b;
                    t_count <= (match_a && tcr[4:3] == 1) || (match_b && tcr[4:3] == 2) ? 8'd0 : t_count + 1'b1;
                    if (&t_count) tcsr[5] <= 1'b1;
                    if (match_a) tcsr[6] <= 1'b1;
                    if (match_b) tcsr[7] <= 1'b1;
                end
                if (tx_count != 0) begin
                    tx_prescale <= tx_carry ? 12'd0 : tx_prescale + 1'b1;
                    if (tx_carry) begin
                        tx_count <= tx_count - 1'b1;
                        if (tx_count == 1) sci_status[7] <= 1'b1;
                    end
                end
                if (adc_cycles != 0) begin
                    adc_cycles <= adc_cycles - 1'b1;
                    if (adc_cycles == 1) begin
                        // One channel, or every channel up to it in scan mode.
                        for (int index = 0; index < 4; ++index)
                            if (index == int'(adc_control[1:0]) ||
                                (adc_control[4] && index <= int'(adc_control[1:0])))
                                adc_valid[2 * index +: 2] <= 2'b11;
                        if (&adc_control[1:0]) adc_result <= adc_control[2] ? analog_7 : 10'd0;
                        adc_control[7] <= 1'b1;
                        if (adc_control[4]) adc_cycles <= 8'd134;
                        else adc_control[5] <= 1'b0;
                    end
                end
            end
            if (select) begin
                if (frt_sel) begin
                    if (write) case (address[3:0])
                        0: frt_control[frt_bank] <= wdata;
                        1: begin
                            frt_status[frt_bank] <= {frt_status[frt_bank][6:4] & (wdata[6:4] | ~frt_seen[frt_bank]), wdata[3:0]};
                            frt_seen[frt_bank] <= frt_seen[frt_bank] & wdata[6:4];
                        end
                        2, 4, 6, 8: frt_latch <= wdata;
                        default: begin end
                    endcase else case (address[3:0])
                        1: frt_seen[frt_bank] <= frt_seen[frt_bank] | frt_status[frt_bank][6:4];
                        2: frt_latch <= count_value[7:0];
                        4: frt_latch <= a_value[7:0];
                        6: frt_latch <= b_value[7:0];
                        8: frt_latch <= capture_value[7:0];
                        default: begin end
                    endcase
                end else if (write) begin
                    case (address)
                        7'h50: tcr <= wdata;
                        7'h51: begin
                            tcsr <= (tcsr & 8'he0 & (wdata | ~t_seen)) | (wdata & 8'h0f);
                            t_seen <= t_seen & wdata;
                        end
                        7'h52: t_a <= wdata;
                        7'h53: t_b <= wdata;
                        7'h54: t_count <= wdata;
                        SCI_SSR: begin
                            sci_status <= sci_status & (wdata | ~sci_seen);
                            sci_seen <= sci_seen & wdata;
                            if (sci_seen[7] && !wdata[7] && sci_control[5]) begin
                                // Ten bits of 32 * 4^clock * (rate + 1) phi each.
                                tx_count <= 11'({sci_bit_rate, 2'b00}) + 11'(sci_bit_rate) + 11'd5;
                                tx_prescale <= '0;
                                tx_clock <= sci_clock;
                            end
                        end
                        ADCSR: begin
                            adc_control <= {adc_control[7] && (wdata[7] || !adc_seen), wdata[6:0]};
                            if (wdata[5] && !adc_control[5]) adc_cycles <= 8'd134;
                            else if (!wdata[5]) adc_cycles <= 0;
                        end
                        7'h60, 7'h61, 7'h62, 7'h63, 7'h64, 7'h65, 7'h66, 7'h67: adc_valid[address[2:0]] <= 1'b0;
                        default: begin end
                    endcase
                end else case (address)
                    7'h51: t_seen <= t_seen | (tcsr & 8'he0);
                    SCI_SSR: sci_seen <= sci_status;
                    ADCSR: adc_seen <= adc_control[7];
                    default: begin end
                endcase
            end
            if (sci_rx_valid && sci_control[4] && !(|sci_status[5:3])) begin
                if (sci_status[6]) begin
                    sci_status[5] <= 1'b1;
                end else begin
                    rdr <= sci_rx_data;
                    sci_status[6] <= 1'b1;
                end
            end
        end
    end
endmodule
