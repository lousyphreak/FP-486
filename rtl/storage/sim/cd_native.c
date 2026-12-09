// SPDX-License-Identifier: GPL-2.0-or-later
// The CD-ROM drive's firmware (firmware/cdrom, built with CD_NATIVE) on the
// host, against a C model of its hardware in rtl/storage/cdrom_drive.sv: the
// host access mailbox, the hardware's PIO data reads, the timers' test bench
// bits, the card reads into the sector cache and the DMA engine; and of its
// audio output, rtl/storage/cd_audio.sv. A drive under test for cd_gen.c,
// beside the RTL (cd_rtl.cpp).
//
// The firmware runs only when the model calls fw_poll: while a host access
// waits for its reply, and in settle and fire. Card reads and DMA transfers
// take a random number of the firmware's status polls; a card read lands in
// the cache when it ends. The microsecond counter is frozen, so timers fire
// only when the bench fires them.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cd_dut.h"
#include "fw.h"

uint8_t hal_buf[65536];
uint8_t hal_cache[32768];

static uint64_t rng_state;
static unsigned rnd(unsigned n)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return n ? (unsigned) (rng_state % n) : 0;
}

static uint8_t *mem;
static uint32_t mem_bytes;
static const uint8_t *card;
static uint32_t card_sectors;
static long polls, card_reads, card_read_sectors, dma_ops, host_fast, host_slow;

// ---- Hardware state ----
static struct {
    int      req_pending, req_we, req_region, req_addr;
    unsigned req_sel;
    uint32_t req_wdata, reply;
    int      pio_on;
    uint32_t pio_pos, pio_rpos, pio_max, pio_len;
    int      irq;
    unsigned armed, busy, fire, fire_watch, fire_seen;
    int      mount_seen, mounted;
    uint32_t image_sectors;
    uint32_t sd_lba, sd_count, sd_base;
    int      sd_busy, sd_wait;
    uint8_t  sd_error;
    uint32_t dma_mem, dma_buf, dma_len;
    int      dma_busy, dma_wait;
    uint8_t  dma_line[16];
} hw;

static uint8_t mem_byte(uint32_t a) { return a < mem_bytes ? mem[a] : 0xff; }

static void card_finish(void)
{
    const int bad = hw.sd_count == 0 || hw.sd_count > 32 || (uint64_t) hw.sd_lba + hw.sd_count > card_sectors;
    if (bad) {
        printf("cd_native: card read of %u sectors at %u (card %u)\n", hw.sd_count, hw.sd_lba, card_sectors);
        hw.sd_error = 8;
    } else {
        for (uint32_t w = 0; w < hw.sd_count * 128; w++)
            memcpy(&hal_cache[((hw.sd_base + w) & 8191) * 4], card + (uint64_t) hw.sd_lba * 512 + w * 4, 4);
        hw.sd_error = 0;
        card_reads++;
        card_read_sectors += hw.sd_count;
    }
    hw.sd_busy = 0;
}

static void dma_run(int op)
{
    dma_ops++;
    if (op & 2) {
        // One line.
        for (int b = 0; b < 16; b++)
            hw.dma_line[b] = mem_byte((hw.dma_mem & ~15u) + b);
        return;
    }
    for (; hw.dma_len; hw.dma_len--, hw.dma_mem++, hw.dma_buf++) {
        if (op & 1)
            hal_buf[hw.dma_buf & 0xffff] = mem_byte(hw.dma_mem);
        else if (hw.dma_mem < mem_bytes)
            mem[hw.dma_mem] = hal_buf[hw.dma_buf & 0xffff];
    }
}

// ---- The audio output (cd_audio.sv) ----
// The run queue, the ring of samples and the count, as cd_audio has them.
// The ring fills a read (up to 32 sectors) at a time, after a random number
// of register reads.
#define AUD_RING 16384u
static struct {
    int      play, events, cur_valid, cur_silent, next_valid, next_silent, wait;
    uint64_t cur_dword, next_dword;
    uint32_t cur_left, next_left, lba, count, frame_sample, wp, rp;
    uint32_t ring[AUD_RING];
} aud;

