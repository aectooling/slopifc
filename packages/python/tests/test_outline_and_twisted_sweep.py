"""Regression tests for Wave 5 PR S (#323 and #280)."""

from __future__ import annotations

import math
from collections import Counter
from types import SimpleNamespace

import numpy as np
import pytest

import slopifc
from slopifc import CurveQuality, Enumeration as E, GeometryOptions, Ref

CURTAIN_RING = [
    (0.05521843, -0.02861594),
    (0.24473626, -0.01872597),
    (0.43288963, 0.03138089),
    (0.45251863, 0.01810403),
    (0.45947561, -0.00026982),
    (0.46646374, -0.01872597),
    (0.90704703, -0.03620755),
    (1.10227839, 0.03523884),
    (1.1428824, -0.03620755),
    (1.22657702, -0.03241055),
    (1.37288331, 0.02034225),
    (1.37984283, -0.00024404),
    (1.38682842, -0.02090735),
    (1.39389416, -0.03620755),
    (1.36723526, 0.03620755),
    (1.1010471, 0.03620755),
    (0.43170645, 0.03241055),
]


def _polygon_area(ring: list[tuple[float, float]]) -> float:
    return (
        sum(
            ring[i][0] * ring[(i + 1) % len(ring)][1]
            - ring[(i + 1) % len(ring)][0] * ring[i][1]
            for i in range(len(ring))
        )
        * 0.5
    )


def _mesh_volume_and_watertight(mesh) -> tuple[float, bool]:
    verts = np.asarray(mesh.vertices, dtype=float)
    tris = np.asarray(mesh.triangles, dtype=np.int64)
    corners = verts[tris]
    volume = float(np.linalg.det(corners - corners[0, 0]).sum() / 6.0)
    directed = Counter()
    for a, b, c in tris:
        directed[(int(a), int(b))] += 1
        directed[(int(b), int(c))] += 1
        directed[(int(c), int(a))] += 1
    watertight = all(
        count == 1 and directed.get((v, u), 0) == 1 for (u, v), count in directed.items()
    )
    return volume, watertight


def _prepare_extrude(tmp_path, name: str, ring: list[tuple[float, float]], depth: float = 2.8):
    path = tmp_path / f"{name}.ifc"
    with slopifc.create("IFC4") as model:
        ids = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            points = [new("IfcCartesianPoint", list(p)) for p in ring]
            profile = new(
                "IfcArbitraryClosedProfileDef",
                E("AREA"),
                None,
                new("IfcPolyline", [*points, points[0]]),
            )
            solid = new(
                "IfcExtrudedAreaSolid",
                profile,
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                depth,
            )
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(ids.body_context),
                        "Body",
                        "SweptSolid",
                        [solid],
                    )
                ],
            )
            place = new(
                "IfcLocalPlacement",
                None,
                new(
                    "IfcAxis2Placement3D",
                    new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
                    None,
                    None,
                ),
            )
            cloth = new(
                "IfcCovering",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                None,
                place,
                shape,
                None,
                None,
            )
            new(
                "IfcRelContainedInSpatialStructure",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                [cloth],
                Ref(ids.storey),
            )
        model.save(path)
    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=5)
        )
        if len(g.instances):
            mesh = g.instance_mesh(0)
            vol, watertight = _mesh_volume_and_watertight(mesh)
            return "drawn", vol, watertight, len(mesh.vertices), len(mesh.triangles)
        return g.report["records"][0]["detail"], 0.0, False, 0, 0


def test_curtain_wave_outline_with_two_almost_flat_corners_323(tmp_path):
    """Exact #323 reproducer: 17-point wave, single-point removals, scales, and 3-decimal negative control."""
    expected_vol = abs(_polygon_area(CURTAIN_RING)) * 2.8

    status, vol, watertight, nv, nt = _prepare_extrude(tmp_path, "exact17", CURTAIN_RING)
    assert status == "drawn"
    assert watertight
    assert nv == 34 and nt == 64
    assert math.isclose(vol, expected_vol, rel_tol=1e-5)

    # Single-point removals of either almost-flat corner (4 or 11) and non-crossing neighbors still draw.
    for k in (0, 3, 4, 5, 10, 11, 12):
        reduced = CURTAIN_RING[:k] + CURTAIN_RING[k + 1 :]
        st, v, wt, _, _ = _prepare_extrude(tmp_path, f"drop_{k}", reduced)
        assert st == "drawn"
        assert wt
        assert math.isclose(v, abs(_polygon_area(reduced)) * 2.8, rel_tol=1e-5)

    # Inch-scaled and power-of-2 scaled (exact mantissa preservation) rings also draw cleanly.
    for label, scale in (("inch", 1.0 / 0.0254), ("pow2_64", 64.0), ("pow2_inv64", 1.0 / 64.0)):
        scaled = [(x * scale, y * scale) for x, y in CURTAIN_RING]
        st, v, wt, _, _ = _prepare_extrude(tmp_path, label, scaled, depth=2.8 * scale)
        assert st == "drawn"
        assert wt
        assert math.isclose(v, expected_vol * (scale**3), rel_tol=1e-5)

    # Rounding to 3 decimals genuinely crosses itself and must stay rejected as self_intersecting_loop.
    rounded3 = [(round(x, 3), round(y, 3)) for x, y in CURTAIN_RING]
    st, _, _, _, _ = _prepare_extrude(tmp_path, "round3", rounded3)
    assert st == "self_intersecting_loop"

    # Rounding to 4..7 decimals draws cleanly.
    for dec in (4, 5, 6, 7):
        rounded = [(round(x, dec), round(y, dec)) for x, y in CURTAIN_RING]
        st, _, wt, _, _ = _prepare_extrude(tmp_path, f"round{dec}", rounded)
        assert st == "drawn"
        assert wt


