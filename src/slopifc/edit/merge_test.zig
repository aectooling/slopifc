const std = @import("std");
const merge = @import("merge.zig");
const pin = @import("pin.zig");
const Model = @import("pin_test.zig").Model;
const a = std.testing.allocator;
const eq = std.testing.expectEqual;
const expect = std.testing.expect;

pub const target = @embedFile("fixtures/merge-target.ifc.txt");
pub const donor = @embedFile("fixtures/merge-donor.ifc.txt");

const Pair = struct {
    target_model: *Model,
    donor_model: *Model,
    target_pin: *pin.Snapshot,
    donor_pin: *pin.Snapshot,
    left: pin.Borrow,
    right: pin.Borrow,

    fn open(left: []const u8, right: []const u8) !Pair {
        const target_model = try Model.openWithExtensions(a, left, 1);
        errdefer target_model.deinit();
        const donor_model = try Model.openWithExtensions(a, right, 2);
        errdefer donor_model.deinit();
        const target_pin = try pin.acquire(target_model.host(), null);
        errdefer target_pin.releaseLocked();
        const donor_pin = try pin.acquire(donor_model.host(), null);
        errdefer donor_pin.releaseLocked();
        var base = try pin.Borrow.begin(target_pin);
        errdefer base.end();
        return .{
            .target_model = target_model,
            .donor_model = donor_model,
            .target_pin = target_pin,
            .donor_pin = donor_pin,
            .left = base,
            .right = try pin.Borrow.begin(donor_pin),
        };
    }

    fn deinit(self: *Pair) void {
        self.right.end();
        self.left.end();
        self.donor_pin.releaseLocked();
        self.target_pin.releaseLocked();
        self.donor_model.deinit();
        self.target_model.deinit();
    }
};

fn output(pair: *Pair, plan: *const merge.Plan, donor_input: merge.Source) ![]u8 {
    var pull = try merge.Pull.init(plan, &pair.left, donor_input, .{});
    defer pull.deinit();
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var buffer: [47]u8 = undefined;
    while (try pull.next(&buffer)) |bytes| {
        try result.appendSlice(a, bytes);
        try pull.accept();
    }
    const receipt = try pull.result();
    var hash: [32]u8 = undefined;
    std.crypto.hash.blake2.Blake2s256.hash(result.items, &hash, .{});
    try eq(hash, receipt.digest);
    try eq(result.items.len, receipt.emitted_bytes);
    return result.toOwnedSlice(a);
}

test "merge joins compatible spatial anchors and rewrites only actual donor tokens" {
    const extra = "#29=IFCPROPERTYSINGLEVALUE('Binary',$,IFCBINARY(\"0ABCD\"),$);\n";
    const with_binary = try std.mem.replaceOwned(u8, a, donor, "#22=", extra ++ "#22=");
    defer a.free(with_binary);
    var pair = try Pair.open(target, with_binary);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{}, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    try eq(pair.right.count(), plan.mappings.items.len);
    const high = 9007199254740993;
    const wall = for (plan.mappings.items) |item| {
        if (item.donor == high) break item.target;
    } else return error.TestUnexpectedResult;
    try expect(wall > high);
    try eq(@as(usize, 3), plan.mappingPage(1, 3).len);
    const bytes = try output(&pair, &plan, source);
    defer a.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "IFCLABEL('quoted #1')") != null);
    try expect(std.mem.indexOf(u8, bytes, "/* #6 */") != null);
    try expect(std.mem.indexOf(u8, bytes, "IFCBINARY(\"0ABCD\")") != null);

    const reopened = try Model.open(a, bytes, 3);
    defer reopened.deinit();
    const snapshot = try pin.acquire(reopened.host(), null);
    defer snapshot.releaseLocked();
    var view = try pin.Borrow.begin(snapshot);
    defer view.end();
    try eq(plan.summary.output_rows, view.count());
    try eq(@as(u32, 1), plan.patches.count());
    var rows = pair.left.rows();
    while (try rows.next()) |row| {
        if (row.id == 18) continue;
        try std.testing.expectEqualStrings(try pair.left.statement(row), try view.statement(view.byId(row.id).?));
    }
    var projects = view.rowsOfType(view.schema().entityIndex("IFCPROJECT").?, false);
    try eq(@as(u64, 6), (try projects.next()).?.id);
    try eq(null, try projects.next());
    const members = try std.fmt.allocPrint(a, "(#{d},#{d})", .{ high, wall });
    defer a.free(members);
    try std.testing.expectEqualStrings(members, view.attribute(view.byId(18).?, 4).?);
    const placement = (try view.value(view.byId(wall).?, &.{5})).ref;
    try eq(@as(u64, 15), (try view.value(view.byId(placement).?, &.{0})).ref);

    var relay: merge.Relay = .{ .stamp = pair.right.stamp(), .schema = pair.right.schema(), .bom = false };
    defer relay.deinit(a);
    var donor_rows = pair.right.rows();
    while (try donor_rows.next()) |row| {
        const statement = try a.dupe(u8, try pair.right.statement(row));
        errdefer a.free(statement);
        try relay.add(a, statement);
    }
    const relayed: merge.Source = .{ .relay = &relay };
    var paired = try merge.planMerge(a, &pair.left, relayed, .{}, .{});
    defer paired.deinit();
    const replay = try output(&pair, &paired, relayed);
    defer a.free(replay);
    try std.testing.expectEqualStrings(bytes, replay);
}

test "merge decodes wrapped GlobalIds and context strings (#163)" {
    const with_wrapped_ctx = try std.mem.replaceOwned(u8, a, donor, "'Model'", "'Mo\ndel'");
    defer a.free(with_wrapped_ctx);
    const with_wrapped_site = try std.mem.replaceOwned(u8, a, with_wrapped_ctx, "'0000000000000000000007'", "'0000000000\r\n000000000007'");
    defer a.free(with_wrapped_site);
    const with_wrapped_wall = try std.mem.replaceOwned(u8, a, with_wrapped_site, "'1000000000000000000017'", "'1000000000\\N\\000000000017'");
    defer a.free(with_wrapped_wall);

    var pair = try Pair.open(target, with_wrapped_wall);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{}, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    const bytes = try output(&pair, &plan, source);
    defer a.free(bytes);
    const reopened = try Model.open(a, bytes, 4);
    defer reopened.deinit();
}

fn makeIfc4(body: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n{s}ENDSEC;\nEND-ISO-10303-21;\n",
        .{body},
    );
}

fn makeIfc2x3(body: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\nFILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC2X3'));\nENDSEC;\nDATA;\n{s}ENDSEC;\nEND-ISO-10303-21;\n",
        .{body},
    );
}

fn countTag(bytes: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, pos, needle)) |idx| {
        count += 1;
        pos = idx + needle.len;
    }
    return count;
}

fn mergeChecked(left_bytes: []const u8, right_bytes: []const u8) ![]u8 {
    var pair = try Pair.open(left_bytes, right_bytes);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{}, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    const bytes = try output(&pair, &plan, source);
    errdefer a.free(bytes);

    // Also verify incremental cooperative stepping produces byte-identical output.
    var planner: merge.Planner = undefined;
    try planner.init(a, &pair.left, source, .{}, .{});
    defer planner.deinit();
    while (!try planner.step(64)) {}
    var stepped = planner.take();
    defer stepped.deinit();
    try eq(null, stepped.conflict);
    const stepped_bytes = try output(&pair, &stepped, source);
    defer a.free(stepped_bytes);
    try std.testing.expectEqualStrings(bytes, stepped_bytes);

    // Ensure merged output reopens cleanly with zero broken references.
    const reopened = try Model.open(a, bytes, 9);
    defer reopened.deinit();
    return bytes;
}

fn withMergeRows(file: []const u8, rows: []const u8) ![]u8 {
    const at = std.mem.lastIndexOf(u8, file, "ENDSEC;").?;
    return std.fmt.allocPrint(a, "{s}{s}\n{s}", .{ file[0..at], rows, file[at..] });
}

const room =
    \\#30=IFCSPACE('0000000000000000000030',$,'1.01',$,$,#31,$,$,.ELEMENT.,.INTERNAL.,$);
    \\#31=IFCLOCALPLACEMENT(#15,#2);
    \\#32=IFCRELAGGREGATES('0000000000000000000032',$,$,$,#9,(#30));
;

test "merge joins nested spatial zones and rooms regardless of donor order (#144)" {
    const rows =
        \\#33=IFCSPATIALZONE('0000000000000000000033',$,'Ventilation',$,$,#31,$,$,.VENTILATION.);
        \\#34=IFCRELAGGREGATES('0000000000000000000034',$,$,$,#30,(#33));
        \\
    ++ room;
    const left = try withMergeRows(target, rows);
    defer a.free(left);
    const right = try withMergeRows(donor, rows ++
        \\#35=IFCMEDICALDEVICE('1000000000000000000035',$,'Bed',$,$,#36,$,$,$);
        \\#36=IFCLOCALPLACEMENT(#31,#37);
        \\#37=IFCAXIS2PLACEMENT3D(#38,$,$);
        \\#38=IFCCARTESIANPOINT((1.,2.,3.));
        \\#39=IFCRELCONTAINEDINSPATIALSTRUCTURE('1000000000000000000039',$,$,$,(#35),#33);
    );
    defer a.free(right);
    var pair = try Pair.open(left, right);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{ .join_spaces_and_zones = true, .regenerate_donor_conflicts = true }, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    try eq(0, plan.guid_changes.items.len);
    const bytes = try output(&pair, &plan, source);
    defer a.free(bytes);
    try eq(1, countTag(bytes, "=IFCSPACE("));
    try eq(1, countTag(bytes, "=IFCSPATIALZONE("));
    try eq(1, countTag(bytes, "=IFCMEDICALDEVICE("));
    try eq(1, countTag(bytes, "),#33);"));
    try eq(1, countTag(bytes, "=IFCLOCALPLACEMENT(#31,"));
    try eq(1, countTag(bytes, "=IFCCARTESIANPOINT((1.,2.,3.))"));
}

