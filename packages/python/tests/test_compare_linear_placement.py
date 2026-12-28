"""IFC4.3 polyline stations on independent files and pinned revisions (#158)."""

import math
from decimal import Decimal, localcontext

import pytest

import slopifc
from slopifc import Ref, TypedValue


LAMP = """ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','',(''),(''),'','','');
FILE_SCHEMA(('IFC4X3_ADD2'));
ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',$,'Path',$,$,$,$,$,$);
#2=IFCCARTESIANPOINT((0.,0.,0.));
#3=IFCCARTESIANPOINT((100.,0.,0.));
#4=IFCPOLYLINE((#2,#3));
#5=IFCAXIS2PLACEMENT3D(#2,$,$);
#6=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),$,$,$,#4);
#7=IFCAXIS2PLACEMENTLINEAR(#6,$,$);
#8=IFCLINEARPLACEMENT($,#7,$);
#9=IFCLIGHTFIXTURE('0000000000000000000002',$,'Lamp',$,$,#8,$,$,$);
ENDSEC;
END-ISO-10303-21;
"""


def extra(rows, source=LAMP):
    return source.replace("ENDSEC;\nEND-ISO", rows + "\nENDSEC;\nEND-ISO")


def check(report, changed=0, unresolved=0):
    assert report.summary["status"] == ("partial" if unresolved else "complete")
    assert report.summary["counts"]["products"] == {
        "added": 0, "removed": 0, "changed": changed, "unresolved": unresolved,
    }
    rows = report.page("entries")["rows"]
    if not unresolved:
        assert [row["kind"] for row in rows] == ["placement_changed"] * changed
    return rows


def independent(before, after, changed=0, unresolved=0, **options):
    with (
        slopifc.open_for_edit_bytes(before.encode()) as a,
        slopifc.open_for_edit_bytes(after.encode()) as b,
        a.acquire_view() as x,
        b.acquire_view() as y,
        slopifc.compare(x, y, **options) as report,
    ):
        return check(report, changed, unresolved)


def revisions(left, right, changed=0, unresolved=0, indexed=False, **options):
    with (
        slopifc.compare(left, right, **options) as normal,
        slopifc.compare(left, right, fast_path_off=True, **options) as full,
    ):
        if indexed:
            assert normal.fast_path
        assert normal.content_summary_bytes == full.content_summary_bytes
        assert normal.page("products")["rows"] == full.page("products")["rows"]
        rows = check(normal, changed, unresolved)
        assert rows == full.page("entries")["rows"]
        return rows


def test_issue_158_independent_files_and_equivalent_placements():
    independent(LAMP, LAMP)
    moved = LAMP.replace("(10.)", "(20.)")
    row, = independent(LAMP, moved, changed=1)
    assert row["before"]["value"].startswith("origin_m (10, 0, 0)")
    assert row["after"]["value"].startswith("origin_m (20, 0, 0)")
    assert row["detail"] == "tolerance_m 1e-9"
    # Changes in encoding and in the unused length of the directrix are quiet.
    independent(LAMP, LAMP.replace("IFCLENGTHMEASURE", "IFCNONNEGATIVELENGTHMEASURE")
                .replace("100.", "120.").replace("#4", "#104"))
    independent(LAMP, LAMP.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#5)")
                .replace("((0.,0.,0.))", "((10.,0.,0.))"))
    independent(LAMP, LAMP.replace("(10.)", "(10.0000000001)"))
    independent(LAMP, LAMP.replace("(10.)", "(10.00000001)"), changed=1)
    independent(LAMP, LAMP.replace(",0.,0.))", ",0.))"))
    independent(LAMP, LAMP.replace("($,#7,$)", "($,#7,#5)"))


def test_offsets_axes_and_mixed_parents():
    source = extra("""#10=IFCCARTESIANPOINT((100.,200.,300.));
#11=IFCAXIS2PLACEMENT3D(#10,$,$);
#12=IFCLOCALPLACEMENT($,#11);
#13=IFCDIRECTION((0.,1.,0.));
#14=IFCCARTESIANPOINT((1.,2.,3.));
#15=IFCAXIS2PLACEMENT3D(#14,$,$);
#16=IFCLOCALPLACEMENT(#8,#15);""")
    source = (source.replace("(100.,0.,0.)", "(0.,100.,0.)")
              .replace("(10.),$,$,$", "(3.),4.,6.,2.")
              .replace("($,#7,$)", "(#12,#7,$)"))
    rotated = source.replace("(#6,$,$)", "(#6,$,#13)")
    row, = independent(source, rotated, changed=1)
    assert row["before"]["value"].startswith("origin_m (96, 205, 306) x (0, 1, 0)")
    assert row["after"]["value"].startswith("origin_m (96, 205, 306) x (-1, 0, 0)")
    row, = independent(rotated, rotated.replace("$,#8,$", "$,#16,$"), changed=1)
    assert row["after"]["value"].startswith("origin_m (95, 203, 309)")
    independent(source, source.replace("100.,200.", "101.,200."), changed=1)
    independent(source, source.replace("(#6,$,$)", "(#6,#13,$)"), changed=1)


@pytest.mark.parametrize("dimension", [2, 3])
@pytest.mark.parametrize(("left_parent", "right_parent"), [
    ("$", "$"), ("#20", "#20"), ("#21", "#28"), ("#24", "$"),
])
def test_survey_offsets_preserve_position_and_tolerance(dimension, left_parent, right_parent):
    # At this northing adjacent f64 values are about 1.86 nm apart. The
    # same world position can round differently before and after an offset.
    z = ",0." if dimension == 3 else ""
    base = (LAMP.replace("((0.,0.,0.))", f"((500000.,9000000.2{z}))")
            .replace("(100.,0.,0.)", f"(500100.,9000000.2{z})")
            .replace("(10.),$,$,$", "(10.),0.1,$,$"))
    # Compare a common rotated parent, equivalent local and linear +45°
    # parents, and cancelling +45°/-45° parents against an unparented lamp.
    base = extra("""#16=IFCCARTESIANPOINT((0.,0.,0.));
#17=IFCDIRECTION((0.,0.,1.));
#18=IFCDIRECTION((1.,1.,0.));
#19=IFCAXIS2PLACEMENT3D(#16,#17,#18);
#20=IFCLOCALPLACEMENT($,#31);
#21=IFCLOCALPLACEMENT($,#19);
#22=IFCDIRECTION((1.,-1.,0.));
#23=IFCAXIS2PLACEMENT3D(#16,#17,#22);
#24=IFCLOCALPLACEMENT(#21,#23);
#25=IFCCARTESIANPOINT((1.,1.,0.));
#26=IFCPOLYLINE((#16,#25));
#27=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#26);
#28=IFCLINEARPLACEMENT($,#29,$);
#29=IFCAXIS2PLACEMENTLINEAR(#27,$,$);
#30=IFCCARTESIANPOINT((100000.,200000.,0.));
#31=IFCAXIS2PLACEMENT3D(#30,#17,#32);
#32=IFCDIRECTION((3.,4.,0.));""", base.replace("($,#7,$)", f"({left_parent},#7,$)"))
    for lateral, tolerance, changed in [
        ("0.", None, 0), ("0.0000000011", None, 1),
        ("-0.000999999", 0.001, 0), ("-0.001", 0.001, 0), ("-0.001000001", 0.001, 1),
    ]:
        source = extra(f"""#10=IFCCARTESIANPOINT((500000.,9000000.3{z}));
#11=IFCCARTESIANPOINT((500100.,9000000.3{z}));
#12=IFCPOLYLINE((#10,#11));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),{lateral},$,$,#12);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT({right_parent},#14,$);""", base)
        options = {} if tolerance is None else {"geometry_tolerance_metres": tolerance}
        independent(source, source.replace("$,#8,$", "$,#15,$"), changed=changed, **options)
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
            model.commit([(9, 5, Ref(15))])
            with model.acquire_view() as after:
                revisions(before, after, changed=changed, indexed=True, **options)


