//! E2 (docs/plans/grasshopper-edit.md, sections 3.3, 3.4 and 6.2): frozen
//! bases, overlays over them and the edit list v1 engine.
//!
//! An edit list is a set of assertions about cells of the unedited base.
//! `apply_edit_list` canonicalizes each layer, resolves targets against the
//! base, validates, expands every edit to the cells it covers, decides each
//! cell (one-layer rules, then layer order, then fills), plans the writes the
//! final cells need, and lowers them through the M5 helpers (`properties.Batch`)
//! in one staged transaction with one publication. GlobalIds come from a
//! role-aware source derived from the seed, so the output depends only on the
//! base, the final cells and the seed.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const named = @import("native_edit_named.zig");
const edit = @import("edit/overlay.zig");
const properties = @import("edit/properties.zig");
const requests = @import("edit/helper_requests.zig");
const checks = @import("edit/checks.zig");
const safe = @import("edit/safe_delete.zig");
const delete_check = @import("edit/delete_check.zig");
const reference = @import("edit/reference_index.zig");
const lazy = @import("parser/lazy_value.zig");
const values = edit.values;
const Value = values.Value;
const Owner = session.Owner;
const Result = session.Result;
const Bytes = session.Bytes;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const c_allocator = session.a;

/// Edit ABI feature bits 22 and 23 (bindings.md, feature bit and status registry).
pub const feature_overlay_base: u64 = 1 << 22;
pub const feature_edit_list_v1: u64 = 1 << 23;
pub const features = feature_overlay_base | feature_edit_list_v1;

pub const result_kind: u32 = 9;
pub const flag_skip_refused: u32 = 1 << 0;
pub const flag_seed: u32 = 1 << 1;
pub const domain = "slopifc.edit-list/1";

// ---------------------------------------------------------------- edit list v1

pub const Op = enum { set_attribute, set_property, remove_property_set, delete_element };
pub const Scope = enum { only_this, shared };
pub const Local = struct { digest: [32]u8, id: u64 };
pub const Target = struct { guid: ?[]const u8 = null, local: ?Local = null };
pub const Entry = struct {
    op: Op,
    target: Target,
    attribute: []const u8 = "",
    pset: []const u8 = "",
    property: []const u8 = "",
    value: Value = .omitted,
    value_type: ?[]const u8 = null,
    scope: Scope = .only_this,
    fill: bool = false,
    /// A real that is not finite: refused with value_kind, not a parse error.
    bad_value: bool = false,
};

fn getField(object: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    return object.get(key);
}
fn expectString(v: std.json.Value) ![]const u8 {
    return if (v == .string) v.string else error.InvalidArgument;
}
fn decimal(comptime T: type, v: std.json.Value) !T {
    return switch (v) {
        .string => |s| std.fmt.parseInt(T, s, 10) catch error.InvalidArgument,
        .integer => |n| std.math.cast(T, n) orelse error.InvalidArgument,
        .number_string => |s| std.fmt.parseInt(T, s, 10) catch error.InvalidArgument,
        else => error.InvalidArgument,
    };
}
fn checkKeys(object: std.json.ObjectMap, allowed: []const []const u8) !void {
    var it = object.iterator();
    while (it.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, name, entry.key_ptr.*)) break;
        } else return error.InvalidArgument;
    }
}

/// value wire v1 kinds as JSON: {"kind", "value"} and {"kind":"typed","type","value"}.
fn parseValue(arena: Allocator, v: std.json.Value, entry: *Entry, depth: u8) !Value {
    if (v != .object) return error.InvalidArgument;
    const object = v.object;
    const kind = try expectString(getField(object, "kind") orelse return error.InvalidArgument);
    if (std.mem.eql(u8, kind, "typed")) {
        if (depth != 0) return error.InvalidArgument;
        try checkKeys(object, &.{ "kind", "type", "value" });
        const name = try expectString(getField(object, "type") orelse return error.InvalidArgument);
        if (!values.identifier(name)) return error.InvalidArgument;
        const inner = try arena.create(Value);
        inner.* = try parseValue(arena, getField(object, "value") orelse return error.InvalidArgument, entry, depth + 1);
        if (inner.* == .omitted) return error.InvalidArgument;
        return .{ .typed = .{ .name = try std.ascii.allocUpperString(arena, name), .value = inner } };
    }
    if (std.mem.eql(u8, kind, "omitted")) {
        try checkKeys(object, &.{"kind"});
        return .omitted;
    }
    try checkKeys(object, &.{ "kind", "value" });
    const payload = getField(object, "value") orelse return error.InvalidArgument;
    if (std.mem.eql(u8, kind, "string")) {
        const text = try expectString(payload);
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
        return .{ .string = try arena.dupe(u8, text) };
    }
    if (std.mem.eql(u8, kind, "integer")) return .{ .integer = try decimal(i64, payload) };
    if (std.mem.eql(u8, kind, "real64")) {
        const number: f64 = switch (payload) {
            .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidArgument,
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => return error.InvalidArgument,
        };
        if (!std.math.isFinite(number)) {
            entry.bad_value = true;
            return .{ .real64 = 0 };
        }
        return .{ .real64 = number };
    }
    if (std.mem.eql(u8, kind, "boolean")) {
        if (payload != .bool) return error.InvalidArgument;
        return .{ .boolean = payload.bool };
    }
    if (std.mem.eql(u8, kind, "logical")) {
        const text = try expectString(payload);
        if (std.mem.eql(u8, text, "true")) return .{ .logical = .true_ };
        if (std.mem.eql(u8, text, "false")) return .{ .logical = .false_ };
        if (std.mem.eql(u8, text, "unknown")) return .{ .logical = .unknown };
        return error.InvalidArgument;
    }
    if (std.mem.eql(u8, kind, "enumeration")) {
        const text = try expectString(payload);
        if (!values.identifier(text)) return error.InvalidArgument;
        return .{ .enumeration = try std.ascii.allocUpperString(arena, text) };
    }
    return error.InvalidArgument;
}

fn parseTarget(arena: Allocator, v: std.json.Value) !Target {
    if (v != .object) return error.InvalidArgument;
    try checkKeys(v.object, &.{ "guid", "local" });
    var target: Target = .{};
    if (getField(v.object, "guid")) |guid| {
        const text = try expectString(guid);
        if (text.len == 0) return error.InvalidArgument;
        target.guid = try arena.dupe(u8, text);
    }
    if (getField(v.object, "local")) |local| {
        if (local != .object) return error.InvalidArgument;
        try checkKeys(local.object, &.{ "digest", "id" });
        const digest_text = try expectString(getField(local.object, "digest") orelse return error.InvalidArgument);
        var digest: [32]u8 = undefined;
        if (digest_text.len != 64) return error.InvalidArgument;
        _ = std.fmt.hexToBytes(&digest, digest_text) catch return error.InvalidArgument;
        const id = try decimal(u64, getField(local.object, "id") orelse return error.InvalidArgument);
        if (id == 0) return error.InvalidArgument;
        target.local = .{ .digest = digest, .id = id };
    }
    if (target.guid == null and target.local == null) return error.InvalidArgument;
    return target;
}

pub const ParseFailure = struct { entry: ?usize = null };

/// Parse one edit list v1 document. Shape errors refuse the whole call.
/// Entries own their text in `arena`. The JSON tree lives in an arena over
/// `scratch`, freed on return: a tree costs several KiB per entry, which dominated the
/// engine's peak on long lists.
pub fn parseList(arena: Allocator, scratch: Allocator, bytes: []const u8, failure: *ParseFailure) ![]Entry {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidArgument;
    var tree: std.heap.ArenaAllocator = .init(scratch);
    defer tree.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, tree.allocator(), bytes, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidArgument;
    if (root != .object) return error.InvalidArgument;
    try checkKeys(root.object, &.{ "edits", "version" });
    if ((try decimal(u32, getField(root.object, "version") orelse return error.InvalidArgument)) != 1) return error.InvalidArgument;
    const list = getField(root.object, "edits") orelse return error.InvalidArgument;
    if (list != .array) return error.InvalidArgument;
    const out = try arena.alloc(Entry, list.array.items.len);
    for (list.array.items, out, 0..) |item, *slot, i| {
        failure.entry = i;
        slot.* = try parseEntry(arena, item);
    }
    failure.entry = null;
    return out;
}

fn parseEntry(arena: Allocator, v: std.json.Value) !Entry {
    if (v != .object) return error.InvalidArgument;
    const object = v.object;
    try checkKeys(object, &.{ "attribute", "fill", "op", "property", "pset", "scope", "target", "value", "valueType" });
    const op = std.meta.stringToEnum(Op, try expectString(getField(object, "op") orelse return error.InvalidArgument)) orelse return error.InvalidArgument;
    var entry: Entry = .{ .op = op, .target = try parseTarget(arena, getField(object, "target") orelse return error.InvalidArgument) };
    if (getField(object, "scope")) |scope| entry.scope = std.meta.stringToEnum(Scope, try expectString(scope)) orelse return error.InvalidArgument;
    if (getField(object, "fill")) |fill| {
        if (fill != .bool) return error.InvalidArgument;
        entry.fill = fill.bool;
    }
    const has = struct {
        fn f(o: std.json.ObjectMap, key: []const u8) bool {
            return o.get(key) != null;
        }
    }.f;
    switch (op) {
        .set_attribute => {
            if (has(object, "pset") or has(object, "property") or has(object, "valueType") or entry.scope != .only_this) return error.InvalidArgument;
            entry.attribute = try arena.dupe(u8, try expectString(getField(object, "attribute") orelse return error.InvalidArgument));
            if (entry.attribute.len == 0) return error.InvalidArgument;
            entry.value = try parseValue(arena, getField(object, "value") orelse return error.InvalidArgument, &entry, 0);
        },
        .set_property => {
            if (has(object, "attribute")) return error.InvalidArgument;
            entry.pset = try arena.dupe(u8, try expectString(getField(object, "pset") orelse return error.InvalidArgument));
            entry.property = try arena.dupe(u8, try expectString(getField(object, "property") orelse return error.InvalidArgument));
            if (entry.pset.len == 0 or entry.property.len == 0) return error.InvalidArgument;
            entry.value = try parseValue(arena, getField(object, "value") orelse return error.InvalidArgument, &entry, 0);
            if (getField(object, "valueType")) |value_type| {
                const text = try expectString(value_type);
                if (!values.identifier(text)) return error.InvalidArgument;
                entry.value_type = try std.ascii.allocUpperString(arena, text);
            }
        },
        .remove_property_set => {
            if (has(object, "attribute") or has(object, "property") or has(object, "value") or has(object, "valueType") or entry.scope != .only_this or entry.fill) return error.InvalidArgument;
            entry.pset = try arena.dupe(u8, try expectString(getField(object, "pset") orelse return error.InvalidArgument));
            if (entry.pset.len == 0) return error.InvalidArgument;
        },
        .delete_element => {
            if (has(object, "attribute") or has(object, "pset") or has(object, "property") or has(object, "value") or has(object, "valueType") or entry.scope != .only_this or entry.fill) return error.InvalidArgument;
        },
    }
    return entry;
}

/// ECMAScript Number.prototype.toString spelling of the shortest decimal
/// that round-trips, except that -0 is kept as "-0".
pub fn formatReal(buffer: []u8, number: f64) ![]const u8 {
    if (number == 0) return if (std.math.signbit(number)) "-0" else "0";
    var scratch: [64]u8 = undefined;
    const sci = try std.fmt.bufPrint(&scratch, "{e}", .{number});
    var rest = sci;
    const negative = rest[0] == '-';
    if (negative) rest = rest[1..];
    const e = std.mem.indexOfScalar(u8, rest, 'e') orelse return error.InvalidArgument;
    var digits_buffer: [32]u8 = undefined;
    var k: usize = 0;
    for (rest[0..e]) |c| if (c != '.') {
        digits_buffer[k] = c;
        k += 1;
    };
    // Trim trailing zeros of the mantissa (shortest form never has them, but be exact).
    while (k > 1 and digits_buffer[k - 1] == '0') k -= 1;
    const digits = digits_buffer[0..k];
    const exponent = try std.fmt.parseInt(i32, rest[e + 1 ..], 10);
    const n: i32 = exponent + 1;
    var out: std.Io.Writer = .fixed(buffer);
    if (negative) try out.writeByte('-');
    const ki: i32 = @intCast(k);
    if (ki <= n and n <= 21) {
        try out.writeAll(digits);
        for (0..@intCast(n - ki)) |_| try out.writeByte('0');
    } else if (0 < n and n <= 21) {
        try out.writeAll(digits[0..@intCast(n)]);
        try out.writeByte('.');
        try out.writeAll(digits[@intCast(n)..]);
    } else if (-6 < n and n <= 0) {
        try out.writeAll("0.");
        for (0..@intCast(-n)) |_| try out.writeByte('0');
        try out.writeAll(digits);
    } else {
        try out.writeByte(digits[0]);
        if (k > 1) {
            try out.writeByte('.');
            try out.writeAll(digits[1..]);
        }
        try out.print("e{s}{d}", .{ if (n - 1 >= 0) "+" else "-", @abs(n - 1) });
    }
    return out.buffered();
}

fn writeValue(json: *std.json.Stringify, value: Value) !void {
    var buffer: [64]u8 = undefined;
    try json.beginObject();
    switch (value) {
        .typed => |typed| {
            try json.objectField("kind");
            try json.write("typed");
            try json.objectField("type");
            try json.write(typed.name);
            try json.objectField("value");
            try writeValue(json, typed.value.*);
        },
        .omitted => {
            try json.objectField("kind");
            try json.write("omitted");
        },
        else => {
            try json.objectField("kind");
            try json.write(@tagName(value));
            try json.objectField("value");
            switch (value) {
                .string => |s| try json.write(s),
                .integer => |n| try json.write(try std.fmt.bufPrint(&buffer, "{d}", .{n})),
                .real64 => |n| try json.write(try formatReal(&buffer, n)),
                .boolean => |b| try json.write(b),
                .logical => |l| try json.write(switch (l) {
                    .true_ => "true",
                    .false_ => "false",
                    .unknown => "unknown",
                }),
                .enumeration => |s| try json.write(s),
                else => return error.InvalidArgument,
            }
        },
    }
    try json.endObject();
}

fn writeEntry(json: *std.json.Stringify, entry: Entry) !void {
    var buffer: [64]u8 = undefined;
    try json.beginObject();
    if (entry.op == .set_attribute) {
        try json.objectField("attribute");
        try json.write(entry.attribute);
    }
    try json.objectField("fill");
    try json.write(entry.fill);
    try json.objectField("op");
    try json.write(@tagName(entry.op));
    if (entry.op == .set_property) {
        try json.objectField("property");
        try json.write(entry.property);
    }
    if (entry.op == .set_property or entry.op == .remove_property_set) {
        try json.objectField("pset");
        try json.write(entry.pset);
    }
    try json.objectField("scope");
    try json.write(@tagName(entry.scope));
    try json.objectField("target");
    try json.beginObject();
    if (entry.target.guid) |guid| {
        try json.objectField("guid");
        try json.write(guid);
    }
    if (entry.target.local) |local| {
        try json.objectField("local");
        try json.beginObject();
        try json.objectField("digest");
        try json.write(&std.fmt.bytesToHex(local.digest, .lower));
        try json.objectField("id");
        try json.write(try std.fmt.bufPrint(&buffer, "{d}", .{local.id}));
        try json.endObject();
    }
    try json.endObject();
    if (entry.op == .set_attribute or entry.op == .set_property) {
        try json.objectField("value");
        if (entry.bad_value) {
            // Never canonical: keep the shape so the refusal still reports it.
            try json.beginObject();
            try json.objectField("kind");
            try json.write("real64");
            try json.objectField("value");
            try json.write("NaN");
            try json.endObject();
        } else try writeValue(json, entry.value);
    }
    if (entry.value_type) |value_type| {
        try json.objectField("valueType");
        try json.write(value_type);
    }
    try json.endObject();
}

/// Canonical bytes of one entry: sorted keys, no insignificant whitespace.
pub fn canonicalEntry(a: Allocator, entry: Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeEntry(&json, entry) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}
fn canonicalValue(a: Allocator, value: Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeValue(&json, value) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}

fn lessBytes(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.order(u8, l, r) == .lt;
}

/// Canonical edit list v1 document: entries sorted by their canonical bytes.
pub fn canonicalList(a: Allocator, bytes: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    var failure: ParseFailure = .{};
    const entries = try parseList(s, a, bytes, &failure);
    const encoded = try s.alloc([]const u8, entries.len);
    for (entries, encoded) |entry, *slot| slot.* = try canonicalEntry(s, entry);
    std.mem.sortUnstable([]const u8, encoded, {}, lessBytes);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"edits\":[") catch return error.OutOfMemory;
    for (encoded, 0..) |item, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll(item) catch return error.OutOfMemory;
    }
    w.writeAll("],\"version\":1}") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------- outcomes

