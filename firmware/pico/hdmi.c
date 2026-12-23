#include "hdmi.h"

#include "hardware/gpio.h"
#include "pico/error.h"
#include "pico/time.h"

enum {
    DDC_SDA = 16,
    DDC_SCL = 17,
    HPD = 28,
    EDID_ADDRESS = 0x50,
    SEGMENT_ADDRESS = 0x30,
    DDC_HALF_US = 5,
    DDC_HOLD_US = 1,
};

void hdmi_init(void)
{
    gpio_init(DDC_SDA);
    gpio_init(DDC_SCL);
    // The HDMI companion chip supplies the DDC pull-ups.
    gpio_disable_pulls(DDC_SDA);
    gpio_disable_pulls(DDC_SCL);
    gpio_init(HPD);
}

bool hdmi_connected(void)
{
    return gpio_get(HPD);
}

static bool clock_high(absolute_time_t deadline)
{
    gpio_set_dir(DDC_SCL, GPIO_IN);
    while (!gpio_get(DDC_SCL)) {
        if (time_reached(deadline))
            return false;
    }
    busy_wait_us_32(DDC_HALF_US);
    return true;
}

// Hold SDA past the falling clock edge: some sinks (MS2130 grabbers) take an
// SDA change right at the edge for a START or STOP and never acknowledge.
static void clock_low(void)
{
    gpio_set_dir(DDC_SCL, GPIO_OUT);
    busy_wait_us_32(DDC_HOLD_US);
}

static bool start(absolute_time_t deadline)
{
    gpio_set_dir(DDC_SDA, GPIO_IN);
    busy_wait_us_32(DDC_HALF_US);
    if (!clock_high(deadline))
        return false;
    gpio_set_dir(DDC_SDA, GPIO_OUT);
    busy_wait_us_32(DDC_HALF_US);
    clock_low();
    return true;
}

static int bit_transfer(bool release_data, absolute_time_t deadline)
{
    gpio_set_dir(DDC_SDA, !release_data);
    busy_wait_us_32(DDC_HALF_US);
    if (!clock_high(deadline))
        return PICO_ERROR_TIMEOUT;
    int bit = gpio_get(DDC_SDA);
    clock_low();
    return bit;
}

static bool write_byte(uint8_t byte, absolute_time_t deadline)
{
    for (unsigned bit = 0x80; bit; bit >>= 1)
        if (bit_transfer((byte & bit) != 0, deadline) < 0)
            return false;
    return bit_transfer(true, deadline) == 0;
}

static bool read_byte(uint8_t *byte, bool last, absolute_time_t deadline)
{
    uint8_t value = 0;
    for (unsigned i = 0; i < 8; ++i) {
        int bit = bit_transfer(true, deadline);
        if (bit < 0)
            return false;
        value = (value << 1) | bit;
    }
    *byte = value;
    return bit_transfer(last, deadline) >= 0;
}

int hdmi_read_edid(uint8_t block, uint8_t data[HDMI_EDID_BLOCK_SIZE])
{
    if (!hdmi_connected())
        return PICO_ERROR_NO_DATA;

    // E-DDC selects a segment and an offset in one transaction across two
    // I2C addresses. Drive the open-drain sequence with repeated STARTs.
    const absolute_time_t deadline = make_timeout_time_ms(50);
    uint8_t segment = block / 2;
    bool ok = !segment || (start(deadline) && write_byte(SEGMENT_ADDRESS << 1, deadline) &&
                            write_byte(segment, deadline));
    ok = ok && start(deadline) && write_byte(EDID_ADDRESS << 1, deadline) &&
         write_byte((block & 1u) * HDMI_EDID_BLOCK_SIZE, deadline) &&
         start(deadline) && write_byte((EDID_ADDRESS << 1) | 1, deadline);

    for (unsigned i = 0; ok && i < HDMI_EDID_BLOCK_SIZE; ++i)
        ok = read_byte(&data[i], i == HDMI_EDID_BLOCK_SIZE - 1, deadline);

    // STOP, releasing both lines even after a missing acknowledgement.
    clock_low();
    gpio_set_dir(DDC_SDA, GPIO_OUT);
    busy_wait_us_32(DDC_HALF_US);
    bool released = clock_high(deadline);
    gpio_set_dir(DDC_SDA, GPIO_IN);
    busy_wait_us_32(DDC_HALF_US);
    return ok && released ? PICO_OK : PICO_ERROR_IO;
}
