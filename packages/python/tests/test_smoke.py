"""End-to-end smoke paths through the Python binding. Core behaviour is tested in Zig."""
import ctypes
import gc
import hashlib
import io
import math
import os
from pathlib import Path
import re

import pytest
import slopifc
from slopifc import _edit_abi as abi
from slopifc.geometry import _Descriptor, _Options, _Span

ROOT = Path(__file__).resolve().parents[3]
WALL = ROOT / "testdata/wall_with_opening.ifc"
COLUMN = ROOT / "testdata/column.ifc"
HEADER = (ROOT / "include/slopifc_native.h").read_text(encoding="utf-8")

# sizeof() from include/slopifc_native.h on 64-bit targets.
EDIT_SIZES = {
    "Options": 48, "AttributeEdit": 48, "State": 88, "Change": 48, "ClearPreflight": 40, "ResultView": 232,
    "Cursor": 48, "ReadRow": 56, "ReadView": 104, "ErrorView": 304, "BrepColumns": 544, "PathIdentityView": 120,
    "PathTimings": 32, "PathOutcomeView": 144, "HelperOptions": 56, "OwnerHistory": 40, "PropertyEdit": 160,
    "SingleValue": 40, "AddPropertySet": 136, "MembershipEdit": 56, "Route": 24, "Created": 32,
    "HelperView": 96, "Referrer": 40, "ReferrerView": 40, "ReferenceIndexInfo": 80, "NamedOptions": 56,
    "NamedAttributeEdit": 96, "NamedPropertyOptions": 128, "DeleteIndexBudget": 48, "DeleteIndexInfo": 64,
    "Command": 152, "HeaderStamp": 64, "Bootstrap": 272, "BootstrapIds": 72, "CreatedView": 144,
    "TypedCreate": 64, "MeshColumns": 104, "SweptSolidColumns": 208, "Frames": 48, "ProductColumns": 216,
    "MappedItemColumns": 120, "StoreyRow": 24, "StoreyRequest": 72, "ValidateRequest": 72,
}


def test_sweep_intersection_limit_identifies_the_product_and_budget():
    points = ",".join(f"({math.cos(i / 6)},{math.sin(i / 6)},{i / 360})" for i in range(2830))
    data = WALL.read_text().split("#30=")[0].replace(
        "#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,3.0);",
        f"#8=IFCCARTESIANPOINTLIST3D(({points}));"
        "#9=IFCINDEXEDPOLYCURVE(#8,$,$);#11=IFCSWEPTDISKSOLID(#9,0.02,$,$,$);"
    ) + "ENDSEC;END-ISO-10303-21;"
    with slopifc.open_bytes(data.encode()) as model:
        result = model.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=4))
        assert any(r["product_id"] == "20" and r["detail"] == "sweep_intersection_limit"
                   for r in result.report["records"])
        with pytest.raises(slopifc.GeometryError, match="GeometryTooLarge for product #20"):
            model.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def test_ctypes_layouts_and_statuses_match_the_header():
    for name, size in EDIT_SIZES.items():
        assert ctypes.sizeof(getattr(abi, name)) == size, name
    assert ctypes.sizeof(_Span) == 16 and ctypes.sizeof(_Descriptor) == 512 and ctypes.sizeof(_Options) == 64
    block = HEADER.split("enum {\n SLOPIFC_EDIT_OK = 0,")[1].split("};")[0]
    statuses = {int(v): n.lower() for n, v in re.findall(r"SLOPIFC_EDIT_([A-Z_0-9]+) = (\d+)", "SLOPIFC_EDIT_OK = 0," + block)}
    assert {k: ("entity_referenced" if v == "referrers_blocked" else v) for k, v in statuses.items()} == abi.STATUS_NAMES


def test_named_reads_match_positional_without_building_a_name_map():
    with slopifc.open(WALL) as model:
        wall = model.by_id(20)
        assert wall.Name == wall[2] == "Wall"
        assert wall.Description is None
        with pytest.raises(AttributeError):
            _ = model.by_id(30).Name
        assert wall.ObjectPlacement.id == wall[5].id
        assert model.by_id(30).Coordinates == [1.5, 0.0, 0.5]
        assert model.by_id(12).Items[0].id == 11
        assert not any("WALL" in type_name.upper() for type_name, _ in model._attribute_names)
        for name in ("Name\x00extra", "name", "PredefinedType"):
            with pytest.raises(AttributeError):
                getattr(wall, name)
        assert wall.Name == "Wall"
    with pytest.raises(RuntimeError, match="file is closed"):
        _ = wall.Name


@pytest.mark.parametrize(("step", "expected"), [(b"$", None), (b"''", ""), (b"'O''Neil'", "O'Neil")])
def test_name_preserves_optional_and_escaped_strings(step, expected):
    with slopifc.open_bytes(WALL.read_bytes().replace(b"'Wall'", step)) as model:
        wall = model.by_id(20)
        assert wall.Name == wall[2] == expected


