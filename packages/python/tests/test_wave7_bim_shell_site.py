"""Regression tests for wave 7 BIM shell, storey & curtain wall fixes (#232, #216, #213, #211, #203, #202)."""

from __future__ import annotations

import math

import pytest
import slopifc
from slopifc import Enumeration as E, Ref, TypedValue


def _validate_ifcopenshell(ifc_bytes: bytes) -> None:
    ifcopenshell = pytest.importorskip("ifcopenshell")
    import ifcopenshell.validate

    parsed = ifcopenshell.file.from_string(ifc_bytes.decode("utf-8"))
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(parsed, logger, express_rules=True)
    if logger.statements:
        raise AssertionError(logger.statements)


def _world_z(placement) -> float:
    z = 0.0
    cur = placement
    while cur is not None:
        z += float(cur.RelativePlacement.Location.Coordinates[2])
        cur = cur.PlacementRelTo
    return z


def _world_origin(placement) -> tuple[float, float, float]:
    x = y = z = 0.0
    cur = placement
    while cur is not None:
        coords = cur.RelativePlacement.Location.Coordinates
        x += float(coords[0])
        y += float(coords[1])
        z += float(coords[2])
        cur = cur.PlacementRelTo
    return (x, y, z)


# ------------------------------------------------------------------ #232


@pytest.mark.parametrize("placed", [None, "the pan", "the storey"])
def test_issue_232_update_storey_moves_nested_ports_ifc4(placed: str | None):
    """#232: update_storey moves ports nested via IfcRelNests whether placed on the element or storey."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "Ground"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            storey_pl = model.by_id(at.storey).ObjectPlacement
            pan_pl = place(storey_pl, 1.0, 1.0, 0.0)
            pan = new(
                "IfcSanitaryTerminal",
                guid(),
                None,
                "Pan",
                None,
                None,
                pan_pl,
                None,
                None,
                E("TOILETPAN"),
            )
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [pan], Ref(at.storey))
            if placed is not None:
                port_parent = pan_pl if placed == "the pan" else storey_pl
                port = new(
                    "IfcDistributionPort",
                    guid(),
                    None,
                    "Outlet",
                    None,
                    None,
                    place(port_parent, 0.0, 0.2, 0.2),
                    None,
                    E("SOURCE"),
                    E("PIPE"),
                    E("SEWAGE"),
                )
                new("IfcRelNests", guid(), None, None, None, pan, [port])

        rec = model.execute_bim_query("recognize_storey", at.storey)
        assert rec["shared_placement"] is False
        before_bytes = model.save_buffered().bytes

        model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": 3.0})
        zs = {
            e.Name: round(_world_z(e.ObjectPlacement), 6)
            for kind in ("IfcSanitaryTerminal", "IfcDistributionPort")
            for e in model.by_type(kind)
        }
        expected = {"Pan": 3.0} if placed is None else {"Pan": 3.0, "Outlet": 3.2}
        assert zs == expected
        after_bytes = model.save_buffered().bytes
        _validate_ifcopenshell(after_bytes)

        model.undo()
        assert model.save_buffered().bytes == before_bytes
        model.redo()
        assert model.save_buffered().bytes == after_bytes


@pytest.mark.parametrize("placed", ["the pan", "the storey"])
def test_issue_232_update_storey_moves_ports_ifc2x3(placed: str):
    """#232: IFC2X3 ports linked via IfcRelConnectsPortToElement also move with their storey."""
    with slopifc.create("IFC2X3", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "Ground"},
            owner={
                "person": "Test",
                "organization": "Org",
                "application": "App",
                "application_identifier": "app",
                "application_version": "1",
                "timestamp": 0,
            },
        ).created_ids.bootstrap
        oh = Ref(at.owner_history)
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            storey_pl = model.by_id(at.storey).ObjectPlacement
            pan_pl = place(storey_pl, 1.0, 1.0, 0.0)
            pan = new(
                "IfcFlowTerminal",
                guid(),
                oh,
                "Pan",
                None,
                None,
                pan_pl,
                None,
                None,
            )
            new("IfcRelContainedInSpatialStructure", guid(), oh, None, None, [pan], Ref(at.storey))
            port_parent = pan_pl if placed == "the pan" else storey_pl
            port = new(
                "IfcDistributionPort",
                guid(),
                oh,
                "Outlet",
                None,
                None,
                place(port_parent, 0.0, 0.2, 0.2),
                None,
                E("SOURCE"),
            )
            new("IfcRelConnectsPortToElement", guid(), oh, None, None, port, pan)

        model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": 3.0})
        zs = {
            e.Name: round(_world_z(e.ObjectPlacement), 6)
            for kind in ("IfcFlowTerminal", "IfcDistributionPort")
            for e in model.by_type(kind)
        }
        assert zs == {"Pan": 3.0, "Outlet": 3.2}
        _validate_ifcopenshell(model.save_buffered().bytes)


