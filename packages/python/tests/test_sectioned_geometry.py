"""Placement and signed measures for sectioned members and a graded drain (#73)."""

import math

import numpy as np
import pytest

import slopifc
from slopifc import Enumeration as E, Ref, TypedValue as T


def _mesh(tmp_path, build, representation="AdvancedSweptSolid", *, rejected=None, quality=slopifc.CurveQuality.adaptive()):
    path = tmp_path / "section.ifc"
    with slopifc.create("IFC4X3_ADD2") as model:
        body = Ref(model.bootstrap("case").created_ids.bootstrap.body_context)
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            def point(*xyz):
                return new("IfcCartesianPoint", list(map(float, xyz)))

            def direction(*xyz):
                return new("IfcDirection", list(map(float, xyz)))

            item = build(new, point, direction)
            shape = new("IfcShapeRepresentation", body, "Body", representation, [item])
            product = new("IfcProductDefinitionShape", None, None, [shape])
            place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", point(0, 0, 0), None, None))
            new("IfcMember", slopifc.generate_global_id(), None, "member", None, None, place, product, None, None)
        model.save(path)
    with slopifc.open(path) as file:
        options = slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=10, curve_quality=quality)
        g = file.prepare_geometry(options)
        if rejected:
            assert not len(g.instances.entity_indices)
            assert any(r["reason"] == rejected for r in g.report["records"])
            return
        assert not g.report["records"], g.report
        mesh = g.instance_mesh(0)
        return np.array(mesh.vertices, dtype=float), np.array(mesh.triangles)


def _volume(v, t):
    return np.linalg.det(v[t] - v[0]).sum() / 6


def _at(new, curve, distance, side=None, up=None, along=None):
    expr = new("IfcPointByDistanceExpression", T("IfcLengthMeasure", float(distance)), side, up, along, curve)
    return new("IfcAxis2PlacementLinear", expr, None, None)


def _solid(new, rail, stations):
    box = new("IfcRectangleProfileDef", E("AREA"), None, None, 0.2, 0.1)
    return new("IfcSectionedSolidHorizontal", rail, [box] * len(stations), [_at(new, rail, *s) for s in stations])


@pytest.mark.parametrize("side,up,rise", [(0., 0., 0.), (None, 1., 0.), (1., None, 0.), (-1., 0., 1.)])
def test_section_offsets(tmp_path, side, up, rise):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0, 0, 0), point(0, 4, 0)])
        return _solid(new, line, [(0, side, up), (4, side, (up or 0) + rise)])

    v, t = _mesh(tmp_path, build)
    for y, height in [(0, up or 0), (4, (up or 0) + rise)]:
        cap = v[np.isclose(v[:, 1], y)]
        np.testing.assert_allclose((cap.min(0) + cap.max(0)) / 2, [-(side or 0), y, height], atol=2e-7)
    assert _volume(v, t) == pytest.approx(0.08, rel=2e-6)


def test_offset_interpolates_to_clipped_end(tmp_path):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0, 0, 0), point(4, 0, 0)])
        return _solid(new, line, [(0,), (8, 2., -2.)])

    v, t = _mesh(tmp_path, build)
    cap = v[np.isclose(v[:, 0], 4.)]
    np.testing.assert_allclose((cap.min(0) + cap.max(0)) / 2, [4, 1, -1], atol=2e-7)
    assert _volume(v, t) == pytest.approx(0.08, rel=2e-6)


@pytest.mark.parametrize("origin", [0., 0.1, 5e6])
@pytest.mark.parametrize("side", [-1, 0, 1])
def test_mitre_at_rounded_station(tmp_path, origin, side):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(origin, 0, 0), point(origin + 1.3, 0, 0), point(origin + 1.3, 2, 0)])
        # Put authored sections on either side of the calculated joint and end.
        return _solid(new, line, [(0,), (1.3 + side * 1e-12,), (3.3 + side * 1e-12,)])

    v, t = _mesh(tmp_path, build)
    assert _volume(v, t) == pytest.approx(0.066, rel=2e-6)
    local = v - [origin, 0, 0]
    for corner in ([1.4, -0.1, 0.05], [1.2, 0.1, -0.05], [1.4, 2, 0.05]):
        assert np.linalg.norm(local - corner, axis=1).min() < 3e-7


