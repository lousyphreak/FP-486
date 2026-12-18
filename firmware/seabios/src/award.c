// FP-486 POST and Setup, adapted from EastCation/SeaAwardBIOS b8f756ad.
// Copyright (C) 2026  The SeaBIOS authors
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "biosvar.h"
#include "bregs.h"
#include "fw/qmtech486.h"
#include "hw/pci.h"
#include "hw/pci_ids.h"
#include "hw/pci_regs.h"
#include "hw/pcidevice.h"
#include "hw/ps2port.h"
#include "hw/qmtech_fat.h"
#include "hw/qmtech_sd.h"
#include "hw/rtc.h"
#include "malloc.h"
#include "output.h"
#include "stacks.h"
#include "string.h"
#include "util.h"
#include "x86.h"
#include "award_logo.h"

#define ATTR_NORMAL         0x1f
#define ATTR_TITLE          0x1f
#define ATTR_VALUE          0x1e
#define ATTR_SELECT         0x60
#define ATTR_BOX            0x1f
#define ATTR_HELP           0x17
#define ATTR_SHADOW         0x00
#define ATTR_POST           0x07
#define ATTR_POST_TITLE     0x0f
#define ATTR_POST_PROMPT    0x0e

static int
award_key(void)
{
    int key;
    do {
        key = get_keystroke_full(1000);
    } while (key < 0);
    return key;
}

static void
award_vga_put(int row, int col, u8 ch, u8 attr)
{
    if (row < 0 || row >= 25 || col < 0 || col >= 80)
        return;
    ((volatile u16 *)0xb8000)[row * 80 + col] = (attr << 8) | ch;
}

static void
award_vga_fill(int row, int col, int width, u8 attr)
{
    int i;
    for (i = 0; i < width; i++)
        award_vga_put(row, col + i, ' ', attr);
}

static void
award_vga_write(int row, int col, const char *s, u8 attr)
{
    while (*s) {
        award_vga_put(row, col++, *s, attr);
        s++;
    }
}

static void
award_vga_center(int row, const char *s, u8 attr)
{
    award_vga_write(row, (80 - strlen(s)) / 2, s, attr);
}

static void
award_vga_box(int x, int y, int w, int h, u8 attr)
{
    int i;
    award_vga_put(y, x, 0xc9, attr);
    award_vga_put(y, x + w - 1, 0xbb, attr);
    award_vga_put(y + h - 1, x, 0xc8, attr);
    award_vga_put(y + h - 1, x + w - 1, 0xbc, attr);
    for (i = 1; i < w - 1; i++) {
        award_vga_put(y, x + i, 0xcd, attr);
        award_vga_put(y + h - 1, x + i, 0xcd, attr);
    }
    for (i = 1; i < h - 1; i++) {
        award_vga_put(y + i, x, 0xba, attr);
        award_vga_put(y + i, x + w - 1, 0xba, attr);
    }
}

static void
award_draw_frame(const char *title, int footer_sep)
{
    int r, c;
    for (r = 1; r < 24; r++)
        award_vga_fill(r, 1, 78, ATTR_NORMAL);
    award_vga_put(0, 0, 0xc9, ATTR_BOX);
    award_vga_put(0, 79, 0xbb, ATTR_BOX);
    for (c = 1; c < 79; c++)
        award_vga_put(0, c, 0xcd, ATTR_BOX);
    award_vga_put(24, 0, 0xc8, ATTR_BOX);
    award_vga_put(24, 79, 0xbc, ATTR_BOX);
    for (c = 1; c < 79; c++)
        award_vga_put(24, c, 0xcd, ATTR_BOX);
    for (r = 1; r < 24; r++) {
        award_vga_put(r, 0, 0xba, ATTR_BOX);
        award_vga_put(r, 79, 0xba, ATTR_BOX);
    }
    award_vga_put(2, 0, 0xcc, ATTR_BOX);
    award_vga_put(2, 79, 0xb9, ATTR_BOX);
    for (c = 1; c < 79; c++)
        award_vga_put(2, c, 0xcd, ATTR_BOX);
    award_vga_center(1, title, ATTR_TITLE);
    if (footer_sep) {
        award_vga_put(21, 0, 0xcc, ATTR_BOX);
        award_vga_put(21, 79, 0xb9, ATTR_BOX);
        for (c = 1; c < 79; c++)
            award_vga_put(21, c, 0xcd, ATTR_BOX);
    }
}

static void
award_draw_main_item(const char *name, int bar_x, int text_x, int row,
                     int selected)
{
    if (selected) {
        award_vga_fill(row, bar_x, 37, ATTR_SELECT);
        award_vga_write(row, text_x, name, ATTR_SELECT);
    } else {
        award_vga_write(row, text_x, name, ATTR_NORMAL);
    }
}

static void
award_draw_shadow(int x, int y, int w, int h)
{
    int i;
    for (i = 1; i <= h; i++)
        award_vga_fill(y + i, x + 1, w, ATTR_SHADOW);
}

static void
award_popup_title(int x, int w, int row, const char *s, u8 attr)
{
    award_vga_write(row, x + (w - strlen(s)) / 2, s, attr);
}

static int
award_popup(const char *title, const char *const *choices, int n, int current,
            int anchor)
{
    if (n <= 0)
        return -1;
    int i, w = strlen(title) + 4;
    for (i = 0; i < n; i++) {
        int len = strlen(choices[i]) + 4;
        if (len > w)
            w = len;
    }
    if (w > 76)
        w = 76;
    int h = n + 4;
    if (h > 20)
        h = 20;
    int x = (80 - w) / 2;
    int y = anchor + 1;
    if (y + h > 23)
        y = 23 - h;
    if (y < 3)
        y = 3;
    if (current < 0 || current >= n)
        current = 0;
    for (;;) {
        award_draw_shadow(x, y, w, h);
        for (i = 1; i < h - 1; i++)
            award_vga_fill(y + i, x + 1, w - 2, ATTR_NORMAL);
        award_vga_box(x, y, w, h, ATTR_BOX);
        award_popup_title(x, w, y, title, ATTR_TITLE);
        int top = current / 16 * 16;
        for (i = top; i < n && i < top + 16; i++) {
            int row = y + 2 + i - top;
            if (i == current) {
                award_vga_fill(row, x + 1, w - 2, ATTR_SELECT);
                award_popup_title(x, w, row, choices[i], ATTR_SELECT);
            } else {
                award_popup_title(x, w, row, choices[i], ATTR_NORMAL);
            }
        }
        int k = award_key();
        int scan = k >> 8;
        if (scan == 0x01)
            return -1;
        if (scan == 0x1c)
            return current;
        if (scan == 0x48) {
            if (current > 0)
                current--;
            else
                current = n - 1;
        } else if (scan == 0x50) {
            if (current + 1 < n)
                current++;
            else
                current = 0;
        } else if (scan == 0x49) {
            current -= 4;
            if (current < 0)
                current = 0;
        } else if (scan == 0x51) {
            current += 4;
            if (current >= n)
                current = n - 1;
        } else if (scan == 0x47) {
            current = 0;
        } else if (scan == 0x4f) {
            current = n - 1;
        }
    }
}

