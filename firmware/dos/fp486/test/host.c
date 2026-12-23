/* A model of the FP-486 ports FP486.EXE uses, for tests on Linux.
 *
 * The SD engine (rtl/storage/sd_disk.sv) works on the card image named by
 * FP486_CARD; its slots, locks and boot word persist in FP486_STATE between
 * runs, as they do on the board between programs. The CD drive's
 * configuration stream goes to FP486_CD_LOG. The Sound Blaster
 * configuration register keeps its value in the state file too, as does the
 * WLAN the Pico (modelled at 55Dh/55Eh) has joined. Configuration space
 * shows the RTL8029 at 00:03.0.
 *
 * For FETCH, COM1 is the terminal FP486_COM1 names, and the RTL8029's wire
 * the packet socket FP486_NET names, a message a frame (see fetch_test.py).
 * With FP486_NIC_OWNED a driver had the card running before; the model
 * then checks that it is left so.
 *
 * The RTC's CMOS (70h/71h) keeps its bytes in the state file; it does not
 * tick. When its divider starts, FP486_RTC_LOG gets the time it holds and
 * the host's clock in milliseconds.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifndef _WIN32
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>
#endif

#include "../hw.h"

static FILE *card;
static u32 card_sectors_;
static struct {
    u32 base[SLOT_COUNT], count[SLOT_COUNT], read_only[SLOT_COUNT], locked[SLOT_COUNT], boot, sb_config;
    u32 wlan_state, video_timing;
    u32 hdmi[8], hdmi_new[8], hdmi_read, hdmi_set;
    u8 wlan_ssid[33], wlan_allow_n;
    u8 cmos[128], cmos_index;
} state = { .sb_config = 0x5156 };
static u32 reg_lba, reg_count, status;
static u32 command, pending, pointer;
static u8 buffer[32 * 512];
static FILE *cd_log;

static void save_state(void)
{
    const char *path = getenv("FP486_STATE");
    FILE *f = path ? fopen(path, "wb") : NULL;
    if (f) {
        fwrite(&state, sizeof(state), 1, f);
        fclose(f);
    }
}

static void host_init(void)
{
    const char *path;
    FILE *f;
    if (card)
        return;
    path = getenv("FP486_CARD");
    card = path ? fopen(path, "r+b") : NULL;
    if (!card) {
        fprintf(stderr, "host: FP486_CARD must name a card image\n");
        exit(99);
    }
    fseek(card, 0, SEEK_END);
    card_sectors_ = (u32)(ftell(card) / 512);
    path = getenv("FP486_STATE");
    f = path ? fopen(path, "rb") : NULL;
    if (f) {
        if (fread(&state, sizeof(state), 1, f) != 1)
            fprintf(stderr, "host: short state file\n");
        fclose(f);
    }
    path = getenv("FP486_CD_LOG");
    cd_log = path ? fopen(path, "a") : NULL;
    atexit(save_state);
    status = SD_READY;
}

static void finish(u32 error)
{
    status = (status & SD_READY) | error << 8;
}

static void run(u32 control)
{
    u32 cmd = control & 7, slot = control >> 3 & 3, s, end = reg_lba + reg_count;
    command = cmd;
    switch (cmd) {
    case SD_READ_CARD:
    case SD_WRITE_CARD:
        if (!reg_count || reg_count > 32 || end > card_sectors_ || end < reg_lba) {
            finish(SD_E_INVALID);
            return;
        }
        if (cmd == SD_WRITE_CARD)
            for (s = 0; s < SLOT_COUNT; s++)
                if (state.count[s] && reg_lba < state.base[s] + state.count[s] && state.base[s] < end) {
                    if (getenv("FP486_TRACE"))
                        fprintf(stderr, "host: refused %u+%u, slot %u at %u+%u\n", reg_lba, reg_count, s,
                                state.base[s], state.count[s]);
                    finish(SD_E_PROTECTED);
                    return;
                }
        pending = reg_count * 512;
        pointer = 0;
        if (cmd == SD_READ_CARD) {
            fseek(card, (long)reg_lba * 512, SEEK_SET);
            if (fread(buffer, 1, pending, card) != pending)
                memset(buffer, 0, pending);
            status = SD_READY | SD_READ_DATA;
        } else
            status = SD_READY | SD_WRITE_DATA;
        return;
    case SD_MOUNT_IMAGE:
        if (state.locked[slot]) {
            finish(SD_E_LOCKED);
            return;
        }
        state.base[slot] = reg_count ? reg_lba : 0;
        state.count[slot] = reg_count;
        state.read_only[slot] = (control & SD_READ_ONLY) != 0;
        finish(0);
        if (reg_count)
            status |= SD_MOUNTED;
        return;
    case SD_QUERY_SLOT:
        reg_lba = state.base[slot];
        reg_count = state.count[slot];
        finish(0);
        status |= (state.count[slot] ? SD_MOUNTED : 0) | (state.read_only[slot] ? SD_IS_READ_ONLY : 0) |
                  (state.locked[slot] ? SD_LOCKED : 0);
        return;
    case SD_LOCK_SLOT:
        state.locked[slot] = 1;
        finish(0);
        return;
    default:
        finish(SD_E_INVALID);
    }
}

static u32 pci_address;
/* With FP486_SYNTH, a synth host that only starts and stops. */
static u32 synth_control, synth_at;
static u8 synth_window[0x400000];

