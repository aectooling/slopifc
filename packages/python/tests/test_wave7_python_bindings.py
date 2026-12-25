"""Regression tests for Wave 7 Python bindings (#157, #142 Python half)."""

import copy
from dataclasses import FrozenInstanceError, replace
import pickle

import pytest

import slopifc
from slopifc import BinaryValue, Enumeration, Logical, Real32, Ref, TypedValue
from slopifc.edit_values import encode_value, value_from_json, value_to_json


# ---------------------------------------------------------------------------
# #157: Fallback attribute-name table for unknown IFC schema releases
# ---------------------------------------------------------------------------

_ISSUE_157_HEAD = (
    "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n"
    "FILE_NAME('','',(''),(''),'','','');\n"
    "FILE_SCHEMA(('%s'));\nENDSEC;\nDATA;\n"
)
_ISSUE_157_DATA = """#1=IFCPROJECT('0000000000000000000001',$,'the name','the description','the object type','the long name','the phase',$,#9);
#2=IFCBUILDING('0000000000000000000002',$,'the name',$,'the object type',$,$,'the long name',.ELEMENT.,11.5,12.3,$);
#3=IFCSPACE('0000000000000000000003',$,'the name',$,'the object type',$,$,'the long name',.ELEMENT.,.INTERNAL.,0.15);
#9=IFCUNITASSIGNMENT((#10));
#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
ENDSEC;
END-ISO-10303-21;
"""


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2", "IFC4X3", "IFC4X2", "IFC4X1", "IFC2X2"])
def test_issue_157_project_building_space_attributes_on_unknown_schemas(schema):
    """Exact reproduction from #157: project, building, and space attributes match IFC4."""
    with slopifc.open_bytes((_ISSUE_157_HEAD % schema + _ISSUE_157_DATA).encode()) as file:
        project = file.by_id(1)
        building = file.by_id(2)
        space = file.by_id(3)

        assert project.GlobalId == "0000000000000000000001"
        assert project.OwnerHistory is None
        assert project.Name == "the name"
        assert project.Description == "the description"
        assert project.ObjectType == "the object type"
        assert project.LongName == "the long name"
        assert project.Phase == "the phase"
        assert project.RepresentationContexts is None
        assert project.UnitsInContext == file.by_id(9)

        assert building.GlobalId == "0000000000000000000002"
        assert building.Name == "the name"
        assert building.ObjectType == "the object type"
        assert building.LongName == "the long name"
        assert building.CompositionType == "ELEMENT"
        assert building.ElevationOfRefHeight == 11.5
        assert building.ElevationOfTerrain == 12.3
        assert building.BuildingAddress is None
        with pytest.raises(AttributeError):
            _ = building.Elevation

        assert space.GlobalId == "0000000000000000000003"
        assert space.Name == "the name"
        assert space.ObjectType == "the object type"
        assert space.LongName == "the long name"
        assert space.CompositionType == "ELEMENT"
        assert space.PredefinedType == "INTERNAL"
        assert space.ElevationWithFlooring == 0.15
        with pytest.raises(AttributeError):
            _ = space.Elevation


_ALL_13_FALLBACK_TYPES = [
    ("IFCWALL", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    ]),
    ("IFCWALLSTANDARDCASE", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    ]),
    ("IFCCURTAINWALL", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    ]),
    ("IFCSLAB", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "PredefinedType",
    ]),
    ("IFCDOOR", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "OverallHeight", "OverallWidth", "PredefinedType", "OperationType",
        "UserDefinedOperationType",
    ]),
    ("IFCWINDOW", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "Tag",
        "OverallHeight", "OverallWidth", "PredefinedType", "PartitioningType",
        "UserDefinedPartitioningType",
    ]),
    ("IFCSPACE", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "PredefinedType", "ElevationWithFlooring",
    ]),
    ("IFCPROJECT", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "LongName", "Phase", "RepresentationContexts",
        "UnitsInContext",
    ]),
    ("IFCSITE", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "RefLatitude", "RefLongitude", "RefElevation",
        "LandTitleNumber", "SiteAddress",
    ]),
    ("IFCBUILDING", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "ElevationOfRefHeight", "ElevationOfTerrain",
        "BuildingAddress",
    ]),
    ("IFCBUILDINGSTOREY", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "ObjectType", "ObjectPlacement", "Representation", "LongName",
        "CompositionType", "Elevation",
    ]),
    ("IFCRELCONTAINEDINSPATIALSTRUCTURE", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "RelatedElements", "RelatingStructure",
    ]),
    ("IFCRELAGGREGATES", [
        "GlobalId", "OwnerHistory", "Name", "Description",
        "RelatingObject", "RelatedObjects",
    ]),
]


