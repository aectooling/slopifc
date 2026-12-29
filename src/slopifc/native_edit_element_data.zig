//! Native element-data resolver (M5 PR 5): TS `getElementData`,
//! `getElementIdentity`, `getEditContext` and `clearCache` from
//! packages/wasm/src/snapshot/element-data.ts and edit-context.ts, ported over
//! the committed native state. Results are JSON from one revision, with IDs and
//! revisions as decimal strings. Comments name the TS expression each step
//! mirrors. Native results never carry `renderAnchor`: the edit owner has no
//! prepared render snapshot.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const named = @import("native_edit_named.zig");
const inspect = @import("native_edit_inspect.zig");
const ledger = @import("native_edit_ledger.zig");
const relations = @import("semantic/relation_index.zig");
const lazy = @import("parser/lazy_value.zig");
const Schema = @import("schema/metadata.zig").Schema;
const a = session.a;
const Allocator = std.mem.Allocator;
const Owner = session.Owner;
const Result = session.Result;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;
const Json = std.json.Stringify;

/// `get_element_data`, `get_element_identity`, `get_edit_context` and
/// `clear_cache`. Bit 26 is reserved for M7 C3 and 27 is M5-2c's.
pub const feature_element_data: u64 = 1 << 28;

pub const flag_include_context: u32 = 1;
pub const flag_include_description: u32 = 1;

// ---------------------------------------------------------------- owner state

const CacheKey = struct { id: u64, context: bool };
const EditContextEntry = struct { revision: u64, read_only_version: u64 };

/// Session resolver state, owner-budgeted and guarded by the owner lock. The
/// element cache and the context resolver's units flag follow the session
/// resolver: every publication and `clear_cache` reset them. The edit-context
/// cache (TS `contexts`) is keyed by revision and survives both.
pub const State = struct {
    stamp: struct { revision: u64 = 0, storage: u64 = 0 } = .{},
    elements: std.AutoHashMapUnmanaged(CacheKey, []u8) = .empty,
    /// TS context resolver: `units` resolved since creation or clearCache.
    context_units: bool = false,
    /// TS `contexts`: insertion-ordered, at most 64 after a fresh read. TS
    /// also keys entries by topology generation. That generation moves only
    /// with a semantic publication (or a new editing session), and a
    /// semantic publication is never identity-only, so an entry from an
    /// older generation can be hit only at its own revision. Revision and
    /// the last change summary therefore decide every hit.
    contexts: std.AutoArrayHashMapUnmanaged(u64, EditContextEntry) = .empty,

    pub fn deinit(self: *State, allocator: Allocator) void {
        self.clearElements(allocator);
        self.elements.deinit(allocator);
        self.contexts.deinit(allocator);
        self.* = .{};
    }
    fn clearElements(self: *State, allocator: Allocator) void {
        self.evictElements(allocator);
        self.context_units = false;
    }
    /// Drop cached element results and their table, keeping the context
    /// resolver's units state (a TS cache eviction does not reset it).
    fn evictElements(self: *State, allocator: Allocator) void {
        var values = self.elements.valueIterator();
        while (values.next()) |bytes| allocator.free(bytes.*);
        self.elements.clearAndFree(allocator);
    }
    /// The session disposes its resolver and clears its element cache on
    /// every publication (and on clear, which moves the storage generation).
    fn sync(self: *State, model: *Owner) void {
        const revision = model.overlay.revision;
        const storage = model.overlay.storage_generation;
        if (self.stamp.revision == revision and self.stamp.storage == storage) return;
        self.clearElements(model.budget.allocator());
        self.stamp = .{ .revision = revision, .storage = storage };
    }
};

fn state(model: *Owner) *State {
    const s = &model.element_data;
    s.sync(model);
    return s;
}

// ---------------------------------------------------------------- entity layer

const Ent = struct { id: u64, t: u16 };

const Model = struct {
    owner: *Owner,
    schema: Schema,
    index: *const relations.SemanticRelationIndex,
    s: Allocator,

    fn ent(self: Model, id: u64) ?Ent {
        const t = named.typeOf(self.owner, id) orelse return null;
        return .{ .id = id, .t = t };
    }
    fn at(self: Model, row: u32) ?Ent {
        const reader = self.owner.committedReader();
        const t = reader.liveType(row) orelse return null;
        return .{ .id = reader.idAt(row), .t = t };
    }
    fn rowOf(self: Model, e: Ent) ?u32 {
        return self.owner.committedReader().find(e.id);
    }
    fn typeName(self: Model, e: Ent) []const u8 {
        return self.owner.store.opaqueTypeName(e.t) orelse self.schema.entityName(e.t);
    }
    fn isType(self: Model, e: Ent, name: []const u8) bool {
        return std.mem.eql(u8, self.typeName(e), name);
    }
    /// TS element-data get(): undefined for an attribute the type lacks.
    fn get(self: Model, e: ?Ent, name: []const u8) ?lazy.Value {
        const entity = e orelse return null;
        const index = self.schema.attrIndex(entity.t, name) orelse return null;
        return named.attributeValue(self.owner, entity.id, index);
    }
    /// TS ref(): a live entity named by a reference attribute.
    fn ref(self: Model, e: ?Ent, name: []const u8) ?Ent {
        const value = self.get(e, name) orelse return null;
        if (value.kind != .ref) return null;
        return self.ent(value.ref);
    }
    /// TS refs(): live entities of a reference, typed or list value, flattened.
    fn refs(self: Model, value: ?lazy.Value) ![]const Ent {
        var out: std.ArrayList(Ent) = .empty;
        for (try named.refs(value, self.s)) |id| if (self.ent(id)) |e| try out.append(self.s, e);
        return out.items;
    }
    /// Decoded string or enumeration payload, untrimmed.
    fn raw(self: Model, value: ?lazy.Value) !?[]const u8 {
        const v = value orelse return null;
        return switch (v.kind) {
            .enum_ => v.payload,
            .string => lazy.decodeString(v.payload, try self.s.alloc(u8, v.payload.len)),
            else => null,
        };
    }
    /// TS element-data attributeText(): trimmed, non-empty string or enum.
    fn attributeText(self: Model, e: ?Ent, name: []const u8) !?[]const u8 {
        const text = jsTrim((try self.raw(self.get(e, name))) orelse return null);
        return if (text.len == 0) null else text;
    }
    /// TS originalName(): the Name string, untrimmed, or null.
    fn originalName(self: Model, e: Ent) !?[]const u8 {
        const value = self.get(e, "Name") orelse return null;
        if (value.kind != .string) return null;
        return try self.raw(value);
    }
    /// TS edit-context text(): a string or enum value, untrimmed, else ''.
    fn contextText(self: Model, e: ?Ent, name: []const u8) ![]const u8 {
        return (try self.raw(self.get(e, name))) orelse "";
    }
    /// TS entities.byType(name, options): live IDs in committed row order.
    fn byType(self: Model, name: []const u8, subtypes: bool) ![]const u64 {
        const reader = self.owner.committedReader();
        const t = self.schema.entityIndex(name) orelse return &.{};
        const ids = try self.s.alloc(u64, reader.typeSelectionCount(t, subtypes));
        if (!reader.typeSelectionIds(t, @intFromBool(subtypes), ids)) return error.InconsistentTypeSelection;
        return ids;
    }
};

// ---------------------------------------------------------------- text helpers

