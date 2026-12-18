# FP-486 Pico 2 W and Pico–FPGA Link

The Pico 2 W handles the carrier's external PS/2, USB HID, service serial, calendar, Wi-Fi, DirtyJTAG, and monitor-control hardware. The Kintex-7 owns the guest-facing i8042, 16550, PC RTC, RTL8029, and video timing. The normal FPGA build uses the 50 MHz link.

## Firmware Build, Flashing, and Service Console

Run `make -j$(nproc) pico` to produce `build/pico/fp486.uf2` (requires CMake, the Arm GNU toolchain, a host C++ compiler, and the pinned `pico-sdk`, `pico-dirtyJtag`, `pico-pio-usb`, and `picotool` submodules). Use a USB-enabled installation of `picotool` to flash the Pico.

The firmware builds with one guest USB CDC serial port by default (`FP486_SERIAL_PORTS` 0–3 in the CMake cache) alongside the service console and a final `"FP-486 BIOS Console"` CDC interface for SeaBIOS:

```sh
cmake -S firmware/pico -B build/pico -DFP486_SERIAL_PORTS=3
make -j$(nproc) pico
```

The station defaults to 802.11b/g. Some access points deliver broadcasts reliably while losing most unicast frames to the Pico with 802.11n enabled. To allow 802.11n on a compatible network, select **Allow 802.11n** in the board manager and connect, or run `FP486 WLAN /N` for the saved network. Use `FP486 WLAN /G` to return to b/g. The setting controls the radio shared by all guests.

The Pico remembers the requested network in RAM. It rejoins after a link drop and retries an unfinished join every 15 seconds, deferring retries during a scan. An authentication failure stops automatic retries. Disconnecting or switching between raw Ethernet and Pico DHCP clears the request. The FPGA can still send its saved connect command when the Pico–FPGA link restarts.

If `build/pico` was previously configured against a system SDK, run `cmake --fresh -S firmware/pico -B build/pico` once before building.

Load the first image in BOOTSEL mode with `picotool load -v -x build/pico/fp486.uf2`. For subsequent updates, target the running firmware by its DirtyJTAG USB ID (the reset interface reboots into BOOTSEL automatically):

```sh
picotool load -v -x build/pico/fp486.uf2 --vid 0x1209 --pid 0xc0ca -f
```

With the carrier powered, run `openFPGALoader -c dirtyJtag --detect --freq 1000000` to detect the Kintex-7. JTAG uses GP15 (TCK), GP11 (TDI), GP14 (TDO), and GP10 (TMS). Pico-PIO-USB runs at a 120 MHz system clock, where a 16 MHz request yields a 15 MHz JTAG shift clock.

Open the service console on the first CDC port (`picocom --baud 115200 /dev/ttyACM0`):

- `scan` — list nearby 2.4 GHz access points (channel and RSSI).
- `connect` — prompt for SSID and WPA2 passphrase (empty for open; hidden input; stored in RAM only).
- `status` — show WLAN link state and assigned IPv4 address (in DHCP mode).
- `disconnect` — leave the Wi-Fi network.
- `wlan [raw|dhcp|rx|tx]` — show MAC, mode, and frame counters. Starts in `wlan raw` mode for the 486's RTL8029; `wlan dhcp` switches to the Pico's own DHCP client for bring-up testing, and `wlan rx` / `wlan tx` exercise raw Ethernet frames (hex without FCS).
- `usb` — list devices on the two USB-A host ports (USB-A0: GP21 D+, GP20 D−; USB-A1: GP27 D+, GP26 D−).
- `rtc [set YYYY-MM-DD HH:MM:SS]` — read or set the RX8130CE RTC (setting enables CR2032 backup and clears the oscillator-stop flag).
- `serial [port [loop|data]]` — inspect guest CDC ports or toggle loopback on COM1's USB port.
- `hdmi [edid block]` — show monitor hot-plug status or read a 128-byte EDID block.
- `crash [hang|stop|fault|panic]` — show uptime, reset cause, and last self-restart reason/PC (`arm-none-eabi-addr2line -e build/pico/fp486.elf ADDRESS`). Watchdog resets after 8 s; main-loop stall triggers after 5 s. The 486 keeps running while the Pico restarts.
- `sreset` — pulse the 486's active-high `SRESET` input for 1 ms on GP8.
- `ps2 <kbd|mouse> [byte [param]]` — inspect active source/queue or send raw hex device commands (e.g. `ps2 mouse f4`, `ps2 kbd ed 07`). Attached USB boot keyboards/mice take over their matching PS/2 streams (scan set 2 / 3-button packets).
- `key <byte>...` — inject raw scan-set-2 bytes into the 486's keyboard stream.
- `mouse <dx> <dy> [buttons]` — send a relative three-byte PS/2 report to the 486. Counts range from −127 to 127, positive right and down. The guest controls acceleration. Each report specifies all held buttons (left 1, right 2, middle 4, default 0). To drag, send `mouse 0 0 1`, `mouse 30 -5 1`, then `mouse 0 0`.
- `mouse click [buttons]` — queue a press and release together, defaulting to left. Use `mouse click 2` for right-click. Both mouse commands use the active input stream, so the guest needs an initialized three-byte mouse. If the console returns `Mouse busy.`, retry after physical motion stops or the queue drains.
- `link [frames|stop]` — inspect link state or arm the bring-up PRNG benchmark below.

