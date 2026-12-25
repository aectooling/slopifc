"""Regression tests for bindings & API issues (#185, #189, #191, #246, #256)."""

from concurrent.futures import ProcessPoolExecutor
import math
import pickle

import pytest

import slopifc
from slopifc import Ref
from slopifc.edit_values import Enumeration


def _strict_prepare_worker(path_str: str):
    with slopifc.open(path_str) as file:
        return file.prepare_geometry(
            slopifc.GeometryOptions(diagnostics="strict", diagnostic_capacity=9)
        ).products


def _make_unrenderable_wire_ifc(path):
    """Write a minimal IFC file that fails strict geometry preparation."""
    with slopifc.create("IFC4X3_ADD2", timestamp="2026-01-01T00:00:00Z") as model:
        body = Ref(model.bootstrap("pool").created_ids.bootstrap.body_context)
        with model.transaction() as tx:
            place = Ref(
                tx.create_typed(
                    "IfcAxis2Placement3D",
                    [Ref(tx.create_typed("IfcCartesianPoint", [[0.0, 0.0, 0.0]])), None, None],
                )
            )
            curve = Ref(
                tx.create_typed(
                    "IfcPolynomialCurve",
                    [place, [0.0, 1.0], [0.0], [0.0, 0.0, 0.01]],
                )
            )
            wire = Ref(tx.create_typed("IfcSweptDiskSolid", [curve, 0.01, None, None, None]))
            shape = Ref(
                tx.create_typed(
                    "IfcProductDefinitionShape",
                    [
                        None,
                        None,
                        [
                            Ref(
                                tx.create_typed(
                                    "IfcShapeRepresentation",
                                    [body, "Body", "AdvancedSweptSolid", [wire]],
                                )
                            )
                        ],
                    ],
                )
            )
            tx.create_typed(
                "IfcCableSegment",
                [
                    slopifc.generate_global_id(bytes(16)),
                    None,
                    "wire",
                    None,
                    None,
                    Ref(tx.create_typed("IfcLocalPlacement", [None, place])),
                    shape,
                    None,
                    Enumeration("CONDUCTORSEGMENT"),
                ],
            )
        model.save(path)


def test_open_for_edit_long_path_and_ifc_bytes_hint(tmp_path):
    """#185: >32,767-char path returns a typed error instead of crashing; IFC content hints open_for_edit_bytes."""
    for length in (300, 30_000, 56_681):
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            slopifc.open_for_edit("x" * length)
        assert exc_info.value.code == "io_error"

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P")
        data = model.save_buffered().bytes

    # Legitimate filename starting with ISO-10303-21 opens normally as both str and bytes.
    named_file = tmp_path / "ISO-10303-21.ifc"
    named_file.write_bytes(data)
    with slopifc.open_for_edit(str(named_file)) as reopened_str:
        assert len(reopened_str) > 0
    with slopifc.open_for_edit(str(named_file).encode("utf-8")) as reopened_bytes:
        assert len(reopened_bytes) > 0
    # Relative filename b"ISO-10303-21.ifc" is NOT misidentified as STEP content.
    with pytest.raises(slopifc.IfcEditError) as missing_exc:
        slopifc.open_for_edit(b"ISO-10303-21.ifc")
    assert missing_exc.value.code == "io_error"

    # Genuine STEP content (bytes or str, single-line or multi-line, with optional BOM/whitespace) hints open_for_edit_bytes.
    for raw in (
        data,
        b"\xef\xbb\xbf" + data,
        b"  \n" + data,
        b"ISO-10303-21;HEADER;ENDSEC;DATA;ENDSEC;END-ISO-10303-21;",
        data.decode("utf-8"),
    ):
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            slopifc.open_for_edit(raw)
        assert exc_info.value.code == "invalid_argument"
        assert "open_for_edit_bytes" in str(exc_info.value)


