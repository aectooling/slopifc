const std = @import("std");
const t = std.testing;
const ctx = @import("authoring_context.zig");
const authoring = @import("authoring.zig");
const edit = @import("overlay.zig");
const records = @import("../parser/record_store.zig");
const bim = @import("bim_wall.zig");
const writer = @import("writer.zig");

const Model = struct {
    store: records.RecordStore,
    overlay: edit.EditOverlay,
    arena: std.heap.ArenaAllocator,
    g: ctx.Graph,
    storey: u64,
    seed: u32 = 0x231,

    fn init(m: *Model) !void {
        m.* = .{
            .store = try authoring.emptyStore(t.allocator, .ifc4),
            .overlay = edit.EditOverlay.init(t.allocator, 0),
            .arena = std.heap.ArenaAllocator.init(t.allocator),
            .g = undefined,
            .storey = undefined,
        };
        errdefer m.deinit();
        m.g = .{ .o = &m.overlay, .base = .{ .store = &m.store, .schema = .ifc4 }, .a = m.arena.allocator() };
        try m.overlay.begin();
        m.storey = (try authoring.bootstrap(&m.overlay, m.g.base, .{
            .project_name = "House",
            .spatial = .{ .site = "S", .building = "B", .storey = "Floor 0" },
        }, m.bytes(112))).storey;
        _ = try m.overlay.commit(m.g.base);
        try m.overlay.begin();
    }

    fn deinit(m: *Model) void {
        m.arena.deinit();
        m.overlay.deinit();
        m.store.deinit();
    }

    fn bytes(m: *Model, comptime len: usize) *const [len]u8 {
        const out = m.g.a.create([len]u8) catch unreachable;
        for (out) |*b| {
            m.seed ^= m.seed << 13;
            m.seed ^= m.seed >> 17;
            m.seed ^= m.seed << 5;
            b.* = @truncate(m.seed);
        }
        return out;
    }

    fn wall(m: *Model, a: bim.XY, b: bim.XY, thickness: f64) !u64 {
        return (try bim.createStraightWall(&m.g, .{
            .storey_id = m.storey,
            .start = a,
            .end = b,
            .base_z = 0,
            .thickness = thickness,
            .height = 3,
            .name = "Wall",
            .random_bytes = m.bytes(32),
        })).wall_id;
    }

    fn join(m: *Model, a: u64, b: u64, mode: @FieldType(bim.WallJoinInput, "mode")) !u64 {
        return (try bim.joinWalls(&m.g, .{ .wall_a_id = a, .wall_b_id = b, .mode = mode, .random_bytes = m.bytes(16) })).window_id;
    }

    fn update(m: *Model, i: bim.WallUpdate) !bim.WallUpdateResult {
        try m.overlay.begin();
        const result = try bim.updateWall(&m.g, i);
        _ = try m.overlay.commit(m.g.base);
        return result;
    }

    fn position(m: *Model, id: u64) !ctx.Vec3 {
        return (try m.g.relativePlacement(try m.g.link(id, 5), try m.g.link(m.storey, 5))).origin;
    }
};

fn expectY(g: *const ctx.Graph, id: u64, start: f64, end: f64, others: []const u64) !void {
    const w = try bim.recognizeWall(g, id);
    try t.expectApproxEqAbs(start, w.start_local[1], 1e-9);
    try t.expectApproxEqAbs(end, w.end_local[1], 1e-9);
    try t.expectEqualSlices(u64, others, (try bim.recognizeWallDetails(g, id)).connected_wall_ids);
}

