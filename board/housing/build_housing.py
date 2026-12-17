"""Build the FP-486 enclosure from the adjacent KiCad PCB.

Run with FreeCAD's Python module on PYTHONPATH, for example:
    PYTHONPATH=/usr/lib/freecad/lib python3 board/housing/build_housing.py

Add --switch to generate the alternate lid, two actuator pieces, and its
FreeCAD assembly. Insert the stem into the sleeve and push both hooks through
the slot from inside, then press the cap over them from outside with its
recess facing up. Support the stem until both hooks click over the ledges.
The fork fits a flush-mounted 12D00G at SW2. Match the slider and switch
positions before seating the lid. Route the fan lead along the CPU end of
the board to J8, clear of the rotor, slider and both heatsinks.

The assembled cooler and SW2 shapes in FreeCAD are clearance references,
not printable parts. Their heights are estimated from the assembled board.

The FreeCAD file uses the assembled orientation. Print the base floor down
and the lid outer face down. Print the stem flat with the hooks in the XY
plane and the cap recess up, as oriented in the STLs. Use four M3×8 flat-head
lid screws with 4.6 mm OD × 5.7 mm M3 heat-set inserts in the base.
The switch lid retains the board. Leave the three PCB bosses empty and
dry-fit before tightening. The plain lid still needs three M3×6 pan-head
PCB screws, 9 mm OD nylon washers and matching inserts.
"""

import argparse
from pathlib import Path

import FreeCAD as App
import MeshPart
import Part
import pcbnew


HERE = Path(__file__).resolve().parent
# All dimensions are millimetres. X and Y follow the KiCad drawing.
WALL = 2.4
FLOOR = 2.6
ROOF = 2.6
UNDER_BOARD = 5.0
BASE_HEIGHT = 39.2  # Measured in layers from the build plate (196 × 0.2 mm).
EDGE_GAP = 0.35
CPU_OPENING = 50.0
FPGA_OPENING = 46.0
INSERT_BORE = 4.1


def box(x0, y0, z0, x1, y1, z1):
    return Part.makeBox(x1 - x0, y1 - y0, z1 - z0, App.Vector(x0, y0, z0))


def rounded_prism(x0, y0, x1, y1, z0, z1, radius):
    shape = box(x0, y0, z0, x1, y1, z1)
    vertical_edges = [edge for edge in shape.Edges if edge.BoundBox.ZLength > 0]
    return shape.makeFillet(radius, vertical_edges)


def cylinder(x, y, z, diameter, height):
    return Part.makeCylinder(diameter / 2, height, App.Vector(x, y, z))


def side_window(x0, x1, y, width, bottom, top, chamfer):
    """Cut a side opening with 45-degree upper corners for a short bridge."""
    y0 = y - width / 2
    y1 = y + width / 2
    corners = [
        (y0, bottom), (y1, bottom), (y1, top - chamfer),
        (y1 - chamfer, top), (y0 + chamfer, top), (y0, top - chamfer),
    ]
    wire = Part.makePolygon([App.Vector(x0, y, z) for y, z in corners + corners[:1]])
    return Part.Face(wire).extrude(App.Vector(x1 - x0, 0, 0))


def add_shape(document, name, shape):
    feature = document.addObject("Part::Feature", name)
    feature.Shape = shape


def export_stl(shape, name, invert=False):
    shape = shape.copy()
    if invert:
        shape.rotate(App.Vector(), App.Vector(1, 0, 0), 180)
    bounds = shape.BoundBox
    shape.translate(App.Vector(-bounds.XMin, -bounds.YMin, -bounds.ZMin))
    mesh = MeshPart.meshFromShape(
        Shape=shape, LinearDeflection=0.05, AngularDeflection=0.12, Relative=False
    )
    mesh.write(str(HERE / name))


