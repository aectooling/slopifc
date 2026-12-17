//! Lossless, owned JSON wire format shared by every semantic binding.
const std = @import("std");
const q = @import("queries.zig");
const Error = std.Io.Writer.Error;

pub fn write(writer: *std.Io.Writer, batch: *const q.Batch) Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try field(&json, "format_version", @as(u32, 1));
    try json.objectField("products");
    try json.beginArray();
    for (batch.products) |product| {
        try json.beginObject();
        try field(&json, "express_id", Decimal{ .value = product.express_id });
        try field(&json, "status", product.status);
        try json.objectField("project");
        try json.beginObject();
        try field(&json, "status", product.project.status);
        try optionalId(&json, "express_id", product.project.express_id);
        try json.endObject();
        try json.objectField("assignments");
        try json.beginArray();
        for (product.assignments) |assignment| {
            try json.beginObject();
            try field(&json, "kind", assignment.kind);
            try field(&json, "origin", assignment.origin);
            try field(&json, "owner_id", Decimal{ .value = assignment.owner_id });
            try optionalId(&json, "relationship_id", assignment.relationship_id);
            try optionalId(&json, "type_relationship_id", assignment.type_relationship_id);
            try json.objectField("definition");
            try writeNode(&json, assignment.definition);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("project_units");
    try json.beginArray();
    for (batch.project_units) |units| {
        try json.beginObject();
        try field(&json, "project_id", Decimal{ .value = units.project_id });
        try json.objectField("assignment");
        try writeNode(&json, units.assignment);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

pub fn owned(allocator: std.mem.Allocator, batch: *const q.Batch) std.mem.Allocator.Error![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    write(&output.writer, batch) catch return error.OutOfMemory;
    return output.toOwnedSliceSentinel(0);
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) Error!void {
    try json.objectField(name);
    try json.write(value);
}
const Decimal = struct {
    value: u64,
    pub fn jsonStringify(self: Decimal, json: *std.json.Stringify) Error!void {
        try json.print("\"{d}\"", .{self.value});
    }
};
fn optionalId(json: *std.json.Stringify, name: []const u8, value: ?u64) Error!void {
    try field(json, name, if (value) |id| @as(?Decimal, .{ .value = id }) else null);
}
fn writeNode(json: *std.json.Stringify, node: q.Node) Error!void {
    try json.beginObject();
    try field(json, "express_id", Decimal{ .value = node.express_id });
    try field(json, "type_name", node.type_name);
    try field(json, "status", node.status);
    try json.objectField("attributes");
    try json.beginArray();
    for (node.attributes) |attribute| {
        try json.beginObject();
        try field(json, "name", attribute.name);
        try json.objectField("value");
        if (attribute.value) |value| try writeValue(json, value) else try json.write(null);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("children");
    try json.beginArray();
    for (node.children) |child| {
        try json.beginObject();
        try field(json, "attribute", child.attribute);
        try json.objectField("node");
        try writeNode(json, child.node);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}
pub fn writeValue(json: *std.json.Stringify, value: q.Value) Error!void {
    try json.beginObject();
    try field(json, "kind", switch (value) {
        .ref_ => "reference",
        .enum_ => "enumeration",
        .typed_wrapper => "typed",
        else => @tagName(value),
    });
    switch (value) {
        .omitted, .derived => {},
        .integer => |integer| {
            try json.objectField("value");
            try json.print("\"{d}\"", .{integer});
        },
        .real => |real| {
            if (std.math.isFinite(real)) {
                try field(json, "value", real);
            } else try field(json, "value", if (std.math.isNan(real)) "NaN" else if (real < 0) "-Infinity" else "Infinity");
        },
        .string => |text| {
            // Permissive opening may retain legacy/non-UTF8 bytes. Do not guess
            // a code page or replace data with U+FFFD in the convenience API.
            if (std.unicode.utf8ValidateSlice(text)) try field(json, "value", text) else try field(json, "bytes_hex", Hex{ .bytes = text });
        },
        .enum_ => |text| try field(json, "value", text),
        .ref_ => |id| try field(json, "value", Decimal{ .value = id }),
        .binary => |binary| {
            try field(json, "bytes_hex", Hex{ .bytes = binary.data });
            try field(json, "bit_length", Decimal{ .value = binary.bit_length });
        },
        .list, .typed_wrapper => {
            const children = switch (value) {
                .list => |items| items,
                .typed_wrapper => |wrapper| blk: {
                    try field(json, "name", wrapper.name);
                    break :blk wrapper.inner;
                },
                else => unreachable,
            };
            try json.objectField("values");
            try json.beginArray();
            for (children) |child| try writeValue(json, child.value);
            try json.endArray();
        },
    }
    try json.endObject();
}
const Hex = struct {
    bytes: []const u8,
    pub fn jsonStringify(self: Hex, json: *std.json.Stringify) Error!void {
        const digits = "0123456789abcdef";
        try json.beginWriteRaw();
        try json.writer.writeByte('"');
        for (self.bytes) |byte| try json.writer.writeAll(&.{ digits[byte >> 4], digits[byte & 15] });
        try json.writer.writeByte('"');
        json.endWriteRaw();
    }
};
