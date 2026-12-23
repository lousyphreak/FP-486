// SPDX-License-Identifier: GPL-2.0-or-later
// Derived from Nuked-SC55, Copyright (C) 2021, 2024 nukeykt.
//
// SC-55 main board. synth_core selects a model and loads its ROMs in reset:
// the sub-CPU ROM through sub_load, the H8 on-chip ROM directly into the
// image memory. The SRAM, that image and the GP delay memory are
// synth_core's shared memories (synth_work_ram, synth_image_ram, synth_delay_ram),
// which synth_core clears or loads. Reset clears the memories in here at
// load_addr, so it must last until load_addr has taken every value.
// H8_HZ sets the Mk I H8 clock. Mk II and ST use the board's fixed clocks:
// a 24 MHz crystal (H8 phi 12 MHz, GP 24 MHz) and a 10 MHz sub-CPU crystal.
module sc55 #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int H8_HZ = 10_000_000,
    parameter int MIDI_FIFO_DEPTH = 16
) (
    input  wire               clk, reset,
    input  wire [1:0]         model_select,
    input  wire               midi_valid,
    input  wire [7:0]         midi_data,
    output wire               midi_ready,
    input  wire               sub_load_valid,
    input  wire [11:0]        load_addr,
    input  wire [7:0]         sub_load_data,
    // Shared memories. Read data is valid two clocks after the address.
    output logic [14:0]       ram_address,
    output logic              ram_write,
    output logic [7:0]        ram_wdata,
    input  wire [7:0]         ram_rdata,
    output logic [14:2]       image_address,
    input  wire [31:0]        image_rdata,
    output wire [13:0]        delay_address,
    output wire               delay_write,
    output wire [15:0]        delay_wdata,
    input  wire [15:0]        delay_rdata,
    output wire               rom_valid,
    output wire [21:0]        rom_addr,
    input  wire               rom_ready,
    input  wire [31:0]        rom_data,
    output wire               pcm_valid,
    input  wire               pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right,
    output wire signed [17:0] dac_left, dac_right,
    output wire               gp_write,
    output wire [5:0]         gp_addr,
    output wire [7:0]         gp_data,
    output wire [4:0]         voice_slots,
    output wire               frame_missed,
    output wire               fault,
    output wire               sub_fault,
    output wire [12:0]        sub_fault_pc,
    output wire [23:0]        fault_pc
);
    localparam int SUB_OSC_HZ = 10_000_000;
    // Every clock enable below must fit in one fabric clock. The GP4 sample
    // accumulator runs at twice the 24 MHz GP clock. The H8 works through
    // an instruction step in the six clocks that follow each phi of up to
    // 12 MHz.
    if (CLOCK_HZ < 72_000_000 || CLOCK_HZ < 6 * H8_HZ)
        $error("sc55: CLOCK_HZ must be at least 72 MHz and at least six times H8_HZ");
    logic [1:0] model;
    wire gp4 = model != 0;
    // Each clock enable is the registered tick of a rate generator, so the
    // enabled logic starts its clock with a flip-flop output.
    wire phi_tick, audio_tick, sub_tick;
    logic phi, audio_enable, sub_osc_enable, sample_tick;
    logic [9:0] gp4_divider;
    logic [1:0] sub_divider;
    wire [4:0] last_voice_slot;
    synth_rate #(.CLOCK_HZ(CLOCK_HZ), .RATE_0(H8_HZ), .RATE_1(12_000_000)) phi_rate (
        .clk, .reset, .enable(1'b1), .select(gp4), .tick(phi_tick)
    );
    synth_rate #(.CLOCK_HZ(CLOCK_HZ), .RATE_0(64_000), .RATE_1(48_000_000)) audio_rate (
        .clk, .reset, .enable(1'b1), .select(gp4), .tick(audio_tick)
    );
    synth_rate #(.CLOCK_HZ(CLOCK_HZ), .RATE_0(SUB_OSC_HZ)) sub_rate (
        .clk, .reset, .enable(1'b1), .select(1'b0), .tick(sub_tick)
    );
    // A GP4 sample spans 25 GP clocks per programmed voice slot plus two.
    // sample_tick is registered from the values its enable clock will hold.
    wire [9:0] next_last_tick = 10'd25 * (10'(last_voice_slot) + 10'd2) - 10'd1;
    wire [9:0] next_divider = gp4 && audio_enable ? (sample_tick ? 10'd0 : gp4_divider + 1'b1) : gp4_divider;

    wire bus_valid, bus_write, bus_ready;
    wire [23:0] bus_addr;
    wire [7:0] bus_wdata;
    logic [7:0] bus_rdata;
    wire [5:0] irq_vector;
    wire [2:0] irq_level;
    sc55_h8_532 h8 (
        .clk, .reset, .clear_index(load_addr[2:0]), .enable(phi),
        .bus_valid, .bus_write, .bus_addr, .bus_wdata, .bus_ready, .bus_rdata,
        .irq_vector, .irq_level, .illegal(fault), .illegal_pc(fault_pc)
    );

    wire page_zero = bus_addr[19:16] == 0;
    wire [15:0] local_addr = bus_addr[15:0];
    wire internal_rom = page_zero && !local_addr[15];
    logic program_rom;
    always_comb begin
        case (bus_addr[19:16])
            1, 2, 3, 4, 8, 9, 14, 15: program_rom = 1'b1;
            default: program_rom = 1'b0;
        endcase
    end
    wire [21:0] h8_rom_address = 22'h340000 + {3'b0, model == 1 && bus_addr[19], bus_addr[17:0]};
    wire h8_rom = bus_valid && !bus_write && program_rom;
    wire irom_read = bus_valid && !bus_write && internal_rom;
    wire sram_alias = gp4 ? bus_addr[19:16] == 10 || (!bus_write && bus_addr[19:16] == 11) :
                           bus_addr[19:16] == 5;
    wire sram_sel = sram_alias || (page_zero && local_addr >= 16'h8000 && local_addr < 16'he000);
    wire ram_enable, gp_irq;
    wire iram_sel = page_zero && local_addr >= 16'hfb80 && local_addr < 16'hff80 && ram_enable;
    wire io_sel = bus_valid && page_zero && local_addr >= 16'hff80;
    wire gp_sel = bus_valid && page_zero && (gp4 ? local_addr[15:10] == 6'h38 : local_addr[15:6] == 10'h380);
    wire sub_sel = gp4 && bus_valid && page_zero && local_addr[15:10] == 6'h3b;
    wire h8_transfer = bus_valid && bus_ready;
    wire ram_access = bus_valid && (sram_sel || iram_sel);
    logic [2:0] read_wait;
    wire sub_access = sub_sel && read_wait[1];
    wire local_wait = irom_read || (ram_access && !bus_write) || sub_sel;

    // The shared memories see a registered copy of the bus request, so their
    // data arrives three clocks after the request appears, well before the
    // H8's next enable, at least eight clocks after the last. The bus holds
    // its address until then. An access to the sub-CPU takes as long, and has
    // its effect on the clock whose data the H8 gets.
    wire ram_read_ready = read_wait[2];
    always_ff @(posedge clk) begin
        ram_address <= local_addr[14:0];
        ram_write <= bus_valid && sram_sel && bus_write;
        ram_wdata <= bus_wdata;
        image_address <= local_addr[14:2];
    end
    wire [7:0] irom_read_data = image_rdata[8 * local_addr[1:0] +: 8];

    // One block RAM holds the H8's on-chip RAM, at the low ten bits of its
    // addresses, and above it the sub-CPU's RAM and registers.
    wire [7:0] iram_read_data, sub_ram_rdata;
    wire [9:0] host_ram_address, sub_ram_address;
    wire host_ram_write, sub_ram_write;
    wire [7:0] host_ram_wdata, sub_ram_wdata;
    logic [10:0] iram_address;
    logic iram_write;
    logic [7:0] iram_wdata;
    always_comb begin
        if (reset) {iram_write, iram_address, iram_wdata} = {1'b1, load_addr[10:0], 8'h00};
        // Bit 12 tells the on-chip RAM at Fxxx from the sub-CPU at Exxx.
        else if (local_addr[12]) {iram_write, iram_address, iram_wdata} = {bus_valid && iram_sel && bus_write, 1'b0, local_addr[9:0], bus_wdata};
        else {iram_write, iram_address, iram_wdata} = {host_ram_write, 1'b1, host_ram_address, host_ram_wdata};
    end
    sc55_byte_ram iram (
        .clk, .address_a(iram_address), .write_a(iram_write), .wdata_a(iram_wdata), .rdata_a(iram_read_data),
        .address_b({1'b1, sub_ram_address}), .write_b(sub_ram_write), .wdata_b(sub_ram_wdata), .rdata_b(sub_ram_rdata)
    );

    logic [8:0] lcd_timer;
    logic lcd_irq, sub_irq_pending, sub_irq_previous, sub_irq_enable;
    logic [1:0] adc_mux;
    // GP4 boards select the physical MIDI position of the host interface switch.
    wire [9:0] analog_7 = !gp4 || adc_mux == 0 ? 10'h2a0 :
                          adc_mux == 2 ? 10'h3ff : 10'h000;
    wire sub_irq;
    wire [7:0] io_rdata, sub_rdata;
    wire midi_frame_valid;
    wire [7:0] midi_frame;
    sc55_midi_wire #(.TICK_HZ(SUB_OSC_HZ), .FIFO_DEPTH(MIDI_FIFO_DEPTH)) midi_wire (
        .clk, .reset, .phi(sub_osc_enable), .midi_valid, .midi_data, .midi_ready,
        .frame_valid(midi_frame_valid), .frame_data(midi_frame)
    );
    sc55_m37409 subcpu (
        .clk, .reset(reset || !gp4), .clear_address(load_addr[4:0]),
        .enable(sub_osc_enable && sub_divider == 3),
        .rom_load(reset && sub_load_valid), .rom_addr(load_addr), .rom_data(sub_load_data),
        .host_select(sub_access), .host_write(bus_write),
        .host_addr(local_addr[7:0]), .host_wdata(bus_wdata), .host_rdata(sub_rdata),
        .host_ram_address, .host_ram_write, .host_ram_wdata, .host_ram_rdata(iram_read_data),
        .ram_address(sub_ram_address), .ram_write(sub_ram_write), .ram_wdata(sub_ram_wdata), .ram_rdata(sub_ram_rdata),
        .midi_valid(gp4 && midi_frame_valid), .midi_data(midi_frame), .host_irq(sub_irq),
        .illegal(sub_fault), .illegal_pc(sub_fault_pc)
    );
    sc55_h8_peripherals peripherals (
        .clk, .reset, .clear_address(load_addr[6:0]), .phi, .gp4, .select(io_sel), .write(bus_write),
        .address(local_addr[6:0]), .wdata(bus_wdata), .rdata(io_rdata),
        .gp_irq, .gate_irq(gp4 ? sub_irq_pending : lcd_irq), .irq_vector, .irq_level, .ram_enable,
        .p9_input(gp4 ? 8'h02 : 8'h00), .analog_7,
        .sci_rx_valid(!gp4 && midi_frame_valid), .sci_rx_data(midi_frame)
    );

    wire gp_rom, gp_rom_ready, gp_reg_ready;
    wire [21:0] gp_rom_address;
    wire [7:0] gp_reg_data, selected_rom_byte;
    // The GP register port sees a registered copy of the H8 request. The
    // request clears on the clock the GP accepts it, before the H8 drops it.
    logic gp_request, gp_request_write;
    logic [5:0] gp_request_address;
    logic [7:0] gp_request_data;
    logic gp_reset;
    wire gp_accept = gp_request && gp_reg_ready;
    always_ff @(posedge clk) begin
        gp_reset <= reset;
        gp_request <= !reset && gp_sel && !gp_accept;
        {gp_request_write, gp_request_address, gp_request_data} <= {bus_write, local_addr[5:0], bus_wdata};
    end
    sc55_gp gp (
        .clk, .reset(gp_reset), .clear_address(load_addr[8:0]), .sample_tick, .gp4, .last_voice_slot, .frame_missed,
        .reg_valid(gp_request), .reg_write(gp_request_write), .reg_address(gp_request_address),
        .reg_wdata(gp_request_data), .reg_ready(gp_reg_ready), .reg_rdata(gp_reg_data),
        .irq(gp_irq), .oversampling(), .wave_valid(gp_rom), .wave_address(gp_rom_address),
        .wave_ready(gp_rom_ready), .wave_data(selected_rom_byte),
        .pcm_valid, .pcm_ready, .pcm_left, .pcm_right, .dac_left, .dac_right,
        .delay_address, .delay_write, .delay_wdata, .delay_rdata
    );

    // The external ROM port. The arbiter registers a request, GP reads first,
    // and holds it until its data arrives.
    logic rom_pending, rom_owner_gp;
    logic [21:0] rom_request;
    assign rom_valid = rom_pending;
    assign rom_addr = {rom_request[21:2], 2'b00};
    assign selected_rom_byte = rom_data[8 * rom_request[1:0] +: 8];
    assign gp_rom_ready = rom_pending && rom_owner_gp && rom_ready;
    wire h8_rom_ready = rom_pending && !rom_owner_gp && rom_ready;
    always_ff @(posedge clk) begin
        if (reset) rom_pending <= 1'b0;
        else if (rom_pending) rom_pending <= !rom_ready;
        else rom_pending <= gp_rom || h8_rom;
        if (!rom_pending) begin
            rom_owner_gp <= gp_rom;
            rom_request <= gp_rom ? gp_rom_address : h8_rom_address;
        end
    end
    assign bus_ready = h8_rom ? h8_rom_ready :
                       local_wait ? ram_read_ready :
                       gp_sel ? gp_accept : 1'b1;
    always_comb begin
        if (h8_rom) bus_rdata = selected_rom_byte;
        else if (irom_read) bus_rdata = irom_read_data;
        else if (ram_access) bus_rdata = iram_sel ? iram_read_data : ram_rdata;
        else if (io_sel) bus_rdata = io_rdata;
        else if (gp_sel) bus_rdata = gp_reg_data;
        else if (sub_sel) bus_rdata = sub_rdata;
        else if (page_zero && gp4 && local_addr == 16'he402) bus_rdata = sub_irq_pending ? 8'd5 : 8'd0;
        else if (page_zero && !gp4 && local_addr == 16'hf106) bus_rdata = {7'b0, lcd_irq};
        else bus_rdata = 8'hff;
    end
    assign voice_slots = last_voice_slot;
    assign gp_write = gp_accept && gp_request_write;
    assign gp_addr = gp_request_address;
    assign gp_data = gp_request_data;

    always_ff @(posedge clk) begin
        if (reset) begin
            model <= model_select;
            read_wait <= '0;
            {sub_divider, gp4_divider} <= '0;
            {phi, audio_enable, sub_osc_enable, sample_tick} <= '0;
            {lcd_timer, lcd_irq, sub_irq_enable, sub_irq_pending, sub_irq_previous, adc_mux} <= '0;
        end else begin
            {phi, audio_enable, sub_osc_enable} <= {phi_tick, audio_tick, sub_tick};
            gp4_divider <= next_divider;
            sample_tick <= audio_tick && (!gp4 || next_divider >= next_last_tick);
            if (gp4 && sub_osc_enable) sub_divider <= sub_divider + 1'b1;
            read_wait <= {read_wait[1:0], local_wait && read_wait == 0};
            if (phi && lcd_timer != 0) begin
                lcd_timer <= lcd_timer - 1'b1;
                if (lcd_timer == 1) lcd_irq <= 1'b1;
            end
            if (gp4) begin
                sub_irq_previous <= sub_irq;
                if (h8_transfer && page_zero) begin
                    if (bus_write && local_addr == 16'he401) adc_mux <= bus_wdata[3:2];
                    if (local_addr == 16'he402) begin
                        if (bus_write) sub_irq_enable <= bus_wdata[4];
                        else sub_irq_pending <= 1'b0;
                    end
                end
                if (sub_irq && !sub_irq_previous && sub_irq_enable) sub_irq_pending <= 1'b1;
            end else if (bus_valid && page_zero) begin
                if (bus_write && (local_addr == 16'hf104 || local_addr == 16'hf105)) lcd_timer <= 9'd400;
                if (!bus_write && local_addr == 16'hf106) lcd_irq <= 1'b0;
            end
        end
    end
endmodule

// 2 KiB with two ports. Read data arrives one clock after the address. A read
// returns what the byte held before a write on the same clock, by either port.
// The ports must not write the same address on the same clock.
module sc55_byte_ram (
    input  wire        clk,
    input  wire [10:0] address_a, address_b,
    input  wire        write_a, write_b,
    input  wire [7:0]  wdata_a, wdata_b,
    output logic [7:0] rdata_a, rdata_b
);
    (* ram_style = "block" *) logic [7:0] memory [0:2047];
    always @(posedge clk) begin
        if (write_a) memory[address_a] <= wdata_a;
        rdata_a <= memory[address_a];
    end
    always @(posedge clk) begin
        if (write_b) memory[address_b] <= wdata_b;
        rdata_b <= memory[address_b];
    end
endmodule
