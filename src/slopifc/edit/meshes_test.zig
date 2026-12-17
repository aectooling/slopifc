const std = @import("std");
const t = std.testing;
const edit = @import("overlay.zig");
const meshes = @import("meshes.zig");
const authoring = @import("authoring.zig");
const writer = @import("writer.zig");
const tokenizer = @import("../parser/step_tokenizer.zig");
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const Schema = @import("../schema/metadata.zig").Schema;

const indices = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3, 0, 1, 2, 3, 4, 5 };
const offsets = [_]u32{ 0, 0, 4, 4 };
const closed = [_]u8{ 1, 0 };
const vertices = [_]f32{
    0,                              0,                              0,    1, 0, 0, 0, 1, 0, 0, 0, 1,
    @bitCast(@as(u32, 0x15ae43fd)), @bitCast(@as(u32, 0x95ae43fd)), -0.0, 1, 0, 0, 0, 1, 0, 1, 1, 0,
    2,                              1,                              0,    2, 2, 0,
};

fn record(store: *const RecordStore, id: u64) ![]const u8 {
    for (0..store.count()) |i| {
        if (store.express_ids.at(i) == id) return store.recordAt(i).?;
    }
    return error.MissingRecord;
}
fn attribute(store: *const RecordStore, id: u64, index: usize) ![]const u8 {
    return edit.EditOverlay.attr(try record(store, id), index) orelse error.MissingAttribute;
}
fn coordinates(comptime T: type, text: []const u8, expected: []const T) !void {
    var parser = tokenizer.LazyTokenizer.init(text);
    for (expected) |value| {
        const digits = while (true) {
            switch (try parser.next()) {
                .real => |raw| break raw,
                .comma, .l_paren, .r_paren => continue,
                else => return error.MissingCoordinate,
            }
        };
        const Bits = if (T == f32) u32 else u64;
        try t.expectEqual(@as(Bits, @bitCast(value)), @as(Bits, @bitCast(try std.fmt.parseFloat(T, digits))));
    }
}
fn expectIndices(text: []const u8, expected: []const u32, origin: u64, references: bool) !void {
    var parser = tokenizer.LazyTokenizer.init(text);
    for (expected) |index| {
        const digits = while (true) {
            switch (try parser.next()) {
                .integer => |raw| if (!references) break raw else return error.ExpectedReference,
                .ref_ => |raw| if (references) break raw else return error.ExpectedInteger,
                .comma, .l_paren, .r_paren => continue,
                else => return error.MissingIndex,
            }
        };
        try t.expectEqual(origin + index, try std.fmt.parseInt(u64, digits, 10));
    }
}
fn outputCoordinates(comptime T: type, text: []const u8, positions: []const T, scale: f64) !void {
    if (scale == 1) return coordinates(T, text, positions);
    const scaled = try t.allocator.alloc(f64, positions.len);
    defer t.allocator.free(scaled);
    for (positions, scaled) |v, *out| out.* = @as(f64, v) * scale;
    try coordinates(f64, text, scaled);
}

fn roundTrip(comptime T: type, schema: Schema, positions: []const T, scale: f64) !void {
    var store = try authoring.emptyStore(t.allocator, schema);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var ids: [2]u64 = undefined;
    var metrics: meshes.Metrics = .{};
    const columns: meshes.Columns = .{
        .positions = if (T == f32) .{ .f32 = positions } else .{ .f64 = positions },
        .indices = &indices,
        .offsets = &offsets,
        .closed = &closed,
        .scale = scale,
    };

    try o.begin();
    try meshes.stage(&o, base, columns, &ids, &metrics, null);
    const burned = ids[1];
    try t.expectEqual(@as(u32, 0), o.slotHighWater());
    o.abort();
    try t.expectEqual(@as(usize, 0), o.arena.usedBytes());
    try o.begin();
    try meshes.stage(&o, base, columns, &ids, &metrics, null);
    const summary = try o.commit(base);
    const range = summary.created_range.?;
    try t.expectEqual(burned + 1, range.first);
    try t.expectEqual(@as(u32, if (schema == .ifc2x3) 33 else 4), range.count);
    try t.expectEqual(range.count, o.live_count);
    try t.expectEqual(@as(usize, 0), summary.touched_ids.len);
    try t.expect(metrics.body_bytes <= metrics.upper_bound);

    const saved = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(saved.bytes);
    try writer.markSaved(saved.token);
    var reopened = try RecordStore.initOwned(t.allocator, try t.allocator.dupe(u8, saved.bytes));
    defer reopened.deinit();
    try t.expectEqual(range.count, reopened.count());
    if (schema == .ifc2x3) {
        try t.expect(std.mem.indexOf(u8, try record(&reopened, ids[0]), "IFCFACETEDBREP(") != null);
        try t.expect(std.mem.indexOf(u8, try record(&reopened, ids[1]), "IFCFACEBASEDSURFACEMODEL(") != null);
        for ([_]u64{ range.first, ids[0] + 1 }, [_]usize{ 0, 4 }, [_]usize{ 4, 6 }, [_]usize{ 0, 4 }, [_]usize{ 4, 2 }) |first, v_start, v_count, t_start, t_count| {
            for (0..v_count) |i| try outputCoordinates(T, try attribute(&reopened, first + i, 0), positions[(v_start + i) * 3 ..][0..3], scale);
            for (0..t_count) |i| try expectIndices(try attribute(&reopened, first + v_count + i, 0), indices[(t_start + i) * 3 ..][0..3], first, true);
        }
    } else {
        for (ids, [_]usize{ 0, 4 }, [_]usize{ 4, 6 }, [_]usize{ 0, 4 }, [_]usize{ 4, 2 }) |id, v_start, v_count, t_start, t_count| {
            try outputCoordinates(T, try attribute(&reopened, id - 1, 0), positions[v_start * 3 ..][0 .. v_count * 3], scale);
            try expectIndices(try attribute(&reopened, id, 3), indices[t_start * 3 ..][0 .. t_count * 3], 1, false);
        }
    }
    try t.expectEqual(range, (try o.undo()).created_range.?);
    try t.expectEqual(@as(u32, 0), o.live_count);
    try t.expect(o.savedState(base, 0).live());
    const undone = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(undone.bytes);
    try t.expectEqualStrings(store.owned, undone.bytes);
    try t.expectEqual(range, (try o.redo()).created_range.?);
    const redone = try writer.buffered(t.allocator, base, &o);
    defer t.allocator.free(redone.bytes);
    try t.expectEqualStrings(saved.bytes, redone.bytes);
}

test "columnar meshes keep coordinates and index order at original width across all schemas" {
    var wide: [vertices.len]f64 = undefined;
    for (vertices, &wide) |value, *destination| destination.* = value;
    wide[12] = std.math.floatTrueMin(f64);
    wide[13] = -std.math.floatMax(f64);
    for ([_]Schema{ .ifc4, .ifc2x3, .ifc4x3_add2 }) |schema| {
        try roundTrip(f32, schema, &vertices, 1);
        try roundTrip(f64, schema, &wide, 1);
    }
}

test "scaled mesh columns preserve binary64 precision in legacy and tessellated representations" {
    for ([_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 }) |schema|
        try roundTrip(f32, schema, &vertices, 1000.0);
}
