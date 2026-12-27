"""Product attribution for space boundaries and connected ports (#152)."""

import pytest

import slopifc
from slopifc import Enumeration as E, Ref


def _file(records, schema="IFC4"):
    return f"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('membership.ifc','2026-01-01T00:00:00',(''),(''),'','','');
FILE_SCHEMA(('{schema}'));
ENDSEC;
DATA;
{records}
ENDSEC;
END-ISO-10303-21;
""".encode()


def _compare(model, **options):
    options.setdefault("categories", ["attributes", "relationships"])
    with model.compare(**options) as auto, model.compare(fast_path_off=True, **options) as full:
        assert auto.content_summary_bytes == full.content_summary_bytes
        assert auto.page("products") == full.page("products")
        assert auto.page("entries") == full.page("entries")
        assert auto.groups == full.groups
        rows = auto.page("entries")["rows"]
        for product in auto.page("products")["rows"]:
            key = product["key"]
            assert auto.page(product=key)["rows"] == [row for row in rows if key in row["products"]]
        return auto.summary, rows


def _members(rows):
    return {row["from"]["id"]: row for row in rows if row["kind"] == "membership_changed"}


@pytest.mark.parametrize("schema,level,extra", [
    ("IFC2X3", "", ""),
    ("IFC4", "", ""),
    ("IFC4", "1STLEVEL", ",$"),
    ("IFC4", "2NDLEVEL", ",$,$"),
])
def test_boundary_both_directions_and_optional_element(schema, level, extra):
    wall_tail = "$" if schema == "IFC2X3" else "$,$"
    records = f"""#1=IFCSPACE('0000000000000000000001',$,'Room',$,$,$,$,$,.ELEMENT.,$,$);
#2=IFCWALL('0000000000000000000002',$,'A',$,$,$,$,{wall_tail});
#3=IFCWALL('0000000000000000000003',$,'B',$,$,$,$,{wall_tail});
#4=IFCRELSPACEBOUNDARY{level}('0000000000000000000004',$,$,$,#1,#2,$,.PHYSICAL.,.INTERNAL.{extra});"""
    with slopifc.open_for_edit_bytes(_file(records, schema)) as model:
        model.commit([(4, 5, Ref(3))])
        summary, rows = _compare(model, group="same_change")
        assert summary["execution"]["fast_path"]
        assert summary["counts"]["products"]["changed"] == 3
        assert rows[0]["kind"] == "attribute_changed" and rows[0]["products"] == []
        changes = _members(rows)
        assert {k: e["role"] for k, e in changes.items()} == {
            "1": "BoundaryElements", "2": "BoundedSpaces", "3": "BoundedSpaces",
        }
        assert [loc["id"] for loc in changes["1"]["locators"]] == ["2", "3"]
        # IFC2X3 permits omission only for non-physical boundaries.
        if schema != "IFC2X3":
            return
        for classification in ("VIRTUAL", "NOTDEFINED"):
            model.commit([(4, 5, None), (4, 7, E(classification))])
            summary, rows = _compare(model, categories=["relationships"])
            assert _members(rows).keys() == {"1", "2"}
            assert summary["coverage"]["relationships"]["state"] == "complete"
            assert _members(rows)["1"]["after"]["value"] == ""


def test_ifc2x3_missing_physical_element_is_unresolved_even_after_repair():
    records = """#1=IFCSPACE('0000000000000000000001',$,'Room',$,$,$,$,$,.ELEMENT.,.INTERNAL.,$);
#2=IFCWALL('0000000000000000000002',$,'Wall',$,$,$,$,$);
#3=IFCRELSPACEBOUNDARY('0000000000000000000003',$,$,$,#1,$,$,.PHYSICAL.,.INTERNAL.);"""

    def check(summary, rows):
        coverage = summary["coverage"]["relationships"]
        assert coverage["state"] == "partial" and coverage["reason"] == "boundary_endpoint"
        assert not _members(rows)
        assert {r["from"]["id"] for r in rows if r.get("role")} == {"1", "2"}

    with slopifc.open_for_edit_bytes(_file(records, "IFC2X3")) as model:
        model.commit([(3, 5, Ref(2))])
        for start, end in (("original", "current"), ("current", "original")):
            check(*_compare(model, from_=start, to=end, categories=["relationships"]))
    repaired = records.replace("#1,$,$,.PHYSICAL.", "#1,#2,$,.PHYSICAL.")
    with (
        slopifc.open_for_edit_bytes(_file(records, "IFC2X3")) as bad,
        slopifc.open_for_edit_bytes(_file(repaired, "IFC2X3")) as good,
        bad.acquire_view() as x,
        good.acquire_view() as y,
    ):
        for a, b in ((x, y), (y, x)):
            with slopifc.compare(a, b, categories=["relationships"]) as result:
                check(result.summary, result.page("entries")["rows"])


