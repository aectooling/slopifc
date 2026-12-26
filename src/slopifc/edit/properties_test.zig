const std = @import("std");
const p = @import("properties.zig");
const edit = @import("overlay.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const records = @import("../parser/record_store.zig");
const fixture = @import("../testing/step_fixture.zig");
const writer = @import("writer.zig");
const a = std.testing.allocator;
const t = std.testing;
const schemas = [_]Schema{ .ifc2x3, .ifc4 };
fn typeIndex(ctx: *const anyopaque, n: []const u8) ?u16 {
    const schema: *const Schema = @ptrCast(@alignCast(ctx));
    return schema.entityIndex(n);
}
fn typeName(ctx: *const anyopaque, id: u16) []const u8 {
    const schema: *const Schema = @ptrCast(@alignCast(ctx));
    return schema.entityName(id);
}
const body = &.{
    "#1=IFCPERSON($,$,'Author',$,$,$,$,$);",
    "#2=IFCORGANIZATION($,'Org',$,$,$);",
    "#3=IFCPERSONANDORGANIZATION(#1,#2,$);",
    "#4=IFCAPPLICATION(#2,'1','Test','Test');",
    "#5=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);",
    "#10=IFCWALL('0000000000000000000010',#5,'A',$,$,$,$,$);",
    "#11=IFCWALL('0000000000000000000011',#5,'B',$,$,$,$,$);",
    "#12=IFCWALL('0000000000000000000012',#5,'C',$,$,$,$,$);",
    "#13=IFCWALL('0000000000000000000013',#5,'D',$,$,$,$,$);",
    "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);",
    "#21=IFCPROPERTYSINGLEVALUE('Q',$,IFCLABEL('old'),$);",
    "#22=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('type'),$);",
    "#30=IFCPROPERTYSET('0000000000000000000030',#5,'Set',$,(#20,#21));",
    "#31=IFCPROPERTYSET('0000000000000000000031',#5,'Other',$,(#20));",
    "#32=IFCPROPERTYSET('0000000000000000000032',#5,'Set',$,(#22));",
    "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',#5,$,$,(#10,#11),#30);",
    "#41=IFCRELDEFINESBYPROPERTIES('0000000000000000000041',#5,$,$,(#12),#31);",
    "#50=IFCWALLTYPE('0000000000000000000050',#5,'Type',$,$,(#32),$,$,$,.NOTDEFINED.);",
    "#51=IFCRELDEFINESBYTYPE('0000000000000000000051',#5,$,$,(#13),#50);",
};
fn open(schema: *const Schema, bytes: []const u8) !records.RecordStore {
    return records.RecordStore.initOwnedWithLookup(a, try a.dupe(u8, bytes), .{ .context = schema, .entityIndex = typeIndex, .entityName = typeName, .entityCount = schema.entityCount() });
}
fn initial(schema: *const Schema) !records.RecordStore {
    return open(schema, if (schema.* == .ifc2x3) fixture.document("IFC2X3", body) else fixture.document("IFC4", body));
}
fn entropy(seed: u64) [64]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    var bytes: [64]u8 = undefined;
    prng.random().bytes(&bytes);
    return bytes;
}
const label: edit.values.Value = .{ .string = "changed" };
const changed: edit.values.Value = .{ .typed = .{ .name = "IFCLABEL", .value = &label } };

fn apply(o: *edit.EditOverlay, base: edit.Base, request: p.Edit, seed: u64) !u64 {
    try o.begin();
    errdefer o.abort();
    var batch = try p.Batch.init(o, base, &entropy(seed));
    defer batch.deinit();
    const set = try batch.editValue(request);
    try batch.flush();
    _ = try o.commit(base);
    return set;
}
// Independent read oracle: follow relationship memberships, then type fallback.
// Query every product after each operation, including unselected owners.
const Applied = struct { set: u64, property: u64, value: []const u8 };
fn read(o: *edit.EditOverlay, base: edit.Base, product: u64, set_name: []const u8, property_name: []const u8) !Applied {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var types: std.ArrayList(u64) = .empty;
    for (0..o.slotHighWater()) |index| {
        const state = o.state(base, @intCast(index));
        if (state != .record) continue;
        const text = o.bytes(base, state.record);
        if (state.record.type_id == base.schema.entityIndex("IFCRELDEFINESBYTYPE").?) {
            if (std.mem.indexOfScalar(u64, try p.references(tmp, edit.EditOverlay.attr(text, 4).?), product) != null)
                try types.appendSlice(tmp, try p.references(tmp, edit.EditOverlay.attr(text, 5).?));
        }
    }
    for (0..2) |level| {
        for (0..o.slotHighWater()) |index| {
            const state = o.state(base, @intCast(index));
            if (state != .record) continue;
            const text = o.bytes(base, state.record);
            var sets: []const u64 = &.{};
            if (level == 0 and state.record.type_id == base.schema.entityIndex("IFCRELDEFINESBYPROPERTIES").?) {
                if (std.mem.indexOfScalar(u64, try p.references(tmp, edit.EditOverlay.attr(text, 4).?), product) != null)
                    sets = try p.references(tmp, edit.EditOverlay.attr(text, 5).?);
            } else if (level == 1 and std.mem.indexOfScalar(u64, types.items, o.idAt(base, @intCast(index))) != null) {
                sets = try p.references(tmp, edit.EditOverlay.attr(text, 5).?);
            }
            for (sets) |set| {
                const set_text = try p.record(o, base, set);
                const quoted = try std.fmt.allocPrint(tmp, "'{s}'", .{set_name});
                if (!std.mem.eql(u8, edit.EditOverlay.attr(set_text, 2).?, quoted)) continue;
                for (try p.references(tmp, edit.EditOverlay.attr(set_text, 4).?)) |property| {
                    const text_property = try p.record(o, base, property);
                    if (!std.mem.eql(u8, edit.EditOverlay.attr(text_property, 0).?, try std.fmt.allocPrint(tmp, "'{s}'", .{property_name}))) continue;
                    return .{ .set = set, .property = property, .value = edit.EditOverlay.attr(text_property, 2).? };
                }
            }
        }
    }
    return error.MissingProperty;
}
fn check(o: *edit.EditOverlay, base: edit.Base, product: u64, set_name: []const u8, property_name: []const u8, expected: []const u8) !void {
    try t.expectEqualStrings(expected, (try read(o, base, product, set_name, property_name)).value);
}
fn reopen(o: *edit.EditOverlay, base: edit.Base) !void {
    const saved = try writer.buffered(a, base, o);
    defer a.free(saved.bytes);
    var s = try open(&schemas[@backingInt(base.schema)], saved.bytes);
    defer s.deinit();
    var fresh = edit.EditOverlay.init(a, @intCast(s.count()));
    defer fresh.deinit();
    const b: edit.Base = .{ .store = &s, .schema = base.schema };
    for ([_]u64{ 10, 11, 12, 13 }) |product| {
        const set_name = if (product == 12) "Other" else "Set";
        try check(&fresh, b, product, set_name, "P", (try read(o, base, product, set_name, "P")).value);
        if (product == 10 or product == 11) try check(&fresh, b, product, "Set", "Q", (try read(o, base, product, "Set", "Q")).value);
    }
}

