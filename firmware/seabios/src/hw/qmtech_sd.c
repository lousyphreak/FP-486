// FAT32 discovery and BIOS disk I/O for the QMTECH Wishbone SD controller.
// HDD.IMG is mounted here and served by the board's IDE drive (see ata.c);
// FDD.IMG is served by the board's floppy controller (see floppy.c); CD.CUE
// or CD.ISO is the disc in the board's CD-ROM drive.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "block.h" // DISK_SECTOR_SIZE
#include "fw/qmtech486.h"
#include "malloc.h" // malloc_tmp
#include "output.h"
#include "std/disk.h"
#include "string.h"
#include "util.h"
#include "x86.h"

enum {
    SD_CONTROL = 0x500, SD_LBA = 0x504, SD_COUNT = 0x508,
    SD_DATA = 0x50c, SD_LAST = 0x510, SD_BOOT = 0x518,
    SD_READ_CARD = 1, SD_READ_IMAGE = 2, SD_MOUNT_IMAGE = 3, SD_WRITE_IMAGE = 4, SD_LOCK_SLOT = 7,
    SD_FLOPPY = 8, SD_CDROM = 16,
    SD_READY = 1, SD_BUSY = 2, SD_READ_DATA = 4, SD_WRITE_DATA = 8,
    SD_MOUNTED = 16, SD_ERROR = 0xff00,
    SD_MAX_READ = 32,
    SD_SECTOR_WORDS = DISK_SECTOR_SIZE / sizeof(u32),
    FAT_ENTRIES_PER_SECTOR = SD_SECTOR_WORDS,
    FAT_MASK = 0x0fffffff, FAT_END = 0x0ffffff8,
    // The CD-ROM drive's configuration ports (see firmware/cdrom).
    CD_CONFIG = 0x560, CD_DATA = 0x564, CD_MAGIC = 0x31304443,
    CD_BEGIN = 1, CD_TRACK = 2, CD_INSERT = 3, CD_SUB = 4,
    CD_MAX_CUE = 65536,
};

#include "qmtech_cue.h"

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

static char
qmtech_upper(char c)
{
    return c >= 'a' && c <= 'z' ? c - ('a' - 'A') : c;
}

// Whether two names are the same, either case.
static int
qmtech_same(const char *a, const char *b)
{
    for (; *a && qmtech_upper(*a) == qmtech_upper(*b); a++, b++)
        ;
    return qmtech_upper(*a) == qmtech_upper(*b);
}

// The 11-byte directory form of an 8.3 name; 0 if the name is not one.
static int
qmtech_short_name(const char *name, u8 *out)
{
    memset(out, ' ', 11);
    int n = 0;
    for (; *name && *name != '.'; name++) {
        if (n == 8)
            return 0;
        out[n++] = qmtech_upper(*name);
    }
    if (*name == '.')
        for (n = 8, name++; *name; name++) {
            if (n == 11 || *name == '.')
                return 0;
            out[n++] = qmtech_upper(*name);
        }
    return n != 0;
}

