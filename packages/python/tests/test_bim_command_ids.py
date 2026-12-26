"""Command-specific IDs and native BIM v1 compatibility (#131)."""

from unittest.mock import patch

import slopifc
from slopifc import bim, edit


def test_committed_command_preserves_encoding_error_and_mutation():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        before = model.get_revision()
        # Simulate the native fallback bytes while executing a real edit.
        with patch.object(edit._Result, "data", return_value=b'{"committed":true,"encoding_error":true}'):
            result = model.execute_bim_command("create_storey", {
                "building_id": at.building, "name": "Upper", "elevation": 3,
            })
        assert result.output == {"committed": True, "encoding_error": True}
        assert result.mutation.revision == model.get_revision() == before + 1
        assert [s.Name for s in model.by_type("IfcBuildingStorey")].count("Upper") == 1


def test_door_and_join_ids_survive_save_and_reopen():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        wall = dict(storey_id=at.storey, base_z=0, thickness=0.3, height=2.5, name="Wall")

        def run(name, /, **inputs):
            return model.execute_bim_command(name, inputs).output

        a = run("create_straight_wall", **wall, start=(0, 0), end=(5, 0))["wall_id"]
        b = run("create_straight_wall", **wall, start=(5, 0), end=(5, 5))["wall_id"]
        before = model.get_revision()
        inputs = bim.PlaceHostedDoor(wall_id=a, offset_along_wall=1, width=0.9, height=2.1,
                                     frame_width=0.05, frame_depth=0.08, name="Door")
        placed = model.execute_bim_command("place_hosted_door", inputs, expected_revision=before)
        assert placed.mutation.revision == model.get_revision() == before + 1
        door = placed.output
        assert door["door_id"] == door["window_id"]
        assert door["wall_id"] == a
        assert model.by_id(door["opening_id"]).is_a("IfcOpeningElement")
        joined = run("join_walls", wall_a_id=a, wall_b_id=b)
        assert joined["wall_a_id"] == joined["wall_id"] == a
        assert joined["wall_b_id"] == joined["opening_id"] == b
        assert joined["connection_id"] == joined["window_id"]
        raw = model.save_buffered().bytes

    with slopifc.open_for_edit_bytes(raw) as model:
        assert model.by_id(door["door_id"]).is_a("IfcDoor")
        link = model.by_id(joined["connection_id"])
        assert link.is_a("IfcRelConnectsPathElements")
        assert (link.RelatingElement.id, link.RelatedElement.id) == (a, b)
        updated = model.execute_bim_command("update_hosted_door", bim.UpdateHostedDoor(
            door_id=slopifc.Ref(door["door_id"]), width=1.1,
        ))
        assert updated.output == door
        info = model.execute_bim_query("recognize_hosted_door", door["door_id"])
        assert info["width"] == 1.1 and info["window_id"] == door["door_id"]
        assert "door_id" not in info
        assert model.get_revision() == updated.mutation.revision
        unjoined = model.execute_bim_command("unjoin_wall", a).output
        assert unjoined["wall_id"] == unjoined["id"] == a


def test_gable_roof_and_both_slabs_on_create_and_update():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        gable = model.execute_bim_command("create_gable_roof", bim.CreateGableRoof(
            storey_id=at.storey, ridge_start=(0, 3), ridge_end=(6, 3), span=4,
            eave_z=2.6, thickness=0.2, pitch_radians=0.5, name="Gable",
        )).output
        assert gable["roof_id"] == gable["wall_id"]
        assert gable["slab1_id"] == gable["opening_id"]
        assert gable["slab2_id"] == gable["window_id"]
        assert gable["slab1_id"] != gable["slab2_id"]
        updated = model.execute_bim_command("update_gable_roof", {
            "roof_id": gable["roof_id"], "span": 5,
        }).output
        assert updated == gable
        raw = model.save_buffered().bytes

    with slopifc.open_for_edit_bytes(raw) as model:
        assert model.by_id(gable["roof_id"]).is_a("IfcRoof")
        info = model.execute_bim_query("recognize_gable_roof", gable["roof_id"])
        assert info["span"] == 5
        assert info["slab_ids"] == [gable["slab1_id"], gable["slab2_id"]]
        assert all(model.by_id(i).is_a("IfcSlab") for i in info["slab_ids"])


def test_single_id_commands_and_unaliased_windows():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap

        def single(command, key, **inputs):
            output = model.execute_bim_command(command, inputs).output
            assert output[key] == output["id"]
            return output[key]

        storey = single("create_storey", "storey_id", building_id=at.building, name="Upper", elevation=3)
        assert single("update_storey", "storey_id", storey_id=storey, name="First") == storey
        plan = dict(storey_id=storey, outline=[(0, 0), (6, 0), (6, 5), (0, 5)])
        slab = single("create_slab", "slab_id", **plan, base_z=-0.2, thickness=0.2, name="Floor")
        assert single("update_slab", "slab_id", slab_id=slab, thickness=0.3) == slab
        hole = [(1, 1), (1, 2), (2, 2), (2, 1)]
        assert single("add_slab_void", "slab_id", slab_id=slab, void_ring=hole) == slab
        space = single("create_space", "space_id", **plan, height=2.5, name="Room")
        assert single("update_space", "space_id", space_id=space, height=2.6) == space
        roof = single("create_roof", "roof_id", **plan, eave_z=3, thickness=0.2, name="Roof")
        assert single("update_roof", "roof_id", roof_id=roof, pitch_radians=0.1) == roof
        wall = model.execute_bim_command("create_straight_wall", bim.CreateStraightWall(
            storey_id=storey, start=(1, 1), end=(5, 1), base_z=0, height=5, thickness=0.2, name="Wall",
        )).output
        wid = wall["wall_id"]
        assert wall == {"wall_id": wid, "opening_id": 0, "window_id": 0}
        assert single("clip_wall_to_roof", "wall_id", wall_id=wid, roof_id=roof) == wid
        assert single("unclip_wall", "wall_id", wall_id=model.by_id(wid)) == wid
        window = model.execute_bim_command("place_hosted_window", bim.PlaceHostedWindow(
            wall_id=wid, offset_along_wall=1, sill_height=0.9, width=1, height=1,
            frame_width=0.05, frame_depth=0.08, name="Window",
        )).output
        assert set(window) == {"wall_id", "opening_id", "window_id"}
        assert model.execute_bim_command("update_hosted_window", {
            "window_id": window["window_id"], "width": 1.1,
        }).output == window
