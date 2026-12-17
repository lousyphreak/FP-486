# Carrier Board, BOM, and Enclosure

Open [`board/qmtech.kicad_pro`](../board/qmtech.kicad_pro) in KiCad 10 (or view the exported 8-page schematic in [`docs/schematic.pdf`](schematic.pdf)). The carrier is the `7628-legend-r2` revision for the QMTECH XC7K325T DDR3 module and Raspberry Pi Pico 2 W, using JLCPCB's four-layer 7628 stackup.

![Assembled FP-486 carrier board](images/board.jpg)

## Hardware Warnings and Errata

- **3.3 V CPUs only:** The CPU socket runs on a fixed **+3.39 V** rail wired directly to Kintex-7 3.3 V I/O with no 5 V regulator or level shifters ([`board/power.kicad_sch`](../board/power.kicad_sch)). Fit only 3.3 V 486 CPUs (e.g. 3.3 V DX4, Am5x86, W-grade 3.30–3.60 V parts); **do not fit a 5 V 486DX/DX2**.
- **15 V USB-C PD input:** `J1` negotiates a 15 V USB-C PD contract via `CYPD3177`.
- **Rev `7628-legend-r2` errata:** Read [`board/ERRATA.md`](../board/ERRATA.md) before ordering or assembling—the current revision has a documented `SY8205FCC` buck oscillation whine and a verified `C_ff` rework.

## JLCPCB Assembly

The PCB contains physical footprint positions and rotations. The [assembly BOM](../board/jlcpcb/Carrier-BOM.csv) records the JLCPCB-assembled SMT parts and designators, and the [CPL generator](../board/jlcpcb/generate_cpl.py) applies the JLC package-origin and rotation offsets to the PCB coordinates. When a footprint moves in KiCad, regenerate the CPL to carry that move into the upload. For a placement correction specific to JLC's package, update the offset in the generator.

Run this from the repository root with a Python installation that can import KiCad's `pcbnew` module:

```sh
python3 board/jlcpcb/generate_cpl.py
```

Upload `board/jlcpcb/Carrier-BOM.csv` and the generated `board/jlcpcb/Carrier-CPL.csv` with Gerbers exported from the same board revision. Save fabrication exports under `board/production/`.

## Non-SMT and Module BOM

The following modules and through-hole components are on the PCB but not included in `Carrier-BOM.csv`:

| Designator | Part | Notes |
| --- | --- | --- |
| `U4` | QMTECH Kintex-7 `XC7K325T` DDR3 Core Board | 256 MiB DDR3, S25FL256L quad-SPI flash, 2× 64-pin headers |
| `A1` | Raspberry Pi Pico 2 W | Mounted with THT headers + USB wire pads |
| `U1` | PGA-169 ZIF socket + 3.3 V 486 CPU | 3.3 V parts only; fit a heatsink / 12 V fan (`J8`/`J9`) |
| `J6` | CUI `UJ2-ADH-1-TH` | Stacked dual horizontal USB-A host connector |
| `SW3`, `SW4` | `200MSP1T1B1M2QE` | Toggle switches |
| `SW1`, `SW2` | 1×3 2.54 mm header / slide power switch | `SW2` fits a flush-mounted `12D00G` for the switch enclosure lid |
| `BT1` | CR2032 coin cell | RTC backup battery |

## Enclosure

A 3D-printable enclosure lives in [`board/housing/`](../board/housing/), with FreeCAD generation scripts (`build_housing.py`, `build_joined_lid.py`), `.FCStd` assemblies, and ready-to-slice `.stl` parts (plain lid, switch-actuator lid, and joined retainer lid). See the header docstring in [`board/housing/build_housing.py`](../board/housing/build_housing.py) for print orientation, M3 heat-set insert specs, and switch assembly notes.

![FP-486 3D-printed enclosure](images/enclosure.jpg)

## Status LEDs

The core board's two LEDs are driven by the FPGA:
- **LED 0:** lights on SD card activity (held for 40 ms).
- **LED 1:** lights while floppy drive A's motor is running.
