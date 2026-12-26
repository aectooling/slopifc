const std = @import("std");
const t = std.testing;
const ctx = @import("authoring_context.zig");
const common = @import("bim_common.zig");
const authoring = common.deps.authoring;
const edit = common.deps.construct.edit;
const bim = @import("bim_wall.zig");
const shell = @import("bim_shell.zig");
const site = @import("bim_site.zig");

const spatial: authoring.Spatial = .{ .site = "S", .building = "B", .storey = "G" };

fn seedBytes(seed: u32) [256]u8 {
    var state = seed;
    var bytes: [256]u8 = undefined;
    for (&bytes) |*b| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        b.* = @truncate(state);
    }
    return bytes;
}

test "issue #225: door placed on storey moves with its opening across wall updates and undo/redo" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2250);
    const rnd = seedBytes(0x2251);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const wall_id = (try bim.createStraightWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 1, 1 },
        .end = .{ 6, 1 },
        .base_z = 0,
        .thickness = 0.2,
        .height = 2.7,
        .name = "Wall",
        .random_bytes = rnd[64..96],
    })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    const door_ids = try bim.placeHostedDoor(&g, .{
        .wall_id = wall_id,
        .offset_along_wall = 2.0,
        .width = 0.9,
        .height = 2.1,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "Door",
        .random_bytes = rnd[96..176],
    });
    // Reparent the door placement directly onto the storey (as IfcOpenShell does).
    const storey_at = try g.link(boot.storey, 5);
    const opening_at = try g.link(door_ids.opening_id, 5);
    const door_world = try g.relativePlacement(try g.link(door_ids.window_id, 5), storey_at);
    const door_at = try g.link(door_ids.window_id, 5);
    try g.set(door_at, 0, ctx.ref(storey_at));
    try g.set(door_at, 1, ctx.ref(try common.axisFull(&g, door_world)));
    _ = try o.commit(base);

    // Every wall edit succeeds and carries the door with its opening.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .thickness = 0.3 });
    _ = try o.commit(base);
    try t.expectApproxEqAbs(@as(f64, 0.3), (try bim.recognizeWall(&g, wall_id)).thickness, 1e-9);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .base_z = 0.25 });
    _ = try o.commit(base);
    const moved_z = try g.relativePlacement(try g.link(door_ids.window_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 0.25), moved_z.origin[2], 1e-9);
    try t.expectEqual(opening_at, try g.link(try g.link(door_ids.window_id, 5), 0));

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .start = .{ 1, 2 }, .end = .{ 6, 2 } });
    _ = try o.commit(base);
    const moved_y = try g.relativePlacement(try g.link(door_ids.window_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 2.0), moved_y.origin[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.25), moved_y.origin[2], 1e-9);

    _ = try o.undo();
    const undone = try g.relativePlacement(try g.link(door_ids.window_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 1.0), undone.origin[1], 1e-9);
}

test "issue #200: wall, slab, and curtain wall inside IfcElementAssembly resolve storey and preserve membership" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2000);
    const rnd = seedBytes(0x2001);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const wall_id = (try bim.createStraightWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 5, 0 },
        .base_z = 0,
        .thickness = 0.2,
        .height = 3.0,
        .name = "W",
        .random_bytes = rnd[64..96],
    })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    const slab_id = (try shell.createSlab(&g, .{
        .storey_id = boot.storey,
        .outline = &.{ .{ 0, 0 }, .{ 3, 0 }, .{ 3, 2 }, .{ 0, 2 } },
        .base_z = 0,
        .thickness = 0.2,
        .name = "S",
        .random_bytes = rnd[96..128],
    })).id;
    _ = try o.commit(base);

    try o.begin();
    const cw_rnd = seedBytes(0x2002);
    const cw_id = (try site.createCurtainWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 3 },
        .end = .{ 4, 3 },
        .base_z = 0,
        .height = 3.0,
        .columns = 2,
        .rows = 1,
        .mullion_width = 0.08,
        .mullion_depth = 0.15,
        .transom_height = 0.06,
        .panel_thickness = 0.02,
        .name = "CW",
        .random_bytes = cw_rnd[0..192],
    })).curtain_wall_id;
    _ = try o.commit(base);

    // Move wall, slab, and curtain wall out of direct containment into nested IfcElementAssembly -> storey.
    try o.begin();
    for ([_]u64{ wall_id, slab_id, cw_id }) |eid| {
        for (try g.related(eid, "IFCRELCONTAINEDINSPATIALSTRUCTURE")) |rel| {
            try o.delete(base, try common.deps.properties.rowFor(&o, base, rel));
        }
    }
    const g1 = common.gid(&rnd, 8);
    const g2 = common.gid(&rnd, 9);
    const g3 = common.gid(&rnd, 10);
    const g4 = common.gid(&rnd, 11);
    const g5 = common.gid(&rnd, 12);
    const outer = try g.create("IFCELEMENTASSEMBLY", &.{ ctx.str(&g1), .omitted, ctx.str("Outer"), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "USERDEFINED" } });
    const inner = try g.create("IFCELEMENTASSEMBLY", &.{ ctx.str(&g2), .omitted, ctx.str("Inner"), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "USERDEFINED" } });
    try common.relation(&g, "IFCRELAGGREGATES", g3, 0, ctx.ref(inner), ctx.list(&.{ ctx.ref(wall_id), ctx.ref(slab_id), ctx.ref(cw_id) }));
    try common.relation(&g, "IFCRELAGGREGATES", g4, 0, ctx.ref(outer), ctx.list(&.{ctx.ref(inner)}));
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", g5, 0, ctx.list(&.{ctx.ref(outer)}), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try t.expectEqual(boot.storey, (try bim.recognizeWall(&g, wall_id)).storey_id);
    try t.expectEqual(boot.storey, (try shell.recognizeSlab(&g, slab_id)).storey_id);
    try t.expectEqual(boot.storey, (try site.recognizeCurtainWall(&g, cw_id)).storey_id);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .height = 3.5 });
    _ = try o.commit(base);
    try t.expectEqual(inner, try common.parentOf(&g, wall_id, true));

    try o.begin();
    _ = try shell.updateSlab(&g, .{ .slab_id = slab_id, .thickness = 0.25 });
    _ = try o.commit(base);
    try t.expectEqual(inner, try common.parentOf(&g, slab_id, true));

    try o.begin();
    _ = try site.updateCurtainWall(&g, .{ .curtain_wall_id = cw_id, .height = 3.4 });
    _ = try o.commit(base);
    try t.expectEqual(inner, try common.parentOf(&g, cw_id, true));

    // Gable roof slope slab still returns NonVerticalExtrusion from recognizeSlab.
    const gr_rnd = seedBytes(0x2003);
    try o.begin();
    const gable = try shell.createGableRoof(&g, .{
        .storey_id = boot.storey,
        .ridge_start = .{ 0, 5 },
        .ridge_end = .{ 5, 5 },
        .span = 4,
        .eave_z = 3,
        .thickness = 0.2,
        .pitch_radians = 0.4,
        .name = "Gable",
        .random_bytes = gr_rnd[0..80],
    });
    _ = try o.commit(base);
    try t.expectError(error.NonVerticalExtrusion, shell.recognizeSlab(&g, gable.opening_id));
}

