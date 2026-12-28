const std = @import("std");
const t = std.testing;
const c = @import("bim_common.zig");
const ctx = @import("authoring_context.zig");
const site = @import("bim_site.zig");
const shell = @import("bim_shell.zig");
const wall = @import("bim_wall.zig");
const move = @import("bim_move_to_storey.zig");
const edit = c.deps.construct.edit;
const authoring = c.deps.authoring;
const ref = ctx.ref;
const rel = "IFCRELCONTAINEDINSPATIALSTRUCTURE";
const outline = [_]c.XY{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 2 }, .{ 0, 2 } };

fn seed(n: u8) [112]u8 {
    var bytes: [112]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = if (i % 16 == 0) n else @intCast(i);
    return bytes;
}

const House = struct {
    store: @import("../parser/record_store.zig").RecordStore,
    o: edit.EditOverlay,
    arena: std.heap.ArenaAllocator,
    g: ctx.Graph,
    first: u64,
    second: u64,

    fn init(h: *House, schema: @import("../schema/metadata.zig").Schema, prefix: ?[]const u8, scale: f64) !void {
        h.store = try authoring.emptyStore(t.allocator, schema);
        h.o = edit.EditOverlay.init(t.allocator, 0);
        h.arena = std.heap.ArenaAllocator.init(t.allocator);
        errdefer h.deinit();
        h.g = .{ .base = .{ .schema = schema, .store = &h.store }, .o = &h.o, .a = h.arena.allocator() };
        try h.o.begin();
        const boot = try authoring.bootstrap(&h.o, h.g.base, .{
            .project_name = "House",
            .length_prefix = prefix,
            .spatial = .{ .site = "S", .building = "B", .storey = "Floor 0" },
            .owner = if (schema == .ifc2x3) .{ .person = "A", .organization = "B", .application = "Test", .application_identifier = "T", .application_version = "1", .timestamp = 0 } else null,
        }, &seed(1));
        h.first = (try site.createStorey(&h.g, .{ .building_id = boot.building, .name = "Floor 1", .elevation = 3 * scale, .random_bytes = &seed(2) })).id;
        h.second = (try site.createStorey(&h.g, .{ .building_id = boot.building, .name = "Floor 2", .elevation = 6 * scale, .random_bytes = &seed(3) })).id;
        try h.commit();
    }
    fn deinit(h: *House) void {
        h.arena.deinit();
        h.o.deinit();
        h.store.deinit();
    }
    fn commit(h: *House) !void {
        _ = try h.o.commit(h.g.base);
    }
    fn slab(h: *House, storey: u64, z: f64, n: u8) !u64 {
        return (try shell.createSlab(&h.g, .{ .storey_id = storey, .name = "Cover", .outline = &outline, .base_z = z, .thickness = 0.2, .random_bytes = &seed(n) })).id;
    }
    fn segment(h: *House, a: c.XY, b: c.XY, n: u8) !u64 {
        return (try wall.createStraightWall(&h.g, .{ .storey_id = h.first, .name = "Wall", .start = a, .end = b, .height = 3, .base_z = 0, .thickness = 0.2, .random_bytes = &seed(n) })).wall_id;
    }
    fn join(h: *House, a: u64, b: u64, n: u8) !u64 {
        return (try wall.joinWalls(&h.g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = &seed(n) })).window_id;
    }
    fn saved(h: *House) ![]const u8 {
        return (try @import("writer.zig").buffered(h.g.a, h.g.base, &h.o)).bytes;
    }
    fn world(h: *House, id: u64) !ctx.Transform {
        return h.g.transform(try h.g.link(id, 5), 0);
    }
    fn elevation(h: *House, storey: u64, z: f64) !void {
        try h.o.begin();
        _ = try site.updateStorey(&h.g, .{ .storey_id = storey, .elevation = z });
        try h.commit();
    }
    fn expectHome(h: *House, id: u64, storey: u64) !void {
        try t.expectEqual(storey, try h.g.parent(id, rel, 4, 5));
        for (try h.g.scanRows(0, 0, &.{rel})) |r| try t.expect((try h.g.refs(r, 4)).len > 0);
    }
    fn reject(h: *House, ids: []const u64, err: anyerror) !void {
        const rev = h.o.revision;
        try h.o.begin();
        try t.expectError(err, move.moveToStorey(&h.g, .{ .ids = ids, .storey_id = h.second, .random_bytes = &seed(10) }));
        try t.expect(h.o.pending == null);
        try t.expectEqual(rev, h.o.revision);
    }
};

