"""Explicit product representations in snapshots, batches and clashes (#267)."""
import ctypes
from dataclasses import replace
from pathlib import Path

import pytest

import slopifc
from slopifc import geometry

FIXTURES = Path(__file__).resolve().parents[3] / "src/slopifc/testing"
CUPBOARD = (FIXTURES / "clearance.ifc.txt").read_bytes()
STAGES = (FIXTURES / "representation-contexts.ifc.txt").read_bytes()
QUALITY = (FIXTURES / "curve-quality.ifc.txt").read_bytes()
OPENINGS = (FIXTURES / "representation-openings.ifc.txt").read_bytes()
PROJECTIONS = (FIXTURES / "representation-projections.ifc.txt").read_bytes()
Options = slopifc.GeometryOptions


@pytest.mark.parametrize("opener", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
def test_cupboard_clearance_against_bin_with_filters_and_reports(opener):
    with opener(CUPBOARD) as model, opener(CUPBOARD) as foreign:
        cupboard, bin_ = model.by_id(18), model.by_id(27)
        assert not model.detect_clashes()
        opts = Options(express_ids=(x for x in [cupboard, bin_]), entity_types=["IfcFurniture"],
                       diagnostics="strict", include_normals=False, coordinate_to_origin=False)
        report = model.detect_clashes([cupboard, cupboard], [bin_], geometry=opts,
                                      representation_a="cLeArAnCe", workers=1)
        assert len(report) == 1
        assert report.geometry_report is report.geometry_report_a
        assert report.geometry_report_a["counts"]["exported_products"] == 1
        assert report.geometry_report_b["counts"]["exported_products"] == 1
        assert report.geometry_report_b is not report.geometry_report_a
        assert report[0].id == model.detect_clashes(representation_b="Clearance")[0].id
        assert not model.detect_clashes(representation_a="Clearance", set_a=[])
        assert not model.detect_clashes(representation_a="Clearance", set_b=[])
        assert not model.detect_clashes([bin_], representation_a="Clearance")
        assert not model.detect_clashes([cupboard], [cupboard], representation_a="Clearance",
                                        ignore_same_assembly=False, clearance=0.01)
        assert not model.detect_clashes(representation_a="Clearance", geometry=Options(express_ids=[bin_]))
        assert not model.detect_clashes(representation_a="Clearance", geometry=Options(entity_types=["IfcWall"]))
        with pytest.raises(ValueError, match="another file"):
            model.detect_clashes(representation_a="Clearance", geometry=Options(express_ids=[foreign.by_id(27)]))
        assert not model.detect_clashes()
    hit = report[0]
    assert (hit.a.express_id, hit.a.name, hit.b.express_id, hit.b.name) == (18, "Cupboard", 27, "Bin")
    assert hit.depth == pytest.approx(0.4)
    assert hit.point == pytest.approx((0, -1, 0.45))


@pytest.mark.parametrize("copy", [True, False])
@pytest.mark.parametrize("workers", [1, 2])
def test_single_stage_is_the_same_in_snapshots_and_batches(copy, workers):
    pytest.importorskip("numpy")
    with slopifc.open_bytes(STAGES) as model:
        for kw, x in [
            (dict(representation="Stage 14"), 6), (dict(context_id=23), 6),
            (dict(representation="Body", target_scale=0.05), 2),
            (dict(representation="Body", context_id=22, target_scale=0.01), 4),
            (dict(representation="Closed"), 0),
        ]:
            opts = Options(diagnostics="strict", **kw)
            snapshot = model.prepare_geometry(opts, copy=copy, workers=workers)
            with model.iter_geometry(opts, copy=copy, workers=workers) as iterator:
                batch, = iterator
                assert iterator.report["counts"]["attempted_products"] == 1
            for result in (snapshot, batch):
                assert result.entities.express_ids.tolist() == [51]
                assert len(result.instances) == 1
                assert result.instance_mesh(0).vertices[:, 0].min() == pytest.approx(x - 0.5)
        for kw in [dict(representation="Stage 1"), dict(target_scale=0.02), dict(context_id=2),
                   dict(representation="Stage 14", target_scale=1), dict(context_id=21, target_scale=0.01)]:
            opts = Options(diagnostics="strict", **kw)
            empty = model.prepare_geometry(opts)
            assert not len(empty.instances) and empty.report["counts"]["attempted_products"] == 0
            with model.iter_geometry(opts) as iterator:
                assert not list(iterator)
        assert len(model.prepare_geometry().instances) == 4
    assert batch.instance_mesh(0).vertices[:, 0].min() == pytest.approx(-0.5)


def test_distinct_stage_and_scale_selectors_inherit_common_constraints():
    with slopifc.open_bytes(STAGES) as model:
        assert len(model.detect_clashes(representation_a="Stage 14", target_scale_b=1)) == 1
        assert len(model.detect_clashes(context_id_a=23, context_id_b=20)) == 1
        assert not model.detect_clashes(representation_a="Stage 14", target_scale_b=0.05)
        assert not model.detect_clashes(geometry=Options(representation="Body", target_scale=1),
                                        representation_a="Stage 14")
        assert not model.detect_clashes(representation_a="Closed", target_scale_b=1,
                                        ignore_same_assembly=False)
        assert not model.detect_clashes(representation_a="Body", target_scale_a=0.01,
                                        representation_b="Body", target_scale_b=0.05)
        assert not model.detect_clashes(representation_a="Missing", context_id_b=20)


def test_clearance_against_clearance_and_relationship_exclusions():
    source = CUPBOARD.replace(b"ENDSEC;\nEND-ISO", b"""#30=IFCFURNITURE('twin',$,'Twin',$,$,#7,#17,$,.SHELF.);
#31=IFCRELCONNECTSELEMENTS('edge',$,$,$,$,#18,#27);
#32=IFCRELAGGREGATES('assembly',$,$,$,#18,(#30));
ENDSEC;
END-ISO""")
    with slopifc.open_bytes(source) as model:
        both = dict(representation_a="Clearance", representation_b="CLEARANCE",
                    geometry=Options(diagnostics="best_effort"))
        arms = model.detect_clashes([18, 30], [18, 30], ignore_same_assembly=False, **both)
        assert len(arms) == 1 and arms.geometry_report_a is arms.geometry_report_b
        assert arms.geometry_report["counts"]["attempted_products"] == 2
        shared = model.detect_clashes(**both)
        assert not shared and shared.excluded_pairs == 1
        # Overlapping sets generate both orientations with two preparations.
        # Exclusions count candidates, while findings collapse to one pair.
        twins = [18, 30]
        separate = model.detect_clashes(twins, twins, representation_a="Body")
        assert not separate and separate.excluded_pairs == 2
        visible = model.detect_clashes(twins, twins, representation_a="Body", ignore_same_assembly=False)
        assert len(visible) == 1 and visible.excluded_pairs == 0
        assert len(model.detect_clashes([18], [27], representation_a="Clearance")) == 1
        hidden = model.detect_clashes([18], [27], representation_a="Clearance", ignore_connected=True)
        assert not hidden and hidden.excluded_pairs == 1
        # Common Clearance applies on both sides until an individual field is overridden.
        opts = Options(representation="Clearance")
        assert not model.detect_clashes([18], [27], geometry=opts)
        assert len(model.detect_clashes([18], [27], geometry=opts, representation_b="Body")) == 1


def test_millimetres_gap_budget_and_cancellation():
    source = CUPBOARD.replace(b".LENGTHUNIT.,$,.METRE.", b".LENGTHUNIT.,.MILLI.,.METRE.").replace(
        b"(0.,-1.,0.)", b"(0.,-1.55,0.)")
    with slopifc.open_bytes(source) as model:
        kw = dict(representation_a="Clearance", clearance=0.0002, detect_hard=False)
        result = model.detect_clashes(**kw)
        assert len(result) == 1 and result[0].clearance == pytest.approx(0.0001)
        for extra, reason in [(dict(work_budget=1), "WorkBudget"), (dict(memory_limit_bytes=1), "MemoryLimit")]:
            with pytest.raises(slopifc.GeometryError, match=reason):
                model.detect_clashes(**kw, **extra)
        token = slopifc.CancellationToken()
        token.cancel()
        try:
            with pytest.raises(slopifc.IfcEditCancelledError):
                model.detect_clashes(cancellation=token, **kw)
        finally:
            token.release()


def test_edit_snapshot_does_not_modify_revision_or_reuse_previous_result():
    with slopifc.open_for_edit_bytes(CUPBOARD) as model:
        model.set_attribute(27, "Name", "箱")
        revision = model.get_revision()
        report = model.detect_clashes(representation_a="Clearance")
        assert model.get_state().dirty and model.get_revision() == revision
        with model.transaction() as tx:
            tx.stage_attributes([(16, 1, "Open")])
        assert not model.detect_clashes(representation_a="Clearance")
        assert len(model.detect_clashes(representation_a="Open")) == 1
        model.undo()
        assert len(model.detect_clashes(representation_a="Clearance")) == 1
    assert report[0].b.name == "箱"


def test_strict_failures_on_either_side_and_no_fallback():
    bad = CUPBOARD.replace(b"#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.)",
                           b"#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,-1.,1.)")
    with slopifc.open_bytes(bad) as model:
        opts = Options(diagnostics="best_effort", diagnostic_capacity=8)
        report = model.detect_clashes(geometry=opts, representation_b="Clearance")
        assert not report
        assert report.geometry_report_a["counts"]["exported_products"] == 2
        assert report.geometry_report_b["counts"]["skipped_products"] == 1
        for side in ("a", "b"):
            with pytest.raises(slopifc.GeometryError) as caught:
                model.detect_clashes(geometry=replace(opts, diagnostics="strict"),
                                     **{"representation_" + side: "Clearance"})
            assert caught.value.status == 9 and caught.value.report["failure"]
        assert not model.detect_clashes(geometry=replace(opts, diagnostics="strict"), representation_a="Missing")


def test_curve_quality_limits_apply_to_each_selected_pass():
    with slopifc.open_bytes(QUALITY.replace(b"'Body'", b"'Clearance'")) as model:
        opts = Options(diagnostics="best_effort", curve_quality=slopifc.CurveQuality(0.001, max_segments=3))
        report = model.detect_clashes(geometry=opts, representation_b="Clearance")
        assert report.geometry_report_b["counts"]["reasons"]["resource_limit"] == 1
        with pytest.raises(slopifc.GeometryError):
            model.detect_clashes(geometry=replace(opts, diagnostics="strict"), representation_b="Clearance")


@pytest.mark.parametrize("key,value,error", [
    ("representation", "", ValueError), ("representation", " \t", ValueError),
    ("representation", "X\0Y", ValueError), ("representation", b"Body", TypeError),
    ("context_id", True, TypeError), ("context_id", -1, ValueError), ("context_id", 0, ValueError),
    ("context_id", 2**64, ValueError), ("target_scale", False, TypeError), ("target_scale", "1", TypeError),
    ("target_scale", 0, ValueError), ("target_scale", -1, ValueError),
    ("target_scale", float("nan"), ValueError), ("target_scale", float("inf"), ValueError),
])
def test_invalid_selectors_fail_before_preparation(key, value, error):
    with slopifc.open_bytes(CUPBOARD) as model:
        with pytest.raises(error):
            model.detect_clashes(**{key + "_b": value})
        with pytest.raises(error):
            model.detect_clashes(geometry=Options(**{key: value}))
        pytest.importorskip("numpy")
        with pytest.raises(error):
            model.prepare_geometry(Options(**{key: value}))


def test_selected_native_outputs_survive_close_and_release_on_interrupt(monkeypatch):
    assert ctypes.sizeof(geometry._Options) == 64 and ctypes.sizeof(geometry._OptionsV2) == 104
    assert geometry._OptionsV2.identifier.offset == 72
    native = slopifc._lib.slopifc_native_clash_detect_selected
    release = slopifc._lib.slopifc_python_close_owned
    outputs = set()
    closed = []

    def track(holder, kind, size):
        if holder._obj and ctypes.addressof(holder._obj) in outputs:
            closed.append(kind)
        return release(holder, kind, size)

    with slopifc.open_bytes(CUPBOARD) as model:
        def interrupt(*args):
            model.close()
            assert native(*args) == 0
            outputs.update(ctypes.addressof(arg._obj) for arg in args[5:8])
            raise KeyboardInterrupt

        monkeypatch.setattr(slopifc._lib, "slopifc_native_clash_detect_selected", interrupt)
        monkeypatch.setattr(slopifc._lib, "slopifc_python_close_owned", track)
        with pytest.raises(KeyboardInterrupt):
            model.detect_clashes(geometry=Options(diagnostics="strict"), representation_a="Clearance")
        assert sorted(closed) == [slopifc._OWNED_GEOMETRY_REPORT, slopifc._OWNED_GEOMETRY_REPORT,
                                  slopifc.clash._OWNED_CLASH_REPORT]


def test_host_openings_apply_only_to_body_and_preserve_unit_scale():
    pytest.importorskip("numpy")
    source = (FIXTURES.parents[2] / "testdata/wall_with_opening.ifc").read_bytes()
    source = source.replace(b"#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));", b"""
#14=IFCSHAPEREPRESENTATION($,'Clearance','SweptSolid',(#11));
#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12,#14));""")
    with slopifc.open_bytes(source) as model:
        body = Options(representation="Body")
        cut = model.prepare_geometry(body).bodies().volume[0]
        uncut = model.prepare_geometry(replace(body, subtract_openings=False)).bodies().volume[0]
        area = model.prepare_geometry(replace(body, representation="Clearance")).bodies().volume[0]
        assert cut == pytest.approx(2.0)
        assert uncut == pytest.approx(2.4)
        assert area == pytest.approx(uncut)


def test_explicit_body_does_not_use_physical_fallback_even_when_body_is_absent():
    pytest.importorskip("numpy")
    source = CUPBOARD.replace(b"#25=IFCSHAPEREPRESENTATION(#2,'Body'", b"#25=IFCSHAPEREPRESENTATION(#2,'Body-FallBack'")
    with slopifc.open_bytes(source) as model:
        assert len(model.detect_clashes(representation_a="Clearance")) == 1
        assert not model.detect_clashes(representation_a="Clearance", representation_b="Body")
        assert model.prepare_geometry(Options(representation="Body")).entities.express_ids.tolist() == [18]
        assert model.prepare_geometry().entities.express_ids.tolist() == [18, 27]


def _assert_feature_geometry(source, a, b, selector, volume, depths):
    pytest.importorskip("numpy")
    with slopifc.open_bytes(source) as model:
        opts = Options(diagnostics="strict", express_ids=[a], **selector)
        snapshot = model.prepare_geometry(opts)
        assert sum(snapshot.bodies().volume) == pytest.approx(volume)
        plain = model.prepare_geometry(Options(express_ids=[a], **selector))
        assert sum(plain.bodies().volume) == pytest.approx(volume)
        with model.iter_geometry(opts) as iterator:
            assert sum(sum(batch.bodies().volume) for batch in iterator) == pytest.approx(volume)
        report = model.detect_clashes([a], [b], geometry=Options(diagnostics="strict"),
                                      **{key + "_a": value for key, value in selector.items()})
        assert [hit.depth for hit in report] == pytest.approx(depths)
        assert report.opening_fallbacks == 0


@pytest.mark.parametrize("selector", [
    dict(representation="Body", context_id=72), dict(representation="Body", target_scale=0.05),
    dict(context_id=72), dict(target_scale=0.05),
])
def test_opening_uses_only_selected_body_in_preflight_and_subtraction(selector):
    # The 1:1 cut would hide the 100 mm interference at 1:20.
    for roots in (b"(#76)", b"(#42,#76)"):
        _assert_feature_geometry(OPENINGS.replace(b"(#42,#76)", roots), 20, 87, selector, 2.2, [0.1])
    missing = OPENINGS.replace(b"(#42,#76)", b"(#42)")
    _assert_feature_geometry(missing, 20, 87, selector, 2.4, [0.1])
    invalid = OPENINGS.replace(b"IFCEXTRUDEDAREASOLID(#40,$", b"IFCEXTRUDEDAREASOLID(#40,#999")
    _assert_feature_geometry(invalid, 20, 87, selector, 2.2, [0.1])


def test_invalid_selected_opening_fails_strict_preflight():
    pytest.importorskip("numpy")
    source = OPENINGS.replace(b"IFCEXTRUDEDAREASOLID(#40,$", b"IFCEXTRUDEDAREASOLID(#40,#999")
    with slopifc.open_bytes(source) as model:
        opts = Options(express_ids=[20], representation="Body", target_scale=1, diagnostics="strict")
        with pytest.raises(slopifc.GeometryError) as caught:
            model.prepare_geometry(opts)
        assert caught.value.status == 9


@pytest.mark.parametrize("selector", [
    dict(representation="Body", context_id=11), dict(representation="Body", target_scale=0.05),
    dict(context_id=11), dict(target_scale=0.05),
])
def test_projection_adds_only_matching_bodies_to_host(selector):
    # The 1:1 addition on the opposite side would cause a false 500 mm clash.
    for roots in (b"(#1027)", b"(#1023,#1027,#1033)"):
        source = PROJECTIONS.replace(b"(#1023,#1027,#1033)", roots)
        _assert_feature_geometry(source, 100, 102, selector, 1.75, [])
    missing = PROJECTIONS.replace(b"(#1023,#1027,#1033)", b"(#1023,#1033)")
    _assert_feature_geometry(missing, 100, 102, selector, 1.0, [])


def test_linked_projection_preserves_independent_roots_without_duplicating_body():
    detached = PROJECTIONS.replace(b"#30=IFCRELPROJECTSELEMENT('proj',$,$,$,#100,#101);", b"")
    for source in (detached, PROJECTIONS):
        _assert_feature_geometry(source, 101, 102, dict(representation="Clearance"), 1.0, [1.0])
    # The context contains Body and Clearance on the projection. Only its
    # Clearance remains standalone because the host incorporates the Body.
    _assert_feature_geometry(PROJECTIONS, 101, 102, dict(context_id=11), 1.0, [1.0])
    # When the host lacks a matching Body, the feature keeps its own Body.
    no_host_body = PROJECTIONS.replace(b"(#1003,#1009)", b"(#1003)")
    _assert_feature_geometry(no_host_body, 101, 102, dict(context_id=11, representation="Body"), 1.0, [])
