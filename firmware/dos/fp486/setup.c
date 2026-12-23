/* FP486's full-screen setup: the board's drives, boot order, sound, synth,
 * network and SD card on pages like a BIOS setup. Every change runs the
 * same command code as the command line (ui_run), so it applies at once
 * with the same checks and messages. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cfg.h"
#include "dosdir.h"
#include "fp486.h"
#include "ntp.h"
#include "ui.h"

/* ---- Rows ------------------------------------------------------------------- */

enum { MAX_ROWS = 300, LIST_TOP = 2, LIST_ROWS = 20, MAIN_W = 56, HELP_X = 56, HELP_W = 24 };

struct row {
    int id;              /* 0: not selectable */
    u8 attr;             /* the value's colour, 0 for A_VALUE */
    char label[80];
    char value[64];
    const char *help;
};
static struct row rows[MAX_ROWS];
static int row_count;

static struct row *add(int id, const char *label, const char *help, const char *format, ...)
{
    struct row *r;
    va_list args;
    if (row_count == MAX_ROWS)
        return &rows[MAX_ROWS - 1];
    r = &rows[row_count++];
    r->id = id;
    r->attr = 0;
    snprintf(r->label, sizeof(r->label), "%s", label);
    va_start(args, format);
    vsnprintf(r->value, sizeof(r->value), format, args);
    va_end(args);
    r->help = help;
    return r;
}

static void gap(void)
{
    add(0, "", NULL, "");
}

static void heading(const char *text)
{
    add(0, text, NULL, "")->attr = A_HEAD;
}

static const char *yes_no(int value)
{
    return value ? "[Yes]" : "[No]";
}

/* Runs a command line through ui_run: words separated by spaces, with
   \x01 standing for a space inside one. */
static int run(const char *title, int (*command)(int, char **), const char *format, ...)
{
    static char line[600];
    char *argv[12];
    int argc = 0;
    char *p;
    va_list args;
    va_start(args, format);
    vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    int rc;
    for (p = strtok(line, " "); p && argc < 12; p = strtok(NULL, " ")) {
        char *q;
        for (q = p; *q; q++)
            if (*q == 1)
                *q = ' ';
        argv[argc++] = p;
    }
    rc = ui_run(title, command, argc, argv);
    memset(line, 0, sizeof(line));
    if (!rc && !ui_status(NULL)[0]) {
        char done[80];
        snprintf(done, sizeof(done), "%s: done.", title);
        ui_set_status(done);
    }
    return rc;
}

/* A path or name as one word for run(). */
static char words[4][300];

static const char *word(const char *text)
{
    static int next;
    char *w = words[next++ & 3];
    size_t i;
    for (i = 0; text[i] && i + 1 < sizeof(words[0]); i++)
        w[i] = text[i] == ' ' ? 1 : text[i];
    w[i] = 0;
    return w;
}

/* ---- Picking files ------------------------------------------------------------- */

struct entry {
    char name[256];
    u32 bytes;
    int dir;
};
static struct entry entries[400];
static int entry_count;
static const char *item_text[402];
static char item_buffer[402][80];

static int entry_order(const void *a, const void *b)
{
    const struct entry *x = a, *y = b;
    if (x->dir != y->dir)
        return y->dir - x->dir;
    if (!strcmp(x->name, ".."))
        return -1;
    if (!strcmp(y->name, ".."))
        return 1;
    return stricmp(x->name, y->name);
}

/* A DOS path: \ separated, / on Linux. */
static void join_dos(char *out, size_t size, const char *dir, const char *name)
{
#ifdef FP486_HOST
    size_t n = strlen(dir);
    snprintf(out, size, "%s%s%s", dir, n && dir[n - 1] != '/' ? "/" : "", name);
#else
    join_path(out, size, dir, name);
#endif
}

/* The directory part of a path ("" for the root). */
static void parent_of(char *dir, size_t size, const char *path)
{
    const char *cut = NULL, *p;
    for (p = path; *p; p++)
        if (*p == '\\' || *p == '/')
            cut = p;
    snprintf(dir, size, "%.*s", cut ? (int)(cut - path) : 0, path);
}

static const char *kind_name(const char *name, u32 bytes)
{
    switch (image_kind(name, bytes)) {
    case KIND_FLOPPY: return "floppy";
    case KIND_HDD: return "hard disk";
    case KIND_CD: return stricmp(extension(name), ".CUE") ? "CD image" : "cue sheet";
    }
    return "";
}

/* The card directory's entries; kinds (1 << KIND_...) picks the files
   shown, 0 for all. */
static const char *read_card_dir(const char *dir, unsigned kinds)
{
    static FILINFO info;
    DIR d;
    FRESULT r;
    const char *error = fs_open();
    entry_count = 0;
    if (error)
        return error;
    r = f_opendir(&d, dir);
    if (r != FR_OK)
        return fs_error(r);
    if (dir[0]) {
        strcpy(entries[0].name, "..");
        entries[0].dir = 1;
        entries[0].bytes = 0;
        entry_count = 1;
    }
    while (entry_count < (int)(sizeof(entries) / sizeof(entries[0])) && f_readdir(&d, &info) == FR_OK &&
           info.fname[0]) {
        struct entry *e = &entries[entry_count];
        if (info.fattrib & (AM_HID | AM_SYS))
            continue;
        e->dir = (info.fattrib & AM_DIR) != 0;
        e->bytes = (u32)info.fsize;
        if (!e->dir && kinds && !(kinds & 1u << image_kind(info.fname, e->bytes)))
            continue;
        snprintf(e->name, sizeof(e->name), "%s", info.fname);
        entry_count++;
    }
    f_closedir(&d);
    qsort(entries, (size_t)entry_count, sizeof(entries[0]), entry_order);
    return NULL;
}

static const char *mounted_mark(const char *path)
{
    struct extent e;
    int slot;
    if (file_extent(path, &e) || !extent_mounted(&e, &slot))
        return "";
    return slot_marks[slot];
}

static void card_items(const char *dir, int marks)
{
    int i;
    for (i = 0; i < entry_count; i++) {
        const struct entry *e = &entries[i];
        char size[24] = "", path[300];
        if (e->dir)
            strcpy(size, "<DIR>");
        else
            format_size(size, sizeof(size), e->bytes);
        join_path(path, sizeof(path), dir, e->name);
        snprintf(item_buffer[i], sizeof(item_buffer[i]), "%-34.34s %10s  %-9s %s", e->name, size,
                 e->dir ? "" : kind_name(e->name, e->bytes),
                 marks && !e->dir && image_kind(e->name, e->bytes) != KIND_OTHER ? mounted_mark(path) : "");
        item_text[i] = item_buffer[i];
    }
}

