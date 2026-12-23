// Runs one Roland synth at a time from the ROM window at E000000 in DDR3: the
// SC-55 (Mk I, Mk II, ST) or an MT-32 family module (MT-32 with firmware 1.0x
// or 2.0x, CM-32L or LAPC-I, CM-32LN). Both share the window, the
// ROM caches, the DDR3 port and the audio output, so selecting one stops the
// other and switching families means uploading the other image. The host
// uploads a packed image through the I/O ports while stopped, then sets RUN.
// The start sequence clears the ROM caches, checks the image's header against
// the selected model, copies the on-chip ROM images (SC-55) or the reverb ROM
// (MT-32 family) from the window into the core, and releases its reset. MIDI
// bytes reach the synth only while it runs.
//
// Window layouts. SC-55: wave ROMs from 0, H8 on-chip ROM at 300000h, sub-CPU
// ROM at 308000h, program ROM at 340000h. MT-32 family: PCM ROM from 0,
// control ROM at 300000h, reverb ROM at 320000h. Both: the last 16 bytes hold
// "FP486ROM" and the model number.
//
// Models: 0 SC-55 Mk I, 1 SC-55 Mk II, 2 SC-55 ST, 4 MT-32 (firmware 2.0x),
// 5 CM-32L and LAPC-I, 6 CM-32LN, 7 first-generation MT-32 (firmware 1.0x).
//
// I/O registers, 32 bits wide at 530h:
//   530h  read  ID, "SYNT"
//   534h  read  STATUS: 0 RUN, 3:1 model, 4 running, 5 loading, 6 write
//               refused while not stopped, 7 start refused because the image
//               header does not match an available model, 8 CPU fault (H8
//               or 8098), 9 SC-55 sub-CPU fault, 10 SC-55 omitted,
//               11 MT-32 omitted
//         write CONTROL: 0 RUN, 3:1 model, 7 clears bits 6 and 7
//   538h  ADDRESS: byte offset in the window for DATA, bits 21:2. With bit 31
//               set, DATA reads the information words below instead.
//   53Ch  DATA: each access moves ADDRESS on by four bytes. Writes use the
//               byte enables and are combined into 16-byte DDR3 writes. Reads
//               return the window contents. Both work only while stopped.
// Information words at ADDRESS 80000000h + 4n:
//   0 window base address, 1 H8 fault PC, 2 sub-CPU fault PC,
//   3 skipped SC-55 synthesis frames, 4 MIDI bytes refused while running,
//   5 version, 6 MT-32 partials started late
module synth_host #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire         clk, reset,
    input  wire         io_cyc, io_stb, io_we,
    input  wire [3:2]   io_addr,
    input  wire [3:0]   io_sel,
    input  wire [31:0]  io_wdata,
    output logic        io_ack,
    output logic [31:0] io_rdata,
    input  wire         midi_valid,
    input  wire [7:0]   midi_data,
    output wire         ddr_cyc, ddr_stb, ddr_we,
    output wire [27:4]  ddr_addr,
    output wire [15:0]  ddr_sel,
    output wire [127:0] ddr_wdata,
    input  wire         ddr_stall, ddr_ack,
    input  wire [127:0] ddr_rdata,
    output wire         pcm_valid,
    output wire signed [15:0] pcm_left, pcm_right,
    output logic [2:0]  model,
    output wire [4:0]   voice_slots,
    output wire         la32,
    output wire         running
);
    import memory_map_pkg::SC55_ROM_BASE;
    localparam logic [31:0] ID = 32'h544e5953;
    localparam logic [31:0] VERSION = 32'd2;
    localparam logic [21:4] H8_IMAGE_LINE = 18'h30000;      // 300000h
    localparam logic [21:4] SUB_IMAGE_LINE = 18'h30800;     // 308000h
    localparam logic [21:4] REVERB_IMAGE_LINE = 18'h32000;  // 320000h
    localparam logic [21:4] HEADER_LINE = 18'h3ffff;        // 3FFFF0h
    localparam logic [63:0] HEADER_MAGIC = "MOR684PF";      // "FP486ROM", first byte lowest

    typedef enum logic [3:0] {STOPPED, FLUSH, CLEAR, HEADER_READ, HEADER_WAIT, LOAD_READ, LOAD_WAIT, LOAD_BYTES,
                              RUNNING, STOPPING} state_t;
    state_t state = STOPPED;
    logic run = 1'b0, refused = 1'b0, header_bad = 1'b0;
    // The MT-32 family uses models 4 to 7.
    assign la32 = model[2];
    logic [21:2] address;
    logic info;
    logic [15:0] missed_frames = '0, refused_midi = '0;
    wire [15:0] late_partials;

    // DDR3 requests are answered in order. Count those still outstanding.
    logic [3:0] outstanding = '0;
    wire request_accepted = ddr_stb && !ddr_stall;
    always_ff @(posedge clk)
        if (reset) outstanding <= '0;
        else outstanding <= outstanding + request_accepted - ddr_ack;

    // Upload line buffer.
    logic buffer_valid = 1'b0;
    logic [21:4] buffer_line;
    logic [15:0] buffer_mask;
    // Also holds the line of a read-back and the line that the start sequence
    // copies into the core, both only while no upload is buffered.
    logic [127:0] buffer_data;

    // Cores. Only the selected one leaves reset.
    logic core_reset = 1'b1;
    logic load_valid = 1'b0, load_sub;
    logic [14:0] load_addr;
    logic [7:0] load_data;
    wire rom_valid, rom_ready, frame_missed, h8_fault, sub_fault, la32_halted;
    wire sc55_rom_valid, sc55_midi_ready, sc55_pcm_valid;
    wire la32_rom_valid, la32_midi_ready, la32_pcm_valid;
    wire [21:0] rom_addr, sc55_rom_addr, la32_rom_addr;
    wire [31:0] rom_data;
    wire [12:0] sub_fault_pc;
    wire [23:0] h8_fault_pc;
    wire signed [15:0] sc55_left, sc55_right, la32_left, la32_right;

    // The memories of the selected core: the SC-55's SRAM, H8 on-chip ROM and
    // GP delay memory, or the MT-32's RAM, reverb ROM and reverb delay memory.
    // While the cores are in reset, the host loads the ROM image and clears
    // the other two at the load address. That runs through every address before
    // each start, and the cores clear their own memories with its low bits.
    wire [14:0] ram_address, sc55_ram_address, la32_ram_address;
    wire ram_write, sc55_ram_write, la32_ram_write;
    wire [7:0] ram_wdata, sc55_ram_wdata, la32_ram_wdata, ram_rdata;
    wire [14:2] image_address, sc55_image_address, la32_image_address;
    wire [31:0] image_rdata;
    // Per delay-memory port: write, address, data.
    typedef struct packed {
        logic write;
        logic [13:0] address;
        logic [15:0] data;
    } delay_request_t;
    delay_request_t delay_a, delay_b, sc55_delay, la32_delay_a, la32_delay_b;
    wire [15:0] delay_rdata_a, delay_rdata_b;
    assign {ram_write, ram_address, ram_wdata} = core_reset ? {1'b1, load_addr, 8'h00} :
                                                 la32 ? {la32_ram_write, la32_ram_address, la32_ram_wdata} :
                                                        {sc55_ram_write, sc55_ram_address, sc55_ram_wdata};
    assign image_address = la32 ? la32_image_address : sc55_image_address;
    assign delay_a = core_reset ? {1'b1, load_addr[13:0], 16'h0000} : la32 ? la32_delay_a : sc55_delay;
    // The SC-55 uses port a alone.
    assign delay_b = '{write: la32 && la32_delay_b.write, address: la32_delay_b.address, data: la32_delay_b.data};
    synth_work_ram work_ram (
        .clk, .address(ram_address), .write(ram_write), .wdata(ram_wdata), .rdata(ram_rdata)
    );
    synth_image_ram image_ram (
        .clk, .load(load_valid && !load_sub), .load_address(load_addr), .load_data,
        .address(image_address), .rdata(image_rdata)
    );
    synth_delay_ram delay_ram (
        .clk, .address_a(delay_a.address), .address_b(delay_b.address),
        .write_a(delay_a.write), .write_b(delay_b.write), .wdata_a(delay_a.data), .wdata_b(delay_b.data),
        .rdata_a(delay_rdata_a), .rdata_b(delay_rdata_b)
    );
    wire core_midi_valid = midi_valid && state == RUNNING;
    wire core_midi_ready = la32 ? la32_midi_ready : sc55_midi_ready;
