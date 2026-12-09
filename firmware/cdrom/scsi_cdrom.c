/* The ATAPI command set: src/scsi/scsi_cdrom.c of 86Box v6.0 (commit
 * 4fef696a4eead1d55a28d6ac0e5bd2864e5454da), by Miran Grca, Fred N. van
 * Kempen, TheCollector1995, Cacodemon345 and the other 86Box authors, for
 * the generic drive (type 0, "86cd", not early) on ATAPI.
 *
 * Pruned: SCSI, the vendor command sets (Chinon, Sony, Matsushita, NEC,
 * Pioneer, Toshiba), use_cdb_9, early drives, DVD media, the Pioneer drive
 * status pages and the saved mode page file (the saved pages start as the
 * defaults at power-on and are kept until power-off).
 *
 * Differences:
 *  - The data buffer (86Box's dev->buffer, allocated per command) is the
 *    drive's 64 KiB ring (see vb_* in main.c). Sectors READ commands read
 *    are put in it as the host gets to them (the read stream in main.c).
 *  - READ CAPACITY reports the lead-out LBA minus one (the last sector of
 *    the disc); 86Box reports its cdrom_capacity minus one, 149 sectors
 *    more, as image_get_last_block includes the lead-out's pre-gap.
 *  - The mode pages are 86Box's mode_sense_pages_t as one flat array, which
 *    MODE SELECT may write past the end of a page into the next, as 86Box
 *    does.
 *
 * Timer periods are nanoseconds (86Box: microseconds in a double).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

#define CDROM_TIME 10u

#define IMPLEMENTED 8
#define SCSI_ONLY   32
#define ATAPI_ONLY  16
#define CHECK_READY 2
#define ALLOW_UA    1

#define SENSE_NOT_READY       2
#define SENSE_MEDIUM_ERROR    3
#define SENSE_ILLEGAL_REQUEST 5
#define SENSE_UNIT_ATTENTION  6

#define ASC_AUDIO_PLAY_OPERATION        0x00
#define ASC_UNRECOVERED_READ_ERROR      0x11
#define ASC_ILLEGAL_OPCODE              0x20
#define ASC_LBA_OUT_OF_RANGE            0x21
#define ASC_INV_FIELD_IN_CMD_PACKET     0x24
#define ASC_INV_LUN                     0x25
#define ASC_INV_FIELD_IN_PARAMETER_LIST 0x26
#define ASC_MEDIUM_MAY_HAVE_CHANGED     0x28
#define ASC_INCOMPATIBLE_FORMAT         0x30
#define ASC_MEDIUM_NOT_PRESENT          0x3a
#define ASC_DATA_PHASE_ERROR            0x4b
#define ASC_ILLEGAL_MODE_FOR_THIS_TRACK 0x64

#define ASCQ_CIRC_UNRECOVERED_ERROR           0x06
#define ASCQ_AUDIO_PLAY_OPERATION_IN_PROGRESS 0x11
#define ASCQ_AUDIO_PLAY_OPERATION_PAUSED      0x12
#define ASCQ_AUDIO_PLAY_OPERATION_COMPLETED   0x13

#define MEC_NO_CHANGE     0
#define MEC_NEW_MEDIA     2
#define MEC_MEDIA_REMOVAL 3
#define GESN_MEDIA        4

#define SCSI_LUN_USE_CDB 0xff

scsi_cdrom_t scsi_cd;

#define sense_key scsi_cd.sense[2]
#define sense_asc scsi_cd.sense[12]
#define sense_ascq scsi_cd.sense[13]

static void
set_info(uint32_t v)
{
    memcpy(&scsi_cd.sense[3], &v, 4);
}

/* scsi_cdrom_command_flags[] */
static uint8_t
cmd_flags(uint8_t op)
{
    switch (op) {
        case 0x00: return IMPLEMENTED | CHECK_READY;
        case 0x01: return IMPLEMENTED | ALLOW_UA | SCSI_ONLY;
        case 0x03: return IMPLEMENTED | ALLOW_UA;
        case 0x08: case 0x0b: return IMPLEMENTED | CHECK_READY;
        case 0x0d: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0x12: return IMPLEMENTED | ALLOW_UA;
        case 0x13: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0x15: case 0x1a: return IMPLEMENTED;
        case 0x1b: case 0x1e: return IMPLEMENTED | CHECK_READY;
        case 0x22: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0x25: return IMPLEMENTED | CHECK_READY;
        case 0x26: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0x28: case 0x2b: return IMPLEMENTED | CHECK_READY;
        case 0x2f: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0x42: case 0x43: case 0x44: case 0x45: return IMPLEMENTED | CHECK_READY;
        case 0x46: return IMPLEMENTED | ALLOW_UA;
        case 0x47: case 0x48: case 0x49: return IMPLEMENTED | CHECK_READY;
        case 0x4a: return IMPLEMENTED | ALLOW_UA;
        case 0x4b: case 0x4e: case 0x51: case 0x52: return IMPLEMENTED | CHECK_READY;
        case 0x55: case 0x5a: return IMPLEMENTED;
        case 0xa5: case 0xa8: case 0xa9: return IMPLEMENTED | CHECK_READY;
        case 0xad: return IMPLEMENTED;
        case 0xaf: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        case 0xb4: case 0xb8: return IMPLEMENTED | CHECK_READY | ATAPI_ONLY;
        case 0xb9: case 0xba: return IMPLEMENTED | CHECK_READY;
        case 0xbb: return IMPLEMENTED;
        case 0xbc: return IMPLEMENTED | CHECK_READY;
        case 0xbd: return IMPLEMENTED;
        case 0xbe: case 0xbf: return IMPLEMENTED | CHECK_READY;
        case 0xd5: return IMPLEMENTED | CHECK_READY;
        case 0xeb: return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
        default:
            if (((op >= 0xc0) && (op <= 0xcd)) || ((op >= 0xd8) && (op <= 0xde)) ||
                ((op >= 0xe0) && (op <= 0xe1)) || ((op >= 0xe3) && (op <= 0xe9)) ||
                ((op >= 0xed) && (op <= 0xee)))
                return IMPLEMENTED | CHECK_READY | SCSI_ONLY;
            return 0;
    }
}

/* ---- Mode pages ------------------------------------------------------------ */

/* scsi_cdrom_ms_page_flags: 01h, 0Dh, 0Eh, 0Fh, 2Ah and 3Fh (all pages). */
static int
page_flag(uint8_t page)
{
    return (page == 0x01) || (page == 0x0d) || (page == 0x0e) || (page == 0x0f) ||
           (page == 0x2a) || (page == 0x3f);
}

typedef struct {
    uint8_t        row, len;
    const uint8_t *d;
} page_row_t;

static const uint8_t def01[] = { 0x01, 0x06, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00 };
static const uint8_t def0d[] = { 0x0d, 0x06, 0x00, 0x01, 0x00, 0x3c, 0x00, 0x4b };
static const uint8_t def0e[] = { 0x8e, 0x0e, 0x04, 0x00, 0x00, 0x00, 0x00, 0x4b,
                                 0x01, 0xff, 0x02, 0xff, 0x00, 0x00, 0x00, 0x00 };
static const uint8_t def0f[] = { 0x0f, 0x14 };
static const uint8_t def2a[] = { 0x2a, 0x12, 0x07, 0x00, 0x7f, 0x01, 0x0d, 0x03, 0x02, 0xc2,
                                 0x01, 0x00, 0x00, 0x00, 0x02, 0xc2 };
static const page_row_t pages_default[] = {
    { 0x01, sizeof(def01), def01 }, { 0x0d, sizeof(def0d), def0d }, { 0x0e, sizeof(def0e), def0e },
    { 0x0f, sizeof(def0f), def0f }, { 0x2a, sizeof(def2a), def2a }, { 0, 0, NULL }
};

static const uint8_t chg01[] = { 0x01, 0x06, 0xff, 0xff };
static const uint8_t chg02[] = { 0x02, 0x0e, 0xff, 0x00, 0x00, 0x00, 0x00, 0x00,
                                 0x00, 0x00, 0xff, 0xff };