test "issue #199: updateWall preserves lateral reference-line offset and placement on height edit" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x1990);
    const rnd = seedBytes(0x1991);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    // Build an outer-face-aligned wall (Axis at y=0, body y in [0, 0.4], center y=0.2) + outlet on wall placement.
    try o.begin();
    const storey_at = try g.link(boot.storey, 5);
    const wall_at = try common.local(&g, storey_at, .{ 0, 0, 0 }, null);
    const solid = try common.box(&g, .{ 2.0, 0.2, 0.0 }, 4.0, 0.4, 3.0);
    const line = try common.polyline(&g, &.{ .{ 0, 0 }, .{ 4, 0 } }, false, false);
    const axis_rep = try common.shape(&g, 0, boot.axis_context, "Axis", "Curve2D", &.{ctx.ref(line)});
    const body_rep = try common.shape(&g, 0, boot.body_context, "Body", "SweptSolid", &.{ctx.ref(solid)});
    const pds = try common.definition(&g, 0, &.{ axis_rep, body_rep });
    const wg = common.gid(&rnd, 4);
    const wall_id = try common.createProduct(&g, "IFCWALL", wg, 0, "Layered", wall_at, pds, &.{ .omitted, .{ .enumeration = "SOLIDWALL" } });
    const sock_at = try common.local(&g, wall_at, .{ 1.0, 0.4, 0.3 }, null);
    const sg = common.gid(&rnd, 5);
    const sock_id = try common.createProduct(&g, "IFCOUTLET", sg, 0, "Socket", sock_at, 0, &.{ .omitted, .{ .enumeration = "POWEROUTLET" } });
    const cg = common.gid(&rnd, 6);
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", cg, 0, ctx.list(&.{ ctx.ref(wall_id), ctx.ref(sock_id) }), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .height = 3.5 });
    _ = try o.commit(base);

    // Placement identity is preserved, socket remains attached on height, translate, base_z, and rotation (#199).
    try t.expectEqual(wall_at, try g.link(wall_id, 5));
    try t.expectEqual(wall_at, try g.link(try g.link(sock_id, 5), 0));
    const w1 = try bim.recognizeWall(&g, wall_id);
    try t.expectApproxEqAbs(@as(f64, 3.5), w1.height, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.2), w1.body_start[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.0), w1.local_origin[1], 1e-9);

    // Moving centerline by +2.0 shifts placement origin to y=2.0 IN PLACE so socket moves to y=2.40!
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .start = .{ 0, 2.2 }, .end = .{ 4, 2.2 } });
    _ = try o.commit(base);
    try t.expectEqual(wall_at, try g.link(wall_id, 5));
    try t.expectEqual(wall_at, try g.link(try g.link(sock_id, 5), 0));
    const w2 = try bim.recognizeWall(&g, wall_id);
    try t.expectApproxEqAbs(@as(f64, 2.0), w2.local_origin[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.2), w2.body_start[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 2.2), w2.start_local[1], 1e-9);
    const sock_world = try g.relativePlacement(try g.link(sock_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 2.4), sock_world.origin[1], 1e-9);

    // Raising base_z and rotating 90 degrees keeps socket attached and moves it rigidly.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .base_z = 0.5, .start = .{ 0, 2.2 }, .end = .{ 0, 6.2 } });
    _ = try o.commit(base);
    try t.expectEqual(wall_at, try g.link(wall_id, 5));
    const sock_rot = try g.relativePlacement(try g.link(sock_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, -0.2), sock_rot.origin[0], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 3.2), sock_rot.origin[1], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.8), sock_rot.origin[2], 1e-9);
}

test "issue #199: 3-point collinear Axis polyline preserves reference-line Y offset" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x1992);
    const rnd = seedBytes(0x1993);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const storey_at = try g.link(boot.storey, 5);
    const wall_at = try common.local(&g, storey_at, .{ 0, 0, 0 }, null);
    const solid = try common.box(&g, .{ 2.0, 0.2, 0.0 }, 4.0, 0.4, 3.0);
    const line = try common.polyline(&g, &.{ .{ 0, 0.1 }, .{ 2, 0.1 }, .{ 4, 0.1 } }, false, false);
    const axis_rep = try common.shape(&g, 0, boot.axis_context, "Axis", "Curve2D", &.{ctx.ref(line)});
    const body_rep = try common.shape(&g, 0, boot.body_context, "Body", "SweptSolid", &.{ctx.ref(solid)});
    const pds = try common.definition(&g, 0, &.{ axis_rep, body_rep });
    const wg = common.gid(&rnd, 0);
    const wall_id = try common.createProduct(&g, "IFCWALL", wg, 0, "ThreePtAxis", wall_at, pds, &.{ .omitted, .{ .enumeration = "SOLIDWALL" } });
    const cg = common.gid(&rnd, 1);
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", cg, 0, ctx.list(&.{ctx.ref(wall_id)}), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .height = 3.5 });
    _ = try o.commit(base);

    for (try g.refs(try g.link(wall_id, 6), 2)) |rep| {
        if (!g.eq(rep, 1, .string, "Axis")) continue;
        const pts = try common.readPolyline2d(&g, (try g.refs(rep, 3))[0], false);
        try t.expectApproxEqAbs(@as(f64, 0.1), pts[0][1], 1e-9);
        try t.expectApproxEqAbs(@as(f64, 0.1), pts[1][1], 1e-9);
    }
}

