"""Regression tests for curved advanced B-reps (#337, #338, #363)."""

from __future__ import annotations

import math
import re
from pathlib import Path

import numpy as np
import pytest

import slopifc
from slopifc import CurveQuality, DERIVED, Enumeration as E, GeometryOptions, Ref


def _mesh_volume(mesh) -> float:
    verts = mesh.vertices.astype(float)
    tris = mesh.triangles
    shifted = verts - verts[0]
    return float(np.linalg.det(shifted[tris]).sum() / 6.0)


def _assert_watertight_manifold(mesh) -> None:
    """Every directed edge (a, b) appears once and has an exact opposite (b, a)."""
    tris = mesh.triangles
    assert len(tris) >= 4
    directed = set()
    for a, b, c in tris:
        a, b, c = int(a), int(b), int(c)
        assert a != b and b != c and c != a
        for u, v in ((a, b), (b, c), (c, a)):
            assert (u, v) not in directed, f"duplicate directed edge ({u}, {v})"
            directed.add((u, v))
    for u, v in directed:
        assert (v, u) in directed, f"unpaired boundary edge ({u}, {v})"


def _flight_with_one_crossed_step(source: str) -> str:
    # The issue supplies one item. Give 31 neighbours a positive 10 mm
    # end thickness, reversing the end lines and plane sense accordingly.
    first, last = source.index("#8="), source.index("#174=")
    neighbour = (
        source[first:last]
        .replace("2.870268677", "2.85875")
        .replace("(0.,0.,-1.)", "(0.,0.,1.)")
        .replace("((#161),#85,.T.)", "((#161),#85,.F.)")
    )
    items = []
    refs = []
    for i in range(1, 32):
        item = re.sub(r"#(\d+)", lambda m: f"#{int(m[1]) + 1000 * i}", neighbour)
        # Distinct elevations let us verify each item independently.
        items.append(re.sub(
            r"IFCCARTESIANPOINT\(\(([^,]+),([^,]+),([^)]+)\)\)",
            lambda m: f"IFCCARTESIANPOINT(({m[1]},{m[2]},{float(m[3]) + 0.4 * i:.9f}))",
            item,
        ))
        refs.append(f"#{173 + 1000 * i}")
    refs.insert(15, "#173")
    return source[:last] + "".join(items) + source[last:].replace("(#173)", f"({','.join(refs)})")


@pytest.mark.parametrize("count", [1, 32])
def test_crossed_cubic_step_keeps_whole_flight_363(tmp_path, count):
    source = (Path(__file__).resolve().parents[3] / "src/slopifc/testing/advanced_step.ifc.txt").read_text()
    path = tmp_path / "step.ifc"
    path.write_text(source if count == 1 else _flight_with_one_crossed_step(source))
    with slopifc.open(path) as model:
        geometry = model.prepare_geometry(GeometryOptions(
            diagnostics="best_effort", diagnostic_capacity=10, coordinate_to_origin=False,
        ))
        assert len(geometry.instances) == count
        assert geometry.products.emitted == 1
        assert [(r["item_id"], r["sub_id"], r["reason"], r["detail"]) for r in geometry.report["records"]] == [
            ("173", "84", "resource_limit", "resource_limit")
        ]
        steps = set()
        for row in range(count):
            mesh = geometry.instance_mesh(row, world_coordinates=True)
            _assert_watertight_manifold(mesh)
            verts = mesh.vertices.astype(float)
            assert np.isfinite(verts).all()
            a, b, c = verts[mesh.triangles].transpose(1, 0, 2)
            assert np.all(np.linalg.norm(np.cross(b - a, c - a), axis=1) > 0)
            i = round((verts[:, 2].min() - 2.618481323) / 0.4)
            steps.add(i)
            assert verts[:, 2].min() == pytest.approx(2.618481323 + 0.4 * i, abs=2e-6)
            assert verts[:, 2].max() == pytest.approx(2.86875 + 0.4 * i, abs=2e-6)
            # Integrated thickness over each curved footprint, in cubic metres.
            assert _mesh_volume(mesh) == pytest.approx(0.34931853 if i == 0 else 0.35631163, rel=1e-3)
        assert steps == set(range(count))
        if count == 1:
            with pytest.raises(slopifc.GeometryError) as failed:
                model.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=10))
            assert failed.value.report["records"][0]["reason"] == "resource_limit"


def test_crossed_cubic_step_rejects_large_reversal_363(tmp_path):
    source = (Path(__file__).resolve().parents[3] / "src/slopifc/testing/advanced_step.ifc.txt").read_text()
    path = tmp_path / "overshoot.ifc"
    path.write_text(source.replace("2.870268677", "2.88875"))
    with slopifc.open(path) as model:
        geometry = model.prepare_geometry(GeometryOptions(
            diagnostics="best_effort", diagnostic_capacity=10, curve_quality=CurveQuality(0.03),
        ))
        assert len(geometry.instances) == 0
        assert geometry.report["records"][0]["reason"] == "invalid_geometry"


