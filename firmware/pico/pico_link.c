#include "pico_link.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "hardware/dma.h"
#include "hardware/gpio.h"
#include "hardware/pio.h"
#include "pico/time.h"
#include "pico_link.pio.h"
#include "net.h"
#include "pico_mailbox.h"
#include "ps2.h"

enum {
    DATA_PIN = 0,
    CLOCK_PIN = 4,
    SELECT_PIN = 5,
    DATA_PINS = 4,
    FRAME_WORDS = 385,
    // A mailbox exchange: up to the mailbox and a network packet each way.
    LINK_WORDS = NET_LINK_BYTES / 4,
    BUFFER_WORDS = LINK_WORDS > FRAME_WORDS ? LINK_WORDS : FRAME_WORDS,
};

enum phase { IDLE, WAIT_IDLE, WAIT_GRANT, RECEIVE, TRANSMIT };

static const PIO link_pio = pio2;
static uint sm, rx_offset, tx_offset, rx_dma, tx_dma;
static uint32_t rx_words[BUFFER_WORDS], expected_words[FRAME_WORDS], tx_words[BUFFER_WORDS];
static uint reply_words = MAILBOX_BYTES / sizeof(uint32_t);
static enum phase phase = WAIT_GRANT;
static bool online;
static absolute_time_t deadline;
static uint64_t started_us, finished_us;
static uint32_t target, received, sent, rx_errors, faults;

static void pattern(uint32_t *words, uint32_t state)
{
    words[0] = 0xc4a7ef5e;
    for (unsigned i = 1; i < FRAME_WORDS - 1; ++i) {
        words[i] = state;
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
    }
    words[FRAME_WORDS - 1] = UINT32_MAX;
}

void pico_link_init(void)
{
    sm = pio_claim_unused_sm(link_pio, true);
    rx_offset = pio_add_program(link_pio, &pico_link_rx_program);
    tx_offset = pio_add_program(link_pio, &pico_link_tx_program);
    rx_dma = dma_claim_unused_channel(true);
    tx_dma = dma_claim_unused_channel(true);

    for (uint pin = DATA_PIN; pin < DATA_PIN + DATA_PINS; ++pin) {
        pio_gpio_init(link_pio, pin);
        gpio_disable_pulls(pin);
    }
    gpio_init(CLOCK_PIN);
    gpio_disable_pulls(CLOCK_PIN);
    gpio_init(SELECT_PIN);
    gpio_disable_pulls(SELECT_PIN);

    pattern(expected_words, 0x29b48fc3);
    pattern(tx_words, 0x825a467d);
}

static void release_pins(void)
{
    pio_sm_set_enabled(link_pio, sm, false);
    pio_sm_set_consecutive_pindirs(link_pio, sm, DATA_PIN, DATA_PINS, false);
}

static void start_frame(bool transmit)
{
    release_pins();
    uint offset = transmit ? tx_offset : rx_offset;
    pio_sm_config config = transmit ? pico_link_tx_program_get_default_config(offset) :
                                      pico_link_rx_program_get_default_config(offset);
    sm_config_set_set_pins(&config, DATA_PIN, DATA_PINS);
    sm_config_set_in_pins(&config, DATA_PIN);
    sm_config_set_out_pins(&config, DATA_PIN, DATA_PINS);
    sm_config_set_in_shift(&config, true, true, 32);
    sm_config_set_out_shift(&config, true, true, 32);
    sm_config_set_fifo_join(&config, transmit ? PIO_FIFO_JOIN_TX : PIO_FIFO_JOIN_RX);
    pio_sm_init(link_pio, sm, offset, &config);

    uint channel = transmit ? tx_dma : rx_dma;
    // A request's length shows when the FPGA hands the bus back, so the
    // receive takes up to the longest; a reply goes out at its own.
    uint count = target ? FRAME_WORDS : transmit ? reply_words : LINK_WORDS;
    dma_channel_config dma = dma_channel_get_default_config(channel);
    channel_config_set_dreq(&dma, pio_get_dreq(link_pio, sm, transmit));
    channel_config_set_read_increment(&dma, transmit);
    channel_config_set_write_increment(&dma, !transmit);
    dma_channel_configure(channel, &dma,
        transmit ? (volatile void *)&link_pio->txf[sm] : rx_words,
        transmit ? (const volatile void *)tx_words : &link_pio->rxf[sm], count, true);

    pio_sm_set_enabled(link_pio, sm, true);
    deadline = make_timeout_time_ms(target ? 2000 : 20);
    phase = transmit ? TRANSMIT : RECEIVE;
}

