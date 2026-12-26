"""Atomic safe deletion of a selection (#170)."""

from pathlib import Path

import pytest

import slopifc
from slopifc.edit import ClosedModelError, IfcEditError, ReferencedEntityError, StaleRevisionError


# #10 and #30 share a shape. #20 owns its own shape but shares the profile and direction.
SOURCE = b"""ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCDIRECTION((0.,0.,1.));
#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
#3=IFCEXTRUDEDAREASOLID(#2,$,#1,1.);
#4=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#3));
#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));
#6=IFCEXTRUDEDAREASOLID(#2,$,#1,2.);
#7=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#6));
#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#7));
#10=IFCWALL('0000000000000000000010',$,'A',$,$,$,#5,$,$);
#20=IFCWALL('0000000000000000000020',$,'B',$,$,$,#8,$,$);
#30=IFCWALL('0000000000000000000030',$,'C',$,$,$,#5,$,$);
#40=IFCGROUP('0000000000000000000040',$,'G',$,$);
#50=IFCRELASSIGNSTOGROUP('0000000000000000000050',$,$,$,(#10,#20,#30),$,#40);
ENDSEC;END-ISO-10303-21;"""


@pytest.mark.parametrize("ids", [(10, 20), (20, 10)])
def test_batch_preview_history_and_shared_shape(ids):
    with slopifc.open_for_edit_bytes(SOURCE) as model:
        preview = model.remove_products((model.by_id(i) for i in ids), dry_run=True, expected_revision=0)
        assert not preview.applied and preview.revision == 0
        assert preview.removed_ids == (6, 7, 8, 10, 20)
        assert preview.updated_ids == (50,)
        assert not model.get_state().dirty and model.get_state().undo_count == 0
        assert model.save_buffered().bytes == SOURCE

        result = model.remove_products([slopifc.Ref(ids[0]), str(ids[1])], expected_revision=preview.revision)
        assert result.applied and result.revision == result.editing.undo_count == 1
        assert result.removed_ids == preview.removed_ids and result.updated_ids == preview.updated_ids
        assert [wall.id for wall in model.by_id(50).RelatedObjects] == [30]
        assert model.by_id(30).Representation.Representations[0].Items[0].SweptArea.id == 2
        after = model.save_buffered().bytes
        model.undo()
        assert model.save_buffered().bytes == SOURCE
        model.remove_products(ids, dry_run=True)
        assert model.get_state().redo_count == 1
        model.redo()
        assert model.save_buffered().bytes == after
    assert result.removed_ids == (6, 7, 8, 10, 20)
    with pytest.raises(ClosedModelError):
        model.remove_products(ids)


def test_host_and_opening_are_removed_together_in_either_order():
    # The host alone would also remove its opening. A loop would then fail on #50.
    source = (Path(__file__).resolve().parents[3] / "testdata/wall_with_opening.ifc").read_bytes()
    with slopifc.open_for_edit_bytes(source) as model:
        preview = model.remove_products([50, 20], dry_run=True)
        result = model.remove_products([20, 50])
        assert {20, 50, 60} <= set(result.removed_ids)
        assert result.removed_ids == preview.removed_ids
        model.undo()
        assert model.save_buffered().bytes == source


def test_remove_last_shape_users_and_whole_relationship():
    with slopifc.open_for_edit_bytes(SOURCE) as model:
        result = model.remove_products([30, 20, 10])
        assert result.removed_ids == (1, 2, 3, 4, 5, 6, 7, 8, 10, 20, 30, 50)
        assert result.updated_ids == () and 40 in model
        model.undo()
        assert model.save_buffered().bytes == SOURCE


def test_batch_refusal_rolls_back_and_preserves_referrers():
    with slopifc.open_for_edit_bytes(SOURCE) as model, slopifc.open_for_edit_bytes(SOURCE) as other:
        for ids, code in [([], "empty_products"), ([10, "10"], "duplicate_product"),
                          ([10, 1], "wrong_entity_type"), ([10, 999], "unknown_entity")]:
            with pytest.raises(IfcEditError) as caught:
                model.remove_products(ids)
            assert caught.value.code == code
        for invalid in (other.by_id(20), -1, 2**64):
            with pytest.raises(ValueError):
                model.remove_products([10, invalid])
        with pytest.raises(IfcEditError, match="at least one action"):
            model.remove_products([10], relationships=False, placement=False, representation=False,
                                  property_sets=False, cascade_dependents=False)
        for dry in (True, False):
            with pytest.raises(StaleRevisionError):
                model.remove_products([10, 20], dry_run=dry, expected_revision=1)
            with pytest.raises(ReferencedEntityError) as caught:
                model.remove_products([20, 10], relationships=False, cascade_dependents=False, dry_run=dry)
            assert [(r.entity_id, r.referenced_id) for r in caught.value.referrers] == [(50, 10), (50, 20)]
        assert model.get_revision() == model.get_state().undo_count == 0
        assert model.save_buffered().bytes == SOURCE
        assert model.remove_products([20, 10], expected_revision=0).revision == 1
