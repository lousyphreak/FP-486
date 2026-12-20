// With VIRGE, addresses outside the DDR3 map go to the S3 ViRGE (video_virge),
// which claims its windows wherever software has placed them and answers
// the rest as unmapped.
module wb_mem_decode #(
    parameter bit VIRGE = 1'b0
) (
    input  wire         clk, reset, cyc, stb, we,
    // The memory map decodes in 64 KB blocks.
    input  wire [31:16] addr,
    output wire         ram_cyc, vga_cyc,
    input  wire         ram_ack, ram_stall, vga_ack, vga_stall,
    input  wire [31:0]  ram_rdata, vga_rdata,
    output wire         ack, stall,
    output wire [31:0]  rdata
);
    import memory_map_pkg::*;
    // The BIOS and VGA BIOS live in DDR3 with the rest of memory.
    wire [31:2] block = {addr, 14'b0};
    // The top 32 MiB is CPU-readable but stays outside DMA and 486 L1.
    // Stores take the unmapped ACK. The VGA build handles its linear
    // framebuffer through the video port, including its buffered writes.
    wire ram = memory_address(block);
    wire reserved = addr[31:25] == {4'b0, DEVICE_MEMORY_BASE[27:25]};
    wire ram_selected = ram || (reserved && !we && (VIRGE || !vesa_linear_address(block)));
    wire vga_selected = VIRGE ? !ram && !reserved : vga_address(block) || vesa_linear_address(block);
    assign vga_cyc = cyc && vga_selected;
    assign ram_cyc = cyc && ram_selected;

    logic unmapped_ack = 1'b0;
    always_ff @(posedge clk)
        unmapped_ack <= !reset && cyc && stb && !ram_selected && !vga_selected;

    // Each slave only acknowledges its own request, so the ACKs need no
    // address qualification on the cache's hit path.
    assign ack = ram_ack || vga_ack || unmapped_ack;
    assign stall = (ram_selected && ram_stall) || (vga_selected && vga_stall);
    // A reply belongs to the previously accepted request.
    logic ram_reply, vga_reply;
    always_ff @(posedge clk)
        if (stb && cyc && !stall)
            {ram_reply, vga_reply} <= {ram_selected, vga_selected};
    assign rdata = (ram_rdata & {32{ram_reply}}) | (vga_rdata & {32{vga_reply}}) |
                   {32{!ram_reply && !vga_reply}};
endmodule
