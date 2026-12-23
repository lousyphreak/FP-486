/* FP-486 Control's window, its icon in the taskbar's tray, its settings,
 * and how it gets onto the PC from its floppy. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fp486w.h"

#define CINTERFACE
#define COBJMACROS
#include <objbase.h>
#include <shlobj.h>

HINSTANCE instance;
HWND main_window;
HFONT bold_font;
struct board board;

static HWND tabs, status, pages[PAGES], progress;
static int page;
static HICON icon_big, icon_small;
static UINT taskbar_created;
static POINT least;
static int leaving, tray_shown;
static char note[160];

static const struct { const char *name; int dialog; DLGPROC proc; } page_list[PAGES] = {
    { "Drives", IDD_DRIVES, drives_proc },   { "SD Card", IDD_CARD, card_proc },
    { "Network", IDD_NETWORK, network_proc }, { "Sound", IDD_SOUND, sound_proc },
    { "Display", IDD_DISPLAY, display_proc }, { "System", IDD_SYSTEM, system_proc },
};

int message(UINT style, const char *title, const char *format, ...)
{
    char text[1400];
    va_list args;
    va_start(args, format);
    _vsnprintf(text, sizeof(text) - 1, format, args);
    va_end(args);
    text[sizeof(text) - 1] = 0;
    return MessageBox(main_window, text, title, style | (IsWindowVisible(main_window) ? 0 : MB_SETFOREGROUND));
}

/* ---- Settings -------------------------------------------------------------------- */

#define KEY "Software\\FP-486\\Control"
#define RUN_KEY "Software\\Microsoft\\Windows\\CurrentVersion\\Run"

static int read_text(const char *key, const char *name, char *text, u32 size)
{
    HKEY k;
    DWORD type, n = size - 1;
    LONG r;
    memset(text, 0, size);
    if (RegOpenKeyEx(HKEY_CURRENT_USER, key, 0, KEY_READ, &k))
        return 0;
    r = RegQueryValueEx(k, name, NULL, &type, (BYTE *)text, &n);
    RegCloseKey(k);
    if (r || type != REG_SZ) {
        text[0] = 0;
        return 0;
    }
    return 1;
}

/* text NULL: removed. */
static void write_text(const char *key, const char *name, const char *text)
{
    HKEY k;
    DWORD existed;
    if (RegCreateKeyEx(HKEY_CURRENT_USER, key, 0, NULL, 0, KEY_WRITE, NULL, &k, &existed))
        return;
    if (text)
        RegSetValueEx(k, name, 0, REG_SZ, (const BYTE *)text, strlen(text) + 1);
    else
        RegDeleteValue(k, name);
    RegCloseKey(k);
}

void setting_text(const char *name, char *text, u32 size)
{
    read_text(KEY, name, text, size);
}

void set_setting_text(const char *name, const char *text)
{
    write_text(KEY, name, text);
}

int setting(const char *name, int otherwise)
{
    char text[20];
    return read_text(KEY, name, text, sizeof(text)) ? atoi(text) : otherwise;
}

void set_setting(const char *name, int value)
{
    char text[20];
    sprintf(text, "%d", value);
    write_text(KEY, name, text);
}

int autostart(void)
{
    char text[MAX_PATH + 20];
    return read_text(RUN_KEY, APP, text, sizeof(text));
}

static void run_at_start(const char *program)
{
    char text[MAX_PATH + 20];
    sprintf(text, "\"%s\" /TRAY", program);
    write_text(RUN_KEY, APP, text);
}

void set_autostart(int on)
{
    char path[MAX_PATH];
    if (!on) {
        write_text(RUN_KEY, APP, NULL);
        return;
    }
    GetModuleFileName(NULL, path, sizeof(path));
    run_at_start(path);
}

int recent(const char *list, int n, char *path)
{
    char name[40];
    sprintf(name, "%s%d", list, n);
    setting_text(name, path, PATH_LEN);
    return path[0] != 0;
}

