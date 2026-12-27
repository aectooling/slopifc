"""End-to-end regression tests for Wave 7 BIM walls & assemblies (#225, #201, #200, #199, #177)."""

from __future__ import annotations

import math

import ifcopenshell
import ifcopenshell.api.aggregate as aggregate
import ifcopenshell.api.context as context
import ifcopenshell.api.feature as feature
import ifcopenshell.api.geometry as geometry
import ifcopenshell.api.project as project
import ifcopenshell.api.root as root
import ifcopenshell.api.spatial as spatial
import ifcopenshell.api.unit as unit
import ifcopenshell.geom
import ifcopenshell.util.element as util_el
from ifcopenshell.util.placement import get_local_placement
import ifcopenshell.validate
import numpy as np
import pytest

import slopifc
from slopifc import Enumeration as E, Ref


def _validate_ifc(path) -> None:
    logger = ifcopenshell.validate.json_logger()
    f = ifcopenshell.open(str(path))
    ifcopenshell.validate.validate(f, logger, express_rules=True)
    errors = [entry for entry in logger.statements if entry.get("level") == "error"]
    assert errors == [], f"ifcopenshell.validate errors: {errors}"


# ---------------------------------------------------------------------------
# Issue #225: Door/window placed on storey (e.g. from IfcOpenShell)
# ---------------------------------------------------------------------------


def _build_wall_with_storey_door():
    model = slopifc.create("IFC4")
    at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "Ground"}).created_ids.bootstrap
    wall = model.execute_bim_command(
        "create_straight_wall",
        {
            "storey_id": Ref(at.storey),
            "name": "Wall",
            "start": (1, 1),
            "end": (6, 1),
            "base_z": 0,
            "thickness": 0.2,
            "height": 2.7,
        },
    ).output["wall_id"]
    with model.transaction() as tx:
        new = lambda kind, *a: Ref(tx.create_typed(kind, a))
        guid = slopifc.generate_global_id

        def box(x, y, z, w, d, h):
            profile = new("IfcRectangleProfileDef", E("AREA"), None, None, w, d)
            frame = new("IfcAxis2Placement3D", new("IfcCartesianPoint", [x, y, z]), None, None)
            return new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new(
                        "IfcShapeRepresentation",
                        Ref(at.body_context),
                        "Body",
                        "SweptSolid",
                        [new("IfcExtrudedAreaSolid", profile, frame, new("IfcDirection", [0.0, 0.0, 1.0]), h)],
                    )
                ],
            )

        place = lambda parent, *p: new(
            "IfcLocalPlacement",
            parent,
            new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
        )
        host = model.by_id(wall).ObjectPlacement
        storey = model.by_id(at.storey).ObjectPlacement
        there = place(host, 2.0, 0.0, 0.0)
        hole = new("IfcOpeningElement", guid(), None, "Hole", None, None, there, box(0.0, 0.0, 0.0, 0.9, 0.2, 2.1), None, E("OPENING"))
        where = place(storey, 3.0, 1.0, 0.0)
        door = new("IfcDoor", guid(), None, "Door", None, None, where, box(0.0, 0.0, 0.0, 0.9, 0.05, 2.1), None, 2.1, 0.9, E("DOOR"), None, None)
        new("IfcRelVoidsElement", guid(), None, None, None, Ref(wall), hole)
        new("IfcRelFillsElement", guid(), None, None, None, hole, door)
        new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [door], Ref(at.storey))
    return model, wall, door


@pytest.mark.parametrize(
    ("change", "expected_door_xyz"),
    [
        ({"height": 3.0}, (3.0, 1.0, 0.0)),
        ({"thickness": 0.3}, (3.0, 1.0, 0.0)),
        ({"base_z": 0.1}, (3.0, 1.0, 0.1)),
        ({"start": (0.0, 1.0)}, (2.0, 1.0, 0.0)),
        ({"start": (1.0, 2.0), "end": (6.0, 2.0)}, (3.0, 2.0, 0.0)),
    ],
)
def test_issue_225_storey_placed_door_moves_with_wall(tmp_path, change, expected_door_xyz):
    model, wall, door = _build_wall_with_storey_door()
    try:
        model.execute_bim_command("update_wall", {"wall_id": wall, **change})
        rec = model.execute_bim_query("recognize_hosted_door", door)
        assert rec["width"] == pytest.approx(0.9)
        assert rec["height"] == pytest.approx(2.1)

        out = tmp_path / "door_moved.ifc"
        model.save(out)
        _validate_ifc(out)
        f = ifcopenshell.open(str(out))
        mat = get_local_placement(f.by_type("IfcDoor")[0].ObjectPlacement)
        np.testing.assert_allclose(mat[:3, 3], expected_door_xyz, atol=1e-6)

        # Undo restores original door placement cleanly.
        model.undo()
        out_undo = tmp_path / "door_undone.ifc"
        model.save(out_undo)
        f_undo = ifcopenshell.open(str(out_undo))
        mat_undo = get_local_placement(f_undo.by_type("IfcDoor")[0].ObjectPlacement)
        np.testing.assert_allclose(mat_undo[:3, 3], (3.0, 1.0, 0.0), atol=1e-6)
    finally:
        model.close()


def test_issue_225_ifcopenshell_add_filling_wall_updates(tmp_path):
    file = project.create_file()
    p = root.create_entity(file, "IfcProject", name="P")
    unit.assign_unit(file, length={"is_metric": True, "raw": "METERS"})
    body = context.add_context(
        file, "Model", "Body", "MODEL_VIEW", parent=context.add_context(file, context_type="Model")
    )
    site, house, storey = (root.create_entity(file, f"Ifc{k}", name=k) for k in ("Site", "Building", "BuildingStorey"))
    for child, parent in ((site, p), (house, site), (storey, house)):
        aggregate.assign_object(file, [child], parent)
    wall, hole, door = (root.create_entity(file, k, name=k) for k in ("IfcWall", "IfcOpeningElement", "IfcDoor"))

    def mat(x, y, z):
        m = np.eye(4)
        m[:3, 3] = x, y, z
        return m

    for e in (site, house, storey):
        geometry.edit_object_placement(file, e, mat(0, 0, 0))
    spatial.assign_container(file, products=[wall, door], relating_structure=storey)
    for e, m, s in (
        (wall, mat(1, 1, 0), (5, 2.7, 0.2)),
        (hole, mat(3, 1, 0), (0.9, 2.1, 0.2)),
        (door, mat(3, 1.05, 0), (0.9, 2.1, 0.05)),
    ):
        geometry.edit_object_placement(file, e, m)
        geometry.assign_representation(
            file, e, geometry.add_wall_representation(file, body, length=s[0], height=s[1], thickness=s[2])
        )
    feature.add_feature(file, hole, wall)
    feature.add_filling(file, hole, door)

    src = tmp_path / "ios_door.ifc"
    file.write(str(src))

    for change, exp_xyz in (
        ({"height": 3.0}, (3.0, 1.05, 0.0)),
        ({"thickness": 0.3}, (3.0, 1.05, 0.0)),
        ({"base_z": 0.1}, (3.0, 1.05, 0.1)),
        ({"start": (0.0, 1.1)}, (2.0, 1.05, 0.0)),
    ):
        with slopifc.open_for_edit(src) as model:
            model.execute_bim_command("update_wall", {"wall_id": wall.id(), **change})
            dst = tmp_path / f"ios_out_{next(iter(change))}.ifc"
            model.save(dst)
        _validate_ifc(dst)
        f = ifcopenshell.open(str(dst))
        got = get_local_placement(f.by_type("IfcDoor")[0].ObjectPlacement)[:3, 3]
        np.testing.assert_allclose(got, exp_xyz, atol=1e-6)


