//! BIM v1 move_to_storey (26). Payload [refs, storey ref, keep, binary].
//! Omit keep with the omitted value for place, or pass place/height as an enum.
//! Supply 16 bytes for a new containment GlobalId when splitting a set.
//! The result [refs] echoes the requested roots in order, excluding dependents.
//! move_elements (27) takes [refs, [dx, dy, dz]] and returns
//! [refs, [[removed relation, moved element, outside element], ...]].
const std = @import("std");
const c = @import("bim_common.zig");
const ctx = @import("authoring_context.zig");
const Graph = ctx.Graph;
const ref = ctx.ref;
const deps = c.deps;
const containment = "IFCRELCONTAINEDINSPATIALSTRUCTURE";

pub const Input = struct {
    ids: []const u64,
    storey_id: u64,
    keep: enum { place, height } = .place,
    random_bytes: []const u8,
};
pub const Result = struct { ids: []const u64 };

const Member = struct {
    id: u64,
    owner: ?usize = null,
    via: u64 = 0,
    storey: u64 = 0,
    root_parent: u64 = 0,
    at: u64 = 0,
    frame: ctx.Transform = .{},
    reuse_axis: bool = false,
    fork: bool = true,
};
const Selection = struct {
    members: std.ArrayList(Member) = .empty,
    index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    relations: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    joins: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,

    fn add(self: *Selection, g: *const Graph, m: Member, comptime command: []const u8) !void {
        const entry = try self.index.getOrPut(g.a, m.id);
        if (entry.found_existing) {
            if (m.owner != null) return error.AmbiguousParent;
            return refuse(g, m.id, error.InvalidColumns, command ++ ".ids must be distinct");
        }
        entry.value_ptr.* = self.members.items.len;
        try self.members.append(g.a, m);
    }
};

fn refuse(g: *const Graph, id: u64, err: anyerror, message: []const u8) anyerror {
    return deps.construct.fail(g.o.?, err, (deps.construct.Failure{ .entity = id }).withMessage(message));
}

fn holders(g: *const Graph, id: u64) ![]u64 {
    return g.o.?.referenceHolders(g.base, id, g.a);
}

// Follow ownership, never placement ancestry. An unrelated occurrence may
// share the placement of a host or any of its descendants.
fn collect(g: *const Graph, ids: []const u64, comptime command: []const u8) !Selection {
    var selection: Selection = .{};
    for (ids) |id| {
        if (g.lookup(id) == null) return error.MissingEntity;
        if (!g.isA(id, "IFCELEMENT")) {
            const message = if (comptime std.mem.eql(u8, command, "move_to_storey"))
                "move_to_storey requires directly contained elements, excluding spaces"
            else
                "move_elements requires elements, excluding spaces";
            return refuse(g, id, error.UnsupportedAuthoringType, message);
        }
        try selection.add(g, .{ .id = id }, command);
    }
    var n: usize = 0;
    while (n < selection.members.items.len) : (n += 1) {
        const m = selection.members.items[n];
        for (try holders(g, m.id)) |rel| {
            if (rel == m.via) continue;
            if (g.is(rel, containment)) {
                try selection.relations.put(g.a, rel, {});
                continue;
            }
            if (g.is(rel, "IFCRELCONNECTSPATHELEMENTS")) {
                try selection.joins.put(g.a, rel, {});
                continue;
            }
            const group = g.is(rel, "IFCRELAGGREGATES") or g.is(rel, "IFCRELNESTS") or g.is(rel, "IFCRELADHERESTOELEMENT");
            const port = g.is(rel, "IFCRELCONNECTSPORTTOELEMENT");
            if (!group and !port and !g.is(rel, "IFCRELVOIDSELEMENT") and !g.is(rel, "IFCRELFILLSELEMENT") and !g.is(rel, "IFCRELPROJECTSELEMENT")) {
                if (g.isA(rel, "IFCRELCONNECTS") or g.isA(rel, "IFCRELDECOMPOSES"))
                    return refuse(g, rel, error.UnsupportedBimOperation, command ++ " cannot preserve this connection or decomposition");
                continue;
            }
            if (try g.link(rel, if (port) 5 else 4) != m.id)
                return refuse(g, m.id, error.AmbiguousParent, command ++ " requires the whole assembly or host, not an owned part");
            const children = if (group) try g.refs(rel, 5) else &[_]u64{try g.link(rel, if (port) 4 else 5)};
            for (children) |child| {
                if (!g.isA(child, "IFCELEMENT") and !g.isA(child, "IFCPORT")) return error.UnsupportedAuthoringType;
                try selection.add(g, .{ .id = child, .owner = n, .via = rel }, command);
            }
        }
    }
    return selection;
}

