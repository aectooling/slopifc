"""Wave 8 authoring diagnostics and limits tests (#279, #257)."""

from __future__ import annotations

import math

import pytest

np = pytest.importorskip("numpy")
ifcopenshell = pytest.importorskip("ifcopenshell")
import ifcopenshell.validate

import slopifc
from slopifc.edit import IfcProfileKind, IfcSweepKind


def _validate_express(path) -> None:
    ifc_file = ifcopenshell.open(str(path))
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(ifc_file, logger, express_rules=True)
    assert logger.statements == [], f"IfcOpenShell validation errors: {logger.statements}"


def _plate_rings(holes: int):
    width = max(100.0, holes * 0.4 + 1.0)
    rings = [[(0.0, 0.0), (width, 0.0), (width, 2.0), (0.0, 2.0)]]
    for k in range(holes):
        cx = 0.2 + 0.4 * k
        rings.append([
            (cx + 0.1 * math.cos(-math.pi / 4 * i), 1.0 + 0.1 * math.sin(-math.pi / 4 * i))
            for i in range(8)
        ])
    return rings


def _make_voided_plate(model, holes: int):
    rings = _plate_rings(holes)
    return model.add_swept_solids({
        "profile_kinds": np.array([IfcProfileKind.POLYLINE], np.uint8),
        "profile_parameters": np.zeros((1, 4)),
        "placements": {
            "positions": np.zeros((1, 3)),
            "axes": np.array([[0.0, 0.0, 1.0]]),
            "ref_directions": np.array([[1.0, 0.0, 0.0]]),
        },
        "kinds": np.array([IfcSweepKind.EXTRUSION], np.uint8),
        "directions": np.array([[0.0, 0.0, 1.0]]),
        "depths_or_angles": np.array([0.1]),
        "ring_points": np.array([p for ring in rings for p in ring], dtype=np.float64),
        "ring_offsets": np.cumsum([0, *map(len, rings)]).astype(np.uint64),
        "profile_ring_offsets": np.array([0, len(rings)], np.uint64),
    })


def test_voided_plate_accepts_500_holes_and_validates_and_renders(tmp_path):
    """#279: 177, 200, and 500 eight-sided holes (4,004 corners) succeed, validate, and render."""
    out_path = tmp_path / "plate_500_holes.ifc"
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        for holes in (0, 100, 177, 200):
            res = _make_voided_plate(model, holes)
            assert len(res.created_ids.row_ids) == 1
        solid_500 = _make_voided_plate(model, 500).created_ids.row_ids[0]
        model.add_products({
            "type_names": ["IfcPlate"],
            "containers": [ids.storey],
            "body_context": ids.body_context,
            "placements": [[0.0, 0.0, 0.0]],
            "items": np.array([solid_500], np.uint64),
            "item_offsets": [0, 1],
            "names": ["PerforatedPlate500"],
        })
        model.save(out_path)

    _validate_express(out_path)
    with slopifc.open(out_path) as reopened:
        geom = reopened.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        assert len(geom.instances) == 1
        mesh = geom.instance_mesh(0)
        assert len(mesh.triangles) > 1000


