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

const guid_model = @import("pin_test.zig").Model;
const guid_source = fixture.document("IFC4", &.{
    "#10=IFCGROUP('000000000000000000000A',$,'a',$,$);",
    "#12=IFCGROUP('000000000000000000000B',$,'b',$,$);",
    "#11=IFCGROUP('000000000000000000000C',$,'c',$,$);",
    "#13=IFCGROUP('000000000000000000000D',$,'d',$,$);",
    "#14=IFCGROUP('000000000000000000000D',$,'raw duplicate',$,$);",
    "#15=IFCMATERIAL('000000000000000000000A',$,$);",
    "#16=IFCGROUP('000000000000000000000E',$,'e',$,$);",
    "#17=IFCGROUP('000000000000000000000F',$,'f',$,$);",
});
fn guidKey(n: usize) [22]u8 {
    var key: [22]u8 = @splat('0');
    key[21] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"[n];
    return key;
}
fn guidGroup(key: *const [22]u8) [5]overlay.values.Value {
    return .{ .{ .string = key }, .omitted, .omitted, .omitted, .omitted };
}
/// Build with room to spare, so capacity is not what a test observes.
fn warmGuidIndex(m: *guid_model) !void {
    const o = &m.overlay;
    o.keep_guid_index = true;
    try o.guid_index.ensure(o, m.base());
    try o.guid_index.rows.ensureTotalCapacity(o.allocator, 64);
}
/// The index against the scan it replaces and against a fresh build.
fn expectGuidIndex(m: *guid_model) !void {
    const reader = @import("reader.zig");
    const o = &m.overlay;
    const base = m.base();
    const index = &o.guid_index;
    // A map kept through publication must equal a rebuilt one.
    if (index.revision == o.revision) {
        var fresh: @TypeOf(o.guid_index) = .{};
        defer fresh.clear(o.allocator);
        try fresh.ensure(o, base);
        try std.testing.expectEqual(fresh.rows.count(), index.rows.count());
        var it = fresh.rows.iterator();
        while (it.next()) |entry| try std.testing.expectEqualDeep(entry.value_ptr.*, index.rows.get(entry.key_ptr.*).?);
        try expect(index.removed * 8 < index.rows.capacity());
    }
    try index.ensure(o, base);
    var scan = reader.Reader.init(.{ .store = &m.store, .schema = m.schema }, if (m.order.len == 0) null else m.order);
    scan.overlay = o;
    for (0..26) |n| {
        const key = guidKey(n);
        try std.testing.expectEqual(scan.findRootGuid(&key), index.findIndexed(o, key));
    }
}

test "GUID index stays warm across edits, creates, renames and deletes" {
    const m = try guid_model.open(a, guid_source, 1);
    defer m.deinit();
    const o = &m.overlay;
    const base = m.base();
    const Step = struct {
        /// `kept`: publication carried the map, so no lookup rescans the file.
        fn commit(model: *guid_model, kept: bool) !void {
            _ = try model.overlay.commit(model.base());
            try std.testing.expectEqual(kept, model.overlay.guid_index.revision == model.overlay.revision);
            if (!kept) try std.testing.expectEqual(@as(?u64, null), model.overlay.guid_index.revision);
            try expectGuidIndex(model);
        }
    };
    try warmGuidIndex(m);
    try expectGuidIndex(m);

    // Another attribute, also of a duplicated root and of a non-root.
    try o.begin();
    try o.setAttribute(base, 10, 2, .{ .string = "renamed" });
    try o.setAttribute(base, 14, 2, .{ .string = "still a duplicate" });
    try o.setAttribute(base, 15, 0, .{ .string = "000000000000000000000Z" });
    try Step.commit(m, true);

    // An edited root next to a typed create in one transaction.
    var key = guidKey(6);
    try o.begin();
    try o.setAttribute(base, 11, 2, .{ .string = "edited first" });
    const id = try o.createTyped(base, "IFCGROUP", &guidGroup(&key));
    try o.setAttribute(base, id, 2, .{ .string = "edited after" });
    try Step.commit(m, true);

    // A GlobalId change frees the old key and claims the new one.
    key = guidKey(7);
    try o.begin();
    try o.setAttribute(base, 12, 0, .{ .string = &key });
    try Step.commit(m, true);
    key = guidKey(1);
    try o.begin();
    _ = try o.createTyped(base, "IFCGROUP", &guidGroup(&key));
    try Step.commit(m, true);

    // Delete, then hand the key to a new row in the same transaction.
    key = guidKey(4);
    try o.begin();
    try o.delete(base, 6);
    var text: [96]u8 = undefined;
    _ = try o.create(base, try std.fmt.bufPrint(&text, "#{d}=IFCGROUP('{s}',$,$,$,$);", .{ try o.reserveIds(base, 1), key }));
    try Step.commit(m, true);

    // The remaining GlobalIds are still refused.
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 }) |n| {
        key = guidKey(n);
        try o.begin();
        try std.testing.expectError(error.DuplicateGlobalId, o.createTyped(base, "IFCGROUP", &guidGroup(&key)));
        try expectGuidIndex(m);
    }

    // Winners that need writer order drop the map: a removed duplicate, a
    // rename onto a held key. History moves rebuild too.
    try o.begin();
    try o.delete(base, 4);
    try Step.commit(m, false);
    key = guidKey(0);
    try o.begin();
    try o.setAttribute(base, 17, 0, .{ .string = &key });
    try Step.commit(m, false);
    _ = try o.undo();
    try expectGuidIndex(m);
    _ = try o.redo();
    try expectGuidIndex(m);
}