test "issue #231: corridor follows in both directions in one revision, preserving ids and opposite joints" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const facade = try m.wall(.{ 0, 5.15 }, .{ 9, 5.15 }, 0.3);
    const corridor = try m.wall(.{ 0, -0.075 }, .{ 9, -0.075 }, 0.15);
    var across: [4]u64 = undefined;
    var relations: [4][2]u64 = undefined;
    var guids: [4][22]u8 = undefined;
    for (&across, &relations, &guids, 1..) |*id, *rels, *guid, k| {
        const x: f64 = @floatFromInt(2 * k);
        id.* = try m.wall(.{ x, -0.075 }, .{ x, 5.15 }, 0.15);
        rels.* = .{ try m.join(corridor, id.*, .t_butt), try m.join(facade, id.*, .t_butt) };
        guid.* = (try m.g.attr(id.*, 0)).payload[0..22].*;
    }
    const touching = try m.wall(.{ 1, 0 }, .{ 1, 5 }, 0.15);
    _ = try m.overlay.commit(m.g.base);
    const both = &.{ facade, corridor };
    for (across) |id| try expectY(&m.g, id, 0, 5, both);
    const revision = m.overlay.revision;
    const result = try m.update(.{ .wall_id = corridor, .start = .{ 0, 0.525 }, .end = .{ 9, 0.525 }, .joints = .keep });
    try t.expectEqual(revision + 1, m.overlay.revision);
    try t.expectEqualSlices(u64, &across, result.changed);
    try t.expectEqual(0, result.left_behind.len);
    try t.expectEqual(0, result.parted_from.len);
    for (across, relations, guids) |id, rels, guid| {
        try expectY(&m.g, id, 0.6, 5, both);
        try t.expectEqualStrings(&guid, (try m.g.attr(id, 0)).payload);
        for (rels) |r| try t.expectEqual(id, try m.g.link(r, 6));
    }
    try expectY(&m.g, touching, 0, 5, &.{});
    _ = try m.overlay.undo();
    try expectY(&m.g, corridor, -0.075, -0.075, &across);
    for (across) |id| try expectY(&m.g, id, 0, 5, both);
    _ = try m.overlay.redo();
    for (across) |id| try expectY(&m.g, id, 0.6, 5, both);

    // Extending 600 mm exceeds the 300 mm default reach of these walls.
    const back: bim.WallUpdate = .{ .wall_id = corridor, .start = .{ 0, -0.075 }, .end = .{ 9, -0.075 } };
    const bounded = try m.update(back);
    try t.expectEqualSlices(u64, &across, bounded.parted_from);
    try t.expectEqual(0, bounded.left_behind.len);
    for (across) |id| try expectY(&m.g, id, 0.6, 5, &.{facade});
    _ = try m.overlay.undo();
    var extend = back;
    extend.joints = .keep;
    try t.expectEqualSlices(u64, &across, (try m.update(extend)).changed);
    for (across) |id| try expectY(&m.g, id, 0, 5, both);
    const parted = try m.update(.{ .wall_id = corridor, .joints = .part });
    try t.expectEqualSlices(u64, &across, parted.parted_from);
    try t.expectEqual(0, parted.left_behind.len);
    for (across) |id| try expectY(&m.g, id, 0, 5, &.{facade});
}

