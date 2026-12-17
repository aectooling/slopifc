//! Same-store setup. Unselected base roots are valid, unchanged self-pairs.
//! The selected roots, including identity exceptions and routed products,
//! go through the ordinary join and evidence pipeline in the same order.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const Census = @import("census.zig").Census;
const baseBorrow = @import("census.zig").baseBorrow;
const covered = @import("census.zig").covered;
const Control = @import("control.zig").Control;
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const routing = @import("routing.zig");
const types = @import("types.zig");

pub const Slots = std.AutoHashMapUnmanaged(u32, void);
const Bits = std.DynamicBitSetUnmanaged;
const AffectedTypes = std.AutoHashMapUnmanaged(u32, bool);

fn insertWalkRow(set: anytype, a: std.mem.Allocator, key: anytype, limit: u64) !bool {
    if (set.count() >= limit) {
        if (set.contains(key)) return false;
        return error.WalkOverflow;
    }
    return !(try set.getOrPut(a, key)).found_existing;
}

pub fn touchedSlots(borrow: *const pin.Borrow, out: *Slots, a: std.mem.Allocator, control: Control, limit: u64) !void {
    const overlay = borrow.snapshot.reader.overlay orelse return;
    var visited: usize = 0;
    if (overlay.touched.bit_length != 0) {
        var it = overlay.touched.iterator(.{});
        while (it.next()) |slot| : (visited += 1) {
            try control.check(.traversal, visited);
            _ = try insertWalkRow(out, a, @as(u32, @intCast(slot)), limit);
        }
    }
    var appended = borrow.rows();
    appended.slot = appended.base_rows;
    while (try control.nextRow(&appended)) |row| : (visited += 1) {
        try control.rows(.traversal, visited);
        _ = try insertWalkRow(out, a, row.slot, limit);
    }
}

