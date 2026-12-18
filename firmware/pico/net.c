#include "net.h"

#include <string.h>

#include "pico/error.h"
#include "pico/time.h"
#include "pico_link.h"
#include "pico_mailbox.h"
#include "wlan.h"

// Mailbox fields (docs/pico-link.md). A request carries the WLAN command
// token at 23 and the command at 88-215, grants an Ethernet frame with
// FLAGS bit 6, and gives the length of the frame after it at 218-219. A
// reply carries the WLAN state at 23 and announces at 218-219 the packet
// after the next reply: type in bits 15:12, length with header in 11:0.
enum {
    NET_TOKEN = 23,
    NET_STATE = 23,
    NET_COMMAND = 88,
    NET_COMMAND_BYTES = 128,
    NET_LENGTH = 218,
    NET_GRANT = 1u << 6,
    STATE_LINK = 1u << 0,
    STATE_TX_ROOM = 1u << 1,
    STATE_AVAILABLE = 1u << 2,
};

enum { PACKET_ETH = 1, PACKET_INFO = 2, PACKET_REPLY = 3 };
enum { OP_STATUS = 1, OP_CONNECT = 2, OP_DISCONNECT = 3, OP_SCAN = 4 };
enum {
    RESULT_OK = 0,
    RESULT_UNAVAILABLE = 1,
    RESULT_BAD_COMMAND = 2,
    RESULT_FAILED = 3,
};
// STATUS states.
enum {
    WLAN_OFF = 0,
    WLAN_JOINING = 1,
    WLAN_CONNECTED = 2,
    WLAN_NO_NETWORK = 3,
    WLAN_BAD_AUTH = 4,
    WLAN_FAILED = 5,
    WLAN_UNAVAILABLE = 6,
};
enum {
    REPLY_BYTES = 1024,
    SCAN_ENTRY = 36,
    SCAN_MAX = (REPLY_BYTES - 4 - 3) / SCAN_ENTRY,
};

static uint8_t staged[NET_PACKET_BYTES];
static size_t staged_length;
static uint8_t reply_packet[REPLY_BYTES];
static size_t reply_length;
static bool info_pending = true;
static uint8_t last_token;
static uint64_t grant_us;
static struct {
    bool pending;
    uint8_t token;
    uint8_t bytes[NET_COMMAND_BYTES];
} command;
static struct {
    bool active;
    uint8_t token;
    unsigned count;
    uint8_t entries[SCAN_MAX][SCAN_ENTRY];
} scan;
// The network last named, for STATUS and to leave a repeated connect alone.
static struct {
    bool requested;
    uint8_t ssid_length, key_length;
    char ssid[33], key[65];
} network;

void net_reset(void)
{
    staged_length = 0;
    reply_length = 0;
    info_pending = true;
    last_token = 0;
    command.pending = false;
    scan.token = 0;
}

static void put32(uint8_t *p, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        p[i] = v >> 8 * i;
}

// A reply packet: header, then op and result.
static uint8_t *begin_reply(uint8_t token, uint8_t op, uint8_t result)
{
    reply_packet[0] = PACKET_REPLY;
    reply_packet[1] = token;
    reply_packet[4] = op;
    reply_packet[5] = result;
    reply_length = 6;
    return reply_packet + 6;
}

static void end_reply(size_t body)
{
    reply_length += body;
    reply_packet[2] = reply_length & 0xff;
    reply_packet[3] = reply_length >> 8;
}

static int wlan_state(void)
{
    if (!wlan_available())
        return WLAN_UNAVAILABLE;
    if (wlan_link_up())
        return WLAN_CONNECTED;
    switch (wlan_join_status()) {
    case CYW43_LINK_NONET:
        return WLAN_NO_NETWORK;
    case CYW43_LINK_BADAUTH:
        return WLAN_BAD_AUTH;
    case CYW43_LINK_FAIL:
        return WLAN_FAILED;
    default:
        return network.requested ? WLAN_JOINING : WLAN_OFF;
    }
}

