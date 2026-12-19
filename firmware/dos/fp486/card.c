/* The SD card through the board's SD engine, and FatFs's disk layer on it. */
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "card.h"
#include "cfg.h"
#include "diskio.h"

FATFS card_fs;
static int fs_mounted;

void wait_ticks(u32 n)
{
    u32 start = BIOS_TICKS;
    while (BIOS_TICKS - start < n)
        poll_pause();
}

/* The status once the engine is idle. No engine (the port floats) reads as
   not ready; one that stays busy for five seconds as a card timeout. */
static u32 sd_settle(void)
{
    u32 status = in32(SD_CONTROL), start;
    if (status == 0xffffffffu)
        return 7u << 8;
    start = BIOS_TICKS;
    while (status & SD_BUSY) {
        if (BIOS_TICKS - start > 91)
            return 7u << 8;
        status = in32(SD_CONTROL);
    }
    return status;
}

u32 sd_command(u32 control)
{
    sd_settle();
    out32(SD_CONTROL, control);
    return sd_settle();
}

static u32 sd_request(u32 control, u32 lba, u32 count)
{
    sd_settle();
    out32(SD_LBA, lba);
    out32(SD_COUNT, count);
    out32(SD_CONTROL, control);
    return sd_settle();
}

static int sd_error(u32 status)
{
    return (int)(status >> 8 & 0xff);
}

int card_ready(void)
{
    return (sd_settle() & SD_READY) != 0;
}

u32 card_sectors(void)
{
    return in32(SD_LAST) + 1;
}

u32 card_clock_hz(void)
{
    return in32(SD_CLOCK);
}

int card_read(u32 lba, u32 count, void *buffer)
{
    u8 *p = buffer;
    while (count) {
        u32 n = count < SD_MAX_SECTORS ? count : SD_MAX_SECTORS;
        u32 status = sd_request(SD_READ_CARD, lba, n);
        if (!(status & SD_READ_DATA))
            return sd_error(status) ? sd_error(status) : SD_E_INVALID;
        in_block(SD_DATA, p, n * 128);
        p += n * 512;
        lba += n;
        count -= n;
    }
    return 0;
}

/* Set when the engine refused a write: it would have touched a mounted
   image. FatFs only sees a disk error. */
static int card_refused;

int card_write(u32 lba, u32 count, const void *buffer)
{
    const u8 *p = buffer;
    while (count) {
        u32 n = count < SD_MAX_SECTORS ? count : SD_MAX_SECTORS;
        u32 status = sd_request(SD_WRITE_CARD, lba, n);
        if (!(status & SD_WRITE_DATA)) {
            int error = sd_error(status) ? sd_error(status) : SD_E_INVALID;
            if (error == SD_E_PROTECTED)
                card_refused = 1;
            return error;
        }
        out_block(SD_DATA, p, n * 128);
        status = sd_settle();
        if (sd_error(status))
            return sd_error(status);
        p += n * 512;
        lba += n;
        count -= n;
    }
    return 0;
}

void slot_query(int slot, struct slot *s)
{
    u32 status = sd_command(SD_QUERY_SLOT | (u32)slot << 3);
    s->base = in32(SD_LBA);
    s->count = in32(SD_COUNT);
    s->read_only = (status & SD_IS_READ_ONLY) != 0;
    s->locked = (status & SD_LOCKED) != 0;
}

int slot_mount(int slot, u32 base, u32 count, int read_only)
{
    return sd_error(sd_request(SD_MOUNT_IMAGE | (u32)slot << 3 | (read_only ? SD_READ_ONLY : 0), base, count));
}

const char *card_error(int code)
{
    switch (code) {
    case 0: return "no error";
    case SD_E_INVALID: return "invalid request";
    case SD_E_PROTECTED: return "the sectors belong to a mounted image";
    case SD_E_LOCKED: return "the drive is locked until the next reboot";
    case SD_E_READ_ONLY: return "the image is read-only";
    case 7: return "the card did not answer";
    default: return "card error";
    }
}

/* ---- FatFs disk layer ---------------------------------------------------- */

DSTATUS disk_status(BYTE pdrv)
{
    return pdrv || !card_ready() ? STA_NOINIT : 0;
}

DSTATUS disk_initialize(BYTE pdrv)
{
    return disk_status(pdrv);
}

