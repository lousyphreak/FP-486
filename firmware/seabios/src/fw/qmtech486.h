#ifndef __QMTECH486_H
#define __QMTECH486_H

#define QMTECH_CONSOLE_BAUD 3000000
#define QMTECH_VBE_FB_BASE 0x0f800000
#define QMTECH_VBE_FB_SIZE 0x00800000
#define QMTECH_VGA_RESERVE_BASE (QMTECH_VBE_FB_BASE - 0x40000)

void qmtech_memory_setup(void);
void qmtech_uart_setup(void);

struct disk_op_s;
void qmtech_sd_setup(void);
int qmtech_sd_process_op(struct disk_op_s *op);

#endif