@pytest.mark.parametrize("linear", [False, True])
@pytest.mark.parametrize("millimetres", [False, True])
@pytest.mark.parametrize(("a", "b", "pairs"), [
    (3, 4, 1), (1, 1, 1), (1, 2, 1), (31, 6, 1), (1, 4, 96), (1, 4, 128),
])
def test_inverse_rotations_keep_survey_children_and_cached_parents_precise(linear, millimetres, a, b, pairs):
    # The other fixture shares the first rotation, so its cached frame is
    # also used as a parent. The inverse rotation must undo it exactly enough
    # to distinguish displacements a nanometre either side of 1 mm.
    x, y, end = (("500000000.", "9000000000.", "600000000.") if millimetres
                 else ("500000.", "9000000.", "600000."))
    base = (LAMP.replace("((0.,0.,0.))", f"(({x},{y},0.))")
            .replace("((100.,0.,0.))", f"(({end},{y},0.))")
            .replace("(10.)", "(0.)").replace("($,#7,$)", "(#17,#7,$)"))
    if not linear:
        base = base.replace("IFCLINEARPLACEMENT(#17,#7,$)", "IFCLOCALPLACEMENT(#17,#5)")
    if pairs > 1:
        # Extend the first inverse pair up to the 256-link parent limit.
        parent = 17
        chain = []
        for i in range(2 * (pairs - 1)):
            chain.append(f"#{100 + i}=IFCLOCALPLACEMENT(#{parent},#{13 if i % 2 == 0 else 16});")
            parent = 100 + i
        base = extra("\n".join(chain), base.replace("PLACEMENT(#17,", f"PLACEMENT(#{parent},"))
    if millimetres:
        base = extra("""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);""", base.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30"))
    below, above = (("8999999999.000001", "9000000001.000001") if millimetres
                    else ("8999999.999000001", "9000000.001000001"))
    scale = 1000 if millimetres else 1
    floor_cases = [(str(Decimal(y) + Decimal(move) * scale), changed)
                   for move, changed in [("9.9999999e-10", 0), ("1e-9", 0), ("1.00000001e-9", 1), ("-1e-9", 0)]]
    for northing, changed in [(y, 0), (below, 0), (above, 1), *floor_cases]:
        source = extra(f"""#10=IFCCARTESIANPOINT((0.,0.,0.));
#11=IFCDIRECTION((0.,0.,1.));
#12=IFCDIRECTION(({a}.,{b}.,0.));
#13=IFCAXIS2PLACEMENT3D(#10,#11,#12);
#14=IFCLOCALPLACEMENT($,#13);
#15=IFCDIRECTION(({a}.,-{b}.,0.));
#16=IFCAXIS2PLACEMENT3D(#10,#11,#15);
#17=IFCLOCALPLACEMENT(#14,#16);
#18=IFCCARTESIANPOINT(({x},{northing},0.));
#19=IFCAXIS2PLACEMENT3D(#18,$,$);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCLIGHTFIXTURE('0000000000000000000000',$,'Other',$,$,#14,$,$,$);""", base)
        options = {"geometry_tolerance_metres": 0.001} if northing in (below, above) else {}
        independent(source, source.replace("$,#8,$", "$,#20,$"), changed=changed, **options)
        if pairs > 1 and northing == y:
            # Rotate the last parent by about 1e-14 radian. The child
            # moves about 90 nm even though the angle alone is tiny.
            last = f"#{parent}=IFCLOCALPLACEMENT(#{parent - 1},#16);"
            rotated = extra("""#40=IFCDIRECTION((1.00000000000004,-3.99999999999999,0.));
#41=IFCAXIS2PLACEMENT3D(#10,#11,#40);""", source.replace(last, last.replace("#16", "#41")))
            independent(source, rotated, changed=1)
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
            revisions(before, before, indexed=True)
            model.commit([(9, 5, Ref(20))])
            with model.acquire_view() as after:
                revisions(before, after, changed=changed, indexed=True, **options)


@pytest.mark.parametrize(("northing", "changed"), [
    ("8954757.", 0), ("8954757.000999999", 0), ("8954756.998999999", 1),
])
def test_single_survey_rotation_agrees_with_direct_position(northing, changed):
    # (399, 40) has length 401. Rotating (0, 401 * 22443) and translating
    # east by 1,000,000 gives the exact position (102280, 8954757).
    source = extra(f"""#10=IFCCARTESIANPOINT((1000000.,0.,0.));
#11=IFCDIRECTION((0.,0.,1.));
#12=IFCDIRECTION((399.,40.,0.));
#13=IFCAXIS2PLACEMENT3D(#10,#11,#12);
#14=IFCLOCALPLACEMENT($,#13);
#15=IFCCARTESIANPOINT((102280.,{northing},0.));
#16=IFCAXIS2PLACEMENT3D(#15,#11,#12);
#17=IFCLOCALPLACEMENT($,#16);""",
                   LAMP.replace("((0.,0.,0.))", "((-10.,8999643.,0.))")
                   .replace("(100.,0.,0.)", "(90.,8999643.,0.)").replace("($,#7,$)", "(#14,#7,$)"))
    options = {} if northing == "8954757." else {"geometry_tolerance_metres": 0.001}
    independent(source, source.replace("$,#8,$", "$,#17,$"), changed=changed, **options)
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
        model.commit([(9, 5, Ref(17))])
        with model.acquire_view() as after:
            revisions(before, after, changed=changed, indexed=True, **options)


@pytest.mark.parametrize("measure", ["IFCLENGTHMEASURE", "IFCNONNEGATIVELENGTHMEASURE"])
@pytest.mark.parametrize(("distance", "turned"), [
    ("10.00000000009999", False), ("10.0000000001", False), ("10.00000000010001", True),
    # Both of these round to the same f64. Only the latter exceeds the slack.
    ("10.0000000001000000000001", False), ("10.000000000100000000002", True),
])
def test_step_station_snap_agrees_with_product_geometry(measure, distance, turned):
    source = extra(f"""#10=IFCCARTESIANPOINT((10.,100.,0.));
#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-7,#5,$);
#12=IFCBLOCK(#5,2.,1.,1.);
#13=IFCSHAPEREPRESENTATION(#11,'Body','CSG',(#12));
#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));
#15=IFCPOINTBYDISTANCEEXPRESSION({measure}({distance}),1.,$,$,#4);
#16=IFCAXIS2PLACEMENTLINEAR(#15,$,$);
#17=IFCLINEARPLACEMENT($,#16,$);""",
                   LAMP.replace("100.,0.,0.", "10.,0.,0.").replace("#2,#3", "#2,#3,#10")
                   .replace("(10.),$,$,$", "(10.),1.,$,$").replace("$,#8,$,$,$", "$,#8,#14,$,$"))
    target = source.replace("$,#8,#14", "$,#17,#14")
    independent(source, target, changed=int(turned), geometry_tolerance_metres=0.001)
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
        model.commit([(9, 5, Ref(17))])
        with model.acquire_view() as after:
            revisions(before, after, changed=int(turned), indexed=True, geometry_tolerance_metres=0.001)
    with slopifc.open_bytes(target.encode()) as file:
        geometry = file.prepare_geometry()
        matrix = geometry.world_from_model @ geometry.instances.matrices[0]
        assert matrix[:3, 0] == pytest.approx([0, 1, 0] if turned else [1, 0, 0])
        assert matrix[:3, 3] == pytest.approx([9, 1e-10, 0] if turned else [10, 1, 0], abs=1e-12)


@pytest.mark.parametrize("z", ["", ",0."])
@pytest.mark.parametrize("north", [0, 6000000])
@pytest.mark.parametrize(("station", "turned"), [
    ("10.0995", False), ("10.1", False),
    # The same f64 station falls on opposite sides of the STEP snap boundary.
    ("10.100000000101", False), ("10.100000000101000000002", True),
    ("10.1005", True), ("110.1", True),
    ("120.", False),  # Two-point line extends beyond its last vertex.
])
def test_offset_curve_follows_polyline_frame_at_survey_bend(z, north, station, turned):
    refs = "#10,#11" if station == "120." else "#10,#11,#12"
    source = extra(f"""#10=IFCCARTESIANPOINT((500000.,{north}.{z}));
#11=IFCCARTESIANPOINT((500000.,{north + 10}.1{z}));
#12=IFCCARTESIANPOINT((500100.,{north + 10}.1{z}));
#13=IFCPOLYLINE(({refs}));
#14=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),2.,$,$,#13);
#15=IFCOFFSETCURVEBYDISTANCES(#13,(#14),$);
#16=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-7,#5,$);
#17=IFCBLOCK(#5,2.,1.,1.);
#18=IFCSHAPEREPRESENTATION(#16,'Body','CSG',(#17));
#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));""",
                   LAMP.replace("(10.),$,$,$,#4", f"({station}),-2.,$,$,#15")
                   .replace("$,#8,$,$,$", "$,#8,#19,$,$"))
    # Cancelling the lateral offset in the placement must restore the direct
    # frame, even when f64 endpoint subtraction would pick the next segment.
    for model in (source, source.replace("-2.,$,$,#15", "$,$,$,#13")):
        with slopifc.open_bytes(model.encode()) as file:
            geometry = file.prepare_geometry()
            matrix = geometry.world_from_model @ geometry.instances.matrices[0]
            assert matrix[:3, 0] == pytest.approx([1, 0, 0] if turned else [0, 1, 0], abs=1e-8)
            x, y = (float(station) - 10.1, 10.1) if turned else (0, float(station))
            assert matrix[:3, 3] == pytest.approx([500000 + x, north + y, 0], abs=1e-7)


def test_survey_offsets_through_local_children():
    source = extra("""#10=IFCCARTESIANPOINT((0.,0.1,0.));
#11=IFCAXIS2PLACEMENT3D(#10,$,$);
#12=IFCLOCALPLACEMENT(#8,#11);
#13=IFCLOCALPLACEMENT(#12,#11);
#14=IFCLOCALPLACEMENT(#13,#11);
#15=IFCCARTESIANPOINT((500010.2,9000000.6,0.));
#16=IFCAXIS2PLACEMENT3D(#15,$,$);
#17=IFCLOCALPLACEMENT($,#16);""",
                   LAMP.replace("((0.,0.,0.))", "((500000.,9000000.2,0.))")
                   .replace("(100.,0.,0.)", "(500100.,9000000.2,0.)")
                   .replace("(10.),$,$,$", "(10.1),0.1,$,0.1").replace("$,#8,$", "$,#14,$"))
    independent(source, source.replace("$,#14,$", "$,#17,$"))
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
        model.commit([(9, 5, Ref(17))])
        with model.acquire_view() as after:
            revisions(before, after, indexed=True)


@pytest.mark.parametrize("north", [0, 6000000, -6000000])
@pytest.mark.parametrize("station", ["100.", "13.12345678"])
@pytest.mark.parametrize("correction", ["1e-20", "0", "-1e-20"])
def test_inclusive_station_boundary_survives_translation(north, station, correction):
    # At station 100 the incoming segment owns the full 1e-9 snap interval.
    # A lateral offset makes choosing the wrong tangent visible in the origin.
    span = Decimal(station) * Decimal("0.99999999999") + Decimal(correction)
    end = Decimal(north) + span
    turned = Decimal(correction) < 0
    source = extra(f"""#10=IFCCARTESIANPOINT((501000.,{end},0.));
#11=IFCCARTESIANPOINT((0.,0.,0.));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({span}),1.,$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""",
                   LAMP.replace("((0.,0.,0.))", f"((500000.,{north}.,0.))")
                   .replace("((100.,0.,0.))", f"((500000.,{end},0.))")
                   .replace("#2,#3", "#2,#3,#10").replace("(10.),$,$,$", f"({station}),1.,$,$")
                   .replace("IFCAXIS2PLACEMENT3D(#2", "IFCAXIS2PLACEMENT3D(#11"))
    if station != "100.":
        source = extra(f"#12=IFCCARTESIANPOINT((500000.,{north + 1}.25,0.));",
                       source.replace("#2,#3", "#2,#12,#3"))
    check_placement_threshold(source, int(turned))
    matrix = prepared_linear_matrix(source)
    assert matrix[:3, 0] == pytest.approx([1, 0, 0] if turned else [0, 1, 0], abs=1e-8)
    position = [500000, float(end) + 1, 0] if turned else [499999, float(end), 0]
    assert matrix[:3, 3] == pytest.approx(position, abs=1e-7)


def prepared_linear_matrix(source):
    rendered = extra("""#16=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-7,#5,$);
#17=IFCBLOCK(#5,2.,1.,1.);
#18=IFCSHAPEREPRESENTATION(#16,'Body','CSG',(#17));
#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));""",
                     source.replace("$,#8,$,$,$", "$,#8,#19,$,$").replace("$,#15,$,$,$", "$,#15,#19,$,$"))
    with slopifc.open_bytes(rendered.encode()) as file:
        geometry = file.prepare_geometry()
        return geometry.world_from_model @ geometry.instances.matrices[0]


@pytest.mark.parametrize(("direction", "station"), [((3, 4), 7), ((3, 4, 0), 7), ((0, 3, 4), 12)])
@pytest.mark.parametrize("north", [0, 6000000])
@pytest.mark.parametrize("shift", ["-1e-14", "0", "1e-14"])
def test_diagonal_bend_keeps_tangent_after_midpoint_insertion(direction, station, north, shift):
    # The first span is exactly one snap allowance shorter than the station.
    span = station * Decimal("0.99999999999")
    distance = Decimal(station) + Decimal(shift)

    def point(length, east=0):
        return ",".join(str(start + length * component / 5)
                        for start, component in zip((east, north, 0), direction))

    source = extra(f"""#10=IFCCARTESIANPOINT(({point(span, 1000)}));
#11=IFCCARTESIANPOINT((0.,0.,0.));
#12=IFCCARTESIANPOINT(({point(span / 2)}));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({distance}),1.,$,$,#20);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);
#20=IFCPOLYLINE((#2,#12,#3,#10));""",
                   LAMP.replace("((0.,0.,0.))", f"(({point(Decimal(0))}))")
                   .replace("((100.,0.,0.))", f"(({point(span)}))")
                   .replace("#2,#3", "#2,#3,#10").replace("(10.),$,$,$", f"({distance}),1.,$,$")
                   .replace("IFCAXIS2PLACEMENT3D(#2", "IFCAXIS2PLACEMENT3D(#11"))
    check_placement_threshold(source, 0)
    expected = [v / 5 for v in direction] + [0] * (3 - len(direction))
    if distance > station:
        expected = [1, 0, 0]
    original = prepared_linear_matrix(source)
    split = prepared_linear_matrix(source.replace("$,#8,$", "$,#15,$"))
    assert original[:3, 0] == pytest.approx(expected, abs=1e-7)
    assert split == pytest.approx(original, abs=1e-7)


@pytest.mark.parametrize(("station", "rise", "fraction", "east", "north"), [
    ("7.", "1e-17", "0.5", "0.", 0),
    ("7.", "1e-28", "0.5", "0.", 9000000),
    ("7.", "1e-34", "0.3", "0.", 0),
    ("100.", "0.", None, "0.", 0),
    ("2000000.", "1e-28", "0.2", "0.", 0),
    ("7.12345678901234567890123456789", "0.", "0.2", "500000.12345678901234567890123456789012345", 9000000),
])
@pytest.mark.parametrize("z", ["", ",0."])
@pytest.mark.parametrize("shift", ["-1e-11", -1, 0, 1, "1e-11"])
def test_bend_snap_after_subdivision(station, rise, fraction, east, north, z, shift):
    # Vary the station by one unit in the 64th significant place, then
    # cross even the bends where the rise contributes more than that.
    with localcontext() as ctx:
        ctx.prec = 115
        d, rise, east = map(Decimal, (station, rise, east))
        run = d * Decimal("0.99999999999")
        distance = d + (Decimal(shift) if isinstance(shift, str) else Decimal(shift).scaleb(d.adjusted() - 63))
        length = (run ** 2 + rise ** 2).sqrt()
        turned = distance - length > distance * Decimal("1e-11")
        mid_x = east + (run * Decimal(fraction) if fraction else Decimal("0." + "3" * 37))
        mid_y = north + rise * Decimal(fraction or "0")
        end_x, end_y = east + run, north + rise
    source = extra(f"""#10=IFCCARTESIANPOINT(({end_x:f},{north + 10}.{z}));
#11=IFCCARTESIANPOINT((0.,0.,0.));
#12=IFCCARTESIANPOINT(({mid_x:f},{mid_y:f}{z}));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({distance:f}),1.,$,$,#20);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);
#20=IFCPOLYLINE((#2,#12,#3,#10));""",
                   LAMP.replace("((0.,0.,0.))", f"(({east:f},{north}.{z}))")
                   .replace("((100.,0.,0.))", f"(({end_x:f},{end_y:f}{z}))")
                   .replace("#2,#3", "#2,#3,#10").replace("(10.),$,$,$", f"({station}),1.,$,$")
                   .replace("IFCAXIS2PLACEMENT3D(#2", "IFCAXIS2PLACEMENT3D(#11"))
    check_placement_threshold(source, int(turned))
    original = prepared_linear_matrix(source)
    split = prepared_linear_matrix(source.replace("$,#8,$", "$,#15,$"))
    assert original[:3, 0] == pytest.approx([1, 0, 0], abs=1e-8)
    assert split[:3, 0] == pytest.approx([0, 1, 0] if turned else [1, 0, 0], abs=1e-8)
    position = ([float(end_x) - 1, north + float(distance - length), 0] if turned
                else [float(end_x), north + 1, 0])
    assert split[:3, 3] == pytest.approx(position, abs=1e-7)


@pytest.mark.parametrize(("ratio", "use_x"), [
    ("0.999999E-12", False), ("1.E-12", False),
    ("1.00000000000000001E-12", True), ("1.000001E-12", True),
])
def test_linear_default_reference_uses_step_angular_cutoff(ratio, use_x):
    # Projecting local X points towards -Y. Falling back to local Y
    # reverses that direction, even though the axis itself barely moves.
    source = extra(f"""#10=IFCDIRECTION((1.,{ratio},0.));
#11=IFCDIRECTION((0.,-1.,0.));
#14=IFCAXIS2PLACEMENTLINEAR(#6,#10,#11);
#15=IFCLINEARPLACEMENT($,#14,$);""", LAMP.replace("(#6,$,$)", "(#6,#10,$)"))
    check_placement_threshold(source, int(not use_x))
    default = prepared_linear_matrix(source)
    explicit = prepared_linear_matrix(source.replace("$,#8,$", "$,#15,$"))
    assert explicit[1, 0] == pytest.approx(-1)
    assert default[1, 0] == pytest.approx(-1 if use_x else 1)


@pytest.mark.parametrize("split", [False, True])
def test_extreme_linear_translation_is_unresolved(split):
    # A metre disappears on the diagonal at 1e110. At 1e61, inserting
    # an exact midpoint can instead manufacture a nanometre-scale move.
    distance = "1.E61" if split else "1.E110"
    source = LAMP.replace("100.,0.,0.", f"{distance},{distance},0.").replace("(10.)", f"({distance})")
    if split:
        source = extra("""#10=IFCCARTESIANPOINT((1.E61,4.E61,0.));
#11=IFCCARTESIANPOINT((5.E60,5.E60,0.));
#12=IFCPOLYLINE((#2,#11,#3,#10));""", source.replace("#2,#3", "#2,#3,#10"))
    source = extra(f"""#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({distance}),{'$' if split else '1.'},$,$,#{12 if split else 4});
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", source)
    target = source.replace("$,#8,$", "$,#15,$")
    for left, right in [(source, target), (target, source)]:
        row, = independent(left, right, unresolved=1)
        assert row["kind"] == "unsupported"
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        model.commit([(9, 5, Ref(15))])
        with model.acquire_view() as edited:
            for left, right in [(base, edited), (base, edited), (edited, base), (base, base)]:
                row, = revisions(left, right, unresolved=1, indexed=True)
                assert row["kind"] == "unsupported"


def test_extreme_translation_before_cancellation():
    source = LAMP.replace("(10.),$,$,$", "(1.E61),$,$,-1.E61")
    independent(source, source, unresolved=1)
    parents = extra("""#10=IFCCARTESIANPOINT((1.E61,0.,0.));
#11=IFCCARTESIANPOINT((-1.E61,0.,0.));
#12=IFCAXIS2PLACEMENT3D(#10,$,$);
#13=IFCAXIS2PLACEMENT3D(#11,$,$);
#14=IFCLOCALPLACEMENT($,#12);
#15=IFCLOCALPLACEMENT(#14,#13);""", LAMP.replace("($,#7,$)", "(#15,#7,$)"))
    independent(parents, parents, unresolved=1)
    independent(LAMP, LAMP.replace("100.,0.,0.", "1.E110,0.,0."))


@pytest.mark.parametrize(("prefix", "station", "unresolved"), [
    ("$", "1.E14", 1),
    (".MICRO.", "1.E18", 0),
    (".NANO.", "1.E20", 1),
])
def test_linear_translation_limits_in_metres_and_model_units(prefix, station, unresolved):
    source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,{prefix},.METRE.);""",
                   LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30")
                   .replace("(10.)", f"({station})"))
    independent(source, source, unresolved=unresolved)


@pytest.mark.parametrize("power", [82, 83, 93, 94, 140])
def test_large_station_crosses_bend_in_last_significant_digit(power):
    # The allowance and station grid scales become negative at 83 and 94.
    run = f"9.9999999999E+{power - 1}"
    station = f"1.E+{power}"
    beyond = f"1.{'0' * 62}1E+{power}"
    source = extra(f"""#10=IFCCARTESIANPOINT(({run},{station},0.));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({beyond}),$,$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""",
                   LAMP.replace("100.,0.,0.", f"{run},0.,0.")
                   .replace("(10.)", f"({station})").replace("#2,#3", "#2,#3,#10"))
    check_placement_threshold(source, 1)
    assert prepared_linear_matrix(source)[:3, 0] == pytest.approx([1, 0, 0])
    assert prepared_linear_matrix(source.replace("$,#8,$", "$,#15,$"))[:3, 0] == pytest.approx([0, 1, 0])


