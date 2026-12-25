"""Regression tests for multi-item compare changes (#143)."""

from __future__ import annotations

from pathlib import Path

import pytest

import slopifc
from slopifc.edit_values import Enumeration as E, Ref


def _boxes_ifc(*lengths: float) -> bytes:
    solids = "\n".join(
        f"#{20 + i}=IFCEXTRUDEDAREASOLID(#9,$,#8,{length:.6f});"
        for i, length in enumerate(lengths)
    )
    refs = ",".join(f"#{20 + i}" for i in range(len(lengths)))
    return (
        "ISO-10303-21;\n"
        "HEADER;\n"
        "FILE_DESCRIPTION((''),'2;1');\n"
        "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4'));\n"
        "ENDSEC;\n"
        "DATA;\n"
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#5));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#8=IFCDIRECTION((0.,0.,1.));\n"
        "#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);\n"
        f"{solids}\n"
        f"#11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',({refs}));\n"
        "#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));\n"
        "#13=IFCDUCTFITTING('0000000000000000000002',$,'Tee',$,$,#7,#12,$,$);\n"
        "ENDSEC;\n"
        "END-ISO-10303-21;\n"
    ).encode("utf-8")


@pytest.mark.parametrize(
    ("name", "before_lengths", "after_lengths"),
    [
        ("one_of_three", (1.0, 2.0, 3.0), (1.0, 2.0, 4.0)),
        ("two_of_three", (1.0, 2.0, 3.0), (1.0, 5.0, 4.0)),
        ("all_three", (1.0, 2.0, 3.0), (4.0, 5.0, 6.0)),
        ("count_increased", (1.0, 2.0), (1.0, 2.0, 3.0)),
        ("one_longer_one_more", (1.0, 2.0), (1.0, 3.0, 4.0)),
        ("reordered_two_within_one_changed", (1.0, 2.0, 3.0), (2.000001, 1.000001, 5.0)),
        ("multiplicity_mismatch_within_tol", (1.0, 1.0, 2.0), (1.000001, 2.000001, 2.000002)),
    ],
)
def test_multi_item_shape_changes_report_changed_not_unresolved(
    tmp_path: Path,
    name: str,
    before_lengths: tuple[float, ...],
    after_lengths: tuple[float, ...],
) -> None:
    """Issue #143: changing >=2 items in one shape must report changed/representation, not unresolved/ambiguous."""
    left_path = tmp_path / f"{name}_from.ifc"
    right_path = tmp_path / f"{name}_to.ifc"
    left_path.write_bytes(_boxes_ifc(*before_lengths))
    right_path.write_bytes(_boxes_ifc(*after_lengths))

    with slopifc.open_for_edit(left_path) as left, slopifc.open_for_edit(right_path) as right:
        with left.acquire_view("current") as from_view, right.acquire_view("current") as to_view:
            with slopifc.compare(from_view, to_view) as report:
                assert report.summary["status"] == "complete"
                assert report.summary["counts"]["products"] == {
                    "added": 0,
                    "removed": 0,
                    "changed": 1,
                    "unresolved": 0,
                }
                rows = report.page("products")["rows"]
                assert len(rows) == 1
                assert rows[0]["status"] == "changed"
                assert rows[0]["categories"] == ["representation"]
                assert rows[0]["unresolved"] == []