fn expectFrame(before: ctx.Transform, dz: f64, after: ctx.Transform) !void {
    for (0..3) |i| {
        try t.expectApproxEqAbs(before.origin[i] + (if (i == 2) dz else 0), after.origin[i], 1e-9);
        for (0..3) |j| try t.expectApproxEqAbs(before.axes[i][j], after.axes[i][j], 1e-9);
    }
}

fn expectShift(before: ctx.Transform, by: ctx.Vec3, after: ctx.Transform) !void {
    var translated = before;
    for (&translated.origin, by) |*v, d| v.* += d;
    try expectFrame(translated, 0, after);
}

test "moveElements #231 ABI preserves internal mitre, parts only boundary paths and moves the whole host once" {
    const request = @import("bim_request.zig");
    const encode = c.deps.value.encode;
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = try h.segment(.{ 0, 0 }, .{ 6, 0 }, 4);
    const b = try h.segment(.{ 6, 0 }, .{ 6, 4 }, 5);
    const left = try h.segment(.{ 2, 0 }, .{ 2, 4 }, 6);
    const top = try h.segment(.{ 0, 4 }, .{ 8, 4 }, 7);
    const corner = try h.join(a, b, 8);
    const tee = try h.join(a, left, 9);
    const end = try h.join(top, b, 10);
    const outside = try h.join(top, left, 11);
    const door = try wall.placeHostedDoor(g, .{ .wall_id = a, .offset_along_wall = 3, .width = 0.9, .height = 2, .frame_width = 0.05, .frame_depth = 0.08, .name = "D", .random_bytes = &seed(12) });
    _ = try c.changePlacement(g, door.window_id, 0, try c.axisFull(g, try h.world(door.window_id)), false);
    try h.commit();
    const before = try h.saved();
    const revision = h.o.revision;
    const products = [_]u64{ a, b, door.opening_id, door.window_id, left, top };
    var frames: [products.len]ctx.Transform = undefined;
    var shapes: [products.len]u64 = undefined;
    for (products, &frames, &shapes) |id, *frame, *shape| {
        frame.* = try h.world(id);
        shape.* = try g.link(id, 6);
    }
    const original = try relationText(g, corner);
    const ids = ctx.list(&.{ ref(b), ref(a) });
    const by = ctx.list(&.{ ctx.real(1), ctx.real(-2), ctx.real(0.5) });
    const wire = try encode(g.a, ctx.list(&.{ .{ .integer = 27 }, ctx.list(&.{ ids, by }) }));
    const report = ctx.list(&.{ ctx.list(&.{ ref(tee), ref(a), ref(left) }), ctx.list(&.{ ref(end), ref(b), ref(top) }) });
    try h.o.begin();
    try t.expectEqualStrings("move_elements", request.command_names[26]);
    try t.expectEqualSlices(u8, try encode(g.a, ctx.list(&.{ ids, report })), try request.run(g, wire, true));
    try h.commit();
    try t.expectEqual(revision + 1, h.o.revision);
    try t.expectEqualStrings(original, try relationText(g, corner));
    try t.expect(g.lookup(tee) == null and g.lookup(end) == null and g.lookup(outside) != null);
    try t.expectEqualSlices(u64, &.{b}, (try wall.recognizeWallDetails(g, a)).connected_wall_ids);
    try t.expectEqualSlices(u64, &.{left}, (try wall.recognizeWallDetails(g, top)).connected_wall_ids);
    try t.expectEqual(a, (try wall.recognizeHostedDoor(g, door.window_id)).wall_id);
    for (products, frames, shapes, 0..) |id, frame, shape, i| {
        try expectShift(frame, if (i < 4) .{ 1, -2, 0.5 } else .{ 0, 0, 0 }, try h.world(id));
        try t.expectEqual(shape, try g.link(id, 6));
        if (id != door.opening_id) try h.expectHome(id, h.first);
    }
    const after = try h.saved();
    _ = try h.o.undo();
    try t.expectEqualStrings(before, try h.saved());
    _ = try h.o.redo();
    try t.expectEqualStrings(after, try h.saved());

    const reopened = try @import("pin_test.zig").Model.open(t.allocator, after, 1);
    defer reopened.deinit();
    const fresh: ctx.Graph = .{ .base = reopened.base(), .o = &reopened.overlay, .a = g.a };
    try t.expectEqualStrings(original, std.mem.trimEnd(u8, try relationText(&fresh, corner), "\r\n"));
    try t.expect(fresh.lookup(tee) == null and fresh.lookup(end) == null and fresh.lookup(outside) != null);
    try t.expectEqual(a, (try wall.recognizeHostedDoor(&fresh, door.window_id)).wall_id);
    for (products) |id| try expectFrame(try h.world(id), 0, try fresh.transform(try fresh.link(id, 5), 0));
}

