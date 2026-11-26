package vga_types;
    typedef struct packed {
        logic       ram_enable, extended_memory, chain4, odd_even_write, odd_even_read;
        logic       byte_addressing, chain_odd_even;
        logic [1:0] window_select, read_plane, write_mode, alu_op;
        logic       read_compare;
        logic [2:0] rotate;
        logic [3:0] plane_enable, set_reset, enable_set_reset, color_compare, color_care;
        logic [7:0] bit_mask;
    } aperture_config_t;

    typedef enum logic [1:0] {TEXT, INDEXED, PLANAR, CGA} pixel_format_t;
    typedef enum logic [1:0] {VESA_OFF, VESA_INDEXED, VESA_RGB565, VESA_XRGB8888} vesa_format_t;
    typedef struct packed {
        vesa_format_t format;
        logic blank;
        logic [10:0] width;
        logic [9:0] height;
        logic [15:0] pitch;
        logic [22:0] origin;
    } vesa_config_t;
    typedef struct packed {
        vesa_config_t vesa;
        pixel_format_t format;
        logic enable_display, eight_dots, double_scan, blink, line_graphics;
        logic cga_1bpp, cga_interlace, reset_split_pan, select_palette_high;
        logic [7:0] columns;
        logic [9:0] height, line_compare;
        logic [4:0] max_scan, preset_scan;
        logic [3:0] pan;
        logic [1:0] byte_pan;
        logic [15:0] origin, stride, cursor;
        logic cursor_disable;
        logic [1:0] cursor_skew;
        logic [4:0] cursor_start, cursor_end;
        logic [2:0] font_a, font_b;
        logic [3:0] color_select, plane_enable;
        logic [7:0] dac_mask;
        logic [95:0] attribute_palette;
    } display_config_t;

    function automatic logic [7:0] expand_dac(input logic [5:0] component);
        return {component, component[5:4]};
    endfunction
endpackage
