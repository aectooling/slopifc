const std = @import("std");
const a = std.testing.allocator;
const t = std.testing;
const safe = @import("safe_delete.zig");
const edit = @import("overlay.zig");
const props = @import("properties.zig");
const writer = @import("writer.zig");
const parser = @import("../parser/parser.zig");
const fixture = @import("../testing/step_fixture.zig");
const Schema = @import("../schema/metadata.zig").Schema;

const schema = Schema.ifc4;
const source = fixture.document("IFC4", &.{
    "#1=IFCCARTESIANPOINT((0.,0.,0.));",
    "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
    "#3=IFCLOCALPLACEMENT($,#2);",
    "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#2,$);",
    "#5=IFCCARTESIANPOINT((1.,1.,1.));",
    "#6=IFCSHAPEREPRESENTATION(#4,'Body','Point',(#5));",
    "#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));",
    "#8=IFCLOCALPLACEMENT(#3,#9);",
    "#9=IFCAXIS2PLACEMENT3D(#1,$,$);",
    "#10=IFCWALL('0000000000000000000010',$,'A',$,$,#8,#7,$,.NOTDEFINED.);",
    "#11=IFCWALL('0000000000000000000011',$,'B',$,$,#3,$,$,.NOTDEFINED.);",
    "#12=IFCOPENINGELEMENT('0000000000000000000012',$,$,$,$,#41,$,$,.OPENING.);",
    "#13=IFCBUILDINGSTOREY('0000000000000000000013',$,$,$,$,$,$,$,.ELEMENT.,0.);",
    "#14=IFCGROUP('0000000000000000000014',$,$,$,$);",
    "#15=IFCMATERIAL('Steel',$,$);",
    "#16=IFCCLASSIFICATION($,$,$,'Class',$,$,$);",
    "#20=IFCPROPERTYSINGLEVALUE('Shared',$,IFCLABEL('a'),$);",
    "#21=IFCPROPERTYSINGLEVALUE('Private',$,IFCLABEL('b'),$);",
    "#22=IFCPROPERTYSET('0000000000000000000022',$,'Private',$,(#20,#21));",
    "#23=IFCPROPERTYSET('0000000000000000000023',$,'Shared',$,(#20));",
    "#24=IFCWALLTYPE('0000000000000000000024',$,'Type',$,$,(#23),$,$,$,.NOTDEFINED.);",
    "#30=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000030',$,$,$,(#10,/* #40 */#11),#13);",
    "#31=IFCRELAGGREGATES('0000000000000000000031',$,$,$,#10,(#11));",
    "#32=IFCRELVOIDSELEMENT('0000000000000000000032',$,$,$,#10,#12);",
    "#33=IFCRELFILLSELEMENT('0000000000000000000033',$,$,$,#12,#11);",
    "#34=IFCRELCONNECTSELEMENTS('0000000000000000000034',$,$,$,$,#11,#10);",
    "#35=IFCRELASSIGNSTOGROUP('0000000000000000000035',$,$,$,(#10,#11),$,#14);",
    "#36=IFCRELASSOCIATESMATERIAL('0000000000000000000036',$,$,$,(#10),#15);",
    "#37=IFCRELASSOCIATESCLASSIFICATION('0000000000000000000037',$,$,$,(#10,#11),#16);",
    "#38=IFCRELDEFINESBYTYPE('0000000000000000000038',$,$,$,(#10),#24);",
    "#39=IFCRELDEFINESBYPROPERTIES('0000000000000000000039',$,$,$,(#10),#22);",
    "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10,#11),IFCPROPERTYSETDEFINITIONSET((#22,#23)));",
    "#41=IFCLOCALPLACEMENT(#8,#9);",
});

fn typeIndex(context: *const anyopaque, name: []const u8) ?u16 {
    const value: *const Schema = @ptrCast(@alignCast(context));
    return value.entityIndex(name);
}

fn typeName(context: *const anyopaque, id: u16) []const u8 {
    const value: *const Schema = @ptrCast(@alignCast(context));
    return value.entityName(id);
}

pub fn open(allocator: std.mem.Allocator, bytes: []u8, value: *const Schema) !parser.RecordStore {
    return parser.RecordStore.initOwnedWithExtensions(allocator, bytes, .{
        .context = value,
        .entityIndex = typeIndex,
        .entityName = typeName,
        .entityCount = value.entityCount(),
    });
}

fn fixtureStore(bytes: []const u8) !parser.RecordStore {
    return open(a, try a.dupe(u8, bytes), &schema);
}