/// ECMAScript String.prototype.trim over UTF-8: WhiteSpace and LineTerminator.
pub fn jsTrim(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const n = jsSpace(text[start..]);
        if (n == 0) break;
        start += n;
    }
    var end = text.len;
    while (end > start) {
        var begin = end - 1;
        while (begin > start and text[begin] & 0xc0 == 0x80) begin -= 1;
        if (jsSpace(text[begin..end]) != end - begin) break;
        end = begin;
    }
    return text[start..end];
}
/// Byte length of a leading ECMAScript whitespace code point, or zero.
fn jsSpace(text: []const u8) usize {
    const c = text[0];
    if (c == ' ' or (c >= 0x09 and c <= 0x0d)) return 1;
    if (c < 0x80) return 0;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 0;
    if (n > text.len) return 0;
    const cp = std.unicode.utf8Decode(text[0..n]) catch return 0;
    return switch (cp) {
        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => n,
        else => 0,
    };
}

fn upper(s: Allocator, text: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(s, text);
}

fn jsString(s: Allocator, value: f64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try ledger.writeJsNumber(s, &out, value);
    return out.items;
}

/// TS displayNumber(): integers via String(), others via
/// String(Number(value.toPrecision(12))).
pub fn displayNumber(s: Allocator, value: f64) ![]const u8 {
    if (!std.math.isFinite(value)) return if (std.math.isNan(value)) "NaN" else if (value > 0) "Infinity" else "-Infinity";
    if (@floor(value) == value) return jsString(s, value);
    const magnitude = @abs(value);
    var buffer: [64]u8 = undefined;
    const sci = std.fmt.float.render(&buffer, magnitude, .{ .mode = .scientific }) catch unreachable;
    const e = std.mem.indexOfScalar(u8, sci, 'e').?;
    var digits: [32]u8 = undefined;
    var k: usize = 0;
    for (sci[0..e]) |c| if (c != '.') {
        digits[k] = c;
        k += 1;
    };
    while (k > 1 and digits[k - 1] == '0') k -= 1;
    var exponent = std.fmt.parseInt(i32, sci[e + 1 ..], 10) catch unreachable;
    // Shortest digits that fit in 12 round-trip unchanged.
    if (k <= 12) return jsString(s, value);
    // toPrecision rounds the exact value half up in magnitude. The shortest
    // digits and the exact value lie on the same side of the 13-digit
    // midpoint, except when the shortest digits are that midpoint.
    var up = digits[12] > '5' or (digits[12] == '5' and k > 13);
    if (digits[12] == '5' and k == 13) {
        var text: [48]u8 = undefined;
        const midpoint = std.fmt.bufPrint(&text, "{c}.{s}e{d}", .{ digits[0], digits[1..13], exponent }) catch unreachable;
        const m = std.fmt.parseFloat(f128, midpoint) catch unreachable;
        up = @as(f128, magnitude) >= m;
    }
    var rounded = digits[0..12].*;
    if (up) {
        var i: usize = 12;
        while (i > 0) {
            i -= 1;
            if (rounded[i] == '9') {
                rounded[i] = '0';
                if (i == 0) {
                    rounded[0] = '1';
                    exponent += 1;
                }
            } else {
                rounded[i] += 1;
                break;
            }
        }
    }
    var text: [48]u8 = undefined;
    const spelled = std.fmt.bufPrint(&text, "{c}.{s}e{d}", .{ rounded[0], rounded[1..], exponent }) catch unreachable;
    const parsed = std.fmt.parseFloat(f64, spelled) catch unreachable;
    return jsString(s, if (value < 0) -parsed else parsed);
}

// ---------------------------------------------------------------- snapshots

const Snapshot = struct {
    name: []const u8,
    value: []const u8,
    value_type: ?[]const u8,
    unit: ?[]const u8,
    full_value: ?[]const u8 = null,
};
const Display = struct { value: []const u8, value_type: ?[]const u8 };

/// TS displayValue().
fn displayValue(m: Model, value: ?lazy.Value) !?Display {
    const v = value orelse return null;
    switch (v.kind) {
        .integer => return .{ .value = try std.fmt.allocPrint(m.s, "{d}", .{v.integer}), .value_type = "INTEGER" },
        .real => return .{ .value = try displayNumber(m.s, v.real), .value_type = "REAL" },
        .string => return .{ .value = (try m.raw(v)).?, .value_type = "STRING" },
        .enum_ => {
            const normalized = try upper(m.s, v.payload);
            if (std.mem.eql(u8, normalized, "T") or std.mem.eql(u8, normalized, "TRUE")) return .{ .value = "Yes", .value_type = "BOOLEAN" };
            if (std.mem.eql(u8, normalized, "F") or std.mem.eql(u8, normalized, "FALSE")) return .{ .value = "No", .value_type = "BOOLEAN" };
            if (std.mem.eql(u8, normalized, "U") or std.mem.eql(u8, normalized, "UNKNOWN")) return .{ .value = "Unknown", .value_type = "LOGICAL" };
            return .{ .value = v.payload, .value_type = "ENUM" };
        },
        .ref => return .{ .value = try std.fmt.allocPrint(m.s, "#{d}", .{v.ref}), .value_type = "REFERENCE" },
        .list, .typed => {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = lazy.ElementIterator.init(v.inner);
            while (it.next()) |element| {
                const child = lazy.scan(element) orelse continue;
                if (try displayValue(m, child)) |d| try parts.append(m.s, d.value);
            }
            if (parts.items.len == 0) return null;
            return .{
                .value = try std.mem.join(m.s, ", ", parts.items),
                .value_type = if (v.kind == .list) "LIST" else try upper(m.s, v.payload),
            };
        },
        else => return null,
    }
}

/// TS valueSnapshot().
fn valueSnapshot(m: Model, name: []const u8, value: ?lazy.Value, unit: ?[]const u8, include_context: bool) !?Snapshot {
    const display = (try displayValue(m, value)) orelse return null;
    var result: Snapshot = .{ .name = name, .value = display.value, .value_type = display.value_type, .unit = unit };
    if (include_context) {
        var scalar = value.?;
        while (scalar.kind == .typed and scalar.childCount() == 1) scalar = scalar.child(0) orelse break;
        if (scalar.kind == .real) {
            const full = try jsString(m.s, scalar.real);
            if (!std.mem.eql(u8, full, display.value)) result.full_value = full;
        }
    }
    return result;
}

