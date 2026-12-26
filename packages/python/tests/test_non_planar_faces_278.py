"""Warped polygon faces stay drawable, with a fabrication diagnostic (#278)."""

import numpy as np
import pytest

import slopifc
from slopifc import GeometryOptions


def document(body, items="#40", precision="1.E-5", units="$", products=1):
    walls = "".join(
        f"#{10000+i}=IFCPLATE('p{i}',$,'Pane',$,$,#4,#91,$,$);" for i in range(products)
    )
    return f"""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');
FILE_NAME('pane.ifc','2026-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));
#2=IFCAXIS2PLACEMENT3D(#1,$,$);
#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{precision},#2,$);
#4=IFCLOCALPLACEMENT($,#2);
#5=IFCSIUNIT(*,.LENGTHUNIT.,{units},.METRE.);
#6=IFCUNITASSIGNMENT((#5));
#7=IFCPROJECT('project',$,$,$,$,$,$,(#3),#6);
#8=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#3,$,.MODEL_VIEW.,$);
{body}
#90=IFCSHAPEREPRESENTATION(#8,'Body','Mixed',({items}));
#91=IFCPRODUCTDEFINITIONSHAPE($,$,(#90));
{walls}
ENDSEC;END-ISO-10303-21;""".encode()


def pane(brep, lift, start=0, tied=False, moved=False):
    # The same 1.5 m square and 16 mm thickness as the issue. The saddle
    # variant has equally long diagonals and two lifted opposite corners.
    low = [(0., 0., lift if tied else 0.), (1.5, 0., 0.), (1.5, 1.5, lift), (0., 1.5, 0.)]
    points = low + [(x, y, z + 0.016) for x, y, z in low]
    if moved:
        c, s = 0.5, np.sqrt(3.) / 2.
        rotation = np.array(((c, s*s, s*c), (0., c, -s), (-s, s*c, c*c)))
        points = [tuple(map(float, p)) for p in np.array(points) @ rotation.T + (100., 200., 300.)]
    return pane_from_points(brep, points, start)


def pane_from_points(brep, points, start=0):
    top = (5, 6, 7, 8)
    faces = [(4, 3, 2, 1), top[start:] + top[:start],
             (1, 2, 6, 5), (2, 3, 7, 6), (3, 4, 8, 7), (4, 1, 5, 8)]
    if brep:
        body = "".join(f"#{10+i}=IFCCARTESIANPOINT({p});" for i, p in enumerate(points, 1))
        for i, face in enumerate(faces):
            # Reverse the stored loop on one side and honour its bound sense.
            order = face[::-1] if i == 1 and start else face
            loop = ",".join(f"#{10+j}" for j in order)
            body += f"#{20+i}=IFCPOLYLOOP(({loop}));"
            body += f"#{30+i}=IFCFACEOUTERBOUND(#{20+i},{'.T.' if order == face else '.F.'});"
            body += f"#{50+i}=IFCFACE((#{30+i}));"
        return body + "#39=IFCCLOSEDSHELL((#50,#51,#52,#53,#54,#55));#40=IFCFACETEDBREP(#39);"
    # The unused point must not affect the plane or the bounds.
    body = f"#10=IFCCARTESIANPOINTLIST3D({tuple(points + [(999., 999., 999.)])});"
    body += "".join(f"#{20+i}=IFCINDEXEDPOLYGONALFACE({face});" for i, face in enumerate(faces))
    return body + "#40=IFCPOLYGONALFACESET(#10,.T.,(#20,#21,#22,#23,#24,#25),$);"


def check_pane(g, lift, tied=False):
    mesh = g.instance_mesh(0)
    corners = mesh.vertices[mesh.triangles]
    assert len(corners) == 12
    assert np.linalg.det(corners).sum() / 6 == pytest.approx(0.036, rel=1e-6)
    assert g.bodies().closed.tolist() == [True]
    assert g.bodies().volume[0] == pytest.approx(0.036, rel=1e-6)
    np.testing.assert_allclose(mesh.vertices.min(axis=0), [0, 0, 0], atol=1e-7)
    np.testing.assert_allclose(mesh.vertices.max(axis=0), [1.5, 1.5, lift + 0.016], atol=1e-7)
    assert np.max(np.abs(g.geometries.bounds)) < 2
    # The two opposite XY corners of each cap triangle span its diagonal.
    # Interpolate the two heights at the centre independently of volume.
    midpoints = []
    for tri in corners:
        if len(set(map(tuple, tri[:, :2]))) != 3:
            continue
        for p, q in zip(tri, np.roll(tri, 1, axis=0)):
            if np.all(p[:2] != q[:2]):
                midpoints.append((p[2] + q[2]) / 2)
    centre = lift if tied else 0
    np.testing.assert_allclose(sorted(midpoints), [centre] * 2 + [centre + 0.016] * 2, atol=1e-8)