test "merge refuses unsafe room joins even with donor regeneration (#144)" {
    const left = try withMergeRows(target, room);
    defer a.free(left);
    const shape =
        \\#40=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));
        \\#41=IFCSHAPEREPRESENTATION(#5,'Box','BoundingBox',(#42));
        \\#42=IFCBOUNDINGBOX(#1,1.,1.,1.);
    ;
    const moved =
        \\#40=IFCAXIS2PLACEMENT3D(#41,$,$);
        \\#41=IFCCARTESIANPOINT((1.,0.,0.));
    ;
    const Case = struct { from: []const u8, to: []const u8, extra: []const u8 = "", kind: []const u8 = "spatial_anchor_conflict", role: []const u8 };
    for ([_]Case{
        .{ .from = "#9,(#30)", .to = "#8,(#30)", .role = "Decomposes" },
        .{ .from = "#31,$,$", .to = "$,$,$", .role = "ObjectPlacement" },
        .{ .from = "(#15,#2)", .to = "(#31,#2)", .role = "ObjectPlacement" },
        .{ .from = "(#15,#2)", .to = "(#15,#40)", .extra = moved, .role = "ObjectPlacement" },
        .{ .from = "#31,$,$", .to = "#31,#40,$", .extra = shape, .role = "Representation" },
        .{ .from = "$,'1.01'", .to = "#40,'1.01'", .extra = "#40=IFCWALL('1000000000000000000040',$,'Wall',$,$,#31,$,$,$);", .kind = "unsupported_edge", .role = "Pruned IfcRoot" },
        .{ .from = "#30));", .to = "#30,#30));", .kind = "inverse_cardinality", .role = "RelatedObjects" },
        .{ .from = "0000000000000000000030", .to = "bad", .kind = "invalid_global_id", .role = "GlobalId" },
        .{ .from = "0000000000000000000030", .to = "0000000000000000000009", .kind = "duplicate_global_id", .role = "GlobalId" },
        .{
            .from = "IFCSPACE('0000000000000000000030',$,'1.01',$,$,#31,$,$,.ELEMENT.,.INTERNAL.,$)",
            .to = "IFCSPATIALZONE('0000000000000000000030',$,'1.01',$,$,#31,$,$,.VENTILATION.)",
            .role = "Spatial anchor identity",
        },
    }) |case| {
        const rows = try std.mem.concat(a, u8, &.{ room, "\n", case.extra });
        defer a.free(rows);
        const changed = try std.mem.replaceOwned(u8, a, rows, case.from, case.to);
        defer a.free(changed);
        const right = try withMergeRows(donor, changed);
        defer a.free(right);
        var pair = try Pair.open(left, right);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{
            .join_spaces_and_zones = true,
            .regenerate_donor_conflicts = true,
            .entropy = @splat(7),
        }, .{});
        defer plan.deinit();
        const conflict = plan.conflict orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.kind, @tagName(conflict.kind));
        try std.testing.expectEqualStrings(case.role, conflict.role);
        try eq(0, plan.summary.output_bytes);
    }
}

test "merge checks a shared material property DAG within a bounded work budget" {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a,
        \\#40=IFCMATERIAL('Oak',$,'wood');
        \\#41=IFCMATERIALPROPERTIES('P',$,(#100,#101),#40);
        \\
    );
    for (0..15) |i| {
        const id = 100 + 2 * i;
        for (0..2) |j| try rows.print(a, "#{d}=IFCCOMPLEXPROPERTY('P{d}',$,'U',(#{d},#{d}));\n", .{ id + j, id + j, id + 2, id + 3 });
    }
    try rows.appendSlice(a,
        \\#130=IFCPROPERTYSINGLEVALUE('A',$,IFCREAL(0.4),$);
        \\#131=IFCPROPERTYSINGLEVALUE('B',$,IFCREAL(0.5),$);
    );
    const left = try withMergeRows(target, rows.items);
    defer a.free(left);
    const right = try withMergeRows(donor, rows.items);
    defer a.free(right);
    var pair = try Pair.open(left, right);
    defer pair.deinit();
    var planner: merge.Planner = undefined;
    try planner.init(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
    defer planner.deinit();
    // Use the planner's byte charges instead of a wall-clock threshold.
    try expect(try planner.step(1_000_000));
    var plan = planner.take();
    defer plan.deinit();
    try eq(null, plan.conflict);
    const merged = try output(&pair, &plan, .{ .pinned = &pair.right });
    defer a.free(merged);
    try eq(@as(usize, 1), countTag(merged, "=IFCMATERIAL("));
}

test "merge checks a wide shared property once even if the last path is blocked, too deep or cyclic" {
    for ([_]LastPath{ .blocked, .deep, .cycle, .clear }) |last| try checkWideProperty(last);
}

const LastPath = enum { blocked, deep, cycle, clear };

fn checkWideProperty(last: LastPath) !void {
    const n = 512;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a, "#40=IFCCOMPLEXPROPERTY('Shared',$,'U',(");
    for (0..n) |i| try rows.print(a, "{s}#{d}", .{ if (i == 0) "" else ",", 100 + i });
    try rows.appendSlice(a, "));\n");
    for (0..n) |i| {
        if (i == n - 1 and (last == .deep or last == .cycle)) {
            const child: usize = if (last == .cycle) 40 else 10000;
            try rows.print(a, "#{d}=IFCCOMPLEXPROPERTY('end',$,'U',(#{d}));\n", .{ 100 + i, child });
        } else {
            try rows.print(a, "#{d}=IFCPROPERTYSINGLEVALUE('P{d}',$,IFCREAL(0.4),$);\n", .{ 100 + i, i });
        }
        try rows.print(a, "#{d}=IFCMATERIAL('M{d}',$,$);\n", .{ 100 + n + i, i });
        try rows.print(a, "#{d}=IFCMATERIALPROPERTIES('P',$,(#40),#{d});\n", .{ 100 + 2 * n + i, 100 + n + i });
    }
    if (last == .blocked) {
        try rows.appendSlice(a, "#50=IFCCLASSIFICATIONREFERENCE('https://example.org/','A','Test',$,$,$);\n");
        try rows.print(a, "#51=IFCEXTERNALREFERENCERELATIONSHIP($,$,#50,(#{d}));\n", .{99 + n});
    } else if (last == .deep) {
        for (0..32) |i| try rows.print(a, "#{d}=IFCCOMPLEXPROPERTY('C{d}',$,'U',(#{d}));\n", .{ 10000 + i, i, 10001 + i });
        try rows.appendSlice(a, "#10032=IFCPROPERTYSINGLEVALUE('Leaf',$,IFCREAL(0.4),$);\n");
    }
    const right = try withMergeRows(donor, rows.items);
    defer a.free(right);
    var pair = try Pair.open(target, right);
    defer pair.deinit();
    // Bound scratch space per distinct row too. A per-owner copy of the
    // shared SET or a table indexed by Express ID cannot fit here.
    var budget = @import("../limited_allocator.zig").LimitedAllocator.init(a, n * 4096);
    var planner: merge.Planner = undefined;
    try planner.init(budget.allocator(), &pair.left, .{ .pinned = &pair.right }, .{}, .{});
    defer planner.deinit();
    // Allow linear work per material, including scan, pruning and output.
    // Re-reading the shared SET at every owner would exceed this budget.
    try expect(try planner.step(n * 3_000));
    const info = planner.work.donor.dedup_heights.get(40).?;
    try eq(last == .deep or last == .cycle, info.limited);
    var plan = planner.take();
    defer plan.deinit();
    try eq(null, plan.conflict);
}

