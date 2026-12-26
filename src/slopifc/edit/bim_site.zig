const deps = @import("bim_common.zig").deps;
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = @import("bim_common.zig");
const Graph = ctx.Graph;
const XY = c.XY;
const V = ctx.Value;
const ref = ctx.ref;
const str = ctx.str;
const real = ctx.real;
const SingleId = c.SingleId;
const checkGuids = deps.products.checkGuids;
const validateName = deps.authoring.validateName;

pub const StoreyInput = struct { building_id: u64, name: []const u8, elevation: f64, owner_history: ?u64 = null, random_bytes: []const u8 };
pub const StoreyUpdate = struct { storey_id: u64, elevation: ?f64 = null, name: ?[]const u8 = null };
const Storey = struct { storey_id: u64, building_id: u64, name: ?[]const u8, elevation: f64, shared_placement: bool };
pub fn createStorey(g: *const Graph, i: StoreyInput) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    if (!g.isA(i.building_id, "IFCBUILDING")) return error.InvalidContainer;
    const context = try ctx.resolveWithOwner(g, i.building_id, i.owner_history);
    try checkGuids(g.o.?, g.base, i.random_bytes, 1, 2);
    const at = try c.local(g, context.placement, .{ 0, 0, i.elevation }, null);
    const id = try c.createProduct(g, "IFCBUILDINGSTOREY", c.gid(i.random_bytes, 0), context.owner_history, i.name, at, 0, &.{ .omitted, .{ .enumeration = "ELEMENT" }, real(i.elevation) });
    try c.group(g, true, i.random_bytes, 1, context.owner_history, i.building_id, id);
    return .{ .id = id };
}
const IdMap = std.AutoHashMapUnmanaged(u64, u64);
const ExternalMove = struct {
    placement: u64,
    parent: u64,
    owner_product: u64,
    fork: bool,
};
const Ownership = struct {
    foreign: bool = false,
    branch_masks: IdMap = .empty,
    direct: std.ArrayList(u64) = .empty,
    external_moves: std.ArrayList(ExternalMove) = .empty,
    external_unsupported: bool = false,
};

fn isOwnedByStorey(g: *const Graph, start_id: u64, storey: u64, owners: *const IdMap, hosts: *const IdMap, aggregates: *const IdMap) !bool {
    var id = start_id;
    for (0..64) |_| {
        if (g.isA(id, "IFCBUILDINGSTOREY")) return id == storey;
        id = owners.get(id) orelse hosts.get(id) orelse aggregates.get(id) orelse return false;
        if (id == 0) return error.AmbiguousParent;
    }
    return error.UnsupportedPlacement;
}

const HostMotion = enum { none, stationary, moving, conflict };

fn portHostMotion(
    g: *const Graph,
    port_id: u64,
    storey: u64,
    owners: *const IdMap,
    hosts: *const IdMap,
    aggregates: *const IdMap,
    located: *const IdMap,
) !HostMotion {
    var has_moving = false;
    var has_stationary = false;
    var queue: [64]u64 = undefined;
    var head: usize = 0;
    var tail: usize = 0;
    var seen: IdMap = .empty;
    try seen.put(g.a, port_id, 1);

    if (owners.get(port_id)) |owner_spatial| {
        if (owner_spatial == 0) return error.AmbiguousParent;
        if (!try isOwnedByStorey(g, owner_spatial, storey, owners, hosts, aggregates)) {
            has_stationary = true;
        }
    }

    const push = struct {
        fn add(g_: *const Graph, q: *[64]u64, t: *usize, visited: *IdMap, id: u64) !void {
            if (id == 0) return error.AmbiguousParent;
            if (visited.contains(id)) return;
            if (t.* >= q.len) return error.UnsupportedPlacement;
            try visited.put(g_.a, id, 1);
            q[t.*] = id;
            t.* += 1;
        }
    }.add;

    if (hosts.get(port_id)) |h| try push(g, &queue, &tail, &seen, h);
    if (aggregates.get(port_id)) |a| try push(g, &queue, &tail, &seen, a);

    while (head < tail) : (head += 1) {
        const cur = queue[head];
        if (g.isA(cur, "IFCPORT")) {
            if (hosts.get(cur)) |h| try push(g, &queue, &tail, &seen, h);
            if (aggregates.get(cur)) |a| try push(g, &queue, &tail, &seen, a);
            continue;
        }
        if (g.isA(cur, "IFCBUILDINGSTOREY")) {
            if (cur == storey) has_moving = true else has_stationary = true;
            continue;
        }
        const cur_own = try isOwnedByStorey(g, cur, storey, owners, hosts, aggregates);
        if (cur_own and located.contains(cur)) {
            has_moving = true;
        } else {
            has_stationary = true;
        }
    }
    if (has_moving and has_stationary) return .conflict;
    if (has_moving) return .moving;
    if (has_stationary) return .stationary;
    return .none;
}

fn isPlacementAncestor(parent_of: *const IdMap, node: u64, candidate: u64) bool {
    if (candidate == 0) return true;
    var cur = node;
    for (0..64) |_| {
        if (cur == candidate) return true;
        cur = parent_of.get(cur) orelse return false;
        if (cur == 0) return false;
    }
    return false;
}

// Index the live placement tree once. Each descendant carries the first
// placement below the storey so a mixed branch can be refused atomically.
fn placementOwners(g: *const Graph, storey: u64, at: u64, building_placement: u64) !Ownership {
    var out: Ownership = .{};
    var first: IdMap = .empty;
    var sibling: IdMap = .empty;
    var parent_of: IdMap = .empty;
    for (try g.scanRows(0, 0, &.{"IFCOBJECTPLACEMENT"})) |id| {
        const parent = try g.link(id, 0);
        try parent_of.put(g.a, id, parent);
        if (parent == 0) continue;
        try sibling.put(g.a, id, first.get(parent) orelse 0);
        try first.put(g.a, parent, id);
    }
    var branch: IdMap = .empty;
    if (at != 0) {
        try branch.put(g.a, at, 0);
        var queue: std.ArrayList(u64) = .empty;
        try queue.append(g.a, at);
        var i: usize = 0;
        while (i < queue.items.len) : (i += 1) {
            const parent = queue.items[i];
            var child = first.get(parent) orelse 0;
            while (child != 0) : (child = sibling.get(child).?) {
                if (branch.contains(child)) return error.UnsupportedPlacement;
                const root = if (parent == at) child else branch.get(parent).?;
                try branch.put(g.a, child, root);
                try queue.append(g.a, child);
                if (!g.is(child, "IFCLOCALPLACEMENT")) {
                    out.foreign = true;
                    try out.branch_masks.put(g.a, root, 2);
                }
            }
        }
    }

    const OutsideProduct = struct { id: u64, pl: u64 };
    var owners: IdMap = .empty;
    var aggregates: IdMap = .empty;
    var hosts: IdMap = .empty;
    var located: IdMap = .empty;
    var outside: std.ArrayList(OutsideProduct) = .empty;
    var external_ports: std.ArrayList(OutsideProduct) = .empty;
    for (try g.scanRows(0, 0, &.{
        "IFCPRODUCT",
        "IFCSTRUCTURALANALYSISMODEL",
        "IFCRELCONTAINEDINSPATIALSTRUCTURE",
        "IFCRELAGGREGATES",
        "IFCRELNESTS",
        "IFCRELFILLSELEMENT",
        "IFCRELVOIDSELEMENT",
        "IFCRELCONNECTSPORTTOELEMENT",
        "IFCRELPROJECTSELEMENT",
        "IFCRELADHERESTOELEMENT",
    })) |id| {
        const analysis = g.isA(id, "IFCSTRUCTURALANALYSISMODEL");
        if (analysis or g.isA(id, "IFCPRODUCT")) {
            if (analysis and g.base.schema == .ifc2x3) continue;
            const pl = try g.link(id, if (analysis) 9 else 5);
            if (branch.get(pl)) |root| {
                if (id != storey) try located.put(g.a, id, root);
            } else if (pl != 0 and id != storey) {
                try outside.append(g.a, .{ .id = id, .pl = pl });
                if (!analysis and g.isA(id, "IFCPORT")) try external_ports.append(g.a, .{ .id = id, .pl = pl });
            }
        } else if (g.is(id, "IFCRELCONTAINEDINSPATIALSTRUCTURE") or g.is(id, "IFCRELAGGREGATES") or g.is(id, "IFCRELNESTS") or g.is(id, "IFCRELADHERESTOELEMENT")) {
            const contained = g.is(id, "IFCRELCONTAINEDINSPATIALSTRUCTURE");
            const parent = try g.link(id, if (contained) 5 else 4);
            const parents = if (contained) &owners else &aggregates;
            for (try g.refs(id, if (contained) 4 else 5)) |child| try recordParent(g, parents, child, parent);
        } else if (g.is(id, "IFCRELCONNECTSPORTTOELEMENT")) {
            // Port -> host element (IFC2X3 and legacy IFC4).
            try recordParent(g, &hosts, try g.link(id, 4), try g.link(id, 5));
        } else {
            // Fill -> opening -> host, or projection -> host for occurrences without direct containment.
            try recordParent(g, &hosts, try g.link(id, 5), try g.link(id, 4));
        }
    }
    var it = located.iterator();
    while (it.next()) |entry| {
        const pid = entry.key_ptr.*;
        const own = try isOwnedByStorey(g, pid, storey, &owners, &hosts, &aggregates);
        const root = entry.value_ptr.*;
        if (!own) out.foreign = true;
        if (root == 0 and own) try out.direct.append(g.a, pid);
        try out.branch_masks.put(g.a, root, (out.branch_masks.get(root) orelse 0) | (if (own) @as(u64, 1) else 2));
        if (g.isA(pid, "IFCPORT")) {
            const motion = try portHostMotion(g, pid, storey, &owners, &hosts, &aggregates, &located);
            if (motion == .conflict or (own and motion == .stationary) or (!own and motion == .moving)) {
                out.external_unsupported = true;
            }
        }
    }

    // Ports whose owning host moves with this storey, but whose own placements
    // lie outside the storey's placement subtree (e.g. world- or building-relative),
    // must move with their host rather than staying behind, or refuse if unsafe.
    // Ports whose host is itself stationary outside the storey subtree stay put.
    if (external_ports.items.len != 0) {
        var moving_ports: IdMap = .empty;
        var own_port_pls: IdMap = .empty;
        var own_ports: std.ArrayList(OutsideProduct) = .empty;
        for (external_ports.items) |ep| {
            switch (try portHostMotion(g, ep.id, storey, &owners, &hosts, &aggregates, &located)) {
                .moving => {
                    try moving_ports.put(g.a, ep.id, 1);
                    try own_ports.append(g.a, ep);
                    if (!own_port_pls.contains(ep.pl)) try own_port_pls.put(g.a, ep.pl, ep.id);
                },
                .conflict => {
                    out.external_unsupported = true;
                    break;
                },
                .stationary, .none => {},
            }
        }
        var seen_roots: IdMap = .empty;
        if (!out.external_unsupported) for (own_ports.items) |ep| {
            // If an ancestor placement is also being translated for this storey,
            // this port moves automatically with that ancestor.
            var has_moving_ancestor = false;
            var anc = parent_of.get(ep.pl) orelse 0;
            for (0..64) |_| {
                if (anc == 0) break;
                if (own_port_pls.contains(anc)) {
                    has_moving_ancestor = true;
                    break;
                }
                anc = parent_of.get(anc) orelse 0;
            }
            if (has_moving_ancestor) continue;

            if (!g.is(ep.pl, "IFCLOCALPLACEMENT")) {
                out.external_unsupported = true;
                break;
            }
            const p_parent = parent_of.get(ep.pl) orelse 0;
            if (!isPlacementAncestor(&parent_of, building_placement, p_parent)) {
                out.external_unsupported = true;
                break;
            }
            if (seen_roots.contains(ep.pl)) continue;
            try seen_roots.put(g.a, ep.pl, 1);

            // Inspect the placement subtree rooted at ep.pl.
            var sub: IdMap = .empty;
            try sub.put(g.a, ep.pl, 0);
            var q: std.ArrayList(u64) = .empty;
            try q.append(g.a, ep.pl);
            var qi: usize = 0;
            var sub_unsupported = false;
            while (qi < q.items.len) : (qi += 1) {
                const cur = q.items[qi];
                var ch = first.get(cur) orelse 0;
                while (ch != 0) : (ch = sibling.get(ch).?) {
                    if (sub.contains(ch) or !g.is(ch, "IFCLOCALPLACEMENT")) {
                        sub_unsupported = true;
                        break;
                    }
                    try sub.put(g.a, ch, 1);
                    try q.append(g.a, ch);
                }
                if (sub_unsupported) break;
            }
            if (sub_unsupported) {
                out.external_unsupported = true;
                break;
            }
            var has_stationary_direct = false;
            var has_stationary_desc = false;
            var has_moving_desc = false;
            for (outside.items) |op| {
                const depth = sub.get(op.pl) orelse continue;
                const op_moves = moving_ports.contains(op.id);
                if (depth == 0) {
                    if (!op_moves) has_stationary_direct = true;
                } else {
                    if (op_moves) has_moving_desc = true else has_stationary_desc = true;
                }
            }
            if ((has_stationary_direct or has_stationary_desc) and has_moving_desc) {
                out.external_unsupported = true;
                break;
            }
            if (has_stationary_direct or has_stationary_desc) {
                // Fork a private translated placement for each moving port directly on ep.pl.
                for (own_ports.items) |direct_port| {
                    if (direct_port.pl == ep.pl) {
                        try out.external_moves.append(g.a, .{ .placement = ep.pl, .parent = p_parent, .owner_product = direct_port.id, .fork = true });
                    }
                }
            } else {
                try out.external_moves.append(g.a, .{ .placement = ep.pl, .parent = p_parent, .owner_product = ep.id, .fork = false });
            }
        };
    }
    return out;
}