def test_boundary_payload_and_identity_are_not_membership():
    records = """#1=IFCSPACE('0000000000000000000001',$,'Room',$,$,$,$,$,.ELEMENT.,$,$);
#2=IFCWALL('0000000000000000000002',$,'Wall',$,$,$,$,$,$);
#3=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000003',$,$,$,#1,#2,$,.PHYSICAL.,.INTERNAL.,$,$);
#4=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000004',$,$,$,#9,#2,$,.PHYSICAL.,.INTERNAL.,$,$);
#5=IFCCONNECTIONSURFACEGEOMETRY(#6,$);
#6=IFCPLANE(#7);
#7=IFCAXIS2PLACEMENT3D(#8,$,$);
#8=IFCCARTESIANPOINT((0.,0.,0.));
#9=IFCSPACE('0000000000000000000009',$,'Other',$,$,$,$,$,.ELEMENT.,$,$);"""
    with slopifc.open_for_edit_bytes(_file(records)) as model:
        model.commit([(3, 6, Ref(5)), (3, 7, E("NOTDEFINED")), (3, 8, E("EXTERNAL")), (3, 10, Ref(4))])
        summary, rows = _compare(model)
        assert summary["counts"]["products"]["changed"] == 0
        assert [r["attribute"]["index"] for r in rows] == [6, 7, 8, 10]
        model.commit([(3, 0, "0000000000000000000013")])
        _, rows = _compare(model)
        assert any(r["kind"] == "identity_changed" and r["method"] == "owner_path" for r in rows)
        assert not _members(rows)


def _boundary_file(ends, *, space="IFCSPACE", schema="IFC4"):
    tail = ".ELEMENT.,$,$" if space == "IFCSPACE" else ".EXTERNAL."
    return _file(f"""#1={space}('0000000000000000000001',$,'Room',$,$,$,$,$,{tail});
#2=IFCWALL('0000000000000000000002',$,'A',$,$,$,$,$,$);
#3=IFCWALL('0000000000000000000003',$,'B',$,$,$,$,$,$);
#4=IFCRELSPACEBOUNDARY('0000000000000000000004',$,$,$,{ends},$,.PHYSICAL.,.INTERNAL.);
#5=IFCSPACE('0000000000000000000005',$,'Other',$,$,$,$,$,.ELEMENT.,$,$);
#6=IFCCARTESIANPOINT((0.,0.,0.));""", schema)


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
@pytest.mark.parametrize("element,classification", [
    ("IFCVIRTUALELEMENT", "PHYSICAL"), ("IFCVIRTUALELEMENT", "VIRTUAL"),
    ("IFCWALL", "VIRTUAL"), ("IFCOPENINGELEMENT", "VIRTUAL"),
])
def test_boundary_classification_constrains_endpoint(schema, element, classification):
    space_kind = ".INTERNAL." if schema == "IFC2X3" else "$"
    tail = "" if schema == "IFC2X3" or (schema == "IFC4" and element == "IFCVIRTUALELEMENT") else ",$"
    records = f"""#1=IFCSPACE('{1:022}',$,'Room',$,$,$,$,$,.ELEMENT.,{space_kind},$);
#2={element}('{2:022}',$,'Element',$,$,$,$,${tail});
#4=IFCRELSPACEBOUNDARY('{4:022}',$,$,$,#1,#2,$,.{classification}.,.INTERNAL.);"""
    with slopifc.open_for_edit_bytes(_file(records, schema)) as model:
        model.commit([(4, 7, E("NOTDEFINED"))])
        summary, rows = _compare(model, categories=["relationships"])
        assert not _members(rows)
        valid = classification == "VIRTUAL" and (
            element == "IFCVIRTUALELEMENT" or (element == "IFCOPENINGELEMENT" and schema != "IFC2X3")
        )
        coverage = summary["coverage"]["relationships"]
        assert coverage["state"] == ("complete" if valid else "partial")
        if not valid:
            assert coverage["reason"] == "boundary_endpoint"


