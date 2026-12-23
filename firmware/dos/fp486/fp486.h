/* FP486.EXE's commands. */
#ifndef FP486_H
#define FP486_H

#include "card.h"
#include "modes.h"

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
extern const char *const slot_keys[SLOT_COUNT], *const slot_marks[SLOT_COUNT];
const char *next_hdd(int slot);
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

/* The display (video.c). Its refresh rate: the port is there, and modes
   faster than 60 Hz run at their own rate. */
int video_present(void);
int video_own_rate(void);
/* The HDMI output's mode can be changed. */
int hdmi_present(void);
/* The mode it has now. */
void hdmi_mode(struct video_mode *mode);
/* The monitor's modes. 0 if its EDID cannot be read: all known modes. */
int hdmi_monitor(struct monitor *monitor);
/* Switches, with the settings for this monitor. 0 if the clock did not start:
   the old mode is back. */
int hdmi_switch(const struct monitor *monitor, const struct video_mode *mode);
/* "1920x1080 60 Hz" */
void hdmi_format(char *text, size_t size, const struct video_mode *mode);
int hdmi_same(const struct video_mode *a, const struct video_mode *b);
extern const char *const hdmi_filters[3];
int hdmi_filter(void);
int hdmi_crt(void);
void hdmi_look(int filter, int crt);
/* How long to wait for an answer that the picture is there. */
enum { HDMI_CONFIRM_SECONDS = 15 };

#include "wlan.h"

int cmd_dir(int argc, char **argv);
int cmd_fdd(int argc, char **argv);
int cmd_cd(int argc, char **argv);
int cmd_hdd(int argc, char **argv);
int cmd_hdd2(int argc, char **argv);
int cmd_boot(int argc, char **argv);
int cmd_new(int argc, char **argv);
int cmd_del(int argc, char **argv);
int cmd_ren(int argc, char **argv);
int cmd_md(int argc, char **argv);
int cmd_put(int argc, char **argv);
int cmd_get(int argc, char **argv);
int cmd_fetch(int argc, char **argv);
int cmd_send(int argc, char **argv);
int cmd_cfg(int argc, char **argv);
int sb_configure(unsigned config);
int cmd_sb(int argc, char **argv);
int cmd_synth(int argc, char **argv);
int cmd_pace(int argc, char **argv);
int cmd_video(int argc, char **argv);
int cmd_info(int argc, char **argv);
int cmd_wlan(int argc, char **argv);
int cmd_time(int argc, char **argv);

#endif