## Wiring and clocks

The carrier routes a four-bit half-duplex bus directly between the Pico and the Kintex-7. The FPGA drives SCK and CS throughout operation. CS grants the next packet to the Pico when high and to the FPGA when low. [Carrier schematic](../board/pico_io.kicad_sch)

| Carrier signal | Pico GPIO | Kintex-7 ball | Function |
| --- | --- | --- | --- |
| `FPGA_PICO_D0` | GP0 | B12 | Shared data bit 0 |
| `FPGA_PICO_D1` | GP1 | B11 | Shared data bit 1 |
| `FPGA_PICO_D2` | GP2 | E10 | Shared data bit 2 |
| `FPGA_PICO_D3` | GP3 | D10 | Shared data bit 3 |
| `FPGA_PICO_SCK` | GP4 | A10 | FPGA-sourced clock |
| `FPGA_PICO_CS_N` | GP5 | B10 | FPGA-sourced bus grant, with a carrier 10 kΩ pull-up |

The Pico runs at 120 MHz for PIO USB. The link PHY uses the FPGA's 200 MHz reference clock and sets SCK with an integer divider. The data pulses are 10 ns high at every rate. Each Pico PIO loop waits for SCK high and transfers one nibble in the following instruction. SCK has gone low by the time the loop returns to its wait instruction. At four bits per clock, 25 MHz gives 12.5 MB/s raw and 50 MHz gives 25 MB/s raw. Turnaround and service gaps reduce the sustained rate.

The Pico-to-FPGA path includes the Pico's SCK input synchronizer, which adds about 17 ns at 120 MHz, plus PIO and pad delay. The FPGA captures each returning nibble at a selectable offset in 5 ns steps from the SCK edge that launched it. The capture offset can span several SCK periods. [RP2350 datasheet, §11.5.6.3](https://pip-assets.raspberrypi.com/categories/1214-rp2350/documents/RP-008373-DS-2-rp2350-datasheet.pdf)

## Bring-up transfers

The FPGA sets CS for each transfer and waits with SCK low. Once the Pico has armed its DMA, it pulls D0 low. The FPGA acknowledges with a 40 ns SCK pulse and an 80 ns low interval. The Pico releases D0 before an FPGA-to-Pico burst. It drives the data bus for a Pico-to-FPGA burst.

The bring-up endpoint alternates packets in both directions. Each packet uses channel E and a 1,534-byte payload. It ends with an all-high word, leaving D0 high so the next READY indication is distinct. The FPGA releases its outputs before changing ownership. The Pico releases its outputs after it observes CS fall. The last Pico-to-FPGA transfer is acknowledged by holding CS low for 5 ms, then returning to idle.

Build the firmware and SRAM-only FPGA image with `make -j$(nproc) pico pico-link`. The latter also builds the DirtyJTAG status tool against libusb. Install the Pico firmware as described above and load the FPGA image with:

```sh
openFPGALoader -c dirtyJtag --freq 16000000 --write-sram build/pico-link-bringup/pico_link_bringup.bit
```

In the Pico console, enter `link 1000`. Within ten seconds, start the FPGA transfer with `build/pico-link-bringup/jtag 8 8 1000`. The arguments are the SCK period in 200 MHz ticks, the receive delay tap, and the number of packet pairs. A period of eight ticks gives 25 MHz, and four ticks gives 50 MHz. The tool defaults to launching FPGA data one 5 ns tick before the rising SCK edge. Its optional fourth argument selects a launch on the edge (0), one or two ticks early (1 or 2), or one tick late (3).

Read the FPGA's packet, error, and cycle counts with `build/pico-link-bringup/jtag` and the Pico's status with `link`. To stop a run, send a zero packet count to the FPGA and use `link stop` on the Pico.

On the assembled carrier, the 200 MHz build passed 120,000 packet pairs at both 25 and 50 MHz, at 9.26 and 14.95 MB/s of aggregate payload. The 240 MHz bring-up build also passed 240,000 pairs at 60 MHz using receive tap 11 and TX phase 2. That setting delivered 16.79 MB/s. Build it with `make -j$(nproc) pico-link PICO_LINK_FABRIC_MHZ=240`, load `build/pico-link-bringup-240/pico_link_bringup.bit`, and use `build/pico-link-bringup/jtag 4 11 1000 2` after arming the Pico. The 200 MHz build is the default.

