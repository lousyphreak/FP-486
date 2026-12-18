/* FP-486 board ports and port I/O, for FP486.EXE (32-bit, DOS/32A) and the
 * Windows and OS/2 programs built on the same sources. OS/2 uses an IOPL DLL.
 * Windows 95 and 98 let programs reach ports no driver claims. FP486_HOST
 * replaces the ports with a model of them. */
#ifndef FP486_HW_H
#define FP486_HW_H

#if defined(FP486_HOST) || defined(FP486_SIM)
#include "test/host.h"
#elif !defined(FP486_PM)
#include <conio.h>
#endif

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;

enum {
    /* SD card engine (rtl/storage/sd_disk.sv) */
    SD_CONTROL = 0x500, SD_LBA = 0x504, SD_COUNT = 0x508, SD_DATA = 0x50c,
    SD_LAST = 0x510, SD_CLOCK = 0x514, SD_BOOT = 0x518,
    /* Sound Blaster configuration and mixer (rtl/io/sb_mixer.sv) */
    SB_CONFIG = 0x52c, MIXER_INDEX = 0x224, MIXER_DATA = 0x225,
    DSP_RESET = 0x226, DSP_READ = 0x22a, DSP_STATUS = 0x22e,
    /* Display refresh (rtl/video/video_virge.sv, vga_display.sv) */
    VIDEO_TIMING = 0x528,
    /* Roland synth host (rtl/audio/synth_host.sv) */
    SYNTH_ID = 0x530, SYNTH_CONTROL = 0x534, SYNTH_ADDRESS = 0x538, SYNTH_DATA = 0x53c,
    /* Pico link status (docs/pico-link.md) */
    PICO_STATUS = 0x558,
    /* WLAN control channel (docs/pico-link.md) */
    WLAN_DATA = 0x55d, WLAN_CONTROL = 0x55e,
    /* CD-ROM drive configuration (rtl/storage/cdrom_drive.sv) */
    CD_CONFIG = 0x560, CD_DATA = 0x564,
    /* Keyboard controller, for a reboot */
    KBC_COMMAND = 0x64
};

/* SD engine commands, status bits and errors. */
enum {
    SD_READ_CARD = 1, SD_READ_IMAGE = 2, SD_MOUNT_IMAGE = 3, SD_WRITE_IMAGE = 4,
    SD_WRITE_CARD = 5, SD_QUERY_SLOT = 6, SD_LOCK_SLOT = 7, SD_READ_ONLY = 0x20,
    SD_READY = 0x01, SD_BUSY = 0x02, SD_READ_DATA = 0x04, SD_WRITE_DATA = 0x08,
    SD_MOUNTED = 0x10, SD_IS_READ_ONLY = 0x20, SD_LOCKED = 0x40,
    SD_E_INVALID = 8, SD_E_PROTECTED = 9, SD_E_LOCKED = 10, SD_E_READ_ONLY = 11,
    SD_MAX_SECTORS = 32
};
enum { SLOT_HDD = 0, SLOT_FDD = 1, SLOT_CD = 2 };
/* The boot word (518h) and FP486.CFG's BOOT=, as SeaBIOS reads them. */
enum { BOOT_DEFAULT = 0, BOOT_HDD = 1, BOOT_FDD = 2, BOOT_CD = 3 };

/* CD-ROM drive configuration commands. */
#define CD_MAGIC 0x31304443UL
enum { CD_BEGIN = 1, CD_TRACK = 2, CD_INSERT = 3, CD_SUB = 4 };

/* The BIOS timer, 18.2 ticks a second, and what to do while polling. */
#ifdef FP486_PM
#include "ports.h"
#elif defined(FP486_WIN)
u32 win_ticks(void);
void win_pause(void);
#define BIOS_TICKS win_ticks()
#define poll_pause() win_pause()
#else
#ifndef FP486_HOST
#define BIOS_TICKS (*(volatile u32 *)0x46c)
#endif
#define poll_pause() ((void)0)
#endif

#if !defined(FP486_HOST) && !defined(FP486_SIM) && !defined(FP486_PM)
#define in32(port) ((u32)inpd(port))
#define out32(port, value) outpd((port), (u32)(value))

/* count dwords between the port and memory. */
void in_block(u16 port, void *buffer, u32 count);
#pragma aux in_block = "rep insd" parm [dx] [edi] [ecx] modify exact [edi ecx];
void out_block(u16 port, const void *buffer, u32 count);
#pragma aux out_block = "rep outsd" parm [dx] [esi] [ecx] modify exact [esi ecx];
#endif
void wait_ticks(u32 n);

#endif
