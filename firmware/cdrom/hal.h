/* The CD-ROM drive's hardware as the firmware sees it (rtl/storage/
 * cdrom_drive.sv): registers, the 64 KiB data buffer the host reads and the
 * 32 KiB sector cache card reads land in.
 *
 * Built with CD_NATIVE, the same firmware runs on a host against a C model
 * of this hardware (rtl/storage/sim/cd_native.c), which supplies these.
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef CD_HAL_H
#define CD_HAL_H

#include <stdint.h>

#define R_HOST_REQ   0x00 /* R: [31] pending, [30] write, [29:28] region, [27] addr, [19:16] lanes */
#define R_HOST_WDATA 0x04 /* R: write data */
#define R_HOST_REPLY 0x08 /* W: read data; ends the access */
#define R_PIO_CTRL   0x0c /* RW: [0] serve PIO reads in hardware */
#define R_PIO_POS    0x10 /* RW: tf->pos */
#define R_PIO_RPOS   0x14 /* RW: request_pos */
#define R_PIO_MAX    0x18 /* RW: max_transfer_len */
#define R_PIO_LEN    0x1c /* RW: packet_len */
#define R_IRQ        0x20 /* RW: [0] IRQ line */
#define R_USEC       0x24 /* R: microseconds */
#define R_BENCH      0x28 /* R: [1:0] fire; W: [1:0] armed, [2] busy */
#define R_MOUNT      0x2c /* R: [0] mounted; W: 1 clears */
#define R_IMAGE      0x30 /* R: slot 2 sectors */
#define R_SD_LBA     0x38 /* W: first card sector */
#define R_SD_CMD     0x3c /* W: [5:0] count, [28:16] cache dword; R: [0] busy, [15:8] error */
#define R_DMA_MEM    0x40
#define R_DMA_BUF    0x44
#define R_DMA_LEN    0x48
#define R_DMA_OP     0x4c /* W: [0] memory to buffer, [1] read one line; R: [0] busy, [1] master enable */
#define R_DMA_LINE   0x50 /* R: 50h-5Ch */

#ifdef CD_NATIVE
uint32_t hal_reg_read(uint32_t off);
void     hal_reg_write(uint32_t off, uint32_t val);
extern uint8_t hal_buf[65536];
extern uint8_t hal_cache[32768];
#define RD(o)    hal_reg_read(o)
#define WR(o, v) hal_reg_write((o), (v))
#define BUF      hal_buf
#define CACHE    hal_cache
#define BUF32(i) (*(uint32_t *) &hal_buf[(i)])
#define CACHE32(i) (*(const uint32_t *) &hal_cache[(i)])
/* Audio samples for the test bench's pull (see fw_audio_pull). */
#define HAL_AUDIO_SAMPLES 1
#else
#define RD(o)    (*(volatile uint32_t *) (0x30000000u + (o)))
#define WR(o, v) (*(volatile uint32_t *) (0x30000000u + (o)) = (v))
#define BUF      ((volatile uint8_t *) 0x10000000u)
#define CACHE    ((const volatile uint8_t *) 0x20000000u)
#define BUF32(i) (*(volatile uint32_t *) (0x10000000u + (i)))
#define CACHE32(i) (*(const volatile uint32_t *) (0x20000000u + (i)))
/* No audio output yet: the play position advances, no samples are made.
   An output would set this and take them in hal_audio_push(). */
#define HAL_AUDIO_SAMPLES 0
#endif

#endif
