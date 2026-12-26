"""Regression tests for #339: multi-opening vault boolean accuracy and coarsening deviation diagnostics."""

import math
import time

import numpy as np
import pytest

import slopifc
from slopifc import DERIVED, CurveQuality, Enumeration as E, GeometryOptions, Ref


def _signed_volume(mesh) -> float:
    verts = mesh.vertices.astype(np.float64)
    tris = mesh.triangles
    shifted = verts - verts[0]
    return float(np.linalg.det(shifted[tris]).sum() / 6.0)


def _build_vault(path, n: int) -> float:
    """Exact #339 vault reproducer: stone block minus n*n revolved hyperbolic openings."""
    a_neck, slope, pitch, top_z, low_z = 0.75, 0.6, 1.9, 2.6, -0.8
    neck = lambda r: 1.5 - slope * math.sqrt(max(0.0, r * r - a_neck * a_neck))

    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda *c: new("IfcCartesianPoint", [round(float(v), 9) for v in c])
        way = lambda *c: new("IfcDirection", [float(v) for v in c])

        def area(ring):
            made = [point(*p) for p in ring]
            return new(
                "IfcArbitraryClosedProfileDef",
                E("AREA"),
                None,
                new("IfcPolyline", [*made, made[0]]),
            )

        h = n * pitch / 2.0
        stone = new(
            "IfcExtrudedAreaSolid",
            area([(-h, -h), (h, -h), (h, h), (-h, h)]),
            new("IfcAxis2Placement3D", point(0, 0, low_z), None, None),
            way(0, 0, 1),
            top_z - low_z,
        )
        steps = [a_neck * math.cosh(math.acosh(4.0 / a_neck) * k / 16) for k in range(17)]
        outline = area([(0, neck(4.0)), *((r, neck(r)) for r in steps[::-1]), (a_neck, 4.0), (0, 4.0)])
        for i in range(n * n):
            at = new(
                "IfcAxis2Placement3D",
                point(pitch * (i % n - (n - 1) / 2.0), pitch * (i // n - (n - 1) / 2.0), 0),
                way(0, -1, 0),
                way(1, 0, 0),
            )
            opening = new(
                "IfcRevolvedAreaSolid",
                outline,
                at,
                new("IfcAxis1Placement", point(0, 0, 0), way(0, 1, 0)),
                2.0 * math.pi,
            )
            stone = new("IfcBooleanResult", E("DIFFERENCE"), stone, opening)
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "CSG", [stone])],
        )
        new(
            "IfcSlab",
            slopifc.generate_global_id(),
            None,
            "Vault",
            None,
            None,
            new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None)),
            shape,
            None,
            None,
        )
    model.save(path)
    model.close()

    # Exact reference volume by numerical integration over one cell.
    x, y = np.meshgrid(*[(np.arange(1000) + 0.5) / 1000 * pitch - pitch / 2.0] * 2)
    r = np.hypot(x, y)
    return n * n * pitch * pitch * float(
        np.where(r > a_neck, top_z - 1.5 + slope * np.sqrt(np.maximum(0.0, r * r - a_neck * a_neck)), 0.0).mean()
    )


@pytest.mark.parametrize("n", [1, 2, 4, 6, 8])
def test_vault_many_openings_stay_exact_without_resource_limit(tmp_path, n):
    """#339: 1, 4, 16, 36, and 64 revolved vault openings stay exact (~-0.08%) with no coarsening."""
    path = tmp_path / f"vault_{n * n}.ifc"
    expected_vol = _build_vault(path, n)

    with slopifc.open(path) as model:
        start = time.perf_counter()
        g = model.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9)
        )
        elapsed = time.perf_counter() - start
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        assert g.report["counts"]["products"]["complete"] == 1
        drawn = _signed_volume(g.instance_mesh(0, world_coordinates=False))
        rel_err = drawn / expected_vol - 1.0
        # 16-piece polyline lies ~0.08% inside the smooth hyperbola; never +0.2%..+9.3% coarse stone.
        assert abs(rel_err) < 0.002, f"n={n*n}: drawn={drawn:.3f}, expected={expected_vol:.3f} ({rel_err:+.3%})"
        if n == 8:
            assert elapsed < 15.0, f"64 openings took {elapsed:.2f}s"

        # Strict mode also accepts exact multi-opening vaults cleanly.
        if n <= 4:
            strict_g = model.prepare_geometry(
                GeometryOptions(diagnostics="strict", diagnostic_capacity=9)
            )
            assert strict_g.report["records"] == []
            strict_vol = _signed_volume(strict_g.instance_mesh(0, world_coordinates=False))
            assert strict_vol == pytest.approx(drawn, rel=1e-6)