fn validateSave(base: edit.Base, o: *edit.EditOverlay, input: []const u8) !void {
    const edited = (try writer.buffered(a, base, o)).bytes;
    defer a.free(edited);
    var reopened = try open(a, try a.dupe(u8, edited), &base.schema);
    defer reopened.deinit();
    for (0..reopened.count()) |i| {
        // An independent token iterator checks all statements, including rows
        // untouched by the helper. Skip the definition token.
        var tokens = parser.Tokenizer.LazyTokenizer.init(reopened.recordAt(@intCast(i)).?);
        _ = try tokens.next();
        while (true) switch (try tokens.next()) {
            .ref_ => |digits| {
                const target = parser.Tokenizer.parseU64Decimal(digits).?;
                try t.expect((edit.Base{ .store = &reopened, .schema = base.schema }).baseRowForId(target) != null);
            },
            .semicolon, .eof => break,
            else => {},
        };
    }
    _ = try o.undo();
    const original = (try writer.buffered(a, base, o)).bytes;
    defer a.free(original);
    try t.expectEqualStrings(input, original);
    _ = try o.redo();
    const redone = (try writer.buffered(a, base, o)).bytes;
    defer a.free(redone);
    try t.expectEqualStrings(edited, redone);
}

test "safe remove product processes scalar and aggregate relationships, with optional owned data" {
    var store = try fixtureStore(source);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();
        const dry = try safe.removeProduct(&o, base, 10, .{ .dry_run = true }, a);
        defer dry.deinit(a);
        try t.expectEqualSlices(u64, &.{ 5, 6, 7, 8, 9, 10, 12, 31, 32, 33, 34, 36, 38, 39, 41 }, dry.removed_ids);
        try t.expectEqualSlices(u64, &.{ 30, 35, 37, 40 }, dry.updated_ids);
        try t.expectEqual(@as(u64, 0), o.revision);
        try t.expect(o.pending == null and !o.dirty() and dry.summary == null);
        const actual = try safe.removeProduct(&o, base, 10, .{}, a);
        defer actual.deinit(a);
        try t.expectEqualSlices(u64, dry.removed_ids, actual.removed_ids);
        try t.expectEqualSlices(u64, dry.updated_ids, actual.updated_ids);
        try t.expectEqual(@as(u64, 1), actual.revision);
        try t.expect(actual.summary.?.relationship_records_changed and actual.summary.?.geometry_affecting_changed);
        for ([_]u64{ 30, 35, 37, 40 }) |rel| {
            const members = edit.EditOverlay.attr(try props.record(&o, base, rel), 4).?;
            try t.expectEqualStrings("(#11)", members);
        }
        try validateSave(base, &o, source);
        const last = try safe.removeProduct(&o, base, 11, .{}, a);
        defer last.deinit(a);
        try t.expectEqualSlices(u64, &.{ 3, 11, 21, 22, 30, 35, 37, 40 }, last.removed_ids);
        for ([_]u64{ 1, 2, 4, 20, 23, 24 }) |id| _ = try props.record(&o, base, id);
    }
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    try t.expectError(error.RequiredInverse, safe.removeProduct(&o, base, 10, .{ .representation = false }, a));
    try t.expectEqual(@as(u64, 7), o.last_write_failure.?.entity);
    try t.expectEqualStrings("ShapeOfProduct", o.last_write_failure.?.attribute_name.?);
    try t.expectError(error.RequiredInverse, safe.removeProduct(&o, base, 10, .{ .cascade_dependents = false }, a));
    try t.expectEqual(@as(u64, 12), o.last_write_failure.?.entity);
    try t.expectEqual(@as(?u64, 32), o.last_write_failure.?.referenced_id);
    try t.expect(o.pending == null and o.revision == 0);
    const result = try safe.removeProduct(&o, base, 10, .{ .placement = false }, a);
    defer result.deinit(a);
    try t.expectEqualSlices(u64, &.{ 5, 6, 7, 10, 12, 31, 32, 33, 34, 36, 38, 39 }, result.removed_ids);
}

test "safe purge reaches a fixed point, keeps semantic roots and honors type filters" {
    const graph = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCCARTESIANPOINT((1.,1.,1.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#5,$);",
        "#7=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#8=IFCUNITASSIGNMENT((#7));",
        "#9=IFCPROJECT('0000000000000000000009',$,$,$,$,$,$,(#6),#8);",
        "#10=IFCLOCALPLACEMENT(#11,#5);",
        "#11=IFCLOCALPLACEMENT(#10,#5);",
        "#12=IFCCARTESIANPOINT((2.,2.,2.));",
    });
    var store = try fixtureStore(graph);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    try t.expectError(error.UnknownType, safe.purgeUnreferenced(&o, base, .{ .types = &.{ "IfcPoint", "Misspelled" } }, a));
    try t.expectEqual(@as(?usize, 1), o.last_write_failure.?.filter_index);
    const dry = try safe.purgeUnreferenced(&o, base, .{ .dry_run = true, .types = &.{"IfcPoint"} }, a);
    defer dry.deinit(a);
    try t.expectEqualSlices(u64, &.{12}, dry.removed_ids);
    const actual = try safe.purgeUnreferenced(&o, base, .{}, a);
    defer actual.deinit(a);
    try t.expectEqualSlices(u64, &.{ 1, 2, 3, 12 }, actual.removed_ids);
    const fixed = try safe.purgeUnreferenced(&o, base, .{}, a);
    defer fixed.deinit(a);
    try t.expectEqualSlices(u64, &.{}, fixed.removed_ids);
    try t.expectEqual(actual.revision, fixed.revision);
    try validateSave(base, &o, graph);
}
