/* The disc image: src/cdrom/cdrom_image.c of 86Box v6.0 (commit
 * 4fef696a4eead1d55a28d6ac0e5bd2864e5454da), by Miran Grca, RichardG,
 * Cacodemon345 and the other 86Box authors, for the one kind of image this
 * drive has: a cue sheet whose FILEs are BINARY, with MODE1/2048,
 * MODE1/2352, MODE2/2048, MODE2/2352 and AUDIO tracks, in one session. The
 * BIOS parses the cue sheet (firmware/seabios/src/hw/qmtech_cue.h, which
 * lays it out as 86Box's image_process does) and sends each track's
 * positions through the configuration ports; an ISO arrives as the cue
 * sheet that wraps it. The FILEs are on the card in slot 2.
 *
 * The track list is 86Box's: A0h, A1h and A2h first, then the tracks, each
 * with index 0 (pre-gap, INDEX_ZERO when not in the file), index 1 and an
 * empty index 2.
 *
 * Differences from 86Box:
 *  - The sectors of a raw (2352-byte) data track are taken to have the mode
 *    and sub-header of the track's first sector (read when the disc is
 *    inserted), for deciding what a READ returns before the data is read;
 *    86Box looks at every sector's header. The data itself is the file's.
 *  - 86Box checks the EDC/ECC of raw data sectors (a bad one is a CIRC
 *    error); the drive does not.
 *  - With a .SUB file next to track 1's file, its subchannel data is used
 *    (interleaved, as 86Box does for 2448-byte images) instead of a Q
 *    channel made from the TOC; 86Box v6.0 ignores .SUB files.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

track_t  img_tracks[MAX_TRACKS + 3];
int      img_tracks_num;
uint32_t img_sub_sector;

/* The cue sheet as the BIOS sent it. */
pend_track_t pend_tracks[MAX_TRACKS];
int          pend_num;
uint32_t     pend_sub, pend_leadout;

static int
idx_has(const track_index_t *ci, uint32_t sector)
{
    return (ci->type >= INDEX_ZERO) && (ci->length != 0) && ((sector + 150) >= ci->start) &&
           ((sector + 150) <= (ci->start + ci->length - 1));
}

int
image_get_track(uint32_t sector)
{
    int ret = -1;

    for (int i = 0; i < img_tracks_num; i++) {
        const track_t *ct = &img_tracks[i];
        for (int j = 0; j <= 2; j++) {
            if (idx_has(&ct->idx[j], sector)) {
                ret = i;
                break;
            }
        }
    }

    return ret;
}

void
image_get_track_and_index(uint32_t sector, int *track, int *index)
{
    *track = -1;
    *index = -1;

    for (int i = 0; i < img_tracks_num; i++) {
        const track_t *ct = &img_tracks[i];
        if ((ct->point >= 1) && (ct->point <= 99))
            for (int j = 0; j <= 2; j++) {
                if (idx_has(&ct->idx[j], sector)) {
                    *track = i;
                    *index = j;
                    break;
                }
            }
    }
}

/* How many sectors from this one on fall in the same track index (or
   outside any track): they read the same way. */
uint32_t
image_region_len(uint32_t sector)
{
    uint32_t end = 0xffffffff;
    uint32_t s   = sector + 150;

    for (int i = 0; i < img_tracks_num; i++) {
        const track_t *ct = &img_tracks[i];
        for (int j = 0; j <= 2; j++) {
            const track_index_t *ci = &ct->idx[j];
            if ((ci->type < INDEX_ZERO) || (ci->length == 0))
                continue;
            if ((s >= ci->start) && (s <= ci->start + ci->length - 1)) {
                if (ci->start + ci->length < end)
                    end = ci->start + ci->length;
            } else if ((ci->start > s) && (ci->start < end))
                end = ci->start;
        }
    }

    if (end == 0xffffffff)
        return 0xffffffff;
    return end - s;
}

