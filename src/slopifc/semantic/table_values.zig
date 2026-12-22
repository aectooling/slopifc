//! Values, names and text shared by the property and column tables. Rows have a
//! fixed size and refer to each other by index, so any language can read a
//! finished table in place. Nothing in one borrows the file.
const std = @import("std");
const reader = @import("reader.zig");
const ArgumentValue = @import("../parser/entity_instance.zig").ArgumentValue;

/// An absent index.
pub const none: u32 = std.math.maxInt(u32);
pub const Error = std.mem.Allocator.Error || error{ResourceLimit};
/// Polled at least every 1024 rows while a table is built.
pub const Poll = ?@import("../parser/record_store.zig").RecordStore.Cancellation;

/// A range of the text pool. Equal text always has the equal range, so one
/// lookup turns a search by name into an integer comparison.
pub const Text = extern struct { offset: u32 = 0, len: u32 = 0 };

/// `binary.ValueKind`, plus `missing`: the record has no such attribute, or
/// its value could not be read.
pub const Kind = enum(u32) { omitted, derived, integer, real, string, string_bytes, enumeration, reference, binary, list, typed, missing };

/// Payload by kind: integer i64 or real f64 bits, a referenced Express ID, a
/// binary's bit length, or for list and typed the first item (low 32 bits) and
/// item count (high 32 bits) in the same value array. `text` holds a string, an
/// enumeration without its dots, or a binary's bytes. `measure` is the symbol
/// of the type name written around the value, such as IFCLENGTHMEASURE. Only a
/// wrapper that holds something other than one plain value stays a `typed` row.
pub const Value = extern struct {
    payload: u64 = 0,
    text: Text = .{},
    measure: u32 = none,
    kind: Kind = .missing,
};

pub const Data = struct {
    allocator: std.mem.Allocator,
    values: std.ArrayList(Value) = .empty,
    /// Schema names (entity types and measures), once each.
    symbols: std.ArrayList(Text) = .empty,
    /// UTF-8, except where a permissively opened file held other bytes.
    text: std.ArrayList(u8) = .empty,
    /// Items left out because the file is malformed there.
    skipped: u64 = 0,

    pub fn deinit(self: *Data) void {
        self.values.deinit(self.allocator);
        self.symbols.deinit(self.allocator);
        self.text.deinit(self.allocator);
    }
};

pub fn index(n: usize) error{ResourceLimit}!u32 {
    return if (n >= none) error.ResourceLimit else @intCast(n);
}