/* The HDMI output's mode, 720p at first. With FP486_NO_LOCK, no clock starts. */
static void hdmi_reset(void)
{
    static const u32 start[8] = { 0x56000001, 110 << 13 | 1280, 1650 << 13 | 40, 5 << 12 | 720, 750 << 12 | 5, 0xc20,
                                  10 << 17 | 297 << 7 | 2, 0 };
    memcpy(state.hdmi, start, sizeof(start));
    memcpy(state.hdmi_new, start, sizeof(start));
    state.hdmi_set = 1;
}

static void hdmi_port(u32 value)
{
    u32 reg = value >> 28, count;
    if (!state.hdmi_set)
        hdmi_reset();
    value &= 0xfffffff;
    if (!reg)
        state.hdmi_read = value;
    else if (reg == 7)
        state.hdmi[7] = value;
    else if (reg < 7)
        state.hdmi_new[reg] = value;
    if (reg != 6)
        return;
    count = state.hdmi[0] + 0x10;
    if (getenv("FP486_NO_LOCK"))
        count += 0x100;
    else
        memcpy(state.hdmi + 1, state.hdmi_new + 1, 6 * 4);
    state.hdmi[0] = 0x56000001 | (count & 0xff0);
}

/* The monitor's EDID from the file FP486_EDID. */
static u8 edid[256];
static unsigned edid_at, edid_ready;

static void edid_read(unsigned block)
{
    const char *path = getenv("FP486_EDID");
    FILE *f = path ? fopen(path, "rb") : NULL;
    edid_at = (block & 1) * 128;
    edid_ready = f && fread(edid, 1, sizeof(edid), f) > 127;
    if (f)
        fclose(f);
}

unsigned in32(unsigned port)
{
    host_init();
    switch (port) {
    case SD_CONTROL: return status;
    case SD_LBA: return reg_lba;
    case SD_COUNT: return reg_count;
    case SD_LAST: return card_sectors_ - 1;
    case SD_CLOCK: return 25000000;
    case SD_BOOT: return state.boot;
    case VIDEO_TIMING: return state.video_timing;
    case HDMI_MODE:
        if (!state.hdmi_set)
            hdmi_reset();
        return state.hdmi[state.hdmi_read & 7];
    case CD_CONFIG: return CD_MAGIC;
    case SYNTH_ID: return getenv("FP486_SYNTH") ? 0x544e5953u : 0;
    case SYNTH_CONTROL: return (synth_control & 0xe) | (synth_control & 1 ? 0x10 : 0);
    case 0xcfc:
        switch (pci_address) {
        case 0x80001800u: return 0x802910ecu;
        case 0x80001810u: return 0xc101;
        case 0x8000183cu: return 0x0100010b;
        }
        break;
    }
    return 0xffffffffu;
}

void out32(unsigned port, unsigned value)
{
    host_init();
    switch (port) {
    case SD_CONTROL: run(value); break;
    case SD_LBA: reg_lba = value; break;
    case SD_COUNT: reg_count = value; break;
    case SD_BOOT: state.boot = value; break;
    case SYNTH_CONTROL: synth_control = value; break;
    case SYNTH_ADDRESS: synth_at = value; break;
    case VIDEO_TIMING: state.video_timing = value & 1; break;
    case HDMI_MODE: hdmi_port(value); break;
    case 0xcf8: pci_address = value; break;
    case CD_CONFIG: if (cd_log) fprintf(cd_log, "cmd %u\n", value); break;
    case CD_DATA: if (cd_log) fprintf(cd_log, "  %u\n", value); break;
    }
}