def test_hyperboloid_wedges_near_neck_337(tmp_path):
    """Exact #337 reproducer: all 8 distances + exact neck straight ruling d=0.900
    draw watertight with exact volume and zero diagnostics in strict mode, while
    genuinely off-surface edges are still rejected."""
    A, S, FAR = 0.9, 0.6, 6.0
    free, ends, unit = E("UNSPECIFIED"), [3, 3], [0.0, 1.0]

    def height(x: float, y: float) -> float:
        return -S * math.sqrt(x * x + y * y - A * A)

    def bow(at, low: float, high: float):
        m, w = (low + high) / 2.0, math.cosh((high - low) / 2.0)
        return (
            [
                at(math.cosh(low), math.sinh(low)),
                at(math.cosh(m) / w, math.sinh(m) / w),
                at(math.cosh(high), math.sinh(high)),
            ],
            [1.0, w, 1.0],
        )

    def cut(p, q):
        long = math.dist(p, q)
        ux, uy = (q[0] - p[0]) / long, (q[1] - p[1]) / long
        t = p[0] * ux + p[1] * uy
        fx, fy = p[0] - ux * t, p[1] - uy * t
        rest = fx * fx + fy * fy - A * A
        h = math.sqrt(abs(rest))
        if rest > 0:
            return bow(
                lambda c, s: (fx + ux * h * s, fy + uy * h * s, -S * h * c),
                math.asinh(t / h),
                math.asinh((t + long) / h),
            )
        k = 1 if t > 0 else -1
        return bow(
            lambda c, s: (fx + k * ux * h * c, fy + k * uy * h * c, -k * S * h * s),
            k * math.acosh(abs(t) / h),
            k * math.acosh(abs(t + long) / h),
        )

    def expected_volume(plan, n: int = 400) -> float:
        (x0, y0), (x1, y1), (x2, y2) = plan
        i, j = (k.ravel() for k in np.meshgrid(range(n), range(n)))
        u, v = (
            np.r_[(k + 1 / 3)[i + j < n], (k + 2 / 3)[i + j < n - 1]] / n
            for k in (i, j)
        )
        x = x0 + u * (x1 - x0) + v * (x2 - x0)
        y = y0 + u * (y1 - y0) + v * (y2 - y0)
        return (
            abs((x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0))
            / 2.0
            * float(np.mean(1.0 + S * np.sqrt(x * x + y * y - A * A)))
        )

    model = slopifc.create("IFC4")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))
    point = lambda *c: new("IfcCartesianPoint", [round(float(v), 9) for v in c])
    way = lambda *c: new("IfcDirection", [float(v) for v in c])

    def wedge(plan, straight_edge0: bool = False, perturb_edge0_z: float = 0.0):
        turn = lambda v: (*v[1:], v[0])
        curve = lambda ps, w: new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [point(*p) for p in ps],
            free,
            False,
            False,
            ends,
            unit,
            free,
            w,
        )
        line = lambda a, b, p, q: new(
            "IfcEdgeCurve", a, b, new("IfcPolyline", [point(*p), point(*q)]), True
        )
        face = lambda on, *edges: new(
            "IfcAdvancedFace",
            [
                new(
                    "IfcFaceOuterBound",
                    new(
                        "IfcEdgeLoop",
                        [
                            new("IfcOrientedEdge", DERIVED, DERIVED, e, k)
                            for e, k in edges
                        ],
                    ),
                    True,
                )
            ],
            on,
            True,
        )
        plane = lambda p, n, x: new(
            "IfcPlane", new("IfcAxis2Placement3D", point(*p), way(*n), way(*x))
        )
        low = [(x, y, height(x, y)) for x, y in plan]
        high = [(x, y, 1.0) for x, y in plan]
        v, w = (
            [new("IfcVertexPoint", point(*p)) for p in ring] for ring in (low, high)
        )
        under = []
        for idx, (a, b, p, q) in enumerate(zip(v, turn(v), plan, turn(plan))):
            if idx == 0 and straight_edge0:
                under.append(line(a, b, low[0], low[1]))
            else:
                pts, weights = cut(p, q)
                if idx == 0 and perturb_edge0_z != 0.0:
                    pts = [
                        pts[0],
                        (pts[1][0], pts[1][1], pts[1][2] + perturb_edge0_z),
                        pts[2],
                    ]
                under.append(new("IfcEdgeCurve", a, b, curve(pts, weights), True))
        over = [line(a, b, p, q) for a, b, p, q in zip(w, turn(w), high, turn(high))]
        up = [line(a, b, p, q) for a, b, p, q in zip(v, w, low, high)]
        angles = [math.atan2(y, x) for x, y in plan]
        a0, b0 = min(angles) - 0.02, max(angles) + 0.02
        c0, m0 = math.cos((b0 - a0) / 2.0), (a0 + b0) / 2.0
        outwards, weights = bow(
            lambda c, s: (A * c, -S * A * s), 0.0, math.acosh(FAR / A)
        )
        net = [
            [point(x * r, y * r, z) for r, z in outwards]
            for x, y in (
                (math.cos(a0), math.sin(a0)),
                (math.cos(m0) / c0, math.sin(m0) / c0),
                (math.cos(b0), math.sin(b0)),
            )
        ]
        patch = new(
            "IfcRationalBSplineSurfaceWithKnots",
            2,
            2,
            net,
            free,
            False,
            False,
            False,
            ends,
            ends,
            unit,
            unit,
            free,
            [[k * wt for wt in weights] for k in (1.0, c0, 1.0)],
        )
        sides = [
            face(
                plane(
                    p,
                    (q[1] - p[1], p[0] - q[0], 0.0),
                    (q[0] - p[0], q[1] - p[1], 0.0),
                ),
                (e, True),
                (u1, True),
                (o, False),
                (u0, False),
            )
            for p, q, e, o, u0, u1 in zip(
                low, turn(low), under, over, up, turn(up)
            )
        ]
        return new(
            "IfcAdvancedBrep",
            new(
                "IfcClosedShell",
                [
                    face(patch, *((e, False) for e in under[::-1])),
                    face(
                        plane((0.0, 0.0, 1.0), (0.0, 0.0, 1.0), (1.0, 0.0, 0.0)),
                        *((e, True) for e in over),
                    ),
                    *sides,
                ],
            ),
        )

    distances = (0.5, 0.7, 0.8, 0.9 - 1e-3, 0.9, 0.93, 1.0, 1.1, 1.2)
    plans = {d: ((1.2, d), (4.5, d), (4.5, d + 1.5)) for d in distances}
    for k, (d, plan) in enumerate(plans.items()):
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    body,
                    "Body",
                    "AdvancedBrep",
                    [wedge(plan, straight_edge0=(d == 0.9))],
                )
            ],
        )
        new(
            "IfcMember",
            slopifc.generate_global_id(bytes([k + 1] * 16)),
            None,
            f"{d:.3f}",
            None,
            None,
            new(
                "IfcLocalPlacement",
                None,
                new("IfcAxis2Placement3D", point(0.0, 3.0 * k, 0.0), None, None),
            ),
            shape,
            None,
            None,
        )
    tx.publish()
    valid_path = tmp_path / "near-the-neck.ifc"
    model.save(str(valid_path))
    model.close()

    with slopifc.open(str(valid_path)) as m_valid:
        g = m_valid.prepare_geometry(
            GeometryOptions(
                diagnostics="strict",
                diagnostic_capacity=99,
                curve_quality=CurveQuality(0.0005, 0.25, 4096),
            )
        )
        assert g.report["records"] == []
        row = {
            int(g.entities.express_ids[int(e)]): i
            for i, e in enumerate(g.instances.entity_indices)
        }
        for k_idx, member in enumerate(m_valid.by_type("IfcMember")):
            assert member.id in row, f"member {member.Name} not drawn"
            mesh = g.instance_mesh(row[member.id], world_coordinates=True)
            _assert_watertight_manifold(mesh)
            vol = _mesh_volume(mesh)
            d = float(member.Name)
            exp = expected_volume(plans[d])
            assert abs(vol - exp) / exp < 1e-3, (
                f"d={d}: got {vol:.4f}, expected {exp:.4f}"
            )
            # Verify bottom hyperboloid surface accuracy (< 0.6 mm at 0.5 mm chord_error),
            # especially at exact neck ruling d=0.900.
            v = mesh.vertices.astype(float).copy()
            v[:, 1] -= 3.0 * k_idx
            t = mesh.triangles
            v0, v1, v2 = v[t[:, 0]], v[t[:, 1]], v[t[:, 2]]
            bot = (v0[:, 2] < 0.999) & (v1[:, 2] < 0.999) & (v2[:, 2] < 0.999)
            pts = np.vstack([(v0[bot] + v1[bot] + v2[bot]) / 3.0, 0.5 * (v0[bot] + v1[bot]), 0.5 * (v1[bot] + v2[bot]), 0.5 * (v2[bot] + v0[bot])])
            r2 = pts[:, 0] ** 2 + pts[:, 1] ** 2 - A * A
            z_ex = -S * np.sqrt(np.maximum(r2, 0.0))
            gn = np.sqrt(1.0 + (S * S) * (pts[:, 0] ** 2 + pts[:, 1] ** 2) / np.maximum(r2, 1e-12))
            assert float(np.max(np.abs(pts[:, 2] - z_ex) / gn)) < 0.0006

    # Negative controls: perturbed off-surface edge near the neck AND straight
    # chord replacing the curved d=0.5 lower edge (~37 mm off hyperboloid) must fail closed.
    for tag, bad_brep_kwargs in (
        ("perturbed", {"plan": plans[0.9 - 1e-3], "perturb_edge0_z": 0.05}),
        ("straight_chord_d05", {"plan": plans[0.5], "straight_edge0": True}),
    ):
        bad_model = slopifc.create("IFC4")
        bad_body = Ref(bad_model.bootstrap("bad").created_ids.bootstrap.body_context)
        tx = bad_model.transaction().begin()
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda *c: new("IfcCartesianPoint", [round(float(v), 9) for v in c])
        way = lambda *c: new("IfcDirection", [float(v) for v in c])
        bad_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    bad_body,
                    "Body",
                    "AdvancedBrep",
                    [wedge(**bad_brep_kwargs)],
                )
            ],
        )
        new(
            "IfcMember",
            slopifc.generate_global_id(bytes([99] * 16)),
            None,
            tag,
            None,
            None,
            new(
                "IfcLocalPlacement",
                None,
                new("IfcAxis2Placement3D", point(0.0, 0.0, 0.0), None, None),
            ),
            bad_shape,
            None,
            None,
        )
        tx.publish()
        bad_path = tmp_path / f"near-the-neck-{tag}.ifc"
        bad_model.save(str(bad_path))
        bad_model.close()

        with slopifc.open(str(bad_path)) as m_bad:
            g_bad = m_bad.prepare_geometry(
                GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99)
            )
            bad_member_id = m_bad.by_type("IfcMember")[0].id
            reasons = [
                (r["reason"], r["detail"])
                for r in g_bad.report["records"]
                if int(r["product_id"]) == int(bad_member_id)
            ]
            assert ("invalid_geometry", "invalid_attribute") in reasons, tag