test "issue #231: doors and windows stay in place, incompatible stem stays behind, reversed ATEND follows" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 9, 0 }, 0.2);
    const good = try m.wall(.{ 2, 0 }, .{ 2, 5 }, 0.2);
    const blocked = try m.wall(.{ 4, 0 }, .{ 4, 5 }, 0.2);
    const reversed = try m.wall(.{ 6, 5 }, .{ 6, 0 }, 0.2);
    _ = try m.join(host, good, .t_butt);
    const lost = try m.join(host, blocked, .t_butt);
    const rel = try m.join(host, reversed, .t_butt);
    // Imported IFC may put the terminating wall in RelatingElement.
    try m.g.set(rel, 5, ctx.ref(reversed));
    try m.g.set(rel, 6, ctx.ref(host));
    try m.g.set(rel, 10, .{ .enumeration = "ATEND" });
    try m.g.set(rel, 9, .{ .enumeration = "ATPATH" });
    const door = try bim.placeHostedDoor(&m.g, .{
        .wall_id = good,
        .offset_along_wall = 1,
        .width = 0.8,
        .height = 2,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "Door",
        .random_bytes = m.bytes(80),
    });
    const window = try bim.placeHostedWindow(&m.g, .{
        .wall_id = good,
        .offset_along_wall = 3,
        .sill_height = 1,
        .width = 1,
        .height = 1,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "Window",
        .random_bytes = m.bytes(80),
    });
    const near = try bim.placeHostedDoor(&m.g, .{
        .wall_id = blocked,
        .offset_along_wall = 0.1,
        .width = 0.8,
        .height = 2,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "Near",
        .random_bytes = m.bytes(80),
    });
    _ = try m.overlay.commit(m.g.base);
    const parts = [_]u64{ door.opening_id, door.window_id, window.opening_id, window.window_id, near.opening_id, near.window_id };
    var positions: [parts.len]ctx.Vec3 = undefined;
    for (parts, &positions) |id, *p| p.* = try m.position(id);
    const result = try m.update(.{ .wall_id = host, .start = .{ 0, 0.6 }, .end = .{ 9, 0.6 }, .joints = .keep });
    try t.expectEqualSlices(u64, &.{ good, reversed }, result.changed);
    try t.expectEqualSlices(u64, &.{blocked}, result.left_behind);
    try t.expectEqualSlices(u64, &.{blocked}, result.parted_from);
    try t.expect(m.g.lookup(lost) == null);
    try expectY(&m.g, good, 0.7, 5, &.{host});
    try expectY(&m.g, blocked, 0.1, 5, &.{});
    try expectY(&m.g, reversed, 5, 0.7, &.{host});
    for (parts, positions) |id, p| {
        for (try m.position(id), p) |actual, expected| try t.expectApproxEqAbs(expected, actual, 1e-9);
    }
    try t.expectApproxEqAbs(0.4, (try bim.recognizeHostedDoor(&m.g, door.window_id)).offset_along_wall, 1e-9);
    try t.expectApproxEqAbs(2.4, (try bim.recognizeHostedWindow(&m.g, window.window_id)).offset_along_wall, 1e-9);
    _ = try m.overlay.undo();
    try t.expectEqual(blocked, try m.g.link(lost, 6));
    try expectY(&m.g, good, 0.1, 5, &.{host});
    try t.expectApproxEqAbs(1.0, (try bim.recognizeHostedDoor(&m.g, door.window_id)).offset_along_wall, 1e-9);
}

test "issue #231: parallel, disjoint, past the far end or another T leaves the neighbour alone" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 9, 0 }, 0.2);
    const stem = try m.wall(.{ 2, 0 }, .{ 2, 5 }, 0.2);
    const branch = try m.wall(.{ 2, 3 }, .{ 5, 3 }, 0.2);
    _ = try m.join(host, stem, .t_butt);
    const branch_rel = try m.join(stem, branch, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    for ([_]bim.WallUpdate{
        .{ .wall_id = host, .start = .{ 0, 0 }, .end = .{ 0, 9 }, .joints = .keep },
        .{ .wall_id = host, .start = .{ 3, 0 }, .joints = .keep },
        .{ .wall_id = host, .start = .{ 0, 6 }, .end = .{ 9, 6 }, .joints = .keep },
        .{ .wall_id = host, .start = .{ 0, 4 }, .end = .{ 9, 4 }, .joints = .keep },
        .{ .wall_id = host, .base_z = 4, .joints = .keep },
    }) |move| {
        const result = try m.update(move);
        try t.expectEqual(0, result.changed.len);
        try t.expectEqualSlices(u64, &.{stem}, result.left_behind);
        try expectY(&m.g, stem, 0.1, 5, &.{branch});
        try t.expectEqual(branch, try m.g.link(branch_rel, 6));
        _ = try m.overlay.undo();
    }
}

