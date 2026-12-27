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
        try t.expectEqualSlices(u64, &.{11}, dry.surviving_part_ids);
        try t.expectEqual(@as(u64, 0), o.revision);
        try t.expect(o.pending == null and !o.dirty() and dry.summary == null);
        const actual = try safe.removeProduct(&o, base, 10, .{}, a);
        defer actual.deinit(a);
        try t.expectEqualSlices(u64, dry.removed_ids, actual.removed_ids);
        try t.expectEqualSlices(u64, dry.updated_ids, actual.updated_ids);
        try t.expectEqualSlices(u64, dry.surviving_part_ids, actual.surviving_part_ids);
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

test "remove products reports only direct live parts across batches and staged edits" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCPIPESEGMENT('0000000000000000000001',$,'A',$,$,$,$,$,.RIGIDSEGMENT.);",
        "#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);",
        "#3=IFCWALL('0000000000000000000003',$,'C',$,$,$,$,$,$);",
        "#4=IFCWALL('0000000000000000000004',$,'D',$,$,$,$,$,$);",
        "#5=IFCWALL('0000000000000000000005',$,'E',$,$,$,$,$,$);",
        "#6=IFCGROUP('0000000000000000000006',$,'G',$,$);",
        "#7=IFCDISTRIBUTIONPORT('0000000000000000000007',$,$,$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);",
        "#10=IFCRELAGGREGATES('0000000000000000000010',$,$,$,#1,(#3,/* #5 */#2,#6));",
        "#11=IFCRELNESTS('0000000000000000000011',$,$,$,#1,(#3));",
        "#12=IFCRELAGGREGATES('0000000000000000000012',$,$,$,#2,(#4));",
        "#13=IFCRELAGGREGATES('0000000000000000000013',$,$,$,#5,(#3));",
        "#14=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000014',$,$,$,#7,#1);",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();
        const single = try safe.removeProduct(&o, base, 1, .{ .dry_run = true, .report_retained = true }, a);
        defer single.deinit(a);
        try t.expectEqualSlices(u64, &.{ 2, 3, 7 }, single.surviving_part_ids);
        try t.expectEqualSlices(u64, &.{}, single.retained_ids);
        const child = try safe.removeProduct(&o, base, 2, .{ .dry_run = true }, a);
        defer child.deinit(a);
        try t.expectEqualSlices(u64, &.{4}, child.surviving_part_ids);
        const plan = try safe.removeProducts(&o, base, &.{ 2, 1, 7 }, .{ .dry_run = true }, a);
        defer plan.deinit(a);
        try t.expectEqualSlices(u64, &.{ 3, 4 }, plan.surviving_part_ids);
        const result = try safe.removeProducts(&o, base, &.{ 7, 1, 2 }, .{}, a);
        defer result.deinit(a);
        try t.expectEqualSlices(u64, plan.surviving_part_ids, result.surviving_part_ids);
        try t.expectEqualSlices(u64, &.{ 1, 2, 7, 10, 11, 12, 14 }, result.removed_ids);
        try t.expectEqual(result.removed_ids.len, result.summary.?.touched_ids.len);
        try validateSave(base, &o, doc);
        _ = try o.undo();
        try o.begin();
        defer o.abort();
        try o.setAttribute(base, 10, 5, .{ .list = &.{.{ .ref = 4 }} });
        const staged = try safe.removeProduct(&o, base, 1, .{ .staged = true }, a);
        defer staged.deinit(a);
        try t.expectEqualSlices(u64, &.{ 3, 4, 7 }, staged.surviving_part_ids);
        try t.expect(staged.summary == null);
    }
}

test "cascade parts follows only owned products across levels and batches" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCELEMENTASSEMBLY('0000000000000000000001',$,'A',$,$,$,$,$,$,$);",
        "#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);",
        "#3=IFCWALL('0000000000000000000003',$,'Shared',$,$,$,$,$,$);",
        "#4=IFCWALL('0000000000000000000004',$,'Other owner',$,$,$,$,$,$);",
        "#5=IFCWALL('0000000000000000000005',$,'Grandchild',$,$,$,$,$,$);",
        "#6=IFCBUILDINGSTOREY('0000000000000000000006',$,'G',$,$,$,$,$,.ELEMENT.,0.);",
        "#7=IFCWALL('0000000000000000000007',$,'Spatial member',$,$,$,$,$,$);",
        "#8=IFCGROUP('0000000000000000000008',$,'Non-product',$,$);",
        "#9=IFCWALL('0000000000000000000009',$,'Below shared part',$,$,$,$,$,$);",
        "#10=IFCRELAGGREGATES('0000000000000000000010',$,$,$,#1,(#2,/* #7 */#6,#8));",
        "#11=IFCRELNESTS('0000000000000000000011',$,$,$,#2,(#5,#3));",
        "#12=IFCRELAGGREGATES('0000000000000000000012',$,$,$,#4,(#3));",
        "#13=IFCRELAGGREGATES('0000000000000000000013',$,$,$,#6,(#7));",
        "#14=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000014',$,$,$,(#1,#5,#4),#6);",
        "#15=IFCRELAGGREGATES('0000000000000000000015',$,$,$,#3,(#9));",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    const preview: safe.ProductOptions = .{ .cascade_parts = true, .dry_run = true };
    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64));
        const spatial = try safe.removeProduct(&o, base, 6, preview, a);
        defer spatial.deinit(a);
        try t.expectEqualSlices(u64, &.{ 6, 13, 14 }, spatial.removed_ids);
        try t.expectEqualSlices(u64, &.{7}, spatial.surviving_part_ids);
        const plan = try safe.removeProduct(&o, base, 1, preview, a);
        defer plan.deinit(a);
        try t.expectEqualSlices(u64, &.{ 1, 2, 5, 10, 11 }, plan.removed_ids);
        try t.expectEqualSlices(u64, &.{14}, plan.updated_ids);
        try t.expectEqualSlices(u64, &.{ 3, 6 }, plan.surviving_part_ids);
        try t.expectError(error.DuplicateProduct, safe.removeProducts(&o, base, &.{ 1, 2, 2 }, preview, a));
        const both = try safe.removeProducts(&o, base, &.{ 4, 1 }, preview, a);
        defer both.deinit(a);
        try t.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5, 9, 10, 11, 12, 14, 15 }, both.removed_ids);
        try t.expectEqualSlices(u64, &.{6}, both.surviving_part_ids);
        try t.expect(o.pending == null and o.revision == 0);
        const result = try safe.removeProducts(&o, base, &.{ 5, 2, 1 }, .{ .cascade_parts = true }, a);
        defer result.deinit(a);
        try t.expectEqualSlices(u64, plan.removed_ids, result.removed_ids);
        try t.expectEqualSlices(u64, plan.surviving_part_ids, result.surviving_part_ids);
        try t.expectEqualStrings("(#4)", edit.EditOverlay.attr(try props.record(&o, base, 14), 4).?);
        try validateSave(base, &o, doc);
        _ = try o.undo();
        try o.begin();
        defer o.abort();
        try o.setAttribute(base, 12, 5, .{ .list = &.{.{ .ref = 5 }} });
        const staged = try safe.removeProduct(&o, base, 1, .{ .cascade_parts = true, .staged = true }, a);
        defer staged.deinit(a);
        try t.expectEqualSlices(u64, &.{ 5, 6 }, staged.surviving_part_ids);
    }
}

