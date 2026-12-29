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
    /// Affected root slots (for routing & pair checks), including non-base roots.
    affected_slots: Slots = .empty,
    /// Selected base root ranks (O(|affected|) instead of an O(N_roots) bitset).
    selected: Slots = .empty,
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

        // Port neighbours depend on two ownership relationships outside a
        // joint's own record. A patch of affected relationships alone cannot
        // rebuild them, or certify an unchanged joint with missing owners.
        const relationships = mode == .semantic and categories.contains(.relationships);
        var base_boundaries = false;
        if (relationships) {
            if (self.census.routing.boundary_gap) return error.DeltaFallback;
            const store = self.borrows[0].snapshot.reader.file;
            for (store.present_types, 0..) |tid, i| {
                try control.rows(.traversal, i);
                if (self.table.is(tid, self.table.ids.rel_ports)) return error.DeltaFallback;
                if (self.table.is(tid, self.table.ids.rel_boundary)) base_boundaries = true;
            }
            if (store.present_types.len == 0 and store.count() != 0) return error.DeltaFallback;
        }

        for (self.census.irregular, 0..) |rank, i| {
            try control.rows(.traversal, i);
            try self.selected.put(a, rank, {});
        }
        var guid_matches: std.ArrayList(u32) = .empty;
        defer guid_matches.deinit(a);
        var slots = self.touched.keyIterator();
        var i: usize = 0;
        while (slots.next()) |slot| : (i += 1) {
            try control.rows(.traversal, i);
            const original = self.census.rankOf(slot.*);
            if (original) |rank| try self.selected.put(a, rank, {});
            for (self.borrows) |borrow| {
                // A retyped endpoint can invalidate an unchanged boundary
                // even when both overlays agree on the replacement type.
                if (base_boundaries and original != null) {
                    if (borrow.rowAt(slot.*)) |row| {
                        if (self.census.roots[original.?].type_id != row.type_id) return error.DeltaFallback;
                    }
                }
                const root = try self.rootAt(borrow, slot.*) orelse continue;
                if (relationships and self.table.is(root.type_id, self.table.ids.rel_ports)) return error.DeltaFallback;
                try self.select(slot.*);
                if (!root.valid) continue;
                guid_matches.clearRetainingCapacity();
                try self.census.appendRootsWithGuid(root.guid, a, &guid_matches);
                for (guid_matches.items, 0..) |rank, j| {
                    try control.rows(.traversal, j);
                    try self.selected.put(a, rank, {});
                }
            }
        }
        self.roots = try self.gatherRoots();
        var shape: identity.Join = .{};
        defer shape.deinit(a);
        try identity.joinInto(&shape, a, self.roots[0], self.roots[1], control);
        // The structural census doesn't have the cross-view duplicate set.
        if (base_boundaries and (self.census.irregular.len != 0 or shape.duplicates.count() != 0 or
            shape.invalid_from.items.len != 0 or shape.invalid_to.items.len != 0)) return error.DeltaFallback;
        if (mode == .semantic) {
            try self.walk(&shape.duplicates, limits);
            // Select base roots reached by the upward walk in O(|affected_slots| log N).
            var affected = self.affected_slots.keyIterator();
            var idx: usize = 0;
            while (affected.next()) |slot| : (idx += 1) {
                try control.rows(.traversal, idx);
                if (self.census.rankOf(slot.*)) |rank| try self.selected.put(a, rank, {});
            }
            try self.selectRolePeers(&shape);
            if (categories.contains(.properties) or categories.contains(.relationships) or categories.contains(.representation)) {
                if (self.routes_need_patch) try self.buildRoutes(&shape.duplicates, relationships);
                try self.selectProducts();
            }
        }
        self.roots = try self.gatherRoots();
    }

    pub fn implicitPairs(self: *const Delta) usize {
        return self.census.roots.len - self.selected.count();
    }

    pub fn slotAffected(self: *const Delta, slot: u32) bool {
        return self.affected_slots.contains(slot);
    }

    fn rootAt(self: *const Delta, borrow: *const pin.Borrow, slot: u32) !?identity.Root {
        const row = borrow.rowAt(slot) orelse return null;
        if (!self.table.flagsOf(row.type_id).root) return null;
        try self.control.check(.walk, slot);
        return identity.describe(borrow, row);
    }

    fn select(self: *Delta, slot: u32) !void {
        if (self.census.rankOf(slot)) |rank| {
            try self.selected.put(self.a, rank, {});
        } else {
            try self.extra.put(self.a, slot, {});
        }
    }

    fn gatherRoots(self: *const Delta) ![2][]identity.Root {
        var roots: [2]std.ArrayList(identity.Root) = @splat(.empty);
        const a = self.a;
        const max_roots = self.selected.count() + self.extra.count();
        for (&roots) |*list| try list.ensureTotalCapacity(a, max_roots);
        var it = self.selected.keyIterator();
        var i: usize = 0;
        while (it.next()) |rank_ptr| : (i += 1) {
            try self.control.rows(.traversal, i);
            const root = self.census.roots[rank_ptr.*];
            for (self.borrows, &roots) |borrow, *list| {
                if (!self.touched.contains(root.slot)) {
                    list.appendAssumeCapacity(root);
                } else if (try self.rootAt(borrow, root.slot)) |current| {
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
        for (&roots) |*list| try self.control.sort(a, .traversal, identity.Root, list.items, {}, identity.Root.less);
        return .{ roots[0].items, roots[1].items };
    }

    fn affect(self: *Delta, slot: u32, flags: ev.TypeFlags) !void {
        try self.affected_slots.put(self.a, slot, {});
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
                try delta.affect(slot, flags);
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
                    try self.affect(slot.*, flags);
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
            try self.affect(root.slot, self.table.flagsOf(root.type_id));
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
            try self.affect(slot, self.table.flagsOf(row.type_id));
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
        var guid_ranks: std.ArrayList(u32) = .empty;
        defer guid_ranks.deinit(self.a);
        var searched: ev.GuidSet = .empty;
        defer searched.deinit(self.a);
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
                // Each search includes every relationship holder in the
                // base and both views, regardless of the initiating role.
                if ((try searched.getOrPut(self.a, key.guid)).found_existing) continue;

                guid_ranks.clearRetainingCapacity();
                try self.census.appendRootsWithGuid(key.guid, self.a, &guid_ranks);
                for (guid_ranks.items) |peer_rank| {
                    const peer_slot = self.census.roots[peer_rank].slot;
                    for (self.census.holdersOf(peer_slot), 0..) |edge, j| {
                        try self.control.check(.traversal, j);
                        const rank = self.census.rankOf(edge.slot) orelse continue;
                        if (self.table.flagsOf(self.census.roots[rank].type_id).relationship) try self.selected.put(self.a, rank, {});
                    }
                }
                for ([_][]const identity.Root{ self.roots[0], self.roots[1] }) |table| {
                    for (Census.rootsWithGuidSorted(table, key.guid)) |peer| {
                        for (self.census.holdersOf(peer.slot), 0..) |edge, j| {
                            try self.control.check(.traversal, j);
                            const rank = self.census.rankOf(edge.slot) orelse continue;
                            if (self.table.flagsOf(self.census.roots[rank].type_id).relationship) try self.selected.put(self.a, rank, {});
                        }
                    }
                }
            }
        }
    }

    fn buildRoutes(self: *Delta, duplicates: *const ev.GuidSet, relationships: bool) !void {
        const a = self.a;
        var snapshot: pin.Snapshot = undefined;
        const base = baseBorrow(self.borrows[0], &snapshot);
        var work: ev.Work = .{ .control = self.control };
        var routes: [3]routing.Routing = @splat(.{});
        defer for (&routes) |*route| route.deinit(a);
        for ([_]*const pin.Borrow{ &base, self.borrows[0], self.borrows[1] }, &routes) |borrow, *route| {
            var roots: std.ArrayList(identity.Root) = .empty;
            defer roots.deinit(a);
            var slots = self.affected_slots.keyIterator();
            var i: usize = 0;
            while (slots.next()) |slot| : (i += 1) {
                try self.control.rows(.traversal, i);
                const row = borrow.rowAt(slot.*) orelse continue;
                if (self.table.flagsOf(row.type_id).relationship) {
                    try self.control.check(.walk, slot.*);
                    try roots.append(a, identity.describe(borrow, row));
                }
            }
            if (roots.items.len == 0) continue;
            var evidence = try ev.Evidence.init(a, borrow, self.table, &work, duplicates, 0, 0);
            defer evidence.deinit();
            route.* = try routing.build(a, &evidence, roots.items);
            if (relationships and route.boundary_gap) return error.DeltaFallback;
        }
        for (&self.routes, routes[1..]) |*route, new| {
            route.* = try routing.Routing.patch(a, &self.census.routing, &routes[0], &new, &self.affected_slots, self.control);
        }
        // A material relationship can move between types without touching
        // any IfcRelDefinesByType. Include both old and new owners so the
        // ordinary reverse lookup and product check visit their occurrences.
        if (relationships) {
            for ([_]*const pin.Borrow{ &base, self.borrows[0], self.borrows[1] }, routes) |borrow, route| {
                for (route.edges, 0..) |edge, i| {
                    try self.control.rows(.traversal, i);
                    if (edge.role != .material) continue;
                    const member = borrow.rowAt(edge.member) orelse continue;
                    if (self.table.flagsOf(member.type_id).type_object) try self.affected_slots.put(a, edge.member, {});
                }
            }
        }
    }

    /// Select base products affected via routing in O(|affected_relationships|),
    /// instead of scanning every product and routing edge in the base store.
    fn selectProducts(self: *Delta) !void {
        const a = self.a;
        var snapshot: pin.Snapshot = undefined;
        const base = baseBorrow(self.borrows[0], &snapshot);
        var affected_rels: Slots = .empty;
        defer affected_rels.deinit(a);
        // Check each candidate relationship/type at most once so N touched members
        // sharing one large relationship never rescan its attributes quadratically.
        var checked_rels: Slots = .empty;
        defer checked_rels.deinit(a);
        var checked_types: Slots = .empty;
        defer checked_types.deinit(a);

        // 1. Relationships directly in affected_slots (including dangling ones),
        //    plus base relationships whose target_attr (or inverse member_attr)
        //    references an affected root, plus type relationships whose type
        //    holds an affected property set definition.
        var affected = self.affected_slots.keyIterator();
        var i: usize = 0;
        while (affected.next()) |slot_ptr| : (i += 1) {
            try self.control.rows(.traversal, i);
            const slot = slot_ptr.*;
            const row = base.rowAt(slot) orelse continue;
            const flags = self.table.flagsOf(row.type_id);
            if (flags.relationship and routing.spec(self.table, row.type_id) != null) {
                try affected_rels.put(a, slot, {});
            }
            // Any base relationship referencing an affected slot as its routing target.
            for (self.census.holdersOf(slot), 0..) |edge, j| {
                try self.control.rows(.traversal, j);
                const hrow = base.rowAt(edge.slot) orelse continue;
                const hflags = self.table.flagsOf(hrow.type_id);
                if (hflags.relationship) {
                    if (affected_rels.contains(edge.slot) or checked_rels.contains(edge.slot)) continue;
                    try checked_rels.put(a, edge.slot, {});
                    const s = routing.spec(self.table, hrow.type_id) orelse continue;
                    const as_target = try routing.attributeHitsAnySlot(&base, hrow, s.target_attr, &self.affected_slots, self.control) or
                        (s.inverse != null and try routing.attributeHitsAnySlot(&base, hrow, s.member_attr, &self.affected_slots, self.control));
                    if (as_target) try affected_rels.put(a, edge.slot, {});
                } else if (flags.pset_definition and hflags.type_object) {
                    if ((try checked_types.getOrPut(a, edge.slot)).found_existing) continue;
                    // Affected property set referenced by a type object: find
                    // IfcRelDefinesByType relationships targeting that type.
                    for (self.census.holdersOf(edge.slot), 0..) |type_edge, k| {
                        try self.control.rows(.traversal, k);
                        if (affected_rels.contains(type_edge.slot)) continue;
                        const trow = base.rowAt(type_edge.slot) orelse continue;
                        const ts = routing.spec(self.table, trow.type_id) orelse continue;
                        if (ts.role_member != .type) continue;
                        if (try routing.attributeHasSlot(&base, trow, ts.target_attr, edge.slot, self.control)) {
                            try affected_rels.put(a, type_edge.slot, {});
                        }
                    }
                }
            }
        }

        // Select every base product that is a member of an affected relationship.
        var members: std.ArrayList(u32) = .empty;
        defer members.deinit(a);
        var rels = affected_rels.keyIterator();
        var r_idx: usize = 0;
        while (rels.next()) |rel_ptr| : (r_idx += 1) {
            try self.control.rows(.traversal, r_idx);
            const rel_row = base.rowAt(rel_ptr.*) orelse continue;
            const s = routing.spec(self.table, rel_row.type_id) orelse continue;
            members.clearRetainingCapacity();
            try routing.appendRefSlots(&base, rel_row, s.member_attr, &members, a, self.control);
            if (s.inverse != null) {
                try routing.appendRefSlots(&base, rel_row, s.target_attr, &members, a, self.control);
            }
            for (members.items, 0..) |member_slot, m_idx| {
                try self.control.rows(.traversal, m_idx);
                if (self.census.rankOf(member_slot)) |rank| {
                    if (self.table.flagsOf(self.census.roots[rank].type_id).product) {
                        try self.selected.put(a, rank, {});
                    }
                }
            }
        }

        // 2. Members whose routing list was patched by edited/appended relationships.
        for (&self.routes) |*route| {
            var patched = route.members.keyIterator();
            var p_idx: usize = 0;
            while (patched.next()) |slot| : (p_idx += 1) {
                try self.control.rows(.traversal, p_idx);
                if (self.census.rankOf(slot.*)) |rank| {
                    if (self.table.flagsOf(self.census.roots[rank].type_id).product) {
                        try self.selected.put(a, rank, {});
                    }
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
