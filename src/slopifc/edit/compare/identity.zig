//! Compare v1 identity: the rooted GlobalId join and relationship role
//! pairing (C1a). Matching never uses Express IDs.
//!
//! 1. Every live `IfcRoot` row of each side becomes a 40-byte descriptor.
//!    Valid keys are joined case-sensitively. A key with one row on each
//!    side is a pair; a key with more than one row on either side forms one
//!    `duplicate_guid` group and stays unpaired on both sides. A key present
//!    on one side only is an addition or removal only when the opposite
//!    side's root scan is identity-complete (no invalid or missing keys);
//!    otherwise it is `unmatched_key`.
//! 2. Unpaired relationships are paired through their role when it is
//!    unique among every relationship on both sides, paired or not: first by
//!    (class, relating owner, role, endpoint set), then by (class, relating
//!    owner, role). Duplicate groups never pair (they still count against
//!    uniqueness). Such pairs carry method `owner_path`.
const std = @import("std");
const wasm_sort = @import("../../wasm_sort.zig");
const polling = @import("control.zig");
const Control = polling.Control;
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");
const types = @import("types.zig");

pub const Root = struct {
    guid: [22]u8,
    id: u64,
    slot: u32,
    type_id: u16,
    valid: bool,

    pub fn less(_: void, x: Root, y: Root) bool {
        const order = std.mem.order(u8, &x.guid, &y.guid);
        if (order != .eq) return order == .lt;
        return x.id < y.id;
    }
};

pub fn describe(borrow: *const pin.Borrow, row: pin.Row) Root {
    const guid = ev.readGuid(borrow, row);
    var key: [22]u8 = @splat(' ');
    const n = @min(guid.text.len, 22);
    @memcpy(key[0..n], guid.text[0..n]);
    return .{ .guid = key, .id = row.id, .slot = row.slot, .type_id = row.type_id, .valid = guid.valid };
}

comptime {
    std.debug.assert(@sizeOf(Root) == 40);
}

/// Collect every live root of one side. Invalid keys keep their first 22
/// bytes (space padded) for ordering; `valid` tells them apart.
pub fn scanRoots(a: std.mem.Allocator, borrow: *const pin.Borrow, table: *const ev.TypeTable, work: *ev.Work, cap: u64, attachments: ?*std.ArrayList(u32)) ![]Root {
    var roots: std.ArrayList(Root) = .empty;
    errdefer roots.deinit(a);
    // Discover inverse-only attachments during the existing live slot scan.
    var rows = borrow.rows();
    const control = work.control orelse Control{};
    var visited: usize = 0;
    while (try control.nextRow(&rows)) |row| : (visited += 1) {
        try control.rows(.traversal, visited);
        const flags = table.flagsOf(row.type_id);
        if (attachments) |list| if (flags.inverse_properties or flags.inverse_presentation) {
            try list.append(a, row.slot);
        };
        if (!flags.root) continue;
        if (cap != 0 and roots.items.len >= cap) return error.CapacityExceeded;
        try roots.append(a, describe(borrow, row));
    }
    const slice = try roots.toOwnedSlice(a);
    errdefer a.free(slice);
    try control.sort(a, .traversal, Root, slice, {}, Root.less);
    return slice;
}

pub const Pair = struct {
    from: u32,
    to: u32,
    method: types.Method,
};

pub const Outcome = enum(u8) { paired, added, removed, duplicate, invalid, unmatched };

pub const Group = struct {
    guid: [22]u8,
    /// Indices into the side root tables.
    from: []u32,
    to: []u32,
};

pub const Join = struct {
    pairs: std.ArrayList(Pair) = .empty,
    /// Per side: indices of unpaired valid roots established as added/removed.
    removed: std.ArrayList(u32) = .empty,
    added: std.ArrayList(u32) = .empty,
    unmatched_from: std.ArrayList(u32) = .empty,
    unmatched_to: std.ArrayList(u32) = .empty,
    invalid_from: std.ArrayList(u32) = .empty,
    invalid_to: std.ArrayList(u32) = .empty,
    groups: std.ArrayList(Group) = .empty,
    duplicates: ev.GuidSet = .empty,
    /// Per side: outcome of each root (index into the side table).
    outcome_from: []Outcome = &.{},
    outcome_to: []Outcome = &.{},

    pub fn deinit(self: *Join, a: std.mem.Allocator) void {
        self.pairs.deinit(a);
        self.removed.deinit(a);
        self.added.deinit(a);
        self.unmatched_from.deinit(a);
        self.unmatched_to.deinit(a);
        self.invalid_from.deinit(a);
        self.invalid_to.deinit(a);
        while (self.groups.pop()) |group| freeGroup(a, group);
        self.groups.deinit(a);
        self.duplicates.deinit(a);
        a.free(self.outcome_from);
        a.free(self.outcome_to);
        self.* = undefined;
    }

    /// On a successful traversal reclaim groups before finalization. Close
    /// leaves the remaining groups for teardown after the endpoints are released.
    pub fn clearGroups(self: *Join, a: std.mem.Allocator, control: Control) !void {
        var i: usize = 0;
        while (self.groups.items.len != 0) : (i += 1) {
            try control.check(.join_cleanup, i);
            freeGroup(a, self.groups.pop().?);
        }
    }

    fn freeGroup(a: std.mem.Allocator, group: Group) void {
        a.free(group.from);
        a.free(group.to);
    }
};