void recent_add(const char *list, const char *path)
{
    char all[RECENT][PATH_LEN], name[40];
    int i, n = 1;
    _snprintf(all[0], PATH_LEN - 1, "%s", path);
    all[0][PATH_LEN - 1] = 0;
    for (i = 0; i < RECENT && n < RECENT; i++)
        if (recent(list, i, all[n]) && stricmp(all[n], path))
            n++;
    for (i = 0; i < n; i++) {
        sprintf(name, "%s%d", list, i);
        set_setting_text(name, all[i]);
    }
}

/* ---- Setup ------------------------------------------------------------------------- */

/* A shortcut to the program in the Start menu. */
static void add_shortcut(const char *program)
{
    char folder[MAX_PATH];
    WCHAR wide[MAX_PATH + 40];
    LPITEMIDLIST list;
    IShellLink *link;
    IPersistFile *file;
    if (FAILED(CoInitialize(NULL)))
        return;
    if (!SHGetSpecialFolderLocation(NULL, CSIDL_PROGRAMS, &list) && SHGetPathFromIDList(list, folder) &&
        !CoCreateInstance(&CLSID_ShellLink, NULL, CLSCTX_INPROC_SERVER, &IID_IShellLink, (void **)&link)) {
        strcat(folder, "\\" APP ".lnk");
        MultiByteToWideChar(CP_ACP, 0, folder, -1, wide, MAX_PATH);
        link->lpVtbl->SetPath(link, program);
        if (!link->lpVtbl->QueryInterface(link, &IID_IPersistFile, (void **)&file)) {
            file->lpVtbl->Save(file, wide, TRUE);
            file->lpVtbl->Release(file);
        }
        link->lpVtbl->Release(link);
    }
    CoUninitialize();
}

/* From a floppy or CD, the program offers to copy itself to the hard disk.
   1 when it did, and runs from there. */
static int set_up(void)
{
    char from[MAX_PATH], to[MAX_PATH], root[4];
    HKEY k;
    DWORD type, n = MAX_PATH - 40;
    HWND old;
    UINT kind;
    int i;
    GetModuleFileName(NULL, from, sizeof(from));
    sprintf(root, "%.3s", from);
    kind = GetDriveType(root);
    if (kind != DRIVE_REMOVABLE && kind != DRIVE_CDROM)
        return 0;
    i = MessageBox(NULL, "Set up FP-486 Control on this PC?\n\n"
                   "It goes to the hard disk and the Start menu, and starts with Windows as an icon next to the clock.",
                   APP, MB_YESNOCANCEL | MB_ICONQUESTION);
    if (i != IDYES)
        return i == IDCANCEL;
    strcpy(to, "C:\\Program Files");
    if (!RegOpenKeyEx(HKEY_LOCAL_MACHINE, "Software\\Microsoft\\Windows\\CurrentVersion", 0, KEY_READ, &k)) {
        char text[MAX_PATH];
        memset(text, 0, sizeof(text));
        if (!RegQueryValueEx(k, "ProgramFilesDir", NULL, &type, (BYTE *)text, &n) && type == REG_SZ && text[0])
            strcpy(to, text);
        RegCloseKey(k);
    }
    CreateDirectory(to, NULL);
    strcat(to, "\\FP-486");
    CreateDirectory(to, NULL);
    strcat(to, "\\FP486W.EXE");
    /* An older one that runs goes first. */
    old = FindWindow(APP_CLASS, NULL);
    if (old)
        PostMessage(old, WM_QUIT_NOW, 0, 0);
    for (i = 0; i < 50 && FindWindow(APP_CLASS, NULL); i++)
        Sleep(100);
    for (i = 0; i < 10; i++) {
        if (CopyFile(from, to, FALSE))
            break;
        Sleep(200);
    }
    if (i == 10) {
        MessageBox(NULL, "The program could not be copied to the hard disk.", APP, MB_ICONSTOP);
        return 1;
    }
    SetFileAttributes(to, FILE_ATTRIBUTE_NORMAL);
    run_at_start(to);
    add_shortcut(to);
    sprintf(from, "\"%s\"", to);
    WinExec(from, SW_SHOWNORMAL);
    return 1;
}