test "property seeded random edit sequences only named products change across shared sets and shared properties" {
    for (&schemas) |*schema| {
        var s = try initial(schema);
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = schema.* };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();

        var random = std.Random.DefaultPrng.init(0x713cc);
        var expected = [_][2]i64{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, -1 }, .{ -2, -1 } };
        for (0..160) |step| {
            const product_index = random.random().uintLessThan(usize, 4);
            const property_index = if (product_index < 2) random.random().uintLessThan(usize, 2) else 0;
            const product: u64 = 10 + @as(u64, @intCast(product_index));
            const old = try read(&o, base, product, if (product == 12) "Other" else "Set", if (property_index == 0) "P" else "Q");
            const integer: edit.values.Value = .{ .integer = @intCast(step + 1) };
            const value: edit.values.Value = .{ .typed = .{ .name = "IFCINTEGER", .value = &integer } };
            _ = try apply(&o, base, .{ .products = &.{product}, .set = old.set, .property = old.property, .value = value, .value_type = "IFCINTEGER" }, step + 100);
            expected[product_index][property_index] = @intCast(step + 1);
            for (0..4) |i| for (0..if (i < 2) @as(usize, 2) else 1) |j| {
                const wanted = expected[i][j];
                const encoded = if (wanted == 0) try a.dupe(u8, "IFCLABEL('old')") else if (wanted == -2) try a.dupe(u8, "IFCLABEL('type')") else try std.fmt.allocPrint(a, "IFCINTEGER({d})", .{wanted});
                defer a.free(encoded);
                try check(&o, base, 10 + @as(u64, @intCast(i)), if (i == 2) "Other" else "Set", if (j == 0) "P" else "Q", encoded);
            };
            if (step % 20 == 0) {
                _ = try o.undo();
                _ = try o.redo();
                try reopen(&o, base);
            }
        }
    }
}

/// One add-set transaction as the add-set helpers run it: no reference index.
fn addSet(o: *edit.EditOverlay, base: edit.Base, products: []const u64, name: []const u8, bits: *const [32]u8) !u64 {
    try o.begin();
    errdefer o.abort();
    var batch = try p.Batch.initWithoutPreparingIndex(o, base, bits);
    defer batch.deinit();
    const set = try batch.addSet(products, name, &.{.{ .name = "P", .value = changed }}, .{ .existing = 5 });
    try batch.flush();
    _ = try o.commit(base);
    return set;
}
/// Entropy whose first minted GlobalId (the set's) encodes `value`.
fn guidBits(value: u128, seed: u64) [32]u8 {
    var bits: [32]u8 = entropy(seed)[0..32].*;
    std.mem.writeInt(u128, bits[0..16], value, .big);
    return bits;
}

test "IFC2X3 limits each property or quantity definition to one type owner" {
    const rows = @as([]const []const u8, body) ++ &[_][]const u8{"#52=IFCWALLTYPE('0000000000000000000052',#5,'Other type',$,$,$,$,$,$,.NOTDEFINED.);"};
    const length: edit.values.Value = .{ .real64 = 1.5 };
    for (&schemas) |*schema| for ([_]p.SetKind{ .property, .quantity }) |kind| {
        var store = try open(schema, if (schema.* == .ifc2x3) fixture.document("IFC2X3", rows) else fixture.document("IFC4", rows));
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = schema.* };
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        const properties: []const p.Property = &.{.{ .name = "Length", .value = .{ .typed = .{ .name = "IFCLENGTHMEASURE", .value = &length } } }};
        if (schema.* == .ifc2x3) {
            try o.begin();
            var batch = try p.Batch.init(&o, base, &entropy(1));
            defer batch.deinit();
            try t.expectError(error.InvalidPropertyRequest, batch.addDefinition(kind, &.{ 50, 52 }, "New", properties, .{ .existing = 5 }));
            try t.expectEqual(52, o.last_write_failure.?.entity);
            try t.expect(o.pending == null);
            try t.expectEqual(0, o.revision);
            try t.expectEqualStrings("(#32)", edit.EditOverlay.attr(try p.record(&o, base, 50), 5).?);
        }
        // An occurrence can share with a type. IFC4 allows both types too.
        try o.begin();
        var batch = try p.Batch.init(&o, base, &entropy(2));
        defer batch.deinit();
        const products: []const u64 = if (schema.* == .ifc2x3) &.{ 10, 50 } else &.{ 10, 50, 52 };
        const set = try batch.addDefinition(kind, products, "New", properties, .{ .existing = 5 });
        try batch.flush();
        _ = try o.commit(base);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const owners = try p.referenceOwners(&o, base, set, 1, arena.allocator());
        try t.expectEqual(products.len, owners.len);
        try t.expectEqualSlices(u64, products[1..], owners[0 .. products.len - 1]);
    };
}