static int
image_is_track_audio(uint32_t pos)
{
    int ret = 0;

    if (img_has_audio) {
        const int track = image_get_track(pos);

        if (track >= 0)
            ret = (img_tracks[track].mode == 0);
    }

    return ret;
}

int
image_get_track_info(uint32_t track, int end, track_info_t *ti)
{
    const track_t *ct  = NULL;
    int            ret = 0;

    for (int i = 0; i < img_tracks_num; i++) {
        ct = &img_tracks[i];
        if (ct->point == track)
            break;
    }

    if (ct != NULL) {
        const uint32_t pos = end ? (ct->idx[1].start + ct->idx[1].length) : ct->idx[1].start;

        ti->number = ct->point;
        ti->attr   = ct->attr;
        ti->m      = (pos / 75) / 60;
        ti->s      = (pos / 75) % 60;
        ti->f      = pos % 75;

        ret = 1;
    }

    return ret;
}

/* image_get_raw_track_info: entry i, 11 bytes. */
void
image_raw_track(int i, uint8_t *b)
{
    const track_t *ct = &img_tracks[i];

    b[0] = 1;         /* Session number. */
    b[1] = ct->attr;  /* Track ADR and Control. */
    b[2] = 0;         /* TNO (always 0). */
    b[3] = ct->point; /* Point (track number). */
    b[4] = b[5] = b[6] = b[7] = 0;
    b[8]  = (ct->idx[1].start / 75) / 60;
    b[9]  = (ct->idx[1].start / 75) % 60;
    b[10] = ct->idx[1].start % 75;
}

int
image_is_track_pre(uint32_t sector)
{
    int ret = 0;

    if (img_has_audio) {
        const int track = image_get_track(sector);

        if (track >= 0)
            ret = !!(img_tracks[track].attr & 0x01);
    }

    return ret;
}

uint8_t
image_get_track_type(uint32_t sector)
{
    const int track = image_get_track(sector);
    int       ret   = 0x00;

    if (image_is_track_audio(sector))
        ret = CD_TRACK_AUDIO;
    else if (track >= 0) {
        const track_t *trk = &img_tracks[track];
        for (int i = 0; i < img_tracks_num; i++) {
            const track_t *ct = &img_tracks[i];
            const track_t *nt = &img_tracks[i + 1];

            if (ct->point == 0xa0) {
                const uint8_t first = (ct->idx[1].start / 75 / 60);
                const uint8_t last  = (nt->idx[1].start / 75 / 60);

                if ((trk->point >= first) && (trk->point <= last)) {
                    ret = (ct->idx[1].start / 75) % 60;
                    break;
                }
            }
        }
    }

    return ret;
}

uint32_t
image_get_last_block(void)
{
    uint32_t lb = 0;

    for (int i = (img_tracks_num - 1); i >= 0; i--) {
        if (img_tracks[i].point == 0xa2) {
            lb = img_tracks[i].idx[1].start - 1;
            break;
        }
    }

    return lb;
}

/* The card byte address of the file's copy of this sector. */
static uint64_t
sector_card_addr(const track_t *trk, uint32_t sector)
{
    return (uint64_t) trk->file_sector * 512 + trk->data_offset +
           (uint64_t) (int64_t) ((int32_t) sector - trk->data_lba) * trk->sector_size;
}

#define card_read_addr card_read

/* What image_read_sector does with a sector, without the data: 0 when it
   is in no track, otherwise 1 and how it is made. */
