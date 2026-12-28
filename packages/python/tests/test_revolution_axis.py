"""Revolved area solids at and near the axis (#229)."""

import re
from math import pi, tau

import numpy as np
import pytest

import slopifc
from slopifc import IfcProfileKind as Profile


def revolution(kind, parameters=(), *, points=(), origin=(0, 0, 0), direction=(0, 1, 0), angle=tau, scale=1):
    columns = {
        "profile_kinds": [kind],
        "profile_parameters": [[p * scale for p in parameters] + [0] * (4 - len(parameters))],
        "placements": [(0, 0, 0)],
        "kinds": [slopifc.IfcSweepKind.REVOLUTION],
        "directions": [direction],
        "axis_origins": [[v * scale for v in origin]],
        "depths_or_angles": [angle],
    }
    if points:
        columns.update(ring_points=[(x * scale, y * scale) for x, y in points],
                       ring_offsets=[0, len(points)], profile_ring_offsets=[0, 1])
    return columns


def write_part(path, scale, position=0, *, z=None, **kwargs):
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap("Turned parts", length_prefix="MILLI" if scale == 1000 else None,
                               spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        columns = revolution(scale=scale, **kwargs)
        columns["placements"] = [(position * scale, position * scale, (position if z is None else z) * scale)]
        solid = model.add_swept_solids(columns).created_ids.row_ids[0]
        model.add_products({
            "type_names": ["IfcMember"], "containers": [boot.storey], "body_context": boot.body_context,
            "placements": [(0, 0, 0)], "items": [solid], "item_offsets": [0, 1],
        })
        model.save(path)


def check_mesh(mesh, chi):
    vertices, triangles = mesh.vertices, mesh.triangles
    assert np.isfinite(vertices).all()
    np.testing.assert_allclose(np.linalg.norm(mesh.normals, axis=1), 1, atol=1e-6)
    a, b, c = vertices[triangles].transpose(1, 0, 2)
    normals = np.cross(b - a, c - a)
    assert (np.linalg.norm(normals, axis=1) > 0).all()
    # Each directed edge occurs once and has exactly one opposite.
    u = triangles.astype(np.int64)
    v = np.roll(u, -1, axis=1)
    edges = np.unique(u * len(vertices) + v)
    assert len(edges) == triangles.size
    np.testing.assert_array_equal(edges, np.sort((v * len(vertices) + u).ravel()))
    assert len(vertices) - len(edges) // 2 + len(triangles) == chi
    return np.sum((a - vertices[0]) * normals) / 6


def check_part(path, volume, chi):
    with slopifc.open(path) as model:
        for quality, tolerance in [(slopifc.CurveQuality.adaptive(), 0.045), (slopifc.CurveQuality(0.00005, 0.08), 0.003)]:
            geometry = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=quality))
            assert len(geometry.instances) == 1
            assert check_mesh(geometry.instance_mesh(0), chi) == pytest.approx(volume, rel=tolerance)


def check_oracle(path, volume):
    ifc = pytest.importorskip("ifcopenshell")
    import ifcopenshell.geom
    from ifcopenshell.util.shape import get_volume

    file = ifc.open(str(path))
    settings = ifcopenshell.geom.settings()
    settings.set("mesher-linear-deflection", 0.00001)
    settings.set("mesher-angular-deflection", 0.12)
    shape = ifcopenshell.geom.create_shape(settings, file.by_type("IfcMember")[0])
    assert get_volume(shape.geometry) == pytest.approx(volume, rel=0.005)


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("side,gap", [(0.02, 0), (0.02, 0.0001), (0.02, 0.049), (0.02, 0.051),
                                      (1, 0), (1, 0.049), (1, 0.051), (5, 0.051)])
