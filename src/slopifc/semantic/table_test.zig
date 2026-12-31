const std = @import("std");
const properties = @import("property_table.zig");
const columns = @import("column_table.zig");
const table_values = @import("table_values.zig");
const reader = @import("reader.zig");
const NativeFile = @import("../native_file.zig").NativeFile;
const session = @import("../native_edit_session.zig");
const native = @import("../native_edit_abi.zig");
const tables = @import("../native_edit_tables.zig");
const table_abi = @import("table_abi.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const document = @import("../testing/step_fixture.zig").document;
const a = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

// ------------------------------------------------------------ readable form

fn writeText(out: *std.Io.Writer, data: table_values.Data, text: table_values.Text) !void {
    try out.writeAll(data.text.items[text.offset..][0..text.len]);
}
fn writeSymbol(out: *std.Io.Writer, data: table_values.Data, symbol: u32) !void {
    try writeText(out, data, data.symbols.items[symbol]);
}
fn writeValue(out: *std.Io.Writer, data: table_values.Data, value: table_values.Value) std.Io.Writer.Error!void {
    if (value.measure != table_values.none) {
        try writeSymbol(out, data, value.measure);
        try out.writeByte(':');
    }
    switch (value.kind) {
        .omitted => try out.writeByte('$'),
        .derived => try out.writeByte('*'),
        .missing => try out.writeByte('?'),
        .integer => try out.print("{d}", .{@as(i64, @bitCast(value.payload))}),
        .real => try out.print("{d}r", .{@as(f64, @bitCast(value.payload))}),
        .reference => try out.print("#{d}", .{value.payload}),
        .string => {
            try out.writeByte('\'');
            try writeText(out, data, value.text);
            try out.writeByte('\'');
        },
        .string_bytes => try out.print("bytes[{d}]", .{value.text.len}),
        .enumeration => {
            try out.writeByte('.');
            try writeText(out, data, value.text);
            try out.writeByte('.');
        },
        .binary => try out.print("{d}bits/{x}", .{ value.payload, data.text.items[value.text.offset..][0..value.text.len] }),
        .list, .typed => {
            const first: u32 = @truncate(value.payload);
            const count: u32 = @intCast(value.payload >> 32);
            try out.writeByte('(');
            for (data.values.items[first..][0..count], 0..) |item, i| {
                if (i != 0) try out.writeByte(' ');
                try writeValue(out, data, item);
            }
            try out.writeByte(')');
        },
    }
}
fn writeUnit(out: *std.Io.Writer, table: properties.Table, unit: u32) !void {
    if (unit == table_values.none) return;
    const row = table.units.items[unit];
    try out.writeAll(" [");
    try writeSymbol(out, table.data, row.type);
    inline for (.{ row.unit_type, row.prefix, row.name }) |text| {
        try out.writeByte(' ');
        try writeText(out, table.data, text);
    }
    try out.writeByte(']');
}
fn writeProperty(out: *std.Io.Writer, table: properties.Table, position: u32, depth: usize) std.Io.Writer.Error!void {
    const property = table.properties.items[position];
    try out.splatByteAll(' ', depth);
    try writeText(out, table.data, property.name);
    try out.print(" {s}", .{@tagName(property.kind)});
    for (table.data.values.items[property.first_value..][0..property.value_count]) |value| {
        try out.writeByte(' ');
        try writeValue(out, table.data, value);
    }
    try writeUnit(out, table, property.unit);
    try writeUnit(out, table, property.defined_unit);
    try out.writeByte('\n');
    for (table.members.items[property.first_member..][0..property.member_count]) |member| try writeProperty(out, table, member, depth + 1);
}
/// Every product with its sets, properties and values, one per line.
fn describe(table: properties.Table) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    const out = &buffer.writer;
    for (table.products.items) |product| {
        try out.print("#{d}\n", .{product.id});
        for (table.assignments.items[product.first_assignment..][0..product.assignment_count]) |assignment| {
            const set = table.sets.items[assignment.set];
            try out.print("by {d} type {d}: ", .{ assignment.relationship_id, assignment.type_id });
            try writeSymbol(out, table.data, set.type);
            try out.print(" #{d}", .{set.id});
            if (set.name.len != 0) try out.writeByte(' ');
            try writeText(out, table.data, set.name);
            try out.writeByte('\n');
            for (table.members.items[set.first_member..][0..set.member_count]) |member| try writeProperty(out, table, member, 1);
        }
    }
    try out.print("skipped {d}\n", .{table.data.skipped});
    return buffer.toOwnedSlice();
}
fn expectTable(expected: []const u8, table: properties.Table) !void {
    const actual = try describe(table);
    defer a.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}
fn expectSameData(expected: table_values.Data, actual: table_values.Data) !void {
    try std.testing.expectEqualStrings(expected.text.items, actual.text.items);
    try std.testing.expectEqualSlices(table_values.Text, expected.symbols.items, actual.symbols.items);
    try std.testing.expectEqualSlices(table_values.Value, expected.values.items, actual.values.items);
    try expectEqual(expected.skipped, actual.skipped);
}
fn expectSame(expected: properties.Table, actual: properties.Table) !void {
    inline for (.{ "products", "assignments", "sets", "members", "properties", "units" }) |name| {
        const rows = @field(expected, name).items;
        try std.testing.expectEqualSlices(std.meta.Elem(@TypeOf(rows)), rows, @field(actual, name).items);
    }
    try expectSameData(expected.data, actual.data);
}

