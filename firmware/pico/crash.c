#include "crash.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include "hardware/exception.h"
#include "hardware/irq.h"
#include "hardware/structs/powman.h"
#include "hardware/structs/scb.h"
#include "hardware/sync.h"
#include "hardware/timer.h"
#include "hardware/watchdog.h"
#include "pico/platform.h"

enum {
    MAGIC = 0x46504352,
    CHECK_US = 100 * 1000,
    // The radio's firmware upload and the slowest console command take less.
    HANG_US = 5 * 1000 * 1000,
    // For a hang with interrupts off, which the check cannot see.
    WATCHDOG_MS = 8000,
};

struct crash {
    uint32_t magic, count, uptime_ms;
    uint32_t pc, lr, psr, cfsr, bfar;
    bool restarting;
    char text[80];
};

static struct crash __uninitialized_ram(last);

// Why the chip says it started, for a restart that left no record.
static uint32_t boot_reason, boot_scratch, boot_chip_reset;
static uint check_alarm;
static volatile uint32_t alive_us;

static void __attribute__((noreturn)) restart(void)
{
    last.uptime_ms = time_us_64() / 1000;
    last.restarting = true;
    last.count++;
    watchdog_reboot(0, 0, 0);
    while (true)
        tight_loop_contents();
}

static void keep_frame(const uint32_t *frame)
{
    last.lr = frame[5];
    last.pc = frame[6];
    last.psr = frame[7];
    last.cfsr = scb_hw->cfsr;
    last.bfar = scb_hw->bfar;
}

static void __used fault(const uint32_t *frame)
{
    keep_frame(frame);
    strcpy(last.text, "fault");
    restart();
}

static void __attribute__((naked)) fault_handler(void)
{
    __asm volatile("tst lr, #4\n"
                   "ite eq\n"
                   "mrseq r0, msp\n"
                   "mrsne r0, psp\n"
                   "b fault\n");
}

static void __used check(const uint32_t *frame)
{
    hw_clear_bits(&timer_hw->intr, 1u << check_alarm);
    timer_hw->alarm[check_alarm] = time_us_32() + CHECK_US;
    if (time_us_32() - alive_us < HANG_US)
        return;
    // Whatever this interrupted is what hangs.
    keep_frame(frame);
    strcpy(last.text, "hang");
    restart();
}

static void __attribute__((naked)) check_handler(void)
{
    __asm volatile("mov r0, sp\n"
                   "b check\n");
}

// Replaces the SDK's panic(), which stops the Pico for good.
void __attribute__((noreturn)) fp486_panic(const char *format, ...)
{
    last.pc = (uint32_t)__builtin_return_address(0);
    last.lr = last.psr = last.cfsr = last.bfar = 0;
    strcpy(last.text, "panic: ");
    size_t used = strlen(last.text);
    va_list args;
    va_start(args, format);
    if (format)
        vsnprintf(last.text + used, sizeof(last.text) - used, format, args);
    va_end(args);
    restart();
}

void crash_watch_start(void)
{
    boot_reason = watchdog_hw->reason;
    boot_scratch = watchdog_hw->scratch[4];
    boot_chip_reset = powman_hw->chip_reset;
    // The watchdog also makes every restart by software.
    if (last.magic != MAGIC || !watchdog_hw->reason) {
        memset(&last, 0, sizeof(last));
        last.magic = MAGIC;
    } else if (!last.restarting) {
        last.pc = last.lr = last.psr = last.cfsr = last.bfar = 0;
        last.uptime_ms = 0;
        last.count++;
        strcpy(last.text, watchdog_enable_caused_reboot() ? "hang with interrupts off" : "restart by something else");
    }
    last.restarting = false;
    last.text[sizeof(last.text) - 1] = '\0';

    exception_set_exclusive_handler(HARDFAULT_EXCEPTION, fault_handler);
    check_alarm = hardware_alarm_claim_unused(true);
    uint irq = hardware_alarm_get_irq_num(check_alarm);
    irq_set_exclusive_handler(irq, check_handler);
    irq_set_priority(irq, PICO_HIGHEST_IRQ_PRIORITY);
    irq_set_enabled(irq, true);
    crash_alive();
    hw_set_bits(&timer_hw->inte, 1u << check_alarm);
    timer_hw->alarm[check_alarm] = time_us_32() + CHECK_US;
    watchdog_enable(WATCHDOG_MS, true);
}

void crash_alive(void)
{
    alive_us = time_us_32();
    watchdog_update();
}

void crash_print(void)
{
    printf("Up %lu s. Started by reason=%lx scratch=%08lx chip_reset=%08lx.\n",
           (unsigned long)(time_us_64() / 1000000), (unsigned long)boot_reason,
           (unsigned long)boot_scratch, (unsigned long)boot_chip_reset);
    if (!last.count) {
        puts("No crash since power-on.");
        return;
    }
    printf("%lu since power-on. Last: %s\n", (unsigned long)last.count, last.text);
    printf("pc=%08lx lr=%08lx psr=%08lx cfsr=%08lx bfar=%08lx after %lu ms\n",
           (unsigned long)last.pc, (unsigned long)last.lr, (unsigned long)last.psr,
           (unsigned long)last.cfsr, (unsigned long)last.bfar, (unsigned long)last.uptime_ms);
}

void crash_test(const char *kind)
{
    if (!strcmp(kind, "stop"))
        save_and_disable_interrupts();
    if (!strcmp(kind, "hang") || !strcmp(kind, "stop"))
        while (true)
            tight_loop_contents();
    if (!strcmp(kind, "fault"))
        __asm volatile("udf #0");
    if (!strcmp(kind, "panic"))
        panic("test %u", 486u);
    puts("Usage: crash [hang|stop|fault|panic]");
}
