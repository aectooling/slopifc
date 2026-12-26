const std = @import("std");
const t = std.testing;
const authoring = @import("authoring.zig");
const edit = @import("overlay.zig");
const header = @import("header.zig");
const writer = @import("writer.zig");
const parser = @import("../parser/parser.zig");
const validator = @import("../validator.zig");
const Schema = @import("../schema/metadata.zig").Schema;

const stamp: header.Stamp = .{
    .timestamp = "2026-11-22T12:00:00",
    .authors = &.{"Ada O'Neill"},
    .originating_system = "slopifc tests",
};
const spatial: authoring.Spatial = .{ .site = "Campus", .building = "Studio", .storey = "Ground" };
const owner: authoring.Owner = .{
    .person = "Ada",
    .organization = "Studio",
    .application = "Authoring test",
    .application_identifier = "slopifc-test",
    .application_version = "1.0",
    .timestamp = 0,
};

fn seededBytes() [112]u8 {
    var state: u32 = 0x5eed;
    var bytes: [112]u8 = undefined;
    for (&bytes) |*byte| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        byte.* = @truncate(state);
    }
    return bytes;
}

test "bootstrap derives each spatial relationship ID from its child and rejects duplicate roots" {
    const random = seededBytes();
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    const opts: authoring.Options = .{ .project_name = "P", .spatial = spatial, .stable_ids = true };
    try o.begin();
    try t.expectError(error.DuplicateGlobalId, authoring.bootstrap(&o, base, opts, &@as([64]u8, @splat(0))));
    try o.begin();
    _ = try authoring.bootstrap(&o, base, opts, random[0..64]);
    _ = try o.commit(base);
    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);
    var expected = random;
    for (1..4) |child| @import("products.zig").relationshipId(&expected, child + 3, child, .aggregates);
    for (0..7) |i| try t.expect(std.mem.indexOf(u8, saved.bytes, &authoring.globalId(expected[i * 16 ..][0..16].*)) != null);
}

test "authoring bootstrap reparses across schemas and IFC4 matches a seeded golden file" {
    const random = seededBytes();
    for ([_]Schema{ .ifc4, .ifc2x3, .ifc4x3_add2 }) |schema| {
        var store = try authoring.emptyStore(t.allocator, schema);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = schema };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        try t.expectEqual(@as(usize, 0), store.count());
        try o.begin();
        const result = try authoring.bootstrap(&o, base, .{
            .project_name = "O'Neill — pilot",
            .length_prefix = "milli",
            .spatial = spatial,
            .owner = if (schema == .ifc2x3) owner else null,
            .header_stamp = stamp,
        }, &random);
        try t.expectEqual(@as(u32, 0), o.live_count);
        const summary = try o.commit(base);
        try t.expectEqual(@as(u64, 1), summary.revision);
        try t.expectEqual(@as(usize, if (schema == .ifc2x3) 25 else 20), summary.touched_ids.len);
        try t.expectEqual(schema == .ifc2x3, result.owner_history != 0);

        const saved = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(saved.bytes);
        if (schema == .ifc4) try t.expectEqualStrings(@embedFile("../testing/bootstrap-ifc4.ifc.txt"), saved.bytes);
        var file = try parser.parseBytes(t.allocator, saved.bytes, "bootstrap.ifc");
        defer file.deinit();
        try t.expectEqual(summary.touched_ids.len, file.instanceCount());
        var report = try validator.validate(t.allocator, &file, try validator.bind(store.schema()), .{});
        defer report.deinit();
        try t.expect(report.verdict != .invalid);
        // The current profile reports schema-wide incomplete metadata coverage.
        for (report.diagnostics) |diagnostic| {
            try t.expectEqual(.unsupported_validation_feature, diagnostic.code);
            try t.expectEqual(@as(?u64, null), diagnostic.instance_id);
        }

        _ = try o.undo();
        const undone = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(undone.bytes);
        try t.expectEqualStrings(store.owned, undone.bytes);
        _ = try o.redo();
        try expectPull(base, &o, saved.bytes);
    }
}

test "a second storey, extruded space and contained wall round-trip in IFC2X3" {
    const schema: Schema = .ifc2x3;
    var store = try authoring.emptyStore(t.allocator, schema);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Rooms", .spatial = spatial, .owner = owner }, &seededBytes());
    _ = try o.commit(base);

    var random: [96]u8 = undefined;
    for (&random, 0..) |*byte, i| byte.* = @intCast(i);
    var metrics: authoring.BulkMetrics = .{};
    var upper: [1]u64 = undefined;
    try o.begin();
    try authoring.addStoreys(&o, base, boot.building, &.{.{ .name = "Upper", .elevation = 3.5 }}, boot.owner_history, random[0..32], &upper, &metrics);
    _ = try o.commit(base);

    var solid: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, .{
        .profile_kinds = &.{.polyline},
        .profile_parameters = &.{.{ 0, 0, 0, 0 }},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
        .kinds = &.{.extrusion},
        .directions = &.{.{ 0, 0, 1 }},
        .depths_or_angles = &.{2.8},
        .ring_points = &.{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3 }, .{ 0, 3 } },
        .ring_offsets = &.{ 0, 4 },
        .profile_ring_offsets = &.{ 0, 1 },
    }, &solid, &metrics, null);
    _ = try o.commit(base);

    var ids: [2]u64 = undefined;
    try o.begin();
    try authoring.addProducts(&o, base, .{
        .kinds = &.{ .space, .wall },
        .placements = .{ .positions = &.{ .{ 0, 0, 0 }, .{ 0, 0, 0 } } },
        .containers = &.{ upper[0], upper[0] },
        .body_context = boot.body_context,
        .owner_history = boot.owner_history,
        .items = &.{ solid[0], solid[0] },
        .item_offsets = &.{ 0, 1, 2 },
        .names = "RoomWall",
        .name_offsets = &.{ 0, 4, 8 },
        .random_bytes = random[32..],
    }, &ids, &metrics, null);
    _ = try o.commit(base);
    try o.begin();
    try o.setAttribute(base, ids[0], 7, .{ .string = "Meeting room" });
    _ = try o.commit(base);

    // The upper storey has an aggregation in its own batch and two
    // relationships in the product batch. Override one while it is staged.
    const expected = try edit.reference.exactHolders(&o, base, upper[0], null, t.allocator);
    defer t.allocator.free(expected);
    try t.expectEqual(3, expected.len);
    const index = &o.reference_index.?;
    const initial = try index.holdersFor(&o, base, upper[0], t.allocator);
    defer t.allocator.free(initial);
    try t.expectEqualSlices(u64, expected, initial);
    try o.begin();
    try o.setAttribute(base, expected[2], 2, .{ .string = "Named containment" });
    const staged = try index.holdersFor(&o, base, upper[0], t.allocator);
    defer t.allocator.free(staged);
    try t.expectEqualSlices(u64, expected, staged);
    o.abort();

    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);
    var file = try parser.parseBytes(t.allocator, saved.bytes, "rooms.ifc");
    defer file.deinit();
    try t.expectEqual(@as(usize, 2), file.byType("IFCBUILDINGSTOREY").count());
    const storey = file.byId(upper[0]).?;
    try t.expectEqual(@as(f64, 3.5), storey.valueAt(9).?.asReal().?);
    const local = file.refAt(storey, 5).?;
    try t.expectEqual(file.byId(boot.building).?.refIdAt(5), local.refIdAt(0));
    const location = file.refAt(local, 1).?.refIdAt(0).?;
    try t.expectEqual(@as(f64, 3.5), file.cartesianPointAt(location).?.c[2]);
    const room = file.byId(ids[0]).?;
    try t.expectEqualStrings("IFCSPACE", room.type_name);
    try t.expectEqualStrings("Room", room.stringAt(2).?);
    try t.expectEqualStrings("Meeting room", room.stringAt(7).?);
    const extrusion = file.byId(solid[0]).?;
    try t.expectEqualStrings("IFCARBITRARYCLOSEDPROFILEDEF", file.refAt(extrusion, 0).?.type_name);
    try t.expectEqual(@as(f64, 2.8), extrusion.valueAt(3).?.asReal().?);

    var aggregates = file.byType("IFCRELAGGREGATES");
    var room_parent_found = false;
    while (aggregates.next()) |rel| {
        if (rel.refIdAt(4) == upper[0]) {
            try t.expectEqual(@as(usize, 1), rel.listAt(5).?.len);
            try t.expectEqual(ids[0], rel.listAt(5).?[0].value.asRef().?);
            room_parent_found = true;
        }
    }
    try t.expect(room_parent_found);
    var containment = file.byType("IFCRELCONTAINEDINSPATIALSTRUCTURE");
    try t.expectEqual(@as(usize, 1), containment.count());
    const rel = containment.next().?;
    try t.expectEqual(upper[0], rel.refIdAt(5).?);
    try t.expectEqual(@as(usize, 1), rel.listAt(4).?.len);
    try t.expectEqual(ids[1], rel.listAt(4).?[0].value.asRef().?);
    var report = try validator.validate(t.allocator, &file, try validator.bind(store.schema()), .{});
    defer report.deinit();
    try t.expect(report.verdict != .invalid);
}

fn expectPull(base: edit.Base, o: *edit.EditOverlay, expected: []const u8) !void {
    var pull = try writer.Pull.init(t.allocator, base, o, 7);
    defer pull.deinit();
    var offset: usize = 0;
    while (try pull.next()) |chunk| {
        try t.expect(chunk.len <= expected.len - offset);
        try t.expectEqualSlices(u8, expected[offset..][0..chunk.len], chunk);
        offset += chunk.len;
        try pull.accept();
    }
    try t.expectEqual(expected.len, offset);
}
test "editable wall and hosted window publish once per command in each schema" {
    const bim = @import("bim_wall.zig");
    const context = @import("authoring_context.zig");
    for ([_]Schema{ .ifc4, .ifc2x3, .ifc4x3_add2 }) |schema| {
        var store = try authoring.emptyStore(t.allocator, schema);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = schema };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: context.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Walls", .length_prefix = "MILLI", .spatial = spatial, .owner = owner }, &seededBytes());
        _ = try o.commit(base);
        var random: [112]u8 = undefined;
        for (&random, 0..) |*b, i| b.* = @intCast(i);
        try o.begin();
        const wall = try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 3000, 4000 }, .base_z = 50, .thickness = 200, .height = 3000, .name = "Wall", .random_bytes = random[0..32] });
        _ = try o.commit(base);
        try o.begin();
        const win = try bim.placeHostedWindow(&g, .{ .wall_id = wall.wall_id, .offset_along_wall = 1000, .sill_height = 800, .width = 1200, .height = 1400, .frame_width = 60, .frame_depth = 100, .name = "Window", .random_bytes = random[32..] });
        _ = try o.commit(base);
        try o.begin();
        try t.expectError(error.OpeningOutOfBounds, bim.updateWall(&g, .{ .wall_id = wall.wall_id, .height = 1000 }));
        try t.expectEqual(@as(u64, 3), o.revision);
        try o.begin();
        _ = try bim.updateWall(&g, .{ .wall_id = wall.wall_id, .start = .{ 100, 100 }, .end = .{ 6100, 100 }, .thickness = 250 });
        _ = try o.commit(base);
        const before = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(before.bytes);
        try o.begin();
        _ = try bim.updateHostedWindow(&g, .{ .window_id = win.window_id, .offset_along_wall = 1400, .width = 1500 });
        _ = try o.commit(base);
        const recognized = try bim.recognizeHostedWindow(&g, win.window_id);
        try t.expectEqual(@as(f64, 1500), recognized.width);
        try t.expectEqual(@as(f64, 1400), recognized.offset_along_wall);
        const after = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(after.bytes);
        var file = try parser.parseBytes(t.allocator, after.bytes, "assembly.ifc");
        defer file.deinit();
        var report = try validator.validate(t.allocator, &file, try validator.bind(store.schema()), .{});
        defer report.deinit();
        try t.expect(report.verdict != .invalid);
        _ = try o.undo();
        try expectPull(base, &o, before.bytes);
        _ = try o.redo();
        try expectPull(base, &o, after.bytes);
    }
}
test "body styles share exact names and colours across commands and recheck live names" {
    const common = @import("bim_common.zig");
    const context = @import("authoring_context.zig");
    for ([_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 }) |schema| {
        var store = try authoring.emptyStore(t.allocator, schema);
        defer store.deinit();
        const base = edit.Base{ .store = &store, .schema = schema };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: context.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
        const rgba = common.Color{ 0.7, 0.3, 0.2, 1 };
        const label = "Mason's 赤";
        try o.begin();
        const original = (try common.bodyStyles(&g, rgba, label))[0].ref;
        _ = try o.commit(base);
        try o.begin();
        try t.expectEqual(original, (try common.bodyStyles(&g, rgba, label))[0].ref);
        try t.expect(original != (try common.bodyStyles(&g, rgba, null))[0].ref);
        try t.expect(original != (try common.bodyStyles(&g, rgba, "Other"))[0].ref);
        try t.expect(original != (try common.bodyStyles(&g, .{ 0.7, 0.3, 0.2, 0.4 }, label))[0].ref);
        try t.expectError(error.InvalidColour, common.bodyStyles(&g, null, label));
        try t.expectError(error.MalformedValue, common.bodyStyles(&g, rgba, "  "));
        const surface = if (schema == .ifc2x3) (try g.refs(original, 0))[0] else original;
        try g.set(surface, 0, context.str("Renamed"));
        try t.expect(original != (try common.bodyStyles(&g, rgba, label))[0].ref);
        _ = try o.commit(base);
    }
}

