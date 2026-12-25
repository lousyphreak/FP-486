#ifndef __QMTECH486_H
#define __QMTECH486_H

#include "hw/fp486_ports.h"

#define QMTECH_CONSOLE_BAUD 3000000
#define QMTECH_VBE_FB_BASE 0x0f800000
#define QMTECH_VBE_FB_SIZE 0x00800000
// Reserved DDR3 for synth, firmware and video.
#define QMTECH_DEVICE_MEMORY_BASE 0x0e000000

// The IDE bus master's I/O block (PIIX3 BMIBA).
#define QMTECH_BMIBA 0xc000
// The RTL8029AS (00:03.0): its I/O block and IRQ, through PIIX3 PIRQC.
#define QMTECH_NIC_BASE 0xc100
#define QMTECH_G3D_BASE0 0xe4000000 // behind the ViRGE's 64 MiB
#define QMTECH_VOODOO_BASE 0xe5000000 // the Voodoo's 16 MiB
#define QMTECH_G3D_BASE1 0xe6000000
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
#define QMTECH_PICO_STATUS WLAN_CONTROL
#define QMTECH_PICO_LINK 0x80
#define QMTECH_PICO_RESTART 12000

#define SD_FLOPPY (SLOT_FDD << 3)
#define SD_CDROM (SLOT_CD << 3)

void qmtech_memory_setup(void);
void qmtech_uart_setup(void);
void qmtech_pci_setup(void);
void qmtech_cmos_setup(void);

// Load the SD configuration and set boot priorities before probing drives.
extern int QmtechFloppyType;
int qmtech_floppy_type(unsigned int sectors);
void qmtech_sd_setup(void);
void qmtech_boot_setup(void);
const char *qmtech_drive_description(int slot);
int award_post(void);

#endif
