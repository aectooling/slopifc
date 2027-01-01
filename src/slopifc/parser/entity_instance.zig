//! A single IFC instance — late-bound argument tree.
//!
//! Owned by `IfcFile` (arena-backed). Schema codegen resolves types later.

const std = @import("std");
const Error = @import("error.zig").Error;
const Tokenizer_ = @import("step_tokenizer.zig");
const step_string = @import("step_string.zig");
const step_binary = @import("step_binary.zig");
const Tokenizer = Tokenizer_.Tokenizer;
pub const max_aggregate_nesting: usize = 64;

/// One of the basic IFC EXPRESS simple types, plus a List wrapper.
pub const ArgumentValue = union(enum) {
    omitted,
    /// The `*` derived/override marker (ISO 10303-21): the attribute value
    /// is derived rather than stored. Distinct from `omitted` ($, null).
    derived,
    integer: i64,
    real: f64,
    string: []const u8,
    enum_: []const u8,
    ref_: u64,
    binary: step_binary.Binary,
    list: []const Argument,
    /// EXPRESS TYPE wrapper, e.g. `IFCRATIOMEASURE(0.5)`.
    typed_wrapper: struct {
        name: []const u8,
        inner: []const Argument,
    },

    /// Return the numeric value, widening EXPRESS INTEGER values to `f64`.
    pub fn asReal(self: ArgumentValue) ?f64 {
        return switch (self) {
            .integer => |value| @floatFromInt(value),
            .real => |value| value,
            else => null,
        };
    }

    pub fn asRef(self: ArgumentValue) ?u64 {
        return switch (self) {
            .ref_ => |value| value,
            else => null,
        };
    }

    pub fn asString(self: ArgumentValue) ?[]const u8 {
        return switch (self) {
            .string => |value| value,
            else => null,
        };
    }

    pub fn asEnum(self: ArgumentValue) ?[]const u8 {
        return switch (self) {
            .enum_ => |value| value,
            else => null,
        };
    }

    pub fn asList(self: ArgumentValue) ?[]const Argument {
        return switch (self) {
            .list => |value| value,
            else => null,
        };
    }

    pub fn format(self: ArgumentValue, writer: *std.io.Writer) std.io.Writer.Error!void {
        switch (self) {
            .omitted => try writer.writeAll("$"),
            .derived => try writer.writeAll("*"),
            .integer => |i| try writer.print("{}", .{i}),
            .real => |r| try writer.print("{d}", .{r}),
            .string => |s| try writer.print("'{s}'", .{s}),
            .enum_ => |e| try writer.print("{s}", .{e}),
            .ref_ => |r| try writer.print("#{}", .{r}),
            .binary => |b| try b.format(writer),
            .list => |l| {
                try writer.writeByte('(');
                for (l, 0..) |arg, i| {
                    if (i != 0) try writer.writeByte(',');
                    try arg.value.format(writer);
                }
                try writer.writeByte(')');
            },
            .typed_wrapper => |w| {
                try writer.print("{s}(", .{w.name});
                for (w.inner, 0..) |arg, i| {
                    if (i != 0) try writer.writeByte(',');
                    try arg.value.format(writer);
                }
                try writer.writeByte(')');
            },
        }
    }
};

pub const Argument = struct {
    value: ArgumentValue,
};

/// A single IFC instance, late-bound.
pub const EntityInstance = struct {
    id: u64,
    type_name: []const u8,
    args: []const Argument,
    /// Verbatim argument tuple, or the complete parenthesized body of a
    /// complex entity instance, for round-trip.
    source: []const u8,

    /// Return an argument value without materializing typed SoA entities.
    pub fn valueAt(self: EntityInstance, index: usize) ?ArgumentValue {
        if (index >= self.args.len) return null;
        return self.args[index].value;
    }

    pub fn refIdAt(self: EntityInstance, index: usize) ?u64 {
        const value = self.valueAt(index) orelse return null;
        return value.asRef();
    }

    pub fn stringAt(self: EntityInstance, index: usize) ?[]const u8 {
        const value = self.valueAt(index) orelse return null;
        return value.asString();
    }

    pub fn enumAt(self: EntityInstance, index: usize) ?[]const u8 {
        const value = self.valueAt(index) orelse return null;
        return value.asEnum();
    }

    pub fn listAt(self: EntityInstance, index: usize) ?[]const Argument {
        const value = self.valueAt(index) orelse return null;
        return value.asList();
    }

    pub fn isType(self: EntityInstance, type_name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.type_name, type_name);
    }
};

