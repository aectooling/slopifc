//! Render role index and scoped geometry closure (M4-B).
//!
//! The index answers keyed inverse lookups for the roles in
//! `render_dependencies.roles` on a pinned revision. It has two parts:
//!
//! - `Base`: built once per owner over the immutable base store. Edges are
//!   sorted by (target, holder slot, member). It also lists the base rows of
//!   the whole-type global families.
//! - `Delta`: built per pin from the rows that revision touched or appended.
//!   A base edge whose holder slot was touched is dropped at lookup; the
//!   holder's effective record contributes through the delta instead. Old and
//!   new endpoints of a replacement, deletion, append, undo or redo are
//!   therefore both reflected: the old one disappears with the base edge, the
//!   new one appears in the delta.
//!
//! Lookups return holders in saved row order, as the exact scan does. The
//! same role table drives the scan fallback (`Borrow.incoming`) and the index.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const pin = cold_host.pin;
const deps = cold_host.render_dependencies;
const ref_scan = cold_host.ref_scan;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
const RecordStore = cold_host.parser_record_store.RecordStore;
const Schema = cold_host.schema_metadata.Schema;

pub const RoleMask = u64;

/// Hash maps of the live geometry path use their own context type, so they
/// never share a generic instantiation (and its inlining) with the unedited
/// WASM read path (fuel read guard).
pub fn LiveMap(comptime K: type, comptime V: type) type {
    return std.HashMapUnmanaged(K, V, struct {
        // A private integer mix (splitmix64 finalizer): no shared hasher.
        pub fn hash(_: @This(), key: K) u64 {
            var x: u64 = @intCast(key);
            x ^= x >> 30;
            x *%= 0xbf58476d1ce4e5b9;
            x ^= x >> 27;
            x *%= 0x94d049bb133111eb;
            return x ^ (x >> 31);
        }
        pub fn eql(_: @This(), a: K, b: K) bool {
            return a == b;
        }
    }, std.hash_map.default_max_load_percentage);
}
comptime {
    std.debug.assert(deps.roles.len <= @bitSizeOf(RoleMask));
}

pub fn maskOf(keys: []const []const u8) RoleMask {
    var mask: RoleMask = 0;
    for (keys) |key| mask |= @as(RoleMask, 1) << @intCast(deps.roleIndex(key).?);
    return mask;
}

/// Inverse roles the render closure follows.
pub fn renderMask() RoleMask {
    var mask: RoleMask = 0;
    for (deps.roles, 0..) |role, i| {
        if (role.direction == .inverse and role.consumption == .consumed and role.profiles.render) mask |= @as(RoleMask, 1) << @intCast(i);
    }
    return mask;
}

/// Every inverse role, consumed or conservative.
pub fn inverseMask() RoleMask {
    var mask: RoleMask = 0;
    for (deps.roles, 0..) |role, i| {
        if (role.direction == .inverse) mask |= @as(RoleMask, 1) << @intCast(i);
    }
    return mask;
}

pub const Edge = struct {
    target: u64,
    holder: u32,
    member: u32,
    /// Saved-order rank of the holder (its slot for base rows).
    rank: u64,
    role: u8,
    attribute: u16,

    fn lessThan(_: void, a: Edge, b: Edge) bool {
        if (a.target != b.target) return a.target < b.target;
        if (a.rank != b.rank) return a.rank < b.rank;
        if (a.attribute != b.attribute) return a.attribute < b.attribute;
        return a.member < b.member;
    }
};

pub const Holder = struct { slot: u32, role: u8, attribute: u16, member: u32 };

