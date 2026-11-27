#include <stdio.h>

#include "hardware/pio.h"
#include "host/hcd.h"
#include "pio_usb.h"
#include "tusb.h"
#include "usb.h"

enum {
    USB_A0_DP = 21,
    USB_A1_DP = 27,
    USB_A0_RHPORT = 1,
};

void fp486_usb_host_init(void)
{
    pio_usb_configuration_t config = PIO_USB_DEFAULT_CONFIG;
    config.pin_dp = USB_A0_DP;
    config.pinout = PIO_USB_PINOUT_DMDP;
    config.pio_tx_num = pio_get_index(pio1);
    config.pio_rx_num = pio_get_index(pio1);
    const tusb_rhport_init_t host = {
        .role = TUSB_ROLE_HOST,
        .speed = TUSB_SPEED_FULL,
    };
    tuh_configure(USB_A0_RHPORT, TUH_CFGID_RPI_PIO_USB_CONFIGURATION, &config);
    tusb_init(USB_A0_RHPORT, &host);
    pio_usb_host_add_port(USB_A1_DP, PIO_USB_PINOUT_DMDP);
}

void fp486_usb_host_status(void)
{
    bool found = false;
    for (uint8_t addr = 1; addr <= CFG_TUH_DEVICE_MAX; ++addr) {
        if (!tuh_mounted(addr))
            continue;
        uint16_t vid, pid;
        hcd_devtree_info_t info;
        tuh_vid_pid_get(addr, &vid, &pid);
        hcd_devtree_get_info(addr, &info);
        printf("USB-A%u: %04x:%04x (%s speed)\n",
               (unsigned)(info.rhport - USB_A0_RHPORT), vid, pid,
               info.speed == TUSB_SPEED_LOW ? "low" : "full");
        found = true;
    }
    if (!found)
        puts("No devices enumerated on USB-A.");
}
