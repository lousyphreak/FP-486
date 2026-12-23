/* Reads a monitor's EDID, and finds the clock for a mode. The table was made
 * from edid-decode's: the progressive modes of CTA-861 (by VIC) and VESA DMT
 * (by ID and standard timing) up to MODE_MAX_KHZ, without repeated pixels. */
#include <string.h>

#include "modes.h"

enum { VGA_TEXT = 0xff };                   /* 720x400 at 70 Hz, not in DMT */

static const struct video_mode table[] = {
    { 25175, { 640, 16, 96, 800 }, { 480, 10, 2, 525 }, 0, 1, 0x00, 0x0000 },
    { 27000, { 720, 16, 62, 858 }, { 480, 9, 6, 525 }, 0, 2, 0x00, 0x0000 },
    { 27000, { 720, 16, 62, 858 }, { 480, 9, 6, 525 }, 0, 3, 0x00, 0x0000 },
    { 74250, { 1280, 110, 40, 1650 }, { 720, 5, 5, 750 }, 3, 4, 0x00, 0x0000 },
    { 148500, { 1920, 88, 44, 2200 }, { 1080, 4, 5, 1125 }, 3, 16, 0x00, 0x0000 },
    { 27000, { 720, 12, 64, 864 }, { 576, 5, 5, 625 }, 0, 17, 0x00, 0x0000 },
    { 27000, { 720, 12, 64, 864 }, { 576, 5, 5, 625 }, 0, 18, 0x00, 0x0000 },
    { 74250, { 1280, 440, 40, 1980 }, { 720, 5, 5, 750 }, 3, 19, 0x00, 0x0000 },
    { 148500, { 1920, 528, 44, 2640 }, { 1080, 4, 5, 1125 }, 3, 31, 0x00, 0x0000 },
    { 74250, { 1920, 638, 44, 2750 }, { 1080, 4, 5, 1125 }, 3, 32, 0x00, 0x0000 },
    { 74250, { 1920, 528, 44, 2640 }, { 1080, 4, 5, 1125 }, 3, 33, 0x00, 0x0000 },
    { 74250, { 1920, 88, 44, 2200 }, { 1080, 4, 5, 1125 }, 3, 34, 0x00, 0x0000 },
    { 148500, { 1280, 440, 40, 1980 }, { 720, 5, 5, 750 }, 3, 41, 0x00, 0x0000 },
    { 148500, { 1280, 110, 40, 1650 }, { 720, 5, 5, 750 }, 3, 47, 0x00, 0x0000 },
    { 59400, { 1280, 1760, 40, 3300 }, { 720, 5, 5, 750 }, 3, 60, 0x00, 0x0000 },
    { 74250, { 1280, 2420, 40, 3960 }, { 720, 5, 5, 750 }, 3, 61, 0x00, 0x0000 },
    { 74250, { 1280, 1760, 40, 3300 }, { 720, 5, 5, 750 }, 3, 62, 0x00, 0x0000 },
    { 148500, { 1920, 638, 44, 2750 }, { 1080, 4, 5, 1125 }, 3, 111, 0x00, 0x0000 },
    { 31500, { 640, 32, 64, 832 }, { 350, 32, 3, 445 }, 1, 0, 0x01, 0x0000 },
    { 31500, { 640, 32, 64, 832 }, { 400, 1, 3, 445 }, 2, 0, 0x02, 0x3119 },
    { 35500, { 720, 36, 72, 936 }, { 400, 1, 3, 446 }, 2, 0, 0x03, 0x0000 },
    { 25175, { 640, 16, 96, 800 }, { 480, 10, 2, 525 }, 0, 0, 0x04, 0x3140 },
    { 31500, { 640, 24, 40, 832 }, { 480, 9, 3, 520 }, 0, 0, 0x05, 0x314c },
    { 31500, { 640, 16, 64, 840 }, { 480, 1, 3, 500 }, 0, 0, 0x06, 0x314f },
    { 36000, { 640, 56, 56, 832 }, { 480, 1, 3, 509 }, 0, 0, 0x07, 0x3159 },
    { 36000, { 800, 24, 72, 1024 }, { 600, 1, 2, 625 }, 3, 0, 0x08, 0x0000 },
    { 40000, { 800, 40, 128, 1056 }, { 600, 1, 4, 628 }, 3, 0, 0x09, 0x4540 },
    { 50000, { 800, 56, 120, 1040 }, { 600, 37, 6, 666 }, 3, 0, 0x0a, 0x454c },
    { 49500, { 800, 16, 80, 1056 }, { 600, 1, 3, 625 }, 3, 0, 0x0b, 0x454f },
    { 56250, { 800, 32, 64, 1048 }, { 600, 1, 3, 631 }, 3, 0, 0x0c, 0x4559 },
    { 73250, { 800, 48, 32, 960 }, { 600, 3, 4, 636 }, 1, 0, 0x0d, 0x0000 },
    { 33750, { 848, 16, 112, 1088 }, { 480, 6, 8, 517 }, 3, 0, 0x0e, 0x0000 },
    { 65000, { 1024, 24, 136, 1344 }, { 768, 3, 6, 806 }, 0, 0, 0x10, 0x6140 },
    { 75000, { 1024, 24, 136, 1328 }, { 768, 3, 6, 806 }, 0, 0, 0x11, 0x614c },
    { 78750, { 1024, 16, 96, 1312 }, { 768, 1, 3, 800 }, 3, 0, 0x12, 0x614f },
    { 94500, { 1024, 48, 96, 1376 }, { 768, 1, 3, 808 }, 3, 0, 0x13, 0x6159 },
    { 115500, { 1024, 48, 32, 1184 }, { 768, 3, 4, 813 }, 1, 0, 0x14, 0x0000 },
    { 108000, { 1152, 64, 128, 1600 }, { 864, 1, 3, 900 }, 3, 0, 0x15, 0x714f },
    { 74250, { 1280, 110, 40, 1650 }, { 720, 5, 5, 750 }, 3, 0, 0x55, 0x81c0 },
    { 68250, { 1280, 48, 32, 1440 }, { 768, 3, 7, 790 }, 1, 0, 0x16, 0x0000 },
    { 79500, { 1280, 64, 128, 1664 }, { 768, 3, 7, 798 }, 2, 0, 0x17, 0x0000 },
    { 102250, { 1280, 80, 128, 1696 }, { 768, 3, 7, 805 }, 2, 0, 0x18, 0x0000 },
    { 117500, { 1280, 80, 136, 1712 }, { 768, 3, 7, 809 }, 2, 0, 0x19, 0x0000 },
    { 140250, { 1280, 48, 32, 1440 }, { 768, 3, 7, 813 }, 1, 0, 0x1a, 0x0000 },
    { 71000, { 1280, 48, 32, 1440 }, { 800, 3, 6, 823 }, 1, 0, 0x1b, 0x0000 },
    { 83500, { 1280, 72, 128, 1680 }, { 800, 3, 6, 831 }, 2, 0, 0x1c, 0x8100 },
    { 106500, { 1280, 80, 128, 1696 }, { 800, 3, 6, 838 }, 2, 0, 0x1d, 0x810f },
    { 122500, { 1280, 80, 136, 1712 }, { 800, 3, 6, 843 }, 2, 0, 0x1e, 0x8119 },
    { 146250, { 1280, 48, 32, 1440 }, { 800, 3, 6, 847 }, 1, 0, 0x1f, 0x0000 },
    { 108000, { 1280, 96, 112, 1800 }, { 960, 1, 3, 1000 }, 3, 0, 0x20, 0x8140 },
    { 148500, { 1280, 64, 160, 1728 }, { 960, 1, 3, 1011 }, 3, 0, 0x21, 0x8159 },
    { 108000, { 1280, 48, 112, 1688 }, { 1024, 1, 3, 1066 }, 3, 0, 0x23, 0x8180 },
    { 135000, { 1280, 16, 144, 1688 }, { 1024, 1, 3, 1066 }, 3, 0, 0x24, 0x818f },
    { 85500, { 1360, 64, 112, 1792 }, { 768, 3, 6, 795 }, 3, 0, 0x27, 0x0000 },
    { 148250, { 1360, 48, 32, 1520 }, { 768, 3, 5, 813 }, 1, 0, 0x28, 0x0000 },
    { 85500, { 1366, 70, 143, 1792 }, { 768, 3, 3, 798 }, 3, 0, 0x51, 0x0000 },
    { 72000, { 1366, 14, 56, 1500 }, { 768, 1, 3, 800 }, 3, 0, 0x56, 0x0000 },
    { 101000, { 1400, 48, 32, 1560 }, { 1050, 3, 4, 1080 }, 1, 0, 0x29, 0x0000 },
    { 121750, { 1400, 88, 144, 1864 }, { 1050, 3, 4, 1089 }, 2, 0, 0x2a, 0x9040 },
    { 88750, { 1440, 48, 32, 1600 }, { 900, 3, 6, 926 }, 1, 0, 0x2e, 0x0000 },
    { 106500, { 1440, 80, 152, 1904 }, { 900, 3, 6, 934 }, 2, 0, 0x2f, 0x9500 },
    { 136750, { 1440, 96, 152, 1936 }, { 900, 3, 6, 942 }, 2, 0, 0x30, 0x950f },
    { 108000, { 1600, 24, 80, 1800 }, { 900, 1, 3, 1000 }, 3, 0, 0x53, 0xa9c0 },
    { 119000, { 1680, 48, 32, 1840 }, { 1050, 3, 6, 1080 }, 1, 0, 0x39, 0x0000 },
    { 146250, { 1680, 104, 176, 2240 }, { 1050, 3, 6, 1089 }, 2, 0, 0x3a, 0xb300 },
    { 148500, { 1920, 88, 44, 2200 }, { 1080, 4, 5, 1125 }, 3, 0, 0x52, 0xd1c0 },
    { 154000, { 1920, 48, 32, 2080 }, { 1200, 3, 6, 1235 }, 1, 0, 0x44, 0x0000 },
    { 28320, { 720, 18, 108, 900 }, { 400, 12, 2, 449 }, 2, 0, 0xff, 0x0000 },
};
#define TABLE_SIZE (int)(sizeof(table) / sizeof(table[0]))