/// Schema binding shared by both parts: which roles each type holds, which
/// attributes a closure never expands, and the global and leaf families.
pub const Binding = struct {
    schema: Schema,
    bound: [deps.roles.len]deps.Bound = undefined,
    bound_len: usize = 0,
    /// Per schema type: bit `i` set when the type isA `bound[i].family`.
    holds: []RoleMask = &.{},
    /// Per schema type: membership attributes (bit per attribute index < 64).
    skip: []u64 = &.{},
    flags: []TypeFlags = &.{},

    pub const TypeFlags = packed struct(u8) { global: bool = false, leaf: bool = false, coordinates_only: bool = false, inverse_only: bool = false, _: u4 = 0 };

    pub fn init(a: std.mem.Allocator, schema: Schema) !Binding {
        var self: Binding = .{ .schema = schema };
        self.bound_len = deps.bind(schema, &self.bound);
        const count = schema.entityCount();
        self.holds = try a.alloc(RoleMask, count);
        errdefer a.free(self.holds);
        self.skip = try a.alloc(u64, count);
        errdefer a.free(self.skip);
        self.flags = try a.alloc(TypeFlags, count);
        @memset(self.holds, 0);
        @memset(self.skip, 0);
        @memset(self.flags, .{});
        const faceset = schema.entityIndex("IFCTRIANGULATEDFACESET");
        for (0..count) |raw| {
            const t: u16 = @intCast(raw);
            for (self.bound[0..self.bound_len], 0..) |entry, i| {
                if (!schema.isA(t, entry.family)) continue;
                const role = deps.roles[entry.role];
                if (role.direction != .inverse) continue;
                self.holds[t] |= @as(RoleMask, 1) << @intCast(i);
                if (role.pruning == .membership and entry.attribute < 64) self.skip[t] |= @as(u64, 1) << @intCast(entry.attribute);
            }
            // A product type contributes its inverse material associations only.
            // Geometry comes from the occurrence's own representation path.
            self.flags[t].inverse_only = deps.typeFlags(schema, t).type_object;
            self.flags[t].global = deps.isA(schema, t, &deps.global_families);
            self.flags[t].leaf = deps.isA(schema, t, &deps.leaf_families);
            // Its only reference is Coordinates; the index lists are numeric.
            if (faceset) |f| self.flags[t].coordinates_only = schema.isA(t, f);
        }
        return self;
    }

    pub fn deinit(self: *Binding, a: std.mem.Allocator) void {
        a.free(self.holds);
        a.free(self.skip);
        a.free(self.flags);
        self.* = undefined;
    }

    fn typeFlags(self: *const Binding, t: u16) TypeFlags {
        return if (t < self.flags.len) self.flags[t] else .{};
    }
    fn skipAt(self: *const Binding, t: u16) u64 {
        return if (t < self.skip.len) self.skip[t] else 0;
    }
    fn holdsAt(self: *const Binding, t: u16) RoleMask {
        return if (t < self.holds.len) self.holds[t] else 0;
    }

    /// Bound-entry bit to role-table bit.
    fn roleBits(self: *const Binding, bound_bits: RoleMask) RoleMask {
        var out: RoleMask = 0;
        var bits = bound_bits;
        while (bits != 0) {
            const i = @ctz(bits);
            bits &= bits - 1;
            out |= @as(RoleMask, 1) << @intCast(self.bound[i].role);
        }
        return out;
    }

    /// Append the role edges of one effective record.
    fn appendEdges(self: *const Binding, a: std.mem.Allocator, edges: *std.ArrayList(Edge), type_id: u16, record: []const u8, slot: u32, rank: u64) !void {
        var bits = self.holdsAt(type_id);
        if (bits == 0) return;
        // Visit attributes once, in order, for every bound role of this type.
        var attributes = AttrIterator.init(record);
        var index: u16 = 0;
        while (attributes.next()) |raw| : (index += 1) {
            var matched: RoleMask = 0;
            var remaining = bits;
            while (remaining != 0) {
                const i = @ctz(remaining);
                remaining &= remaining - 1;
                if (self.bound[i].attribute == index) matched |= @as(RoleMask, 1) << @intCast(i);
            }
            if (matched == 0) continue;
            bits &= ~matched;
            var roles_left = matched;
            while (roles_left != 0) {
                const i = @ctz(roles_left);
                roles_left &= roles_left - 1;
                var scanner = ref_scan.Scanner.initFragment(raw);
                var member: u32 = 0;
                while (scanner.next()) |target| : (member += 1) {
                    try edges.append(a, .{ .target = target, .holder = slot, .member = member, .rank = rank, .role = self.bound[i].role, .attribute = index });
                }
            }
            if (bits == 0) break;
        }
    }
};

