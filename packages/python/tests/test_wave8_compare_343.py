"""Tests for in-core comparison change grouping (issue #343)."""

from __future__ import annotations

from itertools import product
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


@pytest.mark.parametrize("cap", [1, 4096])
@pytest.mark.parametrize("change", ["remove", "add", "reorder"])
def test_nested_material_layer_list_groups(tmp_path: Path, cap: int, change: str) -> None:
    """Group by the changed layers and structural path, independent of local IDs."""
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        edits = []
        relations = []
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            # The first two edits are equivalent. The third changes a different
            # material and the fourth reaches the list through a layer set usage.
            for keep, other, via_usage in [
                ("A", "X", False),
                ("A" if change == "reorder" else "B", "X", False),
                ("A", "Y", False),
                ("A", "X", True),
            ]:
                wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
                first = new("IfcMaterialLayer", new("IfcMaterial", keep, None, None), 0.2, None, None, None, None, None)
                material = new("IfcMaterial", other, None, None)
                if change == "reorder":
                    # Different subtypes make the list itself the mismatch witness.
                    second = new("IfcMaterialLayerWithOffsets", material, 0.1, None, None, None, None, None, E("AXIS2"), [0.01])
                    before, after = [first, second], [second, first]
                else:
                    second = new("IfcMaterialLayer", material, 0.1, None, None, None, None, None)
                    before, after = [first, second], [first]
                    if change == "add":
                        before, after = after, before
                layers = new("IfcMaterialLayerSet", before, None, None)
                edits.append((layers.express_id, 0, after))
                target = new("IfcMaterialLayerSetUsage", layers, E("AXIS2"), E("POSITIVE"), 0.0, None) if via_usage else layers
                rel = new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall], target)
                relations.append(str(rel.express_id))
        model.save(tmp_path / "layers.ifc")
        with model.transaction() as tx:
            tx.stage_attributes(edits)

        with model.compare("saved", "current", group="same_change", limits={"preview_bytes": cap}) as report:
            assert report.summary["status"] == "complete"
            entries = report.page(section="entity")["rows"]
            assert len(entries) == 4
            assert all(e["before"]["kind"] == e["after"]["kind"] == "list" for e in entries)
            groups = [g for g in report.groups if g["category"] == "entity"]
            assert sorted(g["count"] for g in groups) == [1, 1, 2]
            assert set(groups[0]["products"]) == set(relations[:2])
            for group in groups:
                if change == "reorder":
                    assert "delta" not in group
                    assert group["before"]["kind"] == group["after"]["kind"] == "list"
                else:
                    side, empty = ("removed", "added") if change == "remove" else ("added", "removed")
                    assert group["delta"][empty] == []
                    item, = group["delta"][side]
                    assert item["count"] == 1
                    assert item["item"].startswith("IFCMATERIALLAYER sha256:")


