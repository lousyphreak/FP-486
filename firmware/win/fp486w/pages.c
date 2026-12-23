/* The Drives, Network, Sound, Display and System pages, and the actions they share
 * with the tray icon's menu. A page shows the board as the worker last saw
 * it; what the user does becomes a job. */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fp486w.h"

/* ---- Helpers ------------------------------------------------------------------- */

const char *leaf_name(const char *path)
{
    const char *leaf = path;
    for (; *path; path++)
        if (*path == '\\' || *path == '/' || *path == ':')
            leaf = path + 1;
    return leaf;
}

static HWND item(int page, int id)
{
    return GetDlgItem(page_window(page), id);
}

/* Sets a text only when it changes, so that it does not flicker. */
static void set_text(HWND window, const char *text)
{
    char old[300];
    GetWindowText(window, old, sizeof(old));
    if (strcmp(old, text))
        SetWindowText(window, text);
}

static void set_check(HWND box, int on)
{
    if ((SendMessage(box, BM_GETCHECK, 0, 0) == BST_CHECKED) != (on != 0))
        SendMessage(box, BM_SETCHECK, on ? BST_CHECKED : BST_UNCHECKED, 0);
}

static int checked(HWND dialog, int id)
{
    return IsDlgButtonChecked(dialog, id) == BST_CHECKED;
}

static void enable(HWND window, int on)
{
    if ((IsWindowEnabled(window) != 0) != (on != 0))
        EnableWindow(window, on);
}

static int dropped(HWND combo)
{
    return SendMessage(combo, CB_GETDROPPEDSTATE, 0, 0) != 0;
}

static void select_item(HWND combo, int n)
{
    if (!dropped(combo) && SendMessage(combo, CB_GETCURSEL, 0, 0) != n)
        SendMessage(combo, CB_SETCURSEL, n, 0);
}

static void fill(HWND combo, const char *const *items, int n)
{
    int i;
    for (i = 0; i < n; i++)
        SendMessage(combo, CB_ADDSTRING, 0, (LPARAM)items[i]);
}

/* A drop-down list acts on what the user picks from its open list, and not
   on the arrow keys while it is closed: combo_notify posts WM_PICKED once
   the list has closed on a choice. The caller passes it WM_COMMAND's
   codes; only one list is ever open. */
static int picking, picked;

static void combo_notify(HWND dialog, int id, int code)
{
    switch (code) {
    case CBN_DROPDOWN:
        picking = id;
        picked = 0;
        break;
    case CBN_SELENDOK:
        if (picking == id)
            picked = 1;
        break;
    case CBN_SELENDCANCEL:
        picked = 0;
        break;
    case CBN_CLOSEUP:
        PostMessage(dialog, WM_PICKED, id, 0);
        break;
    case CBN_KILLFOCUS:
        /* Back to what is, after the arrow keys. */
        pages_show();
        break;
    }
}

/* WM_PICKED's item, or -1 for none. */
static int combo_picked(HWND dialog, int id)
{
    if (picking != id)
        return -1;
    picking = 0;
    return picked ? (int)SendDlgItemMessage(dialog, id, CB_GETCURSEL, 0, 0) : -1;
}

/* A list whose first item is the state and the others recent images. */
static void show_first(HWND combo, const char *text)
{
    char old[PATH_LEN] = "";
    if (dropped(combo))
        return;
    if (SendMessage(combo, CB_GETCOUNT, 0, 0) > 0)
        SendMessage(combo, CB_GETLBTEXT, 0, (LPARAM)old);
    if (strcmp(old, text)) {
        SendMessage(combo, CB_RESETCONTENT, 0, 0);
        SendMessage(combo, CB_ADDSTRING, 0, (LPARAM)text);
    }
    select_item(combo, 0);
}

static void add_recents(HWND combo, const char *list)
{
    char path[PATH_LEN], first[PATH_LEN] = "";
    int i;
    SendMessage(combo, CB_GETLBTEXT, 0, (LPARAM)first);
    while (SendMessage(combo, CB_GETCOUNT, 0, 0) > 1)
        SendMessage(combo, CB_DELETESTRING, 1, 0);
    for (i = 0; i < RECENT; i++)
        if (recent(list, i, path) && stricmp(path, first))
            SendMessage(combo, CB_ADDSTRING, 0, (LPARAM)path);
}

/* ---- The drives' actions ---------------------------------------------------------- */

static int keep(void)
{
    return setting("Keep", 1);
}

void drive_text(int slot, char *text, size_t size)
{
    const struct drive *d = &board.drive[slot];
    _snprintf(text, size - 1, "%s", !d->sectors ? (slot == SLOT_HDD || slot == SLOT_HDD2) ? "(none)" : "(empty)" :
              d->name[0] ? d->name : "(an image)");
    text[size - 1] = 0;
}

/* The image a drive holds joins the recent ones, to come back to. */
static void remember(int slot)
{
    if (board.drive[slot].sectors && board.drive[slot].name[0])
        recent_add(slot == SLOT_FDD ? "Floppy" : "Disc", board.drive[slot].name);
}

/* A failed or declined change leaves the list on the old choice. */
static void drive_done(struct job *job)
{
    if (!job->rc && job->args[0][0] != '/')
        recent_add(job->command == cmd_fdd ? "Floppy" : "Disc", job->args[0]);
    pages_show();
}

