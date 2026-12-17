//! Deterministic M6 A1a transport fixture, mirrored byte for byte by
//! `packages/wasm/tests/read-view.test.ts`. Row #4 holds `polyline_refs`
//! alternating references to #1 and #2 (the census's wide-row lane), and row
//! #5 is a point list longer than the 1 MiB maximum page.
const std = @import("std");
const view = @import("read_view.zig");

pub const polyline_refs = 70_000;
pub const list_points = 90_000;

pub fn source(allocator: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\n" ++
        "FILE_NAME('view.ifc','2026-11-23T00:00:00',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#1=IFCCARTESIANPOINT((0.,0.,0.));\n#2=IFCCARTESIANPOINT((1.,0.,0.));\n" ++
        "#3=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('Old'),$);\n#4=IFCPOLYLINE((");
    for (0..polyline_refs) |i| try w.print("{s}#{d}", .{ if (i == 0) "" else ",", 1 + i % 2 });
    try w.writeAll("));\n#5=IFCCARTESIANPOINTLIST3D((");
    for (0..list_points) |i| try w.print("{s}({d}.5,{d}.25,0.)", .{ if (i == 0) "" else ",", i % 1000, i % 7 });
    try w.writeAll("),$);\n#6=IFCPOLYLINE((#2,#1));\nENDSEC;\nEND-ISO-10303-21;\n");
    return out.toOwnedSlice();
}

/// Revision 1 of the shared scenario: replace #3, append #7, delete #6.
pub const replacement = "#3=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('New'),$);";
pub const appended = "#7=IFCPOLYLINE((#1,#2,#1));";
pub const deleted: u64 = 6;
/// Revision 2: a short #4 removes almost every holder edge of #1 and #2.
pub const shortened = "#4=IFCPOLYLINE((#2,#1));";
