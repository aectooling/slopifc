import pytest

import slopifc
from slopifc import IfcAggregateInfo, IfcAttributeInfo, IfcEntityInfo, ifc_attributes, ifc_entity_info


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_schema_migration(schema):
    old, latest = schema == "IFC2X3", schema == "IFC4X3_ADD2"
    material = ifc_attributes("ifcmaterial", schema)
    assert [a.name for a in material] == (["Name"] if old else ["Name", "Description", "Category"])
    assert not material[0].optional
    if not old:
        assert material[2] == IfcAttributeInfo("Category", True, False, "IfcLabel", "string", ())

    stairs = ifc_entity_info("IfcStairFlight", schema)
    assert not stairs.abstract
    assert stairs.supertype == ("IFCBUILTELEMENT" if latest else "IFCBUILDINGELEMENT")
    assert stairs.attributes[1] == IfcAttributeInfo("OwnerHistory", not old, False, "IfcOwnerHistory", "entity", ())
    assert stairs.attributes[8].name == ("NumberOfRiser" if old else "NumberOfRisers")
    assert stairs.attributes[10].type_name == "IfcPositiveLengthMeasure"
    road = ifc_attributes("IfcRoad", schema)
    assert (road[2].name == "Name") if latest else road is None
    style = ifc_attributes("IfcWindowStyle", schema)
    assert style is None if latest else style[11].name == "Sizeable"
    assert ifc_entity_info("IfcRepresentationItem", schema) == IfcEntityInfo("IFCREPRESENTATIONITEM", True, None, ())
    assert ifc_attributes("IfcNotAnEntity", schema) is None
    assert ifc_entity_info("IfcLabel", schema) is None


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_schema_declared_types(schema):
    unit = ifc_attributes("IfcSIUnit", schema)
    assert unit[0] == IfcAttributeInfo("Dimensions", False, True, "IfcDimensionalExponents", "entity", ())
    assert not ifc_attributes("IfcNamedUnit", schema)[0].derived
    assert unit[2].kind == "enumeration"
    assert "MILLI" in slopifc.ifc_enumeration_values(unit[2].type_name, schema)
    assert ifc_attributes("IfcPropertySingleValue", schema)[2].kind == "select"
    assert ifc_attributes("IfcGrid", schema)[7].aggregates == (IfcAggregateInfo("list", 1, None, True),)
    latitude = ifc_attributes("IfcSite", schema)[9]
    assert latitude.type_name == "IfcCompoundPlaneAngleMeasure"
    assert latitude.aggregates == (IfcAggregateInfo("list", 3, 4, False),)
    if schema != "IFC2X3":
        coordinates = ifc_attributes("IfcCartesianPointList3D", schema)[0]
        assert coordinates.type_name == "IfcLengthMeasure"
        assert coordinates.aggregates == (IfcAggregateInfo("list", 1, None, False), IfcAggregateInfo("list", 3, 3, False))


@pytest.mark.parametrize("lookalike", ["ıfcwall", "IFCſITE"])
def test_schema_entity_names_use_ascii_case_matching(lookalike):
    assert ifc_entity_info(lookalike) is None
    assert ifc_attributes(lookalike) is None


@pytest.mark.parametrize("schema", ["ıfc4", "ıfc2x3tc1", "ıfc4x3_add2"])
def test_schema_names_use_ascii_case_matching(schema):
    with pytest.raises(slopifc.IfcEditError, match="unknown schema"):
        ifc_attributes("IfcMaterial", schema)


def test_schema_aliases_and_errors():
    assert ifc_entity_info("IFCROOT", "ifc2x3tc1") == ifc_entity_info("IfcRoot", "IFC2X3")
    for alias in ("ifc4add2", "IFC4ADD2TC1"):
        assert ifc_attributes("IfcMaterial", alias) == ifc_attributes("IfcMaterial")
    with pytest.raises(slopifc.IfcEditError, match="unknown schema"):
        ifc_attributes("IfcMaterial", "IFC1")


def test_schema_inspection_requires_feature(monkeypatch):
    from slopifc import edit

    features = edit.edit_features() & ~edit.abi.FEATURE_SCHEMA_INSPECTION
    monkeypatch.setattr(edit, "edit_features", lambda: features)
    with pytest.raises(slopifc.UnsupportedOperationError):
        ifc_attributes("IfcRoot")
    assert "MILLI" in slopifc.ifc_enumeration_values("IfcSIPrefix")
