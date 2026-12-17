//! Differential tests use the pre-index StructuralScanner as an independent oracle.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const edit = @import("overlay.zig");
const ref = @import("reference_index.zig");
const p = @import("properties.zig");
const records = @import("../parser/record_store.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const fixture = @import("../testing/step_fixture.zig");
const schema = Schema.ifc4;
const source = fixture.document("IFC4", &.{
    "#1=IFCORGANIZATION($,'Org',$,$,$);",
    "#10=IFCWALL('0000000000000000000010',$,'A',$,$,$,$,$,$);",
    "#11=IFCWALL('0000000000000000000011',$,'B',$,$,$,$,$,$);",
    "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);",
    "#30=IFCPROPERTYSET('0000000000000000000030',$,'Set',$,(#20));",
    "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10,#11),#30);",
    "#60=IFCORGANIZATION($,'Holder',$,$,$);",
    "#90=IFCCARTESIANPOINT((0.,0.));",
});
fn typeIndex(_: *const anyopaque, name: []const u8) ?u16 {
    return schema.entityIndex(name);
}
fn typeName(_: *const anyopaque, id: u16) []const u8 {
    return schema.entityName(id);
}
fn store() !records.RecordStore {
    return records.RecordStore.initOwnedWithLookup(a, try a.dupe(u8, source), .{ .context = &schema, .entityIndex = typeIndex, .entityName = typeName, .entityCount = schema.entityCount() });
}
fn oracle(text: []const u8, target: u64) bool {
    var scan = @import("../parser/step_tokenizer.zig").StructuralScanner.init(text, 0);
    var definition = true;
    while (scan.nextTrusted()) |item| {
        if (item.byte == ';') break;
        if (item.byte != '#') continue;
        const start = item.offset + 1;
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        scan.pos = end;
        if (end != start and definition) {
            definition = false;
            continue;
        }
        const id = std.fmt.parseInt(u64, text[start..end], 10) catch continue;
        if (id == target) return true;
    }
    return false;
}
fn oracleHolders(o: *edit.EditOverlay, base: edit.Base, target: u64) ![]u64 {
    var result: std.ArrayList(u64) = .empty;
    errdefer result.deinit(a);
    for (0..ref.bound(o)) |r| {
        const row: u32 = @intCast(r);
        const state = o.stagedState(base, row);
        if (state == .record and oracle(o.bytes(base, state.record), target)) try result.append(a, o.idAt(base, row));
    }
    std.mem.sort(u64, result.items, {}, std.sort.asc(u64));
    return result.toOwnedSlice(a);
}
fn check(o: *edit.EditOverlay, base: edit.Base, fresh: bool) !void {
    if (o.reference_index) |*index| try index.sync(o, base);
    var rebuilt: ?ref.Index = null;
    defer if (rebuilt) |*index| index.deinit(&o.arena);
    if (fresh) {
        rebuilt = try ref.Index.build(a, &o.arena, base, std.math.maxInt(u64));
        var dirty: @import("map.zig").Map(u32, void) = .empty;
        var dirty_rows: std.ArrayList(u32) = .empty;
        const saved = o.reference_dirty;
        const saved_rows = o.reference_dirty_rows;
        const saved_removed = o.reference_dirty_removed;
        defer {
            o.reference_dirty.deinit(a);
            o.reference_dirty = saved;
            o.reference_dirty_rows.deinit(a);
            o.reference_dirty_rows = saved_rows;
            o.reference_dirty_removed = saved_removed;
        }
        for (0..ref.bound(o)) |r| {
            try dirty.put(a, @intCast(r), {});
            try dirty_rows.append(a, @intCast(r));
        }
        o.reference_dirty = dirty;
        o.reference_dirty_rows = dirty_rows;
        o.reference_dirty_removed = 0;
        try rebuilt.?.sync(o, base);
    }
    // Every base/appended target, including tombstones and reserved/dangling IDs.
    var targets: std.ArrayList(u64) = .empty;
    defer targets.deinit(a);
    for (0..ref.bound(o)) |r| try targets.append(a, o.idAt(base, @intCast(r)));
    try targets.appendSlice(a, &.{ 0, 777, o.next_id -| 1, std.math.maxInt(u64) });
    for (targets.items) |id| {
        const expected = try oracleHolders(o, base, id);
        defer a.free(expected);
        const actual = try o.referenceHolders(base, id, a);
        defer a.free(actual);
        try t.expectEqualSlices(u64, expected, actual);
        if (rebuilt) |*index| {
            const other = try index.holdersFor(o, base, id, a);
            defer a.free(other);
            try t.expectEqualSlices(u64, expected, other);
        }
    }
    if (o.reference_index) |*index| {
        for (0..ref.bound(o)) |r| {
            const state = o.stagedState(base, @intCast(r));
            if (state == .record) if (ref.globalId(base, state.record, o.bytes(base, state.record))) |id| try t.expect(index.mayHaveGuid(id));
        }
    }
}
fn baseRow(base: edit.Base, id: u64) u32 {
    return base.baseRowForId(id).?;
}
const label: edit.values.Value = .{ .string = "changed" };
const value: edit.values.Value = .{ .typed = .{ .name = "IFCLABEL", .value = &label } };

test "reference index differential 1200-step history retained fresh and brute force" {
    var s = try store();
    defer s.deinit();
    try differential(.{ .store = &s, .schema = schema }, null);
}

test "reference index differential over a shared frozen base segment" {
    var s = try store();
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = schema };
    var shared = ref.Shared.init(a);
    defer shared.deinit();
    // A sibling borrows first and edits on its own; the segment it shares
    // must stay byte-identical, and the second overlay builds nothing.
    var sibling = edit.EditOverlay.init(a, @intCast(s.count()));
    defer sibling.deinit();
    sibling.shared_reference = &shared;
    try sibling.prepareReferenceIndex(base, std.math.maxInt(u64));
    const template = &shared.template.?;
    const snapshot = try std.mem.concat(a, u32, &.{ template.bitmap, template.ranks, template.offsets, template.holders, template.filter, template.owner_rows });
    defer a.free(snapshot);
    try sibling.begin();
    try sibling.replace(base, baseRow(base, 60), "#60=IFCORGANIZATION(#20,'Sibling',(#30),$,$);");
    _ = try sibling.commit(base);
    try check(&sibling, base, true);
    try differential(base, &shared);
    try t.expectEqual(@as(u32, 1), shared.builds);
    const after = try std.mem.concat(a, u32, &.{ template.bitmap, template.ranks, template.offsets, template.holders, template.filter, template.owner_rows });
    defer a.free(after);
    try t.expectEqualSlices(u32, snapshot, after);
    try check(&sibling, base, true);
    // A borrowed index under the segment's size refuses like an owned build.
    var small = edit.EditOverlay.init(a, @intCast(s.count()));
    defer small.deinit();
    small.shared_reference = &shared;
    try t.expectError(error.OutOfMemory, small.prepareReferenceIndex(base, 1));
    try t.expectEqual(@as(u32, 1), shared.builds);
}

