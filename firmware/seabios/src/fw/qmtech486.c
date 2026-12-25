// Platform setup for the QMTECH 486 Wishbone board.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "biosvar.h" // GET_BDA
#include "block.h" // getDrive
#include "e820map.h"
#include "dev-piix.h" // PIIX_PORT_ELCR1
#include "hw/pci.h" // pci_config_writel
#include "hw/pci_ids.h" // PCI_VENDOR_ID_INTEL
#include "hw/pci_regs.h" // PCI_BASE_ADDRESS_4
#include "hw/pcidevice.h" // pci_probe_devices
#include "hw/rtc.h" // rtc_write
#include "hw/serialio.h"
#include "malloc.h" // LegacyRamSize
#include "qmtech486.h"
#include "util.h" // pirtable_setup
#include "x86.h"

void
qmtech_memory_setup(void)
{
    e820_add(0, 0xa0000, E820_RAM);
    // The legacy video and option ROM area is excluded from conventional RAM.
    e820_add(0x100000, QMTECH_DEVICE_MEMORY_BASE - 0x100000, E820_RAM);
    e820_add(QMTECH_DEVICE_MEMORY_BASE, 0x10000000 - QMTECH_DEVICE_MEMORY_BASE,
             E820_RESERVED);
    e820_add(0xffff0000, 0x10000, E820_RESERVED);
}

void
qmtech_uart_setup(void)
{
    outb(0x80, PORT_SERIAL1 + SEROFF_LCR);
    outb(1, PORT_SERIAL1 + SEROFF_DLL);
    outb(0, PORT_SERIAL1 + SEROFF_DLH);
    outb(0x03, PORT_SERIAL1 + SEROFF_LCR);
    outb(0, PORT_SERIAL1 + SEROFF_IER);
    outb(QMTECH_CONSOLE_BAUD / 1000000, 0x520);
}

// The board presents an i440FX and a PIIX3 whose IDE function (00:01.1)
// fronts the primary channel's drives, an RTL8029AS (00:03.0) for the WLAN,
// and, in a bitstream with it, an S3 ViRGE/DX (00:02.0) as the display. The
// legacy ports are always decoded; the bus master's block, the NIC's and the
// ViRGE's windows need places, the NIC its IRQ through PIRQC and the ViRGE
// its IRQ through PIRQB. The ViRGE answers its VGA ports and aperture only
// once its command register enables them, before its BIOS runs.
void
qmtech_pci_setup(void)
{
    pci_probe_devices();
    struct pci_device *pci;
    int virge = 0;
    foreachpci(pci) {
        if (pci->vendor == PCI_VENDOR_ID_S3) {
            pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_0, QMTECH_VIRGE_BASE);
            pci_config_writeb(pci->bdf, PCI_INTERRUPT_LINE, QMTECH_VIRGE_IRQ);
            pci_config_writew(pci->bdf, PCI_COMMAND, PCI_COMMAND_IO | PCI_COMMAND_MEMORY);
            virge = 1;
            continue;
        }
        if (pci->vendor == 0x10ee && pci->device == 0x4733) { // the G3D core
            pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_0, QMTECH_G3D_BASE0);
            pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_1, QMTECH_G3D_BASE1);
            pci_config_writew(pci->bdf, PCI_COMMAND, PCI_COMMAND_MEMORY);
            continue;
        }
        if (pci->vendor == 0x121a && pci->device == 0x0001) { // the Voodoo
            pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_0, QMTECH_VOODOO_BASE);
            pci_config_writew(pci->bdf, PCI_COMMAND, PCI_COMMAND_MEMORY);
            continue;
        }
        if (pci->vendor == PCI_VENDOR_ID_REALTEK) {
            pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_0
                              , QMTECH_NIC_BASE | PCI_BASE_ADDRESS_SPACE_IO);
            pci_config_writeb(pci->bdf, PCI_INTERRUPT_LINE, QMTECH_NIC_IRQ);
            pci_config_writew(pci->bdf, PCI_COMMAND, PCI_COMMAND_IO);
            continue;
        }
        if (pci->vendor == PCI_VENDOR_ID_INTEL
            && pci->device == PCI_DEVICE_ID_INTEL_82371SB_0)
            pci_config_writeb(pci->bdf, QMTECH_PIIX_PIRQC, QMTECH_NIC_IRQ);
        if (pci->vendor != PCI_VENDOR_ID_INTEL
            || pci->device != PCI_DEVICE_ID_INTEL_82371SB_1)
            continue;
        // IDETIM: primary and secondary channel decode enabled, as a PIIX BIOS leaves them.
        pci_config_writew(pci->bdf, 0x40, 0x8000);
        pci_config_writew(pci->bdf, 0x42, 0x8000);
        pci_config_writel(pci->bdf, PCI_BASE_ADDRESS_4
                          , QMTECH_BMIBA | PCI_BASE_ADDRESS_SPACE_IO);
        pci_config_writew(pci->bdf, PCI_COMMAND
                          , PCI_COMMAND_IO | PCI_COMMAND_MASTER);
    }
    if (virge) {
        foreachpci(pci) {
            if (pci->vendor == PCI_VENDOR_ID_INTEL
                && pci->device == PCI_DEVICE_ID_INTEL_82371SB_0)
                pci_config_writeb(pci->bdf, QMTECH_PIIX_PIRQB, QMTECH_VIRGE_IRQ);
        }
    }
    u8 elcr[2] = { 0, 0 };
    elcr[QMTECH_NIC_IRQ >> 3] |= 1 << (QMTECH_NIC_IRQ & 7);
    if (virge)
        elcr[QMTECH_VIRGE_IRQ >> 3] |= 1 << (QMTECH_VIRGE_IRQ & 7);
    outb(elcr[0], PIIX_PORT_ELCR1);
    outb(elcr[1], PIIX_PORT_ELCR2);
    pirtable_setup();
}