test "cascade parts bounds cycles and refuses ambiguous ownership before publication" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);",
        "#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);",
        "#3=IFCWALL('0000000000000000000003',$,'C',$,$,$,$,$,$);",
        "#4=IFCRELAGGREGATES('0000000000000000000004',$,$,$,#1,(#2));",
        "#5=IFCRELNESTS('0000000000000000000005',$,$,$,#2,(#3));",
        "#6=IFCRELNESTS('0000000000000000000006',$,$,$,#3,(#2));",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    const plan = try safe.removeProduct(&o, base, 1, .{ .cascade_parts = true, .dry_run = true }, a);
    defer plan.deinit(a);
    try t.expectEqualSlices(u64, &.{2}, plan.surviving_part_ids);
    const result = try safe.removeProducts(&o, base, &.{ 2, 1 }, .{ .cascade_parts = true }, a);
    defer result.deinit(a);
    try t.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5, 6 }, result.removed_ids);
    try validateSave(base, &o, doc);

    const bad = fixture.document("IFC4", &.{
        "#1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);",
        "#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);",
        "#3=IFCRELAGGREGATES('0000000000000000000003',$,$,$,#1,(#2));",
        "#4=IFCRELNESTS('0000000000000000000004',$,$,$,$,(#2));",
    });
    var malformed = try fixtureStore(bad);
    defer malformed.deinit();
    const bad_base: edit.Base = .{ .store = &malformed, .schema = schema };
    var other = edit.EditOverlay.init(a, @intCast(malformed.count()));
    defer other.deinit();
    for ([_]bool{ false, true }) |dry| {
        try t.expectError(error.AmbiguousParent, safe.removeProduct(&other, bad_base, 1, .{ .cascade_parts = true, .dry_run = dry }, a));
        try t.expect(other.pending == null and other.revision == 0);
    }
}

test "later filling parts clear only their own missing inverses and preserve refusal order" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCWALL('0000000000000000000001',$,'Host',$,$,$,$,$,$);",
        "#2=IFCOPENINGELEMENT('0000000000000000000002',$,$,$,$,$,$,$,.OPENING.);",
        "#3=IFCWALL('0000000000000000000003',$,'First filling',$,$,$,$,$,$);",
        "#4=IFCOPENINGELEMENT('0000000000000000000004',$,$,$,$,$,$,$,.OPENING.);",
        "#5=IFCWALL('0000000000000000000005',$,'Second filling',$,$,$,$,$,$);",
        "#6=IFCOPENINGELEMENT('0000000000000000000006',$,$,$,$,$,$,$,.OPENING.);",
        "#7=IFCRELVOIDSELEMENT('0000000000000000000007',$,$,$,#1,#2);",
        "#8=IFCRELVOIDSELEMENT('0000000000000000000008',$,$,$,#1,#4);",
        "#9=IFCRELVOIDSELEMENT('0000000000000000000009',$,$,$,#1,#6);",
        "#10=IFCRELFILLSELEMENT('0000000000000000000010',$,$,$,#2,#3);",
        "#11=IFCRELFILLSELEMENT('0000000000000000000011',$,$,$,#4,#5);",
        "#12=IFCRELNESTS('0000000000000000000012',$,$,$,#1,(#2));",
        "#13=IFCRELNESTS('0000000000000000000013',$,$,$,#3,(#4));",
        "#14=IFCRELNESTS('0000000000000000000014',$,$,$,#5,(#6));",
        // Unlike #6, these openings survive both filling batches.
        "#15=IFCOPENINGELEMENT('0000000000000000000015',$,$,$,$,$,$,$,.OPENING.);",
        "#16=IFCOPENINGELEMENT('0000000000000000000016',$,$,$,$,$,$,$,.OPENING.);",
        "#17=IFCRELVOIDSELEMENT('0000000000000000000017',$,$,$,#1,#16);",
        "#18=IFCRELVOIDSELEMENT('0000000000000000000018',$,$,$,#1,#15);",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    const options: safe.ProductOptions = .{ .cascade_parts = true, .cascade_fillings = true, .cascade_dependents = false };
    for ([_]bool{ true, false }) |dry| {
        var attempt = options;
        attempt.dry_run = dry;
        try t.expectError(error.RequiredInverse, safe.removeProduct(&o, base, 1, attempt, a));
        try t.expectEqual(2, o.last_required_inverses.len);
        try t.expectEqual(16, o.last_required_inverses[0].entity);
        try t.expectEqual(15, o.last_required_inverses[1].entity);
        try t.expectEqual(16, o.last_write_failure.?.entity);
        try t.expectEqual(@as(?u64, 17), o.last_write_failure.?.referenced_id);
        try t.expect(o.pending == null and o.revision == 0 and !o.dirty());
        const saved = (try writer.buffered(a, base, &o)).bytes;
        defer a.free(saved);
        try t.expectEqualStrings(doc, saved);
    }
    const result = try safe.removeProducts(&o, base, &.{ 1, 15, 16 }, options, a);
    defer result.deinit(a);
    try t.expectEqual(18, result.removed_ids.len);
    try validateSave(base, &o, doc);
}

test "IFC2X3 required port inverse still cascades or refuses before reporting survivors" {
    const doc = fixture.document("IFC2X3", &.{
        "#1=IFCFLOWTERMINAL('0000000000000000000001',$,'Unit',$,$,$,$,$);",
        "#2=IFCDISTRIBUTIONPORT('0000000000000000000002',$,'Outlet',$,$,$,$,.SOURCE.);",
        "#3=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000003',$,$,$,#2,#1);",
    });
    const legacy = Schema.ifc2x3;
    var store = try open(a, try a.dupe(u8, doc), &legacy);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = legacy };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    try t.expectError(error.RequiredInverse, safe.removeProduct(&o, base, 1, .{ .cascade_dependents = false }, a));
    try t.expectError(error.RequiredInverse, safe.removeProduct(&o, base, 1, .{ .cascade_parts = true, .cascade_dependents = false }, a));
    try t.expect(o.pending == null and o.revision == 0);
    const plan = try safe.removeProduct(&o, base, 1, .{ .dry_run = true }, a);
    defer plan.deinit(a);
    const result = try safe.removeProduct(&o, base, 1, .{}, a);
    defer result.deinit(a);
    try t.expectEqualSlices(u64, &.{ 1, 2, 3 }, result.removed_ids);
    try t.expectEqualSlices(u64, &.{}, plan.surviving_part_ids);
    try t.expectEqualSlices(u64, &.{}, result.surviving_part_ids);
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