def test_issue_225_wall_placed_filling_leaves_zero_orphan_placements(tmp_path):
    """Finding #7: reparenting a wall-placed window across translate/rotate/raise leaves 0 orphan placements."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        wall = model.execute_bim_command(
            "create_straight_wall",
            dict(storey_id=Ref(at.storey), start=(0, 0), end=(5, 0), base_z=0, thickness=0.2, height=3.0, name="W"),
        ).output["wall_id"]
        win = model.execute_bim_command(
            "place_hosted_window",
            dict(wall_id=wall, offset_along_wall=1.0, sill_height=0.9, width=1.0, height=1.2, frame_width=0.05, frame_depth=0.08, name="Win"),
        ).output["window_id"]
        wall_pl = model.by_id(wall).ObjectPlacement.id
        win_pl = model.by_id(win).ObjectPlacement.id
        # Reparent window placement directly onto wall placement (instead of its opening).
        with model.transaction() as tx:
            axis = Ref(tx.create_typed("IfcAxis2Placement3D", (Ref(tx.create_typed("IfcCartesianPoint", ([1.5, 0.0, 0.9],))), None, None)))
            tx.stage_attributes([(win_pl, 0, Ref(wall_pl)), (win_pl, 1, axis)])

        for change in (
            dict(start=(0, 2), end=(5, 2)),
            dict(base_z=0.5),
            dict(start=(0, 2), end=(0, 7)),
        ):
            model.execute_bim_command("update_wall", {"wall_id": wall, **change})
            out = tmp_path / "no_orphans.ifc"
            model.save(out)
            _validate_ifc(out)
            f = ifcopenshell.open(str(out))
            orphans = [pl.id() for pl in f.by_type("IfcLocalPlacement") if len(f.get_inverse(pl)) == 0]
            assert orphans == [], f"Orphan IfcLocalPlacement entities found: {orphans}"
            assert f.by_id(int(wall)).ObjectPlacement.id() == int(wall_pl)


# ---------------------------------------------------------------------------
# Issue #201: clip_wall_to_roof respects finite roof footprint (shed, L, gable)
# ---------------------------------------------------------------------------


def test_issue_201_clip_wall_past_shed_roof_steps_at_edge(tmp_path):
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        roof = do(
            "create_roof",
            storey_id=Ref(at.storey),
            outline=[(0, -1), (5, -1), (5, 1), (0, 1)],
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.3,
            slope_direction=(1, 0),
            name="Roof",
        )["id"]
        walls = {}
        for end in (5, 6, 10, 30):
            wid = do(
                "create_straight_wall",
                storey_id=Ref(at.storey),
                start=(0, 0),
                end=(end, 0),
                base_z=0,
                thickness=0.3,
                height=12,
                name=f"to {end}",
            )["wall_id"]
            do("clip_wall_to_roof", wall_id=wid, roof_id=roof)
            walls[end] = wid

        out = tmp_path / "past_roof.ifc"
        model.save(out)

        # Undo/redo on bounded clip works cleanly.
        model.undo()
        assert model.execute_bim_query("recognize_wall_details", walls[30])["clip_count"] == 0
        model.redo()
        assert model.execute_bim_query("recognize_wall_details", walls[30])["clip_count"] == 1

    _validate_ifc(out)
    with slopifc.open(out) as f:
        g = f.prepare_geometry()
        by_name = {}
        for i, row in enumerate(g.instances.entity_indices):
            name = f.by_id(int(g.entities.express_ids[int(row)])).Name
            by_name[name] = g.instance_mesh(i).vertices

    # Wall ending at roof edge (x=5) is clipped to 2.5 + 5 * tan(0.3) ~= 4.0467.
    expected_edge_z = 2.5 + 5.0 * math.tan(0.3)
    assert by_name["to 5"][:, 2].max() == pytest.approx(expected_edge_z, abs=1e-2)

    # Walls extending past x=5 are clipped under the roof (x < 4.9) and stay full height 12.0 outside (x > 5.1).
    for end in (6, 10, 30):
        verts = by_name[f"to {end}"]
        assert verts[:, 2].max() == pytest.approx(12.0, abs=1e-3)
        under = verts[verts[:, 0] < 4.9]
        outside = verts[verts[:, 0] > 5.1]
        assert len(under) > 0 and len(outside) > 0
        assert under[:, 2].max() <= expected_edge_z + 1e-2
        assert outside[:, 2].max() == pytest.approx(12.0, abs=1e-3)

    # Cross-check with IfcOpenShell geometry as well.
    ios = ifcopenshell.open(str(out))
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)
    w10 = next(w for w in ios.by_type("IfcWall") if w.Name == "to 10")
    v10 = np.array(ifcopenshell.geom.create_shape(settings, w10).geometry.verts).reshape(-1, 3)
    assert v10[:, 2].max() == pytest.approx(12.0, abs=1e-2)
    assert v10[v10[:, 0] < 4.9][:, 2].max() <= expected_edge_z + 1e-2


def test_issue_201_concave_l_roof_notch_and_gable_overhang(tmp_path):
    with slopifc.create("IFC4") as model:
        storey = Ref(model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey)
        roof = model.execute_bim_command(
            "create_roof",
            dict(
                storey_id=storey,
                name="L",
                outline=[(0, 0), (6, 0), (6, 2), (3, 2), (3, 5), (0, 5)],
                eave_z=2.5,
                thickness=0.2,
                pitch_radians=0.1,
                slope_direction=(1, 0),
            ),
        ).output["id"]
        wall = model.execute_bim_command(
            "create_straight_wall",
            dict(storey_id=storey, name="W", start=(2, 1), end=(5.5, 4.5), base_z=0, thickness=0.2, height=6),
        ).output["wall_id"]
        model.execute_bim_command("clip_wall_to_roof", dict(wall_id=wall, roof_id=roof))
        out = tmp_path / "l_notch.ifc"
        model.save(out)

    _validate_ifc(out)
    with slopifc.open(out) as f:
        g = f.prepare_geometry()
        m = next(
            g.instance_mesh(i)
            for i, r in enumerate(g.instances.entity_indices)
            if int(g.entities.express_ids[int(r)]) == wall
        )
        verts = m.vertices
        # End in the notch at (5.5, 4.5) stays full height 6.0; start under L at (2, 1) is clipped ~2.7.
        in_notch = verts[verts[:, 0] > 3.5]
        under_l = verts[verts[:, 0] < 2.5]
        assert in_notch[:, 2].max() == pytest.approx(6.0, abs=1e-2)
        assert under_l[:, 2].max() < 3.0

    # Gable roof overhang: wall runs past gable roof ridge end and steps back to full height outside roof.
    with slopifc.create("IFC4") as model:
        storey = Ref(model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey)
        gable = model.execute_bim_command(
            "create_gable_roof",
            dict(
                storey_id=storey,
                ridge_start=(0, 0),
                ridge_end=(5, 0),
                span=4,
                eave_z=2.5,
                thickness=0.2,
                pitch_radians=0.4,
                name="Gable",
            ),
        ).output["wall_id"]
        wall = model.execute_bim_command(
            "create_straight_wall",
            dict(storey_id=storey, name="GableExtend", start=(0, -1), end=(9, -1), base_z=0, thickness=0.2, height=8),
        ).output["wall_id"]
        model.execute_bim_command("clip_wall_to_roof", dict(wall_id=wall, roof_id=gable))
        out_gable = tmp_path / "gable_extend.ifc"
        model.save(out_gable)

    _validate_ifc(out_gable)
    with slopifc.open(out_gable) as f:
        g = f.prepare_geometry()
        m = next(
            g.instance_mesh(i)
            for i, r in enumerate(g.instances.entity_indices)
            if int(g.entities.express_ids[int(r)]) == wall
        )
        verts = m.vertices
        # Wall centerline is at y=-1 with thickness 0.2, so its higher face is at y=-0.9 (1.1 m from eave y=-2).
        expected_under = 2.5 + 1.1 * math.tan(0.4)
        assert verts[verts[:, 0] < 4.9][:, 2].max() == pytest.approx(expected_under, abs=1e-2)
        assert verts[verts[:, 0] > 5.1][:, 2].max() == pytest.approx(8.0, abs=1e-2)


def test_issue_201_initially_covered_wall_keeps_roof_boundary_on_extend_and_move(tmp_path):
    """Finding #2: initially covered wall retains roof polygon across extend, window, and move outside roof."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        roof = do(
            "create_roof",
            storey_id=Ref(at.storey),
            outline=[(0, -1), (5, -1), (5, 1), (0, 1)],
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.3,
            slope_direction=(1, 0),
            name="Roof",
        )["id"]
        wall = do(
            "create_straight_wall",
            storey_id=Ref(at.storey),
            start=(0, 0),
            end=(5, 0),
            base_z=0,
            thickness=0.3,
            height=12,
            name="W",
        )["wall_id"]
        do("clip_wall_to_roof", wall_id=wall, roof_id=roof)
        do("update_wall", wall_id=wall, end=(10, 0))
        # High window past roof edge succeeds because roof clip stays bounded to x <= 5.
        do(
            "place_hosted_window",
            wall_id=wall,
            offset_along_wall=7.0,
            sill_height=6.0,
            width=1.0,
            height=2.0,
            frame_width=0.05,
            frame_depth=0.08,
            name="PastRoof",
        )
        out_ext = tmp_path / "extended.ifc"
        model.save(out_ext)
        _validate_ifc(out_ext)
        with slopifc.open(out_ext) as f:
            g = f.prepare_geometry()
            m = next(g.instance_mesh(i) for i, r in enumerate(g.instances.entity_indices) if int(g.entities.express_ids[int(r)]) == wall)
            assert m.vertices[m.vertices[:, 0] > 5.1][:, 2].max() == pytest.approx(12.0, abs=1e-2)
            assert m.vertices[m.vertices[:, 0] < 4.9][:, 2].max() <= 2.5 + 5.0 * math.tan(0.3) + 1e-2

        # Moving wall completely outside roof footprint drops the clip cleanly.
        do("update_wall", wall_id=wall, start=(0, 3), end=(10, 3))
        assert model.execute_bim_query("recognize_wall_details", wall)["clip_count"] == 0
        out_out = tmp_path / "moved_out.ifc"
        model.save(out_out)
        with slopifc.open(out_out) as f:
            g = f.prepare_geometry()
            m = next(g.instance_mesh(i) for i, r in enumerate(g.instances.entity_indices) if int(g.entities.express_ids[int(r)]) == wall)
            assert m.vertices[:, 2].max() == pytest.approx(12.0, abs=1e-2)


