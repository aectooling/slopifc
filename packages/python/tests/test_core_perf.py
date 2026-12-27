"""Core performance and correctness regressions for #268, #271, #254, #237, #137, #129."""

import hashlib
from pathlib import Path
import platform
from unittest.mock import patch

import pytest
import slopifc
from slopifc import Ref, TypedValue


def test_sha256_runtime_shani_present_and_exact(tmp_path):
    """#268: baseline x86_64 wheels ship runtime-dispatched SHA-NI and match hashlib."""
    if platform.machine().lower() in ("amd64", "x86_64"):
        pkg = Path(slopifc.__path__[0])
        libs = list(pkg.glob("_slopifc_core.*"))
        assert libs
        # sha256rnds2 opcode bytes (0F 38 CB) are emitted even for baseline x86_64 targets.
        assert libs[0].read_bytes().count(b"\x0f\x38\xcb") >= 32

    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    try:
        with model.transaction() as tx:
            tx.create_typed_many([("IfcCartesianPoint", ([float(i), 1.5, 2.5],)) for i in range(500)])
        out = tmp_path / "out.ifc"
        saved = model.save(str(out))
        raw = out.read_bytes()
        expected = hashlib.sha256(raw).hexdigest()
        assert saved.sha256 == expected
        with slopifc.open_for_edit_bytes(raw) as reopened:
            assert reopened.get_source_digest() == expected
    finally:
        model.close()


def test_remove_product_from_group():
    """#271: removing a product from a large group preserves remaining member order."""
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            plates = tx.create_typed_many([
                ("IfcPlate", (guid(), None, f"Pane {i}", None, None, None, None, None, None))
                for i in range(1000)
            ])
            group = tx.create_typed("IfcGroup", (guid(), None, "Skin", None, None))
            rel = tx.create_typed(
                "IfcRelAssignsToGroup",
                (guid(), None, None, None, [Ref(i) for i in plates], None, Ref(group)),
            )
        res = model.remove_product(plates[0])
        assert res.removed_ids == (plates[0],)
        assert res.updated_ids == (rel,)
        remaining = [r.id for r in model.by_id(rel).RelatedObjects]
        assert remaining == list(plates[1:])


def test_len_uses_entity_count_without_scanning_before_and_after_save(tmp_path):
    """#254: len(model) should read the count without walking entities or computing history_bytes."""
    def assert_length(model, state):
        with (
            patch.object(type(model), "get_state", side_effect=AssertionError("len requested full state")),
            patch.object(type(model), "__iter__", side_effect=AssertionError("len iterated entities")),
        ):
            assert len(model) == state.entity_count

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P")
        with model.transaction() as tx:
            tx.create_typed_many([("IfcCartesianPoint", ([float(i), 0.0, 0.0],)) for i in range(4000)])
        assert_length(model, model.get_state())
        out = tmp_path / "len.ifc"
        model.save(str(out))
        state = model.get_state()
        assert not state.dirty
        assert_length(model, state)


def test_replace_product_geometry_indexed_written_and_opened():
    """#237: replace_product_geometry uses indexed holder lookup on written and opened models."""
    def tetra(h: float) -> dict:
        return {
            "positions": [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, h],
            "indices": [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3],
            "offsets": [0, 0],
            "closed": [1],
            "materials": [-1],
            "parts": [0],
            "groups": [0, 1],
            "name_offsets": [0],
        }

    for reopened in (False, True):
        model = slopifc.create("IFC4")
        try:
            boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
            count = 120
            offsets = list(range(count + 1))
            with model.transaction() as tx:
                meshes = tx.add_triangle_meshes(
                    tetra(1.0)["positions"] * count,
                    tetra(1.0)["indices"] * count,
                    [4 * i for i in offsets],
                    [4 * i for i in offsets],
                    [1] * count,
                ).row_ids
                products = tx.add_products({
                    "kinds": [slopifc.IfcProductKind.COLUMN] * count,
                    "placements": [0.0] * (3 * count),
                    "containers": [boot.storey] * count,
                    "body_context": boot.body_context,
                    "items": list(meshes),
                    "item_offsets": offsets,
                }).row_ids
            if reopened:
                raw = model.save_buffered().bytes
                model.close()
                model = slopifc.open_for_edit_bytes(raw)
            model.replace_product_geometry(products[0], tetra(2.0))
            before = model.get_reference_index_info()
            assert before.present
            for pid in products[1:16]:
                model.replace_product_geometry(pid, tetra(3.0))
            after = model.get_reference_index_info()
            assert after.fallback_scans == before.fallback_scans
        finally:
            model.close()