fn recordParent(g: *const Graph, parents: *IdMap, child: u64, parent: u64) !void {
    const entry = try parents.getOrPut(g.a, child);
    entry.value_ptr.* = if (entry.found_existing) 0 else parent;
}

fn buildingOf(g: *const Graph, id: u64) !u64 {
    if (!g.isA(id, "IFCBUILDINGSTOREY")) return error.NotAStorey;
    const building = try c.parentOf(g, id, true);
    if (!g.isA(building, "IFCBUILDING")) return error.InvalidContainer;
    return building;
}
pub fn recognizeStorey(g: *const Graph, id: u64) !Storey {
    const building = try buildingOf(g, id);
    const at = try g.link(id, 5);
    const parent = try g.link(building, 5);
    const z = if (at == 0) (if ((try g.attr(id, 9)).kind == .omitted) 0 else try ctx.number(try g.attr(id, 9))) else (try g.relativePlacement(at, parent)).origin[2];
    return .{ .storey_id = id, .building_id = building, .name = try c.readLabel(g, id, 2), .elevation = z, .shared_placement = (try placementOwners(g, id, at, parent)).foreign };
}
fn isIdentityAxes(m: [3]ctx.Vec3) bool {
    return c.near(m[0][0], 1) and c.near(m[0][1], 0) and c.near(m[0][2], 0) and
        c.near(m[1][0], 0) and c.near(m[1][1], 1) and c.near(m[1][2], 0) and
        c.near(m[2][0], 0) and c.near(m[2][1], 0) and c.near(m[2][2], 1);
}
fn placementAxis(g: *const Graph, f: ctx.Transform) !u64 {
    return if (isIdentityAxes(f.axes)) c.axis3(g, f.origin, null) else c.axisFull(g, f);
}
pub fn updateStorey(g: *const Graph, i: StoreyUpdate) !SingleId {
    errdefer g.o.?.abort();
    const building = try buildingOf(g, i.storey_id);
    if (i.name) |name| {
        try validateName(g.base.schema, name);
        try g.set(i.storey_id, 2, str(name));
    }
    if (i.elevation) |z| {
        const changes_start = g.o.?.pending.?.changes.items.len;
        const at = try g.link(i.storey_id, 5);
        const parent = try g.link(building, 5);
        const owners = try placementOwners(g, i.storey_id, at, parent);
        if (owners.external_unsupported) return error.UnsupportedPlacement;
        var f: ctx.Transform = if (at == 0) .{} else try g.relativePlacement(at, parent);
        const old_z = if (at == 0) (if ((try g.attr(i.storey_id, 9)).kind == .omitted) 0 else try ctx.number(try g.attr(i.storey_id, 9))) else f.origin[2];
        const delta_z = z - old_z;
        f.origin[2] = z;
        const new_at = try c.changePlacement(g, i.storey_id, parent, try placementAxis(g, f), at == 0 or owners.foreign);
        if (owners.foreign) {
            for (owners.direct.items) |p| try g.set(p, if (g.isA(p, "IFCSTRUCTURALANALYSISMODEL")) 9 else 5, ref(new_at));
            var it = owners.branch_masks.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.* == 0) continue;
                switch (entry.value_ptr.*) {
                    1 => try g.set(entry.key_ptr.*, 0, ref(new_at)),
                    3 => return error.UnsupportedPlacement,
                    else => {},
                }
            }
        }
        for (owners.external_moves.items) |ext| {
            const delta_vec: ctx.Vec3 = if (ext.parent == parent)
                .{ 0, 0, delta_z }
            else blk: {
                const rel_f: ctx.Transform = if (parent == 0) .{} else try g.relativePlacement(parent, ext.parent);
                break :blk .{ rel_f.axes[2][0] * delta_z, rel_f.axes[2][1] * delta_z, rel_f.axes[2][2] * delta_z };
            };
            var pf = try g.axis(try g.link(ext.placement, 1));
            pf.origin[0] += delta_vec[0];
            pf.origin[1] += delta_vec[1];
            pf.origin[2] += delta_vec[2];
            _ = try c.changePlacement(g, ext.owner_product, ext.parent, try placementAxis(g, pf), ext.fork);
        }
        try g.set(i.storey_id, 9, real(z));
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, &.{});
    }
    return .{ .id = i.storey_id };
}

