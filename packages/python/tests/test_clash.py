"""Single-model clash checks through the Python wheel's native exports (#156)."""
import ctypes
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

import slopifc
from slopifc import clash, edit


# Three metre-wide cubes in a millimetre project. A and B overlap by 500 mm,
# B and C are 250 mm apart. Their world coordinates survive origin rebasing.
BOXES = b"""ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;
DATA;
#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#2=IFCUNITASSIGNMENT((#1));
#3=IFCPROJECT('0000000000000000000003',$,'Boxes',$,$,$,$,(#4),#2);
#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#5,$);
#5=IFCAXIS2PLACEMENT3D(#6,$,$);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCDIRECTION((0.,0.,1.));
#8=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1000.,1000.);
#9=IFCEXTRUDEDAREASOLID(#8,#5,#7,1000.);
#10=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#9));
#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));
#12=IFCCARTESIANPOINT((20000.,0.,0.));
#13=IFCAXIS2PLACEMENT3D(#12,$,$);
#14=IFCLOCALPLACEMENT($,#13);
#15=IFCCARTESIANPOINT((20500.,0.,0.));
#16=IFCAXIS2PLACEMENT3D(#15,$,$);
#17=IFCLOCALPLACEMENT($,#16);
#18=IFCCARTESIANPOINT((21750.,0.,0.));
#19=IFCAXIS2PLACEMENT3D(#18,$,$);
#20=IFCLOCALPLACEMENT($,#19);
#21=IFCWALL('0000000000000000000021',$,'A''s wall',$,$,#14,#11,$,$);
#22=IFCWALL('0000000000000000000022',$,'B',$,$,#17,#11,$,$);
#23=IFCWALL('0000000000000000000023',$,'C',$,$,#20,#11,$,$);
#24=IFCBUILDINGSTOREY('0000000000000000000024',$,'Ground',$,$,$,$,$,.ELEMENT.,0.);
#25=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000025',$,$,$,(#21,#22,#23),#24);
ENDSEC;END-ISO-10303-21;"""


PLACEMENT = (Path(__file__).resolve().parents[3] / "src/slopifc/testing/clash-placement.ifc.txt").read_bytes()


@pytest.mark.parametrize("selectors", [{}, {"representation_a": "Body", "representation_b": "body"},
                                       {"representation_a": "Body"}, {"representation_b": "Body"}])
def test_remote_product_preserves_overlap(selectors):
    options = slopifc.GeometryOptions(diagnostics="best_effort")
    with slopifc.open_bytes(PLACEMENT) as model:
        for side in ([37], [27, 37]):
            hit, = model.detect_clashes([18], side, geometry=options, **selectors)
            assert (hit.a.express_id, hit.b.express_id) == (18, 37)
            assert hit.depth == pytest.approx(0.0011, abs=1e-7)
        assert not model.detect_clashes([18], [27, 37], tolerance=0.0012, geometry=options, **selectors)


def test_remote_product_preserves_strict_render_guard_and_explicit_coverage():
    with slopifc.open_bytes(PLACEMENT) as model:
        strict = slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=4, express_ids=[18, 27, 37])
        with pytest.raises(slopifc.GeometryError) as failure:
            model.detect_clashes([18], [37], geometry=strict)
        assert failure.value.status == 9
        assert failure.value.report["records"][0]["detail"] == "render_precision"


@pytest.mark.parametrize("position,kind", [(b"20999.9", "hard"), (b"21000.1", "clearance")])
def test_remote_product_preserves_submillimetre_overlap_and_gap(position, kind):
    data = BOXES.replace(b"20500.", position).replace(b"21750.", b"20020001.")
    with slopifc.open_bytes(data) as model:
        hit, = model.detect_clashes([21], [22, 23], tolerance=1e-6, clearance=0.0002)
        assert hit.kind == kind and hit.distance == pytest.approx(0.0001, abs=1e-7)


