"""Rules that every read follows, for parsed and for edited models."""
import os
import re
import subprocess
import sys
import threading
from pathlib import Path

import pytest

import slopifc

ROOT = Path(__file__).resolve().parents[3]
WALL = ROOT / "testdata/wall_with_opening.ifc"
GUID = "0123456789ABCDEFGHIJKL"
SOURCE = b"""ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCWALL('0123456789ABCDEFGHIJKL',$,'W\xe4nd','plain',$,$,$,$,.STANDARD.);
#2=IFCCARTESIANPOINT((0.,0.,0.));
#3=IFCVERTEXPOINT(#2);
#4=IFCEDGECURVE(#3,#3,#5,.F.);
#5=IFCBSPLINECURVEWITHKNOTS(2,(#2,#2,#2),.UNSPECIFIED.,.U.,.T.,(3,3),(0.,1.),.UNSPECIFIED.);
#6=IFCPROPERTYSINGLEVALUE('Yes',$,IFCBOOLEAN(.T.),$);
#7=IFCPROPERTYSINGLEVALUE('Maybe',$,IFCLOGICAL(.U.),$);
#8=IFCPROPERTYSINGLEVALUE('Text',$,IFCLABEL('\xfc'),$);
#9=IFCPROPERTYSET('0123456789ABCDEFGHIJKM',$,'Set',$,(#6,#7,#8));
#10=IFCRELDEFINESBYPROPERTIES('0123456789ABCDEFGHIJKN',$,$,$,(#1),#9);
ENDSEC;END-ISO-10303-21;"""
OPEN = {"parsed": slopifc.open_bytes, "edited": slopifc.open_for_edit_bytes}


@pytest.fixture(params=OPEN)
def opened(request):
    return OPEN[request.param]


@pytest.fixture
def model(opened):
    with opened(SOURCE) as model:
        yield model


# ---------------------------------------------------------------- closed files

FILE_READS = {
    "schema": lambda m: m.schema,
    "schema_name": lambda m: m.schema_name,
    "len": len,
    "iterate": lambda m: list(m),
    "contains": lambda m: 1 in m,
    "contains other": lambda m: "x" in m,
    "by_id": lambda m: m.by_id(1),
    "by_guid": lambda m: m.by_guid(GUID),
    "by_guid other": lambda m: m.by_guid("\ud800"),
    "by_type": lambda m: m.by_type("IfcWall"),
    "fast_by_type_ids": lambda m: m.fast_by_type_ids("IfcDoor"),
    "table": lambda m: m.table([1], ["Name"]),
    "psets": lambda m: m.psets(),
    "query_semantics": lambda m: m.query_semantics([1]),
    "query_analytic": lambda m: m.query_analytic([1]),
    "get_georeferencing": lambda m: m.get_georeferencing(),
    "validate": lambda m: m.validate(),
}
ENTITY_READS = {
    "type": lambda e: e.type,
    "is_a": lambda e: e.is_a(),
    "is_a type": lambda e: e.is_a("IfcWall"),
    "Name": lambda e: e.Name,
    "Missing": lambda e: e.Missing,
    "hasattr": lambda e: hasattr(e, "Missing"),
    "index": lambda e: e[0],
    "index beyond": lambda e: e[99],
    "get_info": lambda e: e.get_info(),
    "info": lambda e: e.info(),
}


def test_every_read_of_a_closed_file_raises(opened):
    model = opened(SOURCE)
    wall = model.by_id(1)
    wall.get_info(), model.schema, model.query_semantics([1])  # nothing is served from a cache
    model.close()
    model.close()
    for reads, target in ((FILE_READS, model), (ENTITY_READS, wall)):
        for name, read in reads.items():
            with pytest.raises(RuntimeError, match="file is closed"):
                pytest.fail(f"{name} returned {read(target)!r}")
    assert "closed" in repr(model) and "closed" in repr(wall)


def test_geometry_of_a_closed_file_raises(opened):
    pytest.importorskip("numpy")
    model = opened(WALL.read_bytes())
    model.close()
    for read in (model.prepare_geometry, model.iter_geometry):
        with pytest.raises(RuntimeError, match="file is closed"):
            read()


@pytest.mark.parametrize("last", [False, True])
def test_closing_during_iteration_raises(opened, last):
    model = opened(SOURCE)
    entities = iter(model)
    for _ in range(len(model) if last else 1):
        next(entities)
    model.close()
    with pytest.raises(RuntimeError, match="file is closed"):
        next(entities)