test "merge rechecks shared property height on deeper paths and refuses cycles" {
    for ([_]usize{ 29, 30, 0 }) |length| {
        var rows: std.ArrayList(u8) = .empty;
        defer rows.deinit(a);
        try rows.appendSlice(a,
            \\#40=IFCMATERIAL('Oak',$,'wood');
            \\#41=IFCMATERIALPROPERTIES('P',$,(#100,#200),#40);
            \\#100=IFCCOMPLEXPROPERTY('Shared',$,'U',(#101));
            \\#101=IFCPROPERTYSINGLEVALUE('Leaf',$,IFCREAL(0.4),$);
            \\
        );
        if (length == 0) {
            try rows.appendSlice(a, "#200=IFCCOMPLEXPROPERTY('A',$,'U',(#201));\n#201=IFCCOMPLEXPROPERTY('B',$,'U',(#200));");
        } else {
            // #100 is visited directly first, then again at the end of this chain.
            for (0..length) |i| {
                const child = if (i + 1 == length) 100 else 201 + i;
                try rows.print(a, "#{d}=IFCCOMPLEXPROPERTY('P{d}',$,'U',(#{d}));\n", .{ 200 + i, i, child });
            }
        }
        // This shorter path fits even after the first ran out of depth.
        // Both materials must stay local because they share #201.
        if (length == 30) try rows.appendSlice(a,
            \\#42=IFCMATERIAL('Ash',$,'wood');
            \\#43=IFCMATERIALPROPERTIES('P',$,(#201),#42);
        );
        const left = try withMergeRows(target, rows.items);
        defer a.free(left);
        const right = try withMergeRows(donor, rows.items);
        defer a.free(right);
        const merged = try mergeChecked(left, right);
        defer a.free(merged);
        const expected: usize = switch (length) {
            29 => 1, // A private DAG, exactly at the depth limit.
            30 => 4,
            else => 2,
        };
        try eq(expected, countTag(merged, "=IFCMATERIAL("));
        try eq(expected, countTag(merged, "=IFCMATERIALPROPERTIES("));
        if (length == 30) {
            var pair = try Pair.open(left, right);
            defer pair.deinit();
            var planner: merge.Planner = undefined;
            try planner.init(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
            defer planner.deinit();
            try expect(try planner.step(1_000_000));
            inline for (.{ &planner.work.target, &planner.work.donor }) |side| {
                try expect(side.dedup_heights.get(200).?.limited);
                const shorter = side.dedup_heights.get(201).?;
                try expect(!shorter.limited);
                try eq(@as(u8, 31), shorter.height);
                try expect(!side.dedup_heights.contains(41));
            }
        }
    }
}

test "merge preserves first occurrence order across the reference SET spill boundary" {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a, "#50=IFCCOLOURRGB($,0.8,0.7,0.6);\n#51=IFCSURFACESTYLESHADING(#50,$);\n");
    for (0..32) |i| try rows.print(a, "#{d}=IFCSURFACESTYLE('S{d}',.BOTH.,(#51));\n", .{ 100 + i, i });
    const left = try withMergeRows(target, rows.items);
    defer a.free(left);
    try rows.appendSlice(a,
        \\#200=IFCSURFACESTYLE('S7',.BOTH.,(#51));
        \\#201=IFCSURFACESTYLE('S16',.BOTH.,(#51));
        \\#202=IFCSURFACESTYLE('S25',.BOTH.,(#51));
        \\#203=IFCSTYLEDITEM($,(#107,#100,#101,#102,#103,#104,#105,#106,#108,#109,#110,#111,#112,#113,#114,#115,#200,#201,#116,#117,#118,#119,#120,#121,#122,#123,#124,#125,#126,#127,#128,#129,#130,#131,#202),$);
    );
    const right = try withMergeRows(donor, rows.items);
    defer a.free(right);
    const merged = try mergeChecked(left, right);
    defer a.free(merged);
    try expect(std.mem.indexOf(u8, merged, "IFCSTYLEDITEM($,(#107,#100,#101,#102,#103,#104,#105,#106,#108,#109,#110,#111,#112,#113,#114,#115,#116,#117,#118,#119,#120,#121,#122,#123,#124,#125,#126,#127,#128,#129,#130,#131),$)") != null);
}

test "merge anchors chained conversion and derived units in dependency order" {
    const rows =
        \\#30=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
        \\#31=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.1),#3);
        \\#32=IFCCONVERSIONBASEDUNIT(#30,.USERDEFINED.,'decimetre',#31);
        \\#33=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);
        \\#34=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.1),#32);
        \\#35=IFCCONVERSIONBASEDUNIT(#33,.USERDEFINED.,'centimetre',#34);
        \\#36=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#37=IFCDERIVEDUNITELEMENT(#36,1);
        \\#38=IFCDERIVEDUNITELEMENT(#35,-3);
        \\#39=IFCDERIVEDUNIT((#37,#38),.MASSDENSITYUNIT.,$);
        \\#40=IFCPROPERTYENUMERATION('Density',(IFCMASSDENSITYMEASURE(700.)),#39);
    ;
    const lhs = try withMergeRows(target, rows);
    defer a.free(lhs);
    const rhs = try withMergeRows(donor, rows);
    defer a.free(rhs);
    const left = try std.mem.replaceOwned(u8, a, lhs, "(#3)", "(#39,#35,#32,#36,#3)");
    defer a.free(left);
    for ([_][]const u8{ "(#3,#32,#35,#36,#39)", "(#35,#36,#39,#3,#32)", "(#39,#35,#32,#36,#3)", "(#39,#3)", "(#3)" }) |order| {
        const right = try std.mem.replaceOwned(u8, a, rhs, "(#3)", order);
        defer a.free(right);
        for ([_]bool{ false, true }) |reverse| {
            const bytes = if (reverse) try mergeChecked(right, left) else try mergeChecked(left, right);
            defer a.free(bytes);
            try eq(@as(usize, 2), countTag(bytes, "=IFCCONVERSIONBASEDUNIT("));
            try eq(@as(usize, 1), countTag(bytes, "=IFCDERIVEDUNIT("));
            try eq(@as(usize, 1), countTag(bytes, "=IFCPROPERTYENUMERATION("));
            try eq(@as(usize, 2), countTag(bytes, "=IFCSIUNIT("));
        }
    }
}

