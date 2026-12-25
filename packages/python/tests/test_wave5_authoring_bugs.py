"""Regression tests for Wave 5 PR V authoring bugs (#244, #247, #241)."""

from __future__ import annotations

import pytest

import slopifc
from slopifc import GeometryOptions, Ref


# ---------------------------------------------------------------------------
# Issue #244: addSweptSolids thin walls, far offsets, and short edges
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("size", "wall"),
    [
        (0.1, 0.0011),
        (0.1, 0.001),
        (0.1, 0.0006),
        (0.1, 0.0001),
        (0.02, 0.0005),
        (10.0, 0.001),
    ],
)
@pytest.mark.parametrize("milli", [True, False])
def test_add_swept_solids_accepts_thin_hollow_tubes(tmp_path, size: float, wall: float, milli: bool):
    k = 1000.0 if milli else 1.0
    square = lambda a, b: [(a * k, a * k), (b * k, a * k), (b * k, b * k), (a * k, b * k)]
    rings = [square(0.0, size), square(wall, size - wall)]

    with slopifc.create("IFC4") as model:
        boot = model.bootstrap(
            "P",
            length_prefix="MILLI" if milli else None,
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap
        solid = model.add_swept_solids(
            {
                "profile_kinds": [3],
                "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                "placements": [[0.0, 0.0, 0.0]],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [k],
                "ring_points": [pt for ring in rings for pt in ring],
                "ring_offsets": [0, 4, 8],
                "profile_ring_offsets": [0, 2],
            }
        ).created_ids.row_ids[0]
        model.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [boot.storey],
                "body_context": boot.body_context,
                "placements": [[0.0, 0.0, 0.0]],
                "items": [int(solid)],
                "item_offsets": [0, 1],
            }
        )
        out_path = tmp_path / f"tube_{size}_{wall}_{milli}.ifc"
        model.save(out_path)

    with slopifc.open(out_path) as reopened:
        geom = reopened.prepare_geometry(GeometryOptions(diagnostics="strict"))
        assert len(geom.instances) == 1
        assert len(geom.instance_mesh(0).triangles) == 32


@pytest.mark.parametrize(
    ("kind", "at", "small", "expected_tris"),
    [
        ("frame", 0.0, 0.0011, 32),
        ("frame", 50.0, 0.004, 32),
        ("frame", 150.0, 0.005, 32),
        ("corner", 0.0, 0.0005, 16),
        ("corner", 50.0, 0.003, 16),
        ("corner", 150.0, 0.005, 16),
    ],
)
def test_add_swept_solids_translation_invariant_offset_profiles(
    tmp_path, kind: str, at: float, small: float, expected_tris: int
):
    if kind == "frame":
        box = lambda a, b: [(a, a), (b, a), (b, b), (a, b)]
        rings = [box(at, at + 1.0), box(at + small, at + 1.0 - small)]
        ring_offsets = [0, 4, 8]
    else:
        rings = [[(at, 0.0), (at + 1.0, 0.0), (at + 1.0, 1.0), (at + small, 1.0), (at, 1.0 - small)]]
        ring_offsets = [0, 5]

    with slopifc.create("IFC4X3_ADD2") as model:
        boot = model.bootstrap(
            "P", spatial={"site": "S", "building": "B", "storey": "G"}
        ).created_ids.bootstrap
        solid = model.add_swept_solids(
            {
                "profile_kinds": [3],
                "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                "placements": [[0.0, 0.0, 0.0]],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [0.01],
                "ring_points": [pt for ring in rings for pt in ring],
                "ring_offsets": ring_offsets,
                "profile_ring_offsets": [0, len(rings)],
            }
        ).created_ids.row_ids[0]
        model.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [boot.storey],
                "body_context": boot.body_context,
                "placements": [[0.0, 0.0, 0.0]],
                "items": [int(solid)],
                "item_offsets": [0, 1],
            }
        )
        out_path = tmp_path / f"{kind}_{at}_{small}.ifc"
        model.save(out_path)

    with slopifc.open(out_path) as reopened:
        geom = reopened.prepare_geometry(GeometryOptions(diagnostics="strict"))
        assert len(geom.instances) == 1
        assert len(geom.instance_mesh(0).triangles) == expected_tris