@pytest.mark.parametrize("unknown_schema", ["IFC4X3", "IFC4X2", "IFC4X1", "IFC2X2"])
@pytest.mark.parametrize("type_name,expected_attrs", _ALL_13_FALLBACK_TYPES)
def test_all_13_fallback_types_match_ifc4_and_ifc4x3_add2(unknown_schema, type_name, expected_attrs):
    """Every attribute of all 13 fallback types matches official IFC4 and IFC4X3_ADD2 schemas."""
    # Give each attribute position a distinct string sentinel so any off-by-one is caught immediately.
    args = ",".join(f"'slot_{i}'" for i in range(len(expected_attrs)))
    body = f"#1={type_name}({args});\nENDSEC;\nEND-ISO-10303-21;\n"

    with (
        slopifc.open_bytes((_ISSUE_157_HEAD % "IFC4" + body).encode()) as ifc4,
        slopifc.open_bytes((_ISSUE_157_HEAD % "IFC4X3_ADD2" + body).encode()) as ifc4x3_add2,
        slopifc.open_bytes((_ISSUE_157_HEAD % unknown_schema + body).encode()) as unknown,
    ):
        e_ifc4 = ifc4.by_id(1)
        e_4x3 = ifc4x3_add2.by_id(1)
        e_unk = unknown.by_id(1)

        info_ifc4 = e_ifc4.get_info(include_identifier=False)
        info_4x3 = e_4x3.get_info(include_identifier=False)
        info_unk = e_unk.get_info(include_identifier=False)

        assert list(info_ifc4.keys()) == expected_attrs
        assert list(info_4x3.keys()) == expected_attrs
        assert info_unk == info_ifc4 == info_4x3

        for idx, attr_name in enumerate(expected_attrs):
            expected_val = f"slot_{idx}"
            assert getattr(e_unk, attr_name) == expected_val
            assert e_unk[idx] == expected_val


def test_unknown_schema_short_surplus_and_non_fallback_records():
    """Short records omit trailing names, surplus args get _N, non-table types use _N."""
    data = (
        _ISSUE_157_HEAD % "IFC2X2"
        + "#1=IFCWALL('g1',$,'ShortWall',$,$,$,$,'T1');\n"
        + "#2=IFCRELAGGREGATES('g2',$,'Rel',$,'obj','objs','extra');\n"
        + "#3=IFCBEAM('g3',$,'Beam',$,$,$,$,'B1',.BEAM.);\n"
        + "ENDSEC;\nEND-ISO-10303-21;\n"
    ).encode()
    with slopifc.open_bytes(data) as file:
        wall = file.by_id(1)
        assert wall.Name == "ShortWall"
        assert wall.Tag == "T1"
        with pytest.raises(AttributeError):
            _ = wall.PredefinedType

        rel = file.by_id(2)
        assert rel.RelatingObject == "obj"
        assert rel.RelatedObjects == "objs"
        assert rel.get_info(include_identifier=False)["_6"] == "extra"

        beam = file.by_id(3)
        assert beam[2] == "Beam"
        assert beam.get_info(include_identifier=False)["_2"] == "Beam"
        with pytest.raises(AttributeError):
            _ = beam.Name


# ---------------------------------------------------------------------------
# #142 (Python half): TypedValue, Enumeration, Ref, Real32, Logical equality & hashing
# ---------------------------------------------------------------------------

def test_issue_142_typed_value_round_trip_exact_repro():
    """Exact reproduction from #142: scalar TypedValue equals value read back from table and entity."""
    with slopifc.create("IFC4") as model:
        five = TypedValue("IFCMONETARYMEASURE", 5.0)
        with model.transaction() as tx:
            cost = tx.create_typed("IfcCostValue", AppliedValue=five)
        read_table = model.table([cost], ["AppliedValue"])["AppliedValue"][0]
        read_entity = model.by_id(cost).AppliedValue

        assert read_table == five
        assert five == read_table
        assert read_entity == five
        assert five == read_entity
        assert read_table == TypedValue("IFCMONETARYMEASURE", (5.0,))
        assert five.values == (5.0,)
        assert repr(five) == repr(TypedValue("IFCMONETARYMEASURE", (5.0,))) == repr(read_table)
        assert hash(read_table) == hash(five) == hash(read_entity)

        saved = model.save_buffered().bytes
    with slopifc.open_bytes(saved) as reopened:
        read_reopened = reopened.by_id(cost).AppliedValue
        read_reopened_table = reopened.table([cost], ["AppliedValue"])["AppliedValue"][0]
        assert read_reopened == five == read_reopened_table
        assert hash(read_reopened) == hash(five) == hash(read_reopened_table)