@pytest.mark.parametrize("brep", [False, True])
@pytest.mark.parametrize("lift", [0., 1e-5, 1e-3, 1e-2, 1e-1])
def test_pane_volume_thickness_and_modes(brep, lift):
    with slopifc.open_bytes(document(pane(brep, lift))) as model:
        off = model.prepare_geometry()
        assert off.report is None
        check_pane(off, lift)
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        check_pane(g, lift)
        strict = GeometryOptions(diagnostics="strict", diagnostic_capacity=9)
        if lift <= 1e-5:
            assert g.report["records"] == []
            check_pane(model.prepare_geometry(strict), lift)
        else:
            assert g.report["counts"]["products"]["partial"] == 1
            assert g.report["counts"]["origins"]["model"] == 1
            assert g.report["records"] == [dict(
                product_id="10000", item_id="40", source_id="40", sub_id="40",
                reason="invalid_geometry", detail="non_planar_face", origin="model",
                occurrences=1, max_deviation_metres=pytest.approx(lift),
            )]
            with pytest.raises(slopifc.GeometryError) as exc:
                model.prepare_geometry(strict)
            assert exc.value.report["records"] == g.report["records"]


@pytest.mark.parametrize("brep", [False, True])
@pytest.mark.parametrize("tied", [False, True])
def test_cyclic_starts_and_equal_diagonals(brep, tied):
    for start in range(4):
        with slopifc.open_bytes(document(pane(brep, 0.1, start, tied))) as model:
            check_pane(model.prepare_geometry(), 0.1, tied)


@pytest.mark.parametrize("brep", [False, True])
def test_tie_survives_roundoff_in_translated_coordinates(brep):
    # Subtracting rounded source coordinates makes the nominally equal
    # diagonals compare in opposite orders on the two sides of this pane.
    with slopifc.open_bytes(document(pane(brep, 0.01, tied=True, moved=True))) as model:
        mesh = model.prepare_geometry().instance_mesh(0)
    local = mesh.vertices - mesh.vertices[0]
    assert np.linalg.det(local[mesh.triangles]).sum() / 6 == pytest.approx(0.036, abs=2e-5)


@pytest.mark.parametrize("brep", [False, True])
def test_rotated_saddle_with_rounded_minimum_x(brep):
    # A 50 mm saddle. The first two x coordinates round to the same value
    # on the translated cap only. Keep the source independent of BLAS.
    points = [
        (0.04972451580988469, 0., 0.005241424183609592),
        (0.0497245158098847, -1.4230249470757705, -0.4717281765248632),
        (0.24862257904942345, -0.9486832980505137, -1.8816712819158432),
        (0.14917354742965408, 0.4743416490252569, -1.4151845295745895),
        (0.0656363608690478, 0., 0.006918679922364662),
        (0.0656363608690478, -1.4230249470757705, -0.4700509207861081),
        (0.2645344241085866, -0.9486832980505137, -1.8799940261770882),
        (0.16508539248881718, 0.4743416490252569, -1.4135072738358345),
    ]
    for start in range(4):
        with slopifc.open_bytes(document(pane_from_points(brep, points, start))) as model:
            for options in (GeometryOptions(), GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9)):
                g = model.prepare_geometry(options)
                mesh = g.instance_mesh(0)
                v = mesh.vertices.astype(float)
                assert np.linalg.det((v - v[0])[mesh.triangles]).sum() / 6 == pytest.approx(0.036, abs=1e-7)
                assert g.bodies().closed.tolist() == [True]
                # Intersect the vertex sets of the two triangles on each cap.
                ids = np.linalg.norm(np.asarray(points)[:, None] - v, axis=2).argmin(axis=1)
                centres = []
                for cap in (ids[:4], ids[4:]):
                    a, b = [set(t) for t in mesh.triangles if set(t) <= set(cap)]
                    assert len(a & b) == 2
                    centres.append(v[list(a & b)].mean(axis=0))
                np.testing.assert_allclose(centres[1] - centres[0], np.subtract(points[4], points[0]), atol=1e-7)