def test_coarsened_sphere_boolean_reports_chord_error_metres(tmp_path):
    """#339: When adaptive coarsening fires, the diagnostic record exposes chord_error_metres."""
    radius = 54.0
    r_small = 0.4 * radius
    text = f"""ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#8=IFCCARTESIANPOINT(({radius},0.,0.));#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCSPHERE(#4,{radius});#11=IFCSPHERE(#9,{r_small});#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#11);
#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Dome',$,$,#7,#21,$,$);
ENDSEC;END-ISO-10303-21;"""
    path = tmp_path / "sphere_coarsen_339.ifc"
    path.write_text(text, encoding="utf-8")

    with slopifc.open(path) as model:
        g = model.prepare_geometry(
            GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=4,
                curve_quality=CurveQuality(chord_error_metres=0.0005, max_angle_radians=0.35),
            )
        )
        assert len(g.instances.entity_indices) == 1
        assert len(g.report["records"]) == 1
        rec = g.report["records"][0]
        assert rec["reason"] == "resource_limit"
        assert rec["detail"] == "resource_limit"
        assert "chord_error_metres" in rec
        chord = rec["chord_error_metres"]
        assert isinstance(chord, float)
        assert math.isfinite(chord)
        assert chord > 0.0005

        with pytest.raises(slopifc.GeometryError):
            model.prepare_geometry(
                GeometryOptions(
                    diagnostics="strict",
                    diagnostic_capacity=4,
                    curve_quality=CurveQuality(chord_error_metres=0.0005, max_angle_radians=0.35),
                )
            )


def test_coarsened_twisted_bspline_reports_chord_error_metres(tmp_path):
    """#339: Coarsened twisted B-spline boolean reports chord_error_metres > requested chord."""
    path = tmp_path / "twisted_339.ifc"
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda *c: new("IfcCartesianPoint", [round(float(v), 9) for v in c])
        axes = lambda x, z: new("IfcAxis2Placement3D", point(x, 0, z), None, None)

        def oval(x: float, lean: float, twist: float):
            net = [(2.5 * math.cos(math.pi * i / 3), 1.5 * math.sin(math.pi * i / 3)) for i in range(6)]
            parts = ((1 / 6, 4 / 6, 1 / 6, 0), (0, 2 / 3, 1 / 3, 0), (0, 1 / 3, 2 / 3, 0))
            curve = [
                [sum(w * net[(i + k) % 6][j] for k, w in enumerate(row)) for j in (0, 1)]
                for i in range(6)
                for row in parts
            ]
            rows = [
                [
                    point(
                        x + dx + px * math.cos(t) - py * math.sin(t),
                        px * math.sin(t) + py * math.cos(t),
                        z,
                    )
                    for px, py in curve
                ]
                for dx, t, z in ((0, 0, 0), (lean, twist, 16))
            ]
            knots = [4, 3, 3, 3, 3, 3, 4], [float(i) for i in range(7)]
            for row in rows:
                row.append(row[0])
            both = lambda e: [new("IfcOrientedEdge", DERIVED, DERIVED, e, way) for way in (True, False)]
            face = lambda loop, on, same: new(
                "IfcAdvancedFace",
                [new("IfcFaceOuterBound", new("IfcEdgeLoop", loop), True)],
                on,
                same,
            )
            ends = [new("IfcVertexPoint", row[0]) for row in rows]
            rings = [
                both(
                    new(
                        "IfcEdgeCurve",
                        v,
                        v,
                        new("IfcBSplineCurveWithKnots", 3, row, E("UNSPECIFIED"), True, False, *knots, E("UNSPECIFIED")),
                        True,
                    )
                )
                for v, row in zip(ends, rows)
            ]
            up = both(new("IfcEdgeCurve", *ends, new("IfcPolyline", [rows[0][0], rows[1][0]]), True))
            side = new(
                "IfcBSplineSurfaceWithKnots",
                3,
                1,
                [[p, q] for p, q in zip(*rows)],
                E("UNSPECIFIED"),
                True,
                False,
                False,
                knots[0],
                [2, 2],
                knots[1],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            )
            return new(
                "IfcAdvancedBrep",
                new(
                    "IfcClosedShell",
                    [
                        face([rings[0][0], up[0], rings[1][1], up[1]], side, True),
                        face([rings[0][1]], new("IfcPlane", axes(0, 0)), False),
                        face([rings[1][0]], new("IfcPlane", axes(0, 16)), True),
                    ],
                ),
            )

        twist = math.radians(5.0)
        cut = new("IfcBooleanResult", E("DIFFERENCE"), oval(3.0, -1.5, -twist), oval(0.0, 1.5, twist))
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "CSG", [cut])],
        )
        new(
            "IfcBuildingElementProxy",
            slopifc.generate_global_id(),
            None,
            "twisted",
            None,
            None,
            new("IfcLocalPlacement", None, axes(0, 0)),
            shape,
            None,
            None,
        )
    model.save(path)
    model.close()

    with slopifc.open(path) as opened:
        g = opened.prepare_geometry(
            GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=9,
                curve_quality=CurveQuality(0.0005, 0.35),
            )
        )
        assert len(g.instances.entity_indices) == 1
        rec = next(r for r in g.report["records"] if r["reason"] == "resource_limit")
        assert rec["detail"] == "resource_limit"
        assert rec["chord_error_metres"] > 0.0005
        assert math.isfinite(rec["chord_error_metres"])