def test_issue_201_gable_roof_retains_both_slopes_across_height_and_move(tmp_path):
    """Finding #3: clipping a 3 m wall under one gable slope retains the other slope for later height/move edits."""
    results = {}
    for initial in (3.0, 8.0):
        with slopifc.create("IFC4") as model:
            at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
            do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
            r = do(
                "create_gable_roof",
                storey_id=Ref(at.storey),
                ridge_start=(0, 0),
                ridge_end=(5, 0),
                span=4,
                eave_z=2.5,
                thickness=0.2,
                pitch_radians=0.4,
                name="g",
            )["wall_id"]
            a = do(
                "create_straight_wall",
                storey_id=Ref(at.storey),
                start=(0, -1),
                end=(9, -1),
                base_z=0,
                thickness=0.2,
                height=initial,
                name="a",
            )["wall_id"]
            do("clip_wall_to_roof", wall_id=a, roof_id=r)
            do("update_wall", wall_id=a, height=8.0)
            do("update_wall", wall_id=a, start=(0, 1), end=(9, 1))
            out = tmp_path / f"gable_{int(initial)}.ifc"
            model.save(out)
        _validate_ifc(out)
        with slopifc.open(out) as f:
            g = f.prepare_geometry()
            m = next(g.instance_mesh(i) for i, row in enumerate(g.instances.entity_indices) if int(g.entities.express_ids[int(row)]) == a)
            slop_z = float(m.vertices[m.vertices[:, 0] < 4.9, 2].max())
        ios = ifcopenshell.open(str(out))
        settings = ifcopenshell.geom.settings()
        settings.set("use-world-coords", True)
        v = np.array(ifcopenshell.geom.create_shape(settings, ios.by_id(int(a))).geometry.verts).reshape(-1, 3)
        ios_z = float(v[v[:, 0] < 4.9, 2].max())
        results[initial] = (slop_z, ios_z)
        expected = 2.5 + 1.1 * math.tan(0.4)
        assert slop_z == pytest.approx(expected, abs=1e-4)
        assert ios_z == pytest.approx(expected, abs=1e-4)
    assert results[3.0][0] == pytest.approx(results[8.0][0], abs=1e-4)
    assert results[3.0][1] == pytest.approx(results[8.0][1], abs=1e-4)


# ---------------------------------------------------------------------------
# Issue #200: Elements in IfcElementAssembly (walls, slabs, curtain walls)
# ---------------------------------------------------------------------------


def test_issue_200_walls_slabs_and_curtain_walls_in_element_assembly(tmp_path):
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output

        a = do("create_straight_wall", storey_id=Ref(at.storey), start=(0, 0), end=(5, 0), base_z=0, thickness=0.3, height=3, name="A")["wall_id"]
        b = do("create_straight_wall", storey_id=Ref(at.storey), start=(5, 0), end=(5, 4), base_z=0, thickness=0.3, height=3, name="B")["wall_id"]
        roof = do("create_roof", storey_id=Ref(at.storey), outline=[(-1, -1), (6, -1), (6, 5), (-1, 5)], eave_z=2.5, thickness=0.2, name="Roof")["id"]
        slab = do("create_slab", storey_id=Ref(at.storey), name="Balcony", outline=[(0, 0), (3, 0), (3, 1.2), (0, 1.2)], base_z=0, thickness=0.18)["id"]
        cw = do(
            "create_curtain_wall",
            storey_id=Ref(at.storey),
            start=(0, 4),
            end=(4, 4),
            base_z=0,
            height=3.0,
            columns=2,
            rows=1,
            mullion_width=0.08,
            mullion_depth=0.15,
            transom_height=0.06,
            panel_thickness=0.02,
            name="CW",
        )["curtain_wall_id"]

        # Move walls, slab, and curtain wall into an IfcElementAssembly standing in storey G.
        targets = {a, b, slab, cw}
        old_rels = [
            r.id
            for r in model.by_type("IfcRelContainedInSpatialStructure")
            if {e.id for e in r.RelatedElements} & targets
        ]
        model.delete(old_rels)
        with model.transaction() as tx:
            unit_e = Ref(
                tx.create_typed(
                    "IfcElementAssembly",
                    (slopifc.generate_global_id(), None, "PrefabUnit", None, "PREFAB_UNIT", None, None, None, None, E("USERDEFINED")),
                )
            )
            tx.create_typed(
                "IfcRelAggregates",
                (slopifc.generate_global_id(), None, None, None, unit_e, [Ref(a), Ref(b), Ref(slab), Ref(cw)]),
            )
            tx.create_typed(
                "IfcRelContainedInSpatialStructure",
                (slopifc.generate_global_id(), None, None, None, [unit_e], Ref(at.storey)),
            )

        # Walls in assembly: recognize, update, window, join, clip.
        assert model.execute_bim_query("recognize_wall", a)["storey_id"] == at.storey
        do("update_wall", wall_id=a, height=3.2)
        do("place_hosted_window", wall_id=a, offset_along_wall=1, sill_height=0.9, width=1, height=1.2, frame_width=0.05, frame_depth=0.08, name="W")
        do("join_walls", wall_a_id=a, wall_b_id=b)
        do("clip_wall_to_roof", wall_id=a, roof_id=roof)
        assert model.execute_bim_query("recognize_wall_details", a)["clip_count"] == 1
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == [b]

        # Slab in assembly: recognize, update, add_slab_void.
        assert model.execute_bim_query("recognize_slab", slab)["storey_id"] == at.storey
        do("update_slab", slab_id=slab, outline=[(0, 0), (3, 0), (3, 1.5), (0, 1.5)])
        do("add_slab_void", slab_id=slab, void_ring=[(1, 0.2), (1.3, 0.2), (1.3, 0.5), (1, 0.5)])
        assert len(model.execute_bim_query("recognize_slab", slab)["voids"]) == 1

        # Curtain wall in assembly: recognize, update.
        assert model.execute_bim_query("recognize_curtain_wall", cw)["storey_id"] == at.storey
        do("update_curtain_wall", curtain_wall_id=cw, height=3.4)
        assert model.execute_bim_query("recognize_curtain_wall", cw)["height"] == pytest.approx(3.4)

        out = tmp_path / "assembly_edits.ifc"
        model.save(out)

    _validate_ifc(out)
    ios = ifcopenshell.open(str(out))
    for eid in (a, b, slab, cw):
        ent = ios.by_id(int(eid))
        assert util_el.get_aggregate(ent).Name == "PrefabUnit"
        assert util_el.get_container(ent).Name == "G"


