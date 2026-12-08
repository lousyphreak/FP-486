// FAT32 discovery and BIOS disk I/O for the QMTECH Wishbone SD controller.
// HDD.IMG is mounted here and served by the board's IDE drive (see ata.c);
// FDD.IMG is a BIOS drive of its own.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "block.h"
#include "fw/qmtech486.h"
#include "malloc.h"
#include "output.h"
#include "std/disk.h"
#include "string.h"
#include "util.h"
#include "x86.h"

enum {
    SD_CONTROL = 0x500, SD_LBA = 0x504, SD_COUNT = 0x508,
    SD_DATA = 0x50c, SD_LAST = 0x510,
    SD_READ_CARD = 1, SD_READ_IMAGE = 2, SD_MOUNT_IMAGE = 3, SD_WRITE_IMAGE = 4,
    SD_FLOPPY = 8,
    SD_READY = 1, SD_BUSY = 2, SD_READ_DATA = 4, SD_WRITE_DATA = 8,
    SD_MOUNTED = 16, SD_ERROR = 0xff00,
    SD_MAX_READ = 32,
    SD_SECTOR_WORDS = DISK_SECTOR_SIZE / sizeof(u32),
    FAT_ENTRIES_PER_SECTOR = SD_SECTOR_WORDS,
    FAT_MASK = 0x0fffffff, FAT_END = 0x0ffffff8,
};

struct qmtech_fat {
    u32 fat_start;
    u32 data_start;
    u32 cluster_sectors;
    u32 last_cluster;
    u32 sector[SD_SECTOR_WORDS];
};

static u32
qmtech_sd_wait(void)
{
    u32 status;
    do {
        status = inl(SD_CONTROL);
    } while (status & SD_BUSY);
    return status;
}

static u32
qmtech_sd_request(u32 command, u32 lba, u32 count)
{
    outl(lba, SD_LBA);
    outl(count, SD_COUNT);
    outl(command, SD_CONTROL);
    return qmtech_sd_wait();
}

static int
qmtech_read_card(struct qmtech_fat *fat, u32 lba)
{
    if (!(qmtech_sd_request(SD_READ_CARD, lba, 1) & SD_READ_DATA))
        return -1;
    insl(SD_DATA, fat->sector, SD_SECTOR_WORDS);
    return 0;
}

static u32
qmtech_cluster_lba(struct qmtech_fat *fat, u32 cluster)
{
    return fat->data_start + (cluster - 2) * fat->cluster_sectors;
}

// Load a FAT32 BPB from sector zero or the first FAT32 MBR partition.
static const char *
qmtech_fat_open(struct qmtech_fat *fat, u32 *root)
{
    u8 *bpb = (void *)fat->sector;
    u32 start = 0, partition_sectors = 0;
    if (qmtech_read_card(fat, 0))
        return "SD read failed";
    if (readw(bpb + 510) != MBR_SIGNATURE)
        return "FAT32 volume not found";
    if (readw(bpb + 11) != DISK_SECTOR_SIZE || readw(bpb + 17) != 0) {
        for (int offset = 446; offset < 510; offset += 16) {
            const u8 *entry = bpb + offset;
            if (entry[4] == 0x0b || entry[4] == 0x0c) {
                start = readl(entry + 8);
                partition_sectors = readl(entry + 12);
                break;
            }
        }
        if (!start || !partition_sectors)
            return "FAT32 volume not found";
        if (qmtech_read_card(fat, start))
            return "FAT32 boot sector read failed";
    }

    u32 reserved = readw(bpb + 14);
    u32 copies = bpb[16];
    u32 volume_sectors = readl(bpb + 32);
    u32 fat_sectors = readl(bpb + 36);
    u32 cluster_sectors = bpb[13];
    u32 active = (bpb[40] & 0x80) ? bpb[40] & 0x0f : 0;
    u64 data_offset = reserved + (u64)copies * fat_sectors;
    if (readw(bpb + 510) != MBR_SIGNATURE
        || readw(bpb + 11) != DISK_SECTOR_SIZE
        || readw(bpb + 17) || readw(bpb + 22)
        || !cluster_sectors || (cluster_sectors & (cluster_sectors - 1))
        || !reserved || !fat_sectors || active >= copies
        || (partition_sectors && volume_sectors > partition_sectors)
        || (u64)start + volume_sectors > (u64)inl(SD_LAST) + 1
        || data_offset >= volume_sectors)
        return "Invalid FAT32 volume";

    u32 clusters = (volume_sectors - (u32)data_offset) / cluster_sectors;
    if (clusters < 65525 || clusters + 1 > 0x0fffffef
        || (clusters + 1) / FAT_ENTRIES_PER_SECTOR >= fat_sectors)
        return "Invalid FAT32 cluster count";

    fat->fat_start = start + reserved + active * fat_sectors;
    fat->data_start = start + (u32)data_offset;
    fat->cluster_sectors = cluster_sectors;
    fat->last_cluster = clusters + 1;
    *root = readl(bpb + 44);
    return NULL;
}