static void aud_reset(void)
{
    memset(&aud, 0, sizeof(aud));
}

static int aud_idle(void) { return !aud.cur_valid && !aud.next_valid; }
static int aud_ready(void) { return !aud.play || aud.wp != aud.rp || aud_idle(); }

static void aud_step(void)
{
    if (aud.cur_valid && !aud.cur_left)
        aud.cur_valid = 0;
    if (!aud.cur_valid && aud.next_valid) {
        aud.cur_valid  = 1;
        aud.cur_silent = aud.next_silent;
        aud.cur_dword  = aud.next_dword;
        aud.cur_left   = aud.next_left;
        aud.next_valid = 0;
        aud.events |= 2;
    }
    if (!aud.cur_valid || aud.wait-- > 0)
        return;
    const uint32_t room = AUD_RING - (aud.wp - aud.rp);
    const uint32_t skip = (uint32_t) (aud.cur_dword & 127);
    uint32_t       n    = 4096 - skip;
    if (aud.cur_silent)
        n = aud.cur_left;
    else if (room < 4096)
        return;
    if (n > aud.cur_left)
        n = aud.cur_left;
    if (n > room)
        n = room;
    for (uint32_t i = 0; i < n; i++) {
        const uint64_t a = (aud.cur_dword + i) * 4;
        uint32_t       v = 0;
        if (!aud.cur_silent && a + 4 <= (uint64_t) card_sectors * 512)
            memcpy(&v, card + a, 4);
        aud.ring[aud.wp++ % AUD_RING] = v;
    }
    aud.cur_dword += n;
    aud.cur_left -= n;
    aud.wait = aud.cur_silent ? 0 : rnd(4) ? (int) rnd(8) : 20 + (int) rnd(400);
}

static uint32_t aud_read(uint32_t off)
{
    switch (off) {
        case 0x80: return (aud.wp == aud.rp) << 3 | aud_idle() << 2 | !aud.next_valid << 1 | aud.play;
        case 0x84: return aud.events;
        case 0x88: return aud.count;
        default: return 0;
    }
}

static void aud_write(uint32_t off, uint32_t val)
{
    switch (off) {
        case 0x80:
            aud.play = val & 1;
            if (val & 2) {
                aud.cur_valid = aud.next_valid = 0;
                aud.rp           = aud.wp;
                aud.frame_sample = val >> 16 & 0x3ff;
            }
            break;
        case 0x84: aud.events &= ~val; break;
        case 0x8c: aud.lba = val; break;
        case 0x90:
            if (!aud.next_valid) {
                aud.next_valid  = 1;
                aud.next_silent = (val >> 7) & 1;
                aud.next_dword  = (uint64_t) aud.lba * 128 + (val & 127);
                aud.next_left   = val >> 8;
                if (!aud.cur_valid)
                    aud_step();
            }
            break;
        default: break;
    }
}

// Something that takes time: the DMA engine and the audio output move on.
static void tick(void)
{
    aud_step();
    if (hw.dma_busy && --hw.dma_wait <= 0)
        hw.dma_busy = 0;
}

uint32_t hal_reg_read(uint32_t off)
{
    polls++;
    tick();
    if (off >= 0x80)
        return aud_read(off);
    switch (off) {
        case R_HOST_REQ:
            return hw.req_pending ? (0x80000000u | (uint32_t) hw.req_we << 30 | (uint32_t) hw.req_region << 28 |
                                     (uint32_t) hw.req_addr << 27 | hw.req_sel << 16)
                                  : 0;
        case R_HOST_WDATA: return hw.req_wdata;
        case R_PIO_CTRL: return hw.pio_on;
        case R_PIO_POS: return hw.pio_pos;
        case R_PIO_RPOS: return hw.pio_rpos;
        case R_PIO_MAX: return hw.pio_max;
        case R_PIO_LEN: return hw.pio_len;
        case R_IRQ: return hw.irq;
        case R_USEC: return 0;
        case R_BENCH: return hw.fire;
        case R_MOUNT: return hw.mount_seen;
        case R_IMAGE: return hw.image_sectors;
        case R_SD_CMD:
            // The card's latency counts the firmware's status polls, about
            // one per main-loop pass, so a read can still be under way
            // when the firmware goes idle and the test bench moves on.
            if (hw.sd_busy && --hw.sd_wait <= 0)
                card_finish();
            return (uint32_t) hw.sd_error << 8 | hw.sd_busy;
        case R_DMA_MEM: return hw.dma_mem;
        case R_DMA_BUF: return hw.dma_buf;
        case R_DMA_LEN: return hw.dma_len;
        case R_DMA_OP: return 2 | hw.dma_busy;
        case 0x50: case 0x54: case 0x58: case 0x5c: {
            uint32_t v;
            memcpy(&v, &hw.dma_line[off - 0x50], 4);
            return v;
        }
        default: return 0;
    }
}

