// SPDX-License-Identifier: GPL-2.0-or-later
// The CD-ROM drive's RTL as a drive under test (see cd_rtl.cpp). Host
// accesses are cdrom_drive's: region 0 = 170h (addr 0) / 174h (addr 1),
// 1 = 374h (lane 2 is 376h), 2 = BMIBA+8 / +Ch, 3 = 560h / 564h; one dword
// with byte lanes, as the CPU's bus splits accesses.
#ifndef CD_RTL_H
#define CD_RTL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void     cd_rtl_init(uint64_t seed, uint8_t *memory, uint32_t memory_kib);
void     cd_rtl_card(const uint8_t *card, uint32_t sectors);
void     cd_rtl_mount(void);
void     cd_rtl_reset(void);
uint32_t cd_rtl_io(int region, int addr, unsigned sel, int we, uint32_t wdata);
int      cd_rtl_irq(void);
unsigned cd_rtl_timers(void);
void     cd_rtl_fire(unsigned mask);
void     cd_rtl_settle(void);
uint64_t cd_rtl_clocks(void);
long     cd_rtl_watchdogs(void);
void     cd_rtl_stats(char *out, size_t size);
int      cd_rtl_audio(int16_t *out, int frames);
void     cd_rtl_final(void);

#ifdef __cplusplus
}
#endif

#endif