int
image_sector_info(uint32_t sector, sector_info_t *si)
{
    int track, index;

    image_get_track_and_index(sector, &track, &index);
    if (track < 0)
        return 0;

    const track_t       *trk = &img_tracks[track];
    const track_index_t *idx = &trk->idx[index];

    si->track  = track;
    si->index  = index;
    si->normal = (idx->type >= INDEX_NORMAL);
    si->cooked = (trk->attr & 0x04) && (!si->normal || (trk->sector_size != RAW_SECTOR_SIZE));
    if (si->cooked) {
        si->hmode = trk->mode;
        si->hsub0 = si->hsub1 = (trk->form >= 1) ? ((trk->form - 1) << 5) : 0;
    } else if (si->normal) {
        si->hmode = trk->hmode;
        si->hsub0 = trk->hsub0;
        si->hsub1 = trk->hsub1;
    } else
        si->hmode = si->hsub0 = si->hsub1 = 0;
    return 1;
}

/* The Q subchannel image_read_sector makes for a sector. */
void
image_sector_q(uint32_t lba, const sector_info_t *si, uint8_t *q)
{
    const track_t       *trk = &img_tracks[si->track];
    const track_index_t *idx = &trk->idx[si->index];
    int                  m, s, f;

    memset(q, 0, 12);
    q[0] = (trk->attr >> 4) | ((trk->attr & 0xf) << 4);
    q[1] = bin2bcd(trk->point);
    q[2] = si->index;
    if (si->index == 0)
        /* Pre-gap sector relative frame addresses count from 00:01:74
           downwards. */
        frames_to_msf((uint64_t) (int64_t) (int32_t) (149 - (lba + 150 - idx->start)), &m, &s, &f);
    else
        frames_to_msf((uint64_t) (int64_t) (int32_t) (lba + 150 - idx->start), &m, &s, &f);
    q[3] = bin2bcd(m & 0xff);
    q[4] = bin2bcd(s & 0xff);
    q[5] = bin2bcd(f & 0xff);
    frames_to_msf((uint32_t) (lba + 150), &m, &s, &f); /* 32-bit, as 86Box */
    q[7] = bin2bcd(m & 0xff);
    q[8] = bin2bcd(s & 0xff);
    q[9] = bin2bcd(f & 0xff);
}

/* With a .SUB file: whether it has this sector's subchannel (sectors of
   track 1's file, in raw tracks), and where. */
static int
sub_applies(const track_t *trk, const sector_info_t *si)
{
    return img_sub_sector && si->normal && (trk->sector_size == RAW_SECTOR_SIZE) &&
           (trk->file_sector == img_tracks[3].file_sector);
}

static uint64_t
sub_addr(const track_t *trk, uint32_t lba)
{
    uint32_t rem;
    uint64_t k = u64_divmod(sector_card_addr(trk, lba) - (uint64_t) trk->file_sector * 512, RAW_SECTOR_SIZE, &rem);
    return (uint64_t) img_sub_sector * 512 + k * 96;
}

/* The raw subchannel image_read_sector puts after the sector. */
void
image_sector_subch(uint32_t lba, const sector_info_t *si, uint8_t *sub)
{
    const track_t *trk = &img_tracks[si->track];

    if (sub_applies(trk, si)) {
        uint8_t raw[96];
        if (card_read(sub_addr(trk, lba), raw, 96) == 0) {
            cdrom_interleave_subch(sub, raw);
            return;
        }
    }

    uint8_t q[12];
    image_sector_q(lba, si, q);
    for (int i = 0; i < 12; i++)
        for (int j = 0; j < 8; j++)
            sub[(i << 3) + j] = ((q[i] >> (7 - j)) & 0x01) << 6;
}

/* image_read_sector's 2352 bytes of sector, from byte "from" to "to" (and
   with EDC/ECC if wanted); the subchannel is image_sector_subch. Returns 0,
   or -1 when the card failed. */