static int
award_confirm(const char *msg)
{
    int w = strlen(msg) + 8;
    if (w < 34)
        w = 34;
    if (w > 76)
        w = 76;
    int h = 6;
    int x = (80 - w) / 2;
    int y = 9;
    int r;
    award_draw_shadow(x, y, w, h);
    for (r = 1; r < h - 1; r++)
        award_vga_fill(y + r, x + 1, w - 2, ATTR_NORMAL);
    award_vga_box(x, y, w, h, ATTR_BOX);
    award_popup_title(x, w, y + 2, msg, ATTR_VALUE);
    award_popup_title(x, w, y + 3, "(Y/N)", ATTR_NORMAL);
    for (;;) {
        int k = award_key();
        int scan = k >> 8;
        int ascii = k & 0xff;
        if (scan == 0x01 || ascii == 'n' || ascii == 'N')
            return 0;
        if (scan == 0x1c || ascii == 'y' || ascii == 'Y')
            return 1;
    }
}

// A mode set after POST restores the ordinary font and cursor for the OS.
static void
award_mode(int hide_cursor)
{
    struct bregs br = { .flags = F_IF, .ax = 3 };
    call16_int(0x10, &br);
    if (hide_cursor) {
        br.ax = 0x0100;
        br.cx = 0x2000;
        call16_int(0x10, &br);
    }
}

static void
award_logo_draw(void)
{
    void *font = malloc_tmplow(sizeof(AwardLogoFont));
    if (!font)
        return;
    memcpy(font, AwardLogoFont, sizeof(AwardLogoFont));
    struct bregs br = {
        .flags = F_IF, .ax = 0x1100, .bx = 0x1000,
        .cx = AWARD_LOGO_CELLS, .dx = AWARD_LOGO_BASE,
        .es = FLATPTR_TO_SEG(font), .bp = FLATPTR_TO_OFFSET(font),
    };
    call16_int(0x10, &br);
    free(font);
    for (int i = 0; i < AWARD_LOGO_CELLS; i++)
        if (AwardLogoColor[i])
            award_vga_put(i / AWARD_LOGO_COLS, 80 - AWARD_LOGO_COLS + i % AWARD_LOGO_COLS,
                          AWARD_LOGO_BASE + i, AwardLogoColor[i] == 1 ? 0x0e : 0x0a);
}

static void
award_notice(const char *msg)
{
    award_draw_shadow(3, 10, 74, 5);
    for (int i = 11; i <= 13; i++)
        award_vga_fill(i, 4, 72, ATTR_NORMAL);
    award_vga_box(3, 10, 74, 5, ATTR_BOX);
    award_popup_title(3, 74, 12, msg, ATTR_VALUE);
}

static void
award_error(const char *msg)
{
    award_notice(msg);
    award_popup_title(3, 74, 14, " Press any key ", ATTR_NORMAL);
    award_key();
}

enum {
    DATE, TIME, HDD, PRIMARY_SLAVE, CD, SECONDARY_SLAVE, FDD, DRIVE_B,
    BASE_MEM, EXT_MEM, TOTAL_MEM, FIRST, SECOND, THIRD, NUMLOCK,
    VIDEO, SOUND, IRQ, DMA8, DMA16, SYNTH, SSID, KEY, RADIO, SCAN
};

struct award_field {
    const char *name, *key, *fallback;
    const char *choices[5];
};

static const struct award_field Fields[] = {
    [DATE] = { "Date (mm:dd:yy)" },
    [TIME] = { "Time (hh:mm:ss)" },
    [HDD] = { "IDE Primary Master", "HDD", "HDD.IMG" },
    [PRIMARY_SLAVE] = { "IDE Primary Slave" },
    [CD] = { "IDE Secondary Master", "CD", "CD.CUE / CD.ISO" },
    [SECONDARY_SLAVE] = { "IDE Secondary Slave" },
    [FDD] = { "Drive A", "FDD", "FDD.IMG" },
    [DRIVE_B] = { "Drive B" },
    [BASE_MEM] = { "Base Memory" },
    [EXT_MEM] = { "Extended Memory" },
    [TOTAL_MEM] = { "Total Memory" },
    [FIRST] = { "First Boot Device", "BOOT", "HDD" },
    [SECOND] = { "Second Boot Device", "BOOT2", "" },
    [THIRD] = { "Third Boot Device" },
    [NUMLOCK] = { "Boot Up NumLock Status", "NUMLOCK", "Off", { "Off", "On" } },
    [VIDEO] = { "VGA Retrace Rate", "VIDEO", "60", { "60", "70" } },
    [SOUND] = { "Sound Blaster", "SB_TYPE", "6", { "3", "4", "6" } },
    [IRQ] = { "IRQ", "SB_IRQ", "5", { "2", "5", "7", "10" } },
    [DMA8] = { "8-bit DMA", "SB_DMA", "1", { "0", "1", "3" } },
    [DMA16] = { "16-bit DMA", "SB_HDMA", "5", { "5", "6", "7", "Shared" } },
    [SYNTH] = { "Roland ROM Pack", "SYNTH", "" },
    [SSID] = { "Startup Network", "WLAN_SSID", "" },
    [KEY] = { "Wireless Key", "WLAN_KEY", "" },
    [RADIO] = { "Wireless Mode", "WLAN_MODE", "G", { "G", "N" } },
    [SCAN] = { "Scan for Networks" },
};