test "issue #231: an angled T must touch a finite host face after shortening or thickening" {
    for ([_]bool{ false, true }) |thicken| {
        var m: Model = undefined;
        try m.init();
        defer m.deinit();
        const x: f64 = if (thicken) 0.4 else 3;
        const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, if (thicken) 0.2 else 0.6);
        const stem = try m.wall(.{ x, 0 }, .{ x - 3 * @sqrt(3.0), 3 }, 0.1);
        _ = try m.join(host, stem, .t_butt);
        _ = try m.overlay.commit(m.g.base);
        const before = (try bim.recognizeWall(&m.g, stem)).corners();
        const result = if (thicken)
            try m.update(.{ .wall_id = host, .thickness = 0.8, .joints = .keep })
        else
            try m.update(.{ .wall_id = host, .start = .{ 2.95, 0 }, .joints = .keep });
        try t.expectEqual(0, result.changed.len);
        try t.expectEqualSlices(u64, &.{stem}, result.left_behind);
        try t.expectEqualSlices(u64, &.{stem}, result.parted_from);
        try t.expectEqualDeep(before, (try bim.recognizeWall(&m.g, stem)).corners());
        try t.expectEqual(0, (try bim.recognizeWallDetails(&m.g, stem)).connected_wall_ids.len);
        _ = try m.overlay.undo();
        // Retain the cut if a positive length still touches the host side.
        const partial = try m.update(.{ .wall_id = host, .start = .{ @min(before[0][0], before[3][0]) + 0.02, 0 }, .joints = .keep });
        try t.expectEqual(0, partial.parted_from.len);
        try t.expectEqualSlices(u64, &.{stem}, (try bim.recognizeWallDetails(&m.g, host)).connected_wall_ids);
    }
}

test "issue #231: a follower cannot retreat past its oblique branch face" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
    const follower = try m.wall(.{ 3, 0 }, .{ 3, 6 }, 0.6);
    const branch = try m.wall(.{ 3, 3 }, .{ 4, 3 - @sqrt(3.0) }, 0.1);
    _ = try m.join(host, follower, .t_butt);
    const rel = try m.join(follower, branch, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    const result = try m.update(.{ .wall_id = host, .start = .{ 0, 2.85 }, .end = .{ 10, 2.85 }, .joints = .keep });
    try t.expectEqual(0, result.changed.len);
    try t.expectEqualSlices(u64, &.{follower}, result.left_behind);
    try expectY(&m.g, follower, 0.1, 6, &.{branch});
    try t.expectEqual(branch, try m.g.link(rel, 6));
}

test "issue #231: filling without placement only blocks its own follower" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
    const good = try m.wall(.{ 2, 0 }, .{ 2, 5 }, 0.2);
    const blocked = try m.wall(.{ 4, 0 }, .{ 4, 5 }, 0.2);
    _ = try m.join(host, good, .t_butt);
    const rel = try m.join(host, blocked, .t_butt);
    const door = try bim.placeHostedDoor(&m.g, .{
        .wall_id = blocked,
        .offset_along_wall = 2,
        .width = 0.8,
        .height = 2,
        .frame_width = 0.05,
        .frame_depth = 0.08,
        .name = "Door",
        .random_bytes = m.bytes(80),
    });
    try m.g.set(door.window_id, 6, .omitted);
    try m.g.set(door.window_id, 5, .omitted);
    _ = try m.overlay.commit(m.g.base);
    const before = try m.position(door.opening_id);
    const result = try m.update(.{ .wall_id = host, .start = .{ 0, 0.6 }, .end = .{ 10, 0.6 }, .joints = .keep });
    try t.expectEqualSlices(u64, &.{good}, result.changed);
    try t.expectEqualSlices(u64, &.{blocked}, result.left_behind);
    try t.expectEqualSlices(u64, &.{blocked}, result.parted_from);
    try expectY(&m.g, good, 0.7, 5, &.{host});
    try expectY(&m.g, blocked, 0.1, 5, &.{});
    try t.expectEqualDeep(before, try m.position(door.opening_id));
    try t.expectEqual(0, try m.g.link(door.window_id, 5));
    _ = try m.overlay.undo();
    try t.expectEqual(blocked, try m.g.link(rel, 6));
    try expectY(&m.g, good, 0.1, 5, &.{host});
}

