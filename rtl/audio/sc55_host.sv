// Runs the SC-55 from the ROM window at E000000 in DDR3. The host uploads the
// packed ROM image through the I/O ports while the SC-55 is stopped, then sets
// RUN. The start sequence clears the ROM caches, copies the H8 and, for Mk II
// and ST, the sub-CPU on-chip ROM images from the window into the core, and
// releases reset. MIDI bytes reach the SC-55 only while it runs.
//
// I/O registers, 32 bits wide at 530h:
//   530h  read  ID, "SC55"
//   534h  read  STATUS: 0 RUN, 2:1 model, 3 running, 4 loading, 5 H8 fault,
//               6 sub-CPU fault, 7 write refused while not stopped
//         write CONTROL: 0 RUN, 2:1 model (0 Mk I, 1 Mk II, 2 ST), 7 clears bit 7
//   538h  ADDRESS: byte offset in the window for DATA, bits 21:2. With bit 31
//               set, DATA reads the information words below instead.
//   53Ch  DATA: each access moves ADDRESS on by four bytes. Writes use the
//               byte enables and are combined into 16-byte DDR3 writes. Reads
//               return the window contents. Both work only while stopped.
// Information words at ADDRESS 80000000h + 4n:
//   0 window base address, 1 H8 fault PC, 2 sub-CPU fault PC,
//   3 skipped synthesis frames, 4 MIDI bytes refused while running, 5 version
module sc55_host #(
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
    output logic [1:0]  model,
    output wire [4:0]   voice_slots,
    output wire         running
);
    import memory_map_pkg::SC55_ROM_BASE;
    localparam logic [31:0] ID = 32'h35354353;
    localparam logic [31:0] VERSION = 32'd1;
    localparam logic [21:4] H8_IMAGE_LINE = 18'h30000;    // 300000h
    localparam logic [21:4] SUB_IMAGE_LINE = 18'h30800;   // 308000h

    typedef enum logic [2:0] {STOPPED, FLUSH, CLEAR, LOAD_READ, LOAD_WAIT, LOAD_BYTES, RUNNING, STOPPING} state_t;
    state_t state = STOPPED;
    logic run = 1'b0, refused = 1'b0;
    logic [21:2] address;
    logic info;
    logic [15:0] missed_frames = '0, refused_midi = '0;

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
    logic [127:0] buffer_data;

    // Core.
    logic core_reset = 1'b1;
    logic load_valid = 1'b0, load_sub;
    logic [14:0] load_addr;
    logic [7:0] load_data;
    wire rom_valid, rom_ready, core_midi_ready, frame_missed, h8_fault, sub_fault;
    wire [21:0] rom_addr;
    wire [31:0] rom_data;
    wire [12:0] sub_fault_pc;
    wire [23:0] h8_fault_pc;
    wire core_midi_valid = midi_valid && state == RUNNING;
    sc55 #(.CLOCK_HZ(CLOCK_HZ)) synth (
        .clk, .reset(core_reset), .model_select(model),
        .midi_valid(core_midi_valid), .midi_data, .midi_ready(core_midi_ready),
        .irom_load_valid(load_valid), .irom_load_sub(load_sub), .irom_load_addr(load_addr),
        .irom_load_data(load_data),
        .rom_valid, .rom_addr, .rom_ready, .rom_data,
        .pcm_valid, .pcm_ready(1'b1), .pcm_left, .pcm_right, .dac_left(), .dac_right(),
        .gp_write(), .gp_addr(), .gp_data(), .voice_slots, .frame_missed,
        .fault(h8_fault), .sub_fault, .sub_fault_pc, .fault_pc(h8_fault_pc)
    );
    assign running = state == RUNNING;

    logic clear_cache = 1'b0;
    wire cache_busy, fill_stb;
    wire [21:4] fill_line;
    sc55_rom_cache cache (
        .clk, .reset, .clear(clear_cache), .busy(cache_busy),
        .rom_valid, .rom_addr, .rom_ready, .rom_data,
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
    logic [127:0] line_word;
    logic [31:0] info_word;
    always_comb begin
        case (address[4:2])
            3'd0: info_word = {4'b0, SC55_ROM_BASE, 4'b0};
            3'd1: info_word = {8'b0, h8_fault_pc};
            3'd2: info_word = {19'b0, sub_fault_pc};
            3'd3: info_word = {16'b0, missed_frames};
            3'd4: info_word = {16'b0, refused_midi};
            3'd5: info_word = VERSION;
            default: info_word = '0;
        endcase
    end
    wire [7:0] status = {refused, sub_fault, h8_fault, state != STOPPED && state != RUNNING,
                         state == RUNNING, model, run};
    // Line buffer flushes start from the I/O sequencer and the start sequence.
    wire flush_needed = buffer_valid;

    // Load sequence.
    logic [11:0] load_line;   // 2048 H8 lines then 256 sub-CPU lines
    logic [3:0] load_byte;
    logic [127:0] load_buffer;
    wire load_last_line = load_line == (model == 0 ? 12'd2047 : 12'd2303);
    wire load_in_sub = load_line[11];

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
            model <= '0;
            refused <= 1'b0;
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
                CLEAR: if (!clear_cache && !cache_busy) state <= LOAD_READ;
                LOAD_READ: if (!run) begin
                    state <= STOPPING;
                end else begin
                    own_stb <= 1'b1;
                    own_we <= 1'b0;
                    own_line <= load_in_sub ? SUB_IMAGE_LINE + 18'(load_line[7:0]) : H8_IMAGE_LINE + 18'(load_line[10:0]);
                    state <= LOAD_WAIT;
                end
                LOAD_WAIT: if (ddr_ack) begin
                    load_buffer <= ddr_rdata;
                    load_byte <= '0;
                    state <= LOAD_BYTES;
                end
                LOAD_BYTES: begin
                    load_valid <= 1'b1;
                    load_sub <= load_in_sub;
                    load_addr <= load_in_sub ? {3'b0, load_line[7:0], load_byte} : {load_line[10:0], load_byte};
                    load_data <= load_buffer[8 * load_byte +: 8];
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
                            io_rdata <= {24'b0, status};
                            if (io_we && io_sel[0]) begin
                                run <= io_wdata[0];
                                if (stopped) model <= io_wdata[2:1] == 2'd3 ? 2'd2 : io_wdata[2:1];
                                if (io_wdata[7]) refused <= 1'b0;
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
                    line_word <= ddr_rdata;
                    io_state <= IO_READ_DATA;
                end
                default: begin
                    io_rdata <= line_word[32 * address[3:2] +: 32];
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
