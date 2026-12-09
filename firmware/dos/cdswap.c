/* CDSWAP.EXE: changes the disc in the FP-486 board's CD-ROM drive to an image
 * on the SD card, as the BIOS mounts CD.CUE or CD.IMG at power-on.
 *
 *   CDSWAP                    list the .CUE and .ISO files in the card's root
 *   CDSWAP name               insert a disc: a cue sheet (.CUE) or an ISO
 *                             image (anything else), by its 8.3 or long name,
 *                             with a path on the card, \ or / separated
 *   CDSWAP /E                 eject: leave the drive empty
 *
 * The card is FAT32, as the BIOS needs it; every file of the disc must be
 * contiguous. A cue sheet's files are looked up in its directory. Drivers
 * see a media change (as with a real drive's tray) and read the new disc.
 * CD redirectors (SHSUCDX, MSCDEX) ask about one only every few seconds
 * and keep the old directory until then, so CDSWAP returns after three.
 * The cue sheet is parsed by the BIOS's own parser (qmtech_cue.h), with
 * the same subset of the format; the drive takes the same track list.
 *
 * Built with Open Watcom for 16-bit DOS, for a 386 or later.
 */
#include <ctype.h>
#include <malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned long u32;

#define CUE_U32 unsigned long
#define CUE_S32 long
#include "../seabios/src/hw/qmtech_cue.h"

enum {
    SD_CONTROL = 0x500, SD_LBA = 0x504, SD_COUNT = 0x508, SD_DATA = 0x50c, SD_LAST = 0x510,
    SD_READ_CARD = 1, SD_MOUNT_IMAGE = 3, SD_CDROM = 16,
    SD_READY = 1, SD_BUSY = 2, SD_READ_DATA = 4, SD_MOUNTED = 16,
    SD_MAX_READ = 32,
    CD_CONFIG = 0x560, CD_DATA = 0x564,
    CD_BEGIN = 1, CD_TRACK = 2, CD_INSERT = 3, CD_SUB = 4
};
#define CD_MAGIC  0x31304443UL
#define FAT_MASK  0x0fffffffUL
#define FAT_END   0x0ffffff8UL
#define MAX_CUE   60000U

/* 32-bit port I/O. */
u32 inl(u16 port);
#pragma aux inl = ".386" "in eax, dx" "mov edx, eax" "shr edx, 16" \
    parm [dx] value [dx ax] modify exact [ax dx];
void outl(u16 port, u32 value);
#pragma aux outl = ".386" "shl ecx, 16" "mov cx, bx" "mov eax, ecx" "out dx, eax" \
    parm [dx] [cx bx] modify exact [ax cx];

static u32 sector[128];
static struct {
    u32 fat_start, data_start, cluster_sectors, last_cluster;
} fat;
static struct cue_sheet sheet;

static u32 sd_request(u32 command, u32 lba, u32 count)
{
    u32 status;
    outl(SD_LBA, lba);
    outl(SD_COUNT, count);
    outl(SD_CONTROL, command);
    do
        status = inl(SD_CONTROL);
    while (status & SD_BUSY);
    return status;
}

static int read_card(u32 lba)
{
    int i;
    if (!(sd_request(SD_READ_CARD, lba, 1) & SD_READ_DATA))
        return -1;
    for (i = 0; i < 128; i++)
        sector[i] = inl(SD_DATA);
    return 0;
}

static u16 get16(const u8 *p) { return p[0] | (p[1] << 8); }
static u32 get32(const u8 *p) { return get16(p) | ((u32)get16(p + 2) << 16); }

static u32 cluster_lba(u32 cluster)
{
    return fat.data_start + (cluster - 2) * fat.cluster_sectors;
}

/* The FAT32 volume at sector 0 or in the first FAT32 MBR partition, as the
   BIOS finds it (qmtech_fat_open). Returns the root cluster, 0 on failure. */