@pytest.mark.parametrize("cap", [1, 4096])
@pytest.mark.parametrize("categories", [
    None, ["attributes"], ["attributes", "relationships"], ["attributes", "properties"],
    ["attributes", "placement"], ["attributes", "representation"],
])
@pytest.mark.parametrize("unordered", [False, True], ids=["layers", "constituents"])
def test_material_groups_ignore_first_mismatch(tmp_path: Path, cap: int, categories, unordered: bool) -> None:
    """The same edit can have a list, reference, or scalar as its entry witness."""
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        edits = []
        expected = {}
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            def case(key, before, after, variant=False):
                wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
                members = {}
                for name in dict.fromkeys(before + after):
                    material = new("IfcMaterial", name, None, None)
                    if unordered:
                        category = ("Plastic" if variant else "Steel") if name == "X" else None
                        members[name] = new("IfcMaterialConstituent", name, None, material, None, category)
                    else:
                        thickness = (0.5 if variant else 0.1) if name == "X" else 0.2
                        members[name] = new("IfcMaterialLayer", material, thickness, None, None, None, None, None)
                values = [members[n] for n in before] or None
                if unordered:
                    target = new("IfcMaterialConstituentSet", None, None, values)
                else:
                    target = new("IfcMaterialLayerSet", values, None, None)
                edits.append((target.express_id, 2 if unordered else 0, [members[n] for n in after] or None))
                rel = new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall], target)
                if key is not None:
                    expected.setdefault(key, set()).add(str(rel.express_id))

            for keep, pos in [("A", 0), ("B", 0), ("AB", 1), ("A", 1)]:
                with_x = keep[:pos] + "X" + keep[pos:]
                case("remove", with_x, keep)
                case("add", keep, with_x)
                case("replace", with_x, with_x.replace("X", "Y"))
                case("reverse", with_x.replace("X", "Y"), with_x)
            # The same name witness can hide a different thickness or category.
            case("remove_variant", "XA", "A", True)
            case("add_variant", "A", "XA", True)
            case("replace_variant", "XA", "YA", True)
            case("reverse_variant", "YA", "XA", True)
            if unordered:
                case(None, "AX", "XA")  # A SET permutation is unchanged.
                case("add", "", "X")
                case("remove", "X", "")
                case("replace", "AX", "YA")
                case("replace_variant", "AX", "AY", True)
            else:
                # Each reorder first compares A with X. Both the full member
                # context and the order beyond that witness must discriminate.
                case("swap", "AXB", "XAB")
                case("swap", "AXB", "XAB")
                case("rotate", "AXB", "XBA")
                case("swap_variant", "AXB", "XAB", True)
        model.save(tmp_path / "positions.ifc")
        with model.transaction() as tx:
            tx.stage_attributes(edits)

        options = dict(categories=categories, limits={"preview_bytes": cap})
        with (
            model.compare("saved", "current", **options) as plain,
            model.compare("saved", "current", group="same_change", **options) as report,
            model.compare("saved", "current", group="same_change", fast_path_off=True, **options) as full,
        ):
            assert report.summary["status"] == "complete"
            assert report.groups == full.groups
            entries = report.page(section="entity")["rows"]
            assert len(entries) == sum(map(len, expected.values()))
            assert entries == plain.page(section="entity")["rows"]
            if categories is not None and not {"placement", "representation"}.intersection(categories):
                assert {e["before"]["kind"] for e in entries} == {"ref"}
            else:
                assert {"string", "list"} <= {e["before"]["kind"] for e in entries}
            for entry in entries:
                src = entry["source"]
                for side, key in [("from", "before"), ("to", "after")]:
                    raw = report.value(side, int(src[side]), src["attribute"])
                    assert raw[:cap].decode() == entry[key]["step"]
                    assert report.value(side, int(src[side]), src["attribute"], offset=1) == raw[1:]

            groups = [g for g in report.groups if g["category"] == "entity"]
            by_ids = {frozenset(g["products"]): g for g in groups}
            assert len(groups) == len(by_ids) == len(expected)

            def group(key):
                g = by_ids[frozenset(expected[key])]
                assert g["count"] == len(expected[key])
                return g

            member_type = "IFCMATERIALCONSTITUENT" if unordered else "IFCMATERIALLAYER"
            for suffix in ("", "_variant"):
                removed = group("remove" + suffix)["delta"]
                added = group("add" + suffix)["delta"]
                replaced = group("replace" + suffix)["delta"]
                reverse = group("reverse" + suffix)["delta"]
                assert removed["added"] == added["removed"] == []
                assert removed["removed"] == added["added"] == replaced["removed"]
                assert reverse == {"added": replaced["removed"], "removed": replaced["added"]}
                item, = removed["removed"]
                assert item["count"] == 1 and item["item"].startswith(member_type + " sha256:")
                assert len(replaced["added"]) == 1 and replaced["added"] != replaced["removed"]
            assert group("remove")["delta"] != group("remove_variant")["delta"]
            assert group("replace")["delta"]["added"] == group("replace_variant")["delta"]["added"]
            if not unordered:
                for key in ("swap", "rotate", "swap_variant"):
                    g = group(key)
                    assert "delta" not in g
                    assert g["before"]["kind"] == g["after"]["kind"] == "list"


