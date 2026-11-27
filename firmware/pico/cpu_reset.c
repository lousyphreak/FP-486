#include "cpu_reset.h"

#include "hardware/gpio.h"
#include "pico/time.h"

enum { SRESET_PIN = 8, SRESET_PULSE_US = 1000 };

void cpu_reset_init(void)
{
    gpio_init(SRESET_PIN);
    gpio_disable_pulls(SRESET_PIN);
}

void cpu_reset_pulse(void)
{
    gpio_put(SRESET_PIN, true);
    gpio_set_dir(SRESET_PIN, GPIO_OUT);
    sleep_us(SRESET_PULSE_US);
    gpio_put(SRESET_PIN, false);
    gpio_set_dir(SRESET_PIN, GPIO_IN);
}