pub const GridAxisInput = struct { tag: []const u8, start: XY, end: XY };
pub const GridAxisUpdate = struct { axis_id: ?u64 = null, tag: []const u8, start: XY, end: XY };
pub const GridInput = struct { container_id: u64, name: []const u8, elevation: f64 = 0, u_axes: []const GridAxisInput, v_axes: []const GridAxisInput, owner_history: ?u64 = null, random_bytes: []const u8 };
pub const GridUpdate = struct { grid_id: u64, name: ?[]const u8 = null, elevation: ?f64 = null, u_axes: ?[]const GridAxisUpdate = null, v_axes: ?[]const GridAxisUpdate = null };
const GridIds = struct { grid_id: u64, u_axis_ids: []const u64, v_axis_ids: []const u64 };
const Axis = struct { axis_id: u64, tag: ?[]const u8, start: XY, end: XY };
const Grid = struct { grid_id: u64, container_id: u64, name: ?[]const u8, elevation: f64, u_axes: []Axis, v_axes: []Axis, shared_placement: bool };
fn axes(g: *const Graph, id: u64, slot: usize) ![]Axis {
    @branchHint(.cold);
    const ids = try g.refs(id, slot);
    const result = try g.a.alloc(Axis, ids.len);
    for (ids, result) |axis, *out| {
        if (!g.is(axis, "IFCGRIDAXIS")) return error.UnsupportedGridAxis;
        const pts = c.readPolyline2d(g, try g.link(axis, 1), false) catch |err| return if (err == error.OutOfMemory) err else error.UnsupportedGridAxis;
        if (pts.len != 2) return error.UnsupportedGridAxis;
        const rev = @intFromBool(g.eq(axis, 2, .enum_, "F"));
        out.* = .{ .axis_id = axis, .tag = try c.readLabel(g, axis, 0), .start = pts[rev], .end = pts[1 - rev] };
    }
    return result;
}
pub fn recognizeGrid(g: *const Graph, id: u64) !Grid {
    @branchHint(.cold);
    if (!g.isA(id, "IFCGRID")) return error.NotAGrid;
    const parent = try c.parentOf(g, id, false);
    const f = try g.relativePlacement(try g.link(id, 5), try g.link(parent, 5));
    if (!c.near(f.axes[2][2], 1)) return error.UnsupportedPlacement;
    return .{ .grid_id = id, .container_id = parent, .name = try c.readLabel(g, id, 2), .elevation = f.origin[2], .u_axes = try axes(g, id, 7), .v_axes = try axes(g, id, 8), .shared_placement = try c.shared(g, id, 5, &.{}) };
}
fn writeAxes(g: *const Graph, grid: u64, direction: u32, input: anytype, old: []const u64, replaced_curves: ?*std.ArrayList(deps.safe_delete.Replacement)) ![]u64 {
    @branchHint(.cold);
    if (input.len == 0) return error.EmptyGridAxes;
    const ids = try g.a.alloc(u64, input.len);
    var tags: std.StringHashMapUnmanaged(void) = .empty;
    var used: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (input, ids) |axis, *slot| {
        if ((try tags.getOrPut(g.a, axis.tag)).found_existing) return error.DuplicateGridAxisTag;
        try validateName(g.base.schema, axis.tag);
        try deps.construct.finite(&axis.start);
        try deps.construct.finite(&axis.end);
        if (std.math.hypot(axis.end[0] - axis.start[0], axis.end[1] - axis.start[1]) <= 1e-9) return error.UnsupportedGridAxis;
        const curve = try c.polyline(g, &.{ axis.start, axis.end }, false, false);
        const existing = if (@hasField(@TypeOf(axis), "axis_id")) axis.axis_id else null;
        if (existing) |id| {
            if (std.mem.indexOfScalar(u64, old, id) == null or (try used.getOrPut(g.a, id)).found_existing) return error.UnsupportedGridAxis;
            try privateAxis(g, id, grid, direction);
            const old_curve = try g.link(id, 1);
            if (replaced_curves) |list| if (old_curve != 0 and old_curve != curve) {
                try list.append(g.a, .{ .old = old_curve, .new = curve });
            };
            try g.set(id, 0, str(axis.tag));
            try g.set(id, 1, ref(curve));
            try g.set(id, 2, .{ .boolean = true });
            slot.* = id;
        } else slot.* = try g.create("IFCGRIDAXIS", &.{ str(axis.tag), ref(curve), .{ .boolean = true } });
    }
    return ids;
}
fn privateAxis(g: *const Graph, id: u64, grid: u64, direction: u32) !void {
    @branchHint(.cold);
    for (try g.holders(id, &.{ "IFCGRID", "IFCVIRTUALGRIDINTERSECTION" })) |holder| if (holder != grid) return error.UnsupportedGridAxis;
    if (std.mem.indexOfScalar(u64, try g.refs(grid, 15 - direction), id) != null) return error.UnsupportedGridAxis;
    if ((try g.attr(grid, 9)).kind == .list and std.mem.indexOfScalar(u64, try g.refs(grid, 9), id) != null) return error.UnsupportedGridAxis;
}
fn references(g: *const Graph, ids: []const u64) !V {
    @branchHint(.cold);
    const refs = try g.a.alloc(V, ids.len);
    for (ids, refs) |id, *v| v.* = ref(id);
    return ctx.list(refs);
}
pub fn createGrid(g: *const Graph, i: GridInput) !GridIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    if (!g.isA(i.container_id, "IFCSITE") and !g.isA(i.container_id, "IFCBUILDING") and !g.isA(i.container_id, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const context = try ctx.resolveWithOwner(g, i.container_id, i.owner_history);
    try checkGuids(g.o.?, g.base, i.random_bytes, 1, 2);
    const u = try writeAxes(g, 0, 7, i.u_axes, &.{}, null);
    const v = try writeAxes(g, 0, 8, i.v_axes, &.{}, null);
    const tail = [_]V{ try references(g, u), try references(g, v), .omitted, .omitted };
    const id = try c.createProduct(g, "IFCGRID", c.gid(i.random_bytes, 0), context.owner_history, i.name, try c.local(g, context.placement, .{ 0, 0, i.elevation }, null), 0, tail[0..if (g.base.schema == .ifc2x3) @as(usize, 3) else 4]);
    try c.group(g, false, i.random_bytes, 1, context.owner_history, i.container_id, id);
    return .{ .grid_id = id, .u_axis_ids = u, .v_axis_ids = v };
}
fn updateAxes(g: *const Graph, grid: u64, slot: u32, input: ?[]const GridAxisUpdate, replaced_curves: *std.ArrayList(deps.safe_delete.Replacement), discarded_curves: *std.ArrayList(u64)) ![]u64 {
    @branchHint(.cold);
    const old = try g.refs(grid, slot);
    const ids = try writeAxes(g, grid, slot, input orelse return old, old, replaced_curves);
    try g.set(grid, slot, try references(g, ids));
    for (old) |id| if (std.mem.indexOfScalar(u64, ids, id) == null) {
        if ((try g.holders(id, &.{ "IFCGRID", "IFCVIRTUALGRIDINTERSECTION" })).len != 0) return error.UnsupportedGridAxis;
        const old_curve = try g.link(id, 1);
        if (old_curve != 0) try discarded_curves.append(g.a, old_curve);
        try g.o.?.delete(g.base, try deps.properties.rowFor(g.o.?, g.base, id));
    };
    return ids;
}
pub fn updateGrid(g: *const Graph, i: GridUpdate) !GridIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    const old = try recognizeGrid(g, i.grid_id);
    if (i.name) |name| {
        try validateName(g.base.schema, name);
        try g.set(i.grid_id, 2, str(name));
    }
    const changes_start = g.o.?.pending.?.changes.items.len;
    if (i.elevation) |z| {
        const parent = try g.link(old.container_id, 5);
        var f = try g.relativePlacement(try g.link(i.grid_id, 5), parent);
        f.origin[2] = z;
        _ = try c.changePlacement(g, i.grid_id, parent, try placementAxis(g, f), old.shared_placement);
    }
    var replaced_curves: std.ArrayList(deps.safe_delete.Replacement) = .empty;
    var discarded_curves: std.ArrayList(u64) = .empty;
    const u_ids = try updateAxes(g, i.grid_id, 7, i.u_axes, &replaced_curves, &discarded_curves);
    const v_ids = try updateAxes(g, i.grid_id, 8, i.v_axes, &replaced_curves, &discarded_curves);
    if (i.elevation != null or replaced_curves.items.len != 0) {
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, replaced_curves.items);
    }
    if (discarded_curves.items.len != 0) {
        try deps.safe_delete.reclaimDiscardedGeometry(g.o.?, g.base, g.o.?.pending.?.changes.items.len, discarded_curves.items);
    }
    return .{ .grid_id = i.grid_id, .u_axis_ids = u_ids, .v_axis_ids = v_ids };
}

pub const max_columns = 64;
pub const max_rows = 32;
pub const column_limit = std.fmt.comptimePrint("columns: expected an integer from 1 to {d}", .{max_columns});
pub const row_limit = std.fmt.comptimePrint("rows: expected an integer from 1 to {d}", .{max_rows});

fn dimensionError(g: *const Graph, message: []const u8) error{InvalidDimensions} {
    return deps.construct.fail(g.o.?, error.InvalidDimensions, (deps.construct.Failure{}).withMessage(message));
}