void hal_reg_write(uint32_t off, uint32_t val)
{
    if (off >= 0x80) {
        aud_write(off, val);
        return;
    }
    switch (off) {
        case R_HOST_REPLY:
            if (hw.req_pending) {
                hw.req_pending = 0;
                hw.reply       = val;
            }
            break;
        case R_PIO_CTRL: hw.pio_on = val & 1; break;
        case R_PIO_POS: hw.pio_pos = val; break;
        case R_PIO_RPOS: hw.pio_rpos = val; break;
        case R_PIO_MAX: hw.pio_max = val; break;
        case R_PIO_LEN: hw.pio_len = val; break;
        case R_IRQ: hw.irq = val & 1; break;
        case R_BENCH:
            hw.armed = val & 3;
            hw.busy  = (val >> 2) & 1;
            if (hw.fire_watch && !(hw.armed & hw.fire_watch))
                hw.fire_seen = 1;
            break;
        case R_MOUNT:
            if (val & 1)
                hw.mount_seen = 0;
            break;
        case R_SD_LBA: hw.sd_lba = val; break;
        case R_SD_CMD:
            if (!hw.sd_busy) {
                hw.sd_count = val & 63;
                hw.sd_base  = (val >> 16) & 8191;
                hw.sd_busy  = 1;
                hw.sd_error = 0;
                hw.sd_wait  = rnd(4) ? 1 + (int) rnd(8) : 20 + (int) rnd(400);
            }
            break;
        case R_DMA_MEM: if (!hw.dma_busy) hw.dma_mem = val; break;
        case R_DMA_BUF: if (!hw.dma_busy) hw.dma_buf = val; break;
        case R_DMA_LEN: if (!hw.dma_busy) hw.dma_len = val; break;
        case R_DMA_OP:
            if (!hw.dma_busy) {
                dma_run(val);
                hw.dma_busy = 1;
                hw.dma_wait = 1 + (int) rnd(6);
            }
            break;
        default: break;
    }
}

// ---- The drive under test ----

static void native_settle(void);

static void native_init(uint64_t seed, uint8_t *memory, uint32_t memory_kib)
{
    rng_state = seed * 0x9e3779b97f4a7c15ull + 1;
    mem       = memory;
    mem_bytes = memory_kib * 1024;
    memset(&hw, 0, sizeof(hw));
    aud_reset();
    memset(hal_buf, 0x5a, sizeof(hal_buf)); // what was there before: not zero
    memset(hal_cache, 0xa5, sizeof(hal_cache));
    fw_init();
    native_settle();
}

static void native_card(const uint8_t *data, uint32_t sectors)
{
    card         = data;
    card_sectors = sectors;
}

static void native_mount(void)
{
    hw.image_sectors = card_sectors;
    hw.mount_seen    = 1;
}

static void native_reset(void)
{
    const uint32_t image = hw.image_sectors;
    memset(&hw, 0, sizeof(hw));
    aud_reset();
    hw.image_sectors = image;
    fw_init();
    native_settle();
}

static void fail_hang(const char *what)
{
    printf("cd_native: %s\n", what);
    exit(1);
}

