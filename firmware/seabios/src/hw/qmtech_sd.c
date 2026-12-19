// FP-486 FAT32 card, configuration file and drive images.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "block.h"
#include "fw/qmtech486.h"
#include "hw/qmtech_fat.h"
#include "hw/qmtech_sd.h"
#include "hw/rtc.h"
#include "malloc.h"
#include "output.h"
#include "string.h"
#include "util.h"
#include "x86.h"
#include "qmtech_cue.h"

enum {
    SD_SECTOR_WORDS = DISK_SECTOR_SIZE / sizeof(u32),
    FAT_ENTRIES_PER_SECTOR = SD_SECTOR_WORDS,
    FAT_MASK = 0x0fffffff, FAT_END = 0x0ffffff8,
    CD_MAX_CUE = 65536,
};

static FATFS Card;
static char *Config;
static int ConfigChanged;
const char *QmtechCardError;
const char *QmtechMedia[SLOT_COUNT];
const char *const QmtechBootNames[] = { "HDD", "FDD", "CD", "HDD2" };
int QmtechFloppyType;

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

DSTATUS
disk_status(BYTE drive)
{
    return (qmtech_sd_wait() & SD_READY) ? 0 : STA_NOINIT;
}

DSTATUS
disk_initialize(BYTE drive)
{
    return disk_status(drive);
}

DRESULT
disk_read(BYTE drive, BYTE *buf, LBA_t lba, UINT count)
{
    while (count) {
        u32 n = count > SD_MAX_SECTORS ? SD_MAX_SECTORS : count;
        if (!(qmtech_sd_request(SD_READ_CARD, lba, n) & SD_READ_DATA))
            return RES_ERROR;
        insl(SD_DATA, (u32 *)buf, n * SD_SECTOR_WORDS);
        buf += n * DISK_SECTOR_SIZE;
        lba += n;
        count -= n;
    }
    return RES_OK;
}

DRESULT
disk_write(BYTE drive, const BYTE *buf, LBA_t lba, UINT count)
{
    while (count) {
        u32 n = count > SD_MAX_SECTORS ? SD_MAX_SECTORS : count;
        if (!(qmtech_sd_request(SD_WRITE_CARD, lba, n) & SD_WRITE_DATA))
            return RES_ERROR;
        outsl(SD_DATA, (u32 *)buf, n * SD_SECTOR_WORDS);
        if (qmtech_sd_wait() & 0xff00)
            return RES_ERROR;
        buf += n * DISK_SECTOR_SIZE;
        lba += n;
        count -= n;
    }
    return RES_OK;
}

DRESULT
disk_ioctl(BYTE drive, BYTE cmd, void *arg)
{
    // The last sector was acknowledged before disk_write returned.
    return cmd == CTRL_SYNC ? RES_OK : RES_PARERR;
}

static int
rtc_decimal(int reg)
{
    u8 b = rtc_read(reg);
    return (b >> 4) * 10 + (b & 15);
}

DWORD
get_fattime(void)
{
    rtc_updating();
    return ((20u + rtc_decimal(CMOS_RTC_YEAR)) << 25)
        | (rtc_decimal(CMOS_RTC_MONTH) << 21) | (rtc_decimal(CMOS_RTC_DAY_MONTH) << 16)
        | (rtc_decimal(CMOS_RTC_HOURS) << 11) | (rtc_decimal(CMOS_RTC_MINUTES) << 5)
        | (rtc_decimal(CMOS_RTC_SECONDS) >> 1);
}

static char
qmtech_upper(char c)
{
    if (c == '\\')
        return '/';
    return c >= 'a' && c <= 'z' ? c - ('a' - 'A') : c;
}

// Whether two names are the same, either case.
int
qmtech_same(const char *a, const char *b)
{
    for (; *a && qmtech_upper(*a) == qmtech_upper(*b); a++, b++)
        ;
    return qmtech_upper(*a) == qmtech_upper(*b);
}

