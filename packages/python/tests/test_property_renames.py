"""Named renames validate the final batch across every direct owner."""
import pytest

import slopifc as s


def rename(entity, name):
    return dict(express_id=entity, name="Name", value=name)


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2"])
def test_shared_renames(schema):
    with s.create(schema) as model:
        with model.transaction() as tx:
            def root(kind, **fields):
                return tx.create_typed(kind, GlobalId=s.generate_global_id(), **fields)

            walls = [root("IfcWall") for _ in range(2)]
            a, b, c = [tx.create_typed("IfcPropertySingleValue", Name=n) for n in "ABC"]
            first = root("IfcPropertySet", Name="One", HasProperties=[s.Ref(a), s.Ref(b)])
            second = root("IfcPropertySet", Name="Two", HasProperties=[s.Ref(a), s.Ref(c)])
            root("IfcRelDefinesByProperties", RelatedObjects=[s.Ref(walls[0])],
                 RelatingPropertyDefinition=s.Ref(first))
            rel = root("IfcRelDefinesByProperties", RelatedObjects=[s.Ref(walls[1])],
                       RelatingPropertyDefinition=s.Ref(first))
        model.update_relationship_members([dict(relationship=rel, add=[second])])
        before = model.save_buffered().bytes
        revision = model.get_revision()
        for target, name, code in [(a, "C", "duplicate_property"), (first, "Two", "duplicate_set_name")]:
            with pytest.raises(s.IfcEditError) as exc:
                model.apply_commands([
                    dict(op="set_attributes", edits=[rename(target, name)]),
                    dict(op="set_attributes", edits=[rename(walls[0], "Other")]),
                ])
            assert exc.value.code == code
            assert exc.value.command_index == 0
            assert exc.value.entity_id == target
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before

        model.apply_commands([dict(op="set_attributes", edits=[edit]) for edit in
                              [rename(a, "B"), rename(b, "A"), rename(first, "Two"), rename(second, "One")]])
        assert model.get_revision() == revision + 1
        assert [model.by_id(i).get_info()["Name"] for i in [a, b, first, second]] == ["B", "A", "Two", "One"]
        with pytest.raises(s.IfcEditError):
            model.set_attributes([rename(walls[0], "Other"), rename(a, "C")])
        model.undo()
        assert model.save_buffered().bytes == before
