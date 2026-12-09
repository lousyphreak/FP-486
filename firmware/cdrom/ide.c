/* The secondary IDE channel with its ATAPI CD-ROM master and 86Box's ATAPI
 * shadow as the slave: src/disk/hdc_ide.c of 86Box v6.0 (commit
 * 4fef696a4eead1d55a28d6ac0e5bd2864e5454da), by Sarah Walker, Miran Grca and
 * the other 86Box authors, cut down to this configuration.
 *
 * Pruned, as they cannot happen here: hard disks, early ATAPI drives,
 * absent drives, force_ata3, the XT-IDE and MCA boards and the other bus
 * master IRQ modes. IDE board fields: bit32 = 1, a bus master is present.
 *
 * Differences: 86Box's ide->buffer (IDENTIFY data and the data of ATA
 * commands the drive aborts) is 128 KiB; here it is 512 bytes, which is all
 * any command fills: past it, reads return 0 and writes are dropped.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

#define IDE_TIME 10u /* microseconds */

#define WIN_NOP                0x00
#define WIN_SRST               0x08
#define WIN_RECAL              0x10
#define WIN_READ               0x20
#define WIN_READ_NORETRY       0x21
#define WIN_WRITE              0x30
#define WIN_WRITE_NORETRY      0x31
#define WIN_VERIFY             0x40
#define WIN_VERIFY_ONCE        0x41
#define WIN_FORMAT             0x50
#define WIN_SEEK               0x70
#define WIN_DRIVE_DIAGNOSTICS  0x90
#define WIN_SPECIFY            0x91
#define WIN_PACKETCMD          0xa0
#define WIN_PIDENTIFY          0xa1
#define WIN_READ_MULTIPLE      0xc4
#define WIN_WRITE_MULTIPLE     0xc5
#define WIN_SET_MULTIPLE_MODE  0xc6
#define WIN_READ_DMA           0xc8
#define WIN_READ_DMA_ALT       0xc9
#define WIN_WRITE_DMA          0xca
#define WIN_WRITE_DMA_ALT      0xcb
#define WIN_STANDBYNOW1        0xe0
#define WIN_IDLENOW1           0xe1
#define WIN_SETIDLE1           0xe3
#define WIN_CHECKPOWERMODE1    0xe5
#define WIN_SLEEP1             0xe6
#define WIN_IDENTIFY           0xec
#define WIN_SET_FEATURES       0xef
#define WIN_READ_NATIVE_MAX    0xf8

#define FEATURE_SET_TRANSFER_MODE      0x03
#define FEATURE_ENABLE_IRQ_OVERLAPPED  0x5d
#define FEATURE_ENABLE_IRQ_SERVICE     0x5e
#define FEATURE_DISABLE_REVERT         0x66
#define FEATURE_ENABLE_REVERT          0xcc
#define FEATURE_DISABLE_IRQ_OVERLAPPED 0xdd
#define FEATURE_DISABLE_IRQ_SERVICE    0xde

#define TYPE_PIO  0
#define TYPE_SDMA 1
#define TYPE_MDMA 2
#define TYPE_UDMA 3
#define TIMINGS_DMA    0
#define TIMINGS_PIO    1
#define TIMINGS_PIO_FC 2

ide_t       ide_drives[2];
ide_board_t ide_board;
ide_tf_t    ide_tf;
uint16_t    ide_buffer[256];

static void ide_atapi_callback(ide_t *ide);

#define IS_MASTER(ide) ((ide) == &ide_drives[0])

/* Nanoseconds per byte times two, per transfer mode (ide_get_xfer_time). */
uint64_t
ide_get_xfer_time(const ide_t *ide, uint32_t size)
{
    uint32_t hns = 600; /* 10/3 MB/s */

    switch (ide->mdma_mode & 0x300) {
        case 0x000: /* PIO */
            switch (ide->mdma_mode & 0xff) {
                case 0x01: hns = 600; break;
                case 0x02: hns = 383; break;
                case 0x04: hns = 240; break;
                case 0x08: hns = 180; break;
                case 0x10: hns = 120; break;
                default: break;
            }
            break;
        case 0x100: /* Single Word DMA */
            switch (ide->mdma_mode & 0xff) {
                case 0x01: hns = 960; break;
                case 0x02: hns = 480; break;
                case 0x04: hns = 240; break;
                default: break;
            }
            break;
        case 0x200: /* Multiword DMA */
            switch (ide->mdma_mode & 0xff) {
                case 0x01: hns = 480; break;
                case 0x02: hns = 150; break;
                case 0x04: hns = 120; break;
                default: break;
            }
            break;
        case 0x300: /* Ultra DMA */
            switch (ide->mdma_mode & 0xff) {
                case 0x01: hns = 120; break;
                case 0x02: hns = 80; break;
                case 0x04: hns = 60; break;
                case 0x08: hns = 45; break;
                case 0x10: hns = 30; break;
                case 0x20: hns = 20; break;
                default: break;
            }
            break;
        default:
            break;
    }

    return ((uint64_t) hns * size) >> 1;
}

uint32_t ide_irq_raises; /* ide_irq(, 1) calls: see host_wait */

static void
ide_irq_update(void)
{
    const ide_t *ide = &ide_drives[ide_board.cur_dev];
    uint8_t      set = !(ide_board.devctl & 2) && ide->irqstat;

    sff_bus_master_set_irq(set << 2);
}

static void
ide_irq(ide_t *ide, int set)
{
    ide->irqstat = set;

    if (set) {
        ide->service = 1;
        ide_irq_raises++;
    }

    if (ide->selected)
        ide_irq_update();
}
#define ide_irq_raise(ide) ide_irq((ide), 1)
#define ide_irq_lower(ide) ide_irq((ide), 0)

