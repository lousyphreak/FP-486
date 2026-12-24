// Shared constants and types for the S3 ViRGE/DX core.
package virge_pkg;
    // 4 MiB of video memory in 16-byte lines.
    localparam int VRAM_BYTES = 4 << 20;
    localparam int LINE_BITS = 18;
    typedef logic [LINE_BITS-1:0] line_t;

    // Host address spaces, as a PCI target sees them.
    typedef enum logic [1:0] {SPACE_MEMORY, SPACE_IO, SPACE_CONFIG} space_t;

    // Memory clients. Databook 7.5 orders them primary stream (high), CPU,
    // S3d engine, primary stream (low); the stream's urgency picks its slot.
    // The secondary stream, cursor and LPB slots are not built. The command
    // DMA only reads system memory, so it has a port of its own on the MIU.
    typedef enum logic {CLIENT_CPU, CLIENT_S3D} client_t;
    localparam int CLIENTS = 2;

    // A client request: a read run of 1-16 consecutive lines, or one line
    // written with byte enables. Runs never cross a 2 KiB DDR3 row.
    typedef struct packed {
        logic         we;
        line_t        line;
        logic [4:0]   count;
        logic [15:0]  sel;
        logic [127:0] data;
    } mem_request_t;

    // A write on the command path: an MMIO register block, a write to video
    // memory through the VGA aperture or the linear window, or a VGA-style
    // register write through a port or the MMIO alias (CMD_IO).
    // addr holds the CPU address inside the memory window (dword aligned),
    // the MMIO offset, or the port. Memory writes also carry the CPU bank.
    typedef enum logic [1:0] {CMD_REGISTER, CMD_MEMORY, CMD_IO} command_kind_t;
    typedef struct packed {
        command_kind_t kind;
        logic [5:0]    bank;
        logic [21:2]   addr;
        logic [3:0]    sel;
        logic [31:0]   data;
    } command_t;

    // A write on the S3d path: a register at A000h-B7FFh or image data.
    typedef struct packed {
        logic        image;
        logic [12:2] reg_addr;
        logic [3:0]  sel;
        logic [31:0] data;
    } s3d_write_t;

    // The hardware graphics cursor (databook 15.5, CR45-CR4F, CR55 bit 4).
    typedef struct packed {
        logic        enable;                // CR45 bit 0
        logic        x11;                   // CR55 bit 4: X11 rather than MS-Windows
        logic [10:0] x, y;                  // CR46-CR49, registered by the write to CR48
        logic [5:0]  xoff, yoff;            // CR4E, CR4F
        logic [11:0] base;                  // CR4C-CR4D: the pattern's 1 KiB segment
        logic [23:0] fg, bg;                // the CR4A and CR4B stacks
    } hwc_config_t;

    // Extended register state that drives the rest of the core. Raw register
    // bytes keep their databook names; aliased fields are combined here.
    typedef struct packed {
        logic        pci_io, pci_mem;       // PCI command bits 0 and 1
        logic        pci_master;            // PCI command bit 2
        logic        rom_enable;            // expansion ROM BAR bit 0
        logic [15:0] rom_base;              // expansion ROM address bits 31-16
        logic [7:0]  misc;                  // snooped miscellaneous output (3C2)
        logic [7:0]  sr09, sr0d, sr12, sr13, sr15, sr18;
        logic [7:0]  cr31, cr32, cr33, cr34, cr35, cr3a, cr3b, cr42, cr43, cr51, cr53, cr54,
                     cr58, cr59, cr5a, cr5d, cr5e, cr61, cr66, cr67;
        logic [3:0]  display_start_high;    // display start bits 19-16 (CR69, or CR31 and CR51)
        logic [5:0]  cpu_bank;              // CPU base address in 64 KiB units (CR6A, or CR35 and CR51)
        logic [31:0] fifo_control;          // MM8200
        logic [31:0] miu_control;           // MM8204
        logic [31:0] streams_timeout;       // MM8208
        logic [31:0] misc_timeout;          // MM820C
        hwc_config_t hwc;
    } ext_config_t;

    // VGA graphics controller settings for CPU accesses (virge_vga_mem).
    typedef struct packed {
        logic       ram_enable, chain4, odd_even_write, odd_even_read;
        logic       byte_addressing, chain_odd_even;
        logic [1:0] window_select, read_plane, write_mode, alu_op;
        logic       read_compare;
        logic [2:0] rotate;
        logic [3:0] plane_enable, set_reset, enable_set_reset, color_compare, color_care;
        logic [7:0] bit_mask;
    } vga_aperture_t;

    // Standard VGA register state for the display (virge_vga_regs).
    typedef struct packed {
        logic [4:0][7:0]  sequencer;
        logic [8:0][7:0]  graphics;
        logic [24:0][7:0] crtc;
        logic [20:0][7:0] attr;
        logic [7:0]       misc, dac_mask;
        logic             enabled;          // 3C3h, AR index bit 5, SR00, SR01 bit 5
        logic [19:0]      origin;           // start address latched at vertical retrace
    } vga_state_t;

    // What the display shows, derived from the VGA, CRTC, RAMDAC (CR67) and
    // primary stream registers; crosses into the pixel clock domain whole.
    // Text, planar and CGA modes address 4-byte plane groups; the other
    // formats are packed pixels. Addresses are bytes in video memory, where
    // plane group g sits at bytes 4g to 4g+3.
    typedef enum logic [3:0] {FMT_TEXT, FMT_PLANAR, FMT_CGA, FMT_VGA256, FMT_P8, FMT_P15, FMT_P16,
                              FMT_P24, FMT_P32} pixel_format_t;
    typedef struct packed {
        pixel_format_t format;
        logic        enabled;
        logic        wrap256k;             // CR32 bit 6: rows wrap inside their 256 KiB page
        logic        eight_dots, double_scan, blink, line_graphics;
        logic        cga_1bpp, cga_interlace, reset_split_pan, select_palette_high;
        logic [11:0] width;                // source pixels per scan line
        logic [9:0]  columns;              // character clocks per scan line
        logic [10:0] height, line_compare;
        logic [4:0]  max_scan, preset_scan;
        logic [3:0]  pan;
        logic [21:0] origin;               // byte address of the first row, byte panning included
        logic [13:0] stride;               // bytes from row to row
        logic [13:0] row_bytes;            // bytes a packed scan line shows
        logic [15:0] cursor;               // text cursor, in plane groups
        logic        cursor_disable;
        logic [1:0]  cursor_skew;
        logic [4:0]  cursor_start, cursor_end;
        logic [2:0]  font_a, font_b;
        logic [3:0]  color_select, plane_enable;
        logic [7:0]  dac_mask;
        logic [95:0] attribute_palette;
        hwc_config_t hwc;                  // enable only in the enhanced modes
    } display_config_t;

    // S3d engine registers (databook 19), documented bits only. Packed
    // coordinate pairs keep their register layout. l3d holds B140h-B17Ch and
    // triangle B500h-B57Ch, indexed by dword (entry 0 of each is unused).
    typedef struct packed {
        logic [31:0] src_base, dest_base, clip_lr, clip_tb, stride;
        logic [31:0] mono0, mono1, pat_bg, pat_fg, src_bg, src_fg;
        logic [31:0] cmd, rwh, rsrc, rdest;
        logic [31:0] lxend, ldx, lxstart, lystart, lycnt;
        logic [31:0] prdx, prxstart, pldx, plxstart, pystart, pycnt;
        logic [31:0] z_base, z_stride, tex_base, tex_bdr, fog, color0, color1;
        logic [15:0][31:0] l3d;
        logic [31:0][31:0] triangle;
    } s3d_regs_t;

    // Merge a 32-bit write into a register under byte enables.
    function automatic logic [31:0] merge32(input logic [31:0] old, input logic [31:0] data,
                                            input logic [3:0] sel);
        logic [31:0] merged;
        merged = old;
        for (int lane = 0; lane < 4; lane++)
            if (sel[lane]) merged[lane*8 +: 8] = data[lane*8 +: 8];
        return merged;
    endfunction

    // The set of a line in the S3d 3D unit's caches (1024 sets): the line
    // within its 16 KiB block, shifted by 108 sets per block, so the rows
    // of a buffer whose stride is a power of two spread over the sets. Up
    // to 769 consecutive lines (the most a span reads) still take distinct
    // sets, and a line's set keeps its parity.
    function automatic logic [9:0] s3d_set(input line_t l);
        return l[9:0] + 10'(l[17:10] * 10'd108);
    endfunction
endpackage