@pytest.mark.parametrize("ends", [
    "#3,#2", "(#1,#3),#2", "#1,(#2,#3)", "#1,#6", "#1,#5", "#1,$", "$,#2", "#98,#99",
])
def test_repair_of_invalid_boundary_is_unresolved_in_both_directions(ends):
    with slopifc.open_for_edit_bytes(_boundary_file(ends)) as model:
        model.commit([(4, 4, Ref(1)), (4, 5, Ref(2))])
        summary, rows = _compare(model, group="same_change")
        assert summary["coverage"]["relationships"]["state"] == "partial"
        assert not _members(rows)
        assert any(r["from"]["id"] == "4" for r in rows)
        assert {r["from"]["id"] for r in rows if r.get("role")} == {"1", "2"}

    with (
        slopifc.open_for_edit_bytes(_boundary_file(ends)) as bad,
        slopifc.open_for_edit_bytes(_boundary_file("#1,#2")) as good,
        bad.acquire_view("current") as x,
        good.acquire_view("current") as y,
    ):
        for a, b in ((x, y), (y, x)):
            with slopifc.compare(a, b, categories=["relationships"]) as result:
                assert result.summary["coverage"]["relationships"]["state"] == "partial"
                assert result.summary["counts"]["products"]["changed"] == 0
                assert result.summary["counts"]["products"]["unresolved"] == 2


@pytest.mark.parametrize("ends", ["#1,#6", "#98,#99", "#1,#5"])
def test_invalid_base_boundary_qualifies_even_without_endpoint_edits(ends):
    with slopifc.open_for_edit_bytes(_boundary_file(ends)) as model:
        model.commit([(6, 0, [2., 0., 0.])])
        summary, rows = _compare(model, categories=["relationships"])
        assert summary["coverage"]["relationships"]["state"] == "partial"
        assert not _members(rows)
        assert all(row["from"]["id"] == "1" for row in rows)
        attrs, _ = _compare(model, categories=["attributes"])
        assert attrs["coverage"]["relationships"]["state"] == "not_requested"


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2"])
def test_external_spatial_element_is_a_valid_boundary_space(schema):
    data = _boundary_file("#1,#2", space="IFCEXTERNALSPATIALELEMENT", schema=schema)
    with slopifc.open_for_edit_bytes(data) as model:
        model.commit([(4, 5, Ref(3))])
        summary, rows = _compare(model)
        assert summary["coverage"]["relationships"]["state"] == "complete"
        assert _members(rows).keys() == {"1", "2", "3"}


def _pipes(schema="IFC4"):
    kind = "IFCFLOWSEGMENT" if schema == "IFC2X3" else "IFCPIPESEGMENT"
    tail = "$" if schema == "IFC2X3" else "$,.RIGIDSEGMENT."
    port_extra = "" if schema == "IFC2X3" else ",.PIPE.,.CHILLEDWATER."
    return "".join(
        f"#{n}={kind}('{n:022}',$,'{name}',$,$,$,$,{tail});\n"
        f"#{n+10}=IFCDISTRIBUTIONPORT('{n+10:022}',$,'End',$,$,$,$,.SOURCEANDSINK.{port_extra});\n"
        for n, name in enumerate("ABC", 1)
    )


def _owner(n, legacy=False):
    if legacy:
        return f"#{n+20}=IFCRELCONNECTSPORTTOELEMENT('{n+20:022}',$,$,$,#{n+10},#{n});\n"
    return f"#{n+20}=IFCRELNESTS('{n+20:022}',$,$,$,#{n},(#{n+10}));\n"


JOINT = "#30=IFCRELCONNECTSPORTS('0000000000000000000030',$,$,$,#11,#12,#3);\n"


