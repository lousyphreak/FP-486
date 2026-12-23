/* The HDMI output's video modes (modes.c): what a monitor takes, and the
 * settings of rtl/video/video_output.sv for it. */
#ifndef FP486_MODES_H
#define FP486_MODES_H

#include "hw.h"

/* The fastest pixel clock: 1920x1200 at 60 Hz with reduced blanking. */
#define MODE_MAX_KHZ 154000u

enum { MODE_HSYNC = 1, MODE_VSYNC = 2 };    /* Positive polarity */

/* A timing in the order of an EDID: active, front porch, sync, total. */
struct video_mode {
    u32 khz;
    u16 h[4], v[4];
    u8 sync, vic, dmt;
    u16 standard;                           /* As an EDID standard timing */
};

struct monitor {
    char name[14];
    int hdmi;                               /* Otherwise DVI: no sound */
    int range_selectable;                   /* Takes full range RGB if told so */
    u32 max_khz;
    int preferred;                          /* Into modes, or -1 */
    int count;
    struct video_mode modes[96];            /* By size, then rate */
};

/* Every known mode, for a monitor without an EDID. */
void modes_all(struct monitor *monitor);
/* The modes in 256 bytes of EDID (blocks 0 and 1). 0 if it is not one. */
int edid_parse(struct monitor *monitor, const u8 *edid);
/* Port 554h's register 6 for a pixel clock of the 200 MHz reference, or 0. */
u32 mode_clock(u32 khz);
/* In thousandths of a hertz. */
u32 mode_refresh(const struct video_mode *mode);

#endif
