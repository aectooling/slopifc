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


def independent(before, after, changed=0, **options):
    with (
        slopifc.open_for_edit_bytes(before.encode()) as a,
        slopifc.open_for_edit_bytes(after.encode()) as b,
        a.acquire_view() as x,
        b.acquire_view() as y,
        slopifc.compare(x, y, **options) as report,
    ):
        return check(report, changed)


def revisions(left, right, changed=0, unresolved=0, indexed=False):
    with (
        slopifc.compare(left, right) as normal,
        slopifc.compare(left, right, fast_path_off=True) as full,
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