static u32 fat_open(void)
{
    const u8 *bpb = (const u8 *)sector;
    u32 start = 0, part_sectors = 0, reserved, copies, volume, fat_sectors, data, clusters;
    unsigned cluster_sectors, active;
    int o;

    if (read_card(0) || get16(bpb + 510) != 0xaa55)
        return 0;
    if (get16(bpb + 11) != 512 || get16(bpb + 17) != 0) {
        for (o = 446; o < 510; o += 16)
            if (bpb[o + 4] == 0x0b || bpb[o + 4] == 0x0c) {
                start = get32(bpb + o + 8);
                part_sectors = get32(bpb + o + 12);
                break;
            }
        if (!start || !part_sectors || read_card(start))
            return 0;
    }
    reserved = get16(bpb + 14);
    copies = bpb[16];
    volume = get32(bpb + 32);
    fat_sectors = get32(bpb + 36);
    cluster_sectors = bpb[13];
    active = (bpb[40] & 0x80) ? bpb[40] & 0x0f : 0;
    data = reserved + copies * fat_sectors;
    if (get16(bpb + 510) != 0xaa55 || get16(bpb + 11) != 512 || get16(bpb + 17) || get16(bpb + 22)
        || !cluster_sectors || (cluster_sectors & (cluster_sectors - 1)) || !reserved || !fat_sectors
        || active >= copies || (part_sectors && volume > part_sectors)
        || start + volume > inl(SD_LAST) + 1 || data >= volume)
        return 0;
    clusters = (volume - data) / cluster_sectors;
    if (clusters < 65525UL || clusters + 1 > 0x0fffffefUL)
        return 0;
    fat.fat_start = start + reserved + active * fat_sectors;
    fat.data_start = start + data;
    fat.cluster_sectors = cluster_sectors;
    fat.last_cluster = clusters + 1;
    return get32(bpb + 44);
}

/* A directory entry with its long name (or its 8.3 name) and its 8.3 name
   as NAME.EXT. */
struct entry {
    char name[256], alias[13];
    u8 attr;
    u32 first, bytes;
};

/* Calls fn for each entry of the directory at cluster dir until it returns
   nonzero (then returns 1). 0 at the end, -1 on a read error. */