@pytest.mark.parametrize("open_model", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
def test_dangling_references_preserve_list_positions(open_model):
    data = WALL.read_bytes().replace(b"#20=", b"#19=IFCPOLYLINE((#3,#99,#30));\n#20=")
    with open_model(data) as model:
        first, missing, last = model.by_id(19)[0]
        assert first.id == 3 and missing is None and last.id == 30
        with pytest.raises(KeyError):
            model.by_id(99)


def test_reads_entities_from_real_files():
    with slopifc.open(WALL) as model:
        assert model.schema == "IFC4"
        wall = model.by_id(20)
        assert wall.is_a("IfcWall") and wall.Name == "Wall"
        assert [entity.id for entity in model.by_type("IfcOpeningElement")] == [50]
    with slopifc.open(COLUMN) as model:
        assert model.schema == "IFC2X3" and model.by_type("IfcColumn")


@pytest.mark.parametrize("schema", ["IFC4X3", "IFC4X3_ADD1", "IFC4X3_RC2", "IFC4X2"])
def test_unsupported_schema_rejects_subtype_queries_and_reads_exact_types(schema):
    data = WALL.read_bytes().replace(b"FILE_SCHEMA(('IFC4'))", f"FILE_SCHEMA(('{schema}'))".encode())
    with slopifc.open_bytes(data) as model:
        assert model.schema == schema
        for query in (model.by_type, model.fast_by_type_ids):
            for name in ("IfcProduct", "IfcWall", "IfcNope"):
                with pytest.raises(ValueError, match=f"unsupported IFC schema '{schema}'"):
                    query(name)
            assert len(query("IfcProduct", include_subtypes=False)) == 0
        wall, = model.by_type("ifcwall", include_subtypes=False)
        assert list(model.fast_by_type_ids("IfcWall", include_subtypes=False)) == [wall.id] == [20]
        assert wall[2] == "Wall"
        assert wall.is_a("IfcWall") and not wall.is_a("IfcProduct")
    with pytest.raises(slopifc.IfcEditError):
        slopifc.open_for_edit_bytes(data)


def test_unsupported_schema_rejects_geometry():
    pytest.importorskip("numpy")
    data = WALL.read_bytes().replace(b"FILE_SCHEMA(('IFC4'))", b"FILE_SCHEMA(('IFC4X2'))")
    with slopifc.open_bytes(data) as model:
        with pytest.raises(ValueError, match="unsupported IFC schema 'IFC4X2'"):
            model.prepare_geometry(slopifc.GeometryOptions(entity_types=["IfcWall"]))
        with pytest.raises(ValueError, match="UnsupportedSchema"):
            model.prepare_geometry()


def _assert_closed(mesh):
    # Every directed edge must occur once, paired with the opposite direction.
    edges = {(i, j) for a, b, c in mesh.triangles for i, j in ((a, b), (b, c), (c, a))}
    assert len(edges) == 3 * len(mesh.triangles)
    assert all((v, u) in edges for u, v in edges)


@pytest.mark.parametrize(("profile", "max_angle"), [
    ("IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.)", 0.0),
    ("IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.5)", 3.0),
])
def test_crease_normals_preserve_triangle_positions(profile, max_angle):
    np = pytest.importorskip("numpy")
    data = WALL.read_text().split("#30=")[0].replace(
        "IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.0,0.2)", profile
    ) + "ENDSEC;END-ISO-10303-21;"
    with slopifc.open_bytes(data.encode()) as model:
        original = model.prepare_geometry().mesh(0)
        shaded = model.prepare_geometry(slopifc.GeometryOptions(crease_normals=True)).mesh(0)
        plain = model.prepare_geometry(slopifc.GeometryOptions(crease_normals=True, include_normals=False)).mesh(0)
    _assert_closed(original)
    assert plain.normals is None
    np.testing.assert_array_equal(plain.triangles, original.triangles)
    np.testing.assert_array_equal(plain.vertices, original.vertices)
    # Each split corner remains on the same closed surface in the same order.
    np.testing.assert_array_equal(shaded.vertices[shaded.triangles], original.vertices[original.triangles])
    assert len(shaded.vertices) == (24 if max_angle == 0 else 2 * len(original.vertices))
    a, b, c = shaded.vertices.astype(float)[shaded.triangles].transpose(1, 0, 2)
    faces = np.cross(b - a, c - a)
    faces /= np.linalg.norm(faces, axis=1, keepdims=True)
    np.testing.assert_allclose(np.linalg.norm(shaded.normals, axis=1), 1, atol=1e-6)
    dots = np.einsum("ij,ikj->ik", faces, shaded.normals[shaded.triangles])
    assert dots.min() >= math.cos(math.radians(max_angle)) - 1e-6


def test_prepares_geometry_with_the_opening_cut():
    np = pytest.importorskip("numpy")
    with slopifc.open(WALL) as model:
        geometry = model.prepare_geometry()
    assert geometry.entities.express_ids.tolist() == [20]
    vertices = geometry.instance_mesh(0).vertices
    np.testing.assert_allclose(sorted(vertices.max(axis=0) - vertices.min(axis=0)), [0.2, 3, 4], rtol=1e-5)


def test_uncut_opening_counts_even_without_diagnostics():
    pytest.importorskip("numpy")
    # An opening outside the host leaves the wall present and uncut.
    data = WALL.read_bytes().replace(b"1.5,0.,0.5", b"10.,0.,0.5")
    expected = slopifc.ProductCounts(with_body=1, emitted=1, opening_fallbacks=1)
    with slopifc.open_bytes(data) as model:
        assert model.prepare_geometry().products == expected
        with model.iter_geometry() as batches:
            assert [batch.products for batch in batches] == [expected]
            assert batches.products == expected


def test_cuts_opening_in_nearly_collinear_host():
    np = pytest.importorskip("numpy")
    # Tiny deviations along the bottom edge disappear at f32 precision.
    data = WALL.read_text().split("#10=")[0] + """#6=IFCDIRECTION((0.,-1.,0.));
#7=IFCDIRECTION((0.,0.,-1.));
#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.01,#4,$);
#9=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#10=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#15);
#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,4200.);
#12=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#14=IFCCARTESIANPOINTLIST2D(((17000.,-144.99999999999),(17300.,-145.),
(20000.,-145.),(20300.,-145.),(37000.,-145.00000000003),
(37000.,-132.5),(0.,-132.5),(0.,-144.99999999997),(17000.,-144.99999999999)));
#15=IFCINDEXEDPOLYCURVE(#14,$,.F.);
#16=IFCUNITASSIGNMENT((#9));
#17=IFCPROJECT('GP',$,'Project',$,$,$,$,(#8),#16);
#20=IFCWALL('GW',$,'Wall',$,$,#5,#13,$);
#30=IFCCARTESIANPOINT((1855.,-132.5,1505.));
#31=IFCAXIS2PLACEMENT3D(#30,#6,#7);
#40=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1210.,910.);
#41=IFCEXTRUDEDAREASOLID(#40,#31,#1,12.5);
#42=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#41));
#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
#50=IFCOPENINGELEMENT('GO',$,'Opening',$,$,#5,#43,$,$);
#60=IFCRELVOIDSELEMENT('GV',$,$,$,#20,#50);
ENDSEC;
END-ISO-10303-21;
"""
    with slopifc.open_bytes(data.encode()) as model:
        geometry = model.prepare_geometry()
    assert geometry.entities.express_ids.tolist() == [20]
    mesh = geometry.instance_mesh(0)
    a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
    volume = abs((np.cross(a, b) * c).sum() / 6)
    assert volume == pytest.approx((37 * 4.2 - 1.21 * 0.91) * 0.0125, rel=1e-5)


@pytest.mark.parametrize(("positions", "triangles", "perimeter"), [
    ([(0, 0.5)], 32, 20),                 # single window
    ([(0, 0)], 28, 18),                   # door
    ([(1.5, 0.5)], 28, 16),               # right edge
    ([(-1.5, 0.5)], 28, 16),              # left edge
    ([(0, 1)], 28, 18),                   # top edge
    ([(1, 0), (-1, 0)], 44, 22),          # reversed door order
    ([(-1, 0), (1, 0.5)], 48, 24),        # door and window
    ([(1, 0.5), (-1, 0.5)], 52, 26),      # two windows
])
def test_through_openings_share_one_closed_boundary(positions, triangles, perimeter):
    np = pytest.importorskip("numpy")

    def point(i):
        x, z = positions[i]
        return f"({x:.1f},0.,{z:.1f})"

    source = WALL.read_text().replace("(1.5,0.,0.5)", point(0))
    if len(positions) == 2:
        source = source.replace("#60=", f"""#51=IFCCARTESIANPOINT({point(1)});
#52=IFCAXIS2PLACEMENT3D(#51,#1,#2);
#53=IFCLOCALPLACEMENT(#5,#52);
#54=IFCOPENINGELEMENT('GO2',$,'Opening',$,$,#53,#43,$,$);
#55=IFCRELVOIDSELEMENT('GV2',$,$,$,#20,#54);
#60=""")
    with slopifc.open_bytes(source.encode()) as model:
        mesh = model.prepare_geometry().instance_mesh(0)
    assert len(mesh.triangles) == triangles
    _assert_closed(mesh)
    a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
    volume = (np.cross(a, b) * c).sum() / 6
    area = np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2
    face_area = 12 - 2 * len(positions)
    assert volume == pytest.approx(face_area * 0.2)
    assert area == pytest.approx(2 * face_area + perimeter * 0.2)


@pytest.mark.parametrize("opposed", [False, True])
def test_opening_with_two_sweeps(opposed):
    np = pytest.importorskip("numpy")
    source = WALL.read_text().replace("(1.5,0.,0.5)", "(-1.,0.,1.5)")
    if opposed:
        second = "#45=IFCDIRECTION((0.,0.,-1.));\n#46=IFCEXTRUDEDAREASOLID(#40,$,#45,1.);"
    else:
        second = """#44=IFCCARTESIANPOINT((2.,0.,0.));
#45=IFCAXIS2PLACEMENT3D(#44,$,$);
#46=IFCEXTRUDEDAREASOLID(#40,#45,#1,1.);"""
    source = source.replace("#41=IFCEXTRUDEDAREASOLID(#40,$,#1,2.0);",
                            "#41=IFCEXTRUDEDAREASOLID(#40,$,#1,1.);\n" + second)
    source = source.replace("(#41));", "(#41,#46));")
    with slopifc.open_bytes(source.encode()) as model:
        mesh = model.prepare_geometry().instance_mesh(0)
    a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
    assert abs((np.cross(a, b) * c).sum() / 6) == pytest.approx(2.0)


@pytest.mark.parametrize("rotated,mitred", [(True, False), (False, True), (True, True)])
def test_wall_frame_preserves_mitres_and_openings(rotated, mitred):
    np = pytest.importorskip("numpy")
    source = (ROOT / "testdata/mitred_wall.ifc").read_text()
    if not rotated:
        source = source.replace("0.8,0.6", "1.,0.").replace("-0.8,-0.6", "-1.,0.")
    if not mitred:
        source = source.replace("1.8,", "2.,")
    with slopifc.open_bytes(source.encode()) as model:
        mesh = model.prepare_geometry().instance_mesh(0)
    assert len(mesh.triangles) == 48
    a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
    length = 3.8 if mitred else 4.0
    end = np.hypot(0.2, 0.2 if mitred else 0)
    # Front and rear, two sloped ends, top and bottom, reveals less door sill.
    area = 2 * (3 * length - 4) + 6 * end + 2 * length * 0.2 + (6 + 5 - 1) * 0.2
    assert np.linalg.norm(np.cross(b - a, c - a), axis=1).sum() / 2 == pytest.approx(area)
    assert (np.cross(a, b) * c).sum() / 6 == pytest.approx((3 * length - 4) * 0.2)
    _assert_closed(mesh)


@pytest.mark.parametrize("copy", [False, True])
@pytest.mark.parametrize("workers", [1, 2, 4])
def test_implicit_instancing_preserves_source_items_and_batches(copy, workers):
    np = pytest.importorskip("numpy")
    data = COLUMN.read_text().replace("END-ISO-10303-21;", "")
    data = data[:data.rindex("ENDSEC;")]
    for i in range(1, 80):
        n = 100 * i
        data += f"""
#{n}=IFCCARTESIANPOINT(({i}.,0.,0.));
#{n+1}=IFCAXIS2PLACEMENT3D(#{n},$,$);
#{n+2}=IFCLOCALPLACEMENT($,#{n+1});
#{n+3}=IFCEXTRUDEDAREASOLID(#15,#7,#16,{3+i%2}.);
#{n+4}=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#{n+3}));
#{n+5}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{n+4}));
#{n+6}=IFCCOLUMN('C{i}',#5,'Column',$,$,#{n+2},#{n+5},$);
"""
    with slopifc.open_bytes((data + "ENDSEC;\nEND-ISO-10303-21;").encode()) as f:
        original = f.prepare_geometry()
        g = f.prepare_geometry(workers=workers, implicit_instancing=True, copy=copy)
        assert len(f.prepare_geometry().geometries) == 80
    assert len(g.instances) == 80 and len(g.geometries) == 2
    assert sorted(g.batches.instance_counts.tolist()) == [40, 40]
    ids = original.entities.express_ids[original.instances.entity_indices].tolist()
    for i, key in enumerate(g.entities.express_ids[g.instances.entity_indices]):
        j = ids.index(key)
        np.testing.assert_array_equal(g.instance_mesh(i).vertices, original.instance_mesh(j).vertices)
        assert g.instances.representation_item_ids[i] == original.geometries.representation_item_ids[
            original.instances.geometry_indices[j]]
    assert not g.instances.representation_item_ids.flags.writeable


@pytest.mark.parametrize(("profile", "dimensions_mm", "fine", "area_mm2"), [
    ("RECTANGLE", (20, 20), False, 400),
    ("RECTANGLE", (10, 10), False, 100),
    ("RECTANGLE", (5, 5), False, 25),
    ("CIRCLE", (100,), False, 10000 * math.pi),
    ("CIRCLE", (2000,), True, 4e6 * math.pi),
    ("CIRCLE", (0.2,), True, 0.04 * math.pi),
    ("ISHAPE", (100, 200, 5.6, 8.5, 12), False, 2 * 100 * 8.5 + 183 * 5.6 + (4 - math.pi) * 12**2),
])
def test_extrusions_remain_closed_across_length_units(profile, dimensions_mm, fine, area_mm2):
    np = pytest.importorskip("numpy")
    quality = slopifc.CurveQuality(0.00005, 0.1) if fine else slopifc.CurveQuality(0.0005, 0.35)
    options = slopifc.GeometryOptions(diagnostics="strict", curve_quality=quality)
    volumes = []
    header = WALL.read_text().split("#10=")[0]
    for prefix, mm in ((".MILLI.", 1), ("$", 1000), (".KILO.", 1_000_000)):
        dimensions = ",".join(f"{x / mm:.12f}" for x in dimensions_mm)
        if profile == "ISHAPE":
            dimensions += ",$,$"
        data = header + f"""
#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{0.01 / mm:.12f},#4,$);
#7=IFCSIUNIT(*,.LENGTHUNIT.,{prefix},.METRE.);
#8=IFCUNITASSIGNMENT((#7));
#9=IFCPROJECT('GP',$,'Project',$,$,$,$,(#6),#8);
#10=IFC{profile}PROFILEDEF(.AREA.,$,#16,{dimensions});
#11=IFCEXTRUDEDAREASOLID(#10,$,#1,{1000 / mm:.12f});
#12=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
#15=IFCCARTESIANPOINT((0.,0.));
#16=IFCAXIS2PLACEMENT2D(#15,$);
#20=IFCMEMBER('GM',$,'Member',$,$,#5,#13,$,$);
ENDSEC;
END-ISO-10303-21;
"""
        with slopifc.open_bytes(data.encode()) as model:
            geometry = model.prepare_geometry(options)
        assert geometry.entities.express_ids.tolist() == [20], prefix
        mesh = geometry.instance_mesh(0)
        # A missing cap may still yield a nonzero signed volume.
        _assert_closed(mesh)
        if profile == "CIRCLE":
            # The last sample can be very close to the first in kilometres.
            x, y = mesh.vertices[:, :2].T
            angles = np.unique(np.arctan2(y, x))
            assert np.diff(np.r_[angles, angles[0] + 2 * np.pi]).max() <= quality.max_angle_radians + 1e-6
        a, b, c = mesh.vertices.astype(float)[mesh.triangles].transpose(1, 0, 2)
        volumes.append((np.cross(a, b) * c).sum() / 6)
    # Each solid is one metre long. Allow chord approximation only when
    # comparing with analytic areas, never when comparing across units.
    assert volumes[0] == pytest.approx(area_mm2 * 1e-6, rel=0.01, abs=0)
    np.testing.assert_allclose(volumes, volumes[0], rtol=1e-5)


def test_adaptive_sampling_tracks_radius_in_parallel_snapshots():
    np = pytest.importorskip("numpy")
    data = COLUMN.read_text().replace("IFCRECTANGLEPROFILEDEF(.AREA.,$,#14,0.4,0.4)",
                                      "IFCCIRCLEPROFILEDEF(.AREA.,$,#14,0.05)")
    data = data[:data.rindex("ENDSEC;")] + """
#21=IFCCIRCLEPROFILEDEF(.AREA.,$,#14,2.);
#22=IFCEXTRUDEDAREASOLID(#21,#7,#16,3.);
#23=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#22));
#24=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));
#25=IFCCOLUMN('C2',#5,'Large',$,$,#12,#24,$);
ENDSEC;
END-ISO-10303-21;
"""
    quality = slopifc.CurveQuality.adaptive()
    options = slopifc.GeometryOptions(curve_quality=quality)
    with slopifc.open_bytes(data.encode()) as f:
        assert slopifc.GeometryOptions().curve_quality == quality
        legacy_options = slopifc.GeometryOptions(curve_quality=None)
        legacy = f.prepare_geometry(legacy_options)
        serial = f.prepare_geometry()
        parallel = f.prepare_geometry(workers=2, implicit_instancing=True)
        again = f.prepare_geometry(legacy_options, workers=2)
        explicit = f.prepare_geometry(options)
        with f.iter_geometry() as batches:
            batch_counts = [len(batch.instance_mesh(i).triangles)
                            for batch in batches for i in range(len(batch.instances))]
        assert batch_counts == [len(serial.instance_mesh(i).triangles) for i in range(2)]
    for g in (legacy, serial, parallel, again):
        assert len(g.instances) == 2
    for i, radius in enumerate((0.05, 2.0)):
        mesh = parallel.instance_mesh(i)
        np.testing.assert_array_equal(mesh.vertices, explicit.instance_mesh(i).vertices)
        np.testing.assert_array_equal(mesh.vertices, serial.instance_mesh(i).vertices)
        np.testing.assert_array_equal(mesh.triangles, serial.instance_mesh(i).triangles)
        np.testing.assert_array_equal(legacy.instance_mesh(i).vertices, again.instance_mesh(i).vertices)
        points = mesh.vertices[mesh.vertices[:, 2] == 0, :2]
        angles = np.unique(np.arctan2(points[:, 1], points[:, 0]))
        step = np.diff(np.r_[angles, angles[0] + 2 * np.pi]).max()
        assert step <= quality.max_angle_radians + 1e-6
        assert radius * (1 - np.cos(step / 2)) <= quality.chord_error_metres + 1e-7
    assert len(serial.instance_mesh(0).triangles) < len(legacy.instance_mesh(0).triangles)
    assert len(serial.instance_mesh(1).triangles) > len(legacy.instance_mesh(1).triangles)


def test_final_validation_isolates_invalid_closed_mesh():
    pytest.importorskip("numpy")
    # Two double-sided triangles claim to enclose a solid. Keep the valid
    # columns when the final closed-volume check rejects the furniture.
    data = COLUMN.read_text().replace("IFC2X3", "IFC4")
    data = data[:data.rindex("ENDSEC;")]
    for i in range(1, 64):
        data += f"#{100+i}=IFCCOLUMN('C{i}',#5,'Column',$,$,#12,#19,$);\n"
    data += """
#30=IFCCARTESIANPOINTLIST3D(((0.298, 0.096, 0.294), (0.201, 0.09, 0.174), (0.209, 0.226, 0.024), (0.186, 0.154, 0.272), (0.093, 0.242, 0.186), (0.112, 0.195, 0.19)));
#50=IFCINDEXEDPOLYGONALFACE((1, 2, 3));
#51=IFCINDEXEDPOLYGONALFACE((3, 2, 1));
#52=IFCINDEXEDPOLYGONALFACE((4, 5, 6));
#53=IFCINDEXEDPOLYGONALFACE((6, 5, 4));
#33=IFCPOLYGONALFACESET(#30,.T.,(#50,#51,#52,#53),$);
#34=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',(#33));
#39=IFCREPRESENTATIONMAP(#7,#34);
#40=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,1.,$);
#41=IFCMAPPEDITEM(#39,#40);
#42=IFCSHAPEREPRESENTATION(#8,'Body','MappedRepresentation',(#41));
#43=IFCCARTESIANPOINT((-2.8536,-7.0196,0.1143));
#44=IFCAXIS2PLACEMENT3D(#43,$,$);
#45=IFCLOCALPLACEMENT($,#44);
#35=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));
#36=IFCFURNITURE('F1',#5,'Bad',$,$,#45,#35,$,.NOTDEFINED.);
ENDSEC;
END-ISO-10303-21;
"""
    with slopifc.open_bytes(data.encode()) as f:
        for workers in (1, 4):
            g = f.prepare_geometry(workers=workers)
            assert len(g.instances) == 64
            assert 36 not in g.entities.express_ids[g.instances.entity_indices]
            assert g.products == slopifc.ProductCounts(with_body=65, emitted=64, left_out=1)
        with f.iter_geometry(workers=4) as batches:
            each = [batch.products for batch in batches]
            assert batches.products == slopifc.ProductCounts(65, 64, 1)
        assert sum(p.emitted for p in each) == 64
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=10))
        assert any(r["product_id"] == "36" and r["reason"] == "invalid_geometry"
                   for r in g.report["records"])
        with pytest.raises(slopifc.GeometryError) as exc:
            f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        assert exc.value.report["failure_product_id"] == "36"
        assert str(exc.value) == "geometry preparation failed: IncompleteGeometry"


    # A multi-item assembly can still display the paired sheets as
    # surfaces. Report the bad closed flag and keep strict mode strict.
    multipart = data.replace("'Tessellation',(#33)", "'Tessellation',(#33,#17)")
    with slopifc.open_bytes(multipart.encode()) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=10))
        assert g.entities.express_ids[g.instances.entity_indices].tolist().count(36) == 2
        assert any(r["product_id"] == "36" and r["detail"] == "invalid_attribute"
                   for r in g.report["records"])
        with pytest.raises(slopifc.GeometryError):
            f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def _columns(count):
    data = COLUMN.read_text()
    data = data[:data.rindex("ENDSEC;")]
    for i in range(1, count):
        n = 100 * i
        data += f"""
#{n}=IFCCARTESIANPOINT(({i}.,0.,0.));
#{n+1}=IFCAXIS2PLACEMENT3D(#{n},$,$);
#{n+2}=IFCLOCALPLACEMENT($,#{n+1});
#{n+3}=IFCEXTRUDEDAREASOLID(#15,#7,#16,{3+i%7}.);
#{n+4}=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#{n+3}));
#{n+5}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{n+4}));
#{n+6}=IFCCOLUMN('C{i}',#5,'Column',$,$,#{n+2},#{n+5},$);
"""
    return (data + "ENDSEC;\nEND-ISO-10303-21;").encode()


