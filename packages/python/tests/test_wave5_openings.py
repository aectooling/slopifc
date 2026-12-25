"""Regression tests for Wave 5 openings fixes (#236, #235, #188)."""
import math
import random

import numpy as np
import pytest
import slopifc
from slopifc.edit_values import Enumeration as E, Ref


def _mesh_volume(mesh) -> float:
    v = np.asarray(mesh.vertices, float)
    t = np.asarray(mesh.triangles)
    if len(t) == 0:
        return 0.0
    return float(np.linalg.det(v[t] - v[0]).sum() / 6.0)


def _vertical_ray_hits(mesh, x: float, y: float) -> list[float]:
    """Return z-coordinates where the vertical line (x, y, *) intersects mesh triangles."""
    v = np.asarray(mesh.vertices, float)
    t = np.asarray(mesh.triangles)
    if len(t) == 0:
        return []
    tri = v[t]
    ax, ay = tri[:, 0, 0] - x, tri[:, 0, 1] - y
    bx, by = tri[:, 1, 0] - x, tri[:, 1, 1] - y
    cx, cy = tri[:, 2, 0] - x, tri[:, 2, 1] - y
    c0 = ax * by - ay * bx
    c1 = bx * cy - by * cx
    c2 = cx * ay - cy * ax
    area = c0 + c1 + c2
    pos = (area > 1e-12) & (c0 >= -1e-12) & (c1 >= -1e-12) & (c2 >= -1e-12)
    neg = (area < -1e-12) & (c0 <= 1e-12) & (c1 <= 1e-12) & (c2 <= 1e-12)
    hit = pos | neg
    if not np.any(hit):
        return []
    w0 = c1[hit] / area[hit]
    w1 = c2[hit] / area[hit]
    w2 = c0[hit] / area[hit]
    zs = w0 * tri[hit, 0, 2] + w1 * tri[hit, 1, 2] + w2 * tri[hit, 2, 2]
    return sorted(float(z) for z in zs)


def _wall_with_opening(tmp_path, rep_identifiers, *, mode="best_effort"):
    model = slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )

        def make_solid(x, y, z):
            return new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, x, y),
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                z,
            )

        wall_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [make_solid(4.0, 0.2, 3.0)])],
        )
        host = new("IfcWall", slopifc.generate_global_id(), None, None, None, None, place, wall_shape, None, None)

        opening_reps = [
            new("IfcShapeRepresentation", Ref(boot.body_context), word, "SweptSolid", [make_solid(1.0, 0.4, 1.0)])
            for word in rep_identifiers
        ]
        opening_shape = new("IfcProductDefinitionShape", None, None, opening_reps)
        opening = new(
            "IfcOpeningElement",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            None,
            place,
            opening_shape,
            None,
            E("OPENING"),
        )
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [host], Ref(boot.site))
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, host, opening)
    path = tmp_path / f"wall_{'_'.join(rep_identifiers)}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics=mode, diagnostic_capacity=16))
        mesh = g.instance_mesh(0)
        vol = _mesh_volume(mesh)
        records = [(r["reason"], r["detail"]) for r in g.report["records"]]
        return vol, records


def test_issue_236_reference_opening_not_subtracted(tmp_path):
    body_vol, body_records = _wall_with_opening(tmp_path, ["Body"])
    assert math.isclose(body_vol, 2.20, abs_tol=1e-3)
    assert body_records == []

    for word in ("Reference", "reference", "REFERENCE"):
        ref_vol, ref_records = _wall_with_opening(tmp_path, [word])
        assert math.isclose(ref_vol, 2.40, abs_tol=1e-3)
        assert ref_records == []
        # Strict mode must also succeed cleanly with zero diagnostics.
        strict_vol, strict_records = _wall_with_opening(tmp_path, [word], mode="strict")
        assert math.isclose(strict_vol, 2.40, abs_tol=1e-3)
        assert strict_records == []

    # When an opening carries BOTH Body and Reference, subtract Body as usual.
    both_vol, both_records = _wall_with_opening(tmp_path, ["Reference", "Body"])
    assert math.isclose(both_vol, 2.20, abs_tol=1e-3)
    assert both_records == []

    # Other non-Body/non-Reference identifiers keep existing alternate_representation fallback.
    alt_vol, alt_records = _wall_with_opening(tmp_path, ["Box"])
    assert math.isclose(alt_vol, 2.20, abs_tol=1e-3)
    assert ("opening_fallback", "alternate_representation") in alt_records


_FACES = {
    "slab": [(0, 1, 5, 4), (1, 2, 6, 5), (2, 3, 7, 6), (3, 0, 4, 7)],
    "box": [(0, 1, 2, 3)],
}


def _closed_faces(kind: str):
    quads, n, result = _FACES[kind], 8 if kind == "slab" else 4, []
    sides = [(a, b) for q in quads for a, b in zip(q, q[1:] + q[:1])]
    quads = (
        [q[::-1] for q in quads]
        + [tuple(i + n for i in q) for q in quads]
        + [(a, b, b + n, a + n) for a, b in sides if (b, a) not in sides]
    )
    for a, b, c, d in quads:
        result += [[a + 1, b + 1, c + 1], [a + 1, c + 1, d + 1]]
    return result


