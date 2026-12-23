/* The display's refresh rate (528h), and the HDMI output's mode (554h).
 *
 * Programs see a vertical retrace in step with HDMI, so that what they change
 * at the retrace appears whole. VGA's text and 320x200 modes run at 70 Hz on
 * a monitor of their day, though, and some games take their speed from it:
 * for those, bit 0 of 528h gives modes faster than HDMI their own rate.
 *
 * The HDMI mode is independent of the PC's: the picture is scaled to it. The
 * monitor tells its modes in its EDID, which the Pico reads. A reset of the
 * PC goes back to 720p and clears the rest. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if !defined(FP486_HOST) && !defined(FP486_WIN) && !defined(FP486_PM)
#include <conio.h>
#endif

#include "fp486.h"
#include "hw.h"

/* Registers of HDMI_MODE (rtl/video/video_output.sv) */
enum { HDMI_STATUS, HDMI_H1, HDMI_H2, HDMI_V1, HDMI_V2, HDMI_FLAGS, HDMI_CLOCK, HDMI_LOOK };
enum { HDMI_RUNNING = 1 };
enum { EDID_BUSY = 4, EDID_READY = 8 };

const char *const hdmi_filters[3] = { "NEAREST", "SHARP", "HQ4X" };

int video_present(void)
{
    return in32(VIDEO_TIMING) <= 1;
}

int video_own_rate(void)
{
    return in32(VIDEO_TIMING) == 1;
}

static u32 hdmi_read(u32 reg)
{
    out32(HDMI_MODE, reg);
    in32(HDMI_MODE);                        /* The first one may be too early */
    return in32(HDMI_MODE);
}

static void hdmi_write(u32 reg, u32 value)
{
    out32(HDMI_MODE, reg << 28 | value);
}

int hdmi_present(void)
{
    return hdmi_read(HDMI_STATUS) >> 24 == 'V';
}

int hdmi_filter(void)
{
    int filter = hdmi_read(HDMI_LOOK) & 3;
    return filter < 3 ? filter : 0;
}

int hdmi_crt(void)
{
    return hdmi_read(HDMI_LOOK) >> 2 & 1;
}

void hdmi_look(int filter, int crt)
{
    hdmi_write(HDMI_LOOK, filter | (crt ? 4 : 0));
}

void hdmi_mode(struct video_mode *m)
{
    u32 h1 = hdmi_read(HDMI_H1), h2 = hdmi_read(HDMI_H2), v1 = hdmi_read(HDMI_V1), v2 = hdmi_read(HDMI_V2);
    u32 flags = hdmi_read(HDMI_FLAGS), clock = hdmi_read(HDMI_CLOCK), divide = (clock >> 17) * (clock & 127);
    memset(m, 0, sizeof(*m));
    m->h[0] = h1 & 0x1fff;
    m->h[1] = h1 >> 13 & 0x1fff;
    m->h[2] = h2 & 0x1fff;
    m->h[3] = h2 >> 13 & 0x1fff;
    m->v[0] = v1 & 0xfff;
    m->v[1] = v1 >> 12 & 0xfff;
    m->v[2] = v2 & 0xfff;
    m->v[3] = v2 >> 12 & 0xfff;
    m->sync = (flags & 0x800 ? MODE_HSYNC : 0) | (flags & 0x400 ? MODE_VSYNC : 0);
    m->vic = flags >> 3 & 127;
    m->khz = divide ? (clock >> 7 & 1023) * 5000 / divide : 0;
}

int hdmi_same(const struct video_mode *a, const struct video_mode *b)
{
    return !memcmp(a->h, b->h, sizeof(a->h)) && !memcmp(a->v, b->v, sizeof(a->v)) &&
           mode_clock(a->khz) == mode_clock(b->khz);
}

static int edid_block(u8 *data, unsigned block)
{
    u32 start = BIOS_TICKS, status;
    int i;
    while (inp(PICO_STATUS) & EDID_BUSY)
        if (BIOS_TICKS - start > 18)
            return 0;
    outp(PICO_STATUS, block);
    do {
        status = inp(PICO_STATUS);
        if (status == 0xff || !(status & 2) || BIOS_TICKS - start > 36)
            return 0;
        poll_pause();
    } while (!(status & (EDID_BUSY | EDID_READY)) || status & EDID_BUSY);
    for (i = 0; i < 128; i++)
        data[i] = (u8)inp(PICO_EDID);
    return 1;
}

