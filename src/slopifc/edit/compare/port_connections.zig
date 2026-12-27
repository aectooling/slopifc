//! A joint contributes one neighbour to each element's multiset. Port and
//! relationship IDs are local lookup keys only. Resolve both sides before
//! emitting edges so a failed lookup cannot look like a lost neighbour.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const routes = @import("routing.zig");
const missing = routes.dangling;
const Resolver = @import("resolve.zig").Resolver;
const Control = @import("control.zig").Control;
const Owners = std.AutoHashMapUnmanaged(u32, u32);

const Joint = struct {
    owners: [2]u32,
    incomplete: bool,
};

pub const Side = struct {
    evidence: *ev.Evidence,
    roots: []const identity.Root,
    routing: *routes.Routing,
    resolver: Resolver = .{},
    // Keyed by root index for the existing GlobalId / owner-path join.
    joints: std.AutoHashMapUnmanaged(u32, Joint) = .empty,
    // Unpaired, incomplete joints can still stand for a connection on the
    // other side (e.g. regenerated IDs and reversed endpoints).
    uncertain: ev.GuidSet = .empty,
    unknown_both: bool = false,

    fn ownerGuid(self: *const Side, slot: u32) [22]u8 {
        const borrow = self.evidence.borrow;
        return ev.readGuid(borrow, borrow.rowAt(slot).?).text[0..22].*;
    }

    fn endpoint(self: *Side, row: pin.Row, attr: u16) ?pin.Row {
        const raw = self.evidence.borrow.attribute(row, attr) orelse return null;
        const value = lazy.scan(raw) orelse return null;
        if (value.kind != .ref) return null;
        return self.resolver.row(self.evidence.borrow, value.ref);
    }

    fn ownerSlot(self: *Side, row: pin.Row, attr: u16, expected: ?u16) u32 {
        const owner = self.endpoint(row, attr) orelse return missing;
        if (!self.evidence.table.is(owner.type_id, expected)) return missing;
        const guid = ev.readGuid(self.evidence.borrow, owner);
        if (!guid.valid or self.evidence.duplicates.contains(guid.text[0..22].*)) return missing;
        return owner.slot;
    }

    fn claim(self: *Side, owners: *Owners, port: pin.Row, owner: u32) !void {
        const table = self.evidence.table;
        if (!table.is(port.type_id, table.ids.port)) return;
        const entry = try owners.getOrPut(self.evidence.allocator, port.slot);
        // Repeated statements of the same owner agree. Once ambiguous,
        // another claim cannot restore certainty, regardless of row order.
        if (!entry.found_existing) {
            entry.value_ptr.* = owner;
        } else if (entry.value_ptr.* != owner) entry.value_ptr.* = missing;
    }

    fn index(self: *Side, outcomes: []const identity.Outcome) !bool {
        if (!self.routing.has_port_joints) return false;
        const evidence = self.evidence;
        const table = evidence.table;
        const borrow = evidence.borrow;
        const control = evidence.work.control orelse Control{};
        // Only IfcRelConnectsPortToElement narrowed RelatedElement in IFC4.
        const related_element = if (table.schema == .ifc2x3) table.ids.element else table.schema.entityIndex("IFCDISTRIBUTIONELEMENT");
        var owners: Owners = .empty;
        defer owners.deinit(evidence.allocator);
        for (self.roots, 0..) |root, i| {
            try control.rows(.traversal, i);
            if (!table.flagsOf(root.type_id).relationship) continue;
            if (table.is(root.type_id, table.ids.rel_ports)) {
                try evidence.work.charge(1, borrow);
                try self.joints.put(evidence.allocator, @intCast(i), undefined);
            } else if (table.is(root.type_id, table.ids.rel_port_element)) {
                try evidence.work.charge(1, borrow);
                const row = borrow.rowAt(root.slot).?;
                const port = self.endpoint(row, 4) orelse continue;
                try self.claim(&owners, port, self.ownerSlot(row, 5, related_element));
            } else if (table.schema != .ifc2x3 and table.is(root.type_id, table.ids.rel_nests)) {
                // IFC2X3 requires IfcPort.ContainedIn even when one port nests another.
                const row = borrow.rowAt(root.slot).?;
                const members = lazy.scan(borrow.attribute(row, 5) orelse continue) orelse continue;
                if (members.kind != .list) continue;
                const owner = self.ownerSlot(row, 4, table.ids.element);
                var it = lazy.ElementIterator.init(members.inner);
                while (it.next()) |raw| {
                    try evidence.work.charge(1, borrow);
                    const value = lazy.scan(raw) orelse continue;
                    if (value.kind != .ref) continue;
                    const port = self.resolver.row(borrow, value.ref) orelse continue;
                    try self.claim(&owners, port, owner);
                }
            }
        }
        var incomplete = false;
        var it = self.joints.iterator();
        while (it.next()) |entry| {
            try evidence.work.charge(1, borrow);
            const row = borrow.rowAt(self.roots[entry.key_ptr.*].slot).?;
            var joint: Joint = .{ .owners = @splat(missing), .incomplete = false };
            const relating = self.endpoint(row, 4);
            if (relating) |port| joint.owners[0] = owners.get(port.slot) orelse missing;
            if (self.endpoint(row, 5)) |port| {
                // IFC4 NoSelfReference compares port instances. Two different
                // ports on the same element still contribute both directions.
                if (table.schema == .ifc2x3 or relating == null or relating.?.slot != port.slot)
                    joint.owners[1] = owners.get(port.slot) orelse missing;
            }
            joint.incomplete = joint.owners[0] == missing or joint.owners[1] == missing;
            if (joint.incomplete and outcomes[entry.key_ptr.*] != .paired) {
                const known = if (joint.owners[0] == missing) joint.owners[1] else joint.owners[0];
                if (known == missing) {
                    self.unknown_both = true;
                } else try self.uncertain.put(evidence.allocator, self.ownerGuid(known), {});
            }
            incomplete = incomplete or joint.incomplete;
            entry.value_ptr.* = joint;
        }
        return incomplete;
    }

    fn couldMatchGap(self: *const Side, owners: [2]u32, opposite: *const Side) bool {
        if (opposite.unknown_both) return true;
        if (opposite.uncertain.count() == 0) return false;
        for (owners) |owner| if (opposite.uncertain.contains(self.ownerGuid(owner))) return true;
        return false;
    }

    fn emit(self: *Side, a: std.mem.Allocator, outcomes: []const identity.Outcome, opposite: *const Side) !void {
        if (self.joints.count() == 0) return;
        const control = self.evidence.work.control orelse Control{};
        var edges = std.ArrayList(routes.Edge).fromOwnedSlice(self.routing.edges);
        self.routing.edges = &.{};
        defer edges.deinit(a);
        var it = self.joints.iterator();
        while (it.next()) |entry| {
            try control.check(.routing_edge, entry.key_ptr.*);
            const joint = entry.value_ptr.*;
            const incomplete = joint.incomplete or
                (outcomes[entry.key_ptr.*] != .paired and self.couldMatchGap(joint.owners, opposite));
            for (joint.owners, 0..) |owner, i| {
                if (owner == missing) continue;
                try edges.append(a, .{
                    .member = owner,
                    .target = if (incomplete) missing else joint.owners[1 - i],
                    .rel = self.roots[entry.key_ptr.*].slot,
                    .role = .port_connections,
                });
            }
        }
        try control.sort(a, .traversal, routes.Edge, edges.items, {}, routes.Edge.less);
        self.routing.edges = try edges.toOwnedSlice(a);
        self.routing.edge_count = self.routing.edges.len;
    }
};

/// The base self-audit shares one routing. Even a joint with no identifiable
/// element must qualify relationship coverage, so return that gap separately.
pub fn route(a: std.mem.Allocator, join: *const identity.Join, input: [2]Side, audit: bool) !bool {
    var sides = input;
    defer for (&sides) |*side| {
        side.joints.deinit(a);
        side.uncertain.deinit(a);
    };
    const left = try sides[0].index(join.outcome_from);
    const right = !audit and try sides[1].index(join.outcome_to);
    if (!audit and (left or right)) {
        const control = sides[0].evidence.work.control orelse Control{};
        for (join.pairs.items, 0..) |pair, i| {
            try control.rows(.traversal, i);
            const before = sides[0].joints.getPtr(pair.from) orelse continue;
            const after = sides[1].joints.getPtr(pair.to) orelse continue;
            if (before.incomplete or after.incomplete) {
                before.incomplete = true;
                after.incomplete = true;
            }
        }
    }
    try sides[0].emit(a, join.outcome_from, &sides[1]);
    if (!audit) try sides[1].emit(a, join.outcome_to, &sides[0]);
    return left or right;
}