def _run_large_coord_slabs(tmp_path, distance: float, word, count: int = 200, off: float = 1e-5):
    pick, model = random.Random(1), slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )

        def product(kind, points, faces, rep_word, *rest):
            item = new("IfcTriangulatedFaceSet", new("IfcCartesianPointList3D", points), None, True, faces, None)
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(boot.body_context), rep_word, "Tessellation", [item])],
            )
            return new(kind, slopifc.generate_global_id(), None, None, None, None, place, shape, None, *rest)

        slabs = []
        hole_centers = {}
        for k in range(count):
            x, y, turn = pick.uniform(1, 8), pick.uniform(1, 6), pick.uniform(0, 1.5)

            def at(a, b, z, slack):
                return [
                    round(v + (pick.choice((-1, 0, 1)) * off if slack else 0), 5)
                    for v in (
                        distance + a * math.cos(0.6435) - b * math.sin(0.6435),
                        distance + 20 * k + a * math.sin(0.6435) + b * math.cos(0.6435),
                        z,
                    )
                ]

            hole = [
                (x + a * math.cos(turn) - b * math.sin(turn), y + a * math.sin(turn) + b * math.cos(turn))
                for a, b in ((0, 0), (0.4, 0), (0.4, 0.25), (0, 0.25))
            ]
            outside = [(0, 0), (10, 0), (10, 8), (0, 8)]
            slab = product(
                "IfcSlab",
                [at(*p, z, i > 3) for z in (0, 0.3) for i, p in enumerate(outside + hole)],
                _closed_faces("slab"),
                "Body",
                None,
            )
            slabs.append(slab)
            hole_world = [at(*p, 0.0, False) for p in hole]
            hole_centers[int(slab.express_id)] = (
                sum(p[0] for p in hole_world) / 4.0,
                sum(p[1] for p in hole_world) / 4.0,
            )
            if word:
                opening = product(
                    "IfcOpeningElement",
                    [at(*p, z, False) for z in (-0.1, 0.4) for p in hole],
                    _closed_faces("box"),
                    word,
                    E("OPENING"),
                )
                new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, slab, opening)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, slabs, Ref(boot.site))

    path = tmp_path / f"slabs_{int(distance)}_{word or 'none'}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=2 * count))
        reasons = {}
        for r in g.report["records"]:
            reasons[(r["reason"], r["detail"])] = reasons.get((r["reason"], r["detail"]), 0) + 1
        cut_volumes = {}
        hole_hits = {}
        for i, row in enumerate(g.instances.entity_indices):
            eid = int(g.entities.express_ids[int(row)])
            mesh = g.instance_mesh(i)
            cut_volumes[eid] = _mesh_volume(mesh)
            hx, hy = hole_centers[eid]
            hole_hits[eid] = _vertical_ray_hits(mesh, hx, hy)
        g_uncut = file.prepare_geometry(
            slopifc.GeometryOptions(subtract_openings=False, diagnostics="best_effort", diagnostic_capacity=2 * count)
        )
        uncut_volumes = {}
        uncut_hits = {}
        for i, row in enumerate(g_uncut.instances.entity_indices):
            eid = int(g_uncut.entities.express_ids[int(row)])
            mesh = g_uncut.instance_mesh(i)
            uncut_volumes[eid] = _mesh_volume(mesh)
            hx, hy = hole_centers[eid]
            uncut_hits[eid] = _vertical_ray_hits(mesh, hx, hy)
        return cut_volumes, uncut_volumes, hole_hits, uncut_hits, reasons


@pytest.mark.parametrize("distance", [0, 1_000, 10_000, 100_000, 500_000, 5_000_000])
def test_issue_235_large_coordinate_slabs_all_drawn(tmp_path, distance):
    cut_vols, uncut_vols, hole_hits, uncut_hits, reasons = _run_large_coord_slabs(tmp_path, distance, "Body", count=200)
    assert len(cut_vols) == 200, f"distance={distance}: only {len(cut_vols)}/200 drawn, reasons={reasons}"
    assert len(uncut_vols) == 200
    assert ("invalid_geometry", "render_precision") not in reasons
    assert min(cut_vols.values()) >= 23.95 and max(cut_vols.values()) <= 23.99
    # Subtraction must never add material or create faces across an open through-hole.
    # Distant anchored slabs (distance >= 100 km) satisfy exact monotonicity
    # (vol_after <= vol_before); 10 km stays within 5e-6 m^3; unanchored slabs
    # up to 5 km stay within binary32 quantization (< 5e-4 m^3).
    vol_tol = 0.0 if distance >= 100_000 else (5e-6 if distance >= 10_000 else 5e-4)
    open_hole_count = 0
    for eid, vol_after in cut_vols.items():
        vol_before = uncut_vols[eid]
        assert vol_after <= vol_before + vol_tol, (
            f"distance={distance} slab #{eid}: volume grew from {vol_before:.6f} to {vol_after:.6f}"
        )
        assert not any(0.01 < z < 0.29 for z in hole_hits[eid]), (
            f"distance={distance} slab #{eid}: interior material inside through-hole at z={hole_hits[eid]}"
        )
        if uncut_hits[eid] == []:
            open_hole_count += 1
            assert hole_hits[eid] == [], f"distance={distance} slab #{eid}: through-hole blocked at z={hole_hits[eid]}"
    assert open_hole_count >= 150