test "add set rejects only same-named occurrence sets, with or without the reference index" {
    for (&schemas) |*schema| for ([_]bool{ false, true }) |indexed| {
        var s = try initial(schema);
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = schema.* };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        if (indexed) try o.ensureReferenceIndexForHelper(base);
        // #10 already holds 'Set' through #40; #13 inherits 'Set' from its type only.
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 12, 10 }, "Set", &entropy(1)[0..32].*));
        try t.expectEqual(@as(u64, 10), o.last_write_failure.?.entity);
        _ = try addSet(&o, base, &.{ 13, 12 }, "Set", &entropy(2)[0..32].*);
        const first = try addSet(&o, base, &.{ 10, 11, 12 }, "New", &entropy(3)[0..32].*);
        // A second set over the same products: same name refused, another accepted.
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 13, 11 }, "New", &entropy(4)[0..32].*));
        try t.expectEqual(@as(u64, 11), o.last_write_failure.?.entity);
        const second = try addSet(&o, base, &.{ 11, 12, 10 }, "Newer", &entropy(5)[0..32].*);
        try t.expect(second > first);
        try check(&o, base, 11, "New", "P", "IFCLABEL('changed')");
        try check(&o, base, 10, "Newer", "P", "IFCLABEL('changed')");
        try t.expectEqual(indexed, o.reference_index != null);
    };
}

test "add set without the reference index finds GlobalId collisions, escaped ones included" {
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        // Decodes to '0000000000000000000AB0'.
        "#14=IFCWALL('0000000000000000000\\X\\41\\X\\420',#5,'E',$,$,$,$,$);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    // #10 has '0000000000000000000010' = 64.
    try t.expectError(error.DuplicateGlobalId, addSet(&o, base, &.{11}, "G", &guidBits(64, 1)));
    // 'A' = 10, 'B' = 11: (10 * 64 + 11) * 64.
    try t.expectError(error.DuplicateGlobalId, addSet(&o, base, &.{11}, "G", &guidBits((10 * 64 + 11) * 64, 2)));
    // A GlobalId minted earlier in this session collides as well.
    _ = try addSet(&o, base, &.{11}, "G", &guidBits(12345, 3));
    try t.expectError(error.DuplicateGlobalId, addSet(&o, base, &.{12}, "H", &guidBits(12345, 4)));
    _ = try addSet(&o, base, &.{12}, "H", &guidBits(12346, 5));
    try t.expect(o.reference_index == null);
}

test "new IDs stay above dangling base references without the reference index" {
    // #900 is dangling; '#5000' is text, not a reference.
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        "#60=IFCORGANIZATION($,'#5000',$,(#900),$);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    // The property is created first, then the set: #901 and #902.
    try t.expectEqual(@as(u64, 902), try addSet(&o, base, &.{10}, "New", &entropy(1)[0..32].*));
    try t.expectEqual(@as(?u64, 900), o.highest_base_reference);
    try t.expect(o.reference_index == null);

    // Without a dangling reference the next ID follows the largest definition.
    var plain = try initial(&schemas[1]);
    defer plain.deinit();
    const plain_base: edit.Base = .{ .store = &plain, .schema = .ifc4 };
    var fresh = edit.EditOverlay.init(a, @intCast(plain.count()));
    defer fresh.deinit();
    try t.expectEqual(@as(u64, 53), try addSet(&fresh, plain_base, &.{10}, "New", &entropy(1)[0..32].*));
}

test "eachRowOfTypes covers touched, undone-restored, and pending-staged base rows without index" {
    var s = try initial(&schemas[1]);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    // Touch #40 (rel for #10,#11 -> #30 'Set') then undo so touched_map retains #40 with cleared bit.
    try o.begin();
    try @import("checks.zig").set(&o, base, 40, 2, .{ .string = "tmp" });
    _ = try o.commit(base);
    _ = try o.undo();
    try t.expect(o.reference_index == null);
    // #10 still sees restored #40 ('Set') in touched_map with cleared bit.
    try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{10}, "Set", &entropy(9)[0..32].*));
    // Stage a pending base edit to #41 (re-point #41 from #12 to #12,#13) in the same txn as addSet.
    {
        try o.begin();
        errdefer o.abort();
        try @import("checks.zig").set(&o, base, 41, 4, .{ .list = &.{ .{ .ref = 12 }, .{ .ref = 13 } } });
        var batch = try p.Batch.initWithoutPreparingIndex(&o, base, &entropy(10)[0..32].*);
        defer batch.deinit();
        try t.expectError(error.DuplicateOccurrenceSetName, batch.addSet(&.{13}, "Other", &.{.{ .name = "P", .value = changed }}, .{ .existing = 5 }));
        o.abort();
    }
    {
        try o.begin();
        errdefer o.abort();
        try @import("checks.zig").set(&o, base, 41, 4, .{ .list = &.{ .{ .ref = 12 }, .{ .ref = 13 } } });
        var batch = try p.Batch.initWithoutPreparingIndex(&o, base, &entropy(11)[0..32].*);
        defer batch.deinit();
        _ = try batch.addSet(&.{13}, "Fresh", &.{.{ .name = "P", .value = changed }}, .{ .existing = 5 });
        try batch.flush();
        _ = try o.commit(base);
    }
    try t.expect(o.reference_index == null);
}