/* ---- The tray icon -------------------------------------------------------------------- */

/* shell32 4.00 knows only the first version of the structure. */
enum { TRAY_SIZE = 88 };

static void tray(DWORD what)
{
    NOTIFYICONDATA n;
    char a[PATH_LEN], cd[PATH_LEN];
    memset(&n, 0, sizeof(n));
    n.cbSize = TRAY_SIZE;
    n.hWnd = main_window;
    n.uID = 1;
    n.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    n.uCallbackMessage = WM_TRAY;
    n.hIcon = icon_small;
    drive_text(SLOT_FDD, a, sizeof(a));
    drive_text(SLOT_CD, cd, sizeof(cd));
    sprintf(n.szTip, "FP-486  A: %.20s  CD: %.20s", leaf_name(a), leaf_name(cd));
    if (what != NIM_DELETE && !tray_shown)
        what = NIM_ADD;
    if (Shell_NotifyIcon(what, &n))
        tray_shown = what != NIM_DELETE;
}

enum {
    T_OPEN = 1, T_FDD_BROWSE, T_FDD_RO, T_FDD_EJECT, T_CD_BROWSE, T_CD_EJECT, T_WLAN, T_LEAVE, T_SYNTH_BROWSE,
    T_SYNTH_STOP, T_70, T_RESTART, T_EXIT, T_BOOT_ONCE = 50, T_FLOPPY = 100, T_DISC = 120, T_SYNTH = 140
};

static void add(HMENU menu, int id, int checked, const char *format, ...)
{
    char text[PATH_LEN + 60];
    va_list args;
    va_start(args, format);
    _vsnprintf(text, sizeof(text) - 1, format, args);
    va_end(args);
    text[sizeof(text) - 1] = 0;
    AppendMenu(menu, MF_STRING | (checked ? MF_CHECKED : 0), id, text);
}

static void rule(HMENU menu)
{
    AppendMenu(menu, MF_SEPARATOR, 0, NULL);
}

/* A menu that opens from an item. */
static void add_menu(HMENU menu, HMENU sub, const char *format, ...)
{
    char text[PATH_LEN + 60], name[PATH_LEN + 60];
    const char *p;
    size_t n = 0;
    va_list args;
    va_start(args, format);
    _vsnprintf(name, sizeof(name) - 1, format, args);
    va_end(args);
    name[sizeof(name) - 1] = 0;
    for (p = name; *p && n + 2 < sizeof(text); p++) {
        if (*p == '&')
            text[n++] = '&';
        text[n++] = *p;
    }
    text[n] = 0;
    AppendMenu(menu, MF_POPUP | MF_STRING, (UINT)sub, text);
}

/* The recent images, the current one marked. */
static char offered[3][RECENT][PATH_LEN];

static void add_recent(HMENU menu, int which, const char *list, const char *current, int id)
{
    int i, n = 0;
    for (i = 0; i < RECENT; i++)
        if (recent(list, i, offered[which][n])) {
            add(menu, id + n, !stricmp(offered[which][n], current), "%s", leaf_name(offered[which][n]));
            n++;
        }
    if (n)
        rule(menu);
}