test "issue #231: height-only keep respects existing custom acute joins" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
    const stem = try m.wall(.{ 3, 0 }, .{ 9, 1 }, 0.2);
    const rel = (try bim.joinWalls(&m.g, .{
        .wall_a_id = host,
        .wall_b_id = stem,
        .mode = .t_butt,
        .min_angle_radians = 0.1,
        .random_bytes = m.bytes(16),
    })).window_id;
    _ = try m.overlay.commit(m.g.base);
    const before = (try bim.recognizeWall(&m.g, stem)).corners();
    const result = try m.update(.{ .wall_id = host, .height = 3.2, .joints = .keep });
    try t.expectEqual(0, result.changed.len);
    try t.expectEqual(0, result.parted_from.len);
    try t.expectEqual(stem, try m.g.link(rel, 6));
    try t.expectEqualDeep(before, (try bim.recognizeWall(&m.g, stem)).corners());
}

test "issue #231: sliding a stem onto a sibling rejects the move atomically" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
    const a = try m.wall(.{ 2, 0 }, .{ 2, 5 }, 0.2);
    const b = try m.wall(.{ 4, 0 }, .{ 4, 5 }, 0.2);
    _ = try m.join(host, a, .t_butt);
    _ = try m.join(host, b, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    const revision = m.overlay.revision;
    try t.expectError(error.AmbiguousWallJunction, m.update(.{ .wall_id = a, .start = .{ 4, 0.1 }, .end = .{ 4, 5 }, .joints = .keep }));
    try t.expectEqual(revision, m.overlay.revision);
    try t.expectEqual(2.0, (try bim.recognizeWall(&m.g, a)).start_local[0]);
    try expectY(&m.g, host, 0, 0, &.{ a, b });

    // The same footprint at disjoint elevations does not collide.
    _ = try m.update(.{ .wall_id = a, .height = 1, .joints = .keep });
    _ = try m.update(.{ .wall_id = b, .height = 1, .base_z = 2, .joints = .keep });
    const placed = try m.update(.{ .wall_id = a, .start = .{ 4, 0.1 }, .end = .{ 4, 5 }, .joints = .keep });
    try t.expectEqual(0, placed.parted_from.len);
    try t.expectEqual(4.0, (try bim.recognizeWall(&m.g, a)).start_local[0]);
    try expectY(&m.g, host, 0, 0, &.{ a, b });
}

test "issue #231: an unspecified connection end is reported without inferring a trim from contact" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 9, 0 }, 0.2);
    const stem = try m.wall(.{ 2, 0 }, .{ 2, 5 }, 0.2);
    const rel = try m.join(host, stem, .t_butt);
    try m.g.set(rel, 9, .{ .enumeration = "NOTDEFINED" });
    _ = try m.overlay.commit(m.g.base);
    const result = try m.update(.{ .wall_id = host, .start = .{ 0, 1 }, .end = .{ 9, 1 }, .joints = .keep });
    try t.expectEqual(0, result.changed.len);
    try t.expectEqualSlices(u64, &.{stem}, result.left_behind);
    try expectY(&m.g, stem, 0.1, 5, &.{});
    _ = try m.overlay.undo();
    try t.expectEqualSlices(u64, &.{stem}, (try m.update(.{ .wall_id = host, .joints = .part })).parted_from);
}

