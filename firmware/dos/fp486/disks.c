/* The drives' images on the SD card: listing, inserting and ejecting,
 * the boot list, and managing files on the card. */
#include <ctype.h>
#if !defined(FP486_HOST) && !defined(FP486_GUI)
#include <dos.h>
#include <i86.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "card.h"
#include "cfg.h"
#include "fp486.h"

#include "../../seabios/src/hw/qmtech_cue.h"

#ifdef FP486_GUI
#define WITH_PUT ""
#else
#define WITH_PUT " with FP486 PUT"
#endif

/* ---- Helpers ------------------------------------------------------------ */

/* The floppy sizes the controller knows (rtl/io/fdc.sv), in sectors, and
   whether the BIOS (and so DOS) reads them. */
static const struct { u32 sectors; int bios; const char *name; } floppies[] = {
    { 720, 0, "360 KB" }, { 1440, 1, "720 KB" }, { 1600, 0, "800 KB" }, { 1640, 0, "820 KB" },
    { 1660, 0, "830 KB" }, { 2080, 0, "1.04 MB" }, { 2240, 0, "1.12 MB" }, { 2880, 1, "1.44 MB" },
    { 3200, 0, "1.6 MB" }, { 3360, 0, "1.68 MB (DMF)" }, { 3444, 0, "1.72 MB" }, { 3486, 0, "1.74 MB" },
    { 3520, 0, "1.76 MB" }, { 3680, 0, "1.84 MB" }, { 3840, 0, "1.92 MB" }, { 5760, 1, "2.88 MB" },
    { 6240, 0, "3.12 MB" }, { 6400, 0, "3.2 MB" }, { 7040, 0, "3.52 MB" }, { 7680, 0, "3.84 MB" },
};

static int floppy_index(u32 bytes)
{
    int i;
    if (bytes % 512)
        return -1;
    for (i = 0; i < (int)(sizeof(floppies) / sizeof(floppies[0])); i++)
        if (floppies[i].sectors == bytes / 512)
            return i;
    return -1;
}

void format_size(char *text, size_t size, unsigned long long bytes)
{
    static const char *const units[] = { "KB", "MB", "GB", "TB" };
    unsigned long long scaled = (bytes + 1023) >> 10;
    int unit = 0, f = bytes < 0x100000000ull ? floppy_index((u32)bytes) : -1;
    /* A floppy the BIOS reads by its format's name: 1.44 MB, not 1.40. */
    if (f >= 0 && floppies[f].bios) {
        snprintf(text, size, "%s", floppies[f].name);
        return;
    }
    if (scaled < 1024) {
        snprintf(text, size, "%u KB", (u32)scaled);
        return;
    }
    scaled = bytes >> 10;
    while (scaled >= 1024 * 1024 && unit < 3) {
        scaled >>= 10;
        unit++;
    }
    /* scaled is in units[unit]; show one more unit with two decimals. */
    snprintf(text, size, "%u.%02u %s", (u32)(scaled >> 10), (u32)((scaled & 1023) * 100 >> 10), units[unit + 1]);
}

void print_size(unsigned long long bytes)
{
    char text[24];
    format_size(text, sizeof(text), bytes);
    out("%s", text);
}

const char *extension(const char *path)
{
    const char *dot = NULL;
    for (; *path; path++)
        if (*path == '.')
            dot = path;
        else if (*path == '\\' || *path == '/')
            dot = NULL;
    return dot ? dot : "";
}

/* The image kind a file looks like. */
int image_kind(const char *name, u32 bytes)
{
    const char *ext = extension(name);
    if (!stricmp(ext, ".CUE") || !stricmp(ext, ".ISO"))
        return KIND_CD;
    if (stricmp(ext, ".IMG") && stricmp(ext, ".IMA") && stricmp(ext, ".VFD") && stricmp(ext, ".FLP") &&
        stricmp(ext, ".HDD") && stricmp(ext, ".VHD"))
        return KIND_OTHER;
    if (floppy_index(bytes) >= 0)
        return KIND_FLOPPY;
    return bytes >= 1008u * 512 ? KIND_HDD : KIND_OTHER;
}

static const char *need_fs(void)
{
    const char *error = fs_open();
    if (error)
        out("SD card: %s\n", error);
    return error;
}

/* Joins a directory and a name. */
void join_path(char *out, size_t size, const char *dir, const char *name)
{
    size_t n = strlen(dir);
    if (!n)
        snprintf(out, size, "%s", name);
    else
        snprintf(out, size, "%s%s%s", dir, dir[n - 1] == '\\' || dir[n - 1] == '/' ? "" : "\\", name);
}