/// Parse a complex entity instance after its first opening parenthesis. The
/// late-bound model validates each partial record but retains the complete
/// body verbatim with an empty type name.
/// `live` selects the live-loader instantiation, which inlines its marker
/// check so the eager parser's copy keeps a single call site.
pub fn parseComplexSource(tk: *Tokenizer, comptime live: bool) Error![]const u8 {
    const open_offset = tk.position() - 1;
    var component_count: usize = 0;
    while (true) {
        switch (try tk.next()) {
            .keyword => |name| {
                if (if (live) @call(.always_inline, Tokenizer_.isExchangeMarker, .{name}) else Tokenizer_.isExchangeMarker(name)) return Error.MalformedToken;
                if (try tk.next() != .l_paren) return Error.MalformedToken;
                try validateParameterList(tk, 1);
                component_count += 1;
            },
            .r_paren => {
                if (component_count == 0) return Error.MalformedToken;
                return tk.bufferSlice(open_offset, tk.position());
            },
            .eof => return Error.UnexpectedEof,
            else => return Error.MalformedToken,
        }
    }
}

pub fn validateParameterList(
    tk: *Tokenizer,
    depth: usize,
) Error!void {
    if (depth > max_aggregate_nesting) return Error.NestingLimit;
    var token = try tk.next();
    if (token == .r_paren) return;

    while (true) {
        try validateParameter(tk, token, depth);
        switch (try tk.next()) {
            .comma => token = try tk.next(),
            .r_paren => return,
            else => return Error.MalformedToken,
        }
    }
}

/// Validate an already-read parameter without allocating an argument tree.
/// Use a strict tokenizer to check string/binary payloads as well. Depth zero
/// is a simple record's attribute; nested aggregates/wrappers share the open
/// parser's nesting limit.
pub fn validateParameter(
    tk: *Tokenizer,
    token: Tokenizer_.Token,
    depth: usize,
) Error!void {
    switch (token) {
        .omitted, .asterisk, .string, .enum_ => {},
        .integer => |raw| _ = Tokenizer_.parseI64Decimal(raw) orelse return Error.ValueOutOfRange,
        .real => |raw| _ = Tokenizer_.parseFiniteF64(raw) orelse return Error.ValueOutOfRange,
        .ref_ => |raw| _ = Tokenizer_.parseU64Decimal(raw) orelse return Error.ValueOutOfRange,
        .binary => {},
        .l_paren => try validateParameterList(tk, depth + 1),
        .keyword => |name| {
            if (Tokenizer_.isExchangeMarker(name)) return Error.MalformedToken;
            try wrapperOpen(tk);
            if (depth >= max_aggregate_nesting) return Error.NestingLimit;
            try validateParameter(tk, try tk.next(), depth + 1);
            if (try tk.next() != .r_paren) return Error.MalformedToken;
        },
        else => return Error.MalformedToken,
    }
}

/// A value that needs no allocation and follows its separator directly.
inline fn takeValue(tk: *Tokenizer) ?ArgumentValue {
    switch (tk.peek()) {
        '#' => return .{ .ref_ = tk.takeRef() orelse return null },
        '$' => return if (tk.take('$')) .omitted else null,
        '*' => return if (tk.take('*')) .derived else null,
        '\'' => return .{ .string = tk.takePlainString() orelse return null },
        '0'...'9', '-', '+' => {
            const number = tk.takeNumber() orelse return null;
            if (number.is_real) return .{ .real = number.value };
            // An exact conversion is below 2^53.
            return .{ .integer = @intFromFloat(number.value) };
        },
        else => return null,
    }
}

/// Parse `(args...)` into `top_slab`; `scratch` collects nested aggregates.
pub fn parseArgsInto(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    top_slab: *std.ArrayListUnmanaged(Argument),
    scratch: *std.ArrayListUnmanaged(Argument),
) Error![]const u8 {
    if (!tk.take('(') and try tk.next() != .l_paren) return Error.MalformedToken;

    const open_offset = tk.position() - 1;

    try tk.skipTrivia();
    if (tk.peek() == ')') {
        _ = try tk.next();
        return tk.bufferSlice(open_offset, tk.position());
    }

    while (true) {
        const arg: Argument = if (takeValue(tk)) |value| .{ .value = value } else switch (try tk.next()) {
            .omitted => .{ .value = .omitted },
            .asterisk => .{ .value = .derived },
            .integer => |s| .{ .value = .{ .integer = Tokenizer_.parseI64Decimal(s) orelse return Error.ValueOutOfRange } },
            .real => |s| .{ .value = .{ .real = Tokenizer_.parseFiniteF64(s) orelse return Error.ValueOutOfRange } },
            .string => |s| .{ .value = .{ .string = if (!unescapeNeeded(s)) s[1 .. s.len - 1] else try unescapeToArena(arena, s) } },
            .enum_ => |s| .{ .value = .{ .enum_ = s } },
            .ref_ => |s| .{ .value = .{ .ref_ = Tokenizer_.parseU64Decimal(s) orelse return Error.ValueOutOfRange } },
            .binary => |s| .{ .value = .{ .binary = try step_binary.decode(arena, s) } },
            .l_paren => try parseNestedList(tk, arena, scratch, 1),
            .keyword => |kw| try parseTypedWrapper(tk, arena, kw, scratch, 1),
            else => return Error.MalformedToken,
        };
        try top_slab.append(arena, arg);

        if (tk.take(',')) continue;
        if (tk.take(')')) return tk.bufferSlice(open_offset, tk.position());
        const sep = try tk.next();
        switch (sep) {
            .comma => continue,
            .r_paren => return tk.bufferSlice(open_offset, tk.position()),
            else => return Error.MalformedToken,
        }
    }
}