pub const Outcome = enum(u32) { applied = 1, unchanged = 2, overridden = 3, duplicate = 4, skipped = 5, refused = 6 };
pub const Reason = enum(u32) {
    none = 0,
    unresolved_target = 1,
    ambiguous_target = 2,
    /// Retired with E9: a later layer reads the state the earlier ones left, so an element an
    /// earlier layer deleted is `unresolved_target`. The value stays reserved.
    target_deleted_upstream = 3,
    conflict = 4,
    not_editable = 5,
    value_kind = 6,
    quantity_unsupported = 7,
    owner_history_required = 8,
    /// Retired with E9, which lowers Remove Property Set and Delete Element. Reserved.
    not_supported = 9,
};

/// One input edit's outcome, in layer then input order.
pub const OutcomeView = extern struct {
    layer: u32,
    index: u32,
    outcome: Outcome,
    reason: Reason,
    /// The resolved base entity, or 0.
    entity: u64,
    /// duplicate: the input index it collapsed into; conflict: the first
    /// other input index; otherwise UINT64_MAX.
    related: u64,
    /// Number of upstream edits this edit took a cell from.
    overrides_upstream: u32,
    reserved: u32 = 0,
};

pub const ListView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ListView),
    reserved: u64 = 0,
    /// 1 when the model was published (or left unchanged) and frozen.
    emitted: u32 = 0,
    reserved_emitted: u32 = 0,
    revision: u64 = 0,
    applied: u64 = 0,
    unchanged: u64 = 0,
    overridden: u64 = 0,
    duplicate: u64 = 0,
    skipped: u64 = 0,
    refused: u64 = 0,
    outcomes: ?[*]const OutcomeView = null,
    outcome_count: u64 = 0,
    affected_products: ?[*]const u64 = null,
    affected_count: u64 = 0,
    report: Bytes = .{},
};

comptime {
    // Mirrored by the SLOPIFC_LAYOUT_ASSERT block in slopifc_native.h.
    std.debug.assert(@sizeOf(OutcomeView) == 40 and @sizeOf(ListView) == 128 and @offsetOf(ListView, "report") == 112);
}

/// Owned by a result of kind 9 (`result_kind`).
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    view: ListView = .{},
    outcomes: []OutcomeView = &.{},
    affected: []u64 = &.{},
    json: []u8 = &.{},

    fn create() !*Report {
        const self = try c_allocator.create(Report);
        self.* = .{ .arena = .init(c_allocator) };
        return self;
    }
    pub fn destroy(self: *Report) void {
        self.arena.deinit();
        c_allocator.destroy(self);
    }
    fn finish(self: *Report) void {
        const v = &self.view;
        v.outcomes = if (self.outcomes.len == 0) null else self.outcomes.ptr;
        v.outcome_count = self.outcomes.len;
        v.affected_products = if (self.affected.len == 0) null else self.affected.ptr;
        v.affected_count = self.affected.len;
        v.report = .from(self.json);
    }
};

// ---------------------------------------------------------------- engine types

const CellKind = enum(u8) { attribute, property, presence, element };
const Rank = enum(u8) { shared = 1, specific = 2, remove = 3, delete = 4 };

const Assertion = struct { edit: u32, layer: u32, rank: Rank, fill: bool };

const Cell = struct {
    kind: CellKind,
    holder: u64,
    attribute: u32 = 0,
    pset: []const u8 = "",
    property: []const u8 = "",
    assertions: std.ArrayList(Assertion) = .empty,
    /// Decided winner (an index into assertions), or null for the base value.
    winner: ?u32 = null,
    needs_write: bool = false,
};

const EditState = struct {
    entry: Entry,
    layer: u32,
    index: u32,
    canonical: []const u8,
    value_key: []const u8,
    entity: u64 = 0,
    reason: Reason = .none,
    detail: ?[]const u8 = null,
    candidates: []const u64 = &.{},
    conflicts: std.ArrayList(u32) = .empty,
    cells: std.ArrayList(u32) = .empty,
    // Decision results.
    won: u32 = 0,
    won_write: u32 = 0,
    duplicate_of: ?u32 = null,
    skipped: bool = false,

    fn refused(self: *const EditState) bool {
        return self.reason != .none;
    }
};

pub const Mode = enum { fail, skip };
pub const RunOptions = struct {
    mode: Mode = .fail,
    seed: [16]u8 = @splat(0),
    cancellation: ?*Cancellation = null,
    /// Tests only: request `cancellation` at the n-th engine checkpoint.
    cancel_at: ?*CancelAt = null,
};

pub const CancelAt = struct { at: u32, seen: u32 = 0 };

/// One engine cancellation point. `cancel_at` lets tests cancel mid-call at
/// each point in turn.
fn checkpoint(options: *const RunOptions) error{Cancelled}!void {
    if (options.cancel_at) |hook| {
        hook.seen += 1;
        if (hook.seen == hook.at) if (options.cancellation) |token| token.requested.store(1, .release);
    }
    try Cancellation.check(options.cancellation);
}

// ---------------------------------------------------------------- base graph

const SetRef = struct { id: u64, name: []const u8 };
const PropRef = struct { id: u64, name: []const u8, single: bool, raw: ?[]const u8 };
const Users = struct { types: []const u64, occurrences: []const u64, rels: []const u64, other_holders: bool };

fn uniqueSorted(ids: []u64) usize {
    if (ids.len == 0) return 0;
    var n: usize = 1;
    for (ids[1..]) |id| if (id != ids[n - 1]) {
        ids[n] = id;
        n += 1;
    };
    return n;
}

/// Committed reads of the unedited base (revision zero), cached per run.
const Graph = struct {
    model: *Owner,
    o: *edit.EditOverlay,
    base: edit.Base,
    a: Allocator,
    sets_of: std.AutoHashMapUnmanaged(u64, []const SetRef) = .empty,
    props_of: std.AutoHashMapUnmanaged(u64, []const PropRef) = .empty,
    users_of: std.AutoHashMapUnmanaged(u64, Users) = .empty,
    types_of: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    occurrences_of: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    keys: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    shared_records: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    relations: std.AutoHashMapUnmanaged(u64, Relation) = .empty,

    /// An IfcRelDefinesBy* record. RelatedObjects can hold every element of the
    /// model and is asked about once per element, so it is parsed once.
    const Relation = struct {
        /// Sorted.
        members: []const u64,
        relating: []const u64,

        fn has(self: Relation, id: u64) bool {
            return std.sort.binarySearch(u64, self.members, id, order) != null;
        }
        fn order(id: u64, member: u64) std.math.Order {
            return std.math.order(id, member);
        }
    };

    fn typeOf(self: *Graph, id: u64) ?u16 {
        return named.typeOf(self.model, id);
    }
    fn isA(self: *Graph, id: u64, name: []const u8) bool {
        const t = self.typeOf(id) orelse return false;
        return reference.isA(self.base, t, name);
    }
    fn text(self: *Graph, id: u64) ?[]const u8 {
        return properties.record(self.o, self.base, id) catch null;
    }
    fn attr(self: *Graph, id: u64, index: usize) ?[]const u8 {
        return edit.EditOverlay.attr(self.text(id) orelse return null, index);
    }
    fn refsAt(self: *Graph, id: u64, index: usize) ![]const u64 {
        const raw = self.attr(id, index) orelse return &.{};
        return properties.references(self.a, raw) catch |err| switch (err) {
            error.OutOfMemory => err,
            else => &.{},
        };
    }
    fn relation(self: *Graph, id: u64) !Relation {
        const slot = try self.relations.getOrPut(self.a, id);
        if (slot.found_existing) return slot.value_ptr.*;
        errdefer _ = self.relations.remove(id);
        const members = try self.a.dupe(u64, try self.refsAt(id, 4));
        std.mem.sortUnstable(u64, members, {}, std.sort.asc(u64));
        slot.value_ptr.* = .{ .members = members, .relating = try self.refsAt(id, 5) };
        return slot.value_ptr.*;
    }
    /// Membership without copying the list.
    fn refsContain(self: *Graph, id: u64, index: usize, target: u64) bool {
        const raw = self.attr(id, index) orelse return false;
        return properties.referencesContain(raw, target) catch false;
    }
    fn str(self: *Graph, id: u64, index: usize) ?[]const u8 {
        return helpers.stringAttribute(self.model, id, index, self.a);
    }
    fn holders(self: *Graph, id: u64) ![]const u64 {
        return self.o.referenceHolders(self.base, id, self.a);
    }
    /// Whether more than one record holds `id`. Cached: exporters share one
    /// property record across thousands of sets, and each set's planning
    /// asks, so an uncached holder list per set grows with sets × holders.
    fn sharedRecord(self: *Graph, id: u64) !bool {
        if (self.shared_records.get(id)) |cached| return cached;
        const list = try self.holders(id);
        const shared = list.len > 1;
        self.a.free(list);
        try self.shared_records.put(self.a, id, shared);
        return shared;
    }
    fn contains(ids: []const u64, id: u64) bool {
        return std.mem.indexOfScalar(u64, ids, id) != null;
    }
    fn isType(self: *Graph, id: u64) bool {
        return self.isA(id, "IFCTYPEOBJECT");
    }
    fn isOccurrence(self: *Graph, id: u64) bool {
        return self.isA(id, "IFCPRODUCT");
    }
    /// Own sets of an occurrence (through IfcRelDefinesByProperties) or a type.
    fn setsOf(self: *Graph, holder: u64) ![]const SetRef {
        if (self.sets_of.get(holder)) |cached| return cached;
        var out: std.ArrayList(SetRef) = .empty;
        if (self.isType(holder)) {
            for (try self.refsAt(holder, 5)) |set| try out.append(self.a, .{ .id = set, .name = self.str(set, 2) orelse "" });
        } else {
            for (try self.holders(holder)) |rel| {
                if (!self.isA(rel, "IFCRELDEFINESBYPROPERTIES")) continue;
                const found = try self.relation(rel);
                if (!found.has(holder)) continue;
                for (found.relating) |set| {
                    if (!self.isA(set, "IFCPROPERTYSETDEFINITION")) continue;
                    for (out.items) |known| {
                        if (known.id == set) break;
                    } else try out.append(self.a, .{ .id = set, .name = self.str(set, 2) orelse "" });
                }
            }
        }
        try self.sets_of.put(self.a, holder, out.items);
        return out.items;
    }
    const SetLookup = union(enum) { none, one: u64, ambiguous };
    fn ownSet(self: *Graph, holder: u64, name: []const u8) !SetLookup {
        var found: SetLookup = .none;
        for (try self.setsOf(holder)) |set| {
            if (!std.mem.eql(u8, set.name, name)) continue;
            switch (found) {
                .none => found = .{ .one = set.id },
                .one => |id| if (id != set.id) return .ambiguous,
                .ambiguous => {},
            }
        }
        return found;
    }
    fn typesOf(self: *Graph, occurrence: u64) ![]const u64 {
        if (self.types_of.get(occurrence)) |cached| return cached;
        var out: std.ArrayList(u64) = .empty;
        for (try self.holders(occurrence)) |rel| {
            if (!self.isA(rel, "IFCRELDEFINESBYTYPE")) continue;
            const found = try self.relation(rel);
            if (!found.has(occurrence)) continue;
            for (found.relating) |t| if (!contains(out.items, t)) try out.append(self.a, t);
        }
        std.mem.sortUnstable(u64, out.items, {}, std.sort.asc(u64));
        try self.types_of.put(self.a, occurrence, out.items);
        return out.items;
    }
    /// The type set an occurrence inherits `name` from.
    fn typeSet(self: *Graph, occurrence: u64, name: []const u8) !SetLookup {
        var found: SetLookup = .none;
        for (try self.typesOf(occurrence)) |t| {
            switch (try self.ownSet(t, name)) {
                .none => {},
                .ambiguous => return .ambiguous,
                .one => |id| switch (found) {
                    .none => found = .{ .one = id },
                    .one => |previous| if (previous != id) return .ambiguous,
                    .ambiguous => {},
                },
            }
        }
        return found;
    }
    fn typeOwner(self: *Graph, occurrence: u64, set: u64) !u64 {
        for (try self.typesOf(occurrence)) |t| if (self.refsContain(t, 5, set)) return t;
        return 0;
    }
    fn occurrencesOf(self: *Graph, type_id: u64) ![]const u64 {
        if (self.occurrences_of.get(type_id)) |cached| return cached;
        var out: std.ArrayList(u64) = .empty;
        for (try self.holders(type_id)) |rel| {
            if (!self.isA(rel, "IFCRELDEFINESBYTYPE")) continue;
            if (!self.refsContain(rel, 5, type_id)) continue;
            for (try self.refsAt(rel, 4)) |id| if (!contains(out.items, id)) try out.append(self.a, id);
        }
        std.mem.sortUnstable(u64, out.items, {}, std.sort.asc(u64));
        try self.occurrences_of.put(self.a, type_id, out.items);
        return out.items;
    }
    fn propsOf(self: *Graph, set: u64) ![]const PropRef {
        if (self.props_of.get(set)) |cached| return cached;
        var out: std.ArrayList(PropRef) = .empty;
        for (try self.refsAt(set, 4)) |property| {
            const single = self.isA(property, "IFCPROPERTYSINGLEVALUE");
            try out.append(self.a, .{ .id = property, .name = self.str(property, 0) orelse "", .single = single, .raw = if (single) self.attr(property, 2) else null });
        }
        try self.props_of.put(self.a, set, out.items);
        return out.items;
    }
    const PropLookup = union(enum) { none, one: PropRef, ambiguous };
    fn prop(self: *Graph, set: u64, name: []const u8) !PropLookup {
        var found: PropLookup = .none;
        for (try self.propsOf(set)) |p| {
            if (!std.mem.eql(u8, p.name, name)) continue;
            if (found != .none) return .ambiguous;
            found = .{ .one = p };
        }
        return found;
    }
    fn usersOf(self: *Graph, set: u64) !Users {
        if (self.users_of.get(set)) |cached| return cached;
        var types: std.ArrayList(u64) = .empty;
        var occurrences: std.ArrayList(u64) = .empty;
        var rels: std.ArrayList(u64) = .empty;
        var other = false;
        for (try self.holders(set)) |holder| {
            if (self.isType(holder) and self.refsContain(holder, 5, set)) {
                if (!contains(types.items, holder)) try types.append(self.a, holder);
            } else if (self.isA(holder, "IFCRELDEFINESBYPROPERTIES") and self.refsContain(holder, 5, set)) {
                try rels.append(self.a, holder);
                try occurrences.appendSlice(self.a, try self.refsAt(holder, 4));
            } else if (!try properties.isSetMetadataHolder(self.o, self.base, holder, set)) {
                other = true;
            }
        }
        std.mem.sortUnstable(u64, types.items, {}, std.sort.asc(u64));
        // Sorted, then deduplicated: a set can reach one product through
        // several relationships.
        std.mem.sortUnstable(u64, occurrences.items, {}, std.sort.asc(u64));
        occurrences.items.len = uniqueSorted(occurrences.items);
        std.mem.sortUnstable(u64, rels.items, {}, std.sort.asc(u64));
        const users: Users = .{ .types = types.items, .occurrences = occurrences.items, .rels = rels.items, .other_holders = other };
        try self.users_of.put(self.a, set, users);
        return users;
    }
    /// Canonical key of a base entity: its GlobalId, else "#<id>".
    fn key(self: *Graph, id: u64) ![]const u8 {
        if (self.keys.get(id)) |cached| return cached;
        const value = blk: {
            const body = self.text(id) orelse break :blk try std.fmt.allocPrint(self.a, "#{d}", .{id});
            const t = self.typeOf(id) orelse break :blk try std.fmt.allocPrint(self.a, "#{d}", .{id});
            if (reference.isA(self.base, t, "IFCROOT")) if (reference.guidFromText(body)) |guid| {
                if (properties.validGlobalId(&guid)) break :blk try self.a.dupe(u8, &guid);
            };
            break :blk try std.fmt.allocPrint(self.a, "#{d}", .{id});
        };
        try self.keys.put(self.a, id, value);
        return value;
    }
};

// ---------------------------------------------------------------- engine

