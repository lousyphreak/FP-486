#include "ps2.h"

#include "hardware/gpio.h"
#include "hardware/irq.h"
#include "hardware/sync.h"
#include "pico/error.h"
#include "pico/time.h"
#include "usb_hid_ps2.h"

enum {
    KEYBOARD_CLOCK = 12,
    KEYBOARD_DATA = 13,
    MOUSE_CLOCK = 18,
    MOUSE_DATA = 19,
    RX_QUEUE_SIZE = 64,
    RX_GAP_US = 2000,
    TX_TIMEOUT_US = 20000,
};

enum ps2_phase {
    RECEIVE,
    INHIBIT,
    TRANSMIT,
};

struct ps2_port {
    uint clock, data;
    enum ps2_phase phase;
    uint32_t rx_edge_us, tx_start_us;
    uint16_t rx_frame, tx_shift;
    uint8_t rx_bits, tx_bits_left;
    uint8_t rx_queue[RX_QUEUE_SIZE];
    uint8_t rx_head, rx_tail;
    uint8_t last_byte;
    bool usb, inhibited;
    int tx_result;
};

static struct ps2_port ports[] = {
    [PS2_KEYBOARD] = {.clock = KEYBOARD_CLOCK, .data = KEYBOARD_DATA},
    [PS2_MOUSE] = {.clock = MOUSE_CLOCK, .data = MOUSE_DATA},
};

static size_t receive_space(const struct ps2_port *port)
{
    return (port->rx_tail + RX_QUEUE_SIZE - 1 - port->rx_head) % RX_QUEUE_SIZE;
}

static bool enqueue(struct ps2_port *port, const uint8_t *bytes, size_t count)
{
    if (count > receive_space(port))
        return false;
    for (size_t i = 0; i < count; ++i) {
        port->rx_queue[port->rx_head] = bytes[i];
        port->rx_head = (port->rx_head + 1) % RX_QUEUE_SIZE;
    }
    return true;
}

bool ps2_queue_usb(enum ps2_device device, const uint8_t *bytes, size_t count)
{
    // Physical IRQs do not produce bytes while USB owns this device.
    return enqueue(&ports[device], bytes, count);
}

bool ps2_inject(enum ps2_device device, const uint8_t *bytes, size_t count)
{
    struct ps2_port *port = &ports[device];
    uint32_t irq_state = save_and_disable_interrupts();
    // A physical mouse sends each report as a burst of separate bytes.
    // Leave the stream alone until the wire has gone idle between reports.
    bool busy = device == PS2_MOUSE && !port->usb &&
                (port->phase != RECEIVE || time_us_32() - port->rx_edge_us < RX_GAP_US);
    bool queued = !busy && enqueue(port, bytes, count);
    restore_interrupts(irq_state);
    return queued;
}

bool ps2_uses_usb(enum ps2_device device)
{
    return ports[device].usb;
}

void ps2_select_usb(enum ps2_device device, bool active)
{
    struct ps2_port *port = &ports[device];
    uint32_t irq_state = save_and_disable_interrupts();
    if (active) {
        port->rx_tail = port->rx_head;
        port->last_byte = 0xfe;
        if (port->phase == TRANSMIT) {
            gpio_set_dir(port->data, GPIO_IN);
            port->tx_result = PICO_ERROR_IO;
        }
        port->phase = RECEIVE;
    }
    port->rx_bits = 0;
    port->usb = active;
    gpio_set_dir(port->clock, !active && port->inhibited ? GPIO_OUT : GPIO_IN);
    restore_interrupts(irq_state);
}

uint8_t ps2_last_byte(enum ps2_device device)
{
    return ports[device].last_byte;
}

static void receive_bit(struct ps2_port *port, bool bit)
{
    uint32_t now = time_us_32();
    if (now - port->rx_edge_us >= RX_GAP_US)
        port->rx_bits = 0;
    port->rx_edge_us = now;

    if (port->rx_bits == 0) {
        if (bit)
            return;
        port->rx_frame = 0;
    }

    port->rx_frame |= (uint16_t)bit << port->rx_bits;
    if (++port->rx_bits != 11)
        return;

    port->rx_bits = 0;
    if (bit && __builtin_parity((port->rx_frame >> 1) & 0x1ffu)) {
        uint8_t byte = (uint8_t)(port->rx_frame >> 1);
        enqueue(port, &byte, 1);
    }
}

static void clock_fell(struct ps2_port *port)
{
    if (port->phase == RECEIVE) {
        receive_bit(port, gpio_get(port->data));
    } else if (port->phase == TRANSMIT) {
        if (port->tx_bits_left) {
            // The device samples on the following rising edge.
            gpio_set_dir(port->data, !(port->tx_shift & 1u));
            port->tx_shift >>= 1;
            port->tx_bits_left--;
        } else {
            port->tx_result = gpio_get(port->data) ? PICO_ERROR_IO : PICO_OK;
            port->phase = RECEIVE;
        }
    }
}