// Rewrite each affected set once. Only occurrences with their own direct
// containment (including doors/windows) get a membership on the new storey.
fn reassign(g: *const Graph, input: Input, selection: *const Selection, assigning: bool) !void {
    const members = selection.members.items;
    const index = &selection.index;
    var added: std.ArrayList(ctx.Value) = .empty;
    var emptied: std.ArrayList(u64) = .empty;
    for (selection.relations.keys()) |rel| {
        const storey = try g.link(rel, 5);
        const dest = storey == input.storey_id;
        const ids = try g.refs(rel, 4);
        var rest: std.ArrayList(ctx.Value) = .empty;
        for (ids) |id| {
            if (index.get(id)) |n| {
                if (members[n].storey != 0) return error.AmbiguousParent;
                if (!validContainer(g, storey, assigning)) return error.InvalidContainer;
                members[n].storey = storey;
                if (!dest) {
                    try added.append(g.a, ref(id));
                    continue;
                }
            }
            if (!dest) try rest.append(g.a, ref(id));
        }
        if (dest or rest.items.len == ids.len) continue;
        if (rest.items.len == 0) try emptied.append(g.a, rel) else try g.set(rel, 4, ctx.list(rest.items));
    }
    for (members) |*m| {
        if (m.owner) |parent| {
            if (m.storey != 0 and m.storey != members[parent].storey) return error.AmbiguousParent;
            m.storey = members[parent].storey;
        } else if (m.storey == 0) {
            if (!assigning) return error.MissingParent;
            try added.append(g.a, ref(m.id));
        }
    }
    for (selection.joins.keys()) |join| {
        const a = index.get(try g.link(join, 5));
        const b = index.get(try g.link(join, 6));
        if (a == null or b == null or (input.keep == .height and members[a.?].storey != members[b.?].storey))
            return refuse(g, join, error.CrossStoreyJoin, "move_to_storey requires both joined walls to move together");
    }
    if (added.items.len == 0) return;
    const targets = try g.related(input.storey_id, containment);
    if (targets.len != 0) {
        var all: std.ArrayList(ctx.Value) = .empty;
        for (try g.refs(targets[0], 4)) |id| try all.append(g.a, ref(id));
        try all.appendSlice(g.a, added.items);
        try g.set(targets[0], 4, ctx.list(all.items));
    } else if (emptied.pop()) |rel| {
        // Reuse the source relation and GlobalId when all its members move.
        try g.set(rel, 5, ref(input.storey_id));
        try g.set(rel, 4, ctx.list(added.items));
    } else {
        try deps.products.checkGuids(g.o.?, g.base, input.random_bytes, 1, 1);
        const owner = try g.link(input.storey_id, 1);
        if (owner == 0 and g.base.schema == .ifc2x3) return error.OwnerHistoryRequired;
        if (owner != 0 and !g.is(owner, "IFCOWNERHISTORY")) return error.InvalidOwnerHistory;
        try c.relation(g, containment, c.gid(input.random_bytes, 0), owner, ctx.list(added.items), ref(input.storey_id));
    }
    for (emptied.items) |rel| {
        if ((try holders(g, rel)).len != 0) return error.UnsupportedBimOperation;
        try g.o.?.delete(g.base, try deps.properties.rowFor(g.o.?, g.base, rel));
    }
}

// axisFull writes 3D placements. A 3D child under a 2D parent violates WR21.
fn axis3D(g: *const Graph, at: u64, comptime command: []const u8) !u64 {
    if (!g.is(at, "IFCLOCALPLACEMENT")) return error.UnsupportedPlacement;
    const axis = try g.link(at, 1);
    if (!g.is(axis, "IFCAXIS2PLACEMENT3D"))
        return refuse(g, at, error.UnsupportedPlacement, command ++ " requires 3D local placements");
    return axis;
}

// Compose from the root so both branches use the same rounded world frame
// for their common ancestors, even with a large translated site origin.
fn worldFrame(g: *const Graph, at: u64, comptime command: []const u8) !ctx.Transform {
    var buf: [64]u64 = undefined;
    var axes = std.ArrayList(u64).initBuffer(&buf);
    var id = at;
    while (id != 0) : (id = try g.link(id, 0)) {
        axes.appendBounded(try axis3D(g, id, command)) catch return error.UnsupportedPlacement;
    }
    var frame: ctx.Transform = .{};
    while (axes.pop()) |axis| frame = frame.compose(try g.axis(axis));
    return frame;
}