test "issue #201: clipWallToRoof uses polygonal bounded half-space when wall extends outside roof" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2010);
    const rnd = seedBytes(0x2011);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const roof_id = (try shell.createRoof(&g, .{
        .storey_id = boot.storey,
        .outline = &.{ .{ 0, -1 }, .{ 5, -1 }, .{ 5, 1 }, .{ 0, 1 } },
        .eave_z = 2.5,
        .thickness = 0.2,
        .pitch_radians = 0.3,
        .slope_direction = .{ 1, 0 },
        .name = "Roof",
        .random_bytes = rnd[64..96],
    })).id;
    _ = try o.commit(base);

    try o.begin();
    const inside_wall = (try bim.createStraightWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 5, 0 },
        .base_z = 0,
        .thickness = 0.3,
        .height = 12,
        .name = "Inside",
        .random_bytes = rnd[96..128],
    })).wall_id;
    const extending_wall = (try bim.createStraightWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 10, 0 },
        .base_z = 0,
        .thickness = 0.3,
        .height = 12,
        .name = "Extending",
        .random_bytes = rnd[128..160],
    })).wall_id;
    const grazing_wall = (try bim.createStraightWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 5, 0 },
        .end = .{ 10, 0 },
        .base_z = 0,
        .thickness = 0.3,
        .height = 12,
        .name = "Grazing",
        .random_bytes = rnd[160..192],
    })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.clipWallToRoof(&g, .{ .wall_id = inside_wall, .roof_id = roof_id });
    _ = try o.commit(base);
    // Even initially covered walls retain the roof's finite polygon boundary (#201).
    const inside_half = try g.link((try bim.recognizeWall(&g, inside_wall)).top_item_id, 2);
    try t.expect(g.is(inside_half, "IFCPOLYGONALBOUNDEDHALFSPACE"));
    // Extending inside_wall past the 5 m roof keeps the bounded clip and allows a high window outside the roof.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = inside_wall, .end = .{ 10, 0 } });
    _ = try o.commit(base);
    const wrnd0 = seedBytes(0x2019);
    try o.begin();
    _ = try bim.placeHostedWindow(&g, .{
        .wall_id = inside_wall,
        .offset_along_wall = 7.0,
        .sill_height = 6.0,
        .width = 1.0,
        .height = 2.0,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "AfterExtend",
        .random_bytes = wrnd0[0..80],
    });
    _ = try o.commit(base);
    // Moving inside_wall completely outside the roof drops the clip cleanly.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = inside_wall, .start = .{ 0, 3 }, .end = .{ 10, 3 } });
    _ = try o.commit(base);
    try t.expectEqual(@as(u32, 0), (try bim.recognizeWallDetails(&g, inside_wall)).clip_count);

    try o.begin();
    _ = try bim.clipWallToRoof(&g, .{ .wall_id = extending_wall, .roof_id = roof_id });
    _ = try o.commit(base);
    const ext_w = try bim.recognizeWall(&g, extending_wall);
    const ext_half = try g.link(ext_w.top_item_id, 2);
    try t.expect(g.is(ext_half, "IFCPOLYGONALBOUNDEDHALFSPACE"));
    try t.expectEqual(@as(u32, 1), ext_w.ends.count);
    try t.expect(ext_w.ends.clips[0].boundary != null);

    // Grazing-only wall outside the roof footprint is refused.
    try o.begin();
    try t.expectError(error.WallOutsideRoofFootprint, bim.clipWallToRoof(&g, .{ .wall_id = grazing_wall, .roof_id = roof_id }));

    // A tall window placed outside the roof (x=6..7) is permitted, while one under the roof (x=1..2) is refused.
    const wrnd = seedBytes(0x2012);
    try o.begin();
    _ = try bim.placeHostedWindow(&g, .{
        .wall_id = extending_wall,
        .offset_along_wall = 6.0,
        .sill_height = 5.0,
        .width = 1.0,
        .height = 2.0,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "HighOutside",
        .random_bytes = wrnd[0..80],
    });
    _ = try o.commit(base);
    try o.begin();
    try t.expectError(error.OpeningIntersectsRoofClip, bim.placeHostedWindow(&g, .{
        .wall_id = extending_wall,
        .offset_along_wall = 1.0,
        .sill_height = 2.0,
        .width = 1.0,
        .height = 2.0,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "HighUnderRoof",
        .random_bytes = wrnd[80..160],
    }));

    // Unclip reclaims the bounded half-space cleanly.
    try o.begin();
    _ = try bim.unclipWall(&g, extending_wall);
    _ = try o.commit(base);
    try t.expectEqual(@as(u32, 0), (try bim.recognizeWallDetails(&g, extending_wall)).clip_count);
}