static void stop(void)
{
    release_pins();
    dma_channel_abort(rx_dma);
    dma_channel_abort(tx_dma);
    finished_us = time_us_64();
    if (target)
        pattern(tx_words, 0x825a467d);
    target = 0;
    online = false;
    ps2_set_inhibit(PS2_KEYBOARD, false);
    ps2_set_inhibit(PS2_MOUSE, false);
    phase = WAIT_IDLE;
}

bool pico_link_active(void)
{
    return target || phase == RECEIVE || phase == TRANSMIT;
}

bool pico_link_online(void)
{
    return online;
}

void pico_link_poll(void)
{
    bool pico_turn = gpio_get(SELECT_PIN);
    if ((target || phase == RECEIVE || phase == TRANSMIT) && time_reached(deadline)) {
        ++faults;
        stop();
        return;
    }

    switch (phase) {
    case WAIT_IDLE:
        if (pico_turn)
            phase = WAIT_GRANT;
        break;
    case WAIT_GRANT:
        if (!pico_turn) {
            if (target)
                started_us = time_us_64();
            start_frame(false);
        }
        break;
    case RECEIVE:
        if (pico_turn) {
            if (target) {
                if (dma_channel_is_busy(rx_dma)) {
                    dma_channel_abort(rx_dma);
                    ++faults;
                }
                ++received;
                for (unsigned word = 0; word < FRAME_WORDS; ++word)
                    rx_errors += rx_words[word] != expected_words[word];
            } else {
                // The last word may still be on its way from the FIFO.
                for (unsigned spin = 0; spin < 64 && !pio_sm_is_rx_fifo_empty(link_pio, sm); ++spin)
                    tight_loop_contents();
                uint left = dma_channel_hw_addr(rx_dma)->transfer_count & DMA_CH0_TRANS_COUNT_COUNT_BITS;
                dma_channel_abort(rx_dma);
                size_t bytes = (LINK_WORDS - left) * sizeof(uint32_t);
                if (bytes < MAILBOX_BYTES) {
                    ++faults;
                    stop();
                    break;
                }
                ++received;
                size_t reply = pico_mailbox_reply((const uint8_t *)rx_words, bytes, (uint8_t *)tx_words);
                reply_words = reply / sizeof(uint32_t);
                online = !memcmp(tx_words, "FPR1", 4);
            }
            start_frame(true);
        }
        break;
    case TRANSMIT:
        if (!pico_turn) {
            if (dma_channel_is_busy(tx_dma)) {
                ++faults;
                stop();
            } else if (++sent == target && target) {
                stop();
            } else {
                start_frame(false);
            }
        }
        break;
    case IDLE:
        break;
    }
}

void pico_link_command(const char *args)
{
    if (!strcmp(args, "stop")) {
        stop();
    } else if (*args) {
        char *end;
        unsigned long frames = strtoul(args, &end, 10);
        if (*end || !frames || frames > 0x3ffff || online || pico_link_active()) {
            puts("Usage while idle: link <frames> (1-262143), link stop");
            return;
        }
        target = frames;
        pattern(tx_words, 0x825a467d);
        received = sent = rx_errors = faults = 0;
        started_us = finished_us = 0;
        deadline = make_timeout_time_ms(10000);
        phase = WAIT_IDLE;
    }
    printf("link phase=%u online=%u rx=%lu tx=%lu errors=%lu faults=%lu elapsed_us=%llu\n",
           (unsigned)(!target && !online && phase <= WAIT_GRANT ? IDLE : phase), online,
           (unsigned long)received, (unsigned long)sent,
           (unsigned long)rx_errors, (unsigned long)faults,
           (unsigned long long)(finished_us && started_us ? finished_us - started_us : 0));
}