static const uint8_t chg0d[] = { 0x0d, 0x06, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
static const uint8_t chg0e[] = { 0x8e, 0x0e, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                                 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
static const uint8_t chg2a[] = { 0x2a, 0x12 };
static const page_row_t pages_changeable[] = {
    { 0x01, sizeof(chg01), chg01 }, { 0x02, sizeof(chg02), chg02 }, { 0x0d, sizeof(chg0d), chg0d },
    { 0x0e, sizeof(chg0e), chg0e }, { 0x0f, sizeof(def0f), def0f }, { 0x2a, sizeof(chg2a), chg2a },
    { 0, 0, NULL }
};

/* mode_sense_pages_t is uint8_t pages[0x40][0x40]; indices past a page
   run into the next. */
#define PAGES_SIZE (0x40 * 0x40)
static uint8_t pages_saved[PAGES_SIZE + 0x140];

static uint8_t
page_table(const page_row_t *t, uint32_t at)
{
    const uint8_t row = at >> 6, col = at & 0x3f;

    for (; t->d; t++)
        if (t->row == row)
            return (col < t->len) ? t->d[col] : 0x00;
    return 0x00;
}

static uint8_t
page_read(uint8_t pgctl, uint8_t page, uint32_t pos)
{
    const uint32_t at = ((uint32_t) page << 6) + pos;

    switch (pgctl) {
        case 0: case 3:
            return (at < sizeof(pages_saved)) ? pages_saved[at] : 0x00;
        case 1:
            return page_table(pages_changeable, at);
        default:
            return page_table(pages_default, at);
    }
}

static void
scsi_cdrom_mode_sense_load(void)
{
    memset(pages_saved, 0x00, sizeof(pages_saved));
    for (const page_row_t *t = pages_default; t->d; t++)
        memcpy(&pages_saved[t->row << 6], t->d, t->len);
}

uint32_t
scsi_cdrom_get_volume(int channel)
{
    return pages_saved[(0x0e << 6) + (channel ? 11 : 9)];
}

uint32_t
scsi_cdrom_get_channel(int channel)
{
    return pages_saved[(0x0e << 6) + (channel ? 10 : 8)] & 0x0f;
}

static uint32_t
scsi_cdrom_mode_sense(uint32_t pos, uint8_t page)
{
    const uint8_t pgctl = (page >> 6) & 3;

    page &= 0x3f;

    /* block_descriptor_len is 0 on ATAPI. */
    for (uint8_t i = 0; i < 0x40; i++) {
        if ((page == 0x3f) || (page == i)) {
            /* 86Box tests the flag of the page asked for, not of i. */
            if (page_flag(page)) {
                const uint8_t msplen = page_read(pgctl, i, 1);

                vb_w8(pos++, page_read(pgctl, i, 0));
                vb_w8(pos++, msplen);

                for (uint8_t j = 0; j < msplen; j++) {
                    if (pgctl == 1)
                        vb_w8(pos++, page_read(pgctl, i, 2 + j));
                    else if ((i == 0x2a) && (j == 4))
                        vb_w8(pos++, (page_read(pgctl, i, 2 + j) & 0x1f) | 0x20);
                    else if ((i == 0x2a) && (j >= 6) && (j <= 7))
                        vb_w8(pos++, (j & 1) ? ((cdrom.real_speed * 176) & 0xff)
                                             : ((cdrom.real_speed * 176) >> 8));
                    else if ((i == 0x2a) && (j >= 12) && (j <= 13))
                        vb_w8(pos++, (j & 1) ? ((cdrom.cur_speed * 176) & 0xff)
                                             : ((cdrom.cur_speed * 176) >> 8));
                    else
                        vb_w8(pos++, page_read(pgctl, i, 2 + j));
                }
            }
        }
    }

    return pos;
}

/* ---- Phases ------------------------------------------------------------- */

static int
current_mode(void)
{
    return (ide_tf.features & 1) ? 2 : 1;
}

static void
set_callback(void)
{
    ide_set_callback(&ide_drives[0], scsi_cd.callback);
}

static void
scsi_cdrom_update_request_length(int len, const int block_len)
{
    int32_t min_len = 0;
    int32_t bt;

    scsi_cd.max_transfer_len = ide_tf.request_length;

    switch (scsi_cd.current_cdb[0]) {
        case 0xbc:
            /* Not early. */
            scsi_cd.packet_len = len;
            break;
        case 0x08:
        case 0x28:
        case 0xa8:
        case 0xb8:
        case 0xb9:
        case 0xbe:
        case 0xd5:
            if (scsi_cd.current_cdb[0] >= 0xb8)
                /* Round to sector length. */
                scsi_cd.max_transfer_len = (uint16_t) ((uint32_t) scsi_cd.max_transfer_len /
                                                       (uint32_t) block_len) * block_len;
            else
                scsi_cd.max_transfer_len = (scsi_cd.max_transfer_len / cdrom.sector_size) *
                                           cdrom.sector_size;

            bt = (scsi_cd.requested_blocks * block_len);
            if (len > bt)
                len = bt;

            min_len = block_len;

            if (len <= block_len) {
                if (scsi_cd.max_transfer_len < block_len) {
                    scsi_cd.max_transfer_len = block_len;
                    scsi_cd.packet_len       = block_len;
                    break;
                }
            }

            if (scsi_cd.block_len != 0)
                scsi_cd.requested_blocks = (scsi_cd.packet_len / scsi_cd.block_len);
            /* fallthrough */
        default:
            scsi_cd.packet_len = len;
            break;
    }

    if ((scsi_cd.max_transfer_len & 1) && (scsi_cd.max_transfer_len < len))
        scsi_cd.max_transfer_len &= 0xfffe;
    if (!scsi_cd.max_transfer_len)
        scsi_cd.max_transfer_len = 65534;

    if ((len <= scsi_cd.max_transfer_len) && (len >= min_len))
        ide_tf.request_length = scsi_cd.max_transfer_len = len;
    else if (len > scsi_cd.max_transfer_len)
        ide_tf.request_length = scsi_cd.max_transfer_len;
}

static void
scsi_cdrom_set_period(void)
{
    scsi_cd.callback = 0;

    if (scsi_cd.packet_status != PHASE_COMPLETE) {
        if (scsi_cd.was_cached == -1)
            scsi_cd.callback = US(512) + ide_get_xfer_time(&ide_drives[0], scsi_cd.packet_len);
        else {
            if (scsi_cd.was_cached) {
                scsi_cd.callback += US(512);
                set_callback();
                return;
            }

            scsi_cd.callback += cdrom_seek_time();

            /* 176400 bytes per second per speed; 2352 bytes per sector. */
            const int num = (scsi_cd.block_len == 0) ? scsi_cd.sectors_num
                                                    : ((current_mode() == 2) ? 1 : scsi_cd.sectors_num);
            uint32_t  rem;
            scsi_cd.callback += u64_divmod((uint64_t) (uint32_t) num * 2352u * 1000000000u,
                                           176400u * cdrom.cur_speed, &rem);
        }
    }
    set_callback();
}

static void
scsi_cdrom_command_common(void)
{
    ide_tf.status    = BUSY_STAT;
    ide_tf.phase     = 1;
    ide_tf.pos       = 0;
    scsi_cd.callback = 0;

    scsi_cdrom_set_period();
}

static void
scsi_cdrom_command_complete(void)
{
    scsi_cd.packet_status = PHASE_COMPLETE;
    scsi_cdrom_command_common();
    ide_tf.phase = 3;
}

static void
scsi_cdrom_command_read(void)
{
    scsi_cd.packet_status = PHASE_DATA_IN;
    scsi_cdrom_command_common();
    ide_tf.phase = !(scsi_cd.packet_status & 0x01) << 1;
}

static void
scsi_cdrom_command_read_dma(void)
{
    scsi_cd.packet_status = PHASE_DATA_IN_DMA;
    scsi_cdrom_command_common();
}

static void
scsi_cdrom_command_write(void)
{
    scsi_cd.packet_status = PHASE_DATA_OUT;
    scsi_cdrom_command_common();
    ide_tf.phase = !(scsi_cd.packet_status & 0x01) << 1;
}

static void
scsi_cdrom_command_write_dma(void)
{
    scsi_cd.packet_status = PHASE_DATA_OUT_DMA;
    scsi_cdrom_command_common();
}

static void
scsi_cdrom_data_command_finish(int len, int block_len, int alloc_len, int direction)
{
    ide_tf.pos = 0;
    if (alloc_len >= 0) {
        if (alloc_len < len)
            len = alloc_len;
    }
    if (len == 0) {
        scsi_cd.packet_len = 0;
        scsi_cdrom_command_complete();
    } else {
        if (current_mode() == 2) {
            scsi_cd.packet_len = alloc_len;

            if (direction == 0)
                scsi_cdrom_command_read_dma();
            else
                scsi_cdrom_command_write_dma();
        } else {
            scsi_cdrom_update_request_length(len, block_len);
            if (ide_tf.request_length == 0)
                scsi_cdrom_command_complete();
            else if (direction == 0)
                scsi_cdrom_command_read();
            else
                scsi_cdrom_command_write();
        }
    }
}

static void
scsi_cdrom_sense_clear(void)
{
    sense_key = sense_asc = sense_ascq = 0;
    set_info(0);
}

static void
scsi_cdrom_cmd_error(void)
{
    ide_tf.error          = ((sense_key & 0xf) << 4) | ABRT_ERR;
    ide_tf.status         = READY_STAT | ERR_STAT;
    ide_tf.phase          = 3;
    ide_tf.pos            = 0;
    scsi_cd.packet_status = PHASE_ERROR;
    scsi_cd.callback      = US(50 * CDROM_TIME);
    set_callback();
}

static void
scsi_cdrom_unit_attention(void)
{
    ide_tf.error          = (SENSE_UNIT_ATTENTION << 4) | ABRT_ERR;
    ide_tf.status         = READY_STAT | ERR_STAT;
    ide_tf.phase          = 3;
    ide_tf.pos            = 0;
    scsi_cd.packet_status = PHASE_ERROR;
    scsi_cd.callback      = US(50 * CDROM_TIME);
    set_callback();
}

static void
scsi_cdrom_buf_alloc(uint32_t len)
{
    vb_alloc(len);
}

static void
scsi_cdrom_buf_free(void)
{
    vb_free();
}

/* 86Box's byte swap of the sense information, which does not mask its
   shifts: (v >> 24) | ((v >> 16) << 8) | ((v >> 8) << 16) | (v << 24). */
static uint32_t
bswap32(uint32_t v)
{
    return (v >> 24) | ((v >> 16) << 8) | ((v >> 8) << 16) | (v << 24);
}

static void
error_set(uint8_t key, uint8_t asc, uint8_t ascq, uint32_t info)
{
    sense_key  = key;
    sense_asc  = asc;
    sense_ascq = ascq;
    set_info(info);
    scsi_cdrom_cmd_error();
}

void
scsi_cdrom_bus_master_error(void)
{
    scsi_cdrom_buf_free();
    rs_stop();
    error_set(0, 0, 0, bswap32(scsi_cd.sector_pos));
}

static void
scsi_cdrom_not_ready(void)
{
    error_set(SENSE_NOT_READY, ASC_MEDIUM_NOT_PRESENT, 0, 0);
}

void
scsi_cdrom_circ_error(void)
{
    error_set(SENSE_MEDIUM_ERROR, ASC_UNRECOVERED_READ_ERROR, ASCQ_CIRC_UNRECOVERED_ERROR,
              bswap32(scsi_cd.sector_pos));
}

static void
scsi_cdrom_invalid_lun(const uint8_t lun)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_INV_LUN, 0, (uint32_t) lun << 24);
}

