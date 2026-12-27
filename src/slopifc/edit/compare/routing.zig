//! Compare v1 relationship routing and effective properties (C1a).
//!
//! One compact routing index per side lists, for each product or type, the
//! relationship roles that reach it (containment, aggregation, nesting, type,
//! material, classification, group, openings, fillings, boundaries, connected elements and property
//! definitions). It is built from the root table, never by a second
//! all-edge index. Membership roles are compared from the member's side, so
//! a regenerated relationship GUID with identical roles and members
//! contributes zero product membership changes.
const std = @import("std");
const Control = @import("control.zig").Control;
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const units = @import("units.zig");
const types = @import("types.zig");
const Resolver = @import("resolve.zig").Resolver;
const boundary = @import("boundary.zig");

test {
    _ = @import("membership_test.zig");
}

pub const Role = enum(u8) {
    storey,
    aggregate,
    nest,
    type,
    material,
    classification,
    group,
    openings,
    voids,
    fills,
    properties,
    boundary_elements,
    bounded_spaces,
    port_connections,

    /// Canonical role key (the stable field key of a membership).
    pub fn key(self: Role) []const u8 {
        return switch (self) {
            .storey => "Storey",
            .aggregate => "Aggregate",
            .nest => "Nest",
            .type => "Type",
            .material => "Material",
            .classification => "Classification",
            .group => "Group",
            .openings => "Openings",
            .voids => "Voids",
            .fills => "Fills",
            .properties => "Properties",
            .boundary_elements => "BoundaryElements",
            .bounded_spaces => "BoundedSpaces",
            .port_connections => "PortConnections",
        };
    }
};

pub const Edge = struct {
    member: u32,
    target: u32,
    rel: u32,
    role: Role,

    pub fn less(_: void, x: Edge, y: Edge) bool {
        if (x.member != y.member) return x.member < y.member;
        if (x.role != y.role) return @backingInt(x.role) < @backingInt(y.role);
        if (x.target != y.target) return x.target < y.target;
        return x.rel < y.rel;
    }
};

pub const dangling: u32 = std.math.maxInt(u32);

pub const Routing = struct {
    edges: []Edge = &.{},
    base: ?*const Routing = null,
    members: std.AutoHashMapUnmanaged(u32, []const Edge) = .empty,
    edge_count: usize = 0,
    has_port_joints: bool = false,
    boundary_gap: bool = false,

    pub fn deinit(self: *Routing, a: std.mem.Allocator) void {
        var patches = self.members.valueIterator();
        while (patches.next()) |edges| a.free(edges.*);
        self.members.deinit(a);
        a.free(self.edges);
        self.* = undefined;
    }

    pub fn bytes(self: *const Routing) u64 {
        return self.edges.len * @sizeOf(Edge);
    }

    /// Edges of `member`, sorted by role then target slot.
    pub fn of(self: *const Routing, member: u32) []const Edge {
        if (self.base) |base| return self.members.get(member) orelse base.of(member);
        var lo: usize = 0;
        var hi = self.edges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.edges[mid].member < member) lo = mid + 1 else hi = mid;
        }
        const start = lo;
        hi = self.edges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.edges[mid].member <= member) lo = mid + 1 else hi = mid;
        }
        return self.edges[start..lo];
    }

    /// Replace just the member lists reached by rebuilt relationships.
    pub fn patch(a: std.mem.Allocator, base: *const Routing, old: *const Routing, new: *const Routing, affected: *const std.AutoHashMapUnmanaged(u32, void), control: Control) !Routing {
        var result: Routing = .{ .base = base, .edge_count = base.edge_count };
        errdefer result.deinit(a);
        for ([_]*const Routing{ old, new }) |changes| for (changes.edges, 0..) |edge, i| {
            try control.rows(.traversal, i);
            if (result.members.contains(edge.member)) continue;
            var edges: std.ArrayList(Edge) = .empty;
            defer edges.deinit(a);
            const originals = base.of(edge.member);
            for (originals, 0..) |original, j| {
                try control.rows(.traversal, j);
                if (!affected.contains(original.rel)) try edges.append(a, original);
            }
            try edges.appendSlice(a, new.of(edge.member));
            try control.sort(a, .traversal, Edge, edges.items, {}, Edge.less);
            result.edge_count = result.edge_count - originals.len + edges.items.len;
            try result.members.ensureUnusedCapacity(a, 1);
            result.members.putAssumeCapacityNoClobber(edge.member, try edges.toOwnedSlice(a));
        };
        return result;
    }
};