def power_slider(x, y, board_top, ceiling, top):
    """Make the lid slot and the two parts of the captive SW2 actuator."""
    def block(width, length, z0, z1):
        return box(x - width / 2, y - length / 2, z0, x + width / 2, y + length / 2, z1)

    guide_width, guide_length = 8.0, 16.0
    stem_width = 12.8
    # Allow for ~3.2 mm switch throw, fork play and PCB/lid registration.
    travel = 5.2
    slot = block(guide_width + 0.6, guide_length + travel, ceiling - 0.1, top + 0.1)

    # The slot sets travel. Leave another 0.3 mm at each sleeve end
    # so the long bearing surfaces guide without creating a second stop.
    sleeve_bottom = ceiling - 19
    bore_width = stem_width + 0.6
    bore_length = guide_length + travel + 0.6
    sleeve = block(bore_width + 3.6, bore_length + 3.6, sleeve_bottom, ceiling)
    sleeve = sleeve.cut(block(bore_width, bore_length, sleeve_bottom - 0.1, ceiling + 0.1))

    bearing_top = ceiling - 0.2
    # Engage the 3 mm tab by 1.8 mm. Extra room across the fork accommodates lid play.
    tip = board_top + 3.7 + 3.0 - 1.8
    cap_bottom = top + 0.2
    ledge = cap_bottom + 2.0
    hook_z = ledge + 0.2
    # Longer flexures limit strain when snapping the cap onto the wider stem.
    root = bearing_top - 8.0
    outer = guide_width / 2
    profile = [
        (outer - 1.2, root - 0.1), (outer, root - 0.1),
        (outer, hook_z), (outer + 0.75, hook_z),
        (outer + 0.75, hook_z + 0.6), (outer - 0.25, hook_z + 1.6),
        (outer - 1.2, hook_z + 1.6),
    ]
    wire = Part.makePolygon([App.Vector(x + dx, y - guide_length / 2, z)
                             for dx, z in profile + profile[:1]])
    hook = Part.Face(wire).extrude(App.Vector(0, guide_length, 0))
    # Taper the nose away from the adjacent inductor and capacitors.
    # The broad side lies on the print bed with both hooks in the XY plane.
    shaft = block(stem_width, guide_length, tip, bearing_top)
    tip_edges = [e for e in shaft.Edges if abs(e.CenterOfMass.z - tip) < 1e-6]
    shaft = shaft.makeChamfer(3.6, tip_edges)
    shaft = shaft.cut(block(10.0, guide_length + 0.2, root, bearing_top + 0.1))
    stem = shaft.fuse([
        hook, hook.mirror(App.Vector(x, y, 0), App.Vector(1, 0, 0)),
        # Rigid centre key carries the sliding force independently of the hooks.
        block(3.2, guide_length, root - 0.1, ledge),
    ])
    stem = stem.cut(block(3.4, 2.0, tip - 0.1, tip + 2.8)).removeSplitter()
    fork_edges = [
        edge for edge in stem.Edges
        if abs(edge.CenterOfMass.z - tip) < 1e-6
        and abs(edge.CenterOfMass.x - x) < 2.0 and abs(edge.CenterOfMass.y - y) < 2.0
    ]
    stem = stem.makeChamfer(0.45, fork_edges)

    cap_top = cap_bottom + 4.0
    thumb_cap = rounded_prism(x - 7, y - 14.5, x + 7, y + 14.5,
                              cap_bottom, cap_top, 2.0)
    thumb_cap = thumb_cap.cut([
        block(guide_width + 0.4, guide_length + 0.4, cap_bottom - 0.1, ledge + 0.1),
        block(10.4, guide_length + 1.0, ledge, cap_top + 0.1),
        box(x - 4.5, y - 11.5, cap_top - 0.6, x + 4.5, y - 10.4, cap_top + 0.1),
        box(x - 4.5, y + 10.4, cap_top - 0.6, x + 4.5, y + 11.5, cap_top + 0.1),
    ]).removeSplitter()
    return slot, sleeve, stem, thumb_cap


