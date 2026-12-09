// Serves the active synth's ROM port from two block RAM caches over the 4 MiB
// window in DDR3. Reads below 0x300000 (SC-55 wave ROMs, MT-32 family PCM)
// and reads above it (SC-55 programs, MT-32 family control ROM) each use a
// 16 KiB two-way cache of 16-byte lines, one DDR3 read per line. Each way is
// 512 words of 144 bits: the line, its tag and a valid bit, so a way fills
// two 512 x 72 RAMB36 tiles. A hit answers two clocks after the request
// appears. A miss reads its line, fills the least recently used way and
// answers the clock after the line arrives.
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
    input  wire         rom_valid,
    // The 32-bit word to read.
    input  wire [21:2]  rom_addr,
    output wire         rom_ready,
    output logic [31:0] rom_data,
    output wire         fill_stb,
    output wire [21:4]  fill_line,
    input  wire         fill_stall, fill_ack,
    input  wire [127:0] fill_data
);
    localparam int SETS = 512;
    typedef enum logic [2:0] {CLEAR, IDLE, LOOKUP, RESPOND, MISS_REQUEST, MISS_WAIT} state_t;
    state_t state = CLEAR;
    logic [8:0] clear_set = '0;
    logic [21:2] request;
    wire [8:0] request_set = request[12:4] ^ request[21:13];
    wire [8:0] request_tag = request[21:13];
    wire request_code = request[21:20] == 2'b11;

    // Entry: valid, tag, then the line in bits 127:0.
    localparam int ENTRY = 144;
    wire start = state == IDLE && rom_valid;
    wire [8:0] read_set = rom_addr[12:4] ^ rom_addr[21:13];
    logic [ENTRY-1:0] entry [0:1][0:1];   // [cache][way] read data
    logic write_enable [0:1][0:1];
    logic [8:0] write_set;
    logic [ENTRY-1:0] write_entry;
    for (genvar c = 0; c < 2; c++) begin : caches
        for (genvar w = 0; w < 2; w++) begin : ways
            (* ram_style = "block" *) logic [ENTRY-1:0] memory [0:SETS-1];
            always_ff @(posedge clk) begin
                if (start)
                    entry[c][w] <= memory[read_set];
                if (write_enable[c][w])
                    memory[write_set] <= write_entry;
            end
        end
    end
    logic recent [0:1][0:SETS-1];   // way most recently used in each set

    wire [ENTRY-1:0] way0 = entry[request_code][0], way1 = entry[request_code][1];
    wire hit0 = way0[143] && way0[142:134] == request_tag;
    wire hit1 = way1[143] && way1[142:134] == request_tag;
    wire [127:0] hit_line = hit1 ? way1[127:0] : way0[127:0];
    logic victim;

    assign busy = state == CLEAR;
    assign rom_ready = state == RESPOND;
    assign fill_stb = state == MISS_REQUEST;
    assign fill_line = request[21:4];

    always_comb begin
        write_set = state == CLEAR ? clear_set : request_set;
        write_entry = state == CLEAR ? '0 : {1'b1, request_tag, 6'b0, fill_data};
        for (int c = 0; c < 2; c++)
            for (int w = 0; w < 2; w++)
                write_enable[c][w] = state == CLEAR ||
                                     (state == MISS_WAIT && fill_ack && request_code == (c != 0) && victim == (w != 0));
    end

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
                IDLE: if (rom_valid) begin
                    request <= rom_addr;
                    state <= LOOKUP;
                end
                LOOKUP: begin
                    rom_data <= hit_line[32 * request[3:2] +: 32];
                    victim <= !recent[request_code][request_set];
                    if (hit0 || hit1) begin
                        recent[request_code][request_set] <= hit1;
                        state <= RESPOND;
                    end else begin
                        state <= MISS_REQUEST;
                    end
                end
                MISS_REQUEST: if (!fill_stall) state <= MISS_WAIT;
                MISS_WAIT: if (fill_ack) begin
                    rom_data <= fill_data[32 * request[3:2] +: 32];
                    recent[request_code][request_set] <= victim;
                    state <= RESPOND;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