def test_revolved_bspline_advanced_brep_338(tmp_path):
    """Exact #338 reproducer (polyline, degree-1 B-spline, degree-2 rational
    hyperbola) plus partial sector, pole-touching dome, SameSense=.F., tilted
    axis, CurveQuality sensitivity, and strict-mode watertightness."""
    model = slopifc.create("IFC4")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))
    point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
    axes = lambda at, z, x: new(
        "IfcAxis2Placement3D",
        point(*at),
        *(new("IfcDirection", [float(v) for v in d]) for d in (z, x)),
    )
    R, r, H = 0.4, 0.2, 0.6
    Y, X, Z, free = (0, 1, 0), (1, 0, 0), (0, 0, 1), E("UNSPECIFIED")
    line = ((R, 0.0), (r, H)), None
    bow = ((R, 0.0), (r, H / 2.0), (R, H)), (1.0, 2.0, 1.0)

    def curve(points, weights, solid: bool):
        made = [point(*p, *([0.0] if solid else [])) for p in points]
        n = len(points)
        rest = (n - 1, made, free, False, False, [n, n], [0.0, 1.0], free)
        return (
            new("IfcRationalBSplineCurveWithKnots", *rest, list(weights))
            if weights
            else new("IfcBSplineCurveWithKnots", *rest)
        )

    def face(on, same_sense: bool, *edges):
        return new(
            "IfcAdvancedFace",
            [
                new(
                    "IfcFaceOuterBound",
                    new(
                        "IfcEdgeLoop",
                        [
                            new("IfcOrientedEdge", DERIVED, DERIVED, e, k)
                            for e, k in edges
                        ],
                    ),
                    True,
                )
            ],
            on,
            same_sense,
        )

    def calc_revolved_volume(points, weights) -> float:
        t = (np.arange(100_000) + 0.5) / 100_000
        basis = (
            [1 - t, t]
            if len(points) == 2
            else [(1 - t) ** 2, 2 * t * (1 - t), t * t]
        )
        w = weights or (1.0, 1.0)
        denom = sum(b * k for b, k in zip(basis, w))
        x = sum(b * k * p[0] for b, k, p in zip(basis, w, points)) / denom
        y = sum(b * k * p[1] for b, k, p in zip(basis, w, points)) / denom
        return math.pi * float(np.sum((x[1:] + x[:-1]) ** 2 / 4.0 * np.diff(y)))

    expected_volumes: dict[str, float] = {}
    cases = {
        "polyline": (
            line,
            lambda: new("IfcPolyline", [point(*p) for p in line[0]]),
            True,
        ),
        "B-spline of degree 1": (line, lambda: curve(*line, False), True),
        "rational B-spline of degree 2": (bow, lambda: curve(*bow, False), True),
        "rational B-spline SameSense=F": (bow, lambda: curve(*bow, False), False),
    }

    idx = 0
    for name, ((points, weights), profile_fn, same_sense) in cases.items():
        top = points[-1][0]
        low = new("IfcVertexPoint", point(R, 0.0, 0.0))
        high = new("IfcVertexPoint", point(top, H, 0.0))
        circle = lambda v, y, q: new(
            "IfcEdgeCurve", v, v, new("IfcCircle", axes((0, y, 0), Y, X), q), True
        )
        c0 = circle(low, 0.0, R)
        c1 = circle(high, H, top)
        seam = new("IfcEdgeCurve", low, high, curve(points, weights, True), True)
        if same_sense:
            axis_dir = [0.0, 1.0, 0.0]
        else:
            # Flip revolution axis so surface normal points inward; SameSense=.F. restores outward face!
            axis_dir = [0.0, -1.0, 0.0]
        side = new(
            "IfcSurfaceOfRevolution",
            new("IfcArbitraryOpenProfileDef", E("CURVE"), None, profile_fn()),
            None,
            new("IfcAxis1Placement", point(0, 0, 0), new("IfcDirection", axis_dir)),
        )
        shell = new(
            "IfcClosedShell",
            [
                face(side, same_sense, (c0, True), (seam, True), (c1, False), (seam, False)),
                face(new("IfcPlane", axes((0, 0, 0), (0, -1, 0), X)), True, (c0, False)),
                face(new("IfcPlane", axes((0, H, 0), Y, X)), True, (c1, True)),
            ],
        )
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [new("IfcAdvancedBrep", shell)])],
        )
        new(
            "IfcMember",
            slopifc.generate_global_id(bytes([idx + 1] * 16)),
            None,
            name,
            None,
            None,
            new("IfcLocalPlacement", None, axes((idx * 2.0, 0, 0), Z, X)),
            shape,
            None,
            None,
        )
        expected_volumes[name] = calc_revolved_volume(points, weights)
        idx += 1

    # 5) Pole-touching hemispherical dome on a tilted axis (non-default Position on IfcSurfaceOfRevolution).
    s2 = math.sqrt(0.5)
    ex = (2.0 / 3.0, 2.0 / 3.0, 1.0 / 3.0)
    ey = (-2.0 / 3.0, 1.0 / 3.0, 2.0 / 3.0)
    ez = (1.0 / 3.0, -2.0 / 3.0, 2.0 / 3.0)
    origin = (10.0, -2.0, 1.0)
    place = lambda lx, ly, lz: tuple(
        origin[k] + lx * ex[k] + ly * ey[k] + lz * ez[k] for k in range(3)
    )
    dome_prof = new(
        "IfcRationalBSplineCurveWithKnots",
        2,
        [point(1.0, 0.0, 0.0), point(1.0, 0.0, 1.0), point(0.0, 0.0, 1.0)],
        free,
        False,
        False,
        [3, 3],
        [0.0, 1.0],
        free,
        [1.0, s2, 1.0],
    )
    dome_surf = new(
        "IfcSurfaceOfRevolution",
        new("IfcArbitraryOpenProfileDef", E("CURVE"), None, dome_prof),
        axes(origin, ez, ex),
        new("IfcAxis1Placement", point(0, 0, 0), new("IfcDirection", [0.0, 0.0, 1.0])),
    )
    v_rim = new("IfcVertexPoint", point(*place(1.0, 0.0, 0.0)))
    v_pole = new("IfcVertexPoint", point(*place(0.0, 0.0, 1.0)))
    dome_rim = new(
        "IfcEdgeCurve", v_rim, v_rim, new("IfcCircle", axes(origin, ez, ex), 1.0), True
    )
    dome_seam = new(
        "IfcEdgeCurve",
        v_rim,
        v_pole,
        new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [
                point(*place(1.0, 0.0, 0.0)),
                point(*place(1.0, 0.0, 1.0)),
                point(*place(0.0, 0.0, 1.0)),
            ],
            free,
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            free,
            [1.0, s2, 1.0],
        ),
        True,
    )
    dome_shell = new(
        "IfcClosedShell",
        [
            face(dome_surf, True, (dome_rim, True), (dome_seam, True), (dome_seam, False)),
            face(
                new("IfcPlane", axes(origin, tuple(-c for c in ez), ex)),
                True,
                (dome_rim, False),
            ),
        ],
    )
    new(
        "IfcMember",
        slopifc.generate_global_id(bytes([idx + 1] * 16)),
        None,
        "tilted pole dome",
        None,
        None,
        new("IfcLocalPlacement", None, axes((0, 0, 0), Z, X)),
        new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    body,
                    "Body",
                    "AdvancedBrep",
                    [new("IfcAdvancedBrep", dome_shell)],
                )
            ],
        ),
        None,
        None,
    )
    expected_volumes["tilted pole dome"] = 2.0 * math.pi / 3.0
    idx += 1

    # 6) Partial 90-degree revolved hyperbola sector (with flat top, bottom, and two meridian planes).
    v00 = new("IfcVertexPoint", point(R, 0.0, 0.0))
    v10 = new("IfcVertexPoint", point(0.0, 0.0, -R))
    v01 = new("IfcVertexPoint", point(R, H, 0.0))
    v11 = new("IfcVertexPoint", point(0.0, H, -R))
    vo0 = new("IfcVertexPoint", point(0.0, 0.0, 0.0))
    vo1 = new("IfcVertexPoint", point(0.0, H, 0.0))
    arc0 = new("IfcEdgeCurve", v00, v10, new("IfcCircle", axes((0, 0, 0), Y, X), R), True)
    arc1 = new("IfcEdgeCurve", v01, v11, new("IfcCircle", axes((0, H, 0), Y, X), R), True)
    mer0 = new("IfcEdgeCurve", v00, v01, curve(*bow, True), True)
    mer1 = new(
        "IfcEdgeCurve",
        v10,
        v11,
        new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [point(0.0, 0.0, -R), point(0.0, H / 2.0, -r), point(0.0, H, -R)],
            free,
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            free,
            [1.0, 2.0, 1.0],
        ),
        True,
    )
    seg = lambda a, b, p, q: new(
        "IfcEdgeCurve", a, b, new("IfcPolyline", [point(*p), point(*q)]), True
    )
    rad00 = seg(vo0, v00, (0, 0, 0), (R, 0, 0))
    rad10 = seg(vo0, v10, (0, 0, 0), (0, 0, -R))
    rad01 = seg(vo1, v01, (0, H, 0), (R, H, 0))
    rad11 = seg(vo1, v11, (0, H, 0), (0, H, -R))
    axis_e = seg(vo0, vo1, (0, 0, 0), (0, H, 0))
    sec_surf = new(
        "IfcSurfaceOfRevolution",
        new("IfcArbitraryOpenProfileDef", E("CURVE"), None, curve(*bow, False)),
        None,
        new("IfcAxis1Placement", point(0, 0, 0), new("IfcDirection", [0.0, 1.0, 0.0])),
    )
    sec_shell = new(
        "IfcClosedShell",
        [
            face(sec_surf, True, (arc0, True), (mer1, True), (arc1, False), (mer0, False)),
            face(new("IfcPlane", axes((0, 0, 0), (0, -1, 0), X)), True, (rad10, True), (arc0, False), (rad00, False)),
            face(new("IfcPlane", axes((0, H, 0), Y, X)), True, (rad01, True), (arc1, True), (rad11, False)),
            face(new("IfcPlane", axes((0, 0, 0), (0, 0, 1), X)), True, (rad00, True), (mer0, True), (rad01, False), (axis_e, False)),
            face(new("IfcPlane", axes((0, 0, 0), (-1, 0, 0), (0, 0, -1))), True, (axis_e, True), (rad11, True), (mer1, False), (rad10, False)),
        ],
    )
    new(
        "IfcMember",
        slopifc.generate_global_id(bytes([idx + 1] * 16)),
        None,
        "quarter hyperbola sector",
        None,
        None,
        new("IfcLocalPlacement", None, axes((idx * 2.0, 0, 0), Z, X)),
        new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    body,
                    "Body",
                    "AdvancedBrep",
                    [new("IfcAdvancedBrep", sec_shell)],
                )
            ],
        ),
        None,
        None,
    )
    expected_volumes["quarter hyperbola sector"] = calc_revolved_volume(*bow) / 4.0

    tx.publish()
    path = tmp_path / "turned-338.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as m:
        g_fine = m.prepare_geometry(
            GeometryOptions(
                diagnostics="strict",
                diagnostic_capacity=99,
                curve_quality=CurveQuality(0.0001, 0.1),
            )
        )
        assert g_fine.report["records"] == []
        row_fine = {
            int(g_fine.entities.express_ids[int(k)]): i
            for i, k in enumerate(g_fine.instances.entity_indices)
        }
        g_coarse = m.prepare_geometry(
            GeometryOptions(
                diagnostics="strict",
                diagnostic_capacity=99,
                curve_quality=CurveQuality(0.01, 0.5),
            )
        )
        assert g_coarse.report["records"] == []
        row_coarse = {
            int(g_coarse.entities.express_ids[int(k)]): i
            for i, k in enumerate(g_coarse.instances.entity_indices)
        }
        for member in m.by_type("IfcMember"):
            assert member.id in row_fine, f"{member.Name} not drawn"
            mesh = g_fine.instance_mesh(row_fine[member.id], world_coordinates=False)
            _assert_watertight_manifold(mesh)
            vol = _mesh_volume(mesh)
            exp = expected_volumes[member.Name]
            assert abs(vol - exp) / exp < 2e-3, (
                f"{member.Name}: got {vol:.5f}, expected {exp:.5f}"
            )
            if member.Name in ("rational B-spline of degree 2", "tilted pole dome"):
                coarse_mesh = g_coarse.instance_mesh(
                    row_coarse[member.id], world_coordinates=False
                )
                assert len(mesh.triangles) > len(coarse_mesh.triangles)