def test_voided_plate_over_limit_names_both_actual_corners_and_limit():
    """#279: Exceeding corner, sweep-step, and edge-comparison limits each report their exact ceiling."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P")
        # 1) Voided corner limit (16,388 > 16,384).
        with pytest.raises(slopifc.IfcEditError) as exc_info:
            _make_voided_plate(model, 2048)  # 4 + 2048 * 8 = 16388 corners
        err = exc_info.value
        assert err.code == "invalid_profile"
        assert err.column == "ringPoints"
        assert err.request_index == 0
        assert "16388 corners, at most 16384 in an outline with holes" in str(err)

        # 2) Sweep-step limit: 2,000 stacked horizontal slots (8,004 corners).
        stacked_rings = [[(0.0, 0.0), (100.0, 0.0), (100.0, 50.0), (0.0, 50.0)]]
        for k in range(2000):
            y0 = 0.02 + k * 0.024
            y1 = y0 + 0.01
            stacked_rings.append([(1.0, y0), (99.0, y0), (99.0, y1), (1.0, y1)])
        with pytest.raises(slopifc.IfcEditError) as exc_sweep:
            model.add_swept_solids({
                "profile_kinds": np.array([IfcProfileKind.POLYLINE], np.uint8),
                "profile_parameters": np.zeros((1, 4)),
                "placements": {"positions": np.zeros((1, 3))},
                "kinds": np.array([IfcSweepKind.EXTRUSION], np.uint8),
                "directions": np.array([[0.0, 0.0, 1.0]]),
                "depths_or_angles": np.array([0.1]),
                "ring_points": np.array([p for ring in stacked_rings for p in ring], dtype=np.float64),
                "ring_offsets": np.cumsum([0, *map(len, stacked_rings)]).astype(np.uint64),
                "profile_ring_offsets": np.array([0, len(stacked_rings)], np.uint64),
            })
        assert exc_sweep.value.code == "invalid_profile"
        assert exc_sweep.value.column == "ringPoints"
        assert "8004 corners, exceeded 16000000 sweep steps" in str(exc_sweep.value)

        # 3) Edge-comparison limit: 1,500 parallel diagonal slots whose 2D AABBs all overlap (6,004 corners).
        diag_rings = [[(0.0, 0.0), (100.0, 0.0), (100.0, 100.0), (0.0, 100.0)]]
        for k in range(1500):
            off = k * 0.02
            diag_rings.append([
                (1.0 + off, 50.0 - off),
                (41.0 + off, 90.0 - off),
                (41.0 + off + 0.006, 90.0 - off - 0.006),
                (1.0 + off + 0.006, 50.0 - off - 0.006),
            ])
        with pytest.raises(slopifc.IfcEditError) as exc_cmp:
            model.add_swept_solids({
                "profile_kinds": np.array([IfcProfileKind.POLYLINE], np.uint8),
                "profile_parameters": np.zeros((1, 4)),
                "placements": {"positions": np.zeros((1, 3))},
                "kinds": np.array([IfcSweepKind.EXTRUSION], np.uint8),
                "directions": np.array([[0.0, 0.0, 1.0]]),
                "depths_or_angles": np.array([0.1]),
                "ring_points": np.array([p for ring in diag_rings for p in ring], dtype=np.float64),
                "ring_offsets": np.cumsum([0, *map(len, diag_rings)]).astype(np.uint64),
                "profile_ring_offsets": np.array([0, len(diag_rings)], np.uint64),
            })
        assert exc_cmp.value.code == "invalid_profile"
        assert exc_cmp.value.column == "ringPoints"
        assert "6004 corners, exceeded 4000000 edge comparisons" in str(exc_cmp.value)


def test_add_products_reports_exact_columns_and_invalid_enum_values():
    """#257: Exact column name and offending class/value in error message."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        solid = model.add_swept_solids({
            "profile_kinds": [0],
            "profile_parameters": [[0.9, 0.1, 0, 0]],
            "placements": [[0.0, 0.0, 0.0]],
            "kinds": [0],
            "directions": [[0.0, 0.0, 1.0]],
            "depths_or_angles": [2.0],
        }).created_ids.row_ids[0]
        door = {
            "type_names": ["IfcDoor"],
            "containers": [ids.storey],
            "body_context": ids.body_context,
            "placements": [[0.0, 0.0, 0.0]],
            "items": np.array([solid], np.uint64),
            "item_offsets": [0, 1],
        }

        with pytest.raises(slopifc.IfcEditError) as exc_width:
            model.add_products(door | {"overall_widths": [-0.9], "overall_heights": [2.0]})
        assert exc_width.value.column == "overallWidths"
        assert exc_width.value.request_index == 0
        assert 'column "overallWidths"' in str(exc_width.value)
        assert '"attributes"' not in str(exc_width.value)

        with pytest.raises(slopifc.IfcEditError) as exc_nan:
            model.add_products(door | {"overall_widths": [float("nan")]})
        assert exc_nan.value.column == "overallWidths"

        with pytest.raises(slopifc.IfcEditError) as exc_tag:
            model.add_products(door | {"tags": ["x" * 300]})
        assert exc_tag.value.code == "string_too_long"
        assert exc_tag.value.column == "tags"
        assert 'column "tags"' in str(exc_tag.value)

        with pytest.raises(slopifc.IfcEditError) as exc_enum:
            model.add_products(door | {"predefined_types": ["DOR"]})
        assert exc_enum.value.code == "invalid_columns"
        assert exc_enum.value.column == "predefinedTypes"
        assert exc_enum.value.request_index == 0
        assert exc_enum.value.entity_type == "IFCDOOR"
        assert exc_enum.value.received_kind == "DOR"
        assert 'column "predefinedTypes", row 0: IFCDOOR has no DOR' in str(exc_enum.value)

        with pytest.raises(slopifc.IfcEditError) as exc_missing_attr:
            model.add_products(door | {"type_names": ["IfcWall"], "overall_widths": [0.9]})
        assert exc_missing_attr.value.column == "overallWidths"
        assert "IFCWALL has no OverallWidth" in str(exc_missing_attr.value)

        with pytest.raises(slopifc.IfcEditError) as exc_userdef:
            model.add_products(door | {"predefined_types": ["USERDEFINED"]})
        assert exc_userdef.value.column == "objectTypes"
        assert "USERDEFINED" in str(exc_userdef.value)

        # Malformed enum identifiers in multi-row batch preserve exact column and row index (not bare ValueError).
        two_doors = {
            "type_names": ["IfcDoor", "IfcDoor"],
            "containers": [ids.storey, ids.storey],
            "body_context": ids.body_context,
            "placements": [[0.0, 0.0, 0.0], [2.0, 0.0, 0.0]],
            "items": np.array([solid, solid], np.uint64),
            "item_offsets": [0, 1, 2],
        }
        for bad_enum in ("DOOR ", 'DOOR"', "DOOR\n", "DOOR\x00", "D\u00d6\u00d6R", ""):
            with pytest.raises(slopifc.IfcEditError) as exc_malformed:
                model.add_products(two_doors | {"predefined_types": ["DOOR", bad_enum]})
            assert exc_malformed.value.code == "invalid_columns"
            assert exc_malformed.value.column == "predefinedTypes"
            assert exc_malformed.value.request_index == 1
            assert 'column "predefinedTypes", row 1' in str(exc_malformed.value)

        # Over-256-char unknown ASCII enum identifier reports ellipsis instead of silent clipping.
        with pytest.raises(slopifc.IfcEditError) as exc_long:
            model.add_products(door | {"predefined_types": ["A" * 300]})
        assert exc_long.value.column == "predefinedTypes"
        assert "..." in str(exc_long.value)


