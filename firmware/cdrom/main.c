/* The CD-ROM drive firmware's main loop: host accesses, timers, the data
 * buffer, the read stream, the sector cache and the BIOS's configuration
 * ports. The drive itself is 86Box's (ide.c, sff.c, scsi_cdrom.c, cdrom.c,
 * image.c); this is the glue to the hardware in rtl/storage/cdrom_drive.sv.
 *
 * Host accesses. The hardware holds each access until the firmware replies
 * (R_HOST_REPLY). Writes are replied to at once and then done; reads as
 * soon as their value is known. A dword access carries byte lanes; a run
 * of four lanes is a dword access of the port of its first lane, three a
 * word and a byte, two a word, one a byte (as the PC's bus would split
 * it); lanes no run claims read FFh. The bus master's ports and 374h-377h
 * are taken a byte at a time.
 *
 * Host accesses during a callback. A timer callback may wait for the DMA
 * engine, whose lines wait for the PC's CPU to give up its bus (to snoop its
 * cache), which the CPU does not while it waits for the drive. So while a
 * callback waits (for the DMA engine or the card), host_wait answers reads
 * of the registers that reading does not change (all but the data port)
 * from a snapshot taken as the callback began: what 86Box shows the host
 * until the callback has run. A status read lowers the interrupt then, as
 * it does in 86Box, unless the callback has raised it since. Writes are
 * acknowledged at once and done after the callback, in order, before any
 * later access; a read after such a write still sees the snapshot. A data
 * port read waits for the callback.
 *
 * Timers. 86Box's device timer (ide->timer) and board timer are deadlines
 * in R_USEC microseconds; for the test bench they also fire on the rising
 * edge of their R_BENCH fire bit. R_BENCH gets the armed timers and, in
 * bit 2, whether the firmware is busy: from picking up a host access or
 * starting a timer callback until it is back with nothing to do.
 *
 * The data buffer. 86Box allocates a buffer per command (scsi_cdrom_t's
 * buffer, calloc'ed); here it is the hardware's 64 KiB ring, position p at
 * p mod 64 KiB, which the host's PIO reads and the DMA engine use. calloc
 * is modelled by clearing what was written since the last clear.
 *
 * The read stream. READ commands only note what 86Box has read (the
 * sectors and where they go); the sectors are built in the ring from the
 * card later, as far ahead of the host as the ring allows. A timer
 * callback that hands data to the host (a DRQ block, a DMA transfer) waits
 * until its data is there, and the hardware serves PIO reads by itself
 * (R_PIO_*) only within data that is there. A card error found then is
 * reported as 86Box reports a sector it cannot read, a CIRC error.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

/* ---- The data buffer -------------------------------------------------- */

uint8_t  vb_present;
uint32_t vb_sz;
static uint32_t vb_hw; /* bytes [0, vb_hw) of the ring may be nonzero */

static void    rs_restore(void);
static uint8_t rs_stale;

void
vb_dirty(uint32_t pos, uint32_t len)
{
    if (!len)
        return;
    if ((pos >= 65536) || ((pos + len) > 65536) || ((pos + len) < pos))
        vb_hw = 65536;
    else if ((pos + len) > vb_hw)
        vb_hw = pos + len;
}

static void
ring_zero(uint32_t pos, uint32_t len)
{
    if (len > 65536)
        len = 65536;
    while (len) {
        const uint32_t p = pos & 0xffff;
        uint32_t       n = 65536 - p;
        if (n > len)
            n = len;
        if (!(p & 3) && !(n & 3)) {
            for (uint32_t i = 0; i < n; i += 4)
                BUF32(p + i) = 0;
        } else {
            for (uint32_t i = 0; i < n; i++)
                BUF[p + i] = 0;
        }
        pos += n;
        len -= n;
    }
}

/* scsi_cdrom_buf_alloc: calloc, or a realloc that grows the buffer (the
   test bench's 86Box clears what realloc adds). */
