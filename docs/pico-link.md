# FP-486 Pico–FPGA link

The Pico 2 W handles the board's external peripherals. The Kintex-7 presents their PC-facing interfaces to the 486. The bench Pico firmware provides a USB diagnostic console, DirtyJTAG, buttonless firmware updates, WLAN setup, and USB-A enumeration diagnostics. The shared link and the device channels below are the implementation plan. See the [README](../README.md#pico-usb-bring-up) for build, flash, and probe commands.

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

Keep the Pico at 120 MHz for PIO USB and derive SCK from the FPGA's 100 MHz fabric clock. Start at 1 MHz with a selectable divider. Qualify 20 MHz and 25 MHz in both directions on the carrier. At four bits per clock, 20 MHz gives 10 MB/s raw and 25 MHz gives 12.5 MB/s raw. The target is about 10 MB/s of aggregate payload across both directions. Idle slots, turnaround, and service gaps reduce the sustained rate.

The Pico-to-FPGA path includes the Pico's SCK input synchronizer, which adds about 17 ns at 120 MHz, plus PIO and pad delay. Arrange the transmit and sample phases so the Pico can launch a nibble nearly a full SCK period before the FPGA samples it. Qualify the timing with both USB and WLAN active. [RP2350 datasheet, §11.5.6.3](https://pip-assets.raspberrypi.com/categories/1214-rp2350/documents/RP-008373-DS-2-rp2350-datasheet.pdf)

## Packet framing and ownership

- `0xF` in the first nibble is a one-clock idle symbol. Both sides leave their data outputs high-impedance in an idle slot. Enable weak pull-ups on the FPGA data pins and disable the Pico's pulls on GP0–GP3. This biases the bus high and works with early RP2350 silicon affected by the GPIO pulldown erratum. [Vivado PULLTYPE](https://docs.amd.com/r/2022.1-English/ug912-vivado-properties/PULLTYPE) · [RP2350 erratum E9](https://pip-assets.raspberrypi.com/categories/1214-rp2350/documents/RP-008373-DS-2-rp2350-datasheet.pdf)
- A data packet starts with a two-byte header. The first nibble is the channel ID (`0x0`–`0xE`), followed by three nibbles giving the payload length in bytes. The design uses lengths from 1 to 1,536 bytes. Two clocked nibbles carry each payload byte. The header describes one complete packet of the selected channel.
- At the end of a data packet, reserve one clock for the outgoing transmitter to drive `0xF` before releasing D0–D3. **Make this active drive independently configurable on the FPGA and Pico.** Keep the slot in the framing when drive is disabled. If using passive pull-ups alone, allow enough time for a previously low line to settle before sampling an idle symbol.
- Follow with two guard clocks with both data outputs high-impedance. Sample CS on the first guard clock and hold it through the next header. Use the same boundary timing after an idle symbol, with the data drivers disabled throughout that slot. The incoming owner can then drive the next packet.
- Once a data packet starts, clock it to completion. A CS change during a Pico packet requests the bus at the next boundary. The Pico finishes its packet and releases the data pins before the FPGA drives. The FPGA keeps supplying SCK through Pico packets and idle slots.

Re-establish a shared packet boundary after reset or reconfiguration with both data outputs released. Define the startup exchange, nibble order within lengths and bytes, channel numbers, and credit message encoding alongside the first RTL and PIO implementation.

## Queues, DMA, and scheduling

- Arm the receive buffer before advertising space and queue the entire transmit payload before emitting its header. Move payloads between PIO and SRAM with paced DMA. Two 4 KiB buffers are a starting point for overlapping transfer and CPU work. At 10 MB/s, a 4 KiB block takes about 410 µs.
- Give keyboard, mouse, console, and control traffic priority at packet boundaries. Reserve queue space for them so Ethernet or fast serial traffic can wait independently. Give the Pico regular turns even while the FPGA has data queued. A full 1,514-byte Ethernet frame occupies about 150 µs at the 10 MB/s target.
- Keep normal link servicing independent of the blocking diagnostic console. Handle WLAN association and status changes asynchronously so scanning or reconnecting leaves the input and serial paths responsive.

