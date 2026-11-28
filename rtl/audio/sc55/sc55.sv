// SC-55 Mk I main board. Clocks and external ROM storage are board inputs.
module sc55 #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter int H8_HZ = 10_000_000,
    parameter int MIDI_FIFO_DEPTH = 16
) (
    input  wire               clk, reset,
    input  wire               midi_valid,
    input  wire [7:0]         midi_data,
    output wire               midi_ready,
    input  wire               irom_load_valid,
    input  wire [14:0]        irom_load_addr,
    input  wire [7:0]         irom_load_data,
    output wire               rom_valid,
    output wire [21:0]        rom_addr,
    input  wire               rom_ready,
    input  wire [31:0]        rom_data,
    output wire               pcm_valid,
    input  wire               pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right,
    output wire               gp_write,
    output wire [5:0]         gp_addr,
    output wire [7:0]         gp_data,
    output wire               fault,
    output wire [23:0]        fault_pc
);
    localparam int ACC_BITS = $clog2(CLOCK_HZ);
    logic [ACC_BITS-1:0] phi_phase, audio_phase;
    wire [ACC_BITS:0] phi_sum = {1'b0, phi_phase} + (ACC_BITS+1)'(H8_HZ);
    wire [ACC_BITS:0] audio_sum = {1'b0, audio_phase} + (ACC_BITS+1)'(64_000);
    wire phi = phi_sum >= (ACC_BITS+1)'(CLOCK_HZ);
    wire sample_tick = audio_sum >= (ACC_BITS+1)'(CLOCK_HZ);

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
    wire [21:0] h8_rom_address = {4'hd, bus_addr[17:0]};
    wire h8_rom = bus_valid && !bus_write && program_rom;
    wire irom_read = bus_valid && !bus_write && internal_rom;
    wire sram_sel = bus_addr[19:16] == 5 || (page_zero && local_addr >= 16'h8000 && local_addr < 16'he000);
    wire iram_sel = page_zero && local_addr >= 16'hfb80 && local_addr < 16'hff80 && ram_enable;
    wire io_sel = bus_valid && page_zero && local_addr >= 16'hff80;
    wire gp_sel = bus_valid && page_zero && local_addr[15:6] == 10'h380;
    wire [9:0] iram_address = local_addr[9:0] - 10'h380;
    wire ram_access = bus_valid && (sram_sel || iram_sel);
    wire local_read = irom_read || (ram_access && !bus_write);

    logic [7:0] sram [0:32767];
    logic [7:0] iram [0:1023];
    logic [7:0] irom [0:32767];
    logic ram_read_ready;
    logic [7:0] ram_read_data, irom_read_data;
    wire [14:0] irom_address = reset ? irom_load_addr : local_addr[14:0];
    always_ff @(posedge clk) begin
        if (reset && irom_load_valid)
            irom[irom_address] <= irom_load_data;
        else if (!reset && irom_read && !ram_read_ready)
            irom_read_data <= irom[irom_address];
    end

    always_ff @(posedge clk) begin
        if (!memory_ready) begin
            sram[clear_address] <= 0;
            if (clear_address[14:10] == 0) iram[clear_address[9:0]] <= 0;
        end else if (ram_access) begin
            if (bus_write) begin
                if (iram_sel) iram[iram_address] <= bus_wdata;
                else sram[local_addr[14:0]] <= bus_wdata;
            end else if (!ram_read_ready) begin
                if (iram_sel) ram_read_data <= iram[iram_address];
                else ram_read_data <= sram[local_addr[14:0]];
            end
        end
    end

    logic [8:0] lcd_timer;
    logic gate_irq;
    wire [7:0] io_rdata;
    wire ram_enable, gp_irq;
    wire sci_rx_valid;
    wire [7:0] sci_rx_data;
    sc55_midi_wire #(.H8_HZ(H8_HZ), .FIFO_DEPTH(MIDI_FIFO_DEPTH)) midi_wire (
        .clk, .reset, .phi, .midi_valid, .midi_data, .midi_ready,
        .frame_valid(sci_rx_valid), .frame_data(sci_rx_data)
    );
    sc55_h8_peripherals peripherals (
        .clk, .reset(device_reset), .phi, .select(io_sel), .write(bus_write),
        .address(local_addr[6:0]), .wdata(bus_wdata), .rdata(io_rdata),
        .gp_irq, .gate_irq, .irq_vector, .irq_level, .ram_enable,
        .sci_rx_valid, .sci_rx_data
    );

    wire gp_rom, gp_rom_ready, gp_reg_ready;
    wire [21:0] gp_rom_address;
    wire [7:0] gp_reg_data, selected_rom_byte;
    sc55_gp gp (
        .clk, .reset(device_reset), .sample_tick,
        .reg_valid(gp_sel), .reg_write(bus_write), .reg_address(local_addr[5:0]),
        .reg_wdata(bus_wdata), .reg_ready(gp_reg_ready), .reg_rdata(gp_reg_data),
        .irq(gp_irq), .oversampling(), .wave_valid(gp_rom), .wave_address(gp_rom_address),
        .wave_ready(gp_rom_ready), .wave_data(selected_rom_byte),
        .pcm_valid, .pcm_ready, .pcm_left, .pcm_right
    );

    logic rom_pending, rom_owner_gp;
    wire select_gp_rom = rom_pending ? rom_owner_gp : gp_rom;
    wire [21:0] selected_rom_address = select_gp_rom ? gp_rom_address : h8_rom_address;
    assign rom_valid = select_gp_rom ? gp_rom : h8_rom;
    assign rom_addr = {selected_rom_address[21:2], 2'b00};
    assign selected_rom_byte = rom_data[selected_rom_address[1:0] * 8 +: 8];
    assign gp_rom_ready = select_gp_rom && rom_ready;
    assign bus_ready = h8_rom ? !select_gp_rom && rom_ready :
                       local_read ? ram_read_ready :
                       gp_sel ? gp_reg_ready : 1'b1;
    always_comb begin
        if (h8_rom) bus_rdata = selected_rom_byte;
        else if (irom_read) bus_rdata = irom_read_data;
        else if (ram_access) bus_rdata = ram_read_data;
        else if (io_sel) bus_rdata = io_rdata;
        else if (gp_sel) bus_rdata = gp_reg_data;
        else if (page_zero && local_addr == 16'hf106) bus_rdata = {7'b0, gate_irq};
        else bus_rdata = 8'hff;
    end
    assign gp_write = gp_sel && bus_write && gp_reg_ready;
    assign gp_addr = local_addr[5:0];
    assign gp_data = bus_wdata;

    always_ff @(posedge clk) begin
        if (reset) begin
            {clear_address, memory_ready, ram_read_ready} <= '0;
            {rom_pending, rom_owner_gp, phi_phase, audio_phase} <= '0;
            {lcd_timer, gate_irq} <= '0;
        end else begin
            if (!memory_ready) begin
                clear_address <= clear_address + 1'b1;
                if (&clear_address) memory_ready <= 1'b1;
            end
            phi_phase <= ACC_BITS'(phi ? phi_sum - (ACC_BITS+1)'(CLOCK_HZ) : phi_sum);
            audio_phase <= ACC_BITS'(sample_tick ? audio_sum - (ACC_BITS+1)'(CLOCK_HZ) : audio_sum);
            ram_read_ready <= local_read && !ram_read_ready;
            if (!rom_pending && rom_valid && !rom_ready) begin
                rom_pending <= 1'b1;
                rom_owner_gp <= select_gp_rom;
            end else if (rom_pending && rom_ready) rom_pending <= 1'b0;
            if (phi && lcd_timer != 0) begin
                lcd_timer <= lcd_timer - 1'b1;
                if (lcd_timer == 1) gate_irq <= 1'b1;
            end
            if (bus_valid && page_zero) begin
                if (bus_write && (local_addr == 16'hf104 || local_addr == 16'hf105)) lcd_timer <= 9'd400;
                if (!bus_write && local_addr == 16'hf106) gate_irq <= 1'b0;
            end
        end
    end
endmodule
