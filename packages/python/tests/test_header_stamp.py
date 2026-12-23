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
        model.bootstrap("Project", header_stamp=dict(STAMP, description=["ViewDefinition [ReferenceView_V1.2]"]))
        model.save(tmp_path / "bootstrap.ifc")
        assert b"ViewDefinition [ReferenceView_V1.2]" in (tmp_path / "bootstrap.ifc").read_bytes()