def test_issue_235_and_236_reference_openings_at_5000km(tmp_path):
    cut_vols, uncut_vols, hole_hits, uncut_hits, reasons = _run_large_coord_slabs(tmp_path, 5_000_000, "Reference", count=40)
    assert len(cut_vols) == 40
    assert reasons == {}
    assert min(cut_vols.values()) >= 23.96 and max(cut_vols.values()) <= 23.98
    assert cut_vols == uncut_vols
    assert hole_hits == uncut_hits


@pytest.mark.parametrize("distant", [500_000.0, 5_000_000.0])
@pytest.mark.parametrize("kind", ["tfs", "tfs_pnindex", "polygonal"])
def test_issue_235_unused_distant_point_in_face_set(tmp_path, distant, kind):
    """An unreferenced distant point at index 1 must not anchor a valid local face set away from the origin."""
    model = slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind_name, *a: Ref(tx.create_typed(kind_name, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )
        local_box = [
            [0.0, 0.0, 0.0],
            [4.0, 0.0, 0.0],
            [4.0, 2.0, 0.0],
            [0.0, 2.0, 0.0],
            [0.0, 0.0, 0.3],
            [4.0, 0.0, 0.3],
            [4.0, 2.0, 0.3],
            [0.0, 2.0, 0.3],
        ]
        # Prepend an unused distant point at 1-based index 1; real vertices start at index 2.
        points = [[distant, distant, 0.0]] + local_box
        cpl = new("IfcCartesianPointList3D", points)
        quads = [
            [4, 3, 2, 1],
            [5, 6, 7, 8],
            [1, 2, 6, 5],
            [2, 3, 7, 6],
            [3, 4, 8, 7],
            [4, 1, 5, 8],
        ]
        if kind == "tfs":
            tris = [[i + 1, j + 1, k + 1] for a, b, c, d in quads for i, j, k in ((a, b, c), (a, c, d))]
            item = new("IfcTriangulatedFaceSet", cpl, None, True, tris, None)
        elif kind == "tfs_pnindex":
            # CoordIndex 1..8 maps via PnIndex to 2..9 (skipping unused index 1).
            tris = [[i, j, k] for a, b, c, d in quads for i, j, k in ((a, b, c), (a, c, d))]
            pn = [i + 2 for i in range(8)]
            item = new("IfcTriangulatedFaceSet", cpl, None, True, tris, pn)
        else:
            faces = [new("IfcIndexedPolygonalFace", [i + 1 for i in q]) for q in quads]
            item = new("IfcPolygonalFaceSet", cpl, True, faces, None)

        slab_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Tessellation", [item])],
        )
        slab = new("IfcSlab", slopifc.generate_global_id(), None, None, None, None, place, slab_shape, None, None)

        cut_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 0.2, 0.2),
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [2.0, 1.0, -0.1]), None, None),
            new("IfcDirection", [0.0, 0.0, 1.0]),
            0.5,
        )
        op_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [cut_solid])],
        )
        opening = new(
            "IfcOpeningElement",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            None,
            place,
            op_shape,
            None,
            E("OPENING"),
        )
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, slab, opening)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [slab], Ref(boot.site))

    path = tmp_path / f"unused_distant_{kind}_{int(distant)}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=16))
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        vol = _mesh_volume(g.instance_mesh(0))
        assert math.isclose(vol, 4.0 * 2.0 * 0.3 - 0.2 * 0.2 * 0.3, abs_tol=1e-3)


@pytest.mark.parametrize("distance", [5_000_000.0, 100_000_000.0])
def test_issue_235_large_coordinate_faceted_brep_wall(tmp_path, distance):
    """A 4x0.2x3 m IfcFacetedBrep wall at 5,000 km / 100,000 km with an opening renders cleanly in strict mode."""
    model = slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )
        pts = [
            new("IfcCartesianPoint", [distance + x, distance + y, z])
            for z in (0.0, 3.0)
            for x, y in ((0.0, 0.0), (4.0, 0.0), (4.0, 0.2), (0.0, 0.2))
        ]
        quads = [
            [3, 2, 1, 0],
            [4, 5, 6, 7],
            [0, 1, 5, 4],
            [1, 2, 6, 5],
            [2, 3, 7, 6],
            [3, 0, 4, 7],
        ]
        faces = [
            new("IfcFace", [new("IfcFaceOuterBound", new("IfcPolyLoop", [pts[i] for i in q]), True)])
            for q in quads
        ]
        brep = new("IfcFacetedBrep", new("IfcClosedShell", faces))
        wall_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Brep", [brep])],
        )
        wall = new("IfcWall", slopifc.generate_global_id(), None, None, None, None, place, wall_shape, None, None)

        cut_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 0.4),
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [distance + 2.0, distance + 0.1, 1.0]), None, None),
            new("IfcDirection", [0.0, 0.0, 1.0]),
            1.0,
        )
        op_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [cut_solid])],
        )
        opening = new(
            "IfcOpeningElement",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            None,
            place,
            op_shape,
            None,
            E("OPENING"),
        )
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, wall, opening)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [wall], Ref(boot.site))

    path = tmp_path / f"brep_wall_{int(distance)}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=16))
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        vol = _mesh_volume(g.instance_mesh(0))
        assert math.isclose(vol, 2.20, abs_tol=1e-3)


