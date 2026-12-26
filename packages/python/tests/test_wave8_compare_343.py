"""Tests for in-core comparison change grouping (issue #343)."""

from __future__ import annotations

from pathlib import Path

import pytest

import slopifc
from slopifc import Enumeration as E, Ref


def _build_twenty_homes_model(tmp_path: Path, *, homes: int = 20):
    """Exact 20-home kitchen remodel scenario from issue #343."""
    before_path = tmp_path / "before.ifc"
    model = slopifc.create("IFC4")
    at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "0"}).created_ids.bootstrap
    guid = slopifc.generate_global_id
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))

        def shape(high: float) -> Ref:
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 1.0, 0.6),
                None,
                new("IfcDirection", [0.0, 0.0, 1.0]),
                high,
            )
            return new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [solid])],
            )

        low, high = shape(0.84), shape(0.9)
        counters, walls = [], []
        for n in range(homes):
            room = new("IfcSpace", guid(), None, "Kitchen", None, None, None, None, None, None, None, None)
            counters.append(new("IfcFurniture", guid(), None, "Counter", None, None, None, low, None, None))
            walls.append(new("IfcWall", guid(), None, "Wall", None, None, None, low, None, None))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [counters[-1], walls[-1]], room)
            new("IfcRelAssignsToGroup", guid(), None, None, None, [room], None, new("IfcZone", guid(), None, f"Home {n}", None, None, None))
    model.save(before_path)
    with model.transaction() as tx:
        tx.stage_attributes([q for cid in counters[::2] for q in ((cid, 2, "Counter of oak"), (cid, 6, high))])
    for wid in walls[::2]:
        model.remove_product(wid)
    return model, counters, walls


def test_twenty_homes_issue_343_example_collapses_40_entries_to_4_groups(tmp_path: Path) -> None:
    """Issue #343: 20 homes / 40 entries collapse into 4 groups of 10."""
    model, counters, walls = _build_twenty_homes_model(tmp_path, homes=20)
    try:
        # Default ungrouped compare is 100% backwards-compatible.
        with model.compare("saved", "current") as ungrouped:
            assert ungrouped.groups is None
            assert "group" not in ungrouped.summary
            assert "groups" not in ungrouped.summary["counts"]
            rows = [row for page in ungrouped.pages("entries") for row in page["rows"]]
            assert len(rows) == 40
            with pytest.raises(slopifc.IfcEditError):
                ungrouped.page("groups")

        # Grouped compare on both fast path and full path produces identical results.
        with (
            model.compare("saved", "current", group="same_change") as fast,
            model.compare("saved", "current", group="same_change", fast_path_off=True) as full,
        ):
            assert fast.content_summary_bytes == full.content_summary_bytes
            assert fast.groups == full.groups
            assert fast.summary["group"] == "same_change"
            assert fast.summary["counts"]["groups"] == 4
            assert fast.summary["counts"]["products"] == {"added": 0, "removed": 10, "changed": 10, "unresolved": 0}

            groups = fast.groups
            assert groups is not None
            assert len(groups) == 4
            assert all(g["count"] == 10 and len(g["products"]) == 10 for g in groups)

            by_key = {
                (g["type"], g["category"], g["kind"], (g.get("attribute") or {}).get("name")): g
                for g in groups
            }
            assert len(by_key) == 4

            name_g = by_key[("IFCFURNITURE", "entity", "attribute_changed", "Name")]
            assert name_g["before"]["value"] == "Counter"
            assert name_g["after"]["value"] == "Counter of oak"
            assert set(name_g["products"]) == {str(c.express_id) for c in counters[::2]}

            rel_g = by_key[("IFCRELCONTAINEDINSPATIALSTRUCTURE", "entity", "attribute_changed", "RelatedElements")]
            assert rel_g["before"]["value"] == "1 IFCWALL"
            assert rel_g["after"] is None
            assert rel_g["delta"] == {"removed": [{"item": "IFCWALL", "count": 1}], "added": []}

            wall_g = by_key[("IFCWALL", "entity", "removed", None)]
            assert wall_g["before"] is None
            assert wall_g["after"] is None
            assert set(wall_g["products"]) == {str(w.express_id) for w in walls[::2]}

            rep_g = by_key[("IFCFURNITURE", "representation", "representation_changed", None)]
            assert rep_g["before"]["value"].startswith("sha256:")
            assert rep_g["after"]["value"].startswith("sha256:")
            assert rep_g["before"]["value"] != rep_g["after"]["value"]
            assert set(rep_g["products"]) == {str(c.express_id) for c in counters[::2]}

            # Paging and filtering on "groups" page kind.
            paged = [row for page in fast.pages("groups", rows=2) for row in page["rows"]]
            assert paged == groups
            filtered = fast.page("groups", section="representation")
            assert filtered["total"] == 1
            assert len(filtered["rows"]) == 1
            assert filtered["rows"][0]["kind"] == "representation_changed"

        # Groups list survives report close just like summary.
        assert fast.groups is not None
        assert len(fast.groups) == 4
    finally:
        model.close()


