#define INCL_WIN
#define INCL_DOS
#include <os2.h>
#include <process.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>

#include "ids.h"
#define QWORD FAT_QWORD
#include "card.h"
#include "cfg.h"
#include "fp486.h"

#define TITLE "FP-486 Board Manager"
#define DONE (WM_USER + 1)
static HWND dialog, book, drives, files, network, sound, display, system_page;
static ULONG file_page;
static char directory[260];
static const char *boot_names[] = { "Hard disk", "Floppy A", "CD-ROM" };
static const char *models[] = { "Sound Blaster 2.0", "Sound Blaster Pro 2", "Sound Blaster 16" };
static const char *rates[] = { "60 Hz in every mode", "Native 70 Hz modes" };
static const char *irqs[] = { "2", "5", "7", "10" };
static const char *channels[] = { "0", "1", "3", "5", "6", "7" };
static const int types[] = { 3, 4, 6 };

typedef int (*Command)(int, char **);
static Command command;
static char args[4][260], message[768];
static int count, busy, scanning;
static volatile int cancelled;

u32 pm_ticks(void)
{
    ULONG ms;
    DosQuerySysInfo(QSV_MS_COUNT, QSV_MS_COUNT, &ms, sizeof(ms));
    return ms / 55;
}

void pm_pause(void) { DosSleep(1); }
int copy_stopped(void) { return cancelled; }
void reboot(void) { outs("Use Shut down on the OS/2 desktop."); }

int out(const char *format, ...)
{
    va_list ap;
    char line[768];
    int n;
    va_start(ap, format);
    n = vsnprintf(line, sizeof(line), format, ap);
    va_end(ap);
    if (*line == '\r') {
        WinSetDlgItemText(dialog, STATUS, line + 1);
    } else {
        strncat(message, line, sizeof(message) - strlen(message) - 1);
    }
    return n;
}

int outs(const char *s) { return out("%s\n", s); }
int outc(int c) { return out("%c", c); }
int usage_error(const char *arg)
{
    (void)arg;
    outs("Invalid name or setting.");
    return 1;
}

static void center(HWND window)
{
    SWP pos;
    WinQueryWindowPos(window, &pos);
    WinSetWindowPos(window, HWND_TOP,
        (WinQuerySysValue(HWND_DESKTOP, SV_CXSCREEN) - pos.cx) / 2,
        (WinQuerySysValue(HWND_DESKTOP, SV_CYSCREEN) - pos.cy) / 2,
        0, 0, SWP_MOVE | SWP_SHOW | SWP_ACTIVATE);
}

static int selected(HWND page, int id)
{
    return (SHORT)SHORT1FROMMR(WinSendDlgItemMsg(page, id, LM_QUERYSELECTION, MPFROMSHORT(LIT_FIRST), 0));
}

static int insert(HWND page, int id, const char *text)
{
    return SHORT1FROMMR(WinSendDlgItemMsg(page, id, LM_INSERTITEM, MPFROMSHORT(LIT_END), MPFROMP(text)));
}

static void select_item(HWND page, int id, int index)
{
    WinSendDlgItemMsg(page, id, LM_SELECTITEM, MPFROMSHORT(index), MPFROMSHORT(TRUE));
}

static void choices(HWND page, int id, const char **names, int n)
{
    int i;
    for (i = 0; i < n; ++i)
        insert(page, id, names[i]);
    select_item(page, id, 0);
}