def test_psets_single_and_bulk_match_authored_values_and_reflect_edits():
    """#137: single-product and bulk queries must see edits and survive reopening."""
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        guid = slopifc.generate_global_id
        n = 500
        with model.transaction() as tx:
            pumps = [Ref(i) for i in tx.create_typed_many([
                ("IfcPump", (guid(), None, f"Pump {i}", None, None, None, None, None, None))
                for i in range(n)
            ])]
            values = [Ref(i) for i in tx.create_typed_many([
                ("IfcPropertySingleValue", ("P0", None, TypedValue("IfcLabel", f"v{i}"), None))
                for i in range(n)
            ])]
            sets = [Ref(i) for i in tx.create_typed_many([
                ("IfcPropertySet", (guid(), None, "Set", None, [v]))
                for v in values
            ])]
            tx.create_typed_many([
                ("IfcRelDefinesByProperties", (guid(), None, None, None, [p], s))
                for p, s in zip(pumps, sets)
            ])
        pump_ids = [p.express_id for p in pumps]

        def assert_psets(file, expected):
            full = file.psets(pump_ids)
            assert [full[pid]["Set"]["P0"] for pid in pump_ids] == expected
            for pid in pump_ids[:20]:
                assert file.psets([pid]) == {pid: full[pid]}

        expected = [f"v{i}" for i in range(n)]
        with slopifc.open_bytes(model.save_buffered().bytes) as reopened:
            assert_psets(reopened, expected)

        assert_psets(model, expected)
        model.set_property(pump_ids[0], "Set", "P0", TypedValue("IfcLabel", "updated"))
        # Query the edited pump before any bulk read can refresh stale results.
        assert model.psets([pump_ids[0]])[pump_ids[0]]["Set"]["P0"] == "updated"
        expected[0] = "updated"
        assert_psets(model, expected)
        with slopifc.open_bytes(model.save_buffered().bytes) as reopened:
            assert_psets(reopened, expected)


def test_add_property_and_quantity_set_indexed_scaling():
    """#129: repeated add_property_set / add_quantity_set stay O(1) after many single-entity creates."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        walls = [
            model.execute_bim_command(
                "create_straight_wall",
                {
                    "storey_id": at.storey,
                    "start": (0, i),
                    "end": (5, i),
                    "base_z": 0,
                    "thickness": 0.3,
                    "height": 2.5,
                    "name": f"Wall {i}",
                },
            ).output["wall_id"]
            for i in range(300)
        ]

        def req(pid):
            return {
                "products": [pid],
                "name": "Pset_Test",
                "properties": [{"name": "A", "value": TypedValue("IFCLABEL", "x")}],
            }

        model.add_property_set(req(walls[0]))
        before = model.get_reference_index_info()
        assert before.present
        for pid in walls[1:31]:
            model.add_property_set(req(pid))
        after = model.get_reference_index_info()
        # No O(N) full-model root scans per add_property_set.
        assert after.fallback_scans == before.fallback_scans
        assert after.scanned_bodies - before.scanned_bodies < 300

        # Quantity sets also stay indexed and validate uniqueness.
        model.add_quantity_set({
            "products": [walls[0]],
            "name": "Qto_Test",
            "properties": [{"name": "Length", "value": TypedValue("IFCLENGTHMEASURE", 5.0)}],
        })
        assert model.psets([walls[0]])[walls[0]]["Qto_Test"]["Length"] == pytest.approx(5.0)