// Find a file (attr 0) or a directory (attr 0x10) in a directory by its
// 8.3 name or its long name (ASCII, either case).
static const char *
qmtech_find_file(struct qmtech_fat *fat, u32 root, const char *name, int attr,
                 u32 *first, u32 *bytes)
{
    u8 short_name[11];
    int is_short = qmtech_short_name(name, short_name);
    int name_len = strlen(name);
    char lfn[256];
    int lfn_ok = 0;
    u8 lfn_sum = 0;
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
                    return "not found";
                if (entry[0] == 0xe5) {
                    lfn_ok = 0;
                    continue;
                }
                if (entry[11] == 0x0f) {
                    // A long name piece: 13 UCS-2 characters, the last
                    // piece first.
                    static const u8 at[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                    int seq = entry[0] & 0x1f;
                    if (entry[0] & 0x40) {
                        memset(lfn, 0, sizeof(lfn));
                        lfn_ok = seq >= 1 && seq <= 20;
                        lfn_sum = entry[13];
                    } else if (entry[13] != lfn_sum)
                        lfn_ok = 0;
                    if (!lfn_ok || seq < 1 || seq > 20)
                        continue;
                    for (int k = 0; k < 13; k++) {
                        u16 c = entry[at[k]] | (entry[at[k] + 1] << 8);
                        int pos = (seq - 1) * 13 + k;
                        if (c == 0 || c == 0xffff || pos >= 255)
                            continue;
                        lfn[pos] = c < 0x80 ? c : 0x7f;
                    }
                    continue;
                }
                int match = 0;
                if ((entry[11] & 0x18) == attr) {
                    u8 sum = 0;
                    for (int k = 0; k < 11; k++)
                        sum = ((sum & 1) << 7) + (sum >> 1) + entry[k];
                    if (lfn_ok && sum == lfn_sum && (int)strlen(lfn) == name_len) {
                        match = 1;
                        for (int k = 0; k < name_len && match; k++)
                            match = qmtech_upper(lfn[k]) == qmtech_upper(name[k]);
                    }
                    if (is_short && !memcmp(entry, short_name, 11))
                        match = 1;
                }
                lfn_ok = 0;
                if (!match)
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
            return "not found";
    }
    return "Invalid FAT32 directory chain";
}

// Find a file by its path from the root, \ or / separated; *dir is the
// directory it is in.
static const char *
qmtech_find_path(struct qmtech_fat *fat, u32 root, const char *path,
                 u32 *first, u32 *bytes, u32 *dir)
{
    char part[CUE_NAME_LEN];
    for (;;) {
        int n = 0;
        for (; *path && *path != '\\' && *path != '/'; path++)
            if (n < sizeof(part) - 1)
                part[n++] = *path;
        part[n] = 0;
        const char *error = qmtech_find_file(fat, root, part, *path ? 0x10 : 0, first, bytes);
        if (error || !*path++) {
            *dir = root;
            return error;
        }
        root = *first;
    }
}

// Check that a file's clusters are contiguous; *sector is where it starts on
// the card.
static const char *
qmtech_check_file(struct qmtech_fat *fat, u32 first, u32 bytes, u32 *sector)
{
    if (!bytes || first < 2 || first > fat->last_cluster)
        return "empty file or invalid first cluster";
    u32 clusters = DIV_ROUND_UP(DIV_ROUND_UP(bytes, DISK_SECTOR_SIZE), fat->cluster_sectors);
    if (clusters > fat->last_cluster - first + 1)
        return "file extends beyond the FAT32 data area";

    // Check the FAT in batches while leaving address translation to RTL.
    for (u32 cluster = first; clusters;) {
        u32 offset = cluster % FAT_ENTRIES_PER_SECTOR;
        u32 count = DIV_ROUND_UP(offset + clusters, FAT_ENTRIES_PER_SECTOR);
        count = count > SD_MAX_READ ? SD_MAX_READ : count;
        u32 lba = fat->fat_start + cluster / FAT_ENTRIES_PER_SECTOR;
        if (!(qmtech_sd_request(SD_READ_CARD, lba, count) & SD_READ_DATA))
            return "allocation read failed";
        for (u32 i = 0; i < offset; i++)
            inl(SD_DATA);
        for (u32 i = offset; i < count * FAT_ENTRIES_PER_SECTOR; i++) {
            u32 next = inl(SD_DATA) & FAT_MASK;
            cluster++;
            if (!--clusters) {
                if (next < FAT_END)
                    return "invalid chain length";
                break;
            }
            if (next != cluster)
                return "file is not contiguous";
        }
    }
    *sector = qmtech_cluster_lba(fat, first);
    return NULL;
}

int QmtechFloppyType, QmtechBootFirst;

// The CMOS drive type for a floppy image: 720 KB, 1.44 MB or 2.88 MB 3.5".
static int
qmtech_floppy_type(u32 sectors)
{
    int type = find_floppy_type(sectors * DISK_SECTOR_SIZE);
    return type >= 3 && type <= 5 ? type : -1;
}

