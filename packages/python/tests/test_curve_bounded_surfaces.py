"""Standalone planar Surface3D items from #73, through STEP and the native mesher."""

import numpy as np

import slopifc
from slopifc import Enumeration as E, GeometryOptions, Ref


def test_curve_bounded_surfaces(tmp_path):
    model = slopifc.create("IFC4X3_ADD2")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    tx = model.transaction().begin()

    def new(kind, *args):
        return Ref(tx.create_typed(kind, args))

    def point(*coords):
        return new("IfcCartesianPoint", list(map(float, coords)))

    def line(*coords):
        return new("IfcPolyline", [point(*p) for p in coords])

    # Local (u, v) maps to (10 + u, 20, 30 - v), with normal +Y.
    placement = new(
        "IfcAxis2Placement3D",
        point(10, 20, 30),
        new("IfcDirection", [0.0, 1.0, 0.0]),
        new("IfcDirection", [1.0, 0.0, 0.0]),
    )
    plane = new("IfcPlane", placement)
    outer = line((0, 0), (0, 4), (6, 4), (6, 0), (0, 0))
    left = line((1, 1), (1, 2), (2, 2), (2, 1), (1, 1))
    right = line((3, 1), (3, 3), (5, 3), (5, 1), (3, 1))

    def segment(curve, sense=True, basis=plane):
        return new(
            "IfcCompositeCurveSegment",
            E("CONTINUOUS"),
            sense,
            new("IfcPcurve", basis, curve),
        )

    def boundary(*segments, outer=False):
        kind = "IfcOuterBoundaryCurve" if outer else "IfcBoundaryCurve"
        return new(kind, list(segments), False)

    def bounded(*holes, border=outer):
        return new("IfcCurveBoundedPlane", plane, border, list(holes))

    def surface(*bounds, implicit=False, basis=plane):
        return new("IfcCurveBoundedSurface", basis, list(bounds), implicit)

    first = segment(line((0, 0), (6, 0), (6, 4)))
    second = segment(line((0, 0), (0, 4), (6, 4)), False)
    border = boundary(first, second, outer=True)
    hole = boundary(segment(right))
    valid = {
        "plane": bounded(left, right),
        "surface": surface(hole, border),
        "unmarked": surface(hole, boundary(first, second)),
        "solid patch": bounded(),
    }
    malformed = {
        "open": bounded(border=line((0, 0), (1, 0), (1, 1), (0, 1))),
        "3D": bounded(border=line((0, 0, 0), (2, 0, 0), (1, 1, 0), (0, 0, 0))),
        "crossing": bounded(border=line((0, 0), (3, 2), (0, 2), (2, 0), (0, 0))),
        "outside": bounded(line((7, 1), (8, 1), (8, 2), (7, 1))),
        "gap": surface(boundary(first, segment(line((5, 4), (0, 4), (0, 0))))),
        "wrong plane": surface(
            boundary(segment(outer, basis=new("IfcPlane", placement)))
        ),
        "two outers": surface(border, boundary(segment(left), outer=True)),
    }
    unsupported = {
        "implicit": surface(hole, implicit=True),
        "cylinder": surface(border, basis=new("IfcCylindricalSurface", placement, 1.0)),
        "circle": bounded(
            new("IfcCircle", new("IfcAxis2Placement2D", point(2, 2), None), 0.5)
        ),
    }
    for name, item in (valid | malformed | unsupported).items():
        rep = new("IfcShapeRepresentation", body, "Body", "Surface3D", [item])
        shape = new("IfcProductDefinitionShape", None, None, [rep])
        new(
            "IfcPlate",
            slopifc.generate_global_id(),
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
    path = str(tmp_path / "bounded.ifc")
    model.save(path)
    model.close()

    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99)
        )
        rows = {
            int(g.entities.express_ids[int(r)]): i
            for i, r in enumerate(g.instances.entity_indices)
        }
        plates = {p.Name: p.id for p in file.by_type("IfcPlate")}
        assert set(rows) == {plates[name] for name in valid}, g.report
        for name, pid in plates.items():
            records = [
                (r["reason"], r["detail"])
                for r in g.report["records"]
                if int(r["product_id"]) == pid
            ]
            if name in malformed:
                assert ("invalid_geometry", "invalid_attribute") in records, name
                continue
            if name in unsupported:
                assert ("unsupported_item", "unsupported_type") in records, name
                continue
            assert not records
            mesh = g.instance_mesh(rows[pid])
            v = np.asarray(mesh.vertices, float)
            np.testing.assert_array_equal(v.min(axis=0), [10, 20, 26])
            np.testing.assert_array_equal(v.max(axis=0), [16, 20, 30])
            a, b, c = v[np.asarray(mesh.triangles, int)].transpose(1, 0, 2)
            twice_area = np.cross(b - a, c - a)[:, 1]
            assert (twice_area > 0).all()
            assert twice_area.sum() / 2 == {"plane": 19, "solid patch": 24}.get(
                name, 20
            )

            def covered(u, v):
                p = np.array([10 + u, 20, 30 - v])
                return np.logical_and.reduce(
                    [
                        np.cross(y - x, p - x)[:, 1] >= 0
                        for x, y in ((a, b), (b, c), (c, a))
                    ]
                ).any()

            assert covered(1.5, 1.5) == (name != "plane")
            assert covered(4, 2) == (name == "solid patch")


