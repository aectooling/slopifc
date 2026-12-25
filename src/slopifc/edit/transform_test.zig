const std = @import("std");
const t = std.testing;
const tr = @import("transform.zig");
const pin = @import("pin.zig");
const live = @import("live_validation.zig");
const validator = @import("../validator.zig");
const Model = @import("pin_test.zig").Model;
const a = t.allocator;

const fixture = @embedFile("fixtures/transform-ifc4.ifc.txt");

fn emit(plan: *const tr.Plan, input: *const pin.Borrow, allocator: std.mem.Allocator) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var pull = try tr.Pull.init(plan, input, .{});
    var chunk: [31]u8 = undefined;
    while (try pull.next(&chunk)) |bytes| {
        try output.appendSlice(allocator, bytes);
        try pull.accept();
    }
    const result = try pull.result();
    try t.expectEqual(output.items.len, result.emitted_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.blake2.Blake2s256.hash(output.items, &digest, .{});
    try t.expectEqual(digest, result.digest);
    return output.toOwnedSlice(allocator);
}

fn expectIDs(bytes: []const u8, present: []const u64, absent: []const u64) !void {
    const reopened = try Model.open(a, bytes, 42);
    defer reopened.deinit();
    const snapshot = try pin.acquire(reopened.host(), null);
    defer snapshot.releaseLocked();
    var view = try pin.Borrow.begin(snapshot);
    defer view.end();
    for (present) |id| try t.expect(view.byId(id) != null);
    for (absent) |id| try t.expect(view.byId(id) == null);
}

fn expectValidExtract(bytes: []const u8, present: []const u64, absent: []const u64) !void {
    const reopened = try Model.open(a, bytes, 42);
    defer reopened.deinit();
    const snapshot = try pin.acquire(reopened.host(), null);
    defer snapshot.releaseLocked();
    var view = try pin.Borrow.begin(snapshot);
    defer view.end();
    for (present) |id| try t.expect(view.byId(id) != null);
    for (absent) |id| try t.expect(view.byId(id) == null);
    var report = try live.validate(a, &view, try live.bind(&view), .{});
    defer report.deinit();
    if (report.report.verdict == validator.Verdict.invalid or report.report.counts.error_findings != 0) {
        for (report.report.diagnostics) |d| std.debug.print("diag: {s} #{?d} {s}\n", .{ @tagName(d.code), d.instance_id, d.message });
    }
    try t.expect(report.report.verdict != validator.Verdict.invalid);
    try t.expectEqual(@as(u64, 0), report.report.counts.error_findings);
}

test "extract trims shared maps, properties, type and material, and checks feature inverses" {
    const owner = try Model.open(a, fixture, 1);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{15} } }, .{});
    defer plan.deinit();
    try t.expectEqual(null, plan.conflict);
    try t.expectEqual(@as(u32, 1), plan.summary.omitted_relationships);
    try t.expectEqual(@as(usize, 1), plan.omissions.items.len);
    try t.expectEqual(@as(u64, 26), plan.omissions.items[0].entity);
    try t.expectEqual(@as(u64, 21), plan.omissions.items[0].kept_entity);
    try t.expectEqualStrings("IFCRELFILLSELEMENT", plan.omissions.items[0].type_name);
    try t.expectEqual(.excluded_endpoint, plan.omissions.items[0].reason);
    const bytes = try emit(&plan, &input, a);
    defer a.free(bytes);
    try expectIDs(bytes, &.{ 6, 7, 8, 13, 14, 15, 19, 21, 25, 29, 31, 38, 39, 40, 41, 42, 44, 45, 46, 47, 58, 60 }, &.{ 9, 17, 20, 23, 26, 36, 48, 66 });
    try t.expect(std.mem.indexOf(u8, bytes, "(#15),#39);") != null);
    try t.expect(std.mem.indexOf(u8, bytes, "IFCLABEL('literal #17')") != null);

    var branch = try tr.planTransform(a, &input, .{ .extract = .{ .spatial_branches = &.{8} } }, .{});
    defer branch.deinit();
    try t.expectEqual(null, branch.conflict);
    try t.expectEqual(@as(u32, 0), branch.summary.omitted_relationships);
    const subtree = try emit(&branch, &input, a);
    defer a.free(subtree);
    try expectIDs(subtree, &.{ 8, 15, 19, 21, 22, 23, 24, 25, 26 }, &.{ 9, 17, 20 });

    try owner.overlay.begin();
    try owner.overlay.delete(owner.base(), input.byId(25).?.slot);
    _ = try owner.overlay.commit(owner.base());
    const broken = try pin.acquire(owner.host(), null);
    defer broken.releaseLocked();
    var current = try pin.Borrow.begin(broken);
    defer current.end();
    try t.expectError(error.EndpointExpired, tr.Pull.init(&plan, &current, .{}));
    var refused = try tr.planTransform(a, &current, .{ .extract = .{ .products = &.{21} } }, .{});
    defer refused.deinit();
    try t.expectEqual(.missing_required_inverse, refused.conflict.?.kind);
    try t.expectEqual(@as(u64, 21), refused.conflict.?.entity);
    try t.expectEqualStrings("VoidsElements", refused.conflict.?.role);
    try t.expectError(error.TransformConflict, tr.Pull.init(&refused, &current, .{}));
}

