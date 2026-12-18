#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "hardware/clocks.h"
#include "pico/stdio_usb.h"
#include "pico/stdlib.h"
#include "tusb.h"
#include "cpu_reset.h"
#include "crash.h"
#include "hdmi.h"
#include "net.h"
#include "pico_link.h"
#include "pico_mailbox.h"
#include "ps2.h"
#include "rtc.h"
#include "serial.h"
#include "usb.h"
#include "usb_hid_ps2.h"
#include "wlan.h"

static void poll_peripherals(void)
{
    crash_alive();
    pico_link_poll();
    ps2_poll();
    tuh_task_ext(0, false);
    usb_hid_ps2_poll();
    serial_poll();
    wlan_poll();
    net_poll();
}

static bool read_line(char *line, size_t capacity, bool echo)
{
    static bool after_cr;
    size_t length = 0;

    while (stdio_usb_connected()) {
        poll_peripherals();
        int ch = getchar_timeout_us(pico_link_active() ? 0 : 1000);
        if (ch < 0)
            continue;

        bool skip = after_cr && ch == '\n';
        after_cr = ch == '\r';
        if (skip)
            continue;

        if (ch == '\r' || ch == '\n') {
            putchar('\n');
            if (length >= capacity) {
                puts("Input too long.");
                return false;
            }
            line[length] = '\0';
            return true;
        }
        if (ch == '\b' || ch == 0x7f) {
            if (length > 0) {
                length--;
                if (echo)
                    fputs("\b \b", stdout);
            }
        } else if (ch >= ' ') {
            if (length < capacity - 1)
                line[length] = ch;
            length++;
            if (echo)
                putchar_raw(ch);
        }
    }
    return false;
}

static int print_access_point(void *context, const cyw43_ev_scan_result_t *ap)
{
    unsigned *count = context;
    printf("ch %2u  %4d dBm  %-7s  %.*s\n", (unsigned)ap->channel, (int)ap->rssi,
           ap->auth_mode ? "secured" : "open", (int)ap->ssid_len, (const char *)ap->ssid);
    (*count)++;
    return 0;
}

static void scan_networks(void)
{
    unsigned count = 0;
    puts("Scanning 2.4 GHz Wi-Fi...");
    int result = wlan_scan(&count, print_access_point);
    if (result) {
        printf("Scan failed (%d).\n", result);
        return;
    }
    while (wlan_scanning()) {
        poll_peripherals();
        sleep_ms(1);
    }
    printf("Scan complete. %u access points.\n", count);
}

static void print_status(void)
{
    struct wlan_status status;
    wlan_get_status(&status);
    if (status.result) {
        printf("WLAN initialization failed (%d).\n", status.result);
        return;
    }
    switch (status.link) {
    case CYW43_LINK_UP:
        printf("Connected. IPv4: %s\n", ip4addr_ntoa(&status.address));
        printf("Gateway: %s\n", ip4addr_ntoa(&status.gateway));
        break;
    case CYW43_LINK_NOIP:
        puts(status.raw ? "Connected in raw Ethernet mode." : "Associated. Waiting for DHCP.");
        break;
    case CYW43_LINK_JOIN:
        puts("Joining.");
        break;
    case CYW43_LINK_NONET:
        puts("Network not found.");
        break;
    case CYW43_LINK_BADAUTH:
        puts("Authentication failed.");
        break;
    case CYW43_LINK_FAIL:
        puts("Link failed.");
        break;
    default:
        puts("Disconnected.");
        break;
    }
}

static void connect_network(void)
{
    char ssid[33];
    char passphrase[65];

    printf("SSID: ");
    if (!read_line(ssid, sizeof(ssid), true) || !ssid[0])
        return;

    printf("WPA2 passphrase (empty for open): ");
    if (!read_line(passphrase, sizeof(passphrase), false))
        return;

    int result = wlan_connect(ssid, passphrase, wlan_allows_n());
    if (result)
        printf("Connect failed (%d).\n", result);
    else
        printf("Connecting to %s. Use status for progress.\n", ssid);
}

