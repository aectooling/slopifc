"""Rigid group moves through the public BIM command API."""

import re

import pytest

import slopifc
from slopifc import Ref, bim


def test_move_elements():
    with slopifc.create("IFC4") as source:
        at = source.bootstrap("House", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap

        def wall(start, end):
            return source.execute_bim_command("create_straight_wall", bim.CreateStraightWall(
                storey_id=at.storey, name="Wall", start=start, end=end, base_z=0, thickness=0.2, height=3,
            )).output["wall_id"]

        def join(a, b):
            return source.execute_bim_command("join_walls", bim.JoinWalls(
                wall_a_id=a, wall_b_id=b, mode="l_miter",
            )).output["connection_id"]

        a = wall((0, 0), (6, 0))
        b = wall((6, 0), (6, 4))
        c = wall((6, 4), (1, 4))
        inside = join(a, b)
        outside = join(b, c)
        # Exercise both the request and the report beyond the exact range of a double.
        large = 2**53 + 1
        data = re.sub(rb"#%d\b" % b, b"#%d" % large, source.save_buffered().bytes)
        b = large

    with slopifc.open_for_edit_bytes(data) as model:
        def cuts(m):
            return (m.execute_bim_query("recognize_wall_details", b)["end_skew"],
                    m.execute_bim_query("recognize_wall_details", c)["start_skew"])

        original = cuts(model)
        assert all(original)
        before = model.save_buffered().bytes
        revision = model.get_revision()
        for ids in ([], [a, a], [a, 999999]):
            with pytest.raises(slopifc.IfcEditError):
                model.execute_bim_command("move_elements", bim.MoveElements(ids=ids, by=(0, 0, 0)))
        noop = model.execute_bim_command("move_elements", bim.MoveElements(ids=[b], by=(0, 0, 0)))
        assert noop.output == {"ids": [b], "parted": []}
        assert model.get_revision() == revision
        assert model.save_buffered().bytes == before

        request = bim.MoveElements(ids=[Ref(b), model.by_id(a)], by=(1, -2, 0.5))
        moved = model.execute_bim_command("move_elements", request, expected_revision=revision)
        assert moved.mutation.revision == revision + 1
        assert moved.output == {"ids": [b, a], "parted": [dict(relation_id=outside, moved_id=b, outside_id=c)]}
        with pytest.raises(slopifc.StaleRevisionError):
            model.execute_bim_command("move_elements", request, expected_revision=revision)
        after = model.save_buffered().bytes
        model.undo()
        assert model.save_buffered().bytes == before
        model.redo()
        assert model.save_buffered().bytes == after

    with slopifc.open_for_edit_bytes(after) as saved:
        assert cuts(saved) == original
        assert [r.id for r in saved.by_type("IfcRelConnectsPathElements")] == [inside]
        for wall_id, xyz in [(a, (1, -2, 0.5)), (b, (7, -2, 0.5)), (c, (6, 4, 0))]:
            assert tuple(saved.by_id(wall_id).ObjectPlacement.RelativePlacement.Location.Coordinates) == xyz