test "extract preserves circuits, ports, port links, map conversion, documents, and reports omissions (#276)" {
    const model_text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('issue276.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCUNITASSIGNMENT((#3));
        \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
        \\#6=IFCPROJECTEDCRS('EPSG:25832',$,$,$,$,$,#3);
        \\#7=IFCMAPCONVERSION(#5,#6,585400.,5548200.,412.,1.,0.,1.);
        \\#8=IFCPROJECT('0000000000000000000008',$,'P',$,$,$,$,(#5),#4);
        \\#9=IFCLOCALPLACEMENT($,#2);
        \\#10=IFCSITE('0000000000000000000010',$,'S',$,$,#9,$,$,.ELEMENT.,$,$,$,$,$);
        \\#11=IFCLOCALPLACEMENT(#9,#2);
        \\#12=IFCBUILDING('0000000000000000000012',$,'B',$,$,#11,$,$,.ELEMENT.,$,$,$);
        \\#13=IFCLOCALPLACEMENT(#11,#2);
        \\#14=IFCBUILDINGSTOREY('0000000000000000000014',$,'G',$,$,#13,$,$,.ELEMENT.,0.);
        \\#15=IFCRELAGGREGATES('0000000000000000000015',$,$,$,#8,(#10));
        \\#16=IFCRELAGGREGATES('0000000000000000000016',$,$,$,#10,(#12));
        \\#17=IFCRELAGGREGATES('0000000000000000000017',$,$,$,#12,(#14));
        \\#20=IFCLIGHTFIXTURE('0000000000000000000020',$,'Lamp 1',$,$,$,$,$,.POINTSOURCE.);
        \\#21=IFCLIGHTFIXTURE('0000000000000000000021',$,'Lamp 2',$,$,$,$,$,.POINTSOURCE.);
        \\#22=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000022',$,$,$,(#20,#21),#14);
        \\#23=IFCDISTRIBUTIONPORT('0000000000000000000023',$,'Port 1',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#24=IFCDISTRIBUTIONPORT('0000000000000000000024',$,'Port 2',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#25=IFCRELNESTS('0000000000000000000025',$,$,$,#20,(#23));
        \\#26=IFCRELNESTS('0000000000000000000026',$,$,$,#21,(#24));
        \\#27=IFCRELCONNECTSPORTS('0000000000000000000027',$,$,$,#23,#24,$);
        \\#28=IFCDISTRIBUTIONCIRCUIT('0000000000000000000028',$,'R1',$,$,$,.LIGHTING.);
        \\#29=IFCRELASSIGNSTOGROUP('0000000000000000000029',$,$,$,(#20,#21),$,#28);
        \\#30=IFCRELSERVICESBUILDINGS('0000000000000000000030',$,$,$,#28,(#12));
        \\#31=IFCCLASSIFICATIONREFERENCE($,'63.41','Lamps',$,$,$);
        \\#32=IFCRELASSOCIATESCLASSIFICATION('0000000000000000000032',$,$,$,(#20,#21),#31);
        \\#33=IFCDOCUMENTINFORMATION('DOC-1','Lighting Spec',$,$,$,$,$,$,$,$,$,$,$,$,$,$,$);
        \\#34=IFCDOCUMENTREFERENCE('spec.pdf','DOC-1','Spec',$,#33);
        \\#35=IFCRELASSOCIATESDOCUMENT('0000000000000000000035',$,$,$,(#20,#21),#34);
        \\#36=IFCPERSON($,'Engineer',$,$,$,$,$,$);
        \\#37=IFCACTOR('0000000000000000000037',$,'Owner',$,$,#36);
        \\#38=IFCRELASSIGNSTOACTOR('0000000000000000000038',$,$,$,(#20),$,#37,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    const owner = try Model.open(a, model_text, 10);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    // 1. Both lamps by product IDs: keeps ports, port link, circuit, services, classification, document, and map conversion.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{ 20, 21 } } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 0), plan.summary.ignored_ids);
        // Unsupported relationship IfcRelAssignsToActor (#38) attached to #20 is reported cleanly.
        try t.expectEqual(@as(u32, 1), plan.summary.omitted_relationships);
        try t.expectEqual(@as(u64, 38), plan.omissions.items[0].entity);
        try t.expectEqual(@as(u64, 20), plan.omissions.items[0].kept_entity);
        try t.expectEqualStrings("IFCRELASSIGNSTOACTOR", plan.omissions.items[0].type_name);
        try t.expectEqual(.unsupported_relationship, plan.omissions.items[0].reason);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(
            bytes,
            &.{ 5, 6, 7, 8, 10, 12, 14, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35 },
            &.{ 36, 37, 38 },
        );
    }

    // 2. Whole site by spatial branch: keeps everything identically.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .spatial_branches = &.{10} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 1), plan.summary.omitted_relationships);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(
            bytes,
            &.{ 5, 6, 7, 8, 10, 12, 14, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35 },
            &.{ 36, 37, 38 },
        );
    }

    // 3. Partial extraction (1 of 2 lamps): drops IfcRelConnectsPorts cleanly and reports it,
    //    trims IfcRelAssignsToGroup/Classification/Document to #20, keeps IfcMapConversion.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{20} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 2), plan.summary.omitted_relationships);
        try t.expectEqual(@as(u64, 27), plan.omissions.items[0].entity);
        try t.expectEqual(@as(u64, 23), plan.omissions.items[0].kept_entity);
        try t.expectEqualStrings("IFCRELCONNECTSPORTS", plan.omissions.items[0].type_name);
        try t.expectEqual(.excluded_endpoint, plan.omissions.items[0].reason);
        try t.expectEqual(@as(u64, 38), plan.omissions.items[1].entity);
        try t.expectEqual(.unsupported_relationship, plan.omissions.items[1].reason);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(
            bytes,
            &.{ 5, 6, 7, 8, 10, 12, 14, 20, 22, 23, 25, 28, 29, 30, 31, 32, 33, 34, 35 },
            &.{ 21, 24, 26, 27, 36, 37, 38 },
        );
        try t.expect(std.mem.indexOf(u8, bytes, "(#20),$,#28);") != null);
        try t.expect(std.mem.indexOf(u8, bytes, "(#20),#34);") != null);
    }

    // 4. Selecting the IfcDistributionCircuit ID directly expands its members and keeps the whole circuit.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{28} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 0), plan.summary.ignored_ids);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(
            bytes,
            &.{ 5, 6, 7, 8, 10, 12, 14, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35 },
            &.{ 36, 37, 38 },
        );
    }
}

