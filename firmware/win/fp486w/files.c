/* The SD card's files: the SD Card page, the dialog that picks a file, and
 * the ones about files. The two lists of files are struct browser. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fp486w.h"
#include <commdlg.h>

/* ---- A list of files ------------------------------------------------------------- */

struct browser {
    HWND dialog;                /* NULL: closed */
    HWND list, path;
    char dir[PATH_LEN];
    unsigned kinds;             /* bits of KIND_..., 0 for every file */
    int full;                   /* with the In use column */
    char select[256];           /* the file to select when the list comes */
    struct entry *entries;
    int count;
};
static struct browser card, pick;
static HIMAGELIST images;

enum { IMAGE_FOLDER, IMAGE_FILE, IMAGE_FLOPPY, IMAGE_HDD, IMAGE_CD, IMAGE_SYNTH, IMAGES };

static int image_of(const struct entry *e)
{
    if (e->dir)
        return IMAGE_FOLDER;
    switch (e->kind) {
    case KIND_FLOPPY: return IMAGE_FLOPPY;
    case KIND_HDD: return IMAGE_HDD;
    case KIND_CD: return IMAGE_CD;
    case KIND_SYNTH: return IMAGE_SYNTH;
    }
    return IMAGE_FILE;
}

static const char *type_of(const struct entry *e)
{
    static const char *const names[] = { "Folder", "File", "Floppy image", "Hard disk image", "CD image",
                                         "Synth image" };
    return e->kind == KIND_CD && !stricmp(extension(e->name), ".CUE") ? "Cue sheet" : names[image_of(e)];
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

static void browser_open(struct browser *b, HWND dialog, unsigned kinds, int full)
{
    HICON up;
    int i;
    b->dialog = dialog;
    b->list = GetDlgItem(dialog, IDC_LIST);
    b->path = GetDlgItem(dialog, IDC_PATH);
    b->kinds = kinds;
    b->full = full;
    if (!images) {
        images = ImageList_Create(16, 16, ILC_COLOR4 | ILC_MASK, IMAGES, 1);
        for (i = 0; i < IMAGES; i++)
            ImageList_AddIcon(images, LoadImage(instance, MAKEINTRESOURCE(IDI_FIRST + i), IMAGE_ICON, 16, 16, 0));
    }
    up = LoadImage(instance, MAKEINTRESOURCE(IDI_UP), IMAGE_ICON, 16, 16, 0);
    SendDlgItemMessage(dialog, IDC_UP, BM_SETIMAGE, IMAGE_ICON, (LPARAM)up);
    /* The sunken edge, which a dialog template here does not know. */
    SetWindowLong(b->list, GWL_STYLE, GetWindowLong(b->list, GWL_STYLE) & ~WS_BORDER);
    SetWindowLong(b->list, GWL_EXSTYLE, GetWindowLong(b->list, GWL_EXSTYLE) | WS_EX_CLIENTEDGE);
    SetWindowPos(b->list, NULL, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
    /* Two lists share the images: neither may destroy them. */
    SetWindowLong(b->list, GWL_STYLE, GetWindowLong(b->list, GWL_STYLE) | LVS_SHAREIMAGELISTS);
    ListView_SetImageList(b->list, images, LVSIL_SMALL);
    column(b->list, 0, "Name", full ? 168 : 150, LVCFMT_LEFT);
    column(b->list, 1, "Size", 64, LVCFMT_RIGHT);
    column(b->list, 2, "Type", full ? 92 : 100, LVCFMT_LEFT);
    if (full)
        column(b->list, 3, "In use", 68, LVCFMT_LEFT);
}

static void browser_close(struct browser *b)
{
    b->dialog = NULL;
    free(b->entries);
    b->entries = NULL;
    b->count = 0;
}

static int wanted(const struct browser *b, const struct entry *e)
{
    return e->dir || !b->kinds || b->kinds >> e->kind & 1;
}

/* The path: the root and each directory down to this one. */
static void show_path(struct browser *b)
{
    char text[PATH_LEN + 20];
    size_t i, n = strlen(b->dir);
    if (SendMessage(b->path, CB_GETDROPPEDSTATE, 0, 0))
        return;
    SendMessage(b->path, CB_RESETCONTENT, 0, 0);
    SendMessage(b->path, CB_ADDSTRING, 0, (LPARAM)"SD card \\");
    for (i = 1; i <= n; i++)
        if (i == n || b->dir[i] == '\\') {
            sprintf(text, "SD card \\%.*s", (int)i, b->dir);
            SendMessage(b->path, CB_ADDSTRING, 0, (LPARAM)text);
        }
    SendMessage(b->path, CB_SETCURSEL, SendMessage(b->path, CB_GETCOUNT, 0, 0) - 1, 0);
    EnableWindow(GetDlgItem(b->dialog, IDC_UP), n != 0);
}

static void list_done(struct job *job)
{
    struct browser *b = job->context;
    char text[40];
    int i, n = 0, select = -1;
    if (!b->dialog || stricmp(b->dir, job->args[0]))
        return;
    if (job->rc) {
        if (b->dir[0]) {
            /* A directory that is gone. */
            b->dir[0] = 0;
            job = job_again(job);
            job->args[0][0] = 0;
            job_start(job);
        }
        return;
    }
    show_path(b);
    free(b->entries);
    b->entries = job->entries;
    b->count = job->count;
    job->entries = NULL;
    SendMessage(b->list, WM_SETREDRAW, FALSE, 0);
    ListView_DeleteAllItems(b->list);
    for (i = 0; i < b->count; i++) {
        struct entry *e = &b->entries[i];
        LV_ITEM it;
        if (!wanted(b, e))
            continue;
        memset(&it, 0, sizeof(it));
        it.mask = LVIF_TEXT | LVIF_IMAGE | LVIF_PARAM;
        it.iItem = n;
        it.iImage = image_of(e);
        it.lParam = i;
        it.pszText = e->name;
        ListView_InsertItem(b->list, &it);
        if (!e->dir) {
            format_size(text, sizeof(text), e->bytes);
            ListView_SetItemText(b->list, n, 1, text);
        }
        ListView_SetItemText(b->list, n, 2, (char *)type_of(e));
        if (b->full && e->slot >= 0)
            ListView_SetItemText(b->list, n, 3, e->slot == SLOT_HDD ? "Master" : e->slot == SLOT_HDD2 ? "Slave" :
                                 e->slot == SLOT_FDD ? "Drive A" : "CD-ROM");
        if (b->select[0] && !stricmp(b->select, e->name))
            select = n;
        n++;
    }
    b->select[0] = 0;
    if (select < 0 && n)
        select = 0;
    if (select >= 0) {
        ListView_SetItemState(b->list, select, LVIS_SELECTED | LVIS_FOCUSED, LVIS_SELECTED | LVIS_FOCUSED);
        ListView_EnsureVisible(b->list, select, FALSE);
    }
    SendMessage(b->list, WM_SETREDRAW, TRUE, 0);
    InvalidateRect(b->list, NULL, TRUE);
}

/* Lists dir; select is the name to select there. */
static void browser_go(struct browser *b, const char *dir, const char *select)
{
    struct job *job = job_new("SD card", "", work_list, list_done);
    char path[PATH_LEN];
    _snprintf(path, sizeof(path) - 1, "%s", dir);
    path[sizeof(path) - 1] = 0;
    strcpy(b->dir, path);
    strcpy(job->args[0], path);
    job->context = b;
    b->select[0] = 0;
    strncat(b->select, select ? select : "", sizeof(b->select) - 1);
    job_start(job);
}

/* The directory part of a path. */
static void parent(const char *path, char *dir)
{
    const char *cut = strrchr(path, '\\');
    sprintf(dir, "%.*s", cut ? (int)(cut - path) : 0, path);
}

static void browser_up(struct browser *b)
{
    char dir[PATH_LEN], name[PATH_LEN];
    if (!b->dir[0])
        return;
    strcpy(name, leaf_name(b->dir));
    parent(b->dir, dir);
    browser_go(b, dir, name);
}

static struct entry *selected(struct browser *b)
{
    LV_ITEM it;
    memset(&it, 0, sizeof(it));
    it.iItem = ListView_GetNextItem(b->list, -1, LVNI_SELECTED);
    it.mask = LVIF_PARAM;
    if (it.iItem < 0 || !ListView_GetItem(b->list, &it) || it.lParam >= b->count)
        return NULL;
    return &b->entries[it.lParam];
}

/* Opens the selected directory; 0 when it is a file or none. */
static int browser_enter(struct browser *b)
{
    char path[PATH_LEN];
    struct entry *e = selected(b);
    if (!e || !e->dir)
        return 0;
    join_path(path, sizeof(path), b->dir, e->name);
    browser_go(b, path, NULL);
    return 1;
}

/* A directory picked from the path's list. */
static void browser_picked(struct browser *b)
{
    char text[PATH_LEN + 20];
    int n = SendMessage(b->path, CB_GETCURSEL, 0, 0);
    if (n < 0)
        return;
    SendMessage(b->path, CB_GETLBTEXT, n, (LPARAM)text);
    if (stricmp(text + 9, b->dir))
        browser_go(b, text + 9, NULL);
}

/* ---- The dialog that picks a file ---------------------------------------------------- */

static struct { const char *title; unsigned kinds; const char *start; char *path; } asked;

static INT_PTR CALLBACK pick_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    char dir[PATH_LEN];
    struct entry *e;
    switch (msg) {
    case WM_INITDIALOG:
        SetWindowText(dialog, asked.title);
        browser_open(&pick, dialog, asked.kinds, 0);
        parent(asked.start, dir);
        browser_go(&pick, dir, leaf_name(asked.start));
        SetFocus(pick.list);
        return FALSE;
    case WM_NOTIFY:
        if (wparam == IDC_LIST && ((NMHDR *)lparam)->code == NM_DBLCLK)
            PostMessage(dialog, WM_COMMAND, IDOK, 0);
        else if (wparam == IDC_LIST && ((NMHDR *)lparam)->code == LVN_KEYDOWN &&
                 ((LV_KEYDOWN *)lparam)->wVKey == VK_BACK)
            browser_up(&pick);
        return TRUE;
    case WM_PICKED:
        browser_picked(&pick);
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_UP: browser_up(&pick); break;
        case IDC_PATH:
            if (HIWORD(wparam) == CBN_CLOSEUP)
                PostMessage(dialog, WM_PICKED, 0, 0);
            break;
        case IDOK:
            if (browser_enter(&pick) || (e = selected(&pick)) == NULL)
                break;
            join_path(asked.path, PATH_LEN, pick.dir, e->name);
            EndDialog(dialog, 1);
            break;
        case IDCANCEL: EndDialog(dialog, 0); break;
        }
        return TRUE;
    case WM_DESTROY:
        browser_close(&pick);
        return TRUE;
    }
    return FALSE;
}