static void
scsi_cdrom_illegal_opcode(const uint8_t opcode)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_ILLEGAL_OPCODE, 0, (uint32_t) opcode << 24);
}

static void
scsi_cdrom_lba_out_of_range(void)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_LBA_OUT_OF_RANGE, 0, bswap32(scsi_cd.sector_pos));
}

static void
scsi_cdrom_invalid_field(const uint32_t field)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_INV_FIELD_IN_CMD_PACKET, 0, bswap32(field));
    ide_tf.status = 0x53;
}

static void
scsi_cdrom_invalid_field_pl(const uint32_t field)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_INV_FIELD_IN_PARAMETER_LIST, 0, bswap32(field));
    ide_tf.status = 0x53;
}

static void
scsi_cdrom_incompatible_format(const uint32_t val)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_INCOMPATIBLE_FORMAT, 2, bswap32(val));
}

static void
scsi_cdrom_data_phase_error(const uint32_t info)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_DATA_PHASE_ERROR, 0, bswap32(info));
}

static void
scsi_cdrom_illegal_mode(void)
{
    error_set(SENSE_ILLEGAL_REQUEST, ASC_ILLEGAL_MODE_FOR_THIS_TRACK, 0,
              bswap32(scsi_cd.sector_pos));
}

/* ---- Reading --------------------------------------------------------------- */

static int
scsi_cdrom_read_data(const int msf, const int type, const int flags, const int vendor_type)
{
    int ret = 0;
    int num = 1;

    scsi_cd.sectors_num = 0;

    if ((cdrom.cd_status == CD_STATUS_EMPTY) || (cdrom.cd_status == CD_STATUS_DVD_REJECTED))
        scsi_cdrom_not_ready();
    else if (scsi_cd.sector_pos > cdrom.cdrom_capacity) {
        scsi_cdrom_lba_out_of_range();
        ret = -1;
    } else {
        ret = 1;
        for (int i = 0; (i < num) && (ret > 0) && (scsi_cd.sector_len > 0);) {
            int      temp_len = 0;
            rs_how_t how;
            uint32_t more;

            ret = cdrom_readsector_raw(scsi_cd.sector_pos, msf, type, flags, &temp_len,
                                       vendor_type, &how, &more, 1);

            if (ret < 0)
                scsi_cdrom_circ_error();
            else if (ret == 0)
                scsi_cdrom_illegal_mode();
            else {
                if (scsi_cd.block_len == 0xffffffff) {
                    scsi_cd.block_len = temp_len;

                    if (current_mode() != 2) {
                        num = (ide_tf.request_length < scsi_cd.block_len) ? (int) scsi_cd.block_len
                                                                          : ide_tf.request_length;
                        num = (num / scsi_cd.block_len) * scsi_cd.block_len;
                        if ((uint32_t) num > scsi_cd.sector_len)
                            num = scsi_cd.sector_len;
                    }
                }

                /* The sectors after this one that read the same way. */
                uint32_t k = 1 + more;
                if (k > (uint32_t) (num - i))
                    k = num - i;
                if (k > scsi_cd.sector_len)
                    k = scsi_cd.sector_len;
                if (k > 1)
                    cdrom_readsector_more(cdrom_msf_to_lba(scsi_cd.sector_pos, msf, type, vendor_type) + 1,
                                          k - 1);

                scsi_cd.sector_pos += k;
                cdrom.seek_pos = scsi_cd.sector_pos;

                scsi_cd.sector_len -= k;
                scsi_cd.sectors_num += k;

                scsi_cd.buffer_pos += k * temp_len;
                i += k;
            }
        }
    }

    rs_extend(scsi_cd.buffer_pos);

    return ret;
}

static int
scsi_cdrom_read_blocks(void)
{
    int ret   = 1;
    int msf   = 0;
    int type  = scsi_cd.sector_type;
    int flags = scsi_cd.sector_flags;

    switch (scsi_cd.current_cdb[0]) {
        case 0xd5:
        case 0xb9:
            msf = 1;
            /* fallthrough */
        case 0xbc:
        case 0xb8:
        case 0xbe:
            type  = (scsi_cd.current_cdb[1] >> 2) & 7;
            flags = scsi_cd.current_cdb[9] | (((uint32_t) scsi_cd.current_cdb[10]) << 8);
            break;
        case 0x44:
            type  = 0x00;
            flags = 0x20;
            break;
        default:
            if (scsi_cd.sector_type == 0xff) {
                scsi_cdrom_illegal_mode();
                ret = 0;
            }
            break;
    }

    if (ret) {
        if (scsi_cd.sector_len == 0) {
            scsi_cdrom_command_complete();
            return -1;
        }

        if (!rs.active)
            rs_start(scsi_cd.sector_pos, msf, type, flags, scsi_cd.vendor_type, current_mode() == 2);

        ret = scsi_cdrom_read_data(msf, type, flags, scsi_cd.vendor_type);
    }

    return ret;
}

