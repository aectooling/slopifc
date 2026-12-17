//! Compact binary semantic batch (format 1): the same data as the semantic
//! JSON v1 batch for bindings that decode records directly. Little-endian.
//! One deduplicated byte-string table holds every name, type name, enumeration,
//! string and binary payload once per batch. Layout, in order:
//!
//!   Header (48 bytes), then fixed-size record tables in this order:
//!   products (32), assignments (32), project_units (16), nodes (32),
//!   values (16), attributes (8), children (8), string offsets
//!   (u32 x (strings + 1)), string bytes.
//!
//! Record indices are u32; `none` (0xFFFFFFFF) marks an absent value. A node's
//! attributes, children and a list's or typed wrapper's items are contiguous.
const std = @import("std");
const q = @import("queries.zig");

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
}

pub const format_version: u32 = 1;
pub const none: u32 = std.math.maxInt(u32);
pub const Error = std.mem.Allocator.Error || error{ ResourceLimit, Cancelled };

/// Value payloads by kind: integer i64 and real f64 bits in `payload`;
/// string, string_bytes (invalid UTF-8) and enumeration text in `text`;
/// reference ID in `payload`; binary bytes in `text` with the bit length in
/// `payload`; list and typed items at `payload` low 32 bits (first) and high
/// 32 bits (count), with the typed wrapper's name in `text`.
pub const ValueKind = enum(u8) { omitted, derived, integer, real, string, string_bytes, enumeration, reference, binary, list, typed };

pub const Header = extern struct {
    magic: [4]u8 = "SLSB".*,
    version: u32 = format_version,
    products: u32 = 0,
    assignments: u32 = 0,
    project_units: u32 = 0,
    nodes: u32 = 0,
    values: u32 = 0,
    attributes: u32 = 0,
    children: u32 = 0,
    strings: u32 = 0,
    string_bytes: u32 = 0,
    reserved: u32 = 0,
};
/// `status` and `project_status` are `q.Status` ordinals.
pub const Product = extern struct {
    express_id: u64,
    project_id: u64,
    assignment_first: u32,
    assignment_count: u32,
    status: u8,
    project_status: u8,
    has_project: u8,
    reserved: [5]u8 = @splat(0),
};
/// `kind` and `origin` are `q.Kind` and `q.Origin` ordinals. Flags: bit 0
/// relationship_id present, bit 1 type_relationship_id present.
pub const Assignment = extern struct {
    owner_id: u64,
    relationship_id: u64,
    type_relationship_id: u64,
    definition: u32,
    kind: u8,
    origin: u8,
    flags: u8,
    reserved: u8 = 0,
};
pub const ProjectUnits = extern struct { project_id: u64, assignment: u32, reserved: u32 = 0 };
pub const Node = extern struct {
    express_id: u64,
    type_name: u32,
    attribute_first: u32,
    attribute_count: u32,
    child_first: u32,
    child_count: u32,
    status: u8,
    reserved: [3]u8 = @splat(0),
};
pub const Value = extern struct { payload: u64, text: u32, kind: ValueKind, reserved: [3]u8 = @splat(0) };
pub const Attribute = extern struct { name: u32, value: u32 };
pub const Child = extern struct { attribute: u32, node: u32 };

comptime {
    for (.{ .{ Header, 48 }, .{ Product, 32 }, .{ Assignment, 32 }, .{ ProjectUnits, 16 }, .{ Node, 32 }, .{ Value, 16 }, .{ Attribute, 8 }, .{ Child, 8 } }) |entry| {
        std.debug.assert(@sizeOf(entry[0]) == entry[1]);
    }
}

/// Polled between products; null never cancels.
pub const Poll = ?@import("../parser/record_store.zig").RecordStore.Cancellation;

/// The encoded batch, allocated with `allocator`.
pub fn owned(allocator: std.mem.Allocator, batch: *const q.Batch, poll: Poll) Error![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    var writer: Writer = .{ .a = scratch.allocator() };
    for (batch.products) |product| {
        if (poll) |token| try token.check();
        try writer.product(product);
    }
    for (batch.project_units) |units| {
        try writer.project_units.append(writer.a, .{ .project_id = units.project_id, .assignment = try writer.node(units.assignment) });
    }
    return writer.finish(allocator);
}