pub const CurtainWallInput = struct { storey_id: u64, start: XY, end: XY, base_z: f64, height: f64, columns: u32, rows: u32, mullion_width: f64, mullion_depth: f64, transom_height: f64, panel_thickness: f64, name: []const u8, frame_rgba: ?c.Color = null, glass_rgba: ?c.Color = null, owner_history: ?u64 = null, random_bytes: []const u8 };
pub const CurtainWallUpdate = struct { curtain_wall_id: u64, start: ?XY = null, end: ?XY = null, base_z: ?f64 = null, height: ?f64 = null, columns: ?u32 = null, rows: ?u32 = null, mullion_width: ?f64 = null, mullion_depth: ?f64 = null, transom_height: ?f64 = null, panel_thickness: ?f64 = null, name: ?[]const u8 = null, random_bytes: ?[]const u8 = null };
const CurtainWallIds = struct { curtain_wall_id: u64, member_ids: []const u64, plate_ids: []const u64 };
const Curtain = struct { curtain_wall_id: u64, storey_id: u64, start_local: XY, end_local: XY, base_z: f64, length: f64, height: f64, columns: u32, rows: u32, mullion_width: f64, mullion_depth: f64, transom_height: f64, panel_thickness: f64, member_ids: []const u64, plate_ids: []const u64, shared_placement: bool };
const Bay = struct {
    columns: u32,
    rows: u32,
    length: f64,
    height: f64,
    mw: f64,
    md: f64,
    th: f64,
    pt: f64,
    fn counts(b: Bay) [3]usize {
        const cols: usize = b.columns;
        const rows: usize = b.rows;
        return .{ cols + 1, cols * (rows + 1), cols * rows };
    }
    fn sizes(b: Bay) [3]ctx.Vec3 {
        const cols: f64 = @floatFromInt(b.columns);
        const rows: f64 = @floatFromInt(b.rows);
        const w = (b.length - (cols + 1) * b.mw) / cols;
        const h = (b.height - (rows + 1) * b.th) / rows;
        return .{ .{ b.mw, b.md, b.height }, .{ w, b.md, b.th }, .{ w, b.pt, h } };
    }
    fn validate(b: Bay, require_panel_thickness: bool) !void {
        if (b.columns == 0 or b.columns > max_columns or b.rows == 0 or b.rows > max_rows) return error.InvalidDimensions;
        const s = b.sizes();
        try c.positive(&s[0]);
        try c.positive(&s[1]);
        try c.positive(&.{ s[2][0], s[2][2] });
        if (require_panel_thickness) {
            try c.positive(&.{s[2][1]});
        } else {
            try deps.construct.finite(&.{s[2][1]});
            if (s[2][1] < 0) return error.InvalidDimensions;
        }
    }
    fn originAt(b: Bay, kind: usize, col_idx: usize, row_idx: usize) ctx.Vec3 {
        const dimensions = b.sizes();
        const col: f64 = @floatFromInt(col_idx);
        const row: f64 = @floatFromInt(row_idx);
        const x = col * (dimensions[1][0] + b.mw);
        return .{ x + if (kind == 0) b.mw / 2 else b.mw + dimensions[1][0] / 2, 0, row * (dimensions[2][2] + b.th) + if (kind == 2) b.th else 0 };
    }
    fn origin(b: Bay, kind: usize, index: usize) ctx.Vec3 {
        const col = if (kind == 0) index else index / (if (kind == 1) b.rows + 1 else b.rows);
        const row = if (kind == 0) 0 else index % (if (kind == 1) b.rows + 1 else b.rows);
        return b.originAt(kind, col, row);
    }
};
const Child = struct { id: u64, origin: ctx.Vec3, size: ctx.Vec3, item: u64, map: u64, mapped_item: u64, definition: u64, shape: u64, placement: u64 };
fn childLess(_: void, a: Child, b: Child) bool {
    @branchHint(.cold);
    if (!c.near(a.origin[0], b.origin[0])) return a.origin[0] < b.origin[0];
    return a.origin[2] < b.origin[2];
}
fn readChild(g: *const Graph, id: u64, parent_at: u64) !Child {
    @branchHint(.cold);
    const definition = try g.link(id, 6);
    if (definition == 0) return error.MissingBody;
    const shapes = try g.refs(definition, 2);
    if (shapes.len != 1 or !g.is(shapes[0], "IFCSHAPEREPRESENTATION") or !g.eq(shapes[0], 1, .string, "Body")) return error.UnsupportedBody;
    const items = try g.refs(shapes[0], 3);
    if (items.len != 1) return error.UnsupportedBody;
    const placement = try g.link(id, 5);
    const at = try g.transform(placement, parent_at);
    try c.checkAxes(at);
    if (g.is(items[0], "IFCMAPPEDITEM")) {
        const target = try g.link(items[0], 1);
        if (!g.is(target, "IFCCARTESIANTRANSFORMATIONOPERATOR3D") or try g.link(target, 0) != 0 or try g.link(target, 1) != 0 or try g.link(target, 4) != 0) return error.UnsupportedBody;
        const scale = try g.attr(target, 3);
        if (scale.kind != .omitted and !c.near(try ctx.number(scale), 1)) return error.UnsupportedBody;
        const shift = try g.vector(try g.link(target, 2), "IFCCARTESIANPOINT");
        const map = try g.link(items[0], 0);
        const mapping = try g.axis(try g.link(map, 0));
        try c.checkAxes(mapping);
        const mapped = try g.refs(try g.link(map, 1), 3);
        if (mapped.len != 1) return error.UnsupportedBody;
        const box = try c.rect(g, mapped[0]);
        for (0..3) |j| if (!c.near(shift[j], 0) or !c.near(mapping.origin[j], 0) or !c.near(box.center[j], 0)) return error.UnsupportedBody;
        return .{ .id = id, .origin = at.origin, .size = .{ box.w, box.d, box.h }, .item = box.item, .map = map, .mapped_item = items[0], .definition = definition, .shape = shapes[0], .placement = placement };
    }
    if (g.isA(id, "IFCPLATE")) {
        const box = try c.rect(g, items[0]);
        const origin: ctx.Vec3 = .{ at.origin[0] + box.center[0], at.origin[1] + box.center[1], at.origin[2] + box.center[2] };
        return .{ .id = id, .origin = origin, .size = .{ box.w, box.d, box.h }, .item = box.item, .map = 0, .mapped_item = 0, .definition = definition, .shape = shapes[0], .placement = placement };
    }
    return error.UnsupportedBody;
}
const PlateSlot = struct {
    id: u64 = 0,
    thickness: f64 = 0,
    map: u64 = 0,
    item: u64 = 0,
    custom: bool = false,
    reuse_map: bool = false,
    styles: []const V = &.{},
};
const Assembly = struct { refs: IdMap, reuse: [3]bool, info: Curtain, rel: u64, children: [3][]const u64, plates: []const PlateSlot, maps: [3]u64, styles: [3][]const V };
pub const CurtainRecognizeOptions = struct {
    check_sharing: bool = true,
    known_storey: ?u64 = null,
    known_storey_placement: ?u64 = null,
    storey_error: ?anyerror = null,
    shape_aspect_targets: ?*const c.ShapeAspectTargets = null,
};
fn assembly(g: *const Graph, target: u64) !Assembly {
    return assemblyWithOptions(g, target, .{});
}
fn assemblyWithOptions(g: *const Graph, target: u64, options: CurtainRecognizeOptions) !Assembly {
    @branchHint(.cold);
    const id = if (g.isA(target, "IFCCURTAINWALL")) target else if (g.isA(target, "IFCMEMBER") or g.isA(target, "IFCPLATE")) c.parentOf(g, target, true) catch |err| return if (err == error.MissingParent) error.NotACurtainWall else err else return error.NotACurtainWall;
    if (!g.isA(id, "IFCCURTAINWALL")) return error.NotACurtainWall;
    if (try g.link(id, 6) != 0) return error.UnsupportedBody;
    const storey = if (options.storey_error) |err| return err else options.known_storey orelse try c.parentOf(g, id, false);
    const at = try g.link(id, 5);
    const storey_placement = options.known_storey_placement orelse try g.link(storey, 5);
    const frame = try g.relativePlacement(at, storey_placement);
    if (!c.near(frame.axes[2][2], 1)) return error.UnsupportedPlacement;
    var rel: u64 = 0;
    for (try g.related(id, "IFCRELAGGREGATES")) |r| if (try g.link(r, 4) == id) {
        if (rel != 0) return error.AmbiguousParent;
        rel = r;
    };
    if (rel == 0) return error.UnsupportedBody;
    const ids = try g.refs(rel, 5);
    if (ids.len > 64 * (32 * 2 + 2) + 1) return error.UnsupportedBody;
    var groups = [_]std.ArrayList(Child){ .empty, .empty, .empty };
    var all: std.ArrayList(Child) = .empty;
    var max_height: f64 = 0;
    for (ids) |child| {
        const ch = try readChild(g, child, at);
        if (g.isA(child, "IFCMEMBER")) max_height = @max(max_height, ch.size[2]) else if (!g.isA(child, "IFCPLATE")) return error.UnsupportedBody;
        try all.append(g.a, ch);
    }
    for (all.items) |ch| {
        const kind: usize = if (g.isA(ch.id, "IFCPLATE")) 2 else if (c.near(ch.size[2], max_height)) 0 else 1;
        try groups[kind].append(g.a, ch);
    }
    for (&groups) |*group| {
        std.sort.heap(Child, group.items, {}, childLess);
    }
    if (groups[0].items.len < 2 or groups[1].items.len == 0) return error.UnsupportedBody;
    const cols_usize = groups[0].items.len - 1;
    if (cols_usize == 0 or cols_usize > 64) return error.UnsupportedBody;
    const columns: u32 = @intCast(cols_usize);
    if (groups[1].items.len < 2 * cols_usize or groups[1].items.len % cols_usize != 0) return error.UnsupportedBody;
    const rows_usize = groups[1].items.len / cols_usize - 1;
    if (rows_usize == 0 or rows_usize > 32) return error.UnsupportedBody;
    const rows: u32 = @intCast(rows_usize);
    const mullion = groups[0].items[0];
    const last = groups[0].items[columns];
    const length = last.origin[0] + mullion.size[0] / 2;

    // Pick the nominal panel_thickness by majority frequency across ALL panes
    // (within near() tolerance), then pick the most frequent reusable map among
    // panes matching that nominal thickness.
    var canonical_plate_map: u64 = 0;
    var canonical_plate_item: u64 = 0;
    var panel_thickness: f64 = 0;
    if (groups[2].items.len > 0) {
        const plates = groups[2].items;
        var best_thick_count: usize = 0;
        var best_thick_idx: usize = 0;
        for (plates, 0..) |ch, idx| {
            var count: usize = 0;
            for (plates) |other| {
                if (c.near(ch.size[1], other.size[1])) count += 1;
            }
            if (count > best_thick_count) {
                best_thick_count = count;
                best_thick_idx = idx;
            }
        }
        panel_thickness = plates[best_thick_idx].size[1];

        var map_counts: IdMap = .empty;
        var best_map_count: u64 = 0;
        var best_map_idx: ?usize = null;
        for (plates, 0..) |ch, idx| {
            if (!c.near(ch.size[1], panel_thickness)) continue;
            if (ch.map != 0) {
                const entry = try map_counts.getOrPut(g.a, ch.map);
                const next_count: u64 = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
                entry.value_ptr.* = next_count;
                if (next_count > best_map_count) {
                    best_map_count = next_count;
                    best_map_idx = idx;
                }
            }
        }
        if (best_map_idx) |idx| {
            canonical_plate_map = plates[idx].map;
            canonical_plate_item = plates[idx].item;
        } else {
            canonical_plate_map = 0;
            canonical_plate_item = plates[best_thick_idx].item;
        }
    }

    const b: Bay = .{ .columns = columns, .rows = rows, .length = length, .height = max_height, .mw = mullion.size[0], .md = mullion.size[1], .th = groups[1].items[0].size[2], .pt = panel_thickness };
    try b.validate(groups[2].items.len > 0);
    const counts = b.counts();
    const bay_sizes = b.sizes();
    var children: [3][]const u64 = undefined;
    var styles: [3][]const V = undefined;
    var maps: [3]u64 = .{ 0, 0, canonical_plate_map };
    for (0..2) |k| {
        const group = groups[k];
        const count = counts[k];
        const size = bay_sizes[k];
        if (count != group.items.len) return error.UnsupportedBody;
        const dst = try g.a.alloc(u64, count);
        maps[k] = group.items[0].map;
        styles[k] = if (options.check_sharing) try c.stylesOf(g, group.items[0].item) else &.{};
        for (group.items, 0..) |ch, j| {
            for (ch.origin, b.origin(k, j), ch.size, size) |v, expected, s, d| if (!c.near(v, expected) or !c.near(s, d)) return error.UnsupportedBody;
            if (ch.map != maps[k]) return error.UnsupportedBody;
            dst[j] = ch.id;
        }
        children[k] = dst;
    }
    const plate_grid = try g.a.alloc(u64, counts[2]);
    @memset(plate_grid, 0);
    const plate_slots = try g.a.alloc(PlateSlot, counts[2]);
    @memset(plate_slots, .{});
    var canonical_plate_count: usize = 0;
    if (groups[2].items.len > 0) {
        const group = groups[2];
        const bay_w = bay_sizes[1][0];
        const bay_h = bay_sizes[2][2];
        const col_pitch = bay_w + b.mw;
        const row_pitch = bay_h + b.th;
        const max_col: f64 = @floatFromInt(columns);
        const max_row: f64 = @floatFromInt(rows);
        styles[2] = if (options.check_sharing) try c.stylesOf(g, canonical_plate_item) else &.{};
        for (group.items) |ch| {
            if (!c.near(ch.size[0], bay_w) or !c.near(ch.size[2], bay_h)) return error.UnsupportedBody;
            try c.positive(&.{ch.size[1]});
            const col_f = (ch.origin[0] - b.mw - bay_w / 2) / col_pitch;
            const row_f = (ch.origin[2] - b.th) / row_pitch;
            const rcol = @round(col_f);
            const rrow = @round(row_f);
            if (!std.math.isFinite(rcol) or !std.math.isFinite(rrow) or
                rcol < 0 or rcol >= max_col or
                rrow < 0 or rrow >= max_row)
                return error.UnsupportedBody;
            const col: usize = @intFromFloat(if (rcol == 0) 0 else rcol);
            const row: usize = @intFromFloat(if (rrow == 0) 0 else rrow);
            for (ch.origin, b.originAt(2, col, row)) |v, expected| if (!c.near(v, expected)) return error.UnsupportedBody;
            const slot = col * rows + row;
            if (plate_grid[slot] != 0) return error.UnsupportedBody;
            const is_custom = ch.map == 0 or ch.map != canonical_plate_map or !c.near(ch.size[1], panel_thickness);
            if (!is_custom) canonical_plate_count += 1;
            plate_grid[slot] = ch.id;
            plate_slots[slot] = .{
                .id = ch.id,
                .thickness = ch.size[1],
                .map = ch.map,
                .item = ch.item,
                .custom = is_custom,
                .styles = if (is_custom and options.check_sharing) try c.stylesOf(g, ch.item) else &.{},
            };
        }
    } else {
        styles[2] = &.{};
    }
    children[2] = plate_grid;
    const plate_ids = try g.a.alloc(u64, groups[2].items.len);
    var plate_out: usize = 0;
    for (plate_grid) |pid| if (pid != 0) {
        plate_ids[plate_out] = pid;
        plate_out += 1;
    };
    var refs: IdMap = .empty;
    var reuse: [3]bool = .{ false, false, false };
    var shared_at = false;
    if (options.check_sharing) {
        try refs.put(g.a, at, 0);
        var lowest = at;
        for (groups) |group| {
            for (group.items) |ch| {
                const map_id = ch.map;
                const source = if (map_id != 0) try g.link(map_id, 1) else 0;
                for ([_]u64{ map_id, source, ch.mapped_item, ch.shape, ch.definition, ch.placement }) |target_id| {
                    if (target_id == 0) continue;
                    try refs.put(g.a, target_id, 0);
                    lowest = @min(lowest, target_id);
                }
            }
        }
        const aspect_type = g.base.schema.entityIndex("IFCSHAPEASPECT").?;
        for (try g.scanRows(0, lowest, &.{ "IFCREPRESENTATIONMAP", "IFCTYPEPRODUCT", "IFCSHAPEASPECT", "IFCMAPPEDITEM", "IFCREPRESENTATION", "IFCPRODUCTREPRESENTATION", "IFCPRODUCT", "IFCOBJECTPLACEMENT", "IFCSTRUCTURALANALYSISMODEL" })) |holder| {
            const record = g.lookup(holder).?;
            const aspect = aspect_type == record.type_id;
            var scan = deps.ref_scan.Scanner.init(g.bytes(record));
            while (scan.next()) |target_id| if (refs.getPtr(target_id)) |count| {
                if (aspect and g.is(target_id, "IFCPRODUCTDEFINITIONSHAPE")) return error.UnsupportedBody;
                count.* += 1;
            };
        }
        shared_at = refs.get(at).? != ids.len + 1;
        for (groups, maps, &reuse, 0..) |group, map, *private, k| {
            if (map == 0 or (k == 2 and canonical_plate_count == 0)) {
                private.* = false;
                continue;
            }
            const expected_map_refs = if (k == 2) canonical_plate_count else group.items.len;
            private.* = refs.get(map).? == expected_map_refs and refs.get(try g.link(map, 1)).? == 1;
            for (group.items) |ch| {
                if (refs.get(ch.placement).? != 1 or try g.link(ch.placement, 0) != at) shared_at = true;
                if (k == 2 and ch.map != map) continue;
                if (refs.get(ch.definition).? != 1 or refs.get(ch.shape).? != 1 or (ch.mapped_item != 0 and refs.get(ch.mapped_item).? != 1)) private.* = false;
            }
        }
        for (groups[2].items) |ch| {
            if (refs.get(ch.placement).? != 1 or try g.link(ch.placement, 0) != at) shared_at = true;
        }
        for (plate_slots) |*ps| {
            if (ps.id == 0 or !ps.custom or ps.map == 0) continue;
            const src = try g.link(ps.map, 1);
            const ch_def = try g.link(ps.id, 6);
            const ch_shape = (try g.refs(ch_def, 2))[0];
            const ch_mi = (try g.refs(ch_shape, 3))[0];
            ps.reuse_map = refs.get(ps.map).? == 1 and refs.get(src).? == 1 and
                refs.get(ch_def).? == 1 and refs.get(ch_shape).? == 1 and refs.get(ch_mi).? == 1;
        }
    } else if (options.shape_aspect_targets) |targets| {
        for (all.items) |ch| if (targets.contains(ch.definition)) return error.UnsupportedBody;
    } else {
        for (all.items) |ch| if ((try g.related(ch.definition, "IFCSHAPEASPECT")).len != 0) return error.UnsupportedBody;
    }
    const start = frame.origin;
    const x = frame.axes[0];
    return .{ .refs = refs, .reuse = reuse, .rel = rel, .children = children, .plates = plate_slots, .maps = maps, .styles = styles, .info = .{ .curtain_wall_id = id, .storey_id = storey, .start_local = start[0..2].*, .end_local = .{ start[0] + length * x[0], start[1] + length * x[1] }, .base_z = start[2], .length = length, .height = b.height, .columns = columns, .rows = rows, .mullion_width = b.mw, .mullion_depth = b.md, .transom_height = b.th, .panel_thickness = b.pt, .member_ids = try std.mem.concat(g.a, u64, &.{ children[0], children[1] }), .plate_ids = plate_ids, .shared_placement = shared_at } };
}
pub fn recognizeCurtainWall(g: *const Graph, id: u64) !Curtain {
    @branchHint(.cold);
    return (try assembly(g, id)).info;
}
pub fn recognizeCurtainWallWithOptions(g: *const Graph, id: u64, options: CurtainRecognizeOptions) !Curtain {
    @branchHint(.cold);
    return (try assemblyWithOptions(g, id, options)).info;
}

