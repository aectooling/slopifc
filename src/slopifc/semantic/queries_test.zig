const std = @import("std");
const q = @import("queries.zig");
const relations = @import("relation_index.zig");
const parser = @import("../parser/parser.zig");
const records = @import("../parser/record_store.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const a = std.testing.allocator;
const wide = std.math.maxInt(u64);

fn fixture(comptime release: []const u8, comptime extra: []const u8) []const u8 {
    const old = comptime std.mem.eql(u8, release, "IFC2X3");
    return @import("../testing/step_fixture.zig").document(release, &.{
        if (old) "#18446744073709551615=IFCWALL('wall',$,$,$,$,$,$,$);" else "#18446744073709551615=IFCWALL('wall',$,$,$,$,$,$,$,$);",
        "#2=IFCWALLTYPE('type',$,$,$,$,(#11),$,$,$,.STANDARD.);",
        if (old) "#4=IFCWALL('standalone',$,$,$,$,$,$,$);" else "#4=IFCWALL('standalone',$,$,$,$,$,$,$,$);",
        if (old) "#5=IFCWALL('typed standalone',$,$,$,$,$,$,$);" else "#5=IFCWALL('typed standalone',$,$,$,$,$,$,$,$);",
        "#6=IFCWALLTYPE('empty type',$,$,$,$,(),$,$,$,.STANDARD.);",
        if (old) "#7=IFCWALL('bad containment',$,$,$,$,$,$,$);" else "#7=IFCWALL('bad containment',$,$,$,$,$,$,$,$);",
        "#8=IFCCARTESIANPOINT((0.,0.,0.));",
        "#10=IFCPROPERTYSET('direct',$,'Pset',$,(#20,#21,#22,#23));",
        "#11=IFCPROPERTYSET('inherited',$,'Pset',$,(#24));",
        "#12=IFCELEMENTQUANTITY('q',$,'Quantities',$,$,(#25));",
        "#20=IFCPROPERTYSINGLEVALUE('Name',$,IFCLABEL /* wrapper ( ) trivia */ ('It''s \\X2\\03BB\\X0\\'),$);",
        "#21=IFCPROPERTYENUMERATEDVALUE('Choice',$,(IFCLENGTHMEASURE(1.)),#26);",
        if (old) "#22=IFCPROPERTYTABLEVALUE('Table',$,(IFCLENGTHMEASURE(1.)),(IFCLENGTHMEASURE(2.)),$,#40,#40);" else "#22=IFCPROPERTYTABLEVALUE('Table',$,(IFCLENGTHMEASURE(1.)),(IFCLENGTHMEASURE(2.)),$,#40,#40,.LINEAR.);",
        "#23=IFCCOMPLEXPROPERTY('Group',$,'Usage',(#20,#20));",
        if (old) "#24=IFCPROPERTYBOUNDEDVALUE('Bounded',$,IFCLENGTHMEASURE(3.),IFCLENGTHMEASURE(1.),#40);" else "#24=IFCPROPERTYBOUNDEDVALUE('Bounded',$,IFCLENGTHMEASURE(3.),IFCLENGTHMEASURE(1.),#40,IFCLENGTHMEASURE(2.));",
        if (old) "#25=IFCQUANTITYLENGTH('Length',$,#40,12.);" else "#25=IFCQUANTITYLENGTH('Length',$,#40,12.,$);",
        "#26=IFCPROPERTYENUMERATION('Choices',(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(2.)),#40);",
        if (old) "#30=IFCMATERIAL('Concrete');" else "#30=IFCMATERIAL('Concrete',$,$);",
        if (old) "#31=IFCMATERIALLAYER(#30,25.,.F.);" else "#31=IFCMATERIALLAYER(#30,25.,.F.,$,$,$,$);",
        if (old) "#32=IFCMATERIALLAYERSET((#31,#31),'Two layers');" else "#32=IFCMATERIALLAYERSET((#31,#31),'Two layers',$);",
        if (old) "#33=IFCMATERIALLAYERSETUSAGE(#32,.AXIS2.,.POSITIVE.,0.);" else "#33=IFCMATERIALLAYERSETUSAGE(#32,.AXIS2.,.POSITIVE.,0.,$);",
        "#40=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
        "#41=IFCUNITASSIGNMENT((#40));",
        "#42=IFCPROJECT('project',$,'Project',$,$,$,$,$,#41);",
        "#43=IFCBUILDINGSTOREY('storey',$,$,$,$,$,$,$,.ELEMENT.,0.);",
        "#100=IFCRELDEFINESBYPROPERTIES('p1',$,$,$,(#18446744073709551615),#10);",
        "#101=IFCRELDEFINESBYPROPERTIES('p2',$,$,$,(#18446744073709551615),#10);",
        "#102=IFCRELDEFINESBYPROPERTIES('q',$,$,$,(#18446744073709551615),#12);",
        "#103=IFCRELDEFINESBYTYPE('t',$,$,$,(#18446744073709551615),#2);",
        "#104=IFCRELASSOCIATESMATERIAL('m',$,$,$,(#18446744073709551615,#2),#33);",
        "#105=IFCRELCONTAINEDINSPATIALSTRUCTURE('c',$,$,$,(#18446744073709551615),#43);",
        "#106=IFCRELAGGREGATES('a',$,$,$,#42,(#43));",
        "#109=IFCRELDEFINESBYTYPE('empty type',$,$,$,(#5),#6);",
        "#110=IFCRELDEFINESBYPROPERTIES('empty relationship',$,$,$,(),#10);",
        "#111=IFCRELCONTAINEDINSPATIALSTRUCTURE('bad',$,$,$,(#7),#8);",
        "#112=IFCRELAGGREGATES('bad',$,$,$,#42,(#8));",
        extra,
    });
}

fn schemaContext(schema: Schema) *const anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(schema)) + 1);
}
fn fromContext(context: *const anyopaque) Schema {
    return @fromBackingInt(@intCast(@intFromPtr(context) - 1));
}
fn entityIndex(context: *const anyopaque, name: []const u8) ?u16 {
    return fromContext(context).entityIndex(name);
}
fn entityName(context: *const anyopaque, id: u16) []const u8 {
    return fromContext(context).entityName(id);
}
fn rowForId(context: *const anyopaque, id: u64) ?u32 {
    const store: *const records.RecordStore = @ptrCast(@alignCast(context));
    for (0..store.count()) |row| if (store.idAt(row).? == id) return @intCast(row);
    return null;
}
fn openRecords(source: []const u8, schema: Schema) !records.RecordStore {
    return records.RecordStore.initOwnedWithLookup(a, try a.dupe(u8, source), .{
        .context = schemaContext(schema),
        .entityIndex = entityIndex,
        .entityCount = schema.entityCount(),
        .entityName = entityName,
    });
}