test "extract preserves IFC2X3 ports via IfcRelConnectsPortToElement, port links, groups, documents, and virtual space boundaries" {
    const ifc2x3_text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
        \\FILE_NAME('ifc2x3_ports.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC2X3'));
        \\ENDSEC;
        \\DATA;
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
        \\#13=IFCSITE('0000000000000000000013',#5,'S',$,$,#12,$,$,.ELEMENT.,$,$,$,$,$);
        \\#14=IFCLOCALPLACEMENT(#12,#7);
        \\#15=IFCBUILDINGSTOREY('0000000000000000000015',#5,'L1',$,$,#14,$,$,.ELEMENT.,0.);
        \\#16=IFCLOCALPLACEMENT(#14,#7);
        \\#17=IFCSPACE('0000000000000000000017',#5,'Room 1',$,$,#16,$,$,.ELEMENT.,.INTERNAL.,0.);
        \\#18=IFCRELAGGREGATES('0000000000000000000018',#5,$,$,#11,(#13));
        \\#19=IFCRELAGGREGATES('0000000000000000000019',#5,$,$,#13,(#15));
        \\#20=IFCRELAGGREGATES('0000000000000000000020',#5,$,$,#15,(#17));
        \\#21=IFCFLOWTERMINAL('0000000000000000000021',#5,'Unit 1',$,$,$,$,$);
        \\#22=IFCFLOWTERMINAL('0000000000000000000022',#5,'Unit 2',$,$,$,$,$);
        \\#23=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000023',#5,$,$,(#21,#22),#15);
        \\#24=IFCDISTRIBUTIONPORT('0000000000000000000024',#5,'P1',$,$,$,$,.SOURCE.);
        \\#25=IFCDISTRIBUTIONPORT('0000000000000000000025',#5,'P2',$,$,$,$,.SINK.);
        \\#26=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000026',#5,$,$,#24,#21);
        \\#27=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000027',#5,$,$,#25,#22);
        \\#28=IFCRELCONNECTSPORTS('0000000000000000000028',#5,$,$,#24,#25,$);
        \\#29=IFCSYSTEM('0000000000000000000029',#5,'MEP',$,$);
        \\#30=IFCRELASSIGNSTOGROUP('0000000000000000000030',#5,$,$,(#21,#22),$,#29);
        \\#31=IFCDOCUMENTREFERENCE('manual.pdf','M-1','Manual');
        \\#32=IFCRELASSOCIATESDOCUMENT('0000000000000000000032',#5,$,$,(#21,#22),#31);
        \\#33=IFCRELSPACEBOUNDARY('0000000000000000000033',#5,'Virtual',$,#17,$,$,.VIRTUAL.,.INTERNAL.);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    const owner = try Model.open(a, ifc2x3_text, 20);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    // Both terminals + space: keeps IFC2X3 port attachments, port link, system, document, and virtual space boundary.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{ 21, 22, 17 } } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 0), plan.summary.omitted_relationships);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 17, 21, 22, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33 }, &.{});
    }

    // Single terminal: drops IfcRelAggregates (#20, storey->space) and IfcRelConnectsPorts (#28) and reports both, trims group and document.
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{21} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 2), plan.summary.omitted_relationships);
        try t.expectEqual(@as(u64, 20), plan.omissions.items[0].entity);
        try t.expectEqual(@as(u64, 15), plan.omissions.items[0].kept_entity);
        try t.expectEqualStrings("IFCRELAGGREGATES", plan.omissions.items[0].type_name);
        try t.expectEqual(.excluded_endpoint, plan.omissions.items[0].reason);
        try t.expectEqual(@as(u64, 28), plan.omissions.items[1].entity);
        try t.expectEqual(@as(u64, 24), plan.omissions.items[1].kept_entity);
        try t.expectEqualStrings("IFCRELCONNECTSPORTS", plan.omissions.items[1].type_name);
        try t.expectEqual(.excluded_endpoint, plan.omissions.items[1].reason);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 21, 24, 26, 29, 30, 31, 32 }, &.{ 17, 20, 22, 25, 27, 28, 33 });
    }
}