def test_unjoin_wall_and_unclip_wall_accept_mapping_and_scalar():
    """#189: execute_bim_command supports unjoin_wall and unclip_wall with wall_id mapping or scalar ID."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap.storey

        def wall(start, end):
            return model.execute_bim_command(
                "create_straight_wall",
                dict(storey_id=Ref(storey), start=start, end=end, base_z=0, thickness=0.2, height=3, name="W"),
            ).output["wall_id"]

        a, b = wall((0, 0), (4, 0)), wall((4, 0), (4, 3))
        model.execute_bim_command("join_walls", dict(wall_a_id=a, wall_b_id=b))
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == [b]

        # Mapping form {"wall_id": ...} works
        out = model.execute_bim_command("unjoin_wall", {"wall_id": a})
        assert out.output["id"] == a
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == []

        # Scalar int / Ref / Entity forms work too
        model.execute_bim_command("join_walls", dict(wall_a_id=a, wall_b_id=b))
        out = model.execute_bim_command("unjoin_wall", int(a))
        assert out.output["id"] == a
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == []

        model.execute_bim_command("join_walls", dict(wall_a_id=a, wall_b_id=b))
        assert model.execute_bim_command("unjoin_wall", Ref(a)).output["id"] == a
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == []

        model.execute_bim_command("join_walls", dict(wall_a_id=a, wall_b_id=b))
        assert model.execute_bim_command("unjoin_wall", model.by_id(a)).output["id"] == a

        # Roof clip + unclip with both mapping and scalar forms
        roof = model.execute_bim_command(
            "create_roof",
            dict(
                storey_id=storey,
                outline=[(-1, -1), (5, -1), (5, 4), (-1, 4)],
                eave_z=2.0,
                thickness=0.2,
                pitch_radians=0.2,
                name="R",
            ),
        ).output["id"]
        model.execute_bim_command("clip_wall_to_roof", {"wall_id": a, "roof_id": roof})
        assert model.execute_bim_query("recognize_wall_details", a)["clip_count"] == 1
        assert model.execute_bim_command("unclip_wall", {"wall_id": a}).output["id"] == a
        assert model.execute_bim_query("recognize_wall_details", a)["clip_count"] == 0

        model.execute_bim_command("clip_wall_to_roof", {"wall_id": a, "roof_id": roof})
        assert model.execute_bim_query("recognize_wall_details", a)["clip_count"] == 1
        assert model.execute_bim_command("unclip_wall", a).output["id"] == a
        assert model.execute_bim_query("recognize_wall_details", a)["clip_count"] == 0

        # Invalid keys / non-ID types are still rejected
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("unjoin_wall", {"id": a})
        with pytest.raises(TypeError):
            model.execute_bim_command("unjoin_wall", "not-an-id")
        with pytest.raises(TypeError):
            model.execute_bim_command("unjoin_wall", True)


def test_recognize_queries_return_named_dicts():
    """#191: recognize_slab, _roof, _space, and _wall_details return named dicts, not bare lists."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap.storey
        outline = [(0, 0), (5, 0), (5, 4)]

        wall = model.execute_bim_command(
            "create_straight_wall",
            dict(storey_id=storey, start=(0, 0), end=(5, 0), base_z=0, thickness=0.25, height=3, name="W"),
        ).output["wall_id"]
        roof = model.execute_bim_command(
            "create_roof",
            dict(storey_id=storey, outline=outline, eave_z=2.5, thickness=0.25, pitch_radians=0.3, name="R"),
        ).output["id"]
        slab = model.execute_bim_command(
            "create_slab",
            dict(storey_id=storey, outline=outline, base_z=0, thickness=0.25, name="S"),
        ).output["id"]
        space = model.execute_bim_command(
            "create_space",
            dict(storey_id=storey, outline=outline, base_z=0, height=2.5, name="Room", long_name="Living"),
        ).output["id"]

        details = model.execute_bim_query("recognize_wall_details", wall)
        assert isinstance(details, dict)
        assert details == {
            "wall_id": wall,
            "start_skew": 0,
            "end_skew": 0,
            "safe_start_x": 0,
            "safe_end_x": 5,
            "clip_count": 0,
            "connected_wall_ids": [],
        }

        rec_roof = model.execute_bim_query("recognize_roof", roof)
        assert isinstance(rec_roof, dict)
        assert rec_roof["roof_id"] == roof
        assert rec_roof["storey_id"] == storey
        assert math.isclose(rec_roof["eave_z"], 2.5)
        assert math.isclose(rec_roof["thickness"], 0.25)
        assert math.isclose(rec_roof["pitch_radians"], 0.3)
        assert len(rec_roof["slope_direction"]) == 2
        assert len(rec_roof["outline"]) == 3
        assert rec_roof["shared_representation"] is False
        assert rec_roof["shared_placement"] is False

        rec_slab = model.execute_bim_query("recognize_slab", slab)
        assert isinstance(rec_slab, dict)
        assert rec_slab["slab_id"] == slab
        assert rec_slab["storey_id"] == storey
        assert math.isclose(rec_slab["base_z"], 0.0)
        assert math.isclose(rec_slab["thickness"], 0.25)
        assert rec_slab["voids"] == []
        assert rec_slab["shared_representation"] is False
        assert rec_slab["shared_placement"] is False

        rec_space = model.execute_bim_query("recognize_space", space)
        assert isinstance(rec_space, dict)
        assert rec_space["space_id"] == space
        assert rec_space["storey_id"] == storey
        assert rec_space["name"] == "Room"
        assert rec_space["long_name"] == "Living"
        assert math.isclose(rec_space["base_z"], 0.0)
        assert math.isclose(rec_space["height"], 2.5)
        assert rec_space["shared_representation"] is False
        assert rec_space["shared_placement"] is False


