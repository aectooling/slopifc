//! JSON serializer: metadata, grouped views, type counts, and entities.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const IfcFile = common.IfcFile;
const EntityInstance = common.EntityInstance;
const Argument = common.Argument;
const ArgumentValue = common.ArgumentValue;

/// JSON entity representations. The default retains the original numeric form.
/// `exact_integers_v2` writes entity IDs and emitted references as decimal strings and
/// wraps EXPRESS integers as `{"_integer":"..."}`. Real arguments remain JSON
/// numbers. This preserves integer precision and distinguishes integer from real
/// values even in consumers such as JavaScript's JSON.parse. STEP lexical spelling
/// is not preserved. Complex instance bodies are not exposed as argument trees.
/// Legacy numeric IDs and integers may be rounded by JSON.parse.
/// The CLI uses the legacy form; Zig callers can opt in with
/// `writeWithOptions(file, writer, .{ .format = .exact_integers_v2 })`.
pub const Format = enum { legacy, exact_integers_v2 };

pub const Options = struct {
    format: Format = .legacy,
};

// One byte per interned type. Scan just the dense type column for each
// group, preserving file order even when several types match a predicate.
const Groups = packed struct(u8) {
    units: bool = false,
    contexts: bool = false,
    relationships: bool = false,
    elements: bool = false,
    check_instance: bool = false,
    _: u3 = 0,

    fn classify(file: *const IfcFile, groups: []Groups) void {
        @memset(groups, .{});
        const isA = common.schemaIsAFor(file.header.schemaName() orelse "");
        var it = file.by_type.iterator();
        while (it.next()) |entry| {
            const rows = entry.value_ptr.items;
            if (rows.len == 0) continue;
            const inst = file.instanceAt(rows[0]);
            const name = inst.type_name;
            const units = common.isUnit(name, inst);
            const contexts = common.isContext(name, inst);
            const relationships = common.isRelationship(name, inst);
            groups[entry.key_ptr.*] = .{
                .units = units,
                .contexts = contexts,
                .relationships = relationships,
                .elements = if (isA) |matches| matches(name, "IFCELEMENT") else !(units or contexts or relationships or common.isSpatial(name, inst)),
                .check_instance = isA == null,
            };
        }
    }

    fn isElement(self: Groups, inst: EntityInstance) bool {
        // With no known schema, two instances of a type can disagree on GUID presence.
        return self.elements and (!self.check_instance or common.hasGuid(inst));
    }
};

/// Serialize `file` as pretty-printed legacy JSON. Streams directly.
pub fn write(file: *const IfcFile, w: *std.Io.Writer) !void {
    return writeWithOptions(file, w, .{});
}

/// Serialize with an explicit representation. `exact_integers_v2` includes the
/// top-level `"formatVersion": 2` marker; the default adds no new fields.
pub fn writeWithOptions(file: *const IfcFile, w: *std.Io.Writer, options: Options) !void {
    const format = options.format;
    var small: [1024]Groups = undefined;
    const count = file.types.count();
    const heap = host.geom.targetAllocator();
    const groups = if (count <= small.len) small[0..count] else try heap.alloc(Groups, count);
    defer if (count > small.len) heap.free(groups);
    Groups.classify(file, groups);
    try w.writeAll("{\n");
    if (format == .exact_integers_v2) try w.writeAll("  \"formatVersion\": 2,\n");

    // ---- metadata ----
    try w.writeAll("  \"metadata\": {\n");
    const schema = file.header.schemaName() orelse "";
    try w.print("    \"schema\": ", .{});
    try common.writeJsonString(w, schema);
    try w.writeAll(",\n");
    try w.print("    \"source\": ", .{});
    try common.writeJsonString(w, file.source_name);
    try w.writeAll(",\n");
    try w.print("    \"instanceCount\": {d},\n", .{file.instanceCount()});
    try writeOptHeaderString(w, "fileDescription", file.header.file_description);
    try writeOptHeaderString(w, "fileName", file.header.file_name);
    try w.writeAll("    \"encoding\": ");
    try common.writeJsonString(w, @tagName(file.encoding));
    try w.writeAll("\n  },\n");

    // ---- groups ----
    // Last group ("relationships") must not emit a trailing comma.
    try w.writeAll("  \"groups\": {\n");
    inline for (.{
        .{ "projects", "IFCPROJECT" },
        .{ "sites", "IFCSITE" },
        .{ "buildings", "IFCBUILDING" },
        .{ "storeys", "IFCBUILDINGSTOREY" },
    }) |group| {
        try w.writeAll("    \"" ++ group[0] ++ "\": [");
        try writeGroupByType(file, w, group[1], format);
        try w.writeAll("],\n");
    }
    inline for (.{ "units", "contexts", "elements", "relationships" }, 0..) |key, i| {
        if (i != 0) try w.writeAll(",\n");
        try w.writeAll("    \"" ++ key ++ "\": [");
        try writeGroupByFlag(file, w, groups, key, format);
        try w.writeByte(']');
    }
    try w.writeAll("\n  },\n");

    // ---- typeCounts ----
    try writeTypeCounts(file, w);
    try w.writeAll(",\n");

    // ---- entities ----
    try writeEntities(file, w, format, groups);

    try w.writeAll("}\n");
}