# ---------------------------------------------------------------------------
# Issue #199: Reference line & IfcMaterialLayerSetUsage alignment
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("sense,offset", [("POSITIVE", 0.0), ("NEGATIVE", 0.4)])
def test_issue_199_preserves_reference_line_layers_and_placement(tmp_path, sense, offset):
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        storey_at = Ref(model.by_id(int(at.storey)).ObjectPlacement.id)
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            root_e = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
            pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
            axes = lambda *c: new("IfcAxis2Placement3D", pt(*c), None, None)
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 4.0, 0.4),
                axes(2, 0.2, 0),
                new("IfcDirection", [0.0, 0.0, 1.0]),
                3.0,
            )
            line = new("IfcPolyline", [pt(0, 0), pt(4, 0)])
            place = new("IfcLocalPlacement", storey_at, axes(0, 0, 0))
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new("IfcShapeRepresentation", Ref(at.axis_context), "Axis", "Curve2D", [line]),
                    new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [solid]),
                ],
            )
            wall = root_e("IfcWall", "Wall", None, None, place, shape, None, E("SOLIDWALL"))
            layers = new(
                "IfcMaterialLayerSet",
                [
                    new("IfcMaterialLayer", new("IfcMaterial", name, None, None), t, None, None, None, None, None)
                    for name, t in (("Brick", 0.1), ("Concrete", 0.3))
                ],
                None,
                None,
            )
            root_e(
                "IfcRelAssociatesMaterial",
                None,
                None,
                [wall],
                new("IfcMaterialLayerSetUsage", layers, E("AXIS2"), E(sense), offset, None),
            )
            socket = root_e(
                "IfcOutlet",
                "Socket",
                None,
                None,
                new("IfcLocalPlacement", place, axes(1, 0.4, 0.3)),
                None,
                None,
                E("POWEROUTLET"),
            )
            root_e("IfcRelContainedInSpatialStructure", None, None, [wall, socket], Ref(at.storey))

        def inspect(name, *, same_as=None):
            path = tmp_path / f"{sense}_{name}.ifc"
            model.save(path)
            if same_as is None:
                _validate_ifc(path)
            else:
                assert path.read_bytes() == (tmp_path / f"{sense}_{same_as}.ifc").read_bytes()
            f = ifcopenshell.open(str(path))
            w = f.by_type("IfcWall")[0]
            to_world = get_local_placement(w.ObjectPlacement)
            settings = ifcopenshell.geom.settings()
            settings.set("use-world-coords", True)
            verts = np.array(ifcopenshell.geom.create_shape(settings, w).geometry.verts).reshape(-1, 3)
            y = verts[:, 1]
            axis_rep = next(r for r in w.Representation.Representations if r.RepresentationIdentifier == "Axis")
            axis_pt = axis_rep.Items[0].Points[0].Coordinates
            usage = f.by_type("IfcMaterialLayerSetUsage")[0]
            ref_y = float((to_world @ [*axis_pt, 0, 1])[1])
            sign = 1.0 if usage.DirectionSense == "POSITIVE" else -1.0
            layer_a = ref_y + usage.OffsetFromReferenceLine
            layer_b = layer_a + sign * 0.4
            s = f.by_type("IfcOutlet")[0].ObjectPlacement
            sock_xyz = get_local_placement(s)[:3, 3]
            return (
                (float(y.min()), float(y.max())),
                ref_y,
                (min(layer_a, layer_b), max(layer_a, layer_b)),
                sock_xyz,
                s.PlacementRelTo == w.ObjectPlacement,
            )

        # Height change: placement, reference line, layers, and socket attachment all stay intact.
        model.execute_bim_command("update_wall", {"wall_id": wall, "height": 3.5})
        body_y, ref_y, layer_y, sock_xyz, hangs = inspect("height")
        assert body_y == pytest.approx((0.0, 0.4), abs=1e-6)
        assert ref_y == pytest.approx(0.0, abs=1e-6)
        assert layer_y == pytest.approx((0.0, 0.4), abs=1e-6)
        np.testing.assert_allclose(sock_xyz, (1.0, 0.4, 0.3), atol=1e-6)
        assert hangs is True

        # Move wall by +2.0 in Y: reference line, layers, AND socket move rigidly together (#199)!
        model.execute_bim_command("update_wall", {"wall_id": wall, "start": (0, 2.2), "end": (4, 2.2)})
        body_y, ref_y, layer_y, sock_xyz, hangs = inspect("moved")
        assert body_y == pytest.approx((2.0, 2.4), abs=1e-6)
        assert ref_y == pytest.approx(2.0, abs=1e-6)
        assert layer_y == pytest.approx((2.0, 2.4), abs=1e-6)
        np.testing.assert_allclose(sock_xyz, (1.0, 2.4, 0.3), atol=1e-6)
        assert hangs is True

        # Raise base_z by 0.5: socket moves up with the wall and stays attached.
        model.execute_bim_command("update_wall", {"wall_id": wall, "base_z": 0.5})
        _, _, _, sock_xyz, hangs = inspect("raised")
        np.testing.assert_allclose(sock_xyz, (1.0, 2.4, 0.8), atol=1e-6)
        assert hangs is True

        # Rotate wall 90 deg: socket rotates rigidly with the wall and stays attached.
        model.execute_bim_command("update_wall", {"wall_id": wall, "start": (0, 2.2), "end": (0, 6.2)})
        _, _, _, sock_xyz, hangs = inspect("rotated")
        np.testing.assert_allclose(sock_xyz, (-0.2, 3.2, 0.8), atol=1e-6)
        assert hangs is True

        # Undo restores raised -> moved -> height-only cleanly.
        model.undo()
        model.undo()
        model.undo()
        body_y, ref_y, layer_y, sock_xyz, hangs = inspect("undone", same_as="height")
        assert body_y == pytest.approx((0.0, 0.4), abs=1e-6)
        assert ref_y == pytest.approx(0.0, abs=1e-6)
        np.testing.assert_allclose(sock_xyz, (1.0, 0.4, 0.3), atol=1e-6)
        assert hangs is True


def test_issue_199_three_point_straight_axis_preserves_offset(tmp_path):
    """Finding #6: 3-point straight Axis polyline at y=0.1 keeps axis Y=0.1 across height edits."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        storey_at = Ref(model.by_id(int(at.storey)).ObjectPlacement.id)
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            root_e = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
            pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
            axes = lambda *c: new("IfcAxis2Placement3D", pt(*c), None, None)
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 4.0, 0.4),
                axes(2, 0.2, 0),
                new("IfcDirection", [0.0, 0.0, 1.0]),
                3.0,
            )
            line = new("IfcPolyline", [pt(0, 0.1), pt(2, 0.1), pt(4, 0.1)])
            place = new("IfcLocalPlacement", storey_at, axes(0, 0, 0))
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new("IfcShapeRepresentation", Ref(at.axis_context), "Axis", "Curve2D", [line]),
                    new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [solid]),
                ],
            )
            wall = root_e("IfcWall", "Wall3Pt", None, None, place, shape, None, E("SOLIDWALL"))
            layers = new(
                "IfcMaterialLayerSet",
                [new("IfcMaterialLayer", new("IfcMaterial", "Concrete", None, None), 0.4, None, None, None, None, None)],
                None,
                None,
            )
            root_e("IfcRelAssociatesMaterial", None, None, [wall], new("IfcMaterialLayerSetUsage", layers, E("AXIS2"), E("POSITIVE"), -0.1, None))
            root_e("IfcRelContainedInSpatialStructure", None, None, [wall], Ref(at.storey))

        model.execute_bim_command("update_wall", {"wall_id": wall, "height": 3.5})
        out = tmp_path / "three_pt_axis.ifc"
        model.save(out)
    _validate_ifc(out)
    f = ifcopenshell.open(str(out))
    w = f.by_type("IfcWall")[0]
    axis_rep = next(r for r in w.Representation.Representations if r.RepresentationIdentifier == "Axis")
    coords = [p.Coordinates for p in axis_rep.Items[0].Points]
    assert all(c[1] == pytest.approx(0.1, abs=1e-6) for c in coords)


# ---------------------------------------------------------------------------
# Issue #177: update_wall maintains/re-solves wall joints & unjoin_wall cleans partners
# ---------------------------------------------------------------------------


def test_issue_177_wall_joints_maintained_across_updates_and_clean_unjoin(tmp_path):
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        wall = lambda name, s, e, t=0.3: do(
            "create_straight_wall",
            storey_id=Ref(at.storey),
            start=s,
            end=e,
            base_z=0,
            thickness=t,
            height=3,
            name=name,
        )["wall_id"]

        a = wall("A", (0, 0), (5, 0))
        b = wall("B", (5, 0), (5, 4))
        c = wall("C", (5, 4), (0, 4))
        stem = wall("Stem", (2.5, 0), (2.5, 3), 0.2)

        do("join_walls", wall_a_id=a, wall_b_id=b)
        do("join_walls", wall_a_id=b, wall_b_id=c)
        do("join_walls", wall_a_id=a, wall_b_id=stem, mode="t_butt")

        # Same thickness is a no-op that preserves all joints.
        do("update_wall", wall_id=a, thickness=0.3)
        assert set(model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"]) == {b, stem}

        # Making A thicker re-solves BOTH the L-miter (B start skew 0.15 -> 0.25) AND the T-butt (Stem starts at y=0.25).
        do("update_wall", wall_id=a, thickness=0.5)
        pa = model.execute_bim_query("recognize_wall_details", a)
        pb = model.execute_bim_query("recognize_wall_details", b)
        assert pa["end_skew"] == pytest.approx(-0.15)
        assert pb["start_skew"] == pytest.approx(0.25)
        assert set(pa["connected_wall_ids"]) == {b, stem}
        assert model.execute_bim_query("recognize_wall", stem)["start_local"][1] == pytest.approx(0.25)

        # Making A thinner again extends Stem back to y=0.15 and returns B start skew to 0.15.
        do("update_wall", wall_id=a, thickness=0.3)
        assert model.execute_bim_query("recognize_wall_details", b)["start_skew"] == pytest.approx(0.15)
        assert model.execute_bim_query("recognize_wall", stem)["start_local"][1] == pytest.approx(0.15)

        # Moving far end of A preserves A-B and A-Stem joints.
        do("update_wall", wall_id=a, start=(-1, 0))
        assert model.execute_bim_query("recognize_wall_details", a)["end_skew"] == pytest.approx(-0.15)
        assert set(model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"]) == {b, stem}

        # Moving A completely away drops A-B and A-Stem and squares BOTH A and B's start while keeping B-C!
        do("update_wall", wall_id=a, start=(0, -5), end=(5, -5))
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == []
        assert model.execute_bim_query("recognize_wall_details", a)["end_skew"] == pytest.approx(0.0)
        pb_after = model.execute_bim_query("recognize_wall_details", b)
        assert pb_after["start_skew"] == pytest.approx(0.0)
        assert pb_after["end_skew"] == pytest.approx(-0.15)
        assert pb_after["connected_wall_ids"] == [c]

        # Undo restores all joints and skews atomically.
        model.undo()
        assert set(model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"]) == {b, stem}
        assert model.execute_bim_query("recognize_wall_details", b)["start_skew"] == pytest.approx(0.15)

        # unjoin_wall(a) squares BOTH a and b's start without breaking b-c!
        do("unjoin_wall", wall_id=a)
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == []
        pb_unjoined = model.execute_bim_query("recognize_wall_details", b)
        assert pb_unjoined["start_skew"] == pytest.approx(0.0)
        assert pb_unjoined["end_skew"] == pytest.approx(-0.15)
        assert pb_unjoined["connected_wall_ids"] == [c]

        out = tmp_path / "joints.ifc"
        model.save(out)
    _validate_ifc(out)


def test_issue_177_l_butt_corner_re_solves_on_thickness_change(tmp_path):
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        a = do("create_straight_wall", storey_id=Ref(at.storey), start=(0, 0), end=(6, 0), base_z=0, thickness=0.2, height=3, name="A")["wall_id"]
        b = do("create_straight_wall", storey_id=Ref(at.storey), start=(0, 0), end=(0, 5), base_z=0, thickness=0.2, height=3, name="B")["wall_id"]
        win = do("place_hosted_window", wall_id=b, offset_along_wall=1.0, sill_height=0.9, width=0.8, height=1.2, frame_width=0.05, frame_depth=0.08, name="W")["window_id"]
        do("join_walls", wall_a_id=a, wall_b_id=b, mode="l_butt")
        assert model.execute_bim_query("recognize_wall", b)["start_local"] == pytest.approx([0.0, 0.1])
        assert model.execute_bim_query("recognize_hosted_window", win)["offset_along_wall"] == pytest.approx(0.9)

        # Increasing A's thickness from 0.2 to 0.4 trims B's start to y=0.2 and shifts its window offset by -0.1.
        do("update_wall", wall_id=a, thickness=0.4)
        assert model.execute_bim_query("recognize_wall_details", a)["connected_wall_ids"] == [b]
        assert model.execute_bim_query("recognize_wall", b)["start_local"] == pytest.approx([0.0, 0.2])
        assert model.execute_bim_query("recognize_hosted_window", win)["offset_along_wall"] == pytest.approx(0.8)

        out = tmp_path / "l_butt.ifc"
        model.save(out)
    _validate_ifc(out)


def test_issue_177_partner_t_joint_cascade_and_thickening_conflict(tmp_path):
    """Finding #4: re-solving A-B cleans up stale B-D T-joints and refuses thickening into parallel T-stem."""
    # Case 1: Moving A shortens B past D; stale B-D relation must be dropped cleanly.
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=3, name=n)["wall_id"]
        a, b, c, d = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("C", (5, 4), (0, 4)), w("D", (5, 1), (8, 1))
        do("join_walls", wall_a_id=a, wall_b_id=b)
        do("join_walls", wall_a_id=b, wall_b_id=c)
        do("join_walls", wall_a_id=b, wall_b_id=d, mode="t_butt")

        do("update_wall", wall_id=a, start=(0, 3), end=(5, 3))
        assert set(model.execute_bim_query("recognize_wall_details", b)["connected_wall_ids"]) == {a, c}
        assert model.execute_bim_query("recognize_wall_details", d)["connected_wall_ids"] == []
        out = tmp_path / "stale_cleaned.ifc"
        model.save(out)
    _validate_ifc(out)

    # Case 2: Thickening B into a parallel T-stem D on A refuses atomically with AmbiguousWallJunction.
    for mode in ("l_miter", "l_butt"):
        with slopifc.create("IFC4") as model:
            at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
            do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
            w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=12.0, name=n)["wall_id"]
            a, b, d = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("D", (4.65, 0), (4.65, 3))
            do("join_walls", wall_a_id=a, wall_b_id=b, mode=mode)
            do("join_walls", wall_a_id=a, wall_b_id=d, mode="t_butt")
            rev_before = model.get_revision()
            with pytest.raises(slopifc.IfcEditError):
                do("update_wall", wall_id=b, thickness=1.0)
            assert model.get_revision() == rev_before
            assert model.execute_bim_query("recognize_wall", b)["thickness"] == pytest.approx(0.3)