const Engine = struct {
    model: *Owner,
    a: Allocator,
    /// Backing allocator of the run arena, for scratch freed within a phase.
    scratch: Allocator,
    options: RunOptions,
    graph: Graph,
    layer_count: u32,
    edits: std.ArrayList(EditState) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    cell_index: std.StringHashMapUnmanaged(u32) = .empty,
    digest: [32]u8,
    owner_history: ?u64 = null,
    owner_history_known: bool = false,
    /// GlobalId targets, resolved once per run over the base and then kept current with the
    /// rows earlier layers created and retired.
    shared_guids: *const GuidMap = &empty_guids,

    fn init(model: *Owner, a: Allocator, options: RunOptions, layer_count: u32) Engine {
        var digest: [32]u8 = undefined;
        @memcpy(&digest, model.sourceDigest());
        return .{
            .model = model,
            .a = a,
            .scratch = a,
            .options = options,
            .graph = .{ .model = model, .o = &model.overlay, .base = model.base(), .a = a },
            .layer_count = layer_count,
            .digest = digest,
        };
    }

    /// One layer of a sequential run, already parsed into the run arena. Inside its engine it is
    /// layer 0; the run renumbers its rows for the report.
    fn loadEntries(self: *Engine, entries: []const Entry) !void {
        for (entries, 0..) |entry, index| {
            try self.edits.append(self.a, .{
                .entry = entry,
                .layer = 0,
                .index = @intCast(index),
                .canonical = try canonicalEntry(self.a, entry),
                .value_key = try self.valueKey(entry),
            });
        }
    }
    fn valueKey(self: *Engine, entry: Entry) ![]const u8 {
        if (entry.op != .set_attribute and entry.op != .set_property) return "";
        if (entry.bad_value) return "NaN";
        const value = try canonicalValue(self.a, entry.value);
        return if (entry.value_type) |t| try std.fmt.allocPrint(self.a, "{s}|{s}", .{ value, t }) else value;
    }

    fn refuse(self: *Engine, i: u32, reason: Reason, detail: ?[]const u8) void {
        const e = &self.edits.items[i];
        if (e.refused()) return;
        e.reason = reason;
        e.detail = detail;
    }

    // ------------------------------------------------------------ resolve

    fn resolveAll(self: *Engine) !void {
        for (self.edits.items, 0..) |*e, i| try self.resolve(@intCast(i), e);
    }
    fn resolve(self: *Engine, i: u32, e: *EditState) !void {
        const target = e.entry.target;
        if (target.guid) |guid| {
            const all = if (self.shared_guids.get(guid)) |list| list.items else &.{};
            // An earlier layer can retire a root (a replaced set, a deleted element): only live
            // rows are candidates.
            var kept: std.ArrayList(u64) = .empty;
            for (all) |id| if (self.graph.typeOf(id) != null) try kept.append(self.a, id);
            const ids = kept.items;
            if (ids.len == 1) {
                e.entity = ids[0];
                return;
            }
            if (ids.len == 0) return self.refuse(i, .unresolved_target, null);
            if (target.local) |local| {
                if (!std.mem.eql(u8, &local.digest, &self.digest)) return self.refuse(i, .unresolved_target, "source differs");
                if (Graph.contains(ids, local.id)) {
                    e.entity = local.id;
                    return;
                }
            }
            e.candidates = ids;
            return self.refuse(i, .ambiguous_target, null);
        }
        const local = target.local.?;
        if (!std.mem.eql(u8, &local.digest, &self.digest)) return self.refuse(i, .unresolved_target, "source differs");
        if (self.graph.typeOf(local.id) == null) return self.refuse(i, .unresolved_target, null);
        e.entity = local.id;
    }

    // ------------------------------------------------------------ validate

    fn validateAll(self: *Engine) !void {
        for (self.edits.items, 0..) |*e, i| {
            if (e.refused()) continue;
            try self.validate(@intCast(i), e);
        }
    }
    fn validate(self: *Engine, i: u32, e: *EditState) !void {
        const g = &self.graph;
        @import("edit/checks.zig").requireEditableType(g.base, g.typeOf(e.entity).?) catch
            return self.refuse(i, .not_editable, "opaque entity");
        const entry = e.entry;
        if (entry.bad_value) return self.refuse(i, .value_kind, "non-finite real");
        switch (entry.op) {
            .set_attribute => {
                if (!g.isA(e.entity, "IFCOBJECTDEFINITION")) return self.refuse(i, .not_editable, "not an object definition");
                const t = g.typeOf(e.entity).?;
                const schema = g.base.schema;
                const descriptor = named.attribute(schema, t, entry.attribute) orelse return self.refuse(i, .not_editable, "unknown attribute");
                if (std.mem.eql(u8, entry.attribute, "GlobalId") or std.mem.eql(u8, entry.attribute, "OwnerHistory")) return self.refuse(i, .not_editable, "identity attribute");
                if (descriptor.category == .entity or descriptor.category == .aggregate or descriptor.category == .select or descriptor.category == .unknown) return self.refuse(i, .not_editable, "reference, aggregate or SELECT attribute");
                if (!named.matches(descriptor.category, entry.value)) return self.refuse(i, .value_kind, null);
                if (entry.value == .omitted and !schema.attributeOptionalAt(t, descriptor.index)) return self.refuse(i, .value_kind, "required attribute");
                var context: abi.Context = .{};
                helpers.checkDomain(self.model, entry.value, descriptor.type_name, &context) catch return self.refuse(i, .value_kind, null);
            },
            .set_property => {
                if (std.mem.startsWith(u8, entry.pset, "Qto_")) return self.refuse(i, .quantity_unsupported, null);
                if (!g.isOccurrence(e.entity) and !g.isType(e.entity)) return self.refuse(i, .not_editable, "not a product or type object");
                switch (entry.value) {
                    .omitted, .string, .integer, .real64, .boolean, .logical, .enumeration => {},
                    .typed => |typed| {
                        if (entry.value_type) |explicit| if (!std.mem.eql(u8, explicit, typed.name)) return self.refuse(i, .value_kind, "valueType differs from the typed value");
                        const category = named.wrapperCategory(g.base.schema, typed.name) orelse return self.refuse(i, .value_kind, "not an IfcValue type");
                        if (!named.matches(category, typed.value.*)) return self.refuse(i, .value_kind, null);
                    },
                    else => return self.refuse(i, .value_kind, null),
                }
                if (entry.value_type) |explicit| {
                    const category = named.wrapperCategory(g.base.schema, explicit) orelse return self.refuse(i, .value_kind, "not an IfcValue type");
                    const payload = if (entry.value == .typed) entry.value.typed.value.* else entry.value;
                    if (!named.matches(category, payload)) return self.refuse(i, .value_kind, null);
                }
            },
            .remove_property_set => {
                if (std.mem.startsWith(u8, entry.pset, "Qto_")) return self.refuse(i, .quantity_unsupported, null);
                if (!g.isOccurrence(e.entity) and !g.isType(e.entity)) return self.refuse(i, .not_editable, "not a product or type object");
                if (g.isOccurrence(e.entity) and try g.ownSet(e.entity, entry.pset) == .none and try g.typeSet(e.entity, entry.pset) != .none)
                    return self.refuse(i, .not_editable, "inherited set");
            },
            .delete_element => {
                if (!g.isOccurrence(e.entity)) return self.refuse(i, .not_editable, "not a product");
            },
        }
    }

    // ------------------------------------------------------------ cells

    fn cellKey(self: *Engine, kind: CellKind, holder: u64, attribute: u32, pset: []const u8, property: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(self.a, @backingInt(kind));
        try out.appendSlice(self.a, std.mem.asBytes(&holder));
        try out.appendSlice(self.a, std.mem.asBytes(&attribute));
        try frame(&out, self.a, pset);
        try frame(&out, self.a, property);
        return out.items;
    }
    fn cell(self: *Engine, kind: CellKind, holder: u64, attribute: u32, pset: []const u8, property: []const u8) !u32 {
        const k = try self.cellKey(kind, holder, attribute, pset, property);
        const slot = try self.cell_index.getOrPut(self.a, k);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(self.cells.items.len);
            try self.cells.append(self.a, .{ .kind = kind, .holder = holder, .attribute = attribute, .pset = pset, .property = property });
        }
        return slot.value_ptr.*;
    }
    fn assert(self: *Engine, i: u32, c: u32, rank: Rank) !void {
        const e = &self.edits.items[i];
        for (e.cells.items) |existing| if (existing == c) return;
        try e.cells.append(self.a, c);
        try self.cells.items[c].assertions.append(self.a, .{ .edit = i, .layer = e.layer, .rank = rank, .fill = e.entry.fill });
    }

    /// The base users that a shared-scope Set Property covers, or null when
    /// the target has no set that supplies the Pset (then only-this applies).
    fn sharedUsers(self: *Engine, target: u64, pset: []const u8) !?[]const u64 {
        const g = &self.graph;
        const set = switch (try g.ownSet(target, pset)) {
            .one => |id| id,
            .ambiguous => return null,
            .none => if (g.isOccurrence(target)) switch (try g.typeSet(target, pset)) {
                .one => |id| id,
                else => return null,
            } else return null,
        };
        const users = try g.usersOf(set);
        const out = try self.a.alloc(u64, users.types.len + users.occurrences.len);
        @memcpy(out[0..users.types.len], users.types);
        @memcpy(out[users.types.len..], users.occurrences);
        return out;
    }

    fn expandAll(self: *Engine) !void {
        for (self.edits.items, 0..) |e, n| {
            const i: u32 = @intCast(n);
            if (e.refused()) continue;
            const entry = e.entry;
            switch (entry.op) {
                .set_attribute => {
                    const t = self.graph.typeOf(e.entity).?;
                    const index = named.attribute(self.graph.base.schema, t, entry.attribute).?.index;
                    try self.assert(i, try self.cell(.attribute, e.entity, index, "", ""), .specific);
                },
                .set_property => {
                    const users = if (entry.scope == .shared) try self.sharedUsers(e.entity, entry.pset) else null;
                    if (users) |list| {
                        for (list) |user| try self.assert(i, try self.cell(.property, user, 0, entry.pset, entry.property), .shared);
                    } else try self.assert(i, try self.cell(.property, e.entity, 0, entry.pset, entry.property), .specific);
                },
                .remove_property_set => {
                    try self.assert(i, try self.cell(.presence, e.entity, 0, entry.pset, ""), .remove);
                    // Every base property cell of the target's own set.
                    switch (try self.graph.ownSet(e.entity, entry.pset)) {
                        .one => |set| for (try self.graph.propsOf(set)) |p| {
                            try self.assert(i, try self.cell(.property, e.entity, 0, entry.pset, p.name), .remove);
                        },
                        else => {},
                    }
                },
                .delete_element => try self.assert(i, try self.cell(.element, e.entity, 0, "", ""), .delete),
            }
        }
        // A Remove also covers property cells other edits assert on (X, P, ·).
        for (self.edits.items, 0..) |e, n| {
            if (e.refused() or e.entry.op != .remove_property_set) continue;
            const count = self.cells.items.len;
            for (0..count) |c| {
                const target = self.cells.items[c];
                if (target.kind != .property or target.holder != e.entity or !std.mem.eql(u8, target.pset, e.entry.pset)) continue;
                try self.assert(@intCast(n), @intCast(c), .remove);
            }
        }
        // A Delete covers the element and every cell any edit asserts on it.
        for (self.edits.items, 0..) |e, n| {
            if (e.refused() or e.entry.op != .delete_element) continue;
            const count = self.cells.items.len;
            for (0..count) |c| {
                if (self.cells.items[c].holder != e.entity) continue;
                try self.assert(@intCast(n), @intCast(c), .delete);
            }
        }
    }

    // ------------------------------------------------------------ decide

    fn liveAssertion(self: *Engine, s: Assertion) bool {
        return !self.edits.items[s.edit].refused();
    }
    fn conflict(self: *Engine, x: u32, y: u32) !void {
        if (x == y) return;
        for ([2][2]u32{ .{ x, y }, .{ y, x } }) |pair| {
            const e = &self.edits.items[pair[0]];
            for (e.conflicts.items) |known| {
                if (known == pair[1]) break;
            } else try e.conflicts.append(self.a, pair[1]);
        }
    }

    /// One-layer rules for `layer`: deletes, removes and same-rank values.
    fn layerConflicts(self: *Engine, layer: u32) !void {
        for (self.cells.items) |c| {
            const items = c.assertions.items;
            for (items, 0..) |x, xi| {
                if (x.layer != layer or !self.liveAssertion(x)) continue;
                for (items[xi + 1 ..]) |y| {
                    if (y.layer != layer or !self.liveAssertion(y) or x.edit == y.edit) continue;
                    const ex = &self.edits.items[x.edit];
                    const ey = &self.edits.items[y.edit];
                    const remove_pair = (x.rank == .remove) != (y.rank == .remove) and
                        (ex.entry.op == .set_property or ey.entry.op == .set_property);
                    if (remove_pair) {
                        try self.conflict(x.edit, y.edit);
                        continue;
                    }
                    if (x.fill != y.fill) continue;
                    if (x.rank != y.rank) continue;
                    if (!std.mem.eql(u8, ex.value_key, ey.value_key) or ex.entry.op != ey.entry.op) try self.conflict(x.edit, y.edit);
                }
            }
        }
        // Delete X and any other edit of this layer with a cell on X.
        for (self.edits.items, 0..) |d, dn| {
            if (d.layer != layer or d.refused() or d.entry.op != .delete_element) continue;
            for (self.edits.items, 0..) |other, on| {
                if (other.layer != layer or other.refused() or on == dn) continue;
                if (other.entry.op == .delete_element and other.entity == d.entity) continue;
                for (other.cells.items) |c| if (self.cells.items[c].holder == d.entity) {
                    try self.conflict(@intCast(dn), @intCast(on));
                    break;
                };
            }
        }
        for (self.edits.items, 0..) |*e, n| {
            if (e.layer != layer or e.refused() or e.conflicts.items.len == 0) continue;
            self.refuse(@intCast(n), .conflict, null);
        }
    }

    fn decide(self: *Engine) !void {
        // Reset any earlier pass.
        for (self.cells.items) |*c| {
            c.winner = null;
            c.needs_write = false;
        }
        for (self.edits.items) |*e| {
            e.won = 0;
            e.won_write = 0;
            e.duplicate_of = null;
            e.skipped = false;
        }
        for (0..self.layer_count) |l| {
            try checkpoint(&self.options);
            try self.layerConflicts(@intCast(l));
        }
        // Non-fill winners: the latest layer, then the most specific rank,
        // then the lowest input index among identical assertions.
        for (self.cells.items) |*c| {
            var best: ?u32 = null;
            for (c.assertions.items, 0..) |s, si| {
                if (s.fill or !self.liveAssertion(s)) continue;
                if (best) |b| {
                    const current = c.assertions.items[b];
                    if (s.layer < current.layer) continue;
                    if (s.layer == current.layer) {
                        if (@backingInt(s.rank) < @backingInt(current.rank)) continue;
                        if (s.rank == current.rank and self.edits.items[s.edit].index >= self.edits.items[current.edit].index) continue;
                    }
                }
                best = @intCast(si);
            }
            c.winner = best;
        }
        // Fills, one layer at a time from the most upstream. A layer's fills
        // are judged against the cells before any fill of that layer is
        // decided (non-fill winners and earlier layers' fills), then assigned
        // together, so no fill of a layer sees another fill of the same layer.
        // Among one layer's fills on a cell the most specific rank wins, then
        // the lowest input index among identical assertions.
        var picks: std.ArrayList(struct { cell: u32, winner: u32 }) = .empty;
        for (0..self.layer_count) |l| {
            picks.clearRetainingCapacity();
            for (self.cells.items, 0..) |c, cn| {
                if (c.winner != null) continue;
                var best: ?u32 = null;
                for (c.assertions.items, 0..) |s, si| {
                    if (!s.fill or s.layer != l or !self.liveAssertion(s)) continue;
                    if (best) |b| {
                        const current = c.assertions.items[b];
                        if (@backingInt(s.rank) < @backingInt(current.rank)) continue;
                        if (s.rank == current.rank and self.edits.items[s.edit].index >= self.edits.items[current.edit].index) continue;
                    }
                    best = @intCast(si);
                }
                const winner = best orelse continue;
                if (try self.hasEffectiveValue(@intCast(cn))) continue;
                try picks.append(self.a, .{ .cell = @intCast(cn), .winner = winner });
            }
            for (picks.items) |pick| self.cells.items[pick.cell].winner = pick.winner;
        }
        // Per-edit results.
        for (self.cells.items) |c| {
            const w = c.winner orelse {
                for (c.assertions.items) |s| if (s.fill and self.liveAssertion(s)) {
                    self.edits.items[s.edit].skipped = true;
                };
                continue;
            };
            const winner = c.assertions.items[w];
            const we = &self.edits.items[winner.edit];
            we.won += 1;
            for (c.assertions.items) |s| {
                if (s.edit == winner.edit or !self.liveAssertion(s)) continue;
                const se = &self.edits.items[s.edit];
                // A fill loses to a value, or to a fill of an earlier layer
                // (the cell had a value when its layer's fills were decided).
                if (s.fill and (!winner.fill or s.layer != winner.layer)) se.skipped = true;
                if (s.layer == winner.layer and s.rank == winner.rank and s.fill == winner.fill and
                    std.mem.eql(u8, se.value_key, we.value_key) and se.entry.op == we.entry.op)
                {
                    if (se.duplicate_of == null or self.edits.items[se.duplicate_of.?].index > we.index) se.duplicate_of = winner.edit;
                }
            }
        }
    }

    /// Fill eligibility: after every non-fill assertion and every earlier
    /// fill, does the cell's effective value (with inheritance) exist?
    fn hasEffectiveValue(self: *Engine, cn: u32) !bool {
        const c = self.cells.items[cn];
        const g = &self.graph;
        switch (c.kind) {
            .attribute => {
                const raw = g.attr(c.holder, c.attribute) orelse return false;
                return !(raw.len == 1 and raw[0] == '$');
            },
            .property => {
                if (try self.cellHasValue(c.holder, c.pset, c.property)) return true;
                if (g.isOccurrence(c.holder)) {
                    for (try g.typesOf(c.holder)) |t| if (try self.cellHasValue(t, c.pset, c.property)) return true;
                }
                return false;
            },
            else => return true,
        }
    }
    fn cellHasValue(self: *Engine, holder: u64, pset: []const u8, property: []const u8) !bool {
        const k = try self.cellKey(.property, holder, 0, pset, property);
        if (self.cell_index.get(k)) |cn| {
            const c = self.cells.items[cn];
            if (c.winner) |w| {
                const e = self.edits.items[c.assertions.items[w].edit];
                return e.entry.op == .set_property and e.entry.value != .omitted;
            }
        }
        const set = switch (try self.graph.ownSet(holder, pset)) {
            .one => |id| id,
            else => return false,
        };
        return switch (try self.graph.prop(set, property)) {
            .one => |p| p.raw != null and !(p.raw.?.len == 1 and p.raw.?[0] == '$'),
            .ambiguous => true,
            .none => false,
        };
    }
};