fn writeCurtain(g: *const Graph, i: CurtainWallInput, old: ?Assembly, explicit_panel_thickness: bool) !CurtainWallIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    if (!g.isA(i.storey_id, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    if (i.columns == 0 or i.columns > max_columns) return dimensionError(g, column_limit);
    if (i.rows == 0 or i.rows > max_rows) return dimensionError(g, row_limit);
    const context = try ctx.resolveWithOwner(g, i.storey_id, i.owner_history);
    const frame = c.layout(i.start, i.end, i.base_z, i.mullion_width, i.height) catch |err| {
        if (err != error.InvalidDimensions) return err;
        if (i.mullion_width <= 0) return dimensionError(g, "mullion_width: expected a positive number");
        if (i.height <= 0) return dimensionError(g, "height: expected a positive number");
        return dimensionError(g, "end: expected a point distinct from start");
    };
    c.positive(&.{ i.mullion_depth, i.transom_height }) catch |err| {
        if (err != error.InvalidDimensions) return err;
        return dimensionError(g, if (i.mullion_depth <= 0) "mullion_depth: expected a positive number" else "transom_height: expected a positive number");
    };
    const old_cols: usize = if (old) |a| a.info.columns else 0;
    const old_rows: usize = if (old) |a| a.info.rows else 0;
    const new_cols: usize = i.columns;
    const new_rows: usize = i.rows;
    const default_pt = @min(i.mullion_depth * 0.25, 0.024 / context.metres_per_unit);
    const effective_pt = if (i.panel_thickness > 0) i.panel_thickness else if (!explicit_panel_thickness and old != null) default_pt else i.panel_thickness;
    const b: Bay = .{ .columns = i.columns, .rows = i.rows, .length = frame.length, .height = i.height, .mw = i.mullion_width, .md = i.mullion_depth, .th = i.transom_height, .pt = effective_pt };
    const counts = b.counts();
    var new_counts: [3]usize = counts;
    var active_counts: [3]usize = counts;
    var canonical_plate_active: usize = counts[2];
    if (old) |a| {
        const kept_cols = @min(old_cols, new_cols);
        const kept_rows = @min(old_rows, new_rows);
        new_counts[0] = (new_cols + 1) -| (old_cols + 1);
        new_counts[1] = counts[1] - kept_cols * @min(old_rows + 1, new_rows + 1);
        var kept_plates: usize = 0;
        var kept_canonical: usize = 0;
        for (0..kept_cols) |col| for (0..kept_rows) |row| {
            const ps = a.plates[col * old_rows + row];
            if (ps.id != 0) {
                kept_plates += 1;
                if (explicit_panel_thickness or !ps.custom) kept_canonical += 1;
            }
        };
        new_counts[2] = counts[2] - kept_cols * kept_rows;
        active_counts[2] = kept_plates + new_counts[2];
        canonical_plate_active = kept_canonical + new_counts[2];
    }
    b.validate(explicit_panel_thickness or canonical_plate_active > 0) catch |err| {
        if (err != error.InvalidDimensions) return err;
        const size = b.sizes();
        if (size[1][0] <= 0) return dimensionError(g, "mullion_width: (columns + 1) * mullion_width must be less than the wall length for positive bay widths");
        if (size[2][2] <= 0) return dimensionError(g, "transom_height: (rows + 1) * transom_height must be less than height for positive bay heights");
        return dimensionError(g, "panel_thickness: expected a positive number");
    };
    const needed: usize = (if (old == null) @as(usize, 3) else 0) + new_counts[0] + new_counts[1] + new_counts[2];
    try checkGuids(g.o.?, g.base, i.random_bytes, needed, needed);
    const changes_start = g.o.?.pending.?.changes.items.len;
    const legacy = g.base.schema == .ifc2x3;
    const at = if (old) |a| try c.changePlacement(g, a.info.curtain_wall_id, context.placement, try c.axis3(g, frame.origin, frame.x), a.info.shared_placement) else try c.local(g, context.placement, frame.origin, frame.x);
    const id = if (old) |a| a.info.curtain_wall_id else try c.createProduct(g, "IFCCURTAINWALL", c.gid(i.random_bytes, 0), context.owner_history, i.name, at, 0, if (legacy) &.{.omitted} else &.{ .omitted, .omitted });
    if (old == null) try c.group(g, false, i.random_bytes, 1, context.owner_history, i.storey_id, id);
    var cursor: usize = if (old == null) 3 else 0;
    var origin_pt: u64 = 0;
    var ident: u64 = 0;
    var transform: u64 = 0;
    var children: std.ArrayList(u64) = .empty;
    var removed: std.ArrayList(u64) = .empty;
    var pairs: std.ArrayList(deps.safe_delete.Replacement) = .empty;
    var discarded_maps: std.ArrayList(u64) = .empty;
    const styles: [3][]const V = if (old) |a| .{
        a.styles[0],
        a.styles[1],
        if (a.maps[2] != 0 or a.styles[2].len != 0) a.styles[2] else if (canonical_plate_active > 0) try g.a.dupe(V, &.{try c.style(g, i.glass_rgba orelse .{ 0.55, 0.78, 0.9, 0.35 })}) else &.{},
    } else styles: {
        const frame_style = try c.style(g, i.frame_rgba orelse .{ 0.22, 0.24, 0.26, 1 });
        const glass = try c.style(g, i.glass_rgba orelse .{ 0.55, 0.78, 0.9, 0.35 });
        break :styles .{ try g.a.dupe(V, &.{frame_style}), try g.a.dupe(V, &.{frame_style}), try g.a.dupe(V, &.{glass}) };
    };
    const sizes = b.sizes();
    for (0..3) |k| {
        if (old) |a| switch (k) {
            0 => {
                if (new_cols + 1 < old_cols + 1) try removed.appendSlice(g.a, a.children[0][new_cols + 1 ..]);
            },
            1 => {
                for (0..old_cols) |col| for (0..old_rows + 1) |row| {
                    if (col >= new_cols or row >= new_rows + 1) try removed.append(g.a, a.children[1][col * (old_rows + 1) + row]);
                };
            },
            2 => {
                for (0..old_cols) |col| for (0..old_rows) |row| {
                    if (col >= new_cols or row >= new_rows) {
                        const ps = a.plates[col * old_rows + row];
                        if (ps.id != 0) {
                            try removed.append(g.a, ps.id);
                            if (ps.custom and ps.map != 0) try discarded_maps.append(g.a, ps.map);
                        }
                    }
                };
            },
            else => unreachable,
        };
        const need_canonical_map = if (k == 2) canonical_plate_active > 0 else active_counts[k] > 0;
        if (!need_canonical_map) {
            if (old) |a| if (a.maps[k] != 0) try discarded_maps.append(g.a, a.maps[k]);
        }
        if (active_counts[k] == 0) continue;

        const reuse_map = if (old) |a| (need_canonical_map and a.reuse[k]) else false;
        if (old) |a| if (need_canonical_map and !reuse_map and a.maps[k] != 0) try discarded_maps.append(g.a, a.maps[k]);
        var map: u64 = 0;
        if (need_canonical_map) {
            const size = sizes[k];
            const solid = try c.box(g, .{ 0, 0, 0 }, size[0], size[1], size[2]);
            try c.applyStyle(g, solid, styles[k]);
            if (!reuse_map or new_counts[k] > 0) {
                if (origin_pt == 0) origin_pt = try c.point(g, &.{ 0, 0, 0 });
                if (!reuse_map and ident == 0) ident = try g.create("IFCAXIS2PLACEMENT3D", &.{ ref(origin_pt), .omitted, .omitted });
                if (transform == 0) transform = try g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ref(origin_pt), .omitted, .omitted });
            }
            map = if (reuse_map) retained: {
                const existing_map = old.?.maps[k];
                const mapped_rep = try g.link(existing_map, 1);
                const old_items = try g.refs(mapped_rep, 3);
                if (old_items.len == 1 and old_items[0] != solid) {
                    try pairs.append(g.a, .{ .old = old_items[0], .new = solid });
                }
                try g.set(mapped_rep, 3, ctx.list(&.{ref(solid)}));
                break :retained existing_map;
            } else try g.create("IFCREPRESENTATIONMAP", &.{ ref(ident), try c.body(g, 0, context.body_context, &.{ref(solid)}) });
        }
        const col_end: usize = if (k == 0) new_cols + 1 else new_cols;
        const row_end: usize = switch (k) {
            0 => 1,
            1 => new_rows + 1,
            2 => new_rows,
            else => unreachable,
        };
        for (0..col_end) |col| for (0..row_end) |row| {
            const slot_prev: ?u64 = if (old) |a| switch (k) {
                0 => if (col < old_cols + 1) a.children[0][col] else null,
                1 => if (col < old_cols and row < old_rows + 1) a.children[1][col * (old_rows + 1) + row] else null,
                2 => if (col < old_cols and row < old_rows) a.children[2][col * old_rows + row] else null,
                else => unreachable,
            } else null;
            if (slot_prev) |existing_id| if (existing_id == 0) continue;
            const previous = slot_prev orelse 0;
            const plate_slot: ?PlateSlot = if (k == 2 and old != null and col < old_cols and row < old_rows) old.?.plates[col * old_rows + row] else null;
            const preserve_custom = plate_slot != null and plate_slot.?.custom and !explicit_panel_thickness;
            if (plate_slot) |ps| if (ps.custom and explicit_panel_thickness and ps.map != 0) try discarded_maps.append(g.a, ps.map);

            const rep = if (preserve_custom) custom_rep: {
                const ps = plate_slot.?;
                const custom_solid = try c.box(g, .{ 0, 0, 0 }, sizes[2][0], ps.thickness, sizes[2][2]);
                try c.applyStyle(g, custom_solid, ps.styles);
                if (ps.map != 0) {
                    if (ps.reuse_map) {
                        const mapped_rep = try g.link(ps.map, 1);
                        const old_items = try g.refs(mapped_rep, 3);
                        if (old_items.len == 1 and old_items[0] != custom_solid) {
                            try pairs.append(g.a, .{ .old = old_items[0], .new = custom_solid });
                        }
                        try g.set(mapped_rep, 3, ctx.list(&.{ref(custom_solid)}));
                        break :custom_rep try g.link(previous, 6);
                    }
                    try discarded_maps.append(g.a, ps.map);
                    if (origin_pt == 0) origin_pt = try c.point(g, &.{ 0, 0, 0 });
                    if (ident == 0) ident = try g.create("IFCAXIS2PLACEMENT3D", &.{ ref(origin_pt), .omitted, .omitted });
                    if (transform == 0) transform = try g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ref(origin_pt), .omitted, .omitted });
                    const custom_map = try g.create("IFCREPRESENTATIONMAP", &.{ ref(ident), try c.body(g, 0, context.body_context, &.{ref(custom_solid)}) });
                    const private = if (old.?.refs.get(try g.link(previous, 6)).? == 1) previous else 0;
                    const item = try g.create("IFCMAPPEDITEM", &.{ ref(custom_map), ref(transform) });
                    const shape = shape: {
                        if (private != 0) {
                            const original = (try g.refs(try g.link(private, 6), 2))[0];
                            if (old.?.refs.get(original).? == 1) {
                                try g.set(original, 0, ref(context.body_context));
                                try g.set(original, 2, str("MappedRepresentation"));
                                try g.set(original, 3, ctx.list(&.{ref(item)}));
                                break :shape ref(original);
                            }
                        }
                        break :shape try c.shape(g, 0, context.body_context, "Body", "MappedRepresentation", &.{ref(item)});
                    };
                    break :custom_rep try c.definition(g, private, &.{shape});
                } else {
                    const private = if (old.?.refs.get(try g.link(previous, 6)).? == 1) previous else 0;
                    if (ps.item != 0 and ps.item != custom_solid) {
                        try pairs.append(g.a, .{ .old = ps.item, .new = custom_solid });
                    }
                    break :custom_rep try c.definition(g, private, &.{try c.body(g, private, context.body_context, &.{ref(custom_solid)})});
                }
            } else if (previous != 0 and reuse_map and (plate_slot == null or !plate_slot.?.custom)) try g.link(previous, 6) else make: {
                if (transform == 0) {
                    if (origin_pt == 0) origin_pt = try c.point(g, &.{ 0, 0, 0 });
                    transform = try g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ref(origin_pt), .omitted, .omitted });
                }
                const private = if (previous != 0 and old.?.refs.get(try g.link(previous, 6)).? == 1) previous else 0;
                const item = try g.create("IFCMAPPEDITEM", &.{ ref(map), ref(transform) });
                const shape = shape: {
                    if (private != 0) {
                        const original = (try g.refs(try g.link(private, 6), 2))[0];
                        if (old.?.refs.get(original).? == 1) {
                            try g.set(original, 0, ref(context.body_context));
                            try g.set(original, 2, str("MappedRepresentation"));
                            try g.set(original, 3, ctx.list(&.{ref(item)}));
                            break :shape ref(original);
                        }
                    }
                    break :shape try c.shape(g, 0, context.body_context, "Body", "MappedRepresentation", &.{ref(item)});
                };
                break :make try c.definition(g, private, &.{shape});
            };
            const origin = b.originAt(k, col, row);
            const child = if (previous != 0) reuse: {
                try c.assignShape(g, previous, rep);
                _ = try c.changePlacement(g, previous, at, try c.axis3(g, origin, null), old.?.refs.get(try g.link(previous, 5)).? != 1);
                break :reuse previous;
            } else new: {
                const tail = [_]V{ .omitted, .{ .enumeration = ([3][]const u8{ "MULLION", "MEMBER", "CURTAIN_PANEL" })[k] } };
                const created = try c.createProduct(g, if (k == 2) "IFCPLATE" else "IFCMEMBER", c.gid(i.random_bytes, cursor), context.owner_history, ([3][]const u8{ "Mullion", "Transom", "Panel" })[k], try c.local(g, at, origin, null), rep, tail[0..if (legacy) @as(usize, 1) else 2]);
                cursor += 1;
                break :new created;
            };
            try children.append(g.a, child);
        };
    }
    const refs = try references(g, children.items);
    if (old) |a| {
        try g.set(a.rel, 5, refs);
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, pairs.items);
    } else try c.relation(g, "IFCRELAGGREGATES", c.gid(i.random_bytes, 2), context.owner_history, ref(id), refs);
    if (removed.items.len > 0) {
        var result = try deps.safe_delete.removeProducts(g.o.?, g.base, removed.items, .{ .staged = true, .relationships = true, .cascade_dependents = false }, g.a);
        result.deinit(g.a);
    }
    if (discarded_maps.items.len > 0) {
        try deps.safe_delete.reclaimDiscardedGeometry(g.o.?, g.base, g.o.?.pending.?.changes.items.len, discarded_maps.items);
    }
    return .{ .curtain_wall_id = id, .member_ids = children.items[0 .. counts[0] + counts[1]], .plate_ids = children.items[counts[0] + counts[1] ..] };
}
pub fn createCurtainWall(g: *const Graph, i: CurtainWallInput) !CurtainWallIds {
    @branchHint(.cold);
    return writeCurtain(g, i, null, true);
}
pub fn updateCurtainWall(g: *const Graph, i: CurtainWallUpdate) !CurtainWallIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    const a = try assembly(g, i.curtain_wall_id);
    const p = a.info;
    if (i.panel_thickness) |pt| c.positive(&.{pt}) catch |err| {
        if (err == error.InvalidDimensions) return dimensionError(g, "panel_thickness: expected a positive number");
        return err;
    };
    if (i.name) |n| {
        try validateName(g.base.schema, n);
        try g.set(p.curtain_wall_id, 2, str(n));
    }
    return writeCurtain(g, .{ .storey_id = p.storey_id, .start = i.start orelse p.start_local, .end = i.end orelse p.end_local, .base_z = i.base_z orelse p.base_z, .height = i.height orelse p.height, .columns = i.columns orelse p.columns, .rows = i.rows orelse p.rows, .mullion_width = i.mullion_width orelse p.mullion_width, .mullion_depth = i.mullion_depth orelse p.mullion_depth, .transom_height = i.transom_height orelse p.transom_height, .panel_thickness = i.panel_thickness orelse p.panel_thickness, .name = i.name orelse "", .random_bytes = i.random_bytes orelse &.{} }, a, i.panel_thickness != null);
}