@pytest.mark.parametrize(("start", "end", "expected"), [
    ("0.,0.", "1.00000000001E100,8.E53", 1e100),
    ("1.E100,8.E53", "2.00000000001E100,1.6E54", 2e100),
])
def test_zero_origin_does_not_widen_snap_interval(start, end, expected):
    # The rise adds about 3.2 grid units beyond the early snap edge.
    source = extra("#10=IFCCARTESIANPOINT((0.,0.,0.));",
                   LAMP.replace("((0.,0.,0.))", f"(({start},0.))")
                   .replace("((100.,0.,0.))", f"(({end},0.))")
                   .replace("(10.)", "(1.E100)").replace("IFCAXIS2PLACEMENT3D(#2", "IFCAXIS2PLACEMENT3D(#10"))
    assert prepared_linear_matrix(source)[0, 3] == pytest.approx(expected, rel=1e-14)


@pytest.mark.parametrize("rise", ["0.", "1.E-34"])
def test_snap_before_bend_distinguishes_exact_and_irrational_spans(rise):
    # Both tangents point east. At the early edge only the origin reveals
    # whether the extra length from the rise prevented a snap.
    source = extra(f"""#10=IFCCARTESIANPOINT((7.00000000007,10.,0.));
#11=IFCCARTESIANPOINT((2.100000000021,{Decimal(rise) * 3 / 10:f},0.));""",
                   LAMP.replace("100.,0.,0.", f"7.00000000007,{rise},0.")
                   .replace("(10.)", "(7.)").replace("#2,#3", "#2,#11,#3,#10"))
    expected = 7.00000000007 if not Decimal(rise) else 7.
    assert prepared_linear_matrix(source)[0, 3] == pytest.approx(expected, abs=1e-13)


@pytest.mark.parametrize("token", ["1_0.", "0x1.0p1", "+.5", "1.E1_0"])
def test_placement_numbers_require_one_step_token(token):
    for source in [
        LAMP.replace("(10.)", f"({token})"),
        LAMP.replace("(10.),$", f"(10.),{token}"),
        LAMP.replace("100.,0.,0.", f"{token},0.,0."),
        extra(f"#10=IFCDIRECTION(({token},1.,0.));", LAMP.replace("(#6,$,$)", "(#6,$,#10)")),
    ]:
        with pytest.raises(ValueError, match="malformed STEP token"):
            prepared_linear_matrix(source)
        entries = independent(source, source, unresolved=1, categories=["placement"])
        assert [row["kind"] for row in entries] == ["unsupported"]
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
            for _ in range(2):
                revisions(pin, pin, unresolved=1, indexed=True, categories=["placement"])


@pytest.mark.parametrize("station", ["10", "+10", "1e1", "+1.0E+1", "100.E-1"])
def test_step_station_number_spellings(station):
    source = LAMP.replace("(10.),$", f"({station}),-2.E+0")
    independent(source, LAMP.replace("(10.),$", "(10.),-2."))
    assert prepared_linear_matrix(source)[:3, 3] == pytest.approx([10, -2, 0])


@pytest.mark.parametrize(("options", "approach_changed"), [
    ({}, 1), ({"geometry_tolerance_metres": 0.001}, 0),
])
def test_survey_bend_keeps_incoming_tangent(options, approach_changed):
    # The first segment is exactly 10.1 m. Subtracting already rounded
    # northings makes it too short even with the existing station slack.
    source = extra("""#10=IFCCARTESIANPOINT((500100.,6000010.1,0.));
#11=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.0995),1.,$,$,#4);
#12=IFCAXIS2PLACEMENTLINEAR(#11,$,$);
#13=IFCLINEARPLACEMENT($,#12,$);
#14=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.1005),1.,$,$,#4);
#15=IFCAXIS2PLACEMENTLINEAR(#14,$,$);
#16=IFCLINEARPLACEMENT($,#15,$);""",
                   LAMP.replace("((0.,0.,0.))", "((500000.,6000000.,0.))")
                   .replace("(100.,0.,0.)", "(500000.,6000010.1,0.)")
                   .replace("#2,#3", "#2,#3,#10").replace("(10.),$,$,$", "(10.1),1.,$,$"))
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as bend:
        for placement, changed in [(13, approach_changed), (16, 1)]:
            target = source.replace("$,#8,$", f"$,#{placement},$")
            before, after = (target, source) if placement == 13 else (source, target)
            rows = independent(before, after, changed=changed, **options)
            model.commit([(9, 5, Ref(placement))])
            with model.acquire_view() as other:
                left, right = (other, bend) if placement == 13 else (bend, other)
                revisions(left, right, changed=changed, indexed=True, **options)
            if placement == 16:
                assert rows[0]["before"]["value"].startswith("origin_m (499999, 6000010.1, 0) x (0, 1, 0)")
                assert rows[0]["after"]["value"].startswith("origin_m (500000.0005, 6000011.1, 0) x (1, 0, 0)")
        # A station edit also goes through the anonymous-geometry path.
        model.commit([(9, 5, Ref(8)), (6, 0, TypedValue("IfcLengthMeasure", 10.1005))])
        with model.acquire_view() as after:
            revisions(bend, after, changed=1, **options)
    # The existing snap allowance is 1.01e-10 here, regardless of northing.
    independent(source, source.replace("(10.1)", "(10.10000000009)"), **options)
    independent(source, source.replace("(10.1)", "(10.10000000011)"), changed=1, **options)


