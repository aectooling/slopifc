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