fn relationText(g: *const ctx.Graph, id: u64) ![]const u8 {
    return g.a.dupe(u8, try c.deps.properties.record(g.o.?, g.base, id));
}

test "moveElements #231 world delta under rotated parents, shared placements and nested selected roots" {
    for ([_]@import("../schema/metadata.zig").Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 }) |schema| {
        var h: House = undefined;
        try h.init(schema, "MILLI", 1000);
        defer h.deinit();
        const g = &h.g;
        try h.o.begin();
        try g.set(try g.link(h.first, 5), 1, ref(try c.axis3(g, .{ 200, 400, 3000 }, .{ 3, 4, 0 })));
        const a = try h.slab(h.first, 10, 4);
        const b = try h.slab(h.first, 20, 5);
        const other = try h.slab(h.first, 30, 6);
        const at = try g.link(a, 5);
        if (schema != .ifc2x3) try g.set(try g.link(b, 5), 0, ref(at));
        const shared = try h.slab(h.second, 30, 7);
        try g.set(other, 5, ref(try g.link(shared, 5)));
        try h.commit();
        const first = try h.world(a);
        const second = try h.world(b);
        const stationary = try h.world(other);
        const by: ctx.Vec3 = .{ 1000, 150, -230 };
        try h.o.begin();
        const result = try move.moveElements(g, .{ .ids = &.{ a, b, shared }, .by = by });
        try h.commit();
        try t.expectEqual(0, result.parted.len);
        try expectShift(first, by, try h.world(a));
        try expectShift(second, by, try h.world(b));
        try expectShift(stationary, by, try h.world(shared));
        try expectFrame(stationary, 0, try h.world(other));
        try h.expectHome(a, h.first);
    }
}

test "moveElements #231 no-op and late placement failure keep boundary joins and the whole revision" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = try h.segment(.{ 0, 0 }, .{ 6, 0 }, 4);
    const b = try h.segment(.{ 6, 0 }, .{ 6, 4 }, 5);
    const corner = try h.join(a, b, 6);
    const bad = try h.slab(h.first, 0.3, 7);
    const at = try g.link(bad, 5);
    try g.set(at, 0, ref(at));
    try h.commit();
    const before = try h.saved();
    const rev = h.o.revision;
    try h.o.begin();
    const noop = try move.moveElements(g, .{ .ids = &.{a}, .by = .{ 0, 0, 0 } });
    try t.expectEqual(0, noop.parted.len);
    try t.expectEqual(0, h.o.pending.?.changes.items.len);
    try h.commit();
    try t.expectEqual(rev, h.o.revision);
    try t.expectEqualStrings(before, try h.saved());
    try h.o.begin();
    try t.expectError(error.InvalidColumns, move.moveElements(g, .{ .ids = &.{}, .by = .{ 1, 0, 0 } }));
    try h.o.begin();
    try t.expectError(error.MissingEntity, move.moveElements(g, .{ .ids = &.{ a, 999999 }, .by = .{ 1, 0, 0 } }));
    try h.o.begin();
    try t.expectError(error.InvalidColumns, move.moveElements(g, .{ .ids = &.{ a, a }, .by = .{ 1, 0, 0 } }));
    try h.o.begin();
    try t.expectError(error.NonFiniteReal, move.moveElements(g, .{ .ids = &.{a}, .by = .{ 1, std.math.inf(f64), 0 } }));
    try h.o.begin();
    try t.expectError(error.UnsupportedPlacement, move.moveElements(g, .{ .ids = &.{ a, bad }, .by = .{ 1, 0, 0 } }));
    try t.expect(h.o.pending == null and g.lookup(corner) != null);
    try t.expectEqual(rev, h.o.revision);
    try t.expectEqualStrings(before, try h.saved());
}