// ----------------------------------------------------------------- sources

fn fixture(comptime release: []const u8, comptime extra: []const u8) []const u8 {
    const old = comptime std.mem.eql(u8, release, "IFC2X3");
    const tail = if (old) "" else ",$";
    return document(release, &.{
        "#1=IFCWALL('wall',$,$,$,$,$,$,$" ++ tail ++ ");",
        "#2=IFCWALLTYPE('type',$,$,$,$,(#11),$,$,$,.STANDARD.);",
        "#3=IFCWALL('second',$,$,$,$,$,$,$" ++ tail ++ ");",
        "#4=IFCWALL('bare',$,$,$,$,$,$,$" ++ tail ++ ");",
        "#10=IFCPROPERTYSET('direct',$,'Pset',$,(#20,#21,#22,#23,#27,#28));",
        "#11=IFCPROPERTYSET('inherited',$,'Type Pset',$,(#24));",
        "#12=IFCELEMENTQUANTITY('q',$,'Quantities',$,$,(#25,#29));",
        "#13=IFCDOORLININGPROPERTIES('d',$,'Lining',$,50.,$,$,$,$,$,$,$,$,$,$" ++ (if (old) "" else ",$,$") ++ ");",
        "#20=IFCPROPERTYSINGLEVALUE('Name',$,IFCLABEL /* ( ) */ ('It''s \\X2\\03BB\\X0\\'),$);",
        "#21=IFCPROPERTYENUMERATEDVALUE('Choice',$,(IFCLENGTHMEASURE(1.)),#26);",
        "#22=IFCPROPERTYTABLEVALUE('Table',$,(IFCLENGTHMEASURE(1.)),(IFCMASSMEASURE(2.),IFCMASSMEASURE(3.)),$,#40,#41" ++ (if (old) "" else ",.LINEAR.") ++ ");",
        "#23=IFCCOMPLEXPROPERTY('Group',$,'Usage',(#20,#27));",
        "#24=IFCPROPERTYBOUNDEDVALUE('Bounded',$,IFCLENGTHMEASURE(3.),$,#40" ++ (if (old) "" else ",IFCLENGTHMEASURE(2.)") ++ ");",
        "#25=IFCQUANTITYLENGTH('Length',$,#40,12." ++ tail ++ ");",
        "#26=IFCPROPERTYENUMERATION('Choices',(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(2.)),#40);",
        "#27=IFCPROPERTYLISTVALUE('List',$,(IFCINTEGER(-9223372036854775808),IFCBOOLEAN(.T.)),$);",
        "#28=IFCPROPERTYREFERENCEVALUE('Reference',$,'use',#42);",
        "#29=IFCPHYSICALCOMPLEXQUANTITY('Layer',$,(#25),'layer',$,$);",
        "#40=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
        "#41=IFCCONTEXTDEPENDENTUNIT(#43,.MASSUNIT.,'stone');",
        "#42=IFCPERSON($,'Doe',$,$,$,$,$,$);",
        "#43=IFCDIMENSIONALEXPONENTS(0,1,0,0,0,0,0);",
        "#100=IFCRELDEFINESBYPROPERTIES('p1',$,$,$,(#1,#3),#10);",
        "#101=IFCRELDEFINESBYPROPERTIES('p2',$,$,$,(#1),#10);",
        "#102=IFCRELDEFINESBYPROPERTIES('q',$,$,$,(#1),#12);",
        "#103=IFCRELDEFINESBYTYPE('t',$,$,$,(#1),#2);",
        "#104=IFCRELDEFINESBYPROPERTIES('l',$,$,$,(#3),#13);",
        extra,
    });
}

const pset =
    \\ Name single IFCLABEL:'It's λ'
    \\ Choice enumerated (IFCLENGTHMEASURE:1r) #26 [IFCSIUNIT LENGTHUNIT MILLI METRE]
    \\ Table table (IFCLENGTHMEASURE:1r) (IFCMASSMEASURE:2r IFCMASSMEASURE:3r) $ {s} $ [IFCSIUNIT LENGTHUNIT MILLI METRE] [IFCCONTEXTDEPENDENTUNIT MASSUNIT  stone]
    \\ Group complex 'Usage' $
    \\  Name single IFCLABEL:'It's λ'
    \\  List list (IFCINTEGER:-9223372036854775808 IFCBOOLEAN:.T.)
    \\ List list (IFCINTEGER:-9223372036854775808 IFCBOOLEAN:.T.)
    \\ Reference reference {s}
    \\
;