void
scsi_cdrom_insert(void)
{
    cdrom.cached_sector = -1;
    scsi_cd.toc_cached  = 0;

    if (!cdrom.loaded) {
        scsi_cd.unit_attention = 0;
        cdrom.cd_status        = CD_STATUS_EMPTY;
    } else if (cdrom.cd_status & CD_STATUS_TRANSITION) {
        scsi_cd.unit_attention = 1;
        cdrom.cd_status &= ~CD_STATUS_TRANSITION;
    } else {
        scsi_cd.unit_attention = 0;
        cdrom.cd_status |= CD_STATUS_TRANSITION;
    }
}

static int
scsi_command_check_ready(const uint8_t *cdb)
{
    if (cmd_flags(cdb[0]) & CHECK_READY)
        return 1;
    return (cdb[0] == 0xad) && (cdb[7] < 0xc0);
}

static int
is_ready(void)
{
    return (cdrom.cd_status != CD_STATUS_EMPTY) && (cdrom.cd_status != CD_STATUS_DVD_REJECTED);
}

static int
scsi_cdrom_pre_execution_check(const uint8_t *cdb)
{
    int ready;

    if ((cdb[0] != 0x03) && (scsi_cd.cur_lun == SCSI_LUN_USE_CDB) && (cdb[1] & 0xe0)) {
        scsi_cdrom_invalid_lun(cdb[1] >> 5);
        return 0;
    }

    if (!(cmd_flags(cdb[0]) & IMPLEMENTED)) {
        scsi_cdrom_illegal_opcode(cdb[0]);
        return 0;
    }

    if (cmd_flags(cdb[0]) & SCSI_ONLY) {
        scsi_cdrom_illegal_opcode(cdb[0]);
        return 0;
    }

    if ((cdrom.cd_status == CD_STATUS_PLAYING) || (cdrom.cd_status == CD_STATUS_PAUSED))
        ready = 1;
    else if (cdrom.cd_status & CD_STATUS_TRANSITION) {
        if ((cdb[0] == 0x00) || (cdb[0] == 0x03))
            ready = 0;
        else {
            if (!(cmd_flags(cdb[0]) & ALLOW_UA))
                scsi_cdrom_insert();

            ready = is_ready();
        }
    } else
        ready = is_ready();

    if (!ready && (scsi_cd.unit_attention > 0))
        scsi_cd.unit_attention = 0;

    if (scsi_cd.unit_attention == 1) {
        if (!(cmd_flags(cdb[0]) & ALLOW_UA)) {
            scsi_cd.unit_attention++;
            scsi_cdrom_unit_attention();
            return 0;
        }
    } else if (scsi_cd.unit_attention == 2) {
        if (cdb[0] != 0x03)
            scsi_cd.unit_attention = 0;
    }

    if (cdb[0] != 0x03)
        scsi_cdrom_sense_clear();

    if (!ready && scsi_command_check_ready(cdb)) {
        scsi_cdrom_not_ready();
        return 0;
    }

    return 1;
}

static void
scsi_cdrom_rezero(void)
{
    cdrom.seek_diff    = scsi_cd.sector_pos; /* ABS() of an unsigned value */
    scsi_cd.sector_pos = scsi_cd.sector_len = 0;
    cdrom_seek(0, 0);
}

static int
scsi_cdrom_update_sector_flags(void)
{
    /* The sector size is 2048 (ATAPI's MODE SELECT has no block
       descriptor). */
    scsi_cd.sector_type  = 0x18;
    scsi_cd.sector_flags = 0x0010;
    return 0;
}

void
scsi_cdrom_reset(void)
{
    scsi_cdrom_rezero();
    ide_tf.status    = 0;
    scsi_cd.callback = 0;
    set_callback();
    ide_tf.phase           = 1;
    ide_tf.request_length  = 0xeb14;
    scsi_cd.packet_status  = PHASE_NONE;
    scsi_cd.unit_attention = 0xff;
    scsi_cd.cur_lun        = SCSI_LUN_USE_CDB;

    cdrom.sector_size = 2048;
    (void) scsi_cdrom_update_sector_flags();

    sense_key = sense_asc = sense_ascq = 0;
    scsi_cd.unit_attention = 0;
    set_info(0);
    cdrom.cd_status &= ~CD_STATUS_TRANSITION;
    cdrom.cached_sector = -1;
    scsi_cd.toc_cached  = 0;
    rs_stop();
}

static void
scsi_cdrom_request_sense(uint8_t alloc_length)
{
    if (alloc_length != 0) {
        vb_zero(0, alloc_length);
        for (int i = 0; i < alloc_length; i++)
            vb_w8(i, scsi_cd.sense[i]);
    }

    vb_w8(0, 0xf0);
    vb_w8(7, 0x0a);

    if ((sense_key > 0) && (cdrom.cd_status == CD_STATUS_PLAYING_COMPLETED)) {
        vb_w8(2, SENSE_ILLEGAL_REQUEST);
        vb_w8(12, ASC_AUDIO_PLAY_OPERATION);
        vb_w8(13, ASCQ_AUDIO_PLAY_OPERATION_COMPLETED);
    } else if ((sense_key == 0) &&
               ((cdrom.cd_status == CD_STATUS_PAUSED) ||
                ((cdrom.cd_status >= CD_STATUS_PLAYING) && (cdrom.cd_status != CD_STATUS_STOPPED)))) {
        vb_w8(2, SENSE_ILLEGAL_REQUEST);
        vb_w8(12, ASC_AUDIO_PLAY_OPERATION);
        vb_w8(13, (cdrom.cd_status == CD_STATUS_PLAYING) ? ASCQ_AUDIO_PLAY_OPERATION_IN_PROGRESS
                                                         : ASCQ_AUDIO_PLAY_OPERATION_PAUSED);
    } else if (scsi_cd.unit_attention && ((sense_key == 0) || (sense_key == 2))) {
        vb_w8(2, SENSE_UNIT_ATTENTION);
        vb_w8(12, ASC_MEDIUM_MAY_HAVE_CHANGED);
        vb_w8(13, 0);
    }

    if (vb_r8(2) == SENSE_UNIT_ATTENTION)
        scsi_cd.unit_attention = 0;

    if (cdrom.cd_status & CD_STATUS_TRANSITION)
        scsi_cdrom_insert();
}

void
scsi_cdrom_stop(void)
{
    cdrom_stop();
}

static void
scsi_cdrom_set_speed(const uint8_t *cdb)
{
    cdrom_stop();

    cdrom.cur_speed = (cdb[3] | (cdb[2] << 8)) / 176;
    if (cdrom.cur_speed < 1)
        cdrom.cur_speed = 1;
    else if (cdrom.cur_speed > cdrom.real_speed)
        cdrom.cur_speed = cdrom.real_speed;
    scsi_cdrom_command_complete();
}

static void
scsi_cdrom_cache_toc(void)
{
    if (!scsi_cd.toc_cached) {
        scsi_cd.toc_cached       = 1;
        cdrom.seek_diff          = cdrom.seek_pos + 150;
        scsi_cd.sector_pos       = -150;
        cdrom.seek_pos           = -150;
        scsi_cd.requested_blocks = 150;
        cdrom.cached_sector      = -1;
    }
}

static void
scsi_cdrom_one_sector_seek(void)
{
    if (!scsi_cd.was_cached) {
        cdrom.seek_diff          = 0;
        scsi_cd.requested_blocks = 1;
    }
}

static void
scsi_cdrom_media_access_complete(const int ret)
{
    scsi_cd.packet_status = (ret < 0) ? PHASE_ERROR : PHASE_COMPLETE;
    scsi_cd.callback      = US(20 * CDROM_TIME);
    set_callback();
}

void
scsi_cdrom_read(void)
{
    const int osl = scsi_cd.sector_len;
    const int ret = scsi_cdrom_read_blocks();

    cdrom.seek_diff = 0;

    if (ret > 0) {
        if (osl > 0)
            scsi_cdrom_set_period();
    } else
        scsi_cdrom_media_access_complete(ret);
}

static void
status_complete(void)
{
    scsi_cd.packet_status = PHASE_COMPLETE;
    scsi_cd.callback      = US(20 * CDROM_TIME);
    set_callback();
}

static void
padstr8(uint32_t pos, int size, const char *s)
{
    ide_padstr8(pos, size, s);
}