@pytest.mark.parametrize("cap", [1, 4096])
@pytest.mark.parametrize("categories", [None, ["attributes"]])
def test_exact_aggregate_and_typed_witnesses(tmp_path: Path, cap: int, categories) -> None:
    """Property definitions stay exact, including edits inside a geometric member."""
    with slopifc.create("IFC4") as model:
        context = Ref(model.bootstrap("P").created_ids.bootstrap.body_context)
        edits = []
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            def shape(point):
                return new("IfcShapeRepresentation", context, "Body", "Point", [point])

            def label(value):
                return slopifc.TypedValue("IfcLabel", (value,))

            for keep, value in [(1.0, "Y"), (2.0, "Z")]:
                first = shape(new("IfcCartesianPoint", [keep, 0.0, 0.0]))
                point = new("IfcCartesianPoint", [3.0, 0.0, 0.0])
                aspect = new("IfcShapeAspect", [first, shape(point)], None, None, True, None)
                new("IfcDoorPanelProperties", slopifc.generate_global_id(), None, "Panel", None,
                    None, E("FIXEDPANEL"), None, E("LEFT"), aspect)
                edits.append((point.express_id, 0, [3.000001, 0.0, 0.0]))

                wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
                metric = new("IfcMetric", "Metric", None, E("HARD"), None, None, None, None,
                             E("EQUALTO"), None, label("X"), None)
                new("IfcRelAssociatesConstraint", slopifc.generate_global_id(), None, None, None, [wall], None, metric)
                edits.append((metric.express_id, 9, label(value)))
        model.save(tmp_path / "witnesses.ifc")
        with model.transaction() as tx:
            tx.stage_attributes(edits)

        options = dict(categories=categories, limits={"preview_bytes": cap}, geometry_tolerance_metres=1e-4)
        with (
            model.compare("saved", "current", **options) as plain,
            model.compare("saved", "current", group="same_change", **options) as report,
            model.compare("saved", "current", group="same_change", fast_path_off=True, **options) as full,
        ):
            assert report.summary["status"] == "complete"
            assert report.groups == full.groups
            assert report.page(section="entity")["rows"] == plain.page(section="entity")["rows"]
            panel, = [g for g in report.groups if g["type"] == "IFCDOORPANELPROPERTIES"]
            assert panel["count"] == 2
            for side in ["removed", "added"]:
                item, = panel["delta"][side]
                assert item["item"].startswith("IFCSHAPEREPRESENTATION sha256:")
            assert panel["delta"]["removed"] != panel["delta"]["added"]
            metrics = [g for g in report.groups if g["type"] == "IFCRELASSOCIATESCONSTRAINT"]
            assert len(metrics) == 2
            for metric in metrics:
                assert "delta" not in metric
                assert metric["before"]["kind"] == metric["after"]["kind"] == ("typed" if categories is None else "ref")