/// Join both sorted root tables on valid keys.
pub fn join(a: std.mem.Allocator, from: []const Root, to: []const Root) !Join {
    var self: Join = .{};
    errdefer self.deinit(a);
    try joinInto(&self, a, from, to, .{});
    return self;
}

/// The caller owns the partial join even if population fails.
pub fn joinInto(self: *Join, a: std.mem.Allocator, from: []const Root, to: []const Root, control: Control) !void {
    self.outcome_from = try a.alloc(Outcome, from.len);
    self.outcome_to = try a.alloc(Outcome, to.len);
    var from_complete = true;
    var to_complete = true;
    for (from, 0..) |root, i| {
        try control.rows(.traversal, i);
        if (!root.valid) {
            from_complete = false;
            self.outcome_from[i] = .invalid;
            try self.invalid_from.append(a, @intCast(i));
        }
    }
    for (to, 0..) |root, i| {
        try control.rows(.traversal, i);
        if (!root.valid) {
            to_complete = false;
            self.outcome_to[i] = .invalid;
            try self.invalid_to.append(a, @intCast(i));
        }
    }
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < from.len and !from[i].valid) : (i += 1) try control.rows(.traversal, i);
        while (j < to.len and !to[j].valid) : (j += 1) try control.rows(.traversal, j);
        if (i == from.len and j == to.len) break;
        var key: [22]u8 = undefined;
        if (i == from.len) key = to[j].guid else if (j == to.len) key = from[i].guid else {
            key = if (std.mem.order(u8, &from[i].guid, &to[j].guid) != .gt) from[i].guid else to[j].guid;
        }
        const fi = i;
        const tj = j;
        while (i < from.len and (!from[i].valid or std.mem.eql(u8, &from[i].guid, &key))) : (i += 1) try control.rows(.traversal, i);
        while (j < to.len and (!to[j].valid or std.mem.eql(u8, &to[j].guid, &key))) : (j += 1) try control.rows(.traversal, j);
        if (i - fi == 1 and j - tj == 1) {
            self.outcome_from[fi] = .paired;
            self.outcome_to[tj] = .paired;
            try self.pairs.append(a, .{ .from = @intCast(fi), .to = @intCast(tj), .method = .global_id });
            continue;
        }
        var left: std.ArrayList(u32) = .empty;
        defer left.deinit(a);
        var right: std.ArrayList(u32) = .empty;
        defer right.deinit(a);
        for (fi..i) |k| {
            try control.rows(.traversal, k);
            if (from[k].valid) try left.append(a, @intCast(k));
        }
        for (tj..j) |k| {
            try control.rows(.traversal, k);
            if (to[k].valid) try right.append(a, @intCast(k));
        }
        const n = left.items.len;
        const m = right.items.len;
        if (n == 1 and m == 1) {
            self.outcome_from[left.items[0]] = .paired;
            self.outcome_to[right.items[0]] = .paired;
            try self.pairs.append(a, .{ .from = left.items[0], .to = right.items[0], .method = .global_id });
        } else if (n > 1 or m > 1) {
            for (left.items, 0..) |k, n_left| {
                try control.rows(.traversal, n_left);
                self.outcome_from[k] = .duplicate;
            }
            for (right.items, 0..) |k, n_right| {
                try control.rows(.traversal, n_right);
                self.outcome_to[k] = .duplicate;
            }
            try self.groups.ensureUnusedCapacity(a, 1);
            const group = blk: {
                const left_indices = try left.toOwnedSlice(a);
                errdefer a.free(left_indices);
                break :blk Group{ .guid = key, .from = left_indices, .to = try right.toOwnedSlice(a) };
            };
            self.groups.appendAssumeCapacity(group);
        } else if (n == 1) {
            if (to_complete) {
                self.outcome_from[left.items[0]] = .removed;
                try self.removed.append(a, left.items[0]);
            } else {
                self.outcome_from[left.items[0]] = .unmatched;
                try self.unmatched_from.append(a, left.items[0]);
            }
        } else if (m == 1) {
            if (from_complete) {
                self.outcome_to[right.items[0]] = .added;
                try self.added.append(a, right.items[0]);
            } else {
                self.outcome_to[right.items[0]] = .unmatched;
                try self.unmatched_to.append(a, right.items[0]);
            }
        }
    }
    // The groups give an exact capacity before the first map insertion.
    try control.check(.traversal, 0);
    try self.duplicates.ensureTotalCapacity(a, @intCast(self.groups.items.len));
    for (self.groups.items, 0..) |group, k| {
        try control.rows(.traversal, k);
        self.duplicates.putAssumeCapacityNoClobber(group.guid, {});
    }
}