fn everyKind(comptime old: bool) []const u8 {
    const set = comptime std.fmt.comptimePrint(pset, .{ if (old) "?" else ".LINEAR.", "#42 'use' $" });
    return "#1\nby 103 type 2: IFCPROPERTYSET #11 Type Pset\n Bounded bounded IFCLENGTHMEASURE:3r $ " ++ (if (old) "?" else "IFCLENGTHMEASURE:2r") ++ " $ [IFCSIUNIT LENGTHUNIT MILLI METRE]\n" ++
        "by 100 type 0: IFCPROPERTYSET #10 Pset\n" ++ set ++
        "by 101 type 0: IFCPROPERTYSET #10 Pset\n" ++ set ++
        \\by 102 type 0: IFCELEMENTQUANTITY #12 Quantities
        \\ Length quantity 12r [IFCSIUNIT LENGTHUNIT MILLI METRE]
        \\ Layer complex_quantity 'layer' $ $ $
        \\  Length quantity 12r [IFCSIUNIT LENGTHUNIT MILLI METRE]
        \\
    ++ "#3\nby 100 type 0: IFCPROPERTYSET #10 Pset\n" ++ set ++
        "by 104 type 0: IFCDOORLININGPROPERTIES #13 Lining\n LiningDepth attribute 50r\n";
}

test "every property kind is read with its values and units" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        const schema = Schema.forName(release).?;
        const source = fixture(release, "");
        const compact = try NativeFile.openBytes(a, source);
        defer compact.close();
        var table = try properties.build(a, schema, compact.records(), null, .{}, null);
        defer table.deinit();
        const text = try describe(table);
        defer a.free(text);
        const start = comptime everyKind(std.mem.eql(u8, release, "IFC2X3"));
        try std.testing.expectEqualStrings(start, text[0..@min(start.len, text.len)]);
        try std.testing.expect(std.mem.endsWith(u8, text, "#4\nskipped 0\n"));
        // Shared definitions are in the table once.
        try expectEqual(@as(usize, 4), table.sets.items.len);
        try expectEqual(@as(usize, 2), table.units.items.len);

        // Selections keep their order and repeats, and may name a type object.
        var direct = try properties.build(a, schema, compact.records(), &.{ 4, 1, 1, 2 }, .{ .include_type = false }, null);
        defer direct.deinit();
        for ([_]u32{ 0, 3, 3, 1 }, [_]u64{ 4, 1, 1, 2 }, direct.products.items) |count, id, product| {
            try expectEqual(id, product.id);
            try expectEqual(count, product.assignment_count);
        }
        try expectError(error.UnknownEntity, properties.build(a, schema, compact.records(), &.{ 1, 999 }, .{}, null));
    }
}

test "malformed records are skipped, counted and leave the rest of the table" {
    const source = document("IFC4", &.{
        "#1=IFCWALL('wall',$,$,$,$,$,$,$,$);",
        "#2=IFCWALLTYPE('type',$,$,$,$,(#999,#10,#1),$,$,$,.STANDARD.);", // 2: dangling, not a set
        "#10=IFCPROPERTYSET('a',$,'A',$,(#20,#998,#1,'text',#21,#22,#23,#24));", // 3
        "#11=IFCPROPERTYSET('b',$,'B',$,$);", // 1: no list
        "#12=IFCPROPERTYSET('c',$,$,$,(#20));",
        "#13=IFCPROPERTYSET('d',$,'D',$,(#20));",
        "#20=IFCPROPERTYSINGLEVALUE('Dangling unit',$,IFCREAL(1.),#997);", // 1
        "#21=IFCPROPERTYSINGLEVALUE('Short',$);", // 2: value and unit
        "#22=IFCPROPERTYSINGLEVALUE('Wrong unit',$,IFCTEXT('x'),#1);", // 1
        "#23=IFCPROPERTYENUMERATEDVALUE('Dangling enumeration',$,(IFCLABEL('y')),#996);", // 1
        "#24=IFCPROPERTYREFERENCEVALUE('Dangling value',$,$,#995);", // kept as authored
        "#100=IFCRELDEFINESBYPROPERTIES('1',$,$,$,(#1,#994),#10);", // 1
        "#101=IFCRELDEFINESBYPROPERTIES('2',$,$,$,(#1),#993);", // 1
        "#102=IFCRELDEFINESBYPROPERTIES('3',$,$,$,(#1),#11);",
        "#103=IFCRELDEFINESBYPROPERTIES('4',$,$,$,(#1),IFCPROPERTYSETDEFINITIONSET((#12,#13)));",
        "#104=IFCRELDEFINESBYPROPERTIES('5',$,$,$,$,#12);", // 1
        "#105=IFCRELDEFINESBYTYPE('6',$,$,$,(#1),#10);", // 1: not a type
        "#106=IFCRELDEFINESBYTYPE('7',$,$,$,(#1),#2);",
    });
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    var table = try properties.build(a, .ifc4, file.records(), null, .{}, null);
    defer table.deinit();
    try expectTable(
        \\#1
        \\by 106 type 2: IFCPROPERTYSET #10 A
        \\ Dangling unit single IFCREAL:1r
        \\ Short single ?
        \\ Wrong unit single IFCTEXT:'x'
        \\ Dangling enumeration enumerated (IFCLABEL:'y') #996
        \\ Dangling value reference #995 $ $
        \\by 100 type 0: IFCPROPERTYSET #10 A
        \\ Dangling unit single IFCREAL:1r
        \\ Short single ?
        \\ Wrong unit single IFCTEXT:'x'
        \\ Dangling enumeration enumerated (IFCLABEL:'y') #996
        \\ Dangling value reference #995 $ $
        \\by 102 type 0: IFCPROPERTYSET #11 B
        \\by 103 type 0: IFCPROPERTYSET #12
        \\ Dangling unit single IFCREAL:1r
        \\by 103 type 0: IFCPROPERTYSET #13 D
        \\ Dangling unit single IFCREAL:1r
        \\skipped 15
        \\
    , table);
}