def test_issue_232_foreign_nested_port_stays_put_and_mixed_branch_refuses():
    """#232: A port belonging to another storey is still treated as foreign (not dragged)."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "Ground"}
        ).created_ids.bootstrap
        upper = model.execute_bim_command(
            "create_storey", {"building_id": Ref(at.building), "name": "Upper", "elevation": 4.0}
        ).output["id"]
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            ground_pl = model.by_id(at.storey).ObjectPlacement
            upper_pl = model.by_id(upper).ObjectPlacement
            pan_ground_pl = place(ground_pl, 1.0, 0.0, 0.0)
            pan_ground = new("IfcSanitaryTerminal", guid(), None, "GroundPan", None, None, pan_ground_pl, None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [pan_ground], Ref(at.storey))

            pan_upper = new("IfcSanitaryTerminal", guid(), None, "UpperPan", None, None, place(upper_pl, 2.0, 0.0, 0.0), None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [pan_upper], Ref(upper))
            # Foreign port nested in UpperPan but placed directly on Ground storey's placement.
            foreign_port = new("IfcDistributionPort", guid(), None, "ForeignOutlet", None, None, place(ground_pl, 0.0, 0.0, 0.5), None, E("SOURCE"), E("PIPE"), E("SEWAGE"))
            new("IfcRelNests", guid(), None, None, None, pan_upper, [foreign_port])

        rec = model.execute_bim_query("recognize_storey", at.storey)
        assert rec["shared_placement"] is True
        model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": 2.0})
        zs = {
            e.Name: round(_world_z(e.ObjectPlacement), 6)
            for kind in ("IfcSanitaryTerminal", "IfcDistributionPort")
            for e in model.by_type(kind)
        }
        assert zs == {"GroundPan": 2.0, "UpperPan": 4.0, "ForeignOutlet": 0.5}

        # Mixed branch: a port nested in UpperPan placed on GroundPan's own placement must still be refused.
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            mixed_port = new(
                "IfcDistributionPort",
                guid(),
                None,
                "MixedOutlet",
                None,
                None,
                place(model.by_id(pan_ground.express_id).ObjectPlacement, 0.0, 0.0, 0.1),
                None,
                E("SOURCE"),
                E("PIPE"),
                E("SEWAGE"),
            )
            new("IfcRelNests", guid(), None, None, None, pan_upper, [mixed_port])
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": 2.5})


# ------------------------------------------------------------------ #216


def test_issue_216_updates_reclaim_replaced_solids_and_placements():
    """#216: Repeated update_wall/slab/roof/space/storey/gable_roof/curtain_wall leave entity count flat."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        counts = lambda: (
            len(model),
            len(model.by_type("IfcExtrudedAreaSolid")),
            len(model.by_type("IfcAxis2Placement3D")),
        )

        upper = do("create_storey", building_id=Ref(at.building), name="Upper", elevation=3.0)["id"]
        outline = [(0.0, 0.0), (4.0, 0.0), (4.0, 3.0), (0.0, 3.0)]
        wall = do("create_straight_wall", storey_id=upper, name="Wall", start=(0, 0), end=(4, 0), base_z=0, thickness=0.2, height=2.5)["wall_id"]
        slab = do("create_slab", storey_id=upper, name="Slab", outline=outline, base_z=-0.2, thickness=0.2)["id"]
        roof = do("create_roof", storey_id=upper, name="Roof", outline=outline, eave_z=2.5, thickness=0.2, pitch_radians=0.2, slope_direction=(0, 1))["id"]
        space = do("create_space", storey_id=upper, name="Room", outline=outline, base_z=0.0, height=2.5)["id"]
        gable = do("create_gable_roof", storey_id=upper, name="Gable", ridge_start=(10, 3), ridge_end=(16, 3), span=4.0, eave_z=2.5, thickness=0.2, pitch_radians=0.5)["wall_id"]
        cw = do("create_curtain_wall", storey_id=upper, start=(0, 6), end=(4, 6), base_z=0, height=2.5, columns=2, rows=2, mullion_width=0.05, mullion_depth=0.15, transom_height=0.05, panel_thickness=0.028, name="CW")["curtain_wall_id"]

        made = counts()
        saved_made = model.save_buffered().bytes

        for h in (2.6, 2.7, 2.8):
            do("update_wall", wall_id=wall, height=h)
        assert counts() == made

        for x in (5.0, 6.0, 7.0):
            do("update_slab", slab_id=slab, outline=[(0.0, 0.0), (x, 0.0), (x, 3.0), (0.0, 3.0)])
        assert counts() == made

        for pitch in (0.3, 0.4, 0.5):
            do("update_roof", roof_id=roof, pitch_radians=pitch)
        assert counts() == made

        for h in (2.6, 2.7, 2.8):
            do("update_space", space_id=space, height=h)
        assert counts() == made

        for span in (4.5, 5.0, 5.5):
            do("update_gable_roof", roof_id=gable, span=span)
        assert counts() == made

        for h in (2.7, 2.9, 3.1):
            do("update_curtain_wall", curtain_wall_id=cw, height=h)
        assert counts() == made

        for z in (3.1, 3.2, 3.3):
            do("update_storey", storey_id=upper, elevation=z)
        assert counts() == made

        assert model.purge_unreferenced().removed_ids == ()
        saved_after = model.save_buffered().bytes
        _validate_ifcopenshell(saved_after)

        for _ in range(21):
            model.undo()
        assert model.save_buffered().bytes == saved_made
        for _ in range(21):
            model.redo()
        assert model.save_buffered().bytes == saved_after


