"""Eager multi-origin rendering keeps the iterator's coverage and ownership."""

import pytest

import slopifc

np = pytest.importorskip("numpy")


def route(*, end_offset=None):
    parts = []
    for i in range(41):
        p = 1000 + 3 * i
        shape = 23 if end_offset is not None and i == 40 else 21
        parts.append(f"""
#{p}=IFCCARTESIANPOINT(({1000*i}.,0.,0.));
#{p+1}=IFCAXIS2PLACEMENT3D(#{p},#8,#9);
#{p+2}=IFCLOCALPLACEMENT($,#{p+1});
#{100+i}=IFCPIPESEGMENT('pipe{i}',$,$,$,$,#{p+2},#{shape},$,$);""")
    return f"""ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCDIRECTION((0.,0.,1.));
#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#6=IFCUNITASSIGNMENT((#5));#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);
#8=IFCDIRECTION((0.919909908,0.388931671,0.049979169));#9=IFCDIRECTION((0.389418342,-0.921060994,0.));
#10=IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,0.1875,0.0375);
#13=IFCCARTESIANPOINT(({end_offset or 0}.,0.,0.));#14=IFCAXIS2PLACEMENT3D(#13,$,$);
#15=IFCEXTRUDEDAREASOLID(#10,#2,#3,20.);#16=IFCEXTRUDEDAREASOLID(#10,#14,#3,20.);
#20=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#15));#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));
#22=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#15,#16));#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));
{''.join(parts)}
ENDSEC;END-ISO-10303-21;""".encode()


@pytest.mark.parametrize("copy,workers", [(True, 1), (False, 4)])
def test_route_after_close(copy, workers):
    options = slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=64)
    with slopifc.open_bytes(route()) as model:
        single = model.prepare_geometry(options)
        assert single.products.left_out == 24
        assert {r["detail"] for r in single.report["records"]} == {"render_precision"}
        result = model.prepare_geometry_frames(options, copy=copy, workers=workers)
        assert not model._iterators

    assert isinstance(result, slopifc.GeometryFrames)
    assert result.products == slopifc.ProductCounts(41, 41, 0)
    assert result.instance_count == 41
    assert not result.report["records"]
    assert len(result.frames) > 1
    axis = np.array([0.919909908, 0.388931671, 0.049979169])
    seen = set()
    i = 0
    for j, frame in enumerate(result.frames):
        np.testing.assert_array_equal(frame.world_from_model[:3, 3], frame.model_origin)
        for k, entity in enumerate(frame.instances.entity_indices):
            assert result.locate_instance(np.int64(i)) == (j, k)
            key = int(frame.entities.express_ids[entity])
            seen.add(key)
            world = result.instance_mesh(i).vertices
            local = result.instance_mesh(i, world_coordinates=False).vertices
            assert world.dtype == np.float64
            np.testing.assert_allclose(world, local + frame.model_origin, atol=1e-9, rtol=0)
            center = (world.min(axis=0) + world.max(axis=0)) / 2
            expected = 10 * axis + [(key - 100) * 1000, 0, 0]
            assert np.linalg.norm(center - expected) < 0.001
            i += 1
    assert seen == set(range(100, 141))
    for index in (-1, 41):
        with pytest.raises(IndexError):
            result.instance_mesh(index)
    with pytest.raises(TypeError):
        result.locate_instance(1.5)


@pytest.mark.parametrize("opener", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
def test_selection_and_byte_target(opener):
    with opener(route()) as model:
        options = slopifc.GeometryOptions(express_ids=[100, 102])
        limits = slopifc.GeometryBatchOptions(target_bytes=1)
        result = model.prepare_geometry_frames(options, batches=limits, copy=False, workers=1)
        empty = model.prepare_geometry_frames(slopifc.GeometryOptions(express_ids=[]))
    assert [f.entities.express_ids.tolist() for f in result.frames] == [[100], [102]]
    assert result.products == slopifc.ProductCounts(2, 2, 0)
    assert empty.frames == () and empty.instance_count == 0
    assert empty.products == slopifc.ProductCounts()
    with pytest.raises(IndexError):
        empty.locate_instance(0)


def test_trailing_rejection_and_strict_cleanup():
    with slopifc.open_bytes(route(end_offset=40000)) as model:
        limits = slopifc.GeometryBatchOptions(target_bytes=1)
        options = slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=8)
        result = model.prepare_geometry_frames(options, batches=limits)
        assert result.products == slopifc.ProductCounts(41, 40, 1)
        assert [int(r["product_id"]) for r in result.report["records"]
                if r["detail"] == "render_precision"] == [140]
        with pytest.raises(slopifc.GeometryError):
            model.prepare_geometry_frames(slopifc.GeometryOptions(diagnostics="strict"),
                                          batches=limits, copy=False)
        assert not model._iterators


def test_multiple_instances_per_product():
    data = route(end_offset=2)
    with slopifc.open_bytes(data) as model:
        result = model.prepare_geometry_frames(slopifc.GeometryOptions(express_ids=[140]))
    assert result.products.emitted == 1
    assert result.instance_count == 2
    assert result.locate_instance(1) == (0, 1)


def test_report_failure_releases_iterator(monkeypatch):
    def fail(iterator):
        raise MemoryError("report")

    monkeypatch.setattr(slopifc.GeometryIterator, "report", property(fail))
    with slopifc.open_bytes(route()) as model:
        with pytest.raises(MemoryError, match="report"):
            model.prepare_geometry_frames(copy=False)
        assert not model._iterators