def _insert_knot_rational_quadratic(ctrl_w, knots, u_new):
    """Exact Boehm homogeneous knot insertion into a degree-2 rational B-spline."""
    # ctrl_w: list of (x*w, y*w, z*w, w), knots: full expanded knot vector
    p = 2
    # Find k such that knots[k] <= u_new < knots[k+1]
    k = None
    for i in range(p, len(knots) - p - 1):
        if knots[i] <= u_new < knots[i + 1]:
            k = i
            break
    assert k is not None
    new_ctrl = []
    for i in range(len(ctrl_w) + 1):
        if i <= k - p:
            new_ctrl.append(ctrl_w[i])
        elif i >= k + 1:
            new_ctrl.append(ctrl_w[i - 1])
        else:
            denom = knots[i + p] - knots[i]
            alpha = (u_new - knots[i]) / denom if denom > 0 else 0.0
            a = ctrl_w[i - 1]
            b = ctrl_w[i]
            new_ctrl.append(tuple((1.0 - alpha) * av + alpha * bv for av, bv in zip(a, b)))
    new_knots = knots[: k + 1] + [u_new] + knots[k + 1 :]
    return new_ctrl, new_knots


def _compress_knots(knots):
    mults = []
    vals = []
    for u in knots:
        if vals and abs(u - vals[-1]) < 1e-14:
            mults[-1] += 1
        else:
            vals.append(u)
            mults.append(1)
    return mults, vals