@pytest.mark.parametrize("kind", ["slab", "roof", "space"])
def test_issue_216_colored_shell_updates_reclaim_styled_solids(kind: str):
    """#216: Colored slab/roof/space updates reclaim old solids and IfcStyledItems cleanly."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        outline = [(0.0, 0.0), (4.0, 0.0), (4.0, 3.0), (0.0, 3.0)]
        style = {"body_rgba": (0.5, 0.5, 0.5, 1.0), "body_style_name": "Concrete"}
        if kind == "slab":
            elem_id = do("create_slab", storey_id=Ref(at.storey), name="Slab", outline=outline, base_z=-0.2, thickness=0.2, **style)["id"]
        elif kind == "roof":
            elem_id = do("create_roof", storey_id=Ref(at.storey), name="Roof", outline=outline, eave_z=2.5, thickness=0.2, pitch_radians=0.2, slope_direction=(0, 1), **style)["id"]
        else:
            elem_id = do("create_space", storey_id=Ref(at.storey), name="Room", outline=outline, base_z=0.0, height=2.5, **style)["id"]

        made = (
            len(model),
            len(model.by_type("IfcExtrudedAreaSolid")),
            len(model.by_type("IfcStyledItem")),
            len(model.by_type("IfcSurfaceStyle")),
        )
        for x in (5.0, 6.0, 7.0):
            new_outline = [(0.0, 0.0), (x, 0.0), (x, 3.0), (0.0, 3.0)]
            do(f"update_{kind}", **{f"{kind}_id": elem_id, "outline": new_outline})

        after = (
            len(model),
            len(model.by_type("IfcExtrudedAreaSolid")),
            len(model.by_type("IfcStyledItem")),
            len(model.by_type("IfcSurfaceStyle")),
        )
        assert after == made
        assert model.purge_unreferenced().removed_ids == ()
        _validate_ifcopenshell(model.save_buffered().bytes)


def test_issue_216_shared_slab_representation_retained_on_update():
    """#216: Updating one slab that shares its representation with another slab preserves the shared solid."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        outline = [(0.0, 0.0), (4.0, 0.0), (4.0, 3.0), (0.0, 3.0)]
        slab1 = do("create_slab", storey_id=Ref(at.storey), name="S1", outline=outline, base_z=0.0, thickness=0.2)["id"]
        slab2 = do("create_slab", storey_id=Ref(at.storey), name="S2", outline=outline, base_z=3.0, thickness=0.2)["id"]
        rep1 = model.by_id(slab1).Representation
        with model.transaction() as tx:
            tx.stage_attributes([(slab2, 6, Ref(rep1.id))])
        model.purge_unreferenced()

        assert model.execute_bim_query("recognize_slab", slab1)["shared_representation"] is True
        do("update_slab", slab_id=slab1, outline=[(0.0, 0.0), (6.0, 0.0), (6.0, 3.0), (0.0, 3.0)])
        assert model.by_id(slab1).Representation != rep1
        assert model.by_id(slab2).Representation == rep1
        assert model.execute_bim_query("recognize_slab", slab2)["outline"] == [[0.0, 0.0], [4.0, 0.0], [4.0, 3.0], [0.0, 3.0]]
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ #213


def test_issue_213_update_gable_roof_syncs_slab_names_and_preserves_overrides():
    """#213: update_gable_roof renames slabs still matching the roof's old name and preserves custom slab names."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        out = do(
            "create_gable_roof",
            storey_id=storey,
            name="House",
            ridge_start=(0, 3),
            ridge_end=(8, 3),
            span=6.0,
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.6,
        )
        roof_id = out["wall_id"]
        slab0, slab1 = out["opening_id"], out["window_id"]
        assert [model.by_id(i).Name for i in (roof_id, slab0, slab1)] == ["House", "House", "House"]

        # Normal rename updates roof and both matching slabs.
        before_rename = model.save_buffered().bytes
        do("update_gable_roof", roof_id=roof_id, name="Barn")
        assert [model.by_id(i).Name for i in (roof_id, slab0, slab1)] == ["Barn", "Barn", "Barn"]

        # Subsequent rename continues to sync.
        do("update_gable_roof", roof_id=roof_id, name="屋根")
        assert [model.by_id(i).Name for i in (roof_id, slab0, slab1)] == ["屋根", "屋根", "屋根"]

        # Custom user override on one slab is preserved while the matching slab updates.
        model.set_attribute(slab0, "Name", "South Slope")
        do("update_gable_roof", roof_id=roof_id, name="Studio", span=7.0)
        assert [model.by_id(i).Name for i in (roof_id, slab0, slab1)] == ["Studio", "South Slope", "Studio"]
        assert model.execute_bim_query("recognize_gable_roof", roof_id)["span"] == pytest.approx(7.0)
        _validate_ifcopenshell(model.save_buffered().bytes)

        # Undo all back to House.
        for _ in range(4):
            model.undo()
        assert model.save_buffered().bytes == before_rename


# ------------------------------------------------------------------ #211


def test_issue_211_update_roof_preserves_slope_direction_across_level():
    """#211: A roof flattened to pitch=0 retains its slope_direction when made sloping again."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        roof = do(
            "create_roof",
            storey_id=storey,
            name="Shed",
            outline=[(0, 0), (4, 0), (4, 3), (0, 3)],
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.2,
            slope_direction=(0, 1),
        )["id"]

        rec = model.execute_bim_query("recognize_roof", roof)
        assert rec["pitch_radians"] == pytest.approx(0.2)
        assert rec["slope_direction"] == pytest.approx([0.0, 1.0])

        do("update_roof", roof_id=roof, pitch_radians=0.0)
        rec = model.execute_bim_query("recognize_roof", roof)
        assert rec["pitch_radians"] == pytest.approx(0.0)
        assert rec["slope_direction"] == pytest.approx([0.0, 1.0])

        do("update_roof", roof_id=roof, pitch_radians=0.2)
        rec = model.execute_bim_query("recognize_roof", roof)
        assert rec["pitch_radians"] == pytest.approx(0.2)
        assert rec["slope_direction"] == pytest.approx([0.0, 1.0])

        # Explicit slope_direction alongside pitch_radians=0 is also preserved.
        inv_sqrt2 = 1.0 / math.sqrt(2.0)
        do("update_roof", roof_id=roof, pitch_radians=0.0, slope_direction=(-1.0, -1.0))
        rec = model.execute_bim_query("recognize_roof", roof)
        assert rec["pitch_radians"] == pytest.approx(0.0)
        assert rec["slope_direction"] == pytest.approx([-inv_sqrt2, -inv_sqrt2])

        do("update_roof", roof_id=roof, pitch_radians=0.25)
        rec = model.execute_bim_query("recognize_roof", roof)
        assert rec["pitch_radians"] == pytest.approx(0.25)
        assert rec["slope_direction"] == pytest.approx([-inv_sqrt2, -inv_sqrt2])

        # Creating a flat roof directly with a custom slope_direction preserves it too.
        flat = do(
            "create_roof",
            storey_id=storey,
            name="Flat",
            outline=[(6, 0), (10, 0), (10, 3), (6, 3)],
            eave_z=2.5,
            thickness=0.2,
            pitch_radians=0.0,
            slope_direction=(0, -1),
        )["id"]
        assert model.execute_bim_query("recognize_roof", flat)["slope_direction"] == pytest.approx([0.0, -1.0])
        do("update_roof", roof_id=flat, pitch_radians=0.15)
        assert model.execute_bim_query("recognize_roof", flat)["slope_direction"] == pytest.approx([0.0, -1.0])
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ #203


