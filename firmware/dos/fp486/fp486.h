/* FP486.EXE's commands. */
#ifndef FP486_H
#define FP486_H

#include "card.h"

int usage_error(const char *arg);
void print_size(unsigned long long bytes);
void reboot(void);

/* Status lines for the overview. */
void show_drives(void);
void show_boot(void);
void show_sound(void);
void show_synth(void);
void show_wlan(void);
const char *slot_name(int slot, const struct slot *s);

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
int cmd_cfg(int argc, char **argv);
int cmd_sb(int argc, char **argv);
int cmd_synth(int argc, char **argv);
int cmd_wlan(int argc, char **argv);

#endif