def test_disc_or_annulus(tmp_path, scale, side, gap):
    path = tmp_path / "disc.ifc"
    square = [(gap, 0), (gap + side, 0), (gap + side, side), (gap, side)]
    write_part(path, scale, kind=Profile.POLYLINE, points=square)
    volume = pi * ((gap + side) ** 2 - gap**2) * side
    check_part(path, volume, 0 if gap else 2)
    if side == 0.02 and gap == 0:
        check_oracle(path, volume)


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("anchor", [0, 100])
@pytest.mark.parametrize("angle", [pi / 2, tau])
def test_oblique_micron_clearance(tmp_path, scale, anchor, angle):
    path = tmp_path / "clearance.ifc"
    origin = (0.6 * anchor, 0.8 * anchor, 0)
    # Keep partial turns small enough for the final float32 render rebase.
    radius = 20 if angle == tau else 0.2
    for gap in (0, 1e-6):
        points = [(0.8*r + 0.6*h, -0.6*r + 0.8*h)
                  for r, h in [(gap, 0), (radius, 0), (radius, 0.02), (gap, 0.02)]]
        write_part(path, scale, kind=Profile.POLYLINE, points=points,
                   direction=(3, 4, 0), origin=origin, angle=angle)
        with slopifc.open(path) as model:
            mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict")).instance_mesh(0)
            volume = check_mesh(mesh, 0 if gap and angle == tau else 2)
            assert volume == pytest.approx(angle / 2 * (radius**2 - gap**2) * 0.02, rel=0.005)
            # Each stationary pole is shared by the entire fan. Ordinary
            # ring vertices belong to at most six triangles.
            incidence = np.bincount(mesh.triangles.ravel())
            assert np.count_nonzero(incidence > 6) == (0 if gap else 2)

    # Move the saved axis 2 µm into the section, bypassing writer validation.
    data = path.read_text()
    x, y = (origin[0] + 1.6e-6) * scale, (origin[1] - 1.2e-6) * scale
    replace_axis(path, data, x, y)
    with slopifc.open(path) as model, pytest.raises(slopifc.GeometryError):
        model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def replace_axis(path, data, x, y):
    data, count = re.subn(r"(#\d+=IFCAXIS1PLACEMENT\()#\d+,",
                          rf"#100=IFCCARTESIANPOINT(({x:.12f},{y:.12f},0.));\n\1#100,", data)
    assert count == 1
    path.write_text(data)


def test_cancelled_revolution_offset(tmp_path):
    path = tmp_path / "offset.ifc"
    # The solid placement cancels the 10 m XY offset of this 20 x 30 mm
    # rectangle. Set the final axis in STEP to bypass writer validation.
    write_part(path, 1, position=-10, kind=Profile.POLYLINE, direction=(3, 4, 0),
               points=[(10, 10), (10.016, 9.988), (10.034, 10.012), (10.018, 10.024)])
    data = path.read_text()
    strict = slopifc.GeometryOptions(diagnostics="strict")
    for gap in (0.001, -1e-9, 0):
        replace_axis(path, data, 10.006 - 0.8 * gap, 10.008 + 0.6 * gap)
        with slopifc.open(path) as model:
            if gap < 0:
                with pytest.raises(slopifc.GeometryError):
                    model.prepare_geometry(strict)
            else:
                mesh = model.prepare_geometry(strict).instance_mesh(0)
                check_mesh(mesh, 0 if gap else 2)


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("shift", [0, -20000])
def test_distant_revolution_bore(tmp_path, scale, shift):
    path = tmp_path / "bore.ifc"
    points = [(shift + x, shift + y) for x, y in [(0.001, 0), (100, 0), (100, 1), (0.001, 1)]]
    write_part(path, scale, position=20000, z=20000, kind=Profile.POLYLINE, points=points,
               origin=(shift, shift, 0))
    data = path.read_text()
    ring = re.search(r"IFCPOLYLINE\(\(([^)]+)\)\)", data)[1]
    ids = ring.split(",")[:-1]
    assert len(ids) == 4
    for start in range(4):
        order = ids[start:] + ids[:start] + [ids[start]]
        path.write_text(data.replace(ring, ",".join(order)))
        with slopifc.open(path) as model:
            mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict")).instance_mesh(0)
            assert check_mesh(mesh, 0) == pytest.approx(pi * (100**2 - 0.001**2), rel=0.01)
            x, y, z = (mesh.vertices - [20000 + shift, 20000 + shift, 20000]).T
            radius = np.hypot(x, z)
            assert radius.min() == pytest.approx(0.001, abs=1e-8)
            assert radius.max() == pytest.approx(100, abs=1e-5)
            np.testing.assert_allclose([y.min(), y.max()], [0, 1], atol=1e-8)


