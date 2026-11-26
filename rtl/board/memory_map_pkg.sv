package memory_map_pkg;
    localparam logic [31:4] BOOT_CACHE_LINE = 28'h000f010;

    localparam logic [27:4] VGA_VRAM_BASE = 24'hf7c000;
    localparam logic [27:4] VESA_VRAM_BASE = 24'hf80000;

    function automatic logic vga_address(input logic [31:2] addr);
        return addr[31:17] == 15'h0005;
    endfunction

    function automatic logic vesa_linear_address(input logic [31:2] addr);
        return addr[31:23] == {4'b0, VESA_VRAM_BASE[27:23]};
    endfunction

    function automatic logic vga_rom_address(input logic [31:2] addr);
        return addr[31:16] == 16'h000c;
    endfunction

    function automatic logic boot_address(input logic [31:2] addr);
        return addr[31:16] == 16'h000f || addr[31:16] == 16'hffff;
    endfunction

    function automatic logic ram_address(input logic [31:2] addr, input bit ddr3_enabled);
        return ddr3_enabled && addr[31:28] == 4'b0000 && addr[27:4] < VGA_VRAM_BASE &&
               !boot_address(addr) && !vga_address(addr) && !vga_rom_address(addr);
    endfunction
endpackage