test "removeProducts batches relationship list rewrites once per relationship (#271)" {
    // 1,000 plates in one IfcRelAssignsToGroup; remove 250 in one call.
    // The group relationship must be rewritten once, not 250 times.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(a);
    try doc.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
        \\FILE_NAME('batch.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCGROUP('0000000000000000000001',$,'Skin',$,$);
        \\
    );
    const total: usize = 1000;
    const removed_count: usize = 250;
    var buf: [128]u8 = undefined;
    for (0..total) |i| {
        const id = 10 + i;
        const line = try std.fmt.bufPrint(&buf, "#{d}=IFCPLATE('{d:0>22}',$,'Pane {d}',$,$,$,$,$,$);\n", .{ id, id, i });
        try doc.appendSlice(a, line);
    }
    try doc.appendSlice(a, "#2=IFCRELASSIGNSTOGROUP('0000000000000000000002',$,$,$,(");
    for (0..total) |i| {
        if (i != 0) try doc.append(a, ',');
        const piece = try std.fmt.bufPrint(&buf, "#{d}", .{10 + i});
        try doc.appendSlice(a, piece);
    }
    try doc.appendSlice(a, "),$,#1);\nENDSEC;\nEND-ISO-10303-21;\n");

    var store = try fixtureStore(doc.items);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    try o.prepareReferenceIndex(base, std.math.maxInt(u64));

    var to_remove: [removed_count]u64 = undefined;
    for (&to_remove, 0..) |*id, i| id.* = 10 + i;

    const used_before = o.arena.usedBytes();
    const res = try safe.removeProducts(&o, base, &to_remove, .{}, a);
    defer res.deinit(a);
    const used_after = o.arena.usedBytes();

    try t.expectEqual(removed_count, res.removed_ids.len);
    try t.expectEqualSlices(u64, &.{2}, res.updated_ids);
    // The group relationship (#2) must appear only once in the committed transaction log,
    // and arena growth must reflect ~1 rewritten list (~5 KB), not 250 copies (~1.2 MB).
    const txn = o.history.items[o.history.items.len - 1];
    var rel_changes: usize = 0;
    for (txn.changes.items) |change| {
        if (change.entity == 2) rel_changes += 1;
    }
    try t.expectEqual(@as(usize, 1), rel_changes);
    try t.expect(used_after - used_before < 32 * 1024);

    // Remaining list has exactly the 750 kept plates in original order.
    const rel_body = try props.record(&o, base, 2);
    const members_raw = edit.EditOverlay.attr(rel_body, 4).?;
    const kept = try props.references(a, members_raw);
    defer a.free(kept);
    try t.expectEqual(total - removed_count, kept.len);
    for (kept, 0..) |id, i| try t.expectEqual(@as(u64, 10 + removed_count + i), id);
    try validateSave(base, &o, doc.items);
}

