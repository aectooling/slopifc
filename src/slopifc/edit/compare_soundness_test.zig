//! Compare: the fast path equals the full path over random edit scripts.
//! Platform-neutral (also wasm32-wasi).
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const compare = @import("compare.zig");
const Model = @import("pin_test.zig").Model;
const ct = @import("compare_test.zig");
const a = t.allocator;

fn edit(model: *Model, script: []const []const u8) !void {
    const o = &model.overlay;
    try o.begin();
    for (script) |statement| {
        const hash = std.mem.indexOfScalar(u8, statement, '=').?;
        const id = try std.fmt.parseInt(u64, statement[1..hash], 10);
        try model.replace(id, statement);
    }
    _ = try o.commit(model.base());
}

fn insertRows(allocator: std.mem.Allocator, source: []const u8, rows: []const u8) ![]u8 {
    const at = std.mem.lastIndexOf(u8, source, "ENDSEC;").?;
    return std.mem.concat(allocator, u8, &.{ source[0..at], rows, source[at..] });
}

fn replaceOnce(allocator: std.mem.Allocator, source: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, source, needle).?;
    return std.mem.concat(allocator, u8, &.{ source[0..at], with, source[at + needle.len ..] });
}

/// Run both paths over one pair of pinned views; require equal content.
fn expectParity(base: *pin.Snapshot, head: *pin.Snapshot, request: compare.Request) !*compare.Result {
    var pair = try ct.Pair.initSnapshots(base, head);
    defer pair.deinit();
    var fast_request = request;
    fast_request.fast_path = .auto;
    const fast = try pair.runWithCensus(fast_request);
    errdefer fast.destroy();
    var full_request = request;
    full_request.fast_path = .off;
    const full = try pair.run(full_request);
    defer full.destroy();
    try t.expect(full.execution.fast_path_eligible);
    // The descent made the same decisions: the same visits and leaves.
    try t.expectEqual(full.execution.descent_visits, fast.execution.descent_visits);
    try t.expectEqual(full.execution.tolerance_payload_bytes, fast.execution.tolerance_payload_bytes);
    try t.expectEqual(full.execution.verified_coordinates, fast.execution.verified_coordinates);
    const x = try ct.content(a, fast, 3);
    defer a.free(x);
    const y = try ct.content(a, full, 3);
    defer a.free(y);
    try t.expectEqualStrings(y, x);
    return fast;
}

/// Compare the same edit incrementally, by full traversal and after saving.
fn compareEdit(source: []const u8, statement: []const u8, request: compare.Request) !*compare.Result {
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try edit(model, &.{statement});
    const head = try model.acquire();
    defer head.releaseLocked();
    const live = try expectParity(base, head, request);
    errdefer live.destroy();
    const saved = try model.save();
    defer a.free(saved);
    const reopened = try ct.compareSources(source, saved, request);
    defer reopened.destroy();
    const x = try ct.content(a, live, 2);
    defer a.free(x);
    const y = try ct.content(a, reopened, 2);
    defer a.free(y);
    try t.expectEqualStrings(y, x);
    return live;
}

const typed_columns =
    \\#70=IFCMATERIAL('Concrete',$,$);
    \\#71=IFCMATERIAL('Steel',$,$);
    \\#72=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000072',#2,$,$,(#73),#70);
    \\#73=IFCCOLUMNTYPE('0Cmp000000000000000073',#2,'CT',$,$,$,$,$,$,.NOTDEFINED.);
    \\#74=IFCRELDEFINESBYTYPE('0Cmp000000000000000074',#2,$,$,(#110,#120),#73);
    \\#78=IFCCOLUMNTYPE('0Cmp000000000000000078',#2,'Other',$,$,$,$,$,$,.NOTDEFINED.);
    \\#79=IFCRELDEFINESBYTYPE('0Cmp000000000000000079',#2,$,$,(#130),#78);
    \\#80=IFCPROPERTYSINGLEVALUE('MassDensity',$,IFCMASSDENSITYMEASURE(2500.),$);
    \\#81=IFCMATERIALPROPERTIES('Pset_MaterialCommon',$,(#80),#70);
    \\
;

fn columnSource() ![]u8 {
    const walls = try ct.Fixture.source(a, .{ .extra_records = typed_columns });
    defer a.free(walls);
    return std.mem.replaceOwned(u8, a, walls, "IFCWALL(", "IFCCOLUMN(");
}

test "compare (#444): inherited material changes reach each column once unless directly overridden" {
    const source = try columnSource();
    defer a.free(source);
    const overridden = try insertRows(a, source, "#75=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000075',#2,$,$,(#120),#71);\n");
    defer a.free(overridden);
    for ([_][]const u8{ source, overridden }, [_]usize{ 2, 1 }) |input, count| {
        const result = try compareEdit(input, "#80=IFCPROPERTYSINGLEVALUE('MassDensity',$,IFCMASSDENSITYMEASURE(2600.),$);", .{});
        defer result.destroy();
        try t.expectEqual(compare.result.Status.complete, result.status);
        try t.expectEqual(count, result.products.items.len);
        try t.expectEqual(1 + count, result.entryCount());
        const detail = result.entryAt(0);
        try t.expectEqual(compare.types.Kind.attribute_changed, detail.kind);
        try t.expectEqual(80, detail.source.?.from);
        try t.expectEqualStrings("IFCMASSDENSITYMEASURE(2500.)", detail.before.?.step);
        try t.expectEqualStrings("IFCMASSDENSITYMEASURE(2600.)", detail.after.?.step);
        for (result.products.items, 0..) |product, i| {
            try t.expectEqual(110 + 10 * i, product.from.?.id);
            try t.expectEqual(product.from.?.id, product.to.?.id);
            try t.expectEqual(compare.types.ProductStatus.changed, product.status);
            const membership = result.entryAt(1 + i);
            try t.expectEqual(compare.types.Kind.membership_changed, membership.kind);
            try t.expectEqualStrings("Material", membership.role);
            try t.expectEqualSlices(u32, &.{product.key}, membership.products);
        }
    }

    // Reassigning the relationship leaves the type and its occurrences
    // untouched. The sparse walk still has to select both columns.
    const reassigned = try compareEdit(source, "#72=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000072',#2,$,$,(#73),#71);", .{
        .categories = .init(.{ .relationships = true }),
    });
    defer reassigned.destroy();
    try t.expect(reassigned.execution.fast_path);
    try t.expectEqual(2, reassigned.products.items.len);
    try t.expectEqual(2, reassigned.entryCount());
    try t.expectEqual(71, reassigned.entryAt(0).locators[1].id);
}

test "compare (#444): moving, adding and removing a type assignment reaches the old and new occurrences" {
    const source = try columnSource();
    defer a.free(source);
    const moved = try compareEdit(source, "#72=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000072',#2,$,$,(#78),#70);", .{});
    defer moved.destroy();
    try t.expect(moved.execution.fast_path);
    try t.expectEqual(3, moved.products.items.len);
    for (moved.products.items, 0..) |product, i| {
        try t.expectEqual(110 + 10 * i, product.to.?.id);
        const entry = moved.entryAt(1 + i);
        try t.expectEqualStrings("Material", entry.role);
        try t.expectEqual(1, entry.locators.len);
        try t.expectEqual(if (i == 2) compare.types.Side.to else .from, entry.locators[0].side.?);
    }

    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try model.overlay.begin();
    _ = try model.overlay.delete(model.base(), model.rowOf(72));
    _ = try model.overlay.commit(model.base());
    const head = try model.acquire();
    defer head.releaseLocked();
    const saved = try model.save();
    defer a.free(saved);
    for ([_]bool{ false, true }) |reverse| {
        const live = if (reverse) try expectParity(head, base, .{}) else try expectParity(base, head, .{});
        defer live.destroy();
        const reopened = if (reverse) try ct.compareSources(saved, source, .{}) else try ct.compareSources(source, saved, .{});
        defer reopened.destroy();
        for ([_]*compare.Result{ live, reopened }) |result| {
            try t.expectEqual(compare.result.Status.complete, result.status);
            try t.expectEqual(2, result.products.items.len);
            try t.expectEqual(110, result.products.items[0].to.?.id);
            try t.expectEqual(120, result.products.items[1].to.?.id);
            try t.expectEqual(if (reverse) compare.types.Kind.added else .removed, result.entryAt(0).kind);
        }
    }
}