test "face-justified wall joins reclaim private paths while preserving shared resources" {
    const bim = @import("bim_wall.zig");
    const context = @import("authoring_context.zig");
    for ([_]@FieldType(bim.WallJoinInput, "mode"){ .auto, .l_miter, .l_butt }) |mode| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base = edit.Base{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: context.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Corner", .spatial = spatial }, &seededBytes());
        _ = try o.commit(base);
        var random: [80]u8 = undefined;
        for (&random, 0..) |*b, i| b.* = @intCast(i);
        var wall = bim.WallInput{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 2.5, .justification = .left, .body_rgba = .{ 0.7, 0.3, 0.2, 1 }, .name = "Wall", .random_bytes = random[0..32] };
        try o.begin();
        const a = (try bim.createStraightWall(&g, wall)).wall_id;
        _ = try o.commit(base);
        wall.start = wall.end;
        wall.end = .{ 5, 4 };
        wall.random_bytes = random[32..64];
        try o.begin();
        const b = (try bim.createStraightWall(&g, wall)).wall_id;
        _ = try o.commit(base);
        const old = (try bim.recognizeWall(&g, b)).solid_id;
        const profile = try g.link(old, 0);
        const axis = try g.link(try g.link(b, 5), 1);
        const direction = try g.link(old, 2);
        try o.begin();
        if (mode != .l_miter) _ = try g.create("IFCVECTOR", &.{ context.ref(direction), context.real(1) });
        _ = try o.commit(base);
        const before = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(before.bytes);
        if (mode == .l_butt) o.releaseReferenceIndex();
        const scans = o.referenceInfo().fallback_scans;
        try o.begin();
        // A holder added in this same transaction must also protect the direction.
        if (mode == .l_miter) _ = try g.create("IFCVECTOR", &.{ context.ref(direction), context.real(1) });
        _ = try bim.joinWalls(&g, .{ .wall_a_id = a, .wall_b_id = b, .mode = mode, .random_bytes = random[64..] });
        _ = try o.commit(base);
        if (mode != .l_butt) {
            try t.expect(o.reference_index != null);
            try t.expectEqual(scans, o.referenceInfo().fallback_scans);
        }
        try t.expect(!g.is(old, "IFCEXTRUDEDAREASOLID"));
        try t.expect(!g.is(profile, "IFCRECTANGLEPROFILEDEF"));
        try t.expect(!g.is(axis, "IFCAXIS2PLACEMENT3D"));
        try t.expect(g.is(direction, "IFCDIRECTION"));
        try t.expectEqual(2, (try g.related(0, "IFCSTYLEDITEM")).len);
        try t.expectEqual(2, (try g.related(0, "IFCEXTRUDEDAREASOLID")).len);
        const after = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(after.bytes);
        _ = try o.undo();
        try expectPull(base, &o, before.bytes);
        _ = try o.redo();
        try expectPull(base, &o, after.bytes);
    }
}

test "composed builders check the cumulative save length before publication" {
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    const columns: authoring.SweptSolidColumns = .{
        .profile_kinds = &.{.rectangle},
        .profile_parameters = &.{.{ 4, 0.2, 0, 0 }},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
        .kinds = &.{.extrusion},
        .directions = &.{.{ 0, 0, 1 }},
        .depths_or_angles = &.{3},
    };
    try o.begin();
    o.composeBuilders();
    var ids: [1]u64 = undefined;
    var metrics: authoring.BulkMetrics = .{};
    try authoring.addSweptSolids(&o, base, columns, &ids, &metrics, null);
    const first = try o.finishStagedBuilder(base);
    const limit: u32 = @intCast(store.owned.len + metrics.body_bytes + 2 * first.count + 2);
    o.pending.?.test_output_limit = limit;
    try o.checkStaged(base);
    try authoring.addSweptSolids(&o, base, columns, &ids, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    try t.expectError(error.OutputTooLarge, o.commit(base));
    try t.expect(o.pending == null);
    try t.expectEqual(0, o.live_count);
    try t.expectEqual(0, o.revision);
}

test "compound builder GUID checks follow creation, rewrite, deletion and abort in both modes" {
    const products = @import("products.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    const first: [16]u8 = @splat(1);
    const second: [16]u8 = @splat(2);
    for ([_]bool{ false, true }) |scan| {
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        if (scan) o.releaseReferenceIndex();
        try o.begin();
        o.composeBuilders();
        const id = try o.reserveIds(base, 1);
        var buf: [128]u8 = undefined;
        const wall = "#{d}=IFCWALL('{s}',$,$,$,$,$,$,$,$);";
        const row = try o.create(base, try std.fmt.bufPrint(&buf, wall, .{ id, products.guid(&first, 0) }));
        try t.expectError(error.DuplicateGlobalId, products.checkGuids(&o, base, &first, 1, 1));
        try o.replace(base, row, try std.fmt.bufPrint(&buf, wall, .{ id, products.guid(&second, 0) }));
        try products.checkGuids(&o, base, &first, 1, 1);
        try t.expectError(error.DuplicateGlobalId, products.checkGuids(&o, base, &second, 1, 1));
        try o.delete(base, row);
        try products.checkGuids(&o, base, &second, 1, 1);
        const next = try o.reserveIds(base, 1);
        _ = try o.create(base, try std.fmt.bufPrint(&buf, wall, .{ next, products.guid(&first, 0) }));
        try t.expectError(error.DuplicateGlobalId, products.checkGuids(&o, base, &first, 1, 1));
        try t.expectEqual(!scan, o.reference_index != null);
        o.abort();
        try o.begin();
        try products.checkGuids(&o, base, &first, 1, 1);
        o.abort();
    }
}

test "wall replacement keeps shared and private layer memberships and named styles" {
    const bim = @import("bim_wall.zig");
    const ctx = @import("authoring_context.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base = edit.Base{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Layers", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    var random: [64]u8 = undefined;
    for (&random, 0..) |*b, i| b.* = @intCast(i);
    var walls: [2]u64 = undefined;
    for (&walls, 0..) |*id, i| {
        try o.begin();
        id.* = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 3, .body_rgba = .{ 0.7, 0.3, 0.2, 1 }, .name = "Wall", .random_bytes = random[i * 32 ..][0..32] })).wall_id;
        _ = try o.commit(base);
    }
    try o.begin();
    const pds = try g.link(walls[0], 6);
    try g.set(walls[1], 6, ctx.ref(pds));
    const solid = (try bim.recognizeWall(&g, walls[0])).solid_id;
    const axis = (try g.refs((try g.refs(pds, 2))[0], 3))[0];
    const style = (try g.related(solid, "IFCSTYLEDITEM"))[0];
    try g.set(style, 2, ctx.str("Paint"));
    _ = try g.create("IFCSTYLEDITEM", &.{ ctx.ref(axis), ctx.list(&.{ctx.ref((try g.refs(style, 1))[0])}), ctx.str("Line") });
    const layer = try g.create("IFCPRESENTATIONLAYERASSIGNMENT", &.{ ctx.str("LayerA"), .omitted, ctx.list(&.{ ctx.ref(solid), ctx.ref(axis) }), .omitted });
    _ = try o.commit(base);
    for (walls, 0..) |wall, index| {
        try o.begin();
        _ = try bim.updateWall(&g, .{ .wall_id = wall, .height = 4 });
        _ = try o.commit(base);
        const assigned = try g.refs(layer, 2);
        try t.expectEqual(4, assigned.len);
        try t.expectEqual(index == 0, std.mem.indexOfScalar(u64, assigned, solid) != null);
        try t.expectEqual(index == 0, std.mem.indexOfScalar(u64, assigned, axis) != null);
        for (walls) |id| {
            for (try g.refs(try g.link(id, 6), 2)) |rep| {
                const item = (try g.refs(rep, 3))[0];
                try t.expect(std.mem.indexOfScalar(u64, assigned, item) != null);
                const styles = try g.related(item, "IFCSTYLEDITEM");
                try t.expectEqual(1, styles.len);
                try t.expect(g.eq(styles[0], 2, .string, if (g.is(item, "IFCPOLYLINE")) "Line" else "Paint"));
            }
        }
    }
}

test "roof clip replacements reclaim staged and committed wrappers but retain the styled sweep" {
    const bim = @import("bim_wall.zig");
    const shell = @import("bim_shell.zig");
    const context = @import("authoring_context.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base = edit.Base{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: context.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Roof", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    var random: [64]u8 = undefined;
    for (&random, 0..) |*b, i| b.* = @intCast(i);
    try o.begin();
    const wall = (try bim.createStraightWall(&g, .{ .storey_id = boot.storey, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .base_z = 0, .thickness = 0.3, .height = 4, .body_rgba = .{ 0.7, 0.3, 0.2, 1 }, .name = "Wall", .random_bytes = random[0..32] })).wall_id;
    _ = try o.commit(base);
    try o.begin();
    const roof = (try shell.createRoof(&g, .{ .storey_id = boot.storey, .outline = &.{ .{ -1, -1 }, .{ 6, -1 }, .{ 6, 1 }, .{ -1, 1 } }, .eave_z = 3, .thickness = 0.2, .name = "Roof", .random_bytes = random[32..] })).id;
    _ = try o.commit(base);
    const sweep = (try bim.recognizeWall(&g, wall)).solid_id;
    const original = o.live_count;
    const clip = bim.WallRoofClipInput{ .wall_id = wall, .roof_id = roof };
    try o.begin();
    _ = try bim.clipWallToRoof(&g, clip);
    _ = try o.commit(base);
    const clipped = o.live_count;
    try o.begin();
    _ = try bim.clipWallToRoof(&g, clip);
    _ = try bim.clipWallToRoof(&g, clip);
    _ = try o.commit(base);
    try t.expectEqual(clipped, o.live_count);
    try t.expectEqual(1, (try g.related(0, "IFCBOOLEANCLIPPINGRESULT")).len);
    const before = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(before.bytes);
    try o.begin();
    _ = try bim.unclipWall(&g, wall);
    _ = try o.commit(base);
    try t.expectEqual(original, o.live_count);
    try t.expectEqual(sweep, (try bim.recognizeWall(&g, wall)).solid_id);
    try t.expectEqual(1, (try g.related(0, "IFCSTYLEDITEM")).len);
    _ = try o.undo();
    try expectPull(base, &o, before.bytes);
    _ = try o.redo();
    try t.expectEqual(original, o.live_count);
}

test "compound builders ignore a rewritten intern dependency and abort staged GUID duplicates" {
    const c = @import("construct.zig");
    const products = @import("products.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc2x3);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc2x3 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Compound", .spatial = spatial, .owner = owner }, &seededBytes());
    _ = try o.commit(base);
    var ids: [1]u64 = undefined;
    var metrics: c.Metrics = .{};
    const input: authoring.SweptSolidColumns = .{ .profile_kinds = &.{.rectangle}, .profile_parameters = &.{.{ 4, 0.2, 0, 0 }}, .placements = .{ .positions = &.{.{ 0, 0, 0 }} }, .kinds = &.{.extrusion}, .directions = &.{.{ 0, 0, 1 }}, .depths_or_angles = &.{3} };
    try o.begin();
    try authoring.addSweptSolids(&o, base, input, &ids, &metrics, null);
    _ = try o.commit(base);
    const old = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(old.bytes);
    const cache_count = o.authoring_interns.count();
    const point = o.authoring_interns.get(c.Key.reals(.point2, &.{ 0, 0 })).?;
    try o.begin();
    o.composeBuilders();
    try o.setAttribute(base, point.id, 0, .{ .list = &.{ .{ .real64 = 9 }, .{ .real64 = 11 } } });
    try authoring.addSweptSolids(&o, base, input, &ids, &metrics, null);
    try o.stageConstructedBatch(base);
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: @import("authoring_context.zig").Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    const profile = try g.link(ids[0], 0);
    const origin = try g.link(try g.link(profile, 2), 0);
    try t.expect(origin != point.id);
    try t.expectEqual([3]f64{ 0, 0, 0 }, try g.vector(origin, "IFCCARTESIANPOINT"));
    var bytes: [32]u8 = undefined;
    for (&bytes, 0..) |*v, i| v.* = @intCast(i);
    const columns: products.Columns = .{ .kinds = &.{.wall}, .placements = .{ .positions = &.{.{ 0, 0, 0 }} }, .containers = &.{boot.storey}, .body_context = boot.body_context, .owner_history = boot.owner_history, .items = &ids, .item_offsets = &.{ 0, 1 }, .random_bytes = &bytes };
    var walls: [1]u64 = undefined;
    try products.addProducts(&o, base, columns, &walls, &metrics, null);
    try o.stageConstructedBatch(base);
    try t.expectError(error.DuplicateGlobalId, products.addProducts(&o, base, columns, &walls, &metrics, null));
    try t.expect(o.pending == null);
    try t.expectEqual(@as(u64, 2), o.revision);
    try t.expectEqual(@as(usize, 2), o.cursor);
    try t.expectEqual(cache_count, o.authoring_interns.count());
    try t.expectEqual(point, o.authoring_interns.get(c.Key.reals(.point2, &.{ 0, 0 })).?);
    try expectPull(base, &o, old.bytes);
}