fn writeOptHeaderString(w: *std.Io.Writer, key: []const u8, value: ?[]const u8) !void {
    try w.print("    \"{s}\": ", .{key});
    if (value) |v| {
        try common.writeJsonString(w, v);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\n");
}

fn writeGroupByType(file: *const IfcFile, w: *std.Io.Writer, type_name: []const u8, format: Format) !void {
    var first = true;
    var it = file.byType(type_name);
    while (it.next()) |inst| {
        if (!first) try w.writeByte(',');
        first = false;
        try writeGroupEntry(w, inst, format);
    }
}

fn writeGroupByFlag(file: *const IfcFile, w: *std.Io.Writer, groups: []const Groups, comptime key: []const u8, format: Format) !void {
    for (groups) |flags| {
        if (@field(flags, key)) break;
    } else return;
    var first = true;
    for (file.type_ids.items, 0..) |id, i| {
        const flags = groups[id];
        if (!@field(flags, key)) continue;
        const inst = file.instanceAt(i);
        if (comptime std.mem.eql(u8, key, "elements")) {
            if (!flags.isElement(inst)) continue;
        }
        if (!first) try w.writeByte(',');
        first = false;
        try writeGroupEntry(w, inst, format);
    }
}

fn writeGroupEntry(w: *std.Io.Writer, inst: EntityInstance, format: Format) !void {
    try w.writeAll("\n      {");
    switch (format) {
        .legacy => try w.print("\"id\": {d}, ", .{inst.id}),
        .exact_integers_v2 => try w.print("\"id\": \"{d}\", ", .{inst.id}),
    }
    try w.writeAll("\"type\": ");
    try common.writeJsonString(w, inst.type_name);
    try w.writeAll(", \"guid\": ");
    if (common.guidOf(inst)) |g| {
        try common.writeJsonString(w, g);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(", \"name\": ");
    if (common.nameOf(inst)) |n| {
        try common.writeJsonString(w, n);
    } else {
        try w.writeAll("null");
    }
    try w.writeByte('}');
}

fn writeTypeCounts(file: *const IfcFile, w: *std.Io.Writer) !void {
    try w.writeAll("  \"typeCounts\": {");
    var first = true;
    var it = file.by_type.iterator();
    while (it.next()) |entry| {
        if (!first) try w.writeAll(", ");
        first = false;
        try common.writeJsonString(w, file.types.name(entry.key_ptr.*));
        try w.print(": {d}", .{entry.value_ptr.items.len});
    }
    try w.writeAll("}");
}

fn writeEntities(file: *const IfcFile, w: *std.Io.Writer, format: Format, groups: []const Groups) !void {
    const color_mod = host.color;
    const heap = host.geom.targetAllocator();
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    var color_index = try color_mod.ColorIndex.build(file, arena.allocator());
    var row_args: std.heap.ArenaAllocator = .init(heap);
    defer row_args.deinit();

    try w.writeAll("  \"entities\": [");
    for (0..file.instanceCount()) |i| {
        const inst = file.instanceAt(i);
        if (i != 0) try w.writeByte(',');
        try w.writeAll("\n    {");
        switch (format) {
            .legacy => try w.print("\"id\": {d}, \"type\": ", .{inst.id}),
            .exact_integers_v2 => try w.print("\"id\": \"{d}\", \"type\": ", .{inst.id}),
        }
        try common.writeJsonString(w, inst.type_name);
        try w.writeAll(", \"args\": ");
        // Typed mesh types have empty `.args`; materialize before writing.
        const args = if (inst.args.len == 0) blk: {
            _ = row_args.reset(.retain_capacity);
            break :blk (try file.materializeTypedArgsAt(row_args.allocator(), i)) orelse inst.args;
        } else inst.args;
        try writeArgList(w, args, format);

        // Per-entity material for IfcElement descendants only.
        try w.writeAll(", \"material\": ");
        if (groups[file.typeIdAt(i)].isElement(inst)) {
            if (color_index.colorFor(file, inst.id)) |c| {
                try w.writeAll("{\"name\":");
                try common.writeJsonString(w, c.name);
                try w.print(",\"color\":[{d},{d},{d},{d}]", .{ c.r, c.g, c.b, c.a });
                try w.writeByte('}');
            } else {
                try w.writeAll("null");
            }
        } else {
            try w.writeAll("null");
        }
        try w.writeByte('}');
    }
    if (file.instanceCount() != 0) try w.writeByte('\n');
    try w.writeAll("  ]\n");
}

fn writeArgList(w: *std.Io.Writer, args: []const Argument, format: Format) !void {
    try w.writeByte('[');
    for (args, 0..) |arg, i| {
        if (i != 0) try w.writeAll(", ");
        try writeArg(w, &arg.value, format);
    }
    try w.writeByte(']');
}

fn writeArg(w: *std.Io.Writer, v: *const ArgumentValue, format: Format) !void {
    switch (v.*) {
        .omitted => try w.writeAll("null"),
        .derived => try w.writeAll("{\"_derived\":true}"),
        .integer => |i| switch (format) {
            .legacy => try w.print("{d}", .{i}),
            .exact_integers_v2 => try w.print("{{\"_integer\":\"{d}\"}}", .{i}),
        },
        .real => |r| try writeReal(w, r),
        .string => |s| try common.writeJsonString(w, s),
        .enum_ => |e| {
            try w.writeAll("{\"_enum\":");
            try common.writeJsonString(w, e);
            try w.writeByte('}');
        },
        .ref_ => |r| switch (format) {
            .legacy => try w.print("{{\"_ref\":{d}}}", .{r}),
            .exact_integers_v2 => try w.print("{{\"_ref\":\"{d}\"}}", .{r}),
        },
        .binary => |b| {
            try w.writeAll("{\"_binary\":{\"hex\":\"");
            for (b.data) |byte| try w.print("{X:0>2}", .{byte});
            try w.print("\",\"bitLength\":{d}}}}}", .{b.bit_length});
        },
        .list => |l| {
            try w.writeByte('[');
            for (l, 0..) |arg, i| {
                if (i != 0) try w.writeAll(", ");
                try writeArg(w, &arg.value, format);
            }
            try w.writeByte(']');
        },
        .typed_wrapper => |w2| {
            try w.writeAll("{\"_typed_wrapper\":{\"name\":");
            try common.writeJsonString(w, w2.name);
            try w.writeAll(",\"inner\":[");
            for (w2.inner, 0..) |arg, i| {
                if (i != 0) try w.writeAll(", ");
                try writeArg(w, &arg.value, format);
            }
            try w.writeAll("]}}");
        },
    }
}

/// NaN/Inf → null (invalid JSON numbers).
fn writeReal(w: *std.Io.Writer, r: f64) !void {
    if (std.math.isNan(r) or std.math.isInf(r)) {
        try w.writeAll("null");
    } else {
        try w.print("{d}", .{r});
    }
}

const parser = host.parser;

const SAMPLE =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
    \\FILE_NAME('rich.ifc','2026-06-20',(''),(''),'IfcOpenShell','x','y');
    \\FILE_SCHEMA(('IFC4'));
    \\ENDSEC;
    \\DATA;
    \\#1=IFCPROJECT('1xLPuw44rDRAZJaC2RCn6j',$,'Test Project',$,$,$,$,$,#5);
    \\#2=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
    \\#5=IFCUNITASSIGNMENT((#3,#4,#2));
    \\#9=IFCWALL('0hlbzyqa16BeGRMTUy_NEt',$,'Wall 1',$,$,$,$,$,.STANDARD.);
    \\#10=IFCRELCONTAINEDINSPATIALSTRUCTURE('1JpO8v$w50n8$xPN37el8I',$,$,$,(#9),#8);
    \\ENDSEC;
    \\END-ISO-10303-21;
;

fn serializeSample(a: std.mem.Allocator) ![]u8 {
    var file = try parser.parseBytes(a, SAMPLE, "rich.ifc");
    defer file.deinit();
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try write(&file, &aw.writer);
    return try aw.toOwnedSlice();
}

test "JSON: entity count and types survive decoding" {
    const a = std.testing.allocator;

    var file = try parser.parseBytes(a, SAMPLE, "rich.ifc");
    defer file.deinit();
    const expected_count = file.instanceCount();

    const json_bytes = try serializeSample(a);
    defer a.free(json_bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, json_bytes, .{});
    defer parsed.deinit();

    const entities = parsed.value.object.get("entities").?.array.items;
    try std.testing.expectEqual(expected_count, entities.len);

    var expected = std.StringHashMap(usize).init(a);
    defer expected.deinit();
    var it = file.by_type.iterator();
    while (it.next()) |entry| {
        try expected.put(file.types.name(entry.key_ptr.*), entry.value_ptr.items.len);
    }
    for (entities) |e| {
        const t = e.object.get("type").?.string;
        const cnt = expected.get(t) orelse 0;
        try std.testing.expect(cnt > 0);
        try expected.put(t, cnt - 1);
    }
}

test "JSON: v2 preserves wide IDs, nested references and integer arguments" {
    const a = std.testing.allocator;
    const src = host.step_fixture.document("IFC4", &.{
        "#9007199254740991=IFCPROJECT($);",
        "#9007199254740993=IFCWALL('0hlbzyqa16BeGRMTUy_NEt');",
        "#18446744073709551615=IFCCARTESIANPOINT((9007199254740993,-9223372036854775808,3.0));",
        "#18446744073709551614=IFCFACEOUTERBOUND(#18446744073709551615,.T.);",
        "#7=IFCX((#9007199254740993,#18446744073709551615),IFCANY(#18446744073709551615,9223372036854775807));",
    });
    var file = try parser.parseBytes(a, src, "wide");
    defer file.deinit();

    var legacy: std.Io.Writer.Allocating = .init(a);
    defer legacy.deinit();
    try write(&file, &legacy.writer);
    var legacy_explicit: std.Io.Writer.Allocating = .init(a);
    defer legacy_explicit.deinit();
    try writeWithOptions(&file, &legacy_explicit.writer, .{});
    try std.testing.expectEqualStrings(legacy.written(), legacy_explicit.written());
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "\"formatVersion\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "\"id\": 9007199254740993") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "{\"_ref\":18446744073709551615}") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy.written(), "9007199254740993, -9223372036854775808") != null);

    var v2: std.Io.Writer.Allocating = .init(a);
    defer v2.deinit();
    try writeWithOptions(&file, &v2.writer, .{ .format = .exact_integers_v2 });
    var parsed = try std.json.parseFromSlice(std.json.Value, a, v2.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), root.get("formatVersion").?.integer);
    const groups = root.get("groups").?.object;
    try std.testing.expectEqualStrings("9007199254740991", groups.get("projects").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("9007199254740993", groups.get("elements").?.array.items[0].object.get("id").?.string);

    const entities = root.get("entities").?.array.items;
    try std.testing.expectEqualStrings("9007199254740991", entities[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("9007199254740993", entities[1].object.get("id").?.string);
    try std.testing.expectEqualStrings("18446744073709551615", entities[2].object.get("id").?.string);
    const coordinates = entities[2].object.get("args").?.array.items[0].array.items;
    try std.testing.expectEqualStrings("9007199254740993", coordinates[0].object.get("_integer").?.string);
    try std.testing.expectEqualStrings("-9223372036854775808", coordinates[1].object.get("_integer").?.string);
    try std.testing.expectEqual(@as(i64, 3), coordinates[2].integer); // real remains a JSON number
    const fob = entities[3].object.get("args").?.array.items;
    try std.testing.expectEqualStrings("18446744073709551615", fob[0].object.get("_ref").?.string);
    const args = entities[4].object.get("args").?.array.items;
    try std.testing.expectEqualStrings("9007199254740993", args[0].array.items[0].object.get("_ref").?.string);
    try std.testing.expectEqualStrings("18446744073709551615", args[0].array.items[1].object.get("_ref").?.string);
    const inner = args[1].object.get("_typed_wrapper").?.object.get("inner").?.array.items;
    try std.testing.expectEqualStrings("18446744073709551615", inner[0].object.get("_ref").?.string);
    try std.testing.expectEqualStrings("9223372036854775807", inner[1].object.get("_integer").?.string);
}

test "JSON: groups retain row order and per-instance GUID checks beyond the stack cache" {
    const a = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(a);
    defer source.deinit();
    const doc = host.step_fixture.document("UNKNOWN", &.{
        "#501=IFCFOO($);",
        "#502=IFCUNITCONTEXT('x');",
        "#503=IFCBAR('b');",
        "#504=ifcfoo('a');",
        "#505=IFCRELTHING('y');",
        "#506=IFCBAR($);",
    });
    const split = std.mem.indexOf(u8, doc, "#501=").?;
    try source.writer.writeAll(doc[0..split]);
    for (1000..2030) |i| try source.writer.print("#{d}=IFCEXTRA{d}($);\n", .{ i, i });
    try source.writer.writeAll(doc[split..]);
    var file = try parser.parseBytes(a, source.written(), "mixed");
    defer file.deinit();
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try write(&file, &aw.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, aw.written(), .{});
    defer parsed.deinit();
    const groups = parsed.value.object.get("groups").?.object;
    const elements = groups.get("elements").?.array.items;
    try std.testing.expectEqual(2, elements.len);
    try std.testing.expectEqual(503, elements[0].object.get("id").?.integer);
    try std.testing.expectEqual(504, elements[1].object.get("id").?.integer);
    for ([_][]const u8{ "units", "contexts", "relationships" }, [_]i64{ 502, 502, 505 }) |key, id| {
        const rows = groups.get(key).?.array.items;
        try std.testing.expectEqual(1, rows.len);
        try std.testing.expectEqual(id, rows[0].object.get("id").?.integer);
    }
}
