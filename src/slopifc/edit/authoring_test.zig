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
