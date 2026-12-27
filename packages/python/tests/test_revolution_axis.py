"""Revolved area solids at and near the axis (#229)."""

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


def write_part(path, scale, position=0, **kwargs):
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap("Turned parts", length_prefix="MILLI" if scale == 1000 else None,
                               spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        columns = revolution(scale=scale, **kwargs)
        columns["placements"] = [(position * scale,) * 3]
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