test "semantic batches preserve typed data units provenance and reader parity" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        var batch: q.Batch = undefined;
        {
            var file = try parser.parseBytes(a, fixture(release, ""), "semantic.ifc");
            defer file.deinit();
            var context = try q.Context.initFile(a, &file);
            defer context.deinit();
            try std.testing.expect(context.index == null);
            var empty = try context.query(a, &.{}, .{});
            defer empty.deinit();
            try std.testing.expect(context.index == null);
            batch = try context.query(a, &.{ wide, wide, 999, 40 }, .{});
            errdefer batch.deinit();
            try std.testing.expectEqual(@as(usize, 3), batch.products.len);
            try std.testing.expectEqual(q.Status.complete, batch.products[0].status);
            try std.testing.expectEqual(q.Status.missing, batch.products[1].status);
            try std.testing.expectEqual(q.Status.wrong_type, batch.products[2].status);
            const assignments = batch.products[0].assignments;
            try std.testing.expectEqual(@as(usize, 6), assignments.len);
            try std.testing.expectEqual(@as(?u64, 100), assignments[0].relationship_id);
            try std.testing.expectEqual(@as(?u64, 101), assignments[1].relationship_id);
            try std.testing.expectEqual(q.Origin.type, assignments[4].origin);
            try std.testing.expectEqual(@as(?u64, 103), assignments[4].type_relationship_id);
            try std.testing.expectEqual(@as(?u64, null), assignments[4].relationship_id);
            try std.testing.expectEqual(@as(u64, 2), assignments[4].owner_id);
            const layers = assignments[3].definition.children[0].node;
            try std.testing.expectEqual(@as(usize, 2), layers.children.len);
            try std.testing.expectEqual(@as(u64, 31), layers.children[1].node.express_id);
            const property = assignments[0].definition.children[0].node;
            try std.testing.expectEqualStrings("It's λ", property.attribute("NominalValue").?.typed_wrapper.inner[0].value.string);
            const enumeration = assignments[0].definition.children[1].node.children[0].node;
            try std.testing.expectEqual(@as(u64, 40), enumeration.children[0].node.express_id);
            const table = assignments[0].definition.children[2].node;
            try std.testing.expectEqualStrings("DefiningUnit", table.children[0].attribute);
            try std.testing.expectEqualStrings("DefinedUnit", table.children[1].attribute);
            try std.testing.expectEqual(@as(?u64, 42), batch.products[0].project.express_id);
            try std.testing.expectEqual(@as(usize, 1), batch.project_units.len);
            try std.testing.expectEqualStrings(".MILLI.", batch.project_units[0].assignment.children[0].node.attribute("Prefix").?.enum_);

            var store = try openRecords(fixture(release, ""), Schema.forName(release).?);
            defer store.deinit();
            var compact = try q.Context.initRecords(a, &store, .{ .context = &store, .rowForExpressIdFn = rowForId });
            defer compact.deinit();
            var other = try compact.query(a, &.{ wide, wide, 999, 40 }, .{});
            defer other.deinit();
            try std.testing.expectEqualDeep(batch.products, other.products);
            try std.testing.expectEqualDeep(batch.project_units, other.project_units);
            var direct = try context.query(a, &.{wide}, .{ .include_type = false });
            defer direct.deinit();
            try std.testing.expectEqual(@as(usize, 4), direct.products[0].assignments.len);
            var standalone = try context.query(a, &.{ 4, 5 }, .{});
            defer standalone.deinit();
            for (standalone.products) |product| {
                try std.testing.expectEqual(q.Status.complete, product.status);
                try std.testing.expectEqual(@as(usize, 0), product.assignments.len);
            }
            var compact_standalone = try compact.query(a, &.{ 4, 5 }, .{});
            defer compact_standalone.deinit();
            try std.testing.expectEqualDeep(standalone.products, compact_standalone.products);
            var bad_project = try context.query(a, &.{7}, .{});
            defer bad_project.deinit();
            try std.testing.expectEqual(q.Status.malformed, bad_project.products[0].project.status);
            try std.testing.expectEqual(@as(usize, 0), bad_project.project_units.len);
            var legacy = try relations.SemanticRelationIndex.initFile(a, &file, .{});
            defer legacy.deinit();
            try std.testing.expect(legacy.source_entity_indices == null);
            try std.testing.expectEqual(@as(usize, 5), legacy.edgesFor(file.rowById(wide).?).len());
        }
        defer batch.deinit();
        // No value/name/reference depends on the now-closed file or context.
        try std.testing.expectEqualStrings("It's λ", batch.products[0].assignments[0].definition.children[0].node.attribute("NominalValue").?.typed_wrapper.inner[0].value.string);
    }
}

