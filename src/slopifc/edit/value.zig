//! Host-independent values and v1 compact binary codec. No mutation ABI yet.
const std = @import("std");
const deps = @import("bim_host.zig").bim_dependencies;
const real = deps.real;
const validation = deps.validation;
pub const Binary = deps.Binary;
pub const Logical = enum(u8) { false_ = 0, true_ = 1, unknown = 2 };
pub const Tag = enum(u8) { omitted = 0, derived = 1, integer = 2, real32 = 3, real64 = 4, boolean = 5, logical = 6, string = 7, binary = 8, enumeration = 9, ref = 10, typed = 11, list = 12 };
pub const Value = union(Tag) {
    omitted,
    derived,
    integer: i64,
    real32: f32,
    real64: f64,
    boolean: bool,
    logical: Logical,
    string: []const u8,
    binary: Binary,
    enumeration: []const u8,
    ref: u64,
    typed: struct { name: []const u8, value: *const Value },
    list: []const Value,
};
/// Number of enclosing aggregate/typed containers; the entity tuple is excluded.
pub const max_depth = deps.max_aggregate_nesting;

pub fn identifier(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

pub fn validate(value: Value, depth: usize) anyerror!void {
    if (depth > max_depth or (depth == max_depth and (value == .list or value == .typed))) return error.NestingLimit;
    switch (value) {
        .real32 => |v| if (!std.math.isFinite(v)) return error.NonFiniteReal,
        .real64 => |v| if (!std.math.isFinite(v)) return error.NonFiniteReal,
        .string => |v| if (!std.unicode.utf8ValidateSlice(v)) return error.InvalidUtf8,
        .enumeration => |v| if (!identifier(v)) return error.InvalidIdentifier,
        .ref => |v| if (v == 0) return error.InvalidReference,
        .binary => |v| {
            const bytes = v.bit_length / 8 + @intFromBool(v.bit_length % 8 != 0);
            if (bytes != v.data.len) return error.InvalidBinary;
            if (v.bit_length % 8 != 0) {
                const pad: u3 = @intCast(8 - v.bit_length % 8);
                if ((v.data[v.data.len - 1] & ((@as(u8, 1) << pad) - 1)) != 0) return error.InvalidBinary;
            }
        },
        .typed => |v| {
            if (!identifier(v.name)) return error.InvalidIdentifier;
            try validate(v.value.*, depth + 1);
        },
        .list => |vs| for (vs) |v| try validate(v, depth + 1),
        else => {},
    }
}

/// Validation precedes all output, including nested non-finite numbers.
pub fn writeStep(value: Value, writer: *std.Io.Writer) !void {
    try validate(value, 0);
    try step(value, writer, null);
}
const Encoding = struct { table: *const validation.Table, expected: validation.Node };
/// Use alias-resolved schema nodes for lexical REALs, including SELECT payloads
/// and nested aggregate elements. Never round exact i64 payloads through f64.
pub fn writeStepWithType(value: Value, writer: *std.Io.Writer, table: validation.Table, expected: validation.Node) !void {
    try validate(value, 0);
    try step(value, writer, .{ .table = &table, .expected = expected });
}
fn initialStepCapacity(value: Value) usize {
    return switch (value) {
        .string => |s| std.math.add(usize, s.len, 2) catch 0,
        else => 0,
    };
}
pub fn stepAllocWithType(a: std.mem.Allocator, value: Value, table: validation.Table, expected: validation.Node) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(a, initialStepCapacity(value));
    defer out.deinit();
    writeStepWithType(value, &out.writer, table, expected) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}
pub fn stepAlloc(a: std.mem.Allocator, value: Value) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(a, initialStepCapacity(value));
    defer out.deinit();
    writeStep(value, &out.writer) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}