@pytest.mark.parametrize("rotated_mapped", [False, True])
def test_issue_235_large_coordinate_polygonal_face_set_wall(tmp_path, rotated_mapped):
    """A 4x0.2x3 m IfcPolygonalFaceSet wall at 5,000 km with an opening renders cleanly in strict mode."""
    distance = 5_000_000.0
    model = slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        origin = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
        axis_id = new("IfcAxis2Placement3D", origin, None, None)
        if rotated_mapped:
            place = new(
                "IfcLocalPlacement",
                None,
                new(
                    "IfcAxis2Placement3D",
                    origin,
                    new("IfcDirection", [0.0, 0.0, 1.0]),
                    new("IfcDirection", [0.6, 0.8, 0.0]),
                ),
            )
        else:
            place = new("IfcLocalPlacement", None, axis_id)
        scale = 0.5 if rotated_mapped else 1.0
        pts = [
            [(distance + x) * scale, (distance + y) * scale, z * scale]
            for z in (0.0, 3.0)
            for x, y in ((0.0, 0.0), (4.0, 0.0), (4.0, 0.2), (0.0, 0.2))
        ]
        cpl = new("IfcCartesianPointList3D", pts)
        quads = [
            [4, 3, 2, 1],
            [5, 6, 7, 8],
            [1, 2, 6, 5],
            [2, 3, 7, 6],
            [3, 4, 8, 7],
            [4, 1, 5, 8],
        ]
        faces = [new("IfcIndexedPolygonalFace", q) for q in quads]
        pfs = new("IfcPolygonalFaceSet", cpl, True, faces, None)
        if rotated_mapped:
            src_rep = new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Tessellation", [pfs])
            rep_map = new("IfcRepresentationMap", axis_id, src_rep)
            op_xform = new("IfcCartesianTransformationOperator3D", None, None, origin, 2.0, None)
            mapped = new("IfcMappedItem", rep_map, op_xform)
            wall_rep = new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "MappedRepresentation", [mapped])
        else:
            wall_rep = new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Tessellation", [pfs])
        wall_shape = new("IfcProductDefinitionShape", None, None, [wall_rep])
        wall = new("IfcWall", slopifc.generate_global_id(), None, None, None, None, place, wall_shape, None, None)

        cut_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 0.4),
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [distance + 2.0, distance + 0.1, 1.0]), None, None),
            new("IfcDirection", [0.0, 0.0, 1.0]),
            1.0,
        )
        op_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [cut_solid])],
        )
        opening = new(
            "IfcOpeningElement",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            None,
            place,
            op_shape,
            None,
            E("OPENING"),
        )
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, wall, opening)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [wall], Ref(boot.site))

    path = tmp_path / f"pfs_wall_{'rot' if rotated_mapped else 'aligned'}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=16))
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        vol = _mesh_volume(g.instance_mesh(0))
        assert math.isclose(vol, 2.20, abs_tol=1e-3)