void
vb_alloc(uint32_t len)
{
    rs_restore();
    if (!vb_present) {
        vb_present = 1;
        vb_sz      = len;
        if (len >= vb_hw) {
            ring_zero(0, vb_hw);
            vb_hw = 0;
        } else
            ring_zero(0, len);
    }

    if (len > vb_sz) {
        if (vb_sz < 65536)
            ring_zero(vb_sz, MIN(len, 65536) - vb_sz);
        vb_sz = len;
    }
}

void
vb_free(void)
{
    vb_present = 0;
    rs_stale   = 0;
}

void
vb_w8(uint32_t pos, uint8_t v)
{
    BUF[pos & 0xffff] = v;
    vb_dirty(pos, 1);
}

uint8_t
vb_r8(uint32_t pos)
{
    return BUF[pos & 0xffff];
}

void
vb_zero(uint32_t pos, uint32_t len)
{
    ring_zero(pos, len);
}

void
vb_copy_in(uint32_t pos, const uint8_t *src, uint32_t len)
{
    vb_dirty(pos, len);
    while (len) {
        const uint32_t p = pos & 0xffff;
        uint32_t       n = 65536 - p;
        if (n > len)
            n = len;
        if (!(p & 3) && !((uintptr_t) src & 3)) {
            uint32_t i = 0;
            for (; i + 4 <= n; i += 4)
                BUF32(p + i) = *(const uint32_t *) (src + i);
            for (; i < n; i++)
                BUF[p + i] = src[i];
        } else {
            for (uint32_t i = 0; i < n; i++)
                BUF[p + i] = src[i];
        }
        pos += n;
        src += n;
        len -= n;
    }
}

/* ---- The sector cache ---------------------------------------------------- */
/* Two halves of 32 card sectors each, read 32 sectors at a time. */

#define HALF_SECTORS 32
static struct {
    uint8_t  valid, err;
    uint32_t first, count;
    uint32_t used;
} half[2];
static int      card_busy = -1; /* the half being read into */
static uint32_t card_use;

static void
card_poll(void)
{
    if (card_busy < 0)
        return;
    const uint32_t st = RD(R_SD_CMD);
    if (st & 1)
        return;
    half[card_busy].valid = 1;
    half[card_busy].err   = ((st >> 8) & 0xff) != 0;
    card_busy             = -1;
}

static int
card_find(uint32_t s)
{
    for (int h = 0; h < 2; h++)
        if (half[h].valid && (s >= half[h].first) && (s < half[h].first + half[h].count))
            return h;
    return -1;
}

static void
card_request(uint32_t s)
{
    if (card_busy >= 0)
        return;

    const int h = (half[0].used <= half[1].used) ? 0 : 1;
    uint32_t  n = HALF_SECTORS;
    uint32_t  m = RD(R_IMAGE);

    if ((s < m) && ((m - s) < n))
        n = m - s;
    half[h].valid = 0;
    half[h].first = s;
    half[h].count = n;
    half[h].used  = ++card_use;
    card_busy     = h;
    WR(R_SD_LBA, s);
    WR(R_SD_CMD, n | ((uint32_t) (h * HALF_SECTORS * 128) << 16));
}

/* 1 if the card's bytes [addr, addr + len) are in the cache, 0 if not (a
   read of the first missing sector is started), -1 if the card could not
   read them. */
int
card_ready(uint64_t addr, uint32_t len)
{
    const uint32_t s0 = (uint32_t) (addr >> 9), s1 = (uint32_t) ((addr + len - 1) >> 9);

    card_poll();
    for (uint32_t s = s0; s <= s1; s++) {
        const int h = card_find(s);
        if (h < 0) {
            card_request(s);
            return 0;
        }
        if (half[h].err)
            return -1;
        half[h].used = ++card_use;
    }
    return 1;
}