fn upper(writer: *std.Io.Writer, name: []const u8) !void {
    for (name) |c| try writer.writeByte(std.ascii.toUpper(c));
}
fn step(value: Value, w: *std.Io.Writer, encoding: ?Encoding) anyerror!void {
    switch (value) {
        .omitted => try w.writeByte('$'),
        .derived => try w.writeByte('*'),
        .integer => |v| {
            if (encoding) |context| {
                if (context.expected.kind == .number and context.expected.flags & validation.real_number != 0) {
                    var buf: [21]u8 = undefined;
                    return w.writeAll(real.encodeInteger(v, &buf));
                }
            }
            try w.print("{d}", .{v});
        },
        .real32 => |v| {
            var buf: [400]u8 = undefined;
            try w.writeAll(try real.encode(f32, v, &buf));
        },
        .real64 => |v| {
            var buf: [400]u8 = undefined;
            try w.writeAll(try real.encode(f64, v, &buf));
        },
        .boolean => |v| try w.writeAll(if (v) ".T." else ".F."),
        .logical => |v| try w.writeAll(switch (v) {
            .false_ => ".F.",
            .true_ => ".T.",
            .unknown => ".U.",
        }),
        .enumeration => |v| {
            try w.writeByte('.');
            try upper(w, v);
            try w.writeByte('.');
        },
        .ref => |v| try w.print("#{d}", .{v}),
        .binary => |v| try v.format(w),
        .string => |v| {
            try w.writeByte('\'');
            var plain = true;
            for (v) |c| {
                if (c < 32 or c > 126 or c == '\'' or c == '\\') {
                    plain = false;
                    break;
                }
            }
            if (plain) {
                try w.writeAll(v);
            } else {
                const Run = enum { plain_ascii, x2, x4 };
                var run: Run = .plain_ascii;
                var it = (try std.unicode.Utf8View.init(v)).iterator();
                while (it.nextCodepoint()) |cp| {
                    const next: Run = if (cp >= 32 and cp <= 126) .plain_ascii else if (cp <= 0xffff) .x2 else .x4;
                    if (next != run) {
                        if (run != .plain_ascii) try w.writeAll("\\X0\\");
                        if (next != .plain_ascii) try w.writeAll(if (next == .x2) "\\X2\\" else "\\X4\\");
                        run = next;
                    }
                    switch (run) {
                        .plain_ascii => {
                            try w.writeByte(@intCast(cp));
                            if (cp == '\'' or cp == '\\') try w.writeByte(@intCast(cp));
                        },
                        .x2 => try w.print("{X:0>4}", .{@as(u16, @intCast(cp))}),
                        .x4 => try w.print("{X:0>8}", .{@as(u32, cp)}),
                    }
                }
                if (run != .plain_ascii) try w.writeAll("\\X0\\");
            }
            try w.writeByte('\'');
        },
        .typed => |v| {
            try upper(w, v.name);
            try w.writeByte('(');
            const child: ?Encoding = if (encoding) |context| .{
                .table = context.table,
                .expected = context.table.node(if (context.expected.kind == .select) context.table.selectMember(context.expected, v.name) else null),
            } else null;
            try step(v.value.*, w, child);
            try w.writeByte(')');
        },
        .list => |vs| {
            const child: ?Encoding = if (encoding) |context| .{
                .table = context.table,
                .expected = context.table.node(switch (context.expected.kind) {
                    .list, .set, .array, .bag => context.expected.target,
                    else => null,
                }),
            } else null;
            try w.writeByte('(');
            for (vs, 0..) |v, i| {
                if (i != 0) try w.writeByte(',');
                try step(v, w, child);
            }
            try w.writeByte(')');
        },
    }
}
fn int(w: *std.Io.Writer, comptime T: type, v: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try w.writeAll(&buf);
}
fn blob(w: *std.Io.Writer, v: []const u8) !void {
    try int(w, u32, std.math.cast(u32, v.len) orelse return error.ValueTooLarge);
    try w.writeAll(v);
}
pub fn encode(a: std.mem.Allocator, value: Value) ![]u8 {
    try validate(value, 0);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    wire(value, &out.writer) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}