static void show_directory(void)
{
    DIR dir;
    FILINFO info;
    FRESULT r;
    char text[320], size[32];
    int index;
    WinSendDlgItemMsg(files, LIST, LM_DELETEALL, 0, 0);
    snprintf(text, sizeof(text), "SD   \\%s", directory);
    WinSetDlgItemText(files, PATH, text);
    r = f_opendir(&dir, directory);
    if (r == FR_OK) {
        while ((r = f_readdir(&dir, &info)) == FR_OK && *info.fname) {
            int kind = info.fattrib & AM_DIR ? -1 : image_kind(info.fname, info.fsize);
            format_size(size, sizeof(size), info.fsize);
            snprintf(text, sizeof(text), "%s    %s", info.fname, kind < 0 ? "<DIR>" : size);
            index = insert(files, LIST, text);
            WinSendDlgItemMsg(files, LIST, LM_SETITEMHANDLE, MPFROMSHORT(index),
                              MPFROM2SHORT(strlen(info.fname), kind));
        }
        f_closedir(&dir);
    }
    if (r != FR_OK)
        out("SD card: %s\n", fs_error(r));
    format_size(size, sizeof(size), (unsigned long long)card_sectors() * 512);
    snprintf(text, sizeof(text), "%s SD card    %u MHz    %d entries", size, card_clock_hz() / 1000000,
             (int)WinSendDlgItemMsg(files, LIST, LM_QUERYITEMCOUNT, 0, 0));
    WinSetDlgItemText(files, CARD, text);
}

static void refresh_drives(void)
{
    int i;
    char text[320];
    const char *hdd, *error = cfg_load();
    u32 once;
    if (error) {
        outs(error);
        return;
    }
    for (i = 0; i < SLOT_COUNT; i++) {
        struct slot slot;
        const char *name;
        slot_query(i, &slot);
        name = slot_name(i, &slot);
        if (!slot.count)
            strcpy(text, "(empty)");
        else if (name)
            snprintf(text, sizeof(text), "%s%s", name, slot.read_only && i == SLOT_FDD ? " (read only)" : "");
        else
            snprintf(text, sizeof(text), "Sector %u", slot.base);
        WinSetDlgItemText(drives, i == SLOT_HDD2 ? HDD2 : HDD + i, text);
    }
    i = boot_first() - 1;
    once = in32(SD_BOOT);
    if (once < BOOT_HDD || once > BOOT_CD)
        once = 0;
    WinCheckButton(system_page, ONCE, once != 0);
    select_item(system_page, BOOT, once ? (int)once - 1 : i);
    hdd = next_hdd(SLOT_HDD);
    WinSetDlgItemText(system_page, NEXTBOOT, *hdd ? hdd : "(disabled)");
    hdd = next_hdd(SLOT_HDD2);
    WinSetDlgItemText(system_page, NEXTBOOT2, *hdd ? hdd : "(disabled)");
}

static void refresh_network(void)
{
    struct wlan_info w;
    char text[144];
    if (scanning) {
        struct wlan_network nets[28];
        int i, n = wlan_scan(nets, 28);
        if (n < 0)
            outs("Network scan failed.");
        else {
            WinSendDlgItemMsg(network, SSID, LM_DELETEALL, 0, 0);
            for (i = 0; i < n; i++)
                insert(network, SSID, nets[i].ssid);
            out("%d networks found.", n);
        }
    }
    if (!wlan_present() || wlan_query(&w, 36)) {
        WinSetDlgItemText(network, WIFI, "Pico wireless control unavailable");
        WinSetDlgItemText(network, SIGNAL, "");
        return;
    }
    snprintf(text, sizeof(text), "%s   %s", wlan_state_name(w.state), w.ssid);
    WinSetDlgItemText(network, WIFI, text);
    snprintf(text, sizeof(text), "%02X-%02X-%02X-%02X-%02X-%02X   %d dBm   b/g%s",
             w.mac[0], w.mac[1], w.mac[2], w.mac[3], w.mac[4], w.mac[5], w.rssi, w.allow_n ? "/n" : "");
    WinSetDlgItemText(network, SIGNAL, text);
    if (!scanning) {
        WinSetDlgItemText(network, SSID, w.ssid);
        WinCheckButton(network, ALLOW_N, w.allow_n);
    }
}

