"""Property definition ownership and physical quantity edits."""
import pytest
import slopifc
from slopifc import Enumeration, TypedValue


def test_sets_on_definitions_and_type_copy_on_write():
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        project = model.by_type("IfcProject")[0].id
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            task = tx.create_typed("IfcTask", [guid(), None, "T", None, None, None, None,
                                                None, None, False, None, None, None])
            group = tx.create_typed("IfcGroup", [guid(), None, "G", None, None])
            wall = tx.create_typed("IfcWallType", [guid(), None, "W", None, None, None,
                                                   None, None, None, Enumeration("STANDARD")])
        ids = [project, task, group, wall]
        model.add_property_set({"products": ids, "name": "Status", "properties": [
            {"name": "Label", "value": TypedValue("IFCLABEL", "old")}]})
        assert len(model.by_type("IfcRelDefinesByProperties")) == 1
        for i, target in enumerate(reversed(ids)):
            model.set_property(target, "Status", "Label", str(i))
            assert model.psets([target])[target]["Status"]["Label"] == str(i)
        assert len({model.find_property_by_name(x, "Status", "Label").property_set for x in ids}) == 4


def test_quantity_set_scalar_write_isolation():
    with slopifc.create("IFC4") as model:
        model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"})
        ids = [model.by_type(t)[0].id for t in ("IfcBuilding", "IfcBuildingStorey")]
        name = "Qto_BaseQuantities"
        model.add_quantity_set({"products": ids, "name": name, "properties": [
            {"name": "Area", "value": TypedValue("IFCAREAMEASURE", 120.)},
            {"name": "Depth", "value": TypedValue("IFCLENGTHMEASURE", 2.)}]})
        assert model.find_property_by_name(ids[0], name, "Area")
        model.set_property(ids[0], name, "Area", 125.)
        rows = model.psets(ids)
        assert rows[ids[0]][name]["Area"] == 125.
        assert rows[ids[1]][name]["Area"] == 120.
        assert rows[ids[0]][name]["Depth"] == rows[ids[1]][name]["Depth"] == 2.
        with pytest.raises(slopifc.IfcEditError):
            model.set_property(ids[0], name, "Area", "bad")
        assert model.psets(ids)[ids[0]][name]["Area"] == 125.