test "extract handles realizing elements, space boundaries, spatial refs, product assignments, structural links, and rigid ops" {
    const model_text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('rich_rels.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCUNITASSIGNMENT((#3));
        \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
        \\#6=IFCPROJECTEDCRS('EPSG:3857',$,$,$,$,$,#3);
        \\#7=IFCRIGIDOPERATION(#5,#6,IFCLENGTHMEASURE(100.),IFCLENGTHMEASURE(200.),5.);
        \\#8=IFCPROJECT('0000000000000000000008',$,'P',$,$,$,$,(#5),#4);
        \\#9=IFCLOCALPLACEMENT($,#2);
        \\#10=IFCSITE('0000000000000000000010',$,'S',$,$,#9,$,$,.ELEMENT.,$,$,$,$,$);
        \\#11=IFCLOCALPLACEMENT(#9,#2);
        \\#12=IFCBUILDINGSTOREY('0000000000000000000012',$,'L1',$,$,#11,$,$,.ELEMENT.,0.);
        \\#13=IFCLOCALPLACEMENT(#11,#2);
        \\#14=IFCSPACE('0000000000000000000014',$,'Space 1',$,$,#13,$,$,.ELEMENT.,.INTERNAL.,0.);
        \\#15=IFCSPACE('0000000000000000000015',$,'Space 2',$,$,#13,$,$,.ELEMENT.,.INTERNAL.,0.);
        \\#16=IFCRELAGGREGATES('0000000000000000000016',$,$,$,#8,(#10));
        \\#17=IFCRELAGGREGATES('0000000000000000000017',$,$,$,#10,(#12));
        \\#18=IFCRELAGGREGATES('0000000000000000000018',$,$,$,#12,(#14,#15));
        \\#19=IFCDIRECTION((0.,0.,1.));
        \\#20=IFCWALL('0000000000000000000020',$,'Wall 1',$,$,$,$,$,.NOTDEFINED.);
        \\#21=IFCWALL('0000000000000000000021',$,'Wall 2',$,$,$,$,$,.NOTDEFINED.);
        \\#22=IFCMECHANICALFASTENER('0000000000000000000022',$,'Bolt 1',$,$,$,$,$,$,$,.BOLT.);
        \\#23=IFCMECHANICALFASTENER('0000000000000000000023',$,'Bolt 2',$,$,$,$,$,$,$,.BOLT.);
        \\#24=IFCFURNISHINGELEMENT('0000000000000000000024',$,'Desk',$,$,$,$,$);
        \\#25=IFCSTRUCTURALCURVEMEMBER('0000000000000000000025',$,'Beam M',$,$,$,$,.RIGID_JOINED_MEMBER.,#19);
        \\#26=IFCSTRUCTURALPOINTCONNECTION('0000000000000000000026',$,'Node C',$,$,$,$,$,$);
        \\#27=IFCDISTRIBUTIONPORT('0000000000000000000027',$,'P1',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#28=IFCDISTRIBUTIONPORT('0000000000000000000028',$,'P2',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#29=IFCRELNESTS('0000000000000000000029',$,$,$,#20,(#27));
        \\#30=IFCRELNESTS('0000000000000000000030',$,$,$,#21,(#28));
        \\#31=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000031',$,$,$,(#20,#21,#22,#23,#24,#25,#26),#12);
        \\#40=IFCRELCONNECTSWITHREALIZINGELEMENTS('0000000000000000000040',$,$,$,$,#20,#21,(#22,#23),'Bolted');
        \\#41=IFCRELCONNECTSELEMENTS('0000000000000000000041',$,$,$,$,#20,#21);
        \\#42=IFCRELCONNECTSPORTS('0000000000000000000042',$,$,$,#27,#28,#23);
        \\#43=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000043',$,$,$,#14,#20,$,.PHYSICAL.,.INTERNAL.,$,#44);
        \\#44=IFCRELSPACEBOUNDARY2NDLEVEL('0000000000000000000044',$,$,$,#15,#20,$,.PHYSICAL.,.INTERNAL.,$,#43);
        \\#45=IFCRELREFERENCEDINSPATIALSTRUCTURE('0000000000000000000045',$,$,$,(#20,#21),#10);
        \\#46=IFCRELASSIGNSTOPRODUCT('0000000000000000000046',$,$,$,(#20),$,#24);
        \\#47=IFCRELCONNECTSSTRUCTURALMEMBER('0000000000000000000047',$,$,$,#25,#26,$,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    const owner = try Model.open(a, model_text, 30);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    // Select Wall 1, Wall 2, Bolt 1 (excluding Bolt 2!), Space 1 (excluding Space 2!), Desk, Structural Member + Connection:
    // - #7 IfcRigidOperation + #6 IfcProjectedCRS kept
    // - #40 IfcRelConnectsWithRealizingElements kept & trimmed to (#22)
    // - #41 IfcRelConnectsElements kept
    // - #42 IfcRelConnectsPorts kept with excluded optional RealizingElement #23 spliced to $
    // - #43 IfcRelSpaceBoundary2ndLevel kept with excluded CorrespondingBoundary #44 spliced to $
    // - #44 omitted & reported (excluded_endpoint, kept_entity = #20)
    // - #45 IfcRelReferencedInSpatialStructure kept (both #10 site and #20/#21 kept)
    // - #46 IfcRelAssignsToProduct kept
    // - #47 IfcRelConnectsStructuralMember kept
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{ 20, 21, 22, 14, 24, 25, 26 } } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 1), plan.summary.omitted_relationships);
        try t.expectEqual(@as(u64, 44), plan.omissions.items[0].entity);
        try t.expectEqualStrings("IFCRELSPACEBOUNDARY2NDLEVEL", plan.omissions.items[0].type_name);
        try t.expectEqual(.excluded_endpoint, plan.omissions.items[0].reason);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(
            bytes,
            &.{ 6, 7, 14, 20, 21, 22, 24, 25, 26, 27, 28, 40, 41, 42, 43, 45, 46, 47 },
            &.{ 15, 23, 44 },
        );
        try t.expect(std.mem.indexOf(u8, bytes, "(#22),'Bolted');") != null);
        try t.expect(std.mem.indexOf(u8, bytes, "#27,#28,$);") != null);
        try t.expect(std.mem.indexOf(u8, bytes, ".PHYSICAL.,.INTERNAL.,$,$);") != null);
    }

    // Select Wall 1 + Wall 2 WITHOUT any bolts: #40 dropped and reported, #41 kept!
    {
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{ 20, 21 } } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 6, 7, 20, 21, 27, 28, 41, 42, 45 }, &.{ 22, 23, 40, 43, 44, 46, 47 });
        var saw_realizing = false;
        for (plan.omissions.items) |om| {
            if (om.entity == 40 and om.reason == .excluded_endpoint) saw_realizing = true;
        }
        try t.expect(saw_realizing);
    }
}

