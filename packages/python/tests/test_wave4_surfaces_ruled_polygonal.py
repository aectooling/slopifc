"""Regression tests for Wave 4 PR M (#293, #313, #308)."""

from __future__ import annotations

import math
import time

import numpy as np
import pytest

import slopifc
from slopifc import DERIVED, CurveQuality, Enumeration as E, GeometryOptions, Ref


def _dome_model(tmp_path):
    model = slopifc.create("IFC4X3_ADD2")
    ids = model.bootstrap(
        "case", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    tx = model.transaction().begin()
    new = lambda kind, *a: Ref(tx.create_typed(kind, a))
    point = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
    direction = lambda *c: new("IfcDirection", [float(v) for v in c])
    axes = lambda z=(0, 0, 1): new(
        "IfcAxis2Placement3D", point(0, 0, 0), direction(*z), direction(1, 0, 0)
    )

    def dome(bow: float):
        z = lambda i, j: 40 / 9 if i in (1, 2) and j in (1, 2) else 0
        net = [
            [
                point(
                    10 * i / 3,
                    10 * j / 3 - (bow if j == 0 and i in (1, 2) else 0),
                    z(i, j),
                )
                for j in range(4)
            ]
            for i in range(4)
        ]
        corners = [net[0][0], net[3][0], net[3][3], net[0][3]]
        vertices = [new("IfcVertexPoint", c) for c in corners]
        line = lambda k, d: new("IfcLine", corners[k], new("IfcVector", direction(*d), 1.0))
        front = new(
            "IfcBSplineCurveWithKnots",
            3,
            [r[0] for r in net],
            E("UNSPECIFIED"),
            False,
            False,
            [4, 4],
            [0.0, 1.0],
            E("UNSPECIFIED"),
        )
        curves = [front, line(1, (0, 1, 0)), line(2, (-1, 0, 0)), line(3, (0, -1, 0))]
        edges = [
            new("IfcEdgeCurve", vertices[k], vertices[(k + 1) % 4], c, True)
            for k, c in enumerate(curves)
        ]

        def face(surface, way):
            loop = new(
                "IfcEdgeLoop",
                [
                    new("IfcOrientedEdge", DERIVED, DERIVED, e, way)
                    for e in (edges if way else edges[::-1])
                ],
            )
            return new("IfcAdvancedFace", [new("IfcFaceOuterBound", loop, True)], surface, True)

        surface = new(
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
        return face(surface, True), face(new("IfcPlane", axes((0, 0, -1))), False), surface, edges

    for name, bow in (("straight", 0.0), ("bent", 1.0)):
        curved_face, planar_face, surf, edges = dome(bow)
        items = {
            "AdvancedBrep": new("IfcAdvancedBrep", new("IfcClosedShell", [curved_face, planar_face])),
            "SurfaceModel": new("IfcShellBasedSurfaceModel", [new("IfcOpenShell", [curved_face])]),
            "FaceBasedModel": new(
                "IfcFaceBasedSurfaceModel", [new("IfcConnectedFaceSet", [curved_face])]
            ),
            "PlanarSurfaceModel": new(
                "IfcShellBasedSurfaceModel", [new("IfcOpenShell", [planar_face])]
            ),
        }
        for kind, item in items.items():
            rep_type = "AdvancedBrep" if kind == "AdvancedBrep" else "SurfaceModel"
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(ids.body_context), "Body", rep_type, [item])],
            )
            roof = new(
                "IfcRoof",
                slopifc.generate_global_id(),
                None,
                f"{name},{kind}",
                None,
                None,
                new("IfcLocalPlacement", None, axes()),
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
                [roof],
                Ref(ids.storey),
            )
        if bow == 0.0:
            unsup_surf = new("IfcRectangularTrimmedSurface", surf, 0.0, 0.0, 1.0, 1.0, True, True)
            unsup_loop = new(
                "IfcEdgeLoop", [new("IfcOrientedEdge", DERIVED, DERIVED, e, True) for e in edges]
            )
            unsup_face = new(
                "IfcAdvancedFace", [new("IfcFaceOuterBound", unsup_loop, True)], unsup_surf, True
            )
            unsup_item = new("IfcShellBasedSurfaceModel", [new("IfcOpenShell", [unsup_face])])
            unsup_shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(ids.body_context), "Body", "SurfaceModel", [unsup_item])],
            )
            unsup_roof = new(
                "IfcRoof",
                slopifc.generate_global_id(),
                None,
                "unsupported,SurfaceModel",
                None,
                None,
                new("IfcLocalPlacement", None, axes()),
                unsup_shape,
                None,
                None,
            )
            new(
                "IfcRelContainedInSpatialStructure",
                slopifc.generate_global_id(),
                None,
                None,
                None,
                [unsup_roof],
                Ref(ids.storey),
            )

    tx.publish()
    path = tmp_path / "dome293.ifc"
    model.save(str(path))
    model.close()
    return path