// Keep bulk FAT reads for large images. The SD engine translates one
// contiguous extent, so every cluster must follow its predecessor.
const char *
qmtech_extent(const char *name, u32 *bytes, u32 *sector)
{
    FIL f;
    if (f_open(&f, name, FA_READ))
        return "file not found";
    u32 first = f.obj.sclust;
    *bytes = f_size(&f);
    f_close(&f);
    if (!*bytes || first < 2 || first >= Card.n_fatent)
        return "empty file or invalid first cluster";
    u32 clusters = DIV_ROUND_UP(((*bytes - 1) / DISK_SECTOR_SIZE + 1), Card.csize);
    if (clusters > Card.n_fatent - first)
        return "file extends beyond the FAT32 data area";
    for (u32 cluster = first; clusters;) {
        u32 offset = cluster % FAT_ENTRIES_PER_SECTOR;
        u32 count = DIV_ROUND_UP(offset + clusters, FAT_ENTRIES_PER_SECTOR);
        count = count > SD_MAX_SECTORS ? SD_MAX_SECTORS : count;
        u32 lba = Card.fatbase + cluster / FAT_ENTRIES_PER_SECTOR;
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
    *sector = Card.database + (first - 2) * Card.csize;
    return NULL;
}

const char *
qmtech_fs_error(int result)
{
    switch (result) {
    case FR_OK: return NULL;
    case FR_EXIST: return "Name already in use";
    case FR_INVALID_NAME: return "Invalid file name";
    case FR_NO_FILE: case FR_NO_PATH: return "File or directory not found";
    case FR_DENIED: return "Read-only, directory not empty or insufficient space";
    default: return "SD card operation failed";
    }
}

void
qmtech_card_info(char *buf, int length)
{
    FATFS *fs;
    DWORD clusters;
    if (QmtechCardError || f_getfree("", &clusters, &fs)) {
        strtcpy(buf, QmtechCardError ?: "Cannot read free space", length);
        return;
    }
    u32 hz = inl(SD_CLOCK);
    snprintf(buf, length, "%u MiB free / %u MiB   %u.%u MHz",
             (u32)(clusters * fs->csize) >> 11, (inl(SD_LAST) >> 11) + 1,
             hz / 1000000, hz / 100000 % 10);
}

const char *
qmtech_mounted(const char *path)
{
    FIL f;
    if (f_open(&f, path, FA_READ))
        return NULL;
    u32 start = Card.database + (f.obj.sclust - 2) * Card.csize;
    int empty = !f_size(&f);
    f_close(&f);
    for (int i = 0; i < SLOT_COUNT && !empty; i++) {
        qmtech_sd_request(SD_QUERY_SLOT | (i << 3), 0, 0);
        u32 base = inl(SD_LBA), count = inl(SD_COUNT);
        if (start - base < count || (count && QmtechMedia[i] && qmtech_same(path, QmtechMedia[i])))
            return QmtechBootNames[i];
    }
    return NULL;
}

// Retain the original lines, including comments and keys owned by the
// guest tools. Only replace the value of the last matching key.
static char *
qmtech_value(const char *key, char **end)
{
    char *value = NULL;
    for (char *p = Config; p && *p; ) {
        char *next = strchr(p, '\n');
        if (next)
            next++;
        while (*p == ' ' || *p == '\t')
            p++;
        const char *k = key;
        while (*k && qmtech_upper(*p) == *k)
            p++, k++;
        while (*p == ' ' || *p == '\t')
            p++;
        if (!*k && *p == '=') {
            p++;
            while (*p == ' ' || *p == '\t')
                p++;
            value = p;
            while (*p && *p != ';' && *p != '\n' && *p != '\r')
                p++;
            while (p > value && (p[-1] == ' ' || p[-1] == '\t'))
                p--;
            *end = p;
        }
        p = next;
    }
    return value;
}

int
qmtech_get(const char *key, char *dest, int size, const char *fallback)
{
    char *end, *v = qmtech_value(key, &end);
    if (!v) {
        strtcpy(dest, fallback, size);
        return 0;
    }
    int n = end - v < size ? end - v : size - 1;
    memcpy(dest, v, n);
    dest[n] = 0;
    return 1;
}

const char *
qmtech_set(const char *key, const char *value)
{
    if (QmtechCardError)
        return QmtechCardError;
    char *end, *v = qmtech_value(key, &end);
    int len = strlen(Config), n = strlen(value);
    if (v && end - v == n && !memcmp(v, value, n))
        return NULL;
    const char *sep = len && Config[len - 1] != '\n' ? "\r\n" : "";
    int change = v ? n - (end - v) : n + strlen(key) + strlen(sep) + 3;
    if (len + change > CFG_SIZE)
        return CFG_FILE " would exceed 4096 bytes";
    ConfigChanged = 1;
    if (v) {
        memmove(v + n, end, strlen(end) + 1);
        memcpy(v, value, n);
    } else {
        snprintf(Config + len, CFG_SIZE + 1 - len, "%s%s=%s\r\n", sep, key, value);
    }
    return NULL;
}

static const char *
qmtech_read_config(void)
{
    Config[0] = 0;
    FIL f;
    FRESULT r = f_open(&f, CFG_FILE, FA_READ);
    if (r == FR_NO_FILE)
        return NULL;
    if (r)
        return "Cannot open " CFG_FILE;
    UINT got;
    r = f_read(&f, Config, CFG_SIZE, &got);
    int ok = !r && got == f_size(&f);
    f_close(&f);
    Config[ok ? got : 0] = 0;
    return ok ? NULL : "Cannot read " CFG_FILE " (max 4096 bytes)";
}

static const char *
qmtech_load(void)
{
    if (inl(SD_CONTROL) == 0xffffffff || disk_status(0))
        return "SD card unavailable";
    if (f_mount(&Card, "", 1) || Card.fs_type != FS_FAT32)
        return "FAT32 volume not found";
    Config = malloc_tmp(CFG_SIZE + 1);
    if (!Config)
        return "out of memory";
    return qmtech_read_config();
}

// Write a fresh contiguous file as the guest tools do. Keep the old
// configuration until the new file has been flushed to the card.
const char *
qmtech_save(void)
{
    if (!ConfigChanged)
        return NULL;
    if (QmtechCardError)
        return QmtechCardError;
    FIL f;
    UINT n = strlen(Config), put;
    if (f_open(&f, "FP486.NEW", FA_WRITE | FA_CREATE_ALWAYS))
        return "Cannot create FP486.NEW";
    int failed = f_expand(&f, n, 1) || f_write(&f, Config, n, &put) || put != n;
    if (f_close(&f) || failed)
        return "Cannot write FP486.NEW";
    FRESULT r = f_unlink(CFG_FILE);
    if ((r != FR_OK && r != FR_NO_FILE) || f_rename("FP486.NEW", CFG_FILE))
        return "Could not replace " CFG_FILE;
    return NULL;
}

static const char *
qmtech_mount_image(const char *name, u32 slot, int ro)
{
    u32 start, bytes;
    const char *error = qmtech_extent(name, &bytes, &start);
    if (error)
        return error;
    if (bytes % DISK_SECTOR_SIZE)
        return "image size is not a multiple of 512 bytes";
    u32 sectors = bytes / DISK_SECTOR_SIZE;
    if (slot == SD_FLOPPY && qmtech_floppy_type(sectors) < 0)
        return "expected 720 KB, 1.44 MB or 2.88 MB";
    if (slot != SD_FLOPPY && sectors < 16 * 63)
        return "too small for the IDE drive";
    if (slot == (SLOT_HDD2 << 3)
        && (qmtech_sd_request(SD_QUERY_SLOT, 0, 0) & SD_MOUNTED) && inl(SD_LBA) == start)
        return "Image already mounted as primary master";
    if (!(qmtech_sd_request(SD_MOUNT_IMAGE | slot | (ro ? SD_READ_ONLY : 0), start, sectors) & SD_MOUNTED))
        return "image mount failed";
    if (slot == SD_FLOPPY)
        QmtechFloppyType = qmtech_floppy_type(sectors);
    return NULL;
}

static void
qmtech_cd_word(u32 value)
{
    outl(value, CD_DATA);
}

// Resolve track files relative to the cue sheet.
static const char *
qmtech_cd_load(const char *path, struct cue_sheet *cs, u32 *sub, u32 *sub_bytes)
{
    const char *leaf = path, *dot = NULL;
    for (const char *p = path; *p; p++)
        if (*p == '\\' || *p == '/')
            leaf = p + 1;
        else if (*p == '.')
            dot = p;
    const char *error;
    if (dot && dot > leaf && qmtech_same(dot, ".CUE")) {
        u32 bytes, sector;
        error = qmtech_extent(path, &bytes, &sector);
        if (error)
            return error;
        if (bytes > CD_MAX_CUE)
            return "cue sheet too large";
        u8 *text = malloc_tmp(ALIGN(bytes, DISK_SECTOR_SIZE));
        if (!text)
            return "out of memory";
        error = disk_read(0, text, sector, DIV_ROUND_UP(bytes, DISK_SECTOR_SIZE))
            ? "cue read failed" : cue_parse(cs, (const char *)text, bytes);
        free(text);
    } else {
        char iso[CUE_NAME_LEN + 64];
        snprintf(iso, sizeof(iso), "FILE \"%s\" BINARY\nTRACK 01 MODE1/2048\nINDEX 01 00:00:00\n", leaf);
        error = cue_parse(cs, iso, strlen(iso));
    }
    if (error)
        return error;
    char name[CFG_PATH + CUE_NAME_LEN];
    int prefix = leaf - path;
    memcpy(name, path, prefix);
    for (int i = 0; i < cs->files; i++) {
        struct cue_file *file = &cs->file[i];
        strtcpy(name + prefix, file->name, CUE_NAME_LEN);
        error = qmtech_extent(name, &file->bytes, &file->sector);
        if (error)
            return error;
    }
    error = cue_layout(cs);
    if (error)
        return error;

    // CloneCD subchannel data next to a single-file image.
    if (cs->files == 1) {
        char *ext = NULL;
        for (char *p = name + prefix; *p; p++)
            if (*p == '.')
                ext = p;
        if (ext && ext + 5 <= name + sizeof(name)) {
            strtcpy(ext, ".SUB", 5);
            if (qmtech_extent(name, sub_bytes, sub))
                *sub = *sub_bytes = 0;
        }
    }
    return NULL;
}

const char *
qmtech_cd_setup(const char *path, int mount)
{
    if (inl(CD_CONFIG) != CD_MAGIC)
        return "drive unavailable";
    if (mount)
        outl(CD_BEGIN, CD_CONFIG);
    if (!*path)
        return NULL;
    struct cue_sheet *cs = malloc_tmp(sizeof(*cs));
    if (!cs)
        return "out of memory";
    u32 sub = 0, sub_bytes = 0, base, count;
    const char *error = qmtech_cd_load(path, cs, &sub, &sub_bytes);
    if (!mount || error) {
        free(cs);
        return error;
    }
    cue_extent(cs, &sub, sub_bytes, &base, &count);
    if (!(qmtech_sd_request(SD_MOUNT_IMAGE | SD_CDROM, base, count) & SD_MOUNTED))
        error = "CD-ROM mount failed";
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
    }
    free(cs);
    return error;
}

