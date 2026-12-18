#ifndef FP486_NET_H
#define FP486_NET_H

#include <stddef.h>
#include <stdint.h>

// The 486's network card behind the mailbox (docs/pico-link.md): Ethernet
// frames between the FPGA's RTL8029 and the WLAN station, and the WLAN
// commands FP486.EXE and the BIOS send. The 486 supplies the network
// on each connect. The Pico retains it in RAM for automatic retries.
enum {
    // A reply's packet: four header bytes and at most one Ethernet frame.
    NET_PACKET_BYTES = 4 + 1514,
    // The longest request or reply on the link: the mailbox, a packet
    // padded to a word, and a word of ones.
    NET_LINK_BYTES = 256 + ((NET_PACKET_BYTES + 3) & ~3) + 4,
};

void net_reset(void);
// Takes a request of request_bytes and adds to a reply its network fields
// and packet; returns the bytes after the mailbox.
size_t net_service(const uint8_t *request, size_t request_bytes, uint8_t *reply);
// Runs a command outside the link's turn: joining and scanning take time.
void net_poll(void);

#endif
