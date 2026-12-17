const std = @import("std");

/// Builds an allocation-free STEP test document from complete entity lines.
///
/// Arguments are comptime-only so fixtures remain usable as file-level test
/// constants and retain stable backing storage for borrowed-source assertions.
pub fn document(
    comptime schema: []const u8,
    comptime entity_lines: []const []const u8,
) []const u8 {
    return comptime std.fmt.comptimePrint(
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('{s}'));
        \\ENDSEC;
        \\DATA;
        \\{s}ENDSEC;
        \\END-ISO-10303-21;
    , .{ schema, joinEntityLines(entity_lines) });
}

fn joinEntityLines(comptime entity_lines: []const []const u8) []const u8 {
    comptime var joined: []const u8 = "";
    inline for (entity_lines) |line| joined = joined ++ line ++ "\n";
    return joined;
}

test "document produces the canonical STEP preamble and closer" {
    const source = document("IFC4", &.{"#1=IFCWALL($);"});
    try std.testing.expectEqualStrings(
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCWALL($);
        \\ENDSEC;
        \\END-ISO-10303-21;
    , source);
}