const si_prefix = std.StaticStringMap([]const u8).initComptime(.{
    .{ "EXA", "E" },  .{ "PETA", "P" },  .{ "TERA", "T" },  .{ "GIGA", "G" },
    .{ "MEGA", "M" }, .{ "KILO", "k" },  .{ "HECTO", "h" }, .{ "DECA", "da" },
    .{ "DECI", "d" }, .{ "CENTI", "c" }, .{ "MILLI", "m" },
    .{ "MICRO", "µ" },
    .{ "NANO", "n" }, .{ "PICO", "p" },  .{ "FEMTO", "f" }, .{ "ATTO", "a" },
});
const si_unit = std.StaticStringMap([]const u8).initComptime(.{
    .{ "AMPERE", "A" },     .{ "BECQUEREL", "Bq" }, .{ "CANDELA", "cd" }, .{ "COULOMB", "C" },
    .{ "CUBIC_METRE", "m³" },
    .{ "DEGREE_CELSIUS", "°C" },
    .{ "FARAD", "F" },      .{ "GRAM", "g" },       .{ "GRAY", "Gy" },    .{ "HENRY", "H" },
    .{ "HERTZ", "Hz" },     .{ "JOULE", "J" },      .{ "KELVIN", "K" },   .{ "LUMEN", "lm" },
    .{ "LUX", "lx" },       .{ "METRE", "m" },      .{ "MOLE", "mol" },   .{ "NEWTON", "N" },
    .{ "OHM", "Ω" },
    .{ "PASCAL", "Pa" },    .{ "RADIAN", "rad" },   .{ "SECOND", "s" },   .{ "SIEMENS", "S" },
    .{ "SIEVERT", "Sv" },
    .{ "SQUARE_METRE", "m²" },
    .{ "STERADIAN", "sr" }, .{ "TESLA", "T" },      .{ "VOLT", "V" },     .{ "WATT", "W" },
    .{ "WEBER", "Wb" },
});
const named_units = std.StaticStringMap([]const u8).initComptime(.{
    .{ "DEGREE", "°" },
    .{ "DEGREES", "°" },
    .{ "RADIAN", "rad" },
    .{ "RADIANS", "rad" },
    .{ "FOOT", "ft" },
    .{ "FEET", "ft" },
    .{ "INCH", "in" },
    .{ "INCHES", "in" },
    .{ "YARD", "yd" },
    .{ "YARDS", "yd" },
    .{ "MILE", "mi" },
    .{ "MILES", "mi" },
    .{ "SQUARE FOOT", "ft²" },
    .{ "SQUARE FEET", "ft²" },
    .{ "CUBIC FOOT", "ft³" },
    .{ "CUBIC FEET", "ft³" },
    .{ "LITRE", "L" },
    .{ "LITER", "L" },
    .{ "MINUTE", "min" },
    .{ "HOUR", "h" },
    .{ "DAY", "d" },
});

/// TS SI branch shared by unitSymbol() and legacyUnitSymbol().
fn siSymbol(m: Model, unit: Ent) !?[]const u8 {
    const name = try upper(m.s, (try m.attributeText(unit, "Name")) orelse return null);
    const symbol = si_unit.get(name) orelse try std.ascii.allocLowerString(m.s, try std.mem.replaceOwned(u8, m.s, name, "_", " "));
    const prefix = try upper(m.s, (try m.attributeText(unit, "Prefix")) orelse return symbol);
    const prefix_symbol = si_prefix.get(prefix) orelse try std.fmt.allocPrint(m.s, "{s} ", .{try std.ascii.allocLowerString(m.s, prefix)});
    if (std.mem.eql(u8, name, "SQUARE_METRE")) return try std.fmt.allocPrint(m.s, "{s}m²", .{prefix_symbol});
    if (std.mem.eql(u8, name, "CUBIC_METRE")) return try std.fmt.allocPrint(m.s, "{s}m³", .{prefix_symbol});
    return try std.fmt.allocPrint(m.s, "{s}{s}", .{ prefix_symbol, symbol });
}

/// TS legacyUnitSymbol().
fn legacyUnitSymbol(m: Model, unit: ?Ent) !?[]const u8 {
    const u = unit orelse return null;
    const t = m.typeName(u);
    if (std.mem.eql(u8, t, "IFCSIUNIT")) return siSymbol(m, u);
    if (try m.attributeText(u, "Name")) |name| return name;
    return if (std.mem.startsWith(u8, t, "IFC")) t[3..] else t;
}

const Path = struct {
    ids: [34]u64 = undefined,
    len: usize = 0,
    fn has(self: *const Path, id: u64) bool {
        return std.mem.indexOfScalar(u64, self.ids[0..self.len], id) != null;
    }
};

/// TS unitSymbol().
fn unitSymbol(m: Model, unit: ?Ent, input: Path) error{ OutOfMemory, InconsistentTypeSelection }!?[]const u8 {
    const u = unit orelse return null;
    if (input.has(u.id) or input.len > 32) return null;
    var path = input;
    path.ids[path.len] = u.id;
    path.len += 1;
    const t = m.typeName(u);
    if (std.mem.eql(u8, t, "IFCMONETARYUNIT")) return m.attributeText(u, "Currency");
    if (std.mem.eql(u8, t, "IFCDERIVEDUNIT")) {
        var positive: std.ArrayList([]const u8) = .empty;
        var negative: std.ArrayList([]const u8) = .empty;
        for (try m.refs(m.get(u, "Elements"))) |element| {
            // TS Number(getInteger('Exponent') ?? 0n): the bigint rounds to
            // the nearest double before the sign test and the spelling.
            const integer: i64 = if (m.get(element, "Exponent")) |value| (if (value.kind == .integer) value.integer else 0) else 0;
            const exponent: f64 = @floatFromInt(integer);
            const symbol = (try unitSymbol(m, m.ref(element, "Unit"), path)) orelse continue;
            if (symbol.len == 0 or exponent == 0) continue;
            const text = try std.fmt.allocPrint(m.s, "{s}{s}", .{ symbol, try power(m.s, @abs(exponent)) });
            try (if (exponent > 0) &positive else &negative).append(m.s, text);
        }
        const numerator = if (positive.items.len == 0) "1" else try std.mem.join(m.s, "·", positive.items);
        const denominator = try std.mem.join(m.s, "·", negative.items);
        if (denominator.len != 0) {
            if (negative.items.len > 1) return try std.fmt.allocPrint(m.s, "{s}/({s})", .{ numerator, denominator });
            return try std.fmt.allocPrint(m.s, "{s}/{s}", .{ numerator, denominator });
        }
        return if (positive.items.len != 0) numerator else null;
    }
    if (std.mem.eql(u8, t, "IFCSIUNIT")) return siSymbol(m, u);
    const name = (try m.attributeText(u, "Name")) orelse return null;
    const key = try std.mem.replaceOwned(u8, m.s, try jsUpperKey(m.s, name), "_", " ");
    return named_units.get(key) orelse name;
}

/// TS toUpperCase() of a string compared with ASCII table keys. Only code
/// points whose full Unicode upper case is ASCII decide equality: ASCII
/// letters, dotless i, long s, sharp s and the Latin ligatures. Every other
/// non-ASCII code point stays non-ASCII in TS too, so it is kept as is and
/// can never match a key. The port's other case mappings apply to EXPRESS
/// enumerations and type keywords, which are ASCII.
pub fn jsUpperKey(s: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c < 0x80) {
            try out.append(s, std.ascii.toUpper(c));
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(text.len, i + n);
        const cp = std.unicode.utf8Decode(text[i..end]) catch {
            try out.appendSlice(s, text[i..end]);
            i = end;
            continue;
        };
        try out.appendSlice(s, switch (cp) {
            0x131 => "I",
            0x17f => "S",
            0xdf => "SS",
            0xfb00 => "FF",
            0xfb01 => "FI",
            0xfb02 => "FL",
            0xfb03 => "FFI",
            0xfb04 => "FFL",
            0xfb05, 0xfb06 => "ST",
            else => text[i..end],
        });
        i = end;
    }
    return out.items;
}

/// TS power(): String(value) with superscript digits, empty for 1. A huge
/// exponent keeps the ECMAScript spelling (`1e+21` becomes `¹e+²¹`).
fn power(s: Allocator, value: f64) ![]const u8 {
    if (value == 1) return "";
    const superscripts = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };
    var out: std.ArrayList(u8) = .empty;
    for (try jsString(s, value)) |char| switch (char) {
        '0'...'9' => try out.appendSlice(s, superscripts[char - '0']),
        '-' => try out.appendSlice(s, "⁻"),
        else => try out.append(s, char),
    };
    return out.items;
}

fn snapshotUnit(m: Model, unit: ?Ent, include_context: bool) !?[]const u8 {
    return if (include_context) unitSymbol(m, unit, .{}) else legacyUnitSymbol(m, unit);
}

const Units = std.StringArrayHashMapUnmanaged([]const u8);