@pytest.mark.parametrize("brep", [False, True])
@pytest.mark.parametrize("lift", [0.00001, 0.000010001])
def test_translated_precision_boundary(brep, lift):
    points = [(x, y, round(z + (lift if x and y else 0), 9))
              for z in (100., 100.016) for x, y in ((0., 0.), (1.5, 0.), (1.5, 1.5), (0., 1.5))]
    with slopifc.open_bytes(document(pane_from_points(brep, points))) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
        strict = GeometryOptions(diagnostics="strict", diagnostic_capacity=9)
        if lift == 1e-5:
            assert g.report["records"] == []
            assert len(model.prepare_geometry(strict).instances) == 1
        else:
            record, = g.report["records"]
            assert record["detail"] == "non_planar_face"
            assert record["max_deviation_metres"] == pytest.approx(lift, abs=1e-13)
            with pytest.raises(slopifc.GeometryError) as exc:
                model.prepare_geometry(strict)
            assert exc.value.report["records"] == [record]


def test_rounding_allowance_is_local_to_each_face():
    # The distant face is exactly at precision, but rounds slightly above
    # the nearby face. Only the latter establishes a real excess.
    body = """#10=IFCCARTESIANPOINTLIST3D(((0.,0.,100.),(1.,0.,100.),(1.,1.,100.00001),(0.,1.,100.),
        (0.,0.,0.),(1.,0.,0.),(1.,1.,0.000010000000002),(0.,1.,0.)));
    #20=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
    #21=IFCINDEXEDPOLYGONALFACE((5,6,7,8));
    #40=IFCPOLYGONALFACESET(#10,.F.,(#20,#21),$);"""
    with slopifc.open_bytes(document(body)) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=1))
    record, = g.report["records"]
    assert record["detail"] == "non_planar_face"
    assert record["max_deviation_metres"] == pytest.approx(100.00001 - 100., abs=1e-18)


@pytest.mark.parametrize("brep", [False, True])
@pytest.mark.parametrize("lift", [0., 0.001])
def test_reversed_opening_does_not_supply_host_deviation(brep, lift):
    # The cutter has inward-facing polygons and a larger (10 mm) warp.
    body = pane(brep, lift) + """
    #61=IFCCARTESIANPOINTLIST3D(((0.5,0.5,-1.),(1.,0.5,-1.),(1.,1.,-0.99),(0.5,1.,-1.),
                                (0.5,0.5,2.),(1.,0.5,2.),(1.,1.,2.01),(0.5,1.,2.)));
    #62=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
    #63=IFCINDEXEDPOLYGONALFACE((8,7,6,5));
    #64=IFCINDEXEDPOLYGONALFACE((5,6,2,1));
    #65=IFCINDEXEDPOLYGONALFACE((6,7,3,2));
    #66=IFCINDEXEDPOLYGONALFACE((7,8,4,3));
    #67=IFCINDEXEDPOLYGONALFACE((8,5,1,4));
    #60=IFCPOLYGONALFACESET(#61,.T.,(#62,#63,#64,#65,#66,#67),$);
    #80=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',(#60));
    #81=IFCPRODUCTDEFINITIONSHAPE($,$,(#80));
    #82=IFCOPENINGELEMENT('cut',$,$,$,$,#4,#81,$,.OPENING.);
    #83=IFCRELVOIDSELEMENT('rel',$,$,$,#10000,#82);"""
    with slopifc.open_bytes(document(body)) as model:
        for subtract in (False, True):
            g = model.prepare_geometry(GeometryOptions(
                diagnostics="best_effort", diagnostic_capacity=8, subtract_openings=subtract))
            assert len(g.instances) == 1
            records = g.report["records"]
            assert [(r["sub_id"], r.get("max_deviation_metres")) for r in records
                    if r["detail"] == "invalid_direction"] == ([("60", None)] if subtract else [])
            assert [(r["sub_id"], r["max_deviation_metres"]) for r in records
                    if r["detail"] == "non_planar_face"] == ([("40", pytest.approx(lift))] if lift else [])