test "merge compares offset units in SI without changing implicit temperatures" {
    const Temp = struct {
        const kelvin = "#30=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.KELVIN.);\n";
        const celsius = "#30=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.DEGREE_CELSIUS.);\n";
        const dims = "#31=IFCDIMENSIONALEXPONENTS(0,0,0,0,1,0,0);\n";

        fn converted(comptime base: []const u8, comptime factor: []const u8, comptime shift: []const u8) []const u8 {
            return base ++ dims ++
                "#32=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(" ++ factor ++ "),#30);\n" ++
                "#33=IFCCONVERSIONBASEDUNITWITHOFFSET(#31,.THERMODYNAMICTEMPERATUREUNIT.,'Converted',#32," ++ shift ++ ");\n";
        }

        fn chained(comptime base: []const u8, comptime factor: []const u8, comptime shift: []const u8) []const u8 {
            return base ++
                "#34=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(" ++ factor ++ "),#33);\n" ++
                "#35=IFCCONVERSIONBASEDUNITWITHOFFSET(#31,.THERMODYNAMICTEMPERATUREUNIT.,'Chained',#34," ++ shift ++ ");\n";
        }

        fn model(file: []const u8, rows: []const u8, id: []const u8) ![]u8 {
            const units = try std.fmt.allocPrint(a, "(#3,#{s})", .{id});
            defer a.free(units);
            const assigned = try std.mem.replaceOwned(u8, a, file, "(#3)", units);
            defer a.free(assigned);
            const extra = try std.mem.concat(a, u8, &.{ rows, "#36=IFCPROPERTYSINGLEVALUE('T',$,IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$);\n" });
            defer a.free(extra);
            return withMergeRows(assigned, extra);
        }

        fn check(lhs: []const u8, lid: []const u8, rhs: []const u8, rid: []const u8, compatible: bool) !void {
            const one = try model(target, lhs, lid);
            defer a.free(one);
            const two = try model(donor, rhs, rid);
            defer a.free(two);
            for ([_]bool{ false, true }) |reverse| {
                const left = if (reverse) two else one;
                const right = if (reverse) one else two;
                if (compatible) {
                    const bytes = try mergeChecked(left, right);
                    defer a.free(bytes);
                    try eq(@as(usize, 2), countTag(bytes, "IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$"));
                } else {
                    var pair = try Pair.open(left, right);
                    defer pair.deinit();
                    var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
                    defer plan.deinit();
                    try expect(plan.conflict != null);
                    try eq(.incompatible_units, plan.conflict.?.kind);
                    try std.testing.expectEqualStrings("THERMODYNAMICTEMPERATUREUNIT", plan.conflict.?.role);
                }
            }
        }
    };
    try Temp.check(Temp.celsius, "30", Temp.converted(Temp.kelvin, "1.", "-273.15"), "33", true);
    inline for (.{ "273.15", "0.", "-273.15000001" }) |shift|
        try Temp.check(Temp.celsius, "30", Temp.converted(Temp.kelvin, "1.", shift), "33", false);

    // IFC 4.3 IfcConversionBasedUnitWithOffset example: F = 1.8 K - 459.67.
    const factor = "0.5555555555555556";
    const fahrenheit = comptime Temp.converted(Temp.kelvin, factor, "-459.67");
    try Temp.check(fahrenheit, "33", Temp.converted(Temp.celsius, factor, "32."), "33", true);
    try Temp.check(fahrenheit, "33", Temp.converted(Temp.celsius, factor, "-32."), "33", false);
    try Temp.check(fahrenheit, "33", Temp.kelvin, "30", false);
    try Temp.check(fahrenheit, "33", Temp.celsius, "30", false);
    try Temp.check(Temp.celsius, "30", Temp.chained(fahrenheit, "1.8", "-17.77777777777778"), "35", true);
    try Temp.check(Temp.kelvin, "30", Temp.chained(fahrenheit, "1.8", "255.3722222222222"), "35", true);
    try Temp.check(Temp.kelvin, "30", Temp.chained(fahrenheit, "1.8", "255.37222222222221"), "35", false);
    const split = comptime Temp.converted(Temp.celsius, factor, "16.");
    try Temp.check(fahrenheit, "33", Temp.chained(split, "1.", "16."), "35", true);
    try Temp.check(fahrenheit, "33", Temp.chained(split, "1.", "16.000000000000001"), "35", false);
    const from_c = comptime Temp.converted(Temp.celsius, factor, "32.");
    const rankine = comptime Temp.chained(fahrenheit, "1.", "459.67");
    try Temp.check(rankine, "35", Temp.chained(from_c, "1.", "459.67"), "35", true);
    try Temp.check(rankine, "35", Temp.chained(from_c, "1.", "459.67000000000001"), "35", false);
    try Temp.check(rankine, "35", Temp.converted(Temp.kelvin, factor, "1.E-20"), "33", false);

    // An unrelated recurring factor is not permission to round its product.
    const recurring = "0.1122222222222222";
    const exact_origin = comptime Temp.converted(Temp.kelvin, "1.", "-1.01");
    try Temp.check(Temp.converted(Temp.kelvin, recurring, "-9."), "33", Temp.chained(exact_origin, recurring, "0."), "35", false);

    // The binary64 origin after the two shifts is 256 K, not 273.15 K.
    // Neither the final magnitude nor a nearly equal scale proves equality.
    const large = comptime Temp.converted(Temp.celsius, "1.", "2.E18");
    const cancelled = comptime Temp.chained(large, "1.", "-2.E18");
    try Temp.check(cancelled, "35", Temp.celsius, "30", true);
    try Temp.check(cancelled, "35", Temp.converted(Temp.kelvin, "1.", "-256."), "33", false);
    try Temp.check(cancelled, "35", Temp.converted(Temp.kelvin, "1.0000000000000001", "-256."), "33", false);
    try Temp.check(cancelled, "35", Temp.converted(Temp.kelvin, "1.", "-273.150000000000001"), "33", false);
    try Temp.check(Temp.chained(large, "1.", "-2000000000000000001."), "35", Temp.celsius, "30", false);
    const mixed = comptime Temp.converted(Temp.celsius, "2.", "500000.");
    try Temp.check(Temp.chained(mixed, "0.5", "-999727."), "35", Temp.converted(Temp.kelvin, "1.", "-0.15"), "33", true);
    try Temp.check(Temp.chained(mixed, "0.5", "-999727."), "35", Temp.converted(Temp.kelvin, "1.", "-0.15000000000000001"), "33", false);
    const swallowed = comptime Temp.converted(Temp.celsius, "1.", "1.E20");
    try Temp.check(Temp.chained(swallowed, "1.", "-1.E20"), "35", Temp.celsius, "30", true);
    const unsupported = comptime Temp.converted(Temp.celsius, "1.", "1.E60");
    try Temp.check(Temp.chained(unsupported, "1.", "-1.E60"), "35", Temp.kelvin, "30", false);
    const large_kelvin = comptime Temp.converted(Temp.kelvin, "1.", "-1.E18");
    try Temp.check(Temp.chained(large_kelvin, "1.0000000000000001", "1.E18"), "35", Temp.kelvin, "30", false);
    try Temp.check(Temp.chained(large_kelvin, "1.", "999999999999999999."), "35", Temp.converted(Temp.kelvin, "1.", "-1."), "33", true);

    // Cancellation error is measured in kelvin, independent of the local scale.
    const millikelvin = "#30=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,.MILLI.,.KELVIN.);\n";
    const milli_from_c = Temp.converted(Temp.celsius, "0.001", "273150.");
    try Temp.check(Temp.converted(Temp.kelvin, "1.", "-0.15"), "33", Temp.converted(Temp.celsius, "1.", "273."), "33", true);
    try Temp.check(millikelvin, "30", milli_from_c, "33", true);
    try Temp.check(millikelvin, "30", Temp.converted(Temp.celsius, "0.001", "273150.00000001"), "33", false);
    try Temp.check(Temp.kelvin, "30", Temp.converted(Temp.kelvin, "1.", "1.E-20"), "33", false);
    try Temp.check(milli_from_c, "33", Temp.converted(Temp.kelvin, "0.001", "1.E-20"), "33", false);

    // Overflow, underflow and a swallowed shift cannot prove equivalence.
    try Temp.check(Temp.converted(Temp.kelvin, "1.", "1.E20"), "33", Temp.converted(Temp.celsius, "1.", "1.E20"), "33", false);
    try Temp.check(Temp.converted(Temp.kelvin, "1.", "2.E18"), "33", Temp.converted(Temp.celsius, "1.", "2.E18"), "33", false);
    try Temp.check(Temp.converted(Temp.kelvin, "1.", "2.E18"), "33", Temp.converted(Temp.kelvin, "1.", "2000000000000000001."), "33", false);
    try Temp.check(Temp.converted(Temp.kelvin, "1.E200", "1.E200"), "33", Temp.converted(Temp.kelvin, "1.E200", "2.E200"), "33", false);
    try Temp.check(Temp.converted(Temp.kelvin, "1.E-200", "0."), "33", Temp.converted(Temp.kelvin, "1.E-200", "1.E-200"), "33", false);
    try Temp.check(Temp.celsius, "30", Temp.converted(Temp.celsius, "1.", "1.E-20"), "33", false);

    // 1 - (1 + 1e-10)(1 - 1e-10) is exactly 1e-20, even though the
    // binary64 product rounds to 1. A preceding large shift must not
    // erase this remainder or make the two equivalent definitions differ.
    const last = "#38=IFCCONVERSIONBASEDUNITWITHOFFSET(#31,.THERMODYNAMICTEMPERATUREUNIT.,'R',#37,0.9999999999);\n";
    const measure = "#37=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(1.0000000001),";
    const remainder = (comptime Temp.converted(Temp.kelvin, "1.", "-1.")) ++ measure ++ "#33);\n" ++ last;
    const small = (comptime Temp.converted(Temp.kelvin, "1.", "-1.E-20")) ++ measure ++ "#33);\n" ++
        "#38=IFCCONVERSIONBASEDUNIT(#31,.THERMODYNAMICTEMPERATUREUNIT.,'Small',#37);\n";
    const after_large = (comptime Temp.converted(Temp.kelvin, "1.", "-1.E13")) ++
        "#34=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(1.),#33);\n" ++
        "#35=IFCCONVERSIONBASEDUNITWITHOFFSET(#31,.THERMODYNAMICTEMPERATUREUNIT.,'One',#34,9999999999999.);\n" ++
        measure ++ "#35);\n" ++ last;
    const zero = Temp.converted(Temp.kelvin, "1.0000000001", "0.");
    try Temp.check(remainder, "38", small, "38", true);
    try Temp.check(after_large, "38", small, "38", true);
    try Temp.check(after_large, "38", zero, "33", false);
    try Temp.check(small, "38", zero, "33", false);
}

test "merge uses equivalent explicit unit copies without changing the target default" {
    const kg = "=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n";
    const weight =
        \\#40=IFCPROPERTYENUMERATION('Weight',(IFCMASSMEASURE(2.)),#30);
        \\
    ;
    const right = try withMergeRows(donor, weight ++ "#30" ++ kg ++
        "#41=IFCPROPERTYSINGLEVALUE('Other',$,IFCMASSMEASURE(3.),#30);\n");
    defer a.free(right);
    for ([_][]const u8{ "#30" ++ kg ++ "#80" ++ kg, "#80" ++ kg ++ "#30" ++ kg }) |units| {
        const rows = try std.mem.concat(a, u8, &.{ units, weight });
        defer a.free(rows);
        const file = try withMergeRows(target, rows);
        defer a.free(file);
        const left = try std.mem.replaceOwned(u8, a, file, "(#3)", "(#3,#80)");
        defer a.free(left);
        const bytes = try mergeChecked(left, right);
        defer a.free(bytes);
        try eq(@as(usize, 3), countTag(bytes, "=IFCSIUNIT("));
        try eq(@as(usize, 1), countTag(bytes, "=IFCPROPERTYENUMERATION("));
        try expect(std.mem.indexOf(u8, bytes, weight) != null);
        try expect(std.mem.indexOf(u8, bytes, "IFCUNITASSIGNMENT((#3,#80))") != null);
        try expect(std.mem.indexOf(u8, bytes, "IFCPROPERTYSINGLEVALUE('Other',$,IFCMASSMEASURE(3.),#80)") != null);
    }
}

test "merge unions non-contradicting unit lists and patches IfcUnitAssignment (#249)" {
    const base_t =
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#21));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#21=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCDOOR('1000000000000000000014',$,'Door',$,$,#7,$,$,2100.,900.,.DOOR.,.SINGLE_SWING_LEFT.,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('1000000000000000000015',$,$,$,(#14),#10);
        \\
    ;
    const extra_d =
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#21,#20,#22,#25));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#21=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#23=IFCDERIVEDUNITELEMENT(#22,1);
        \\#24=IFCDERIVEDUNITELEMENT(#20,-3);
        \\#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCDOOR('2000000000000000000014',$,'Door',$,$,#7,$,$,2100.,900.,.DOOR.,.SINGLE_SWING_LEFT.,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('2000000000000000000015',$,$,$,(#14),#10);
        \\
    ;
    const t_bytes = try makeIfc4(base_t);
    defer a.free(t_bytes);
    const d_bytes = try makeIfc4(extra_d);
    defer a.free(d_bytes);

    // Donor has extra MASSUNIT + MASSDENSITYUNIT (derived from donor's kg and mm).
    const merged_td = try mergeChecked(t_bytes, d_bytes);
    defer a.free(merged_td);
    try eq(@as(usize, 1), countTag(merged_td, "=IFCUNITASSIGNMENT("));
    try eq(@as(usize, 3), countTag(merged_td, "=IFCSIUNIT("));
    try eq(@as(usize, 1), countTag(merged_td, "=IFCDERIVEDUNIT("));
    try expect(std.mem.indexOf(u8, merged_td, ".MASSUNIT.,.KILO.,.GRAM.") != null);
    try expect(std.mem.indexOf(u8, merged_td, ".MASSDENSITYUNIT.") != null);

    // Reverse direction: target has extra MASSUNIT + MASSDENSITYUNIT, donor only has mm + m^2.
    const merged_dt = try mergeChecked(d_bytes, t_bytes);
    defer a.free(merged_dt);
    try eq(@as(usize, 1), countTag(merged_dt, "=IFCUNITASSIGNMENT("));
    try eq(@as(usize, 3), countTag(merged_dt, "=IFCSIUNIT("));
    try eq(@as(usize, 1), countTag(merged_dt, "=IFCDERIVEDUNIT("));
}