fn relativeTo(child: ctx.Transform, parent: ctx.Transform) ctx.Transform {
    var local = child;
    var inverse: ctx.Transform = .{};
    // Subtract before projecting. Rotating two large origins separately
    // loses precision in their small difference.
    for (0..3) |i| {
        local.origin[i] -= parent.origin[i];
        for (0..3) |j| inverse.axes[i][j] = parent.axes[j][i];
    }
    return inverse.compose(local);
}

pub fn moveToStorey(g: *const Graph, input: Input) !Result {
    return move(g, input, false);
}

pub const Container = struct { ids: []const u64, container_id: u64, random_bytes: []const u8 };

pub fn setContainer(g: *const Graph, input: Container) !Result {
    return move(g, .{ .ids = input.ids, .storey_id = input.container_id, .random_bytes = input.random_bytes }, true);
}

fn validContainer(g: *const Graph, id: u64, assigning: bool) bool {
    if (!assigning) return g.isA(id, "IFCBUILDINGSTOREY");
    return g.isA(id, if (g.base.schema == .ifc2x3) "IFCSPATIALSTRUCTUREELEMENT" else "IFCSPATIALELEMENT");
}

fn move(g: *const Graph, input: Input, assigning: bool) !Result {
    const o = g.o.?;
    errdefer o.abort();
    try g.requireSchema();
    if (input.ids.len == 0) return error.InvalidColumns;
    if (!validContainer(g, input.storey_id, assigning)) return if (assigning) error.InvalidContainer else error.NotAStorey;
    const dest = try g.link(input.storey_id, 5);
    if (dest == 0 and !assigning) return error.UnsupportedPlacement;
    const world = try worldFrame(g, dest, "move_to_storey");
    try o.ensureReferenceIndexForHelper(g.base);
    const selection = try collect(g, input.ids, "move_to_storey");
    try reassign(g, input, &selection, assigning);
    const members = selection.members.items;

    // Snapshot every frame before moving a single host. For height, retain
    // world XY and orientation and translate along world Z in project units.
    for (members) |*m| {
        if (assigning and try g.link(m.id, 5) == 0 and try g.link(m.id, 6) == 0) continue;
        if (dest == 0) return error.UnsupportedPlacement;
        try snapshot(g, members, m, .{ .at = dest, .world = world }, "move_to_storey");
        if (m.owner == null and input.keep == .height and m.storey != input.storey_id) {
            const old = try g.link(m.storey, 5);
            if (old == 0) return error.UnsupportedPlacement;
            const source = try worldFrame(g, old, "move_to_storey");
            for ([_]ctx.Vec3{ source.axes[2], world.axes[2] }) |up| {
                if (!c.near(up[0], 0) or !c.near(up[1], 0) or !c.near(up[2], 1)) return error.UnsupportedPlacement;
            }
            m.reuse_axis = false;
            const dz = world.origin[2] - source.origin[2];
            for (0..3) |k| m.frame.origin[k] += dz * world.axes[k][2];
        }
    }
    try applyPlacements(g, &selection, .empty, "move_to_storey");
    return .{ .ids = input.ids };
}

const Destination = struct { at: u64, world: ctx.Transform };

// Snapshot the entire selection before writing any placements. A translation
// keeps a root's existing parent. Owned elements follow their owner even when
// originally placed independently.
fn snapshot(g: *const Graph, members: []Member, m: *Member, dest: ?Destination, comptime command: []const u8) !void {
    m.at = try g.link(m.id, 5);
    _ = try axis3D(g, m.at, command);
    const original = try g.link(m.at, 0);
    const parent = if (m.owner) |n| members[n].at else if (dest) |d| d.at else original;
    if (m.owner == null) m.root_parent = parent;
    m.reuse_axis = original == parent;
    m.frame = if (m.reuse_axis)
        try g.relativePlacement(m.at, parent)
    else
        relativeTo(try worldFrame(g, m.at, command), if (m.owner == null) dest.?.world else try worldFrame(g, parent, command));
}