@pytest.mark.parametrize("include_recut", [True, False])
def test_issue_235_slab_875_real_2mm_through_opening(tmp_path, include_recut):
    """A real 2x2 mm through-opening on slab #875 must carve an open hole even alongside a 0.01 mm re-cut."""
    model = slopifc.create("IFC4")
    boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        place = new(
            "IfcLocalPlacement",
            None,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None),
        )
        slab_pts = [
            [5000000.0, 5001540.0, 0.0],
            [5000008.00001, 5001545.99999, 0.0],
            [5000003.20001, 5001552.4, 0.0],
            [4999995.20001, 5001546.40001, 0.0],
            [5000000.70636, 5001542.45405, 0.0],
            [5000000.88088, 5001542.81397, 1e-5],
            [5000000.65593, 5001542.92304, 1e-5],
            [5000000.48139, 5001542.56314, -1e-5],
            [5000000.0, 5001540.0, 0.3],
            [5000008.00001, 5001545.99999, 0.3],
            [5000003.20001, 5001552.4, 0.3],
            [4999995.20001, 5001546.40001, 0.3],
            [5000000.70635, 5001542.45405, 0.30001],
            [5000000.88088, 5001542.81398, 0.30001],
            [5000000.65592, 5001542.92304, 0.30001],
            [5000000.48139, 5001542.56313, 0.3],
        ]
        slab_item = new("IfcTriangulatedFaceSet", new("IfcCartesianPointList3D", slab_pts), None, True, _closed_faces("slab"), None)
        slab_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Tessellation", [slab_item])],
        )
        slab = new("IfcSlab", slopifc.generate_global_id(), None, None, None, None, place, slab_shape, None, None)

        if include_recut:
            recut_pts = [
                [5000000.70635, 5001542.45405, -0.1],
                [5000000.88088, 5001542.81397, -0.1],
                [5000000.65593, 5001542.92305, -0.1],
                [5000000.48140, 5001542.56313, -0.1],
                [5000000.70635, 5001542.45405, 0.4],
                [5000000.88088, 5001542.81397, 0.4],
                [5000000.65593, 5001542.92305, 0.4],
                [5000000.48140, 5001542.56313, 0.4],
            ]
            recut_item = new("IfcTriangulatedFaceSet", new("IfcCartesianPointList3D", recut_pts), None, True, _closed_faces("box"), None)
            recut_shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "Tessellation", [recut_item])],
            )
            recut_op = new("IfcOpeningElement", slopifc.generate_global_id(), None, None, None, None, place, recut_shape, None, E("OPENING"))
            new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, slab, recut_op)

        pin_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 0.002, 0.002),
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", [5000001.6, 5001546.2, -0.1]), None, None),
            new("IfcDirection", [0.0, 0.0, 1.0]),
            0.5,
        )
        pin_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [pin_solid])],
        )
        pin_op = new("IfcOpeningElement", slopifc.generate_global_id(), None, None, None, None, place, pin_shape, None, E("OPENING"))
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, slab, pin_op)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [slab], Ref(boot.storey))

    path = tmp_path / f"multi875_{include_recut}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=16))
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        mesh = g.instance_mesh(0)
        assert len(mesh.triangles) >= 48
        assert _vertical_ray_hits(mesh, 5000001.6, 5001546.2) == []
        orig_hx = (5000000.70635 + 5000000.88088 + 5000000.65593 + 5000000.48140) / 4.0
        orig_hy = (5001542.45405 + 5001542.81397 + 5001542.92305 + 5001542.56313) / 4.0
        assert _vertical_ray_hits(mesh, orig_hx, orig_hy) == []


def test_issue_188_swept_disk_solid_openings_and_disjoint_reporting(tmp_path):
    model = slopifc.create("IFC4")
    at = model.bootstrap("Rods", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        root = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        up = new("IfcDirection", [0.0, 0.0, 1.0])
        spot = lambda *c: new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(*c), None, None))
        shape = lambda item, kind: new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(at.body_context), "Body", kind, [item])],
        )

        def rod(bent):
            line = [(0, 0, 0), (1, 0, 0), (2, 0, 0.3)] if bent else [(0, 0, 0), (2, 0, 0)]
            return new("IfcSweptDiskSolid", new("IfcPolyline", [point(*p) for p in line]), 0.01, None, None, None)

        def polygonal_rod():
            line = [(0, 0, 0), (1, 0, 0), (2, 0, 0.3)]
            return new(
                "IfcSweptDiskSolidPolygonal",
                new("IfcPolyline", [point(*p) for p in line]),
                0.01,
                None,
                None,
                None,
                0.05,
            )

        def bar():
            return new(
                "IfcExtrudedAreaSolid",
                new("IfcCircleProfileDef", E("AREA"), None, None, 0.01),
                new("IfcAxis2Placement3D", point(0, 0, 0), new("IfcDirection", [1.0, 0.0, 0.0]), up),
                up,
                2.0,
            )

        parts = []
        cases = (
            ("bent rod", rod(True), "AdvancedSweptSolid"),
            ("polygonal bent rod", polygonal_rod(), "AdvancedSweptSolid"),
            ("straight rod", rod(False), "AdvancedSweptSolid"),
            ("extruded bar", bar(), "SweptSolid"),
        )
        for y, (name, item, kind) in enumerate(cases):
            for far in (True, False):
                place = spot(0, y, 0 if far else 3)
                part = root(
                    "IfcMember",
                    f"{name}, opening {'2 m away' if far else 'across it'}",
                    None,
                    None,
                    place,
                    shape(item, kind),
                    None,
                    None,
                )
                parts.append(part)
                box = new(
                    "IfcExtrudedAreaSolid",
                    new("IfcRectangleProfileDef", E("AREA"), None, None, 0.2, 0.2),
                    new("IfcAxis2Placement3D", point(4 if far else 0.5, 0, -0.1), None, None),
                    up,
                    0.2,
                )
                root(
                    "IfcRelVoidsElement",
                    None,
                    None,
                    part,
                    root("IfcOpeningElement", None, None, None, place, shape(box, "SweptSolid"), None, E("OPENING")),
                )
        root("IfcRelContainedInSpatialStructure", None, None, parts, Ref(at.storey))

    path = tmp_path / "rods.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99))
        said = {int(r["product_id"]): r["detail"] for r in g.report["records"]}
        results = {}
        for i, row in enumerate(g.instances.entity_indices):
            m = g.instance_mesh(i)
            eid = int(g.entities.express_ids[int(row)])
            results[file.by_id(eid).Name] = (_mesh_volume(m) * 1e6, said.get(eid))

    assert len(results) == 8
    # Intersecting openings cut all 4 kinds with zero diagnostics.
    assert 550.0 < results["straight rod, opening across it"][0] < 560.0
    assert results["straight rod, opening across it"][1] is None
    assert 560.0 < results["bent rod, opening across it"][0] < 575.0
    assert results["bent rod, opening across it"][1] is None
    assert 555.0 < results["polygonal bent rod, opening across it"][0] < 575.0
    assert results["polygonal bent rod, opening across it"][1] is None
    assert 550.0 < results["extruded bar, opening across it"][0] < 560.0
    assert results["extruded bar, opening across it"][1] is None

    # Disjoint openings leave the rod uncut and report opening_no_intersection (never unsupported_opening).
    for prefix in ("straight rod", "bent rod", "polygonal bent rod", "extruded bar"):
        vol_cm3, detail = results[f"{prefix}, opening 2 m away"]
        assert vol_cm3 > 610.0
        assert detail == "opening_no_intersection", f"{prefix}: expected opening_no_intersection, got {detail}"


