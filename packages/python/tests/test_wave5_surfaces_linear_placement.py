"""Regression tests for Wave 5 PR U (#295, #283)."""

from __future__ import annotations

import math

import numpy as np
import pytest

import slopifc
from slopifc import CurveQuality, Enumeration as E, GeometryOptions, Ref, TypedValue as T


def test_standalone_bspline_and_rectangular_trimmed_surfaces_295(tmp_path):
    """Exact reproducer from #295 plus rational B-spline, elementary/swept trims,
    invalid trims, unsupported basis surfaces, and CurveQuality sensitivity."""
    model = slopifc.create("IFC4X3_ADD2")
    body = Ref(model.bootstrap("P").created_ids.bootstrap.body_context)
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))

    # 4 x 4 m bicubic Bezier dome, middle 4 control points at z = 3.0 -> crown = 1.6875 m.
    up = lambda i, j: 3.0 if 0 < i < 3 and 0 < j < 3 else 0.0
    net = [
        [new("IfcCartesianPoint", [4.0 * i / 3.0, 4.0 * j / 3.0, up(i, j)]) for j in range(4)]
        for i in range(4)
    ]
    dome = new(
        "IfcBSplineSurfaceWithKnots",
        3,
        3,
        net,
        E("UNSPECIFIED"),
        False,
        False,
        False,
        [4, 4],
        [4, 4],
        [0.0, 1.0],
        [0.0, 1.0],
        E("UNSPECIFIED"),
    )
    rat_dome = new(
        "IfcRationalBSplineSurfaceWithKnots",
        3,
        3,
        net,
        E("UNSPECIFIED"),
        False,
        False,
        False,
        [4, 4],
        [4, 4],
        [0.0, 1.0],
        [0.0, 1.0],
        E("UNSPECIFIED"),
        [
            [1.0, 1.0, 1.0, 1.0],
            [1.0, 2.0, 2.0, 1.0],
            [1.0, 2.0, 2.0, 1.0],
            [1.0, 1.0, 1.0, 1.0],
        ],
    )
    origin_axis = new(
        "IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None
    )
    flat = new("IfcPlane", origin_axis)
    cyl = new("IfcCylindricalSurface", origin_axis, 2.0)
    sph = new("IfcSphericalSurface", origin_axis, 2.0)
    tor = new("IfcToroidalSurface", origin_axis, 3.0, 1.0)
    prof_pl = new(
        "IfcPolyline",
        [
            new("IfcCartesianPoint", [1.0, 0.0, 0.0]),
            new("IfcCartesianPoint", [1.0, 0.0, 2.0]),
        ],
    )
    prof = new("IfcArbitraryOpenProfileDef", E("CURVE"), None, prof_pl)
    ext_surf = new(
        "IfcSurfaceOfLinearExtrusion",
        prof,
        None,
        new("IfcDirection", [0.0, 1.0, 0.0]),
        4.0,
    )
    rev_surf = new(
        "IfcSurfaceOfRevolution",
        prof,
        None,
        new(
            "IfcAxis1Placement",
            new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
            new("IfcDirection", [0.0, 0.0, 1.0]),
        ),
    )
    unsupported_basis = new(
        "IfcCurveBoundedPlane",
        flat,
        new(
            "IfcPolyline",
            [
                new("IfcCartesianPoint", [0.0, 0.0]),
                new("IfcCartesianPoint", [1.0, 0.0]),
                new("IfcCartesianPoint", [1.0, 1.0]),
                new("IfcCartesianPoint", [0.0, 0.0]),
            ],
        ),
        [],
    )

    cases = {
        "whole_dome": dome,
        "rational_dome": rat_dome,
        "quarter_dome": new("IfcRectangularTrimmedSurface", dome, 0.5, 0.5, 1.0, 1.0, True, True),
        "plane_rect": new("IfcRectangularTrimmedSurface", flat, 0.0, 0.0, 4.0, 4.0, True, True),
        "cyl_quarter": new(
            "IfcRectangularTrimmedSurface", cyl, 0.0, 0.0, math.pi / 2, 3.0, True, True
        ),
        "cyl_seam_wrap": new(
            "IfcRectangularTrimmedSurface", cyl, 1.5 * math.pi, 0.0, 0.5 * math.pi, 3.0, True, True
        ),
        "sph_hemi": new(
            "IfcRectangularTrimmedSurface", sph, 0.0, 0.0, 2 * math.pi, math.pi / 2, True, True
        ),
        "tor_patch": new(
            "IfcRectangularTrimmedSurface", tor, 0.0, 0.0, math.pi / 2, math.pi, True, True
        ),
        "ext_trim": new("IfcRectangularTrimmedSurface", ext_surf, 0.0, 0.0, 1.0, 0.5, True, True),
        "rev_trim": new(
            "IfcRectangularTrimmedSurface", rev_surf, 0.0, 0.0, math.pi, 1.0, True, True
        ),
        "invalid_out_of_domain": new(
            "IfcRectangularTrimmedSurface", dome, -0.1, 0.5, 1.0, 1.0, True, True
        ),
        "invalid_inverted_sense": new(
            "IfcRectangularTrimmedSurface", dome, 0.5, 0.5, 1.0, 1.0, False, True
        ),
        "invalid_zero_area": new(
            "IfcRectangularTrimmedSurface", flat, 1.0, 0.0, 1.0, 4.0, True, True
        ),
        "unsupported_basis": new(
            "IfcRectangularTrimmedSurface", unsupported_basis, 0.0, 0.0, 1.0, 1.0, True, True
        ),
    }

    for i, (name, item) in enumerate(cases.items()):
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "Surface3D", [item])],
        )
        new(
            "IfcPlate",
            slopifc.generate_global_id(bytes([i + 1] * 16)),
            None,
            name,
            None,
            None,
            None,
            shape,
            None,
            None,
        )

    tx.publish()
    path = tmp_path / "surfaces295.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        g = f.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99)
        )
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}
        by_name = {p.Name: p for p in f.by_type("IfcPlate")}

        def tri_area(mesh) -> float:
            v = np.asarray(mesh.vertices, float)
            t = np.asarray(mesh.triangles, int)
            e1 = v[t[:, 1]] - v[t[:, 0]]
            e2 = v[t[:, 2]] - v[t[:, 0]]
            return float(0.5 * np.linalg.norm(np.cross(e1, e2), axis=1).sum())

        # Issue #295 exact cases.
        for name in ("whole_dome", "quarter_dome"):
            plate = by_name[name]
            assert plate.id in row
            recs = [r for r in g.report["records"] if int(r["product_id"]) == plate.id]
            assert recs == []
            mesh = g.instance_mesh(row[plate.id])
            verts = np.asarray(mesh.vertices, float)
            assert verts[:, 2].max() == pytest.approx(1.6875, abs=0.005)
            assert round(float(verts[:, 2].max()), 2) == 1.69

        rat_mesh = g.instance_mesh(row[by_name["rational_dome"].id])
        assert np.asarray(rat_mesh.vertices, float)[:, 2].max() > 2.0

        plane_mesh = g.instance_mesh(row[by_name["plane_rect"].id])
        assert len(plane_mesh.triangles) == 2
        assert tri_area(plane_mesh) == pytest.approx(16.0, abs=1e-5)

        # Elementary & swept trimmed surfaces.
        assert tri_area(g.instance_mesh(row[by_name["cyl_quarter"].id])) == pytest.approx(
            2.0 * (math.pi / 2) * 3.0, rel=5e-3
        )
        assert tri_area(g.instance_mesh(row[by_name["cyl_seam_wrap"].id])) == pytest.approx(
            2.0 * math.pi * 3.0, rel=5e-3
        )
        assert tri_area(g.instance_mesh(row[by_name["sph_hemi"].id])) == pytest.approx(
            2.0 * math.pi * 4.0, rel=1e-2
        )
        assert tri_area(g.instance_mesh(row[by_name["tor_patch"].id])) == pytest.approx(
            0.25 * 0.5 * 4.0 * math.pi * math.pi * 3.0, rel=1e-2
        )
        assert tri_area(g.instance_mesh(row[by_name["ext_trim"].id])) == pytest.approx(
            4.0, abs=1e-5
        )
        assert tri_area(g.instance_mesh(row[by_name["rev_trim"].id])) == pytest.approx(
            2.0 * math.pi, rel=1e-2
        )

        # Invalid trims fail closed with invalid_geometry.
        for bad in ("invalid_out_of_domain", "invalid_inverted_sense", "invalid_zero_area"):
            plate = by_name[bad]
            assert plate.id not in row
            recs = [r for r in g.report["records"] if int(r["product_id"]) == plate.id]
            assert any(r["reason"] == "invalid_geometry" for r in recs)

        # Unsupported basis surface fails closed with unsupported_item.
        unsup = by_name["unsupported_basis"]
        assert unsup.id not in row
        recs = [r for r in g.report["records"] if int(r["product_id"]) == unsup.id]
        assert any(r["reason"] == "unsupported_item" for r in recs)

        # CurveQuality sensitivity on the standalone B-spline dome.
        dome_id = by_name["whole_dome"].id
        g_coarse = f.prepare_geometry(
            GeometryOptions(
                express_ids=[dome_id],
                curve_quality=CurveQuality(chord_error_metres=0.05, max_angle_radians=0.6),
            )
        )
        g_fine = f.prepare_geometry(
            GeometryOptions(
                express_ids=[dome_id],
                curve_quality=CurveQuality(chord_error_metres=0.0005, max_angle_radians=0.2),
            )
        )
        assert len(g_fine.instance_mesh(0).triangles) > len(g_coarse.instance_mesh(0).triangles)


