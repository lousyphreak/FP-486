// SPDX-License-Identifier: GPL-2.0-or-later
//
// The Roland SC-55 (Mk I, Mk II, ST) and MT-32 family (MT-32 with firmware
// 1.0x or 2.0x, CM-32L or LAPC-I, CM-32LN) as one self-contained device: MIDI
// bytes in, 16-bit stereo samples out, and a read port for the ROM image.
// Nothing in here depends on the board. docs/synth-core.md describes how to
// use it.
//
// One synth runs at a time. Both share the work RAM, the on-chip ROM image,
// the delay memory and the ROM caches. Raising run clears the ROM caches,
// checks the image's header against model, clears the memories, copies the
// on-chip ROMs (SC-55) or the reverb ROM (MT-32 family) from the image into
// block RAM and starts the synth.
//
// Image layouts. SC-55: wave ROMs from 0, H8 on-chip ROM at 300000h, sub-CPU
// ROM at 308000h, program ROM at 340000h. MT-32 family: PCM ROM from 0,
// control ROM at 300000h, reverb ROM at 320000h. Both: the last 16 bytes hold
// HEADER_MAGIC and the model number.
//
// Models: 0 SC-55 Mk I, 1 SC-55 Mk II, 2 SC-55 ST, 4 MT-32 (firmware 2.0x),
// 5 CM-32L and LAPC-I, 6 CM-32LN, 7 first-generation MT-32 (firmware 1.0x).
module synth_core #(
    // At least 72 MHz with the SC-55, 50 MHz without.
    parameter int CLOCK_HZ = 100_000_000,
    // Cores to include. A model of an omitted one is refused as image_bad.
    parameter bit SC55 = 1,
    parameter bit MT32 = 1,
    // The image's bytes at 3FFFF0h, the first one lowest: "FP486ROM".
    parameter logic [63:0] HEADER_MAGIC = "MOR684PF"
) (
    input  wire         clk, reset,
    // Hold run while the synth should play. model may change only while idle
    // is high and run is low. When run falls, the synth stops, its last ROM
    // read completes and idle rises. image_bad is high instead of running
    // when the image is for another model, until run falls.
    input  wire         run,
    input  wire [2:0]   model,
    output wire         idle, running, image_bad,
    // The byte is taken on a clock with both high. midi_ready is low unless
    // the synth is running.
    input  wire         midi_valid,
    input  wire [7:0]   midi_data,
    output wire         midi_ready,
    // Reads one 16-byte line of the ROM image at a time. rom_read is high
    // until a clock without rom_stall, which accepts the read. rom_ack
    // returns the line, the lowest address in bits 7:0, after any number of
    // clocks. rom_ack is ignored while no read is outstanding.
    output wire         rom_read,
    output wire [21:4]  rom_line,
    input  wire         rom_stall, rom_ack,
    input  wire [127:0] rom_data,
    // One stereo sample per clock with pcm_valid, at the synth's own rate:
    // 64 kHz on Mk I, 48 MHz / (25 * (voice_slots + 2)) on Mk II and ST,
    // 32 kHz on the MT-32 family.
    output wire         pcm_valid,
    output wire signed [15:0] pcm_left, pcm_right,
    output wire [4:0]   voice_slots,
    // Diagnostics. cpu_fault is an illegal instruction in the H8 or 8098,
    // sub_fault one in the SC-55's sub-CPU. frame_missed marks a skipped
    // SC-55 synthesis frame. late_partials counts MT-32 partials that ran
    // late since the start.
    output wire         cpu_fault, sub_fault,
    output wire [23:0]  h8_fault_pc,
    output wire [12:0]  sub_fault_pc,
    output wire         frame_missed,
    output wire [15:0]  late_partials
);
    typedef enum logic [2:0] {STOPPED, CLEAR, HEADER, LOAD_READ, LOAD_BYTES, RUNNING, STOPPING, REFUSED} state_t;
    state_t state = STOPPED;
    assign idle = state == STOPPED;
    assign running = state == RUNNING;
    assign image_bad = state == REFUSED;
    // The MT-32 family uses models 4 to 7.
    wire la32 = model[2];

    // Cores. Only the selected one leaves reset.
    logic core_reset = 1'b1;
    logic load_valid = 1'b0, load_sub;
    logic [14:0] load_addr;
    logic [7:0] load_data;
    // ROM reads of the selected core, or of the start sequence in reset.
    wire word_valid, word_ready;
    wire [21:2] word_addr;
    wire [31:0] word_data;
    wire sc55_rom_valid, sc55_midi_ready, sc55_pcm_valid, sc55_missed, h8_fault, sc55_sub_fault;
    wire la32_rom_valid, la32_midi_ready, la32_pcm_valid, la32_halted;
    wire [21:0] sc55_rom_addr, la32_rom_addr;
    wire signed [15:0] sc55_left, sc55_right, la32_left, la32_right;

    // The memories of the selected core: the SC-55's SRAM, H8 on-chip ROM and
    // GP delay memory, or the MT-32's RAM, reverb ROM and reverb delay memory.
    // While the cores are in reset, the start sequence loads the ROM image and
    // clears the other two at the load address. That runs through every
    // address, and the cores clear their own memories with its low bits.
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

    wire core_midi_valid = midi_valid && running;
    assign midi_ready = running && (la32 ? la32_midi_ready : sc55_midi_ready);
    if (SC55) begin : gs
        sc55 #(.CLOCK_HZ(CLOCK_HZ)) synth (
            .clk, .reset(core_reset || la32), .model_select(model[1:0]),
            .midi_valid(core_midi_valid && !la32), .midi_data, .midi_ready(sc55_midi_ready),
            .sub_load_valid(load_valid && load_sub), .load_addr(load_addr[11:0]), .sub_load_data(load_data),
            .ram_address(sc55_ram_address), .ram_write(sc55_ram_write), .ram_wdata(sc55_ram_wdata), .ram_rdata,
            .image_address(sc55_image_address), .image_rdata,
            .delay_address(sc55_delay.address), .delay_write(sc55_delay.write), .delay_wdata(sc55_delay.data),
            .delay_rdata(delay_rdata_a),
            .rom_valid(sc55_rom_valid), .rom_addr(sc55_rom_addr), .rom_ready(word_ready && !la32), .rom_data(word_data),
            .pcm_valid(sc55_pcm_valid), .pcm_ready(1'b1), .pcm_left(sc55_left), .pcm_right(sc55_right),
            .dac_left(), .dac_right(),
            .gp_write(), .gp_addr(), .gp_data(), .voice_slots, .frame_missed(sc55_missed),
            .fault(h8_fault), .sub_fault(sc55_sub_fault), .sub_fault_pc, .fault_pc(h8_fault_pc)
        );
    end else begin : no_gs
        assign {sc55_rom_valid, sc55_rom_addr, sc55_midi_ready, sc55_pcm_valid, sc55_left, sc55_right,
                voice_slots, sc55_missed, h8_fault, sc55_sub_fault, sub_fault_pc, h8_fault_pc,
                sc55_ram_address, sc55_ram_write, sc55_ram_wdata, sc55_image_address} = '0;
        assign sc55_delay = '0;
    end
    if (MT32) begin : la
        mt32 #(.CLOCK_HZ(CLOCK_HZ)) synth (
            .clk, .reset(core_reset || !la32),
            // The MT-32 2.0x has a 128 KiB control ROM and 512 KiB of PCM; the
            // CM-32L, LAPC-I and CM-32LN have 64 KiB and 1 MiB; the MT-32 1.0x
            // has 64 KiB and 512 KiB on the first-generation board.
            .rom_128k(model == 3'd4), .pcm_1mib(model == 3'd5 || model == 3'd6), .gen1(model == 3'd7),
            .rom_valid(la32_rom_valid), .rom_addr(la32_rom_addr), .rom_ready(word_ready && la32), .rom_data(word_data),
            .ram_address(la32_ram_address), .ram_write(la32_ram_write), .ram_wdata(la32_ram_wdata), .ram_rdata,
            .image_address(la32_image_address), .image_rdata,
            .delay_address_a(la32_delay_a.address), .delay_address_b(la32_delay_b.address),
            .delay_write_a(la32_delay_a.write), .delay_write_b(la32_delay_b.write),
            .delay_wdata_a(la32_delay_a.data), .delay_wdata_b(la32_delay_b.data), .delay_rdata_a, .delay_rdata_b,
            .midi_valid(core_midi_valid && la32), .midi_data, .midi_ready(la32_midi_ready),
            .sample_valid(la32_pcm_valid), .sample_left(la32_left), .sample_right(la32_right),
            .sample_start(), .halted(la32_halted), .late_partials
        );
    end else begin : no_la
        assign {la32_rom_valid, la32_rom_addr, la32_midi_ready, la32_pcm_valid, la32_left, la32_right,
                la32_halted, late_partials,
                la32_ram_address, la32_ram_write, la32_ram_wdata, la32_image_address} = '0;
        assign {la32_delay_a, la32_delay_b} = '0;
    end
    assign pcm_valid = la32 ? la32_pcm_valid : sc55_pcm_valid;
    assign pcm_left = la32 ? la32_left : sc55_left;
    assign pcm_right = la32 ? la32_right : sc55_right;
    assign cpu_fault = la32 ? la32_halted : h8_fault;
    assign sub_fault = !la32 && sc55_sub_fault;
    assign frame_missed = running && sc55_missed;

    // The start sequence reads the header's three words, then the on-chip
    // ROMs: the H8's 32 KiB and, on Mk II and ST, the sub-CPU's 4 KiB that
    // follow them in the image, or the 32 KiB reverb ROM.
    logic [15:0] load_count;
    logic [31:0] load_word;
    wire start_reads = state == HEADER || state == LOAD_READ;
    wire [21:2] start_addr = state == HEADER ? {18'h3ffff, load_count[3:2]} : {la32 ? 6'h32 : 6'h30, load_count[15:2]};
    wire load_last = load_count == (model == 0 || la32 ? 16'h7fff : 16'h8fff);
    logic header_match;
    always_comb
        case (load_count[3:2])
            2'd0: header_match = word_data == HEADER_MAGIC[31:0];
            2'd1: header_match = word_data == HEADER_MAGIC[63:32];
            default: header_match = word_data[7:0] == 8'(model) && (la32 ? MT32 : SC55);
        endcase

    assign word_valid = core_reset ? start_reads : la32 ? la32_rom_valid : sc55_rom_valid;
    assign word_addr = core_reset ? start_addr : la32 ? la32_rom_addr[21:2] : sc55_rom_addr[21:2];
    logic clear_cache = 1'b0;
    wire cache_busy, cache_idle;
    synth_rom_cache cache (
        .clk, .reset, .clear(clear_cache), .busy(cache_busy), .idle(cache_idle),
        .rom_valid(word_valid), .rom_addr(word_addr), .rom_ready(word_ready), .rom_data(word_data),
        .fill_stb(rom_read), .fill_line(rom_line), .fill_stall(rom_stall), .fill_ack(rom_ack), .fill_data(rom_data)
    );

    always_ff @(posedge clk) begin
        load_valid <= 1'b0;
        clear_cache <= 1'b0;
        if (reset) begin
            state <= STOPPED;
            core_reset <= 1'b1;
        end else begin
            case (state)
                STOPPED: if (run) begin
                    clear_cache <= 1'b1;
                    load_count <= '0;
                    state <= CLEAR;
                end
                CLEAR: if (!clear_cache && !cache_busy) state <= HEADER;
                HEADER: if (word_ready) begin
                    load_count <= load_count + 16'd4;
                    if (!header_match) state <= REFUSED;
                    else if (load_count[3:2] == 2'd2) begin
                        load_count <= '0;
                        state <= LOAD_READ;
                    end
                end
                LOAD_READ: if (word_ready) begin
                    load_word <= word_data;
                    state <= LOAD_BYTES;
                end
                LOAD_BYTES: begin
                    load_valid <= 1'b1;
                    load_sub <= load_count[15];
                    load_addr <= load_count[14:0];
                    load_data <= load_word[7:0];
                    load_word <= load_word >> 8;
                    load_count <= load_count + 1'b1;
                    if (&load_count[1:0]) state <= !run ? STOPPING : load_last ? RUNNING : LOAD_READ;
                end
                RUNNING: begin
                    // The last load byte reaches the core one clock before reset ends.
                    if (!load_valid) core_reset <= 1'b0;
                    if (!run) begin
                        core_reset <= 1'b1;
                        state <= STOPPING;
                    end
                end
                // The core is in reset, so the cache gets no new request.
                STOPPING: if (cache_idle) state <= STOPPED;
                default: if (!run) state <= STOPPED;    // REFUSED
            endcase
        end
    end
endmodule