def test_issue_188_wall_with_formwork_cones_and_non_touching_bent_rebar_hooks(tmp_path):
    """Concrete wall with formwork tie cone openings and aggregated bent rebar hooks nowhere near the cones."""
    model = slopifc.create("IFC4")
    at = model.bootstrap("WallRebar", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        root = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        up = new("IfcDirection", [0.0, 0.0, 1.0])
        spot = lambda *c: new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(*c), None, None))
        shape = lambda item, kind: new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(at.body_context), "Body", kind, [item])],
        )

        wall_place = spot(0, 0, 0)
        wall_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 6.0, 0.3),
            new("IfcAxis2Placement3D", point(3.0, 0.15, 0.0), None, None),
            up,
            3.0,
        )
        wall = root("IfcWall", "Concrete wall", None, None, wall_place, shape(wall_solid, "SweptSolid"), None, None)

        # 8 formwork tie cone openings along z = 0.5 and z = 1.5
        for idx, (cx, cz) in enumerate([(1.0, 0.5), (2.0, 0.5), (4.0, 0.5), (5.0, 0.5), (1.0, 1.5), (2.0, 1.5), (4.0, 1.5), (5.0, 1.5)]):
            cone = new(
                "IfcRightCircularCone",
                new("IfcAxis2Placement3D", point(cx, -0.05, cz), new("IfcDirection", [0.0, 1.0, 0.0]), up),
                0.4,
                0.03,
            )
            op = root("IfcOpeningElement", f"Tie cone {idx}", None, None, wall_place, shape(cone, "CSG"), None, E("OPENING"))
            root("IfcRelVoidsElement", None, None, wall, op)

        # 8 bent spacer hooks as IfcSweptDiskSolid near z = 2.5 (nowhere near any cone)
        hooks = []
        for idx in range(8):
            hx = 0.5 + 0.7 * idx
            hook_line = [(hx, 0.08, 2.4), (hx, 0.22, 2.4), (hx + 0.1, 0.22, 2.6)]
            hook_solid = new(
                "IfcSweptDiskSolid",
                new("IfcPolyline", [point(*p) for p in hook_line]),
                0.006,
                None,
                None,
                None,
            )
            hook = root(
                "IfcReinforcingBar",
                f"Spacer hook {idx}",
                None,
                None,
                wall_place,
                shape(hook_solid, "AdvancedSweptSolid"),
                None,
                None,
                None,
                None,
                None,
                None,
                None,
            )
            hooks.append(hook)

        root("IfcRelAggregates", None, None, wall, hooks)
        root("IfcRelContainedInSpatialStructure", None, None, [wall], Ref(at.storey))

    path = tmp_path / "wall_hooks.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99))
        opening_fallbacks = [r for r in g.report["records"] if r["reason"] == "opening_fallback"]
        assert opening_fallbacks == [], f"Unexpected opening_fallback records: {opening_fallbacks}"
        assert len(g.instances.entity_indices) == 9  # 1 wall + 8 bent hooks
        # Strict mode must also succeed with zero diagnostics.
        g_strict = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        assert len(g_strict.instances.entity_indices) == 9