fn testSeedBytes(comptime n: usize, seed: u32) [n]u8 {
    var state: u32 = 0x5eed ^ (seed *% 0x9e3779b9);
    if (state == 0) state = 1;
    var out: [n]u8 = undefined;
    for (&out) |*b| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        b.* = @truncate(state);
    }
    return out;
}

test "updateStorey moves nested ports and reclaims replaced placements (#232, #216)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    for ([_]bool{ true, false }) |port_on_pan| {
        var store = try authoring.emptyStore(t.allocator, .ifc4);
        defer store.deinit();
        const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
        var o = edit.EditOverlay.init(t.allocator, 0);
        defer o.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

        const boot_rand = testSeedBytes(112, 7);
        try o.begin();
        const boot = try authoring.bootstrap(&o, base, .{
            .project_name = "PortStorey",
            .spatial = .{ .site = "S", .building = "B", .storey = "Ground" },
        }, &boot_rand);
        _ = try o.commit(base);

        const st_rand = testSeedBytes(32, 13);
        try o.begin();
        const storey = (try createStorey(&g, .{
            .building_id = boot.building,
            .name = "Upper",
            .elevation = 0,
            .random_bytes = &st_rand,
        })).id;
        const storey_pl = try g.link(storey, 5);
        const pan_pl = try c.local(&g, storey_pl, .{ 1, 1, 0 }, null);
        const pan = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 19), 0), boot.owner_history, "Pan", pan_pl, 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
        try c.group(&g, false, &testSeedBytes(16, 23), 0, boot.owner_history, storey, pan);
        const port_pl = try c.local(&g, if (port_on_pan) pan_pl else storey_pl, .{ 0, 0.2, 0.2 }, null);
        const port = try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 29), 0), boot.owner_history, "Outlet", port_pl, 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
        try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 31), 0), boot.owner_history, ref(pan), ctx.list(&.{ref(port)}));
        _ = try o.commit(base);

        const initial_live = o.live_count;
        try t.expect(!(try recognizeStorey(&g, storey)).shared_placement);

        for ([_]f64{ 3.0, 3.5, 4.0 }) |elev| {
            try o.begin();
            _ = try updateStorey(&g, .{ .storey_id = storey, .elevation = elev });
            _ = try o.commit(base);
        }
        try t.expectEqual(initial_live, o.live_count);
        const building_pl = try g.link(boot.building, 5);
        try t.expectApproxEqAbs(@as(f64, 4.0), (try g.relativePlacement(try g.link(pan, 5), building_pl)).origin[2], 1e-9);
        try t.expectApproxEqAbs(@as(f64, 4.2), (try g.relativePlacement(try g.link(port, 5), building_pl)).origin[2], 1e-9);

        _ = try o.undo();
        _ = try o.undo();
        _ = try o.undo();
        try t.expectApproxEqAbs(@as(f64, 0.2), (try g.relativePlacement(try g.link(port, 5), building_pl)).origin[2], 1e-9);
    }
}