@pytest.mark.parametrize(
    ("name", "before_lengths", "after_lengths"),
    [
        ("reordered_identical", (1.0, 2.0, 3.0), (3.0, 1.0, 2.0)),
        ("reordered_within_tolerance", (1.0, 2.0, 3.0), (3.000001, 1.000001, 2.000001)),
        ("tolerance_chain_three", (1.0, 1.000008, 2.0), (1.000008, 1.000016, 2.000001)),
        ("tolerance_chain_two", (1.0, 1.000008), (1.000008, 1.000016)),
    ],
)
def test_reordered_multi_item_shapes_remain_unchanged(
    tmp_path: Path,
    name: str,
    before_lengths: tuple[float, ...],
    after_lengths: tuple[float, ...],
) -> None:
    """Issue #143: reordering identical or within-tolerance boxes stays unchanged."""
    left_path = tmp_path / f"{name}_from.ifc"
    right_path = tmp_path / f"{name}_to.ifc"
    left_path.write_bytes(_boxes_ifc(*before_lengths))
    right_path.write_bytes(_boxes_ifc(*after_lengths))

    with slopifc.open_for_edit(left_path) as left, slopifc.open_for_edit(right_path) as right:
        with left.acquire_view("current") as from_view, right.acquire_view("current") as to_view:
            with slopifc.compare(from_view, to_view) as report:
                assert report.summary["status"] == "complete"
                assert report.summary["counts"]["products"] == {
                    "added": 0,
                    "removed": 0,
                    "changed": 0,
                    "unresolved": 0,
                }


def test_door_type_swap_with_two_item_representation_map(tmp_path: Path) -> None:
    """Issue #143 addition: door switching MappedRepresentation between two 2-box types reports changed."""
    ifc_path = tmp_path / "door_types.ifc"
    model = slopifc.create("IFC4")
    try:
        at = model.bootstrap(
            "P",
            length_prefix="milli",
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap

        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))

            def axes() -> Ref:
                return new("IfcAxis2Placement3D", new("IfcCartesianPoint", [0.0, 0.0, 0.0]), None, None)

            def box(w: float, h: float) -> Ref:
                return new(
                    "IfcExtrudedAreaSolid",
                    new("IfcRectangleProfileDef", E("AREA"), None, None, w, 60.0),
                    axes(),
                    new("IfcDirection", [0.0, 0.0, 1.0]),
                    h,
                )

            maps = [
                new(
                    "IfcRepresentationMap",
                    axes(),
                    new(
                        "IfcShapeRepresentation",
                        Ref(at.body_context),
                        "Body",
                        "SweptSolid",
                        [box(900.0 + 200.0 * i, 2100.0), box(800.0 + 200.0 * i, 2000.0)],
                    ),
                )
                for i in (0, 1)
            ]
            item = new(
                "IfcMappedItem",
                maps[0],
                new(
                    "IfcCartesianTransformationOperator3D",
                    None,
                    None,
                    new("IfcCartesianPoint", [0.0, 0.0, 0.0]),
                    None,
                    None,
                ),
            )
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [new("IfcShapeRepresentation", Ref(at.body_context), "Body", "MappedRepresentation", [item])],
            )
            tx.create_typed(
                "IfcDoor",
                [
                    "0000000000000000000002",
                    None,
                    "Door",
                    None,
                    None,
                    None,
                    shape,
                    None,
                    2100.0,
                    900.0,
                    None,
                    None,
                    None,
                ],
            )

        model.save(ifc_path)
        model.commit([(item.express_id, 0, maps[1])])

        with (
            model.compare("saved", "current", categories=["representation"]) as fast,
            model.compare("saved", "current", categories=["representation"], fast_path_off=True) as full,
        ):
            assert fast.content_summary_bytes == full.content_summary_bytes
            for report in (fast, full):
                assert report.summary["status"] == "complete"
                assert report.summary["counts"]["products"] == {
                    "added": 0,
                    "removed": 0,
                    "changed": 1,
                    "unresolved": 0,
                }
                rows = report.page("products", rows=10)["rows"]
                assert len(rows) == 1
                assert rows[0]["status"] == "changed"
                assert rows[0]["categories"] == ["representation"]
                assert rows[0]["unresolved"] == []
    finally:
        model.close()


