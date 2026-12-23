// The SC-55 with its memories, for the C++ drivers. As in the synth host, the
// load address also clears the memories during reset. irom_load_sub selects the
// sub-CPU ROM; otherwise a load byte goes to the H8 on-chip ROM.
module sc55_tb #(
    parameter int CLOCK_HZ = 100_000_000
) (
    input  wire               clk, reset,
    input  wire [1:0]         model_select,
    input  wire               midi_valid,
    input  wire [7:0]         midi_data,
    output wire               midi_ready,
    input  wire               irom_load_valid,
    input  wire               irom_load_sub,
    input  wire [14:0]        irom_load_addr,
    input  wire [7:0]         irom_load_data,
    output wire               rom_valid,
    output wire [21:0]        rom_addr,
    input  wire               rom_ready,
    input  wire [31:0]        rom_data,
    output wire               pcm_valid,
    input  wire               pcm_ready,
    output wire signed [15:0] pcm_left, pcm_right,
    output wire signed [17:0] dac_left, dac_right,
    output wire               gp_write,
    output wire [5:0]         gp_addr,
    output wire [7:0]         gp_data,
    output wire [4:0]         voice_slots,
    output wire               frame_missed,
    output wire               fault,
    output wire               sub_fault,
    output wire [12:0]        sub_fault_pc,
    output wire [23:0]        fault_pc,
    output wire [31:0]        clock_hz
);
    assign clock_hz = CLOCK_HZ;
    wire [14:0] ram_address;
    wire ram_write;
    wire [7:0] ram_wdata, ram_rdata;
    wire [14:2] image_address;
    wire [31:0] image_rdata;
    wire [13:0] delay_address;
    wire delay_write;
    wire [15:0] delay_wdata, delay_rdata;
    sc55 #(.CLOCK_HZ(CLOCK_HZ)) dut (
        .*, .sub_load_valid(irom_load_valid && irom_load_sub),
        .load_addr(irom_load_addr[11:0]), .sub_load_data(irom_load_data)
    );
    synth_work_ram work_ram (.clk, .address(reset ? irom_load_addr : ram_address), .write(reset || ram_write),
                             .wdata(reset ? 8'h00 : ram_wdata), .rdata(ram_rdata));
    synth_image_ram image_ram (
        .clk, .load(reset && irom_load_valid && !irom_load_sub), .load_address(irom_load_addr),
        .load_data(irom_load_data), .address(image_address), .rdata(image_rdata)
    );
    synth_delay_ram delay_ram (
        .clk, .address_a(reset ? irom_load_addr[13:0] : delay_address), .write_a(reset || delay_write),
        .wdata_a(reset ? 16'h0000 : delay_wdata), .rdata_a(delay_rdata),
        .address_b(14'd0), .write_b(1'b0), .wdata_b(16'd0), .rdata_b()
    );
endmodule