static const volatile uint8_t *
card_at(uint64_t addr)
{
    const uint32_t s = (uint32_t) (addr >> 9);
    const int      h = card_find(s);

    return &CACHE[h * HALF_SECTORS * 512 + (s - half[h].first) * 512 + (uint32_t) (addr & 511)];
}

static int
card_wait(uint64_t addr, uint32_t len)
{
    int r;

    while ((r = card_ready(addr, len)) == 0)
        while (card_busy >= 0) {
            card_poll();
            host_wait();
        }
    return r;
}

/* Reads card bytes, waiting for the card. 0, or -1 if the card failed. */
int
card_read(uint64_t addr, uint8_t *dst, uint32_t len)
{
    while (len) {
        uint32_t n = 512 - (uint32_t) (addr & 511);
        if (n > len)
            n = len;
        if (card_wait(addr, n) < 0) {
            memset(dst, 0, len);
            return -1;
        }
        const volatile uint8_t *c = card_at(addr);
        for (uint32_t i = 0; i < n; i++)
            dst[i] = c[i];
        addr += n;
        dst += n;
        len -= n;
    }
    return 0;
}

/* Card bytes straight into the ring. */
int
card_copy_to_ring(uint64_t addr, uint32_t vpos, uint32_t len)
{
    vb_dirty(vpos, len);
    while (len) {
        uint32_t n = 512 - (uint32_t) (addr & 511);
        if (n > len)
            n = len;
        if (card_wait(addr, n) < 0)
            return -1;
        const volatile uint8_t *c = card_at(addr);
        const uint32_t          p = vpos & 0xffff;
        if (!(p & 3) && !(addr & 3) && !(n & 3) && ((p + n) <= 65536)) {
            const volatile uint32_t *c32 = (const volatile uint32_t *) c;
            for (uint32_t i = 0; i < n; i += 4)
                BUF32(p + i) = c32[i >> 2];
        } else {
            for (uint32_t i = 0; i < n; i++)
                BUF[(vpos + i) & 0xffff] = c[i];
        }
        addr += n;
        vpos += n;
        len -= n;
    }
    return 0;
}

static void
card_flush(void)
{
    while (card_busy >= 0)
        card_poll();
    half[0].valid = half[1].valid = 0;
}

/* ---- The read stream ------------------------------------------------------ */

read_stream_t rs;

/* A stopped stream whose buffer 86Box keeps (an aborted transfer): 86Box's
   buffer holds the stream's bytes [start, vend), but the ring may not hold
   [start, 64K) of them - not built yet, or overwritten by bytes from past
   64K. rs_restore builds them again before the buffer is used again. */
static read_stream_t rs_first;
static uint32_t      rs_stale_vend;
static uint8_t       rs_restoring;

void
rs_start(uint32_t sector, int ismsf, int type, int flags, uint8_t vendor_type, int dma)
{
    memset(&rs, 0, sizeof(rs));
    rs.active      = 1;
    rs.ismsf       = ismsf;
    rs.type        = type;
    rs.flags       = flags;
    rs.vendor_type = vendor_type;
    rs.dma         = dma;
    rs.sector      = sector;
    rs.vpos        = scsi_cd.buffer_pos;
    rs.vend        = scsi_cd.buffer_pos;
    rs_first       = rs;
}

void
rs_extend(uint32_t vend)
{
    if (rs.active && (vend > rs.vend))
        rs.vend = vend;
}

void
rs_stop(void)
{
    if (rs.active && !rs.err && vb_present) {
        const uint32_t done = rs.vpos + rs.off;
        if ((done < MIN(rs.vend, 65536)) || (done > 65536)) {
            rs_stale      = 1;
            rs_stale_vend = rs.vend;
        }
    }
    rs.active = 0;
}

static uint8_t pio_on;

/* The lowest buffer position the host may still read. */
static uint32_t
rs_consumed(void)
{
    if (rs.dma)
        return (rs.vend >= scsi_cd.block_len) ? (rs.vend - scsi_cd.block_len) : 0;
    return pio_on ? RD(R_PIO_POS) : ide_tf.pos;
}

