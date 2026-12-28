"""Joint policies on a corridor with four partitions (#231)."""

from typing import Literal, get_type_hints

import pytest

import slopifc
from slopifc import bim


def test_update_wall_joint_options():
    assert "joints" in bim.UpdateWall.__optional_keys__
    assert get_type_hints(bim.UpdateWall)["joints"] == Literal["keep", "part"]


def test_corridor_joint_policies():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("House", spatial=dict(site="S", building="B", storey="Ground"))

        def wall(name, start, end, thickness=0.15):
            return model.execute_bim_command("create_straight_wall", bim.CreateStraightWall(
                storey_id=seed.created_ids.bootstrap.storey, name=name, start=start, end=end,
                base_z=0, thickness=thickness, height=3,
            )).output["wall_id"]

        facade = wall("Facade", (0, 5.15), (9, 5.15), 0.3)
        corridor = wall("Corridor", (0, -0.075), (9, -0.075))
        partitions = [wall(f"Room {x}", (x, -0.075), (x, 5.15)) for x in (2, 4, 6, 8)]
        for p in partitions:
            for host in (corridor, facade):
                model.execute_bim_command("join_walls", bim.JoinWalls(wall_a_id=host, wall_b_id=p, mode="t_butt"))
        guids = {p: model.by_id(p).GlobalId for p in partitions}

        def check_partition(p, start_y, joined=True):
            shape = model.execute_bim_query("recognize_wall", p)
            assert shape["start_local"][1] == pytest.approx(start_y)
            assert shape["end_local"][1] == pytest.approx(5)
            assert model.by_id(p).GlobalId == guids[p]
            joints = model.execute_bim_query("recognize_wall_details", p)["connected_wall_ids"]
            assert joints == ([facade, corridor] if joined else [facade])

        inward = bim.UpdateWall(wall_id=corridor, start=(0, 0.525), end=(9, 0.525), joints="keep")
        outward = bim.UpdateWall(wall_id=corridor, start=(0, -0.075), end=(9, -0.075))
        revision = model.get_revision()
        moved = model.execute_bim_command("update_wall", inward, expected_revision=revision)
        assert moved.mutation.revision == model.get_revision() == revision + 1
        assert moved.output == dict(wall_id=corridor, opening_id=0, window_id=0,
                                    changed=partitions, left_behind=[], parted_from=[])
        for p in partitions:
            check_partition(p, 0.6)

        # Without a policy the old extension limit still applies to the return trip.
        bounded = model.execute_bim_command("update_wall", outward).output
        assert bounded["parted_from"] == partitions
        assert bounded["changed"] == bounded["left_behind"] == []
        for p in partitions:
            check_partition(p, 0.6, joined=False)
        model.undo()
        for p in partitions:
            check_partition(p, 0.6)
        outward["joints"] = "keep"
        assert model.execute_bim_command("update_wall", outward).output["changed"] == partitions
        for p in partitions:
            check_partition(p, 0)

        parted = model.execute_bim_command("update_wall", bim.UpdateWall(wall_id=corridor, joints="part")).output
        assert parted["parted_from"] == partitions
        assert parted["changed"] == parted["left_behind"] == []
        for p in partitions:
            check_partition(p, 0, joined=False)
        model.undo()

        blocked = partitions[-1]
        model.execute_bim_command("place_hosted_door", bim.PlaceHostedDoor(
            wall_id=blocked, offset_along_wall=0.1, width=0.8, height=2, name="Door",
            frame_width=0.05, frame_depth=0.08,
        ))
        revision = model.get_revision()
        with pytest.raises(slopifc.IfcEditError, match=r"update_wall\.joints.*keep, part"):
            model.execute_bim_command("update_wall", {"wall_id": corridor, "joints": "auto"})
        assert model.get_revision() == revision
        partial = model.execute_bim_command("update_wall", inward).output
        assert partial["changed"] == partitions[:-1]
        assert partial["left_behind"] == partial["parted_from"] == [blocked]
        check_partition(blocked, 0, joined=False)
        model.undo()
        assert model.execute_bim_query("recognize_wall", corridor)["start_local"][1] == pytest.approx(-0.075)
        for p in partitions:
            check_partition(p, 0)
