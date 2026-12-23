// FP-486 ports shared by SeaBIOS and the guest tools.
#ifndef FP486_PORTS_H
#define FP486_PORTS_H

enum {
    /* SD card engine (rtl/storage/sd_disk.sv) */
    SD_CONTROL = 0x500, SD_LBA = 0x504, SD_COUNT = 0x508, SD_DATA = 0x50c,
    SD_LAST = 0x510, SD_CLOCK = 0x514, SD_BOOT = 0x518,
    /* Sound Blaster configuration and mixer (rtl/io/sb_mixer.sv) */
    SB_CONFIG = 0x52c, MIXER_INDEX = 0x224, MIXER_DATA = 0x225,
    DSP_RESET = 0x226, DSP_READ = 0x22a, DSP_STATUS = 0x22e,
    /* Display refresh (rtl/video/video_virge.sv, vga_display.sv) */
    VIDEO_TIMING = 0x528,
    /* HDMI video mode (rtl/video/video_output.sv) */
    HDMI_MODE = 0x554,
    /* Roland synth host (rtl/audio/synth_host.sv) */
    SYNTH_ID = 0x530, SYNTH_CONTROL = 0x534, SYNTH_ADDRESS = 0x538, SYNTH_DATA = 0x53c,
    /* Pico link status (docs/pico-link.md) */
    PICO_STATUS = 0x558, PICO_EDID = 0x55c,
    /* WLAN control channel (docs/pico-link.md) */
    WLAN_DATA = 0x55d, WLAN_CONTROL = 0x55e,
    /* CD-ROM drive configuration (rtl/storage/cdrom_drive.sv) */
    CD_CONFIG = 0x560, CD_DATA = 0x564,
    /* VGA redraw pacing and capture (rtl/video/vga_pacer.sv) */
    PACE_CONFIG = 0x570, PACE_CAPTURE = 0x574, PACE_DATA = 0x578,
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
enum { SLOT_HDD = 0, SLOT_FDD = 1, SLOT_CD = 2, SLOT_HDD2 = 3, SLOT_COUNT };
/* The boot word (518h) and FP486.CFG's BOOT=, as SeaBIOS reads them. */
enum { BOOT_DEFAULT = 0, BOOT_HDD = 1, BOOT_FDD = 2, BOOT_CD = 3 };

/* CD-ROM drive configuration commands. */
#define CD_MAGIC 0x31304443UL
enum { CD_BEGIN = 1, CD_TRACK = 2, CD_INSERT = 3, CD_SUB = 4 };

#endif
