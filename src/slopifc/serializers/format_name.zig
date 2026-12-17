//! Output formats shared by conversion dispatch and legacy serializer names.

const std = @import("std");

pub const Format = enum(u32) {
    ifc = 1,
    json = 2,
    obj = 3,
    step = 4,
    dxf = 5,
    glb = 6,

    pub fn fromExtension(ext: []const u8) ?Format {
        if (std.ascii.eqlIgnoreCase(ext, ".ifc")) return .ifc;
        if (std.ascii.eqlIgnoreCase(ext, ".json")) return .json;
        if (std.ascii.eqlIgnoreCase(ext, ".obj")) return .obj;
        if (std.ascii.eqlIgnoreCase(ext, ".step") or
            std.ascii.eqlIgnoreCase(ext, ".stp")) return .step;
        if (std.ascii.eqlIgnoreCase(ext, ".dxf")) return .dxf;
        if (std.ascii.eqlIgnoreCase(ext, ".glb")) return .glb;
        return null;
    }

    pub fn isGeometry(self: Format) bool {
        return switch (self) {
            .obj, .step, .dxf, .glb => true,
            .ifc, .json => false,
        };
    }
};

/// Legacy serializer name: IFC round-trip uses the STEP syntax writer.
/// Conversion dispatch must use `Format` to distinguish it from geometry STEP.
pub fn formatFromExt(ext: []const u8) []const u8 {
    const format = Format.fromExtension(ext) orelse return "unknown";
    return if (format == .ifc) "step" else @tagName(format);
}