pub const LayerFailure = struct { layer: ?usize = null, entry: ?usize = null };

fn frame(out: *std.ArrayList(u8), a: Allocator, bytes: []const u8) !void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(bytes.len), .little);
    try out.appendSlice(a, &length);
    try out.appendSlice(a, bytes);
}
fn hashFrame(h: *Sha256, bytes: []const u8) void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(bytes.len), .little);
    h.update(&length);
    h.update(bytes);
}

/// encode(SHA-256(frame(domain) ‖ seed ‖ frame(role) ‖ frame(subject) ‖ u32le(n))[0..16]).
pub fn deriveGlobalId(seed: [16]u8, role: properties.GuidRole, subject: []const u8, n: u32) [22]u8 {
    var h = Sha256.init(.{});
    hashFrame(&h, domain);
    h.update(&seed);
    hashFrame(&h, @tagName(role));
    hashFrame(&h, subject);
    var counter: [4]u8 = undefined;
    std.mem.writeInt(u32, &counter, n, .little);
    h.update(&counter);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return properties.globalId(digest[0..16].*);
}

/// A subject: the framed list of canonical keys.
pub fn subjectOf(a: Allocator, keys: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (keys) |k| try frame(&out, a, k);
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------- lowering plan

const Write = struct { name: []const u8, value: Value, value_type: ?[]const u8, text: []const u8 };

/// A property map, sorted by name.
const Map = struct {
    items: []Write,

    fn get(self: Map, name: []const u8) ?Write {
        for (self.items) |item| if (std.mem.eql(u8, item.name, name)) return item;
        return null;
    }
    fn keyBytes(self: Map, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.items) |item| {
            try frame(&out, a, item.name);
            try frame(&out, a, item.text);
        }
        return out.items;
    }
};

const Partition = struct {
    members: []u64,
    keys: []const []const u8,
    key: []const u8,
    map: Map,
};

const UnitKind = enum { in_place, split, type_split, override, creation, type_create, remove, delete };
const Unit = struct {
    kind: UnitKind,
    phase: u8,
    sort_key: []const u8,
    /// Base set (in place, split, type split, override); the type for type units.
    set: u64 = 0,
    set_key: []const u8 = "",
    holder: u64 = 0,
    holder_key: []const u8 = "",
    pset: []const u8 = "",
    members: []const u64 = &.{},
    member_keys: []const []const u8 = &.{},
    writes: []const Write = &.{},
    expected_carries: []const u64 = &.{},
    other_holders: bool = false,
    /// Remove: the members are type objects (else occurrences).
    types: bool = false,
    /// Remove and delete: the presence or element cells the unit lowers. Their winning edits
    /// take a refusal the helper reports.
    cells: []const u32 = &.{},
};

const Refusal = struct {
    edit: u32,
    reason: Reason,
    detail: ?[]const u8,

    fn less(_: void, l: Refusal, r: Refusal) bool {
        if (l.edit != r.edit) return l.edit < r.edit;
        if (l.reason != r.reason) return @backingInt(l.reason) < @backingInt(r.reason);
        return std.mem.order(u8, l.detail orelse "", r.detail orelse "") == .lt;
    }
};