test "shared nested properties stay linear and cycles are cut" {
    var source: std.Io.Writer.Allocating = .init(a);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#1=IFCWALL('wall',$,$,$,$,$,$,$,$);\n#2=IFCRELDEFINESBYPROPERTIES('r',$,$,$,(#1),#3);\n" ++
        "#3=IFCPROPERTYSET('s',$,'S',$,(#100,#200,#201,#300));\n#4=IFCPROPERTYSINGLEVALUE('Leaf',$,IFCREAL(1.),$);\n");
    // Each level holds the next one ten times: 10^30 paths as a tree.
    for (100..130) |id| {
        try out.print("#{d}=IFCCOMPLEXPROPERTY('N',$,'u',(", .{id});
        for (0..10) |i| try out.print("{s}#{d}", .{ if (i == 0) "" else ",", if (id == 129) 4 else id + 1 });
        try out.writeAll("));\n");
    }
    try out.writeAll("#200=IFCCOMPLEXPROPERTY('Self',$,'u',(#4,#200));\n" ++
        "#201=IFCCOMPLEXPROPERTY('Pair',$,'u',(#202,#4));\n#202=IFCCOMPLEXPROPERTY('Other',$,'u',(#201));\n");
    // One level more than the limit.
    for (300..301 + properties.max_nesting) |id| try out.print("#{d}=IFCCOMPLEXPROPERTY('Deep',$,'u',(#{d}));\n", .{ id, if (id == 300 + properties.max_nesting) 4 else id + 1 });
    try out.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    const file = try NativeFile.openBytes(a, source.written());
    defer file.close();
    var table = try properties.build(a, .ifc4, file.records(), null, .{}, null);
    defer table.deinit();
    try expectEqual(@as(usize, 1 + 30 + 3 + 1 + properties.max_nesting), table.properties.items.len);
    try expectEqual(@as(usize, 4 + 300 + 2 + 2 + 1 + 1 + properties.max_nesting), table.members.items.len);
    // #200 in #200, #202 in #201, #201 in #202, and #301 in #300.
    try expectEqual(@as(u64, 4), table.data.skipped);
    for (table.properties.items) |property| {
        try std.testing.expect(try height(table, property) <= properties.max_nesting);
    }
}
test "sets keep their authored order and repeats count once" {
    const source = document("IFC4", &.{
        "#1=IFCWALL('1',$,$,$,$,$,$,$,$);",
        "#2=IFCWALLTYPE('type',$,$,$,$,(#13,#12,#11,#13),$,$,$,.STANDARD.);",
        "#11=IFCPROPERTYSET('a',$,'Same',$,());",
        "#12=IFCPROPERTYSET('b',$,'Same',$,());",
        "#13=IFCPROPERTYSET('c',$,'Same',$,());",
        "#14=IFCELEMENTQUANTITY('d',$,'Same',$,$,());",
        // The later relationship comes first in the file, and lists the wall twice.
        "#31=IFCRELDEFINESBYPROPERTIES('p',$,$,$,(#1,#1),#11);",
        "#30=IFCRELDEFINESBYPROPERTIES('q',$,$,$,(#1,#1),IFCPROPERTYSETDEFINITIONSET((#14,#13,#12,#14)));",
        "#32=IFCRELDEFINESBYTYPE('t',$,$,$,(#1,#1),#2);",
    });
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    var table = try properties.build(a, .ifc4, file.records(), null, .{}, null);
    defer table.deinit();
    try expectTable(
        \\#1
        \\by 32 type 2: IFCPROPERTYSET #12 Same
        \\by 32 type 2: IFCPROPERTYSET #11 Same
        \\by 32 type 2: IFCPROPERTYSET #13 Same
        \\by 30 type 0: IFCPROPERTYSET #13 Same
        \\by 30 type 0: IFCPROPERTYSET #12 Same
        \\by 30 type 0: IFCELEMENTQUANTITY #14 Same
        \\by 31 type 0: IFCPROPERTYSET #11 Same
        \\skipped 0
        \\
    , table);
}

