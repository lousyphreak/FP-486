// The sub-CPU with the block RAM it shares with the H8, for sub_ram_tb.cpp.
// The host port and the clear in reset are connected as in sc55.sv.
module sub_ram_tb (
    input  wire        clk, reset, enable,
    input  wire [11:0] load_addr,
    input  wire [7:0]  rom_data,
    input  wire        host_select, host_write,
    input  wire [7:0]  host_addr, host_wdata,
    output wire [7:0]  host_rdata,
    output wire        cpu_select, cpu_write,
    output wire [12:0] cpu_addr,
    output wire [7:0]  cpu_wdata, cpu_rdata,
    output wire        illegal,
    output wire [12:0] illegal_pc
);
    wire [9:0] host_ram_address, ram_address;
    wire host_ram_write, ram_write;
    wire [7:0] host_ram_wdata, host_ram_rdata, ram_wdata, ram_rdata;
    sc55_m37409 dut (
        .clk, .reset, .enable, .clear_address(load_addr[4:0]), .rom_load(reset), .rom_addr(load_addr), .rom_data,
        .host_select, .host_write, .host_addr, .host_wdata, .host_rdata,
        .host_ram_address, .host_ram_write, .host_ram_wdata, .host_ram_rdata,
        .ram_address, .ram_write, .ram_wdata, .ram_rdata,
        .midi_valid(1'b0), .midi_data(8'h00), .host_irq(), .illegal, .illegal_pc
    );
    sc55_byte_ram ram (
        .clk, .address_a(reset ? load_addr[10:0] : {1'b1, host_ram_address}), .write_a(reset || host_ram_write),
        .wdata_a(reset ? 8'h00 : host_ram_wdata), .rdata_a(host_ram_rdata),
        .address_b({1'b1, ram_address}), .write_b(ram_write), .wdata_b(ram_wdata), .rdata_b(ram_rdata)
    );
    assign cpu_select = dut.select;
    assign cpu_write = dut.write;
    assign cpu_addr = dut.addr;
    assign cpu_wdata = dut.wdata;
    assign cpu_rdata = dut.rdata;
endmodule