static void nic_block(void *data, unsigned count, int in);

void in_block(unsigned port, void *data, unsigned count)
{
    if (port == SYNTH_DATA) {
        memcpy(data, synth_window + (synth_at & 0x3fffff), count * 4);
        synth_at += count * 4;
        return;
    }
    if (port != SD_DATA) {
        nic_block(data, count, 1);
        return;
    }
    if (command != SD_READ_CARD || count * 4 > pending - pointer) {
        fprintf(stderr, "host: bad data read\n");
        exit(98);
    }
    memcpy(data, buffer + pointer, count * 4);
    pointer += count * 4;
    if (pointer == pending)
        status = SD_READY;
}

void out_block(unsigned port, const void *data, unsigned count)
{
    if (port == SYNTH_DATA) {
        memcpy(synth_window + (synth_at & 0x3fffff), data, count * 4);
        synth_at += count * 4;
        return;
    }
    if (port != SD_DATA) {
        nic_block((void *)data, count, 0);
        return;
    }
#ifdef FP486_WIN
    /* At a real card's pace, to see copies go on. */
    if (getenv("FP486_SLOW"))
        poll_pause();
#endif
    if (command != SD_WRITE_CARD || count * 4 > pending - pointer) {
        fprintf(stderr, "host: bad data write\n");
        exit(98);
    }
    memcpy(buffer + pointer, data, count * 4);
    pointer += count * 4;
    if (pointer == pending) {
        fseek(card, (long)reg_lba * 512, SEEK_SET);
        fwrite(buffer, 1, pending, card);
        fflush(card);
        status = SD_READY;
    }
}

/* The WLAN control channel: a command, and the Pico's reply packet at once.
   "Home" with key "secret123" joins; another known name has the wrong key. */
static u8 wlan_command[128], wlan_reply[1024];
static unsigned wlan_count, wlan_read, wlan_token;

static unsigned reply_begin(unsigned op, unsigned result)
{
    memset(wlan_reply, 0, sizeof(wlan_reply));
    wlan_reply[0] = 3;
    wlan_reply[1] = (u8)wlan_token;
    wlan_reply[4] = (u8)op;
    wlan_reply[5] = (u8)result;
    return 6;
}

static void wlan_run(void)
{
    static const char *const networks[] = { "Home", "Cafe Guest", "Neighbour" };
    const u8 *b = wlan_command;
    unsigned n = 6, i;
    wlan_token = wlan_token % 255 + 1;
    switch (b[0]) {
    case 1:
        reply_begin(1, 0);
        wlan_reply[n] = (u8)state.wlan_state;
        wlan_reply[n + 1] = state.wlan_state == 2 ? (u8)-48 : 0;
        memcpy(wlan_reply + n + 2, "\x28\xcd\xc1\x00\x11\x22", 6);
        wlan_reply[n + 8] = (u8)strlen((char *)state.wlan_ssid);
        memcpy(wlan_reply + n + 9, state.wlan_ssid, wlan_reply[n + 8]);
        wlan_reply[n + 41] = 7;
        wlan_reply[n + 57] = state.wlan_allow_n;
        n += 58;
        break;
    case 2: {
        u8 len = b[1] <= 32 ? b[2 + b[1]] & 0x7f : 0;
        if (!b[1] || b[1] > 32 || (len && len < 8)) {
            n = reply_begin(2, 2);
            break;
        }
        n = reply_begin(2, 0);
        state.wlan_allow_n = b[2 + b[1]] >> 7;
        memset(state.wlan_ssid, 0, sizeof(state.wlan_ssid));
        memcpy(state.wlan_ssid, b + 2, b[1]);
        if (!strcmp((char *)state.wlan_ssid, "Home"))
            state.wlan_state = len == 9 && !memcmp(b + 3 + b[1], "secret123", 9) ? 2 : 4;
        else
            state.wlan_state = 3;
        break;
    }
    case 3:
        n = reply_begin(3, 0);
        state.wlan_state = 0;
        memset(state.wlan_ssid, 0, sizeof(state.wlan_ssid));
        break;
    case 4:
        n = reply_begin(4, 0);
        wlan_reply[n++] = 3;
        for (i = 0; i < 3; i++, n += 36) {
            wlan_reply[n] = (u8)(-40 - 10 * (int)i);
            wlan_reply[n + 1] = (u8)(1 + 5 * i);
            wlan_reply[n + 2] = i == 1 ? 0 : 6;
            wlan_reply[n + 3] = (u8)strlen(networks[i]);
            memcpy(wlan_reply + n + 4, networks[i], strlen(networks[i]));
        }
        break;
    default:
        n = reply_begin(b[0], 2);
    }
    wlan_reply[2] = n & 0xff;
    wlan_reply[3] = (u8)(n >> 8);
}

