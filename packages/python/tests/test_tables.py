"""Property tables and attribute columns: File.psets() and File.table()."""

import copy
import ctypes
import warnings
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

import slopifc
from slopifc import TypedValue, tables

# MODEL has one reference to a record that does not exist.
pytestmark = pytest.mark.filterwarnings("ignore:left out 1 ")

ROOT = Path(__file__).resolve().parents[3]
HEADER = "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n"
FOOTER = "ENDSEC;\nEND-ISO-10303-21;\n"
MODEL = (HEADER + """\
#1=IFCWALL('wall',$,'Wall \\X2\\03BB\\X0\\',$,$,$,$,$,.STANDARD.);
#2=IFCWALLTYPE('type',$,$,$,$,(#11),$,$,$,.STANDARD.);
#3=IFCDOOR('door',$,$,$,$,$,$,$,2.1,$,$,$,$);
#10=IFCPROPERTYSET('a',$,'Shared',$,(#20,#21,#22,#23));
#11=IFCPROPERTYSET('b',$,'Shared',$,(#24,#25));
#12=IFCELEMENTQUANTITY('c',$,'Quantities',$,$,(#30,#31));
#13=IFCDOORLININGPROPERTIES('d',$,'Lining',$,50.,$,$,$,$,$,$,$,$,$,$,$,$);
#20=IFCPROPERTYSINGLEVALUE('Name',$,IFCLABEL('own'),$);
#21=IFCPROPERTYSINGLEVALUE('Flag',$,IFCBOOLEAN(.T.),$);
#22=IFCPROPERTYENUMERATEDVALUE('Choice',$,(IFCLABEL('a'),IFCLABEL('b')),$);
#23=IFCCOMPLEXPROPERTY('Group','why','usage',(#21,#26));
#24=IFCPROPERTYSINGLEVALUE('Name',$,IFCLABEL('inherited'),$);
#25=IFCPROPERTYBOUNDEDVALUE('Range',$,IFCREAL(3.),IFCREAL(1.),#40,$);
#26=IFCPROPERTYSINGLEVALUE('Unset',$,$,$);
#27=IFCPROPERTYTABLEVALUE('Curve',$,(IFCREAL(1.)),(IFCREAL(2.)),$,#40,$,.LINEAR.);
#28=IFCPROPERTYREFERENCEVALUE('Who',$,'use',#1);
#29=IFCPROPERTYSET('e',$,'Other',$,(#27,#28,#999));
#30=IFCQUANTITYLENGTH('Length',$,#40,12.,$);
#31=IFCPHYSICALCOMPLEXQUANTITY('Layer',$,(#30),'layer',$,$);
#40=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#50=IFCRELDEFINESBYPROPERTIES('r1',$,$,$,(#1),#10);
#51=IFCRELDEFINESBYPROPERTIES('r2',$,$,$,(#1),#12);
#52=IFCRELDEFINESBYTYPE('r3',$,$,$,(#1),#2);
#53=IFCRELDEFINESBYPROPERTIES('r4',$,$,$,(#3),#13);
#54=IFCRELDEFINESBYPROPERTIES('r5',$,$,$,(#3),#29);
#60=IFCCARTESIANPOINT((1.,2.));
""" + FOOTER).encode()

WALL = {
    "Shared": {
        "Name": "own",
        "Range": {"id": 25, "type": "IFCPROPERTYBOUNDEDVALUE", "Name": "Range", "UpperBoundValue": 3.0,
                  "LowerBoundValue": 1.0, "SetPointValue": None, "Description": None},
        "id": 10,
        "Flag": True,
        "Choice": ["a", "b"],
        "Group": {"id": 23, "type": "IFCCOMPLEXPROPERTY", "UsageName": "usage", "Description": "why",
                  "properties": {"Flag": True, "Unset": None}},
    },
    "Quantities": {
        "Length": 12.0,
        "Layer": {"id": 31, "type": "IFCPHYSICALCOMPLEXQUANTITY", "Discrimination": "layer", "properties": {"Length": 12.0}},
        "id": 12,
    },
}
DOOR = {
    "Lining": {"LiningDepth": 50.0, "id": 13},
    "Other": {
        "Curve": {"id": 27, "type": "IFCPROPERTYTABLEVALUE", "Name": "Curve", "DefiningValues": [1.0], "DefinedValues": [2.0],
                  "Expression": None, "CurveInterpolation": "LINEAR", "Description": None, "DefiningUnit": 40, "DefinedUnit": None},
        "Who": {"id": 28, "type": "IFCPROPERTYREFERENCEVALUE", "Name": "Who", "PropertyReference": 1, "UsageName": "use", "Description": None},
        "id": 29,
    },
}


