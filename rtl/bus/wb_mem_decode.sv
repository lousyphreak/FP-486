module wb_mem_decode #(
    parameter bit DDR3_ENABLED = 1'b1
) (
    input  wire         clk, reset, cyc, stb,
    input  wire [31:2]  addr,
    output wire         bram_cyc, ram_cyc, vga_cyc, vga_rom_cyc,
    input  wire         bram_ack, ram_ack, ram_stall, vga_ack, vga_stall, vga_rom_ack,
    input  wire [31:0]  bram_rdata, ram_rdata, vga_rdata, vga_rom_rdata,
    output wire         ack, stall,
    output wire [31:0]  rdata
);
    import memory_map_pkg::*;
    wire bram_selected = boot_address(addr);
    wire ram_selected = ram_address(addr, DDR3_ENABLED);
    wire vga_selected = DDR3_ENABLED && (vga_address(addr) || vesa_linear_address(addr));
    wire rom_selected = DDR3_ENABLED && vga_rom_address(addr);
    assign vga_cyc = cyc && vga_selected;
    assign vga_rom_cyc = cyc && rom_selected;
    assign bram_cyc = cyc && bram_selected;
    assign ram_cyc = cyc && ram_selected;

    logic unmapped_ack = 1'b0;
    always_ff @(posedge clk)
        unmapped_ack <= !reset && cyc && stb && !bram_selected && !ram_selected && !vga_selected && !rom_selected;

    wire mapped = bram_selected || ram_selected || vga_selected || rom_selected;
    assign ack = (bram_selected && bram_ack) || (ram_selected && ram_ack) ||
                 (vga_selected && vga_ack) || (rom_selected && vga_rom_ack) || (!mapped && unmapped_ack);
    assign stall = (ram_selected && ram_stall) || (vga_selected && vga_stall);
    assign rdata = (bram_rdata & {32{bram_selected}}) | (ram_rdata & {32{ram_selected}}) |
                   (vga_rdata & {32{vga_selected}}) | (vga_rom_rdata & {32{rom_selected}}) |
                   {32{!mapped}};
endmodule