test "moveElements #231 includes owned parts in the join selection and ignores unrelated connections" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = try h.segment(.{ 0, 0 }, .{ 6, 0 }, 4);
    const b = try h.segment(.{ 6, 0 }, .{ 6, 4 }, 5);
    const corner = try h.join(a, b, 6);
    const at = try c.local(g, try g.link(h.first, 5), .{ 2, 3, 1 }, .{ 0, 1, 0 });
    const whole = try c.createProduct(g, "IFCELEMENTASSEMBLY", c.gid(&seed(7), 0), 0, "Core", at, 0, &.{ .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    const old_home = (try g.related(a, rel))[0];
    try h.o.delete(g.base, try c.deps.properties.rowFor(&h.o, g.base, old_home));
    try c.group(g, false, &seed(7), 1, 0, h.first, whole);
    try c.group(g, true, &seed(7), 2, 0, whole, a);
    const x = try h.slab(h.first, 0, 8);
    const y = try h.slab(h.first, 2, 9);
    const unrelated = try g.create("IFCRELCONNECTSELEMENTS", &.{ ctx.str(&c.gid(&seed(10), 0)), .omitted, .omitted, .omitted, .omitted, ref(x), ref(y) });
    try h.commit();
    const before = try h.world(a);
    const by: ctx.Vec3 = .{ 1, 2, 0 };
    try h.o.begin();
    try t.expectError(error.AmbiguousParent, move.moveElements(g, .{ .ids = &.{a}, .by = by }));
    try h.o.begin();
    const result = try move.moveElements(g, .{ .ids = &.{ whole, b }, .by = by });
    try h.commit();
    try t.expectEqual(0, result.parted.len);
    try t.expect(g.lookup(corner) != null and g.lookup(unrelated) != null);
    try expectShift(before, by, try h.world(a));
}

fn rejectGroupPlacement(h: *House, ids: []const u64) !void {
    const revision = h.o.revision;
    const before = try h.saved();
    try h.o.begin();
    try t.expectError(error.UnsupportedPlacement, move.moveElements(&h.g, .{ .ids = ids, .by = .{ 1, 2, 3 } }));
    try t.expect(h.o.pending == null);
    try t.expectEqual(revision, h.o.revision);
    try t.expectEqualStrings(before, try h.saved());
}

test "moveElements #231 refuses unsafe IFC2X3 forks even when another selected root pins the parent" {
    var h: House = undefined;
    try h.init(.ifc2x3, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const parent = try h.slab(h.first, 1, 4);
    const child = try h.slab(h.first, 2, 5);
    const at = try g.link(parent, 5);
    try g.set(try g.link(child, 5), 0, ref(at));
    try h.commit();
    try rejectGroupPlacement(&h, &.{parent});
    try rejectGroupPlacement(&h, &.{ parent, child });
    try rejectGroupPlacement(&h, &.{ child, parent });
    try t.expectEqualSlices(u64, &.{parent}, try g.related(at, "IFCPRODUCT"));
}

test "moveElements #231 refuses 2D member and ancestor after staging a crossing path deletion" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = try h.segment(.{ 0, 0 }, .{ 6, 0 }, 4);
    const b = try h.segment(.{ 6, 0 }, .{ 6, 4 }, 5);
    const corner = try h.join(a, b, 6);
    const bad = try h.slab(h.second, 0, 7);
    try h.commit();
    for ([_]u64{ bad, h.second }) |id| {
        try h.o.begin();
        const axis = try g.create("IFCAXIS2PLACEMENT2D", &.{ ref(try c.point(g, &.{ 7, 3 })), .omitted });
        try g.set(try g.link(id, 5), 1, ref(axis));
        try h.commit();
        try rejectGroupPlacement(&h, &.{ a, bad });
        try t.expect(g.lookup(corner) != null);
        _ = try h.o.undo();
    }
}

test "moveElements #231 saves both boundary mitre cuts without moving the outside wall" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = try h.segment(.{ 0, 0 }, .{ 6, 0 }, 4);
    const b = try h.segment(.{ 6, 0 }, .{ 6, 4 }, 5);
    const outside = try h.segment(.{ 6, 4 }, .{ 1, 4 }, 6);
    const inside = try h.join(a, b, 7);
    const boundary = try h.join(b, outside, 8);
    try h.commit();
    const end = (try wall.recognizeWallDetails(g, b)).end_skew;
    const start = (try wall.recognizeWallDetails(g, outside)).start_skew;
    try t.expect(@abs(end) > 0.01 and @abs(start) > 0.01);
    const stationary = try h.world(outside);
    try h.o.begin();
    const result = try move.moveElements(g, .{ .ids = &.{ a, b }, .by = .{ 1, 2, 0 } });
    try h.commit();
    try t.expectEqual(1, result.parted.len);
    try t.expectEqual(move.Boundary{ .relation_id = boundary, .moved_id = b, .outside_id = outside }, result.parted[0]);
    const reopened = try @import("pin_test.zig").Model.open(t.allocator, try h.saved(), 1);
    defer reopened.deinit();
    const fresh: ctx.Graph = .{ .base = reopened.base(), .o = &reopened.overlay, .a = g.a };
    try t.expect(fresh.lookup(boundary) == null and fresh.lookup(inside) != null);
    try t.expectEqual(end, (try wall.recognizeWallDetails(&fresh, b)).end_skew);
    try t.expectEqual(start, (try wall.recognizeWallDetails(&fresh, outside)).start_skew);
    try expectFrame(stationary, 0, try fresh.transform(try fresh.link(outside, 5), 0));
}

