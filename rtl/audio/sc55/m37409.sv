// Mitsubishi M37409 as connected in the SC-55 Mk II. Port inputs correspond
// to an idle front panel and a single MIDI source on UART2. The enable input
// is the CPU clock, f(XIN)/4. Timer X counts f(XIN)/16, every fourth enable.
// [Mitsubishi 1992 Single-Chip 8-Bit Microcomputers Vol. 1, M37409M2 timer
// and clock generating circuit sections]
module sc55_m37409 (
    input  wire        clk, reset, enable,
    input  wire        rom_load,
    input  wire [11:0] rom_addr,
    input  wire [7:0]  rom_data,
    input  wire        host_select, host_write,
    input  wire [7:0]  host_addr, host_wdata,
    output logic [7:0] host_rdata,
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

    logic [7:0] ram [0:127];
    logic [7:0] shared [0:191];
    logic [191:0] access;
    logic [7:0] p0, p0_dir, p1, p1_dir;
    logic [5:0] ram_dir;
    logic [7:0] uart_control [0:2], uart_baud [0:2];
    // The UART mode addresses read back the UART status. Of the mode bits,
    // only bit 7 of the third UART's register has an effect: it drives the
    // host interrupt.
    logic uart3_mode7;
    logic [9:0] uart_tx_count [0:2];
    logic [7:0] uart2_byte;
    logic uart2_full;
    logic [7:0] host_mailbox [0:3], sub_mailbox [0:3];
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

    always_comb begin
        rdata = 0;
        if (addr[12]) rdata = rom_byte;
        else if (addr < 13'h80) rdata = ram[addr[6:0]];
        else if (sub_shared) rdata = shared[sub_address];
        else if (addr >= 13'hc0 && addr < 13'hd8) rdata = access[addr[4:0] * 8 +: 8];
        else if (addr >= 13'he0 && addr < 13'h100) begin
            case (sub_address)
                8'he0: rdata = p1 | ~p1_dir;
                8'he1: rdata = p1_dir;
                8'he2: rdata = {2'b0, ram_dir};
                8'he5, 8'he9, 8'hed: rdata = uart_status(int'(sub_address[3:2]) - 1);
                8'he6, 8'hea, 8'hee: rdata = uart_control[int'(sub_address[3:2]) - 1];
                8'he7, 8'heb, 8'hef: rdata = uart_baud[int'(sub_address[3:2]) - 1];
                8'he8: rdata = uart2_byte;
                8'hf0, 8'hf1, 8'hf2, 8'hf3: rdata = host_mailbox[sub_address[1:0]];
                8'hf4, 8'hf5, 8'hf6, 8'hf7: rdata = sub_mailbox[sub_address[1:0]];
                8'hf9: rdata = semaphore;
                8'hfa: rdata = collision;
                8'hfb: rdata = irq_enable;
                8'hfc: rdata = irq_request;
                8'hfd: rdata = prescale;
                8'hfe: rdata = timer;
                8'hff: rdata = timer_control;
                default: begin end
            endcase
        end

        host_rdata = 0;
        if (host_shared) host_rdata = shared[host_addr];
        else case (host_addr)
            8'hf5: host_rdata = p1 | ~p1_dir;
            8'hf6: host_rdata = p0 | ~p0_dir;
            8'hf7: host_rdata = p0_dir;
            8'hf8, 8'hf9, 8'hfa, 8'hfb: host_rdata = sub_mailbox[host_addr[1:0]];
            8'hff: host_rdata = semaphore;
            default: begin end
        endcase
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            for (int i = 0; i < 192; ++i) shared[i] <= 0;
            for (int i = 0; i < 3; ++i) begin
                uart_control[i] <= 0;
                uart_baud[i] <= 0;
                uart_tx_count[i] <= 0;
            end
            for (int i = 0; i < 4; ++i) begin
                host_mailbox[i] <= 0;
                sub_mailbox[i] <= 0;
            end
            {access, p0, p0_dir, p1, p1_dir, ram_dir, uart2_byte, uart2_full, uart3_mode7} <= '0;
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
                if (write && addr < 13'h80) ram[addr[6:0]] <= wdata;
                else if (sub_shared) begin
                    if (write) begin
                        shared[sub_address] <= wdata;
                        access[sub_address] <= 1'b1;
                    end else if (ram_dir[sub_address[7:5]]) access[sub_address] <= 1'b0;
                end else if (write && addr >= 13'he0 && addr < 13'h100) begin
                    case (sub_address)
                        8'he0: p1 <= wdata;
                        8'he1: p1_dir <= wdata;
                        8'he2: ram_dir <= wdata[5:0];
                        8'he4, 8'he8, 8'hec: uart_tx_count[int'(sub_address[3:2]) - 1] <= 10'd800;
                        8'hed: uart3_mode7 <= wdata[7];
                        8'he6, 8'hea, 8'hee: uart_control[int'(sub_address[3:2]) - 1] <= wdata;
                        8'he7, 8'heb, 8'hef: uart_baud[int'(sub_address[3:2]) - 1] <= wdata;
                        8'hf0, 8'hf1, 8'hf2, 8'hf3: host_mailbox[sub_address[1:0]] <= wdata;
                        8'hf4, 8'hf5, 8'hf6, 8'hf7: sub_mailbox[sub_address[1:0]] <= wdata;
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
                    if (host_write) begin
                        shared[host_addr] <= host_wdata;
                        access[host_addr] <= 1'b1;
                    end else if (!ram_dir[host_addr[7:5]]) access[host_addr] <= 1'b0;
                    if (select && sub_shared && sub_address == host_addr && (write || host_write))
                        collision[7] <= 1'b1;
                end else if (host_write) begin
                    case (host_addr)
                        8'hf5: p1 <= host_wdata;
                        8'hf6: p0 <= host_wdata;
                        8'hf7: p0_dir <= host_wdata;
                        8'hf8, 8'hf9, 8'hfa, 8'hfb: begin
                            host_mailbox[host_addr[1:0]] <= host_wdata;
                            if (host_addr == 8'hf8) begin
                                irq_request[4] <= 1'b1;
                                semaphore[7] <= 1'b0;
                            end
                        end
                        8'hff: semaphore[4:0] <= host_wdata[4:0];
                        default: begin end
                    endcase
                end else if (host_addr >= 8'hf8 && host_addr <= 8'hfb) begin
                    sub_mailbox[host_addr[1:0]] <= 0;
                    if (host_addr == 8'hf8) irq_request[4] <= 1'b1;
                end
            end
            if (midi_valid && uart_control[1][2] && (!uart2_full || (select && !write && addr == 13'he8))) begin
                uart2_byte <= midi_data;
                uart2_full <= 1'b1;
                irq_request[6] <= 1'b1;
            end
        end
    end
endmodule
