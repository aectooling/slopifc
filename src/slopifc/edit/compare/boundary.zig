//! IfcRelSpaceBoundary has two scalar endpoints. Only IFC2X3 permits
//! RelatedBuildingElement to be omitted. A bad reference is never omission.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const routing = @import("routing.zig");
const Resolver = @import("resolve.zig").Resolver;
const Control = @import("control.zig").Control;
pub const missing = routing.dangling;

pub const Boundary = struct {
    space: u32 = missing,
    element: u32 = missing,
    omitted: bool = false,

    pub fn incomplete(self: Boundary) bool {
        return self.space == missing or (self.element == missing and !self.omitted);
    }
};

// IfcRelSpaceBoundary.WR1 in IFC2X3, CorrectPhysOrVirt in IFC4 and IFC4X3.
// A null type here means an explicit $ in the STEP record.
fn permitsElement(borrow: *const pin.Borrow, table: *const ev.TypeTable, row: pin.Row, element: ?u16) bool {
    const kind = lazy.scan(borrow.attribute(row, 7) orelse return false) orelse return false;
    if (kind.kind != .enum_) return false;
    if (element == null and !table.schema.attributeOptionalAt(row.type_id, 5)) return false;
    if (std.ascii.eqlIgnoreCase(kind.payload, "NOTDEFINED")) return true;
    if (std.ascii.eqlIgnoreCase(kind.payload, "PHYSICAL"))
        return element != null and !table.is(element.?, table.ids.virtual_element);
    if (std.ascii.eqlIgnoreCase(kind.payload, "VIRTUAL"))
        return element == null or table.is(element.?, table.ids.virtual_element) or
            (table.schema != .ifc2x3 and table.is(element.?, table.ids.opening_element));
    return false;
}

pub fn read(borrow: *const pin.Borrow, table: *const ev.TypeTable, resolver: *Resolver, row: pin.Row, duplicates: ?*const ev.GuidSet) Boundary {
    var ends: Boundary = .{};
    for ([_]u16{ 4, 5 }) |attr| {
        const value = lazy.scan(borrow.attribute(row, attr) orelse continue) orelse continue;
        if (attr == 5 and value.kind == .omitted) {
            ends.omitted = permitsElement(borrow, table, row, null);
            continue;
        }
        if (value.kind != .ref) continue;
        const endpoint = resolver.row(borrow, value.ref) orelse continue;
        const valid = if (attr == 4)
            table.is(endpoint.type_id, table.ids.space) or table.is(endpoint.type_id, table.ids.external_spatial_element)
        else
            table.is(endpoint.type_id, table.ids.element) and permitsElement(borrow, table, row, endpoint.type_id);
        if (!valid) continue;
        const guid = ev.readGuid(borrow, endpoint);
        if (!guid.valid or (duplicates != null and duplicates.?.contains(guid.text[0..22].*))) continue;
        if (attr == 4) ends.space = endpoint.slot else ends.element = endpoint.slot;
    }
    return ends;
}

pub const Side = struct {
    evidence: *ev.Evidence,
    roots: []const identity.Root,
    routes: *routing.Routing,
    resolver: Resolver = .{},
    uncertain: std.AutoHashMapUnmanaged(u32, void) = .empty,
    unpaired: ev.GuidSet = .empty,
    unknown_both: bool = false,

    fn endpoints(self: *Side, root: identity.Root) !?Boundary {
        const e = self.evidence;
        if (!e.table.is(root.type_id, e.table.ids.rel_boundary)) return null;
        try e.work.charge(1, e.borrow);
        return read(e.borrow, e.table, &self.resolver, e.borrow.rowAt(root.slot).?, e.duplicates);
    }

    fn guid(self: *const Side, slot: u32) [22]u8 {
        const borrow = self.evidence.borrow;
        return ev.readGuid(borrow, borrow.rowAt(slot).?).text[0..22].*;
    }
};

/// An incomplete endpoint on one side makes the other side's apparent
/// loss or gain unprovable. Only take this extra pass for malformed data.
pub fn qualify(a: std.mem.Allocator, join: *const identity.Join, input: [2]Side) !void {
    var sides = input;
    defer for (&sides) |*side| {
        side.uncertain.deinit(a);
        side.unpaired.deinit(a);
    };
    const control = sides[0].evidence.work.control orelse Control{};
    for (join.pairs.items, 0..) |pair, i| {
        try control.rows(.traversal, i);
        const l = sides[0].roots[pair.from];
        const r = sides[1].roots[pair.to];
        const before = try sides[0].endpoints(l) orelse continue;
        const after = try sides[1].endpoints(r) orelse continue;
        if (before.incomplete()) try sides[1].uncertain.put(a, r.slot, {});
        if (after.incomplete()) try sides[0].uncertain.put(a, l.slot, {});
    }
    // A repair with a new relationship ID may have no role match. Index
    // the one known endpoint, if any, to qualify plausible counterparts.
    const outcomes = [2][]const identity.Outcome{ join.outcome_from, join.outcome_to };
    for (&sides, outcomes) |*side, states| {
        if (!side.routes.boundary_gap) continue;
        for (side.roots, states, 0..) |root, state, i| {
            try control.rows(.traversal, i);
            if (state == .paired) continue;
            const ends = try side.endpoints(root) orelse continue;
            if (!ends.incomplete() or ends.omitted) continue;
            const known = if (ends.space == missing) ends.element else ends.space;
            if (known == missing) {
                side.unknown_both = true;
            } else try side.unpaired.put(a, side.guid(known), {});
        }
    }
    for (&sides, outcomes, 0..) |*side, states, index| {
        const other = &sides[1 - index];
        if (other.unknown_both or other.unpaired.count() != 0) {
            for (side.roots, states, 0..) |root, state, i| {
                try control.rows(.traversal, i);
                if (state == .paired) continue;
                const ends = try side.endpoints(root) orelse continue;
                if (ends.incomplete() or ends.omitted) continue;
                if (other.unknown_both or other.unpaired.contains(side.guid(ends.space)) or other.unpaired.contains(side.guid(ends.element)))
                    try side.uncertain.put(a, root.slot, {});
            }
        }
        if (side.uncertain.count() == 0) continue;
        for (side.routes.edges, 0..) |*edge, i| {
            try control.rows(.traversal, i);
            if (side.uncertain.contains(edge.rel)) edge.target = missing;
        }
        try control.sort(a, .traversal, routing.Edge, side.routes.edges, {}, routing.Edge.less);
    }
}