/// Set the per-cell needs-write flag and the units of the lowering.
const Planner = struct {
    engine: *Engine,
    a: Allocator,
    units: std.ArrayList(Unit) = .empty,
    affected: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// Asserted property cells: holder → pset → cells.
    by_holder: std.AutoArrayHashMapUnmanaged(u64, std.StringArrayHashMapUnmanaged(std.ArrayList(u32))) = .empty,
    /// Cells refused at planning (owner history, wrappers): edit indices.
    refusals: std.ArrayList(Refusal) = .empty,
    attributes: std.ArrayList(u32) = .empty,
    /// Presence cells a Remove wins, and element cells a Delete wins.
    removals: std.ArrayList(u32) = .empty,
    deletions: std.ArrayList(u32) = .empty,
    /// Base property records held by more than one set: never written in place.
    keep: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Spatial elements and products already visited for a spatial rename.
    decomposed: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn g(self: *Planner) *Graph {
        return &self.engine.graph;
    }
    fn winnerEdit(self: *Planner, cn: u32) *EditState {
        const c = self.engine.cells.items[cn];
        return &self.engine.edits.items[c.assertions.items[c.winner.?].edit];
    }
    fn product(self: *Planner, id: u64) !void {
        if (self.g().isOccurrence(id)) try self.affected.put(self.a, id, {});
    }

    fn collect(self: *Planner) !void {
        for (self.engine.cells.items, 0..) |c, n| {
            const cn: u32 = @intCast(n);
            const w = c.winner orelse continue;
            const e = self.engine.edits.items[c.assertions.items[w].edit];
            switch (c.kind) {
                .attribute => if (e.entry.op == .set_attribute) try self.attributes.append(self.a, cn),
                .property => if (e.entry.op == .set_property) {
                    const holder = try self.by_holder.getOrPut(self.a, c.holder);
                    if (!holder.found_existing) holder.value_ptr.* = .empty;
                    const set = try holder.value_ptr.getOrPut(self.a, c.pset);
                    if (!set.found_existing) set.value_ptr.* = .empty;
                    try set.value_ptr.append(self.a, cn);
                },
                .presence => if (e.entry.op == .remove_property_set) try self.removals.append(self.a, cn),
                .element => if (e.entry.op == .delete_element) try self.deletions.append(self.a, cn),
            }
        }
    }

    /// The typed value a cell writes, with the wrapper rules of Set Property.
    /// `existing` is the property the holder reads now (own set, else type).
    fn resolveWrite(self: *Planner, cn: u32, existing: ?PropRef) !?Write {
        const e = self.winnerEdit(cn);
        const entry = e.entry;
        const schema = self.g().base.schema;
        if (existing) |p| if (!p.single) {
            try self.refusals.append(self.a, .{ .edit = self.engine.cells.items[cn].assertions.items[self.engine.cells.items[cn].winner.?].edit, .reason = .not_editable, .detail = "not a single value" });
            return null;
        };
        // In a sequential run `existing` reads the staged state the earlier layers left: the
        // wrapper an upstream layer created, cleared or retyped is the one the holder reads now.
        const current_wrapper: ?[]const u8 = if (existing) |p| wrapper: {
            const raw = p.raw orelse break :wrapper null;
            const scanned = lazy.scan(raw) orelse break :wrapper null;
            break :wrapper if (scanned.kind == .typed) try std.ascii.allocUpperString(self.a, scanned.payload) else null;
        } else null;
        var value = entry.value;
        if (value != .omitted) {
            const refuse_edit = self.engine.cells.items[cn].assertions.items[self.engine.cells.items[cn].winner.?].edit;
            if (value == .typed) {
                if (entry.value_type == null) if (current_wrapper) |w| if (!std.mem.eql(u8, w, value.typed.name)) {
                    try self.refusals.append(self.a, .{ .edit = refuse_edit, .reason = .value_kind, .detail = "wrapper differs; pass valueType to convert" });
                    return null;
                };
            } else {
                const wrapper = entry.value_type orelse current_wrapper orelse defaultWrapper(value);
                const category = named.wrapperCategory(schema, wrapper) orelse {
                    try self.refusals.append(self.a, .{ .edit = refuse_edit, .reason = .value_kind, .detail = "not an IfcValue type" });
                    return null;
                };
                if (!named.matches(category, value)) {
                    try self.refusals.append(self.a, .{ .edit = refuse_edit, .reason = .value_kind, .detail = null });
                    return null;
                }
                const boxed = try self.a.create(Value);
                boxed.* = value;
                value = .{ .typed = .{ .name = wrapper, .value = boxed } };
            }
        }
        const text = values.stepAlloc(self.a, value) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                try self.refusals.append(self.a, .{ .edit = self.engine.cells.items[cn].assertions.items[self.engine.cells.items[cn].winner.?].edit, .reason = .value_kind, .detail = null });
                return null;
            },
        };
        return .{ .name = self.engine.cells.items[cn].property, .value = value, .value_type = entry.value_type, .text = text };
    }
    fn defaultWrapper(value: Value) []const u8 {
        return switch (value) {
            .string => "IFCLABEL",
            .boolean => "IFCBOOLEAN",
            .logical => "IFCLOGICAL",
            .integer => "IFCINTEGER",
            .real64 => "IFCREAL",
            .enumeration => "IFCLABEL",
            else => "IFCLABEL",
        };
    }
    fn refuseHolderCells(self: *Planner, cells: []const u32, reason: Reason, detail: ?[]const u8) !void {
        for (cells) |cn| {
            const c = self.engine.cells.items[cn];
            try self.refusals.append(self.a, .{ .edit = c.assertions.items[c.winner.?].edit, .reason = reason, .detail = detail });
        }
    }

    fn baseMap(self: *Planner, set: u64) !Map {
        var items: std.ArrayList(Write) = .empty;
        for (try self.g().propsOf(set)) |p| {
            try items.append(self.a, .{ .name = p.name, .value = .omitted, .value_type = null, .text = if (p.single) (p.raw orelse "$") else "" });
        }
        return .{ .items = try self.sortMap(items.items) };
    }
    fn sortMap(self: *Planner, items: []Write) ![]Write {
        _ = self;
        std.mem.sort(Write, items, {}, struct {
            fn less(_: void, l: Write, r: Write) bool {
                return std.mem.order(u8, l.name, r.name) == .lt;
            }
        }.less);
        return items;
    }
    fn overlay(self: *Planner, base_map: Map, writes: []const Write) !Map {
        var items: std.ArrayList(Write) = .empty;
        try items.appendSlice(self.a, base_map.items);
        for (writes) |w| {
            for (items.items) |*item| {
                if (std.mem.eql(u8, item.name, w.name)) {
                    item.* = w;
                    break;
                }
            } else try items.append(self.a, w);
        }
        return .{ .items = try self.sortMap(items.items) };
    }
    /// What `holder` reads for (pset, property) from its type after the
    /// type-level writes, as STEP text, or null when missing.
    fn inheritedFinal(self: *Planner, occurrence: u64, pset: []const u8, property: []const u8) !?[]const u8 {
        const gr = self.g();
        for (try gr.typesOf(occurrence)) |t| {
            if (self.by_holder.get(t)) |sets| if (sets.get(pset)) |cells| for (cells.items) |cn| {
                if (!std.mem.eql(u8, self.engine.cells.items[cn].property, property)) continue;
                const existing = try self.existingFor(t, pset, property);
                const write = (try self.resolveWrite(cn, existing)) orelse return null;
                return write.text;
            };
            switch (try gr.ownSet(t, pset)) {
                .one => |set| switch (try gr.prop(set, property)) {
                    .one => |p| return p.raw,
                    else => {},
                },
                else => {},
            }
        }
        return null;
    }
    fn existingFor(self: *Planner, holder: u64, pset: []const u8, property: []const u8) !?PropRef {
        const gr = self.g();
        switch (try gr.ownSet(holder, pset)) {
            .one => |set| switch (try gr.prop(set, property)) {
                .one => |p| return p,
                else => {},
            },
            else => {},
        }
        if (gr.isOccurrence(holder)) switch (try gr.typeSet(holder, pset)) {
            .one => |set| switch (try gr.prop(set, property)) {
                .one => |p| return p,
                else => {},
            },
            else => {},
        };
        return null;
    }

    const Touched = struct {
        set: u64,
        /// user → that user's writes on this set (asserted cells).
        users: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,
    };

    fn plan(self: *Planner) !void {
        const gr = self.g();
        try self.collect();
        // Attributes.
        for (self.attributes.items) |cn| {
            const c = self.engine.cells.items[cn];
            const e = self.winnerEdit(cn);
            const t = gr.typeOf(c.holder).?;
            const schema = gr.base.schema;
            const table = schema.validationTable();
            const text = values.stepAllocWithType(self.a, e.entry.value, table, table.node(schema.validationTypeAt(t, @intCast(c.attribute)))) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try self.refusals.append(self.a, .{ .edit = c.assertions.items[c.winner.?].edit, .reason = .value_kind, .detail = null });
                    continue;
                },
            };
            const raw = gr.attr(c.holder, c.attribute) orelse "$";
            if (std.mem.eql(u8, raw, text)) continue;
            self.engine.cells.items[cn].needs_write = true;
            try self.product(c.holder);
            if (gr.isType(c.holder)) for (try gr.occurrencesOf(c.holder)) |id| try self.product(id);
            if (gr.isA(c.holder, "IFCSPATIALSTRUCTUREELEMENT") or gr.isA(c.holder, "IFCSPATIALELEMENT")) try self.spatialProducts(c.holder);
        }
        // Property cells by holder and set.
        var touched: std.AutoArrayHashMapUnmanaged(u64, Touched) = .empty;
        var overrides: std.ArrayList(struct { set: u64, type_id: u64, member: u64, map: Map }) = .empty;
        var creations: std.ArrayList(struct { pset: []const u8, member: u64, map: Map }) = .empty;
        var holder_it = self.by_holder.iterator();
        while (holder_it.next()) |holder_entry| {
            const holder = holder_entry.key_ptr.*;
            var set_it = holder_entry.value_ptr.iterator();
            while (set_it.next()) |set_entry| {
                const pset = set_entry.key_ptr.*;
                const cells = set_entry.value_ptr.items;
                if (gr.isA(holder, "IFCELEMENTQUANTITY")) continue;
                const own = try gr.ownSet(holder, pset);
                switch (own) {
                    .ambiguous => {
                        try self.refuseHolderCells(cells, .not_editable, "ambiguous occurrence set");
                        continue;
                    },
                    .one => |set| {
                        if (!gr.isA(set, "IFCPROPERTYSET")) {
                            try self.refuseHolderCells(cells, if (gr.isA(set, "IFCELEMENTQUANTITY")) .quantity_unsupported else .not_editable, null);
                            continue;
                        }
                        // A set already in `touched` passed this for another holder.
                        const all_products = touched.contains(set) or for ((try gr.usersOf(set)).occurrences) |u| {
                            if (!gr.isOccurrence(u)) break false;
                        } else true;
                        if (!all_products) {
                            try self.refuseHolderCells(cells, .not_editable, "a set user is not a product");
                            continue;
                        }
                        const slot = try touched.getOrPut(self.a, set);
                        if (!slot.found_existing) slot.value_ptr.* = .{ .set = set };
                        const user = try slot.value_ptr.users.getOrPut(self.a, holder);
                        if (!user.found_existing) user.value_ptr.* = .empty;
                        try user.value_ptr.appendSlice(self.a, cells);
                    },
                    .none => {
                        if (gr.isType(holder)) {
                            // A missing type set is created and appended.
                            var writes: std.ArrayList(Write) = .empty;
                            for (cells) |cn| {
                                const w = (try self.resolveWrite(cn, null)) orelse continue;
                                self.engine.cells.items[cn].needs_write = true;
                                try writes.append(self.a, w);
                            }
                            if (writes.items.len == 0) continue;
                            if (!try self.ownerHistoryFor(cells)) continue;
                            try self.units.append(self.a, .{
                                .kind = .type_create,
                                .phase = 2,
                                .sort_key = try self.sortKey(&.{ "t", try gr.key(holder), pset }),
                                .holder = holder,
                                .holder_key = try gr.key(holder),
                                .pset = pset,
                                .writes = try self.sortMap(writes.items),
                            });
                            for (try gr.occurrencesOf(holder)) |id| try self.product(id);
                            continue;
                        }
                        const inherited = try gr.typeSet(holder, pset);
                        if (inherited == .ambiguous) {
                            try self.refuseHolderCells(cells, .not_editable, "ambiguous type set");
                            continue;
                        }
                        var writes: std.ArrayList(Write) = .empty;
                        for (cells) |cn| {
                            const property = self.engine.cells.items[cn].property;
                            const existing = try self.existingFor(holder, pset, property);
                            const w = (try self.resolveWrite(cn, existing)) orelse continue;
                            const current = try self.inheritedFinal(holder, pset, property);
                            if (current != null and std.mem.eql(u8, current.?, w.text)) continue;
                            self.engine.cells.items[cn].needs_write = true;
                            try writes.append(self.a, w);
                        }
                        if (writes.items.len == 0) continue;
                        const map: Map = .{ .items = try self.sortMap(writes.items) };
                        switch (inherited) {
                            .one => |set| {
                                if (!gr.isA(set, "IFCPROPERTYSET")) {
                                    try self.refuseHolderCells(cells, .quantity_unsupported, null);
                                    continue;
                                }
                                if (gr.str(set, 2) == null) {
                                    try self.refuseHolderCells(cells, .not_editable, "unnamed inherited set");
                                    continue;
                                }
                                try overrides.append(self.a, .{ .set = set, .type_id = try gr.typeOwner(holder, set), .member = holder, .map = map });
                            },
                            else => {
                                if (!try self.ownerHistoryFor(cells)) continue;
                                try creations.append(self.a, .{ .pset = pset, .member = holder, .map = map });
                            },
                        }
                        try self.product(holder);
                    },
                }
            }
        }
        // Base sets with asserted cells: partition their users.
        var touched_it = touched.iterator();
        while (touched_it.next()) |entry| try self.planSet(entry.value_ptr);
        // Wholly inherited overrides: one split of the type set per final map.
        {
            var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(u64)) = .empty;
            var maps: std.StringArrayHashMapUnmanaged(struct { set: u64, type_id: u64, map: Map }) = .empty;
            for (overrides.items) |item| {
                var k: std.ArrayList(u8) = .empty;
                try k.appendSlice(self.a, std.mem.asBytes(&item.set));
                try k.appendSlice(self.a, std.mem.asBytes(&item.type_id));
                try k.appendSlice(self.a, try item.map.keyBytes(self.a));
                const slot = try groups.getOrPut(self.a, k.items);
                if (!slot.found_existing) {
                    slot.value_ptr.* = .empty;
                    try maps.put(self.a, k.items, .{ .set = item.set, .type_id = item.type_id, .map = item.map });
                }
                try slot.value_ptr.append(self.a, item.member);
            }
            var it = groups.iterator();
            while (it.next()) |group| {
                const info = maps.get(group.key_ptr.*).?;
                const members = try self.sortedMembers(group.value_ptr.items);
                try self.units.append(self.a, .{
                    .kind = .override,
                    .phase = 4,
                    .sort_key = try self.sortKey(&.{ "b", try gr.key(info.set), try self.joinKeys(members.keys) }),
                    .set = info.set,
                    .set_key = try gr.key(info.set),
                    .holder = info.type_id,
                    .pset = gr.str(info.set, 2) orelse "",
                    .members = members.ids,
                    .member_keys = members.keys,
                    .writes = info.map.items,
                });
            }
        }
        // Creations: elements that need the same new set with identical maps.
        {
            var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(u64)) = .empty;
            var maps: std.StringArrayHashMapUnmanaged(struct { pset: []const u8, map: Map }) = .empty;
            for (creations.items) |item| {
                var k: std.ArrayList(u8) = .empty;
                try frame(&k, self.a, item.pset);
                try k.appendSlice(self.a, try item.map.keyBytes(self.a));
                const slot = try groups.getOrPut(self.a, k.items);
                if (!slot.found_existing) {
                    slot.value_ptr.* = .empty;
                    try maps.put(self.a, k.items, .{ .pset = item.pset, .map = item.map });
                }
                try slot.value_ptr.append(self.a, item.member);
            }
            var it = groups.iterator();
            while (it.next()) |group| {
                const info = maps.get(group.key_ptr.*).?;
                const members = try self.sortedMembers(group.value_ptr.items);
                try self.units.append(self.a, .{
                    .kind = .creation,
                    .phase = 4,
                    .sort_key = try self.sortKey(&.{ "c", info.pset, try self.joinKeys(members.keys) }),
                    .pset = info.pset,
                    .members = members.ids,
                    .member_keys = members.keys,
                    .writes = info.map.items,
                });
            }
        }
        try self.planRemovals();
        try self.planDeletions();
        std.mem.sort(Unit, self.units.items, {}, struct {
            fn less(_: void, l: Unit, r: Unit) bool {
                if (l.phase != r.phase) return l.phase < r.phase;
                return std.mem.order(u8, l.sort_key, r.sort_key) == .lt;
            }
        }.less);
    }

    /// Phase 5: one `dropPropertySet` per set the layer removes, for its occurrences or its types.
    /// An absent set needs no write (`unchanged`).
    fn planRemovals(self: *Planner) !void {
        const gr = self.g();
        const Key = struct { set: u64, types: bool };
        const Group = struct { members: std.ArrayList(u64) = .empty, cells: std.ArrayList(u32) = .empty };
        var groups: std.AutoArrayHashMapUnmanaged(Key, Group) = .empty;
        for (self.removals.items) |cn| {
            const c = self.engine.cells.items[cn];
            const set = switch (try gr.ownSet(c.holder, c.pset)) {
                .none => continue,
                .ambiguous => {
                    try self.refuseHolderCells(&.{cn}, .not_editable, "ambiguous occurrence set");
                    continue;
                },
                .one => |id| id,
            };
            self.engine.cells.items[cn].needs_write = true;
            const types = gr.isType(c.holder);
            const slot = try groups.getOrPut(self.a, .{ .set = set, .types = types });
            if (!slot.found_existing) slot.value_ptr.* = .{};
            try slot.value_ptr.members.append(self.a, c.holder);
            try slot.value_ptr.cells.append(self.a, cn);
            if (types) {
                for (try gr.occurrencesOf(c.holder)) |id| try self.product(id);
            } else try self.product(c.holder);
        }
        for (groups.keys(), groups.values()) |k, group| {
            const members = try self.sortedMembers(group.members.items);
            const set_key = try gr.key(k.set);
            try self.units.append(self.a, .{
                .kind = .remove,
                .phase = 5,
                .sort_key = try self.sortKey(&.{ "r", set_key, if (k.types) "type" else "occurrences", try self.joinKeys(members.keys) }),
                .set = k.set,
                .set_key = set_key,
                .types = k.types,
                .members = members.ids,
                .member_keys = members.keys,
                .cells = group.cells.items,
            });
        }
    }

    /// Phase 6: the layer's deletes in one `removeProducts` call, so elements that hold each
    /// other (a wall and the door in its opening) are removed together.
    fn planDeletions(self: *Planner) !void {
        if (self.deletions.items.len == 0) return;
        const ids = try self.a.alloc(u64, self.deletions.items.len);
        for (self.deletions.items, ids) |cn, *id| {
            self.engine.cells.items[cn].needs_write = true;
            id.* = self.engine.cells.items[cn].holder;
            try self.spatialProducts(id.*);
        }
        const members = try self.sortedMembers(ids);
        try self.units.append(self.a, .{
            .kind = .delete,
            .phase = 6,
            .sort_key = try self.sortKey(&.{"d"}),
            .members = members.ids,
            .member_keys = members.keys,
            .cells = self.deletions.items,
        });
    }

    /// Every product a renamed spatial element names through containment and decomposition:
    /// the element itself, the products it contains, its aggregated children and, below any
    /// product, the parts aggregated under it (a wall aggregated under a contained wall reads the
    /// storey through its whole). An explicit worklist with a visited set: no depth limit, so no
    /// product is dropped from affectedProducts however deep the decomposition, and cycles end.
    fn spatialProducts(self: *Planner, root: u64) !void {
        const gr = self.g();
        var pending: std.ArrayList(u64) = .empty;
        try pending.append(self.a, root);
        while (pending.pop()) |id| {
            if ((try self.decomposed.getOrPut(self.a, id)).found_existing) continue;
            try self.product(id);
            const spatial = gr.isA(id, "IFCSPATIALSTRUCTUREELEMENT") or gr.isA(id, "IFCSPATIALELEMENT");
            for (try gr.holders(id)) |rel| {
                if (spatial and gr.isA(rel, "IFCRELCONTAINEDINSPATIALSTRUCTURE") and std.mem.eql(u64, try gr.refsAt(rel, 5), &.{id})) {
                    try pending.appendSlice(self.a, try gr.refsAt(rel, 4));
                } else if (gr.isA(rel, "IFCRELAGGREGATES") and std.mem.eql(u64, try gr.refsAt(rel, 4), &.{id})) {
                    try pending.appendSlice(self.a, try gr.refsAt(rel, 5));
                }
            }
        }
    }

    const Members = struct { ids: []u64, keys: []const []const u8 };
    fn sortedMembers(self: *Planner, ids: []const u64) !Members {
        const gr = self.g();
        const Pair = struct { id: u64, key: []const u8 };
        const pairs = try self.a.alloc(Pair, ids.len);
        for (ids, pairs) |id, *p| p.* = .{ .id = id, .key = try gr.key(id) };
        std.mem.sortUnstable(Pair, pairs, {}, struct {
            fn less(_: void, l: Pair, r: Pair) bool {
                return switch (std.mem.order(u8, l.key, r.key)) {
                    .lt => true,
                    .gt => false,
                    .eq => l.id < r.id,
                };
            }
        }.less);
        const out_ids = try self.a.alloc(u64, ids.len);
        const out_keys = try self.a.alloc([]const u8, ids.len);
        for (pairs, out_ids, out_keys) |p, *id, *k| {
            id.* = p.id;
            k.* = p.key;
        }
        return .{ .ids = out_ids, .keys = out_keys };
    }
    fn joinKeys(self: *Planner, keys: []const []const u8) ![]const u8 {
        return subjectOf(self.a, keys);
    }
    /// Unit order within a phase: one flat frame list (`subjectOf`) whose
    /// first part is a one-byte sub-phase tag. Phases 2-3: "s" units of a
    /// base set (then its key, "0" splits before the keeper write, "1" the
    /// keeper write) and "t" type-set creations. Phase 4: "a" splits after
    /// the keeper write, "b" overrides of inherited sets, "c" creations. The
    /// tags whose order matters have equal length, so their frames order by
    /// content. A split ends with "occurrences", or "type" and the type's
    /// key; those units copy the same source, so their order does not matter.
    /// Phase 5: "r" removals by set key; phase 6: the layer's one "d" delete.
    fn sortKey(self: *Planner, parts: []const []const u8) ![]const u8 {
        return subjectOf(self.a, parts);
    }

    /// The OwnerHistory a creation references, or a refusal on IFC2X3.
    fn ownerHistoryFor(self: *Planner, cells: []const u32) !bool {
        const engine = self.engine;
        if (!engine.owner_history_known) {
            engine.owner_history_known = true;
            engine.owner_history = try findOwnerHistory(&engine.graph);
        }
        if (engine.owner_history != null or engine.graph.base.schema != .ifc2x3) return true;
        try self.refuseHolderCells(cells, .owner_history_required, null);
        return false;
    }

    fn planSet(self: *Planner, t: *Touched) !void {
        const gr = self.g();
        const set = t.set;
        const users = try gr.usersOf(set);
        const pset = gr.str(set, 2) orelse "";
        const base_map = try self.baseMap(set);
        var all: std.ArrayList(u64) = .empty;
        try all.appendSlice(self.a, users.types);
        try all.appendSlice(self.a, users.occurrences);
        // Each user's final map on the set.
        const finals = try self.a.alloc(Map, all.items.len);
        var shared_writes: std.ArrayList(Write) = .empty;
        for (all.items, finals) |user, *final| {
            var writes: std.ArrayList(Write) = .empty;
            if (t.users.get(user)) |cells| for (cells.items) |cn| {
                const property = self.engine.cells.items[cn].property;
                const existing = try self.existingFor(user, pset, property);
                const w = (try self.resolveWrite(cn, existing)) orelse continue;
                if (base_map.get(property) == null) {
                    // Not in the set: only a value that differs from what the
                    // user would inherit from its type needs a write.
                    if (gr.isOccurrence(user)) if (try self.inheritedFinal(user, pset, property)) |current| if (std.mem.eql(u8, current, w.text)) continue;
                }
                try writes.append(self.a, w);
                if (self.winnerEdit(cn).entry.scope == .shared) {
                    for (shared_writes.items) |known| {
                        if (std.mem.eql(u8, known.name, w.name)) break;
                    } else try shared_writes.append(self.a, w);
                }
            };
            final.* = try self.overlay(base_map, writes.items);
        }
        // Shared assertions that lost every cell still define the keeper map.
        for (all.items) |user| if (t.users.get(user)) |cells| for (cells.items) |cn| {
            const c = self.engine.cells.items[cn];
            var latest: ?Assertion = null;
            for (c.assertions.items) |s| {
                if (s.rank != .shared or s.fill or !self.engine.liveAssertion(s)) continue;
                if (latest == null or s.layer > latest.?.layer) latest = s;
            }
            const s = latest orelse continue;
            for (shared_writes.items) |known| {
                if (std.mem.eql(u8, known.name, c.property)) break;
            } else {
                const e = self.engine.edits.items[s.edit];
                var value = e.entry.value;
                if (value != .typed and value != .omitted) {
                    const existing = try self.existingFor(user, pset, c.property);
                    const wrapper = e.entry.value_type orelse (if (existing) |p| wrapperOf(p) else null) orelse defaultWrapper(value);
                    const boxed = try self.a.create(Value);
                    boxed.* = value;
                    value = .{ .typed = .{ .name = wrapper, .value = boxed } };
                }
                try shared_writes.append(self.a, .{ .name = c.property, .value = value, .value_type = e.entry.value_type, .text = try values.stepAlloc(self.a, value) });
            }
        };
        const shared_map = try self.overlay(base_map, shared_writes.items);
        // Partition users by final map.
        var partitions: std.StringArrayHashMapUnmanaged(std.ArrayList(u64)) = .empty;
        var partition_maps: std.StringArrayHashMapUnmanaged(Map) = .empty;
        for (all.items, finals) |user, final| {
            const k = try final.keyBytes(self.a);
            const slot = try partitions.getOrPut(self.a, k);
            if (!slot.found_existing) {
                slot.value_ptr.* = .empty;
                try partition_maps.put(self.a, k, final);
            }
            try slot.value_ptr.append(self.a, user);
        }
        var list: std.ArrayList(Partition) = .empty;
        var it = partitions.iterator();
        while (it.next()) |entry| {
            const members = try self.sortedMembers(entry.value_ptr.items);
            try list.append(self.a, .{ .members = members.ids, .keys = members.keys, .key = try self.joinKeys(members.keys), .map = partition_maps.get(entry.key_ptr.*).? });
        }
        std.mem.sort(Partition, list.items, {}, struct {
            fn less(_: void, l: Partition, r: Partition) bool {
                return std.mem.order(u8, l.key, r.key) == .lt;
            }
        }.less);
        // The keeper: the map with only the shared assertions, else the lowest key.
        var keeper: usize = 0;
        const shared_key = try shared_map.keyBytes(self.a);
        for (list.items, 0..) |p, i| if (std.mem.eql(u8, try p.map.keyBytes(self.a), shared_key)) {
            keeper = i;
            break;
        };
        const keep = list.items[keeper];
        const set_key = try gr.key(set);
        const has_type_user = users.types.len != 0;
        const in_place_phase: u8 = if (has_type_user) 2 else 3;
        const keeper_writes = try self.diff(base_map, keep.map);
        if (keeper_writes.len == 0 and list.items.len == 1) return;
        // What each partition reads before its own write: the keeper and the
        // partitions split before the keeper write read the base map; the
        // rest are split from the set after the keeper write. A partition
        // that lacks a property the keeper adds is split first, because a
        // split copy cannot drop a property (no single-property removal).
        const reads = try self.a.alloc(Map, list.items.len);
        const before = try self.a.alloc(bool, list.items.len);
        for (list.items, reads, before, 0..) |p, *r, *b, i| {
            b.* = false;
            if (i != keeper) for (keep.map.items) |item| if (p.map.get(item.name) == null) {
                b.* = true;
            };
            r.* = if (i == keeper or b.*) base_map else keep.map;
        }
        for (list.items, reads) |p, r| for (p.members) |user| if (t.users.get(user)) |cells| for (cells.items) |cn| {
            const property = self.engine.cells.items[cn].property;
            const mine = p.map.get(property) orelse continue;
            const current = r.get(property);
            if (current == null or !std.mem.eql(u8, current.?.text, mine.text)) self.engine.cells.items[cn].needs_write = true;
        };
        try self.setUsersAffected(users);
        for (list.items, before) |p, b| if (b) try self.splitUnits(set, set_key, users, p, base_map, in_place_phase, &.{ "s", set_key, "0", p.key });
        try self.keepShared(set, keeper_writes);
        if (keeper_writes.len != 0) try self.units.append(self.a, .{
            .kind = .in_place,
            .phase = in_place_phase,
            .sort_key = try self.sortKey(&.{ "s", set_key, "1" }),
            .set = set,
            .set_key = set_key,
            .pset = pset,
            .writes = keeper_writes,
            .other_holders = users.other_holders,
        });
        for (list.items, before, 0..) |p, b, i| if (i != keeper and !b) try self.splitUnits(set, set_key, users, p, keep.map, 4, &.{ "a", set_key, p.key });
    }
    /// A record several base sets share keeps its value for its other sets.
    fn keepShared(self: *Planner, set: u64, writes: []const Write) !void {
        const gr = self.g();
        for (writes) |w| switch (try gr.prop(set, w.name)) {
            .one => |p| if (try gr.sharedRecord(p.id)) try self.keep.put(self.a, p.id, {}),
            else => {},
        };
    }
    fn wrapperOf(p: PropRef) ?[]const u8 {
        const raw = p.raw orelse return null;
        const scanned = lazy.scan(raw) orelse return null;
        return if (scanned.kind == .typed) scanned.payload else null;
    }
    fn diff(self: *Planner, from: Map, to: Map) ![]Write {
        var out: std.ArrayList(Write) = .empty;
        for (to.items) |item| {
            const old = from.get(item.name);
            if (old == null or !std.mem.eql(u8, old.?.text, item.text)) try out.append(self.a, item);
        }
        return out.items;
    }
    fn setUsersAffected(self: *Planner, users: Users) !void {
        const gr = self.g();
        for (users.occurrences) |id| try self.product(id);
        for (users.types) |t| for (try gr.occurrencesOf(t)) |id| try self.product(id);
    }
    fn splitUnits(self: *Planner, set: u64, set_key: []const u8, users: Users, p: Partition, from: Map, phase: u8, order: []const []const u8) !void {
        const gr = self.g();
        const writes = try self.diff(from, p.map);
        if (writes.len == 0) return;
        var occurrences: std.ArrayList(u64) = .empty;
        var occurrence_keys: std.ArrayList([]const u8) = .empty;
        for (p.members, p.keys) |id, k| {
            if (gr.isType(id)) {
                try self.units.append(self.a, .{
                    .kind = .type_split,
                    .phase = phase,
                    .sort_key = try self.sortKey(try std.mem.concat(self.a, []const u8, &.{ order, &.{ "type", k } })),
                    .set = set,
                    .set_key = set_key,
                    .holder = id,
                    .holder_key = k,
                    .pset = gr.str(set, 2) orelse "",
                    .writes = writes,
                });
            } else {
                try occurrences.append(self.a, id);
                try occurrence_keys.append(self.a, k);
            }
        }
        if (occurrences.items.len == 0) return;
        // A carried relationship per multi-definition relation of the members.
        var carries: std.ArrayList(u64) = .empty;
        for (users.rels) |rel| {
            const found = try gr.relation(rel);
            if (found.relating.len < 2) continue;
            for (occurrences.items) |id| if (found.has(id)) {
                try carries.append(self.a, rel);
                break;
            };
        }
        try self.units.append(self.a, .{
            .kind = .split,
            .phase = phase,
            .sort_key = try self.sortKey(try std.mem.concat(self.a, []const u8, &.{ order, &.{"occurrences"} })),
            .set = set,
            .set_key = set_key,
            .pset = gr.str(set, 2) orelse "",
            .members = occurrences.items,
            .member_keys = occurrence_keys.items,
            .writes = writes,
            .expected_carries = carries.items,
        });
    }
};