/// Fills a `Data`. Only its lookup tables and scratch memory are released by
/// `deinit`; the data goes to the finished table.
pub const Writer = struct {
    data: Data,
    /// Every pooled text, with its symbol index if it also is a symbol.
    pool: Pool = .empty,
    scratch: std.heap.ArenaAllocator,

    const Pool = std.HashMapUnmanaged(Text, u32, PoolContext, std.hash_map.default_max_load_percentage);
    const PoolContext = struct {
        bytes: []const u8,
        pub fn hash(self: PoolContext, key: Text) u64 {
            return std.hash.Wyhash.hash(0, self.bytes[key.offset..][0..key.len]);
        }
        pub fn eql(_: PoolContext, left: Text, right: Text) bool {
            return left.offset == right.offset and left.len == right.len;
        }
    };
    const Lookup = struct {
        bytes: []const u8,
        pub fn hash(_: Lookup, key: []const u8) u64 {
            return std.hash.Wyhash.hash(0, key);
        }
        pub fn eql(self: Lookup, left: []const u8, right: Text) bool {
            return std.mem.eql(u8, left, self.bytes[right.offset..][0..right.len]);
        }
    };

    pub fn init(allocator: std.mem.Allocator) Writer {
        return .{ .data = .{ .allocator = allocator }, .scratch = .init(allocator) };
    }
    pub fn deinit(self: *Writer) void {
        self.pool.deinit(self.data.allocator);
        self.scratch.deinit();
    }

    fn entry(self: *Writer, bytes: []const u8) Error!Pool.Entry {
        const data = &self.data;
        const found = try self.pool.getOrPutContextAdapted(data.allocator, bytes, Lookup{ .bytes = data.text.items }, .{ .bytes = data.text.items });
        if (!found.found_existing) {
            errdefer self.pool.removeByPtr(found.key_ptr);
            const offset = try index(data.text.items.len);
            _ = try index(data.text.items.len + bytes.len);
            try data.text.appendSlice(data.allocator, bytes);
            found.key_ptr.* = .{ .offset = offset, .len = @intCast(bytes.len) };
            found.value_ptr.* = none;
        }
        return .{ .key_ptr = found.key_ptr, .value_ptr = found.value_ptr };
    }
    pub fn text(self: *Writer, bytes: []const u8) Error!Text {
        if (bytes.len == 0) return .{};
        return (try self.entry(bytes)).key_ptr.*;
    }
    pub fn symbol(self: *Writer, name: []const u8) Error!u32 {
        const found = try self.entry(name);
        if (found.value_ptr.* == none) {
            const symbols = &self.data.symbols;
            try symbols.append(self.data.allocator, found.key_ptr.*);
            found.value_ptr.* = try index(symbols.items.len - 1);
        }
        return found.value_ptr.*;
    }

    /// The decoded value, valid until the next call; null if it is malformed.
    pub fn decode(self: *Writer, value: reader.Value) error{OutOfMemory}!?ArgumentValue {
        switch (value) {
            .eager => |eager| return eager,
            .raw => {
                _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
                return value.copy(self.scratch.allocator(), 0) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
            },
        }
    }
    /// A string or enumeration attribute; empty for anything else.
    pub fn attributeText(self: *Writer, value: ?reader.Value) Error!Text {
        const decoded = try self.decode(value orelse return .{}) orelse return .{};
        return switch (decoded) {
            .string => |bytes| self.text(bytes),
            .enum_ => |bytes| self.text(std.mem.trim(u8, bytes, ".")),
            else => .{},
        };
    }

    /// Reserve `count` consecutive rows, to be filled by `set`.
    pub fn reserve(self: *Writer, count: usize) Error!u32 {
        const values = &self.data.values;
        const first = try index(values.items.len);
        _ = try index(std.math.add(usize, first, count) catch return error.ResourceLimit);
        try values.appendNTimes(self.data.allocator, .{}, count);
        return first;
    }
    /// Null is an attribute the record lacks, which its type says it has.
    pub fn set(self: *Writer, slot: u32, value: ?reader.Value) Error!void {
        const decoded = (if (value) |present| try self.decode(present) else null) orelse {
            self.data.skipped += 1;
            return;
        };
        try self.fill(slot, decoded);
    }
    fn fill(self: *Writer, slot: u32, value: ArgumentValue) Error!void {
        const out: Value = switch (value) {
            .omitted => .{ .kind = .omitted },
            .derived => .{ .kind = .derived },
            .integer => |integer| .{ .kind = .integer, .payload = @bitCast(integer) },
            .real => |real| .{ .kind = .real, .payload = @bitCast(real) },
            .string => |bytes| .{ .kind = if (std.unicode.utf8ValidateSlice(bytes)) .string else .string_bytes, .text = try self.text(bytes) },
            .enum_ => |bytes| .{ .kind = .enumeration, .text = try self.text(std.mem.trim(u8, bytes, ".")) },
            .ref_ => |id| .{ .kind = .reference, .payload = id },
            .binary => |binary| .{ .kind = .binary, .payload = binary.bit_length, .text = try self.text(binary.data) },
            .list => |items| .{ .kind = .list, .payload = try self.fillItems(items) },
            .typed_wrapper => |wrapper| typed: {
                const measure = try self.symbol(wrapper.name);
                if (wrapper.inner.len == 1 and wrapper.inner[0].value != .typed_wrapper) {
                    try self.fill(slot, wrapper.inner[0].value);
                    self.data.values.items[slot].measure = measure;
                    return;
                }
                break :typed .{ .kind = .typed, .payload = try self.fillItems(wrapper.inner), .measure = measure };
            },
        };
        self.data.values.items[slot] = out;
    }
    // The parser bounds how deep values nest, and with it this recursion.
    fn fillItems(self: *Writer, items: []const @import("../parser/entity_instance.zig").Argument) Error!u64 {
        const first = try self.reserve(items.len);
        for (items, first..) |item, slot| try self.fill(@intCast(slot), item.value);
        return first | (@as(u64, items.len) << 32);
    }

    /// Drop unused capacity and hand the data over.
    pub fn finish(self: *Writer) Data {
        var data = self.data;
        self.data = .{ .allocator = data.allocator };
        data.values.shrinkAndFree(data.allocator, data.values.items.len);
        data.symbols.shrinkAndFree(data.allocator, data.symbols.items.len);
        data.text.shrinkAndFree(data.allocator, data.text.items.len);
        return data;
    }
};