`ifdef NO_SC55
    localparam bit HAS_SC55 = 0;
    assign {sc55_rom_valid, sc55_rom_addr, sc55_midi_ready, sc55_pcm_valid, sc55_left, sc55_right,
            voice_slots, frame_missed, h8_fault, sub_fault, sub_fault_pc, h8_fault_pc,
            sc55_ram_address, sc55_ram_write, sc55_ram_wdata, sc55_image_address} = '0;
    assign sc55_delay = '0;
`else
    localparam bit HAS_SC55 = 1;
    sc55 #(.CLOCK_HZ(CLOCK_HZ)) sc55_synth (
        .clk, .reset(core_reset || la32), .model_select(model[1:0]),
        .midi_valid(core_midi_valid && !la32), .midi_data, .midi_ready(sc55_midi_ready),
        .sub_load_valid(load_valid && load_sub), .load_addr(load_addr[11:0]), .sub_load_data(load_data),
        .ram_address(sc55_ram_address), .ram_write(sc55_ram_write), .ram_wdata(sc55_ram_wdata), .ram_rdata,
        .image_address(sc55_image_address), .image_rdata,
        .delay_address(sc55_delay.address), .delay_write(sc55_delay.write), .delay_wdata(sc55_delay.data),
        .delay_rdata(delay_rdata_a),
        .rom_valid(sc55_rom_valid), .rom_addr(sc55_rom_addr), .rom_ready(rom_ready && !la32), .rom_data,
        .pcm_valid(sc55_pcm_valid), .pcm_ready(1'b1), .pcm_left(sc55_left), .pcm_right(sc55_right),
        .dac_left(), .dac_right(),
        .gp_write(), .gp_addr(), .gp_data(), .voice_slots, .frame_missed,
        .fault(h8_fault), .sub_fault, .sub_fault_pc, .fault_pc(h8_fault_pc)
    );
