import pytest

import slopifc


A = "000000000000000000000A"
B = "000000000000000000000B"


def test_duplicate_batch_is_atomic_and_pending_rows_are_private():
    with slopifc.create("IFC4") as model:
        group = ("IfcGroup", (A, None, "G", None, None))
        with pytest.raises(slopifc.IfcEditError) as caught:
            with model.transaction() as tx:
                tx.create_typed_many([group, group])
        error = caught.value
        assert error.code == "duplicate_global_id"
        assert error.request_index == 1 and error.attribute_name == "GlobalId"
        assert error.received_kind == A and A in str(error)
        assert model.by_guid(A) is None

        with model.transaction() as tx:
            first = tx.create_typed("IfcGroup", GlobalId=A)
            assert model.by_guid(A) is None
        assert model.by_guid(A).id == first
        with pytest.raises(slopifc.IfcEditError, match="duplicate_global_id"):
            with model.transaction() as tx:
                tx.stage_attributes([(first, 0, B)])
                tx.create_typed("IfcGroup", GlobalId=A)
                assert model.by_guid(A).id == first and model.by_guid(B) is None
                tx.create_typed_at(tx.reserve_ids(1), "IfcWall", GlobalId=B)
        assert model.by_guid(A).id == first and model.by_guid(B) is None


def test_guid_reuse_after_changes_delete_undo_redo_and_reopen(tmp_path):
    path = tmp_path / "group.ifc"
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            group = tx.create_typed("IfcGroup", GlobalId=A)
        model.save(str(path))

    with slopifc.open_for_edit_bytes(path.read_bytes()) as model:
        assert model.by_guid(A).id == group
        with pytest.raises(slopifc.IfcEditError, match="duplicate_global_id"):
            model.create_typed("IfcWall", GlobalId=A)
        model.commit([(group, 0, B)])
        assert model.by_guid(A) is None and model.by_guid(B).id == group
        with model.transaction() as tx:
            new = tx.create_typed("IfcGroup", GlobalId=A)
        assert model.by_guid(A).id == new
        model.delete([group])
        assert model.by_guid(B) is None
        model.undo()
        assert model.by_guid(B).id == group
        model.redo()
        assert model.by_guid(B) is None
        model.create_typed("IfcGroup", GlobalId=B)
        assert model.by_guid(B).id != group


def test_failed_publish_does_not_leave_global_id_reserved():
    with slopifc.create("IFC4") as model:
        with pytest.raises(slopifc.IfcEditError, match="missing_reference"):
            with model.transaction() as tx:
                tx.create_typed("IfcGroup", GlobalId=A, OwnerHistory=slopifc.Ref(1234))
        assert model.by_guid(A) is None
        with model.transaction() as tx:
            group = tx.create_typed("IfcGroup", GlobalId=A)
        assert model.by_guid(A).id == group
        model.clear_history()
        assert model.by_guid(A).id == group
