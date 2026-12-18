#ifndef __QMTECH486_H
#define __QMTECH486_H

#define QMTECH_CONSOLE_BAUD 3000000
#define QMTECH_VBE_FB_BASE 0x0f800000
#define QMTECH_VBE_FB_SIZE 0x00800000
// The top 32 MiB of DDR3 holds the SC-55 ROM window and video memory. The
// CPU's RAM decode ends here.
#define QMTECH_DEVICE_MEMORY_BASE 0x0e000000

// The IDE bus master's I/O block (PIIX3 BMIBA).
#define QMTECH_BMIBA 0xc000
// The RTL8029AS (00:03.0): its I/O block and IRQ, through PIIX3 PIRQC.
#define QMTECH_NIC_BASE 0xc100
#define QMTECH_NIC_IRQ 11
#define QMTECH_PIIX_PIRQC 0x62
// The S3 ViRGE/DX (00:02.0) when the bitstream has it: BAR0's 64 MiB window
// (linear frame buffer, MMIO at +16 MiB), above all memory, and its IRQ,
// through PIIX3 PIRQB.
#define QMTECH_VIRGE_BASE 0xe0000000
#define QMTECH_VIRGE_IRQ 10
#define QMTECH_PIIX_PIRQB 0x61

// The Pico link's status (docs/pico-link.md), and how long in ms the Pico
// may take to come back from a hang.
#define QMTECH_PICO_STATUS 0x55e
#define QMTECH_PICO_LINK 0x80
#define QMTECH_PICO_RESTART 12000

// SD registers shared by POST and INT 13h floppy queries.
enum {
    SD_CONTROL = 0x500, SD_COUNT = 0x508,
    SD_QUERY_SLOT = 6, SD_FLOPPY = 8,
    SD_READY = 1, SD_BUSY = 2, SD_READ_DATA = 4, SD_WRITE_DATA = 8,
};

void qmtech_memory_setup(void);
void qmtech_uart_setup(void);
void qmtech_pci_setup(void);
void qmtech_cmos_setup(void);

// qmtech_sd_setup mounts the images FP486.CFG on the SD card names (HDD.IMG,
// FDD.IMG and CD.CUE or CD.ISO without one) for the IDE drive, the floppy
// controller and the CD-ROM drive. It sets QmtechFloppyType to the media type
// of the floppy image (0 when none is mounted) for floppy_setup, and
// QmtechBootFirst to the device FP486.CFG's BOOT= or the one-shot boot word
// (SD engine register 518h) puts first: 0 or QMTECH_BOOT_HDD the hard disk.
// It also passes FP486.CFG's WLAN_SSID and WLAN_KEY to the Pico, which joins
// that network for the NIC.
enum { QMTECH_BOOT_HDD = 1, QMTECH_BOOT_FDD = 2, QMTECH_BOOT_CD = 3 };
extern int QmtechFloppyType, QmtechBootFirst;
int qmtech_floppy_type(unsigned int sectors);
void qmtech_sd_setup(void);

#endif