/* The file of a mounted slot: the first file found at the slot's base (or
   just after it, where a CD's .SUB file comes first). */
static int find_at(const char *dir, u32 sector, char *out, size_t size, int depth)
{
    static FILINFO info;
    DIR d;
    char path[260];
    int found = 0;
    if (f_opendir(&d, dir) != FR_OK)
        return 0;
    while (!found && f_readdir(&d, &info) == FR_OK && info.fname[0]) {
        join_path(path, sizeof(path), dir, info.fname);
        if (info.fattrib & AM_DIR) {
            /* info is shared with the deeper levels; d keeps this one's place. */
            if (depth < 3 && info.fname[0] != '.')
                found = find_at(path, sector, out, size, depth + 1);
        } else if (image_kind(info.fname, (u32)info.fsize) != KIND_OTHER || !stricmp(extension(info.fname), ".BIN")) {
            struct extent e;
            if (!file_extent(path, &e) && (e.sector == sector || e.sector == sector + 1)) {
                snprintf(out, size, "%s", path);
                found = 1;
            }
        }
    }
    f_closedir(&d);
    return found;
}

const char *const slot_keys[SLOT_COUNT] = { "HDD", "FDD", "CD", "HDD2" };

const char *const slot_marks[SLOT_COUNT] = { "[master]", "[drive A]", "[CD-ROM]", "[slave]" };

const char *next_hdd(int slot)
{
    const char *path = cfg_get(slot_keys[slot]);
    return path ? path : slot == SLOT_HDD ? "HDD.IMG" : "";
}

/* The name of what a slot holds, or NULL. */
const char *slot_name(int slot, const struct slot *s)
{
    static char name[260];
    const char *configured;
    struct extent e;
    if (!s->count || fs_open() || cfg_load())
        return NULL;
    configured = slot == SLOT_HDD || slot == SLOT_HDD2 ? next_hdd(slot) : cfg_get(slot_keys[slot]);
    if (!configured && slot == SLOT_FDD)
        configured = "FDD.IMG";
    if (configured && *configured && slot != SLOT_CD && !file_extent(configured, &e) && e.sector == s->base) {
        snprintf(name, sizeof(name), "%s", configured);
        return name;
    }
    if (find_at("", s->base, name, sizeof(name), 0))
        return name;
    return NULL;
}

void show_drives(void)
{
    static const char *const labels[] = { "IDE master", "Floppy A  ", "CD-ROM    ", "IDE slave " };
    int i;
    for (i = 0; i < SLOT_COUNT; i++) {
        struct slot s;
        const char *name;
        slot_query(i, &s);
        out("%s  ", labels[i]);
        if (!s.count) {
            out(i == SLOT_HDD || i == SLOT_HDD2 ? "none\n" : "empty\n");
            continue;
        }
        name = slot_name(i, &s);
        out("%s (", name ? name : "an image");
        print_size(s.count * 512ull);
        out(")%s%s\n", s.read_only ? ", read-only" : "", s.locked ? ", fixed until the next reboot" : "");
    }
}

/* Reads a whole file on the card into memory (NUL-terminated). */
static char *read_file(const char *path, u32 limit, u32 *bytes)
{
    static FIL f;
    char *text;
    UINT got;
    if (f_open(&f, path, FA_READ) != FR_OK)
        return NULL;
    *bytes = (u32)f_size(&f);
    text = *bytes <= limit ? malloc(*bytes + 1) : NULL;
    if (!text || f_read(&f, text, *bytes, &got) != FR_OK || got != *bytes) {
        free(text);
        f_close(&f);
        return NULL;
    }
    f_close(&f);
    text[*bytes] = 0;
    return text;
}

/* ---- Floppy -------------------------------------------------------------- */

static const char *fdd_insert(const char *path, int read_only)
{
    struct extent e;
    const char *error = file_extent(path, &e);
    int f;
    if (error)
        return error;
    f = floppy_index(e.bytes);
    if (f < 0)
        return "not a floppy image size the controller knows (720 KB, 1.44 MB, 2.88 MB, ...)";
    if (!e.contiguous)
        return "the file is not contiguous (copy it to the card again" WITH_PUT ")";
    if (!floppies[f].bios)
        out("Note: the BIOS reads only 720 KB, 1.44 MB and 2.88 MB disks; programs that drive the\n"
               "controller themselves read this %s one.\n", floppies[f].name);
    if (slot_mount(SLOT_FDD, e.sector, e.bytes / 512, read_only))
        return "the mount failed";
    out("Drive A: %s (%s)%s\n", path, floppies[f].name, read_only ? ", read-only" : "");
    return NULL;
}