def test_file_report_is_owned_and_in_world_metres(tmp_path):
    assert ctypes.sizeof(clash._Options) == 88 and clash._Options.set_a.offset == 56
    assert ctypes.sizeof(clash._Text) == 32 and clash._Text.ptr.offset == 16
    path = tmp_path / "boxes.ifc"
    path.write_bytes(BOXES)
    with slopifc.open(path) as model:
        assert isinstance(model, slopifc.IfcReader)
        report = model.detect_clashes(clearance=0.3, workers=1)
        assert not model.detect_clashes(tolerance=0.51)
        assert not model.detect_clashes([22], [23], clearance=0.24)
        assert model.detect_clashes(detect_hard=False, clearance=0.3).clashes == report[1:]
    assert isinstance(report, slopifc.ClashReport)
    assert not report.partial and report.work > 0 and report.peak_bytes > 0
    assert report.excluded_pairs == 0 and report.opening_fallbacks == 0
    assert json.loads(report.raw_json)["count"] == len(report) == 2
    hard, gap = report
    assert isinstance(hard, slopifc.Clash) and isinstance(hard.a, slopifc.ClashElement)
    assert hard.id and hard.kind == "hard" and not hard.containment
    assert hard.a.name == "A's wall" and hard.b.name == "B"
    assert hard.a.ifc_class == "IFCWALL" and hard.a.express_id == 21
    assert hard.a.global_id == "0000000000000000000021"
    assert hard.b.storey == "Ground" and hard.b.storey_global_id.endswith("24")
    assert hard.depth == hard.distance == pytest.approx(0.5) and hard.clearance is None
    assert hard.point == pytest.approx((20.25, 0, 0.5))
    assert hard.bounds_min[0] == pytest.approx(20) and hard.bounds_max[0] == pytest.approx(20.5)
    assert gap.kind == "clearance" and gap.clearance == gap.distance == pytest.approx(0.25)
    assert gap.depth is None and gap.witness_b[0] - gap.witness_a[0] == pytest.approx(0.25)
    with pytest.raises(RuntimeError, match="closed"):
        model.detect_clashes()


@pytest.mark.parametrize("opener", [slopifc.open_bytes, slopifc.open_for_edit_bytes])
def test_selections_and_geometry_coverage(opener):
    with opener(BOXES) as model, opener(BOXES) as other:
        a, b, c = model.by_type("IfcWall")
        assert len(model.detect_clashes([a])) == len(model.detect_clashes(set_b=[b.id])) == 1
        assert not model.detect_clashes([c]) and not model.detect_clashes([a], [a])
        assert not model.detect_clashes([]) and not model.detect_clashes(set_b=[])
        assert not model.detect_clashes([a], [c]) and not model.detect_clashes([a], [])
        assert len(model.detect_clashes([a, b, b], [b, c])) == 1
        opts = slopifc.GeometryOptions(diagnostics="best_effort")
        selected = model.detect_clashes((x for x in [a]), [slopifc.Ref(b.id)], geometry=opts)
        assert len(selected) == 1 and selected.geometry_report["counts"]["exported_products"] == 2
        assert not model.detect_clashes([a], [b], geometry=slopifc.GeometryOptions(express_ids=[a]))
        with pytest.raises(ValueError, match="another file"):
            model.detect_clashes([other.by_id(a.id)])
        with pytest.raises(ValueError, match="another file"):
            model.detect_clashes(geometry=slopifc.GeometryOptions(express_ids=[other.by_id(a.id)]))


def test_edit_snapshot_tracks_commits_and_undo_without_marking_saved():
    with slopifc.open_for_edit_bytes(BOXES) as model:
        model.set_attribute(21, "Name", "壁")
        revision = model.get_revision()
        report = model.detect_clashes(set_a=[model.by_id(21)], tolerance=0.005, clearance=None)
        assert model.get_state().dirty and model.get_revision() == revision
        model.remove_product(21)
        assert not model.detect_clashes()
        model.undo()
        assert len(model.detect_clashes([21], [22])) == 1
    assert report[0].a.name == "壁"
    with pytest.raises(slopifc.ClosedModelError):
        model.detect_clashes()