void insert_floppy(const char *path, int read_only)
{
    char what[100];
    struct job *job;
    remember(SLOT_FDD);
    _snprintf(what, sizeof(what) - 1, "Inserting %s in drive A", leaf_name(path));
    what[sizeof(what) - 1] = 0;
    job = job_command("Floppy drive A", what, cmd_fdd, path, read_only ? "/RO" : keep() ? "/S" : NULL,
                      keep() ? "/S" : NULL, NULL);
    job->work = work_floppy;
    job->done = drive_done;
    job_start(job);
}

void insert_disc(const char *path)
{
    char what[100];
    struct job *job;
    remember(SLOT_CD);
    _snprintf(what, sizeof(what) - 1, "Inserting %s in the CD-ROM drive", leaf_name(path));
    what[sizeof(what) - 1] = 0;
    job = job_command("CD-ROM drive", what, cmd_cd, path, keep() ? "/S" : NULL, NULL);
    job->done = drive_done;
    job_start(job);
}

void eject(int slot)
{
    struct job *job;
    remember(slot);
    if (slot == SLOT_FDD) {
        job = job_command("Floppy drive A", "Ejecting the floppy", cmd_fdd, "/E", keep() ? "/S" : NULL, NULL);
        job->work = work_floppy;
    } else
        job = job_command("CD-ROM drive", "Ejecting the disc", cmd_cd, "/E", keep() ? "/S" : NULL, NULL);
    job->done = drive_done;
    job_start(job);
}

static void hard_disk_done(struct job *job)
{
    if (!job->rc)
        restart_windows("The hard disk changes when the PC restarts. Restart now?");
}

void set_hard_disk(int slot, const char *path)
{
    struct job *job = job_command(slot == SLOT_HDD ? "Primary master" : "Primary slave",
                                  "Choosing the hard disk", slot == SLOT_HDD ? cmd_hdd : cmd_hdd2, path, NULL);
    job->done = hard_disk_done;
    job_start(job);
}

void browse_drive(int slot)
{
    char path[PATH_LEN];
    int hdd = slot == SLOT_HDD || slot == SLOT_HDD2;
    const char *now = hdd ? board.hdd_next[slot == SLOT_HDD2] : board.drive[slot].name;
    const char *title = slot == SLOT_HDD ? "Primary master" : slot == SLOT_HDD2 ? "Primary slave" :
                        slot == SLOT_FDD ? "Insert in drive A" : "Insert in the CD-ROM drive";
    if (!pick_file(main_window, title, 1u << (hdd ? KIND_HDD : slot == SLOT_FDD ? KIND_FLOPPY : KIND_CD), now, path))
        return;
    if (hdd)
        set_hard_disk(slot, path);
    else if (slot == SLOT_FDD)
        insert_floppy(path, 0);
    else
        insert_disc(path);
}

/* ---- The other actions ------------------------------------------------------------------ */

static void synth_done(struct job *job)
{
    if (!job->rc)
        recent_add("Synth", job->args[0] + 3);
    pages_show();
}

void load_synth(const char *path)
{
    char name[PATH_LEN], what[100];
    struct job *job;
    _snprintf(name, sizeof(name) - 1, "SD:%s", path);
    name[sizeof(name) - 1] = 0;
    _snprintf(what, sizeof(what) - 1, "Loading %s into the synth", leaf_name(path));
    what[sizeof(what) - 1] = 0;
    job = job_command("Synth", what, cmd_synth, name, NULL);
    job->flags |= JOB_SLOW;
    job->done = synth_done;
    job_start(job);
}

void browse_synth(void)
{
    char path[PATH_LEN], now[PATH_LEN];
    recent("Synth", 0, now);
    if (pick_file(main_window, "Synth image", 1u << KIND_SYNTH, now, path))
        load_synth(path);
}

void stop_synth(void)
{
    job_start(job_command("Synth", "Stopping the synth", cmd_synth, "/STOP", NULL));
}

/* The clock from the time server (FP486.CFG NTP_SERVER=, else pool.ntp.org). */
static void clock_done(struct job *job)
{
    char *end = job->text + strlen(job->text);
    while (end > job->text && end[-1] == '\n')
        *--end = 0;
    if (!job->rc)
        message(MB_ICONINFORMATION, job->title, "%s", job->text);
}

static void set_clock(void)
{
    struct job *job = job_command("Clock", "Setting the clock from the time server", cmd_time, "/SYNC", NULL);
    job->done = clock_done;
    job_start(job);
}

void leave_network(void)
{
    if (message(MB_YESNO | MB_ICONQUESTION, "WLAN", "Leave the network, and not join it at power-on any more?") == IDYES)
        job_start(job_command("WLAN", "Leaving the network", cmd_wlan, "/OFF", NULL));
}

static void work_video(struct job *job)
{
    out32(VIDEO_TIMING, job->n);
}

void set_video(int rate_70)
{
    struct job *job = job_new("Display", "", work_video, NULL);
    job->n = rate_70;
    job_start(job);
}

static void work_boot_once(struct job *job)
{
    out32(SD_BOOT, job->n);
}

