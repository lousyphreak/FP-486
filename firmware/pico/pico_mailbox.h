#ifndef FP486_PICO_MAILBOX_H
#define FP486_PICO_MAILBOX_H

#include <stddef.h>
#include <stdint.h>

enum {
    MAILBOX_BYTES = 256,
    MB_FLAGS = 4,
    MB_UART_COUNT = 5,
    MB_UART_CREDIT = 6,
    MB_KBD_TOKEN = 7,
    MB_KBD_BYTE = 8,
    MB_AUX_TOKEN = 9,
    MB_AUX_BYTE = 10,
    MB_RTC_TOKEN = 11,
    MB_RTC = 12,
    MB_EDID_TOKEN = 20,
    MB_EDID_BLOCK = 21,
    MB_RESET_TOKEN = 22,
    MB_UART = 24,
    MB_UART_BYTES = 64,
    MB_EDID = 88,
    MB_CONSOLE_COUNT = 216,
    MB_CONSOLE_CREDIT = 217,
    MB_CONSOLE = 220,
    MB_CONSOLE_BYTES = 32,
};

void pico_mailbox_reset(void);
void pico_mailbox_rtc_changed(void);
// Answers a request of request_bytes; returns the reply's length.
size_t pico_mailbox_reply(const uint8_t *request, size_t request_bytes, uint8_t *reply);

#endif
