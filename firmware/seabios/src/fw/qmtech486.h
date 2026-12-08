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

void qmtech_memory_setup(void);
void qmtech_uart_setup(void);
void qmtech_pci_setup(void);

// qmtech_sd_setup mounts HDD.IMG for the IDE drive and FDD.IMG for the
// floppy controller, and sets QmtechFloppyType to the CMOS type of FDD.IMG
// (0 when none is mounted) for floppy_setup.
extern int QmtechFloppyType;
void qmtech_sd_setup(void);

#endif