static uint32_t native_io(int region, int addr, unsigned sel, int we, uint32_t wdata)
{
    // The hardware's PIO data read (cdrom_drive's fast path).
    if (!we && region == 0 && !addr && (sel == 3 || sel == 15) && hw.pio_on && !hw.req_pending) {
        const uint32_t step = sel == 15 ? 4 : 2;
        if ((uint64_t) hw.pio_pos + step < hw.pio_len && (uint64_t) hw.pio_rpos + step < hw.pio_max) {
            const uint32_t w = (hw.pio_pos >> 1) & 0x7fff, w1 = (w + 1) & 0x7fff;
            uint32_t v = hal_buf[w * 2] | (uint32_t) hal_buf[w * 2 + 1] << 8;
            v |= sel == 15 ? (uint32_t) (hal_buf[w1 * 2] | hal_buf[w1 * 2 + 1] << 8) << 16 : 0xffff0000u;
            hw.pio_pos += step;
            hw.pio_rpos += step;
            host_fast++;
            return v;
        }
    }
    host_slow++;
    hw.req_pending = 1;
    hw.req_we      = we;
    hw.req_region  = region;
    hw.req_addr    = addr;
    hw.req_sel     = sel;
    hw.req_wdata   = wdata;
    for (long n = 0; hw.req_pending; n++) {
        if (n > 10000000)
            fail_hang("no reply to a host access");
        fw_poll();
    }
    return we ? 0 : hw.reply;
}

static int native_irq(void) { return hw.irq; }
static unsigned native_timers(void) { return hw.armed; }

static void native_fire(unsigned mask)
{
    hw.fire       = mask;
    hw.fire_watch = mask;
    hw.fire_seen  = !(hw.armed & mask);
    for (long n = 0; !hw.fire_seen; n++) {
        if (n > 10000000)
            fail_hang("a timer does not fire");
        fw_poll();
        tick();
    }
    hw.fire       = 0;
    hw.fire_watch = 0;
    native_settle();
}

static void native_settle(void)
{
    for (int quiet = 0; quiet < 4;) {
        const int busy = fw_poll();
        tick();
        quiet = (busy || hw.busy || hw.dma_busy || aud.events) ? 0 : quiet + 1;
        if (polls > (1L << 40))
            fail_hang("never idle");
    }
}

static void native_stats(char *out, size_t size)
{
    snprintf(out, size, "%ld register reads, host %ld firmware / %ld hardware accesses, card %ld reads (%ld sectors), DMA %ld ops",
             polls, host_slow, host_fast, card_reads, card_read_sectors, dma_ops);
}

static uint64_t native_delay(int timer)
{
    const fw_timer_t *t = timer ? &ide_board.timer : &ide_drives[0].timer;
    return t->armed ? t->period : 0;
}

// CD audio as ref_cd_audio pulls it, as cd_rtl.cpp takes it from the RTL:
// each sample once the firmware has followed the ones before and the ring
// has it; playing unless the output was stopped or ran past the end.
static int native_audio(int16_t *out, int frames)
{
    int playing = aud.play;

    for (int i = 0; i < frames; i++) {
        for (long n = 0; aud.events || !aud_ready(); n++) {
            if (n > 100000000)
                fail_hang("no audio sample");
            if (aud.events)
                native_settle();
            else
                tick();
        }
        uint32_t v = 0;
        if (aud.play) {
            if (aud.wp != aud.rp)
                v = aud.ring[aud.rp++ % AUD_RING];
            else
                playing = 0; // past the end
            aud.count++;
            if (aud.frame_sample++ == 0)
                aud.events |= 1;
            if (aud.frame_sample == 588)
                aud.frame_sample = 0;
        } else
            playing = 0;
        out[2 * i]     = (int16_t) (v & 0xffff);
        out[2 * i + 1] = (int16_t) (v >> 16);
    }
    native_settle();
    return playing;
}

const cd_dut_t cd_native_dut = {
    .name   = "native",
    .init   = native_init,
    .card   = native_card,
    .mount  = native_mount,
    .reset  = native_reset,
    .io     = native_io,
    .irq    = native_irq,
    .timers = native_timers,
    .fire   = native_fire,
    .settle = native_settle,
    .stats  = native_stats,
    .delay  = native_delay,
    .audio  = native_audio,
};