pub const Spec = struct { role_member: Role, member_attr: u16, target_attr: u16, inverse: ?Role = null };

pub fn spec(table: *const ev.TypeTable, t: u16) ?Spec {
    const ids = table.ids;
    const Entry = struct { id: ?u16, spec: Spec };
    const entries = [_]Entry{
        .{ .id = ids.rel_contained, .spec = .{ .role_member = .storey, .member_attr = 4, .target_attr = 5 } },
        .{ .id = ids.rel_aggregates, .spec = .{ .role_member = .aggregate, .member_attr = 5, .target_attr = 4 } },
        .{ .id = ids.rel_nests, .spec = .{ .role_member = .nest, .member_attr = 5, .target_attr = 4 } },
        .{ .id = ids.rel_type, .spec = .{ .role_member = .type, .member_attr = 4, .target_attr = 5 } },
        .{ .id = ids.rel_properties, .spec = .{ .role_member = .properties, .member_attr = 4, .target_attr = 5 } },
        .{ .id = ids.rel_material, .spec = .{ .role_member = .material, .member_attr = 4, .target_attr = 5 } },
        .{ .id = ids.rel_classification, .spec = .{ .role_member = .classification, .member_attr = 4, .target_attr = 5 } },
        .{ .id = ids.rel_group, .spec = .{ .role_member = .group, .member_attr = 4, .target_attr = 6 } },
        .{ .id = ids.rel_voids, .spec = .{ .role_member = .voids, .member_attr = 5, .target_attr = 4, .inverse = .openings } },
        .{ .id = ids.rel_fills, .spec = .{ .role_member = .fills, .member_attr = 5, .target_attr = 4 } },
        .{ .id = ids.rel_boundary, .spec = .{ .role_member = .boundary_elements, .member_attr = 4, .target_attr = 5, .inverse = .bounded_spaces } },
    };
    for (entries) |entry| if (entry.id) |id| if (table.schema.isA(t, id)) return entry.spec;
    return null;
}

fn refsOf(borrow: *const pin.Borrow, resolver: *Resolver, row: pin.Row, index: u16, out: *std.ArrayList(u32), a: std.mem.Allocator, control: Control) !void {
    out.clearRetainingCapacity();
    const raw = borrow.attribute(row, index) orelse return;
    const value = lazy.scan(raw) orelse return;
    if (value.kind == .ref) {
        try out.append(a, if (resolver.row(borrow, value.ref)) |r| r.slot else dangling);
        return;
    }
    if (value.kind != .list) return;
    var elements = lazy.ElementIterator.init(value.inner);
    var i: usize = 0;
    while (elements.next()) |element| : (i += 1) {
        try control.rows(.traversal, i);
        const member = lazy.scan(element) orelse continue;
        if (member.kind != .ref) continue;
        try out.append(a, if (resolver.row(borrow, member.ref)) |r| r.slot else dangling);
    }
}

/// True when `row`'s attribute `index` references any slot present in `want_slots`.
pub fn attributeHitsAnySlot(borrow: *const pin.Borrow, row: pin.Row, index: u16, want_slots: *const std.AutoHashMapUnmanaged(u32, void), control: Control) !bool {
    const raw = borrow.attribute(row, index) orelse return false;
    const value = lazy.scan(raw) orelse return false;
    var resolver: Resolver = .{};
    if (value.kind == .ref) {
        const r = resolver.row(borrow, value.ref) orelse return false;
        return want_slots.contains(r.slot);
    }
    if (value.kind != .list) return false;
    var elements = lazy.ElementIterator.init(value.inner);
    var i: usize = 0;
    while (elements.next()) |element| : (i += 1) {
        try control.rows(.traversal, i);
        const member = lazy.scan(element) orelse continue;
        if (member.kind != .ref) continue;
        if (resolver.row(borrow, member.ref)) |r| if (want_slots.contains(r.slot)) return true;
    }
    return false;
}