test "issue #177: updateWall re-solves L/T joints and unjoinWall squares partner ends" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x1770);
    const rnd = seedBytes(0x1771);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const a = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "A", .random_bytes = rnd[64..96] })).wall_id;
    const b = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 0 }, .end = .{ 5, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "B", .random_bytes = rnd[96..128] })).wall_id;
    const c = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 4 }, .end = .{ 0, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "C", .random_bytes = rnd[128..160] })).wall_id;
    const stem = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 2.5, 0 }, .end = .{ 2.5, 3 }, .base_z = 0, .thickness = 0.2, .height = 3, .name = "Stem", .random_bytes = rnd[160..192] })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = rnd[192..208] });
    _ = try bim.joinWalls(&g, .{ .wall_a_id = b, .wall_b_id = c, .random_bytes = rnd[208..224] });
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = stem, .mode = .t_butt, .random_bytes = rnd[224..240] });
    _ = try o.commit(base);

    // Same-thickness no-op keeps joints intact.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = a, .thickness = 0.3 });
    _ = try o.commit(base);
    try t.expectEqual(@as(usize, 2), (try bim.recognizeWallDetails(&g, a)).connected_wall_ids.len);

    // Making A thicker updates B's miter skew to +0.25 AND trims the T-butt stem start to y = 0.25.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = a, .thickness = 0.5 });
    _ = try o.commit(base);
    const da = try bim.recognizeWallDetails(&g, a);
    const db = try bim.recognizeWallDetails(&g, b);
    try t.expectApproxEqAbs(@as(f64, -0.15), da.end_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.25), db.start_skew, 1e-9);
    try t.expectEqual(@as(usize, 2), da.connected_wall_ids.len);
    try t.expectApproxEqAbs(@as(f64, 0.25), (try bim.recognizeWall(&g, stem)).start_local[1], 1e-9);

    // Moving the far end of A keeps A-B and A-stem joined.
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = a, .start = .{ -1, 0 } });
    _ = try o.commit(base);
    try t.expectApproxEqAbs(@as(f64, -0.15), (try bim.recognizeWallDetails(&g, a)).end_skew, 1e-9);
    try t.expectEqual(@as(usize, 2), (try bim.recognizeWallDetails(&g, a)).connected_wall_ids.len);

    // unjoinWall(a) squares BOTH a and b's start while preserving b-c!
    try o.begin();
    _ = try bim.unjoinWall(&g, a);
    _ = try o.commit(base);
    try t.expectEqual(@as(usize, 0), (try bim.recognizeWallDetails(&g, a)).connected_wall_ids.len);
    try t.expectApproxEqAbs(@as(f64, 0.0), (try bim.recognizeWallDetails(&g, a)).end_skew, 1e-9);
    const db_after = try bim.recognizeWallDetails(&g, b);
    try t.expectApproxEqAbs(@as(f64, 0.0), db_after.start_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, -0.15), db_after.end_skew, 1e-9);
    try t.expectEqualSlices(u64, &.{c}, db_after.connected_wall_ids);
}

test "issue #177: removeProduct squares surviving partner wall end while keeping other joints" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x1772);
    const rnd = seedBytes(0x1773);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const a = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .body_rgba = .{ 0.6, 0.3, 0.2, 1 }, .name = "A", .random_bytes = rnd[0..32] })).wall_id;
    const b = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 0 }, .end = .{ 5, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .body_rgba = .{ 0.6, 0.3, 0.2, 1 }, .name = "B", .random_bytes = rnd[32..64] })).wall_id;
    const c = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 4 }, .end = .{ 0, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .body_rgba = .{ 0.6, 0.3, 0.2, 1 }, .name = "C", .random_bytes = rnd[64..96] })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = rnd[96..112] });
    _ = try bim.joinWalls(&g, .{ .wall_a_id = b, .wall_b_id = c, .random_bytes = rnd[112..128] });
    _ = try o.commit(base);

    var del = try common.deps.safe_delete.removeProduct(&o, base, a, .{}, t.allocator);
    defer del.deinit(t.allocator);

    const db = try bim.recognizeWallDetails(&g, b);
    try t.expectApproxEqAbs(@as(f64, 0.0), db.start_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, -0.15), db.end_skew, 1e-9);
    try t.expectEqualSlices(u64, &.{c}, db.connected_wall_ids);
}

test "issue #200: 70-deep acyclic assembly resolves storey while cyclic assembly returns CyclicAggregation" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2008);
    const rnd = seedBytes(0x2009);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const wall_id = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 4, 0 }, .base_z = 0, .thickness = 0.2, .height = 3, .name = "Deep", .random_bytes = rnd[0..32] })).wall_id;
    _ = try o.commit(base);

    try o.begin();
    for (try g.related(wall_id, "IFCRELCONTAINEDINSPATIALSTRUCTURE")) |rel| {
        try o.delete(base, try common.deps.properties.rowFor(&o, base, rel));
    }
    var cur: u64 = wall_id;
    for (0..70) |depth| {
        const s = seedBytes(@intCast(0x3000 + depth));
        const ag = common.gid(&s, 0);
        const rg = common.gid(&s, 1);
        const parent = try g.create("IFCELEMENTASSEMBLY", &.{ ctx.str(&ag), .omitted, ctx.str("Layer"), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
        try common.relation(&g, "IFCRELAGGREGATES", rg, 0, ctx.ref(parent), ctx.list(&.{ctx.ref(cur)}));
        cur = parent;
    }
    const cg = common.gid(&rnd, 3);
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", cg, 0, ctx.list(&.{ctx.ref(cur)}), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try t.expectEqual(boot.storey, (try bim.recognizeWall(&g, wall_id)).storey_id);

    // Explicit cyclic assembly check: a1 -> a2 -> a1 containing cyc_wall must return CyclicAggregation.
    try o.begin();
    const cyc_wall = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 5 }, .end = .{ 4, 5 }, .base_z = 0, .thickness = 0.2, .height = 3, .name = "Cyc", .random_bytes = rnd[64..96] })).wall_id;
    for (try g.related(cyc_wall, "IFCRELCONTAINEDINSPATIALSTRUCTURE")) |rel| {
        try o.delete(base, try common.deps.properties.rowFor(&o, base, rel));
    }
    const s1 = seedBytes(0x4001);
    const s2 = seedBytes(0x4002);
    const g1 = common.gid(&s1, 0);
    const g2 = common.gid(&s2, 0);
    const a1 = try g.create("IFCELEMENTASSEMBLY", &.{ ctx.str(&g1), .omitted, ctx.str("Cyc1"), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    const a2 = try g.create("IFCELEMENTASSEMBLY", &.{ ctx.str(&g2), .omitted, ctx.str("Cyc2"), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    try common.relation(&g, "IFCRELAGGREGATES", common.gid(&s1, 1), 0, ctx.ref(a1), ctx.list(&.{ ctx.ref(cyc_wall), ctx.ref(a2) }));
    try common.relation(&g, "IFCRELAGGREGATES", common.gid(&s2, 1), 0, ctx.ref(a2), ctx.list(&.{ctx.ref(a1)}));
    _ = try o.commit(base);

    try t.expectError(error.CyclicAggregation, bim.recognizeWall(&g, cyc_wall));
}

test "issue #199: mixed placement branches carry hosted attachments while isolating unrelated wall" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2101);
    const rnd = seedBytes(0x2102);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const wall_id = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 4, 0 }, .base_z = 0, .thickness = 0.4, .height = 3, .name = "Host", .random_bytes = rnd[0..32] })).wall_id;
    const wall_at = try g.link(wall_id, 5);
    // Hosted socket (IfcOutlet) placed relative to wall_at
    const sock_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(wall_at), ctx.ref(try common.axis3(&g, .{ 1, 0.2, 0.3 }, .{ 1, 0, 0 })) });
    const sock_g = common.gid(&rnd, 2);
    const sock_id = try g.create("IFCOUTLET", &.{ ctx.str(&sock_g), .omitted, ctx.str("Socket"), .omitted, .omitted, ctx.ref(sock_at), .omitted, .omitted, .omitted });
    // Unrelated wall placed relative to wall_at forces placement branching
    const other_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(wall_at), ctx.ref(try common.axis3(&g, .{ 3, 0.2, 0.8 }, .{ 1, 0, 0 })) });
    const other_g = common.gid(&rnd, 3);
    const other_id = try g.create("IFCWALL", &.{ ctx.str(&other_g), .omitted, ctx.str("Extra"), .omitted, .omitted, ctx.ref(other_at), .omitted, .omitted, .{ .enumeration = "SOLIDWALL" } });
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", common.gid(&rnd, 4), 0, ctx.list(&.{ ctx.ref(sock_id), ctx.ref(other_id) }), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try t.expect((try bim.recognizeWall(&g, wall_id)).shared_placement);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .start = .{ 0, 2 }, .end = .{ 4, 2 } });
    _ = try o.commit(base);

    const storey_at = try g.link(boot.storey, 5);
    const sock_pose = try g.relativePlacement(try g.link(sock_id, 5), storey_at);
    const other_pose = try g.relativePlacement(try g.link(other_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 2.2), sock_pose.origin[1], 1e-6);
    try t.expectApproxEqAbs(@as(f64, 0.2), other_pose.origin[1], 1e-6);
    try t.expectEqual(try g.link(wall_id, 5), try g.link(try g.link(sock_id, 5), 0));
}

