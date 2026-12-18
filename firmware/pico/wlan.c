#include "wlan.h"

#include <string.h>

#include "lwip/dhcp.h"
#include "lwip/pbuf.h"
#include "pico/error.h"

// Room for a TCP window's burst from the radio while the link drains it.
enum { FRAME_SLOTS = 32 };

struct frame_queue {
    struct wlan_frame frames[FRAME_SLOTS];
    unsigned head, count;
};

static struct {
    struct frame_queue rx, tx;
    int init_result;
    bool raw, receiving, allow_n;
    char ssid[33], key[65];
    absolute_time_t retry_at;
    unsigned rx_frames, rx_dropped, tx_frames, tx_failed;
} wlan;

static struct wlan_frame *queue_back(struct frame_queue *queue)
{
    return &queue->frames[(queue->head + queue->count) % FRAME_SLOTS];
}

static void queue_pop(struct frame_queue *queue)
{
    queue->head = (queue->head + 1) % FRAME_SLOTS;
    queue->count--;
}

static err_t receive_raw(struct pbuf *packet, struct netif *netif)
{
    (void)netif;
    if (!wlan.receiving) {
        // Nothing takes frames: not a drop, and not worth keeping.
    } else if (wlan.rx.count == FRAME_SLOTS || packet->tot_len > WLAN_FRAME_SIZE) {
        wlan.rx_dropped++;
    } else {
        struct wlan_frame *frame = queue_back(&wlan.rx);
        frame->length = packet->tot_len;
        pbuf_copy_partial(packet, frame->bytes, frame->length, 0);
        wlan.rx.count++;
        wlan.rx_frames++;
    }
    pbuf_free(packet);
    return ERR_OK;
}

bool wlan_allows_n(void)
{
    return wlan.allow_n;
}

static int set_mode(bool allow_n)
{
    // nmode is a NUL-terminated name followed by a little-endian 32-bit
    // value. Zero selects b/g, -1 lets the radio negotiate b/g/n.
    uint8_t mode[sizeof("nmode") + sizeof(uint32_t)] = "nmode";
    if (allow_n)
        memset(mode + sizeof("nmode"), 0xff, sizeof(uint32_t));

    // The SDK brings the interface up, but nmode must be set while down.
    // cyw43_ioctl encodes a set operation in the low bit.
    enum { WLC_UP = 2, WLC_DOWN = 3 };
    int rc = cyw43_ioctl(&cyw43_state, (WLC_DOWN << 1) | 1, 0, NULL, CYW43_ITF_STA);
    if (rc)
        return rc;
    rc = cyw43_ioctl(&cyw43_state, CYW43_IOCTL_SET_VAR, sizeof(mode), mode, CYW43_ITF_STA);
    int up = cyw43_ioctl(&cyw43_state, (WLC_UP << 1) | 1, 0, NULL, CYW43_ITF_STA);
    if (rc || up)
        return rc ? rc : up;
    wlan.allow_n = allow_n;
    // Power save holds frames for the radio's listen interval: the card's
    // round trips would take up to 200 ms.
    cyw43_wifi_pm(&cyw43_state, CYW43_NONE_PM);
    return 0;
}

static void start_station(void)
{
    cyw43_arch_enable_sta_mode();
    wlan.init_result = set_mode(false);
    if (wlan.raw) {
        struct netif *netif = &cyw43_state.netif[CYW43_ITF_STA];
        dhcp_stop(netif);
        netif_set_addr(netif, IP4_ADDR_ANY4, IP4_ADDR_ANY4, IP4_ADDR_ANY4);
        netif->input = receive_raw;
    }
}

// Raw mode, the 486's network card, unless the console asks for the Pico's
// own DHCP client.
void wlan_init(void)
{
    wlan.raw = true;
    wlan.receiving = true;
    wlan.init_result = cyw43_arch_init();
    if (!wlan.init_result)
        start_station();
}

void wlan_set_receiving(bool receiving)
{
    wlan.receiving = receiving;
    if (!receiving)
        wlan.rx.count = 0;
}

static void clear_station(void)
{
    wlan.ssid[0] = 0;
    memset(wlan.key, 0, sizeof(wlan.key));
    wlan.rx.count = 0;
    wlan.tx.count = 0;
}

void wlan_disconnect(void)
{
    if (wlan.init_result)
        return;
    clear_station();
    cyw43_wifi_leave(&cyw43_state, CYW43_ITF_STA);
}

int wlan_set_raw(bool raw)
{
    if (wlan.init_result)
        return wlan.init_result;
    if (wlan.raw != raw) {
        clear_station();
        wlan.raw = raw;
        cyw43_arch_disable_sta_mode();
        start_station();
    }
    return wlan.init_result;
}

bool wlan_available(void)
{
    return !wlan.init_result;
}

static bool station_up(void)
{
    return netif_is_link_up(&cyw43_state.netif[CYW43_ITF_STA]);
}

// Joined, in raw mode: the 486's card has a link.
bool wlan_link_up(void)
{
    return !wlan.init_result && wlan.raw && station_up();
}