int pick_file(HWND owner, const char *title, unsigned kinds, const char *start, char *path)
{
    if (pick.dialog)
        return 0;
    asked.title = title;
    asked.kinds = kinds;
    asked.start = start;
    asked.path = path;
    return DialogBox(instance, MAKEINTRESOURCE(IDD_PICK), IsWindowVisible(owner) ? owner : NULL, pick_proc) == 1;
}

/* ---- Small dialogs ------------------------------------------------------------------------ */

static struct { const char *title, *prompt; char *text; } question;

static INT_PTR CALLBACK name_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        SetWindowText(dialog, question.title);
        SetDlgItemText(dialog, IDC_PROMPT, question.prompt);
        SendDlgItemMessage(dialog, IDC_NAME, EM_LIMITTEXT, 250, 0);
        SetDlgItemText(dialog, IDC_NAME, question.text);
        return TRUE;
    case WM_COMMAND:
        if (LOWORD(wparam) == IDOK) {
            GetDlgItemText(dialog, IDC_NAME, question.text, 256);
            EndDialog(dialog, question.text[0] != 0);
        } else if (LOWORD(wparam) == IDCANCEL)
            EndDialog(dialog, 0);
        return TRUE;
    }
    return FALSE;
}

/* Asks for a line of text, into text[256]. */
static int ask(const char *title, const char *prompt, char *text)
{
    question.title = title;
    question.prompt = prompt;
    question.text = text;
    return DialogBox(instance, MAKEINTRESOURCE(IDD_NAME), main_window, name_proc) == 1;
}