def test_wave6_round1_review_regressions(tmp_path):
    """End-to-end Python regressions for all Round-1 review findings:
    1) Reparameterized degree-3x1 saddle accuracy & zero reversed triangles;
    2) Off-surface straight chord on #337 & off-surface vertical seam on #338 rejected;
    3) Self-crossing and axis-crossing revolution profiles rejected;
    4) Knot-inserted seams (0 / 5 / 20 / 100 knots) stay < 0.1 mm deviation;
    5) Multi-branch U-turn meridian trimmed to first branch (seamed & two-loop band);
    6) max_segments=8 cap rejected consistently on seamed & two-loop barrel;
    7) Single-face two-pole spindle matches split-spindle volume watertight.
    """
    free = E("UNSPECIFIED")

    def start_model():
        model = slopifc.create("IFC4")
        body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
        tx = model.transaction().begin()

        def new(kind, *args):
            return Ref(tx.create_typed(kind, args))

        def pt3(x, y, z):
            return new("IfcCartesianPoint", [float(x), float(y), float(z)])

        def pt2(x, y):
            return new("IfcCartesianPoint", [float(x), float(y)])

        def d3(x, y, z):
            return new("IfcDirection", [float(x), float(y), float(z)])

        def frame(o, z_axis, x_axis):
            return new("IfcAxis2Placement3D", pt3(*o), d3(*z_axis), d3(*x_axis))

        return model, tx, body, new, pt3, pt2, d3, frame

    # 1) Reparameterized degree-3x1 saddle z = 0.5*x*y (eps = 0.001 and 0.2)
    for eps in (0.001, 0.2):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        pts_u = [
            [(0.0, -eps, 0.0), (0.0, 1.0 + eps, 0.0)],
            [(4.0 / 3.0, eps / 3.0, -2.0 * eps / 3.0), (4.0 / 3.0, 1.0 + 7.0 * eps / 3.0, 2.0 * (1.0 + eps) / 3.0)],
            [(8.0 / 3.0, eps / 3.0, 4.0 * eps / 3.0), (8.0 / 3.0, 1.0 + 7.0 * eps / 3.0, 4.0 / 3.0 + 4.0 * eps)],
            [(4.0, -eps, -2.0 * eps), (4.0, 1.0 + eps, 2.0 * (1.0 + eps))],
        ]
        grid = [[pt3(*pts_u[r][c]) for c in range(2)] for r in range(4)]
        surf = new("IfcBSplineSurfaceWithKnots", 3, 1, grid, free, False, False, False, [4, 4], [2, 2], [0.0, 1.0], [0.0, 1.0], free)
        corners = [(0.0, 0.0, 0.0), (4.0, 0.0, 0.0), (4.0, 1.0, 2.0), (0.0, 1.0, 0.0)]
        verts = [new("IfcVertexPoint", pt3(*p)) for p in corners]
        order = [(3, 0), (0, 1), (1, 2), (2, 3)]
        oes = []
        for i, j in order:
            ec = new("IfcEdgeCurve", verts[i], verts[j], new("IfcPolyline", [pt3(*corners[i]), pt3(*corners[j])]), True)
            oes.append(new("IfcOrientedEdge", DERIVED, DERIVED, ec, True))
        face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", oes), True)], surf, True)
        sbsm = new("IfcShellBasedSurfaceModel", [new("IfcOpenShell", [face])])
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "SurfaceModel", [sbsm])])
        new("IfcMember", f"01saddle{int(eps*1000):04d}0000000000", None, "saddle", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"saddle_{eps}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=True)
            v = mesh.vertices.astype(float)
            t = mesh.triangles
            assert len(t) > 500
            v0, v1, v2 = v[t[:, 0]], v[t[:, 1]], v[t[:, 2]]
            area_xy = 0.5 * ((v1[:, 0] - v0[:, 0]) * (v2[:, 1] - v0[:, 1]) - (v1[:, 1] - v0[:, 1]) * (v2[:, 0] - v0[:, 0]))
            assert float(area_xy.min()) > 0.0
            assert abs(float(area_xy.sum()) - 4.0) < 1e-5
            pts = np.vstack([(v0 + v1 + v2) / 3.0, 0.5 * (v0 + v1), 0.5 * (v1 + v2), 0.5 * (v2 + v0)])
            dz = np.abs(pts[:, 2] - 0.5 * pts[:, 0] * pts[:, 1])
            gn = np.sqrt(1.0 + 0.25 * pts[:, 0] ** 2 + 0.25 * pts[:, 1] ** 2)
            assert float(np.max(dz / gn)) < 0.0006

    # 2) Off-surface straight seam on revolved hyperbola + self-crossing & axis-crossing meridians rejected
    def build_rev_solid(model_args, profile_2d, weights, seam_3d, seam_w=None, seam_knots=None, cap_top=True):
        model, tx, body, new, pt3, pt2, d3, frame = model_args
        p2_refs = [pt2(r, h) for r, h in profile_2d]
        if weights is None:
            m_mults = [2] + [1] * (len(profile_2d) - 2) + [2]
            m_knots = [i / (len(profile_2d) - 1) for i in range(len(profile_2d))]
            p_crv = new("IfcBSplineCurveWithKnots", 1, p2_refs, free, False, False, m_mults, m_knots, free)
        else:
            p_crv = new("IfcRationalBSplineCurveWithKnots", 2, p2_refs, free, False, False, [3, 3], [0.0, 1.0], free, weights)
        prof = new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv)
        surf = new("IfcSurfaceOfRevolution", prof, None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        r0, h0 = profile_2d[0]
        r1, h1 = profile_2d[-1]
        v0 = new("IfcVertexPoint", pt3(r0, h0, 0))
        v1 = new("IfcVertexPoint", pt3(r1, h1, 0))
        s3_refs = [pt3(x, y, z) for x, y, z in seam_3d]
        if seam_w is None:
            sm_mults = [2] + [1] * (len(seam_3d) - 2) + [2]
            sm_knots = [i / (len(seam_3d) - 1) for i in range(len(seam_3d))]
            s_crv = new("IfcBSplineCurveWithKnots", 1, s3_refs, free, False, False, sm_mults, sm_knots, free)
        else:
            mults, vals = _compress_knots(seam_knots)
            s_crv = new("IfcRationalBSplineCurveWithKnots", 2, s3_refs, free, False, False, mults, vals, free, seam_w)
        e_seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, h0, 0), (0, 1, 0), (1, 0, 0)), float(r0)), True)
        faces = []
        if cap_top and r1 > 0:
            c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, h1, 0), (0, 1, 0), (1, 0, 0)), float(r1)), True)
            side_oes = [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, e_seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, c1, False),
                new("IfcOrientedEdge", DERIVED, DERIVED, e_seam, False),
            ]
            faces.append(new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", side_oes), True)], surf, True))
            faces.append(new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, True)]), True)], new("IfcPlane", frame((0, h1, 0), (0, 1, 0), (1, 0, 0))), True))
        else:
            side_oes = [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, e_seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, e_seam, False),
            ]
            faces.append(new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", side_oes), True)], surf, True))
        faces.append(new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, False)]), True)], new("IfcPlane", frame((0, h0, 0), (0, -1, 0), (1, 0, 0))), True))
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", "01revcase0000000000000", None, "rev", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)

    for tag, prof_2d, wts, seam_3d, cap_top in (
        ("bad_seam", [(0.4, 0.0), (0.2, 0.3), (0.4, 0.6)], [1.0, 2.0, 1.0], [(0.4, 0.0, 0.0), (0.4, 0.6, 0.0)], True),
        ("self_cross", [(0.4, 0.0), (0.2, 0.7), (0.65, 0.15), (0.0, 0.8)], None, [(0.4, 0.0, 0.0), (0.2, 0.7, 0.0), (0.65, 0.15, 0.0), (0.0, 0.8, 0.0)], False),
        ("axis_cross", [(0.4, 0.0), (-0.3, 0.4), (0.0, 0.7)], None, [(0.4, 0.0, 0.0), (-0.3, 0.4, 0.0), (0.0, 0.7, 0.0)], False),
    ):
        args = start_model()
        build_rev_solid(args, prof_2d, wts, seam_3d, cap_top=cap_top)
        args[1].publish()
        p = tmp_path / f"{tag}.ifc"
        args[0].save(str(p))
        args[0].close()
        with slopifc.open(str(p)) as m:
            with pytest.raises(slopifc.GeometryError) as exc_info:
                m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99))
            assert any(r["detail"] == "invalid_attribute" for r in exc_info.value.report["records"])

    # 3) Knot-inserted seams (0, 5, 20, 100 extra knots) all stay < 0.1 mm deviation
    ts_ref = np.linspace(0.0, 1.0, 8001)
    b0, b1, b2 = (1 - ts_ref) ** 2, 2 * ts_ref * (1 - ts_ref), ts_ref ** 2
    d_ref = b0 + 2 * b1 + b2
    rs_ref = (0.4 * b0 + 0.4 * b1 + 0.4 * b2) / d_ref
    ys_ref = (0.6 * b1 + 0.6 * b2) / d_ref
    for n_extra in (0, 5, 20, 100):
        ctrl_w = [(0.4, 0.0, 0.0, 1.0), (0.4, 0.6, 0.0, 2.0), (0.4, 0.6, 0.0, 1.0)]
        knots = [0.0, 0.0, 0.0, 1.0, 1.0, 1.0]
        for k in range(n_extra):
            u_new = 0.001 + 0.049 * (k + 1) / (n_extra + 1)
            ctrl_w, knots = _insert_knot_rational_quadratic(ctrl_w, knots, u_new)
        seam_pts = [(x / w, y / w, z / w) for x, y, z, w in ctrl_w]
        seam_wts = [w for _, _, _, w in ctrl_w]
        args = start_model()
        build_rev_solid(args, [(0.4, 0.0), (0.2, 0.3), (0.4, 0.6)], [1.0, 2.0, 1.0], seam_pts, seam_w=seam_wts, seam_knots=knots, cap_top=True)
        args[1].publish()
        p = tmp_path / f"knots_{n_extra}.ifc"
        args[0].save(str(p))
        args[0].close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.00005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=True)
            _assert_watertight_manifold(mesh)
            v = mesh.vertices.astype(float)
            t = mesh.triangles
            v0, v1, v2 = v[t[:, 0]], v[t[:, 1]], v[t[:, 2]]
            pts = np.vstack([(v0 + v1 + v2) / 3.0, 0.5 * (v0 + v1), 0.5 * (v1 + v2), 0.5 * (v2 + v0)])
            sm = (pts[:, 1] > 0.001) & (pts[:, 1] < 0.599)
            max_dev = float(np.max(np.abs(np.hypot(pts[sm, 0], pts[sm, 2]) - np.interp(pts[sm, 1], ys_ref, rs_ref))))
            assert max_dev < 1e-4, f"n_extra={n_extra}: max_dev={max_dev*1000:.4f}mm"

    # 4) Two-loop barrel rejected with resource_limit at max_segments=8, matching seamed barrel
    for banded in (False, True):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        p_crv = new("IfcBSplineCurveWithKnots", 2, [pt2(0.01, 0.0), pt2(1.0, 0.3), pt2(0.01, 0.6)], free, False, False, [3, 3], [0.0, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        v0 = new("IfcVertexPoint", pt3(0.01, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(0.01, 0.6, 0.0))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.0, 0), (0, 1, 0), (1, 0, 0)), 0.01), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), 0.01), True)
        if banded:
            bounds = [
                new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, True)]), True),
                new("IfcFaceBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, False)]), True),
            ]
        else:
            s_crv = new("IfcBSplineCurveWithKnots", 2, [pt3(0.01, 0.0, 0.0), pt3(1.0, 0.3, 0.0), pt3(0.01, 0.6, 0.0)], free, False, False, [3, 3], [0.0, 1.0], free)
            seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
            bounds = [new("IfcFaceOuterBound", new("IfcEdgeLoop", [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, c1, False),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, False),
            ]), True)]
        faces = [
            new("IfcAdvancedFace", bounds, surf, True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, False)]), True)], new("IfcPlane", frame((0, 0.0, 0), (0, -1, 0), (1, 0, 0))), True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, True)]), True)], new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), True),
        ]
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01barrel{int(banded)}0000000000000", None, "barrel", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"barrel_{int(banded)}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            with pytest.raises(slopifc.GeometryError) as exc_info:
                m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.001, 1.0, 8)))
            assert any(r["reason"] == "resource_limit" for r in exc_info.value.report["records"])

    # 5) Single-face two-pole spindle renders watertight with exact volume
    model, tx, body, new, pt3, pt2, d3, frame = start_model()
    p_crv = new("IfcBSplineCurveWithKnots", 2, [pt2(0.0, 0.0), pt2(0.6, 0.3), pt2(0.0, 0.6)], free, False, False, [3, 3], [0.0, 1.0], free)
    surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
    v0 = new("IfcVertexPoint", pt3(0.0, 0.0, 0.0))
    v1 = new("IfcVertexPoint", pt3(0.0, 0.6, 0.0))
    s_crv = new("IfcBSplineCurveWithKnots", 2, [pt3(0.0, 0.0, 0.0), pt3(0.6, 0.3, 0.0), pt3(0.0, 0.6, 0.0)], free, False, False, [3, 3], [0.0, 1.0], free)
    seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
    face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [
        new("IfcOrientedEdge", DERIVED, DERIVED, seam, True),
        new("IfcOrientedEdge", DERIVED, DERIVED, seam, False),
    ]), True)], surf, True)
    brep = new("IfcAdvancedBrep", new("IfcClosedShell", [face]))
    shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
    new("IfcMember", "01spindle0000000000000", None, "spindle", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
    tx.publish()
    p = tmp_path / "spindle.ifc"
    model.save(str(p))
    model.close()
    with slopifc.open(str(p)) as m:
        g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
        assert g.report["records"] == []
        mesh = g.instance_mesh(0, world_coordinates=False)
        _assert_watertight_manifold(mesh)
        exact_vol = math.pi * 1.44 * 0.6 / 30.0
        assert abs(_mesh_volume(mesh) - exact_vol) / exact_vol < 5e-3

    # 6) Non-monotonic U-turn meridian trimmed to first branch (both seamed and two-loop band)
    for banded in (False, True):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        m_pts = [pt2(0.4, 0.0), pt2(0.4, 0.6), pt2(0.42, 0.6), pt2(0.42, 0.1)]
        p_crv = new("IfcBSplineCurveWithKnots", 1, m_pts, free, False, False, [2, 1, 1, 2], [0.0, 0.4, 0.5, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        v0 = new("IfcVertexPoint", pt3(0.4, 0.3, 0.0))
        v1 = new("IfcVertexPoint", pt3(0.4, 0.6, 0.0))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.3, 0), (0, 1, 0), (1, 0, 0)), 0.4), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), 0.4), True)
        if banded:
            bounds = [
                new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, True)]), True),
                new("IfcFaceBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, False)]), True),
            ]
        else:
            s_crv = new("IfcPolyline", [pt3(0.4, 0.3, 0.0), pt3(0.4, 0.6, 0.0)])
            seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
            bounds = [new("IfcFaceOuterBound", new("IfcEdgeLoop", [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, c1, False),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, False),
            ]), True)]
        faces = [
            new("IfcAdvancedFace", bounds, surf, True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, False)]), True)], new("IfcPlane", frame((0, 0.3, 0), (0, -1, 0), (1, 0, 0))), True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, True)]), True)], new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), True),
        ]
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01uturn{int(banded)}00000000000000", None, "uturn", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"uturn_{int(banded)}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=False)
            _assert_watertight_manifold(mesh)
            exact_vol = math.pi * 0.4 * 0.4 * 0.3
            assert abs(_mesh_volume(mesh) - exact_vol) / exact_vol < 2e-3


