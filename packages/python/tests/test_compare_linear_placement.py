"""IFC4.3 polyline stations on independent files and pinned revisions (#158)."""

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


@pytest.mark.parametrize(("dimension", "rotated"), [(2, False), (3, False), (3, True)])
def test_survey_offsets_preserve_position_and_tolerance(dimension, rotated):
    # At this northing adjacent f64 values are about 1.86 nm apart. The
    # same world position can round differently before and after an offset.
    z = ",0." if dimension == 3 else ""
    base = (LAMP.replace("((0.,0.,0.))", f"((500000.,9000000.2{z}))")
            .replace("(100.,0.,0.)", f"(500100.,9000000.2{z})")
            .replace("(10.),$,$,$", "(10.),0.1,$,$"))
    if rotated:
        base = extra("""#16=IFCCARTESIANPOINT((100000.,200000.,0.));
#17=IFCDIRECTION((0.,0.,1.));
#18=IFCDIRECTION((3.,4.,0.));
#19=IFCAXIS2PLACEMENT3D(#16,#17,#18);
#20=IFCLOCALPLACEMENT($,#19);""", base)
    for lateral, tolerance, changed in [
        ("0.", None, 0), ("0.0000000011", None, 1),
        ("-0.000999999", 0.001, 0), ("-0.001", 0.001, 0), ("-0.001000001", 0.001, 1),
    ]:
        source = extra(f"""#10=IFCCARTESIANPOINT((500000.,9000000.3{z}));
#11=IFCCARTESIANPOINT((500100.,9000000.3{z}));
#12=IFCPOLYLINE((#10,#11));
#13=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(10.),{lateral},$,$,#12);
#14=IFCAXIS2PLACEMENTLINEAR(#13,$,$);
#15=IFCLINEARPLACEMENT($,#14,$);""", base)
        if rotated:
            source = source.replace("IFCLINEARPLACEMENT($,", "IFCLINEARPLACEMENT(#20,")
        options = {} if tolerance is None else {"geometry_tolerance_metres": tolerance}
        independent(source, source.replace("$,#8,$", "$,#15,$"), changed=changed, **options)
        with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as before:
            model.commit([(9, 5, Ref(15))])
            with model.acquire_view() as after:
                revisions(before, after, changed=changed, indexed=True, **options)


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
#12=IFCLOCALPLACEMENT(#8,#5);
#13=IFCCARTESIANPOINT((10.,0.,0.));
#14=IFCAXIS2PLACEMENT3D(#13,#10,#11);""",
                   LAMP.replace("(#2,$,$)", "(#3,$,$)").replace("(#6,$,$)", "(#6,#10,#11)")
                   .replace("$,#8,$", "$,#12,$"))
    if local:
        source = source.replace("IFCLINEARPLACEMENT($,#7,$)", "IFCLOCALPLACEMENT($,#14)")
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


@pytest.mark.parametrize(("station", "offset", "x", "scaled_x"), [
    ("1000.", "0.035", "1.E-12", "41.E-12"),
    ("284832.65", "10.", "1.E-12", "41.E-12"),
    ("284832.65", "0.0010002", "0.000035", "0.001435"),
])
def test_rescaled_parent_cannot_cancel_lateral_move(station, offset, x, scaled_x):
    # Both references project onto X. A small error in the parent's rotation
    # can mimic or cancel a lateral offset far down the child's directrix.
    source = extra(f"""#10=IFCDIRECTION((0.,1.,3.));
#11=IFCDIRECTION(({x},0.1,0.3));
#12=IFCDIRECTION(({scaled_x},4.1,12.3));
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
    with slopifc.open_for_edit_bytes(source.encode()) as model, model.acquire_view() as base:
        # Retarget only the product so the automatic comparison uses the census.
        for placement, changed in [(21, 0), (22, 1), (23, 1)]:
            options = {"geometry_tolerance_metres": 0.001} if changed else {}
            independent(source, source.replace("$,#20,$", f"$,#{placement},$"), changed=changed, **options)
            model.commit([(9, 5, Ref(placement))])
            with model.acquire_view() as edited:
                revisions(base, edited, changed=changed, indexed=True, **options)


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