const survey =
    \\#76=IFCPROJECTEDCRS('EPSG:25832',$,$,$,$,$,#11);
    \\#77=IFCMAPCONVERSION(#20,#76,585400.,5548200.,412.,1.,0.,1.);
    \\
;

test "compare (#445): declared map operation and CRS changes stay on the project" {
    const source = try ct.Fixture.source(a, .{ .extra_records = survey });
    defer a.free(source);
    const east = "#77=IFCMAPCONVERSION(#20,#76,585401.,5548200.,412.,1.,0.,1.);";
    const crs = "#76=IFCPROJECTEDCRS('EPSG:25833',$,$,$,$,$,#11);";
    const Case = struct { edit: []const u8, id: u64, index: u16, before: []const u8, after: []const u8 };
    for ([_]Case{
        .{ .edit = east, .id = 77, .index = 2, .before = "585400.", .after = "585401." },
        .{ .edit = crs, .id = 76, .index = 0, .before = "'EPSG:25832'", .after = "'EPSG:25833'" },
    }) |case| {
        const result = try compareEdit(source, case.edit, .{});
        defer result.destroy();
        try t.expectEqual(compare.result.Status.complete, result.status);
        try t.expectEqual(0, result.products.items.len);
        try t.expectEqual(1, result.entryCount());
        const entry = result.entryAt(0);
        try t.expectEqual(compare.types.Kind.attribute_changed, entry.kind);
        try t.expectEqualStrings("IFCPROJECT", entry.from.?.type_name);
        try t.expectEqualStrings("RepresentationContexts", entry.attribute.?.name);
        try t.expectEqual(case.id, entry.source.?.from);
        try t.expectEqual(case.id, entry.source.?.to);
        try t.expectEqual(case.index, entry.source.?.attribute);
        try t.expectEqualStrings(case.before, entry.before.?.step);
        try t.expectEqualStrings(case.after, entry.after.?.step);
        try t.expectEqual(0, entry.products.len);
    }
    const same = try compareEdit(source, "#77=IFCMAPCONVERSION(#20,#76,585400.00,5.5482E6,412.,1.,-0.,1.);", .{});
    defer same.destroy();
    try t.expectEqual(0, same.entryCount());
    const local = try compareEdit(source, east, .{ .categories = .init(.{ .placement = true, .representation = true }) });
    defer local.destroy();
    try t.expectEqual(0, local.entryCount());
    const grouped = try compareEdit(source, crs, .{ .categories = .init(.{ .attributes = true }), .group = .same_change });
    defer grouped.destroy();
    try t.expectEqual(1, grouped.groups.len);
    try t.expectEqualStrings("'EPSG:25833'", grouped.entryAt(0).after.?.step);
    const small = try compareEdit(source, "#77=IFCMAPCONVERSION(#20,#76,585400.000001,5548200.,412.,1.,0.,1.);", .{});
    defer small.destroy();
    try t.expectEqual(1, small.entryCount());
    try t.expectEqualStrings("585400.000001", small.entryAt(0).after.?.step);
    const limited = try compareEdit(source, east, .{ .limits = .{ .tolerance_visits = 1 } });
    defer limited.destroy();
    try t.expectEqual(compare.result.Status.partial, limited.status);
    try t.expectEqualStrings("tolerance_visits", limited.coverage[@backingInt(compare.types.Category.attributes)].reason);
}

test "compare (#445): renumber, add, remove and move a map operation between two model contexts" {
    const source = try ct.Fixture.source(a, .{ .extra_records = survey });
    defer a.free(source);
    const renumbered = try ct.Fixture.source(a, .{ .shift = 1000, .extra_records =
        \\#1077=IFCMAPCONVERSION(#1020,#1076,585400.00,5548200.,412.,1.,0.,1.);
        \\#1076=IFCPROJECTEDCRS('EPSG:25832',$,$,$,$,$,#1011);
        \\
    });
    defer a.free(renumbered);
    const same = try ct.compareSources(source, renumbered, .{});
    defer same.destroy();
    try t.expectEqual(0, same.entryCount());
    const plain = try ct.Fixture.source(a, .{});
    defer a.free(plain);
    for ([_]bool{ false, true }) |remove| {
        const diff = if (remove) try ct.compareSources(source, plain, .{}) else try ct.compareSources(plain, source, .{});
        defer diff.destroy();
        try t.expectEqual(1, diff.entryCount());
        try t.expectEqual(0, diff.products.items.len);
        const entry = diff.entryAt(0);
        try t.expectEqualStrings("$", if (remove) entry.after.?.step else entry.before.?.step);
        try t.expect(std.mem.indexOf(u8, if (remove) entry.before.?.step else entry.after.?.step, "IFCMAPCONVERSION") != null);
        try t.expect(entry.source == null);
    }
    const extra = try insertRows(a, source, "#78=IFCGEOMETRICREPRESENTATIONCONTEXT('Other','Model',3,1.E-05,#21,$);\n");
    defer a.free(extra);
    const two = try replaceOnce(a, extra, "(#20),#10", "(#20,#78),#10");
    defer a.free(two);
    const moved = try compareEdit(two, "#77=IFCMAPCONVERSION(#78,#76,585400.,5548200.,412.,1.,0.,1.);", .{});
    defer moved.destroy();
    try t.expectEqual(1, moved.entryCount());
    try t.expectEqual(0, moved.products.items.len);
    try t.expectEqualStrings("IFCPROJECT", moved.entryAt(0).from.?.type_name);

    // The two forward declarations can be identical. The representations
    // still use #20, so assigning the survey to unused #78 is a real change.
    const twins = try replaceOnce(a, two, "'Other','Model'", "$,'Model'");
    defer a.free(twins);
    const detached = try compareEdit(twins, "#77=IFCMAPCONVERSION(#78,#76,585400.,5548200.,412.,1.,0.,1.);", .{});
    defer detached.destroy();
    try t.expectEqual(1, detached.entryCount());
    try t.expectEqual(0, detached.products.items.len);
    try t.expectEqualStrings("IFCPROJECT", detached.entryAt(0).from.?.type_name);
    try t.expectEqualStrings("#20", detached.entryAt(0).before.?.step);
    try t.expectEqualStrings("#78", detached.entryAt(0).after.?.step);
}

// All four attachments point into the first product's graph. The other
// products provide negative controls for accidental model-wide attribution.
const column_attachments =
    \\#80=IFCPROPERTYSINGLEVALUE('MassDensity',$,IFCMASSDENSITYMEASURE(7850.),$);
    \\#81=IFCMATERIALPROPERTIES('Pset_MaterialCommon',$,(#80),#70);
    \\#82=IFCPROPERTYSINGLEVALUE('MomentOfInertiaY',$,IFCMOMENTOFINERTIAMEASURE(4.9E-6),$);
    \\#83=IFCPROFILEPROPERTIES('Pset_ProfileMechanical',$,(#82),#117);
    \\#84=IFCCOLOURRGB($,1.,0.,0.);
    \\#85=IFCSURFACESTYLESHADING(#84,$);
    \\#86=IFCSURFACESTYLE('Paint',.BOTH.,(#85));
    \\#87=IFCSTYLEDITEM(#116,(#86),$);
    \\#88=IFCPRESENTATIONLAYERASSIGNMENT('S-COLS',$,(#115),$);
    \\
;