@pytest.mark.parametrize("options", [{}, {"geometry_tolerance_metres": 0.001}])
def test_extended_survey_line_preserves_direction_and_real_lateral_move(options):
    source = extra("""#10=IFCCARTESIANPOINT((500010.,6000001.,0.));
#11=IFCPOLYLINE((#2,#10));
#12=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(284832.65),0.,$,$,#11);
#13=IFCAXIS2PLACEMENTLINEAR(#12,$,$);
#14=IFCLINEARPLACEMENT($,#13,$);
#15=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(284832.65),-0.00101,$,$,#11);
#16=IFCAXIS2PLACEMENTLINEAR(#15,$,$);
#17=IFCLINEARPLACEMENT($,#16,$);""",
                   LAMP.replace("((0.,0.,0.))", "((500000.,6000000.,0.))")
                   .replace("(100.,0.,0.)", "(500001.,6000000.1,0.)")
                   .replace("(10.),$,$,$", "(284832.65),0.,$,$"))
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        for placement, changed in [(14, 0), (17, 1)]:
            independent(source, source.replace("$,#8,$", f"$,#{placement},$"), changed=changed, **options)
            model.commit([(9, 5, Ref(placement))])
            with model.acquire_view() as edited:
                revisions(base, edited, changed=changed, indexed=True, **options)


@pytest.mark.parametrize("north", ["9000000.0", "9000000.0123456789012345678901234567890123456789"])
@pytest.mark.parametrize("z", ["", ",0."])
def test_extended_line_keeps_slope_between_equal_rounded_northings(north, z):
    # A rise of 1e-28 over one metre adds 1e-23 m at the station. The
    # longer spelling exceeds the checked decimal coefficient's capacity.
    with localcontext() as ctx:
        ctx.prec = 70
        n = Decimal(north)
        slope = Decimal("1e-28")
        for long_end, short_end, sign, changed in [
            (n + 100 * slope, n + slope, -1, 0),  # Same line, shorter defining segment.
            (n, n + slope, 1, 1),  # The slope takes the move above the limit.
            (n, n, 1, 0),  # An exponent change alone leaves the line horizontal.
        ]:
            base = (LAMP.replace("((0.,0.,0.))", f"((0.,{north}{z}))")
                    .replace("((100.,0.,0.))", f"((100.,{long_end:f}{z}))")
                    .replace("IFCAXIS2PLACEMENT3D(#2", "IFCAXIS2PLACEMENT3D(#12")
                    .replace("(10.)", "(100000.)"))
            for limit in (Decimal("1e-9"), Decimal("1.497e-9")):
                source = extra(f"""#10=IFCCARTESIANPOINT((1.,{1000 * short_end:f}E-3{z}));
#11=IFCPOLYLINE((#2,#10));
#12=IFCCARTESIANPOINT((0.,0.,0.));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(100000.),{sign * limit:f},$,$,#11);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", base)
                if limit == Decimal("1e-9"):
                    check_placement_threshold(source, changed)
                else:
                    check_placement_threshold(source, changed, float(limit), "override",
                                              geometry_tolerance_metres=float(limit))


@pytest.mark.parametrize(("end", "unresolved"), [
    ("101.", 0),
    ("100." + "0" * 36 + "1", 0),  # Distinct even though both round to 100.
    ("1.E2", 1),  # Exactly coincident.
    ("1.E200", 1),  # Squared length overflows binary64.
])
def test_segment_after_station_still_requires_finite_nonzero_length(end, unresolved):
    source = extra(f"#10=IFCCARTESIANPOINT(({end},0.,0.));", LAMP.replace("#2,#3", "#2,#3,#10"))
    independent(source, source, unresolved=unresolved)
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
        revisions(pin, pin, unresolved=unresolved, indexed=True)


def unsupported_placement(source, target, edits):
    row, = independent(source, target, unresolved=1)
    assert row["kind"] == "unsupported"
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        # A quiet base comparison must validate the placement in the census.
        row, = revisions(base, base, unresolved=1, indexed=True)
        assert row["kind"] == "unsupported"
        model.commit(edits)
        with model.acquire_view() as edited:
            row, = revisions(base, edited, unresolved=1)
            assert row["kind"] == "unsupported"


@pytest.mark.parametrize("ratios", ["5000.,5000.,0.", "6000.,6000.,6000."])
def test_parallel_local_parent_cannot_hide_linear_move(ratios):
    source = extra(f"""#10=IFCDIRECTION(({ratios}));
#11=IFCAXIS2PLACEMENT3D(#2,#10,#10);
#12=IFCLOCALPLACEMENT($,#11);""", LAMP.replace("($,#7,$)", "(#12,#7,$)")
                   .replace("100.,0.,0.", "0.,100.,0."))
    unsupported_placement(source, source.replace("(10.)", "(20.)"),
                          [(6, 0, TypedValue("IfcLengthMeasure", 20.0))])


@pytest.mark.parametrize("local", [False, True])
@pytest.mark.parametrize("sign", [1, -1])
def test_collinear_ratios_are_unsupported_at_any_scale(local, sign):
    source = extra(f"""#10=IFCDIRECTION((1.,3.,0.));
#11=IFCDIRECTION(({sign * 0.1},{sign * 0.3},0.));
#12=IFCLOCALPLACEMENT($,#5);""")
    if local:
        source = source.replace("(#2,$,$)", "(#2,#10,#11)").replace("($,#7,$)", "(#12,#7,$)")
    else:
        source = source.replace("(#6,$,$)", "(#6,#10,#11)")
    target = source.replace(f"{sign * 0.1},{sign * 0.3}", f"{sign * 4.1},{sign * 12.3}")
    unsupported_placement(source, target, [(11, 0, [sign * 4.1, sign * 12.3, 0.0])])
    row, = independent(target, target, unresolved=1)
    assert row["kind"] == "unsupported"


def test_valid_rescaling_mixed_chain_and_omitted_reference():
    source = extra("""#10=IFCDIRECTION((1.,3.,0.));
#11=IFCDIRECTION((0.1,0.3,1.));
#12=IFCLOCALPLACEMENT($,#5);""", LAMP.replace("(#2,$,$)", "(#2,#10,#11)")
                   .replace("(#6,$,$)", "(#6,#10,#11)").replace("($,#7,$)", "(#12,#7,$)"))
    scaled = source.replace("1.,3.,0.", "1.E200,3.E200,0.").replace("0.1,0.3,1.", "1.E-200,3.E-200,1.E-199")
    independent(source, scaled)
    independent(scaled, scaled.replace("(10.)", "(20.)"), changed=1)
    omitted = extra("""#10=IFCDIRECTION((1.,0.,0.));
#11=IFCDIRECTION((0.,1.,0.));""", LAMP.replace("(#6,$,$)", "(#6,#10,$)"))
    independent(omitted, omitted.replace("(#6,#10,$)", "(#6,#10,#11)"))


@pytest.mark.parametrize(("ratios", "x", "y", "station"), [
    ("5.E-324,7.E-324", 5, 7, 7),
    ("-3.E-324,4.E-324", -3, 4, 7),
    ("5.E-324,7.E-324", 5, 7, 10),
])
def test_2d_parent_normalizes_before_rounding(ratios, x, y, station):
    source = extra(f"""#10=IFCCARTESIANPOINT((0.,0.));
#11=IFCDIRECTION(({ratios}));
#12=IFCAXIS2PLACEMENT2D(#10,#11);
#13=IFCLOCALPLACEMENT($,#12);
#14=IFCCARTESIANPOINT((10.,10.,0.));""",
                   LAMP.replace("100.,0.,0.", "10.,0.,0.").replace("#2,#3", "#2,#3,#14")
                   .replace("(10.),$,$,$", f"({station}.),1.,2.,3.").replace("PLACEMENT($,#7", "PLACEMENT(#13,#7"))
    control = source.replace(ratios, f"{x}.,{y}.")
    independent(source, control)
    actual = prepared_linear_matrix(source)
    assert actual == pytest.approx(prepared_linear_matrix(control), abs=1e-6)
    # At the bend the incoming tangent still carries the longitudinal offset.
    norm = math.hypot(x, y)
    assert actual[:3, 0] == pytest.approx([x / norm, y / norm, 0])
    assert actual[:3, 3] == pytest.approx([((station + 3) * x - y) / norm, ((station + 3) * y + x) / norm, 2])


def test_linear_child_uses_scaled_2d_parent():
    source = extra("""#10=IFCCARTESIANPOINT((4.,5.));
#11=IFCDIRECTION((0.,1.E-13));
#12=IFCAXIS2PLACEMENT2D(#10,#11);
#13=IFCLOCALPLACEMENT($,#12);""",
                   LAMP.replace("PLACEMENT($,#7", "PLACEMENT(#13,#7"))
    independent(source, source.replace("1.E-13", "1."))
    actual = prepared_linear_matrix(source)
    assert actual[:3, 0] == pytest.approx([0, 1, 0])
    assert actual[:3, 3] == pytest.approx([4, 15, 0])


@pytest.mark.parametrize(("axis", "ref", "projected"), [
    ("0.,0.,1.", "0.,1.E-13,0.", "0.,1.,0."),
    ("0.,0.,1.", "0.,1.E160,0.", "0.,1.,0."),
    ("0.,1.E-13,0.", "2.,0.,0.", "1.,0.,0."),
    ("1.,1.,1.", "300000000001.,299999999999.,300000000000.", "1.,-1.,0."),
    ("0.,0.,1.", "0.,0.,0.", None),
])
def test_linear_child_uses_local_parent_frame(axis, ref, projected):
    # The parent rotates both the tangent and the offsets about its own origin.
    source = extra(f"""#10=IFCCARTESIANPOINT((10.,10.,0.));
#11=IFCDIRECTION(({axis}));
#12=IFCDIRECTION(({ref}));
#13=IFCCARTESIANPOINT((4.,5.,6.));
#14=IFCAXIS2PLACEMENT3D(#13,#11,#12);
#15=IFCLOCALPLACEMENT($,#14);""",
                   LAMP.replace("100.,0.,0.", "10.,0.,0.").replace("#2,#3", "#2,#3,#10")
                   .replace("(10.),$,$,$", "(7.),1.,2.,3.").replace("PLACEMENT($,#7", "PLACEMENT(#15,#7"))
    control = source.replace(f"#12=IFCDIRECTION(({ref}))", f"#12=IFCDIRECTION(({projected or '0.,1.,0.'}))")
    control = control.replace("#11=IFCDIRECTION((0.,1.E-13,0.))", "#11=IFCDIRECTION((0.,1.,0.))")
    independent(source, control, unresolved=int(projected is None))
    actual = prepared_linear_matrix(source)
    if projected is None:
        # A zero reference remains unsupported but still draws with local X.
        assert actual[:3, 0] == pytest.approx([1, 0, 0])
        assert actual[:3, 3] == pytest.approx([14, 6, 8])
        return
    assert actual == pytest.approx(prepared_linear_matrix(control), abs=1e-6)
    if projected == "0.,1.,0.":
        assert actual[:3, 0] == pytest.approx([0, 1, 0])
        assert actual[:3, 3] == pytest.approx([3, 15, 8])


