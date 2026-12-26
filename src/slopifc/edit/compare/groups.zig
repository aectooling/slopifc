//! Compare v1 change grouping (`group = .same_change`, #343).
//!
//! Collapses identical comparison entries in core memory before crossing
//! FFI/WASM: entries with identical `(type, category, kind, attribute/field/role,
//! before, after)` become one `Group` with `count` and the list of Express IDs.
//!
//! Specializations required for repetitive BIM edits (47 identical kitchens,
//! thousands of panels):
//! - Group identity is keyed on full canonical before/after digests across
//!   every category, completely independent of `preview_bytes`.
//! - Representation changes group by canonical SHA-256 shape digests before
//!   and after (Express-ID-independent).
//! - List attribute changes, list-valued property changes (`IfcPropertyListValue`,
//!   `IfcPropertyEnumeratedValue`), and relationship membership changes group by
//!   their multiset delta (what was removed and what was added after cancelling
//!   matched items by canonical identity), using entity class names for rooted
//!   items so 47 rooms losing 1 `IfcWall` each collapse into 1 group of 47.
//! - Multi-field properties (`IfcPropertyBoundedValue`, `IfcPropertyTableValue`,
//!   `IfcPropertyReferenceValue`, etc.) hash all value attributes and format
//!   their non-omitted fields accurately.
//! - Provenance groups track the actual affected subject entity IDs and classes,
//!   and duplicate-GUID unresolved incidents preserve class and incident
//!   boundaries with `count == products.len`.
const std = @import("std");
const polling = @import("control.zig");
const Control = polling.Control;
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const types = @import("types.zig");
const ev = @import("evidence.zig");
const routing = @import("routing.zig");
const descent = @import("descent.zig");
const result_mod = @import("result.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const DeltaItem = struct {
    item: []const u8,
    count: u32,
    /// Full canonical digest for anonymous/value items so distinct items never
    /// collide even if their display text is truncated.
    digest: ?[32]u8 = null,
};

pub const ListDelta = struct {
    removed: []const DeltaItem = &.{},
    added: []const DeltaItem = &.{},
    /// Optional canonical context digest (e.g., list property subtype + stable
    /// extra attributes such as Unit or EnumerationReference).
    context_digest: ?[32]u8 = null,
};

pub const PathStep = struct {
    attribute: u16,
    member: u32,
    type_name: []const u8,
};

pub const ShapePair = struct {
    before: ?[32]u8 = null,
    after: ?[32]u8 = null,
};

pub const Subject = struct {
    id: u64,
    type_name: []const u8,
};

pub const Override = union(enum) {
    shape: ShapePair,
    list_delta: ListDelta,
    canonical: struct {
        before_digest: ?[32]u8 = null,
        after_digest: ?[32]u8 = null,
        before_value: ?result_mod.Value = null,
        after_value: ?result_mod.Value = null,
        replace_values: bool = false,
    },
    provenance: struct {
        before_digest: ?[32]u8 = null,
        after_digest: ?[32]u8 = null,
        subjects: std.ArrayList(Subject) = .empty,
    },
};

pub fn deinitOverrides(a: std.mem.Allocator, overrides: *std.AutoHashMapUnmanaged(u32, Override)) void {
    var it = overrides.valueIterator();
    while (it.next()) |ov| switch (ov.*) {
        .provenance => |*p| p.subjects.deinit(a),
        else => {},
    };
    overrides.deinit(a);
}

pub fn textDigest(text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(text, &out, .{});
    return out;
}

pub fn trimmedTextDigest(raw: []const u8) [32]u8 {
    return textDigest(std.mem.trim(u8, raw, " \t\r\n"));
}

/// Format all non-omitted value attributes (`2..count-1`) of a multi-field
/// property (e.g. `IfcPropertyBoundedValue`, `IfcPropertyTableValue`,
/// `IfcPropertyReferenceValue`) as `"AttrName=STEP, ..."`.
pub fn formatMultiFieldProperty(
    arena: std.mem.Allocator,
    evidence: *const ev.Evidence,
    row: pin.Row,
    preview_bytes: u32,
    control: Control,
) !result_mod.Value {
    const count = evidence.borrow.attributeCount(row);
    var buf: std.ArrayList(u8) = .empty;
    var index: u16 = 2;
    var first = true;
    while (index < count) : (index += 1) {
        try control.rows(.traversal, index);
        const raw = std.mem.trim(u8, evidence.borrow.attribute(row, index) orelse "", " \t\r\n");
        if (raw.len == 0 or std.mem.eql(u8, raw, "$")) continue;
        if (!first) try buf.appendSlice(arena, ", ");
        first = false;
        if (evidence.table.schema.attributeNameAt(row.type_id, index)) |attr_name| {
            if (attr_name.len != 0) {
                try buf.appendSlice(arena, attr_name);
                try buf.append(arena, '=');
            }
        }
        try buf.appendSlice(arena, raw);
    }
    if (first) try buf.append(arena, '$');
    const full = buf.items;
    const n = @min(full.len, preview_bytes);
    return .{
        .kind = .string,
        .step = full[0..n],
        .scalar = full[0..n],
        .length = full.len,
        .truncated = n < full.len,
    };
}

pub const Group = struct {
    count: u64,
    entity_type: []const u8,
    section: types.Section,
    kind: types.Kind,
    attribute: ?result_mod.AttributeInfo = null,
    field: ?result_mod.FieldInfo = null,
    role: []const u8 = "",
    routes: []const []const u8 = &.{},
    path_steps: []const PathStep = &.{},
    /// Discriminator for project/header entries or duplicate-GUID incidents.
    scope_key: []const u8 = "",
    before: ?result_mod.Value = null,
    after: ?result_mod.Value = null,
    delta: ?ListDelta = null,
    has_canonical_key: bool = false,
    key_before_digest: ?[32]u8 = null,
    key_after_digest: ?[32]u8 = null,
    reason: ?types.Reason = null,
    detail: []const u8 = "",
    products: []const u64 = &.{},
    first_entry: u32 = 0,
};

pub fn combineShapePairs(direct: ShapePair, typed: ShapePair) ShapePair {
    return .{
        .before = combineOptionalDigest(direct.before, typed.before),
        .after = combineOptionalDigest(direct.after, typed.after),
    };
}

fn combineOptionalDigest(a_opt: ?[32]u8, b_opt: ?[32]u8) ?[32]u8 {
    if (a_opt == null and b_opt == null) return null;
    var sha = Sha256.init(.{});
    sha.update("direct+type");
    if (a_opt) |d| {
        sha.update(&.{1});
        sha.update(&d);
    } else sha.update(&.{0});
    if (b_opt) |d| {
        sha.update(&.{1});
        sha.update(&d);
    } else sha.update(&.{0});
    return sha.finalResult();
}

// ---------------------------------------------------------------------------
// List and relationship multiset delta computation

const ElemKind = enum(u8) { guid, anon, value, dangling };

const ListElement = struct {
    kind: ElemKind,
    /// Canonical item identity used to cancel unchanged elements across sides.
    id: [32]u8,
    /// Display/grouping label for unmatched (removed/added) items.
    label: []const u8,
    digest: ?[32]u8 = null,

    fn less(_: void, x: ListElement, y: ListElement) bool {
        if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
        const id_ord = std.mem.order(u8, &x.id, &y.id);
        if (id_ord != .eq) return id_ord == .lt;
        return std.mem.order(u8, x.label, y.label) == .lt;
    }

    fn sameIdentity(x: ListElement, y: ListElement) bool {
        return x.kind == y.kind and std.mem.eql(u8, &x.id, &y.id);
    }
};