#ifndef _WIN32
/* COM1: enough of a 16550 for polled bytes, with port 520h's fast rate. */
static int com = -1;
static u8 com_in[4096], com_out[1024], com_lcr, com_ier, com_mcr, com_rate, com_divisor[2];
static unsigned com_at, com_count, com_sent;

static void com_flush(void)
{
    unsigned n = 0;
    while (n < com_sent) {
        ssize_t r = write(com, com_out + n, com_sent - n);
        if (r < 0)
            break;
        n += (unsigned)r;
    }
    com_sent = 0;
}

static unsigned com_read(unsigned port)
{
    struct pollfd p = { com, POLLIN, 0 };
    ssize_t n;
    switch (port) {
    case 0x3f8:
        if (com_lcr & 0x80)
            return com_divisor[0];
        return com_at < com_count ? com_in[com_at++] : 0;
    case 0x3f9: return com_lcr & 0x80 ? com_divisor[1] : com_ier;
    case 0x3fb: return com_lcr;
    case 0x3fc: return com_mcr;
    case 0x3fd:
        com_flush();
        if (com_at == com_count && poll(&p, 1, 0) == 1) {
            n = read(com, com_in, sizeof(com_in));
            com_at = 0;
            com_count = n > 0 ? (unsigned)n : 0;
        }
        return 0x60 | (com_at < com_count);
    case 0x520: return com_rate;
    }
    return 0;
}

static void com_write(unsigned port, unsigned value)
{
    switch (port) {
    case 0x3f8:
        if (com_lcr & 0x80) {
            com_divisor[0] = (u8)value;
            com_rate = 0;
        } else if (com_sent < sizeof(com_out))
            com_out[com_sent++] = (u8)value;
        break;
    case 0x3f9:
        if (com_lcr & 0x80) {
            com_divisor[1] = (u8)value;
            com_rate = 0;
        } else
            com_ier = (u8)value;
        break;
    case 0x3fb: com_lcr = (u8)value; break;
    case 0x3fc: com_mcr = (u8)value; break;
    case 0x520: com_rate = value & 3; break;
    }
}

/* The RTL8029 at C100h: its 8390, buffer RAM and PROM, as
   rtl/io/rtl8029.sv; no interrupts, and frames for anyone. */
enum { NIC = 0xc100 };
static int net = -1, nic_owned;
static struct nic {
    u8 cr, reg[16], par[6], mar[8], curr, isr, ram[0x8000];
    u16 rsar, rbcr;
} nic, nic_before;
static const u8 nic_mac[6] = { 0x28, 0xcd, 0xc1, 0x00, 0x11, 0x22 };

static void nic_receive(void)
{
    u8 frame[1600] = { 0 }, head[4];
    u8 start = nic.reg[1], stop = nic.reg[2], page;
    ssize_t n;
    unsigned total, i;
    if ((nic.cr & 3) != 2 || start < 0x40 || stop > 0xc0 || start >= stop)
        return;
    for (;;) {
        int space = nic.reg[3] - nic.curr;
        if (space <= 0)
            space += stop - start;
        if (space < 13 || (n = recv(net, frame, 1514, MSG_DONTWAIT)) <= 0)
            return;
        total = (n < 60 ? 60 : (unsigned)n) + 4;
        page = (u8)(nic.curr + (total + 259) / 256);
        if (page >= stop)
            page = (u8)(page - stop + start);
        head[0] = 1;
        head[1] = page;
        head[2] = (u8)total;
        head[3] = (u8)(total >> 8);
        for (i = 0; i < total; i++) {
            unsigned at = nic.curr * 256 + i;
            if (at >= stop * 256u)
                at -= (stop - start) * 256u;
            nic.ram[at - 0x4000] = i < 4 ? head[i] : frame[i - 4];
        }
        nic.curr = page;
        nic.isr |= 1;
    }
}

static u8 *nic_data(void)
{
    static u8 other;
    u16 at = nic.rsar++;
    if (nic.rsar == nic.reg[2] * 256)
        nic.rsar = (u16)(nic.reg[1] * 256);
    other = at < 12 ? nic_mac[at / 2] : 0xff;
    return at >= 0x4000 && at < 0xc000 ? &nic.ram[at - 0x4000] : &other;
}