@pytest.mark.parametrize("cap", [1, 4096])
@pytest.mark.parametrize("categories", [["attributes"], ["attributes", "relationships"]])
@pytest.mark.parametrize("limit,amount,proved", [
    ("tolerance_visits", 5, 1),
    ("tolerance_payload_bytes", 120, 1),
    ("tolerance_visits", 1, 0),
])
def test_group_descent_exhaustion(tmp_path: Path, cap: int, categories, limit: str, amount: int, proved: int) -> None:
    """The edit crossing the limit and all later unverified edits are unresolved."""
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        edits = []
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            for _ in range(3):
                wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
                a, x = [new("IfcMaterialLayer", new("IfcMaterial", name, None, None), 0.1,
                            None, None, None, None, None) for name in "AX"]
                layers = new("IfcMaterialLayerSet", [a, x], None, None)
                new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall], layers)
                edits.append((layers.express_id, 0, [a]))
        model.save(tmp_path / "budget.ifc")
        with model.transaction() as tx:
            tx.stage_attributes(edits)

        options = dict(categories=categories, limits={limit: amount, "preview_bytes": cap})
        with (
            model.compare("saved", "current", **options) as plain,
            model.compare("saved", "current", group="same_change", **options) as report,
            model.compare("saved", "current", group="same_change", fast_path_off=True, **options) as full,
        ):
            assert plain.summary["status"] == "complete"
            assert plain.summary["execution"]["descent_visits"] == 0
            assert report.groups == full.groups
            assert report.summary["coverage"] == full.summary["coverage"]
            assert report.summary["status"] == full.summary["status"] == "partial"
            execution = report.summary["execution"]
            assert execution["tolerance_exhausted"]
            assert execution["unverified_scopes"] == 3 - proved
            for category in categories:
                assert report.summary["coverage"][category] == {
                    "state": "partial", "reason": limit, "unresolved": 3 - proved,
                }
            unresolved, = [g for g in report.groups if g["category"] == "unresolved"]
            assert unresolved["kind"] == "tolerance_unresolved" and unresolved["count"] == 3 - proved
            groups = [g for g in report.groups if g["category"] == "entity"]
            assert len(groups) == proved
            if proved:
                assert groups[0]["count"] == 1
                assert groups[0]["delta"]["removed"][0]["item"].startswith("IFCMATERIALLAYER sha256:")


@pytest.mark.parametrize("width", [1, 10_000])
def test_layer_descent_stops_at_allowance(tmp_path: Path, width: int) -> None:
    """Neither the end of the list nor a later attribute can prove an edit after cutoff."""
    path = tmp_path / "layers.ifc"
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            def layer(material):
                return new("IfcMaterialLayer", material, 0.1, None, None, None, None, None)

            wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
            material = new("IfcMaterial", "A", None, None)
            keep = [layer(material) for _ in range(width)]
            extra = layer(new("IfcMaterial", "X", None, None))
            before = new("IfcMaterialLayerSet", [*keep, extra], None, None)
            late = new("IfcMaterialLayerSet", keep, None, None)
            early = new("IfcMaterialLayerSet", [extra, *keep], None, None)
            rel = new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall], before)
        model.save(path)

    modes = [(["attributes"], "same_change"), (None, "same_change"), (None, None)]
    budgets = [("tolerance_visits", 3), ("tolerance_payload_bytes", 80)]
    with slopifc.open_for_edit(path) as model:
        for target in (late, early):
            model.commit([(rel.express_id, 5, target)])
            for cap, (limit, amount), (categories, group) in product((1, 4096), budgets, modes):
                limits = {limit: amount, "preview_bytes": cap}
                options = dict(categories=categories, group=group, limits=limits)
                with model.compare(**options) as fast, model.compare(fast_path_off=True, **options) as full:
                    assert fast.fast_path and not full.fast_path
                    assert fast.content_summary_bytes == full.content_summary_bytes
                    assert fast.groups == full.groups
                    for report in (fast, full):
                        assert report.summary["status"] == "partial"
                        assert report.summary["coverage"]["attributes"] == {
                            "state": "partial", "reason": limit, "unresolved": 1,
                        }
                        execution = report.summary["execution"]
                        assert execution["tolerance_exhausted"] and execution["unverified_scopes"] == 1
                        assert execution["descent_visits"] == 3
                        assert execution["tolerance_payload_bytes"] <= 80
                        assert not report.page(section="entity")["rows"]
                        if group:
                            unresolved, = [g for g in report.groups if g["category"] == "unresolved"]
                            assert unresolved["kind"] == "tolerance_unresolved"

            # The final permitted visit can still prove a removal or a first-member edit.
            visits = width + 3 if target == late else 8
            with model.compare(categories=["attributes"], group="same_change", limits={"tolerance_visits": visits}) as exact:
                assert exact.summary["status"] == "complete"
                assert exact.summary["execution"]["descent_visits"] == visits
                assert not exact.summary["execution"]["tolerance_exhausted"]
                assert exact.groups[0]["kind"] == "attribute_changed"


