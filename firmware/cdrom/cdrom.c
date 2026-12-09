/* The CD-ROM drive: src/cdrom/cdrom.c of 86Box v6.0 (commit
 * 4fef696a4eead1d55a28d6ac0e5bd2864e5454da), by Miran Grca, Fred N. van
 * Kempen, RichardG, Cacodemon345 and the other 86Box authors, for drive
 * type 0 ("86cd", 8x) on ATAPI with an image.
 *
 * Pruned: the vendor-specific variants (NEC BCD, Chinon, Sony, Pioneer,
 * Toshiba, Matsushita, Mitsumi), DVD media, host drives, multi-session
 * images and 128/256/512-byte logical blocks (which ATAPI's MODE SELECT
 * cannot set).
 *
 * Sector reads are split in two. cdrom_readsector_raw decides, as 86Box
 * does, whether a sector can be read and how long it is, with all of its
 * effects on the drive's state; the bytes themselves are put in the data
 * buffer later by cdrom_fill_sector, before the host or the bus master
 * takes them (see the read stream in main.c). raw_buffer[] is modelled as
 * which sector each of the two buffers holds.
 *
 * Audio: cdrom_audio_callback is 86Box's, pulled 588 frames (one sector) at
 * a time, 75 times a second. Its sample FIFO is kept only when the build
 * outputs samples (HAL_AUDIO_SAMPLES); otherwise only its length is.
 * De-emphasis of pre-emphasized tracks is not done.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

#define MIN_SEEK 2000
#define MAX_SEEK 333333

cdrom_t cdrom;
int     img_has_audio;

/* raw_buffer[2]: the sector each holds (-1: zeros), and cur_buf. */
static int32_t rb_lba[2] = { -1, -1 };
static int     cur_buf;

#if HAL_AUDIO_SAMPLES
static int16_t cd_buffer[4096]; /* pulls are at most 2352 samples */
#endif