def test_linear_placement_issue_283_reproducer(tmp_path):
    """Exact 6-case reproducer from #283: quarter circle R = 10 m, S = 7.5 m."""
    R, S = 10.0, 7.5
    on = lambda a: (R * math.sin(a), 0.0, R - R * math.cos(a))
    here = on(S / R)

    model = slopifc.create("IFC4X3_ADD2")
    ids = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        way = lambda *d: new("IfcDirection", [float(v) for v in d])
        quarter = math.pi / 2
        k = 4 / 3 * (math.sqrt(2) - 1) * R
        curves = {
            "polyline of 200 chords": new(
                "IfcPolyline", [point(on(quarter * i / 200)) for i in range(201)]
            ),
            "B-spline": new(
                "IfcBSplineCurveWithKnots",
                3,
                [point(p) for p in ((0, 0, 0), (k, 0, 0), (R, 0, R - k), (R, 0, R))],
                E("UNSPECIFIED"),
                False,
                False,
                [4, 4],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            ),
            "indexed arc": new(
                "IfcIndexedPolyCurve",
                new("IfcCartesianPointList3D", [on(0), on(quarter / 2), on(quarter)], None),
                [T("IfcArcIndex", ([1, 2, 3],))],
                False,
            ),
        }
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", point((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )
        boxes = []
        for name, curve in curves.items():
            for said in (False, True):
                along = new(
                    "IfcAxis2PlacementLinear",
                    new("IfcPointByDistanceExpression", T("IfcLengthMeasure", S), None, None, None, curve),
                    way(-math.sin(S / R), 0, math.cos(S / R)),
                    way(math.cos(S / R), 0, math.sin(S / R)),
                )
                plain = (
                    new(
                        "IfcAxis2Placement3D",
                        point(here),
                        way(-math.sin(S / R), 0, math.cos(S / R)),
                        way(math.cos(S / R), 0, math.sin(S / R)),
                    )
                    if said
                    else None
                )
                boxes.append(
                    new(
                        "IfcBuildingElementProxy",
                        slopifc.generate_global_id(),
                        None,
                        f"{name}{', with CartesianPosition' if said else ''}",
                        None,
                        None,
                        new("IfcLinearPlacement", None, along, plain),
                        shape,
                        None,
                        None,
                    )
                )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )
    path = tmp_path / "place283.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        g = f.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=20)
        )
        assert g.report["records"] == []
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}
        for box in f.by_type("IfcBuildingElementProxy"):
            assert box.id in row, f"{box.Name} was left out"
            v = np.asarray(g.instance_mesh(row[box.id]).vertices, float)
            center = (v.min(0) + v.max(0)) / 2
            np.testing.assert_allclose(center, here, atol=1e-3, err_msg=box.Name)