/* The status register's side effect, for main.c's host_wait. */
void
ide_irq_lower_selected(void)
{
    ide_irq_lower(&ide_drives[ide_board.cur_dev]);
}

/* INTRQ as the PIIX3 sees it: the selected drive's interrupt unless nIEN. */
int
ide_irq_line(void)
{
    return !(ide_board.devctl & 2) && ide_drives[ide_board.cur_dev].irqstat;
}

/* ide_padstr: a string in IDENTIFY words, bytes swapped, space padded. */
void
ide_padstr(uint16_t *buf, int word, const char *src, int len)
{
    uint8_t *str = (uint8_t *) &buf[word];

    for (int i = 0; i < len; i++) {
        int v;
        if (*src != '\0')
            v = *src++;
        else
            v = ' ';
        str[i ^ 1] = (uint8_t) v;
    }
}

/* ide_padstr8 into the data buffer at pos. */
void
ide_padstr8(uint32_t pos, int buf_size, const char *src)
{
    for (int i = 0; i < buf_size; i++) {
        if (*src != '\0')
            vb_w8(pos + i, (uint8_t) *src++);
        else
            vb_w8(pos + i, ' ');
    }
}

static int
ide_get_max(int type)
{
    return scsi_cdrom_get_max(type);
}

static int
ide_get_timings(int type)
{
    return scsi_cdrom_get_timings(type);
}

static void
ide_identify(ide_t *ide)
{
    int i, d, max_pio, max_sdma, max_mdma, max_udma;

    memset(ide_buffer, 0, 512);

    scsi_cdrom_identify();

    max_pio  = ide_get_max(TYPE_PIO);
    max_sdma = -1; /* REPORT_SDMA is not defined */
    max_mdma = ide_get_max(TYPE_MDMA);
    max_udma = ide_get_max(TYPE_UDMA);

    ide_buffer[48] |= 1; /* bit32: dword transfers supported */
    ide_buffer[51] = ((max_pio > 2) ? 2 : max_pio) << 8;
    ide_buffer[53] &= 0xfff9;
    ide_buffer[52] = ide_buffer[62] = ide_buffer[63] = ide_buffer[64] = 0x0000;
    ide_buffer[65] = ide_buffer[66] = ide_get_timings(TIMINGS_DMA);
    ide_buffer[67] = ide_buffer[68] = 0x0000;
    ide_buffer[88] = 0x0000;

    if (max_pio >= 3) {
        ide_buffer[49] |= 0x0c00;
        ide_buffer[53] |= 0x0002;
        ide_buffer[67] = ide_get_timings(TIMINGS_PIO_FC);
        ide_buffer[68] = ide_get_timings(TIMINGS_PIO_FC);
        for (i = 3; i <= max_pio; i++)
            ide_buffer[64] |= (1 << (i - 3));
    }
    if (max_sdma != -1) {
        for (i = 0; i <= max_sdma; i++)
            ide_buffer[62] |= (1 << i);
    }
    if (max_mdma != -1) {
        for (i = 0; i <= max_mdma; i++)
            ide_buffer[63] |= (1 << i);
    }
    if (max_udma != -1) {
        ide_buffer[53] |= 0x0004;
        for (i = 0; i <= max_udma; i++)
            ide_buffer[88] |= (1 << i);
        if (max_udma >= 4)
            ide_buffer[93] = 0x6000;
        /* Channel 2 (secondary master): device 0, and device 1 (the
           shadow) exists. */
        ide_buffer[93] |= 0x000b;
        ide_buffer[93] |= 0x0010;
    }

    if ((max_sdma != -1) || (max_mdma != -1) || (max_udma != -1)) {
        ide_buffer[49] |= 0x100;
        ide_buffer[52] = ide_get_timings(TIMINGS_DMA);
    }

    if ((max_mdma != -1) || (max_udma != -1)) {
        ide_buffer[65] = ide_get_timings(TIMINGS_DMA);
        ide_buffer[66] = ide_get_timings(TIMINGS_DMA);
    }

    if (ide->mdma_mode != -1) {
        d = (ide->mdma_mode & 0xff) << 8;
        if ((ide->mdma_mode & 0x300) == 0x100)
            ide_buffer[62] |= d;
        else if ((ide->mdma_mode & 0x300) == 0x200)
            ide_buffer[63] |= d;
        else if ((ide->mdma_mode & 0x300) == 0x300)
            ide_buffer[88] |= d;
    }
}

static void
ide_set_signature(ide_t *ide)
{
    ide->tf->sector   = 1;
    ide->tf->drvsel  &= 0xf0; /* head = 0 */
    ide->tf->secount  = 1;
    ide->tf->cylinder = 0xeb14;
}

static int
ide_set_features(ide_t *ide)
{
    uint8_t features      = ide->tf->cylprecomp;
    uint8_t features_data = ide->tf->secount;
    int     mode, submode, max, max_pio_submode;

    switch (features) {
        case FEATURE_SET_TRANSFER_MODE:
            mode    = (features_data >> 3);
            submode = features_data & 7;

            switch (mode) {
                case 0x00: /* PIO default */
                    max             = ide_get_max(TYPE_PIO);
                    max_pio_submode = (max >= 3) ? 1 : 0;
                    if (submode > max_pio_submode)
                        return 0;
                    ide->mdma_mode = (1 << max);
                    break;
                case 0x01: /* PIO mode */
                    max = ide_get_max(TYPE_PIO);
                    if (submode > max)
                        return 0;
                    ide->mdma_mode = (1 << submode);
                    break;
                case 0x02: /* Singleword DMA mode */
                    max = ide_get_max(TYPE_SDMA);
                    if (submode > max)
                        return 0;
                    ide->mdma_mode = (1 << submode) | 0x100;
                    break;
                case 0x04: /* Multiword DMA mode */
                    max = ide_get_max(TYPE_MDMA);
                    if (submode > max)
                        return 0;
                    ide->mdma_mode = (1 << submode) | 0x200;
                    break;
                case 0x08: /* Ultra DMA mode */
                    max = ide_get_max(TYPE_UDMA);
                    if (submode > max)
                        return 0;
                    ide->mdma_mode = (1 << submode) | 0x300;
                    break;
                default:
                    return 0;
            }
            break;

        case FEATURE_ENABLE_IRQ_OVERLAPPED:
        case FEATURE_ENABLE_IRQ_SERVICE:
        case FEATURE_DISABLE_IRQ_OVERLAPPED:
        case FEATURE_DISABLE_IRQ_SERVICE:
            max = ide_get_max(TYPE_MDMA);
            return max != -1;

        case FEATURE_DISABLE_REVERT:
        case FEATURE_ENABLE_REVERT:
            return 1;

        default:
            return 0;
    }

    return 1;
}