/// Copy aggregate elements from `scratch` into arena; reset scratch for nesting.
fn parseCompactUnsignedList(
    comptime is_ref: bool,
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    scratch: *std.ArrayListUnmanaged(Argument),
    start: usize,
) Error!?[]const Argument {
    const buf = tk.buf;
    var p = tk.pos;
    while (p < buf.len) {
        const elem_start = p;
        if (is_ref) {
            if (p + 1 >= buf.len or buf[p] != '#') break;
            p += 1;
        }
        if (p >= buf.len or buf[p] < '0' or buf[p] > '9') {
            p = elem_start;
            break;
        }
        var val: u64 = 0;
        var digits: usize = 0;
        while (p < buf.len) : (p += 1) {
            const d = buf[p] -% '0';
            if (d > 9) break;
            val = val * 10 + d;
            digits += 1;
            if (digits > 18) break;
        }
        if (digits > 18 or p >= buf.len) {
            p = elem_start;
            break;
        }
        const arg: Argument = if (is_ref)
            .{ .value = .{ .ref_ = val } }
        else
            .{ .value = .{ .integer = @intCast(val) } };
        const delim = buf[p];
        if (delim == ',') {
            try scratch.append(arena, arg);
            p += 1;
            tk.pos = p;
            continue;
        } else if (delim == ')') {
            try scratch.append(arena, arg);
            tk.pos = p + 1;
            const slice = try arena.alloc(Argument, scratch.items.len - start);
            @memcpy(slice, scratch.items[start..]);
            scratch.items.len = start;
            return slice;
        } else {
            p = elem_start;
            break;
        }
    }
    return null;
}

fn parseListElements(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    scratch: *std.ArrayListUnmanaged(Argument),
    depth: usize,
) Error![]const Argument {
    if (depth > max_aggregate_nesting) return Error.NestingLimit;
    const start = scratch.items.len;
    const buf = tk.buf;
    // Fast path for compact dense lists of non-negative integers or entity refs
    // with no trivia or comments.
    if (tk.pos < buf.len) {
        const first = buf[tk.pos];
        if (first >= '0' and first <= '9') {
            if (try parseCompactUnsignedList(false, tk, arena, scratch, start)) |slice| return slice;
        } else if (first == '#') {
            if (try parseCompactUnsignedList(true, tk, arena, scratch, start)) |slice| return slice;
        }
    }
    try tk.skipTrivia();
    if (scratch.items.len > start or tk.peek() != ')') {
        while (true) {
            const a = try parseOneArgDepth(tk, arena, scratch, depth);
            try scratch.append(arena, a);
            if (tk.take(',')) continue;
            if (tk.take(')')) break;
            const sep = try tk.next();
            switch (sep) {
                .comma => continue,
                .r_paren => break,
                else => return Error.MalformedToken,
            }
        }
    } else {
        _ = try tk.next();
    }
    const slice = try arena.alloc(Argument, scratch.items.len - start);
    @memcpy(slice, scratch.items[start..]);
    scratch.items.len = start;
    return slice;
}

/// A nested list — the '(' has already been consumed by the caller.
fn parseNestedList(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    scratch: *std.ArrayListUnmanaged(Argument),
    depth: usize,
) Error!Argument {
    return .{ .value = .{ .list = try parseListElements(tk, arena, scratch, depth) } };
}

/// Typed-value wrapper — `name` captured, expects '(' next.
fn parseTypedWrapper(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    name: []const u8,
    scratch: *std.ArrayListUnmanaged(Argument),
    depth: usize,
) Error!Argument {
    if (Tokenizer_.isExchangeMarker(name)) return Error.MalformedToken;
    try wrapperOpen(tk);
    return .{ .value = .{ .typed_wrapper = .{
        .name = name,
        .inner = try parseListElements(tk, arena, scratch, depth),
    } } };
}

/// A bare keyword such as nan is the offending value, even if the next
/// token after it is on another physical line.
fn wrapperOpen(tk: *Tokenizer) Error!void {
    const keyword = tk.diagnostic_pos;
    if (try tk.next() != .l_paren) {
        tk.diagnostic_pos = keyword;
        return Error.MalformedToken;
    }
}

