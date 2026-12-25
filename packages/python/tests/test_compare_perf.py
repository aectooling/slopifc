"""Regression and scaling tests for incremental compare (#296) and compare limits (#239)."""

from __future__ import annotations

import time
from pathlib import Path

import numpy as np

import slopifc
from slopifc.edit_values import Enumeration as E, Ref, TypedValue


def _write_panels(path: Path, count: int) -> None:
    model = slopifc.create("IFC4")
    try:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 0.6, 0.6),
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                0.03,
            )
            tx.add_products(
                {
                    "type_names": ["IfcCovering"] * count,
                    "names": ["Panel"] * count,
                    "containers": [at.storey] * count,
                    "body_context": at.body_context,
                    "placements": [(i % 1000 * 0.6, i // 1000 * 0.6, 0.0) for i in range(count)],
                    "items": np.full(count, solid.express_id, np.uint64),
                    "item_offsets": np.arange(count + 1, dtype=np.uint64),
                }
            )
        model.save(path)
    finally:
        model.close()


def test_first_compare_after_single_edit_scales_and_matches_full(tmp_path: Path) -> None:
    """Issue #296: first compare after 1 edit in 25k panels matches full compare and avoids hashing unchanged rows."""
    ifc_path = tmp_path / "panels_25k.ifc"
    _write_panels(ifc_path, 25_000)

    # 1. Single name edit: first fast compare must match full compare byte-for-byte.
    with slopifc.open_for_edit(ifc_path) as model:
        panel = model.by_type("IfcCovering")[0].id
        model.commit([(panel, 2, "Another name")])

        t0 = time.perf_counter()
        with model.compare() as fast_first:
            first_fast_s = time.perf_counter() - t0
            fast_first_content = fast_first.content_summary_bytes
            fast_first_entries = fast_first.page("entries")["rows"]
            fast_first_products = fast_first.page("products")["rows"]
            assert fast_first.fast_path is True
            assert fast_first.hashed_base_rows <= 2
            assert fast_first.summary["counts"]["products"]["changed"] == 1

        t0 = time.perf_counter()
        with model.compare() as fast_again:
            again_fast_s = time.perf_counter() - t0
            assert fast_again.content_summary_bytes == fast_first_content

        t0 = time.perf_counter()
        with model.compare(fast_path_off=True) as full:
            full_s = time.perf_counter() - t0
            assert fast_first_content == full.content_summary_bytes
            assert fast_first_entries == full.page("entries")["rows"]
            assert fast_first_products == full.page("products")["rows"]

        # Second compare should be near-instant (O(|affected|)), and first fast compare
        # should beat full comparison even including initial source digest + census build.
        assert again_fast_s < 0.15
        assert first_fast_s < full_s * 1.5 or first_fast_s < 0.25

        # 2. Add one property set to one panel: still O(|affected|) and exact parity.
        model.add_property_set(
            {
                "products": [panel],
                "name": "Pset_Custom",
                "properties": [{"name": "Grade", "value": TypedValue("IfcLabel", "A1")}],
            }
        )
        with model.compare() as pset_fast, model.compare(fast_path_off=True) as pset_full:
            assert pset_fast.fast_path is True
            assert pset_fast.hashed_base_rows <= 60
            assert pset_fast.content_summary_bytes == pset_full.content_summary_bytes
            assert pset_fast.page("entries")["rows"] == pset_full.page("entries")["rows"]

        # 3. Undo and redo parity.
        model.undo()
        with model.compare() as undo_fast, model.compare(fast_path_off=True) as undo_full:
            assert undo_fast.content_summary_bytes == undo_full.content_summary_bytes

        model.redo()
        with model.compare() as redo_fast, model.compare(fast_path_off=True) as redo_full:
            assert redo_fast.content_summary_bytes == redo_full.content_summary_bytes


def test_compare_many_changed_shapes_and_explicit_limit_reporting(tmp_path: Path) -> None:
    """Issue #239: >25,000 products with a swapped shared shape complete under defaults,
    and explicit tolerance limits name which limit was reached in coverage.representation.reason."""
    count = 26_000
    ifc_path = tmp_path / "solar_26k.ifc"
    model = slopifc.create("IFC4X3_ADD2")
    try:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap

        def make_mapped_item(tx, height: float) -> Ref:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            zero = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
            box = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 2.0),
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                height,
            )
            rep_map = new(
                "IfcRepresentationMap",
                new("IfcAxis2Placement3D", zero, None, None),
                new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [box]),
            )
            return new(
                "IfcMappedItem",
                rep_map,
                new("IfcCartesianTransformationOperator3D", None, None, zero, None, None),
            )

        with model.transaction() as tx:
            item_before = make_mapped_item(tx, 0.03)
            tx.add_products(
                {
                    "type_names": ["IfcSolarDevice"] * count,
                    "names": ["Panel"] * count,
                    "containers": [at.storey] * count,
                    "body_context": at.body_context,
                    "placements": [(i % 500 * 1.0, i // 500 * 2.0, 0.0) for i in range(count)],
                    "items": np.full(count, item_before.express_id, np.uint64),
                    "item_offsets": np.arange(count + 1, dtype=np.uint64),
                }
            )
        model.save(ifc_path)

        reps = [
            r.id
            for r in model.by_type("IfcShapeRepresentation")
            if any(getattr(x, "id", None) == item_before.express_id for x in (r.Items or ()))
        ]
        assert len(reps) == count

        with model.transaction() as tx:
            item_after = make_mapped_item(tx, 0.04)
            tx.stage_attributes([(rid, 3, [item_after]) for rid in reps])

        # Default limits complete all 26,000 products (previously gave up at ~21,844).
        with model.compare("saved", "current") as report:
            assert report.summary["status"] == "complete"
            assert report.summary["counts"]["products"]["changed"] == count
            assert report.summary["counts"]["products"]["unresolved"] == 0
            assert report.summary["coverage"]["representation"]["state"] == "complete"
            assert report.summary["coverage"]["representation"]["reason"] is None
            assert report.summary["execution"]["tolerance_exhausted"] is False

        # Explicit tolerance_visits cap names "tolerance_visits".
        with model.compare("saved", "current", limits={"tolerance_visits": 5_000}) as by_visits:
            assert by_visits.summary["status"] == "partial"
            assert by_visits.summary["execution"]["tolerance_exhausted"] is True
            assert by_visits.summary["coverage"]["representation"]["state"] == "partial"
            assert by_visits.summary["coverage"]["representation"]["reason"] == "tolerance_visits"

        # Explicit tolerance_payload_bytes cap names "tolerance_payload_bytes".
        with model.compare(
            "saved",
            "current",
            limits={"tolerance_visits": 10_000_000, "tolerance_payload_bytes": 50_000},
        ) as by_bytes:
            assert by_bytes.summary["status"] == "partial"
            assert by_bytes.summary["execution"]["tolerance_exhausted"] is True
            assert by_bytes.summary["coverage"]["representation"]["state"] == "partial"
            assert by_bytes.summary["coverage"]["representation"]["reason"] == "tolerance_payload_bytes"
    finally:
        model.close()
