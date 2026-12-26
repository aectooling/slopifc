"""Measurements of prepared triangles, including the square frame in #307."""
from collections import Counter
from dataclasses import replace
from pathlib import Path

import numpy as np
import pytest

import slopifc


ROOT = Path(__file__).resolve().parents[3]
COLUMNS = ROOT / "src/slopifc/testing/geometry.ifc.txt"
WALL = ROOT / "testdata/wall_with_opening.ifc"


def _check_triangles(drawn):
    """Independent calculation on materialized, placed meshes."""
    table = drawn.bodies()
    assert len(table) == len(drawn.instances)
    for i in range(len(table)):
        mesh = drawn.instance_mesh(i)
        _, ids = np.unique(mesh.vertices, axis=0, return_inverse=True)
        edges = Counter((a, b) for u, v, w in ids.ravel()[mesh.triangles]
                        for a, b in ((u, v), (v, w), (w, u)))
        assert table.closed[i] == all(n == edges[b, a] == 1 for (a, b), n in edges.items())
        p = mesh.vertices[mesh.triangles] - mesh.vertices[0]
        cross = np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0])
        assert table.area[i] == pytest.approx(np.linalg.norm(cross, axis=1).sum() / 2, rel=1e-10)
        if table.closed[i]:
            assert table.volume[i] == pytest.approx(abs(np.linalg.det(p).sum()) / 6, rel=1e-10)
        else:
            assert np.isnan(table.volume[i])


@pytest.fixture
def frames(tmp_path):
    outer = [(0, 0), (3, 0), (3, 3), (0, 3)]
    inner = [(1, 1), (2, 1), (2, 2), (1, 2)]
    points = np.array([(*p, z) for z in (0., 1.) for p in outer + inner])
    faces = []
    for k in range(4):
        m = (k + 1) % 4
        faces += [(8+k, 8+m, 12+m), (8+k, 12+m, 12+k), (k, 4+m, m), (k, 4+k, 4+m),
                  (k, m, 8+m), (k, 8+m, 8+k), (4+k, 12+m, 4+m), (4+k, 12+k, 12+m)]
    path = tmp_path / "frames.ifc"
    model = slopifc.create("IFC4")
    ids = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        for missing in (0, 1):
            triangles = np.array(faces[missing:], np.uint32)
            item = tx.add_triangle_meshes(
                points, triangles, np.array([0, len(points)], np.uint64),
                np.array([0, len(triangles)], np.uint64), np.array([1 - missing], np.uint8),
            ).row_ids[0]
            tx.add_products({"type_names": ["IfcWall"], "containers": [ids.storey],
                             "body_context": ids.body_context, "placements": [[5. * missing, 0., 0.]],
                             "items": [int(item)], "item_offsets": [0, 1]})
    model.save(path)
    model.close()
    return path


@pytest.mark.parametrize("copy", [True, False])
@pytest.mark.parametrize("options", [{}, {"crease_normals": True}, {"include_normals": False, "include_bounds": False}])
def test_issue_307(frames, copy, options):
    with slopifc.open(frames) as model:
        drawn = model.prepare_geometry(slopifc.GeometryOptions(**options), copy=copy)
    assert "_bodies" not in vars(drawn)
    facts = drawn.bodies()
    assert isinstance(facts, slopifc.BodyTable)
    assert drawn.bodies() is facts
    assert facts.closed.dtype == np.bool_
    assert facts.area.dtype == facts.volume.dtype == np.float64
    assert all(not col.flags.writeable for col in (facts.closed, facts.area, facts.volume))
    assert facts.closed.tolist() == [True, False]
    assert facts.area.tolist() == [32., 30.5]
    assert facts.volume[0] == 8 and np.isnan(facts.volume[1])
    _check_triangles(drawn)


@pytest.mark.parametrize("variant, expected_closed", [
    ("inward", True), ("flipped_face", False), ("double", False), ("missing", False),
])
def test_triangle_winding_and_incidence_override_ifc_flag(variant, expected_closed):
    triangles = [(1, 3, 2), (1, 2, 4), (1, 4, 3), (2, 3, 4)]
    if variant == "inward":
        triangles = [face[::-1] for face in triangles]
    elif variant == "flipped_face":
        triangles[0] = triangles[0][::-1]
    elif variant == "double":
        triangles *= 2  # Every edge is balanced, but has four uses.
    else:
        triangles.pop(0)
    faces = ",".join(str(x) for x in triangles)
    flag = ".F." if expected_closed else ".T."
    source = WALL.read_text().split("#10=")[0] + f"""
#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,2.,0.),(0.,0.,3.)));
#11=IFCTRIANGULATEDFACESET(#10,$,{flag},({faces}),$);
#12=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#20=IFCWALL('GW',$,'Wall',$,$,#5,#13,$);
ENDSEC;END-ISO-10303-21;"""
    with slopifc.open_bytes(source.encode()) as model:
        drawn = model.prepare_geometry()
    facts = drawn.bodies()
    assert facts.closed.tolist() == [expected_closed]
    assert facts.area[0] == {"double": 18., "missing": 8.}.get(variant, 9.)
    _check_triangles(drawn)