test "moveElements #231 tilted world basis and independently placed part on a far translated site" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const first = try g.link(h.first, 5);
    const second = try g.link(h.second, 5);
    const building = try g.link(first, 0);
    const site_frame = try setYaw(g, try g.link(building, 0), .{ 1e7, -2e7, -48 }, 0.18);
    const building_frame = site_frame.compose(try setYaw(g, building, .{ 9, 14, 18 }, 0.7));
    const tilted = try c.axisFull(g, .{ .origin = .{ 47.65, 92.11, 3 }, .axes = .{ .{ 1, 0, 0 }, .{ 0, 0.8, 0.6 }, .{ 0, -0.6, 0.8 } } });
    try g.set(first, 1, ref(tilted));
    const frame = building_frame.compose(try g.axis(tilted));
    const other = building_frame.compose(try setYaw(g, second, .{ -5, 8, 6 }, -0.58));
    const at = try c.local(g, first, .{ 2, 3, 1 }, .{ 3, 4, 0 });
    const whole = try c.createProduct(g, "IFCELEMENTASSEMBLY", c.gid(&seed(4), 0), 0, "Core", at, 0, &.{ .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    try c.group(g, false, &seed(4), 1, 0, h.first, whole);
    const detached = try c.local(g, second, .{ 1, 2, 0.4 }, null);
    const part = try c.createProduct(g, "IFCPLATE", c.gid(&seed(5), 0), 0, "Part", detached, 0, &.{ .omitted, .omitted });
    try c.group(g, true, &seed(5), 1, 0, whole, part);
    try h.commit();
    const root = frame.compose(try g.relativePlacement(at, first));
    const child = other.compose(try g.relativePlacement(detached, second));
    const by: ctx.Vec3 = .{ 1000, -33, 245 };
    try h.o.begin();
    _ = try move.moveElements(g, .{ .ids = &.{whole}, .by = by });
    try h.commit();
    const reopened = try @import("pin_test.zig").Model.open(t.allocator, try h.saved(), 1);
    defer reopened.deinit();
    const fresh: ctx.Graph = .{ .base = reopened.base(), .o = &reopened.overlay, .a = g.a };
    const moved_at = try fresh.link(whole, 5);
    const moved = frame.compose(try fresh.relativePlacement(moved_at, first));
    const relative = try fresh.relativePlacement(try fresh.link(part, 5), moved_at);
    try expectShift(root, by, moved);
    for (root.axes, 0..) |axis, i| {
        var expected: f64 = 0;
        for (axis, child.origin, root.origin) |v, p, q| expected += v * (p - q);
        try t.expectApproxEqAbs(expected, relative.origin[i], 1e-10);
    }
    try expectShift(child, by, moved.compose(relative));
}

test "moveToStorey #226 shaft cover retains height, identity and slab editability across undo and later storey edits" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const id = try h.slab(h.first, 0.9, 4);
    try h.commit();
    const guid = (try c.readLabel(g, id, 0)).?;
    const before = try h.world(id);
    try t.expectApproxEqAbs(3.9, before.origin[2], 1e-9);
    try h.o.begin();
    _ = try move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.second, .keep = .height, .random_bytes = &seed(5) });
    try h.commit();
    try expectFrame(before, 3, try h.world(id));
    try h.expectHome(id, h.second);
    try t.expectEqualStrings(guid, (try c.readLabel(g, id, 0)).?);
    try t.expectEqual(try g.link(h.second, 5), try g.link(try g.link(id, 5), 0));
    _ = try h.o.undo();
    try h.expectHome(id, h.first);
    try expectFrame(before, 0, try h.world(id));
    _ = try h.o.redo();
    try h.o.begin();
    _ = try shell.updateSlab(g, .{ .slab_id = id, .base_z = 1 });
    try h.commit();
    try h.elevation(h.first, -2);
    try t.expectApproxEqAbs(7, (try h.world(id)).origin[2], 1e-9);
    try h.elevation(h.second, 8);
    try t.expectApproxEqAbs(9, (try h.world(id)).origin[2], 1e-9);
}