fn count(n: usize) error{ResourceLimit}!u32 {
    return if (n >= none) error.ResourceLimit else @intCast(n);
}

const Writer = struct {
    a: std.mem.Allocator,
    products: std.ArrayList(Product) = .empty,
    assignments: std.ArrayList(Assignment) = .empty,
    project_units: std.ArrayList(ProjectUnits) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    values: std.ArrayList(Value) = .empty,
    attributes: std.ArrayList(Attribute) = .empty,
    children: std.ArrayList(Child) = .empty,
    offsets: std.ArrayList(u32) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    strings: std.StringHashMapUnmanaged(u32) = .empty,

    fn string(self: *Writer, text: []const u8) Error!u32 {
        const entry = try self.strings.getOrPut(self.a, text);
        if (!entry.found_existing) {
            if (self.offsets.items.len == 0) try self.offsets.append(self.a, 0);
            entry.value_ptr.* = try count(self.offsets.items.len - 1);
            try self.bytes.appendSlice(self.a, text);
            try self.offsets.append(self.a, try count(self.bytes.items.len));
        }
        return entry.value_ptr.*;
    }

    fn product(self: *Writer, value: q.Product) Error!void {
        const first = try count(self.assignments.items.len);
        try self.assignments.ensureUnusedCapacity(self.a, value.assignments.len);
        for (value.assignments) |assignment| {
            const flags = @as(u8, @intFromBool(assignment.relationship_id != null)) | (@as(u8, @intFromBool(assignment.type_relationship_id != null)) << 1);
            self.assignments.appendAssumeCapacity(.{
                .owner_id = assignment.owner_id,
                .relationship_id = assignment.relationship_id orelse 0,
                .type_relationship_id = assignment.type_relationship_id orelse 0,
                .definition = none,
                .kind = @backingInt(assignment.kind),
                .origin = @backingInt(assignment.origin),
                .flags = flags,
            });
        }
        for (value.assignments, first..) |assignment, index| self.assignments.items[index].definition = try self.node(assignment.definition);
        try self.products.append(self.a, .{
            .express_id = value.express_id,
            .project_id = value.project.express_id orelse 0,
            .assignment_first = first,
            .assignment_count = try count(value.assignments.len),
            .status = @backingInt(value.status),
            .project_status = @backingInt(value.project.status),
            .has_project = @intFromBool(value.project.express_id != null),
        });
    }

    fn node(self: *Writer, value: q.Node) Error!u32 {
        const index = try count(self.nodes.items.len);
        const attribute_first = try count(self.attributes.items.len);
        const child_first = try count(self.children.items.len);
        try self.nodes.append(self.a, .{
            .express_id = value.express_id,
            .type_name = try self.string(value.type_name),
            .attribute_first = attribute_first,
            .attribute_count = try count(value.attributes.len),
            .child_first = child_first,
            .child_count = try count(value.children.len),
            .status = @backingInt(value.status),
        });
        // Reserve each contiguous range before nested writes append past it.
        try self.attributes.appendNTimes(self.a, .{ .name = none, .value = none }, value.attributes.len);
        try self.children.appendNTimes(self.a, .{ .attribute = none, .node = none }, value.children.len);
        for (value.attributes, attribute_first..) |attribute, slot| {
            const name = try self.string(attribute.name);
            const item = if (attribute.value) |v| try self.valueAt(v) else none;
            self.attributes.items[slot] = .{ .name = name, .value = item };
        }
        for (value.children, child_first..) |child, slot| {
            const attribute = try self.string(child.attribute);
            const target = try self.node(child.node);
            self.children.items[slot] = .{ .attribute = attribute, .node = target };
        }
        return index;
    }

    fn valueAt(self: *Writer, value: q.Value) Error!u32 {
        const index = try count(self.values.items.len);
        try self.values.append(self.a, undefined);
        try self.fill(index, value);
        return index;
    }

    fn fill(self: *Writer, index: u32, value: q.Value) Error!void {
        const encoded: Value = switch (value) {
            .omitted => .{ .kind = .omitted, .payload = 0, .text = none },
            .derived => .{ .kind = .derived, .payload = 0, .text = none },
            .integer => |integer| .{ .kind = .integer, .payload = @bitCast(integer), .text = none },
            .real => |real| .{ .kind = .real, .payload = @bitCast(real), .text = none },
            // Permissive opening may retain non-UTF-8 bytes; keep them raw.
            .string => |text| .{ .kind = if (std.unicode.utf8ValidateSlice(text)) .string else .string_bytes, .payload = 0, .text = try self.string(text) },
            .enum_ => |text| .{ .kind = .enumeration, .payload = 0, .text = try self.string(text) },
            .ref_ => |id| .{ .kind = .reference, .payload = id, .text = none },
            .binary => |binary| .{ .kind = .binary, .payload = binary.bit_length, .text = try self.string(binary.data) },
            .list, .typed_wrapper => blk: {
                const items, const name = switch (value) {
                    .list => |items| .{ items, none },
                    .typed_wrapper => |wrapper| .{ wrapper.inner, try self.string(wrapper.name) },
                    else => unreachable,
                };
                const first = try count(self.values.items.len);
                try self.values.appendNTimes(self.a, undefined, items.len);
                for (items, first..) |item, slot| try self.fill(@intCast(slot), item.value);
                break :blk .{
                    .kind = if (value == .list) .list else .typed,
                    .payload = @as(u64, first) | (@as(u64, try count(items.len)) << 32),
                    .text = name,
                };
            },
        };
        self.values.items[index] = encoded;
    }

    fn finish(self: *Writer, allocator: std.mem.Allocator) Error![]u8 {
        if (self.offsets.items.len == 0) try self.offsets.append(self.a, 0);
        const header: Header = .{
            .products = try count(self.products.items.len),
            .assignments = try count(self.assignments.items.len),
            .project_units = try count(self.project_units.items.len),
            .nodes = try count(self.nodes.items.len),
            .values = try count(self.values.items.len),
            .attributes = try count(self.attributes.items.len),
            .children = try count(self.children.items.len),
            .strings = try count(self.offsets.items.len - 1),
            .string_bytes = try count(self.bytes.items.len),
        };
        const sections = .{
            std.mem.asBytes(&header),
            std.mem.sliceAsBytes(self.products.items),
            std.mem.sliceAsBytes(self.assignments.items),
            std.mem.sliceAsBytes(self.project_units.items),
            std.mem.sliceAsBytes(self.nodes.items),
            std.mem.sliceAsBytes(self.values.items),
            std.mem.sliceAsBytes(self.attributes.items),
            std.mem.sliceAsBytes(self.children.items),
            std.mem.sliceAsBytes(self.offsets.items),
            self.bytes.items,
        };
        var total: usize = 0;
        inline for (sections) |section| total = std.math.add(usize, total, section.len) catch return error.ResourceLimit;
        if (total > std.math.maxInt(u32)) return error.ResourceLimit;
        const out = try allocator.alloc(u8, total);
        var at: usize = 0;
        inline for (sections) |section| {
            @memcpy(out[at..][0..section.len], section);
            at += section.len;
        }
        return out;
    }
};