def test_issue_177_remove_product_squares_partner_end_and_keeps_other_joints(tmp_path):
    """Finding #5: remove_product(a) on A-B-C squares B's start while preserving B-C miter and undo/redo."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=3, name=n)["wall_id"]
        a, b, c = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("C", (5, 4), (0, 4))
        do("join_walls", wall_a_id=a, wall_b_id=b)
        do("join_walls", wall_a_id=b, wall_b_id=c)

        model.remove_product(a)
        db = model.execute_bim_query("recognize_wall_details", b)
        assert db["start_skew"] == pytest.approx(0.0)
        assert db["end_skew"] == pytest.approx(-0.15)
        assert db["connected_wall_ids"] == [c]

        out = tmp_path / "removed_partner.ifc"
        model.save(out)
        _validate_ifc(out)

        # Verify actual mesh of B starts square at y = 0.0 (not mitered -0.15..+0.15).
        ios = ifcopenshell.open(str(out))
        settings = ifcopenshell.geom.settings()
        settings.set("use-world-coords", True)
        v = np.array(ifcopenshell.geom.create_shape(settings, ios.by_id(int(b))).geometry.verts).reshape(-1, 3)
        assert float(v[:, 1].min()) == pytest.approx(0.0, abs=1e-6)

        # Undo restores A and B's start miter cleanly.
        model.undo()
        db_undo = model.execute_bim_query("recognize_wall_details", b)
        assert db_undo["start_skew"] == pytest.approx(0.15)
        assert set(db_undo["connected_wall_ids"]) == {a, c}


# ---------------------------------------------------------------------------
# Round-2 edge-case regressions (PR #354)
# ---------------------------------------------------------------------------


def test_round2_mixed_placement_branches_and_bent_axis(tmp_path):
    """Round-2 #1 & #6: mixed placement branches carry sockets without dragging unrelated products; bent Axis rejected."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        storey_at = Ref(model.by_id(int(at.storey)).ObjectPlacement.id)
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            root_e = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
            pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
            axes = lambda *c: new("IfcAxis2Placement3D", pt(*c), None, None)
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 4.0, 0.4),
                axes(2, 0.2, 0),
                new("IfcDirection", [0.0, 0.0, 1.0]),
                3.0,
            )
            line = new("IfcPolyline", [pt(0, 0), pt(4, 0)])
            place = new("IfcLocalPlacement", storey_at, axes(0, 0, 0))
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new("IfcShapeRepresentation", Ref(at.axis_context), "Axis", "Curve2D", [line]),
                    new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [solid]),
                ],
            )
            wall = root_e("IfcWall", "W", None, None, place, shape, None, E("SOLIDWALL"))
            socket = root_e("IfcOutlet", "Socket", None, None, new("IfcLocalPlacement", place, axes(1, 0.4, 0.3)), None, None, None)
            root_e("IfcRelContainedInSpatialStructure", None, None, [wall, socket], Ref(at.storey))
        base_ifc = tmp_path / "base_mixed.ifc"
        model.save(base_ifc)

    cases = [
        ("IfcWall", False, True, 0.0),
        ("IfcWall", True, True, 0.0),
        ("IfcBuildingElementProxy", False, False, 2.0),
        ("IfcBuildingElementProxy", True, True, 0.0),
        ("IfcFlowTerminal", False, False, 2.0),
        ("IfcWindow", False, True, 0.0),
    ]
    for typ, direct, expect_shared, expect_extra_dy in cases:
        f = ifcopenshell.open(str(base_ifc))
        w = f.by_type("IfcWall")[0]
        W = w.ObjectPlacement
        loc = W if direct else f.createIfcLocalPlacement(W, f.createIfcAxis2Placement3D(f.createIfcCartesianPoint((3.0, 0.4, 0.8))))
        extra = f.create_entity(typ, GlobalId=ifcopenshell.guid.new(), Name="extra", ObjectPlacement=loc)
        rs = f.by_type("IfcRelContainedInSpatialStructure")[0]
        rs.RelatedElements = rs.RelatedElements + (extra,)
        in_path = tmp_path / f"in_{typ}_{direct}.ifc"
        out_path = tmp_path / f"out_{typ}_{direct}.ifc"
        f.write(str(in_path))
        before_y = float(ifcopenshell.util.placement.get_local_placement(loc)[1, 3])
        with slopifc.open_for_edit(in_path) as model:
            assert model.execute_bim_query("recognize_wall", w.id())["shared_placement"] is expect_shared
            model.execute_bim_command("update_wall", {"wall_id": w.id(), "start": (0, 2.2), "end": (4, 2.2)})
            model.save(out_path)
        _validate_ifc(out_path)
        g = ifcopenshell.open(str(out_path))
        after_y = float(ifcopenshell.util.placement.get_local_placement(g.by_id(extra.id()).ObjectPlacement)[1, 3])
        sock_y = float(ifcopenshell.util.placement.get_local_placement(g.by_type("IfcOutlet")[0].ObjectPlacement)[1, 3])
        assert after_y - before_y == pytest.approx(expect_extra_dy, abs=1e-6)
        assert sock_y == pytest.approx(2.4, abs=1e-6)

    # Bent 3-point Axis must be rejected instead of silently straightened.
    f = ifcopenshell.open(str(base_ifc))
    w = f.by_type("IfcWall")[0]
    axis_rep = next(r for r in w.Representation.Representations if r.RepresentationIdentifier == "Axis")
    axis_rep.Items[0].Points = (
        f.createIfcCartesianPoint((0.0, 0.1)),
        f.createIfcCartesianPoint((2.0, 0.25)),
        f.createIfcCartesianPoint((4.0, 0.1)),
    )
    bent_path = tmp_path / "bent_axis.ifc"
    f.write(str(bent_path))
    with slopifc.open_for_edit(bent_path) as model:
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("update_wall", {"wall_id": w.id(), "height": 3.5})