@pytest.mark.parametrize("brep", [False, True])
def test_fully_subtracted_occurrences_do_not_report_warp(brep):
    # The opening covers the first mapped pane, but misses its translated copy.
    body = pane(brep, 0.001) + """
    #61=IFCCARTESIANPOINTLIST3D(((-1.,-1.,-1.),(2.,-1.,-1.),(2.,2.,-1.),(-1.,2.,-1.),
                                (-1.,-1.,1.),(2.,-1.,1.),(2.,2.,1.),(-1.,2.,1.)));
    #62=IFCINDEXEDPOLYGONALFACE((4,3,2,1));
    #63=IFCINDEXEDPOLYGONALFACE((5,6,7,8));
    #64=IFCINDEXEDPOLYGONALFACE((1,2,6,5));
    #65=IFCINDEXEDPOLYGONALFACE((2,3,7,6));
    #66=IFCINDEXEDPOLYGONALFACE((3,4,8,7));
    #67=IFCINDEXEDPOLYGONALFACE((4,1,5,8));
    #60=IFCPOLYGONALFACESET(#61,.T.,(#62,#63,#64,#65,#66,#67),$);
    #70=IFCSHAPEREPRESENTATION(#8,'Body','Mixed',(#40));
    #71=IFCREPRESENTATIONMAP(#2,#70);
    #72=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
    #73=IFCMAPPEDITEM(#71,#72);
    #74=IFCCARTESIANPOINT((5.,0.,0.));
    #75=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#74,1.,$);
    #76=IFCMAPPEDITEM(#71,#75);
    #80=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',(#60));
    #81=IFCPRODUCTDEFINITIONSHAPE($,$,(#80));
    #82=IFCOPENINGELEMENT('cut',$,$,$,$,#4,#81,$,.OPENING.);
    #83=IFCRELVOIDSELEMENT('rel',$,$,$,#10000,#82);"""
    options = GeometryOptions(diagnostics="best_effort", diagnostic_capacity=8, subtract_openings=True)
    with slopifc.open_bytes(document(body, "#73,#76")) as model:
        g = model.prepare_geometry(options)
        assert len(g.instances) == g.report["counts"]["occurrences"]["empty_items"] == 1
        record, = g.report["records"]
        assert record["detail"] == "non_planar_face"
        assert (record["item_id"], record["sub_id"], record["occurrences"]) == ("76", "40", 1)
    with slopifc.open_bytes(document(body, "#73")) as model:
        for mode in ("best_effort", "strict"):
            g = model.prepare_geometry(GeometryOptions(
                diagnostics=mode, diagnostic_capacity=8, subtract_openings=True))
            assert len(g.instances) == 0
            assert g.report["counts"]["products"]["empty"] == 1
            assert g.report["records"] == []


def test_indexed_colours_follow_the_two_cap_triangles():
    body = pane(False, 0.01) + """
    #41=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,1.,0.),(0.,0.,1.)));
    #42=IFCINDEXEDCOLOURMAP(#40,$,#41,(1,2,3,3,3,3));"""
    with slopifc.open_bytes(document(body)) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=1))
    assert g.report["observed_count"] == 1
    assert len(g.instances) == 3
    for index, material in enumerate(g.instances.material_indices):
        mesh = g.instance_mesh(index)
        colour = np.argmax(g.materials.rgba[material, :3])
        assert len(mesh.triangles) == [2, 2, 8][colour]
        if colour < 2:
            assert np.min(mesh.vertices[mesh.triangles, 2]) == pytest.approx(colour * 0.016, abs=1e-8)


@pytest.mark.parametrize("brep", [False, True])
@pytest.mark.parametrize("precision,lift,reported", [("0.01", 0.001, False), ("0.000001", 0.000002, True)])
def test_mapped_face_uses_declared_precision_when_other_context_omits_it(brep, precision, lift, reported):
    for outer, inner in [(precision, "$"), ("$", precision)]:
        body = pane(brep, lift) + f"""
        #70=IFCGEOMETRICREPRESENTATIONCONTEXT('Inner','Model',3,{inner},#2,$);
        #71=IFCSHAPEREPRESENTATION(#70,'Body','Mixed',(#40));
        #72=IFCREPRESENTATIONMAP(#2,#71);
        #73=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        #74=IFCMAPPEDITEM(#72,#73);"""
        data = document(body, "#74", precision=outer).replace(b"(#3),#6", b"(#3,#70),#6")
        with slopifc.open_bytes(data) as model:
            for mode in ("best_effort", "strict"):
                options = GeometryOptions(diagnostics=mode, diagnostic_capacity=8)
                # The mixed contexts still prevent render precision certification.
                if mode == "strict":
                    with pytest.raises(slopifc.GeometryError) as exc:
                        model.prepare_geometry(options)
                    report = exc.value.report
                else:
                    report = model.prepare_geometry(options).report
                    assert any(r["detail"] == "precision_loss" for r in report["records"])
                faces = [r for r in report["records"] if r["detail"] == "non_planar_face"]
                assert [r["max_deviation_metres"] for r in faces] == ([pytest.approx(lift)] if reported else [])