/// TS readProjectUnits().
fn projectUnits(m: Model, include_context: bool) !Units {
    var result: Units = .empty;
    for (try m.byType("IFCPROJECT", true)) |id| {
        const project = m.ent(id) orelse continue;
        const assignment = m.ref(project, "UnitsInContext");
        for (try m.refs(if (assignment) |assigned| m.get(assigned, "Units") else null)) |unit| {
            const unit_type: ?[]const u8 = if (include_context and m.isType(unit, "IFCMONETARYUNIT"))
                "MONETARYUNIT"
            else if (try m.attributeText(unit, "UnitType")) |text| try upper(m.s, text) else null;
            const symbol = try snapshotUnit(m, unit, include_context);
            if (unit_type != null and symbol != null and !result.contains(unit_type.?)) try result.put(m.s, unit_type.?, symbol.?);
        }
        if (result.count() > 0) break;
    }
    return result;
}

/// TS modelPrecision().
fn modelPrecision(m: Model) !f64 {
    for (try m.byType("IFCGEOMETRICREPRESENTATIONCONTEXT", false)) |id| {
        const value = m.get(m.ent(id), "Precision") orelse continue;
        if (value.kind == .real and value.real > 0) return value.real;
    }
    return 0.001;
}

/// Lazily read units, matching the TS resolver's first `getUnits()`.
const Resolver = struct {
    m: Model,
    include_context: bool,
    apply_overrides: bool,
    units: ?Units = null,
    /// Set once `getUnits()` has run in this resolver's lifetime.
    units_resolved: bool,

    fn getUnits(self: *Resolver) !*const Units {
        self.units_resolved = true;
        if (self.units == null) self.units = try projectUnits(self.m, self.include_context);
        return &self.units.?;
    }
};

const Group = struct { name: ?[]const u8, values: []const Snapshot };
const PropertySet = struct {
    id: u64,
    name: []const u8,
    kind: enum { property_set, quantity_set },
    source: Source,
    values: []const Snapshot,
    /// TS propertyIdentity: set only with applyOverrides.
    set_name: ?[]const u8 = null,
    groups: ?[]const Group = null,
};
const Source = enum { occurrence, type };
const Material = struct { name: []const u8, kind: []const u8, source: Source, details: []const Snapshot };

const max_nesting = 64;

/// TS `${measure}UNIT` for a typed NominalValue, `UNIT` otherwise.
fn measureUnit(m: Model, nominal: ?lazy.Value) ![]const u8 {
    const v = nominal orelse return "UNIT";
    if (v.kind != .typed) return "UNIT";
    var name: []const u8 = try upper(m.s, v.payload);
    if (std.mem.startsWith(u8, name, "IFCPOSITIVE")) name = name["IFCPOSITIVE".len..] else if (std.mem.startsWith(u8, name, "IFCNONNEGATIVE")) name = name["IFCNONNEGATIVE".len..] else if (std.mem.startsWith(u8, name, "IFC")) name = name[3..];
    if (std.mem.endsWith(u8, name, "MEASURE")) name = name[0 .. name.len - "MEASURE".len];
    return std.fmt.allocPrint(m.s, "{s}UNIT", .{name});
}

/// TS propertyValues().
fn propertyValues(r: *Resolver, property: Ent, prefix: []const u8, depth: usize, path: *std.AutoHashMapUnmanaged(u64, void), original: ?(?[]const u8), out: *std.ArrayList(Snapshot)) !void {
    const m = r.m;
    const include_context = r.include_context;
    const t = m.typeName(property);
    const own: ?[]const u8 = if (original) |name| (if (name) |text| jsTrim(text) else null) else try m.attributeText(property, "Name");
    const name = if (own != null and own.?.len != 0) own.? else try std.fmt.allocPrint(m.s, "Property #{d}", .{property.id});
    const qualified = if (prefix.len == 0) name else try std.fmt.allocPrint(m.s, "{s} / {s}", .{ prefix, name });
    const explicit = try snapshotUnit(m, m.ref(property, "Unit"), include_context);
    if (std.mem.eql(u8, t, "IFCCOMPLEXPROPERTY")) {
        if (path.contains(property.id)) return error.ComplexPropertyCycle;
        if (depth >= max_nesting) return error.ComplexPropertyDepth;
        try path.put(m.s, property.id, {});
        defer _ = path.remove(property.id);
        for (try m.refs(m.get(property, "HasProperties"))) |child| try propertyValues(r, child, qualified, depth + 1, path, null, out);
        return;
    }
    if (std.mem.eql(u8, t, "IFCPROPERTYSINGLEVALUE")) {
        const nominal = m.get(property, "NominalValue");
        var unit = explicit;
        if (unit == null and include_context) unit = (try r.getUnits()).get(try measureUnit(m, nominal));
        if (try valueSnapshot(m, qualified, nominal, unit, include_context)) |v| try out.append(m.s, v);
        return;
    }
    const single = .{ .{ "IFCPROPERTYENUMERATEDVALUE", "EnumerationValues" }, .{ "IFCPROPERTYLISTVALUE", "ListValues" } };
    inline for (single) |entry| if (std.mem.eql(u8, t, entry[0])) {
        if (try valueSnapshot(m, qualified, m.get(property, entry[1]), explicit, include_context)) |v| try out.append(m.s, v);
        return;
    };
    if (std.mem.eql(u8, t, "IFCPROPERTYBOUNDEDVALUE")) {
        const bounds = .{ .{ "lower bound", "LowerBoundValue" }, .{ "upper bound", "UpperBoundValue" }, .{ "set point", "SetPointValue" } };
        inline for (bounds) |entry| {
            const label = try std.fmt.allocPrint(m.s, "{s} {s}", .{ qualified, entry[0] });
            if (try valueSnapshot(m, label, m.get(property, entry[1]), explicit, include_context)) |v| try out.append(m.s, v);
        }
        return;
    }
    if (std.mem.eql(u8, t, "IFCPROPERTYTABLEVALUE")) {
        const defining = try displayValue(m, m.get(property, "DefiningValues"));
        const defined = try displayValue(m, m.get(property, "DefinedValues"));
        if (defining == null and defined == null) return;
        const value = if (defining != null and defined != null)
            try std.fmt.allocPrint(m.s, "{s} → {s}", .{ defining.?.value, defined.?.value })
        else if (defining) |d| d.value else defined.?.value;
        try out.append(m.s, .{ .name = qualified, .value = value, .value_type = "TABLE", .unit = explicit });
        return;
    }
    if (std.mem.eql(u8, t, "IFCPROPERTYREFERENCEVALUE")) {
        const target = m.ref(property, "PropertyReference") orelse return;
        const label = (try m.attributeText(target, "Name")) orelse try std.fmt.allocPrint(m.s, "#{d}", .{target.id});
        try out.append(m.s, .{ .name = qualified, .value = label, .value_type = m.typeName(target), .unit = null });
    }
}

const quantity_units = std.StaticStringMap([]const u8).initComptime(.{
    .{ "IFCQUANTITYAREA", "AREAUNIT" },     .{ "IFCQUANTITYLENGTH", "LENGTHUNIT" }, .{ "IFCQUANTITYTIME", "TIMEUNIT" },
    .{ "IFCQUANTITYVOLUME", "VOLUMEUNIT" }, .{ "IFCQUANTITYWEIGHT", "MASSUNIT" },
});
const quantity_values = std.StaticStringMap([]const u8).initComptime(.{
    .{ "IFCQUANTITYAREA", "AreaValue" },     .{ "IFCQUANTITYCOUNT", "CountValue" }, .{ "IFCQUANTITYLENGTH", "LengthValue" },
    .{ "IFCQUANTITYNUMBER", "NumberValue" }, .{ "IFCQUANTITYTIME", "TimeValue" },   .{ "IFCQUANTITYVOLUME", "VolumeValue" },
    .{ "IFCQUANTITYWEIGHT", "WeightValue" },
});

