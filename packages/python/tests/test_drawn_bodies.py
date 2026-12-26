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


TETRA = [(1, 3, 2), (1, 2, 4), (1, 4, 3), (2, 3, 4)]
UNIT_VOLUME = "(0.,0.,0.),(1.,0.,0.),(0.,2.,0.),(0.,0.,3.)"


def _draw_triangles(coords, triangles, flag=".F."):
    faces = ",".join(str(x) for x in triangles)
    source = WALL.read_text().split("#10=")[0] + f"""
#10=IFCCARTESIANPOINTLIST3D(({coords}));
#11=IFCTRIANGULATEDFACESET(#10,$,{flag},({faces}),$);
#12=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#20=IFCWALL('GW',$,'Wall',$,$,#5,#13,$);
ENDSEC;END-ISO-10303-21;"""
    with slopifc.open_bytes(source.encode()) as model:
        return model.prepare_geometry()


@pytest.mark.parametrize("variant, expected_closed", [
    ("inward", True), ("flipped_face", False), ("double", False), ("missing", False),
])
def test_triangle_winding_and_incidence_override_ifc_flag(variant, expected_closed):
    triangles = TETRA.copy()
    if variant == "inward":
        triangles = [face[::-1] for face in triangles]
    elif variant == "flipped_face":
        triangles[0] = triangles[0][::-1]
    elif variant == "double":
        triangles *= 2  # Every edge is balanced, but has four uses.
    else:
        triangles.pop(0)
    drawn = _draw_triangles(UNIT_VOLUME, triangles, ".F." if expected_closed else ".T.")
    facts = drawn.bodies()
    assert facts.closed.tolist() == [expected_closed]
    assert facts.area[0] == {"double": 18., "missing": 8.}.get(variant, 9.)
    _check_triangles(drawn)


def _check_volume_and_area(drawn, volume):
    facts = drawn.bodies()
    assert facts.closed.tolist() == [volume != 0]
    if volume:
        assert facts.volume[0] == pytest.approx(volume, rel=1e-12, abs=0)
    else:
        assert np.isnan(facts.volume[0])
    # Transform positions only. A collapsed matrix has no inverse for normals.
    mesh = drawn.mesh(0)
    linear = drawn.instances.matrices[0, :3, :3].astype(float)
    p = mesh.vertices[mesh.triangles] @ linear.T
    cross = np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0])
    assert facts.area[0] == pytest.approx(np.linalg.norm(cross, axis=1).sum() / 2, rel=1e-12)


@pytest.mark.parametrize("first_face", [(1, 3, 2), (2, 1, 3), (3, 2, 1)])
@pytest.mark.parametrize("reverse", [False, True])
def test_subdivided_tetrahedron_edge(first_face, reverse):
    # Point 3 splits edge 2–5 on both incident faces. Subtracting point 1
    # from points 2 and 3 gives identical edges even in binary64.
    faces = [first_face, (1, 5, 3), (1, 2, 4), (1, 4, 5), (2, 3, 4), (3, 5, 4)]
    if reverse:
        faces = [face[::-1] for face in faces]
    source = COLUMNS.read_text().split("#7=")[0] + f"""
#7=IFCPROJECT('project',$,'Geometry',$,$,$,$,(#9),#6);
#8=IFCLOCALPLACEMENT($,#4);
#9=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-3,#4,$);
#10=IFCCARTESIANPOINTLIST3D(((1010.,1010.,0.),(0.,0.,0.),(1.E-13,0.,0.),(0.,0.,1000.),(1000.,0.,0.)));
#11=IFCTRIANGULATEDFACESET(#10,$,.T.,({','.join(map(str, faces))}),$);
#12=IFCSHAPEREPRESENTATION(#9,'Body','Tessellation',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#20=IFCWALL('GW',$,'Wall',$,$,#8,#13,$);
ENDSEC;END-ISO-10303-21;"""
    options = slopifc.GeometryOptions(coordinate_to_origin=False, diagnostics="strict")
    with slopifc.open_bytes(source.encode()) as model:
        drawn = model.prepare_geometry(options)
    p = drawn.mesh(0).vertices.astype(float)
    assert 0 < p[2, 0] < p[4, 0]
    _check_volume_and_area(drawn, p[0, 1] * p[4, 0] * p[3, 2] / 6)


@pytest.mark.parametrize("last_face", [(2, 3, 4), (3, 4, 2), (4, 2, 3)])
@pytest.mark.parametrize("offset", ["0.", "1.E-20"])
def test_coplanar_and_thin_tetrahedron(last_face, offset):
    # z = x + y exactly in the render buffer until we perturb the last x.
    coords = f"(0.,0.,0.),(0.7,0.7,1.4),(0.1,0.,0.1),({offset},0.1,0.1)"
    drawn = _draw_triangles(coords, TETRA[:-1] + [last_face])
    a, b, dx = np.array([0.7, 0.1, offset], np.float32).astype(float)
    _check_volume_and_area(drawn, a * b * dx / 6)


@pytest.mark.parametrize("offset", ["0.", "1.E-20"])
def test_disjoint_opposite_shells(offset):
    # The second tetrahedron is the point reflection of the first, translated
    # strictly away from it. Only the small x offset contributes net volume.
    coords = (f"(0.,0.,0.),(0.1,0.2,0.),(0.,0.1,0.1),({offset},0.,0.3),"
              "(-0.1,0.,0.),(-0.2,-0.2,0.),(-0.1,-0.1,-0.1),(-0.1,0.,-0.3)")
    drawn = _draw_triangles(coords, TETRA + [tuple(i + 4 for i in face) for face in TETRA])
    a, b, dx = np.array([0.2, 0.1, offset], np.float32).astype(float)
    _check_volume_and_area(drawn, a * b * dx / 6)


@pytest.mark.parametrize("last_row", [[0.1, 0.1, 0.], [0., 0., 1.], [0., 1.e-20, 1.]])
def test_dependent_and_nearly_dependent_placement_columns(last_row):
    drawn = _draw_triangles(UNIT_VOLUME, TETRA)
    m = drawn.instances.matrices.copy()
    m[0, :3, :3] = [[0.1, 0.1, 0.7], [0.1, 0.1, 0.1], last_row]
    placed = replace(drawn, instances=replace(drawn.instances, matrices=m))
    a, b, c = m[0, :3, :3].astype(float)
    _check_volume_and_area(placed, abs(a[0] * (a[2] - b[2]) * (c[1] - c[0])))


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