test "add set finds GlobalId collisions in records with trivia, not near misses" {
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        // Whitespace around the GlobalId: decoded, not compared in place.
        "#14=IFCWALL( '0000000000000000000ABC' ,#5,'E',$,$,$,$,$);",
        "#15=IFCWALL('0000000000000000000ABE',#5,'F',$,$,$,$,$);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    // 'A' = 10, 'B' = 11, 'C' = 12, 'D' = 13, 'E' = 14.
    try t.expectError(error.DuplicateGlobalId, addSet(&o, base, &.{11}, "G", &guidBits((10 * 64 + 11) * 64 + 12, 1)));
    try t.expectError(error.DuplicateGlobalId, addSet(&o, base, &.{11}, "G", &guidBits((10 * 64 + 11) * 64 + 14, 2)));
    // Same first four bytes as every record above, different GlobalId.
    _ = try addSet(&o, base, &.{11}, "G", &guidBits((10 * 64 + 11) * 64 + 13, 3));
    try t.expect(o.reference_index == null);
}

test "add set compares decoded occurrence set names across definition set lists" {
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        // 'Na\X\6De' decodes to 'Name'; 'It''s' to "It's".
        "#33=IFCPROPERTYSET('0000000000000000000033',#5,'Na\\X\\6De',$,(#21));",
        "#34=IFCPROPERTYSET('0000000000000000000034',#5,'It''s',$,(#21));",
        // A member list with trivia, and an IFC4 definition set.
        "#42=IFCRELDEFINESBYPROPERTIES('0000000000000000000042',#5,$,$,( #11 ),#33);",
        "#43=IFCRELDEFINESBYPROPERTIES('0000000000000000000043',#5,$,$,(#12),IFCPROPERTYSETDEFINITIONSET((#33,#34)));",
    });
    for ([_]bool{ false, true }) |indexed| {
        var s = try open(&schemas[1], doc);
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        if (indexed) try o.ensureReferenceIndexForHelper(base);
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{11}, "Name", &entropy(1)[0..32].*));
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 10, 12 }, "It's", &entropy(2)[0..32].*));
        try t.expectEqual(@as(u64, 12), o.last_write_failure.?.entity);
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{12}, "Name", &entropy(3)[0..32].*));
        try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{12}, "Other", &entropy(4)[0..32].*));
        // The spelled forms are other names.
        _ = try addSet(&o, base, &.{ 11, 12 }, "It''s", &entropy(5)[0..32].*);
        _ = try addSet(&o, base, &.{12}, "Na\\X\\6De", &entropy(6)[0..32].*);
        _ = try addSet(&o, base, &.{12}, "Fresh", &entropy(7)[0..32].*);
        try check(&o, base, 12, "Fresh", "P", "IFCLABEL('changed')");
    }
}

test "add set refuses products already holding two same-named sets" {
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        // #11 holds #30 'Set' through #40, and #32 'Set' here.
        "#44=IFCRELDEFINESBYPROPERTIES('0000000000000000000044',#5,$,$,(#11),#32);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 10, 11 }, "Fresh", &entropy(1)[0..32].*));
    try t.expectEqual(@as(u64, 11), o.last_write_failure.?.entity);
    _ = try addSet(&o, base, &.{10}, "Fresh", &entropy(2)[0..32].*);
}

test "canonicalRel falls back on malformed list suffixes and oversized set references" {
    const doc = fixture.document("IFC4", @as([]const []const u8, body) ++ &[_][]const u8{
        // Unrelated relationship with > u64::max definition ID must not overflow.
        "#45=IFCRELDEFINESBYPROPERTIES('0000000000000000000045',#5,$,$,(#10),#999999999999999999999999);",
        // Trailing reference glued after ')' must fall back instead of truncating at ')'.
        "#46=IFCRELDEFINESBYPROPERTIES('0000000000000000000046',#5,$,$,(#10)#11,#30);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{11}, "Set", &entropy(1)[0..32].*));
    _ = try addSet(&o, base, &.{12}, "Fresh", &entropy(2)[0..32].*);
}

/// 17 more occurrence sets on #10, 'S0'..'S16'; with `duplicate`, the last
/// is named 'S0' too.
fn manySets(comptime duplicate: bool) []const []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var lines: []const []const u8 = &.{};
        for (0..17) |i| {
            const set_name = if (duplicate and i == 16) "S0" else std.fmt.comptimePrint("S{d}", .{i});
            lines = lines ++ &[_][]const u8{
                std.fmt.comptimePrint("#{d}=IFCPROPERTYSET('{d:0>22}',#5,'{s}',$,(#21));", .{ 100 + i, 100 + i, set_name }),
                std.fmt.comptimePrint("#{d}=IFCRELDEFINESBYPROPERTIES('{d:0>22}',#5,$,$,(#10),#{d});", .{ 200 + i, 200 + i, 100 + i }),
            };
        }
        return lines;
    }
}

