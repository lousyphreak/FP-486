/* The worker: the only thread that touches the board, so FP486.EXE's code
 * runs as it does in DOS, one thing at a time. It takes jobs from a queue;
 * each one claims the card (a DOS window may run FP486.EXE), starts from
 * the card as it is now, and ends with a fresh look at the board. */
#include <ctype.h>
#include <process.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fp486w.h"
#include "cfg.h"

#include <objbase.h>
#include <shlobj.h>

static HWND window;
static HANDLE wake;
static CRITICAL_SECTION guard;
static struct job *queue, *running;
static volatile int cancelled;
static int percent = -1;
static char detail[80];
static struct job *mine;        /* running, as the worker alone uses it */

/* ---- What FP486.EXE's code expects of its program ----------------------------- */

u32 win_ticks(void)
{
    return (u32)((unsigned __int64)GetTickCount() * 182 / 10000);
}

void win_pause(void)
{
    Sleep(5);
}

int copy_stopped(void)
{
    return cancelled;
}

static char line[200];
static size_t line_length;
static u32 posted_at;

static void end_line(void)
{
    size_t n = strlen(mine->text);
    if (line_length && n + line_length + 2 < sizeof(mine->text))
        sprintf(mine->text + n, "%s\n", line);
    line_length = 0;
    line[0] = 0;
}

/* A line like "name:  34%" or "Copying  34%  5 of 14 MB, ..." is progress. */
static void show_progress(void)
{
    const char *p = strchr(line, '%');
    int value = 0, unit = 1, changed;
    if (!p || p == line || !isdigit((unsigned char)p[-1]))
        return;
    for (; p > line && isdigit((unsigned char)p[-1]); p--, unit *= 10)
        value += (p[-1] - '0') * unit;
    p = strchr(line, '%') + 1;
    EnterCriticalSection(&guard);
    changed = value != percent;
    percent = value;
    while (*p == ' ')
        p++;
    _snprintf(detail, sizeof(detail) - 1, "%s", p);
    LeaveCriticalSection(&guard);
    if ((changed || *p) && GetTickCount() - posted_at > 150) {
        posted_at = GetTickCount();
        PostMessage(window, WM_JOB_PROGRESS, 0, 0);
    }
}

static void take(const char *text)
{
    if (!mine)
        return;
    for (; *text; text++)
        if (*text == '\n')
            end_line();
        else if (*text == '\r')
            line_length = 0;
        else if (line_length + 1 < sizeof(line)) {
            line[line_length++] = *text;
            line[line_length] = 0;
        }
    line[line_length] = 0;
    show_progress();
}

int out(const char *format, ...)
{
    char text[600];
    va_list args;
    int n;
    va_start(args, format);
    n = _vsnprintf(text, sizeof(text) - 1, format, args);
    va_end(args);
    text[sizeof(text) - 1] = 0;
    take(text);
    return n;
}

int outs(const char *text)
{
    take(text);
    take("\n");
    return 1;
}

int outc(int c)
{
    char text[2];
    text[0] = (char)c;
    text[1] = 0;
    take(text);
    return c;
}

void reboot(void)
{
    ExitWindowsEx(EWX_REBOOT, 0);
}

int usage_error(const char *arg)
{
    out("Not understood: %s\n", arg);
    return 2;
}

/* ---- The board's state ------------------------------------------------------------ */

static struct { u32 base; char name[PATH_LEN]; } known[3];

static void forget_names(void)
{
    memset(known, 0, sizeof(known));
}

static void slashes(char *path)
{
    for (; *path; path++)
        if (*path == '/')
            *path = '\\';
}