def test_round2_centered_foreign_wall_height_preserves_socket_x(tmp_path):
    """Round-2 #2: height edit on a centered (X=-2..2) foreign wall preserves local X origin and socket X."""
    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        storey_at = Ref(model.by_id(int(at.storey)).ObjectPlacement.id)
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            root_e = lambda kind, *a: new(kind, slopifc.generate_global_id(), None, *a)
            pt = lambda *c: new("IfcCartesianPoint", [float(v) for v in c])
            axes = lambda *c: new("IfcAxis2Placement3D", pt(*c), None, None)
            solid = new(
                "IfcExtrudedAreaSolid",
                new("IfcRectangleProfileDef", E("AREA"), None, None, 4.0, 0.4),
                axes(0, 0.2, 0),
                new("IfcDirection", [0.0, 0.0, 1.0]),
                3.0,
            )
            line = new("IfcPolyline", [pt(-2, 0), pt(2, 0)])
            place = new("IfcLocalPlacement", storey_at, axes(0, 0, 0))
            shape = new(
                "IfcProductDefinitionShape",
                None,
                None,
                [
                    new("IfcShapeRepresentation", Ref(at.axis_context), "Axis", "Curve2D", [line]),
                    new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [solid]),
                ],
            )
            wall = root_e("IfcWall", "Centered", None, None, place, shape, None, E("SOLIDWALL"))
            socket = root_e("IfcOutlet", "Socket", None, None, new("IfcLocalPlacement", place, axes(1, 0.4, 0.3)), None, None, None)
            root_e("IfcRelContainedInSpatialStructure", None, None, [wall, socket], Ref(at.storey))

        model.execute_bim_command("update_wall", {"wall_id": wall, "height": 3.5})
        out = tmp_path / "centered_x.ifc"
        model.save(out)
    _validate_ifc(out)
    f = ifcopenshell.open(str(out))
    w = f.by_type("IfcWall")[0]
    so = f.by_type("IfcOutlet")[0]
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)
    v = np.array(ifcopenshell.geom.create_shape(settings, w).geometry.verts).reshape(-1, 3)
    assert float(v[:, 0].min()) == pytest.approx(-2.0, abs=1e-6)
    assert float(v[:, 0].max()) == pytest.approx(2.0, abs=1e-6)
    assert float(v[:, 2].max()) == pytest.approx(3.5, abs=1e-6)
    assert ifcopenshell.util.placement.get_local_placement(w.ObjectPlacement)[:3, 3] == pytest.approx([0.0, 0.0, 0.0], abs=1e-6)
    assert ifcopenshell.util.placement.get_local_placement(so.ObjectPlacement)[:3, 3] == pytest.approx([1.0, 0.4, 0.3], abs=1e-6)


def test_round2_t_stem_thickening_conflict_and_66_stems(tmp_path):
    """Round-2 #3 & #4: thickening T-stem rejects overlapping footprints; >64 T-stems all update."""
    for mode in ("l_miter", "l_butt"):
        for side in ("corner", "stem"):
            with slopifc.create("IFC4") as model:
                at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
                do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
                w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=12.0, name=n)["wall_id"]
                a, b, d = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("D", (4.65, 0), (4.65, 3))
                do("join_walls", wall_a_id=a, wall_b_id=b, mode=mode)
                do("join_walls", wall_a_id=a, wall_b_id=d, mode="t_butt")
                rev = model.get_revision()
                with pytest.raises(slopifc.IfcEditError):
                    do("update_wall", wall_id=b if side == "corner" else d, thickness=1.0)
                assert model.get_revision() == rev

    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        host = do("create_straight_wall", storey_id=Ref(at.storey), start=(0, 0), end=(70, 0), base_z=0, thickness=0.3, height=3, name="Host")["wall_id"]
        stems = []
        for idx in range(66):
            x = float(idx + 2)
            sid = do("create_straight_wall", storey_id=Ref(at.storey), start=(x, 0), end=(x, 3), base_z=0, thickness=0.2, height=3, name=f"S{idx}")["wall_id"]
            do("join_walls", wall_a_id=host, wall_b_id=sid, mode="t_butt")
            stems.append(sid)
        do("update_wall", wall_id=host, thickness=0.5)
        for sid in stems:
            assert model.execute_bim_query("recognize_wall", sid)["start_local"][1] == pytest.approx(0.25, abs=1e-6)
        out = tmp_path / "stems66.ifc"
        model.save(out)
    _validate_ifc(out)


def test_round2_remove_product_shared_rep_solid_point_and_style(tmp_path):
    """Round-2 #5: remove_product copy-on-writes shared PDS/solid/point and preserves styles/clips/T-joints."""
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)

    for mode in ("clipped", "tee", "style", "shared", "inner", "point"):
        with slopifc.create("IFC4") as model:
            at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
            do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
            w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=12.0, name=n)["wall_id"]
            a, b, c = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("C", (5, 4), (0, 4))
            do("join_walls", wall_a_id=a, wall_b_id=b)
            do("join_walls", wall_a_id=b, wall_b_id=c)
            if mode == "clipped":
                r = do("create_gable_roof", storey_id=Ref(at.storey), ridge_start=(5, -1), ridge_end=(5, 5), span=4, eave_z=2.5, thickness=0.2, pitch_radians=0.4, name="G")["wall_id"]
                do("clip_wall_to_roof", wall_id=b, roof_id=r)
            if mode == "tee":
                d = w("D", (5, 1), (8, 1))
                do("join_walls", wall_a_id=b, wall_b_id=d, mode="t_butt")
            in_path = tmp_path / f"del_{mode}.ifc"
            model.save(in_path)

        f = ifcopenshell.open(str(in_path))
        wb = f.by_id(int(b))
        body = next(r for r in wb.Representation.Representations if r.RepresentationIdentifier == "Body")
        item = body.Items[0]
        other = None
        si = None
        layer = None
        ref_poly = None
        orig_pt = None
        if mode in ("shared", "inner", "point"):
            pl = f.createIfcLocalPlacement(wb.ObjectPlacement.PlacementRelTo, f.createIfcAxis2Placement3D(f.createIfcCartesianPoint((10.0, 10.0, 0.0))))
            rep = wb.Representation
            if mode == "inner":
                r = f.createIfcShapeRepresentation(body.ContextOfItems, "Body", "SweptSolid", [item])
                rep = f.createIfcProductDefinitionShape(None, None, [r])
            if mode == "point":
                pt_ent = item.SweptArea.OuterCurve.Points[0]
                orig_pt = pt_ent.Coordinates
                ref_poly = f.createIfcPolyline([pt_ent, f.createIfcCartesianPoint((10.0, 10.0))])
            else:
                other = f.create_entity("IfcWall", GlobalId=ifcopenshell.guid.new(), ObjectPlacement=pl, Representation=rep)
                rel = f.by_type("IfcRelContainedInSpatialStructure")[0]
                rel.RelatedElements = rel.RelatedElements + (other,)
        if mode == "style":
            col = f.createIfcColourRgb(None, 0.2, 0.3, 0.4)
            sh = f.createIfcSurfaceStyleShading(col, None)
            st = f.createIfcSurfaceStyle("styled", "BOTH", [sh])
            si = f.createIfcStyledItem(item, [st], None)
            layer = f.createIfcPresentationLayerAssignment("layer", None, [body], None)
        f.write(str(in_path))

        other_before = (
            np.array(ifcopenshell.geom.create_shape(settings, f.by_id(other.id())).geometry.verts).reshape(-1, 3)
            if other is not None
            else None
        )
        out_path = tmp_path / f"after_del_{mode}.ifc"
        with slopifc.open_for_edit(in_path) as model:
            before_db = model.execute_bim_query("recognize_wall_details", b)
            model.remove_product(a)
            after_db = model.execute_bim_query("recognize_wall_details", b)
            assert after_db["start_skew"] == pytest.approx(0.0)
            assert after_db["end_skew"] == pytest.approx(-0.15)
            if mode == "clipped":
                assert after_db["clip_count"] == 2
            model.save(out_path)
            model.undo()
            assert model.execute_bim_query("recognize_wall_details", b)["start_skew"] == pytest.approx(before_db["start_skew"])
            model.redo()
            assert model.execute_bim_query("recognize_wall_details", b)["start_skew"] == pytest.approx(0.0)

        _validate_ifc(out_path)
        g = ifcopenshell.open(str(out_path))
        vb = np.array(ifcopenshell.geom.create_shape(settings, g.by_id(int(b))).geometry.verts).reshape(-1, 3)
        assert float(vb[:, 1].min()) == pytest.approx(0.0, abs=1e-6)
        if other is not None:
            other_after = np.array(ifcopenshell.geom.create_shape(settings, g.by_id(other.id())).geometry.verts).reshape(-1, 3)
            assert np.allclose(other_before, other_after)
        if mode == "style":
            assert g.by_id(si.id()).Item.id() == item.id()
            assert g.by_id(layer.id()).AssignedItems[0].id() == body.id()
        if mode == "point":
            assert g.by_id(ref_poly.id()).Points[0].Coordinates == orig_pt