test "curtain wall supports removed panes and preserves (col, row) identity on grid resize (#203, #202, #216)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 9);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "CurtainGrid",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    const cw_rand = testSeedBytes(64 * 16, 43);
    try o.begin();
    const cw = try createCurtainWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 6, 0 },
        .base_z = 0,
        .height = 3.6,
        .columns = 4,
        .rows = 2,
        .mullion_width = 0.05,
        .mullion_depth = 0.15,
        .transom_height = 0.05,
        .panel_thickness = 0.028,
        .name = "Front",
        .random_bytes = &cw_rand,
    });
    _ = try o.commit(base);

    const orig_plates = try arena.allocator().dupe(u64, cw.plate_ids);
    const orig_transoms = try arena.allocator().dupe(u64, cw.member_ids[5..]);

    // Repeated height updates keep entity count flat (#216).
    const base_live = o.live_count;
    for ([_]f64{ 3.8, 4.0, 4.2 }) |h| {
        try o.begin();
        _ = try updateCurtainWall(&g, .{ .curtain_wall_id = cw.curtain_wall_id, .height = h });
        _ = try o.commit(base);
    }
    try t.expectEqual(base_live, o.live_count);

    // Growing rows 2 -> 3 matches every pane and transom by (col, row) (#202).
    const grow_rand = testSeedBytes(32 * 16, 71);
    try o.begin();
    _ = try updateCurtainWall(&g, .{ .curtain_wall_id = cw.curtain_wall_id, .rows = 3, .random_bytes = &grow_rand });
    _ = try o.commit(base);
    const grown = try recognizeCurtainWall(&g, cw.curtain_wall_id);
    try t.expectEqual(@as(u32, 4), grown.columns);
    try t.expectEqual(@as(u32, 3), grown.rows);
    for (0..4) |col| {
        for (0..2) |row| try t.expectEqual(orig_plates[col * 2 + row], grown.plate_ids[col * 3 + row]);
        for (0..3) |row| try t.expectEqual(orig_transoms[col * 3 + row], grown.member_ids[5 + col * 4 + row]);
    }

    // Undo back to 4x2, remove one pane (#203), and verify recognition & height update keep it empty.
    _ = try o.undo();
    var rm = try deps.safe_delete.removeProduct(&o, base, orig_plates[7], .{}, t.allocator);
    rm.deinit(t.allocator);
    const sparse = try recognizeCurtainWall(&g, cw.curtain_wall_id);
    try t.expectEqual(@as(u32, 4), sparse.columns);
    try t.expectEqual(@as(u32, 2), sparse.rows);
    try t.expectEqualSlices(u64, orig_plates[0..7], sparse.plate_ids);

    try o.begin();
    const updated = try updateCurtainWall(&g, .{ .curtain_wall_id = cw.curtain_wall_id, .height = 4.5 });
    _ = try o.commit(base);
    try t.expectEqualSlices(u64, orig_plates[0..7], updated.plate_ids);
    try t.expectApproxEqAbs(@as(f64, 4.5), (try recognizeCurtainWall(&g, cw.curtain_wall_id)).height, 1e-9);
}

test "curtain wall rejects overflowing dimensions and huge malformed pane coordinates without panicking" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 101);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "Bounds",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    const cw_rand = testSeedBytes(64 * 16, 102);
    try o.begin();
    try t.expectError(error.InvalidDimensions, createCurtainWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 6, 0 },
        .base_z = 0,
        .height = 3.6,
        .columns = 65536,
        .rows = 65536,
        .mullion_width = 0.05,
        .mullion_depth = 0.15,
        .transom_height = 0.05,
        .panel_thickness = 0.028,
        .name = "Bad",
        .random_bytes = &cw_rand,
    }));

    try o.begin();
    const cw = try createCurtainWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 6, 0 },
        .base_z = 0,
        .height = 3.6,
        .columns = 4,
        .rows = 2,
        .mullion_width = 0.05,
        .mullion_depth = 0.15,
        .transom_height = 0.05,
        .panel_thickness = 0.028,
        .name = "Good",
        .random_bytes = &cw_rand,
    });
    _ = try o.commit(base);

    try o.begin();
    try t.expectError(error.InvalidDimensions, updateCurtainWall(&g, .{
        .curtain_wall_id = cw.curtain_wall_id,
        .columns = 65536,
        .rows = 65536,
    }));

    // Move one pane to (1e20, 0, 0.05): recognizeCurtainWall must return UnsupportedBody, never panic.
    const pane_pl = try g.link(cw.plate_ids[0], 5);
    const pane_axis = try g.link(pane_pl, 1);
    const pane_pt = try g.link(pane_axis, 0);
    for ([_]f64{ 1e20, -1e20 }) |bad_x| {
        try o.begin();
        try g.set(pane_pt, 0, ctx.list(&.{ real(bad_x), real(0), real(0.05) }));
        _ = try o.commit(base);
        try t.expectError(error.UnsupportedBody, recognizeCurtainWall(&g, cw.curtain_wall_id));
        _ = try o.undo();
    }
    try t.expectEqual(@as(u32, 4), (try recognizeCurtainWall(&g, cw.curtain_wall_id)).columns);
}

test "updateStorey moves world- and building-relative ports across IFC4, IFC4X3_ADD2, and IFC2X3 (#232)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    const schemas = [_]@FieldType(edit.Base, "schema"){ .ifc4, .ifc4x3_add2, .ifc2x3 };
    for (schemas, 0..) |schema, s_idx| {
        for ([_]bool{ false, true }) |on_building| {
            var store = try authoring.emptyStore(t.allocator, schema);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = schema };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

            const boot_rand = testSeedBytes(112, @intCast(200 + s_idx * 4 + @intFromBool(on_building)));
            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{
                .project_name = "ExtPort",
                .spatial = .{ .site = "S", .building = "B", .storey = "Ground" },
                .owner = if (schema == .ifc2x3) .{
                    .person = "P",
                    .organization = "O",
                    .application = "A",
                    .application_identifier = "a",
                    .application_version = "1",
                    .timestamp = 0,
                } else null,
            }, &boot_rand);
            _ = try o.commit(base);

            const st_rand = testSeedBytes(32, @intCast(210 + s_idx));
            try o.begin();
            const storey = (try createStorey(&g, .{
                .building_id = boot.building,
                .name = "Main",
                .elevation = 0,
                .random_bytes = &st_rand,
            })).id;
            const storey_pl = try g.link(storey, 5);
            const building_pl = try g.link(boot.building, 5);
            const pan_pl = try c.local(&g, storey_pl, .{ 1, 1, 0 }, null);
            const pan = if (schema == .ifc2x3)
                try c.createProduct(&g, "IFCFLOWTERMINAL", c.gid(&testSeedBytes(16, 220), 0), boot.owner_history, "Pan", pan_pl, 0, &.{.omitted})
            else
                try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 220), 0), boot.owner_history, "Pan", pan_pl, 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
            try c.group(&g, false, &testSeedBytes(16, 221), 0, boot.owner_history, storey, pan);
            const port_parent: u64 = if (on_building) building_pl else 0;
            const port_pl = try c.local(&g, port_parent, .{ 1, 1.2, 0.2 }, null);
            const port = if (schema == .ifc2x3)
                try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 222), 0), boot.owner_history, "Outlet", port_pl, 0, &.{.{ .enumeration = "SOURCE" }})
            else
                try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 222), 0), boot.owner_history, "Outlet", port_pl, 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
            if (schema == .ifc2x3) {
                try c.relation(&g, "IFCRELCONNECTSPORTTOELEMENT", c.gid(&testSeedBytes(16, 223), 0), boot.owner_history, ref(port), ref(pan));
            } else {
                try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 223), 0), boot.owner_history, ref(pan), ctx.list(&.{ref(port)}));
            }
            _ = try o.commit(base);

            const initial_live = o.live_count;
            try o.begin();
            _ = try updateStorey(&g, .{ .storey_id = storey, .elevation = 3.0 });
            _ = try o.commit(base);
            try t.expectApproxEqAbs(@as(f64, 3.0), (try g.relativePlacement(try g.link(pan, 5), 0)).origin[2], 1e-9);
            try t.expectApproxEqAbs(@as(f64, 3.2), (try g.relativePlacement(try g.link(port, 5), 0)).origin[2], 1e-9);

            try o.begin();
            _ = try updateStorey(&g, .{ .storey_id = storey, .elevation = -1.0 });
            _ = try o.commit(base);
            try t.expectApproxEqAbs(@as(f64, -1.0), (try g.relativePlacement(try g.link(pan, 5), 0)).origin[2], 1e-9);
            try t.expectApproxEqAbs(@as(f64, -0.8), (try g.relativePlacement(try g.link(port, 5), 0)).origin[2], 1e-9);
            try t.expectEqual(initial_live, o.live_count);
        }
    }
}