/* A job on the card's files is over: the page shows them as they are now. */
static void files_done(struct job *job)
{
    if (card.dialog && !jobs_slow())
        browser_go(&card, card.dir, job->context ? (const char *)job->args[3] : NULL);
}

/* select: what the list then selects. */
static void start_files(struct job *job, const char *select)
{
    job->done = files_done;
    _snprintf(job->args[3], PATH_LEN - 1, "%s", select);
    job->context = job;
    job_start(job);
}

static const char *const sizes[] = { "1.44 MB floppy", "720 KB floppy", "2.88 MB floppy", "100 MB hard disk",
                                     "250 MB hard disk", "500 MB hard disk", "1 GB hard disk", "2 GB hard disk" };
static const char *const size_codes[] = { "1.44M", "720K", "2.88M", "100M", "250M", "500M", "1G", "2G" };

static INT_PTR CALLBACK new_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    char name[256], size[40], path[PATH_LEN];
    int i, n;
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        for (i = 0; i < (int)(sizeof(sizes) / sizeof(sizes[0])); i++)
            SendDlgItemMessage(dialog, IDC_IMAGE_SIZE, CB_ADDSTRING, 0, (LPARAM)sizes[i]);
        SendDlgItemMessage(dialog, IDC_IMAGE_SIZE, CB_SETCURSEL, 0, 0);
        SetDlgItemText(dialog, IDC_NAME, "DISK.IMG");
        return TRUE;
    case WM_COMMAND:
        if (LOWORD(wparam) == IDCANCEL)
            EndDialog(dialog, 0);
        else if (LOWORD(wparam) == IDOK) {
            struct job *job;
            GetDlgItemText(dialog, IDC_NAME, name, sizeof(name));
            GetDlgItemText(dialog, IDC_IMAGE_SIZE, size, sizeof(size));
            n = SendDlgItemMessage(dialog, IDC_IMAGE_SIZE, CB_FINDSTRINGEXACT, (WPARAM)-1, (LPARAM)size);
            if (!name[0])
                return TRUE;
            join_path(path, sizeof(path), card.dir, name);
            job = job_command("New image", "Making the image", cmd_new, path, n >= 0 ? size_codes[n] : size, NULL);
            start_files(job, name);
            EndDialog(dialog, 1);
        }
        return TRUE;
    }
    return FALSE;
}

