#ifndef FP486_PS2_H
#define FP486_PS2_H

#include <stdbool.h>
#include <stdint.h>

enum ps2_device {
    PS2_KEYBOARD,
    PS2_MOUSE,
};

void ps2_init(void);
void ps2_poll(void);
bool ps2_read(enum ps2_device device, uint8_t *byte);
bool ps2_uses_usb(enum ps2_device device);
void ps2_set_inhibit(enum ps2_device device, bool inhibit);

// Starts one host-to-device byte. Poll ps2_tx_status() for transport completion.
// Device replies (including FA, FE, and data) arrive through ps2_read().
int ps2_send(enum ps2_device device, uint8_t byte);
int ps2_tx_status(enum ps2_device device);

#endif
