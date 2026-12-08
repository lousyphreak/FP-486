#include "serial.h"

#include "hardware/sync.h"
#include "tusb.h"

static uint8_t loopback_mask;

size_t serial_link_credit(unsigned port, size_t limit)
{
    uint32_t irq = save_and_disable_interrupts();
    size_t space = tud_cdc_n_connected(port + 1) && !(loopback_mask & (1u << port)) ?
                   tud_cdc_n_write_available(port + 1) : limit;
    restore_interrupts(irq);
    return space < limit ? space : limit;
}

size_t serial_link_read(unsigned port, uint8_t *bytes, size_t length)
{
    return loopback_mask & (1u << port) ? 0 : serial_read(port, bytes, length);
}

size_t serial_read(unsigned port, uint8_t *bytes, size_t length)
{
    uint32_t irq = save_and_disable_interrupts();
    size_t count = tud_cdc_n_read(port + 1, bytes, length);
    restore_interrupts(irq);
    return count;
}

size_t serial_write(unsigned port, const uint8_t *bytes, size_t length)
{
    uint32_t irq = save_and_disable_interrupts();
    size_t count = 0;
    if (tud_cdc_n_connected(port + 1) && !(loopback_mask & (1u << port))) {
        size_t space = tud_cdc_n_write_available(port + 1);
        count = tud_cdc_n_write(port + 1, bytes, length < space ? length : space);
        tud_cdc_n_write_flush(port + 1);
    }
    restore_interrupts(irq);
    return count;
}

void serial_get_status(unsigned port, struct serial_status *status)
{
    uint32_t irq = save_and_disable_interrupts();
    cdc_line_coding_t coding;
    tud_cdc_n_get_line_coding(port + 1, &coding);
    *status = (struct serial_status) {
        .baud = coding.bit_rate,
        .rx_bytes = tud_cdc_n_available(port + 1),
        .connected = tud_cdc_n_connected(port + 1),
        .loopback = (loopback_mask & (1u << port)) != 0,
    };
    restore_interrupts(irq);
}

void serial_set_loopback(unsigned port, bool enabled)
{
    if (enabled)
        loopback_mask |= 1u << port;
    else
        loopback_mask &= ~(1u << port);
}

void serial_poll(void)
{
    static uint8_t bytes[CFG_TUD_CDC_RX_BUFSIZE];
    for (unsigned interface = 1; interface < CFG_TUD_CDC; ++interface) {
        if (!(loopback_mask & (1u << (interface - 1))))
            continue;

        uint32_t irq = save_and_disable_interrupts();
        if (tud_cdc_n_connected(interface)) {
            size_t space = tud_cdc_n_write_available(interface);
            size_t count = tud_cdc_n_read(interface, bytes, space < sizeof(bytes) ? space : sizeof(bytes));
            if (count)
                tud_cdc_n_write(interface, bytes, count);
            tud_cdc_n_write_flush(interface);
        }
        restore_interrupts(irq);
    }
}