static void look(struct board *b)
{
    static const char *const keys[] = { "HDD", "FDD", "CD" };
    const char *trouble = NULL, *text;
    DWORD clusters;
    FATFS *fs;
    int i;
    memset(b, 0, sizeof(*b));
    if (!card_ready())
        trouble = "The SD card is not ready";
    else if ((trouble = fs_open()) == NULL && (trouble = cfg_load()) == NULL)
        b->ready = 1;
    if (trouble)
        _snprintf(b->trouble, sizeof(b->trouble) - 1, "%s", trouble);
    b->sectors = card_sectors();
    b->hz = card_clock_hz();
    if (b->ready) {
        b->size = (unsigned long long)(card_fs.n_fatent - 2) * card_fs.csize * 512;
        if (f_getfree("", &clusters, &fs) == FR_OK)
            b->room = (unsigned long long)clusters * fs->csize * 512;
        for (i = 0; i < 3; i++) {
            struct slot s;
            slot_query(i, &s);
            b->drive[i].base = s.base;
            b->drive[i].sectors = s.count;
            b->drive[i].read_only = s.read_only;
            if (!s.count)
                continue;
            if (known[i].base != s.base) {
                struct extent e;
                known[i].base = s.base;
                known[i].name[0] = 0;
                text = cfg_get(keys[i]);
                if (!text || !*text || file_extent(text, &e) || (e.sector != s.base && e.sector != s.base + 1))
                    text = slot_name(i, &s);
                if (text)
                    _snprintf(known[i].name, PATH_LEN - 1, "%s", text);
                slashes(known[i].name);
            }
            strcpy(b->drive[i].name, known[i].name);
        }
        text = cfg_get("HDD");
        _snprintf(b->hdd_next, sizeof(b->hdd_next) - 1, "%s", text ? text : "HDD.IMG");
        slashes(b->hdd_next);
        b->boot_first = boot_first();
        text = cfg_get("WLAN_SSID");
        if (text)
            _snprintf(b->wlan_saved, sizeof(b->wlan_saved) - 1, "%s", text);
    } else
        b->boot_first = BOOT_HDD;
    b->boot_once = in32(SD_BOOT);
    if (b->boot_once > BOOT_CD)
        b->boot_once = BOOT_DEFAULT;
    b->sb = inpw(SB_CONFIG);
    b->synth_present = synth_present();
    if (b->synth_present)
        b->synth = synth_state();
    b->video_present = video_present();
    b->video_70 = video_own_rate();
    b->pico = inp(PICO_STATUS);
    b->wlan_present = wlan_present();
    b->wlan_answers = b->wlan_present && !wlan_query(&b->wlan, 9);
}

/* ---- Drive A's disk ------------------------------------------------------------------ */

/* INT 21h through VWIN32: Windows 95's and 98's way to its own disk calls. */
static int dos(HANDLE vwin32, DWORD eax, DWORD ebx, DWORD ecx, DWORD edx)
{
    struct { DWORD ebx, edx, ecx, eax, edi, esi, flags; } r;
    DWORD got;
    memset(&r, 0, sizeof(r));
    r.eax = eax;
    r.ebx = ebx;
    r.ecx = ecx;
    r.edx = edx;
    r.flags = 1;
    if (!DeviceIoControl(vwin32, 1, &r, sizeof(r), &r, sizeof(r), &got, NULL))
        return -1;
    return r.flags & 1 ? (int)(r.eax & 0xffff) : 0;
}

enum { LOCK_VOLUME = 0x084a, UNLOCK_VOLUME = 0x086a, IN_USE = 5 };

/* Writes out what Windows holds for drive A and takes the disk from it:
   0 when files on it are open. */
static HANDLE vwin32;
static int locked;