@pytest.mark.parametrize("local", [False, True])
@pytest.mark.parametrize(("axis", "ref", "scaled", "projected"), [
    ("1.,1.,1.", "300000000001.,299999999999.,300000000000.",
     "0.300000000001,0.299999999999,0.3", "1.,-1.,0."),
    ("1.,2.,-3.", "200000000002.,399999999999.,-600000000000.",
     "0.200000000002,0.399999999999,-0.6", "2.,-1.,0."),
])
def test_nearly_parallel_parent_preserves_projected_direction(local, axis, ref, scaled, projected):
    # The reference is a large multiple of Axis plus the perpendicular
    # projection. The 100 m local child makes small angular errors observable.
    source = extra(f"""#10=IFCDIRECTION(({axis}));
#11=IFCDIRECTION(({ref}));
#15=IFCLOCALPLACEMENT(#8,#5);
#13=IFCCARTESIANPOINT((10.,0.,0.));
#14=IFCAXIS2PLACEMENT3D(#13,#10,#11);""",
                   LAMP.replace("(#2,$,$)", "(#3,$,$)").replace("(#6,$,$)", "(#6,#10,#11)")
                   .replace("$,#8,$", "$,#15,$"))
    if local:
        source = source.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#14)")
    expected = prepared_linear_matrix(source.replace(ref, projected))
    assert prepared_linear_matrix(source) == pytest.approx(expected, abs=1e-7)
    mm = {"geometry_tolerance_metres": 0.001}
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        revisions(base, base, indexed=True, **mm)
        # Perturb just the final component by 0.0002, keeping the pair
        # nearly parallel. The real rotation moves the child several mm.
        for ratios, changed in [(scaled, 0), (projected, 0), (ref + "0002", 1)]:
            independent(source, source.replace(ref, ratios), changed=changed, **mm)
            model.commit([(11, 0, [float(v) for v in ratios.split(",")])])
            with model.acquire_view() as edited:
                revisions(base, edited, changed=changed, **mm)
        move = (13, 0, [20., 0., 0.]) if local else (6, 0, TypedValue("IfcLengthMeasure", 20.))
        model.commit([(11, 0, [float(v) for v in scaled.split(",")]), move])
        with model.acquire_view() as moved:
            revisions(base, moved, changed=1, **mm)
        independent(source, source.replace("(10.", "(20."), changed=1, **mm)


@pytest.mark.parametrize("local", [False, True])
@pytest.mark.parametrize(("axis", "ref", "scaled_ref"), [
    ("1.,3.", "0.1,0.3", "4.1,12.3"),
    # The two cancelling products each exceed a signed 128-bit coefficient.
    ("1.2345678901234567891,3.7037036703703703673",
     "0.12345678901234567891,0.37037036703703703673",
     "5.06172834950617283531,15.18518504851851850593"),
])
@pytest.mark.parametrize(("station", "offset", "x", "scaled_x", "limit"), [
    ("1000.", "0.035", "1.E-12", "41.E-12", "0.001"),
    ("284832.65", "10.", "1.E-12", "41.E-12", "0.001"),
    ("284832.65", "0.0010002", "0.000035", "0.001435", "0.001"),
    ("10.", "-1.E-9", "1.E-12", "41.E-12", "1e-9"),
    ("100.", "-0.0003", "1.E-12", "41.E-12", "0.0003"),
    ("284832.65", "-0.001", "1.E-12", "41.E-12", "0.001"),
    ("9000000.3", "-9.9999999E-10", "1.E-12", "41.E-12", "1e-9"),
    ("9000000.3", "1.00000001E-9", "1.E-12", "41.E-12", "1e-9"),
    # The smallest component extends beyond 38 digits at the common scale.
    ("9000000.3", "1.00000001E-9", "1.0000000000000000000000000001E-12",
     "41.0000000000000000000000000041E-12", "1e-9"),
])
def test_rescaled_parent_cannot_cancel_lateral_move(station, offset, x, scaled_x, limit, local, axis, ref, scaled_ref):
    check_rescaled_parent(station, offset, x, scaled_x, limit, local, axis, ref, scaled_ref)


@pytest.mark.parametrize(("station", "offset", "limit"), [
    ("10.", "-1e-9", "1e-9"),
    ("9000000.3", "1.00000001e-9", "1e-9"),
    ("284832.65", "-0.0003", "0.0003"),
    ("9000000.3", "0.0003000000000001", "0.0003"),
])
def test_rescaled_direction_ignores_decimal_padding(station, offset, limit):
    # All spellings have 20 significant digits. Even the longest record
    # fits the 64 KiB budget, including its sign and explicit exponent.
    digits = "12345678901234567891"
    value = "1.2345678901234567891"
    for y in [
        value.rjust(32767, "0"), value.rjust(32768, "0"),
        "+" + value.ljust(65000, "0") + "e+0",
        "0." + "0" * 40000 + digits + "E+40001",
        digits + "0" * 40000 + ".E-40019",
    ]:
        assert Decimal(y) == Decimal(value)
        check_rescaled_parent(station, offset, "1.0000000000000000000000000001E-12",
                              "4.10000000000000000000000000041E-11", limit, False,
                              y + ",3.7037036703703703673", "0.12345678901234567891,0.37037036703703703673",
                              "5.06172834950617283531,15.18518504851851850593")


def check_rescaled_parent(station, offset, x, scaled_x, limit, local, axis, ref, scaled_ref):
    # Both references project onto X. A small error in the parent's rotation
    # can mimic or cancel a lateral offset far down the child's directrix.
    source = extra(f"""#10=IFCDIRECTION((0.,{axis}));
#11=IFCDIRECTION(({x},{ref}));
#12=IFCDIRECTION(({scaled_x},{scaled_ref}));
#13=IFCAXIS2PLACEMENTLINEAR(#6,#10,#12);
#14=IFCLINEARPLACEMENT($,#13,$);
#15=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({station}),$,$,$,#4);
#16=IFCAXIS2PLACEMENTLINEAR(#15,$,$);
#17=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({station}),{offset},$,$,#4);
#18=IFCAXIS2PLACEMENTLINEAR(#17,$,$);
#20=IFCLINEARPLACEMENT(#8,#16,$);
#21=IFCLINEARPLACEMENT(#14,#16,$);
#22=IFCLINEARPLACEMENT(#8,#18,$);
#23=IFCLINEARPLACEMENT(#14,#18,$);""",
                   LAMP.replace("100.,0.,0.", "300000.,0.,0.").replace("(#6,$,$)", "(#6,#10,#11)")
                   .replace("$,#8,$", "$,#20,$"))
    if local:
        source = (source.replace("IFCAXIS2PLACEMENTLINEAR(#6", "IFCAXIS2PLACEMENT3D(#2")
                  .replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#7)")
                  .replace("IFCLINEARPLACEMENT($,#13,$)", "IFCLOCALPLACEMENT($,#13)"))
    moved = int(abs(Decimal(offset)) > Decimal(limit))
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        # Retarget only the product so the automatic comparison uses the census.
        # Check the rescaled move first on both cold and warm views.
        for placement, changed in [(23, moved), (21, 0), (22, moved)]:
            options = {} if placement == 21 or limit == "1e-9" else {"geometry_tolerance_metres": float(limit)}
            independent(source, source.replace("$,#20,$", f"$,#{placement},$"), changed=changed, **options)
            model.commit([(9, 5, Ref(placement))])
            with model.acquire_view() as edited:
                revisions(base, edited, changed=changed, indexed=True, **options)
                if placement == 23:
                    revisions(base, edited, changed=changed, indexed=True, **options)


@pytest.mark.parametrize(("residual", "changed"), [("1e-28", 0), ("1e-27", 1)])
def test_wide_direction_products_preserve_real_rotation(residual, changed):
    # The projected reference has length 1e-12. Its perpendicular change
    # is residual / sqrt(10), moving the child by about 0.285 or 2.85 nm.
    z = Decimal("0.37037036703703703673") + Decimal(residual)
    source = extra(f"""#10=IFCDIRECTION((0.,1.2345678901234567891,3.7037036703703703673));
#11=IFCDIRECTION((1.E-12,0.12345678901234567891,0.37037036703703703673));
#12=IFCLINEARPLACEMENT($,#7,$);
#13=IFCAXIS2PLACEMENTLINEAR(#6,#10,#16);
#14=IFCLINEARPLACEMENT($,#13,$);
#15=IFCLINEARPLACEMENT(#14,#18,$);
#16=IFCDIRECTION((1.E-12,0.12345678901234567891,{z}));
#17=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(9000000.),$,$,$,#4);
#18=IFCAXIS2PLACEMENTLINEAR(#17,$,$);""",
                   LAMP.replace("(#6,$,$)", "(#6,#10,#11)").replace("($,#7,$)", "(#12,#18,$)"))
    check_placement_threshold(source, changed)


@pytest.mark.parametrize("exponent", [-308, 308])
def test_nearly_parallel_ratios_at_extreme_scales(exponent):
    source = extra("""#10=IFCDIRECTION((1.,1.,1.));
#11=IFCDIRECTION((1.,-1.,0.));""", LAMP.replace("(#6,$,$)", "(#6,#10,#11)"))
    scaled = source.replace("1.,1.,1.", ",".join([f"1.E{exponent}"] * 3)).replace(
        "1.,-1.,0.", f"0.300000000001E{exponent},0.299999999999E{exponent},0.3E{exponent}")
    independent(source, scaled)


def test_nearly_parallel_cutoff_uses_the_decimal_ratios():
    source = extra("""#10=IFCDIRECTION((1.,1.,0.));
#11=IFCDIRECTION((1.00000000000099999,0.99999999999900001,0.));""",
                   LAMP.replace("(#6,$,$)", "(#6,#10,#11)"))
    # These two reference directions round to the same binary64 values.
    valid = source.replace("1.00000000000099999,0.99999999999900001", "1.00000000000100001,0.99999999999899999")
    row, = independent(source, source, unresolved=1)
    assert row["kind"] == "unsupported"
    independent(valid, valid)


@pytest.mark.parametrize(("axis", "ref", "valid"), [
    # With t = 1e-12 the first pair has sin² = t²/(1+t²), just below t².
    ("1.,1.,0.", "1.000000000001,0.999999999999,0.", False),
    ("1.,1.,0.", "3.000000000003,2.999999999997,0.", False),
    ("3.,3.,0.", "3.000000000003,2.999999999997,0.", False),
    # The next pair has sin² = 4t²/(4-16t²+25t⁴), just above t².
    ("1.000000000002,1.000000000001,0.", "0.999999999998,0.999999999999,0.", True),
    ("3.000000000006,3.000000000003,0.", "2.999999999994,2.999999999997,0.", True),
    ("1.,1.,0.", "3.0000000000029,2.9999999999971,0.", False),
    ("1.,1.,0.", "3.0000000000031,2.9999999999969,0.", True),
])
def test_rescaling_across_direction_cutoff(axis, ref, valid):
    source = extra(f"""#10=IFCDIRECTION(({axis}));
#11=IFCDIRECTION(({ref}));
#12=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),$,$,$,#4);
#13=IFCAXIS2PLACEMENTLINEAR(#12,#10,#11);
#14=IFCLINEARPLACEMENT($,#13,$);""", LAMP.replace("(#6,$,$)", "(#6,#10,#11)"))
    moved = source.replace("$,#8,$", "$,#14,$")
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        model.commit([(9, 5, Ref(14))])
        with model.acquire_view() as edited:
            for target, view, changed in [(source, base, 0), (moved, edited, int(valid))]:
                rows = independent(source, target, changed=changed, unresolved=int(not valid))
                pinned = revisions(base, view, changed=changed, unresolved=int(not valid), indexed=True)
                if not valid:
                    for entries in (rows, pinned):
                        assert [row["kind"] for row in entries] == ["unsupported"]


