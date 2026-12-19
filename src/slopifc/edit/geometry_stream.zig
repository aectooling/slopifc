//! Pieces of the M6 edited full-geometry stream that do not hold state
//! (docs/plans/ifc-write-edit-m6/geometry-stream.md): the three modes, the
//! soundness facts that let a window closure treat faces as leaves, the
//! product order, and the live copy of the renderer's repeated-product cache
//! pre-enable. `live_geometry.Windows` owns the stream itself.
const std = @import("std");
const edit = @import("overlay.zig");
const pin = @import("pin.zig");
const roles = @import("role_index.zig");
const refresh = @import("refresh.zig");
const MapMeshCache = @import("../geom/mesh_cache.zig").MapMeshCache;

/// How a stream resolves topology, chosen at begin (design 2.2).
pub const Mode = enum(u8) {
    /// No replaced, appended or bulk source-backed row: the base store and a
    /// shared ID table serve every window. Native hook streams always run
    /// here; the hook resolves patched topology on demand.
    base,
    /// Such rows exist and the full `Window` fits: it and the shared table
    /// serve every window.
    window,
    /// Otherwise: each window walks its topology into its own slot window,
    /// as selected scope does.
    walk,
};

/// Plain face bounds projected into every window must fit this allowance.
pub const default_face_bound_allowance: usize = 2 * 1024 * 1024;
/// Face bounds are collected by a type scan only up to this count.
const max_face_bound_rows: u32 = 65_536;

/// The three facts checked at begin. When all hold, a base or window stream
/// never expands IFCFACE or IFCFACEOUTERBOUND: nothing semantic is reachable
/// only through them except the plain face bounds, which every window
/// projects, and no render inverse role reaches into them.
pub const Facts = struct {
    /// IFCEDGELOOP and IFCVERTEXLOOP rows, subtypes included.
    loops: u64 = 0,
    /// Plain IFCFACEBOUND rows (outer bounds excluded).
    face_bounds: u64 = 0,
    /// Record bytes of the plain face bounds' closure.
    face_bound_bytes: u64 = 0,
    /// A consumed render inverse role targets a face or an outer bound.
    face_inverse: bool = false,
    faces_are_leaves: bool = false,
};

/// Exact schema types of one family set.
pub const Types = struct {
    point: ?u16,
    poly_loop: ?u16,
    point_list: ?u16,
    face: ?u16,
    outer_bound: ?u16,
    face_bound: ?u16,
    edge_loop: ?u16,
    vertex_loop: ?u16,
    product: ?u16,

    pub fn of(schema: anytype) Types {
        return .{
            .point = schema.entityIndex("IFCCARTESIANPOINT"),
            .poly_loop = schema.entityIndex("IFCPOLYLOOP"),
            .point_list = schema.entityIndex("IFCCARTESIANPOINTLIST3D"),
            .face = schema.entityIndex("IFCFACE"),
            .outer_bound = schema.entityIndex("IFCFACEOUTERBOUND"),
            .face_bound = schema.entityIndex("IFCFACEBOUND"),
            .edge_loop = schema.entityIndex("IFCEDGELOOP"),
            .vertex_loop = schema.entityIndex("IFCVERTEXLOOP"),
            .product = schema.entityIndex("IFCPRODUCT"),
        };
    }
};

fn mark(table: []bool, t: ?u16) void {
    if (t) |value| if (value < table.len) {
        table[value] = true;
    };
}

/// The leaf types of a base or window stream: the source-backed points,
/// poly loops and point lists always, faces and outer bounds when the facts
/// hold. Triangulated face sets are source-backed but stay visited: styled
/// items target them.
pub fn leafTypes(table: []bool, types: Types, faces: bool) void {
    @memset(table, false);
    mark(table, types.point);
    mark(table, types.poly_loop);
    mark(table, types.point_list);
    if (faces) {
        mark(table, types.face);
        mark(table, types.outer_bound);
    }
}

