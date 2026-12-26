"""Plain mesh and prepared asset examples for both geometry edits (#186)."""

import pytest

import slopifc
from slopifc.edit import mesh_asset


VERTICES = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
TRIANGLES = [(0, 1, 2)]


@pytest.fixture
def project():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"})
        yield model, seed.created_ids.bootstrap.storey


def test_plain_mesh_example(project):
    model, storey = project
    asset = mesh_asset(VERTICES, TRIANGLES)
    placed = model.place_geometry(asset, storey_id=storey, name="Panel")
    product_id = placed.created_ids.row_ids[0]
    assert not model.by_type("IfcSurfaceStyle")
    blue = mesh_asset(VERTICES, TRIANGLES, rgba=(0.1, 0.3, 0.9, 0.8))
    model.replace_product_geometry(product_id, blue)
    data = model.save_buffered().bytes
    assert b"IFCSURFACESTYLE($,.BOTH." in data
    assert model.by_id(product_id).Name == "Panel"
    assert len(model.by_type("IfcTriangulatedFaceSet")) == 1


def test_flat_mesh_and_prepared_instances(project):
    model, storey = project
    asset = mesh_asset([0, 0, 0, 1, 0, 0, 0, 1, 0], [0, 1, 2], rgba=[1, 0, 0, 1], double_sided=False)
    placed = model.place_geometry(asset, storey_id=storey, name="Panel")
    assert b"IFCSURFACESTYLE($,.POSITIVE." in model.save_buffered().bytes
    name = "Blå".encode()
    prepared = dict(
        positions=VERTICES + VERTICES, indices=TRIANGLES + TRIANGLES, offsets=[(0, 0), (3, 1)],
        closed=[0, 0], materials=[0, -1], rgba=[[0., 0., 1., 1.]], material_flags=[1],
        names=name, name_offsets=[0, len(name)], parts=[0, 1], groups=[0, 2],
        nodes=[0, 0], positions_xyz=[(0, 0, 0), (2, 0, 0)],
        axes=[(0, 0, 1)] * 2, refs=[(1, 0, 0)] * 2, scales=[(1, 1, 1)] * 2, mirrored=[0, 1],
    )
    model.replace_product_geometry(placed.created_ids.row_ids[0], prepared)
    assert len(model.by_type("IfcMappedItem")) == 2
    assert len(model.by_type("IfcTriangulatedFaceSet")) == 2
    assert model.by_type("IfcSurfaceStyle")[0].Name == "Blå"


@pytest.mark.parametrize("replace", [False, True])
def test_asset_errors_use_python_keys_and_leave_revision_unchanged(project, replace):
    model, storey = project
    good = mesh_asset(VERTICES, TRIANGLES)
    placed = model.place_geometry(good, storey_id=storey, name="Panel")

    def apply(asset):
        if replace:
            model.replace_product_geometry(placed.created_ids.row_ids[0], asset)
        else:
            model.place_geometry(asset, storey_id=storey, name="Invalid")

    with pytest.raises(slopifc.IfcEditError, match="positions.*indices.*groups.*mesh_asset"):
        apply({})
    with pytest.raises(slopifc.IfcEditError, match="offsets.*closed.*materials.*name_offsets.*parts"):
        apply(dict(positions=VERTICES, indices=TRIANGLES, groups=[0, 1]))
    for asset in (dict(good, material_flags=[1]), dict(good, rgba=[1, 0, 0, 1], name_offsets=[0, 0]),
                  dict(good, rgba=[1, 0, 0, 1], name_offsets=[0, 0], material_flags=[2])):
        with pytest.raises(slopifc.IfcEditError, match="material_flags") as exc:
            apply(asset)
        assert exc.value.column == "material_flags"
        assert exc.value.code == "invalid_columns"
    for bad in (dict(good, groups=[]), dict(good, indices=[0, 1, 3]), dict(good, nodes=[0]),
                dict(good, indices=[(0, 1)]), dict(good, materials=[0])):
        with pytest.raises(slopifc.IfcEditError):
            apply(bad)
    assert model.get_revision() == placed.content_revision


def test_numpy_mesh_columns(project):
    np = pytest.importorskip("numpy")
    model, storey = project
    positions = np.array(VERTICES, dtype="f4")
    indices = np.array(TRIANGLES, dtype="u4")
    asset = mesh_asset(positions, indices)
    placed = model.place_geometry(asset, storey_id=storey, name="Panel")
    model.replace_product_geometry(placed.created_ids.row_ids[0], dict(asset, offsets=np.array([[0, 0]], dtype="u4")))
    with pytest.raises(slopifc.IfcEditError, match="uint32"):
        model.place_geometry(dict(asset, indices=indices.astype("i8")), storey_id=storey, name="Invalid")