test "extract reports complete omissions across all relationship endpoints and roles" {
    const model_text =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('omissions_complete.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCUNITASSIGNMENT((#3));
        \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
        \\#6=IFCPROJECT('0000000000000000000006',$,'P',$,$,$,$,(#5),#4);
        \\#7=IFCLOCALPLACEMENT($,#2);
        \\#8=IFCSITE('0000000000000000000008',$,'S',$,$,#7,$,$,.ELEMENT.,$,$,$,$,$);
        \\#9=IFCLOCALPLACEMENT(#7,#2);
        \\#10=IFCBUILDING('0000000000000000000010',$,'B',$,$,#9,$,$,.ELEMENT.,$,$,$);
        \\#11=IFCLOCALPLACEMENT(#9,#2);
        \\#12=IFCBUILDINGSTOREY('0000000000000000000012',$,'G',$,$,#11,$,$,.ELEMENT.,0.);
        \\#13=IFCRELAGGREGATES('0000000000000000000013',$,$,$,#6,(#8));
        \\#14=IFCRELAGGREGATES('0000000000000000000014',$,$,$,#8,(#10));
        \\#15=IFCRELAGGREGATES('0000000000000000000015',$,$,$,#10,(#12));
        \\#20=IFCLIGHTFIXTURE('0000000000000000000020',$,'Lamp 1',$,$,$,$,$,.POINTSOURCE.);
        \\#21=IFCLIGHTFIXTURE('0000000000000000000021',$,'Lamp 2',$,$,$,$,$,.POINTSOURCE.);
        \\#22=IFCLIGHTFIXTURE('0000000000000000000022',$,'Lamp 3',$,$,$,$,$,.POINTSOURCE.);
        \\#23=IFCMECHANICALFASTENER('0000000000000000000023',$,'Coupling',$,$,$,$,$,$,$,.NOTDEFINED.);
        \\#24=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000024',$,$,$,(#20,#21,#22,#23),#12);
        \\#25=IFCDISTRIBUTIONPORT('0000000000000000000025',$,'P2',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#26=IFCDISTRIBUTIONPORT('0000000000000000000026',$,'P3',$,$,$,$,.SOURCEANDSINK.,.CABLE.,.LIGHTING.);
        \\#27=IFCRELNESTS('0000000000000000000027',$,$,$,#21,(#25));
        \\#28=IFCRELNESTS('0000000000000000000028',$,$,$,#22,(#26));
        \\#30=IFCDISTRIBUTIONCIRCUIT('0000000000000000000030',$,'KeptCircuit',$,$,$,.LIGHTING.);
        \\#31=IFCDISTRIBUTIONCIRCUIT('0000000000000000000031',$,'OtherSystem',$,$,$,.LIGHTING.);
        \\#32=IFCWALLTYPE('0000000000000000000032',$,'UnusedType',$,$,$,$,$,$,.NOTDEFINED.);
        \\#33=IFCPERSON($,'Owner',$,$,$,$,$,$);
        \\#34=IFCACTOR('0000000000000000000034',$,'Actor',$,$,#33);
        \\#40=IFCRELASSIGNSTOGROUP('0000000000000000000040',$,$,$,(#20),$,#30);
        \\#41=IFCRELASSIGNSTOGROUP('0000000000000000000041',$,$,$,(#21),$,#30);
        \\#42=IFCRELSERVICESBUILDINGS('0000000000000000000042',$,$,$,#31,(#10));
        \\#43=IFCRELREFERENCEDINSPATIALSTRUCTURE('0000000000000000000043',$,$,$,(#21),#8);
        \\#44=IFCRELDECLARES('0000000000000000000044',$,$,$,#6,(#32));
        \\#45=IFCRELCONNECTSPORTS('0000000000000000000045',$,$,$,#25,#26,#23);
        \\#46=IFCRELASSIGNSTOACTOR('0000000000000000000046',$,$,$,(#20),$,#34,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    const owner = try Model.open(a, model_text, 40);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    // Select Lamp 1 (#20) and Coupling (#23):
    // - #41 IfcRelAssignsToGroup dropped (circuit #30 kept via #40, Lamp 2 #21 excluded)
    // - #42 IfcRelServicesBuildings dropped (building #10 kept, system #31 excluded)
    // - #43 IfcRelReferencedInSpatialStructure dropped (site #8 kept, Lamp 2 #21 excluded)
    // - #44 IfcRelDeclares dropped (project #6 kept, UnusedType #32 excluded)
    // - #45 IfcRelConnectsPorts dropped (ports #25/#26 excluded, realizing element #23 kept!)
    // - #46 IfcRelAssignsToActor dropped (unsupported_relationship attached to Lamp 1 #20)
    var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{ 20, 23 } } }, .{});
    defer plan.deinit();
    try t.expectEqual(null, plan.conflict);
    try t.expectEqual(@as(u32, 6), plan.summary.omitted_relationships);
    try t.expectEqual(@as(usize, 6), plan.omissions.items.len);

    const expected = [_]struct { entity: u64, kept: u64, name: []const u8, reason: @TypeOf(plan.omissions.items[0].reason) }{
        .{ .entity = 41, .kept = 30, .name = "IFCRELASSIGNSTOGROUP", .reason = .excluded_endpoint },
        .{ .entity = 42, .kept = 10, .name = "IFCRELSERVICESBUILDINGS", .reason = .excluded_endpoint },
        .{ .entity = 43, .kept = 8, .name = "IFCRELREFERENCEDINSPATIALSTRUCTURE", .reason = .excluded_endpoint },
        .{ .entity = 44, .kept = 6, .name = "IFCRELDECLARES", .reason = .excluded_endpoint },
        .{ .entity = 45, .kept = 23, .name = "IFCRELCONNECTSPORTS", .reason = .excluded_endpoint },
        .{ .entity = 46, .kept = 20, .name = "IFCRELASSIGNSTOACTOR", .reason = .unsupported_relationship },
    };
    for (expected, plan.omissions.items) |want, got| {
        try t.expectEqual(want.entity, got.entity);
        try t.expectEqual(want.kept, got.kept_entity);
        try t.expectEqualStrings(want.name, got.type_name);
        try t.expectEqual(want.reason, got.reason);
    }

    const bytes = try emit(&plan, &input, a);
    defer a.free(bytes);
    try expectValidExtract(bytes, &.{ 6, 8, 10, 12, 20, 23, 24, 30, 40 }, &.{ 21, 22, 25, 26, 31, 32, 34, 41, 42, 43, 44, 45, 46 });
}