static void nic_block(void *data, unsigned count, int in)
{
    u8 *p = data;
    if (count * 4 != nic.rbcr) {
        fprintf(stderr, "host: %u bytes of a remote DMA of %u\n", count * 4, nic.rbcr);
        exit(95);
    }
    for (count *= 4; count; count--, p++)
        if (in)
            *p = *nic_data();
        else
            *nic_data() = *p;
}

static unsigned nic_read(unsigned r)
{
    nic_receive();
    if (r == 0)
        return nic.cr;
    if (r > 15)
        return 0;
    switch (nic.cr >> 6) {
    case 0: return r == 3 ? nic.reg[3] : r == 7 ? nic.isr : 0;
    case 1: return r < 7 ? nic.par[r - 1] : r == 7 ? nic.curr : nic.mar[r - 8];
    case 2: return nic.reg[r];
    }
    return 0;
}

static void nic_write(unsigned r, unsigned value)
{
    u8 v = (u8)value;
    if (r == 0) {
        nic.cr = v & ~4;
        if (v & 4) {
            unsigned n = nic.reg[5] | nic.reg[6] << 8;
            if ((nic.cr & 3) != 2 || n < 60 || n > 1514) {
                fprintf(stderr, "host: bad transmit of %u bytes\n", n);
                exit(97);
            }
            send(net, nic.ram + nic.reg[4] * 256 - 0x4000, n, MSG_NOSIGNAL);
            nic.isr |= 2;
        }
        if ((v & 0x38) == 8 || (v & 0x38) == 0x10)
            nic.rbcr = (u16)(nic.reg[10] | nic.reg[11] << 8);
    } else if (nic.cr >> 6 == 1) {
        if (r < 7)
            nic.par[r - 1] = v;
        else if (r == 7)
            nic.curr = v;
        else
            nic.mar[r - 8] = v;
    } else if (nic.cr >> 6 == 0) {
        if (r == 7)
            nic.isr &= ~v;
        else if (r < 16)
            nic.reg[r] = v;
        if (r == 8 || r == 9)
            nic.rsar = (u16)(nic.reg[8] | nic.reg[9] << 8);
    }
}

static void nic_check(void)
{
    static const u8 kept[] = { 1, 2, 4, 12, 13, 14, 15 };
    unsigned i, bad = 0;
    if (!nic_owned)
        return;
    for (i = 0; i < sizeof(kept); i++)
        bad |= nic.reg[kept[i]] != nic_before.reg[kept[i]];
    if (bad || nic.cr != nic_before.cr || nic.curr != nic_before.curr || memcmp(nic.par, nic_before.par, 6) ||
        memcmp(nic.mar, nic_before.mar, 8) || nic.reg[3] != nic_before.reg[3])
        printf("host: the network card was not left as it was\n");
}

static void links_init(void)
{
    static int done;
    const char *path;
    if (done)
        return;
    done = 1;
    path = getenv("FP486_COM1");
    if (path && (com = open(path, O_RDWR | O_NOCTTY)) >= 0) {
        struct termios t;
        tcgetattr(com, &t);
        cfmakeraw(&t);
        tcsetattr(com, TCSANOW, &t);
    }
    path = getenv("FP486_NET");
    if (path) {
        struct sockaddr_un a = { .sun_family = AF_UNIX };
        snprintf(a.sun_path, sizeof(a.sun_path), "%s", path);
        net = socket(AF_UNIX, SOCK_SEQPACKET, 0);
        if (connect(net, (struct sockaddr *)&a, sizeof(a))) {
            perror("host: FP486_NET");
            exit(96);
        }
        nic.cr = 0x21;
        nic_owned = getenv("FP486_NIC_OWNED") != NULL;
        if (nic_owned) {
            static const u8 regs[16] = { 0, 0x4c, 0x80, 0x5f, 0x40, 60, 0, 0, 0, 0, 0, 0, 0x0c, 0, 0x49, 0x0b };
            memcpy(nic.reg, regs, 16);
            memcpy(nic.par, nic_mac, 6);
            memset(nic.mar, 0xa5, 8);
            nic.curr = 0x60;
            nic.cr = 0x22;
            nic_before = nic;
            atexit(nic_check);
        }
    }
}

