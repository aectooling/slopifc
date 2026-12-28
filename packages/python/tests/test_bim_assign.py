"""Batch BIM assignment through native JSON and the public conveniences."""

import pytest

import slopifc
from slopifc import Enumeration, Ref, bim


def memberships(model, name, field):
    return {getattr(r, field).id: [e.id for e in r.RelatedObjects] for r in model.by_type(name)}


@pytest.mark.parametrize("typing", [False, True])
def test_batch_assignment(typing):
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            def root(name, **fields):
                return tx.create_typed(name, GlobalId=slopifc.generate_global_id(), **fields)

            walls = [root("IfcWall") for _ in range(5)]
            wrong = root("IfcSlab")
            a, b, c = [
                root("IfcWallType", Name=n, PredefinedType=Enumeration("STANDARD"))
                if typing else tx.create_typed("IfcMaterial", Name=n)
                for n in ("A", "B", "C")
            ]
        assign = model.set_type if typing else model.set_material
        relation, field = (("IfcRelDefinesByType", "RelatingType") if typing else
                           ("IfcRelAssociatesMaterial", "RelatingMaterial"))
        assign(walls[:2], a)
        assign([walls[2]], b)
        assign([walls[3]], c)
        dest = next(r for r in model.by_type(relation) if getattr(r, field).id == b)
        guid = dest.GlobalId
        revision = model.get_revision()
        batch = [walls[3], walls[0], walls[4], walls[2]]
        result = assign([Ref(i) for i in batch], model.by_id(b), expected_revision=revision, random_bytes=b"")
        assert result.output == {"ids": batch}
        assert result.mutation.revision == revision + 1
        expected = {a: [walls[1]], b: [walls[2], *batch[:-1]]}
        assert memberships(model, relation, field) == expected
        assert model.by_guid(guid).id == dest.id
        model.undo()
        assert memberships(model, relation, field) == {a: walls[:2], b: [walls[2]], c: [walls[3]]}
        model.redo()
        revision = model.get_revision()
        for ids, target in [([], a), ([walls[0]] * 2, a), (walls, wrong), ([walls[1], wrong if typing else a], b)]:
            with pytest.raises(slopifc.IfcEditError):
                assign(ids, target)
        with pytest.raises(slopifc.IfcEditError):
            assign(walls, c, random_bytes=b"")
        assert model.get_revision() == revision
        with slopifc.open_for_edit_bytes(model.save_buffered().bytes) as saved:
            assert memberships(saved, relation, field) == expected


def test_set_container_new_and_existing():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        upper = model.execute_bim_command("create_storey", bim.CreateStorey(
            building_id=at.building, name="Upper", elevation=3)).output["storey_id"]
        wall = model.execute_bim_command("create_straight_wall", bim.CreateStraightWall(
            storey_id=at.storey, start=(0, 0), end=(4, 0), base_z=0, thickness=.2, height=3, name="W"
        )).output["wall_id"]
        with model.transaction() as tx:
            new = tx.create_typed("IfcWall", GlobalId=slopifc.generate_global_id())
        assert model.set_container([wall, new], upper).output["ids"] == [wall, new]
        rel, = model.by_type("IfcRelContainedInSpatialStructure")
        assert rel.RelatingStructure.id == upper
        assert {e.id for e in rel.RelatedElements} == {wall, new}
        model.undo()
        assert rel.RelatingStructure.id == at.storey
        assert [e.id for e in rel.RelatedElements] == [wall]


def test_large_shared_material_assignment():
    # One source and destination with many members, including a member staying behind.
    ids = list(range(100, 19800))
    rows = "".join(f"#{i}=IFCWALL('{i:022}',$,$,$,$,$,$,$,$);\n" for i in ids)
    members = ",".join(f"#{i}" for i in ids[:-1])
    data = f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCMATERIAL('A',$,$);