/// Creations reference the IfcProject's OwnerHistory, else the lowest-ID
/// IfcOwnerHistory in the base; null when the base has none.
fn findOwnerHistory(g: *Graph) !?u64 {
    const store = g.base.store;
    const schema = g.base.schema;
    const project = schema.entityIndex("IFCPROJECT").?;
    const history = schema.entityIndex("IFCOWNERHISTORY").?;
    var lowest: ?u64 = null;
    var from_project: ?u64 = null;
    for (0..store.count()) |row| {
        const t = store.type_ids[row];
        if (t == project and from_project == null) {
            const refs = try g.refsAt(store.express_ids.at(row), 1);
            if (refs.len == 1 and g.typeOf(refs[0]) == history) from_project = refs[0];
        } else if (t == history) {
            const id = store.express_ids.at(row);
            if (lowest == null or id < lowest.?) lowest = id;
        }
    }
    return from_project orelse lowest;
}

// ---------------------------------------------------------------- GlobalId source

const Minter = struct {
    /// The layer being lowered (its graph keys the subjects).
    engine: *Engine,
    /// The run arena.
    a: Allocator,
    seed: [16]u8,
    /// GlobalIds the layer being lowered has minted: section 3.4's "earlier mints of this
    /// Apply". Cleared after each layer; the rows they landed on then count through `delta`.
    minted: std.AutoHashMapUnmanaged([22]u8, void) = .empty,
    /// Base rows holding a candidate, counted once per candidate.
    base_counts: std.AutoHashMapUnmanaged([22]u8, u32) = .empty,
    /// Net change in live IfcRoot rows per GlobalId over the layers lowered so far. With
    /// `base_counts` it gives the live state before the current layer: a GlobalId is taken when
    /// a live row holds it there, as in the reopened file of the oracle. A GlobalId whose row an
    /// earlier layer retired is free again.
    delta: std.AutoHashMapUnmanaged([22]u8, i64) = .empty,
    unit: ?*const Unit = null,
    roles: std.ArrayList(struct { role: properties.GuidRole, related: u64, id: [22]u8 }) = .empty,
    /// Every mint of this Apply, for the report and tests.
    log: std.ArrayList(Mint) = .empty,

    fn source(self: *Minter) properties.GuidSource {
        return .{ .context = self, .mint = mintThunk };
    }
    fn mintThunk(context: *anyopaque, role: properties.GuidRole, related: u64) anyerror![22]u8 {
        const self: *Minter = @ptrCast(@alignCast(context));
        return self.mint(role, related);
    }
    fn subject(self: *Minter, role: properties.GuidRole, related: u64) ![]u8 {
        const u = self.unit orelse return error.InternalError;
        const a = self.a;
        var keys: std.ArrayList([]const u8) = .empty;
        switch (role) {
            .pset, .rel_defines => {
                try keys.append(a, u.pset);
                try keys.appendSlice(a, u.member_keys);
            },
            .split_pset, .split_rel => {
                try keys.append(a, u.set_key);
                try keys.appendSlice(a, u.member_keys);
            },
            .carry_rel => {
                try keys.append(a, u.set_key);
                try keys.append(a, try self.engine.graph.key(related));
                try keys.appendSlice(a, u.member_keys);
            },
            .replacement_pset => try keys.append(a, u.set_key),
            .type_pset => {
                try keys.append(a, u.holder_key);
                try keys.append(a, u.pset);
            },
            .type_split_pset => {
                try keys.append(a, u.holder_key);
                try keys.append(a, u.pset);
                try keys.append(a, u.set_key);
            },
        }
        return subjectOf(a, keys.items);
    }
    fn mint(self: *Minter, role: properties.GuidRole, related: u64) ![22]u8 {
        const subject_bytes = try self.subject(role, related);
        var n: u32 = 0;
        while (true) : (n += 1) {
            const candidate = deriveGlobalId(self.seed, role, subject_bytes, n);
            if (self.minted.contains(candidate) or try self.live(candidate)) continue;
            try self.minted.put(self.a, candidate, {});
            try self.roles.append(self.a, .{ .role = role, .related = related, .id = candidate });
            try self.log.append(self.a, .{ .role = role, .subject = subject_bytes, .n = n, .id = candidate });
            return candidate;
        }
    }
    /// Whether a live IfcRoot row held `candidate` when the current layer began.
    fn live(self: *Minter, candidate: [22]u8) !bool {
        const held: i64 = try self.inBase(candidate);
        return held + (self.delta.get(candidate) orelse 0) > 0;
    }
    /// Base rows holding `candidate`. The reference index's filter, which holds every base
    /// GlobalId, rules most candidates out; a filter hit scans the base roots once, O(base) per
    /// distinct candidate, cached for the run. Hits are rare (true collisions and the filter's
    /// false positives), so the scan stays off the per-mint path in practice.
    fn inBase(self: *Minter, candidate: [22]u8) !u32 {
        if (self.base_counts.get(candidate)) |count| return count;
        const o = self.engine.graph.o;
        if (o.reference_index) |*index| if (index.filter.len != 0 and !index.mayHaveBaseGuid(candidate)) return 0;
        const store = self.engine.graph.base.store;
        const schema = self.engine.graph.base.schema;
        const root = schema.entityIndex("IFCROOT").?;
        var count: u32 = 0;
        for (0..store.count()) |row| {
            const t = store.type_ids[row];
            if (!schema.isA(t, root)) continue;
            const guid = reference.guidFromText(store.recordAt(row) orelse continue) orelse continue;
            if (std.mem.eql(u8, &guid, &candidate)) count += 1;
        }
        try self.base_counts.put(self.a, candidate, count);
        return count;
    }
    /// After a layer is lowered, compare every row it changed (from `mark` in the transaction's
    /// change log) as it stood before the layer, the `previous` state of its first change, with
    /// its final staged state. A row whose live IfcRoot GlobalId differs moves the old GlobalId
    /// out of and the final one into the live state, and moves its entry in the target map, as
    /// the reopened file would index it. Only the final state counts: a helper creates a row with
    /// a provisional GlobalId (the one it carries forward) and installs the minted one with a
    /// later change in the same layer (E4 review round 6). Linear in the layer's changes.
    fn endLayer(self: *Minter, model: *Owner, mark: usize, wanted: *const std.StringHashMapUnmanaged(void), guids: *GuidMap, scratch: Allocator) !void {
        self.minted.clearRetainingCapacity();
        const o = &model.overlay;
        const base = model.base();
        const changes = o.pending.?.changes.items[mark..];
        var first: std.AutoArrayHashMapUnmanaged(u32, usize) = .empty;
        for (changes, 0..) |change, i| {
            const entry = try first.getOrPut(scratch, change.row);
            if (!entry.found_existing) entry.value_ptr.* = i;
        }
        var moved: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (first.keys(), first.values()) |row, i| {
            const id = changes[i].entity;
            const before = liveGuid(o, base, changes[i].previous);
            const after = liveGuid(o, base, o.stagedState(base, row));
            if (before != null and after != null and std.mem.eql(u8, &before.?, &after.?)) continue;
            if (before) |guid| {
                try self.adjust(guid, -1);
                if (wanted.getKey(&guid)) |key| if (guids.getPtr(key)) |list| {
                    if (std.mem.indexOfScalar(u64, list.items, id)) |at| _ = list.orderedRemove(at);
                };
            }
            if (after) |guid| {
                try self.adjust(guid, 1);
                const key = wanted.getKey(&guid) orelse continue;
                const entry = try guids.getOrPut(self.a, key);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.a, id);
                try moved.put(scratch, key, {});
            }
        }
        // Each list is sorted once per layer. Entries are exact for the state after the layer: a
        // row created and deleted within it never enters, and a row a later layer retires leaves
        // above. `resolve` still keeps only live ids as a guard.
        for (moved.keys()) |key| std.mem.sortUnstable(u64, guids.getPtr(key).?.items, {}, std.sort.asc(u64));
    }
    fn adjust(self: *Minter, guid: [22]u8, by: i64) !void {
        const entry = try self.delta.getOrPut(self.a, guid);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += by;
    }
};

/// The GlobalId of a staged state, when it is a live IfcRoot record.
fn liveGuid(o: *const edit.EditOverlay, base: edit.Base, state: edit.State) ?[22]u8 {
    if (state != .record) return null;
    return reference.globalId(base, state.record, o.bytes(base, state.record));
}

pub const Mint = struct { role: properties.GuidRole, subject: []const u8, n: u32, id: [22]u8 };

// ---------------------------------------------------------------- run

pub const GuidMap = std.StringHashMapUnmanaged(std.ArrayList(u64));
const empty_guids: GuidMap = .empty;

pub const Run = struct {
    arena: std.heap.ArenaAllocator,
    /// The report rows of every layer, renumbered to their layer and input index (no cells; each
    /// layer's engine is freed after it lowers).
    engine: Engine = undefined,
    emitted: bool = false,
    refused: usize = 0,
    mints: []const Mint = &.{},
    affected: []const u64 = &.{},

    pub fn deinit(self: *Run) void {
        self.arena.deinit();
    }
};

/// Decide and lower `layers` into `model`, which must be an unedited revision-zero model. Caller
/// holds the owner lock.
fn execute(model: *Owner, layers: []const []const u8, options: RunOptions, run: *Run, failure: *LayerFailure) !?edit.Summary {
    try model.checkMutable();
    try checkpoint(&options);
    const o = &model.overlay;
    if (o.pending != null or model.transaction != 0) return error.TransactionActive;
    if (o.revision != 0 or o.live_changes != 0 or o.timeline.items.len != 0) return error.ModelEdited;
    if (layers.len > std.math.maxInt(u32)) return error.ResourceLimit;
    try helpers.prepareIndex(model, options.cancellation);
    const a = run.arena.allocator();
    run.engine = Engine.init(model, a, options, @intCast(layers.len));
    run.engine.scratch = run.arena.child_allocator;
    return executeSequential(model, layers, options, run, failure);
}

/// Section 3.3, chains: the layers lower one at a time, each planned as a one-layer run against
/// the state the earlier layers staged, in one transaction published once. The result equals
/// exporting each stage's output, reopening it and applying the next layer (with the chain's
/// seed). A layer's engine lives in its own arena, freed once its report rows are copied, so the
/// peak is the largest layer, not the sum. Fail mode stops at the first layer with a refusal and
/// publishes nothing; skip mode drops a layer's refused edits and continues.
///
/// A Remove or Delete the safe-delete helpers refuse (a record still names what it removes) is
/// found only while lowering. The run then aborts and replays from the base with that edit
/// refused, so every outcome is decided before anything is published and skip mode still equals
/// the list without its refused edits. Each replay refuses at least one more edit.
fn executeSequential(model: *Owner, layers: []const []const u8, options: RunOptions, run: *Run, failure: *LayerFailure) !?edit.Summary {
    const a = run.arena.allocator();
    const report = &run.engine;
    const parsed = try a.alloc([]Entry, layers.len);
    for (layers, parsed, 0..) |bytes, *slot, k| {
        failure.layer = k;
        var parse_failure: ParseFailure = .{};
        slot.* = parseList(a, run.arena.child_allocator, bytes, &parse_failure) catch |err| {
            failure.entry = parse_failure.entry;
            return err;
        };
    }
    failure.layer = null;
    // GlobalId targets of every layer, resolved once over the base and then over created rows.
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    for (parsed) |entries| for (entries) |entry| if (entry.target.guid) |guid| try wanted.put(a, guid, {});
    var guids: GuidMap = .empty;
    if (wanted.count() != 0) {
        const store = report.graph.base.store;
        const schema = report.graph.base.schema;
        const root = schema.entityIndex("IFCROOT").?;
        for (0..store.count()) |row| {
            if (row & 4095 == 0) try checkpoint(&options);
            const t = store.type_ids[row];
            if (!schema.isA(t, root)) continue;
            const guid = reference.guidFromText(store.recordAt(row) orelse continue) orelse continue;
            const key = wanted.getKey(&guid) orelse continue;
            const entry = try guids.getOrPut(a, key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, store.express_ids.at(row));
        }
        var it = guids.valueIterator();
        while (it.next()) |list| std.mem.sortUnstable(u64, list.items, {}, std.sort.asc(u64));
    }
    // Lowering refusals by (layer << 32 | input index), with their detail.
    var forced: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    // Exact blames are refused first. When only ambiguous ones are left (a record a several-target
    // unit's cascade removed): leave-one-out by resolved target. Each probe replays the layer with
    // every Remove and Delete of one target left out, stops there and never publishes. A target
    // is blamed when leaving it out makes one of its blocking records disappear without any new
    // one appearing (a new one means the probe failed elsewhere and tells nothing about it), and
    // every exact blame a probe finds is kept unless the left-out target is its blocker. If no
    // probe blames anything, all of the ambiguous edits are refused: the defined conservative
    // case.
    var probe: ?Probe = null;
    var kept: std.ArrayList(Blame) = .empty;
    while (true) {
        var blame: std.ArrayList(Blame) = .empty;
        var blamed_layer: usize = 0;
        return lowerChain(model, parsed, &wanted, guids, &forced, probe, options, run, &blame, &blamed_layer) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            var found: []const Blame = blame.items;
            if (probe) |*p| {
                // Any other failure of a probe tells nothing.
                if (err == error.LoweringRefused) {
                    var still: std.AutoHashMapUnmanaged(u64, void) = .empty;
                    var new = false;
                    for (blame.items) |b| {
                        for (b.holders) |h| {
                            try still.put(a, h, {});
                            if (!p.known.contains(h)) new = true;
                        }
                        // An exact blame the left-out target itself blocks is the probe's artifact.
                        if (!b.ambiguous and std.mem.indexOfScalar(u64, b.holders, p.targets[p.next]) == null) try kept.append(a, b);
                    }
                    if (!new) for (p.candidates) |b| if (b.entity == p.targets[p.next]) for (b.holders) |h| {
                        if (still.contains(h)) continue;
                        try kept.append(a, b);
                        break;
                    };
                }
                p.next += 1;
                if (p.next < p.targets.len) continue;
                found = if (kept.items.len != 0) kept.items else p.candidates;
                blamed_layer = p.layer;
                probe = null;
                kept = .empty;
            } else {
                if (err != error.LoweringRefused) return err;
                var exact: std.ArrayList(Blame) = .empty;
                var targets: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
                for (blame.items) |b| {
                    if (!b.ambiguous) try exact.append(a, b);
                    try targets.put(a, b.entity, {});
                }
                if (exact.items.len != 0) {
                    found = exact.items;
                } else if (targets.count() > 1) {
                    var known: std.AutoHashMapUnmanaged(u64, void) = .empty;
                    for (blame.items) |b| for (b.holders) |h| try known.put(a, h, {});
                    probe = .{ .layer = blamed_layer, .candidates = blame.items, .targets = targets.keys(), .known = known };
                    continue;
                }
            }
            const before = forced.count();
            for (found) |b| try forced.put(a, (@as(u64, blamed_layer) << 32) | b.edit, b.detail);
            if (forced.count() == before) return error.InternalError; // No progress.
            continue;
        };
    }
}