static void tray_menu(void)
{
    static const char *const devices[] = { "As set", "Hard disk", "Floppy drive A", "CD-ROM drive" };
    HMENU menu = CreatePopupMenu(), fdd = CreatePopupMenu(), cd = CreatePopupMenu(), wlan = CreatePopupMenu(),
          synth = CreatePopupMenu(), boot = CreatePopupMenu();
    char text[PATH_LEN], image[PATH_LEN];
    POINT at;
    int id, i;

    add_recent(fdd, 0, "Floppy", board.drive[SLOT_FDD].name, T_FLOPPY);
    add(fdd, T_FDD_BROWSE, 0, "&Browse...");
    add(fdd, T_FDD_RO, board.drive[SLOT_FDD].sectors && board.drive[SLOT_FDD].read_only, "&Write-protected");
    add(fdd, T_FDD_EJECT, 0, "&Eject");
    if (!board.drive[SLOT_FDD].sectors) {
        EnableMenuItem(fdd, T_FDD_RO, MF_GRAYED);
        EnableMenuItem(fdd, T_FDD_EJECT, MF_GRAYED);
    }
    add_recent(cd, 1, "Disc", board.drive[SLOT_CD].name, T_DISC);
    add(cd, T_CD_BROWSE, 0, "&Browse...");
    add(cd, T_CD_EJECT, 0, "&Eject");
    if (!board.drive[SLOT_CD].sectors)
        EnableMenuItem(cd, T_CD_EJECT, MF_GRAYED);
    add(wlan, T_WLAN, 0, "&Join a network...");
    add(wlan, T_LEAVE, 0, "&Leave");
    setting_text("Synth0", image, sizeof(image));
    add_recent(synth, 2, "Synth", board.synth & SYNTH_RUNNING ? image : "?", T_SYNTH);
    add(synth, T_SYNTH_BROWSE, 0, "&Browse...");
    add(synth, T_SYNTH_STOP, 0, "&Stop");
    for (i = 0; i < 4; i++)
        add(boot, T_BOOT_ONCE + i, (int)board.boot_once == i, "%s", devices[i]);

    add(menu, T_OPEN, 0, "&Open " APP);
    SetMenuDefaultItem(menu, T_OPEN, FALSE);
    rule(menu);
    drive_text(SLOT_FDD, text, sizeof(text));
    add_menu(menu, fdd, "Floppy A: %s", leaf_name(text));
    drive_text(SLOT_CD, text, sizeof(text));
    add_menu(menu, cd, "CD-ROM: %s", leaf_name(text));
    rule(menu);
    wlan_text(text, sizeof(text));
    add_menu(menu, wlan, "WLAN: %s", text);
    if (board.synth_present)
        add_menu(menu, synth, "Synth: %s", board.synth & SYNTH_RUNNING ? synth_model(board.synth) : "stopped");
    if (board.video_present)
        add(menu, T_70, board.video_70, "&70 Hz video modes");
    rule(menu);
    add_menu(menu, boot, "Next boot from");
    add(menu, T_RESTART, 0, "&Restart...");
    rule(menu);
    add(menu, T_EXIT, 0, "E&xit");

    GetCursorPos(&at);
    /* Without these two calls, a click elsewhere leaves the menu open. */
    SetForegroundWindow(main_window);
    id = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, at.x, at.y, 0, main_window, NULL);
    PostMessage(main_window, WM_NULL, 0, 0);
    if (!board.synth_present)
        DestroyMenu(synth);
    DestroyMenu(menu);

    switch (id) {
    case 0: break;
    case T_OPEN: PostMessage(main_window, WM_SHOW_ME, 0, 0); break;
    case T_FDD_BROWSE: browse_drive(SLOT_FDD); break;
    case T_FDD_RO:
        if (board.drive[SLOT_FDD].name[0])
            insert_floppy(board.drive[SLOT_FDD].name, !board.drive[SLOT_FDD].read_only);
        break;
    case T_FDD_EJECT: eject(SLOT_FDD); break;
    case T_CD_BROWSE: browse_drive(SLOT_CD); break;
    case T_CD_EJECT: eject(SLOT_CD); break;
    case T_WLAN:
        SendMessage(main_window, WM_SHOW_ME, 0, 0);
        show_page(PAGE_NETWORK);
        break;
    case T_LEAVE: leave_network(); break;
    case T_SYNTH_BROWSE: browse_synth(); break;
    case T_SYNTH_STOP: stop_synth(); break;
    case T_70: set_video(!board.video_70); break;
    case T_RESTART: restart_windows("Restart the PC?"); break;
    case T_EXIT: PostMessage(main_window, WM_QUIT_NOW, 0, 0); break;
    default:
        if (id >= T_SYNTH)
            load_synth(offered[2][id - T_SYNTH]);
        else if (id >= T_DISC)
            insert_disc(offered[1][id - T_DISC]);
        else if (id >= T_FLOPPY)
            insert_floppy(offered[0][id - T_FLOPPY], 0);
        else
            set_boot_once(id - T_BOOT_ONCE);
    }
}