static void print_rtc(void)
{
    struct rtc_snapshot snapshot;
    int result = rtc_read(&snapshot);

    if (result == PICO_ERROR_INVALID_STATE)
        puts("RTC time is unset or invalid (VLF set).");
    else if (result != PICO_OK)
        puts("RTC I2C read failed.");
    else
        printf("RTC %04u-%02u-%02u %02u:%02u:%02u\n",
               (unsigned)snapshot.year, (unsigned)snapshot.month, (unsigned)snapshot.day,
               (unsigned)snapshot.hour, (unsigned)snapshot.minute, (unsigned)snapshot.second);
}

static bool parse_hex_byte(const char *text, uint8_t *byte)
{
    if (strlen(text) != 2 || !isxdigit((unsigned char)text[0]) ||
        !isxdigit((unsigned char)text[1]))
        return false;
    *byte = (uint8_t)strtoul(text, NULL, 16);
    return true;
}

static void print_hex(const uint8_t *bytes, size_t length)
{
    static const char hex[] = "0123456789ABCDEF";
    for (size_t offset = 0; offset < length; ) {
        char line[3 * 16 + 1];
        size_t used = 0;
        while (used < sizeof(line) - 1 && offset < length) {
            uint8_t byte = bytes[offset++];
            line[used++] = hex[byte >> 4];
            line[used++] = hex[byte & 15];
            line[used++] = ' ';
        }
        line[used - 1] = '\0';
        puts(line);
    }
}

static void run_wlan_command(const char *args)
{
    static struct wlan_frame frame;
    if (!strcmp(args, "raw") || !strcmp(args, "dhcp")) {
        int result = wlan_set_raw(!strcmp(args, "raw"));
        if (result)
            printf("WLAN mode change failed (%d).\n", result);
        else
            print_status();
    } else if (!strcmp(args, "rx")) {
        if (wlan_read(&frame)) {
            printf("WLAN RX %u bytes\n", (unsigned)frame.length);
            print_hex(frame.bytes, frame.length);
        } else {
            puts("No WLAN frame queued.");
        }
    } else if (!strcmp(args, "tx")) {
        static char line[2 * WLAN_FRAME_SIZE + 1];
        puts("Enter an Ethernet frame as hex with no spaces.");
        if (!read_line(line, sizeof(line), true))
            return;
        size_t length = strlen(line);
        if (length & 1) {
            puts("Enter two hex digits per byte.");
            return;
        }
        for (size_t i = 0; i < length / 2; ++i) {
            char pair[] = {line[2 * i], line[2 * i + 1], '\0'};
            if (!parse_hex_byte(pair, &frame.bytes[i])) {
                puts("Invalid hex byte.");
                return;
            }
        }
        int result = wlan_send(frame.bytes, length / 2);
        if (result)
            printf("WLAN TX could not queue the frame (%d). Use raw mode and connect first.\n",
                   result);
        else
            puts("WLAN TX frame queued.");
    } else if (!*args) {
        struct wlan_status status;
        wlan_get_status(&status);
        if (status.result) {
            printf("WLAN initialization failed (%d).\n", status.result);
            return;
        }
        printf("WLAN %s, MAC %02X:%02X:%02X:%02X:%02X:%02X\n",
               status.raw ? "raw Ethernet" : "Pico DHCP",
               status.mac[0], status.mac[1], status.mac[2],
               status.mac[3], status.mac[4], status.mac[5]);
        printf("RX %u frames, %u queued, %u dropped. TX %u sent, %u queued, %u failed.\n",
               status.rx_frames, status.rx_pending, status.rx_dropped,
               status.tx_frames, status.tx_pending, status.tx_failed);
        printf("Wi-Fi mode: 802.11%s\n", wlan_allows_n() ? "b/g/n" : "b/g");
        print_status();
    } else {
        puts("Usage: wlan [raw|dhcp|rx|tx]");
    }
}