def test_curved_advanced_face_in_surface_model_293(tmp_path):
    path = _dome_model(tmp_path)
    with slopifc.open(str(path)) as model:
        by_name = {r.Name: r for r in model.by_type("IfcRoof")}
        for bow_name, expected_ymin in (("straight", 0.0), ("bent", -0.75)):
            for kind in ("AdvancedBrep", "SurfaceModel", "FaceBasedModel"):
                roof = by_name[f"{bow_name},{kind}"]
                g = model.prepare_geometry(
                    GeometryOptions(express_ids=[roof.id], diagnostics="best_effort", diagnostic_capacity=9)
                )
                assert g.report["records"] == []
                assert g.report["counts"]["products"]["complete"] == 1
                mesh = g.instance_mesh(0)
                assert len(mesh.triangles) > 1000
                assert mesh.vertices[:, 2].max() == pytest.approx(2.50, abs=0.01)
                assert mesh.vertices[:, 1].min() == pytest.approx(expected_ymin, abs=0.01)

            planar = by_name[f"{bow_name},PlanarSurfaceModel"]
            g = model.prepare_geometry(
                GeometryOptions(express_ids=[planar.id], diagnostics="best_effort", diagnostic_capacity=9)
            )
            assert g.report["records"] == []
            mesh = g.instance_mesh(0)
            assert np.abs(mesh.vertices[:, 2]).max() <= 1e-5
            assert mesh.vertices[:, 1].min() == pytest.approx(expected_ymin, abs=0.01)

        unsup = by_name["unsupported,SurfaceModel"]
        g = model.prepare_geometry(
            GeometryOptions(express_ids=[unsup.id], diagnostics="best_effort", diagnostic_capacity=9)
        )
        assert len(g.instances) == 0
        assert any(r["reason"] == "unsupported_item" for r in g.report["records"])


def _write_leaning_oval(path, size: float, one: bool):
    model = slopifc.create("IFC4")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        point = lambda *c: new("IfcCartesianPoint", [round(float(v), 9) for v in c])
        axes = lambda z: new("IfcAxis2Placement3D", point(0, 0, z), None, None)
        net = [(size / 2 * math.cos(math.pi * i / 3), 0.3 * size * math.sin(math.pi * i / 3)) for i in range(6)]
        parts = ((1 / 6, 4 / 6, 1 / 6, 0), (0, 2 / 3, 1 / 3, 0), (0, 1 / 3, 2 / 3, 0))
        curve = [
            [sum(w * net[(i + k) % 6][j] for k, w in enumerate(row)) for j in (0, 1)]
            for i in range(6)
            for row in parts
        ]
        rows = [[point(x + lean, y, z) for x, y in curve] for lean, z in ((-4, 0), (4, 16))]
        for row in rows:
            row.append(row[0])
        knots = [4, 3, 3, 3, 3, 3, 4], [float(i) for i in range(7)]

        def edge(a, b, c):
            e = new("IfcEdgeCurve", a, b, c, True)
            return [new("IfcOrientedEdge", DERIVED, DERIVED, e, way) for way in (True, False)]

        face = lambda loop, on, same: new(
            "IfcAdvancedFace", [new("IfcFaceOuterBound", new("IfcEdgeLoop", loop), True)], on, same
        )
        spline = lambda row, k, closed: new(
            "IfcBSplineCurveWithKnots", 3, row, E("UNSPECIFIED"), closed, False, *k, E("UNSPECIFIED")
        )
        step, count = (18, 1) if one else (3, 6)
        sides = [
            new(
                "IfcBSplineSurfaceWithKnots",
                3,
                1,
                [[p, q] for p, q in zip(*(row[i * step : (i + 1) * step + 1] for row in rows))],
                E("UNSPECIFIED"),
                one,
                False,
                False,
                knots[0] if one else [4, 4],
                [2, 2],
                knots[1] if one else [0.0, 1.0],
                [0.0, 1.0],
                E("UNSPECIFIED"),
            )
            for i in range(count)
        ]
        ends = [[new("IfcVertexPoint", row[i * step]) for i in range(count)] for row in rows]
        rings = [
            [
                edge(
                    v[i],
                    v[(i + 1) % count],
                    spline(
                        row[i * step : (i + 1) * step + 1],
                        knots if one else ([4, 4], [0.0, 1.0]),
                        one,
                    ),
                )
                for i in range(count)
            ]
            for v, row in zip(ends, rows)
        ]
        up = [
            edge(ends[0][i], ends[1][i], new("IfcPolyline", [rows[0][i * step], rows[1][i * step]]))
            for i in range(count)
        ]
        faces = [
            face([rings[0][i][0], up[(i + 1) % count][0], rings[1][i][1], up[i][1]], sides[i], True)
            for i in range(count)
        ]
        faces += [
            face([r[1] for r in rings[0][::-1]], new("IfcPlane", axes(0)), False),
            face([r[0] for r in rings[1]], new("IfcPlane", axes(16)), True),
        ]
        item = new("IfcAdvancedBrep", new("IfcClosedShell", faces))
        shape = new(
            "IfcProductDefinitionShape",
            None,
            None,
            [new("IfcShapeRepresentation", body, "Body", "AdvancedBrep", [item])],
        )
        place = new("IfcLocalPlacement", None, axes(0))
        new(
            "IfcBuildingElementProxy",
            slopifc.generate_global_id(bytes(16)),
            None,
            "Body",
            None,
            None,
            place,
            shape,
            None,
            None,
        )
    model.save(str(path))
    model.close()