test "merge names conflicting UnitType and catches omitted-unit measures (#249)" {
    const t_mm_kg = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#22));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_mm_kg);

    // 1. Direct conflict on LENGTHUNIT (mm vs m) names LENGTHUNIT in role.
    const d_m = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_m);
    {
        var pair = try Pair.open(t_mm_kg, d_m);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try eq(@as(u64, 20), plan.conflict.?.entity);
        try eq(@as(?u64, 20), plan.conflict.?.holder);
        try std.testing.expectEqualStrings("LENGTHUNIT", plan.conflict.?.role);
    }

    // 2. Donor omits MASSUNIT while using unitless IFCMASSMEASURE -> incompatible_units (MASSUNIT).
    const d_unitless_mass = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(12.5),$);
        \\#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));
        \\#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);
        \\
    );
    defer a.free(d_unitless_mass);
    {
        var pair = try Pair.open(t_mm_kg, d_unitless_mass);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try eq(@as(u64, 30), plan.conflict.?.entity);
        try eq(@as(?u64, 22), plan.conflict.?.holder);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }

    // 3. Symmetric: target omits MASSUNIT with unitless IFCMASSMEASURE while donor assigns MASSUNIT.
    {
        var pair = try Pair.open(d_unitless_mass, t_mm_kg);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try eq(.target, plan.conflict_side);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }

    // 4. Donor omits MASSUNIT but names an explicit unit on IfcPropertySingleValue -> succeeds.
    const d_explicit_mass = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(12500.),#29);
        \\#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));
        \\#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);
        \\
    );
    defer a.free(d_explicit_mass);
    const merged_explicit = try mergeChecked(t_mm_kg, d_explicit_mass);
    defer a.free(merged_explicit);

    // 5. Donor omits MASSUNIT and uses unitless IfcQuantityWeight -> incompatible_units (MASSUNIT).
    const d_unitless_qty = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCQUANTITYWEIGHT('NetWeight',$,$,12.5,$);
        \\#31=IFCELEMENTQUANTITY('2000000000000000000031',$,'Qto_Wall',$,$,(#30));
        \\#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);
        \\
    );
    defer a.free(d_unitless_qty);
    {
        var pair = try Pair.open(t_mm_kg, d_unitless_qty);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try eq(@as(u64, 30), plan.conflict.?.entity);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }
}

test "merge compares equal target styles through assignments and material representations" {
    // Each material has its own copy of the same finish. The lowest IDs
    // arrive last, and all target statements must remain intact.
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    for ([_]usize{ 80, 70, 60 }) |id| {
        try rows.print(a, "#{d}=IFCCOLOURRGB($,0.4,0.5,0.6);\n", .{id});
        try rows.print(a, "#{d}=IFCSURFACESTYLESHADING(#{d},$);\n", .{ id + 1, id });
        try rows.print(a, "#{d}=IFCSURFACESTYLE('Finish',.BOTH.,(#{d}));\n", .{ id + 2, id + 1 });
        try rows.print(a, "#{d}=IFCPRESENTATIONSTYLEASSIGNMENT((#{d}));\n", .{ id + 3, id + 2 });
        try rows.print(a, "#{d}=IFCSTYLEDITEM($,(#{d}),$);\n", .{ id + 4, id + 3 });
        try rows.print(a, "#{d}=IFCSTYLEDREPRESENTATION(#5,'Style','Material',(#{d}));\n", .{ id + 5, id + 4 });
        try rows.print(a, "#{d}=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#{d}),#{d});\n", .{ id + 6, id + 5, id + 7 });
        try rows.print(a, "#{d}=IFCMATERIAL('Wood {d}',$,$);\n", .{ id + 7, id });
    }
    const left = try withMergeRows(target, rows.items);
    defer a.free(left);
    try rows.appendSlice(a, "#90=IFCSTYLEDITEM($,(#83),'extra');\n");
    const right = try withMergeRows(donor, rows.items);
    defer a.free(right);
    const bytes = try mergeChecked(left, right);
    defer a.free(bytes);
    for ([_][]const u8{ "=IFCCOLOURRGB(", "=IFCSURFACESTYLESHADING(", "=IFCSURFACESTYLE(", "=IFCPRESENTATIONSTYLEASSIGNMENT(", "=IFCMATERIAL(", "=IFCMATERIALDEFINITIONREPRESENTATION(" }) |tag| {
        try eq(@as(usize, 3), countTag(bytes, tag));
    }
    try expect(std.mem.indexOf(u8, bytes, "IFCSTYLEDITEM($,(#63),'extra')") != null);
}

test "merge compares equal material and set copies through profiles, usages, constituents and lists" {
    const shared =
        \\#50=IFCMATERIAL('Oak',$,'wood');
        \\#51=IFCMATERIAL('Steel',$,'metal');
        \\#52=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.1,0.2);
        \\#53=IFCMATERIALPROFILE('Core',$,#50,#52,$,$);
        \\#54=IFCMATERIALPROFILESET('Panel',$,(#53),$);
        \\#55=IFCMATERIALPROFILESETUSAGE(#54,2,$);
        \\#56=IFCMATERIALCONSTITUENT('Core',$,#50,$,$);
        \\#57=IFCMATERIALCONSTITUENT('Skin',$,#51,$,$);
        \\#58=IFCMATERIALLIST((#50,#51));
        \\#60=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.3,0.4);
        \\#61=IFCMATERIALPROFILE('Start',$,#51,#60,$,$);
        \\#62=IFCMATERIALPROFILESET('Start',$,(#61),$);
        \\#63=IFCMATERIALPROFILESETUSAGETAPERING(#62,1,$,#54,2);
        \\
    ;
    const copies =
        \\#40=IFCMATERIAL('Oak',$,'wood');
        \\#42=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.1,0.2);
        \\#43=IFCMATERIALPROFILE('Core',$,#40,#42,$,$);
        \\#44=IFCMATERIALPROFILESET('Panel',$,(#43),$);
        \\#45=IFCMATERIALPROFILESETUSAGE(#44,1,$);
        \\#46=IFCMATERIALPROFILESETUSAGETAPERING(#62,1,$,#44,1);
        \\#59=IFCMATERIALCONSTITUENTSET('Panel',$,(#56,#57));
        \\
    ;
    // Constituents form a SET. The reversed LIST and changed cardinal
    // point are distinct, even though their child records all match.
    const right = try withMergeRows(donor, shared ++
        \\#59=IFCMATERIALCONSTITUENTSET('Panel',$,(#57,#56));
        \\#70=IFCMATERIALLIST((#51,#50));
        \\#71=IFCMATERIALPROFILESETUSAGE(#54,3,$);
    );
    defer a.free(right);
    for ([_][]const u8{ copies ++ shared, shared ++ copies }) |rows| {
        const left = try withMergeRows(target, rows);
        defer a.free(left);
        const bytes = try mergeChecked(left, right);
        defer a.free(bytes);
        try eq(@as(usize, 3), countTag(bytes, "=IFCMATERIAL("));
        try eq(@as(usize, 3), countTag(bytes, "=IFCMATERIALPROFILESET("));
        try eq(@as(usize, 3), countTag(bytes, "=IFCMATERIALPROFILESETUSAGE("));
        try eq(@as(usize, 2), countTag(bytes, "=IFCMATERIALPROFILESETUSAGETAPERING("));
        try eq(@as(usize, 1), countTag(bytes, "=IFCMATERIALCONSTITUENTSET("));
        try eq(@as(usize, 2), countTag(bytes, "=IFCMATERIALLIST("));
        try expect(std.mem.indexOf(u8, bytes, "#55=IFCMATERIALPROFILESETUSAGE(#54,2,$)") != null);
        try expect(std.mem.indexOf(u8, bytes, "IFCMATERIALLIST((#51,#40))") != null);
    }
}

