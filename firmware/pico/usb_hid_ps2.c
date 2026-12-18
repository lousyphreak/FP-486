#include "usb_hid_ps2.h"

#include <string.h>

#include "hardware/structs/powman.h"
#include "pico/error.h"
#include "pico/time.h"
#include "tusb.h"

enum { ACK = 0xfa, RESEND = 0xfe, BAT_OK = 0xaa, MAX_KEY_BYTES = 8 };

struct hid_endpoint {
    uint8_t address, interface;
};

static struct {
    struct hid_endpoint endpoint;
    hid_keyboard_report_t current, reported;
    absolute_time_t repeat_at;
    uint8_t parameter, typematic, repeat_key;
    uint8_t leds, led_report;
    bool scanning, led_dirty, led_pending;
} keyboard;

static struct {
    struct hid_endpoint endpoint;
    absolute_time_t report_at;
    int x, y;
    uint8_t buttons, reported_buttons;
    uint8_t parameter, sample_rate, resolution;
    bool reporting, remote, scaling, wrap;
} mouse;

// Extended set 2 codes keep their E0 prefix in the high byte.
static const uint16_t set2[256] = {
    [HID_KEY_A] = 0x1c, 0x32, 0x21, 0x23, 0x24, 0x2b, 0x34, 0x33, 0x43,
    0x3b, 0x42, 0x4b, 0x3a, 0x31, 0x44, 0x4d, 0x15, 0x2d,
    0x1b, 0x2c, 0x3c, 0x2a, 0x1d, 0x22, 0x35, 0x1a,
    [HID_KEY_1] = 0x16, 0x1e, 0x26, 0x25, 0x2e, 0x36, 0x3d, 0x3e, 0x46, 0x45,
    [HID_KEY_ENTER] = 0x5a, 0x76, 0x66, 0x0d, 0x29, 0x4e, 0x55, 0x54, 0x5b,
    0x5d, 0x5d, 0x4c, 0x52, 0x0e, 0x41, 0x49, 0x4a, 0x58,
    [HID_KEY_F1] = 0x05, 0x06, 0x04, 0x0c, 0x03, 0x0b, 0x83, 0x0a,
    0x01, 0x09, 0x78, 0x07,
    [HID_KEY_SCROLL_LOCK] = 0x7e,
    [HID_KEY_INSERT] = 0xe070, 0xe06c, 0xe07d, 0xe071, 0xe069, 0xe07a,
    0xe074, 0xe06b, 0xe072, 0xe075,
    [HID_KEY_NUM_LOCK] = 0x77, 0xe04a, 0x7c, 0x7b, 0x79, 0xe05a,
    0x69, 0x72, 0x7a, 0x6b, 0x73, 0x74, 0x6c, 0x75, 0x7d, 0x70, 0x71,
    [HID_KEY_EUROPE_2] = 0x61,
    [HID_KEY_APPLICATION] = 0xe02f,
    [HID_KEY_CONTROL_LEFT] = 0x14, 0x12, 0x11, 0xe01f,
    0xe014, 0x59, 0xe011, 0xe027,
};

static size_t key_bytes(uint8_t *out, uint8_t key, bool down)
{
    if (key == HID_KEY_PAUSE) {
        const uint8_t pause[] = {0xe1, 0x14, 0x77, 0xe1, 0xf0, 0x14, 0xf0, 0x77};
        if (!down)
            return 0;
        memcpy(out, pause, sizeof(pause));
        return sizeof(pause);
    }
    if (key == HID_KEY_PRINT_SCREEN) {
        const uint8_t make[] = {0xe0, 0x12, 0xe0, 0x7c};
        const uint8_t release[] = {0xe0, 0xf0, 0x7c, 0xe0, 0xf0, 0x12};
        size_t size = down ? sizeof(make) : sizeof(release);
        memcpy(out, down ? make : release, size);
        return size;
    }

    uint16_t code = set2[key];
    if (!code)
        return 0;
    size_t size = 0;
    if (code >> 8)
        out[size++] = (uint8_t)(code >> 8);
    if (!down)
        out[size++] = 0xf0;
    out[size++] = (uint8_t)code;
    return size;
}

