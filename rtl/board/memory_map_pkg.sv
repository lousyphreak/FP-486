package memory_map_pkg;
    localparam logic [27:4] VGA_VRAM_BASE = 24'hf7c000;
    localparam logic [27:4] VESA_VRAM_BASE = 24'hf80000;
    // The top 32 MiB of DDR3 belongs to devices: the SC-55 ROM window, VGA
    // planar memory and the VESA frame buffer. CPU and DMA RAM ends below it.
    localparam logic [27:4] DEVICE_MEMORY_BASE = 24'he00000;
    localparam logic [27:4] SC55_ROM_BASE = 24'he00000;

    function automatic logic vga_address(input logic [31:2] addr);
        return addr[31:17] == 15'h0005;
    endfunction

    function automatic logic vesa_linear_address(input logic [31:2] addr);
        return addr[31:23] == {4'b0, VESA_VRAM_BASE[27:23]};
    endfunction

    function automatic logic boot_address(input logic [31:2] addr);
        return addr[31:16] == 16'h000f || addr[31:16] == 16'hffff;
    endfunction

    // The reset vector's 64 KiB at FFFF0000 aliases the BIOS at F0000.
    function automatic logic boot_alias(input logic [31:2] addr);
        return addr[31:16] == 16'hffff;
    endfunction

    // DDR3 behind the RAM path, for the CPU and DMA alike: the low 224 MiB.
    // Reset copies the BIOS and VGA BIOS images to F0000 and C0000, which are
    // ordinary memory.
    function automatic logic memory_address(input logic [31:2] addr, input bit ddr3_enabled);
        return ddr3_enabled && ((addr[31:28] == 4'b0000 && addr[27:25] != 3'b111 &&
                                 !vga_address(addr)) || boot_alias(addr));
    endfunction

    // The DDR3 location of a memory address. Only the reset alias moves.
    function automatic logic [27:2] memory_location(input logic [31:2] addr);
        return {addr[27:20] & {8{!boot_alias(addr)}}, addr[19:2]};
    endfunction
endpackage
