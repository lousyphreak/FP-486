#ifndef FP486_USB_HID_PS2_H
#define FP486_USB_HID_PS2_H

#include <stddef.h>
#include "ps2.h"

// Both sides of this interface run on the USB host task's core.
void usb_hid_ps2_poll(void);
int usb_hid_ps2_command(enum ps2_device device, uint8_t byte);
void ps2_select_usb(enum ps2_device device, bool active);
bool ps2_queue_usb(enum ps2_device device, const uint8_t *bytes, size_t count);
uint8_t ps2_last_byte(enum ps2_device device);

#endif