/* Picks a file on the card, starting in dir. 1 with its path, or 0. */
static int pick_card(const char *title, unsigned kinds, const char *start, char *path, size_t size)
{
    static char dir[260];
    char header[100];
    snprintf(dir, sizeof(dir), "%s", start);
    for (;;) {
        const char *error = read_card_dir(dir, kinds);
        int chosen;
        if (error && dir[0]) {
            dir[0] = 0;
            continue;
        }
        if (error) {
            ui_message(title, error, 1);
            return 0;
        }
        card_items(dir, 1);
        snprintf(header, sizeof(header), "SD card \\%s", dir);
        chosen = ui_list(title, header, item_text, entry_count, 0, NULL, NULL);
        if (chosen < 0)
            return 0;
        if (!strcmp(entries[chosen].name, "..")) {
            char up[260];
            parent_of(up, sizeof(up), dir);
            strcpy(dir, up);
        } else if (entries[chosen].dir) {
            char down[260];
            join_path(down, sizeof(down), dir, entries[chosen].name);
            strcpy(dir, down);
        } else {
            join_path(path, size, dir, entries[chosen].name);
            return 1;
        }
    }
}

/* DOS's view: the files of a directory on a DOS drive. */
static void dos_found(void *context, const char *name, u32 bytes, int is_dir)
{
    struct entry *e = &entries[entry_count];
    (void)context;
    if (entry_count == (int)(sizeof(entries) / sizeof(entries[0])))
        return;
    snprintf(e->name, sizeof(e->name), "%s", name);
    e->bytes = bytes;
    e->dir = is_dir;
    entry_count++;
}

static int read_dos_dir(const char *dir)
{
    entry_count = 0;
    if (dos_list(dir, dos_found, NULL))
        return -1;
    qsort(entries, (size_t)entry_count, sizeof(entries[0]), entry_order);
    return 0;
}

/* Picks a DOS file, starting in the current directory. 1 with its path. */
static int pick_dos(const char *title, char *path, size_t size)
{
    static char dir[260];
    if (!dir[0] && dos_cwd(dir, sizeof(dir)))
        strcpy(dir, ".");
    for (;;) {
        int i, chosen;
        if (read_dos_dir(dir)) {
            ui_message(title, "That directory cannot be read.", 1);
            strcpy(dir, ".");
            if (read_dos_dir(dir))
                return 0;
        }
        for (i = 0; i < entry_count; i++) {
            char sz[24];
            if (entries[i].dir)
                strcpy(sz, "<DIR>");
            else
                format_size(sz, sizeof(sz), entries[i].bytes);
            snprintf(item_buffer[i], sizeof(item_buffer[i]), "%-34.34s %10s", entries[i].name, sz);
            item_text[i] = item_buffer[i];
        }
        item_text[entry_count] = "(Type a path...)";
        chosen = ui_list(title, dir, item_text, entry_count + 1, 0, NULL, NULL);
        if (chosen < 0)
            return 0;
        if (chosen == entry_count) {
            char typed[260];
            join_dos(typed, sizeof(typed), dir, "");
            if (!ui_input(title, "The DOS file, or a directory to look in:", typed, sizeof(typed), 0))
                continue;
            {
                size_t n = strlen(typed);
                if (n && (typed[n - 1] == '\\' || typed[n - 1] == '/' || typed[n - 1] == ':')) {
                    snprintf(dir, sizeof(dir), "%s", typed);
                    continue;
                }
            }
            snprintf(path, size, "%s", typed);
            return 1;
        }
        if (!strcmp(entries[chosen].name, "..")) {
            char up[260];
            parent_of(up, sizeof(up), dir);
            if (strlen(up) == 2 && up[1] == ':')
                strcat(up, "\\");
            snprintf(dir, sizeof(dir), "%s", up[0] ? up : ".");
        } else if (entries[chosen].dir) {
            char down[300];
            join_dos(down, sizeof(down), dir, entries[chosen].name);
            snprintf(dir, sizeof(dir), "%s", down);
        } else {
            join_dos(path, size, dir, entries[chosen].name);
            return 1;
        }
    }
}

/* ---- Drives ---------------------------------------------------------------------- */

enum { D_HDD = 1, D_HDD2, D_FDD, D_FDD_RO, D_CD, D_KEEP };
static int keep_drives = 1;

static const char *slot_text(char *text, size_t size, int slot, int empty_is_none)
{
    struct slot s;
    const char *name;
    char bytes[24];
    slot_query(slot, &s);
    if (!s.count) {
        snprintf(text, size, "%s", empty_is_none ? "none" : "empty");
        return "";
    }
    name = slot_name(slot, &s);
    format_size(bytes, sizeof(bytes), s.count * 512ull);
    snprintf(text, size, "%s  (%s)", name ? name : "an image", bytes);
    return name;
}

static void drives_build(void)
{
    char text[64];
    struct slot fdd;
    int id;
    heading("Drives the PC sees");
    for (id = D_HDD; id <= D_HDD2; id++) {
        int slot = id == D_HDD ? SLOT_HDD : SLOT_HDD2;
        const char *next, *now = slot_text(text, sizeof(text), slot, 1);
        add(id, id == D_HDD ? "Primary master" : "Primary slave",
            "The image this IDE disk uses from the next boot on.\n\nEnter: choose\nDel: none", "%s", text);
        if (cfg_load())
            continue;
        next = next_hdd(slot);
        if (!now || stricmp(now, next))
            add(0, "  at the next boot", NULL, "%s", *next ? next : "none")->attr = A_HEAD;
    }
    slot_text(text, sizeof(text), SLOT_FDD, 0);
    add(D_FDD, "Floppy drive A", "The floppy in drive A. Changes at once; DOS sees the new disk at its next access.\n\nEnter: insert\nDel: eject",
        "%s", text);
    slot_query(SLOT_FDD, &fdd);
    if (fdd.count)
        add(D_FDD_RO, "  write-protected", "Whether programs may write to the floppy image.", "%s",
            yes_no(fdd.read_only));
    slot_text(text, sizeof(text), SLOT_CD, 0);
    add(D_CD, "CD-ROM drive", "The disc in the CD-ROM drive: a .CUE sheet or an .ISO image. DOS notices a change after about 8 seconds.\n\nEnter: insert\nDel: eject",
        "%s", text);
    gap();
    add(D_KEEP, "Keep after power-off", "Yes: a new floppy or disc is also saved in FP486.CFG, so the BIOS mounts it at the next power-on.",
        "%s", yes_no(keep_drives));
}