def test_closing_while_threads_read(opened):
    source = WALL.read_bytes()
    with opened(source) as model:
        wall = model.by_type("IfcWall")[0]
        reads = {
            "Name": lambda m, e: e.Name, "info": lambda m, e: [getattr(v, "id", v) for v in e.get_info().values()],
            "placement": lambda m, e: e.ObjectPlacement.id,
            "points": lambda m, e: [p[0] for p in m.by_type("IfcCartesianPoint")], "ids": lambda m, e: [x.id for x in m],
            "table": lambda m, e: m.table("IfcRoot", ["Name", "type"]), "semantics": lambda m, e: m.query_semantics([e]),
            "validate": lambda m, e: m.validate(),
        }
        expected = {name: repr(read(model, wall)) for name, read in reads.items()}
        wall_id = wall.id
    problems = []

    def run(name, model, entity, started):
        started.wait()
        try:
            while True:
                value = repr(reads[name](model, entity))
                if value != expected[name]:
                    problems.append((name, value))
        except RuntimeError as error:
            if "file is closed" not in str(error):
                problems.append((name, error))
        except BaseException as error:
            problems.append((name, error))

    for attempt in range(12):
        model = opened(source)
        started = threading.Barrier(len(reads) + 1)
        threads = [threading.Thread(target=run, args=(name, model, model.by_id(wall_id), started)) for name in reads]
        for thread in threads:
            thread.start()
        started.wait()
        threading.Event().wait(0.002 * attempt)
        model.close()
        for thread in threads:
            thread.join(30)
            assert not thread.is_alive()
    assert problems == []


def test_the_native_file_is_freed_with_its_last_user(monkeypatch):
    freed = []
    release = slopifc._FileOwner.__del__
    monkeypatch.setattr(slopifc._FileOwner, "__del__", lambda owner: (release(owner), freed.append(bool(owner))))

    model = slopifc.open(WALL)
    entity = model.by_id(20)
    model.query_semantics([20])
    entities = iter(model)
    next(entities)
    assert freed == []
    model.close()  # entities, iterators and the semantic context do not retain it
    assert freed == [False]

    model = slopifc.open(WALL)
    del model
    assert freed == [False] * 2
    with pytest.raises(OSError):
        slopifc.open_bytes(b"not IFC")
    del freed[:]

    pytest.importorskip("numpy")
    model = slopifc.open(WALL)
    batches = model.iter_geometry()
    model.close()
    assert freed == [] and len(list(batches)) > 0
    batches.close()
    assert freed == [False]
    assert entity.id == 20


def test_an_open_geometry_iterator_is_silent_at_interpreter_exit():
    pytest.importorskip("numpy")
    code = "import slopifc, sys; model = slopifc.open(sys.argv[1]); batches = model.iter_geometry(); next(batches); slopifc.kept = batches"
    source = str(Path(slopifc.__file__).resolve().parents[1])
    done = subprocess.run([sys.executable, "-c", code, str(WALL)], capture_output=True, text=True,
                          env={**os.environ, "PYTHONPATH": source})
    assert (done.returncode, done.stderr) == (0, "")


# ---------------------------------------------------------------- entities and IDs

def test_entities_compare_by_file_and_id(opened):
    with opened(SOURCE) as model, opened(SOURCE) as other:
        wall = model.by_id(1)
        assert wall == model.by_type("IfcWall")[0] == model.by_guid(GUID)
        assert wall != model.by_id(2) and wall != other.by_id(1) and wall != 1
        assert len({wall, model.by_id(1), other.by_id(1)}) == 2
        assert model.by_id(3).VertexGeometry in [model.by_id(2)]
        assert wall in model and wall not in other


def test_entities_can_be_copied(model):
    import copy
    wall = model.by_id(1)
    assert copy.copy(wall) == wall


