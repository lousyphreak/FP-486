#ifndef FP486_SERIAL_H
#define FP486_SERIAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct serial_status {
    uint32_t baud;
    uint32_t rx_bytes;
    bool connected;
    bool loopback;
};

// Port numbers are zero-based. CDC instance zero belongs to the console.
// The BIOS console follows the guest ports.
#define SERIAL_BIOS_CONSOLE FP486_SERIAL_PORTS

size_t serial_read(unsigned port, uint8_t *bytes, size_t length);
size_t serial_write(unsigned port, const uint8_t *bytes, size_t length);
size_t serial_link_credit(unsigned port, size_t limit);
size_t serial_link_read(unsigned port, uint8_t *bytes, size_t length);
void serial_get_status(unsigned port, struct serial_status *status);
void serial_set_loopback(unsigned port, bool enabled);
void serial_poll(void);

#endif