@pytest.mark.parametrize("degrees", [20.0, -20.0])
@pytest.mark.parametrize("pieces,expected_tris", [(4, 260), (12, 196), (36, 292)])
def test_twisted_surface_curve_sweep_volume_accuracy_280(tmp_path, degrees, pieces, expected_tris):
    """Exact #280 reproducer: 5 m x 80 mm x 50 mm bar twisting +/-20 deg with alternating diagonals."""
    long, wide, thick = 5.0, 0.08, 0.05
    expected_vol = long * wide * thick
    path = tmp_path / f"lath_{degrees}_{pieces}.ifc"

    with slopifc.create("IFC4") as model:
        ids = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda name, *a: Ref(tx.create_typed(name, a))
            point = lambda *p: new("IfcCartesianPoint", [round(v, 9) for v in p])

            def turned(k: int, y: float, z: float):
                a = math.radians(degrees * k / pieces)
                return (
                    long * k / pieces,
                    round(y * math.cos(a) - z * math.sin(a), 9),
                    round(y * math.sin(a) + z * math.cos(a), 9),
                )

            curve = new(
                "IfcBSplineCurveWithKnots",
                1,
                [point(*turned(k, 0.0, 0.0)) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [float(k) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
            )
            rows = [
                [point(*turned(k, y, 0.0)) for y in (wide / 2, -wide / 2)]
                for k in range(pieces + 1)
            ]
            surface = new(
                "IfcBSplineSurfaceWithKnots",
                1,
                1,
                rows,
                E("UNSPECIFIED"),
                False,
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [2, 2],
                [float(k) for k in range(pieces + 1)],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            )
            item = new(
                "IfcSurfaceCurveSweptAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, thick, wide),
                None,
                curve,
                None,
                None,
                surface,
            )
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(ids.body_context),
                        "Body",
                        "AdvancedSweptSolid",
                        [item],
                    )
                ],
            )
            place = new(
                "IfcLocalPlacement",
                None,
                new(
                    "IfcAxis2Placement3D",
                    new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
                    None,
                    None,
                ),
            )
            member = new(
                "IfcMember",
                slopifc.generate_global_id(),
                None,
                "Lath",
                None,
                None,
                place,
                shape,
                None,
                None,
            )
            new(
                "IfcRelContainedInSpatialStructure",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                [member],
                Ref(ids.storey),
            )
        model.save(path)

    with slopifc.open(path) as file:
        mesh = file.prepare_geometry().instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight
        assert len(mesh.triangles) == expected_tris
        rel_err = abs(vol / expected_vol - 1.0)
        assert rel_err < (0.0002 if pieces == 12 else 0.00005), f"rel_err={rel_err:.6%}"