The planned Pico layout keeps DirtyJTAG and the CYW43 bus on PIO0, both USB-A host ports on PIO1, and the FPGA link on PIO2. The USB host uses one DMA channel, and DirtyJTAG and CYW43 use two each. Allowing four for the link brings the estimate to nine of the RP2350's 16 DMA channels. Start physical PS/2 with GPIO edge interrupts. Run USB host servicing on one core and WLAN and FPGA queue servicing on the other. [Pico USB host setup](../firmware/pico/usb_host.c) · [RP2350 resources](https://www.raspberrypi.com/documentation/microcontrollers/microcontroller-chips.html#rp2350-features) · [Pico-PIO-USB dual-core example](https://github.com/sekigon-gonnoc/Pico-PIO-USB/blob/0.7.3/examples/host_hid_to_device_cdc/host_hid_to_device_cdc.c#L74-L84)

## Device channels

Eleven channel IDs cover the plan with three serial ports. Keep shared framing stable and extend the device payload formats as each service is implemented.

| Channel use | IDs needed | Payload and ownership |
| --- | ---: | --- |
| Link control | 1 | Link status and receive credits. |
| WLAN control | 1 | Set SSID and passphrase, connect, disconnect, query status, and report state changes. Keep credentials in Pico RAM for the initial implementation. |
| WLAN data | 1 | One Ethernet frame per packet in either direction. A standard untagged frame without FCS fits in 1,514 bytes. |
| Serial | 1–3 | Byte streams on one channel per virtual port. Start with the existing FPGA COM1 and a separate USB CDC port for guest serial. The current 16550 has modes up to 3 Mbaud. Let the fast data ports wait for space. |
| Keyboard and mouse | 2 | One bidirectional PS/2 byte stream per device type, including commands and replies. The Pico supports one keyboard and one mouse, from physical PS/2 or USB HID. USB HID is translated to PS/2 on the Pico. |
| RTC | 1 | The FPGA requests a complete date/time snapshot or sets the battery-backed RX8130CE through the Pico. The FPGA presents the PC RTC to DOS. |
| HDMI monitor | 1 | Monitor hot-plug status and EDID reads over DDC. Return EDID in 128-byte blocks. The FPGA owns video timing and TMDS output. |
| CPU reset | 1 | Request a timed pulse on GP8, which drives CPU SRESET. The FPGA has a separate CPU reset path. |

The FPGA keeps the guest-facing [16550 and i8042 interfaces](../rtl/board/qmtech_486.sv). Add the auxiliary mouse path and IRQ12 to the i8042 when bringing up the mouse. The [PS/2 and RTC sheet](../board/ps2_rtc.kicad_sch) and [HDMI sheet](../board/hdmi.kicad_sch) show the physical peripheral wiring. At 3 Mbaud, three simultaneous full-duplex 8N1 streams would use 1.8 MB/s aggregate on the link. Serial ports exposed on the service USB connection share the native full-speed USB bandwidth.

### WLAN data and backpressure

In DOS networking mode, use the Pico's Wi-Fi station MAC for the guest NIC. DOS owns IP and DHCP, and the Pico handles Wi-Fi association and delivers Ethernet frames. This works within a single station identity on an ordinary access point. A transparent bridge carrying additional LAN MAC addresses would require four-address support. [Ethernet MTU](https://www.rfc-editor.org/rfc/rfc3635.html) · [Wi-Fi station bridging](https://wireless.docs.kernel.org/en/latest/en/users/documentation/iw.html#using-4-address-for-ap-and-client-mode)

For incoming WLAN frames, each FPGA receive slot is one credit. The Pico spends one credit per Ethernet frame sent over the link, and the FPGA returns it when DOS releases the receive slot. At zero credits, the Pico buffers incoming frames in SRAM. Eight 1,536-byte slots use 12 KiB and are a starting queue size. When that queue fills, drop new frames whole and keep servicing the Wi-Fi chip.

