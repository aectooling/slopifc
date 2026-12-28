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
            nests = [root("IfcRelNests", RelatedObjects=[Ref(walls[i])],
                          RelatingObject=Ref(floors[i])) for i in range(2)]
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
                                (nests[0], floors[0]), (aggregates[0], floors[0])]:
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
