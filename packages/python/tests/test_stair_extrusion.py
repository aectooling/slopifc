"""An extrusion must keep its whole profile for every polyline start (#362)."""

from collections import Counter

import numpy as np
import pytest

import slopifc
from slopifc import Enumeration, GeometryOptions, Ref


def _flight(steps, riser):
    ring = [(0.0, -185.0), (0.0, 0.0)]
    for i in range(steps):
        height = round((i + 1) * riser, 6)
        ring.extend([(-i * 270.0, height), (-(i + 1) * 270.0, height)])
    return [*ring, (-steps * 270.0, round(steps * riser - 185.0, 6))]


def _model(ring, *, all_starts=False, authored=False):
    with slopifc.create("IFC4") as model:
        ids = model.bootstrap(
            "Stair", length_prefix="MILLI", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        if authored:
            items = model.add_swept_solids({
                "profile_kinds": [3],
                "profile_parameters": [[0.0] * 4],
                "placements": [[0.0] * 3],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [1300.0],
                "ring_points": ring,
                "ring_offsets": [0, len(ring)],
                "profile_ring_offsets": [0, 1],
            }).created_ids.row_ids
        else:
            items = []
            with model.transaction() as tx:
                def make(name, *args):
                    return Ref(tx.create_typed(name, list(args)))

                points = [make("IfcCartesianPoint", list(p)) for p in ring]
                place = make("IfcAxis2Placement3D", make("IfcCartesianPoint", [0.0] * 3), None, None)
                direction = make("IfcDirection", [0.0, 0.0, 1.0])
                for k in range(len(points) if all_starts else 1):
                    line = make("IfcPolyline", points[k:] + points[:k] + [points[k]])
                    profile = make("IfcArbitraryClosedProfileDef", Enumeration("AREA"), None, line)
                    items.append(make("IfcExtrudedAreaSolid", profile, place, direction, 1300.0).express_id)
        n = len(items)
        model.add_products({
            "kinds": [14] * n,
            "placements": {"positions": [(0, 0, 0)] * n},
            "containers": [ids.storey] * n,
            "body_context": ids.body_context,
            "items": items,
            "item_offsets": list(range(n + 1)),
            "names": ["Flight"] * n,
        })
        return model.save_buffered().bytes


def _check_mesh(mesh, ring, *, rel=1e-6):
    # Source coordinates are millimetres, prepared vertices are in metres.
    x, y = np.asarray(ring).T / 1000
    area = abs(x @ np.roll(y, -1) - y @ np.roll(x, -1)) / 2
    assert len(mesh.vertices) == 2 * len(ring)
    assert len(mesh.triangles) == 4 * len(ring) - 4
    corners = mesh.vertices[mesh.triangles]
    normals = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    for z, sign in [(0.0, -1), (1.3, 1)]:
        cap = np.isclose(corners[:, :, 2], z, atol=1e-7).all(axis=1)
        assert cap.sum() == len(ring) - 2
        signed = normals[cap, 2] * sign / 2
        assert (signed > 0).all()
        assert signed.sum() == pytest.approx(area, rel=rel)
    assert np.linalg.det(corners).sum() / 6 == pytest.approx(area * 1.3, rel=rel)
    edges = Counter()
    for a, b, c in mesh.triangles:
        edges.update([(a, b), (b, c), (c, a)])
    assert all(count == edges[b, a] == 1 for (a, b), count in edges.items())


@pytest.mark.parametrize("riser", [2250 / 13, 173.076923, 166.666667, 3000 / 18, 175.0])
@pytest.mark.parametrize("reverse", [False, True])
def test_stair_all_starts(riser, reverse):
    # 1,955 starts per winding, including all four examples from #362.
    for steps in range(2, 19):
        ring = _flight(steps, riser)
        if reverse:
            ring.reverse()
        with slopifc.open_bytes(_model(ring, all_starts=True)) as file:
            geom = file.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=10))
            assert len(geom.instances) == len(ring), (steps, geom.report["records"])
            assert geom.report["observed_count"] == 0
            for i in range(len(ring)):
                _check_mesh(geom.instance_mesh(i), ring)


@pytest.mark.parametrize("reverse", [False, True])
def test_stair_indexed_ear_search(reverse):
    # 257 corners switch from scalar clipping to the bounding tree.
    ring = _flight(127, 2250 / 13)
    ring = ring[14:] + ring[:14]
    if reverse:
        ring.reverse()
    with slopifc.open_bytes(_model(ring)) as file:
        geom = file.prepare_geometry(GeometryOptions(diagnostics="strict"))
        assert len(geom.instances) == 1
        _check_mesh(geom.instance_mesh(0), ring, rel=5e-6)


def test_stair_authored_start():
    ring = _flight(8, 173.076923)
    with slopifc.open_bytes(_model(ring, authored=True)) as file:
        geom = file.prepare_geometry(GeometryOptions(diagnostics="strict"))
        assert len(geom.instances) == 1
        _check_mesh(geom.instance_mesh(0), ring)


@pytest.mark.parametrize("crossing", [True, False])
def test_invalid_stair_outline(crossing):
    ring = _flight(8, 2250 / 13)
    # Cross the treads with the underside, or touch a non-adjacent vertex.
    ring[-1] = (-2160.0, 1500.0) if crossing else ring[5]
    with slopifc.open_bytes(_model(ring)) as file:
        geom = file.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=4))
        assert not len(geom.instances)
        assert geom.report["records"][0]["detail"] == "self_intersecting_loop"
