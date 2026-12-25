"""Regression tests for Wave 6 Advanced B-rep fixes (#337, #338)."""

from __future__ import annotations

import math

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
            GeometryOptions(diagnostics="strict", diagnostic_capacity=99)
        )
        assert g.report["records"] == []
        row = {
            int(g.entities.express_ids[int(e)]): i
            for i, e in enumerate(g.instances.entity_indices)
        }
        for member in m_valid.by_type("IfcMember"):
            assert member.id in row, f"member {member.Name} not drawn"
            mesh = g.instance_mesh(row[member.id], world_coordinates=False)
            _assert_watertight_manifold(mesh)
            vol = _mesh_volume(mesh)
            d = float(member.Name)
            exp = expected_volume(plans[d])
            assert abs(vol - exp) / exp < 1e-3, (
                f"d={d}: got {vol:.4f}, expected {exp:.4f}"
            )

    # Negative control: off-surface edge near the neck must still fail closed.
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
                [wedge(plans[0.9 - 1e-3], perturb_edge0_z=0.05)],
            )
        ],
    )
    bad_member = new(
        "IfcMember",
        slopifc.generate_global_id(bytes([99] * 16)),
        None,
        "off-surface",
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
    bad_path = tmp_path / "near-the-neck-bad.ifc"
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
        assert ("invalid_geometry", "invalid_attribute") in reasons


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