/* DMT IDs by bit, the highest first: EDID bytes 23h and 24h, and an
   Established Timings III descriptor from its byte 6. 0 is a mode that is
   interlaced, too fast or not a VESA one. */
static const u8 established[] = {
    VGA_TEXT, 0, 0x04, 0, 0x05, 0x06, 0x08, 0x09, 0x0a, 0x0b, 0, 0, 0x10, 0x11, 0x12, 0x24
};
static const u8 established3[] = {
    0x01, 0x02, 0x03, 0x07, 0x0e, 0x0c, 0x13, 0x15, 0x16, 0x17, 0x18, 0x19, 0x20, 0x21, 0x23, 0x25, 0x27, 0x2e, 0x2f,
    0x30, 0x31, 0x29, 0x2a, 0x2b, 0x2c, 0x39
};

u32 mode_refresh(const struct video_mode *m)
{
    return (u32)(m->khz * 1000000ull / ((u32)m->h[3] * m->v[3]));
}

/* The same timing, with a clock within 0.5 %. */
static int same_timing(const struct video_mode *a, const struct video_mode *b)
{
    u32 off = a->khz > b->khz ? a->khz - b->khz : b->khz - a->khz;
    return !memcmp(a->h, b->h, sizeof(a->h)) && !memcmp(a->v, b->v, sizeof(a->v)) && a->sync == b->sync &&
           off < b->khz / 200;
}