/* Puts sectors in the ring up to end (or as far as the ring allows).
   Returns 1 when done, 0 when waiting for the card (with block, it waits),
   -1 when the card failed. */
static int
rs_pump(uint32_t end, int block)
{
    if (!rs.active)
        return 1;
    if (rs.err)
        return -1;

    const uint32_t limit = rs_restoring ? 65536 : (rs_consumed() + 65536);
    if (end > rs.vend)
        end = rs.vend;
    if (end > limit)
        end = limit;

    while (rs.vpos + rs.off < end) {
        if (!rs.left) {
            int      len;
            uint32_t more;
            if (cdrom_readsector_raw(rs.sector, rs.ismsf, rs.type, rs.flags, &len, rs.vendor_type, &rs.how,
                                     &more, 0) <= 0) {
                /* Cannot happen: 86Box read it. */
                rs.active = 0;
                return 1;
            }
            rs.len  = len;
            rs.left = more + 1;
        }

        const uint32_t lba = cdrom_msf_to_lba(rs.sector, rs.ismsf, rs.type, rs.vendor_type);
        sector_info_t  si;
        int            r = 1;

        if (image_sector_info(lba, &si)) {
            while ((r = image_sector_ready(lba, &si, (rs.how.flags & 0x700) || (rs.how.mode_id == 1))) == 0) {
                if (!block)
                    return 0;
                while (card_busy >= 0)
                    card_poll();
            }
        }
        if (r < 0) {
            rs.err = 1;
            return -1;
        }

        uint32_t to = rs.len;
        if (rs.vpos + to > limit)
            to = limit - rs.vpos;
        if (cdrom_fill_sector(lba, &rs.how, rs.len, rs.vpos, rs.off, to) < 0) {
            rs.err = 1;
            return -1;
        }
        if (to < rs.len) {
            rs.off = to;
            break;
        }
        rs.off = 0;
        rs.vpos += rs.len;
        rs.sector++;
        rs.left--;
    }

    return 1;
}

/* Waits until the ring holds the stream's bytes up to end: 0, or -1 if the
   card failed. */
int
rs_need(uint32_t end)
{
    return (rs_pump(end, 1) < 0) ? -1 : 0;
}

/* What the host can take now or at the next device callback: the DRQ
   block (PIO), or the sector the bus master moves next (DMA). */
static uint32_t
rs_required(void)
{
    if (!rs.active)
        return 0;
    if (scsi_cd.packet_status == PHASE_DATA_IN) {
        const uint32_t pos = pio_on ? RD(R_PIO_POS) : ide_tf.pos;
        const uint32_t rp  = pio_on ? RD(R_PIO_RPOS) : (uint32_t) scsi_cd.request_pos;
        uint32_t       end = pos + ((scsi_cd.max_transfer_len > rp) ? (scsi_cd.max_transfer_len - rp) : 0);
        if (end > scsi_cd.packet_len)
            end = scsi_cd.packet_len;
        return end;
    }
    if (scsi_cd.packet_status == PHASE_DATA_IN_DMA)
        return rs.vend;
    return 0;
}

static int
rs_done_to(uint32_t end)
{
    if (!rs.active)
        return 1;
    if (end > rs.vend)
        end = rs.vend;
    return (rs.vpos + rs.off) >= end;
}

/* A card error where the host needs the data: 86Box's CIRC error. */
static void
rs_fail(void)
{
    vb_free();
    rs_stop();
    scsi_cdrom_circ_error();
}

/* Before the disc changes: the sectors 86Box has read are in its buffer
   already, so they are built from this disc now (as far as the ring
   allows). */