def test_add_products_ifc2x3_operation_type_and_required_attribute_diagnostics(tmp_path):
    """#257: IFC2X3 maps predefined_types -> OperationType on IfcTransportElement, and names missing required attrs."""
    out_path = tmp_path / "transport_ifc2x3.ifc"
    owner = {
        "person": "Ada",
        "organization": "Org",
        "application": "App",
        "application_identifier": "app",
        "application_version": "1.0",
        "timestamp": 1700000000,
    }
    with slopifc.create("IFC2X3", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "G"},
            owner=owner,
        ).created_ids.bootstrap
        solid = model.add_swept_solids({
            "profile_kinds": [0],
            "profile_parameters": [[1.2, 2.0, 0, 0]],
            "placements": [[0.0, 0.0, 0.0]],
            "kinds": [0],
            "directions": [[0.0, 0.0, 1.0]],
            "depths_or_angles": [3.0],
        }).created_ids.row_ids[0]
        base_cols = {
            "containers": [ids.storey],
            "body_context": ids.body_context,
            "owner_history": ids.owner_history,
            "placements": [[0.0, 0.0, 0.0]],
            "items": np.array([solid], np.uint64),
            "item_offsets": [0, 1],
        }

        # Invalid OperationType value reports predefinedTypes and offending value.
        with pytest.raises(slopifc.IfcEditError) as exc_bad:
            model.add_products(base_cols | {
                "type_names": ["IfcTransportElement"],
                "predefined_types": ["TELEPORTER"],
            })
        assert exc_bad.value.column == "predefinedTypes"
        assert "IFCTRANSPORTELEMENT has no TELEPORTER" in str(exc_bad.value)

        # Missing required IFC2X3 attributes on IfcTendon / IfcReinforcingBar name the missing columns, not "attributes".
        for cls_name in ("IfcTendon", "IfcReinforcingBar"):
            with pytest.raises(slopifc.IfcEditError) as exc_req:
                model.add_products(base_cols | {"type_names": [cls_name]})
            assert exc_req.value.code == "wrong_entity_type"
            assert exc_req.value.column == "typeNames"
            msg = str(exc_req.value)
            assert '"attributes"' not in msg
            assert "NominalDiameter" in msg
            assert "CrossSectionArea" in msg

        # Valid IFC2X3 IfcTransportElement with ESCALATOR, ELEVATOR, and USERDEFINED.
        created = model.add_products({
            "type_names": ["IfcTransportElement", "IfcTransportElement", "IfcTransportElement"],
            "predefined_types": ["ESCALATOR", "ELEVATOR", "USERDEFINED"],
            "object_types": [None, None, "Dumbwaiter"],
            "names": ["Escalator 1", "Lift 1", "Service Lift"],
            "containers": [ids.storey, ids.storey, ids.storey],
            "body_context": ids.body_context,
            "owner_history": ids.owner_history,
            "placements": [[0.0, 0.0, 0.0], [3.0, 0.0, 0.0], [6.0, 0.0, 0.0]],
            "items": np.array([solid, solid, solid], np.uint64),
            "item_offsets": [0, 1, 2, 3],
        }).created_ids.row_ids
        assert len(created) == 3
        model.save(out_path)

    _validate_express(out_path)
    with slopifc.open(out_path) as reopened:
        elems = list(reopened.by_type("IfcTransportElement"))
        assert len(elems) == 3
        assert [e.OperationType for e in elems] == ["ESCALATOR", "ELEVATOR", "USERDEFINED"]
        assert elems[2].ObjectType == "Dumbwaiter"