test "issue #199: centered foreign wall keeps X origin on height edit and bent Axis is rejected" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2111);
    const rnd = seedBytes(0x2112);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    // Centered foreign wall spanning local X = -2..2 with socket at X = 1
    try o.begin();
    const storey_at = try g.link(boot.storey, 5);
    const wall_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(storey_at), ctx.ref(try common.axis3(&g, .{ 0, 0, 0 }, .{ 1, 0, 0 })) });
    const prof = try g.create("IFCRECTANGLEPROFILEDEF", &.{ .{ .enumeration = "AREA" }, .omitted, .omitted, .{ .real64 = 4.0 }, .{ .real64 = 0.4 } });
    const solid = try g.create("IFCEXTRUDEDAREASOLID", &.{ ctx.ref(prof), ctx.ref(try common.axis3(&g, .{ 0, 0.2, 0 }, .{ 1, 0, 0 })), ctx.ref(try g.create("IFCDIRECTION", &.{ctx.list(&.{ .{ .real64 = 0 }, .{ .real64 = 0 }, .{ .real64 = 1 } })})), .{ .real64 = 3.0 } });
    const p0 = try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = -2 }, .{ .real64 = 0 } })});
    const p1 = try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = 2 }, .{ .real64 = 0 } })});
    const axis_line = try g.create("IFCPOLYLINE", &.{ctx.list(&.{ ctx.ref(p0), ctx.ref(p1) })});
    const axis_rep = try g.create("IFCSHAPEREPRESENTATION", &.{ ctx.ref(boot.axis_context), ctx.str("Axis"), ctx.str("Curve2D"), ctx.list(&.{ctx.ref(axis_line)}) });
    const body_rep = try g.create("IFCSHAPEREPRESENTATION", &.{ ctx.ref(boot.body_context), ctx.str("Body"), ctx.str("SweptSolid"), ctx.list(&.{ctx.ref(solid)}) });
    const shape = try g.create("IFCPRODUCTDEFINITIONSHAPE", &.{ .omitted, .omitted, ctx.list(&.{ ctx.ref(axis_rep), ctx.ref(body_rep) }) });
    const wg = common.gid(&rnd, 0);
    const wall_id = try g.create("IFCWALL", &.{ ctx.str(&wg), .omitted, ctx.str("Centered"), .omitted, .omitted, ctx.ref(wall_at), ctx.ref(shape), .omitted, .{ .enumeration = "SOLIDWALL" } });
    const sock_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(wall_at), ctx.ref(try common.axis3(&g, .{ 1, 0.4, 0.3 }, .{ 1, 0, 0 })) });
    const sg = common.gid(&rnd, 1);
    const sock_id = try g.create("IFCOUTLET", &.{ ctx.str(&sg), .omitted, ctx.str("Sock"), .omitted, .omitted, ctx.ref(sock_at), .omitted, .omitted, .omitted });
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", common.gid(&rnd, 2), 0, ctx.list(&.{ ctx.ref(wall_id), ctx.ref(sock_id) }), ctx.ref(boot.storey));
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .height = 3.5 });
    _ = try o.commit(base);

    const w_pose = try g.relativePlacement(try g.link(wall_id, 5), storey_at);
    const s_pose = try g.relativePlacement(try g.link(sock_id, 5), storey_at);
    try t.expectApproxEqAbs(@as(f64, 0.0), w_pose.origin[0], 1e-6);
    try t.expectApproxEqAbs(@as(f64, 1.0), s_pose.origin[0], 1e-6);
    try t.expectApproxEqAbs(@as(f64, -2.0), (try bim.recognizeWall(&g, wall_id)).start_local[0], 1e-6);
    try t.expectApproxEqAbs(@as(f64, 2.0), (try bim.recognizeWall(&g, wall_id)).end_local[0], 1e-6);

    // Bent 3-point Axis must be rejected with error.UnsupportedBody
    try o.begin();
    const bp0 = try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = 0 }, .{ .real64 = 0.1 } })});
    const bp1 = try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = 2 }, .{ .real64 = 0.25 } })});
    const bp2 = try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = 4 }, .{ .real64 = 0.1 } })});
    const bent_line = try g.create("IFCPOLYLINE", &.{ctx.list(&.{ ctx.ref(bp0), ctx.ref(bp1), ctx.ref(bp2) })});
    const w_shape = try g.link(wall_id, 6);
    const w_reps = try g.refs(w_shape, 2);
    try g.set(w_reps[0], 3, ctx.list(&.{ctx.ref(bent_line)}));
    _ = try o.commit(base);

    try o.begin();
    try t.expectError(error.UnsupportedBody, bim.updateWall(&g, .{ .wall_id = wall_id, .height = 4.0 }));
    o.abort();
}