/// Check the facts. `leaves` must already skip faces and outer bounds;
/// `face_bounds` holds the plain face bounds' slots in saved order
/// (`scanRows`) and is cleared unless faces are leaves. `closure` is left
/// cleared.
pub fn checkFacts(a: std.mem.Allocator, view: roles.View, leaves: *const roles.TopologyLeaves, types: Types, closure: *roles.Incremental, allowance: usize, face_bounds: *std.ArrayList(u32)) !Facts {
    const borrow = view.borrow;
    const reader = &borrow.snapshot.reader;
    var facts: Facts = .{};
    for ([_]?u16{ types.edge_loop, types.vertex_loop }) |maybe| {
        if (maybe) |t| facts.loops += reader.typeSelectionCount(t, true);
    }
    facts.face_bounds = face_bounds.items.len;
    facts.face_inverse = try faceInverse(view, leaves, types);
    if (facts.loops != 0 or facts.face_inverse or facts.face_bounds > max_face_bound_rows) {
        face_bounds.clearRetainingCapacity();
        return facts;
    }
    if (facts.face_bounds != 0) {
        closure.clear();
        for (face_bounds.items) |slot| try closure.add(a, slot);
        try closure.drain(a, view, .{ .roles = roles.renderMask(), .leaves = leaves });
        facts.face_bound_bytes = closure.bytes;
        closure.clear();
    }
    facts.faces_are_leaves = facts.face_bound_bytes <= allowance;
    if (!facts.faces_are_leaves) face_bounds.clearRetainingCapacity();
    return facts;
}

/// Whether a consumed render inverse role edge (base or delta, a touched
/// holder's base edge included) targets a live face or outer bound.
fn faceInverse(view: roles.View, leaves: *const roles.TopologyLeaves, types: Types) !bool {
    const mask = roles.renderMask();
    for ([_][]const roles.Edge{ view.base.edges, view.delta.edges }) |edges| {
        var previous: ?u64 = null;
        for (edges) |edge| {
            if (mask & (@as(roles.RoleMask, 1) << @intCast(edge.role)) == 0) continue;
            if (previous == edge.target) continue;
            previous = edge.target;
            const t = leaves.typeOf(view.borrow, edge.target) orelse continue;
            if (t == types.face or t == types.outer_bound) return true;
        }
    }
    return false;
}

/// One saved-order pass over the revision's rows: the product rows the
/// scope `flags` can render (the windows' roots and the pre-enable scan's
/// rows) and the plain face bounds. Unedited base rows read the store's
/// type column; touched and appended rows read the pin.
pub fn scanRows(a: std.mem.Allocator, borrow: *const pin.Borrow, kinds: *const refresh.Kinds, types: Types, flags: u32, products: *std.ArrayList(u32), face_bounds: *std.ArrayList(u32)) !void {
    const Want = enum(u8) { none, product, inspect_representation, face_bound };
    const count = borrow.schema().entityCount();
    const want = try a.alloc(Want, count);
    defer a.free(want);
    for (want, 0..) |*entry, raw| {
        const t: u16 = @intCast(raw);
        const kind = kinds.of(t) orelse refresh.Kinds.Kind{};
        entry.* = if (kind.product) blk: {
            const selected = kinds.rendered(t, flags) orelse break :blk .inspect_representation;
            break :blk if (selected) .product else .none;
        } else if (types.face_bound == t) .face_bound else .none;
    }
    const store = borrow.snapshot.reader.file;
    var rows = borrow.rows();
    const base_rows = rows.base_rows;
    for (0..base_rows) |raw| {
        const slot: u32 = @intCast(raw);
        if (slot & 0xfffff == 0) try borrow.check();
        const t = if (scopedUnedited(borrow, slot)) store.type_ids[slot] else (borrow.rowAt(slot) orelse continue).type_id;
        if (t >= want.len) continue;
        switch (want[t]) {
            .none => {},
            .product => try products.append(a, slot),
            .inspect_representation => if (kinds.matches(borrow, borrow.rowAt(slot) orelse continue, flags)) try products.append(a, slot),
            .face_bound => try face_bounds.append(a, slot),
        }
    }
    rows.slot = base_rows;
    while (try rows.next()) |row| {
        if (row.type_id >= want.len) continue;
        switch (want[row.type_id]) {
            .none => {},
            .product => try products.append(a, row.slot),
            .inspect_representation => if (kinds.matches(borrow, row, flags)) try products.append(a, row.slot),
            .face_bound => try face_bounds.append(a, row.slot),
        }
    }
}