def test_every_call_takes_the_same_ids(model, opened):
    np = pytest.importorskip("numpy")
    wall = model.by_id(1)
    calls = {
        "by_id": lambda value: model.by_id(value),
        "table": lambda value: model.table([value], ["Name"]),
        "psets": lambda value: model.psets([value]),
        "query_semantics": lambda value: model.query_semantics([value]),
        "query_analytic": lambda value: model.query_analytic([value]),
        "prepare_geometry": lambda value: model.prepare_geometry(slopifc.GeometryOptions(express_ids=[value])),
    }
    if isinstance(model, slopifc.EditableFile):
        calls.update({
            "project_metadata": lambda value: model.project_metadata([value]),
            "get_owner_history": lambda value: model.get_owner_history(value),
            "inspect_edits": lambda value: model.inspect_edits([value]),
            "remove_product": lambda value: model.remove_product(value, dry_run=True),
        })
    with opened(SOURCE) as other:
        for name, call in calls.items():
            for value in (wall, 1, "1", np.uint64(1)):
                call(value)
            for bad, error in ((-1, ValueError), (2**64, ValueError), ("one", ValueError), ("", ValueError),
                               (1.0, TypeError), (True, TypeError), (None, TypeError)):
                message = f"not an entity or unsigned 64-bit Express ID: {bad!r}"
                with pytest.raises(error, match=f"^{re.escape(message)}$"):
                    pytest.fail(f"{name} accepted {bad!r}: {call(bad)!r}")
            with pytest.raises(ValueError, match="^#1 is an entity of another file$"):
                pytest.fail(f"{name} accepted an entity of another file: {call(other.by_id(1))!r}")


def test_edits_refuse_entities_of_another_file():
    with slopifc.open_for_edit_bytes(SOURCE) as model, slopifc.open_bytes(SOURCE) as other:
        for edit in ((3, 0, other.by_id(2)), (9, 4, [other.by_id(6)]), (other.by_id(3), 0, None)):
            with pytest.raises(ValueError, match="is an entity of another file"):
                model.commit([edit])
        with pytest.raises(ValueError, match="is an entity of another file"), model.transaction() as edit:
            edit.create_typed("IfcVertexPoint", [other.by_id(2)])
        model.commit([(model.by_id(3), 0, model.by_id(2))])
        assert model.by_id(3).VertexGeometry == model.by_id(2)


@pytest.mark.parametrize("include_subtypes", [True, False])
def test_unknown_type_names_raise(model, include_subtypes):
    for name in ("IfcNope", "IfcLabel", ""):
        with pytest.raises(ValueError, match="unknown IFC entity type"):
            model.by_type(name, include_subtypes)
    # An entity of IFC4X3, and one of IFC2X3, that IFC4 does not have.
    for name in ("IfcAlignment", "IfcElectricalElement", "ifcdoor"):
        assert model.by_type(name, include_subtypes) == []
    for read in (lambda: model.table("IfcNope", ["Name"]), lambda: model.psets("IfcNope")):
        with pytest.raises(ValueError, match="unknown IFC entity type 'IfcNope'"):
            read()
    assert model.by_id(1).is_a("IfcNope") is False


def test_exact_names_of_a_schema_without_tables_are_not_known():
    with slopifc.open_bytes(SOURCE.replace(b"IFC4", b"IFC4X2")) as model:
        assert model.by_type("IfcNope", include_subtypes=False) == []
        wall = model.by_type("IfcWall", include_subtypes=False)[0]
        assert wall.GlobalId == GUID and wall.Name == "W\udce4nd" and wall.get_info()["Name"] == wall.Name


# ---------------------------------------------------------------- values

def test_text_that_is_not_utf8_reads_and_stays(model):
    wall = model.by_id(1)
    assert wall.Name == wall[2] == wall.get_info()["Name"] == model.table([1], ["Name"])["Name"][0] == "W\udce4nd"
    assert wall.Name.encode("utf-8", "surrogateescape").decode("cp1252") == "W\xe4nd"
    assert model.by_id(8).NominalValue.values == ("\udcfc",)
    assert model.psets([1])[1]["Set"]["Text"] == "\udcfc"
    model.query_semantics([1]), model.validate()


def test_writing_text_that_is_not_utf8():
    with slopifc.open_for_edit_bytes(SOURCE) as model:
        name = model.by_id(1).Name
        for write in (lambda: model.commit([(1, 2, name)]), lambda: model.set_attribute(1, "Name", name),
                      lambda: model.set_property(1, "Set", "Text", name), lambda: model.set_property(1, name, "Text", "x")):
            with pytest.raises(ValueError, match="cannot be written as UTF-8.*surrogateescape"):
                write()
        assert model.get_revision() == 0
        # An edit of another attribute keeps the bytes of this one.
        model.set_attribute(1, "Description", "edited")
        assert b"'W\xe4nd','edited'" in model.save_buffered().bytes
        model.set_attribute(1, "Name", name.encode("utf-8", "surrogateescape").decode("cp1252"))
        assert model.by_id(1).Name == "W\xe4nd"