@pytest.mark.parametrize("inherited", [False, True])
@pytest.mark.parametrize("bent", [False, True])
def test_issue_188_curved_opening_bounds_not_falsely_disjoint(tmp_path, inherited, bent):
    """An open sheet at z=0.00995 intersecting an R=0.01 swept-disk opening must report unsupported_opening."""
    model = slopifc.create("IFC4")
    at = model.bootstrap("CurvedProbe", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        root = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None))
        shape = lambda item, kind: new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(at.body_context), "Body", kind, [item])],
        )
        # Open triangular sheet at z = 0.00995 m spanning x in [0.2, 0.8], y in [-0.2, 0.2]
        sheet_pts = new(
            "IfcCartesianPointList3D",
            [[0.2, -0.2, 0.00995], [0.8, 0.0, 0.00995], [0.2, 0.2, 0.00995]],
        )
        sheet_item = new("IfcTriangulatedFaceSet", sheet_pts, None, False, [[1, 2, 3]], None)
        sheet = root("IfcPlate", "Open sheet", None, None, place, shape(sheet_item, "Tessellation"), None, None)

        line = [(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (2.0, 0.0, 0.3)] if bent else [(0.0, 0.0, 0.0), (2.0, 0.0, 0.0)]
        rod_item = new("IfcSweptDiskSolid", new("IfcPolyline", [point(*p) for p in line]), 0.01, None, None, None)
        opening = root("IfcOpeningElement", "Rod opening", None, None, place, shape(rod_item, "AdvancedSweptSolid"), None, E("OPENING"))

        if inherited:
            parent = root("IfcElementAssembly", "Assembly", None, None, place, None, None, None, None)
            root("IfcRelAggregates", None, None, parent, [sheet])
            root("IfcRelVoidsElement", None, None, parent, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [parent], Ref(at.storey))
        else:
            root("IfcRelVoidsElement", None, None, sheet, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [sheet], Ref(at.storey))

    path = tmp_path / f"curved_probe_{'inh' if inherited else 'dir'}_{'bent' if bent else 'str'}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            slopifc.GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=16,
                curve_quality=slopifc.CurveQuality(0.0005, 0.35, 4096),
            )
        )
        assert len(g.instances.entity_indices) == 1
        details = [(r["reason"], r["detail"]) for r in g.report["records"]]
        assert ("opening_fallback", "unsupported_opening") in details, f"got {details}"
        assert all(d != "opening_no_intersection" for _, d in details)


@pytest.mark.parametrize("inherited", [False, True])
@pytest.mark.parametrize("far", [True, False])
def test_issue_188_opening_curve_limit_preserves_renderable_host(tmp_path, inherited, far):
    """CurveQuality limits hit while probing a distant opening must preserve the host and classify disjointness cleanly."""
    model = slopifc.create("IFC4")
    at = model.bootstrap("LimitProbe", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        root = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None))
        shape = lambda item, kind: new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(at.body_context), "Body", kind, [item])],
        )
        sheet_pts = new("IfcCartesianPointList3D", [[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]])
        sheet_item = new("IfcTriangulatedFaceSet", sheet_pts, None, False, [[1, 2, 3]], None)
        sheet = root("IfcPlate", "Open sheet", None, None, place, shape(sheet_item, "Tessellation"), None, None)

        x0 = 50.0 if far else 0.0
        rod_item = new(
            "IfcSweptDiskSolid",
            new("IfcPolyline", [point(x0, 0.0, 0.0), point(x0 + 2.0, 0.0, 0.0)]),
            0.05,
            None,
            None,
            None,
        )
        opening = root("IfcOpeningElement", "Rod opening", None, None, place, shape(rod_item, "AdvancedSweptSolid"), None, E("OPENING"))

        if inherited:
            parent = root("IfcElementAssembly", "Assembly", None, None, place, None, None, None, None)
            root("IfcRelAggregates", None, None, parent, [sheet])
            root("IfcRelVoidsElement", None, None, parent, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [parent], Ref(at.storey))
        else:
            root("IfcRelVoidsElement", None, None, sheet, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [sheet], Ref(at.storey))

    path = tmp_path / f"curve_limit_{'inh' if inherited else 'dir'}_{'far' if far else 'hit'}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        mode = "strict" if (far and inherited) else "best_effort"
        g = file.prepare_geometry(
            slopifc.GeometryOptions(
                diagnostics=mode,
                diagnostic_capacity=16,
                curve_quality=slopifc.CurveQuality(0.0005, 0.35, 8),
            )
        )
        assert len(g.instances.entity_indices) == 1
        details = [(r["reason"], r["detail"]) for r in g.report["records"] if r["reason"] != "absent_representation"]
        assert all(reason != "resource_limit" for reason, _ in details)
        if far and inherited:
            assert details == []
        elif far:
            assert details == [("opening_fallback", "opening_no_intersection")]
        else:
            assert ("opening_fallback", "unsupported_opening") in details