fn parseListSide(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    evidence: *ev.Evidence,
    raw: []const u8,
    preview_bytes: u32,
    control: Control,
    out: *std.ArrayList(ListElement),
) !void {
    const scanned = lazy.scan(raw) orelse return;
    if (scanned.kind != .list) return;
    var it = lazy.ElementIterator.init(scanned.inner);
    var i: usize = 0;
    while (it.next()) |elem_raw| : (i += 1) {
        try control.rows(.traversal, i);
        const v = lazy.scan(elem_raw) orelse continue;
        if (v.kind == .ref) {
            const row = evidence.borrow.byId(v.ref) orelse {
                var id: [32]u8 = @splat(0);
                std.mem.writeInt(u64, id[0..8], v.ref, .little);
                try out.append(scratch, .{ .kind = .dangling, .id = id, .label = "#?" });
                continue;
            };
            const type_name = evidence.table.typeName(row.type_id);
            if (evidence.table.flagsOf(row.type_id).root) {
                const guid = ev.readGuid(evidence.borrow, row);
                if (guid.valid) {
                    const key: [22]u8 = guid.text[0..22].*;
                    if (!evidence.duplicates.contains(key)) {
                        var id: [32]u8 = @splat(0);
                        @memcpy(id[0..22], &key);
                        try out.append(scratch, .{ .kind = .guid, .id = id, .label = type_name });
                        continue;
                    }
                }
            }
            const digest = try evidence.referenceDigest(row.slot);
            const hex_prefix = std.fmt.bytesToHex(digest.bytes[0..8], .lower);
            const label = try std.fmt.allocPrint(arena, "{s} sha256:{s}", .{ type_name, hex_prefix });
            try out.append(scratch, .{ .kind = .anon, .id = digest.bytes, .label = label, .digest = digest.bytes });
        } else {
            const digest = try evidence.valueDigest(v);
            const text = v.text;
            const n = @min(text.len, preview_bytes);
            const label = try arena.dupe(u8, text[0..n]);
            try out.append(scratch, .{ .kind = .value, .id = digest.bytes, .label = label, .digest = digest.bytes });
        }
    }
}

const RawDeltaEntry = struct {
    label: []const u8,
    digest: ?[32]u8,

    /// Sort digest-bearing items strictly by canonical digest (completely
    /// independent of display label / preview_bytes); label is only a
    /// deterministic tie-breaker for choosing the representative display text.
    fn less(_: void, x: RawDeltaEntry, y: RawDeltaEntry) bool {
        if (x.digest != null or y.digest != null) {
            if (x.digest == null) return true;
            if (y.digest == null) return false;
            const dig_ord = std.mem.order(u8, &x.digest.?, &y.digest.?);
            if (dig_ord != .eq) return dig_ord == .lt;
            return std.mem.order(u8, x.label, y.label) == .lt;
        }
        return std.mem.order(u8, x.label, y.label) == .lt;
    }

    fn eql(x: RawDeltaEntry, y: RawDeltaEntry) bool {
        if (x.digest != null or y.digest != null) {
            if (x.digest == null or y.digest == null) return false;
            return std.mem.eql(u8, &x.digest.?, &y.digest.?);
        }
        return std.mem.eql(u8, x.label, y.label);
    }
};

fn aggregateDelta(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    raw: []RawDeltaEntry,
    control: Control,
) ![]const DeltaItem {
    if (raw.len == 0) return &.{};
    try control.sort(scratch, .traversal, RawDeltaEntry, raw, {}, RawDeltaEntry.less);
    var out: std.ArrayList(DeltaItem) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        try control.rows(.traversal, i);
        var j = i + 1;
        while (j < raw.len and RawDeltaEntry.eql(raw[i], raw[j])) : (j += 1) {}
        try out.append(arena, .{
            .item = raw[i].label,
            .count = @intCast(j - i),
            .digest = raw[i].digest,
        });
        i = j;
    }
    return out.items;
}

/// Compute the canonical multiset delta between two STEP list attribute values.
/// Returns `null` when neither side is a list, when one side is a non-list
/// non-omitted value, or when the multiset delta is empty (pure list reorder
/// or `$` vs `()`).
pub fn computeListDelta(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    le: *ev.Evidence,
    re: *ev.Evidence,
    lraw: []const u8,
    rraw: []const u8,
    preview_bytes: u32,
    control: Control,
) !?ListDelta {
    const lv = lazy.scan(lraw);
    const rv = lazy.scan(rraw);
    const l_list = lv != null and lv.?.kind == .list;
    const r_list = rv != null and rv.?.kind == .list;
    if (!l_list and !r_list) return null;
    const l_ok = l_list or lv == null or lv.?.kind == .omitted;
    const r_ok = r_list or rv == null or rv.?.kind == .omitted;
    if (!l_ok or !r_ok) return null;

    var left_items: std.ArrayList(ListElement) = .empty;
    defer left_items.deinit(scratch);
    var right_items: std.ArrayList(ListElement) = .empty;
    defer right_items.deinit(scratch);

    try parseListSide(arena, scratch, le, lraw, preview_bytes, control, &left_items);
    try parseListSide(arena, scratch, re, rraw, preview_bytes, control, &right_items);

    try control.sort(scratch, .traversal, ListElement, left_items.items, {}, ListElement.less);
    try control.sort(scratch, .traversal, ListElement, right_items.items, {}, ListElement.less);

    var removed_raw: std.ArrayList(RawDeltaEntry) = .empty;
    defer removed_raw.deinit(scratch);
    var added_raw: std.ArrayList(RawDeltaEntry) = .empty;
    defer added_raw.deinit(scratch);

    var i: usize = 0;
    var j: usize = 0;
    while (i < left_items.items.len and j < right_items.items.len) {
        try control.rows(.traversal, i + j);
        const x = left_items.items[i];
        const y = right_items.items[j];
        if (ListElement.sameIdentity(x, y)) {
            i += 1;
            j += 1;
        } else if (ListElement.less({}, x, y)) {
            try removed_raw.append(scratch, .{ .label = x.label, .digest = x.digest });
            i += 1;
        } else {
            try added_raw.append(scratch, .{ .label = y.label, .digest = y.digest });
            j += 1;
        }
    }
    while (i < left_items.items.len) : (i += 1) {
        try control.rows(.traversal, i);
        const x = left_items.items[i];
        try removed_raw.append(scratch, .{ .label = x.label, .digest = x.digest });
    }
    while (j < right_items.items.len) : (j += 1) {
        try control.rows(.traversal, j);
        const y = right_items.items[j];
        try added_raw.append(scratch, .{ .label = y.label, .digest = y.digest });
    }

    if (removed_raw.items.len == 0 and added_raw.items.len == 0) return null;

    return .{
        .removed = try aggregateDelta(arena, scratch, removed_raw.items, control),
        .added = try aggregateDelta(arena, scratch, added_raw.items, control),
    };
}