test "extract preserves required IsGroupedBy on IFC2X3 forward-reached groups including cycles" {
    const structural_ifc2x3 =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
        \\FILE_NAME('ifc2x3_struct_group.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC2X3'));
        \\ENDSEC;
        \\DATA;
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
        \\#13=IFCSITE('0000000000000000000013',#5,'S',$,$,#12,$,$,.ELEMENT.,$,$,$,$,$);
        \\#14=IFCRELAGGREGATES('0000000000000000000014',#5,$,$,#11,(#13));
        \\#20=IFCSTRUCTURALCURVEMEMBER('0000000000000000000020',#5,'Member 1',$,$,$,$,.RIGID_JOINED_MEMBER.);
        \\#21=IFCSTRUCTURALLOADSINGLEFORCE('F1',0.,0.,-10.,0.,0.,0.);
        \\#22=IFCSTRUCTURALPOINTACTION('0000000000000000000022',#5,'Load 1',$,$,$,$,#21,.GLOBAL_COORDS.,.F.,$);
        \\#23=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000023',#5,$,$,(#20,#22),#13);
        \\#40=IFCSTRUCTURALANALYSISMODEL('0000000000000000000040',#5,'Model 1',$,$,.LOADING_3D.,$,(#41),$);
        \\#41=IFCSTRUCTURALLOADGROUP('0000000000000000000041',#5,'LG 1',$,$,.LOAD_GROUP.,.PERMANENT_G.,.DEAD_LOAD_G.,$,$);
        \\#42=IFCRELASSIGNSTOGROUP('0000000000000000000042',#5,$,$,(#20),$,#40);
        \\#43=IFCRELASSIGNSTOGROUP('0000000000000000000043',#5,$,$,(#22),$,#41);
        \\#44=IFCRELCONNECTSSTRUCTURALACTIVITY('0000000000000000000044',#5,$,$,#20,#22);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    {
        const owner = try Model.open(a, structural_ifc2x3, 50);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();

        // Extracting #40 alone follows LoadedBy -> #41 and retains #41's required IFC2X3 IsGroupedBy (#43) + #22 + #44.
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{40} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        try t.expectEqual(@as(u32, 0), plan.summary.ignored_ids);
        try t.expectEqual(@as(u32, 0), plan.summary.omitted_relationships);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 11, 13, 20, 21, 22, 23, 40, 41, 42, 43, 44 }, &.{});
    }

    // Cyclic forward-reached IFC2X3 groups: #40 LoadedBy -> #41, #41 groups #45, #45 groups #41.
    const cyclic_ifc2x3 =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
        \\FILE_NAME('ifc2x3_cyclic_group.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC2X3'));
        \\ENDSEC;
        \\DATA;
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
        \\#13=IFCSITE('0000000000000000000013',#5,'S',$,$,#12,$,$,.ELEMENT.,$,$,$,$,$);
        \\#14=IFCRELAGGREGATES('0000000000000000000014',#5,$,$,#11,(#13));
        \\#20=IFCSTRUCTURALCURVEMEMBER('0000000000000000000020',#5,'Member 1',$,$,$,$,.RIGID_JOINED_MEMBER.);
        \\#23=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000023',#5,$,$,(#20),#13);
        \\#40=IFCSTRUCTURALANALYSISMODEL('0000000000000000000040',#5,'Model 1',$,$,.LOADING_3D.,$,(#41),$);
        \\#41=IFCSTRUCTURALLOADGROUP('0000000000000000000041',#5,'LG A',$,$,.LOAD_GROUP.,.PERMANENT_G.,.DEAD_LOAD_G.,$,$);
        \\#45=IFCSTRUCTURALLOADGROUP('0000000000000000000045',#5,'LG B',$,$,.LOAD_GROUP.,.PERMANENT_G.,.DEAD_LOAD_G.,$,$);
        \\#42=IFCRELASSIGNSTOGROUP('0000000000000000000042',#5,$,$,(#20),$,#40);
        \\#43=IFCRELASSIGNSTOGROUP('0000000000000000000043',#5,$,$,(#45),$,#41);
        \\#46=IFCRELASSIGNSTOGROUP('0000000000000000000046',#5,$,$,(#41),$,#45);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    {
        const owner = try Model.open(a, cyclic_ifc2x3, 51);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();

        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{40} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 11, 13, 20, 23, 40, 41, 42, 43, 45, 46 }, &.{});
    }
}