@pytest.mark.parametrize("selected", [False, True])
@pytest.mark.parametrize("diagnostics", ["off", "best_effort", "strict"])
def test_workers_do_not_change_snapshots_reports_or_batches(selected, diagnostics):
    np = pytest.importorskip("numpy")

    def same(a, b):
        assert a.report == b.report and a.products == b.products
        assert len(a.vertex_chunks) == len(b.vertex_chunks) and len(a.index_chunks) == len(b.index_chunks)
        for x, y in zip(a.vertex_chunks + a.index_chunks, b.vertex_chunks + b.index_chunks):
            assert x.tobytes() == y.tobytes()
        for table in ("geometries", "instances", "batches", "entities"):
            for name, column in vars(getattr(a, table)).items():
                np.testing.assert_array_equal(column, getattr(getattr(b, table), name))
        np.testing.assert_array_equal(a.world_from_model, b.world_from_model)

    with slopifc.open_bytes(_columns(200)) as f:
        ids = [100 * i + 6 for i in range(1, 200, 2)] if selected else None
        options = slopifc.GeometryOptions(express_ids=ids, diagnostics=diagnostics,
                                          diagnostic_capacity=0 if diagnostics == "off" else 8)
        limits = slopifc.GeometryBatchOptions(target_bytes=16 * 1024)
        serial = f.prepare_geometry(options, workers=1)
        assert serial.products == slopifc.ProductCounts(*(100, 100) if selected else (200, 200), 0)
        with f.iter_geometry(options, batches=limits, workers=1) as batches:
            pulls = list(batches)
            totals, report = batches.products, batches.report
        assert len(pulls) > 2 and totals == serial.products
        for workers in (None, 2, 8):
            same(f.prepare_geometry(options, workers=workers), serial)
            with f.iter_geometry(options, batches=limits, workers=workers) as batches:
                again = list(batches)
                assert batches.products == totals and batches.report == report
            assert len(again) == len(pulls)
            for a, b in zip(again, pulls):
                same(a, b)


@pytest.mark.parametrize("workers", [0, 33, True, 2.0])
def test_workers_are_validated(workers):
    pytest.importorskip("numpy")
    with slopifc.open(WALL) as model:
        with pytest.raises(ValueError, match="workers"):
            model.prepare_geometry(workers=workers)
        with pytest.raises(ValueError, match="workers"):
            model.iter_geometry(workers=workers)