def test_cyclic_boolean_memo_is_order_independent(tmp_path: Path) -> None:
    """Coinductive active-cycle assumptions must not poison the descent memo across products."""
    for idx, (g1, g2) in enumerate(
        [
            ("0000000000000000000002", "0000000000000000000003"),
            ("0000000000000000000003", "0000000000000000000002"),
        ]
    ):
        def make_ifc(p1_items: str, d22: float, d24: float) -> bytes:
            return (
                "ISO-10303-21;\n"
                "HEADER;\n"
                "FILE_DESCRIPTION((''),'2;1');\n"
                "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n"
                "FILE_SCHEMA(('IFC4'));\n"
                "ENDSEC;\n"
                "DATA;\n"
                "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
                "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
                "#3=IFCUNITASSIGNMENT((#5));\n"
                "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
                "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
                "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
                "#7=IFCLOCALPLACEMENT($,#4);\n"
                "#8=IFCDIRECTION((0.,0.,1.));\n"
                "#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);\n"
                f"#22=IFCEXTRUDEDAREASOLID(#9,$,#8,{d22:.3f});\n"
                "#23=IFCEXTRUDEDAREASOLID(#9,$,#8,2.000);\n"
                f"#24=IFCEXTRUDEDAREASOLID(#9,$,#8,{d24:.3f});\n"
                "#20=IFCBOOLEANRESULT(.UNION.,#21,#22);\n"
                "#21=IFCBOOLEANRESULT(.UNION.,#20,#23);\n"
                f"#30=IFCSHAPEREPRESENTATION(#2,'Body','CSG',({p1_items}));\n"
                "#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));\n"
                f"#32=IFCDUCTFITTING('{g1}',$,'P1',$,$,#7,#31,$,$);\n"
                "#40=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#21));\n"
                "#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));\n"
                f"#42=IFCDUCTFITTING('{g2}',$,'P2',$,$,#7,#41,$,$);\n"
                "ENDSEC;\n"
                "END-ISO-10303-21;\n"
            ).encode("utf-8")

        left_path = tmp_path / f"cycle_{idx}_from.ifc"
        right_path = tmp_path / f"cycle_{idx}_to.ifc"
        left_path.write_bytes(make_ifc("#20,#24", 1.0, 3.0))
        right_path.write_bytes(make_ifc("#24,#20", 5.0, 7.0))

        with slopifc.open_for_edit(left_path) as left, slopifc.open_for_edit(right_path) as right:
            with left.acquire_view("current") as from_view, right.acquire_view("current") as to_view:
                with slopifc.compare(from_view, to_view) as report:
                    assert report.summary["status"] == "complete"
                    assert report.summary["counts"]["products"] == {
                        "added": 0,
                        "removed": 0,
                        "changed": 2,
                        "unresolved": 0,
                    }
                    rows = report.page("products")["rows"]
                    assert len(rows) == 2
                    for row in rows:
                        assert row["status"] == "changed"
                        assert row["categories"] == ["representation"]
                        assert row["unresolved"] == []


def test_candidate_descent_enforces_work_limit(tmp_path: Path) -> None:
    """Candidate grid descent must charge the global work budget."""
    before = tuple(float(i + 1) for i in range(40))
    after = tuple(float(40 - i) + 1e-6 for i in range(40))
    left_path = tmp_path / "work_from.ifc"
    right_path = tmp_path / "work_to.ifc"
    left_path.write_bytes(_boxes_ifc(*before))
    right_path.write_bytes(_boxes_ifc(*after))

    with slopifc.open_for_edit(left_path) as left, slopifc.open_for_edit(right_path) as right:
        with left.acquire_view("current") as from_view, right.acquire_view("current") as to_view:
            with slopifc.compare(from_view, to_view) as full:
                assert full.summary["status"] == "complete"
                assert full.summary["counts"]["products"]["changed"] == 0
                assert full.summary["execution"]["work"] >= full.summary["execution"]["descent_visits"]
                assert full.summary["execution"]["descent_visits"] > 1000
            with slopifc.compare(from_view, to_view, limits={"work": 300}) as capped:
                assert capped.summary["status"] == "partial"
                assert capped.summary["coverage"]["representation"]["state"] == "partial"
                assert capped.summary["coverage"]["representation"]["reason"] == "work_limit"