/// A leave-one-out probe: the attempt leaves out every Remove and Delete of `targets[next]` in
/// `layer`, and stops after that layer. `known`: the blocking records of the probed refusal.
const Probe = struct { layer: usize, candidates: []const Blame, targets: []const u64, known: std.AutoHashMapUnmanaged(u64, void), next: usize = 0 };

/// One attempt of `executeSequential` from the base. `base_guids` is copied, so each attempt
/// starts from the same target map.
fn lowerChain(model: *Owner, parsed: []const []Entry, wanted: *const std.StringHashMapUnmanaged(void), base_guids: GuidMap, forced: *const std.AutoHashMapUnmanaged(u64, []const u8), probe: ?Probe, options: RunOptions, run: *Run, blame: *std.ArrayList(Blame), blamed_layer: *usize) !?edit.Summary {
    const a = run.arena.allocator();
    const o = &model.overlay;
    const report = &run.engine;
    report.edits.clearRetainingCapacity();
    run.refused = 0;
    var guids: GuidMap = .empty;
    {
        var it = base_guids.iterator();
        while (it.next()) |entry| {
            var copy: std.ArrayList(u64) = .empty;
            try copy.appendSlice(a, entry.value_ptr.items);
            try guids.put(a, entry.key_ptr.*, copy);
        }
    }
    var minter: Minter = .{ .engine = report, .a = a, .seed = options.seed };
    var affected: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    // `abort` keeps the overlay's ID high-water mark. The model is unedited at revision zero, so
    // nothing else holds IDs from this call: restore it, so that a retry after a cancelled,
    // failed or refused call writes the same bytes as a fresh overlay.
    const ids = .{ o.next_id, o.first_new_id, o.ids_exhausted };
    var begun = false;
    errdefer if (begun) {
        o.abort();
        o.next_id, o.first_new_id, o.ids_exhausted = ids;
        model.staging = false;
    };
    for (parsed, 0..) |entries, k| {
        try checkpoint(&options);
        if (probe) |p| if (k > p.layer) return error.LoweringRefused; // The probed layer passed.
        var scratch: std.heap.ArenaAllocator = .init(run.arena.child_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var engine = Engine.init(model, sa, options, 1);
        engine.scratch = run.arena.child_allocator;
        engine.shared_guids = &guids;
        try engine.loadEntries(entries);
        try engine.resolveAll();
        try engine.validateAll();
        var lowering_refused: usize = 0;
        for (0..engine.edits.items.len) |i| if (forced.get((@as(u64, k) << 32) | i)) |detail| {
            engine.refuse(@intCast(i), .not_editable, detail);
            lowering_refused += 1;
        };
        if (probe) |p| if (p.layer == k) {
            for (engine.edits.items, 0..) |e, i| if (!e.refused() and e.entity == p.targets[p.next] and
                (e.entry.op == .delete_element or e.entry.op == .remove_property_set))
            {
                engine.refuse(@intCast(i), .not_editable, null);
            };
        };
        try engine.expandAll();
        var planner = try settle(&engine, sa);
        countWrites(&engine);
        var refused: usize = 0;
        const offset: u32 = @intCast(report.edits.items.len);
        for (engine.edits.items) |e| {
            if (e.refused()) refused += 1;
            try report.edits.append(a, try reportRow(a, e, @intCast(k), offset));
        }
        for (planner.affected.keys()) |id| try affected.put(a, id, {});
        run.refused += refused;
        // Fail mode stops at the first layer with a refused edit. When its only refusals are
        // lowering ones, the layer is still lowered (never published) to find the rest.
        // A probe lowers its layer and reports whether it passed (`executeSequential`).
        const probed = if (probe) |p| p.layer == k else false;
        const stop = refused != 0 and options.mode == .fail and !probed;
        const lower = !stop or refused == lowering_refused;
        const empty = planner.units.items.len == 0 and !hasAttributeWrites(&planner);
        if (stop and (!lower or empty)) {
            if (begun) {
                o.abort();
                o.next_id, o.first_new_id, o.ids_exhausted = ids;
                model.staging = false;
                begun = false;
            }
            run.affected = try sortedIds(a, affected.keys());
            return null;
        }
        if (empty) continue;
        if (!begun) {
            try o.begin();
            begun = true;
            model.staging = true;
        }
        const mark = o.pending.?.changes.items.len;
        minter.engine = &engine;
        blamed_layer.* = k;
        try lowerLayer(model, &planner, &minter, options, a, blame);
        minter.engine = report;
        try minter.endLayer(model, mark, wanted, &guids, sa);
        if (stop) {
            o.abort();
            o.next_id, o.first_new_id, o.ids_exhausted = ids;
            model.staging = false;
            begun = false;
            run.affected = try sortedIds(a, affected.keys());
            return null;
        }
    }
    if (probe != null) return error.LoweringRefused; // The probed layer, the last, passed.
    run.affected = try sortedIds(a, affected.keys());
    run.mints = minter.log.items;
    run.emitted = true;
    if (!begun) return null;
    model.staging = false;
    try checkpoint(&options);
    try model.checkOpen();
    const summary = try o.commit(model.base());
    begun = false;
    return summary;
}

fn sortedIds(a: Allocator, keys: []const u64) ![]const u64 {
    const out = try a.dupe(u64, keys);
    std.mem.sortUnstable(u64, out, {}, std.sort.asc(u64));
    return out;
}

/// A layer engine's row, copied into the run arena with its layer and its input-index
/// references (conflicts, duplicates) renumbered to the run's report list.
fn reportRow(a: Allocator, e: EditState, layer: u32, offset: u32) !EditState {
    var row = e;
    row.layer = layer;
    row.canonical = try a.dupe(u8, e.canonical);
    row.value_key = try a.dupe(u8, e.value_key);
    row.detail = if (e.detail) |d| try a.dupe(u8, d) else null;
    row.candidates = try a.dupe(u64, e.candidates);
    row.conflicts = .empty;
    for (e.conflicts.items) |c| try row.conflicts.append(a, c + offset);
    row.cells = .empty;
    row.duplicate_of = if (e.duplicate_of) |d| d + offset else null;
    return row;
}

/// Decide and plan until planning refuses nothing more. Planning refusals cover no cells: they
/// are dropped and the cells decided again. They arrive in holder order, which follows input
/// order; an edit refused on two holders keeps the lowest (reason, detail), whatever the order.
fn settle(engine: *Engine, a: Allocator) anyerror!Planner {
    var round: usize = 0;
    while (true) : (round += 1) {
        try engine.decide();
        var planner: Planner = .{ .engine = engine, .a = a };
        try planner.plan();
        if (planner.refusals.items.len == 0) return planner;
        std.mem.sortUnstable(Refusal, planner.refusals.items, {}, Refusal.less);
        for (planner.refusals.items) |r| engine.refuse(r.edit, r.reason, r.detail);
        if (round > engine.edits.items.len) return error.InternalError;
    }
}

/// A Remove or Delete the safe-delete helpers refused while lowering: its edit (the layer's
/// input index) and the records that block it. The run restarts with the edit refused.
/// `entity`: the edit's resolved target. `holders`: the records that block it, sorted.
/// `ambiguous`: the edit is blamed only as one of a unit of several targets whose cascade removed
/// the blocked record, so the caller probes the targets one left out at a time
/// (`executeSequential`).
const Blame = struct { edit: u32, entity: u64, holders: []const u64, detail: []const u8, ambiguous: bool };

/// Stage one layer's writes into the run's open transaction (the caller begins, commits and,
/// on any error, aborts it). A Remove or Delete the helpers refuse returns LoweringRefused with
/// `blame` filled (allocated in `run_a`).
fn lowerLayer(model: *Owner, planner: *Planner, minter: *Minter, options: RunOptions, run_a: Allocator, blame: *std.ArrayList(Blame)) !void {
    const o = &model.overlay;
    const base = model.base();
    // Attributes first: one named-editor write per cell, in cell key order.
    const attribute_cells = try planner.a.dupe(u32, planner.attributes.items);
    std.mem.sortUnstable(u32, attribute_cells, planner, struct {
        fn less(p: *Planner, l: u32, r: u32) bool {
            const cl = p.engine.cells.items[l];
            const cr = p.engine.cells.items[r];
            if (cl.holder != cr.holder) return cl.holder < cr.holder;
            if (cl.attribute != cr.attribute) return cl.attribute < cr.attribute;
            return l < r;
        }
    }.less);
    for (attribute_cells) |cn| {
        const c = planner.engine.cells.items[cn];
        if (!c.needs_write) continue;
        const e = planner.winnerEdit(cn);
        try checks.set(o, base, c.holder, c.attribute, e.entry.value);
    }
    const history: properties.OwnerHistory = if (planner.engine.owner_history) |id| .{ .existing = id } else .omitted;
    // Where each base set and each type's named set live after earlier units.
    var current_sets: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    const TypeSet = struct { holder: u64, set: u64 };
    var type_sets: std.AutoHashMapUnmanaged(TypeSet, u64) = .empty;
    var removals: std.ArrayList(Removal) = .empty;
    // One set shared by thousands of elements gives one unit per element, all
    // taking members out of the same relationship: write it once, at the end.
    var memberships: properties.Memberships = .init(o.allocator);
    defer memberships.deinit();
    for (planner.units.items) |*unit| {
        try checkpoint(&options);
        minter.unit = unit;
        minter.roles = .empty;
        if (unit.kind == .remove or unit.kind == .delete) {
            // Safe delete reads the staged records. These units come last.
            try memberships.write(o, base);
            const from = o.pending.?.changes.items.len;
            // The helpers' own path: exact ownership, splits of multi-definition relationships,
            // cascades of what only the removed records held (M2-A, #370).
            const staged = if (unit.kind == .remove)
                safe.dropPropertySet(o, base, current_sets.get(unit.set) orelse unit.set, if (unit.types) .{ .types = unit.members } else .{ .products = unit.members }, .{ .staged = true, .guid_source = minter.source() }, planner.a)
            else
                safe.removeProducts(o, base, unit.members, .{ .staged = true }, planner.a);
            _ = staged catch |err| {
                if (err != error.RequiredInverse) return err;
                try blameRequiredInverses(planner, unit, o.last_required_inverses, run_a, blame);
                return error.LoweringRefused;
            };
            try checkRoles(unit, minter);
            try removals.append(planner.a, .{ .unit = unit, .from = from, .to = o.pending.?.changes.items.len });
            continue;
        }
        var batch = try properties.Batch.initWithoutPreparingIndex(o, base, &.{});
        defer batch.deinit();
        batch.shared = &memberships;
        batch.guid_source = minter.source();
        batch.keep_records = &planner.keep;
        var failure: requests.Failure = .{};
        const set = current_sets.get(unit.set) orelse unit.set;
        switch (unit.kind) {
            .in_place => {
                var written = set;
                for (unit.writes) |w| written = try batch.editSharedSet(set, w.name, w.value, plannedWrapper(w), history);
                try current_sets.put(planner.a, unit.set, written);
            },
            .split, .override => {
                // An override splits the set its members inherit now: the
                // type's split copy, else the written base set.
                const source_set = if (unit.kind == .override) type_sets.get(.{ .holder = unit.holder, .set = unit.set }) orelse set else set;
                for (unit.writes) |w| {
                    const existing = try propertyIdNamed(o, base, source_set, w.name, planner.a);
                    _ = try requests.editValue(&batch, .{
                        .products = unit.members,
                        .set = source_set,
                        .property = existing orelse 0,
                        .create_name = if (existing == null) w.name else null,
                        .value = w.value,
                        .value_type = plannedWrapper(w),
                        .owner_history = history,
                    }, null, &failure, planner.a);
                }
            },
            .type_split => {
                const props = try planner.a.alloc(properties.HolderProperty, unit.writes.len);
                for (unit.writes, props) |w, *p| p.* = .{ .name = w.name, .value = w.value, .value_type = plannedWrapper(w) };
                const written = try batch.editHolderValue(unit.holder, set, unit.pset, props, history);
                try type_sets.put(planner.a, .{ .holder = unit.holder, .set = unit.set }, written);
            },
            .type_create => {
                const props = try planner.a.alloc(properties.HolderProperty, unit.writes.len);
                for (unit.writes, props) |w, *p| p.* = .{ .name = w.name, .value = w.value, .value_type = plannedWrapper(w) };
                _ = try batch.editHolderValue(unit.holder, null, unit.pset, props, history);
            },
            .creation => {
                const props = try planner.a.alloc(properties.Property, unit.writes.len);
                for (unit.writes, props) |w, *p| p.* = .{ .name = w.name, .value = w.value };
                _ = try requests.addSet(&batch, .property, unit.members, unit.pset, props, history, &failure);
            },
            .remove, .delete => unreachable, // Lowered above.
        }
        try requests.finish(&batch, null, &failure);
        try checkRoles(unit, minter);
    }
    minter.unit = null;
    try memberships.write(o, base);
    if (removals.items.len == 0) return;
    // A removed record another record still names: the exact referrer check, now, so the
    // refusal belongs to this layer's Remove or Delete.
    o.complete_delete_refusal = true;
    defer o.complete_delete_refusal = false;
    o.checkStaged(base) catch |err| {
        if (err != error.EntityReferenced) return err;
        try blameReferrers(planner, removals.items, o, o.last_delete_refusal orelse return err, run_a, blame);
        return error.LoweringRefused;
    };
}

/// The change-log range a Remove or Delete unit staged.
const Removal = struct { unit: *const Unit, from: usize, to: usize };

/// Blame every live edit of the cell's winning operation: identical edits share one outcome.
fn blameCell(map: *BlameMap, a: Allocator, planner: *Planner, cn: u32, holder: u64, exact: bool) !void {
    const engine = planner.engine;
    const c = engine.cells.items[cn];
    const op = engine.edits.items[c.assertions.items[c.winner.?].edit].entry.op;
    for (c.assertions.items) |s| {
        if (engine.liveAssertion(s) and engine.edits.items[s.edit].entry.op == op) try blameEdit(map, a, s.edit, holder, exact);
    }
}

/// Per blamed edit, the records that block it, and whether any names that edit's target alone.
const Blamed = struct { holders: std.AutoArrayHashMapUnmanaged(u64, void) = .empty, exact: bool = false };
const BlameMap = std.AutoArrayHashMapUnmanaged(u32, Blamed);

fn blameEdit(map: *BlameMap, a: Allocator, edit_index: u32, holder: u64, exact: bool) !void {
    const slot = try map.getOrPut(a, edit_index);
    if (!slot.found_existing) slot.value_ptr.* = .{};
    try slot.value_ptr.holders.put(a, holder, {});
    slot.value_ptr.exact = slot.value_ptr.exact or exact;
}

/// Blame the Delete of `target` when the unit deletes it by name (exact), else every edit of
/// the unit (a record the cascade removed with them), exact only when the unit has one target.
fn blameUnit(map: *BlameMap, a: Allocator, planner: *Planner, unit: *const Unit, targets: []const u64, holder: u64) !void {
    var matched = false;
    if (unit.kind == .delete) for (unit.cells) |cn| {
        if (std.mem.indexOfScalar(u64, targets, planner.engine.cells.items[cn].holder) == null) continue;
        try blameCell(map, a, planner, cn, holder, true);
        matched = true;
    };
    if (!matched) for (unit.cells) |cn| try blameCell(map, a, planner, cn, holder, unit.cells.len == 1);
}

fn blameReferrers(planner: *Planner, removals: []const Removal, o: *edit.EditOverlay, refusal: *const delete_check.Refusal, run_a: Allocator, blame: *std.ArrayList(Blame)) !void {
    const a = planner.a;
    var map: BlameMap = .empty;
    for (refusal.allReferrers()) |r| {
        const unit = for (removals) |m| {
            const deleted = for (o.pending.?.changes.items[m.from..m.to]) |change| {
                if (change.operation == .delete and change.entity == r.target) break true;
            } else false;
            if (deleted) break m.unit;
        } else return error.EntityReferenced; // Not a Remove or Delete: not a refusal.
        try blameUnit(&map, a, planner, unit, &.{r.target}, r.entity);
    }
    try blameDetails(planner, &map, run_a, blame);
}

fn blameRequiredInverses(planner: *Planner, unit: *const Unit, missing: []const checks.RequiredInverse, run_a: Allocator, blame: *std.ArrayList(Blame)) !void {
    if (missing.len == 0) return error.RequiredInverse;
    var map: BlameMap = .empty;
    for (missing) |item| try blameUnit(&map, planner.a, planner, unit, &.{ item.former_holder, item.entity }, item.blocking_holder orelse item.entity);
    try blameDetails(planner, &map, run_a, blame);
}

/// "referenced by #100 IFCPROPERTYSINGLEVALUE, #101 …", the blocking records in ID order.
fn blameDetails(planner: *Planner, map: *BlameMap, run_a: Allocator, blame: *std.ArrayList(Blame)) !void {
    const shown = 8;
    for (map.keys(), map.values()) |edit_index, blamed| {
        const ids = try run_a.dupe(u64, blamed.holders.keys());
        std.mem.sortUnstable(u64, ids, {}, std.sort.asc(u64));
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(run_a, "referenced by ");
        for (ids[0..@min(ids.len, shown)], 0..) |id, i| {
            if (i != 0) try out.appendSlice(run_a, ", ");
            const name = if (planner.g().typeOf(id)) |t| planner.g().base.schema.entityName(t) else "?";
            try out.print(run_a, "#{d} {s}", .{ id, name });
        }
        if (ids.len > shown) try out.print(run_a, " and {d} more", .{ids.len - shown});
        try blame.append(run_a, .{ .edit = edit_index, .entity = planner.engine.edits.items[edit_index].entity, .holders = ids, .detail = out.items, .ambiguous = !blamed.exact });
    }
}
/// The wrapper the planner decided for a cell, passed to the helpers as an explicit conversion.
/// Users of one set can read different wrappers (own record, or their type's). A split copy is
/// taken after the keeper write, so it can hold the keeper's wrapper; without this the helper
/// refuses the planned write as a type change.
fn plannedWrapper(w: Write) ?[]const u8 {
    if (w.value_type) |explicit| return explicit;
    return if (w.value == .typed) w.value.typed.name else null;
}
fn hasAttributeWrites(planner: *Planner) bool {
    for (planner.attributes.items) |cn| if (planner.engine.cells.items[cn].needs_write) return true;
    return false;
}
fn propertyIdNamed(o: *edit.EditOverlay, base: edit.Base, set: u64, property_name: []const u8, a: Allocator) !?u64 {
    const body = try properties.record(o, base, set);
    for (try properties.references(a, edit.EditOverlay.attr(body, 4) orelse return error.InvalidPropertyGraph)) |candidate| {
        const text = try properties.record(o, base, candidate);
        const value = lazy.scan(edit.EditOverlay.attr(text, 0) orelse continue) orelse continue;
        if (value.kind != .string) continue;
        const decoded = lazy.decodeString(value.payload, try a.alloc(u8, value.payload.len));
        if (std.mem.eql(u8, decoded, property_name)) return candidate;
    }
    return null;
}

/// Each unit's mints must be exactly the roles it is expected to create.
fn checkRoles(unit: *const Unit, minter: *Minter) !void {
    var expected: [3]u32 = .{ 0, 0, 0 };
    var expected_role: [3]properties.GuidRole = undefined;
    var n: usize = 0;
    switch (unit.kind) {
        .in_place => if (unit.other_holders) {
            expected_role[0] = .replacement_pset;
            expected[0] = 1;
            n = 1;
        },
        .split => {
            expected_role = .{ .split_pset, .split_rel, .carry_rel };
            expected = .{ 1, 1, @intCast(unit.expected_carries.len) };
            n = 3;
        },
        .override => {
            expected_role[0] = .split_pset;
            expected_role[1] = .split_rel;
            expected = .{ 1, 1, 0 };
            n = 2;
        },
        .type_split => {
            expected_role[0] = .type_split_pset;
            expected[0] = 1;
            n = 1;
        },
        .type_create => {
            expected_role[0] = .type_pset;
            expected[0] = 1;
            n = 1;
        },
        .creation => {
            expected_role[0] = .pset;
            expected_role[1] = .rel_defines;
            expected = .{ 1, 1, 0 };
            n = 2;
        },
        // A removal splits a multi-definition relationship for its members: one carried
        // relationship each, never for the same relationship twice.
        .remove => {
            for (minter.roles.items, 0..) |r, i| {
                if (r.role != .carry_rel) return error.UnexpectedGlobalIdRoles;
                for (minter.roles.items[0..i]) |earlier| if (earlier.related == r.related) return error.UnexpectedGlobalIdRoles;
            }
            return;
        },
        .delete => {},
    }
    var total: u32 = 0;
    for (expected[0..n]) |count| total += count;
    if (minter.roles.items.len != total) return error.UnexpectedGlobalIdRoles;
    for (expected_role[0..n], expected[0..n]) |role, count| {
        var seen: u32 = 0;
        for (minter.roles.items) |r| if (r.role == role) {
            seen += 1;
        };
        if (seen != count) return error.UnexpectedGlobalIdRoles;
    }
    if (unit.kind == .split) for (minter.roles.items) |r| if (r.role == .carry_rel and !Graph.contains(unit.expected_carries, r.related)) return error.UnexpectedGlobalIdRoles;
}

// ---------------------------------------------------------------- report

fn reportOutcome(e: EditState) Outcome {
    if (e.refused()) return .refused;
    if (e.won != 0) return if (e.won_write != 0) .applied else .unchanged;
    if (e.duplicate_of != null) return .duplicate;
    if (e.entry.fill and e.skipped) return .skipped;
    return .overridden;
}

/// Cells each edit wins that need a write (applied versus unchanged).
fn countWrites(engine: *Engine) void {
    for (engine.edits.items) |*e| e.won_write = 0;
    for (engine.cells.items) |c| {
        const w = c.winner orelse continue;
        if (c.needs_write) engine.edits.items[c.assertions.items[w].edit].won_write += 1;
    }
}

fn buildReport(run: *Run, report: *Report, revision: u64) !void {
    const engine = &run.engine;
    const a = report.arena.allocator();
    const outcomes = try a.alloc(OutcomeView, engine.edits.items.len);
    var out: std.Io.Writer.Allocating = .init(a);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    var buffer: [32]u8 = undefined;
    const v = &report.view;
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("emitted") catch return error.OutOfMemory;
    json.write(run.emitted) catch return error.OutOfMemory;
    json.objectField("layers") catch return error.OutOfMemory;
    json.beginArray() catch return error.OutOfMemory;
    // Edits are stored in layer, then input order.
    var next: usize = 0;
    for (0..engine.layer_count) |layer| {
        json.beginArray() catch return error.OutOfMemory;
        while (next < engine.edits.items.len and engine.edits.items[next].layer == layer) : (next += 1) {
            const e = engine.edits.items[next];
            const slot = &outcomes[next];
            const outcome = reportOutcome(e);
            switch (outcome) {
                .applied => v.applied += 1,
                .unchanged => v.unchanged += 1,
                .overridden => v.overridden += 1,
                .duplicate => v.duplicate += 1,
                .skipped => v.skipped += 1,
                .refused => v.refused += 1,
            }
            const related: u64 = if (outcome == .duplicate) engine.edits.items[e.duplicate_of.?].index else if (e.reason == .conflict and e.conflicts.items.len != 0) engine.edits.items[e.conflicts.items[0]].index else abi.absent;
            slot.* = .{ .layer = e.layer, .index = e.index, .outcome = outcome, .reason = e.reason, .entity = e.entity, .related = related, .overrides_upstream = 0 };
            writeLine(&json, engine, e, outcome, &buffer) catch return error.OutOfMemory;
        }
        json.endArray() catch return error.OutOfMemory;
    }
    json.endArray() catch return error.OutOfMemory;
    json.objectField("revision") catch return error.OutOfMemory;
    json.write(std.fmt.bufPrint(&buffer, "{d}", .{revision}) catch unreachable) catch return error.OutOfMemory;
    json.objectField("version") catch return error.OutOfMemory;
    json.write(@as(u32, 1)) catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    report.json = out.written();
    report.outcomes = outcomes;
    report.affected = try a.dupe(u64, run.affected);
    v.emitted = @intFromBool(run.emitted);
    v.revision = revision;
    report.finish();
}

fn writeLine(json: *std.json.Stringify, engine: *Engine, e: EditState, outcome: Outcome, buffer: []u8) !void {
    try json.beginObject();
    if (e.candidates.len != 0) {
        try json.objectField("candidates");
        try json.beginArray();
        for (e.candidates) |id| try json.write(try std.fmt.bufPrint(buffer, "{d}", .{id}));
        try json.endArray();
    }
    if (e.conflicts.items.len != 0 and e.reason == .conflict) {
        try json.objectField("conflictWith");
        try json.beginArray();
        var indices: [64]u32 = undefined;
        var n: usize = 0;
        for (e.conflicts.items) |other| if (n < indices.len) {
            indices[n] = engine.edits.items[other].index;
            n += 1;
        };
        std.mem.sortUnstable(u32, indices[0..n], {}, std.sort.asc(u32));
        for (indices[0..n]) |index| try json.write(index);
        try json.endArray();
    }
    if (e.detail) |detail| {
        try json.objectField("detail");
        try json.write(detail);
    } else if (outcome == .skipped) {
        try json.objectField("detail");
        try json.write("has value");
    }
    if (e.duplicate_of) |d| if (outcome == .duplicate) {
        try json.objectField("duplicateOf");
        try json.write(engine.edits.items[d].index);
    };
    try json.objectField("entity");
    try json.write(try std.fmt.bufPrint(buffer, "{d}", .{e.entity}));
    try json.objectField("index");
    try json.write(e.index);
    try json.objectField("outcome");
    try json.write(@tagName(outcome));
    if (e.reason != .none) {
        try json.objectField("reason");
        try json.write(@tagName(e.reason));
    }
    try json.endObject();
}

// ---------------------------------------------------------------- Zig entry points

/// apply_edit_list under the owner lock. Returns a result of kind 9; when
/// `refused_status` is set the caller returns EDIT_LIST_REFUSED with it.
pub fn applyLocked(model: *Owner, layers: []const []const u8, options: RunOptions, failure: *LayerFailure, refused_status: *bool) !*Result {
    refused_status.* = false;
    // Engine scratch is the overlay's own allocation: its budget's peak and
    // cap cover it (the owner lock is held).
    var run: Run = .{ .arena = .init(model.budget.allocator()) };
    defer run.deinit();
    const old = model.cursor();
    const result = try Result.create(result_kind, 0);
    errdefer result.release();
    const report = try Report.create();
    result.edit_list = report;
    const summary = execute(model, layers, options, &run, failure) catch |err| {
        model.overlay.last_write_failure = null;
        return err;
    };
    if (summary) |s| {
        // Size the touched list before publication bookkeeping.
        result.ids = try c_allocator.realloc(result.ids, s.touched_ids.len);
        model.mutation(result, s, old);
    } else {
        result.view.state = model.state();
    }
    if (run.emitted) @atomicStore(bool, &model.frozen, true, .release);
    result.view.state = model.state();
    try buildReport(&run, report, model.overlay.revision);
    if (!run.emitted) refused_status.* = true;
    return result;
}

pub fn applyForTest(model: *Owner, layers: []const []const u8, options: RunOptions, run: *Run) !?edit.Summary {
    var failure: LayerFailure = .{};
    const old = model.cursor();
    const summary = try execute(model, layers, options, run, &failure);
    if (summary) |s| {
        const result = try Result.create(result_kind, s.touched_ids.len);
        defer result.release();
        model.mutation(result, s, old);
    }
    if (run.emitted) @atomicStore(bool, &model.frozen, true, .release);
    return summary;
}

/// The report text of a finished run, for tests.
pub fn reportJson(run: *Run, a: Allocator) ![]u8 {
    const report = try Report.create();
    defer report.destroy();
    try buildReport(run, report, run.engine.model.overlay.revision);
    return a.dupe(u8, report.json);
}

pub fn freezeLocked(model: *Owner) !void {
    try model.checkOpen();
    // An overlay is never a base: there is no fork of an edited overlay.
    if (model.store_owner != null) return error.ModelEdited;
    if (model.frozen) return;
    const o = &model.overlay;
    if (o.pending != null or model.transaction != 0) return error.TransactionActive;
    if (o.revision != 0 or o.live_changes != 0 or o.timeline.items.len != 0) return error.ModelEdited;
    // The base keeps its source digest for every overlay's local targets.
    _ = model.sourceDigest();
    // Later reference indexes, this owner's and every overlay's, borrow one
    // immutable base segment (E8).
    o.shared_reference = &model.reference_shared;
    @atomicStore(bool, &model.frozen, true, .release);
}

pub fn openOverlay(frozen_base: *Owner, cap: u64) !*Owner {
    frozen_base.lock();
    defer frozen_base.unlock();
    try frozen_base.checkOpen();
    if (!frozen_base.frozen or frozen_base.store_owner != null or frozen_base.overlay.revision != 0) return error.NotFrozen;
    const overlay_owner = try Owner.create(cap);
    errdefer c_allocator.destroy(overlay_owner);
    try overlay_owner.loadOverlay(frozen_base);
    return overlay_owner;
}

// ---------------------------------------------------------------- C ABI

pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    reserved: u64 = 0,
    /// SKIP_REFUSED (skip mode), SEED (seed present).
    flags: u32 = 0,
    reserved_flags: u32 = 0,
    seed: [16]u8 = @splat(0),
    cancellation: ?*Cancellation = null,
};