## Peripheral mailbox

The normal FPGA image alternates a request and response. Both are 256 bytes and use the same READY pulse, phase settings, and all-high turnaround word as the bring-up image. The low nibble goes first. DMA moves each frame as 64 little-endian words. The FPGA uses separate transmit and receive buffers, with a request/reply toggle crossing between the Wishbone and PHY clocks.

| Offset | FPGA to Pico | Pico to FPGA |
| --- | --- | --- |
| 0–3 | `FPQ1` | `FPR1` |
| 4 | Bits 0–1 accept a keyboard or mouse byte, bits 2–3 enable the PS/2 ports, bit 4 requests the RTC seed, bit 5 starts a new session, bit 6 grants an Ethernet frame | Bits 0–1 mark received PS/2 bytes, bit 2 marks a valid RTC seed, bit 3 reports HDMI hot-plug, bits 4–7 report keyboard, mouse, RTC write, and EDID errors |
| 5–6 | COM1 byte count and receive credit | COM1 byte count and transmit credit for the next request |
| 7–10 | Keyboard and mouse command tokens and command bytes | Completed command tokens and received bytes |
| 11–19 | RTC write token and binary calendar | Completed write token and initial calendar |
| 20–22 | EDID token, block number, and SRESET token | Completed EDID and SRESET tokens |
| 23 | WLAN command token | WLAN state: bit 0 link up, bit 1 transmit room, bit 2 radio available |
| 24–87 | COM1 bytes | COM1 bytes |
| 88–215 | WLAN command while its token is set | 128-byte EDID block |
| 216–217 | BIOS console byte count and receive credit | BIOS console byte count and transmit credit for the next request |
| 218–219 | Length of the Ethernet frame after the request | Type (bits 15–12) and length (11–0) of the packet after the next reply |
| 220–251 | BIOS console bytes | BIOS console bytes |
| 252–255 | All ones | All ones |

Either direction can append bytes after a frame's 256th byte, ahead of the closing all-high word:

- **FPGA to Pico.** One raw Ethernet frame of 14 to 1,514 bytes, which bytes 218–219 size. Zeros pad it to a word, and an all-high word follows.
- **Pico to FPGA.** One packet: type, token, and a little-endian length that includes this 4-byte header, then the body, zero padding to a word, and an all-high word. Type 1 is a received Ethernet frame, type 2 the station address (sent first in every session), and type 3 a WLAN command reply. A reply announces its next packet in bytes 218–219 and the reply after it carries the packet, so the FPGA knows the length before the transfer. The Pico sends a frame only when the request grants one, which the FPGA does while its ring has room for two full frames. A new session drops an announced packet.

Calendar bytes are second, minute, hour, weekday (Sunday = 1), day, month, year within century, and century. Zero command tokens mean idle. The Pico acknowledges each PS/2 command after transmitting it on the wire or delivering it to the USB HID adapter. The device ACK and data still return through the i8042 output buffer. The FPGA advertises receive space before the Pico removes bytes from its queues.

### PC interfaces