static void fetch_target(HWND dialog)
{
    char name[256], path[PATH_LEN];
    int sd = IsDlgButtonChecked(dialog, IDC_PC_CARD);
    int send = IsDlgButtonChecked(dialog, IDC_GUEST_PC);
    GetDlgItemText(dialog, IDC_NAME, name, sizeof(name));
    if (sd && !SendDlgItemMessage(dialog, IDC_TARGET, EM_GETMODIFY, 0, 0)) {
        join_path(path, sizeof(path), card.dir, leaf_name(name));
        SetDlgItemText(dialog, IDC_TARGET, path);
    }
    SetDlgItemText(dialog, IDC_PROMPT, send ?
        "Run tools/sdput.py --receive DIR on the PC. Enter a Windows source path and a filename for the PC." : sd ?
        "Run tools/sdput.py --serve DIR on the PC. The destination is on the SD card." :
        "Run tools/sdput.py --serve DIR on the PC. Enter a Windows destination such as D:\\GAME.ZIP.");
    EnableWindow(GetDlgItem(dialog, IDOK), name[0] != 0);
}

static INT_PTR CALLBACK fetch_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    char name[256], path[PATH_LEN], what[110];
    (void)lparam;
    switch (msg) {
    case WM_INITDIALOG:
        CheckRadioButton(dialog, IDC_PC_CARD, IDC_GUEST_PC, IDC_PC_CARD);
        SendDlgItemMessage(dialog, IDC_NAME, EM_LIMITTEXT, 190, 0);
        SendDlgItemMessage(dialog, IDC_TARGET, EM_LIMITTEXT, 250, 0);
        fetch_target(dialog);
        return TRUE;
    case WM_COMMAND:
        if (LOWORD(wparam) >= IDC_PC_CARD && LOWORD(wparam) <= IDC_GUEST_PC) {
            SetDlgItemText(dialog, IDC_TARGET, "");
            fetch_target(dialog);
        } else if (LOWORD(wparam) == IDC_NAME && HIWORD(wparam) == EN_CHANGE)
            fetch_target(dialog);
        else if (LOWORD(wparam) == IDCANCEL)
            EndDialog(dialog, 0);
        else if (LOWORD(wparam) == IDOK) {
            struct job *job;
            int sd = IsDlgButtonChecked(dialog, IDC_PC_CARD);
            int send = IsDlgButtonChecked(dialog, IDC_GUEST_PC);
            GetDlgItemText(dialog, IDC_NAME, name, sizeof(name));
            GetDlgItemText(dialog, IDC_TARGET, path, sizeof(path));
            if (!name[0] || !path[0])
                return TRUE;
            sprintf(what, "Copying %.70s %s the PC", leaf_name(name), send ? "to" : "from");
            if (send)
                job = job_command("To the PC", what, cmd_send, path, name, NULL);
            else {
                job = job_command("From the PC", what, cmd_fetch, name, path, sd ? NULL : "/G", NULL);
                job->work = work_fetch;
            }
            job->flags |= JOB_SLOW;
            if (sd)
                start_files(job, leaf_name(path));
            else
                job_start(job);
            EndDialog(dialog, 1);
        }
        return TRUE;
    }
    return FALSE;
}

