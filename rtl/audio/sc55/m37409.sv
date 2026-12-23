// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// Mitsubishi M37409 as connected in the SC-55 Mk II. Port inputs correspond
// to an idle front panel and a single MIDI source on UART2. The enable input
// is the CPU clock, f(XIN)/4. Timer X counts f(XIN)/16, every fourth enable.
// [Mitsubishi 1992 Single-Chip 8-Bit Microcomputers Vol. 1, M37409M2 timer
// and clock generating circuit sections]
//
// The zero page, the RAM shared with the host, the mailboxes and the registers
// that only read back are in a block RAM outside, whose other port serves the
// host's own on-chip RAM. Both ports return what a word held before a write on
// the same clock. Only one host access takes place at a time: host_select
// marks the one clock on which it has its effect, and its address holds for
// at least two clocks more. CPU accesses are at least 16 clocks apart. Reset
// clears the access flags, and clear_address must take every value while it
// lasts. The RAM is cleared outside.
module sc55_m37409 (
    input  wire        clk, reset, enable,
    input  wire [4:0]  clear_address,
    input  wire        rom_load,
    input  wire [11:0] rom_addr,
    input  wire [7:0]  rom_data,
    input  wire        host_select, host_write,
    input  wire [7:0]  host_addr, host_wdata,
    output logic [7:0] host_rdata,
    // Block RAM, read data one clock after the address: the host's port,
    // driven for its accesses to this chip, and the CPU's.
    output logic [9:0] host_ram_address,
    output wire        host_ram_write,
    output wire [7:0]  host_ram_wdata,
    input  wire [7:0]  host_ram_rdata,
    output wire [9:0]  ram_address,
    output wire        ram_write,
    output wire [7:0]  ram_wdata,
    input  wire [7:0]  ram_rdata,
    input  wire        midi_valid,
    input  wire [7:0]  midi_data,
    output wire        host_irq,
    output wire        illegal,
    output wire [12:0] illegal_pc
);
    wire select, write, irq_ack, clock_stopped, stop_wake;
    wire [12:0] addr;
    wire [7:0] wdata;
    logic [7:0] rdata;
    logic [8:0] pending;
    logic [3:0] vector;
    wire [12:0] vector_addr = 13'h1fec + {8'b0, vector, 1'b0};
    sc55_melps740 cpu (
        .clk, .reset, .enable, .bus_valid(select), .bus_write(write), .bus_addr(addr),
        .bus_wdata(wdata), .bus_rdata(rdata), .irq_valid(|pending), .irq_vector(vector_addr),
        .stop_release, .irq_ack, .clock_stopped, .stop_wake, .illegal, .illegal_pc
    );

    logic [7:0] rom [0:4095];
    logic [7:0] rom_byte;
    always_ff @(posedge clk) begin
        if (rom_load) rom[rom_addr] <= rom_data;
        else rom_byte <= rom[addr[11:0]];
    end

    // One access flag per shared byte, eight to a word as the CPU reads them.
    logic [7:0] access_read, access_write;
    logic [7:3] access_write_address;
    logic access_write_data;
    for (genvar lane = 0; lane < 8; ++lane) begin : access_flags
        (* ram_style = "distributed" *) logic flags [0:31];
        always_ff @(posedge clk) if (access_write[lane]) flags[access_write_address] <= access_write_data;
        assign access_read[lane] = flags[addr[4:0]];
    end
    logic [7:0] p0, p0_dir, p1, p1_dir;
    logic [5:0] ram_dir;
    logic [7:0] uart_control [0:2];
    // The UART mode addresses read back the UART status. Of the mode bits,
    // only bit 7 of the third UART's register has an effect: it drives the
    // host interrupt.
    logic uart3_mode7;
    logic [9:0] uart_tx_count [0:2];
    logic [7:0] uart2_byte;
    logic uart2_full;
    logic [7:0] semaphore, collision, irq_enable, irq_request;
    logic [7:0] prescale_set, timer_set, timer_control, prescale, timer;
    logic [1:0] timer_phase;
    logic stop_entered, oscillator_running, stop_release;
    // STP stops the oscillator. An accepted interrupt restarts it, and the
    // CPU waits for Timer X to underflow from its STP preset of FF/01.
    wire timer_clock = enable && timer_phase == 3 && !timer_control[5] &&
                       (!clock_stopped || oscillator_running);
    wire sub_shared = addr >= 13'h200 && addr < 13'h2c0;
    wire host_shared = host_addr < 8'hc0;
    wire [7:0] sub_address = addr[7:0];

    // Block RAM layout: the CPU's own addresses, so the zero page at 000, the
    // registers at 0E0 and the shared bytes at 200. The host writes the
    // mailboxes at 0F0 and reads those at 0F4, which clears them. If both
    // sides write a byte on the same clock, the host's value stays.
    wire host_mailbox = host_addr[7:2] == 6'h3e;        // F8 to FB
    logic ram_register;
    always_comb begin
        case (sub_address)
            8'he1, 8'he6, 8'he7, 8'hea, 8'heb, 8'hee, 8'hef, 8'hf0, 8'hf1, 8'hf2, 8'hf3,
            8'hf4, 8'hf5, 8'hf6, 8'hf7, 8'hfb, 8'hff: ram_register = 1'b1;
            default: ram_register = 1'b0;
        endcase
        host_ram_address = {2'b10, host_addr};
        if (host_mailbox) host_ram_address = {7'h1e, !host_write, host_addr[1:0]};
    end
    assign host_ram_write = host_select && (host_mailbox || (host_shared && host_write));
    assign host_ram_wdata = host_write ? host_wdata : 8'h00;
    assign ram_address = addr[9:0];
    assign ram_write = select && write && (addr < 13'h80 || sub_shared || (addr[12:8] == 0 && ram_register)) &&
                       !(host_ram_write && host_ram_address == addr[9:0]);
    assign ram_wdata = wdata;

    assign host_irq = uart3_mode7 && !uart_control[2][5];

    always_comb begin
        pending[0] = irq_request[0] && irq_enable[0] && !uart_control[2][4];
        pending[1] = irq_request[1] && irq_enable[1] && !uart_control[1][4];
        pending[2] = irq_request[2] && irq_enable[2] && !uart_control[0][4];
        pending[3] = &collision[7:6];
        pending[4] = irq_request[3] && irq_enable[3] && timer_control[6];
        pending[5] = irq_request[4] && irq_enable[4] && timer_control[7];
        pending[6] = irq_request[5] && irq_enable[5] && uart_control[2][3];
        pending[7] = irq_request[6] && irq_enable[6] && uart_control[1][3];
        pending[8] = irq_request[7] && irq_enable[7] && uart_control[0][3];
        vector = 0;
        for (int i = 0; i < 9; ++i)
            if (pending[i]) vector = 4'(i);
    end

    function automatic logic [7:0] uart_status(input int index);
        logic tx_empty;
        tx_empty = uart_tx_count[index] == 0;
        return {5'b0, tx_empty, index == 1 && uart2_full, tx_empty};
    endfunction

    // RAM words that are never written read as zero.
    always_comb begin
        rdata = addr[11:10] == 0 ? ram_rdata : 8'h00;
        if (addr[12]) rdata = rom_byte;
        else if (addr >= 13'hc0 && addr < 13'hd8) rdata = access_read;
        else if (addr >= 13'he0 && addr < 13'h100) begin
            case (sub_address)
                8'he0: rdata = p1 | ~p1_dir;
                8'he2: rdata = {2'b0, ram_dir};
                8'he5, 8'he9, 8'hed: rdata = uart_status(int'(sub_address[3:2]) - 1);
                8'he8: rdata = uart2_byte;
                8'hf9: rdata = semaphore;
                8'hfa: rdata = collision;
                8'hfc: rdata = irq_request;
                8'hfd: rdata = prescale;
                8'hfe: rdata = timer;
                default: begin end
            endcase
        end

        case (host_addr)
            8'hf5: host_rdata = p1 | ~p1_dir;
            8'hf6: host_rdata = p0 | ~p0_dir;
            8'hf7: host_rdata = p0_dir;
            8'hff: host_rdata = semaphore;
            default: host_rdata = host_ram_rdata;
        endcase
    end

    // Writing a shared byte sets its access flag. The side that the RAM
    // direction bit selects clears it by reading. The CPU reads data that is
    // one clock old, so a host write sets the flag one clock after the data: a
    // CPU read that missed the data then cannot clear the flag that announces
    // it. A CPU access that meets a host access changes its flag a clock
    // later, when its address still holds. If one of the two sets the flag of
    // the same byte, the flag ends up set.
    logic host_sets, cpu_waits;
    wire host_clears = host_select && host_shared && !host_write && !ram_dir[host_addr[7:5]];
    wire host_flags = host_sets || host_clears;
    wire cpu_flags = select && sub_shared && (write || ram_dir[sub_address[7:5]]);
    wire same_byte = sub_address == host_addr;
    wire [7:0] flag_address = host_flags ? host_addr : sub_address;
    always_comb begin
        access_write = reset ? 8'hff : host_flags || cpu_flags || cpu_waits ? 8'h01 << flag_address[2:0] : 8'h00;
        access_write_address = reset ? clear_address : flag_address[7:3];
        access_write_data = !reset && (host_flags ? host_sets : write);
    end
    always_ff @(posedge clk) begin
        host_sets <= !reset && host_select && host_shared && host_write;
        cpu_waits <= !reset && cpu_flags && host_flags && !(host_sets && same_byte);
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            for (int i = 0; i < 3; ++i) begin
                uart_control[i] <= 0;
                uart_tx_count[i] <= 0;
            end
            {p0, p0_dir, p1, p1_dir, ram_dir, uart2_byte, uart2_full, uart3_mode7} <= '0;
            {semaphore, collision, irq_enable, irq_request, timer_control} <= '0;
            {prescale_set, prescale, timer_set, timer} <= {8'hff, 8'hff, 8'h01, 8'h01};
            {timer_phase, stop_entered, oscillator_running, stop_release} <= '0;
        end else begin
            if (irq_ack) begin
                if (vector == 3) collision[7] <= 1'b0;
                else irq_request[vector < 3 ? 3'(vector) : 3'(vector - 1'b1)] <= 1'b0;
            end
            if (enable) timer_phase <= timer_phase + 1'b1;
            if (timer_clock) begin
                if (prescale != 0) prescale <= prescale - 1'b1;
                else begin
                    prescale <= prescale_set;
                    if (timer != 0) timer <= timer - 1'b1;
                    else begin
                        timer <= timer_set;
                        irq_request[3] <= 1'b1;
                        if (clock_stopped) stop_release <= 1'b1;
                    end
                end
            end
            if (!clock_stopped) begin
                {stop_entered, oscillator_running, stop_release} <= '0;
            end else if (!stop_entered) begin
                stop_entered <= 1'b1;
                {prescale_set, prescale, timer_set, timer} <= {8'hff, 8'hff, 8'h01, 8'h01};
            end else if (stop_wake) oscillator_running <= 1'b1;
            if (enable && !clock_stopped) begin
                for (int i = 0; i < 3; ++i) begin
                    if (uart_tx_count[i] != 0) uart_tx_count[i] <= uart_tx_count[i] - 1'b1;
                    if (uart_tx_count[i] == 1) irq_request[2-i] <= 1'b1;
                end
            end
            if (select) begin
                if (write && addr >= 13'he0 && addr < 13'h100) begin
                    case (sub_address)
                        8'he0: p1 <= wdata;
                        8'he1: p1_dir <= wdata;
                        8'he2: ram_dir <= wdata[5:0];
                        8'he4, 8'he8, 8'hec: uart_tx_count[int'(sub_address[3:2]) - 1] <= 10'd800;
                        8'hed: uart3_mode7 <= wdata[7];
                        8'he6, 8'hea, 8'hee: uart_control[int'(sub_address[3:2]) - 1] <= wdata;
                        8'hf9: semaphore <= wdata;
                        8'hfa: collision <= {collision[7] && wdata[7], wdata[6:0]};
                        8'hfb: irq_enable <= wdata;
                        8'hfc: irq_request <= irq_request & wdata;
                        8'hfd: prescale_set <= wdata;
                        8'hfe: timer_set <= wdata;
                        8'hff: timer_control <= wdata;
                        default: begin end
                    endcase
                end else if (!write && addr == 13'he8) uart2_full <= 1'b0;
            end
            if (host_select) begin
                if (host_shared) begin
                    if (select && sub_shared && same_byte && (write || host_write))
                        collision[7] <= 1'b1;
                end else if (host_write) begin
                    case (host_addr)
                        8'hf5: p1 <= host_wdata;
                        8'hf6: p0 <= host_wdata;
                        8'hf7: p0_dir <= host_wdata;
                        8'hf8: begin
                            irq_request[4] <= 1'b1;
                            semaphore[7] <= 1'b0;
                        end
                        8'hff: semaphore[4:0] <= host_wdata[4:0];
                        default: begin end
                    endcase
                end else if (host_addr == 8'hf8) irq_request[4] <= 1'b1;
            end
            if (midi_valid && uart_control[1][2] && (!uart2_full || (select && !write && addr == 13'he8))) begin
                uart2_byte <= midi_data;
                uart2_full <= 1'b1;
                irq_request[6] <= 1'b1;
            end
        end
    end
endmodule