def test_concave_boundary_limits(tmp_path):
    model = slopifc.create("IFC4X3_ADD2")
    body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
    tx = model.transaction().begin()

    def new(kind, *args):
        return Ref(tx.create_typed(kind, args))

    origin = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
    plane = new("IfcPlane", new("IfcAxis2Placement3D", origin, None, None))
    expected = {}
    for n in (257, 4096, 4097):
        # Indent one vertex of a regular 10 m radius polygon by one metre.
        step = 2 * np.pi / n
        angles = np.arange(n) * step
        xy = 10 * np.column_stack((np.cos(angles), np.sin(angles)))
        xy[0, 0] = 9
        points = [new("IfcCartesianPoint", p.tolist()) for p in xy]
        line = new("IfcPolyline", points + points[:1])
        segment = new(
            "IfcCompositeCurveSegment",
            E("CONTINUOUS"),
            True,
            new("IfcPcurve", plane, line),
        )
        boundary = new("IfcBoundaryCurve", [segment], False)
        for kind, item in (
            ("plane", new("IfcCurveBoundedPlane", plane, line, [])),
            ("surface", new("IfcCurveBoundedSurface", plane, [boundary], False)),
        ):
            name = f"{kind}-{n}"
            rep = new("IfcShapeRepresentation", body, "Body", "Surface3D", [item])
            shape = new("IfcProductDefinitionShape", None, None, [rep])
            new(
                "IfcPlate",
                slopifc.generate_global_id(),
                None,
                name,
                None,
                None,
                None,
                shape,
                None,
                None,
            )
            if n <= 4096:
                # Two of the n triangles from the centre have a shorter radius.
                expected[name] = (50 * n - 10) * np.sin(step)

    tx.publish()
    path = str(tmp_path / "concave.ifc")
    model.save(path)
    model.close()
    with slopifc.open(path) as file:
        g = file.prepare_geometry(
            GeometryOptions(diagnostics="best_effort", diagnostic_capacity=99)
        )
        rows = {
            int(g.entities.express_ids[int(r)]): i
            for i, r in enumerate(g.instances.entity_indices)
        }
        plates = {p.Name: p.id for p in file.by_type("IfcPlate")}
        assert set(rows) == {plates[name] for name in expected}
        for name, pid in plates.items():
            reasons = {
                r["reason"] for r in g.report["records"] if int(r["product_id"]) == pid
            }
            if name not in expected:
                assert "resource_limit" in reasons
                continue
            assert not reasons
            mesh = g.instance_mesh(rows[pid])
            v = np.asarray(mesh.vertices, float)
            a, b, c = v[np.asarray(mesh.triangles, int)].transpose(1, 0, 2)
            areas = np.cross(b - a, c - a)[:, 2] / 2
            assert (areas > 0).all()
            np.testing.assert_allclose(areas.sum(), expected[name], rtol=1e-7)