void
ide_set_callback(ide_t *ide, uint64_t ns)
{
    if (ns == 0)
        timer_stop(&ide->timer);
    else
        timer_on(&ide->timer, ns);
}

static void
ide_set_board_callback(uint64_t ns)
{
    if (ns == 0)
        timer_stop(&ide_board.timer);
    else
        timer_on(&ide_board.timer, ns);
}

static void
ide_atapi_command_bus(ide_t *ide)
{
    ide->tf->atastat = BUSY_STAT;
    ide->tf->phase   = 1;
    ide->tf->pos     = 0;
    scsi_cd.callback = US(1 * IDE_TIME);
    ide_set_callback(ide, scsi_cd.callback);
}

static void
ide_atapi_callback(ide_t *ide)
{
    int ret;

    switch (scsi_cd.packet_status) {
        default:
            ret = 0;
            break;

        case PHASE_IDLE:
            ret              = 0;
            ide->tf->pos     = 0;
            ide->tf->phase   = 1;
            ide->tf->atastat = READY_STAT | DRQ_STAT | (ide->tf->atastat & ERR_STAT);
            break;
        case PHASE_COMMAND:
            ret              = 1;
            ide->tf->atastat = BUSY_STAT | (ide->tf->atastat & ERR_STAT);
            scsi_cdrom_command(scsi_cd.atapi_cdb);
            if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                ide_atapi_callback(ide);
            break;
        case PHASE_COMPLETE:
        case PHASE_ERROR:
            ret              = 0;
            ide->tf->atastat = READY_STAT;
            if (scsi_cd.packet_status == PHASE_ERROR)
                ide->tf->atastat |= ERR_STAT;
            ide->tf->phase        = 3;
            scsi_cd.packet_status = PHASE_NONE;
            ide_irq_raise(ide);
            break;
        case PHASE_DATA_IN:
        case PHASE_DATA_OUT:
            ret              = 0;
            ide->tf->atastat = READY_STAT | DRQ_STAT | (ide->tf->atastat & ERR_STAT);
            ide->tf->phase   = !(scsi_cd.packet_status & 0x01) << 1;
            ide_irq_raise(ide);
            break;
        case PHASE_DATA_IN_DMA:
            if (scsi_cd.block_len == 0) {
                ret = sff_bus_master_dma(0, scsi_cd.packet_len, 0, 0);

                /* Underrun. */
                if (ret == 1)
                    ret = 3;
            } else {
                rs_need(scsi_cd.buffer_pos);
                ret = sff_bus_master_dma(scsi_cd.buffer_pos - scsi_cd.block_len, scsi_cd.block_len,
                                         scsi_cd.sector_len * scsi_cd.block_len, 0);

                if (ret == 1) {
                    if (scsi_cd.sector_len == 0)
                        ret = 3;
                    else
                        scsi_cdrom_read();
                }
            }

            switch (ret) {
                default:
                    break;
                case 0:
                    scsi_cdrom_bus_master_error();
                    break;
                case 2:
                    ide_atapi_command_bus(ide);
                    break;
                case 3:
                    /* Reached EOT - terminate the command as there's nothing
                       more to transfer. */
                    scsi_cd.packet_status = PHASE_COMPLETE;
                    scsi_cd.callback      = 0;
                    scsi_cdrom_command_stop();
                    /* fallthrough */
                case 1:
                    if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                        ide_atapi_callback(ide);
                    break;
            }
            break;
        case PHASE_DATA_OUT_DMA:
            if (scsi_cd.block_len == 0) {
                ret = sff_bus_master_dma(0, scsi_cd.packet_len, 0, 1);

                /* Underrun. */
                if (ret == 1)
                    ret = 3;
            } else {
                /* No command writes blocks to the drive. */
                ret = sff_bus_master_dma(scsi_cd.buffer_pos, scsi_cd.block_len,
                                         scsi_cd.sector_len * scsi_cd.block_len, 1);
                if ((ret == 1) && (scsi_cd.sector_len == 0))
                    ret = 3;
            }

            switch (ret) {
                default:
                    break;
                case 0:
                    scsi_cdrom_bus_master_error();
                    break;
                case 2:
                    ide_atapi_command_bus(ide);
                    break;
                case 3:
                    scsi_cd.packet_status = PHASE_COMPLETE;
                    scsi_cd.callback      = 0;
                    (void) scsi_cdrom_phase_data_out();
                    /* fallthrough */
                case 1:
                    if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                        ide_atapi_callback(ide);
                    break;
            }
            break;
    }
    (void) ret;
}