static void refresh_settings(void)
{
    int present = synth_present();
    unsigned sb = inpw(SB_CONFIG), state = present ? synth_state() : 0;
    unsigned pico = inp(PICO_STATUS);
    int i;
    char text[128];
    for (i = 0; i < 3; ++i)
        if (types[i] == (sb & 15))
            select_item(sound, MODEL, i);
    for (i = 0; i < 4; ++i)
        if (atoi(irqs[i]) == ((sb >> 4) & 15))
            select_item(sound, IRQNUM, i);
    for (i = 0; i < 6; ++i) {
        if (i < 3 && atoi(channels[i]) == ((sb >> 8) & 15))
            select_item(sound, DMA8, i);
        if (atoi(channels[i]) == (sb >> 12))
            select_item(sound, DMA16, i);
    }
    WinSetDlgItemText(sound, SYNTH, !present ? "Unavailable in this FPGA image" :
                      state & SYNTH_RUNNING ? synth_model(state) : "Stopped");
    WinEnableWindow(WinWindowFromID(sound, STOP), !!(state & SYNTH_RUNNING));
    snprintf(text, sizeof(text), "Pico link %s     HDMI %s     Clock %s",
             pico & 1 ? "up" : "down", pico & 2 ? "connected" : "unplugged",
             pico & 0x10 ? (pico & 0x20 ? "error" : "set") : "not set");
    WinSetDlgItemText(system_page, BOARD, text);
}

/* The HDMI output: what the worker last read for the page, and what the page
   chose. The worker uses them while it runs, the window otherwise. */
static struct monitor monitor;
static struct video_mode mode_now, mode_old, mode_wanted;
static int look_now, look_wanted;

static void refresh_display(int read)
{
    static const int items[] = { MODES, FILTER, CRT, USEMODE };
    int i, known, present = hdmi_present();
    char text[160], mode[32];
    select_item(display, RATE, video_own_rate());
    for (i = 0; i < 4; i++)
        WinEnableWindow(WinWindowFromID(display, items[i]), present);
    if (!present) {
        WinSetDlgItemText(display, SCREENINFO, "The HDMI mode of this FPGA image is fixed.");
        return;
    }
    hdmi_mode(&mode_now);
    look_now = hdmi_filter() | (hdmi_crt() ? 4 : 0);
    select_item(display, FILTER, look_now & 3);
    WinCheckButton(display, CRT, look_now >> 2);
    if (read) {
        known = hdmi_monitor(&monitor);
        WinSetDlgItemText(display, SCREENINFO, !known ? "The monitor's EDID cannot be read. It may not take all of these modes." :
                          monitor.name[0] ? monitor.name : "Monitor without a name");
        WinSendDlgItemMsg(display, MODES, LM_DELETEALL, 0, 0);
        for (i = 0; i < monitor.count; i++) {
            hdmi_format(mode, sizeof(mode), &monitor.modes[i]);
            snprintf(text, sizeof(text), "%s%s", mode, i == monitor.preferred ? "  (preferred)" : "");
            insert(display, MODES, text);
        }
    }
    for (i = 0; i < monitor.count; i++)
        if (hdmi_same(&monitor.modes[i], &mode_now))
            select_item(display, MODES, i);
}

static int use_mode(int argc, char **argv)
{
    char text[32];
    (void)argc;
    (void)argv;
    if (look_wanted != look_now)
        hdmi_look(look_wanted & 3, look_wanted & 4);
    hdmi_format(text, sizeof(text), &mode_wanted);
    if (!hdmi_same(&mode_wanted, &mode_now) && !hdmi_switch(&monitor, &mode_wanted)) {
        out("The clock for %s did not start.\n", text);
        return 1;
    }
    out("HDMI output: %s\n", text);
    return 0;
}

/* The same, but nobody asks about the mode that was there before. */
static int go_back(int argc, char **argv)
{
    return use_mode(argc, argv);
}

/* One worker owns FatFs and the board until DONE. Its PM queue lets it
 * send control messages while the dialog continues to dispatch input. */