def test_issue_203_curtain_wall_with_removed_panes_stays_editable():
    """#203: Removing one or more panes keeps the curtain wall recognized and empty cells empty across updates."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        cw = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 0),
            end=(6, 0),
            base_z=0,
            height=3.6,
            columns=4,
            rows=2,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="Front",
        )
        cw_id = cw["curtain_wall_id"]
        plates = cw["plate_ids"]
        model.set_attributes(
            [{"express_id": pid, "name": "Name", "value": f"c{i // 2 + 1}r{i % 2 + 1}"} for i, pid in enumerate(plates)]
        )

        # Remove the last pane (col 4, row 2) AND an interior pane (col 2, row 1).
        model.remove_product(plates[7])
        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert (rec["columns"], rec["rows"]) == (4, 2)
        assert rec["plate_ids"] == plates[:7]

        # Undo and verify full recovery, then redo.
        model.undo()
        assert len(model.execute_bim_query("recognize_curtain_wall", cw_id)["plate_ids"]) == 8
        model.redo()

        model.remove_product(plates[2])  # col 2, row 1 (index 2)
        expected_remaining = [plates[0], plates[1], plates[3], plates[4], plates[5], plates[6]]
        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert rec["plate_ids"] == expected_remaining

        # Update height: empty cells stay empty, surviving panes keep their (col, row) positions.
        upd = do("update_curtain_wall", curtain_wall_id=cw_id, height=4.2)
        assert upd["plate_ids"] == expected_remaining
        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert rec["height"] == pytest.approx(4.2)
        assert rec["plate_ids"] == expected_remaining
        assert [model.by_id(pid).Name for pid in rec["plate_ids"]] == [
            "c1r1", "c1r2", "c2r2", "c3r1", "c3r2", "c4r1"
        ]

        # Expand rows 2 -> 3: previously emptied cells (2,1) and (4,2) remain empty, new row 3 gets 4 panes!
        upd_rows = do("update_curtain_wall", curtain_wall_id=cw_id, rows=3)
        assert len(upd_rows["plate_ids"]) == 10
        names_after_expand = [model.by_id(pid).Name for pid in upd_rows["plate_ids"]]
        assert names_after_expand == [
            "c1r1", "c1r2", "Panel",
            "c2r2", "Panel",
            "c3r1", "c3r2", "Panel",
            "c4r1", "Panel",
        ]
        _validate_ifcopenshell(model.save_buffered().bytes)


def test_issue_203_curtain_wall_with_all_panes_removed_and_room_detection():
    """#203: Even a 1x1 curtain wall with its sole pane removed stays recognized, updatable, and bounds rooms."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        for start, end in [((0, 0), (4, 0)), ((4, 0), (4, 4)), ((4, 4), (0, 4))]:
            do("create_straight_wall", storey_id=storey, start=start, end=end, base_z=0, thickness=0.2, height=3.0, name="W")
        cw = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 4),
            end=(0, 0),
            base_z=0,
            height=3.0,
            columns=1,
            rows=1,
            mullion_width=0.05,
            mullion_depth=0.2,
            transom_height=0.05,
            panel_thickness=0.028,
            name="OpenBay",
        )
        cw_id = cw["curtain_wall_id"]
        model.remove_product(cw["plate_ids"][0])

        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert (rec["columns"], rec["rows"], rec["plate_ids"]) == (1, 1, [])

        # Room boundary detection still works with the open curtain wall bay.
        room = model.execute_bim_query(
            "detect_room_boundary", {"storey_id": storey, "point": [2.0, 2.0], "include_curtain_walls": True}
        )
        assert cw_id in room["wall_ids"]

        # Updating height keeps 0 panes without leaking any geometry.
        upd = do("update_curtain_wall", curtain_wall_id=cw_id, height=3.5)
        assert upd["plate_ids"] == []
        assert model.execute_bim_query("recognize_curtain_wall", cw_id)["height"] == pytest.approx(3.5)

        # Adding a column with explicit panel_thickness populates the new column while keeping (1,1) empty.
        upd2 = do("update_curtain_wall", curtain_wall_id=cw_id, columns=2, panel_thickness=0.03)
        assert len(upd2["plate_ids"]) == 1
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ #202