static void set_rtc_from_console(const char *args)
{
    unsigned year, month, day, hour, minute, second;
    char extra;
    if (sscanf(args, "%4u-%2u-%2u %2u:%2u:%2u %c",
               &year, &month, &day, &hour, &minute, &second, &extra) != 6) {
        puts("Usage: rtc set YYYY-MM-DD HH:MM:SS");
        return;
    }
    const struct rtc_snapshot snapshot = {
        .year = year, .month = month, .day = day, .hour = hour, .minute = minute, .second = second,
    };
    int result = rtc_set(&snapshot);
    if (result == PICO_ERROR_INVALID_ARG)
        puts("Invalid RTC date or time. Use a year from 2000 to 2099.");
    else if (result)
        puts("RTC I2C write failed.");
    else {
        pico_mailbox_rtc_changed();
        print_rtc();
    }
}

static void print_serial_status(unsigned port)
{
    struct serial_status status;
    serial_get_status(port - 1, &status);
    printf("COM%u: %s, %lu baud, %lu RX bytes, %s\n", port,
           status.connected ? "open" : "closed", (unsigned long)status.baud,
           (unsigned long)status.rx_bytes, status.loopback ? "loopback" : "data port");
}

static void run_serial_command(const char *args)
{
    if (!FP486_SERIAL_PORTS) {
        puts("This build has zero guest serial ports.");
        return;
    }
    if (!*args) {
        for (unsigned port = 1; port <= FP486_SERIAL_PORTS; ++port)
            print_serial_status(port);
        return;
    }

    unsigned port;
    char mode[8], extra;
    int count = sscanf(args, "%1u %7s %c", &port, mode, &extra);
    if (count < 1 || port < 1 || port > FP486_SERIAL_PORTS || count > 2 ||
        (count == 2 && strcmp(mode, "loop") && strcmp(mode, "data"))) {
        puts("Usage: serial [port [loop|data]]");
        return;
    }
    if (count == 2)
        serial_set_loopback(port - 1, !strcmp(mode, "loop"));
    print_serial_status(port);
}

static void run_hdmi_command(const char *args)
{
    if (!*args) {
        puts(hdmi_connected() ? "HDMI monitor connected." : "HDMI monitor disconnected.");
        return;
    }

    unsigned block;
    char extra;
    if (sscanf(args, "edid %3u %c", &block, &extra) != 1 || block > 255) {
        puts("Usage: hdmi [edid block]");
        return;
    }
    uint8_t edid[HDMI_EDID_BLOCK_SIZE];
    int result = hdmi_read_edid(block, edid);
    if (result == PICO_ERROR_NO_DATA)
        puts("HDMI monitor disconnected.");
    else if (result)
        puts("HDMI EDID read failed.");
    else {
        printf("HDMI EDID block %u\n", block);
        print_hex(edid, sizeof(edid));
    }
}

static bool print_ps2_data(enum ps2_device device)
{
    uint8_t byte;
    unsigned count = 0;
    while (count < 64 && ps2_read(device, &byte)) {
        if (count++ == 0)
            fputs("PS/2 RX", stdout);
        printf(" %02X", (unsigned)byte);
    }
    if (count)
        putchar('\n');
    return count != 0;
}

static bool send_ps2_byte(enum ps2_device device, uint8_t byte)
{
    const absolute_time_t deadline = make_timeout_time_ms(5);
    // A device reply is queued on its stop-bit edge, before it releases clock.
    while (ps2_send(device, byte) != PICO_OK) {
        if (time_reached(deadline)) {
            puts("PS/2 bus busy.");
            return false;
        }
        poll_peripherals();
    }

    int status;
    do {
        poll_peripherals();
        status = ps2_tx_status(device);
    } while (status == PICO_ERROR_RESOURCE_IN_USE);

    if (status == PICO_ERROR_TIMEOUT)
        printf("PS/2 TX %02X timed out.\n", (unsigned)byte);
    else if (ps2_uses_usb(device))
        printf("PS/2 TX %02X %s.\n", (unsigned)byte,
               status == PICO_OK ? "accepted by USB HID adapter" : "failed on USB HID adapter");
    else if (status != PICO_OK)
        printf("PS/2 TX %02X received no wire ACK.\n", (unsigned)byte);
    else
        printf("PS/2 TX %02X acknowledged on the wire.\n", (unsigned)byte);
    return status == PICO_OK;
}

