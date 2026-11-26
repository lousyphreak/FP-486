#include <stdio.h>

#include "pico/stdio_usb.h"
#include "pico/stdlib.h"

int main(void)
{
    stdio_init_all();

    while (true) {
        while (!stdio_usb_connected())
            sleep_ms(10);

        puts("FP-486 Pico USB echo ready");
        while (stdio_usb_connected()) {
            int ch = getchar_timeout_us(100000);
            if (ch >= 0)
                putchar_raw(ch);
        }
    }
}