test "compare: inverse attachments reach only the owning column in live and reopened models" {
    const source = try ct.Fixture.source(a, .{ .wall1_type = "IFCCOLUMN", .material = "S355", .extra_records = column_attachments });
    defer a.free(source);
    // Renumber just the attachments (#80–#88), including their internal links.
    const renumbered = try std.mem.replaceOwned(u8, a, column_attachments, "#8", "#9");
    defer a.free(renumbered);
    const equivalent = try ct.Fixture.source(a, .{ .wall1_type = "IFCCOLUMN", .material = "S355", .extra_records = renumbered });
    defer a.free(equivalent);
    const unchanged = try ct.compareSources(source, equivalent, .{});
    defer unchanged.destroy();
    try t.expectEqual(compare.result.Status.complete, unchanged.status);
    try t.expectEqual(0, unchanged.entryCount());
    try t.expectEqual(0, unchanged.products.items.len);

    for ([_][]const u8{
        "#80=IFCPROPERTYSINGLEVALUE('MassDensity',$,IFCMASSDENSITYMEASURE(2500.),$);",
        "#82=IFCPROPERTYSINGLEVALUE('MomentOfInertiaY',$,IFCMOMENTOFINERTIAMEASURE(1.),$);",
        "#84=IFCCOLOURRGB($,0.5,0.,0.);",
        "#88=IFCPRESENTATIONLAYERASSIGNMENT('A-COLS',$,(#115),$);",
    }) |statement| {
        errdefer std.debug.print("Failed inverse comparison for {s}\n", .{statement});
        const model = try ct.openModel(source, 1);
        defer model.deinit();
        const base = try model.acquire();
        defer base.releaseLocked();
        try edit(model, &.{statement});
        const head = try model.acquire();
        defer head.releaseLocked();
        const live = try expectParity(base, head, .{});
        defer live.destroy();
        const saved = try model.save();
        defer a.free(saved);
        const reopened = try ct.compareSources(source, saved, .{});
        defer reopened.destroy();
        for ([_]*compare.Result{ live, reopened }) |result| {
            try t.expectEqual(compare.result.Status.complete, result.status);
            try t.expect(result.entryCount() > 0);
            try t.expectEqual(1, result.products.items.len);
            const product = result.products.items[0];
            try t.expectEqual(110, product.from.?.id);
            try t.expectEqual(110, product.to.?.id);
            if (std.mem.startsWith(u8, statement, "#80=")) {
                const entry = result.entryAt(0);
                try t.expectEqual(80, entry.source.?.from);
                try t.expectEqual(2, entry.source.?.attribute);
                try t.expectEqualStrings("IFCMASSDENSITYMEASURE(7850.)", entry.before.?.step);
                try t.expectEqualStrings("IFCMASSDENSITYMEASURE(2500.)", entry.after.?.step);
            }
        }
    }
}

test "compare: exhaustion inside an attached profile's SET and typed value stops the whole descent" {
    const source = try ct.Fixture.source(a, .{ .material = "S355", .extra_records = column_attachments });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try edit(model, &.{"#82=IFCPROPERTYSINGLEVALUE('MomentOfInertiaY',$,IFCMOMENTOFINERTIAMEASURE(1.),$);"});
    const head = try model.acquire();
    defer head.releaseLocked();
    const proved = try expectParity(base, head, .{});
    defer proved.destroy();
    try t.expectEqual(compare.result.Status.complete, proved.status);
    try t.expectEqual(compare.types.ProductStatus.changed, proved.products.items[0].status);

    // Cut off each successive visit, including the final numeric leaf.
    var limit: u64 = 1;
    while (limit < proved.execution.descent_visits) : (limit += 1) {
        const result = try expectParity(base, head, .{ .limits = .{ .tolerance_visits = limit } });
        defer result.destroy();
        try t.expectEqual(limit, result.execution.descent_visits);
        try t.expectEqual(compare.result.Status.partial, result.status);
        try t.expectEqual(compare.types.ProductStatus.unresolved, result.products.items[0].status);
        try t.expectEqualStrings("tolerance_visits", result.coverage[@backingInt(compare.types.Category.representation)].reason);
    }
}

test "compare: inverse attachments on a shared layer follow each assigned representation independently" {
    const plain = try ct.Fixture.source(a, .{});
    defer a.free(plain);
    const shared = try insertRows(a, plain, "#88=IFCPRESENTATIONLAYERASSIGNMENT('Walls',$,(#115,#125),$);\n");
    defer a.free(shared);
    const renamed = try replaceOnce(a, shared, "'Walls'", "'Exterior'");
    defer a.free(renamed);
    const single = try replaceOnce(a, shared, "(#115,#125)", "(#115)");
    defer a.free(single);
    for ([_]struct { other: []const u8, owners: []const u64 }{
        .{ .other = plain, .owners = &.{ 110, 120 } },
        .{ .other = renamed, .owners = &.{ 110, 120 } },
        .{ .other = single, .owners = &.{120} },
    }) |case| {
        // Both directions exercise assignment addition and removal. Neither
        // wall 3 nor an unchanged member should inherit the other wall's edit.
        for ([_]bool{ false, true }) |reverse| {
            const result = if (reverse) try ct.compareSources(case.other, shared, .{}) else try ct.compareSources(shared, case.other, .{});
            defer result.destroy();
            try t.expectEqual(compare.result.Status.complete, result.status);
            try t.expect(result.entryCount() > 0);
            try t.expectEqual(case.owners.len, result.products.items.len);
            for (case.owners, result.products.items) |id, product| {
                try t.expectEqual(id, product.from.?.id);
                try t.expectEqual(id, product.to.?.id);
            }
        }
    }
}

test "compare: inverse attachments respect mode and work limits" {
    const source = try ct.Fixture.source(a, .{ .material = "S355", .extra_records = column_attachments });
    defer a.free(source);
    const changed = try replaceOnce(a, source, "7850.", "2500.");
    defer a.free(changed);
    const guid = try ct.compareSources(source, changed, .{ .mode = .guid_only });
    defer guid.destroy();
    try t.expectEqual(compare.result.Status.complete, guid.status);
    try t.expectEqual(0, guid.entryCount());
    for (guid.coverage) |coverage| try t.expectEqual(compare.types.CoverageState.not_requested, coverage.state);

    // Exhaust the allowance during attachment indexing.
    const limited = try ct.compareSources(source, changed, .{ .limits = .{ .work = 1 } });
    defer limited.destroy();
    try t.expectEqual(compare.result.Status.partial, limited.status);
    for (limited.coverage) |coverage| {
        if (coverage.state == .not_requested) continue;
        try t.expectEqual(compare.types.CoverageState.partial, coverage.state);
        try t.expectEqualStrings("work_limit", coverage.reason);
    }
}

test "compare: inverse attachments in the census survive unrelated edits and track retargeting" {
    const source = try ct.Fixture.source(a, .{ .material = "S355", .extra_records = column_attachments });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try edit(model, &.{"#130=IFCWALL('0Cmp000000000000000130',#2,'Renamed',$,$,#131,#132,$,$);"});
    const renamed = try model.acquire();
    defer renamed.releaseLocked();
    const unrelated = try expectParity(base, renamed, .{});
    defer unrelated.destroy();
    try t.expect(unrelated.execution.fast_path);
    try t.expectEqual(1, unrelated.products.items.len);
    try t.expectEqual(130, unrelated.products.items[0].to.?.id);

    try edit(model, &.{"#88=IFCPRESENTATIONLAYERASSIGNMENT('S-COLS',$,(#125),$);"});
    const moved = try model.acquire();
    defer moved.releaseLocked();
    const retargeted = try expectParity(renamed, moved, .{});
    defer retargeted.destroy();
    try t.expectEqual(2, retargeted.products.items.len);
    try t.expectEqual(110, retargeted.products.items[0].to.?.id);
    try t.expectEqual(120, retargeted.products.items[1].to.?.id);
}