// ---------------------------------------------------------------------------
// Relationship role pairing

pub const RelRole = struct { relating: u16, related: u16 };

/// Relating/related attribute positions of the relationship classes whose
/// roles identify them. Positions agree across IFC2X3, IFC4 and IFC4X3.
pub fn relRole(table: *const ev.TypeTable, t: u16) ?RelRole {
    const ids = table.ids;
    const Entry = struct { id: ?u16, role: RelRole };
    const entries = [_]Entry{
        .{ .id = ids.rel_contained, .role = .{ .relating = 5, .related = 4 } },
        .{ .id = ids.rel_aggregates, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_nests, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_type, .role = .{ .relating = 5, .related = 4 } },
        .{ .id = ids.rel_properties, .role = .{ .relating = 5, .related = 4 } },
        .{ .id = ids.rel_material, .role = .{ .relating = 5, .related = 4 } },
        .{ .id = ids.rel_classification, .role = .{ .relating = 5, .related = 4 } },
        .{ .id = ids.rel_group, .role = .{ .relating = 6, .related = 4 } },
        .{ .id = ids.rel_voids, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_fills, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_boundary, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_ports, .role = .{ .relating = 4, .related = 5 } },
        .{ .id = ids.rel_port_element, .role = .{ .relating = 4, .related = 5 } },
    };
    for (entries) |entry| if (entry.id) |id| if (table.schema.isA(t, id)) return entry.role;
    return null;
}

