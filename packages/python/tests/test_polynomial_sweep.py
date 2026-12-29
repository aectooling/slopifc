"""Bounded polynomial swept disks (#73, using the wire from #246)."""

import math

import pytest

import slopifc


def wire(coefficients="(0.,1.),(0.),(0.,0.,0.01)", bounds="0.,10.", *, scale=1, position="#4", precision=1e-5):
    prefix = ".MILLI." if scale == 1000 else "$"
    return f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('Wire'),'2;1');
FILE_NAME('wire','2026-01-01',('test'),('test'),'test','test','');
FILE_SCHEMA(('IFC4X3_ADD2'));
ENDSEC;
DATA;
#1=IFCDIRECTION((0.,0.,1.));
#2=IFCDIRECTION((0.,1.,0.));
#3=IFCCARTESIANPOINT((0.,0.,0.));
#4=IFCAXIS2PLACEMENT3D(#3,$,$);
#5=IFCLOCALPLACEMENT($,#4);
#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision * scale:.9f},#4,$);
#7=IFCSIUNIT(*,.LENGTHUNIT.,{prefix},.METRE.);
#8=IFCUNITASSIGNMENT((#7));
#9=IFCPROJECT('GP',$,'Project',$,$,$,$,(#6),#8);
#10=IFCPOLYNOMIALCURVE({position},{coefficients});
#11=IFCSWEPTDISKSOLID(#10,{0.01 * scale},$,{bounds});
#12=IFCSHAPEREPRESENTATION(#6,'Body','AdvancedSweptSolid',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#14=IFCCARTESIANPOINT(({2 * scale}.,{3 * scale}.,{4 * scale}.));
#15=IFCAXIS2PLACEMENT3D(#14,#1,#2);
#16=IFCAXIS2PLACEMENT3D(#14,#1,#1);
#20=IFCCABLESEGMENT('GW',$,'Wire',$,$,#5,#13,$,.CONDUCTORSEGMENT.);
ENDSEC;
END-ISO-10303-21;
""".encode()


def mesh_for(data, tolerance=0.0001):
    options = slopifc.GeometryOptions(
        diagnostics="strict", diagnostic_capacity=8, curve_quality=slopifc.CurveQuality(tolerance, 0.1)
    )
    with slopifc.open_bytes(data) as model:
        geometry = model.prepare_geometry(options)
        assert geometry.bodies().closed.tolist() == [True]
        return geometry.instance_mesh(0)


def test_wire_sag_length_and_volume():
    np = pytest.importorskip("numpy")
    mesh = mesh_for(wire())
    vertices = mesh.vertices.astype(float)
    sides = np.count_nonzero(abs(vertices[:, 0]) < 1e-7)
    rings = vertices.reshape(-1, sides, 3)
    centers = rings.mean(axis=1)
    np.testing.assert_allclose(centers[[0, -1]], [[0, 0, 0], [10, 0, 1]], atol=1e-6)
    x, y, z = centers.T
    np.testing.assert_allclose(z, 0.01 * x**2, atol=1e-6)
    np.testing.assert_allclose(y, 0, atol=1e-7)
    assert (0.1 * x - z).max() == pytest.approx(0.25, abs=1e-6)
    assert (0.01 * np.diff(x)**2 / 4).max() <= 0.0001
    length = 5 * math.sqrt(1.04) + 25 * math.asinh(0.2)
    assert np.linalg.norm(np.diff(centers, axis=0), axis=1).sum() == pytest.approx(length, rel=1e-6)
    a, b, c = vertices[mesh.triangles].transpose(1, 0, 2)
    volume = (np.cross(a, b) * c).sum() / 6
    assert volume == pytest.approx(math.pi * 0.01**2 * length, rel=0.002)


@pytest.mark.parametrize("scale", [1, 1000])
def test_rotated_wire_physical_chord_error(scale):
    np = pytest.importorskip("numpy")
    data = wire(f"(0.,{scale}.),$,(0.,0.,{0.01 * scale})", "-4.,6.", scale=scale, position="#15")
    counts = []
    for tolerance in (0.001, 0.00005):
        points = mesh_for(data, tolerance).vertices.astype(float)
        sides = np.count_nonzero(abs((points - [2, -1, 4.16]) @ [0, 1, -0.08]) < 1e-6)
        centers = points.reshape(-1, sides, 3).mean(axis=1)
        counts.append(len(centers))
        np.testing.assert_allclose(centers[[0, -1]], [[2, -1, 4.16], [2, 9, 4.36]], atol=1e-6)
        t = centers[:, 1] - 3
        np.testing.assert_allclose(centers[:, 2], 4 + 0.01 * t**2, atol=1e-6)
        assert (0.01 * np.diff(t)**2 / 4).max() <= tolerance
    assert counts[1] > counts[0]


# (t - 2^30)^4 has exactly representable coefficients but its terms
# dwarf the unit-scale result even in binary128.
SHIFT = 2**30
QUARTIC = ",".join(f"{math.comb(4, i) * (-SHIFT)**(4 - i)}." for i in range(5))


@pytest.mark.parametrize("kwargs,detail", [
    ({"coefficients": f"({-SHIFT}.,1.),$,({QUARTIC})", "bounds": f"{SHIFT}.,{SHIFT + 1}."}, "precision_loss"),
    ({"bounds": "$,$"}, "invalid_attribute"),
    ({"bounds": "0.,$"}, "invalid_attribute"),
    ({"bounds": "2.,2."}, "invalid_attribute"),
    ({"bounds": "3.,2."}, "invalid_attribute"),
    ({"coefficients": "(0.,0.,1.),(0.,0.),$", "bounds": "-1.,1."}, "invalid_direction"),
    ({"position": "#16"}, "invalid_placement"),
    ({"coefficients": "(0.,1.),$,$"}, "invalid_attribute"),
    ({"coefficients": "(0.,1.),(0.,$),$"}, "invalid_attribute"),
    ({"coefficients": "(1.,0.),(2.,0.),$"}, "invalid_direction"),
    ({"coefficients": "(" + "0.," * 16 + "1.),(0.,1.),$"}, "unsupported_curve"),
])
def test_invalid_wire_reports_cause(kwargs, detail):
    with slopifc.open_bytes(wire(**kwargs)) as model:
        result = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=8))
        assert not len(result.instances)
        assert any(record["detail"] == detail for record in result.report["records"])
        with pytest.raises(slopifc.GeometryError, match="IncompleteGeometry"):
            model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def test_cubic_with_unequal_axes_and_nonzero_origin():
    np = pytest.importorskip("numpy")
    data = wire("(2.,1.),(3.,0.,0.,0.01),(1.,0.,0.05)", "-2.,3.")
    points = mesh_for(data).vertices
    start = [0, 2.92, 1.2]
    sides = np.count_nonzero(abs((points - start) @ [1, 0.12, -0.2]) < 1e-6)
    rings = points.reshape(-1, sides, 3)
    centers = rings.mean(axis=1)
    t = centers[:, 0] - 2
    np.testing.assert_allclose(t[[0, -1]], [-2, 3], atol=1e-6)
    np.testing.assert_allclose(centers[:, 1], 3 + 0.01 * t**3, atol=1e-6)
    np.testing.assert_allclose(centers[:, 2], 1 + 0.05 * t**2, atol=1e-6)
    np.testing.assert_allclose((rings[-1] - centers[-1]) @ [1, 0.27, 0.3], 0, atol=1e-6)


def test_overflowing_parameter_is_rejected():
    with slopifc.open_bytes(wire(bounds="0.,1.E999")) as model:
        with pytest.raises(ValueError, match="outside the supported range"):
            model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def test_sampling_budget_fails_instead_of_coarsening():
    options = slopifc.GeometryOptions(
        diagnostics="strict", curve_quality=slopifc.CurveQuality(0.00001, 0.35, max_segments=80)
    )
    with slopifc.open_bytes(wire()) as model:
        with pytest.raises(slopifc.GeometryError, match="GeometryTooLarge"):
            model.prepare_geometry(options)


@pytest.mark.parametrize("scale", [1, 1000])
@pytest.mark.parametrize("span,sag,precision", [(26, 0.5, 1e-5), (400, 10, 1e-4)])
def test_wire_chords_and_length_in_metres(scale, span, sag, precision):
    np = pytest.importorskip("numpy")
    k = 4 * sag / span**2
    data = wire(f"(0.,{scale}.),(0.),(0.,0.,{k * scale:.15f})", f"0.,{span}.",
                scale=scale, precision=precision)
    points = mesh_for(data, 0.0005).vertices
    # Long wires may have two extra cap centres after the rings.
    if np.linalg.norm(points[-2]) < precision:
        points = points[:-2]
    sides = np.count_nonzero(abs(points[:, 0]) < precision)
    centers = points.reshape(-1, sides, 3).mean(axis=1)
    x, _, z = centers.T
    np.testing.assert_allclose(centers[[0, -1]], [[0, 0, 0], [span, 0, 4 * sag]], atol=precision)
    assert (k * np.diff(x)**2 / 4).max() <= 0.0005
    assert (4 * sag * x / span - z).max() == pytest.approx(sag, abs=precision)
    slope = 2 * k * span
    length = span * math.hypot(1, slope) / 2 + math.asinh(slope) / (4 * k)
    assert np.linalg.norm(np.diff(centers, axis=0), axis=1).sum() == pytest.approx(length, abs=0.00005)


@pytest.mark.parametrize("scale", [1, 1000])
def test_inflection_chord_extrema(scale):
    np = pytest.importorskip("numpy")
    # For z = 0.01 x^3, the chord across [-0.5, 0.5] passes through
    # the midpoint but misses the curve by 0.481 mm on either side.
    points = mesh_for(wire(f"(0.,{scale}.),$,(0.,0.,0.,{0.01 * scale})",
                           "-1.5,1.5", scale=scale)).vertices
    sides = np.count_nonzero(abs((points - [-1.5, 0, -0.03375]) @ [1, 0, 0.0675]) < 1e-6)
    x, _, z = points.reshape(-1, sides, 3).mean(axis=1).T
    np.testing.assert_allclose(z, 0.01 * x**3, atol=1e-6)
    for a, b, za, zb in zip(x, x[1:], z, z[1:]):
        slope = (zb - za) / (b - a)
        # Interior extrema occur where the tangent parallels the chord.
        root = math.sqrt(slope / 0.03)
        for t in (-root, root):
            if a < t < b:
                error = abs(0.01 * t**3 - za - slope * (t - a)) / math.hypot(1, slope)
                assert error <= 0.0001


@pytest.mark.parametrize("shift", [10**8, -(10**8), 2**32, 100000001, -100000003, 100000005])
def test_shifted_parabola_preserves_metres(shift):
    np = pytest.importorskip("numpy")
    coefficients = f"({-shift}.,1.),$,({shift**2}.,{-2 * shift}.,1.)"
    points = mesh_for(wire(coefficients, f"{shift}.,{shift + 1}.")).vertices
    sides = np.count_nonzero(abs(points[:, 0]) < 1e-6)
    centers = points.reshape(-1, sides, 3).mean(axis=1)
    np.testing.assert_allclose(centers[[0, -1]], [[0, 0, 0], [1, 0, 1]], atol=1e-6)
    np.testing.assert_allclose(centers[:, 2], centers[:, 0]**2, atol=1e-6)


@pytest.mark.parametrize("coefficients,bounds,start,end", [
    ("(-100000000.,1.),$,(1000000000000000.,-20000000.,0.1)",
     "100000000.,100000001.", [0, 0, 0], [1, 0, 0.1]),
    ("(-100000000000000.,1000000.),(0.),$",
     "100000000.,100000000.000001", [0, 0, 0], [1, 0, 0]),
    ("(-10000000000000000.,1.),(0.),$",
     "10000000000000000.25,10000000000000001.25", [0.25, 0, 0], [1.25, 0, 0]),
])
def test_step_decimals_survive_parameter_cancellation(coefficients, bounds, start, end):
    np = pytest.importorskip("numpy")
    points = mesh_for(wire(coefficients, bounds)).vertices
    sides = np.count_nonzero(abs(points[:, 0] - start[0]) < 1e-6)
    centers = points.reshape(-1, sides, 3).mean(axis=1)
    np.testing.assert_allclose(centers[[0, -1]], [start, end], atol=1e-6)


@pytest.mark.parametrize("offset,origin,direction", [
    (10000000000000001, "0.,10000000000000001.,0.", "0.,1.,0."),
    (10000000000000000, "6000000000000000.,8000000000000000.,0.", "3.,4.,0."),
])
def test_placement_cancellation_reports_precision_loss(offset, origin, direction):
    # The exact wire starts at zero. Rounding the placement to binary64
    # before cancellation can displace the entire metre-long wire.
    data = wire(f"({-offset}.,1.),(0.),$", "0.,1.", position="#15")
    data = data.replace(b"2.,3.,4.", origin.encode())
    data = data.replace(b"#2=IFCDIRECTION((0.,1.,0.))", f"#2=IFCDIRECTION(({direction}))".encode())
    with pytest.raises(slopifc.GeometryError, match="IncompleteGeometry"):
        mesh_for(data)
    with slopifc.open_bytes(data) as model:
        result = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=8))
        assert not len(result.instances)
        assert any(r["detail"] == "precision_loss" and r["sub_id"] == "10" for r in result.report["records"])


def test_ordinary_rotated_placement_after_polynomial_cancellation():
    np = pytest.importorskip("numpy")
    data = wire("(-100000001.,1.),$,(10000000200000001.,-200000002.,1.)",
                "100000001.,100000002.", position="#15")
    points = mesh_for(data).vertices
    sides = np.count_nonzero(abs(points[:, 1] - 3) < 1e-6)
    centers = points.reshape(-1, sides, 3).mean(axis=1)
    np.testing.assert_allclose(centers[[0, -1]], [[2, 3, 4], [2, 4, 5]], atol=1e-6)


def oriented_wire(axis, reference, bounds="0.,10."):
    data = wire("(0.,1.),(0.),$", bounds, position="#15")
    data = data.replace(b"#1=IFCDIRECTION((0.,0.,1.))", f"#1=IFCDIRECTION(({axis}))".encode())
    return data.replace(b"#2=IFCDIRECTION((0.,1.,0.))", f"#2=IFCDIRECTION(({reference}))".encode())


@pytest.mark.parametrize("axis,reference,bounds", [
    ("1.,1.,1.", "1.0000000000001,1.0000000000002,1.", "0.,10."),
    ("1.,1.,0.", "1.,1.0000000000000001,1.E-16", "0.,1."),
])
def test_unreliable_placement_direction_reports_precision_loss(axis, reference, bounds):
    # Both pairs are below the shared placement reader's angular cutoff.
    data = oriented_wire(axis, reference, bounds)
    with pytest.raises(slopifc.GeometryError, match="IncompleteGeometry"):
        mesh_for(data)
    with slopifc.open_bytes(data) as model:
        result = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=8))
        assert not len(result.instances)
        assert any(r["detail"] == "precision_loss" and r["sub_id"] == "10" for r in result.report["records"])


@pytest.mark.parametrize("reference", ["5.,4.,6.", "3.00000000002,4.,5.00000000001"])
def test_projected_wire_direction_uses_step_ratios(reference):
    np = pytest.importorskip("numpy")
    # Projecting either reference perpendicular to (3,4,5) gives (67,-44,-5)
    # up to scale, even when the two directions are nearly parallel.
    points = mesh_for(oriented_wire("3.,4.,5.", reference)).vertices
    start = np.array([2., 3., 4.])
    end = points[np.linalg.norm(points - start, axis=1) > 5].mean(axis=0)
    direction = np.array([67, -44, -5])
    np.testing.assert_allclose(end, start + 10 * direction / np.linalg.norm(direction), atol=1e-6)