test "add set checks occurrence names on products with more than 16 sets" {
    inline for (.{ false, true }) |duplicate| {
        var s = try open(&schemas[1], fixture.document("IFC4", @as([]const []const u8, body) ++ comptime manySets(duplicate)));
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        if (duplicate) {
            try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 11, 10 }, "Fresh", &entropy(1)[0..32].*));
            try t.expectEqual(@as(u64, 10), o.last_write_failure.?.entity);
        } else {
            try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{ 11, 10 }, "S16", &entropy(1)[0..32].*));
            try t.expectError(error.DuplicateOccurrenceSetName, addSet(&o, base, &.{10}, "Set", &entropy(2)[0..32].*));
            _ = try addSet(&o, base, &.{ 11, 10 }, "S17", &entropy(3)[0..32].*);
            try check(&o, base, 10, "S17", "P", "IFCLABEL('changed')");
        }
    }
}

test "addSet keeps base GUID filter unsaturated and O(1) after many created roots (#129)" {
    const empty_doc = fixture.document("IFC4", &.{});
    var s = try open(&schemas[1], empty_doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    try o.prepareReferenceIndex(base, std.math.maxInt(u64));

    // Create 600 IfcWall roots one by one (enough to saturate a 1024-bit filter if delta
    // GUIDs were inserted into the base Bloom filter).
    var walls: [600]u64 = undefined;
    var guid_buf: [22]u8 = undefined;
    for (&walls, 0..) |*wall_id, i| {
        try o.begin();
        _ = try std.fmt.bufPrint(&guid_buf, "{d:0>22}", .{1000 + i});
        wall_id.* = try o.createTyped(base, "IFCWALL", &.{ .{ .string = &guid_buf }, .omitted, .{ .string = "W" }, .omitted, .omitted, .omitted, .omitted, .omitted, .omitted });
        _ = try o.commit(base);
    }

    // Add 30 property sets with unique GUIDs: base filter stays clean, so verifyMinted
    // never falls back to scanning all 600+ roots.
    try o.reference_index.?.sync(&o, base);
    const scanned_before = o.reference_index.?.info.scanned_bodies;
    for (0..30) |i| {
        var bits: [32]u8 = @splat(0);
        std.mem.writeInt(u64, bits[8..16], 900_000 + i * 2, .big);
        std.mem.writeInt(u64, bits[24..32], 900_000 + i * 2 + 1, .big);
        try o.begin();
        var batch = try p.Batch.init(&o, base, &bits);
        defer batch.deinit();
        _ = try batch.addSet(&.{walls[i]}, "Pset_Wall", &.{.{ .name = "P", .value = changed }}, .omitted);
        try batch.flush();
        _ = try o.commit(base);
    }
    const scanned_after = o.reference_index.?.info.scanned_bodies;
    // Each addSet creates 3 records (property + pset + rel) synced incrementally -> ~90 bodies, not 30 * 600.
    try t.expect(scanned_after - scanned_before < 200);
    // Base filter must still reject fresh GUIDs because base has zero roots.
    try t.expect(!o.reference_index.?.mayHaveBaseGuid("0000000000000000001000".*));
    try t.expect(o.reference_index.?.mayHaveGuid("0000000000000000001000".*));

    // Colliding with an existing created root's GlobalId must still be rejected.
    var dup_bits: [32]u8 = @splat(0);
    std.mem.writeInt(u64, dup_bits[8..16], 900_000, .big); // Matches first minted pset GUID
    std.mem.writeInt(u64, dup_bits[24..32], 999_999, .big);
    try o.begin();
    var dup_batch = try p.Batch.init(&o, base, &dup_bits);
    defer dup_batch.deinit();
    _ = try dup_batch.addSet(&.{walls[100]}, "Pset_Dup", &.{.{ .name = "P", .value = changed }}, .omitted);
    try t.expectError(error.DuplicateGlobalId, dup_batch.flush());
    o.abort();
}

test "referenceOwners handles comments before '(' and malformed 7-attr relations (#184)" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCPERSON($,$,'Author',$,$,$,$,$);",
        "#2=IFCORGANIZATION($,'Org',$,$,$);",
        "#3=IFCPERSONANDORGANIZATION(#1,#2,$);",
        "#4=IFCPROPERTYSET('0000000000000000000004',#11,'Set',$,(#20));",
        "#11=IFCOWNERHISTORY(#3,#12,$,.ADDED.,$,$,$,0);",
        "#12=IFCAPPLICATION(#2,'1','Test','Test');",
        "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);",
        "#50=IFCWALLTYPE('0000000000000000000050',#11,'Type',$,$,(#4),$,$,$,.NOTDEFINED.);",
        "#100=IFCWALL('0000000000000000000100',#11,'W1',$,$,$,$,$);",
        "#101=IFCWALL('0000000000000000000101',#11,'W2',$,$,$,$,$);",
        "#102=IFCWALL('0000000000000000000102',#11,'W3',$,$,$,$,$);",
        "#500=IFCWALL('0000000000000000000500',#11,'Extra',$,$,$,$,$);",
        // Comment containing `('` before the real argument list on both relationship kinds.
        "#5=IFCRELDEFINESBYPROPERTIES/*('*/('0000000000000000000005',#11,$,$,(#100),#4);",
        "#6=IFCRELDEFINESBYTYPE/*('*/('0000000000000000000006',#11,$,$,(#101),#50);",
        // Malformed 7-attribute relationship: attr 5 is #4, bogus attr 6 is #500.
        "#7=IFCRELDEFINESBYPROPERTIES('0000000000000000000007',#11,$,$,(#102),#4,#500);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();

    // #11 is OwnerHistory (attr 1), never a related product or assigned-type target.
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 11, 3, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 11, 4, tmp));

    // #100 -> prop rel #5; #101 -> assigned type #50.
    try t.expectEqualSlices(u64, &.{5}, try p.referenceOwners(&o, base, 100, 3, tmp));
    try t.expectEqualSlices(u64, &.{50}, try p.referenceOwners(&o, base, 101, 4, tmp));

    // Malformed 7-attr rel #7: #102 is product, #4 is property set (not product), #500 is neither.
    try t.expectEqualSlices(u64, &.{7}, try p.referenceOwners(&o, base, 102, 3, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 4, 3, tmp));
    try t.expectEqualSlices(u64, &.{ 5, 7, 50 }, try p.referenceOwners(&o, base, 4, 1, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 500, 3, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 500, 1, tmp));
}