static bool has_key(const hid_keyboard_report_t *report, uint8_t key)
{
    return memchr(report->keycode, key, sizeof(report->keycode)) != NULL;
}

static bool keyboard_changes(void)
{
    const hid_keyboard_report_t *current = &keyboard.current;
    const hid_keyboard_report_t *reported = &keyboard.reported;
    if (!memcmp(current, reported, sizeof(*current)))
        return true;

    // A boot report can change six keys and eight modifiers at once.
    uint8_t bytes[64];
    size_t count = 0;
    uint8_t repeat = keyboard.repeat_key;

    for (size_t i = 0; i < sizeof(reported->keycode); ++i) {
        uint8_t key = reported->keycode[i];
        if (key && !has_key(current, key)) {
            count += key_bytes(bytes + count, key, false);
            if (repeat == key)
                repeat = 0;
        }
    }
    uint8_t changed = current->modifier ^ reported->modifier;
    for (unsigned i = 0; i < 8; ++i)
        if (changed & (1u << i))
            count += key_bytes(bytes + count, HID_KEY_CONTROL_LEFT + i,
                               current->modifier & (1u << i));

    bool new_repeat = false;
    for (size_t i = 0; i < sizeof(current->keycode); ++i) {
        uint8_t key = current->keycode[i];
        if (key && !has_key(reported, key)) {
            count += key_bytes(bytes + count, key, true);
            if (set2[key] && key != HID_KEY_CAPS_LOCK && key != HID_KEY_SCROLL_LOCK &&
                key != HID_KEY_NUM_LOCK) {
                repeat = key;
                new_repeat = true;
            }
        }
    }
    if (!ps2_queue_usb(PS2_KEYBOARD, bytes, count))
        return false;

    keyboard.reported = *current;
    keyboard.repeat_key = repeat;
    if (new_repeat)
        keyboard.repeat_at = make_timeout_time_ms(250 * (1 + ((keyboard.typematic >> 5) & 3)));
    return true;
}

static void keyboard_repeat(void)
{
    if (!keyboard.repeat_key || !time_reached(keyboard.repeat_at))
        return;
    uint8_t bytes[MAX_KEY_BYTES];
    size_t count = key_bytes(bytes, keyboard.repeat_key, true);
    if (ps2_queue_usb(PS2_KEYBOARD, bytes, count)) {
        unsigned period = (8 + (keyboard.typematic & 7)) << ((keyboard.typematic >> 3) & 3);
        keyboard.repeat_at = make_timeout_time_us((period * 1000000u) / 240u);
    }
}

static void keyboard_defaults(bool scanning)
{
    keyboard.parameter = 0;
    keyboard.typematic = 0x2b;
    keyboard.repeat_key = 0;
    keyboard.scanning = scanning;
}

static size_t keyboard_command(uint8_t byte, uint8_t *reply)
{
    reply[0] = ACK;
    if (keyboard.parameter) {
        switch (keyboard.parameter) {
        case 0xed:
            // PS/2 orders Scroll, Num, Caps. The HID report orders Num, Caps, Scroll.
            keyboard.leds = ((byte >> 1) & 3) | ((byte & 1) << 2);
            keyboard.led_dirty = true;
            break;
        case 0xf0:
            if (byte == 0) {
                keyboard.parameter = 0;
                reply[1] = 2;
                return 2;
            }
            if (byte != 2) {
                reply[0] = RESEND;
                return 1;
            }
            break;
        case 0xf3:
            keyboard.typematic = byte;
            break;
        }
        keyboard.parameter = 0;
        return 1;
    }

    switch (byte) {
    case 0xed:
    case 0xf0:
    case 0xf3:
        keyboard.parameter = byte;
        break;
    case 0xee:
        reply[0] = 0xee;
        break;
    case 0xf2:
        reply[1] = 0xab;
        reply[2] = 0x83;
        return 3;
    case 0xf4:
        keyboard.scanning = true;
        break;
    case 0xf5:
        keyboard_defaults(false);
        break;
    case 0xf6:
        keyboard_defaults(true);
        break;
    case 0xfe:
        reply[0] = ps2_last_byte(PS2_KEYBOARD);
        break;
    case 0xff:
        keyboard_defaults(true);
        keyboard.reported = (hid_keyboard_report_t){0};
        keyboard.leds = 0;
        keyboard.led_dirty = true;
        reply[1] = BAT_OK;
        return 2;
    default:
        reply[0] = RESEND;
        break;
    }
    return 1;
}