/* This is the general ATAPI PIO request function. */
static void
ide_atapi_pio_request(ide_t *ide, uint8_t out)
{
    int left = 0;

    ide_irq_lower(ide);

    ide->tf->atastat = BSY_STAT;

    if (ide->tf->pos >= scsi_cd.packet_len) {
        ide->tf->pos = scsi_cd.request_pos = 0;

        if (scsi_cd.block_len == 0) {
            if (out)
                scsi_cdrom_phase_data_out();
            else
                scsi_cdrom_command_stop();

            if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                ide_atapi_callback(ide);
        }
    } else {
        left = 1;

        /* If less than (packet length) bytes are remaining, update packet
           length accordingly. */
        if ((scsi_cd.packet_len - ide->tf->pos) < (scsi_cd.max_transfer_len)) {
            scsi_cd.max_transfer_len = scsi_cd.packet_len - ide->tf->pos;
            /* Also update the request length so the host knows how many
               bytes to transfer. */
            ide->tf->request_length = scsi_cd.max_transfer_len;
        }

        scsi_cd.packet_status = PHASE_DATA_IN | out;

        if (scsi_cd.block_len == 0) {
            ide_atapi_callback(ide);
            ide_set_callback(ide, 0);
        }

        scsi_cd.request_pos = 0;
    }

    if (scsi_cd.block_len != 0) {
        if (out) {
            /* ide->write is NULL for the CD-ROM. */
            if (scsi_cd.sector_len == 0) {
                if (left) {
                    ide_atapi_callback(ide);
                    ide_set_callback(ide, 0);
                } else {
                    (void) scsi_cdrom_phase_data_out();

                    if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                        ide_atapi_callback(ide);
                }
            }
        } else {
            if (scsi_cd.sector_len == 0) {
                if (left) {
                    ide_atapi_callback(ide);
                    ide_set_callback(ide, 0);
                } else {
                    scsi_cdrom_command_stop();

                    if ((scsi_cd.packet_status == PHASE_COMPLETE) && (scsi_cd.callback == 0))
                        ide_atapi_callback(ide);
                }
            } else
                scsi_cdrom_read();
        }
    }
}

static uint16_t
ide_atapi_packet_read(ide_t *ide)
{
    uint16_t ret = 0;

    if (vb_present && (scsi_cd.packet_status == PHASE_DATA_IN)) {
        /* Make sure we return a 0 and don't attempt to read from the buffer
           if we're transferring bytes beyond it. */
        if (ide->tf->pos < scsi_cd.packet_len) {
            rs_need(ide->tf->pos + 2);
            ret = vb_r8(ide->tf->pos) | (vb_r8(ide->tf->pos + 1) << 8);
        }
        ide->tf->pos += 2;

        scsi_cd.request_pos += 2;

        if ((scsi_cd.request_pos >= scsi_cd.max_transfer_len) || (ide->tf->pos >= scsi_cd.packet_len)) {
            /* Time for a DRQ. */
            ide_atapi_pio_request(ide, 0);
        }
    }

    return ret;
}

static void
ide_atapi_packet_write(ide_t *ide, const uint16_t val)
{
    int to_cdb;

    if (scsi_cd.packet_status == PHASE_IDLE)
        to_cdb = 1;
    else if (vb_present)
        to_cdb = 0;
    else
        return;

    if (scsi_cd.packet_status != PHASE_DATA_IN) {
        if (to_cdb) {
            /* The packet goes to atapi_cdb[16]; pos is below 12 here. */
            scsi_cd.atapi_cdb[(ide->tf->pos & ~1) & 15]       = val & 0xff;
            scsi_cd.atapi_cdb[((ide->tf->pos & ~1) + 1) & 15] = val >> 8;
        } else {
            vb_w8(ide->tf->pos & ~1u, val & 0xff);
            vb_w8((ide->tf->pos & ~1u) + 1, val >> 8);
        }

        ide->tf->pos += 2;
        scsi_cd.request_pos += 2;

        if (scsi_cd.packet_status == PHASE_DATA_OUT) {
            if ((scsi_cd.request_pos >= scsi_cd.max_transfer_len) || (ide->tf->pos >= scsi_cd.packet_len)) {
                /* Time for a DRQ. */
                ide_atapi_pio_request(ide, 1);
            }
        } else if (scsi_cd.packet_status == PHASE_IDLE) {
            if (ide->tf->pos >= 12) {
                ide->tf->pos          = 0;
                ide->tf->atastat      = BSY_STAT;
                scsi_cd.packet_status = PHASE_COMMAND;
                ide_atapi_callback(ide);
            }
        }
    }
}

static void
ide_write_data(ide_t *ide, const uint16_t val)
{
    if (!(ide->type & IDE_SHADOW)) {
        if (ide->command == WIN_PACKETCMD)
            ide_atapi_packet_write(ide, val);
        else {
            if (ide->tf->pos < 512)
                ide_buffer[ide->tf->pos >> 1] = val;
            ide->tf->pos += 2;

            if (ide->tf->pos >= 512) {
                ide->tf->pos     = 0;
                ide->tf->atastat = BSY_STAT;
                /* hdd_timing_write() of the absent hard disk is 10 us
                   (86Box's stub for a drive with no image). */
                const uint64_t wait_time = US(10) + ide_get_xfer_time(ide, 512);
                if (ide->command == WIN_WRITE_MULTIPLE) {
                    /* speed_preset of the (absent) hard disk is 0. */
                    ide_callback(ide);
                } else
                    ide_set_callback(ide, wait_time);
            }
        }
    }
}

void
ide_writew(uint16_t addr, uint16_t val)
{
    ide_t *ide = &ide_drives[ide_board.cur_dev];

    addr &= 0x7;

    switch (addr) {
        case 0x0: /* Data */
            ide_write_data(ide, val);
            break;
        case 0x7:
            ide_writeb(addr, val & 0xff);
            break;
        default:
            ide_writeb(addr, val & 0xff);
            ide_writeb(addr + 1, (val >> 8) & 0xff);
            break;
    }
}