test "extract validates IfcCoordinateOperation TargetCRS, rejects subcontext SourceCRS, and does not expand via TargetCRS" {
    const base_prefix =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
        \\FILE_NAME('coord_op_check.ifc','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4X3_ADD2'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));
        \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#4=IFCUNITASSIGNMENT((#3));
        \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
        \\#6=IFCPROJECTEDCRS('EPSG:25832',$,$,$,$,$,#3);
        \\#8=IFCPROJECT('0000000000000000000008',$,'P',$,$,$,$,(#5),#4);
        \\#9=IFCLOCALPLACEMENT($,#2);
        \\#10=IFCSITE('0000000000000000000010',$,'S',$,$,#9,$,$,.ELEMENT.,$,$,$,$,$);
        \\#15=IFCRELAGGREGATES('0000000000000000000015',$,$,$,#8,(#10));
        \\#20=IFCWALL('0000000000000000000020',$,'Wall 1',$,$,$,$,$,.NOTDEFINED.);
        \\#22=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000022',$,$,$,(#20),#10);
        \\
    ;
    const base_suffix =
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;

    // 1. Omitted TargetCRS ($): rejected as invalid_endpoint on TargetCRS.
    {
        const text = base_prefix ++ "#7=IFCMAPCONVERSION(#5,$,1.,2.,3.,1.,0.,1.);\n" ++ base_suffix;
        const owner = try Model.open(a, text, 60);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{20} } }, .{});
        defer plan.deinit();
        try t.expect(plan.conflict != null);
        try t.expectEqual(.invalid_endpoint, plan.conflict.?.kind);
        try t.expectEqual(@as(u64, 7), plan.conflict.?.holder.?);
        try t.expectEqualStrings("TargetCRS", plan.conflict.?.role);
    }

    // 2. Wrong TargetCRS type (#3 IfcSIUnit): rejected as invalid_endpoint on TargetCRS.
    {
        const text = base_prefix ++ "#7=IFCMAPCONVERSION(#5,#3,1.,2.,3.,1.,0.,1.);\n" ++ base_suffix;
        const owner = try Model.open(a, text, 61);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{20} } }, .{});
        defer plan.deinit();
        try t.expect(plan.conflict != null);
        try t.expectEqual(.invalid_endpoint, plan.conflict.?.kind);
        try t.expectEqual(@as(u64, 3), plan.conflict.?.entity);
        try t.expectEqual(@as(u64, 7), plan.conflict.?.holder.?);
        try t.expectEqualStrings("TargetCRS", plan.conflict.?.role);
    }

    // 3. Direct coordinate operation on IfcGeometricRepresentationSubContext (violates NoCoordOperation): rejected.
    {
        const subctx_text =
            \\ISO-10303-21;
            \\HEADER;
            \\FILE_DESCRIPTION(('ViewDefinition [ReferenceView]'),'2;1');
            \\FILE_NAME('coord_op_subctx.ifc','2026-01-01T00:00:00',(''),(''),'','','');
            \\FILE_SCHEMA(('IFC4X3_ADD2'));
            \\ENDSEC;
            \\DATA;
            \\#1=IFCCARTESIANPOINT((0.,0.,0.));
            \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
            \\#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#4=IFCUNITASSIGNMENT((#3));
            \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
            \\#50=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#5,$,.MODEL_VIEW.,$);
            \\#6=IFCPROJECTEDCRS('EPSG:25832',$,$,$,$,$,#3);
            \\#7=IFCMAPCONVERSION(#50,#6,1.,2.,3.,1.,0.,1.);
            \\#8=IFCPROJECT('0000000000000000000008',$,'P',$,$,$,$,(#5),#4);
            \\#9=IFCLOCALPLACEMENT($,#2);
            \\#10=IFCSITE('0000000000000000000010',$,'S',$,$,#9,$,$,.ELEMENT.,$,$,$,$,$);
            \\#15=IFCRELAGGREGATES('0000000000000000000015',$,$,$,#8,(#10));
            \\#16=IFCCARTESIANPOINT((1.,0.,0.));
            \\#17=IFCPOLYLINE((#1,#16));
            \\#18=IFCSHAPEREPRESENTATION(#50,'Axis','Curve3D',(#17));
            \\#19=IFCPRODUCTDEFINITIONSHAPE($,$,(#18));
            \\#20=IFCWALL('0000000000000000000020',$,'Wall 1',$,$,$,#19,$,.NOTDEFINED.);
            \\#22=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000022',$,$,$,(#20),#10);
            \\ENDSEC;
            \\END-ISO-10303-21;
            \\
        ;
        const owner = try Model.open(a, subctx_text, 62);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{20} } }, .{});
        defer plan.deinit();
        try t.expect(plan.conflict != null);
        try t.expectEqual(.invalid_endpoint, plan.conflict.?.kind);
        try t.expectEqual(@as(u64, 50), plan.conflict.?.entity);
        try t.expectEqual(@as(u64, 7), plan.conflict.?.holder.?);
        try t.expectEqualStrings("SourceCRS", plan.conflict.?.role);
    }

    // 4. Shared TargetCRS (#6) does not pull in an unkept context (#99) via its coordinate operation (#98).
    {
        const text = base_prefix ++
            "#7=IFCMAPCONVERSION(#5,#6,1.,2.,3.,1.,0.,1.);\n" ++
            "#99=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Unused',3,1.E-5,#2,$);\n" ++
            "#98=IFCMAPCONVERSION(#99,#6,9.,9.,9.,1.,0.,1.);\n" ++
            base_suffix;
        const owner = try Model.open(a, text, 63);
        defer owner.deinit();
        const snapshot = try pin.acquire(owner.host(), null);
        defer snapshot.releaseLocked();
        var input = try pin.Borrow.begin(snapshot);
        defer input.end();
        var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{20} } }, .{});
        defer plan.deinit();
        try t.expectEqual(null, plan.conflict);
        const bytes = try emit(&plan, &input, a);
        defer a.free(bytes);
        try expectValidExtract(bytes, &.{ 5, 6, 7, 8, 10, 20 }, &.{ 98, 99 });
    }
}
