#include "pico/unique_id.h"
#include "pico/usb_reset.h"
#include "pio_jtag.h"
#include "cmd.h"
#include "tusb.h"
#include "usb.h"

enum {
    JTAG_TCK = 15,
    JTAG_TDI = 11,
    JTAG_TDO = 14,
    JTAG_TMS = 10,
    JTAG_UNUSED_RESET = 9, // No reset lines on the TAP. GP9 is unconnected.
};

static pio_jtag_inst_t jtag = {
    .pio = pio0,
    .sm = 0,
    .pin_rst = JTAG_UNUSED_RESET,
    .pin_trst = JTAG_UNUSED_RESET,
};

void fp486_jtag_init(void)
{
    // Upstream DMA uses PIO0 SM0. Reserve it before the WLAN driver starts.
    pio_sm_claim(jtag.pio, jtag.sm);
    init_jtag(&jtag, 1000, JTAG_TCK, JTAG_TDI, JTAG_TDO, JTAG_TMS,
              JTAG_UNUSED_RESET, JTAG_UNUSED_RESET);
}

// The upstream DMA wait calls this hook. TinyUSB invokes the command handler
// from its receive callback, so the wait must leave USB dispatch to TinyUSB.
void jtag_task(void)
{
}

void tud_vendor_rx_cb(uint8_t interface, const uint8_t *buffer, uint16_t length)
{
    (void)buffer;
    (void)length;
    uint8_t rx[64];
    uint8_t tx[64];
    uint32_t count = tud_vendor_n_read(interface, rx, sizeof(rx));
    cmd_handle(&jtag, rx, count, tx);
}

enum {
    ITF_DIRTYJTAG,
    ITF_CDC,
    ITF_CDC_DATA,
    ITF_RESET = PICO_USB_RESET_MS_OS_20_DESCRIPTOR_ITF,
    ITF_SERIAL = ITF_RESET + 1,
    ITF_COUNT = ITF_SERIAL + 2 * (FP486_SERIAL_PORTS + 1),
};

enum {
    STR_LANGUAGE,
    STR_PRODUCT,
    STR_SERIAL,
    STR_DIRTYJTAG,
    STR_CDC,
    STR_RESET,
    STR_SERIAL_PORT,
};

static const tusb_desc_device_t device_descriptor = {
    .bLength = sizeof(tusb_desc_device_t),
    .bDescriptorType = TUSB_DESC_DEVICE,
    .bcdUSB = 0x0210,
    .bDeviceClass = TUSB_CLASS_MISC,
    .bDeviceSubClass = MISC_SUBCLASS_COMMON,
    .bDeviceProtocol = MISC_PROTOCOL_IAD,
    .bMaxPacketSize0 = CFG_TUD_ENDPOINT0_SIZE,
    .idVendor = 0x1209,
    .idProduct = 0xc0ca,
    .bcdDevice = 0x0100,
    .iProduct = STR_PRODUCT,
    .iSerialNumber = STR_SERIAL,
    .bNumConfigurations = 1,
};

#define CONFIG_DESC_LEN (TUD_CONFIG_DESC_LEN + TUD_VENDOR_DESC_LEN + \
                         CFG_TUD_CDC * TUD_CDC_DESC_LEN + TUD_RPI_RESET_DESC_LEN)

#define SERIAL_DESCRIPTOR(index) \
    TUD_CDC_DESCRIPTOR(ITF_SERIAL + 2 * (index), STR_SERIAL_PORT + (index), \
                       0x85 + 2 * (index), 8, 0x06 + 2 * (index), 0x86 + 2 * (index), 64)

static const uint8_t config_descriptor[] = {
    TUD_CONFIG_DESCRIPTOR(1, ITF_COUNT, 0, CONFIG_DESC_LEN, 0, 250),
    TUD_VENDOR_DESCRIPTOR(ITF_DIRTYJTAG, STR_DIRTYJTAG, 0x01, 0x82, 64),
    TUD_CDC_DESCRIPTOR(ITF_CDC, STR_CDC, 0x83, 8, 0x04, 0x84, 64),
    TUD_RPI_RESET_DESCRIPTOR(ITF_RESET, STR_RESET),
#if FP486_SERIAL_PORTS >= 1
    SERIAL_DESCRIPTOR(0),
#endif
#if FP486_SERIAL_PORTS >= 2
    SERIAL_DESCRIPTOR(1),
#endif
#if FP486_SERIAL_PORTS >= 3
    SERIAL_DESCRIPTOR(2),
#endif
    SERIAL_DESCRIPTOR(FP486_SERIAL_PORTS),
};

const uint8_t *tud_descriptor_device_cb(void)
{
    return (const uint8_t *)&device_descriptor;
}

const uint8_t *tud_descriptor_configuration_cb(uint8_t index)
{
    (void)index;
    return config_descriptor;
}

const uint16_t *tud_descriptor_string_cb(uint8_t index, uint16_t langid)
{
    (void)langid;
    static uint16_t descriptor[32];
    char serial[PICO_UNIQUE_BOARD_ID_SIZE_BYTES * 2 + 1];
    const char *strings[] = {
        [STR_PRODUCT] = "FP-486 Pico",
        [STR_SERIAL] = serial,
        [STR_DIRTYJTAG] = "DirtyJTAG",
        [STR_CDC] = "FP-486 Console",
        [STR_RESET] = "Reset",
#if FP486_SERIAL_PORTS >= 1
        [STR_SERIAL_PORT] = "FP-486 COM1",
#endif
#if FP486_SERIAL_PORTS >= 2
        [STR_SERIAL_PORT + 1] = "FP-486 COM2",
#endif
#if FP486_SERIAL_PORTS >= 3
        [STR_SERIAL_PORT + 2] = "FP-486 COM3",
#endif
        [STR_SERIAL_PORT + FP486_SERIAL_PORTS] = "FP-486 BIOS Console",
    };

    size_t len = 1;
    if (index == STR_LANGUAGE) {
        descriptor[1] = 0x0409;
    } else {
        if (index >= TU_ARRAY_SIZE(strings))
            return NULL;
        if (index == STR_SERIAL)
            pico_get_unique_board_id_string(serial, sizeof(serial));
        const char *str = strings[index];
        for (len = 0; str[len]; ++len)
            descriptor[len + 1] = (uint8_t)str[len];
    }
    descriptor[0] = (TUSB_DESC_STRING << 8) | (2 * len + 2);
    return descriptor;
}
