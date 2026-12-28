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