/* ---- The window -------------------------------------------------------------------------- */

HWND page_window(int n)
{
    return pages[n];
}

void show_page(int n)
{
    if (n == page && IsWindowVisible(pages[n]))
        return;
    ShowWindow(pages[page], SW_HIDE);
    page = n;
    TabCtrl_SetCurSel(tabs, n);
    ShowWindow(pages[n], SW_SHOW);
    pages_show();
}

static void status_text(int part, const char *text)
{
    static char shown[3][200];
    if (!strcmp(shown[part], text))
        return;
    _snprintf(shown[part], sizeof(shown[part]) - 1, "%s", text);
    SendMessage(status, SB_SETTEXT, part, (LPARAM)shown[part]);
}

/* The status line: what goes on, or the card. */
static void show_status(void)
{
    char text[200], a[24], b[24];
    if (note[0])
        status_text(0, note);
    else if (!board.ready)
        status_text(0, board.trouble);
    else {
        format_size(a, sizeof(a), board.room);
        format_size(b, sizeof(b), board.size);
        sprintf(text, "SD card: %s free of %s", a, b);
        status_text(0, text);
    }
    status_text(1, board.pico == 0xff ? "" : board.pico & 1 ? "Pico link up" : "Pico link down");
    if (board.wlan_answers && board.wlan.state == W_CONNECTED)
        sprintf(text, "WLAN %d dBm", board.wlan.rssi);
    else
        strcpy(text, board.wlan_present ? "No WLAN" : "");
    status_text(2, text);
}

void show_board(void)
{
    show_status();
    pages_show();
    tray(NIM_MODIFY);
}

void refresh(void)
{
    struct job *job;
    if (jobs_pending())
        return;
    job = job_new("", "", work_refresh, NULL);
    job->flags |= JOB_QUIET;
    job_start(job);
}

static void layout(void)
{
    RECT r, s;
    int parts[3], i;
    GetClientRect(main_window, &r);
    SendMessage(status, WM_SIZE, 0, 0);
    GetWindowRect(status, &s);
    r.bottom -= s.bottom - s.top;
    parts[0] = r.right - 210;
    parts[1] = r.right - 112;
    parts[2] = -1;
    SendMessage(status, SB_SETPARTS, 3, (LPARAM)parts);
    InflateRect(&r, -6, -6);
    MoveWindow(tabs, r.left, r.top, r.right - r.left, r.bottom - r.top, TRUE);
    TabCtrl_AdjustRect(tabs, FALSE, &r);
    for (i = 0; i < PAGES; i++)
        SetWindowPos(pages[i], HWND_TOP, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOACTIVATE);
    card_size();
}

static void build(HWND window)
{
    RECT r = { 0, 0, 300, 220 };
    HFONT font;
    LOGFONT lf;
    int i;
    main_window = window;
    SendMessage(window, WM_SETICON, ICON_BIG, (LPARAM)icon_big);
    SendMessage(window, WM_SETICON, ICON_SMALL, (LPARAM)icon_small);
    font = (HFONT)SendMessage(window, WM_GETFONT, 0, 0);
    GetObject(font, sizeof(lf), &lf);
    lf.lfWeight = FW_BOLD;
    bold_font = CreateFontIndirect(&lf);
    GetWindowRect(window, &r);
    least.x = r.right - r.left;
    least.y = r.bottom - r.top;
    tabs = GetDlgItem(window, IDC_TABS);
    status = CreateStatusWindow(WS_CHILD | WS_VISIBLE | SBARS_SIZEGRIP, "", window, IDC_STATUS);
    for (i = 0; i < PAGES; i++) {
        TC_ITEM item;
        memset(&item, 0, sizeof(item));
        item.mask = TCIF_TEXT;
        item.pszText = (char *)page_list[i].name;
        TabCtrl_InsertItem(tabs, i, &item);
        pages[i] = CreateDialog(instance, MAKEINTRESOURCE(page_list[i].dialog), window, page_list[i].proc);
    }
    layout();
    show_page(PAGE_DRIVES);
    DragAcceptFiles(window, TRUE);
}