static void drives_act(int id, int key)
{
    char path[300], dir[300];
    struct slot s;
    const char *name;
    int slot = id == D_HDD ? SLOT_HDD : id == D_HDD2 ? SLOT_HDD2 : id == D_CD ? SLOT_CD : SLOT_FDD;
    const char *save = keep_drives ? " /S" : "";
    slot_query(slot, &s);
    name = s.count ? slot_name(slot, &s) : NULL;
    parent_of(dir, sizeof(dir), name ? name : "");
    switch (id) {
    case D_HDD:
    case D_HDD2: {
        const char *title = id == D_HDD ? "Primary master" : "Primary slave";
        if (key == K_DEL) {
            if (!ui_confirm(title, "Leave this drive empty from the next boot on?"))
                break;
            strcpy(path, "/NONE");
        } else if (!pick_card(title, 1u << KIND_HDD, dir, path, sizeof(path)))
            break;
        run(title, id == D_HDD ? cmd_hdd : cmd_hdd2, "%s", word(path));
        break;
    }
    case D_FDD:
        if (key == K_DEL)
            run("Floppy drive A", cmd_fdd, "/E%s", save);
        else if (pick_card("Insert a floppy", 1u << KIND_FLOPPY, dir, path, sizeof(path)))
            run("Floppy drive A", cmd_fdd, "%s%s", word(path), save);
        break;
    case D_FDD_RO:
        if (name)
            run("Floppy drive A", cmd_fdd, "%s%s", word(name), s.read_only ? "" : " /RO");
        break;
    case D_CD:
        if (key == K_DEL)
            run("CD-ROM drive", cmd_cd, "/E%s", save);
        else if (pick_card("Insert a disc", 1u << KIND_CD, dir, path, sizeof(path)))
            run("CD-ROM drive", cmd_cd, "%s%s", word(path), save);
        break;
    case D_KEEP:
        keep_drives = !keep_drives;
        break;
    }
}

/* ---- Boot ------------------------------------------------------------------------- */

enum { B_FIRST = 1, B_ONCE, B_RESTART };
static const char *const boot_devices[] = { "Hard disk", "Floppy drive A", "CD-ROM drive" };

static void boot_build(void)
{
    u32 once = in32(SD_BOOT);
    heading("Boot order");
    add(B_FIRST, "Boot first from", "The device the BIOS tries first at every boot, saved in FP486.CFG.", "[%s]",
        boot_devices[boot_first() - 1]);
    add(B_ONCE, "Next boot only", "A device to try first at the next boot only. Power-off clears it.", "[%s]",
        once >= BOOT_HDD && once <= BOOT_CD ? boot_devices[once - 1] : "-");
    gap();
    add(B_RESTART, "Restart the PC", "Restarts now, as Ctrl+Alt+Del does after DOS has written its buffers.", "");
}

static void boot_act(int id, int key)
{
    static const char *const codes[] = { "HDD", "FDD", "CD" };
    static const char *once_items[4];
    int choice;
    (void)key;
    switch (id) {
    case B_FIRST:
        choice = ui_list("Boot first from", NULL, boot_devices, 3, boot_first() - 1, NULL, NULL);
        if (choice >= 0)
            run("Boot", cmd_boot, "%s", codes[choice]);
        break;
    case B_ONCE:
        once_items[0] = "- (as set above)";
        once_items[1] = boot_devices[0];
        once_items[2] = boot_devices[1];
        once_items[3] = boot_devices[2];
        choice = ui_list("Next boot only", NULL, once_items, 4, (int)in32(SD_BOOT) & 3, NULL, NULL);
        if (choice == 0)
            out32(SD_BOOT, 0);
        else if (choice > 0)
            run("Boot", cmd_boot, "%s /ONCE", codes[choice - 1]);
        break;
    case B_RESTART:
        if (ui_confirm("Restart", "Restart the PC now?")) {
            ui_close();
            reboot();
        }
        break;
    }
}

/* ---- Sound --------------------------------------------------------------------------- */

enum { S_TYPE = 1, S_IRQ, S_DMA, S_HDMA };

static void sound_build(void)
{
    unsigned config = inpw(SB_CONFIG), type = config & 15, irq = config >> 4 & 15, dma = config >> 8 & 15,
             hdma = config >> 12 & 15;
    heading("Sound Blaster at 220h");
    add(S_TYPE, "Card", "The card the board answers as. Pick an older one for games that do not get along with an SB16.",
        "[%s]", type == 6 ? "Sound Blaster 16" : type == 4 ? "Sound Blaster Pro 2" : "Sound Blaster 2.0");
    add(S_IRQ, "IRQ", "The interrupt the card raises.", "[%u]", irq);
    add(S_DMA, "8-bit DMA", "The DMA channel for 8-bit sound.", "[%u]", dma);
    if (type == 6) {
        if (hdma == dma)
            add(S_HDMA, "16-bit DMA", "The DMA channel for 16-bit sound, or the 8-bit one to send 16-bit samples over it.",
                "[same as 8-bit]");
        else
            add(S_HDMA, "16-bit DMA", "The DMA channel for 16-bit sound, or the 8-bit one to send 16-bit samples over it.",
                "[%u]", hdma);
    }
    gap();
    add(0, "Programs find it with", NULL, "");
    if (type == 6)
        add(0, "", NULL, "SET BLASTER=A220 I%u D%u H%u P330 T%u", irq, dma, hdma, type);
    else
        add(0, "", NULL, "SET BLASTER=A220 I%u D%u P330 T%u", irq, dma, type);
    add(0, "", NULL, "in AUTOEXEC.BAT.")->attr = A_DIM;
    add(0, "", NULL, "Power-off restores SB16, IRQ 5, DMA 1 and 5.")->attr = A_DIM;
}

static void sound_act(int id, int key)
{
    static const char *const types[] = { "Sound Blaster 16", "Sound Blaster Pro 2", "Sound Blaster 2.0" };
    static const char *const type_codes[] = { "6", "4", "3" };
    static const char *const irqs[] = { "2", "5", "7", "10" };
    static const char *const dmas[] = { "0", "1", "3" };
    static const char *hdmas[4];
    unsigned config = inpw(SB_CONFIG), dma = config >> 8 & 15;
    char same[24];
    int choice;
    (void)key;
    switch (id) {
    case S_TYPE:
        choice = ui_list("Card", NULL, types, 3, (config & 15) == 6 ? 0 : (config & 15) == 4 ? 1 : 2, NULL, NULL);
        if (choice >= 0)
            run("Sound Blaster", cmd_sb, "/T:%s", type_codes[choice]);
        break;
    case S_IRQ:
        choice = ui_list("IRQ", NULL, irqs, 4, 1, NULL, NULL);
        if (choice >= 0)
            run("Sound Blaster", cmd_sb, "/I:%s", irqs[choice]);
        break;
    case S_DMA:
        choice = ui_list("8-bit DMA", NULL, dmas, 3, 1, NULL, NULL);
        if (choice >= 0)
            run("Sound Blaster", cmd_sb, "/D:%s", dmas[choice]);
        break;
    case S_HDMA:
        snprintf(same, sizeof(same), "%u (the 8-bit one)", dma);
        hdmas[0] = "5";
        hdmas[1] = "6";
        hdmas[2] = "7";
        hdmas[3] = same;
        choice = ui_list("16-bit DMA", NULL, hdmas, 4, 0, NULL, NULL);
        if (choice >= 0 && choice < 3)
            run("Sound Blaster", cmd_sb, "/H:%s", hdmas[choice]);
        else if (choice == 3)
            run("Sound Blaster", cmd_sb, "/H:%u", dma);
        break;
    }
}

/* ---- Display ------------------------------------------------------------------------------ */