static const char *
qmtech_mount_image(struct qmtech_fat *fat, u32 root, const char *name,
                   u32 slot, u32 *sectors)
{
    u32 first, bytes, start, dir;
    const char *error = qmtech_find_path(fat, root, name, &first, &bytes, &dir);
    if (error)
        return error;
    if (bytes % DISK_SECTOR_SIZE)
        return "image size is not a multiple of 512 bytes";

    *sectors = bytes / DISK_SECTOR_SIZE;
    // The controller takes any size, but SeaBIOS needs a 3.5" drive type.
    if (slot == SD_FLOPPY && qmtech_floppy_type(*sectors) < 0)
        return "expected a 720 KB, 1.44 MB or 2.88 MB floppy image";
    error = qmtech_check_file(fat, first, bytes, &start);
    if (error)
        return error;

    u32 status = qmtech_sd_request(SD_MOUNT_IMAGE | slot, start, *sectors);
    return (status & SD_MOUNTED) ? NULL : "image mount failed";
}

// Read a contiguous file of up to max bytes into buf.
static const char *
qmtech_read_file(struct qmtech_fat *fat, u32 sector, u32 bytes, u8 *buf)
{
    for (u32 done = 0; done < bytes;) {
        u32 count = DIV_ROUND_UP(bytes - done, DISK_SECTOR_SIZE);
        count = count > SD_MAX_READ ? SD_MAX_READ : count;
        if (!(qmtech_sd_request(SD_READ_CARD, sector, count) & SD_READ_DATA))
            return "read failed";
        for (u32 i = 0; i < count * SD_SECTOR_WORDS; i++) {
            u32 word = inl(SD_DATA);
            for (int b = 0; b < 4; b++, done++)
                if (done < bytes)
                    buf[done] = word >> (8 * b);
        }
        sector += count;
    }
    return NULL;
}

static void
qmtech_cd_word(u32 value)
{
    outl(value, CD_DATA);
}

// Lay out the disc of CD.CUE (or of CD.ISO, an ISO image as a one-track
// sheet), find its files and give the CD-ROM drive the track list. Slot 2
// covers the disc's files (cue_extent), and the drive reads each file from
// its sector there.
static const char *
qmtech_cd_load(struct qmtech_fat *fat, u32 root, struct cue_sheet *cs, u32 *sub, u32 *sub_bytes,
               const char **disc)
{
    u32 first, bytes, sector, dir;
    const char *error, *path = *disc, *leaf, *dot = NULL;
    *sub = 0;
    *sub_bytes = 0;
    // The disc FP486.CFG names, else CD.CUE or CD.ISO in the root: a cue
    // sheet (.CUE) or an ISO image (any other name).
    if (!path)
        path = !qmtech_find_file(fat, root, "CD.CUE", 0, &first, &bytes) ? "CD.CUE" : "CD.ISO";
    error = qmtech_find_path(fat, root, path, &first, &bytes, &dir);
    if (error) {
        if (!*disc)
            return NULL;
        return error;
    }
    *disc = path;
    for (leaf = path; *path; path++)
        if (*path == '\\' || *path == '/')
            leaf = path + 1;
        else if (*path == '.')
            dot = path;
    if (dot > leaf && qmtech_same(dot, ".CUE")) {
        if (bytes > CD_MAX_CUE)
            return "cue sheet too large";
        error = qmtech_check_file(fat, first, bytes, &sector);
        if (error)
            return error;
        u8 *text = malloc_tmp(bytes);
        if (!text)
            return "out of memory";
        error = qmtech_read_file(fat, sector, bytes, text);
        if (!error)
            error = cue_parse(cs, (const char *)text, bytes);
        free(text);
    } else {
        char iso[CUE_NAME_LEN + 64];
        snprintf(iso, sizeof(iso), "FILE \"%s\" BINARY\nTRACK 01 MODE1/2048\nINDEX 01 00:00:00\n", leaf);
        error = cue_parse(cs, iso, strlen(iso));
    }
    if (error)
        return error;
    // The disc's files, in the sheet's directory.
    for (int i = 0; i < cs->files; i++) {
        struct cue_file *f = &cs->file[i];
        error = qmtech_find_file(fat, dir, f->name, 0, &first, &f->bytes);
        if (!error)
            error = qmtech_check_file(fat, first, f->bytes, &f->sector);
        if (error) {
            printf("%s: ", f->name);
            return error;
        }
    }
    error = cue_layout(cs);
    if (error)
        return error;

    // CloneCD's subchannel data next to a single-file image.
    if (cs->files == 1) {
        char name[CUE_NAME_LEN];
        strtcpy(name, cs->file[0].name, sizeof(name));
        char *dot = NULL;
        for (char *c = name; *c; c++)
            if (*c == '.')
                dot = c;
        if (dot && dot - name + 5 <= CUE_NAME_LEN) {
            strtcpy(dot, ".SUB", 5);
            if (!qmtech_find_file(fat, dir, name, 0, &first, &bytes)
                && !qmtech_check_file(fat, first, bytes, &sector)) {
                *sub = sector;
                *sub_bytes = bytes;
            }
        }
    }
    return NULL;
}