test "referenceOwners caches large shared relations with trailing comments or IFCPROPERTYSETDEFINITIONSET (#184)" {
    const doc = fixture.document("IFC4", &.{
        "#4=IFCPROPERTYSET('0000000000000000000004',$,'SetA',$,(#20));",
        "#5=IFCPROPERTYSET('0000000000000000000005',$,'SetB',$,(#20));",
        "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);",
        "#100=IFCWALL('0000000000000000000100',$,'W0',$,$,$,$,$);",
        "#101=IFCWALL('0000000000000000000101',$,'W1',$,$,$,$,$);",
        "#102=IFCWALL('0000000000000000000102',$,'W2',$,$,$,$,$);",
        "#103=IFCWALL('0000000000000000000103',$,'W3',$,$,$,$,$);",
        "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#100,#101),#4)/* trailing comment */;",
        "#41=IFCRELDEFINESBYPROPERTIES('0000000000000000000041',$,$,$,(#102,#103),IFCPROPERTYSETDEFINITIONSET((#5)));",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();

    // Outside and inside a transaction, both forms return exact owners and populate rel6_cache.
    for ([_]bool{ false, true }) |in_tx| {
        if (in_tx) try o.begin();
        defer if (in_tx) o.abort();
        for ([_]u64{ 100, 101 }) |wid| {
            try t.expectEqualSlices(u64, &.{40}, try p.referenceOwners(&o, base, wid, 3, tmp));
        }
        for ([_]u64{ 102, 103 }) |wid| {
            try t.expectEqualSlices(u64, &.{41}, try p.referenceOwners(&o, base, wid, 3, tmp));
        }
        try t.expectEqualSlices(u64, &.{40}, try p.referenceOwners(&o, base, 4, 1, tmp));
        try t.expectEqualSlices(u64, &.{41}, try p.referenceOwners(&o, base, 5, 1, tmp));
    }
}

test "referenceOwners rejects refs in malformed nested-comment prefix before '(' (#184)" {
    const doc = fixture.document("IFC4", &.{
        "#4=IFCPROPERTYSET('0000000000000000000004',$,'Set',$,(#20));",
        "#20=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);",
        "#50=IFCWALLTYPE('0000000000000000000050',$,'Type',$,$,(#4),$,$,$,.NOTDEFINED.);",
        "#100=IFCWALL('0000000000000000000100',$,'W1',$,$,$,$,$);",
        "#102=IFCWALL('0000000000000000000102',$,'W2',$,$,$,$,$);",
        // STEP comments do not nest: `#102` sits outside the closed comment before `(`.
        "#5=IFCRELDEFINESBYPROPERTIES/* outer /* inner */ #102 */('0000000000000000000005',$,$,$,(#100),#4);",
        "#6=IFCRELDEFINESBYTYPE/* outer /* inner */ #102 */('0000000000000000000006',$,$,$,(#100),#50);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();

    // #100 is in RelatedObjects; #102 appears only in the malformed prefix before `(`.
    try t.expectEqualSlices(u64, &.{5}, try p.referenceOwners(&o, base, 100, 3, tmp));
    try t.expectEqualSlices(u64, &.{50}, try p.referenceOwners(&o, base, 100, 4, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 102, 3, tmp));
    try t.expectEqualSlices(u64, &.{}, try p.referenceOwners(&o, base, 102, 4, tmp));
}

test "rel6_cache keeps stride-32 and stride-64 alternating property/type relations resident (#184)" {
    for ([_]usize{ 32, 64 }) |stride| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try buf.appendSlice(a, "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('t','2026',('a'),('a'),'a','a','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
        try buf.appendSlice(a, "#1=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('old'),$);\n");
        try buf.appendSlice(a, "#2=IFCPROPERTYSET('0000000000000000000002',$,'Set',$,(#1));\n");
        try buf.appendSlice(a, "#3=IFCWALLTYPE('0000000000000000000003',$,'T',$,$,(#2),$,$,$,.NOTDEFINED.);\n");
        // Put prop rel at row 3, then `stride - 1` walls/points, then type rel at row `3 + stride`.
        try buf.appendSlice(a, "#4=IFCRELDEFINESBYPROPERTIES('0000000000000000000004',$,$,$,(#100,#101,#102,#103),#2);\n");
        for (0..stride - 1) |k| {
            var line_buf: [96]u8 = undefined;
            const id = 100 + k;
            const line = try std.fmt.bufPrint(&line_buf, "#{d}=IFCWALL('{d:0>22}',$,'W{d}',$,$,$,$,$);\n", .{ id, id, k });
            try buf.appendSlice(a, line);
        }
        try buf.appendSlice(a, "#5=IFCRELDEFINESBYTYPE('0000000000000000000005',$,$,$,(#100,#101,#102,#103),#3);\n");
        try buf.appendSlice(a, "ENDSEC;\nEND-ISO-10303-21;\n");

        var s = try open(&schemas[1], buf.items);
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();

        const row_prop = try p.rowFor(&o, base, 4);
        const row_type = try p.rowFor(&o, base, 5);
        try t.expectEqual(stride, row_type - row_prop);

        // Alternate product and assigned-type lookups; both rows must remain cached simultaneously.
        for ([_]u64{ 100, 101, 102, 103 }) |wid| {
            try t.expectEqualSlices(u64, &.{4}, try p.referenceOwners(&o, base, wid, 3, tmp));
            try t.expectEqualSlices(u64, &.{3}, try p.referenceOwners(&o, base, wid, 4, tmp));
        }
        var cached_prop = false;
        var cached_type = false;
        for (o.rel6_cache) |set| {
            for (set) |entry| {
                if (entry.revision == o.revision and entry.storage_generation == o.storage_generation and entry.valid) {
                    if (entry.row == row_prop) cached_prop = true;
                    if (entry.row == row_type) cached_type = true;
                }
            }
        }
        try t.expect(cached_prop);
        try t.expect(cached_type);
    }
}

test "editValue edits property set in place despite template, declares, or association metadata (#136)" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'Template',$,$,$,$,$,$);",
        "#10=IFCPUMP('0000000000000000000010',$,'Pump1',$,$,$,$,$,$);",
        "#11=IFCPUMP('0000000000000000000011',$,'Pump2',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('SerialNumber',$,IFCIDENTIFIER('OLD'),$);",
        "#21=IFCPROPERTYSET('0000000000000000000021',$,'Client_Asset',$,(#20));",
        "#22=IFCRELDEFINESBYPROPERTIES('0000000000000000000022',$,$,$,(#10),#21);",
        "#30=IFCSIMPLEPROPERTYTEMPLATE('0000000000000000000030',$,'SerialNumber',$,.P_SINGLEVALUE.,$,$,$,$,$,$,$);",
        "#31=IFCPROPERTYSETTEMPLATE('0000000000000000000031',$,'Client_Asset',$,$,$,(#30));",
        "#32=IFCRELDEFINESBYTEMPLATE('0000000000000000000032',$,$,$,(#21),#31);",
        "#33=IFCRELDECLARES('0000000000000000000033',$,$,$,#1,(#21));",
        "#34=IFCDOCUMENTREFERENCE($,$,'Manual',$,$);",
        "#35=IFCRELASSOCIATESDOCUMENT('0000000000000000000035',$,$,$,(#21),#34);",
        "#36=IFCCLASSIFICATIONREFERENCE($,'A.1','Code',$,$,$);",
        "#37=IFCRELASSOCIATESCLASSIFICATION('0000000000000000000037',$,$,$,(#21),#36);",
        // Shared set across two pumps with template metadata: only-this must still split.
        "#40=IFCPROPERTYSINGLEVALUE('SerialNumber',$,IFCIDENTIFIER('SHARED'),$);",
        "#41=IFCPROPERTYSET('0000000000000000000041',$,'Shared_Asset',$,(#40));",
        "#42=IFCRELDEFINESBYPROPERTIES('0000000000000000000042',$,$,$,(#10,#11),#41);",
        "#43=IFCRELDEFINESBYTEMPLATE('0000000000000000000043',$,$,$,(#41),#31);",
    });
    for ([_]bool{ false, true }) |indexed| {
        for ([_]p.Scope{ .products, .shared_definition }) |scope| {
            var s = try open(&schemas[1], doc);
            defer s.deinit();
            const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
            var o = edit.EditOverlay.init(a, @intCast(s.count()));
            defer o.deinit();
            if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();

            const raw_new: edit.values.Value = .{ .string = "NEW" };
            const val_new: edit.values.Value = .{ .typed = .{ .name = "IFCIDENTIFIER", .value = &raw_new } };
            const resulting_set = try apply(&o, base, .{
                .products = &.{10},
                .set = 21,
                .property = 20,
                .value = val_new,
                .scope = scope,
            }, 1);
            try t.expectEqual(@as(u64, 21), resulting_set);
            try check(&o, base, 10, "Client_Asset", "SerialNumber", "IFCIDENTIFIER('NEW')");
            // Template still points to #21.
            try t.expectEqualStrings("(#21)", edit.EditOverlay.attr(try p.record(&o, base, 32), 4).?);

            // Undo/redo restores OLD and re-applies NEW in place.
            _ = try o.undo();
            try check(&o, base, 10, "Client_Asset", "SerialNumber", "IFCIDENTIFIER('OLD')");
            _ = try o.redo();
            try check(&o, base, 10, "Client_Asset", "SerialNumber", "IFCIDENTIFIER('NEW')");
        }

        // Negative control: shared pset across two products with template still splits for .products.
        var s = try open(&schemas[1], doc);
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();
        const split_set = try apply(&o, base, .{
            .products = &.{10},
            .set = 41,
            .property = 40,
            .value = .{ .string = "PUMP1_ONLY" },
            .scope = .products,
        }, 2);
        try t.expect(split_set != 41);
        try check(&o, base, 10, "Shared_Asset", "SerialNumber", "IFCIDENTIFIER('PUMP1_ONLY')");
        try check(&o, base, 11, "Shared_Asset", "SerialNumber", "IFCIDENTIFIER('SHARED')");
    }

    // OOM safety for in-place metadata pset edit.
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    const oom = struct {
        fn run(alloc: std.mem.Allocator, b: edit.Base) !void {
            var ov = edit.EditOverlay.init(alloc, @intCast(b.store.count()));
            defer ov.deinit();
            try ov.begin();
            errdefer ov.abort();
            var batch = try p.Batch.init(&ov, b, &entropy(7));
            defer batch.deinit();
            const out_set = try batch.editValue(.{ .products = &.{10}, .set = 21, .property = 20, .value = .{ .string = "NEW" } });
            try batch.flush();
            _ = try ov.commit(b);
            try t.expectEqual(@as(u64, 21), out_set);
        }
    };
    try t.checkAllAllocationFailures(a, oom.run, .{base});
}