fn scopedUnedited(borrow: *const pin.Borrow, slot: u32) bool {
    return @import("scoped_geometry.zig").Topology.unedited(borrow, slot);
}

/// A product's Representation reference (attribute 6), as the renderer's
/// scan reads it (`EntityInstance.refIdAt(6)` on the eagerly parsed record).
fn representationOf(borrow: *const pin.Borrow, slot: u32) ?u64 {
    const row = borrow.rowAt(slot) orelse return null;
    return representationIn(borrow.record(row));
}

pub fn representationIn(record: []const u8) ?u64 {
    return soleReference(edit.EditOverlay.attr(record, 6) orelse return null);
}

/// The attribute's value when it is exactly one entity reference, as the
/// eager parser (`IfcFile` with `step_tokenizer.Tokenizer`, not the
/// extended-whitespace variant) reads it: trivia may surround one
/// `#digits` token, and anything else is not a reference.
///
/// A mirror, not a call: the read path's tokenizer must gain no caller from
/// the edit side (fuel read guard). Keep `skipTrivia` in step with
/// `TokenizerWithWhitespace(false).skipTrivia`; the differential test below
/// compares the two over every ASCII control byte and the comment forms.
pub fn soleReference(raw: []const u8) ?u64 {
    var i = skipTrivia(raw, 0) orelse return null;
    if (i == raw.len or raw[i] != '#') return null;
    i += 1;
    const start = i;
    var id: u64 = 0;
    while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {
        id = std.math.mul(u64, id, 10) catch return null;
        id = std.math.add(u64, id, raw[i] - '0') catch return null;
    }
    if (i == start) return null;
    return if ((skipTrivia(raw, i) orelse return null) == raw.len) id else null;
}

/// The tokenizer's trivia: space, tab, LF and CR only (VT and FF are
/// rejected), and `/* */` comments. Null for an unterminated comment, which
/// the tokenizer rejects.
fn skipTrivia(text: []const u8, start: usize) ?usize {
    var i = start;
    while (i < text.len) {
        switch (text[i]) {
            ' ', '\t', '\n', '\r' => i += 1,
            '/' => {
                if (i + 1 >= text.len or text[i + 1] != '*') return i;
                i += 2;
                while (true) {
                    if (i + 1 >= text.len) return null;
                    if (text[i] == '*' and text[i + 1] == '/') break;
                    i += 1;
                }
                i += 2;
            },
            else => return i,
        }
    }
    return i;
}

/// The renderer's repeated-product pre-enable
/// (`prepared_geometry.enableCacheForRepeatedProducts`) run once over every
/// renderable product row of the revision, before the first window. A
/// separate copy keeps the immutable path's instruction stream. Keep the two
/// in step: same early return, bloom filter and eight confirmations.
pub fn enableCacheForRepeatedProducts(cache: *MapMeshCache, borrow: *const pin.Borrow, products: []const u32, cancellation: ?*const std.atomic.Value(u32)) !bool {
    if (!cache.disabled.load(.acquire) or cache.mapped_items == 0 or cache.budget_bytes == 0 or cache.hits != 0 or cache.misses != 0) return false;
    var seen: [128]u64 = @splat(0);
    var confirmations: usize = 0;
    for (products, 0..) |slot, index| {
        if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
        const representation = representationOf(borrow, slot) orelse continue;
        const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&representation));
        const first: usize = @intCast(hash & 8191);
        const second: usize = @intCast((hash >> 13) & 8191);
        const first_mask = @as(u64, 1) << @intCast(first & 63);
        const second_mask = @as(u64, 1) << @intCast(second & 63);
        const possible_repeat = seen[first >> 6] & first_mask != 0 and seen[second >> 6] & second_mask != 0;
        seen[first >> 6] |= first_mask;
        seen[second >> 6] |= second_mask;
        if (!possible_repeat) continue;
        if (confirmations == 8) {
            cache.disabled.store(false, .release);
            return true;
        }
        confirmations += 1;
        for (products[0..index]) |prior| {
            if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
            if (representationOf(borrow, prior) == representation) {
                cache.disabled.store(false, .release);
                return true;
            }
        }
    }
    return false;
}
