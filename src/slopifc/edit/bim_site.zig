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
const Ownership = struct {
    foreign: bool = false,
    branch_masks: IdMap = .empty,
    direct: std.ArrayList(u64) = .empty,
};

// Index the live placement tree once. Each descendant carries the first
// placement below the storey so a mixed branch can be refused atomically.
fn placementOwners(g: *const Graph, storey: u64, at: u64) !Ownership {
    var out: Ownership = .{};
    if (at == 0) return out;
    var first: IdMap = .empty;
    var sibling: IdMap = .empty;
    for (try g.scanRows(0, 0, &.{"IFCOBJECTPLACEMENT"})) |id| {
        const parent = try g.link(id, 0);
        if (parent == 0) continue;
        try sibling.put(g.a, id, first.get(parent) orelse 0);
        try first.put(g.a, parent, id);
    }
    var branch: IdMap = .empty;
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

    var owners: IdMap = .empty;
    var aggregates: IdMap = .empty;
    var hosts: IdMap = .empty;
    var located: IdMap = .empty;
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
            const root = branch.get(try g.link(id, if (analysis) 9 else 5)) orelse continue;
            if (id != storey) try located.put(g.a, id, root);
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
        var id = entry.key_ptr.*;
        var own = false;
        for (0..64) |_| {
            if (g.isA(id, "IFCBUILDINGSTOREY")) {
                own = id == storey;
                break;
            }
            id = owners.get(id) orelse hosts.get(id) orelse aggregates.get(id) orelse break;
            if (id == 0) return error.AmbiguousParent;
        } else return error.UnsupportedPlacement;
        const root = entry.value_ptr.*;
        if (!own) out.foreign = true;
        if (root == 0 and own) try out.direct.append(g.a, entry.key_ptr.*);
        try out.branch_masks.put(g.a, root, (out.branch_masks.get(root) orelse 0) | (if (own) @as(u64, 1) else 2));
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
    const z = if (at == 0) (if ((try g.attr(id, 9)).kind == .omitted) 0 else try ctx.number(try g.attr(id, 9))) else (try g.relativePlacement(at, try g.link(building, 5))).origin[2];
    return .{ .storey_id = id, .building_id = building, .name = try c.readLabel(g, id, 2), .elevation = z, .shared_placement = (try placementOwners(g, id, at)).foreign };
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
        const owners = try placementOwners(g, i.storey_id, at);
        var f: ctx.Transform = if (at == 0) .{} else try g.relativePlacement(at, parent);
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
fn writeAxes(g: *const Graph, grid: u64, direction: u32, input: anytype, old: []const u64) ![]u64 {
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
    const u = try writeAxes(g, 0, 7, i.u_axes, &.{});
    const v = try writeAxes(g, 0, 8, i.v_axes, &.{});
    const tail = [_]V{ try references(g, u), try references(g, v), .omitted, .omitted };
    const id = try c.createProduct(g, "IFCGRID", c.gid(i.random_bytes, 0), context.owner_history, i.name, try c.local(g, context.placement, .{ 0, 0, i.elevation }, null), 0, tail[0..if (g.base.schema == .ifc2x3) @as(usize, 3) else 4]);
    try c.group(g, false, i.random_bytes, 1, context.owner_history, i.container_id, id);
    return .{ .grid_id = id, .u_axis_ids = u, .v_axis_ids = v };
}
fn updateAxes(g: *const Graph, grid: u64, slot: u32, input: ?[]const GridAxisUpdate) ![]u64 {
    @branchHint(.cold);
    const old = try g.refs(grid, slot);
    const ids = try writeAxes(g, grid, slot, input orelse return old, old);
    try g.set(grid, slot, try references(g, ids));
    for (old) |id| if (std.mem.indexOfScalar(u64, ids, id) == null) {
        if ((try g.holders(id, &.{ "IFCGRID", "IFCVIRTUALGRIDINTERSECTION" })).len != 0) return error.UnsupportedGridAxis;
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
    if (i.elevation) |z| {
        const changes_start = g.o.?.pending.?.changes.items.len;
        const parent = try g.link(old.container_id, 5);
        var f = try g.relativePlacement(try g.link(i.grid_id, 5), parent);
        f.origin[2] = z;
        _ = try c.changePlacement(g, i.grid_id, parent, try placementAxis(g, f), old.shared_placement);
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, &.{});
    }
    return .{ .grid_id = i.grid_id, .u_axis_ids = try updateAxes(g, i.grid_id, 7, i.u_axes), .v_axis_ids = try updateAxes(g, i.grid_id, 8, i.v_axes) };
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
        return .{ b.columns + 1, b.columns * (b.rows + 1), b.columns * b.rows };
    }
    fn sizes(b: Bay) [3]ctx.Vec3 {
        const cols: f64 = @floatFromInt(b.columns);
        const rows: f64 = @floatFromInt(b.rows);
        const w = (b.length - (cols + 1) * b.mw) / cols;
        const h = (b.height - (rows + 1) * b.th) / rows;
        return .{ .{ b.mw, b.md, b.height }, .{ w, b.md, b.th }, .{ w, b.pt, h } };
    }
    fn validate(b: Bay, require_panel_thickness: bool) !void {
        if (b.columns == 0 or b.columns > 64 or b.rows == 0 or b.rows > 32) return error.InvalidDimensions;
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
    if (items.len != 1 or !g.is(items[0], "IFCMAPPEDITEM")) return error.UnsupportedBody;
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
    const placement = try g.link(id, 5);
    const at = try g.transform(placement, parent_at);
    try c.checkAxes(at);
    for (0..3) |j| if (!c.near(shift[j], 0) or !c.near(mapping.origin[j], 0) or !c.near(box.center[j], 0)) return error.UnsupportedBody;
    const origin = at.origin;
    return .{ .id = id, .origin = origin, .size = .{ box.w, box.d, box.h }, .item = box.item, .map = map, .mapped_item = items[0], .definition = definition, .shape = shapes[0], .placement = placement };
}
const Assembly = struct { refs: IdMap, reuse: [3]bool, info: Curtain, rel: u64, children: [3][]const u64, maps: [3]u64, styles: [3][]const V };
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
    const columns: u32 = @intCast(groups[0].items.len - 1);
    if (groups[1].items.len < 2 * @as(usize, columns) or groups[1].items.len % columns != 0) return error.UnsupportedBody;
    const rows: u32 = @intCast(groups[1].items.len / columns - 1);
    const mullion = groups[0].items[0];
    const last = groups[0].items[columns];
    const length = last.origin[0] + mullion.size[0] / 2;
    const panel_thickness = if (groups[2].items.len > 0) groups[2].items[0].size[1] else 0;
    const b: Bay = .{ .columns = columns, .rows = rows, .length = length, .height = max_height, .mw = mullion.size[0], .md = mullion.size[1], .th = groups[1].items[0].size[2], .pt = panel_thickness };
    try b.validate(groups[2].items.len > 0);
    const counts = b.counts();
    const bay_sizes = b.sizes();
    var children: [3][]const u64 = undefined;
    var styles: [3][]const V = undefined;
    var maps: [3]u64 = .{ 0, 0, 0 };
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
    if (groups[2].items.len > 0) {
        const group = groups[2];
        const size = bay_sizes[2];
        const bay_w = bay_sizes[1][0];
        const bay_h = bay_sizes[2][2];
        const col_pitch = bay_w + b.mw;
        const row_pitch = bay_h + b.th;
        maps[2] = group.items[0].map;
        styles[2] = if (options.check_sharing) try c.stylesOf(g, group.items[0].item) else &.{};
        for (group.items) |ch| {
            for (ch.size, size) |s, d| if (!c.near(s, d)) return error.UnsupportedBody;
            if (ch.map != maps[2]) return error.UnsupportedBody;
            const col_f = (ch.origin[0] - b.mw - bay_w / 2) / col_pitch;
            const row_f = (ch.origin[2] - b.th) / row_pitch;
            if (!std.math.isFinite(col_f) or !std.math.isFinite(row_f) or col_f < -0.5 or row_f < -0.5) return error.UnsupportedBody;
            const col_i: i64 = @intFromFloat(@round(col_f));
            const row_i: i64 = @intFromFloat(@round(row_f));
            if (col_i < 0 or col_i >= columns or row_i < 0 or row_i >= rows) return error.UnsupportedBody;
            const col: usize = @intCast(col_i);
            const row: usize = @intCast(row_i);
            for (ch.origin, b.originAt(2, col, row)) |v, expected| if (!c.near(v, expected)) return error.UnsupportedBody;
            const slot = col * rows + row;
            if (plate_grid[slot] != 0) return error.UnsupportedBody;
            plate_grid[slot] = ch.id;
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
        for (groups, maps) |group, map| {
            if (map == 0) continue;
            const source = try g.link(map, 1);
            for (group.items) |ch| for ([_]u64{ map, source, ch.mapped_item, ch.shape, ch.definition, ch.placement }) |target_id| {
                try refs.put(g.a, target_id, 0);
                lowest = @min(lowest, target_id);
            };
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
        for (groups, maps, &reuse) |group, map, *private| {
            if (map == 0) {
                private.* = false;
                continue;
            }
            private.* = refs.get(map).? == group.items.len and refs.get(try g.link(map, 1)).? == 1;
            for (group.items) |ch| {
                if (refs.get(ch.placement).? != 1 or try g.link(ch.placement, 0) != at) shared_at = true;
                if (refs.get(ch.definition).? != 1 or refs.get(ch.shape).? != 1 or refs.get(ch.mapped_item).? != 1) private.* = false;
            }
        }
    } else if (options.shape_aspect_targets) |targets| {
        for (all.items) |ch| if (targets.contains(ch.definition)) return error.UnsupportedBody;
    } else {
        for (all.items) |ch| if ((try g.related(ch.definition, "IFCSHAPEASPECT")).len != 0) return error.UnsupportedBody;
    }
    const start = frame.origin;
    const x = frame.axes[0];
    return .{ .refs = refs, .reuse = reuse, .rel = rel, .children = children, .maps = maps, .styles = styles, .info = .{ .curtain_wall_id = id, .storey_id = storey, .start_local = start[0..2].*, .end_local = .{ start[0] + length * x[0], start[1] + length * x[1] }, .base_z = start[2], .length = length, .height = b.height, .columns = columns, .rows = rows, .mullion_width = b.mw, .mullion_depth = b.md, .transom_height = b.th, .panel_thickness = b.pt, .member_ids = try std.mem.concat(g.a, u64, &.{ children[0], children[1] }), .plate_ids = plate_ids, .shared_placement = shared_at } };
}
pub fn recognizeCurtainWall(g: *const Graph, id: u64) !Curtain {
    @branchHint(.cold);
    return (try assembly(g, id)).info;
}
pub fn recognizeCurtainWallWithOptions(g: *const Graph, id: u64, options: CurtainRecognizeOptions) !Curtain {
    @branchHint(.cold);
    return (try assemblyWithOptions(g, id, options)).info;
}

fn writeCurtain(g: *const Graph, i: CurtainWallInput, old: ?Assembly) !CurtainWallIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    if (!g.isA(i.storey_id, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const context = try ctx.resolveWithOwner(g, i.storey_id, i.owner_history);
    const frame = try c.layout(i.start, i.end, i.base_z, i.mullion_width, i.height);
    const b: Bay = .{ .columns = i.columns, .rows = i.rows, .length = frame.length, .height = i.height, .mw = i.mullion_width, .md = i.mullion_depth, .th = i.transom_height, .pt = i.panel_thickness };
    const counts = b.counts();
    const old_cols: usize = if (old) |a| a.info.columns else 0;
    const old_rows: usize = if (old) |a| a.info.rows else 0;
    const new_cols: usize = i.columns;
    const new_rows: usize = i.rows;
    var new_counts: [3]usize = counts;
    var active_counts: [3]usize = counts;
    if (old) |a| {
        const kept_cols = @min(old_cols, new_cols);
        const kept_rows = @min(old_rows, new_rows);
        new_counts[0] = (new_cols + 1) -| (old_cols + 1);
        new_counts[1] = counts[1] - kept_cols * @min(old_rows + 1, new_rows + 1);
        var kept_plates: usize = 0;
        for (0..kept_cols) |col| for (0..kept_rows) |row| {
            if (a.children[2][col * old_rows + row] != 0) kept_plates += 1;
        };
        new_counts[2] = counts[2] - kept_cols * kept_rows;
        active_counts[2] = kept_plates + new_counts[2];
    }
    try b.validate(active_counts[2] > 0);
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
    var pairs: [3]deps.safe_delete.Replacement = undefined;
    var pair_count: usize = 0;
    const styles: [3][]const V = if (old) |a| .{
        a.styles[0],
        a.styles[1],
        if (a.maps[2] != 0) a.styles[2] else if (active_counts[2] > 0) try g.a.dupe(V, &.{try c.style(g, i.glass_rgba orelse .{ 0.55, 0.78, 0.9, 0.35 })}) else &.{},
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
                        const pid = a.children[2][col * old_rows + row];
                        if (pid != 0) try removed.append(g.a, pid);
                    }
                };
            },
            else => unreachable,
        };
        if (active_counts[k] == 0) continue;
        const size = sizes[k];
        const solid = try c.box(g, .{ 0, 0, 0 }, size[0], size[1], size[2]);
        try c.applyStyle(g, solid, styles[k]);
        const reuse_map = if (old) |a| a.reuse[k] else false;
        if (!reuse_map or new_counts[k] > 0) {
            if (origin_pt == 0) origin_pt = try c.point(g, &.{ 0, 0, 0 });
            if (!reuse_map and ident == 0) ident = try g.create("IFCAXIS2PLACEMENT3D", &.{ ref(origin_pt), .omitted, .omitted });
            if (transform == 0) transform = try g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ref(origin_pt), .omitted, .omitted });
        }
        const map = if (reuse_map) retained: {
            const existing_map = old.?.maps[k];
            const mapped_rep = try g.link(existing_map, 1);
            const old_items = try g.refs(mapped_rep, 3);
            if (old_items.len == 1 and old_items[0] != solid) {
                pairs[pair_count] = .{ .old = old_items[0], .new = solid };
                pair_count += 1;
            }
            try g.set(mapped_rep, 3, ctx.list(&.{ref(solid)}));
            break :retained existing_map;
        } else try g.create("IFCREPRESENTATIONMAP", &.{ ref(ident), try c.body(g, 0, context.body_context, &.{ref(solid)}) });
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
            const rep = if (previous != 0 and reuse_map) try g.link(previous, 6) else make: {
                const private = if (previous != 0 and old.?.refs.get(try g.link(previous, 6)).? == 1) previous else 0;
                const item = try g.create("IFCMAPPEDITEM", &.{ ref(map), ref(transform) });
                const shape = shape: {
                    if (private != 0) {
                        const original = (try g.refs(try g.link(private, 6), 2))[0];
                        if (old.?.refs.get(original).? == 1) {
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
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, pairs[0..pair_count]);
    } else try c.relation(g, "IFCRELAGGREGATES", c.gid(i.random_bytes, 2), context.owner_history, ref(id), refs);
    if (removed.items.len > 0) {
        var result = try deps.safe_delete.removeProducts(g.o.?, g.base, removed.items, .{ .staged = true, .relationships = true, .cascade_dependents = false }, g.a);
        result.deinit(g.a);
    }
    return .{ .curtain_wall_id = id, .member_ids = children.items[0 .. counts[0] + counts[1]], .plate_ids = children.items[counts[0] + counts[1] ..] };
}
pub fn createCurtainWall(g: *const Graph, i: CurtainWallInput) !CurtainWallIds {
    @branchHint(.cold);
    return writeCurtain(g, i, null);
}
pub fn updateCurtainWall(g: *const Graph, i: CurtainWallUpdate) !CurtainWallIds {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    const a = try assembly(g, i.curtain_wall_id);
    const p = a.info;
    if (i.panel_thickness) |pt| try c.positive(&.{pt});
    if (i.name) |n| {
        try validateName(g.base.schema, n);
        try g.set(p.curtain_wall_id, 2, str(n));
    }
    return writeCurtain(g, .{ .storey_id = p.storey_id, .start = i.start orelse p.start_local, .end = i.end orelse p.end_local, .base_z = i.base_z orelse p.base_z, .height = i.height orelse p.height, .columns = i.columns orelse p.columns, .rows = i.rows orelse p.rows, .mullion_width = i.mullion_width orelse p.mullion_width, .mullion_depth = i.mullion_depth orelse p.mullion_depth, .transom_height = i.transom_height orelse p.transom_height, .panel_thickness = i.panel_thickness orelse p.panel_thickness, .name = i.name orelse "", .random_bytes = i.random_bytes orelse &.{} }, a);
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
