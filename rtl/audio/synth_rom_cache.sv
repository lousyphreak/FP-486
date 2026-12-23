// SPDX-License-Identifier: GPL-2.0-or-later
//
// Serves the active synth's ROM port from two block RAM caches over the 4 MiB
// ROM image in external memory. Reads below 0x300000 (SC-55 wave ROMs, MT-32 family PCM)
// and reads above it (SC-55 programs, MT-32 family control ROM) each use a
// 16 KiB two-way cache of 16-byte lines, one memory read per line. Each way
// keeps both caches in 1024 words of 144 bits, the line, its tag and a valid
// bit, which fills four 1024 x 36 RAMB36 tiles; the top address bit selects
// the cache. A hit answers two clocks after the request appears. A miss
// reads its line, fills the least recently used way and looks the request up
// again, so it answers three clocks after the line arrives. The requester
// holds rom_valid and rom_addr until rom_ready.
//
// The set index is the low nine line-address bits XORed with the tag. The
// LA32's partials loop over samples that start at aligned PCM addresses, and
// a plain index put them all in a few sets: 32-voice polyphony then missed
// 220,000 times a second, against 2,600 with the folded index.
module synth_rom_cache (
    input  wire         clk, reset,
    // Invalidates every line. busy stays high until all sets are cleared.
    input  wire         clear,
    output wire         busy,
    // No request in progress and no line outstanding.
    output wire         idle,
    input  wire         rom_valid,
    // The 32-bit word to read.
    input  wire [21:2]  rom_addr,
    output wire         rom_ready,
    output wire [31:0]  rom_data,
    output wire         fill_stb,
    output wire [21:4]  fill_line,
    input  wire         fill_stall, fill_ack,
    input  wire [127:0] fill_data
);
    typedef enum logic [2:0] {CLEAR, IDLE, LOOKUP, RESPOND, MISS_WAIT} state_t;
    state_t state = CLEAR;
    logic [9:0] clear_set = '0;
    logic [21:2] request;
    // The cache in bit 9, then the folded set index.
    function automatic logic [9:0] set_of(input logic [21:4] line);
        return {line[21:20] == 2'b11, line[12:4] ^ line[21:13]};
    endfunction
    wire [9:0] request_set = set_of(request[21:4]);
    wire [8:0] request_tag = request[21:13];

    // Entry: valid, tag, six unused bits, then the line in bits 127:0.
    localparam int ENTRY = 144;
    logic [31:0] word [0:1];
    logic hit [0:1];
    logic victim, miss_sent;
    wire fill = state == MISS_WAIT && fill_ack;
    wire [9:0] write_set = state == CLEAR ? clear_set : request_set;
    wire [ENTRY-1:0] write_entry = {state != CLEAR, request_tag, 6'b0, fill_data};
    for (genvar w = 0; w < 2; w++) begin : ways
        (* ram_style = "block" *) logic [ENTRY-1:0] memory [0:1023];
        logic [ENTRY-1:0] entry;
        always_ff @(posedge clk) begin
            entry <= memory[set_of(rom_addr[21:4])];
            if (state == CLEAR || (fill && victim == (w != 0)))
                memory[write_set] <= write_entry;
        end
        always_ff @(posedge clk) begin
            hit[w] <= entry[143] && entry[142:134] == request_tag;
            word[w] <= entry[32 * request[3:2] +: 32];
        end
    end

    // The way most recently used in each set.
    (* ram_style = "distributed" *) logic recent [0:1023];
    always_ff @(posedge clk) if (busy || rom_ready) recent[write_set] <= !busy && hit[1];

    assign busy = state == CLEAR;
    assign idle = state == IDLE;
    assign rom_ready = state == RESPOND && (hit[0] || hit[1]);
    assign rom_data = hit[1] ? word[1] : word[0];
    assign fill_stb = state == MISS_WAIT && !miss_sent;
    assign fill_line = request[21:4];

    always_ff @(posedge clk) begin
        if (reset || clear) begin
            state <= CLEAR;
            clear_set <= '0;
        end else begin
            case (state)
                CLEAR: begin
                    clear_set <= clear_set + 1'b1;
                    if (&clear_set) state <= IDLE;
                end
                IDLE: begin
                    request <= rom_addr;
                    if (rom_valid) state <= LOOKUP;
                end
                LOOKUP: state <= RESPOND;
                RESPOND: begin
                    victim <= !recent[write_set];
                    miss_sent <= 1'b0;
                    state <= rom_ready ? IDLE : MISS_WAIT;
                end
                MISS_WAIT: begin
                    if (!fill_stall) miss_sent <= 1'b1;
                    if (fill_ack) state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