/// True when `row`'s attribute `index` references `want_slot`.
pub fn attributeHasSlot(borrow: *const pin.Borrow, row: pin.Row, index: u16, want_slot: u32, control: Control) !bool {
    const raw = borrow.attribute(row, index) orelse return false;
    const value = lazy.scan(raw) orelse return false;
    var resolver: Resolver = .{};
    if (value.kind == .ref) {
        const r = resolver.row(borrow, value.ref) orelse return false;
        return r.slot == want_slot;
    }
    if (value.kind != .list) return false;
    var elements = lazy.ElementIterator.init(value.inner);
    var i: usize = 0;
    while (elements.next()) |element| : (i += 1) {
        try control.rows(.traversal, i);
        const member = lazy.scan(element) orelse continue;
        if (member.kind != .ref) continue;
        if (resolver.row(borrow, member.ref)) |r| if (r.slot == want_slot) return true;
    }
    return false;
}

/// Append all referenced slots from `row`'s attribute `index` (ignoring dangling).
pub fn appendRefSlots(borrow: *const pin.Borrow, row: pin.Row, index: u16, out: *std.ArrayList(u32), a: std.mem.Allocator, control: Control) !void {
    const raw = borrow.attribute(row, index) orelse return;
    const value = lazy.scan(raw) orelse return;
    var resolver: Resolver = .{};
    if (value.kind == .ref) {
        if (resolver.row(borrow, value.ref)) |r| try out.append(a, r.slot);
        return;
    }
    if (value.kind != .list) return;
    var elements = lazy.ElementIterator.init(value.inner);
    var i: usize = 0;
    while (elements.next()) |element| : (i += 1) {
        try control.rows(.traversal, i);
        const member = lazy.scan(element) orelse continue;
        if (member.kind != .ref) continue;
        if (resolver.row(borrow, member.ref)) |r| try out.append(a, r.slot);
    }
}

fn appendBoundary(a: std.mem.Allocator, edges: *std.ArrayList(Edge), rel: u32, ends: boundary.Boundary, gap: *bool) !void {
    gap.* = gap.* or ends.incomplete();
    if (ends.omitted) return;
    if (ends.space != dangling) try edges.append(a, .{ .member = ends.space, .target = ends.element, .rel = rel, .role = .boundary_elements });
    if (ends.element != dangling) try edges.append(a, .{ .member = ends.element, .target = ends.space, .rel = rel, .role = .bounded_spaces });
}

pub fn build(a: std.mem.Allocator, evidence: *ev.Evidence, roots: []const identity.Root) !Routing {
    const borrow = evidence.borrow;
    const control = evidence.work.control orelse Control{};
    var edges: std.ArrayList(Edge) = .empty;
    errdefer edges.deinit(a);
    var members: std.ArrayList(u32) = .empty;
    defer members.deinit(a);
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(a);
    var resolver: Resolver = .{};
    var has_port_joints = false;
    var boundary_gap = false;
    for (roots, 0..) |root, i| {
        try control.rows(.traversal, i);
        if (!evidence.table.flagsOf(root.type_id).relationship) continue;
        if (evidence.table.is(root.type_id, evidence.table.ids.rel_ports)) has_port_joints = true;
        const s = spec(evidence.table, root.type_id) orelse continue;
        try evidence.work.charge(1, borrow);
        const row = borrow.rowAt(root.slot) orelse continue;
        if (s.role_member == .boundary_elements) {
            const ends = boundary.read(borrow, evidence.table, &resolver, row, evidence.duplicates);
            try appendBoundary(a, &edges, row.slot, ends, &boundary_gap);
            continue;
        }
        try refsOf(borrow, &resolver, row, s.member_attr, &members, a, control);
        try refsOf(borrow, &resolver, row, s.target_attr, &targets, a, control);
        for (members.items, 0..) |member, j| {
            try control.rows(.traversal, j);
            if (member == dangling) continue;
            for (targets.items, 0..) |target, k| {
                try control.rows(.traversal, k);
                try edges.append(a, .{ .member = member, .target = target, .rel = row.slot, .role = s.role_member });
            }
        }
        if (s.inverse) |inverse| for (targets.items, 0..) |target, j| {
            try control.rows(.traversal, j);
            if (target == dangling) continue;
            for (members.items, 0..) |member, k| {
                try control.rows(.traversal, k);
                try edges.append(a, .{ .member = target, .target = member, .rel = row.slot, .role = inverse });
            }
        };
    }
    const slice = try edges.toOwnedSlice(a);
    errdefer a.free(slice);
    try control.sort(a, .traversal, Edge, slice, {}, Edge.less);
    return .{ .edges = slice, .edge_count = slice.len, .has_port_joints = has_port_joints, .boundary_gap = boundary_gap };
}