/// Immutable base part. Owner-lifetime; never touched by edits.
pub const Base = struct {
    binding: Binding,
    edges: []Edge = &.{},
    /// Target ID to the first edge with that target.
    starts: LiveMap(u64, u32) = .empty,
    /// Base rows of the global families, in saved order.
    globals: []u32 = &.{},
    build_ns: u64 = 0,

    pub fn build(a: std.mem.Allocator, store: *const RecordStore, schema: Schema) !Base {
        var self: Base = .{ .binding = try Binding.init(a, schema) };
        errdefer self.deinit(a);
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(a);
        var globals: std.ArrayList(u32) = .empty;
        defer globals.deinit(a);
        for (store.type_ids, 0..) |t, raw| {
            const row: u32 = @intCast(raw);
            if (self.binding.typeFlags(t).global) try globals.append(a, row);
            if (self.binding.holdsAt(t) == 0) continue;
            try self.binding.appendEdges(a, &edges, t, store.recordAt(row).?, row, row);
        }
        wasm_sort.sortUnstable(Edge, edges.items, {}, Edge.lessThan);
        self.edges = try edges.toOwnedSlice(a);
        self.globals = try globals.toOwnedSlice(a);
        try indexStarts(a, &self.starts, self.edges);
        return self;
    }

    pub fn deinit(self: *Base, a: std.mem.Allocator) void {
        a.free(self.edges);
        a.free(self.globals);
        self.starts.deinit(a);
        self.binding.deinit(a);
        self.* = undefined;
    }

    pub fn bytes(self: *const Base) u64 {
        return self.edges.len * @sizeOf(Edge) + self.globals.len * @sizeOf(u32) +
            self.starts.capacity() * (@sizeOf(u64) + @sizeOf(u32) + 1) +
            self.binding.holds.len * (@sizeOf(RoleMask) + @sizeOf(u64) + 1);
    }
};

fn indexStarts(a: std.mem.Allocator, starts: *LiveMap(u64, u32), edges: []const Edge) !void {
    var distinct: u32 = 0;
    for (edges, 0..) |edge, i| {
        if (i == 0 or edges[i - 1].target != edge.target) distinct += 1;
    }
    try starts.ensureTotalCapacity(a, distinct);
    for (edges, 0..) |edge, i| {
        if (i == 0 or edges[i - 1].target != edge.target) starts.putAssumeCapacity(edge.target, @intCast(i));
    }
}

/// Per-pin part: the role edges and global rows of touched and appended rows.
pub const Delta = struct {
    edges: []Edge = &.{},
    starts: LiveMap(u64, u32) = .empty,
    /// Touched or appended global rows, as (rank, slot) in saved order.
    globals: []Edge = &.{},
    rows: u64 = 0,
    build_ns: u64 = 0,

    pub fn build(a: std.mem.Allocator, borrow: *const pin.Borrow, base: *const Base) !Delta {
        var self: Delta = .{};
        errdefer self.deinit(a);
        const o = borrow.snapshot.reader.overlay orelse return self;
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(a);
        var globals: std.ArrayList(Edge) = .empty;
        defer globals.deinit(a);
        if (o.touched.bit_length != 0) {
            var touched = o.touched.iterator(.{});
            while (touched.next()) |raw| {
                const slot: u32 = @intCast(raw);
                const row = borrow.rowAt(slot) orelse continue;
                try self.add(a, borrow, base, &edges, &globals, row, slot);
            }
        }
        var appended = borrow.rows();
        appended.slot = appended.base_rows;
        var rank: u64 = appended.base_rows;
        while (try appended.next()) |row| : (rank += 1) try self.add(a, borrow, base, &edges, &globals, row, rank);
        wasm_sort.sortUnstable(Edge, edges.items, {}, Edge.lessThan);
        self.edges = try edges.toOwnedSlice(a);
        self.globals = try globals.toOwnedSlice(a);
        try indexStarts(a, &self.starts, self.edges);
        return self;
    }

    fn add(self: *Delta, a: std.mem.Allocator, borrow: *const pin.Borrow, base: *const Base, edges: *std.ArrayList(Edge), globals: *std.ArrayList(Edge), row: pin.Row, rank: u64) !void {
        self.rows += 1;
        const flags = base.binding.typeFlags(row.type_id);
        if (flags.global) try globals.append(a, .{ .target = 0, .holder = row.slot, .member = 0, .rank = rank, .role = 0, .attribute = 0 });
        if (base.binding.holdsAt(row.type_id) == 0) return;
        try base.binding.appendEdges(a, edges, row.type_id, borrow.record(row), row.slot, rank);
    }

    pub fn deinit(self: *Delta, a: std.mem.Allocator) void {
        a.free(self.edges);
        a.free(self.globals);
        self.starts.deinit(a);
        self.* = undefined;
    }

    pub fn bytes(self: *const Delta) u64 {
        return (self.edges.len + self.globals.len) * @sizeOf(Edge) + self.starts.capacity() * (@sizeOf(u64) + @sizeOf(u32) + 1);
    }
};