def test_unrelated_diagnostics_omit_chord_error_metres(tmp_path):
    """#339: Non-coarsened diagnostic records omit chord_error_metres for backward compatibility."""
    text = """ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);#11=IFCDIRECTION((0.,0.,1.));#12=IFCEXTRUDEDAREASOLID(#10,#4,#11,2.);
#20=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#12));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCWALL('00000000000000000002',$,'W',$,$,#7,#21,$,.STANDARD.);
#30=IFCCARTESIANPOINT((50.,0.,0.));#31=IFCAXIS2PLACEMENT3D(#30,$,$);#32=IFCEXTRUDEDAREASOLID(#10,#31,#11,2.);
#33=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#32));#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));
#35=IFCOPENINGELEMENT('00000000000000000003',$,'O',$,$,#7,#34,$,.OPENING.);#36=IFCRELVOIDSELEMENT('00000000000000000004',$,$,$,#22,#35);
ENDSEC;END-ISO-10303-21;"""
    path = tmp_path / "disjoint_opening.ifc"
    path.write_text(text, encoding="utf-8")

    with slopifc.open(path) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=4))
        assert len(g.report["records"]) == 1
        rec = g.report["records"][0]
        assert rec["reason"] == "opening_fallback"
        assert rec["detail"] == "opening_no_intersection"
        assert "chord_error_metres" not in rec


@pytest.mark.parametrize("r_small", [0.02, 0.01])
def test_mixed_size_curved_operands_recover_under_tight_max_segments(tmp_path, r_small):
    """#339: Small sphere plateauing at max_angle must not undo chord progress for a larger sibling."""
    text = f"""ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#8=IFCCARTESIANPOINT((4.,0.,0.));#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCSPHERE(#4,{r_small});#11=IFCSPHERE(#9,4.);#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#11);
#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Mixed',$,$,#7,#21,$,$);
ENDSEC;END-ISO-10303-21;"""
    path = tmp_path / f"mixed_spheres_{r_small}.ifc"
    path.write_text(text, encoding="utf-8")

    with slopifc.open(path) as model:
        g = model.prepare_geometry(
            GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=4,
                curve_quality=CurveQuality(chord_error_metres=0.0005, max_angle_radians=0.35, max_segments=64),
            )
        )
        assert len(g.instances.entity_indices) == 1
        mesh = g.instance_mesh(0, world_coordinates=False)
        assert len(mesh.triangles) > 0
        rec = g.report["records"][0]
        assert rec["reason"] == "resource_limit"
        assert rec["detail"] == "resource_limit"
        assert rec["chord_error_metres"] > 0.0005
        assert math.isfinite(rec["chord_error_metres"])
        full_small = (4.0 / 3.0) * math.pi * (r_small**3)
        vol = _signed_volume(mesh)
        assert 0.3 * full_small < vol <= 1.01 * full_small
