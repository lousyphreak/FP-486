#include "rtc.h"

#include "hardware/gpio.h"
#include "hardware/i2c.h"
#include "pico/error.h"
#include "pico/time.h"

enum {
    RTC_SDA_PIN = 6,
    RTC_SCL_PIN = 7,
    RX8130_ADDRESS = 0x32,
    RX8130_SECONDS = 0x10,
    RX8130_EXTENSION = 0x1c,
    RX8130_FLAGS = 0x1d,
    RX8130_CONTROL = 0x1e,
    RX8130_BACKUP = 0x1f,
    RX8130_OFFSET = 0x30,
    RX8130_VLF = 1u << 1,
    RX8130_STOP = 1u << 6,
    RX8130_PRIMARY_BACKUP = 1u << 4,
};

void rtc_init(void)
{
    i2c_init(i2c1, 100000);
    // The carrier provides the I2C pull-ups.
    gpio_disable_pulls(RTC_SDA_PIN);
    gpio_disable_pulls(RTC_SCL_PIN);
    gpio_set_function(RTC_SDA_PIN, GPIO_FUNC_I2C);
    gpio_set_function(RTC_SCL_PIN, GPIO_FUNC_I2C);
}

static uint8_t from_bcd(uint8_t value)
{
    return (value >> 4) * 10 + (value & 0x0f);
}

int rtc_read(struct rtc_snapshot *snapshot)
{
    const uint8_t start = RX8130_SECONDS;
    uint8_t registers[RX8130_FLAGS - RX8130_SECONDS + 1];
    const absolute_time_t deadline = make_timeout_time_ms(10);

    // The RX8130CE holds the calendar snapshot for the duration of the read.
    if (i2c_write_blocking_until(i2c1, RX8130_ADDRESS, &start, 1, true, deadline) != 1 ||
        i2c_read_blocking_until(i2c1, RX8130_ADDRESS, registers, sizeof(registers),
                                false, deadline) != (int)sizeof(registers))
        return PICO_ERROR_IO;

    if (registers[RX8130_FLAGS - RX8130_SECONDS] & RX8130_VLF)
        return PICO_ERROR_INVALID_STATE;

    unsigned weekday = registers[3] & 0x7f;
    *snapshot = (struct rtc_snapshot) {
        .year = 2000 + from_bcd(registers[6]),
        .month = from_bcd(registers[5] & 0x1f),
        .day = from_bcd(registers[4] & 0x3f),
        .hour = from_bcd(registers[2] & 0x3f),
        .minute = from_bcd(registers[1] & 0x7f),
        .second = from_bcd(registers[0] & 0x7f),
        .weekday = weekday ? __builtin_ctz(weekday) + 1 : 1,
    };
    return PICO_OK;
}

static uint8_t to_bcd(unsigned value)
{
    return ((value / 10) << 4) | (value % 10);
}

static bool write_register(uint8_t reg, uint8_t value)
{
    const uint8_t bytes[] = {reg, value};
    return i2c_write_timeout_us(i2c1, RX8130_ADDRESS, bytes, sizeof(bytes), false, 10000) ==
           (int)sizeof(bytes);
}

int rtc_set(const struct rtc_snapshot *snapshot)
{
    const uint8_t month_days[] = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
    if (snapshot->year < 2000 || snapshot->year > 2099 || !snapshot->month ||
        snapshot->month > 12 || !snapshot->day || snapshot->hour > 23 ||
        snapshot->minute > 59 || snapshot->second > 59)
        return PICO_ERROR_INVALID_ARG;

    unsigned year = snapshot->year - 2000;
    bool leap = year % 4 == 0;
    unsigned month = snapshot->month - 1;
    if (snapshot->day > month_days[month] + (month == 1 && leap))
        return PICO_ERROR_INVALID_ARG;

    // 2000-01-01 was Saturday. The RX8130CE stores Sunday in bit zero.
    unsigned days = 365 * year + (year + 3) / 4 + snapshot->day - 1;
    for (unsigned i = 0; i < month; ++i)
        days += month_days[i] + (i == 1 && leap);
    unsigned weekday = snapshot->weekday >= 1 && snapshot->weekday <= 7 ?
                       snapshot->weekday - 1u : (days + 6) % 7;
    const uint8_t calendar[] = {
        RX8130_SECONDS, to_bcd(snapshot->second), to_bcd(snapshot->minute),
        to_bcd(snapshot->hour), 1u << weekday, to_bcd(snapshot->day),
        to_bcd(snapshot->month), to_bcd(year),
    };

    // Set the clock-only configuration and enable CR2032 backup with charging off.
    if (!write_register(RX8130_BACKUP, RX8130_PRIMARY_BACKUP) ||
        !write_register(RX8130_EXTENSION, 0) || !write_register(RX8130_OFFSET, 0) ||
        !write_register(RX8130_CONTROL, RX8130_STOP))
        return PICO_ERROR_IO;

    bool written = i2c_write_timeout_us(i2c1, RX8130_ADDRESS, calendar,
                                        sizeof(calendar), false, 10000) == (int)sizeof(calendar);
    bool running = write_register(RX8130_CONTROL, 0);
    return written && running && write_register(RX8130_FLAGS, 0) ? PICO_OK : PICO_ERROR_IO;
}