static void
rs_restore(void)
{
    if (!rs_stale)
        return;
    rs_stale = 0;

    const read_stream_t keep = rs;
    rs                       = rs_first;
    rs.active                = 1;
    rs.vend                  = MIN(rs_stale_vend, 65536);
    rs_restoring             = 1;
    (void) rs_pump(rs.vend, 1);
    rs_restoring = 0;
    rs           = keep;
}

static void
rs_before_media_change(void)
{
    rs_restore();
    if (rs.active && !rs.err)
        (void) rs_pump(rs.vend, 1);
}

/* ---- The hardware PIO path -------------------------------------------------- */

static void
pio_sync_in(void)
{
    if (pio_on) {
        WR(R_PIO_CTRL, 0);
        pio_on              = 0;
        ide_tf.pos          = RD(R_PIO_POS);
        scsi_cd.request_pos = RD(R_PIO_RPOS);
    }
}

static void
pio_sync_out(void)
{
    if (pio_on || !ide_pio_fast_ok())
        return;
    if (rs.active && !rs_done_to(rs_required()))
        return;
    WR(R_PIO_POS, ide_tf.pos);
    WR(R_PIO_RPOS, scsi_cd.request_pos);
    WR(R_PIO_MAX, scsi_cd.max_transfer_len);
    WR(R_PIO_LEN, scsi_cd.packet_len);
    WR(R_PIO_CTRL, 1);
    pio_on = 1;
}

/* ---- Timers ------------------------------------------------------------- */

static uint8_t fire_pending, fire_prev, bench_last = 0xff;

void
timer_on(fw_timer_t *t, uint64_t ns)
{
    uint32_t rem;
    uint32_t us = (uint32_t) u64_divmod(ns, 1000, &rem);

    if (rem || !us)
        us++;
    t->armed    = 1;
    t->period   = ns;
    t->deadline = RD(R_USEC) + us;
}

void
timer_stop(fw_timer_t *t)
{
    t->armed = 0;
}

static uint8_t
timers_armed(void)
{
    return (ide_drives[0].timer.armed ? 1 : 0) | (ide_board.timer.armed ? 2 : 0);
}

static void
bench(uint8_t armed, int busy)
{
    const uint8_t v = armed | (busy ? 4 : 0);
    if (v != bench_last) {
        WR(R_BENCH, v);
        bench_last = v;
    }
}

static int
timer_due(const fw_timer_t *t, uint32_t now)
{
    return t->armed && ((int32_t) (now - t->deadline) >= 0);
}

/* ---- Audio ---------------------------------------------------------------- */
/* 75 sectors a second while playing: one cdrom_audio_callback of 1176
   samples (a sector) every 13333 1/3 microseconds. */

static uint32_t audio_last, audio_acc;

void
audio_started(void)
{
    audio_last = RD(R_USEC);
    audio_acc  = 0;
}

static int
audio_step(void)
{
    if (cdrom.cd_status != CD_STATUS_PLAYING)
        return 0;

    const uint32_t now = RD(R_USEC);
    audio_acc += (now - audio_last) * 3;
    audio_last = now;
    if (audio_acc < 40000)
        return 0;
    audio_acc -= 40000;
    if (audio_acc > 400000)
        audio_acc = 0; /* far behind: do not catch up */
#if HAL_AUDIO_SAMPLES
    static int16_t out[1176];
    (void) cdrom_audio_callback(out, 1176);
#else
    (void) cdrom_audio_callback(NULL, 1176);
#endif
    return 1;
}

/* ---- The configuration ports (560h-567h) --------------------------------- */

#define CFG_BEGIN  1
#define CFG_TRACK  2
#define CFG_INSERT 3
#define CFG_SUB    4

static uint8_t cfg_cmd, cfg_idx;

static uint32_t
cfg_read(int addr)
{
    return addr ? (uint32_t) pend_num : 0x31304443; /* "CD01" */
}