const Set = std.AutoHashMapUnmanaged(u64, void);
fn applyPlacements(g: *const Graph, selection: *const Selection, fixed_parents: Set, comptime command: []const u8) !void {
    const o = g.o.?;
    const members = selection.members.items;
    // A private child placement can safely follow its parent. Any other
    // consumer pins the original branch, so fork back up to the root.
    var private: Set = .empty;
    var i = members.len;
    while (i > 0) {
        i -= 1;
        const m = &members[i];
        if (m.at == 0) continue;
        if (private.contains(m.at)) continue;
        var pinned = fixed_parents.contains(m.at);
        var stationary_products: usize = 0;
        for (try holders(g, m.at)) |holder| {
            if (selection.index.contains(holder) or private.contains(holder)) continue;
            pinned = true;
            if (g.base.schema == .ifc2x3 and g.isA(holder, "IFCPRODUCT") and try g.link(holder, 5) == m.at)
                stationary_products += 1;
        }
        if (!pinned) {
            try private.put(g.a, m.at, {});
            m.fork = false;
        } else if (g.base.schema == .ifc2x3 and stationary_products != 1) {
            // IFC2X3 PlacesObject is SET [1:1]. A stationary child placement
            // alone cannot keep its parent valid after the product leaves.
            return refuse(g, m.at, error.UnsupportedPlacement, command ++ " cannot leave an IFC2X3 placement without exactly one product");
        }
    }
    const start = o.pending.?.changes.items.len;
    for (members) |*m| {
        if (m.at == 0) continue;
        const parent = if (m.owner) |n| members[n].at else m.root_parent;
        if (!m.fork and m.reuse_axis and try g.link(m.at, 0) == parent) continue;
        const axis = if (m.reuse_axis) try g.link(m.at, 1) else try c.axisFull(g, m.frame);
        m.at = try c.changePlacement(g, m.id, parent, axis, m.fork);
    }
    try deps.safe_delete.reclaimReplacedGeometry(o, g.base, start, &.{});
}

pub const Translation = struct { ids: []const u64, by: ctx.Vec3 };
pub const Boundary = struct {
    relation_id: u64,
    moved_id: u64,
    outside_id: u64,

    fn less(_: void, a: Boundary, b: Boundary) bool {
        return a.relation_id < b.relation_id;
    }
};
pub const Translated = struct { ids: []const u64, parted: []const Boundary };

/// BIM v1 move_elements (27). World displacement in project units. Only
/// boundary path relationships are removed. Preserve both sides' exact cuts.
pub fn moveElements(g: *const Graph, input: Translation) !Translated {
    const o = g.o.?;
    errdefer o.abort();
    try g.requireSchema();
    if (input.ids.len == 0) return error.InvalidColumns;
    for (input.by) |d| if (!std.math.isFinite(d)) return error.NonFiniteReal;
    try o.ensureReferenceIndexForHelper(g.base);
    const selection = try collect(g, input.ids, "move_elements");
    if (std.meta.eql(input.by, ctx.Vec3{ 0, 0, 0 })) return .{ .ids = input.ids, .parted = &.{} };

    var parted: std.ArrayList(Boundary) = .empty;
    for (selection.joins.keys()) |join| {
        const a = try g.link(join, 5);
        const b = try g.link(join, 6);
        const a_moves = selection.index.contains(a);
        const b_moves = selection.index.contains(b);
        if (a_moves and b_moves) continue;
        const outside = if (a_moves) b else a;
        if ((!a_moves and !b_moves) or !g.isA(outside, "IFCELEMENT") or (try holders(g, join)).len != 0)
            return refuse(g, join, error.UnsupportedBimOperation, "move_elements cannot safely part this connection");
        try parted.append(g.a, .{ .relation_id = join, .moved_id = if (a_moves) a else b, .outside_id = outside });
        try o.delete(g.base, try deps.properties.rowFor(o, g.base, join));
    }
    std.sort.heap(Boundary, parted.items, {}, Boundary.less);

    const members = selection.members.items;
    var pinned: Set = .empty;
    for (members) |*m| {
        try snapshot(g, members, m, null, "move_elements");
        if (m.owner != null) continue;
        // Preserve each root's original coordinate system. Another selected
        // root may itself use this parent, so keep its old branch stationary.
        try pinned.put(g.a, m.root_parent, {});
        const parent = try worldFrame(g, m.root_parent, "move_elements");
        for (parent.axes, 0..) |axis, i| {
            var delta: f64 = 0;
            for (axis, input.by) |v, d| delta += v * d;
            m.frame.origin[i] += delta;
            if (!std.math.isFinite(m.frame.origin[i])) return error.NonFiniteReal;
        }
        m.reuse_axis = false;
    }
    try applyPlacements(g, &selection, pinned, "move_elements");
    return .{ .ids = input.ids, .parted = parted.items };
}