// ---------------------------------------------------------------- tests

/// Test-only decoder back to a `q.Batch`, so the JSON writer can prove the
/// binary form carries every field the JSON v1 batch does.
fn decode(allocator: std.mem.Allocator, data: []const u8) !q.Batch {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const header = std.mem.bytesToValue(Header, data[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.magic, "SLSB") or header.version != format_version) return error.InvalidFormat;
    var at: usize = @sizeOf(Header);
    const Tables = struct {
        fn take(comptime T: type, bytes: []const u8, offset: *usize, n: u32) ![]align(1) const T {
            const size = @as(usize, n) * @sizeOf(T);
            if (bytes.len - offset.* < size) return error.InvalidFormat;
            defer offset.* += size;
            return std.mem.bytesAsSlice(T, bytes[offset.*..][0..size]);
        }
    };
    const products = try Tables.take(Product, data, &at, header.products);
    const assignments = try Tables.take(Assignment, data, &at, header.assignments);
    const units = try Tables.take(ProjectUnits, data, &at, header.project_units);
    const nodes = try Tables.take(Node, data, &at, header.nodes);
    const values = try Tables.take(Value, data, &at, header.values);
    const attributes = try Tables.take(Attribute, data, &at, header.attributes);
    const children = try Tables.take(Child, data, &at, header.children);
    const offsets = try Tables.take(u32, data, &at, header.strings + 1);
    const bytes = data[at..];
    if (bytes.len != header.string_bytes) return error.InvalidFormat;
    const D = struct {
        a: std.mem.Allocator,
        nodes: []align(1) const Node,
        values: []align(1) const Value,
        attributes: []align(1) const Attribute,
        children: []align(1) const Child,
        offsets: []align(1) const u32,
        bytes: []const u8,
        fn text(d: @This(), i: u32) []const u8 {
            return d.bytes[d.offsets[i]..d.offsets[i + 1]];
        }
        fn value(d: @This(), i: u32) !q.Value {
            const v = d.values[i];
            const first: u32 = @truncate(v.payload);
            const n: u32 = @intCast(v.payload >> 32);
            return switch (v.kind) {
                .omitted => .omitted,
                .derived => .derived,
                .integer => .{ .integer = @bitCast(v.payload) },
                .real => .{ .real = @bitCast(v.payload) },
                .string, .string_bytes => .{ .string = d.text(v.text) },
                .enumeration => .{ .enum_ = d.text(v.text) },
                .reference => .{ .ref_ = v.payload },
                .binary => .{ .binary = .{ .data = d.text(v.text), .bit_length = v.payload } },
                .list, .typed => blk: {
                    const items = try d.a.alloc(@import("../parser/entity_instance.zig").Argument, n);
                    for (items, first..) |*item, slot| item.* = .{ .value = try d.value(@intCast(slot)) };
                    break :blk if (v.kind == .list) .{ .list = items } else .{ .typed_wrapper = .{ .name = d.text(v.text), .inner = items } };
                },
            };
        }
        fn node(d: @This(), i: u32) !q.Node {
            const n = d.nodes[i];
            const fields = try d.a.alloc(q.Attribute, n.attribute_count);
            for (fields, d.attributes[n.attribute_first..][0..n.attribute_count]) |*field, raw| {
                field.* = .{ .name = d.text(raw.name), .value = if (raw.value == none) null else try d.value(raw.value) };
            }
            const kids = try d.a.alloc(q.Child, n.child_count);
            for (kids, d.children[n.child_first..][0..n.child_count]) |*kid, raw| kid.* = .{ .attribute = d.text(raw.attribute), .node = try d.node(raw.node) };
            return .{ .express_id = n.express_id, .type_name = d.text(n.type_name), .status = @fromBackingInt(@intCast(n.status)), .attributes = fields, .children = kids };
        }
    };
    const d: D = .{ .a = a, .nodes = nodes, .values = values, .attributes = attributes, .children = children, .offsets = offsets, .bytes = bytes };
    const out_products = try a.alloc(q.Product, products.len);
    for (out_products, products) |*out, raw| {
        const owned_assignments = try a.alloc(q.Assignment, raw.assignment_count);
        for (owned_assignments, assignments[raw.assignment_first..][0..raw.assignment_count]) |*assignment, r| assignment.* = .{
            .kind = @fromBackingInt(@intCast(r.kind)),
            .origin = @fromBackingInt(@intCast(r.origin)),
            .owner_id = r.owner_id,
            .relationship_id = if (r.flags & 1 != 0) r.relationship_id else null,
            .type_relationship_id = if (r.flags & 2 != 0) r.type_relationship_id else null,
            .definition = try d.node(r.definition),
        };
        out.* = .{
            .express_id = raw.express_id,
            .status = @fromBackingInt(@intCast(raw.status)),
            .project = .{ .status = @fromBackingInt(@intCast(raw.project_status)), .express_id = if (raw.has_project != 0) raw.project_id else null },
            .assignments = owned_assignments,
        };
    }
    const out_units = try a.alloc(q.ProjectUnits, units.len);
    for (out_units, units) |*out, raw| out.* = .{ .project_id = raw.project_id, .assignment = try d.node(raw.assignment) };
    return .{ .arena = arena, .products = out_products, .project_units = out_units };
}