static void
qmtech_wlan_string(const char *s, int max, u8 flags)
{
    int n = strlen(s);
    if (n > max)
        n = max;
    outb(n | flags, WLAN_DATA);
    while (n--)
        outb(*s++, WLAN_DATA);
}

void
qmtech_wlan_connect(const char *ssid, const char *key, const char *mode)
{
    if (!ssid || !*ssid)
        return;
    outb(1, WLAN_CONTROL);
    outb(2, WLAN_DATA);
    qmtech_wlan_string(ssid, 32, 0);
    qmtech_wlan_string(key ? key : "", 64, mode && qmtech_same(mode, "N") ? 0x80 : 0);
    outb(2, WLAN_CONTROL);
}

void
qmtech_startup_path(int slot, char *path)
{
    if (qmtech_get(QmtechBootNames[slot], path, CFG_PATH, "") || slot == SLOT_HDD2)
        return;
    const char *fallback = slot == SLOT_HDD ? "HDD.IMG" : slot == SLOT_FDD ? "FDD.IMG" :
        !f_stat("CD.CUE", NULL) ? "CD.CUE" : "CD.ISO";
    if (!f_stat(fallback, NULL))
        strtcpy(path, fallback, CFG_PATH);
}

void
qmtech_sd_setup(void)
{
    QmtechCardError = qmtech_load();
    if (QmtechCardError && !Config) {
        printf("%s\n", QmtechCardError);
        return;
    }
    char ro[5];
    qmtech_get("FDD_RO", ro, sizeof(ro), "Off");
    for (int i = 0; i < SLOT_COUNT; i++) {
        char path[CFG_PATH];
        qmtech_startup_path(i, path);
        const char *error = i == SLOT_CD ? qmtech_cd_setup(path, 1) :
            *path ? qmtech_mount_image(path, i << 3, i == SLOT_FDD && qmtech_same(ro, "On")) : NULL;
        // Both hard disks keep their boot-time mapping until reset.
        if (i == SLOT_HDD || i == SLOT_HDD2)
            qmtech_sd_request(SD_LOCK_SLOT | (i << 3), 0, 0);
        if (error) {
            printf("%s: %s\n", path, error);
            QmtechMedia[i] = error;
        } else if (*path) {
            QmtechMedia[i] = znprintf(CFG_PATH, "%s", path);
            printf("Mounted %s as %s\n", path, QmtechBootNames[i]);
        }
    }

    char ssid[33], key[65], mode[2];
    qmtech_get("WLAN_SSID", ssid, sizeof(ssid), "");
    qmtech_get("WLAN_KEY", key, sizeof(key), "");
    qmtech_get("WLAN_MODE", mode, sizeof(mode), "");
    qmtech_wlan_connect(ssid, key, mode);
    qmtech_apply_settings();
}