@pytest.mark.parametrize(
    ("size", "wall", "at", "milli"),
    [
        (1.0, 2e-6, 0.0, False),
        (1.0, 2e-6, 0.0, True),
        (1.0, 2e-6, 150.0, False),
        (100.0, 2e-6, 0.0, False),
    ],
)
def test_add_swept_solids_rejects_unrenderable_ultra_thin_walls(
    size: float, wall: float, at: float, milli: bool
):
    k = 1000.0 if milli else 1.0
    sq = lambda a, b: [(a * k, a * k), (b * k, a * k), (b * k, b * k), (a * k, b * k)]
    rings = [sq(at, at + size), sq(at + wall, at + size - wall)]

    with slopifc.create("IFC4") as model:
        model.bootstrap(
            "P",
            length_prefix="MILLI" if milli else None,
            spatial={"site": "S", "building": "B", "storey": "G"},
        )
        with pytest.raises(slopifc.IfcEditError, match="ProfileVoidIntersectsOuter"):
            model.add_swept_solids(
                {
                    "profile_kinds": [3],
                    "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                    "placements": [[0.0, 0.0, 0.0]],
                    "kinds": [0],
                    "directions": [[0.0, 0.0, 1.0]],
                    "depths_or_angles": [k],
                    "ring_points": [pt for ring in rings for pt in ring],
                    "ring_offsets": [0, 4, 8],
                    "profile_ring_offsets": [0, 2],
                }
            )


@pytest.mark.parametrize(
    ("at", "wall", "milli", "cto"),
    [
        (50.0, 0.004, True, False),
        (150.0, 0.004, True, False),
        (150.1, 0.005, True, False),
        (1_000_000.0, 0.001, False, True),
        (1_000_000.0, 0.001, True, True),
        (1_000_000_000.0, 0.001, False, True),
    ],
)
def test_add_swept_solids_offset_and_large_coordinate_round_trip(
    tmp_path, at: float, wall: float, milli: bool, cto: bool
):
    k = 1000.0 if milli else 1.0
    sq = lambda a, b: [(a * k, a * k), (b * k, a * k), (b * k, b * k), (a * k, b * k)]
    rings = [sq(at, at + 1.0), sq(at + wall, at + 1.0 - wall)]
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap(
            "P",
            length_prefix="MILLI" if milli else None,
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap
        solid = model.add_swept_solids(
            {
                "profile_kinds": [3],
                "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                "placements": [[0.0, 0.0, 0.0]],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [1.0 * k],
                "ring_points": [pt for ring in rings for pt in ring],
                "ring_offsets": [0, 4, 8],
                "profile_ring_offsets": [0, 2],
            }
        ).created_ids.row_ids[0]
        model.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [boot.storey],
                "body_context": boot.body_context,
                "placements": [[0.0, 0.0, 0.0]],
                "items": [int(solid)],
                "item_offsets": [0, 1],
            }
        )
        out_path = tmp_path / f"offset_{at}_{wall}_{milli}.ifc"
        model.save(out_path)

    with slopifc.open(out_path) as reopened:
        geom = reopened.prepare_geometry(
            GeometryOptions(diagnostics="strict", coordinate_to_origin=cto)
        )
        assert len(geom.instances) == 1
        assert len(geom.instance_mesh(0).triangles) == 32