static int scale_mouse_axis(int delta)
{
    const int scaled[] = {0, 1, 1, 3, 6, 9};
    int magnitude = delta < 0 ? -delta : delta;
    int value = magnitude < 6 ? scaled[magnitude] : magnitude * 2;
    return delta < 0 ? -value : value;
}

static int clamp_axis(int value, int minimum, int maximum)
{
    if (value < minimum)
        return minimum;
    return value > maximum ? maximum : value;
}

void ps2_mouse_packet(uint8_t data[3], int x, int y, uint8_t buttons)
{
    data[0] = 8 | buttons | ((x < 0) << 4) | ((y < 0) << 5) |
              ((x < -256 || x > 255) << 6) | ((y < -256 || y > 255) << 7);
    data[1] = (uint8_t)clamp_axis(x, -256, 255);
    data[2] = (uint8_t)clamp_axis(y, -256, 255);
}

static void mouse_packet(uint8_t data[3])
{
    // Keep fractional counts when DOS selects fewer counts per mm than the default.
    int x = mouse.x / 4;
    int y = mouse.y / 4;
    if (mouse.scaling) {
        x = scale_mouse_axis(x);
        y = scale_mouse_axis(y);
    }
    ps2_mouse_packet(data, x, y, mouse.buttons);
}

static void mouse_reported(void)
{
    mouse.x %= 4;
    mouse.y %= 4;
    mouse.reported_buttons = mouse.buttons;
    mouse.report_at = make_timeout_time_us(1000000u / mouse.sample_rate);
}

static void mouse_defaults(void)
{
    mouse.parameter = 0;
    mouse.sample_rate = 100;
    mouse.resolution = 2;
    mouse.reporting = false;
    mouse.remote = false;
    mouse.scaling = false;
    mouse.wrap = false;
    mouse.x = mouse.y = 0;
    mouse_reported();
}

// The 486 sets its mouse up once, and not again when the mouse is plugged
// back in or the Pico restarts. Its settings stay in a register that only
// a power cycle clears: firmware loading wipes the RAM.
static io_rw_32 *const kept_mouse = &powman_hw->scratch[0];
enum { KEPT = 0x486 };

static void mouse_keep(void)
{
    const uint16_t settings = mouse.reporting | mouse.remote << 1 | mouse.scaling << 2 |
                              mouse.resolution << 3 | mouse.sample_rate << 8;
    *kept_mouse = (uint32_t)KEPT << 16 | settings;
}

// Carry on as the 486 set the mouse up, if it did.
static bool mouse_restore(void)
{
    const uint32_t kept = *kept_mouse;
    const unsigned sample_rate = (kept >> 8) & 0xff;
    if (kept >> 16 != KEPT || !(kept & 1) || !sample_rate)
        return false;
    mouse.reporting = true;
    mouse.remote = (kept & 2) != 0;
    mouse.scaling = (kept & 4) != 0;
    mouse.resolution = (kept >> 3) & 3;
    mouse.sample_rate = sample_rate;
    mouse_reported();
    return true;
}

