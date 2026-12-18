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

#include "../../seabios/src/hw/fp486_ports.h"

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