/* The list's entry after the one in the drive. */
static const char *list_next(const char *list, int slot, char *out, size_t size)
{
    struct slot s;
    char items[16][128];
    int n = 0, i, current = -1;
    const char *p = list;
    slot_query(slot, &s);
    while (*p && n < 16) {
        size_t len = strcspn(p, ",");
        while (len && p[len - 1] == ' ')
            len--;
        if (len >= sizeof(items[0]))
            len = sizeof(items[0]) - 1;
        memcpy(items[n], p, len);
        items[n][len] = 0;
        if (items[n][0])
            n++;
        p += strcspn(p, ",");
        if (*p == ',')
            p++;
        while (*p == ' ')
            p++;
    }
    if (!n)
        return NULL;
    for (i = 0; i < n && s.count; i++) {
        struct extent e;
        if (!file_extent(items[i], &e) && (e.sector == s.base || e.sector == s.base + 1))
            current = i;
    }
    snprintf(out, size, "%s", items[(current + 1) % n]);
    return out;
}

int cmd_fdd(int argc, char **argv)
{
    const char *path = NULL, *error;
    int read_only = 0, save = 0, eject = 0, next = 0, i;
    char item[128];
    for (i = 0; i < argc; i++)
        if (!stricmp(argv[i], "/RO"))
            read_only = 1;
        else if (!stricmp(argv[i], "/S"))
            save = 1;
        else if (!stricmp(argv[i], "/E"))
            eject = 1;
        else if (!stricmp(argv[i], "/NEXT"))
            next = 1;
        else if (argv[i][0] == '/')
            return usage_error(argv[i]);
        else
            path = argv[i];
    if (need_fs() || (error = cfg_load()) != NULL)
        return 1;
    if (next) {
        const char *list = cfg_get("FDDLIST");
        if (!list || !list_next(list, SLOT_FDD, item, sizeof(item))) {
            outs("FP486.CFG has no FDDLIST=a,b,... to step through.");
            return 1;
        }
        path = item;
    }
    if (eject) {
        slot_mount(SLOT_FDD, 0, 0, 0);
        outs("Drive A is empty.");
        if (save)
            cfg_set("FDD", "");
    } else if (path) {
        error = fdd_insert(path, read_only);
        if (error) {
            out("%s: %s\n", path, error);
            return 1;
        }
        if (save) {
            cfg_set("FDD", path);
            cfg_set("FDD_RO", read_only ? "On" : NULL);
        }
    } else {
        struct slot s;
        const char *name;
        slot_query(SLOT_FDD, &s);
        name = slot_name(SLOT_FDD, &s);
        out("Drive A: %s%s\n", s.count ? (name ? name : "an image") : "empty", s.read_only ? ", read-only" : "");
        if (cfg_get("FDDLIST"))
            out("FDDLIST=%s\n", cfg_get("FDDLIST"));
        return 0;
    }
    if (save && (error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    return 0;
}

/* ---- CD-ROM ---------------------------------------------------------------- */

static struct cue_sheet sheet;

static void cd_word(u32 value)
{
    out32(CD_DATA, value);
}

static const char *cd_insert(const char *path)
{
    static char iso[CUE_NAME_LEN + 64], dir[260], file[260];
    const char *error, *leaf = path, *p;
    u32 sub = 0, sub_bytes = 0, base, count, bytes;
    int i, t;
    for (p = path; *p; p++)
        if (*p == '\\' || *p == '/')
            leaf = p + 1;
    snprintf(dir, sizeof(dir), "%.*s", (int)(leaf - path), path);
    if (!stricmp(extension(leaf), ".CUE")) {
        char *text = read_file(path, 60000, &bytes);
        if (!text)
            return "cannot read the cue sheet";
        error = cue_parse(&sheet, text, bytes);
        free(text);
    } else {
        if (strlen(leaf) >= CUE_NAME_LEN)
            return "name too long";
        snprintf(iso, sizeof(iso), "FILE \"%s\" BINARY\nTRACK 01 MODE1/2048\nINDEX 01 00:00:00\n", leaf);
        error = cue_parse(&sheet, iso, (unsigned)strlen(iso));
    }
    if (error)
        return error;
    for (i = 0; i < sheet.files; i++) {
        struct cue_file *f = &sheet.file[i];
        struct extent e;
        join_path(file, sizeof(file), dir, f->name);
        error = file_extent(file, &e);
        if (!error && !e.contiguous)
            error = "not contiguous (copy it to the card again" WITH_PUT ")";
        if (error) {
            static char message[CUE_NAME_LEN + 80];
            snprintf(message, sizeof(message), "%s: %s", f->name, error);
            return message;
        }
        f->bytes = e.bytes;
        f->sector = e.sector;
    }
    error = cue_layout(&sheet);
    if (error)
        return error;
    /* CloneCD's subchannel data next to a single-file image. */
    if (sheet.files == 1) {
        char name[CUE_NAME_LEN + 4];
        char *dot;
        struct extent e;
        strcpy(name, sheet.file[0].name);
        dot = strrchr(name, '.');
        if (dot) {
            strcpy(dot, ".SUB");
            join_path(file, sizeof(file), dir, name);
            if (!file_extent(file, &e) && e.contiguous) {
                sub = e.sector;
                sub_bytes = e.bytes;
            }
        }
    }
    /* As the BIOS: the drive opens, slot 2 takes the disc's files, the
       drive takes the track list and closes. */
    cue_extent(&sheet, &sub, sub_bytes, &base, &count);
    out32(CD_CONFIG, CD_BEGIN);
    if (slot_mount(SLOT_CD, base, count, 0))
        return "the mount failed";
    for (t = 0; t < sheet.tracks; t++) {
        const struct cue_track *ct = &sheet.track[t];
        const struct cue_file *f = &sheet.file[ct->idx[ct->idx[0].type == CUE_INDEX_NORMAL ? 0 : 1].file];
        out32(CD_CONFIG, CD_TRACK);
        cd_word((u32)ct->number | (u32)ct->attr << 8 | (u32)ct->mode << 16);
        cd_word(ct->sector_size);
        cd_word((u32)ct->index0);
        cd_word((u32)ct->index1);
        cd_word((u32)ct->data_lba);
        cd_word(f->sector);
        cd_word(ct->offset);
    }
    out32(CD_CONFIG, CD_SUB);
    cd_word(sub);
    out32(CD_CONFIG, CD_INSERT);
    cd_word((u32)sheet.leadout);
    out("CD-ROM: %s (%d track%s, ", path, sheet.tracks, sheet.tracks == 1 ? "" : "s");
    print_size((u32)sheet.leadout * 2048ull);
    out("%s)\n", sub ? ", subchannel" : "");
    return NULL;
}

/* The DOS CD layer (UDVD2 and SHSUCDX here) asks the drive about a disc
   change only about every 7 seconds (128 timer ticks, measured on the
   board) and serves the old directory until then: wait that out, as a real
   tray swap would. */
static int cd_no_wait;

static void cd_settle(void)
{
#ifdef FP486_GUI
    cd_no_wait = 1;     /* The OS detects changes through its own CD driver */
#endif
    if (cd_no_wait)
        return;
    /* The note goes once the wait is over. */
    out("Waiting 8 seconds for DOS to notice the change (/NW skips this).");
    fflush(stdout);
    wait_ticks(146);
    out("\r%66s\r", "");
}

int cmd_cd(int argc, char **argv)
{
    const char *path = NULL, *error;
    int save = 0, eject = 0, next = 0, i;
    char item[128];
    if (in32(CD_CONFIG) != CD_MAGIC) {
        outs("No FP-486 CD-ROM drive found.");
        return 1;
    }
    for (i = 0; i < argc; i++)
        if (!stricmp(argv[i], "/S"))
            save = 1;
        else if (!stricmp(argv[i], "/E"))
            eject = 1;
        else if (!stricmp(argv[i], "/NEXT"))
            next = 1;
        else if (!stricmp(argv[i], "/NW"))
            cd_no_wait = 1;
        else if (argv[i][0] == '/')
            return usage_error(argv[i]);
        else
            path = argv[i];
    if (need_fs() || cfg_load())
        return 1;
    if (next) {
        const char *list = cfg_get("CDLIST");
        if (!list || !list_next(list, SLOT_CD, item, sizeof(item))) {
            outs("FP486.CFG has no CDLIST=a,b,... to step through.");
            return 1;
        }
        path = item;
    }
    if (eject) {
        out32(CD_CONFIG, CD_BEGIN);
        /* Slot 2 leaves the old disc's files, so they can be written. */
        slot_mount(SLOT_CD, 0, 0, 0);
        cd_settle();
        outs("The CD-ROM drive is empty.");
        if (save)
            cfg_set("CD", "");
    } else if (path) {
        error = cd_insert(path);
        if (error) {
            out("%s: %s\n", path, error);
            return 1;
        }
        cd_settle();
        if (save)
            cfg_set("CD", path);
    } else {
        struct slot s;
        const char *name;
        slot_query(SLOT_CD, &s);
        name = slot_name(SLOT_CD, &s);
        out("CD-ROM: %s\n", s.count ? (name ? name : "a disc") : "empty");
        if (cfg_get("CDLIST"))
            out("CDLIST=%s\n", cfg_get("CDLIST"));
        return 0;
    }
    if (save && (error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    return 0;
}

/* ---- Hard disk and boot ------------------------------------------------------ */

static int select_hdd(int slot, int argc, char **argv)
{
    const char *error;
    struct extent e;
    if (need_fs() || cfg_load())
        return 1;
    if (argc != 1) {
        const char *hdd = next_hdd(slot);
        out("%s at the next boot: %s\n", slot_keys[slot], *hdd ? hdd : "none");
        return argc ? usage_error(argv[1]) : 0;
    }
    if (!stricmp(argv[0], "/NONE"))
        cfg_set(slot_keys[slot], "");
    else {
        error = file_extent(argv[0], &e);
        if (!error && !e.contiguous)
            error = "the file is not contiguous (copy it to the card again" WITH_PUT ")";
        if (!error && (e.bytes % 512 || e.bytes < 1008u * 512))
            error = "too small for the IDE drive (at least one cylinder, 516,096 bytes)";
        if (error) {
            out("%s: %s\n", argv[0], error);
            return 1;
        }
        cfg_set(slot_keys[slot], argv[0]);
    }
    if ((error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    out("The hard disk changes at the next boot (FP486 BOOT /R restarts now).\n");
    return 0;
}

int cmd_hdd(int argc, char **argv)
{
    return select_hdd(SLOT_HDD, argc, argv);
}

int cmd_hdd2(int argc, char **argv)
{
    return select_hdd(SLOT_HDD2, argc, argv);
}

static int boot_code(const char *name)
{
    if (!stricmp(name, "HDD") || !stricmp(name, "C"))
        return BOOT_HDD;
    if (!stricmp(name, "FDD") || !stricmp(name, "A"))
        return BOOT_FDD;
    if (!stricmp(name, "CD"))
        return BOOT_CD;
    return -1;
}

static const char *const boot_names[] = { "the hard disk", "the hard disk", "floppy drive A", "the CD-ROM" };

int boot_first(void)
{
    const char *boot = fs_open() || cfg_load() ? NULL : cfg_get("BOOT");
    int code = boot ? boot_code(boot) : BOOT_HDD;
    return code < 0 ? BOOT_HDD : code;
}

void show_boot(void)
{
    int code = boot_first();
    u32 once = in32(SD_BOOT);
    out("Boot       %s first", boot_names[code]);
    if (once >= BOOT_HDD && once <= BOOT_CD)
        out(", next boot only: %s", boot_names[once]);
    out("\n");
}

#ifndef FP486_GUI
/* Restart the PC: DOS's buffers and disk caches first. */
void reboot(void)
{
#ifndef FP486_HOST
    union REGS r;
    memset(&r, 0, sizeof(r));
    r.h.ah = 0x0d;
    int386(0x21, &r, &r);
#endif
    outs("Restarting...");
    wait_ticks(9);
    outp(KBC_COMMAND, 0xfe);
    for (;;)
        ;
}
#endif

int cmd_boot(int argc, char **argv)
{
    int once = 0, restart = 0, code = -1, i;
    const char *error;
    for (i = 0; i < argc; i++)
        if (!stricmp(argv[i], "/ONCE"))
            once = 1;
        else if (!stricmp(argv[i], "/R"))
            restart = 1;
        else if ((code = boot_code(argv[i])) < 0)
            return usage_error(argv[i]);
    if (code < 0 && once)
        return usage_error("/ONCE");
    if (code >= 0 && once)
        out32(SD_BOOT, (u32)code);
    else if (code >= 0) {
        if (need_fs() || cfg_load())
            return 1;
        cfg_set("BOOT", code == BOOT_HDD ? NULL : code == BOOT_FDD ? "FDD" : "CD");
        if ((error = cfg_save()) != NULL) {
            out("%s: %s\n", CFG_NAME, error);
            return 1;
        }
    }
    show_boot();
    if (restart)
        reboot();
    return 0;
}

/* ---- Files on the card ------------------------------------------------------- */

int cmd_dir(int argc, char **argv)
{
    static FILINFO info;
    DIR d;
    const char *dir = argc ? argv[0] : "";
    char path[260];
    u32 files = 0, dirs = 0;
    FRESULT r;
    if (argc > 1)
        return usage_error(argv[1]);
    if (need_fs())
        return 1;
    r = f_opendir(&d, dir);
    if (r != FR_OK) {
        out("%s: %s\n", dir, fs_error(r));
        return 1;
    }
    while (f_readdir(&d, &info) == FR_OK && info.fname[0]) {
        if (info.fattrib & (AM_HID | AM_SYS))
            continue;
        if (info.fattrib & AM_DIR) {
            out("  %-12s  <DIR>       %.50s\n", info.altname[0] ? info.altname : info.fname,
                   info.altname[0] && strcmp(info.altname, info.fname) ? info.fname : "");
            dirs++;
        } else {
            struct extent e;
            int kind = image_kind(info.fname, (u32)info.fsize), slot;
            const char *what = kind == KIND_FLOPPY ? "floppy" : kind == KIND_HDD ? "hard disk" :
                               kind == KIND_CD ? (stricmp(extension(info.fname), ".CUE") ? "CD image" : "cue sheet") : "";
            join_path(path, sizeof(path), dir, info.fname);
            out("  %-12s  %10u  %-9s", info.altname[0] ? info.altname : info.fname, (u32)info.fsize, what);
            if (kind != KIND_OTHER && stricmp(extension(info.fname), ".CUE") && !file_extent(path, &e)) {
                if (!e.contiguous)
                    out(" fragmented");
                else if (extent_mounted(&e, &slot))
                    out(" %s", slot_marks[slot]);
            }
            /* The long name, cut to stay on an 80-column line. */
            if (info.altname[0] && strcmp(info.altname, info.fname)) {
                size_t n = strlen(info.fname);
                out(n > 28 ? "  %.25s...\n" : "  %s\n", info.fname);
            } else
                out("\n");
            files++;
        }
    }
    f_closedir(&d);
    out("%u file%s, %u director%s. ", files, files == 1 ? "" : "s", dirs, dirs == 1 ? "y" : "ies");
    {
        DWORD free_clusters;
        FATFS *fs;
        if (f_getfree("", &free_clusters, &fs) == FR_OK) {
            print_size((unsigned long long)free_clusters * fs->csize * 512);
            out(" free");
        }
    }
    out("\n");
    return 0;
}

/* Sizes: 360K, 720K, 1.2M, 1.44M, 2.88M or a number with K, M or G. */
static int parse_size(const char *text, u32 *bytes)
{
    static const struct { const char *name; u32 bytes; } named[] = {
        { "360K", 368640 }, { "720K", 737280 }, { "1.2M", 1228800 }, { "1.44M", 1474560 },
        { "1.68M", 1720320 }, { "2.88M", 2949120 },
    };
    unsigned long long value;
    char *end;
    int i;
    for (i = 0; i < (int)(sizeof(named) / sizeof(named[0])); i++)
        if (!stricmp(text, named[i].name)) {
            *bytes = named[i].bytes;
            return 1;
        }
    value = strtoull(text, &end, 10);
    switch (toupper((unsigned char)*end)) {
    case 'K': value <<= 10; end++; break;
    case 'M': value <<= 20; end++; break;
    case 'G': value <<= 30; end++; break;
    }
    if (toupper((unsigned char)*end) == 'B')
        end++;
    if (*end || !value || value > 0xffffffffull)
        return 0;
    *bytes = (u32)value;
    return 1;
}

int cmd_new(int argc, char **argv)
{
    static FIL f;
    u32 bytes;
    FRESULT r;
    if (argc != 2 || !parse_size(argv[1], &bytes)) {
        outs("FP486 NEW path size   size: 360K, 720K, 1.2M, 1.44M, 2.88M, or e.g. 500M, 2G");
        return 1;
    }
    /* Hard disk images in whole 16-head, 63-sector cylinders. */
    if (floppy_index(bytes) < 0) {
        unsigned long long cylinders = ((unsigned long long)bytes + 1008 * 512 - 1) / (1008 * 512);
        if (cylinders * 1008 * 512 > 0xffffffffull)
            cylinders--;
        bytes = (u32)(cylinders * 1008 * 512);
    }
    if (need_fs())
        return 1;
    r = f_open(&f, argv[0], FA_WRITE | FA_CREATE_NEW);
    if (r == FR_OK) {
        r = f_expand(&f, bytes, 1);
        if (r != FR_OK) {
            f_close(&f);
            f_unlink(argv[0]);
        } else
            r = f_close(&f);
    }
    if (r != FR_OK) {
        out("%s: %s\n", argv[0], r == FR_DENIED ? "no contiguous free space of that size" : fs_error(r));
        return 1;
    }
    out("%s: ", argv[0]);
    print_size(bytes);
    if (floppy_index(bytes) >= 0)
        out(" floppy image. Insert it with FP486 FDD %s, then FORMAT A:.\n", argv[0]);
    else
        out(" hard disk image (%u cylinders). Use it with FP486 HDD %s, then FDISK and FORMAT.\n",
               bytes / (1008 * 512), argv[0]);
    return 0;
}

/* A file on the card that no drive holds. */
int not_mounted(const char *path)
{
    struct extent e;
    int slot;
    if (!file_extent(path, &e) && extent_mounted(&e, &slot)) {
        static const char *const drives[] = { "the primary master", "drive A", "the CD-ROM drive", "the primary slave" };
        out("%s is in %s; %s first.\n", path, drives[slot],
            slot == SLOT_HDD || slot == SLOT_HDD2 ? "choose another hard disk and reboot" : "eject it");
        return 0;
    }
    return 1;
}

int cmd_del(int argc, char **argv)
{
    FRESULT r;
    if (argc != 1)
        return usage_error(argc ? argv[1] : "DEL");
    if (need_fs() || !not_mounted(argv[0]))
        return 1;
    r = f_unlink(argv[0]);
    if (r != FR_OK) {
        out("%s: %s\n", argv[0], r == FR_DENIED ? "a directory that is not empty, or read-only" : fs_error(r));
        return 1;
    }
    return 0;
}

int cmd_ren(int argc, char **argv)
{
    const char *error;
    FRESULT r;
    int i, updated = 0;
    if (argc != 2)
        return usage_error(argc > 2 ? argv[2] : "REN");
    if (need_fs() || cfg_load())
        return 1;
    r = f_rename(argv[0], argv[1]);
    if (r != FR_OK) {
        out("%s: %s\n", argv[0], fs_error(r));
        return 1;
    }
    for (i = 0; i < SLOT_COUNT; i++) {
        const char *v = cfg_get(slot_keys[i]);
        if (v && !stricmp(v, argv[0])) {
            cfg_set(slot_keys[i], argv[1]);
            updated = 1;
        }
    }
    if (updated && (error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    return 0;
}

int cmd_md(int argc, char **argv)
{
    FRESULT r;
    if (argc != 1)
        return usage_error(argc ? argv[1] : "MD");
    if (need_fs())
        return 1;
    r = f_mkdir(argv[0]);
    if (r != FR_OK) {
        out("%s: %s\n", argv[0], fs_error(r));
        return 1;
    }
    return 0;
}

#define COPY_CHUNK 65536u

/* A DOS file onto the card, contiguous. */
int cmd_put(int argc, char **argv)
{
    static FIL f;
    static char target[260];
    FILE *in;
    u8 *buffer;
    long size;
    u32 done = 0;
    FRESULT r;
    int created;
    const char *leaf = argc ? argv[0] : "";
    const char *p;
    if (argc < 1 || argc > 2)
        return usage_error(argc > 2 ? argv[2] : "PUT");
    for (p = leaf; *p; p++)
        if (*p == '\\' || *p == '/' || *p == ':')
            leaf = p + 1;
    if (need_fs())
        return 1;
    if (argc == 1)
        snprintf(target, sizeof(target), "%s", leaf);
    else {
        FILINFO info;
        size_t n = strlen(argv[1]);
        if (n && (argv[1][n - 1] == '\\' || argv[1][n - 1] == '/'))
            snprintf(target, sizeof(target), "%s%s", argv[1], leaf);
        else if (f_stat(argv[1], &info) == FR_OK && (info.fattrib & AM_DIR))
            join_path(target, sizeof(target), argv[1], leaf);
        else
            snprintf(target, sizeof(target), "%s", argv[1]);
    }
    in = fopen(argv[0], "rb");
    if (!in) {
        out("Cannot open %s\n", argv[0]);
        return 1;
    }
    fseek(in, 0, SEEK_END);
    size = ftell(in);
    if (size < 0) {
        out("%s is larger than 2 GB.\n", argv[0]);
        fclose(in);
        return 1;
    }
    fseek(in, 0, SEEK_SET);
    buffer = malloc(COPY_CHUNK);
    r = buffer ? f_open(&f, target, FA_WRITE | FA_CREATE_NEW) : FR_NOT_ENOUGH_CORE;
    created = r == FR_OK;
    if (r == FR_OK && size > 0)
        r = f_expand(&f, (FSIZE_t)size, 1);
    while (r == FR_OK && done < (u32)size) {
        u32 n = (u32)size - done < COPY_CHUNK ? (u32)size - done : COPY_CHUNK;
        UINT put;
        if (copy_stopped())
            r = FR_TIMEOUT;
        else if (fread(buffer, 1, n, in) != n)
            r = FR_INT_ERR;
        if (r != FR_OK)
            break;
        r = f_write(&f, buffer, n, &put);
        done += n;
        out("\r%s: %3u%%", target, (u32)((unsigned long long)done * 100 / (u32)size));
    }
    fclose(in);
    free(buffer);
    if (r == FR_OK)
        r = f_close(&f);
    else if (created) {
        f_close(&f);
        f_unlink(target);
    }
    if (r != FR_OK) {
        out("\r%s: %s\n", target, r == FR_INT_ERR ? "read error" : r == FR_TIMEOUT ? "stopped" :
               r == FR_DENIED ? "no contiguous free space of that size" : fs_error(r));
        return 1;
    }
    out("\r%s: ", target);
    print_size((u32)size);
    out(" copied.\n");
    return 0;
}

/* A file on the card to DOS. */
int cmd_get(int argc, char **argv)
{
    static FIL f;
    FILE *dst;
    u8 *buffer;
    u32 size, done = 0;
    FRESULT r;
    const char *target;
    const char *leaf = argc ? argv[0] : "", *p;
    if (argc < 1 || argc > 2)
        return usage_error(argc > 2 ? argv[2] : "GET");
    for (p = leaf; *p; p++)
        if (*p == '\\' || *p == '/')
            leaf = p + 1;
    target = argc == 2 ? argv[1] : leaf;
    if (need_fs())
        return 1;
    r = f_open(&f, argv[0], FA_READ);
    if (r != FR_OK) {
        out("%s: %s\n", argv[0], fs_error(r));
        return 1;
    }
    size = (u32)f_size(&f);
    dst = fopen(target, "wb");
    buffer = malloc(COPY_CHUNK);
    if (!dst || !buffer) {
        out("Cannot create %s\n", target);
        f_close(&f);
        free(buffer);
        if (dst)
            fclose(dst);
        return 1;
    }
    while (r == FR_OK && done < size) {
        UINT got;
        if (copy_stopped()) {
            r = FR_TIMEOUT;
            break;
        }
        r = f_read(&f, buffer, COPY_CHUNK, &got);
        if (r == FR_OK && fwrite(buffer, 1, got, dst) != got)
            r = FR_INT_ERR;
        done += got;
        if (!got)
            break;
        out("\r%s: %3u%%", target, (u32)((unsigned long long)done * 100 / size));
    }
    f_close(&f);
    free(buffer);
    if (fclose(dst) || r != FR_OK) {
        out("\r%s: %s\n", target, r == FR_TIMEOUT ? "stopped" :
               r == FR_OK || r == FR_INT_ERR ? "write error (disk full?)" : fs_error(r));
        remove(target);
        return 1;
    }
    out("\r%s: ", target);
    print_size(size);
    out(" copied.\n");
    return 0;
}

/* Shows the file, or sets KEY=value (KEY= removes it). */
int cmd_cfg(int argc, char **argv)
{
    const char *error;
    int i;
    if (need_fs() || cfg_load())
        return 1;
    if (!argc) {
        cfg_print();
        return 0;
    }
    for (i = 0; i < argc; i++) {
        char key[32], *eq = strchr(argv[i], '=');
        size_t n = eq ? (size_t)(eq - argv[i]) : 0;
        if (!n || n >= sizeof(key) || strspn(argv[i], "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_") != n)
            return usage_error(argv[i]);
        memcpy(key, argv[i], n);
        key[n] = 0;
        strupr(key);
        cfg_set(key, eq[1] ? eq + 1 : NULL);
    }
    if ((error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    cfg_print();
    return 0;
}