static size_t mouse_command(uint8_t byte, uint8_t *reply)
{
    reply[0] = ACK;
    if (mouse.wrap && byte != 0xec && byte != 0xff) {
        reply[0] = byte;
        return 1;
    }
    if (mouse.parameter) {
        if (mouse.parameter == 0xe8 && byte <= 3)
            mouse.resolution = byte;
        else if (mouse.parameter == 0xf3 &&
                 (byte == 10 || byte == 20 || byte == 40 || byte == 60 ||
                  byte == 80 || byte == 100 || byte == 200))
            mouse.sample_rate = byte;
        else {
            reply[0] = RESEND;
            return 1;
        }
        mouse.parameter = 0;
        mouse.x = mouse.y = 0;
        mouse_reported();
        return 1;
    }

    switch (byte) {
    case 0xe6:
        mouse.scaling = false;
        break;
    case 0xe7:
        mouse.scaling = true;
        break;
    case 0xe8:
    case 0xf3:
        mouse.parameter = byte;
        break;
    case 0xe9:
        // Status replies put left/right at bits 2/0 instead of bits 0/1.
        reply[1] = ((mouse.buttons & 1) << 2) | ((mouse.buttons & 2) >> 1) |
                   ((mouse.buttons & 4) >> 1) | (mouse.scaling << 4) |
                   (mouse.reporting << 5) | (mouse.remote << 6);
        reply[2] = mouse.resolution;
        reply[3] = mouse.sample_rate;
        return 4;
    case 0xea:
        mouse.remote = false;
        break;
    case 0xeb:
        mouse_packet(reply + 1);
        mouse_reported();
        return 4;
    case 0xec:
        mouse.wrap = false;
        break;
    case 0xee:
        mouse.wrap = true;
        break;
    case 0xf0:
        mouse.remote = true;
        break;
    case 0xf2:
        reply[1] = 0;
        return 2;
    case 0xf4:
        mouse.reporting = true;
        mouse.x = mouse.y = 0;
        mouse_reported();
        break;
    case 0xf5:
        mouse.reporting = false;
        break;
    case 0xf6:
        mouse_defaults();
        break;
    case 0xfe:
        reply[0] = ps2_last_byte(PS2_MOUSE);
        break;
    case 0xff:
        mouse_defaults();
        reply[1] = BAT_OK;
        reply[2] = 0;
        return 3;
    default:
        reply[0] = RESEND;
        break;
    }
    return 1;
}

int usb_hid_ps2_command(enum ps2_device device, uint8_t byte)
{
    const struct hid_endpoint *endpoint = device == PS2_KEYBOARD ? &keyboard.endpoint : &mouse.endpoint;
    if (!endpoint->address)
        return PICO_ERROR_IO;

    uint8_t reply[4];
    size_t size = device == PS2_KEYBOARD ? keyboard_command(byte, reply) : mouse_command(byte, reply);
    if (device == PS2_MOUSE)
        mouse_keep();
    ps2_queue_usb(device, reply, size);
    return PICO_OK;
}

void usb_hid_ps2_poll(void)
{
    const struct hid_endpoint kbd = keyboard.endpoint, m = mouse.endpoint;
    if (kbd.address) {
        if (!keyboard.scanning || keyboard_changes()) {
            if (keyboard.scanning)
                keyboard_repeat();
            if (tuh_hid_receive_ready(kbd.address, kbd.interface))
                tuh_hid_receive_report(kbd.address, kbd.interface);
        }
        if (keyboard.led_dirty && !keyboard.led_pending) {
            keyboard.led_report = keyboard.leds;
            if (tuh_hid_set_report(kbd.address, kbd.interface, 0, HID_REPORT_TYPE_OUTPUT,
                                   &keyboard.led_report, sizeof(keyboard.led_report))) {
                keyboard.led_pending = true;
                keyboard.led_dirty = false;
            }
        }
    } else if (ps2_uses_usb(PS2_KEYBOARD) && keyboard_changes()) {
        ps2_select_usb(PS2_KEYBOARD, false);
    }

    if (!ps2_uses_usb(PS2_MOUSE))
        return;

    if ((!m.address || (mouse.reporting && !mouse.remote && !mouse.wrap &&
                        time_reached(mouse.report_at))) &&
        (mouse.x / 4 || mouse.y / 4 || mouse.buttons != mouse.reported_buttons)) {
        uint8_t packet[3];
        mouse_packet(packet);
        if (!ps2_queue_usb(PS2_MOUSE, packet, sizeof(packet)))
            return;
        mouse_reported();
    }

    if (m.address) {
        if (tuh_hid_receive_ready(m.address, m.interface))
            tuh_hid_receive_report(m.address, m.interface);
    } else {
        ps2_select_usb(PS2_MOUSE, false);
    }
}