def test_large_ids_and_strict_geometry_failures():
    large = 2**53 + 3
    with slopifc.open_bytes(BOXES.replace(b"#21", f"#{large}".encode())) as model:
        report = model.detect_clashes([large], [22])
        assert report[0].b.express_id == large
        assert json.loads(report.raw_json)["findings"][0]["b"]["express_id"] == str(large)
    invalid = BOXES.replace(b"1000.,1000.", b"-1000.,1000.")
    with slopifc.open_bytes(invalid) as model:
        report = model.detect_clashes(geometry=slopifc.GeometryOptions(diagnostics="best_effort"))
        assert not report.partial and report.geometry_report["counts"]["skipped_products"] == 3
        with pytest.raises(slopifc.GeometryError) as error:
            model.detect_clashes(geometry=slopifc.GeometryOptions(diagnostics="strict"))
        assert error.value.status == 9 and error.value.report["failure"]


def test_created_model_and_relationship_exclusions():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("Example", spatial=dict(site="S", building="B", storey="Ground"))
        for y in (0, 0.1):
            model.execute_bim_command("create_straight_wall", dict(
                storey_id=seed.created_ids.bootstrap.storey, start=(0, y), end=(5, y),
                base_z=0, thickness=0.2, height=3, name=f"Wall {y}"))
        assert len(model.detect_clashes()) == 1
    connected = BOXES.replace(b"ENDSEC;END-ISO", b"""#26=IFCRELCONNECTSELEMENTS(
        '0000000000000000000026',$,$,$,$,#21,#22);ENDSEC;END-ISO""")
    with slopifc.open_bytes(connected) as model:
        assert len(model.detect_clashes()) == 1
        report = model.detect_clashes(ignore_connected=True)
        assert not report and report.excluded_pairs == 1


def test_limits_are_distinct_from_an_empty_complete_result():
    with slopifc.open_bytes(BOXES) as model:
        report = model.detect_clashes(max_clashes=0)
        assert not report and report.partial
        assert not model.detect_clashes(max_clashes=1).partial
        for name, kwargs in [
            ("FindingsLimit", dict(max_clashes=0, fail_when_limited=True)),
            ("WorkBudget", dict(work_budget=1)), ("MemoryLimit", dict(memory_limit_bytes=1)),
        ]:
            with pytest.raises(slopifc.GeometryError, match=name) as error:
                model.detect_clashes(**kwargs)
            assert error.value.status == 10
        assert len(model.detect_clashes()) == 1


@pytest.mark.parametrize("kwargs, error", [
    (dict(tolerance=-1), ValueError), (dict(tolerance=float("nan")), ValueError),
    (dict(clearance=float("inf")), ValueError), (dict(clearance=-1), ValueError),
    (dict(detect_hard=False), ValueError), (dict(detect_hard=False, clearance=0), ValueError),
    (dict(check_containment=1), TypeError), (dict(tolerance=True), TypeError),
    (dict(work_budget=-1), ValueError), (dict(max_clashes=2**32), ValueError),
    (dict(memory_limit_bytes=2**64), ValueError), (dict(max_clashes=True), TypeError),
    (dict(geometry={}), TypeError), (dict(workers=0), ValueError),
    (dict(set_a=[2**64]), ValueError), (dict(set_b=[True]), TypeError),
    (dict(cancellation=object()), TypeError),
])
def test_invalid_arguments(kwargs, error):
    with slopifc.open_bytes(BOXES) as model, pytest.raises(error):
        model.detect_clashes(**kwargs)


@pytest.mark.parametrize("phase", ["edit_save_buffered", "clash_detect_selected"])
def test_cancellation_and_release_during_a_borrow(monkeypatch, phase):
    token = slopifc.CancellationToken()
    function = "slopifc_native_" + phase
    native = getattr(slopifc._lib, function)

    def cancel_then_call(*args):
        with ThreadPoolExecutor(1) as pool:
            pool.submit(token.cancel).result()
            pool.submit(token.release).result()
        return native(*args)

    opener = slopifc.open_for_edit_bytes if phase == "edit_save_buffered" else slopifc.open_bytes
    with opener(BOXES) as model:
        assert len(model.detect_clashes(cancellation=token)) == 1
        monkeypatch.setattr(slopifc._lib, function, cancel_then_call)
        with pytest.raises(slopifc.IfcEditCancelledError):
            model.detect_clashes(cancellation=token)
        with pytest.raises(slopifc.IfcEditError, match="released"):
            model.detect_clashes(cancellation=token)