def test_filled_rectangular_composite_and_bounded_clip():
    np = pytest.importorskip("numpy")
    data = COLUMN.read_text().replace("IFC2X3", "IFC4")
    data = data[:data.rindex("ENDSEC;")] + """
#30=IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,#14,0.5,0.5,0.05,$,$);
#31=IFCCOMPOSITEPROFILEDEF(.AREA.,$,(#15,#30),$);
#32=IFCEXTRUDEDAREASOLID(#31,#7,#16,3.);
#33=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#32));
#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));
#35=IFCCOLUMN('C2',#5,'Composite',$,$,#12,#34,$);
#40=IFCCARTESIANPOINT((0.,0.,2.));
#41=IFCAXIS2PLACEMENT3D(#40,$,$);
#42=IFCPLANE(#41);
#43=IFCCARTESIANPOINT((-1.,-1.));
#44=IFCCARTESIANPOINT((0.,-1.));
#45=IFCCARTESIANPOINT((0.,1.));
#46=IFCCARTESIANPOINT((-1.,1.));
#47=IFCPOLYLINE((#43,#44,#45,#46,#43));
#48=IFCPOLYGONALBOUNDEDHALFSPACE(#42,.F.,#7,#47);
#49=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#17,#48);
#50=IFCSHAPEREPRESENTATION(#8,'Body','Clipping',(#49));
#51=IFCPRODUCTDEFINITIONSHAPE($,$,(#50));
#52=IFCCOLUMN('C3',#5,'Clipped',$,$,#12,#51,$);
#60=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#47);
#61=IFCCARTESIANPOINT((1.,-1.));
#62=IFCCARTESIANPOINT((2.,-1.));
#63=IFCCARTESIANPOINT((2.,1.));
#64=IFCPOLYLINE((#61,#62,#63,#61));
#65=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#64);
#66=IFCCOMPOSITEPROFILEDEF(.AREA.,$,(#60,#65),$);
#67=IFCEXTRUDEDAREASOLID(#66,#7,#16,3.);
#68=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#67));
#69=IFCPRODUCTDEFINITIONSHAPE($,$,(#68));
#70=IFCCOLUMN('C4',#5,'Disconnected',$,$,#12,#69,$);
ENDSEC;
END-ISO-10303-21;
"""
    with slopifc.open_bytes(data.encode()) as f:
        g = f.prepare_geometry()
        ids = g.entities.express_ids[g.instances.entity_indices].tolist()
        for product, expected in [(35, 0.75), (52, 0.4), (70, 9.0)]:
            mesh = g.instance_mesh(ids.index(product))
            a, b, c = mesh.vertices[mesh.triangles].transpose(1, 0, 2)
            assert abs((np.cross(a, b) * c).sum() / 6) == pytest.approx(expected)


def test_site_surface_and_mapped_hollow_beam():
    np = pytest.importorskip("numpy")
    data = COLUMN.read_text().replace("IFC2X3", "IFC4").split("#13=")[0]
    data += """
#13=IFCSITE('S1',#5,'Container',$,$,#12,$,$,.ELEMENT.,$,$,$,$,$);
#14=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(2.,2.,0.),(0.,2.,0.)));
#15=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
#16=IFCPOLYGONALFACESET(#14,.F.,(#15),$);
#17=IFCSHAPEREPRESENTATION(#8,'Body','SurfaceModel',(#16));
#18=IFCPRODUCTDEFINITIONSHAPE($,$,(#17));
#19=IFCSITE('S2',#5,'Terrain',$,$,#12,#18,$,.ELEMENT.,$,$,$,$,$);
#20=IFCCARTESIANPOINTLIST2D(((-1.,-1.),(1.,-1.),(2.,0.),(1.,1.),(-1.,1.),(-2.,0.)));
#21=IFCINDEXEDPOLYCURVE(#20,(IFCLINEINDEX((1,2)),IFCARCINDEX((2,3,4)),IFCLINEINDEX((4,5)),IFCARCINDEX((5,6,1))),.F.);
#22=IFCCARTESIANPOINTLIST2D(((-1.,-0.5),(-1.5,0.),(-1.,0.5),(1.,0.5),(1.5,0.),(1.,-0.5)));
#23=IFCINDEXEDPOLYCURVE(#22,(IFCARCINDEX((1,2,3)),IFCLINEINDEX((3,4)),IFCARCINDEX((4,5,6)),IFCLINEINDEX((6,1))),.F.);
#24=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#21,(#23));
#25=IFCDIRECTION((0.,0.,1.));
#26=IFCEXTRUDEDAREASOLID(#24,#7,#25,3.);
#27=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#26));
#28=IFCREPRESENTATIONMAP(#7,#27);
#29=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,1.,$);
#30=IFCMAPPEDITEM(#28,#29);
#31=IFCSHAPEREPRESENTATION(#8,'Body','MappedRepresentation',(#30));
#32=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));
#33=IFCBEAM('B1',#5,'Beam',$,$,#12,#32,$,.BEAM.);
ENDSEC;
END-ISO-10303-21;
"""
    with slopifc.open_bytes(data.encode()) as f:
        for workers in (1, 2):
            g = f.prepare_geometry(workers=workers)
            ids = g.entities.express_ids[g.instances.entity_indices].tolist()
            assert sorted(ids) == [19, 33]
            assert len(g.instance_mesh(ids.index(19)).triangles) == 2
            beam = g.instance_mesh(ids.index(33))
            a, b, c = beam.vertices[beam.triangles].transpose(1, 0, 2)
            volume = abs((np.cross(a, b) * c).sum() / 6)
            # Difference of two stadium profiles, allowing for polygonal arcs.
            assert volume == pytest.approx(3 * (2 + 0.75 * np.pi), rel=0.02)


def test_moves_geometry_to_the_origin_by_default():
    np = pytest.importorskip("numpy")
    with slopifc.open(WALL) as model:
        placed = model.prepare_geometry(slopifc.GeometryOptions(coordinate_to_origin=False))
        with model.iter_geometry() as batches:
            moved = [model.prepare_geometry(), *batches]
    centre = placed.model_bounds.mean(axis=0)
    assert np.abs(centre).max() > 1 and not placed.model_origin.any()
    for geometry in moved:
        np.testing.assert_allclose(geometry.model_origin, centre, atol=1e-6)
        np.testing.assert_allclose(geometry.model_bounds.mean(axis=0), 0, atol=1e-6)
        np.testing.assert_allclose(geometry.world_from_model @ geometry.instances.matrices[0],
                                   placed.instances.matrices[0], atol=1e-6)
        np.testing.assert_allclose(geometry.instance_mesh(0).vertices, placed.instance_mesh(0).vertices, atol=1e-6)


def test_edit_save_and_reopen(tmp_path):
    path = tmp_path / "edited.ifc"
    with slopifc.open_for_edit(WALL) as model:
        model.set_attribute(20, "Name", "Renamed wall")
        model.add_property_set({"products": [20], "name": "Smoke",
                                "properties": [{"name": "Status", "value": slopifc.TypedValue("IFCLABEL", ("Checked",))}]})
        with pytest.raises(slopifc.ReferencedEntityError):
            model.delete([20])
        saved = model.save(path)
        assert not model.get_state().dirty
        assert (saved.byte_count, saved.sha256) == (path.stat().st_size, hashlib.sha256(path.read_bytes()).hexdigest())
    with slopifc.open(path) as reopened:
        assert reopened.by_id(20).Name == "Renamed wall"
        [pset] = [s for s in reopened.by_type("IfcPropertySet") if s.Name == "Smoke"]
        assert pset.HasProperties[0].NominalValue == slopifc.TypedValue("IFCLABEL", ("Checked",))
    with pytest.raises(IOError):
        slopifc.open_bytes(b"not IFC")


@pytest.mark.parametrize("size", [-1, 2**32, 2**32 + 1, 1048577, True, 1.5, "128"])
def test_stream_rejects_invalid_chunk_size_before_delivery(size):
    with slopifc.open_for_edit(WALL) as model:
        model.set_attribute(20, "Name", "Changed")
        sink = io.BytesIO()
        with pytest.raises(slopifc.IfcEditError, match="chunk_size"):
            model.write_to(sink, chunk_size=size)
        assert model.get_state().dirty and not sink.getvalue()
        with model.write_to(sink, chunk_size=17):
            assert not model.get_state().dirty
        with slopifc.open_bytes(sink.getvalue()) as reopened:
            assert reopened.by_id(20).Name == "Changed"


@pytest.mark.parametrize("failure", ["blocked", "partial", "zero", "boolean", "flush"])
def test_stream_delivery_failure_preserves_dirty_revision(failure):
    class Sink(io.BytesIO):
        def write(self, data):
            if failure == "blocked" or (failure == "partial" and self.tell()):
                return None
            if failure == "zero":
                return 0
            if failure == "boolean":
                return True
            return super().write(data[:7])

        def flush(self):
            if failure == "flush":
                raise OSError("flush failed")
            super().flush()

    with slopifc.open_for_edit(WALL) as model:
        model.set_attribute(20, "Name", "Changed")
        sink = Sink()
        with pytest.raises(slopifc.ExternalOutcomeUnknownError) as exc:
            model.write_to(sink)
        assert exc.value.all_chunks_accepted == (failure == "flush")
        assert model.get_state().dirty
        if failure in ("blocked", "partial"):
            assert "expected a positive byte count" in str(exc.value)
        if failure == "partial":
            assert sink.tell() == 7
        # A fresh delivery of the same revision must still succeed.
        saved = io.BytesIO()
        with model.write_to(saved):
            assert not model.get_state().dirty
        with slopifc.open_bytes(saved.getvalue()) as reopened:
            assert reopened.by_id(20).Name == "Changed"


def test_material_indices_are_checked_before_ctypes_narrowing():
    asset = dict(positions=[0., 0., 0., 1., 0., 0., 0., 1., 0.], indices=[0, 1, 2],
                 offsets=[0, 0], closed=[0], rgba=[[1., 0., 0., 1.]], material_flags=[0],
                 names=[], name_offsets=[0, 0], parts=[0], groups=[0, 1])
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("Materials", spatial=dict(site="S", building="B", storey="L"))
        storey = seed.created_ids.bootstrap.storey
        for index in (2**32, 2**32 - 1, -(2**32), 2**31, -(2**31) - 1, True):
            with pytest.raises(slopifc.IfcEditError, match="signed 32-bit"):
                model.place_geometry(dict(asset, materials=[index]), storey_id=storey, name="Invalid")
            assert model.get_revision() == seed.content_revision
        for index in (-1, 0):
            model.place_geometry(dict(asset, materials=[index]), storey_id=storey, name="Valid")


