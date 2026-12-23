// Runtime video mode description.

package hdmi_pkg;

// Everything the hdmi module needs to know about a video mode besides its clocks.
//
// The fields match an EDID Detailed Timing Descriptor: active size, front porch and sync width
// are copied directly, and total = active + blanking.
typedef struct packed {
    logic [12:0] h_active;
    logic [12:0] h_front;
    logic [12:0] h_sync;
    logic [12:0] h_total;
    logic [11:0] v_active;
    logic [11:0] v_front;
    logic [11:0] v_sync;
    logic [11:0] v_total;
    logic hsync_positive;
    logic vsync_positive;
    // CTA-861 video id code, 0 for modes without one (e.g. VESA DMT and CVT modes).
    logic [6:0] video_id_code;
    // Q1:Q0 of the AVI InfoFrame: 0 = default for the mode, 1 = limited (16-235), 2 = full (0-255).
    // Only send 1 or 2 if the sink's EDID says that the RGB quantization range is selectable.
    logic [1:0] rgb_quantization_range;
    // Send DVI: no data islands, guard bands or audio. Needed if the EDID has no HDMI vendor block.
    logic dvi;
} video_mode_t;

// See CEA-861-D for more specifics on the formats described below.
// Returns 640x480 for unsupported codes.
function automatic video_mode_t cta_video_mode(input int video_id_code);
    video_mode_t m;
    m = '0;
    m.video_id_code = 7'(video_id_code);
    case (video_id_code)
        2, 3:
        begin
            m.h_active = 13'd720; m.h_front = 13'd16; m.h_sync = 13'd62; m.h_total = 13'd858;
            m.v_active = 12'd480; m.v_front = 12'd9; m.v_sync = 12'd6; m.v_total = 12'd525;
        end
        4, 19:
        begin
            m.h_active = 13'd1280; m.h_front = video_id_code == 4 ? 13'd110 : 13'd440; m.h_sync = 13'd40; m.h_total = video_id_code == 4 ? 13'd1650 : 13'd1980;
            m.v_active = 12'd720; m.v_front = 12'd5; m.v_sync = 12'd5; m.v_total = 12'd750;
            m.hsync_positive = 1'b1; m.vsync_positive = 1'b1;
        end
        16, 34:
        begin
            m.h_active = 13'd1920; m.h_front = 13'd88; m.h_sync = 13'd44; m.h_total = 13'd2200;
            m.v_active = 12'd1080; m.v_front = 12'd4; m.v_sync = 12'd5; m.v_total = 12'd1125;
            m.hsync_positive = 1'b1; m.vsync_positive = 1'b1;
        end
        17, 18:
        begin
            m.h_active = 13'd720; m.h_front = 13'd12; m.h_sync = 13'd64; m.h_total = 13'd864;
            m.v_active = 12'd576; m.v_front = 12'd5; m.v_sync = 12'd5; m.v_total = 12'd625;
        end
        95, 97, 105, 107:
        begin
            m.h_active = 13'd3840; m.h_front = 13'd176; m.h_sync = 13'd88; m.h_total = 13'd4400;
            m.v_active = 12'd2160; m.v_front = 12'd8; m.v_sync = 12'd10; m.v_total = 12'd2250;
            m.hsync_positive = 1'b1; m.vsync_positive = 1'b1;
        end
        default:
        begin
            m.video_id_code = 7'd1;
            m.h_active = 13'd640; m.h_front = 13'd16; m.h_sync = 13'd96; m.h_total = 13'd800;
            m.v_active = 12'd480; m.v_front = 12'd10; m.v_sync = 12'd2; m.v_total = 12'd525;
        end
    endcase
    return m;
endfunction

endpackage
