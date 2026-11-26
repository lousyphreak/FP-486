"""Generate the carrier's top-side JLCPCB placement list with KiCad's Python."""
import csv
import re
from math import cos, radians, sin
from pathlib import Path

import pcbnew

HERE = Path(__file__).resolve().parent
BOARD = HERE.parent / "qmtech.kicad_pcb"

# JLC package origin relative to the KiCad footprint at zero rotation:
# X right, Y up (mm), followed by the JLC rotation offset (degrees CCW).
PLACEMENT_OFFSETS = {
    "C5239862": (-2.1, 0, 180),  # BT1: origin halfway between the leads
    "C3020560": (0, 1.3, 0),     # J1, J3: align the four shell slots
    "C916313": (0.075, 0, 90),   # J7
    "C2847670": (2.54, 0, 180),  # J8, J9: center on pin 2; fan guide faces selectors
    "C403808": (0, 0, 180),      # C66, C67
    "C8545": (0, 0, 180),        # Q1
    "C16072": (0, 0, -90),       # Q2, Q3
    "C2759962": (0, 0, 180),     # U7, U8
    "C201665": (0, 0, -90),      # U9
    "C202288": (0, 0, -90),      # U10
    "C111875": (0, 0, -90),      # U14, U15, U16
}

board = pcbnew.LoadBoard(str(BOARD))
footprints = {fp.GetReference(): fp for fp in board.GetFootprints()}
with (HERE / "Carrier-BOM.csv").open(newline="") as bom:
    parts = {
        ref: row["LCSC Part #"]
        for row in csv.DictReader(bom)
        for ref in row["Designator"].split(",")
    }

with (HERE / "Carrier-CPL.csv").open("w", newline="") as out:
    writer = csv.writer(out)
    writer.writerow(["Designator", "Mid X", "Mid Y", "Layer", "Rotation"])
    for ref in sorted(parts, key=lambda ref: (ref.rstrip("0123456789"), int(re.search(r"\d+$", ref)[0]))):
        fp = footprints[ref]
        pos = fp.GetPosition()
        angle = fp.GetOrientationDegrees()
        dx, dy, turn = PLACEMENT_OFFSETS.get(parts[ref], (0, 0, 0))
        theta = radians(angle)
        x = pcbnew.ToMM(pos.x) + dx * cos(theta) - dy * sin(theta)
        y = -pcbnew.ToMM(pos.y) + dx * sin(theta) + dy * cos(theta)
        rotation = (angle + turn) % 360 if turn else angle
        writer.writerow([ref, f"{x:.6f}", f"{y:.6f}", "Top", f"{rotation:.6f}"])