static bool matches(struct hid_endpoint endpoint, uint8_t address, uint8_t interface)
{
    return endpoint.address == address && endpoint.interface == interface;
}

void tuh_hid_mount_cb(uint8_t address, uint8_t interface, const uint8_t *descriptor, uint16_t length)
{
    (void)descriptor;
    (void)length;
    struct hid_endpoint endpoint = {address, interface};
    uint8_t protocol = tuh_hid_interface_protocol(address, interface);
    if (protocol == HID_ITF_PROTOCOL_KEYBOARD && !ps2_uses_usb(PS2_KEYBOARD)) {
        keyboard.endpoint = endpoint;
        keyboard_defaults(true);
        keyboard.leds = 0;
        keyboard.led_dirty = true;
        keyboard.led_pending = false;
        ps2_select_usb(PS2_KEYBOARD, true);
        const uint8_t bat = BAT_OK;
        ps2_queue_usb(PS2_KEYBOARD, &bat, 1);
    } else if (protocol == HID_ITF_PROTOCOL_MOUSE && !ps2_uses_usb(PS2_MOUSE)) {
        mouse.endpoint = endpoint;
        mouse_defaults();
        ps2_select_usb(PS2_MOUSE, true);
        if (!mouse_restore()) {
            const uint8_t bat[] = {BAT_OK, 0};
            ps2_queue_usb(PS2_MOUSE, bat, sizeof(bat));
        }
    }
}

void tuh_hid_umount_cb(uint8_t address, uint8_t interface)
{
    if (matches(keyboard.endpoint, address, interface)) {
        keyboard.endpoint.address = 0;
        keyboard.current = (hid_keyboard_report_t){0};
    } else if (matches(mouse.endpoint, address, interface)) {
        mouse.endpoint.address = 0;
        mouse.buttons = 0;
        mouse.x = 0;
        mouse.y = 0;
    }
}

void tuh_hid_report_received_cb(uint8_t address, uint8_t interface, const uint8_t *report,
                                uint16_t length)
{
    if (matches(keyboard.endpoint, address, interface) && length >= sizeof(hid_keyboard_report_t)) {
        hid_keyboard_report_t keys;
        memcpy(&keys, report, sizeof(keys));
        for (size_t i = 0; i < sizeof(keys.keycode); ++i) {
            if (keys.keycode[i] && keys.keycode[i] < HID_KEY_A)
                return; // HID rollover and error usages do not replace the held keys.
            if (memchr(keys.keycode, keys.keycode[i], i))
                keys.keycode[i] = 0;
        }
        keyboard.current = keys;
    } else if (matches(mouse.endpoint, address, interface) && length >= 3) {
        mouse.buttons = report[0] & 7;
        if (mouse.remote || mouse.reporting) {
            int counts = 1 << mouse.resolution;
            mouse.x = clamp_axis(mouse.x + (int8_t)report[1] * counts, -4096, 4095);
            mouse.y = clamp_axis(mouse.y - (int8_t)report[2] * counts, -4096, 4095);
        }
    }
}

void tuh_hid_set_report_complete_cb(uint8_t address, uint8_t interface, uint8_t report_id,
                                    uint8_t report_type, uint16_t length)
{
    (void)report_id;
    (void)report_type;
    (void)length;
    if (matches(keyboard.endpoint, address, interface))
        keyboard.led_pending = false;
}