@pytest.mark.parametrize("scale", [1, 1000])
def test_distant_oblique_revolution_partial_cancellation(tmp_path, scale):
    # X cancels the placement, Y does not. The bore needs one common axis
    # point for storage, even though only X signals the loss of precision.
    path = tmp_path / "partial.ifc"
    x, y = -20000, 1000
    points = [(x + 0.8*r + 0.6*h, y - 0.6*r + 0.8*h)
              for r, h in [(0.001, 0), (0.021, 0), (0.021, 0.03), (0.001, 0.03)]]
    write_part(path, scale, position=20000, z=0, kind=Profile.POLYLINE, points=points,
               direction=(3, 4, 0), origin=(x, y, 0))
    with slopifc.open(path) as model:
        mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict")).instance_mesh(0)
        assert check_mesh(mesh, 0) > 0
        dx, dy, dz = (mesh.vertices - [0, 21000, 0]).T
        radius = np.hypot(0.8 * dx - 0.6 * dy, dz)
        np.testing.assert_allclose([radius.min(), radius.max()], [0.001, 0.021], rtol=0, atol=1e-8)


def test_unresolved_oblique_anchor(tmp_path):
    path = tmp_path / "remote.ifc"
    write_part(path, 1, kind=Profile.POLYLINE, direction=(3, 4, 0),
               points=[(0, 0), (16, -12), (16.012, -11.984), (0.012, 0.016)])
    # Projecting this anchor can move the axis by more than a mesh ULP.
    replace_axis(path, path.read_text(), 3e10, 4e10)
    with slopifc.open(path) as model, pytest.raises(slopifc.GeometryError):
        model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("diameter", [0.0213, 0.0483, 0.0603])
def test_hollow_pipe_elbow(tmp_path, scale, diameter):
    path = tmp_path / "elbow.ifc"
    radius, bend, wall = diameter / 2, 1.5 * diameter, 0.002
    write_part(path, scale, kind=Profile.CIRCLE_HOLLOW, parameters=(radius, wall),
               angle=pi / 2, origin=(-bend, 0, 0))
    volume = pi * (radius**2 - (radius - wall)**2) * bend * pi / 2
    check_part(path, volume, 0)
    check_oracle(path, volume)


@pytest.mark.parametrize("angle", [pi / 2, tau])
@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("position", [0, 10])
def test_oblique_knob(tmp_path, scale, angle, position):
    path = tmp_path / "knob.ifc"
    # A 10 mm shaft and a 20 mm head, in an oblique local frame.
    profile = [(0, 0), (0, 0.03), (0.02, 0.03), (0.02, 0.02), (0.01, 0.02), (0.01, 0)]
    points = [(0.8*r + 0.6*h, -0.6*r + 0.8*h) for r, h in profile]
    write_part(path, scale, kind=Profile.POLYLINE, points=points, direction=(-3, -4, 0),
               origin=(0.006, 0.008, 0), angle=angle, position=position)
    volume = angle / 2 * (0.01**2 * 0.02 + 0.02**2 * 0.01)
    check_part(path, volume, 2)
    check_oracle(path, volume)


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("angle", [pi / 2, tau])
@pytest.mark.parametrize("shift", [10, 20, 100])
def test_translated_oblique_knob(tmp_path, scale, angle, shift):
    path = tmp_path / "translated.ifc"
    profile = [(0, 0), (0, 0.03), (0.02, 0.03), (0.02, 0.02), (0.01, 0.02), (0.01, 0)]
    points = [(shift + 0.8*r + 0.6*h, shift - 0.6*r + 0.8*h) for r, h in profile]
    options = dict(kind=Profile.POLYLINE, points=points, direction=(-3, -4, 0), angle=angle)

    def origin(gap):
        return (shift + 0.006 - 0.8*gap, shift + 0.008 + 0.6*gap, 0)

    for gap in (0, 1e-5):
        # Keep the small bore near world XY zero for float32 storage.
        position = (0 if gap else 100) - shift
        z = 0 if gap else position
        write_part(path, scale, position=position, z=z, origin=origin(gap), **options)
        volume = angle / 2 * sum(((r + gap)**2 - gap**2) * h for r, h in [(0.01, 0.02), (0.02, 0.01)])
        check_part(path, volume, 0 if gap and angle == tau else 2)
        with slopifc.open(path) as model:
            mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict")).instance_mesh(0)
            x, y, height = (mesh.vertices - np.array([position + shift, position + shift, z])).T
            radius = np.hypot(0.8*x - 0.6*y + gap, height)
            if gap:
                assert radius.min() == pytest.approx(gap, abs=1e-8)
            else:
                assert np.count_nonzero(radius < 1e-5) == 2
            if angle == pi / 2:
                assert height.max() == pytest.approx(0.02 + gap, abs=1e-5)

    with slopifc.create("IFC4") as model:
        model.bootstrap("P", length_prefix="MILLI" if scale == 1000 else None)
        revision = model.get_revision()
        for gap in (-1e-5, -1e-12):
            with pytest.raises(slopifc.IfcEditError, match="RevolutionAxisIntersectsProfile"):
                model.add_swept_solids(revolution(scale=scale, origin=origin(gap), **options))
            assert model.get_revision() == revision


