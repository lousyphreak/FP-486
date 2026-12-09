// MT-32 family board: the 8098, its 32 KiB RAM, the gate array (ROM
// banking, LCD interface, buttons), the LA32, the reverb chip and the output
// mix. gen1 selects the first-generation MT-32, whose C8095 runs the same
// memory map on a 16-bit bus; only the LA32 decode and the output stage
// differ (see la32_sound and mt32_mix). The 8098 core runs it unchanged. ROMs live in the synth window in DDR3 and reach the board
// through one read port: PCM ROM at 0x000000 (512 KiB, or 1 MiB with
// pcm_1mib), control ROM at 0x300000 (128 KiB, or 64 KiB mirrored when
// rom_128k is low) and the reverb ROM at 0x320000, which the host copies into
// the reverb chip through rom_load while reset is held.
//
// Time advances in LA32 partials, 32 per 32 kHz sample, as in the reference.
// Each partial runs the LA32 and reverb steps, then the CPU's share of 12 MHz
// periods, then delivers a waiting MIDI byte if the CPU's serial pacing
// allows, all in the reference's order. A credit counter adds one partial per
// 1/1.024 MHz of real time, so the board catches up after slow ROM reads.
// Results do not depend on read latency; only the arrival of each output
// sample does.
module mt32 #(
    parameter int CLOCK_HZ = 100_000_000,
    parameter string REVERB_ROM_INIT = ""
) (
    input  wire         clk, reset,
    input  wire         rom_128k, pcm_1mib,
    // First-generation MT-32 board (1.0x firmware), see la32_sound.
    input  wire         gen1,
    output wire         rom_valid,
    output wire [21:0]  rom_addr,
    input  wire         rom_ready,
    input  wire [31:0]  rom_data,
    input  wire         rom_load,
    input  wire [14:0]  rom_load_address,
    input  wire [7:0]   rom_load_data,
    input  wire         midi_valid,
    input  wire [7:0]   midi_data,
    output wire         midi_ready,
    output wire         sample_valid,
    output wire signed [15:0] sample_left, sample_right,
    // A sample whose first partial starts, for testbenches that deliver
    // MIDI bytes at the reference's sample positions.
    output wire         sample_start,
    output wire         halted,
    output logic [15:0] late_partials
);
    localparam logic [21:0] CONTROL_BASE = 22'h300000;
    localparam int TIME_BITS = 48;
    localparam logic [TIME_BITS-1:0] LCD_DELAY = 100;
    localparam logic [TIME_BITS-1:0] MIDI_PERIODS = 3840;

    // Clearing RAM after reset makes each start match a fresh reference.
    logic [15:0] clear_address;
    wire clearing = !clear_address[15];

    // Partial scheduling.
    localparam int ACC_BITS = $clog2(CLOCK_HZ) + 1;
    logic [ACC_BITS-1:0] partial_phase;
    logic [11:0] credit;
    typedef enum logic [2:0] {IDLE, LA32_START, LA32_RUN, CPU_START, CPU_RUN} step_state_t;
    step_state_t step_state;
    wire la32_step_ready, cpu_busy;
    wire [4:0] partial;

    // CPU.
    wire cpu_bus_valid, cpu_bus_write;
    wire [15:0] cpu_bus_addr;
    wire [7:0] cpu_bus_wdata;
    logic cpu_bus_ready;
    logic [7:0] cpu_bus_rdata;
    wire [TIME_BITS-1:0] cycles;
    wire [7:0] pwm;
    logic rx_valid;
    logic [7:0] rx_data;
    wire la32_irq, la32_sh3;
    mt32_mcs96 #(.TIME_BITS(TIME_BITS)) cpu (
        .clk, .reset(reset || clearing), .step(step_state == CPU_START), .busy(cpu_busy), .cycles,
        .bus_valid(cpu_bus_valid), .bus_write(cpu_bus_write), .bus_addr(cpu_bus_addr),
        .bus_wdata(cpu_bus_wdata), .bus_ready(cpu_bus_ready), .bus_rdata(cpu_bus_rdata),
        .extint(la32_irq), .la32_sh3, .knob(10'd1020), .rx_valid, .rx_data,
        .tx_valid(), .tx_data(), .pwm,
        .trace_insn(), .trace_pc(), .trace_psw(), .trace_irq(), .trace_irq_level(), .halted
    );

    // CPU address decode, as mt32_t::cpu_read and cpu_write.
    wire [8:0] page = cpu_bus_addr[15:7];
    wire sound_page = cpu_bus_addr[15:10] == 6'b000011 ||
                      (cpu_bus_write && (page == 9'd4 || page == 9'd8 || page == 9'd16));
    wire direct_rom = cpu_bus_addr[15:12] != 0 && !cpu_bus_addr[15];
    wire banked = cpu_bus_addr[15:14] == 2'b10;
    wire high_ram = cpu_bus_addr[15:14] == 2'b11;
    logic [4:0] bank;
    wire bank_ram = banked && bank[4];
    wire rom_read = !cpu_bus_write && (direct_rom || (banked && !bank[4]));
    wire ram_access = high_ram || bank_ram;
    wire [14:0] ram_address = {high_ram ? 1'b0 : bank[0], cpu_bus_addr[13:0]};
    wire [16:0] rom_offset = 17'(banked ? {bank[2:0], cpu_bus_addr[13:0]} : {2'b0, cpu_bus_addr[14:0]})
                             & {rom_128k, 16'hffff};

    // Sound section.
    wire sound_bus_ready;
    wire [7:0] sound_bus_rdata;
    wire pcm_valid;
    wire [19:0] pcm_address;
    wire sound_bus_valid = cpu_bus_valid && sound_page;

    // The CPU reads the control ROM only while the LA32 is idle, so the two
    // never compete for the ROM port. The CPU and the LA32 each keep the last
    // word they read, which serves the following bytes of an opcode and the
    // second sample of a partial without a ROM read.
    wire [21:2] cpu_word = {CONTROL_BASE[21:17], rom_offset[16:2]};
    logic [21:2] cpu_kept_word, pcm_kept_word;
    logic [31:0] cpu_kept, pcm_kept;
    logic cpu_kept_valid, pcm_kept_valid;
    wire cpu_kept_hit = cpu_kept_valid && cpu_kept_word == cpu_word;
    wire pcm_kept_hit = pcm_kept_valid && pcm_kept_word == {2'b0, pcm_address[19:2]};
    wire cpu_owns_rom = cpu_bus_valid && rom_read;
    assign rom_valid = (cpu_owns_rom && !cpu_kept_hit) || (pcm_valid && !pcm_kept_hit);
    assign rom_addr = cpu_owns_rom ? {cpu_word, 2'b0} : {2'b0, pcm_address[19:2], 2'b0};
    wire [31:0] cpu_rom_word = cpu_kept_hit ? cpu_kept : rom_data;
    wire [31:0] pcm_rom_word = pcm_kept_hit ? pcm_kept : rom_data;

    la32_sound #(.REVERB_ROM_INIT(REVERB_ROM_INIT)) sound (
        .clk, .reset(reset || clearing), .pcm_1mib, .gen1,
        .step_valid(step_state == LA32_START), .step_ready(la32_step_ready), .partial,
        .bus_valid(sound_bus_valid), .bus_write(cpu_bus_write), .bus_address(cpu_bus_addr),
        .bus_wdata(cpu_bus_wdata), .bus_ready(sound_bus_ready), .bus_rdata(sound_bus_rdata),
        .irq(la32_irq), .sh3(la32_sh3), .pwm,
        .pcm_valid, .pcm_address, .pcm_ready((rom_ready || pcm_kept_hit) && !cpu_owns_rom),
        .pcm_data(pcm_rom_word[pcm_address[1] * 16 +: 16]),
        .rom_load, .rom_load_address, .rom_load_data,
        .sample_valid, .sample_left, .sample_right
    );
    assign sample_start = step_state == LA32_START && la32_step_ready && partial == 5'd0;

    always_ff @(posedge clk) begin
        if (reset) begin
            cpu_kept_valid <= 1'b0;
            pcm_kept_valid <= 1'b0;
        end else if (rom_valid && rom_ready) begin
            if (cpu_owns_rom) begin
                cpu_kept_valid <= 1'b1;
                cpu_kept_word <= cpu_word;
                cpu_kept <= rom_data;
            end else begin
                pcm_kept_valid <= 1'b1;
                pcm_kept_word <= {2'b0, pcm_address[19:2]};
                pcm_kept <= rom_data;
            end
        end
    end

    // RAM, gate array and LCD busy flag.
    (* ram_style = "block" *) logic [7:0] ram [0:32767];
    logic [7:0] ram_rdata;
    logic ram_pending;
    logic [TIME_BITS-1:0] lcd_busy_until;
    logic [4:0] lcd_queue;
    wire [TIME_BITS-1:0] lcd_start = lcd_busy_until > cycles ? lcd_busy_until : cycles;
    wire lcd_position = cpu_bus_wdata[6:0] < 7'd10 || (cpu_bus_wdata[6:0] >= 7'd64 && cpu_bus_wdata[6:0] < 7'd74);
    wire local_access = cpu_bus_valid && !sound_page && !rom_read && !ram_access;

    always_comb begin
        cpu_bus_ready = 1'b0;
        cpu_bus_rdata = 8'hff;
        if (sound_page) begin
            cpu_bus_ready = sound_bus_ready;
            cpu_bus_rdata = sound_bus_rdata;
        end else if (rom_read) begin
            cpu_bus_ready = rom_ready || cpu_kept_hit;
            cpu_bus_rdata = cpu_rom_word[8 * rom_offset[1:0] +: 8];
        end else if (ram_access) begin
            cpu_bus_ready = cpu_bus_write || ram_pending;
            cpu_bus_rdata = ram_rdata;
        end else begin
            cpu_bus_ready = 1'b1;
            if (page == 9'd7) cpu_bus_rdata = {7'b0, cycles < lcd_busy_until};
        end
    end

    // One write port, so that the RAM fits block RAM.
    wire ram_we = clearing || (cpu_bus_valid && cpu_bus_write && ram_access);
    wire [14:0] ram_waddr = clearing ? clear_address[14:0] : ram_address;
    wire [7:0] ram_wdata = clearing ? 8'h00 : cpu_bus_wdata;
    always_ff @(posedge clk) begin
        ram_pending <= cpu_bus_valid && ram_access && !cpu_bus_write && !ram_pending;
        ram_rdata <= ram[ram_address];
        if (ram_we)
            ram[ram_waddr] <= ram_wdata;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            bank <= '0;
            lcd_busy_until <= '0;
            lcd_queue <= '0;
            clear_address <= '0;
        end else begin
            if (clearing) clear_address <= clear_address + 1'b1;
            if (local_access && cpu_bus_write) begin
                case (page)
                    9'd2: bank <= cpu_bus_wdata[4:0];
                    9'd6: if (lcd_queue < 5'd20) lcd_queue <= lcd_queue + 1'b1;
                    9'd7: begin
                        // Each LCD write keeps the controller busy for 100
                        // periods after the later of now and its last write.
                        // A cursor move outside the display writes nothing.
                        if (!cpu_bus_wdata[7])
                            lcd_busy_until <= lcd_start + LCD_DELAY;
                        else if (lcd_position)
                            lcd_busy_until <= lcd_start + LCD_DELAY * (TIME_BITS'(lcd_queue) + 1'b1);
                        lcd_queue <= '0;
                    end
                    default: ;
                endcase
            end
        end
    end

    // MIDI bytes wait in a queue until the CPU's serial port is free again,
    // 3840 periods after the previous byte, checked after each partial.
    logic [7:0] midi_fifo [0:15];
    logic [4:0] midi_count;
    logic [3:0] midi_head;
    logic [TIME_BITS-1:0] midi_next;
    assign midi_ready = midi_count < 5'd16;
    wire midi_push = midi_valid && midi_ready;
    wire cpu_done = step_state == CPU_RUN && !cpu_busy;
    wire midi_pop = cpu_done && midi_count != 0 && (midi_next == 0 || midi_next < cycles);

    always_ff @(posedge clk) begin
        rx_valid <= 1'b0;
        if (midi_push) midi_fifo[4'(midi_head + midi_count[3:0])] <= midi_data;
        if (reset) begin
            midi_count <= '0;
            midi_head <= '0;
            midi_next <= '0;
        end else begin
            midi_count <= midi_count + 5'(midi_push) - 5'(midi_pop);
            if (midi_pop) begin
                rx_valid <= 1'b1;
                rx_data <= midi_fifo[midi_head];
                midi_head <= midi_head + 1'b1;
                midi_next <= cycles + MIDI_PERIODS;
            end
        end
    end

    // Partial scheduling against real time.
    wire [ACC_BITS-1:0] phase_sum = partial_phase + ACC_BITS'(1_024_000);
    wire partial_due = phase_sum >= ACC_BITS'(CLOCK_HZ);
    // Partials count as late once output has begun. Before that, while the
    // reverb chip clears its delay RAM, no backlog builds up.
    logic producing;
    always_ff @(posedge clk) begin
        if (reset || clearing) begin
            partial_phase <= '0;
            credit <= '0;
            step_state <= IDLE;
            late_partials <= '0;
            producing <= 1'b0;
        end else begin
            partial_phase <= partial_due ? phase_sum - ACC_BITS'(CLOCK_HZ) : phase_sum;
            // Until output begins, keep no backlog.
            credit <= credit + 12'(partial_due && credit != '1 && (producing || credit == 0)) - 12'(cpu_done && !rx_valid);
            if (sample_valid) producing <= 1'b1;
            if (producing && partial_due && credit > 12'd32 && late_partials != '1) late_partials <= late_partials + 1'b1;
            case (step_state)
                IDLE: if (credit != 0 && !rx_valid) step_state <= LA32_START;
                LA32_START: if (la32_step_ready) step_state <= LA32_RUN;
                LA32_RUN: if (la32_step_ready) step_state <= CPU_START;
                CPU_START: step_state <= CPU_RUN;
                // Start the next partial at once unless a MIDI byte goes to
                // the CPU first.
                default: if (!cpu_busy) step_state <= credit > 12'd1 && !midi_pop ? LA32_START : IDLE;
            endcase
        end
    end
endmodule