int hdmi_monitor(struct monitor *monitor)
{
    static u8 edid[256];
    memset(edid, 0, sizeof(edid));
    if (edid_block(edid, 0) && (!edid[126] || edid_block(edid + 128, 1)) && edid_parse(monitor, edid) &&
        monitor->count)
        return 1;
    modes_all(monitor);
    return 0;
}

int hdmi_switch(const struct monitor *monitor, const struct video_mode *m)
{
    u32 clock = mode_clock(m->khz), before = hdmi_read(HDMI_STATUS), start = BIOS_TICKS, status;
    /* CTA modes have the limited range of RGB by default, and we send the
       full one. */
    u32 flags = !monitor->hdmi ? 1 : m->vic << 3 | (monitor->range_selectable ? 2 : 0) << 1;
    if (!clock)
        return 0;
    if (m->sync & MODE_HSYNC)
        flags |= 0x800;
    if (m->sync & MODE_VSYNC)
        flags |= 0x400;
    hdmi_write(HDMI_H1, m->h[0] | (u32)m->h[1] << 13);
    hdmi_write(HDMI_H2, m->h[2] | (u32)m->h[3] << 13);
    hdmi_write(HDMI_V1, m->v[0] | (u32)m->v[1] << 12);
    hdmi_write(HDMI_V2, m->v[2] | (u32)m->v[3] << 12);
    hdmi_write(HDMI_FLAGS, flags);
    hdmi_write(HDMI_CLOCK, clock);
    do {
        status = hdmi_read(HDMI_STATUS);
        if ((status ^ before) & 0xf0 && status & HDMI_RUNNING)
            return !((status ^ before) & 0xf00);
    } while (BIOS_TICKS - start < 18);
    return 0;
}

void hdmi_format(char *text, size_t size, const struct video_mode *m)
{
    u32 hz = (mode_refresh(m) + 50) / 100;
    if (hz % 10)
        snprintf(text, size, "%ux%u %u.%u Hz", m->h[0], m->v[0], hz / 10, hz % 10);
    else
        snprintf(text, size, "%ux%u %u Hz", m->h[0], m->v[0], hz / 10);
}

void show_video(void)
{
    struct video_mode mode;
    char text[32];
    if (video_present())
        out("Display    %s\n", video_own_rate() ? "70 Hz modes emulated at 70 Hz" : "in step with HDMI in every mode");
    if (hdmi_present()) {
        hdmi_mode(&mode);
        hdmi_format(text, sizeof(text), &mode);
        out("HDMI       %s, filter %s%s\n", text, hdmi_filters[hdmi_filter()], hdmi_crt() ? ", CRT look" : "");
    }
}

static struct monitor monitor;

static void list_modes(int known)
{
    struct video_mode now;
    char text[32];
    int i;
    if (known)
        out("%s, %s. Modes up to %u MHz:\n", monitor.name[0] ? monitor.name : "Monitor",
            monitor.hdmi ? "HDMI" : "DVI (no sound)", MODE_MAX_KHZ / 1000);
    hdmi_mode(&now);
    for (i = 0; i < monitor.count; i++) {
        const struct video_mode *m = &monitor.modes[i];
        hdmi_format(text, sizeof(text), m);
        out("  %-20s%3u.%02u MHz%s%s\n", text, m->khz / 1000, m->khz % 1000 / 10,
            i == monitor.preferred ? "  preferred" : "", hdmi_same(m, &now) ? "  now" : "");
    }
}

/* The mode of this size whose rate is nearest to hz, and 60 Hz if that is 0.
   CTA's timing is the usual one for TVs. */
static const struct video_mode *find_mode(unsigned width, unsigned height, unsigned hz)
{
    const struct video_mode *best = NULL;
    u32 wanted = hz ? hz * 1000 : 60000, best_off = 0;
    int i;
    for (i = 0; i < monitor.count; i++) {
        const struct video_mode *m = &monitor.modes[i];
        u32 rate = mode_refresh(m), off = rate > wanted ? rate - wanted : wanted - rate;
        if (m->h[0] != width || m->v[0] != height || (hz && off > 1000))
            continue;
        off = off / 500 * 2 + !m->vic;
        if (!best || off < best_off) {
            best = m;
            best_off = off;
        }
    }
    return best;
}