/* ---- The SD Card page -------------------------------------------------------------------------- */

static void put(const char *file)
{
    char what[110];
    struct job *job;
    sprintf(what, "Copying %.70s to the SD card", leaf_name(file));
    job = job_command("Copy to card", what, cmd_put, file, card.dir, NULL);
    job->work = work_put;
    job->flags |= JOB_SLOW | JOB_RENAMES;
    start_files(job, leaf_name(file));
}

void card_drop(HDROP drop)
{
    char file[MAX_PATH];
    UINT n = DragQueryFile(drop, (UINT)-1, NULL, 0), i;
    int folders = 0;
    show_page(PAGE_CARD);
    for (i = 0; i < n; i++)
        if (DragQueryFile(drop, i, file, sizeof(file))) {
            if (GetFileAttributes(file) & FILE_ATTRIBUTE_DIRECTORY)
                folders++;
            else
                put(file);
        }
    DragFinish(drop);
    if (folders)
        message(MB_ICONINFORMATION, "Copy to card", "Folders are not copied: open them and drag their files.");
}

/* Win95's version of the open dialogs' structure. */
enum { OLD_OPENFILENAME = 76 };

static void put_files(void)
{
    static char files[8192];
    char file[MAX_PATH * 2];
    OPENFILENAME o;
    const char *p;
    files[0] = 0;
    memset(&o, 0, sizeof(o));
    o.lStructSize = OLD_OPENFILENAME;
    o.hwndOwner = main_window;
    o.lpstrFilter = "All files\0*.*\0";
    o.lpstrFile = files;
    o.nMaxFile = sizeof(files);
    o.lpstrTitle = "Copy to the SD card";
    o.Flags = OFN_EXPLORER | OFN_ALLOWMULTISELECT | OFN_FILEMUSTEXIST | OFN_HIDEREADONLY | OFN_NOCHANGEDIR;
    if (!GetOpenFileName(&o))
        return;
    p = files + strlen(files) + 1;
    if (!*p)
        put(files);
    for (; *p; p += strlen(p) + 1) {
        size_t n = strlen(files);
        _snprintf(file, sizeof(file) - 1, "%s%s%s", files, n && files[n - 1] == '\\' ? "" : "\\", p);
        put(file);
    }
}

static void get_file(const char *path, const char *name)
{
    char file[MAX_PATH], what[110];
    OPENFILENAME o;
    struct job *job;
    file[0] = 0;
    strncat(file, name, sizeof(file) - 1);
    memset(&o, 0, sizeof(o));
    o.lStructSize = OLD_OPENFILENAME;
    o.hwndOwner = main_window;
    o.lpstrFilter = "All files\0*.*\0";
    o.lpstrFile = file;
    o.nMaxFile = sizeof(file);
    o.lpstrTitle = "Copy to Windows";
    o.Flags = OFN_EXPLORER | OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST | OFN_HIDEREADONLY | OFN_NOCHANGEDIR;
    if (!GetSaveFileName(&o))
        return;
    sprintf(what, "Copying %.70s to Windows", name);
    job = job_command("Copy to Windows", what, cmd_get, path, file, NULL);
    job->flags |= JOB_SLOW;
    job_start(job);
}

