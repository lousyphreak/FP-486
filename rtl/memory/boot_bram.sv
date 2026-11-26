module boot_bram #(parameter INIT_FILE = "boot.mem") (
    input  wire         clk, reset, cyc, stb, we,
    input  wire [15:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic [31:0] rdata,
    output logic        ack = 1'b0
);
    logic [31:0] rom_and_scratch [0:16383];
    wire access = cyc && stb && !reset;

    // SeaBIOS writes variables in the BIOS segment. Restore the initial image
    // in 16385 clocks during the board's 10 ms CPU reset.
    logic [31:0] initial_rom [0:16383];
    initial $readmemh(INIT_FILE, initial_rom);
    logic [14:0] restore_next = 0;
    logic [13:0] restore_addr;
    logic [31:0] restore_data;
    logic restore_write = 0;

    always_ff @(posedge clk) begin
        restore_data <= initial_rom[restore_next[13:0]];
        restore_addr <= restore_next[13:0];
        restore_write <= reset && !restore_next[14];
        if (!reset)
            restore_next <= 0;
        else if (!restore_next[14])
            restore_next <= restore_next + 1'b1;
    end

    wire [13:0] write_addr = reset ? restore_addr : addr;
    wire [31:0] write_data = reset ? restore_data : wdata;
    wire [3:0] write_lanes = reset ? {4{restore_write}} : (access && we ? sel : 4'b0);

    always_ff @(posedge clk) begin
        ack <= access;
        if (access)
            rdata <= rom_and_scratch[addr];
        for (int lane = 0; lane < 4; lane++)
            if (write_lanes[lane])
                rom_and_scratch[write_addr][lane*8 +: 8] <= write_data[lane*8 +: 8];
    end
endmodule
