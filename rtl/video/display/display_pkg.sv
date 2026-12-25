// What display.sv shows: a picture in the formats of a VGA card and its successors.
//
// The settings follow the registers of the CRT controller, so rows are stepped as on a real
// card. Addresses are bytes. In TEXT, PLANAR and CGA, each address of the card's four memory
// planes is a group of 4 bytes, with plane 0 at the lowest address.
package display_pkg;
    typedef enum logic [2:0] {TEXT, PLANAR, CGA, INDEXED, RGB555, RGB565, RGB888, XRGB8888} format_t;

    // For pictures that are not smaller on the screen, and hq4x only from 4 times the width on.
    // Otherwise, HQ4X becomes SHARP, and pictures that shrink use NEAREST.
    typedef enum logic [1:0] {NEAREST, SHARP, HQ4X} filter_t;

    // The hardware cursor: 64x64 pixels with 2 bits each. Each row of its pattern takes 16
    // bytes, which hold the AND and the XOR word of 16 pixels in turn, high byte first. If scan
    // lines are repeated, only the rows of the pattern that fall on the first of them are shown.
    typedef struct packed {
        logic enable;                   // Not for TEXT, PLANAR and CGA
        logic x11;                      // Colours as in X11, not as in MS-Windows
        logic [10:0] x, y;              // y in scan lines
        logic [5:0] first_column, first_row;    // Of the pattern, to move it over the left and top edge
        logic [12:0] pattern;           // Address in KiB
        logic [23:0] foreground, background;    // In the format of the picture
    } pointer_t;

    typedef struct packed {
        logic enabled;                  // Black if not
        logic voodoo;                   // The picture is the Voodoo's: in its own memory, with its gamma table, and without the pointer
        format_t format;
        filter_t filter;
        logic crt;                      // Look of a tube monitor, with any filter
        logic square_pixels;            // With repeated scan lines shown as one. Otherwise, the picture is 4:3.

        logic [11:0] width;             // In pixels, up to 1920, and 7680 bytes. TEXT has 8 or 9 for each column.
        logic [9:0] columns;            // Groups per row for TEXT, PLANAR and CGA
        logic [10:0] height;            // In scan lines. Repeated ones are only shown as one row.
        logic [22:0] origin;
        logic [15:0] pitch;             // From row to row
        logic wrap;                     // Rows stay inside their 256 KiB

        logic double_scan;              // Shows each scan line twice
        logic [4:0] last_scan;          // Rows of memory have this many more scan lines
        logic [4:0] first_scan;         // The first of them at the top, for smooth scrolling
        logic [10:0] split_line;        // Address 0 comes after this scan line
        logic split_unpanned;           // The part after it ignores pan
        logic [3:0] pan;                // As in the attribute controller
        logic interleaved;              // CGA: odd scan lines are 8 KiB further on for the processor
        logic one_bit;                  // CGA: one bit per pixel instead of two

        logic eight_dots;               // TEXT: characters are 8 dots wide, not 9
        logic line_graphics;            // TEXT: lines continue into the ninth dot
        logic blink;                    // TEXT: attribute bit 7 blinks
        logic [2:0] font_a, font_b;     // TEXT: fonts for attribute bit 3 set and clear, 8 KiB apart. It is part of the colour too.
        logic cursor_on;
        logic [15:0] cursor;            // TEXT: group with the cursor
        logic [4:0] cursor_start, cursor_end;   // Its first and last scan line

        // For TEXT, PLANAR and CGA, the attribute controller turns 4 bits into 8
        logic [3:0] plane_enable;
        logic [95:0] attribute_palette;
        logic select_palette_high;
        logic [3:0] color_select;
        logic [7:0] dac_mask;           // Also for INDEXED

        pointer_t pointer;
    } settings_t;

    // What the pixels of a row need besides the settings
    typedef struct packed {
        logic buffer;
        logic [4:0] first_byte;         // Position in the buffer
        logic [3:0] first_dot;          // Position in the first group
        logic [4:0] scan;
        logic cursor_on;
        logic [9:0] cursor_column;
        logic pointer_on;
        logic [5:0] pointer_row;
    } row_t;
endpackage