static int
award_value(int id, char *buf)
{
    const struct award_field *f = &Fields[id];
    return qmtech_get(f->key, buf, CFG_PATH, f->fallback);
}

void
qmtech_boot_order(int *order)
{
    for (int i = 0; i < 3; i++)
        order[i] = i;
    for (int i = 0; i < 2; i++) {
        char value[CFG_PATH];
        award_value(FIRST + i, value);
        for (int j = i; j < 3; j++) {
            if (!qmtech_same(value, QmtechBootNames[order[j]]))
                continue;
            int slot = order[j];
            memmove(&order[i+1], &order[i], (j-i) * sizeof(int));
            order[i] = slot;
            break;
        }
    }
}

static const char *const BootLabels[] = { "Hard Disk", "Floppy", "CDROM" };
static const char *const SoundLabels[] = { "SB 2.0", "SB Pro 2", "SB16" };
static const char *const RadioLabels[] = { "802.11b/g", "802.11b/g/n" };
static const char *const VideoLabels[] = { "HDMI 60 Hz", "Native (up to 70 Hz)" };

// Preserve the FPGA's live Sound Blaster resources on a warm reboot unless
// the user explicitly configured the corresponding fields in Setup.
static int
award_choice(int id)
{
    char buf[CFG_PATH];
    const struct award_field *f = &Fields[id];
    if (!award_value(id, buf) && id >= SOUND && id <= DMA16) {
        int n = (inw(SB_CONFIG) >> ((id - SOUND) * 4)) & 15;
        if (id == DMA16 && n < 4)
            return 3;
        snprintf(buf, sizeof(buf), "%d", n);
    }
    int fallback = 0;
    for (int i = 0; f->choices[i]; i++) {
        if (qmtech_same(buf, f->choices[i]))
            return i;
        if (qmtech_same(f->fallback, f->choices[i]))
            fallback = i;
    }
    return fallback;
}

static const char *const *
award_labels(int id)
{
    switch (id) {
    case FIRST: case SECOND: case THIRD: return BootLabels;
    case SOUND: return SoundLabels;
    case VIDEO: return VideoLabels;
    case RADIO: return RadioLabels;
    default: return Fields[id].choices;
    }
}

static const char *
award_choose(int id, int delta, int row)
{
    int order[3], n = 3;
    int boot = id >= FIRST && id <= THIRD;
    int sel;
    if (boot) {
        qmtech_boot_order(order);
        sel = order[id - FIRST];
    } else {
        for (n = 0; Fields[id].choices[n]; n++)
            ;
        sel = award_choice(id);
    }
    const char *const *labels = award_labels(id);
    int choice = delta ? (sel + n + delta) % n :
        award_popup(Fields[id].name, labels, n, sel, row);
    if (choice < 0 || choice == sel)
        return NULL;
    if (!boot)
        return qmtech_set(Fields[id].key, Fields[id].choices[choice]);
    for (int i = 0; i < 3; i++)
        if (order[i] == choice)
            order[i] = sel;
    order[id - FIRST] = choice;
    const char *error = qmtech_set("BOOT", QmtechBootNames[order[0]]);
    return error ?: qmtech_set("BOOT2", QmtechBootNames[order[1]]);
}

// Dates on the Pico's RX8130CE cover 2000 through 2099. Keep clock
// changes pending until F10, and leave the other half of the RTC running.
static u8 Calendar[6], ClockChanged[2];
static const u8 ClockRegs[] = {
    CMOS_RTC_YEAR, CMOS_RTC_MONTH, CMOS_RTC_DAY_MONTH,
    CMOS_RTC_HOURS, CMOS_RTC_MINUTES, CMOS_RTC_SECONDS
};

static int
award_month_days(int year, int month)
{
    static const u8 days[] = { 31,28,31,30,31,30,31,31,30,31,30,31 };
    return days[month-1] + (month == 2 && !(year % 4));
}

static void
award_clock(int id, char *buf)
{
    if (!ClockChanged[id]) {
        rtc_updating();
        for (int i = 3*id; i < 3*id+3; i++) {
            u8 val = rtc_read(ClockRegs[i]);
            Calendar[i] = (val >> 4) * 10 + (val & 15);
        }
    }
    u8 *c = &Calendar[3*id];
    if (id == DATE)
        snprintf(buf, 12, "%d%d/%d%d/20%d%d", c[1]/10, c[1]%10, c[2]/10, c[2]%10, c[0]/10, c[0]%10);
    else
        snprintf(buf, 12, "%d%d:%d%d:%d%d", c[0]/10, c[0]%10, c[1]/10, c[1]%10, c[2]/10, c[2]%10);
}

static void
award_edit_clock(int id)
{
    static const char *const labels[] = { "Month:", "Day:", "Year:", "Hour:", "Minute:", "Second:" };
    static const char *const months[] = {
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
    };
    u8 *c = Calendar + 3*id;
    u8 old[3], changed = ClockChanged[id];
    memcpy(old, c, 3);
    ClockChanged[id] = 1;
    int pos = 0;
    award_draw_shadow(11, 9, 58, 7);
    for (int row = 10; row < 15; row++)
        award_vga_fill(row, 12, 56, ATTR_NORMAL);
    award_vga_box(11, 9, 58, 7, ATTR_BOX);
    award_popup_title(11, 58, 9, id == DATE ? "System Date" : "System Time", ATTR_TITLE);
    award_popup_title(11, 58, 13, "Up/Down: Change   Left/Right: Field   Enter: Accept", ATTR_NORMAL);
    for (;;) {
        char buf[12];
        award_clock(id, buf);
        buf[2] = buf[5] = 0;
        for (int i = 0; i < 3; i++) {
            static const u8 cols[] = { 14, 33, 51 };
            int col = cols[i];
            int attr = i == pos ? ATTR_SELECT : ATTR_NORMAL;
            award_vga_write(11, col, labels[3*id + i], ATTR_NORMAL);
            col += strlen(labels[3*id+i]) + 1;
            award_vga_fill(11, col, 8, attr);
            const char *v = id == DATE && !i ? months[c[1]-1] : buf + 3*i;
            award_vga_write(11, col, v, attr);
        }
        int k = award_key(), scan = k >> 8;
        if (scan == 1) {
            memcpy(c, old, 3);
            ClockChanged[id] = changed;
            return;
        }
        if (scan == 0x1c) {
            ClockChanged[id] = changed || memcmp(old, c, 3);
            return;
        }
        if (scan == 0x4b || scan == 0x4d)
            pos = (pos + (scan == 0x4b ? 2 : 1)) % 3;
        int delta = (k & 255) == '+' || scan == 0x48 || scan == 0x49 ? 1 :
            (k & 255) == '-' || scan == 0x50 || scan == 0x51 ? -1 : 0;
        int field = id == DATE ? (pos+1) % 3 : pos;
        int lo = id == DATE && field != 0;
        int max = id == TIME ? (field ? 59 : 23) :
            field == 0 ? 99 : field == 1 ? 12 : award_month_days(c[0], c[1]);
        int v = c[field] + delta;
        c[field] = v < lo ? max : v > max ? lo : v;
        if (id == DATE && c[2] > award_month_days(c[0], c[1]))
            c[2] = award_month_days(c[0], c[1]);
    }
}