/// A base part plus the delta of one pinned revision.
pub const View = struct {
    base: *const Base,
    delta: *const Delta,
    borrow: *const pin.Borrow,

    fn touchedBase(self: View, slot: u32) bool {
        const o = self.borrow.snapshot.reader.overlay orelse return false;
        return slot < o.base_rows and o.touched.bit_length != 0 and o.touched.isSet(slot);
    }

    /// Live holders of `target` through any role in `mask`, in saved order.
    pub fn holders(self: View, target: u64, mask: RoleMask) Holders {
        return .{
            .view = self,
            .target = target,
            .mask = mask,
            .base_next = self.base.starts.get(target),
            .delta_next = self.delta.starts.get(target),
        };
    }

    /// Global-family rows in saved order: untouched base rows, then the delta.
    pub fn globalRows(self: View, out: *std.ArrayList(u32), a: std.mem.Allocator) !void {
        var d: usize = 0;
        for (self.base.globals) |slot| {
            while (d < self.delta.globals.len and self.delta.globals[d].rank < slot) : (d += 1) try out.append(a, self.delta.globals[d].holder);
            if (!self.touchedBase(slot)) try out.append(a, slot);
        }
        while (d < self.delta.globals.len) : (d += 1) try out.append(a, self.delta.globals[d].holder);
    }
};

pub const Holders = struct {
    view: View,
    target: u64,
    mask: RoleMask,
    base_next: ?u32,
    delta_next: ?u32,

    fn peek(edges: []const Edge, cursor: *?u32, target: u64, mask: RoleMask) ?Edge {
        while (cursor.*) |i| {
            if (i >= edges.len or edges[i].target != target) {
                cursor.* = null;
                return null;
            }
            const edge = edges[i];
            if (mask & (@as(RoleMask, 1) << @intCast(edge.role)) != 0) return edge;
            cursor.* = i + 1;
        }
        return null;
    }

    pub fn next(self: *Holders) ?Holder {
        while (true) {
            const b = peek(self.view.base.edges, &self.base_next, self.target, self.mask);
            if (b) |edge| if (self.view.touchedBase(edge.holder)) {
                self.base_next = self.base_next.? + 1;
                continue;
            };
            const d = peek(self.view.delta.edges, &self.delta_next, self.target, self.mask);
            const take_base = if (b) |x| (if (d) |y| Edge.lessThan({}, x, y) else true) else false;
            const edge = if (take_base) b.? else d orelse return null;
            if (take_base) self.base_next = self.base_next.? + 1 else self.delta_next = self.delta_next.? + 1;
            return .{ .slot = edge.holder, .role = edge.role, .attribute = edge.attribute, .member = edge.member };
        }
    }
};

// ---------------------------------------------------------------------------
// Scoped closure

pub const Closure = struct {
    /// Every visited live slot.
    visited: std.DynamicBitSetUnmanaged = .{},
    visited_rows: u64 = 0,
    inverse_edges: u64 = 0,
    /// Forward references that resolve to no live row.
    unresolved: u64 = 0,
    roots: u64 = 0,

    pub fn deinit(self: *Closure, a: std.mem.Allocator) void {
        self.visited.deinit(a);
        self.* = undefined;
    }
};