def test_linear_placement_degree5_3d_spline_indexed_arcs_and_offsets_283(tmp_path):
    """900 m degree-5 3D B-spline at S = 412.60 m, 2D/3D IfcIndexedPolyCurve arcs,
    IfcOffsetCurveByDistances on B-spline (constant + varying offsets), and malformed/cyclic guards."""

    # Construct a smooth 3D degree-5 B-spline ~900 m long that turns, climbs, and undulates.
    n_ctrl = 40
    ctrl_pts = []
    for i in range(n_ctrl):
        t = i / (n_ctrl - 1)
        angle = 2.5 * math.pi * t
        radius = 80.0 + 30.0 * math.sin(2.0 * math.pi * t)
        x = radius * math.cos(angle) + 250.0 * t
        y = radius * math.sin(angle) + 120.0 * math.sin(math.pi * t)
        z = 45.0 * t + 18.0 * math.sin(3.0 * math.pi * t)
        ctrl_pts.append((x, y, z))

    # Clamped uniform knot vector for degree 5 with n_ctrl control points.
    deg = 5
    n_spans = n_ctrl - deg
    knot_mults = [deg + 1] + [1] * (n_spans - 1) + [deg + 1]
    knot_vals = [float(i) / n_spans for i in range(n_spans + 1)]
    expanded_knots = [v for v, m in zip(knot_vals, knot_mults) for _ in range(m)]

    # Independent de Boor evaluator in Python to compute high-precision reference at S = 412.60 m.
    def eval_bspline(u: float) -> np.ndarray:
        k = deg
        while k < n_ctrl - 1 and expanded_knots[k + 1] <= u:
            k += 1
        d = [np.array(ctrl_pts[j + k - deg], float) for j in range(deg + 1)]
        for r in range(1, deg + 1):
            for j in range(deg, r - 1, -1):
                left = expanded_knots[j + k - deg]
                right = expanded_knots[j + 1 + k - r]
                alpha = (u - left) / (right - left)
                d[j] = (1.0 - alpha) * d[j - 1] + alpha * d[j]
        return d[deg]

    # Sample densely (20,000 segments) to get sub-0.1 mm reference at S = 412.60 m.
    samples_u = np.linspace(0.0, 1.0, 20001)
    pts_dense = np.array([eval_bspline(float(u)) for u in samples_u])
    seg_lens = np.linalg.norm(np.diff(pts_dense, axis=0), axis=1)
    cum = np.concatenate(([0.0], np.cumsum(seg_lens)))
    total_len = float(cum[-1])
    assert total_len > 600.0
    target_s = 412.60
    idx = int(np.searchsorted(cum, target_s))
    frac = (target_s - cum[idx - 1]) / (cum[idx] - cum[idx - 1])
    ref_pos = pts_dense[idx - 1] + frac * (pts_dense[idx] - pts_dense[idx - 1])
    ref_tan = pts_dense[idx] - pts_dense[idx - 1]
    ref_tan /= np.linalg.norm(ref_tan)
    ref_lat = np.array([-ref_tan[1], ref_tan[0], 0.0])
    ref_lat /= np.linalg.norm(ref_lat)
    ref_vert = np.cross(ref_tan, ref_lat)
    ref_offset_pos = ref_pos + 2.5 * ref_lat + 1.2 * ref_vert + 0.5 * ref_tan

    model = slopifc.create("IFC4X3_ADD2")
    ids = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda p: new("IfcCartesianPoint", [float(v) for v in p])

        deg5_curve = new(
            "IfcBSplineCurveWithKnots",
            deg,
            [point(p) for p in ctrl_pts],
            E("UNSPECIFIED"),
            False,
            False,
            knot_mults,
            knot_vals,
            E("UNSPECIFIED"),
        )
        # Constant + varying IfcOffsetCurveByDistances on the degree-5 spline.
        off_curve = new(
            "IfcOffsetCurveByDistances",
            deg5_curve,
            [
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", 0.0),
                    1.0,
                    0.0,
                    None,
                    deg5_curve,
                ),
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", target_s * 2.0),
                    4.0,
                    2.4,
                    None,
                    deg5_curve,
                ),
            ],
            None,
        )
        # Mixed 2D IfcIndexedPolyCurve: straight 5 m + semicircle radius 4 m + straight 3 m.
        arc_2d_curve = new(
            "IfcIndexedPolyCurve",
            new(
                "IfcCartesianPointList2D",
                [(0.0, 0.0), (5.0, 0.0), (9.0, 4.0), (5.0, 8.0), (2.0, 8.0)],
                None,
            ),
            [
                T("IfcLineIndex", ([1, 2],)),
                T("IfcArcIndex", ([2, 3, 4],)),
                T("IfcLineIndex", ([4, 5],)),
            ],
            False,
        )
        # Cyclic offset curve (malformed guard: BasisCurve points to itself).
        cyclic_off_id = tx.create_typed("IfcOffsetCurveByDistances", (deg5_curve, [], None))
        cyclic_off = Ref(cyclic_off_id)
        cyclic_pt = new(
            "IfcPointByDistanceExpression",
            T("IfcLengthMeasure", 0.0),
            1.0,
            0.0,
            None,
            cyclic_off,
        )
        tx.stage_attributes([(cyclic_off_id, 0, cyclic_off), (cyclic_off_id, 1, [cyclic_pt])])

        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", point((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )

        cases = [
            (
                "deg5_spline",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", target_s),
                    None,
                    None,
                    None,
                    deg5_curve,
                ),
            ),
            (
                "deg5_with_offsets",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", target_s),
                    2.5,
                    1.2,
                    0.5,
                    deg5_curve,
                ),
            ),
            (
                "offset_curve_on_deg5",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", target_s),
                    None,
                    None,
                    None,
                    off_curve,
                ),
            ),
            (
                "indexed_2d_mixed_arc",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", 5.0 + 4.0 * math.pi / 2.0),
                    None,
                    None,
                    None,
                    arc_2d_curve,
                ),
            ),
            (
                "cyclic_offset_guard",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", 10.0),
                    None,
                    None,
                    None,
                    cyclic_off,
                ),
            ),
            (
                "out_of_range_spline",
                new(
                    "IfcPointByDistanceExpression",
                    T("IfcLengthMeasure", total_len + 50.0),
                    None,
                    None,
                    None,
                    deg5_curve,
                ),
            ),
        ]
        boxes = []
        for name, expr in cases:
            boxes.append(
                new(
                    "IfcBuildingElementProxy",
                    slopifc.generate_global_id(),
                    None,
                    name,
                    None,
                    None,
                    new("IfcLinearPlacement", None, new("IfcAxis2PlacementLinear", expr, None, None), None),
                    shape,
                    None,
                    None,
                )
            )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )

    path = tmp_path / "place283_complex.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        g = f.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=50)
        )
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}
        by_name = {b.Name: b for b in f.by_type("IfcBuildingElementProxy")}

        def center_of(name: str) -> np.ndarray:
            v = np.asarray(g.instance_mesh(row[by_name[name].id]).vertices, float)
            return (v.min(0) + v.max(0)) / 2

        # Degree-5 3D B-spline exact to < 1 mm at S = 412.60 m!
        np.testing.assert_allclose(center_of("deg5_spline"), ref_pos, atol=1e-3)
        # Lateral + vertical + longitudinal offsets on degree-5 3D B-spline!
        np.testing.assert_allclose(center_of("deg5_with_offsets"), ref_offset_pos, atol=1e-3)
        # IfcOffsetCurveByDistances linearly interpolated at midpoint: lat=2.5, vert=1.2!
        expected_off_curve = ref_pos + 2.5 * ref_lat + 1.2 * ref_vert
        np.testing.assert_allclose(center_of("offset_curve_on_deg5"), expected_off_curve, atol=1e-3)
        # 2D mixed line+arc: 5 m straight + quarter circle (r=4) -> (9.0, 4.0, 0.0)!
        np.testing.assert_allclose(center_of("indexed_2d_mixed_arc"), [9.0, 4.0, 0.0], atol=1e-5)

        # Malformed/cyclic/out-of-range placements fail cleanly with unsupported_placement.
        for bad in ("cyclic_offset_guard", "out_of_range_spline"):
            box = by_name[bad]
            assert box.id not in row
            recs = [r for r in g.report["records"] if int(r["product_id"]) == box.id]
            assert any(r["reason"] == "unsupported_placement" for r in recs)