test "moving a storey forks the bootstrap axis and carries only its own children" {
    const site = @import("bim_site.zig");
    const ctx = @import("authoring_context.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Shell", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    const at = try g.link(boot.storey, 5);
    const axis = try g.link(at, 1);
    try o.begin();
    _ = try site.updateStorey(&g, .{ .storey_id = boot.storey, .elevation = 3000 });
    _ = try o.commit(base);
    try t.expectEqual(at, try g.link(boot.storey, 5));
    try t.expect(axis != try g.link(at, 1));
    try t.expectEqual(axis, try g.link(try g.link(boot.building, 5), 1));
    try t.expectEqual(@as(f64, 0), (try g.axis(axis)).origin[2]);
    try t.expectEqual(@as(f64, 3000), try ctx.number(try g.attr(boot.storey, 9)));
    _ = try o.undo();
    try t.expectEqual(axis, try g.link(at, 1));
    try t.expectEqual(@as(f64, 0), try ctx.number(try g.attr(boot.storey, 9)));
}

test "bulk GUID lookup follows overrides, history and empty typed holder queries" {
    const products = @import("products.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Index", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    var metrics: authoring.BulkMetrics = .{};
    var ids: [1]u64 = undefined;
    var entropy: [32]u8 = undefined;
    for (&entropy, 0..) |*byte, i| byte.* = @intCast(i);
    const key = products.guid(&entropy, 0);
    const input: []const authoring.Storey = &.{.{ .name = "Upper", .elevation = 3.5 }};
    try o.begin();
    try authoring.addStoreys(&o, base, boot.building, input, 0, &entropy, &ids, &metrics);
    _ = try o.commit(base);
    const index = &o.reference_index.?;
    try t.expect(try index.hasBulkGuid(&o, base, key));
    const scanned = index.info.scanned_bodies;
    const types = edit.reference.holderTypes(base, &.{ "IFCRELDEFINESBYPROPERTIES", "IFCRELDEFINESBYTYPE" });
    const holders = try index.holdersOfTypes(&o, base, ids[0], types, t.allocator);
    defer t.allocator.free(holders);
    try t.expectEqual(0, holders.len);
    try t.expectEqual(scanned, index.info.scanned_bodies);

    _ = try o.undo();
    try t.expect(!try index.hasBulkGuid(&o, base, key));
    _ = try o.redo();
    try t.expect(try index.hasBulkGuid(&o, base, key));
    try o.begin();
    try o.setAttribute(base, ids[0], 0, .{ .string = "0AAAAAAAAAAAAAAAAAAAAA" });
    _ = try o.commit(base);
    try t.expect(!try index.hasBulkGuid(&o, base, key));
    entropy[31] += 1;
    try o.begin();
    try authoring.addStoreys(&o, base, boot.building, input, 0, &entropy, &ids, &metrics);
    _ = try o.commit(base);
    try t.expect(try index.hasBulkGuid(&o, base, key));
    _ = try o.undo();
    try t.expect(!try index.hasBulkGuid(&o, base, key));
    _ = try o.undo();
    try t.expect(try index.hasBulkGuid(&o, base, key));
}

test "body type intersection uses entity subtypes and schema-specific alternatives (#265)" {
    const c = @import("construct.zig");
    const Model = @import("pin_test.zig").Model;
    const document = @import("../testing/step_fixture.zig").document;
    var check: c.ItemCheck = .{};
    defer check.deinit(t.allocator);
    // Only the item type IDs participate in classification. Exercise overlaps
    // that cannot be expressed using a single preferred type per entity.
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |schema| {
        const shared = [_][]const u8{
            "#1=IFCEXTRUDEDAREASOLID();",
            "#2=IFCSURFACECURVESWEPTAREASOLID();",
            "#3=IFCSWEPTDISKSOLID();",
            "#4=IFCFACETEDBREPWITHVOIDS();",
            "#5=IFCSHELLBASEDSURFACEMODEL();",
            "#6=IFCBOOLEANCLIPPINGRESULT();",
            "#7=IFCBOOLEANRESULT();",
            "#8=IFCCSGSOLID();",
            "#9=IFCBLOCK();",
            "#10=IFCSECTIONEDSPINE();",
        };
        const modern = [_][]const u8{
            "#11=IFCADVANCEDBREP();",
            "#12=IFCPOLYGONALFACESET();",
            "#13=IFCEXTRUDEDAREASOLIDTAPERED();",
            "#14=IFCCSGSOLID();",
        };
        const rows = if (comptime std.mem.eql(u8, schema, "IFC2X3")) shared else if (comptime std.mem.eql(u8, schema, "IFC4"))
            shared ++ modern
        else
            shared ++ modern ++ [_][]const u8{"#15=IFCSECTIONEDSOLIDHORIZONTAL();"};
        const bytes = document(schema, &rows);
        const model = try Model.open(t.allocator, bytes, 1);
        defer model.deinit();
        const o = &model.overlay;
        const base = model.base();
        try t.expectEqual(.AdvancedSweptSolid, try check.shapeKind(o, base, &.{ 2, 3 }));
        try t.expectEqual(.SolidModel, try check.shapeKind(o, base, &.{ 1, 8 }));
        try t.expectEqual(.CSG, try check.shapeKind(o, base, &.{ 6, 7 }));
        try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 1, 7 }));
        try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 3, 10 }));
        if (base.schema == .ifc2x3) {
            try t.expectEqual(.SweptSolid, try check.shapeKind(o, base, &.{ 1, 2 }));
            try t.expectEqual(.SolidModel, try check.shapeKind(o, base, &.{ 1, 2, 3 }));
            try t.expectEqual(.SurfaceModel, try check.shapeKind(o, base, &.{ 4, 5 }));
            try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 1, 4, 5 }));
            try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 6, 8 }));
            try t.expectError(error.InvalidRepresentationItem, check.shapeKind(o, base, &.{9}));
        } else {
            try t.expectEqual(.AdvancedSweptSolid, try check.shapeKind(o, base, &.{ 1, 2, 3, 13 }));
            try t.expectEqual(.AdvancedBrep, try check.shapeKind(o, base, &.{ 4, 11 }));
            try t.expectEqual(.SurfaceModel, try check.shapeKind(o, base, &.{ 5, 12 }));
            try t.expectEqual(.SurfaceOrSolidModel, try check.shapeKind(o, base, &.{ 4, 5 }));
            try t.expectEqual(.SurfaceOrSolidModel, try check.shapeKind(o, base, &.{ 1, 2, 3, 4, 5, 8, 11, 12, 13 }));
            try t.expectEqual(.CSG, try check.shapeKind(o, base, &.{ 8, 14 }));
            try t.expectEqual(.Clipping, try check.shapeKind(o, base, &.{ 6, 8 }));
            try t.expectEqual(.CSG, try check.shapeKind(o, base, &.{ 6, 8, 9 }));
            try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 8, 9, 1 }));
            try t.expectError(error.MixedRepresentationTypes, check.shapeKind(o, base, &.{ 1, 8, 9 }));
            if (base.schema == .ifc4x3_add2)
                try t.expectEqual(.AdvancedSweptSolid, try check.shapeKind(o, base, &.{ 1, 15 }));
        }
    }
}

test "bulk products resolve named classes and reject invalid attributes across schemas" {
    const Value = edit.values.Value;
    for ([_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 }) |schema| {
        var store = try authoring.emptyStore(t.allocator, schema);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = schema };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Named", .spatial = spatial, .owner = owner }, &seededBytes());
        _ = try o.commit(base);
        var metrics: authoring.BulkMetrics = .{};
        var solids: [1]u64 = undefined;
        try o.begin();
        try authoring.addSweptSolids(&o, base, .{
            .profile_kinds = &.{.rectangle},
            .profile_parameters = &.{.{ 4, 0.2, 0, 0 }},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .kinds = &.{.extrusion},
            .directions = &.{.{ 0, 0, 1 }},
            .depths_or_angles = &.{3},
        }, &solids, &metrics, null);
        _ = try o.commit(base);
        var row = [_]Value{ .{ .string = if (schema == .ifc2x3) "IfcWallStandardCase" else "IfcPipeSegment" }, .{ .string = "A'1" }, .{ .string = "Type" }, .omitted, .omitted, .omitted, .omitted, .omitted };
        const rows: Value = .{ .list = &.{.{ .list = &row }} };
        var ids: [1]u64 = undefined;
        var placements: [1]u64 = undefined;
        var columns: authoring.ProductColumns = .{
            .kinds = &.{.wall},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .containers = &.{boot.storey},
            .body_context = boot.body_context,
            .owner_history = boot.owner_history,
            .items = &solids,
            .item_offsets = &.{ 0, 1 },
            .stable_ids = true,
            .random_bytes = &@as([16]u8, @splat(77)),
            .placement_ids = &placements,
        };
        for ([_]Value{ .{ .enumeration = "INVALID" }, .{ .real64 = 0 } }) |invalid| {
            row[3] = invalid;
            const encoded = try edit.values.encode(t.allocator, rows);
            defer t.allocator.free(encoded);
            columns.attributes = encoded;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, columns, &ids, &metrics, null));
            try t.expect(o.pending == null);
        }
        if (schema == .ifc4x3_add2) {
            const original = row[0];
            row[0] = .{ .string = "IfcProjectionElement" };
            row[3] = .omitted;
            const unsupported = try edit.values.encode(t.allocator, rows);
            defer t.allocator.free(unsupported);
            columns.attributes = unsupported;
            try o.begin();
            try t.expectError(error.UnsupportedAuthoringType, authoring.addProducts(&o, base, columns, &ids, &metrics, null));
            row[0] = original;
        }
        row[2] = .omitted;
        row[3] = .{ .enumeration = "userdefined" };
        const missing_type = try edit.values.encode(t.allocator, rows);
        defer t.allocator.free(missing_type);
        columns.attributes = missing_type;
        try o.begin();
        try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, columns, &ids, &metrics, null));
        row[2] = .{ .string = "Type" };
        row[3] = if (schema == .ifc2x3) .omitted else .{ .enumeration = "rigidsegment" };
        const encoded = try edit.values.encode(t.allocator, rows);
        defer t.allocator.free(encoded);
        columns.attributes = encoded;
        try o.begin();
        try authoring.addProducts(&o, base, columns, &ids, &metrics, null);
        _ = try o.commit(base);
        const saved = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(saved.bytes);
        var file = try parser.parseBytes(t.allocator, saved.bytes, "named.ifc");
        defer file.deinit();
        const product = file.byId(ids[0]).?;
        try t.expect(std.ascii.eqlIgnoreCase(row[0].string, product.type_name));
        try t.expectEqual(placements[0], product.refIdAt(5).?);
        try t.expectEqualStrings("Type", product.stringAt(4).?);
        var report = try validator.validate(t.allocator, &file, try validator.bind(store.schema()), .{});
        defer report.deinit();
        try t.expect(report.verdict != .invalid);
    }
}