/// Build base routing directly from a list of relationship slots (no `Evidence` or work charge).
pub fn buildFromSlots(a: std.mem.Allocator, borrow: *const pin.Borrow, table: *const ev.TypeTable, rel_slots: []const u32, control: Control) !Routing {
    var edges: std.ArrayList(Edge) = .empty;
    errdefer edges.deinit(a);
    var members: std.ArrayList(u32) = .empty;
    defer members.deinit(a);
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(a);
    var resolver: Resolver = .{};
    var boundary_gap = false;
    for (rel_slots, 0..) |slot, i| {
        try control.rows(.traversal, i);
        const row = borrow.rowAt(slot) orelse continue;
        const s = spec(table, row.type_id) orelse continue;
        if (s.role_member == .boundary_elements) {
            const ends = boundary.read(borrow, table, &resolver, row, null);
            try appendBoundary(a, &edges, row.slot, ends, &boundary_gap);
            continue;
        }
        try refsOf(borrow, &resolver, row, s.member_attr, &members, a, control);
        try refsOf(borrow, &resolver, row, s.target_attr, &targets, a, control);
        for (members.items, 0..) |member, j| {
            try control.rows(.traversal, j);
            if (member == dangling) continue;
            for (targets.items, 0..) |target, k| {
                try control.rows(.traversal, k);
                try edges.append(a, .{ .member = member, .target = target, .rel = row.slot, .role = s.role_member });
            }
        }
        if (s.inverse) |inverse| for (targets.items, 0..) |target, j| {
            try control.rows(.traversal, j);
            if (target == dangling) continue;
            for (members.items, 0..) |member, k| {
                try control.rows(.traversal, k);
                try edges.append(a, .{ .member = target, .target = member, .rel = row.slot, .role = inverse });
            }
        };
    }
    const slice = try edges.toOwnedSlice(a);
    errdefer a.free(slice);
    try control.sort(a, .traversal, Edge, slice, {}, Edge.less);
    return .{ .edges = slice, .edge_count = slice.len, .boundary_gap = boundary_gap };
}

// ---------------------------------------------------------------------------
// Membership keys

pub const KeyState = enum(u8) { ok, incomplete };

/// One opposite endpoint of a membership: a GUID or an anonymous digest.
pub const MemberKey = struct {
    bytes: [32]u8,
    /// `G`: bytes[0..22] is the GUID. `D`: SHA-256 digest. `X`: unresolved.
    tag: u8,
    target: u32,
    /// Why an `X` key proves nothing.
    reason: types.Reason = .incomplete_reference,

    pub fn less(_: void, x: MemberKey, y: MemberKey) bool {
        if (x.tag != y.tag) return x.tag < y.tag;
        return std.mem.order(u8, &x.bytes, &y.bytes) == .lt;
    }
    pub fn eql(x: MemberKey, y: MemberKey) bool {
        return x.tag == y.tag and std.mem.eql(u8, &x.bytes, &y.bytes);
    }
};

pub fn memberKey(evidence: *ev.Evidence, target: u32) !MemberKey {
    var out: MemberKey = .{ .bytes = @splat(0), .tag = 'X', .target = target };
    if (target == dangling) return out;
    const row = evidence.borrow.rowAt(target) orelse return out;
    if (evidence.table.flagsOf(row.type_id).root) {
        const guid = ev.readGuid(evidence.borrow, row);
        if (!guid.valid) return out;
        const key: [22]u8 = guid.text[0..22].*;
        if (evidence.duplicates.contains(key)) return out;
        @memcpy(out.bytes[0..22], &key);
        out.tag = 'G';
        return out;
    }
    const digest = try evidence.referenceDigest(target);
    if (digest.flags.incomplete()) {
        if (!(digest.flags.duplicate_ref or digest.flags.invalid_ref or digest.flags.dangling)) out.reason = .over_budget;
        return out;
    }
    out.bytes = digest.bytes;
    out.tag = 'D';
    return out;
}

// ---------------------------------------------------------------------------
// Effective properties

pub const Source = enum(u8) { direct, inherited };
pub const FieldKind = enum(u8) { property, quantity };