@pytest.mark.parametrize("schema", ["IFC4", "IFC2X3"])
def test_joint_changes_owners_only_and_ignores_realizer(schema):
    owners = "".join(_owner(n, schema == "IFC2X3") for n in (3, 1, 2))
    with slopifc.open_for_edit_bytes(_file(JOINT + owners + _pipes(schema), schema)) as model:
        model.commit([(30, 5, Ref(13))])
        summary, rows = _compare(model, group="same_change")
        assert summary["counts"]["products"]["changed"] == 3
        assert rows[0]["from"]["type"] == "IFCRELCONNECTSPORTS" and not rows[0]["products"]
        members = _members(rows)
        assert members.keys() == {"1", "2", "3"}
        assert all(m["role"] == "PortConnections" for m in members.values())
        assert [(loc["side"], loc["id"]) for loc in members["1"]["locators"]] == [("from", "2"), ("to", "3")]
        assert not _members(_compare(model, categories=["attributes"])[1])
        model.commit([(30, 4, Ref(12)), (30, 5, Ref(11)), (30, 6, Ref(1))])
        _, rows = _compare(model)
        assert not _members(rows)
        model.commit([(30, 4, Ref(11)), (30, 5, Ref(12)), (30, 0, "0000000000000000000031")])
        _, rows = _compare(model)
        assert any(r["kind"] == "identity_changed" and r["method"] == "owner_path" for r in rows)
        assert not _members(rows)


def test_mixed_ownership_deduplicates_claims_but_counts_parallel_joints():
    duplicate = "#24=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000024',$,$,$,#11,#1);\n"
    parallel = JOINT.replace("30", "31")
    records = JOINT + _owner(2, True) + duplicate + _pipes() + _owner(1) + _owner(3) + parallel
    with slopifc.open_for_edit_bytes(_file(records)) as model:
        model.commit([(30, 0, "0000000000000000000040"), (30, 6, Ref(2))])
        _, rows = _compare(model)
        assert not _members(rows)
        model.commit([(30, 5, Ref(13))])
        _, rows = _compare(model, categories=["relationships"], group="same_change")
        assert [loc["id"] for loc in _members(rows)["1"]["locators"]] == ["2", "2", "2", "3"]


def test_ifc2x3_nesting_cannot_replace_a_missing_direct_port_owner():
    common = _pipes("IFC2X3") + JOINT + _owner(1, True) + _owner(3, True)
    nested = _owner(2).replace("#2,(#12)", "#3,(#12)")
    with (
        slopifc.open_for_edit_bytes(_file(common + nested, "IFC2X3")) as bad,
        slopifc.open_for_edit_bytes(_file(common + _owner(2, True), "IFC2X3")) as good,
        bad.acquire_view() as x,
        good.acquire_view() as y,
    ):
        for a, b in ((x, y), (y, x)):
            with slopifc.compare(a, b, categories=["relationships"]) as report:
                coverage = report.summary["coverage"]["relationships"]
                assert coverage["state"] == "partial" and coverage["reason"] == "port_ownership"
                ports = [r for r in report.page()["rows"] if r.get("role") == "PortConnections"]
                assert {r["from"]["id"] for r in ports} == {"1", "2"}
                assert not _members(ports)


def test_ifc2x3_port_nesting_does_not_conflict_with_direct_owners():
    owners = "".join(_owner(n, True) for n in (1, 2, 3))
    nested = "#24=IFCRELNESTS('0000000000000000000024',$,$,$,#13,(#12));\n"
    with slopifc.open_for_edit_bytes(_file(_pipes("IFC2X3") + JOINT + owners + nested, "IFC2X3")) as model:
        model.commit([(30, 5, Ref(13))])
        for start, end in (("original", "current"), ("current", "original")):
            summary, rows = _compare(model, from_=start, to=end, categories=["relationships"])
            assert summary["coverage"]["relationships"]["state"] == "complete"
            assert {k: v["role"] for k, v in _members(rows).items()} == dict.fromkeys(
                ("1", "2", "3"), "PortConnections"
            )