static void worker(void *unused)
{
    HAB hab = WinInitialize(0);
    HMQ queue = WinCreateMsgQueue(hab, 0);
    char *argv[] = { args[0], args[1], args[2], args[3] };
    int failed = 0;
    (void)unused;
    if (command)
        failed = command(count, argv);
    else if (!scanning)
        fs_forget();
    memset(args, 0, sizeof(args));
    if (!scanning && (!command || command == cmd_hdd || command == cmd_hdd2 || command == cmd_boot ||
                      command == cmd_cd || command == cmd_fdd || command == cmd_ren))
        refresh_drives();
    if (!scanning && (!command || command == cmd_put || (command == cmd_fetch && count == 3) || command == cmd_del ||
                      command == cmd_md || command == cmd_new || command == cmd_ren))
        show_directory();
    if (!scanning && (!command || command == cmd_sb || command == cmd_synth))
        refresh_settings();
    if (!scanning && (!command || command == cmd_video || command == use_mode || command == go_back))
        refresh_display(!command);
    if (command == cmd_wlan && !failed)
        *message = 0; /* The network page shows the result of joining. */
    if (!command || command == cmd_wlan)
        refresh_network();
    WinPostMsg(dialog, DONE, MPFROMSHORT(failed), 0);
    WinDestroyMsgQueue(queue);
    WinTerminate(hab);
}

static void start(Command cmd, int argc)
{
    command = cmd;
    count = argc;
    busy = 1;
    cancelled = 0;
    *message = 0;
    WinEnableWindow(book, FALSE);
    WinEnableWindow(WinWindowFromID(dialog, REFRESH), FALSE);
    WinEnableWindow(WinWindowFromID(dialog, CANCELCOPY),
                    cmd == cmd_fetch || cmd == cmd_send || cmd == cmd_get || cmd == cmd_put);
    WinSetDlgItemText(dialog, STATUS, scanning ? "Scanning..." : cmd ? "Working..." : "Reading board...");
    if (_beginthread(worker, NULL, 131072, NULL) == -1) {
        outs("Cannot create worker thread.");
        WinPostMsg(dialog, DONE, MPFROMSHORT(1), 0);
    }
}

static int confirm(const char *text)
{
    return WinMessageBox(HWND_DESKTOP, dialog, text, TITLE, 0,
                         MB_YESNO | MB_DEFBUTTON2 | MB_QUERY) == MBID_YES;
}

static int prompt_id;
static MRESULT EXPENTRY prompt(HWND wnd, ULONG msg, MPARAM a, MPARAM b)
{
    if (msg == WM_INITDLG) {
        WinSetWindowText(wnd, prompt_id == NEWDISK ? "New disk image" : prompt_id == MKDIR ?
                         "New folder" : prompt_id == RENAME ? "Rename" : "Copy from PC (sdput --serve)");
        WinShowWindow(WinWindowFromID(wnd, SIZELABEL), prompt_id == NEWDISK);
        WinShowWindow(WinWindowFromID(wnd, SIZEEDIT), prompt_id == NEWDISK);
        WinSendDlgItemMsg(wnd, NAME, EM_SETTEXTLIMIT, MPFROMSHORT(sizeof(directory) - 2 - strlen(directory)), 0);
        WinSetDlgItemText(wnd, NAME, (char *)b);
        center(wnd);
    } else if (msg == WM_COMMAND && SHORT1FROMMP(a) == DID_OK) {
        char name[260];
        if (!WinQueryDlgItemText(wnd, NAME, sizeof(name), name))
            return 0;
        if (prompt_id == FETCH) {
            strcpy(args[0], name);
            join_path(args[1], sizeof(args[1]), directory, name);
            strcpy(args[2], "/V");
        } else {
            join_path(args[prompt_id == RENAME], sizeof(args[0]), directory, name);
            if (prompt_id == NEWDISK)
                WinQueryDlgItemText(wnd, SIZEEDIT, sizeof(args[1]), args[1]);
        }
        WinDismissDlg(wnd, DID_OK);
        return 0;
    }
    return WinDefDlgProc(wnd, msg, a, b);
}