test "moveToStorey #226 rotated storeys, millimetres, shared placement and split containment" {
    for ([_]@import("../schema/metadata.zig").Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 }) |schema| {
        var h: House = undefined;
        try h.init(schema, "MILLI", 1000);
        defer h.deinit();
        const g = &h.g;
        try h.o.begin();
        try g.set(try g.link(h.first, 5), 1, ref(try c.axis3(g, .{ 200, 400, 3000 }, .{ 3, 4, 0 })));
        try g.set(try g.link(h.second, 5), 1, ref(try c.axis3(g, .{ -90, 30, 6000 }, .{ 0, -1, 0 })));
        const id = try h.slab(h.first, 900, 4);
        const shared = try g.link(id, 5);
        const other = try c.createProduct(g, "IFCSLAB", c.gid(&seed(5), 0), try g.link(id, 1), "Stay", shared, 0, &.{ .omitted, .{ .enumeration = "FLOOR" } });
        const source = (try g.related(id, rel))[0];
        try g.set(source, 4, ctx.list(&.{ ref(id), ref(other) }));
        try h.commit();
        const before = try h.world(id);
        try h.o.begin();
        try t.expectError(error.InsufficientEntropy, move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.second, .random_bytes = &.{} }));
        try h.expectHome(id, h.first);
        try h.o.begin();
        _ = try move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.second, .random_bytes = &seed(6) });
        try h.commit();
        try h.expectHome(id, h.second);
        try h.expectHome(other, h.first);
        try t.expectEqual(shared, try g.link(other, 5));
        try t.expect(shared != try g.link(id, 5));
        try expectFrame(before, 0, try h.world(id));
        try h.elevation(h.first, 2000);
        try h.elevation(h.second, 7000);
        try expectFrame(before, -1000, try h.world(other));
        try expectFrame(before, 1000, try h.world(id));
        try h.o.begin();
        _ = try move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.first, .keep = .height, .random_bytes = &seed(7) });
        try h.commit();
        try expectFrame(before, -4000, try h.world(id));
        try h.expectHome(id, h.first);
        try t.expectEqual(1, (try g.scanRows(0, 0, &.{rel})).len);
    }
}

test "moveToStorey #226 joined walls take openings and independently placed fillings in one revision" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const a = (try wall.createStraightWall(g, .{ .storey_id = h.first, .name = "A", .start = .{ 0, 0 }, .end = .{ 6, 0 }, .height = 3, .base_z = 0, .thickness = 0.2, .random_bytes = &seed(4) })).wall_id;
    const b = (try wall.createStraightWall(g, .{ .storey_id = h.first, .name = "B", .start = .{ 6, 0 }, .end = .{ 6, 4 }, .height = 3, .base_z = 0, .thickness = 0.2, .random_bytes = &seed(5) })).wall_id;
    _ = try wall.joinWalls(g, .{ .wall_a_id = a, .wall_b_id = b, .random_bytes = &seed(6) });
    const door = try wall.placeHostedDoor(g, .{ .wall_id = a, .offset_along_wall = 1, .width = 0.9, .height = 2, .frame_width = 0.05, .frame_depth = 0.08, .name = "D", .random_bytes = &seed(7) });
    const win = try wall.placeHostedWindow(g, .{ .wall_id = b, .offset_along_wall = 1, .sill_height = 1, .width = 1, .height = 1, .frame_width = 0.05, .frame_depth = 0.08, .name = "W", .random_bytes = &seed(8) });
    const before = try h.world(door.window_id);
    _ = try c.changePlacement(g, door.window_id, 0, try c.axisFull(g, before), false);
    const window_before = try h.world(win.window_id);
    try h.commit();
    try h.reject(&.{a}, error.CrossStoreyJoin);
    try h.reject(&.{door.window_id}, error.AmbiguousParent);
    const revision = h.o.revision;
    try h.o.begin();
    _ = try move.moveToStorey(g, .{ .ids = &.{ a, b }, .storey_id = h.second, .keep = .height, .random_bytes = &seed(9) });
    try h.commit();
    try t.expectEqual(revision + 1, h.o.revision);
    for ([_]u64{ a, b, door.window_id, win.window_id }) |id| try h.expectHome(id, h.second);
    try t.expectEqual(0, (try g.related(door.opening_id, rel)).len);
    try t.expectEqual(door.opening_id, (try wall.recognizeHostedDoor(g, door.window_id)).opening_id);
    try t.expectEqual(b, (try wall.recognizeHostedWindow(g, win.window_id)).wall_id);
    try t.expectEqualSlices(u64, &.{b}, (try wall.recognizeWallDetails(g, a)).connected_wall_ids);
    try expectFrame(before, 3, try h.world(door.window_id));
    try expectFrame(window_before, 3, try h.world(win.window_id));
    _ = try h.o.undo();
    try h.expectHome(door.window_id, h.first);
    try t.expectEqual(0, try g.link(try g.link(door.window_id, 5), 0));
    try expectFrame(before, 0, try h.world(door.window_id));
    _ = try h.o.redo();
    try h.elevation(h.first, 1);
    try h.elevation(h.second, 7);
    try expectFrame(before, 4, try h.world(door.window_id));
    try expectFrame(window_before, 4, try h.world(win.window_id));
}

