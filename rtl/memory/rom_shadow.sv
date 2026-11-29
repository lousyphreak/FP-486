// Copies the BIOS image to F0000 and the VGA BIOS image to C0000 in DDR3.
// A copy starts when reset ends and again on each start pulse, which comes
// with every full CPU reset. busy holds the CPU in reset until the last word
// is acknowledged. The writes pass through the RAM cache, so cached lines
// receive the fresh images as well.
module rom_shadow #(
    parameter BIOS_FILE = "boot.mem",
    parameter VGA_FILE = "vga.mem"
) (
    input  wire        clk, reset, start,
    output logic       busy,
    output logic       stb,
    output wire [27:2] addr,
    output wire [31:0] wdata,
    input  wire        stall, ack
);
    localparam int WORDS = 16384;   // 64 KiB per image
    localparam logic [27:2] BIOS_BASE = 26'(28'h00f0000 >> 2);
    localparam logic [27:2] VGA_BASE = 26'(28'h00c0000 >> 2);

    logic [31:0] bios [0:WORDS-1];
    logic [31:0] vga [0:WORDS-1];
    initial begin
        $readmemh(BIOS_FILE, bios);
        $readmemh(VGA_FILE, vga);
    end

    // Bit 14 selects the image. Each word is read, written, then acknowledged.
    typedef enum logic [1:0] {READ, WRITE, WAIT_ACK} state_t;
    state_t state;
    logic [14:0] index;
    logic [31:0] bios_word, vga_word;
    wire last_word = &index;
    assign addr = (index[14] ? VGA_BASE : BIOS_BASE) + 26'(index[13:0]);
    assign wdata = index[14] ? vga_word : bios_word;

    always_ff @(posedge clk) begin
        bios_word <= bios[index[13:0]];
        vga_word <= vga[index[13:0]];
        if (reset || start) begin
            busy <= 1'b1;
            stb <= 1'b0;
            index <= '0;
            state <= READ;
        end else if (busy) begin
            case (state)
                READ: begin
                    stb <= 1'b1;
                    state <= WRITE;
                end
                WRITE: if (!stall) begin
                    stb <= 1'b0;
                    state <= WAIT_ACK;
                end
                default: if (ack) begin
                    index <= index + 1'b1;
                    if (last_word) busy <= 1'b0;
                    state <= READ;
                end
            endcase
        end
    end
endmodule