def test_issue_202_update_curtain_wall_preserves_pane_and_transom_grid_slots():
    """#202: Changing rows/columns matches panes and transoms by (col, row), keeping IDs, GlobalIds, names & psets."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        cw = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 0),
            end=(6, 0),
            base_z=0,
            height=3.6,
            columns=4,
            rows=2,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="Front",
        )
        cw_id = cw["curtain_wall_id"]
        orig_plates = cw["plate_ids"]
        orig_mullions = cw["member_ids"][:5]
        orig_transoms = cw["member_ids"][5:]

        plate_meta: dict[tuple[int, int], tuple[int, str, str]] = {}
        transom_meta: dict[tuple[int, int], tuple[int, str, str]] = {}
        edits = []
        for col in range(4):
            for row in range(2):
                pid = orig_plates[col * 2 + row]
                label = f"column {col + 1}, row {row + 1}"
                edits.append({"express_id": pid, "name": "Name", "value": label})
                plate_meta[(col, row)] = (pid, model.by_id(pid).GlobalId, label)
            for row in range(3):
                tid = orig_transoms[col * 3 + row]
                label = f"transom {col + 1}/{row + 1}"
                edits.append({"express_id": tid, "name": "Name", "value": label})
                transom_meta[(col, row)] = (tid, model.by_id(tid).GlobalId, label)
        model.set_attributes(edits)

        # Attach a property set to pane (2, 1) (1-based) to verify pset identity stays in slot (1, 0).
        escape_pane_id = orig_plates[1 * 2 + 0]
        model.add_property_set({
            "products": [escape_pane_id],
            "name": "Pset_PlateCommon",
            "properties": [{"name": "FireRating", "value": TypedValue("IfcLabel", "EI60")}],
        })
        before_resize = model.save_buffered().bytes

        # Grow rows 2 -> 3: all 8 original panes and 12 original transoms stay at their exact (col, row).
        do("update_curtain_wall", curtain_wall_id=cw_id, rows=3)
        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert (rec["columns"], rec["rows"]) == (4, 3)
        assert rec["member_ids"][:5] == orig_mullions

        new_plates = rec["plate_ids"]
        new_transoms = rec["member_ids"][5:]
        for col in range(4):
            for row in range(3):
                pid = new_plates[col * 3 + row]
                ent = model.by_id(pid)
                if row < 2:
                    exp_id, exp_guid, exp_name = plate_meta[(col, row)]
                    assert (pid, ent.GlobalId, ent.Name) == (exp_id, exp_guid, exp_name)
                else:
                    assert ent.Name == "Panel"
            for row in range(4):
                tid = new_transoms[col * 4 + row]
                ent = model.by_id(tid)
                if row < 3:
                    exp_id, exp_guid, exp_name = transom_meta[(col, row)]
                    assert (tid, ent.GlobalId, ent.Name) == (exp_id, exp_guid, exp_name)
                else:
                    assert ent.Name == "Transom"

        # Escape pane pset is still on (col=1, row=0) -> index 1*3 + 0 = 3.
        assert new_plates[1 * 3 + 0] == escape_pane_id
        prop = model.find_property_by_name(escape_pane_id, "Pset_PlateCommon", "FireRating")
        assert prop is not None and model.by_id(prop.property).NominalValue.values == ("EI60",)
        after_grow = model.save_buffered().bytes
        _validate_ifcopenshell(after_grow)

        # Shrink columns 4 -> 2 while keeping rows 3, then shrink rows 3 -> 2:
        # surviving cells keep their exact IDs/GlobalIds/names/psets.
        do("update_curtain_wall", curtain_wall_id=cw_id, columns=2, rows=2)
        rec2 = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert (rec2["columns"], rec2["rows"]) == (2, 2)
        for col in range(2):
            for row in range(2):
                pid = rec2["plate_ids"][col * 2 + row]
                ent = model.by_id(pid)
                exp_id, exp_guid, exp_name = plate_meta[(col, row)]
                assert (pid, ent.GlobalId, ent.Name) == (exp_id, exp_guid, exp_name)
        prop2 = model.find_property_by_name(escape_pane_id, "Pset_PlateCommon", "FireRating")
        assert prop2 is not None and model.by_id(prop2.property).NominalValue.values == ("EI60",)

        # Simultaneous shrink columns + grow rows (2x2 -> 1x3, then undo/redo):
        do("update_curtain_wall", curtain_wall_id=cw_id, columns=1, rows=3)
        rec3 = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert (rec3["columns"], rec3["rows"]) == (1, 3)
        for row in range(2):
            pid = rec3["plate_ids"][row]
            exp_id, exp_guid, exp_name = plate_meta[(0, row)]
            assert (pid, model.by_id(pid).GlobalId, model.by_id(pid).Name) == (exp_id, exp_guid, exp_name)
        assert model.by_id(rec3["plate_ids"][2]).Name == "Panel"
        _validate_ifcopenshell(model.save_buffered().bytes)

        # Undo all 3 updates restores exact bytes before resize.
        for _ in range(3):
            model.undo()
        assert model.save_buffered().bytes == before_resize
        model.redo()
        assert model.save_buffered().bytes == after_grow


# ------------------------------------------------------------------ Round-1 Review Regressions


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2", "IFC2X3"])
@pytest.mark.parametrize("port_parent", ["world", "building"])
def test_review_232_world_and_building_relative_ports_move_with_storey(schema: str, port_parent: str):
    """#232 review: World- and building-relative ports move with update_storey across IFC4/IFC4X3_ADD2/IFC2X3."""
    with slopifc.create(schema, timestamp="2026-01-01T00:00:00Z") as model:
        owner = (
            {
                "person": "Test",
                "organization": "Org",
                "application": "App",
                "application_identifier": "app",
                "application_version": "1",
                "timestamp": 0,
            }
            if schema == "IFC2X3"
            else None
        )
        at = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "Ground"},
            owner=owner,
        ).created_ids.bootstrap
        oh = Ref(at.owner_history) if schema == "IFC2X3" else None
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            storey_pl = model.by_id(at.storey).ObjectPlacement
            building_pl = model.by_id(at.building).ObjectPlacement
            pan_pl = place(storey_pl, 1.0, 1.0, 0.0)
            if schema == "IFC2X3":
                pan = new("IfcFlowTerminal", guid(), oh, "Pan", None, None, pan_pl, None, None)
            else:
                pan = new("IfcSanitaryTerminal", guid(), oh, "Pan", None, None, pan_pl, None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), oh, None, None, [pan], Ref(at.storey))

            parent_ref = None if port_parent == "world" else building_pl
            port_pl = place(parent_ref, 1.0, 1.2, 0.2)
            if schema == "IFC2X3":
                port = new("IfcDistributionPort", guid(), oh, "Outlet", None, None, port_pl, None, E("SOURCE"))
                new("IfcRelConnectsPortToElement", guid(), oh, None, None, port, pan)
            else:
                port = new(
                    "IfcDistributionPort",
                    guid(),
                    oh,
                    "Outlet",
                    None,
                    None,
                    port_pl,
                    None,
                    E("SOURCE"),
                    E("PIPE"),
                    E("SEWAGE"),
                )
                new("IfcRelNests", guid(), oh, None, None, pan, [port])

        before_bytes = model.save_buffered().bytes
        pan_kind = "IfcFlowTerminal" if schema == "IFC2X3" else "IfcSanitaryTerminal"
        for elev, expected_port_z in [(3.0, 3.2), (-1.0, -0.8)]:
            model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": elev})
            zs = {
                e.Name: round(_world_z(e.ObjectPlacement), 6)
                for kind in (pan_kind, "IfcDistributionPort")
                for e in model.by_type(kind)
            }
            assert zs == {"Pan": elev, "Outlet": expected_port_z}

        after_bytes = model.save_buffered().bytes
        _validate_ifcopenshell(after_bytes)
        model.undo()
        model.undo()
        assert model.save_buffered().bytes == before_bytes
        model.redo()
        model.redo()
        assert model.save_buffered().bytes == after_bytes