def test_round1_review_regressions_all_10(tmp_path):
    """End-to-end regressions covering all 10 findings from Round-1 review."""
    # --- Findings #6 and #7: B-spline winding & strict max_segments caps ---
    surf_model = slopifc.create("IFC4X3_ADD2")
    body = Ref(surf_model.bootstrap("P").created_ids.bootstrap.body_context)
    with surf_model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])

        # #6: Regular degree-(1,1) planar trapezoid [(0,0,0),(1,0,0)] / [(0,0.01,0),(1,1,0)].
        trapezoid = new(
            "IfcBSplineSurfaceWithKnots",
            1,
            1,
            [[pt((0, 0, 0)), pt((1, 0, 0))], [pt((0, 0.01, 0)), pt((1, 1, 0))]],
            E("UNSPECIFIED"),
            False,
            False,
            False,
            [2, 2],
            [2, 2],
            [0.0, 1.0],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        # #7A: Radius-2 full cylinder requiring 141 segments at 0.5 mm chord error.
        origin_ax = new("IfcAxis2Placement3D", pt((0, 0, 0)), None, None)
        full_cyl = new(
            "IfcRectangularTrimmedSurface",
            new("IfcCylindricalSurface", origin_ax, 2.0),
            0.0,
            0.0,
            2.0 * math.pi,
            2.0,
            True,
            True,
        )
        # #7B: Rational quarter-cylinder B-spline (radius 2, height 2).
        w_mid = math.sqrt(0.5)
        q_cyl_bspline = new(
            "IfcRationalBSplineSurfaceWithKnots",
            2,
            1,
            [
                [pt((2, 0, 0)), pt((2, 0, 2))],
                [pt((2, 2, 0)), pt((2, 2, 2))],
                [pt((0, 2, 0)), pt((0, 2, 2))],
            ],
            E("UNSPECIFIED"),
            False,
            False,
            False,
            [3, 3],
            [2, 2],
            [0.0, 1.0],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [[1.0, 1.0], [w_mid, w_mid], [1.0, 1.0]],
        )
        for i, (name, item) in enumerate(
            [("trap", trapezoid), ("full_cyl", full_cyl), ("q_cyl_bspline", q_cyl_bspline)]
        ):
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", body, "Body", "Surface3D", [item])],
            )
            new(
                "IfcPlate",
                slopifc.generate_global_id(bytes([40 + i] * 16)),
                None,
                name,
                None,
                None,
                None,
                shape,
                None,
                None,
            )

    surf_path = tmp_path / "round1_surfaces.ifc"
    surf_model.save(str(surf_path))
    surf_model.close()

    with slopifc.open(str(surf_path)) as f:
        by_name = {p.Name: p for p in f.by_type("IfcPlate")}

        # #6: Strict preparation succeeds, emits 2 triangles with exact -Z geometric normal.
        g_trap = f.prepare_geometry(
            GeometryOptions(express_ids=[by_name["trap"].id], diagnostics="strict")
        )
        mesh = g_trap.instance_mesh(0)
        verts = np.asarray(mesh.vertices, float)
        tris = np.asarray(mesh.triangles, int)
        assert len(tris) == 2
        e1 = verts[tris[:, 1]] - verts[tris[:, 0]]
        e2 = verts[tris[:, 2]] - verts[tris[:, 0]]
        tri_n = np.cross(e1, e2)
        assert np.all(tri_n[:, 2] < 0.0)
        assert float(0.5 * np.linalg.norm(tri_n, axis=1).sum()) == pytest.approx(0.505, abs=1e-6)

        # #7A & #7B: Explicit max_segments cap rejects strict mode and excludes product in best-effort mode.
        for name, max_segs in (("full_cyl", 100), ("q_cyl_bspline", 3)):
            pid = by_name[name].id
            cap_q = CurveQuality(
                chord_error_metres=0.0005, max_angle_radians=0.35, max_segments=max_segs
            )
            with pytest.raises(Exception):
                f.prepare_geometry(
                    GeometryOptions(express_ids=[pid], curve_quality=cap_q, diagnostics="strict")
                )
            g_be = f.prepare_geometry(
                GeometryOptions(
                    express_ids=[pid],
                    curve_quality=cap_q,
                    diagnostics="best_effort",
                    diagnostic_capacity=20,
                )
            )
            assert len(g_be.instances.entity_indices) == 0
            assert any(r["reason"] == "resource_limit" for r in g_be.report["records"])

    # --- Findings #1, #2, #3, #4, #5, #8, #9, #10: Linear placement regressions ---
    lp_model = slopifc.create("IFC4X3_ADD2")
    ids = lp_model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with lp_model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        box_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", pt((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )

        # #1: Nearly vertical B-spline (0,0,0) -> (1e-10, 0, 10).
        vert_spline = new(
            "IfcBSplineCurveWithKnots",
            1,
            [pt((0, 0, 0)), pt((1e-10, 0, 10))],
            E("UNSPECIFIED"),
            False,
            False,
            [2, 2],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        # #2: Knot discontinuity quadratic spline.
        kink_spline = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((5, 0, 0)), pt((10, 0, 0)), pt((10, 5, 0)), pt((10, 10, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 2, 3],
            [0.0, 1.0, 2.0],
            E("UNSPECIFIED"),
        )
        # #3A/B: Straight 10 m basis with ramp and piecewise offsets.
        line10 = new(
            "IfcBSplineCurveWithKnots",
            1,
            [pt((0, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [2, 2],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        ramp_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 10.0, 0.0, 0.0, line10),
            ],
            None,
        )
        pw_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 5.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, 0.0, line10),
            ],
            None,
        )
        # #4A: Sharp rational weight [1, 100000, 1].
        spike_rat = new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((5, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [1.0, 100000.0, 1.0],
        )
        # #4B: Tiny knot domain [0, 1e-16].
        tiny_dom = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((2, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1e-16],
            E("UNSPECIFIED"),
        )
        # #5: Near-collinear indexed arc (0,0),(500,1e-9),(1000,0).
        nc_arc = new(
            "IfcIndexedPolyCurve",
            new("IfcCartesianPointList2D", [(0.0, 0.0), (500.0, 1e-9), (1000.0, 0.0)], None),
            [T("IfcArcIndex", ([1, 2, 3],))],
            False,
        )
        # #8: Large 4000-point indexed polycurve.
        big_ipc = new(
            "IfcIndexedPolyCurve",
            new("IfcCartesianPointList2D", [(float(i), 0.0) for i in range(4000)], None),
            None,
            False,
        )
        # #9: Invalid trailing index (1, 2, 99) against 2-point list.
        bad_trail = new(
            "IfcIndexedPolyCurve",
            new("IfcCartesianPointList2D", [(0.0, 0.0), (10.0, 0.0)], None),
            [T("IfcLineIndex", ([1, 2, 99],))],
            False,
        )
        # #10: Parameter-valued offset entry on B-spline.
        param_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [new("IfcPointByDistanceExpression", T("IfcParameterValue", 0.0), 3.0, 1.0, 0.0, line10)],
            None,
        )

        good_cases = [
            ("vert", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, vert_spline)),
            ("kink_len", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 2.0, None, None, kink_spline)),
            ("kink_par", new("IfcPointByDistanceExpression", T("IfcParameterValue", 1.0), 2.0, None, None, kink_spline)),
            ("ramp_end", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 1.0, None, None, ramp_off)),
            ("pw_bp", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 1.0, None, None, pw_off)),
            ("spike_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, spike_rat)),
            ("spike_10", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), None, None, None, spike_rat)),
            ("tiny_1", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 1.0), None, None, None, tiny_dom)),
            ("nc_0", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), None, None, None, nc_arc)),
            ("nc_500", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 500.0), None, None, None, nc_arc)),
            ("big_ipc", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 3500.25), None, None, None, big_ipc)),
            ("param_off", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 4.0), None, None, None, param_off)),
        ]
        bad_cases = [
            ("bad_trail", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 2.0), None, None, None, bad_trail)),
        ]
        boxes = []
        for name, expr in good_cases + bad_cases:
            boxes.append(
                new(
                    "IfcBuildingElementProxy",
                    slopifc.generate_global_id(),
                    None,
                    name,
                    None,
                    None,
                    new("IfcLinearPlacement", None, new("IfcAxis2PlacementLinear", expr, None, None), None),
                    box_shape,
                    None,
                    None,
                )
            )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )

    lp_path = tmp_path / "round1_linear.ifc"
    lp_model.save(str(lp_path))
    lp_model.close()

    with slopifc.open(str(lp_path)) as f:
        by_name = {b.Name: b for b in f.by_type("IfcBuildingElementProxy")}
        good_ids = [by_name[name].id for name, _ in good_cases]
        g = f.prepare_geometry(GeometryOptions(express_ids=good_ids, diagnostics="strict"))
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}

        def center_of(name: str) -> np.ndarray:
            v = np.asarray(g.instance_mesh(row[by_name[name].id]).vertices, float)
            return (v.min(0) + v.max(0)) / 2

        inv_sqrt2 = 1.0 / math.sqrt(2.0)
        np.testing.assert_allclose(center_of("vert"), [0.0, 0.0, 5.0], atol=1e-5)
        np.testing.assert_allclose(center_of("kink_len"), [10.0, 2.0, 0.0], atol=1e-5)
        np.testing.assert_allclose(center_of("kink_par"), [10.0, 2.0, 0.0], atol=1e-5)
        np.testing.assert_allclose(
            center_of("ramp_end"), [10.0 - inv_sqrt2, 10.0 + inv_sqrt2, 0.0], atol=1e-4
        )
        np.testing.assert_allclose(
            center_of("pw_bp"), [5.0 - inv_sqrt2, 5.0 + inv_sqrt2, 0.0], atol=1e-4
        )
        np.testing.assert_allclose(center_of("spike_5"), [5.0, 0.0, 0.0], atol=1e-4)
        np.testing.assert_allclose(center_of("spike_10"), [10.0, 0.0, 0.0], atol=1e-4)
        np.testing.assert_allclose(center_of("tiny_1"), [1.0, 0.0, 0.0], atol=1e-5)
        np.testing.assert_allclose(center_of("nc_0"), [0.0, 0.0, 0.0], atol=1e-5)
        np.testing.assert_allclose(center_of("nc_500"), [500.0, 0.0, 0.0], atol=1e-5)
        np.testing.assert_allclose(center_of("big_ipc"), [3500.25, 0.0, 0.0], atol=1e-3)
        np.testing.assert_allclose(center_of("param_off"), [4.0, 3.0, 1.0], atol=1e-5)

        # #9: Invalid trailing index rejected in strict mode and records unsupported_placement in best-effort.
        bad_id = by_name["bad_trail"].id
        with pytest.raises(Exception):
            f.prepare_geometry(GeometryOptions(express_ids=[bad_id], diagnostics="strict"))
        g_bad = f.prepare_geometry(
            GeometryOptions(express_ids=[bad_id], diagnostics="best_effort", diagnostic_capacity=10)
        )
        assert len(g_bad.instances.entity_indices) == 0
        assert any(r["reason"] == "unsupported_placement" for r in g_bad.report["records"])