/* Without an answer in time, the old mode comes back. */
static MRESULT EXPENTRY keep_mode(HWND wnd, ULONG msg, MPARAM a, MPARAM b)
{
    static u32 start;
    static int left;
    if (msg == WM_INITDLG) {
        start = pm_ticks();
        left = 0;
        WinStartTimer(WinQueryAnchorBlock(wnd), wnd, 1, 200);
        center(wnd);
        WinSendMsg(wnd, WM_TIMER, MPFROMSHORT(1), 0);
    } else if (msg == WM_TIMER && SHORT1FROMMP(a) == 1) {
        int now = HDMI_CONFIRM_SECONDS - (int)((pm_ticks() - start) * 10 / 182);
        char text[120], mode[32];
        if (now <= 0)
            WinDismissDlg(wnd, DID_CANCEL);
        else if (now != left) {
            left = now;
            hdmi_format(mode, sizeof(mode), &mode_wanted);
            snprintf(text, sizeof(text), "This is %s. Keep it?\nWithout an answer, the old mode is back in %d seconds.",
                     mode, left);
            WinSetDlgItemText(wnd, KEEPTEXT, text);
        }
        return 0;
    } else if (msg == WM_DESTROY)
        WinStopTimer(WinQueryAnchorBlock(wnd), wnd, 1);
    return WinDefDlgProc(wnd, msg, a, b);
}

static void media(Command cmd, const char *path)
{
    int n = 1;
    if (path != args[0])
        strcpy(args[0], path);
    if (cmd == cmd_fdd && WinQueryButtonCheckstate(drives, RO))
        strcpy(args[n++], "/RO");
    if (WinQueryButtonCheckstate(drives, SAVE))
        strcpy(args[n++], "/S");
    start(cmd, n);
}

static MRESULT EXPENTRY select_disk(HWND wnd, ULONG msg, MPARAM a, MPARAM b)
{
    if (msg == WM_COMMAND) {
        WinDismissDlg(wnd, SHORT1FROMMP(a));
        return 0;
    }
    return WinDefDlgProc(wnd, msg, a, b);
}