test "removeRelationshipMember rejects multi-child IFCPROPERTYSETDEFINITIONSET without losing sets" {
    const malformed = fixture.document("IFC4", &.{
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('A',$,IFCLABEL('a'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'S1',$,(#20));",
        "#31=IFCPROPERTYSET('0000000000000000000031',$,'S2',$,(#20));",
        "#32=IFCPROPERTYSET('0000000000000000000032',$,'S3',$,(#20));",
        "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10),IFCPROPERTYSETDEFINITIONSET((#30,#31),(#32)));",
    });
    var store = try fixtureStore(malformed);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();

    try t.expectError(error.InvalidPropertyGraph, safe.removeRelationshipMember(&o, base, 40, 30, .{}, a));
    try t.expectEqual(@as(u64, 0), o.revision);
    try t.expect(o.pending == null and !o.dirty());
    const rel_body = try props.record(&o, base, 40);
    try t.expect(std.mem.indexOf(u8, rel_body, "#30") != null);
    try t.expect(std.mem.indexOf(u8, rel_body, "#31") != null);
    try t.expect(std.mem.indexOf(u8, rel_body, "#32") != null);
}

fn countLiveType(o: *edit.EditOverlay, base: edit.Base, name: []const u8) usize {
    const type_id = base.schema.entityIndex(name).?;
    var count: usize = 0;
    for (0..o.slotHighWater()) |i| {
        const state = o.state(base, @intCast(i));
        if (state == .record and base.schema.isA(state.record.type_id, type_id)) count += 1;
    }
    return count;
}

test "removing a hole before its door cleans up orphaned ancestor placements (#247)" {
    // Slab (#10, P0=#3) <- Opening (#11, P1=#6 -> #3) <- Door (#12, P2=#9 -> #6)
    const chain = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCCARTESIANPOINT((1.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCLOCALPLACEMENT(#3,#5);",
        "#7=IFCCARTESIANPOINT((0.,0.,0.));",
        "#8=IFCAXIS2PLACEMENT3D(#7,$,$);",
        "#9=IFCLOCALPLACEMENT(#6,#8);",
        "#10=IFCSLAB('0000000000000000000010',$,'Slab',$,$,#3,$,$,.FLOOR.);",
        "#11=IFCOPENINGELEMENT('0000000000000000000011',$,'Hole',$,$,#6,$,$,.OPENING.);",
        "#12=IFCDOOR('0000000000000000000012',$,'Door',$,$,#9,$,$,2100.,900.,$,$,$);",
        "#20=IFCRELVOIDSELEMENT('0000000000000000000020',$,$,$,#10,#11);",
        "#21=IFCRELFILLSELEMENT('0000000000000000000021',$,$,$,#11,#12);",
    });
    var store = try fixtureStore(chain);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };

    for ([_]bool{ false, true }) |indexed| {
        for ([_][2]u64{ .{ 12, 11 }, .{ 11, 12 } }) |order| {
            var o = edit.EditOverlay.init(a, @intCast(store.count()));
            defer o.deinit();
            if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();

            const first = try safe.removeProduct(&o, base, order[0], .{}, a);
            defer first.deinit(a);
            if (order[0] == 11) {
                // Hole removed first: P1 (#6) is still needed by Door's P2 (#9).
                _ = try props.record(&o, base, 6);
                try t.expectEqual(@as(usize, 3), countLiveType(&o, base, "IFCLOCALPLACEMENT"));
            }

            const dry = try safe.removeProduct(&o, base, order[1], .{ .dry_run = true }, a);
            defer dry.deinit(a);
            const second = try safe.removeProduct(&o, base, order[1], .{}, a);
            defer second.deinit(a);
            try t.expectEqualSlices(u64, dry.removed_ids, second.removed_ids);

            // Both removal orders leave only the slab's placement (#3), axis (#2), and point (#1).
            try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCLOCALPLACEMENT"));
            try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCAXIS2PLACEMENT3D"));
            try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCCARTESIANPOINT"));
            for ([_]u64{ 1, 2, 3, 10 }) |id| _ = try props.record(&o, base, id);
            for ([_]u64{ 4, 5, 6, 7, 8, 9, 11, 12 }) |id| try t.expectError(error.UnknownEntity, props.record(&o, base, id));
        }
    }

    // Multi-level chain: Slab (#10, P0=#3) <- Hole (#11, P1=#6) <- Door (#12, P2=#9) <- SubPart (#13, P3=#16)
    const deep = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCCARTESIANPOINT((1.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCLOCALPLACEMENT(#3,#5);",
        "#7=IFCCARTESIANPOINT((2.,0.,0.));",
        "#8=IFCAXIS2PLACEMENT3D(#7,$,$);",
        "#9=IFCLOCALPLACEMENT(#6,#8);",
        "#14=IFCCARTESIANPOINT((3.,0.,0.));",
        "#15=IFCAXIS2PLACEMENT3D(#14,$,$);",
        "#16=IFCLOCALPLACEMENT(#9,#15);",
        "#10=IFCSLAB('0000000000000000000010',$,'Slab',$,$,#3,$,$,.FLOOR.);",
        "#11=IFCOPENINGELEMENT('0000000000000000000011',$,'Hole',$,$,#6,$,$,.OPENING.);",
        "#12=IFCDOOR('0000000000000000000012',$,'Door',$,$,#9,$,$,2100.,900.,$,$,$);",
        "#13=IFCBUILDINGELEMENTPROXY('0000000000000000000013',$,'Handle',$,$,#16,$,$,$);",
        "#20=IFCRELVOIDSELEMENT('0000000000000000000020',$,$,$,#10,#11);",
        "#21=IFCRELFILLSELEMENT('0000000000000000000021',$,$,$,#11,#12);",
    });
    var deep_store = try fixtureStore(deep);
    defer deep_store.deinit();
    const deep_base: edit.Base = .{ .store = &deep_store, .schema = schema };
    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(deep_store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(deep_base, std.math.maxInt(u64)) else o.releaseReferenceIndex();
        for ([_]u64{ 11, 12, 13 }) |id| {
            const res = try safe.removeProduct(&o, deep_base, id, .{}, a);
            defer res.deinit(a);
        }
        try t.expectEqual(@as(usize, 1), countLiveType(&o, deep_base, "IFCLOCALPLACEMENT"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, deep_base, "IFCAXIS2PLACEMENT3D"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, deep_base, "IFCCARTESIANPOINT"));
        _ = try props.record(&o, deep_base, 3);
    }

    // Negative control: shared placement P1 (#6) used by two doors (#12 and #13).
    // Removing Hole (#11) then Door1 (#12) must keep P1 (#6) for Door2 (#13);
    // removing Door2 (#13) then cleans up P1 (#6) while keeping Slab's P0 (#3).
    const shared_parent = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCCARTESIANPOINT((1.,0.,0.));",
        "#5=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#6=IFCLOCALPLACEMENT(#3,#5);",
        "#7=IFCCARTESIANPOINT((0.,0.,0.));",
        "#8=IFCAXIS2PLACEMENT3D(#7,$,$);",
        "#9=IFCLOCALPLACEMENT(#6,#8);",
        "#14=IFCCARTESIANPOINT((0.5,0.,0.));",
        "#15=IFCAXIS2PLACEMENT3D(#14,$,$);",
        "#16=IFCLOCALPLACEMENT(#6,#15);",
        "#10=IFCSLAB('0000000000000000000010',$,'Slab',$,$,#3,$,$,.FLOOR.);",
        "#11=IFCOPENINGELEMENT('0000000000000000000011',$,'Hole',$,$,#6,$,$,.OPENING.);",
        "#12=IFCDOOR('0000000000000000000012',$,'Door1',$,$,#9,$,$,2100.,900.,$,$,$);",
        "#13=IFCDOOR('0000000000000000000013',$,'Door2',$,$,#16,$,$,2100.,900.,$,$,$);",
        "#20=IFCRELVOIDSELEMENT('0000000000000000000020',$,$,$,#10,#11);",
        "#21=IFCRELFILLSELEMENT('0000000000000000000021',$,$,$,#11,#12);",
        "#22=IFCRELFILLSELEMENT('0000000000000000000022',$,$,$,#11,#13);",
    });
    var shared_store = try fixtureStore(shared_parent);
    defer shared_store.deinit();
    const shared_base: edit.Base = .{ .store = &shared_store, .schema = schema };
    var o = edit.EditOverlay.init(a, @intCast(shared_store.count()));
    defer o.deinit();
    try o.prepareReferenceIndex(shared_base, std.math.maxInt(u64));
    {
        const r1 = try safe.removeProduct(&o, shared_base, 11, .{}, a);
        defer r1.deinit(a);
        const r2 = try safe.removeProduct(&o, shared_base, 12, .{}, a);
        defer r2.deinit(a);
        // P1 (#6) MUST survive while Door2 (#13) references it through P3 (#16).
        _ = try props.record(&o, shared_base, 6);
        _ = try props.record(&o, shared_base, 16);
        try t.expectEqual(@as(usize, 3), countLiveType(&o, shared_base, "IFCLOCALPLACEMENT"));
    }
    {
        const r3 = try safe.removeProduct(&o, shared_base, 13, .{}, a);
        defer r3.deinit(a);
        // Now P3 (#16) and P1 (#6) are both gone; only Slab's P0 (#3) remains.
        try t.expectEqual(@as(usize, 1), countLiveType(&o, shared_base, "IFCLOCALPLACEMENT"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, shared_base, "IFCAXIS2PLACEMENT3D"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, shared_base, "IFCCARTESIANPOINT"));
        _ = try props.record(&o, shared_base, 3);
    }
}

test "purgeUnreferenced reclaims orphaned IfcStyledItem and protects live, shared, and boolean-operand styles (#168)" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#2,$);",
        // Live mesh (#11) with shared style (#22)
        "#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.),(0.,0.,1.)));",
        "#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,3,2),(1,2,4),(1,4,3),(2,3,4)),$);",
        "#12=IFCSHAPEREPRESENTATION(#4,'Body','Tessellation',(#11));",
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));",
        "#14=IFCFURNITURE('0000000000000000000014',$,'LiveDesk',$,$,#3,#13,$,$);",
        "#20=IFCCOLOURRGB($,0.6,0.5,0.4);",
        "#21=IFCSURFACESTYLERENDERING(#20,0.,$,$,$,$,$,$,.NOTDEFINED.);",
        "#22=IFCSURFACESTYLE('Shared',.BOTH.,(#21));",
        "#23=IFCSTYLEDITEM(#11,(#22),$);",
        // Orphaned mesh (#31) with unique style (#35) AND shared style (#22)
        "#30=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.),(0.,0.,2.)));",
        "#31=IFCTRIANGULATEDFACESET(#30,$,.T.,((1,3,2),(1,2,4),(1,4,3),(2,3,4)),$);",
        "#33=IFCCOLOURRGB($,0.9,0.1,0.1);",
        "#34=IFCSURFACESTYLERENDERING(#33,0.,$,$,$,$,$,$,.NOTDEFINED.);",
        "#35=IFCSURFACESTYLE('OrphanOnly',.BOTH.,(#34));",
        "#36=IFCSTYLEDITEM(#31,(#35,#22),$);",
        // Live boolean clipping result whose FirstOperand (#42) carries a style (#48)
        "#40=IFCAXIS2PLACEMENT2D(#1,$);",
        "#41=IFCRECTANGLEPROFILEDEF(.AREA.,$,#40,1.,1.);",
        "#42=IFCEXTRUDEDAREASOLID(#41,#2,#43,2.);",
        "#43=IFCDIRECTION((0.,0.,1.));",
        "#44=IFCPLANE(#2);",
        "#45=IFCHALFSPACESOLID(#44,.F.);",
        "#46=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#42,#45);",
        "#47=IFCCOLOURRGB($,0.2,0.4,0.8);",
        "#48=IFCSURFACESTYLERENDERING(#47,0.,$,$,$,$,$,$,.NOTDEFINED.);",
        "#49=IFCSURFACESTYLE('Clipped',.BOTH.,(#48));",
        "#50=IFCSTYLEDITEM(#42,(#49),$);",
        "#51=IFCSHAPEREPRESENTATION(#4,'Body','Clipping',(#46));",
        "#52=IFCPRODUCTDEFINITIONSHAPE($,$,(#51));",
        "#53=IFCWALL('0000000000000000000053',$,'ClippedWall',$,$,#3,#52,$,.NOTDEFINED.);",
        // Orphaned boolean clipping result whose FirstOperand (#62) carries a style (#67)
        "#61=IFCRECTANGLEPROFILEDEF(.AREA.,$,#40,2.,2.);",
        "#62=IFCEXTRUDEDAREASOLID(#61,#2,#43,3.);",
        "#63=IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#62,#45);",
        "#64=IFCCOLOURRGB($,0.1,0.9,0.1);",
        "#65=IFCSURFACESTYLERENDERING(#64,0.,$,$,$,$,$,$,.NOTDEFINED.);",
        "#66=IFCSURFACESTYLE('OrphanClipped',.BOTH.,(#65));",
        "#67=IFCSTYLEDITEM(#62,(#66),$);",
        // Standalone material style (omitted Item) must survive
        "#70=IFCCOLOURRGB($,0.5,0.5,0.5);",
        "#71=IFCSURFACESTYLERENDERING(#70,0.,$,$,$,$,$,$,.NOTDEFINED.);",
        "#72=IFCSURFACESTYLE('MaterialStyle',.BOTH.,(#71));",
        "#73=IFCSTYLEDITEM($,(#72),$);",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };

    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    const dry = try safe.purgeUnreferenced(&o, base, .{ .dry_run = true }, a);
    defer dry.deinit(a);
    const actual = try safe.purgeUnreferenced(&o, base, .{}, a);
    defer actual.deinit(a);
    try t.expectEqualSlices(u64, dry.removed_ids, actual.removed_ids);
    try t.expectEqualSlices(u64, &.{ 30, 31, 33, 34, 35, 36, 61, 62, 63, 64, 65, 66, 67 }, actual.removed_ids);
    // Live mesh, shared style, live clipped boolean operand + style, and standalone style survive.
    for ([_]u64{ 10, 11, 20, 21, 22, 23, 42, 46, 47, 48, 49, 50, 70, 71, 72, 73 }) |id| _ = try props.record(&o, base, id);
    try validateSave(base, &o, doc);

    // OOM safety across all allocations in purgeUnreferenced.
    const oom = struct {
        fn run(alloc: std.mem.Allocator, b: edit.Base) !void {
            var ov = edit.EditOverlay.init(alloc, @intCast(b.store.count()));
            defer ov.deinit();
            const r = try safe.purgeUnreferenced(&ov, b, .{}, alloc);
            defer r.deinit(alloc);
            try t.expectEqual(@as(usize, 13), r.removed_ids.len);
        }
    };
    try t.checkAllAllocationFailures(a, oom.run, .{base});
}