test "issue #177: thickening T-stem rejects overlap and 66 T-stems all update" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2121);
    const rnd = seedBytes(0x2122);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    // Case 1: thickening T-stem D into corner wall B must return AmbiguousWallJunction
    try o.begin();
    const a = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "A", .random_bytes = rnd[0..32] })).wall_id;
    const b = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 0 }, .end = .{ 5, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "B", .random_bytes = rnd[32..64] })).wall_id;
    const d = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 4.65, 0 }, .end = .{ 4.65, 3 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "D", .random_bytes = rnd[64..96] })).wall_id;
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = rnd[96..112] });
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = d, .mode = .t_butt, .random_bytes = rnd[112..128] });
    _ = try o.commit(base);

    try o.begin();
    try t.expectError(error.AmbiguousWallJunction, bim.updateWall(&g, .{ .wall_id = d, .thickness = 1.0 }));
    o.abort();

    // Case 2: 66 T-stems on a 70 m host wall all update when host thickens from 0.3 to 0.5
    try o.begin();
    const host = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 20 }, .end = .{ 70, 20 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "Host70", .random_bytes = seedBytes(0x2130)[0..32] })).wall_id;
    var stems: [66]u64 = undefined;
    for (0..66) |idx| {
        const x: f64 = 2.0 + @as(f64, @floatFromInt(idx));
        const s = seedBytes(@intCast(0x2200 + idx));
        stems[idx] = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ x, 20 }, .end = .{ x, 23 }, .base_z = 0, .thickness = 0.2, .height = 3, .name = "Stem", .random_bytes = s[0..32] })).wall_id;
        _ = try bim.joinWalls(&g, .{ .wall_a_id = host, .wall_b_id = stems[idx], .mode = .t_butt, .random_bytes = s[32..48] });
    }
    _ = try o.commit(base);

    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = host, .thickness = 0.5 });
    _ = try o.commit(base);

    for (stems) |sid| {
        const w = try bim.recognizeWall(&g, sid);
        try t.expectApproxEqAbs(@as(f64, 20.25), w.start_local[1], 1e-6);
    }
}

test "issue #177: removeProduct copy-on-writes shared representation without mutating other wall" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2141);
    const rnd = seedBytes(0x2142);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const a = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "A", .random_bytes = rnd[0..32] })).wall_id;
    const b = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 0 }, .end = .{ 5, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "B", .random_bytes = rnd[32..64] })).wall_id;
    const c = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 4 }, .end = .{ 0, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "C", .random_bytes = rnd[64..96] })).wall_id;
    _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = rnd[96..112] });
    _ = try bim.joinWalls(&g, .{ .wall_a_id = b, .wall_b_id = c, .random_bytes = rnd[112..128] });
    // Create another wall sharing B's IfcProductDefinitionShape directly
    const storey_at = try g.link(boot.storey, 5);
    const other_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(storey_at), ctx.ref(try common.axis3(&g, .{ 10, 10, 0 }, .{ 1, 0, 0 })) });
    const other_g = common.gid(&seedBytes(0x2143), 0);
    const other = try g.create("IFCWALL", &.{ ctx.str(&other_g), .omitted, ctx.str("Other"), .omitted, .omitted, ctx.ref(other_at), ctx.ref(try g.link(b, 6)), .omitted, .{ .enumeration = "SOLIDWALL" } });
    try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", common.gid(&seedBytes(0x2143), 1), 0, ctx.list(&.{ctx.ref(other)}), ctx.ref(boot.storey));
    _ = try o.commit(base);

    const b_pds_before = try g.link(b, 6);
    var del = try common.deps.safe_delete.removeProduct(&o, base, a, .{}, t.allocator);
    defer del.deinit(t.allocator);

    try t.expect(try g.link(b, 6) != b_pds_before);
    try t.expectEqual(b_pds_before, try g.link(other, 6));
    try t.expectApproxEqAbs(@as(f64, 0.0), (try bim.recognizeWallDetails(&g, b)).start_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, -0.15), (try bim.recognizeWallDetails(&g, b)).end_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0.15), (try bim.recognizeWallDetails(&g, other)).start_skew, 1e-9);
    try t.expectApproxEqAbs(@as(f64, -0.15), (try bim.recognizeWallDetails(&g, other)).end_skew, 1e-9);
}