/// Compute the multiset delta between two sorted relationship MemberKey lists.
pub fn computeRelationshipDelta(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    role: routing.Role,
    left_keys: []const routing.MemberKey,
    right_keys: []const routing.MemberKey,
    left_ev: *const ev.Evidence,
    right_ev: *const ev.Evidence,
    left_names: []const []const u8,
    right_names: []const []const u8,
    control: Control,
) !?ListDelta {
    var removed_raw: std.ArrayList(RawDeltaEntry) = .empty;
    defer removed_raw.deinit(scratch);
    var added_raw: std.ArrayList(RawDeltaEntry) = .empty;
    defer added_raw.deinit(scratch);

    var i: usize = 0;
    var j: usize = 0;
    while (i < left_keys.len and j < right_keys.len) {
        try control.rows(.traversal, i + j);
        const x = left_keys[i];
        const y = right_keys[j];
        if (routing.MemberKey.eql(x, y)) {
            i += 1;
            j += 1;
        } else if (routing.MemberKey.less({}, x, y)) {
            try removed_raw.append(scratch, try relationshipDeltaEntry(arena, role, x, left_ev, left_names[i]));
            i += 1;
        } else {
            try added_raw.append(scratch, try relationshipDeltaEntry(arena, role, y, right_ev, right_names[j]));
            j += 1;
        }
    }
    while (i < left_keys.len) : (i += 1) {
        try control.rows(.traversal, i);
        try removed_raw.append(scratch, try relationshipDeltaEntry(arena, role, left_keys[i], left_ev, left_names[i]));
    }
    while (j < right_keys.len) : (j += 1) {
        try control.rows(.traversal, j);
        try added_raw.append(scratch, try relationshipDeltaEntry(arena, role, right_keys[j], right_ev, right_names[j]));
    }

    if (removed_raw.items.len == 0 and added_raw.items.len == 0) return null;

    return .{
        .removed = try aggregateDelta(arena, scratch, removed_raw.items, control),
        .added = try aggregateDelta(arena, scratch, added_raw.items, control),
    };
}

fn relationshipDeltaEntry(
    arena: std.mem.Allocator,
    role: routing.Role,
    key: routing.MemberKey,
    evidence: *const ev.Evidence,
    name: []const u8,
) !RawDeltaEntry {
    switch (key.tag) {
        'G' => {
            if (role == .openings) {
                if (evidence.borrow.rowAt(key.target)) |row| {
                    return .{ .label = evidence.table.typeName(row.type_id), .digest = null };
                }
            }
            return .{ .label = try arena.dupe(u8, key.bytes[0..22]), .digest = null };
        },
        'D' => {
            const hex_prefix = std.fmt.bytesToHex(key.bytes[0..8], .lower);
            const label = if (name.len != 0)
                try std.fmt.allocPrint(arena, "{s} sha256:{s}", .{ name, hex_prefix })
            else
                try std.fmt.allocPrint(arena, "sha256:{s}", .{hex_prefix});
            return .{ .label = label, .digest = key.bytes };
        },
        else => return .{ .label = "unresolved", .digest = null },
    }
}

// ---------------------------------------------------------------------------
// Value formatting for canonical group representations

fn shapeValue(arena: std.mem.Allocator, digest: ?[32]u8) !?result_mod.Value {
    const d = digest orelse return null;
    const hex = std.fmt.bytesToHex(d, .lower);
    const text = try std.fmt.allocPrint(arena, "sha256:{s}", .{hex});
    return .{
        .kind = .string,
        .step = text,
        .scalar = text,
        .length = text.len,
        .truncated = false,
    };
}

fn deltaSideValue(arena: std.mem.Allocator, items: []const DeltaItem, preview_bytes: u32, control: Control) !?result_mod.Value {
    if (items.len == 0) return null;
    var buf: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, i| {
        try control.rows(.finalization, i);
        if (i != 0) try buf.appendSlice(arena, ", ");
        try buf.print(arena, "{d} {s}", .{ it.count, it.item });
    }
    const full = buf.items;
    const n = @min(full.len, preview_bytes);
    return .{
        .kind = .string,
        .step = full[0..n],
        .scalar = full[0..n],
        .length = full.len,
        .truncated = n < full.len,
    };
}

// ---------------------------------------------------------------------------
// Grouping builder

fn hashString(h: *std.hash.Wyhash, s: []const u8) void {
    const len: u64 = s.len;
    h.update(std.mem.asBytes(&len));
    h.update(s);
}

fn hashValue(h: *std.hash.Wyhash, v_opt: ?result_mod.Value) void {
    if (v_opt) |v| {
        const kind_int = @backingInt(v.kind);
        h.update(&.{ 1, @intFromBool(v.truncated) });
        h.update(std.mem.asBytes(&kind_int));
        h.update(std.mem.asBytes(&v.length));
        hashString(h, v.wrapper);
        hashString(h, v.step);
        hashString(h, v.scalar);
        hashString(h, v.unit);
    } else h.update(&.{0});
}

fn valueEql(a_opt: ?result_mod.Value, b_opt: ?result_mod.Value) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    const x = a_opt.?;
    const y = b_opt.?;
    return x.kind == y.kind and
        x.truncated == y.truncated and
        x.length == y.length and
        std.mem.eql(u8, x.wrapper, y.wrapper) and
        std.mem.eql(u8, x.step, y.step) and
        std.mem.eql(u8, x.scalar, y.scalar) and
        std.mem.eql(u8, x.unit, y.unit);
}

fn hashDelta(h: *std.hash.Wyhash, d_opt: ?ListDelta) void {
    if (d_opt) |d| {
        h.update(&.{1});
        hashOptDigest(h, d.context_digest);
        for ([_][]const DeltaItem{ d.removed, d.added }) |side| {
            const len: u64 = side.len;
            h.update(std.mem.asBytes(&len));
            for (side) |it| {
                h.update(std.mem.asBytes(&it.count));
                if (it.digest) |dig| {
                    // Canonical digest uniquely identifies anonymous/value items
                    // independently of preview_bytes truncation.
                    h.update(&.{1});
                    h.update(&dig);
                } else {
                    h.update(&.{0});
                    hashString(h, it.item);
                }
            }
        }
    } else h.update(&.{0});
}

fn deltaSliceEql(x: []const DeltaItem, y: []const DeltaItem) bool {
    if (x.len != y.len) return false;
    for (x, y) |a_it, b_it| {
        if (a_it.count != b_it.count) return false;
        if (a_it.digest != null or b_it.digest != null) {
            if (a_it.digest == null or b_it.digest == null) return false;
            if (!std.mem.eql(u8, &a_it.digest.?, &b_it.digest.?)) return false;
        } else if (!std.mem.eql(u8, a_it.item, b_it.item)) {
            return false;
        }
    }
    return true;
}

fn deltaEql(a_opt: ?ListDelta, b_opt: ?ListDelta) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    return optDigestEql(a_opt.?.context_digest, b_opt.?.context_digest) and
        deltaSliceEql(a_opt.?.removed, b_opt.?.removed) and
        deltaSliceEql(a_opt.?.added, b_opt.?.added);
}

fn optDigestEql(a_opt: ?[32]u8, b_opt: ?[32]u8) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    return std.mem.eql(u8, &a_opt.?, &b_opt.?);
}

fn hashOptDigest(h: *std.hash.Wyhash, d_opt: ?[32]u8) void {
    if (d_opt) |d| {
        h.update(&.{1});
        h.update(&d);
    } else h.update(&.{0});
}

fn optDigestOrder(a_opt: ?[32]u8, b_opt: ?[32]u8) std.math.Order {
    if (a_opt == null and b_opt == null) return .eq;
    if (a_opt == null) return .lt;
    if (b_opt == null) return .gt;
    return std.mem.order(u8, &a_opt.?, &b_opt.?);
}