def test_typed_value_normalization_case_insensitivity_and_hash_invariants():
    """TypedValue normalizes single values to 1-tuples, compares type_name case-insensitively, and preserves hash invariants."""
    variants = [
        TypedValue("IFCLENGTHMEASURE", 5.0),
        TypedValue("IFCLENGTHMEASURE", (5.0,)),
        TypedValue("IfcLengthMeasure", 5.0),
        TypedValue("IfcLengthMeasure", (5.0,)),
        TypedValue("ifclengthmeasure", 5),
        TypedValue("ifclengthmeasure", (5,)),
    ]
    for left in variants:
        assert isinstance(left.values, tuple)
        assert len(left.values) == 1
        for right in variants:
            assert left == right
            assert not (left != right)
            assert hash(left) == hash(right)
    assert len(set(variants)) == 1
    mapping = {variants[0]: "ok"}
    for item in variants:
        assert mapping[item] == "ok"

    # Original type_name casing is preserved on the attribute while comparing case-insensitively.
    assert TypedValue("IfcLengthMeasure", 5.0).type_name == "IfcLengthMeasure"
    assert TypedValue("IFCLENGTHMEASURE", 5.0).type_name == "IFCLENGTHMEASURE"

    # Strings are single values, never unpacked into characters.
    label_scalar = TypedValue("IfcLabel", "Reviewed")
    label_tuple = TypedValue("IFCLABEL", ("Reviewed",))
    assert label_scalar.values == ("Reviewed",)
    assert label_scalar == label_tuple
    assert hash(label_scalar) == hash(label_tuple)

    # Lists are single aggregate values, wrapped as a 1-tuple.
    list_scalar = TypedValue("IfcLineIndex", [1, 2])
    list_tuple = TypedValue("IFCLINEINDEX", ([1, 2],))
    assert list_scalar.values == ([1, 2],)
    assert list_scalar == list_tuple
    with pytest.raises(TypeError):
        hash(list_scalar)
    with pytest.raises(TypeError):
        hash(list_tuple)

    # Empty and multi-element tuples remain unchanged.
    empty = TypedValue("IFCREAL", ())
    pair = TypedValue("IFCREAL", (1.0, 2.0))
    single = TypedValue("IFCREAL", 1.0)
    assert empty.values == ()
    assert pair.values == (1.0, 2.0)
    assert empty != single != pair != empty
    assert len({empty, single, pair}) == 3

    # Nested TypedValue and BinaryValue equality & hashing.
    nested_a = TypedValue("IfcOuter", TypedValue("IfcLabel", "inner"))
    nested_b = TypedValue("IFCOUTER", (TypedValue("IFCLABEL", ("inner",)),))
    assert nested_a == nested_b
    assert hash(nested_a) == hash(nested_b)

    bin_a = TypedValue("IfcBinary", BinaryValue(b"\x80", 1))
    bin_b = TypedValue("IFCBINARY", (BinaryValue(b"\x80", 1),))
    assert bin_a == bin_b
    assert hash(bin_a) == hash(bin_b)

    # Non-equal values and unrelated types.
    assert TypedValue("IFCLENGTHMEASURE", 5.0) != TypedValue("IFCAREAMEASURE", 5.0)
    assert TypedValue("IFCLENGTHMEASURE", 5.0) != TypedValue("IFCLENGTHMEASURE", 6.0)
    assert TypedValue("IFCBOOLEAN", True) != TypedValue("IFCINTEGER", 1)
    assert TypedValue("IFCLENGTHMEASURE", 5.0) != ("IFCLENGTHMEASURE", (5.0,))
    assert TypedValue("IFCLENGTHMEASURE", 5.0) != 5.0

    # Frozen, copyable, pickleable, replaceable, JSON/wire round-trippable.
    with pytest.raises(FrozenInstanceError):
        variants[0].values = (6.0,)  # type: ignore[misc]
    assert copy.copy(variants[2]) == variants[0]
    assert copy.deepcopy(variants[2]) == variants[0]
    assert pickle.loads(pickle.dumps(variants[2])) == variants[0]
    assert replace(variants[2], values=7.5) == TypedValue("IFCLENGTHMEASURE", (7.5,))
    assert value_from_json(value_to_json(variants[2])) == variants[0]
    assert encode_value(TypedValue("IFCLENGTHMEASURE", 5.0)) == encode_value(TypedValue("IFCLENGTHMEASURE", (5.0,)))