test "curtain wall shrink/regrow cycles, empty regrow default thickness, spandrels, and grid axis updates reclaim geometry (#216, #203)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 301);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "Cycles",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    // 1. Grid axis updates 3x keep entity count flat (#216).
    const grid_rand = testSeedBytes(32, 302);
    try o.begin();
    const grid = try createGrid(&g, .{
        .container_id = boot.storey,
        .name = "Grid",
        .u_axes = &.{.{ .tag = "A", .start = .{ 0, 0 }, .end = .{ 0, 1 } }},
        .v_axes = &.{.{ .tag = "1", .start = .{ 0, 0 }, .end = .{ 1, 0 } }},
        .random_bytes = &grid_rand,
    });
    _ = try o.commit(base);
    const grid_live = o.live_count;
    for ([_]f64{ 2.0, 3.0, 4.0 }) |y| {
        try o.begin();
        _ = try updateGrid(&g, .{
            .grid_id = grid.grid_id,
            .u_axes = &.{.{ .axis_id = grid.u_axis_ids[0], .tag = "A", .start = .{ 0, 0 }, .end = .{ 0, y } }},
        });
        _ = try o.commit(base);
    }
    try t.expectEqual(grid_live, o.live_count);
    try t.expectEqual(@as(usize, 2), (try g.related(0, "IFCPOLYLINE")).len);

    // 2. Curtain wall shrink to 0 panes and regrow 3x keeps empty 1x1 count flat (#216, #203).
    const cw_rand = testSeedBytes(64 * 16, 303);
    try o.begin();
    const cw = try createCurtainWall(&g, .{
        .storey_id = boot.storey,
        .start = .{ 0, 0 },
        .end = .{ 4, 0 },
        .base_z = 0,
        .height = 3.0,
        .columns = 2,
        .rows = 1,
        .mullion_width = 0.05,
        .mullion_depth = 0.15,
        .transom_height = 0.05,
        .panel_thickness = 0.028,
        .name = "CW",
        .random_bytes = &cw_rand,
    });
    _ = try o.commit(base);
    var rm = try deps.safe_delete.removeProduct(&o, base, cw.plate_ids[0], .{}, t.allocator);
    rm.deinit(t.allocator);

    var empty_live: usize = 0;
    for (0..3) |cycle| {
        try o.begin();
        const shrunk = try updateCurtainWall(&g, .{ .curtain_wall_id = cw.curtain_wall_id, .columns = 1 });
        _ = try o.commit(base);
        try t.expectEqual(@as(usize, 0), shrunk.plate_ids.len);
        if (cycle == 0) empty_live = o.live_count else try t.expectEqual(empty_live, o.live_count);
        try t.expectEqual(@as(usize, 2), (try g.related(0, "IFCREPRESENTATIONMAP")).len);

        // Regrow WITHOUT passing panel_thickness (#203 empty regrow default thickness).
        const regrow_rand = testSeedBytes(32 * 16, @intCast(310 + cycle));
        try o.begin();
        const regrown = try updateCurtainWall(&g, .{
            .curtain_wall_id = cw.curtain_wall_id,
            .columns = 2,
            .random_bytes = &regrow_rand,
        });
        _ = try o.commit(base);
        try t.expectEqual(@as(usize, 1), regrown.plate_ids.len);
        const rec = try recognizeCurtainWall(&g, cw.curtain_wall_id);
        try t.expect(rec.panel_thickness > 0);
    }
}

test "updateStorey leaves external port stationary when its host is independently placed, and refuses conflicting hosts" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 401);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "StationaryHost",
        .spatial = .{ .site = "S", .building = "B", .storey = "Ground" },
    }, &boot_rand);
    _ = try o.commit(base);

    try o.begin();
    const storey_pl = try g.link(boot.storey, 5);
    const stationary_pan_pl = try c.local(&g, 0, .{ 1, 1, 3.0 }, null);
    const stationary_pan = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 402), 0), boot.owner_history, "StationaryPan", stationary_pan_pl, 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
    try c.group(&g, false, &testSeedBytes(16, 403), 0, boot.owner_history, boot.storey, stationary_pan);
    const port_pl = try c.local(&g, 0, .{ 1, 1.2, 3.2 }, null);
    const port = try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 404), 0), boot.owner_history, "Outlet", port_pl, 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
    try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 405), 0), boot.owner_history, ref(stationary_pan), ctx.list(&.{ref(port)}));
    _ = try o.commit(base);

    // Moving storey to -1.0 must leave both stationary host (3.0) and its world-placed port (3.2) together.
    try o.begin();
    _ = try updateStorey(&g, .{ .storey_id = boot.storey, .elevation = -1.0 });
    _ = try o.commit(base);
    try t.expectApproxEqAbs(@as(f64, 3.0), (try g.relativePlacement(try g.link(stationary_pan, 5), 0)).origin[2], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 3.2), (try g.relativePlacement(try g.link(port, 5), 0)).origin[2], 1e-9);

    // Connecting the same port also to a moving storey-placed host creates a conflict -> UnsupportedPlacement.
    try o.begin();
    const moving_pan_pl = try c.local(&g, storey_pl, .{ 2, 1, 0 }, null);
    const moving_pan = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 406), 0), boot.owner_history, "MovingPan", moving_pan_pl, 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
    try c.group(&g, false, &testSeedBytes(16, 407), 0, boot.owner_history, boot.storey, moving_pan);
    try c.relation(&g, "IFCRELCONNECTSPORTTOELEMENT", c.gid(&testSeedBytes(16, 408), 0), boot.owner_history, ref(port), ref(moving_pan));
    _ = try o.commit(base);

    try o.begin();
    try t.expectError(error.UnsupportedPlacement, updateStorey(&g, .{ .storey_id = boot.storey, .elevation = 2.0 }));
}

test "updateStorey refuses cross-storey conflicting port hosts and mixed-placement nested port chains" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    // Test both without and with prepared reference index.
    for ([_]bool{ false, true }) |indexed| {
        // 1. Cross-storey conflicting hosts: port connected to moving host in Ground AND stationary host in Upper.
        {
            var store = try authoring.emptyStore(t.allocator, .ifc4);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

            const boot_rand = testSeedBytes(112, 420);
            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{
                .project_name = "CrossConflict",
                .spatial = .{ .site = "S", .building = "B", .storey = "Ground" },
            }, &boot_rand);
            _ = try o.commit(base);

            const st2_rand = testSeedBytes(32, 421);
            try o.begin();
            const upper = (try createStorey(&g, .{
                .building_id = boot.building,
                .name = "Upper",
                .elevation = 3.0,
                .random_bytes = &st2_rand,
            })).id;
            const ground_pl = try g.link(boot.storey, 5);
            const upper_pl = try g.link(upper, 5);
            const ground_pan = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 422), 0), boot.owner_history, "GroundPan", try c.local(&g, ground_pl, .{ 1, 1, 0 }, null), 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
            try c.group(&g, false, &testSeedBytes(16, 423), 0, boot.owner_history, boot.storey, ground_pan);
            const upper_pan = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 424), 0), boot.owner_history, "UpperPan", try c.local(&g, upper_pl, .{ 1, 1, 0 }, null), 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
            try c.group(&g, false, &testSeedBytes(16, 425), 0, boot.owner_history, upper, upper_pan);
            const port = try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 426), 0), boot.owner_history, "Outlet", try c.local(&g, 0, .{ 1, 1.2, 3.2 }, null), 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
            try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 427), 0), boot.owner_history, ref(ground_pan), ctx.list(&.{ref(port)}));
            try c.relation(&g, "IFCRELCONNECTSPORTTOELEMENT", c.gid(&testSeedBytes(16, 428), 0), boot.owner_history, ref(port), ref(upper_pan));
            _ = try o.commit(base);
            if (indexed) try o.ensureReferenceIndexForHelper(base);

            try o.begin();
            try t.expectError(error.UnsupportedPlacement, updateStorey(&g, .{ .storey_id = boot.storey, .elevation = -1.0 }));
            try t.expectApproxEqAbs(@as(f64, 3.2), (try g.relativePlacement(try g.link(port, 5), 0)).origin[2], 1e-9);
            try t.expectApproxEqAbs(@as(f64, 3.0), (try g.relativePlacement(try g.link(upper_pan, 5), 0)).origin[2], 1e-9);
        }

        // 2. Mixed-placement nested port chain: stationary world host (3.0) -> storey-relative port1 (3.2) -> world-relative port2 (3.4).
        {
            var store = try authoring.emptyStore(t.allocator, .ifc4);
            defer store.deinit();
            const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
            var o = edit.EditOverlay.init(t.allocator, 0);
            defer o.deinit();
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

            const boot_rand = testSeedBytes(112, 440);
            try o.begin();
            const boot = try authoring.bootstrap(&o, base, .{
                .project_name = "MixedPortChain",
                .spatial = .{ .site = "S", .building = "B", .storey = "Ground" },
            }, &boot_rand);
            _ = try o.commit(base);

            try o.begin();
            const storey_pl = try g.link(boot.storey, 5);
            const host = try c.createProduct(&g, "IFCSANITARYTERMINAL", c.gid(&testSeedBytes(16, 441), 0), boot.owner_history, "Host", try c.local(&g, 0, .{ 1, 1, 3.0 }, null), 0, &.{ .omitted, .{ .enumeration = "TOILETPAN" } });
            try c.group(&g, false, &testSeedBytes(16, 442), 0, boot.owner_history, boot.storey, host);
            const port1 = try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 443), 0), boot.owner_history, "Port1", try c.local(&g, storey_pl, .{ 1, 1.2, 3.2 }, null), 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
            const port2 = try c.createProduct(&g, "IFCDISTRIBUTIONPORT", c.gid(&testSeedBytes(16, 444), 0), boot.owner_history, "Port2", try c.local(&g, 0, .{ 1, 1.4, 3.4 }, null), 0, &.{ .{ .enumeration = "SOURCE" }, .{ .enumeration = "PIPE" }, .{ .enumeration = "SEWAGE" } });
            try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 445), 0), boot.owner_history, ref(host), ctx.list(&.{ref(port1)}));
            try c.relation(&g, "IFCRELNESTS", c.gid(&testSeedBytes(16, 446), 0), boot.owner_history, ref(port1), ctx.list(&.{ref(port2)}));
            _ = try o.commit(base);
            if (indexed) try o.ensureReferenceIndexForHelper(base);

            try o.begin();
            try t.expectError(error.UnsupportedPlacement, updateStorey(&g, .{ .storey_id = boot.storey, .elevation = -1.0 }));
            try t.expectApproxEqAbs(@as(f64, 3.0), (try g.relativePlacement(try g.link(host, 5), 0)).origin[2], 1e-9);
            try t.expectApproxEqAbs(@as(f64, 3.2), (try g.relativePlacement(try g.link(port1, 5), 0)).origin[2], 1e-9);
            try t.expectApproxEqAbs(@as(f64, 3.4), (try g.relativePlacement(try g.link(port2, 5), 0)).origin[2], 1e-9);
        }
    }
}