void
ide_writel(uint16_t addr, uint32_t val)
{
    ide_t *ide = &ide_drives[ide_board.cur_dev];

    addr &= 0x7;

    switch (addr) {
        case 0x0: /* Data */
            ide_write_data(ide, val & 0xffff);
            ide_write_data(ide, val >> 16);
            break;
        case 0x6:
        case 0x7:
            ide_writew(addr, val & 0xffff);
            break;
        default:
            ide_writew(addr, val & 0xffff);
            ide_writew(addr + 2, (val >> 16) & 0xffff);
            break;
    }
}

static void
dev_reset(ide_t *ide)
{
    ide_set_signature(ide);

    if (ide->type == IDE_ATAPI)
        scsi_cdrom_stop();
}

void
ide_write_devctl(uint16_t addr, uint8_t val)
{
    int     ch        = ide_board.cur_dev;
    ide_t  *ide       = &ide_drives[ch];
    ide_t  *ide_other = &ide_drives[ch ^ 1];
    uint8_t old;

    if (addr & 0x0001)
        return;

    ide_board.diag = 0;

    if ((val & 4) && !(ide_board.devctl & 4)) {
        /* Reset toggled from 0 to 1, initiate reset procedure. */
        if (ide->type == IDE_ATAPI)
            scsi_cd.callback = 0;
        ide_set_callback(ide, 0);
        ide_set_callback(ide_other, 0);

        /* We must set set the status to busy in reset mode or
           some 286 and 386 machines error out. */
        if (!(ch & 1)) {
            ide->tf->atastat       = BSY_STAT;
            ide->tf->error         = 1;
            ide_other->tf->atastat = BSY_STAT;
            ide_other->tf->error   = 1;
        }
    } else if (!(val & 4) && (ide_board.devctl & 4)) {
        /* Reset toggled from 1 to 0. */
        if (!(ch & 1)) {
            /* Device 0. */
            dev_reset(ide);
            ide->tf->atastat = BSY_STAT;
            ide->tf->error   = 1;

            /* Device 1. */
            dev_reset(ide_other);
            ide_other->tf->atastat = BSY_STAT;
            ide_other->tf->error   = 1;

            /* Fire the timer. */
            ide_board.diag = 0;
            ide->reset     = 1;
            ide_set_callback(ide, 0);
            ide_set_callback(ide_other, 0);
            ide_set_board_callback(1000400); /* 1 ms + 400 ns */
        } else {
            /* Currently active device is 1, simply reset the status and the
               active device. */
            dev_reset(ide);
            if (ide->type == IDE_ATAPI)
                ide->tf->atastat = 0;
            else
                ide->tf->atastat = DRDY_STAT | DSC_STAT;
            ide->tf->error       = 1;
            ide_other->tf->error = 1; /* Assert PDIAG-. */
            ide_board.cur_dev &= ~1;
            ch = ide_board.cur_dev;

            ide           = &ide_drives[ch];
            ide->selected = 1;

            ide_other           = &ide_drives[ch ^ 1];
            ide_other->selected = 0;
        }
    }

    old             = ide_board.devctl;
    ide_board.devctl = val;
    if (!(val & 0x02) && (old & 0x02))
        ide_irq_update();
}

static void
ide_reset_registers(ide_t *ide)
{
    ide->tf->atastat  = DRDY_STAT | DSC_STAT;
    ide->tf->error    = 1;
    ide->tf->secount  = 1;
    ide->tf->cylinder = 0xeb14;
    ide->tf->sector   = 1;
    ide->tf->drvsel  &= 0xf0;

    ide->reset = 0;

    if (ide->type == IDE_ATAPI)
        scsi_cd.callback = 0;

    ide_set_callback(ide, 0);
}

