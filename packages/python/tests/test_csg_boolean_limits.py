"""Regression tests for CSG half-space clipping and adaptive Boolean coarsening (#301, #314, #315)."""

import math
import numpy as np
import pytest

import slopifc
from slopifc import DERIVED, CurveQuality, Enumeration as E, GeometryOptions, Ref


def _signed_volume(mesh) -> float:
    verts = mesh.vertices.astype(np.float64)
    tris = mesh.triangles
    shifted = verts - verts.mean(axis=0)
    return float(np.linalg.det(shifted[tris]).sum() / 6.0)


def _sphere_minus_sphere_volume(r_big: float, r_small: float, dist: float) -> float:
    x = (dist * dist + r_big * r_big - r_small * r_small) / (2.0 * dist)
    h1 = r_big - x
    h2 = r_small - (dist - x)
    v_lens = (math.pi / 3.0) * (h1 * h1 * (3.0 * r_big - h1) + h2 * h2 * (3.0 * r_small - h2))
    return (4.0 / 3.0) * math.pi * (r_big**3) - v_lens


def _build_pencil_or_slots(path, cuts: int, way: str) -> None:
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        direction = lambda *c: new("IfcDirection", [float(v) for v in c])
        axis = lambda at, z, x: new("IfcAxis2Placement3D", point(*at), direction(*z), direction(*x))
        square = lambda w, d: new("IfcRectangleProfileDef", E("AREA"), None, None, w, d)
        item = new(
            "IfcExtrudedAreaSolid",
            square(1.0, 1.0),
            axis((0, 0, 0), (0, 0, 1), (1, 0, 0)),
            direction(0, 0, 1),
            6.0,
        )
        for i in range(cuts):
            if way == "round the tip":
                turn = 2.0 * math.pi * i / cuts
                c, s = math.cos(turn), math.sin(turn)
                plane = new(
                    "IfcPlane",
                    axis((0.4 * c, 0.4 * s, 6.0), (0.8 * c, 0.8 * s, 0.6), (-s, c, 0.0)),
                )
                item = new(
                    "IfcBooleanClippingResult",
                    E("DIFFERENCE"),
                    item,
                    new("IfcHalfSpaceSolid", plane, False),
                )
            else:
                slot = new(
                    "IfcExtrudedAreaSolid",
                    square(0.2, 2.0),
                    axis((0.5, 0, 6.0 * (i + 0.25) / cuts), (0, 0, 1), (1, 0, 0)),
                    direction(0, 0, 1),
                    3.0 / cuts,
                )
                item = new("IfcBooleanResult", E("DIFFERENCE"), item, slot)
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None))
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "CSG", [item])],
        )
        new(
            "IfcMember",
            slopifc.generate_global_id(bytes(16)),
            None,
            "box",
            None,
            None,
            place,
            shape,
            None,
            None,
        )
    model.save(path)
    model.close()


@pytest.mark.parametrize("cuts", [32, 48, 128, 400])
def test_many_half_spaces_round_one_tip(tmp_path, cuts):
    """#314: 32..400 half-spaces meeting at one tip all draw cleanly without resource_limit."""
    path = tmp_path / f"tip_{cuts}.ifc"
    _build_pencil_or_slots(path, cuts, "round the tip")
    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9)
        )
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        mesh = g.instance_mesh(0)
        vol = _signed_volume(mesh)
        # 1x1x6 m box with conical bevel around z=6 passing r=0.4 m at slope 4:3.
        assert 5.5 < vol < 6.0


def test_400_disjoint_slots_remain_drawn(tmp_path):
    """#314: 400 disjoint slot cuts remain fast and accurate."""
    path = tmp_path / "slots_400.ifc"
    _build_pencil_or_slots(path, 400, "apart from each other")
    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9)
        )
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        vol = _signed_volume(g.instance_mesh(0))
        # Each slot removes 0.1 x 1.0 x (3 / 400) m^3 => total removed = 0.3 m^3.
        assert vol == pytest.approx(5.7, rel=1e-3)