test "byog.replaceProductGeometry reclaims replaced mesh, styled item, and unshared styles (#168)" {
    const authoring = @import("authoring.zig");
    const byog = @import("byog.zig");
    const ctx = @import("authoring_context.zig");

    var store = try authoring.emptyStore(a, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, 0);
    defer o.deinit();

    var rand_boot: [256]u8 = @splat(0);
    for (0..16) |k| std.mem.writeInt(u64, rand_boot[k * 16 + 8 ..][0..8], 100 + k, .big);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "P",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
        .owner = .{ .person = "T", .organization = "O", .application = "A", .application_identifier = "id", .application_version = "1", .timestamp = 0 },
    }, rand_boot[0..authoring.requiredRandomBytes(true)]);
    _ = try o.commit(base);

    const idx = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };
    const mkAsset = struct {
        fn make(pos: []const f64) byog.Asset {
            return .{
                .mesh = .{ .positions = .{ .f64 = pos }, .indices = &idx, .offsets = &.{ 0, 0 }, .closed = &.{1} },
                .materials = &.{0},
                .rgba = &.{.{ 0.6, 0.5, 0.4, 1.0 }},
                .flags = &.{1},
                .names = &.{},
                .name_offsets = &.{ 0, 0 },
                .parts = &.{0},
                .groups = &.{ 0, 1 },
                .nodes = &.{},
                .frames = .{ .positions = &.{} },
                .scales = &.{},
                .mirrored = &.{},
            };
        }
    }.make;

    var rand_place: [32]u8 = @splat(0);
    std.mem.writeInt(u64, rand_place[8..16], 9001, .big);
    std.mem.writeInt(u64, rand_place[24..32], 9002, .big);
    const pos1 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var desk_ids: [1]u64 = undefined;
    var map_ids: [1]u64 = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        const row = ctx.list(&.{
            ctx.ref(boot.storey),
            .omitted,
            ctx.str("IfcFurniture"),
            ctx.str("Desk"),
            .omitted,
            .omitted,
            .omitted,
            .omitted,
            .{ .binary = .{ .bit_length = rand_place.len * 8, .data = &rand_place } },
            ctx.list(&.{}),
        });
        try byog.placeOccurrences(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos1), &.{row}, &desk_ids, &map_ids);
        _ = try o.commit(base);
    }
    const count_after_place = o.live_count;
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCTRIANGULATEDFACESET"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSTYLEDITEM"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSURFACESTYLE"));

    for ([_]f64{ 2, 3, 4 }) |h| {
        const pos_h = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, h };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const payload = ctx.list(&.{ ctx.ref(desk_ids[0]), .omitted, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos_h), payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
    }
    try t.expectEqual(count_after_place, o.live_count);
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCTRIANGULATEDFACESET"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSTYLEDITEM"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSURFACESTYLE"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCCOLOURRGB"));

    const purged = try safe.purgeUnreferenced(&o, base, .{}, a);
    defer purged.deinit(a);
    try t.expectEqual(@as(usize, 0), purged.removed_ids.len);
}

test "removeProduct clears surviving space boundary CorrespondingBoundary and ParentBoundary (#151)" {
    const rooms_doc = fixture.document("IFC4", &.{
        "#1=IFCBUILDINGSTOREY('0000000000000000000001',$,'G',$,$,$,$,$,.ELEMENT.,0.);",
        "#10=IFCSPACE('0000000000000000000010',$,'Office',$,$,$,$,$,$,.ELEMENT.,$);",
        "#11=IFCSPACE('0000000000000000000011',$,'Corridor',$,$,$,$,$,$,.ELEMENT.,$);",
        "#12=IFCWALL('0000000000000000000012',$,'Partition',$,$,$,$,$,.NOTDEFINED.);",
        "#13=IFCWINDOW('0000000000000000000013',$,'Transom',$,$,$,$,$,1.0,1.0,$,$,$);",
        "#20=IFCRELAGGREGATES('0000000000000000000020',$,$,$,#1,(#10,#11));",
        "#21=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000021',$,$,$,(#12,#13),#1);",
        "#30=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000030',$,'2ndLevel','2a',#10,#12,$,.PHYSICAL.,.INTERNAL.,$,#31);",
        "#31=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000031',$,'2ndLevel','2a',#11,#12,$,.PHYSICAL.,.INTERNAL.,$,#30);",
        "#32=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000032',$,'Child','2a',#11,#13,$,.PHYSICAL.,.INTERNAL.,#30,$);",
    });
    var store = try fixtureStore(rooms_doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };

    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();

        const dry = try safe.removeProduct(&o, base, 10, .{ .dry_run = true }, a);
        defer dry.deinit(a);
        try t.expectEqualSlices(u64, &.{ 10, 30 }, dry.removed_ids);
        try t.expectEqualSlices(u64, &.{ 20, 31, 32 }, dry.updated_ids);

        const actual = try safe.removeProduct(&o, base, 10, .{}, a);
        defer actual.deinit(a);
        try t.expectEqualSlices(u64, dry.removed_ids, actual.removed_ids);
        try t.expectEqualSlices(u64, dry.updated_ids, actual.updated_ids);
        try t.expectEqualStrings("$", edit.EditOverlay.attr(try props.record(&o, base, 31), 10).?);
        try t.expectEqualStrings("$", edit.EditOverlay.attr(try props.record(&o, base, 32), 9).?);
        try validateSave(base, &o, rooms_doc);
    }

    // Removing both rooms together handles the mutual CorrespondingBoundary cycle cleanly.
    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();
        const both = try safe.removeProducts(&o, base, &.{ 10, 11 }, .{}, a);
        defer both.deinit(a);
        try t.expectEqualSlices(u64, &.{ 10, 11, 20, 30, 31, 32 }, both.removed_ids);
        try validateSave(base, &o, rooms_doc);
    }

    // OOM safety on room removal with partner boundary.
    const oom = struct {
        fn run(alloc: std.mem.Allocator, b: edit.Base) !void {
            var ov = edit.EditOverlay.init(alloc, @intCast(b.store.count()));
            defer ov.deinit();
            const r = try safe.removeProduct(&ov, b, 10, .{}, alloc);
            defer r.deinit(alloc);
            try t.expectEqualSlices(u64, &.{ 10, 30 }, r.removed_ids);
        }
    };
    try t.checkAllAllocationFailures(a, oom.run, .{base});
}

