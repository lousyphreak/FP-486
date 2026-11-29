// Behavioural stand-in for the subset of xpm_memory_sdpram used by ram_cache:
// common clock, byte-wide port A writes, one-clock registered port B reads.
module xpm_memory_sdpram #(
    parameter int MEMORY_SIZE = 2048, parameter string MEMORY_PRIMITIVE = "auto",
    parameter int USE_MEM_INIT = 0, parameter string MEMORY_INIT_PARAM = "",
    parameter string CLOCKING_MODE = "common_clock", parameter string WRITE_MODE_B = "no_change",
    parameter int WRITE_DATA_WIDTH_A = 32, parameter int BYTE_WRITE_WIDTH_A = 8,
    parameter int ADDR_WIDTH_A = 6, parameter int READ_DATA_WIDTH_B = 32,
    parameter int ADDR_WIDTH_B = 6, parameter int READ_LATENCY_B = 1
) (
    input  wire clka, ena,
    input  wire [WRITE_DATA_WIDTH_A/BYTE_WRITE_WIDTH_A-1:0] wea,
    input  wire [ADDR_WIDTH_A-1:0] addra,
    input  wire [WRITE_DATA_WIDTH_A-1:0] dina,
    input  wire clkb, enb,
    input  wire [ADDR_WIDTH_B-1:0] addrb,
    output logic [READ_DATA_WIDTH_B-1:0] doutb,
    input  wire regceb, rstb, sleep, injectsbiterra, injectdbiterra,
    output wire sbiterrb, dbiterrb
);
    localparam int RATIO = WRITE_DATA_WIDTH_A / READ_DATA_WIDTH_B;
    logic [WRITE_DATA_WIDTH_A-1:0] mem [0:(1 << ADDR_WIDTH_A) - 1];
    assign {sbiterrb, dbiterrb} = '0;
    always_ff @(posedge clka) begin
        if (ena)
            for (int lane = 0; lane < WRITE_DATA_WIDTH_A / 8; ++lane)
                if (wea[lane]) mem[addra][8 * lane +: 8] <= dina[8 * lane +: 8];
        if (enb)
            doutb <= mem[int'(addrb) / RATIO][READ_DATA_WIDTH_B * (int'(addrb) % RATIO) +: READ_DATA_WIDTH_B];
    end
endmodule
