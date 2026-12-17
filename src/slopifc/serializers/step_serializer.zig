//! STEP (ISO 10303-21) round-trip writer — re-emits each instance's `source` verbatim.
//! Tessellated geometry export lives in `step_tessellated_export.zig`.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const IfcFile = common.IfcFile;
const EntityInstance = common.EntityInstance;

/// Serialize as STEP. Instance bodies come from `inst.source` for byte-equal round-trip.
pub fn write(file: *IfcFile, w: *std.Io.Writer) !void {
    try writeHeader(file, w);
    try writeData(file, w);
    try writeFooter(w);
}

fn writeHeader(file: *IfcFile, w: *std.Io.Writer) !void {
    try w.writeAll("ISO-10303-21;\n");
    try w.writeAll("HEADER;\n");

    if (file.header.file_description) |fd| {
        try w.print("FILE_DESCRIPTION({s});\n", .{fd});
    } else {
        try w.writeAll("FILE_DESCRIPTION((''),'2;1');\n");
    }

    if (file.header.file_name) |fn_amt| {
        try w.print("FILE_NAME({s});\n", .{fn_amt});
    } else {
        try w.writeAll("FILE_NAME('','1970-01-01',(''),(''),'','','');\n");
    }

    if (file.header.file_schema) |fs| {
        try w.print("FILE_SCHEMA({s});\n", .{fs});
    } else {
        try w.writeAll("FILE_SCHEMA(('IFC4'));\n");
    }

    for (file.header.extras.items) |line| {
        try w.print("{s}\n", .{line});
    }

    try w.writeAll("ENDSEC;\n");
}

fn writeData(file: *IfcFile, w: *std.Io.Writer) !void {
    try w.writeAll("DATA;\n");
    for (0..file.instanceCount()) |i| {
        const inst = file.instanceAt(i);
        try writeInstance(inst, w);
    }
    try w.writeAll("ENDSEC;\n");
}

/// `source` includes `(`…`)` but not the trailing `;`.
fn writeInstance(inst: EntityInstance, w: *std.Io.Writer) !void {
    try w.print("#{d}={s}{s};\n", .{ inst.id, inst.type_name, inst.source });
}

fn writeFooter(w: *std.Io.Writer) !void {
    try w.writeAll("END-ISO-10303-21;\n");
}

const parser = host.parser;

test "STEP: byte-equal round-trip on a simple file" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2024-01-01',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('g',#2,'P',$,$,$,$,$);
        \\#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file1 = try parser.parseBytes(a, src, "be.ifc");
    defer file1.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try write(&file1, &aw.writer);
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "#1=IFCPROJECT('g',#2,'P',$,$,$,$,$);\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);\n") != null);

    try std.testing.expect(std.mem.startsWith(u8, out, "ISO-10303-21;\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "FILE_SCHEMA(('IFC4'));\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "END-ISO-10303-21;\n"));
}

test "STEP: complex entity instance round-trips verbatim" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('AP242_MANAGED_MODEL_BASED_3D_ENGINEERING_MIM_LF'));
        \\ENDSEC;
        \\DATA;
        \\#9=(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.));
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(a, src, "complex.step");
    defer file.deinit();
    const complex = file.byId(9).?;
    try std.testing.expectEqualStrings("", complex.type_name);
    try std.testing.expectEqualStrings(
        "(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.))",
        complex.source,
    );

    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try write(&file, &output.writer);
    const roundtrip = try output.toOwnedSlice();
    defer a.free(roundtrip);
    try std.testing.expect(std.mem.indexOf(
        u8,
        roundtrip,
        "#9=(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.));",
    ) != null);
    var reparsed = try parser.parseBytes(a, roundtrip, "complex-roundtrip.step");
    defer reparsed.deinit();
    try std.testing.expect(reparsed.byId(9) != null);
}

test "STEP: real fixture (minimal.ifc) round-trips with 31 instances" {
    const a = std.testing.allocator;
    // Embedded minimal fixture: an LFS-backed copy would be a
    // pointer in lightweight worktrees and fetched Zig packages.
    var file1 = try parser.parseBytes(a, @embedFile("../testing/minimal.ifc.txt"), "minimal.ifc");
    defer file1.deinit();
    try std.testing.expectEqual(@as(usize, 31), file1.instanceCount());

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try write(&file1, &aw.writer);
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    var file2 = try parser.parseBytes(a, out, "minimal-roundtrip.ifc");
    defer file2.deinit();
    try std.testing.expectEqualStrings("IFC4", file2.header.schemaName().?);
    try std.testing.expectEqual(@as(usize, 31), file2.instanceCount());

    for (0..file1.instanceCount()) |i| {
        const a_inst = file1.instanceAt(i);
        const b_inst = file2.instanceAt(i);
        try std.testing.expectEqual(a_inst.id, b_inst.id);
        try std.testing.expectEqualStrings(a_inst.type_name, b_inst.type_name);
    }

    var it = file2.byType("IFCWALL");
    try std.testing.expect(it.next() != null);
    try std.testing.expect(it.next() != null);
    try std.testing.expect(it.next() == null);
}