static void
cfg_write(int addr, uint32_t val)
{
    if (!addr) {
        cfg_cmd = val;
        cfg_idx = 0;
        if (val == CFG_BEGIN) {
            rs_before_media_change();
            cdrom_eject();
            pend_num = 0;
            pend_sub = 0;
            card_flush();
            cfg_cmd = 0;
        }
        return;
    }

    switch (cfg_cmd) {
        case CFG_TRACK:
            if (pend_num < MAX_TRACKS) {
                pend_tracks[pend_num].d[cfg_idx++] = val;
                if (cfg_idx == 7) {
                    pend_num++;
                    cfg_cmd = 0;
                }
            }
            break;
        case CFG_SUB:
            pend_sub = val;
            cfg_cmd  = 0;
            break;
        case CFG_INSERT:
            pend_leadout = val;
            cfg_cmd      = 0;
            rs_before_media_change();
            card_flush();
            cdrom_insert_media();
            break;
        default:
            break;
    }
}

/* ---- Host accesses -------------------------------------------------------- */

/* A run of lanes as the PC's accesses. */
static uint32_t
io_read(int region, int addr, unsigned sel)
{
    uint32_t v = 0xffffffff;

    if (region == 3)
        return cfg_read(addr);

    for (int l = 0; l < 4;) {
        if (!(sel & (1u << l))) {
            l++;
            continue;
        }
        int c = 0;
        while ((l + c < 4) && (sel & (1u << (l + c))))
            c++;

        if (region == 0) {
            const uint16_t port = 0x170 + addr * 4 + l;
            if (c == 4) {
                v = ide_readl(port);
            } else {
                const uint32_t m = (c == 1) ? 0xff : 0xffff;
                uint32_t       x = (c == 1) ? ide_readb(port) : ide_readw(port);
                v                = (v & ~(m << (8 * l))) | ((x & m) << (8 * l));
                if (c == 3) {
                    x = ide_readb(port + 2);
                    v = (v & ~(0xffu << (8 * (l + 2)))) | ((x & 0xff) << (8 * (l + 2)));
                }
            }
        } else {
            for (int k = l; k < l + c; k++) {
                uint8_t x = 0xff;
                if (region == 1) {
                    if (addr && (k == 2))
                        x = ide_read_alt_status(0x376);
                } else
                    x = sff_bus_master_read(addr * 4 + k);
                v = (v & ~(0xffu << (8 * k))) | ((uint32_t) x << (8 * k));
            }
        }
        l += c;
    }

    return v;
}

static void
io_write(int region, int addr, unsigned sel, uint32_t val)
{
    if (region == 3) {
        cfg_write(addr, val);
        return;
    }

    for (int l = 0; l < 4;) {
        if (!(sel & (1u << l))) {
            l++;
            continue;
        }
        int c = 0;
        while ((l + c < 4) && (sel & (1u << (l + c))))
            c++;

        if (region == 0) {
            const uint16_t port = 0x170 + addr * 4 + l;
            if (c == 4)
                ide_writel(port, val);
            else if (c == 1)
                ide_writeb(port, val >> (8 * l));
            else {
                ide_writew(port, val >> (8 * l));
                if (c == 3)
                    ide_writeb(port + 2, val >> (8 * (l + 2)));
            }
        } else {
            for (int k = l; k < l + c; k++) {
                const uint8_t x = val >> (8 * k);
                if (region == 1) {
                    if (addr && (k == 2))
                        ide_write_devctl(0x376, x);
                } else
                    sff_bus_master_write(addr * 4 + k, x);
            }
        }
        l += c;
    }
}

/* ---- Host accesses during a callback ------------------------------------- */

#define WQ_SIZE 8

static uint8_t  snap_on;     /* in a timer callback */
static uint8_t  snap_tf[8];  /* 170h-177h ([7] the status, [0] unused) */
static uint8_t  snap_alt;    /* 376h */
static uint8_t  snap_bm[8];  /* BMIBA+8 to +Fh */
static uint32_t snap_raises; /* ide_irq_raises then */
static struct {
    uint32_t req, val;
} wq[WQ_SIZE];               /* writes taken during the callback */
static uint8_t wq_head, wq_n;