@pytest.mark.parametrize("sign", [1.0, -1.0])
def test_twisted_cant_sectioned_solid_volume_accuracy_280(tmp_path, sign):
    """IfcSectionedSolidHorizontal along a +/-20 deg cant-rolling alignment has <0.05% volume error."""
    long, wide, thick = 5.0, 1.0, 0.2
    expected_vol = long * wide * thick
    sin20 = sign * math.sin(math.radians(20.0))
    cos20 = math.cos(math.radians(20.0))
    lift = 0.5 * sin20
    slope = lift / long
    path = tmp_path / f"cant_twist_{int(sign)}.ifc"

    text = (
        "ISO-10303-21;\nHEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [Alignment-basedReferenceView]'),'2;1');\n"
        "FILE_NAME('cant.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n"
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n"
        "#3=IFCUNITASSIGNMENT((#1,#2));\n"
        "#4=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);\n"
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n"
        "#7=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#6),#3);\n"
        "#10=IFCCARTESIANPOINT((0.,0.));\n"
        "#11=IFCAXIS2PLACEMENT2D(#10,$);\n"
        "#12=IFCDIRECTION((1.,0.));\n"
        "#13=IFCVECTOR(#12,1.);\n"
        "#14=IFCLINE(#10,#13);\n"
        "#15=IFCCURVESEGMENT(.CONTINUOUS.,#11,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#14);\n"
        "#16=IFCCOMPOSITECURVE((#15),.F.);\n"
        "#17=IFCGRADIENTCURVE((#15),.F.,#16,$);\n"
        f"#18=IFCDIRECTION((1.,{slope:.15f},0.));\n"
        "#19=IFCDIRECTION((0.,0.,1.));\n"
        "#20=IFCAXIS2PLACEMENT3D(#4,#19,#18);\n"
        "#21=IFCCURVESEGMENT(.CONTINUOUS.,#20,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        f"#22=IFCCARTESIANPOINT((5.,{lift:.15f},0.));\n"
        f"#23=IFCDIRECTION((0.,{sin20:.15f},{cos20:.15f}));\n"
        "#24=IFCDIRECTION((1.,0.,0.));\n"
        "#25=IFCAXIS2PLACEMENT3D(#22,#23,#24);\n"
        "#26=IFCCURVESEGMENT(.DISCONTINUOUS.,#25,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        "#27=IFCSEGMENTEDREFERENCECURVE((#21,#26),.F.,#17,$);\n"
        "#28=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#27);\n"
        "#29=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#27);\n"
        "#30=IFCAXIS2PLACEMENTLINEAR(#28,$,$);\n"
        "#31=IFCAXIS2PLACEMENTLINEAR(#29,$,$);\n"
        f"#32=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{wide},{thick});\n"
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,(#32,#32),(#30,#31));\n"
        "#34=IFCSHAPEREPRESENTATION(#6,'Body','AdvancedSweptSolid',(#33));\n"
        "#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));\n"
        "#36=IFCLOCALPLACEMENT($,#5);\n"
        "#37=IFCBUILDINGELEMENTPROXY('0000000000000000000002',$,'Road',$,$,#36,#35,$,$);\n"
        "#38=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#7,(#37));\n"
        "ENDSEC;\nEND-ISO-10303-21;\n"
    )
    path.write_text(text, encoding="utf-8")

    with slopifc.open(path) as file:
        mesh = file.prepare_geometry(
            GeometryOptions(curve_quality=CurveQuality(chord_error_metres=5e-5))
        ).instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight
        assert len(mesh.triangles) == 2 * len(mesh.vertices) - 4
        assert abs(vol / expected_vol - 1.0) < 0.0005


def _count_non_adjacent_triangle_intersections(mesh) -> int:
    verts = np.asarray(mesh.vertices, dtype=float)
    tris = np.asarray(mesh.triangles, dtype=np.int64)
    corners = verts[tris]
    mins = corners.min(axis=1)
    maxs = corners.max(axis=1)
    eps = 1e-12

    def dot(a, b):
        # Batched 1x3 by 3x1 products keep np.dot's summation order near thresholds.
        return (a[:, None, :] @ b[:, :, None])[:, 0, 0]

    def seg_hits_tri(a, b, t0, t1, t2):
        e1 = t1 - t0
        e2 = t2 - t0
        d = b - a
        h = np.cross(d, e2)
        det = dot(e1, h)
        valid = np.abs(det) >= eps
        inv = np.divide(1.0, det, out=np.zeros_like(det), where=valid)
        s = a - t0
        u = dot(s, h) * inv
        q = np.cross(s, e1)
        v = dot(d, q) * inv
        t = dot(e2, q) * inv
        return (
            valid
            & (u >= -eps)
            & (u <= 1.0 + eps)
            & (v >= -eps)
            & (u + v <= 1.0 + eps)
            & (t > eps)
            & (t < 1.0 - eps)
        )

    spreads = maxs.max(axis=0) - mins.min(axis=0)
    axis = int(np.argmax(spreads))
    order = np.argsort(mins[:, axis], kind="mergesort")
    # Row i pairs with sorted positions [i + 1, stops[i]). Flatten these ranges
    # in bounded batches, even when every bounding box overlaps.
    stops = np.searchsorted(mins[order, axis], maxs[order, axis] + eps, side="right")
    counts = stops - np.arange(1, len(tris) + 1)
    pair_ends = np.cumsum(counts, dtype=np.int64)
    batch_size = 16_384
    hits = 0
    for start in range(0, pair_ends[-1], batch_size):
        pairs = np.arange(start, min(start + batch_size, pair_ends[-1]))
        rows = np.searchsorted(pair_ends, pairs, side="right")
        # Count back from each row's exclusive stop by the remaining pairs.
        cols = stops[rows] - (pair_ends[rows] - pairs)
        i, j = order[rows], order[cols]
        overlap = np.all(maxs[i] >= mins[j] - eps, axis=1)
        overlap &= np.all(maxs[j] >= mins[i] - eps, axis=1)
        i, j = i[overlap], j[overlap]
        adjacent = (tris[i, :, None] == tris[j, None, :]).any(axis=(1, 2))
        p0, p1, p2 = corners[i[~adjacent]].transpose(1, 0, 2)
        q0, q1, q2 = corners[j[~adjacent]].transpose(1, 0, 2)
        hits += np.count_nonzero(
            seg_hits_tri(p0, p1, q0, q1, q2)
            | seg_hits_tri(p1, p2, q0, q1, q2)
            | seg_hits_tri(p2, p0, q0, q1, q2)
            | seg_hits_tri(q0, q1, p0, p1, p2)
            | seg_hits_tri(q1, q2, p0, p1, p2)
            | seg_hits_tri(q2, q0, p0, p1, p2)
        )
    return int(hits)


def test_triangle_intersections_exclude_shared_vertex_indices():
    # The vertical edge pierces the first triangle. Only the vertex ID changes.
    vertices = [(0, 0, 0), (1, 0, 0), (0, 1, 0), (0.25, 0.25, -1), (0.25, 0.25, 1), (0, 0, 0)]
    mesh = SimpleNamespace(vertices=vertices, triangles=[(0, 1, 2), (3, 4, 5)])
    assert _count_non_adjacent_triangle_intersections(mesh) == 1
    mesh.triangles[1] = (3, 4, 0)
    assert _count_non_adjacent_triangle_intersections(mesh) == 0


def _build_angle_sweep(tmp_path, name: str, angles: list[float], hollow_wall: float | None):
    long, wide, thick = 5.0, 0.08, 0.05
    pieces = len(angles) - 1
    path = tmp_path / f"{name}.ifc"
    with slopifc.create("IFC4") as model:
        ids = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            point = lambda *p: new("IfcCartesianPoint", [round(v, 9) for v in p])

            def turned(k: int, y: float, z: float):
                a = math.radians(angles[k])
                return (
                    long * k / pieces,
                    round(y * math.cos(a) - z * math.sin(a), 9),
                    round(y * math.sin(a) + z * math.cos(a), 9),
                )

            curve = new(
                "IfcBSplineCurveWithKnots",
                1,
                [point(*turned(k, 0.0, 0.0)) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [float(k) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
            )
            rows = [
                [point(*turned(k, y, 0.0)) for y in (wide / 2, -wide / 2)]
                for k in range(pieces + 1)
            ]
            surface = new(
                "IfcBSplineSurfaceWithKnots",
                1,
                1,
                rows,
                E("UNSPECIFIED"),
                False,
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [2, 2],
                [float(k) for k in range(pieces + 1)],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            )
            if hollow_wall is None:
                profile = new("IfcRectangleProfileDef", E("AREA"), None, None, thick, wide)
                area = wide * thick
            else:
                profile = new(
                    "IfcRectangleHollowProfileDef",
                    E("AREA"),
                    None,
                    None,
                    thick,
                    wide,
                    hollow_wall,
                    None,
                    None,
                )
                area = wide * thick - (wide - 2 * hollow_wall) * (thick - 2 * hollow_wall)
            item = new("IfcSurfaceCurveSweptAreaSolid", profile, None, curve, None, None, surface)
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(ids.body_context),
                        "Body",
                        "AdvancedSweptSolid",
                        [item],
                    )
                ],
            )
            place = new(
                "IfcLocalPlacement",
                None,
                new(
                    "IfcAxis2Placement3D",
                    new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
                    None,
                    None,
                ),
            )
            member = new(
                "IfcMember",
                slopifc.generate_global_id(),
                None,
                "Lath",
                None,
                None,
                place,
                shape,
                None,
                None,
            )
            new(
                "IfcRelContainedInSpatialStructure",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                [member],
                Ref(ids.storey),
            )
        model.save(path)
    with slopifc.open(path) as file:
        mesh = file.prepare_geometry().instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        hits = _count_non_adjacent_triangle_intersections(mesh)
        return vol, long * area, watertight, hits, len(mesh.triangles)