pub const Field = struct {
    /// `Set.Property` or `Set.Complex.Member`; separators are literal.
    key: []const u8,
    set: []const u8,
    path: []const []const u8,
    kind: FieldKind,
    source: Source,
    set_row: u32,
    row: u32,
    /// The value attribute (single values and quantities) or none16.
    value_attr: u16,
    unit_attr: u16,
    /// The unit type the value depends on, or empty.
    unit_type: []const u8,
    digest: [32]u8,
    simple: bool,
    ambiguous: bool = false,
    /// The value's evidence is incomplete: an equal digest proves nothing.
    incomplete: bool = false,

    fn less(_: void, x: Field, y: Field) bool {
        const order = std.mem.order(u8, x.key, y.key);
        if (order != .eq) return order == .lt;
        if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
        if (x.source != y.source) return @backingInt(x.source) < @backingInt(y.source);
        return x.row < y.row;
    }
};

/// The unit type implied by a quantity class, e.g. `IFCQUANTITYLENGTH`.
fn quantityUnitType(name: []const u8) []const u8 {
    const Map = struct { suffix: []const u8, unit: []const u8 };
    const map = [_]Map{
        .{ .suffix = "LENGTH", .unit = "LENGTHUNIT" }, .{ .suffix = "AREA", .unit = "AREAUNIT" },
        .{ .suffix = "VOLUME", .unit = "VOLUMEUNIT" }, .{ .suffix = "WEIGHT", .unit = "MASSUNIT" },
        .{ .suffix = "TIME", .unit = "TIMEUNIT" },
    };
    for (map) |entry| if (std.mem.endsWith(u8, name, entry.suffix)) return entry.unit;
    return "";
}

