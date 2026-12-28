"""Storey reassignment through the public BIM command API."""

import pytest

import slopifc
from slopifc import Ref, bim


@pytest.fixture
def house():
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        upper = model.execute_bim_command("create_storey", bim.CreateStorey(
            building_id=at.building, name="Upper", elevation=3,
        )).output["storey_id"]
        slab = model.execute_bim_command("create_slab", bim.CreateSlab(
            storey_id=at.storey, outline=[(0, 0), (2, 0), (2, 2), (0, 2)],
            base_z=0.9, thickness=0.2, name="Cover",
        )).output["slab_id"]
        yield model, at.storey, upper, slab


def check_slab(model, slab, guid, storey, world_z):
    product = model.by_id(slab)
    assert product.GlobalId == guid
    assert product.ObjectPlacement.PlacementRelTo.id == model.by_id(storey).ObjectPlacement.id
    relations = model.by_type("IfcRelContainedInSpatialStructure")
    assert all(r.RelatedElements for r in relations)
    assert [r.RelatingStructure.id for r in relations for e in r.RelatedElements if e.id == slab] == [storey]
    info = model.execute_bim_query("recognize_slab", slab)
    elevation = model.execute_bim_query("recognize_storey", storey)["elevation"]
    assert elevation + info["base_z"] == pytest.approx(world_z, abs=1e-9)


@pytest.mark.parametrize("keep, world_z", [(None, 0.9), ("place", 0.9), ("height", 3.9)])
def test_move_to_storey(house, keep, world_z):
    model, ground, upper, slab = house
    wall = model.execute_bim_command("create_straight_wall", bim.CreateStraightWall(
        storey_id=ground, start=(0, 0), end=(5, 0), base_z=0, thickness=0.2, height=3, name="Wall",
    )).output["wall_id"]
    door = model.execute_bim_command("place_hosted_door", bim.PlaceHostedDoor(
        wall_id=wall, offset_along_wall=1, width=0.9, height=2.1, frame_width=0.05, frame_depth=0.08, name="Door",
    )).output
    guid = model.by_id(slab).GlobalId
    before = model.get_revision()
    request = bim.MoveToStorey(ids=[model.by_id(wall), Ref(slab)], storey_id=Ref(upper))
    if keep is not None:
        request.update(keep=keep, random_bytes=bytes(range(16)))
    moved = model.execute_bim_command("move_to_storey", request, expected_revision=before)
    assert moved.output == {"ids": [wall, slab]}
    assert moved.mutation.revision == model.get_revision() == before + 1
    check_slab(model, slab, guid, upper, world_z)
    model.undo()
    check_slab(model, slab, guid, ground, 0.9)
    model.redo()
    with slopifc.open_for_edit_bytes(model.save_buffered().bytes) as saved:
        check_slab(saved, slab, guid, upper, world_z)
        assert saved.execute_bim_query("recognize_wall", wall)["storey_id"] == upper
        hosted = saved.execute_bim_query("recognize_hosted_door", door["door_id"])
        assert (hosted["wall_id"], hosted["opening_id"]) == (wall, door["opening_id"])


def test_split_containment_uses_supplied_entropy(house):
    model, ground, upper, slab = house
    source, = model.by_type("IfcRelContainedInSpatialStructure")
    with model.transaction() as tx:
        other = tx.create_typed("IfcSlab", GlobalId=slopifc.generate_global_id(), Name="Stay")
        tx.stage_attributes([(source.id, 4, [Ref(slab), Ref(other)])])
    revision = model.get_revision()
    request = bim.MoveToStorey(ids=[slab], storey_id=upper, random_bytes=b"")
    with pytest.raises(slopifc.IfcEditError) as failure:
        model.execute_bim_command("move_to_storey", request)
    assert failure.value.required_random_bytes == 16
    assert model.get_revision() == revision
    seed = bytes(range(16))
    request["random_bytes"] = seed
    model.execute_bim_command("move_to_storey", request)
    assert model.by_guid(slopifc.generate_global_id(seed)).RelatingStructure.id == upper
    assert source.RelatingStructure.id == ground
    assert [e.id for e in source.RelatedElements] == [other]


def test_invalid_move_does_not_publish(house):
    model, ground, upper, slab = house
    revision = model.get_revision()
    valid = bim.MoveToStorey(ids=[slab], storey_id=upper)
    for change, field in [
        (dict(ids=[slab, 0]), "ids[1]"),
        (dict(storey_id=0), "storey_id"),
        (dict(keep="floor"), "keep"),
        (dict(random_bytes="!"), "random_bytes"),
    ]:
        with pytest.raises(slopifc.IfcEditError) as failure:
            model.execute_bim_command("move_to_storey", valid | change)
        assert failure.value.code == "invalid_value"
        assert f"move_to_storey.{field}" in str(failure.value)
    for change in [dict(ids=[]), dict(ids=[slab, slab]), dict(storey_id=slab)]:
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("move_to_storey", valid | change)
    with pytest.raises(slopifc.StaleRevisionError):
        model.execute_bim_command("move_to_storey", valid, expected_revision=revision - 1)
    assert model.get_revision() == revision
    assert model.execute_bim_query("recognize_slab", slab)["storey_id"] == ground