test "issue #201: gable-clipped wall moved outside roof footprint and back re-clips cleanly" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    const boot_rnd = seedBytes(0x2151);
    const rnd = seedBytes(0x2152);

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
    _ = try o.commit(base);

    try o.begin();
    const roof_id = (try shell.createGableRoof(&g, .{ .storey_id = boot.storey, .ridge_start = .{ 0, 0 }, .ridge_end = .{ 5, 0 }, .span = 4, .eave_z = 2.5, .thickness = 0.2, .pitch_radians = 0.4, .name = "G", .random_bytes = rnd[0..80] })).wall_id;
    const wall_id = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, -1 }, .end = .{ 9, -1 }, .base_z = 0, .thickness = 0.2, .height = 3.0, .name = "W", .random_bytes = rnd[80..112] })).wall_id;
    _ = try bim.clipWallToRoof(&g, .{ .wall_id = wall_id, .roof_id = roof_id });
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .height = 8.0 });
    _ = try o.commit(base);

    try t.expectEqual(@as(u32, 2), (try bim.recognizeWallDetails(&g, wall_id)).clip_count);

    // Move outside roof footprint: active clip count is 0, but bounded clips remain retained
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .start = .{ 0, 3 }, .end = .{ 9, 3 } });
    _ = try o.commit(base);
    try t.expectEqual(@as(u32, 0), (try bim.recognizeWallDetails(&g, wall_id)).clip_count);

    // Move back under roof footprint: both gable slopes automatically re-engage
    try o.begin();
    _ = try bim.updateWall(&g, .{ .wall_id = wall_id, .start = .{ 0, -1 }, .end = .{ 9, -1 } });
    _ = try o.commit(base);
    try t.expectEqual(@as(u32, 2), (try bim.recognizeWallDetails(&g, wall_id)).clip_count);
}