static void delete_entry(const char *path, const struct entry *e)
{
    struct job *job;
    if (message(MB_YESNO | MB_ICONQUESTION, "Delete", "Delete the %s %s from the SD card?",
                e->dir ? "folder" : "file", path) != IDYES)
        return;
    job = job_command("Delete", "Deleting", cmd_del, path, NULL);
    job->flags |= JOB_RENAMES;
    start_files(job, "");
}

static void rename_entry(const char *path, const struct entry *e)
{
    char name[256], to[PATH_LEN];
    struct job *job;
    strcpy(name, e->name);
    if (!ask("Rename", "The new name:", name) || !strcmp(name, e->name))
        return;
    join_path(to, sizeof(to), card.dir, name);
    job = job_command("Rename", "Renaming", cmd_ren, path, to, NULL);
    job->flags |= JOB_RENAMES;
    start_files(job, name);
}

static void new_folder(void)
{
    char name[256] = "", path[PATH_LEN];
    if (!ask("New folder", "The folder's name:", name))
        return;
    join_path(path, sizeof(path), card.dir, name);
    start_files(job_command("New folder", "Making the folder", cmd_md, path, NULL), name);
}

static void open_entry(const struct entry *e)
{
    char path[PATH_LEN];
    join_path(path, sizeof(path), card.dir, e->name);
    if (e->kind == KIND_FLOPPY)
        insert_floppy(path, 0);
    else if (e->kind == KIND_CD)
        insert_disc(path);
    else if (e->kind == KIND_HDD) {
        POINT at;
        HMENU menu = CreatePopupMenu();
        int id;
        AppendMenu(menu, MF_STRING, 1, "Use as primary &master");
        AppendMenu(menu, MF_STRING, 2, "Use as primary &slave");
        GetCursorPos(&at);
        id = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, at.x, at.y, 0, main_window, NULL);
        DestroyMenu(menu);
        if (id)
            set_hard_disk(id == 1 ? SLOT_HDD : SLOT_HDD2, path);
    } else if (e->kind == KIND_SYNTH)
        load_synth(path);
}

void card_enter(void)
{
    struct entry *e;
    if (GetFocus() != card.list || browser_enter(&card))
        return;
    e = selected(&card);
    if (e)
        open_entry(e);
}

enum { C_OPEN = 1, C_GET, C_RENAME, C_DELETE, C_FOLDER, C_REFRESH };

/* The selected file's menu, at a place on the screen. */
static void card_menu(POINT at)
{
    struct entry *e = selected(&card), copy;
    char path[PATH_LEN];
    HMENU menu = CreatePopupMenu();
    const char *what;
    int id;
    if (e) {
        copy = *e;
        join_path(path, sizeof(path), card.dir, copy.name);
        what = copy.dir ? "&Open" : copy.kind == KIND_FLOPPY ? "&Insert in drive A" :
               copy.kind == KIND_CD ? "&Insert in the CD-ROM drive" :
               copy.kind == KIND_HDD ? "&Use as hard disk..." : copy.kind == KIND_SYNTH ? "&Load into the synth" : NULL;
        if (what) {
            AppendMenu(menu, MF_STRING, C_OPEN, what);
            SetMenuDefaultItem(menu, C_OPEN, FALSE);
        }
        if (!copy.dir)
            AppendMenu(menu, MF_STRING, C_GET, "&Copy to Windows...");
        if (what || !copy.dir)
            AppendMenu(menu, MF_SEPARATOR, 0, NULL);
        AppendMenu(menu, MF_STRING, C_RENAME, "Re&name...\tF2");
        AppendMenu(menu, MF_STRING, C_DELETE, "&Delete\tDel");
        AppendMenu(menu, MF_SEPARATOR, 0, NULL);
    }
    AppendMenu(menu, MF_STRING, C_FOLDER, "New &folder...");
    AppendMenu(menu, MF_STRING, C_REFRESH, "Re&fresh\tF5");
    id = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, at.x, at.y, 0, main_window, NULL);
    DestroyMenu(menu);
    if (!e && id != C_FOLDER && id != C_REFRESH)
        return;
    switch (id) {
    case C_OPEN:
        if (copy.dir)
            browser_go(&card, path, NULL);
        else
            open_entry(&copy);
        break;
    case C_GET: get_file(path, copy.name); break;
    case C_RENAME: rename_entry(path, &copy); break;
    case C_DELETE: delete_entry(path, &copy); break;
    case C_FOLDER: new_folder(); break;
    case C_REFRESH: browser_go(&card, card.dir, e ? copy.name : NULL); break;
    }
}

