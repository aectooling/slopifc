//! Shared serializer helpers: parser re-exports, IfcRoot accessors, type
//! predicates, JSON and STEP string escaping.
//!
//! IfcRoot attribute order:
//!     [0] GlobalId      [1] OwnerHistory      [2] Name      [3] Description

const std = @import("std");

const entity_mod = @import("../parser/entity_instance.zig");
const ifc_file_mod = @import("../parser/ifc_file.zig");

pub const EntityInstance = entity_mod.EntityInstance;
pub const Argument = entity_mod.Argument;
pub const ArgumentValue = entity_mod.ArgumentValue;
pub const IfcFile = ifc_file_mod.IfcFile;
pub const ConvertGeomOptions = @import("../geom/scope.zig").ConvertGeomOptions;

pub const skip_tally = @import("skip_tally.zig");
pub const SkipTally = skip_tally.SkipTally;
pub const SkipSummary = skip_tally.SkipSummary;

/// Geometry export counts. By-value (no arena) so it survives serializer cleanup.
/// `skips` borrows type names from the `IfcFile`, so it outlives the serializer
/// but not the file.
pub const ExportStats = struct {
    attempted: usize = 0,
    exported: usize = 0,
    skipped: usize = 0,
    skips: SkipSummary = .{},
};

/// Called only after a text file is complete. Coordinate refusals are already
/// recorded as product-local exclusions; off and best effort accept them.
/// Strict coverage is rejected during preparation, before any output bytes.
pub fn checkCoordinateRefusals(count: usize, options: ConvertGeomOptions) !void {
    if (count == 0) return;
    const report = options.diagnostics orelse return;
    if (report.mode == .strict) return error.UnrepresentableExportCoordinates;
}

pub fn guidOf(inst: EntityInstance) ?[]const u8 {
    return inst.stringAt(0);
}

pub fn nameOf(inst: EntityInstance) ?[]const u8 {
    return inst.stringAt(2);
}

pub fn hasGuid(inst: EntityInstance) bool {
    return guidOf(inst) != null;
}

fn startsWith(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn isRelationship(type_name: []const u8, inst: EntityInstance) bool {
    _ = inst;
    return startsWith(type_name, "IFCREL");
}

pub fn isUnit(type_name: []const u8, inst: EntityInstance) bool {
    _ = inst;
    return contains(type_name, "UNIT");
}

pub fn isContext(type_name: []const u8, inst: EntityInstance) bool {
    _ = inst;
    return contains(type_name, "CONTEXT");
}

pub fn isSpatial(type_name: []const u8, inst: EntityInstance) bool {
    _ = inst;
    return std.ascii.eqlIgnoreCase(type_name, "IFCPROJECT") or
        std.ascii.eqlIgnoreCase(type_name, "IFCSITE") or
        std.ascii.eqlIgnoreCase(type_name, "IFCBUILDING") or
        std.ascii.eqlIgnoreCase(type_name, "IFCBUILDINGSTOREY");
}

/// Schema-agnostic element check: IfcRoot minus rel/unit/context/spatial.
/// Over-approximates (e.g. IfcMaterial passes). JSON grouping uses this.
pub fn isElement(type_name: []const u8, inst: EntityInstance) bool {
    if (!hasGuid(inst)) return false;
    if (isRelationship(type_name, inst)) return false;
    if (isUnit(type_name, inst)) return false;
    if (isContext(type_name, inst)) return false;
    if (isSpatial(type_name, inst)) return false;
    return true;
}

/// Schema-aware: true only for IfcElement descendants. Unknown schema → `isElement`.
pub fn isElementFor(file: *const IfcFile, type_name: []const u8, inst: EntityInstance) bool {
    const schema = file.header.schemaName() orelse return isElement(type_name, inst);
    const isA = schemaIsAFor(schema) orelse return isElement(type_name, inst);
    return isA(type_name, "IFCELEMENT");
}

pub fn schemaIsAFor(schema_name: []const u8) ?*const fn ([]const u8, []const u8) bool {
    const entry = schema_registry.find(schema_name) orelse return null;
    return switch (entry.release) {
        .ifc4x3_add2 => &ifc4x3_add2_mod.isA,
        .ifc4_add2_tc1 => &ifc4_mod.isA,
        .ifc2x3_tc1 => &ifc2x3_mod.isA,
    };
}

const ifc4_mod = @import("../schema/ifc4.zig");
const ifc4x3_add2_mod = @import("../schema/ifc4x3_add2.zig");
const ifc2x3_mod = @import("../schema/ifc2x3.zig");
const schema_registry = @import("../schema/registry.zig");

pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0C => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Write a complete ISO 10303-21 string literal.
///
/// Printable ASCII is preserved (with doubled apostrophes). Backslashes and
/// Unicode are emitted as controlled-character directives so input text can
/// never be mistaken for a STEP directive. Invalid UTF-8 becomes U+FFFD;
/// ASCII control characters and DEL are omitted.
pub fn writeStepString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('\'');
    var i: usize = 0;
    while (i < s.len) {
        const first = s[i];
        if (first < 0x80) {
            i += 1;
            if (first < 0x20 or first == 0x7f) continue;
            switch (first) {
                '\'' => try w.writeAll("''"),
                '\\' => try writeStepCodepoint(w, '\\'),
                else => try w.writeByte(first),
            }
            continue;
        }

        const sequence_len = std.unicode.utf8ByteSequenceLength(first) catch {
            try writeStepCodepoint(w, 0xfffd);
            i += 1;
            continue;
        };
        if (i + sequence_len > s.len) {
            try writeStepCodepoint(w, 0xfffd);
            i += 1;
            continue;
        }
        const codepoint = std.unicode.utf8Decode(s[i .. i + sequence_len]) catch {
            try writeStepCodepoint(w, 0xfffd);
            i += 1;
            continue;
        };
        try writeStepCodepoint(w, codepoint);
        i += sequence_len;
    }
    try w.writeByte('\'');
}

fn writeStepCodepoint(w: *std.Io.Writer, codepoint: u21) !void {
    if (codepoint <= 0xffff) {
        try w.print("\\X2\\{X:0>4}\\X0\\", .{codepoint});
    } else {
        try w.print("\\X4\\{X:0>8}\\X0\\", .{codepoint});
    }
}

const parser = @import("../parser/parser.zig");

test "writeStepString round-trips through the parser" {
    const a = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try aw.writer.writeAll(
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCMATERIAL(
    );
    try writeStepString(&aw.writer, "O'Brien \\ caf\u{00e9} \u{1f600}");
    try aw.writer.writeAll(
        \\,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    );
    const source = try aw.toOwnedSlice();
    defer a.free(source);
    var file = try parser.parseBytes(a, source, "step-string.ifc");
    defer file.deinit();
    try std.testing.expectEqualStrings("O'Brien \\ caf\u{00e9} \u{1f600}", file.byId(1).?.stringAt(0).?);
}