@pytest.mark.parametrize("degrees", [-20.0, 20.0])
def test_hollow_twisted_sweep_has_zero_wall_intersections_280(tmp_path, degrees):
    """0.3 mm hollow bar twisting +/-20 deg over 36 pieces has zero inner/outer wall crossings."""
    angles = [degrees * k / 36.0 for k in range(37)]
    vol, expected_vol, watertight, hits, _ = _build_angle_sweep(
        tmp_path, f"hollow_03mm_{int(degrees)}", angles, hollow_wall=0.0003
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0001


@pytest.mark.parametrize("hollow_wall", [None, 0.001])
def test_reversing_twist_does_not_amplify_volume_error_280(tmp_path, hollow_wall):
    """Reversing twist (0, 1, 0 deg) cancels fold bias on both solid and 1 mm hollow rectangles."""
    label = "solid" if hollow_wall is None else "hollow1mm"
    vol, expected_vol, watertight, hits, _ = _build_angle_sweep(
        tmp_path, f"reversing_{label}", [0.0, 1.0, 0.0], hollow_wall=hollow_wall
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0002


@pytest.mark.parametrize("sign", [1.0, -1.0])
def test_hollow_cant_sectioned_solid_renders_without_crossings_280(tmp_path, sign):
    """Hollow IfcSectionedSolidHorizontal (1.0 x 0.2 m, 0.01 m wall, +/-20 deg cant) renders cleanly."""
    long, wide, thick, wall = 5.0, 1.0, 0.2, 0.01
    expected_vol = long * (wide * thick - (wide - 2 * wall) * (thick - 2 * wall))
    sin20 = sign * math.sin(math.radians(20.0))
    cos20 = math.cos(math.radians(20.0))
    lift = 0.5 * sin20
    slope = lift / long
    path = tmp_path / f"cant_hollow_{int(sign)}.ifc"

    text = (
        "ISO-10303-21;\nHEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [Alignment-basedReferenceView]'),'2;1');\n"
        "FILE_NAME('cant.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n"
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n"
        "#3=IFCUNITASSIGNMENT((#1,#2));\n"
        "#4=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);\n"
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n"
        "#7=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#6),#3);\n"
        "#10=IFCCARTESIANPOINT((0.,0.));\n"
        "#11=IFCAXIS2PLACEMENT2D(#10,$);\n"
        "#12=IFCDIRECTION((1.,0.));\n"
        "#13=IFCVECTOR(#12,1.);\n"
        "#14=IFCLINE(#10,#13);\n"
        "#15=IFCCURVESEGMENT(.CONTINUOUS.,#11,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#14);\n"
        "#16=IFCCOMPOSITECURVE((#15),.F.);\n"
        "#17=IFCGRADIENTCURVE((#15),.F.,#16,$);\n"
        f"#18=IFCDIRECTION((1.,{slope:.15f},0.));\n"
        "#19=IFCDIRECTION((0.,0.,1.));\n"
        "#20=IFCAXIS2PLACEMENT3D(#4,#19,#18);\n"
        "#21=IFCCURVESEGMENT(.CONTINUOUS.,#20,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        f"#22=IFCCARTESIANPOINT((5.,{lift:.15f},0.));\n"
        f"#23=IFCDIRECTION((0.,{sin20:.15f},{cos20:.15f}));\n"
        "#24=IFCDIRECTION((1.,0.,0.));\n"
        "#25=IFCAXIS2PLACEMENT3D(#22,#23,#24);\n"
        "#26=IFCCURVESEGMENT(.DISCONTINUOUS.,#25,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        "#27=IFCSEGMENTEDREFERENCECURVE((#21,#26),.F.,#17,$);\n"
        "#28=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#27);\n"
        "#29=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#27);\n"
        "#30=IFCAXIS2PLACEMENTLINEAR(#28,$,$);\n"
        "#31=IFCAXIS2PLACEMENTLINEAR(#29,$,$);\n"
        f"#32=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,{wide},{thick},{wall},$,$);\n"
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,(#32,#32),(#30,#31));\n"
        "#34=IFCSHAPEREPRESENTATION(#6,'Body','AdvancedSweptSolid',(#33));\n"
        "#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));\n"
        "#36=IFCLOCALPLACEMENT($,#5);\n"
        "#37=IFCBUILDINGELEMENTPROXY('0000000000000000000002',$,'Road',$,$,#36,#35,$,$);\n"
        "#38=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#7,(#37));\n"
        "ENDSEC;\nEND-ISO-10303-21;\n"
    )
    path.write_text(text, encoding="utf-8")

    with slopifc.open(path) as file:
        geom = file.prepare_geometry(
            GeometryOptions(
                curve_quality=CurveQuality(chord_error_metres=5e-5),
                diagnostics="best_effort",
                diagnostic_capacity=5,
            )
        )
        assert len(geom.instances) == 1
        mesh = geom.instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight
        assert len(mesh.vertices) == 136
        assert len(mesh.triangles) == 272
        assert _count_non_adjacent_triangle_intersections(mesh) == 0
        assert abs(vol / expected_vol - 1.0) < 0.0002


def _build_profile_sweep(
    tmp_path,
    name: str,
    stations_x: list[float],
    angles: list[float],
    outer_pts: list[tuple[float, float]],
    hole_rings: list[list[tuple[float, float]]],
):
    wide = 0.08
    pieces = len(angles) - 1
    path = tmp_path / f"{name}.ifc"
    with slopifc.create("IFC4") as model:
        ids = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            point = lambda *p: new("IfcCartesianPoint", [round(v, 9) for v in p])

            def poly(pts):
                ps = [new("IfcCartesianPoint", list(p)) for p in pts]
                return new("IfcPolyline", [*ps, ps[0]])

            def turned(k: int, y: float, z: float):
                a = math.radians(angles[k])
                return (
                    stations_x[k],
                    round(y * math.cos(a) - z * math.sin(a), 9),
                    round(y * math.sin(a) + z * math.cos(a), 9),
                )

            curve = new(
                "IfcBSplineCurveWithKnots",
                1,
                [point(*turned(k, 0.0, 0.0)) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [float(k) for k in range(pieces + 1)],
                E("UNSPECIFIED"),
            )
            rows = [
                [point(*turned(k, y, 0.0)) for y in (wide / 2, -wide / 2)]
                for k in range(pieces + 1)
            ]
            surface = new(
                "IfcBSplineSurfaceWithKnots",
                1,
                1,
                rows,
                E("UNSPECIFIED"),
                False,
                False,
                False,
                [2, *[1] * (pieces - 1), 2],
                [2, 2],
                [float(k) for k in range(pieces + 1)],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            )
            if hole_rings:
                profile = new(
                    "IfcArbitraryProfileDefWithVoids",
                    E("AREA"),
                    None,
                    poly(outer_pts),
                    [poly(h) for h in hole_rings],
                )
            else:
                profile = new("IfcArbitraryClosedProfileDef", E("AREA"), None, poly(outer_pts))
            item = new("IfcSurfaceCurveSweptAreaSolid", profile, None, curve, None, None, surface)
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(ids.body_context),
                        "Body",
                        "AdvancedSweptSolid",
                        [item],
                    )
                ],
            )
            place = new(
                "IfcLocalPlacement",
                None,
                new(
                    "IfcAxis2Placement3D",
                    new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
                    None,
                    None,
                ),
            )
            member = new(
                "IfcMember",
                slopifc.generate_global_id(),
                None,
                "Member",
                None,
                None,
                place,
                shape,
                None,
                None,
            )
            new(
                "IfcRelContainedInSpatialStructure",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                [member],
                Ref(ids.storey),
            )
        model.save(path)

    area = abs(_polygon_area(outer_pts)) - sum(abs(_polygon_area(h)) for h in hole_rings)
    expected_vol = (stations_x[-1] - stations_x[0]) * area
    with slopifc.open(path) as file:
        mesh = file.prepare_geometry().instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        hits = _count_non_adjacent_triangle_intersections(mesh)
        return vol, expected_vol, watertight, hits


@pytest.mark.parametrize("pieces", [18, 36])
@pytest.mark.parametrize("degrees", [-20.0, 20.0])
@pytest.mark.parametrize("web", [0.0003, 0.0001])
def test_multihole_thin_web_twisted_sweep_zero_crossings_and_accurate_volume_280(
    tmp_path, pieces, degrees, web
):
    """Two-void bar with 0.3 mm / 0.1 mm central web twisting +/-20 deg over 18 or 36 pieces has 0 crossings and <0.05% error."""
    stations_x = [5.0 * k / pieces for k in range(pieces + 1)]
    angles = [degrees * k / pieces for k in range(pieces + 1)]
    outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    half_web = web / 2.0
    h1 = [(-0.0247, -0.0397), (-half_web, -0.0397), (-half_web, 0.0397), (-0.0247, 0.0397)]
    h2 = [(half_web, -0.0397), (0.0247, -0.0397), (0.0247, 0.0397), (half_web, 0.0397)]
    vol, expected_vol, watertight, hits = _build_profile_sweep(
        tmp_path, f"twin_{pieces}_{int(degrees)}_{web}", stations_x, angles, outer, [h1, h2]
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0005


@pytest.mark.parametrize("sign", [1.0, -1.0])
@pytest.mark.parametrize("as_void", [False, True])
def test_acute_needle_triangle_twisted_sweep_zero_crossings_280(tmp_path, sign, as_void):
    """Razor-sharp triangular solid and triangular void twisting [0, +/-1, +/-2] deg have 0 self-intersections."""
    needle = [(-0.00005, -0.03), (0.00005, -0.03), (0.0, 0.03)]
    if as_void:
        outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
        holes = [needle]
    else:
        outer = needle
        holes = []
    vol, expected_vol, watertight, hits = _build_profile_sweep(
        tmp_path,
        f"acute_{int(sign)}_{int(as_void)}",
        [0.0, 2.5, 5.0],
        [0.0, sign * 1.0, sign * 2.0],
        outer,
        holes,
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0005


def _step_profile_with_voids(
    outer: list[tuple[float, float]],
    holes: list[list[tuple[float, float]]],
    start_id: int,
    profile_id: int,
) -> str:
    lines: list[str] = []
    next_id = start_id

    def emit_ring(pts: list[tuple[float, float]]) -> int:
        nonlocal next_id
        pids: list[str] = []
        for x, y in pts:
            lines.append(f"#{next_id}=IFCCARTESIANPOINT(({x:.15f},{y:.15f}));")
            pids.append(f"#{next_id}")
            next_id += 1
        pids.append(pids[0])
        poly_id = next_id
        next_id += 1
        lines.append(f"#{poly_id}=IFCPOLYLINE(({','.join(pids)}));")
        return poly_id

    outer_id = emit_ring(outer)
    hole_ids = [f"#{emit_ring(h)}" for h in holes]
    lines.append(
        f"#{profile_id}=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#{outer_id},({','.join(hole_ids)}));"
    )
    return "\n".join(lines) + "\n"


def _write_cant_ifc(
    path,
    sign: float,
    profile_lines: str,
    station_lines: str,
    section_entity: str,
) -> None:
    long = 5.0
    sin20 = sign * math.sin(math.radians(20.0))
    cos20 = math.cos(math.radians(20.0))
    lift = 0.5 * sin20
    slope = lift / long
    text = (
        "ISO-10303-21;\nHEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [Alignment-basedReferenceView]'),'2;1');\n"
        "FILE_NAME('cant.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n"
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n"
        "#3=IFCUNITASSIGNMENT((#1,#2));\n"
        "#4=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);\n"
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n"
        "#7=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#6),#3);\n"
        "#10=IFCCARTESIANPOINT((0.,0.));\n"
        "#11=IFCAXIS2PLACEMENT2D(#10,$);\n"
        "#12=IFCDIRECTION((1.,0.));\n"
        "#13=IFCVECTOR(#12,1.);\n"
        "#14=IFCLINE(#10,#13);\n"
        "#15=IFCCURVESEGMENT(.CONTINUOUS.,#11,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#14);\n"
        "#16=IFCCOMPOSITECURVE((#15),.F.);\n"
        "#17=IFCGRADIENTCURVE((#15),.F.,#16,$);\n"
        f"#18=IFCDIRECTION((1.,{slope:.15f},0.));\n"
        "#19=IFCDIRECTION((0.,0.,1.));\n"
        "#20=IFCAXIS2PLACEMENT3D(#4,#19,#18);\n"
        "#21=IFCCURVESEGMENT(.CONTINUOUS.,#20,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        f"#22=IFCCARTESIANPOINT((5.,{lift:.15f},0.));\n"
        f"#23=IFCDIRECTION((0.,{sin20:.15f},{cos20:.15f}));\n"
        "#24=IFCDIRECTION((1.,0.,0.));\n"
        "#25=IFCAXIS2PLACEMENT3D(#22,#23,#24);\n"
        "#26=IFCCURVESEGMENT(.DISCONTINUOUS.,#25,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        "#27=IFCSEGMENTEDREFERENCECURVE((#21,#26),.F.,#17,$);\n"
        f"{profile_lines}"
        f"{station_lines}"
        f"{section_entity}"
        "#34=IFCSHAPEREPRESENTATION(#6,'Body','AdvancedSweptSolid',(#33));\n"
        "#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));\n"
        "#36=IFCLOCALPLACEMENT($,#5);\n"
        "#37=IFCBUILDINGELEMENTPROXY('0000000000000000000002',$,'Road',$,$,#36,#35,$,$);\n"
        "#38=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#7,(#37));\n"
        "ENDSEC;\nEND-ISO-10303-21;\n"
    )
    path.write_text(text, encoding="utf-8")


@pytest.mark.parametrize("sign", [-1.0, 1.0])
def test_multihole_cant_sectioned_solid_accurate_volume_and_zero_crossings_280(tmp_path, sign):
    """Two-void 0.3 mm central-web IfcSectionedSolidHorizontal at +/-20 deg cant has 0 crossings and no fold amplification."""
    w = 0.0003
    half_w = w / 2.0
    # 1.0 x 0.2 m deck profile with 0.3 mm central web at 0.05 mm chord -> < 0.05% error.
    deck_outer = [(-0.5, -0.1), (0.5, -0.1), (0.5, 0.1), (-0.5, 0.1)]
    deck_holes = [
        [(-0.49, -0.09), (-half_w, -0.09), (-half_w, 0.09), (-0.49, 0.09)],
        [(half_w, -0.09), (0.49, -0.09), (0.49, 0.09), (half_w, 0.09)],
    ]
    deck_path = tmp_path / f"cant_deck_twin_{int(sign)}.ifc"
    station_lines = (
        "#28=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#27);\n"
        "#29=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#27);\n"
        "#30=IFCAXIS2PLACEMENTLINEAR(#28,$,$);\n"
        "#31=IFCAXIS2PLACEMENTLINEAR(#29,$,$);\n"
    )
    _write_cant_ifc(
        deck_path,
        sign,
        _step_profile_with_voids(deck_outer, deck_holes, 100, 32),
        station_lines,
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,(#32,#32),(#30,#31));\n",
    )
    deck_expected = 5.0 * (
        abs(_polygon_area(deck_outer)) - sum(abs(_polygon_area(h)) for h in deck_holes)
    )
    with slopifc.open(deck_path) as file:
        geom = file.prepare_geometry(
            GeometryOptions(curve_quality=CurveQuality(chord_error_metres=5e-5))
        )
        assert len(geom.instances) == 1
        mesh = geom.instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight
        assert _count_non_adjacent_triangle_intersections(mesh) == 0
        assert abs(vol / deck_expected - 1.0) < 0.0005

    # Compact 80 x 50 mm two-void 0.3 mm web profile at 0.05 mm chord (4 coarse spans) and 0.01 mm chord.
    bar_outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    bar_holes = [
        [(-0.0247, -0.0397), (-half_w, -0.0397), (-half_w, 0.0397), (-0.0247, 0.0397)],
        [(half_w, -0.0397), (0.0247, -0.0397), (0.0247, 0.0397), (half_w, 0.0397)],
    ]
    bar_path = tmp_path / f"cant_bar_twin_{int(sign)}.ifc"
    _write_cant_ifc(
        bar_path,
        sign,
        _step_profile_with_voids(bar_outer, bar_holes, 100, 32),
        station_lines,
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,(#32,#32),(#30,#31));\n",
    )
    bar_expected = 5.0 * (
        abs(_polygon_area(bar_outer)) - sum(abs(_polygon_area(h)) for h in bar_holes)
    )
    for chord, tol in [(5e-5, 0.0015), (1e-5, 0.0002)]:
        with slopifc.open(bar_path) as file:
            geom = file.prepare_geometry(
                GeometryOptions(curve_quality=CurveQuality(chord_error_metres=chord))
            )
            assert len(geom.instances) == 1
            mesh = geom.instance_mesh(0)
            vol, watertight = _mesh_volume_and_watertight(mesh)
            assert watertight
            assert _count_non_adjacent_triangle_intersections(mesh) == 0
            assert abs(vol / bar_expected - 1.0) < tol


@pytest.mark.parametrize("sign", [1.0, -1.0])
def test_sectioned_solid_bisection_respects_max_vertices_with_fans_280(tmp_path, sign):
    """255-station x 256-vertex cant with 0.04 mm central web and trailing fan span stays <= 65,536 vertices."""
    n_outer = 248
    n_stations = 255
    outer = [
        (0.06 * math.cos(i * 2.0 * math.pi / n_outer), 0.06 * math.sin(i * 2.0 * math.pi / n_outer))
        for i in range(n_outer)
    ]
    last_outer = list(outer)
    last_outer[0] = (0.060001, 0.0)
    half_w = 0.00004 / 2.0
    holes = [
        [(-0.0247, -0.0397), (-half_w, -0.0397), (-half_w, 0.0397), (-0.0247, 0.0397)],
        [(half_w, -0.0397), (0.0247, -0.0397), (0.0247, 0.0397), (half_w, 0.0397)],
    ]
    profile_lines = _step_profile_with_voids(outer, holes, 100, 32) + _step_profile_with_voids(
        last_outer, holes, 1000, 39
    )
    station_lines_list: list[str] = []
    placement_ids: list[str] = []
    for i in range(n_stations):
        eid = 2000 + 2 * i
        dist = 5.0 * i / (n_stations - 1)
        station_lines_list.append(
            f"#{eid}=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE({dist:.15f}),$,$,$,#27);"
        )
        station_lines_list.append(f"#{eid + 1}=IFCAXIS2PLACEMENTLINEAR(#{eid},$,$);")
        placement_ids.append(f"#{eid + 1}")
    profile_refs = ",".join(["#32"] * (n_stations - 1) + ["#39"])
    section_entity = (
        f"#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,({profile_refs}),({','.join(placement_ids)}));\n"
    )
    path = tmp_path / f"mix_cap_{int(sign)}.ifc"
    _write_cant_ifc(path, sign, profile_lines, "\n".join(station_lines_list) + "\n", section_entity)

    with slopifc.open(path) as file:
        geom = file.prepare_geometry(
            GeometryOptions(curve_quality=CurveQuality(chord_error_metres=5e-5))
        )
        assert len(geom.instances) == 1
        mesh = geom.instance_mesh(0)
        assert len(mesh.vertices) <= 65536
        tris = np.asarray(mesh.triangles, dtype=np.int64)
        assert int(np.max(tris)) < len(mesh.vertices)
        _, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight


@pytest.mark.parametrize("web,first_deg", [(0.0003, 0.3), (0.0001, 0.1)])
@pytest.mark.parametrize("sign", [1.0, -1.0])
def test_mixed_unsplit_and_bisected_spans_stay_balanced_280(tmp_path, web, first_deg, sign):
    """Mixed sweep (1.25 m @ +/-0.3 or 0.1 deg unsplit span + 18 bisected spans to 5 m @ +/-20 deg) avoids volume bias."""
    outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    half_web = web / 2.0
    h1 = [(-0.0247, -0.0397), (-half_web, -0.0397), (-half_web, 0.0397), (-0.0247, 0.0397)]
    h2 = [(half_web, -0.0397), (0.0247, -0.0397), (0.0247, 0.0397), (half_web, 0.0397)]
    stations_x = [0.0] + [1.25 + 3.75 * k / 18.0 for k in range(19)]
    angles = [0.0] + [sign * (first_deg + (20.0 - first_deg) * k / 18.0) for k in range(19)]
    vol, expected_vol, watertight, hits = _build_profile_sweep(
        tmp_path, f"mixed_{web}_{int(sign)}", stations_x, angles, outer, [h1, h2]
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0002


@pytest.mark.parametrize("sign", [1.0, -1.0])
def test_mixed_cant_sectioned_solid_stays_balanced_280(tmp_path, sign):
    """IfcSectionedSolidHorizontal with an unsplit low-cant span followed by steeper bisected spans stays balanced."""
    w = 0.0003
    half_w = w / 2.0
    outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    holes = [
        [(-0.0247, -0.0397), (-half_w, -0.0397), (-half_w, 0.0397), (-0.0247, 0.0397)],
        [(half_w, -0.0397), (0.0247, -0.0397), (0.0247, 0.0397), (half_w, 0.0397)],
    ]
    # Segment 1: 0..1.25 m twisting gently to 0.3 deg (both_safe at coarse station).
    # Segment 2: 1.25..5.0 m twisting steeply from 0.3 deg to 20 deg (bisected spans).
    sin_a = sign * math.sin(math.radians(0.3))
    cos_a = math.cos(math.radians(0.3))
    sin_b = sign * math.sin(math.radians(20.0))
    cos_b = math.cos(math.radians(20.0))
    lift_a = 0.5 * sin_a
    lift_b = 0.5 * sin_b
    slope_a = lift_a / 1.25
    slope_b = (lift_b - lift_a) / 3.75
    path = tmp_path / f"mixed_cant_{int(sign)}.ifc"
    profile_lines = _step_profile_with_voids(outer, holes, 100, 32)
    text = (
        "ISO-10303-21;\nHEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [Alignment-basedReferenceView]'),'2;1');\n"
        "FILE_NAME('mixed_cant.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4X3_ADD2'));\nENDSEC;\nDATA;\n"
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n"
        "#3=IFCUNITASSIGNMENT((#1,#2));\n"
        "#4=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);\n"
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);\n"
        "#7=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#6),#3);\n"
        "#10=IFCCARTESIANPOINT((0.,0.));\n"
        "#11=IFCAXIS2PLACEMENT2D(#10,$);\n"
        "#12=IFCDIRECTION((1.,0.));\n"
        "#13=IFCVECTOR(#12,1.);\n"
        "#14=IFCLINE(#10,#13);\n"
        "#15=IFCCURVESEGMENT(.CONTINUOUS.,#11,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(10.),#14);\n"
        "#16=IFCCOMPOSITECURVE((#15),.F.);\n"
        "#17=IFCGRADIENTCURVE((#15),.F.,#16,$);\n"
        f"#18=IFCDIRECTION((1.,{slope_a:.15f},0.));\n"
        "#19=IFCDIRECTION((0.,0.,1.));\n"
        "#20=IFCAXIS2PLACEMENT3D(#4,#19,#18);\n"
        "#21=IFCCURVESEGMENT(.CONTINUOUS.,#20,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(1.25),#14);\n"
        f"#22=IFCCARTESIANPOINT((1.25,{lift_a:.15f},0.));\n"
        f"#23=IFCDIRECTION((0.,{sin_a:.15f},{cos_a:.15f}));\n"
        f"#24=IFCDIRECTION((1.,{slope_b:.15f},0.));\n"
        "#25=IFCAXIS2PLACEMENT3D(#22,#23,#24);\n"
        "#26=IFCCURVESEGMENT(.CONTINUOUS.,#25,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(3.75),#14);\n"
        f"#40=IFCCARTESIANPOINT((5.,{lift_b:.15f},0.));\n"
        f"#41=IFCDIRECTION((0.,{sin_b:.15f},{cos_b:.15f}));\n"
        "#42=IFCDIRECTION((1.,0.,0.));\n"
        "#43=IFCAXIS2PLACEMENT3D(#40,#41,#42);\n"
        "#44=IFCCURVESEGMENT(.DISCONTINUOUS.,#43,IFCLENGTHMEASURE(0.),IFCLENGTHMEASURE(5.),#14);\n"
        "#27=IFCSEGMENTEDREFERENCECURVE((#21,#26,#44),.F.,#17,$);\n"
        f"{profile_lines}"
        "#28=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(0.),$,$,$,#27);\n"
        "#29=IFCPOINTBYDISTANCEEXPRESSION(IFCLENGTHMEASURE(5.),$,$,$,#27);\n"
        "#30=IFCAXIS2PLACEMENTLINEAR(#28,$,$);\n"
        "#31=IFCAXIS2PLACEMENTLINEAR(#29,$,$);\n"
        "#33=IFCSECTIONEDSOLIDHORIZONTAL(#27,(#32,#32),(#30,#31));\n"
        "#34=IFCSHAPEREPRESENTATION(#6,'Body','AdvancedSweptSolid',(#33));\n"
        "#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));\n"
        "#36=IFCLOCALPLACEMENT($,#5);\n"
        "#37=IFCBUILDINGELEMENTPROXY('0000000000000000000002',$,'Road',$,$,#36,#35,$,$);\n"
        "#38=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#7,(#37));\n"
        "ENDSEC;\nEND-ISO-10303-21;\n"
    )
    path.write_text(text, encoding="utf-8")
    expected_vol = 5.0 * (abs(_polygon_area(outer)) - sum(abs(_polygon_area(h)) for h in holes))
    with slopifc.open(path) as file:
        geom = file.prepare_geometry(
            GeometryOptions(curve_quality=CurveQuality(chord_error_metres=1e-5))
        )
        assert len(geom.instances) == 1
        mesh = geom.instance_mesh(0)
        vol, watertight = _mesh_volume_and_watertight(mesh)
        assert watertight
        assert _count_non_adjacent_triangle_intersections(mesh) == 0
        assert abs(vol / expected_vol - 1.0) < 0.0002


@pytest.mark.parametrize("degrees", [-20.0, 20.0])
def test_concave_void_thin_slot_twisted_sweep_zero_crossings_280(tmp_path, degrees):
    """Concave void with 0.3 mm slot and adjacent 0.3 mm leg twisting +/-20 deg has 0 crossings."""
    stations_x = [5.0 * k / 36.0 for k in range(37)]
    angles = [degrees * k / 36.0 for k in range(37)]
    outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    w = 0.0003
    x = -0.015
    void = [
        (x, -0.035),
        (0.015, -0.035),
        (0.015, 0.035),
        (x + 2 * w, 0.035),
        (x + 2 * w, -0.03),
        (x + w, -0.03),
        (x + w, 0.035),
        (x, 0.035),
    ]
    vol, expected_vol, watertight, hits = _build_profile_sweep(
        tmp_path, f"notch_{int(degrees)}", stations_x, angles, outer, [void]
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0002


@pytest.mark.parametrize(
    "label,stations_x,angles",
    [
        ("nonuniform", [0.0, 1.25, 2.5, 5.0], [0.0, 1.0, 2.0, 1.0]),
        ("equal3", [0.0, 5.0 / 3.0, 10.0 / 3.0, 5.0], [0.0, 0.5, 1.0, 0.0]),
    ],
)
@pytest.mark.parametrize("hollow_wall", [None, 0.001])
def test_nonuniform_reversing_twist_lpt_volume_accuracy_280(
    tmp_path, label, stations_x, angles, hollow_wall
):
    """LPT balancing keeps non-uniform and 3-piece reversing twists within <0.02% volume error."""
    outer = [(-0.025, -0.04), (0.025, -0.04), (0.025, 0.04), (-0.025, 0.04)]
    holes = (
        []
        if hollow_wall is None
        else [
            [
                (-0.025 + hollow_wall, -0.04 + hollow_wall),
                (0.025 - hollow_wall, -0.04 + hollow_wall),
                (0.025 - hollow_wall, 0.04 - hollow_wall),
                (-0.025 + hollow_wall, 0.04 - hollow_wall),
            ]
        ]
    )
    vol, expected_vol, watertight, hits = _build_profile_sweep(
        tmp_path, f"rev_{label}_{hollow_wall}", stations_x, angles, outer, holes
    )
    assert watertight
    assert hits == 0
    assert abs(vol / expected_vol - 1.0) < 0.0002