def test_small_batches_share_storage_and_survive_undo_and_clear():
    corners = [[0., 0., 0.], [1., 0., 0.], [0., 1., 0.], [0., 0., 1.]]
    faces = [[0, 2, 1], [0, 1, 3], [1, 2, 3], [0, 3, 2]]

    def add(model, i):
        points = [[x + i, y, z] for x, y, z in corners]
        return model.add_triangle_meshes(points, faces, [0, 4], [0, 4], [1])

    with slopifc.create("IFC4") as model, slopifc.create("IFC4") as same:
        start = model.get_state().requested_bytes
        for i in range(200):
            add(model, i)
        # Each batch is a few hundred bytes; one 64 KiB chunk each was 12.8 MB.
        assert model.get_state().requested_bytes - start < 2_000_000
        whole = model.save_buffered().bytes
        assert whole.count(b"IFCTRIANGULATEDFACESET(") == 200
        for _ in range(50):
            model.undo()
        model.clear_history()
        for i in range(150, 200):
            add(model, i)
        for i in range(200):
            add(same, i)
        # Undone IDs are not reused, so compare the records without their numbers.
        rows = lambda data: [re.sub(rb"#\d+", b"#", line) for line in data.splitlines() if line.startswith(b"#")]
        assert rows(model.save_buffered().bytes) == rows(same.save_buffered().bytes) == rows(whole)


def test_file_errors_name_the_path_and_the_cause(tmp_path):
    def reason(call):
        with pytest.raises(slopifc.IfcEditError) as caught:
            call()
        return str(caught.value)

    missing = str(tmp_path / "missing.ifc")
    text = reason(lambda: slopifc.open_for_edit(missing))
    assert "the file does not exist" in text and "missing.ifc" in text
    assert "is a folder" in reason(lambda: slopifc.open_for_edit(str(tmp_path)))
    with slopifc.open_for_edit(WALL) as model:
        text = reason(lambda: model.save(str(tmp_path / "nowhere" / "out.ifc")))
        assert "the folder does not exist" in text and "out.ifc" in text
        folder = tmp_path / "folder.ifc"
        folder.mkdir()
        assert "is a folder" in reason(lambda: model.save(str(folder)))
        if os.name == "nt":
            target = tmp_path / "target.ifc"
            target.write_text("old")
            target.chmod(0o444)
            assert "the file is read-only" in reason(lambda: model.save(str(target)))
            target.chmod(0o666)
            with open(target):
                assert "open in a program" in reason(lambda: model.save(str(target)))
            assert target.read_text() == "old"


def test_column_errors_name_the_column():
    asset = dict(positions=[0., 0., 0., 1., 0., 0., 0., 1., 0.], indices=[0, 1, 2],
                 offsets=[0, 0], closed=[0], rgba=[[1., 0., 0., 1.]], material_flags=[0], materials=[0],
                 names=[], name_offsets=[0, 0], parts=[0], groups=[0, 1])
    with slopifc.create("IFC4") as model:
        storey = model.bootstrap("P", spatial=dict(site="S", building="B", storey="L")).created_ids.bootstrap.storey
        for column, value in (("parts", [7]), ("materials", [3]), ("groups", [0, 2]), ("closed", [2])):
            with pytest.raises(slopifc.IfcEditError, match=f'column "{column}"') as caught:
                model.place_geometry(dict(asset, **{column: value}), storey_id=storey, name="Wrong")
            assert caught.value.code == "invalid_columns"
        with pytest.raises(slopifc.IfcEditError, match='column "'):
            model.add_triangle_meshes([[0., 0., 0.]], [[0, 0, 0]], [0, 9], [0, 1], [1])


def test_named_bulk_products_and_optional_columns(tmp_path):
    path = tmp_path / "parts.ifc"
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        solid, = model.add_swept_solids({
            "profile_kinds": [0], "profile_parameters": [1, 2, 0, 0], "placements": {"positions": [0, 0, 0]},
            "kinds": [0], "directions": [0, 0, 1], "depths_or_angles": [3],
        }).created_ids.row_ids
        product = {"placements": [0, 0, 0], "body_context": seed.body_context, "containers": [seed.storey],
                   "items": [solid], "item_offsets": [0, 1]}
        with pytest.raises(slopifc.IfcEditError, match="type_names"):
            model.add_products(dict(product, kinds=[0], type_names=[]))
        with pytest.raises(slopifc.IfcEditError, match="missing product kind or type name at row 0"):
            model.add_products(dict(product, type_names=[None]))
        kinds = [slopifc.IfcProductKind.BEAM, slopifc.IfcProductKind.SPACE]
        beam, pile = model.add_products(dict(
            # Two products share one containment, so exactly three blocks are sufficient.
            product, kinds=kinds, type_names=[None, "IfcPile"], containers=[seed.storey] * 2,
            random_bytes=bytes(range(64, 112)),
            placements=[0, 0, 0, 0, 1, 0], items=[solid, solid], item_offsets=[0, 1, 2],
        )).created_ids.row_ids
        assert kinds[1] == slopifc.IfcProductKind.SPACE
        with pytest.raises(slopifc.IfcEditError, match="tags"):
            model.add_products(dict(product, kinds=[0], tags=[]))
        with model.transaction() as tx:
            door, = tx.add_products(dict(product, type_names=["IfcDoor"], tags=["D1"], object_types=["Inside"],
                                         overall_heights=[2.1], overall_widths=[1], predefined_types=["DOOR"])).row_ids
            room, = tx.add_products(dict(product, type_names=["IfcSpace"], long_names=["Reading room"])).row_ids
        with model.transaction() as tx:
            points = [slopifc.Ref(tx.create_typed("IfcCartesianPoint", [xy])) for xy in ([0., 0.], [1., 0.])]
            line = slopifc.Ref(tx.create_typed("IfcPolyline", [points]))
            axis = tx.create_typed("IfcShapeRepresentation", [slopifc.Ref(seed.axis_context), "Axis", "Curve2D", [line]])
        member, = model.add_products(dict(product, kinds=[slopifc.IfcProductKind.MEMBER], containers=[door],
                                          extra_representations=[[axis]])).created_ids.row_ids
        openings = model.add_products(dict(
            product, type_names=["IfcOpeningElement"] * 2, containers=[member, member],
            placements=[0, 0, 0, 0, 1, 0], items=[solid, solid], item_offsets=[0, 1, 2],
            tags=[None, "Second"], random_bytes=bytes(range(64)),
        )).created_ids.row_ids
        first = model.add_mapped_items({"body_context": seed.body_context, "items": [solid],
                                        "transforms": [0, 0, 0]}).created_ids
        repeated = model.add_mapped_items({"body_context": seed.body_context, "representation_map": first.map_id,
                                           "transforms": [0, 1, 0]}).created_ids
        model.save(path)
    with slopifc.open(path) as reopened:
        assert reopened.by_id(beam).is_a("IfcBeam")
        assert reopened.by_id(pile).is_a("IfcPile")
        d = reopened.by_id(door)
        assert (d.Tag, d.ObjectType, d.OverallHeight, d.OverallWidth) == ("D1", "Inside", 2.1, 1)
        assert "DOOR" in str(d.PredefinedType)
        assert reopened.by_id(room).LongName == "Reading room"
        assert next(iter(reopened.by_type("IfcMember"))).id == member
        reps = reopened.by_id(member).Representation.Representations
        assert len(reps) == 2 and any(rep.id == axis for rep in reps)
        parts, = [rel for rel in reopened.by_type("IfcRelAggregates") if rel.RelatingObject.id == door]
        assert [part.id for part in parts.RelatedObjects] == [member]
        voids = reopened.by_type("IfcRelVoidsElement")
        assert sorted((v.RelatingBuildingElement.id, v.RelatedOpeningElement.id) for v in voids) == [
            (member, opening) for opening in openings
        ]
        assert reopened.by_id(openings[0]).Tag is None
        assert reopened.by_id(openings[1]).Tag == "Second"
        assert reopened.by_id(repeated.row_ids[0]).MappingSource.id == first.map_id


def test_named_creation_shares_layout_across_type_name_case():
    from slopifc.edit import _entity_layout
    with slopifc.create("IFC4") as model:
        with model.transaction() as tx:
            oak = tx.create_typed("IfcMaterial", Name="Oak")
            hits = _entity_layout.cache_info().hits
            pine = tx.create_typed("ifcmaterial", Name="Pine")
            assert _entity_layout.cache_info().hits == hits + 1
        assert (model.by_id(oak).Name, model.by_id(pine).Name) == ("Oak", "Pine")