enum { V_RATE = 1, V_MODE, V_FILTER, V_CRT };

static void video_build(void)
{
    if (hdmi_present()) {
        struct video_mode mode;
        char text[32];
        hdmi_mode(&mode);
        hdmi_format(text, sizeof(text), &mode);
        heading("HDMI output");
        add(V_MODE, "Resolution",
            "The mode of the HDMI output, from those that the monitor takes. The PC's picture is scaled to it.\n\n"
            "A new mode has to be confirmed, or the old one comes back.", "[%s]", text);
        add(V_FILTER, "Filter",
            "NEAREST: plain pixels.\n\nSHARP: pixels with smooth edges, all of the same size.\n\n"
            "HQ4X: redraws the outlines of low resolution pictures that are shown at 4 times their size or more.",
            "[%s]", hdmi_filters[hdmi_filter()]);
        add(V_CRT, "CRT look", "Scan lines and colour stripes, as on a tube monitor.", "[%s]", hdmi_crt() ? "On" : "Off");
        gap();
    }
    heading("Refresh rate");
    add(V_RATE, "70 Hz video modes",
        "HDMI runs at 60 Hz in most modes. VGA's text and 320x200 modes ran at 70 Hz on old monitors.\n\n"
        "60 Hz: programs see HDMI's retrace, so the picture is smooth.\n\n"
        "70 Hz: emulated, for games that would run too slow. May flicker.",
        "[%s]", video_own_rate() ? "70 Hz, emulated" : "60 Hz, as HDMI");
    gap();
    add(0, "", NULL, "Other modes always run in step with HDMI.")->attr = A_DIM;
    add(0, "", NULL, "A restart of the PC restores 720p and these settings.")->attr = A_DIM;
}

static void video_choose(void)
{
    static struct monitor monitor;
    static char texts[96][32];
    static const char *items[96];
    struct video_mode old;
    char text[100];
    int i, choice, now = 0;
    hdmi_mode(&old);
    if (!hdmi_monitor(&monitor) &&
        !ui_confirm("Resolution", "The monitor's EDID cannot be read. Choose from all known modes? "
                                  "It may not take them."))
        return;
    for (i = 0; i < monitor.count; i++) {
        hdmi_format(texts[i], sizeof(texts[i]), &monitor.modes[i]);
        items[i] = texts[i];
        if (hdmi_same(&monitor.modes[i], &old))
            now = i;
    }
    choice = ui_list(monitor.name[0] ? monitor.name : "Resolution", NULL, items, monitor.count, now, NULL, NULL);
    if (choice < 0)
        return;
    if (!hdmi_switch(&monitor, &monitor.modes[choice])) {
        ui_message("Resolution", "The clock for this mode did not start.", 1);
        return;
    }
    snprintf(text, sizeof(text), "This is %s. Keep it? Without an answer, the old mode is back in %d seconds.",
             items[choice], HDMI_CONFIRM_SECONDS);
    if (!ui_confirm_within("Resolution", text, HDMI_CONFIRM_SECONDS * 182 / 10))
        hdmi_switch(&monitor, &old);
}

static void video_act(int id, int key)
{
    static const char *const rates[] = { "60 Hz, as HDMI", "70 Hz, emulated" };
    int choice;
    (void)key;
    if (id == V_MODE) {
        video_choose();
        return;
    }
    if (id == V_CRT) {
        run("Display", cmd_video, hdmi_crt() ? "/NOCRT" : "/CRT");
        return;
    }
    if (id == V_FILTER) {
        choice = ui_list("Filter", NULL, hdmi_filters, 3, hdmi_filter(), NULL, NULL);
        if (choice >= 0)
            run("Display", cmd_video, "/%s", hdmi_filters[choice]);
        return;
    }
    choice = ui_list("70 Hz video modes", NULL, rates, 2, video_own_rate(), NULL, NULL);
    if (choice >= 0)
        run("Display", cmd_video, choice ? "/70" : "/60");
}

/* ---- Synth ------------------------------------------------------------------------------- */

enum { Y_LOAD_DOS = 1, Y_LOAD_CARD, Y_STOP, Y_LINE, Y_VERIFY };
static int synth_line = 6, synth_verify = 1;

static void synth_build(void)
{
    unsigned s = synth_state();
    heading("Roland synth (MPU-401 at 330h)");
    add(0, "Synth", NULL, "%s %s", synth_model(s),
        s & SYNTH_RUNNING ? "running" : s & SYNTH_LOADING ? "starting" : "stopped")->attr =
        s & SYNTH_RUNNING ? A_VALUE : A_PAGE;
    if (s & (SYNTH_CPU_FAULT | SYNTH_SUB_FAULT))
        add(0, "", NULL, "fault: FP486 SYNTH /STATUS tells more")->attr = A_HEAD;
    if (s & SYNTH_HEADER)
        add(0, "", NULL, "the image does not match the model")->attr = A_HEAD;
    gap();
    add(Y_LOAD_DOS, "Load an image from DOS", "Loads and starts a 4 MiB image made by tools/synth_pack.py from a DOS drive.", "");
    add(Y_LOAD_CARD, "Load an image from SD", "Loads and starts a 4 MiB image from the SD card.", "");
    add(Y_STOP, "Stop the synth", "Stops it; MIDI goes nowhere until the next load.", "");
    gap();
    add(Y_LINE, "Line volume", "The synth's level in the mixer (line in), 0 to 7, set when it loads.", "[%d]", synth_line);
    add(Y_VERIFY, "Verify after loading", "Reads the image back and compares it before starting.", "%s",
        yes_no(synth_verify));
}

static void synth_act(int id, int key)
{
    static const char *const levels[] = { "0", "1", "2", "3", "4", "5", "6", "7" };
    char path[300], card_path[310];
    int choice;
    (void)key;
    switch (id) {
    case Y_LOAD_DOS:
        if (pick_dos("Synth image", path, sizeof(path)))
            run("Synth", cmd_synth, "%s /L:%d%s", word(path), synth_line, synth_verify ? "" : " /NV");
        break;
    case Y_LOAD_CARD:
        if (pick_card("Synth image", 0, "", path, sizeof(path))) {
            snprintf(card_path, sizeof(card_path), "SD:%s", path);
            run("Synth", cmd_synth, "%s /L:%d%s", word(card_path), synth_line, synth_verify ? "" : " /NV");
        }
        break;
    case Y_STOP:
        run("Synth", cmd_synth, "/STOP");
        break;
    case Y_LINE:
        choice = ui_list("Line volume", NULL, levels, 8, synth_line, NULL, NULL);
        if (choice >= 0)
            synth_line = choice;
        break;
    case Y_VERIFY:
        synth_verify = !synth_verify;
        break;
    }
}

/* ---- Network ----------------------------------------------------------------------------- */

enum { N_JOIN = 1, N_OFF, N_KEEP, N_MODE, N_ZONE, N_SERVER, N_SYNC };
static int keep_network = 1, allow_n = -1;
static struct wlan_network networks[28];
static int network_count;