static const uint8_t status_codes[32] = { 0x13, 0x15, 0x15, 0x15, 0x12, 0x11, 0x13, 0x13,
                                          0x12, 0x15, 0x15, 0x15, 0x15, 0x15, 0x15, 0x15,
                                          /* status_codes[1][] (Chinon), read past the
                                             end of status_codes[0][] */
                                          0x00, 0x00, 0x00, 0x00, 0x15, 0x11, 0x00, 0x00,
                                          0x15, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
static const uint8_t cdrom_mode_masks[14] = { 0x0f, 0x00, 0x01, 0x02, 0x04, 0x08, 0x00, 0x00,
                                              0x05, 0x05, 0x04, 0x04, 0x0c, 0x0c };

static uint32_t
cdrom_get_short_seek(void)
{
    switch (cdrom.cur_speed) {
        case 1: return 240;
        case 2: return 160;
        case 3: return 150;
        default: return 112; /* 4x-11x (the drive is 8x) */
    }
}

static uint32_t
cdrom_get_long_seek(void)
{
    switch (cdrom.cur_speed) {
        case 1: return 1446;
        case 2: return 1000;
        case 3: return 900;
        default: return 675;
    }
}

/* cdrom_seek_time, in nanoseconds. */
uint64_t
cdrom_seek_time(void)
{
    uint32_t diff = cdrom.seek_diff;
    uint32_t rem;

    if (diff < MIN_SEEK)
        return 0;
    if (diff > MAX_SEEK)
        diff = MAX_SEEK;

    diff -= MIN_SEEK;

    return US(cdrom_get_short_seek()) +
           u64_divmod((uint64_t) cdrom_get_long_seek() * 1000 * diff, MAX_SEEK - MIN_SEEK, &rem);
}

void
cdrom_stop(void)
{
    if (cdrom.cd_status > CD_STATUS_DVD)
        cdrom.cd_status = CD_STATUS_STOPPED;
}

void
cdrom_seek(uint32_t pos, uint8_t vendor_type)
{
    (void) vendor_type; /* 0: use_cdb_9 is off */

    cdrom_stop();

    cdrom.seek_pos      = pos;
    cdrom.cached_sector = -1;
}

/* read_data(lba, 0): on a miss, image_read_sector into the other buffer.
   It fails (zeros) for a sector in no track; the drive does not check the
   EDC/ECC of raw sectors (86Box does, with check set). */
static int
read_data(uint32_t lba)
{
    int ret = 1;

    if ((uint32_t) cdrom.cached_sector != lba) {
        int t, i;

        cdrom.cached_sector = lba;

        image_get_track_and_index(lba, &t, &i);
        ret = (t >= 0);

        if (ret > 0)
            rb_lba[cur_buf ^ 1] = lba;
        else {
            rb_lba[cur_buf ^ 1] = -1;
            cdrom.cached_sector = -1;
        }

        cur_buf ^= 1;
    }

    return ret;
}

static uint8_t rawbuf[RAW_SECTOR_SIZE + 96 + 8];

/* raw_buffer[cur_buf]: the sector and its subchannel. Returns 0, or -1 if
   the card failed. */
static int
raw_buffer_get(int ecc)
{
    sector_info_t si;
    const int32_t lba = rb_lba[cur_buf];

    memset(rawbuf, 0, sizeof(rawbuf));
    if ((lba == -1) || !image_sector_info(lba, &si))
        return 0;
    image_sector_subch(lba, &si, rawbuf + RAW_SECTOR_SIZE);
    return image_sector_data(lba, &si, rawbuf, ecc);
}

static void
cdrom_get_subchannel(uint32_t lba, subchannel_t *subc)
{
    uint8_t q[16] = { 0 };

    if (lba != (uint32_t) cdrom.cached_sector)
        cdrom.cached_sector = -1;

    (void) read_data(lba);

    if (rb_lba[cur_buf] != -1) {
        sector_info_t si;
        uint8_t       sub[96];
        if (image_sector_info(rb_lba[cur_buf], &si)) {
            image_sector_subch(rb_lba[cur_buf], &si, sub);
            for (int i = 0; i < 12; i++)
                for (int j = 0; j < 8; j++)
                    q[i] |= ((sub[(i << 3) + j] >> 6) & 0x01) << (7 - j);
        }
    }

    /* Cooked. */
    q[0] = (q[0] >> 4) | ((q[0] & 0xf) << 4);
    for (int i = 1; i < 10; i++)
        q[i] = bcd2bin(q[i]);

    subc->attr  = q[0];
    subc->track = q[1];
    subc->index = q[2];
    subc->rel_m = q[3];
    subc->rel_s = q[4];
    subc->rel_f = q[5];
    subc->abs_m = q[7];
    subc->abs_s = q[8];
    subc->abs_f = q[9];
}

/* ---- TOC ----------------------------------------------------------------- */

static void
bw(uint32_t b, int i, uint8_t v)
{
    vb_w8(b + i, v);
}

static void
read_toc_identify_sessions(uint32_t b)
{
    /* All tracks are in session 1. */
    bw(b, 2, img_tracks_num ? 1 : 0xff);
    bw(b, 3, img_tracks_num ? 1 : 0x00);
}

static int
read_toc_normal(uint32_t b, unsigned char start_track, const int msf)
{
    int     len = 4;
    int     t   = -1;
    int     j   = 0;
    int     num = img_tracks_num;
    uint8_t sorted[MAX_TRACKS + 3];

    if (num > 0) {
        for (int i = 0; i < num; i++) {
            if ((img_tracks[i].point >= 0x01) && (img_tracks[i].point <= 0x63)) {
                sorted[j] = i;
                if ((t == -1) && (img_tracks[i].point >= start_track))
                    t = j;
                j++;
            }
        }

        bw(b, 2, img_tracks[sorted[0]].point);
        bw(b, 3, img_tracks[sorted[j - 1]].point);

        for (int i = (num - 1); i >= 0; i--) {
            if (img_tracks[i].point == 0xa2) {
                sorted[j] = i;
                if ((t == -1) && (0xaa >= start_track))
                    t = j;
                j++;
                break;
            }
        }

        if (t != -1)
            for (int i = t; i < j; i++) {
                uint8_t r[11];
                image_raw_track(sorted[i], r);
                if (r[3] == 0xa2)
                    r[3] = 0xaa;

                bw(b, len++, 0);    /* Reserved */
                bw(b, len++, r[1]); /* ADR/CTL */
                bw(b, len++, r[3]); /* Track number */
                bw(b, len++, 0);    /* Reserved */

                if (msf) {
                    bw(b, len++, 0);
                    bw(b, len++, r[8]);
                    bw(b, len++, r[9]);
                    bw(b, len++, r[10]);
                } else {
                    const uint32_t temp = MSFtoLBA(r[8], r[9], r[10]) - 150;

                    bw(b, len++, temp >> 24);
                    bw(b, len++, temp >> 16);
                    bw(b, len++, temp >> 8);
                    bw(b, len++, temp);
                }
            }
    } else {
        bw(b, 2, 0);
        bw(b, 3, 0);
    }

    return len;
}

static int
read_toc_session(uint32_t b, const int msf)
{
    int len = 4;
    int num = img_tracks_num;

    read_toc_identify_sessions(b);

    if (num != 0) {
        for (int i = 0; i < num; i++) {
            if ((img_tracks[i].point >= 0x01) && (img_tracks[i].point <= 0x63)) {
                uint8_t r[11];
                image_raw_track(i, r);
                bw(b, len++, 0x00);
                bw(b, len++, r[1]);
                bw(b, len++, r[3]);
                bw(b, len++, 0x00);

                if (msf) {
                    bw(b, len++, 0x00);
                    bw(b, len++, r[8]);
                    bw(b, len++, r[9]);
                    bw(b, len++, r[10]);
                } else {
                    const uint32_t temp = MSFtoLBA(r[8], r[9], r[10]) - 150;

                    bw(b, len++, temp >> 24);
                    bw(b, len++, temp >> 16);
                    bw(b, len++, temp >> 8);
                    bw(b, len++, temp);
                }
                break;
            }
        }
    }

    if (len == 4)
        vb_zero(b + (len += 8), 8);

    return len;
}

static int
read_toc_raw(uint32_t b, const unsigned char start_track)
{
    int len = 4;
    int num = img_tracks_num;

    read_toc_identify_sessions(b);

    if (num != 0)
        for (int i = 0; i < num; i++)
            if (1 >= start_track) {
                uint8_t r[11];
                image_raw_track(i, r);
                for (int k = 0; k < 11; k++)
                    bw(b, len + k, r[k]);
                len += 11;
            }

    return len;
}

int
cdrom_read_toc(uint32_t b, int type, uint8_t start_track, int msf, int max_len)
{
    int len;

    switch (type) {
        case 0:
            len = read_toc_normal(b, start_track, msf);
            break;
        case 1:
            len = read_toc_session(b, msf);
            break;
        case 2:
            len = read_toc_raw(b, start_track);
            break;
        default:
            return 0;
    }

    len = MIN(len, max_len);

    bw(b, 0, (uint8_t) (((len - 2) >> 8) & 0xff));
    bw(b, 1, (uint8_t) ((len - 2) & 0xff));

    return len;
}

/* ---- Sector reading ------------------------------------------------------ */

static int
track_type_is_valid(const int type, const int flags, const int audio, const int mode2)
{
    if (!(flags & 0x70) && (flags & 0xf8)) /* 0x08/0x80/0x88 are illegal modes */
        return 0;

    if ((type != 1) && !audio) {
        if ((flags & 0x06) == 0x06)
            return 0;

        if (((flags & 0x700) == 0x300) || ((flags & 0x700) > 0x400))
            return 0;

        if ((flags & 0x18) == 0x08) /* EDC/ECC without user data is an illegal mode */
            return 0;

        if (((flags & 0xf0) == 0x90) || ((flags & 0xf0) == 0xc0))
            return 0;

        if (((type > 3) && (type != 8)) || (mode2 && (mode2 & 0x03))) {
            if ((flags & 0xf0) == 0x30)
                return 0;
            if (((flags & 0xf0) == 0xb0) || ((flags & 0xf0) == 0xd0))
                return 0;
        }
    }

    return 1;
}

uint32_t
cdrom_msf_to_lba(const int sector, const int ismsf, int cdrom_sector_type, const uint8_t vendor_type)
{
    int      pos = sector;
    uint32_t lba;

    (void) cdrom_sector_type; /* the divisor is always 1 here */

    if (ismsf) {
        const int m = (pos >> 16) & 0xff;
        const int s = (pos >> 8) & 0xff;
        const int f = pos & 0xff;

        lba = MSFtoLBA(m, s, f) - 150;
    } else {
        switch (vendor_type) {
            case 0x00:
                lba = pos;
                break;
            default:
                lba = 0;
                break;
        }
    }

    return lba;
}

int
cdrom_is_track_audio(int sector, int ismsf, int type, uint8_t vendor_type)
{
    uint32_t lba = cdrom_msf_to_lba(sector, ismsf, type, vendor_type);

    return image_get_track_type(lba) & CD_TRACK_AUDIO;
}

/* Bytes process_c2_and_subch adds. */
static int
c2_subch_len(int flags)
{
    int n = 0;

    if (((flags & 0x700) == 0x100) || ((flags & 0x700) == 0x400))
        n += 96;
    else if ((flags & 0x700) == 0x200)
        n += 16;
    if ((flags & 0x06) == 0x02)
        n += 294;
    else if ((flags & 0x06) == 0x04)
        n += 296;
    return n;
}

/* cdrom_sector_size of the process_mode* function. */
static int
process_len(int mode_id, int flags)
{
    int n = 0;

    if (flags & 0x80)
        n += 12;
    if (flags & 0x20)
        n += 4;
    switch (mode_id) {
        case 0:
            if ((flags & 0x40) && !(flags & 0x10))
                n += 8;
            if (flags & 0x10)
                n += 2048;
            if (flags & 0x08)
                n += 288;
            break;
        case 1:
            if (flags & 0x40)
                n += 8;
            if (flags & 0x10)
                n += 2336;
            break;
        case 2:
            if (flags & 0x40)
                n += 8;
            if (flags & 0x10)
                n += 2048;
            if (flags & 0x08)
                n += 280;
            break;
        default:
            if (flags & 0x40)
                n += 8;
            if (flags & 0x10)
                n += 2328;
            break;
    }
    return n;
}

/* cdrom_readsector_raw without the copying (see cdrom_fill_sector):
   returns 1 and the length when the sector can be read, and how in *how;
   0 for an illegal mode. *more is how many of the following sectors
   (sector + 1, ...) read the same way: the same track index, and for MSF
   addresses the same 256 frames of the packed address. With effects, the
   drive's state changes as 86Box's read does (the raw buffers, the cached
   sector, mode2, cdrom_sector_size); without, nothing changes. */
int
cdrom_readsector_raw(int sector, int ismsf, int cdrom_sector_type, int cdrom_sector_flags,
                     int *len, uint8_t vendor_type, rs_how_t *how, uint32_t *more, int effects)
{
    int       ret      = 0;
    const int old_type = cdrom_sector_type;

    *more = 0;

    if ((cdrom_sector_type & 0x0f) >= 0x08)
        cdrom_sector_type &= 0x0f;

    if ((cdrom.cd_status != CD_STATUS_EMPTY) && (cdrom.cd_status != CD_STATUS_DVD_REJECTED)) {
        int       audio;
        uint32_t  lba   = cdrom_msf_to_lba(sector, ismsf, old_type, vendor_type);
        int       mode2 = 0;
        int       mode_id = 0;
        int       size  = 0;

        *len = 0;

        audio = image_get_track_type(lba);

        const int dm = audio & CD_TRACK_MODE_MASK;
        audio &= CD_TRACK_AUDIO;

        if (dm != CD_TRACK_NORMAL)
            mode2 = 1;

        if (effects)
            cdrom.mode2 = mode2;

        if ((cdrom_sector_flags & 0xf8) == 0x08) {
            /* 0x08 is an illegal mode */
        } else if ((cdrom_sector_type > 5) && (cdrom_sector_type < 8)) {
            return 0;
        } else {
            if ((cdrom_sector_type > 1) && audio && (cdrom.cd_status & CD_STATUS_HAS_AUDIO)) {
                /* Attempting to read a data sector from an audio track */
            } else if ((cdrom_sector_type == 1) &&
                       (!audio || !(cdrom.cd_status & CD_STATUS_HAS_AUDIO))) {
                /* Attempting to read an audio sector from a data track */
            } else if (audio) {
                if (!track_type_is_valid(cdrom_sector_type, cdrom_sector_flags, 1, 0x00))
                    ret = 0;
                else {
                    /* read_audio */
                    if (effects)
                        ret = read_data(lba);
                    else {
                        int t, i;
                        image_get_track_and_index(lba, &t, &i);
                        ret = (t >= 0);
                    }
                    size = 2352;
                }
            } else {
                sector_info_t si;

                if (effects)
                    ret = read_data(lba);
                else
                    ret = image_sector_info(lba, &si);

                if (ret > 0) {
                    int form = 0;

                    (void) image_sector_info(lba, &si);

                    if ((si.hmode == 0x00) || (si.hmode > 0x02))
                        ret = 0;
                    else if (mode2) {
                        if (si.hmode == 0x01)
                            mode2 = 0;
                        else if (si.hsub0 != si.hsub1)
                            ret = 0;
                        else
                            form = ((si.hsub0 & 0x20) >> 5) + 1;
                    } else if (si.hmode == 0x02)
                        mode2 = 1;

                    if (ret > 0) {
                        mode_id = mode2 + form;

                        if (!track_type_is_valid(cdrom_sector_type, cdrom_sector_flags, 0,
                                                 (mode2 << 2) + form))
                            ret = 0;
                        else if (cdrom_mode_masks[cdrom_sector_type] & (1 << mode_id))
                            size = process_len(mode_id, cdrom_sector_flags);
                        else
                            ret = 0;
                    }
                }
            }

            if (ret > 0) {
                size += c2_subch_len(cdrom_sector_flags);
                if (effects)
                    cdrom.cdrom_sector_size = size;
                *len = size;

                how->audio   = audio;
                how->mode_id = mode_id;
                how->flags   = cdrom_sector_flags;

                uint32_t r = image_region_len(lba);
                if (ismsf && (r > (uint32_t) (256 - (sector & 0xff))))
                    r = 256 - (sector & 0xff);
                *more = r - 1;
            }
        }
    }

    return ret;
}

/* n more sectors after a successful cdrom_readsector_raw, which read the
   same way (consecutive LBAs). */
void
cdrom_readsector_more(uint32_t first_lba, uint32_t n)
{
    /* Each is a read_data of a sector other than the cached one. */
    if (n == 0)
        return;
    if (n == 1) {
        rb_lba[cur_buf ^ 1] = first_lba;
        cur_buf ^= 1;
    } else {
        cur_buf ^= (n & 1);
        rb_lba[cur_buf]     = first_lba + n - 1;
        rb_lba[cur_buf ^ 1] = first_lba + n - 2;
    }
    cdrom.cached_sector = first_lba + n - 1;
}

static void
cdrom_deinterleave_subch(uint8_t *d, const uint8_t *s)
{
    for (int i = 0; i < 8 * 12; i++) {
        int dmask = 0x80;
        int smask = 1 << (7 - (i / 12));

        (*d) = 0;

        for (int j = 0; j < 8; j++) {
            (*d) |= (s[(i % 12) * 8 + j] & smask) ? dmask : 0;
            dmask >>= 1;
        }

        d++;
    }
}

void
cdrom_interleave_subch(uint8_t *d, const uint8_t *s)
{
    memset(d, 0x00, 96);

    for (int i = 0; i < 8 * 12; i++) {
        int smask = 0x80;
        int dmask = 1 << (7 - (i / 12));

        for (int j = 0; j < 8; j++) {
            d[(i % 12) * 8 + j] |= ((*s) & smask) ? dmask : 0;
            smask >>= 1;
        }

        s++;
    }
}

/* Builds what cdrom_readsector_raw read of a sector (len bytes) in
   sector_buf. */
static uint8_t sector_buf[2352 + 96 + 296 + 8];

static int
build_sector(uint32_t lba, const rs_how_t *how)
{
    sector_info_t si;
    const int     flags = how->flags;
    uint32_t      n     = 0;
    int           ret   = 0;

    memset(rawbuf, 0, sizeof(rawbuf));
    if (image_sector_info(lba, &si)) {
        ret = image_sector_data(lba, &si, rawbuf, !how->audio && (flags & 0x08));
        image_sector_subch(lba, &si, rawbuf + RAW_SECTOR_SIZE);
    }

#define PUT(off, cnt)                                  \
    do {                                               \
        memcpy(&sector_buf[n], &rawbuf[off], (cnt));   \
        n += (cnt);                                    \
    } while (0)

    if (how->audio)
        PUT(0, 2352);
    else {
        if (flags & 0x80)
            PUT(0, 12);
        if (flags & 0x20)
            PUT(12, 4);
        switch (how->mode_id) {
            case 0:
                if ((flags & 0x40) && !(flags & 0x10))
                    PUT(16, 8);
                if (flags & 0x10)
                    PUT(16, 2048);
                if (flags & 0x08)
                    PUT(2064, 288);
                break;
            case 1:
                if (flags & 0x40)
                    PUT(16, 8);
                if (flags & 0x10)
                    PUT(24, 2336); /* 8 bytes of it are the subchannel's */
                break;
            case 2:
                if (flags & 0x40)
                    PUT(16, 8);
                if (flags & 0x10)
                    PUT(24, 2048);
                if (flags & 0x08)
                    PUT(2072, 280);
                break;
            default:
                if (flags & 0x40)
                    PUT(16, 8);
                if (flags & 0x10)
                    PUT(24, 2328);
                break;
        }
    }

    /* process_c2_and_subch, C2 last. */
    if ((flags & 0x700) == 0x100)
        PUT(2352, 96);
    else if ((flags & 0x700) == 0x200)
        PUT(2352, 16);
    else if ((flags & 0x700) == 0x400) {
        cdrom_deinterleave_subch(&sector_buf[n], &rawbuf[2352]);
        n += 96;
    }
    if ((flags & 0x06) == 0x02) {
        memset(&sector_buf[n], 0, 294);
        n += 294;
    } else if ((flags & 0x06) == 0x04) {
        memset(&sector_buf[n], 0, 296);
        n += 296;
    }
#undef PUT

    return ret;
}

/* Bytes from to to of what cdrom_readsector_raw read of a sector (len
   bytes), to the buffer at vpos + from. The card data it needs must be in
   the sector cache (image_sector_ready). Returns 0, or -1 if the card
   failed. */
int
cdrom_fill_sector(uint32_t lba, const rs_how_t *how, uint32_t len, uint32_t vpos, uint32_t from,
                  uint32_t to)
{
    sector_info_t si;
    (void) len;

    if (!image_sector_info(lba, &si))
        return 0;

    /* User data only, of Mode 1 or Mode 2 Form 1: the file's bytes. */
    if (!how->audio && ((how->mode_id == 0) || (how->mode_id == 2)) && ((how->flags & 0x7fe) == 0x10)) {
        uint64_t       addr;
        const uint32_t want = (how->mode_id == 2) ? 24 : 16;
        const uint32_t have = si.cooked ? ((img_tracks[si.track].form >= 1) ? 24 : 16) : 0;
        if (image_sector_file_bytes(lba, &si, &addr) && ((have == 0) || (have == want))) {
            if (have == 0)
                addr += want;
            return card_copy_to_ring(addr + from, vpos + from, to - from);
        }
    }

    const int ret = build_sector(lba, how);
    vb_copy_in(vpos + from, &sector_buf[from], to - from);
    return ret;
}

/* raw_buffer[cur_buf][3], for READ TRACK INFORMATION. */
static int
cdrom_raw_byte3(uint8_t *b)
{
    const int ret = raw_buffer_get(0);
    *b            = rawbuf[3];
    return ret;
}

/* ---- Audio --------------------------------------------------------------- */

/* cdrom_audio_callback for len samples (len / 2 frames); output may be
   NULL when no samples are wanted. */
int
cdrom_audio_callback(int16_t *output, int len)
{
    int ret = 1;

    while (cdrom.cd_buflen < len) {
        if (cdrom.seek_pos < cdrom.cd_end) {
            int t, i;
            image_get_track_and_index(cdrom.seek_pos, &t, &i);
            ret = (t >= 0);
            if (ret)
                rb_lba[cur_buf ^ 1] = cdrom.seek_pos;
            cur_buf ^= 1;
            if (ret) {
                cdrom.cached_sector = cdrom.seek_pos;
#if HAL_AUDIO_SAMPLES
                (void) raw_buffer_get(0);
                /* Q subchannel data in bit 6: 4-5-6-7-0-1-2-3. */
                if ((rawbuf[2353] >> 6) & 0x01)
                    /* Data sector, copy silence into buffer. */
                    memset(&cd_buffer[cdrom.cd_buflen], 0x00, RAW_SECTOR_SIZE);
                else
                    /* (Pre-emphasized audio is not de-emphasized.) */
                    memcpy(&cd_buffer[cdrom.cd_buflen], rawbuf, RAW_SECTOR_SIZE);
#endif
                cdrom.seek_pos++;
                cdrom.cd_buflen += (RAW_SECTOR_SIZE / 2);
                ret = 1;
            } else {
#if HAL_AUDIO_SAMPLES
                memset(&cd_buffer[cdrom.cd_buflen], 0x00, (len - cdrom.cd_buflen) * 2);
#endif
                cdrom.cd_status = CD_STATUS_STOPPED;
                cdrom.cd_buflen = len;
                ret             = 0;
            }
        } else {
#if HAL_AUDIO_SAMPLES
            memset(&cd_buffer[cdrom.cd_buflen], 0x00, (len - cdrom.cd_buflen) * 2);
#endif
            cdrom.cd_status = CD_STATUS_PLAYING_COMPLETED;
            cdrom.cd_buflen = len;
            ret             = 0;
        }
    }

#if HAL_AUDIO_SAMPLES
    if (output)
        memcpy(output, cd_buffer, len * 2);
    memmove(cd_buffer, &cd_buffer[len], (cdrom.cd_buflen - len) * 2);
#else
    (void) output;
#endif
    cdrom.cd_buflen -= len;

    return ret;
}

uint8_t
cdrom_audio_play(uint32_t pos, uint32_t len, int ismsf)
{
    track_info_t ti;
    uint32_t     pos2 = pos;
    uint32_t     len2 = len;
    int          ret  = 0;

    if (cdrom.cd_status & CD_STATUS_HAS_AUDIO) {
        if (ismsf & 0x100) {
            /* Track-relative audio play. */
            pos2 = ismsf & 0xff;
            ret  = image_get_track_info(ismsf & 0xff, 0, &ti);
            if (ret)
                pos2 += MSFtoLBA(ti.m, ti.s, ti.f) - 150;
            else
                cdrom_stop();
        } else if ((ismsf == 2) || (ismsf == 3)) {
            ret = image_get_track_info(pos2, 0, &ti);
            if (ret) {
                pos2 = MSFtoLBA(ti.m, ti.s, ti.f) - 150;
                if (ismsf == 2) {
                    /* We have to end at the *end* of the specified track,
                       not at the beginning. */
                    ret = image_get_track_info(len2, 1, &ti);
                    if (ret)
                        len2 = MSFtoLBA(ti.m, ti.s, ti.f) - 150;
                    else
                        cdrom_stop();
                }
            } else
                cdrom_stop();
        } else if (ismsf == 1) {
            int m = (pos >> 16) & 0xff;
            int s = (pos >> 8) & 0xff;
            int f = pos & 0xff;

            if (pos == 0xffffff)
                pos2 = cdrom.seek_pos;
            else
                pos2 = MSFtoLBA(m, s, f) - 150;

            m = (len >> 16) & 0xff;
            s = (len >> 8) & 0xff;
            f = len & 0xff;

            len2 = MSFtoLBA(m, s, f) - 150;

            ret = 1;
        } else if (ismsf == 0) {
            if (pos == 0xffffffff)
                pos2 = cdrom.seek_pos;
            len2 += pos2;

            ret = 1;
        }
    }

    if (ret) {
        ret = (image_get_track_type(pos2) == CD_TRACK_AUDIO);

        if (ret) {
            cdrom.seek_diff = cdrom.seek_pos - pos2; /* ABS() of an unsigned value */
            cdrom.seek_pos  = pos2;
            cdrom.cd_end    = len2;
            cdrom.cd_status = CD_STATUS_PLAYING;
            cdrom.cd_buflen = 0;

            if (cdrom.cached_sector != (int32_t) cdrom.seek_pos)
                cdrom.cached_sector = -1;

            audio_started();
        } else
            cdrom_stop();
    }

    return ret;
}

uint8_t
cdrom_audio_scan(uint32_t pos)
{
    uint32_t pos2 = pos;
    uint8_t  ret  = 0;

    if (cdrom.cd_status & CD_STATUS_HAS_AUDIO) {
        if (pos == 0xffffffff)
            pos2 = cdrom.seek_pos;
        cdrom.seek_pos = pos2;

        /* 86Box checks the track type at pos, not pos2. */
        if (image_get_track_type(pos) & CD_TRACK_AUDIO) {
            cdrom.cd_buflen = 0;
            ret             = 1;
        } else
            cdrom_stop();
    }

    return ret;
}

void
cdrom_audio_pause_resume(uint8_t resume)
{
    if ((cdrom.cd_status == CD_STATUS_PLAYING) || (cdrom.cd_status == CD_STATUS_PAUSED))
        cdrom.cd_status = (cdrom.cd_status & 0xfe) | (resume & 0x01);
    if (cdrom.cd_status == CD_STATUS_PLAYING)
        audio_started();
}

uint8_t
cdrom_get_current_status(void)
{
    return status_codes[cdrom.cd_status & CD_STATUS_MASK];
}

/* b is the buffer position of format code byte (dev->buffer + 4). */
void
cdrom_get_current_subchannel(uint32_t b, int msf)
{
    subchannel_t subc;
    int          base = 0;
    int          diff = 4;
    uint8_t      fmt  = vb_r8(b);

    if (cdrom.cached_sector == -1)
        cdrom_get_subchannel(cdrom.seek_pos, &subc);
    else
        cdrom_get_subchannel(cdrom.cached_sector, &subc);

    switch (fmt) {
        case 0x00:
            /* ATAPI: reserved. */
            break;
        case 0x01:
            /* Current position. */
            bw(b, 1, subc.attr);
            bw(b, 2, subc.track);
            bw(b, 3, subc.index);

            if (msf) {
                bw(b, 4, 0);
                bw(b, 8, 0);
                bw(b, 5, subc.abs_m);
                bw(b, 6, subc.abs_s);
                bw(b, 7, subc.abs_f);
                bw(b, 9, subc.rel_m);
                bw(b, 10, subc.rel_s);
                bw(b, 11, subc.rel_f);
            } else {
                uint32_t dat = MSFtoLBA(subc.abs_m, subc.abs_s, subc.abs_f) - 150;
                bw(b, 4, (dat >> 24) & 0xff);
                bw(b, 5, (dat >> 16) & 0xff);
                bw(b, 6, (dat >> 8) & 0xff);
                bw(b, 7, dat & 0xff);

                dat = MSFtoLBA(subc.rel_m, subc.rel_s, subc.rel_f);
                bw(b, 8, (dat >> 24) & 0xff);
                bw(b, 9, (dat >> 16) & 0xff);
                bw(b, 10, (dat >> 8) & 0xff);
                bw(b, 11, dat & 0xff);
            }
            break;
        case 0x02:
            /* UPC */
            vb_zero(b + base, 20 - diff);
            base += diff;
            for (int i = 0; i < 13; i++)
                bw(b, base + 1 + i, 0x30);
            bw(b, base + 15, subc.abs_f);
            break;
        case 0x03:
            /* ISRC */
            vb_zero(b + base, 20 - diff);
            base += diff;
            for (int i = 0; i < 12; i++)
                bw(b, base + i, 0x30);
            bw(b, base + 14, subc.abs_f);
            break;
        default:
            break;
    }
}

/* ---- Disc and track information ------------------------------------------ */

int
cdrom_read_dvd_structure(uint32_t b, uint8_t format)
{
    /* A CD, and only format FFh gets here. */
    (void) format;
    static const uint8_t list[16] = { 0x00, 0x40, ((2048 + 4) >> 8) & 0xff, (2048 + 4) & 0xff,
                                      0x01, 0x40, ((4 + 2) >> 8) & 0xff, (4 + 2) & 0xff,
                                      0x03, 0x40, ((188 + 2) >> 8) & 0xff, (188 + 2) & 0xff,
                                      0x04, 0x40, ((2048 + 2) >> 8) & 0xff, (2048 + 2) & 0xff };
    for (int i = 0; i < 16; i++)
        bw(b, 4 + i, list[i]);
    return 16 + 2;
}

void
cdrom_read_disc_information(uint32_t b)
{
    int     num      = img_tracks_num;
    int     first    = 0;
    int     sessions = 0;
    int     ls_first = 0;
    int     ls_last  = 0;
    uint8_t r[11];

    for (int i = 0; i < num; i++) {
        image_raw_track(i, r);
        if (r[0] > sessions)
            sessions = r[0];
        else if ((first == 0) && (r[3] >= 1) && (r[3] <= 99))
            first = r[3];
    }

    for (int i = 0; i < num; i++) {
        image_raw_track(i, r);
        if ((r[0] == sessions) && (r[3] >= 1) && (r[3] <= 99)) {
            ls_first = r[3];
            break;
        }
    }

    for (int i = (num - 1); i >= 0; i--) {
        image_raw_track(i, r);
        if ((r[0] == sessions) && (r[3] >= 1) && (r[3] <= 99)) {
            ls_last = r[3];
            break;
        }
    }

    vb_zero(b, 34);

    bw(b, 0, 0x00);
    bw(b, 1, 0x20);
    bw(b, 2, 0x0e);
    bw(b, 3, first);
    bw(b, 4, sessions);
    bw(b, 5, ls_first);
    bw(b, 6, ls_last);
    bw(b, 7, 0x20);
    image_raw_track(0, r);
    bw(b, 8, r[9]); /* Disc Type */
    bw(b, 9, 0x00);
    bw(b, 10, 0x00);
    bw(b, 11, 0x00);

    /* Single-session disc: last possible start of lead-out. */
    image_raw_track(2, r);
    bw(b, 20, r[8]);
    bw(b, 21, r[9]);
    bw(b, 22, r[10]);
}

int
cdrom_read_track_information(const uint8_t *cdb, uint32_t b)
{
    int            num      = img_tracks_num;
    int            track    = -2; /* -2: none, -1: the lead-in */
    const uint32_t pos      = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
    uint32_t       real_pos = pos;
    int            ret;
    uint8_t        r[11];

    switch (cdb[1] & 0x03) {
        default:
            ret = -cdb[1];
            break;
        case 0x00:
            if (num < 4)
                ret = -(int) pos;
            else {
                for (int i = 0; i < num; i++) {
                    image_raw_track(i, r);
                    const uint32_t start = ((r[8] * 60 * 75) + (r[9] * 75) + r[10]) - 150;
                    if (pos > start) {
                        track = i;
                        break;
                    }
                }

                if (track == -2)
                    ret = -cdb[1];
                else
                    ret = 36;
            }
            break;
        case 0x01:
            switch (pos) {
                default:
                    if (pos == 0xaa)
                        real_pos = 0xa2;

                    for (int i = 0; i < num; i++) {
                        image_raw_track(i, r);
                        if (r[3] == real_pos) {
                            track = i;
                            break;
                        }
                    }

                    if (track == -2)
                        ret = -(int) pos;
                    else
                        ret = 36;
                    break;
                case 0x00:
                    track = -1;
                    ret   = 36;
                    break;
                case 0xff:
                    ret = -(int) pos;
                    break;
            }
            break;
        case 0x02:
            for (int i = 0; i < num; i++) {
                image_raw_track(i, r);
                if ((r[0] == pos) && (r[3] >= 1) && (r[3] <= 99)) {
                    track = i;
                    break;
                }
            }

            if (track == -2)
                ret = -(int) pos;
            else
                ret = 36;
            break;
    }

    if (ret == 36) {
        uint8_t t[11];
        if (track == -1)
            memset(t, 0, sizeof(t));
        else
            image_raw_track(track, t);

        uint32_t start = ((t[8] * 60 * 75) + (t[9] * 75) + t[10]) - 150;
        uint32_t len   = 0x00000000;
        uint8_t  mode  = 0xf;

        vb_zero(b, 36);
        bw(b, 0, 0x00);
        bw(b, 1, 0x22);
        bw(b, 2, t[3]);
        bw(b, 3, t[0]);
        bw(b, 5, t[1] & 0x04);

        /* 86Box tests point >= 99 here, not <= 99. */
        if ((t[3] >= 1) && (t[3] >= 99)) {
            for (int i = 0; i < num; i++) {
                image_raw_track(i, r);
                const uint32_t ts = ((r[8] * 60 * 75) + (r[9] * 75) + r[10]) - 150;
                if ((ts > start) && ((r[3] == 0xa2) || ((r[3] >= 1) && (r[3] <= 99)))) {
                    len = ts - start;
                    break;
                }
            }

            if (t[1] & 0x04) {
                ret = read_data(start);
                if ((cdrom_raw_byte3(&mode) < 0) && (ret > 0))
                    ret = -1; /* the card failed: 86Box's failed read */
            }
        } else if (t[3] != 0xa2)
            start = 0x00000000;

        bw(b, 6, mode);
        bw(b, 7, 0x00);

        bw(b, 8, (start >> 24) & 0xff);
        bw(b, 9, (start >> 16) & 0xff);
        bw(b, 10, (start >> 8) & 0xff);
        bw(b, 11, start & 0xff);

        bw(b, 24, (len >> 24) & 0xff);
        bw(b, 25, (len >> 16) & 0xff);
        bw(b, 26, (len >> 8) & 0xff);
        bw(b, 27, len & 0xff);
    }

    return ret;
}

/* ---- Media ----------------------------------------------------------------- */

static void
cdrom_insert(void)
{
    cdrom.cached_sector = -1;
    scsi_cdrom_insert();
}

static void
cdrom_unload(void)
{
    cdrom.cd_status     = CD_STATUS_EMPTY;
    cdrom.cached_sector = -1;
    cdrom.loaded        = 0;
    img_tracks_num      = 0;
}

/* cdrom_exit */
static void
cdrom_exit(void)
{
    cdrom.prev_path_set = cdrom.path_set;
    cdrom.cached_sector = -1;
    if (cdrom.loaded)
        cdrom_unload();
    cdrom.path_set = 0;
    cdrom_insert();
}

int
cdrom_is_empty(void)
{
    return !cdrom.path_set || (cdrom.cd_status == CD_STATUS_EMPTY);
}

void
cdrom_eject(void)
{
    if (cdrom.path_set)
        cdrom_exit();
}

/* cdrom_reload: it does something only with no image and a previous one,
   and then it does not load that (86Box clears the path it would load
   first). */
void
cdrom_reload(void)
{
    if (!cdrom.path_set && cdrom.prev_path_set)
        cdrom_unload();
}

/* The configuration port's INSERT: MediaMenu::cdromMount (the test
   bench's ref_cd_insert) with the BIOS's track list. */
void
cdrom_insert_media(void)
{
    const int was_empty = cdrom_is_empty();

    cdrom_exit();

    /* cdrom_load(skip_insert = 1) */
    cdrom.path_set      = 1;
    cdrom.cached_sector = -1;
    if (!image_load()) {
        cdrom.loaded   = 0;
        cdrom.path_set = 0;
    } else {
        cdrom.loaded         = 1;
        img_has_audio        = 1; /* a cue sheet */
        cdrom.seek_pos       = 0;
        cdrom.cd_buflen      = 0;
        cdrom.leadout        = pend_leadout;
        cdrom.cdrom_capacity = image_get_last_block();
        if (cdrom.cdrom_capacity >= 524287)
            cdrom.cd_status = CD_STATUS_DVD_REJECTED; /* is_dvd */
        else
            cdrom.cd_status = CD_STATUS_STOPPED;      /* has_audio */
    }

    cdrom_insert();
    if (was_empty)
        cdrom_insert();
}

void
cdrom_init(void)
{
    memset(&cdrom, 0, sizeof(cdrom));
    cdrom.real_speed    = 8;
    cdrom.cur_speed     = 8;
    cdrom.sound_on      = 1;
    cdrom.cd_status     = CD_STATUS_EMPTY;
    cdrom.cached_sector = -1;
    cdrom.sector_size   = 2048;
    rb_lba[0] = rb_lba[1] = -1;
    cur_buf               = 0;
}