test "removeProduct reclaims property sets with template, declares, and association metadata (#136)" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCPUMP('0000000000000000000010',$,'Pump1',$,$,$,$,$,$);",
        "#11=IFCPUMP('0000000000000000000011',$,'Pump2',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('SerialNumber',$,IFCIDENTIFIER('A'),$);",
        "#21=IFCPROPERTYSINGLEVALUE('SerialNumber',$,IFCIDENTIFIER('B'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Client_Asset',$,(#20));",
        "#31=IFCPROPERTYSET('0000000000000000000031',$,'Client_Asset',$,(#21));",
        "#40=IFCRELDEFINESBYPROPERTIES('0000000000000000000040',$,$,$,(#10),#30);",
        "#41=IFCRELDEFINESBYPROPERTIES('0000000000000000000041',$,$,$,(#11),#31);",
        "#50=IFCSIMPLEPROPERTYTEMPLATE('0000000000000000000050',$,'SerialNumber',$,.P_SINGLEVALUE.,$,$,$,$,$,$,$);",
        "#51=IFCPROPERTYSETTEMPLATE('0000000000000000000051',$,'Client_Asset',$,$,$,(#50));",
        "#52=IFCRELDEFINESBYTEMPLATE('0000000000000000000052',$,$,$,(#30,#31),#51);",
        "#53=IFCRELDECLARES('0000000000000000000053',$,$,$,#1,(#30));",
        "#54=IFCDOCUMENTREFERENCE($,$,'Manual',$,$);",
        "#55=IFCRELASSOCIATESDOCUMENT('0000000000000000000055',$,$,$,(#30),#54);",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };

    for ([_]bool{ false, true }) |indexed| {
        var o = edit.EditOverlay.init(a, @intCast(store.count()));
        defer o.deinit();
        if (indexed) try o.prepareReferenceIndex(base, std.math.maxInt(u64)) else o.releaseReferenceIndex();

        const r1 = try safe.removeProduct(&o, base, 10, .{}, a);
        defer r1.deinit(a);
        try t.expectEqualSlices(u64, &.{ 10, 20, 30, 40, 53, 55 }, r1.removed_ids);
        try t.expectEqualSlices(u64, &.{52}, r1.updated_ids);
        try t.expectEqualStrings("(#31)", edit.EditOverlay.attr(try props.record(&o, base, 52), 4).?);
        try validateSave(base, &o, doc);

        const r2 = try safe.removeProduct(&o, base, 11, .{}, a);
        defer r2.deinit(a);
        try t.expectEqualSlices(u64, &.{ 11, 21, 31, 41, 52 }, r2.removed_ids);
        try t.expectEqual(@as(usize, 0), countLiveType(&o, base, "IFCPROPERTYSET"));
        try t.expectEqual(@as(usize, 0), countLiveType(&o, base, "IFCPROPERTYSINGLEVALUE"));
        _ = try props.record(&o, base, 51);
        _ = try props.record(&o, base, 54);
    }

    const oom = struct {
        fn run(alloc: std.mem.Allocator, b: edit.Base) !void {
            var ov = edit.EditOverlay.init(alloc, @intCast(b.store.count()));
            defer ov.deinit();
            const r = try safe.removeProduct(&ov, b, 10, .{}, alloc);
            defer r.deinit(alloc);
            try t.expectEqualSlices(u64, &.{ 10, 20, 30, 40, 53, 55 }, r.removed_ids);
        }
    };
    try t.checkAllAllocationFailures(a, oom.run, .{base});
}

test "removeRelationshipMember handles IfcExternalReferenceRelationship (#139)" {
    const doc = fixture.document("IFC4", &.{
        "#10=IFCDOCUMENTINFORMATION('M-1','Manual',$,$,$,$,$,$,$,$,$,$,$,$,$,$,$);",
        "#11=IFCDOCUMENTINFORMATION('M-2','Other',$,$,$,$,$,$,$,$,$,$,$,$,$,$,$);",
        "#12=IFCCLASSIFICATIONREFERENCE($,'A.1','Manuals',$,$,$);",
        "#20=IFCEXTERNALREFERENCERELATIONSHIP($,$,#12,(#10,#11));",
    });
    var store = try fixtureStore(doc);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = schema };

    var o = edit.EditOverlay.init(a, @intCast(store.count()));
    defer o.deinit();
    const r1 = try safe.removeRelationshipMember(&o, base, 20, 10, .{}, a);
    defer r1.deinit(a);
    try t.expectEqualSlices(u64, &.{}, r1.removed_ids);
    try t.expectEqualSlices(u64, &.{20}, r1.updated_ids);
    try t.expectEqualStrings("(#11)", edit.EditOverlay.attr(try props.record(&o, base, 20), 3).?);
    try validateSave(base, &o, doc);

    const r2 = try safe.removeRelationshipMember(&o, base, 20, 11, .{}, a);
    defer r2.deinit(a);
    try t.expectEqualSlices(u64, &.{20}, r2.removed_ids);
}