static void card_key(int key)
{
    struct entry *e = selected(&card), copy;
    char path[PATH_LEN];
    RECT r;
    POINT at;
    if (e) {
        copy = *e;
        join_path(path, sizeof(path), card.dir, copy.name);
    }
    switch (key) {
    case VK_BACK: browser_up(&card); break;
    case VK_F5: browser_go(&card, card.dir, e ? copy.name : NULL); break;
    case VK_F2:
        if (e)
            rename_entry(path, &copy);
        break;
    case VK_DELETE:
        if (e)
            delete_entry(path, &copy);
        break;
    case VK_APPS:
        ListView_GetItemRect(card.list, e ? ListView_GetNextItem(card.list, -1, LVNI_SELECTED) : 0, &r, LVIR_LABEL);
        at.x = e ? r.left + 20 : 20;
        at.y = e ? r.bottom : 20;
        ClientToScreen(card.list, &at);
        card_menu(at);
        break;
    }
}

/* The list takes the page's room. */
void card_size(void)
{
    RECT page, r;
    if (!card.dialog)
        return;
    GetClientRect(card.dialog, &page);
    GetWindowRect(card.list, &r);
    MapWindowPoints(NULL, card.dialog, (POINT *)&r, 2);
    MoveWindow(card.list, r.left, r.top, page.right - 2 * r.left, page.bottom - r.top - r.left, TRUE);
}

void card_changed(void)
{
    struct entry *e;
    if (!card.dialog || !card.entries || jobs_pending())
        return;
    e = selected(&card);
    browser_go(&card, card.dir, e ? e->name : NULL);
}

INT_PTR CALLBACK card_proc(HWND dialog, UINT msg, WPARAM wparam, LPARAM lparam)
{
    static int listed;
    POINT at;
    switch (msg) {
    case WM_INITDIALOG:
        browser_open(&card, dialog, 0, 1);
        return TRUE;
    case WM_SHOWWINDOW:
        if (wparam && !listed) {
            listed = 1;
            browser_go(&card, "", NULL);
        }
        break;
    case WM_NOTIFY:
        if (wparam != IDC_LIST)
            break;
        switch (((NMHDR *)lparam)->code) {
        case NM_DBLCLK: card_enter(); break;
        case NM_RCLICK:
            GetCursorPos(&at);
            card_menu(at);
            SetWindowLong(dialog, DWL_MSGRESULT, 1);
            return TRUE;
        case LVN_KEYDOWN: card_key(((LV_KEYDOWN *)lparam)->wVKey); break;
        }
        break;
    case WM_PICKED:
        browser_picked(&card);
        return TRUE;
    case WM_COMMAND:
        switch (LOWORD(wparam)) {
        case IDC_UP: browser_up(&card); break;
        case IDC_PATH:
            if (HIWORD(wparam) == CBN_CLOSEUP)
                PostMessage(dialog, WM_PICKED, 0, 0);
            break;
        case IDC_PUT: put_files(); break;
        case IDC_FETCH: DialogBox(instance, MAKEINTRESOURCE(IDD_FETCH), main_window, fetch_proc); break;
        case IDC_NEW: DialogBox(instance, MAKEINTRESOURCE(IDD_NEW), main_window, new_proc); break;
        case IDOK: card_enter(); break;
        }
        return TRUE;
    }
    return FALSE;
}