/// Rows the parity controls add to the golden fixture: equal-content
/// materials and enumerations, an enumerated property and a second body item.
const extra_rows =
    \\#64=IFCPROPERTYENUMERATION('Colours',(IFCLABEL('Red'),IFCLABEL('Blue')),$);
    \\#65=IFCPROPERTYENUMERATION('Colours',(IFCLABEL('Red'),IFCLABEL('Blue')),$);
    \\#66=IFCPROPERTYENUMERATEDVALUE('Colour',$,(IFCLABEL('Red')),#64);
    \\#67=IFCPROPERTYSET('0Cmp000000000000000067',#2,'Pset_Colour',$,(#66));
    \\#68=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000068',#2,$,$,(#110,#130),#67);
    \\#70=IFCMATERIAL('Concrete',$,$);
    \\#71=IFCMATERIAL('Concrete',$,$);
    \\#74=IFCMATERIAL('Brick',$,$);
    \\#72=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000072',#2,$,$,(#110),#70);
    \\#73=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000073',#2,$,$,(#120),#71);
    \\#118=IFCEXTRUDEDAREASOLID(#117,#21,#23,1.);
    \\
;

fn paritySource() ![]u8 {
    const plain = try ct.Fixture.source(a, .{});
    defer a.free(plain);
    const rows = try insertRows(a, plain, extra_rows);
    defer a.free(rows);
    return replaceOnce(a, rows, "#115=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#116));", "#115=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#116,#118));");
}

/// Deterministic random edit scripts over the parity fixture.
const Script = struct {
    model: *Model,
    random: std.Random,
    mat72: u64 = 70,
    mat73: u64 = 71,
    enum66: u64 = 64,
    items: [2]u64 = .{ 116, 118 },
    items_len: usize = 2,
    contained: [3]u64 = .{ 110, 120, 130 },
    contained_len: usize = 3,
    xdim: []const u8 = "4.",
    name: []const u8 = "Wall 1",
    point: u64 = 114,
    pset_swapped: bool = false,
    fire: []const u8 = "EI60",
    profile126: u64 = 127,
    colour: []const u8 = "Red",
    owner: u64 = 2,

    fn fresh(self: *Script, comptime format: []const u8, args: anytype) !u64 {
        const o = &self.model.overlay;
        const id = try o.reserveIds(self.model.base(), 1);
        var buffer: [256]u8 = undefined;
        var line: std.Io.Writer = .fixed(&buffer);
        try line.print("#{d}=", .{id});
        try line.print(format, args);
        _ = try o.create(self.model.base(), line.buffered());
        return id;
    }

    fn put(self: *Script, comptime format: []const u8, args: anytype) !void {
        var buffer: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, format, args);
        const hash = std.mem.indexOfScalar(u8, text, '=').?;
        try self.model.replace(try std.fmt.parseInt(u64, text[1..hash], 10), text);
    }

    fn pick(self: *Script, comptime T: type, options: []const T) T {
        return options[self.random.uintLessThan(usize, options.len)];
    }

    fn material(self: *Script) !u64 {
        return switch (self.random.uintLessThan(u8, 5)) {
            0 => 70,
            1 => 71,
            2 => 74,
            3 => self.fresh("IFCMATERIAL('Concrete',$,$);", .{}),
            else => self.fresh("IFCMATERIAL('Brick',$,$);", .{}),
        };
    }

    fn solid(self: *Script) !u64 {
        return switch (self.random.uintLessThan(u8, 6)) {
            0 => 116,
            1 => 118,
            2 => self.fresh("IFCEXTRUDEDAREASOLID(#117,#21,#23,3.);", .{}),
            3 => self.fresh("IFCEXTRUDEDAREASOLID(#117,#21,#23,1.);", .{}),
            4 => self.fresh("IFCEXTRUDEDAREASOLID(#127,#21,#23,3.);", .{}),
            else => self.fresh("IFCEXTRUDEDAREASOLID(#117,#21,#23,2.);", .{}),
        };
    }

    fn step(self: *Script) !void {
        switch (self.random.uintLessThan(u8, 15)) {
            0 => {
                self.mat72 = try self.material();
                try self.put("#72=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000072',#2,$,$,(#110),#{d});", .{self.mat72});
            },
            1 => {
                self.mat73 = try self.material();
                try self.put("#73=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000073',#2,$,$,(#120),#{d});", .{self.mat73});
            },
            2 => {
                self.enum66 = switch (self.random.uintLessThan(u8, 4)) {
                    0 => 64,
                    1 => 65,
                    2 => try self.fresh("IFCPROPERTYENUMERATION('Colours',(IFCLABEL('Red'),IFCLABEL('Blue')),$);", .{}),
                    else => try self.fresh("IFCPROPERTYENUMERATION('Colours',(IFCLABEL('Red'),IFCLABEL('Green')),$);", .{}),
                };
                try self.put("#66=IFCPROPERTYENUMERATEDVALUE('Colour',$,(IFCLABEL('{s}')),#{d});", .{ self.colour, self.enum66 });
            },
            3 => {
                self.items_len = if (self.random.uintLessThan(u8, 5) == 0) 1 else 2;
                for (self.items[0..self.items_len]) |*item| item.* = try self.solid();
                if (self.items_len == 1) {
                    try self.put("#115=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#{d}));", .{self.items[0]});
                } else try self.put("#115=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#{d},#{d}));", .{ self.items[0], self.items[1] });
            },
            4 => {
                self.random.shuffle(u64, &self.contained);
                self.contained_len = 2 + self.random.uintLessThan(usize, 2);
                var buffer: [64]u8 = undefined;
                var list: std.Io.Writer = .fixed(&buffer);
                for (self.contained[0..self.contained_len], 0..) |id, i| try list.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
                try self.put("#50=IFCRELCONTAINEDINSPATIALSTRUCTURE('0Cmp000000000000000050',#2,$,$,({s}),#40);", .{list.buffered()});
            },
            5 => {
                self.xdim = self.pick([]const u8, &.{ "4.", "4.0", "0.4E1", "5.", "4.000001" });
                try self.put("#117=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{s},0.3);", .{self.xdim});
            },
            6 => {
                self.name = self.pick([]const u8, &.{ "Wall 1", "Renamed", "Wall #1" });
                try self.put("#110=IFCWALL('0Cmp000000000000000110',#{d},'{s}',$,$,#111,#112,$,$);", .{ self.owner, self.name });
            },
            7 => {
                self.point = switch (self.random.uintLessThan(u8, 3)) {
                    0 => 114,
                    1 => try self.fresh("IFCCARTESIANPOINT((1.,0.,0.));", .{}),
                    else => try self.fresh("IFCCARTESIANPOINT((1.5,0.,0.));", .{}),
                };
                try self.put("#113=IFCAXIS2PLACEMENT3D(#{d},$,$);", .{self.point});
            },
            8 => {
                self.pset_swapped = !self.pset_swapped;
                if (self.pset_swapped) {
                    try self.put("#60=IFCPROPERTYSET('0Cmp000000000000000060',#2,'Pset_WallCommon',$,(#62,#61));", .{});
                } else try self.put("#60=IFCPROPERTYSET('0Cmp000000000000000060',#2,'Pset_WallCommon',$,(#61,#62));", .{});
            },
            9 => {
                self.fire = self.pick([]const u8, &.{ "EI60", "EI90" });
                try self.put("#61=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('{s}'),$);", .{self.fire});
            },
            10 => {
                self.profile126 = self.pick(u64, &.{ 117, 127 });
                try self.put("#126=IFCEXTRUDEDAREASOLID(#{d},#21,#23,3.);", .{self.profile126});
            },
            11 => {
                // Wall 3's key: valid, missing, or shared with the twins.
                switch (self.random.uintLessThan(u8, 3)) {
                    0 => try self.put("#130=IFCWALL('0Cmp000000000000000130',#2,'Wall 3',$,$,#131,#132,$,$);", .{}),
                    1 => try self.put("#130=IFCWALL($,#2,'Wall 3',$,$,#131,#132,$,$);", .{}),
                    else => try self.put("#130=IFCWALL('0Cmp000000000000000077',#2,'Wall 3',$,$,#131,#132,$,$);", .{}),
                }
            },
            12 => {
                // Re-point wall 2's placement at an equal or a moved copy.
                const point = switch (self.random.uintLessThan(u8, 3)) {
                    0 => 124,
                    1 => try self.fresh("IFCCARTESIANPOINT((2.,0.,0.));", .{}),
                    else => try self.fresh("IFCCARTESIANPOINT((2.,1.,0.));", .{}),
                };
                try self.put("#123=IFCAXIS2PLACEMENT3D(#{d},$,$);", .{point});
            },
            13 => {
                // Wall 1's owner history: the shared one, an equal copy or a later one.
                self.owner = switch (self.random.uintLessThan(u8, 3)) {
                    0 => 2,
                    1 => try self.fresh("IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,1700000000);", .{}),
                    else => try self.fresh("IFCOWNERHISTORY(#3,#4,$,.MODIFIED.,$,$,$,1800000000);", .{}),
                };
                try self.put("#110=IFCWALL('0Cmp000000000000000110',#{d},'{s}',$,$,#111,#112,$,$);", .{ self.owner, self.name });
            },
            else => {
                // A touched row whose text is unchanged.
                try self.put("#116=IFCEXTRUDEDAREASOLID(#117,#21,#23,3.);", .{});
            },
        }
    }
};