static void file_action(int id)
{
    char name[320] = "", question[360];
    int kind = KIND_OTHER;
    if (id == UPDIR) {
        char *p = strrchr(directory, '\\');
        *(p ? p : directory) = 0;
        start(NULL, 0);
        return;
    }
    if (id == USE || id == GET || id == DELETEFILE || id == RENAME) {
        int i = selected(files, LIST);
        MRESULT item;
        if (i < 0) {
            WinSetDlgItemText(dialog, STATUS, "Select a file or folder first.");
            return;
        }
        item = WinSendDlgItemMsg(files, LIST, LM_QUERYITEMHANDLE, MPFROMSHORT(i), 0);
        WinSendDlgItemMsg(files, LIST, LM_QUERYITEMTEXT, MPFROM2SHORT(i, sizeof(name)), MPFROMP(name));
        name[SHORT1FROMMR(item)] = 0;
        kind = (SHORT)SHORT2FROMMR(item);
        if (strlen(directory) + strlen(name) + 1 >= sizeof(directory)) {
            WinSetDlgItemText(dialog, STATUS, "The path is too long.");
            return;
        }
        join_path(args[0], sizeof(args[0]), directory, name);
    }
    if (id == USE) {
        if (kind < 0) {
            strcpy(directory, args[0]);
            start(NULL, 0);
        } else if (kind == KIND_FLOPPY || kind == KIND_CD) {
            media(kind == KIND_CD ? cmd_cd : cmd_fdd, args[0]);
        } else if (kind == KIND_HDD) {
            ULONG choice = WinDlgBox(HWND_DESKTOP, dialog, select_disk, 0, SELECTDISK, NULL);
            if (choice == HDD || choice == HDD2)
                start(choice == HDD ? cmd_hdd : cmd_hdd2, 1);
        } else if (!stricmp(extension(name), ".PAK")) {
            if (confirm("Load this file into the MIDI synthesizer?"))
                start(cmd_synth, 1);
        } else
            WinSetDlgItemText(dialog, STATUS, "Choose a disk image or synthesizer ROM.");
    } else if (id == DELETEFILE) {
        snprintf(question, sizeof(question), "Delete %s from the SD card?", name);
        if (confirm(question))
            start(cmd_del, 1);
    } else if (id == PUT || id == GET || id == PCGET || id == PCSEND) {
        FILEDLG fd;
        int source = id == PUT || id == PCSEND;
        if (kind < 0)
            return;
        memset(&fd, 0, sizeof(fd));
        fd.cbSize = sizeof(fd);
        fd.fl = FDS_CENTER | (source ? FDS_OPEN_DIALOG : FDS_SAVEAS_DIALOG);
        fd.pszTitle = id == PCGET ? "Save PC file under the same name (sdput --serve)" :
                      id == PCSEND ? "Send to PC (sdput --receive)" :
                      id == PUT ? "Copy to SD card" : "Save to OS/2";
        strcpy(fd.szFullFile, source ? "*.*" : name);
        if (!WinFileDlg(HWND_DESKTOP, dialog, &fd) || fd.lReturn != DID_OK)
            return;
        if (id == PCSEND) {
            strcpy(args[0], fd.szFullFile);
            start(cmd_send, 1);
        } else if (id == PUT) {
            strcpy(args[0], fd.szFullFile);
            if (*directory)
                strcpy(args[1], directory);
            start(cmd_put, *directory ? 2 : 1);
        } else {
            FILESTATUS3 stat;
            if (!DosQueryPathInfo(fd.szFullFile, FIL_STANDARD, &stat, sizeof(stat)) &&
                !confirm("Replace the existing OS/2 file?"))
                return;
            strcpy(args[1], fd.szFullFile);
            if (id == PCGET) {
                const char *leaf = strrchr(fd.szFullFile, '\\');
                strcpy(args[0], leaf ? leaf + 1 : fd.szFullFile);
                strcpy(args[2], "/G");
                strcpy(args[3], "/Y");
                start(cmd_fetch, 4);
            } else
                start(cmd_get, 2);
        }
    } else {
        prompt_id = id;
        if (WinDlgBox(HWND_DESKTOP, dialog, prompt, 0, PROMPT, name) == DID_OK)
            start(id == MKDIR ? cmd_md : id == NEWDISK ? cmd_new : id == RENAME ? cmd_ren : cmd_fetch,
                  id == MKDIR ? 1 : id == FETCH ? 3 : 2);
    }
}