test "merge deduplicates equal surface styles, colours, materials, and material sets (#248)" {
    const fileWith = struct {
        fn build(prefix: []const u8, colour_r: []const u8, mat_density: []const u8, layer_thick: []const u8) ![]u8 {
            return std.fmt.allocPrint(
                a,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#20));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
                \\#13=IFCRELAGGREGATES('{s}000000000000000000013',$,$,$,#1,(#10));
                \\#14=IFCWALL('{s}000000000000000000014',$,'Wall',$,$,#7,$,$,.NOTDEFINED.);
                \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000015',$,$,$,(#14),#10);
                \\#40=IFCCOLOURRGB($,{s},0.7,0.6);
                \\#41=IFCSURFACESTYLERENDERING(#40,0.,$,$,$,$,$,$,.NOTDEFINED.);
                \\#42=IFCSURFACESTYLE('Oak',.BOTH.,(#41));
                \\#43=IFCSTYLEDITEM($,(#42),$);
                \\#44=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#43));
                \\#50=IFCMATERIAL('Oak',$,'wood');
                \\#51=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#44),#50);
                \\#52=IFCPROPERTYSINGLEVALUE('MassDensity',$,IFCRATIOMEASURE({s}),$);
                \\#53=IFCMATERIALPROPERTIES('Pset_MaterialCommon',$,(#52),#50);
                \\#54=IFCMATERIALLAYER(#50,{s},$,'Finish',$,$,$);
                \\#55=IFCMATERIALLAYERSET((#54),'WallSet',$);
                \\#56=IFCMATERIALLAYERSETUSAGE(#55,.AXIS2.,.POSITIVE.,0.,$);
                \\#57=IFCRELASSOCIATESMATERIAL('{s}000000000000000000057',$,$,$,(#14),#56);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            ,
                .{ prefix, prefix, prefix, colour_r, mat_density, layer_thick, prefix },
            );
        }
    }.build;

    const t_same = try fileWith("1", "0.8", "700.", "0.2");
    defer a.free(t_same);
    const d_same = try fileWith("2", "0.80", "700.0", "0.20");
    defer a.free(d_same);

    // 1. Exact value-equal styles, colours, materials, properties, MDR, and layer set/usage deduplicate to 1.
    const merged_same = try mergeChecked(t_same, d_same);
    defer a.free(merged_same);
    try eq(@as(usize, 1), countTag(merged_same, "=IFCCOLOURRGB("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCSURFACESTYLERENDERING("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIAL("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIALPROPERTIES("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIALDEFINITIONREPRESENTATION("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIALLAYER("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIALLAYERSET("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIALLAYERSETUSAGE("));
    try eq(@as(usize, 2), countTag(merged_same, "=IFCRELASSOCIATESMATERIAL("));

    // 2. Different material property (700. vs 700.1) keeps BOTH materials, properties, MDR, and layer sets separate,
    //    while the identical surface style and colour are STILL deduplicated!
    const d_diff_prop = try fileWith("2", "0.8", "700.1", "0.2");
    defer a.free(d_diff_prop);
    const merged_diff_prop = try mergeChecked(t_same, d_diff_prop);
    defer a.free(merged_diff_prop);
    try eq(@as(usize, 1), countTag(merged_diff_prop, "=IFCCOLOURRGB("));
    try eq(@as(usize, 1), countTag(merged_diff_prop, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIALPROPERTIES("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIALDEFINITIONREPRESENTATION("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIALLAYER("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIALLAYERSET("));
    try eq(@as(usize, 2), countTag(merged_diff_prop, "=IFCMATERIALLAYERSETUSAGE("));

    // 3. Different colour (0.8 vs 0.81) keeps BOTH colours, styles, MDR, materials, and layer sets separate.
    const d_diff_colour = try fileWith("2", "0.81", "700.", "0.2");
    defer a.free(d_diff_colour);
    const merged_diff_colour = try mergeChecked(t_same, d_diff_colour);
    defer a.free(merged_diff_colour);
    try eq(@as(usize, 2), countTag(merged_diff_colour, "=IFCCOLOURRGB("));
    try eq(@as(usize, 2), countTag(merged_diff_colour, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 2), countTag(merged_diff_colour, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_diff_colour, "=IFCMATERIALLAYERSET("));

    // 4. Different layer thickness (0.2 vs 0.25) deduplicates material + style, keeps BOTH layer sets & layers separate.
    const d_diff_thick = try fileWith("2", "0.8", "700.", "0.25");
    defer a.free(d_diff_thick);
    const merged_diff_thick = try mergeChecked(t_same, d_diff_thick);
    defer a.free(merged_diff_thick);
    try eq(@as(usize, 1), countTag(merged_diff_thick, "=IFCCOLOURRGB("));
    try eq(@as(usize, 1), countTag(merged_diff_thick, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 1), countTag(merged_diff_thick, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_diff_thick, "=IFCMATERIALLAYER("));
    try eq(@as(usize, 2), countTag(merged_diff_thick, "=IFCMATERIALLAYERSET("));
}

test "merge deduplicates IFC2X3 IfcPresentationStyleAssignment and IfcMaterialProperties (#248)" {
    const build2x3 = struct {
        fn run(prefix: []const u8, density: []const u8) ![]u8 {
            const body = try std.fmt.allocPrint(
                a,
                \\#1=IFCPERSON($,'U',$,$,$,$,$,$);
                \\#2=IFCORGANIZATION($,'O',$,$,$);
                \\#3=IFCPERSONANDORGANIZATION(#1,#2,$);
                \\#4=IFCAPPLICATION(#2,'1','T','T');
                \\#5=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,1700000000);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#8=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#9=IFCUNITASSIGNMENT((#8));
                \\#10=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#7,$);
                \\#11=IFCPROJECT('0000000000000000000011',#5,'P',$,$,$,$,(#10),#9);
                \\#12=IFCLOCALPLACEMENT($,#7);
                \\#13=IFCBUILDING('0000000000000000000013',#5,'B',$,$,#12,$,$,.ELEMENT.,$,$,$);
                \\#14=IFCRELAGGREGATES('{s}000000000000000000014',#5,$,$,#11,(#13));
                \\#15=IFCWALL('{s}000000000000000000015',#5,'W',$,$,#12,$,$);
                \\#16=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000016',#5,$,$,(#15),#13);
                \\#20=IFCCOLOURRGB($,0.5,0.5,0.5);
                \\#21=IFCSURFACESTYLERENDERING(#20,0.,$,$,$,$,$,$,.NOTDEFINED.);
                \\#22=IFCSURFACESTYLE('Concrete',.BOTH.,(#21));
                \\#23=IFCPRESENTATIONSTYLEASSIGNMENT((#22));
                \\#24=IFCSTYLEDITEM($,(#23),$);
                \\#25=IFCSTYLEDREPRESENTATION(#10,'Style','Material',(#24));
                \\#30=IFCMATERIAL('Concrete');
                \\#31=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#25),#30);
                \\#32=IFCGENERALMATERIALPROPERTIES(#30,$,$,{s});
                \\#33=IFCRELASSOCIATESMATERIAL('{s}000000000000000000033',#5,$,$,(#15),#30);
                \\
            ,
                .{ prefix, prefix, prefix, density, prefix },
            );
            defer a.free(body);
            return makeIfc2x3(body);
        }
    }.run;

    const t_2x3 = try build2x3("1", "2400.");
    defer a.free(t_2x3);
    const d_2x3_same = try build2x3("2", "2400.0");
    defer a.free(d_2x3_same);
    const merged_same = try mergeChecked(t_2x3, d_2x3_same);
    defer a.free(merged_same);
    try eq(@as(usize, 1), countTag(merged_same, "=IFCPRESENTATIONSTYLEASSIGNMENT("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCCOLOURRGB("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCMATERIAL("));
    try eq(@as(usize, 1), countTag(merged_same, "=IFCGENERALMATERIALPROPERTIES("));

    const d_2x3_diff = try build2x3("2", "2500.");
    defer a.free(d_2x3_diff);
    const merged_diff = try mergeChecked(t_2x3, d_2x3_diff);
    defer a.free(merged_diff);
    try eq(@as(usize, 1), countTag(merged_diff, "=IFCPRESENTATIONSTYLEASSIGNMENT("));
    try eq(@as(usize, 1), countTag(merged_diff, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 2), countTag(merged_diff, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_diff, "=IFCGENERALMATERIALPROPERTIES("));
}

test "merge handles monetary/temperature conflicts, degree rounding, constituent sets, and shared colours (#249, #248)" {
    // 1. Monetary unit conflict names MONETARYUNIT; temperature conflict names THERMODYNAMICTEMPERATUREUNIT.
    const t_eur_k = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#21,#22,#26));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#21=IFCMONETARYUNIT('EUR');
        \\#22=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.KELVIN.);
        \\#23=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);
        \\#24=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);
        \\#25=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.0174532925199433),#24);
        \\#26=IFCCONVERSIONBASEDUNIT(#23,.PLANEANGLEUNIT.,'DEGREE',#25);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_eur_k);

    const d_usd = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#21));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#21=IFCMONETARYUNIT('USD');
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_usd);
    {
        var pair = try Pair.open(t_eur_k, d_usd);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("MONETARYUNIT", plan.conflict.?.role);
    }

    const d_celsius = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#22));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.DEGREE_CELSIUS.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_celsius);
    {
        var pair = try Pair.open(t_eur_k, d_celsius);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("THERMODYNAMICTEMPERATUREUNIT", plan.conflict.?.role);
    }

    // 2. Semantically equivalent DEGREE factor (1e-16 rounding difference) merges cleanly.
    const d_deg_rounding = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#26));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#23=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);
        \\#24=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);
        \\#25=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#24);
        \\#26=IFCCONVERSIONBASEDUNIT(#23,.PLANEANGLEUNIT.,'DEGREE',#25);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_deg_rounding);
    const merged_deg = try mergeChecked(t_eur_k, d_deg_rounding);
    defer a.free(merged_deg);
    try eq(@as(usize, 1), countTag(merged_deg, "=IFCCONVERSIONBASEDUNIT("));

    // 3. Constituent set (SET order-independent) & two distinct styles sharing one colour RGB.
    const t_const = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWINDOW('1000000000000000000014',$,'W1',$,$,#7,$,$,1.2,1.0,.WINDOW.,.SINGLE_PANEL.,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('1000000000000000000015',$,$,$,(#14),#10);
        \\#40=IFCCOLOURRGB($,0.8,0.7,0.6);
        \\#41=IFCSURFACESTYLESHADING(#40,0.);
        \\#42=IFCSURFACESTYLE('OakStyle',.BOTH.,(#41));
        \\#50=IFCMATERIAL('Frame',$,'wood');
        \\#51=IFCMATERIAL('Glass',$,'glass');
        \\#52=IFCMATERIALCONSTITUENT('Frame',$,#50,0.3,$);
        \\#53=IFCMATERIALCONSTITUENT('Glazing',$,#51,0.7,$);
        \\#54=IFCMATERIALCONSTITUENTSET('WindowSet',$,(#52,#53));
        \\#55=IFCRELASSOCIATESMATERIAL('1000000000000000000055',$,$,$,(#14),#54);
        \\
    );
    defer a.free(t_const);
    const d_const = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWINDOW('2000000000000000000014',$,'W2',$,$,#7,$,$,1.2,1.0,.WINDOW.,.SINGLE_PANEL.,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('2000000000000000000015',$,$,$,(#14),#10);
        \\#40=IFCCOLOURRGB($,0.8,0.7,0.6);
        \\#41=IFCSURFACESTYLESHADING(#40,0.);
        \\#42=IFCSURFACESTYLE('WalnutStyle',.BOTH.,(#41));
        \\#50=IFCMATERIAL('Frame',$,'wood');
        \\#51=IFCMATERIAL('Glass',$,'glass');
        \\#52=IFCMATERIALCONSTITUENT('Frame',$,#50,0.3,$);
        \\#53=IFCMATERIALCONSTITUENT('Glazing',$,#51,0.7,$);
        \\#54=IFCMATERIALCONSTITUENTSET('WindowSet',$,(#53,#52));
        \\#55=IFCRELASSOCIATESMATERIAL('2000000000000000000055',$,$,$,(#14),#54);
        \\
    );
    defer a.free(d_const);
    const merged_const = try mergeChecked(t_const, d_const);
    defer a.free(merged_const);
    try eq(@as(usize, 1), countTag(merged_const, "=IFCCOLOURRGB("));
    try eq(@as(usize, 1), countTag(merged_const, "=IFCSURFACESTYLESHADING("));
    try eq(@as(usize, 2), countTag(merged_const, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 2), countTag(merged_const, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_const, "=IFCMATERIALCONSTITUENT("));
    try eq(@as(usize, 1), countTag(merged_const, "=IFCMATERIALCONSTITUENTSET("));
}

test "merge rejects dimensionally incompatible derived units, checks table/timeseries/comment units (#249)" {
    // 1. Derived units with identical numeric scale (1.0) but different SI dimensions
    //    (kg/m^3 vs kg/m^2 and kg/m^3 vs s/m^3) must refuse as incompatible_units.
    const t_density = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#25));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#23=IFCDERIVEDUNITELEMENT(#22,1);
        \\#24=IFCDERIVEDUNITELEMENT(#20,-3);
        \\#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_density);
    const d_density_bad_exp = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#25));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#23=IFCDERIVEDUNITELEMENT(#22,1);
        \\#24=IFCDERIVEDUNITELEMENT(#20,-2);
        \\#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_density_bad_exp);
    {
        var pair = try Pair.open(t_density, d_density_bad_exp);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("MASSDENSITYUNIT", plan.conflict.?.role);
    }

    const t_user_derived = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#25));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#23=IFCDERIVEDUNITELEMENT(#22,1);
        \\#24=IFCDERIVEDUNITELEMENT(#20,-3);
        \\#25=IFCDERIVEDUNIT((#23,#24),.USERDEFINED.,'strength');
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_user_derived);
    const d_user_time = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#25));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.TIMEUNIT.,$,.SECOND.);
        \\#23=IFCDERIVEDUNITELEMENT(#22,1);
        \\#24=IFCDERIVEDUNITELEMENT(#20,-3);
        \\#25=IFCDERIVEDUNIT((#23,#24),.USERDEFINED.,'strength');
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(d_user_time);
    {
        var pair = try Pair.open(t_user_derived, d_user_time);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("USERDEFINED", plan.conflict.?.role);
    }

    // 2. IfcPropertyTableValue uses DefiningUnit (5) and DefinedUnit (6), not CurveInterpolation (7).
    const t_m_kg = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#22));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_m_kg);

    const d_table_curved = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCPROPERTYTABLEVALUE('T',$,(IFCLENGTHMEASURE(5.)),(IFCMASSMEASURE(1.)),$,$,$,.LINEAR.);
        \\#31=IFCPROPERTYSET('2000000000000000000031',$,'P',$,(#30));
        \\#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);
        \\
    );
    defer a.free(d_table_curved);
    {
        var pair = try Pair.open(t_m_kg, d_table_curved);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }

    const d_table_defined = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCPROPERTYTABLEVALUE('T',$,(IFCLENGTHMEASURE(5.)),(IFCMASSMEASURE(1.)),$,$,#29,.LINEAR.);
        \\#31=IFCPROPERTYSET('2000000000000000000031',$,'P',$,(#30));
        \\#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);
        \\
    );
    defer a.free(d_table_defined);
    const merged_table_defined = try mergeChecked(t_m_kg, d_table_defined);
    defer a.free(merged_table_defined);

    // 3. STEP comments adjacent to $ must not bypass omission detection.
    const d_qty_comment = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCQUANTITYWEIGHT('NetWeight',$,$/*unspecified*/,1.,$);
        \\
    );
    defer a.free(d_qty_comment);
    {
        var pair = try Pair.open(t_m_kg, d_qty_comment);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }

    // 4. Explicit IfcRegularTimeSeries.Unit covers child IfcTimeSeriesValue; omitted Unit flags conflict.
    const d_ts_explicit = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));
        \\#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,#29,86400.,(#30));
        \\
    );
    defer a.free(d_ts_explicit);
    const merged_ts = try mergeChecked(t_m_kg, d_ts_explicit);
    defer a.free(merged_ts);

    const d_ts_omitted = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));
        \\#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,$,86400.,(#30));
        \\
    );
    defer a.free(d_ts_omitted);
    {
        var pair = try Pair.open(t_m_kg, d_ts_omitted);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("MASSUNIT", plan.conflict.?.role);
    }
}

