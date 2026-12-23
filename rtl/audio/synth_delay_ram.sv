// SPDX-License-Identifier: GPL-2.0-or-later
//
// 16K x 16 true dual-port delay memory of the running synth: the SC-55 GP's
// or the MT-32 reverb chip's. Each port reads on every clock, and read data
// is valid two clocks after its address (block RAM and output register).
// What a port reads while either port writes that address is undefined.
module synth_delay_ram (
    input  wire         clk,
    input  wire [13:0]  address_a, address_b,
    input  wire         write_a, write_b,
    input  wire [15:0]  wdata_a, wdata_b,
    output logic [15:0] rdata_a, rdata_b
);
    (* ram_style = "block" *) logic [15:0] memory [0:16383];
    logic [15:0] read_a, read_b;
    // One process per port, as in the Xilinx true dual-port RAM template.
    always @(posedge clk) begin
        if (write_a) memory[address_a] <= wdata_a;
        else read_a <= memory[address_a];
        rdata_a <= read_a;
    end
    always @(posedge clk) begin
        if (write_b) memory[address_b] <= wdata_b;
        else read_b <= memory[address_b];
        rdata_b <= read_b;
    end
endmodule