int
image_sector_data(uint32_t lba, const sector_info_t *si, uint8_t *buf, int ecc)
{
    const track_t *trk = &img_tracks[si->track];
    int            ret = 0;

    memset(buf, 0, RAW_SECTOR_SIZE);
    if (si->cooked) {
        int m, s, f, offset = 16;
        memset(buf + 1, 0xff, 10);
        frames_to_msf((uint32_t) (lba + 150), &m, &s, &f); /* 32-bit, as 86Box */
        buf[12] = bin2bcd(m & 0xff);
        buf[13] = bin2bcd(s & 0xff);
        buf[14] = bin2bcd(f & 0xff);
        buf[15] = trk->mode;
        if (trk->form >= 1) {
            buf[18] = buf[22] = (trk->form - 1) << 5;
            offset += 8;
        }
        if (si->normal)
            ret = card_read_addr(sector_card_addr(trk, lba), buf + offset, trk->sector_size);
        if (ecc) {
            uint32_t crc;
            int      m2f1 = (trk->mode == 2) && (trk->form == 1);
            if (m2f1) {
                crc = edc_crc32(0, &buf[16], 2056);
                memcpy(&buf[2072], &crc, 4);
            } else {
                crc = edc_crc32(0, buf, 2064);
                memcpy(&buf[2064], &crc, 4);
            }
            ecc_block(&buf[2076], &buf[12], 86, 24, 2, 86, m2f1);
            ecc_block(&buf[2248], &buf[12], 52, 43, 86, 88, m2f1);
        }
    } else if (si->normal)
        ret = card_read_addr(sector_card_addr(trk, lba), buf, RAW_SECTOR_SIZE);

    return ret;
}

/* Where the file's bytes of a sector are on the card: they are the
   sector's bytes from 16 (cooked Mode 1), 24 (cooked Mode 2) or 0 (raw)
   on. */
int
image_sector_file_bytes(uint32_t lba, const sector_info_t *si, uint64_t *addr)
{
    if (!si->normal)
        return 0;
    *addr = sector_card_addr(&img_tracks[si->track], lba);
    return 1;
}

/* Whether the card bytes image_sector_data and image_sector_subch need for
   this sector are in the sector cache: 1 if so, 0 if not (a card read is
   started), -1 if the card failed to read them. */
int
image_sector_ready(uint32_t lba, const sector_info_t *si, int need_sub)
{
    const track_t *trk = &img_tracks[si->track];
    int            r   = 1;

    if (si->normal)
        r = card_ready(sector_card_addr(trk, lba), trk->sector_size);
    if ((r > 0) && need_sub && sub_applies(trk, si))
        r = card_ready(sub_addr(trk, lba), 96);
    return r;
}

/* image_can_read_pvd on the track's file. */
static int
image_can_read_pvd(const track_t *trk, uint32_t file_end_lba, int xa)
{
    static uint8_t buf[RAW_SECTOR_SIZE];
    uint8_t       *pvd = buf;
    uint32_t       ss  = trk->sector_size;
    uint32_t       lba = trk->idx[1].start - 150 + 16;

    memset(buf, 0, sizeof(buf));
    if (ss >= RAW_SECTOR_SIZE)
        pvd = xa ? &buf[24] : &buf[16];

    /* Past the end of the file, the read fails and leaves zeros. */
    if (lba < file_end_lba)
        (void) card_read_addr(sector_card_addr(trk, lba), buf, ss);

    int ret = (((pvd[0] == 1) && !memcmp(&pvd[1], "CD001", 5) && (pvd[6] == 1)) ||
               ((pvd[8] == 1) && !memcmp(&pvd[9], "CDROM", 5) && (pvd[14] == 1)));

    if (ret) {
        if (ss >= RAW_SECTOR_SIZE) {
            if (xa)
                ret = 0x20 | (((buf[18] & 0x20) >> 5) + 1);
            else
                ret = buf[15] << 4;
        } else if (!memcmp(&pvd[0x400], "CD-XA001", 8))
            ret = 0x21;
        else
            ret = 0x10;
    }

    return ret;
}