test "merge preserves UV texture linkage, SET uniqueness, tapering end sets, and property external refs (#248)" {
    // 1. Textured style + IfcIndexedTriangleTextureMap stay linked to the same texture ID.
    const uvFile = struct {
        fn build(prefix: []const u8) ![]u8 {
            return std.fmt.allocPrint(
                a,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#20));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
                \\#13=IFCRELAGGREGATES('{s}000000000000000000013',$,$,$,#1,(#10));
                \\#14=IFCWALL('{s}000000000000000000014',$,'Wall',$,$,#7,#65,$,$);
                \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000015',$,$,$,(#14),#10);
                \\#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
                \\#51=IFCSURFACESTYLEWITHTEXTURES((#50));
                \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
                \\#53=IFCSTYLEDITEM(#61,(#52),$);
                \\#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
                \\#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);
                \\#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));
                \\#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));
                \\#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));
                \\#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            ,
                .{ prefix, prefix, prefix },
            );
        }
    }.build;
    const uv_t = try uvFile("1");
    defer a.free(uv_t);
    const uv_d = try uvFile("2");
    defer a.free(uv_d);
    const merged_uv = try mergeChecked(uv_t, uv_d);
    defer a.free(merged_uv);
    try eq(@as(usize, 1), countTag(merged_uv, "=IFCIMAGETEXTURE("));
    try eq(@as(usize, 1), countTag(merged_uv, "=IFCSURFACESTYLEWITHTEXTURES("));
    try eq(@as(usize, 1), countTag(merged_uv, "=IFCSURFACESTYLE("));
    try eq(@as(usize, 2), countTag(merged_uv, "=IFCINDEXEDTRIANGLETEXTUREMAP((#50),"));

    // 2. Collapsing duplicate styles inside an EXPRESS SET deduplicates the SET members.
    const dup_t = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\#50=IFCCOLOURRGB($,0.8,0.7,0.6);
        \\#51=IFCSURFACESTYLERENDERING(#50,0.2,$,$,$,$,$,$,.MATT.);
        \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#60=IFCSTYLEDITEM($,(#52),$);
        \\#61=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#60));
        \\
    );
    defer a.free(dup_t);
    const dup_d = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#50=IFCCOLOURRGB($,0.8,0.7,0.6);
        \\#51=IFCSURFACESTYLERENDERING(#50,0.2,$,$,$,$,$,$,.MATT.);
        \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#59=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#60=IFCSTYLEDITEM($,(#52,#59),$);
        \\#61=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#60));
        \\
    );
    defer a.free(dup_d);
    const merged_dup = try mergeChecked(dup_t, dup_d);
    defer a.free(merged_dup);
    try expect(std.mem.indexOf(u8, merged_dup, "(#52,#52)") == null);
    try eq(@as(usize, 2), countTag(merged_dup, "=IFCSTYLEDITEM($,(#52),$);"));

    // 3. IfcMaterialProfileSetUsageTapering with distinct ForProfileEndSet properties stays separate.
    const taperFile = struct {
        fn build(prefix: []const u8, val: []const u8) ![]u8 {
            return std.fmt.allocPrint(
                a,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#20));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
                \\#13=IFCRELAGGREGATES('{s}000000000000000000013',$,$,$,#1,(#10));
                \\#14=IFCWALL('{s}000000000000000000014',$,'Wall',$,$,#7,$,$,$);
                \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000015',$,$,$,(#14),#10);
                \\#40=IFCMATERIAL('Oak',$,'wood');
                \\#74=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
                \\#75=IFCMATERIALPROFILE($,$,#40,#74,$,$);
                \\#76=IFCMATERIALPROFILESET('Set',$,(#75),$);
                \\#77=IFCMATERIALPROFILE('End',$,#40,#74,$,$);
                \\#78=IFCMATERIALPROFILESET('End',$,(#77),$);
                \\#79=IFCMATERIALPROFILESETUSAGETAPERING(#76,$,$,#78,$);
                \\#80=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL({s}),$);
                \\#81=IFCMATERIALPROPERTIES('P',$,(#80),#78);
                \\#39=IFCRELASSOCIATESMATERIAL('{s}000000000000000000039',$,$,$,(#14),#79);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            ,
                .{ prefix, prefix, prefix, val, prefix },
            );
        }
    }.build;
    const taper_t = try taperFile("1", "0.1");
    defer a.free(taper_t);
    const taper_d = try taperFile("2", "0.5");
    defer a.free(taper_d);
    const merged_taper = try mergeChecked(taper_t, taper_d);
    defer a.free(merged_taper);
    try eq(@as(usize, 2), countTag(merged_taper, "=IFCMATERIALPROFILESETUSAGETAPERING("));
    try expect(std.mem.indexOf(u8, merged_taper, "IFCREAL(0.1)") != null);
    try expect(std.mem.indexOf(u8, merged_taper, "IFCREAL(0.5)") != null);

    // 4. IfcExternalReferenceRelationship targeting a property inside IfcMaterialProperties blocks dedup.
    const ext_t = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWALL('1000000000000000000014',$,'Wall',$,$,#7,$,$,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('1000000000000000000015',$,$,$,(#14),#10);
        \\#40=IFCMATERIAL('Oak',$,'wood');
        \\#41=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL(0.9),$);
        \\#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);
        \\#39=IFCRELASSOCIATESMATERIAL('1000000000000000000039',$,$,$,(#14),#40);
        \\
    );
    defer a.free(ext_t);
    const ext_d = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWALL('2000000000000000000014',$,'Wall',$,$,#7,$,$,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('2000000000000000000015',$,$,$,(#14),#10);
        \\#40=IFCMATERIAL('Oak',$,'wood');
        \\#41=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL(0.9),$);
        \\#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);
        \\#39=IFCRELASSOCIATESMATERIAL('2000000000000000000039',$,$,$,(#14),#40);
        \\#43=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC','Class',$,$,$);
        \\#44=IFCEXTERNALREFERENCERELATIONSHIP($,$,#43,(#41));
        \\
    );
    defer a.free(ext_d);
    const merged_ext = try mergeChecked(ext_t, ext_d);
    defer a.free(merged_ext);
    try eq(@as(usize, 2), countTag(merged_ext, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_ext, "=IFCMATERIALPROPERTIES("));
    try eq(@as(usize, 2), countTag(merged_ext, "=IFCPROPERTYSINGLEVALUE("));
}