@pytest.mark.parametrize(
    ("at", "wall", "milli"),
    [
        # Dry-dock site offset (300 m, 5 mm bar screen) and 150.1 m / 0.025 mm mm-unit frame:
        # accepted monotonically without artificial distance cliffs, render cleanly in
        # best_effort with baked vertices, and pass strict when placed via IfcLocalPlacement.
        (300.0, 0.005, True),
        (150.1, 2.5e-5, True),
    ],
)
def test_add_swept_solids_site_offset_best_effort_and_placement_strict(
    tmp_path, at: float, wall: float, milli: bool
):
    k = 1000.0 if milli else 1.0
    sq = lambda a, b: [(a * k, a * k), (b * k, a * k), (b * k, b * k), (a * k, b * k)]

    # 1. Offset baked in polyline vertices: authoring succeeds and best_effort produces 32 tris.
    rings_baked = [sq(at, at + 1.0), sq(at + wall, at + 1.0 - wall)]
    baked_path = tmp_path / f"baked_{at}_{wall}.ifc"
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap(
            "P",
            length_prefix="MILLI" if milli else None,
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap
        solid = model.add_swept_solids(
            {
                "profile_kinds": [3],
                "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                "placements": [[0.0, 0.0, 0.0]],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [1.0 * k],
                "ring_points": [pt for ring in rings_baked for pt in ring],
                "ring_offsets": [0, 4, 8],
                "profile_ring_offsets": [0, 2],
            }
        ).created_ids.row_ids[0]
        model.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [boot.storey],
                "body_context": boot.body_context,
                "placements": [[0.0, 0.0, 0.0]],
                "items": [int(solid)],
                "item_offsets": [0, 1],
            }
        )
        model.save(baked_path)

    with slopifc.open(baked_path) as reopened:
        geom = reopened.prepare_geometry(GeometryOptions(diagnostics="best_effort"))
        assert len(geom.instances) == 1
        assert len(geom.instance_mesh(0).triangles) == 32

    # 2. Same geometry with offset in IfcLocalPlacement: passes strict with 32 triangles.
    rings_local = [sq(0.0, 1.0), sq(wall, 1.0 - wall)]
    placed_path = tmp_path / f"placed_{at}_{wall}.ifc"
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap(
            "P",
            length_prefix="MILLI" if milli else None,
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap
        solid = model.add_swept_solids(
            {
                "profile_kinds": [3],
                "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                "placements": [[0.0, 0.0, 0.0]],
                "kinds": [0],
                "directions": [[0.0, 0.0, 1.0]],
                "depths_or_angles": [1.0 * k],
                "ring_points": [pt for ring in rings_local for pt in ring],
                "ring_offsets": [0, 4, 8],
                "profile_ring_offsets": [0, 2],
            }
        ).created_ids.row_ids[0]
        model.add_products(
            {
                "type_names": ["IfcPlate"],
                "containers": [boot.storey],
                "body_context": boot.body_context,
                "placements": [[at * k, at * k, 0.0]],
                "items": [int(solid)],
                "item_offsets": [0, 1],
            }
        )
        model.save(placed_path)

    with slopifc.open(placed_path) as reopened:
        geom = reopened.prepare_geometry(
            GeometryOptions(diagnostics="strict", coordinate_to_origin=True)
        )
        assert len(geom.instances) == 1
        assert len(geom.instance_mesh(0).triangles) == 32


def test_detect_room_boundary_rejects_nonadjacent_0_5mm_sliver():
    with slopifc.create("IFC4") as model:
        storey = model.bootstrap(
            "P",
            length_prefix="MILLI",
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap.storey
        with pytest.raises(slopifc.IfcEditError, match="DegenerateRoomBoundary"):
            model.execute_bim_query(
                "detect_room_boundary",
                {
                    "storey_id": storey,
                    "point": [500.0, 1500.0],
                    "extra_lines": [
                        [[0.0, 0.0], [4000.0, 0.0]],
                        [[4000.0, 0.0], [4000.0, 3000.0]],
                        [[4000.0, 3000.0], [2100.0, 3000.0]],
                        [[2100.0, 3000.0], [2000.0, 0.5]],
                        [[2000.0, 0.5], [1900.0, 3000.0]],
                        [[1900.0, 3000.0], [0.0, 3000.0]],
                        [[0.0, 3000.0], [0.0, 0.0]],
                    ],
                },
            )


def test_add_swept_solids_accepts_sub_mm_tile_features_and_rejects_degenerate_rings(tmp_path):
    def push(rings, check_strict=False):
        with slopifc.create("IFC4") as model:
            boot = model.bootstrap(
                "P",
                length_prefix="MILLI",
                spatial={"site": "S", "building": "B", "storey": "G"},
            ).created_ids.bootstrap
            offsets = [0]
            for ring in rings:
                offsets.append(offsets[-1] + len(ring))
            solid = model.add_swept_solids(
                {
                    "profile_kinds": [3],
                    "profile_parameters": [[0.0, 0.0, 0.0, 0.0]],
                    "placements": [[0.0, 0.0, 0.0]],
                    "kinds": [0],
                    "directions": [[0.0, 0.0, 1.0]],
                    "depths_or_angles": [7.5],
                    "ring_points": [pt for ring in rings for pt in ring],
                    "ring_offsets": offsets,
                    "profile_ring_offsets": [0, len(rings)],
                }
            ).created_ids.row_ids[0]
            if check_strict:
                model.add_products(
                    {
                        "type_names": ["IfcPlate"],
                        "containers": [boot.storey],
                        "body_context": boot.body_context,
                        "placements": [[0.0, 0.0, 0.0]],
                        "items": [int(solid)],
                        "item_offsets": [0, 1],
                    }
                )
                out_path = tmp_path / "tile.ifc"
                model.save(out_path)
                with slopifc.open(out_path) as reopened:
                    geom = reopened.prepare_geometry(GeometryOptions(diagnostics="strict"))
                    assert len(geom.instances) == 1

    # Valid sub-millimetre features on 244 x 119 mm tile round-trip in strict mode.
    push([[(0.0, 0.0), (244.0, 118.1), (244.0, 119.0), (0.0, 119.0)]], check_strict=True)
    push(
        [
            [
                (0.0, 0.0),
                (244.0, 0.0),
                (244.0, 119.0),
                (130.0, 119.0),
                (122.0, 0.9),
                (114.0, 119.0),
                (0.0, 119.0),
            ]
        ],
        check_strict=True,
    )

    # Truly invalid rings must still be refused cleanly.
    # Zero-length edge
    with pytest.raises(slopifc.IfcEditError, match="DegenerateProfileRing"):
        push([[(0.0, 0.0), (244.0, 0.0), (244.0, 0.0), (0.0, 119.0)]])
    # Zero-area collinear ring
    with pytest.raises(slopifc.IfcEditError, match="DegenerateProfileRing"):
        push([[(0.0, 0.0), (100.0, 0.0), (200.0, 0.0)]])
    # Self-intersecting bow-tie / touching nick
    with pytest.raises(slopifc.IfcEditError, match="SelfIntersectingProfileRing"):
        push(
            [
                [
                    (0.0, 0.0),
                    (244.0, 0.0),
                    (244.0, 119.0),
                    (130.0, 119.0),
                    (122.0, 0.0),
                    (114.0, 119.0),
                    (0.0, 119.0),
                ]
            ]
        )
    # Void touching / crossing outer boundary (wall == 0 and wall < 0)
    with pytest.raises(slopifc.IfcEditError, match="ProfileVoidIntersectsOuter"):
        push(
            [
                [(0.0, 0.0), (100.0, 0.0), (100.0, 100.0), (0.0, 100.0)],
                [(0.0, 10.0), (90.0, 10.0), (90.0, 90.0), (0.0, 90.0)],
            ]
        )
    with pytest.raises(slopifc.IfcEditError, match="ProfileVoidIntersectsOuter"):
        push(
            [
                [(0.0, 0.0), (100.0, 0.0), (100.0, 100.0), (0.0, 100.0)],
                [(-5.0, 10.0), (90.0, 10.0), (90.0, 90.0), (-5.0, 90.0)],
            ]
        )


# ---------------------------------------------------------------------------
# Issue #247: removing a hole before its door leaves no orphaned placements
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("order", [("door", "hole"), ("hole", "door")])
def test_remove_product_hole_and_door_leaves_zero_orphaned_placements(order: tuple[str, str]):
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        with model.transaction() as tx:
            new = lambda ifc, **values: Ref(tx.create_typed(ifc, **values))

            def make_product(ifc, within=None):
                axes = new(
                    "IfcAxis2Placement3D",
                    Location=new("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0]),
                )
                place = new("IfcLocalPlacement", PlacementRelTo=within, RelativePlacement=axes)
                return new(ifc, GlobalId=slopifc.generate_global_id(), ObjectPlacement=place), place

            slab, p_slab = make_product("IfcSlab")
            hole, p_hole = make_product("IfcOpeningElement", p_slab)
            door, _ = make_product("IfcDoor", p_hole)
            new(
                "IfcRelVoidsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingBuildingElement=slab,
                RelatedOpeningElement=hole,
            )
            new(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=hole,
                RelatedBuildingElement=door,
            )

        targets = {"hole": hole, "door": door}
        for name in order:
            model.remove_product(targets[name])

        # Only the surviving slab's placement remains.
        assert len(model.by_type("IfcLocalPlacement")) == 1
        assert model.by_id(slab.express_id).ObjectPlacement.id == p_slab.express_id


def test_remove_product_multilevel_chain_and_shared_parent_negative_control():
    with slopifc.create("IFC4") as model:
        model.bootstrap("P")
        with model.transaction() as tx:
            new = lambda ifc, **values: Ref(tx.create_typed(ifc, **values))

            def make_product(ifc, within=None):
                axes = new(
                    "IfcAxis2Placement3D",
                    Location=new("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0]),
                )
                place = new("IfcLocalPlacement", PlacementRelTo=within, RelativePlacement=axes)
                return new(ifc, GlobalId=slopifc.generate_global_id(), ObjectPlacement=place), place

            slab, p_slab = make_product("IfcSlab")
            hole, p_hole = make_product("IfcOpeningElement", p_slab)
            door1, p_door1 = make_product("IfcDoor", p_hole)
            door2, _ = make_product("IfcDoor", p_hole)
            subpart, _ = make_product("IfcBuildingElementProxy", p_door1)
            new(
                "IfcRelVoidsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingBuildingElement=slab,
                RelatedOpeningElement=hole,
            )
            new(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=hole,
                RelatedBuildingElement=door1,
            )
            new(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=hole,
                RelatedBuildingElement=door2,
            )

        # Remove hole, then door1, then subpart: p_door1 goes, p_hole MUST stay for door2!
        model.remove_product(hole)
        model.remove_product(door1)
        model.remove_product(subpart)
        assert len(model.by_type("IfcLocalPlacement")) == 3  # p_slab, p_hole, p_door2
        assert model.by_id(p_hole.express_id).is_a("IfcLocalPlacement")

        # Removing door2 cleans up both p_door2 and now-orphaned p_hole, keeping p_slab.
        model.remove_product(door2)
        assert len(model.by_type("IfcLocalPlacement")) == 1
        assert model.by_id(p_slab.express_id).is_a("IfcLocalPlacement")


# ---------------------------------------------------------------------------
# Issue #241: two fillings in one IfcOpeningElement do not lock wall commands
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("share_placement", [True, False])
@pytest.mark.parametrize(
    "command_name",
    [
        "recognize_wall",
        "update_wall_height",
        "update_wall_thickness",
        "update_wall_endpoints",
        "join_walls",
        "place_second_door",
        "recognize_hosted_door",
        "update_hosted_door",
    ],
)
def test_two_fillings_in_one_opening_allow_all_wall_and_door_commands(
    share_placement: bool, command_name: str
):
    with slopifc.create("IFC4") as model:
        boot = model.bootstrap(
            "P",
            length_prefix="MILLI",
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap
        storey = boot.storey
        wall_id = model.execute_bim_command(
            "create_straight_wall",
            {
                "storey_id": storey,
                "start": [0, 0],
                "end": [5000, 0],
                "base_z": 0,
                "thickness": 200,
                "height": 3000,
                "name": "Wall",
            },
        ).output["wall_id"]
        door = model.execute_bim_command(
            "place_hosted_door",
            {
                "wall_id": wall_id,
                "offset_along_wall": 1000,
                "width": 900,
                "height": 2100,
                "frame_width": 50,
                "frame_depth": 100,
                "name": "Door",
            },
        ).output
        door_id = door["window_id"]
        opening_id = door["opening_id"]

        door_place = model.by_id(door_id).ObjectPlacement
        opening_place = model.by_id(opening_id).ObjectPlacement
        with model.transaction() as tx:
            if share_placement:
                plug_place = Ref(door_place.id)
            else:
                pt = Ref(tx.create_typed("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0]))
                ax = Ref(tx.create_typed("IfcAxis2Placement3D", Location=pt))
                plug_place = Ref(
                    tx.create_typed(
                        "IfcLocalPlacement",
                        PlacementRelTo=Ref(opening_place.id),
                        RelativePlacement=ax,
                    )
                )
            plug = Ref(
                tx.create_typed(
                    "IfcWall",
                    GlobalId=slopifc.generate_global_id(),
                    Name="Closed",
                    ObjectPlacement=plug_place,
                )
            )
            tx.create_typed(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=Ref(opening_id),
                RelatedBuildingElement=plug,
            )

        if command_name == "recognize_wall":
            info = model.execute_bim_query("recognize_wall", wall_id)
            assert info["length"] == 5000
            assert info["opening_ids"] == [opening_id]
        elif command_name == "update_wall_height":
            model.execute_bim_command("update_wall", {"wall_id": wall_id, "height": 3100})
            assert model.execute_bim_query("recognize_wall", wall_id)["height"] == 3100
        elif command_name == "update_wall_thickness":
            model.execute_bim_command("update_wall", {"wall_id": wall_id, "thickness": 250})
            assert model.execute_bim_query("recognize_wall", wall_id)["thickness"] == 250
        elif command_name == "update_wall_endpoints":
            model.execute_bim_command(
                "update_wall", {"wall_id": wall_id, "start": [0, 100], "end": [5000, 100]}
            )
            assert model.execute_bim_query("recognize_wall", wall_id)["start_local"] == [0, 100]
        elif command_name == "join_walls":
            other_id = model.execute_bim_command(
                "create_straight_wall",
                {
                    "storey_id": storey,
                    "start": [5000, 0],
                    "end": [5000, 4000],
                    "base_z": 0,
                    "thickness": 200,
                    "height": 3000,
                    "name": "Other",
                },
            ).output["wall_id"]
            model.execute_bim_command("join_walls", {"wall_a_id": other_id, "wall_b_id": wall_id})
        elif command_name == "place_second_door":
            door2 = model.execute_bim_command(
                "place_hosted_door",
                {
                    "wall_id": wall_id,
                    "offset_along_wall": 3000,
                    "width": 900,
                    "height": 2100,
                    "frame_width": 50,
                    "frame_depth": 100,
                    "name": "Door 2",
                },
            ).output
            assert len(model.execute_bim_query("recognize_wall", wall_id)["opening_ids"]) == 2
            assert (
                model.execute_bim_query("recognize_hosted_door", door2["window_id"])[
                    "offset_along_wall"
                ]
                == 3000
            )
        elif command_name == "recognize_hosted_door":
            info = model.execute_bim_query("recognize_hosted_door", door_id)
            assert info["width"] == 900
        elif command_name == "update_hosted_door":
            # Moving the shared opening (offset/sill) moves all fillings together consistently.
            model.execute_bim_command(
                "update_hosted_door",
                {"door_id": door_id, "offset_along_wall": 1400, "sill_height": 100},
            )
            info = model.execute_bim_query("recognize_hosted_door", door_id)
            assert info["offset_along_wall"] == 1400
            assert info["sill_height"] == 100
            assert info["width"] == 900

            # Resizing a shared opening refuses cleanly so sibling fillings cannot desync.
            rev = model.get_revision()
            with pytest.raises(slopifc.IfcEditError, match="AmbiguousHost"):
                model.execute_bim_command("update_hosted_door", {"door_id": door_id, "width": 1000})
            assert model.get_revision() == rev
            assert model.execute_bim_query("recognize_hosted_door", door_id)["width"] == 900

            # Once the second filling is removed, resizing succeeds again.
            model.remove_product(plug)
            model.execute_bim_command("update_hosted_door", {"door_id": door_id, "width": 1000})
            assert model.execute_bim_query("recognize_hosted_door", door_id)["width"] == 1000


@pytest.mark.parametrize("share_placement", [True, False])
def test_two_framed_doors_in_one_opening_stay_consistent_across_moves_and_refuse_resize(
    share_placement: bool,
):
    with slopifc.create("IFC4") as model:
        storey = model.bootstrap(
            "P",
            length_prefix="MILLI",
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap.storey
        wall_id = model.execute_bim_command(
            "create_straight_wall",
            {
                "storey_id": storey,
                "start": [0, 0],
                "end": [5000, 0],
                "base_z": 0,
                "thickness": 200,
                "height": 3000,
                "name": "Wall",
            },
        ).output["wall_id"]
        d1 = model.execute_bim_command(
            "place_hosted_door",
            {
                "wall_id": wall_id,
                "offset_along_wall": 1000,
                "width": 900,
                "height": 2100,
                "frame_width": 50,
                "frame_depth": 100,
                "name": "Door 1",
            },
        ).output
        d_other = model.execute_bim_command(
            "place_hosted_door",
            {
                "wall_id": wall_id,
                "offset_along_wall": 3000,
                "width": 900,
                "height": 2100,
                "frame_width": 50,
                "frame_depth": 100,
                "name": "Other Door",
            },
        ).output
        d1_id = d1["window_id"]
        opening_id = d1["opening_id"]
        d1_place = model.by_id(d1_id).ObjectPlacement
        opening_place = model.by_id(opening_id).ObjectPlacement
        donor_rep = model.by_id(d_other["window_id"]).Representation

        with model.transaction() as tx:
            if share_placement:
                d2_place = Ref(d1_place.id)
            else:
                pt = Ref(tx.create_typed("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0]))
                ax = Ref(tx.create_typed("IfcAxis2Placement3D", Location=pt))
                d2_place = Ref(
                    tx.create_typed(
                        "IfcLocalPlacement",
                        PlacementRelTo=Ref(opening_place.id),
                        RelativePlacement=ax,
                    )
                )
            d2_id = tx.create_typed(
                "IfcDoor",
                GlobalId=slopifc.generate_global_id(),
                Name="Door 2",
                ObjectPlacement=d2_place,
                Representation=Ref(donor_rep.id),
                OverallHeight=2100.0,
                OverallWidth=900.0,
            )
            tx.create_typed(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=Ref(opening_id),
                RelatedBuildingElement=Ref(d2_id),
            )
            tx.create_typed(
                "IfcRelContainedInSpatialStructure",
                GlobalId=slopifc.generate_global_id(),
                RelatedElements=[Ref(d2_id)],
                RelatingStructure=Ref(storey),
            )

        # Position moves update both doors consistently.
        model.execute_bim_command(
            "update_hosted_door",
            {"door_id": d1_id, "offset_along_wall": 1400, "sill_height": 100},
        )
        for did in (d1_id, d2_id):
            info = model.execute_bim_query("recognize_hosted_door", did)
            assert info["offset_along_wall"] == 1400
            assert info["sill_height"] == 100
            assert info["width"] == 900
            assert info["height"] == 2100

        # Moving via the second door also works cleanly.
        model.execute_bim_command(
            "update_hosted_door",
            {"door_id": d2_id, "offset_along_wall": 1200, "sill_height": 0},
        )
        for did in (d1_id, d2_id):
            info = model.execute_bim_query("recognize_hosted_door", did)
            assert info["offset_along_wall"] == 1200
            assert info["sill_height"] == 0

        # Resizing either door on the shared opening refuses with AmbiguousHost.
        rev = model.get_revision()
        with pytest.raises(slopifc.IfcEditError, match="AmbiguousHost"):
            model.execute_bim_command(
                "update_hosted_door", {"door_id": d1_id, "width": 700, "height": 1900}
            )
        assert model.get_revision() == rev
        for did in (d1_id, d2_id):
            info = model.execute_bim_query("recognize_hosted_door", did)
            assert info["width"] == 900
            assert info["height"] == 2100

        # Resizing the unrelated single-filling door on the same wall still works.
        model.execute_bim_command(
            "update_hosted_door", {"door_id": d_other["window_id"], "width": 1000}
        )
        assert model.execute_bim_query("recognize_hosted_door", d_other["window_id"])["width"] == 1000


def test_single_door_filling_two_openings_still_fails_ambiguous_host():
    with slopifc.create("IFC4") as model:
        storey = model.bootstrap(
            "P",
            length_prefix="MILLI",
            spatial={"site": "S", "building": "B", "storey": "G"},
        ).created_ids.bootstrap.storey
        wall_id = model.execute_bim_command(
            "create_straight_wall",
            {
                "storey_id": storey,
                "start": [0, 0],
                "end": [5000, 0],
                "base_z": 0,
                "thickness": 200,
                "height": 3000,
                "name": "Wall",
            },
        ).output["wall_id"]
        d1 = model.execute_bim_command(
            "place_hosted_door",
            {
                "wall_id": wall_id,
                "offset_along_wall": 500,
                "width": 900,
                "height": 2100,
                "frame_width": 50,
                "frame_depth": 100,
                "name": "Door 1",
            },
        ).output
        d2 = model.execute_bim_command(
            "place_hosted_door",
            {
                "wall_id": wall_id,
                "offset_along_wall": 2500,
                "width": 900,
                "height": 2100,
                "frame_width": 50,
                "frame_depth": 100,
                "name": "Door 2",
            },
        ).output
        with model.transaction() as tx:
            tx.create_typed(
                "IfcRelFillsElement",
                GlobalId=slopifc.generate_global_id(),
                RelatingOpeningElement=Ref(d2["opening_id"]),
                RelatedBuildingElement=Ref(d1["window_id"]),
            )

        with pytest.raises(slopifc.IfcEditError, match="AmbiguousHost"):
            model.execute_bim_query("recognize_hosted_door", d1["window_id"])
        with pytest.raises(slopifc.IfcEditError, match="AmbiguousHost"):
            model.execute_bim_command(
                "update_hosted_door", {"door_id": d1["window_id"], "width": 1000}
            )