fn wire(v: Value, w: *std.Io.Writer) anyerror!void {
    try w.writeByte(@backingInt(v));
    switch (v) {
        .omitted, .derived => {},
        .integer => |x| try int(w, i64, x),
        .real32 => |x| try int(w, u32, @bitCast(x)),
        .real64 => |x| try int(w, u64, @bitCast(x)),
        .boolean => |x| try w.writeByte(@intFromBool(x)),
        .logical => |x| try w.writeByte(@backingInt(x)),
        .string, .enumeration => |x| try blob(w, x),
        .ref => |x| try int(w, u64, x),
        .binary => |x| {
            try int(w, u64, x.bit_length);
            try w.writeAll(x.data);
        },
        .typed => |x| {
            try blob(w, x.name);
            try wire(x.value.*, w);
        },
        .list => |xs| {
            try int(w, u32, std.math.cast(u32, xs.len) orelse return error.ValueTooLarge);
            for (xs) |x| try wire(x, w);
        },
    }
}
pub const Decoded = struct {
    arena: ?std.heap.ArenaAllocator,
    value: Value,
    pub fn deinit(self: *Decoded) void {
        if (self.arena) |*arena| arena.deinit();
    }
};
/// Owns the complete tree and byte payloads; rejects trailing bytes, framing
/// errors and excessive nesting, without running semantic value validation.
/// Callers must validate every leaf before serializing to STEP.
pub fn decodeUnchecked(a: std.mem.Allocator, input: []const u8) !Decoded {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = try arena.allocator().dupe(u8, input);
    var reader: Reader = .{ .input = owned, .a = arena.allocator() };
    const value = try reader.value(0);
    if (reader.pos != owned.len) return error.MalformedValue;
    return .{ .arena = arena, .value = value };
}
/// Owns the complete tree and byte payloads; rejects trailing bytes.
pub fn decode(a: std.mem.Allocator, input: []const u8) !Decoded {
    var decoded = try decodeUnchecked(a, input);
    errdefer decoded.deinit();
    try validate(decoded.value, 0);
    return decoded;
}
/// Zero-allocation scalar decode borrowing `input` for the duration of one call;
/// allocates an arena only for aggregate/typed values that require child storage.
pub fn decodeBorrowed(a: std.mem.Allocator, input: []const u8) !Decoded {
    if (input.len == 0) return error.MalformedValue;
    const tag = std.enums.fromInt(Tag, input[0]) orelse return error.MalformedValue;
    if (tag != .typed and tag != .list) {
        var reader: Reader = .{ .input = input, .a = a };
        const value = try reader.value(0);
        if (reader.pos != input.len) return error.MalformedValue;
        try validate(value, 0);
        return .{ .arena = null, .value = value };
    }
    return decode(a, input);
}
/// Entity argument tuple: u32 count followed by v1 values. The tuple itself
/// does not consume a value nesting level (unlike a tagged list value).
pub const DecodedAttributes = struct {
    arena: std.heap.ArenaAllocator,
    attributes: []const Value,
    pub fn deinit(self: *DecodedAttributes) void {
        self.arena.deinit();
    }
};
pub fn decodeAttributesInto(a: std.mem.Allocator, input: []const u8) ![]const Value {
    var reader: Reader = .{ .input = input, .a = a };
    const count = try reader.number(u32);
    if (count > input.len - reader.pos) return error.MalformedValue;
    const attributes = try a.alloc(Value, count);
    for (attributes) |*attribute| {
        attribute.* = try reader.value(0);
        try validate(attribute.*, 0);
    }
    if (reader.pos != input.len) return error.MalformedValue;
    return attributes;
}
pub fn decodeAttributes(a: std.mem.Allocator, input: []const u8) !DecodedAttributes {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = try arena.allocator().dupe(u8, input);
    const attributes = try decodeAttributesInto(arena.allocator(), owned);
    return .{ .arena = arena, .attributes = attributes };
}
const Reader = struct {
    input: []const u8,
    pos: usize = 0,
    a: std.mem.Allocator,
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.input.len - self.pos) return error.MalformedValue;
        const result = self.input[self.pos..][0..n];
        self.pos += n;
        return result;
    }
    fn number(self: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    fn bytes(self: *Reader) ![]const u8 {
        return self.take(try self.number(u32));
    }
    fn value(self: *Reader, depth: usize) anyerror!Value {
        if (depth > max_depth) return error.NestingLimit;
        const tag = std.enums.fromInt(Tag, try self.number(u8)) orelse return error.MalformedValue;
        // Count a container when entering it, even when it has no children.
        if (depth == max_depth and (tag == .list or tag == .typed)) return error.NestingLimit;
        return switch (tag) {
            .omitted => .omitted,
            .derived => .derived,
            .integer => .{ .integer = try self.number(i64) },
            .real32 => .{ .real32 = @bitCast(try self.number(u32)) },
            .real64 => .{ .real64 = @bitCast(try self.number(u64)) },
            .boolean => blk: {
                const x = try self.number(u8);
                if (x > 1) return error.MalformedValue;
                break :blk .{ .boolean = x == 1 };
            },
            .logical => .{ .logical = std.enums.fromInt(Logical, try self.number(u8)) orelse return error.MalformedValue },
            .string => .{ .string = try self.bytes() },
            .enumeration => .{ .enumeration = try self.bytes() },
            .ref => .{ .ref = try self.number(u64) },
            .binary => blk: {
                const bits = try self.number(u64);
                const n = std.math.cast(usize, bits / 8 + @intFromBool(bits % 8 != 0)) orelse return error.MalformedValue;
                break :blk .{ .binary = .{ .data = try self.take(n), .bit_length = bits } };
            },
            .typed => blk: {
                const name = try self.bytes();
                const child = try self.a.create(Value);
                child.* = try self.value(depth + 1);
                break :blk .{ .typed = .{ .name = name, .value = child } };
            },
            .list => blk: {
                const n = try self.number(u32);
                if (n > self.input.len - self.pos) return error.MalformedValue;
                const vs = try self.a.alloc(Value, n);
                for (vs) |*v| v.* = try self.value(depth + 1);
                break :blk .{ .list = vs };
            },
        };
    }
};