void set_boot_once(int code)
{
    struct job *job = job_new("Next boot", "", work_boot_once, NULL);
    job->n = code;
    job_start(job);
}

void wlan_text(char *text, size_t size)
{
    if (!board.wlan_answers)
        _snprintf(text, size - 1, "no answer");
    else if (board.wlan.state == W_CONNECTED)
        _snprintf(text, size - 1, "%s, %d dBm", board.wlan.ssid, board.wlan.rssi);
    else
        _snprintf(text, size - 1, "%s %s", wlan_state_name(board.wlan.state), board.wlan.ssid);
    text[size - 1] = 0;
}

/* ---- Drives -------------------------------------------------------------------------------- */

static void show_hdd(int slot)
{
    int slave = slot == SLOT_HDD2;
    const struct drive *d = &board.drive[slot];
    const char *next = board.hdd_next[slave];
    char text[PATH_LEN + 60], size[24] = "";
    drive_text(slot, text, sizeof(text));
    set_text(item(PAGE_DRIVES, slave ? IDC_HDD2 : IDC_HDD), text);
    if (d->sectors)
        format_size(size, sizeof(size), d->sectors * 512ull);
    if (board.ready && stricmp(next, d->name))
        sprintf(text, "%s%sNext boot: %s", size, *size ? "    " : "", *next ? next : "none");
    else
        strcpy(text, size);
    set_text(item(PAGE_DRIVES, slave ? IDC_HDD2_INFO : IDC_HDD_INFO), text);
    enable(item(PAGE_DRIVES, slave ? IDC_HDD2_OFF : IDC_HDD_OFF), *next != 0);
}

static void drives_show(void)
{
    char text[PATH_LEN + 60], size[24];
    const struct drive *d = &board.drive[SLOT_FDD];
    drive_text(SLOT_FDD, text, sizeof(text));
    show_first(item(PAGE_DRIVES, IDC_FDD), text);
    size[0] = 0;
    if (d->sectors)
        format_size(size, sizeof(size), d->sectors * 512ull);
    set_text(item(PAGE_DRIVES, IDC_FDD_INFO), size);
    set_check(item(PAGE_DRIVES, IDC_FDD_RO), d->sectors && d->read_only);
    enable(item(PAGE_DRIVES, IDC_FDD_RO), d->sectors && d->name[0]);
    enable(item(PAGE_DRIVES, IDC_FDD_EJECT), d->sectors);

    d = &board.drive[SLOT_CD];
    drive_text(SLOT_CD, text, sizeof(text));
    show_first(item(PAGE_DRIVES, IDC_CD), text);
    size[0] = 0;
    if (d->sectors)
        format_size(size, sizeof(size), d->sectors * 512ull);
    set_text(item(PAGE_DRIVES, IDC_CD_INFO), size);
    enable(item(PAGE_DRIVES, IDC_CD_EJECT), d->sectors);

    show_hdd(SLOT_HDD);
    show_hdd(SLOT_HDD2);
}

/* The letter of the CD-ROM drive, in its box's title. */
static void drives_titles(HWND dialog)
{
    char root[] = "C:\\", text[40];
    for (; root[0] <= 'Z'; root[0]++)
        if (GetDriveType(root) == DRIVE_CDROM) {
            sprintf(text, "CD-ROM drive (%c:)", root[0]);
            SetDlgItemText(dialog, IDC_CD_GROUP, text);
            break;
        }
}

INT_PTR CALLBACK drives_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    char path[PATH_LEN];
    int n;
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        drives_titles(dialog);
        CheckDlgButton(dialog, IDC_KEEP, keep());
        return TRUE;
    case WM_PICKED:
        n = combo_picked(dialog, (int)wparam);
        if (n > 0) {
            SendDlgItemMessage(dialog, (int)wparam, CB_GETLBTEXT, n, (LPARAM)path);
            if (wparam == IDC_FDD)
                insert_floppy(path, 0);
            else
                insert_disc(path);
        }
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_FDD:
        case IDC_CD:
            if (HIWORD(wparam) == CBN_DROPDOWN)
                add_recents((HWND)lparam, LOWORD(wparam) == IDC_FDD ? "Floppy" : "Disc");
            combo_notify(dialog, LOWORD(wparam), HIWORD(wparam));
            break;
        case IDC_FDD_RO:
            insert_floppy(board.drive[SLOT_FDD].name, checked(dialog, IDC_FDD_RO));
            break;
        case IDC_FDD_BROWSE: browse_drive(SLOT_FDD); break;
        case IDC_FDD_EJECT: eject(SLOT_FDD); break;
        case IDC_CD_BROWSE: browse_drive(SLOT_CD); break;
        case IDC_CD_EJECT: eject(SLOT_CD); break;
        case IDC_HDD_CHANGE: browse_drive(SLOT_HDD); break;
        case IDC_HDD2_CHANGE: browse_drive(SLOT_HDD2); break;
        case IDC_HDD_OFF: set_hard_disk(SLOT_HDD, "/NONE"); break;
        case IDC_HDD2_OFF: set_hard_disk(SLOT_HDD2, "/NONE"); break;
        case IDC_KEEP:
            set_setting("Keep", checked(dialog, IDC_KEEP));
            if (keep())
                job_start(job_new("Drives", "", work_keep, NULL));
            break;
        }
        return TRUE;
    }
    return FALSE;
}