/// TS quantityValues().
fn quantityValues(r: *Resolver, quantity: Ent, prefix: []const u8, depth: usize, path: *std.AutoHashMapUnmanaged(u64, void), out: *std.ArrayList(Snapshot)) !void {
    const m = r.m;
    const t = m.typeName(quantity);
    const name = (try m.attributeText(quantity, "Name")) orelse try std.fmt.allocPrint(m.s, "Quantity #{d}", .{quantity.id});
    const qualified = if (prefix.len == 0) name else try std.fmt.allocPrint(m.s, "{s} / {s}", .{ prefix, name });
    if (std.mem.eql(u8, t, "IFCPHYSICALCOMPLEXQUANTITY")) {
        if (path.contains(quantity.id)) return error.ComplexQuantityCycle;
        if (depth >= max_nesting) return error.ComplexQuantityDepth;
        try path.put(m.s, quantity.id, {});
        defer _ = path.remove(quantity.id);
        for (try m.refs(m.get(quantity, "HasQuantities"))) |child| try quantityValues(r, child, qualified, depth + 1, path, out);
        return;
    }
    const attribute = quantity_values.get(t) orelse return;
    const explicit = try snapshotUnit(m, m.ref(quantity, "Unit"), r.include_context);
    const project = (try r.getUnits()).get(quantity_units.get(t) orelse "");
    if (try valueSnapshot(m, qualified, m.get(quantity, attribute), explicit orelse project, r.include_context)) |v| try out.append(m.s, v);
}

/// TS propertySetSnapshot().
fn propertySetSnapshot(r: *Resolver, definition: Ent, source: Source) !?PropertySet {
    const m = r.m;
    const t = m.typeName(definition);
    var path: std.AutoHashMapUnmanaged(u64, void) = .empty;
    if (std.mem.eql(u8, t, "IFCPROPERTYSET")) {
        // TS evaluates the units first through the resolver's definitionFor.
        _ = try r.getUnits();
        var values: std.ArrayList(Snapshot) = .empty;
        if (!r.apply_overrides) {
            for (try m.refs(m.get(definition, "HasProperties"))) |property| try propertyValues(r, property, "", 0, &path, null, &values);
            return .{
                .id = definition.id,
                .name = (try m.attributeText(definition, "Name")) orelse try std.fmt.allocPrint(m.s, "Property set #{d}", .{definition.id}),
                .kind = .property_set,
                .source = source,
                .values = values.items,
            };
        }
        const set_name = try m.originalName(definition);
        var groups: std.ArrayList(Group) = .empty;
        for (try m.refs(m.get(definition, "HasProperties"))) |property| {
            const name = try m.originalName(property);
            const start = values.items.len;
            try propertyValues(r, property, "", 0, &path, @as(?[]const u8, name), &values);
            try groups.append(m.s, .{ .name = name, .values = try m.s.dupe(Snapshot, values.items[start..]) });
        }
        const trimmed = if (set_name) |n| jsTrim(n) else "";
        return .{
            .id = definition.id,
            .name = if (trimmed.len != 0) trimmed else try std.fmt.allocPrint(m.s, "Property set #{d}", .{definition.id}),
            .kind = .property_set,
            .source = source,
            .values = values.items,
            .set_name = set_name,
            .groups = groups.items,
        };
    }
    if (std.mem.eql(u8, t, "IFCELEMENTQUANTITY")) {
        _ = try r.getUnits();
        var values: std.ArrayList(Snapshot) = .empty;
        for (try m.refs(m.get(definition, "Quantities"))) |quantity| try quantityValues(r, quantity, "", 0, &path, &values);
        return .{
            .id = definition.id,
            .name = (try m.attributeText(definition, "Name")) orelse try std.fmt.allocPrint(m.s, "Quantities #{d}", .{definition.id}),
            .kind = .quantity_set,
            .source = source,
            .values = values.items,
        };
    }
    // TS definitionFor still resolves the units for any live definition.
    _ = try r.getUnits();
    return null;
}

const material_kinds = std.StaticStringMap([]const u8).initComptime(.{
    .{ "IFCMATERIAL", "Material" },
    .{ "IFCMATERIALLIST", "Material list" },
    .{ "IFCMATERIALLAYERSET", "Material layer set" },
    .{ "IFCMATERIALLAYERSETUSAGE", "Material layer set usage" },
    .{ "IFCMATERIALLAYERSETUSAGETAPERING", "Tapered material layer set usage" },
    .{ "IFCMATERIALCONSTITUENTSET", "Material constituent set" },
    .{ "IFCMATERIALPROFILESET", "Material profile set" },
    .{ "IFCMATERIALPROFILESETUSAGE", "Material profile set usage" },
    .{ "IFCMATERIALPROFILESETUSAGETAPERING", "Tapered material profile set usage" },
});

/// TS materialKind(): unlisted types replace a leading IFC with Ifc.
fn materialKind(s: Allocator, t: []const u8) ![]const u8 {
    if (material_kinds.get(t)) |label| return label;
    if (t.len >= 3 and std.ascii.eqlIgnoreCase(t[0..3], "IFC")) return std.fmt.allocPrint(s, "Ifc{s}", .{t[3..]});
    return t;
}

