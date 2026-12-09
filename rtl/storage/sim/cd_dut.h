// SPDX-License-Identifier: GPL-2.0-or-later
// A CD-ROM drive under test for the differential test (cd_gen.c), in the
// shape of cd_rtl.h: the RTL (cd_rtl.cpp) or the firmware built for the
// host against a C model of the drive's hardware (cd_native.c).
//
// Host accesses are cdrom_drive's: region 0 = 170h (addr 0) / 174h (addr 1),
// 1 = 374h (lane 2 is 376h), 2 = BMIBA+8 / +Ch, 3 = 560h / 564h; one dword
// with byte lanes. After an access the drive may still be working (the
// firmware replies first); settle waits until it is idle.
#ifndef CD_DUT_H
#define CD_DUT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *name;
    void     (*init)(uint64_t seed, uint8_t *memory, uint32_t memory_kib);
    void     (*card)(const uint8_t *card, uint32_t sectors);
    void     (*mount)(void);
    void     (*reset)(void);
    uint32_t (*io)(int region, int addr, unsigned sel, int we, uint32_t wdata);
    int      (*irq)(void);
    unsigned (*timers)(void);       // [0] device timer, [1] board timer armed
    void     (*fire)(unsigned mask);
    void     (*settle)(void);
    void     (*stats)(char *out, size_t size);
    // Optional (NULL when the drive cannot): the armed timer's period in
    // nanoseconds, and CD audio pulled as ref_cd_audio pulls it.
    uint64_t (*delay)(int timer);
    int      (*audio)(int16_t *out, int frames);
} cd_dut_t;

extern const cd_dut_t cd_native_dut;
extern const cd_dut_t cd_rtl_dut;

#ifdef __cplusplus
}
#endif

#endif