test "extra representations require a unique unowned shape and projection parts need a host relation" {
    const Value = edit.values.Value;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Shape ownership", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    var metrics: authoring.BulkMetrics = .{};
    var solids: [1]u64 = undefined;
    try o.begin();
    try authoring.addSweptSolids(&o, base, .{
        .profile_kinds = &.{.rectangle},
        .profile_parameters = &.{.{ 1, 1, 0, 0 }},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
        .kinds = &.{.extrusion},
        .directions = &.{.{ 0, 0, 1 }},
        .depths_or_angles = &.{1},
    }, &solids, &metrics, null);
    _ = try o.commit(base);
    try o.begin();
    const shape = try o.createTyped(base, "IFCSHAPEREPRESENTATION", &.{ .{ .ref = boot.body_context }, .{ .string = "Body" }, .{ .string = "SweptSolid" }, .{ .list = &.{.{ .ref = solids[0] }} } });
    _ = try o.commit(base);
    const refs: Value = .{ .list = &.{.{ .ref = shape }} };
    const row: Value = .{ .list = &.{ .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, refs } };
    const entropy = seededBytes();
    var ids: [2]u64 = undefined;
    var columns: authoring.ProductColumns = .{
        .kinds = &.{ .wall, .wall },
        .placements = .{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } } },
        .containers = &.{ boot.storey, boot.storey },
        .body_context = boot.body_context,
        .items = &.{ solids[0], solids[0] },
        .item_offsets = &.{ 0, 1, 2 },
        .stable_ids = true,
        .random_bytes = entropy[1..33],
    };
    // A native entropy source sees two product blocks plus one shared
    // containment block. A failed source must leave no partial creations.
    const named: Value = .{ .list = &.{ .{ .string = "IfcBeam" }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted } };
    const pair = try edit.values.encode(t.allocator, .{ .list = &.{ named, named } });
    defer t.allocator.free(pair);
    var generated = columns;
    generated.attributes = pair;
    generated.stable_ids = false;
    generated.random_bytes = &.{};
    generated.fill_random = struct {
        fn fill(bytes: []u8) error{MissingEntropy}!void {
            std.debug.assert(bytes.len == 48);
            return error.MissingEntropy;
        }
    }.fill;
    try o.begin();
    try t.expectError(error.MissingEntropy, authoring.addProducts(&o, base, generated, &ids, &metrics, null));
    try t.expectEqual(@as(u64, 48), o.last_builder_failure.?.required_bytes);
    try t.expect(o.pending == null);
    const duplicate = try edit.values.encode(t.allocator, .{ .list = &.{ row, row } });
    defer t.allocator.free(duplicate);
    columns.attributes = duplicate;
    try o.begin();
    try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, columns, &ids, &metrics, null));
    const projection = try edit.values.encode(t.allocator, .{ .list = &.{ row, .{ .list = &.{ .{ .string = "IfcProjectionElement" }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted } } } });
    defer t.allocator.free(projection);
    columns.attributes = projection;
    try o.begin();
    try t.expectError(error.UnsupportedAuthoringType, authoring.addProducts(&o, base, columns, &ids, &metrics, null));
    const single = try edit.values.encode(t.allocator, .{ .list = &.{row} });
    defer t.allocator.free(single);
    columns.attributes = single;
    columns.kinds = columns.kinds[0..1];
    columns.containers = columns.containers[0..1];
    columns.placements.positions = columns.placements.positions[0..1];
    columns.items = columns.items[0..1];
    columns.item_offsets = columns.item_offsets[0..2];
    columns.random_bytes = entropy[1..17];
    try o.begin();
    o.composeBuilders();
    _ = try o.createTyped(base, "IFCPRODUCTDEFINITIONSHAPE", &.{ .omitted, .omitted, refs });
    try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, columns, ids[0..1], &metrics, null));
    try t.expect(o.pending == null);
    try o.begin();
    try authoring.addProducts(&o, base, columns, ids[0..1], &metrics, null);
    _ = try o.commit(base);
    columns.random_bytes = entropy[17..33];
    try o.begin();
    try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, columns, ids[1..2], &metrics, null));

    const opening = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &.{ .{ .string = "IfcOpeningElement" }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted } }} });
    defer t.allocator.free(opening);
    columns.attributes = opening;
    columns.containers = ids[0..1];
    try o.begin();
    try authoring.addProducts(&o, base, columns, ids[1..2], &metrics, null);
    _ = try o.commit(base);
    columns.containers = ids[1..2];
    columns.random_bytes = entropy[33..49];
    try o.begin();
    try t.expectError(error.InvalidContainer, authoring.addProducts(&o, base, columns, ids[0..1], &metrics, null));
}

test "ReplaceProductGeometry scratch scales linearly under shared spatial containment" {
    const byog = @import("byog.zig");
    const ctx = @import("authoring_context.zig");
    const CountingAllocator = struct {
        backing: std.mem.Allocator,
        allocated: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }
        fn allocFn(p: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.allocated += n;
            return self.backing.rawAlloc(n, alignment, ra);
        }
        fn resizeFn(p: *anyopaque, buf: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(p));
            if (n > buf.len) self.allocated += n - buf.len;
            return self.backing.rawResize(buf, alignment, n, ra);
        }
        fn remapFn(p: *anyopaque, buf: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(p));
            if (n > buf.len) self.allocated += n - buf.len;
            return self.backing.rawRemap(buf, alignment, n, ra);
        }
        fn freeFn(p: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(p));
            self.backing.rawFree(buf, alignment, ra);
        }
    };

    const measure = struct {
        fn run(count: usize) !usize {
            var store = try authoring.emptyStore(t.allocator, .ifc4);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Containment", .spatial = spatial, .owner = owner }, &seededBytes());
            _ = try o.commit(base);

            const tetra_pos = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
            const tetra_idx = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };
            const pos_all = try t.allocator.alloc(f64, count * tetra_pos.len);
            defer t.allocator.free(pos_all);
            const idx_all = try t.allocator.alloc(u32, count * tetra_idx.len);
            defer t.allocator.free(idx_all);
            const mesh_offsets = try t.allocator.alloc(u32, count * 2);
            defer t.allocator.free(mesh_offsets);
            const closed_all = try t.allocator.alloc(u8, count);
            defer t.allocator.free(closed_all);
            const kinds = try t.allocator.alloc(authoring.ProductKind, count);
            defer t.allocator.free(kinds);
            const placements = try t.allocator.alloc([3]f64, count);
            defer t.allocator.free(placements);
            const containers = try t.allocator.alloc(u64, count);
            defer t.allocator.free(containers);
            const item_offsets = try t.allocator.alloc(u64, count + 1);
            defer t.allocator.free(item_offsets);
            const mesh_ids = try t.allocator.alloc(u64, count);
            defer t.allocator.free(mesh_ids);
            const prod_ids = try t.allocator.alloc(u64, count);
            defer t.allocator.free(prod_ids);
            const rand = try t.allocator.alloc(u8, (count + 2) * 16);
            defer t.allocator.free(rand);
            for (0..count) |i| {
                @memcpy(pos_all[i * tetra_pos.len ..][0..tetra_pos.len], &tetra_pos);
                @memcpy(idx_all[i * tetra_idx.len ..][0..tetra_idx.len], &tetra_idx);
                mesh_offsets[i * 2] = @intCast(i * 4);
                mesh_offsets[i * 2 + 1] = @intCast(i * 4);
                closed_all[i] = 1;
                kinds[i] = .column;
                placements[i] = .{ @floatFromInt(i), 0, 0 };
                containers[i] = boot.storey;
                item_offsets[i] = i;
            }
            item_offsets[count] = count;
            for (0..count + 2) |k| {
                @memset(rand[k * 16 ..][0..16], 0);
                std.mem.writeInt(u64, rand[k * 16 + 8 ..][0..8], 500_000 + k, .big);
            }

            try o.begin();
            var mesh_metrics: @import("meshes.zig").Metrics = .{};
            try @import("meshes.zig").stage(&o, base, .{
                .positions = .{ .f64 = pos_all },
                .indices = idx_all,
                .offsets = mesh_offsets,
                .closed = closed_all,
            }, mesh_ids, &mesh_metrics, null);
            _ = try o.commit(base);
            try o.begin();
            var prod_metrics: authoring.BulkMetrics = .{};
            try authoring.addProducts(&o, base, .{
                .kinds = kinds,
                .placements = .{ .positions = placements },
                .containers = containers,
                .body_context = boot.body_context,
                .owner_history = boot.owner_history,
                .items = mesh_ids,
                .item_offsets = item_offsets,
                .random_bytes = rand,
            }, prod_ids, &prod_metrics, null);
            _ = try o.commit(base);

            const repl_pos = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2 };
            const asset: byog.Asset = .{
                .mesh = .{
                    .positions = .{ .f64 = &repl_pos },
                    .indices = &tetra_idx,
                    .offsets = &.{ 0, 0 },
                    .closed = &.{1},
                },
                .materials = &.{-1},
                .rgba = &.{},
                .flags = &.{},
                .names = &.{},
                .name_offsets = &.{0},
                .parts = &.{0},
                .groups = &.{ 0, 1 },
                .nodes = &.{},
                .frames = .{ .positions = &.{} },
                .scales = &.{},
                .mirrored = &.{},
            };

            // Warm up reference index once, then measure total scratch allocated across all `count` calls.
            var counter: CountingAllocator = .{ .backing = t.allocator };
            for (prod_ids, 0..) |pid, i| {
                var scratch = std.heap.ArenaAllocator.init(if (i == 0) t.allocator else counter.allocator());
                defer scratch.deinit();
                try o.begin();
                o.composeBuilders();
                var out_id: [1]u64 = undefined;
                var out_map: [1]u64 = undefined;
                const payload = ctx.list(&.{ ctx.ref(pid), .omitted, .omitted });
                try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, asset, payload, 8, &out_id, &out_map);
                _ = try o.commit(base);
            }
            return counter.allocated;
        }
    }.run;

    const small_bytes = try measure(128);
    const large_bytes = try measure(2048);
    // 16x products must scale linearly (~16x scratch), never quadratically (~172x).
    const per_small = small_bytes / 127;
    const per_large = large_bytes / 2047;
    try t.expect(per_large <= per_small * 2);
}

test "Graph.hasRef and Graph.parent reject malformed trailing list members" {
    const ctx = @import("authoring_context.zig");
    const records = @import("../parser/record_store.zig");
    const schema_ifc4: Schema = .ifc4;
    const fixture = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#13=IFCBUILDINGSTOREY('0000000000000000000013',$,'S',$,$,$,$,$,.ELEMENT.,0.);",
        "#14=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000014',$,$,$,(#10,$),#13);",
    });
    const lookup: records.TypeLookup = .{
        .context = &schema_ifc4,
        .entityIndex = struct {
            fn f(c: *const anyopaque, name: []const u8) ?u16 {
                return @as(*const Schema, @ptrCast(@alignCast(c))).entityIndex(name);
            }
        }.f,
        .entityName = struct {
            fn f(c: *const anyopaque, id: u16) []const u8 {
                return @as(*const Schema, @ptrCast(@alignCast(c))).entityName(id);
            }
        }.f,
        .entityCount = schema_ifc4.entityCount(),
    };
    var store = try records.RecordStore.initEditable(t.allocator, try t.allocator.dupe(u8, fixture), lookup, null);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
    defer o.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = scratch.allocator() };
    try t.expectError(error.MalformedToken, g.hasRef(14, 4, 10));
    try t.expectError(error.MalformedToken, g.parent(10, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5));
}