@pytest.mark.parametrize("turn", [-1, 1])
@pytest.mark.parametrize("rise", [-0.5, 0., 0.5])
@pytest.mark.parametrize("explicit", [False, True])
def test_mitre_vertical_offset_volume(tmp_path, turn, rise, explicit):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0.1, 0, 0), point(1.4, 0, 0), point(1.4, 2 * turn, 0)])
        stations = [(0,), (3.3, None, rise)]
        if explicit:
            stations.insert(1, (1.3, None, 0.))
        return _solid(new, line, stations)

    v, t = _mesh(tmp_path, build)
    # The mitre transfers equal wedges between legs. Translating each
    # vertical fibre leaves its height and the plan footprint unchanged.
    assert _volume(v, t) == pytest.approx(0.2 * 0.1 * 3.3, rel=2e-6)
    if rise == 0:
        assert len(v) == 12
        assert len(t) == 20
    else:
        # Every oriented edge has exactly one opposite, including fan spokes.
        edges = np.concatenate([t[:, [i, (i + 1) % 3]] for i in range(3)])
        directed = set(map(tuple, edges))
        assert len(directed) == len(edges)
        assert all((b, a) in directed for a, b in directed)


@pytest.mark.parametrize("side", [-0.2, 0.2])
def test_mitre_lateral_offset_on_sloping_profile_edge(tmp_path, side):
    def build(new, point, direction):
        rail = new("IfcPolyline", [point(0, 0, 0), point(1.3, 0, 0), point(1.3, 2, 0)])
        corners = [point(-0.1, -0.05), point(0.1, -0.05), point(-0.1, 0.05)]
        outline = new("IfcPolyline", corners + corners[:1])
        profile = new("IfcArbitraryClosedProfileDef", E("AREA"), None, outline)
        places = [_at(new, rail, 0), _at(new, rail, 1.3), _at(new, rail, 3.3, side)]
        return new("IfcSectionedSolidHorizontal", rail, [profile] * 3, places)

    v, t = _mesh(tmp_path, build)
    # The 45-degree mitre shortens each leg by the mean lateral
    # coordinate of its centroid. Only the second leg shifts sideways.
    centroid = -0.1 / 3
    assert _volume(v, t) == pytest.approx(0.01 * (3.3 - 2 * centroid - side / 2), rel=2e-6)


def test_implicit_mitres_with_changing_height_and_quality(tmp_path):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0, 0, 0), point(2, 0, 0), point(2, 2, 0), point(4, 2, 0)])
        return _solid(new, line, [(0,), (6, None, 0.9)])

    coarse, fine = [_mesh(tmp_path, build, quality=slopifc.CurveQuality(chord_error_metres=chord))
                    for chord in (0.002, 0.0005)]
    for v, t in (coarse, fine):
        assert _volume(v, t) == pytest.approx(0.12, rel=2e-6)
    assert len(fine[1]) > len(coarse[1])


@pytest.mark.parametrize("start", [1.3, 1.30002])
def test_survey_mitre_and_distinct_start_cap(tmp_path, start):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(5e6, 0, 0), point(5e6 + 1.3, 0, 0), point(5e6 + 1.3, 2, 0)])
        return _solid(new, line, [(start,), (3.3,)])

    v, t = _mesh(tmp_path, build)
    # A section 20 micrometres beyond the mitre is square to the outgoing leg.
    assert v[:, 1].min() == pytest.approx(-0.1 if start == 1.3 else start - 1.3, abs=2e-7)
    assert _volume(v, t) == pytest.approx(0.02 * (3.3 - start), rel=2e-6)


def test_eight_chords_with_intermediate_mitres(tmp_path):
    length = 16 * 10 * math.sin(0.4 / 16)

    def build(new, point, direction):
        points = [point(10 * math.cos(i / 20), 10 * math.sin(i / 20), 0) for i in range(9)]
        line = new("IfcPolyline", points)
        return _solid(new, line, [(0,), (length,)])

    v, t = _mesh(tmp_path, build)
    assert _volume(v, t) == pytest.approx(0.02 * length, rel=5e-6)
    # The middle mitre extends out from the polyline vertex along its radius.
    radial = np.array([math.cos(0.2), math.sin(0.2), 0.])
    assert (v @ radial).max() == pytest.approx(10 + 0.1 / math.cos(0.025), abs=1e-6)


def test_longitudinal_offset_stays_unsupported(tmp_path):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0, 0, 0), point(4, 0, 0)])
        return _solid(new, line, [(0,), (4, None, None, 1.)])

    _mesh(tmp_path, build, rejected="unsupported_item")