// STATUS: state, RSSI, station address, the network named, frame counts.
static void reply_status(uint8_t token)
{
    uint8_t *p = begin_reply(token, OP_STATUS, wlan_available() ? RESULT_OK : RESULT_UNAVAILABLE);
    struct wlan_status status;
    wlan_get_status(&status);
    int state = wlan_state();
    p[0] = state;
    p[1] = state == WLAN_CONNECTED ? (uint8_t)(int8_t)wlan_rssi() : 0;
    memcpy(p + 2, status.mac, 6);
    p[8] = network.requested ? network.ssid_length : 0;
    memset(p + 9, 0, 32);
    if (network.requested)
        memcpy(p + 9, network.ssid, network.ssid_length);
    put32(p + 41, status.rx_frames);
    put32(p + 45, status.rx_dropped);
    put32(p + 49, status.tx_frames);
    put32(p + 53, status.tx_failed);
    p[57] = wlan_allows_n();
    end_reply(58);
}

// CONNECT: SSID length and bytes, then key length and bytes (none: open).
// Keep opcode 2 so the FPGA replays the whole join after link loss.
// Bit 7 of the key length allows 802.11n. Keys are at most 64 bytes.
static void run_connect(uint8_t token, const uint8_t *body)
{
    unsigned ssid_length = body[0];
    const uint8_t *key = body + 1 + ssid_length;
    unsigned key_length = ssid_length <= 32 ? key[0] & 0x7f : 0;
    if (!ssid_length || ssid_length > 32 || key_length > 64 || (key_length && key_length < 8)) {
        begin_reply(token, OP_CONNECT, RESULT_BAD_COMMAND);
        end_reply(0);
        return;
    }
    if (!wlan_available()) {
        begin_reply(token, OP_CONNECT, RESULT_UNAVAILABLE);
        end_reply(0);
        return;
    }
    bool allow_n = key[0] & 0x80;
    bool same = network.requested && wlan_allows_n() == allow_n &&
                network.ssid_length == ssid_length && network.key_length == key_length &&
                !memcmp(network.ssid, body + 1, ssid_length) && !memcmp(network.key, key + 1, key_length);
    int state = wlan_state();
    int result = PICO_OK;
    // The BIOS names the network on every boot: a link to it stays up.
    if (!same || (state != WLAN_CONNECTED && state != WLAN_JOINING)) {
        network.requested = true;
        network.ssid_length = ssid_length;
        network.key_length = key_length;
        memcpy(network.ssid, body + 1, ssid_length);
        network.ssid[ssid_length] = 0;
        memcpy(network.key, key + 1, key_length);
        network.key[key_length] = 0;
        result = wlan_connect(network.ssid, network.key, allow_n);
    }
    begin_reply(token, OP_CONNECT, result == PICO_OK ? RESULT_OK : RESULT_FAILED);
    end_reply(0);
}

static int scan_result(void *context, const cyw43_ev_scan_result_t *ap)
{
    (void)context;
    if (!ap->ssid_len || ap->ssid_len > 32)
        return 0;
    // One entry per network, at its strongest.
    for (unsigned i = 0; i < scan.count; i++) {
        uint8_t *e = scan.entries[i];
        if (e[3] == ap->ssid_len && !memcmp(e + 4, ap->ssid, ap->ssid_len)) {
            if (ap->rssi > (int8_t)e[0]) {
                e[0] = (uint8_t)(int8_t)ap->rssi;
                e[1] = ap->channel;
            }
            return 0;
        }
    }
    if (scan.count == SCAN_MAX)
        return 0;
    uint8_t *e = scan.entries[scan.count++];
    memset(e, 0, SCAN_ENTRY);
    e[0] = (uint8_t)(int8_t)ap->rssi;
    e[1] = ap->channel;
    e[2] = ap->auth_mode;
    e[3] = ap->ssid_len;
    memcpy(e + 4, ap->ssid, ap->ssid_len);
    return 0;
}

static void run_command(uint8_t token, const uint8_t *bytes)
{
    switch (bytes[0]) {
    case OP_STATUS:
        reply_status(token);
        break;
    case OP_CONNECT:
        run_connect(token, bytes + 1);
        break;
    case OP_DISCONNECT:
        network.requested = false;
        wlan_disconnect();
        begin_reply(token, OP_DISCONNECT, RESULT_OK);
        end_reply(0);
        break;
    case OP_SCAN:
        scan.count = 0;
        if (!wlan_available() || wlan_scan(NULL, scan_result)) {
            begin_reply(token, OP_SCAN, wlan_available() ? RESULT_FAILED : RESULT_UNAVAILABLE);
            end_reply(0);
        } else {
            scan.active = true;
            scan.token = token;
        }
        break;
    default:
        begin_reply(token, bytes[0], RESULT_BAD_COMMAND);
        end_reply(0);
        break;
    }
}

