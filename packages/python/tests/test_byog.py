import ctypes
import pytest

np = pytest.importorskip("numpy")
trimesh = pytest.importorskip("trimesh")
ifc = pytest.importorskip("ifcopenshell")
import ifcopenshell.geom
import ifcopenshell.validate

from slopifc import edit
from slopifc.adapters.trimesh_adapter import trimesh_to_asset


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_scene_round_trip(schema):
    mesh = trimesh.creation.box(extents=[1, 2, 3])
    mesh.visual.face_colors = [255, 0, 0, 128]
    scene = trimesh.Scene()
    scene.add_geometry(mesh, geom_name="box", node_name="one")
    frame = np.eye(4)
    frame[0, 3] = 4
    scene.graph.update(frame_to="two", matrix=frame, geometry="box")
    asset = trimesh_to_asset(scene)
    ptr, _ = edit._column(edit._Keep(), asset["positions"], "f8", 1, "positions")
    assert ctypes.cast(ptr, ctypes.c_void_p).value == asset["positions"].ctypes.data
    with edit.create(schema) as model:
        seed = model.bootstrap(
            "Trimesh",
            length_prefix="milli",
            spatial=dict(site="Site", building="Building", storey="Level"),
            owner=dict(
                person="Test",
                organization="Interop",
                application="Oracle",
                application_identifier="test",
                application_version="1",
                timestamp=0,
            ),
        )
        result = model.place_geometry(
            asset,
            storey_id=seed.created_ids.bootstrap.storey,
            name="Boxes",
            expected_revision=seed.content_revision,
        )
        assert result.content_revision == seed.content_revision + 1
        product_id, map_id = result.created_ids.row_ids
        assert map_id
        saved = model.save_buffered().bytes
        model.replace_product_geometry(product_id, trimesh_to_asset(mesh))
        model.undo()
        assert model.save_buffered().bytes == saved
    model = ifc.file.from_string(saved.decode())
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(model, logger, express_rules=True)
    assert not logger.statements, logger.statements
    (rep,) = model.by_id(product_id).Representation.Representations
    assert [item.MappingSource.id() for item in rep.Items] == [map_id, map_id]
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)
    shape = ifcopenshell.geom.create_shape(settings, model.by_id(product_id))
    geo = shape.geometry
    vertices = np.reshape(geo.verts, (-1, 3))
    np.testing.assert_allclose(vertices.min(axis=0), [-0.5, -1, -1.5], atol=2e-5)
    np.testing.assert_allclose(vertices.max(axis=0), [4.5, 1, 1.5], atol=2e-5)
    triangles = vertices[np.reshape(geo.faces, (-1, 3))]
    assert np.einsum(
        "ij,ij->", triangles[:, 0], np.cross(triangles[:, 1], triangles[:, 2])
    ) / 6 == pytest.approx(12)
    (style,) = geo.materials
    np.testing.assert_allclose(style.diffuse.components, [1, 0, 0])
    assert 1 - style.transparency == pytest.approx(128 / 255)
