#ifndef FP486_WLAN_H
#define FP486_WLAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "lwip/ip4_addr.h"
#include "pico/cyw43_arch.h"

enum { WLAN_FRAME_SIZE = 1536 };

struct wlan_frame {
    size_t length;
    uint8_t bytes[WLAN_FRAME_SIZE];
};

struct wlan_status {
    int result;
    int link;
    bool raw;
    uint8_t mac[6];
    ip4_addr_t address, gateway;
    unsigned rx_frames, rx_pending, rx_dropped;
    unsigned tx_frames, tx_pending, tx_failed;
};

void wlan_init(void);
void wlan_poll(void);
int wlan_connect(const char *ssid, const char *passphrase, bool allow_n);
void wlan_disconnect(void);
bool wlan_allows_n(void);
bool wlan_available(void);
bool wlan_link_up(void);
bool wlan_tx_room(void);
int wlan_join_status(void);
int wlan_rssi(void);
int wlan_set_raw(bool raw);
int wlan_scan(void *context, int (*result)(void *, const cyw43_ev_scan_result_t *));
bool wlan_scanning(void);
void wlan_get_status(struct wlan_status *status);
bool wlan_read(struct wlan_frame *frame);
// Whether received frames are queued (and counted as dropped when the queue
// is full). Off, they are discarded and the queue is emptied.
void wlan_set_receiving(bool receiving);
int wlan_send(const uint8_t *bytes, size_t length);

#endif