/// Untouched incomplete evidence in the base store: a GlobalId-less wall and
/// duplicated twins with relationships to them, a dangling material, and a
/// dangling item inside wall 3's representation. The walk must seed them.
const incomplete_rows =
    \\#140=IFCWALL($,#2,'Loose',$,$,$,$,$,$);
    \\#75=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000075',#2,$,$,(#140),#74);
    \\#76=IFCRELASSOCIATESMATERIAL('0Cmp000000000000000076',#2,$,$,(#120),#9999);
    \\#77=IFCWALL('0Cmp000000000000000077',#2,'Twin',$,$,$,$,$,$);
    \\#78=IFCWALL('0Cmp000000000000000077',#2,'Twin 2',$,$,$,$,$,$);
    \\#79=IFCRELCONTAINEDINSPATIALSTRUCTURE('0Cmp000000000000000079',#2,$,$,(#77),#40);
    \\#119=IFCSHAPEREPRESENTATION(#20,'Axis','Curve2D',(#9997));
    \\
;

fn randomSource() ![]u8 {
    const plain = try paritySource();
    defer a.free(plain);
    const rows = try insertRows(a, plain, incomplete_rows);
    defer a.free(rows);
    return replaceOnce(a, rows, "#132=IFCPRODUCTDEFINITIONSHAPE($,$,(#135));", "#132=IFCPRODUCTDEFINITIONSHAPE($,$,(#135,#119));");
}

test "compare review: fast path equals the full path over random edit scripts" {
    var categories = compare.types.defaultCategories(.semantic);
    categories.insert(.provenance);
    for ([_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 }) |seed| {
        const bytes = try if (seed % 2 == 0) randomSource() else paritySource();
        defer a.free(bytes);
        const model = try Model.open(a, bytes, 100 + seed);
        defer model.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        var script: Script = .{ .model = model, .random = prng.random() };
        // The base revision and the previous one stay pinned.
        const base = try model.acquire();
        defer base.releaseLocked();
        var previous = try model.acquire();
        defer previous.releaseLocked();
        for (0..12) |_| {
            try model.overlay.begin();
            const steps = 1 + prng.random().uintLessThan(usize, 3);
            for (0..steps) |_| try script.step();
            _ = try model.overlay.commit(model.base());
            const head = try model.acquire();
            defer {
                previous.releaseLocked();
                previous = head;
            }
            for ([_]*pin.Snapshot{ base, previous }, 0..) |earlier, k| {
                const request: compare.Request = if (k == 0) .{} else .{ .categories = categories };
                const fast = try expectParity(earlier, head, request);
                defer fast.destroy();
            }
        }
    }
}

test "compare (#296): zero-hashing census and O(affected) delta parity on scaled models and structural edge cases" {
    // 1. 500 walls: 1 name edit, 1 added pset, 1 placement change, 1 geometry change,
    //    1 added wall, 1 deleted wall, undo/redo, and save parity.
    const scaled = try ct.Fixture.source(a, .{ .walls = 500 });
    defer a.free(scaled);
    const model = try Model.open(a, scaled, 301);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();

    // Name edit on wall 1: fast path hashes only wall 1, exact parity with full.
    try edit(model, &.{"#110=IFCWALL('0Cmp000000000000000110',#2,'Renamed Wall 1',$,$,#111,#112,$,$);"});
    const renamed = try model.acquire();
    defer renamed.releaseLocked();
    {
        const fast = try expectParity(base, renamed, .{});
        defer fast.destroy();
        try t.expect(fast.execution.fast_path);
        try t.expect(fast.execution.hashed_base_rows <= 2);
        try t.expectEqual(@as(usize, 1), fast.products.items.len);
    }

    // Add a new property set attached to wall 2 only (all appended rows).
    {
        try model.overlay.begin();
        const o = &model.overlay;
        const pval_id = try o.reserveIds(model.base(), 3);
        const pset_id = pval_id + 1;
        const rel_id = pval_id + 2;
        var buf: [256]u8 = undefined;
        _ = try o.create(model.base(), try std.fmt.bufPrint(&buf, "#{d}=IFCPROPERTYSINGLEVALUE('Acoustic',$,IFCLABEL('Rw50'),$);", .{pval_id}));
        _ = try o.create(model.base(), try std.fmt.bufPrint(&buf, "#{d}=IFCPROPERTYSET('0Cmp000000000000900001',#2,'Pset_Acoustic',$,(#{d}));", .{ pset_id, pval_id }));
        _ = try o.create(model.base(), try std.fmt.bufPrint(&buf, "#{d}=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000900002',#2,$,$,(#120),#{d});", .{ rel_id, pset_id }));
        _ = try o.commit(model.base());
    }
    const with_pset = try model.acquire();
    defer with_pset.releaseLocked();
    {
        const fast = try expectParity(renamed, with_pset, .{});
        defer fast.destroy();
        try t.expect(fast.execution.fast_path);
        try t.expect(fast.execution.hashed_base_rows <= 60);
        try t.expectEqual(@as(usize, 1), fast.products.items.len);
        try t.expectEqual(@as(u64, 120), fast.products.items[0].to.?.id);
    }

    // Placement change, geometry change, and delete + undo/redo parity.
    try edit(model, &.{"#114=IFCCARTESIANPOINT((9.,0.,0.));"});
    const moved = try model.acquire();
    defer moved.releaseLocked();
    {
        const fast = try expectParity(with_pset, moved, .{});
        defer fast.destroy();
    }
    try edit(model, &.{"#117=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,6.,0.3);"});
    const reshaped = try model.acquire();
    defer reshaped.releaseLocked();
    {
        const fast = try expectParity(moved, reshaped, .{});
        defer fast.destroy();
    }
    // Update containment, delete unreferenced wall 4 (#140), and add a new wall; verify parity + undo/redo.
    {
        try model.overlay.begin();
        const o = &model.overlay;
        try model.replace(50, "#50=IFCRELCONTAINEDINSPATIALSTRUCTURE('0Cmp000000000000000050',#2,$,$,(#110,#120),#40);");
        _ = try o.delete(model.base(), 140);
        const new_wall_id = try o.reserveIds(model.base(), 1);
        var buf: [256]u8 = undefined;
        _ = try o.create(model.base(), try std.fmt.bufPrint(&buf, "#{d}=IFCWALL('0Cmp000000000000900099',#2,'Added Wall',$,$,#111,#112,$,$);", .{new_wall_id}));
        _ = try o.commit(model.base());
    }
    const deleted = try model.acquire();
    defer deleted.releaseLocked();
    {
        const fast = try expectParity(reshaped, deleted, .{});
        defer fast.destroy();
        try t.expectEqual(@as(u64, 1), fast.counts.removed);
        try t.expectEqual(@as(u64, 1), fast.counts.added);
    }
    _ = try model.overlay.undo();
    const undone = try model.acquire();
    defer undone.releaseLocked();
    {
        const fast = try expectParity(reshaped, undone, .{});
        defer fast.destroy();
        try t.expectEqual(@as(usize, 0), fast.entryCount());
    }
    _ = try model.overlay.redo();
    const redone = try model.acquire();
    defer redone.releaseLocked();
    {
        const fast = try expectParity(base, redone, .{});
        defer fast.destroy();
        const saved = try model.save();
        defer a.free(saved);
        const reopened = try ct.compareSources(scaled, saved, .{});
        defer reopened.destroy();
        const x = try ct.content(a, fast, 10);
        defer a.free(x);
        const y = try ct.content(a, reopened, 10);
        defer a.free(y);
        try t.expectEqualStrings(y, x);
    }

    // 2. Structural edge cases: top-down anonymous ordering (target > slot),
    //    cyclic IfcLocalPlacement, and unsupported IfcGridPlacement.
    const edge_rows =
        \\#900=IFCWALL('0Cmp000000000000000900',#2,'TopDown',$,$,#901,#902,$,$);
        \\#901=IFCLOCALPLACEMENT(#901,#903);
        \\#902=IFCPRODUCTDEFINITIONSHAPE($,$,(#904));
        \\#903=IFCAXIS2PLACEMENT3D(#905,$,$);
        \\#904=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#906));
        \\#905=IFCCARTESIANPOINT((1.,2.,3.));
        \\#906=IFCEXTRUDEDAREASOLID(#907,#903,#23,2.);
        \\#907=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
        \\#910=IFCGRIDPLACEMENT(#903,$);
        \\#911=IFCWALL('0Cmp000000000000000911',#2,'GridWall',$,$,#910,$,$,$);
        \\
    ;
    const edge_src = try ct.Fixture.source(a, .{ .extra_records = edge_rows });
    defer a.free(edge_src);
    const edge_model = try Model.open(a, edge_src, 302);
    defer edge_model.deinit();
    const edge_base = try edge_model.acquire();
    defer edge_base.releaseLocked();
    try edit(edge_model, &.{"#110=IFCWALL('0Cmp000000000000000110',#2,'Edited',$,$,#111,#112,$,$);"});
    const edge_head = try edge_model.acquire();
    defer edge_head.releaseLocked();
    const edge_fast = try expectParity(edge_base, edge_head, .{});
    defer edge_fast.destroy();
    try t.expect(edge_fast.execution.fast_path);
}

