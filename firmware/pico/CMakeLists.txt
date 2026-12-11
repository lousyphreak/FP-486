cmake_minimum_required(VERSION 3.13)

set(FP486_SERIAL_PORTS 1 CACHE STRING "Number of guest USB serial ports (0-3)")
if(NOT FP486_SERIAL_PORTS MATCHES "^[0-3]$")
    message(FATAL_ERROR "FP486_SERIAL_PORTS must be 0, 1, 2, or 3")
endif()

set(PICO_BOARD pico2_w)
set(PICO_SDK_PATH "${CMAKE_CURRENT_LIST_DIR}/pico-sdk")
set(PICO_PIO_USB_PATH "${CMAKE_CURRENT_LIST_DIR}/pico-pio-usb")
set(PICOTOOL_GIT_REPOSITORY_URL "${CMAKE_CURRENT_LIST_DIR}/picotool")
include("${PICO_SDK_PATH}/pico_sdk_init.cmake")

project(fp486_pico C CXX ASM)
pico_sdk_init()

set(DIRTYJTAG_DIR "${CMAKE_CURRENT_LIST_DIR}/pico-dirtyJtag")
add_executable(fp486
    cpu_reset.c
    crash.c
    hdmi.c
    main.c
    net.c
    pico_link.c
    pico_mailbox.c
    ps2.c
    rtc.c
    serial.c
    usb_device.c
    usb_hid_ps2.c
    usb_host.c
    wlan.c
    "${DIRTYJTAG_DIR}/cmd.c"
    "${DIRTYJTAG_DIR}/pio_jtag.c"
)
pico_generate_pio_header(fp486 "${DIRTYJTAG_DIR}/jtag.pio")
pico_generate_pio_header(fp486 "${CMAKE_CURRENT_LIST_DIR}/pico_link.pio")
target_include_directories(fp486 PRIVATE ${CMAKE_CURRENT_SOURCE_DIR} "${DIRTYJTAG_DIR}")
target_link_libraries(fp486 PRIVATE
    pico_stdlib
    pico_cyw43_arch_lwip_poll
    hardware_dma
    hardware_exception
    hardware_i2c
    hardware_pio
    hardware_watchdog
    tinyusb_host
    tinyusb_pico_pio_usb
)
target_compile_definitions(fp486 PRIVATE
    FP486_SERIAL_PORTS=${FP486_SERIAL_PORTS}
    # The upstream QMTECH backend initializes only the four JTAG signals.
    BOARD_TYPE=BOARD_QMTECH_RP2040_DAUGHTERBOARD
    PICO_STDIO_USB_ENABLE_IRQ_BACKGROUND_TASK=1
    PICO_STDIO_USB_ENABLE_TINYUSB_INIT=1
    PICO_ENABLE_USB_RESET_VIA_VENDOR_INTERFACE=1
    PICO_ENABLE_USB_RESET_VIA_BAUD_RATE=0
    PICO_USB_RESET_SUPPORT_MS_OS_20_DESCRIPTOR=1
    PICO_USB_RESET_MS_OS_20_DESCRIPTOR_ITF=3
    PICO_PANIC_FUNCTION=fp486_panic
    PICO_PANIC_FUNCTION_DOES_NOT_RETURN=1
)
pico_enable_stdio_uart(fp486 0)
pico_enable_stdio_usb(fp486 1)
pico_set_program_name(fp486 "FP-486 Pico")
pico_add_extra_outputs(fp486)