/* The clock: its zone and server in FP486.CFG, and setting it. */
static void network_clock(void)
{
    const char *loaded = !fs_open() && !cfg_load() ? "" : NULL;
    const char *zone = loaded ? cfg_get("TZ") : NULL, *server = loaded ? cfg_get("NTP_SERVER") : NULL;
    int i;
    if (!zone || !*zone)
        zone = TZ_DEFAULT;
    i = tz_find(zone);
    gap();
    heading("Clock");
    add(N_ZONE, "Time zone", "The zone the clock keeps: FP486.CFG TZ=, which the BIOS uses too. Windows uses its own.",
        "[%s]", i >= 0 ? tz_zones[i].name : zone);
    add(N_SERVER, "Time server", "FP486.CFG NTP_SERVER=: a name or an address. Empty: pool.ntp.org.",
        "[%s]", server && *server ? server : NTP_DEFAULT_SERVER);
    add(N_SYNC, "Set the clock now", "Asks the time server over the WLAN and sets the clock to its time in this zone.",
        "");
}

static void network_build(void)
{
    struct wlan_info w;
    const char *saved = !fs_open() && !cfg_load() ? cfg_get("WLAN_SSID") : NULL;
    heading("WLAN (the Pico's radio)");
    if (wlan_query(&w, 9)) {
        add(0, "State", NULL, "%s", inp(WLAN_CONTROL) & 0x80 ? "no answer from the Pico" : "Pico link down");
    } else {
        add(0, "State", NULL, "%s%s%s%s", wlan_state_name(w.state), w.ssid[0] ? " \"" : "", w.ssid,
            w.ssid[0] ? "\"" : "")->attr = w.state == W_CONNECTED ? A_VALUE : A_HEAD;
        if (w.state == W_CONNECTED)
            add(0, "Signal", NULL, "%d dBm", w.rssi);
        add(0, "Station address", NULL, "%02X:%02X:%02X:%02X:%02X:%02X", w.mac[0], w.mac[1], w.mac[2], w.mac[3],
            w.mac[4], w.mac[5]);
        add(0, "Frames received", NULL, "%lu (%lu dropped)", (unsigned long)w.rx, (unsigned long)w.rx_dropped);
        add(0, "Frames sent", NULL, "%lu (%lu failed)", (unsigned long)w.tx, (unsigned long)w.tx_failed);
    }
    add(0, "Saved for power-on", NULL, "%s", saved && *saved ? saved : "none");
    gap();
    add(N_JOIN, "Join a network", "Scans for networks and joins the one you pick. The card has a link while the radio is joined.", "");
    if (allow_n < 0)
        allow_n = w.allow_n;
    add(N_MODE, "Allow 802.11n", "Enable 802.11n for the next join. The default is 802.11b/g.",
        "%s", yes_no(allow_n));
    add(N_OFF, "Leave and forget", "Leaves the network and removes it from FP486.CFG, so the BIOS does not join at power-on.", "");
    add(N_KEEP, "Join at power-on", "Yes: a network you join is saved in FP486.CFG and the BIOS joins it at every power-on.",
        "%s", yes_no(keep_network));
    gap();
    heading("Network card");
    if (w.nic_base) {
        add(0, "RTL8029 (NE2000)", NULL, "I/O %Xh, IRQ %u", w.nic_base, w.nic_irq);
        add(0, "Packet driver", NULL, "NE2000 0x60 %u 0x%X", w.nic_irq, w.nic_base);
    } else
        add(0, "RTL8029 (NE2000)", NULL, "not found in PCI slot 3");
    network_clock();
}

static int scan_command(int argc, char **argv)
{
    (void)argc;
    (void)argv;
    outs("Scanning for networks...");
    network_count = wlan_scan(networks, 28);
    if (network_count < 0) {
        outs("The scan failed: the Pico did not answer, or its radio does not work.");
        return 1;
    }
    return 0;
}

static void network_join(void)
{
    static char items_buffer[29][60];
    static const char *items[29];
    char ssid[40] = "", key[70] = "";
    const char *saved_ssid, *saved_key;
    int i, chosen, open_network = 0;
    if (ui_run("Join a network", scan_command, 0, NULL))
        return;
    ui_set_status("");
    for (i = 0; i < network_count; i++) {
        snprintf(items_buffer[i], sizeof(items_buffer[i]), "%-32s %4d dBm  ch %-2u %s", networks[i].ssid,
                 networks[i].rssi, networks[i].channel, networks[i].security);
        items[i] = items_buffer[i];
    }
    items[network_count] = "(Another network: type its name...)";
    chosen = ui_list("Join a network", "Network                          Signal    Ch Security", items,
                     network_count + 1, 0, NULL, NULL);
    if (chosen < 0)
        return;
    if (chosen == network_count) {
        if (!ui_input("Join a network", "The network's name (SSID):", ssid, 33, 0) || !ssid[0])
            return;
    } else {
        snprintf(ssid, sizeof(ssid), "%s", networks[chosen].ssid);
        open_network = !strcmp(networks[chosen].security, "open");
    }
    saved_ssid = !fs_open() && !cfg_load() ? cfg_get("WLAN_SSID") : NULL;
    saved_key = saved_ssid && !strcmp(saved_ssid, ssid) ? cfg_get("WLAN_KEY") : NULL;
    if (saved_key)
        snprintf(key, sizeof(key), "%s", saved_key);
    if (!open_network &&
        !ui_input("Join a network", "The network's key (8 to 64 characters; empty for an open network):", key, 65, 1))
        return;
    if (!run("Join a network", cmd_wlan, "%s %s %s%s", word(ssid), key[0] ? word(key) : "",
             allow_n ? "/N" : "/G", keep_network ? "" : " /NS")) {
        struct wlan_info w;
        char status[80];
        if (!wlan_query(&w, 18)) {
            snprintf(status, sizeof(status), "WLAN %s%s%s%s", wlan_state_name(w.state), w.ssid[0] ? " \"" : "",
                     w.ssid, w.ssid[0] ? "\"" : "");
            ui_set_status(status);
        }
    }
    memset(key, 0, sizeof(key));
    memset(words, 0, sizeof(words));
}

static void network_act(int id, int key)
{
    (void)key;
    switch (id) {
    case N_JOIN:
        network_join();
        break;
    case N_MODE:
        allow_n = !allow_n;
        break;
    case N_OFF:
        if (ui_confirm("Leave", "Leave the network and forget it for power-on?"))
            run("Leave", cmd_wlan, "/OFF");
        break;
    case N_KEEP:
        keep_network = !keep_network;
        break;
    case N_ZONE: {
        static const char *items[TZ_ZONES];
        const char *zone = !fs_open() && !cfg_load() ? cfg_get("TZ") : NULL;
        int i, chosen;
        for (i = 0; i < TZ_ZONES; i++)
            items[i] = tz_zones[i].name;
        i = tz_find(zone && *zone ? zone : TZ_DEFAULT);
        chosen = ui_list("Time zone", NULL, items, TZ_ZONES, i < 0 ? 0 : i, NULL, NULL);
        if (chosen >= 0)
            run("Time zone", cmd_time, "/ZONE %d", chosen + 1);
        break;
    }
    case N_SERVER: {
        char server[80] = "";
        const char *now = !fs_open() && !cfg_load() ? cfg_get("NTP_SERVER") : NULL;
        if (now)
            snprintf(server, sizeof(server), "%s", now);
        if (ui_input("Time server", "A name or an address (empty: pool.ntp.org):", server, 64, 0))
            run("Time server", cmd_cfg, "NTP_SERVER=%s", word(server));
        break;
    }
    case N_SYNC:
        run("Set the clock", cmd_time, "/SYNC");
        break;
    }
}