def test_layer_grouping_respects_descent_limits_and_tolerance(tmp_path: Path) -> None:
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        with model.transaction() as tx:
            def new(kind, *args):
                return Ref(tx.create_typed(kind, args))

            wall = new("IfcWall", slopifc.generate_global_id(), None, "Wall", None, None, None, None, None, None)
            material = new("IfcMaterial", "X", None, None)
            layer = new("IfcMaterialLayer", material, 0.1, None, None, None, None, None)
            layers = new("IfcMaterialLayerSet", [layer], None, None)
            new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall], layers)
        model.save(tmp_path / "tolerance.ifc")
        with model.transaction() as tx:
            tx.stage_attributes([(layer.express_id, 1, 0.100001)])

        with model.compare("saved", "current", group="same_change", geometry_tolerance_metres=1e-4) as report:
            assert report.summary["status"] == "complete"
            assert not any(g["category"] == "entity" for g in report.groups)
        with model.compare("saved", "current", group="same_change", geometry_tolerance_metres=0) as report:
            group, = [g for g in report.groups if g["category"] == "entity"]
            assert group["delta"]["removed"] != group["delta"]["added"]
        with model.compare("saved", "current", group="same_change", limits={"tolerance_visits": 1}) as report:
            assert report.summary["coverage"]["attributes"]["reason"] == "tolerance_visits"
            assert not any(g["category"] == "entity" for g in report.groups)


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