fn fieldEql(a_opt: ?result_mod.FieldInfo, b_opt: ?result_mod.FieldInfo) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    const x = a_opt.?;
    const y = b_opt.?;
    if (x.editable != y.editable) return false;
    if (!std.mem.eql(u8, x.key, y.key)) return false;
    if (!std.mem.eql(u8, x.kind, y.kind)) return false;
    if (!std.mem.eql(u8, x.set, y.set)) return false;
    if (!std.mem.eql(u8, x.source_from, y.source_from)) return false;
    if (!std.mem.eql(u8, x.source_to, y.source_to)) return false;
    if (x.path.len != y.path.len) return false;
    for (x.path, y.path) |px, py| if (!std.mem.eql(u8, px, py)) return false;
    return true;
}

fn attrEql(a_opt: ?result_mod.AttributeInfo, b_opt: ?result_mod.AttributeInfo) bool {
    if (a_opt == null and b_opt == null) return true;
    if (a_opt == null or b_opt == null) return false;
    return a_opt.?.index == b_opt.?.index and std.mem.eql(u8, a_opt.?.name, b_opt.?.name);
}

fn slicesEql(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |sx, sy| if (!std.mem.eql(u8, sx, sy)) return false;
    return true;
}

fn pathStepsEql(x: []const PathStep, y: []const PathStep) bool {
    if (x.len != y.len) return false;
    for (x, y) |px, py| {
        if (px.attribute != py.attribute or px.member != py.member or !std.mem.eql(u8, px.type_name, py.type_name)) return false;
    }
    return true;
}

const GroupKey = struct {
    entity_type: []const u8,
    section: types.Section,
    kind: types.Kind,
    attribute: ?result_mod.AttributeInfo,
    field: ?result_mod.FieldInfo,
    role: []const u8,
    routes: []const []const u8,
    path_steps: []const PathStep,
    scope_key: []const u8,
    before: ?result_mod.Value,
    after: ?result_mod.Value,
    delta: ?ListDelta,
    has_canonical_key: bool,
    key_before_digest: ?[32]u8,
    key_after_digest: ?[32]u8,
    reason: ?types.Reason,
    detail: []const u8,

    fn hash(self: GroupKey) u64 {
        var h = std.hash.Wyhash.init(0x343_0001);
        hashString(&h, self.entity_type);
        h.update(&.{ @backingInt(self.section), @backingInt(self.kind), @intFromBool(self.has_canonical_key) });
        if (self.attribute) |at| {
            h.update(&.{1});
            h.update(std.mem.asBytes(&at.index));
            hashString(&h, at.name);
        } else h.update(&.{0});
        if (self.field) |f| {
            h.update(&.{ 1, @intFromBool(f.editable) });
            hashString(&h, f.key);
            hashString(&h, f.kind);
            hashString(&h, f.set);
            hashString(&h, f.source_from);
            hashString(&h, f.source_to);
            for (f.path) |p| hashString(&h, p);
        } else h.update(&.{0});
        hashString(&h, self.role);
        for (self.routes) |r| hashString(&h, r);
        for (self.path_steps) |step| {
            h.update(std.mem.asBytes(&step.attribute));
            h.update(std.mem.asBytes(&step.member));
            hashString(&h, step.type_name);
        }
        hashString(&h, self.scope_key);
        if (self.delta != null) {
            hashDelta(&h, self.delta);
        } else if (self.has_canonical_key) {
            hashOptDigest(&h, self.key_before_digest);
            hashOptDigest(&h, self.key_after_digest);
        } else {
            hashValue(&h, self.before);
            hashValue(&h, self.after);
        }
        if (self.reason) |r| h.update(&.{ 1, @backingInt(r) }) else h.update(&.{0});
        hashString(&h, self.detail);
        return h.final();
    }

    fn eql(x: GroupKey, y: GroupKey) bool {
        if (x.section != y.section or
            x.kind != y.kind or
            x.reason != y.reason or
            x.has_canonical_key != y.has_canonical_key or
            (x.delta != null) != (y.delta != null) or
            !std.mem.eql(u8, x.entity_type, y.entity_type) or
            !attrEql(x.attribute, y.attribute) or
            !fieldEql(x.field, y.field) or
            !std.mem.eql(u8, x.role, y.role) or
            !slicesEql(x.routes, y.routes) or
            !pathStepsEql(x.path_steps, y.path_steps) or
            !std.mem.eql(u8, x.scope_key, y.scope_key) or
            !std.mem.eql(u8, x.detail, y.detail))
        {
            return false;
        }
        if (x.delta != null) return deltaEql(x.delta, y.delta);
        if (x.has_canonical_key) {
            return optDigestEql(x.key_before_digest, y.key_before_digest) and
                optDigestEql(x.key_after_digest, y.key_after_digest);
        }
        return valueEql(x.before, y.before) and valueEql(x.after, y.after);
    }
};

const KeyContext = struct {
    pub fn hash(_: @This(), k: GroupKey) u64 {
        return k.hash();
    }
    pub fn eql(_: @This(), x: GroupKey, y: GroupKey) bool {
        return GroupKey.eql(x, y);
    }
};

const GroupBuilder = struct {
    group: Group,
    products: std.ArrayList(u64) = .empty,
};

fn stripPathIds(arena: std.mem.Allocator, steps: []const descent.Step) ![]const PathStep {
    if (steps.len == 0) return &.{};
    const out = try arena.alloc(PathStep, steps.len);
    for (steps, out) |s, *o| {
        o.* = .{ .attribute = s.attribute, .member = s.member, .type_name = s.type_name };
    }
    return out;
}

fn duplicateEntityType(locators: []const result_mod.Locator) []const u8 {
    if (locators.len == 0) return "";
    const first = locators[0].type_name;
    for (locators[1..]) |loc| {
        if (!std.mem.eql(u8, loc.type_name, first)) return "";
    }
    return first;
}

fn appendToGroup(
    b: std.mem.Allocator,
    builders: *std.ArrayList(GroupBuilder),
    index_map: *std.HashMapUnmanaged(GroupKey, u32, KeyContext, std.hash_map.default_max_load_percentage),
    key: GroupKey,
    pos: u32,
    increment: u64,
    product_id: ?u64,
) !*GroupBuilder {
    const gop = try index_map.getOrPut(b, key);
    if (!gop.found_existing) {
        const idx: u32 = @intCast(builders.items.len);
        gop.value_ptr.* = idx;
        try builders.append(b, .{
            .group = .{
                .count = 0,
                .entity_type = key.entity_type,
                .section = key.section,
                .kind = key.kind,
                .attribute = key.attribute,
                .field = key.field,
                .role = key.role,
                .routes = key.routes,
                .path_steps = key.path_steps,
                .scope_key = key.scope_key,
                .before = key.before,
                .after = key.after,
                .delta = key.delta,
                .has_canonical_key = key.has_canonical_key,
                .key_before_digest = key.key_before_digest,
                .key_after_digest = key.key_after_digest,
                .reason = key.reason,
                .detail = key.detail,
                .first_entry = pos,
            },
        });
    }
    const gb = &builders.items[gop.value_ptr.*];
    gb.group.count += increment;
    if (product_id) |id| try gb.products.append(b, id);
    return gb;
}