/* ---- SD card ----------------------------------------------------------------------------------- */

static char card_dir[260];
/* The entry to select when the listing is next built (a name), and the row
   id the page loop moves to after a rebuild. */
static char card_select[260];
static int select_id;

static void card_build(void)
{
    const char *error = read_card_dir(card_dir, 0);
    DWORD free_clusters;
    FATFS *fs;
    char free_text[24] = "?", title[100];
    int i;
    if (!error && f_getfree("", &free_clusters, &fs) == FR_OK)
        format_size(free_text, sizeof(free_text), (unsigned long long)free_clusters * fs->csize * 512);
    snprintf(title, sizeof(title), "SD card \\%s   (%s free)", card_dir, free_text);
    heading(title);
    add(0, "", NULL, "F3 from DOS   F5 to DOS   F6 PC files   F7 new folder")->attr = A_DIM;
    if (error) {
        add(0, error, NULL, "");
        return;
    }
    card_items(card_dir, 1);
    for (i = 0; i < entry_count; i++) {
        struct row *r = add(1000 + i, item_buffer[i], "Enter: open or use\nDel: delete\nF2: rename\nF3: copy from DOS\nF5: copy to DOS\nF4: new image\nF6: PC files\nF7: new directory", "");
        if (entries[i].dir)
            r->attr = A_VALUE;
        if (card_select[0] && !stricmp(entries[i].name, card_select))
            select_id = 1000 + i;
    }
    card_select[0] = 0;
    if (!entry_count)
        add(0, "  (empty)", NULL, "");
}

static void card_path(char *path, size_t size, int index)
{
    join_path(path, size, card_dir, entries[index].name);
}

static void card_new_image(void)
{
    static const char *const sizes[] = {
        "1.44 MB floppy", "720 KB floppy", "2.88 MB floppy", "100 MB hard disk", "250 MB hard disk",
        "500 MB hard disk", "1 GB hard disk", "2 GB hard disk", "Other size..."
    };
    static const char *const size_codes[] = { "1.44M", "720K", "2.88M", "100M", "250M", "500M", "1G", "2G", "" };
    char name[100] = "", size[24] = "", path[300];
    int choice = ui_list("New image", NULL, sizes, 9, 0, NULL, NULL);
    if (choice < 0)
        return;
    if (!size_codes[choice][0]) {
        if (!ui_input("New image", "The size: 360K, 720K, 1.44M, 2.88M, or e.g. 500M, 2G:", size, sizeof(size), 0))
            return;
    } else
        snprintf(size, sizeof(size), "%s", size_codes[choice]);
    strcpy(name, choice < 3 ? "DISK.IMG" : "HDD2.IMG");
    if (!ui_input("New image", "The new image's name:", name, sizeof(name), 0) || !name[0])
        return;
    join_path(path, sizeof(path), card_dir, name);
    if (!run("New image", cmd_new, "%s %s", word(path), size))
        snprintf(card_select, sizeof(card_select), "%s", name);
}

/* The menu for a file: the drive its kind fits, then the file keys' actions.
   The chosen action as its key (K_F5, K_F2, K_DEL), K_ENTER when a drive
   took it, or 0. */
static int card_open(int index, const char *path)
{
    static const char *const drives[] = {
        NULL, "Insert in floppy drive A", "Use as primary master (next boot)", "Insert in the CD-ROM drive"
    };
    static const int keys[] = { K_F5, K_F2, K_DEL };
    const char *actions[5];
    int kind = image_kind(entries[index].name, entries[index].bytes), count = 0, choice;
    if (drives[kind])
        actions[count++] = drives[kind];
    if (kind == KIND_HDD)
        actions[count++] = "Use as primary slave (next boot)";
    actions[count++] = "Copy to DOS...";
    actions[count++] = "Rename...";
    actions[count++] = "Delete";
    choice = ui_list(entries[index].name, NULL, actions, count, 0, NULL, NULL);
    if (choice < 0)
        return 0;
    if (choice >= count - 3)
        return keys[choice - (count - 3)];
    if (kind == KIND_FLOPPY)
        run("Floppy drive A", cmd_fdd, "%s%s", word(path), keep_drives ? " /S" : "");
    else if (kind == KIND_CD)
        run("CD-ROM drive", cmd_cd, "%s%s", word(path), keep_drives ? " /S" : "");
    else
        run("Hard disk", choice ? cmd_hdd2 : cmd_hdd, "%s", word(path));
    return K_ENTER;
}

