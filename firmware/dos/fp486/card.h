/* The SD card through the board's SD engine at 500h: raw sectors for FatFs,
 * the drives' image slots and the boot word. */
#ifndef FP486_CARD_H
#define FP486_CARD_H

#include "hw.h"
#include "ff.h"

/* The engine's status after a command, once it is no longer busy. */
u32 sd_command(u32 control);
int card_ready(void);
u32 card_sectors(void);
u32 card_clock_hz(void);

/* Sectors of the card; any count. 0 or the engine's error code. */
int card_read(u32 lba, u32 count, void *buffer);
int card_write(u32 lba, u32 count, const void *buffer);

/* An image slot (SLOT_HDD, SLOT_FDD, SLOT_CD, SLOT_HDD2). */
struct slot {
    u32 base, count;    /* count 0: empty */
    int read_only, locked;
};
void slot_query(int slot, struct slot *s);
/* Mounts count sectors from base (count 0 ejects). 0 or the error code. */
int slot_mount(int slot, u32 base, u32 count, int read_only);

const char *card_error(int code);

/* The FAT32 volume. fs_open mounts it once; 0 on success. */
extern FATFS card_fs;
const char *fs_open(void);
/* Forgets the volume and FP486.CFG, which another program may have changed. */
void fs_forget(void);
const char *fs_error(FRESULT result);

/* A file's place on the card: its first sector and its size. Images must be
 * contiguous for the drives; *contiguous says whether this one is. */
struct extent {
    u32 sector, bytes;
    int contiguous;
};
const char *file_extent(const char *path, struct extent *e);
/* Whether any of a file's clusters lie in a mounted image. */
int extent_mounted(const struct extent *e, int *slot);

#endif
