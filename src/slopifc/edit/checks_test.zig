const std = @import("std");
const overlay = @import("overlay.zig");
const checks = @import("checks.zig");
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const Schema = @import("../schema/metadata.zig").Schema;
const fixture = @import("../testing/step_fixture.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const releases = [_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 };
fn entityIndex(ctx: *const anyopaque, name: []const u8) ?u16 {
    const schema: *const Schema = @ptrCast(@alignCast(ctx));
    return schema.entityIndex(name);
}
fn entityName(ctx: *const anyopaque, id: u16) []const u8 {
    const schema: *const Schema = @ptrCast(@alignCast(ctx));
    return schema.entityName(id);
}
fn storeFor(schema: Schema) !RecordStore {
    const context = &releases[@backingInt(schema)];
    const source = switch (schema) {
        .ifc2x3 => fixture.document("IFC2X3", &.{"#1=IFCCARTESIANPOINT((0.,0.));"}),
        .ifc4 => fixture.document("IFC4", &.{"#1=IFCCARTESIANPOINT((0.,0.));"}),
        .ifc4x3_add2 => fixture.document("IFC4X3_ADD2", &.{"#1=IFCCARTESIANPOINT((0.,0.));"}),
    };
    return RecordStore.initOwnedWithLookup(a, try a.dupe(u8, source), .{
        .context = context,
        .entityIndex = entityIndex,
        .entityName = entityName,
        .entityCount = schema.entityCount(),
    });
}
fn store() !RecordStore {
    return storeFor(.ifc4);
}
fn failure(o: *overlay.EditOverlay, id: u64, attr: ?u32, reason: checks.Reason) !void {
    try expect(o.pending == null);
    const f = o.last_write_failure.?;
    try std.testing.expectEqual(id, f.entity);
    try std.testing.expectEqual(attr, f.attribute);
    try std.testing.expectEqual(reason, f.reason);
    try std.testing.expectEqual(@as(u64, 0), o.revision);
}

test "write checks schema abstract arity derived optional kind all three releases" {
    for (releases) |schema| {
        var s = try storeFor(schema);
        defer s.deinit();
        const base: overlay.Base = .{ .store = &s, .schema = schema };
        var o = overlay.EditOverlay.init(a, 1);
        defer o.deinit();
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCROOT", &.{}));
        try failure(&o, 2, null, .abstract_type);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCPROPERTYSINGLEVALUE", &.{}));
        try failure(&o, 3, null, .argument_count);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCPROPERTYSINGLEVALUE", &.{ .omitted, .omitted, .omitted, .omitted }));
        try failure(&o, 4, 0, .required_attribute);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCPROPERTYSINGLEVALUE", &.{ .derived, .omitted, .omitted, .omitted }));
        try failure(&o, 5, 0, .derived_forbidden);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCSIUNIT", &.{ .omitted, .{ .enumeration = "LENGTHUNIT" }, .omitted, .{ .enumeration = "METRE" } }));
        try failure(&o, 6, 0, .derived_required);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .integer = 5 }, .omitted, .omitted, .omitted }));
        try failure(&o, 7, 0, .value_kind);
        try o.begin();
        try std.testing.expectError(error.WriteCheckFailed, o.createTyped(base, "IFCCARTESIANPOINT", &.{.{ .list = &.{.{ .string = "bad" }} }}));
        try failure(&o, 8, 0, .value_kind);
        try o.begin();
        _ = try o.createTyped(base, "IFCSIUNIT", &.{ .derived, .{ .enumeration = "LENGTHUNIT" }, .omitted, .{ .enumeration = "METRE" } });
        const id = try o.createTyped(base, "ifcpropertysinglevalue", &.{ .{ .string = "name" }, .omitted, .omitted, .omitted });
        try o.setAttribute(base, id, 1, .{ .string = "description" });
        _ = try o.commit(base);
        try expect(o.live_count == 3);
        try std.testing.expectEqualStrings("'description'", overlay.EditOverlay.attr(o.bytes(base, o.state(base, 2).record), 1).?);
        _ = try o.undo();
        try expect(o.live_count == 1);
        _ = try o.redo();
        try expect(o.live_count == 3);
    }
}