def test_typed_value_round_trips_across_ifc_types():
    """Mixed-case scalar, int-for-real, string, boolean, binary, and aggregate TypedValues round-trip equal."""
    written = [
        ("Len", TypedValue("IfcLengthMeasure", 2.5)),
        ("LenInt", TypedValue("IfcLengthMeasure", 5)),
        ("Label", TypedValue("IfcLabel", "Hello")),
        ("Flag", TypedValue("IfcBoolean", True)),
        ("Bin", TypedValue("IfcBinary", BinaryValue(b"\xa0", 4))),
        ("Angle", TypedValue("IfcCompoundPlaneAngleMeasure", [30, 15, 0])),
    ]
    with slopifc.create("IFC4") as model:
        ids = []
        with model.transaction() as tx:
            for name, tv in written:
                ids.append(tx.create_typed("IfcPropertySingleValue", Name=name, NominalValue=tv))
        table_vals = model.table(ids, ["NominalValue"])["NominalValue"]
        for eid, (_, original), table_val in zip(ids, written, table_vals):
            attr_val = model.by_id(eid).NominalValue
            assert attr_val == original
            assert original == attr_val
            assert table_val == original
            assert original == table_val
            if not isinstance(original.values[0], list):
                assert hash(attr_val) == hash(original) == hash(table_val)
        saved = model.save_buffered().bytes

    with slopifc.open_bytes(saved) as reopened:
        table_vals = reopened.table(ids, ["NominalValue"])["NominalValue"]
        for eid, (_, original), table_val in zip(ids, written, table_vals):
            attr_val = reopened.by_id(eid).NominalValue
            assert attr_val == original == table_val
            if not isinstance(original.values[0], list):
                assert hash(attr_val) == hash(original) == hash(table_val)


def test_enumeration_ref_real32_logical_equality_and_hash_invariants():
    """Value wrappers preserve value equality, case-insensitivity where EXPRESS requires it, and hash consistency."""
    # Enumeration: ASCII case-insensitive equality & hash, distinct from str.
    e1, e2, e3 = Enumeration("ELEMENT"), Enumeration("element"), Enumeration("Element")
    assert e1 == e2 == e3
    assert hash(e1) == hash(e2) == hash(e3)
    assert len({e1, e2, e3}) == 1
    assert e1 != Enumeration("PARTIAL")
    assert e1 != "ELEMENT"
    assert "ELEMENT" != e1
    assert e2.value == "element"
    assert TypedValue("IfcTest", e2) == TypedValue("IFCTEST", (e1,))
    assert hash(TypedValue("IfcTest", e2)) == hash(TypedValue("IFCTEST", (e1,)))

    # Ref: positive u64 int normalization, distinct from int and Entity.
    r1 = Ref(42)
    r2 = Ref(42)
    assert r1 == r2 and hash(r1) == hash(r2)
    assert r1 != Ref(43)
    assert r1 != 42 and 42 != r1
    assert type(r1.express_id) is int

    try:
        import numpy as np_mod
    except ImportError:
        np_mod = None
    if np_mod is not None:
        r_np = Ref(np_mod.uint64(42))
        assert type(r_np.express_id) is int
        assert r_np == r1
        assert hash(r_np) == hash(r1)
        assert encode_value(r_np) == encode_value(r1)

    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            pt = tx.create_typed("IfcCartesianPoint", [[0.0, 0.0, 0.0]])
        entity = model.by_id(pt)
        assert Ref(pt) != entity
        assert entity != Ref(pt)

    # Real32: numeric equality & hash within Real32, distinct from plain float.
    assert Real32(5.0) == Real32(5)
    assert hash(Real32(5.0)) == hash(Real32(5))
    assert Real32(5.0) != Real32(6.0)
    assert Real32(5.0) != 5.0 and 5.0 != Real32(5.0)

    # Logical: value equality & hash, distinct from bool and str.
    assert Logical(True) == Logical(True)
    assert Logical(False) == Logical(False)
    assert Logical.UNKNOWN == Logical("unknown")
    assert hash(Logical.UNKNOWN) == hash(Logical("unknown"))
    assert Logical(True) != Logical(False) != Logical.UNKNOWN
    assert Logical(True) != True and True != Logical(True)
    assert Logical.UNKNOWN != "unknown" and Logical.UNKNOWN != "UNKNOWN"
