"""Verify Windows save destinations using only files in a temporary directory."""

import sys

import pytest

import slopifc


pytestmark = pytest.mark.skipif(sys.platform != "win32", reason="Windows save paths")


def test_save_rejects_directory_and_keeps_edits(tmp_path):
    with slopifc.create("IFC4") as model:
        model.bootstrap("Project")
        with pytest.raises(slopifc.IfcEditError) as exc:
            model.save(tmp_path)
        assert exc.value.code == "replacement_failed"
        assert "is a folder" in str(exc.value)
        assert model.get_state().dirty
        assert not list(tmp_path.iterdir())


@pytest.mark.parametrize("sibling_exists", [False, True])
def test_save_refuses_ambiguous_relative_link_through_junction(tmp_path, sibling_exists):
    import _winapi

    child = tmp_path / "real" / "child"
    child.mkdir(parents=True)
    via = tmp_path / "via"
    _winapi.CreateJunction(str(child), str(via))
    link = child / "save.ifc"
    try:
        link.symlink_to(r"..\outer.ifc")
    except OSError as exc:
        if exc.winerror == 1314:
            pytest.skip("Creating symbolic links requires Windows Developer Mode or privilege")
        raise

    # Windows follows ".." from the caller's path through the junction.
    # The physical parent of the link would lead to a different file.
    sibling = child.parent / "outer.ifc"
    if sibling_exists:
        sibling.write_bytes(b"unrelated")
    (child / "alias.ifc").symlink_to("save.ifc")
    requested = via / "save.ifc"
    with slopifc.create("IFC4") as model:
        model.bootstrap("Project")
        assert model.get_state().dirty
        for path in (requested, via / "alias.ifc"):
            with pytest.raises(slopifc.IfcEditError) as exc:
                model.save(path)
            assert exc.value.code == "destination_identity_unavailable"
            assert model.get_state().dirty
        assert link.is_symlink()
        assert not (tmp_path / "outer.ifc").exists()
        if sibling_exists:
            assert sibling.read_bytes() == b"unrelated"
        else:
            assert not sibling.exists()

        # Once the destination exists, Windows can resolve it directly.
        requested.write_bytes(b"old")
        model.save(requested)
        assert not model.get_state().dirty
        assert requested.read_bytes() == (tmp_path / "outer.ifc").read_bytes()
        assert requested.read_bytes().startswith(b"ISO-10303-21;")
        assert link.is_symlink()
        if sibling_exists:
            assert sibling.read_bytes() == b"unrelated"