/* ---- Network ----------------------------------------------------------------------------------- */

static struct wlan_network networks[28];
static int network_count, joining = 1;
static const char *join_name;

static void network_show(void)
{
    const struct wlan_info *w = &board.wlan;
    char text[160];
    static int lit = -1;
    int on = board.wlan_answers && w->state == W_CONNECTED;
    if (!board.wlan_present)
        strcpy(text, "This board has no WLAN");
    else if (!board.wlan_answers)
        strcpy(text, "The Pico does not answer");
    else {
        _snprintf(text, sizeof(text) - 1, "%s %s", wlan_state_name(w->state), w->ssid);
        text[0] = (char)toupper((unsigned char)text[0]);
    }
    set_text(item(PAGE_NETWORK, IDC_WLAN_STATE), text);
    text[0] = 0;
    if (on)
        sprintf(text, "Signal %d dBm, ", w->rssi);
    if (board.wlan_answers)
        sprintf(text + strlen(text), "address %02X:%02X:%02X:%02X:%02X:%02X", w->mac[0], w->mac[1], w->mac[2],
                w->mac[3], w->mac[4], w->mac[5]);
    set_text(item(PAGE_NETWORK, IDC_WLAN_SIGNAL), text);
    text[0] = 0;
    if (board.wlan_answers)
        sprintf(text, "Received %u frames, sent %u", w->rx, w->tx);
    set_text(item(PAGE_NETWORK, IDC_WLAN_COUNTS), text);
    if (on != lit) {
        lit = on;
        SendMessage(item(PAGE_NETWORK, IDC_WLAN_ICON), STM_SETICON,
                    (WPARAM)LoadIcon(instance, MAKEINTRESOURCE(on ? IDI_WLAN : IDI_WLANOFF)), 0);
    }
    enable(item(PAGE_NETWORK, IDC_LEAVE), board.wlan_answers && (w->state != W_OFF || board.wlan_saved[0]));
    enable(item(PAGE_NETWORK, IDC_SCAN), board.wlan_answers);
    enable(item(PAGE_NETWORK, IDC_JOIN), board.wlan_answers);
}

static void column(HWND list, int n, const char *text, int width, int format)
{
    LV_COLUMN c;
    memset(&c, 0, sizeof(c));
    c.mask = LVCF_FMT | LVCF_WIDTH | LVCF_TEXT;
    c.fmt = format;
    c.cx = width;
    c.pszText = (char *)text;
    ListView_InsertColumn(list, n, &c);
}

static void scan_done(struct job *job)
{
    HWND list = item(PAGE_NETWORK, IDC_NETS);
    char text[20];
    int i;
    if (job->rc)
        return;
    network_count = job->count;
    memcpy(networks, job->networks, sizeof(networks));
    ListView_DeleteAllItems(list);
    for (i = 0; i < network_count; i++) {
        LV_ITEM it;
        memset(&it, 0, sizeof(it));
        it.mask = LVIF_TEXT;
        it.iItem = i;
        it.pszText = networks[i].ssid;
        ListView_InsertItem(list, &it);
        sprintf(text, "%d dBm", networks[i].rssi);
        ListView_SetItemText(list, i, 1, text);
        sprintf(text, "%u", networks[i].channel);
        ListView_SetItemText(list, i, 2, text);
        ListView_SetItemText(list, i, 3, (char *)networks[i].security);
    }
    if (network_count) {
        ListView_SetItemState(list, 0, LVIS_SELECTED | LVIS_FOCUSED, LVIS_SELECTED | LVIS_FOCUSED);
    } else
        message(MB_ICONINFORMATION, "WLAN", "No networks are in range.");
}

static void join_note(HWND dialog)
{
    char name[40];
    GetDlgItemText(dialog, IDC_NAME, name, sizeof(name));
    SetDlgItemText(dialog, IDC_KEY_NOTE, board.wlan_saved[0] && !strcmp(name, board.wlan_saved) ?
                   "Empty: the key saved with this network" : "8 to 64 characters; empty for an open network");
    EnableWindow(GetDlgItem(dialog, IDOK), name[0] != 0);
}

static INT_PTR CALLBACK join_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        SendDlgItemMessage(dialog, IDC_NAME, EM_LIMITTEXT, 32, 0);
        SendDlgItemMessage(dialog, IDC_KEY, EM_LIMITTEXT, 64, 0);
        CheckDlgButton(dialog, IDC_ALLOW_N, board.wlan.allow_n);
        SetDlgItemText(dialog, IDC_NAME, join_name);
        join_note(dialog);
        SetFocus(GetDlgItem(dialog, join_name[0] ? IDC_KEY : IDC_NAME));
        return FALSE;
    case WM_COMMAND:
        if (LOWORD(wparam) == IDC_NAME && HIWORD(wparam) == EN_CHANGE)
            join_note(dialog);
        else if (LOWORD(wparam) == IDCANCEL)
            EndDialog(dialog, 0);
        else if (LOWORD(wparam) == IDOK) {
            char name[40], key[70], what[100];
            struct job *job;
            GetDlgItemText(dialog, IDC_NAME, name, sizeof(name));
            GetDlgItemText(dialog, IDC_KEY, key, sizeof(key));
            sprintf(what, "Joining %.60s", name);
            job = job_command("WLAN", what, cmd_wlan, name, key,
                              checked(dialog, IDC_ALLOW_N) ? "/N" : "/G", joining ? NULL : "/NS", NULL);
            job->work = work_join;
            memset(key, 0, sizeof(key));
            SetDlgItemText(dialog, IDC_KEY, "");
            job_start(job);
            EndDialog(dialog, 1);
        }
        return TRUE;
    }
    return FALSE;
}