test "Batch.editValue accepts plain scalar values preserving or applying wrapper types (#139)" {
    const doc = fixture.document("IFC4", &.{
        "#10=IFCPUMP('0000000000000000000010',$,'Pump',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Full',$,IFCIDENTIFIER('A'),$);",
        "#21=IFCPROPERTYSINGLEVALUE('Empty',$,$,$);",
        "#22=IFCPROPERTYSINGLEVALUE('Count',$,IFCINTEGER(1),$);",
        "#23=IFCPROPERTYSINGLEVALUE('Flag',$,IFCBOOLEAN(.F.),$);",
        "#24=IFCPROPERTYSINGLEVALUE('Length',$,IFCLENGTHMEASURE(1.5),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Set',$,(#20,#21,#22,#23,#24));",
        "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10),#30);",
    });
    var s = try open(&schemas[1], doc);
    defer s.deinit();
    const base: edit.Base = .{ .store = &s, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, @intCast(s.count()));
    defer o.deinit();

    // Plain values preserve existing IFC wrappers.
    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 20, .value = .{ .string = "E" } }, 1);
    try check(&o, base, 10, "Set", "Full", "IFCIDENTIFIER('E')");

    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 22, .value = .{ .integer = 42 } }, 2);
    try check(&o, base, 10, "Set", "Count", "IFCINTEGER(42)");

    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 23, .value = .{ .boolean = true } }, 3);
    try check(&o, base, 10, "Set", "Flag", "IFCBOOLEAN(.T.)");

    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 24, .value = .{ .real64 = 2.25 } }, 4);
    try check(&o, base, 10, "Set", "Length", "IFCLENGTHMEASURE(2.25)");

    // Mismatched plain scalar kind against existing wrapper is rejected.
    try t.expectError(error.WriteCheckFailed, apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 20, .value = .{ .integer = 7 } }, 5));

    // Empty property rejects plain value without value_type, accepts plain value with value_type, and accepts TypedValue.
    try t.expectError(error.ExpectedTypedPropertyValue, apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 21, .value = .{ .string = "X" } }, 6));
    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 21, .value = .{ .string = "X" }, .value_type = "IFCIDENTIFIER" }, 7);
    try check(&o, base, 10, "Set", "Empty", "IFCIDENTIFIER('X')");

    // Creating a new property with plain value + value_type succeeds.
    _ = try apply(&o, base, .{ .products = &.{10}, .set = 30, .property = 0, .create_name = "Added", .value = .{ .string = "hello" }, .value_type = "IFCLABEL" }, 8);
    try check(&o, base, 10, "Set", "Added", "IFCLABEL('hello')");
}