test "semantic binary batch round-trips to the identical JSON v1 batch" {
    const parser = @import("../parser/parser.zig");
    const json = @import("json.zig");
    const source = @embedFile("../testing/semantic.ifc.txt");
    var file = try parser.parseBytes(std.testing.allocator, source, "semantic.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(std.testing.allocator, &file);
    defer context.deinit();
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(std.testing.allocator);
    for (0..file.instanceCount()) |row| try ids.append(std.testing.allocator, file.instanceAt(row).id);
    try ids.appendSlice(std.testing.allocator, &.{ 999_999, std.math.maxInt(u64) });
    for ([_]bool{ true, false }) |include_type| {
        var batch = try context.query(std.testing.allocator, ids.items, .{ .include_type = include_type });
        defer batch.deinit();
        const expected = try json.owned(std.testing.allocator, &batch);
        defer std.testing.allocator.free(expected);
        const encoded = try owned(std.testing.allocator, &batch, null);
        defer std.testing.allocator.free(encoded);
        var decoded = try decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        const actual = try json.owned(std.testing.allocator, &decoded);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        // Every string is stored once, and the table is smaller than its uses.
        const header = std.mem.bytesToValue(Header, encoded[0..@sizeOf(Header)]);
        const tail = encoded.len - header.string_bytes - (@as(usize, header.strings) + 1) * 4;
        const offsets = std.mem.bytesAsSlice(u32, encoded[tail..][0 .. (@as(usize, header.strings) + 1) * 4]);
        const bytes = encoded[encoded.len - header.string_bytes ..];
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(std.testing.allocator);
        for (0..header.strings) |i| {
            const entry = try seen.getOrPut(std.testing.allocator, bytes[offsets[i]..offsets[i + 1]]);
            try std.testing.expect(!entry.found_existing);
        }
        try std.testing.expect(header.strings < header.attributes + header.nodes);
    }
}

test "semantic binary batch: empty batch, invalid UTF-8 and binary payloads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const a = arena.allocator();
    const Argument = @import("../parser/entity_instance.zig").Argument;
    const items = try a.dupe(Argument, &.{ .{ .value = .{ .string = "\xff\xfe" } }, .{ .value = .{ .binary = .{ .data = "\x0f", .bit_length = 4 } } }, .{ .value = .{ .real = -std.math.inf(f64) } } });
    const node: q.Node = .{ .express_id = 7, .type_name = "IFCPROPERTYLISTVALUE", .status = .partial, .attributes = try a.dupe(q.Attribute, &.{
        .{ .name = "ListValues", .value = .{ .list = items } },
        .{ .name = "Unit", .value = null },
        .{ .name = "Name", .value = .{ .typed_wrapper = .{ .name = "IFCLABEL", .inner = try a.dupe(Argument, &.{.{ .value = .{ .enum_ = "U" } }}) } } },
    }) };
    const assignment: q.Assignment = .{ .kind = .property_set, .origin = .type, .owner_id = 3, .relationship_id = null, .type_relationship_id = 9, .definition = node };
    var batch: q.Batch = .{ .arena = arena, .products = try a.dupe(q.Product, &.{.{ .express_id = 1, .assignments = try a.dupe(q.Assignment, &.{assignment}) }}), .project_units = &.{} };
    defer batch.deinit();
    const json = @import("json.zig");
    const expected = try json.owned(std.testing.allocator, &batch);
    defer std.testing.allocator.free(expected);
    const encoded = try owned(std.testing.allocator, &batch, null);
    defer std.testing.allocator.free(encoded);
    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();
    const actual = try json.owned(std.testing.allocator, &decoded);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);

    var empty: q.Batch = .{ .arena = .init(std.testing.allocator), .products = &.{}, .project_units = &.{} };
    defer empty.deinit();
    const none_encoded = try owned(std.testing.allocator, &empty, null);
    defer std.testing.allocator.free(none_encoded);
    try std.testing.expectEqual(@as(usize, @sizeOf(Header) + 4), none_encoded.len);
}