@pytest.mark.parametrize("angle", [pi / 2, tau])
def test_isolated_endpoint(tmp_path, angle):
    path = tmp_path / "point.ifc"
    write_part(path, 1, kind=Profile.POLYLINE, points=[(0, 0), (0.02, -0.01), (0.02, 0.01)], angle=angle)
    # Removing two equal cones from a cylinder leaves two thirds of it.
    check_part(path, angle / 2 * 0.02**3 * 2 / 3, 2)


@pytest.mark.parametrize("kind,params,options,error", [
    (Profile.RECTANGLE, (0.02, 0.02), {"origin": (0.009999999, 0, 0)}, "RevolutionAxisIntersectsProfile"),
    (Profile.CIRCLE_HOLLOW, (0.01, 0.001), {"origin": (0.00999, 0, 0)}, "RevolutionAxisIntersectsProfile"),
    (Profile.CIRCLE, (0.01,), {"direction": (3, 4, 0), "origin": (0.008, -0.005, 0)}, "RevolutionAxisIntersectsProfile"),
    (Profile.POLYLINE, (), {"points": [(-1e-12, 0), (1, 0), (1, 1), (0, 1)]}, "RevolutionAxisIntersectsProfile"),
    (Profile.RECTANGLE, (1, 1), {"direction": (1, 1, 0), "origin": (1e18, 1e18, 0)}, "RevolutionAxisTooCloseToProfile"),
    (Profile.CIRCLE, (1,), {"origin": (1, 0, 1)}, "InvalidRevolutionAxis"),
    (Profile.CIRCLE, (1,), {"direction": (1, 0, 1)}, "InvalidRevolutionAxis"),
    (Profile.CIRCLE, (1,), {"origin": (1, 0, 0), "angle": tau + 0.001}, "InvalidRevolutionAngle"),
])
def test_invalid_revolution_is_atomic(kind, params, options, error):
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        revision = model.get_revision()
        with pytest.raises(slopifc.IfcEditError, match=error):
            model.add_swept_solids(revolution(kind, params, **options))
        assert model.get_revision() == revision


@pytest.mark.parametrize("angle", [pi, tau])
def test_centred_rectangle_at_axis_and_disc_normals(tmp_path, angle):
    path = tmp_path / "rectangle.ifc"
    write_part(path, 1, kind=Profile.RECTANGLE, parameters=(0.02, 0.02), origin=(0.01, 0, 0), angle=angle)
    check_part(path, angle / 2 * 0.02**3, 2)
    if angle == tau:
        with slopifc.open(path) as model:
            mesh = model.prepare_geometry().instance_mesh(0)
            radial = mesh.vertices - (0.01, 0, 0)
            radial[:, 1] = 0
            poles = np.linalg.norm(radial, axis=1) < 1e-8
            assert poles.sum() == 2
            np.testing.assert_allclose(mesh.normals[poles, 1], np.sign(mesh.vertices[poles, 1]))
            assert (np.sum(mesh.normals[~poles] * radial[~poles], axis=1) > 0).all()


