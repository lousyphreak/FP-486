cmake_minimum_required(VERSION 3.13)

set(PICO_BOARD pico2_w)
set(PICO_SDK_PATH "$ENV{PICO_SDK_PATH}" CACHE PATH "Raspberry Pi Pico SDK directory")
include("${PICO_SDK_PATH}/pico_sdk_init.cmake")

project(fp486_pico C CXX ASM)
pico_sdk_init()

add_executable(fp486 main.c)
target_include_directories(fp486 PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
target_link_libraries(fp486 PRIVATE pico_stdlib pico_cyw43_arch_lwip_poll)
target_compile_definitions(fp486 PRIVATE
    PICO_ENABLE_USB_RESET_VIA_VENDOR_INTERFACE=1
    PICO_ENABLE_USB_RESET_VIA_BAUD_RATE=0
)
pico_enable_stdio_uart(fp486 0)
pico_enable_stdio_usb(fp486 1)
pico_set_program_name(fp486 "FP-486 Pico WLAN console")
pico_add_extra_outputs(fp486)