// The CMOS setup bytes as an AT BIOS leaves them. Windows 95's Setup takes
// the memory size from 17h and 18h alone, and refuses to install where they
// are zero; its IDE driver leaves a drive C that has no type in 12h to the
// BIOS. Types 15 and up take a second byte, and 47 the geometry after it.
void
qmtech_cmos_setup(void)
{
    u32 ext = LegacyRamSize / 1024 - 1024, high = ext - 15 * 1024;
    if (ext > 0xffff)
        ext = 0xffff;
    u8 i;
    rtc_write(CMOS_FLOPPY_DRIVE_TYPE, 5 << 4);
    rtc_write(CMOS_EQUIPMENT_INFO, GET_BDA(equipment_list_flags));
    rtc_write(CMOS_MEM_BASE_LOW, BUILD_LOWRAM_END / 1024 & 0xff);
    rtc_write(CMOS_MEM_BASE_HIGH, (BUILD_LOWRAM_END / 1024) >> 8);
    rtc_write(CMOS_MEM_EXTMEM_SETUP_LOW, ext);
    rtc_write(CMOS_MEM_EXTMEM_SETUP_HIGH, ext >> 8);
    u8 types = 0;
    for (int n = 0; n < 2; n++) {
        struct drive_s *hd = getDrive(EXTTYPE_HD, n);
        if (!hd)
            break;
        int slave = hd->cntl_id & 1;
        types |= slave ? 0x0f : 0xf0;
        u8 base = slave ? CMOS_DISK_DRIVE2_CYL : CMOS_DISK_DRIVE1_CYL;
        u16 cyl = hd->pchs.cylinder;
        u8 params[] = { cyl, cyl >> 8, hd->pchs.head, 0xff, 0xff
                        , 0xc0 | ((hd->pchs.head > 8) << 3)
                        , cyl, cyl >> 8, hd->pchs.sector };
        for (i = 0; i < sizeof(params); i++)
            rtc_write(base + i, params[i]);
    }
    rtc_write(CMOS_DISK_DATA, types);
    rtc_write(CMOS_DISK_DRIVE1_TYPE, types & 0xf0 ? 47 : 0);
    rtc_write(CMOS_DISK_DRIVE2_TYPE, types & 0x0f ? 47 : 0);
    u16 sum = 0;
    for (i = CMOS_FLOPPY_DRIVE_TYPE; i < CMOS_CHECKSUM_HIGH; i++)
        sum += rtc_read(i);
    rtc_write(CMOS_CHECKSUM_HIGH, sum >> 8);
    rtc_write(CMOS_CHECKSUM_LOW, sum);
    rtc_write(CMOS_MEM_EXTMEM_LOW, ext);
    rtc_write(CMOS_MEM_EXTMEM_HIGH, ext >> 8);
    rtc_write(CMOS_MEM_EXTMEM2_LOW, high / 64);
    rtc_write(CMOS_MEM_EXTMEM2_HIGH, (high / 64) >> 8);
}