static const char *
qmtech_find_image(struct qmtech_fat *fat, u32 root, const char *name,
                  u32 *first, u32 *bytes)
{
    for (u32 remaining = fat->last_cluster - 1; remaining; remaining--) {
        if (root < 2 || root > fat->last_cluster)
            break;
        u32 lba = qmtech_cluster_lba(fat, root);
        for (u32 s = 0; s < fat->cluster_sectors; s++) {
            if (qmtech_read_card(fat, lba + s))
                return "FAT32 directory read failed";
            for (const u8 *entry = (void *)fat->sector;
                 entry < (const u8 *)(fat->sector + SD_SECTOR_WORDS);
                 entry += 32) {
                if (!entry[0])
                    return "image not found";
                if ((entry[11] & 0x18) || memcmp(entry, name, 11))
                    continue;
                *first = ((u32)readw(entry + 20) << 16) | readw(entry + 26);
                *bytes = readl(entry + 28);
                return NULL;
            }
        }
        if (qmtech_read_card(fat, fat->fat_start + root / FAT_ENTRIES_PER_SECTOR))
            return "FAT32 directory chain read failed";
        root = fat->sector[root % FAT_ENTRIES_PER_SECTOR] & FAT_MASK;
        if (root >= FAT_END)
            return "image not found";
    }
    return "Invalid FAT32 directory chain";
}

static const char *
qmtech_mount_image(struct qmtech_fat *fat, u32 root, const char *name,
                   u32 slot, u32 *sectors)
{
    u32 first, bytes;
    const char *error = qmtech_find_image(fat, root, name, &first, &bytes);
    if (error)
        return error;
    if (!bytes || bytes % DISK_SECTOR_SIZE || first < 2 || first > fat->last_cluster)
        return "invalid image size or first cluster";

    *sectors = bytes / DISK_SECTOR_SIZE;
    if (slot == SD_FLOPPY && *sectors != 80 * 2 * 18)
        return "expected an 80-cylinder, 1.44 MB floppy image";
    u32 clusters = DIV_ROUND_UP(*sectors, fat->cluster_sectors);
    if (clusters > fat->last_cluster - first + 1)
        return "image extends beyond the FAT32 data area";

    // Check the FAT in batches while leaving image address translation to RTL.
    for (u32 cluster = first; clusters;) {
        u32 offset = cluster % FAT_ENTRIES_PER_SECTOR;
        u32 count = DIV_ROUND_UP(offset + clusters, FAT_ENTRIES_PER_SECTOR);
        count = count > SD_MAX_READ ? SD_MAX_READ : count;
        u32 lba = fat->fat_start + cluster / FAT_ENTRIES_PER_SECTOR;
        if (!(qmtech_sd_request(SD_READ_CARD, lba, count) & SD_READ_DATA))
            return "image allocation read failed";
        for (u32 i = 0; i < offset; i++)
            inl(SD_DATA);
        for (u32 i = offset; i < count * FAT_ENTRIES_PER_SECTOR; i++) {
            u32 next = inl(SD_DATA) & FAT_MASK;
            cluster++;
            if (!--clusters) {
                if (next < FAT_END)
                    return "invalid image chain length";
                break;
            }
            if (next != cluster)
                return "image is not contiguous";
        }
    }

    u32 status = qmtech_sd_request(SD_MOUNT_IMAGE | slot, qmtech_cluster_lba(fat, first),
                                   *sectors);
    return (status & SD_MOUNTED) ? NULL : "image mount failed";
}