test "issue #177: removeProduct clones IfcTopologyRepresentation, styles, and layers across repeated deletes and index modes" {
    for ([_]bool{ false, true }) |with_index| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        if (with_index) try o.prepareReferenceIndex(base, 4 * 1024 * 1024);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
        const boot_rnd = seedBytes(0x2161);
        const rnd = seedBytes(0x2162);

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, boot_rnd[0..112]);
        _ = try o.commit(base);

        try o.begin();
        const a = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "A", .random_bytes = rnd[0..32] })).wall_id;
        const b = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 0 }, .end = .{ 5, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "B", .random_bytes = rnd[32..64] })).wall_id;
        const c = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 5, 4 }, .end = .{ 0, 4 }, .base_z = 0, .thickness = 0.3, .height = 3, .name = "C", .random_bytes = rnd[64..96] })).wall_id;
        _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = rnd[96..112] });
        _ = try bim.joinWalls(&g, .{ .wall_a_id = b, .wall_b_id = c, .random_bytes = rnd[112..128] });

        // Attach an IfcTopologyRepresentation, an IfcStyledItem on B's solid, and an
        // IfcPresentationLayerAssignment on B's Body rep + topology rep, then share B's PDS with `other`.
        const b_pds = try g.link(b, 6);
        const orig_reps = try g.refs(b_pds, 2);
        var b_body: u64 = 0;
        var b_axis: u64 = 0;
        for (orig_reps) |rid| {
            if (g.is(rid, "IFCSHAPEREPRESENTATION") and g.eq(rid, 1, .string, "Body")) b_body = rid;
            if (g.is(rid, "IFCSHAPEREPRESENTATION") and g.eq(rid, 1, .string, "Axis")) b_axis = rid;
        }
        try t.expect(b_body != 0 and b_axis != 0);
        const b_solid = (try g.refs(b_body, 3))[0];
        const vpt = try g.create("IFCVERTEXPOINT", &.{ctx.ref(try g.create("IFCCARTESIANPOINT", &.{ctx.list(&.{ .{ .real64 = 0 }, .{ .real64 = 0 }, .{ .real64 = 0 } })}))});
        const topo_rep = try g.create("IFCTOPOLOGYREPRESENTATION", &.{ ctx.ref(boot.body_context), ctx.str("Reference"), ctx.str("Vertex"), ctx.list(&.{ctx.ref(vpt)}) });
        const next_reps = try arena.allocator().alloc(edit.values.Value, orig_reps.len + 1);
        for (orig_reps, 0..) |rid, idx| next_reps[idx] = ctx.ref(rid);
        next_reps[orig_reps.len] = ctx.ref(topo_rep);
        try g.set(b_pds, 2, ctx.list(next_reps));

        const col = try g.create("IFCCOLOURRGB", &.{ .omitted, .{ .real64 = 0.2 }, .{ .real64 = 0.3 }, .{ .real64 = 0.4 } });
        const shading = try g.create("IFCSURFACESTYLESHADING", &.{ ctx.ref(col), .omitted });
        const style = try g.create("IFCSURFACESTYLE", &.{ ctx.str("WallStyle"), .{ .enumeration = "BOTH" }, ctx.list(&.{ctx.ref(shading)}) });
        const styled_item = try g.create("IFCSTYLEDITEM", &.{ ctx.ref(b_solid), ctx.list(&.{ctx.ref(style)}), ctx.str("WallStyled") });
        const layer = try g.create("IFCPRESENTATIONLAYERASSIGNMENT", &.{ ctx.str("WallLayer"), .omitted, ctx.list(&.{ ctx.ref(b_body), ctx.ref(b_axis) }), .omitted });

        const storey_at = try g.link(boot.storey, 5);
        const other_at = try g.create("IFCLOCALPLACEMENT", &.{ ctx.ref(storey_at), ctx.ref(try common.axis3(&g, .{ 10, 10, 0 }, .{ 1, 0, 0 })) });
        const other_g = common.gid(&seedBytes(0x2163), 0);
        const other = try g.create("IFCWALL", &.{ ctx.str(&other_g), .omitted, ctx.str("Other"), .omitted, .omitted, ctx.ref(other_at), ctx.ref(b_pds), .omitted, .{ .enumeration = "SOLIDWALL" } });
        try common.relation(&g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", common.gid(&seedBytes(0x2163), 1), 0, ctx.list(&.{ctx.ref(other)}), ctx.ref(boot.storey));
        _ = try o.commit(base);

        // 0. Dry-run preview must match commit's removed/updated/created counts without mutating the model.
        const rev_before = o.revision;
        var dry_a = try common.deps.safe_delete.removeProduct(&o, base, a, .{ .dry_run = true }, t.allocator);
        defer dry_a.deinit(t.allocator);
        try t.expectEqual(rev_before, o.revision);
        try t.expectEqual(b_pds, try g.link(b, 6));

        // 1. Delete A: B forks PDS, Body, Solid, Axis, and IfcTopologyRepresentation; styles and layers cloned/assigned.
        var del_a = try common.deps.safe_delete.removeProduct(&o, base, a, .{}, t.allocator);
        defer del_a.deinit(t.allocator);
        try t.expectEqual(dry_a.removed_ids.len, del_a.removed_ids.len);
        try t.expectEqual(dry_a.updated_ids.len, del_a.updated_ids.len);
        try t.expectEqual(dry_a.created.len, del_a.created.len);
        try t.expectEqual(del_a.summary.?.touched_ids.len, del_a.removed_ids.len + del_a.updated_ids.len + del_a.created.len);

        const new_b_pds = try g.link(b, 6);
        try t.expect(new_b_pds != b_pds);
        try t.expectEqual(b_pds, try g.link(other, 6));
        const new_b_reps = try g.refs(new_b_pds, 2);
        var new_b_body: u64 = 0;
        var new_b_axis: u64 = 0;
        var new_b_topo: u64 = 0;
        for (new_b_reps) |rid| {
            if (g.is(rid, "IFCSHAPEREPRESENTATION") and g.eq(rid, 1, .string, "Body")) new_b_body = rid;
            if (g.is(rid, "IFCSHAPEREPRESENTATION") and g.eq(rid, 1, .string, "Axis")) new_b_axis = rid;
            if (g.is(rid, "IFCTOPOLOGYREPRESENTATION")) new_b_topo = rid;
        }
        try t.expect(new_b_body != 0 and new_b_body != b_body);
        try t.expect(new_b_axis != 0 and new_b_axis != b_axis);
        try t.expect(new_b_topo != 0 and new_b_topo != topo_rep);
        const new_b_solid = (try g.refs(new_b_body, 3))[0];
        try t.expect(new_b_solid != b_solid);
        // Original IfcStyledItem still targets b_solid; cloned IfcStyledItem targets new_b_solid with same style.
        try t.expectEqual(b_solid, try g.link(styled_item, 0));
        const new_style_holders = try o.referenceHolders(base, new_b_solid, arena.allocator());
        var found_cloned_style = false;
        for (new_style_holders) |h| {
            if (g.is(h, "IFCSTYLEDITEM") and h != styled_item) {
                try t.expectEqual(new_b_solid, try g.link(h, 0));
                try t.expectEqualSlices(u64, &.{style}, try g.refs(h, 1));
                found_cloned_style = true;
            }
        }
        try t.expect(found_cloned_style);
        // Layer now includes both original and cloned Body + Axis representations.
        const layer_items = try g.refs(layer, 2);
        try t.expect(std.mem.indexOfScalar(u64, layer_items, b_body) != null);
        try t.expect(std.mem.indexOfScalar(u64, layer_items, new_b_body) != null);
        try t.expect(std.mem.indexOfScalar(u64, layer_items, b_axis) != null);
        try t.expect(std.mem.indexOfScalar(u64, layer_items, new_b_axis) != null);

        // Verify B's start polyline points are squared while other's start stays mitered (x0 != x1).
        const readWallXSpan = struct {
            fn call(gr: *const ctx.Graph, wid: u64) ![4]f64 {
                const pds = try gr.link(wid, 6);
                var body: u64 = 0;
                for (try gr.refs(pds, 2)) |rid| {
                    if (gr.is(rid, "IFCSHAPEREPRESENTATION") and gr.eq(rid, 1, .string, "Body")) body = rid;
                }
                const solid = (try gr.refs(body, 3))[0];
                const prof = try gr.link(solid, 0);
                const poly = try gr.link(prof, 2);
                const pts = try gr.refs(poly, 0);
                const coords = try common.readPolyline2d(gr, poly, true);
                _ = pts;
                var lo_lo: f64 = std.math.inf(f64);
                var lo_hi: f64 = -std.math.inf(f64);
                var hi_lo: f64 = std.math.inf(f64);
                var hi_hi: f64 = -std.math.inf(f64);
                for (coords) |pt| {
                    if (pt[0] < 2.0) {
                        lo_lo = @min(lo_lo, pt[0]);
                        lo_hi = @max(lo_hi, pt[0]);
                    } else {
                        hi_lo = @min(hi_lo, pt[0]);
                        hi_hi = @max(hi_hi, pt[0]);
                    }
                }
                return .{ lo_lo, lo_hi, hi_lo, hi_hi };
            }
        }.call;

        const b_span_after_a = try readWallXSpan(&g, b);
        try t.expectApproxEqAbs(@as(f64, 0.0), b_span_after_a[0], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 0.0), b_span_after_a[1], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 3.85), b_span_after_a[2], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 4.15), b_span_after_a[3], 1e-6);
        const o_span_after_a = try readWallXSpan(&g, other);
        try t.expectApproxEqAbs(@as(f64, -0.15), o_span_after_a[0], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 0.15), o_span_after_a[1], 1e-6);

        // 2. Repeated deletion: delete C too -> B's end is squared in place; undo/redo cleanly restores everything.
        var del_c = try common.deps.safe_delete.removeProduct(&o, base, c, .{}, t.allocator);
        defer del_c.deinit(t.allocator);
        const b_span_after_c = try readWallXSpan(&g, b);
        try t.expectApproxEqAbs(@as(f64, 0.0), b_span_after_c[0], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 0.0), b_span_after_c[1], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 4.0), b_span_after_c[2], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 4.0), b_span_after_c[3], 1e-6);
        const o_span_after_c = try readWallXSpan(&g, other);
        try t.expectApproxEqAbs(@as(f64, -0.15), o_span_after_c[0], 1e-6);
        try t.expectApproxEqAbs(@as(f64, 4.15), o_span_after_c[3], 1e-6);

        _ = try o.undo();
        try t.expectApproxEqAbs(@as(f64, 4.15), (try readWallXSpan(&g, b))[3], 1e-6);
        _ = try o.undo();
        try t.expectEqual(b_pds, try g.link(b, 6));
        _ = try o.redo();
        try t.expect(try g.link(b, 6) != b_pds);
        _ = try o.redo();
        try t.expectApproxEqAbs(@as(f64, 4.0), (try readWallXSpan(&g, b))[3], 1e-6);
    }
}
