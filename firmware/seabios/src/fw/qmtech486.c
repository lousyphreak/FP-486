// Platform setup for the QMTECH 486 Wishbone board.
// SPDX-License-Identifier: LGPL-3.0-or-later

#include "e820map.h"
#include "hw/serialio.h"
#include "qmtech486.h"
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