/// The role key of one relationship row on one side: SHA-256 over class,
/// relating owner evidence and (optionally) the sorted endpoint set. Null
/// when the class has no role or its owner cannot be keyed.
pub fn roleKey(evidence: *ev.Evidence, row: pin.Row, with_members: bool) !?[32]u8 {
    const table = evidence.table;
    const role = relRole(table, row.type_id) orelse return null;
    const borrow = evidence.borrow;
    if (table.is(row.type_id, table.ids.rel_boundary)) {
        var resolver: @import("resolve.zig").Resolver = .{};
        const boundary = @import("boundary.zig");
        const ends = boundary.read(borrow, table, &resolver, row, evidence.duplicates);
        if (ends.space == boundary.missing or (with_members and ends.incomplete())) return null;
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const name = table.typeName(row.type_id);
    h.update(name);
    h.update(&.{ 0, @intCast(role.relating), @intFromBool(with_members) });
    const relating = borrow.attribute(row, role.relating) orelse return null;
    const owner = lazy.scan(relating) orelse return null;
    if (!try keyValue(evidence, &h, owner)) return null;
    if (with_members) {
        const related = borrow.attribute(row, role.related) orelse return null;
        const members = lazy.scan(related) orelse return null;
        var keys: std.ArrayList([32]u8) = .empty;
        defer keys.deinit(evidence.allocator);
        if (members.kind == .list) {
            var elements = lazy.ElementIterator.init(members.inner);
            while (elements.next()) |element| {
                const member = lazy.scan(element) orelse return null;
                var sub = std.crypto.hash.sha2.Sha256.init(.{});
                if (!try keyValue(evidence, &sub, member)) return null;
                try keys.append(evidence.allocator, sub.finalResult());
            }
        } else {
            var sub = std.crypto.hash.sha2.Sha256.init(.{});
            if (!try keyValue(evidence, &sub, members)) return null;
            try keys.append(evidence.allocator, sub.finalResult());
        }
        // This list comes from one relationship record.
        try evidence.work.checkNow(borrow);
        wasm_sort.sortUnstable([32]u8, keys.items, {}, struct {
            fn less(_: void, x: [32]u8, y: [32]u8) bool {
                return std.mem.order(u8, &x, &y) == .lt;
            }
        }.less);
        try evidence.work.checkNow(borrow);
        for (keys.items) |key| h.update(&key);
    }
    return h.finalResult();
}

/// A reference keyed by a valid unique GUID or an anonymous digest.
fn keyValue(evidence: *ev.Evidence, h: *std.crypto.hash.sha2.Sha256, value: lazy.Value) !bool {
    try evidence.work.checkNow(evidence.borrow);
    if (value.kind == .list) {
        // IFC4 property definition sets: key each member in order.
        var elements = lazy.ElementIterator.init(value.inner);
        while (elements.next()) |element| {
            const member = lazy.scan(element) orelse return false;
            if (!try keyValue(evidence, h, member)) return false;
        }
        return true;
    }
    if (value.kind != .ref) return false;
    const row = evidence.borrow.byId(value.ref) orelse return false;
    if (evidence.table.flagsOf(row.type_id).root) {
        const guid = ev.readGuid(evidence.borrow, row);
        if (!guid.valid) return false;
        const key: [22]u8 = guid.text[0..22].*;
        if (evidence.duplicates.contains(key)) return false;
        h.update("G");
        h.update(&key);
        return true;
    }
    const digest = try evidence.referenceDigest(row.slot);
    if (digest.flags.incomplete()) return false;
    h.update("D");
    h.update(&digest.bytes);
    return true;
}

const Keyed = struct {
    key: [32]u8,
    index: u32,
    /// Unpaired and eligible; otherwise a peer that only counts.
    candidate: bool,
    fn less(_: void, x: Keyed, y: Keyed) bool {
        const order = std.mem.order(u8, &x.key, &y.key);
        return if (order == .eq) x.index < y.index else order == .lt;
    }
};

const RoleSide = struct {
    roots: []const Root,
    outcomes: []const Outcome,
    evidence: *ev.Evidence,
    unpaired: [2]Outcome,

    fn candidate(self: RoleSide, i: usize) bool {
        const outcome = self.outcomes[i];
        return outcome == self.unpaired[0] or outcome == self.unpaired[1] or outcome == .invalid;
    }

    fn row(self: RoleSide, i: usize) ?pin.Row {
        const root = self.roots[i];
        if (!self.evidence.table.flagsOf(root.type_id).relationship) return null;
        if (relRole(self.evidence.table, root.type_id) == null) return null;
        return self.evidence.borrow.rowAt(root.slot);
    }
};

/// Role keys of one side for one pass: every unpaired candidate (`owned`
/// holds their owner-only keys, computed once), plus every other
/// relationship whose owner-only key equals a candidate's on either side
/// (`owners`), so uniqueness is judged among all relationships.
fn roleKeys(a: std.mem.Allocator, side: RoleSide, with_members: bool, owned: []const Keyed, owners: *const std.AutoHashMapUnmanaged([32]u8, void), out: *std.ArrayList(Keyed)) !void {
    const control = side.evidence.work.control orelse Control{};
    out.clearRetainingCapacity();
    for (owned, 0..) |c, i| {
        try control.rows(.traversal, i);
        if (!side.candidate(c.index)) continue;
        const key = if (with_members) (try roleKey(side.evidence, side.row(c.index).?, true) orelse continue) else c.key;
        try out.append(a, .{ .key = key, .index = c.index, .candidate = true });
    }
    for (side.roots, 0..) |_, i| {
        try control.rows(.traversal, i);
        if (side.candidate(i)) continue;
        const row = side.row(i) orelse continue;
        const owner = try roleKey(side.evidence, row, false) orelse continue;
        if (!owners.contains(owner)) continue;
        const key = if (with_members) (try roleKey(side.evidence, row, true) orelse continue) else owner;
        try out.append(a, .{ .key = key, .index = @intCast(i), .candidate = false });
    }
    try control.sort(a, .traversal, Keyed, out.items, {}, Keyed.less);
}

/// Pair unpaired relationships by role. A role pairs only when its key is
/// unique among every relationship of each side (paired or not) and both
/// holders are unpaired. Removes the paired indices from the
/// added/removed/unmatched lists and appends `owner_path` pairs; the lists
/// stay consistent when the work allowance runs out part way.
pub fn pairRoles(a: std.mem.Allocator, self: *Join, from_roots: []const Root, to_roots: []const Root, from: *ev.Evidence, to: *ev.Evidence) !void {
    const control = from.work.control orelse Control{};
    const sides = [2]RoleSide{
        .{ .roots = from_roots, .outcomes = self.outcome_from, .evidence = from, .unpaired = .{ .removed, .unmatched } },
        .{ .roots = to_roots, .outcomes = self.outcome_to, .evidence = to, .unpaired = .{ .added, .unmatched } },
    };
    const before = self.pairs.items.len;
    const matched = matchRoles(a, self, sides, control);
    if (matched) |_| {} else |err| {
        // Work-limit results keep the pairs already found. Terminal errors
        // discard the join, so they need no further traversal.
        if (err != error.WorkLimit) return err;
    }
    if (self.pairs.items.len != before) {
        try filter(&self.removed, self.outcome_from, .removed, control);
        try filter(&self.unmatched_from, self.outcome_from, .unmatched, control);
        try filter(&self.invalid_from, self.outcome_from, .invalid, control);
        try filter(&self.added, self.outcome_to, .added, control);
        try filter(&self.unmatched_to, self.outcome_to, .unmatched, control);
        try filter(&self.invalid_to, self.outcome_to, .invalid, control);
    }
    return matched;
}

fn matchRoles(a: std.mem.Allocator, self: *Join, sides: [2]RoleSide, control: Control) !void {
    // The candidates' owner-only keys, once per side.
    var owned: [2]std.ArrayList(Keyed) = .{ .empty, .empty };
    defer for (&owned) |*list| list.deinit(a);
    for (sides, &owned) |side, *list| {
        for (side.roots, 0..) |_, i| {
            try control.rows(.traversal, i);
            if (!side.candidate(i)) continue;
            const row = side.row(i) orelse continue;
            if (try roleKey(side.evidence, row, false)) |owner| try list.append(a, .{ .key = owner, .index = @intCast(i), .candidate = true });
        }
    }
    var left: std.ArrayList(Keyed) = .empty;
    defer left.deinit(a);
    var right: std.ArrayList(Keyed) = .empty;
    defer right.deinit(a);
    var owners: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    defer owners.deinit(a);
    for ([_]bool{ true, false }) |with_members| {
        // Owner-only keys of the current candidates select the peers.
        owners.clearRetainingCapacity();
        for (sides, owned) |side, list| for (list.items, 0..) |c, k| {
            try control.rows(.traversal, k);
            if (side.candidate(c.index)) try owners.put(a, c.key, {});
        };
        if (owners.count() == 0) return;
        try roleKeys(a, sides[0], with_members, owned[0].items, &owners, &left);
        try roleKeys(a, sides[1], with_members, owned[1].items, &owners, &right);
        try mergeRoleKeys(a, self, left.items, right.items, control);
    }
}

fn mergeRoleKeys(a: std.mem.Allocator, self: *Join, left: []const Keyed, right: []const Keyed, control: Control) !void {
    var i: usize = 0;
    var j: usize = 0;
    var steps: usize = 0;
    while (i < left.len and j < right.len) : (steps += 1) {
        try control.rows(.relationship_merge, steps);
        const order = std.mem.order(u8, &left[i].key, &right[j].key);
        if (order == .lt) {
            i += 1;
            continue;
        }
        if (order == .gt) {
            j += 1;
            continue;
        }
        var i_end = i + 1;
        while (i_end < left.len and std.mem.eql(u8, &left[i_end].key, &left[i].key)) : (i_end += 1) try control.rows(.traversal, i_end);
        var j_end = j + 1;
        while (j_end < right.len and std.mem.eql(u8, &right[j_end].key, &right[j].key)) : (j_end += 1) try control.rows(.traversal, j_end);
        if (i_end - i == 1 and j_end - j == 1 and left[i].candidate and right[j].candidate) {
            const l = left[i].index;
            const r = right[j].index;
            self.outcome_from[l] = .paired;
            self.outcome_to[r] = .paired;
            try self.pairs.append(a, .{ .from = l, .to = r, .method = .owner_path });
        }
        i = i_end;
        j = j_end;
    }
}

fn filter(list: *std.ArrayList(u32), outcomes: []const Outcome, keep: Outcome, control: Control) !void {
    var n: usize = 0;
    for (list.items, 0..) |index, i| {
        try control.rows(.traversal, i);
        if (outcomes[index] != keep) continue;
        list.items[n] = index;
        n += 1;
    }
    list.shrinkRetainingCapacity(n);
}