static void
award_write_clock(void)
{
    if (!ClockChanged[DATE] && !ClockChanged[TIME])
        return;
    rtc_updating();
    rtc_mask(CMOS_STATUS_B, 0, RTC_B_SET);
    for (int i = 0; i < 6; i++)
        if (ClockChanged[i/3])
            rtc_write(ClockRegs[i], Calendar[i] / 10 * 16 + Calendar[i] % 10);
    if (ClockChanged[DATE]) {
        // 1 January 2000 was a Saturday. CMOS counts Sunday as 1.
        int days = Calendar[0]*365 + (Calendar[0]+3)/4 + Calendar[2] - 1;
        for (int m = 1; m < Calendar[1]; m++)
            days += award_month_days(Calendar[0], m);
        rtc_write(CMOS_RTC_DAY_WEEK, (days + 6) % 7 + 1);
        rtc_write(CMOS_CENTURY, 0x20);
    }
    rtc_mask(CMOS_STATUS_B, RTC_B_SET, 0);
}

static const char *
award_network(const char *ssid)
{
    char old[CFG_PATH];
    award_value(SSID, old);
    if (!strcmp(old, ssid))
        return NULL;
    const char *error = qmtech_set("WLAN_SSID", ssid);
    return error ?: qmtech_set("WLAN_KEY", "");
}

static const char *
award_input(int id)
{
    char value[65] = {};
    int max = id == SSID ? 32 : 64;
    int n = 0;
    for (;;) {
        award_notice("");
        award_popup_title(3, 74, 11, Fields[id].name, ATTR_VALUE);
        for (int i = 0; i < n; i++)
            award_vga_put(12, 7+i, id == KEY ? '*' : value[i], ATTR_NORMAL);
        award_vga_put(12, 7+n, '_', ATTR_VALUE);
        award_popup_title(3, 74, 13, "Enter to replace   Empty to clear   Esc to cancel", ATTR_HELP);
        int k = award_key(), ch = k & 255;
        if (k >> 8 == 1)
            return NULL;
        if (k >> 8 == 0x1c) {
            value[n] = 0;
            if (n && (value[0] == ' ' || value[n-1] == ' '))
                return "FP486.CFG trims outer spaces";
            return id == SSID ? award_network(value) : qmtech_set("WLAN_KEY", value);
        }
        if (ch == 8 && n)
            n--;
        if (ch == ';')
            return "A semicolon starts a comment in FP486.CFG";
        if (ch >= 32 && ch < 127 && n < max)
            value[n++] = ch;
    }
}

static const char *
award_scan(void)
{
    u8 status = inb(WLAN_CONTROL);
    if (status == 0xff || !(status & QMTECH_PICO_LINK))
        return "Pico link down";
    award_notice("Scanning for wireless networks...");
    outb(1, WLAN_CONTROL);
    outb(4, WLAN_DATA);
    outb(2, WLAN_CONTROL);
    u32 end = irqtimer_calc(10000);
    while (!(inb(WLAN_CONTROL) & 2)) {
        if (irqtimer_check(end))
            return "No reply from Pico";
        yield_toirq();
    }
    u8 reply[1024];
    for (int i = 0; i < 6; i++)
        reply[i] = inb(WLAN_DATA);
    int len = reply[2] | (reply[3] << 8);
    if (reply[4] != 4 || reply[5] || len < 7 || len > sizeof(reply))
        return "Wireless scan failed";
    for (int i = 6; i < len; i++)
        reply[i] = inb(WLAN_DATA);
    char names[28][33];
    const char *choices[28];
    int n = 0;
    for (int i = 0; i < reply[6] && 7 + 36*(i+1) <= len; i++) {
        u8 *entry = reply + 7 + 36*i;
        int size = entry[3];
        if (!size || size > 32)
            continue;
        memcpy(names[n], entry + 4, size);
        names[n][size] = 0;
        if (strchr(names[n], ';') || names[n][0] == ' ' || names[n][size-1] == ' ')
            continue;
        choices[n] = names[n];
        n++;
    }
    if (!n)
        return "No wireless networks found";
    int sel = award_popup("Startup Network", choices, n, 0, 3);
    return sel < 0 ? NULL : award_network(choices[sel]);
}

static const char *
award_synth_header(FIL *f, int *model)
{
    u8 header[16];
    UINT got;
    if (inl(SYNTH_ID) != 0x544e5953)
        return "Synth host unavailable";
    if (f_size(f) != 0x400000 || f_lseek(f, 0x400000 - sizeof(header))
        || f_read(f, header, sizeof(header), &got) || got != sizeof(header)
        || memcmp(header, "FP486ROM", 8) || header[8] > 7 || header[8] == 3)
        return "Invalid FP486 ROM pack";
    *model = header[8];
    if (inl(SYNTH_CONTROL) & (*model < 4 ? 0x400 : 0x800))
        return "Synth core absent from FPGA";
    return NULL;
}