def test_sectioned_surface_offset_area(tmp_path):
    def build(new, point, direction):
        line = new("IfcPolyline", [point(0, 0, 0), point(4, 0, 0)])
        edge = new("IfcPolyline", [point(0, 0), point(2, 0)])
        profile = new("IfcArbitraryOpenProfileDef", E("CURVE"), None, edge)
        places = [_at(new, line, 0), _at(new, line, 4, up=3.)]
        return new("IfcSectionedSurface", line, places, [profile, profile])

    v, t = _mesh(tmp_path, build, "Surface3D")
    a, b, c = v[t].transpose(1, 0, 2)
    assert np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2 == pytest.approx(10.)


@pytest.mark.parametrize("pieces,angle", [(2, 0.), (1, 0.5), (2, 0.5)])
def test_spine_placed_sections(tmp_path, pieces, angle):
    def build(new, point, direction):
        points, places = [], []
        for i in range(3):
            a = angle * i / 2
            p = point(2 - 2 * math.cos(a), 0, 2 * math.sin(a) if angle else i)
            points.append(p)
            places.append(new("IfcAxis2Placement3D", p, direction(math.sin(a), 0, math.cos(a)),
                              direction(math.cos(a), 0, -math.sin(a))))
        lines = [points] if pieces == 1 else [points[:2], points[1:]]
        segments = [new("IfcCompositeCurveSegment", E("DISCONTINUOUS" if i == pieces - 1 else "CONTINUOUS"),
                        True, new("IfcPolyline", pts)) for i, pts in enumerate(lines)]
        rail = new("IfcCompositeCurve", segments, False)
        box = new("IfcRectangleProfileDef", E("AREA"), None, None, 0.4, 0.4)
        return new("IfcSectionedSpine", rail, [box] * 3, places)

    v, t = _mesh(tmp_path, build, "SectionedSpine")
    # Each ruled span is a trapezoid in the bend plane, extruded by 0.4.
    expected = 2 * 0.4**2 * (2 * math.sin(angle / 2) if angle else 1)
    assert _volume(v, t) == pytest.approx(expected, rel=2e-6)
    assert v[:, 2].max() == pytest.approx(2.2 * math.sin(angle) if angle else 2.)


@pytest.mark.parametrize("kind", ["polyline", "IfcLineIndex", "IfcArcIndex", "spline", "parabola"])
def test_distance_rails(tmp_path, kind):
    length = math.sqrt(2) + math.asinh(1) if kind == "parabola" else 4.

    def build(new, point, direction):
        if kind == "polyline":
            rail = new("IfcPolyline", [point(0, 0, 0), point(2, 0, 0), point(2, 2, 0)])
        elif kind in ("spline", "parabola"):
            pts = [point(0, 0, 0), point(1, 1, 0), point(2, 0, 0)] if kind == "parabola" else [
                point(0, 0, 0), point(0.5, 0, 0), point(4, 0, 0)]
            rail = new("IfcBSplineCurveWithKnots", 2, pts, E("UNSPECIFIED"), False, False,
                       [3, 3], [5., 7.], E("UNSPECIFIED"))
        else:
            pts = [[10 * math.cos(a), 10 * math.sin(a), 0.] for a in (0., 0.2, 0.4)]
            if kind == "IfcLineIndex":
                pts = [[0., 0., 0.], [4., 0., 0.]]
            pool = new("IfcCartesianPointList3D", pts, None)
            rail = new("IfcIndexedPolyCurve", pool, [T(kind, (list(range(1, len(pts) + 1)),))], False)
        return _solid(new, rail, [(0,), (length / 2,), (length,)])

    v, t = _mesh(tmp_path, build)
    assert _volume(v, t) == pytest.approx(0.02 * length, rel=0.001)
    if kind == "polyline":
        assert v[:, 0].max() == pytest.approx(2.1)
    elif kind == "parabola":
        assert v[:, 1].max() == pytest.approx(0.6)
    elif kind == "spline":
        assert np.isclose(v[:, 0], 2.).any()


