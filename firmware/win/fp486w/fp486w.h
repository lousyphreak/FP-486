/* FP486W.EXE: FP-486 Control, the board's control program for Windows 95
 * and 98. It runs the same code as FP486.EXE (firmware/dos/fp486) on the
 * board's ports, which those Windows leave to programs.
 *
 *   main.c   the window, the tray icon, the settings and setup
 *   pages.c  the Drives, Network, Sound, Display and System pages
 *   files.c  the SD Card page and the dialogs about its files
 *   work.c   the thread that alone touches the board
 *   links.c  FETCH's ways to the PC through Windows
 *   mixer.c  the line input's volume
 */
#ifndef FP486W_H
#define FP486W_H

/* card.h's FatFs takes its types from windows.h here. */
#include "card.h"
#include "fp486.h"

#include <commctrl.h>
#include <shellapi.h>

#include "resource.h"

#define APP "FP-486 Control"
#define APP_CLASS "FP486Control"
#define PATH_LEN 300

/* ---- The board, as the worker last saw it ---------------------------------- */

struct drive {
    u32 base, sectors;          /* sectors 0: empty */
    int read_only;
    char name[PATH_LEN];        /* "" when no file on the card is known for it */
};
struct board {
    int ready;                  /* the card answers and holds FAT32 */
    char trouble[80];           /* why not */
    u32 sectors, hz;
    unsigned long long room, size;      /* bytes free, and all */
    struct drive drive[SLOT_COUNT];
    char hdd_next[2][PATH_LEN];         /* primary master, slave at next boot */
    int boot_first;
    u32 boot_once;
    unsigned sb;                        /* 52Ch */
    int synth_present;
    unsigned synth;                     /* synth_state() */
    int video_present, video_70;
    int hdmi_present, hdmi_filter, hdmi_crt;
    struct video_mode hdmi_mode;
    unsigned pico;                      /* 558h */
    int wlan_present, wlan_answers;
    struct wlan_info wlan;
    char wlan_saved[33];                /* the network joined at power-on */
};
extern struct board board;      /* the window's copy */

/* ---- Jobs for the worker ------------------------------------------------------ */

struct entry {
    char name[256];
    u32 bytes;
    u8 dir, kind;               /* KIND_... */
    signed char slot;           /* the drive that holds it, or -1 */
};
enum { KIND_SYNTH = 10 };

/* Job flags. */
enum {
    JOB_SLOW = 1,       /* shows the progress window */
    JOB_QUIET = 2,      /* no message when it fails */
    JOB_FORCE = 4,      /* the user said yes to its question */
    JOB_RENAMES = 8     /* a drive's file may have another name after it */
};
/* A job's result: 0, 1 (failed: text says why) or a question (text). */
enum { RC_OK, RC_FAILED, RC_ASK = 100 };

enum { JOB_ARGS = 4 };
struct job {
    /* On the worker: the work, its result in rc (and text). */
    void (*work)(struct job *);
    /* On the window's thread, once it is over; may be NULL. */
    void (*done)(struct job *);
    int (*command)(int argc, char **argv);      /* job_command's */
    unsigned flags;
    char title[40];             /* a message box's caption */
    char what[120];             /* "Copying X": the progress window, the status line */
    int argc;
    char args[JOB_ARGS][PATH_LEN];
    int n;
    void *context;              /* the caller's, not freed */
    int rc;
    char text[1200];
    int fresh;                  /* board holds the state after it */
    struct board board;
    struct entry *entries;      /* job_list's */
    int count;
    struct wlan_network networks[28];   /* job_scan's */
    struct job *next;
};

/* Messages to the main window. */
enum {
    WM_TRAY = WM_APP + 1, WM_JOB_STARTED, WM_JOB_PROGRESS, WM_JOB_DONE, WM_SHOW_ME, WM_QUIT_NOW, WM_PICKED
};

int work_start(HWND window);
struct job *job_new(const char *title, const char *what, void (*work)(struct job *), void (*done)(struct job *));
void job_start(struct job *job);
/* A copy of a job to start again. */
struct job *job_again(const struct job *job);
void job_free(struct job *job);
/* One of FP486.EXE's commands; its arguments end with NULL. */
struct job *job_command(const char *title, const char *what, int (*command)(int, char **), ...);
/* Jobs not over yet, and whether a slow one is among them. */
int jobs_pending(void);
int jobs_slow(void);
/* Stops the slow jobs. */
void jobs_cancel(void);
/* The running job's flags, its title[40] and what[120]. */
int job_running(char *title, char *what);
/* The running slow job's progress: 0 to 100, or -1; its detail text. */
int job_progress(char *detail, size_t size);

/* Work functions. */
void work_refresh(struct job *job);
void work_floppy(struct job *job);      /* command cmd_fdd with the floppy's files closed */
void work_list(struct job *job);        /* args[0]: the directory */
void work_put(struct job *job);         /* args: Windows file, card directory */
void work_fetch(struct job *job);       /* args: PC name, target, optional /G */
void work_scan(struct job *job);
void work_join(struct job *job);        /* args: ssid, key; n: save */
void work_keep(struct job *job);        /* saves what drive A and the CD drive hold */

/* Waits for the jobs to end, at most ms. */
int work_wait(u32 ms);

/* ---- The window --------------------------------------------------------------------- */

extern HINSTANCE instance;
extern HWND main_window;
extern HFONT bold_font;

enum { PAGE_DRIVES, PAGE_CARD, PAGE_NETWORK, PAGE_SOUND, PAGE_DISPLAY, PAGE_SYSTEM, PAGES };
void show_page(int page);
HWND page_window(int page);
/* Shows board on the status line and every page. */
void show_board(void);
void refresh(void);
void restart_windows(const char *question);
int message(UINT style, const char *title, const char *format, ...);

/* Settings, in HKEY_CURRENT_USER. */
int setting(const char *name, int otherwise);
void set_setting(const char *name, int value);
void setting_text(const char *name, char *text, u32 size);
void set_setting_text(const char *name, const char *text);
int autostart(void);
void set_autostart(int on);

/* Recently used images: "Floppy", "Disc" and "Synth". */
enum { RECENT = 8 };
int recent(const char *list, int n, char *path);
void recent_add(const char *list, const char *path);

/* ---- The pages ------------------------------------------------------------------------ */

INT_PTR CALLBACK drives_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
INT_PTR CALLBACK card_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
INT_PTR CALLBACK network_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
INT_PTR CALLBACK sound_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
INT_PTR CALLBACK display_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
INT_PTR CALLBACK system_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam);
void pages_show(void);
void card_size(void);           /* the page's size changed */
void card_changed(void);        /* a drive holds another image */
void card_enter(void);          /* Enter in the list */
void card_drop(HDROP drop);

/* Actions, from the pages and the tray menu. */
void insert_floppy(const char *path, int read_only);
void insert_disc(const char *path);
void set_hard_disk(int slot, const char *path);
void eject(int slot);
void browse_drive(int slot);
void load_synth(const char *path);
void browse_synth(void);
void stop_synth(void);
void leave_network(void);
void set_video(int rate_70);
void set_boot_once(int code);
const char *leaf_name(const char *path);
void drive_text(int slot, char *text, size_t size);     /* its image's name, or "(empty)" */
void wlan_text(char *text, size_t size);

/* Picks a file on the card, of kinds (bits of KIND_...); 0 if none. */
int pick_file(HWND owner, const char *title, unsigned kinds, const char *start, char *path);

/* The line input's volume, 0 to 100; -1 when there is none. */
int mixer_line(void);
void mixer_set_line(int volume);

#endif