test "moveToStorey #226 forks shared assembly branches and refuses parts, spaces and unsupported connections" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const at = try c.local(g, try g.link(h.first, 5), .{ 2, 3, 1 }, .{ 0, 1, 0 });
    const whole = try c.createProduct(g, "IFCELEMENTASSEMBLY", c.gid(&seed(4), 0), 0, "Machine", at, 0, &.{ .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    try c.group(g, false, &seed(4), 1, 0, h.first, whole);
    const shared = try c.local(g, at, .{ 1, 2, 0.4 }, null);
    const part = try c.createProduct(g, "IFCPLATE", c.gid(&seed(5), 0), 0, "Guard", shared, 0, &.{ .omitted, .omitted });
    try c.group(g, true, &seed(5), 1, 0, whole, part);
    const other = try c.createProduct(g, "IFCPLATE", c.gid(&seed(6), 0), 0, "Other", shared, 0, &.{ .omitted, .omitted });
    try c.group(g, false, &seed(6), 1, 0, h.first, other);
    const space = (try shell.createSpace(g, .{ .storey_id = h.first, .outline = &outline, .height = 3, .name = "Hall", .random_bytes = &seed(7) })).id;
    const cover = try h.slab(h.first, 0.9, 8);
    try h.commit();
    try h.reject(&.{part}, error.AmbiguousParent);
    try h.reject(&.{ whole, space }, error.UnsupportedAuthoringType);
    try h.reject(&.{ whole, whole }, error.InvalidColumns);
    try h.o.begin();
    _ = try g.create("IFCRELCONNECTSELEMENTS", &.{ ctx.str(&c.gid(&seed(9), 0)), .omitted, .omitted, .omitted, .omitted, ref(whole), ref(other) });
    try h.commit();
    try h.reject(&.{whole}, error.UnsupportedBimOperation);
    _ = try h.o.undo();
    const before = try h.world(part);
    try h.o.begin();
    _ = try move.moveToStorey(g, .{ .ids = &.{ whole, cover }, .storey_id = h.second, .keep = .height, .random_bytes = &seed(10) });
    try h.commit();
    try t.expectEqual(whole, try c.parentOf(g, part, true));
    try t.expectEqual(h.second, try c.parentOf(g, part, false));
    try t.expectEqual(0, (try g.related(part, rel)).len);
    try h.expectHome(cover, h.second);
    try h.expectHome(other, h.first);
    try expectFrame(before, 3, try h.world(part));
    try expectFrame(before, 0, try h.world(other));
    try h.elevation(h.first, 2);
    try h.elevation(h.second, 8);
    try expectFrame(before, 5, try h.world(part));
    try expectFrame(before, -1, try h.world(other));
}

test "moveToStorey #226 a bad placement after staging containment rolls back the whole selection" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const good = try h.slab(h.first, 0.9, 4);
    const bad = try h.slab(h.first, 1.2, 5);
    const existing = try h.slab(h.second, 0.3, 6);
    const at = try g.link(bad, 5);
    try g.set(at, 0, ref(at));
    try h.commit();
    const count = h.o.live_count;
    try h.reject(&.{ good, bad }, error.UnsupportedPlacement);
    try t.expectEqual(count, h.o.live_count);
    try h.expectHome(good, h.first);
    try h.expectHome(bad, h.first);
    try h.expectHome(existing, h.second);
    try t.expectApproxEqAbs(3.9, (try h.world(good)).origin[2], 1e-9);
}

test "moveToStorey #226 ABI v1 defaults to place, sees staged rows and returns the requested IDs" {
    const request = @import("bim_request.zig");
    const encode = c.deps.value.encode;
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const id = try h.slab(h.first, 0.9, 4);
    const before = try h.world(id);
    const ids = ctx.list(&.{ref(id)});
    const entropy = seed(5);
    const args = ctx.list(&.{ ids, ref(h.second), .omitted, .{ .binary = .{ .data = entropy[0..16], .bit_length = 128 } } });
    const wire = try encode(g.a, ctx.list(&.{ .{ .integer = 26 }, args }));
    try t.expectEqualStrings("move_to_storey", request.command_names[25]);
    try t.expectEqualSlices(u8, try encode(g.a, ctx.list(&.{ids})), try request.run(g, wire, true));
    try h.commit();
    try h.expectHome(id, h.second);
    try expectFrame(before, 0, try h.world(id));
    _ = try h.o.undo();
    try t.expect(g.lookup(id) == null);
}

