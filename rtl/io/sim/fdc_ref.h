// QEMU's floppy controller for fdc_tb.cpp (see fdc_qemu.c).
#ifndef FDC_REF_H
#define FDC_REF_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
void fref_init(void);
void fref_insert(uint8_t *image, uint32_t sectors, int read_only);
void fref_eject(void);
uint8_t fref_read(int reg);
void fref_write(int reg, uint8_t value);
int fref_irq(void);
int fref_dreq(void);
int fref_dma_run(uint8_t *memory, int count);
int fref_timer_pending(void);
void fref_fire_timer(void);
uint8_t fref_msr(void);
uint8_t fref_fifo(int i);
int fref_phase(void);
uint8_t fref_dor(void);
int fref_data_dir(void);
uint32_t fref_data_pos(void);
uint32_t fref_data_len(void);
void fref_position(int drive, uint8_t *head, uint8_t *track, uint8_t *sect);
#ifdef __cplusplus
}
#endif
#endif