`endif
`ifdef NO_MT32
    localparam bit HAS_MT32 = 0;
    assign {la32_rom_valid, la32_rom_addr, la32_midi_ready, la32_pcm_valid, la32_left, la32_right,
            la32_halted, late_partials,
            la32_ram_address, la32_ram_write, la32_ram_wdata, la32_image_address} = '0;
    assign {la32_delay_a, la32_delay_b} = '0;
`else
    localparam bit HAS_MT32 = 1;
    mt32 #(.CLOCK_HZ(CLOCK_HZ)) la32_synth (
        .clk, .reset(core_reset || !la32),
        // The MT-32 2.0x has a 128 KiB control ROM and 512 KiB of PCM; the
        // CM-32L, LAPC-I and CM-32LN have 64 KiB and 1 MiB; the MT-32 1.0x
        // has 64 KiB and 512 KiB on the first-generation board.
        .rom_128k(model == 3'd4), .pcm_1mib(model == 3'd5 || model == 3'd6), .gen1(model == 3'd7),
        .rom_valid(la32_rom_valid), .rom_addr(la32_rom_addr), .rom_ready(rom_ready && la32), .rom_data,
        .ram_address(la32_ram_address), .ram_write(la32_ram_write), .ram_wdata(la32_ram_wdata), .ram_rdata,
        .image_address(la32_image_address), .image_rdata,
        .delay_address_a(la32_delay_a.address), .delay_address_b(la32_delay_b.address),
        .delay_write_a(la32_delay_a.write), .delay_write_b(la32_delay_b.write),
        .delay_wdata_a(la32_delay_a.data), .delay_wdata_b(la32_delay_b.data), .delay_rdata_a, .delay_rdata_b,
        .midi_valid(core_midi_valid && la32), .midi_data, .midi_ready(la32_midi_ready),
        .sample_valid(la32_pcm_valid), .sample_left(la32_left), .sample_right(la32_right),
        .sample_start(), .halted(la32_halted), .late_partials
    );
`endif
    assign rom_valid = la32 ? la32_rom_valid : sc55_rom_valid;
    assign rom_addr = la32 ? la32_rom_addr : sc55_rom_addr;
    assign pcm_valid = la32 ? la32_pcm_valid : sc55_pcm_valid;
    assign pcm_left = la32 ? la32_left : sc55_left;
    assign pcm_right = la32 ? la32_right : sc55_right;
    wire cpu_fault = la32 ? la32_halted : h8_fault;
    assign running = state == RUNNING;

    logic clear_cache = 1'b0;
    wire cache_busy, fill_stb;
    wire [21:4] fill_line;
    synth_rom_cache cache (
        .clk, .reset, .clear(clear_cache), .busy(cache_busy),
        .rom_valid, .rom_addr(rom_addr[21:2]), .rom_ready, .rom_data,
        .fill_stb, .fill_line, .fill_stall(ddr_stall),
        // Only the cache has requests outstanding while running or stopping.
        .fill_ack(ddr_ack && (state == RUNNING || state == STOPPING)),
        .fill_data(ddr_rdata)
    );

    // DDR3 requests from the loader, the upload buffer and read-back.
    logic own_stb = 1'b0, own_we;
    logic [21:4] own_line;
    wire cache_owns = state == RUNNING;
    assign ddr_stb = cache_owns ? fill_stb : own_stb;
    assign ddr_we = !cache_owns && own_we;
    assign ddr_addr = SC55_ROM_BASE | 24'(cache_owns ? fill_line : own_line);
    assign ddr_sel = !cache_owns && own_we ? buffer_mask : 16'hffff;
    assign ddr_wdata = buffer_data;
    assign ddr_cyc = ddr_stb || outstanding != 0;

    // I/O accesses.
    typedef enum logic [2:0] {IO_IDLE, IO_FLUSH, IO_WRITE, IO_READ_WAIT, IO_READ, IO_READ_DATA} io_state_t;
    io_state_t io_state = IO_IDLE;
    wire io_access = io_cyc && io_stb && !io_ack && io_state == IO_IDLE;
    // The request is held from STB until its ACK.
    logic request_we;
    logic [3:0] request_sel;
    logic [31:0] request_data;
    wire stopped = state == STOPPED;
    wire [15:0] lane_mask = {12'b0, request_sel} << {address[3:2], 2'b00};
    logic [31:0] info_word;
    always_comb begin
        case (address[4:2])
            3'd0: info_word = {4'b0, SC55_ROM_BASE, 4'b0};
            3'd1: info_word = {8'b0, h8_fault_pc};
            3'd2: info_word = {19'b0, sub_fault_pc};
            3'd3: info_word = {16'b0, missed_frames};
            3'd4: info_word = {16'b0, refused_midi};
            3'd5: info_word = VERSION;
            3'd6: info_word = {16'b0, late_partials};
            default: info_word = '0;
        endcase
    end
    wire [9:0] status = {sub_fault && !la32, cpu_fault, header_bad, refused,
                         state != STOPPED && state != RUNNING, state == RUNNING, model, run};
    // Line buffer flushes start from the I/O sequencer and the start sequence.
    wire flush_needed = buffer_valid;

    // Load sequence: 2048 H8 lines then, on Mk II and ST, 256 sub-CPU lines;
    // or 2048 reverb ROM lines.
    logic [11:0] load_line;
    logic [3:0] load_byte;
    wire load_last_line = load_line == (model == 0 || la32 ? 12'd2047 : 12'd2303);
    wire load_in_sub = load_line[11];
    wire [21:4] load_source = la32 ? REVERB_IMAGE_LINE + 18'(load_line[10:0]) :
                              load_in_sub ? SUB_IMAGE_LINE + 18'(load_line[7:0]) : H8_IMAGE_LINE + 18'(load_line[10:0]);
    // The header names the model in the byte after the magic.
    wire header_match = (la32 ? HAS_MT32 : HAS_SC55) &&
                        ddr_rdata[63:0] == HEADER_MAGIC && ddr_rdata[71:64] == 8'(model);

    always_ff @(posedge clk) begin
        load_valid <= 1'b0;
        clear_cache <= 1'b0;
        if (missed_frames != '1 && frame_missed && state == RUNNING) missed_frames <= missed_frames + 1'b1;
        if (refused_midi != '1 && core_midi_valid && !core_midi_ready) refused_midi <= refused_midi + 1'b1;
        if (reset) begin
            state <= STOPPED;
            io_state <= IO_IDLE;
            io_ack <= 1'b0;
            run <= 1'b0;
            model <= HAS_SC55 ? 3'd0 : 3'd4;
            refused <= 1'b0;
            header_bad <= 1'b0;
            core_reset <= 1'b1;
            own_stb <= 1'b0;
            buffer_valid <= 1'b0;
            address <= '0;
            info <= 1'b0;
            missed_frames <= '0;
            refused_midi <= '0;
        end else begin
            io_ack <= 1'b0;
            if (own_stb && !ddr_stall && !cache_owns)
                own_stb <= 1'b0;

            // Start and stop.
            case (state)
                STOPPED: if (run && io_state == IO_IDLE) state <= FLUSH;
                FLUSH: if (!flush_needed && !own_stb && outstanding == 0) begin
                    clear_cache <= 1'b1;
                    load_line <= '0;
                    state <= CLEAR;
                end else if (flush_needed && !own_stb) begin
                    own_stb <= 1'b1;
                    own_we <= 1'b1;
                    own_line <= buffer_line;
                    buffer_valid <= 1'b0;
                end
                CLEAR: if (!clear_cache && !cache_busy) state <= HEADER_READ;
                HEADER_READ: begin
                    own_stb <= 1'b1;
                    own_we <= 1'b0;
                    own_line <= HEADER_LINE;
                    state <= HEADER_WAIT;
                end
                HEADER_WAIT: if (ddr_ack) begin
                    if (header_match) begin
                        state <= LOAD_READ;
                    end else begin
                        header_bad <= 1'b1;
                        run <= 1'b0;
                        state <= STOPPED;
                    end
                end
                LOAD_READ: if (!run) begin
                    state <= STOPPING;
                end else begin
                    own_stb <= 1'b1;
                    own_we <= 1'b0;
                    own_line <= load_source;
                    state <= LOAD_WAIT;
                end
                LOAD_WAIT: if (ddr_ack) begin
                    buffer_data <= ddr_rdata;
                    load_byte <= '0;
                    state <= LOAD_BYTES;
                end
                LOAD_BYTES: begin
                    load_valid <= 1'b1;
                    load_sub <= load_in_sub;
                    load_addr <= load_in_sub ? {3'b0, load_line[7:0], load_byte} : {load_line[10:0], load_byte};
                    load_data <= buffer_data[7:0];
                    buffer_data <= buffer_data >> 8;
                    load_byte <= load_byte + 1'b1;
                    if (&load_byte) begin
                        load_line <= load_line + 1'b1;
                        if (load_last_line) begin
                            state <= RUNNING;
                        end else begin
                            state <= LOAD_READ;
                        end
                    end
                end
                RUNNING: begin
                    // The last load byte reaches the core one clock before reset ends.
                    if (!load_valid) core_reset <= 1'b0;
                    if (!run) begin
                        core_reset <= 1'b1;
                        state <= STOPPING;
                    end
                end
                STOPPING: if (outstanding == 0 && !cache_busy) state <= STOPPED;
                default: state <= STOPPED;
            endcase

            // I/O.
            case (io_state)
                IO_IDLE: if (io_access) begin
                    {request_we, request_sel, request_data} <= {io_we, io_sel, io_wdata};
                    case (io_addr)
                        2'd0: begin
                            io_rdata <= ID;
                            io_ack <= 1'b1;
                        end
                        2'd1: begin
                            io_rdata <= {20'b0, !HAS_MT32, !HAS_SC55, status};
                            if (io_we && io_sel[0]) begin
                                run <= io_wdata[0];
                                // Model 3 does not exist and selects the SC-55 ST.
                                if (stopped) model <= io_wdata[3:1] == 3'd3 ? 3'd2 : io_wdata[3:1];
                                if (io_wdata[7]) begin
                                    refused <= 1'b0;
                                    header_bad <= 1'b0;
                                end
                            end
                            io_ack <= 1'b1;
                        end
                        2'd2: begin
                            io_rdata <= {info, 9'b0, address, 2'b0};
                            if (io_we) begin
                                if (io_sel[0]) address[7:2] <= io_wdata[7:2];
                                if (io_sel[1]) address[15:8] <= io_wdata[15:8];
                                if (io_sel[2]) address[21:16] <= io_wdata[21:16];
                                if (io_sel[3]) info <= io_wdata[31];
                            end
                            io_ack <= 1'b1;
                        end
                        default: if (info) begin
                            io_rdata <= info_word;
                            address <= address + 1'b1;
                            io_ack <= 1'b1;
                        end else if (!stopped || run) begin
                            if (io_we) refused <= 1'b1;
                            io_rdata <= '1;
                            address <= address + 1'b1;
                            io_ack <= 1'b1;
                        end else if (io_we) begin
                            io_state <= buffer_valid && buffer_line != address[21:4] ? IO_FLUSH : IO_WRITE;
                        end else begin
                            io_state <= buffer_valid ? IO_FLUSH : IO_READ_WAIT;
                        end
                    endcase
                end
                // Write out the buffered line before the access continues.
                IO_FLUSH: if (!own_stb) begin
                    own_stb <= 1'b1;
                    own_we <= 1'b1;
                    own_line <= buffer_line;
                    buffer_valid <= 1'b0;
                    io_state <= request_we ? IO_WRITE : IO_READ_WAIT;
                end
                IO_WRITE: if (!own_stb) begin
                    buffer_line <= address[21:4];
                    buffer_mask <= (buffer_valid ? buffer_mask : 16'b0) | lane_mask;
                    for (int lane = 0; lane < 16; lane++)
                        if (lane_mask[lane])
                            buffer_data[8 * lane +: 8] <= request_data[8 * (lane % 4) +: 8];
                    buffer_valid <= 1'b1;
                    address <= address + 1'b1;
                    io_ack <= 1'b1;
                    io_state <= IO_IDLE;
                end
                IO_READ_WAIT: if (!own_stb && outstanding == 0) begin
                    own_stb <= 1'b1;
                    own_we <= 1'b0;
                    own_line <= address[21:4];
                    io_state <= IO_READ;
                end
                IO_READ: if (ddr_ack) begin
                    buffer_data <= ddr_rdata;
                    io_state <= IO_READ_DATA;
                end
                default: begin
                    io_rdata <= buffer_data[32 * address[3:2] +: 32];
                    address <= address + 1'b1;
                    io_ack <= 1'b1;
                    io_state <= IO_IDLE;
                end
            endcase
            // A full line goes out as soon as it is complete.
            if (io_state == IO_IDLE && !io_access && buffer_valid && &buffer_mask && !own_stb && stopped) begin
                own_stb <= 1'b1;
                own_we <= 1'b1;
                own_line <= buffer_line;
                buffer_valid <= 1'b0;
            end
        end
    end
endmodule
