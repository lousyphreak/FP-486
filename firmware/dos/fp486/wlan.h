#ifndef FP486_WLAN_H
#define FP486_WLAN_H

/* The WLAN behind the network card (wlan.c). */
enum { W_OFF, W_JOINING, W_CONNECTED, W_NO_NETWORK, W_BAD_AUTH, W_FAILED, W_UNAVAILABLE };
struct wlan_info {
    unsigned state;          /* W_... */
    int rssi;                /* dBm, while connected */
    int allow_n;             /* b/g/n instead of b/g */
    u8 mac[6];
    char ssid[33];           /* the network asked for */
    u32 rx, rx_dropped, tx, tx_failed;
    unsigned nic_base, nic_irq;  /* the card's I/O block (0: none) and IRQ */
};
struct wlan_network {
    int rssi;
    unsigned channel;
    const char *security;
    char ssid[33];
};
int wlan_present(void);
/* 0, or -1 when the Pico does not answer within ticks. */
int wlan_query(struct wlan_info *w, u32 ticks);
/* Networks in range, strongest first: the count, or -1. */
int wlan_scan(struct wlan_network *networks, int max);
const char *wlan_state_name(unsigned state);
/* The network card's I/O base (0: none) and IRQ. */
unsigned wlan_nic(unsigned *irq);

#endif