@pytest.mark.parametrize("inherited", [False, True])
def test_issue_188_closed_host_distant_opening_under_low_max_segments(tmp_path, inherited):
    """A closed host with a distant 50 m swept-disk opening under max_segments=8 must stay drawn without resource_limit."""
    model = slopifc.create("IFC4")
    at = model.bootstrap("ClosedLimitProbe", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        root = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        up = new("IfcDirection", [0.0, 0.0, 1.0])
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None))
        shape = lambda item, kind: new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", Ref(at.body_context), "Body", kind, [item])],
        )
        plate_solid = new(
            "IfcExtrudedAreaSolid",
            new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 1.0),
            new("IfcAxis2Placement3D", point(0.5, 0.5, 0.0), None, None),
            up,
            0.1,
        )
        plate = root("IfcPlate", "Closed plate", None, None, place, shape(plate_solid, "SweptSolid"), None, None)

        rod_item = new(
            "IfcSweptDiskSolid",
            new("IfcPolyline", [point(50.0, 0.0, 0.0), point(52.0, 0.0, 0.0)]),
            0.05,
            None,
            None,
            None,
        )
        opening = root("IfcOpeningElement", "Far rod opening", None, None, place, shape(rod_item, "AdvancedSweptSolid"), None, E("OPENING"))

        if inherited:
            parent = root("IfcElementAssembly", "Assembly", None, None, place, None, None, None, None)
            root("IfcRelAggregates", None, None, parent, [plate])
            root("IfcRelVoidsElement", None, None, parent, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [parent], Ref(at.storey))
        else:
            root("IfcRelVoidsElement", None, None, plate, opening)
            root("IfcRelContainedInSpatialStructure", None, None, [plate], Ref(at.storey))

    path = tmp_path / f"closed_curve_limit_{'inh' if inherited else 'dir'}.ifc"
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        mode = "strict" if inherited else "best_effort"
        g = file.prepare_geometry(
            slopifc.GeometryOptions(
                diagnostics=mode,
                diagnostic_capacity=16,
                curve_quality=slopifc.CurveQuality(0.0005, 0.35, 8),
            )
        )
        assert len(g.instances.entity_indices) == 1
        assert math.isclose(_mesh_volume(g.instance_mesh(0)), 0.1, abs_tol=1e-4)
        details = [(r["reason"], r["detail"]) for r in g.report["records"] if r["reason"] != "absent_representation"]
        assert all(reason != "resource_limit" for reason, _ in details)
        if inherited:
            assert details == []
        else:
            assert details == [("opening_fallback", "opening_no_intersection")]


def test_issue_235_thin_plate_small_hole_and_complete_removal(tmp_path):
    """classifyRemoval must never misclassify a thin-plate through-opening or complete removal as a film."""
    def _build_and_run(precision: float, cut_size: float, tag: str):
        step = f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#2=IFCUNITASSIGNMENT((#1));
#3=IFCCARTESIANPOINT((0.,0.,0.));
#4=IFCAXIS2PLACEMENT3D(#3,$,$);
#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision:.9f},#4,$);
#6=IFCPROJECT('P',$,'ThinPlate',$,$,$,$,(#5),#2);
#7=IFCLOCALPLACEMENT($,#4);
#8=IFCCARTESIANPOINTLIST3D(((500.,500.,0.),(501.,500.,0.),(501.,501.,0.),(500.,501.,0.),(500.,500.,0.0005),(501.,500.,0.0005),(501.,501.,0.0005),(500.,501.,0.0005)));
#9=IFCTRIANGULATEDFACESET(#8,$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$);
#10=IFCSHAPEREPRESENTATION(#5,'Body','Tessellation',(#9));
#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));
#12=IFCPLATE('000000000000000000235M',$,'Thin plate',$,$,#7,#11,$,$);
#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{cut_size:.8f},{cut_size:.8f});
#21=IFCCARTESIANPOINT((500.5,500.5,-0.1));
#22=IFCAXIS2PLACEMENT3D(#21,$,$);
#23=IFCDIRECTION((0.,0.,1.));
#24=IFCEXTRUDEDAREASOLID(#20,#22,#23,0.2);
#25=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#24));
#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));
#27=IFCOPENINGELEMENT('000000000000000000235N',$,'Opening',$,$,#7,#26,$,.OPENING.);
#28=IFCRELVOIDSELEMENT('000000000000000000235O',$,$,$,#12,#27);
ENDSEC;
END-ISO-10303-21;
"""
        path = tmp_path / f"thin_plate_{tag}.ifc"
        path.write_text(step, encoding="utf-8")
        with slopifc.open(path) as file:
            g = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=16))
            assert g.report["records"] == []
            if len(g.instances.entity_indices) == 0:
                return 0, None
            return len(g.instances.entity_indices), g.instance_mesh(0)

    # 0.5 mm square through-opening in a 0.5 mm plate (0.1 mm precision) -> 32 tris, open vertical ray.
    n_hole, mesh_hole = _build_and_run(0.0001, 0.0005, "hole")
    assert n_hole == 1 and mesh_hole is not None
    assert len(mesh_hole.triangles) == 32
    assert _vertical_ray_hits(mesh_hole, 500.5, 500.5) == []

    # 3.0 m opening completely removing the 0.5 mm plate (0.25 mm precision) -> empty (0 instances).
    n_empty, _ = _build_and_run(0.00025, 3.0, "complete")
    assert n_empty == 0
