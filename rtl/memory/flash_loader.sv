// Loads RAM from the configuration flash: the BIOS, the VGA BIOS and any
// other firmware piece. A load starts when reset ends and again on each start
// pulse, which comes with every full CPU reset. busy holds the CPU in reset
// until the last word is acknowledged. The writes pass through the RAM
// cache, so cached lines receive the fresh contents as well.
//
// The pieces lie one after another from BASE on, each as three little-endian
// words and its data:
//   magic "FPRM", RAM byte address, length in bytes (both multiples of 4)
// The load reads them as one stream with a single Fast Read (0Bh) and ends
// at the first piece without the magic, as on erased flash.
//
// SPI mode 0 with SCK at clk / (2 * DIVIDER). MISO is sampled on the clock
// edge that lowers SCK, a period after the flash shifted the bit out, which
// leaves the clock and data path delays almost a full SCK period.
module flash_loader #(
    parameter logic [23:0] BASE = 24'hc00000,
    parameter int DIVIDER = 2
) (
    input  wire        clk, reset, start,
    input  wire        flash_ready,   // the flash is free after configuration
    output logic       busy,
    output logic       stb,
    output logic [27:2] addr,
    output logic [31:0] wdata,
    input  wire        stall, ack,
    output logic       flash_cs_n, flash_sck, flash_mosi,
    input  wire        flash_miso
);
    localparam logic [31:0] MAGIC = 32'h4d525046;   // "FPRM"
    // Clocks with CS# high before each command: STARTUPE2 drops the first
    // three USRCCLKO edges after configuration.
    localparam int IDLE_CLOCKS = 8;
    localparam int COMMAND_BITS = 40;
    localparam logic [39:0] READ_COMMAND = {8'h0b, BASE, 8'h00};   // command, address, dummy byte

    typedef enum logic [2:0] {WAIT_READY, IDLE, COMMAND, HEADER_MAGIC, HEADER_ADDR, HEADER_LENGTH, DATA} state_t;
    state_t state;
    logic [7:0] divide;
    logic [5:0] bits;               // bits left in the idle run or the command
    logic [39:0] command;
    logic [4:0] bit_count;          // bits received of the current word
    logic [31:0] word;              // bytes in order, each MSB first
    logic [6:0] byte_in;            // the bits of the byte so far
    logic [25:0] words_left;
    logic writing;                  // stb or waiting for the ACK

    // A word is complete on its 32nd bit. The clock stops, low, before that
    // bit while a write is still out, so a header never changes the address
    // under a write and the load ends only once every write is done.
    wire tick = divide == '0;
    wire receiving = state == HEADER_MAGIC || state == HEADER_ADDR || state == HEADER_LENGTH || state == DATA;
    wire [7:0] next_byte = {byte_in[6:0], flash_miso};
    wire [31:0] next_word = {next_byte, word[31:8]};
    wire word_done = bit_count == 5'd31;
    wire hold = writing && receiving && word_done;

    always_ff @(posedge clk) begin
        if (stb && !stall)
            stb <= 1'b0;
        if (writing && !stb && ack)
            writing <= 1'b0;
        if (reset || start) begin
            busy <= 1'b1;
            stb <= 1'b0;
            writing <= 1'b0;
            flash_cs_n <= 1'b1;
            flash_sck <= 1'b0;
            flash_mosi <= 1'b0;
            divide <= '0;
            state <= WAIT_READY;
        end else if (busy) begin
            if (!hold)
                divide <= tick ? 8'(DIVIDER - 1) : divide - 1'b1;
            case (state)
                WAIT_READY: if (flash_ready) begin
                    bits <= 6'(2 * IDLE_CLOCKS);
                    state <= IDLE;
                end
                IDLE: if (tick) begin
                    // CS# high: SCK toggles without a command.
                    flash_sck <= !flash_sck;
                    bits <= bits - 1'b1;
                    if (bits == 6'd1) begin
                        flash_cs_n <= 1'b0;
                        flash_mosi <= READ_COMMAND[39];
                        command <= READ_COMMAND << 1;
                        bits <= 6'(COMMAND_BITS);
                        state <= COMMAND;
                    end
                end
                // Each bit goes out while SCK is low and the flash takes it
                // on the rising edge.
                COMMAND: if (tick) begin
                    if (flash_sck) begin
                        flash_sck <= 1'b0;
                        flash_mosi <= command[39];
                        command <= command << 1;
                    end else if (bits == '0) begin
                        bit_count <= '0;
                        state <= HEADER_MAGIC;
                    end else begin
                        flash_sck <= 1'b1;
                        bits <= bits - 1'b1;
                    end
                end
                default: if (tick && !hold) begin
                    flash_sck <= !flash_sck;
                    // The falling edge after the dummy byte's last one
                    // samples the first data bit, and so on.
                    if (flash_sck && receiving) begin
                        byte_in <= next_byte[6:0];
                        bit_count <= bit_count + 1'b1;
                        if (bit_count[2:0] == 3'd7)
                            word <= next_word;
                        if (word_done)
                            case (state)
                                HEADER_MAGIC: if (next_word == MAGIC)
                                    state <= HEADER_ADDR;
                                else begin
                                    flash_cs_n <= 1'b1;
                                    flash_sck <= 1'b0;
                                    busy <= 1'b0;
                                end
                                HEADER_ADDR: begin
                                    addr <= next_word[27:2];
                                    state <= HEADER_LENGTH;
                                end
                                HEADER_LENGTH: begin
                                    words_left <= next_word[27:2];
                                    if (next_word[27:2] != '0)
                                        state <= DATA;
                                    else
                                        state <= HEADER_MAGIC;
                                end
                                default: begin
                                    stb <= 1'b1;
                                    writing <= 1'b1;
                                    wdata <= next_word;
                                    words_left <= words_left - 1'b1;
                                    if (words_left == 26'd1)
                                        state <= HEADER_MAGIC;
                                end
                            endcase
                    end
                end
            endcase
            // The address moves on once the write is taken.
            if (stb && !stall)
                addr <= addr + 1'b1;
        end
    end
endmodule