#define CD_VENDOR   "FP-486"
#define CD_MODEL    "86B_CD00"
#define CD_REVISION "1.00"

void
scsi_cdrom_command(const uint8_t *cdb)
{
    int      pos     = cdrom.seek_pos;
    uint32_t idx     = 0;
    int      ret     = 1;
    int      msf;
    int      len;
    int      max_len;
    int      used_len;
    int      alloc_length;
    int      size_idx;
    uint32_t feature;
    unsigned preamble_len;
    int      toc_format;

    scsi_cd.was_cached  = -1;
    scsi_cd.sectors_num = 1;

    ide_tf.error = 0;

    scsi_cd.packet_len  = 0;
    scsi_cd.request_pos = 0;

    scsi_cd.block_len = 0;

    memcpy(scsi_cd.current_cdb, cdb, 12);

    msf                      = cdb[1] & 2;
    scsi_cd.sector_len       = 0;
    scsi_cd.requested_blocks = 0;

    rs_stop();

    if (scsi_cdrom_pre_execution_check(cdb) == 0)
        return;

    if (cdb[0] != 0x03)
        scsi_cdrom_sense_clear();

    switch (scsi_cd.current_cdb[0]) {
        case 0x00: /* TEST UNIT READY */
            scsi_cdrom_command_complete();
            break;

        case 0x03: /* REQUEST SENSE */
            max_len = cdb[4];

            if (!max_len) {
                status_complete();
                break;
            }

            scsi_cdrom_buf_alloc(256);
            scsi_cdrom_request_sense(max_len);
            scsi_cdrom_data_command_finish(18, 18, cdb[4], 0);
            break;

        case 0xbb: /* SET SPEED */
            scsi_cdrom_set_speed(cdb);
            break;

        case 0xba: /* AUDIO SCAN */
            scsi_cd.was_cached = 0;

            if (!cdrom.path_set || (cdrom.cd_status <= CD_STATUS_DVD)) {
                scsi_cdrom_illegal_mode();
                break;
            }

            pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
            ret = cdrom_audio_scan(pos);

            cdrom.seek_diff    = scsi_cd.sector_pos - cdrom.seek_pos; /* ABS() of unsigned */
            scsi_cd.sector_pos = cdrom.seek_pos;

            if (ret)
                scsi_cdrom_command_complete();
            else
                scsi_cdrom_illegal_mode();
            break;

        case 0xbd: /* MECHANISM STATUS */
            len = (cdb[7] << 16) | (cdb[8] << 8) | cdb[9];

            scsi_cdrom_buf_alloc(8);

            vb_zero(0, 8);
            vb_w8(5, 1);

            scsi_cdrom_data_command_finish(8, 8, len, 0);
            break;

        case 0x43: /* READ TOC/PMA/ATIP */
            scsi_cd.was_cached = scsi_cd.toc_cached;

            max_len = (cdb[7] << 8) | cdb[8];

            scsi_cdrom_buf_alloc(65536);

            toc_format = cdb[2] & 0xf;

            if (toc_format == 0)
                toc_format = (cdb[9] >> 6) & 3;

            if (!cdrom.loaded)
                scsi_cdrom_not_ready();
            else if (toc_format < 3) {
                len = cdrom_read_toc(0, toc_format, cdb[6], msf, max_len);
                scsi_cdrom_cache_toc();
                scsi_cdrom_data_command_finish(len, len, len, 0);
            } else
                scsi_cdrom_invalid_field(toc_format);
            break;

        case 0xbc: /* PLAY CD: not early */
            scsi_cdrom_illegal_opcode(scsi_cd.current_cdb[0]);
            break;

        case 0x08: /* READ (6) */
        case 0x28: /* READ (10) */
        case 0xa8: /* READ (12) */
        case 0xb8: /* READ CD (old) */
        case 0xd5: /* READ CD MSF (old) */
        case 0xbe: /* READ CD */
        case 0xb9: /* READ CD MSF */
            scsi_cd.was_cached = 0;

            alloc_length = cdrom.sector_size;

            switch (scsi_cd.current_cdb[0]) {
                case 0x08:
                    scsi_cd.sector_len = cdb[4];
                    if (scsi_cd.sector_len == 0)
                        scsi_cd.sector_len = 256;
                    scsi_cd.sector_pos = ((((uint32_t) cdb[1]) & 0x1f) << 16) |
                                         (((uint32_t) cdb[2]) << 8) | ((uint32_t) cdb[3]);
                    if (cdrom_is_track_audio(scsi_cd.sector_pos, msf, scsi_cd.sector_type, 0x00)) {
                        scsi_cdrom_illegal_mode();
                        ret = 0;
                    }
                    break;
                case 0x28:
                    scsi_cd.sector_len = (cdb[7] << 8) | cdb[8];
                    scsi_cd.sector_pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) |
                                         (cdb[4] << 8) | cdb[5];
                    if (cdrom_is_track_audio(scsi_cd.sector_pos, msf, scsi_cd.sector_type, 0x00)) {
                        scsi_cdrom_illegal_mode();
                        ret = 0;
                    }
                    break;
                case 0xa8:
                    scsi_cd.sector_len = (((uint32_t) cdb[6]) << 24) | (((uint32_t) cdb[7]) << 16) |
                                         (((uint32_t) cdb[8]) << 8) | ((uint32_t) cdb[9]);
                    scsi_cd.sector_pos = (((uint32_t) cdb[2]) << 24) | (((uint32_t) cdb[3]) << 16) |
                                         (((uint32_t) cdb[4]) << 8) | ((uint32_t) cdb[5]);
                    if (cdrom_is_track_audio(scsi_cd.sector_pos, msf, scsi_cd.sector_type, 0x00)) {
                        scsi_cdrom_illegal_mode();
                        ret = 0;
                    }
                    break;
                case 0xd5:
                case 0xb9:
                    msf = 1;
                    /* fallthrough */
                default:
                    alloc_length = 2856;

                    if (msf) {
                        scsi_cd.sector_len = MSFtoLBA(cdb[6], cdb[7], cdb[8]);
                        scsi_cd.sector_pos = MSFtoLBA(cdb[3], cdb[4], cdb[5]);

                        scsi_cd.sector_len -= scsi_cd.sector_pos;
                        scsi_cd.sector_len++;
                    } else {
                        scsi_cd.sector_len = (cdb[6] << 16) | (cdb[7] << 8) | cdb[8];
                        scsi_cd.sector_pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) |
                                             (cdb[4] << 8) | cdb[5];
                    }

                    if (((cdb[9] & 0xf8) == 0x08) || ((cdb[9] == 0x00) && ((cdb[10] & 0x07) != 0x00))) {
                        scsi_cdrom_invalid_field(cdb[9]);
                        ret = 0;
                    } else if ((cdb[9] == 0x00) && ((cdb[10] & 0x07) == 0x00))
                        scsi_cd.sector_len = 0;
                    break;
            }

            if (ret) {
                if (scsi_cd.sector_len > 0) {
                    max_len                  = scsi_cd.sector_len;
                    scsi_cd.requested_blocks = max_len;

                    scsi_cd.packet_len = (uint32_t) max_len * alloc_length;
                    scsi_cdrom_buf_alloc(scsi_cd.packet_len);

                    cdrom.seek_diff = ABS((int) (pos - scsi_cd.sector_pos));
                    cdrom.seek_pos  = scsi_cd.sector_pos;

                    cdrom_stop();

                    scsi_cd.vendor_type = 0x00;

                    scsi_cd.block_len  = 0xffffffff;
                    scsi_cd.buffer_pos = 0x00000000;

                    ret          = scsi_cdrom_read_blocks();
                    alloc_length = scsi_cd.requested_blocks * scsi_cd.block_len;

                    if (ret > 0) {
                        scsi_cd.packet_len = alloc_length;
                        scsi_cdrom_data_command_finish(alloc_length, scsi_cd.block_len, alloc_length, 0);
                    } else {
                        scsi_cd.packet_status = (ret < 0) ? PHASE_ERROR : PHASE_COMPLETE;
                        scsi_cd.callback      = US(20 * CDROM_TIME);
                        set_callback();
                    }
                } else
                    status_complete();
            }
            break;

        case 0x44: /* READ HEADER */
            alloc_length = 2352;

            len                 = (cdb[7] << 8) | cdb[8];
            scsi_cd.sector_len  = 1;
            scsi_cd.sector_pos  = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
            scsi_cd.was_cached  = (cdrom.cached_sector == (int32_t) scsi_cd.sector_pos);

            if (len > 0) {
                max_len                  = 1;
                scsi_cd.requested_blocks = max_len;

                scsi_cd.packet_len = len;
                scsi_cdrom_buf_alloc(alloc_length);

                scsi_cdrom_one_sector_seek();

                cdrom_stop();

                scsi_cd.vendor_type = 0x00;

                scsi_cd.buffer_pos = 0x00000000;
                ret                = scsi_cdrom_read_blocks();

                if ((ret > 0) && (rs_need(scsi_cd.buffer_pos) < 0)) {
                    /* The card failed: as 86Box's read error. */
                    scsi_cdrom_circ_error();
                    ret = -1;
                }

                if (ret > 0) {
                    uint8_t header[4];

                    for (int i = 0; i < 4; i++)
                        header[i] = vb_r8(i);

                    vb_w8(0, header[3]);

                    if (cdb[1] & 0x02) {
                        vb_zero(1, 4);
                        vb_w8(5, header[0]);
                        vb_w8(6, header[1]);
                        vb_w8(7, header[2]);
                    } else {
                        vb_zero(1, 3);
                        uint32_t lba = ((header[0] * 60 * 75) + (header[1] * 75) + header[2]) - 150;
                        vb_w8(4, (lba >> 24) & 0xff);
                        vb_w8(5, (lba >> 16) & 0xff);
                        vb_w8(6, (lba >> 8) & 0xff);
                        vb_w8(7, lba & 0xff);
                    }

                    len = MIN(8, len);

                    rs_stop();
                    scsi_cdrom_data_command_finish(len, len, len, 0);
                } else {
                    scsi_cd.packet_status = (ret < 0) ? PHASE_ERROR : PHASE_COMPLETE;
                    scsi_cd.callback      = US(20 * CDROM_TIME);
                    set_callback();
                }
            } else
                status_complete();
            break;

        case 0x1a: /* MODE SENSE (6) */
        case 0x5a: /* MODE SENSE (10) */
            if (scsi_cd.current_cdb[0] == 0x1a) {
                len = cdb[4];
                scsi_cdrom_buf_alloc(256);
            } else {
                len = (cdb[8] | (cdb[7] << 8));
                scsi_cdrom_buf_alloc(65536);
            }

            if (!page_flag(cdb[2] & 0x3f))
                ret = 0;

            if (ret == 1) {
                vb_zero(0, len);
                alloc_length = len;

                if ((cdrom.cd_status == CD_STATUS_EMPTY) || (cdrom.cd_status == CD_STATUS_DVD_REJECTED))
                    max_len = 70;
                else if (cdrom.cd_status == CD_STATUS_DVD)
                    max_len = 65;
                else if (cdrom.cd_status == CD_STATUS_DATA_ONLY)
                    max_len = 1;
                else
                    max_len = 3;

                if (scsi_cd.current_cdb[0] == 0x1a) {
                    len = scsi_cdrom_mode_sense(4, cdb[2]);
                    len = MIN(len, alloc_length);
                    vb_w8(0, len - 1);
                    vb_w8(1, max_len);
                } else {
                    len = scsi_cdrom_mode_sense(8, cdb[2]);
                    len = MIN(len, alloc_length);
                    vb_w8(0, (len - 2) >> 8);
                    vb_w8(1, (len - 2) & 255);
                    vb_w8(2, max_len);
                }

                scsi_cdrom_data_command_finish(len, len, alloc_length, 0);
            } else
                scsi_cdrom_invalid_field(cdb[2]);
            break;

        case 0x15: /* MODE SELECT (6) */
        case 0x55: /* MODE SELECT (10) */
            if (scsi_cd.current_cdb[0] == 0x15) {
                len = cdb[4];
                scsi_cdrom_buf_alloc(256);
            } else {
                len = (cdb[7] << 8) | cdb[8];
                scsi_cdrom_buf_alloc(65536);
            }

            scsi_cd.total_length = len;
            scsi_cd.do_page_save = cdb[1] & 1;

            scsi_cdrom_data_command_finish(len, len, len, 1);
            break;

        case 0x46: /* GET CONFIGURATION */
            feature = (cdb[2] << 8) | cdb[3];
            max_len = (cdb[7] << 8) | cdb[8];

            if ((feature > 3) && (feature != 0x010) && (feature != 0x1d) && (feature != 0x01e) &&
                (feature != 0x01f) && (feature != 0x103))
                scsi_cdrom_invalid_field(feature);
            else {
                uint32_t b = 0;

                scsi_cdrom_buf_alloc(65536);
                vb_zero(0, max_len);

                if (is_ready()) {
                    /* A CD (DVDs are not supported). */
                    vb_w8(6, 0x00);
                    vb_w8(7, 0x08);
                    ret = 0;
                } else
                    ret = 2;

                alloc_length = 8;
                b += 8;

                if ((feature == 0) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 2, (0 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 1 * 4);

                    alloc_length += 4;
                    b += 4;

                    /* The CD-ROM profile. */
                    vb_w8(b + 0, 0x00);
                    vb_w8(b + 1, 0x08);
                    if (ret == 0)
                        vb_w8(b + 2, vb_r8(b + 2) | 1);

                    alloc_length += 4;
                    b += 4;
                }
                if ((feature == 1) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 1);
                    vb_w8(b + 2, (2 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 8);
                    vb_w8(b + 7, 2);
                    vb_w8(b + 8, 1);

                    alloc_length += 12;
                    b += 12;
                }
                if ((feature == 2) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 2);
                    vb_w8(b + 2, (1 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 4);
                    vb_w8(b + 4, 2);

                    alloc_length += 8;
                    b += 8;
                }
                if ((feature == 3) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 2);
                    vb_w8(b + 2, (0 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 4);
                    vb_w8(b + 4, 0x0d | 0x20);

                    alloc_length += 8;
                    b += 8;
                }
                if ((feature == 0x10) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 0x10);
                    vb_w8(b + 2, (0 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 8);
                    vb_w8(b + 6, 8);
                    vb_w8(b + 9, 0x10);

                    alloc_length += 12;
                    b += 12;
                }
                if ((feature == 0x1d) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 0x1d);
                    vb_w8(b + 2, (0 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 0);

                    alloc_length += 4;
                    b += 4;
                }
                if ((feature == 0x1e) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 1, 0x1e);
                    vb_w8(b + 2, (2 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 4);
                    vb_w8(b + 4, 0);

                    alloc_length += 8;
                    b += 8;
                }
                if ((feature == 0x103) || ((cdb[1] & 3) < 2)) {
                    vb_w8(b + 0, 1);
                    vb_w8(b + 1, 3);
                    vb_w8(b + 2, (0 << 2) | 0x02 | 0x01);
                    vb_w8(b + 3, 0);
                    vb_w8(b + 4, 7);
                    vb_w8(b + 6, 1);

                    alloc_length += 8;
                }

                vb_w8(0, ((alloc_length - 4) >> 24) & 0xff);
                vb_w8(1, ((alloc_length - 4) >> 16) & 0xff);
                vb_w8(2, ((alloc_length - 4) >> 8) & 0xff);
                vb_w8(3, (alloc_length - 4) & 0xff);

                alloc_length = MIN(alloc_length, max_len);

                scsi_cdrom_data_command_finish(alloc_length, alloc_length, alloc_length, 0);
            }
            break;

        case 0x4a: /* GET EVENT STATUS NOTIFICATION */
            scsi_cdrom_buf_alloc(8 + 4);

            if (cdb[1] & 0x01) {
                uint8_t notification_class = 0;

                if (cdb[4] & (1 << GESN_MEDIA)) {
                    notification_class |= GESN_MEDIA;

                    if ((cdrom.cd_status == CD_STATUS_EMPTY) || (cdrom.cd_status == CD_STATUS_DVD_REJECTED))
                        vb_w8(4, MEC_MEDIA_REMOVAL);
                    else
                        vb_w8(4, scsi_cd.unit_attention ? MEC_NEW_MEDIA : MEC_NO_CHANGE);
                    vb_w8(5, 1);
                    vb_w8(6, 0);
                    vb_w8(7, 0);
                    used_len = 8;
                } else {
                    notification_class = 0x80;
                    used_len           = 4;
                }
                /* gesn_event_header_t: len (little-endian), class, events. */
                vb_w8(0, (used_len - 4) & 0xff);
                vb_w8(1, 0);
                vb_w8(2, notification_class);
                vb_w8(3, 1 << GESN_MEDIA);

                scsi_cdrom_data_command_finish(used_len, used_len, used_len, 0);
            } else
                scsi_cdrom_invalid_field(cdb[1]);
            break;

        case 0x51: /* READ DISC INFORMATION */
            scsi_cd.was_cached = scsi_cd.toc_cached;

            max_len = (cdb[7] << 8) | cdb[8];

            scsi_cdrom_buf_alloc(65536);

            cdrom_read_disc_information(0);

            len = MIN(34, max_len);

            scsi_cdrom_cache_toc();

            scsi_cdrom_data_command_finish(len, len, len, 0);
            break;

        case 0x52: /* READ TRACK INFORMATION */
            scsi_cd.was_cached = scsi_cd.toc_cached;

            max_len = (cdb[7] << 8) | cdb[8];

            scsi_cdrom_buf_alloc(65536);

            ret = cdrom_read_track_information(cdb, 0);

            if (ret > 0) {
                len = ret;

                if (len > max_len) {
                    len = max_len;
                    vb_w8(0, ((max_len - 2) >> 8) & 0xff);
                    vb_w8(1, (max_len - 2) & 0xff);
                }

                scsi_cdrom_cache_toc();

                scsi_cdrom_data_command_finish(len, len, max_len, 0);
            } else
                scsi_cdrom_invalid_field(-ret);
            break;

        case 0x45: /* PLAY AUDIO (10) */
        case 0xa5: /* PLAY AUDIO (12) */
        case 0x47: /* PLAY AUDIO MSF */
        case 0x48: /* PLAY AUDIO TRACK INDEX */
        case 0x49: /* PLAY AUDIO TRACK RELATIVE (10) */
        case 0xa9: /* PLAY AUDIO TRACK RELATIVE (12) */
            len = 0;

            switch (scsi_cd.current_cdb[0]) {
                case 0x45:
                    msf = 0;
                    pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
                    len = (cdb[7] << 8) | cdb[8];
                    break;
                case 0xa5:
                    msf = 0;
                    pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
                    len = ((uint32_t) cdb[6] << 24) | (cdb[7] << 16) | (cdb[8] << 8) | cdb[9];
                    break;
                case 0x47:
                    msf = 1;
                    pos = (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
                    len = (cdb[6] << 16) | (cdb[7] << 8) | cdb[8];
                    break;
                case 0x48:
                    msf = 2;
                    if ((cdb[5] == 1) && (cdb[8] == 1)) {
                        pos = cdb[4];
                        len = cdb[7];
                    } else
                        ret = 0;
                    break;
                case 0x49:
                    msf = 0x100 | cdb[6];
                    pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
                    len = (cdb[7] << 8) | cdb[8];
                    break;
                default:
                    msf = 0x100 | cdb[10];
                    pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];
                    len = ((uint32_t) cdb[6] << 24) | (cdb[7] << 16) | (cdb[8] << 8) | cdb[9];
                    break;
            }

            if (ret && cdrom.path_set && (cdrom.cd_status > CD_STATUS_DVD)) {
                ret = cdrom_audio_play(pos, len, msf);

                scsi_cd.sector_pos = cdrom.seek_pos;
            } else
                ret = 0;

            if (ret)
                scsi_cdrom_command_complete();
            else
                scsi_cdrom_illegal_mode();
            break;

        case 0x42: /* READ SUB-CHANNEL */
            scsi_cd.was_cached = (cdrom.cached_sector != -1);

            max_len = (cdb[7] << 8) | cdb[8];
            msf     = (cdb[1] >> 1) & 1;

            scsi_cdrom_buf_alloc(128);

            if (cdb[3] > 3)
                scsi_cdrom_invalid_field(cdb[3]);
            else if ((cdb[3] != 3) && (cdb[6] != 0))
                scsi_cdrom_invalid_field(cdb[6]);
            else if (max_len <= 0)
                status_complete();
            else {
                if (!(cdb[2] & 0x40))
                    alloc_length = 4;
                else
                    switch (cdb[3]) {
                        case 0:
                            alloc_length = 4;
                            break;
                        case 1:
                            alloc_length = 16;
                            break;
                        default:
                            alloc_length = 24;
                            break;
                    }

                len = alloc_length;

                vb_zero(0, 128);

                if (alloc_length > 4) {
                    vb_w8(4, cdb[3]);
                    cdrom_get_current_subchannel(4, msf);

                    alloc_length = MIN(max_len, alloc_length);

                    vb_w8(3, (alloc_length - 4) & 0xff);
                    vb_w8(4, cdb[3]);
                }

                vb_w8(1, cdrom_get_current_status());

                scsi_cdrom_one_sector_seek();

                len = MIN(len, max_len);

                scsi_cdrom_data_command_finish(len, len, len, 0);
            }
            break;

        case 0xad: /* READ DVD STRUCTURE */
            alloc_length = (((uint32_t) cdb[8]) << 8) | ((uint32_t) cdb[9]);
            scsi_cdrom_buf_alloc(alloc_length);

            if (cdb[7] < 0xc0)
                scsi_cdrom_incompatible_format(cdb[7]);
            else {
                vb_zero(0, alloc_length);

                if (cdb[7] == 0xff) {
                    if (cdb[1] == 0) {
                        ret = cdrom_read_dvd_structure(0, cdb[7]);
                        vb_w8(0, ret >> 8);
                        vb_w8(1, ret & 0xff);
                        vb_w8(2, 0x00);
                        vb_w8(3, 0x00);

                        scsi_cdrom_data_command_finish(alloc_length, alloc_length, alloc_length, 0);
                    }
                    /* With cdb[1] != 0, 86Box leaves the command where it
                       is (the drive stays busy). */
                } else
                    scsi_cdrom_invalid_field(cdb[7]);
            }
            break;

        case 0x1b: /* START STOP UNIT */
            switch (cdb[4] & 3) {
                case 0:
                    scsi_cdrom_stop();
                    break;
                case 1:
                    scsi_cd.toc_cached = 0;
                    scsi_cdrom_cache_toc();
                    break;
                case 2:
                    scsi_cdrom_stop();
                    cdrom_eject();
                    scsi_cd.toc_cached = 0;
                    break;
                case 3:
                    cdrom_reload();
                    break;
                default:
                    break;
            }

            scsi_cdrom_command_complete();
            break;

        case 0x12: /* INQUIRY */
            max_len = (cdb[3] << 8) | cdb[4];

            scsi_cdrom_buf_alloc(65536);

            if (cdb[1] & 1) {
                preamble_len = 4;
                size_idx     = 3;

                if ((cdb[1] & 0xe0) || ((scsi_cd.cur_lun > 0x00) && (scsi_cd.cur_lun < 0xff)))
                    vb_w8(idx++, 0x7f);
                else
                    vb_w8(idx++, 0x05);

                vb_w8(idx++, cdb[2]);

                vb_w8(idx++, 0x00);
                vb_w8(idx++, 0x00);

                switch (cdb[2]) {
                    case 0x00:
                        vb_w8(idx++, 0x00);
                        vb_w8(idx++, 0x83);
                        break;
                    case 0x83:
                        if ((int) (idx + 24) > max_len) {
                            scsi_cdrom_data_phase_error(idx + 24);
                            scsi_cdrom_buf_free();
                            return;
                        }

                        vb_w8(idx++, 0x02);
                        vb_w8(idx++, 0x00);
                        vb_w8(idx++, 0x00);
                        vb_w8(idx++, 0x14);
                        padstr8(idx, 20, "53R141");
                        idx += 20;

                        if (idx + 72 > cdb[4])
                            goto atapi_out;

                        vb_w8(idx++, 0x02);
                        vb_w8(idx++, 0x01);
                        vb_w8(idx++, 0x00);
                        vb_w8(idx++, 34);

                        padstr8(idx, 8, CD_VENDOR);
                        idx += 8;

                        padstr8(idx, 16, CD_MODEL);
                        idx += 16;

                        padstr8(idx, 10, "53R141");
                        idx += 10;
                        break;

                    default:
                        scsi_cdrom_invalid_field(cdb[2]);
                        scsi_cdrom_buf_free();
                        return;
                }
            } else {
                preamble_len = 5;
                size_idx     = 4;

                vb_zero(0, 8);
                if ((cdb[1] & 0xe0) || ((scsi_cd.cur_lun > 0x00) && (scsi_cd.cur_lun < 0xff)))
                    vb_w8(0, 0x7f);
                else
                    vb_w8(0, 0x05);

                vb_w8(1, 0x80);
                vb_w8(2, 0x00);
                vb_w8(3, 0x21);
                vb_w8(6, 0x01);
                vb_w8(7, 0x20);

                padstr8(8, 8, CD_VENDOR);
                padstr8(16, 16, CD_MODEL);
                padstr8(32, 4, CD_REVISION);

                if (max_len == 96)
                    idx = 96;
                else
                    idx = 36;

                vb_w8(4, idx - 5);
            }