@pytest.fixture(params=["parsed", "edited"])
def model(request):
    opened = slopifc.open_bytes(MODEL) if request.param == "parsed" else slopifc.open_for_edit_bytes(MODEL)
    with opened:
        yield opened


def test_ifc2x3_property_assignment_and_schema_fields():
    source = (HEADER.replace("IFC4", "IFC2X3") + """\
#1=IFCWALL('wall',$,'Wall',$,$,$,$,$);
#2=IFCPROPERTYSINGLEVALUE('Status',$,IFCLABEL('Old'),$);
#3=IFCPROPERTYBOUNDEDVALUE('Range','bounds',IFCREAL(3.),IFCREAL(1.),$);
#4=IFCPROPERTYTABLEVALUE('Curve','table',(IFCREAL(1.)),(IFCREAL(2.)),$,$,$);
#5=IFCPROPERTYSET('set',$,'Pset',$,(#2,#3,#4));
#6=IFCRELOVERRIDESPROPERTIES('rel',$,$,$,(#1),#5,(#2));
""" + FOOTER).encode()
    for opener in (slopifc.open_bytes, slopifc.open_for_edit_bytes):
        with opener(source) as model:
            props = model.psets([1])[1]["Pset"]
            assert props["Range"]["Description"] == "bounds"
            assert props["Curve"]["Description"] == "table"
            assert "SetPointValue" not in props["Range"]
            assert "CurveInterpolation" not in props["Curve"]
    with slopifc.open_for_edit_bytes(source) as model:
        found = model.find_property_by_name(1, "Pset", "Status")
        assert (found.property_set, found.property, found.inherited) == (5, 2, False)
        model.set_property(1, "Pset", "Status", "New")
        assert model.psets([1])[1]["Pset"]["Status"] == "New"


def test_psets_have_every_kind_and_the_products_values_win(model):
    result = model.psets()
    assert result == {1: WALL, 3: DOOR}
    # Values of the type come first, as in IfcOpenShell.
    assert list(result[1]["Shared"])[:2] == ["Name", "Range"]
    assert list(result[1]) == ["Shared", "Quantities"]


def test_items_left_out_are_counted_in_a_warning():
    with slopifc.open_bytes(MODEL) as model:
        with pytest.warns(UserWarning, match="left out 1 malformed, dangling or wrongly typed item$") as caught:
            model.psets("IfcDoor")
        assert caught[0].filename == __file__
    with slopifc.open_bytes(MODEL.replace(b"(1.,2.)", b"(1.,2.0.0)")) as model:
        with pytest.warns(UserWarning, match="left out 1 "):
            assert model.table([60, 1], ["Coordinates", "Tag"])["Coordinates"] == [None, None]
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            model.table([1], ["Name"])


def test_psets_selection(model):
    assert model.psets([]) == {}
    assert list(model.psets([3, 1])) == [3, 1]
    assert model.psets([model.by_id(3)]) == {3: DOOR}
    assert model.psets(model.fast_by_type_ids("IfcDoor")) == {3: DOOR}
    assert model.psets("IfcDoor") == {3: DOOR}
    assert model.psets("IfcElement") == model.psets()
    # A type object has its own sets; without them a wall has only its own.
    assert model.psets([2]) == {2: {"Shared": {"Name": "inherited", "Range": WALL["Shared"]["Range"], "id": 11}}}
    assert "Range" not in model.psets([1], include_type=False)[1]["Shared"]
    with pytest.raises(KeyError, match="999"):
        model.psets([1, 999])
    for bad in ([-1], [2**64], ["one"], [1.5]):
        with pytest.raises((TypeError, ValueError), match="Express ID"):
            model.psets(bad)


