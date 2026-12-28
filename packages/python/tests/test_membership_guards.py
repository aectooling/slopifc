"""Final-graph checks for update_relationship_members (#140)."""
import pytest

import slopifc as s
from slopifc import Ref


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_membership_guards(schema):
    with s.create(schema) as model:
        owner = model.bootstrap("P", owner=dict(person="P", organization="O", application="A",
                                application_identifier="I", application_version="1", timestamp=0)).created_ids.bootstrap
        with model.transaction() as tx:
            def root(kind, **kw):
                return tx.create_typed(kind, GlobalId=s.generate_global_id(),
                                       OwnerHistory=Ref(owner.owner_history), **kw)

            walls = [root("IfcWall") for _ in range(6)]
            floors = [root("IfcBuildingStorey", CompositionType=s.Enumeration("ELEMENT")) for _ in range(2)]
            types = [root("IfcWallType", PredefinedType=s.Enumeration("NOTDEFINED")) for _ in range(2)]
            door = root("IfcDoor")
            virtual = root("IfcVirtualElement")
            steel = tx.create_typed("IfcMaterial", Name="Steel")
            material = root("IfcRelAssociatesMaterial", RelatedObjects=[Ref(walls[0])], RelatingMaterial=Ref(steel))
            containers = [root("IfcRelContainedInSpatialStructure", RelatedElements=[Ref(walls[i])],
                               RelatingStructure=Ref(floors[i])) for i in range(2)]
            typing = [root("IfcRelDefinesByType", RelatedObjects=[Ref(walls[i])],
                           RelatingType=Ref(types[i])) for i in range(2)]
            parents = [root("IfcWall") for _ in range(2)]
            nests = [root("IfcRelNests", RelatedObjects=[Ref(walls[i])],
                          RelatingObject=Ref(parents[i])) for i in range(2)]
            aggregates = [root("IfcRelAggregates", RelatedObjects=[Ref(walls[i + 2])],
                               RelatingObject=Ref(floors[i])) for i in range(2)]
        data = model.save_buffered().bytes

    with s.open_for_edit_bytes(data) as model:
        def reject(*batch):
            before = model.save_buffered().bytes
            revision = model.get_revision()
            with pytest.raises(s.IfcEditError):
                model.update_relationship_members(batch)
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before

        for target, invalid in [(containers[0], floors[1]), (typing[0], door), (material, virtual),
                                (nests[0], parents[0]), (aggregates[0], floors[0])]:
            reject(dict(relationship=target, add=[invalid]))
        for (source, destination), member in [(containers, walls[0]), (typing, walls[0]),
                                               (nests, walls[0]), (aggregates, walls[2])]:
            add = dict(relationship=destination, add=[member])
            remove = dict(relationship=source, remove=[member])
            reject(add)
            reject(dict(relationship=source, add=[walls[4]]), dict(relationship=destination, add=[walls[4]]))
            for batch in ([add, remove], [remove, add]):
                model.update_relationship_members(batch)
                assert destination in model.referrers(member)
                assert source not in model.referrers(member)
                model.undo()
                assert source in model.referrers(member)
        cross = dict(relationship=aggregates[1], add=[walls[0]])
        if schema == "IFC2X3":
            reject(cross)
            reject(dict(relationship=nests[0], add=[door]))
        else:
            model.update_relationship_members([cross, dict(relationship=nests[0], add=[walls[0], walls[0]])])
            assert len(model.by_id(nests[0]).get_info()["RelatedObjects"]) == 3
            model.undo()
        model.release_reference_index()
        reject(dict(relationship=containers[1], add=[walls[0]]))


def test_indexed_move_retains_source_and_checks_only_final_additions():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            tasks = [tx.create_typed("IfcTask", GlobalId=s.generate_global_id(), IsMilestone=False)
                     for _ in range(260)]
            source, dest = [tx.create_typed("IfcRelNests", GlobalId=s.generate_global_id(),
                                            RelatingObject=Ref(tasks[i]), RelatedObjects=[Ref(x) for x in members])
                            for i, members in enumerate((tasks[2:-1], tasks[-1:]))]
        data = model.save_buffered().bytes

    with s.open_for_edit_bytes(data) as model:
        before = model.prepare_reference_index()
        moved = tasks[3:-1]
        temporary = tasks[2]
        model.update_relationship_members([
            dict(relationship=dest, add=moved + [temporary]),
            dict(relationship=source, remove=moved),
            dict(relationship=dest, remove=[temporary]),
        ])
        after = model.get_reference_index_info()
        assert after.present and after.fallback_scans == before.fallback_scans
        assert model.referrers(temporary) == [source]
        assert model.referrers(moved[-1]) == [dest]
        model.undo()
        assert model.referrers(moved[-1]) == [source]


@pytest.mark.parametrize("occurrence, family, wrong", [
    ("IfcFlowTerminal", "IfcSanitaryTerminalType", "IfcPumpType"),
    ("IfcDistributionControlElement", "IfcSensorType", "IfcSanitaryTerminalType"),
])
def test_ifc2x3_distribution_type_family(occurrence, family, wrong):
    with s.create("IFC2X3") as model:
        owner = model.bootstrap("MEP", owner=dict(person="P", organization="O", application="A",
                                application_identifier="I", application_version="1", timestamp=0)).created_ids.bootstrap
        with model.transaction() as tx:
            def root(kind, **kw):
                return tx.create_typed(kind, GlobalId=s.generate_global_id(),
                                       OwnerHistory=Ref(owner.owner_history), **kw)

            first, second, third = [root(occurrence) for _ in range(3)]
            target = root(family, PredefinedType=s.Enumeration("NOTDEFINED"))
            other = root(wrong, PredefinedType=s.Enumeration("NOTDEFINED"))
            relation = root("IfcRelDefinesByType", RelatingType=Ref(target), RelatedObjects=[Ref(first)])
            incompatible = root("IfcFlowMovingDevice")
        before = model.save_buffered().bytes
        with pytest.raises(s.IfcEditError):
            model.update_relationship_members([dict(relationship=relation, add=[second, incompatible])])
        with pytest.raises(s.IfcEditError):
            model.set_type([third], other)
        assert model.save_buffered().bytes == before
        model.update_relationship_members([dict(relationship=relation, add=[second])])
        model.set_type([third], target)
        assert [x.id for x in model.by_id(relation).RelatedObjects] == [first, second, third]