static void
snap_take(void)
{
    for (int p = 1; p < 7; p++)
        snap_tf[p] = ide_readb(0x170 + p);
    snap_alt = snap_tf[7] = ide_read_alt_status(0x376);
    for (int k = 0; k < 8; k++)
        snap_bm[k] = sff_bus_master_read(k);
    snap_raises = ide_irq_raises;
    snap_on     = 1;
}

void
host_wait(void)
{
    if (!snap_on)
        return;
    const uint32_t req = RD(R_HOST_REQ);
    if (!(req & 0x80000000u))
        return;

    const int      we     = (req >> 30) & 1;
    const int      region = (req >> 28) & 3;
    const int      addr   = (req >> 27) & 1;
    const unsigned sel    = (req >> 16) & 0xf;

    if (we) {
        if (wq_n == WQ_SIZE)
            return;
        const int i  = (wq_head + wq_n++) % WQ_SIZE;
        wq[i].req    = req;
        wq[i].val    = RD(R_HOST_WDATA);
        WR(R_HOST_REPLY, 0);
        return;
    }

    uint32_t v      = 0xffffffff;
    int      status = 0;
    if (region == 3)
        v = cfg_read(addr);
    else {
        if ((region == 0) && !addr && (sel & 1))
            return; /* the data port */
        for (int l = 0; l < 4; l++) {
            if (!(sel & (1u << l)))
                continue;
            uint8_t x = 0xff;
            if (region == 0) {
                x = snap_tf[addr * 4 + l];
                status |= addr && (l == 3);
            } else if (region == 1) {
                if (addr && (l == 2))
                    x = snap_alt;
            } else
                x = snap_bm[addr * 4 + l];
            v = (v & ~(0xffu << (8 * l))) | ((uint32_t) x << (8 * l));
        }
    }
    if (status && (ide_irq_raises == snap_raises)) {
        ide_irq_lower_selected();
        WR(R_IRQ, ide_irq_line());
    }
    WR(R_HOST_REPLY, v);
}

/* After anything that may have changed the drive. */
static void
after_event(void)
{
    if (rs.active && rs.err && rs_required()) {
        if ((scsi_cd.packet_status == PHASE_DATA_IN) || (scsi_cd.packet_status == PHASE_DATA_IN_DMA))
            rs_fail();
    }
    pio_sync_out();
    WR(R_IRQ, ide_irq_line());
}

/* A host access; posted: a write host_wait has already acknowledged, with
   its data. */
static void
host_access(uint32_t req, int posted, uint32_t val)
{
    const int      we     = (req >> 30) & 1;
    const int      region = (req >> 28) & 3;
    const int      addr   = (req >> 27) & 1;
    const unsigned sel    = (req >> 16) & 0xf;

    bench(timers_armed(), 1);
    pio_sync_in();

    if (we) {
        if (!posted) {
            val = RD(R_HOST_WDATA);
            WR(R_HOST_REPLY, 0);
        }
        io_write(region, addr, sel, val);
    } else
        WR(R_HOST_REPLY, io_read(region, addr, sel));

    after_event();
}

/* ---- The loop ------------------------------------------------------------- */

static void
device_callback(void)
{
    bench(timers_armed() & ~1, 1);
    pio_sync_in();
    snap_take();
    ide_drives[0].timer.armed = 0;
    if (rs.active && rs.err &&
        ((scsi_cd.packet_status == PHASE_DATA_IN) || (scsi_cd.packet_status == PHASE_DATA_IN_DMA)))
        rs_fail();
    else
        ide_callback(&ide_drives[0]);
    snap_on = 0;
    after_event();
}

static void
board_callback(void)
{
    bench(timers_armed() & ~2, 1);
    pio_sync_in();
    snap_take();
    ide_board.timer.armed = 0;
    ide_board_callback();
    snap_on = 0;
    after_event();
}