def _single_spine(new, point, end, start_axes, end_axes, placement_end=None):
    p, q = point(0, 0, 0), point(*end)
    segment = new("IfcCompositeCurveSegment", E("DISCONTINUOUS"), True, new("IfcPolyline", [p, q]))
    rail = new("IfcCompositeCurve", [segment], False)
    box = new("IfcRectangleProfileDef", E("AREA"), None, None, 0.4, 0.4)
    places = [new("IfcAxis2Placement3D", p, *start_axes),
              new("IfcAxis2Placement3D", placement_end or q, *end_axes)]
    return new("IfcSectionedSpine", rail, [box, box], places)


@pytest.mark.parametrize("degrees", [-15, -1, 1, 15, 90, 180])
def test_spine_twist_is_diagnosed(tmp_path, degrees):
    def build(new, point, direction):
        a = math.radians(degrees)
        up = direction(0, 0, 1)
        return _single_spine(new, point, (0, 0, 2), (up, direction(1, 0, 0)),
                             (up, direction(math.cos(a), math.sin(a), 0)))

    _mesh(tmp_path, build, "SectionedSpine", rejected="unsupported_item")


@pytest.mark.parametrize("beyond", [0., 0.01])
def test_inclined_spine_endpoint(tmp_path, beyond):
    def build(new, point, direction):
        axes = (direction(2, 0, 3), direction(0, 1, 0))
        return _single_spine(new, point, (2, 0, 3), axes, axes, point(2 + 2 * beyond, 0, 3 + 3 * beyond))

    if beyond:
        _mesh(tmp_path, build, "SectionedSpine", rejected="invalid_geometry")
        return
    v, t = _mesh(tmp_path, build, "SectionedSpine")
    assert _volume(v, t) == pytest.approx(0.16 * math.sqrt(13), rel=2e-6)


@pytest.mark.parametrize("angle", [0.2, 0.4])
def test_turned_spine_endpoint(tmp_path, angle):
    def build(new, point, direction):
        c, s = math.cos(angle), math.sin(angle)
        return _single_spine(new, point, (2 - 2 * c, 0, 2 * s),
                             (direction(0, 0, 1), direction(1, 0, 0)),
                             (direction(s, 0, c), direction(c, 0, -s)))

    v, t = _mesh(tmp_path, build, "SectionedSpine")
    assert _volume(v, t) == pytest.approx(0.16 * 2 * math.sin(angle), rel=2e-6)


@pytest.mark.parametrize("start,end,origin", [(None, None, None), (20., 60., None), (20., 21., 0.), (20., 21., 5e6)])
def test_constant_grade_disk(tmp_path, start, end, origin):
    offset = np.array([origin or 0., origin or 0., 0.])
    heading = np.array([1., 0., 0.] if origin is None else [0.6, 0.8, 0.])

    def build(new, point, direction):
        line = new("IfcLine", point(0, 0), new("IfcVector", direction(1, 0), 1.))

        def segments(fall):
            result = []
            for x, span, code in [(0., 100., "CONTINUOUS"), (100., 0., "DISCONTINUOUS")]:
                if fall:
                    place = new("IfcAxis2Placement2D", point(x, -x * fall), direction(1, -fall))
                else:
                    place = new("IfcAxis2Placement2D", point(*(offset + x * heading)[:2]), direction(*heading[:2]))
                result.append(new("IfcCurveSegment", E(code), place, T("IfcLengthMeasure", 0.),
                                  T("IfcLengthMeasure", span * math.hypot(1, fall)), line))
            return result

        plan = new("IfcCompositeCurve", segments(0.), False)
        grade = new("IfcGradientCurve", segments(0.02), False, plan, None)
        return new("IfcSweptDiskSolid", grade, 0.1, None, start, end)

    v, t = _mesh(tmp_path, build)
    lo, hi = start or 0., end or 100.
    for x in (lo, hi):
        local = v - offset
        cap = local[np.abs(local @ heading - x) < 0.01]
        np.testing.assert_allclose((cap.min(0) + cap.max(0)) / 2, x * heading + [0, 0, -0.02 * x], atol=5e-6, rtol=0)
    length = (hi - lo) * math.hypot(1, 0.02)
    # Adaptive sampling gives 32 sides for a 100 mm radius at 0.5 mm sagitta.
    polygon_area = 16 * 0.1**2 * math.sin(math.tau / 32)
    assert _volume(v, t) == pytest.approx(polygon_area * length, rel=2e-6)
    fine_v, fine_t = _mesh(tmp_path, build, quality=slopifc.CurveQuality(chord_error_metres=5e-5))
    assert _volume(fine_v, fine_t) == pytest.approx(math.pi * 0.1**2 * length, rel=0.001)
