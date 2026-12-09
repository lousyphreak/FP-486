// SC-55 main board. The host selects a model and loads its ROMs in reset.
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
    input  wire               irom_load_valid,
    input  wire               irom_load_sub,
    input  wire [14:0]        irom_load_addr,
    input  wire [7:0]         irom_load_data,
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
    localparam int ACC_BITS = $clog2(CLOCK_HZ);
    localparam int SUB_OSC_HZ = 10_000_000;
    // Every clock enable below must fit in one fabric clock. The GP4 sample
    // accumulator runs at twice the 24 MHz GP clock. sc55_timing.tcl gives
    // the CPU cores four fabric clocks per enable.
    if (CLOCK_HZ < 48_000_000 || CLOCK_HZ < 4 * H8_HZ)
        $error("sc55: CLOCK_HZ must be at least 48 MHz and at least four times H8_HZ");
    logic [1:0] model;
    wire gp4 = model != 0;
    // Each clock enable is the registered carry of a phase accumulator, so
    // the enabled logic starts its clock with a flip-flop output.
    logic [ACC_BITS-1:0] phi_phase, audio_phase, sub_phase;
    logic phi, audio_enable, sub_osc_enable, sample_tick;
    logic [9:0] gp4_divider;
    logic [1:0] sub_divider;
    wire [4:0] last_voice_slot;
    wire [ACC_BITS:0] phi_sum = {1'b0, phi_phase} + (gp4 ? (ACC_BITS+1)'(12_000_000) : (ACC_BITS+1)'(H8_HZ));
    wire [ACC_BITS:0] audio_sum = {1'b0, audio_phase} + (gp4 ? (ACC_BITS+1)'(48_000_000) : (ACC_BITS+1)'(64_000));
    wire [ACC_BITS:0] sub_sum = {1'b0, sub_phase} + (ACC_BITS+1)'(SUB_OSC_HZ);
    wire phi_carry = phi_sum >= (ACC_BITS+1)'(CLOCK_HZ);
    wire audio_carry = audio_sum >= (ACC_BITS+1)'(CLOCK_HZ);
    wire sub_carry = sub_sum >= (ACC_BITS+1)'(CLOCK_HZ);
    // A GP4 sample spans 25 GP clocks per programmed voice slot plus two.
    // sample_tick is registered from the values its enable clock will hold.
    wire [9:0] next_last_tick = 10'd25 * (10'(last_voice_slot) + 10'd2) - 10'd1;
    wire [9:0] next_divider = gp4 && audio_enable ? (sample_tick ? 10'd0 : gp4_divider + 1'b1) : gp4_divider;

    logic [14:0] clear_address;
    logic memory_ready;
    wire device_reset = reset || !memory_ready;
    wire bus_valid, bus_write, bus_ready;
    wire [23:0] bus_addr;
    wire [7:0] bus_wdata;
    logic [7:0] bus_rdata;
    wire [5:0] irq_vector;
    wire [2:0] irq_level;
    sc55_h8_532 h8 (
        .clk, .reset(device_reset), .enable(phi),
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
    wire [9:0] iram_address = local_addr[9:0] - 10'h380;
    wire ram_access = bus_valid && (sram_sel || iram_sel);
    wire local_read = irom_read || (ram_access && !bus_write);

    logic [7:0] sram [0:32767];
    logic [7:0] iram [0:1023];
    logic [7:0] irom [0:32767];
    logic ram_read_ready;
    logic [7:0] sram_read_data, iram_read_data, irom_read_data;
    wire [14:0] irom_address = reset ? irom_load_addr : local_addr[14:0];
    always_ff @(posedge clk) begin
        if (reset && irom_load_valid && !irom_load_sub)
            irom[irom_address] <= irom_load_data;
        else if (!reset && irom_read && !ram_read_ready)
            irom_read_data <= irom[irom_address];
    end

    // One port and one read register per memory, so each maps to block RAM.
    wire sram_access = memory_ready && bus_valid && sram_sel;
    wire iram_access = memory_ready && bus_valid && iram_sel;
    wire [14:0] sram_address = memory_ready ? local_addr[14:0] : clear_address;
    wire [9:0] iram_port = memory_ready ? iram_address : clear_address[9:0];
    always_ff @(posedge clk) begin
        if (!memory_ready || (sram_access && bus_write))
            sram[sram_address] <= memory_ready ? bus_wdata : 8'h00;
        else if (sram_access && !ram_read_ready)
            sram_read_data <= sram[sram_address];
    end

    always_ff @(posedge clk) begin
        if ((!memory_ready && clear_address[14:10] == 0) || (iram_access && bus_write))
            iram[iram_port] <= memory_ready ? bus_wdata : 8'h00;
        else if (iram_access && !ram_read_ready)
            iram_read_data <= iram[iram_port];
    end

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
        .clk, .reset(device_reset || !gp4), .enable(sub_osc_enable && sub_divider == 3),
        .rom_load(reset && irom_load_valid && irom_load_sub),
        .rom_addr(irom_load_addr[11:0]), .rom_data(irom_load_data),
        .host_select(sub_sel), .host_write(bus_write),
        .host_addr(local_addr[7:0]), .host_wdata(bus_wdata), .host_rdata(sub_rdata),
        .midi_valid(gp4 && midi_frame_valid), .midi_data(midi_frame), .host_irq(sub_irq),
        .illegal(sub_fault), .illegal_pc(sub_fault_pc)
    );
    sc55_h8_peripherals peripherals (
        .clk, .reset(device_reset), .phi, .gp4, .select(io_sel), .write(bus_write),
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
    // The request data and the GP reset reach every GP voice register, so
    // they are registered here and replicated.
    logic gp_request, gp_request_write;
    logic [5:0] gp_request_address;
    (* max_fanout = 64 *) logic [7:0] gp_request_data;
    (* max_fanout = 256 *) logic gp_reset;
    wire gp_accept = gp_request && gp_reg_ready;
    always_ff @(posedge clk) begin
        gp_reset <= device_reset;
        gp_request <= !device_reset && gp_sel && !gp_accept;
        {gp_request_write, gp_request_address, gp_request_data} <= {bus_write, local_addr[5:0], bus_wdata};
    end
    sc55_gp gp (
        .clk, .reset(gp_reset), .sample_tick, .gp4, .last_voice_slot, .frame_missed,
        .reg_valid(gp_request), .reg_write(gp_request_write), .reg_address(gp_request_address),
        .reg_wdata(gp_request_data), .reg_ready(gp_reg_ready), .reg_rdata(gp_reg_data),
        .irq(gp_irq), .oversampling(), .wave_valid(gp_rom), .wave_address(gp_rom_address),
        .wave_ready(gp_rom_ready), .wave_data(selected_rom_byte),
        .pcm_valid, .pcm_ready, .pcm_left, .pcm_right, .dac_left, .dac_right
    );

    logic rom_pending, rom_owner_gp;
    wire select_gp_rom = rom_pending ? rom_owner_gp : gp_rom;
    wire [21:0] selected_rom_address = select_gp_rom ? gp_rom_address : h8_rom_address;
    assign rom_valid = !device_reset && (select_gp_rom ? gp_rom : h8_rom);
    assign rom_addr = {selected_rom_address[21:2], 2'b00};
    assign selected_rom_byte = rom_data[selected_rom_address[1:0] * 8 +: 8];
    assign gp_rom_ready = select_gp_rom && rom_ready;
    assign bus_ready = h8_rom ? !select_gp_rom && rom_ready :
                       local_read ? ram_read_ready :
                       gp_sel ? gp_accept : 1'b1;
    always_comb begin
        if (h8_rom) bus_rdata = selected_rom_byte;
        else if (irom_read) bus_rdata = irom_read_data;
        else if (ram_access) bus_rdata = iram_sel ? iram_read_data : sram_read_data;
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
            {clear_address, memory_ready, ram_read_ready} <= '0;
            {rom_pending, rom_owner_gp, phi_phase, audio_phase} <= '0;
            {sub_phase, sub_divider, gp4_divider} <= '0;
            {phi, audio_enable, sub_osc_enable, sample_tick} <= '0;
            {lcd_timer, lcd_irq, sub_irq_enable, sub_irq_pending, sub_irq_previous, adc_mux} <= '0;
        end else begin
            if (!memory_ready) begin
                clear_address <= clear_address + 1'b1;
                if (&clear_address) memory_ready <= 1'b1;
            end
            phi_phase <= ACC_BITS'(phi_carry ? phi_sum - (ACC_BITS+1)'(CLOCK_HZ) : phi_sum);
            audio_phase <= ACC_BITS'(audio_carry ? audio_sum - (ACC_BITS+1)'(CLOCK_HZ) : audio_sum);
            sub_phase <= ACC_BITS'(sub_carry ? sub_sum - (ACC_BITS+1)'(CLOCK_HZ) : sub_sum);
            {phi, audio_enable, sub_osc_enable} <= {phi_carry, audio_carry, sub_carry};
            gp4_divider <= next_divider;
            sample_tick <= audio_carry && (!gp4 || next_divider >= next_last_tick);
            if (gp4 && sub_osc_enable) sub_divider <= sub_divider + 1'b1;
            ram_read_ready <= local_read && !ram_read_ready;
            if (!rom_pending && rom_valid && !rom_ready) begin
                rom_pending <= 1'b1;
                rom_owner_gp <= select_gp_rom;
            end else if (rom_pending && rom_ready) rom_pending <= 1'b0;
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
