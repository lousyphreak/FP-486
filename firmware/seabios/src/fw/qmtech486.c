// Platform setup for the QMTECH 486 Wishbone board.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "e820map.h"
#include "hw/pci.h" // pci_config_writel
#include "hw/pci_ids.h" // PCI_VENDOR_ID_INTEL
#include "hw/pci_regs.h" // PCI_BASE_ADDRESS_4
#include "hw/pcidevice.h" // pci_probe_devices
#include "hw/serialio.h"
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
// fronts the primary channel's drive, an RTL8029AS (00:03.0) for the WLAN,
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
        // IDETIM: primary channel decode enabled, as a PIIX BIOS leaves it.
        pci_config_writew(pci->bdf, 0x40, 0x8000);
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
    pirtable_setup();
}