fn parseOneArgDepth(
    tk: *Tokenizer,
    arena: std.mem.Allocator,
    scratch: *std.ArrayListUnmanaged(Argument),
    depth: usize,
) Error!Argument {
    if (depth > max_aggregate_nesting) return Error.NestingLimit;
    if (takeValue(tk)) |value| return .{ .value = value };
    const tok = try tk.next();
    switch (tok) {
        .omitted => return .{ .value = .omitted },
        .asterisk => return .{ .value = .derived },
        .integer => |s| return .{ .value = .{ .integer = Tokenizer_.parseI64Decimal(s) orelse return Error.ValueOutOfRange } },
        .real => |s| return .{ .value = .{ .real = Tokenizer_.parseFiniteF64(s) orelse return Error.ValueOutOfRange } },
        .string => |s| return .{ .value = .{ .string = if (!unescapeNeeded(s)) s[1 .. s.len - 1] else try unescapeToArena(arena, s) } },
        .enum_ => |s| return .{ .value = .{ .enum_ = s } },
        .ref_ => |s| return .{ .value = .{ .ref_ = Tokenizer_.parseU64Decimal(s) orelse return Error.ValueOutOfRange } },
        .binary => |s| return .{ .value = .{ .binary = try step_binary.decode(arena, s) } },
        .keyword => |kw| return parseTypedWrapper(tk, arena, kw, scratch, depth + 1),
        .l_paren => return parseNestedList(tk, arena, scratch, depth + 1),
        else => return Error.MalformedToken,
    }
}

/// True if quoted string needs unescape (`''` or `\X2\`/`\X4\`).
fn unescapeNeeded(quoted: []const u8) bool {
    if (quoted.len < 2 or quoted[0] != '\'' or quoted[quoted.len - 1] != '\'')
        return false;
    return step_string.needsDecoding(quoted[1 .. quoted.len - 1]);
}

fn unescapeToArena(arena: std.mem.Allocator, quoted: []const u8) Error![]u8 {
    if (quoted.len < 2 or quoted[0] != '\'' or quoted[quoted.len - 1] != '\'') {
        return arena.dupe(u8, quoted);
    }
    const src = quoted[1 .. quoted.len - 1];
    const out = try arena.alloc(u8, src.len);
    return step_string.decodeStringPayloadStrict(src, out) catch |err| switch (err) {
        error.UnsupportedFeature => Error.UnsupportedFeature,
        else => Error.MalformedToken,
    };
}

test "eager and lazy STEP string decoding produce identical bytes" {
    const lazy_value = @import("lazy_value.zig");
    const quoted = "('a\\X2\\00E9\\X0\\\\X4\\0001F600\\X0\\''b\\PB\\\\S\\!\\PH\\\\S\\`')";
    const payload = "a\\X2\\00E9\\X0\\\\X4\\0001F600\\X0\\''b\\PB\\\\S\\!\\PH\\\\S\\`";
    const expected = "a\xC3\xA9\xF0\x9F\x98\x80'b\u{104}\u{5D0}";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lazy_buf: [128]u8 = undefined;
    var slab: std.ArrayListUnmanaged(Argument) = .empty;
    var nested: std.ArrayListUnmanaged(Argument) = .empty;
    var tk = Tokenizer.init(quoted);
    _ = try parseArgsInto(&tk, arena.allocator(), &slab, &nested);
    const eager = slab.items[0].value.string;
    const lazy = lazy_value.decodeString(payload, &lazy_buf);
    try std.testing.expectEqualSlices(u8, expected, eager);
    try std.testing.expectEqualSlices(u8, eager, lazy);
}

test "parseArgs: typed wrapper nested (IFCMEASUREWITHUNIT in IFCRATIOMEASURE)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var slab: std.ArrayListUnmanaged(Argument) = .empty;
    var nested: std.ArrayListUnmanaged(Argument) = .empty;
    var tk = Tokenizer.init("(IFCMEASUREWITHUNIT(IFCRATIOMEASURE(0.5),#15))");
    _ = try parseArgsInto(&tk, arena.allocator(), &slab, &nested);
    const w = slab.items[0].value.typed_wrapper;
    try std.testing.expectEqualStrings("IFCMEASUREWITHUNIT", w.name);
    try std.testing.expectEqual(@as(usize, 2), w.inner.len);
    const w2 = w.inner[0].value.typed_wrapper;
    try std.testing.expectEqualStrings("IFCRATIOMEASURE", w2.name);
    try std.testing.expectEqual(@as(usize, 1), w2.inner.len);
    try std.testing.expectEqual(@as(f64, 0.5), w2.inner[0].value.real);
    try std.testing.expectEqual(@as(u32, 15), w.inner[1].value.ref_);
}