test "compare (#239): tolerance limits name the exhausted limit in coverage.reason" {
    const defaults: compare.types.Limits = .{};
    try t.expect(defaults.effectiveToleranceVisits(0) >= 4_194_304);
    try t.expect(defaults.effectiveTolerancePayloadBytes(0) >= 128 << 20);
    // Omitted (0) limits scale with paired root count; explicit values matching the
    // default numeric floor are preserved verbatim and never inflated.
    try t.expectEqual(@as(u64, 300_000 * 32), defaults.effectiveToleranceVisits(300_000));
    try t.expectEqual(@as(u64, 300_000 * 512), defaults.effectiveTolerancePayloadBytes(300_000));
    const explicit_direct: compare.types.Limits = .{
        .tolerance_visits = compare.types.default_tolerance_visits,
        .tolerance_payload_bytes = compare.types.default_tolerance_payload_bytes,
    };
    try t.expectEqual(compare.types.default_tolerance_visits, explicit_direct.effectiveToleranceVisits(300_000));
    try t.expectEqual(compare.types.default_tolerance_payload_bytes, explicit_direct.effectiveTolerancePayloadBytes(300_000));
    const wire = @import("compare/wire.zig");
    const explicit_wire = wire.limits(.{
        .tolerance_visits = compare.types.default_tolerance_visits,
        .tolerance_payload_bytes = compare.types.default_tolerance_payload_bytes,
    });
    try t.expectEqual(compare.types.default_tolerance_visits, explicit_wire.effectiveToleranceVisits(300_000));
    try t.expectEqual(compare.types.default_tolerance_payload_bytes, explicit_wire.effectiveTolerancePayloadBytes(300_000));
    const omitted_wire = wire.limits(.{});
    try t.expectEqual(@as(u64, 300_000 * 32), omitted_wire.effectiveToleranceVisits(300_000));
    try t.expectEqual(@as(u64, 300_000 * 512), omitted_wire.effectiveTolerancePayloadBytes(300_000));

    const before = try ct.Fixture.source(a, .{ .walls = 20 });
    defer a.free(before);
    const model = try Model.open(a, before, 303);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();

    // Change the profile width of every wall so all 20 trigger representation descent.
    try model.overlay.begin();
    var buf: [128]u8 = undefined;
    for (1..21) |k| {
        const prof_id: u64 = 100 + 10 * @as(u64, @intCast(k)) + 7;
        const stmt = try std.fmt.bufPrint(&buf, "#{d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,5.5,0.3);", .{prof_id});
        try model.replace(prof_id, stmt);
    }
    _ = try model.overlay.commit(model.base());
    const after = try model.acquire();
    defer after.releaseLocked();

    // Exhaust tolerance_visits first.
    const by_visits = try expectParity(base, after, .{ .limits = .{ .tolerance_visits = 20, .tolerance_payload_bytes = 10_000_000 } });
    defer by_visits.destroy();
    try t.expectEqual(compare.result.Status.partial, by_visits.status);
    try t.expect(by_visits.execution.tolerance_exhausted);
    try t.expectEqual(@as(u64, 20), by_visits.execution.descent_visits);
    const rep_v = by_visits.coverage[@backingInt(compare.types.Category.representation)];
    try t.expectEqual(compare.types.CoverageState.partial, rep_v.state);
    try t.expectEqualStrings("tolerance_visits", rep_v.reason);

    // Exhaust tolerance_payload_bytes first.
    const by_bytes = try expectParity(base, after, .{ .limits = .{ .tolerance_visits = 10_000_000, .tolerance_payload_bytes = 400 } });
    defer by_bytes.destroy();
    try t.expectEqual(compare.result.Status.partial, by_bytes.status);
    try t.expect(by_bytes.execution.tolerance_exhausted);
    try t.expect(by_bytes.execution.tolerance_payload_bytes <= 400);
    const rep_b = by_bytes.coverage[@backingInt(compare.types.Category.representation)];
    try t.expectEqual(compare.types.CoverageState.partial, rep_b.state);
    try t.expectEqualStrings("tolerance_payload_bytes", rep_b.reason);
}