- **Keyboard and mouse.** Ports 60h and 64h keep their standard AT meanings. Keyboard scan-set translation applies only to keyboard data. The auxiliary output buffer flag and IRQ12 are available for the PS/2 mouse, including a USB mouse translated by the Pico. SeaBIOS exposes its standard INT 15h mouse services.
- **COM1.** The 16550 at 3F8h uses the guest USB CDC interface for bytes and keeps the configured baud timing, FIFO, IRQ4, and local UART loopback. The first guest CDC interface belongs to COM1. Closing it allows the guest to continue sending output.
- **BIOS console.** The SeaBIOS serial console uses a separate stream so that DOS programs own COM1. It has no UART registers. Port 55Ah reads or writes one byte, and port 55Bh reports a waiting received byte (bit 0), room in the transmit queue (bit 1) and the link (bit 7). The stream uses the last CDC interface, after the guest ports. Bytes written while the link is down or the interface is closed are dropped.
- **RTC.** Ports 70h and 71h keep the PC calendar, alarms, and periodic IRQ8 in the FPGA. The first valid RX8130CE snapshot seeds the calendar. Calendar writes are coalesced and written back after DOS or the BIOS releases SET. The RX8130CE retains years 2000–2099 with a fitted CR2032.
- **Monitor and reset.** Port 558h reports link (bit 0), HDMI hot-plug (1), EDID busy (2), EDID ready (3), RTC valid (4), RTC write error (5), and SRESET pending (6). Writing an EDID block number to 558h starts a read. Read the resulting 128 bytes from 55Ch. VGA BIOS VBE function 4F15h uses these ports. Writing bit 0 to 559h requests the Pico's 1 ms SRESET pulse. VGA timing and the existing full CPU reset paths stay in the FPGA.
- **Network card.** An RTL8029AS (PCI NE2000, 10EC:8029) sits at 00:03.0 with a 32-byte I/O BAR and INTA, which PIIX3 PIRQC (ISA function register 62h) routes. SeaBIOS places it at C100h on IRQ 11. Its 32 KB of buffer RAM is the FPGA's. The link writes each received frame straight into the receive ring, and the card then filters it and commits the header. Its station address is the Pico's WLAN MAC, and the Pico bridges frames to the radio in raw mode with no stack of its own. The card has a link while the radio has joined a network. Without one, a transmission completes at once with carrier sense lost and the frame is dropped.
- **WLAN control.** Writing 55Dh appends a command byte (up to 128). Writing 55Eh with bit 0 rewinds the command and the reply, and with bit 1 sends the command under a new token. Reading 55Dh returns the next byte of the reply packet (up to 1,024 bytes, header first). Reading 55Eh returns bit 0 command pending, bit 1 reply ready, bit 2 WLAN link, bit 3 radio available, bit 6 station address known, and bit 7 Pico link up. Every reply carries the op and a result (0 done, 1 no radio, 2 bad command, 3 failed). The commands are:
  - **1, status.** State (0 off, 1 joining, 2 connected, 3 network not found, 4 wrong key, 5 failed, 6 no radio), RSSI, station address, SSID length and 32 bytes, then received, dropped, sent, and failed frame counts (32-bit). Byte 57 of the status body is 1 if 802.11n is allowed, 0 for b/g. Older firmware omits this byte.
  - **2, connect.** SSID length and bytes, then key length and bytes (0 for an open network, otherwise 8–64). Bit 7 of the key length allows 802.11n. The Pico keeps a live connection when the SSID, key and mode all match. The FPGA keeps this entire command and replays it when its link to the Pico recovers.
  - **3, disconnect.** Leaves the network.
  - **4, scan.** Replies when the scan ends with a count and up to 28 entries of 36 bytes: RSSI, channel, security (bit 0 privacy, bit 1 WPA, bit 2 WPA2), SSID length, and 32 SSID bytes.

  SeaBIOS sends a connect at power-on from FP486.CFG's `WLAN_SSID` and `WLAN_KEY`. Only `WLAN_MODE=N` sets bit 7. `FP486 WLAN` shows, scans, joins and leaves. The Pico service console keeps its own Wi-Fi diagnostics.

The FPGA waits up to 250 ms for the Pico at power-on before releasing the CPU. If the link drops, the FPGA releases the bus, allows the Pico to retire the interrupted transfer, and exchanges a new session marker. The PC RTC keeps running during a link interruption. A Pico restart, for a firmware update or after a freeze, only interrupts its devices: PS/2 devices keep their settings, the firmware gives a USB mouse its settings back, and the FPGA sends the last connect command again, because the Pico forgets the network. That connect goes ahead of a command of the guest's and uses token 255, which guest commands never get, so its reply does not reach the guest. A disconnect clears it. While the link is down, the BIOS waits up to 12 s for the Pico before it sets up the keyboard, and it leaves the keyboard controller ready for use when no keyboard answers. Windows takes the controller's interrupt and translation settings over from the BIOS.

## Hardware acceptance

With the CPU, FPGA, SD card, and monitor installed, power J1 and connect J3. If the images need rebuilding, run `make -j$(nproc) pico bitstream`. Update the Pico before loading the normal FPGA image into SRAM.

```sh
picotool load -v -x build/pico/fp486.uf2 --vid 0x1209 --pid 0xc0ca -f
make program
```

`make program` loads the image only until the next power cycle. `make flash` writes it and the BIOS firmware area to the core board's configuration flash instead.

1. On the first CDC interface (usually `/dev/ttyACM0`), enter `link` and check for `online=1` and increasing counts. Open the BIOS console CDC interface (usually `/dev/ttyACM2`) and confirm BIOS boot and a round trip through the DOS console. Open the COM1 interface (usually `/dev/ttyACM1`) and check it with a DOS terminal program.
2. Check keyboard navigation and a DOS PS/2 mouse driver. Repeat with USB keyboard and mouse. An attached USB HID device takes over the matching input stream.
3. If `rtc` reports an invalid clock, initialize it on the Pico console with `rtc set YYYY-MM-DD HH:MM:SS` and restart the FPGA. Compare DOS date and time to `rtc`, then change them in DOS and compare again. With a CR2032 fitted, power-cycle and compare after boot.
4. Use a VBE DDC reader for block 0 and check it against the Pico console's `hdmi edid 0`. Reconnect the monitor and check hot-plug status.
5. Exercise the external `sreset` command and a normal keyboard-controller reset, then verify the link and COM1 recover.