def test_bulk_builders_join_typed_transaction():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("Project", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        with model.transaction() as tx:
            material = tx.create_typed("IfcMaterial", Name="Oak")
            solid, = tx.add_swept_solids({
                "profile_kinds": [0], "profile_parameters": [1, 2, 0, 0], "placements": {"positions": [0, 0, 0]},
                "kinds": [0], "directions": [0, 0, 1], "depths_or_angles": [3],
            }).row_ids
            wall, = tx.add_products({
                "kinds": [0], "placements": {"positions": [0, 0, 0]}, "body_context": seed.body_context,
                "containers": [seed.storey], "items": [solid], "item_offsets": [0, 1], "names": ["Wall"],
            }).row_ids
        assert model.by_id(wall).Name == "Wall"
        assert model.by_id(material).Name == "Oak"
        model.undo()
        assert wall not in model and material not in model


def test_dropped_transaction_does_not_lock_the_model(tmp_path):
    with slopifc.open_for_edit(WALL) as model:
        transaction = model.transaction().begin()
        transaction.stage_attributes([(20, 2, "Lost")])
        with pytest.raises(slopifc.IfcEditError, match="transaction_active"):
            model.set_attribute(20, "Name", "Refused")
        del transaction
        gc.collect()
        model.set_attribute(20, "Name", "Kept")
        assert model.by_id(20).Name == "Kept"
        assert model.get_revision() == 1
        # Saving is a next call too.
        for save in (lambda: model.release_save(model.save_buffered(expected_revision=1)),
                     lambda: model.write_to(io.BytesIO(), expected_revision=1).release(),
                     lambda: model.save(tmp_path / "saved.ifc")):
            transaction = model.transaction().begin()
            del transaction
            gc.collect()
            save()


def test_live_validation_discloses_unchecked_rules():
    with slopifc.open_for_edit(COLUMN) as model:
        report = model.validate(max_diagnostics=0)
        assert report["format_version"] == 2
        omitted = {row["rule"] for row in report["omissions"] if row["sections"] > 0}
        assert "where" in omitted and "inverse" not in omitted
        assert model.validate(work_budget=0)["format_version"] == 1
        assert model.validate(work_budget=0, budget_version=2)["consumed_work"] == 0
        with pytest.raises(ValueError, match="budget_version"):
            model.validate(budget_version=2**32 + 1)


def test_ref_as_express_id():
    with slopifc.create("IFC4") as model:
        ids = model.bootstrap("P", spatial=dict(site="S", building="B", storey="L")).created_ids.bootstrap
        site = slopifc.Ref(ids.site)
        with model.transaction() as tx:
            tx.stage_attributes([(site, 7, "Plot 7")])
        assert model.by_id(site).LongName == "Plot 7"
        upper, = model.add_storeys(slopifc.Ref(ids.building), [{"name": "Upper", "elevation": 3}]).created_ids.row_ids
        assert model.by_id(upper).Name == "Upper"
        assert model.query_semantics(site) == model.query_semantics([ids.site])


def test_edit_value_wire():
    from slopifc.edit_values import encode_value

    assert encode_value(slopifc.Ref(1)) == b"\x0a" + (1).to_bytes(8, "little")
    assert encode_value(1) == b"\x02" + (1).to_bytes(8, "little")
    assert encode_value(slopifc.TypedValue("IFCREAL", (1.0,))) == (
        b"\x0b\x07\x00\x00\x00IFCREAL\x04\x00\x00\x00\x00\x00\x00\xf0\x3f"
    )
    with pytest.raises(ValueError, match="finite"):
        encode_value(float("inf"))
    for name in ("", "1A", "_A", "A-B", "A\u00e9"):
        with pytest.raises(ValueError, match="EXPRESS identifier"):
            encode_value(slopifc.Enumeration(name))


def test_bootstrap_fixed_ids():
    ids = [slopifc.generate_global_id(bytes([i]) * 16) for i in range(1, 5)]
    with slopifc.create("IFC4", bootstrap={"projectName": "P", "globalIds": ids[:1]}) as model:
        assert model.by_type("IfcProject")[0].GlobalId == ids[0]
    spatial = {"site": "S", "building": "B", "storey": "G"}
    def build():
        with slopifc.create("IFC4") as model:
            with pytest.raises(ValueError, match="mutually exclusive"):
                model.bootstrap("P", global_ids=ids, spatial=spatial, random_bytes=bytes(112))
            model.bootstrap("P", global_ids=ids, spatial=spatial)
            assert [model.by_type(t)[0].GlobalId for t in (
                "IfcProject", "IfcSite", "IfcBuilding", "IfcBuildingStorey")] == ids
            return [rel.GlobalId for rel in model.by_type("IfcRelAggregates")]
    relations = build()
    assert len(set(ids + relations)) == 7
    assert relations == build()


def test_author_storeys_and_spaces(tmp_path):
    path = tmp_path / "rooms.ifc"
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap("Rooms", spatial={"site": "Site", "building": "Building", "storey": "Ground"})
        ids = boot.created_ids.bootstrap
        stable = ["0ABCDEF0123456789abcd" + c for c in "XYZ"]
        floors = model.add_storeys(ids.building, [{"name": "Upper", "elevation": 3.5}], global_ids=stable[:1]).created_ids
        upper, = floors.row_ids
        solid, = model.add_swept_solids({
            "profile_kinds": [3], "profile_parameters": [0, 0, 0, 0], "placements": {"positions": [0, 0, 0]},
            "kinds": [0], "directions": [0, 0, 1], "depths_or_angles": [2.8],
            "ring_points": [0, 0, 4, 0, 4, 3, 0, 3], "ring_offsets": [0, 4], "profile_ring_offsets": [0, 1],
        }).created_ids.row_ids
        products = model.add_products({
            "global_ids": stable[1:],
            "kinds": [8, 0], "placements": {"positions": [0, 0, 0, 0, 0, 0]}, "body_context": ids.body_context,
            "containers": [upper, upper], "items": [solid, solid], "item_offsets": [0, 1, 2], "names": ["Room", "Wall"],
        }).created_ids
        room, wall = products.row_ids
        model.set_attribute(room, "LongName", "Meeting room")
        model.save(path)

    with slopifc.open(path) as reopened:
        assert len(reopened.by_type("IfcBuildingStorey")) == 2
        assert reopened.by_id(upper).Elevation == 3.5
        assert [reopened.by_id(id_).GlobalId for id_ in (upper, room, wall)] == stable
        placements = tuple(reopened.by_id(id_).ObjectPlacement.id for id_ in (upper, room, wall))
        assert placements == floors.placement_ids + products.placement_ids
        space, = reopened.by_type("IfcSpace")
        assert (space.id, space.Name, space.LongName) == (room, "Room", "Meeting room")
        aggregate, = [rel for rel in reopened.by_type("IfcRelAggregates") if rel.RelatingObject.id == upper]
        assert [entity.id for entity in aggregate.RelatedObjects] == [room]
        containment, = reopened.by_type("IfcRelContainedInSpatialStructure")
        assert containment.RelatingStructure.id == upper
        assert [entity.id for entity in containment.RelatedElements] == [wall]


def _document(rows: bytes) -> bytes:
    return b"ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" + rows + b"ENDSEC;END-ISO-10303-21;"


def test_text_that_is_not_utf8_keeps_its_bytes():
    data = _document(b"#2=IFCWALL('w',$,'\xe9',$,$,$,$,$,$);")
    with slopifc.open_bytes(data) as model, slopifc.open_for_edit_bytes(data) as editable:
        for wall in model.by_id(2), editable.by_id(2):
            assert wall.Name == wall[2] == wall.get_info()["Name"] == "\udce9"
        editable.set_attribute(2, "Name", "A")
        assert r"\udce9" in str(editable.diff())


def test_both_readers_give_attributes_without_a_schema_name_the_same_name():
    data = _document(b"#1=IFCPRESENTATIONSTYLEASSIGNMENT((#2));#2=IFCCURVESTYLE($,$,$,$,$);#3=IFCUNKNOWN('a');")
    with slopifc.open_bytes(data) as model, slopifc.open_for_edit_bytes(data) as editable:
        for index in 1, 3:
            assert list(model.by_id(index).get_info()) == list(editable.by_id(index).get_info())


def test_thin_sloped_parts_far_from_middle_and_sectioned_solid_near_joint(tmp_path):
    Ref, Enumeration = slopifc.Ref, slopifc.Enumeration
    # #52: 2000 x 100 x 3 mm sloped slabs at +/- 4.2 km stay drawn.
    up, along = (0.01, -0.025, 1.0), (math.cos(1.3), math.sin(1.3), 0.02)
    model = slopifc.create("IFC4X3_ADD2")
    body = Ref(model.bootstrap("far").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        direction = lambda *c: new("IfcDirection", [float(x) for x in c])
        solid = new("IfcExtrudedAreaSolid", new("IfcRectangleProfileDef", Enumeration("AREA"), None, None, 2.0, 0.1), None, direction(0, 0, 1), 0.003)
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "SweptSolid", [solid])])
        for i, at in enumerate((-4200.0, 4200.0)):
            frame = new("IfcAxis2Placement3D", new("IfcCartesianPoint", [at, at, 0.0]), direction(*up), direction(*along))
            new("IfcSurfaceFeature", slopifc.generate_global_id(bytes([i] * 16)), None, None, None, None, new("IfcLocalPlacement", None, frame), shape, None, None)
    far_path = tmp_path / "far.ifc"
    model.save(far_path)
    model.close()
    with slopifc.open(far_path) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        assert len(g.entities.express_ids) == 2

    # #109: sectioned solid starting 1e-6 m before an alignment segment joint.
    model = slopifc.create("IFC4X3_ADD2")
    body = Ref(model.bootstrap("joint").created_ids.bootstrap.body_context)
    with model.transaction() as tx:
        new = lambda kind, *x: Ref(tx.create_typed(kind, x))
        m = lambda x: slopifc.TypedValue("IFCLENGTHMEASURE", (float(x),))
        point = lambda *c: new("IfcCartesianPoint", [float(x) for x in c])
        line = new("IfcLine", point(0, 0), new("IfcVector", new("IfcDirection", [1.0, 0.0]), 1.0))
        segment = lambda x, length, code="CONTINUOUS": new("IfcCurveSegment", Enumeration(code), new("IfcAxis2Placement2D", point(x, 0), new("IfcDirection", [1.0, 0.0])), m(0), m(length), line)
        parts = lambda: [segment(0, 50), segment(50, 50), segment(100, 0, "DISCONTINUOUS")]
        curve = new("IfcGradientCurve", parts(), False, new("IfcCompositeCurve", parts(), False), None)
        outline = new("IfcRectangleProfileDef", Enumeration("AREA"), None, None, 1.0, 0.2)
        at = lambda s: new("IfcAxis2PlacementLinear", new("IfcPointByDistanceExpression", m(s), None, None, None, curve), None, None)
        solid = new("IfcSectionedSolidHorizontal", curve, [outline, outline], [at(50.0 - 1e-6), at(90.0)])
        new("IfcCourse", slopifc.generate_global_id(bytes(16)), None, None, None, None, None, new("IfcProductDefinitionShape", None, None, [
            new("IfcShapeRepresentation", body, "Body", "AdvancedSweptSolid", [solid])]), None, None)
    joint_path = tmp_path / "joint.ifc"
    model.save(joint_path)
    model.close()
    with slopifc.open(joint_path) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        assert len(g.entities.express_ids) == 1