#2=IFCMATERIAL('B',$,$);
#3=IFCRELASSOCIATESMATERIAL('0000000000000000000003',$,$,$,({members}),#1);
#4=IFCRELASSOCIATESMATERIAL('0000000000000000000004',$,$,$,(#{ids[-1]}),#2);
{rows}ENDSEC;
END-ISO-10303-21;"""
    with slopifc.open_for_edit_bytes(data.encode()) as model:
        batch = ids[1:-1]
        assert model.set_material(batch, 2).output["ids"] == batch
        assert [item.id for item in model.by_id(3).RelatedObjects] == ids[:1]
        assert [item.id for item in model.by_id(4).RelatedObjects] == [ids[-1], *batch]
        model.undo()
        assert [item.id for item in model.by_id(4).RelatedObjects] == ids[-1:]


def assert_refused(model, assign, ids, target):
    before = model.save_buffered().bytes
    revision = model.get_revision()
    with pytest.raises(slopifc.IfcEditError):
        assign(ids, target)
    assert model.get_revision() == revision
    assert model.save_buffered().bytes == before


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_assignment_schema_rules(schema):
    with slopifc.create(schema) as model:
        boot = model.bootstrap("P", owner=dict(person="P", organization="O", application="A",
                               application_identifier="I", application_version="1", timestamp=0)).created_ids.bootstrap
        with model.transaction() as tx:
            def root(name, **fields):
                return tx.create_typed(name, GlobalId=slopifc.generate_global_id(),
                                       OwnerHistory=Ref(boot.owner_history), Name=name, **fields)

            wall = root("IfcWall")
            virtual = root("IfcVirtualElement")
            opening = root("IfcOpeningElement")
            root("IfcRelVoidsElement", RelatingBuildingElement=Ref(wall), RelatedOpeningElement=Ref(opening))
            steel = tx.create_typed("IfcMaterial", Name="Steel")
            wood = tx.create_typed("IfcMaterial", Name="Wood")
            if schema != "IFC2X3":
                generic = root("IfcDistributionElement")
                generic_type = root("IfcDistributionElementType")
                pump = root("IfcPump")
                pump_type = root("IfcPumpType", PredefinedType=Enumeration("NOTDEFINED"))
            pairs = []
            for kind in ("IfcDoor", "IfcWindow"):
                style = None
                if schema != "IFC4X3_ADD2":
                    style = root(kind + "Style", ConstructionType=Enumeration("NOTDEFINED"),
                                 OperationType=Enumeration("NOTDEFINED"), ParameterTakesPrecedence=False, Sizeable=False)
                target = style
                if schema != "IFC2X3":
                    field = "OperationType" if kind == "IfcDoor" else "PartitioningType"
                    target = root(kind + "Type", PredefinedType=Enumeration("NOTDEFINED"),
                                  **{field: Enumeration("NOTDEFINED")})
                pairs.append((root(kind), style, target))

        model.set_material([wall], wood)
        for invalid in (virtual, opening):
            assert_refused(model, model.set_material, [wall, invalid], steel)
        model.set_material([wall], steel)
        assert memberships(model, "IfcRelAssociatesMaterial", "RelatingMaterial") == {steel: [wall]}

        if schema != "IFC2X3":
            model.set_type([pump], pump_type)
            assert_refused(model, model.set_type, [generic, pump], generic_type)
            model.set_type([generic], generic_type)
            assert memberships(model, "IfcRelDefinesByType", "RelatingType") == {
                pump_type: [pump], generic_type: [generic],
            }
        for element, style, target in pairs:
            if schema == "IFC4":
                assert_refused(model, model.set_type, [element], style)
            model.set_type([element], target)
            assert memberships(model, "IfcRelDefinesByType", "RelatingType")[target] == [element]


def test_inherited_type_family():
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            standard = tx.create_typed("IfcWallStandardCase", GlobalId=slopifc.generate_global_id())
            wall_type = tx.create_typed("IfcWallType", GlobalId=slopifc.generate_global_id(),
                                        Name="Wall", PredefinedType=Enumeration("NOTDEFINED"))
        assert model.set_type([standard], wall_type).output["ids"] == [standard]