test "byog.replaceProductGeometry reclaims unshared mapped geometry and preserves shared maps (#168)" {
    const authoring = @import("authoring.zig");
    const byog = @import("byog.zig");
    const ctx = @import("authoring_context.zig");

    var store = try authoring.emptyStore(a, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, 0);
    defer o.deinit();

    var rand_boot: [256]u8 = @splat(0);
    for (0..16) |k| std.mem.writeInt(u64, rand_boot[k * 16 + 8 ..][0..8], 300 + k, .big);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "P",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
        .owner = .{ .person = "T", .organization = "O", .application = "A", .application_identifier = "id", .application_version = "1", .timestamp = 0 },
    }, rand_boot[0..authoring.requiredRandomBytes(true)]);
    _ = try o.commit(base);

    const idx = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };
    const mkAsset = struct {
        fn make(pos: []const f64) byog.Asset {
            return .{
                .mesh = .{ .positions = .{ .f64 = pos }, .indices = &idx, .offsets = &.{ 0, 0 }, .closed = &.{1} },
                .materials = &.{0},
                .rgba = &.{.{ 0.6, 0.5, 0.4, 1.0 }},
                .flags = &.{1},
                .names = &.{},
                .name_offsets = &.{ 0, 0 },
                .parts = &.{0},
                .groups = &.{ 0, 1 },
                .nodes = &.{},
                .frames = .{ .positions = &.{} },
                .scales = &.{},
                .mirrored = &.{},
            };
        }
    }.make;

    // Place one furniture product, then replace 3 times with non-identity local_placement (mapped geometry).
    var rand_place: [32]u8 = @splat(0);
    std.mem.writeInt(u64, rand_place[8..16], 9101, .big);
    std.mem.writeInt(u64, rand_place[24..32], 9102, .big);
    const pos1 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    var desk_ids: [1]u64 = undefined;
    var map_ids: [1]u64 = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        const row = ctx.list(&.{
            ctx.ref(boot.storey),
            .omitted,
            ctx.str("IfcFurniture"),
            ctx.str("Desk"),
            .omitted,
            .omitted,
            .omitted,
            .omitted,
            .{ .binary = .{ .bit_length = rand_place.len * 8, .data = &rand_place } },
            ctx.list(&.{}),
        });
        try byog.placeOccurrences(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos1), &.{row}, &desk_ids, &map_ids);
        _ = try o.commit(base);
    }

    var count_after_first: usize = 0;
    for ([_]f64{ 2, 3, 4 }, 0..) |h, step| {
        const pos_h = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, h };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const origin = ctx.list(&.{ ctx.real(1.0), ctx.real(0.0), ctx.real(0.0) });
        const frame = ctx.list(&.{ origin, .omitted, .omitted });
        const payload = ctx.list(&.{ ctx.ref(desk_ids[0]), frame, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos_h), payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
        if (step == 0) count_after_first = o.live_count;
        try t.expectEqual(count_after_first, o.live_count);
        try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCTRIANGULATEDFACESET"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSTYLEDITEM"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSURFACESTYLE"));
        try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCREPRESENTATIONMAP"));
    }
    const purged = try safe.purgeUnreferenced(&o, base, .{}, a);
    defer purged.deinit(a);
    try t.expectEqual(@as(usize, 0), purged.removed_ids.len);

    // Negative control: two occurrences sharing one IfcRepresentationMap; replacing one preserves the shared map.
    var rand_shared: [64]u8 = @splat(0);
    for (0..4) |k| std.mem.writeInt(u64, rand_shared[k * 16 + 8 ..][0..8], 9200 + k, .big);
    var shared_ids: [2]u64 = undefined;
    var shared_maps: [1]u64 = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        const row0 = ctx.list(&.{ ctx.ref(boot.storey), .omitted, ctx.str("IfcFurniture"), ctx.str("Chair1"), .omitted, .omitted, .omitted, .omitted, .{ .binary = .{ .bit_length = 256, .data = rand_shared[0..32] } }, ctx.list(&.{}) });
        const row1 = ctx.list(&.{ ctx.ref(boot.storey), .omitted, ctx.str("IfcFurniture"), ctx.str("Chair2"), .omitted, .omitted, .omitted, .omitted, .{ .binary = .{ .bit_length = 256, .data = rand_shared[32..64] } }, ctx.list(&.{}) });
        try byog.placeOccurrences(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos1), &.{ row0, row1 }, &shared_ids, &shared_maps);
        _ = try o.commit(base);
    }
    try t.expect(shared_maps[0] != 0);
    {
        const pos5 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 5 };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const payload = ctx.list(&.{ ctx.ref(shared_ids[0]), .omitted, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos5), payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
    }
    // Shared map still exists for Chair2!
    _ = try props.record(&o, base, shared_maps[0]);
}

test "byog.replaceProductGeometry preserves externally referenced IfcStyledItem (#168)" {
    const authoring = @import("authoring.zig");
    const byog = @import("byog.zig");
    const ctx = @import("authoring_context.zig");

    var store = try authoring.emptyStore(a, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(a, 0);
    defer o.deinit();

    var rand_boot: [256]u8 = @splat(0);
    for (0..16) |k| std.mem.writeInt(u64, rand_boot[k * 16 + 8 ..][0..8], 400 + k, .big);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "P",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
        .owner = .{ .person = "T", .organization = "O", .application = "A", .application_identifier = "id", .application_version = "1", .timestamp = 0 },
    }, rand_boot[0..authoring.requiredRandomBytes(true)]);
    _ = try o.commit(base);

    const idx = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };
    const pos1 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const pos2 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2 };
    const asset1: byog.Asset = .{
        .mesh = .{ .positions = .{ .f64 = &pos1 }, .indices = &idx, .offsets = &.{ 0, 0 }, .closed = &.{1} },
        .materials = &.{0},
        .rgba = &.{.{ 0.6, 0.5, 0.4, 1.0 }},
        .flags = &.{1},
        .names = &.{},
        .name_offsets = &.{ 0, 0 },
        .parts = &.{0},
        .groups = &.{ 0, 1 },
        .nodes = &.{},
        .frames = .{ .positions = &.{} },
        .scales = &.{},
        .mirrored = &.{},
    };
    const asset2: byog.Asset = .{
        .mesh = .{ .positions = .{ .f64 = &pos2 }, .indices = &idx, .offsets = &.{ 0, 0 }, .closed = &.{1} },
        .materials = &.{-1},
        .rgba = &.{},
        .flags = &.{},
        .names = &.{},
        .name_offsets = &.{0},
        .parts = &.{0},
        .groups = &.{ 0, 1 },
        .nodes = &.{},
        .frames = .{ .positions = &.{} },
        .scales = &.{},
        .mirrored = &.{},
    };

    var rand_place: [32]u8 = @splat(0);
    std.mem.writeInt(u64, rand_place[8..16], 9301, .big);
    std.mem.writeInt(u64, rand_place[24..32], 9302, .big);
    var desk_ids: [1]u64 = undefined;
    var map_ids: [1]u64 = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        const row = ctx.list(&.{ ctx.ref(boot.storey), .omitted, ctx.str("IfcFurniture"), ctx.str("Desk"), .omitted, .omitted, .omitted, .omitted, .{ .binary = .{ .bit_length = 256, .data = &rand_place } }, ctx.list(&.{}) });
        try byog.placeOccurrences(&.{ .o = &o, .base = base, .a = scratch.allocator() }, asset1, &.{row}, &desk_ids, &map_ids);
        _ = try o.commit(base);
    }

    // Find the placed IfcStyledItem and reference it from an IfcStyledRepresentation + IfcMaterialDefinitionRepresentation.
    const styled_type = base.schema.entityIndex("IFCSTYLEDITEM").?;
    var styled_id: u64 = 0;
    for (0..o.slotHighWater()) |i| {
        const state = o.state(base, @intCast(i));
        if (state == .record and state.record.type_id == styled_type) {
            styled_id = o.idAt(base, @intCast(i));
            break;
        }
    }
    try t.expect(styled_id != 0);
    try o.begin();
    const mat = try o.createTyped(base, "IFCMATERIAL", &.{ .{ .string = "Oak" }, .omitted, .omitted });
    const styled_rep = try o.createTyped(base, "IFCSTYLEDREPRESENTATION", &.{ .{ .ref = boot.model_context }, .{ .string = "Style" }, .{ .string = "Style" }, .{ .list = &.{.{ .ref = styled_id }} } });
    _ = try o.createTyped(base, "IFCMATERIALDEFINITIONREPRESENTATION", &.{ .omitted, .omitted, .{ .list = &.{.{ .ref = styled_rep }} }, .{ .ref = mat } });
    _ = try o.commit(base);

    // Replace geometry: must succeed and keep the externally referenced styled item + old mesh alive.
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const payload = ctx.list(&.{ ctx.ref(desk_ids[0]), .omitted, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, asset2, payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
    }
    _ = try props.record(&o, base, styled_id);
    try t.expectEqual(@as(usize, 2), countLiveType(&o, base, "IFCTRIANGULATEDFACESET"));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCSTYLEDITEM"));
}

