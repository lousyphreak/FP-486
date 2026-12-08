/* The 86Box IDE reference as ide_tb.cpp sees it (see ide_86box.c). */
#ifndef IDE_REF_H
#define IDE_REF_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Sparse disk images; unwritten sectors hold a pattern of their number. */
typedef struct ref_image ref_image_t;
ref_image_t *image_new(uint32_t sectors);
void         image_free(ref_image_t *img);
uint32_t     image_sectors(const ref_image_t *img);
void         image_read(const ref_image_t *img, uint32_t sector, uint8_t *buffer);
void         image_write(ref_image_t *img, uint32_t sector, const uint8_t *buffer);
/* The first sector that differs, or -1. */
int64_t      image_difference(const ref_image_t *a, const ref_image_t *b);

/* Reinitialise 86Box on this image (NULL or under 1008 sectors: no drive). */
void ref_init(ref_image_t *img);

uint8_t  ref_inb(uint16_t port);
uint16_t ref_inw(uint16_t port);
uint32_t ref_inl(uint16_t port);
void     ref_outb(uint16_t port, uint8_t val);
void     ref_outw(uint16_t port, uint16_t val);
void     ref_outl(uint16_t port, uint32_t val);

/* Command callbacks and the reset timer, fired by hand. */
int  ref_device_pending(void);
int  ref_board_pending(void);
void ref_fire_device(void);
void ref_fire_board(void);

/* The bus master: memory of the given size in KiB that it reads and writes,
 * and its registers (0-7 primary channel, 8-15 secondary). */
void    ref_memory(uint8_t *mem, uint32_t kib);
uint8_t ref_bm_inb(int port);
void    ref_bm_outb(int port, uint8_t val);
int     ref_bm_active(void);

int ref_irq(void);
int ref_status(void);
int ref_command(void);
int ref_error(void);
int ref_pos(void);
int ref_selected(void);

#ifdef __cplusplus
}
#endif

#endif