static int
award_file_match(int id, FILINFO *file)
{
    if (file->fattrib & AM_DIR)
        return !(file->fattrib & (AM_HID | AM_SYS));
    char *ext = NULL;
    for (char *p = file->fname; *p; p++)
        if (*p == '.')
            ext = p;
    if (!ext)
        return 0;
    switch (id) {
    case CD: return qmtech_same(ext, ".ISO") || qmtech_same(ext, ".CUE");
    case SYNTH: return qmtech_same(ext, ".PAK");
    case FDD: return qmtech_floppy_type(file->fsize/512) > 0 && !(file->fsize % 512);
    default: return file->fsize >= 16*63*512 && !(file->fsize % 512)
                 && qmtech_floppy_type(file->fsize/512) < 0
                 && (qmtech_same(ext, ".IMG") || qmtech_same(ext, ".HDD")
                     || qmtech_same(ext, ".IMA") || qmtech_same(ext, ".DSK"));
    }
}

static const char *
award_browse(int id)
{
    if (QmtechCardError)
        return QmtechCardError;
    char path[CFG_PATH] = "";
    int pos = 0, sel = 0, top = 0;
    DIR dir;
    FILINFO f;
    for (;;) {
        if (f_opendir(&dir, path))
            return "Cannot open directory";
        award_draw_frame("Select Image on SD Card", 1);
        award_vga_write(3, 3, pos > 74 ? path + pos - 74 : pos ? path : "/", ATTR_VALUE);
        int count = 0;
        char selected[CFG_PATH] = "";
        int folder = 0;
        FRESULT r;
        while (!(r = f_readdir(&dir, &f)) && *f.fname) {
            if (!award_file_match(id, &f))
                continue;
            if (count >= top && count < top+15) {
                int row = 5 + count - top;
                int a = count == sel ? ATTR_SELECT : ATTR_NORMAL;
                if (count == sel) {
                    folder = f.fattrib & AM_DIR;
                    strtcpy(selected, f.fname, sizeof(selected));
                    award_vga_fill(row, 2, 76, a);
                }
                char line[61];
                award_vga_write(row, 3, strtcpy(line, f.fname, sizeof(line)), a);
                char size[15];
                snprintf(size, sizeof(size), "%u KiB", (unsigned)f.fsize/1024);
                award_vga_write(row, 65, f.fattrib & AM_DIR ? "<DIR>" : size, a);
            }
            count++;
        }
        f_closedir(&dir);
        if (r)
            return "Directory read error";
        if (!count)
            award_vga_write(5, 3, "No matching files", ATTR_HELP);
        award_vga_write(22, 3, "Enter Select     Backspace Parent     PgUp/PgDn Scroll     Esc Cancel", ATTR_NORMAL);
        char line[74];
        award_vga_write(23, 3, strtcpy(line, selected, sizeof(line)), ATTR_VALUE);
        int scan = award_key() >> 8;
        if (scan == 1)
            return NULL;
        if (scan == 0x0e && pos) {
            pos--;
            while (pos && path[pos-1] != '/')
                pos--;
            path[pos] = 0;
            top = sel = 0;
        } else if (scan == 0x1c && count) {
            if (pos + strlen(selected) + !!folder >= sizeof(path) || strchr(selected, ';'))
                return "That path does not fit in FP486.CFG";
            strtcpy(path+pos, selected, sizeof(path)-pos);
            if (!folder) {
                const char *error;
                if (id == SYNTH) {
                    FIL pack;
                    int model;
                    if (f_open(&pack, path, FA_READ))
                        return "Pack not found";
                    error = award_synth_header(&pack, &model);
                    f_close(&pack);
                } else if (id == CD) {
                    error = qmtech_cd_setup(path, 0);
                } else {
                    u32 bytes, sector;
                    error = qmtech_extent(path, &bytes, &sector);
                }
                if (error)
                    return error;
                return qmtech_set(Fields[id].key, path);
            }
            pos += strlen(selected);
            path[pos++] = '/';
            path[pos] = 0;
            top = sel = 0;
        } else if (count) {
            if (scan == 0x48 || scan == 0x50)
                sel = (sel + count + (scan == 0x48 ? -1 : 1)) % count;
            if (scan == 0x49 || scan == 0x51)
                sel = scan == 0x49 ? (sel < 15 ? 0 : sel-15) :
                    (sel+15 < count ? sel+15 : count-1);
            if (sel < top || sel >= top+15)
                top = sel/15*15;
        }
    }
}

static const char *
award_synth_start(FIL *f, int model)
{
    if (f_lseek(f, 0))
        return "Seek failed";
    outl(inl(SYNTH_CONTROL) & 0x0e, SYNTH_CONTROL);
    u32 end = timer_calc(1000);
    while (inl(SYNTH_CONTROL) & 0x30)
        if (timer_check(end))
            return "Synth busy";
    outl(0x80 | (model << 1), SYNTH_CONTROL);
    outl(0, SYNTH_ADDRESS);
    u32 *buf = malloc_tmp(16384);
    if (!buf)
        return "Out of memory";
    while (!f_eof(f)) {
        UINT got;
        if (f_read(f, buf, 16384, &got) || got != 16384) {
            free(buf);
            return "Synth pack read failed";
        }
        outsl(SYNTH_DATA, buf, got/4);
    }
    free(buf);
    outl(1 | (model << 1), SYNTH_CONTROL);
    end = timer_calc(2000);
    while (!(inl(SYNTH_CONTROL) & 0x10))
        if (timer_check(end))
            return "Synth did not start";
    return NULL;
}

static const char *SynthStatus;

void
qmtech_apply_settings(void)
{
    if (award_choice(NUMLOCK))
        SET_BDA(kbd_flag0, GET_BDA(kbd_flag0) | KF0_NUMACTIVE);
    if (inl(VIDEO_TIMING) <= 1)
        outl(award_choice(VIDEO), VIDEO_TIMING);
    int config = 0;
    for (int id = SOUND; id <= DMA16; id++) {
        const char *s = Fields[id].choices[award_choice(id)];
        int n = *s == 'S' ? config >> 8 : 0;
        while (*s >= '0' && *s <= '9')
            n = n * 10 + *s++ - '0';
        config |= n << ((id - SOUND)*4);
    }
    if (config != inw(SB_CONFIG))
        outw(config, SB_CONFIG);

    char path[CFG_PATH];
    award_value(SYNTH, path);
    if (!*path)
        return;
    printf("Loading %s...\n", path);
    FIL f;
    if (f_open(&f, path, FA_READ)) {
        SynthStatus = "Pack not found";
        return;
    }
    int model;
    SynthStatus = award_synth_header(&f, &model);
    if (!SynthStatus)
        SynthStatus = award_synth_start(&f, model) ?: "Running";
    f_close(&f);
}