// A directory rename also changes the prefix of paths below it. Treat the
// media lists as comma-separated paths, the other keys as one path each.
static const char *
qmtech_repath(const char *old, const char *name)
{
    static const char *const keys[] = { "HDD", "FDD", "CD", "HDD2", "SYNTH", "FDDLIST", "CDLIST" };
    for (int i = 0; i < ARRAY_SIZE(keys); i++) {
        char src[CFG_PATH], dest[CFG_PATH] = "";
        if (!qmtech_get(keys[i], src, sizeof(src), ""))
            continue;
        int changed = 0, pos = 0;
        for (char *p = src, *next; p; p = next) {
            next = i >= 5 ? strchr(p, ',') : NULL;
            if (next)
                *next++ = 0;
            while (*p == ' ')
                p++;
            int n = 0;
            while (old[n] && qmtech_upper(old[n]) == qmtech_upper(p[n]))
                n++;
            const char *prefix = "";
            if (!old[n] && (!p[n] || qmtech_upper(p[n]) == '/')) {
                changed = 1;
                if (!*name)
                    continue;
                prefix = name;
                p += n;
            }
            if (pos + !!pos + strlen(prefix) + strlen(p) >= sizeof(dest))
                return "New path too long";
            if (pos)
                dest[pos++] = ',';
            strtcpy(dest+pos, prefix, sizeof(dest)-pos);
            pos += strlen(prefix);
            strtcpy(dest+pos, p, sizeof(dest)-pos);
            pos += strlen(p);
        }
        if (changed) {
            const char *error = qmtech_set(keys[i], dest);
            if (error)
                return error;
        }
    }
    return NULL;
}

// File operations take effect immediately. Apply their path changes to
// both copies without committing other pending Setup edits.
const char *
qmtech_change_file(const char *path, const char *name)
{
    char *pending = Config;
    int dirty = ConfigChanged;
    char *saved = malloc_tmp(CFG_SIZE + 1);
    if (!saved)
        return "Out of memory";
    Config = saved;
    ConfigChanged = 0;
    const char *error = qmtech_read_config() ?: qmtech_repath(path, name);
    if (!error)
        error = qmtech_fs_error(*name ? f_rename(path, name) : f_unlink(path));
    if (!error)
        error = qmtech_save();
    if (!error && !dirty)
        memcpy(pending, saved, strlen(saved)+1);
    free(saved);
    Config = pending;
    ConfigChanged = dirty;
    if (!error && dirty)
        error = qmtech_repath(path, name);
    return error;
}