test "enumerated properties preserve typed choices and isolate shared definitions" {
    const original: []const []const u8 = body;
    const rows = original[0..9].* ++ [_][]const u8{
        "#19=IFCPROPERTYENUMERATION('Measures',(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(2.50)),#18);",
        "#18=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#20=IFCPROPERTYENUMERATEDVALUE('P','keep',(IFCLENGTHMEASURE(1.)),#19);",
    } ++ original[10..original.len].*;
    for (&schemas) |*schema| {
        var s = try open(schema, if (schema.* == .ifc2x3) fixture.document("IFC2X3", &rows) else fixture.document("IFC4", &rows));
        defer s.deinit();
        const base: edit.Base = .{ .store = &s, .schema = schema.* };
        var o = edit.EditOverlay.init(a, @intCast(s.count()));
        defer o.deinit();
        const definition = try a.dupe(u8, try p.record(&o, base, 19));
        defer a.free(definition);
        var request: p.Edit = .{ .products = &.{10}, .set = 30, .property = 20, .value = .{ .real64 = 3.5 } };
        try t.expectError(error.WriteCheckFailed, apply(&o, base, request, 1));
        try t.expectEqual(.invalid_value, o.last_write_failure.?.reason);
        request.value = .{ .real64 = 2.5 };
        request.value_type = "IFCREAL";
        try t.expectError(error.WriteCheckFailed, apply(&o, base, request, 2));
        try t.expectEqual(.property_type_change, o.last_write_failure.?.reason);
        request.value_type = null;
        const set = try apply(&o, base, request, 3);
        const selected = try read(&o, base, 10, "Set", "P");
        try t.expect(set != 30 and selected.set == set and selected.property != 20);
        try t.expectEqualStrings("(IFCLENGTHMEASURE(2.5))", selected.value);
        const prop = try p.record(&o, base, selected.property);
        try t.expectEqualStrings("'keep'", edit.EditOverlay.attr(prop, 1).?);
        try t.expectEqualStrings("#19", edit.EditOverlay.attr(prop, 3).?);
        try t.expectEqualStrings(definition, try p.record(&o, base, 19));
        try check(&o, base, 11, "Set", "P", "(IFCLENGTHMEASURE(1.))");
        try check(&o, base, 12, "Other", "P", "(IFCLENGTHMEASURE(1.))");
        _ = try o.undo();
        try check(&o, base, 10, "Set", "P", "(IFCLENGTHMEASURE(1.))");
        _ = try o.redo();
        try reopen(&o, base);
    }
}