def test_local_chain_overflow_in_census_and_full_comparison():
    source = extra("#10=IFCLOCALPLACEMENT($,#5);",
                   LAMP.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT(#10,#5)")
                   .replace("((0.,0.,0.))", "((1.E308,0.,0.))"))
    finite = source.replace("1.E308", "8.E307")
    independent(finite, finite)
    unsupported_placement(source, finite, [(2, 0, [8e307, 0.0, 0.0])])


@pytest.mark.parametrize("links", [256, 257])
def test_local_parents_at_linear_chain_depth_limit(links):
    parents = ["#10=IFCLOCALPLACEMENT($,#5);"]
    parents.extend(f"#{i}=IFCLOCALPLACEMENT(#{i-1},#5);" for i in range(11, 10 + links))
    source = extra("\n".join(parents), LAMP.replace("($,#7,$)", f"(#{9 + links},#7,$)"))
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
        rows = revisions(pin, pin, unresolved=int(links > 256), indexed=True)
        if links > 256:
            assert [row["kind"] for row in rows] == ["cycle_unresolved"]


@pytest.mark.parametrize("links", [256, 257])
@pytest.mark.parametrize("overflow", [False, True])
def test_cached_placement_failures_count_parent_links(links, overflow):
    # The short product reaches #11 first or last, depending on its GlobalId.
    # Both failures require the link from #11 to #10, even on a memo hit.
    if overflow:
        root = """#10=IFCLOCALPLACEMENT($,#302);
#11=IFCLOCALPLACEMENT(#10,#302);
#301=IFCCARTESIANPOINT((1.E308,0.,0.));
#302=IFCAXIS2PLACEMENT3D(#301,$,$);"""
    else:
        root = """#10=IFCLINEARPLACEMENT($,#302,$);
#11=IFCLOCALPLACEMENT(#10,#5);
#301=IFCPOINTBYDISTANCEEXPRESSION(IFCPARAMETERVALUE(0.1),$,$,$,#4);
#302=IFCAXIS2PLACEMENTLINEAR(#301,$,$);"""
    parents = [f"#{i}=IFCLOCALPLACEMENT(#{i-1},#5);" for i in range(12, 10 + links)]
    for key in (0, 3):
        short = f"#300=IFCLIGHTFIXTURE('{key:022d}',$,'Other',$,$,#11,$,$,$);"
        source = extra("\n".join([root, *parents, short]), LAMP.replace("($,#7,$)", f"(#{9 + links},#7,$)"))
        expected = {f"{key:022d}": "unsupported", f"{2:022d}": "cycle_unresolved" if links > 256 else "unsupported"}
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
            rows = revisions(pin, pin, unresolved=2, indexed=True)
            assert {row["key"]: row["kind"] for row in rows} == expected


@pytest.mark.parametrize("kind", ["local", "mixed", "2D", "3D"])
@pytest.mark.parametrize("millimetres", [False, True])
def test_rotated_translation_rounds_only_after_measuring_distance(kind, millimetres):
    start = "10000." if millimetres else "10."
    source = LAMP.replace("(10.)", f"({start})")
    if millimetres:
        source = extra("""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);""",
                       source.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30"))
    if kind in ("local", "mixed"):
        source = extra("""#10=IFCDIRECTION((0.,0.,1.));
#11=IFCDIRECTION((31.,6.,0.));
#12=IFCAXIS2PLACEMENT3D(#2,#10,#11);
#13=IFCLOCALPLACEMENT($,#12);""", source.replace("($,#7,$)", "(#13,#7,$)"))
    else:
        z = ",0." if kind == "3D" else ""
        source = (source.replace("((0.,0.,0.))", f"((0.,0.{z}))")
                  .replace("((100.,0.,0.))", f"((31.,6.{z}))")
                  .replace("#5=IFCAXIS2PLACEMENT3D(#2,$,$);", ""))
    if kind == "local":
        source = extra(f"""#14=IFCCARTESIANPOINT(({start},0.,0.));
#15=IFCAXIS2PLACEMENT3D(#14,$,$);""",
                       source.replace("IFCLINEARPLACEMENT(#13,#7,$)", "IFCLOCALPLACEMENT(#13,#15)"))
    for metres, mm, changed in [
        ("10.000999999", "10000.999999", 0),
        ("10.001", "10001.", 0),
        ("10.001000001", "10001.000001", 1),
    ]:
        end = mm if millimetres else metres
        if kind == "local":
            target = extra(f"""#16=IFCCARTESIANPOINT(({end},0.,0.));
#17=IFCAXIS2PLACEMENT3D(#16,$,$);
#18=IFCLOCALPLACEMENT(#13,#17);""", source)
        else:
            parent = "#13" if kind == "mixed" else "$"
            target = extra(f"""#16=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({end}),$,$,$,#4);
#17=IFCAXIS2PLACEMENTLINEAR(#16,$,$);
#18=IFCLINEARPLACEMENT({parent},#17,$);""", source)
        independent(target, target.replace("$,#8,$", "$,#18,$"), changed=changed, geometry_tolerance_metres=0.001)
        with slopifc.open_for_edit_bytes(target.encode()) as model, model.acquire_view() as before:
            model.commit([(9, 5, Ref(18))])
            with model.acquire_view() as after:
                for _ in range(2):  # Cold and warm census.
                    revisions(before, after, changed=changed, indexed=True, geometry_tolerance_metres=0.001)


FOOT = """#31=IFCCONVERSIONBASEDUNIT(#32,.LENGTHUNIT.,'foot',#33);
#32=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#33=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.3048),#34);
#34=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);"""
NESTED_FOOT = """#31=IFCCONVERSIONBASEDUNIT(#32,.LENGTHUNIT.,'foot',#33);
#32=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#33=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(12.),#34);
#34=IFCCONVERSIONBASEDUNIT(#32,.LENGTHUNIT.,'inch',#35);
#35=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(25.4),#36);
#36=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);"""


@pytest.mark.parametrize(("unit", "step", "tolerance"), [
    ("#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);", "0.3", 0.0003),
    ("#31=IFCSIUNIT(*,.LENGTHUNIT.,.CENTI.,.METRE.);", "0.03", 0.0003),
    (FOOT, "0.0001", 0.00003048),
    (NESTED_FOOT, "0.0001", 0.00003048),
])
@pytest.mark.parametrize("local", [False, True])
def test_project_scale_preserves_inclusive_placement_tolerance(unit, step, tolerance, local):
    # All three end coordinates would round to the same double in model units.
    for correction in ("-1e-16", "0", "1e-16"):
        end = Decimal(10000) + Decimal(step) + Decimal(correction)
        source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
{unit}
#10=IFCDIRECTION((0.,0.,1.));
#11=IFCDIRECTION((31.,6.,0.));
#12=IFCAXIS2PLACEMENT3D(#2,#10,#11);
#13=IFCLOCALPLACEMENT($,#12);
#14=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({end}),$,$,$,#4);
#15=IFCAXIS2PLACEMENTLINEAR(#14,$,$);
#16=IFCLINEARPLACEMENT(#13,#15,$);""",
                       LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30")
                       .replace("(10.)", "(10000.)").replace("($,#7,$)", "(#13,#7,$)"))
        if local:
            source = extra(f"""#17=IFCCARTESIANPOINT((10000.,0.,0.));
#18=IFCCARTESIANPOINT(({end},0.,0.));
#19=IFCAXIS2PLACEMENT3D(#17,$,$);
#20=IFCAXIS2PLACEMENT3D(#18,$,$);""",
                           source.replace("IFCLINEARPLACEMENT(#13,#7,$)", "IFCLOCALPLACEMENT($,#19)")
                           .replace("IFCLINEARPLACEMENT(#13,#15,$)", "IFCLOCALPLACEMENT($,#20)"))
        changed = int(Decimal(correction) > 0)
        independent(source, source.replace("$,#8,$", "$,#16,$"), changed=changed, geometry_tolerance_metres=tolerance)
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
            model.commit([(9, 5, Ref(16))])
            with model.acquire_view() as after:
                for _ in range(2):
                    revisions(before, after, changed=changed, indexed=True, geometry_tolerance_metres=tolerance)


def test_equivalent_unit_declarations_keep_distinct_placement_factors():
    def model(units, station):
        return extra(f"#30=IFCUNITASSIGNMENT((#31));\n{units}",
                     LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30")
                     .replace("(10.)", f"({station})"))

    before = model(FOOT, "10000.")
    options = dict(categories=["placement"], geometry_tolerance_metres=0.00003048)
    independent(before, model(NESTED_FOOT, "10000.0001"), **options)
    # Equivalent for unit matching, identical in f64, distinct as STEP decimals.
    longer = FOOT.replace("0.3048", "0.304800000000000001")
    independent(before, model(longer, "10000.0001"), changed=1, **options)


@pytest.mark.parametrize("units", [
    "",  # No assignment.
    """#30=IFCUNITASSIGNMENT((#31,#32));
#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#32=IFCSIUNIT(*,.LENGTHUNIT.,.CENTI.,.METRE.);""",
    "#30=IFCUNITASSIGNMENT((#31));\n" + FOOT.replace("0.3048", "-0.3048"),
])
def test_placement_scale_falls_back_for_identical_unresolved_or_absent_units(units):
    source = extra(units, LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#30")) if units else LAMP
    # Neither the last duplicate nor a partially evaluated factor may leak
    # into placement when the common unit assignment has no resolved scale.
    for end, changed in [("10.0003", 0), ("10.0004", 1)]:
        independent(source, source.replace("(10.)", f"({end})"), changed=changed, geometry_tolerance_metres=0.0003)


def check_placement_threshold(source, changed, metres=0.0, tolerance_source="exact_unknown", **options):
    target = source.replace("$,#8,$", "$,#15,$")
    with (
        slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before,
        slopifc.open_for_edit_bytes(target.encode()) as other, other.acquire_view() as independent_view,
    ):
        model.commit([(9, 5, Ref(15))])
        with model.acquire_view() as after:
            for right, full in [(after, False), (after, False), (after, True), (independent_view, False)]:
                with slopifc.compare(before, right, fast_path_off=full, **options) as report:
                    assert report.fast_path == (right is after and not full)
                    assert report.summary["tolerance"] == {"metres": metres, "source": tolerance_source}
                    check(report, changed)


def adjacent_moves(limit):
    # Exercise the two neighbouring binary64 distances and the inclusive
    # decimal boundary itself. Neither neighbour can be absorbed as slack.
    value = float(limit)
    return [(Decimal(str(math.nextafter(value, 0))), 0), (Decimal(limit), 0),
            (Decimal(str(math.nextafter(value, math.inf))), 1)]


@pytest.mark.parametrize(("origin", "sign", "offset"), [
    ("0.", 1, 0), ("9000000.", 1, 0), ("-9000000.3", -1, 0),
    ("6000000.125", -1, 1), ("-500000.25", 1, 2),
])
@pytest.mark.parametrize("precision", ["0.00000007767", "0.000000001497"])
def test_survey_offset_at_adjacent_tolerances(origin, sign, offset, precision):
    end = Decimal(origin) + 100
    base = (LAMP.replace("((0.,0.,0.))", f"(({origin},{origin},{origin}))")
            .replace("((100.,0.,0.))", f"(({end},{origin},{origin}))")
            .replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
    for move, changed in adjacent_moves(precision):
        offsets = ["$", "$", "$"]
        offsets[offset] = str(sign * move)
        source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),{','.join(offsets)},#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", base)
        limit = float(precision)
        check_placement_threshold(source, changed, limit, "declared")
        check_placement_threshold(source, changed, limit, "override", geometry_tolerance_metres=limit)


@pytest.mark.parametrize("precision", ["0.000000001497", "0.00000007767"])
@pytest.mark.parametrize("parent", [True, False])
def test_survey_rotation_and_midpoint_at_adjacent_tolerances(precision, parent):
    # Both constructions land at (500000, 9000000). Compare with a flat
    # local placement so the same rounding error cannot cancel on both sides.
    if parent:
        direction = "4.,3."
        base = extra("""#16=IFCCARTESIANPOINT((5900000.,1800000.,0.));
#17=IFCAXIS2PLACEMENT3D(#16,#10,#11);
#18=IFCLOCALPLACEMENT($,#17);""",
                     LAMP.replace("((0.,0.,0.))", "((-10.,9000000.,0.))")
                     .replace("((100.,0.,0.))", "((90.,9000000.,0.))").replace("($,#7,$)", "(#18,#7,$)"))
    else:
        direction = "5.,12."
        base = (LAMP.replace("((0.,0.,0.))", "((-2961540.,692304.,0.))")
                .replace("((100.,0.,0.))", "((3961540.,17307696.,0.))").replace("(10.)", "(9000004.)"))
    limit = float(precision)
    for sign in (-1, 1):
        for move, changed in adjacent_moves(precision):
            with localcontext() as ctx:
                ctx.prec = 50
                northing = Decimal(9000000) + sign * move
            source = extra(f"""#10=IFCDIRECTION((0.,0.,1.));
#11=IFCDIRECTION(({direction},0.));
#12=IFCCARTESIANPOINT((500000.,{northing},0.));
#13=IFCAXIS2PLACEMENT3D(#12,#10,#11);
#15=IFCLOCALPLACEMENT($,#13);
#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);""",
                           base.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
            check_placement_threshold(source, changed, limit, "declared")
            check_placement_threshold(source, changed, limit, "override", geometry_tolerance_metres=limit)


def survey_unit_models(base, precision, factor):
    direct = "#31=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);"
    converted = f"""#31=IFCCONVERSIONBASEDUNIT(#32,.LENGTHUNIT.,'custom',#33);
#32=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#33=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE({factor}),#34);
#34=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);"""
    source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
{direct}
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);""",
                   base.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
    return source, source.replace(direct, converted)


@pytest.mark.parametrize("precision", ["0.000000001497", "0.00000007767"])
def test_metre_and_thousand_millimetres_at_survey_origin(precision):
    base = (LAMP.replace("((0.,0.,0.))", "((499990.,9000000.,0.))")
            .replace("((100.,0.,0.))", "((500090.,9000000.,0.))"))
    source, converted = survey_unit_models(base, precision, "1000.")
    for move, changed in adjacent_moves(precision):
        target = converted.replace("(10.),$,$,$", f"(10.),{-move:f},$,$")
        for options in [{}, {"geometry_tolerance_metres": float(precision)}]:
            independent(source, target, changed=changed, categories=["placement"], **options)
            independent(target, source, changed=changed, categories=["placement"], **options)


@pytest.mark.parametrize("precision", ["0.000000001497", "0.00000007767"])
def test_cancelled_unit_offsets_preserve_millimetres_at_survey_origin(precision):
    # The two offsets cancel exactly, so only the lamp's lateral move counts.
    base = (LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30")
            .replace("((0.,0.,0.))", "((0.,9000000000.,0.))")
            .replace("((100.,0.,0.))", "((100000.,9000000000.,0.))")
            .replace("(10.)", "(10000.)"))
    for move, changed in adjacent_moves(precision):
        source = extra(f"""#30=IFCUNITASSIGNMENT((#39));
#31=IFCCONVERSIONBASEDUNITWITHOFFSET(#32,.LENGTHUNIT.,'recentered',#33,1.);
#32=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#33=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(1.),#34);
#34=IFCCONVERSIONBASEDUNITWITHOFFSET(#32,.LENGTHUNIT.,'shifted',#35,-1.);
#35=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(1.),#39);
#39=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{1000 * Decimal(precision):f},#5,$);
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10000.),{-1000 * move:f},$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", base)
        target = source.replace("ASSIGNMENT((#39))", "ASSIGNMENT((#31))").replace("$,#8,$", "$,#15,$")
        with (
            slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before,
            slopifc.open_for_edit_bytes(target.encode()) as other, other.acquire_view() as independent_view,
        ):
            model.commit([(30, 0, [Ref(31)]), (9, 5, Ref(15))])
            with model.acquire_view() as after:
                for options in [{}, {"geometry_tolerance_metres": float(precision)}]:
                    for view in (after, independent_view):
                        revisions(before, view, changed=changed, categories=["placement"], **options)
                        revisions(view, before, changed=changed, categories=["placement"], **options)


@pytest.mark.parametrize(("child_axis", "child_ref", "flat_origin", "flat_ref"), [
    (10, 11, "7.8,14.6", "0.28,0.96"),  # Same directions, different origins.
    (10, 12, "15.,5.", "1.,0."),  # Inverse rotation.
    (13, 11, "7.8,14.6", "0.28,0.96"),  # Same X, reversed Z.
])
def test_reused_directions_preserve_nested_placements(child_axis, child_ref, flat_origin, flat_ref):
    source = extra(f"""#10=IFCDIRECTION((0.,0.,1.));
#11=IFCDIRECTION((0.8,0.6,0.));
#12=IFCDIRECTION((0.8,-0.6,0.));
#13=IFCDIRECTION((0.,0.,-1.));
#14=IFCCARTESIANPOINT(({flat_origin},0.));
#15=IFCLOCALPLACEMENT($,#16);
#16=IFCAXIS2PLACEMENT3D(#14,#{child_axis},#17);
#17=IFCDIRECTION(({flat_ref},0.));
#18=IFCCARTESIANPOINT((1.,2.,0.));
#19=IFCAXIS2PLACEMENT3D(#18,#10,#11);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCCARTESIANPOINT((5.,0.,0.));
#22=IFCAXIS2PLACEMENT3D(#21,#{child_axis},#{child_ref});
#23=IFCLOCALPLACEMENT(#20,#22);""", LAMP.replace("($,#7,$)", "(#23,#7,$)"))
    check_placement_threshold(source, 0)
    check_placement_threshold(source.replace("((5.,0.,0.))", "((5.001,0.,0.))"), 1)


@pytest.mark.parametrize(("north", "factor", "precision"), [
    (7485000, "1000.0000000000002", "0.000000001497"),
    (15534000, "1000.000000000005", "0.00000007767"),
    # Significant digits beyond the checked decimal coefficient.
    (7485000, "1000.00000000000020000000000000000000000001", "0.000000001497"),
])
def test_distinct_length_scales_at_survey_origin(north, factor, precision):
    # Unit matching accepts both declarations, but at this northing their
    # scale difference alone moves the origin by the declared precision.
    base = (LAMP.replace("((0.,0.,0.))", f"((-10.,{north}.,0.))")
            .replace("((100.,0.,0.))", f"((90.,{north}.,0.))"))
    source, target = survey_unit_models(base, precision, factor)
    with localcontext() as ctx:
        ctx.prec = 70
        metres = north * Decimal(factor) / 1000
        for move, changed in adjacent_moves(precision):
            left = source.replace(f",{north}.,", f",{metres - move:f},")
            for options in [{}, {"geometry_tolerance_metres": float(precision)}]:
                independent(left, target, changed=changed, categories=["placement"], **options)
                independent(target, left, changed=changed, categories=["placement"], **options)


@pytest.mark.parametrize(("split", "end", "precision", "sign"), [
    (2000, 6000, "0.00000000218189", -1),
    (300000, 2000000, "0.000000001497", 1),
    (300000, 2000000, "0.00000007767", 1),
])
@pytest.mark.parametrize("offset", [False, True])
def test_split_diagonal_preserves_next_station(split, end, precision, sign, offset):
    # Both stations are on the horizontal span after the diagonal. The
    # extra collinear vertex changes neither its start nor the distance run.
    base = (LAMP.replace("100.,0.,0.", f"{end}.,{end}.,0.")
            .replace("#2,#3", "#2,#3,#11").replace("(10.)", f"({2 * end}.)")
            .replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
    for move, changed in adjacent_moves(precision):
        with localcontext() as ctx:
            ctx.prec = 50
            station = f"{2 * end}." if offset else f"{2 * end + sign * move:f}"
            along = f"{sign * move:f}" if offset else "$"
        source = extra(f"""#10=IFCCARTESIANPOINT(({split}.,{split}.,0.));
#11=IFCCARTESIANPOINT(({2 * end}.,{end}.,0.));
#12=IFCPOLYLINE((#2,#10,#3,#11));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({station}),$,$,{along},#12);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);
#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);""", base)
        limit = float(precision)
        check_placement_threshold(source, changed, limit, "declared")
        check_placement_threshold(source, changed, limit, "override", geometry_tolerance_metres=limit)


@pytest.mark.parametrize("first", ["1.,1.", "3.,4."])
def test_nearby_stations_after_diagonal_prefix(first):
    # Both stations consume the same first segment. Its length may be
    # irrational (sqrt(2)) or an exact decimal (5).
    y = first.split(",")[1]
    base = LAMP.replace("100.,0.,0.", f"{first},0.").replace("#2,#3", "#2,#3,#10").replace("(10.)", "(9000000.)")
    for move, changed in adjacent_moves("0.00000007767"):
        with localcontext() as ctx:
            ctx.prec = 50
            station = Decimal(9000000) + move
        source = extra(f"""#10=IFCCARTESIANPOINT((10000000.,{y},0.));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({station}),$,$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", base)
        check_placement_threshold(source, changed, 7.767e-8, "override", geometry_tolerance_metres=7.767e-8)


@pytest.mark.parametrize(("north", "step", "count"), [
    ("9000000.", "0.04", 240), ("-9000000.125", "-0.07", 255), ("6000000.3", "0.1", 1),
    ("9000000.012345678901234567890123456789123456789", "0.04", 3),
])
@pytest.mark.parametrize("local", [False, True])
def test_translation_chain_and_flat_coordinate_at_placement_floor(north, step, count, local):
    rows = [f"#10=IFCCARTESIANPOINT((0.,{north},0.));", "#11=IFCAXIS2PLACEMENT3D(#10,$,$);",
            "#12=IFCLOCALPLACEMENT($,#11);", f"#13=IFCCARTESIANPOINT((0.,{step},0.));",
            "#14=IFCAXIS2PLACEMENT3D(#13,$,$);"]
    parent = 12
    for i in range(count):
        rows.append(f"#{100 + i}=IFCLOCALPLACEMENT(#{parent},#14);")
        parent = 100 + i
    # A second product shares the chain and exercises cached ancestors.
    rows.append(f"#19=IFCLIGHTFIXTURE('0000000000000000000000',$,'Other',$,$,#{parent},$,$,$);")
    base = LAMP.replace("($,#7,$)", f"(#{parent},#7,$)")
    for sign in (1, -1):
        for move, changed in adjacent_moves("1e-9"):
            with localcontext() as ctx:
                ctx.prec = 70
                end = Decimal(north) + count * Decimal(step) + sign * move
            source = extra("\n".join(rows) + f"""
#16=IFCCARTESIANPOINT((0.,{end},0.));
#17=IFCAXIS2PLACEMENT3D(#16,$,$);
#18=IFCLOCALPLACEMENT($,#17);
#15=IFCLINEARPLACEMENT(#18,#7,$);""", base)
            if local:
                source = source.replace("IFCLINEARPLACEMENT(", "IFCLOCALPLACEMENT(").replace(",#7,$);", ",#5);")
            check_placement_threshold(source, changed)


@pytest.mark.parametrize("local", [False, True])
@pytest.mark.parametrize(("unit", "precision", "metres"), [
    ("#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);", "0.09", 0.00009),
    ("#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);", "0.00000105", 1.05e-9),
    ("#31=IFCSIUNIT(*,.LENGTHUNIT.,.CENTI.,.METRE.);", "0.009", 0.00009),
    (NESTED_FOOT, "0.0001", 0.00003048),
])
def test_declared_precision_matches_override_at_placement_threshold(local, unit, precision, metres):
    source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
{unit}
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);""",
                   LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
    for correction in ("-1e-16", "0", "1e-16"):
        end = Decimal(10) + Decimal(precision) + Decimal(correction)
        if local:
            model = extra(f"""#10=IFCCARTESIANPOINT((10.,0.,0.));
#11=IFCAXIS2PLACEMENT3D(#10,$,$);
#13=IFCCARTESIANPOINT(({end},0.,0.));
#14=IFCAXIS2PLACEMENT3D(#13,$,$);
#15=IFCLOCALPLACEMENT($,#14);""", source.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#11)"))
        else:
            model = extra(f"""#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({end}),$,$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", source)
        changed = int(Decimal(correction) > 0)
        check_placement_threshold(model, changed, metres, "declared")
        check_placement_threshold(model, changed, metres, "override", geometry_tolerance_metres=metres)


@pytest.mark.parametrize(("precision", "valid"), [
    ("$", False), ("0x1.0p-1", False), ("0.3_0", False), ("+.3", False),
    ("0.3", True), ("+3.E-1", True),
])
def test_only_step_reals_supply_declared_precision(precision, valid):
    source = extra(f"""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#5,$);
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.25),$,$,$,#4);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""",
                   LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40),#30"))
    # A false declaration of 0.3 or 0.5 mm would hide a real 0.25 mm move.
    if valid:
        check_placement_threshold(source, 0, 0.0003, "declared")
    else:
        check_placement_threshold(source, 1)


@pytest.mark.parametrize(("left", "right", "expected"), [
    (("0.2", "0.09"), "0.12", 0.00009),
    (("0.2", "-1."), "0.09", 0.00009),
    (("0.5", "0.3_0"), "0.6", 0.0005),
    (("2.", "$"), "3.", 0.001),
    (("0.", "-1."), "0.09", None),
])
def test_declared_precision_uses_stricter_valid_context_and_cap(left, right, expected):
    def model(first, second):
        return extra(f"""#30=IFCUNITASSIGNMENT((#31));
#31=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#40=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{first},#5,$);
#41=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Plan',3,{second},#5,$);""",
                     LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,(#40,#41),#30"))

    with (
        slopifc.open_for_edit_bytes(model(*left).encode()) as a, a.acquire_view() as before,
        slopifc.open_for_edit_bytes(model(right, "$").encode()) as b, b.acquire_view() as after,
        slopifc.compare(before, after) as report,
        slopifc.compare(before, after, geometry_tolerance_metres=0.0005) as override,
    ):
        assert report.summary["tolerance"] == {
            "metres": expected or 0, "source": "declared" if expected is not None else "exact_unknown",
        }
        assert override.summary["tolerance"] == {"metres": 0.0005, "source": "override"}


@pytest.mark.parametrize("local", [False, True])
@pytest.mark.parametrize(("a", "b"), [(1, 2), (3, 4), (1, 0)])
def test_basis_distance_at_placement_floor(local, a, b):
    # (a,b) + t*(-b,a) rotates by atan(t). At |t| = 1e-9 the chord
    # is just below the floor. +/- 1e-17 changes the decision on either side.
    for t in map(Decimal, ("9.9999999e-10", "1e-9", "1.00000001e-9", "-1e-9", "-1.00000001e-9")):
        source = extra(f"""#10=IFCDIRECTION(({a}.,{b}.,0.));
#11=IFCDIRECTION(({a - b * t},{b + a * t},0.));
#12=IFCDIRECTION((0.,0.,1.));""", LAMP)
        if local:
            source = extra("""#13=IFCAXIS2PLACEMENT3D(#2,#12,#10);
#14=IFCAXIS2PLACEMENT3D(#2,#12,#11);
#15=IFCLOCALPLACEMENT($,#14);""", source.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#13)"))
        else:
            source = extra("""#14=IFCAXIS2PLACEMENTLINEAR(#6,$,#11);
#15=IFCLINEARPLACEMENT($,#14,$);""", source.replace("(#6,$,$)", "(#6,$,#10)"))
        check_placement_threshold(source, int(abs(t) > Decimal("1e-9")))


@pytest.mark.parametrize(("token", "unresolved"), [("#BAD", 1), ("1.E309", 1), ("$", 0)])
def test_unparseable_object_placement_is_not_omitted(token, unresolved):
    source = LAMP.replace("$,#8,$", f"$,{token},$")
    options = {"categories": ["placement"]}
    rows = independent(source, source, unresolved=unresolved, **options)
    assert [row["kind"] for row in rows] == ["unsupported"] * unresolved
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
        for _ in range(2):
            pinned = revisions(pin, pin, unresolved=unresolved, indexed=True, **options)
            assert [row["kind"] for row in pinned] == ["unsupported"] * unresolved


def test_model_units_and_tolerance():
    mm = extra("""#10=IFCUNITASSIGNMENT((#11));
#11=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);""", LAMP.replace("'Path',$,$,$,$,$,$", "'Path',$,$,$,$,$,#10"))
    moved = mm.replace("(10.)", "(10.5)")
    independent(mm, moved, geometry_tolerance_metres=0.001)
    row, = independent(mm, moved, changed=1, geometry_tolerance_metres=0.0001)
    assert row["before"]["value"].startswith("origin_m (0.01, 0, 0)")
    with (
        slopifc.open_for_edit_bytes(mm.encode()) as a,
        slopifc.open_for_edit_bytes(mm.replace(".MILLI.", "$").encode()) as b,
        a.acquire_view() as x, b.acquire_view() as y,
        slopifc.compare(x, y) as report,
    ):
        assert any(row["kind"] == "unit_mismatch" for row in check(report, unresolved=1))


def test_cached_base_retarget_and_pinned_anonymous_edits():
    source = extra("""#10=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(20.),$,$,$,#4);
#11=IFCAXIS2PLACEMENTLINEAR(#10,$,$);
#12=IFCLINEARPLACEMENT($,#11,$);
#13=IFCDIRECTION((0.,1.,0.));""")
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        revisions(base, base, indexed=True)
        with model.compare() as quiet:
            assert quiet.summary["execution"]["placement_visits"] == 0
        model.commit([(9, 5, Ref(12))])
        with model.acquire_view() as retargeted:
            revisions(base, retargeted, changed=1, indexed=True)
            model.commit([(10, 0, TypedValue("IfcLengthMeasure", 30.0))])
            with model.acquire_view() as moved:
                model.commit([(11, 2, Ref(13))])
                with model.acquire_view() as rotated:
                    model.commit([(3, 0, [0.0, 100.0, 0.0])])
                    with model.acquire_view() as bent:
                        row, = revisions(rotated, bent, changed=1)
                        assert row["after"]["value"].startswith("origin_m (0, 30, 0)")
                    revisions(moved, rotated, changed=1)
                row, = revisions(retargeted, moved, changed=1)
                assert row["after"]["value"].startswith("origin_m (30, 0, 0)")
            revisions(base, retargeted, changed=1, indexed=True)


def test_shared_basis_reaches_local_children_and_all_owners():
    source = extra("""#10=IFCLOCALPLACEMENT(#8,#5);
#11=IFCLIGHTFIXTURE('0000000000000000000003',$,'Child',$,$,#10,$,$,$);
#12=IFCLIGHTFIXTURE('0000000000000000000004',$,'Sibling',$,$,#10,$,$,$);""")
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        revisions(base, base, indexed=True)
        model.commit([(3, 0, [0.0, 100.0, 0.0])])
        with model.acquire_view() as moved:
            revisions(base, moved, changed=3)
            model.commit([(3, 0, [0.0, 0.0, 0.0])])
            with model.acquire_view() as invalid:
                revisions(moved, invalid, unresolved=3)


@pytest.mark.parametrize(("old", "new"), [
    ("(#2,#3)", "(#2,#2)"),
    ("(#2,#3)", "(#2,#3,#999)"),
    ("(#2,#3)", "(#2,#3,#3)"),
    ("(#2,#3)", "(#2,#4)"),
    ("(100.,0.,0.)", "(0.,0.,100.)"),
    ("(100.,0.,0.)", "(100.,0.)"),
    ("(10.)", "(-1.)"),
    ("(10.)", "(10.,20.)"),
    ("IFCLENGTHMEASURE", "IFCPARAMETERVALUE"),
    ("(10.),$,$,$", "(10.),*,0.,$"),
    ("(#6,$,$)", "(#6,#10,#10)"),
    ("(#6,$,$)", "(#6,$,#11)"),
    ("(#6,$,$)", "(#6,$,#12)"),
    ("(#6,$,$)", "(#6,$,#999)"),
    ("($,#7,$)", "(*,#7,$)"),
    ("($,#7,$)", "(#404,#7,$)"),
    ("($,#7,$)", "($,#5,$)"),
    ("($,#7,$)", "($,#7,#404)"),
    ("($,#7,$)", "(#13,#7,$)"),
    ("IFCPOLYLINE((#2,#3))", "IFCELLIPSE(#5,2.,1.)"),
])
def test_unresolved_even_when_identical(old, new):
    source = extra("""#10=IFCDIRECTION((0.,1.,0.));
#11=IFCDIRECTION((0.,0.,0.));
#12=IFCDIRECTION((1.,0.));
#13=IFCLOCALPLACEMENT($,#14);
#14=IFCAXIS2PLACEMENT3D(#2,#10,#12);""", LAMP.replace(old, new))
    if "IFCELLIPSE" in source:
        source = source.replace("($,#7,$)", "($,#7,#5)")
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
        row, = revisions(pin, pin, unresolved=1)
        assert row["kind"] == "unsupported"


def test_out_of_range_multisegment_station_and_offset_overflow():
    short = extra("#10=IFCCARTESIANPOINT((2.,1.,0.));",
                  LAMP.replace("100.", "2.").replace("#2,#3", "#2,#3,#10"))
    overflow = (LAMP.replace("(100.,0.,0.)", "(100.,0.,100.)")
                .replace("(10.),$,$,$", "(10.),$,1.5E308,1.5E308"))
    for source in (short, overflow):
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as pin:
            revisions(pin, pin, unresolved=1)


def test_cyclic_mixed_chain_and_work_bound():
    cycle = extra("#10=IFCLOCALPLACEMENT(#8,#5);", LAMP.replace("($,#7,$)", "(#10,#7,$)"))
    with slopifc.open_for_edit_bytes(cycle.encode()) as model, model.acquire_view() as pin:
        row, = revisions(pin, pin, unresolved=1)
        assert row["kind"] == "cycle_unresolved"
    line = LAMP.replace("#2,#3", ",".join(["#2", "#3"] * 100))
    with slopifc.open_for_edit_bytes(line.encode()) as model:
        with model.compare(fast_path_off=True) as full:
            check(full)
            assert full.summary["execution"]["work"] >= 400
        with model.compare(limits={"work": 100}) as capped:
            assert capped.summary["status"] == "partial"
            assert capped.summary["coverage"]["placement"]["reason"] == "work_limit"
    too_long = LAMP.replace("#2,#3", ",".join(["#2", "#3"] * 2049))
    with slopifc.open_for_edit_bytes(too_long.encode()) as model, model.acquire_view() as pin:
        revisions(pin, pin, unresolved=1)