test "compare review: buildCensus cancellation and allocation failure safety (no double free or leak)" {
    const control_mod = @import("compare/control.zig");
    const sources = [_][]const u8{
        // Ordinary fixture (exercises Census.buildFast).
        try ct.Fixture.source(a, .{ .material = "Concrete" }),
        // Anonymous cycle fixture (exercises Census.indexFromAudit fallback).
        try ct.Fixture.source(a, .{
            .extra_records = "#950=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#951));\n#951=IFCMAPPEDITEM(#952,#951);\n#952=IFCREPRESENTATIONMAP(#21,#950);\n",
        }),
    };
    defer for (sources) |s| a.free(s);

    const ProbeCtx = struct {
        token: std.atomic.Value(u32) = .init(0),
        target: control_mod.Phase,

        fn observe(ctx: *anyopaque, phase: control_mod.Phase, _: usize, after: bool) void {
            if (after) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase == self.target) self.token.store(1, .release);
        }
    };

    const CheckAlloc = struct {
        fn run(alloc: std.mem.Allocator, borrow: *const pin.Borrow, table: *const compare.evidence.TypeTable) !void {
            var census = try compare.engine.buildCensus(alloc, borrow, table, .{}, null);
            census.deinit(alloc);
        }
    };

    for (sources, 0..) |src, idx| {
        const model = try Model.open(a, src, 400 + idx);
        defer model.deinit();
        const snap = try model.acquire();
        defer snap.releaseLocked();
        var borrow = try pin.Borrow.begin(snap);
        defer borrow.end();
        var table = try compare.evidence.TypeTable.init(a, borrow.schema());
        defer table.deinit(a);

        // 1. Cancellation on the very first `.walk` (and `.traversal`) check must not double-free or leak.
        for ([_]control_mod.Phase{ .walk, .traversal }) |phase| {
            var probe_ctx: ProbeCtx = .{ .target = phase };
            const ctrl: control_mod.Control = .{
                .cancellation = &probe_ctx.token,
                .probe = .{ .context = &probe_ctx, .observe = ProbeCtx.observe },
            };
            try t.expectError(error.Cancelled, compare.engine.buildCensus(a, &borrow, &table, ctrl, null));
        }

        // 2. Exhaustive OOM injection across every allocation in buildCensus (both fast and audit fallback).
        try t.checkAllAllocationFailures(a, CheckAlloc.run, .{ &borrow, &table });
    }
}

test "compare review: sparse product selection is linear when many touched walls share one containment" {
    const control_mod = @import("compare/control.zig");
    const CountProbe = struct {
        checks: usize = 0,
        fn observe(ctx: *anyopaque, phase: control_mod.Phase, _: usize, after: bool) void {
            if (!after and phase == .traversal) {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.checks += 1;
            }
        }
    };

    var counts: [2]usize = undefined;
    for ([_]u32{ 1000, 4000 }, 0..) |n, idx| {
        const contained = try a.alloc(u32, n);
        defer a.free(contained);
        for (contained, 0..) |*slot, i| slot.* = @intCast(i + 1);
        const src = try ct.Fixture.source(a, .{ .walls = n, .contained_walls = contained });
        defer a.free(src);
        const model = try Model.open(a, src, 410 + idx);
        defer model.deinit();
        const base = try model.acquire();
        defer base.releaseLocked();

        // Build census once before editing.
        var base_borrow = try pin.Borrow.begin(base);
        var table = try compare.evidence.TypeTable.init(a, base_borrow.schema());
        defer table.deinit(a);
        var census = try compare.engine.buildCensus(a, &base_borrow, &table, .{}, null);
        defer census.deinit(a);
        base_borrow.end();

        try model.overlay.begin();
        var buf: [256]u8 = undefined;
        var g: [22]u8 = undefined;
        for (1..n + 1) |k| {
            const b: u64 = 100 + 10 * @as(u64, @intCast(k));
            const stmt = try std.fmt.bufPrint(&buf, "#{d}=IFCWALL('{s}',#2,'Edited {d}',$,$,#{d},#{d},$,$);", .{ b, ct.Fixture.guid(&g, @intCast(b)), k, b + 1, b + 2 });
            try model.replace(b, stmt);
        }
        _ = try model.overlay.commit(model.base());
        const head = try model.acquire();
        defer head.releaseLocked();

        var pair = try ct.Pair.initSnapshots(base, head);
        defer pair.deinit();
        var probe: CountProbe = .{};
        const Cache = struct {
            c: *const compare.engine.Census,
            fn get(ctx: *anyopaque, _: *const pin.Borrow, _: *const compare.evidence.TypeTable, _: control_mod.Control, _: ?compare.engine.AbortEndpoints) !*const compare.engine.Census {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                return self.c;
            }
        };
        var cache: Cache = .{ .c = &census };
        const res = try compare.compare(
            a,
            .{ .borrow = &pair.borrows[0], .census = .{ .context = &cache, .get = Cache.get } },
            .{ .borrow = &pair.borrows[1] },
            .{ .control = .{ .probe = .{ .context = &probe, .observe = CountProbe.observe } } },
        );
        defer res.destroy();
        try t.expect(res.execution.fast_path);
        try t.expectEqual(@as(usize, n), res.products.items.len);
        counts[idx] = probe.checks;
    }
    // Scaling 4x walls (500 -> 2000) must stay linear (< 6x traversal checks; quadratic would be ~16x).
    try t.expect(counts[1] < counts[0] * 6);
}

test "compare review: over_budget entry detail names depth_limit and multi-category coverage shares limit reason" {
    // Reproducer A: profile width change with depth = 1 -> over_budget entry detail names depth_limit.
    {
        const before = try ct.Fixture.source(a, .{ .walls = 1, .contained_walls = &.{1}, .xdim = "4." });
        defer a.free(before);
        const after = try ct.Fixture.source(a, .{ .walls = 1, .contained_walls = &.{1}, .xdim = "6." });
        defer a.free(after);
        const res = try ct.compareSources(before, after, .{ .limits = .{ .depth = 1 } });
        defer res.destroy();
        try t.expectEqual(compare.result.Status.partial, res.status);
        const rep = res.coverage[@backingInt(compare.types.Category.representation)];
        try t.expectEqual(compare.types.CoverageState.partial, rep.state);
        try t.expectEqualStrings("depth_limit", rep.reason);
        var found_detail = false;
        for (res.allEntries()) |entry| {
            if (entry.section == .unresolved and entry.kind == .over_budget) {
                try t.expect(std.mem.indexOf(u8, entry.detail, "depth_limit") != null);
                found_detail = true;
            }
        }
        try t.expect(found_detail);
    }

    // Reproducer B: material name change with tolerance_visits = 1 -> both attributes and relationships
    // coverage are partial AND both report reason "tolerance_visits".
    {
        const before = try ct.Fixture.source(a, .{ .walls = 1, .contained_walls = &.{1}, .material = "one" });
        defer a.free(before);
        const after = try ct.Fixture.source(a, .{ .walls = 1, .contained_walls = &.{1}, .material = "two" });
        defer a.free(after);
        const res = try ct.compareSources(before, after, .{ .limits = .{ .tolerance_visits = 1 } });
        defer res.destroy();
        try t.expectEqual(compare.result.Status.partial, res.status);
        const attr_cov = res.coverage[@backingInt(compare.types.Category.attributes)];
        const rel_cov = res.coverage[@backingInt(compare.types.Category.relationships)];
        try t.expectEqual(compare.types.CoverageState.partial, attr_cov.state);
        try t.expectEqual(compare.types.CoverageState.partial, rel_cov.state);
        try t.expectEqualStrings("tolerance_visits", attr_cov.reason);
        try t.expectEqualStrings("tolerance_visits", rel_cov.reason);
    }
}

test "compare review: commented STEP placement attributes produce zero unresolved census roots" {
    const plain = try ct.Fixture.source(a, .{});
    defer a.free(plain);
    const commented = try replaceOnce(a, plain, "#21=IFCAXIS2PLACEMENT3D(#22,$,$);", "#21=IFCAXIS2PLACEMENT3D(#22,/*ok*/$,$);");
    defer a.free(commented);

    const model = try Model.open(a, commented, 420);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    {
        var borrow = try pin.Borrow.begin(base);
        defer borrow.end();
        var table = try compare.evidence.TypeTable.init(a, borrow.schema());
        defer table.deinit(a);
        var census = try compare.engine.buildCensus(a, &borrow, &table, .{}, null);
        defer census.deinit(a);
        try t.expectEqual(@as(usize, 0), census.unresolved.len);
    }

    try edit(model, &.{"#110=IFCWALL('0Cmp000000000000000110',#2,'CommentedOK',$,$,#111,#112,$,$);"});
    const head = try model.acquire();
    defer head.releaseLocked();
    const fast = try expectParity(base, head, .{});
    defer fast.destroy();
    try t.expect(fast.execution.fast_path);
    try t.expectEqual(compare.result.Status.complete, fast.status);
    try t.expectEqual(@as(usize, 1), fast.products.items.len);
}