void net_poll(void)
{
    // Frames go to the queue while the card takes them: the FPGA granted
    // one lately, so a driver has started it. The console's raw tools keep
    // the queue until the link first comes up.
    static bool was_online;
    bool online = pico_link_online();
    if (online)
        wlan_set_receiving(time_us_64() - grant_us < 100000);
    else if (was_online)
        wlan_set_receiving(false);
    was_online = online;

    // A reply waits until the link has sent the last one.
    if (reply_length)
        return;
    if (scan.active && !wlan_scanning()) {
        scan.active = false;
        if (scan.token) {
            uint8_t *p = begin_reply(scan.token, OP_SCAN, RESULT_OK);
            p[0] = scan.count;
            memcpy(p + 1, scan.entries, scan.count * SCAN_ENTRY);
            end_reply(1 + scan.count * SCAN_ENTRY);
        }
        return;
    }
    if (command.pending && !scan.active) {
        command.pending = false;
        run_command(command.token, command.bytes);
    }
}

static void stage(uint8_t type, const uint8_t *bytes, size_t length)
{
    memcpy(staged + 4, bytes, length);
    staged_length = 4 + length;
    staged[0] = type;
    staged[1] = 0;
    staged[2] = staged_length & 0xff;
    staged[3] = staged_length >> 8;
}

size_t net_service(const uint8_t *request, size_t request_bytes, uint8_t *reply)
{
    static struct wlan_frame frame;
    // A frame from the 486, whole or not at all.
    size_t length = request[NET_LENGTH] | request[NET_LENGTH + 1] << 8;
    if (length && length <= WLAN_FRAME_SIZE && request_bytes >= MAILBOX_BYTES + length)
        wlan_send(request + MAILBOX_BYTES, length);

    uint8_t token = request[NET_TOKEN];
    if (token && token != last_token) {
        last_token = token;
        command.pending = true;
        command.token = token;
        memcpy(command.bytes, request + NET_COMMAND, NET_COMMAND_BYTES);
    }

    reply[NET_STATE] = (wlan_link_up() ? STATE_LINK : 0) | (wlan_tx_room() ? STATE_TX_ROOM : 0) |
                       (wlan_available() ? STATE_AVAILABLE : 0);

    // The packet announced last time, padded to a word, then a word of ones.
    size_t extra = 0;
    if (staged_length) {
        size_t padded = (staged_length + 3) & ~(size_t)3;
        memcpy(reply + MAILBOX_BYTES, staged, staged_length);
        memset(reply + MAILBOX_BYTES + staged_length, 0, padded - staged_length);
        memset(reply + MAILBOX_BYTES + padded, 0xff, 4);
        extra = padded + 4;
        staged_length = 0;
    }

    // The next one: the station address first in a session, then a
    // command's reply, then a frame if the FPGA has room for it.
    if (request[MB_FLAGS] & NET_GRANT)
        grant_us = time_us_64();
    uint8_t type = 0;
    if (info_pending) {
        struct wlan_status status;
        wlan_get_status(&status);
        type = PACKET_INFO;
        stage(type, status.mac, sizeof(status.mac));
        info_pending = false;
    } else if (reply_length) {
        type = PACKET_REPLY;
        memcpy(staged, reply_packet, reply_length);
        staged_length = reply_length;
        reply_length = 0;
    } else if (request[MB_FLAGS] & NET_GRANT) {
        // Longer than Ethernet allows: no 8390 would take it.
        while (wlan_read(&frame))
            if (frame.length >= 14 && frame.length <= NET_PACKET_BYTES - 4) {
                type = PACKET_ETH;
                stage(type, frame.bytes, frame.length);
                break;
            }
    }
    reply[NET_LENGTH] = staged_length & 0xff;
    reply[NET_LENGTH + 1] = (staged_length >> 8 & 0x0f) | type << 4;
    return extra;
}