/// Group every finalized entry of `res` by identical change.
/// Entries are walked in finalized `res.order`, so product ID lists and group
/// tie-breaking are deterministic and match between fast and full paths.
pub fn buildGroups(
    res: *result_mod.Result,
    overrides: *const std.AutoHashMapUnmanaged(u32, Override),
    control: Control,
) !void {
    const a = res.arena();
    const b = res.backing();

    var builders: std.ArrayList(GroupBuilder) = .empty;
    defer {
        for (builders.items) |*gb| gb.products.deinit(b);
        builders.deinit(b);
    }
    var index_map: std.HashMapUnmanaged(GroupKey, u32, KeyContext, std.hash_map.default_max_load_percentage) = .empty;
    defer index_map.deinit(b);

    for (res.order, 0..) |tag, pos| {
        try control.rows(.finalization, pos);
        const e = res.entryAt(pos);
        const ov_opt: ?Override = if (tag & result_mod.identity_tag == 0) overrides.get(tag) else null;

        // Provenance entries aggregate multiple affected subjects (products/roots)
        // sharing an IfcOwnerHistory pair: emit group contributions per subject
        // class with the actual affected subject IDs.
        if (ov_opt) |ov| switch (ov) {
            .provenance => |prov| {
                for (prov.subjects.items, 0..) |subj, j| {
                    try control.rows(.finalization, j);
                    const key: GroupKey = .{
                        .entity_type = subj.type_name,
                        .section = e.section,
                        .kind = e.kind,
                        .attribute = e.attribute,
                        .field = e.field,
                        .role = e.role,
                        .routes = e.routes,
                        .path_steps = &.{},
                        .scope_key = "",
                        .before = e.before,
                        .after = e.after,
                        .delta = null,
                        .has_canonical_key = true,
                        .key_before_digest = prov.before_digest,
                        .key_after_digest = prov.after_digest,
                        .reason = e.reason,
                        .detail = "",
                    };
                    _ = try appendToGroup(b, &builders, &index_map, key, @intCast(pos), 1, subj.id);
                }
                continue;
            },
            else => {},
        };

        // Duplicate-GUID unresolved entries: preserve entity class (when uniform)
        // and incident boundary (`e.key`), with `count == products.len`.
        if (e.kind == .duplicate_guid) {
            const entity_type = duplicateEntityType(e.locators);
            const key: GroupKey = .{
                .entity_type = entity_type,
                .section = e.section,
                .kind = e.kind,
                .attribute = e.attribute,
                .field = e.field,
                .role = e.role,
                .routes = e.routes,
                .path_steps = &.{},
                .scope_key = e.key,
                .before = e.before,
                .after = e.after,
                .delta = null,
                .has_canonical_key = false,
                .key_before_digest = null,
                .key_after_digest = null,
                .reason = e.reason,
                .detail = e.detail,
            };
            const gb = try appendToGroup(b, &builders, &index_map, key, @intCast(pos), e.locators.len, null);
            for (e.locators, 0..) |loc, j| {
                try control.rows(.finalization, j);
                try gb.products.append(b, loc.id);
            }
            continue;
        }

        const side = e.from orelse e.to;
        const entity_type: []const u8 = if (side) |loc| loc.type_name else "";
        const scope_key: []const u8 = if (entity_type.len == 0 and e.section != .unresolved) e.key else if (e.kind == .unit_mismatch and entity_type.len == 0) e.key else "";

        var before = e.before;
        var after = e.after;
        var delta: ?ListDelta = null;
        var has_canonical_key = false;
        var key_before_digest: ?[32]u8 = null;
        var key_after_digest: ?[32]u8 = null;
        var path_steps: []const PathStep = &.{};

        if (ov_opt) |ov| switch (ov) {
            .shape => |sh| {
                before = try shapeValue(a, sh.before);
                after = try shapeValue(a, sh.after);
                has_canonical_key = true;
                key_before_digest = sh.before;
                key_after_digest = sh.after;
            },
            .list_delta => |ld| {
                delta = ld;
                before = try deltaSideValue(a, ld.removed, res.preview_bytes, control);
                after = try deltaSideValue(a, ld.added, res.preview_bytes, control);
                if (e.section == .entity) {
                    // The delta describes the whole list, independent of the
                    // first mismatching member. Keep its nested attribute path.
                    const path = descent.attributePath(e.path);
                    if (path.len > 1) path_steps = try stripPathIds(a, path);
                }
            },
            .canonical => |can| {
                has_canonical_key = true;
                key_before_digest = can.before_digest;
                key_after_digest = can.after_digest;
                if (can.replace_values) {
                    before = can.before_value;
                    after = can.after_value;
                }
                if (e.section == .entity and e.path.len != 0) {
                    path_steps = try stripPathIds(a, e.path);
                }
            },
            .provenance => unreachable,
        } else if (e.section == .entity and e.path.len != 0) {
            path_steps = try stripPathIds(a, e.path);
        }

        const key: GroupKey = .{
            .entity_type = entity_type,
            .section = e.section,
            .kind = e.kind,
            .attribute = e.attribute,
            .field = e.field,
            .role = e.role,
            .routes = e.routes,
            .path_steps = path_steps,
            .scope_key = scope_key,
            .before = before,
            .after = after,
            .delta = delta,
            .has_canonical_key = has_canonical_key,
            .key_before_digest = key_before_digest,
            .key_after_digest = key_after_digest,
            .reason = e.reason,
            .detail = e.detail,
        };

        const increment: u64 = if (e.section == .provenance and e.count != 0) e.count else 1;
        _ = try appendToGroup(b, &builders, &index_map, key, @intCast(pos), increment, if (side) |loc| loc.id else null);
    }

    const out = try a.alloc(Group, builders.items.len);
    for (builders.items, out, 0..) |*gb, *dest, i| {
        try control.rows(.finalization, i);
        dest.* = gb.group;
        dest.products = try a.dupe(u64, gb.products.items);
    }
    try control.sort(b, .finalization, Group, out, {}, groupLess);
    res.groups = out;
}

fn valueStep(v: ?result_mod.Value) []const u8 {
    return if (v) |x| x.step else "";
}

fn groupLess(_: void, x: Group, y: Group) bool {
    if (x.count != y.count) return x.count > y.count;
    if (x.section != y.section) return @backingInt(x.section) < @backingInt(y.section);
    const type_ord = std.mem.order(u8, x.entity_type, y.entity_type);
    if (type_ord != .eq) return type_ord == .lt;
    if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
    const x_attr_idx: i32 = if (x.attribute) |at| at.index else -1;
    const y_attr_idx: i32 = if (y.attribute) |at| at.index else -1;
    if (x_attr_idx != y_attr_idx) return x_attr_idx < y_attr_idx;
    const x_attr_name = if (x.attribute) |at| at.name else "";
    const y_attr_name = if (y.attribute) |at| at.name else "";
    const attr_ord = std.mem.order(u8, x_attr_name, y_attr_name);
    if (attr_ord != .eq) return attr_ord == .lt;
    const x_field_key = if (x.field) |f| f.key else x.role;
    const y_field_key = if (y.field) |f| f.key else y.role;
    const field_ord = std.mem.order(u8, x_field_key, y_field_key);
    if (field_ord != .eq) return field_ord == .lt;
    const scope_ord = std.mem.order(u8, x.scope_key, y.scope_key);
    if (scope_ord != .eq) return scope_ord == .lt;
    const before_ord = std.mem.order(u8, valueStep(x.before), valueStep(y.before));
    if (before_ord != .eq) return before_ord == .lt;
    const after_ord = std.mem.order(u8, valueStep(x.after), valueStep(y.after));
    if (after_ord != .eq) return after_ord == .lt;
    const bd_ord = optDigestOrder(x.key_before_digest, y.key_before_digest);
    if (bd_ord != .eq) return bd_ord == .lt;
    const ad_ord = optDigestOrder(x.key_after_digest, y.key_after_digest);
    if (ad_ord != .eq) return ad_ord == .lt;
    const x_ctx: ?[32]u8 = if (x.delta) |d| d.context_digest else null;
    const y_ctx: ?[32]u8 = if (y.delta) |d| d.context_digest else null;
    const ctx_ord = optDigestOrder(x_ctx, y_ctx);
    if (ctx_ord != .eq) return ctx_ord == .lt;
    return x.first_entry < y.first_entry;
}