test "products times sets of their type are bounded" {
    const source = document("IFC4", &.{
        "#1=IFCWALL('1',$,$,$,$,$,$,$,$);",
        "#2=IFCWALL('2',$,$,$,$,$,$,$,$);",
        "#3=IFCWALL('3',$,$,$,$,$,$,$,$);",
        "#4=IFCWALLTYPE('type',$,$,$,$,(#11,#12,#13),$,$,$,.STANDARD.);",
        "#11=IFCPROPERTYSET('a',$,'A',$,());",
        "#12=IFCPROPERTYSET('b',$,'B',$,());",
        "#13=IFCPROPERTYSET('c',$,'C',$,());",
        "#20=IFCRELDEFINESBYTYPE('t',$,$,$,(#1,#2,#3),#4);",
        "#21=IFCRELDEFINESBYPROPERTIES('p',$,$,$,(#1),IFCPROPERTYSETDEFINITIONSET((#11,#12,#13)));",
    });
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    const input: reader.Source = file.records();
    // Nine edges give twelve assignments.
    for ([_]usize{ 8, 11 }) |limit| {
        try expectError(error.ResourceLimit, properties.build(a, .ifc4, input, null, .{ .max_assignments = limit }, null));
    }
    var table = try properties.build(a, .ifc4, input, null, .{ .max_assignments = 12 }, null);
    defer table.deinit();
    try expectEqual(@as(usize, 12), table.assignments.items.len);
    try expectEqual(@as(usize, 3), table.sets.items.len);
}

fn height(table: properties.Table, property: properties.Property) !usize {
    var most: usize = 0;
    var previous: u32 = table_values.none;
    for (table.members.items[property.first_member..][0..property.member_count]) |member| {
        if (member == previous) continue;
        previous = member;
        most = @max(most, try height(table, table.properties.items[member]) + 1);
        if (most > 2 * properties.max_nesting) return error.TooDeep;
    }
    return most;
}

fn editedSource(owner: *session.Owner, overlay: *reader.OverlaySource) reader.Source {
    const committed = owner.committedReader();
    if (committed.overlay == null) return committed.recordSource();
    overlay.* = committed.overlaySource();
    return .{ .overlay = overlay };
}
const cell_columns = [_]columns.Column{ .{ .name = "type" }, .{ .name = "Name" }, .{ .index = 0 }, .{ .name = "Coordinates" }, .{ .name = "HasProperties" }, .{ .name = "NominalValue" } };

test "column reads preserve reordered, repeated, missing and wide positional attributes" {
    const source = document("IFC4", &.{
        "#1=IFCRELCONTAINEDINSPATIALSTRUCTURE('id',$,'quoted,)',/*,*/$, (#2,#3), #42);",
        "#2=IFCUNKNOWN('other',$,'first', (4.,5.),$, #43,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,99);",
        "#3=IFCRELCONTAINEDINSPATIALSTRUCTURE('short',$);",
    });
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    const input = file.records();
    const ids = [_]u64{ 1, 2, 3, 1 };
    const indices = [_]u16{ 5, 4, 2, 5, 32, 0, 3, 1, 4 };
    var request: [indices.len]columns.Column = undefined;
    for (indices, &request) |n, *column| column.* = .{ .index = n };
    var table = try columns.build(a, .ifc4, input, &ids, &request, null);
    defer table.deinit();

    // Independent attrAt calls are the reference, including the exact order
    // of the pooled strings and nested list values.
    var expected = table_values.Writer.init(a);
    defer expected.deinit();
    defer expected.data.deinit();
    _ = try expected.reserve(ids.len * indices.len);
    for (ids, 0..) |id, i| {
        const row = input.row(id).?;
        for (indices, 0..) |slot, j| {
            const value = input.attribute(row, slot);
            if ((id == 2 and value == null) or (id != 2 and slot >= 6)) continue;
            try expected.set(@intCast(j * ids.len + i), value);
        }
    }
    try expectSameData(expected.data, table.data);
}