/* Adds a mode unless its timing is there. A CTA mode keeps its VIC. Returns
   its place, or -1. */
static int add_mode(struct monitor *monitor, const struct video_mode *mode)
{
    int i;
    for (i = 0; i < monitor->count; i++) {
        struct video_mode *known = &monitor->modes[i];
        if (same_timing(known, mode) && (known->vic == mode->vic || !known->vic || !mode->vic)) {
            if (mode->vic)
                *known = *mode;
            return i;
        }
    }
    if (i == (int)(sizeof(monitor->modes) / sizeof(monitor->modes[0])))
        return -1;
    monitor->modes[monitor->count++] = *mode;
    return i;
}

static void add_known(struct monitor *monitor, unsigned vic, unsigned dmt, unsigned standard)
{
    int i;
    for (i = 0; i < TABLE_SIZE; i++)
        if ((vic && table[i].vic == vic) || (dmt && table[i].dmt == dmt) ||
            (standard && table[i].standard == standard))
            add_mode(monitor, &table[i]);
}

/* An 18-byte detailed timing. -1 if it is interlaced, has no separate
   syncs, or is damaged. */
static int add_detailed(struct monitor *monitor, const u8 *d)
{
    struct video_mode m;
    unsigned h_blank = d[3] | (d[4] & 0x0f) << 8, v_blank = d[6] | (d[7] & 0x0f) << 8;
    memset(&m, 0, sizeof(m));
    m.khz = (d[0] | d[1] << 8) * 10u;
    m.h[0] = d[2] | (d[4] & 0xf0) << 4;
    m.h[1] = d[8] | (d[11] & 0xc0) << 2;
    m.h[2] = d[9] | (d[11] & 0x30) << 4;
    m.h[3] = m.h[0] + h_blank;
    m.v[0] = d[5] | (d[7] & 0xf0) << 4;
    m.v[1] = d[10] >> 4 | (d[11] & 0x0c) << 2;
    m.v[2] = (d[10] & 0x0f) | (d[11] & 0x03) << 4;
    m.v[3] = m.v[0] + v_blank;
    if (!m.khz || !m.h[0] || !m.v[0] || (d[17] & 0x98) != 0x18 || !m.h[2] || !m.v[2] ||
        (unsigned)m.h[1] + m.h[2] > h_blank || (unsigned)m.v[1] + m.v[2] > v_blank)
        return -1;
    m.h[1] += d[15];                        /* Borders */
    m.v[1] += d[16];
    m.sync = (d[17] & 2 ? MODE_HSYNC : 0) | (d[17] & 4 ? MODE_VSYNC : 0);
    return add_mode(monitor, &m);
}

