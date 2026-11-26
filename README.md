# FP-486

Open [`board/qmtech.kicad_pro`](board/qmtech.kicad_pro) in KiCad 10. The imported carrier is the `7628-legend-r2` revision for the QMTECH Kintex-7 module and Raspberry Pi Pico 2 W. It uses JLCPCB’s four-layer 7628 stackup.

## JLCPCB assembly

The PCB contains physical footprint positions and rotations. The [assembly BOM](board/jlcpcb/Carrier-BOM.csv) records the selected parts and designators, and the [CPL generator](board/jlcpcb/generate_cpl.py) applies the JLC package-origin and rotation offsets to the PCB coordinates. When a footprint moves in KiCad, regenerate the CPL to carry that move into the upload. For a placement correction specific to JLC’s package, update the offset in the generator.

Run this from the repository root with a Python installation that can import KiCad’s `pcbnew` module.

```sh
python3 board/jlcpcb/generate_cpl.py
```

Upload `board/jlcpcb/Carrier-BOM.csv` and the generated `board/jlcpcb/Carrier-CPL.csv` with Gerbers exported from the same board revision. Save fabrication exports under `board/production/`.
