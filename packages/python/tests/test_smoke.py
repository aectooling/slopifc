"""End-to-end smoke paths through the Python binding. Core behaviour is tested in Zig."""
import ctypes
import io
from pathlib import Path
import re

import pytest
import slopifc
from slopifc import _edit_abi as abi
from slopifc.geometry import _Descriptor, _Span

ROOT = Path(__file__).resolve().parents[3]
WALL = ROOT / "testdata/wall_with_opening.ifc"
COLUMN = ROOT / "testdata/column.ifc"
HEADER = (ROOT / "include/slopifc_native.h").read_text(encoding="utf-8")

# sizeof() from include/slopifc_native.h on 64-bit targets.
EDIT_SIZES = {
    "Options": 48, "AttributeEdit": 48, "State": 96, "Change": 48, "ClearPreflight": 40, "ResultView": 232,
    "Cursor": 48, "ReadRow": 56, "ReadView": 104, "ErrorView": 304, "BrepColumns": 544, "PathIdentityView": 120,
    "PathTimings": 64, "PathOutcomeView": 216, "HelperOptions": 56, "OwnerHistory": 40, "PropertyEdit": 160,
    "SingleValue": 40, "AddPropertySet": 136, "MembershipEdit": 56, "Route": 24, "Created": 32,
    "HelperView": 96, "Referrer": 40, "ReferrerView": 40, "ReferenceIndexInfo": 80, "NamedOptions": 56,
    "NamedAttributeEdit": 96, "NamedPropertyOptions": 128, "DeleteIndexBudget": 48, "DeleteIndexInfo": 64,
    "Command": 152, "HeaderStamp": 64, "Bootstrap": 272, "BootstrapIds": 72, "CreatedView": 144,
    "TypedCreate": 64, "MeshColumns": 104, "SweptSolidColumns": 208, "Frames": 48, "ProductColumns": 216,
    "MappedItemColumns": 120, "StoreyRow": 24, "StoreyRequest": 72, "ValidateRequest": 72,
}


def test_ctypes_layouts_and_statuses_match_the_header():
    for name, size in EDIT_SIZES.items():
        assert ctypes.sizeof(getattr(abi, name)) == size, name
    assert ctypes.sizeof(_Span) == 16 and ctypes.sizeof(_Descriptor) == 488
    block = HEADER.split("enum {\n SLOPIFC_EDIT_OK = 0,")[1].split("};")[0]
    statuses = {int(v): n.lower() for n, v in re.findall(r"SLOPIFC_EDIT_([A-Z_0-9]+) = (\d+)", "SLOPIFC_EDIT_OK = 0," + block)}
    assert {k: ("entity_referenced" if v == "referrers_blocked" else v) for k, v in statuses.items()} == abi.STATUS_NAMES


def test_reads_entities_from_real_files():
    with slopifc.open(WALL) as model:
        assert model.schema == "IFC4"
        wall = model.by_id(20)
        assert wall.is_a("IfcWall") and wall.Name == "Wall"
        assert [entity.id for entity in model.by_type("IfcOpeningElement")] == [50]
    with slopifc.open(COLUMN) as model:
        assert model.schema == "IFC2X3" and model.by_type("IfcColumn")


def test_prepares_geometry_with_the_opening_cut():
    np = pytest.importorskip("numpy")
    with slopifc.open(WALL) as model:
        geometry = model.prepare_geometry()
    assert geometry.entities.express_ids.tolist() == [20]
    vertices = geometry.instance_mesh(0).vertices
    np.testing.assert_allclose(sorted(vertices.max(axis=0) - vertices.min(axis=0)), [0.2, 3, 4], rtol=1e-5)


def test_moves_geometry_to_the_origin_by_default():
    np = pytest.importorskip("numpy")
    with slopifc.open(WALL) as model:
        placed = model.prepare_geometry(slopifc.GeometryOptions(coordinate_to_origin=False))
        with model.iter_geometry() as batches:
            moved = [model.prepare_geometry(), *batches]
    centre = placed.model_bounds.mean(axis=0)
    assert np.abs(centre).max() > 1 and not placed.model_origin.any()
    for geometry in moved:
        np.testing.assert_allclose(geometry.model_origin, centre, atol=1e-6)
        np.testing.assert_allclose(geometry.model_bounds.mean(axis=0), 0, atol=1e-6)
        np.testing.assert_allclose(geometry.world_from_model @ geometry.instances.matrices[0],
                                   placed.instances.matrices[0], atol=1e-6)
        np.testing.assert_allclose(geometry.instance_mesh(0).vertices, placed.instance_mesh(0).vertices, atol=1e-6)