static void action(int id)
{
    if (busy)
        return;
    switch (id) {
    case REFRESH: start(NULL, 0); break;
    case BROWSE: WinSendMsg(book, BKM_TURNTOPAGE, MPFROMLONG(file_page), 0); break;
    case EJECTF: case NEXTDISK: media(cmd_fdd, id == EJECTF ? "/E" : "/NEXT"); break;
    case EJECTC: case NEXTCD: media(cmd_cd, id == EJECTC ? "/E" : "/NEXT"); break;
    case NOHDD: case NOHDD2:
        if (confirm(id == NOHDD ? "Disable the primary master at startup?" : "Disable the primary slave at startup?")) {
            strcpy(args[0], "/NONE");
            start(id == NOHDD ? cmd_hdd : cmd_hdd2, 1);
        }
        break;
    case SCAN: scanning = 1; start(NULL, 0); break;
    case CONNECT:
        WinQueryDlgItemText(network, SSID, 33, args[0]);
        WinQueryDlgItemText(network, PASSWORD, 65, args[1]);
        WinSetDlgItemText(network, PASSWORD, "");
        strcpy(args[2], WinQueryButtonCheckstate(network, ALLOW_N) ? "/N" : "/G");
        strcpy(args[3], "/NS");
        start(cmd_wlan, WinQueryButtonCheckstate(network, REMEMBER) ? 3 : 4);
        break;
    case SETCLOCK:
        strcpy(args[0], "/SYNC");
        start(cmd_time, 1);
        break;
    case DISCONNECT:
        if (confirm("Disconnect and remove the saved network from the SD card?")) {
            strcpy(args[0], "/OFF");
            start(cmd_wlan, 1);
        }
        break;
    case SETBOOT:
        strcpy(args[0], selected(system_page, BOOT) == 2 ? "CD" :
                        selected(system_page, BOOT) == 1 ? "FDD" : "HDD");
        strcpy(args[1], "/ONCE");
        start(cmd_boot, WinQueryButtonCheckstate(system_page, ONCE) ? 2 : 1);
        break;
    case SETRATE:
        strcpy(args[0], selected(display, RATE) ? "/70" : "/60");
        start(cmd_video, 1);
        break;
    case USEMODE: {
        int n = selected(display, MODES);
        mode_old = mode_now;
        mode_wanted = n >= 0 && n < monitor.count ? monitor.modes[n] : mode_now;
        look_wanted = selected(display, FILTER) | (WinQueryButtonCheckstate(display, CRT) ? 4 : 0);
        start(use_mode, 0);
        break;
    }
    case SETSB:
        if (!confirm("Reset the Sound Blaster and change its resources? OS/2 drivers must use the same settings."))
            break;
        sprintf(args[0], "/T:%d", types[selected(sound, MODEL)]);
        sprintf(args[1], "/I:%s", irqs[selected(sound, IRQNUM)]);
        sprintf(args[2], "/D:%s", channels[selected(sound, DMA8)]);
        sprintf(args[3], "/H:%s", channels[selected(sound, DMA16)]);
        start(cmd_sb, 4);
        break;
    case STOP: strcpy(args[0], "/STOP"); start(cmd_synth, 1); break;
    default:
        if ((id >= UPDIR && id <= NEWDISK) || id == PCGET || id == PCSEND)
            file_action(id);
    }
}

static MRESULT EXPENTRY page_proc(HWND wnd, ULONG msg, MPARAM a, MPARAM b)
{
    if (msg == WM_COMMAND) {
        action(SHORT1FROMMP(a));
        return 0;
    }
    if (msg == WM_CONTROL && SHORT2FROMMP(a) == LN_ENTER && (SHORT1FROMMP(a) == LIST || SHORT1FROMMP(a) == MODES)) {
        action(SHORT1FROMMP(a) == LIST ? USE : USEMODE);
        return 0;
    }
    return WinDefDlgProc(wnd, msg, a, b);
}

static HWND page(int resource, const char *tab)
{
    ULONG id = (ULONG)WinSendMsg(book, BKM_INSERTPAGE, 0, MPFROM2SHORT(BKA_MAJOR | BKA_AUTOPAGESIZE, BKA_LAST));
    HWND wnd = WinLoadDlg(book, book, page_proc, 0, resource, NULL);
    WinSendMsg(book, BKM_SETTABTEXT, MPFROMLONG(id), MPFROMP(tab));
    WinSendMsg(book, BKM_SETPAGEWINDOWHWND, MPFROMLONG(id), MPFROMHWND(wnd));
    if (resource == FILES)
        file_page = id;
    return wnd;
}