test "composed builder batches in one transaction share points and directions identically to model batches (#311)" {
    const c = @import("construct.zig");
    const products = @import("products.zig");
    const mapped = @import("mapped_items.zig");
    const run = struct {
        fn exec(in_transaction: bool) !struct { bytes: []u8, direction_count: usize, point_count: usize } {
            var store = try authoring.emptyStore(t.allocator, .ifc4x3_add2);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4x3_add2 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, &seededBytes());
            _ = try o.commit(base);

            const n = 3;
            const swept_mod = @import("swept_solids.zig");
            const profile_kinds = [n]swept_mod.ProfileKind{ .circle, .circle, .circle };
            const profile_params = [n][4]f64{ .{ 1.0, 0, 0, 0 }, .{ 1.0, 0, 0, 0 }, .{ 1.0, 0, 0, 0 } };
            const positions = [n][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
            const axes = [n][3]f64{ .{ 0, 1, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 } };
            const ref_dirs = [n][3]f64{ .{ 1, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 0, 0 } };
            const sweep_kinds = [n]swept_mod.SweepKind{ .extrusion, .extrusion, .extrusion };
            const directions = [n][3]f64{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 1 } };
            const depths = [n]f64{ 1.0, 1.0, 1.0 };
            const swept_in: authoring.SweptSolidColumns = .{
                .profile_kinds = &profile_kinds,
                .profile_parameters = &profile_params,
                .placements = .{ .positions = &positions, .axes = &axes, .ref_directions = &ref_dirs },
                .kinds = &sweep_kinds,
                .directions = &directions,
                .depths_or_angles = &depths,
            };
            var metrics: c.Metrics = .{};
            var solid_ids: [n]u64 = undefined;
            var mapped_ids: [n]u64 = undefined;
            var product_ids: [n]u64 = undefined;
            var product_rand: [(n + 1) * 16]u8 = undefined;

            if (in_transaction) {
                try o.begin();
                o.composeBuilders();
            }
            for (0..5) |call_idx| {
                if (!in_transaction) try o.begin();
                try authoring.addSweptSolids(&o, base, swept_in, &solid_ids, &metrics, null);
                if (in_transaction) _ = try o.finishStagedBuilder(base) else _ = try o.commit(base);

                if (!in_transaction) try o.begin();
                _ = try mapped.addMappedItems(&o, base, .{
                    .body_context = boot.body_context,
                    .items = solid_ids[0..1],
                    .transforms = .{ .positions = &positions, .axes = &axes, .ref_directions = &ref_dirs },
                }, &mapped_ids, &metrics, null);
                if (in_transaction) _ = try o.finishStagedBuilder(base) else _ = try o.commit(base);

                for (&product_rand, 0..) |*byte, bi| byte.* = @truncate(call_idx * 97 + bi + 1);
                if (!in_transaction) try o.begin();
                try products.addProducts(&o, base, .{
                    .kinds = &.{ .wall, .wall, .wall },
                    .placements = .{ .positions = &positions, .axes = &axes, .ref_directions = &ref_dirs },
                    .containers = &.{ boot.storey, boot.storey, boot.storey },
                    .body_context = boot.body_context,
                    .items = &mapped_ids,
                    .item_offsets = &.{ 0, 1, 2, 3 },
                    .random_bytes = &product_rand,
                }, &product_ids, &metrics, null);
                if (in_transaction) _ = try o.finishStagedBuilder(base) else _ = try o.commit(base);
            }
            if (in_transaction) _ = try o.commit(base);

            const saved = try writer.buffered(t.allocator, base, &o);
            const dir_type = base.schema.entityIndex("IFCDIRECTION").?;
            const pt_type = base.schema.entityIndex("IFCCARTESIANPOINT").?;
            var dir_count: usize = 0;
            var pt_count: usize = 0;
            for (0..o.slotHighWater()) |slot| {
                const st = o.state(base, @intCast(slot));
                if (st == .record) {
                    if (st.record.type_id == dir_type) dir_count += 1;
                    if (st.record.type_id == pt_type) pt_count += 1;
                }
            }
            return .{ .bytes = saved.bytes, .direction_count = dir_count, .point_count = pt_count };
        }
    }.exec;

    const on_model = try run(false);
    defer t.allocator.free(on_model.bytes);
    const in_tx = try run(true);
    defer t.allocator.free(in_tx.bytes);

    try t.expectEqual(on_model.direction_count, in_tx.direction_count);
    try t.expectEqual(on_model.point_count, in_tx.point_count);
    try t.expectEqualStrings(on_model.bytes, in_tx.bytes);

    // Verify rollback of a composed transaction does not leak staged interns,
    // and undo of a committed composed transaction evicts its promoted interns.
    var store = try authoring.emptyStore(t.allocator, .ifc4x3_add2);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4x3_add2 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "P", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);
    const swept_one: authoring.SweptSolidColumns = .{
        .profile_kinds = &.{.circle},
        .profile_parameters = &.{.{ 1.0, 0, 0, 0 }},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }}, .axes = &.{.{ 0, 1, 0 }}, .ref_directions = &.{.{ 1, 0, 0 }} },
        .kinds = &.{.extrusion},
        .directions = &.{.{ 0, 0, 1 }},
        .depths_or_angles = &.{1.0},
    };
    var one_id: [1]u64 = undefined;
    var metrics: c.Metrics = .{};
    try o.begin();
    o.composeBuilders();
    try authoring.addSweptSolids(&o, base, swept_one, &one_id, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    try t.expect(o.pending.?.staged_interns.count() > 0);
    o.abort();
    try t.expectEqual(@as(usize, 0), o.authoring_interns.count());
    try t.expectEqual(@as(usize, 0), o.authoring_intern_rows.count());

    try o.begin();
    o.composeBuilders();
    try authoring.addSweptSolids(&o, base, swept_one, &one_id, &metrics, null);
    _ = try o.finishStagedBuilder(base);
    _ = try o.commit(base);
    try t.expect(o.authoring_interns.count() > 0);
    try t.expectEqual(o.authoring_interns.count(), o.authoring_intern_rows.count());
    _ = try o.undo();
    try t.expectEqual(@as(usize, 0), o.authoring_interns.count());
    try t.expectEqual(@as(usize, 0), o.authoring_intern_rows.count());
}

test "detectRoomBoundary matches between created and reopened model with extra products and holes (#230)" {
    const ctx = @import("authoring_context.zig");
    const wall = @import("bim_wall.zig");
    const room = @import("bim_room.zig");
    const records = @import("../parser/record_store.zig");

    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Rooms", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);

    const wall_specs = [_][2][2]f64{
        .{ .{ 0, 0 }, .{ 4, 0 } },
        .{ .{ 4, 0 }, .{ 4, 5 } },
        .{ .{ 4, 5 }, .{ 0, 5 } },
        .{ .{ 0, 5 }, .{ 0, 0 } },
    };
    var wall_ids: [4]u64 = undefined;
    for (wall_specs, 0..) |seg, idx| {
        var rand: [32]u8 = undefined;
        for (&rand, 0..) |*b, j| b.* = @truncate((idx + 1) * 31 + j);
        try o.begin();
        wall_ids[idx] = (try wall.createStraightWall(&g, .{
            .storey_id = boot.storey,
            .start = seg[0],
            .end = seg[1],
            .base_z = 0,
            .thickness = 0.2,
            .height = 2.8,
            .name = "W",
            .random_bytes = &rand,
        })).wall_id;
        _ = try o.commit(base);
    }

    // Add unrelated openings and IfcRelVoidsElement records.
    try o.begin();
    for (0..64) |k| {
        var guid_buf: [22]u8 = undefined;
        _ = try std.fmt.bufPrint(&guid_buf, "{d:0>22}", .{k + 1});
        const opening = try o.createTyped(base, "IFCOPENINGELEMENT", &.{ .{ .string = &guid_buf }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted });
        var rel_guid: [22]u8 = undefined;
        _ = try std.fmt.bufPrint(&rel_guid, "1{d:0>21}", .{k + 1});
        _ = try o.createTyped(base, "IFCRELVOIDSELEMENT", &.{ .{ .string = &rel_guid }, .omitted, .omitted, .omitted, .{ .ref = wall_ids[0] }, .{ .ref = opening } });
    }
    _ = try o.commit(base);

    const created_room = try room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } });
    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);

    const schema_ifc4: Schema = .ifc4;
    const lookup: records.TypeLookup = .{
        .context = &schema_ifc4,
        .entityIndex = struct {
            fn f(c_: *const anyopaque, name: []const u8) ?u16 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityIndex(name);
            }
        }.f,
        .entityName = struct {
            fn f(c_: *const anyopaque, id: u16) []const u8 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityName(id);
            }
        }.f,
        .entityCount = schema_ifc4.entityCount(),
    };
    var reopened = try records.RecordStore.initEditable(t.allocator, try t.allocator.dupe(u8, saved.bytes), lookup, null);
    defer reopened.deinit();
    var o2 = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
    defer o2.deinit();
    const g2: ctx.Graph = .{ .o = &o2, .base = .{ .store = &reopened, .schema = .ifc4 }, .a = arena.allocator() };
    const reopened_room = try room.detectRoomBoundary(&g2, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } });

    try t.expectApproxEqAbs(created_room.area, reopened_room.area, 1e-9);
    try t.expectEqualSlices(u64, created_room.wall_ids, reopened_room.wall_ids);
    try t.expectApproxEqAbs(created_room.recommended_height, reopened_room.recommended_height, 1e-9);
}

test "detectRoomBoundary enforces AmbiguousParent and indexes IfcShapeAspect targets (#230)" {
    const ctx = @import("authoring_context.zig");
    const wall = @import("bim_wall.zig");
    const site = @import("bim_site.zig");
    const room = @import("bim_room.zig");
    const V = edit.values.Value;

    // 1. Wall contained in two storeys -> AmbiguousParent; unrelated IfcShapeAspect -> allowed;
    //    IfcShapeAspect on a room wall -> UnsupportedBody.
    {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "RoomChecks", .spatial = spatial }, &seededBytes());
        _ = try o.commit(base);

        const wall_specs = [_][2][2]f64{
            .{ .{ 0, 0 }, .{ 4, 0 } },
            .{ .{ 4, 0 }, .{ 4, 5 } },
            .{ .{ 4, 5 }, .{ 0, 5 } },
            .{ .{ 0, 5 }, .{ 0, 0 } },
        };
        var wall_ids: [4]u64 = undefined;
        for (wall_specs, 0..) |seg, idx| {
            var rand: [32]u8 = undefined;
            for (&rand, 0..) |*b, j| b.* = @truncate((idx + 1) * 41 + j);
            try o.begin();
            wall_ids[idx] = (try wall.createStraightWall(&g, .{
                .storey_id = boot.storey,
                .start = seg[0],
                .end = seg[1],
                .base_z = 0,
                .thickness = 0.2,
                .height = 2.8,
                .name = "W",
                .random_bytes = &rand,
            })).wall_id;
            _ = try o.commit(base);
        }

        // Unrelated product with an IfcShapeAspect: room detection must still succeed.
        try o.begin();
        const other_shape = try o.createTyped(base, "IFCSHAPEREPRESENTATION", &.{ .{ .ref = boot.body_context }, .{ .string = "Body" }, .{ .string = "Brep" }, .{ .list = &.{} } });
        const other_pds = try o.createTyped(base, "IFCPRODUCTDEFINITIONSHAPE", &.{ .omitted, .omitted, .{ .list = &.{.{ .ref = other_shape }} } });
        const aspect_id = try o.createTyped(base, "IFCSHAPEASPECT", &.{ .{ .list = &.{.{ .ref = other_shape }} }, .{ .string = "Other" }, .omitted, .{ .logical = .false_ }, .{ .ref = other_pds } });
        _ = try o.commit(base);

        const ok_room = try room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } });
        try t.expectEqual(@as(usize, 4), ok_room.wall_ids.len);

        // Retarget the IfcShapeAspect onto wall_ids[0]'s ProductDefinitionShape -> UnsupportedBody.
        const wall0_pds = try g.link(wall_ids[0], 6);
        try o.begin();
        try o.setAttribute(base, aspect_id, 4, .{ .ref = wall0_pds });
        _ = try o.commit(base);
        try t.expectError(error.UnsupportedBody, room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } }));
        _ = try o.undo();

        // Put wall_ids[0] into a second storey -> AmbiguousParent.
        try o.begin();
        const storey2 = try o.createTyped(base, "IFCBUILDINGSTOREY", &.{ .{ .string = "0000000000000000000901" }, .omitted, .{ .string = "L2" }, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "ELEMENT" }, .{ .real64 = 3.0 } });
        _ = try o.createTyped(base, "IFCRELCONTAINEDINSPATIALSTRUCTURE", &.{ .{ .string = "0000000000000000000902" }, .omitted, .omitted, .omitted, .{ .list = &[_]V{.{ .ref = wall_ids[0] }} }, .{ .ref = storey2 } });
        _ = try o.commit(base);
        try t.expectError(error.AmbiguousParent, room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } }));
    }

    // 2. Curtain wall contained in two storeys -> AmbiguousParent;
    //    IfcShapeAspect on a curtain-wall member -> UnsupportedBody.
    {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "CurtainRoom", .spatial = spatial }, &seededBytes());
        _ = try o.commit(base);

        const wall_specs = [_][2][2]f64{
            .{ .{ 0, 0 }, .{ 4, 0 } },
            .{ .{ 4, 0 }, .{ 4, 5 } },
            .{ .{ 4, 5 }, .{ 0, 5 } },
        };
        for (wall_specs, 0..) |seg, idx| {
            var rand: [32]u8 = undefined;
            for (&rand, 0..) |*b, j| b.* = @truncate((idx + 1) * 53 + j);
            try o.begin();
            _ = try wall.createStraightWall(&g, .{
                .storey_id = boot.storey,
                .start = seg[0],
                .end = seg[1],
                .base_z = 0,
                .thickness = 0.2,
                .height = 2.8,
                .name = "W",
                .random_bytes = &rand,
            });
            _ = try o.commit(base);
        }

        var cw_rand: [16 * 32]u8 = undefined;
        for (&cw_rand, 0..) |*b, j| b.* = @truncate(100 + j * 13 + (j >> 4));
        try o.begin();
        const cw = try site.createCurtainWall(&g, .{
            .storey_id = boot.storey,
            .start = .{ 0, 5 },
            .end = .{ 0, 0 },
            .base_z = 0,
            .height = 2.8,
            .columns = 2,
            .rows = 1,
            .mullion_width = 0.08,
            .mullion_depth = 0.2,
            .transom_height = 0.08,
            .panel_thickness = 0.04,
            .name = "CW",
            .random_bytes = &cw_rand,
        });
        _ = try o.commit(base);

        const ok_room = try room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 }, .include_curtain_walls = true });
        try t.expectEqual(@as(usize, 4), ok_room.wall_ids.len);

        // Attach an IfcShapeAspect to a curtain-wall member -> UnsupportedBody.
        const member_pds = try g.link(cw.member_ids[0], 6);
        const member_shape = (try g.refs(member_pds, 2))[0];
        try o.begin();
        _ = try o.createTyped(base, "IFCSHAPEASPECT", &.{ .{ .list = &.{.{ .ref = member_shape }} }, .{ .string = "MemberAspect" }, .omitted, .{ .logical = .false_ }, .{ .ref = member_pds } });
        _ = try o.commit(base);
        try t.expectError(error.UnsupportedBody, room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 }, .include_curtain_walls = true }));
        _ = try o.undo();

        // Contain the curtain wall in a second storey -> AmbiguousParent.
        try o.begin();
        const storey2 = try o.createTyped(base, "IFCBUILDINGSTOREY", &.{ .{ .string = "0000000000000000000911" }, .omitted, .{ .string = "L2" }, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "ELEMENT" }, .{ .real64 = 3.0 } });
        _ = try o.createTyped(base, "IFCRELCONTAINEDINSPATIALSTRUCTURE", &.{ .{ .string = "0000000000000000000912" }, .omitted, .omitted, .omitted, .{ .list = &[_]V{.{ .ref = cw.curtain_wall_id }} }, .{ .ref = storey2 } });
        _ = try o.commit(base);
        try t.expectError(error.AmbiguousParent, room.detectRoomBoundary(&g, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 }, .include_curtain_walls = true }));
    }
}