def test_wave6_round2_review_regressions(tmp_path):
    """End-to-end Python regressions for all Round-2 review findings:
    1) Interior axis crossing / tangency between discrete samples rejected;
    2) Near-stationary saddle produces zero f32-reversed output triangles;
    3) Single-face spindle works with rotated loop start and reversed profile SameSense=.F.;
    4) Multi-branch quadratic meridian within a single knot span (0/1.2/3.8 rad + band);
    5) Merged meridian rows enforce quality.max_segments consistently.
    """
    free = E("UNSPECIFIED")

    def start_model():
        model = slopifc.create("IFC4")
        body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
        tx = model.transaction().begin()

        def new(kind, *args):
            return Ref(tx.create_typed(kind, args))

        def pt3(x, y, z):
            return new("IfcCartesianPoint", [float(x), float(y), float(z)])

        def pt2(x, y):
            return new("IfcCartesianPoint", [float(x), float(y)])

        def d3(x, y, z):
            return new("IfcDirection", [float(x), float(y), float(z)])

        def frame(o, z_axis, x_axis):
            return new("IfcAxis2Placement3D", pt3(*o), d3(*z_axis), d3(*x_axis))

        return model, tx, body, new, pt3, pt2, d3, frame

    # 1) Quadratic meridian r(t) = (t - 0.4)^2 - eps crossing or touching axis between samples
    for tag, eps, banded, chord in (
        ("axis_band", 2e-5, True, 0.0005),
        ("axis_seam", 2e-5, False, 0.00005),
        ("axis_touch", 0.0, False, 0.0005),
    ):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        r0, r1, r2 = 0.16 - eps, -0.24 - eps, 0.36 - eps
        p_crv = new("IfcBSplineCurveWithKnots", 2, [pt2(r0, 0.0), pt2(r1, 0.3), pt2(r2, 0.6)], free, False, False, [3, 3], [0.0, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        v0 = new("IfcVertexPoint", pt3(r0, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(r2, 0.6, 0.0))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.0, 0), (0, 1, 0), (1, 0, 0)), r0), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), r2), True)
        if banded:
            bounds = [
                new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, True)]), True),
                new("IfcFaceBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, False)]), True),
            ]
        else:
            s_crv = new("IfcBSplineCurveWithKnots", 2, [pt3(r0, 0.0, 0.0), pt3(r1, 0.3, 0.0), pt3(r2, 0.6, 0.0)], free, False, False, [3, 3], [0.0, 1.0], free)
            seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
            bounds = [new("IfcFaceOuterBound", new("IfcEdgeLoop", [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, c1, False),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, False),
            ]), True)]
        faces = [
            new("IfcAdvancedFace", bounds, surf, True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, False)]), True)], new("IfcPlane", frame((0, 0.0, 0), (0, -1, 0), (1, 0, 0))), True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, True)]), True)], new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), True),
        ]
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01{tag[:10]:<10}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"{tag}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            with pytest.raises(slopifc.GeometryError) as exc_info:
                m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(chord, 0.25, 4096)))
            assert any(r["detail"] == "invalid_attribute" for r in exc_info.value.report["records"])

    # 2) Near-stationary saddle x=[0, 3.99999, 0.00001, 4]: zero f32-reversed triangles across chord sweep
    model, tx, body, new, pt3, pt2, d3, frame = start_model()
    grid = [
        [pt3(0.0, 0.0, 0.0), pt3(0.0, 1.0, 0.0)],
        [pt3(3.99999, 0.0, 0.0), pt3(3.99999, 1.0, 1.999995)],
        [pt3(0.00001, 0.0, 0.0), pt3(0.00001, 1.0, 0.000005)],
        [pt3(4.0, 0.0, 0.0), pt3(4.0, 1.0, 2.0)],
    ]
    surf = new("IfcBSplineSurfaceWithKnots", 3, 1, grid, free, False, False, False, [4, 4], [2, 2], [0.0, 1.0], [0.0, 1.0], free)
    corners = [(0.0, 0.0, 0.0), (4.0, 0.0, 0.0), (4.0, 1.0, 2.0), (0.0, 1.0, 0.0)]
    verts = [new("IfcVertexPoint", pt3(*c)) for c in corners]
    oes = []
    for i, j in ((3, 0), (0, 1), (1, 2), (2, 3)):
        ec = new("IfcEdgeCurve", verts[i], verts[j], new("IfcPolyline", [pt3(*corners[i]), pt3(*corners[j])]), True)
        oes.append(new("IfcOrientedEdge", DERIVED, DERIVED, ec, True))
    face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", oes), True)], surf, True)
    sbsm = new("IfcShellBasedSurfaceModel", [new("IfcOpenShell", [face])])
    shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "SurfaceModel", [sbsm])])
    new("IfcMember", "01saddlef3200000000000", None, "saddle", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
    tx.publish()
    saddle_path = tmp_path / "saddle_f32.ifc"
    model.save(str(saddle_path))
    model.close()
    for chord in (0.0005, 0.001, 0.0015, 0.002):
        with slopifc.open(str(saddle_path)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(chord, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=True)
            v = mesh.vertices.astype(float)
            t = mesh.triangles.astype(int)
            a, b, c = v[t].transpose(1, 0, 2)
            n = np.cross(b - a, c - a)
            cent = (a + b + c) / 3.0
            exact = np.column_stack([-0.5 * cent[:, 1], -0.5 * cent[:, 0], np.ones(len(cent))])
            dots = np.sum(n * exact, axis=1) / np.linalg.norm(n, axis=1) / np.linalg.norm(exact, axis=1)
            assert int(np.sum(dots <= 0)) == 0, f"flipped triangle at chord={chord}"

    # 3) Single-face two-pole spindle: control, rotated loop start, reversed profile SameSense=.F.
    spindle_vols = []
    for tag, rotated, reversed_prof in (
        ("control", False, False),
        ("rotated", True, False),
        ("reversed", False, True),
    ):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        pts_prof = [pt2(0.0, 0.6), pt2(0.6, 0.3), pt2(0.0, 0.0)] if reversed_prof else [pt2(0.0, 0.0), pt2(0.6, 0.3), pt2(0.0, 0.6)]
        p_crv = new("IfcBSplineCurveWithKnots", 2, pts_prof, free, False, False, [3, 3], [0.0, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        v0 = new("IfcVertexPoint", pt3(0.0, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(0.0, 0.6, 0.0))
        s_crv = new("IfcBSplineCurveWithKnots", 2, [pt3(0.0, 0.0, 0.0), pt3(0.6, 0.3, 0.0), pt3(0.0, 0.6, 0.0)], free, False, False, [3, 3], [0.0, 1.0], free)
        seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
        oe_pos = new("IfcOrientedEdge", DERIVED, DERIVED, seam, True)
        oe_neg = new("IfcOrientedEdge", DERIVED, DERIVED, seam, False)
        loop = new("IfcEdgeLoop", [oe_neg, oe_pos] if rotated else [oe_pos, oe_neg])
        face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", loop, True)], surf, not reversed_prof)
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", [face]))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01sp{tag[:8]:<8}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"spindle_{tag}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=False)
            _assert_watertight_manifold(mesh)
            spindle_vols.append(_mesh_volume(mesh))
    assert max(spindle_vols) - min(spindle_vols) < 1e-6

    # 4) Single-span quadratic multi-branch meridian trimmed to t in [0.25, 0.30]
    branch_vols = []
    for tag, banded, phi in (
        ("seam_0", False, 0.0),
        ("seam_12", False, 1.2),
        ("seam_38", False, 3.8),
        ("band", True, 0.0),
    ):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        p_crv = new("IfcBSplineCurveWithKnots", 2, [pt2(0.4, 0.0), pt2(0.41, 0.8), pt2(0.42, -0.4)], free, False, False, [3, 3], [0.0, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        cp, sp = math.cos(phi), math.sin(phi)
        p_lo = (0.405 * cp, 0.275, -0.405 * sp)
        p_mid = (0.4055 * cp, 0.29, -0.4055 * sp)
        p_hi = (0.406 * cp, 0.3, -0.406 * sp)
        v0 = new("IfcVertexPoint", pt3(*p_lo))
        v1 = new("IfcVertexPoint", pt3(*p_hi))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.275, 0), (0, 1, 0), (1, 0, 0)), 0.405), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.3, 0), (0, 1, 0), (1, 0, 0)), 0.406), True)
        if banded:
            bounds = [
                new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, True)]), True),
                new("IfcFaceBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, False)]), True),
            ]
        else:
            s_crv = new("IfcBSplineCurveWithKnots", 2, [pt3(*p_lo), pt3(*p_mid), pt3(*p_hi)], free, False, False, [3, 3], [0.0, 1.0], free)
            seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
            bounds = [new("IfcFaceOuterBound", new("IfcEdgeLoop", [
                new("IfcOrientedEdge", DERIVED, DERIVED, c0, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, True),
                new("IfcOrientedEdge", DERIVED, DERIVED, c1, False),
                new("IfcOrientedEdge", DERIVED, DERIVED, seam, False),
            ]), True)]
        faces = [
            new("IfcAdvancedFace", bounds, surf, True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c0, False)]), True)], new("IfcPlane", frame((0, 0.275, 0), (0, -1, 0), (1, 0, 0))), True),
            new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, c1, True)]), True)], new("IfcPlane", frame((0, 0.3, 0), (0, 1, 0), (1, 0, 0))), True),
        ]
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01br{tag[:8]:<8}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"branch_{tag}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=False)
            _assert_watertight_manifold(mesh)
            branch_vols.append(_mesh_volume(mesh))
    assert max(branch_vols) - min(branch_vols) < 1e-5

    # 5) Quarter hyperbola sector with 20 extra knots on one seam enforces max_segments on merged rows
    model, tx, body, new, pt3, pt2, d3, frame = start_model()
    p_crv = new("IfcRationalBSplineCurveWithKnots", 2, [pt2(0.4, 0.0), pt2(0.2, 0.3), pt2(0.4, 0.6)], free, False, False, [3, 3], [0.0, 1.0], free, [1.0, 2.0, 1.0])
    surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
    ctrl_w = [(0.4, 0.0, 0.0, 1.0), (0.4, 0.6, 0.0, 2.0), (0.4, 0.6, 0.0, 1.0)]
    knots = [0.0, 0.0, 0.0, 1.0, 1.0, 1.0]
    for k in range(20):
        u_new = 0.001 + 0.049 * k / 19.0
        ctrl_w, knots = _insert_knot_rational_quadratic(ctrl_w, knots, u_new)
    mults, vals = _compress_knots(knots)
    s0_pts = [pt3(x / w, y / w, z / w) for x, y, z, w in ctrl_w]
    s0_wts = [w for _, _, _, w in ctrl_w]
    s0_crv = new("IfcRationalBSplineCurveWithKnots", 2, s0_pts, free, False, False, mults, vals, free, s0_wts)
    # 90-deg rotated seam along -Z (rev angle = +pi/2 around +Y)
    s1_crv = new("IfcRationalBSplineCurveWithKnots", 2, [pt3(0.0, 0.0, -0.4), pt3(0.0, 0.3, -0.2), pt3(0.0, 0.6, -0.4)], free, False, False, [3, 3], [0.0, 1.0], free, [1.0, 2.0, 1.0])
    v_a0 = new("IfcVertexPoint", pt3(0.4, 0.0, 0.0))
    v_b0 = new("IfcVertexPoint", pt3(0.0, 0.0, -0.4))
    v_c0 = new("IfcVertexPoint", pt3(0.0, 0.0, 0.0))
    v_a1 = new("IfcVertexPoint", pt3(0.4, 0.6, 0.0))
    v_b1 = new("IfcVertexPoint", pt3(0.0, 0.6, -0.4))
    v_c1 = new("IfcVertexPoint", pt3(0.0, 0.6, 0.0))
    arc0 = new("IfcEdgeCurve", v_a0, v_b0, new("IfcCircle", frame((0, 0.0, 0), (0, 1, 0), (1, 0, 0)), 0.4), True)
    arc1 = new("IfcEdgeCurve", v_a1, v_b1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), 0.4), True)
    seam0 = new("IfcEdgeCurve", v_a0, v_a1, s0_crv, True)
    seam1 = new("IfcEdgeCurve", v_b0, v_b1, s1_crv, True)
    axis_e = new("IfcEdgeCurve", v_c0, v_c1, new("IfcPolyline", [pt3(0, 0.0, 0), pt3(0, 0.6, 0)]), True)
    r_a0 = new("IfcEdgeCurve", v_c0, v_a0, new("IfcPolyline", [pt3(0, 0.0, 0), pt3(0.4, 0.0, 0)]), True)
    r_b0 = new("IfcEdgeCurve", v_c0, v_b0, new("IfcPolyline", [pt3(0, 0.0, 0), pt3(0, 0.0, -0.4)]), True)
    r_a1 = new("IfcEdgeCurve", v_c1, v_a1, new("IfcPolyline", [pt3(0, 0.6, 0), pt3(0.4, 0.6, 0)]), True)
    r_b1 = new("IfcEdgeCurve", v_c1, v_b1, new("IfcPolyline", [pt3(0, 0.6, 0), pt3(0, 0.6, -0.4)]), True)
    oe = lambda e, s: new("IfcOrientedEdge", DERIVED, DERIVED, e, s)
    mkface = lambda sf, edges: new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(e, s) for e, s in edges]), True)], sf, True)
    faces = [
        mkface(surf, [(arc0, True), (seam1, True), (arc1, False), (seam0, False)]),
        mkface(new("IfcPlane", frame((0, 0.0, 0), (0, -1, 0), (1, 0, 0))), [(r_b0, True), (arc0, False), (r_a0, False)]),
        mkface(new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), [(r_a1, True), (arc1, True), (r_b1, False)]),
        mkface(new("IfcPlane", frame((0, 0.0, 0), (0, 0, 1), (1, 0, 0))), [(r_a0, True), (seam0, True), (r_a1, False), (axis_e, False)]),
        mkface(new("IfcPlane", frame((0, 0.0, 0), (-1, 0, 0), (0, 0, -1))), [(axis_e, True), (r_b1, True), (seam1, False), (r_b0, False)]),
    ]
    brep = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
    shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
    new("IfcMember", "01sectorcap00000000000", None, "sector", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
    tx.publish()
    sec_path = tmp_path / "sector_cap.ifc"
    model.save(str(sec_path))
    model.close()
    with slopifc.open(str(sec_path)) as m:
        with pytest.raises(slopifc.GeometryError) as exc_info:
            m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 56)))
        assert any(r["reason"] == "resource_limit" for r in exc_info.value.report["records"])
        g_ok = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 72)))
        assert g_ok.report["records"] == []
        _assert_watertight_manifold(g_ok.instance_mesh(0, world_coordinates=False))