static int dir_walk(u32 dir, int (*fn)(const struct entry *, void *), void *ctx)
{
    static const u8 at[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    static struct entry e;
    static char lfn[256];
    int lfn_ok = 0, k, n;
    u8 lfn_sum = 0, sum;
    u32 remaining, s;
    const u8 *p;

    for (remaining = fat.last_cluster - 1; remaining; remaining--) {
        if (dir < 2 || dir > fat.last_cluster)
            return -1;
        for (s = 0; s < fat.cluster_sectors; s++) {
            if (read_card(cluster_lba(dir) + s))
                return -1;
            for (p = (const u8 *)sector; p < (const u8 *)(sector + 128); p += 32) {
                if (!p[0])
                    return 0;
                if (p[0] == 0xe5) {
                    lfn_ok = 0;
                    continue;
                }
                if (p[11] == 0x0f) {
                    int seq = p[0] & 0x1f;
                    if (p[0] & 0x40) {
                        memset(lfn, 0, sizeof(lfn));
                        lfn_ok = seq >= 1 && seq <= 20;
                        lfn_sum = p[13];
                    } else if (p[13] != lfn_sum)
                        lfn_ok = 0;
                    if (!lfn_ok || seq < 1 || seq > 20)
                        continue;
                    for (k = 0; k < 13; k++) {
                        u16 c = get16(p + at[k]);
                        int pos = (seq - 1) * 13 + k;
                        if (c && c != 0xffff && pos < 255)
                            lfn[pos] = c < 0x80 ? (char)c : 0x7f;
                    }
                    continue;
                }
                if (p[11] & 0x08) { /* volume label */
                    lfn_ok = 0;
                    continue;
                }
                for (sum = 0, k = 0; k < 11; k++)
                    sum = ((sum & 1) << 7) + (sum >> 1) + p[k];
                for (n = 0, k = 0; k < 8 && p[k] != ' '; k++)
                    e.alias[n++] = p[k];
                if (p[8] != ' ')
                    e.alias[n++] = '.';
                for (k = 8; k < 11 && p[k] != ' '; k++)
                    e.alias[n++] = p[k];
                e.alias[n] = 0;
                strcpy(e.name, lfn_ok && sum == lfn_sum ? lfn : e.alias);
                lfn_ok = 0;
                e.attr = p[11];
                e.first = ((u32)get16(p + 20) << 16) | get16(p + 26);
                e.bytes = get32(p + 28);
                if (fn(&e, ctx))
                    return 1;
            }
        }
        if (read_card(fat.fat_start + dir / 128))
            return -1;
        dir = sector[dir % 128] & FAT_MASK;
        if (dir >= FAT_END)
            return 0;
    }
    return -1;
}

struct lookup {
    const char *name;
    int len, dir;
    u32 first, bytes;
};

static int same(const char *a, const char *b, int len)
{
    int i;
    for (i = 0; i < len; i++)
        if (toupper((u8)a[i]) != toupper((u8)b[i]))
            return 0;
    return !b[len];
}

static int match(const struct entry *e, void *ctx)
{
    struct lookup *l = ctx;
    if ((!same(l->name, e->name, l->len) && !same(l->name, e->alias, l->len))
        || !!(e->attr & 0x10) != l->dir)
        return 0;
    l->first = e->first;
    l->bytes = e->bytes;
    return 1;
}

/* Finds path (\ or / separated) under the directory at cluster dir. The
   file's first cluster and size, and the cluster of the directory it is
   in, land in *first, *bytes and *parent. Returns an error or NULL. */
static const char *find(u32 dir, const char *path, u32 *first, u32 *bytes, u32 *parent)
{
    struct lookup l;
    int r;
    for (;;) {
        const char *sep = path;
        while (*sep && *sep != '\\' && *sep != '/')
            sep++;
        l.name = path;
        l.len = (int)(sep - path);
        l.dir = *sep != 0;
        if (!l.len)
            return "bad path";
        r = dir_walk(dir, match, &l);
        if (r < 0)
            return "card read failed";
        if (!r)
            return "not found";
        if (!l.dir) {
            *first = l.first;
            *bytes = l.bytes;
            *parent = dir;
            return NULL;
        }
        dir = l.first;
        path = sep + 1;
    }
}

/* A file's card sector; its clusters must be contiguous. */
static const char *contiguous(u32 first, u32 bytes, u32 *start)
{
    u32 clusters, cluster, next, loaded = 0xffffffffUL;
    if (!bytes || first < 2 || first > fat.last_cluster)
        return "empty file";
    clusters = ((bytes + 511) / 512 + fat.cluster_sectors - 1) / fat.cluster_sectors;
    if (clusters > fat.last_cluster - first + 1)
        return "file extends beyond the FAT32 data area";
    for (cluster = first; clusters; cluster++) {
        if (cluster / 128 != loaded) {
            loaded = cluster / 128;
            if (read_card(fat.fat_start + loaded))
                return "card read failed";
        }
        next = sector[cluster % 128] & FAT_MASK;
        if (!--clusters)
            return next >= FAT_END ? (*start = cluster_lba(first), NULL) : "invalid chain length";
        if (next != cluster + 1)
            return "file is not contiguous (copy it again to a defragmented card)";
    }
    return "empty file";
}

static int list(const struct entry *e, void *ctx)
{
    const char *dot = strrchr(e->name, '.');
    (void)ctx;
    if (!(e->attr & 0x10) && dot && (!stricmp(dot, ".CUE") || !stricmp(dot, ".ISO")))
        printf("  %s\n", e->name);
    return 0;
}

/* Three seconds, for the redirector to notice the change. */
static void settle(void)
{
    volatile u32 __far *ticks = (volatile u32 __far *)0x0040006cUL;
    u32 start = *ticks;
    while (*ticks - start < 55)
        ;
}

static void cd_word(u32 value)
{
    outl(CD_DATA, value);
}

static const char *insert(u32 root, const char *path)
{
    static const char iso_head[] = "FILE \"", iso_tail[] = "\" BINARY\nTRACK 01 MODE1/2048\nINDEX 01 00:00:00\n";
    static char iso[sizeof(iso_head) + CUE_NAME_LEN + sizeof(iso_tail)];
    u32 first, bytes, start, dir, sub = 0;
    const char *error, *leaf, *dot;
    char __far *text;
    int i, t;

    error = find(root, path, &first, &bytes, &dir);
    if (error)
        return error;
    error = contiguous(first, bytes, &start);
    if (error)
        return error;
    leaf = path + strlen(path);
    while (leaf > path && leaf[-1] != '\\' && leaf[-1] != '/')
        leaf--;
    dot = strrchr(leaf, '.');
    if (dot && !stricmp(dot, ".CUE")) {
        if (bytes > MAX_CUE)
            return "cue sheet too large";
        text = _fmalloc((unsigned)bytes + 1);
        if (!text)
            return "out of memory";
        for (i = 0; (u32)i * 512 < bytes; i++) {
            if (read_card(start + i)) {
                _ffree(text);
                return "card read failed";
            }
            _fmemcpy(text + i * 512, sector, bytes - (u32)i * 512 < 512 ? (unsigned)(bytes - (u32)i * 512) : 512);
        }
        error = cue_parse(&sheet, text, (unsigned)bytes);
        _ffree(text);
        if (error)
            return error;
    } else {
        if (strlen(leaf) >= CUE_NAME_LEN)
            return "name too long";
        sprintf(iso, "%s%s%s", iso_head, leaf, iso_tail);
        error = cue_parse(&sheet, iso, strlen(iso));
        if (error)
            return error;
    }
    for (i = 0; i < sheet.files; i++) {
        struct cue_file *f = &sheet.file[i];
        u32 in;
        error = find(dir, f->name, &first, &f->bytes, &in);
        if (!error)
            error = contiguous(first, f->bytes, &f->sector);
        if (error) {
            printf("%s: ", f->name);
            return error;
        }
    }
    error = cue_layout(&sheet);
    if (error)
        return error;
    /* CloneCD's subchannel data next to a single-file image. */
    if (sheet.files == 1) {
        static char name[CUE_NAME_LEN + 4];
        char *d;
        u32 in;
        strcpy(name, sheet.file[0].name);
        d = strrchr(name, '.');
        if (d) {
            strcpy(d, ".SUB");
            if (!find(dir, name, &first, &bytes, &in) && !contiguous(first, bytes, &start))
                sub = start;
        }
    }

    /* As the BIOS: the drive opens, reads the whole card (slot 2), takes
       the track list and closes. */
    outl(CD_CONFIG, CD_BEGIN);
    if (!(sd_request(SD_MOUNT_IMAGE | SD_CDROM, 0, inl(SD_LAST) + 1) & SD_MOUNTED))
        return "card mount failed";
    for (t = 0; t < sheet.tracks; t++) {
        const struct cue_track *ct = &sheet.track[t];
        const struct cue_file *f = &sheet.file[ct->idx[ct->idx[0].type == CUE_INDEX_NORMAL ? 0 : 1].file];
        outl(CD_CONFIG, CD_TRACK);
        cd_word((u32)ct->number | ((u32)ct->attr << 8) | ((u32)ct->mode << 16));
        cd_word(ct->sector_size);
        cd_word((u32)ct->index0);
        cd_word((u32)ct->index1);
        cd_word((u32)ct->data_lba);
        cd_word(f->sector);
        cd_word(ct->offset);
    }
    outl(CD_CONFIG, CD_SUB);
    cd_word(sub);
    outl(CD_CONFIG, CD_INSERT);
    cd_word((u32)sheet.leadout);
    printf("Inserted %s (%d track%s, %ld sectors%s)\n", leaf, sheet.tracks, sheet.tracks == 1 ? "" : "s",
           sheet.leadout, sub ? ", subchannel" : "");
    return NULL;
}

int main(int argc, char **argv)
{
    const char *error;
    u32 root;

    if (inl(CD_CONFIG) != CD_MAGIC) {
        printf("No FP-486 CD-ROM drive found.\n");
        return 1;
    }
    if (argc == 2 && (!stricmp(argv[1], "/E") || !stricmp(argv[1], "-E"))) {
        outl(CD_CONFIG, CD_BEGIN);
        settle();
        printf("Ejected: the drive is empty.\n");
        return 0;
    }
    if (argc > 2 || (argc == 2 && (argv[1][0] == '/' || argv[1][0] == '-'))) {
        printf("CDSWAP [name | /E]: insert a .CUE or ISO image from the SD card, or eject.\n");
        return 1;
    }
    if (!(inl(SD_CONTROL) & SD_READY) || !(root = fat_open())) {
        printf("The SD card's FAT32 volume is not readable.\n");
        return 1;
    }
    if (argc == 1) {
        printf("Disc images in the SD card's root:\n");
        if (dir_walk(root, list, NULL) < 0) {
            printf("Card read failed.\n");
            return 1;
        }
        printf("CDSWAP name inserts one, CDSWAP /E ejects.\n");
        return 0;
    }
    error = insert(root, argv[1]);
    if (!error)
        settle();
    if (error) {
        printf("%s: %s\n", argv[1], error);
        return 1;
    }
    return 0;
}