def test_round2_review_regressions_all_5(tmp_path):
    """End-to-end regressions covering all 5 findings from Round-2 review."""
    # --- Finding #1 (P1): Extreme-weight degree-(1,1) rational surface never crashes ---
    surf_model = slopifc.create("IFC4X3_ADD2")
    body = Ref(surf_model.bootstrap("P").created_ids.bootstrap.body_context)
    with surf_model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        rat_patch = new(
            "IfcRationalBSplineSurfaceWithKnots",
            1,
            1,
            [[pt((0, 0, 0)), pt((0, 1, 0))], [pt((10, 0, 0)), pt((10, 1, 1))]],
            E("UNSPECIFIED"),
            False,
            False,
            False,
            [2, 2],
            [2, 2],
            [0.0, 1.0],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [[1.0, 1.0], [1e6, 1e6]],
        )
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "Surface3D", [rat_patch])],
        )
        new(
            "IfcPlate",
            slopifc.generate_global_id(),
            None,
            "rat_1e6",
            None,
            None,
            None,
            shape,
            None,
            None,
        )
    surf_path = tmp_path / "round2_surface.ifc"
    surf_model.save(str(surf_path))
    surf_model.close()

    with slopifc.open(str(surf_path)) as f:
        q = CurveQuality(chord_error_metres=0.005, max_angle_radians=0.35, max_segments=1024)
        g = f.prepare_geometry(GeometryOptions(curve_quality=q, diagnostics="strict"))
        mesh = g.instance_mesh(0)
        verts = np.asarray(mesh.vertices, float)
        tris = np.asarray(mesh.triangles, int)
        assert len(tris) >= 2
        e1 = verts[tris[:, 1]] - verts[tris[:, 0]]
        e2 = verts[tris[:, 2]] - verts[tris[:, 0]]
        assert np.all(np.cross(e1, e2)[:, 2] > 0.0)

    # --- Findings #2, #3, #4, #5: Linear placement numerical edge cases ---
    lp_model = slopifc.create("IFC4X3_ADD2")
    ids = lp_model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with lp_model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        box_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", pt((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )

        # #2: Rational kink with weights [1, 50/100/1000, 1, 1, 1].
        kink_pts = [pt(p) for p in ((0, 0, 0), (5, 0, 0), (10, 0, 0), (10, 5, 0), (10, 10, 0))]
        kink_curves = {}
        for w in (50.0, 100.0, 1000.0):
            kink_curves[int(w)] = new(
                "IfcRationalBSplineCurveWithKnots",
                2,
                kink_pts,
                E("UNSPECIFIED"),
                False,
                False,
                [3, 2, 3],
                [0.0, 1.0, 2.0],
                E("UNSPECIFIED"),
                [1.0, w, 1.0, 1.0, 1.0],
            )

        # #3A: Polyline basis corner (0,0)->(5,0)->(5,5) with constant vertical offset 1.
        corner_pl = new("IfcPolyline", [pt((0, 0, 0)), pt((5, 0, 0)), pt((5, 5, 0))])
        corner_off = new(
            "IfcOffsetCurveByDistances",
            corner_pl,
            [new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 1.0, 0.0, corner_pl)],
            None,
        )

        # #3B: Collapsed inward circular offset & cancelling ramp.
        arc10 = new(
            "IfcIndexedPolyCurve",
            new("IfcCartesianPointList2D", [(10.0, 0.0), (10.0 * math.sqrt(0.5), 10.0 * math.sqrt(0.5)), (0.0, 10.0)], None),
            [T("IfcArcIndex", ([1, 2, 3],))],
            False,
        )
        collapsed_arc_off = new(
            "IfcOffsetCurveByDistances",
            arc10,
            [new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 10.0, 0.0, 0.0, arc10)],
            None,
        )
        line10 = new(
            "IfcBSplineCurveWithKnots",
            1,
            [pt((0, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [2, 2],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        collapsed_ramp_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, -10.0, line10),
            ],
            None,
        )

        # #3C: Conflicting duplicate offset stations.
        dup_conflict_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 1.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 3.0, 0.0, 0.0, line10),
            ],
            None,
        )

        # #4: Extreme 1e20 rational spike.
        spike_1e20 = new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((5, 0, 0)), pt((10, 0, 0)), pt((15, 0, 0)), pt((20, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 2, 3],
            [0.0, 1.0, 2.0],
            E("UNSPECIFIED"),
            [1.0, 1e20, 1.0, 1.0, 1.0],
        )

        # #5: Large shifted knot domain [1e15, 1e15 + 1].
        shifted_knots = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((2, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [1e15, 1e15 + 1.0],
            E("UNSPECIFIED"),
        )

        good_cases = [
            ("kink50_len", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 2.0, None, None, kink_curves[50])),
            ("kink50_par", new("IfcPointByDistanceExpression", T("IfcParameterValue", 1.0), 2.0, None, None, kink_curves[50])),
            ("kink100_len", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 2.0, None, None, kink_curves[100])),
            ("kink1000_len", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 2.0, None, None, kink_curves[1000])),
            ("corner_past", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.000001), 1.0, None, None, corner_off)),
            ("corner_at", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 1.0, None, None, corner_off)),
            ("shifted_1", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 1.0), None, None, None, shifted_knots)),
        ]
        bad_cases = [
            ("collapsed_arc", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, collapsed_arc_off)),
            ("collapsed_ramp", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, collapsed_ramp_off)),
            ("dup_conflict", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, dup_conflict_off)),
            ("spike20_1", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 1.0), None, None, None, spike_1e20)),
            ("spike20_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, spike_1e20)),
        ]
        boxes = []
        for name, expr in good_cases + bad_cases:
            boxes.append(
                new(
                    "IfcBuildingElementProxy",
                    slopifc.generate_global_id(),
                    None,
                    name,
                    None,
                    None,
                    new("IfcLinearPlacement", None, new("IfcAxis2PlacementLinear", expr, None, None), None),
                    box_shape,
                    None,
                    None,
                )
            )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )

    lp_path = tmp_path / "round2_linear.ifc"
    lp_model.save(str(lp_path))
    lp_model.close()

    with slopifc.open(str(lp_path)) as f:
        by_name = {b.Name: b for b in f.by_type("IfcBuildingElementProxy")}
        good_ids = [by_name[name].id for name, _ in good_cases]
        g = f.prepare_geometry(GeometryOptions(express_ids=good_ids, diagnostics="strict"))
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}

        def center_of(name: str) -> np.ndarray:
            v = np.asarray(g.instance_mesh(row[by_name[name].id]).vertices, float)
            return (v.min(0) + v.max(0)) / 2

        for name in ("kink50_len", "kink50_par", "kink100_len", "kink1000_len"):
            np.testing.assert_allclose(center_of(name), [10.0, 2.0, 0.0], atol=1e-5, err_msg=name)
        np.testing.assert_allclose(center_of("corner_past"), [4.0, 0.000001, 1.0], atol=1e-5)
        np.testing.assert_allclose(center_of("corner_at"), [5.0, 1.0, 1.0], atol=1e-5)
        np.testing.assert_allclose(center_of("shifted_1"), [1.0, 0.0, 0.0], atol=1e-5)

        for name, _ in bad_cases:
            bad_id = by_name[name].id
            with pytest.raises(Exception):
                f.prepare_geometry(GeometryOptions(express_ids=[bad_id], diagnostics="strict"))
            g_bad = f.prepare_geometry(
                GeometryOptions(express_ids=[bad_id], diagnostics="best_effort", diagnostic_capacity=10)
            )
            assert len(g_bad.instances.entity_indices) == 0, name
            assert any(r["reason"] == "unsupported_placement" for r in g_bad.report["records"]), name


