// SPDX-License-Identifier: GPL-2.0-or-later
//
// 32 KiB of CPU RAM for the running synth: the SC-55's SRAM or the MT-32's
// RAM. Read data is valid two clocks after its address (block RAM and output
// register).
module synth_work_ram (
    input  wire        clk,
    input  wire [14:0] address,
    input  wire        write,
    input  wire [7:0]  wdata,
    output logic [7:0] rdata
);
    (* ram_style = "block" *) logic [7:0] memory [0:32767];
    logic [7:0] read;
    always_ff @(posedge clk) begin
        if (write) memory[address] <= wdata;
        else read <= memory[address];
        rdata <= read;
    end
endmodule