DRESULT disk_read(BYTE pdrv, BYTE *buff, LBA_t sector, UINT count)
{
    if (pdrv)
        return RES_PARERR;
    return card_read(sector, count, buff) ? RES_ERROR : RES_OK;
}

DRESULT disk_write(BYTE pdrv, const BYTE *buff, LBA_t sector, UINT count)
{
    int error;
    if (pdrv)
        return RES_PARERR;
    error = card_write(sector, count, buff);
    return error == SD_E_PROTECTED ? RES_WRPRT : error ? RES_ERROR : RES_OK;
}

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buff)
{
    if (pdrv)
        return RES_PARERR;
    switch (cmd) {
    case CTRL_SYNC: return RES_OK;
    case GET_SECTOR_COUNT: *(LBA_t *)buff = card_sectors(); return RES_OK;
    case GET_SECTOR_SIZE: *(WORD *)buff = 512; return RES_OK;
    case GET_BLOCK_SIZE: *(DWORD *)buff = 1; return RES_OK;
    }
    return RES_PARERR;
}

DWORD get_fattime(void)
{
    time_t now = time(NULL);
    struct tm *t = localtime(&now);
    if (!t || t->tm_year < 80)
        return (DWORD)(46 << 25 | 1 << 21 | 1 << 16);
    return (DWORD)(t->tm_year - 80) << 25 | (DWORD)(t->tm_mon + 1) << 21 | (DWORD)t->tm_mday << 16 |
           (DWORD)t->tm_hour << 11 | (DWORD)t->tm_min << 5 | (DWORD)(t->tm_sec / 2);
}

/* ---- The FAT32 volume ------------------------------------------------------ */

const char *fs_open(void)
{
    FRESULT r;
    if (fs_mounted)
        return NULL;
    if (!card_ready())
        return "the SD card is not ready";
    r = f_mount(&card_fs, "", 1);
    if (r != FR_OK)
        return fs_error(r);
    if (card_fs.fs_type != FS_FAT32)
        return "the SD card is not FAT32 (the BIOS reads only FAT32)";
    fs_mounted = 1;
    return NULL;
}

void fs_forget(void)
{
    fs_mounted = 0;
    cfg_forget();
}

const char *fs_error(FRESULT r)
{
    if (r == FR_DISK_ERR && card_refused) {
        card_refused = 0;
        return "the card write was refused: it would have touched a mounted image";
    }
    switch (r) {
    case FR_OK: return "no error";
    case FR_DISK_ERR: return "card read or write failed";
    case FR_NOT_READY: return "the SD card is not ready";
    case FR_NO_FILE: return "file not found";
    case FR_NO_PATH: return "path not found";
    case FR_INVALID_NAME: return "invalid name";
    case FR_DENIED: return "denied (full, or no contiguous space)";
    case FR_EXIST: return "already exists";
    case FR_WRITE_PROTECTED: return "write protected";
    case FR_NO_FILESYSTEM: return "no FAT volume on the SD card";
    case FR_NOT_ENOUGH_CORE: return "out of memory";
    default: return "file system error";
    }
}

const char *file_extent(const char *path, struct extent *e)
{
    static FIL f;
    DWORD map[6];
    FRESULT r = f_open(&f, path, FA_READ);
    if (r != FR_OK)
        return fs_error(r);
    e->bytes = (u32)f_size(&f);
    e->sector = 0;
    e->contiguous = 0;
    if (f.obj.sclust >= 2) {
        e->sector = (u32)(card_fs.database + (LBA_t)card_fs.csize * (f.obj.sclust - 2));
        /* The cluster map: one fragment, (length, start), takes 4 words. */
        map[0] = sizeof(map) / sizeof(map[0]);
        f.cltbl = map;
        r = f_lseek(&f, CREATE_LINKMAP);
        e->contiguous = r == FR_OK && map[0] == 4;
        f.cltbl = NULL;
    }
    f_close(&f);
    if (!e->bytes || !e->sector)
        return "the file is empty";
    return NULL;
}

int extent_mounted(const struct extent *e, int *slot)
{
    /* A fragmented file is in no drive: its first cluster is enough. */
    u32 end = e->sector + (e->contiguous ? (e->bytes + 511) / 512 : card_fs.csize);
    int i;
    for (i = 0; i < SLOT_COUNT; i++) {
        struct slot s;
        slot_query(i, &s);
        if (s.count && e->sector < s.base + s.count && s.base < end) {
            if (slot)
                *slot = i;
            return 1;
        }
    }
    return 0;
}