static int floppy_take(int force)
{
    struct slot s;
    int error;
    vwin32 = NULL;
    locked = 0;
    slot_query(SLOT_FDD, &s);
    if (!s.count)
        return 1;
    vwin32 = CreateFile("\\\\.\\vwin32", 0, 0, NULL, 0, FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (vwin32 == INVALID_HANDLE_VALUE) {
        vwin32 = NULL;
        return 1;
    }
    dos(vwin32, 0x710d, 0, 1, 1);
    error = dos(vwin32, 0x440d, 1, LOCK_VOLUME, 0);
    locked = !error;
    if (error == IN_USE && !force) {
        CloseHandle(vwin32);
        vwin32 = NULL;
        return 0;
    }
    return 1;
}

static void floppy_give(void)
{
    if (!vwin32)
        return;
    if (locked)
        dos(vwin32, 0x440d, 1, UNLOCK_VOLUME, 0);
    CloseHandle(vwin32);
    vwin32 = NULL;
}

/* ---- The work -------------------------------------------------------------------------- */

static int run_command(struct job *job)
{
    char *argv[JOB_ARGS];
    int i;
    for (i = 0; i < job->argc; i++)
        argv[i] = job->args[i];
    return job->command(job->argc, argv) != 0;
}

static void work_command(struct job *job)
{
    job->rc = run_command(job);
}

void work_refresh(struct job *job)
{
    (void)job;
}

void work_floppy(struct job *job)
{
    if (!floppy_take(job->flags & JOB_FORCE)) {
        strcpy(job->text, "Files on the disk in drive A are open. Change the disk anyway?");
        job->rc = RC_ASK;
        return;
    }
    job->rc = run_command(job);
    floppy_give();
    SHChangeNotify(SHCNE_UPDATEDIR, SHCNF_PATH, "A:\\", NULL);
}

static int entry_order(const void *a, const void *b)
{
    const struct entry *x = a, *y = b;
    if (x->dir != y->dir)
        return y->dir - x->dir;
    return stricmp(x->name, y->name);
}

void work_list(struct job *job)
{
    static FILINFO info;
    static FIL f;
    struct slot slots[3];
    DIR d;
    FRESULT r;
    int i, room = 0;
    const char *error = fs_open();
    if (error) {
        out("%s\n", error);
        job->rc = RC_FAILED;
        return;
    }
    for (i = 0; i < 3; i++)
        slot_query(i, &slots[i]);
    r = f_opendir(&d, job->args[0]);
    if (r != FR_OK) {
        out("%s: %s\n", job->args[0], fs_error(r));
        job->rc = RC_FAILED;
        return;
    }
    while (f_readdir(&d, &info) == FR_OK && info.fname[0]) {
        struct entry *e;
        char path[PATH_LEN];
        if (info.fattrib & (AM_HID | AM_SYS))
            continue;
        if (job->count == room) {
            struct entry *more;
            room += 100;
            more = realloc(job->entries, room * sizeof(*more));
            if (!more)
                break;
            job->entries = more;
        }
        e = &job->entries[job->count++];
        strcpy(e->name, info.fname);
        e->bytes = (u32)info.fsize;
        e->dir = (info.fattrib & AM_DIR) != 0;
        e->slot = -1;
        e->kind = e->dir ? KIND_OTHER : (u8)image_kind(e->name, e->bytes);
        if (!e->dir && e->kind == KIND_OTHER && e->bytes == 0x400000)
            e->kind = KIND_SYNTH;
        if (e->dir)
            continue;
        join_path(path, sizeof(path), job->args[0], e->name);
        if ((e->kind != KIND_OTHER || !stricmp(extension(e->name), ".BIN")) && f_open(&f, path, FA_READ) == FR_OK) {
            u32 sector = f.obj.sclust < 2 ? 0 :
                         (u32)(card_fs.database + (LBA_t)card_fs.csize * (f.obj.sclust - 2));
            f_close(&f);
            for (i = 0; i < 3; i++)
                if (sector && sector >= slots[i].base && sector < slots[i].base + slots[i].count)
                    e->slot = (signed char)i;
        }
    }
    f_closedir(&d);
    if (job->count)
        qsort(job->entries, job->count, sizeof(*job->entries), entry_order);
}

void work_put(struct job *job)
{
    char target[PATH_LEN], temp[PATH_LEN], *argv[2];
    FILINFO info;
    const char *error = fs_open();
    int exists;
    FRESULT r;
    if (error) {
        out("%s\n", error);
        job->rc = RC_FAILED;
        return;
    }
    join_path(target, sizeof(target), job->args[1], leaf_name(job->args[0]));
    exists = f_stat(target, &info) == FR_OK;
    if (exists && (info.fattrib & AM_DIR)) {
        out("%s is a folder on the SD card.\n", target);
        job->rc = RC_FAILED;
        return;
    }
    if (exists && !(job->flags & JOB_FORCE)) {
        sprintf(job->text, "The SD card has a file %.260s already. Replace it?", target);
        job->rc = RC_ASK;
        return;
    }
    if (exists && !not_mounted(target)) {
        job->rc = RC_FAILED;
        return;
    }
    argv[0] = job->args[0];
    argv[1] = target;
    if (exists) {
        /* The old file stays until the new one is whole. */
        join_path(temp, sizeof(temp), job->args[1], "FP486W.$$$");
        f_unlink(temp);
        argv[1] = temp;
    }
    job->rc = cmd_put(2, argv) != 0;
    if (job->rc && exists) {
        /* What went wrong, under the name the user knows. */
        char why[200], *p;
        end_line();
        p = strstr(job->text, "$$$: ");
        if (p) {
            _snprintf(why, sizeof(why) - 1, "%s", p + 5);
            why[sizeof(why) - 1] = 0;
            sprintf(job->text, "%s: %s", target, why);
        }
    }
    if (!job->rc && exists) {
        r = f_unlink(target);
        if (r == FR_OK)
            r = f_rename(temp, target);
        if (r != FR_OK) {
            out("%s: %s\n", target, fs_error(r));
            job->rc = RC_FAILED;
        }
    }
}

void work_fetch(struct job *job)
{
    static char replace[] = "/Y";
    char *argv[3];
    FILINFO info;
    if (!(job->flags & JOB_FORCE) && !fs_open() && f_stat(job->args[1], &info) == FR_OK &&
        !(info.fattrib & AM_DIR)) {
        sprintf(job->text, "The SD card has a file %.260s already. Replace it?", job->args[1]);
        job->rc = RC_ASK;
        return;
    }
    argv[0] = job->args[0];
    argv[1] = job->args[1];
    argv[2] = replace;
    job->rc = cmd_fetch(3, argv) != 0;
}

void work_scan(struct job *job)
{
    job->count = wlan_scan(job->networks, 28);
    if (job->count < 0) {
        job->count = 0;
        outs("The Pico did not answer, or its radio does not work.");
        job->rc = RC_FAILED;
    }
}

void work_join(struct job *job)
{
    static char no_save[] = "/NS";
    char *argv[3], key[70];
    struct wlan_info w;
    const char *text;
    int n = 1;
    argv[0] = job->args[0];
    key[0] = 0;
    strncat(key, job->args[1], sizeof(key) - 1);
    /* No key: the one saved with the network, if it is this one. */
    if (!key[0] && !fs_open() && !cfg_load() && (text = cfg_get("WLAN_SSID")) != NULL && !strcmp(text, argv[0]) &&
        (text = cfg_get("WLAN_KEY")) != NULL)
        strncat(key, text, sizeof(key) - 1);
    if (key[0])
        argv[n++] = key;
    if (!job->n)
        argv[n++] = no_save;
    job->rc = cmd_wlan(n, argv) != 0;
    memset(key, 0, sizeof(key));
    memset(job->args[1], 0, sizeof(job->args[1]));
    if (!job->rc && (wlan_query(&w, 36) || w.state != W_CONNECTED)) {
        job->text[0] = 0;
        out("The board did not join %s: %s.\n", job->args[0],
            w.state == W_NO_NETWORK ? "the network was not found" : w.state == W_BAD_AUTH ? "the key is wrong" :
            w.state == W_JOINING ? "it is still trying" : "it did not answer");
        job->rc = RC_FAILED;
    }
}

void work_keep(struct job *job)
{
    static const char *const keys[] = { "HDD", "FDD", "CD" };
    const char *error = fs_open();
    int i;
    if (!error)
        error = cfg_load();
    for (i = SLOT_FDD; !error && i <= SLOT_CD; i++) {
        struct slot s;
        const char *name;
        slot_query(i, &s);
        name = s.count ? slot_name(i, &s) : "";
        if (name)
            cfg_set(keys[i], name);
    }
    if (!error)
        error = cfg_save();
    if (error) {
        out("%s: %s\n", CFG_NAME, error);
        job->rc = RC_FAILED;
    }
}

/* ---- The thread --------------------------------------------------------------------------- */

/* The card, shared with FP486.EXE in DOS windows through a file both open
   unshared; NULL when one has it for longer than ms. */
static HANDLE claim(u32 ms)
{
    char path[MAX_PATH + 20];
    UINT n = GetWindowsDirectory(path, MAX_PATH);
    u32 start = GetTickCount();
    if (n && path[n - 1] != '\\')
        path[n++] = '\\';
    strcpy(path + n, CLAIM_NAME);
    for (;;) {
        HANDLE file = CreateFile(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (file != INVALID_HANDLE_VALUE)
            return file;
        if (GetLastError() != ERROR_SHARING_VIOLATION)
            return INVALID_HANDLE_VALUE;
        if (GetTickCount() - start >= ms)
            return NULL;
        Sleep(100);
    }
}

static void run(struct job *job)
{
    HANDLE held = claim(job->flags & JOB_QUIET ? 0 : 5000);
    if (!held) {
        strcpy(job->text, "FP486 is open in a DOS window and has the SD card. Close it there and try again.");
        job->rc = RC_FAILED;
        return;
    }
    fs_forget();
    if (job->flags & JOB_RENAMES)
        forget_names();
    job->work(job);
    end_line();
    if (job->flags & JOB_RENAMES)
        forget_names();
    look(&job->board);
    job->fresh = 1;
    if (held != INVALID_HANDLE_VALUE)
        CloseHandle(held);
}

static void worker(void *nothing)
{
    (void)nothing;
    for (;;) {
        struct job *job;
        WaitForSingleObject(wake, INFINITE);
        EnterCriticalSection(&guard);
        job = queue;
        if (job) {
            queue = job->next;
            running = job;
            cancelled = 0;
            percent = -1;
            detail[0] = 0;
        }
        LeaveCriticalSection(&guard);
        if (!job)
            continue;
        mine = job;
        line_length = 0;
        line[0] = 0;
        PostMessage(window, WM_JOB_STARTED, 0, 0);
        run(job);
        if (cancelled && job->rc == RC_FAILED)
            job->flags |= JOB_QUIET;
        mine = NULL;
        EnterCriticalSection(&guard);
        running = NULL;
        LeaveCriticalSection(&guard);
        PostMessage(window, WM_JOB_DONE, 0, (LPARAM)job);
    }
}

int work_start(HWND w)
{
    unsigned long thread;
    window = w;
    InitializeCriticalSection(&guard);
    SetErrorMode(SEM_FAILCRITICALERRORS);
    wake = CreateSemaphore(NULL, 0, 10000, NULL);
    thread = _beginthread(worker, 65536, NULL);
    if (thread == (unsigned long)-1)
        return 0;
    /* Its waits poll the board: let the window go first. */
    SetThreadPriority((HANDLE)thread, THREAD_PRIORITY_BELOW_NORMAL);
    return 1;
}

struct job *job_new(const char *title, const char *what, void (*work)(struct job *), void (*done)(struct job *))
{
    struct job *job = calloc(1, sizeof(*job));
    if (!job) {
        MessageBox(main_window, "Out of memory.", APP, MB_ICONSTOP);
        ExitProcess(1);
    }
    _snprintf(job->title, sizeof(job->title) - 1, "%s", title);
    _snprintf(job->what, sizeof(job->what) - 1, "%s", what);
    job->work = work;
    job->done = done;
    return job;
}

struct job *job_command(const char *title, const char *what, int (*command)(int, char **), ...)
{
    struct job *job = job_new(title, what, work_command, NULL);
    const char *arg;
    va_list args;
    job->command = command;
    va_start(args, command);
    while ((arg = va_arg(args, const char *)) != NULL && job->argc < JOB_ARGS)
        _snprintf(job->args[job->argc++], PATH_LEN - 1, "%s", arg);
    va_end(args);
    return job;
}

struct job *job_again(const struct job *old)
{
    struct job *job = job_new(old->title, old->what, old->work, old->done);
    job->command = old->command;
    job->flags = old->flags;
    job->argc = old->argc;
    memcpy(job->args, old->args, sizeof(job->args));
    job->n = old->n;
    job->context = old->context;
    return job;
}

void job_start(struct job *job)
{
    struct job **end;
    EnterCriticalSection(&guard);
    for (end = &queue; *end; end = &(*end)->next)
        ;
    *end = job;
    LeaveCriticalSection(&guard);
    ReleaseSemaphore(wake, 1, NULL);
}

void job_free(struct job *job)
{
    free(job->entries);
    free(job);
}

int jobs_pending(void)
{
    struct job *job;
    int n;
    EnterCriticalSection(&guard);
    n = running != NULL;
    for (job = queue; job; job = job->next)
        n++;
    LeaveCriticalSection(&guard);
    return n;
}

int jobs_slow(void)
{
    struct job *job;
    int n;
    EnterCriticalSection(&guard);
    n = running && running->flags & JOB_SLOW;
    for (job = queue; job; job = job->next)
        n += (job->flags & JOB_SLOW) != 0;
    LeaveCriticalSection(&guard);
    return n;
}

void jobs_cancel(void)
{
    struct job **at, *job;
    EnterCriticalSection(&guard);
    for (at = &queue; (job = *at) != NULL;)
        if (job->flags & JOB_SLOW) {
            *at = job->next;
            job_free(job);
        } else
            at = &job->next;
    if (running && running->flags & JOB_SLOW)
        cancelled = 1;
    LeaveCriticalSection(&guard);
}

int job_progress(char *text, size_t size)
{
    int value;
    EnterCriticalSection(&guard);
    value = percent;
    _snprintf(text, size - 1, "%s", detail);
    text[size - 1] = 0;
    LeaveCriticalSection(&guard);
    return value;
}

int job_running(char *title, char *what)
{
    unsigned flags = 0;
    title[0] = what[0] = 0;
    EnterCriticalSection(&guard);
    if (running) {
        strcpy(title, running->title);
        strcpy(what, running->what);
        flags = running->flags;
    }
    LeaveCriticalSection(&guard);
    return (int)flags;
}

int work_wait(u32 ms)
{
    u32 start = GetTickCount();
    while (jobs_pending()) {
        if (GetTickCount() - start > ms)
            return 0;
        Sleep(20);
    }
    return 1;
}
