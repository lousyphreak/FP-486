# FP-486

Open [`board/qmtech.kicad_pro`](board/qmtech.kicad_pro) in KiCad 10. The imported carrier is the `7628-legend-r2` revision for the QMTECH Kintex-7 module and Raspberry Pi Pico 2 W. It uses JLCPCB’s four-layer 7628 stackup.

## JLCPCB assembly

The PCB contains physical footprint positions and rotations. The [assembly BOM](board/jlcpcb/Carrier-BOM.csv) records the selected parts and designators, and the [CPL generator](board/jlcpcb/generate_cpl.py) applies the JLC package-origin and rotation offsets to the PCB coordinates. When a footprint moves in KiCad, regenerate the CPL to carry that move into the upload. For a placement correction specific to JLC’s package, update the offset in the generator.

Run this from the repository root with a Python installation that can import KiCad’s `pcbnew` module.

```sh
python3 board/jlcpcb/generate_cpl.py
```

Upload `board/jlcpcb/Carrier-BOM.csv` and the generated `board/jlcpcb/Carrier-CPL.csv` with Gerbers exported from the same board revision. Save fabrication exports under `board/production/`.

## Build the BIOS and FPGA

`rtl/` contains the 486 Wishbone design. `firmware/seabios/` contains SeaBIOS and SeaVGABIOS, with the board configuration in `firmware/seabios.config`.

Clone with `git clone --recurse-submodules <repo-url>`. In an existing checkout, run `git submodule update --init --recursive` to fetch the pinned UberDDR3 source.

The build uses GNU Make with grouped target support, an x86-targeting GCC and GNU binutils, and Python 3. The bitstream also requires Vivado with Kintex-7 support and a license for the `xc7k325tffg676-1`.

- `make -j24 bios` produces `build/bios/boot.mem` and `build/bios/vga.mem`.
- `make -j24 bitstream` builds both BIOS images and the FPGA bitstream for FP-486. Set `VIVADO` to the executable path if Vivado is outside `PATH`.

The Pico link is pending, so the FPGA's COM1 and keyboard controller have no external connection yet.

## Pico USB bring-up

Set `PICO_SDK_PATH` to the Pico SDK directory (tested with SDK 2.3.1) and run `make -j24 pico`. The build uses CMake, the Arm GNU toolchain, and `picotool` to produce `build/pico/fp486.uf2`.

Load the first image in BOOTSEL mode with `picotool load -v -x build/pico/fp486.uf2`. Open the USB serial port with `picocom --baud 115200 /dev/ttyACM0`.

- `scan` lists nearby 2.4 GHz access points with channel and signal strength.
- `connect` prompts for an SSID and a WPA2 passphrase. Leave the passphrase empty for an open network. The console hides it as you type. The Pico uses DHCP and keeps the network settings in RAM until reboot.
- `status` shows link state and the assigned IPv4 address. Ping that address from another host on the same network to check connectivity.
- `disconnect` leaves the network.

For later updates, run `picotool load -v -x build/pico/fp486.uf2 -f`. The SDK's USB reset interface takes the running Pico into BOOTSEL and the serial port reconnects after the update.