static void
qmtech_register_image(struct qmtech_fat *fat, u32 root, const char *name,
                      const char *label, u32 slot)
{
    u32 sectors;
    const char *error = qmtech_mount_image(fat, root, name, slot, &sectors);
    if (error) {
        printf("%s: %s\n", label, error);
        return;
    }
    if (slot != SD_FLOPPY) {
        // The IDE drive takes whole 16-head, 63-sector cylinders.
        if (sectors < 16 * 63)
            printf("%s: too small for the IDE drive (%u sectors)\n", label, sectors);
        else
            printf("Mounted %s (%u sectors) as the IDE primary master\n", label, sectors);
        return;
    }
    struct drive_s *drive = malloc_fseg(sizeof(*drive));
    if (!drive) {
        warn_noalloc();
        return;
    }
    memset(drive, 0, sizeof(*drive));
    drive->type = DTYPE_QMTECH_SD;
    drive->blksize = DISK_SECTOR_SIZE;
    drive->sectors = sectors;
    drive->cntl_id = slot;
    drive->floppy_type = 4;
    drive->lchs = (struct chs_s){.head = 2, .cylinder = 80, .sector = 18};
    printf("Mounted %s (%u sectors)\n", label, sectors);
    boot_add_floppy(drive, label, 101);
}

void
qmtech_sd_setup(void)
{
    if (!(qmtech_sd_wait() & SD_READY)) {
        printf("SD card unavailable\n");
        return;
    }

    struct qmtech_fat fat;
    u32 root;
    const char *error = qmtech_fat_open(&fat, &root);
    if (error) {
        printf("%s\n", error);
        return;
    }
    qmtech_register_image(&fat, root, "HDD     IMG", "HDD.IMG", 0);
    qmtech_register_image(&fat, root, "FDD     IMG", "FDD.IMG", SD_FLOPPY);
}

int
qmtech_sd_process_op(struct disk_op_s *op)
{
    if (op->command != CMD_READ && op->command != CMD_WRITE)
        return default_process_op(op);
    if (op->lba >= op->drive_fl->sectors
        || op->count > op->drive_fl->sectors - op->lba)
        return DISK_RET_EADDRNOTFOUND;

    u32 *buf = op->buf_fl;
    u32 lba = op->lba;
    u32 slot = op->drive_fl->cntl_id;
    u16 total = op->count;
    op->count = 0;

    while (op->count < total) {
        if (op->command == CMD_READ) {
            u32 count = total - op->count;
            count = count > SD_MAX_READ ? SD_MAX_READ : count;
            if (!(qmtech_sd_request(SD_READ_IMAGE | slot, lba, count) & SD_READ_DATA))
                return DISK_RET_ECONTROLLER;
            insl(SD_DATA, buf, count * SD_SECTOR_WORDS);
            buf += count * SD_SECTOR_WORDS;
            lba += count;
            op->count += count;
        } else {
            if (!(qmtech_sd_request(SD_WRITE_IMAGE | slot, lba, 1) & SD_WRITE_DATA))
                return DISK_RET_ECONTROLLER;
            outsl(SD_DATA, buf, SD_SECTOR_WORDS);
            if (qmtech_sd_wait() & SD_ERROR)
                return DISK_RET_ECONTROLLER;
            buf += SD_SECTOR_WORDS;
            lba++;
            op->count++;
        }
    }
    return DISK_RET_SUCCESS;
}
