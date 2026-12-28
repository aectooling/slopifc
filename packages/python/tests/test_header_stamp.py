import pytest
import slopifc


STAMP = dict(timestamp="2008-04-10T14:00:00", authors=["Anne Hartley"], originating_system="CAD")


def test_extended_header(tmp_path):
    path = tmp_path / "header.ifc"
    with slopifc.create("IFC2X3") as model:
        model.save(path)
        original = path.read_bytes()
        model.stamp_header(dict(STAMP, description=["ViewDefinition [CoordinationView]", "O'Brien"]))
        model.stamp_header(dict(STAMP, organizations=["Hartley Webb", "Partners"], preprocessor_version="1.0"))
        model.save(path)
        saved = path.read_bytes()
        assert b"FILE_DESCRIPTION(('ViewDefinition [CoordinationView]','O''Brien'),'2;1');" in saved
        assert b"('Anne Hartley'),('Hartley Webb','Partners'),'1.0','CAD'" in saved
        with pytest.raises(ValueError, match="descripton"):
            model.stamp_header(dict(STAMP, descripton=["bad"]))
        with pytest.raises(ValueError):
            model.stamp_header(dict(STAMP, organizations=[]))
        model.undo()
        model.undo()
        model.save(path)
        assert path.read_bytes() == original
        model.redo()
        model.redo()
        model.save(path)
        assert path.read_bytes() == saved
    with slopifc.open_for_edit(path) as model:
        model.stamp_header(dict(STAMP, preprocessor_version=""))
        model.save(path)
        assert path.read_bytes() == saved.replace(b"'1.0','CAD'", b"'','CAD'")


def test_bootstrap_header(tmp_path):
    with slopifc.create("IFC4") as model:
        model.bootstrap("Project", header_stamp=dict(STAMP, name="station.ifc",
                                                   description=["ViewDefinition [ReferenceView_V1.2]"]))
        model.save(tmp_path / "bootstrap.ifc")
        saved = (tmp_path / "bootstrap.ifc").read_bytes()
        assert b"ViewDefinition [ReferenceView_V1.2]" in saved
        assert b"FILE_NAME('station.ifc'," in saved


def test_explicit_file_name(tmp_path):
    path, other = tmp_path / "a.ifc", tmp_path / "b.ifc"
    with slopifc.create("IFC4", timestamp=STAMP["timestamp"]) as model:
        model.bootstrap("Station")
        model.save(path)
        model.save(other)
        original = path.read_bytes()
        assert b"FILE_NAME('model.ifc'," in original
        assert other.read_bytes() == original

        model.stamp_header(dict(STAMP, name="O'Brien-駅.ifc"))
        model.save(path)
        model.save(other)
        saved = path.read_bytes()
        assert other.read_bytes() == saved
        assert br"FILE_NAME('O''Brien-\X2\99C5\X0\.ifc'," in saved
        model.undo()
        model.save(path)
        assert path.read_bytes() == original
        model.redo()
        model.save(path)
        assert path.read_bytes() == saved

    with slopifc.open_for_edit(path) as model:
        model.stamp_header(dict(STAMP, organizations=["Office"]))
        revision = model.get_revision()
        with pytest.raises(TypeError, match="name"):
            model.stamp_header(dict(STAMP, name=123))
        with pytest.raises(slopifc.IfcEditError):
            model.stamp_header(dict(STAMP, name="駅" * 257))
        assert model.get_revision() == revision
        model.save(other)
        assert other.read_bytes() == saved.replace(b"(''),'','CAD'", b"('Office'),'','CAD'")


def test_file_name_round_trip(tmp_path):
    ifcopenshell = pytest.importorskip("ifcopenshell")
    path = tmp_path / "export.ifc"
    name = "O'Brien-駅.ifc"
    with slopifc.create("IFC4") as model:
        model.bootstrap("Station", header_stamp=dict(STAMP, name=name))
        model.save(path)
    assert ifcopenshell.open(str(path)).header.file_name.name == name