pub const ClosureOptions = struct {
    /// Inverse roles followed at every visited non-leaf row.
    roles: RoleMask,
    cancellation: ?*const std.atomic.Value(u32) = null,
    /// Test-only negative control: never follow holders of these roles.
    omit: RoleMask = 0,
    /// Also visit the references of leaf rows (the points of a poly loop).
    /// A projection without a lazy topology resolver (the WASM window store)
    /// must name every row the renderer can read; the native hook resolves
    /// leaf targets on demand and skips this walk.
    expand_leaves: bool = false,
};

/// Leaf rule of a windowed closure over a shared ID table (M6 geometry
/// stream): references to the `skip` types are never visited, because the
/// table answers every cursor lookup the renderer makes of them. A target's
/// type is read through the dense table (two loads) and only otherwise
/// through the pin (a binary search).
pub const TopologyLeaves = struct {
    /// Per schema type: never visited.
    skip: []const bool,
    /// Dense ID-to-store-row table, empty for sparse IDs.
    rows: []const u32 = &.{},
    /// Type column of the store the table addresses.
    types: []const u16 = &.{},

    fn skipsStored(self: *const TopologyLeaves, id: u64) bool {
        if (id >= self.rows.len) return false;
        const row = self.rows[@intCast(id)];
        if (row == std.math.maxInt(u32)) return false;
        const t = self.types[row];
        return t < self.skip.len and self.skip[t];
    }

    pub fn skips(self: *const TopologyLeaves, type_id: u16) bool {
        return type_id < self.skip.len and self.skip[type_id];
    }

    /// The live type of `id`: through the table when it holds the ID.
    pub fn typeOf(self: *const TopologyLeaves, borrow: *const pin.Borrow, id: u64) ?u16 {
        if (id < self.rows.len) {
            const row = self.rows[@intCast(id)];
            if (row != std.math.maxInt(u32)) return self.types[row];
        }
        return (borrow.byId(id) orelse return null).type_id;
    }
};

pub const IncrementalOptions = struct {
    roles: RoleMask,
    cancellation: ?*const std.atomic.Value(u32) = null,
    expand_leaves: bool = false,
    leaves: ?*const TopologyLeaves = null,
};