// ---------------------------------------------------------------------------
// JSON wire output

pub fn writeGroup(w: *std.Io.Writer, index: u32, g: *const Group, control: Control) !void {
    try w.print("{{\"index\":{d},\"count\":{d},\"type\":", .{ index, g.count });
    if (g.entity_type.len == 0) try w.writeAll("null") else try result_mod.str(w, g.entity_type);
    try w.print(",\"category\":\"{s}\",\"kind\":\"{s}\"", .{ @tagName(g.section), @tagName(g.kind) });
    if (g.attribute) |at| {
        try w.print(",\"attribute\":{{\"index\":{d},\"name\":", .{at.index});
        try result_mod.str(w, at.name);
        try w.writeByte('}');
    }
    if (g.field) |f| {
        try w.writeAll(",\"field\":{\"key\":");
        try result_mod.str(w, f.key);
        try w.writeAll(",\"kind\":");
        try result_mod.str(w, f.kind);
        try w.writeAll(",\"set\":");
        try result_mod.str(w, f.set);
        try w.writeAll(",\"path\":[");
        for (f.path, 0..) |part, i| {
            try control.rows(.paging, i);
            if (i != 0) try w.writeByte(',');
            try result_mod.str(w, part);
        }
        try w.print("],\"editable\":{},\"source\":{{\"from\":", .{f.editable});
        if (f.source_from.len == 0) try w.writeAll("null") else try result_mod.str(w, f.source_from);
        try w.writeAll(",\"to\":");
        if (f.source_to.len == 0) try w.writeAll("null") else try result_mod.str(w, f.source_to);
        try w.writeAll("}}");
    }
    if (g.role.len != 0) {
        try w.writeAll(",\"role\":");
        try result_mod.str(w, g.role);
    }
    if (g.routes.len != 0) {
        try w.writeAll(",\"routes\":[");
        for (g.routes, 0..) |route, i| {
            try control.rows(.paging, i);
            if (i != 0) try w.writeByte(',');
            try result_mod.str(w, route);
        }
        try w.writeByte(']');
    }
    try w.writeAll(",\"before\":");
    try result_mod.Result.writeValue(w, g.before);
    try w.writeAll(",\"after\":");
    try result_mod.Result.writeValue(w, g.after);
    if (g.delta) |d| {
        try w.writeAll(",\"delta\":{\"removed\":[");
        for (d.removed, 0..) |it, i| {
            try control.rows(.paging, i);
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"item\":");
            try result_mod.str(w, it.item);
            try w.print(",\"count\":{d}}}", .{it.count});
        }
        try w.writeAll("],\"added\":[");
        for (d.added, 0..) |it, i| {
            try control.rows(.paging, i);
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"item\":");
            try result_mod.str(w, it.item);
            try w.print(",\"count\":{d}}}", .{it.count});
        }
        try w.writeAll("]}");
    }
    if (g.reason) |r| try w.print(",\"reason\":\"{s}\"", .{@tagName(r)});
    if (g.detail.len != 0) {
        try w.writeAll(",\"detail\":");
        try result_mod.str(w, g.detail);
    }
    try w.writeAll(",\"products\":[");
    for (g.products, 0..) |id, i| {
        try control.rows(.paging, i);
        if (i != 0) try w.writeByte(',');
        try w.print("\"{d}\"", .{id});
    }
    try w.writeAll("]}");
}

// ---------------------------------------------------------------------------
// Unit & integration tests