pub const Collector = struct {
    evidence: *ev.Evidence,
    routing: *const Routing,
    arena: std.mem.Allocator,
    fields: std.ArrayList(Field) = .empty,
    path: std.ArrayList([]const u8) = .empty,
    unit_buffer: [64]u8 = undefined,

    fn text(self: *Collector, row: pin.Row, index: u16) ![]const u8 {
        const raw = self.evidence.borrow.attribute(row, index) orelse return "";
        const value = lazy.scan(raw) orelse return "";
        if (value.kind != .string) return "";
        const out = try self.arena.alloc(u8, value.payload.len);
        return lazy.decodeString(value.payload, out);
    }

    fn listAt(self: *Collector, row: pin.Row, index: u16, out: *std.ArrayList(pin.Row)) !void {
        out.clearRetainingCapacity();
        const borrow = self.evidence.borrow;
        const raw = borrow.attribute(row, index) orelse return;
        const value = lazy.scan(raw) orelse return;
        if (value.kind == .ref) {
            if (borrow.byId(value.ref)) |r| try out.append(self.arena, r);
            return;
        }
        if (value.kind != .list) return;
        var elements = lazy.ElementIterator.init(value.inner);
        while (elements.next()) |element| {
            try self.evidence.work.checkNow(borrow);
            const member = lazy.scan(element) orelse continue;
            if (member.kind != .ref) continue;
            if (borrow.byId(member.ref)) |r| try out.append(self.arena, r);
        }
    }

    /// Effective properties of one product (or type) slot, sorted by key.
    pub fn collect(self: *Collector, slot: u32) ![]Field {
        self.fields.clearRetainingCapacity();
        const borrow = self.evidence.borrow;
        const control = self.evidence.work.control orelse Control{};
        var sets: std.ArrayList(pin.Row) = .empty;
        var types_seen: u32 = 0;
        for (self.routing.of(slot), 0..) |edge, i| {
            try control.check(.traversal, i);
            switch (edge.role) {
                .properties => if (borrow.rowAt(edge.target)) |set| try self.addSet(set, .direct),
                .type => types_seen += 1,
                else => {},
            }
        }
        const row = borrow.rowAt(slot) orelse return self.fields.items;
        // A type object's own sets, or the single assigned type's sets.
        if (self.evidence.table.flagsOf(row.type_id).type_object) {
            try self.listAt(row, 5, &sets);
            for (sets.items) |set| try self.addSet(set, .direct);
        } else if (types_seen == 1) {
            for (self.routing.of(slot), 0..) |edge, i| {
                try control.check(.traversal, i);
                if (edge.role != .type) continue;
                const type_row = borrow.rowAt(edge.target) orelse continue;
                if (!self.evidence.table.flagsOf(type_row.type_id).type_object) continue;
                try self.listAt(type_row, 5, &sets);
                for (sets.items) |set| try self.addSet(set, .inherited);
            }
        }
        const items = self.fields.items;
        try control.sort(self.arena, .traversal, Field, items, {}, Field.less);
        // Duplicates within one source are ambiguous; a direct value
        // overrides an inherited one with the same key.
        var out: usize = 0;
        var i: usize = 0;
        while (i < items.len) {
            try control.check(.traversal, i);
            var j = i + 1;
            while (j < items.len and std.mem.eql(u8, items[j].key, items[i].key) and items[j].kind == items[i].kind) : (j += 1) {
                try control.rows(.traversal, j);
            }
            var direct: usize = 0;
            var inherited: usize = 0;
            for (items[i..j], i..) |f, k| {
                try control.rows(.traversal, k);
                if (f.source == .direct) direct += 1 else inherited += 1;
            }
            const keep_source: Source = if (direct != 0) .direct else .inherited;
            const ambiguous = (if (keep_source == .direct) direct else inherited) > 1;
            for (items[i..j], i..) |f, k| {
                try control.rows(.traversal, k);
                if (f.source != keep_source) continue;
                var copy = f;
                copy.ambiguous = ambiguous;
                items[out] = copy;
                out += 1;
            }
            i = j;
        }
        return items[0..out];
    }

    fn addSet(self: *Collector, set: pin.Row, source: Source) !void {
        try self.evidence.work.checkNow(self.evidence.borrow);
        const table = self.evidence.table;
        const f = table.flagsOf(set.type_id);
        const name = try self.text(set, 2);
        var members: std.ArrayList(pin.Row) = .empty;
        if (f.property_set) {
            try self.listAt(set, 4, &members);
            for (members.items) |member| try self.addProperty(name, set, member, source, .property);
        } else if (f.element_quantity) {
            try self.listAt(set, 5, &members);
            for (members.items) |member| try self.addProperty(name, set, member, source, .quantity);
        } else if (f.pset_definition) {
            // Predefined property sets: each own attribute is a property.
            const count = table.of(set.type_id).attribute_count;
            var index: u16 = 4;
            while (index < count) : (index += 1) {
                const attribute = table.schema.attributeNameAt(set.type_id, index) orelse continue;
                const digest = try self.evidence.attributeDigest(set, index);
                const path = try self.arena.dupe([]const u8, &.{attribute});
                try self.fields.append(self.arena, .{
                    .key = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ name, attribute }),
                    .set = name,
                    .path = path,
                    .kind = .property,
                    .source = source,
                    .set_row = set.slot,
                    .row = set.slot,
                    .value_attr = index,
                    .unit_attr = ev.none16,
                    .unit_type = "",
                    .digest = digest.bytes,
                    .simple = false,
                    .incomplete = digest.flags.incomplete(),
                });
            }
        }
    }

    fn addProperty(self: *Collector, set_name: []const u8, set: pin.Row, row: pin.Row, source: Source, kind: FieldKind) anyerror!void {
        try self.evidence.work.charge(1, self.evidence.borrow);
        const table = self.evidence.table;
        const f = table.flagsOf(row.type_id);
        const name = try self.text(row, 0);
        try self.path.append(self.arena, name);
        defer _ = self.path.pop();
        if (f.complex_property or f.complex_quantity) {
            var members: std.ArrayList(pin.Row) = .empty;
            try self.listAt(row, if (f.complex_property) 3 else 2, &members);
            for (members.items) |member| try self.addProperty(set_name, set, member, source, kind);
            return;
        }
        var key: std.ArrayList(u8) = .empty;
        try key.appendSlice(self.arena, set_name);
        for (self.path.items) |part| {
            try key.append(self.arena, '.');
            try key.appendSlice(self.arena, part);
        }
        var value_attr: u16 = ev.none16;
        var unit_attr: u16 = ev.none16;
        var unit_type: []const u8 = "";
        var digest: [32]u8 = undefined;
        var incomplete = false;
        if (f.single_value) {
            value_attr = 2;
            unit_attr = 3;
            const d = try self.evidence.attributeDigest(row, 2);
            digest = d.bytes;
            incomplete = d.flags.incomplete();
            if (self.evidence.borrow.attribute(row, 2)) |raw| if (lazy.scan(raw)) |value| if (value.kind == .typed) {
                if (units.measureUnitType(&self.unit_buffer, value.payload)) |unit| unit_type = try self.arena.dupe(u8, unit);
            };
        } else if (f.quantity) {
            value_attr = 3;
            unit_attr = 2;
            unit_type = quantityUnitType(table.typeName(row.type_id));
            const d = try self.evidence.attributeDigest(row, 3);
            digest = d.bytes;
            incomplete = d.flags.incomplete();
        } else {
            // Other property kinds: everything after Name/Description.
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            h.update(table.typeName(row.type_id));
            const count = self.evidence.borrow.attributeCount(row);
            var index: u16 = 2;
            while (index < count) : (index += 1) {
                const d = try self.evidence.attributeDigest(row, index);
                h.update(&d.bytes);
                incomplete = incomplete or d.flags.incomplete();
            }
            digest = h.finalResult();
            value_attr = if (count > 2) 2 else ev.none16;
        }
        try self.fields.append(self.arena, .{
            .key = try key.toOwnedSlice(self.arena),
            .set = set_name,
            .path = try self.arena.dupe([]const u8, self.path.items),
            .kind = kind,
            .source = source,
            .set_row = set.slot,
            .row = row.slot,
            .value_attr = value_attr,
            .unit_attr = unit_attr,
            .unit_type = unit_type,
            .digest = digest,
            .simple = f.single_value and self.path.items.len == 1,
            .incomplete = incomplete,
        });
    }
};