def test_round3_review_regressions_translated_bsplines_and_collapsed_ramps(tmp_path):
    """End-to-end regressions for Round-3 findings: translated B-splines (1e4..1e8 m)
    and collapsed longitudinal ramps on ordinary & rational quadratics."""
    model = slopifc.create("IFC4X3_ADD2")
    ids = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        box_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", pt((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )

        # #1: Translated quadratics at 1e4, 1e6, 1e8 m (ordinary and rational).
        t4_ord = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((1e4, 0, 0)), pt((1e4 + 2, 0, 0)), pt((1e4 + 10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        t6_ord = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((1e6, 0, 0)), pt((1e6 + 2, 0, 0)), pt((1e6 + 10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        t8_rat = new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [pt((1e8, 0, 0)), pt((1e8 + 2, 0, 0)), pt((1e8 + 10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [1.0, 50.0, 1.0],
        )

        # #2: Collapsed longitudinal ramps on ordinary & rational [1, 50, 1] quadratics.
        ord_q = new(
            "IfcBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((2, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        rat_q = new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [pt((0, 0, 0)), pt((2, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [1.0, 50.0, 1.0],
        )
        col_ord = new(
            "IfcOffsetCurveByDistances",
            ord_q,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, ord_q),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, -10.0, ord_q),
            ],
            None,
        )
        col_rat = new(
            "IfcOffsetCurveByDistances",
            rat_q,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, rat_q),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, -10.0, rat_q),
            ],
            None,
        )

        good_cases = [
            ("t4_1", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 1.0), None, None, None, t4_ord)),
            ("t4_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, t4_ord)),
            ("t6_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, t6_ord)),
            ("t8_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, t8_rat)),
        ]
        bad_cases = [
            ("col_ord_0", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), None, None, None, col_ord)),
            ("col_ord_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, col_ord)),
            ("col_ord_10", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), None, None, None, col_ord)),
            ("col_rat_0", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), None, None, None, col_rat)),
            ("col_rat_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, col_rat)),
            ("col_rat_10", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), None, None, None, col_rat)),
        ]
        boxes = []
        for name, expr in good_cases + bad_cases:
            boxes.append(
                new(
                    "IfcBuildingElementProxy",
                    slopifc.generate_global_id(),
                    None,
                    name,
                    None,
                    None,
                    new("IfcLinearPlacement", None, new("IfcAxis2PlacementLinear", expr, None, None), None),
                    box_shape,
                    None,
                    None,
                )
            )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )

    path = tmp_path / "round3_linear.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        by_name = {b.Name: b for b in f.by_type("IfcBuildingElementProxy")}
        for name, expected_x in (
            ("t4_1", 10001.0),
            ("t4_5", 10005.0),
            ("t6_5", 1000005.0),
            ("t8_5", 100000005.0),
        ):
            g = f.prepare_geometry(
                GeometryOptions(express_ids=[by_name[name].id], diagnostics="strict")
            )
            v = np.asarray(g.instance_mesh(0).vertices, float)
            center = (v.min(0) + v.max(0)) / 2
            np.testing.assert_allclose(center, [expected_x, 0.0, 0.0], atol=1e-4, err_msg=name)

        for name, _ in bad_cases:
            bad_id = by_name[name].id
            with pytest.raises(Exception):
                f.prepare_geometry(GeometryOptions(express_ids=[bad_id], diagnostics="strict"))
            g_bad = f.prepare_geometry(
                GeometryOptions(express_ids=[bad_id], diagnostics="best_effort", diagnostic_capacity=10)
            )
            assert len(g_bad.instances.entity_indices) == 0, name
            assert any(r["reason"] == "unsupported_placement" for r in g_bad.report["records"]), name