@pytest.mark.parametrize("copy", [True, False])
@pytest.mark.parametrize("cut, area, volume", [(True, 24., 2.), (False, 26.8, 2.4)])
def test_opening_and_batch_lifetime(copy, cut, area, volume):
    source = WALL.read_text().replace("(1.5,0.,0.5)", "(0.,0.,0.5)")
    options = slopifc.GeometryOptions(subtract_openings=cut, diagnostics="strict", crease_normals=True)
    with slopifc.open_bytes(source.encode()) as model:
        whole = model.prepare_geometry(options, copy=copy)
        with model.iter_geometry(options, copy=copy) as batches:
            batch, = batches
    for drawn in (whole, batch):
        facts = drawn.bodies()
        assert facts.closed.tolist() == [True]
        assert facts.area[0] == pytest.approx(area)
        assert facts.volume[0] == pytest.approx(volume)
        _check_triangles(drawn)


@pytest.mark.parametrize("operator, dimensions", [
    ("3D($,$,#1,1.,$)", (0.4, 0.6, 3.)),
    ("3D($,#8,#1,2.,$)", (0.8, 1.2, 6.)),
    ("3DNONUNIFORM($,#8,#1,2.,$,3.,4.)", (0.8, 1.8, 12.)),
])
def test_millimetre_mapped_columns(operator, dimensions):
    source = COLUMNS.read_text().replace("#14=", "#8=IFCDIRECTION((0.,-1.,0.));\n#14=")
    source = source.replace("3D($,$,#1,1.,$)", operator)
    with slopifc.open_bytes(source.encode()) as model:
        drawn = model.prepare_geometry(implicit_instancing=True, workers=2)
    assert len(drawn.instances) == 2
    assert len(drawn.geometries) == 1
    x, y, z = dimensions
    facts = drawn.bodies()
    assert facts.closed.all()
    np.testing.assert_allclose(facts.area, 2 * (x*y + x*z + y*z), rtol=1e-6)
    np.testing.assert_allclose(facts.volume, x*y*z, rtol=1e-6)
    _check_triangles(drawn)


def test_interleaved_placements_use_linear_part_only(frames):
    with slopifc.open(frames) as model:
        drawn = model.prepare_geometry()
    # Exercise the stored instance transforms directly, including cases where
    # the IFC reader normally bakes the scale into the mesh.
    order = np.array([1, 0, 1, 0, 0, 0])
    inst = drawn.instances
    matrices = np.tile(np.eye(4, dtype=np.float32), (len(order), 1, 1))
    matrices[1, :3, :3] = np.diag([-2, 2, 2])
    matrices[2:5, :3, :3] = [[0., -3., 1.], [2., 0., 0.], [0., 0., 4.]]
    matrices[4, :3, 3] = [-100, 200, 300]
    instances = replace(inst, matrices=matrices, geometry_indices=inst.geometry_indices[order],
                        flags=(np.linalg.det(matrices) < 0).astype(np.uint8),
                        material_indices=inst.material_indices[order], entity_indices=inst.entity_indices[order])
    placed = replace(drawn, instances=instances)
    facts = placed.bodies()
    assert facts.closed.tolist() == [False, True, False, True, True, True]
    np.testing.assert_allclose(facts.volume, [np.nan, 64., np.nan, 192., 192., 8.])
    assert facts.area[1] == 128.
    _check_triangles(placed)
    # The translations swamp all local dimensions, even in double precision.
    distant = matrices.copy()
    distant[:, :3, 3] = 1.e25
    far = replace(placed, instances=replace(instances, matrices=distant)).bodies()
    np.testing.assert_array_equal(far.volume, facts.volume)
    np.testing.assert_array_equal(far.area, facts.area)
    distant[-1, 2, 2] = 0.
    collapsed = replace(placed, instances=replace(instances, matrices=distant)).bodies()
    assert not collapsed.closed[-1] and np.isnan(collapsed.volume[-1])
    assert collapsed.area[-1] == 16.


def test_empty_selection():
    with slopifc.open_bytes(COLUMNS.read_bytes()) as model:
        drawn = model.prepare_geometry(slopifc.GeometryOptions(express_ids=[]))
    facts = drawn.bodies()
    assert len(facts) == 0
    assert facts.closed.shape == facts.area.shape == facts.volume.shape == (0,)