static void join(void)
{
    int n = ListView_GetNextItem(item(PAGE_NETWORK, IDC_NETS), -1, LVNI_SELECTED);
    join_name = n >= 0 && n < network_count ? networks[n].ssid : board.wlan.ssid;
    DialogBox(instance, MAKEINTRESOURCE(IDD_JOIN), main_window, join_proc);
}

static void list_border(HWND list)
{
    SetWindowLong(list, GWL_STYLE, GetWindowLong(list, GWL_STYLE) & ~WS_BORDER);
    SetWindowLong(list, GWL_EXSTYLE, GetWindowLong(list, GWL_EXSTYLE) | WS_EX_CLIENTEDGE);
    SetWindowPos(list, NULL, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
}

INT_PTR CALLBACK network_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    HWND list;
    switch (msg) {
    case WM_INITDIALOG:
        list = GetDlgItem(dialog, IDC_NETS);
        list_border(list);
        column(list, 0, "Network", 160, LVCFMT_LEFT);
        column(list, 1, "Signal", 70, LVCFMT_LEFT);
        column(list, 2, "Channel", 60, LVCFMT_LEFT);
        column(list, 3, "Security", 70, LVCFMT_LEFT);
        joining = setting("JoinAtPowerOn", 1);
        CheckDlgButton(dialog, IDC_JOIN_BOOT, joining);
        SendDlgItemMessage(dialog, IDC_WLAN_STATE, WM_SETFONT, (WPARAM)bold_font, 0);
        return TRUE;
    case WM_NOTIFY:
        if (wparam == IDC_NETS && ((NMHDR *)lparam)->code == NM_DBLCLK)
            join();
        break;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_LEAVE: leave_network(); break;
        case IDC_SET_CLOCK: set_clock(); break;
        case IDC_SCAN: job_start(job_new("WLAN", "Looking for networks", work_scan, scan_done)); break;
        case IDC_JOIN: join(); break;
        case IDC_JOIN_BOOT:
            joining = checked(dialog, IDC_JOIN_BOOT);
            set_setting("JoinAtPowerOn", joining);
            break;
        }
        return TRUE;
    }
    return FALSE;
}

/* ---- Sound ---------------------------------------------------------------------------------------- */

static const char *const sb_types[] = { "Sound Blaster 16", "Sound Blaster Pro 2", "Sound Blaster 2.0" };
static const char *const sb_irqs[] = { "2", "5", "7", "10" };
static const char *const sb_dmas[] = { "0", "1", "3" };
static const char *const sb_hdmas[] = { "5", "6", "7", "as 8-bit" };
static const unsigned type_codes[] = { 6, 4, 3 }, irq_codes[] = { 2, 5, 7, 10 }, dma_codes[] = { 0, 1, 3 },
                      hdma_codes[] = { 5, 6, 7 };
static int sb_edited;

static int position(const unsigned *codes, int n, unsigned code, int otherwise)
{
    int i;
    for (i = 0; i < n; i++)
        if (codes[i] == code)
            return i;
    return otherwise;
}

/* 52Ch as the page has it. */
static unsigned sb_choice(void)
{
    int type = SendMessage(item(PAGE_SOUND, IDC_SB_TYPE), CB_GETCURSEL, 0, 0),
        irq = SendMessage(item(PAGE_SOUND, IDC_SB_IRQ), CB_GETCURSEL, 0, 0),
        dma = SendMessage(item(PAGE_SOUND, IDC_SB_DMA), CB_GETCURSEL, 0, 0),
        hdma = SendMessage(item(PAGE_SOUND, IDC_SB_HDMA), CB_GETCURSEL, 0, 0);
    if (type < 0 || irq < 0 || dma < 0 || hdma < 0)
        return board.sb & 0xffff;
    return type_codes[type] | irq_codes[irq] << 4 | dma_codes[dma] << 8 |
           (hdma == 3 ? dma_codes[dma] : hdma_codes[hdma]) << 12;
}

static void sb_enable(void)
{
    int sb16 = SendMessage(item(PAGE_SOUND, IDC_SB_TYPE), CB_GETCURSEL, 0, 0) == 0;
    enable(item(PAGE_SOUND, IDC_SB_HDMA), sb16);
    enable(item(PAGE_SOUND, IDC_SB_HDMA_LABEL), sb16);
    sb_edited = sb_choice() != (board.sb & 0xffff);
    enable(item(PAGE_SOUND, IDC_SB_APPLY), sb_edited);
}