def test_round2_gable_wall_leaves_roof_and_returns_reclips(tmp_path):
    """Round-2 #7: moving a gable-clipped wall outside the roof footprint and back preserves both slopes."""
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)

    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        roof = do(
            "create_gable_roof",
            storey_id=Ref(at.storey),
            ridge_start=(0, 0),
            ridge_end=(5, 0),
            span=4,
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.4,
            name="G",
        )["wall_id"]
        wall = do("create_straight_wall", storey_id=Ref(at.storey), start=(0, -1), end=(9, -1), base_z=0, thickness=0.2, height=3.0, name="W")["wall_id"]
        do("clip_wall_to_roof", wall_id=wall, roof_id=roof)
        do("update_wall", wall_id=wall, height=8.0)

        for idx, (y, expect_clips, expect_under_z) in enumerate([(-1, 2, 2.965073), (1, 2, 2.965073), (3, 0, 8.0), (-1, 2, 2.965073)]):
            do("update_wall", wall_id=wall, start=(0, y), end=(9, y))
            assert model.execute_bim_query("recognize_wall_details", wall)["clip_count"] == expect_clips
            out = tmp_path / f"gable_move_{idx}.ifc"
            model.save(out)
            _validate_ifc(out)
            f = ifcopenshell.open(str(out))
            assert len(f.by_type("IfcPolygonalBoundedHalfSpace")) == 2
            vi = np.array(ifcopenshell.geom.create_shape(settings, f.by_id(int(wall))).geometry.verts).reshape(-1, 3)
            assert float(vi[vi[:, 0] < 4.9, 2].max()) == pytest.approx(expect_under_z, abs=1e-4)
            assert float(vi[:, 2].max()) == pytest.approx(8.0, abs=1e-4)
            with slopifc.open(out) as rd:
                geom = rd.prepare_geometry()
                vs = np.vstack(
                    [
                        geom.instance_mesh(i).vertices.copy()
                        for i, r in enumerate(geom.instances.entity_indices)
                        if int(geom.entities.express_ids[int(r)]) == int(wall)
                    ]
                )
                assert float(vs[vs[:, 0] < 4.9, 2].max()) == pytest.approx(expect_under_z, abs=1e-4)
                assert float(vs[:, 2].max()) == pytest.approx(8.0, abs=1e-4)


def test_round3_remove_product_shared_topology_styled_and_layered(tmp_path):
    """Round-3 #1, #2, #3: copy-on-write clones IfcTopologyRepresentation, IfcStyledItem, and layer assignments."""
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)

    for mode in ("shared_topo_styled", "inner_styled"):
        with slopifc.create("IFC4") as model:
            at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
            do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
            w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=3.0, name=n)["wall_id"]
            a, b, c = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("C", (5, 4), (0, 4))
            do("join_walls", wall_a_id=a, wall_b_id=b)
            do("join_walls", wall_a_id=b, wall_b_id=c)
            in_path = tmp_path / f"r3_{mode}.ifc"
            model.save(in_path)

        f = ifcopenshell.open(str(in_path))
        wb = f.by_id(int(b))
        body = next(r for r in wb.Representation.Representations if r.RepresentationIdentifier == "Body")
        item = body.Items[0]

        topo = None
        if mode == "shared_topo_styled":
            vpt = f.createIfcVertexPoint(f.createIfcCartesianPoint((0.0, 0.0, 0.0)))
            topo = f.createIfcTopologyRepresentation(body.ContextOfItems, "Reference", "Vertex", [vpt])
            wb.Representation.Representations = wb.Representation.Representations + (topo,)

        col = f.createIfcColourRgb(None, 0.2, 0.5, 0.8)
        sh = f.createIfcSurfaceStyleShading(col, None)
        st = f.createIfcSurfaceStyle("WallMat", "BOTH", [sh])
        si = f.createIfcStyledItem(item, [st], "WallStyleName")
        axis_rep = next(r for r in wb.Representation.Representations if r.RepresentationIdentifier == "Axis")
        layer_items = [body, item, axis_rep] if mode == "shared_topo_styled" else [body, item]
        layer = f.createIfcPresentationLayerAssignment("WallsLayer", None, layer_items, None)

        pl = f.createIfcLocalPlacement(
            wb.ObjectPlacement.PlacementRelTo,
            f.createIfcAxis2Placement3D(f.createIfcCartesianPoint((10.0, 10.0, 0.0))),
        )
        if mode == "shared_topo_styled":
            rep = wb.Representation
        else:
            other_body = f.createIfcShapeRepresentation(body.ContextOfItems, "Body", "SweptSolid", [item])
            rep = f.createIfcProductDefinitionShape(None, None, [other_body])
        other = f.create_entity("IfcWall", GlobalId=ifcopenshell.guid.new(), Name="Other", ObjectPlacement=pl, Representation=rep)
        rel = f.by_type("IfcRelContainedInSpatialStructure")[0]
        rel.RelatedElements = rel.RelatedElements + (other,)
        f.write(str(in_path))

        other_before = np.array(ifcopenshell.geom.create_shape(settings, f.by_id(other.id())).geometry.verts).reshape(-1, 3)

        out1 = tmp_path / f"r3_after_a_{mode}.ifc"
        out2 = tmp_path / f"r3_after_c_{mode}.ifc"
        out_undo = tmp_path / f"r3_undo_{mode}.ifc"
        out_redo = tmp_path / f"r3_redo_{mode}.ifc"
        with slopifc.open_for_edit(in_path) as model:
            model.remove_product(a)
            if mode == "inner_styled":
                assert model.execute_bim_query("recognize_wall_details", b)["start_skew"] == pytest.approx(0.0)
                assert model.execute_bim_query("recognize_wall_details", b)["end_skew"] == pytest.approx(-0.15)
            model.save(out1)

            # Second deletion + undo/redo cycle verifies stability under repeated deletes.
            model.remove_product(c)
            if mode == "inner_styled":
                assert model.execute_bim_query("recognize_wall_details", b)["end_skew"] == pytest.approx(0.0)
            model.save(out2)

            model.undo()
            model.undo()
            model.save(out_undo)
            model.redo()
            model.redo()
            model.save(out_redo)

        _validate_ifc(out1)
        _validate_ifc(out2)
        assert out_redo.read_bytes() == out2.read_bytes()
        for out_p, expect_max_y in ((out1, 4.15), (out2, 4.0), (out_redo, 4.0)):
            g = ifcopenshell.open(str(out_p))
            gb = g.by_id(int(b))
            go = g.by_id(other.id())
            vb = np.array(ifcopenshell.geom.create_shape(settings, gb).geometry.verts).reshape(-1, 3)
            assert float(vb[:, 1].min()) == pytest.approx(0.0, abs=1e-6)
            assert float(vb[:, 1].max()) == pytest.approx(expect_max_y, abs=1e-6)
            gb_body = next(r for r in gb.Representation.Representations if r.RepresentationIdentifier == "Body")
            go_body = next(r for r in go.Representation.Representations if r.RepresentationIdentifier == "Body")
            gb_item = gb_body.Items[0]
            go_item = go_body.Items[0]
            assert gb_item.id() != go_item.id()

            # Both walls keep IfcStyledItem pointing to the same IfcSurfaceStyle and Name.
            b_styles = [s for s in g.by_type("IfcStyledItem") if s.Item and s.Item.id() == gb_item.id()]
            o_styles = [s for s in g.by_type("IfcStyledItem") if s.Item and s.Item.id() == go_item.id()]
            assert len(b_styles) == 1 and len(o_styles) == 1
            assert b_styles[0].Name == "WallStyleName" and o_styles[0].Name == "WallStyleName"
            assert b_styles[0].Styles[0].id() == st.id() and o_styles[0].Styles[0].id() == st.id()
            assert o_styles[0].id() == si.id()

            # Layer contains both walls' items (and both Body + Topology reps when shared PDS was cloned).
            assigned_ids = {x.id() for x in g.by_id(layer.id()).AssignedItems}
            assert gb_item.id() in assigned_ids and go_item.id() in assigned_ids
            assert gb_body.id() in assigned_ids
            if mode == "shared_topo_styled":
                assert go_body.id() in assigned_ids
                gb_axis = next(r for r in gb.Representation.Representations if r.RepresentationIdentifier == "Axis")
                go_axis = next(r for r in go.Representation.Representations if r.RepresentationIdentifier == "Axis")
                assert gb_axis.id() != go_axis.id()
                assert gb_axis.id() in assigned_ids and go_axis.id() in assigned_ids
                gb_topo = next(r for r in gb.Representation.Representations if r.is_a("IfcTopologyRepresentation"))
                go_topo = next(r for r in go.Representation.Representations if r.is_a("IfcTopologyRepresentation"))
                assert gb_topo.id() != go_topo.id()

            other_after = np.array(ifcopenshell.geom.create_shape(settings, go).geometry.verts).reshape(-1, 3)
            assert np.allclose(other_before, other_after)

        _validate_ifc(out_undo)
        gu = ifcopenshell.open(str(out_undo))
        vbu = np.array(ifcopenshell.geom.create_shape(settings, gu.by_id(int(b))).geometry.verts).reshape(-1, 3)
        assert float(vbu[:, 1].min()) == pytest.approx(-0.15, abs=1e-6)
        assert float(vbu[:, 1].max()) == pytest.approx(4.15, abs=1e-6)