def test_ifc2x3_task_assignment_final_record():
    data = b"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('model.ifc','2026-11-22T12:00:00',('A'),(''),'','','');
FILE_SCHEMA(('IFC2X3'));
ENDSEC;
DATA;
#1=IFCTASK('0000000000000000000001',$,$,$,$,'T',$,$,.F.,$);
#2=IFCWORKSCHEDULE('0000000000000000000002',$,$,$,$,'S',$,$,$,$,$,$,$,$,$);
#3=IFCTASK('0000000000000000000003',$,$,$,$,'T2',$,$,.F.,$);
#4=IFCRELASSIGNSTASKS('0000000000000000000004',$,$,$,(#1),$,#2,$);
#5=IFCFLOWTERMINAL('0000000000000000000005',$,$,$,$,$,$,$);
#6=IFCCOSTITEM('0000000000000000000006',$,$,$,$);
ENDSEC;
END-ISO-10303-21;"""
    add = dict(relationship=4, add=[3])
    remove = dict(relationship=4, remove=[1])
    replace = dict(relationship=4, remove=[1], add=[5])
    for source, batch in [
        (data, [add]),
        (data, [replace]),
        (data.replace(b",$,#2,$);", b",$,#6,$);"), [add, remove]),
        (data.replace(b"(#1)", b"(#1,#5)"), [remove]),
    ]:
        with s.open_for_edit_bytes(source) as model:
            before = model.save_buffered().bytes
            revision = model.get_revision()
            with pytest.raises(s.IfcEditError):
                model.update_relationship_members(batch)
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before
    with s.open_for_edit_bytes(data) as model:
        for batch in ([add, remove], [remove, add], [replace, dict(relationship=4, remove=[5], add=[3])]):
            model.update_relationship_members(batch)
            assert model.referrers(3) == [4]
            model.undo()
            assert model.referrers(1) == [4]
        model.update_relationship_members([remove])
        assert model.referrers(1) == []


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_relationship_member_predicates_on_final_state(schema):
    ios = pytest.importorskip("ifcopenshell")
    f = ios.file(schema=schema)

    def root(kind, **attrs):
        return f.create_entity("Ifc" + kind, GlobalId=ios.guid.new(), **attrs)

    wall, other, cost = root("Wall"), root("Wall"), root("CostItem")
    spatial = root("RelReferencedInSpatialStructure", RelatedElements=[wall],
                   RelatingStructure=root("BuildingStorey"))
    rejected = [(spatial, root("BuildingStorey"))]
    accepted = [(spatial, other)]
    (rejected if schema == "IFC2X3" else accepted).append((spatial, root("Space")))
    group = root("Group")

    def assignment(**attrs):
        return root("RelAssignsToGroup", RelatedObjects=[wall], RelatingGroup=group, **attrs)

    accepted.append((assignment(), cost))
    if schema == "IFC4X3_ADD2":
        grid = root("Grid")
        positions = root("RelPositions", RelatingPositioningElement=grid, RelatedProducts=[wall])
        rejected.append((positions, grid))
        accepted.extend([(positions, other), (spatial, group)])
    else:
        products = assignment(RelatedObjectsType="PRODUCT")
        rejected.append((products, cost))
        accepted.extend([(products, other), (assignment(RelatedObjectsType="NOTDEFINED"), cost)])
    if schema == "IFC2X3":
        association = root("RelAssociates", RelatedObjects=[wall])
        schedule = root("RelSchedulesCostItems", RelatedObjects=[cost], RelatingControl=root("CostSchedule"))
        wrong = root("RelSchedulesCostItems", RelatedObjects=[cost], RelatingControl=root("WorkSchedule"))
        another_cost = root("CostItem")
        rejected.extend([(association, spatial), (schedule, wall), (wrong, another_cost)])
        accepted.extend([(association, root("PropertySet")), (schedule, another_cost)])

    with s.open_for_edit_bytes(f.to_string().encode()) as model:
        before = model.save_buffered().bytes
        revision = model.get_revision()
        for rel, member in rejected:
            with pytest.raises(s.IfcEditError):
                model.update_relationship_members([
                    dict(relationship=spatial.id(), add=[other.id()]),
                    dict(relationship=rel.id(), add=[member.id()]),
                ])
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before
        for rel, member in accepted:
            model.update_relationship_members([dict(relationship=rel.id(), add=[member.id()])])
            assert rel.id() in model.referrers(member.id())
            model.undo()
        if schema != "IFC4X3_ADD2":
            add = dict(relationship=products.id(), add=[other.id()])
            remove = dict(relationship=products.id(), remove=[wall.id()])
            for batch in ([add, remove], [remove, add],
                          [dict(relationship=products.id(), add=[cost.id()]), remove,
                           dict(relationship=products.id(), remove=[cost.id()]), add]):
                model.update_relationship_members(batch)
                assert [x.id for x in model.by_id(products.id()).RelatedObjects] == [other.id()]
                model.undo()
