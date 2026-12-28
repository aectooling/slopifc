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


@pytest.mark.parametrize("kwargs,detail", [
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