def test_edit_save_and_reopen(tmp_path):
    path = tmp_path / "edited.ifc"
    with slopifc.open_for_edit(WALL) as model:
        model.set_attribute(20, "Name", "Renamed wall")
        model.add_property_set({"products": [20], "name": "Smoke",
                                "properties": [{"name": "Status", "value": slopifc.TypedValue("IFCLABEL", ("Checked",))}]})
        with pytest.raises(slopifc.ReferencedEntityError):
            model.delete([20])
        model.save(path)
    with slopifc.open(path) as reopened:
        assert reopened.by_id(20).Name == "Renamed wall"
        [pset] = [s for s in reopened.by_type("IfcPropertySet") if s.Name == "Smoke"]
        assert pset.HasProperties[0].NominalValue == slopifc.TypedValue("IFCLABEL", ("Checked",))
    with pytest.raises(IOError):
        slopifc.open_bytes(b"not IFC")


@pytest.mark.parametrize("failure", ["blocked", "partial", "zero", "boolean", "flush"])
def test_stream_delivery_failure_preserves_dirty_revision(failure):
    class Sink(io.BytesIO):
        def write(self, data):
            if failure == "blocked" or (failure == "partial" and self.tell()):
                return None
            if failure == "zero":
                return 0
            if failure == "boolean":
                return True
            return super().write(data[:7])

        def flush(self):
            if failure == "flush":
                raise OSError("flush failed")
            super().flush()

    with slopifc.open_for_edit(WALL) as model:
        model.set_attribute(20, "Name", "Changed")
        sink = Sink()
        with pytest.raises(slopifc.ExternalOutcomeUnknownError) as exc:
            model.write_to(sink)
        assert exc.value.all_chunks_accepted == (failure == "flush")
        assert model.get_state().dirty
        if failure in ("blocked", "partial"):
            assert "expected a positive byte count" in str(exc.value)
        if failure == "partial":
            assert sink.tell() == 7
        # A fresh delivery of the same revision must still succeed.
        saved = io.BytesIO()
        with model.write_to(saved):
            assert not model.get_state().dirty
        with slopifc.open_bytes(saved.getvalue()) as reopened:
            assert reopened.by_id(20).Name == "Changed"


def test_material_indices_are_checked_before_ctypes_narrowing():
    asset = dict(positions=[0., 0., 0., 1., 0., 0., 0., 1., 0.], indices=[0, 1, 2],
                 offsets=[0, 0], closed=[0], rgba=[[1., 0., 0., 1.]], material_flags=[0],
                 names=[], name_offsets=[0, 0], parts=[0], groups=[0, 1])
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("Materials", spatial=dict(site="S", building="B", storey="L"))
        storey = seed.created_ids.bootstrap.storey
        for index in (2**32, 2**32 - 1, -(2**32), 2**31, -(2**31) - 1, True):
            with pytest.raises(slopifc.IfcEditError, match="signed 32-bit"):
                model.place_geometry(dict(asset, materials=[index]), storey_id=storey, name="Invalid")
            assert model.get_revision() == seed.content_revision
        for index in (-1, 0):
            model.place_geometry(dict(asset, materials=[index]), storey_id=storey, name="Valid")


def test_author_storeys_and_spaces(tmp_path):
    path = tmp_path / "rooms.ifc"
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap("Rooms", spatial={"site": "Site", "building": "Building", "storey": "Ground"})
        ids = boot.created_ids.bootstrap
        upper, = model.add_storeys(ids.building, [{"name": "Upper", "elevation": 3.5}]).created_ids.row_ids
        solid, = model.add_swept_solids({
            "profile_kinds": [3], "profile_parameters": [0, 0, 0, 0], "placements": {"positions": [0, 0, 0]},
            "kinds": [0], "directions": [0, 0, 1], "depths_or_angles": [2.8],
            "ring_points": [0, 0, 4, 0, 4, 3, 0, 3], "ring_offsets": [0, 4], "profile_ring_offsets": [0, 1],
        }).created_ids.row_ids
        room, wall = model.add_products({
            "kinds": [8, 0], "placements": {"positions": [0, 0, 0, 0, 0, 0]}, "body_context": ids.body_context,
            "containers": [upper, upper], "items": [solid, solid], "item_offsets": [0, 1, 2], "names": ["Room", "Wall"],
        }).created_ids.row_ids
        model.set_attribute(room, "LongName", "Meeting room")
        model.save(path)

    with slopifc.open(path) as reopened:
        assert len(reopened.by_type("IfcBuildingStorey")) == 2
        assert reopened.by_id(upper).Elevation == 3.5
        space, = reopened.by_type("IfcSpace")
        assert (space.id, space.Name, space.LongName) == (room, "Room", "Meeting room")
        aggregate, = [rel for rel in reopened.by_type("IfcRelAggregates") if rel.RelatingObject.id == upper]
        assert [entity.id for entity in aggregate.RelatedObjects] == [room]
        containment, = reopened.by_type("IfcRelContainedInSpatialStructure")
        assert containment.RelatingStructure.id == upper
        assert [entity.id for entity in containment.RelatedElements] == [wall]