def test_bulk_builder_gaps_bspline_profile_and_strict_limit_detail(tmp_path):
    Ref, Enumeration = slopifc.Ref, slopifc.Enumeration
    # #62: hollow profiles, empty assembly, space-in-space, IfcSurfaceFeature, and #111 bytes fast path.
    model = slopifc.create("IFC4X3_ADD2", timestamp="2026-01-01T00:00:00Z")
    ids = model.bootstrap("Bulk", spatial={"site": "S", "building": "B", "storey": "L"}).created_ids.bootstrap
    with model.transaction() as tx:
        solids = tx.add_swept_solids({
            "profile_kinds": bytes([slopifc.IfcProfileKind.CIRCLE_HOLLOW, slopifc.IfcProfileKind.RECTANGLE_HOLLOW]),
            "profile_parameters": [[0.2, 0.02, 0, 0], [0.4, 0.3, 0.02, 0]],
            "placements": [[0.0, 0.0, 0.0], [1.0, 0.0, 0.0]],
            "kinds": bytes([0, 0]),
            "directions": [[0.0, 0.0, 1.0], [0.0, 0.0, 1.0]],
            "depths_or_angles": [2.0, 2.0],
        }).row_ids
        asm = tx.add_products({"type_names": ["IfcElementAssembly"], "names": ["Asm"], "placements": [[0.0, 0.0, 0.0]],
                               "containers": [ids.storey], "body_context": 0, "items": [], "item_offsets": [0, 0],
                               "random_bytes": bytes(range(32))}).row_ids[0]
        s1 = tx.add_products({"kinds": bytearray([8]), "placements": [[0.0, 0.0, 0.0]], "containers": [ids.storey],
                              "body_context": ids.body_context, "items": [solids[0]], "item_offsets": [0, 1]}).row_ids[0]
        tx.add_products({"kinds": bytes([8]), "placements": [[0.0, 0.0, 0.0]], "containers": [s1],
                         "body_context": ids.body_context, "items": [solids[1]], "item_offsets": [0, 1]})
        tx.add_products({"type_names": ["IfcSurfaceFeature"], "placements": [[0.0, 0.0, 0.0]], "containers": [asm],
                         "body_context": ids.body_context, "items": [solids[0]], "item_offsets": [0, 1]})
        # #73: B-spline profile outline + bytearray type_name in create_typed_many
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda x, y: new("IfcCartesianPoint", [float(x), float(y)])
        bs = new("IfcBSplineCurveWithKnots", 2, [pt(0, 0), pt(1, 0), pt(1, 1), pt(0, 1), pt(0, 0)],
                 Enumeration("UNSPECIFIED"), True, False, [3, 1, 1, 3], [0.0, 0.33, 0.66, 1.0], Enumeration("UNSPECIFIED"))
        prof = new("IfcArbitraryClosedProfileDef", Enumeration("AREA"), None, bs)
        bs_solid = new("IfcExtrudedAreaSolid", prof, None, new("IfcDirection", [0.0, 0.0, 1.0]), 1.0)
        tx.add_products({"type_names": ["IfcPlate"], "placements": [[2.0, 0.0, 0.0]], "containers": [ids.storey],
                         "body_context": ids.body_context, "items": [bs_solid.express_id], "item_offsets": [0, 1]})
        # Bytearray and writable memoryview type names remain accepted by create_typed_many.
        assert len(tx.create_typed_many([(bytearray(b"IfcCartesianPoint"), ([1.0, 2.0, 3.0],)),
                                         (memoryview(bytearray(b"IfcCartesianPoint")), ([4.0, 5.0, 6.0],))])) == 2
    # IFC4X3 rejects IfcSurfaceFeature placed directly in a storey (requires an IfcElement host).
    with pytest.raises(slopifc.IfcEditError):
        with model.transaction() as tx:
            tx.add_products({"type_names": ["IfcSurfaceFeature"], "placements": [[0.0, 0.0, 0.0]],
                             "containers": [ids.storey], "items": [], "item_offsets": [0, 0]})
    # _column must not trust a bytes subclass that overrides __len__.
    from slopifc.edit import _Keep, _column
    class _LyingBytes(bytes):
        def __len__(self):
            return 64
    _, count = _column(_Keep(), _LyingBytes(b"q"), "u1", 1, "kinds")
    assert count == 1
    bulk_path = tmp_path / "bulk.ifc"
    model.save(bulk_path)
    model.close()
    assert "IFCRELADHERESTOELEMENT(" in bulk_path.read_text()
    with slopifc.open(bulk_path) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        assert g.products.left_out == 0
        assert g.products.emitted == 2  # IfcSurfaceFeature + B-spline IfcPlate (spaces are non-building scope)

    # 4-segment closed degree-1 B-spline profile honors exact max_segments cap (4 passes, 3 fails).
    m4 = slopifc.create("IFC4")
    b4 = m4.bootstrap("Cap", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with m4.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pts = [new("IfcCartesianPoint", [float(x), float(y)]) for x, y in ((0, 0), (2, 0), (2, 1), (0, 1))]
        bs = new("IfcBSplineCurveWithKnots", 1, [*pts, pts[0]], Enumeration("UNSPECIFIED"), True, False,
                 [2, 1, 1, 1, 2], [0.0, 1.0, 2.0, 3.0, 4.0], Enumeration("UNSPECIFIED"))
        solid = new("IfcExtrudedAreaSolid", new("IfcArbitraryClosedProfileDef", Enumeration("AREA"), None, bs),
                    None, new("IfcDirection", [0.0, 0.0, 1.0]), 1.0)
        tx.add_products({"type_names": ["IfcPlate"], "placements": [[0.0, 0.0, 0.0]], "containers": [b4.storey],
                         "body_context": b4.body_context, "items": [solid.express_id], "item_offsets": [0, 1]})
    cap_path = tmp_path / "cap.ifc"
    m4.save(cap_path)
    m4.close()
    with slopifc.open(cap_path) as f:
        assert f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=slopifc.CurveQuality(0.01, 0.3, 4))).products.emitted == 1
        with pytest.raises(slopifc.GeometryError):
            f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=slopifc.CurveQuality(0.01, 0.3, 3)))

    # #56: strict mode names the swept-disk intersection-pair limit.
    model = slopifc.create("IFC4")
    boot = model.bootstrap("Limit", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        new = lambda what, *a: Ref(tx.create_typed(what, a))
        axes = new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None)
        points = [[math.cos(i * math.pi / 18), math.sin(i * math.pi / 18), i / 360] for i in range(2830)]
        disk = new("IfcSweptDiskSolid", new("IfcIndexedPolyCurve", new("IfcCartesianPointList3D", points), None, None), 0.02, None, None, None)
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SolidModel", [disk])])
        prod = new("IfcBuildingElementProxy", slopifc.generate_global_id(), None, None, None, None, new("IfcLocalPlacement", None, axes), shape, None, None)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [prod], Ref(boot.storey))
    lim_path = tmp_path / "lim.ifc"
    model.save(lim_path)
    model.close()
    with slopifc.open(lim_path) as f:
        with pytest.raises(slopifc.GeometryError, match=r"swept-disk intersection-pair limit"):
            f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))