def test_legacy_owner_move_preserves_the_joint_and_routes_all_three_elements():
    records = JOINT + _owner(2, True) + _pipes("IFC2X3") + _owner(1, True)
    with slopifc.open_for_edit_bytes(_file(records, "IFC2X3")) as model:
        model.commit([(22, 5, Ref(3))])
        _, rows = _compare(model)
        assert rows[0]["from"]["type"] == "IFCRELCONNECTSPORTTOELEMENT"
        assert _members(rows).keys() == {"1", "2", "3"}


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
@pytest.mark.parametrize("self_reference", [False, True], ids=["wall-owner", "same-port"])
def test_port_repairs_follow_schema_constraints(schema, self_reference):
    wall_tail = "$" if schema == "IFC2X3" else "$,$"
    common = _pipes(schema) + _owner(1, True) + f"#4=IFCWALL('{4:022}',$,'Wall',$,$,$,$,{wall_tail});\n"
    if self_reference:
        before = _owner(2, True) + JOINT.replace("#11,#12", "#11,#11")
        edit = (30, 5, Ref(12))
    else:
        before = _owner(2, True).replace("#12,#2", "#12,#4") + JOINT
        edit = (22, 5, Ref(2))

    def check(summary, rows):
        coverage = summary["coverage"]["relationships"]
        if schema == "IFC2X3":
            assert coverage["state"] == "complete"
            assert _members(rows).keys() == ({"1", "2"} if self_reference else {"1", "2", "4"})
        else:
            assert coverage["state"] == "partial" and coverage["reason"] == "port_ownership"
            assert not _members(rows)
            assert {r["from"]["id"] for r in rows if r.get("role") == "PortConnections"} == {"1", "2"}

    # A paired repair in pinned views, then an unpaired repair across files.
    with slopifc.open_for_edit_bytes(_file(common + before, schema)) as model:
        model.commit([edit])
        for start, end in (("original", "current"), ("current", "original")):
            summary, rows = _compare(model, from_=start, to=end)
            assert any(r["from"]["id"] == str(edit[0]) for r in rows)
            check(summary, rows)
    reversed_joint = JOINT.replace("30", "31").replace("#11,#12", "#12,#11")
    with (
        slopifc.open_for_edit_bytes(_file(common + before, schema)) as first,
        slopifc.open_for_edit_bytes(_file(common + _owner(2, True) + reversed_joint, schema)) as second,
        first.acquire_view() as x,
        second.acquire_view() as y,
    ):
        for a, b in ((x, y), (y, x)):
            with slopifc.compare(a, b, categories=["relationships"]) as report:
                assert report.summary["counts"]["added"] == report.summary["counts"]["removed"] == 1
                check(report.summary, report.page()["rows"])


def test_distinct_ports_nested_on_one_wall_can_connect():
    records = _pipes() + JOINT + _owner(3) + """#4=IFCWALL('0000000000000000000004',$,'Wall',$,$,$,$,$,$);
#21=IFCRELNESTS('0000000000000000000021',$,$,$,#4,(#11,#12));"""
    with slopifc.open_for_edit_bytes(_file(records)) as model:
        model.commit([(30, 5, Ref(13))])
        summary, rows = _compare(model)
        assert summary["coverage"]["relationships"]["state"] == "complete"
        assert _members(rows).keys() == {"3", "4"}
        assert [loc["id"] for loc in _members(rows)["4"]["locators"]] == ["4", "4", "3"]


@pytest.mark.parametrize("bad", ["#3", "#11", "#999"])
def test_conflicting_or_invalid_owner_leaves_the_paired_joint_unproven(bad):
    owners = _owner(1) + _owner(2, True) + _owner(3)
    extra = "#24=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000024',$,$,$,#12,#2);\n"
    # Compare independent models so a dangling owner can be represented too.
    left = _file(_pipes() + owners + JOINT + extra)
    right = _file(JOINT + extra.replace("#12,#2", f"#12,{bad}") + owners + _pipes())
    with (
        slopifc.open_for_edit_bytes(left) as first,
        slopifc.open_for_edit_bytes(right) as second,
        first.acquire_view("current") as x,
        second.acquire_view("current") as y,
    ):
        for a, b in ((x, y), (y, x)):
            with slopifc.compare(a, b, categories=["attributes", "relationships"]) as result:
                assert result.summary["coverage"]["relationships"]["state"] == "partial"
                rows = result.page()["rows"]
                assert not _members(rows)
                assert any(r["from"]["id"] == "24" for r in rows)
                assert {r["from"]["id"] for r in rows if r.get("role") == "PortConnections"} == {"1", "2"}


def test_joint_without_either_owner_still_qualifies_coverage():
    with slopifc.open_for_edit_bytes(_file(_pipes() + JOINT)) as model:
        model.commit([(30, 5, Ref(13))])
        summary, rows = _compare(model)
        assert summary["coverage"]["relationships"]["state"] == "partial"
        assert [(r["kind"], r["products"]) for r in rows] == [("attribute_changed", [])]
