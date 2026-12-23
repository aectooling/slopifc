"""BIM v1 commands and queries on editable models."""
import pytest

import slopifc


def test_wall_window_and_slab_are_individually_undoable():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"))
        storey = seed.created_ids.bootstrap.storey
        wall = model.execute_bim_command("create_straight_wall", {
            "storey_id": slopifc.Ref(storey), "start": (0, 0), "end": (5, 0),
            "base_z": 0, "thickness": 0.2, "height": 3, "name": "壁",
        }, expected_revision=seed.revision)
        assert isinstance(wall, slopifc.BimResult)
        assert wall.mutation.revision == seed.revision + 1
        entity = model.by_id(wall.output["wall_id"])
        assert entity.Name == "壁"
        window = model.execute_bim_command("place_hosted_window", {
            "wall_id": entity, "offset_along_wall": 1, "sill_height": 0.9,
            "width": 1.2, "height": 1.2, "frame_width": 0.05, "frame_depth": 0.08, "name": "W1",
        })
        assert model.by_id(window.output["window_id"]).is_a("IfcWindow")
        info = model.execute_bim_query("recognize_wall", entity)
        assert info["length"] == 5
        assert info["opening_ids"] == [window.output["opening_id"]]
        assert model.get_revision() == window.mutation.revision
        slab = model.execute_bim_command("create_slab", {
            "storey_id": storey, "outline": [(0, 0), (5, 0), (5, 4), (0, 4)],
            "base_z": -0.2, "thickness": 0.2, "name": "Floor",
        })
        assert model.by_id(slab.output["id"]).is_a("IfcSlab")
        model.undo()
        with pytest.raises(KeyError):
            model.by_id(slab.output["id"])
        model.undo()
        assert model.execute_bim_query("recognize_wall", entity)["opening_ids"] == []


def test_named_body_style_is_shared_across_commands():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"))
        body = dict(storey_id=seed.created_ids.bootstrap.storey, body_style_name="Brick red",
                    body_rgba=[0.63, 0.29, 0.21, 1.0], thickness=0.2)
        model.execute_bim_command("create_straight_wall", dict(
            body, start=[0, 0], end=[5, 0], base_z=0, height=3, name="Wall"))
        model.execute_bim_command("create_slab", dict(
            body, outline=[[0, 0], [5, 0], [5, 4], [0, 4]], base_z=-0.2, name="Floor"))
        assert [style.Name for style in model.by_type("IfcSurfaceStyle")] == ["Brick red"]
        assert len(model.by_type("IfcStyledItem")) == 2


def test_bim_errors_do_not_publish():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"))
        wall = dict(storey_id=seed.created_ids.bootstrap.storey, start=[0, 0], end=[5, 0],
                    base_z=0, thickness=0.2, height=3, name="Wall")
        with pytest.raises(slopifc.StaleRevisionError):
            model.execute_bim_command("create_straight_wall", wall, expected_revision=0)
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("create_straight_wall", dict(wall, unknown=True))
        with pytest.raises(ValueError):
            model.execute_bim_command("create_straight_wall", dict(wall, height=float("nan")))
        token = slopifc.CancellationToken()
        try:
            token.cancel()
            with pytest.raises(slopifc.IfcEditCancelledError):
                model.execute_bim_command("create_straight_wall", wall, cancellation=token)
        finally:
            token.release()
        assert model.get_revision() == seed.revision