def test_closed_ruled_bspline_face_fast_and_exact_313(tmp_path):
    results = {}
    for one in (True, False):
        ifc_path = tmp_path / f"ruled_{'one' if one else 'six'}.ifc"
        _write_leaning_oval(ifc_path, 12.0, one)
        with slopifc.open(str(ifc_path)) as model:
            t0 = time.perf_counter()
            g = model.prepare_geometry(
                GeometryOptions(
                    diagnostics="best_effort",
                    diagnostic_capacity=9,
                    curve_quality=CurveQuality(0.0005, 0.35),
                )
            )
            elapsed = time.perf_counter() - t0
            assert g.report["records"] == []
            m = g.instance_mesh(0)
            volume = float(
                np.linalg.det((m.vertices - m.vertices.mean(0))[m.triangles].astype(float)).sum() / 6
            )
            results[one] = (len(m.triangles), volume, elapsed)

    one_tris, one_vol, one_s = results[True]
    six_tris, six_vol, _ = results[False]
    assert one_tris == six_tris
    assert one_tris >= 1500
    assert one_vol == pytest.approx(750.7, abs=0.5)
    assert one_vol == pytest.approx(six_vol, abs=0.1)
    assert one_s < 0.5


def test_large_polygonal_face_set_within_default_scratch_limit_308(tmp_path):
    side = 370
    n = side + 1
    x, y = (v.ravel() / 10 for v in np.meshgrid(np.arange(n), np.arange(n), indexing="ij"))
    points = np.round(np.stack([x, y, np.sin(x)], 1), 6)
    a = (np.arange(side)[:, None] * n + np.arange(side)).ravel()
    corners = np.concatenate(
        [np.stack([a, a + n, a + n + 1], 1), np.stack([a, a + n + 1, a + 1], 1)]
    )
    model = slopifc.create("IFC4")
    ids = model.bootstrap(
        "P", spatial={"site": "S", "building": "B", "storey": "G"}
    ).created_ids.bootstrap
    with model.transaction() as tx:
        rows = [("IfcIndexedPolygonalFace", (row,)) for row in (corners + 1).tolist()]
        faces = [
            Ref(i)
            for k in range(0, len(rows), 1000)
            for i in tx.create_typed_many(rows[k : k + 1000])
        ]
        item = tx.create_typed(
            "IfcPolygonalFaceSet",
            (Ref(tx.create_typed("IfcCartesianPointList3D", (points.tolist(),))), False, faces, None),
        )
        tx.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [ids.storey],
                "body_context": ids.body_context,
                "placements": [[0.0, 0, 0]],
                "items": [int(item)],
                "item_offsets": [0, 1],
            }
        )
    ifc_path = tmp_path / "pfs308.ifc"
    model.save(str(ifc_path))
    model.close()

    with slopifc.open(str(ifc_path)) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=1)
        )
        assert g.report["records"] == []
        assert len(g.instances) == 1
        assert len(g.instance_mesh(0).triangles) == len(corners)