atapi_out:
            vb_w8(size_idx, idx - preamble_len);
            len = idx;

            len = MIN(len, max_len);

            scsi_cdrom_data_command_finish(len, len, max_len, 0);
            break;

        case 0x1e: /* PREVENT/ALLOW MEDIUM REMOVAL */
            scsi_cdrom_command_complete();
            break;

        case 0x4b: /* PAUSE/RESUME */
            cdrom_audio_pause_resume(cdb[8] & 0x01);
            scsi_cdrom_command_complete();
            break;

        case 0x0b: /* SEEK (6) */
        case 0x2b: /* SEEK (10) */
            scsi_cd.was_cached = 0;

            if (scsi_cd.current_cdb[0] == 0x0b)
                pos = (cdb[2] << 8) | cdb[3];
            else
                pos = ((uint32_t) cdb[2] << 24) | (cdb[3] << 16) | (cdb[4] << 8) | cdb[5];

            cdrom.seek_diff = ABS((int) (pos - cdrom.seek_pos));

            cdrom_stop();

            cdrom_seek(pos, 0);

            scsi_cd.sector_pos = cdrom.seek_pos;

            scsi_cdrom_command_complete();
            break;

        case 0x25: /* READ CD-ROM CAPACITY */
        {
            scsi_cd.was_cached = scsi_cd.toc_cached;

            scsi_cdrom_buf_alloc(8);

            /* The last sector of the disc: the lead-out's LBA minus one
               (86Box: its cdrom_capacity minus one). */
            const uint32_t last = cdrom.leadout - 1;
            vb_zero(0, 8);
            vb_w8(0, (last >> 24) & 0xff);
            vb_w8(1, (last >> 16) & 0xff);
            vb_w8(2, (last >> 8) & 0xff);
            vb_w8(3, last & 0xff);
            vb_w8(6, 8);
            len = 8;

            scsi_cdrom_cache_toc();

            scsi_cdrom_data_command_finish(len, len, len, 0);
            break;
        }

        case 0x4e: /* STOP PLAY/SCAN */
            if (cdrom.cd_status <= CD_STATUS_DVD) {
                scsi_cdrom_illegal_mode();
                break;
            }

            scsi_cdrom_stop();
            scsi_cdrom_command_complete();
            break;

        default:
            scsi_cdrom_illegal_opcode(scsi_cd.current_cdb[0]);
            break;
    }

    if ((scsi_cd.packet_status == PHASE_COMPLETE) || (scsi_cd.packet_status == PHASE_ERROR)) {
        scsi_cdrom_buf_free();
        rs_stop();
    }
}

