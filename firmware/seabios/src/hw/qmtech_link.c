// FP-486 Setup uses the same Pico protocol, packet driver and FETCH as DOS.
// SPDX-License-Identifier: LGPL-3.0-or-later
#include "hw/fp486_ports.h"
#include "hw/qmtech_fat.h"
#include "hw/qmtech_sd.h"
#include "malloc.h"
#include "output.h"
#include "stacks.h"
#include "string.h"
#include "util.h"
#include "x86.h"
#include "../../../dos/fp486/wlan.h"

// POST normally runs with interrupts masked. Service the PIT and keyboard
// while polling the devices, including when a link stops answering.
static u32
link_ticks(void)
{
    yield();
    return irqtimer_calc(0);
}

static void
wait_ticks(u32 ticks)
{
    u32 start = link_ticks();
    while (link_ticks() - start < ticks)
        ;
}

#define FP486_BIOS
#define BIOS_TICKS link_ticks()
#define poll_pause() ((void)0)
#define inp inb
#define outp(p,v) outb(v,p)
#define in32 inl
#define out32(p,v) outl(v,p)
#define in_block insl
#define out_block(p,b,n) outsl(p,(u32*)(b),n)
#include "../../../dos/fp486/wlan.c"
#include "../../../dos/fp486/netlink.c"
#include "../../../dos/fp486/ntp.c"
#include "../../../dos/fp486/usblink.c"

#define out(...) do { \
    char line[75]; \
    snprintf(line, sizeof(line), __VA_ARGS__); \
    award_transfer_status(line); \
} while (0)
#define fs_error qmtech_fs_error
#define not_mounted(path) (!qmtech_mounted(path))
#define fetch_progress award_transfer_progress
#include "../../../dos/fp486/fetch.c"
#undef out
#undef fs_error
#undef not_mounted
#undef fetch_progress
#undef out_block
#undef in_block
#undef out32
#undef in32
#undef outp
#undef inp
#undef poll_pause
#undef BIOS_TICKS
#undef FP486_BIOS

int
qmtech_disconnect(void)
{
    const u8 op = OP_DISCONNECT;
    return wlan_command(&op, 1, 36);
}

const char *
qmtech_fetch(const char *source, const char *path, int transport, const char *server)
{
    if (!net_server(server) && *server)
        return "Expected IPv4 address or IPv4:port";
    way_count = 0;
    if (transport != 2)
        ways[way_count++] = &net_link;
    if (transport != 1)
        ways[way_count++] = &usb_link;
    buffer = malloc_tmp(2 * WINDOW);
    if (!buffer)
        return "Out of memory";
    memset(buffer + WINDOW, 0, WINDOW);
    broken = handle = shown_at = 0;
    int failed = fetch(source, path, 1, 1, 0);
    leave();
    free(buffer);
    return failed ? "Transfer failed or cancelled" : NULL;
}

const char *
qmtech_zone_name(const char *rule)
{
    int i = tz_find(*rule ? rule : TZ_DEFAULT);
    return i >= 0 ? tz_zones[i].name : rule;
}

int
qmtech_zones(const char **names, int max, const char *rule, int *current)
{
    int i;
    for (i = 0; i < TZ_ZONES && i < max; i++)
        names[i] = tz_zones[i].name;
    *current = tz_find(*rule ? rule : TZ_DEFAULT);
    return i;
}

const char *
qmtech_zone_rule(int index)
{
    return index >= 0 && index < TZ_ZONES ? tz_zones[index].rule : TZ_DEFAULT;
}

const char *
qmtech_sync_clock(char *text, int size)
{
    char server[CFG_PATH], rule[CFG_PATH];
    struct ntp_time t = { 0 };
    struct tz z;
    struct civil set;
    long drift;
    int dst;
    if (!qmtech_get("NTP_SERVER", server, sizeof(server), "") || !*server)
        strtcpy(server, NTP_DEFAULT_SERVER, sizeof(server));
    if (!qmtech_get("TZ", rule, sizeof(rule), "") || !tz_parse(rule, &z))
        tz_parse(TZ_DEFAULT, &z);
    const char *error = net_time(server, &t);
    if (error)
        return error;
    rtc_set_aligned(&t, &z, &set, &drift);
    // Setup can continue this boot without another POST.
    clock_sync_from_rtc();
    tz_offset(&z, t.seconds, &dst);
    // SeaBIOS's printf does not pad numbers.
    int ahead = drift < 0 ? -drift : drift;
    char was[24] = "it was right";
    if (drift)
        snprintf(was, sizeof(was), "was %d s %s", ahead, drift < 0 ? "slow" : "fast");
    snprintf(text, size, "Clock set to %d-%d%d-%d%d %d%d:%d%d:%d%d %s (%s)",
             set.year, set.month / 10, set.month % 10, set.day / 10, set.day % 10,
             set.hour / 10, set.hour % 10, set.minute / 10, set.minute % 10,
             set.second / 10, set.second % 10, dst ? z.dst_name : z.std_name, was);
    return NULL;
}