/* image_load_cue and image_process for the track list the BIOS sent. */
int
image_load(void)
{
    int n = pend_num;

    img_tracks_num = 0;
    img_sub_sector = pend_sub;
    if ((n < 1) || (n > MAX_TRACKS))
        return 0;

    memset(img_tracks, 0, sizeof(img_tracks));
    img_tracks_num = n + 3;
    for (int i = 0; i < 3; i++) {
        img_tracks[i].session = 1;
        img_tracks[i].point   = 0xa0 + i;
    }

    for (int t = 0; t < n; t++) {
        const uint32_t *d  = pend_tracks[t].d;
        track_t        *ct = &img_tracks[t + 3];
        int32_t         i0 = (int32_t) d[2], i1 = (int32_t) d[3];
        int32_t         next = (t + 1 < n) ? (int32_t) pend_tracks[t + 1].d[2] : (int32_t) pend_leadout;

        ct->session     = 1;
        ct->point       = d[0] & 0xff;
        ct->attr        = (d[0] >> 8) & 0xff;
        ct->mode        = (d[0] >> 16) & 0xff;
        ct->form        = (ct->mode == 2) ? 1 : 0;
        ct->sector_size = d[1];
        ct->file_sector = d[5];
        ct->data_lba    = (int32_t) d[4];
        ct->data_offset = d[6];

        if (i0 < i1) {
            ct->idx[0].type = (d[4] == d[2]) ? INDEX_NORMAL : INDEX_ZERO;
            ct->idx[0].length = i1 - i0;
        } else
            ct->idx[0].type = INDEX_NONE;
        ct->idx[0].start  = i0 + 150;
        ct->idx[1].type   = INDEX_NORMAL;
        ct->idx[1].start  = i1 + 150;
        ct->idx[1].length = next - i1;
        ct->idx[2].type   = INDEX_NONE;
        ct->idx[2].start  = next + 150;
    }

    /* Pass 6 in 86Box's order: A0h-A2h (from the cue sheet's modes), then
       the tracks' modes from their primary volume descriptors. */
    const track_t *ft = &img_tracks[3], *lt = &img_tracks[n + 2];
    int            disc_type = (ft->mode == 2) ? 0x20 : 0x00;
    for (int i = 0; i < 3; i++) {
        const track_t *src = (i == 0) ? ft : lt;
        track_t       *ct  = &img_tracks[i];
        ct->attr = src->attr;
        ct->mode = src->mode;
        ct->form = src->form;
        for (int j = 0; j <= 2; j++) {
            ct->idx[j].type   = INDEX_ZERO;
            ct->idx[j].length = 0;
            if (i == 0)
                ct->idx[j].start = (ft->point * 60 * 75) + (disc_type * 75);
            else if (i == 1)
                ct->idx[j].start = lt->point * 60 * 75;
            else
                ct->idx[j].start = lt->idx[1].start + lt->idx[1].length;
        }
    }

    for (int t = 3; t < img_tracks_num; t++) {
        track_t *ct = &img_tracks[t];

        /* The file ends with the last track in it. */
        int e = t;
        while ((e + 1 < img_tracks_num) && (img_tracks[e + 1].file_sector == ct->file_sector))
            e++;
        uint32_t file_end = img_tracks[e].idx[1].start - 150 + img_tracks[e].idx[1].length;

        if (ct->mode >= 1) {
            int pvd = image_can_read_pvd(ct, file_end, 0);
            if (!pvd && (ct->sector_size >= 2332))
                pvd = image_can_read_pvd(ct, file_end, 1);
            if (pvd) {
                ct->mode = pvd >> 4;
                ct->form = pvd & 0xf;
            }
        }

        /* The header model of a raw data track: its first sector's. */
        if ((ct->attr & 0x04) && (ct->sector_size == RAW_SECTOR_SIZE)) {
            uint8_t h[24];
            memset(h, 0, sizeof(h));
            (void) card_read_addr(sector_card_addr(ct, ct->idx[1].start - 150), h, 24);
            ct->hmode = h[15];
            ct->hsub0 = h[18];
            ct->hsub1 = h[22];
        }
    }

    return 1;
}