test "reference index dirty rows stay dense across a long staged history" {
    var s = try store();
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    try o.prepareReferenceIndex(base, std.math.maxInt(u64));
    for (0..300) |step| {
        try o.begin();
        var buf: [96]u8 = undefined;
        try o.replace(base, baseRow(base, 60), try std.fmt.bufPrint(&buf, "#60=IFCORGANIZATION(#20,'H{d}',(#30),$,$);", .{step}));
        _ = try o.commit(base);
        // One touched row per sync, whatever the set's capacity.
        try t.expectEqual(@as(usize, 1), o.reference_dirty_rows.items.len);
        try t.expectEqual(@as(u32, 1), o.reference_dirty.count());
        try check(&o, base, false);
        try t.expectEqual(@as(usize, 0), o.reference_dirty_rows.items.len);
        try t.expectEqual(@as(u32, 0), o.reference_dirty.count());
    }
    try check(&o, base, true);
}

fn differential(base: edit.Base, shared: ?*ref.Shared) !void {
    var o = edit.EditOverlay.init(a, @intCast(base.store.count()));
    defer o.deinit();
    o.shared_reference = shared;
    try o.prepareReferenceIndex(base, std.math.maxInt(u64));
    var rng = std.Random.DefaultPrng.init(0x10a11ce);
    const random = rng.random();
    for (0..1200) |step| {
        const op = random.uintLessThan(u8, 13);
        switch (op) {
            0 => {
                if (o.cursor != 0) {
                    _ = try o.undo();
                }
            },
            1 => {
                if (o.cursor < o.timeline.items.len) {
                    _ = try o.redo();
                }
            },
            2 => {
                _ = try o.clearHistory(std.math.maxInt(u64));
            },
            3 => {
                o.releaseReferenceIndex();
                try check(&o, base, false);
                try o.prepareReferenceIndex(base, std.math.maxInt(u64));
            },
            else => {
                try o.begin();
                const holder = baseRow(base, 60);
                if (!o.stagedState(base, holder).live()) {
                    o.abort();
                    if (o.cursor != 0) {
                        _ = try o.undo();
                    }
                    try check(&o, base, true);
                    continue;
                }
                switch (op) {
                    4 => try o.replace(base, holder, "/* it's; #777 */ #60=IFCORGANIZATION(#00020,'#30',(#30,#20),$,$);"),
                    5 => try o.replace(base, baseRow(base, 90), "#90=IFCPROPERTYSINGLEVALUE('Changed type',$,IFCLABEL('v'),$);"),
                    6 => {
                        _ = try o.createTyped(base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = "New" }, .omitted, value, .omitted });
                    },
                    7 => {
                        try o.delete(base, holder);
                    },
                    8 => try o.setAttribute(base, 20, 2, value),
                    9 => {
                        try o.replace(base, holder, "#60=IFCORGANIZATION(#20,'Holder',(#30),$,$);");
                        try check(&o, base, false); // sync between stages, then abort
                        const id = try o.reserveIds(base, 1);
                        var buf: [128]u8 = undefined;
                        _ = try o.create(base, try std.fmt.bufPrint(&buf, "#{d}=IFCORGANIZATION(#20,'New',(#30),$,$);", .{id}));
                        try check(&o, base, false);
                        o.abort();
                    },
                    10 => {
                        try o.replace(base, holder, "#60=IFCORGANIZATION(#777,'bad',$,$,$);");
                        try check(&o, base, false);
                        try t.expectError(error.WriteCheckFailed, o.commit(base));
                    },
                    11 => {
                        var bytes: [64]u8 = undefined;
                        random.bytes(&bytes);
                        var batch = try p.Batch.init(&o, base, &bytes);
                        defer batch.deinit();
                        var buf: [64]u8 = undefined;
                        _ = try batch.addSet(&.{10}, try std.fmt.bufPrint(&buf, "Added{d}", .{step}), &.{.{ .name = "P", .value = value }}, .omitted);
                        try batch.flush();
                    },
                    12 => {
                        var bytes: [64]u8 = undefined;
                        random.bytes(&bytes);
                        var batch = try p.Batch.init(&o, base, &bytes);
                        defer batch.deinit();
                        _ = batch.editValue(.{ .products = &.{10}, .set = 30, .property = 20, .value = value, .scope = if (step % 2 == 0) .products else .shared_definition }) catch {
                            try t.expect(o.pending == null);
                            try check(&o, base, true);
                            continue;
                        };
                        try batch.flush();
                    },
                    else => unreachable,
                }
                if (o.pending != null) {
                    if (random.uintLessThan(u8, 5) == 0) o.abort() else {
                        _ = try o.commit(base);
                    }
                }
            },
        }
        try check(&o, base, true);
    }
}