def test_entities_of_another_file_are_refused(model):
    with slopifc.open_bytes(MODEL) as other:
        for call in (lambda: model.psets([other.by_id(3)]), lambda: model.table([1, other.by_id(3)], ["Name"])):
            with pytest.raises(ValueError, match="#3 is an entity of another file"):
                call()


def test_products_do_not_share_values():
    source = MODEL.replace(b"(#1),#10)", b"(#1,#3),#10)").replace(b"(#21,#26));", b"(#21,#26,#25,#22));")
    with slopifc.open_bytes(source) as model:
        result = model.psets(include_type=False)
        first, second = result[1]["Shared"], result[3]["Shared"]
        untouched = copy.deepcopy(second)
        assert first == second
        first["Name"] = "changed"
        first["Choice"].append("c")
        first["Group"]["properties"]["Range"]["Name"] = "changed"
        first["Group"]["properties"]["Choice"].clear()
        assert second == untouched


def test_shared_nesting_does_not_multiply():
    # Each level holds the next one ten times under ten names: 10^20 paths.
    leaves = "".join(f"#{1000 + 20 * level + i}=IFCCOMPLEXPROPERTY('{i}',$,'u',({next_level}));\n"
                     for level in range(20)
                     for next_level in [",".join(f"#{1020 + 20 * level + j}" for j in range(10)) if level < 19 else "#20"]
                     for i in range(10))
    source = MODEL.replace(b"(#20,#21,#22,#23));", b"(#1000));").replace(b"#60=", leaves.encode() + b"#60=")
    with slopifc.open_bytes(source) as model:
        value = model.psets([1])[1]["Shared"]["0"]
        for _ in range(19):
            assert len(value["properties"]) == 10
            value = value["properties"]["9"]
        assert value["properties"] == {"Name": "own"}


def test_precedence_of_equal_names():
    source = MODEL.replace(b"#60=", b"""\
#71=IFCPROPERTYSET('f',$,'Shared',$,(#72));
#72=IFCPROPERTYSINGLEVALUE('Name',$,$,$);
#73=IFCPROPERTYSET('g',$,$,$,(#21));
#74=IFCPROPERTYSET('h',$,$,$,(#72));
#75=IFCRELDEFINESBYPROPERTIES('r8',$,$,$,(#1,#1),IFCPROPERTYSETDEFINITIONSET((#74,#71,#73)));
#60=""").replace(b"(#11),$,$,$,.STANDARD.", b"(#13,#10,#11),$,$,$,.STANDARD.")
    with slopifc.open_bytes(source) as model:
        # Between sets of a type, the one it lists last wins.
        assert model.psets([2])[2]["Shared"]["Name"] == "inherited"
        result = model.psets([1])[1]
        # A property without a value is None and hides the type's value.
        assert result["Shared"]["Name"] is None and result["Shared"]["id"] == 71
        # Sets without a name are merged under "".
        assert result[""] == {"Name": None, "id": 73, "Flag": True}
    source = source.replace(b"(#13,#10,#11)", b"(#13,#11,#10)")
    with slopifc.open_bytes(source) as model:
        assert model.psets([2])[2]["Shared"]["Name"] == "own"


def test_the_later_of_two_own_sets_with_one_name_wins():
    source = MODEL.replace(b"#60=", b"#70=IFCRELDEFINESBYPROPERTIES('r6',$,$,$,(#3),#11);\n"
                                    b"#69=IFCRELDEFINESBYPROPERTIES('r7',$,$,$,(#3),#10);\n#60=")
    with slopifc.open_bytes(source) as model:
        shared = model.psets([3])[3]["Shared"]
        assert (shared["id"], shared["Name"], shared["Flag"]) == (11, "inherited", True)