static void card_act(int id, int key)
{
    int index = id - 1000;
    char path[300], name[260] = "";
    if (key == K_F3) {
        if (pick_dos("Copy from DOS", path, sizeof(path)) &&
            !run("Copy to the SD card", cmd_put, "%s %s\\", word(path), card_dir[0] ? word(card_dir) : "")) {
            const char *base = strrchr(path, '\\') ? strrchr(path, '\\') + 1 : path;
            snprintf(card_select, sizeof(card_select), "%s", base);
        }
        return;
    }
    if (key == K_F4) {
        card_new_image();
        return;
    }
    if (key == K_F6) {
        static const char *const modes[] = { "PC to DOS  (sdput --serve DIR)", "DOS to PC  (sdput --receive DIR)" };
        int mode = ui_list("PC files", NULL, modes, 2, 0, NULL, NULL);
        if (mode == 1 && pick_dos("Send to PC", path, sizeof(path)))
            run("Send to PC", cmd_send, "%s", word(path));
        if (mode == 0 && ui_input("Copy from PC", "File on the PC:", name, sizeof(name), 0) && name[0]) {
            const char *leaf = strrchr(name, '/');
            snprintf(path, sizeof(path), "%s", leaf ? leaf + 1 : name);
            if (ui_input("Copy from PC", "DOS destination file:", path, sizeof(path), 0) && path[0])
                run("Copy from PC", cmd_fetch, "%s %s /G /V", word(name), word(path));
        }
        return;
    }
    if (key == K_F7) {
        if (ui_input("New directory", "The new directory's name:", name, sizeof(name), 0) && name[0]) {
            join_path(path, sizeof(path), card_dir, name);
            if (!run("New directory", cmd_md, "%s", word(path)))
                snprintf(card_select, sizeof(card_select), "%s", name);
        }
        return;
    }
    if (id < 1000 || index >= entry_count)
        return;
    if (key == K_ENTER && entries[index].dir) {
        char to[260];
        if (!strcmp(entries[index].name, "..")) {
            /* Back up onto the directory just left. */
            const char *left = strrchr(card_dir, '\\') ? strrchr(card_dir, '\\') + 1 : card_dir;
            snprintf(card_select, sizeof(card_select), "%s", left);
            parent_of(to, sizeof(to), card_dir);
        } else {
            card_path(to, sizeof(to), index);
            strcpy(card_select, "..");
        }
        strcpy(card_dir, to);
        return;
    }
    if (!strcmp(entries[index].name, ".."))
        return;
    card_path(path, sizeof(path), index);
    if (key == K_ENTER && (key = card_open(index, path)) == K_ENTER)
        return;
    if (key == K_DEL) {
        char question[320];
        snprintf(question, sizeof(question), "Delete %s from the SD card?", entries[index].name);
        if (ui_confirm("Delete", question))
            run("Delete", cmd_del, "%s", word(path));
    } else if (key == K_F2) {
        char to[300];
        snprintf(name, sizeof(name), "%s", entries[index].name);
        if (ui_input("Rename", "The new name (a path moves it):", name, sizeof(name), 0) && name[0]) {
            if (strchr(name, '\\') || strchr(name, '/'))
                snprintf(to, sizeof(to), "%s", name);
            else
                join_path(to, sizeof(to), card_dir, name);
            if (!run("Rename", cmd_ren, "%s %s", word(path), word(to)))
                snprintf(card_select, sizeof(card_select), "%s", name);
        }
    } else if (key == K_F5) {
        char target[300];
        char cwd[260];
        if (entries[index].dir)
            return;
        if (dos_cwd(cwd, sizeof(cwd)))
            cwd[0] = 0;
        join_dos(target, sizeof(target), cwd, entries[index].name);
        if (ui_input("Copy to DOS", "The DOS file to write:", target, sizeof(target), 0) && target[0])
            run("Copy to DOS", cmd_get, "%s %s", word(path), word(target));
    }
}

/* ---- Pages --------------------------------------------------------------------------------------- */

struct page {
    const char *name;
    void (*build)(void);
    void (*act)(int id, int key);
    int (*present)(void);
    u32 refresh;          /* ticks between rebuilds while shown, 0: none */
    int label_width;
    const char *keys;     /* the page's own keys for the bottom bar */
    int files;            /* takes Del (1) and the file keys F2-F7 (2) */
};

static int always(void)
{
    return 1;
}

static int card_present(void)
{
    return card_ready();
}

static const struct page pages[] = {
    { "Drives", drives_build, drives_act, card_present, 0, 22, "Del Eject", 1 },
    { "Boot", boot_build, boot_act, card_present, 0, 22, "", 0 },
    { "Sound", sound_build, sound_act, always, 0, 22, "", 0 },
    { "Display", video_build, video_act, video_present, 0, 22, "", 0 },
    { "Synth", synth_build, synth_act, synth_present, 18, 22, "", 0 },
    { "Network", network_build, network_act, wlan_present, 36, 22, "", 0 },
    { "SD card", card_build, card_act, card_present, 0, 74, "Del Delete  F2 Rename  F4 New-image", 3 },
};
#define PAGES (int)(sizeof(pages) / sizeof(pages[0]))

/* Hit boxes of the bars, for the mouse. */
struct hit {
    int x, y, w, key;
};
static struct hit hits[24];
static int hit_count;

static void hit(int x, int y, int w, int key)
{
    if (hit_count < (int)(sizeof(hits) / sizeof(hits[0]))) {
        hits[hit_count].x = x;
        hits[hit_count].y = y;
        hits[hit_count].w = w;
        hits[hit_count].key = key;
        hit_count++;
    }
}

static int bar_key(int x, int y, const char *key, const char *text, int code)
{
    ui_text(x, y, A_BAR_KEY, key);
    ui_text(x + (int)strlen(key) + 1, y, A_BAR, text);
    hit(x, y, (int)(strlen(key) + 1 + strlen(text)), code);
    return x + (int)(strlen(key) + strlen(text)) + 3;
}

static void draw_help(const char *text)
{
    char line[HELP_W];
    int y = LIST_TOP + 1, width = HELP_W - 4;
    ui_text(HELP_X + 2, LIST_TOP, A_HEAD, "Item help");
    while (text && *text && y < LIST_TOP + LIST_ROWS) {
        int len = 0, cut = -1;
        while (text[len] && text[len] != '\n' && len < width) {
            if (text[len] == ' ')
                cut = len;
            len++;
        }
        if (text[len] && text[len] != '\n' && cut > 0)
            len = cut;
        snprintf(line, sizeof(line), "%.*s", len, text);
        ui_text(HELP_X + 2, ++y, A_PAGE, line);
        text += len;
        if (*text == '\n' || *text == ' ')
            text++;
    }
}

static void draw(int page, int selected, int first)
{
    const struct page *p = &pages[page];
    int i, x, wide = p->label_width > 40, failed;
    const char *status = ui_status(&failed);
    hit_count = 0;
    ui_fill(0, 0, UI_W, 1, A_BAR, ' ');
    ui_text(1, 0, A_BAR, "FP-486 Setup");
    for (i = 0, x = 16; i < PAGES; i++) {
        char tab[20];
        if (!pages[i].present())
            continue;
        snprintf(tab, sizeof(tab), " %s ", pages[i].name);
        ui_text(x, 0, i == page ? A_VALUE : A_BAR, tab);
        hit(x, 0, (int)strlen(tab), 0x20000 + i);
        x += (int)strlen(tab) + 1;
    }
    ui_box(0, 1, wide ? UI_W : MAIN_W, LIST_ROWS + 2, A_PAGE, NULL);
    if (!wide)
        ui_box(HELP_X, 1, HELP_W, LIST_ROWS + 2, A_PAGE, NULL);
    for (i = 0; i < LIST_ROWS && first + i < row_count; i++) {
        const struct row *r = &rows[first + i];
        int y = LIST_TOP + i, sel = first + i == selected;
        int lw = p->label_width, vx = 2 + lw + 1, vw = (wide ? UI_W : MAIN_W) - vx - 2;
        if (sel)
            ui_fill(1, y, (wide ? UI_W : MAIN_W) - 2, 1, A_SEL, ' ');
        /* A row with only a value is a note across the page, one with only
           a label a heading. */
        if (!r->label[0] && !r->id) {
            vx = 4;
            vw = (wide ? UI_W : MAIN_W) - vx - 2;
        }
        if (!r->value[0])
            lw = (wide ? UI_W : MAIN_W) - 4;
        ui_field(2, y, lw, sel ? A_SEL : !r->value[0] && r->attr ? r->attr : A_PAGE, r->label);
        if (r->value[0] && vw > 0)
            ui_field(vx, y, vw, sel ? A_SEL : r->attr ? r->attr : A_VALUE, r->value);
    }
    if (first > 0)
        ui_fill((wide ? UI_W : MAIN_W) - 1, LIST_TOP, 1, 1, A_PAGE, 0x1e);
    if (first + LIST_ROWS < row_count)
        ui_fill((wide ? UI_W : MAIN_W) - 1, LIST_TOP + LIST_ROWS - 1, 1, 1, A_PAGE, 0x1f);
    if (!wide)
        draw_help(selected >= 0 && selected < row_count ? rows[selected].help : NULL);
    ui_fill(0, 23, UI_W, 1, A_PAGE, ' ');
    if (status[0])
        ui_field(1, 23, UI_W - 2, failed ? A_HEAD : A_VALUE, status);
    ui_fill(0, 24, UI_W, 1, A_BAR, ' ');
    x = bar_key(1, 24, "\x18\x19", "Select", 0);
    x = bar_key(x, 24, "Enter", "Change", K_ENTER);
    x = bar_key(x, 24, "Tab", "Page", K_TAB);
    if (p->keys[0]) {
        const char *k = p->keys;
        while (*k) {
            char name[8], text[16];
            int n = 0, m = 0;
            while (*k == ' ')
                k++;
            while (*k && *k != ' ' && n < 7)
                name[n++] = *k++;
            name[n] = 0;
            while (*k == ' ')
                k++;
            while (*k && *k != ' ' && m < 15)
                text[m++] = *k++;
            text[m] = 0;
            if (n)
                x = bar_key(x, 24, name, text,
                            !strcmp(name, "Del") ? K_DEL : !strcmp(name, "F2") ? K_F2 : !strcmp(name, "F4") ? K_F4 :
                            !strcmp(name, "F3/F5") ? K_F3 : 0);
        }
    }
    if (x <= UI_W - 9)
        bar_key(UI_W - 9, 24, "Esc", "Exit", K_ESC);
}