def test_review_216_curtain_wall_last_pane_and_grid_axis_reclamation():
    """#216 review: Curtain wall shrink/regrow cycles and repeated grid axis updates keep entity counts flat."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output

        # 1. Grid axis endpoint updates 3x keep entity and polyline counts flat.
        grid = do(
            "create_grid",
            container_id=Ref(at.storey),
            name="Grid",
            u_axes=[{"tag": "A", "start": [0.0, 0.0], "end": [0.0, 1.0]}],
            v_axes=[{"tag": "1", "start": [0.0, 0.0], "end": [1.0, 0.0]}],
        )
        grid_made = (len(model), len(model.by_type("IfcPolyline")))
        for y in (2.0, 3.0, 4.0):
            do(
                "update_grid",
                grid_id=grid["grid_id"],
                u_axes=[{"axis_id": grid["u_axis_ids"][0], "tag": "A", "start": [0.0, 0.0], "end": [0.0, y]}],
            )
        assert (len(model), len(model.by_type("IfcPolyline"))) == grid_made
        assert model.purge_unreferenced().removed_ids == ()

        # 2. Curtain wall 2x1 -> remove pane 0 -> shrink to 1 col -> regrow to 2 cols (3 cycles) stays flat.
        cw = do(
            "create_curtain_wall",
            storey_id=Ref(at.storey),
            start=(0, 0),
            end=(4, 0),
            base_z=0,
            height=3.0,
            columns=2,
            rows=1,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="CW",
        )
        cw_id = cw["curtain_wall_id"]
        model.remove_product(cw["plate_ids"][0])

        empty_counts = []
        for _ in range(3):
            shrunk = do("update_curtain_wall", curtain_wall_id=cw_id, columns=1)
            assert shrunk["plate_ids"] == []
            empty_counts.append(
                (
                    len(model),
                    len(model.by_type("IfcRepresentationMap")),
                    len(model.by_type("IfcExtrudedAreaSolid")),
                    len(model.by_type("IfcStyledItem")),
                )
            )
            assert model.purge_unreferenced().removed_ids == ()
            regrown = do("update_curtain_wall", curtain_wall_id=cw_id, columns=2, panel_thickness=0.028)
            assert len(regrown["plate_ids"]) == 1
        assert empty_counts[0] == empty_counts[1] == empty_counts[2]
        _validate_ifcopenshell(model.save_buffered().bytes)


def test_review_203_empty_curtain_wall_regrow_and_mixed_spandrel_thickness():
    """#203 review: 0-pane curtain walls regrow without panel_thickness, and deeper spandrel panes are preserved."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output

        # 1. Remove all 8 panes from a 4x2 wall, then regrow rows=3 and columns=5 without panel_thickness.
        cw = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 0),
            end=(6, 0),
            base_z=0,
            height=3.6,
            columns=4,
            rows=2,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="EmptyRegrow",
        )
        cw_id = cw["curtain_wall_id"]
        for pid in cw["plate_ids"]:
            model.remove_product(pid)
        assert model.execute_bim_query("recognize_curtain_wall", cw_id)["plate_ids"] == []

        grown_rows = do("update_curtain_wall", curtain_wall_id=cw_id, rows=3)
        assert len(grown_rows["plate_ids"]) == 4
        rec_rows = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert rec_rows["panel_thickness"] > 0

        grown_cols = do("update_curtain_wall", curtain_wall_id=cw_id, columns=5)
        assert len(grown_cols["plate_ids"]) == 7

        # Overflowing dimensions and malformed pane coordinates fail cleanly without panicking.
        with pytest.raises(slopifc.IfcEditError):
            do("update_curtain_wall", curtain_wall_id=cw_id, columns=65536, rows=65536)

        pane_pt = model.by_id(grown_cols["plate_ids"][0]).ObjectPlacement.RelativePlacement.Location.id
        with model.transaction() as tx:
            tx.stage_attributes([(pane_pt, 0, [1e20, 0.0, 0.05])])
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_query("recognize_curtain_wall", cw_id)
        model.undo()

        # 2. Mixed pane thickness: give one pane a deeper 43 mm spandrel thickness and verify recognition & update.
        cw2 = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 5),
            end=(6, 5),
            base_z=0,
            height=3.6,
            columns=4,
            rows=2,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="SpandrelWall",
        )
        cw2_id = cw2["curtain_wall_id"]
        spandrel_id = cw2["plate_ids"][0]
        body_ctx = Ref(model.by_type("IfcGeometricRepresentationSubContext")[0].id)
        rec2 = model.execute_bim_query("recognize_curtain_wall", cw2_id)
        bay_w = (rec2["length"] - 5 * 0.05) / 4
        bay_h = (rec2["height"] - 3 * 0.05) / 2
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            pt2 = new("IfcCartesianPoint", [0.0, 0.0])
            ax2 = new("IfcAxis2Placement2D", pt2, None)
            prof = new("IfcRectangleProfileDef", E("AREA"), None, ax2, bay_w, 0.043)
            pt3 = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
            ax3 = new("IfcAxis2Placement3D", pt3, None, None)
            zdir = new("IfcDirection", [0.0, 0.0, 1.0])
            solid = new("IfcExtrudedAreaSolid", prof, ax3, zdir, bay_h)
            rep = new("IfcShapeRepresentation", body_ctx, "Body", "SweptSolid", [solid])
            pds = new("IfcProductDefinitionShape", None, None, [rep])
            tx.stage_attributes([(spandrel_id, 6, pds)])
        model.purge_unreferenced()

        rec_spandrel = model.execute_bim_query("recognize_curtain_wall", cw2_id)
        assert rec_spandrel["panel_thickness"] == pytest.approx(0.028)
        assert len(rec_spandrel["plate_ids"]) == 8

        before_h_count = len(model)
        do("update_curtain_wall", curtain_wall_id=cw2_id, height=4.2)
        assert len(model) == before_h_count
        # Spandrel keeps 43 mm depth while canonical panes keep 28 mm depth.
        spandrel_solid = model.by_id(spandrel_id).Representation.Representations[0].Items[0]
        assert spandrel_solid.SweptArea.YDim == pytest.approx(0.043)
        assert spandrel_solid.Depth == pytest.approx((4.2 - 3 * 0.05) / 2)
        assert model.execute_bim_query("recognize_curtain_wall", cw2_id)["panel_thickness"] == pytest.approx(0.028)
        _validate_ifcopenshell(model.save_buffered().bytes)

        # Explicit panel_thickness converts the direct SweptSolid spandrel to a MappedRepresentation cleanly.
        do("update_curtain_wall", curtain_wall_id=cw2_id, panel_thickness=0.031)
        spandrel_rep = model.by_id(spandrel_id).Representation.Representations[0]
        assert spandrel_rep.RepresentationType == "MappedRepresentation"
        assert spandrel_rep.Items[0].is_a("IfcMappedItem")
        assert model.execute_bim_query("recognize_curtain_wall", cw2_id)["panel_thickness"] == pytest.approx(0.031)
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ Round-2 Review Regressions