static void sound_show(void)
{
    static const int synth_items[] = { IDC_SYNTH, IDC_SYNTH_LOAD, IDC_SYNTH_STOP, IDC_SYNTH_START };
    char text[PATH_LEN];
    int i, level;
    unsigned s = board.synth;
    if (!sb_edited) {
        unsigned dma = board.sb >> 8 & 15;
        select_item(item(PAGE_SOUND, IDC_SB_TYPE), position(type_codes, 3, board.sb & 15, 0));
        select_item(item(PAGE_SOUND, IDC_SB_IRQ), position(irq_codes, 4, board.sb >> 4 & 15, 1));
        select_item(item(PAGE_SOUND, IDC_SB_DMA), position(dma_codes, 3, dma, 1));
        select_item(item(PAGE_SOUND, IDC_SB_HDMA), position(hdma_codes, 3, board.sb >> 12 & 15, 3));
        sb_enable();
    }
    if (!board.synth_present)
        strcpy(text, "This board has no synth");
    else
        sprintf(text, "%s %s%s%s", synth_model(s), s & SYNTH_RUNNING ? "running" : s & SYNTH_LOADING ? "starting" :
                "stopped", s & (SYNTH_CPU_FAULT | SYNTH_SUB_FAULT) ? ", fault" : "",
                s & SYNTH_HEADER ? ", wrong image" : "");
    set_text(item(PAGE_SOUND, IDC_SYNTH_STATE), text);
    for (i = 0; i < 4; i++)
        enable(item(PAGE_SOUND, synth_items[i]), board.synth_present && (i != 2 || s & (SYNTH_RUNNING | SYNTH_LOADING)));
    if (!recent("Synth", 0, text))
        strcpy(text, "(choose one with Load)");
    show_first(item(PAGE_SOUND, IDC_SYNTH), text);
    level = IsWindowVisible(page_window(PAGE_SOUND)) ? mixer_line() : -2;
    if (level != -2)
        enable(item(PAGE_SOUND, IDC_VOLUME), level >= 0);
    if (level >= 0 && GetCapture() != item(PAGE_SOUND, IDC_VOLUME) &&
        SendMessage(item(PAGE_SOUND, IDC_VOLUME), TBM_GETPOS, 0, 0) != level)
        SendMessage(item(PAGE_SOUND, IDC_VOLUME), TBM_SETPOS, TRUE, level);
}

static void work_sb(struct job *job)
{
    job->rc = sb_configure((unsigned)job->n);
}

static void sb_done(struct job *job)
{
    if (!job->rc)
        ExitWindowsEx(EWX_REBOOT, 0);
}

static void sb_apply(void)
{
    struct job *job;
    if (message(MB_OKCANCEL | MB_ICONEXCLAMATION, "Sound Blaster",
                "Windows restarts with the new sound card. If its sound driver does not match, "
                "change it in the Control Panel: System, Device Manager.") != IDOK)
        return;
    job = job_new("Sound Blaster", "", work_sb, sb_done);
    job->n = (int)sb_choice();
    job_start(job);
}

INT_PTR CALLBACK sound_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    char path[PATH_LEN];
    int n;
    switch (msg) {
    case WM_INITDIALOG:
        fill(GetDlgItem(dialog, IDC_SB_TYPE), sb_types, 3);
        fill(GetDlgItem(dialog, IDC_SB_IRQ), sb_irqs, 4);
        fill(GetDlgItem(dialog, IDC_SB_DMA), sb_dmas, 3);
        fill(GetDlgItem(dialog, IDC_SB_HDMA), sb_hdmas, 4);
        SendDlgItemMessage(dialog, IDC_VOLUME, TBM_SETRANGE, FALSE, MAKELONG(0, 100));
        SendDlgItemMessage(dialog, IDC_VOLUME, TBM_SETPAGESIZE, 0, 10);
        SendDlgItemMessage(dialog, IDC_SYNTH_STATE, WM_SETFONT, (WPARAM)bold_font, 0);
        CheckDlgButton(dialog, IDC_SYNTH_START, setting("SynthAtStart", 0));
        return TRUE;
    case WM_SHOWWINDOW:
        if (wparam)
            sound_show();
        break;
    case WM_HSCROLL:
        if ((HWND)lparam == GetDlgItem(dialog, IDC_VOLUME))
            mixer_set_line(SendMessage((HWND)lparam, TBM_GETPOS, 0, 0));
        return TRUE;
    case WM_PICKED:
        if (wparam == IDC_SYNTH && combo_picked(dialog, IDC_SYNTH) > 0) {
            n = SendDlgItemMessage(dialog, IDC_SYNTH, CB_GETCURSEL, 0, 0);
            SendDlgItemMessage(dialog, IDC_SYNTH, CB_GETLBTEXT, n, (LPARAM)path);
            if (n == SendDlgItemMessage(dialog, IDC_SYNTH, CB_GETCOUNT, 0, 0) - 1)
                browse_synth();
            else {
                recent_add("Synth", path);
                pages_show();
            }
        }
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_SB_TYPE:
        case IDC_SB_IRQ:
        case IDC_SB_DMA:
        case IDC_SB_HDMA:
            if (HIWORD(wparam) == CBN_SELCHANGE)
                sb_enable();
            break;
        case IDC_SB_APPLY: sb_apply(); break;
        case IDC_SYNTH:
            if (HIWORD(wparam) == CBN_DROPDOWN) {
                add_recents((HWND)lparam, "Synth");
                SendMessage((HWND)lparam, CB_ADDSTRING, 0, (LPARAM)"Browse...");
            }
            combo_notify(dialog, IDC_SYNTH, HIWORD(wparam));
            break;
        case IDC_SYNTH_LOAD:
            if (recent("Synth", 0, path))
                load_synth(path);
            else
                browse_synth();
            break;
        case IDC_SYNTH_STOP: stop_synth(); break;
        case IDC_SYNTH_START: set_setting("SynthAtStart", checked(dialog, IDC_SYNTH_START)); break;
        }
        return TRUE;
    }
    return FALSE;
}

