// The H8/532 timers, interrupt controller, SCI and ADC. Register offsets are
// relative to FF80. The board supplies the external GP and gate-array IRQs.
// Mk I clocks the external timer inputs at phi/4. Mk II and ST clock TMCI
// from a 74HC74 dividing phi by two (IC23A in the Mk II service notes).
module sc55_h8_peripherals (
    input  wire        clk, reset, phi, gp4,
    input  wire        select, write,
    input  wire [6:0]  address,
    input  wire [7:0]  wdata,
    output logic [7:0] rdata,
    input  wire        gp_irq, gate_irq,
    output logic [5:0] irq_vector,
    output logic [2:0] irq_level,
    output wire        ram_enable,
    input  wire [7:0]  p9_input,
    input  wire [9:0]  analog_7,
    input  wire        sci_rx_valid,
    input  wire [7:0]  sci_rx_data
);
    localparam logic [6:0] SCI_SMR = 7'h58, SCI_BRR = 7'h59, SCI_SCR = 7'h5a, SCI_TDR = 7'h5b,
                           SCI_SSR = 7'h5c, SCI_RDR = 7'h5d, ADCSR = 7'h68;
    logic [7:0] registers [0:127];
    logic [9:0] prescale;
    logic [7:0] frt_control [0:2], frt_status [0:2], frt_seen [0:2];
    logic [15:0] frt_count [0:2], frt_a [0:2], frt_b [0:2], frt_capture [0:2];
    logic [7:0] frt_latch;
    logic [7:0] tcr, tcsr, t_seen, t_count, t_a, t_b;
    logic [7:0] sci_status, sci_seen, rdr;
    logic [22:0] tx_cycles;
    logic [7:0] adc_cycles;
    logic adc_seen;
    wire frt_sel = address >= 7'h10 && address < 7'h40;
    wire [1:0] frt_bank = address[5:4] - 1'b1;

    assign ram_enable = registers[7'h79][7];

    function automatic logic [8:0] interrupt_source(input logic pending,
                                                    input logic [2:0] level,
                                                    input logic [5:0] vector);
        return {pending ? level : 3'd0, vector};
    endfunction

    // The requests and the highest-priority request are registered in turn.
    // The CPU samples the result at phi, so a request raised on one of the two
    // clocks before phi is taken one phi later. A pairwise tree keeps the
    // lowest-numbered source among those with the highest level.
    // The tree has 32 leaves. Those beyond the 18 sources stay empty.
    logic [8:0] sources [0:17], requests [0:17];
    always_ff @(posedge clk) begin : interrupt_priority
        automatic logic [8:0] tree [0:31];
        for (int index = 0; index < 18; ++index) tree[index] = requests[index];
        for (int index = 18; index < 32; ++index) tree[index] = 9'd0;
        for (int width = 16; width >= 1; width /= 2)
            for (int index = 0; index < width; ++index)
                tree[index] = tree[2 * index + 1][8:6] > tree[2 * index][8:6] ? tree[2 * index + 1] : tree[2 * index];
        for (int index = 0; index < 18; ++index)
            requests[index] <= reset ? 9'd0 : sources[index];
        {irq_level, irq_vector} <= reset || tree[0][8:6] == 0 ? 9'd0 : tree[0];
    end

    always_comb begin : interrupts
        logic [2:0] level;
        sources[0] = interrupt_source(gp_irq && registers[7'h7c][5], registers[7'h70][6:4], 6'd32);
        sources[1] = interrupt_source(gate_irq && registers[7'h7c][6], registers[7'h70][2:0], 6'd33);
        for (int index = 0; index < 3; ++index) begin
            case (index)
                0: level = registers[7'h71][6:4];
                1: level = registers[7'h71][2:0];
                default: level = registers[7'h72][6:4];
            endcase
            sources[2 + index * 3] = interrupt_source(frt_status[index][5] && frt_control[index][5], level, 6'(37 + index * 4));
            sources[3 + index * 3] = interrupt_source(frt_status[index][6] && frt_control[index][6], level, 6'(38 + index * 4));
            sources[4 + index * 3] = interrupt_source(frt_status[index][4] && frt_control[index][4], level, 6'(39 + index * 4));
        end
        sources[11] = interrupt_source(tcsr[6] && tcr[6], registers[7'h72][2:0], 6'd48);
        sources[12] = interrupt_source(tcsr[7] && tcr[7], registers[7'h72][2:0], 6'd49);
        sources[13] = interrupt_source(tcsr[5] && tcr[5], registers[7'h72][2:0], 6'd50);
        sources[14] = interrupt_source((|sci_status[5:3]) && registers[SCI_SCR][6], registers[7'h73][6:4], 6'd52);
        sources[15] = interrupt_source(sci_status[6] && registers[SCI_SCR][6], registers[7'h73][6:4], 6'd53);
        sources[16] = interrupt_source(sci_status[7] && registers[SCI_SCR][7], registers[7'h73][6:4], 6'd54);
        sources[17] = interrupt_source(registers[ADCSR][7] && registers[ADCSR][6], registers[7'h73][2:0], 6'd56);
    end

    always_comb begin
        rdata = registers[address];
        if (frt_sel) begin
            case (address[3:0])
                0: rdata = frt_control[frt_bank];
                1: rdata = frt_status[frt_bank];
                2: rdata = frt_count[frt_bank][15:8];
                4: rdata = frt_a[frt_bank][15:8];
                6: rdata = frt_b[frt_bank][15:8];
                8: rdata = frt_capture[frt_bank][15:8];
                3, 5, 7, 9: rdata = frt_latch;
                default: rdata = 8'hff;
            endcase
        end else case (address)
            7'h00, 7'h0e: rdata = 8'hff;
            7'h50: rdata = tcr;
            7'h51: rdata = tcsr | 8'h10;
            7'h52: rdata = t_a;
            7'h53: rdata = t_b;
            7'h54: rdata = t_count;
            SCI_SSR: rdata = sci_status | 8'h07;
            SCI_RDR: rdata = rdr;
            7'h7f: rdata = (registers[7'h7f] & registers[7'h7e]) | (p9_input & ~registers[7'h7e]);
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin : peripheral_registers
        automatic logic advance, match_a, match_b;
        automatic logic [9:0] adc_sample;
        if (reset) begin
            for (int index = 0; index < 128; ++index) registers[index] <= '0;
            registers[SCI_SMR] <= 8'h04;
            registers[SCI_BRR] <= 8'hff;
            registers[SCI_SCR] <= 8'h0c;
            registers[SCI_TDR] <= 8'hff;
            registers[7'h79] <= 8'h80;
            for (int index = 0; index < 3; ++index) begin
                frt_control[index] <= '0;
                frt_status[index] <= '0;
                frt_seen[index] <= '0;
                frt_count[index] <= '0;
                frt_a[index] <= 16'hffff;
                frt_b[index] <= 16'hffff;
                frt_capture[index] <= '0;
            end
            {tcr, tcsr, t_seen, t_count, frt_latch} <= '0;
            {t_a, t_b} <= 16'hffff;
            sci_status <= 8'h80;
            {sci_seen, rdr, tx_cycles, adc_cycles, adc_seen, prescale} <= '0;
        end else begin
            if (phi) begin
                prescale <= prescale + 1'b1;
                for (int index = 0; index < 3; ++index) begin
                    case (frt_control[index][1:0])
                        0: advance = prescale[1:0] == 0;
                        1: advance = prescale[2:0] == 0;
                        2: advance = prescale[4:0] == 0;
                        3: advance = gp4 ? prescale[0] == 0 : prescale[1:0] == 0;
                    endcase
                    if (advance) begin
                        match_a = frt_count[index] == frt_a[index];
                        match_b = frt_count[index] == frt_b[index];
                        frt_count[index] <= match_a && frt_status[index][0] ? 16'd0 : frt_count[index] + 1'b1;
                        if (&frt_count[index]) frt_status[index][4] <= 1'b1;
                        if (match_a) frt_status[index][5] <= 1'b1;
                        if (match_b) frt_status[index][6] <= 1'b1;
                    end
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
                if (tx_cycles != 0) begin
                    tx_cycles <= tx_cycles - 1'b1;
                    if (tx_cycles == 1) sci_status[7] <= 1'b1;
                end
                if (adc_cycles != 0) begin
                    adc_cycles <= adc_cycles - 1'b1;
                    if (adc_cycles == 1) begin
                        for (int index = 0; index < 4; ++index) begin
                            if (index == int'(registers[ADCSR][1:0]) ||
                                (registers[ADCSR][4] && index <= int'(registers[ADCSR][1:0]))) begin
                                adc_sample = index == 3 && registers[ADCSR][2] ? analog_7 : 0;
                                registers[7'h60 + 7'(index * 2)] <= adc_sample[9:2];
                                registers[7'h61 + 7'(index * 2)] <= {adc_sample[1:0], 6'b0};
                            end
                        end
                        registers[ADCSR][7] <= 1'b1;
                        if (registers[ADCSR][4]) adc_cycles <= 8'd134;
                        else registers[ADCSR][5] <= 1'b0;
                    end
                end
            end
            if (select) begin
                if (frt_sel) begin
                    if (write) case (address[3:0])
                        0: frt_control[frt_bank] <= wdata;
                        1: begin
                            frt_status[frt_bank] <= (frt_status[frt_bank] & 8'hf0 & (wdata | ~frt_seen[frt_bank])) | (wdata & 8'h0f);
                            frt_seen[frt_bank] <= frt_seen[frt_bank] & wdata;
                        end
                        2, 4, 6, 8: frt_latch <= wdata;
                        3: frt_count[frt_bank] <= {frt_latch, wdata};
                        5: frt_a[frt_bank] <= {frt_latch, wdata};
                        7: frt_b[frt_bank] <= {frt_latch, wdata};
                        9: frt_capture[frt_bank] <= {frt_latch, wdata};
                        default: begin end
                    endcase else case (address[3:0])
                        1: frt_seen[frt_bank] <= frt_seen[frt_bank] | (frt_status[frt_bank] & 8'hf0);
                        2: frt_latch <= frt_count[frt_bank][7:0];
                        4: frt_latch <= frt_a[frt_bank][7:0];
                        6: frt_latch <= frt_b[frt_bank][7:0];
                        8: frt_latch <= frt_capture[frt_bank][7:0];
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
                            if (sci_seen[7] && !wdata[7] && registers[SCI_SCR][5])
                                tx_cycles <= ((23'(registers[SCI_BRR]) + 23'd1) * 23'd320)
                                             << {registers[SCI_SMR][1:0], 1'b0};
                        end
                        ADCSR: begin
                            registers[ADCSR] <= {registers[ADCSR][7] && (wdata[7] || !adc_seen), wdata[6:0]};
                            if (wdata[5] && !registers[ADCSR][5]) adc_cycles <= 8'd134;
                            else if (!wdata[5]) adc_cycles <= 0;
                        end
                        default: registers[address] <= wdata;
                    endcase
                end else case (address)
                    7'h51: t_seen <= t_seen | (tcsr & 8'he0);
                    SCI_SSR: sci_seen <= sci_status;
                    ADCSR: adc_seen <= registers[ADCSR][7];
                    default: begin end
                endcase
            end
            if (sci_rx_valid && registers[SCI_SCR][4] && !(|sci_status[5:3])) begin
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