const MaterialWalk = struct {
    r: *Resolver,
    visited: std.AutoHashMapUnmanaged(u64, void) = .empty,
    details: std.ArrayList(Snapshot) = .empty,

    fn detail(self: *MaterialWalk, name: []const u8, value: []const u8, value_type: []const u8) !void {
        try self.details.append(self.r.m.s, .{ .name = name, .value = value, .value_type = value_type, .unit = null });
    }
    fn materialOf(self: *MaterialWalk, entity: Ent, role: ?[]const u8) error{ OutOfMemory, InconsistentTypeSelection }![]const []const u8 {
        const material = self.r.m.ref(entity, "Material") orelse return &.{};
        return self.collect(material, role);
    }
    fn roleMaterial(self: *MaterialWalk, role: []const u8, names: []const []const u8) !void {
        if (names.len == 0) return;
        const s = self.r.m.s;
        try self.detail(try std.fmt.allocPrint(s, "{s} material", .{role}), try std.mem.join(s, ", ", names), "IFCMATERIAL");
    }
    /// TS collect().
    fn collect(self: *MaterialWalk, entity: Ent, role: ?[]const u8) error{ OutOfMemory, InconsistentTypeSelection }![]const []const u8 {
        const m = self.r.m;
        const s = m.s;
        if ((try self.visited.getOrPut(s, entity.id)).found_existing) return &.{};
        const t = m.typeName(entity);
        var names: std.ArrayList([]const u8) = .empty;
        if (std.mem.eql(u8, t, "IFCMATERIAL")) {
            const name = (try m.attributeText(entity, "Name")) orelse try std.fmt.allocPrint(s, "Material #{d}", .{entity.id});
            if (try m.attributeText(entity, "Category")) |category| {
                try self.detail(if (role) |label| try std.fmt.allocPrint(s, "{s} category", .{label}) else "Category", category, "STRING");
            }
            try names.append(s, name);
            return names.items;
        }
        if (std.mem.eql(u8, t, "IFCMATERIALLAYERSETUSAGE") or std.mem.eql(u8, t, "IFCMATERIALLAYERSETUSAGETAPERING")) {
            const set = m.ref(entity, "ForLayerSet") orelse return &.{};
            return self.collect(set, role);
        }
        if (std.mem.eql(u8, t, "IFCMATERIALPROFILESETUSAGE") or std.mem.eql(u8, t, "IFCMATERIALPROFILESETUSAGETAPERING")) {
            const set = m.ref(entity, "ForProfileSet") orelse return &.{};
            return self.collect(set, role);
        }
        if (std.mem.eql(u8, t, "IFCMATERIALLAYERSET")) {
            const layer_unit = (try self.r.getUnits()).get("LENGTHUNIT");
            for (try m.refs(m.get(entity, "MaterialLayers")), 1..) |layer, n| {
                const label = try std.fmt.allocPrint(s, "Layer {d}", .{n});
                const layer_names = try self.materialOf(layer, label);
                try self.roleMaterial(label, layer_names);
                const thickness_value = m.get(layer, "LayerThickness");
                if (try displayValue(m, thickness_value)) |thickness| {
                    const unit = (try snapshotUnit(m, m.ref(layer, "Unit"), self.r.include_context)) orelse layer_unit;
                    const name = try std.fmt.allocPrint(s, "Layer {d} thickness", .{n});
                    var snapshot: Snapshot = if (self.r.include_context)
                        (try valueSnapshot(m, name, thickness_value, unit, true)).?
                    else
                        .{ .name = name, .value = thickness.value, .value_type = null, .unit = unit };
                    snapshot.value_type = "IFCPOSITIVELENGTHMEASURE";
                    try self.details.append(s, snapshot);
                }
                try names.appendSlice(s, layer_names);
            }
            return names.items;
        }
        const roles = .{
            .{ "IFCMATERIALCONSTITUENTSET", "MaterialConstituents", "Constituent" },
            .{ "IFCMATERIALPROFILESET", "MaterialProfiles", "Profile" },
        };
        inline for (roles) |entry| if (std.mem.eql(u8, t, entry[0])) {
            for (try m.refs(m.get(entity, entry[1])), 1..) |member, n| {
                const label = (try m.attributeText(member, "Name")) orelse try std.fmt.allocPrint(s, entry[2] ++ " {d}", .{n});
                const member_names = try self.materialOf(member, label);
                try self.roleMaterial(label, member_names);
                try names.appendSlice(s, member_names);
            }
            return names.items;
        };
        if (std.mem.eql(u8, t, "IFCMATERIALLIST")) {
            for (try m.refs(m.get(entity, "Materials")), 1..) |material, n| {
                try names.appendSlice(s, try self.collect(material, try std.fmt.allocPrint(s, "Material {d}", .{n})));
            }
            return names.items;
        }
        if (std.mem.eql(u8, t, "IFCMATERIALLAYER") or std.mem.eql(u8, t, "IFCMATERIALCONSTITUENT") or std.mem.eql(u8, t, "IFCMATERIALPROFILE")) {
            return self.materialOf(entity, role);
        }
        return &.{};
    }
};

/// TS materialSnapshot().
fn materialSnapshot(r: *Resolver, selection: Ent, source: Source) !?Material {
    const m = r.m;
    _ = try r.getUnits();
    var walk: MaterialWalk = .{ .r = r };
    const names = try walk.collect(selection, null);
    const own = (try m.attributeText(selection, "LayerSetName")) orelse try m.attributeText(selection, "Name");
    const name = own orelse unique: {
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (names) |n| try seen.put(m.s, n, {});
        break :unique try std.mem.join(m.s, ", ", seen.keys());
    };
    if (name.len == 0) return null;
    return .{ .name = name, .kind = try materialKind(m.s, m.typeName(selection)), .source = source, .details = walk.details.items };
}

