//! The schema facts the TypeScript editing code checks values against.
const std = @import("std");
const models = @import("model.zig");
const mem = @import("memory.zig");
const types = @import("types.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const Kind = @import("../schema/validation_types.zig").Kind;

/// The attribute categories of codegen/mapping.py.
fn category(kind: Kind) []const u8 {
    return switch (kind) {
        .number => "real",
        .enumeration => "enum",
        .list, .set, .array, .bag => "aggregate",
        .unsupported => "unknown",
        else => @tagName(kind),
    };
}

/// Names are schema identifiers, so no string needs escaping.
fn write(schema: Schema, w: *std.Io.Writer) !void {
    const table = schema.validationTable();
    try w.writeAll("{\"entities\":{");
    for (0..schema.entityCount()) |i| {
        const id: u16 = @intCast(i);
        const parent = schema.supertypeIndex(id);
        try w.print("{s}\"{s}\":[\"{s}\",{{", .{ if (i == 0) "" else ",", schema.entityName(id), if (parent) |p| schema.entityName(p) else "" });
        const start = if (parent) |p| schema.totalAttributeCount(p) else 0;
        for (start..schema.totalAttributeCount(id)) |n| {
            const index: u16 = @intCast(n);
            const kind = if (schema.attributeAggregateAt(id, index) != .none) .list else table.node(schema.validationTypeAt(id, index)).kind;
            try w.print("{s}\"{s}\":[{d},\"{s}\",\"{s}\"]", .{ if (n == start) "" else ",", schema.attributeNameAt(id, index) orelse "", index, category(kind), schema.attributeTypeNameAt(id, index) orelse "" });
        }
        try w.writeByte('}');
        // The mask includes inherited redeclarations. Send indices so JS
        // does not have to represent a u64 bitset as a number.
        var derived = schema.derivedSlotMask(id);
        if (derived != 0) {
            try w.writeAll(",[");
            while (derived != 0) {
                try w.print("{d}", .{@ctz(derived)});
                derived &= derived - 1;
                if (derived != 0) try w.writeByte(',');
            }
            try w.writeByte(']');
        }
        try w.writeByte(']');
    }
    // Every defined type some SELECT admits, which includes all of IfcValue.
    try w.writeAll("},\"wrappers\":{");
    var first = true;
    for (table.select_alternatives) |alternative| {
        const kind = table.node(alternative.type_id).kind;
        if (kind == .entity) continue;
        try w.print("{s}\"{s}\":\"{s}\"", .{ if (first) "" else ",", std.mem.sliceTo(table.select_names[alternative.name_offset..], 0), category(kind) });
        first = false;
    }
    try w.writeAll("},\"enums\":{");
    const registry = schema.enumerationRegistry();
    for (registry.entries, 0..) |entry, i| {
        try w.print("{s}\"{s}\":[", .{ if (i == 0) "" else ",", registry.name(entry) });
        const node = table.node(entry.node);
        for (0..@TypeOf(table).enumCount(node)) |n| try w.print("{s}\"{s}\"", .{ if (n == 0) "" else ",", table.enumLiteral(node, n) });
        try w.writeAll("]");
    }
    try w.writeAll("}}");
}

/// The model's schema as JSON: entities with their own attributes, the
/// categories of defined types, and enumeration literals. Empty when the model
/// has no known schema. The caller releases the span with
/// slopifc_wasm_report_free.
pub export fn slopifc_wasm_edit_schema(handle: u32, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid schema output")) |status| return status;
    out.* = .{};
    const model = models.resolve(handle) orelse return mem.fail(.invalid_handle, "unknown model handle", .{});
    const schema = model.schema.bound orelse return types.ok;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        var json: std.Io.Writer.Allocating = .init(mem.abi_allocator);
        defer json.deinit();
        write(schema, &json.writer) catch {
            if (attempt == 0 and model.reclaimReferenceIndexForOom()) continue;
            return mem.outOfMemory();
        };
        out.* = types.Span.of(json.toOwnedSlice() catch {
            if (attempt == 0 and model.reclaimReferenceIndexForOom()) continue;
            return mem.outOfMemory();
        });
        return types.ok;
    }
}