test "byog.replaceProductGeometry unindexed in-memory bulk batch reclaims unshared and preserves shared (#168)" {
    const authoring = @import("authoring.zig");
    const byog = @import("byog.zig");
    const ctx = @import("authoring_context.zig");
    const meshes = @import("meshes.zig");

    var store = try authoring.emptyStore(a, .ifc2x3);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc2x3 };
    var o = edit.EditOverlay.init(a, 0);
    defer o.deinit();

    var rand_boot: [256]u8 = @splat(0);
    for (0..16) |k| std.mem.writeInt(u64, rand_boot[k * 16 + 8 ..][0..8], 500 + k, .big);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "P",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
        .owner = .{ .person = "T", .organization = "O", .application = "A", .application_identifier = "id", .application_version = "1", .timestamp = 0 },
    }, rand_boot[0..authoring.requiredRandomBytes(true)]);
    _ = try o.commit(base);

    const idx = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3 };
    const pos1 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const pos2 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 2 };
    const pos3 = [_]f64{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 3 };
    const mkAsset = struct {
        fn make(pos: []const f64) byog.Asset {
            return .{
                .mesh = .{ .positions = .{ .f64 = pos }, .indices = &idx, .offsets = &.{ 0, 0 }, .closed = &.{1} },
                .materials = &.{0},
                .rgba = &.{.{ 0.6, 0.5, 0.4, 1.0 }},
                .flags = &.{1},
                .names = &.{},
                .name_offsets = &.{ 0, 0 },
                .parts = &.{0},
                .groups = &.{ 0, 1 },
                .nodes = &.{},
                .frames = .{ .positions = &.{} },
                .scales = &.{},
                .mirrored = &.{},
            };
        }
    }.make;

    // 1. Single product owning an in-memory bulk mesh batch (IFC2X3 IfcFacetedBrep).
    var mesh_ids: [1]u64 = undefined;
    var mesh_metrics: meshes.Metrics = .{};
    try o.begin();
    try meshes.stage(&o, base, .{
        .positions = .{ .f64 = &pos1 },
        .indices = &idx,
        .offsets = &.{ 0, 0 },
        .closed = &.{1},
    }, &mesh_ids, &mesh_metrics, null);
    _ = try o.commit(base);

    var prod_rand: [64]u8 = @splat(0);
    for (0..4) |k| std.mem.writeInt(u64, prod_rand[k * 16 + 8 ..][0..8], 600 + k, .big);
    var prod_ids: [1]u64 = undefined;
    var prod_metrics: authoring.BulkMetrics = .{};
    try o.begin();
    try authoring.addProducts(&o, base, .{
        .kinds = &.{.building_element_proxy},
        .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
        .containers = &.{boot.storey},
        .body_context = boot.body_context,
        .owner_history = boot.owner_history,
        .items = &.{mesh_ids[0]},
        .item_offsets = &.{ 0, 1 },
        .names = "Chair",
        .name_offsets = &.{ 0, 5 },
        .random_bytes = prod_rand[0..32],
    }, &prod_ids, &prod_metrics, null);
    _ = try o.commit(base);

    // Release reference index so reclamation uses DeleteCacheBatch over live bulk batches.
    o.releaseReferenceIndex();
    try t.expect(o.reference_index == null);
    try t.expectEqual(@as(usize, 2), o.bulk_batches.items.len);

    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const payload = ctx.list(&.{ ctx.ref(prod_ids[0]), .omitted, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos2), payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
    }
    try t.expectEqual(@as(u64, 0), o.delete_fallback_scans);
    try t.expectError(error.UnknownEntity, props.record(&o, base, mesh_ids[0]));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCFACETEDBREP"));
    try t.expectEqual(@as(usize, 4), countLiveType(&o, base, "IFCFACE"));

    // Undo / redo round-trip.
    _ = try o.undo();
    _ = try props.record(&o, base, mesh_ids[0]);
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCFACETEDBREP"));
    try t.expectEqual(@as(usize, 4), countLiveType(&o, base, "IFCFACE"));
    _ = try o.redo();
    try t.expectError(error.UnknownEntity, props.record(&o, base, mesh_ids[0]));
    try t.expectEqual(@as(usize, 1), countLiveType(&o, base, "IFCFACETEDBREP"));
    try t.expectEqual(@as(usize, 4), countLiveType(&o, base, "IFCFACE"));

    // 2. Shared bulk mesh negative control: two products sharing one bulk brep.
    var shared_mesh_ids: [1]u64 = undefined;
    try o.begin();
    try meshes.stage(&o, base, .{
        .positions = .{ .f64 = &pos1 },
        .indices = &idx,
        .offsets = &.{ 0, 0 },
        .closed = &.{1},
    }, &shared_mesh_ids, &mesh_metrics, null);
    _ = try o.commit(base);

    var shared_rand: [64]u8 = @splat(0);
    for (0..4) |k| std.mem.writeInt(u64, shared_rand[k * 16 + 8 ..][0..8], 700 + k, .big);
    var shared_prods: [2]u64 = undefined;
    try o.begin();
    try authoring.addProducts(&o, base, .{
        .kinds = &.{ .building_element_proxy, .building_element_proxy },
        .placements = .{ .positions = &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 } } },
        .containers = &.{ boot.storey, boot.storey },
        .body_context = boot.body_context,
        .owner_history = boot.owner_history,
        .items = &.{ shared_mesh_ids[0], shared_mesh_ids[0] },
        .item_offsets = &.{ 0, 1, 2 },
        .names = "S1S2",
        .name_offsets = &.{ 0, 2, 4 },
        .random_bytes = shared_rand[0..48],
    }, &shared_prods, &prod_metrics, null);
    _ = try o.commit(base);

    o.releaseReferenceIndex();
    {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        try o.begin();
        o.composeBuilders();
        var out_id: [1]u64 = undefined;
        var out_map: [1]u64 = undefined;
        const payload = ctx.list(&.{ ctx.ref(shared_prods[0]), .omitted, .omitted });
        try byog.replaceProductGeometry(&.{ .o = &o, .base = base, .a = scratch.allocator() }, mkAsset(&pos3), payload, 8, &out_id, &out_map);
        _ = try o.commit(base);
    }
    // Shared bulk brep is still referenced by shared_prods[1], so it must survive.
    _ = try props.record(&o, base, shared_mesh_ids[0]);
    try t.expectEqual(@as(usize, 3), countLiveType(&o, base, "IFCFACETEDBREP"));
    try t.expectEqual(@as(usize, 12), countLiveType(&o, base, "IFCFACE"));
}