test "GUID index matches the scan through random transactions" {
    for (0..40) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const m = try guid_model.open(a, guid_source, 1);
        defer m.deinit();
        const o = &m.overlay;
        const base = m.base();
        // Both policies must answer like the scan.
        o.keep_guid_index = seed % 2 == 0;
        try expectGuidIndex(m);
        for (0..60) |_| {
            switch (random.uintLessThan(u8, 10)) {
                0 => _ = o.undo() catch |err| try std.testing.expectEqual(error.NoUndo, err),
                1 => _ = o.redo() catch |err| try std.testing.expectEqual(error.NoRedo, err),
                else => {
                    try o.begin();
                    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                        const key = guidKey(random.uintLessThan(usize, 26));
                        const row = random.uintLessThan(u32, o.slotHighWater());
                        const state = o.stagedState(base, row);
                        const root = state == .record and m.schema.hasGlobalId(state.record.type_id);
                        switch (random.uintLessThan(u8, 6)) {
                            0 => if (root) try o.setAttribute(base, o.idAt(base, row), 0, .{ .string = &key }),
                            1, 2 => if (root) try o.setAttribute(base, o.idAt(base, row), 2, .{ .string = &key }),
                            3 => if (state.live()) try o.delete(base, row),
                            4 => {
                                var text: [96]u8 = undefined;
                                const id = try o.reserveIds(base, 1);
                                _ = try o.create(base, try std.fmt.bufPrint(&text, "#{d}=IFCGROUP('{s}',$,$,$,$);", .{ id, key }));
                            },
                            else => _ = o.createTyped(base, "IFCGROUP", &guidGroup(&key)) catch |err| {
                                try std.testing.expectEqual(error.DuplicateGlobalId, err);
                                break;
                            },
                        }
                    }
                    if (o.pending != null) _ = try o.commit(base);
                },
            }
            try expectGuidIndex(m);
        }
    }
}

test "GUID index publication allocates nothing" {
    // Exhaust the allocator at every point of a warm edit. Publication sits
    // after the last fallible step, so each run either fails before the edit
    // is visible or commits it whole.
    try std.testing.checkAllAllocationFailures(a, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const m = try guid_model.open(allocator, guid_source, 1);
            defer m.deinit();
            const o = &m.overlay;
            const base = m.base();
            const key = guidKey(9);
            try warmGuidIndex(m);
            try o.begin();
            errdefer expect(o.pending == null and o.revision == 0) catch @panic("partial edit");
            try o.setAttribute(base, 10, 0, .{ .string = &key });
            try o.setAttribute(base, 11, 2, .{ .string = "x" });
            _ = try o.commit(base);
            // The run without a failure gets here, so retention is checked.
            try std.testing.expectEqual(@as(?u64, 1), o.guid_index.revision);
            try std.testing.expectEqual(@as(?u32, 0), o.guid_index.findIndexed(o, key));
            try std.testing.expectEqual(@as(?u32, null), o.guid_index.findIndexed(o, guidKey(0)));
        }
    }.run, .{});
}

test "GUID index keeps the drop-on-edit policy unless an owner opts out" {
    const m = try guid_model.open(a, guid_source, 1);
    defer m.deinit();
    const o = &m.overlay;
    const base = m.base();
    try warmGuidIndex(m);
    o.keep_guid_index = false;
    // A checked append still carries the map.
    var key = guidKey(6);
    try o.begin();
    const id = try o.createTyped(base, "IFCGROUP", &guidGroup(&key));
    _ = try o.commit(base);
    try std.testing.expectEqual(@as(?u64, 1), o.guid_index.revision);
    // One edit returns all of its memory, alone or beside a create.
    try o.begin();
    try o.setAttribute(base, id, 2, .{ .string = "x" });
    _ = try o.commit(base);
    try std.testing.expectEqual(@as(?u64, null), o.guid_index.revision);
    try std.testing.expectEqual(0, o.guid_index.rows.capacity());
    try warmGuidIndex(m);
    o.keep_guid_index = false;
    key = guidKey(7);
    try o.begin();
    try o.setAttribute(base, id, 2, .{ .string = "y" });
    _ = try o.createTyped(base, "IFCGROUP", &guidGroup(&key));
    _ = try o.commit(base);
    try std.testing.expectEqual(0, o.guid_index.rows.capacity());
}