def test_round4_profile_with_voids_point_styles_and_dry_run_preview(tmp_path):
    """Round-4 #1, #2, #3: preserve IfcArbitraryProfileDefWithVoids, clone point styles/layers, and match dry_run preview."""
    settings = ifcopenshell.geom.settings()
    settings.set("use-world-coords", True)

    with slopifc.create("IFC4") as model:
        at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        w = lambda n, s, e: do("create_straight_wall", storey_id=Ref(at.storey), start=s, end=e, base_z=0, thickness=0.3, height=3.0, name=n)["wall_id"]
        a, b, c = w("A", (0, 0), (5, 0)), w("B", (5, 0), (5, 4)), w("C", (5, 4), (0, 4))
        do("join_walls", wall_a_id=a, wall_b_id=b)
        do("join_walls", wall_a_id=b, wall_b_id=c)
        in_path = tmp_path / "r4_voids_points.ifc"
        model.save(in_path)

    f = ifcopenshell.open(str(in_path))
    wb = f.by_id(int(b))
    body = next(r for r in wb.Representation.Representations if r.RepresentationIdentifier == "Body")
    solid = body.Items[0]
    outer_poly = solid.SweptArea.OuterCurve
    # Replace profile with IfcArbitraryProfileDefWithVoids containing a 1.0 x 0.1 m inner void (0.3 m^3 removed).
    vp0 = f.createIfcCartesianPoint((1.5, -0.05))
    vp1 = f.createIfcCartesianPoint((2.5, -0.05))
    vp2 = f.createIfcCartesianPoint((2.5, 0.05))
    vp3 = f.createIfcCartesianPoint((1.5, 0.05))
    inner_poly = f.createIfcPolyline([vp0, vp1, vp2, vp3, vp0])
    void_prof = f.createIfcArbitraryProfileDefWithVoids("AREA", "VoidWall", outer_poly, [inner_poly])
    solid.SweptArea = void_prof

    # Attach style + layer directly to the start-end Cartesian point(s) that will be cloned.
    col = f.createIfcColourRgb(None, 0.9, 0.1, 0.1)
    pt_style = f.createIfcSurfaceStyle("PtStyle", "BOTH", [f.createIfcSurfaceStyleShading(col, None)])
    start_pts = [p for p in outer_poly.Points[:4] if p.Coordinates[0] < 2.0]
    assert len(start_pts) == 2
    orig_pt_styles = [f.createIfcStyledItem(p, [pt_style], f"PtS{i}") for i, p in enumerate(start_pts)]
    pt_layer = f.createIfcPresentationLayerAssignment("PtLayer", None, start_pts, None)

    # Share B's PDS with another wall so remove_product(a) triggers full copy-on-write cloning.
    pl = f.createIfcLocalPlacement(
        wb.ObjectPlacement.PlacementRelTo,
        f.createIfcAxis2Placement3D(f.createIfcCartesianPoint((10.0, 10.0, 0.0))),
    )
    other = f.create_entity("IfcWall", GlobalId=ifcopenshell.guid.new(), Name="Other", ObjectPlacement=pl, Representation=wb.Representation)
    rel = f.by_type("IfcRelContainedInSpatialStructure")[0]
    rel.RelatedElements = rel.RelatedElements + (other,)
    f.write(str(in_path))

    def mesh_volume(ios_file, ent_id):
        shape = ifcopenshell.geom.create_shape(settings, ios_file.by_id(ent_id)).geometry
        verts = np.array(shape.verts).reshape(-1, 3)
        faces = np.array(shape.faces).reshape(-1, 3)
        v0, v1, v2 = verts[faces[:, 0]], verts[faces[:, 1]], verts[faces[:, 2]]
        return float(abs(np.sum(np.einsum("ij,ij->i", v0, np.cross(v1, v2)))) / 6.0)

    vol_before = mesh_volume(f, int(b))
    assert vol_before == pytest.approx(3.3, abs=1e-4)

    dry_snap = tmp_path / "r4_after_dry.ifc"
    out_path = tmp_path / "r4_after_commit.ifc"
    with slopifc.open_for_edit(in_path) as model:
        rev0 = model.get_revision()
        preview = model.remove_product(a, dry_run=True)
        assert model.get_revision() == rev0
        model.save(dry_snap)

        commit = model.remove_product(a)
        assert len(preview.removed_ids) == len(commit.removed_ids)
        assert len(preview.updated_ids) == len(commit.updated_ids)
        assert len(preview.created) == len(commit.created)
        assert preview.removed_ids == commit.removed_ids
        model.save(out_path)

    # Dry-run left B's mitered geometry untouched (still 3.3 m^3 with minY == -0.15).
    fdry = ifcopenshell.open(str(dry_snap))
    vdry = np.array(ifcopenshell.geom.create_shape(settings, fdry.by_id(int(b))).geometry.verts).reshape(-1, 3)
    assert float(vdry[:, 1].min()) == pytest.approx(-0.15, abs=1e-6)

    # Committed output passes express_rules=True, preserves void (volume == 3.3 m^3, NOT 3.6 m^3),
    # squares B's start, keeps other's geometry/styles intact, and clones point styles & layer assignments.
    _validate_ifc(out_path)
    g = ifcopenshell.open(str(out_path))
    gb = g.by_id(int(b))
    go = g.by_id(other.id())
    gb_body = next(r for r in gb.Representation.Representations if r.RepresentationIdentifier == "Body")
    gb_prof = gb_body.Items[0].SweptArea
    assert gb_prof.is_a("IfcArbitraryProfileDefWithVoids")
    assert gb_prof.ProfileName == "VoidWall"
    assert len(gb_prof.InnerCurves) == 1
    assert mesh_volume(g, int(b)) == pytest.approx(3.3, abs=1e-4)
    assert mesh_volume(g, other.id()) == pytest.approx(3.3, abs=1e-4)

    vb = np.array(ifcopenshell.geom.create_shape(settings, gb).geometry.verts).reshape(-1, 3)
    assert float(vb[:, 1].min()) == pytest.approx(0.0, abs=1e-6)

    new_start_pts = [p for p in gb_prof.OuterCurve.Points[:4] if p.Coordinates[0] < 2.0]
    assert len(new_start_pts) == 2
    orig_start_ids = {p.id() for p in start_pts}
    new_start_ids = {p.id() for p in new_start_pts}
    assert new_start_ids.isdisjoint(orig_start_ids)

    assigned = {x.id() for x in g.by_id(pt_layer.id()).AssignedItems}
    assert orig_start_ids.issubset(assigned)
    assert new_start_ids.issubset(assigned)

    for pid in new_start_ids:
        pt_sis = [s for s in g.by_type("IfcStyledItem") if s.Item and s.Item.id() == pid]
        assert len(pt_sis) == 1
        assert pt_sis[0].Styles[0].id() == pt_style.id()
    for si in orig_pt_styles:
        assert g.by_id(si.id()).Item.id() in orig_start_ids