static const char *
award_display(int id, char *buf)
{
    if (id == DATE || id == TIME) {
        award_clock(id, buf);
        return buf;
    }
    if (id == PRIMARY_SLAVE || id == SECONDARY_SLAVE || id == DRIVE_B)
        return "None";
    if (id >= BASE_MEM && id <= TOTAL_MEM) {
        // LegacyRamSize excludes the temporary high tables until prepareboot.
        u32 total = QMTECH_DEVICE_MEMORY_BASE / 1024;
        snprintf(buf, 16, "%uK", id == BASE_MEM ? 640 : id == EXT_MEM ? total - 1024 : total);
        return buf;
    }
    if (id >= FIRST && id <= THIRD) {
        int order[3];
        qmtech_boot_order(order);
        return BootLabels[order[id-FIRST]];
    }
    if (id == SCAN)
        return "Press Enter";
    if (Fields[id].choices[0])
        return award_labels(id)[award_choice(id)];
    if (!award_value(id, buf) && (id == HDD || id == CD || id == FDD))
        return QmtechMedia[id == HDD ? SLOT_HDD : id == CD ? SLOT_CD : SLOT_FDD] ?: "None";
    if (id == KEY)
        return *buf ? "********" : "Open";
    return *buf ? buf : "None";
}

static const char *
award_edit(int id, int scan, int delta, int row)
{
    if (id == PRIMARY_SLAVE || id == SECONDARY_SLAVE || (id >= DRIVE_B && id <= TOTAL_MEM))
        return NULL;
    if (id == DATE || id == TIME) {
        award_edit_clock(id);
        return NULL;
    }
    if (QmtechCardError)
        return QmtechCardError;
    if (id == SCAN)
        return award_scan();
    if (id == SSID || id == KEY)
        return award_input(id);
    if (id == HDD || id == FDD || id == CD || id == SYNTH) {
        static const char *const options[] = { "Select Image...", "None" };
        int choice = scan == 0x53 ? 1 : award_popup(Fields[id].name, options, 2, 0, row);
        if (choice < 0)
            return NULL;
        return choice ? qmtech_set(Fields[id].key, "") : award_browse(id);
    }
    return award_choose(id, delta, row);
}

static const char *const Pages[] = {
    "Standard CMOS Features", "Advanced BIOS Features", "Integrated Peripherals",
    "Wireless LAN", "System Information", "Load Fail-Safe Defaults",
    "Load Optimized Defaults", "IDE HDD Auto Detection", "Save & Exit Setup",
    "Exit Without Saving"
};

static const char *const IdeNames[] = {
    "Primary Master", "Primary Slave", "Secondary Master", "Secondary Slave"
};

static void
award_show_ide(void)
{
    award_draw_frame(Pages[7], 1);
    for (int i = 0; i < 4; i++) {
        char status[57];
        const char *desc = i & 1 ? "Not detected" :
            qmtech_drive_description(i ? SLOT_CD : SLOT_HDD) ?: "Not detected";
        award_vga_write(5 + i*2, 3, IdeNames[i], ATTR_NORMAL);
        award_vga_put(5 + i*2, 20, ':', ATTR_NORMAL);
        award_vga_write(5 + i*2, 22, strtcpy(status, desc, sizeof(status)), ATTR_VALUE);
    }
    award_vga_write(22, 2, "Press any key to return", ATTR_NORMAL);
    award_key();
}

static int
award_pci(int row, int attr)
{
    award_vga_write(row++, 2, "PCI Device Listing ...", attr);
    award_vga_write(row++, 2, "Bus No.    Device No. Func No.   Vendor ID  Device ID  Device Class", attr);
    struct pci_device *pci;
    foreachpci(pci) {
        const char *name = pci->class == PCI_CLASS_DISPLAY_VGA ? "VGA Compatible" :
            pci->class == PCI_CLASS_STORAGE_IDE ? "IDE Controller" :
            pci->class == PCI_CLASS_NETWORK_ETHERNET ? "Ethernet Controller" :
            pci->class == PCI_CLASS_BRIDGE_HOST ? "Host Bridge" :
            pci->class == PCI_CLASS_BRIDGE_ISA ? "ISA Bridge" : "Bridge Device";
        char buf[77];
        snprintf(buf, sizeof(buf), "%3X         %2X         %X          %04X       %04X       %s",
                 pci_bdf_to_bus(pci->bdf), pci_bdf_to_dev(pci->bdf), pci_bdf_to_fn(pci->bdf),
                 pci->vendor, pci->device, name);
        award_vga_write(row++, 2, buf, attr);
    }
    return row;
}

static void
award_info(void)
{
    award_draw_frame(Pages[4], 1);
    award_pci(4, ATTR_NORMAL);
    for (int i = 0; i < 3; i++) {
        award_vga_write(14+i, 3, QmtechBootNames[i], ATTR_NORMAL);
        char buf[64];
        award_vga_write(14+i, 13, strtcpy(buf, QmtechMedia[i] ?: "None", sizeof(buf)), ATTR_VALUE);
    }
    award_vga_write(18, 3, "SeaBIOS", ATTR_NORMAL);
    award_vga_write(18, 13, VERSION, ATTR_VALUE);
    award_vga_write(22, 2, "Press any key to return", ATTR_NORMAL);
    award_key();
}