def test_by_guid_takes_any_text(opened):
    with opened(SOURCE.replace(GUID.encode(), b"0123456789ABCDEFGHIJ\xe9L")) as model:
        assert model.by_guid("\xe9") is None and model.by_guid("\ud800") is None and model.by_guid("") is None
        guid = model.by_id(1).GlobalId
        assert model.by_guid(guid) == model.by_id(1)
        with pytest.raises(ValueError, match="NUL"):
            model.by_guid("\0")


def test_long_text_and_text_with_nul(opened):
    for text, raw in (("x" * 5000, b"x" * 5000), ("a\0b", rb"a\X\00b"), ("", b""), ("it's", b"it''s")):
        with opened(SOURCE.replace(b"W\xe4nd", raw)) as model:
            wall = model.by_id(1)
            assert wall.Name == wall[2] == wall.get_info()["Name"] == text
            with pytest.raises(AttributeError):
                getattr(wall, "Name\0")
            with pytest.raises(AttributeError):
                getattr(wall, "N\xe4me")


def test_booleans_are_the_same_everywhere(model):
    edge, curve = model.by_id(4), model.by_id(5)
    for value, expected in (
        (edge.SameSense, False), (edge[3], False), (edge.get_info()["SameSense"], False),
        (curve.ClosedCurve, "UNKNOWN"), (curve.SelfIntersect, True), (curve.get_info()["ClosedCurve"], "UNKNOWN"),
        (model.table([4], ["SameSense"])["SameSense"][0], False),
        (model.table([5], ["ClosedCurve"])["ClosedCurve"][0], "UNKNOWN"),
        (model.by_id(6).NominalValue, slopifc.TypedValue("IFCBOOLEAN", (True,))),
        (model.table([6], ["NominalValue"])["NominalValue"][0], slopifc.TypedValue("IFCBOOLEAN", (True,))),
        (model.table([7], ["NominalValue"])["NominalValue"][0], slopifc.TypedValue("IFCLOGICAL", ("UNKNOWN",))),
        (model.psets([1])[1]["Set"]["Yes"], True), (model.psets([1])[1]["Set"]["Maybe"], "UNKNOWN"),
        (model.by_id(1).PredefinedType, "STANDARD"),
    ):
        assert type(value) is type(expected) and value == expected


def test_no_enumeration_has_the_name_of_a_boolean():
    """Reads turn T, F and U into booleans without knowing the attribute's type."""
    schemas = sorted((ROOT / "codegen" / "schemas").glob("*.exp"))
    assert len(schemas) >= 3
    for schema in schemas:
        text = schema.read_text(encoding="utf-8", errors="replace")
        lists = re.findall(r"ENUMERATION\s+OF\s*\(([^)]*)\)", text)
        items = {item.strip().upper() for body in lists for item in body.split(",")}
        assert len(items) > 500 and not items & {"T", "F", "U"}, schema.name


def test_get_info_of_an_edited_entity_reads_the_record_once(monkeypatch):
    with slopifc.open_for_edit_bytes(SOURCE) as model:
        curve = model.by_id(5)
        expected = {name: curve[index] for index, name in enumerate(list(curve.get_info())[2:])}
        calls = []
        call = model._call
        monkeypatch.setattr(model, "_call", lambda name, *args: calls.append(name) or call(name, *args))
        info = curve.get_info(include_identifier=False)
        assert info == expected
        assert calls.count("slopifc_native_edit_read_value") == 1


@pytest.mark.skipif(os.name != "nt", reason="only Windows limits the length of a path")
def test_open_takes_long_windows_paths(tmp_path):
    folder = tmp_path
    while len(str(folder)) < 300:
        folder = folder / ("d" * 40)
    long = "\\\\?\\" + str(folder)
    os.makedirs(long)
    with open(long + "\\wall.ifc", "wb") as stream:
        stream.write(SOURCE)
    for path in (folder / "wall.ifc", str(folder / "wall.ifc"), os.fsencode(folder / "wall.ifc"), long + "\\wall.ifc"):
        with slopifc.open(path) as model:
            assert len(model) == 10
    with pytest.raises(FileNotFoundError):
        slopifc.open(folder / "none.ifc")