void
scsi_cdrom_command_stop(void)
{
    scsi_cdrom_command_complete();
    scsi_cdrom_buf_free();
    rs_stop();
}

/* The command's second phase, for MODE SELECT. */
uint8_t
scsi_cdrom_phase_data_out(void)
{
    uint16_t pos;
    uint16_t param_list_len;
    uint8_t  error = 0;
    uint8_t  page;
    uint8_t  page_len;
    uint8_t  hdr_len;
    uint8_t  val;

    switch (scsi_cd.current_cdb[0]) {
        case 0x15:
        case 0x55:
            if (scsi_cd.current_cdb[0] == 0x55) {
                hdr_len        = 8;
                param_list_len = (scsi_cd.current_cdb[7] << 8) | scsi_cd.current_cdb[8];
            } else {
                hdr_len        = 4;
                param_list_len = scsi_cd.current_cdb[4];
            }

            /* block_desc_len is 0 on ATAPI. */
            pos = hdr_len;

            while (1) {
                if (pos >= param_list_len)
                    break;

                page     = vb_r8(pos) & 0x3f;
                page_len = vb_r8(pos + 1);

                pos += 2;

                if (page_len == 0)
                    continue;

                if (!page_flag(page)) {
                    error |= 1;
                    break;
                } else {
                    for (uint16_t i = 0; i < page_len; i++) {
                        const uint32_t at = ((uint32_t) page << 6) + i + 2;
                        const uint8_t  ch = page_table(pages_changeable, at);
                        val               = vb_r8(pos + i);
                        if (val != pages_saved[at]) {
                            if (ch)
                                pages_saved[at] = val;
                            else {
                                scsi_cdrom_invalid_field_pl(val);
                                error |= 1;
                                break;
                            }
                        }
                    }

                    if (error)
                        break;
                }

                pos += page_len;

                /* do_page_save: 86Box saves page 0Eh to a file. */

                if (pos >= scsi_cd.total_length)
                    break;
            }

            if (error) {
                scsi_cdrom_buf_free();
                scsi_cdrom_command_stop();
                return 0;
            }
            break;

        default:
            break;
    }

    scsi_cdrom_command_stop();
    return 1;
}