/* One pass: a host access, then a timer, audio, or work on the read
   stream. The host does not get the pass to itself: a driver polling the
   drive would otherwise starve the card and the callbacks. Returns 0 when
   there was nothing to do. */
int
fw_poll(void)
{
    int did = 0;

    if (wq_n) {
        const int i = wq_head;
        wq_head     = (wq_head + 1) % WQ_SIZE;
        wq_n--;
        host_access(wq[i].req, 1, wq[i].val);
        did = 1;
    } else {
        const uint32_t req = RD(R_HOST_REQ);
        if (req & 0x80000000u) {
            host_access(req, 0, 0);
            did = 1;
        }
    }

    card_poll();

    /* Timers: due, or fired by the test bench. */
    const uint32_t now  = RD(R_USEC);
    const uint8_t  fire = RD(R_BENCH) & 3;
    fire_pending |= fire & ~fire_prev;
    fire_prev = fire;
    if (timer_due(&ide_drives[0].timer, now))
        fire_pending |= 1;
    if (timer_due(&ide_board.timer, now))
        fire_pending |= 2;
    fire_pending &= timers_armed();

    if (fire_pending & 2) {
        fire_pending &= ~2;
        board_callback();
        return 1;
    }

    if (fire_pending & 1) {
        /* The callback hands data to the host: wait until it is there. */
        const uint32_t need = rs_required();
        const int      r    = rs_pump(need, 0);
        if ((r != 0) && ((r < 0) || rs_done_to(need))) {
            fire_pending &= ~1;
            device_callback();
            return 1;
        }
        bench(timers_armed(), 1);
        return 1;
    }

    if (audio_step()) {
        bench(timers_armed(), 1);
        return 1;
    }

    /* Work ahead on the read stream. */
    if (rs.active && !rs.err) {
        const uint32_t before = rs.vpos + rs.off;
        const int      r      = rs_pump(rs.vend, 0);
        if ((r == 0) || ((rs.vpos + rs.off) != before)) {
            if (!pio_on) {
                pio_sync_out();
            }
            bench(timers_armed(), 1);
            return 1;
        }
    }

    if (did)
        return 1;
    bench(timers_armed(), 0);
    return 0;
}

/* Power-on: 86Box's hard reset with an empty drive. */
void
fw_init(void)
{
    WR(R_PIO_CTRL, 0);
    WR(R_IRQ, 0);
    WR(R_MOUNT, 1);
    pio_on       = 0;
    fire_pending = 0;
    fire_prev    = 0;
    bench_last   = 0xff;
    card_busy    = -1;
    snap_on      = 0;
    wq_n         = 0;
    wq_head      = 0;
    half[0].valid = half[1].valid = 0;
    vb_present = 0;
    vb_hw      = 65536;
    memset(&rs, 0, sizeof(rs));
    cfg_cmd = cfg_idx = 0;
    pend_num          = 0;

    cdrom_init();
    sff_init();
    ide_init();

    after_event();
    bench(timers_armed(), 0);
}

#ifdef CD_NATIVE
/* The test bench pulls CD audio as 86Box's sound thread does (ref_cd_audio
   in rtl/storage/sim/cd_86box.c). */
int
fw_audio_pull(int16_t *out, int frames)
{
    int playing = 1;

    while (frames > 0) {
        const int n = (frames > 1176) ? 1176 : frames;

        if ((cdrom.cd_status != CD_STATUS_PLAYING) || !cdrom_audio_callback(out, n * 2)) {
            if (cdrom.cd_status != CD_STATUS_PLAYING)
                memset(out, 0, (size_t) n * 4);
            playing = 0;
        }
        out += n * 2;
        frames -= n;
    }
    return playing;
}
#else
int
main(void)
{
    fw_init();
    for (;;)
        (void) fw_poll();
}
#endif