def test_wave1_geometry_alignment_tapered_openings_and_instancing(tmp_path):
    Ref, E, TypedValue = slopifc.Ref, slopifc.Enumeration, slopifc.TypedValue

    # #264: map-coordinate bend near alignment start is preserved.
    m = slopifc.create("IFC4X3_ADD2")
    body = Ref(m.bootstrap("P").created_ids.bootstrap.body_context)
    with m.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        lm = lambda v: TypedValue("IFCLENGTHMEASURE", (float(v),))
        line = new("IfcLine", pt(0, 0), new("IfcVector", new("IfcDirection", [1.0, 0.0]), 1.0))
        seg1 = new("IfcCurveSegment", E("CONTINUOUS"), new("IfcAxis2Placement2D", pt(500000, 6000000), new("IfcDirection", [1.0, 0.0])), lm(0), lm(10.0), line)
        seg2 = new("IfcCurveSegment", E("DISCONTINUOUS"), new("IfcAxis2Placement2D", pt(500010, 6000000), new("IfcDirection", [math.cos(0.05), math.sin(0.05)])), lm(0), lm(10.0), line)
        plan = new("IfcCompositeCurve", [seg1, seg2], False)
        grad = new("IfcGradientCurve", [new("IfcCurveSegment", E("DISCONTINUOUS"), new("IfcAxis2Placement2D", pt(0, 100), new("IfcDirection", [1.0, 0.0])), lm(0), lm(20.0), line)], False, plan, None)
        prof = new("IfcRectangleProfileDef", E("AREA"), None, None, 0.4, 0.2)
        at = lambda s: new("IfcAxis2PlacementLinear", new("IfcPointByDistanceExpression", lm(s), None, None, None, grad), None, None)
        solid = new("IfcSectionedSolidHorizontal", grad, [prof, prof], [at(9.95), at(15.0)])
        new("IfcCourse", slopifc.generate_global_id(), None, None, None, None, None, new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedSweptSolid", [solid])]), None, None)
    p = tmp_path / "264.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        assert len(f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict")).entities.express_ids) == 1

    # #114, #115, #153: 6-decimal cant, IfcLine cant interpolation, and IfcPolynomialCurve constant term y[0]=10.
    m = slopifc.create("IFC4X3_ADD2")
    body = Ref(m.bootstrap("P").created_ids.bootstrap.body_context)
    with m.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        lm = lambda v: TypedValue("IFCLENGTHMEASURE", (float(v),))
        line = new("IfcLine", pt(0, 0), new("IfcVector", new("IfcDirection", [1.0, 0.0]), 1.0))
        plan = new("IfcCompositeCurve", [
            new("IfcCurveSegment", E("CONTINUOUS"), new("IfcAxis2Placement2D", pt(0, 0), new("IfcDirection", [1.0, 0.0])), lm(0), lm(50), line),
            new("IfcCurveSegment", E("DISCONTINUOUS"), new("IfcAxis2Placement2D", pt(50, 0), new("IfcDirection", [1.0, 0.0])), lm(0), lm(0), line),
        ], False)
        parabola = new("IfcPolynomialCurve", new("IfcAxis2Placement2D", pt(0, 0), None), [0.0, 1.0], [10.0, 0.02, -0.0004], None)
        length = 2 * (0.02 * math.sqrt(1.0004) + math.asinh(0.02)) / 0.0016
        grad = new("IfcGradientCurve", [
            new("IfcCurveSegment", E("CONTINUOUS"), new("IfcAxis2Placement2D", pt(0, 10), new("IfcDirection", [1.0, 0.02])), lm(0), lm(length), parabola),
            new("IfcCurveSegment", E("DISCONTINUOUS"), new("IfcAxis2Placement2D", pt(50, 10), new("IfcDirection", [1.0, -0.02])), lm(0), lm(0), line),
        ], False, plan, None)
        cant = new("IfcSegmentedReferenceCurve", [
            new("IfcCurveSegment", E("CONTINUOUS"), new("IfcAxis2Placement3D", pt(0, 0, 0), new("IfcDirection", [0.0, 0.0, 1.0]), new("IfcDirection", [1.0, 0.0024, 0.0])), lm(0), lm(25), line),
            new("IfcCurveSegment", E("DISCONTINUOUS"), new("IfcAxis2Placement3D", pt(25, 0.06, 0), new("IfcDirection", [0.0, 0.12, 0.992774]), new("IfcDirection", [1.0, 0.0, 0.0])), lm(0), lm(25), line),
        ], False, grad, None)
        prof = new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 0.2)
        at = lambda s: new("IfcAxis2PlacementLinear", new("IfcPointByDistanceExpression", lm(s), None, None, None, cant), None, None)
        solid = new("IfcSectionedSolidHorizontal", cant, [prof, prof], [at(0), at(50)])
        new("IfcCourse", slopifc.generate_global_id(), None, None, None, None, None, new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "AdvancedSweptSolid", [solid])]), None, None)
    p = tmp_path / "cant_poly.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        assert len(g.entities.express_ids) == 1
        assert g.model_bounds[1][2] - g.model_bounds[0][2] > 0.55

    # #147: tapered cone Boolean at x=64 m and x=500 m.
    for x in (64.0, 500.0):
        m = slopifc.create("IFC4")
        boot = m.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        with m.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            at = lambda *c: new("IfcAxis2Placement3D", new("IfcCartesianPoint", [float(v) for v in c]), None, None)
            disc = lambda r: new("IfcCircleProfileDef", E("AREA"), None, None, r)
            up = new("IfcDirection", [0.0, 0.0, 1.0])
            box = new("IfcExtrudedAreaSolid", new("IfcRectangleProfileDef", E("AREA"), None, None, 10.0, 10.0), at(x, 0, 0), up, 3.0)
            cone = new("IfcExtrudedAreaSolidTapered", disc(1.0), at(x, 0, -1), up, 5.0, disc(3.0))
            item = new("IfcBooleanResult", E("DIFFERENCE"), box, cone)
            shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "CSG", [item])])
            slab = new("IfcSlab", slopifc.generate_global_id(), None, None, None, None, new("IfcLocalPlacement", None, at(0, 0, 0)), shape, None, None)
            new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [slab], Ref(boot.storey))
        p = tmp_path / f"147_{int(x)}.ifc"
        m.save(p)
        m.close()
        with slopifc.open(p) as f:
            g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=5, curve_quality=slopifc.CurveQuality(0.0005, 0.35, 4096)))
            assert len(g.instances) == 1 and g.report["records"] == []
            mesh = g.instance_mesh(0)
            a, b, c = (mesh.vertices[mesh.triangles[:, k]].astype(float) - (x, 0, 0) for k in range(3))
            vol = ((b[:, [1, 2, 0]] * c[:, [2, 0, 1]] - b[:, [2, 0, 1]] * c[:, [1, 2, 0]]) * a).sum() / 6
            assert abs(vol - 261.18) < 0.25

    # #258: 30 mapped round bolts authored at x=100 m share 1 master mesh.
    m = slopifc.create("IFC4")
    boot = m.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with m.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        at = lambda *c: new("IfcAxis2Placement3D", new("IfcCartesianPoint", [float(v) for v in c]), None, None)
        bar = new("IfcExtrudedAreaSolid", new("IfcCircleProfileDef", E("AREA"), None, None, 0.012), at(100, 0, 0), new("IfcDirection", [0.0, 0.0, 1.0]), 0.1)
        rmap = new("IfcRepresentationMap", at(0, 0, 0), new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [bar]))
        op = new("IfcCartesianTransformationOperator3D", None, None, new("IfcCartesianPoint", [0.0, 0.0, 0.0]), 1.0, None)
        prods = [new("IfcMechanicalFastener", slopifc.generate_global_id(), None, None, None, None,
                     new("IfcLocalPlacement", None, at(0, k * 0.2, 0)),
                     new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "MappedRepresentation", [new("IfcMappedItem", rmap, op)])]),
                     None, None, None, None) for k in range(30)]
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, prods, Ref(boot.storey))
    p = tmp_path / "258.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict", curve_quality=slopifc.CurveQuality(0.0005, 0.1, 4096)))
        assert len(g.instances) == 30
        assert len(set(g.instances.geometry_indices.tolist())) == 1

    # #116: 120 distant faceted-brep excavations cut cleanly without hitting resource_limit.
    m = slopifc.create("IFC4X3_ADD2")
    boot = m.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    guid = slopifc.generate_global_id
    with m.transaction() as tx:
        new = lambda k, *a: Ref(tx.create_typed(k, a))
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None))
        shape = lambda k, item: new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", k, [item])])
        ground = new("IfcGeomodel", guid(), None, "Ground", None, None, place, None, None)
        cube = new("IfcExtrudedAreaSolid", new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 1.0), None, new("IfcDirection", [0.0, 0.0, 1.0]), 1.0)
        part = new("IfcGeotechnicalStratum", guid(), None, "Part", None, None, place, shape("SweptSolid", cube), None, E("SOLID"))
        new("IfcRelAggregates", guid(), None, None, None, ground, [part])
        new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [ground], Ref(boot.site))
        quads = ((0, 3, 2, 1), (4, 5, 6, 7), (0, 1, 5, 4), (1, 2, 6, 5), (2, 3, 7, 6), (3, 0, 4, 7))
        for k in range(120):
            ox = 20.0 * k
            c = [new("IfcCartesianPoint", [float(px), float(py), float(pz)]) for px, py, pz in (
                (ox - 1, -1, 0.8), (ox + 1, -1, 0.8), (ox + 1, 1, 0.8), (ox - 1, 1, 0.8),
                (ox - 1, -1, 1.1), (ox + 1, -1, 1.1), (ox + 1, 1, 1.1), (ox - 1, 1, 1.1),
            )]
            fs = [new("IfcFace", [new("IfcFaceOuterBound", new("IfcPolyLoop", [c[i] for i in q]), True)]) for q in quads]
            pit = new("IfcEarthworksCut", guid(), None, "Pit", None, None, place, shape("Brep", new("IfcFacetedBrep", new("IfcClosedShell", fs))), None, E("EXCAVATION"))
            new("IfcRelVoidsElement", guid(), None, None, None, ground, pit)
    p = tmp_path / "116.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(entity_types=["IfcGeotechnicalStratum"], diagnostics="strict"))
        mesh = g.instance_mesh(0)
        a, b, c = (mesh.vertices[mesh.triangles[:, k]].astype(float) for k in range(3))
        vol = ((b[:, [1, 2, 0]] * c[:, [2, 0, 1]] - b[:, [2, 0, 1]] * c[:, [1, 2, 0]]) * a).sum() / 6
        assert abs(vol - 0.8) < 1e-3


def test_wave2_autoinstancing_and_spatial_holes(tmp_path):
    pytest.importorskip("numpy")
    E, Ref = slopifc.Enumeration, slopifc.Ref

    # #123: hole inside another hole among 90 and 200 holes classifies as overlapping_holes/model.
    for count in (90, 200):
        m = slopifc.create("IFC4X3_ADD2")
        body = Ref(m.bootstrap("case").created_ids.bootstrap.body_context)
        with m.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            def square(x, y, size):
                pts = [new("IfcCartesianPoint", [float(a), float(b)]) for a, b in ((x, y), (x + size, y), (x + size, y + size), (x, y + size))]
                return new("IfcPolyline", [*pts, pts[0]])
            holes = [square(2 * (i % 16) + 0.5, 2 * (i // 16) + 0.5, 1) for i in range(count)] + [square(0.75, 0.75, 0.5)]
            prof = new("IfcArbitraryProfileDefWithVoids", E("AREA"), None, square(-1, -1, 40), holes)
            solid = new("IfcExtrudedAreaSolid", prof, None, new("IfcDirection", [0.0, 0.0, 1.0]), 0.1)
            shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", body, "Body", "SweptSolid", [solid])])
            new("IfcSlab", slopifc.generate_global_id(), None, None, None, None, None, shape, None, None)
        p = tmp_path / f"123_{count}.ifc"
        m.save(p)
        m.close()
        with slopifc.open(p) as f:
            g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
            assert len(g.instance_mesh(0).triangles) == 12
            assert [(r["reason"], r["detail"], r["origin"]) for r in g.report["records"]] == [
                ("profile_void_fallback", "overlapping_holes", "model")
            ]

    # #90 (holes): 2,000 round holes in a 50x40 slab prepare cleanly with zero diagnostics.
    cols, rows = 50, 40
    m = slopifc.create("IFC4")
    boot = m.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with m.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        x, y = cols / 2, rows / 2
        corners = [pt(0, 0), pt(x, 0), pt(x, y), pt(0, y)]
        circles = [new("IfcCircle", new("IfcAxis2Placement2D", pt(i % cols / 2 + 0.25, i // cols / 2 + 0.25), None), 0.125)
                   for i in range(cols * rows)]
        prof = new("IfcArbitraryProfileDefWithVoids", E("AREA"), None, new("IfcPolyline", [*corners, corners[0]]), circles)
        solid = new("IfcExtrudedAreaSolid", prof, None, new("IfcDirection", [0.0, 0.0, 1.0]), 0.25)
        shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [solid])])
        place = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", pt(0, 0, 0), None, None))
        slab = new("IfcSlab", slopifc.generate_global_id(), None, "Slab", None, None, place, shape, None, None)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [slab], Ref(boot.storey))
    p = tmp_path / "90_2000_holes.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        assert len(g.instances) == 1
        assert len(g.instance_mesh(0).triangles) > 200_000

    # Structural auto-instancing: 40 unmapped circular columns with distant Solid.Position share 1 master
    # while keeping all 40 distinct source representation_item_ids.
    m = slopifc.create("IFC4")
    boot = m.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with m.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
        zdir = new("IfcDirection", [0.0, 0.0, 1.0])
        origin_pl = new("IfcLocalPlacement", None, new("IfcAxis2Placement3D", pt(0, 0, 0), None, None))
        cols_ent = []
        for i in range(40):
            prof = new("IfcCircleProfileDef", E("AREA"), None, None, 0.25)
            pos = new("IfcAxis2Placement3D", pt(500_000.0 + i * 2.0, 500_000.0, 0.0), None, None)
            solid = new("IfcExtrudedAreaSolid", prof, pos, zdir, 3.0)
            shape = new("IfcProductDefinitionShape", None, None, [new("IfcShapeRepresentation", Ref(boot.body_context), "Body", "SweptSolid", [solid])])
            cols_ent.append(new("IfcColumn", slopifc.generate_global_id(), None, f"C{i}", None, None, origin_pl, shape, None, None))
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, cols_ent, Ref(boot.storey))
    p = tmp_path / "structural_autoinstance.ifc"
    m.save(p)
    m.close()
    with slopifc.open(p) as f:
        g = f.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"), workers=4, implicit_instancing=True)
        assert len(g.instances) == 40
        assert len(g.geometries) == 1
        assert len(g.batches) == 1
        assert len(set(g.instances.representation_item_ids.tolist())) == 40