/* ---- The progress window -------------------------------------------------------------------- */

static int shown_percent;
static u32 job_began;

static INT_PTR CALLBACK progress_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    (void)lparam;
    if (msg == WM_INITDIALOG)
        return TRUE;
    if ((msg == WM_COMMAND && LOWORD(wparam) == IDCANCEL) || msg == WM_CLOSE) {
        SetDlgItemText(dialog, IDC_DETAIL, "Stopping...");
        EnableWindow(GetDlgItem(dialog, IDCANCEL), FALSE);
        jobs_cancel();
        return TRUE;
    }
    return FALSE;
}

/* The job that runs now, as the worker started it. */
static void progress_show(const char *title, const char *what)
{
    if (!progress) {
        progress = CreateDialog(instance, MAKEINTRESOURCE(IDD_PROGRESS), IsWindowVisible(main_window) ? main_window : NULL,
                                progress_proc);
        ShowWindow(progress, SW_SHOW);
    }
    SetWindowText(progress, title);
    SetDlgItemText(progress, IDC_PROMPT, what);
    SetDlgItemText(progress, IDC_DETAIL, "");
    EnableWindow(GetDlgItem(progress, IDCANCEL), TRUE);
    SendDlgItemMessage(progress, IDC_BAR, PBM_SETPOS, 0, 0);
    shown_percent = -1;
    job_began = GetTickCount();
}

static void progress_step(void)
{
    char detail[80], text[120];
    int percent = job_progress(detail, sizeof(detail));
    u32 spent = (GetTickCount() - job_began) / 1000, left;
    if (!progress || percent < 0)
        return;
    if (percent != shown_percent) {
        shown_percent = percent;
        SendDlgItemMessage(progress, IDC_BAR, PBM_SETPOS, percent, 0);
    } else if (!detail[0])
        return;
    if (!IsWindowEnabled(GetDlgItem(progress, IDCANCEL)))
        return;
    if (!detail[0]) {
        left = percent > 0 ? spent * (100 - percent) / percent : 0;
        if (spent < 4 || percent < 2)
            sprintf(text, "%d%%", percent);
        else if (left < 90)
            sprintf(text, "%d%%, %u seconds left", percent, left);
        else
            sprintf(text, "%d%%, about %u minutes left", percent, (left + 30) / 60);
    } else
        _snprintf(text, sizeof(text) - 1, "%d%%, %s", percent, detail);
    text[sizeof(text) - 1] = 0;
    SetDlgItemText(progress, IDC_DETAIL, text);
}

/* ---- Jobs, as they come back ------------------------------------------------------------------ */

static void job_done(struct job *job)
{
    note[0] = 0;
    if (progress && !jobs_slow()) {
        DestroyWindow(progress);
        progress = NULL;
    }
    if (job->fresh) {
        int moved = memcmp(board.drive, job->board.drive, sizeof(board.drive));
        board = job->board;
        show_board();
        if (moved)
            card_changed();
    } else if (job->flags & JOB_QUIET) {
        /* Only a DOS window that has the card stops a quiet job. */
        strcpy(note, "FP486 in a DOS window has the SD card");
        show_status();
    }
    if (job->rc >= RC_ASK) {
        if (message(MB_YESNO | MB_ICONQUESTION, job->title, "%s", job->text) == IDYES) {
            struct job *again = job_again(job);
            again->flags |= JOB_FORCE;
            job_start(again);
        }
    } else if (job->rc && !(job->flags & JOB_QUIET)) {
        char *end = job->text + strlen(job->text);
        while (end > job->text && end[-1] == '\n')
            *--end = 0;
        message(MB_ICONEXCLAMATION, job->title, "%s", job->text[0] ? job->text : "It failed.");
    }
    if (job->done)
        job->done(job);
    job_free(job);
}