test "issue #231: final skew followers respect clearance and elevation in either join order" {
    for ([_]bool{ false, true }) |reverse| {
        var m: Model = undefined;
        try m.init();
        defer m.deinit();
        const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
        const a = try m.wall(.{ 4, 0 }, .{ 0, 4 }, 0.2);
        const b = try m.wall(.{ 6, 0 }, .{ 10, 4 }, 0.2);
        _ = try m.join(host, if (reverse) b else a, .t_butt);
        _ = try m.join(host, if (reverse) a else b, .t_butt);
        _ = try m.overlay.commit(m.g.base);
        const safe = try m.update(.{ .wall_id = host, .start = .{ 0, -0.9 }, .end = .{ 10, -0.9 }, .joints = .keep });
        try t.expectEqualSlices(u64, &.{ a, b }, safe.changed);
        try t.expectEqual(0, safe.parted_from.len);
        _ = try m.overlay.undo();
        const revision = m.overlay.revision;
        const cursor = m.overlay.cursor;
        const history = m.overlay.history.items.len;
        const before = try writer.buffered(t.allocator, m.g.base, &m.overlay);
        defer t.allocator.free(before.bytes);
        const move: bim.WallUpdate = .{ .wall_id = host, .start = .{ 0, -1.1 }, .end = .{ 10, -1.1 }, .joints = .keep };
        try t.expectError(error.AmbiguousWallJunction, m.update(move));
        try t.expect(m.overlay.pending == null);
        try t.expectEqual(revision, m.overlay.revision);
        try t.expectEqual(cursor, m.overlay.cursor);
        try t.expectEqual(history, m.overlay.history.items.len);
        const after = try writer.buffered(t.allocator, m.g.base, &m.overlay);
        defer t.allocator.free(after.bytes);
        try t.expectEqualStrings(before.bytes, after.bytes);
        _ = try m.overlay.redo();
        _ = try m.overlay.undo();
        _ = try m.update(.{ .wall_id = a, .height = 1, .joints = .keep });
        _ = try m.update(.{ .wall_id = b, .base_z = 1, .height = 2, .joints = .keep });
        const separated = try m.update(move);
        try t.expectEqualSlices(u64, &.{ a, b }, separated.changed);
        try t.expectEqual(0, separated.parted_from.len);
    }
}

fn addClearance(m: *Model, b: u64) !void {
    const common = @import("bim_common.zig");
    const shape = try m.g.link(b, 6);
    const reps = try m.g.refs(shape, 2);
    const items = try m.g.a.alloc(ctx.Value, reps.len + 1);
    for (reps, 0..) |rep, k| items[k] = ctx.ref(rep);
    const solid = try common.box(&m.g, .{ 0, 0.5, 0 }, 0.9, 1, 2.1);
    const context = try ctx.resolve(&m.g, m.storey);
    items[reps.len] = try common.shape(&m.g, 0, context.body_context, "Clearance", "SweptSolid", &.{ctx.ref(solid)});
    try m.g.set(shape, 2, ctx.list(items));
}

test "issue #231: vertical keep reports unreadable neighbours without rewriting their geometry" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 10, 0 }, 0.2);
    const a = try m.wall(.{ 4, 0 }, .{ 0, 4 }, 0.2);
    const b = try m.wall(.{ 6, 0 }, .{ 10, 4 }, 0.2);
    const ra = try m.join(host, a, .t_butt);
    const rb = try m.join(host, b, .t_butt);
    try addClearance(&m, b);
    _ = try m.overlay.commit(m.g.base);
    const shape = try m.g.link(b, 6);
    const reps = try m.g.refs(shape, 2);
    const placement = try m.g.link(b, 5);
    const legacy = try m.update(.{ .wall_id = host, .base_z = 5 });
    try t.expectEqualSlices(u64, &.{a}, legacy.parted_from);
    try t.expectEqual(b, try m.g.link(rb, 6));
    _ = try m.overlay.undo();
    const result = try m.update(.{ .wall_id = host, .base_z = 5, .joints = .keep });
    try t.expectEqualSlices(u64, &.{ a, b }, result.left_behind);
    try t.expectEqualSlices(u64, &.{ a, b }, result.parted_from);
    try t.expectEqual(0, result.changed.len);
    try t.expect(m.g.lookup(ra) == null and m.g.lookup(rb) == null);
    try t.expectEqual(placement, try m.g.link(b, 5));
    try t.expectEqual(shape, try m.g.link(b, 6));
    try t.expectEqualSlices(u64, reps, try m.g.refs(shape, 2));
    _ = try m.overlay.undo();
    try t.expectEqual(b, try m.g.link(rb, 6));
}