def test_wave6_round3_review_regressions(tmp_path):
    """End-to-end Python regressions for Round-3 review findings:
    1) Exact Bezier meridian validation rejects quartic tangency/crossing,
       spatial 3D tangency, and tangency/crossing right before a repeated knot;
    2) Higher-order valid endpoint poles (u=t^2 spindle, cubic endpoint tangency)
       succeed watertight with exact volume;
    3) Near-stationary saddle succeeds across 0.00168..0.00172 and +10 m X baked
       translation with zero flipped or negative-XY triangles.
    """
    free = E("UNSPECIFIED")

    def start_model():
        model = slopifc.create("IFC4")
        body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
        tx = model.transaction().begin()

        def new(kind, *args):
            return Ref(tx.create_typed(kind, args))

        def pt3(x, y, z):
            return new("IfcCartesianPoint", [float(x), float(y), float(z)])

        def pt2(x, y):
            return new("IfcCartesianPoint", [float(x), float(y)])

        def d3(x, y, z):
            return new("IfcDirection", [float(x), float(y), float(z)])

        def frame(o, z_axis, x_axis):
            return new("IfcAxis2Placement3D", pt3(*o), d3(*z_axis), d3(*x_axis))

        return model, tx, body, new, pt3, pt2, d3, frame

    # 1) Invalid meridians with interior axis tangency/crossing (quartic, spatial 3D, repeated-knot)
    bad_meridians = [
        ("cross_0", 4, [5, 5], [0.0, 1.0], [(0.097212, 0.0, 0.0), (-0.132303, 0.15, 0.0), (0.1794445, 0.3, 0.0), (-0.2425455, 0.45, 0.0), (0.326727, 0.6, 0.0)]),
        ("cross_1e7", 4, [5, 5], [0.0, 1.0], [(0.097212 - 1e-7, 0.0, 0.0), (-0.132303 - 1e-7, 0.15, 0.0), (0.1794445 - 1e-7, 0.3, 0.0), (-0.2425455 - 1e-7, 0.45, 0.0), (0.326727 - 1e-7, 0.6, 0.0)]),
        ("spatial_touch", 4, [5, 5], [0.0, 1.0], [(0.097212, 0.0, 0.0), (-0.132303, 0.15, 1.2e-5), (0.1794445, 0.3, -2.4e-5), (-0.2425455, 0.45, 2.7e-5), (0.326727, 0.6, 0.0)]),
        ("knot_099_0", 2, [3, 2, 3], [0.0, 0.5, 1.0], [(0.9801, 0.0, 0.0), (-0.0099, 0.15, 0.0), (0.0001, 0.3, 0.0), (0.00008, 0.45, 0.0), (0.36, 0.6, 0.0)]),
    ]
    for tag, deg, mults, knots, pts in bad_meridians:
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        p_crv = new("IfcBSplineCurveWithKnots", deg, [pt3(*p) for p in pts], free, False, False, mults, knots, free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        r0, r1 = pts[0][0], pts[-1][0]
        v0 = new("IfcVertexPoint", pt3(r0, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(r1, 0.6, 0.0))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.0, 0), (0, 1, 0), (1, 0, 0)), r0), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), r1), True)
        oe = lambda e, s: new("IfcOrientedEdge", DERIVED, DERIVED, e, s)
        side = new("IfcAdvancedFace", [
            new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c0, True)]), True),
            new("IfcFaceBound", new("IfcEdgeLoop", [oe(c1, False)]), True),
        ], surf, True)
        bot = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c0, False)]), True)], new("IfcPlane", frame((0, 0.0, 0), (0, -1, 0), (1, 0, 0))), True)
        top = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c1, True)]), True)], new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), True)
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", [side, bot, top]))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01{tag[:10]:<10}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"r3_{tag}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            with pytest.raises(slopifc.GeometryError) as exc_info:
                m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert any(r["detail"] == "invalid_attribute" for r in exc_info.value.report["records"]), tag

    # 2) Valid higher-order endpoint poles: u=t^2 spindle & cubic endpoint-tangency poles
    for tag, deg, mults, pts, exp_vol in (
        ("spindle_t2", 4, [5, 5], [(0.0, 0.0), (0.0, 0.0), (0.2, 0.1), (0.6, 0.3), (0.0, 0.6)], math.pi * 1.44 * 0.6 / 30.0),
        ("pole_0_0", 3, [4, 4], [(0.0, 0.0), (0.0, 0.2), (0.6, 0.4), (0.0, 0.6)], 0.0580),
        ("pole_1_0", 3, [4, 4], [(0.0, 0.0), (0.6, 0.2), (0.0, 0.4), (0.0, 0.6)], 0.0580),
    ):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        p_crv = new("IfcBSplineCurveWithKnots", deg, [pt2(r, h) for r, h in pts], free, False, False, mults, [0.0, 1.0], free)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        v0 = new("IfcVertexPoint", pt3(0.0, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(0.0, 0.6, 0.0))
        s_crv = new("IfcBSplineCurveWithKnots", deg, [pt3(r, h, 0.0) for r, h in pts], free, False, False, mults, [0.0, 1.0], free)
        seam = new("IfcEdgeCurve", v0, v1, s_crv, True)
        oe = lambda e, s: new("IfcOrientedEdge", DERIVED, DERIVED, e, s)
        face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(seam, True), oe(seam, False)]), True)], surf, True)
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", [face]))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01{tag[:10]:<10}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"r3_{tag}.ifc"
        model.save(str(p))
        model.close()
        with slopifc.open(str(p)) as m:
            g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert g.report["records"] == []
            mesh = g.instance_mesh(0, world_coordinates=False)
            _assert_watertight_manifold(mesh)
            assert abs(_mesh_volume(mesh) - exp_vol) / exp_vol < 1e-2

    # 3) Near-stationary saddle across 0.00168..0.00172 and +10 m baked X translation at 0.0005
    for dx, chords in ((0.0, (0.00168, 0.00169, 0.0017, 0.00171, 0.00172)), (10.0, (0.0005, 0.0015))):
        model, tx, body, new, pt3, pt2, d3, frame = start_model()
        grid = [
            [pt3(dx + 0.0, 0.0, 0.0), pt3(dx + 0.0, 1.0, 0.0)],
            [pt3(dx + 3.99999, 0.0, 0.0), pt3(dx + 3.99999, 1.0, 1.999995)],
            [pt3(dx + 0.00001, 0.0, 0.0), pt3(dx + 0.00001, 1.0, 0.000005)],
            [pt3(dx + 4.0, 0.0, 0.0), pt3(dx + 4.0, 1.0, 2.0)],
        ]
        surf = new("IfcBSplineSurfaceWithKnots", 3, 1, grid, free, False, False, False, [4, 4], [2, 2], [0.0, 1.0], [0.0, 1.0], free)
        corners = [(dx + 0.0, 0.0, 0.0), (dx + 4.0, 0.0, 0.0), (dx + 4.0, 1.0, 2.0), (dx + 0.0, 1.0, 0.0)]
        verts = [new("IfcVertexPoint", pt3(*c)) for c in corners]
        oes = []
        for i, j in ((3, 0), (0, 1), (1, 2), (2, 3)):
            ec = new("IfcEdgeCurve", verts[i], verts[j], new("IfcPolyline", [pt3(*corners[i]), pt3(*corners[j])]), True)
            oes.append(new("IfcOrientedEdge", DERIVED, DERIVED, ec, True))
        face = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", oes), True)], surf, True)
        sbsm = new("IfcShellBasedSurfaceModel", [new("IfcOpenShell", [face])])
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "SurfaceModel", [sbsm])])
        new("IfcMember", f"01sad{int(dx):03d}00000000000000", None, "saddle", None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"r3_saddle_{int(dx)}.ifc"
        model.save(str(p))
        model.close()
        for chord in chords:
            with slopifc.open(str(p)) as m:
                g = m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(chord, 0.25, 4096)))
                assert g.report["records"] == []
                mesh = g.instance_mesh(0, world_coordinates=True)
                v = mesh.vertices.astype(float)
                v[:, 0] -= dx
                t = mesh.triangles.astype(int)
                a, b, c = v[t].transpose(1, 0, 2)
                n = np.cross(b - a, c - a)
                assert int(np.sum(n[:, 2] <= 0)) == 0, f"dx={dx}, chord={chord}: non-positive XY det"
                assert abs(float(0.5 * n[:, 2].sum()) - 4.0) < 1e-4
                cent = (a + b + c) / 3.0
                exact = np.column_stack([-0.5 * cent[:, 1], -0.5 * cent[:, 0], np.ones(len(cent))])
                dots = np.sum(n * exact, axis=1) / np.linalg.norm(n, axis=1) / np.linalg.norm(exact, axis=1)
                assert int(np.sum(dots <= 0)) == 0, f"dx={dx}, chord={chord}: flipped 3D normal"