static void clock_irq(void)
{
    for (uint i = 0; i < sizeof(ports) / sizeof(ports[0]); ++i) {
        struct ps2_port *port = &ports[i];
        if (gpio_get_irq_event_mask(port->clock) & GPIO_IRQ_EDGE_FALL) {
            gpio_acknowledge_irq(port->clock, GPIO_IRQ_EDGE_FALL);
            if (!port->usb && !port->inhibited)
                clock_fell(port);
        }
    }
}

void ps2_init(void)
{
    const uint32_t clocks = (1u << KEYBOARD_CLOCK) | (1u << MOUSE_CLOCK);
    const uint32_t data = (1u << KEYBOARD_DATA) | (1u << MOUSE_DATA);
    // GPIO init leaves the output latches low. Change direction for open drain.
    gpio_init_mask(clocks | data);
    for (uint i = 0; i < sizeof(ports) / sizeof(ports[0]); ++i) {
        gpio_disable_pulls(ports[i].clock);
        gpio_disable_pulls(ports[i].data);
    }
    gpio_add_raw_irq_handler_masked(clocks, clock_irq);
    // Service falling edges promptly while the PIO USB host is active.
    irq_set_priority(IO_IRQ_BANK0, PICO_HIGHEST_IRQ_PRIORITY);
    gpio_set_irq_enabled(KEYBOARD_CLOCK, GPIO_IRQ_EDGE_FALL, true);
    gpio_set_irq_enabled(MOUSE_CLOCK, GPIO_IRQ_EDGE_FALL, true);
    irq_set_enabled(IO_IRQ_BANK0, true);
}

void ps2_set_inhibit(enum ps2_device device, bool inhibit)
{
    struct ps2_port *port = &ports[device];
    uint32_t irq_state = save_and_disable_interrupts();
    if (port->phase == RECEIVE && port->inhibited != inhibit) {
        port->inhibited = inhibit;
        if (inhibit)
            port->rx_bits = 0;
        if (!port->usb)
            gpio_set_dir(port->clock, inhibit ? GPIO_OUT : GPIO_IN);
    }
    restore_interrupts(irq_state);
}

void ps2_poll(void)
{
    uint32_t irq_state = save_and_disable_interrupts();
    uint32_t now = time_us_32();
    for (uint i = 0; i < sizeof(ports) / sizeof(ports[0]); ++i) {
        struct ps2_port *port = &ports[i];
        if (port->phase == TRANSMIT && now - port->tx_start_us >= TX_TIMEOUT_US) {
            gpio_set_dir(port->data, GPIO_IN);
            port->tx_result = PICO_ERROR_TIMEOUT;
            port->phase = RECEIVE;
        }
    }
    restore_interrupts(irq_state);
}

bool ps2_read(enum ps2_device device, uint8_t *byte)
{
    struct ps2_port *port = &ports[device];
    uint32_t irq_state = save_and_disable_interrupts();
    bool available = port->rx_head != port->rx_tail;
    if (available) {
        *byte = port->rx_queue[port->rx_tail];
        port->rx_tail = (port->rx_tail + 1) % RX_QUEUE_SIZE;
        port->last_byte = *byte;
    }
    restore_interrupts(irq_state);
    return available;
}

int ps2_send(enum ps2_device device, uint8_t byte)
{
    struct ps2_port *port = &ports[device];
    if (port->usb) {
        // Reserve space for the largest emulated reply before changing state.
        if (receive_space(port) < 4)
            return PICO_ERROR_RESOURCE_IN_USE;
        port->tx_result = usb_hid_ps2_command(device, byte);
        return PICO_OK;
    }
    uint32_t irq_state = save_and_disable_interrupts();
    bool receiving = port->rx_bits && time_us_32() - port->rx_edge_us < RX_GAP_US;
    if (port->phase != RECEIVE || receiving || !gpio_get(port->clock) || !gpio_get(port->data)) {
        restore_interrupts(irq_state);
        return PICO_ERROR_RESOURCE_IN_USE;
    }

    port->rx_bits = 0;
    port->tx_shift = byte | ((!__builtin_parity(byte)) << 8) | (1u << 9);
    port->tx_bits_left = 10;
    port->phase = INHIBIT;
    gpio_set_dir(port->clock, GPIO_OUT);
    restore_interrupts(irq_state);

    // Request to send. Hold clock low before driving the start bit.
    busy_wait_us_32(125);
    gpio_set_dir(port->data, GPIO_OUT);
    busy_wait_us_32(10);

    irq_state = save_and_disable_interrupts();
    gpio_acknowledge_irq(port->clock, GPIO_IRQ_EDGE_FALL);
    port->tx_start_us = time_us_32();
    port->phase = TRANSMIT;
    gpio_set_dir(port->clock, GPIO_IN);
    restore_interrupts(irq_state);
    return PICO_OK;
}

int ps2_tx_status(enum ps2_device device)
{
    struct ps2_port *port = &ports[device];
    uint32_t irq_state = save_and_disable_interrupts();
    int result = port->phase == RECEIVE ? port->tx_result : PICO_ERROR_RESOURCE_IN_USE;
    restore_interrupts(irq_state);
    return result;
}
