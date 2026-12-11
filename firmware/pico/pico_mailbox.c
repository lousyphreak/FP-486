#include "pico_mailbox.h"

#include <stdbool.h>
#include <string.h>

#include "cpu_reset.h"
#include "hdmi.h"
#include "net.h"
#include "pico/error.h"
#include "pico/time.h"
#include "ps2.h"
#include "rtc.h"
#include "serial.h"

enum {
    KBD_DATA = 1u << 0,
    AUX_DATA = 1u << 1,
    RTC_VALID = 1u << 2,
    HDMI_PRESENT = 1u << 3,
    KBD_FAILED = 1u << 4,
    AUX_FAILED = 1u << 5,
    RTC_FAILED = 1u << 6,
    EDID_FAILED = 1u << 7,
    RTC_READ = 1u << 4,
    NEW_SESSION = 1u << 5,
};

struct ps2_command {
    uint8_t token, completed;
    bool started, failed;
    absolute_time_t deadline;
};

static struct ps2_command ps2_commands[2];
static uint8_t rtc_token, edid_token, reset_token;
static bool rtc_failed, edid_failed, rtc_valid, rtc_read_done;
static absolute_time_t rtc_retry;
static struct rtc_snapshot calendar;
static uint8_t edid_data[HDMI_EDID_BLOCK_SIZE];

void pico_mailbox_rtc_changed(void)
{
    rtc_read_done = rtc_valid = false;
    rtc_retry = nil_time;
}

void pico_mailbox_reset(void)
{
    memset(ps2_commands, 0, sizeof(ps2_commands));
    rtc_token = edid_token = reset_token = 0;
    rtc_failed = edid_failed = false;
    pico_mailbox_rtc_changed();
    net_reset();
}

static void service_ps2(enum ps2_device device, const uint8_t *request, uint8_t *reply)
{
    const unsigned token_offset = device == PS2_MOUSE ? MB_AUX_TOKEN : MB_KBD_TOKEN;
    const unsigned byte_offset = token_offset + 1;
    const uint8_t data_flag = device == PS2_MOUSE ? AUX_DATA : KBD_DATA;
    const uint8_t fail_flag = device == PS2_MOUSE ? AUX_FAILED : KBD_FAILED;
    const uint8_t token = request[token_offset];
    struct ps2_command *command = &ps2_commands[device];
    ps2_set_inhibit(device, !token && !(request[MB_FLAGS] & (data_flag << 2)));

    if (token && token != command->token) {
        command->token = token;
        command->started = false;
        command->deadline = make_timeout_time_ms(30);
    }
    if (command->token != command->completed) {
        if (!command->started)
            command->started = ps2_send(device, request[byte_offset]) == PICO_OK;

        int status = command->started ? ps2_tx_status(device) : PICO_ERROR_RESOURCE_IN_USE;
        if (status != PICO_ERROR_RESOURCE_IN_USE || time_reached(command->deadline)) {
            command->failed = status != PICO_OK;
            command->completed = command->token;
        }
    }

    reply[token_offset] = command->completed;
    if (command->failed)
        reply[MB_FLAGS] |= fail_flag;
    if ((request[MB_FLAGS] & data_flag) && ps2_read(device, &reply[byte_offset]))
        reply[MB_FLAGS] |= data_flag;
}

static void service_stream(unsigned port, unsigned count_at, unsigned credit_at,
                           unsigned data_at, size_t bytes, const uint8_t *request, uint8_t *reply)
{
    size_t count = request[count_at];
    if (count > bytes)
        count = bytes;
    serial_write(port, request + data_at, count);
    reply[credit_at] = serial_link_credit(port, bytes);

    count = request[credit_at];
    if (count > bytes)
        count = bytes;
    reply[count_at] = serial_link_read(port, reply + data_at, count);
}

static void service_serial(const uint8_t *request, uint8_t *reply)
{
#if FP486_SERIAL_PORTS > 0
    service_stream(0, MB_UART_COUNT, MB_UART_CREDIT, MB_UART, MB_UART_BYTES, request, reply);
#endif
    service_stream(SERIAL_BIOS_CONSOLE, MB_CONSOLE_COUNT, MB_CONSOLE_CREDIT, MB_CONSOLE,
                   MB_CONSOLE_BYTES, request, reply);
}

static void service_rtc(const uint8_t *request, uint8_t *reply)
{
    const uint8_t *date = request + MB_RTC;
    if (request[MB_RTC_TOKEN] && request[MB_RTC_TOKEN] != rtc_token) {
        struct rtc_snapshot requested = {
            .year = 100u * date[7] + date[6],
            .month = date[5], .day = date[4], .hour = date[2], .minute = date[1],
            .second = date[0], .weekday = date[3],
        };
        rtc_token = request[MB_RTC_TOKEN];
        rtc_failed = rtc_set(&requested) != PICO_OK;
        pico_mailbox_rtc_changed();
    } else if ((request[MB_FLAGS] & RTC_READ) && !rtc_read_done && time_reached(rtc_retry)) {
        // The calendar chip may not answer yet right after power-on.
        rtc_valid = rtc_read_done = rtc_read(&calendar) == PICO_OK;
        rtc_retry = make_timeout_time_ms(1000);
    } else if (!(request[MB_FLAGS] & RTC_READ)) {
        pico_mailbox_rtc_changed();
    }

    reply[MB_RTC_TOKEN] = rtc_token;
    if (rtc_failed)
        reply[MB_FLAGS] |= RTC_FAILED;
    if (rtc_valid) {
        reply[MB_FLAGS] |= RTC_VALID;
        uint8_t *out = reply + MB_RTC;
        out[0] = calendar.second;
        out[1] = calendar.minute;
        out[2] = calendar.hour;
        out[3] = calendar.weekday;
        out[4] = calendar.day;
        out[5] = calendar.month;
        out[6] = calendar.year % 100;
        out[7] = calendar.year / 100;
    }
}

size_t pico_mailbox_reply(const uint8_t *request, size_t request_bytes, uint8_t *reply)
{
    memset(reply, 0, MAILBOX_BYTES);
    memset(reply + MAILBOX_BYTES - 4, 0xff, 4);
    if (request_bytes < MAILBOX_BYTES || memcmp(request, "FPQ1", 4))
        return MAILBOX_BYTES;

    if (request[MB_FLAGS] & NEW_SESSION)
        pico_mailbox_reset();
    memcpy(reply, "FPR1", 4);
    service_ps2(PS2_KEYBOARD, request, reply);
    service_ps2(PS2_MOUSE, request, reply);
    service_serial(request, reply);
    service_rtc(request, reply);

    if (hdmi_connected())
        reply[MB_FLAGS] |= HDMI_PRESENT;
    if (request[MB_EDID_TOKEN] && request[MB_EDID_TOKEN] != edid_token) {
        edid_token = request[MB_EDID_TOKEN];
        edid_failed = hdmi_read_edid(request[MB_EDID_BLOCK], edid_data) != PICO_OK;
    }
    if (request[MB_EDID_TOKEN] && !edid_failed)
        memcpy(reply + MB_EDID, edid_data, sizeof(edid_data));
    reply[MB_EDID_TOKEN] = edid_token;
    if (edid_failed)
        reply[MB_FLAGS] |= EDID_FAILED;
    if (request[MB_RESET_TOKEN] && request[MB_RESET_TOKEN] != reset_token) {
        reset_token = request[MB_RESET_TOKEN];
        cpu_reset_pulse();
    }
    reply[MB_RESET_TOKEN] = reset_token;
    return MAILBOX_BYTES + net_service(request, request_bytes, reply);
}