def test_table_gives_columns(model):
    result = model.table([1, 3, 20, 60], ["type", "Name", 2, "NominalValue", "Coordinates", "OverallHeight"])
    assert result == {
        "id": [1, 3, 20, 60],
        "type": ["IFCWALL", "IFCDOOR", "IFCPROPERTYSINGLEVALUE", "IFCCARTESIANPOINT"],
        "Name": ["Wall λ", None, "Name", None],
        2: ["Wall λ", None, TypedValue("IFCLABEL", ("own",)), None],
        "NominalValue": [None, None, TypedValue("IFCLABEL", ("own",)), None],
        "Coordinates": [None, None, None, [1.0, 2.0]],
        "OverallHeight": [None, 2.1, None, None],
    }
    assert model.table("IfcElement", ["Name"]) == {"id": [1, 3], "Name": ["Wall λ", None]}
    # References are Express IDs.
    assert model.table([50], ["RelatedObjects", "RelatingPropertyDefinition"]) == {
        "id": [50], "RelatedObjects": [[1]], "RelatingPropertyDefinition": [10]}
    assert model.table([], ["Name"]) == {"id": [], "Name": []}
    with pytest.raises((ValueError, slopifc.IfcEditError), match='UnknownAttribute: "Nmae"'):
        model.table([1], ["Name", "Nmae"])
    with pytest.raises(KeyError, match="999"):
        model.table([999], ["Name"])
    for bad in ("Name", [""], [-1], [None]):
        with pytest.raises(ValueError):
            model.table([1], bad)


def test_mixed_column_values_outlive_native_table_and_file():
    source = (HEADER + "#1=IFCUNKNOWN(-9223372036854775808,1.25,#18446744073709551615,"
              "(IFCLABEL('kept'),.T.,(3,-5)));\n" + FOOTER).encode()
    with slopifc.open_bytes(source) as model:
        result = model.table([1], [3, 1, 2, 0])
    assert result == {
        "id": [1],
        0: [-(2**63)],
        1: [1.25],
        2: [2**64 - 1],
        3: [[TypedValue("IFCLABEL", ("kept",)), True, [3, -5]]],
    }


def test_edits_show_in_tables():
    with slopifc.open_for_edit_bytes(MODEL) as model:
        model.set_property(1, "Shared", "Name", "edited")
        model.set_attribute(1, "Name", "renamed")
        edited = model.psets(), model.table("IfcWall", ["Name"])
        with slopifc.open_bytes(model.save_buffered().bytes) as saved:
            assert (saved.psets(), saved.table("IfcWall", ["Name"])) == edited
        assert edited[0][1]["Shared"]["Name"] == "edited"
        assert edited[1]["Name"] == ["renamed"]


def test_results_match_single_reads():
    names = ("GlobalId", "Name", "ObjectPlacement", "Representation")
    for name in ("rich.ifc", "wall_with_opening.ifc", "column.ifc"):
        with slopifc.open(ROOT / "testdata" / name) as model:
            result = model.table("IfcProduct", names)
            for row, id in enumerate(result["id"]):
                entity = model.by_id(id)
                for column in names:
                    value = getattr(entity, column)
                    assert result[column][row] == (value.id if isinstance(value, slopifc.Entity) else value)


def test_overlapping_calls_and_closed_files():
    model = slopifc.open_bytes(MODEL)
    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda _: (model.psets(), model.table([1, 3], ["Name"])), range(64)))
    assert all(result == results[0] for result in results)
    model.close()
    assert results[0][0][1] == WALL
    with pytest.raises(RuntimeError, match="closed"):
        model.psets()
    with pytest.raises(RuntimeError, match="closed"):
        model.table([1], ["Name"])


def test_native_row_layouts():
    for structure, size, offsets in (
        (tables._Data, 56, {"values": 0, "symbols": 16, "text": 32, "skipped": 48}),
        (tables._PropertyTable, 152, {"product_rows": 56, "assignment_rows": 72, "set_rows": 88, "member_rows": 104,
                                      "property_rows": 120, "unit_rows": 136}),
        (tables._ColumnTable, 72, {"entity_count": 56, "column_count": 64}),
        (tables._Column, 16, {"name": 0, "name_length": 8, "index": 12}),
    ):
        assert ctypes.sizeof(structure) == size
        assert {name: getattr(structure, name).offset for name in offsets} == offsets
