// 86Box's Voodoo as a plain library, without threads: every write has taken
// effect when the call returns, and a swap at the retrace has happened.
#ifndef BOX86_H
#define BOX86_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Megabytes of frame buffer (2, 4) and of texture memory per unit (2, 4), texture units (1, 2)
void box_open(int frame, int texture, int units);
// Addresses are bytes within the card's 16 MiB
void box_write32(uint32_t address, uint32_t data);
void box_write16(uint32_t address, uint16_t data);
uint32_t box_read32(uint32_t address);
uint16_t box_read16(uint32_t address);
// PCI configuration, register 40h
void box_config(uint32_t data);
uint32_t box_config_read(uint32_t address);
// Until the next vertical retrace begins
void box_retrace(void);
// A buffer in 16-bit words, 0 front, 1 back, 2 depth, as the commands so far leave them. Returns the pixels, sets the size.
const uint16_t *box_buffer(int which, uint32_t *width, uint32_t *height);
// The picture on the screen, after the gamma table: 00rrggbb, 2100 to a line
const uint32_t *box_screen(uint32_t *width, uint32_t *height);
#ifdef __cplusplus
}
#endif
#endif