static const char *const FieldHelp[] = {
    [DATE] = "Set the system date",
    [TIME] = "Set the system time",
    [PRIMARY_SLAVE] = "Not detected",
    [SECONDARY_SLAVE] = "Not detected",
    [DRIVE_B] = "Not detected",
    [BASE_MEM] = "Base memory detected during POST",
    [EXT_MEM] = "Extended memory detected during POST",
    [TOTAL_MEM] = "Total memory detected during POST",
    [FDD] = "Enter: Select 720K, 1.44M or 2.88M floppy image   Del: Empty drive",
    [FIRST] = "Select the first boot device",
    [SECOND] = "Select the second boot device",
    [THIRD] = "Select the third boot device",
    [NUMLOCK] = "Set NumLock state at boot",
    [VIDEO] = "Select VGA retrace timing. HDMI output stays at 60 Hz.",
    [SOUND] = "Select the Sound Blaster model at port 220h",
    [IRQ] = "Sound Blaster interrupt. IRQ 2 maps to IRQ 9 on the AT.",
    [DMA8] = "Select the DMA channel for 8-bit samples",
    [DMA16] = "Select a high DMA channel or share the 8-bit channel",
    [SYNTH] = "Enter: Select an SC-55 or MT-32 ROM pack   Del: No startup pack",
    [SSID] = "Enter the startup SSID. Changing networks clears the saved key.",
    [KEY] = "Enter a new wireless key. Leave blank for an open network.",
    [RADIO] = "Allow 802.11n or use the default 802.11b/g mode",
    [SCAN] = "Search for 2.4 GHz networks with the Pico",
};

static void
award_row(int row, const char *label, const char *value, int selected)
{
    int attr = selected ? ATTR_SELECT : ATTR_NORMAL;
    if (selected)
        award_vga_fill(row, 2, 76, attr);
    award_vga_write(row, 3, label, attr);
    award_vga_put(row, 30, ':', attr);
    award_vga_write(row, 32, value, selected ? ATTR_SELECT : ATTR_VALUE);
}

static int
award_page(int page)
{
    static const int start[] = { DATE, FIRST, VIDEO, SSID, SCAN+1 };
    int begin = start[page], count = start[page+1] - begin;
    int sel = 0;
    for (;;) {
        award_draw_frame(Pages[page], 1);
        for (int i = 0; i < count; i++) {
            int id = begin + i;
            char buf[CFG_PATH], line[46];
            const char *value = award_display(id, buf);
            if (id > TIME && (id < BASE_MEM || id > TOTAL_MEM)) {
                if (strlen(value) > sizeof(line)-3) {
                    if (i == sel) {
                        char path[76];
                        award_vga_write(19, 3, strtcpy(path, value, sizeof(path)), ATTR_HELP);
                    }
                    value += strlen(value) - (sizeof(line)-6);
                    snprintf(line, sizeof(line), "[...%s]", value);
                } else {
                    snprintf(line, sizeof(line), "[%s]", value);
                }
                value = line;
            }
            award_row(4+i, Fields[id].name, value, i == sel);
        }
        int id = begin + sel;
        award_vga_write(22, 2, "Esc:Return  \x18\x19:Select  Enter:Select  +/-:Change  F10:Save&Exit", ATTR_NORMAL);
        const char *help = FieldHelp[id];
        if (id == CD || id == HDD)
            help = qmtech_drive_description(id == CD ? SLOT_CD : SLOT_HDD) ?: "Not detected";
        char hint[77];
        award_vga_write(23, 2, strtcpy(hint, help, sizeof(hint)), ATTR_HELP);
        int k;
        while ((k = get_keystroke_full(1000)) < 0 && !page) {
            char buf[12];
            for (int j = DATE; j <= TIME; j++) {
                award_clock(j, buf);
                award_vga_write(4+j, 32, buf, sel == j ? ATTR_SELECT : ATTR_VALUE);
            }
        }
        if (k < 0)
            k = award_key();
        int scan = k >> 8;
        if (scan == 1 || scan == 0x44)
            return scan == 0x44;
        if (scan == 0x48 || scan == 0x50)
            sel = (sel + count + (scan == 0x48 ? -1 : 1)) % count;
        if (scan == 0x47 || scan == 0x49)
            sel = scan == 0x49 && sel >= 8 ? sel-8 : 0;
        if (scan == 0x4f || scan == 0x51)
            sel = scan == 0x51 && sel+8 < count ? sel+8 : count-1;
        int delta = (k & 255) == '+' ? 1 : (k & 255) == '-' ? -1 : 0;
        int file = id == HDD || id == CD || id == FDD || id == SYNTH;
        if (scan == 0x1c || (file && scan == 0x53) ||
            (delta && (Fields[id].choices[0] || (id >= FIRST && id <= THIRD)))) {
            const char *error = award_edit(id, scan, delta, 4+sel);
            if (error)
                award_error(error);
        }
    }
}

static void
award_ui(void)
{
    int sel = 0;
    for (;;) {
        award_draw_frame("CMOS SETUP UTILITY - Copyright (C) 2020-2026, MoeRain Software Developments", 0);
        for (int i = 0; i < ARRAY_SIZE(Pages); i++) {
            int x = i < 5 ? 2 : 41;
            award_draw_main_item(Pages[i], x, x+1, 4+i%5, i == sel);
        }
        award_vga_put(12, 0, 0xcc, ATTR_BOX);
        award_vga_put(12, 79, 0xb9, ATTR_BOX);
        for (int i = 1; i < 79; i++)
            award_vga_put(12, i, 0xcd, ATTR_BOX);
        award_vga_write(13, 2, "Esc : Quit", ATTR_NORMAL);
        award_vga_write(13, 30, "\x18\x19\x1b\x1a : Select Item", ATTR_NORMAL);
        award_vga_write(15, 2, "F10 : Save & Exit Setup", ATTR_NORMAL);
        award_vga_write(23, 2, QmtechCardError ?: "FP-486 : FP486.CFG on SD card (persistent)", ATTR_HELP);
        int scan = award_key() >> 8;
        if (scan == 0x4b || scan == 0x4d)
            sel = sel%5 + (scan == 0x4d ? 5 : 0);
        if (scan == 0x48 || scan == 0x50)
            sel = sel/5*5 + (sel + (scan == 0x48 ? 4 : 1)) % 5;
        int action = scan == 0x44 ? 8 : scan == 1 ? 9 : scan == 0x1c ? sel : -1;
        if (action < 0)
            continue;
        if (action < 4) {
            if (!award_page(action))
                continue;
            action = 8;
        }
        if (action == 4)
            award_info();
        if (action == 5 || action == 6) {
            int safe = action == 5;
            if (!award_confirm(safe ? "Load BIOS Defaults (Y/N)?" : "Load Setup Defaults (Y/N)?"))
                continue;
            for (int i = FIRST; i < SYNTH; i++) {
                if (i == THIRD)
                    continue;
                const char *value = Fields[i].fallback;
                if (i == FIRST)
                    value = safe ? "FDD" : "HDD";
                if (i == SECOND)
                    value = safe ? "HDD" : "CD";
                if (i == NUMLOCK && !safe)
                    value = "On";
                const char *error = qmtech_set(Fields[i].key, value);
                if (error) {
                    award_error(error);
                    break;
                }
            }
        }
        if (action == 7)
            award_show_ide();
        if (action == 9 && award_confirm("Quit Without Saving (Y/N)?"))
            return;
        if (action == 8) {
            const char *error = qmtech_save();
            if (error) {
                award_error(error);
                continue;
            }
            award_write_clock();
            i8042_reboot();
        }
    }
}