/// TS applicablePropertySets().
fn applicable(s: Allocator, sets: []const PropertySet) ![]const PropertySet {
    var overrides: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty;
    for (sets) |set| {
        if (set.source != .occurrence or set.kind != .property_set) continue;
        const groups = set.groups orelse continue;
        const set_name = set.set_name orelse continue;
        const entry = try overrides.getOrPut(s, set_name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        for (groups) |group| if (group.name) |name| try entry.value_ptr.put(s, name, {});
    }
    var out: std.ArrayList(PropertySet) = .empty;
    for (sets) |set| {
        if (set.values.len == 0) continue;
        const names = if (set.source == .type and set.set_name != null) overrides.get(set.set_name.?) else null;
        if (names == null or set.groups == null) {
            try out.append(s, set);
            continue;
        }
        var values: std.ArrayList(Snapshot) = .empty;
        for (set.groups.?) |group| {
            if (group.name == null or !names.?.contains(group.name.?)) try values.appendSlice(s, group.values);
        }
        if (values.items.len == 0) continue;
        var copy = set;
        copy.values = values.items;
        try out.append(s, copy);
    }
    return out.items;
}

const Element = struct {
    id: u64,
    numeric: ?struct { schema: []const u8, precision: f64, length_unit: []const u8 } = null,
    identity: Identity,
    property_sets: []const PropertySet,
    materials: []const Material,
};
const Identity = struct {
    class: []const u8,
    fields: [5]struct { []const u8, []const u8 } = undefined,
    len: usize = 0,
};

/// TS readElementIdentity(): the identity strings, or null for a missing entity.
fn readIdentity(m: Model, id: u64, include_description: bool) !?Identity {
    const product = m.ent(id) orelse return null;
    var identity: Identity = .{ .class = m.typeName(product) };
    const names: []const []const u8 = if (include_description) &.{ "GlobalId", "Name", "Description", "ObjectType", "Tag" } else &.{ "GlobalId", "Name", "ObjectType", "Tag" };
    for (names) |name| {
        const value = m.get(product, name);
        const text = if (value != null and value.?.kind == .string) (try m.raw(value)).? else "";
        identity.fields[identity.len] = .{ name, text };
        identity.len += 1;
    }
    return identity;
}

/// TS resolver.resolve().
fn resolve(r: *Resolver, id: u64) !?Element {
    const m = r.m;
    const product = m.ent(id) orelse return null;
    var sets: std.ArrayList(PropertySet) = .empty;
    var materials: std.ArrayList(Material) = .empty;
    var definition_keys: std.AutoHashMapUnmanaged(struct { u32, Source }, void) = .empty;
    var material_keys: std.AutoHashMapUnmanaged(struct { u32, Source }, void) = .empty;
    const Collect = struct {
        fn subject(res: *Resolver, row: u32, source: Source, list: *std.ArrayList(PropertySet), mats: *std.ArrayList(Material), defs: anytype, mkeys: anytype) !void {
            const model = res.m;
            const edges = model.index.edgesFor(row);
            inline for (.{ relations.SemanticEdgeKind.property_definition, relations.SemanticEdgeKind.quantity_definition }) |kind| {
                var targets = edges.filter(kind);
                while (targets.next()) |target| {
                    if ((try defs.getOrPut(model.s, .{ target, source })).found_existing) continue;
                    const definition = model.at(target) orelse continue;
                    const snapshot = (try propertySetSnapshot(res, definition, source)) orelse continue;
                    if ((res.apply_overrides and snapshot.kind == .property_set) or snapshot.values.len > 0) try list.append(model.s, snapshot);
                }
            }
            var targets = edges.filter(.material_assignment);
            while (targets.next()) |target| {
                if ((try mkeys.getOrPut(model.s, .{ target, source })).found_existing) continue;
                const selection = model.at(target) orelse continue;
                if (try materialSnapshot(res, selection, source)) |snapshot| try mats.append(model.s, snapshot);
            }
        }
    };
    const product_row = m.rowOf(product).?;
    try Collect.subject(r, product_row, .occurrence, &sets, &materials, &definition_keys, &material_keys);
    var type_rows: std.ArrayList(u32) = .empty;
    var types = m.index.edgesFor(product_row).filter(.type_assignment);
    while (types.next()) |row| if (std.mem.indexOfScalar(u32, type_rows.items, row) == null) try type_rows.append(m.s, row);
    for (type_rows.items) |row| try Collect.subject(r, row, .type, &sets, &materials, &definition_keys, &material_keys);
    var element: Element = .{
        .id = id,
        .identity = (try readIdentity(m, id, false)).?,
        .property_sets = if (r.apply_overrides) try applicable(m.s, sets.items) else sets.items,
        .materials = materials.items,
    };
    if (r.include_context and r.units_resolved) {
        const units = try r.getUnits();
        element.numeric = .{ .schema = m.owner.committedReader().file.schema(), .precision = try modelPrecision(m), .length_unit = units.get("LENGTHUNIT") orelse "" };
    }
    return element;
}

// ---------------------------------------------------------------- JSON

fn writeId(json: *Json, id: u64) !void {
    var buffer: [20]u8 = undefined;
    try json.write(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
}
fn writeIdentity(json: *Json, identity: Identity) !void {
    try json.beginObject();
    try json.objectField("IFC class");
    try json.write(identity.class);
    for (identity.fields[0..identity.len]) |field| {
        try json.objectField(field[0]);
        try json.write(field[1]);
    }
    try json.endObject();
}
fn writeSnapshot(json: *Json, v: Snapshot) !void {
    try json.beginObject();
    try json.objectField("name");
    try json.write(v.name);
    try json.objectField("value");
    try json.write(v.value);
    if (v.full_value) |full| {
        try json.objectField("fullValue");
        try json.write(full);
    }
    try json.objectField("valueType");
    try json.write(v.value_type);
    try json.objectField("unit");
    try json.write(v.unit);
    try json.endObject();
}
fn writeElement(json: *Json, element: Element) !void {
    try json.beginObject();
    try json.objectField("expressID");
    try writeId(json, element.id);
    if (element.numeric) |numeric| {
        try json.objectField("numericContext");
        try json.beginObject();
        try json.objectField("schema");
        try json.write(numeric.schema);
        try json.objectField("precision");
        try json.write(numeric.precision);
        try json.objectField("projectLengthUnit");
        try json.write(numeric.length_unit);
        try json.endObject();
    }
    try json.objectField("identity");
    try writeIdentity(json, element.identity);
    try json.objectField("propertySets");
    try json.beginArray();
    for (element.property_sets) |set| {
        try json.beginObject();
        try json.objectField("expressID");
        try writeId(json, set.id);
        try json.objectField("name");
        try json.write(set.name);
        try json.objectField("kind");
        try json.write(if (set.kind == .property_set) "property-set" else "quantity-set");
        try json.objectField("source");
        try json.write(@tagName(set.source));
        try json.objectField("values");
        try json.beginArray();
        for (set.values) |v| try writeSnapshot(json, v);
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("materials");
    try json.beginArray();
    for (element.materials) |material| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(material.name);
        try json.objectField("kind");
        try json.write(material.kind);
        try json.objectField("source");
        try json.write(@tagName(material.source));
        try json.objectField("details");
        try json.beginArray();
        for (material.details) |v| try writeSnapshot(json, v);
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// Refusals every resolver read makes before any cached answer.
fn checkReadable(model: *Owner, token: ?*Cancellation) !void {
    try Cancellation.check(token);
    if (model.overlay.pending != null) return error.TransactionActive;
}

fn prepare(model: *Owner, token: ?*Cancellation, s: Allocator) !Model {
    try checkReadable(model, token);
    const index = try model.semanticContext().prepareIndex(if (token) |t| t.asPoller() else null);
    return .{ .owner = model, .schema = model.schema, .index = index, .s = s };
}

fn checkId(id: u64, context: *Context) !void {
    context.entity = id;
    if (id == 0) return error.InvalidEntityId;
}

// ---------------------------------------------------------------- exports

fn elementQuery(model: *Owner, context: *Context, id: u64, include_context: bool, token: ?*Cancellation) !*Result {
    try checkId(id, context);
    // Refuse before the cache, so a warm cache answers exactly as a cold one.
    try checkReadable(model, token);
    const cache = state(model);
    const key: CacheKey = .{ .id = id, .context = include_context };
    if (cache.elements.get(key)) |bytes| return helpers.bytesResult(model, bytes);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const m = try prepare(model, token, scratch.allocator());
    // The session's plain resolver applies overrides once edits are
    // published; its context resolver always does and keeps its units.
    var resolver: Resolver = .{
        .m = m,
        .include_context = include_context,
        .apply_overrides = include_context or model.overlay.revision != 0,
        .units_resolved = include_context and cache.context_units,
    };
    const element = try resolve(&resolver, id);
    if (include_context and resolver.units_resolved) cache.context_units = true;
    var output: std.Io.Writer.Allocating = .init(scratch.allocator());
    var json: Json = .{ .writer = &output.writer };
    if (element) |e| try writeElement(&json, e) else try json.write(null);
    const result = try helpers.bytesResult(model, output.written());
    remember(model, cache, key, output.written());
    return result;
}

/// Cache a result in the owner budget. The cache is an optimisation: when
/// the budget cannot hold the copy, drop the cached entries (as a bounded TS
/// session cache evicts) and retry once, then skip caching. The read itself
/// never fails for it.
fn remember(model: *Owner, cache: *State, key: CacheKey, bytes: []const u8) void {
    const allocator = model.budget.allocator();
    for (0..2) |attempt| {
        if (attempt == 1) cache.evictElements(allocator);
        const owned = allocator.dupe(u8, bytes) catch continue;
        cache.elements.put(allocator, key, owned) catch {
            allocator.free(owned);
            continue;
        };
        return;
    }
}

/// TS session getElementData(id, { includeContext }): JSON
/// IfcElementDataSnapshot without renderAnchor, or null for a missing entity.
/// Results are cached per revision until clear_cache, as in the session.
pub export fn slopifc_native_edit_get_element_data(owner: ?*Owner, id: u64, flags: u32, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    if (flags & ~flag_include_context != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, elementQuery, .{ id, flags & flag_include_context != 0, token });
}

fn identityQuery(model: *Owner, context: *Context, id: u64, include_description: bool) !*Result {
    try checkId(id, context);
    if (model.overlay.pending != null) return error.TransactionActive;
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const m: Model = .{ .owner = model, .schema = model.schema, .index = undefined, .s = scratch.allocator() };
    var output: std.Io.Writer.Allocating = .init(scratch.allocator());
    var json: Json = .{ .writer = &output.writer };
    if (try readIdentity(m, id, include_description)) |identity| {
        try json.beginObject();
        try json.objectField("expressID");
        try writeId(&json, id);
        try json.objectField("identity");
        try writeIdentity(&json, identity);
        try json.endObject();
    } else try json.write(null);
    return helpers.bytesResult(model, output.written());
}

/// TS session getElementIdentity(id, { includeDescription }): JSON
/// { expressID, identity } without renderAnchor, or null. Uncached.
pub export fn slopifc_native_edit_get_element_identity(owner: ?*Owner, id: u64, flags: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    if (flags & ~flag_include_description != 0) return abi.fail(err_out, error.InvalidArgument, .{});
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, identityQuery, .{ id, flags & flag_include_description != 0 });
}

fn editContextQuery(model: *Owner, context: *Context, id: u64, token: ?*Cancellation) !*Result {
    try checkId(id, context);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const s = scratch.allocator();
    const m = try prepare(model, token, s);
    const cache = &model.element_data;
    const revision = model.overlay.revision;
    const product = m.ent(id);
    const type_object: ?Ent = if (product) |p| (if (m.index.edgesFor(m.rowOf(p).?).first(.type_assignment)) |row| m.at(row) else null) else null;
    // TS header: class, predefined type and type name.
    var predefined = try m.contextText(product, "PredefinedType");
    if (predefined.len == 0 or std.mem.eql(u8, predefined, "NOTDEFINED")) predefined = try m.contextText(type_object, "PredefinedType");
    if (std.mem.eql(u8, predefined, "USERDEFINED")) {
        predefined = try m.contextText(product, "ObjectType");
        if (predefined.len == 0) predefined = try m.contextText(type_object, "ElementType");
        if (predefined.len == 0) predefined = "USERDEFINED";
    }
    const class_id = if (product) |p| p.t else m.schema.entityIndex("IFCPRODUCT").?;
    const class = model.store.opaqueTypeName(class_id) orelse inspect.className(m.schema, class_id);
    const type_name = try m.contextText(type_object, "Name");
    // TS cache: a hit at this revision, or after an identity-only
    // publication at the previous one, keeps the cached readOnlyVersion and
    // refreshes identity with Description.
    var hit: ?EditContextEntry = null;
    if (cache.contexts.get(id)) |previous| {
        var identity_only = false;
        if (revision != 0 and previous.revision == revision - 1) if (model.last_change) |last| {
            const change = last.view.change;
            const touched = if (change.touched_ids) |ptr| ptr[0..@intCast(change.touched_count)] else &.{};
            if (change.revision == revision and change.semantics_changed == 0 and change.geometry_changed == 0 and touched.len != 0) {
                const product_type = m.schema.entityIndex("IFCPRODUCT").?;
                identity_only = for (touched) |target| {
                    const e = m.ent(target) orelse break false;
                    if (!m.schema.isA(e.t, product_type)) break false;
                } else true;
            }
        };
        if (previous.revision == revision or identity_only) hit = previous;
    }
    // A hit reuses only readOnlyVersion and adds Description to identity.
    // TS reuses the rest of the cached value. Recomputing it is deliberate
    // and gives the same output: an identity-only publication touches only
    // IfcProduct rows, and none of the units, precision, classifications,
    // property units or element data read any product row other than this
    // element's own identity.
    var resolver: Resolver = .{ .m = m, .include_context = true, .apply_overrides = true, .units_resolved = false };
    var data = try resolve(&resolver, id);
    if (hit != null) if (data) |*d| {
        d.identity = (try readIdentity(m, id, true)).?;
    };
    const precision = try modelPrecision(m);
    // TS classifications: IfcRelAssociatesClassification rows naming the
    // product or its type.
    const Classification = struct { name: []const u8, value: []const u8 };
    var classifications: std.ArrayList(Classification) = .empty;
    for (try m.byType("IFCRELASSOCIATESCLASSIFICATION", false)) |relation_id| {
        const relation = m.ent(relation_id);
        const related = try named.refs(m.get(relation, "RelatedObjects"), s);
        const matches = for (related) |target| {
            if (target == id or (type_object != null and target == type_object.?.id)) break true;
        } else false;
        if (!matches) continue;
        const relating = try named.refs(m.get(relation, "RelatingClassification"), s);
        const classification = m.ent(if (relating.len > 0) relating[0] else 0);
        const sources = try named.refs(m.get(classification, "ReferencedSource"), s);
        const source = m.ent(if (sources.len > 0) sources[0] else 0);
        const source_name = try m.contextText(source, "Name");
        var code = try m.contextText(classification, "Identification");
        if (code.len == 0) code = try m.contextText(classification, "ItemReference");
        const label = try m.contextText(classification, "Name");
        const value = if (code.len != 0 and label.len != 0) try std.fmt.allocPrint(s, "{s} · {s}", .{ code, label }) else if (code.len != 0) code else label;
        try classifications.append(s, .{ .name = if (source_name.len != 0) source_name else "Classification", .value = value });
    }
    const units = try projectUnits(m, true);
    // TS propertyUnits: `${set}:${property}` for every property of each
    // property set in the resolved data.
    var property_units: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    if (data) |d| for (d.property_sets) |set| {
        if (set.kind != .property_set) continue;
        for (try named.refs(m.get(m.ent(set.id), "HasProperties"), s)) |property_id| {
            const property = m.ent(property_id);
            const unit_refs = try named.refs(m.get(property, "Unit"), s);
            const symbol = try unitSymbol(m, m.ent(if (unit_refs.len > 0) unit_refs[0] else 0), .{});
            const measure = try measureUnit(m, m.get(property, "NominalValue"));
            const key = try std.fmt.allocPrint(s, "{d}:{d}", .{ set.id, property_id });
            try property_units.put(s, key, symbol orelse units.get(measure) orelse "");
        }
    };
    const read_only_version = if (hit) |previous| previous.read_only_version else revision;
    // Record the entry: a hit keeps its insertion position, a fresh read
    // evicts the oldest entries past 64.
    const allocator = model.budget.allocator();
    try cache.contexts.ensureUnusedCapacity(allocator, 1);
    cache.contexts.putAssumeCapacity(id, .{ .revision = revision, .read_only_version = read_only_version });
    if (hit == null) while (cache.contexts.count() > 64) cache.contexts.orderedRemoveAt(0);

    var output: std.Io.Writer.Allocating = .init(s);
    var json: Json = .{ .writer = &output.writer };
    try json.beginObject();
    try json.objectField("ifcClass");
    try json.write(class);
    try json.objectField("predefinedType");
    try json.write(predefined);
    try json.objectField("typeName");
    try json.write(type_name);
    try json.objectField("schema");
    try json.write(model.committedReader().file.schema());
    try json.objectField("revision");
    try writeId(&json, revision);
    try json.objectField("readOnlyVersion");
    try writeId(&json, read_only_version);
    try json.objectField("propertyUnits");
    try json.beginObject();
    for (property_units.keys(), property_units.values()) |key, value| {
        try json.objectField(key);
        try json.write(value);
    }
    try json.endObject();
    try json.objectField("precision");
    try json.write(precision);
    try json.objectField("units");
    try json.beginObject();
    for (units.keys(), units.values()) |key, value| {
        try json.objectField(key);
        try json.write(value);
    }
    try json.endObject();
    if (data) |d| {
        try json.objectField("data");
        try writeElement(&json, d);
    }
    try json.objectField("classifications");
    try json.beginArray();
    for (classifications.items) |entry| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(entry.name);
        try json.objectField("value");
        try json.write(entry.value);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    return helpers.bytesResult(model, output.written());
}

/// TS session getEditContext(id): JSON IfcEditContext. `data` is absent for
/// a missing entity, as TS leaves it undefined.
pub export fn slopifc_native_edit_get_edit_context(owner: ?*Owner, id: u64, token: ?*Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    helpers.clearOut(out);
    var context: Context = .{};
    return (helpers.Query{ .owner = owner, .out = out, .err_out = err_out }).run(&context, editContextQuery, .{ id, token });
}

/// TS session clearCache(): drop cached element data and the context
/// resolver's units. Returned results stay valid.
pub export fn slopifc_native_edit_clear_cache(owner: ?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return abi.fail(err_out, err, .{});
    const cache = state(model);
    cache.clearElements(model.budget.allocator());
    return .ok;
}