test "compare review: duplicate-heavy GUID indexing is O(N) on buildFast and indexFromAudit with exact rank order and OOM/cancel safety" {
    const census_mod = @import("compare/census.zig");
    const control_mod = @import("compare/control.zig");
    const dup_guid: [22]u8 = "0000000000000000000000".*;

    const buildDupSource = struct {
        fn make(alloc: std.mem.Allocator, dup_count: usize, with_cycle: bool) ![]u8 {
            var extra: std.Io.Writer.Allocating = .init(alloc);
            defer extra.deinit();
            const w = &extra.writer;
            for (0..dup_count) |i| {
                try w.print("#{d}=IFCWALL('{s}',#2,'Dup {d}',$,$,#111,#112,$,$);\n", .{ 1000 + i, dup_guid, i });
            }
            if (with_cycle) {
                try w.writeAll("#950=IFCSHAPEREPRESENTATION(#20,'Body','SweptSolid',(#951));\n#951=IFCMAPPEDITEM(#952,#951);\n#952=IFCREPRESENTATIONMAP(#21,#950);\n");
            }
            return ct.Fixture.source(alloc, .{ .extra_records = extra.written() });
        }
    }.make;

    // 1. Scaling & exact rank order on 4,096 walls sharing the placeholder GUID.
    const dup_count: usize = 4096;
    const big_src = try buildDupSource(a, dup_count, false);
    defer a.free(big_src);
    const big_model = try Model.open(a, big_src, 430);
    defer big_model.deinit();
    const big_base = try big_model.acquire();
    defer big_base.releaseLocked();

    {
        var borrow = try pin.Borrow.begin(big_base);
        defer borrow.end();
        var table = try compare.evidence.TypeTable.init(a, borrow.schema());
        defer table.deinit(a);

        // Direct buildFast path.
        var fast_census: compare.engine.Census = .{};
        defer fast_census.deinit(a);
        _ = try fast_census.buildFast(a, &borrow, &table, .{});
        try t.expect(fast_census.guid_insert_probes <= fast_census.roots.len * 4);

        var expected_ranks: std.ArrayList(u32) = .empty;
        defer expected_ranks.deinit(a);
        for (fast_census.roots, 0..) |root, rank| {
            if (root.valid and std.mem.eql(u8, &root.guid, &dup_guid)) {
                try expected_ranks.append(a, @intCast(rank));
            }
        }
        try t.expectEqual(dup_count, expected_ranks.items.len);

        var fast_occupied: usize = 0;
        for (fast_census.guid_table) |head| {
            if (head != census_mod.empty_rank) fast_occupied += 1;
        }
        // Only one bucket per distinct valid GUID (base fixture roots + 1 shared placeholder GUID).
        try t.expectEqual(fast_census.roots.len - dup_count + 1, fast_occupied);

        var fast_matches: std.ArrayList(u32) = .empty;
        defer fast_matches.deinit(a);
        try fast_census.appendRootsWithGuid(dup_guid, a, &fast_matches);
        try t.expectEqualSlices(u32, expected_ranks.items, fast_matches.items);

        // Unique GUID and absent GUID lookups still work cleanly.
        var unique_matches: std.ArrayList(u32) = .empty;
        defer unique_matches.deinit(a);
        var proj_guid: [22]u8 = undefined;
        _ = ct.Fixture.guid(&proj_guid, 1);
        try fast_census.appendRootsWithGuid(proj_guid, a, &unique_matches);
        try t.expectEqual(@as(usize, 1), unique_matches.items.len);
        unique_matches.clearRetainingCapacity();
        try fast_census.appendRootsWithGuid("0Cmp999999999999999999".*, a, &unique_matches);
        try t.expectEqual(@as(usize, 0), unique_matches.items.len);

        // Direct indexFromAudit path over the exact same roots.
        var audit_census: compare.engine.Census = .{};
        defer audit_census.deinit(a);
        audit_census.roots = try a.dupe(@import("compare/identity.zig").Root, fast_census.roots);
        try audit_census.indexFromAudit(a, &borrow, &table, .{});
        try t.expect(audit_census.guid_insert_probes <= audit_census.roots.len * 4);

        var audit_occupied: usize = 0;
        for (audit_census.guid_table) |head| {
            if (head != census_mod.empty_rank) audit_occupied += 1;
        }
        try t.expectEqual(fast_occupied, audit_occupied);
        try t.expectEqualSlices(u32, fast_census.irregular, audit_census.irregular);

        var audit_matches: std.ArrayList(u32) = .empty;
        defer audit_matches.deinit(a);
        try audit_census.appendRootsWithGuid(dup_guid, a, &audit_matches);
        try t.expectEqualSlices(u32, expected_ranks.items, audit_matches.items);

        // End-to-end buildCensus (exercises buildFast -> full audit -> indexFromAudit).
        var built = try compare.engine.buildCensus(a, &borrow, &table, .{}, null);
        defer built.deinit(a);
        try t.expect(built.guid_insert_probes <= built.roots.len * 4);
        var built_matches: std.ArrayList(u32) = .empty;
        defer built_matches.deinit(a);
        try built.appendRootsWithGuid(dup_guid, a, &built_matches);
        try t.expectEqualSlices(u32, expected_ranks.items, built_matches.items);
    }

    // Fast-path vs full compare parity on a duplicate-heavy model after an edit.
    try edit(big_model, &.{"#110=IFCWALL('0Cmp000000000000000110',#2,'RenamedWithDups',$,$,#111,#112,$,$);"});
    const big_head = try big_model.acquire();
    defer big_head.releaseLocked();
    const parity = try expectParity(big_base, big_head, .{});
    defer parity.destroy();
    try t.expect(parity.execution.fast_path);

    // 2. OOM injection & cancellation safety on duplicate-heavy fixtures (both buildFast and indexFromAudit).
    const ProbeCtx = struct {
        token: std.atomic.Value(u32) = .init(0),
        target: control_mod.Phase,

        fn observe(ctx: *anyopaque, phase: control_mod.Phase, _: usize, after: bool) void {
            if (after) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (phase == self.target) self.token.store(1, .release);
        }
    };
    const CheckAlloc = struct {
        fn run(alloc: std.mem.Allocator, borrow: *const pin.Borrow, table: *const compare.evidence.TypeTable) !void {
            var census = try compare.engine.buildCensus(alloc, borrow, table, .{}, null);
            census.deinit(alloc);
        }
    };

    const oom_sources = [_][]const u8{
        try buildDupSource(a, 16, false),
        try buildDupSource(a, 16, true),
    };
    defer for (oom_sources) |s| a.free(s);

    for (oom_sources, 0..) |src, idx| {
        const model = try Model.open(a, src, 435 + idx);
        defer model.deinit();
        const snap = try model.acquire();
        defer snap.releaseLocked();
        var borrow = try pin.Borrow.begin(snap);
        defer borrow.end();
        var table = try compare.evidence.TypeTable.init(a, borrow.schema());
        defer table.deinit(a);

        for ([_]control_mod.Phase{ .walk, .traversal }) |phase| {
            var probe_ctx: ProbeCtx = .{ .target = phase };
            const ctrl: control_mod.Control = .{
                .cancellation = &probe_ctx.token,
                .probe = .{ .context = &probe_ctx, .observe = ProbeCtx.observe },
            };
            try t.expectError(error.Cancelled, compare.engine.buildCensus(a, &borrow, &table, ctrl, null));
        }

        try t.checkAllAllocationFailures(a, CheckAlloc.run, .{ &borrow, &table });
    }
}