static void
qmtech_cd_setup(struct qmtech_fat *fat, u32 root, const char *path)
{
    if (inl(CD_CONFIG) != CD_MAGIC)
        return;
    outl(CD_BEGIN, CD_CONFIG);
    if (path && !*path)
        return;
    struct cue_sheet *cs = malloc_tmp(sizeof(*cs));
    if (!cs) {
        printf("CD-ROM: out of memory\n");
        return;
    }
    u32 sub, sub_bytes, base, count;
    const char *disc = path;
    const char *error = qmtech_cd_load(fat, root, cs, &sub, &sub_bytes, &disc);
    if (!error && disc)
        cue_extent(cs, &sub, sub_bytes, &base, &count);
    if (error)
        printf("%s: %s\n", disc, error);
    else if (!disc)
        printf("CD-ROM: no CD.CUE or CD.ISO\n");
    else if (!(qmtech_sd_request(SD_MOUNT_IMAGE | SD_CDROM, base, count) & SD_MOUNTED))
        printf("CD-ROM: card mount failed\n");
    else {
        for (int t = 0; t < cs->tracks; t++) {
            const struct cue_track *ct = &cs->track[t];
            const struct cue_file *f = &cs->file[ct->idx[ct->idx[0].type == CUE_INDEX_NORMAL ? 0 : 1].file];
            outl(CD_TRACK, CD_CONFIG);
            qmtech_cd_word(ct->number | (ct->attr << 8) | (ct->mode << 16));
            qmtech_cd_word(ct->sector_size);
            qmtech_cd_word(ct->index0);
            qmtech_cd_word(ct->index1);
            qmtech_cd_word(ct->data_lba);
            qmtech_cd_word(f->sector);
            qmtech_cd_word(ct->offset);
        }
        outl(CD_SUB, CD_CONFIG);
        qmtech_cd_word(sub);
        outl(CD_INSERT, CD_CONFIG);
        qmtech_cd_word(cs->leadout);
        printf("Mounted %s (%d track%s, %d sectors%s) in the CD-ROM drive\n", disc, cs->tracks,
               cs->tracks == 1 ? "" : "s", cs->leadout, sub ? ", subchannel" : "");
    }
    free(cs);
}

static void
qmtech_register_image(struct qmtech_fat *fat, u32 root, const char *label, u32 slot)
{
    u32 sectors;
    if (!*label)
        return;
    const char *error = qmtech_mount_image(fat, root, label, slot, &sectors);
    if (error) {
        printf("%s: %s\n", label, error);
        return;
    }
    if (slot == SD_FLOPPY) {
        QmtechFloppyType = qmtech_floppy_type(sectors);
        printf("Mounted %s (%u sectors) as floppy drive A\n", label, sectors);
    } else if (sectors < 16 * 63) {
        // The IDE drive takes whole 16-head, 63-sector cylinders.
        printf("%s: too small for the IDE drive (%u sectors)\n", label, sectors);
    } else {
        printf("Mounted %s (%u sectors) as the IDE primary master\n", label, sectors);
    }
}