bool wlan_tx_room(void)
{
    return wlan.tx.count < FRAME_SLOTS;
}

int wlan_rssi(void)
{
    int32_t rssi = 0;
    if (wlan.init_result || cyw43_wifi_get_rssi(&cyw43_state, &rssi))
        return 0;
    return rssi;
}

static int join_station(void)
{
    // A full scan and WPA handshake can take several seconds. Bound even
    // attempts that never get a completion event from the radio.
    wlan.retry_at = make_timeout_time_ms(15000);
    const char *key = wlan.key[0] ? wlan.key : NULL;
    return cyw43_arch_wifi_connect_async(wlan.ssid, key,
                       key ? CYW43_AUTH_WPA2_AES_PSK : CYW43_AUTH_OPEN);
}

int wlan_connect(const char *ssid, const char *passphrase, bool allow_n)
{
    if (wlan.init_result)
        return wlan.init_result;
    // BIOS and mailbox replays must not restart a live or pending join.
    if (allow_n == wlan.allow_n && !strcmp(wlan.ssid, ssid) && !strcmp(wlan.key, passphrase)) {
        bool joining = !time_reached(wlan.retry_at) &&
                       cyw43_wifi_link_status(&cyw43_state, CYW43_ITF_STA) == CYW43_LINK_JOIN;
        if (station_up() || joining)
            return 0;
    }
    wlan_disconnect();
    if (allow_n != wlan.allow_n) {
        int rc = set_mode(allow_n);
        if (rc)
            return rc;
    }
    strcpy(wlan.ssid, ssid);
    strcpy(wlan.key, passphrase);
    return join_station();
}

int wlan_scan(void *context, int (*result)(void *, const cyw43_ev_scan_result_t *))
{
    if (wlan.init_result)
        return wlan.init_result;
    cyw43_wifi_scan_options_t options = {0};
    return cyw43_wifi_scan(&cyw43_state, &options, context, result);
}

bool wlan_scanning(void)
{
    return cyw43_wifi_scan_active(&cyw43_state);
}

void wlan_get_status(struct wlan_status *status)
{
    *status = (struct wlan_status) {
        .result = wlan.init_result,
        .raw = wlan.raw,
        .ssid = wlan.ssid,
        .rx_frames = wlan.rx_frames,
        .rx_pending = wlan.rx.count,
        .rx_dropped = wlan.rx_dropped,
        .tx_frames = wlan.tx_frames,
        .tx_pending = wlan.tx.count,
        .tx_failed = wlan.tx_failed,
    };
    if (wlan.init_result)
        return;

    const struct netif *netif = &cyw43_state.netif[CYW43_ITF_STA];
    status->link = cyw43_tcpip_link_status(&cyw43_state, CYW43_ITF_STA);
    memcpy(status->mac, netif->hwaddr, sizeof(status->mac));
    status->address = *netif_ip4_addr(netif);
    status->gateway = *netif_ip4_gw(netif);
}

bool wlan_read(struct wlan_frame *frame)
{
    if (!wlan.rx.count)
        return false;
    const struct wlan_frame *next = &wlan.rx.frames[wlan.rx.head];
    frame->length = next->length;
    memcpy(frame->bytes, next->bytes, next->length);
    queue_pop(&wlan.rx);
    return true;
}

int wlan_send(const uint8_t *bytes, size_t length)
{
    if (length < 14 || length > WLAN_FRAME_SIZE)
        return PICO_ERROR_INVALID_ARG;
    if (!wlan_link_up())
        return PICO_ERROR_INVALID_STATE;
    if (wlan.tx.count == FRAME_SLOTS)
        return PICO_ERROR_RESOURCE_IN_USE;

    struct wlan_frame *frame = queue_back(&wlan.tx);
    frame->length = length;
    memcpy(frame->bytes, bytes, length);
    wlan.tx.count++;
    return PICO_OK;
}

void wlan_poll(void)
{
    if (wlan.init_result)
        return;
    cyw43_arch_poll();
    // CYW43_LINK_JOIN also describes a previously connected station after
    // link loss. Only the netif tells us that a join actually succeeded.
    if (station_up()) {
        wlan.retry_at = nil_time;
    } else if (wlan.ssid[0] && time_reached(wlan.retry_at) && !wlan_scanning() &&
               cyw43_wifi_link_status(&cyw43_state, CYW43_ITF_STA) != CYW43_LINK_BADAUTH) {
        cyw43_wifi_leave(&cyw43_state, CYW43_ITF_STA);
        join_station();
    }
    if (wlan.tx.count) {
        const struct wlan_frame *frame = &wlan.tx.frames[wlan.tx.head];
        if (station_up() &&
            cyw43_send_ethernet(&cyw43_state, CYW43_ITF_STA, frame->length, frame->bytes, false) == 0)
            wlan.tx_frames++;
        else
            wlan.tx_failed++;
        queue_pop(&wlan.tx);
    }
}