def test_wave6_round4_review_regressions(tmp_path):
    """End-to-end Python regressions for Round-4 review findings:
    1) Extreme-weight rational degree-4 meridian crossing inside the first depth-40
       subdivision interval fails closed (never accepts uncertified depth exhaustion);
    2) Adjacent representable knots where 0.5*(sp[0]+sp[1]) == sp[1] select sp[0]'s
       span rather than skipping the negative-radius cubic span.
    """
    free = E("UNSPECIFIED")

    def build_band(tag, deg, mults, knots, pts, weights=None):
        model = slopifc.create("IFC4")
        body = Ref(model.bootstrap(tag).created_ids.bootstrap.body_context)
        tx = model.transaction().begin()
        new = lambda kind, *args: Ref(tx.create_typed(kind, args))
        pt3 = lambda x, y, z: new("IfcCartesianPoint", [float(x), float(y), float(z)])
        d3 = lambda x, y, z: new("IfcDirection", [float(x), float(y), float(z)])
        frame = lambda o, z_axis, x_axis: new("IfcAxis2Placement3D", pt3(*o), d3(*z_axis), d3(*x_axis))
        if weights is None:
            p_crv = new("IfcBSplineCurveWithKnots", deg, [pt3(*p) for p in pts], free, False, False, mults, knots, free)
        else:
            p_crv = new("IfcRationalBSplineCurveWithKnots", deg, [pt3(*p) for p in pts], free, False, False, mults, knots, free, weights)
        surf = new("IfcSurfaceOfRevolution", new("IfcArbitraryOpenProfileDef", E("CURVE"), None, p_crv), None, new("IfcAxis1Placement", pt3(0, 0, 0), d3(0, 1, 0)))
        r0, r1 = pts[0][0], pts[-1][0]
        v0 = new("IfcVertexPoint", pt3(r0, 0.0, 0.0))
        v1 = new("IfcVertexPoint", pt3(r1, 0.6, 0.0))
        c0 = new("IfcEdgeCurve", v0, v0, new("IfcCircle", frame((0, 0.0, 0), (0, 1, 0), (1, 0, 0)), r0), True)
        c1 = new("IfcEdgeCurve", v1, v1, new("IfcCircle", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0)), r1), True)
        oe = lambda e, s: new("IfcOrientedEdge", DERIVED, DERIVED, e, s)
        side = new("IfcAdvancedFace", [
            new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c0, True)]), True),
            new("IfcFaceBound", new("IfcEdgeLoop", [oe(c1, False)]), True),
        ], surf, True)
        bot = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c0, False)]), True)], new("IfcPlane", frame((0, 0.0, 0), (0, -1, 0), (1, 0, 0))), True)
        top = new("IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", [oe(c1, True)]), True)], new("IfcPlane", frame((0, 0.6, 0), (0, 1, 0), (1, 0, 0))), True)
        brep = new("IfcAdvancedBrep", new("IfcClosedShell", [side, bot, top]))
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [brep])])
        new("IfcMember", f"01{tag[:10]:<10}0000000000", None, tag, None, None, new("IfcLocalPlacement", None, frame((0, 0, 0), (0, 0, 1), (1, 0, 0))), shape, None, None)
        tx.publish()
        p = tmp_path / f"r4_{tag}.ifc"
        model.save(str(p))
        model.close()
        return p

    bad_cases = [
        (
            "weighted_cross",
            4,
            [5, 5],
            [0.0, 1.0],
            [(0.3, 0.0, 0.0), (0.3, 0.0001, 0.0), (-1.0, 0.0002, 0.0), (0.3, 0.0003, 0.0), (0.3, 0.6, 0.0)],
            [1e-42, 1e-28, 1e-14, 1.0, 1.0],
        ),
        (
            "ulp_cross",
            3,
            [4, 3, 4],
            [0.5000000000000001, 0.5000000000000002, 1.0],
            [(0.3, 0.0, 0.0), (-0.4, -0.2, 0.0), (-0.4, -0.1, 0.0), (0.3, 1e-10, 0.0), (0.3, 0.2, 0.0), (0.3, 0.4, 0.0), (0.3, 0.6, 0.0)],
            None,
        ),
    ]
    for tag, deg, mults, knots, pts, weights in bad_cases:
        p = build_band(tag, deg, mults, knots, pts, weights)
        with slopifc.open(str(p)) as m:
            with pytest.raises(slopifc.GeometryError) as exc_info:
                m.prepare_geometry(GeometryOptions(diagnostics="strict", diagnostic_capacity=99, curve_quality=CurveQuality(0.0005, 0.25, 4096)))
            assert any(r["detail"] == "invalid_attribute" for r in exc_info.value.report["records"]), tag
