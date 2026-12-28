"""Legacy map coordinates read through the public native SDK."""
from pathlib import Path

import pytest
import slopifc


BASE = (Path(__file__).resolve().parents[3] / "src/slopifc/testing/georeferencing-ifc2x3.ifc.txt").read_text()
SITE = "#20=IFCSITE('0000000000000000000006',#36,'Site',$,$,$,$,$,.ELEMENT.,$,$,$,$,$);"


def report(source, extra=""):
    data = source.replace("ENDSEC;\nEND-ISO", extra + "\nENDSEC;\nEND-ISO")
    with slopifc.open_bytes(data.encode()) as model:
        return model.get_georeferencing()


def apply(matrix, point):
    return tuple(sum(matrix[i + j * 4] * x for j, x in enumerate((*point, 1))) for i in range(3))


def test_project_and_site():
    for source in (BASE, BASE.replace("(#7),", "(#20),")):
        op, = report(source, SITE)["operations"]
        assert op["status"] == "supported"
        assert (op["id"], op["target_crs_id"], op["project_id"], op["source_context_id"]) == ("17", "9", "7", "6")
        assert op["crs"]["name"] == "EPSG:4095"
        assert apply(op["map_from_model_units"], (10, 0, 0)) == pytest.approx((651283.4, 1172346.8, 6), abs=1e-9)


@pytest.mark.parametrize("explicit", [True, False])
def test_metre_target_with_millimetre_project_and_rotated_wcs(explicit):
    source = (BASE.replace("((#1))", "((#21))").replace("(#8)", "(#8,#22,#23)")
              .replace("IFCREAL(1.)", "IFCREAL(0.001)").replace("(0.,0.,0.)", "(1000.,2000.,3000.)")
              .replace("#3,$,$", "#3,#24,#25"))
    for value in ("651275.4", "1172340.8", "6."):
        replacement = f"{value}),#1" if explicit else f"{float(value) * 1000}),$"
        source = source.replace(f"IFCLENGTHMEASURE({value}),$", f"IFCLENGTHMEASURE({replacement}")
    op, = report(source, """
#21=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#22=IFCPROPERTYSINGLEVALUE('MapUnit',$,IFCLABEL('METRE'),$);
#23=IFCPROPERTYSINGLEVALUE('VerticalDatum',$,IFCLABEL('DHHN2016'),$);
#24=IFCDIRECTION((0.,0.,1.));
#25=IFCDIRECTION((0.,1.,0.));
""")["operations"]
    assert op["status"] == "supported"
    assert op["crs"]["vertical_datum"] == "DHHN2016"
    assert (op["project_metres_per_unit"], op["target_metres_per_unit"]) == (0.001, 1)
    assert op["parameters"]["eastings"] == pytest.approx(651275.4, abs=1e-9)
    for key, point in (("units", (1000, 12000, 4000)), ("metres", (1, 12, 4))):
        assert apply(op["map_from_model_" + key], point) == pytest.approx((651283.4, 1172346.8, 7), abs=1e-9)


@pytest.mark.parametrize(("old", "new", "reason"), [
    ("(#7),#9", "(#20),#9", "missing_target_crs"),
    ("(#11,#12", "(#11,#11,#12", "duplicate_property"),
    ("(6.),$", "(6.),#5", "invalid_property_unit"),
    ("IFCLENGTHMEASURE(6.)", "IFCREAL(6.)", "invalid_parameters"),
    ("IFCREAL(1.)", "IFCREAL(0.)", "invalid_scale"),
    ("#4,#5", "#5,#5", "invalid_world_coordinate_system"),
])
def test_invalid_sets(old, new, reason):
    op, = report(BASE.replace(old, new), SITE)["operations"]
    assert op["reason"] == reason
    assert op["map_from_model_units"] is op["map_from_model_metres"] is None


def test_competing_operations_and_schema_boundary():
    ops = report(BASE.replace("(#7),", "(#7,#20),"), SITE)["operations"]
    assert len(ops) == 2
    assert all(op["status"] == "ambiguous" and op["map_from_model_units"] is None for op in ops)
    assert report(BASE.replace("IFC2X3", "IFC4"))["operations"] == []
    assert report(BASE.replace("ePSet_MapConversion", "Unrelated"))["operations"] == []


def test_foot_project_mixed_units_and_projection_scale():
    source = (BASE.replace("((#1))", "((#24))").replace("(#8)", "(#8,#25)")
              .replace("651275.4),$", "501688.),#1").replace("1172340.8),$", "5961400.6),#1")
              .replace("IFCREAL(1.)", "IFCREAL(0.30467808)"))
    op, = report(source, """
#21=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
#22=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.3048),#1);
#24=IFCCONVERSIONBASEDUNIT(#21,.LENGTHUNIT.,'FOOT',#22);
#25=IFCPROPERTYSINGLEVALUE('MapUnit',$,IFCLABEL('METRE'),$);
""")["operations"]
    assert op["status"] == "supported"
    assert op["project_metres_per_unit"] == 0.3048
    assert apply(op["map_from_model_metres"], (10, 0, 1)) == pytest.approx(
        (501688 + 8 * 0.9996, 5961400.6 + 6 * 0.9996, 6 * 0.3048 + 0.9996), abs=1e-9)


def test_inherited_millimetres_and_omitted_axis_and_scale():
    source = BASE.replace(".LENGTHUNIT.,$", ".LENGTHUNIT.,.MILLI.").replace(",#14,#15,#16", "")
    op, = report(source)["operations"]
    assert op["target_metres_per_unit"] == 0.001
    assert op["parameters"]["scale"] is None
    assert apply(op["map_from_model_metres"], (1, 0, 0)) == pytest.approx((652275.4, 1172340.8, 6), abs=1e-9)


def test_ambiguous_context_or_crs():
    op, = report(BASE.replace("(#6)", "(#6,#21)"),
                 "#21=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#4,$);")["operations"]
    assert op["reason"] == "multiple_model_contexts"
    op, = report(BASE, """
#21=IFCPROPERTYSET('0000000000000000000007',#36,'ePSet_ProjectedCRS',$,(#8));
#22=IFCRELDEFINESBYPROPERTIES('0000000000000000000008',#36,$,$,(#7),#21);
""")["operations"]
    assert op["reason"] == "multiple_target_crs"