test "sets that share their members stop at a work limit" {
    // Forty levels of two references to the level below: 2^32 paths within the
    // depth limit. The next product starts with a full allowance.
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try text.writer.writeAll("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" ++
        "#1=IFCWALL('a',$,$,$,$,$,$,$,$);#2=IFCWALL('b',$,$,$,$,$,$,$,$);" ++
        "#3=IFCPROPERTYSET('c',$,'Deep',$,(#100));#4=IFCPROPERTYSET('d',$,'Flat',$,(#140));" ++
        "#5=IFCRELDEFINESBYPROPERTIES('e',$,$,$,(#1),#3);#6=IFCRELDEFINESBYPROPERTIES('f',$,$,$,(#2),#4);" ++
        "#140=IFCPROPERTYSINGLEVALUE('P',$,$,$);");
    for (100..140) |id| try text.writer.print("#{d}=IFCCOMPLEXPROPERTY('G',$,'U',(#{d},#{d}));", .{ id, id + 1, id + 1 });
    try text.writer.writeAll("ENDSEC;END-ISO-10303-21;");
    var file = try parser.parseBytes(a, text.written(), "shared.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(a, &file);
    defer context.deinit();
    var batch = try context.query(a, &.{ 1, 2 }, .{});
    defer batch.deinit();
    try std.testing.expectEqual(q.Status.partial, batch.products[0].status);
    try std.testing.expectEqual(q.Status.complete, batch.products[1].status);
}