test "an edited model gives the tables of its saved file" {
    const extra = "#50=IFCCARTESIANPOINT((1.,2.));\n#51=IFCOPAQUETHING('x',(1,2));";
    const source = comptime fixture("IFC4", extra);
    var handle: ?*session.Owner = null;
    try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, null, &handle, null));
    const owner = handle.?;
    defer {
        native.slopifc_native_edit_close(owner);
        native.slopifc_native_edit_release(owner);
    }
    const ids = [_]u64{ 1, 3, 10, 20, 50, 51 };
    var names = cell_columns;
    for (0..2) |round| {
        if (round == 1) {
            const edits = [_]native.testing.AttributeEdit{
                .{ .entity_id = 10, .attribute_index = 2, .value = .from("\x07\x03\x00\x00\x00New") },
                .{ .entity_id = 20, .attribute_index = 2, .value = .from("\x0b\x08\x00\x00\x00IFCLABEL\x07\x05\x00\x00\x00Label") },
                .{ .entity_id = 1, .attribute_index = 2, .value = .from("\x07\x04\x00\x00\x00Wall") },
            };
            var result: ?*session.Result = null;
            try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_commit(owner, &edits, edits.len, null, &result, null));
            result.?.release();
        }
        var saved: ?*session.Result = null;
        var receipt: ?*session.Save = null;
        try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_save_buffered(owner, null, &saved, &receipt, null));
        defer native.slopifc_native_edit_release_save(receipt);
        defer saved.?.release();
        const file = try NativeFile.openBytes(a, saved.?.bytes);
        defer file.close();
        var overlay: reader.OverlaySource = undefined;
        const edited = editedSource(owner, &overlay);
        try expectEqual(round == 1, edited == .overlay);

        var expected_table = try properties.build(a, .ifc4, file.records(), null, .{}, null);
        defer expected_table.deinit();
        var actual = try properties.build(a, .ifc4, edited, null, .{}, null);
        defer actual.deinit();
        try expectSame(expected_table, actual);
        try expectEqual(round == 1, std.mem.indexOf(u8, actual.data.text.items, "Label") != null);

        var expected_cells = try columns.build(a, .ifc4, file.records(), &ids, &names, null);
        defer expected_cells.deinit();
        var cells = try columns.build(a, .ifc4, edited, &ids, &names, null);
        defer cells.deinit();
        try expectSameData(expected_cells.data, cells.data);

        var buffer: std.Io.Writer.Allocating = .init(a);
        defer buffer.deinit();
        for (0..names.len) |column| {
            for (0..ids.len) |entity| {
                try writeValue(&buffer.writer, cells.data, cells.data.values.items[column * ids.len + entity]);
                try buffer.writer.writeByte(if (entity + 1 == ids.len) '\n' else ' ');
            }
        }
        try std.testing.expectEqualStrings(if (round == 0)
            \\'IFCWALL' 'IFCWALL' 'IFCPROPERTYSET' 'IFCPROPERTYSINGLEVALUE' 'IFCCARTESIANPOINT' 'IFCOPAQUETHING'
            \\$ $ 'Pset' 'Name' ? ?
            \\'wall' 'second' 'direct' 'Name' (1r 2r) 'x'
            \\? ? ? ? (1r 2r) ?
            \\? ? (#20 #21 #22 #23 #27 #28) ? ? ?
            \\? ? ? IFCLABEL:'It's λ' ? ?
            \\
        else
            \\'IFCWALL' 'IFCWALL' 'IFCPROPERTYSET' 'IFCPROPERTYSINGLEVALUE' 'IFCCARTESIANPOINT' 'IFCOPAQUETHING'
            \\'Wall' $ 'New' 'Name' ? ?
            \\'wall' 'second' 'direct' 'Name' (1r 2r) 'x'
            \\? ? ? ? (1r 2r) ?
            \\? ? (#20 #21 #22 #23 #27 #28) ? ? ?
            \\? ? ? IFCLABEL:'Label' ? ?
            \\
        , buffer.written());
        try expectEqual(@as(u64, 0), cells.data.skipped);
    }

    // The exports: an unknown ID is named, a token stops them, a table lives on.
    var table: ?*table_abi.PropertyTable = null;
    var failure: ?*native.testing.EditError = null;
    const unknown = [_]u64{ 1, 999 };
    try expectEqual(native.testing.EditStatus.unknown_entity, tables.slopifc_native_edit_property_table(owner, &unknown, 2, 0, 1, null, &table, &failure));
    var view: native.testing.EditErrorView = undefined;
    try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_error_view(failure, &view, @sizeOf(@TypeOf(view))));
    native.slopifc_native_edit_error_release(failure);
    try expectEqual(@as(u64, 999), view.entity_id);
    var no_cells: ?*table_abi.ColumnTable = null;
    try expectEqual(native.testing.EditStatus.invalid_argument, tables.slopifc_native_edit_column_table(owner, &ids, 1, &.{.{ .name = "Nmae", .name_length = 4, .index = 0 }}, 1, null, &no_cells, &failure));
    try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_error_view(failure, &view, @sizeOf(@TypeOf(view))));
    try std.testing.expectEqualStrings("UnknownAttribute: \"Nmae\"", view.reason.ptr.?[0..view.reason.len]);
    native.slopifc_native_edit_error_release(failure);
    var token: session.Cancellation = .{};
    token.requested.store(1, .release);
    try expectEqual(native.testing.EditStatus.cancelled, tables.slopifc_native_edit_property_table(owner, null, 0, 1, 1, &token, &table, null));
    try std.testing.expect(table == null);
    try expectEqual(native.testing.EditStatus.ok, tables.slopifc_native_edit_property_table(owner, null, 0, 1, 1, null, &table, null));
    defer table_abi.slopifc_property_table_close(table);
    native.slopifc_native_edit_close(owner);
    try expectEqual(@as(u64, 3), table.?.product_count);
    var cells: ?*table_abi.ColumnTable = null;
    try expectEqual(native.testing.EditStatus.closed_model, tables.slopifc_native_edit_column_table(owner, &ids, 1, &.{.{ .name = "Name", .name_length = 4, .index = 0 }}, 1, null, &cells, null));
}