/* Whether the user sees the new mode. */
static int confirmed(void)
{
#if defined(FP486_HOST)
    return getenv("FP486_ANSWER") != NULL;
#elif defined(FP486_WIN) || defined(FP486_PM)
    return 0;                               /* They ask in a window of their own */
#else
    u32 start = BIOS_TICKS;
    while (kbhit())
        getch();
    while (BIOS_TICKS - start < HDMI_CONFIRM_SECONDS * 182 / 10)
        if (kbhit()) {
            int key = getch();
            if (key == 'y' || key == 'Y')
                return 1;
            if (key == 'n' || key == 'N' || key == 27)
                return 0;
        }
    return 0;
#endif
}

static int change_mode(const struct video_mode *mode, int ask)
{
    struct video_mode old;
    char text[32];
    hdmi_mode(&old);
    hdmi_format(text, sizeof(text), mode);
    if (!hdmi_switch(&monitor, mode)) {
        out("The clock for %s did not start.\n", text);
        return 1;
    }
    out("HDMI       %s\n", text);
    if (!ask)
        return 0;
    out("Keep this mode? (Y/N, back in %d seconds) ", HDMI_CONFIRM_SECONDS);
    if (confirmed()) {
        outs("Yes");
        return 0;
    }
    hdmi_switch(&monitor, &old);
    outs("No, the old mode is back.");
    return 1;
}

int cmd_video(int argc, char **argv)
{
    const struct video_mode *mode;
    unsigned width = 0, height = 0, hz = 0;
    int i, j, list = 0, all = 0, yes = 0, rate = -1, look = -1, known;
    char end;
    if (!video_present()) {
        outs("This bitstream cannot change the refresh rate.");
        return 1;
    }
    for (i = 0; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "/60") || !strcmp(a, "/70"))
            rate = a[1] == '7';
        else if (!stricmp(a, "/LIST"))
            list = 1;
        else if (!stricmp(a, "/ALL"))
            all = 1;
        else if (!stricmp(a, "/Y"))
            yes = 1;
        else if (!stricmp(a, "/CRT") || !stricmp(a, "/NOCRT")) {
            if (look < 0)
                look = hdmi_filter() | hdmi_crt() << 2;
            look = (look & 3) | (a[1] == 'N' || a[1] == 'n' ? 0 : 4);
        } else if (a[0] == '/') {
            for (j = 0; j < 3 && stricmp(a + 1, hdmi_filters[j]); j++)
                ;
            if (j == 3)
                return usage_error(a);
            if (look < 0)
                look = hdmi_crt() << 2;
            look = (look & 4) | j;
        } else if (width || (sscanf(a, "%ux%u%c", &width, &height, &end) != 2 &&
                             sscanf(a, "%ux%u@%u%c", &width, &height, &hz, &end) != 3))
            return usage_error(a);
    }
    if ((list || all || width || look >= 0) && !hdmi_present()) {
        outs("This bitstream cannot change the HDMI mode.");
        return 1;
    }
    if (rate >= 0)
        out32(VIDEO_TIMING, rate);
    if (look >= 0)
        hdmi_look(look & 3, look & 4);
    if (list || all || width) {
        known = hdmi_monitor(&monitor);
        if (!known)
            outs("The monitor's EDID cannot be read. These are all known modes, it may not take them.");
        else if (all) {
            struct monitor mine = monitor;
            modes_all(&monitor);
            monitor.hdmi = mine.hdmi;
            monitor.range_selectable = mine.range_selectable;
            known = 0;
        }
        if (width) {
            mode = find_mode(width, height, hz);
            if (!mode) {
                out("No such mode: %ux%u. FP486 VIDEO /LIST shows them.\n", width, height);
                return 1;
            }
            return change_mode(mode, !yes);
        }
        list_modes(known);
        return 0;
    }
    show_video();
    return 0;
}