@pytest.mark.parametrize("radius", [2.4, 10.0, 54.0])
def test_large_sphere_cut_by_half_space_at_default_quality(tmp_path, radius):
    """#301: spheres > 2.3 m cut by IfcHalfSpaceSolid draw at 0.5 mm chord error."""
    text = f"""ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#10=IFCSPHERE(#4,{radius});#11=IFCPLANE(#4);#12=IFCHALFSPACESOLID(#11,.F.);#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#12);
#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Dome',$,$,#7,#21,$,$);
ENDSEC;END-ISO-10303-21;"""
    path = tmp_path / f"half_sphere_{radius}.ifc"
    path.write_text(text, encoding="utf-8")
    with slopifc.open(path) as model:
        g = model.prepare_geometry(
            GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=4,
                curve_quality=CurveQuality(chord_error_metres=0.0005),
            )
        )
        assert len(g.instances.entity_indices) == 1
        assert g.report["records"] == []
        vol = _signed_volume(g.instance_mesh(0))
        expected = (2.0 / 3.0) * math.pi * (radius**3)
        assert vol == pytest.approx(expected, rel=1e-2)


@pytest.mark.parametrize("radius,expect_coarsened", [(2.4, False), (10.0, False), (54.0, True)])
def test_large_sphere_cut_by_smaller_sphere_coarsens_cleanly(tmp_path, radius, expect_coarsened):
    """#301: large sphere minus smaller sphere at 0.5 mm draws cleanly (coarsening with resource_limit when needed)."""
    r_small = 0.4 * radius
    text = f"""ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPROJECT('00000000000000000001',$,'P',$,$,$,$,(#2),#3);#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);#3=IFCUNITASSIGNMENT((#5));#4=IFCAXIS2PLACEMENT3D(#6,$,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));#7=IFCLOCALPLACEMENT($,#4);
#8=IFCCARTESIANPOINT(({radius},0.,0.));#9=IFCAXIS2PLACEMENT3D(#8,$,$);
#10=IFCSPHERE(#4,{radius});#11=IFCSPHERE(#9,{r_small});#13=IFCBOOLEANRESULT(.DIFFERENCE.,#10,#11);
#20=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#13));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#22=IFCBUILDINGELEMENTPROXY('00000000000000000002',$,'Dome',$,$,#7,#21,$,$);
ENDSEC;END-ISO-10303-21;"""
    path = tmp_path / f"sphere_minus_sphere_{radius}.ifc"
    path.write_text(text, encoding="utf-8")
    with slopifc.open(path) as model:
        g = model.prepare_geometry(
            GeometryOptions(
                diagnostics="best_effort",
                diagnostic_capacity=4,
                curve_quality=CurveQuality(chord_error_metres=0.0005),
            )
        )
        assert len(g.instances.entity_indices) == 1
        reasons = [(r["reason"], r["detail"]) for r in g.report["records"]]
        if expect_coarsened:
            assert ("resource_limit", "resource_limit") in reasons
        else:
            assert reasons == [] or ("resource_limit", "resource_limit") in reasons
        vol = _signed_volume(g.instance_mesh(0))
        expected = _sphere_minus_sphere_volume(radius, r_small, radius)
        assert vol == pytest.approx(expected, rel=2e-2)


@pytest.mark.parametrize("chord,angle", [(0.0005, 0.35), (0.002, 0.8)])
def test_twisted_bspline_boolean_coarsens_cleanly(tmp_path, chord, angle):
    """#315: two 5-deg twisted leaning ruled B-spline AdvancedBreps subtract cleanly at 0.5 mm and 2.0 mm."""
    path = tmp_path / f"twisted_{int(chord * 1e4)}.ifc"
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
        a = oval(0.0, 1.5, twist)
        b = oval(3.0, -1.5, -twist)
        cut = new("IfcBooleanResult", E("DIFFERENCE"), b, a)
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
            "other minus one",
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
                curve_quality=CurveQuality(chord, angle),
            )
        )
        assert len(g.instances.entity_indices) == 1
        reasons = [(r["reason"], r["detail"]) for r in g.report["records"]]
        assert ("resource_limit", "resource_limit") in reasons
        vol = _signed_volume(g.instance_mesh(0))
        assert vol == pytest.approx(57.2, abs=1.0)