static void
award_summary(void)
{
    award_vga_box(0, 0, 79, 10, ATTR_POST);
    award_vga_write(1, 2, "FP-486 BIOS System Configuration", ATTR_POST);
    for (int x = 1; x < 78; x++)
        award_vga_put(2, x, 0xcd, ATTR_POST);
    award_vga_put(2, 0, 0xcc, ATTR_POST);
    award_vga_put(2, 78, 0xb9, ATTR_POST);
    for (int y = 4; y <= 8; y++)
        award_vga_put(y, 41, 0xba, ATTR_POST);
    award_vga_write(3, 2, "Main Processor   : 80486", ATTR_POST);
    award_vga_write(4, 2, "Floppy Drive A:  : ", ATTR_POST);
    award_vga_write(4, 21, QmtechFloppyType == 3 ? "720K, 3.5 in" :
                    QmtechFloppyType == 4 ? "1.44M, 3.5 in" : "2.88M, 3.5 in", ATTR_POST);
    award_vga_write(5, 2, "Floppy Drive B:  : None", ATTR_POST);
    award_vga_write(6, 2, "Primary Master   : ", ATTR_POST);
    award_vga_write(6, 21, qmtech_drive_description(SLOT_HDD) ? "Hard Disk" : "None", ATTR_POST);
    award_vga_write(7, 2, "Secondary Master : ", ATTR_POST);
    award_vga_write(7, 21, qmtech_drive_description(SLOT_CD) ? "CD-ROM" : "None", ATTR_POST);
    award_vga_write(4, 43, "Base Memory Size : 640KB", ATTR_POST);
    char line[72];
    snprintf(line, sizeof(line), "Ext. Memory Size : %uKB", QMTECH_DEVICE_MEMORY_BASE/1024-1024);
    award_vga_write(5, 43, line, ATTR_POST);
    award_vga_write(6, 43, "Display Type     : VGA/EGA", ATTR_POST);
    award_vga_write(7, 43, "Serial Port(s)   : 3F8", ATTR_POST);
    int row = award_pci(10, ATTR_POST) + 1;
    snprintf(line, sizeof(line), "DDR3           : %uK", QMTECH_DEVICE_MEMORY_BASE/1024);
    award_vga_write(row++, 2, line, ATTR_POST);
    // Let SeaBIOS append the one-shot menu or boot messages below the table.
    struct bregs br = { .flags = F_IF, .ax = 0x0200, .dh = row };
    call16_int(0x10, &br);
}

int
award_post(void)
{
    award_mode(1);
    award_vga_write(1, 0, "SeaAwardBIOS for FP-486", ATTR_POST_TITLE);
    award_vga_write(2, 0, "Copyright (C) 2020-2026, MoeRain Software Developments", ATTR_POST);
    award_logo_draw();
    award_vga_write(4, 0, "ROM PCI/ISA BIOS (FP-486)", ATTR_POST);
    award_vga_write(6, 0, "80486 CPU", ATTR_POST);
    char line[64];
    snprintf(line, sizeof(line), "System Memory : %uK", QMTECH_DEVICE_MEMORY_BASE/1024);
    award_vga_write(8, 0, line, ATTR_POST);
    award_vga_write(10, 0, "FP-486 SD Card BIOS Extension", ATTR_POST);
    award_vga_write(11, 0, QmtechCardError ?: "FAT32", ATTR_POST);
    award_vga_write(13, 0, "Detecting IDE Primary Master......", ATTR_POST);
    for (int i = 0; i < 4; i++) {
        award_vga_write(14+i, 0, IdeNames[i], ATTR_POST);
        award_vga_write(14+i, i < 2 ? 15 : 17, ": ", ATTR_POST);
        const char *name = i & 1 ? NULL : QmtechMedia[i ? SLOT_CD : SLOT_HDD];
        award_vga_write(14+i, i < 2 ? 17 : 19, strtcpy(line, name ?: "None", 61), ATTR_POST);
    }
    award_vga_write(18, 0, "Floppy Drive A : ", ATTR_POST);
    award_vga_write(18, 17, strtcpy(line, QmtechMedia[SLOT_FDD] ?: "None", 61), ATTR_POST);
    u8 status = inb(WLAN_CONTROL);
    award_vga_write(19, 0, "Pico Link      : ", ATTR_POST);
    award_vga_write(19, 17, (status & QMTECH_PICO_LINK) && status != 0xff ?
                    (status & 4 ? "Online, WLAN connected" : "Online") : "Offline", ATTR_POST);
    if (SynthStatus) {
        award_vga_write(20, 0, "Roland Synth   : ", ATTR_POST);
        award_vga_write(20, 17, SynthStatus, ATTR_POST);
    }
    award_vga_write(22, 0, "Press DEL or F2 to enter SETUP, ESC for boot menu", ATTR_POST_PROMPT);
    award_vga_write(24, 0, "FP-486-i440FX-PIIX3-SeaBIOS-", ATTR_POST);
    award_vga_write(24, 28, VERSION, ATTR_POST);
    u32 end = irqtimer_calc(2000);
    int key;
    do {
        key = get_keystroke(100);
    } while (key != 1 && key != 0x53 && key != 0x3c && !irqtimer_check(end));
    int setup = key == 0x53 || key == 0x3c;
    award_mode(setup);
    if (setup) {
        award_ui();
        award_mode(0);
    }
    award_summary();
    return key == 1;
}