pub const Signature = struct {
    bytes: [32]u8,
    /// Some contributing evidence is incomplete: equal signatures prove nothing.
    incomplete: bool,

    pub fn proves(self: Signature, other: Signature) bool {
        return !self.incomplete and !other.incomplete and std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// Digest of everything a product's effective properties derive from: its
/// direct sets, its type and the type's sets (each by full root evidence).
pub fn signature(evidence: *ev.Evidence, routing: *const Routing, slot: u32) !Signature {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var incomplete = false;
    const borrow = evidence.borrow;
    const control = evidence.work.control orelse Control{};
    var keys: std.ArrayList([33]u8) = .empty;
    defer keys.deinit(evidence.allocator);
    for (routing.of(slot), 0..) |edge, i| {
        try control.check(.routing_edge, i);
        if (edge.role != .properties and edge.role != .type) continue;
        const target = borrow.rowAt(edge.target) orelse {
            try keys.append(evidence.allocator, @splat(0xff));
            incomplete = true;
            continue;
        };
        var key: [33]u8 = undefined;
        key[0] = @backingInt(edge.role);
        const digest = try evidence.rootDigest(target, .attributes, null);
        key[1..33].* = digest.bytes;
        incomplete = incomplete or digest.flags.incomplete();
        try keys.append(evidence.allocator, key);
        if (edge.role == .type) try typeSets(evidence, target, &keys, &incomplete);
    }
    if (borrow.rowAt(slot)) |r| if (evidence.table.flagsOf(r.type_id).type_object) try typeSets(evidence, r, &keys, &incomplete);
    try control.sort(evidence.allocator, .traversal, [33]u8, keys.items, {}, struct {
        fn less(_: void, x: [33]u8, y: [33]u8) bool {
            return std.mem.order(u8, &x, &y) == .lt;
        }
    }.less);
    for (keys.items, 0..) |key, i| {
        try control.rows(.traversal, i);
        h.update(&key);
    }
    return .{ .bytes = h.finalResult(), .incomplete = incomplete };
}

/// The full evidence of a type object's `HasPropertySets` members.
fn typeSets(evidence: *ev.Evidence, type_row: pin.Row, keys: *std.ArrayList([33]u8), incomplete: *bool) !void {
    if (!evidence.table.flagsOf(type_row.type_id).type_object) return;
    const borrow = evidence.borrow;
    const raw = borrow.attribute(type_row, 5) orelse return;
    const value = lazy.scan(raw) orelse return;
    if (value.kind != .list) return;
    var elements = lazy.ElementIterator.init(value.inner);
    while (elements.next()) |element| {
        try evidence.work.checkNow(borrow);
        const member = lazy.scan(element) orelse continue;
        if (member.kind != .ref) continue;
        var key: [33]u8 = @splat(0xfe);
        if (borrow.byId(member.ref)) |set| {
            const digest = try evidence.rootDigest(set, .attributes, null);
            key[1..33].* = digest.bytes;
            incomplete.* = incomplete.* or digest.flags.incomplete();
        } else incomplete.* = true;
        key[0] = 0xfd;
        try keys.append(evidence.allocator, key);
    }
}