@pytest.mark.parametrize("host_parent", ["world", "building"])
def test_review2_external_port_stays_with_independently_placed_host(host_parent: str):
    """Round-2 P1: An external port on an independently placed (stationary) host does not detach on update_storey."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        at = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "Ground"}
        ).created_ids.bootstrap
        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            building_pl = model.by_id(at.building).ObjectPlacement
            pan_parent = None if host_parent == "world" else building_pl
            pan_pl = place(pan_parent, 1.0, 1.0, 3.0)
            pan = new("IfcSanitaryTerminal", guid(), None, "Pan", None, None, pan_pl, None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [pan], Ref(at.storey))
            port_pl = place(None, 1.0, 1.2, 3.2)
            port = new(
                "IfcDistributionPort",
                guid(),
                None,
                "Outlet",
                None,
                None,
                port_pl,
                None,
                E("SOURCE"),
                E("PIPE"),
                E("SEWAGE"),
            )
            new("IfcRelNests", guid(), None, None, None, pan, [port])

        model.execute_bim_command("update_storey", {"storey_id": at.storey, "elevation": -1.0})
        zs = {
            e.Name: round(_world_z(e.ObjectPlacement), 6)
            for kind in ("IfcSanitaryTerminal", "IfcDistributionPort")
            for e in model.by_type(kind)
        }
        assert zs == {"Pan": 3.0, "Outlet": 3.2}
        _validate_ifcopenshell(model.save_buffered().bytes)


@pytest.mark.parametrize("mode", ["all_direct", "independent_maps", "mapped_spandrel_only"])
def test_review2_nominal_panel_thickness_uses_majority_across_all_panes(mode: str):
    """Round-2 P2: First pane 43 mm + seven 28 mm panes picks 28 mm as nominal thickness in all rep modes."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(
            model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey
        )
        do = lambda cmd, **kw: model.execute_bim_command(cmd, kw).output
        cw = do(
            "create_curtain_wall",
            storey_id=storey,
            start=(0, 0),
            end=(6, 0),
            base_z=0,
            height=3.6,
            columns=4,
            rows=2,
            mullion_width=0.05,
            mullion_depth=0.15,
            transom_height=0.05,
            panel_thickness=0.028,
            name="MixedThickness",
        )
        cw_id = cw["curtain_wall_id"]
        plates = cw["plate_ids"]
        body_ctx = Ref(model.by_type("IfcGeometricRepresentationSubContext")[0].id)
        bay_w = (6.0 - 5 * 0.05) / 4
        bay_h = (3.6 - 3 * 0.05) / 2

        with model.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))

            def make_direct(thickness: float) -> Ref:
                pt2 = new("IfcCartesianPoint", [0.0, 0.0])
                ax2 = new("IfcAxis2Placement2D", pt2, None)
                prof = new("IfcRectangleProfileDef", E("AREA"), None, ax2, bay_w, thickness)
                pt3 = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
                ax3 = new("IfcAxis2Placement3D", pt3, None, None)
                zdir = new("IfcDirection", [0.0, 0.0, 1.0])
                solid = new("IfcExtrudedAreaSolid", prof, ax3, zdir, bay_h)
                rep = new("IfcShapeRepresentation", body_ctx, "Body", "SweptSolid", [solid])
                return new("IfcProductDefinitionShape", None, None, [rep])

            def make_mapped(thickness: float) -> Ref:
                pt2 = new("IfcCartesianPoint", [0.0, 0.0])
                ax2 = new("IfcAxis2Placement2D", pt2, None)
                prof = new("IfcRectangleProfileDef", E("AREA"), None, ax2, bay_w, thickness)
                pt3 = new("IfcCartesianPoint", [0.0, 0.0, 0.0])
                ax3 = new("IfcAxis2Placement3D", pt3, None, None)
                zdir = new("IfcDirection", [0.0, 0.0, 1.0])
                solid = new("IfcExtrudedAreaSolid", prof, ax3, zdir, bay_h)
                src = new("IfcShapeRepresentation", body_ctx, "Body", "SweptSolid", [solid])
                mp = new("IfcRepresentationMap", ax3, src)
                op = new("IfcCartesianTransformationOperator3D", None, None, pt3, None, None)
                mi = new("IfcMappedItem", mp, op)
                rep = new("IfcShapeRepresentation", body_ctx, "Body", "MappedRepresentation", [mi])
                return new("IfcProductDefinitionShape", None, None, [rep])

            edits = []
            for idx, pid in enumerate(plates):
                thickness = 0.043 if idx == 0 else 0.028
                if mode == "all_direct":
                    pds = make_direct(thickness)
                elif mode == "independent_maps":
                    pds = make_mapped(thickness)
                else:  # mapped_spandrel_only
                    pds = make_mapped(thickness) if idx == 0 else make_direct(thickness)
                edits.append((pid, 6, pds))
            tx.stage_attributes(edits)
        model.purge_unreferenced()

        rec = model.execute_bim_query("recognize_curtain_wall", cw_id)
        assert rec["panel_thickness"] == pytest.approx(0.028)

        grown = do("update_curtain_wall", curtain_wall_id=cw_id, rows=3)
        assert len(grown["plate_ids"]) == 12
        # New row-3 panes (indices 2, 5, 8, 11) must use nominal 28 mm, NOT 43 mm!
        for idx in (2, 5, 8, 11):
            item = model.by_id(grown["plate_ids"][idx]).Representation.Representations[0].Items[0]
            solid = item.MappingSource.MappedRepresentation.Items[0]
            assert solid.SweptArea.YDim == pytest.approx(0.028)
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ Round-3 Review Regressions