test "issue #231: part refuses an unreadable mitre with a Clearance representation atomically" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const a = try m.wall(.{ 0, 0 }, .{ 5, 0 }, 0.2);
    const b = try m.wall(.{ 5, 0 }, .{ 5, 4 }, 0.2);
    const rel = try m.join(a, b, .l_miter);
    _ = try m.overlay.commit(m.g.base);
    const control = try m.update(.{ .wall_id = a, .joints = .part });
    try t.expectEqualSlices(u64, &.{b}, control.changed);
    try t.expectEqual(0.0, (try bim.recognizeWallDetails(&m.g, b)).start_skew);
    _ = try m.overlay.undo();

    try m.overlay.begin();
    try addClearance(&m, b);
    _ = try m.overlay.commit(m.g.base);
    const revision = m.overlay.revision;
    const before = try writer.buffered(t.allocator, m.g.base, &m.overlay);
    defer t.allocator.free(before.bytes);
    try t.expectError(error.UnsupportedBody, m.update(.{ .wall_id = a, .joints = .part }));
    try t.expect(m.overlay.pending == null);
    try t.expectEqual(revision, m.overlay.revision);
    try t.expectEqual(b, try m.g.link(rel, 6));
    const after = try writer.buffered(t.allocator, m.g.base, &m.overlay);
    defer t.allocator.free(after.bytes);
    try t.expectEqualStrings(before.bytes, after.bytes);
    const legacy = try m.update(.{ .wall_id = a, .height = 3.2 });
    try t.expectEqual(0, legacy.parted_from.len);
    try t.expectEqual(b, try m.g.link(rel, 6));
}

test "issue #231: failed keep rolls back staged wall geometry, joint and revision" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 5, 0 }, 0.3);
    const corner = try m.wall(.{ 5, 0 }, .{ 5, 4 }, 0.3);
    const stem = try m.wall(.{ 4.65, 0 }, .{ 4.65, 3 }, 0.3);
    _ = try m.join(host, corner, .l_miter);
    _ = try m.join(host, stem, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    const revision = m.overlay.revision;
    const before = try writer.buffered(t.allocator, m.g.base, &m.overlay);
    defer t.allocator.free(before.bytes);
    try t.expectError(error.AmbiguousWallJunction, m.update(.{ .wall_id = stem, .thickness = 1, .joints = .keep }));
    try t.expect(m.overlay.pending == null);
    try t.expectEqual(revision, m.overlay.revision);
    const after = try writer.buffered(t.allocator, m.g.base, &m.overlay);
    defer t.allocator.free(after.bytes);
    try t.expectEqualStrings(before.bytes, after.bytes);
    try expectY(&m.g, stem, 0.15, 3, &.{host});
}

