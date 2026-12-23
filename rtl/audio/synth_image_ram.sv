// SPDX-License-Identifier: GPL-2.0-or-later
//
// 32 KiB of on-chip ROM for the running synth: the SC-55's H8 program or the
// MT-32 reverb chip's program. The host loads it by bytes before it releases
// the synth's reset; the synth reads 32-bit words, the byte at the lowest
// address in bits 7:0. Read data is valid two clocks after its address
// (block RAM and output register).
module synth_image_ram (
    input  wire         clk,
    input  wire         load,
    input  wire [14:0]  load_address,
    input  wire [7:0]   load_data,
    input  wire [14:2]  address,
    output logic [31:0] rdata
);
    (* ram_style = "block" *) logic [31:0] memory [0:8191];
    logic [31:0] read;
    wire [14:2] port = load ? load_address[14:2] : address;
    always_ff @(posedge clk) begin
        for (int lane = 0; lane < 4; lane++)
            if (load && load_address[1:0] == 2'(lane))
                memory[port][8 * lane +: 8] <= load_data;
        if (!load) read <= memory[port];
        rdata <= read;
    end
endmodule