def test_list_multiset_delta_handles_add_remove_replace_and_renumber(tmp_path: Path) -> None:
    """List changes match elements by canonical GUID across renumbered files and distinguish replacement."""
    def make_ifc(shift: int, rooms_elements: list[list[tuple[int, str, str]]]) -> bytes:
        lines = [
            "ISO-10303-21;",
            "HEADER;",
            "FILE_DESCRIPTION((''),'2;1');",
            "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');",
            "FILE_SCHEMA(('IFC4'));",
            "ENDSEC;",
            "DATA;",
            f"#{1 + shift}=IFCPROJECT('0Lst000000000000000001',$,'P',$,$,$,$,$,$);",
        ]
        for r_idx, elems in enumerate(rooms_elements):
            room_id = 100 + r_idx * 50 + shift
            rel_id = room_id + 1
            lines.append(f"#{room_id}=IFCSPACE('0Lst00000000000001{r_idx:04d}',$,'Room',$,$,$,$,$,$,$,$);")
            refs = []
            for e_idx, (guid_num, cls, name) in enumerate(elems):
                eid = room_id + 10 + e_idx
                lines.append(f"#{eid}={cls}('0Lst000000000002{guid_num:06d}',$,'{name}',$,$,$,$,$,$);")
                refs.append(f"#{eid}")
            lines.append(
                f"#{rel_id}=IFCRELCONTAINEDINSPATIALSTRUCTURE('0Lst000000000003{r_idx:06d}',$,$,$,({','.join(refs)}),#{room_id});"
            )
        lines.extend(["ENDSEC;", "END-ISO-10303-21;", ""])
        return "\n".join(lines).encode("utf-8")

    # Rooms 0 & 1: replace one IfcWall with a DIFFERENT IfcWall (different GUID -> -1 IFCWALL, +1 IFCWALL)
    # Rooms 2 & 3: add one IfcDoor (+1 IFCDOOR)
    before = make_ifc(0, [
        [(1, "IFCFURNITURE", "C"), (2, "IFCWALL", "W")],
        [(3, "IFCFURNITURE", "C"), (4, "IFCWALL", "W")],
        [(5, "IFCFURNITURE", "C")],
        [(6, "IFCFURNITURE", "C")],
    ])
    after = make_ifc(5000, [
        [(1, "IFCFURNITURE", "C"), (102, "IFCWALL", "W")],
        [(3, "IFCFURNITURE", "C"), (104, "IFCWALL", "W")],
        [(5, "IFCFURNITURE", "C"), (201, "IFCDOOR", "D")],
        [(6, "IFCFURNITURE", "C"), (202, "IFCDOOR", "D")],
    ])
    left_path = tmp_path / "list_before.ifc"
    right_path = tmp_path / "list_after.ifc"
    left_path.write_bytes(before)
    right_path.write_bytes(after)

    with slopifc.open_for_edit(left_path) as left, slopifc.open_for_edit(right_path) as right:
        with left.acquire_view("current") as lv, right.acquire_view("current") as rv:
            with slopifc.compare(lv, rv, group="same_change") as report:
                rel_groups = [
                    g for g in report.groups
                    if g["type"] == "IFCRELCONTAINEDINSPATIALSTRUCTURE"
                    and (g.get("attribute") or {}).get("name") == "RelatedElements"
                ]
                assert len(rel_groups) == 2
                deltas = {
                    (
                        tuple((x["item"], x["count"]) for x in g["delta"]["removed"]),
                        tuple((x["item"], x["count"]) for x in g["delta"]["added"]),
                    ): g["count"]
                    for g in rel_groups
                }
                assert deltas == {
                    ((("IFCWALL", 1),), (("IFCWALL", 1),)): 2,
                    ((), (("IFCDOOR", 1),)): 2,
                }