/* ---- Display ----------------------------------------------------------------------------------------- */

/* The worker's copy, for its jobs, and the one that the page shows. */
static struct monitor monitor, shown;
static int monitor_known;
static int monitor_stale = 1, reading, switching;
static struct video_mode mode_wanted, mode_old;

static void work_monitor(struct job *job)
{
    monitor_known = hdmi_monitor(&monitor);
    *(struct monitor *)job->context = monitor;
}

/* n 0: to mode_wanted, 1: back to mode_old. */
static void work_mode(struct job *job)
{
    if (!job->n)
        hdmi_mode(&mode_old);
    if (!hdmi_switch(&monitor, job->n ? &mode_old : &mode_wanted)) {
        out("The clock for this mode did not start.\n");
        job->rc = RC_FAILED;
    }
}

static void work_look(struct job *job)
{
    hdmi_look(job->n & 3, job->n & 4);
}

static INT_PTR CALLBACK keep_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    static DWORD start;
    static int left;
    char mode[32], text[120];
    int now;
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        start = GetTickCount();
        left = 0;
        SetTimer(dialog, 1, 200, NULL);
        SendMessage(dialog, WM_TIMER, 1, 0);
        return TRUE;
    case WM_TIMER:
        now = HDMI_CONFIRM_SECONDS - (int)((GetTickCount() - start) / 1000);
        if (now <= 0)
            EndDialog(dialog, 0);
        else if (now != left) {
            left = now;
            hdmi_format(mode, sizeof(mode), &mode_wanted);
            sprintf(text, "This is %s. Keep it?\nWithout an answer, the old mode is back in %d seconds.", mode, left);
            SetDlgItemText(dialog, IDC_PROMPT, text);
        }
        return TRUE;
    case WM_COMMAND:
        if (LOWORD(wparam) == IDOK || LOWORD(wparam) == IDCANCEL)
            EndDialog(dialog, LOWORD(wparam) == IDOK);
        return TRUE;
    }
    return FALSE;
}

/* The list's selection: the mode there is. */
static void select_mode(void)
{
    int i;
    for (i = 0; i < shown.count && !hdmi_same(&shown.modes[i], &board.hdmi_mode); i++)
        ;
    SendMessage(item(PAGE_DISPLAY, IDC_MODES), LB_SETCURSEL, i < shown.count ? i : -1, 0);
}

static void mode_done(struct job *job)
{
    if (!job->n && !job->rc && DialogBox(instance, MAKEINTRESOURCE(IDD_KEEP), main_window, keep_proc) <= 0) {
        struct job *back = job_new("Display", "", work_mode, mode_done);
        back->n = 1;
        job_start(back);
        return;
    }
    switching = 0;
    select_mode();
}

static void use_mode(void)
{
    int n = SendMessage(item(PAGE_DISPLAY, IDC_MODES), LB_GETCURSEL, 0, 0);
    if (n < 0 || switching || reading || hdmi_same(&shown.modes[n], &board.hdmi_mode))
        return;
    mode_wanted = shown.modes[n];
    switching = 1;
    job_start(job_new("Display", "Changing the HDMI mode", work_mode, mode_done));
}

static void monitor_done(struct job *job)
{
    HWND list = item(PAGE_DISPLAY, IDC_MODES);
    char text[60], mode[32];
    int i;
    shown = *(struct monitor *)job->context;
    free(job->context);
    reading = 0;
    SendMessage(list, LB_RESETCONTENT, 0, 0);
    for (i = 0; i < shown.count; i++) {
        hdmi_format(mode, sizeof(mode), &shown.modes[i]);
        sprintf(text, "%s%s", mode, i == shown.preferred ? "  (preferred)" : "");
        SendMessage(list, LB_ADDSTRING, 0, (LPARAM)text);
    }
    select_mode();
    pages_show();
}

static void read_monitor(void)
{
    struct job *job;
    if (reading || switching)
        return;
    reading = 1;
    monitor_stale = 0;
    job = job_new("Display", "Reading the monitor's modes", work_monitor, monitor_done);
    job->context = calloc(1, sizeof(struct monitor));
    if (!job->context) {
        job_free(job);
        reading = 0;
        return;
    }
    job_start(job);
}