def test_round4_review_regressions_curved_ramps_and_nested_collapsed_offsets(tmp_path):
    """End-to-end regressions for Round-4 findings: curved basis with d_long=-1, d_lat=+0.5
    (indexed arc + rational B-spline) and nested straight +10 / -20 collapsed offset."""
    model = slopifc.create("IFC4X3_ADD2")
    ids = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda p: new("IfcCartesianPoint", [float(v) for v in p])
        box_shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [
                new(
                    "IfcShapeRepresentation",
                    Ref(ids.body_context),
                    "Body",
                    "CSG",
                    [
                        new(
                            "IfcBlock",
                            new("IfcAxis2Placement3D", pt((-0.1, -0.1, -0.1)), None, None),
                            0.2,
                            0.2,
                            0.2,
                        )
                    ],
                )
            ],
        )

        # #1: Radius-10 quarter circles (indexed arc + rational B-spline) with d_long=-1, d_lat=+0.5.
        arc10 = new(
            "IfcIndexedPolyCurve",
            new(
                "IfcCartesianPointList2D",
                [(10.0, 0.0), (10.0 * math.sqrt(0.5), 10.0 * math.sqrt(0.5)), (0.0, 10.0)],
                None,
            ),
            [T("IfcArcIndex", ([1, 2, 3],))],
            False,
        )
        arc_off = new(
            "IfcOffsetCurveByDistances",
            arc10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, arc10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 5.0, 0.0, -10.0, arc10),
            ],
            None,
        )
        rat10 = new(
            "IfcRationalBSplineCurveWithKnots",
            2,
            [pt((10, 0, 0)), pt((10, 10, 0)), pt((0, 10, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [3, 3],
            [0.0, 1.0],
            E("UNSPECIFIED"),
            [1.0, math.sqrt(0.5), 1.0],
        )
        rat_off = new(
            "IfcOffsetCurveByDistances",
            rat10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, rat10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 5.0, 0.0, -10.0, rat10),
            ],
            None,
        )

        # #2: Nested straight 10 m basis: inner +10 ramp (speed 2.0), outer -20 ramp (collapsed).
        line10 = new(
            "IfcBSplineCurveWithKnots",
            1,
            [pt((0, 0, 0)), pt((10, 0, 0))],
            E("UNSPECIFIED"),
            False,
            False,
            [2, 2],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        inner_off = new(
            "IfcOffsetCurveByDistances",
            line10,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, line10),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, 10.0, line10),
            ],
            None,
        )
        outer_off = new(
            "IfcOffsetCurveByDistances",
            inner_off,
            [
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), 0.0, 0.0, 0.0, inner_off),
                new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), 0.0, 0.0, -20.0, inner_off),
            ],
            None,
        )

        # Place with an extra +1 m lateral offset to verify the curved frame tangent is -T(5)!
        good_cases = [
            ("arc_curved", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 1.0, None, None, arc_off)),
            ("rat_curved", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), 1.0, None, None, rat_off)),
        ]
        bad_cases = [
            ("nest_0", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 0.0), None, None, None, outer_off)),
            ("nest_5", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 5.0), None, None, None, outer_off)),
            ("nest_10", new("IfcPointByDistanceExpression", T("IfcLengthMeasure", 10.0), None, None, None, outer_off)),
        ]
        boxes = []
        for name, expr in good_cases + bad_cases:
            boxes.append(
                new(
                    "IfcBuildingElementProxy",
                    slopifc.generate_global_id(),
                    None,
                    name,
                    None,
                    None,
                    new("IfcLinearPlacement", None, new("IfcAxis2PlacementLinear", expr, None, None), None),
                    box_shape,
                    None,
                    None,
                )
            )
        new(
            "IfcRelContainedInSpatialStructure",
            slopifc.generate_global_id(),
            None,
            None,
            None,
            boxes,
            Ref(ids.storey),
        )

    path = tmp_path / "round4_linear.ifc"
    model.save(str(path))
    model.close()

    with slopifc.open(str(path)) as f:
        by_name = {b.Name: b for b in f.by_type("IfcBuildingElementProxy")}
        g = f.prepare_geometry(
            GeometryOptions(
                express_ids=[by_name[n].id for n, _ in good_cases],
                diagnostics="strict",
            )
        )
        row = {int(g.entities.express_ids[int(r)]): i for i, r in enumerate(g.instances.entity_indices)}
        phi = 0.5
        base_p = np.array([10.0 * math.cos(phi), 10.0 * math.sin(phi), 0.0])
        base_t = np.array([-math.sin(phi), math.cos(phi), 0.0])
        base_n = np.array([-math.cos(phi), -math.sin(phi), 0.0])
        # Offset point at s=5: base_p - 5*base_t + 2.5*base_n.
        # Curved tangent is -base_t, so its left-normal is -base_n -> +1 m lateral shifts by -base_n!
        expected_pos = base_p - 5.0 * base_t + 2.5 * base_n - 1.0 * base_n
        for name, _ in good_cases:
            v = np.asarray(g.instance_mesh(row[by_name[name].id]).vertices, float)
            center = (v.min(0) + v.max(0)) / 2
            np.testing.assert_allclose(center, expected_pos, atol=1e-4, err_msg=name)

        for name, _ in bad_cases:
            bad_id = by_name[name].id
            with pytest.raises(Exception):
                f.prepare_geometry(GeometryOptions(express_ids=[bad_id], diagnostics="strict"))
            g_bad = f.prepare_geometry(
                GeometryOptions(express_ids=[bad_id], diagnostics="best_effort", diagnostic_capacity=10)
            )
            assert len(g_bad.instances.entity_indices) == 0, name
            assert any(r["reason"] == "unsupported_placement" for r in g_bad.report["records"]), name