def test_mixed_batch_then_crossing_on_second_row():
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        disc = revolution(Profile.RECTANGLE, (0.02, 0.02), origin=(-0.01, 0, 0))
        bend = revolution(Profile.CIRCLE_HOLLOW, (0.02415, 0.002), origin=(-0.07245, 0, 0), angle=pi / 2)
        batch = {key: disc[key] + bend[key] for key in disc}
        assert len(model.add_swept_solids(batch).created_ids.row_ids) == 2
        revision = model.get_revision()
        batch["axis_origins"][1] = (-0.02414, 0, 0)
        with pytest.raises(slopifc.IfcEditError, match='RevolutionAxisIntersectsProfile.*axisOrigins.*row 1'):
            model.add_swept_solids(batch)
        assert model.get_revision() == revision


def test_conversion_based_degree_limit():
    data = b"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('degrees.ifc','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);
#3=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);
#4=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#2);
#5=IFCCONVERSIONBASEDUNIT(#3,.PLANEANGLEUNIT.,'DEGREE',#4);
#6=IFCUNITASSIGNMENT((#1,#5));
ENDSEC;
END-ISO-10303-21;"""
    with slopifc.edit.open_for_edit_bytes(data) as model:
        disc = revolution(Profile.RECTANGLE, (20, 20), origin=(-10, 0, 0), angle=360)
        assert len(model.add_swept_solids(disc).created_ids.row_ids) == 1
        disc["depths_or_angles"] = [360.01]
        with pytest.raises(slopifc.IfcEditError, match="InvalidRevolutionAngle"):
            model.add_swept_solids(disc)


@pytest.mark.parametrize("angle", [pi / 2, tau])
def test_tangent_circle(tmp_path, angle):
    path = tmp_path / "tangent.ifc"
    radius = 0.01
    write_part(path, 1, kind=Profile.CIRCLE, parameters=(radius,), origin=(radius, 0, 0), angle=angle)
    volume = pi * radius**3 * angle
    check_part(path, volume, 2)
    check_oracle(path, volume)


@pytest.mark.parametrize("angle", [pi / 2, tau])
@pytest.mark.parametrize("direction,origin", [((1, 0, 0), (0, 0.01, 0)), ((3, 4, 0), (-0.008, 0.006, 0))])
@pytest.mark.parametrize("hollow", [False, True])
def test_tangent_between_circle_samples(tmp_path, angle, direction, origin, hollow):
    path = tmp_path / "tangent.ifc"
    write_part(path, 1000, kind=Profile.CIRCLE_HOLLOW if hollow else Profile.CIRCLE,
               parameters=(0.01, 0.002) if hollow else (0.01,), origin=origin, direction=direction, angle=angle)
    # A polygon missing the pole may have almost the right volume and still have a bore.
    expected = pi * (0.01**2 - (0.008**2 if hollow else 0)) * 0.01 * angle
    with slopifc.open(path) as model:
        for quality, rel in [(None, 0.065), (slopifc.CurveQuality(0.00005, 0.08), 0.003)]:
            mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=quality)).instance_mesh(0)
            assert check_mesh(mesh, 0 if hollow and angle < tau else 2) == pytest.approx(expected, rel=rel)
            assert np.count_nonzero(np.linalg.norm(mesh.vertices - origin, axis=1) < 1e-8) == (2 if angle == tau else 1)


def write_conic(path, shape, gap, angle=tau):
    # Exercise the reader independently of add_swept_solids, including
    # crossings that would be rejected by the builder.
    rx, ry = (0.01, 0.01) if shape in ("circle", "void") else (0.02, 0.01)
    area_factor = 1.0
    support = np.hypot(0.8 * rx, 0.6 * ry)
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap("Conic", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        with model.transaction() as tx:
            def new(kind, *args):
                return slopifc.Ref(tx.create_typed(kind, args))

            area = slopifc.Enumeration("AREA")
            centre = new("IfcCartesianPoint", [0.003, -0.004])
            frame = new("IfcAxis2Placement2D", centre, new("IfcDirection", [3., 4.]))
            if shape == "circle":
                profile = new("IfcCircleProfileDef", area, None, frame, rx)
            elif shape == "void":
                # A phase shift of the outer curve alone would cut this thin wall.
                inner = rx - 1e-5
                profile = new("IfcArbitraryProfileDefWithVoids", area, None,
                              new("IfcCircle", frame, rx), [new("IfcCircle", frame, inner)])
                area_factor = 1 - (inner / rx)**2
            elif shape == "derived":
                transform = new("IfcCartesianTransformationOperator2DnonUniform",
                                new("IfcDirection", [3., 4.]), None, centre, 2., 1.)
                profile = new("IfcDerivedProfileDef", area, None, new("IfcCircleProfileDef", area, None, None, ry),
                              transform, None)
            elif shape == "curve":
                profile = new("IfcArbitraryClosedProfileDef", area, None, new("IfcEllipse", frame, rx, ry))
            else:
                profile = new("IfcEllipseProfileDef", area, None, frame, rx, ry)
            origin = new("IfcCartesianPoint", [0., float(-0.004 + support + gap), 0.])
            axis = new("IfcAxis1Placement", origin, new("IfcDirection", [1., 0., 0.]))
            position = new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0., 0., 0.]), None, None)
            solid = tx.create_typed("IfcRevolvedAreaSolid", [profile, position, axis, angle])
            tx.add_products({
                "type_names": ["IfcMember"], "containers": [boot.storey], "body_context": boot.body_context,
                "placements": [(0, 0, 0)], "items": [solid], "item_offsets": [0, 1],
            })
        model.save(path)
    return pi * rx * ry * area_factor * (support + gap) * angle


@pytest.mark.parametrize("angle", [pi / 2, tau])
def test_tangent_thin_circular_void(tmp_path, angle):
    path = tmp_path / "thin.ifc"
    volume = write_conic(path, "void", 0, angle)
    # This chord error requires 18 outer segments but only 17 inner ones.
    # Even with a shared start point, mismatched polygons cross the 10 µm wall.
    quality = slopifc.CurveQuality(0.00017018, 0.4, 25)
    with slopifc.open(path) as model:
        mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=quality)).instance_mesh(0)
        assert check_mesh(mesh, 2 if angle == tau else 0) == pytest.approx(volume, rel=0.045)


@pytest.mark.parametrize("shape", ["circle", "ellipse", "curve", "void", "derived"])
def test_conic_support_between_samples(tmp_path, shape):
    path = tmp_path / "conic.ifc"
    for gap, chi in [(0, 2), (1e-6, 0)]:
        volume = write_conic(path, shape, gap)
        check_part(path, volume, chi)
    write_conic(path, shape, -1e-6)
    with slopifc.open(path) as model:
        with pytest.raises(slopifc.GeometryError):
            model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        g = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=4))
        assert len(g.instances) == 0
        assert g.report["records"][0]["detail"] == "invalid_dimension"


def test_tangent_sampling_respects_segment_limit(tmp_path):
    path = tmp_path / "budget.ifc"
    write_part(path, 1, kind=Profile.CIRCLE, parameters=(0.01,), direction=(1, 0, 0), origin=(0, 0.01, 0))
    with slopifc.open(path) as model:
        # ceil(tau / 0.35) = 18 for both the profile and the sweep.
        quality = slopifc.CurveQuality(0.0005, 0.35, 18)
        mesh = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=quality)).instance_mesh(0)
        assert len(mesh.vertices) == 17 * 18 + 2
        g = model.prepare_geometry(slopifc.GeometryOptions(
            diagnostics="best_effort", diagnostic_capacity=4, curve_quality=slopifc.CurveQuality(0.0005, 0.35, 17)))
        assert g.report["records"][0]["reason"] == "resource_limit"