static bool wait_ps2_command_ack(enum ps2_device device)
{
    const absolute_time_t deadline = make_timeout_time_ms(25);
    do {
        uint8_t byte;
        poll_peripherals();
        if (ps2_read(device, &byte)) {
            printf("PS/2 RX %02X\n", (unsigned)byte);
            if (byte == 0xfa)
                return true;
            if (byte == 0xfe)
                break;
        }
    } while (!time_reached(deadline));

    puts("PS/2 device did not acknowledge the command byte.");
    return false;
}

static void run_ps2_command(char *args)
{
    if (pico_link_online()) {
        puts("PS/2 is routed to the PC.");
        return;
    }
    char *name = strtok(args, " ");
    char *command = strtok(NULL, " ");
    char *parameter = strtok(NULL, " ");
    uint8_t command_byte, parameter_byte;

    if (!name || (strcmp(name, "kbd") && strcmp(name, "mouse")) ||
        (command && !parse_hex_byte(command, &command_byte)) ||
        (parameter && !parse_hex_byte(parameter, &parameter_byte)) || strtok(NULL, " ")) {
        puts("Usage: ps2 <kbd|mouse> [hex-byte [hex-parameter]]");
        return;
    }

    enum ps2_device device = !strcmp(name, "kbd") ? PS2_KEYBOARD : PS2_MOUSE;
    printf("PS/2 source: %s.\n", ps2_uses_usb(device) ? "USB HID" : "physical port");
    bool had_data = print_ps2_data(device);
    if (!command) {
        if (!had_data)
            puts("No PS/2 data queued.");
        return;
    }
    if (!send_ps2_byte(device, command_byte))
        return;
    if (parameter && (!wait_ps2_command_ack(device) || !send_ps2_byte(device, parameter_byte)))
        return;

    const absolute_time_t deadline = make_timeout_time_ms(25);
    while (!time_reached(deadline)) {
        poll_peripherals();
        sleep_ms(1);
    }
    print_ps2_data(device);
}

// key <hex-byte>...: keyboard bytes (scan code set 2) for the 486, as if
// typed, so scripts can drive programs that read port 60h directly.
static void run_key_command(char *args)
{
    uint8_t bytes[32];
    size_t count = 0;
    for (char *token = strtok(args, " "); token; token = strtok(NULL, " ")) {
        if (count == sizeof(bytes) || !parse_hex_byte(token, &bytes[count])) {
            count = 0;
            break;
        }
        ++count;
    }
    if (count == 0)
        puts("Usage: key <hex-byte>... (scan code set 2, up to 32 bytes)");
    else if (!ps2_inject(PS2_KEYBOARD, bytes, count))
        puts("Keyboard queue full.");
    else
        puts("Queued.");
}

static void run_mouse_command(const char *args)
{
    int x = 0, y = 0;
    char mask = '0', extra;
    bool click = !strcmp(args, "click") || !strncmp(args, "click ", 6);
    if (click) {
        mask = '1';
        if (args[5] && sscanf(args + 5, " %c %c", &mask, &extra) != 1)
            goto usage;
    } else {
        int count = sscanf(args, "%4d %4d %c %c", &x, &y, &mask, &extra);
        if ((count != 2 && count != 3) || x < -127 || x > 127 || y < -127 || y > 127)
            goto usage;
    }
    if (mask < (click ? '1' : '0') || mask > '7')
        goto usage;

    uint8_t packet[6];
    ps2_mouse_packet(packet, x, -y, mask - '0');
    if (click)
        ps2_mouse_packet(packet + 3, 0, 0, 0);
    puts(ps2_inject(PS2_MOUSE, packet, click ? 6 : 3) ? "Queued." : "Mouse busy.");
    return;

usage:
    puts("Usage: mouse <dx> <dy> [buttons] or mouse click [buttons]\n"
         "Counts -127..127, right/down positive. Buttons: left=1 right=2 middle=4.");
}