test "merge round-2 regressions: multi-UV textures, deep complex props, derived profile parent, timeseries TimeStep" {
    // 1. Two equal donor textures on the same face (distinct UV maps, and mapped + unmapped) keep distinct texture IDs.
    const uv_target = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWALL('1000000000000000000014',$,'Wall',$,$,#7,#65,$,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('1000000000000000000015',$,$,$,(#14),#10);
        \\#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
        \\#51=IFCSURFACESTYLEWITHTEXTURES((#50));
        \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#53=IFCSTYLEDITEM(#61,(#52),$);
        \\#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
        \\#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);
        \\#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));
        \\#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));
        \\#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));
        \\#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));
        \\
    );
    defer a.free(uv_target);
    const uv_two_mapped = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWALL('2000000000000000000014',$,'Wall',$,$,#7,#65,$,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('2000000000000000000015',$,$,$,(#14),#10);
        \\#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
        \\#70=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
        \\#51=IFCSURFACESTYLEWITHTEXTURES((#50,#70));
        \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#53=IFCSTYLEDITEM(#61,(#52),$);
        \\#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
        \\#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);
        \\#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));
        \\#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));
        \\#71=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.8)));
        \\#72=IFCINDEXEDTRIANGLETEXTUREMAP((#70),#61,#71,((1,2,3)));
        \\#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));
        \\#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));
        \\
    );
    defer a.free(uv_two_mapped);
    const merged_two_mapped = try mergeChecked(uv_target, uv_two_mapped);
    defer a.free(merged_two_mapped);
    try eq(@as(usize, 2), countTag(merged_two_mapped, "=IFCIMAGETEXTURE("));
    try expect(std.mem.indexOf(u8, merged_two_mapped, "IFCSURFACESTYLEWITHTEXTURES((#50,#50))") == null);

    const uv_one_mapped = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#14=IFCWALL('2000000000000000000014',$,'Wall',$,$,#7,#65,$,$);
        \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('2000000000000000000015',$,$,$,(#14),#10);
        \\#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
        \\#70=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');
        \\#51=IFCSURFACESTYLEWITHTEXTURES((#50,#70));
        \\#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));
        \\#53=IFCSTYLEDITEM(#61,(#52),$);
        \\#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
        \\#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);
        \\#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));
        \\#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));
        \\#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));
        \\#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));
        \\
    );
    defer a.free(uv_one_mapped);
    const merged_one_mapped = try mergeChecked(uv_target, uv_one_mapped);
    defer a.free(merged_one_mapped);
    try eq(@as(usize, 2), countTag(merged_one_mapped, "=IFCIMAGETEXTURE("));
    try expect(std.mem.indexOf(u8, merged_one_mapped, "IFCSURFACESTYLEWITHTEXTURES((#50,#50))") == null);

    // 2. Deeply nested (>32) IfcComplexProperty fails closed so external reference is not detached.
    const deepBuild = struct {
        fn build(prefix: []const u8, with_ext: bool) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            try out.appendSlice(a,
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#20));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
                \\
            );
            try out.print(a, "#13=IFCRELAGGREGATES('{s}000000000000000000013',$,$,$,#1,(#10));\n", .{prefix});
            try out.print(a, "#14=IFCWALL('{s}000000000000000000014',$,'W',$,$,#7,$,$,$);\n", .{prefix});
            try out.print(a, "#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000015',$,$,$,(#14),#10);\n", .{prefix});
            try out.appendSlice(a, "#40=IFCMATERIAL('Oak',$,'wood');\n#100=IFCPROPERTYSINGLEVALUE('Leaf',$,IFCREAL(0.9),$);\n");
            for (0..33) |i| {
                try out.print(a, "#{d}=IFCCOMPLEXPROPERTY('C{d}',$,'U',(#{d}));\n", .{ 101 + i, i, 100 + i });
            }
            try out.appendSlice(a, "#200=IFCMATERIALPROPERTIES('P',$,(#133),#40);\n");
            try out.print(a, "#201=IFCRELASSOCIATESMATERIAL('{s}000000000000000000201',$,$,$,(#14),#40);\n", .{prefix});
            if (with_ext) {
                try out.appendSlice(a, "#202=IFCCLASSIFICATIONREFERENCE('https://example.org/','A','C',$,$,$);\n#203=IFCEXTERNALREFERENCERELATIONSHIP($,$,#202,(#100));\n");
            }
            const body = try out.toOwnedSlice(a);
            defer a.free(body);
            return makeIfc4(body);
        }
    }.build;
    const deep_t = try deepBuild("1", false);
    defer a.free(deep_t);
    const deep_d = try deepBuild("2", true);
    defer a.free(deep_d);
    const merged_deep = try mergeChecked(deep_t, deep_d);
    defer a.free(merged_deep);
    try eq(@as(usize, 2), countTag(merged_deep, "=IFCMATERIAL("));
    try eq(@as(usize, 2), countTag(merged_deep, "=IFCMATERIALPROPERTIES("));

    // 3. IfcDerivedProfileDef whose ParentProfile has IfcProfileProperties blocks profile-set dedup.
    const profileParent = struct {
        fn build(prefix: []const u8, with_props: bool) ![]u8 {
            const extra = if (with_props)
                "#94=IFCPROPERTYSINGLEVALUE('Test2',$,IFCREAL(0.5),$);\n#95=IFCPROFILEPROPERTIES('EndProperties',$,(#94),#74);\n"
            else
                "";
            const body = try std.fmt.allocPrint(
                a,
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#20));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
                \\#13=IFCRELAGGREGATES('{s}000000000000000000013',$,$,$,#1,(#10));
                \\#14=IFCWALL('{s}000000000000000000014',$,'W',$,$,#7,$,$,$);
                \\#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}000000000000000000015',$,$,$,(#14),#10);
                \\#40=IFCMATERIAL('Oak',$,'wood');
                \\#74=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
                \\#75=IFCMATERIALPROFILE($,$,#40,#74,$,$);
                \\#76=IFCMATERIALPROFILESET('Set',$,(#75),$);
                \\#91=IFCCARTESIANPOINT((0.,0.));
                \\#92=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#91,2.);
                \\#93=IFCDERIVEDPROFILEDEF(.AREA.,$,#74,#92,$);
                \\#77=IFCMATERIALPROFILE('End',$,#40,#93,$,$);
                \\#78=IFCMATERIALPROFILESET('End',$,(#77),$);
                \\#79=IFCMATERIALPROFILESETUSAGETAPERING(#76,$,$,#78,$);
                \\#39=IFCRELASSOCIATESMATERIAL('{s}000000000000000000039',$,$,$,(#14),#79);
                \\{s}
            ,
                .{ prefix, prefix, prefix, prefix, extra },
            );
            defer a.free(body);
            return makeIfc4(body);
        }
    }.build;
    const pp_t = try profileParent("1", false);
    defer a.free(pp_t);
    const pp_d = try profileParent("2", true);
    defer a.free(pp_d);
    const merged_pp = try mergeChecked(pp_t, pp_d);
    defer a.free(merged_pp);
    try eq(@as(usize, 2), countTag(merged_pp, "=IFCMATERIALPROFILESETUSAGETAPERING("));
    try eq(@as(usize, 1), countTag(merged_pp, "=IFCPROFILEPROPERTIES("));

    // 4. Explicit IfcRegularTimeSeries.Unit does not suppress TimeStep (TIMEUNIT) check.
    const t_ms = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20,#21));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#21=IFCSIUNIT(*,.TIMEUNIT.,.MILLI.,.SECOND.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));
        \\
    );
    defer a.free(t_ms);
    const d_ts_timestep = try makeIfc4(
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#20));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#22=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#7,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));
        \\#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));
        \\#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,#22,86400.,(#30));
        \\
    );
    defer a.free(d_ts_timestep);
    {
        var pair = try Pair.open(t_ms, d_ts_timestep);
        defer pair.deinit();
        var plan = try merge.planMerge(a, &pair.left, .{ .pinned = &pair.right }, .{}, .{});
        defer plan.deinit();
        try expect(plan.conflict != null);
        try eq(.incompatible_units, plan.conflict.?.kind);
        try std.testing.expectEqualStrings("TIMEUNIT", plan.conflict.?.role);
    }
}