test "tables report every allocation failure and leak nothing" {
    const source = comptime fixture("IFC4", "#50=IFCCARTESIANPOINT((1.,2.));");
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    const Build = struct {
        fn table(allocator: std.mem.Allocator, input: reader.Source) !void {
            var result = try properties.build(allocator, .ifc4, input, null, .{}, null);
            result.deinit();
        }
        fn cells(allocator: std.mem.Allocator, input: reader.Source) !void {
            var result = try columns.build(allocator, .ifc4, input, &.{ 1, 10, 50 }, &cell_columns, null);
            result.deinit();
        }
    };
    inline for (.{ Build.table, Build.cells }) |build| {
        // Not `checkAllAllocationFailures`: returning spare capacity may fail
        // without harm, which that check reports as a swallowed error.
        var failures: usize = 0;
        var at: usize = 0;
        while (true) : (at += 1) {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = at, .resize_fail_index = 0 });
            if (build(failing.allocator(), file.records())) |_| {
                if (!failing.has_induced_failure) break;
            } else |err| {
                try expectEqual(error.OutOfMemory, err);
                failures += 1;
            }
            try expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
        try std.testing.expect(failures > 4);
    }
}

test "building stops when the token is set and overlapping builds agree" {
    var source: std.Io.Writer.Allocating = .init(a);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCPROPERTYSET('s',$,'S',$,(#2));\n#2=IFCPROPERTYSINGLEVALUE('P',$,IFCREAL(1.),$);\n");
    for (0..4000) |i| try out.print("#{d}=IFCWALL('{d}',$,'Wall {d}',$,$,$,$,$,$);\n#{d}=IFCRELDEFINESBYPROPERTIES('r{d}',$,$,$,(#{d}),#1);\n", .{ 10 + i, i, i, 5000 + i, i, 10 + i });
    try out.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    const file = try NativeFile.openBytes(a, source.written());
    defer file.close();
    const input: reader.Source = file.records();

    const Countdown = struct {
        left: std.atomic.Value(u32),
        fn requested(context: *const anyopaque) bool {
            const self: *@This() = @constCast(@as(*const @This(), @ptrCast(@alignCast(context))));
            return self.left.fetchSub(1, .monotonic) == 1;
        }
    };
    // Each poll in turn is the one that stops the build.
    var polls: u32 = 1;
    while (true) : (polls += 1) {
        var countdown: Countdown = .{ .left = .init(polls) };
        var table = properties.build(a, .ifc4, input, null, .{}, .{ .context = &countdown, .requested = Countdown.requested }) catch |err| {
            try expectEqual(error.Cancelled, err);
            continue;
        };
        table.deinit();
        break;
    }
    // 8002 rows, 4000 edges and 4000 products, with a poll every 1024 steps.
    try std.testing.expect(polls > 16);

    var serial = try properties.build(a, .ifc4, input, null, .{}, null);
    defer serial.deinit();
    const Worker = struct {
        fn run(shared: reader.Source, slot: *?properties.Table) void {
            slot.* = properties.build(std.heap.c_allocator, .ifc4, shared, null, .{}, null) catch null;
        }
    };
    var results: [6]?properties.Table = @splat(null);
    var threads: [6]std.Thread = undefined;
    for (&threads, &results) |*thread, *slot| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ input, slot });
    for (threads) |thread| thread.join();
    defer for (&results) |*slot| if (slot.*) |*table| table.deinit();
    for (results) |slot| try expectSame(serial, slot orelse return error.OutOfMemory);
}

test "a complex instance and an unknown type have no named attributes, and only the latter positions" {
    const file = try NativeFile.openBytes(a, comptime document("IFC4", &.{
        "#1=(IFCNAMEDUNIT(*,.LENGTHUNIT.)IFCSIUNIT($,.METRE.));",
        "#2=IFCEXTENSION('text');",
        "#3=IFCDIRECTION((1.,0.));",
    }));
    defer file.close();
    var table = try columns.build(a, .ifc4, file.records(), &.{ 1, 2, 3 }, &.{ .{ .index = 0 }, .{ .name = "DirectionRatios" }, .{ .name = "type" } }, null);
    defer table.deinit();
    try expectEqual(0, table.data.skipped);
    for ([_]table_values.Kind{ .missing, .string, .list, .missing, .missing, .list, .string, .string, .string }, table.data.values.items[0..9]) |kind, value| {
        try expectEqual(kind, value.kind);
    }
}
test "column names no type has and too many cells are refused" {
    const file = try NativeFile.openBytes(a, comptime fixture("IFC4", ""));
    defer file.close();
    const input: reader.Source = file.records();
    try expectError(error.UnknownAttribute, columns.build(a, .ifc4, input, &.{1}, &.{.{ .name = "Nmae" }}, null));
    try expectError(error.UnknownEntity, columns.build(a, .ifc4, input, &.{999}, &.{.{ .name = "Name" }}, null));
    const ids: [1 << 16]u64 = @splat(1);
    const wide: [1 << 16]columns.Column = @splat(.{});
    try expectError(error.ResourceLimit, columns.build(a, .ifc4, input, &ids, &wide, null));
    var empty = try columns.build(a, .ifc4, input, &.{}, &.{.{ .name = "Name" }}, null);
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.data.values.items.len);
}

