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

test "writer deleting base records leaves zero stray space lines across LF, CRLF, comments and reopen (#312)" {
    for ([_][]const u8{ "\n", "\r\n" }) |nl| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(t.allocator);
        try doc.appendSlice(t.allocator, "ISO-10303-21;");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "HEADER;");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "FILE_DESCRIPTION((''),'2;1');");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "FILE_NAME('t','2026',('a'),('a'),'a','a','');");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "FILE_SCHEMA(('IFC4'));");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "ENDSEC;");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "DATA;");
        try doc.appendSlice(t.allocator, nl);
        // First record (will be deleted), indented record (deleted), surviving record,
        // comment, 1000 middle records (deleted), surviving record, last record (deleted).
        try doc.appendSlice(t.allocator, "#1=IFCCARTESIANPOINT((0.,0.,0.));");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "  #2=IFCCARTESIANPOINT((1.,0.,0.));  ");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "#3=IFCCARTESIANPOINT((2.,0.,0.));");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "/* preserved comment */");
        try doc.appendSlice(t.allocator, nl);
        for (0..1000) |k| {
            var line_buf: [64]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));", .{ k + 4, k + 3 });
            try doc.appendSlice(t.allocator, line);
            try doc.appendSlice(t.allocator, nl);
        }
        try doc.appendSlice(t.allocator, "#1004=IFCCARTESIANPOINT((1003.,0.,0.));");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "#1005=IFCCARTESIANPOINT((1004.,0.,0.));");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "ENDSEC;");
        try doc.appendSlice(t.allocator, nl);
        try doc.appendSlice(t.allocator, "END-ISO-10303-21;");
        try doc.appendSlice(t.allocator, nl);

        var store = try open(doc.items);
        defer store.deinit();
        const base = baseOf(&store);
        var overlay = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
        defer overlay.deinit();

        try overlay.begin();
        try overlay.delete(base, 0); // #1 (first)
        try overlay.delete(base, 1); // #2 (indented)
        for (3..1003) |row| try overlay.delete(base, @intCast(row)); // #4..#1003 (1000 middle)
        try overlay.delete(base, 1004); // #1005 (last)
        _ = try overlay.commit(base);

        const saved = try writer.buffered(t.allocator, base, &overlay);
        defer t.allocator.free(saved.bytes);
        try t.expect(std.mem.indexOf(u8, saved.bytes, "\n ") == null);
        try t.expect(std.mem.indexOf(u8, saved.bytes, "/* preserved comment */") != null);

        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(t.allocator);
        inline for (.{
            "ISO-10303-21;",
            "HEADER;",
            "FILE_DESCRIPTION((''),'2;1');",
            "FILE_NAME('t','2026',('a'),('a'),'a','a','');",
            "FILE_SCHEMA(('IFC4'));",
            "ENDSEC;",
            "DATA;",
            "#3=IFCCARTESIANPOINT((2.,0.,0.));",
            "/* preserved comment */",
            "#1004=IFCCARTESIANPOINT((1003.,0.,0.));",
            "ENDSEC;",
            "END-ISO-10303-21;",
        }) |line| {
            try expected.appendSlice(t.allocator, line);
            try expected.appendSlice(t.allocator, nl);
        }
        try t.expectEqualStrings(expected.items, saved.bytes);

        // Re-opening and re-saving preserves exact bytes with zero stray lines.
        var reopened = try open(saved.bytes);
        defer reopened.deinit();
        try t.expectEqual(@as(usize, 2), reopened.count());
        var overlay2 = edit.EditOverlay.init(t.allocator, @intCast(reopened.count()));
        defer overlay2.deinit();
        const resaved = try writer.buffered(t.allocator, baseOf(&reopened), &overlay2);
        defer t.allocator.free(resaved.bytes);
        try t.expectEqualStrings(expected.items, resaved.bytes);
        try t.expect(std.mem.indexOf(u8, resaved.bytes, "\n ") == null);
    }
}

test "deleting adjacent records on an indented line drops leading indent cleanly (#312)" {
    for ([_][]const u8{ "\n", "\r\n", "\r" }) |nl| {
        const prefix = try std.mem.join(t.allocator, nl, &.{
            "ISO-10303-21;",
            "HEADER;",
            "FILE_DESCRIPTION((''),'2;1');",
            "FILE_NAME('t','2026',('a'),('a'),'a','a','');",
            "FILE_SCHEMA(('IFC4'));",
            "ENDSEC;",
            "DATA;",
        });
        defer t.allocator.free(prefix);
        const suffix = try std.mem.join(t.allocator, nl, &.{
            "ENDSEC;",
            "END-ISO-10303-21;",
            "",
        });
        defer t.allocator.free(suffix);

        for ([_][]const u8{
            " #1=IFCCARTESIANPOINT((1.,2.,3.));#2=IFCCARTESIANPOINT((4.,5.,6.));",
            "  #1=IFCCARTESIANPOINT((1.,2.,3.));  #2=IFCCARTESIANPOINT((4.,5.,6.));  ",
        }) |indented_line| {
            const doc = try std.fmt.allocPrint(t.allocator, "{s}{s}{s}{s}{s}", .{ prefix, nl, indented_line, nl, suffix });
            defer t.allocator.free(doc);

            // Case 1: Delete BOTH #1 and #2 -> zero whitespace-only lines remain.
            {
                var store = try open(doc);
                defer store.deinit();
                const base = baseOf(&store);
                var overlay = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
                defer overlay.deinit();

                try overlay.begin();
                try overlay.delete(base, 0);
                try overlay.delete(base, 1);
                _ = try overlay.commit(base);

                const saved = try writer.buffered(t.allocator, base, &overlay);
                defer t.allocator.free(saved.bytes);
                const expected = try std.fmt.allocPrint(t.allocator, "{s}{s}{s}", .{ prefix, nl, suffix });
                defer t.allocator.free(expected);
                try t.expectEqualStrings(expected, saved.bytes);

                const ws_line = try std.fmt.allocPrint(t.allocator, "{s} {s}", .{ nl, nl });
                defer t.allocator.free(ws_line);
                try t.expect(std.mem.indexOf(u8, saved.bytes, ws_line) == null);

                var reopened = try open(saved.bytes);
                defer reopened.deinit();
                try t.expectEqual(@as(usize, 0), reopened.count());
            }

            // Case 2: Delete #1 while keeping #2 -> valid STEP preserving #2.
            {
                var store = try open(doc);
                defer store.deinit();
                const base = baseOf(&store);
                var overlay = edit.EditOverlay.init(t.allocator, @intCast(store.count()));
                defer overlay.deinit();

                try overlay.begin();
                try overlay.delete(base, 0);
                _ = try overlay.commit(base);

                const saved = try writer.buffered(t.allocator, base, &overlay);
                defer t.allocator.free(saved.bytes);
                var reopened = try open(saved.bytes);
                defer reopened.deinit();
                try t.expectEqual(@as(usize, 1), reopened.count());
                try t.expectEqual(@as(u64, 2), reopened.express_ids.at(0));
            }
        }
    }
}