#else
/* The Windows program's model has neither: it leaves both to Windows. */
enum { NIC = 0xc100 };
static int com = -1, net = -1;
#define com_read(port) 0
#define com_write(port, value) ((void)0)
#define nic_read(r) 0
#define nic_write(r, value) ((void)0)
#define links_init() ((void)0)

static void nic_block(void *data, unsigned count, int in)
{
    (void)data, (void)count, (void)in;
}
#endif

static void cmos_write(unsigned value)
{
    u8 *c = state.cmos;
    unsigned index = state.cmos_index & 0x7f;
#ifndef _WIN32
    const char *path = getenv("FP486_RTC_LOG");
    if (index == 0x0a && (c[0x0a] & 0x70) == 0x60 && (value & 0x70) == 0x20 && path) {
        FILE *f = fopen(path, "a");
        struct timespec t;
        clock_gettime(CLOCK_REALTIME, &t);
        if (f) {
            fprintf(f, "%02x%02x-%02x-%02x %02x:%02x:%02x wd%u b%02x at %lld.%03ld\n", c[0x32], c[9], c[8], c[7],
                    c[4], c[2], c[0], c[6], c[0x0b], (long long)t.tv_sec, t.tv_nsec / 1000000);
            fclose(f);
        }
    }
#endif
    c[index] = (u8)value;
    save_state();
}

unsigned inp(unsigned port)
{
    host_init();
    links_init();
    if (!state.cmos[0x0b]) {
        static const u8 start[] = { 0x00, 0, 0x00, 0, 0x00, 0, 0x05, 0x01, 0x01, 0x26 };
        memcpy(state.cmos, start, sizeof(start));
        state.cmos[0x0a] = 0x26;
        state.cmos[0x0b] = 0x02;
        state.cmos[0x32] = 0x20;
    }
    if (port == 0x71)
        return state.cmos[state.cmos_index & 0x7f];
    if (com >= 0 && ((port >= 0x3f8 && port < 0x400) || port == 0x520))
        return com_read(port);
    if (net >= 0 && port >= NIC && port < NIC + 32)
        return nic_read(port - NIC);
    if (port == PICO_STATUS)
        return 0x11 | (getenv("FP486_EDID") ? 2 : 0) | edid_ready << 3;
    if (port == PICO_EDID)
        return edid[edid_at++ & 255];
    if (port == WLAN_CONTROL)
        return 0x80 | 0x40 | 0x08 | 0x02 | (state.wlan_state == 2 ? 0x04 : 0);
    if (port == WLAN_DATA)
        return wlan_read < sizeof(wlan_reply) ? wlan_reply[wlan_read++] : 0xff;
    if (port == DSP_STATUS)
        return 0x80;
    if (port == DSP_READ)
        return 0xaa;
    return 0xff;
}

void outp(unsigned port, unsigned value)
{
    host_init();
    links_init();
    if (port == 0x70)
        state.cmos_index = (u8)value;
    if (port == 0x71) {
        inp(0x70);
        cmos_write(value);
    }
    if (com >= 0 && ((port >= 0x3f8 && port < 0x400) || port == 0x520))
        com_write(port, value);
    if (net >= 0 && port >= NIC && port < NIC + 32)
        nic_write(port - NIC, value);
    if (port == PICO_STATUS)
        edid_read(value);
    if (port == WLAN_DATA && wlan_count < sizeof(wlan_command))
        wlan_command[wlan_count++] = (u8)value;
    if (port == WLAN_CONTROL && value & 1)
        wlan_count = wlan_read = 0;
    if (port == WLAN_CONTROL && value & 2) {
        wlan_run();
        wlan_read = 0;
    }
    if (port == KBC_COMMAND && value == 0xfe) {
        printf("[reboot]\n");
        exit(0);
    }
}

unsigned inpw(unsigned port)
{
    host_init();
    return port == SB_CONFIG ? state.sb_config : 0xffff;
}

void outpw(unsigned port, unsigned value)
{
    host_init();
    if (port == SB_CONFIG)
        state.sb_config = value;
}

#ifndef _WIN32
unsigned host_ticks(void)
{
    static unsigned ticks;
    if (getenv("FP486_COM1") || getenv("FP486_NET")) {
        struct timespec t;
        clock_gettime(CLOCK_MONOTONIC, &t);
        return (unsigned)(t.tv_sec * 182 / 10 + t.tv_nsec / 54925000);
    }
    return ticks += 5;
}

char *strupr(char *s)
{
    char *p;
    for (p = s; *p; p++)
        if (*p >= 'a' && *p <= 'z')
            *p -= 32;
    return s;
}
#endif