// FP486.CFG in the card's root: lines of KEY=VALUE, ; starts a comment.
// HDD, FDD and CD name the images by their paths (an empty value: no image)
// and BOOT (HDD, FDD or CD) the device to boot first; WLAN_SSID and WLAN_KEY
// the network the Pico joins for the NIC. Other keys are the DOS tool's. Each
// value found replaces cfg[] (in keys[] order) with a pointer into the
// returned text, which the caller frees.
static char *
qmtech_cfg_trim(char *s, char *end)
{
    while (s < end && (*s == ' ' || *s == '\t'))
        s++;
    while (end > s && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r'))
        end--;
    *end = 0;
    return s;
}

static char *
qmtech_cfg_load(struct qmtech_fat *fat, u32 root, char **cfg)
{
    static const char *const keys[] = { "HDD", "FDD", "CD", "BOOT", "WLAN_SSID", "WLAN_KEY" };
    u32 first, bytes, sector, dir;
    if (qmtech_find_path(fat, root, "FP486.CFG", &first, &bytes, &dir))
        return NULL;
    char *text = bytes <= 4096 ? malloc_tmp(bytes + 1) : NULL;
    if (!text || qmtech_check_file(fat, first, bytes, &sector)
        || qmtech_read_file(fat, sector, bytes, (u8 *)text)) {
        printf("FP486.CFG: not read\n");
        free(text);
        return NULL;
    }
    text[bytes] = 0;
    for (char *line = text; *line;) {
        char *eol = line, *end = line, *eq = NULL;
        while (*eol && *eol != '\n')
            eol++;
        char *next = *eol ? eol + 1 : eol;
        for (; end < eol && *end != ';'; end++)
            if (*end == '=' && !eq)
                eq = end;
        if (eq) {
            char *key = qmtech_cfg_trim(line, eq), *value = qmtech_cfg_trim(eq + 1, end);
            for (int i = 0; i < 6; i++)
                if (qmtech_same(key, keys[i]))
                    cfg[i] = value;
        }
        line = next;
    }
    return text;
}

// The WLAN control channel (55Dh data, 55Eh control): CONNECT with the
// SSID and key, each a length and its bytes. The FPGA holds the command
// until the Pico link carries it; the Pico joins in the background and keeps
// an existing link to the same network. FP486 WLAN shows how it went.
#define QMTECH_WLAN_DATA 0x55d
#define QMTECH_WLAN_CONTROL 0x55e

static void
qmtech_wlan_string(const char *s, int max)
{
    int n = strlen(s);
    if (n > max)
        n = max;
    outb(n, QMTECH_WLAN_DATA);
    while (n--)
        outb(*s++, QMTECH_WLAN_DATA);
}

static void
qmtech_wlan_connect(const char *ssid, const char *key)
{
    if (!ssid || !*ssid)
        return;
    outb(1, QMTECH_WLAN_CONTROL);
    outb(2, QMTECH_WLAN_DATA);
    qmtech_wlan_string(ssid, 32);
    qmtech_wlan_string(key ? key : "", 64);
    outb(2, QMTECH_WLAN_CONTROL);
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
    char *cfg[6] = { "HDD.IMG", "FDD.IMG", NULL, NULL, NULL, NULL };
    char *text = qmtech_cfg_load(&fat, root, cfg);
    qmtech_register_image(&fat, root, cfg[0], 0);
    // The hard disk stays until the next reset: programs may change the
    // floppy and the CD, not the disk the system runs from.
    qmtech_sd_request(SD_LOCK_SLOT, 0, 0);
    qmtech_register_image(&fat, root, cfg[1], SD_FLOPPY);
    qmtech_cd_setup(&fat, root, cfg[2]);
    // The one-shot boot word wins over BOOT=, once.
    static const char *const boot[] = { "HDD", "FDD", "CD" };
    u32 once = inl(SD_BOOT);
    outl(0, SD_BOOT);
    for (int i = 0; i < 3 && cfg[3]; i++)
        if (qmtech_same(cfg[3], boot[i]))
            QmtechBootFirst = i + 1;
    if (once >= QMTECH_BOOT_HDD && once <= QMTECH_BOOT_CD)
        QmtechBootFirst = once;
    qmtech_wlan_connect(cfg[4], cfg[5]);
    free(text);
}