test "detectRoomBoundary ignores unrelated malformed containment relations (#230)" {
    const ctx = @import("authoring_context.zig");
    const wall = @import("bim_wall.zig");
    const room = @import("bim_room.zig");
    const records = @import("../parser/record_store.zig");

    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{ .project_name = "MalformedRel", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);

    const wall_specs = [_][2][2]f64{
        .{ .{ 0, 0 }, .{ 4, 0 } },
        .{ .{ 4, 0 }, .{ 4, 5 } },
        .{ .{ 4, 5 }, .{ 0, 5 } },
        .{ .{ 0, 5 }, .{ 0, 0 } },
    };
    for (wall_specs, 0..) |seg, idx| {
        var rand: [32]u8 = undefined;
        for (&rand, 0..) |*b, j| b.* = @truncate((idx + 1) * 67 + j);
        try o.begin();
        _ = try wall.createStraightWall(&g, .{
            .storey_id = boot.storey,
            .start = seg[0],
            .end = seg[1],
            .base_z = 0,
            .thickness = 0.2,
            .height = 2.8,
            .name = "W",
            .random_bytes = &rand,
        });
        _ = try o.commit(base);
    }

    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);

    // Inject unrelated furniture containment records missing attribute 5 (and another missing attribute 4)
    // right before ENDSEC;, mimicking a malformed reopened file.
    const marker = "ENDSEC;\nEND-ISO-10303-21;";
    const pos = std.mem.indexOf(u8, saved.bytes, marker) orelse return error.TestUnexpectedResult;
    const injected =
        "#9000=IFCFURNISHINGELEMENT('0000000000000000009000',$,'Chair',$,$,$,$,$);\n" ++
        "#9001=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000009001',$,$,$,(#9000));\n" ++
        "#9002=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000009002',$,$,$);\n";
    const patched = try std.mem.concat(t.allocator, u8, &.{ saved.bytes[0..pos], injected, saved.bytes[pos..] });
    defer t.allocator.free(patched);

    const schema_ifc4: Schema = .ifc4;
    const lookup: records.TypeLookup = .{
        .context = &schema_ifc4,
        .entityIndex = struct {
            fn f(c_: *const anyopaque, name: []const u8) ?u16 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityIndex(name);
            }
        }.f,
        .entityName = struct {
            fn f(c_: *const anyopaque, id: u16) []const u8 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityName(id);
            }
        }.f,
        .entityCount = schema_ifc4.entityCount(),
    };
    var reopened = try records.RecordStore.initEditable(t.allocator, try t.allocator.dupe(u8, patched), lookup, null);
    defer reopened.deinit();
    var o2 = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
    defer o2.deinit();
    const g2: ctx.Graph = .{ .o = &o2, .base = .{ .store = &reopened, .schema = .ifc4 }, .a = arena.allocator() };

    const detected = try room.detectRoomBoundary(&g2, .{ .storey_id = boot.storey, .point = .{ 2.0, 2.5 } });
    try t.expectEqual(@as(usize, 4), detected.wall_ids.len);
    try t.expect(detected.area > 15.0);
}

test "detectRoomBoundary matches Graph.parent on malformed candidate containment rows (#230)" {
    const ctx = @import("authoring_context.zig");
    const wall = @import("bim_wall.zig");
    const site = @import("bim_site.zig");
    const room = @import("bim_room.zig");
    const records = @import("../parser/record_store.zig");

    const schema_ifc4: Schema = .ifc4;
    const lookup: records.TypeLookup = .{
        .context = &schema_ifc4,
        .entityIndex = struct {
            fn f(c_: *const anyopaque, name: []const u8) ?u16 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityIndex(name);
            }
        }.f,
        .entityName = struct {
            fn f(c_: *const anyopaque, id: u16) []const u8 {
                return @as(*const Schema, @ptrCast(@alignCast(c_))).entityName(id);
            }
        }.f,
        .entityCount = schema_ifc4.entityCount(),
    };

    const Case = struct {
        suffix: []const u8,
        after_err: anyerror,
        before_err: ?anyerror,
    };
    const cases = [_]Case{
        .{ .suffix = "(#{d}),$", .after_err = error.AmbiguousParent, .before_err = null },
        .{ .suffix = "(#{d},$),$", .after_err = error.MalformedToken, .before_err = error.MalformedToken },
        .{ .suffix = "(#{d})", .after_err = error.AmbiguousParent, .before_err = error.MissingAttribute },
        .{ .suffix = "(#{d}),42", .after_err = error.AmbiguousParent, .before_err = error.InvalidReference },
    };

    for ([_]bool{ false, true }) |use_curtain_wall| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "ParentParity", .spatial = spatial }, &seededBytes());
        _ = try o.commit(base);

        const wall_specs = [_][2][2]f64{
            .{ .{ 0, 0 }, .{ 4, 0 } },
            .{ .{ 4, 0 }, .{ 4, 5 } },
            .{ .{ 4, 5 }, .{ 0, 5 } },
            .{ .{ 0, 5 }, .{ 0, 0 } },
        };
        var target_id: u64 = 0;
        for (wall_specs[0 .. if (use_curtain_wall) 3 else 4], 0..) |seg, idx| {
            var rand: [32]u8 = undefined;
            for (&rand, 0..) |*b, j| b.* = @truncate((idx + 1) * 71 + j);
            try o.begin();
            const wid = (try wall.createStraightWall(&g, .{
                .storey_id = boot.storey,
                .start = seg[0],
                .end = seg[1],
                .base_z = 0,
                .thickness = 0.2,
                .height = 2.8,
                .name = "W",
                .random_bytes = &rand,
            })).wall_id;
            _ = try o.commit(base);
            if (!use_curtain_wall and idx == 0) target_id = wid;
        }
        if (use_curtain_wall) {
            var cw_rand: [16 * 32]u8 = undefined;
            for (&cw_rand, 0..) |*b, j| b.* = @truncate(150 + j * 17 + (j >> 4));
            try o.begin();
            target_id = (try site.createCurtainWall(&g, .{
                .storey_id = boot.storey,
                .start = .{ 0, 5 },
                .end = .{ 0, 0 },
                .base_z = 0,
                .height = 2.8,
                .columns = 2,
                .rows = 1,
                .mullion_width = 0.08,
                .mullion_depth = 0.2,
                .transom_height = 0.08,
                .panel_thickness = 0.04,
                .name = "CW",
                .random_bytes = &cw_rand,
            })).curtain_wall_id;
            _ = try o.commit(base);
        }

        const saved = try writer.buffered(t.allocator, base, &o);
        defer t.allocator.free(saved.bytes);
        const end_marker = "ENDSEC;\nEND-ISO-10303-21;";
        const data_marker = "DATA;\n";
        const end_pos = std.mem.indexOf(u8, saved.bytes, end_marker) orelse return error.TestUnexpectedResult;
        const data_pos = (std.mem.indexOf(u8, saved.bytes, data_marker) orelse return error.TestUnexpectedResult) + data_marker.len;

        for (cases, 0..) |tc, ci| {
            const tail = switch (ci) {
                0 => try std.fmt.allocPrint(t.allocator, "(#{d}),$", .{target_id}),
                1 => try std.fmt.allocPrint(t.allocator, "(#{d},$),$", .{target_id}),
                2 => try std.fmt.allocPrint(t.allocator, "(#{d})", .{target_id}),
                3 => try std.fmt.allocPrint(t.allocator, "(#{d}),42", .{target_id}),
                else => unreachable,
            };
            defer t.allocator.free(tail);
            _ = tc.suffix;
            const extra_line = try std.fmt.allocPrint(
                t.allocator,
                "#9500=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000009500',$,$,$,{s});\n",
                .{tail},
            );
            defer t.allocator.free(extra_line);

            // Test both unindexed (file order) and prepared overlay reference index (ascending ID order).
            for ([_]bool{ false, true }) |prepare_index| {
                // Order A: extra malformed row #9500 AFTER the valid containment row in file order.
                {
                    const patched = try std.mem.concat(t.allocator, u8, &.{ saved.bytes[0..end_pos], extra_line, saved.bytes[end_pos..] });
                    defer t.allocator.free(patched);
                    var reopened = try records.RecordStore.initEditable(t.allocator, try t.allocator.dupe(u8, patched), lookup, null);
                    defer reopened.deinit();
                    const base2: edit.Base = .{ .store = &reopened, .schema = .ifc4 };
                    var o2 = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
                    defer o2.deinit();
                    if (prepare_index) try o2.prepareReferenceIndex(base2, std.math.maxInt(u64));
                    const g2: ctx.Graph = .{ .o = &o2, .base = base2, .a = arena.allocator() };
                    try t.expectError(tc.after_err, g2.parent(target_id, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5));
                    try t.expectError(tc.after_err, room.detectRoomBoundary(&g2, .{
                        .storey_id = boot.storey,
                        .point = .{ 2.0, 2.5 },
                        .include_curtain_walls = use_curtain_wall,
                    }));
                }

                // Order B: extra malformed row #9500 BEFORE the valid lower-ID containment row in file order.
                // When prepared_index is active, Graph.parent walks ascending ID order so valid < #9500 comes first.
                {
                    const patched = try std.mem.concat(t.allocator, u8, &.{ saved.bytes[0..data_pos], extra_line, saved.bytes[data_pos..] });
                    defer t.allocator.free(patched);
                    var reopened = try records.RecordStore.initEditable(t.allocator, try t.allocator.dupe(u8, patched), lookup, null);
                    defer reopened.deinit();
                    const base2: edit.Base = .{ .store = &reopened, .schema = .ifc4 };
                    var o2 = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
                    defer o2.deinit();
                    if (prepare_index) try o2.prepareReferenceIndex(base2, std.math.maxInt(u64));
                    const g2: ctx.Graph = .{ .o = &o2, .base = base2, .a = arena.allocator() };
                    const expected_before: ?anyerror = if (prepare_index) tc.after_err else tc.before_err;
                    if (expected_before) |expected_err| {
                        try t.expectError(expected_err, g2.parent(target_id, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5));
                        try t.expectError(expected_err, room.detectRoomBoundary(&g2, .{
                            .storey_id = boot.storey,
                            .point = .{ 2.0, 2.5 },
                            .include_curtain_walls = use_curtain_wall,
                        }));
                    } else {
                        try t.expectEqual(boot.storey, try g2.parent(target_id, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5));
                        const ok = try room.detectRoomBoundary(&g2, .{
                            .storey_id = boot.storey,
                            .point = .{ 2.0, 2.5 },
                            .include_curtain_walls = use_curtain_wall,
                        });
                        try t.expectEqual(@as(usize, 4), ok.wall_ids.len);
                    }
                }
            }
        }
    }
}