/// A closure grown root by root over one visited set (M6 geometry stream
/// windows). `bytes` sums the records visited since the last `clear`, which
/// unsets exactly those visits, so one set serves every window.
pub const Incremental = struct {
    visited: std.DynamicBitSetUnmanaged = .{},
    stack: std.ArrayList(u32) = .empty,
    /// Slots visited since the last `clear`.
    slots: std.ArrayList(u32) = .empty,
    bytes: u64 = 0,
    visited_rows: u64 = 0,
    inverse_edges: u64 = 0,
    unresolved: u64 = 0,

    pub fn init(a: std.mem.Allocator, borrow: *const pin.Borrow) !Incremental {
        return .{ .visited = try std.DynamicBitSetUnmanaged.initEmpty(a, borrow.slotBound()) };
    }

    pub fn deinit(self: *Incremental, a: std.mem.Allocator) void {
        self.visited.deinit(a);
        self.stack.deinit(a);
        self.slots.deinit(a);
        self.* = undefined;
    }

    pub fn add(self: *Incremental, a: std.mem.Allocator, slot: u32) !void {
        if (self.visited.isSet(slot)) return;
        try self.slots.ensureUnusedCapacity(a, 1);
        try self.stack.append(a, slot);
        self.visited.set(slot);
        self.slots.appendAssumeCapacity(slot);
    }

    pub fn clear(self: *Incremental) void {
        for (self.slots.items) |slot| self.visited.unset(slot);
        self.slots.clearRetainingCapacity();
        self.stack.clearRetainingCapacity();
        self.bytes = 0;
    }

    /// Visit everything reachable from the added roots, as `closure` does.
    pub fn drain(self: *Incremental, a: std.mem.Allocator, view: View, options: IncrementalOptions) !void {
        const borrow = view.borrow;
        const binding = &view.base.binding;
        while (self.stack.pop()) |slot| {
            self.visited_rows += 1;
            if (self.visited_rows & 4095 == 0) {
                try borrow.check();
                if (options.cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
            }
            const row = borrow.rowAt(slot) orelse continue;
            const record = borrow.record(row);
            self.bytes += record.len;
            const flags = binding.typeFlags(row.type_id);
            if (flags.leaf and !options.expand_leaves) continue;
            const skip = binding.skipAt(row.type_id);
            var attributes = AttrIterator.init(record);
            var index: u32 = 0;
            while (attributes.next()) |raw| : (index += 1) {
                if ((flags.inverse_only and options.roles == renderMask()) or (flags.coordinates_only and index != 0)) break;
                if (index < 64 and skip & (@as(u64, 1) << @intCast(index)) != 0) continue;
                var scanner = ref_scan.Scanner.initFragment(raw);
                while (scanner.next()) |target| {
                    if (options.leaves) |leaves| if (leaves.skipsStored(target)) continue;
                    const dependency = borrow.byId(target) orelse {
                        self.unresolved += 1;
                        continue;
                    };
                    if (options.leaves) |leaves| if (leaves.skips(dependency.type_id)) continue;
                    if (self.visited.isSet(dependency.slot)) continue;
                    try self.add(a, dependency.slot);
                }
            }
            var holders = view.holders(row.id, options.roles);
            while (holders.next()) |holder| {
                self.inverse_edges += 1;
                if (self.visited.isSet(holder.slot)) continue;
                try self.add(a, holder.slot);
            }
        }
    }
};

/// Visit the roots, the global families and their forward and role-scoped
/// inverse dependencies. Membership roles include the holder without
/// expanding its other members, so type/material siblings never enter.
pub fn closure(a: std.mem.Allocator, view: View, roots: []const u64, options: ClosureOptions) !Closure {
    const borrow = view.borrow;
    var self: Closure = .{};
    errdefer self.deinit(a);
    self.visited = try std.DynamicBitSetUnmanaged.initEmpty(a, borrow.slotBound());
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a);
    for (roots) |id| {
        const row = borrow.byId(id) orelse continue;
        if (self.visited.isSet(row.slot)) continue;
        self.visited.set(row.slot);
        self.roots += 1;
        try stack.append(a, row.slot);
    }
    var globals: std.ArrayList(u32) = .empty;
    defer globals.deinit(a);
    try view.globalRows(&globals, a);
    for (globals.items) |slot| {
        if (self.visited.isSet(slot)) continue;
        self.visited.set(slot);
        try stack.append(a, slot);
    }
    const binding = &view.base.binding;
    const follow = options.roles & ~options.omit;
    while (stack.pop()) |slot| {
        self.visited_rows += 1;
        if (self.visited_rows & 4095 == 0) {
            try borrow.check();
            if (options.cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
        }
        const row = borrow.rowAt(slot) orelse continue;
        const flags = binding.typeFlags(row.type_id);
        if (flags.leaf and !options.expand_leaves) continue;
        const record = borrow.record(row);
        const skip = binding.skipAt(row.type_id);
        var attributes = AttrIterator.init(record);
        var index: u32 = 0;
        while (attributes.next()) |raw| : (index += 1) {
            if ((flags.inverse_only and options.roles == renderMask()) or (flags.coordinates_only and index != 0)) break;
            if (index < 64 and skip & (@as(u64, 1) << @intCast(index)) != 0) continue;
            var scanner = ref_scan.Scanner.initFragment(raw);
            while (scanner.next()) |target| {
                const dependency = borrow.byId(target) orelse {
                    self.unresolved += 1;
                    continue;
                };
                if (self.visited.isSet(dependency.slot)) continue;
                self.visited.set(dependency.slot);
                try stack.append(a, dependency.slot);
            }
        }
        var holders = view.holders(row.id, follow);
        while (holders.next()) |holder| {
            self.inverse_edges += 1;
            if (self.visited.isSet(holder.slot)) continue;
            self.visited.set(holder.slot);
            try stack.append(a, holder.slot);
        }
    }
    return self;
}