pub const Delta = struct {
    a: std.mem.Allocator,
    census: *const Census,
    borrows: [2]*const pin.Borrow,
    table: *const ev.TypeTable,
    control: Control,
    touched: Slots = .empty,
    /// Slot lookup for routing, including roots with no base rank.
    affected_slots: Bits = .{},
    selected: Bits = .{},
    extra: Slots = .empty,
    marked: std.AutoHashMapUnmanaged(u64, void) = .empty,
    roots: [2][]identity.Root = @splat(&.{}),
    routes: [2]routing.Routing = @splat(.{}),
    passes: u32 = 0,
    affected_sets: bool = false,
    stand_ins: bool = true,
    routes_need_patch: bool = false,

    pub fn build(self: *Delta, mode: types.Mode, categories: types.Categories, limits: types.Limits) !void {
        const a = self.a;
        const control = self.control;
        self.selected = try Bits.initEmpty(a, self.census.roots.len);
        self.affected_slots = try Bits.initEmpty(a, @max(self.borrows[0].slotBound(), self.borrows[1].slotBound()));

        for (self.census.irregular, 0..) |rank, i| {
            try control.rows(.traversal, i);
            self.selected.set(rank);
        }
        var slots = self.touched.keyIterator();
        var i: usize = 0;
        while (slots.next()) |slot| : (i += 1) {
            try control.rows(.traversal, i);
            if (self.census.rankOf(slot.*)) |rank| self.selected.set(rank);
            for (self.borrows) |borrow| {
                const root = try self.rootAt(borrow, slot.*) orelse continue;
                try self.select(slot.*);
                if (!root.valid) continue;
                for (Census.rootsWithGuid(self.census.roots, root.guid), 0..) |base_root, j| {
                    try control.rows(.traversal, j);
                    try self.select(base_root.slot);
                }
            }
        }
        self.roots = try self.gatherRoots();
        var shape: identity.Join = .{};
        defer shape.deinit(a);
        try identity.joinInto(&shape, a, self.roots[0], self.roots[1], control);
        if (mode == .semantic) {
            try self.walk(&shape.duplicates, limits);
            // Touched roots already have a rank (or an extra slot) above.
            // Mark the base roots reached by the walk in one slot-order pass.
            for (self.census.by_slot, 0..) |entry, rank_index| {
                try control.rows(.traversal, rank_index);
                if (self.slotAffected(entry.slot)) self.selected.set(entry.rank);
            }
            try self.selectRolePeers(&shape);
            if (categories.contains(.properties) or categories.contains(.relationships) or categories.contains(.representation)) {
                if (self.routes_need_patch) try self.buildRoutes(&shape.duplicates);
                try self.selectProducts();
            }
        }
        self.roots = try self.gatherRoots();
    }

    pub fn implicitPairs(self: *const Delta) usize {
        return self.census.roots.len - self.selected.count();
    }

    pub fn slotAffected(self: *const Delta, slot: u32) bool {
        return slot < self.affected_slots.bit_length and self.affected_slots.isSet(slot);
    }

    fn rootAt(self: *const Delta, borrow: *const pin.Borrow, slot: u32) !?identity.Root {
        const row = borrow.rowAt(slot) orelse return null;
        if (!self.table.flagsOf(row.type_id).root) return null;
        try self.control.check(.walk, slot);
        return identity.describe(borrow, row);
    }

    fn select(self: *Delta, slot: u32) !void {
        if (self.census.rankOf(slot)) |rank| self.selected.set(rank) else try self.extra.put(self.a, slot, {});
    }

    fn gatherRoots(self: *const Delta) ![2][]identity.Root {
        var roots: [2]std.ArrayList(identity.Root) = @splat(.empty);
        var ordered: [2]bool = @splat(self.extra.count() == 0);
        const a = self.a;
        const max_roots = self.selected.count() + self.extra.count();
        for (&roots) |*list| try list.ensureTotalCapacity(a, max_roots);
        var it = self.selected.iterator(.{});
        var i: usize = 0;
        while (it.next()) |rank| : (i += 1) {
            try self.control.rows(.traversal, i);
            const root = self.census.roots[rank];
            for (self.borrows, &roots, &ordered) |borrow, *list, *is_ordered| {
                if (!self.touched.contains(root.slot)) {
                    list.appendAssumeCapacity(root);
                } else if (try self.rootAt(borrow, root.slot)) |current| {
                    is_ordered.* = is_ordered.* and std.mem.eql(u8, &root.guid, &current.guid) and root.id == current.id;
                    list.appendAssumeCapacity(current);
                }
            }
        }
        var extra = self.extra.keyIterator();
        while (extra.next()) |slot| : (i += 1) {
            try self.control.rows(.traversal, i);
            for (self.borrows, &roots) |borrow, *list| {
                if (try self.rootAt(borrow, slot.*)) |root| list.appendAssumeCapacity(root);
            }
        }
        for (&roots, ordered) |*list, is_ordered| if (!is_ordered) try self.control.sort(a, .traversal, identity.Root, list.items, {}, identity.Root.less);
        return .{ roots[0].items, roots[1].items };
    }

    fn affect(self: *Delta, slot: u32, flags: ev.TypeFlags) void {
        self.affected_slots.set(slot);
        self.affected_sets = self.affected_sets or flags.pset_definition;
    }

    /// Stand-ins are valid for name-only edits of an audited base. Other
    /// edits can expose previously unobserved evidence in the selected roots.
    fn onlyName(base: *const pin.Borrow, original: pin.Row, borrow: *const pin.Borrow, row: pin.Row, control: Control) !bool {
        if (original.type_id != row.type_id) return false;
        try control.check(.walk, row.slot);
        const before = base.record(original);
        try control.check(.walk, row.slot);
        const after = borrow.record(row);
        if (before.len > polling_record_limit or after.len > polling_record_limit) return false;
        if (std.mem.eql(u8, before, after)) return true;
        const old_name = base.attribute(original, 2) orelse return false;
        const new_name = borrow.attribute(row, 2) orelse return false;
        const old_value = lazy.scan(old_name) orelse return false;
        const new_value = lazy.scan(new_name) orelse return false;
        if ((old_value.kind != .string and old_value.kind != .omitted) or
            (new_value.kind != .string and new_value.kind != .omitted)) return false;
        const old_start = @intFromPtr(old_name.ptr) - @intFromPtr(before.ptr);
        const new_start = @intFromPtr(new_name.ptr) - @intFromPtr(after.ptr);
        try control.check(.walk, row.slot);
        return std.mem.eql(u8, before[0..old_start], after[0..new_start]) and
            std.mem.eql(u8, std.mem.trimEnd(u8, before[old_start + old_name.len ..], " \t\r\n"), std.mem.trimEnd(u8, after[new_start + new_name.len ..], " \t\r\n"));
    }

    const polling_record_limit = @import("control.zig").bytes_per_check;

    const Walk = struct {
        delta: *Delta,
        base: *const pin.Borrow,
        row_limit: u64,
        pass_limit: u32,
        queue: std.ArrayList(u32) = .empty,

        fn mark(self: *Walk, row: pin.Row, propagate: bool) !void {
            const delta = self.delta;
            if (propagate and delta.passes >= self.pass_limit and !delta.marked.contains(row.id))
                return error.WalkOverflow;
            if (try insertWalkRow(&delta.marked, delta.a, row.id, self.row_limit) and propagate) {
                try self.queue.append(delta.a, row.slot);
            }
        }

        fn holder(self: *Walk, slot: u32) !void {
            const delta = self.delta;
            // An edited holder was already visited as a seed, including
            // holders whose edited text introduced a new edge.
            if (delta.touched.contains(slot)) return;
            const row = self.base.rowAt(slot).?;
            const flags = delta.table.flagsOf(row.type_id);
            if (flags.global_context) return error.GlobalContext;
            if (flags.root) {
                delta.affect(slot, flags);
            } else {
                if (!covered(flags)) return error.DeltaFallback;
                try self.mark(row, true);
            }
        }
    };

    fn walk(self: *Delta, duplicates: *const ev.GuidSet, limits: types.Limits) !void {
        var snapshot: pin.Snapshot = undefined;
        const base = baseBorrow(self.borrows[0], &snapshot);
        self.passes = 1;
        var walk_state: Walk = .{ .delta = self, .base = &base, .row_limit = limits.walk_rows, .pass_limit = limits.walk_passes };
        self.stand_ins = self.census.unresolved.len == 0;
        var touched = self.touched.keyIterator();
        var i: usize = 0;
        while (touched.next()) |slot| : (i += 1) {
            try self.control.check(.walk, i);
            var stable = false;
            if (try self.rootAt(self.borrows[0], slot.*)) |left| {
                if (try self.rootAt(self.borrows[1], slot.*)) |right| {
                    stable = left.type_id == right.type_id and left.valid and right.valid and
                        std.mem.eql(u8, &left.guid, &right.guid);
                }
            }
            if (self.stand_ins) {
                const original = base.rowAt(slot.*);
                for (self.borrows) |borrow| {
                    const current = borrow.rowAt(slot.*);
                    if (!stable or original == null or current == null or
                        !try onlyName(&base, original.?, borrow, current.?, self.control)) self.stand_ins = false;
                }
            }
            const original = base.rowAt(slot.*);
            for ([_]*const pin.Borrow{ &base, self.borrows[0], self.borrows[1] }) |borrow| {
                try self.control.check(.walk, slot.*);
                const row = borrow.rowAt(slot.*) orelse {
                    self.routes_need_patch = true;
                    continue;
                };
                const flags = self.table.flagsOf(row.type_id);
                // Routing stores slots and relationship roles. Changes to
                // evidence below an existing target leave those edges intact.
                self.routes_need_patch = self.routes_need_patch or flags.relationship or original == null or original.?.id != row.id;
                if (flags.global_context) return error.GlobalContext;
                if (flags.root) {
                    self.affect(slot.*, flags);
                    if (stable) continue;
                }
                if (!covered(flags)) return error.DeltaFallback;
                // Only an original target can have original holders. New
                // targets of formerly dangling edges seed those holders below.
                try walk_state.mark(row, borrow == &base);
            }
        }
        for (self.roots) |roots| for (roots, 0..) |root, j| {
            try self.control.check(.walk, j);
            if (root.valid and !duplicates.contains(root.guid)) continue;
            self.affect(root.slot, self.table.flagsOf(root.type_id));
            const row = base.rowAt(root.slot) orelse continue;
            if (!covered(self.table.flagsOf(row.type_id))) return error.DeltaFallback;
            try walk_state.mark(row, true);
        };
        for (self.census.dangling, 0..) |slot, j| {
            try self.control.check(.walk, j);
            try walk_state.holder(slot);
        }
        for (self.census.unresolved, 0..) |slot, j| {
            try self.control.check(.walk, j);
            const row = base.rowAt(slot).?;
            self.affect(slot, self.table.flagsOf(row.type_id));
        }
        var start: usize = 0;
        while (start < walk_state.queue.items.len) {
            self.passes += 1;
            try self.control.check(.walk, start);
            const end = walk_state.queue.items.len;
            for (start..end) |j| {
                try self.control.check(.walk, j);
                const target = walk_state.queue.items[j];
                for (self.census.holdersOf(target), 0..) |edge, k| {
                    try self.control.check(.walk, k);
                    try walk_state.holder(edge.slot);
                }
            }
            start = end;
        }
    }

    fn selectRolePeers(self: *Delta, shape: *const identity.Join) !void {
        for (self.borrows, self.roots, [_][]const identity.Outcome{ shape.outcome_from, shape.outcome_to }) |borrow, roots, outcomes| {
            for (roots, outcomes, 0..) |root, outcome, i| {
                try self.control.check(.traversal, i);
                if (outcome == .paired or outcome == .duplicate or !self.table.flagsOf(root.type_id).relationship) continue;
                const role = identity.relRole(self.table, root.type_id) orelse continue;
                const row = borrow.rowAt(root.slot).?;
                const raw = borrow.attribute(row, role.relating) orelse continue;
                const owner = lazy.scan(raw) orelse continue;
                // Non-root and aggregate owners can match by evidence
                // across different slots. Use the full role search for them.
                if (owner.kind == .list) return error.DeltaFallback;
                if (owner.kind != .ref) continue;
                try self.control.check(.walk, i);
                const target = borrow.byId(owner.ref) orelse continue;
                if (!self.table.flagsOf(target.type_id).root) return error.DeltaFallback;
                const key = identity.describe(borrow, target);
                if (!key.valid or shape.duplicates.contains(key.guid)) continue;
                for ([_][]const identity.Root{ self.census.roots, self.roots[0], self.roots[1] }) |table| {
                    for (Census.rootsWithGuid(table, key.guid)) |peer| {
                        for (self.census.holdersOf(peer.slot), 0..) |edge, j| {
                            try self.control.check(.traversal, j);
                            const rank = self.census.rankOf(edge.slot) orelse continue;
                            if (self.table.flagsOf(self.census.roots[rank].type_id).relationship) self.selected.set(rank);
                        }
                    }
                }
            }
        }
    }

    fn buildRoutes(self: *Delta, duplicates: *const ev.GuidSet) !void {
        const a = self.a;
        var snapshot: pin.Snapshot = undefined;
        const base = baseBorrow(self.borrows[0], &snapshot);
        var work: ev.Work = .{ .control = self.control };
        var routes: [3]routing.Routing = @splat(.{});
        defer for (&routes) |*route| route.deinit(a);
        for ([_]*const pin.Borrow{ &base, self.borrows[0], self.borrows[1] }, &routes) |borrow, *route| {
            var roots: std.ArrayList(identity.Root) = .empty;
            defer roots.deinit(a);
            var slots = self.affected_slots.iterator(.{});
            var i: usize = 0;
            while (slots.next()) |slot| : (i += 1) {
                try self.control.rows(.traversal, i);
                const row = borrow.rowAt(@intCast(slot)) orelse continue;
                if (self.table.flagsOf(row.type_id).relationship) {
                    try self.control.check(.walk, slot);
                    try roots.append(a, identity.describe(borrow, row));
                }
            }
            if (roots.items.len == 0) continue;
            var evidence = try ev.Evidence.init(a, borrow, self.table, &work, duplicates, 0, 0);
            defer evidence.deinit();
            route.* = try routing.build(a, &evidence, roots.items);
        }
        for (&self.routes, routes[1..]) |*route, new| {
            route.* = try routing.Routing.patch(a, &self.census.routing, &routes[0], &new, self.affected_slots, self.control);
        }
    }

    fn selectProducts(self: *Delta) !void {
        var snapshot: pin.Snapshot = undefined;
        const base = baseBorrow(self.borrows[0], &snapshot);
        const edges = self.census.routing.edges;
        var affected_types: AffectedTypes = .empty;
        defer affected_types.deinit(self.a);
        var edge_index: usize = 0;
        for (self.census.products, 0..) |rank, i| {
            try self.control.rows(.traversal, i);
            const slot = self.census.roots[rank].slot;
            while (edge_index < edges.len and edges[edge_index].member < slot) : (edge_index += 1) {
                try self.control.rows(.traversal, edge_index);
            }
            const start = edge_index;
            while (edge_index < edges.len and edges[edge_index].member == slot) : (edge_index += 1) {
                try self.control.rows(.traversal, edge_index);
            }
            if (!self.slotAffected(slot) and try self.memberAffected(&base, edges[start..edge_index], &affected_types)) self.selected.set(rank);
        }
        for (&self.routes) |*route| {
            var members = route.members.keyIterator();
            var i: usize = 0;
            while (members.next()) |slot| : (i += 1) {
                try self.control.rows(.traversal, i);
                if (self.census.rankOf(slot.*)) |rank| {
                    if (self.table.flagsOf(self.census.roots[rank].type_id).product) self.selected.set(rank);
                }
            }
        }
    }

    pub fn routesAffected(self: *const Delta, borrow: *const pin.Borrow, edges: []const routing.Edge) !bool {
        return self.memberAffected(borrow, edges, null);
    }

    fn memberAffected(self: *const Delta, borrow: *const pin.Borrow, edges: []const routing.Edge, types_cache: ?*AffectedTypes) !bool {
        for (edges, 0..) |edge, i| {
            try self.control.rows(.traversal, i);
            if (self.slotAffected(edge.rel) or edge.target == routing.dangling or self.slotAffected(edge.target)) return true;
            if (!self.affected_sets or edge.role != .type) continue;
            const hit = if (types_cache) |cache| blk: {
                const entry = try cache.getOrPut(self.a, edge.target);
                if (!entry.found_existing) entry.value_ptr.* = try self.typeSetsAffected(borrow, edge.target);
                break :blk entry.value_ptr.*;
            } else try self.typeSetsAffected(borrow, edge.target);
            if (hit) return true;
        }
        return false;
    }

    fn typeSetsAffected(self: *const Delta, borrow: *const pin.Borrow, slot: u32) !bool {
        try self.control.check(.walk, slot);
        const row = borrow.rowAt(slot) orelse return true;
        const raw = borrow.attribute(row, 5) orelse return false;
        const value = lazy.scan(raw) orelse return false;
        if (value.kind != .list) return false;
        var elements = lazy.ElementIterator.init(value.inner);
        var i: usize = 0;
        while (elements.next()) |element| : (i += 1) {
            try self.control.rows(.traversal, i);
            const member = lazy.scan(element) orelse continue;
            if (member.kind != .ref) continue;
            if (borrow.byId(member.ref)) |target| if (self.slotAffected(target.slot)) return true;
        }
        return false;
    }
};