def test_polygonal_face_set_large_coords_and_unused_points_308(tmp_path):
    # Large coordinates (X = 1e8..1e8+1) + unused point colliding in f32 must rebase cleanly in strict mode.
    for coloured in (False, True):
        colour_lines = (
            "#23=IFCCOLOURRGBLIST(((0.8,0.2,0.2)));\n#24=IFCINDEXEDCOLOURMAP(#22,$,#23,(1));\n"
            if coloured
            else ""
        )
        ifc = f"""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#4=IFCLOCALPLACEMENT($,#2);
#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#11=IFCUNITASSIGNMENT((#10));
#12=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#3),#11);
#20=IFCCARTESIANPOINTLIST3D(((100000000.,0.,0.),(100000000.,0.,0.),(100000001.,0.,0.),(100000001.,1.,0.),(100000000.,1.,0.)));
#21=IFCINDEXEDPOLYGONALFACE((2,3,4,5));
#22=IFCPOLYGONALFACESET(#20,.F.,(#21),$);
{colour_lines}#25=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#22));
#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));
#27=IFCCOVERING('0000000000000000000002',$,'far',$,$,#4,#26,$,$);
ENDSEC;END-ISO-10303-21;
"""
        with slopifc.open_bytes(ifc.encode()) as model:
            g = model.prepare_geometry(GeometryOptions(diagnostics="strict"))
            assert len(g.instances) == 1
            assert len(g.instance_mesh(0).triangles) == 2

    # Unused outlier (9999, 8888, 7777) must not appear in vertex count or mesh bounds.
    for coloured in (False, True):
        colour_lines = (
            "#23=IFCCOLOURRGBLIST(((0.2,0.7,0.3)));\n#24=IFCINDEXEDCOLOURMAP(#22,$,#23,(1));\n"
            if coloured
            else ""
        )
        ifc = f"""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#4=IFCLOCALPLACEMENT($,#2);
#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#11=IFCUNITASSIGNMENT((#10));
#12=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#3),#11);
#20=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,1.,0.),(9999.,8888.,7777.)));
#21=IFCINDEXEDPOLYGONALFACE((1,2,3));
#22=IFCPOLYGONALFACESET(#20,.F.,(#21),$);
{colour_lines}#25=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#22));
#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));
#27=IFCCOVERING('0000000000000000000002',$,'unused',$,$,#4,#26,$,$);
ENDSEC;END-ISO-10303-21;
"""
        with slopifc.open_bytes(ifc.encode()) as model:
            g = model.prepare_geometry(GeometryOptions(diagnostics="strict"))
            m = g.instance_mesh(0)
            assert len(m.vertices) == 3
            assert np.allclose(m.vertices.max(axis=0), [2.0, 1.0, 0.0], atol=1e-4)


def test_surface_model_curve_quality_coarsening_and_malformed_293():
    # Caller CurveQuality changes circle tessellation in IfcShellBasedSurfaceModel.
    disc_ifc = """ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#4=IFCLOCALPLACEMENT($,#2);
#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#11=IFCUNITASSIGNMENT((#10));
#12=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#3),#11);
#20=IFCCARTESIANPOINT((1.,0.,0.));
#21=IFCVERTEXPOINT(#20);
#22=IFCCIRCLE(#2,1.);
#23=IFCEDGECURVE(#21,#21,#22,.T.);
#24=IFCORIENTEDEDGE(*,*,#23,.T.);
#25=IFCEDGELOOP((#24));
#26=IFCFACEOUTERBOUND(#25,.T.);
#27=IFCPLANE(#2);
#28=IFCADVANCEDFACE((#26),#27,.T.);
#29=IFCOPENSHELL((#28));
#30=IFCSHELLBASEDSURFACEMODEL((#29));
#31=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#30));
#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));
#33=IFCCOVERING('0000000000000000000002',$,'disc',$,$,#4,#32,$,$);
ENDSEC;END-ISO-10303-21;
"""
    with slopifc.open_bytes(disc_ifc.encode()) as model:
        coarse = model.prepare_geometry(
            GeometryOptions(diagnostics="strict", curve_quality=CurveQuality(0.05, 0.35))
        )
        fine = model.prepare_geometry(
            GeometryOptions(diagnostics="strict", curve_quality=CurveQuality(0.00001, 0.35))
        )
        assert len(coarse.instance_mesh(0).triangles) < 30
        assert len(fine.instance_mesh(0).triangles) > 500

    # 2,000 m radius circular trim coarsens in best_effort with resource_limit and fails strict.
    huge_ifc = disc_ifc.replace("(1.,0.,0.)", "(2000.,0.,0.)").replace("IFCCIRCLE(#2,1.)", "IFCCIRCLE(#2,2000.)")
    with slopifc.open_bytes(huge_ifc.encode()) as model:
        be = model.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9, curve_quality=CurveQuality(0.0005, 0.35))
        )
        assert any(r["reason"] == "resource_limit" for r in be.report["records"])
        with pytest.raises(slopifc.GeometryError):
            model.prepare_geometry(
                GeometryOptions(diagnostics="strict", curve_quality=CurveQuality(0.0005, 0.35))
            )