def test_geometry_error_is_pickleable_and_survives_process_pool(tmp_path):
    """#246: GeometryError round-trips through pickle and does not break ProcessPoolExecutor."""
    ifc_path = tmp_path / "pool.ifc"
    _make_unrenderable_wire_ifc(ifc_path)

    with pytest.raises(slopifc.GeometryError) as direct_exc:
        _strict_prepare_worker(str(ifc_path))

    err = direct_exc.value
    if hasattr(err, "add_note"):
        err.add_note("worker context note")
    err.custom_tag = "preserved"
    roundtripped = pickle.loads(pickle.dumps(err))
    assert isinstance(roundtripped, slopifc.GeometryError)
    assert str(roundtripped) == str(err)
    assert roundtripped.status == err.status
    assert roundtripped.report == err.report
    if hasattr(err, "__notes__"):
        assert roundtripped.__notes__ == err.__notes__
    assert roundtripped.custom_tag == "preserved"

    with ProcessPoolExecutor(1) as pool:
        with pytest.raises(slopifc.GeometryError) as pool_exc:
            pool.submit(_strict_prepare_worker, str(ifc_path)).result()
        assert str(pool_exc.value) == str(err)
        assert pool_exc.value.status == err.status
        assert pool_exc.value.report == err.report
        # Pool stays alive and usable after GeometryError
        assert pool.submit(abs, -7).result() == 7


def test_column_builders_reject_unknown_columns():
    """#256: add_swept_solids, add_products, and add_mapped_items reject unknown columns (including nested frames)."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap(
            "Columns", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap

        swept = {
            "profile_kinds": [0],
            "profile_parameters": [[0.6, 1.2, 0, 0]],
            "placements": [[0.0, 0, 0]],
            "kinds": [0],
            "directions": [[0.0, 0, 1]],
            "depths_or_angles": [2.0],
        }
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_swept_solids(swept | {"nonsense": 7})
        assert "nonsense" in str(exc_info.value)

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_swept_solids(swept | {"placements": {"positions": [[0.0, 0, 0]], "bogus": [[0, 0, 1]]}})
        assert "bogus" in str(exc_info.value)

        solid = model.add_swept_solids(swept).created_ids.row_ids[0]

        door = {
            "type_names": ["IfcDoor"],
            "containers": [ids.storey],
            "body_context": ids.body_context,
            "placements": [[0.0, 0, 0]],
            "items": [solid],
            "item_offsets": [0, 1],
        }
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_products(door | {"name": ["Door 1"]})
        assert "name" in str(exc_info.value)
        assert "names" in str(exc_info.value)

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_products(door | {"nonsense": 7})
        assert "nonsense" in str(exc_info.value)

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_products(door | {"placements": {"positions": [[0.0, 0, 0]], "ref_direction": [[1.0, 0, 0]]}})
        assert "ref_direction" in str(exc_info.value)
        assert "ref_directions" in str(exc_info.value)

        frame = {"positions": [[0.0, 0, 0]], "axes": [[0.0, 0, 1]], "ref_directions": [[1.0, 0, 0]]}
        mapped = {"body_context": ids.body_context, "items": [solid]}

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_mapped_items(mapped | {"transforms": frame | {"mirrored": [1]}})
        assert "mirrored" in str(exc_info.value)
        assert "transforms" in str(exc_info.value)

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_mapped_items(mapped | {"transforms": {"positions": [[0.0, 0, 0]], "axes": [[0.0, 0, 1]], "ref_direction": [[0.0, 1, 0]]}})
        assert "ref_direction" in str(exc_info.value)

        # mirrored without axes mentions axes in the message
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_mapped_items(mapped | {"transforms": {"positions": [[0.0, 0, 0]]}, "mirrored": [1]})
        assert exc_info.value.code == "invalid_columns"
        assert "axes" in str(exc_info.value)

        # Duplicate snake_case + camelCase aliases in the same mapping are rejected
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_products(door | {"body_context": ids.body_context, "bodyContext": ids.body_context})
        assert "duplicate" in str(exc_info.value)

        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_mapped_items(
                mapped | {"transforms": frame | {"refDirections": [[1.0, 0, 0]]}}
            )
        assert "duplicate" in str(exc_info.value)

        # add_storeys rows reject unknown keys too
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            model.add_storeys(ids.building, [{"name": "L2", "elevation": 3.0, "extra": 1}])
        assert "extra" in str(exc_info.value)

        # Valid calls still work
        created_door = model.add_products(door | {"names": ["Door 1"]}).created_ids.row_ids[0]
        assert model.by_id(created_door).Name == "Door 1"
        created_map = model.add_mapped_items(mapped | {"transforms": frame, "mirrored": [1]}).created_ids.row_ids[0]
        assert list(model.by_id(created_map).MappingTarget.Axis2.DirectionRatios) == [0.0, -1.0, 0.0]