static MRESULT EXPENTRY manager(HWND wnd, ULONG msg, MPARAM a, MPARAM b)
{
    switch (msg) {
    case WM_INITDLG:
        dialog = wnd;
        WinSendMsg(wnd, WM_SETICON, MPFROMLONG(WinLoadPointer(HWND_DESKTOP, 0, 1)), 0);
        book = WinWindowFromID(wnd, BOOK);
        WinSendMsg(book, BKM_SETDIMENSIONS, MPFROM2SHORT(76, 29), MPFROMSHORT(BKA_MAJORTAB));
        drives = page(DRIVES, "Drives");
        files = page(FILES, "SD card");
        network = page(NETWORK, "Network");
        sound = page(SOUND, "Sound");
        display = page(DISPLAY, "Display");
        system_page = page(SYSTEMPAGE, "System");
        choices(sound, MODEL, models, 3);
        choices(sound, IRQNUM, irqs, 4);
        choices(sound, DMA8, channels, 3);
        choices(sound, DMA16, channels, 6);
        choices(system_page, BOOT, boot_names, 3);
        choices(display, RATE, rates, 2);
        choices(display, FILTER, (const char **)hdmi_filters, 3);
        WinCheckButton(network, REMEMBER, TRUE);
        WinSendDlgItemMsg(network, PASSWORD, EM_SETTEXTLIMIT, MPFROMSHORT(64), 0);
        center(wnd);
        start(NULL, 0);
        return 0;
    case WM_COMMAND:
        if (SHORT1FROMMP(a) == CANCELCOPY)
            cancelled = 1;
        else if (SHORT1FROMMP(a) != DID_CANCEL)
            action(SHORT1FROMMP(a));
        else if (!busy)
            WinDismissDlg(wnd, 0);
        return 0;
    case DONE: {
        char *result = message;
        busy = scanning = 0;
        WinEnableWindow(book, TRUE);
        WinEnableWindow(WinWindowFromID(wnd, REFRESH), TRUE);
        WinEnableWindow(WinWindowFromID(wnd, CANCELCOPY), FALSE);
        if (SHORT1FROMMP(a) && !cancelled)
            WinMessageBox(HWND_DESKTOP, wnd, *message ? message : "Operation failed.", TITLE, 0, MB_OK | MB_ERROR);
        else if (command == cmd_time && !cancelled)
            /* The report is longer than the status line. */
            WinMessageBox(HWND_DESKTOP, wnd, message, TITLE, 0, MB_OK | MB_INFORMATION);
        if (command == cmd_fetch || command == cmd_send) {
            /* The first line can describe a failed link before fallback. */
            size_t n = strlen(message);
            while (n && (message[n-1] == '\n' || message[n-1] == '\r'))
                message[--n] = 0;
            if (strrchr(message, '\n'))
                result = strrchr(message, '\n') + 1;
        }
        result[strcspn(result, "\r\n")] = 0;
        WinSetDlgItemText(wnd, STATUS, cancelled ? "Cancelled" : SHORT1FROMMP(a) ? "Operation failed" :
                          *result ? result : "Ready");
        if (SHORT1FROMMP(a))
            return 0;
        if (command == use_mode && !hdmi_same(&mode_wanted, &mode_old) &&
            WinDlgBox(HWND_DESKTOP, wnd, keep_mode, 0, KEEP, NULL) != DID_OK) {
            mode_wanted = mode_old;
            start(go_back, 0);
        }
        return 0;
    }
    case WM_CLOSE:
        if (busy)
            return 0;
        break;
    }
    return WinDefDlgProc(wnd, msg, a, b);
}

int main(void)
{
    HAB hab = WinInitialize(0);
    HMQ queue = WinCreateMsgQueue(hab, 0);
    HMTX lock;
    if (!DosCreateMutexSem("\\SEM32\\FP486PM", &lock, 0, FALSE)) {
        WinDlgBox(HWND_DESKTOP, HWND_DESKTOP, manager, 0, MAIN, NULL);
        DosCloseMutexSem(lock);
    } else
        WinMessageBox(HWND_DESKTOP, HWND_DESKTOP, "Board Manager is already running.", TITLE, 0, MB_OK);
    WinDestroyMsgQueue(queue);
    WinTerminate(hab);
    return 0;
}