static void display_show(void)
{
    static const int hdmi_items[] = { IDC_MODES, IDC_USE_MODE, IDC_READ_MONITOR, IDC_FILTER, IDC_CRT };
    static int plugged;
    char text[200], mode[32];
    int i, now = board.pico != 0xff && board.pico & 2;
    for (i = 0; i < 5; i++)
        enable(item(PAGE_DISPLAY, hdmi_items[i]), board.hdmi_present);
    if (!board.hdmi_present)
        strcpy(text, "This board's HDMI mode is fixed.");
    else {
        select_item(item(PAGE_DISPLAY, IDC_FILTER), board.hdmi_filter);
        set_check(item(PAGE_DISPLAY, IDC_CRT), board.hdmi_crt);
        hdmi_format(mode, sizeof(mode), &board.hdmi_mode);
        sprintf(text, "Now: %s\n%s", mode, !shown.count ? "" :
                monitor_known ? shown.name[0] ? shown.name : "Monitor without a name" :
                "The monitor's EDID cannot be read. These are all known modes, it may not take them.");
    }
    set_text(item(PAGE_DISPLAY, IDC_MONITOR), text);
    set_check(item(PAGE_DISPLAY, IDC_60), !board.video_70);
    set_check(item(PAGE_DISPLAY, IDC_70), board.video_70);
    enable(item(PAGE_DISPLAY, IDC_60), board.video_present);
    enable(item(PAGE_DISPLAY, IDC_70), board.video_present);
    /* Another monitor may be there after it was unplugged. */
    if (now && !plugged)
        monitor_stale = 1;
    plugged = now;
    if (monitor_stale && board.hdmi_present && IsWindowVisible(page_window(PAGE_DISPLAY)))
        read_monitor();
}

static void set_look(int filter, int crt)
{
    struct job *job = job_new("Display", "", work_look, NULL);
    job->n = filter | (crt ? 4 : 0);
    job_start(job);
}

INT_PTR CALLBACK display_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    int n;
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        fill(GetDlgItem(dialog, IDC_FILTER), hdmi_filters, 3);
        return TRUE;
    case WM_PICKED:
        n = combo_picked(dialog, (int)wparam);
        if (n >= 0)
            set_look(n, checked(dialog, IDC_CRT));
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_MODES:
            if (HIWORD(wparam) == LBN_DBLCLK)
                use_mode();
            break;
        case IDC_USE_MODE: use_mode(); break;
        case IDC_READ_MONITOR: read_monitor(); break;
        case IDC_FILTER: combo_notify(dialog, IDC_FILTER, HIWORD(wparam)); break;
        case IDC_CRT: set_look(board.hdmi_filter, checked(dialog, IDC_CRT)); break;
        case IDC_60:
        case IDC_70:
            n = LOWORD(wparam) == IDC_70;
            if (HIWORD(wparam) == BN_CLICKED && n != board.video_70)
                set_video(n);
            break;
        }
        return TRUE;
    }
    return FALSE;
}

/* ---- System ------------------------------------------------------------------------------------------ */

static const char *const devices[] = { "(as above)", "Hard disk", "Floppy drive A", "CD-ROM drive" };

static void system_show(void)
{
    char text[200], size[24];
    select_item(item(PAGE_SYSTEM, IDC_BOOT), board.boot_first - 1);
    select_item(item(PAGE_SYSTEM, IDC_BOOT_ONCE), (int)board.boot_once);
    enable(item(PAGE_SYSTEM, IDC_BOOT), board.ready);
    format_size(size, sizeof(size), board.sectors * 512ull);
    if (board.ready)
        sprintf(text, "SD card: %s at %u.%u MHz", size, board.hz / 1000000, board.hz / 100000 % 10);
    else
        strcpy(text, board.trouble);
    if (board.pico != 0xff)
        sprintf(text + strlen(text), "\nPico link: %s.  HDMI: %s\nClock: %s", board.pico & 1 ? "up" : "down",
                board.pico & 2 ? "connected" : "unplugged",
                board.pico & 0x10 ? board.pico & 0x20 ? "write error" : "set" : "not set");
    set_text(item(PAGE_SYSTEM, IDC_BOARD), text);
}

INT_PTR CALLBACK system_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    static const char *const codes[] = { "HDD", "FDD", "CD" };
    int n;
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        fill(GetDlgItem(dialog, IDC_BOOT), devices + 1, 3);
        fill(GetDlgItem(dialog, IDC_BOOT_ONCE), devices, 4);
        CheckDlgButton(dialog, IDC_AUTOSTART, autostart());
        CheckDlgButton(dialog, IDC_TO_TRAY, setting("CloseToTray", 1));
        return TRUE;
    case WM_PICKED:
        n = combo_picked(dialog, (int)wparam);
        if (n >= 0 && wparam == IDC_BOOT)
            job_start(job_command("Boot", "", cmd_boot, codes[n], NULL));
        else if (n >= 0)
            set_boot_once(n);
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_BOOT:
        case IDC_BOOT_ONCE: combo_notify(dialog, LOWORD(wparam), HIWORD(wparam)); break;
        case IDC_RESTART: restart_windows("Restart the PC?"); break;
        case IDC_AUTOSTART: set_autostart(checked(dialog, IDC_AUTOSTART)); break;
        case IDC_TO_TRAY: set_setting("CloseToTray", checked(dialog, IDC_TO_TRAY)); break;
        }
        return TRUE;
    }
    return FALSE;
}

void pages_show(void)
{
    drives_show();
    network_show();
    sound_show();
    display_show();
    system_show();
}
