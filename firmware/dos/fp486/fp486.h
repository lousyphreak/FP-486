/* FP486.EXE's commands. */
#ifndef FP486_H
#define FP486_H

#include "card.h"

/* In Windows' directory: open, unshared, while a program uses the card. */
#define CLAIM_NAME "FP486.LCK"

/* Output: the console, or while the UI runs an action, its messages. */
int out(const char *format, ...);
int outs(const char *text);
int outc(int c);

int usage_error(const char *arg);
void overview(void);
void print_size(unsigned long long bytes);
void format_size(char *text, size_t size, unsigned long long bytes);
void reboot(void);

/* Status lines for the overview. */
void show_drives(void);
void show_boot(void);
void show_sound(void);
void show_synth(void);
void show_video(void);
void show_wlan(void);
const char *slot_name(int slot, const struct slot *s);

/* Whether the user has stopped a copy: the GUI Cancel button. */
int copy_stopped(void);

/* Image kinds of files on the card, by name and size. */
enum { KIND_OTHER, KIND_FLOPPY, KIND_HDD, KIND_CD };
int image_kind(const char *name, u32 bytes);
const char *extension(const char *path);
/* Whether no drive holds a file on the card; says which does. */
int not_mounted(const char *path);
/* A directory and a name as one path. */
void join_path(char *out, size_t size, const char *dir, const char *name);
/* FP486.CFG's BOOT= as a boot code (BOOT_HDD, BOOT_FDD, BOOT_CD). */
int boot_first(void);

/* The synth host: present, its status register, and a model's name. */
int synth_present(void);
unsigned synth_state(void);
const char *synth_model(unsigned state);
enum {
    SYNTH_RUNNING = 0x010, SYNTH_LOADING = 0x020, SYNTH_HEADER = 0x080,
    SYNTH_CPU_FAULT = 0x100, SYNTH_SUB_FAULT = 0x200
};

/* The display's refresh rate (video.c): the port is there, and modes faster
   than 60 Hz run at their own rate. */
int video_present(void);
int video_own_rate(void);

/* The WLAN behind the network card (wlan.c). */
enum { W_OFF, W_JOINING, W_CONNECTED, W_NO_NETWORK, W_BAD_AUTH, W_FAILED, W_UNAVAILABLE };
struct wlan_info {
    unsigned state;          /* W_... */
    int rssi;                /* dBm, while connected */
    int allow_n;             /* b/g/n instead of b/g */
    u8 mac[6];
    char ssid[33];           /* the network asked for */
    u32 rx, rx_dropped, tx, tx_failed;
    unsigned nic_base, nic_irq;  /* the card's I/O block (0: none) and IRQ */
};
struct wlan_network {
    int rssi;
    unsigned channel;
    const char *security;
    char ssid[33];
};
int wlan_present(void);
/* 0, or -1 when the Pico does not answer within ticks. */
int wlan_query(struct wlan_info *w, u32 ticks);
/* Networks in range, strongest first: the count, or -1. */
int wlan_scan(struct wlan_network *networks, int max);
const char *wlan_state_name(unsigned state);
/* The network card's I/O base (0: none) and IRQ. */
unsigned wlan_nic(unsigned *irq);

int cmd_dir(int argc, char **argv);
int cmd_fdd(int argc, char **argv);
int cmd_cd(int argc, char **argv);
int cmd_hdd(int argc, char **argv);
int cmd_boot(int argc, char **argv);
int cmd_new(int argc, char **argv);
int cmd_del(int argc, char **argv);
int cmd_ren(int argc, char **argv);
int cmd_md(int argc, char **argv);
int cmd_put(int argc, char **argv);
int cmd_get(int argc, char **argv);
int cmd_fetch(int argc, char **argv);
int cmd_cfg(int argc, char **argv);
int sb_configure(unsigned config);
int cmd_sb(int argc, char **argv);
int cmd_synth(int argc, char **argv);
int cmd_video(int argc, char **argv);
int cmd_info(int argc, char **argv);
int cmd_wlan(int argc, char **argv);

#endif