def test_review_356_regressions_truncation_bounded_list_provenance_duplicates_work(tmp_path: Path) -> None:
    """Regression coverage for all 5 Round-1 review findings on PR #356."""
    head = (
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n"
        "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n"
        "#1=IFCPROJECT('0Cmp000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#5));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCDIRECTION((0.,0.,1.));\n"
    )
    tail = "ENDSEC;\nEND-ISO-10303-21;\n"

    def g(i: int) -> str:
        return f"0Cmp{i:018d}"

    def wall(i: int, name: str = "Wall", kind: str = "IFCWALL", placement: str = "$", shape: str = "$", guid: str | None = None) -> str:
        return f"#{i}={kind}('{guid or g(i)}',$,'{name}',$,$,{placement},{shape},$,$);\n"

    def run_cmp(tag: str, a_rows: str, b_rows: str, category: str, **limits):
        a_path = tmp_path / f"{tag}_a.ifc"
        b_path = tmp_path / f"{tag}_b.ifc"
        a_path.write_bytes((head + a_rows + tail).encode("utf-8"))
        b_path.write_bytes((head + b_rows + tail).encode("utf-8"))
        with slopifc.open_for_edit(a_path) as l, slopifc.open_for_edit(b_path) as r:
            with l.acquire_view("current") as lv, r.acquire_view("current") as rv:
                with slopifc.compare(lv, rv, group="same_change", categories=[category], limits=limits) as rep:
                    return rep.summary["status"], rep.groups

    # 1a. Property truncation (preview_bytes=1) must not merge F30->F60 and F30->F90.
    def prop_rows(vals: list[str], wrapper: str = "IFCLABEL") -> str:
        out = ""
        for idx, v in enumerate(vals, 1):
            k = 10 * idx
            out += (
                wall(k)
                + f"#{k+1}=IFCPROPERTYSINGLEVALUE('FireRating',$,{wrapper}('{v}'),$);\n"
                + f"#{k+2}=IFCPROPERTYSET('{g(k+2)}',$,'Pset_WallCommon',$,(#{k+1}));\n"
                + f"#{k+3}=IFCRELDEFINESBYPROPERTIES('{g(k+3)}',$,$,$,(#{k}),#{k+2});\n"
            )
        return out

    st, grps = run_cmp("rating_p1", prop_rows(["F30", "F30"]), prop_rows(["F60", "F90"]), "properties", preview_bytes=1)
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # 1b. Long IfcText > 4096 bytes differing only in the final character stays split under defaults.
    st, grps = run_cmp("long_text", prop_rows(["F30", "F30"], "IFCTEXT"), prop_rows(["Z" * 4096 + "X", "Z" * 4096 + "Y"], "IFCTEXT"), "properties")
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # 1c. Placement truncation (preview_bytes=1) must not merge X=0->1 and X=0->2.
    def place_rows(vals: list[int]) -> str:
        out = ""
        for idx, v in enumerate(vals, 1):
            k = 10 * idx
            out += (
                wall(k, placement=f"#{k+1}")
                + f"#{k+1}=IFCLOCALPLACEMENT($,#{k+2});\n"
                + f"#{k+2}=IFCAXIS2PLACEMENT3D(#{k+3},$,$);\n"
                + f"#{k+3}=IFCCARTESIANPOINT(({v}.,0.,0.));\n"
            )
        return out

    st, grps = run_cmp("place_p1", place_rows([0, 0]), place_rows([1, 2]), "placement", preview_bytes=1)
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # 1d. Class change Wall->Door vs Wall->Slab with preview_bytes=3 stays split.
    st, grps = run_cmp("type_p3", wall(10) + wall(20), wall(10, kind="IFCDOOR") + wall(20, kind="IFCSLAB"), "attributes", preview_bytes=3)
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # 2. IfcPropertyBoundedValue lower-bound changes stay distinct and display changed bounds.
    def multi_prop(vals: list[str], kind: str) -> str:
        out = ""
        for idx, v in enumerate(vals, 1):
            k = 10 * idx
            out += (
                wall(k)
                + f"#{k+1}={kind}('Data',$,{v},$);\n"
                + f"#{k+2}=IFCPROPERTYSET('{g(k+2)}',$,'Pset_Test',$,(#{k+1}));\n"
                + f"#{k+3}=IFCRELDEFINESBYPROPERTIES('{g(k+3)}',$,$,$,(#{k}),#{k+2});\n"
            )
        return out

    st, grps = run_cmp(
        "bounded",
        multi_prop(["IFCREAL(100.),IFCREAL(1.),$"] * 2, "IFCPROPERTYBOUNDEDVALUE"),
        multi_prop(["IFCREAL(100.),IFCREAL(2.),$", "IFCREAL(100.),IFCREAL(3.),$"], "IFCPROPERTYBOUNDEDVALUE"),
        "properties",
    )
    assert st == "complete" and len(grps) == 2
    after_steps = {q["after"]["step"] for q in grps}
    assert any("LowerBoundValue=IFCREAL(2.)" in s for s in after_steps)
    assert any("LowerBoundValue=IFCREAL(3.)" in s for s in after_steps)

    # 3. IfcPropertyListValue multiset delta collapses [A, X]->[A] and [B, X]->[B] into 1 group of 2.
    st, grps = run_cmp(
        "prop_list",
        multi_prop(["(IFCLABEL('A'),IFCLABEL('X'))", "(IFCLABEL('B'),IFCLABEL('X'))"], "IFCPROPERTYLISTVALUE"),
        multi_prop(["(IFCLABEL('A'))", "(IFCLABEL('B'))"], "IFCPROPERTYLISTVALUE"),
        "properties",
    )
    assert st == "complete" and len(grps) == 1
    assert grps[0]["count"] == 2 and grps[0]["products"] == ["10", "20"]
    assert grps[0]["delta"] == {"removed": [{"item": "IFCLABEL('X')", "count": 1}], "added": []}

    # 4a. Provenance groups report affected product IDs split by entity class.
    def owner_rows(ts: int) -> str:
        return (
            "#40=IFCPERSON($,'Boss',$,$,$,$,$,$);\n"
            "#41=IFCORGANIZATION($,'Org',$,$,$);\n"
            "#42=IFCPERSONANDORGANIZATION(#40,#41,$);\n"
            "#43=IFCAPPLICATION(#41,'1','MyApp','app');\n"
            f"#44=IFCOWNERHISTORY(#42,#43,$,.MODIFIED.,{ts},#42,#43,100);\n"
            + (wall(10) + wall(20) + wall(30, kind="IFCSLAB")).replace(",$,'Wall'", ",#44,'Wall'")
        )

    st, grps = run_cmp("history", owner_rows(123), owner_rows(456), "provenance")
    assert st == "complete" and len(grps) == 2
    by_type = {q["type"]: q for q in grps}
    assert by_type["IFCWALL"]["count"] == 2 and by_type["IFCWALL"]["products"] == ["10", "20"]
    assert by_type["IFCSLAB"]["count"] == 1 and by_type["IFCSLAB"]["products"] == ["30"]

    # 4b. Duplicate-GUID unresolved incidents stay separate by class & incident with count == len(products).
    st, grps = run_cmp(
        "duplicate",
        wall(10) + wall(20, guid=g(10)) + wall(30, kind="IFCSLAB") + wall(40, kind="IFCSLAB", guid=g(30)),
        "",
        "attributes",
    )
    assert st == "complete" and len(grps) == 2
    dup_by_type = {q["type"]: q for q in grps}
    assert dup_by_type["IFCWALL"]["count"] == 2 and dup_by_type["IFCWALL"]["products"] == ["10", "20"]
    assert dup_by_type["IFCSLAB"]["count"] == 2 and dup_by_type["IFCSLAB"]["products"] == ["30", "40"]

    # 5. Work exhaustion while computing list delta never emits a malformed raw-ID attribute_changed group.
    pset_vals = (
        "#100=IFCPROPERTYSINGLEVALUE('A100',$,IFCLABEL('Foo'),$);\n"
        "#101=IFCPROPERTYSINGLEVALUE('A101',$,IFCLABEL('Foo'),$);\n"
    )
    st16, grps16 = run_cmp(
        "work16",
        pset_vals + f"#10=IFCPROPERTYSET('{g(10)}',$,'P',$,(#100,#101));\n",
        pset_vals + f"#10=IFCPROPERTYSET('{g(10)}',$,'P',$,(#100));\n",
        "attributes",
        work=16,
    )
    assert st16 == "partial"
    assert all(
        not (q["kind"] == "attribute_changed" and (q.get("attribute") or {}).get("name") == "HasProperties" and q.get("delta") is None)
        for q in grps16
    )
    st19, grps19 = run_cmp(
        "work19",
        pset_vals + f"#10=IFCPROPERTYSET('{g(10)}',$,'P',$,(#100,#101));\n",
        pset_vals + f"#10=IFCPROPERTYSET('{g(10)}',$,'P',$,(#100));\n",
        "attributes",
        work=19,
    )
    assert st19 == "complete" and len(grps19) == 1 and grps19[0]["delta"] is not None

    # 6. Round-2 regressions: stable Unit / EnumerationReference / subtype on list properties
    #    and preview_bytes-independent canonical numeric list multiplicity & ordering.
    def list_prop_models(kind: str, vals: list[str], refs: tuple[str, str], extra: str = "") -> str:
        return extra + "".join(
            wall(k)
            + f"#{k+1}=IFCPROPERTY{kind}('Data',$,({v}),{ref});\n"
            + f"#{k+2}=IFCPROPERTYSET('{g(k+2)}',$,'Pset_Test',$,(#{k+1}));\n"
            + f"#{k+3}=IFCRELDEFINESBYPROPERTIES('{g(k+3)}',$,$,$,(#{k}),#{k+2});\n"
            for k, v, ref in zip([10, 20], vals, refs)
        )

    units = (
        "#100=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#101=IFCSIUNIT(*,.LENGTHUNIT.,.CENTI.,.METRE.);\n"
    )
    enums = (
        "#100=IFCPROPERTYENUMERATION('Colors',(IFCLABEL('A'),IFCLABEL('X')),$);\n"
        "#101=IFCPROPERTYENUMERATION('Sizes',(IFCLABEL('A'),IFCLABEL('X')),$);\n"
    )
    # Same Unit -> 1 group of 2; different Unit (mm vs cm) -> 2 groups of 1
    st, grps = run_cmp(
        "unit_same",
        list_prop_models("LISTVALUE", ["IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(9.)"] * 2, ("#100", "#100"), units),
        list_prop_models("LISTVALUE", ["IFCLENGTHMEASURE(1.)"] * 2, ("#100", "#100"), units),
        "properties",
    )
    assert st == "complete" and len(grps) == 1 and grps[0]["count"] == 2
    st, grps = run_cmp(
        "unit_diff",
        list_prop_models("LISTVALUE", ["IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(9.)"] * 2, ("#100", "#101"), units),
        list_prop_models("LISTVALUE", ["IFCLENGTHMEASURE(1.)"] * 2, ("#100", "#101"), units),
        "properties",
    )
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # Same EnumerationReference -> 1 group of 2; Colors vs Sizes -> 2 groups of 1
    st, grps = run_cmp(
        "enum_same",
        list_prop_models("ENUMERATEDVALUE", ["IFCLABEL('A'),IFCLABEL('X')"] * 2, ("#100", "#100"), enums),
        list_prop_models("ENUMERATEDVALUE", ["IFCLABEL('A')"] * 2, ("#100", "#100"), enums),
        "properties",
    )
    assert st == "complete" and len(grps) == 1 and grps[0]["count"] == 2
    st, grps = run_cmp(
        "enum_diff",
        list_prop_models("ENUMERATEDVALUE", ["IFCLABEL('A'),IFCLABEL('X')"] * 2, ("#100", "#101"), enums),
        list_prop_models("ENUMERATEDVALUE", ["IFCLABEL('A')"] * 2, ("#100", "#101"), enums),
        "properties",
    )
    assert st == "complete" and len(grps) == 2 and all(q["count"] == 1 for q in grps)

    # Numeric spelling variants [1., 1.0] vs [1., 1.] and [2.5, 2.E0] vs [2.5, 2.] stay 1 group at both preview_bytes=1 and 4096
    for cap in (1, 4096):
        st, grps = run_cmp(
            f"mult_{cap}",
            list_prop_models("LISTVALUE", ["IFCREAL(7.),IFCREAL(1.),IFCREAL(1.0)", "IFCREAL(7.),IFCREAL(1.),IFCREAL(1.)"], ("$", "$")),
            list_prop_models("LISTVALUE", ["IFCREAL(7.)"] * 2, ("$", "$")),
            "properties",
            preview_bytes=cap,
        )
        assert st == "complete" and len(grps) == 1 and grps[0]["count"] == 2 and grps[0]["delta"]["removed"][0]["count"] == 2
        st, grps = run_cmp(
            f"ord_{cap}",
            list_prop_models("LISTVALUE", ["IFCREAL(7.),IFCREAL(2.5),IFCREAL(2.E0)", "IFCREAL(7.),IFCREAL(2.5),IFCREAL(2.)"], ("$", "$")),
            list_prop_models("LISTVALUE", ["IFCREAL(7.)"] * 2, ("$", "$")),
            "properties",
            preview_bytes=cap,
        )
        assert st == "complete" and len(grps) == 1 and grps[0]["count"] == 2 and len(grps[0]["delta"]["removed"]) == 2