void
ide_writeb(uint16_t addr, uint8_t val)
{
    int    ch        = ide_board.cur_dev;
    ide_t *ide       = &ide_drives[ch];
    ide_t *ide_other = &ide_drives[ch ^ 1];
    int    bad       = 0;
    int    reset     = 0;
    int    prev      = ide->command;

    addr &= 0x7;

    switch (addr) {
        case 0x0: /* Data */
            ide_write_data(ide, val | (val << 8));
            break;

        case 0x1: /* Features */
            if (!(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide->tf->cylprecomp = val;
            if (!(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide_other->tf->cylprecomp = val;
            break;

        case 0x2: /* Sector count */
            if (!(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide->tf->secount = val;
            if (!(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide_other->tf->secount = val;
            break;

        case 0x3: /* Sector */
            if (!(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide->tf->sector = val;
            if (!(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide_other->tf->sector = val;
            break;

        case 0x4: /* Cylinder low */
            if (!(ide->type & IDE_SHADOW) && !(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide->tf->cylinder = (ide->tf->cylinder & 0xff00) | val;
            if (!(ide_other->type & IDE_SHADOW) && !(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide_other->tf->cylinder = (ide_other->tf->cylinder & 0xff00) | val;
            break;

        case 0x5: /* Cylinder high */
            if (!(ide->type & IDE_SHADOW) && !(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide->tf->cylinder = (ide->tf->cylinder & 0xff) | (val << 8);
            if (!(ide_other->type & IDE_SHADOW) && !(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                ide_other->tf->cylinder = (ide_other->tf->cylinder & 0xff) | (val << 8);
            break;

        case 0x6: /* Drive/Head */
            if (ch != ((val >> 4) & 1)) {
                if (!ide->reset && !ide_other->reset && ide->irqstat) {
                    ide_irq_lower(ide);
                    ide->irqstat = 1;
                }

                ide_board.cur_dev = (val >> 4) & 1;
                ch                = ide_board.cur_dev;

                ide           = &ide_drives[ch];
                ide->selected = 1;

                ide_other           = &ide_drives[ch ^ 1];
                ide_other->selected = 0;

                if (ide->reset || ide_other->reset) {
                    ide_reset_registers(ide);
                    ide_reset_registers(ide_other);

                    ide_set_board_callback(0);
                    reset = 1;
                } else
                    ide_irq_update();
            }

            if (!reset) {
                if (!(ide->tf->atastat & (BSY_STAT | DRQ_STAT)))
                    ide->tf->drvsel = val & 0xef;
                if (!(ide_other->tf->atastat & (BSY_STAT | DRQ_STAT)))
                    ide_other->tf->drvsel = val & 0xef;
            }
            break;

        case 0x7: /* Command register */
            if ((ide->tf->atastat & (BSY_STAT | DRQ_STAT)) &&
                ((val != WIN_SRST) || (ide->type != IDE_ATAPI)) &&
                ((val != WIN_VERIFY) || (prev != WIN_IDENTIFY)))
                break;

            if ((ide->type & IDE_SHADOW) && (val != WIN_DRIVE_DIAGNOSTICS))
                break;

            ide_irq_lower(ide);
            ide->command = val;

            ide->tf->error = 0;

            switch (val) {
                case WIN_RECAL ... 0x1f:
                case WIN_SEEK ... 0x7f:
                    if (ide->type == IDE_ATAPI)
                        ide->tf->atastat = DRDY_STAT;
                    else
                        ide->tf->atastat = READY_STAT | BSY_STAT;

                    if (ide->type == IDE_ATAPI)
                        scsi_cd.callback = US(100 * IDE_TIME);
                    ide_set_callback(ide, US(100 * IDE_TIME));
                    break;

                case WIN_SRST: /* ATAPI Device Reset */
                    if (ide->type == IDE_ATAPI) {
                        ide->tf->atastat = BSY_STAT;
                        scsi_cd.callback = US(100 * IDE_TIME);
                    } else
                        ide->tf->atastat = DRDY_STAT;

                    ide_set_callback(ide, US(100 * IDE_TIME));
                    break;

                case WIN_READ_MULTIPLE:
                case WIN_READ:
                case WIN_READ_NORETRY:
                case WIN_READ_DMA:
                case WIN_READ_DMA_ALT:
                    ide->tf->atastat = BSY_STAT;

                    if (ide->type == IDE_ATAPI)
                        scsi_cd.callback = US(200 * IDE_TIME);
                    ide_set_callback(ide, US(200 * IDE_TIME));
                    break;

                case WIN_WRITE_MULTIPLE:
                case WIN_WRITE:
                case WIN_WRITE_NORETRY:
                    ide->tf->atastat = DRQ_STAT | DSC_STAT | DRDY_STAT;
                    ide->tf->pos     = 0;
                    break;

                case WIN_WRITE_DMA:
                case WIN_WRITE_DMA_ALT:
                case WIN_VERIFY:
                case WIN_VERIFY_ONCE:
                case WIN_IDENTIFY:
                case WIN_SET_FEATURES:
                case WIN_READ_NATIVE_MAX:
                    ide->tf->atastat = BSY_STAT;

                    if (ide->type == IDE_ATAPI)
                        scsi_cd.callback = US(200 * IDE_TIME);

                    if ((val == WIN_IDENTIFY) || (val == WIN_SET_FEATURES))
                        ide_callback(ide);
                    else
                        ide_set_callback(ide, US(200 * IDE_TIME));
                    break;

                case WIN_FORMAT:
                    bad = 1;
                    break;

                case WIN_SPECIFY:
                    ide->tf->atastat = BSY_STAT;

                    if (ide->type == IDE_ATAPI)
                        scsi_cd.callback = US(30 * IDE_TIME);
                    ide_set_callback(ide, US(30 * IDE_TIME));
                    break;

                case WIN_DRIVE_DIAGNOSTICS:
                    ide_board.cur_dev &= ~1;
                    ide                 = &ide_drives[0];
                    ide->selected       = 1;
                    ide_other           = &ide_drives[1];
                    ide_other->selected = 0;

                    /* Device 0. */
                    dev_reset(ide);
                    ide->tf->atastat = BSY_STAT;
                    ide->tf->error   = 1;

                    /* Device 1. */
                    dev_reset(ide_other);
                    ide_other->tf->atastat = BSY_STAT;
                    ide_other->tf->error   = 1;

                    /* Fire the timer. */
                    ide_board.diag = 1;
                    ide->reset     = 1;
                    ide_set_callback(ide, 0);
                    ide_set_callback(ide_other, 0);
                    ide_set_board_callback(US(200 * IDE_TIME));
                    break;

                case WIN_PIDENTIFY:
                case WIN_SET_MULTIPLE_MODE:
                case WIN_NOP:
                case WIN_STANDBYNOW1:
                case WIN_IDLENOW1:
                case WIN_SETIDLE1:
                case WIN_CHECKPOWERMODE1:
                case WIN_SLEEP1:
                    ide->tf->atastat = BSY_STAT;
                    ide_callback(ide);
                    break;

                case WIN_PACKETCMD:
                    /* Skip the command callback wait, and process immediately. */
                    ide->tf->pos          = 0;
                    scsi_cd.packet_status = PHASE_IDLE;
                    ide->tf->secount      = 1;
                    ide->tf->atastat      = DRDY_STAT | DRQ_STAT;
                    break;

                default:
                    bad = 1;
                    break;
            }

            if (bad) {
                ide->tf->atastat = DRDY_STAT | ERR_STAT | DSC_STAT;
                ide->tf->error   = ABRT_ERR;
                ide_irq_raise(ide);
            }
            break;

        default:
            break;
    }
}

/* ide_next_sector with an ATAPI drive's geometry (cfg_spt = cfg_hpc = 0);
   in LBA mode only the invisible lba_addr moves. */
static void
ide_next_sector(ide_t *ide)
{
    uint32_t sector = ide->tf->sector;
    uint32_t head   = ide->tf->drvsel & 0x0f;

    if (ide->tf->drvsel & 0x40)
        return;

    sector++;
    if ((sector == 0) || (sector == 1)) {
        sector = 1;
        head++;
    }

    ide->tf->sector = sector & 0xff;
    ide->tf->drvsel = (ide->tf->drvsel & 0xf0) | (head & 0x0f);
}

static uint16_t
ide_read_data(ide_t *ide)
{
    uint16_t ret = 0x0000;

    if (ide->type & IDE_SHADOW)
        ret = 0xff7f;
    else if (ide->command == WIN_PACKETCMD)
        ret = ide_atapi_packet_read(ide);
    else {
        ret = (ide->tf->pos < 512) ? ide_buffer[ide->tf->pos >> 1] : 0;
        ide->tf->pos += 2;

        if (ide->tf->pos >= 512) {
            ide->tf->pos          = 0;
            ide->tf->atastat      = DRDY_STAT | DSC_STAT;
            scsi_cd.packet_status = PHASE_IDLE;

            if ((ide->command == WIN_READ) || (ide->command == WIN_READ_NORETRY) ||
                (ide->command == WIN_READ_MULTIPLE)) {
                ide->tf->secount--;

                if (ide->tf->secount) {
                    ide_next_sector(ide);
                    ide->tf->atastat = BSY_STAT | READY_STAT | DSC_STAT;
                    if (ide->command == WIN_READ_MULTIPLE)
                        ide_callback(ide);
                    else
                        ide_set_callback(ide, US(10) + ide_get_xfer_time(ide, 512));
                }
            }
        }
    }

    return ret;
}

static uint8_t
ide_status(ide_t *ide)
{
    uint8_t ret;

    if (ide->type & IDE_SHADOW)
        ret = 0x00;
    else {
        ret = ide->tf->atastat;
        ret = (ret & ~DSC_STAT) | (ide->service << 4);
    }

    return ret;
}

uint8_t
ide_readb(uint16_t addr)
{
    int     ch  = ide_board.cur_dev;
    ide_t  *ide = &ide_drives[ch];
    uint8_t ret = 0xff;

    switch (addr & 0x7) {
        case 0x0: /* Data */
            ret = ide_read_data(ide) & 0xff;
            break;
        case 0x1: /* Error */
            ret = ide->tf->error;
            break;
        case 0x2: /* Sector count */
            ret = ide->tf->secount;
            break;
        case 0x3: /* Sector */
            ret = ide->tf->sector;
            break;
        case 0x4: /* Cylinder low */
            if (ide->type == IDE_ATAPI_SHADOW)
                ret = 0x00;
            else
                ret = ide->tf->cylinder & 0xff;
            break;
        case 0x5: /* Cylinder high */
            if (ide->type == IDE_ATAPI_SHADOW)
                ret = 0x00;
            else
                ret = ide->tf->cylinder >> 8;
            break;
        case 0x6: /* Drive/Head */
            ret = ide->tf->drvsel | ((ch & 1) ? 0xb0 : 0xa0);
            break;
        case 0x7: /* Status */
            ide_irq(ide, 0);
            ret = ide_status(ide);
            break;
        default:
            break;
    }

    return ret;
}

uint8_t
ide_read_alt_status(uint16_t addr)
{
    uint8_t ret = 0xff;

    /* Reading the alternate status does *NOT* clear the IRQ. */
    if (!(addr & 0x0001))
        ret = ide_status(&ide_drives[ide_board.cur_dev]);

    return ret;
}

uint16_t
ide_readw(uint16_t addr)
{
    ide_t   *ide = &ide_drives[ide_board.cur_dev];
    uint16_t ret;

    switch (addr & 0x7) {
        default:
            ret = ide_readb(addr) | (ide_readb(addr + 1) << 8);
            break;
        case 0x0: /* Data */
            ret = ide_read_data(ide);
            break;
        case 0x7:
            ret = ide_readb(addr) | 0xff00;
            break;
    }

    return ret;
}

uint32_t
ide_readl(uint16_t addr)
{
    ide_t   *ide = &ide_drives[ide_board.cur_dev];
    uint32_t ret;

    switch (addr & 0x7) {
        case 0x0: /* Data */
            ret = ide_read_data(ide);
            ret |= ((uint32_t) ide_read_data(ide) << 16);
            break;
        case 0x6:
        case 0x7:
            ret = ide_readw(addr) | 0xffff0000;
            break;
        default:
            ret = ide_readw(addr) | ((uint32_t) ide_readw(addr + 2) << 16);
            break;
    }

    return ret;
}

void
ide_board_callback(void)
{
    ide_t *ide;

    ide_board.cur_dev &= ~1;

    /* Reset the devices in reverse so if there's a slave without a master,
       its copy of the master's task file gets reset first. */
    for (int i = 1; i >= 0; i--) {
        ide = &ide_drives[i];
        if (ide->type == IDE_ATAPI)
            ide->tf->atastat = 0;
        else
            ide->tf->atastat = DRDY_STAT | DSC_STAT;

        ide->reset = 0;
    }

    if (ide_board.diag)
        ide_board.diag = 0; /* no IRQ for a non-early ATAPI master */
}

static void
atapi_error_no_ready(ide_t *ide)
{
    ide->command     = 0;
    ide->tf->atastat = ERR_STAT | DSC_STAT;
    ide->tf->error   = ABRT_ERR;
    ide->tf->pos     = 0;

    ide_irq_raise(ide);
}

/* ide->timer's callback; only the master (the CD-ROM) ever arms it. */
void
ide_callback(ide_t *ide)
{
    uint8_t err = 0x00;

    if (!IS_MASTER(ide)) {
        /* The shadow never runs a command (86Box's ide_callback on it would
           abort whatever command byte it holds). */
        err = ABRT_ERR;
        goto out;
    }

    switch (ide->command) {
        case WIN_SEEK ... 0x7f:
        case WIN_RECAL ... 0x1f:
            atapi_error_no_ready(ide);
            break;

        case WIN_SRST: /* ATAPI Device Reset */
            ide->tf->error   = 1; /* Device passed */
            ide->tf->secount = 1;
            ide->tf->sector  = 1;

            ide_set_signature(ide);

            ide->tf->atastat = DRDY_STAT | DSC_STAT;
            scsi_cdrom_reset();
            ide->tf->atastat = 0;

            ide_irq_raise(ide);

            ide->service = 0;
            break;

        case WIN_NOP:
        case WIN_STANDBYNOW1:
        case WIN_IDLENOW1:
        case WIN_SETIDLE1:
            ide->tf->atastat = DRDY_STAT | DSC_STAT;
            ide_irq_raise(ide);
            break;

        case WIN_CHECKPOWERMODE1:
        case WIN_SLEEP1:
            ide->tf->secount = 0xff;
            ide->tf->atastat = DRDY_STAT | DSC_STAT;
            ide_irq_raise(ide);
            break;

        case WIN_READ:
        case WIN_READ_NORETRY:
            ide_set_signature(ide);
            err = ABRT_ERR;
            break;

        case WIN_PIDENTIFY:
            ide_identify(ide);
            ide->tf->pos     = 0;
            ide->tf->phase   = 2;
            ide->tf->error   = 0;
            ide->tf->atastat = DRQ_STAT | DRDY_STAT | DSC_STAT;
            ide_irq_raise(ide);
            break;

        case WIN_SET_FEATURES:
            if (!ide_set_features(ide))
                err = ABRT_ERR;
            else {
                ide->tf->atastat = DRDY_STAT | DSC_STAT;
                ide->tf->pos     = 0;
                ide_irq_raise(ide);
            }
            break;

        case WIN_IDENTIFY:
            ide_set_signature(ide);
            err = ABRT_ERR;
            break;

        case WIN_PACKETCMD:
            ide_atapi_callback(ide);
            break;

        /* READ DMA, READ MULTIPLE, WRITE (DMA, MULTIPLE), VERIFY, FORMAT,
           SPECIFY, SET MULTIPLE MODE, READ NATIVE MAX and the rest. */
        default:
            err = ABRT_ERR;
            break;
    }

out:
    if (err != 0x00) {
        ide->tf->atastat = DRDY_STAT | ERR_STAT | DSC_STAT;
        ide->tf->error   = err;
        ide->tf->pos     = 0;
        ide_irq_raise(ide);
    }
}

/* Can the hardware serve PIO data reads from the buffer (86Box's
   ide_atapi_packet_read without reaching the end of a DRQ block)? */
int
ide_pio_fast_ok(void)
{
    const ide_t *ide = &ide_drives[ide_board.cur_dev];

    return IS_MASTER(ide) && (ide->command == WIN_PACKETCMD) && vb_present &&
           (scsi_cd.packet_status == PHASE_DATA_IN);
}

/* The power-on state, in the order of 86Box's pc_reset_hard_init: the
   board's init (ide_zero of both drives), cdrom_hard_reset (the drive's
   attach, ide_atapi_attach, and scsi_cdrom_init), the controller's reset
   (ide_drive_reset of both drives; the slave becomes the master's shadow)
   and the two bus masters' sff_reset, each of which resets the drive. */
void
ide_init(void)
{
    memset(ide_drives, 0, sizeof(ide_drives));
    memset(&ide_board, 0, sizeof(ide_board));
    memset(&ide_tf, 0, sizeof(ide_tf));
    memset(ide_buffer, 0, sizeof(ide_buffer));

    /* ide_zero */
    ide_tf.atastat         = DRDY_STAT | DSC_STAT;
    ide_drives[0].tf       = &ide_tf;
    ide_drives[0].selected = 1;
    ide_drives[1].tf       = &ide_tf;

    /* ide_atapi_attach */
    ide_drives[0].type = IDE_ATAPI;
    ide_set_signature(&ide_drives[0]);
    ide_drives[0].mdma_mode = 1 << scsi_cdrom_get_max(TYPE_PIO);
    ide_tf.error            = 1;
    ide_tf.atastat          = 0;
    scsi_cdrom_init();

    /* ide_drive_reset(master) */
    ide_tf.atastat         = DRDY_STAT | DSC_STAT;
    ide_drives[0].service  = 0;
    ide_drives[0].selected = 1;
    timer_stop(&ide_drives[0].timer);
    ide_board.cur_dev = 0;
    timer_stop(&ide_board.timer);
    ide_set_signature(&ide_drives[0]);
    memset(ide_buffer, 0, sizeof(ide_buffer));

    /* ide_drive_reset(slave) */
    ide_drives[1].type     = IDE_ATAPI_SHADOW;
    ide_drives[1].service  = 0;
    ide_drives[1].selected = 0;
    timer_stop(&ide_drives[1].timer);
    ide_board.cur_dev = 0;
    timer_stop(&ide_board.timer);
    ide_set_signature(&ide_drives[1]);

    /* sff_reset of each channel's bus master */
    scsi_cdrom_reset();
    scsi_cdrom_reset();
}
