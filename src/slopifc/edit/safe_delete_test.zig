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