For outgoing WLAN frames, the FPGA uses credits from the Pico's transmit queue. The CYW43 driver's own credits then pace traffic from the Pico to the radio. On receive, the driver passes frame data to a callback, which can copy it into an available slot. DOS TCP provides end-to-end flow control via the receive window and recovers lost frames through retransmission. UDP delivery remains best-effort. [CYW43 flow control and receive path](../firmware/pico/pico-sdk/lib/cyw43-driver/src/cyw43_ll.c) · [TCP](https://www.rfc-editor.org/rfc/rfc9293.html) · [UDP](https://www.rfc-editor.org/rfc/rfc8085.html)

The internal link target leaves room for both serial and WLAN. At 120 MHz, the current CYW43 bus clock is about 30 Mbit/s raw, and the SDK waits synchronously for its bus DMA. Actual DOS throughput also depends on Wi-Fi airtime, guest driver overhead, and queue servicing. [CYW43 clock and DMA setup](../firmware/pico/pico-sdk/src/rp2_common/pico_cyw43_driver/cyw43_bus_pio_spi.c)

## Serial console bring-up

Expose each Pico peripheral through the existing USB diagnostic console as its driver comes up. Console commands and FPGA requests should call the same device handlers and use the same queues. This lets us exercise a peripheral before the FPGA link is running, then repeat the operation through the link.

| Peripheral | Console diagnostic |
| --- | --- |
| WLAN | Use `scan`, `connect`, `status`, and `disconnect`. Use `wlan` for queue counters and `wlan rx` / `wlan tx` to exercise whole frames after selecting `wlan raw` and reconnecting. |
| USB-A and input | Use `usb` for enumeration. Use `ps2 kbd` or `ps2 mouse` to see the active source and read data and replies. Append hex bytes to send a command and optional parameter. An attached USB boot device takes over its matching PS/2 stream. |
| Serial | Use `serial` for port status and `serial 1 loop` to exercise local TX/RX on the separate COM1 CDC port. The build setting `FP486_SERIAL_PORTS` selects 0–3 guest ports. |
| RTC | Use `rtc` to read the RX8130CE and `rtc set YYYY-MM-DD HH:MM:SS` to set it. |
| HDMI monitor | Use `hdmi` for hot-plug state and `hdmi edid <block>` for raw EDID. |
| CPU reset | Use `sreset` on a powered carrier to issue a 1 ms pulse. |
| FPGA link | Show link status and receive credits, and run the pattern echo without starting DOS. |

Keep diagnostics on demand. Input logging should observe the bytes that go to the FPGA while the guest is active, so a console reader cannot consume guest input. Use summaries or bounded captures for packet and serial traffic so console output leaves time for peripheral servicing.

## Programming and bring-up

The Pico's native service USB exposes the diagnostic console, DirtyJTAG, and the buttonless BOOTSEL interface. Both carrier USB-A host ports use PIO USB and draw their port power from the carrier. The service port can power the Pico alone. FPGA programming and shared-link traffic need the carrier powered. The FPGA's SD storage has its own connection. [Pico service USB and power wiring](../board/pico_io.kicad_sch) · [FPGA storage RTL](../rtl/board/qmtech_486.sv)

Give FPGA programming precedence. Finish the active link packet, park the data pins, and let DirtyJTAG run. Reinitialize the link once the new bitstream is running.

1. Start with a read-only `rtc` command on the Pico's USB console. Read one complete RX8130CE date/time snapshot over GP6 (SDA) and GP7 (SCL). Verify the hardware read when the carrier is available.
2. Add the FPGA pin constraints and Pico PIO responder. At 1 MHz on the carrier, use the pattern echo to verify both directions, idle bias, and a CS ownership request partway through a Pico packet. Exercise the optional idle drive and verify the reset and FPGA programming handoffs.
3. Bring up COM1 first for end-to-end visibility. Then connect the RTC, keyboard and mouse, HDMI monitor reads, and SRESET through the link. Exercise each Pico peripheral from the serial console as its driver becomes available.
4. Measure sustained link throughput at 20 MHz and 25 MHz using the pattern transfer, and tune turnaround on the carrier.
5. Integrate WLAN last across the Pico's frame forwarding, the FPGA's guest-facing queues, the DOS packet driver, and a DOS application. Qualify the full path with a DOS file transfer over WLAN while using fast serial, the keyboard, and the mouse. Watch for receive drops and stalled input or console service.