test "cached property index matches uncached build and invalidates across edits (#137)" {
    const source = comptime fixture("IFC4", "");
    const file = try NativeFile.openBytes(a, source);
    defer file.close();
    const input = file.records();

    const cached = try file.propertyIndex(null);
    // Repeated lookups reuse the exact same cached index pointer.
    try expectEqual(cached, try file.propertyIndex(null));

    for ([_]bool{ true, false }) |include_type| {
        var uncached_all = try properties.build(a, .ifc4, input, null, .{ .include_type = include_type }, null);
        defer uncached_all.deinit();
        var indexed_all = try properties.buildWithIndex(a, .ifc4, input, cached, null, .{ .include_type = include_type }, null);
        defer indexed_all.deinit();
        try expectSame(uncached_all, indexed_all);
        try expectEqual(uncached_all.data.skipped, indexed_all.data.skipped);

        for ([_]u64{ 1, 2, 3 }) |id| {
            var uncached_one = try properties.build(a, .ifc4, input, &.{id}, .{ .include_type = include_type }, null);
            defer uncached_one.deinit();
            var indexed_one = try properties.buildWithIndex(a, .ifc4, input, cached, &.{id}, .{ .include_type = include_type }, null);
            defer indexed_one.deinit();
            try expectSame(uncached_one, indexed_one);
            try expectEqual(uncached_one.data.skipped, indexed_one.data.skipped);
        }
    }

    // Edit session caches the index and invalidates it when an edit publishes or undoes.
    var owner: ?*session.Owner = null;
    try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, null, &owner, null));
    defer {
        native.slopifc_native_edit_close(owner);
        native.slopifc_native_edit_release(owner);
    }
    const one_id = [_]u64{1};
    var before: ?*table_abi.PropertyTable = null;
    try expectEqual(native.testing.EditStatus.ok, tables.slopifc_native_edit_property_table(owner, &one_id, 1, 0, 1, null, &before, null));
    defer table_abi.slopifc_property_table_close(before);
    try std.testing.expect(owner.?.property_index != null);

    // Edit property #20 NominalValue and verify the property index is invalidated and refreshed.
    const val_bytes = try @import("../edit/value.zig").encode(a, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "Updated" } } });
    defer a.free(val_bytes);
    const attr_edits = [_]native.testing.AttributeEdit{.{ .entity_id = 20, .attribute_index = 2, .value = .from(val_bytes) }};
    var commit_res: ?*session.Result = null;
    try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_commit(owner, &attr_edits, attr_edits.len, null, &commit_res, null));
    commit_res.?.release();
    try std.testing.expect(owner.?.property_index == null);

    var after: ?*table_abi.PropertyTable = null;
    try expectEqual(native.testing.EditStatus.ok, tables.slopifc_native_edit_property_table(owner, &one_id, 1, 0, 1, null, &after, null));
    defer table_abi.slopifc_property_table_close(after);
    try std.testing.expect(owner.?.property_index != null);
    var found_updated = false;
    for (after.?.data.values[0..after.?.data.value_count]) |v| {
        if (v.kind == .string and std.mem.eql(u8, after.?.data.text[v.text.offset..][0..v.text.len], "Updated")) found_updated = true;
    }
    try std.testing.expect(found_updated);
}

test "owner property index charges owner budget and falls back cleanly under tight cap" {
    const source = comptime fixture("IFC4", "");
    const one_id = [_]u64{1};

    // (a) Generous cap: retained property index is charged to the owner's budget and refunded on invalidation.
    {
        var opts: native.Options = .{ .memory_cap_bytes = 500_000 };
        var owner: ?*session.Owner = null;
        try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, &opts, &owner, null));
        defer {
            native.slopifc_native_edit_close(owner);
            native.slopifc_native_edit_release(owner);
        }
        const live_before = owner.?.budget.live;
        var table: ?*table_abi.PropertyTable = null;
        try expectEqual(native.testing.EditStatus.ok, tables.slopifc_native_edit_property_table(owner, &one_id, 1, 0, 1, null, &table, null));
        defer table_abi.slopifc_property_table_close(table);
        try std.testing.expect(owner.?.property_index != null);
        try std.testing.expect(owner.?.budget.live > live_before);
        try std.testing.expect(owner.?.budget.live <= 500_000);
        try std.testing.expect(owner.?.budget.peak <= 500_000);
    }

    // (b) Tight 10,000-byte cap: index build does not fit, so property table falls back to uncached without exceeding cap.
    {
        var opts: native.Options = .{ .memory_cap_bytes = 10_000 };
        var owner: ?*session.Owner = null;
        try expectEqual(native.testing.EditStatus.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, &opts, &owner, null));
        defer {
            native.slopifc_native_edit_close(owner);
            native.slopifc_native_edit_release(owner);
        }
        const live_before = owner.?.budget.live;
        var table: ?*table_abi.PropertyTable = null;
        try expectEqual(native.testing.EditStatus.ok, tables.slopifc_native_edit_property_table(owner, &one_id, 1, 0, 1, null, &table, null));
        defer table_abi.slopifc_property_table_close(table);
        try std.testing.expect(owner.?.property_index == null);
        try expectEqual(live_before, owner.?.budget.live);
        try std.testing.expect(owner.?.budget.peak <= 10_000);
        try expectEqual(@as(u64, 1), table.?.product_count);
        try std.testing.expect(table.?.products[0].assignment_count > 0);
    }
}
