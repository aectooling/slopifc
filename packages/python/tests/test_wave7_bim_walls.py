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
    ifcopenshell.validate.validate(f, logger)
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
                    (slopifc.generate_global_id(), None, "PrefabUnit", None, None, None, None, None, None, E("USERDEFINED")),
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

        def inspect(name):
            path = tmp_path / f"{sense}_{name}.ifc"
            model.save(path)
            _validate_ifc(path)
            f = ifcopenshell.open(str(path))
            w = f.by_type("IfcWall")[0]
            to_world = get_local_placement(w.ObjectPlacement)
            settings = ifcopenshell.geom.settings()
            settings.set("use-world-coords", True)
            y = np.array(ifcopenshell.geom.create_shape(settings, w).geometry.verts).reshape(-1, 3)[:, 1]
            axis_rep = next(r for r in w.Representation.Representations if r.RepresentationIdentifier == "Axis")
            axis_pt = axis_rep.Items[0].Points[0].Coordinates
            usage = f.by_type("IfcMaterialLayerSetUsage")[0]
            ref_y = float((to_world @ [*axis_pt, 0, 1])[1])
            sign = 1.0 if usage.DirectionSense == "POSITIVE" else -1.0
            layer_a = ref_y + usage.OffsetFromReferenceLine
            layer_b = layer_a + sign * 0.4
            s = f.by_type("IfcOutlet")[0].ObjectPlacement
            return (
                (float(y.min()), float(y.max())),
                ref_y,
                (min(layer_a, layer_b), max(layer_a, layer_b)),
                s.PlacementRelTo == w.ObjectPlacement,
            )

        # Height change: placement, reference line, layers, and socket attachment all stay intact.
        model.execute_bim_command("update_wall", {"wall_id": wall, "height": 3.5})
        body_y, ref_y, layer_y, hangs = inspect("height")
        assert body_y == pytest.approx((0.0, 0.4), abs=1e-6)
        assert ref_y == pytest.approx(0.0, abs=1e-6)
        assert layer_y == pytest.approx((0.0, 0.4), abs=1e-6)
        assert hangs is True

        # Move wall by +2.0 in Y: reference line and layers stay aligned with the moved body.
        model.execute_bim_command("update_wall", {"wall_id": wall, "start": (0, 2.2), "end": (4, 2.2)})
        body_y, ref_y, layer_y, _ = inspect("moved")
        assert body_y == pytest.approx((2.0, 2.4), abs=1e-6)
        assert ref_y == pytest.approx(2.0, abs=1e-6)
        assert layer_y == pytest.approx((2.0, 2.4), abs=1e-6)

        # Undo restores height-only state with socket still hanging on wall.
        model.undo()
        body_y, ref_y, layer_y, hangs = inspect("undone")
        assert body_y == pytest.approx((0.0, 0.4), abs=1e-6)
        assert ref_y == pytest.approx(0.0, abs=1e-6)
        assert hangs is True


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