test "two fillings in one opening do not lock wall or door commands (#241)" {
    const bim = @import("bim_wall.zig");
    const common = @import("bim_common.zig");
    const ctx = @import("authoring_context.zig");

    for ([_]bool{ true, false }) |share_door_placement| {
        for (0..8) |cmd_idx| {
            var store = try authoring.emptyStore(t.allocator, .ifc4);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{
                .project_name = "Conversion",
                .length_prefix = "milli",
                .spatial = spatial,
            }, &seededBytes());
            _ = try o.commit(base);

            var random: [256]u8 = undefined;
            for (&random, 0..) |*b, idx| b.* = @truncate(idx * 37 + 11);

            try o.begin();
            const wall_ids = try bim.createStraightWall(&g, .{
                .storey_id = boot.storey,
                .start = .{ 0, 0 },
                .end = .{ 5000, 0 },
                .base_z = 0,
                .thickness = 200,
                .height = 3000,
                .name = "Wall",
                .random_bytes = random[0..32],
            });
            _ = try o.commit(base);

            try o.begin();
            const door = try bim.placeHostedDoor(&g, .{
                .wall_id = wall_ids.wall_id,
                .offset_along_wall = 1000,
                .width = 900,
                .height = 2100,
                .frame_width = 50,
                .frame_depth = 100,
                .name = "Door",
                .random_bytes = random[32..112],
            });
            _ = try o.commit(base);

            // Add a second filling (masonry infill IfcWall) into the same opening.
            try o.begin();
            const door_place = try g.link(door.window_id, 5);
            const plug_place = if (share_door_placement)
                door_place
            else
                try common.local(&g, try g.link(door.opening_id, 5), .{ 0, 0, 0 }, null);
            const plug_gid = authoring.globalId(random[112..128].*);
            const rel_gid = authoring.globalId(random[128..144].*);
            const plug = try g.create("IFCWALL", &.{
                ctx.str(&plug_gid),
                .omitted,
                ctx.str("Closed"),
                .omitted,
                .omitted,
                ctx.ref(plug_place),
                .omitted,
                .omitted,
                .omitted,
            });
            _ = try g.create("IFCRELFILLSELEMENT", &.{
                ctx.str(&rel_gid),
                .omitted,
                .omitted,
                .omitted,
                ctx.ref(door.opening_id),
                ctx.ref(plug),
            });
            _ = try o.commit(base);

            switch (cmd_idx) {
                0 => {
                    const w = try bim.recognizeWall(&g, wall_ids.wall_id);
                    try t.expectEqual(@as(f64, 5000), w.length);
                    try t.expectEqual(@as(usize, 1), w.opening_ids.len);
                    try t.expect(!w.shared_placement);
                },
                1 => {
                    try o.begin();
                    _ = try bim.updateWall(&g, .{ .wall_id = wall_ids.wall_id, .height = 3100 });
                    _ = try o.commit(base);
                    try t.expectEqual(@as(f64, 3100), (try bim.recognizeWall(&g, wall_ids.wall_id)).height);
                },
                2 => {
                    try o.begin();
                    _ = try bim.updateWall(&g, .{ .wall_id = wall_ids.wall_id, .thickness = 250 });
                    _ = try o.commit(base);
                    try t.expectEqual(@as(f64, 250), (try bim.recognizeWall(&g, wall_ids.wall_id)).thickness);
                },
                3 => {
                    try o.begin();
                    _ = try bim.updateWall(&g, .{ .wall_id = wall_ids.wall_id, .start = .{ 0, 100 }, .end = .{ 5000, 100 } });
                    _ = try o.commit(base);
                    try t.expectEqual([2]f64{ 0, 100 }, (try bim.recognizeWall(&g, wall_ids.wall_id)).start_local);
                },
                4 => {
                    try o.begin();
                    const other = try bim.createStraightWall(&g, .{
                        .storey_id = boot.storey,
                        .start = .{ 5000, 0 },
                        .end = .{ 5000, 4000 },
                        .base_z = 0,
                        .thickness = 200,
                        .height = 3000,
                        .name = "Other",
                        .random_bytes = random[144..176],
                    });
                    _ = try o.commit(base);
                    try o.begin();
                    _ = try bim.joinWalls(&g, .{
                        .wall_a_id = other.wall_id,
                        .wall_b_id = wall_ids.wall_id,
                        .random_bytes = random[176..192],
                    });
                    _ = try o.commit(base);
                },
                5 => {
                    try o.begin();
                    const door2 = try bim.placeHostedDoor(&g, .{
                        .wall_id = wall_ids.wall_id,
                        .offset_along_wall = 3000,
                        .width = 900,
                        .height = 2100,
                        .frame_width = 50,
                        .frame_depth = 100,
                        .name = "Door 2",
                        .random_bytes = random[144..224],
                    });
                    _ = try o.commit(base);
                    try t.expectEqual(@as(usize, 2), (try bim.recognizeWall(&g, wall_ids.wall_id)).opening_ids.len);
                    try t.expectEqual(@as(f64, 3000), (try bim.recognizeHostedDoor(&g, door2.window_id)).offset_along_wall);
                },
                6 => {
                    const recognized = try bim.recognizeHostedDoor(&g, door.window_id);
                    try t.expectEqual(@as(f64, 900), recognized.width);
                    try t.expectEqual(share_door_placement, recognized.shared_placement);
                },
                7 => {
                    // Position moves on a shared opening keep all fillings consistent.
                    try o.begin();
                    _ = try bim.updateHostedDoor(&g, .{ .door_id = door.window_id, .offset_along_wall = 1400, .sill_height = 100 });
                    _ = try o.commit(base);
                    const moved = try bim.recognizeHostedDoor(&g, door.window_id);
                    try t.expectEqual(@as(f64, 1400), moved.offset_along_wall);
                    try t.expectEqual(@as(f64, 100), moved.sill_height);
                    try t.expectEqual(@as(f64, 900), moved.width);

                    // Resizing a shared opening refuses cleanly rather than leaving sibling fillings inconsistent.
                    const rev = o.revision;
                    try o.begin();
                    try t.expectError(error.AmbiguousHost, bim.updateHostedDoor(&g, .{ .door_id = door.window_id, .width = 1000 }));
                    try t.expectEqual(rev, o.revision);
                    try o.begin();
                    try t.expectError(error.AmbiguousHost, bim.updateHostedDoor(&g, .{ .door_id = door.window_id, .height = 2000 }));
                    try t.expectEqual(rev, o.revision);
                    try t.expectEqual(@as(f64, 900), (try bim.recognizeHostedDoor(&g, door.window_id)).width);
                },
                else => unreachable,
            }
        }
    }

    // Two framed doors sharing one opening (both shared and independent placements):
    // position moves keep both doors valid & recognizable; resizing rejects with AmbiguousHost
    // so neither door's frame is silently desynchronized from the opening.
    for ([_]bool{ true, false }) |share_door_placement| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{
            .project_name = "TwoDoors",
            .length_prefix = "milli",
            .spatial = spatial,
        }, &seededBytes());
        _ = try o.commit(base);

        var random: [256]u8 = undefined;
        for (&random, 0..) |*b, idx| b.* = @truncate(idx * 41 + 19);

        try o.begin();
        const w = try bim.createStraightWall(&g, .{
            .storey_id = boot.storey,
            .start = .{ 0, 0 },
            .end = .{ 5000, 0 },
            .base_z = 0,
            .thickness = 200,
            .height = 3000,
            .name = "Wall",
            .random_bytes = random[0..32],
        });
        _ = try o.commit(base);

        try o.begin();
        const d1 = try bim.placeHostedDoor(&g, .{
            .wall_id = w.wall_id,
            .offset_along_wall = 1000,
            .width = 900,
            .height = 2100,
            .frame_width = 50,
            .frame_depth = 100,
            .name = "Door 1",
            .random_bytes = random[32..112],
        });
        _ = try o.commit(base);

        // Place a second framed door at another slot first so we can reuse its valid 900x2100 frame,
        // or construct a second framed IfcDoor sharing d1's opening directly.
        try o.begin();
        const d_donor = try bim.placeHostedDoor(&g, .{
            .wall_id = w.wall_id,
            .offset_along_wall = 3000,
            .width = 900,
            .height = 2100,
            .frame_width = 50,
            .frame_depth = 100,
            .name = "Door 2 Donor",
            .random_bytes = random[112..192],
        });
        _ = try o.commit(base);

        // Clone a second framed IfcDoor sharing d1.opening_id (with shared or independent placement).
        try o.begin();
        const d2_place = if (share_door_placement)
            try g.link(d1.window_id, 5)
        else
            try common.local(&g, try g.link(d1.opening_id, 5), .{ 0, 0, 0 }, null);
        const d2_rep = try g.link(d_donor.window_id, 6);
        const d2_gid = authoring.globalId(random[192..208].*);
        const rel_gid = authoring.globalId(random[208..224].*);
        const cont_gid = authoring.globalId(random[224..240].*);
        const d2_id = try g.create("IFCDOOR", &.{
            ctx.str(&d2_gid),
            .omitted,
            ctx.str("Door 2"),
            .omitted,
            .omitted,
            ctx.ref(d2_place),
            ctx.ref(d2_rep),
            .omitted,
            ctx.real(2100),
            ctx.real(900),
            .{ .enumeration = "DOOR" },
            .omitted,
            .omitted,
        });
        _ = try g.create("IFCRELFILLSELEMENT", &.{
            ctx.str(&rel_gid),
            .omitted,
            .omitted,
            .omitted,
            ctx.ref(d1.opening_id),
            ctx.ref(d2_id),
        });
        _ = try g.create("IFCRELCONTAINEDINSPATIALSTRUCTURE", &.{
            ctx.str(&cont_gid),
            .omitted,
            .omitted,
            .omitted,
            ctx.list(&.{ctx.ref(d2_id)}),
            ctx.ref(boot.storey),
        });
        _ = try o.commit(base);

        // Both doors recognize consistently at 900 x 2100.
        try t.expectEqual(@as(f64, 900), (try bim.recognizeHostedDoor(&g, d1.window_id)).width);
        try t.expectEqual(@as(f64, 900), (try bim.recognizeHostedDoor(&g, d2_id)).width);

        // Moving the shared opening moves both doors together cleanly.
        try o.begin();
        _ = try bim.updateHostedDoor(&g, .{ .door_id = d1.window_id, .offset_along_wall = 1300, .sill_height = 100 });
        _ = try o.commit(base);
        for ([_]u64{ d1.window_id, d2_id }) |did| {
            const rec = try bim.recognizeHostedDoor(&g, did);
            try t.expectEqual(@as(f64, 1300), rec.offset_along_wall);
            try t.expectEqual(@as(f64, 100), rec.sill_height);
            try t.expectEqual(@as(f64, 900), rec.width);
            try t.expectEqual(@as(f64, 2100), rec.height);
        }

        // Resizing either door on the shared opening fails cleanly with AmbiguousHost.
        const rev_before = o.revision;
        try o.begin();
        try t.expectError(error.AmbiguousHost, bim.updateHostedDoor(&g, .{ .door_id = d1.window_id, .width = 700, .height = 1900 }));
        try t.expectEqual(rev_before, o.revision);
        for ([_]u64{ d1.window_id, d2_id }) |did| {
            const rec = try bim.recognizeHostedDoor(&g, did);
            try t.expectEqual(@as(f64, 900), rec.width);
            try t.expectEqual(@as(f64, 2100), rec.height);
        }

        // Resizing the UNRELATED single-filling door on the same wall still succeeds!
        try o.begin();
        _ = try bim.updateHostedDoor(&g, .{ .door_id = d_donor.window_id, .width = 1000 });
        _ = try o.commit(base);
        try t.expectEqual(@as(f64, 1000), (try bim.recognizeHostedDoor(&g, d_donor.window_id)).width);
    }

    // Room boundary protection still rejects nonadjacent 0.5 mm slivers (#244).
    {
        const room = @import("bim_room.zig");
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{
            .project_name = "RoomSliver",
            .length_prefix = "milli",
            .spatial = spatial,
        }, &seededBytes());
        _ = try o.commit(base);
        const lines = [_][2][2]f64{
            .{ .{ 0, 0 }, .{ 4000, 0 } },
            .{ .{ 4000, 0 }, .{ 4000, 3000 } },
            .{ .{ 4000, 3000 }, .{ 2100, 3000 } },
            .{ .{ 2100, 3000 }, .{ 2000, 0.5 } },
            .{ .{ 2000, 0.5 }, .{ 1900, 3000 } },
            .{ .{ 1900, 3000 }, .{ 0, 3000 } },
            .{ .{ 0, 3000 }, .{ 0, 0 } },
        };
        try t.expectError(error.DegenerateRoomBoundary, room.detectRoomBoundary(&g, .{
            .storey_id = boot.storey,
            .point = .{ 500, 1500 },
            .extra_lines = &lines,
        }));
    }

    // Negative control: one door filling TWO openings simultaneously must still return AmbiguousHost.
    {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: ctx.Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{
            .project_name = "Ambiguous",
            .length_prefix = "milli",
            .spatial = spatial,
        }, &seededBytes());
        _ = try o.commit(base);

        var random: [224]u8 = undefined;
        for (&random, 0..) |*b, idx| b.* = @truncate(idx * 53 + 7);
        try o.begin();
        const w = try bim.createStraightWall(&g, .{
            .storey_id = boot.storey,
            .start = .{ 0, 0 },
            .end = .{ 5000, 0 },
            .base_z = 0,
            .thickness = 200,
            .height = 3000,
            .name = "Wall",
            .random_bytes = random[0..32],
        });
        _ = try o.commit(base);
        try o.begin();
        const d1 = try bim.placeHostedDoor(&g, .{
            .wall_id = w.wall_id,
            .offset_along_wall = 500,
            .width = 900,
            .height = 2100,
            .frame_width = 50,
            .frame_depth = 100,
            .name = "D1",
            .random_bytes = random[32..112],
        });
        _ = try o.commit(base);
        try o.begin();
        const d2 = try bim.placeHostedDoor(&g, .{
            .wall_id = w.wall_id,
            .offset_along_wall = 2500,
            .width = 900,
            .height = 2100,
            .frame_width = 50,
            .frame_depth = 100,
            .name = "D2",
            .random_bytes = random[112..192],
        });
        _ = try o.commit(base);
        // Link d1 into d2's opening as well: d1 now fills two openings simultaneously.
        try o.begin();
        const rel_gid = authoring.globalId(random[192..208].*);
        _ = try g.create("IFCRELFILLSELEMENT", &.{
            ctx.str(&rel_gid),
            .omitted,
            .omitted,
            .omitted,
            ctx.ref(d2.opening_id),
            ctx.ref(d1.window_id),
        });
        _ = try o.commit(base);

        try t.expectError(error.AmbiguousHost, bim.recognizeHostedDoor(&g, d1.window_id));
        try o.begin();
        try t.expectError(error.AmbiguousHost, bim.updateHostedDoor(&g, .{ .door_id = d1.window_id, .width = 1000 }));
    }
}

