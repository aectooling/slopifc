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
        volumes = [_mesh_volume(g.instance_mesh(i)) for i in range(len(g.instances.entity_indices))]
        return volumes, reasons


@pytest.mark.parametrize("distance", [0, 1_000, 10_000, 100_000, 500_000, 5_000_000])
def test_issue_235_large_coordinate_slabs_all_drawn(tmp_path, distance):
    volumes, reasons = _run_large_coord_slabs(tmp_path, distance, "Body", count=200)
    assert len(volumes) == 200, f"distance={distance}: only {len(volumes)}/200 drawn, reasons={reasons}"
    assert ("invalid_geometry", "render_precision") not in reasons
    assert min(volumes) >= 23.95 and max(volumes) <= 23.99


def test_issue_235_and_236_reference_openings_at_5000km(tmp_path):
    volumes, reasons = _run_large_coord_slabs(tmp_path, 5_000_000, "Reference", count=40)
    assert len(volumes) == 40
    assert reasons == {}
    assert min(volumes) >= 23.96 and max(volumes) <= 23.98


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