static void run_command(char *command)
{
    if (!strcmp(command, "help"))
        puts("scan        List nearby 2.4 GHz access points\n"
             "connect     Enter an SSID and passphrase\n"
             "status      Show WLAN link and IPv4 address\n"
             "disconnect  Leave the network\n"
             "wlan [raw|dhcp|rx|tx]  WLAN mode and Ethernet frames\n"
             "usb         List devices on the USB-A ports\n"
             "rtc [set YYYY-MM-DD HH:MM:SS]  Read or set the carrier RTC\n"
             "serial [port [loop|data]]  Guest serial status and loopback\n"
             "hdmi [edid block]  Show hot-plug status or read EDID\n"
             "link [frames|stop]  Pico–FPGA link bring-up\n"
             "crash [hang|stop|fault|panic]  Show why the Pico last restarted by itself, or make it\n"
             "sreset      Pulse the 486 soft-reset pin\n"
             "ps2 <kbd|mouse> [byte [parameter]]  Read data or send hex bytes\n"
             "key <byte>...  Type scan code set 2 bytes into the 486's keyboard\n"
             "mouse <dx> <dy> [buttons] | mouse click [buttons]  Send PS/2 mouse input");
    else if (!strcmp(command, "usb"))
        fp486_usb_host_status();
    else if (!strcmp(command, "rtc"))
        print_rtc();
    else if (!strncmp(command, "rtc set ", 8))
        set_rtc_from_console(command + 8);
    else if (!strcmp(command, "wlan") || !strncmp(command, "wlan ", 5))
        run_wlan_command(command + (command[4] ? 5 : 4));
    else if (!strcmp(command, "serial") || !strncmp(command, "serial ", 7))
        run_serial_command(command + (command[6] ? 7 : 6));
    else if (!strcmp(command, "hdmi") || !strncmp(command, "hdmi ", 5))
        run_hdmi_command(command + (command[4] ? 5 : 4));
    else if (!strcmp(command, "link") || !strncmp(command, "link ", 5))
        pico_link_command(command + (command[4] ? 5 : 4));
    else if (!strcmp(command, "crash"))
        crash_print();
    else if (!strncmp(command, "crash ", 6))
        crash_test(command + 6);
    else if (!strcmp(command, "sreset")) {
        cpu_reset_pulse();
        puts("SRESET pulse complete.");
    }
    else if (!strcmp(command, "ps2") || !strncmp(command, "ps2 ", 4))
        run_ps2_command(command + 3);
    else if (!strncmp(command, "key ", 4))
        run_key_command(command + 4);
    else if (!strcmp(command, "mouse") || !strncmp(command, "mouse ", 6))
        run_mouse_command(command + (command[5] ? 6 : 5));
    else if (!strcmp(command, "scan"))
        scan_networks();
    else if (!strcmp(command, "connect"))
        connect_network();
    else if (!strcmp(command, "status"))
        print_status();
    else if (!strcmp(command, "disconnect")) {
        wlan_disconnect();
        puts("Disconnected.");
    } else if (*command) {
        puts("Unknown command. Type help.");
    }
}

int main(void)
{
    // Pico-PIO-USB uses 120 MHz for USB bit timing.
    set_sys_clock_khz(120000, true);
    fp486_jtag_init();
    fp486_usb_host_init();
    pico_link_init();
    ps2_init();
    rtc_init();
    hdmi_init();
    cpu_reset_init();
    crash_watch_start();
    stdio_init_all();
    wlan_init();

    while (true) {
        while (!stdio_usb_connected()) {
            poll_peripherals();
            if (!pico_link_active())
                sleep_ms(1);
        }

        puts("FP-486 Pico console. Type help.");
        while (stdio_usb_connected()) {
            char command[40];
            printf("fp486> ");
            if (read_line(command, sizeof(command), true))
                run_command(command);
        }
    }
}