test "addSweptSolids supports 500-hole voided plates and reports corner limits on ProfileTooComplex (#279)" {
    const rings_mod = @import("profile_rings.zig");
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    try o.begin();
    _ = try authoring.bootstrap(&o, base, .{ .project_name = "PerfPlate", .spatial = spatial }, &seededBytes());
    _ = try o.commit(base);

    const buildPlate = struct {
        fn run(ov: *edit.EditOverlay, b: edit.Base, holes: usize) !u64 {
            const width: f64 = @as(f64, @floatFromInt(holes)) * 0.4 + 1.0;
            const total_pts = 4 + holes * 8;
            const pts = try t.allocator.alloc(rings_mod.Point, total_pts);
            defer t.allocator.free(pts);
            const ring_offsets = try t.allocator.alloc(u64, holes + 2);
            defer t.allocator.free(ring_offsets);
            pts[0] = .{ 0.0, 0.0 };
            pts[1] = .{ width, 0.0 };
            pts[2] = .{ width, 2.0 };
            pts[3] = .{ 0.0, 2.0 };
            ring_offsets[0] = 0;
            ring_offsets[1] = 4;
            for (0..holes) |k| {
                const cx = 0.5 + 0.4 * @as(f64, @floatFromInt(k));
                const base_i = 4 + k * 8;
                for (0..8) |i| {
                    const angle = -std.math.pi / 4.0 * @as(f64, @floatFromInt(i));
                    pts[base_i + i] = .{ cx + 0.1 * @cos(angle), 1.0 + 0.1 * @sin(angle) };
                }
                ring_offsets[k + 2] = base_i + 8;
            }
            var ids: [1]u64 = undefined;
            var metrics: authoring.BulkMetrics = .{};
            try ov.begin();
            try authoring.addSweptSolids(ov, b, .{
                .profile_kinds = &.{.polyline},
                .profile_parameters = &.{.{ 0, 0, 0, 0 }},
                .placements = .{ .positions = &.{.{ 0, 0, 0 }}, .axes = &.{.{ 0, 0, 1 }}, .ref_directions = &.{.{ 1, 0, 0 }} },
                .kinds = &.{.extrusion},
                .directions = &.{.{ 0, 0, 1 }},
                .depths_or_angles = &.{0.1},
                .ring_points = pts,
                .ring_offsets = ring_offsets,
                .profile_ring_offsets = &.{ 0, holes + 1 },
            }, &ids, &metrics, null);
            _ = try ov.commit(b);
            return ids[0];
        }
    }.run;

    // 500 eight-sided holes (4,004 corners) succeeds cleanly.
    const solid_id = try buildPlate(&o, base, 500);
    try t.expect(solid_id != 0);

    // 2,048 eight-sided holes (16,388 corners > 16,384) fails with exact corner count and limit.
    try t.expectError(error.ProfileTooComplex, buildPlate(&o, base, rings_mod.max_voided_points / 8));
    const failure = o.last_builder_failure.?;
    try t.expectEqual(@as(?u32, 0), failure.row);
    try t.expectEqualStrings("ringPoints", failure.column);
    try t.expectEqual(edit.BuilderFailure.DetailKind.message, failure.detail_kind);
    try t.expectEqualStrings("16388 corners, at most 16384 in an outline with holes", failure.detailText());
}

test "addProducts reports exact columns, invalid enum values, IFC2X3 required attrs, and OperationType (#257)" {
    const Value = edit.values.Value;
    // 1) IFC4 exact column & invalid enum diagnostics.
    {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Diag4", .spatial = spatial }, &seededBytes());
        _ = try o.commit(base);
        var metrics: authoring.BulkMetrics = .{};
        var solids: [1]u64 = undefined;
        try o.begin();
        try authoring.addSweptSolids(&o, base, .{
            .profile_kinds = &.{.rectangle},
            .profile_parameters = &.{.{ 0.9, 0.1, 0, 0 }},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .kinds = &.{.extrusion},
            .directions = &.{.{ 0, 0, 1 }},
            .depths_or_angles = &.{2.0},
        }, &solids, &metrics, null);
        _ = try o.commit(base);
        var ids: [1]u64 = undefined;
        var cols: authoring.ProductColumns = .{
            .kinds = &.{.wall},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .containers = &.{boot.storey},
            .body_context = boot.body_context,
            .items = &solids,
            .item_offsets = &.{ 0, 1 },
            .stable_ids = true,
            .random_bytes = &@as([16]u8, @splat(11)),
        };

        // Negative width -> overallWidths
        {
            const row = [_]Value{ .{ .string = "IfcDoor" }, .omitted, .omitted, .omitted, .omitted, .{ .real64 = 2.0 }, .{ .real64 = -0.9 }, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            try t.expectEqualStrings("overallWidths", o.last_builder_failure.?.column);
            try t.expectEqual(@as(?u32, 0), o.last_builder_failure.?.row);
        }
        // Zero height -> overallHeights
        {
            const row = [_]Value{ .{ .string = "IfcDoor" }, .omitted, .omitted, .omitted, .omitted, .{ .real64 = 0.0 }, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            try t.expectEqualStrings("overallHeights", o.last_builder_failure.?.column);
        }
        // Overlong tag -> tags
        {
            const long_tag: [300]u8 = @splat('x');
            const row = [_]Value{ .{ .string = "IfcDoor" }, .{ .string = &long_tag }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.StringTooLong, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            try t.expectEqualStrings("tags", o.last_builder_failure.?.column);
        }
        // Invalid enum -> predefinedTypes + IFCDOOR + DOR
        {
            const row = [_]Value{ .{ .string = "IfcDoor" }, .omitted, .omitted, .{ .enumeration = "DOR" }, .omitted, .omitted, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            const fail = o.last_builder_failure.?;
            try t.expectEqualStrings("predefinedTypes", fail.column);
            try t.expectEqualStrings("IFCDOOR", fail.entity_type);
            try t.expectEqual(edit.BuilderFailure.DetailKind.value, fail.detail_kind);
            try t.expectEqualStrings("DOR", fail.detailText());
        }
        // Unsupported attribute on class -> overallWidths + IFCWALL has no OverallWidth
        {
            const row = [_]Value{ .{ .string = "IfcWall" }, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .real64 = 0.9 }, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            const fail = o.last_builder_failure.?;
            try t.expectEqualStrings("overallWidths", fail.column);
            try t.expectEqualStrings("IFCWALL", fail.entity_type);
            try t.expectEqual(edit.BuilderFailure.DetailKind.message, fail.detail_kind);
            try t.expectEqualStrings("IFCWALL has no OverallWidth", fail.detailText());
        }
    }

    // 2) IFC2X3 OperationType mapping (IfcTransportElement) and required-attr diagnostics (IfcTendon / IfcReinforcingBar).
    {
        var store = try authoring.emptyStore(t.allocator, .ifc2x3);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc2x3 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{ .project_name = "Diag2x3", .spatial = spatial, .owner = owner }, &seededBytes());
        _ = try o.commit(base);
        var metrics: authoring.BulkMetrics = .{};
        var solids: [1]u64 = undefined;
        try o.begin();
        try authoring.addSweptSolids(&o, base, .{
            .profile_kinds = &.{.rectangle},
            .profile_parameters = &.{.{ 1.2, 2.0, 0, 0 }},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .kinds = &.{.extrusion},
            .directions = &.{.{ 0, 0, 1 }},
            .depths_or_angles = &.{3.0},
        }, &solids, &metrics, null);
        _ = try o.commit(base);
        var ids: [1]u64 = undefined;
        var cols: authoring.ProductColumns = .{
            .kinds = &.{.wall},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .containers = &.{boot.storey},
            .body_context = boot.body_context,
            .owner_history = boot.owner_history,
            .items = &solids,
            .item_offsets = &.{ 0, 1 },
            .stable_ids = true,
            .random_bytes = &@as([16]u8, @splat(22)),
        };

        // IfcTendon in IFC2X3 reports typeNames and missing NominalDiameter, CrossSectionArea (not "attributes").
        {
            const row = [_]Value{ .{ .string = "IfcTendon" }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.UnsupportedAuthoringType, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            const fail = o.last_builder_failure.?;
            try t.expectEqualStrings("typeNames", fail.column);
            try t.expectEqualStrings("IFCTENDON", fail.entity_type);
            try t.expectEqual(edit.BuilderFailure.DetailKind.message, fail.detail_kind);
            try t.expect(std.mem.indexOf(u8, fail.detailText(), "NominalDiameter") != null);
            try t.expect(std.mem.indexOf(u8, fail.detailText(), "CrossSectionArea") != null);
        }

        // IfcTransportElement with invalid OperationType value reports predefinedTypes + IFCTRANSPORTELEMENT + BOGUS.
        {
            const row = [_]Value{ .{ .string = "IfcTransportElement" }, .omitted, .omitted, .{ .enumeration = "BOGUS" }, .omitted, .omitted, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try t.expectError(error.InvalidProductColumns, authoring.addProducts(&o, base, cols, &ids, &metrics, null));
            const fail = o.last_builder_failure.?;
            try t.expectEqualStrings("predefinedTypes", fail.column);
            try t.expectEqualStrings("IFCTRANSPORTELEMENT", fail.entity_type);
            try t.expectEqualStrings("BOGUS", fail.detailText());
        }

        // IfcTransportElement with predefinedTypes: ["ESCALATOR"] writes OperationType = .ESCALATOR. in IFC2X3.
        {
            const row = [_]Value{ .{ .string = "IfcTransportElement" }, .{ .string = "ESC-1" }, .omitted, .{ .enumeration = "ESCALATOR" }, .omitted, .omitted, .omitted, .omitted };
            const enc = try edit.values.encode(t.allocator, .{ .list = &.{.{ .list = &row }} });
            defer t.allocator.free(enc);
            cols.attributes = enc;
            try o.begin();
            try authoring.addProducts(&o, base, cols, &ids, &metrics, null);
            _ = try o.commit(base);
            const saved = try writer.buffered(t.allocator, base, &o);
            defer t.allocator.free(saved.bytes);
            var file = try parser.parseBytes(t.allocator, saved.bytes, "transport2x3.ifc");
            defer file.deinit();
            const elem = file.byId(ids[0]).?;
            try t.expect(std.ascii.eqlIgnoreCase("IFCTRANSPORTELEMENT", elem.type_name));
            try t.expectEqualStrings("ESC-1", elem.stringAt(7).?);
            try t.expectEqualStrings(".ESCALATOR.", elem.enumAt(8).?);
            var report = try validator.validate(t.allocator, &file, try validator.bind(store.schema()), .{});
            defer report.deinit();
            try t.expect(report.verdict != .invalid);
        }
    }
}

test "BuilderFailure truncates overlong details with ellipsis on a valid UTF-8 boundary" {
    const long_ascii: [300]u8 = @splat('Z');
    const f_ascii = (edit.BuilderFailure{}).withDetail(&long_ascii);
    try t.expectEqual(@as(usize, 256), f_ascii.detailText().len);
    try t.expect(std.mem.endsWith(u8, f_ascii.detailText(), "..."));

    // 252 'a' bytes + 2-byte 'é' (0xC3 0xA9) + 10 'b' bytes = 264 bytes (> 256).
    // Cutting at 253 would split 'é'; must step back to 252 and append "...".
    var utf8_buf: [264]u8 = undefined;
    @memset(utf8_buf[0..252], 'a');
    utf8_buf[252] = 0xC3;
    utf8_buf[253] = 0xA9;
    @memset(utf8_buf[254..], 'b');
    const f_utf8 = (edit.BuilderFailure{}).withMessage(&utf8_buf);
    const out = f_utf8.detailText();
    try t.expect(std.unicode.utf8ValidateSlice(out));
    try t.expectEqual(@as(usize, 255), out.len);
    try t.expect(std.mem.endsWith(u8, out, "..."));
}