int
scsi_cdrom_get_max(int type)
{
    static const int8_t max[4] = { 4, 2, 2, 5 };

    return ((type >= 0) && (type <= 3)) ? max[type] : -1;
}

int
scsi_cdrom_get_timings(int type)
{
    switch (type) {
        case 0: /* TIMINGS_DMA */
            return 120;
        case 1: /* TIMINGS_PIO: max_pio 4 */
            return 240;
        case 2: /* TIMINGS_PIO_FC: pio_cyc_time[4] */
            return 120;
        default:
            return 0;
    }
}

/* IDENTIFY PACKET DEVICE */
void
scsi_cdrom_identify(void)
{
    ide_buffer[0] = 0x8000 | (5 << 8) | 0x80 | (2 << 5);
    ide_padstr(ide_buffer, 10, "", 20);
    ide_padstr(ide_buffer, 23, CD_REVISION, 8);
    ide_padstr(ide_buffer, 27, CD_MODEL, 40);

    ide_buffer[49]  = 0x200;
    ide_buffer[126] = 0xfffe;

    ide_buffer[71] = 30;
    ide_buffer[72] = 30;
    ide_buffer[80] = 0x7e;
    ide_buffer[81] = 0x19;
}

/* scsi_cdrom_drive_reset's ATAPI attach (after ide_atapi_attach) and
   scsi_cdrom_init. */
void
scsi_cdrom_init(void)
{
    memset(&scsi_cd, 0, sizeof(scsi_cd));
    scsi_cd.cur_lun     = SCSI_LUN_USE_CDB;
    scsi_cd.toc_cached  = 0;
    cdrom.cached_sector = -1;
    cdrom.sector_size   = 2048;
    (void) scsi_cdrom_update_sector_flags();

    /* scsi_cdrom_init */
    scsi_cdrom_reset();

    scsi_cd.requested_blocks = 1;
    scsi_cd.sense[0]         = 0xf0;
    scsi_cd.sense[7]         = 10;
    ide_tf.status            = 0;
    ide_tf.pos               = 0;
    scsi_cd.packet_status    = PHASE_NONE;
    sense_key = sense_asc = sense_ascq = 0;
    scsi_cd.unit_attention = 0;
    set_info(0);
    cdrom.cd_status &= ~CD_STATUS_TRANSITION;
    cdrom.cur_speed = cdrom.real_speed;
    scsi_cdrom_mode_sense_load();
}