test "compare groups: 20-home kitchen remodel collapses 40 entries into 4 groups" {
    const t = std.testing;
    const ct = @import("../compare_test.zig");
    const a = t.allocator;

    const buildHomes = struct {
        fn make(allocator: std.mem.Allocator, after: bool, shift: u64) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll(
                "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
                    "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" ++
                    "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n",
            );
            var g: [22]u8 = undefined;
            try w.print("#{d}=IFCPROJECT('{s}',$,'P',$,$,$,$,(#{d}),#{d});\n", .{ 1 + shift, ct.Fixture.guid(&g, 1), 2 + shift, 3 + shift });
            try w.print("#{d}=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#{d},$);\n", .{ 2 + shift, 4 + shift });
            try w.print("#{d}=IFCUNITASSIGNMENT((#{d}));\n", .{ 3 + shift, 5 + shift });
            try w.print("#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);\n", .{ 4 + shift, 6 + shift });
            try w.print("#{d}=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n", .{5 + shift});
            try w.print("#{d}=IFCCARTESIANPOINT((0.,0.,0.));\n", .{6 + shift});
            try w.print("#{d}=IFCDIRECTION((0.,0.,1.));\n", .{7 + shift});
            try w.print("#{d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.6);\n", .{8 + shift});
            // Low shape (#10..#12) and high shape (#13..#15)
            try w.print("#{d}=IFCEXTRUDEDAREASOLID(#{d},$,#{d},0.84);\n", .{ 10 + shift, 8 + shift, 7 + shift });
            try w.print("#{d}=IFCSHAPEREPRESENTATION(#{d},'Body','SweptSolid',(#{d}));\n", .{ 11 + shift, 2 + shift, 10 + shift });
            try w.print("#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ 12 + shift, 11 + shift });
            try w.print("#{d}=IFCEXTRUDEDAREASOLID(#{d},$,#{d},0.9);\n", .{ 13 + shift, 8 + shift, 7 + shift });
            try w.print("#{d}=IFCSHAPEREPRESENTATION(#{d},'Body','SweptSolid',(#{d}));\n", .{ 14 + shift, 2 + shift, 13 + shift });
            try w.print("#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ 15 + shift, 14 + shift });

            var n: u32 = 0;
            while (n < 20) : (n += 1) {
                const changed = after and (n % 2 == 0);
                const base: u64 = 100 + 10 * @as(u64, n) + shift;
                const room = base;
                const counter = base + 1;
                const wall = base + 2;
                const rel = base + 3;
                try w.print("#{d}=IFCSPACE('{s}',$,'Kitchen',$,$,$,$,$,$,$,$);\n", .{ room, ct.Fixture.guid(&g, 1000 + n * 10) });
                const counter_name = if (changed) "Counter of oak" else "Counter";
                const counter_shape = if (changed) 15 + shift else 12 + shift;
                try w.print("#{d}=IFCFURNITURE('{s}',$,'{s}',$,$,$,#{d},$,$);\n", .{ counter, ct.Fixture.guid(&g, 1000 + n * 10 + 1), counter_name, counter_shape });
                if (!changed) {
                    try w.print("#{d}=IFCWALL('{s}',$,'Wall',$,$,$,#{d},$,$);\n", .{ wall, ct.Fixture.guid(&g, 1000 + n * 10 + 2), 12 + shift });
                    try w.print("#{d}=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}',$,$,$,(#{d},#{d}),#{d});\n", .{ rel, ct.Fixture.guid(&g, 1000 + n * 10 + 3), counter, wall, room });
                } else {
                    try w.print("#{d}=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}',$,$,$,(#{d}),#{d});\n", .{ rel, ct.Fixture.guid(&g, 1000 + n * 10 + 3), counter, room });
                }
            }
            try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
            return out.toOwnedSlice();
        }
    }.make;

    const before = try buildHomes(a, false, 0);
    defer a.free(before);
    const after = try buildHomes(a, true, 5000);
    defer a.free(after);

    const grouped = try ct.compareSources(before, after, .{ .group = .same_change });
    defer grouped.destroy();

    try t.expectEqual(@as(usize, 40), grouped.entryCount());
    try t.expectEqual(@as(usize, 4), grouped.groups.len);
    for (grouped.groups) |g| {
        try t.expectEqual(@as(u64, 10), g.count);
        try t.expectEqual(@as(usize, 10), g.products.len);
    }

    var saw_name = false;
    var saw_rel = false;
    var saw_wall = false;
    var saw_rep = false;
    for (grouped.groups) |g| {
        if (g.section == .entity and g.kind == .attribute_changed and g.attribute != null and std.mem.eql(u8, g.attribute.?.name, "Name")) {
            saw_name = true;
            try t.expectEqualStrings("IFCFURNITURE", g.entity_type);
            try t.expectEqualStrings("Counter", g.before.?.scalar);
            try t.expectEqualStrings("Counter of oak", g.after.?.scalar);
        } else if (g.section == .entity and g.kind == .attribute_changed and g.attribute != null and std.mem.eql(u8, g.attribute.?.name, "RelatedElements")) {
            saw_rel = true;
            try t.expectEqualStrings("IFCRELCONTAINEDINSPATIALSTRUCTURE", g.entity_type);
            try t.expectEqualStrings("1 IFCWALL", g.before.?.scalar);
            try t.expect(g.after == null);
            try t.expectEqual(@as(usize, 1), g.delta.?.removed.len);
            try t.expectEqualStrings("IFCWALL", g.delta.?.removed[0].item);
            try t.expectEqual(@as(u32, 1), g.delta.?.removed[0].count);
            try t.expectEqual(@as(usize, 0), g.delta.?.added.len);
        } else if (g.section == .entity and g.kind == .removed) {
            saw_wall = true;
            try t.expectEqualStrings("IFCWALL", g.entity_type);
        } else if (g.section == .representation and g.kind == .representation_changed) {
            saw_rep = true;
            try t.expectEqualStrings("IFCFURNITURE", g.entity_type);
            try t.expect(std.mem.startsWith(u8, g.before.?.scalar, "sha256:"));
            try t.expect(std.mem.startsWith(u8, g.after.?.scalar, "sha256:"));
            try t.expect(!std.mem.eql(u8, g.before.?.scalar, g.after.?.scalar));
        }
    }
    try t.expect(saw_name and saw_rel and saw_wall and saw_rep);

    var page1: std.Io.Writer.Allocating = .init(a);
    defer page1.deinit();
    const cur1 = try grouped.pageWithCursor(&page1.writer, .groups, .{}, 2, null);
    try t.expect(cur1 != null);
    try t.expect(std.mem.indexOf(u8, page1.written(), "\"page\":\"groups\"") != null);
    try t.expect(std.mem.indexOf(u8, page1.written(), "\"total\":4") != null);

    var filtered: std.Io.Writer.Allocating = .init(a);
    defer filtered.deinit();
    const cur_f = try grouped.pageWithCursor(&filtered.writer, .groups, .{ .section = .representation }, 10, null);
    try t.expect(cur_f == null);
    try t.expect(std.mem.indexOf(u8, filtered.written(), "\"total\":1") != null);
}

test "compare groups: unshared identical shapes collapse, distinct shapes stay separate" {
    const t = std.testing;
    const ct = @import("../compare_test.zig");
    const a = t.allocator;

    const build = struct {
        fn make(allocator: std.mem.Allocator, h0: f64, h1: f64, h2: f64) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll(
                "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
                    "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" ++
                    "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
                    "#1=IFCPROJECT('0Cmp000000000000000001',$,'P',$,$,$,$,(#2),#3);\n" ++
                    "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n" ++
                    "#3=IFCUNITASSIGNMENT((#5));\n" ++
                    "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n" ++
                    "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
                    "#6=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
                    "#7=IFCDIRECTION((0.,0.,1.));\n",
            );
            var g: [22]u8 = undefined;
            const heights = [_]f64{ h0, h1, h2 };
            for (heights, 0..) |h, i| {
                const b: u64 = 100 + 20 * @as(u64, i);
                try w.print("#{d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,0.6);\n", .{b + 1});
                try w.print("#{d}=IFCEXTRUDEDAREASOLID(#{d},$,#7,{d});\n", .{ b + 2, b + 1, h });
                try w.print("#{d}=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#{d}));\n", .{ b + 3, b + 2 });
                try w.print("#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ b + 4, b + 3 });
                try w.print("#{d}=IFCFURNITURE('{s}',$,'C',$,$,$,#{d},$,$);\n", .{ b, ct.Fixture.guid(&g, @intCast(10 + i)), b + 4 });
            }
            try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
            return out.toOwnedSlice();
        }
    }.make;

    const before = try build(a, 0.84, 0.84, 0.84);
    defer a.free(before);
    const after = try build(a, 0.90, 0.90, 1.20);
    defer a.free(after);

    const res = try ct.compareSources(before, after, .{ .group = .same_change });
    defer res.destroy();

    try t.expectEqual(@as(usize, 2), res.groups.len);
    try t.expectEqual(@as(u64, 2), res.groups[0].count);
    try t.expectEqual(@as(usize, 2), res.groups[0].products.len);
    try t.expectEqual(@as(u64, 1), res.groups[1].count);
    try t.expectEqual(@as(usize, 1), res.groups[1].products.len);
}

test "compare groups: preview truncation, bounded/list properties, provenance, duplicate GUIDs, and work exhaustion" {
    const t = std.testing;
    const ct = @import("../compare_test.zig");
    const a = t.allocator;

    const header =
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
        "FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');\n" ++
        "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#1=IFCPROJECT('0Cmp000000000000000001',$,'P',$,$,$,$,(#2),#3);\n" ++
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n" ++
        "#3=IFCUNITASSIGNMENT((#5));\n" ++
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n" ++
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n";
    const footer = "ENDSEC;\nEND-ISO-10303-21;\n";

    // 1. Truncated previews must not merge distinct class changes, properties, or placements.
    {
        const before = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++ footer;
        const after = header ++
            "#10=IFCDOOR('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$,$,$,$,$);\n" ++
            "#20=IFCSLAB('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .attributes = true }),
            .limits = .{ .preview_bytes = 3 },
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 2), res.groups.len);
        try t.expectEqual(@as(u64, 1), res.groups[0].count);
        try t.expectEqual(@as(u64, 1), res.groups[1].count);
    }

    // 2. IfcPropertyBoundedValue lower-bound changes stay distinct and display changed bounds.
    {
        const before = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(1.),$,$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(1.),$,$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const after = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(2.),$,$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYBOUNDEDVALUE('Data',$,IFCREAL(100.),IFCREAL(3.),$,$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .properties = true }),
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 2), res.groups.len);
        try t.expect(std.mem.indexOf(u8, res.groups[0].after.?.step, "LowerBoundValue=IFCREAL(2.)") != null or
            std.mem.indexOf(u8, res.groups[0].after.?.step, "LowerBoundValue=IFCREAL(3.)") != null);
        try t.expect(!std.mem.eql(u8, res.groups[0].after.?.step, res.groups[1].after.?.step));
    }

    // 3. IfcPropertyListValue uses multiset delta so [A, X]->[A] and [B, X]->[B] collapse into 1 group of 2.
    {
        const before = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('A'),IFCLABEL('X')),$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('B'),IFCLABEL('X')),$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const after = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'Wall',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('A')),$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'Wall',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLABEL('B')),$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .properties = true }),
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.groups.len);
        try t.expectEqual(@as(u64, 2), res.groups[0].count);
        try t.expectEqual(@as(usize, 2), res.groups[0].products.len);
        try t.expectEqual(@as(usize, 1), res.groups[0].delta.?.removed.len);
        try t.expectEqualStrings("IFCLABEL('X')", res.groups[0].delta.?.removed[0].item);
    }

    // 4a. Provenance groups report actual affected product IDs separated by class.
    {
        const before = header ++
            "#40=IFCPERSON($,'Boss',$,$,$,$,$,$);\n" ++
            "#41=IFCORGANIZATION($,'Org',$,$,$);\n" ++
            "#42=IFCPERSONANDORGANIZATION(#40,#41,$);\n" ++
            "#43=IFCAPPLICATION(#41,'1','MyApp','app');\n" ++
            "#44=IFCOWNERHISTORY(#42,#43,$,.MODIFIED.,123,#42,#43,100);\n" ++
            "#10=IFCWALL('0Cmp000000000000000010',#44,'Wall',$,$,$,$,$,$);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',#44,'Wall',$,$,$,$,$,$);\n" ++
            "#30=IFCSLAB('0Cmp000000000000000030',#44,'Wall',$,$,$,$,$,$);\n" ++ footer;
        const after = header ++
            "#40=IFCPERSON($,'Boss',$,$,$,$,$,$);\n" ++
            "#41=IFCORGANIZATION($,'Org',$,$,$);\n" ++
            "#42=IFCPERSONANDORGANIZATION(#40,#41,$);\n" ++
            "#43=IFCAPPLICATION(#41,'1','MyApp','app');\n" ++
            "#44=IFCOWNERHISTORY(#42,#43,$,.MODIFIED.,456,#42,#43,100);\n" ++
            "#10=IFCWALL('0Cmp000000000000000010',#44,'Wall',$,$,$,$,$,$);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',#44,'Wall',$,$,$,$,$,$);\n" ++
            "#30=IFCSLAB('0Cmp000000000000000030',#44,'Wall',$,$,$,$,$,$);\n" ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .provenance = true }),
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 2), res.groups.len);
        try t.expectEqualStrings("IFCWALL", res.groups[0].entity_type);
        try t.expectEqual(@as(u64, 2), res.groups[0].count);
        try t.expectEqualSlices(u64, &.{ 10, 20 }, res.groups[0].products);
        try t.expectEqualStrings("IFCSLAB", res.groups[1].entity_type);
        try t.expectEqual(@as(u64, 1), res.groups[1].count);
        try t.expectEqualSlices(u64, &.{30}, res.groups[1].products);
    }

    // 4b. Duplicate-GUID incidents stay separate by class and incident with count == products.len.
    {
        const before = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#20=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#30=IFCSLAB('0Cmp000000000000000030',$,'S',$,$,$,$,$,$);\n" ++
            "#40=IFCSLAB('0Cmp000000000000000030',$,'S',$,$,$,$,$,$);\n" ++ footer;
        const after = header ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .attributes = true }),
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 2), res.groups.len);
        for (res.groups) |g| {
            try t.expectEqual(types.Kind.duplicate_guid, g.kind);
            try t.expectEqual(@as(u64, 2), g.count);
            try t.expectEqual(@as(usize, 2), g.products.len);
            try t.expect(g.entity_type.len != 0);
        }
        try t.expect(!std.mem.eql(u8, res.groups[0].entity_type, res.groups[1].entity_type));
    }

    // 5. Work exhaustion while computing a list delta never emits a malformed raw-ID group.
    {
        const before = header ++
            "#100=IFCPROPERTYSINGLEVALUE('A100',$,IFCLABEL('Foo'),$);\n" ++
            "#101=IFCPROPERTYSINGLEVALUE('A101',$,IFCLABEL('Foo'),$);\n" ++
            "#10=IFCPROPERTYSET('0Cmp000000000000000010',$,'P',$,(#100,#101));\n" ++ footer;
        const after = header ++
            "#100=IFCPROPERTYSINGLEVALUE('A100',$,IFCLABEL('Foo'),$);\n" ++
            "#101=IFCPROPERTYSINGLEVALUE('A101',$,IFCLABEL('Foo'),$);\n" ++
            "#10=IFCPROPERTYSET('0Cmp000000000000000010',$,'P',$,(#100));\n" ++ footer;
        const res = try ct.compareSources(before, after, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .attributes = true }),
            .limits = .{ .work = 16 },
        });
        defer res.destroy();
        try t.expectEqual(result_mod.Status.partial, res.status);
        for (res.groups) |g| {
            // No raw-ID attribute_changed group without a delta.
            if (g.kind == .attribute_changed and g.attribute != null and std.mem.eql(u8, g.attribute.?.name, "HasProperties")) {
                try t.expect(g.delta != null);
            }
        }
        _ = a;
    }

    // 6. Round-2 regressions: list property stable Unit/EnumerationReference/subtype &
    //    preview_bytes-independent numeric list multiplicity/ordering.
    {
        const units =
            "#100=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
            "#101=IFCSIUNIT(*,.LENGTHUNIT.,.CENTI.,.METRE.);\n";
        const before_units = header ++ units ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(9.)),#100);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(9.)),#101);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const after_units = header ++ units ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCLENGTHMEASURE(1.)),#100);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCLENGTHMEASURE(1.)),#101);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const res = try ct.compareSources(before_units, after_units, .{
            .group = .same_change,
            .categories = types.Categories.init(.{ .properties = true }),
        });
        defer res.destroy();
        try t.expectEqual(@as(usize, 2), res.groups.len);
    }

    {
        const before_num = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCREAL(7.),IFCREAL(1.),IFCREAL(1.0)),$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCREAL(7.),IFCREAL(1.),IFCREAL(1.)),$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        const after_num = header ++
            "#10=IFCWALL('0Cmp000000000000000010',$,'W',$,$,$,$,$,$);\n" ++
            "#11=IFCPROPERTYLISTVALUE('Data',$,(IFCREAL(7.)),$);\n" ++
            "#12=IFCPROPERTYSET('0Cmp000000000000000012',$,'Pset_Test',$,(#11));\n" ++
            "#13=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000013',$,$,$,(#10),#12);\n" ++
            "#20=IFCWALL('0Cmp000000000000000020',$,'W',$,$,$,$,$,$);\n" ++
            "#21=IFCPROPERTYLISTVALUE('Data',$,(IFCREAL(7.)),$);\n" ++
            "#22=IFCPROPERTYSET('0Cmp000000000000000022',$,'Pset_Test',$,(#21));\n" ++
            "#23=IFCRELDEFINESBYPROPERTIES('0Cmp000000000000000023',$,$,$,(#20),#22);\n" ++ footer;
        for ([_]u32{ 1, 4096 }) |cap| {
            const res = try ct.compareSources(before_num, after_num, .{
                .group = .same_change,
                .categories = types.Categories.init(.{ .properties = true }),
                .limits = .{ .preview_bytes = cap },
            });
            defer res.destroy();
            try t.expectEqual(@as(usize, 1), res.groups.len);
            try t.expectEqual(@as(u64, 2), res.groups[0].count);
            try t.expectEqual(@as(u32, 2), res.groups[0].delta.?.removed[0].count);
        }
    }
}
