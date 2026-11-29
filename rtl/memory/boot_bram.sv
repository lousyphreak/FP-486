// REGISTER_REQUEST registers each request before the RAM access. That adds
// a fabric clock to every access and keeps the CPU's address pins and the bus
// decode off the block RAM's enable and address inputs.
module boot_bram #(parameter INIT_FILE = "boot.mem", parameter bit REGISTER_REQUEST = 1'b0) (
    input  wire         clk, reset, cyc, stb, we,
    input  wire [15:2]  addr,
    input  wire [3:0]   sel,
    input  wire [31:0]  wdata,
    output logic [31:0] rdata,
    output logic        ack = 1'b0
);
    logic [31:0] rom_and_scratch [0:16383];
    wire live_access = cyc && stb && !reset;
    logic held_access = 1'b0, held_we;
    logic [15:2] held_addr;
    logic [3:0] held_sel;
    logic [31:0] held_wdata;
    always_ff @(posedge clk) begin
        held_access <= live_access;
        {held_we, held_addr, held_sel, held_wdata} <= {we, addr, sel, wdata};
    end
    wire access = REGISTER_REQUEST ? held_access && !reset : live_access;
    wire access_we = REGISTER_REQUEST ? held_we : we;
    wire [15:2] access_addr = REGISTER_REQUEST ? held_addr : addr;
    wire [3:0] access_sel = REGISTER_REQUEST ? held_sel : sel;
    wire [31:0] access_wdata = REGISTER_REQUEST ? held_wdata : wdata;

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

    wire [13:0] write_addr = reset ? restore_addr : access_addr;
    wire [31:0] write_data = reset ? restore_data : access_wdata;
    wire [3:0] write_lanes = reset ? {4{restore_write}} : (access && access_we ? access_sel : 4'b0);

    always_ff @(posedge clk) begin
        ack <= access;
        if (access)
            rdata <= rom_and_scratch[access_addr];
        for (int lane = 0; lane < 4; lane++)
            if (write_lanes[lane])
                rom_and_scratch[write_addr][lane*8 +: 8] <= write_data[lane*8 +: 8];
    end
endmodule