static void add_bits(struct monitor *monitor, const u8 *bits, const u8 *ids, int count)
{
    int i;
    for (i = 0; i < count; i++)
        if (bits[i / 8] & 0x80 >> i % 8)
            add_known(monitor, 0, ids[i], 0);
}

static void add_standard(struct monitor *monitor, const u8 *d, int count)
{
    for (; count--; d += 2)
        add_known(monitor, 0, 0, d[0] << 8 | d[1]);
}

static void parse_descriptor(struct monitor *monitor, const u8 *d)
{
    int i;
    if (d[0] || d[1])
        add_detailed(monitor, d);
    else if (d[3] == 0xfc) {
        for (i = 0; i < 13 && d[5 + i] != '\n'; i++)
            monitor->name[i] = d[5 + i] >= ' ' && d[5 + i] < 127 ? d[5 + i] : '?';
        while (i && monitor->name[i - 1] == ' ')
            i--;
        monitor->name[i] = 0;
    } else if (d[3] == 0xf7)
        add_bits(monitor, d + 6, established3, sizeof(established3));
    else if (d[3] == 0xfa)
        add_standard(monitor, d + 5, 6);
}

static void parse_cta(struct monitor *monitor, const u8 *b)
{
    int details = b[2] >= 4 && b[2] <= 127 ? b[2] : 127, at = 4, i;
    while (b[1] >= 3 && at < details) {
        int tag = b[at] >> 5, length = b[at] & 31;
        const u8 *d = b + at + 1;
        at += 1 + length;
        if (at > details)
            break;
        if (tag == 2)                       /* Bit 7 marks native modes up to 64 */
            for (i = 0; i < length; i++)
                add_known(monitor, d[i] >= 129 && d[i] <= 192 ? d[i] & 127 : d[i], 0, 0);
        else if (tag == 3 && length >= 5 && d[0] == 0x03 && d[1] == 0x0c && d[2] == 0x00) {
            monitor->hdmi = 1;
            if (length >= 7 && d[6])
                monitor->max_khz = d[6] * 5000u;
        } else if (tag == 7 && length >= 2 && d[0] == 0)
            monitor->range_selectable = (d[1] & 0x40) != 0;
    }
    if (b[2] >= 4)
        for (at = b[2]; at <= 127 - 18 && (b[at] || b[at + 1]); at += 18)
            add_detailed(monitor, b + at);
}