test "issue #231: mitre and butt retain their cut after reopening, translating and thickening" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const a = try m.wall(.{ 0, 0 }, .{ 6, 0 }, 0.2);
    const left = try m.wall(.{ 0, 0 }, .{ 0, 4 }, 0.2);
    const right = try m.wall(.{ 6, 0 }, .{ 6, 4 }, 0.2);
    const l = try m.join(a, left, .l_miter);
    const r = try m.join(a, right, .l_butt);
    _ = try m.overlay.commit(m.g.base);
    const saved = try writer.buffered(t.allocator, m.g.base, &m.overlay);
    const schema = @import("../schema/metadata.zig").Schema.ifc4;
    const Lookup = struct {
        fn index(_: *const anyopaque, name: []const u8) ?u16 {
            return schema.entityIndex(name);
        }
        fn nameOf(_: *const anyopaque, id: u16) []const u8 {
            return schema.entityName(id);
        }
    };
    var reopened = try records.RecordStore.initEditable(t.allocator, saved.bytes, .{
        .context = &schema,
        .entityIndex = Lookup.index,
        .entityName = Lookup.nameOf,
        .entityCount = schema.entityCount(),
    }, null);
    defer reopened.deinit();
    var o = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
    defer o.deinit();
    const g: ctx.Graph = .{ .o = &o, .base = .{ .store = &reopened, .schema = .ifc4 }, .a = m.g.a };
    try o.begin();
    const result = try bim.updateWall(&g, .{ .wall_id = a, .start = .{ 0, -1 }, .end = .{ 6, -1 }, .thickness = 0.4, .joints = .keep });
    _ = try o.commit(g.base);
    try t.expectEqualSlices(u64, &.{ left, right }, result.changed);
    try expectY(&g, left, -1, 4, &.{a});
    try expectY(&g, right, -0.8, 4, &.{a});
    try t.expectEqual(left, try g.link(l, 6));
    try t.expectEqual(right, try g.link(r, 6));
    try t.expectApproxEqAbs(0.2, @abs((try bim.recognizeWallDetails(&g, left)).start_skew), 1e-9);
    try t.expectApproxEqAbs(0.0, (try bim.recognizeWallDetails(&g, right)).start_skew, 1e-9);
}

test "issue #231: wall turns between opposing stems and the edited stem can move along its host" {
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 8, 0 }, 0.2);
    const north = try m.wall(.{ 4, 0 }, .{ 4, 4 }, 0.2);
    const south = try m.wall(.{ 4, -4 }, .{ 4, 0 }, 0.2);
    _ = try m.join(host, north, .t_butt);
    _ = try m.join(host, south, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    const turn = try m.update(.{ .wall_id = host, .end = .{ 8, 0.8 }, .joints = .keep });
    try t.expectEqualSlices(u64, &.{ north, south }, turn.changed);
    const half = 0.1 * @sqrt(1.01);
    try expectY(&m.g, north, 0.4 + half, 4, &.{host});
    try expectY(&m.g, south, -4, 0.4 - half, &.{host});
    const slide = try m.update(.{ .wall_id = north, .start = .{ 5, 0.5 }, .end = .{ 5, 4 }, .joints = .keep });
    try t.expectEqual(0, slide.changed.len);
    try expectY(&m.g, north, 0.5 + half, 4, &.{host});
    try expectY(&m.g, host, 0, 0.8, &.{ north, south });
}

test "issue #231: update_wall ABI keeps legacy tuple and exposes diagnostics with seventh field" {
    const request = @import("bim_request.zig");
    const value = @import("value.zig");
    var m: Model = undefined;
    try m.init();
    defer m.deinit();
    const host = try m.wall(.{ 0, 0 }, .{ 8, 0 }, 0.2);
    const stem = try m.wall(.{ 4, 0 }, .{ 4, 4 }, 0.2);
    _ = try m.join(host, stem, .t_butt);
    _ = try m.overlay.commit(m.g.base);
    const args = [_]value.Value{ ctx.ref(host), .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "part" } };
    for ([_]usize{ 6, 7 }) |n| {
        const encoded = try value.encode(m.g.a, ctx.list(&.{ .{ .integer = 3 }, ctx.list(args[0..n]) }));
        try m.overlay.begin();
        const bytes = try request.run(&m.g, encoded, true);
        _ = try m.overlay.commit(m.g.base);
        var decoded = try value.decodeBorrowed(m.g.a, bytes);
        defer decoded.deinit();
        const tuple = decoded.value.list;
        try t.expectEqual(@as(usize, if (n == 6) 3 else 6), tuple.len);
        try t.expectEqual(host, tuple[0].ref);
        if (n == 7) try t.expectEqual(stem, tuple[5].list[0].ref);
    }
}