fn rejectPlacement(h: *House, id: u64) !void {
    const revision = h.o.revision;
    const at = try h.g.link(id, 5);
    const before = try h.world(id);
    inline for (.{ .place, .height }) |keep| {
        try h.o.begin();
        try t.expectError(error.UnsupportedPlacement, move.moveToStorey(&h.g, .{
            .ids = &.{id},
            .storey_id = h.second,
            .keep = keep,
            .random_bytes = &seed(10),
        }));
        try t.expect(h.o.pending == null);
        try t.expectEqual(revision, h.o.revision);
        try h.expectHome(id, h.first);
        try t.expectEqual(at, try h.g.link(id, 5));
        try expectFrame(before, 0, try h.world(id));
    }
}

test "moveToStorey #226 rejects an IFC2X3 fork which would leave a placement without a product" {
    var h: House = undefined;
    try h.init(.ifc2x3, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const moving = try h.slab(h.first, 0.9, 4);
    const stationary = try h.slab(h.first, 1, 5);
    const original = try g.link(moving, 5);
    try g.set(try g.link(stationary, 5), 0, ref(original));
    try h.commit();
    const before = try h.world(stationary);
    try rejectPlacement(&h, moving);
    try t.expectEqualSlices(u64, &.{moving}, try g.related(original, "IFCPRODUCT"));
    try expectFrame(before, 0, try h.world(stationary));
}

test "moveToStorey #226 rejects a 3D child of a 2D destination in both modes" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const id = try h.slab(h.first, 0.9, 4);
    const axis = try g.create("IFCAXIS2PLACEMENT2D", &.{ ref(try c.point(g, &.{ 7, 3 })), .omitted });
    try g.set(try g.link(h.second, 5), 1, ref(axis));
    try h.commit();
    try rejectPlacement(&h, id);
}

test "moveToStorey #226 height projects world Z into a nearly upright destination" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const id = try h.slab(h.first, 0.9, 4);
    const dest = try g.link(h.second, 5);
    const tilted = try c.axisFull(g, .{ .origin = .{ 0, 0, 3000 }, .axes = .{ .{ 1, 0, 0 }, .{ 0, 1, 9e-10 }, .{ 0, -9e-10, 1 } } });
    try g.set(dest, 1, ref(tilted));
    try h.commit();
    const before = try h.world(id);
    try h.o.begin();
    _ = try move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.second, .keep = .height, .random_bytes = &seed(5) });
    try h.commit();
    try expectFrame(before, 2997, try h.world(id));
}

fn setYaw(g: *const ctx.Graph, at: u64, origin: ctx.Vec3, angle: f64) !ctx.Transform {
    const axis = try c.axis3(g, origin, .{ @cos(angle), @sin(angle), 0 });
    try g.set(at, 1, ref(axis));
    return g.axis(axis);
}

test "moveToStorey #226 rotated storeys on a far translated site retain world coordinates" {
    var h: House = undefined;
    try h.init(.ifc4, null, 1);
    defer h.deinit();
    const g = &h.g;
    try h.o.begin();
    const first = try g.link(h.first, 5);
    const second = try g.link(h.second, 5);
    const building = try g.link(first, 0);
    const site_frame = try setYaw(g, try g.link(building, 0), .{ 1e7, -2e7, -48 }, 0.18);
    const building_frame = site_frame.compose(try setYaw(g, building, .{ 9, 14, 18 }, 0.7));
    const source = building_frame.compose(try setYaw(g, first, .{ 47.65, 92.11, 3 }, 1.01));
    const dest = building_frame.compose(try setYaw(g, second, .{ -5, 8, 6 }, -0.58));
    const id = try h.slab(h.first, 0.9, 4);
    try h.commit();
    const before = source.compose(try g.relativePlacement(try g.link(id, 5), first));
    inline for (.{ .place, .height }) |keep| {
        try h.o.begin();
        _ = try move.moveToStorey(g, .{ .ids = &.{id}, .storey_id = h.second, .keep = keep, .random_bytes = &seed(5) });
        try h.commit();
        const after = dest.compose(try g.relativePlacement(try g.link(id, 5), second));
        try expectFrame(before, if (keep == .height) 3 else 0, after);
        _ = try h.o.undo();
    }
}