static int selectable(int i)
{
    return i >= 0 && i < row_count && rows[i].id;
}

static int first_selectable(void)
{
    int i;
    for (i = 0; i < row_count; i++)
        if (selectable(i))
            return i;
    return -1;
}

int ui_setup(void)
{
    static int selected_id[PAGES];
    int page = 0, selected = -1, first = 0, rebuild = 1, i;
    char master[260] = "", slave[260] = "";
    if (card_ready() && !cfg_load()) {
        snprintf(master, sizeof(master), "%s", next_hdd(SLOT_HDD));
        snprintf(slave, sizeof(slave), "%s", next_hdd(SLOT_HDD2));
    }
    if (ui_open())
        return 1;
    while (!pages[page].present())
        page = (page + 1) % PAGES;
    for (;;) {
        const struct page *p = &pages[page];
        int key;
        if (rebuild) {
            row_count = 0;
            p->build();
            if (select_id) {
                selected_id[page] = select_id;
                select_id = 0;
            }
            selected = -1;
            for (i = 0; i < row_count; i++)
                if (rows[i].id && rows[i].id == selected_id[page])
                    selected = i;
            if (selected < 0)
                selected = first_selectable();
            rebuild = 0;
        }
        if (selected >= 0) {
            if (selected < first)
                first = selected;
            if (selected >= first + LIST_ROWS)
                first = selected - LIST_ROWS + 1;
            /* Show the page's head when the first rows are not selectable. */
            if (first > 0 && selected < LIST_ROWS)
                first = 0;
        }
        draw(page, selected, first);
        key = ui_key(p->refresh);
        if (!key) {
            rebuild = 1;
            continue;
        }
        if (key == K_CLICK) {
            int h, row = first + mouse_y - LIST_TOP;
            key = 0;
            for (h = 0; h < hit_count; h++)
                if (mouse_y == hits[h].y && mouse_x >= hits[h].x && mouse_x < hits[h].x + hits[h].w)
                    key = hits[h].key;
            if (!key && mouse_y >= LIST_TOP && mouse_y < LIST_TOP + LIST_ROWS &&
                mouse_x < (p->label_width > 40 ? UI_W : MAIN_W) && selectable(row)) {
                if (row == selected)
                    key = K_ENTER;
                else {
                    selected = row;
                    selected_id[page] = rows[row].id;
                    continue;
                }
            }
            if (key >= 0x20000) {
                page = key - 0x20000;
                first = 0;
                rebuild = 1;
                ui_set_status("");
                continue;
            }
            if (!key)
                continue;
        }
        if (key == K_ESC || key == K_F10)
            break;
        if (key == K_TAB || key == K_RIGHT || key == K_STAB || key == K_LEFT) {
            int step = key == K_TAB || key == K_RIGHT ? 1 : PAGES - 1;
            do
                page = (page + step) % PAGES;
            while (!pages[page].present());
            first = 0;
            rebuild = 1;
            ui_set_status("");
            continue;
        }
        if (key == K_UP || key == K_WHEEL_UP || key == K_DOWN || key == K_WHEEL_DOWN || key == K_PGUP ||
            key == K_PGDN || key == K_HOME || key == K_END) {
            int step = key == K_UP || key == K_WHEEL_UP || key == K_PGUP || key == K_HOME ? -1 : 1;
            int count = key == K_PGUP || key == K_PGDN ? LIST_ROWS : key == K_HOME || key == K_END ? MAX_ROWS : 1;
            int at = selected;
            while (count-- > 0) {
                int next = at + step;
                while (next >= 0 && next < row_count && !selectable(next))
                    next += step;
                if (!selectable(next))
                    break;
                at = next;
            }
            if (at >= 0) {
                selected = at;
                selected_id[page] = rows[at].id;
            }
            continue;
        }
        /* A letter: the next row whose label starts with it. */
        if (key > 0x20 && key < 0x7f && row_count) {
            for (i = 1; i <= row_count; i++) {
                int at = (selected + i + row_count) % row_count;
                const char *s = rows[at].label;
                while (*s == ' ')
                    s++;
                if (selectable(at) && (*s | 0x20) == (key | 0x20)) {
                    selected = at;
                    selected_id[page] = rows[at].id;
                    break;
                }
            }
            continue;
        }
        if (selected >= 0 && (key == K_ENTER || key == ' ' || (key == K_DEL && (p->files & 1)) ||
                              ((key == K_F2 || key == K_F5) && (p->files & 2))))
            p->act(rows[selected].id, key == ' ' ? K_ENTER : key);
        else if ((key == K_F3 || key == K_F4 || key == K_F6 || key == K_F7) && (p->files & 2))
            p->act(selected >= 0 ? rows[selected].id : 0, key);
        else
            continue;
        rebuild = 1;
    }
    if (card_ready() && !cfg_load() &&
        (stricmp(master, next_hdd(SLOT_HDD)) || stricmp(slave, next_hdd(SLOT_HDD2))) &&
        ui_confirm("Hard disks", "Drive changes take effect at the next boot. Restart the PC now?")) {
        ui_close();
        reboot();
    }
    ui_close();
    return 0;
}
