const std = @import("std");
const t = std.testing;
const edit = @import("overlay.zig");
const writer = @import("writer.zig");
const records = @import("../parser/record_store.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const fixture = @import("../testing/step_fixture.zig");

fn typeIndex(_: *const anyopaque, name: []const u8) ?u16 {
    return Schema.ifc4.entityIndex(name);
}
fn typeName(_: *const anyopaque, id: u16) []const u8 {
    return Schema.ifc4.entityName(id);
}
const context: u8 = 0;
fn open(text: []const u8) !records.RecordStore {
    return records.RecordStore.initOwnedWithLookup(t.allocator, try t.allocator.dupe(u8, text), .{
        .context = &context,
        .entityIndex = typeIndex,
        .entityCount = Schema.ifc4.entityCount(),
        .entityName = typeName,
    });
}
fn baseOf(store: *const records.RecordStore) edit.Base {
    return .{ .store = store, .schema = .ifc4 };
}
const header = "\xef\xbb\xbfISO-10303-21;\r\nHEADER;\r\nFILE_DESCRIPTION((''),'2;1');\r\nFILE_NAME('t','2026',('a'),('a'),'a','a','');\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\n/* before DATA; */DATA;\r\n/* before first; */";
const first = "#8=IFCWALL('it''s; /* quoted */',/* ; */$);";
const middle = "\r\n/* between; #99=X(); */\r\n";
const last = "#2=IFCCARTESIANPOINT((1.,2.,3.));";
const tail = "\r\n/* trailing; #99=X(); */\r\nENDSEC;\r\nEND-ISO-10303-21;\r\n/* after file */";
const source = header ++ first ++ middle ++ last ++ tail;

fn pullBytes(base: edit.Base, overlay: ?*edit.EditOverlay, capacity: usize) ![]u8 {
    var pull = try writer.Pull.init(t.allocator, base, overlay, capacity);
    defer pull.deinit();
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(t.allocator);
    while (try pull.next()) |chunk| {
        try t.expect(chunk.len <= capacity);
        try t.expectError(error.ChunkPending, pull.next());
        try result.appendSlice(t.allocator, chunk);
        try pull.accept();
    }
    return result.toOwnedSlice(t.allocator);
}

test "writer identity BOM CRLF comments zero records and bounded chunks" {
    for ([_][]const u8{ source, header ++ tail, fixture.document("IFC4", &.{}) }) |text| {
        var store = try open(text);
        defer store.deinit();
        var overlay = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer overlay.deinit();
        for ([_]?*edit.EditOverlay{ null, &overlay }) |o| {
            const result_save = try writer.buffered(t.allocator, baseOf(&store), o);
            const result = result_save.bytes;
            defer t.allocator.free(result);
            try t.expectEqualStrings(text, result);
            for ([_]usize{ 1, 7, 64, 65536 }) |capacity| {
                const pulled = try pullBytes(baseOf(&store), o, capacity);
                defer t.allocator.free(pulled);
                try t.expectEqualStrings(text, pulled);
            }
        }
    }
}

fn compareView(base: edit.Base, overlay: *edit.EditOverlay, capacity: usize) !void {
    const output = try pullBytes(base, overlay, capacity);
    defer t.allocator.free(output);
    var reparsed = try open(output);
    defer reparsed.deinit();
    try t.expectEqual(overlay.live_count, reparsed.count());
    for (0..overlay.slotHighWater()) |index| {
        const row: u32 = @intCast(index);
        const state = overlay.state(base, row);
        const id = overlay.idAt(base, row);
        var found: ?usize = null;
        for (0..reparsed.count()) |i| {
            if (reparsed.express_ids.at(i) == id) {
                found = i;
                break;
            }
        }
        if (state != .record) {
            try t.expect(found == null);
            continue;
        }
        const actual = reparsed.recordAt(found.?).?;
        const expected = overlay.bytes(base, state.record);
        try t.expectEqualStrings(expected[0..try writer.statementEnd(expected)], actual[0..try writer.statementEnd(actual)]);
        try t.expectEqual(edit.EditOverlay.attrCount(expected), reparsed.attrCountAt(found.?));
        for (0..reparsed.attrCountAt(found.?)) |attr| try t.expectEqualStrings(edit.EditOverlay.attr(expected, attr).?, reparsed.attrAt(found.?, attr).?);
    }
}

test "writer randomized replace delete create undo redo differential reparses" {
    for ([_]u64{ 1, 17, 0xdeadbeef, 0xabcdef0123456789 }) |seed| {
        for ([_][]const u8{
            source,
            header ++ "#1=IFCWALL($);/#2=IFCWALL($);*#3=IFCWALL('kept');\r\n#4=IFCWALL($);/* note */\r\nENDSEC;\r\nEND-ISO-10303-21;",
            header ++ "#1=IFCWALL($);ENDSE#2=IFCWALL($);C;#3=IFCWALL('kept');\r\nENDSEC;\r\nEND-ISO-10303-21;",
        }) |random_source| {
            var store = try open(random_source);
            defer store.deinit();
            const base = baseOf(&store);
            var overlay = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
            defer overlay.deinit();
            var prng = std.Random.DefaultPrng.init(seed);
            const random = prng.random();
            for (0..300) |step| {
                const operation = random.uintLessThan(u8, 5);
                if (operation == 3) {
                    _ = overlay.undo() catch |err| {
                        try t.expectEqual(error.NoUndo, err);
                    };
                } else if (operation == 4) {
                    _ = overlay.redo() catch |err| {
                        try t.expectEqual(error.NoRedo, err);
                    };
                } else {
                    try overlay.begin();
                    const row = random.uintLessThan(u32, overlay.slotHighWater());
                    var buffer: [150]u8 = undefined;
                    if (operation == 2) {
                        const id = try overlay.reserveIds(base, 1);
                        _ = try overlay.create(base, try std.fmt.bufPrint(&buffer, "#{d}=IFCWALL('new {d}; it''s',$);", .{ id, step }));
                    } else if (overlay.state(base, row).live()) {
                        if (operation == 0) try overlay.replace(base, row, try std.fmt.bufPrint(&buffer, "#{d}=IFCWALL('edit {d}',/* ; */$);", .{ overlay.idAt(base, row), step })) else try overlay.delete(base, row);
                    }
                    _ = try overlay.commit(base);
                }
                try compareView(base, &overlay, random.uintLessThan(usize, 100) + 1);
            }
        }
    }
}