@pytest.mark.parametrize("phase, exception", [
    ("save", KeyboardInterrupt), ("view", RuntimeError), ("copy", MemoryError),
    ("delivery", RuntimeError), ("cancel", slopifc.IfcEditCancelledError),
    ("cancel_interrupt", KeyboardInterrupt),
])
def test_edit_snapshot_releases_native_outputs_on_failure(monkeypatch, phase, exception):
    token = slopifc.CancellationToken()
    native = slopifc._lib.slopifc_native_edit_save_buffered
    released = []

    def track(patch, name):
        release = getattr(slopifc._lib, name)

        def record(pointer):
            # Never pass a duplicate release through to native code.
            if name not in released:
                release(pointer)
            released.append(name)

        patch.setattr(slopifc._lib, name, record)

    def save(*args):
        if phase.startswith("cancel"):
            token.cancel()
        status = native(*args)
        if phase in ("save", "cancel_interrupt"):
            raise KeyboardInterrupt
        return status

    def fail(*args):
        raise exception

    result_release = "slopifc_native_edit_result_release"
    save_release = "slopifc_native_edit_release_save"
    error_release = "slopifc_native_edit_error_release"
    with slopifc.open_for_edit_bytes(BOXES) as model:
        model.set_attribute(21, "Name", "Edited")
        revision = model.get_revision()
        with monkeypatch.context() as patch:
            for name in (result_release, save_release, error_release):
                track(patch, name)
            patch.setattr(slopifc._lib, "slopifc_native_edit_save_buffered", save)
            if phase == "view":
                patch.setattr(slopifc._lib, "slopifc_native_edit_result_view", fail)
            elif phase == "copy":
                patch.setattr(ctypes, "string_at", fail)
            elif phase == "delivery":
                patch.setattr(edit, "BufferedSave", fail)
            # Retain the traceback so receipt finalization cannot mask a leak.
            with pytest.raises(exception) as caught:
                model.detect_clashes(cancellation=token)
            assert type(caught.value) is exception
            expected = [error_release] if phase.startswith("cancel") else [result_release, save_release]
            assert sorted(released) == sorted(expected)
        assert model._gate.leases == 0 and not token._borrows
        token.release()
        assert model.detect_clashes()[0].a.name == "Edited"
        assert model.get_state().dirty
        saved = model.save_buffered(expected_revision=revision)
        with saved.receipt:
            assert saved.content_revision == revision and b"'Edited'" in saved.bytes
            model.mark_saved(saved)
        assert not model.release_save(saved) and not model.get_state().dirty


def test_pre_cancelled_and_cleanup_after_report_interrupt(monkeypatch):
    token = slopifc.CancellationToken()
    token.cancel()
    with slopifc.create() as model, pytest.raises(slopifc.IfcEditCancelledError):
        model.detect_clashes(cancellation=token)
    token.release()

    closed = []
    close = slopifc._lib.slopifc_python_close_owned
    read = slopifc._lib.slopifc_native_clash_report_json

    def record(holder, kind, size):
        if holder._obj:
            closed.append(kind)
        close(holder, kind, size)

    def interrupt(*args):
        assert read(*args) == 0
        raise KeyboardInterrupt

    with slopifc.open_bytes(BOXES) as model:
        monkeypatch.setattr(slopifc._lib, "slopifc_python_close_owned", record)
        monkeypatch.setattr(slopifc._lib, "slopifc_native_clash_report_json", interrupt)
        with pytest.raises(KeyboardInterrupt):
            model.detect_clashes(geometry=slopifc.GeometryOptions(diagnostics="best_effort"))
        assert closed == [slopifc._OWNED_GEOMETRY_REPORT, clash._OWNED_CLASH_REPORT]


def test_file_close_during_detection_retains_geometry_source(monkeypatch):
    native = slopifc._lib.slopifc_native_clash_detect_selected
    with slopifc.open_bytes(BOXES) as model:
        def close_then_call(*args):
            model.close()
            return native(*args)

        monkeypatch.setattr(slopifc._lib, "slopifc_native_clash_detect_selected", close_then_call)
        assert model.detect_clashes()[0].a.name == "A's wall"
