#include <stdio.h>
#include <string.h>

#include "lwip/ip4_addr.h"
#include "pico/cyw43_arch.h"
#include "pico/stdio_usb.h"
#include "pico/stdlib.h"

static bool read_line(char *line, size_t capacity, bool echo)
{
    static bool after_cr;
    size_t length = 0;

    while (stdio_usb_connected()) {
        cyw43_arch_poll();
        int ch = getchar_timeout_us(10000);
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
    cyw43_wifi_scan_options_t options = {0};
    unsigned count = 0;
    puts("Scanning 2.4 GHz Wi-Fi...");
    int result = cyw43_wifi_scan(&cyw43_state, &options, &count, print_access_point);
    if (result) {
        printf("Scan failed (%d).\n", result);
        return;
    }
    while (cyw43_wifi_scan_active(&cyw43_state)) {
        cyw43_arch_poll();
        sleep_ms(10);
    }
    printf("Scan complete. %u access points.\n", count);
}

static void print_status(void)
{
    switch (cyw43_tcpip_link_status(&cyw43_state, CYW43_ITF_STA)) {
    case CYW43_LINK_UP: {
        const struct netif *netif = &cyw43_state.netif[CYW43_ITF_STA];
        printf("Connected. IPv4: %s\n", ip4addr_ntoa(netif_ip4_addr(netif)));
        printf("Gateway: %s\n", ip4addr_ntoa(netif_ip4_gw(netif)));
        break;
    }
    case CYW43_LINK_NOIP:
        puts("Associated. Waiting for DHCP.");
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

static void restart_station(void)
{
    cyw43_arch_disable_sta_mode();
    cyw43_arch_enable_sta_mode();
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

    // A fresh station interface discards any address from the previous network.
    restart_station();
    printf("Connecting to %s...\n", ssid);
    const char *key = passphrase[0] ? passphrase : NULL;
    int result = cyw43_arch_wifi_connect_timeout_ms(ssid, key,
                    key ? CYW43_AUTH_WPA2_AES_PSK : CYW43_AUTH_OPEN, 30000);
    if (result)
        printf("Connect failed (%d).\n", result);
    print_status();
}

static void run_command(const char *command)
{
    if (!strcmp(command, "help"))
        puts("scan        List nearby 2.4 GHz access points\n"
             "connect     Enter an SSID and passphrase\n"
             "status      Show WLAN link and IPv4 address\n"
             "disconnect  Leave the network");
    else if (!strcmp(command, "scan"))
        scan_networks();
    else if (!strcmp(command, "connect"))
        connect_network();
    else if (!strcmp(command, "status"))
        print_status();
    else if (!strcmp(command, "disconnect")) {
        restart_station();
        puts("Disconnected.");
    } else if (*command) {
        puts("Unknown command. Type help.");
    }
}

int main(void)
{
    stdio_init_all();
    int result = cyw43_arch_init();
    if (result) {
        while (!stdio_usb_connected())
            sleep_ms(10);
        printf("WLAN initialization failed (%d).\n", result);
        for (;;)
            sleep_ms(100);
    }
    cyw43_arch_enable_sta_mode();

    while (true) {
        while (!stdio_usb_connected()) {
            cyw43_arch_poll();
            sleep_ms(10);
        }

        puts("FP-486 Pico WLAN console. Type help.");
        while (stdio_usb_connected()) {
            char command[16];
            printf("fp486> ");
            if (read_line(command, sizeof(command), true))
                run_command(command);
        }
    }
}