def test_surface_model_opening_quality_and_empty_shell_293():
    cyl_opening_ifc = """ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#4=IFCLOCALPLACEMENT($,#2);
#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#11=IFCUNITASSIGNMENT((#10));
#12=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#3),#11);
#20=IFCCARTESIANPOINT((0.,0.,4.));
#21=IFCAXIS2PLACEMENT3D(#20,$,$);
#22=IFCCARTESIANPOINT((1.,0.,0.));
#23=IFCCARTESIANPOINT((1.,0.,4.));
#24=IFCVERTEXPOINT(#22);
#25=IFCVERTEXPOINT(#23);
#26=IFCCIRCLE(#2,1.);
#27=IFCCIRCLE(#21,1.);
#28=IFCPOLYLINE((#22,#23));
#29=IFCEDGECURVE(#24,#24,#26,.T.);
#30=IFCEDGECURVE(#25,#25,#27,.T.);
#31=IFCEDGECURVE(#24,#25,#28,.T.);
#32=IFCORIENTEDEDGE(*,*,#29,.T.);#33=IFCORIENTEDEDGE(*,*,#31,.T.);#34=IFCORIENTEDEDGE(*,*,#30,.F.);#35=IFCORIENTEDEDGE(*,*,#31,.F.);
#36=IFCEDGELOOP((#32,#33,#34,#35));
#37=IFCFACEOUTERBOUND(#36,.T.);
#38=IFCCYLINDRICALSURFACE(#2,1.);
#39=IFCADVANCEDFACE((#37),#38,.T.);
#40=IFCORIENTEDEDGE(*,*,#29,.F.);#41=IFCEDGELOOP((#40));#42=IFCFACEOUTERBOUND(#41,.T.);#43=IFCPLANE(#2);#44=IFCADVANCEDFACE((#42),#43,.F.);
#45=IFCORIENTEDEDGE(*,*,#30,.T.);#46=IFCEDGELOOP((#45));#47=IFCFACEOUTERBOUND(#46,.T.);#48=IFCPLANE(#21);#49=IFCADVANCEDFACE((#47),#48,.T.);
#50=IFCCLOSEDSHELL((#39,#44,#49));
#51=IFCSHELLBASEDSURFACEMODEL((#50));
#52=IFCSHAPEREPRESENTATION(#3,'Body','SurfaceModel',(#51));
#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));
#54=IFCWALL('0000000000000000000002',$,'cyl',$,$,#4,#53,$,$);
#60=IFCCARTESIANPOINT((0.,0.,1.));
#61=IFCAXIS2PLACEMENT3D(#60,$,$);
#62=IFCDIRECTION((0.,0.,1.));
#63=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,3.,0.5);
#64=IFCEXTRUDEDAREASOLID(#63,#61,#62,2.);
#65=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#64));
#66=IFCPRODUCTDEFINITIONSHAPE($,$,(#65));
#67=IFCOPENINGELEMENT('0000000000000000000003',$,'slot',$,$,#4,#66,$,$);
#68=IFCRELVOIDSELEMENT('0000000000000000000004',$,$,$,#54,#67);
ENDSEC;END-ISO-10303-21;
"""
    with slopifc.open_bytes(cyl_opening_ifc.encode()) as model:
        coarse = model.prepare_geometry(
            GeometryOptions(diagnostics="strict", curve_quality=CurveQuality(0.05, 0.35))
        )
        fine = model.prepare_geometry(
            GeometryOptions(diagnostics="strict", curve_quality=CurveQuality(0.00001, 0.35))
        )
        assert len(coarse.instance_mesh(0).triangles) < 120
        assert len(fine.instance_mesh(0).triangles) > 1500
