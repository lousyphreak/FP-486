#ifndef __QMTECHVGA_H
#define __QMTECHVGA_H

#include "types.h"

struct vgamode_s;
int qmtech_vga_is_mode(struct vgamode_s *mode);
struct vgamode_s *qmtech_vga_find_mode(int mode);
void qmtech_vga_list_modes(u16 seg, u16 *dest, u16 *last);
int qmtech_vga_setup(void);
int qmtech_vga_set_mode(struct vgamode_s *mode, int flags);
int qmtech_vga_get_window(int window);
int qmtech_vga_set_window(int window, int bank);
int qmtech_vga_get_pitch(void);
int qmtech_vga_max_pitch(struct vgamode_s *mode);
int qmtech_vga_set_pitch(struct vgamode_s *mode, int pitch);
int qmtech_vga_get_start(void);
int qmtech_vga_set_start(struct vgamode_s *mode, int start);
int qmtech_vga_save_restore(int cmd, u16 seg, void *data);

#endif