@pytest.mark.parametrize("reopen", [False, True])
def test_review3_cross_storey_conflicting_hosts_and_mixed_port_chain_refuse(reopen: bool):
    """Round-3 P1: Cross-storey conflicting port hosts and mixed-placement nested port chains refuse atomically."""
    # 1. Cross-storey conflicting hosts: port linked to moving host in Ground AND stationary host in Upper.
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as m0:
        at = m0.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "Ground"}
        ).created_ids.bootstrap
        upper = m0.execute_bim_command(
            "create_storey", {"building_id": Ref(at.building), "name": "Upper", "elevation": 3.0}
        ).output["id"]
        with m0.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            ground_pl = m0.by_id(at.storey).ObjectPlacement
            upper_pl = m0.by_id(upper).ObjectPlacement
            ground_pan = new("IfcSanitaryTerminal", guid(), None, "GroundPan", None, None, place(ground_pl, 1.0, 1.0, 0.0), None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [ground_pan], Ref(at.storey))
            upper_pan = new("IfcSanitaryTerminal", guid(), None, "UpperPan", None, None, place(upper_pl, 1.0, 1.0, 0.0), None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [upper_pan], Ref(upper))
            port = new("IfcDistributionPort", guid(), None, "Outlet", None, None, place(None, 1.0, 1.2, 3.2), None, E("SOURCE"), E("PIPE"), E("SEWAGE"))
            new("IfcRelNests", guid(), None, None, None, ground_pan, [port])
            new("IfcRelConnectsPortToElement", guid(), None, None, None, port, upper_pan)
        raw = m0.save_buffered().bytes
        ground_id = at.storey

    with slopifc.open_for_edit_bytes(raw) as model:
        if reopen:
            model.prepare_reference_index()
        before = model.save_buffered().bytes
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("update_storey", {"storey_id": ground_id, "elevation": -1.0})
        assert model.save_buffered().bytes == before

    # 2. Mixed-placement nested port chain: stationary world host (3.0) -> storey-relative port1 (3.2) -> world-relative port2 (3.4).
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as m1:
        at = m1.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "Ground"}
        ).created_ids.bootstrap
        with m1.transaction() as tx:
            new = lambda kind, *a: Ref(tx.create_typed(kind, a))
            guid = slopifc.generate_global_id
            place = lambda parent, *p: new(
                "IfcLocalPlacement",
                parent,
                new("IfcAxis2Placement3D", new("IfcCartesianPoint", list(p)), None, None),
            )
            storey_pl = m1.by_id(at.storey).ObjectPlacement
            host = new("IfcSanitaryTerminal", guid(), None, "Host", None, None, place(None, 1.0, 1.0, 3.0), None, None, E("TOILETPAN"))
            new("IfcRelContainedInSpatialStructure", guid(), None, None, None, [host], Ref(at.storey))
            port1 = new("IfcDistributionPort", guid(), None, "Port1", None, None, place(storey_pl, 1.0, 1.2, 3.2), None, E("SOURCE"), E("PIPE"), E("SEWAGE"))
            port2 = new("IfcDistributionPort", guid(), None, "Port2", None, None, place(None, 1.0, 1.4, 3.4), None, E("SOURCE"), E("PIPE"), E("SEWAGE"))
            new("IfcRelNests", guid(), None, None, None, host, [port1])
            new("IfcRelNests", guid(), None, None, None, port1, [port2])
        raw2 = m1.save_buffered().bytes
        ground_id2 = at.storey

    with slopifc.open_for_edit_bytes(raw2) as model:
        if reopen:
            model.prepare_reference_index()
        before = model.save_buffered().bytes
        with pytest.raises(slopifc.IfcEditError):
            model.execute_bim_command("update_storey", {"storey_id": ground_id2, "elevation": -1.0})
        assert model.save_buffered().bytes == before