@pytest.mark.parametrize("precision,reported", [("2.1", False), ("2.", False), ("1.99", True), ("$", True)])
def test_millimetre_precision_and_pnindex(precision, reported):
    body = """#10=IFCCARTESIANPOINTLIST3D(((400.,0.,0.),(400.,400.,2.),(0.,400.,0.),(0.,0.,0.)));
    #20=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
    #40=IFCPOLYGONALFACESET(#10,.F.,(#20),(4,1,2,3));"""
    with slopifc.open_bytes(document(body, precision=precision, units=".MILLI.")) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=1))
    assert len(g.instances) == 1
    assert g.report["observed_count"] == int(reported)
    if reported:
        assert g.report["records"][0]["max_deviation_metres"] == pytest.approx(0.002)


def test_warped_concave_quad_keeps_its_longer_interior_diagonal():
    body = """#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(10.,-1.,0.),(8.,0.,0.01),(10.,1.,0.)));
    #20=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
    #40=IFCPOLYGONALFACESET(#10,.F.,(#20),$);"""
    with slopifc.open_bytes(document(body)) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=2))
    assert g.report["records"][0]["detail"] == "non_planar_face"
    mesh = g.instance_mesh(0)
    assert len(mesh.triangles) == 2
    for triangle in mesh.vertices[mesh.triangles]:
        np.testing.assert_allclose(sorted(triangle[:, 0]), [0, 8, 10], atol=1e-7)


def test_bad_index_retains_topology_diagnostic():
    body = """#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
    #20=IFCINDEXEDPOLYGONALFACE((1,2,999));
    #40=IFCPOLYGONALFACESET(#10,.F.,(#20),$);"""
    with slopifc.open_bytes(document(body)) as model:
        g = model.prepare_geometry(GeometryOptions(diagnostics="best_effort", diagnostic_capacity=9))
    assert len(g.instances) == 0
    assert any(r["detail"] == "invalid_index" for r in g.report["records"])
    assert all("max_deviation_metres" not in r for r in g.report["records"])


def test_many_solids_per_product_and_shared_occurrences():
    # More solids than the fixed catalog of causes in one worker slot.
    count = 180
    body = """#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1500.,0.,0.),(1500.,1500.,2.),
    (0.,1500.,0.),(3000.,0.,0.),(4500.,0.,0.),(4500.,1500.,10.),(3000.,1500.,0.)));
    #20=IFCINDEXEDPOLYGONALFACE((1,2,3,4));
    #21=IFCINDEXEDPOLYGONALFACE((5,6,7,8));"""
    for n in range(count):
        faces = "#20,#21" if n % 2 else "#20"
        body += f"#{100+n}=IFCPOLYGONALFACESET(#10,.F.,({faces}),$);"
    ids = ",".join(f"#{100+n}" for n in range(count))
    body += f"""#80=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',({ids}));
    #81=IFCREPRESENTATIONMAP(#2,#80);
    #82=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
    #83=IFCMAPPEDITEM(#81,#82);
    #84=IFCMAPPEDITEM(#81,#82);"""
    data = document(body, "#83,#84", precision="1.", units=".MILLI.", products=10)
    with slopifc.open_bytes(data) as model:
        for capacity in (0, 3, count * 10):
            options = GeometryOptions(diagnostics="best_effort", diagnostic_capacity=capacity)
            report = model.prepare_geometry(options, workers=1).report
            assert model.prepare_geometry(options, workers=4).report == report
            assert report["observed_count"] == count * 10
            assert report["stored_count"] == capacity
            assert report["truncated"] == (capacity < count * 10)
            assert report["counts"]["reasons"]["invalid_geometry"] == 10
            assert report["counts"]["occurrences"]["reasons"]["invalid_geometry"] == count * 20
            for i, record in enumerate(report["records"]):
                assert record["product_id"] == str(10000 + i // count)
                assert record["item_id"] == "83" and record["source_id"] == "81"
                assert record["sub_id"] == str(100 + i % count)
                assert record["occurrences"] == 2
                assert record["max_deviation_metres"] == pytest.approx(0.01 if i % 2 else 0.002)
