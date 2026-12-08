#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static libusb_device_handle *device;

static void transfer(unsigned char endpoint, uint8_t *bytes, int length)
{
    int transferred = 0;
    int result = libusb_bulk_transfer(device, endpoint, bytes, length, &transferred, 1000);
    if (result != 0 || transferred != length) {
        fprintf(stderr, "DirtyJTAG endpoint %02x: %s (%d of %d bytes)\n",
                endpoint, libusb_error_name(result), transferred, length);
        exit(1);
    }
}

static unsigned clock_bits(unsigned tms, unsigned tdi, unsigned count, int sample)
{
    uint8_t command[] = {sample ? 0x86 : 0x06, (tms << 4) | (tdi << 2), count};
    transfer(0x01, command, sizeof command);
    uint8_t reply = 0;
    if (sample)
        transfer(0x82, &reply, 1);
    return reply != 0;
}

static void reset_tap(void)
{
    clock_bits(1, 0, 6, 0);
    clock_bits(0, 0, 1, 0);
}

static void select_instruction(unsigned instruction)
{
    clock_bits(1, 0, 2, 0);
    clock_bits(0, 0, 2, 0);
    for (unsigned bit = 0; bit < 6; ++bit)
        clock_bits(bit == 5, (instruction >> bit) & 1, 1, 0);
    clock_bits(1, 0, 1, 0);
    clock_bits(0, 0, 1, 0);
}

static void read_register(uint32_t *words, unsigned count)
{
    clock_bits(1, 0, 1, 0);
    clock_bits(0, 0, 2, 0);
    for (unsigned bit = 0; bit < 32 * count; ++bit)
        words[bit / 32] |= clock_bits(bit == 32 * count - 1, 0, 1, 1) << (bit % 32);
    clock_bits(1, 0, 1, 0);
    clock_bits(0, 0, 1, 0);
}


static void write_register(uint32_t word)
{
    clock_bits(1, 0, 1, 0);
    clock_bits(0, 0, 2, 0);
    for (unsigned bit = 0; bit < 32; ++bit)
        clock_bits(bit == 31, (word >> bit) & 1, 1, 0);
    clock_bits(1, 0, 1, 0);
    clock_bits(0, 0, 1, 0);
}

int main(int argc, char **argv)
{
    if (argc != 1 && argc != 4 && argc != 5) {
        fprintf(stderr, "Usage: %s [period_ticks sample_delay frame_pairs [tx_phase]]\n", argv[0]);
        return 2;
    }

    libusb_context *context;
    if (libusb_init(&context) < 0)
        return 1;
    device = libusb_open_device_with_vid_pid(context, 0x1209, 0xc0ca);
    if (!device || libusb_claim_interface(device, 0) != 0) {
        fputs("Unable to open the Pico DirtyJTAG interface\n", stderr);
        return 1;
    }

    reset_tap();
    uint32_t words[8] = {0};
    if (argc > 1) {
        uint32_t period = strtoul(argv[1], NULL, 0);
        uint32_t phase = strtoul(argv[2], NULL, 0);
        uint32_t count = strtoul(argv[3], NULL, 0);
        uint32_t tx_phase = argc == 5 ? strtoul(argv[4], NULL, 0) : 1;
        select_instruction(3);
        write_register((tx_phase << 30) | (count << 12) | (phase << 8) | period);
    } else {
        select_instruction(2);
        read_register(words, 8);
        printf("magic=%08x flags=%08x pairs=%u errors=%u target=%u frames=%u cycles=%llu\n",
               words[0], words[1], words[2], words[3], words[4], words[5],
               (unsigned long long)(((uint64_t)words[7] << 32) | words[6]));
    }
    reset_tap();
    libusb_release_interface(device, 0);
    libusb_close(device);
    libusb_exit(context);
    return words[0] == 0x46504c4b || argc > 1 ? 0 : 1;
}