static int checksum(const u8 *b)
{
    int i, sum = 0;
    for (i = 0; i < 128; i++)
        sum += b[i];
    return sum & 0xff;
}

static int before(const struct video_mode *a, const struct video_mode *b)
{
    if (a->h[0] != b->h[0])
        return a->h[0] < b->h[0];
    if (a->v[0] != b->v[0])
        return a->v[0] < b->v[0];
    return mode_refresh(a) < mode_refresh(b);
}

/* Keeps what the output and the monitor can do, sorted. */
static void finish(struct monitor *monitor)
{
    struct video_mode preferred;
    int i, j, count = 0;
    memset(&preferred, 0, sizeof(preferred));
    if (monitor->preferred >= 0)
        preferred = monitor->modes[monitor->preferred];
    for (i = 0; i < monitor->count; i++) {
        struct video_mode m = monitor->modes[i];
        if (m.khz > MODE_MAX_KHZ || m.khz > monitor->max_khz || !mode_clock(m.khz))
            continue;
        for (j = count++; j && before(&m, &monitor->modes[j - 1]); j--)
            monitor->modes[j] = monitor->modes[j - 1];
        monitor->modes[j] = m;
    }
    monitor->count = count;
    monitor->preferred = -1;
    for (i = 0; i < count; i++)
        if (preferred.khz && same_timing(&monitor->modes[i], &preferred))
            monitor->preferred = i;
}

void modes_all(struct monitor *monitor)
{
    int i;
    memset(monitor, 0, sizeof(*monitor));
    monitor->hdmi = 1;
    monitor->max_khz = MODE_MAX_KHZ;
    monitor->preferred = -1;
    for (i = 0; i < TABLE_SIZE; i++)
        add_mode(monitor, &table[i]);
    finish(monitor);
}

int edid_parse(struct monitor *monitor, const u8 *e)
{
    static const u8 header[8] = { 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 };
    int i;
    memset(monitor, 0, sizeof(*monitor));
    if (memcmp(e, header, 8) || checksum(e))
        return 0;
    monitor->max_khz = 165000;
    monitor->preferred = e[54] || e[55] ? add_detailed(monitor, e + 54) : -1;
    for (i = 54; i < 126; i += 18)
        parse_descriptor(monitor, e + i);
    add_bits(monitor, e + 0x23, established, sizeof(established));
    add_standard(monitor, e + 38, 8);
    if (e[126] && e[128] == 2 && !checksum(e + 128))
        parse_cta(monitor, e + 128);
    if (monitor->hdmi)
        add_known(monitor, 1, 0, 0);        /* All HDMI monitors take 640x480 */
    finish(monitor);
    return 1;
}

u32 mode_clock(u32 khz)
{
    /* Pixel clock = 200 MHz / divide * eighths / 8 / serial / 5. The phase
       detector needs 10 MHz, the VCO 600 to 1200 MHz. The first of equal
       settings has the fastest phase detector, for low jitter. */
    u32 divide, serial, best = 0, best_error = 5001;            /* 0.5 % */
    if (khz < 1000 || khz > MODE_MAX_KHZ)
        return 0;
    for (divide = 1; divide <= 20; divide++)
        for (serial = 1; serial <= 25; serial++) {
            u32 wanted = khz * divide * serial, eighths = (wanted + 2500) / 5000, got = eighths * 5000;
            u32 vco = eighths * 25000 / divide, error;
            if (eighths < 16 || eighths > 512 || vco < 600000 || vco > 1200000)
                continue;
            error = (u32)((got > wanted ? got - wanted : wanted - got) * 1000000ull / wanted);
            if (error < best_error) {
                best_error = error;
                best = divide << 17 | eighths << 7 | serial;
            }
        }
    return best;
}
