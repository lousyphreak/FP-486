// The reverb chip with its memories, for reverb_replay.cpp. As in the
// synth host, the load address also clears the memories during reset.
module reverb_tb (
    input  wire        clk, reset,
    input  wire        rom_load,
    input  wire [14:0] rom_load_address,
    input  wire [7:0]  rom_load_data,
    input  wire        start,
    input  wire signed [15:0] input4, input20,
    output wire        busy,
    input  wire        ctrl_write,
    input  wire [1:0]  ctrl_select,
    input  wire [7:0]  ctrl_data,
    output wire signed [15:0] out0, out1
);
    wire [14:2] image_address;
    wire [31:0] image_rdata;
    wire [13:0] delay_address_a, delay_address_b;
    wire delay_write_a, delay_write_b;
    wire [15:0] delay_wdata_a, delay_wdata_b, delay_rdata_a, delay_rdata_b;
    synth_image_ram image_ram (
        .clk, .load(rom_load), .load_address(rom_load_address), .load_data(rom_load_data),
        .address(image_address), .rdata(image_rdata)
    );
    synth_delay_ram delay_ram (
        .clk, .address_a(reset ? rom_load_address[13:0] : delay_address_a), .address_b(delay_address_b),
        .write_a(reset || delay_write_a),
        .write_b(delay_write_b), .wdata_a(reset ? 16'h0000 : delay_wdata_a), .wdata_b(delay_wdata_b),
        .rdata_a(delay_rdata_a), .rdata_b(delay_rdata_b)
    );
    mt32_reverb dut (.*);
endmodule