static void job_started(void)
{
    char title[40], what[120];
    int flags = job_running(title, what);
    if (!what[0])
        return;
    if (flags & JOB_SLOW)
        progress_show(title, what);
    sprintf(note, "%.150s...", what);
    show_status();
}

/* ---- Leaving -------------------------------------------------------------------------------------- */

/* Ends the jobs, if the user agrees: 1 when the program may end. */
static int wind_up(void)
{
    if (jobs_slow()) {
        if (message(MB_YESNO | MB_ICONQUESTION, APP, "Stop the copy that is running?") != IDYES)
            return 0;
        jobs_cancel();
    }
    work_wait(15000);
    return 1;
}

static void leave(void)
{
    if (leaving || !wind_up())
        return;
    leaving = 1;
    KillTimer(main_window, 1);
    tray(NIM_DELETE);
    DestroyWindow(main_window);
}

void restart_windows(const char *question)
{
    if (message(MB_YESNO | MB_ICONQUESTION, "Restart", "%s", question) == IDYES && wind_up())
        ExitWindowsEx(EWX_REBOOT, 0);
}

/* ---- Messages --------------------------------------------------------------------------------------- */

static INT_PTR CALLBACK main_proc(HWND window, UINT msg, WPARAM wparam, LPARAM lparam)
{
    if (taskbar_created && msg == taskbar_created) {
        tray_shown = 0;
        tray(NIM_ADD);
        return TRUE;
    }
    switch (msg) {
    case WM_INITDIALOG:
        build(window);
        return TRUE;
    case WM_SIZE:
        if (wparam != SIZE_MINIMIZED && tabs)
            layout();
        return TRUE;
    case WM_GETMINMAXINFO:
        if (least.x) {
            ((MINMAXINFO *)lparam)->ptMinTrackSize = least;
            return TRUE;
        }
        break;
    case WM_NOTIFY:
        if (((NMHDR *)lparam)->idFrom == IDC_TABS && ((NMHDR *)lparam)->code == TCN_SELCHANGE)
            show_page(TabCtrl_GetCurSel(tabs));
        break;
    case WM_COMMAND:
        if (LOWORD(wparam) == IDOK && page == PAGE_CARD)
            card_enter();
        break;
    case WM_DROPFILES:
        card_drop((HDROP)wparam);
        return TRUE;
    case WM_TIMER:
        if (IsWindowVisible(window) && !IsIconic(window))
            refresh();
        else {
            static int ticks;
            if (++ticks % 6 == 0)
                refresh();
        }
        return TRUE;
    case WM_TRAY:
        if (lparam == WM_RBUTTONUP)
            tray_menu();
        else if (lparam == WM_LBUTTONDBLCLK)
            PostMessage(window, WM_SHOW_ME, 0, 0);
        return TRUE;
    case WM_SHOW_ME:
        ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
        SetForegroundWindow(window);
        refresh();
        return TRUE;
    case WM_JOB_STARTED:
        job_started();
        return TRUE;
    case WM_JOB_PROGRESS:
        progress_step();
        return TRUE;
    case WM_JOB_DONE:
        job_done((struct job *)lparam);
        return TRUE;
    case WM_QUIT_NOW:
        leave();
        return TRUE;
    case WM_CLOSE:
        if (setting("CloseToTray", 1) && tray_shown)
            ShowWindow(window, SW_HIDE);
        else
            leave();
        return TRUE;
    case WM_QUERYENDSESSION:
        SetWindowLong(window, DWL_MSGRESULT, wind_up());
        return TRUE;
    case WM_ENDSESSION:
        if (wparam)
            tray(NIM_DELETE);
        return TRUE;
    case WM_DESTROY:
        PostQuitMessage(0);
        return TRUE;
    }
    return FALSE;
}

