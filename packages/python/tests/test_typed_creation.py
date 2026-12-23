"""Typed authoring uses the active schema and validates forward references at publish."""
import pytest
import slopifc
from slopifc import DERIVED, Enumeration, IfcEditError, Ref, TypedValue


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_enum_members_and_error_context(schema):
    with slopifc.create(schema) as model:
        with pytest.raises(IfcEditError) as refusal:
            with model.transaction() as tx:
                tx.create_typed_many([
                    ("IfcDirection", [[1., 0.]]),
                    ("IfcSIUnit", [DERIVED, Enumeration("LENGTHUNIT"), None, Enumeration("FOOT")]),
                ])
        assert refusal.value.request_index == 1
        assert "row 1, IFCSIUNIT.Name" in str(refusal.value)
        assert "expected" in str(refusal.value)
        model.create_typed("IfcSIUnit", [DERIVED, Enumeration("LENGTHUNIT"), None, Enumeration("METRE")])


def test_forward_target_checked_after_all_rows_are_staged():
    with slopifc.create("IFC4") as model:
        with pytest.raises(IfcEditError, match=r"IFCVECTOR\.Orientation") as refusal:
            with model.transaction() as tx:
                first = tx.reserve_ids(2)
                tx.create_typed_at(first, "IfcVector", [Ref(first + 1), 1.])
                tx.create_typed_at(first + 1, "IfcCartesianPoint", [[0., 0.]])
        assert refusal.value.referenced_id == first + 1
        with model.transaction() as tx:
            first = tx.reserve_ids(2)
            tx.create_typed_at(first, "IfcVector", [Ref(first + 1), 1.])
            tx.create_typed_at(first + 1, "IfcDirection", [[1., 0.]])


def test_indexed_reference_edit_checks_the_target_class():
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            point = tx.create_typed("IfcCartesianPoint", [[0., 0.]])
            direction = tx.create_typed("IfcDirection", [[1., 0.]])
            vector = tx.create_typed("IfcVector", [Ref(direction), 1.])
        with pytest.raises(IfcEditError, match=r"IFCVECTOR\.Orientation") as refusal:
            model.commit([(vector, 0, Ref(point))])
        assert refusal.value.referenced_id == point
        model.commit([(vector, 1, 2.)])


def test_nested_select_and_string_width():
    with slopifc.create("IFC4") as model:
        for name in ("IFCNOSUCHTYPE", "IFCARCINDEX"):
            with pytest.raises(IfcEditError, match=r"IFCPROPERTYLISTVALUE\.ListValues"):
                model.create_typed("IfcPropertyListValue", ["a", None, [TypedValue(name, 1.)], None])
        model.create_typed("IfcPropertyListValue", ["a", None, [TypedValue("IFCLENGTHMEASURE", 1.)], None])
        with pytest.raises(IfcEditError, match=r"IFCBEAM\.GlobalId"):
            model.create_typed("IfcBeam", ["abc"] + [None] * 8)
        with pytest.raises(IfcEditError, match=r"IFCBEAM.*expected 9 attributes"):
            model.create_typed("IfcBeam", ["abc"])
        label = "日" * 255
        beam = model.create_typed("IfcBeam", [slopifc.generate_global_id(), None, label] + [None] * 6).created_ids.row_ids[0]
        with pytest.raises(IfcEditError, match=r"IFCBEAM\.Name"):
            model.set_attribute(beam, "Name", label + "a")
        with pytest.raises(IfcEditError, match=r"IFCPROPERTYSINGLEVALUE\.NominalValue"):
            model.create_typed("IfcPropertySingleValue", ["Label", None, TypedValue("IFCLABEL", label + "a"), None])
