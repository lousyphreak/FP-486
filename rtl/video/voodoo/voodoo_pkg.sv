// What the Voodoo's modules share.
package voodoo_pkg;
    // What is drawn next: a triangle, pixels from the CPU through the pixel
    // pipeline, or pixels as they are (also fastfillCMD)
    typedef enum logic [1:0] {TRIANGLE, PIPELINE, RAW} mode_t;

    typedef struct packed {                // of a texture unit
        logic [31:0] texture_mode;
        logic [31:0] tlod;
        logic [16:0] tdetail;
        logic [18:0] base;
    } unit_t;

    // Registers as the CPU has written them. fogColor, chromaKey, stipple and
    // color0 are only in the table that the CPU reads them from (voodoo.sv).
    typedef struct packed {
        logic [27:0] color_path;
        logic [5:0] fog_mode;
        logic [31:0] alpha_mode;
        logic [20:0] fbz_mode;
        logic [16:0] lfb_mode;
        logic [9:0] clip_left, clip_right, clip_low, clip_high;
        logic [31:0] za_color, color1;
        logic identify;                    // trexInit1 bit 18: unit 0 delivers its configuration
        unit_t [1:0] unit;
    } regs_t;

    // The core's registers that the Voodoo's become, in the order in which
    // they are sent, and the groups that change together
    localparam int STATES = 39;
    localparam int GROUPS = 9;
    typedef enum logic [3:0] {G_FIXED, G_TARGET, G_CONSTANT, G_BLEND, G_COLORS, G_COMBINE, G_THIRD, G_UNIT0, G_UNIT1} group_t;
    function automatic logic [5:0] first(input logic [3:0] group);
        case (group)
            G_FIXED: return 6'd0;
            G_TARGET: return 6'd3;
            G_CONSTANT: return 6'd8;
            G_BLEND: return 6'd10;
            G_COLORS: return 6'd12;
            G_COMBINE: return 6'd16;
            G_THIRD: return 6'd25;
            G_UNIT0: return 6'd29;
            G_UNIT1: return 6'd34;
            default: return 6'(STATES);
        endcase
    endfunction
    function automatic logic [7:0] register_of(input logic [5:0] state);
        case (state)
            6'd0: return 8'h01;
            6'd1: return 8'h02;
            6'd2: return 8'h03;
            6'd3: return 8'h00;
            6'd4, 6'd5, 6'd6, 6'd7: return 8'(state);
            6'd8, 6'd9: return 8'(state) + 8'h03;       // 0b, 0c
            6'd10: return 8'h0a;
            6'd11: return 8'h2d;
            6'd12: return 8'h28;
            6'd13, 6'd14, 6'd15: return 8'(state) + 8'h1d;      // 2a to 2c
            6'd16, 6'd17, 6'd18, 6'd19, 6'd20, 6'd21, 6'd22, 6'd23: return 8'(state) + 8'h10;
            6'd24: return 8'h29;
            6'd25, 6'd26, 6'd27, 6'd28: return 8'(state) - 8'h01;       // 18 to 1b
            6'd29: return 8'h0d;
            6'd30, 6'd31, 6'd32, 6'd33: return 8'(state) - 8'h0e;       // 10 to 13
            6'd34: return 8'h0e;
            default: return 8'(state) - 8'h0f;                          // 14 to 17
        endcase
    endfunction
endpackage
