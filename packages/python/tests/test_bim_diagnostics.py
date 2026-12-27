"""Exercise the JSON front end through the public editable model."""
import pytest

import slopifc


def refused(model, command, fields, path, expected, code="invalid_value"):
    revision = model.get_revision()
    with pytest.raises(slopifc.IfcEditError) as failure:
        model.execute_bim_command(command, fields)
    error = failure.value
    assert error.code == code
    assert path in str(error) and expected in str(error)
    assert model.get_revision() == revision
    return error


def test_bim_command_diagnostics():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"))
        storey = seed.created_ids.bootstrap.storey
        good = dict(storey_id=storey, start=[0, 0], end=[5, 0], base_z=0,
                    thickness=0.3, height=2.5, name="Wall")
        command = "create_straight_wall"
        for change, field, expected in [
            (dict(colour=[1, 0, 0, 1]), "colour", "unknown field"),
            (dict(bodyRgba=[1, 0, 0, 1]), "bodyRgba", "body_rgba"),
            (dict(storey_id=None), "storey_id", "positive entity ID"),
            (dict(height="2.5"), "height", "number"),
            (dict(start=[0, 0, 0]), "start", "[x, y]"),
            (dict(justification="middle"), "justification", "center, left, right"),
            (dict(random_bytes="!!!"), "random_bytes", "base64"),
        ]:
            refused(model, command, good | change, f"{command}.{field}", expected)
        missing = good.copy()
        del missing["thickness"]
        refused(model, command, missing, f"{command}.thickness", "number")
        refused(model, command, good | dict(height=-1), f"{command}.height", "positive", "invalid_argument")
        refused(model, "create_wall", good, "create_wall", "unknown BIM command")
        refused(model, "create_slab", dict(outline=[[0, 0], [3, "private"]]),
                "create_slab.outline[1][1]", "number")
        refused(model, "create_grid", dict(container_id=storey, name="Grid", u_axes=[dict(tag="A")], v_axes=[]),
                "create_grid.u_axes[0].start", "[x, y]")
        error = refused(model, command, good | {"oops\n" + "x" * 400: "private text"},
                        f"{command}.oops", "unknown field")
        assert "private" not in str(error) and "\n" not in str(error) and len(error.reason) <= 256
        with pytest.raises(slopifc.StaleRevisionError):
            model.execute_bim_command(command, missing, expected_revision=0)
        assert model.execute_bim_command(command, good).mutation.revision == seed.revision + 1


def test_curtain_wall_dimensions_and_entropy():
    with slopifc.create("IFC4") as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"))
        command = "create_curtain_wall"
        good = dict(storey_id=seed.created_ids.bootstrap.storey, start=[0, 0], end=[6, 0],
                    base_z=0, height=3.6, columns=4, rows=2, mullion_width=0.08,
                    mullion_depth=0.15, transom_height=0.06, panel_thickness=0.4, name="Front")
        for field, value, expected in [
            ("columns", 0, "1 to 64"), ("columns", 65, "1 to 64"),
            ("rows", 0, "1 to 32"), ("rows", 33, "1 to 32"),
            ("mullion_width", 1.2, "bay widths"), ("transom_height", 1.3, "bay heights"),
        ]:
            refused(model, command, good | {field: value}, f"{command}.{field}", expected, "invalid_argument")
        error = refused(model, command, good | dict(random_bytes=b""),
                        f"{command}.random_bytes", "at least 448 random bytes", "insufficient_entropy")
        assert error.required_random_bytes == 448
        created = model.execute_bim_command(command, good)
        assert len(created.output["plate_ids"]) == 8
        wall = created.output["curtain_wall_id"]
        refused(model, "update_curtain_wall", dict(curtain_wall_id=wall, mullion_width=2, name="Discarded"),
                "update_curtain_wall.mullion_width", "bay widths", "invalid_argument")
        assert model.execute_bim_query("recognize_curtain_wall", wall)["mullion_width"] == pytest.approx(0.08)
        assert model.by_id(wall).Name == "Front"
        largest = model.execute_bim_command(command, good | dict(columns=64, rows=32, end=[96, 0], height=57.6))
        assert len(largest.output["plate_ids"]) == 64 * 32