/* Ctrl+Tab goes from page to page, as in a property sheet. */
static int page_key(const MSG *m)
{
    if (m->message != WM_KEYDOWN || m->wParam != VK_TAB || GetKeyState(VK_CONTROL) >= 0 ||
        GetActiveWindow() != main_window)
        return 0;
    show_page((page + (GetKeyState(VK_SHIFT) < 0 ? PAGES - 1 : 1)) % PAGES);
    SetFocus(tabs);
    return 1;
}

/* A page that hides keeps the focus. From a hidden control, Windows 95 looks
   for the control of an Alt+letter forever, and every program stands still. */
static void find_focus(MSG *m)
{
    if ((m->message == WM_KEYDOWN || m->message == WM_SYSKEYDOWN) && IsChild(main_window, m->hwnd) &&
        !IsWindowVisible(m->hwnd)) {
        SetFocus(tabs);
        m->hwnd = tabs;
    }
}

int PASCAL WinMain(HINSTANCE self, HINSTANCE before, LPSTR line, int show)
{
    WNDCLASS c;
    MSG m;
    HWND other;
    int hidden = strstr(line, "/TRAY") != NULL || strstr(line, "/tray") != NULL;
    (void)before;
    instance = self;
#ifndef FP486_SIM
    if (!(GetVersion() & 0x80000000u)) {
        MessageBox(NULL, "FP-486 Control needs Windows 95 or 98: others keep programs off the board's ports.", APP,
                   MB_ICONSTOP);
        return 1;
    }
#endif
    if (set_up())
        return 0;
    other = FindWindow(APP_CLASS, NULL);
    if (other) {
        if (!hidden)
            PostMessage(other, WM_SHOW_ME, 0, 0);
        return 0;
    }
    if (in32(SD_CONTROL) == 0xffffffffu && inpw(SB_CONFIG) == 0xffff) {
        MessageBox(NULL, "This PC is not an FP-486.", APP, MB_ICONSTOP);
        return 1;
    }
    InitCommonControls();
    icon_big = LoadIcon(self, MAKEINTRESOURCE(IDI_APP));
    icon_small = LoadImage(self, MAKEINTRESOURCE(IDI_APP), IMAGE_ICON, 16, 16, LR_DEFAULTCOLOR);
    memset(&c, 0, sizeof(c));
    c.lpfnWndProc = DefDlgProc;
    c.cbWndExtra = DLGWINDOWEXTRA;
    c.hInstance = self;
    c.hIcon = icon_big;
    c.hCursor = LoadCursor(NULL, IDC_ARROW);
    c.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
    c.lpszClassName = APP_CLASS;
    RegisterClass(&c);
    taskbar_created = RegisterWindowMessage("TaskbarCreated");
    if (!CreateDialog(self, MAKEINTRESOURCE(IDD_MAIN), NULL, main_proc) || !work_start(main_window)) {
        MessageBox(NULL, "FP-486 Control could not start.", APP, MB_ICONSTOP);
        return 1;
    }
    tray(NIM_ADD);
    if (!hidden || !tray_shown)
        ShowWindow(main_window, hidden ? SW_SHOWMINIMIZED : show);
    refresh();
    SetTimer(main_window, 1, 5000, NULL);
    if (setting("SynthAtStart", 0)) {
        char image[PATH_LEN];
        if (recent("Synth", 0, image) && synth_present() && !(synth_state() & (SYNTH_RUNNING | SYNTH_LOADING)))
            load_synth(image);
    }
    while (GetMessage(&m, NULL, 0, 0) > 0) {
        find_focus(&m);
        if (page_key(&m) || (progress && IsDialogMessage(progress, &m)) || IsDialogMessage(main_window, &m))
            continue;
        TranslateMessage(&m);
        DispatchMessage(&m);
    }
    return (int)m.wParam;
}