def test_properties_and_large_scale_in_core_grouping(tmp_path: Path) -> None:
    """Hundreds of repeated property and attribute changes collapse into a few groups in core memory."""
    n_products = 1000
    model = slopifc.create("IFC4")
    try:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "0"}).created_ids.bootstrap
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            wall_ids = [
                tx.create_typed("IfcWall", [guid(), None, "Wall", None, None, None, None, None, None])
                for _ in range(n_products)
            ]
            prop_id = tx.create_typed("IfcPropertySingleValue", ["FireRating", None, slopifc.TypedValue("IfcLabel", ("EI60",)), None])
            pset = tx.create_typed(
                "IfcPropertySet",
                [guid(), None, "Pset_WallCommon", None, [Ref(prop_id)]],
            )
            tx.create_typed("IfcRelDefinesByProperties", [guid(), None, None, None, [Ref(w) for w in wall_ids], Ref(pset)])
        saved = tmp_path / "large.ifc"
        model.save(saved)

        with model.transaction() as tx:
            tx.stage_attributes([(w, 2, "Wall B") for w in wall_ids])
            # Also change FireRating on the shared pset (affects all 1000 walls)
            tx.stage_attributes([(prop_id, 2, slopifc.TypedValue("IfcLabel", ("EI90",)))])

        with model.compare("saved", "current", group="same_change") as report:
            assert report.summary["status"] == "complete"
            assert report.summary["counts"]["products"]["changed"] == n_products
            # 2000 product entries + 1 pset entry collapse into 3 groups (sorted by count descending)!
            assert report.groups is not None
            assert len(report.groups) == 3
            assert report.groups[0]["count"] == n_products
            assert report.groups[1]["count"] == n_products
            assert report.groups[2]["count"] == 1
            prop_group = next(g for g in report.groups if g["category"] == "property")
            assert prop_group["count"] == n_products
            assert prop_group["field"]["key"] == "Pset_WallCommon.FireRating"
            assert prop_group["before"]["value"] == "EI60"
            assert prop_group["after"]["value"] == "EI90"
            assert len(prop_group["products"]) == n_products
    finally:
        model.close()


def test_invalid_group_option_and_identical_files(tmp_path: Path) -> None:
    """Unknown group mode raises IfcEditError; identical models report 0 groups."""
    model = slopifc.create("IFC4")
    try:
        model.bootstrap("P")
        with pytest.raises(slopifc.IfcEditError):
            model.compare("current", "current", group="invalid_mode")
        with model.compare("current", "current", group="same_change") as empty:
            assert empty.summary["group"] == "same_change"
            assert empty.summary["counts"]["groups"] == 0
            assert empty.groups == []
            page = empty.page("groups")
            assert page["rows"] == []
            assert page["total"] == 0
            assert page["next"] is None
    finally:
        model.close()