def main(with_switch, joined=False):
    board = pcbnew.LoadBoard(str(HERE.parent / "qmtech.kicad_pcb"))
    footprints = {footprint.GetReference(): footprint for footprint in board.GetFootprints()}
    to_mm = pcbnew.ToMM

    board_bottom = FLOOR + UNDER_BOARD
    board_top = board_bottom + to_mm(board.GetDesignSettings().GetBoardThickness())
    ceiling = BASE_HEIGHT
    top = ceiling + ROOF

    outline_edges = [
        Part.makeLine(
            App.Vector(to_mm(line.GetStart().x), to_mm(line.GetStart().y), board_bottom),
            App.Vector(to_mm(line.GetEnd().x), to_mm(line.GetEnd().y), board_bottom),
        )
        for line in board.GetDrawings()
        if line.GetLayer() == pcbnew.Edge_Cuts
    ]
    outline = Part.Face(Part.Wire(Part.sortEdges(outline_edges)[0]))
    pcb = outline.extrude(App.Vector(0, 0, board_top - board_bottom))
    bounds = pcb.BoundBox
    bx0, by0, bx1, by1 = bounds.XMin, bounds.YMin, bounds.XMax, bounds.YMax

    # The fitted cooler is centred on the PGA, not the offset ZIF outline.
    cpu_x, cpu_y = to_mm(footprints["U1"].GetPosition())
    fpga_x, module_y = to_mm(footprints["U4"].GetPosition())
    # The fitted ~30 mm heatsink is offset towards the microSD end of U4.
    fpga_y = module_y + 9.0

    # The PCB drops straight past the overhanging HDMI and USB-A shells.
    # Preserve the original base and lid screw pattern around the ZIF envelope.
    socket_left = min(to_mm(item.GetStart().x) for item in footprints["U1"].GraphicalItems()
                      if isinstance(item, pcbnew.PCB_SHAPE) and item.GetLayer() == pcbnew.Dwgs_User)
    x0, x1 = socket_left - 1.8 - 3.6, bx1 + 1.8 + WALL
    y0, y1 = by0 - 10.7, by1 + 10.7
    radius = 4.5
    ix0, iy0, ix1, iy1 = x0 + WALL, y0 + WALL, x1 - WALL, y1 - WALL
    base = rounded_prism(x0, y0, x1, y1, 0, ceiling, radius).cut(
        rounded_prism(ix0, iy0, ix1, iy1, FLOOR, ceiling + 0.1, radius - WALL)
    )
    lid = rounded_prism(x0, y0, x1, y1, ceiling, top, radius)

    # Leave breaks in the locating lip for the screw bosses.
    lip_gap, lip_width, lip_depth = 0.4, 1.6, 2.5
    left, right = ix0 + lip_gap, ix1 - lip_gap
    front, back = iy0 + lip_gap, iy1 - lip_gap
    lip_x0, lip_x1 = x0 + 10.5, x1 - 10.5
    lip_y0, lip_y1 = y0 + 10.5, y1 - 10.5
    lip_spans = [
        (left, lip_y0, left + lip_width, lip_y1),
        (right - lip_width, lip_y0, right, lip_y1),
        (lip_x0, front, lip_x1, front + lip_width),
        (lip_x0, back - lip_width, lip_x1, back),
    ]
    lip_tip = ceiling - lip_depth
    lip = []
    for a, b, c, d in lip_spans:
        rib = box(a, b, lip_tip, c, d, ceiling + 0.1)
        tip_edges = [edge for edge in rib.Edges if abs(edge.CenterOfMass.z - lip_tip) < 1e-6]
        lip.append(rib.makeChamfer(0.4, tip_edges))
    lid = lid.fuse(lip)

    # Seats touch six component-free PCB edges. The raised stops locate the board.
    west = [(10.5, 15.5), (168.0, 175.0)]
    east = [(65.0, 72.0), (144.0, 148.5)]
    seats = (
        [(ix0 - 0.3, a, bx0 + 1.6, b) for a, b in west]
        + [(bx1 - 1.6, a, ix1 + 0.3, b) for a, b in east]
        + [(106.0, iy0 - 0.3, 114.0, by0 + 1.6), (108.0, by1 - 1.6, 116.0, iy1 + 0.3)]
    )
    stops = (
        [(bx0 - 2.5, a, bx0 - EDGE_GAP, b) for a, b in west]
        + [(bx1 + EDGE_GAP, a, ix1 + 0.3, b) for a, b in east]
        + [(106.0, by0 - 2.5, 114.0, by0 - EDGE_GAP),
           (108.0, by1 + EDGE_GAP, 116.0, by1 + 2.5)]
    )
    # Broad contact areas between the pin rows under the 486, FPGA, and Pico.
    underside_seats = [
        (46.0, 40.0, 63.0, 54.0),
        (39.5, 93.0, 54.5, 148.5),
        (81.5, 93.0, 90.5, 145.5),
        (63.5, 150.0, 75.0, 181.0),
    ]
    base = base.fuse([
        box(a, b, FLOOR - 0.1, c, d, board_bottom)
        for a, b, c, d in seats + underside_seats
    ] + [
        box(a, b, board_bottom - 0.1, c, d, board_bottom + 1.1)
        for a, b, c, d in stops
    ])

    lid_screws = [
        (x, y)
        for x in (x0 + 5.8, x1 - 5.9)
        for y in (y0 + 4.6, y1 - 4.6)
    ]
    # Nylon washers overlap the PCB at three support seats.
    pcb_screws = [(109.5, by0 - 3.55), (112.0, by1 + 3.55), (bx0 - 3.55, 171.5)]
    pcb_boss_top = board_top - 0.1
    base = base.fuse([
        cylinder(x, y, FLOOR - 0.1, 7.6, ceiling - FLOOR + 0.1)
        for x, y in lid_screws
    ] + [
        cylinder(x, y, FLOOR - 0.1, 6.4, pcb_boss_top - FLOOR + 0.1)
        for x, y in pcb_screws
    ])
    base_cuts = [
        cylinder(x, y, z - 6.2, INSERT_BORE, 6.3)
        for screws, z in ((lid_screws, ceiling), (pcb_screws, pcb_boss_top))
        for x, y in screws
    ]
    lid_cuts = []
    for x, y in lid_screws:
        lid_cuts.extend([
            cylinder(x, y, ceiling - 0.1, 3.4, ROOF + 0.2),
            Part.makeCone(1.7, 3.35, 1.65, App.Vector(x, y, top - 1.65)),
        ])

    # Window dimensions accommodate cable overmolds in the recessed connector panel.
    ports = [
        ("J1", 0.0, 15.5, -4.0, 8.6),    # USB-C power
        ("J4", 0.0, 18.0, -2.0, 16.8),   # PS/2 keyboard
        ("J5", 0.0, 18.0, -2.0, 16.8),   # PS/2 mouse
        ("J3", 0.0, 15.5, -4.0, 8.6),    # USB-C service
        ("J7", 0.0, 20.0, -3.2, 11.8),   # HDMI
        ("J6", -3.5, 18.5, -3.2, 19.8), # stacked USB-A, offset from pad 1
    ]
    for ref, offset, width, bottom, height in ports:
        y = to_mm(footprints[ref].GetPosition().y) + offset
        base_cuts.append(side_window(ix1 - 0.2, x1 + 0.1, y, width,
                                     board_top + bottom, board_top + height, 3.0))

    sd_x = to_mm(footprints["TF1"].GetPosition().x)
    # The end-wall opening gives fingertip access to the recessed push-push slot.
    sd_window = side_window(iy1 - 0.3, y1 + 0.1, -sd_x, 24.0,
                            FLOOR + 0.6, board_top + 16.0, 5.0)
    sd_window.rotate(App.Vector(), App.Vector(0, 0, 1), 90)
    base_cuts.append(sd_window)

    # Down-blowing CPU fan intake and a single free outlet over the FPGA.
    for x, y, width in ((cpu_x, cpu_y, CPU_OPENING), (fpga_x, fpga_y, FPGA_OPENING)):
        half = width / 2
        lid_cuts.append(rounded_prism(x - half, y - half, x + half, y + half,
                                      ceiling - 0.1, top + 0.1, 3.0))

    # Side guides flank the airflow path. Leave the QMTECH power jack clear.
    for x in (cpu_x - 27, cpu_x + 34):
        guide = box(x - 0.9, 64, board_top + 19, x + 0.9, 107, ceiling + 0.1)
        guide.rotate(App.Vector(x, 64, 0), App.Vector(0, 0, 1), -13)
        lid = lid.fuse(guide)

    for y in range(89, 156, 12):
        base_cuts.append(side_window(x0 - 0.1, ix0 + 0.1, y, 6,
                                     board_top - 2, board_top + 5, 2.0))

    base = base.cut(base_cuts).removeSplitter()
    lid = lid.cut(lid_cuts).removeSplitter()

    if with_switch:
        # Capture the exposed edges only. The FPGA covers the inner seats
        # and the stacked USB shell occupies the far end of the board.
        def rectangle(bounds, z):
            a, b, c, d = bounds
            return Part.makePolygon([App.Vector(x, y, z) for x, y in
                                     [(a, b), (c, b), (c, d), (a, d), (a, b)]])

        def pillar(pad, height, root):
            return Part.makeLoft([rectangle(pad, board_top + height),
                                  rectangle(root, ceiling)], True, True)

        posts = []
        if joined:
            rear = [(bx0 - 3.5, a, bx0 + 1.6, b) for a, b in [(7.5, 118), (67, 183)]]
        else:
            rear = [(ix0 + 1.6, 7.5, 32, 19.5), (ix0 + 1.6, 167.8, 32, 183)]
        for (a, b), root in zip(west, rear):
            posts.append(pillar((bx0 - 3.5, a, bx0 + 1.6, b), 0.2, root))

        # In the joined version each foot reaches the same two side planes
        # before meeting its neighbours. Continue its slopes into the lid.
        front = []
        depth = 10.0  # Leave room to taper down to the stacked USB shell.
        shoulder = ceiling - depth
        inner, outer = 113.6, ix1 - 0.6

        def retainer(pad, height, root, span):
            if not joined:
                posts.append(pillar(pad, height, root))
                return
            a, b = span
            tip = board_top + height
            posts.append(Part.makeLoft([rectangle(pad, tip),
                                       rectangle((inner, a, outer, b), shoulder)], True, True))
            front.append((a, b, (pad[1] - a) / (shoulder - tip),
                          (b - pad[3]) / (shoulder - tip)))

        for (a, b), span in zip(east, [(51, 77), (135, 153)]):
            retainer((bx1 - 1.8, a, ix1 - 0.6, b), 0.2,
                     (112, a - 6, ix1 - 0.6, b + 6), span)
        retainer((109 if joined else 106, by0 - 3.5, 114, by0 + 1.6), 0.2,
                 (101, by0 - 6.5, 117.4, by0 + 7), (8, 35))

        # Upper travel stops, with room for shell tolerances. J6 has
        # spring tabs near the mouth, so use the solid rear bridge.
        shells = []
        for ref, height in (("J4", 13.2), ("J5", 13.2), ("J6", 16.17)):
            x, y = to_mm(footprints[ref].GetPosition())
            if ref == "J6":
                y -= 3.5
                pad = (x - 0.8, y - 4, x + 3.7, y + 4)
                bounds = (x - 3.94, y - 7.55, x + 13.01, y + 7.55)
            else:
                pad = (x - 3, y - 4, x + 3, y + 4)
                bounds = (x - 6.4, y - 7.1, x + 6.4, y + 7.1)
            span = {"J4": (86, 102), "J5": (110, 125), "J6": (169, 188)}[ref]
            retainer(pad, height + 0.6, (x - 8, y - 8, min(x + 10, ix1 - 0.6), y + 8), span)
            a, b, c, d = bounds
            shells.append(box(a, b, board_top, c, d, board_top + height))
        if joined:
            # One continuous side profile. Each quadratic arch is tangent
            # to the slopes of both feet where they reach the common width.
            front.sort()
            def point(y, rise=0):
                return App.Vector(inner, y, shoulder + rise)

            edges = []
            start = point(front[0][0])
            for (_, b, _, left), (a, _, right, _) in zip(front, front[1:]):
                rise = (a - b) / (left + right)
                arch = Part.BezierCurve()
                arch.setPoles([point(b), point(b + left * rise, rise), point(a)])
                edges.extend([Part.makeLine(start, point(b)), arch.toShape()])
                start = point(a)
            outline = [start, point(front[-1][1]), point(190, depth),
                       point(8, depth), point(front[0][0])]
            edges.extend(Part.makeLine(a, b) for a, b in zip(outline, outline[1:]))
            posts.append(Part.Face(Part.Wire(edges)).extrude(App.Vector(outer - inner, 0, 0)))
        lid = lid.fuse(posts).removeSplitter()

    # KiCad's drawing Y increases down the page. Convert to component-side-up CAD.
    origin = App.Vector()
    y_axis = App.Vector(0, 1, 0)
    base = base.mirror(origin, y_axis)
    lid = lid.mirror(origin, y_axis)
    pcb = pcb.mirror(origin, y_axis)

    document = App.newDocument("FP486SwitchHousing" if with_switch else "FP486Housing")
    add_shape(document, "Base", base)
    add_shape(document, "CarrierOutline", pcb)
    # Assembled reference envelopes. Keep them out of the print exports.
    def reference(name, x, y, width, length, low, high):
        add_shape(document, name, box(x - width/2, -y - length/2, board_top + low,
                                     x + width/2, -y + length/2, board_top + high))

    reference("QMTECHBoard", fpga_x, module_y, 68.58, 83.82, 11, 12.6)
    reference("FPGAHeatsinkEstimate", fpga_x, fpga_y, 30, 30, 15, 31)
    reference("CPUAndHeatsinkEstimate", cpu_x, cpu_y, 44, 44, 0, 26)
    reference("FanEstimate", cpu_x, cpu_y, 40, 40, 26, 36)
    pin = next(pad for pad in footprints["SW2"].Pads() if pad.GetNumber() == "2")
    switch_x, switch_y = to_mm(pin.GetPosition())
    reference("PowerSwitch", switch_x, switch_y, 3.7, 8.7, 0, 3.7)
    reference("SwitchTabMidTravel", switch_x, switch_y, 1.5, 1.5, 3.7, 6.7)
    if with_switch:
        slot, sleeve, stem, thumb_cap = power_slider(switch_x, -switch_y, board_top, ceiling, top)
        switch_lid = lid.fuse(sleeve).cut(slot).removeSplitter()
        add_shape(document, "ConnectorEnvelopes", Part.makeCompound(shells).mirror(origin, y_axis))
        add_shape(document, "SwitchLid", switch_lid)
        add_shape(document, "SliderStem", stem)
        add_shape(document, "ThumbCap", thumb_cap)
        document.recompute()
        variant = "joined" if joined else "switch"
        document.saveAs(str(HERE / f"FP-486-housing-{variant}.FCStd"))
        export_stl(switch_lid, f"FP-486-lid-{variant}.stl", invert=True)
        # Small matching slot and sleeve for a dry fit with the same stem and cap.
        sample = box(switch_x - 12, -switch_y - 18, ceiling,
                     switch_x + 12, -switch_y + 18, top)
        export_stl(sample.fuse(sleeve).cut(slot).removeSplitter(),
                   "FP-486-switch-sample.stl", invert=True)
        stem = stem.copy()
        stem.rotate(origin, App.Vector(1, 0, 0), 90)
        export_stl(stem, "FP-486-switch-stem.stl")
        export_stl(thumb_cap, "FP-486-switch-cap.stl")
    else:
        add_shape(document, "Lid", lid)
        document.recompute()
        document.saveAs(str(HERE / "FP-486-housing.FCStd"))
        export_stl(base, "FP-486-base.stl")
        export_stl(lid, "FP-486-lid.stl", invert=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--switch", action="store_true", help="generate the alternate switch lid")
    main(parser.parse_args().switch)
