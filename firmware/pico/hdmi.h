#ifndef FP486_HDMI_H
#define FP486_HDMI_H

#include <stdbool.h>
#include <stdint.h>

enum { HDMI_EDID_BLOCK_SIZE = 128 };

void hdmi_init(void);
bool hdmi_connected(void);
int hdmi_read_edid(uint8_t block, uint8_t data[HDMI_EDID_BLOCK_SIZE]);

#endif