comptime {
    std.debug.assert(@sizeOf(Options) == 48 and @offsetOf(Options, "seed") == 24 and @offsetOf(Options, "cancellation") == 40);
}

fn readOptions(input: ?*const Options) !RunOptions {
    const options = input orelse return .{};
    if (options.abi_version != 1 or options.descriptor_size < @sizeOf(Options) or options.reserved != 0 or options.reserved_flags != 0) return error.InvalidArgument;
    if (options.flags & ~(flag_skip_refused | flag_seed) != 0) return error.InvalidArgument;
    return .{
        .mode = if (options.flags & flag_skip_refused != 0) .skip else .fail,
        .seed = if (options.flags & flag_seed != 0) options.seed else @splat(0),
        .cancellation = options.cancellation,
    };
}

pub export fn slopifc_native_edit_freeze_base(owner: ?*Owner, out: ?*?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    freezeLocked(model) catch |err| return abi.fail(err_out, err, .{ .current = model.overlay.revision });
    model.retain();
    target.* = model;
    return .ok;
}

pub export fn slopifc_native_edit_open_overlay(base_owner: ?*Owner, input: ?*const abi.Options, out: ?*?*Owner, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const frozen_base = base_owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const options = abi.readOptions(input, 0, true) catch |err| return abi.fail(err_out, err, .{});
    Cancellation.check(options.cancellation) catch |err| return abi.fail(err_out, err, .{});
    frozen_base.retain();
    defer frozen_base.release();
    target.* = openOverlay(frozen_base, options.memory_cap_bytes) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

pub export fn slopifc_native_edit_apply_edit_list(owner: ?*Owner, layers_ptr: ?[*]const Bytes, count: u64, input: ?*const Options, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const options = readOptions(input) catch |err| return abi.fail(err_out, err, .{});
    const spans = abi.readSlice(Bytes, layers_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    var scratch: std.heap.ArenaAllocator = .init(c_allocator);
    defer scratch.deinit();
    const layers = scratch.allocator().alloc([]const u8, spans.len) catch return abi.fail(err_out, error.OutOfMemory, .{});
    for (spans, layers, 0..) |span, *layer, i| layer.* = span.slice() catch |err| return abi.fail(err_out, err, .{ .request_index = i });
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var failure: LayerFailure = .{};
    var refused = false;
    const result = applyLocked(model, layers, options, &failure, &refused) catch |err| {
        const status = abi.fail(err_out, err, .{ .request_index = failure.layer, .product_index = failure.entry, .current = model.overlay.revision });
        return status;
    };
    target.* = result;
    if (refused) return abi.fail(err_out, error.EditListRefused, .{});
    return .ok;
}

pub export fn slopifc_native_edit_result_edit_list_view(handle: ?*const Result, out: ?*ListView, capacity: u32) Status {
    const result = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(ListView) or result.view.kind != result_kind) return .invalid_argument;
    target.* = (result.edit_list orelse return .invalid_argument).view;
    return .ok;
}

/// Canonical edit list v1 bytes of one layer (a read result's bytes).
pub export fn slopifc_native_edit_canonical_edit_list(data: ?[*]const u8, len: u64, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const bytes = (Bytes{ .ptr = data, .len = len }).slice() catch |err| return abi.fail(err_out, err, .{});
    const canonical = canonicalList(c_allocator, bytes) catch |err| return abi.fail(err_out, err, .{});
    defer c_allocator.free(canonical);
    const result = Result.create(7, 0) catch return abi.fail(err_out, error.OutOfMemory, .{});
    result.read = .{ .arena = .init(c_allocator), .view = .{ .cursor = .{} } };
    const owned = &result.read.?;
    owned.setBytes(owned.arena.allocator().dupe(u8, canonical) catch {
        result.release();
        return abi.fail(err_out, error.OutOfMemory, .{});
    });
    result.view.bytes = owned.view.bytes;
    target.* = result;
    return .ok;
}

test {
    _ = @import("native_edit_list_tests.zig");
}
