//! Storey-local planar arrangement for a clicked room. Edges carry their source
//! through splitting and welding so simplified faces retain their wall IDs.
const std = @import("std");
const c = @import("bim_common.zig");
const ctx = @import("authoring_context.zig");
const wall = @import("bim_wall.zig");
const site = @import("bim_site.zig");
const XY = c.XY;
const Graph = ctx.Graph;
const Alloc = std.mem.Allocator;
const max_raw_edges = 2048;
const max_split_segments = 16384;
pub const RoomDetectInput = struct { storey_id: u64, point: XY, snap_tolerance: ?f64 = null, include_curtain_walls: bool = true, extra_lines: []const [2]XY = &.{} };
const Result = struct { storey_id: u64, outline: c.Ring, area: f64, wall_ids: []const u64, recommended_height: f64 };
const Segment = struct {
    a: XY,
    b: XY,
    owner: u64,
    height: f64,
    group: usize,
    fn minX(s: Segment) f64 {
        return @min(s.a[0], s.b[0]);
    }
    fn ordered(_: void, a: Segment, b: Segment) bool {
        return a.minX() < b.minX();
    }
};
fn dist(a: XY, b: XY) f64 {
    const d = c.sub(a, b);
    return std.math.hypot(d[0], d[1]);
}
fn projection(p: XY, s: Segment) f64 {
    const d = c.sub(s.b, s.a);
    const len = c.dot(d, d);
    return if (len == 0) 0 else c.dot(c.sub(p, s.a), d) / len;
}
fn interp(s: Segment, t: f64) XY {
    return if (t >= 1) s.b else if (t <= 0) s.a else c.advance(s.a, c.sub(s.b, s.a), t);
}
fn append(a: Alloc, segs: *std.ArrayList(Segment), pts: c.Ring, id: u64, h: f64, click: XY, eps: f64, closed: bool) !void {
    if (closed and c.rings.inside(pts, click)) return error.PointInsideWall;
    const count = if (closed) pts.len else pts.len - 1;
    if (segs.items.len + count > max_raw_edges) return error.RoomBoundaryTooComplex;
    const group = segs.items.len;
    for (0..count) |k| {
        const s = Segment{ .a = pts[k], .b = pts[(k + 1) % pts.len], .owner = id, .height = h, .group = group };
        if (dist(click, interp(s, projection(click, s))) <= eps) return error.PointInsideWall;
        try segs.append(a, s);
    }
}
fn lex(a: XY, b: XY) bool {
    return a[0] < b[0] or a[0] == b[0] and a[1] < b[1];
}
noinline fn snap(segs: []Segment, tol: f64, weld_eps: f64) void {
    for (segs, 0..) |s, k| {
        if (s.owner == 0) continue;
        var vertex = s.a;
        var edge = s.a;
        var dv = std.math.inf(f64);
        var de = dv;
        for (segs) |other| {
            if (other.group == s.group) continue;
            for ([2]XY{ other.a, other.b }) |v| {
                const d = dist(s.a, v);
                if (d < dv or d == dv and lex(v, vertex)) {
                    dv = d;
                    vertex = v;
                }
            }
            const q = interp(other, projection(s.a, other));
            const d = dist(q, s.a);
            if (d < de or d == de and lex(q, edge)) {
                de = d;
                edge = q;
            }
        }
        if (de <= weld_eps) continue;
        const to = if (dv <= tol) vertex else if (de <= tol) edge else continue;
        segs[k].a = to;
        var prev = if (k > s.group) k - 1 else k;
        if (k == s.group) while (prev + 1 < segs.len and segs[prev + 1].group == s.group) {
            prev += 1;
        };
        segs[prev].b = to;
    }
}
const Part = struct {
    u: usize,
    v: usize,
    owner: u64,
    height: f64,
    fn less(_: void, a: Part, b: Part) bool {
        return a.u < b.u or a.u == b.u and a.v < b.v;
    }
};
const Vertex = struct {
    pt: XY,
    slot: usize,
    fn less(_: void, a: Vertex, b: Vertex) bool {
        return lex(a.pt, b.pt);
    }
};
fn cut(a: Alloc, cuts: *std.ArrayList(f64), t: f64, eps: f64, total: *usize) !void {
    if (!(t > eps and t < 1 - eps)) return;
    for (cuts.items) |v| if (@abs(t - v) <= eps) return;
    if (total.* >= max_split_segments) return error.RoomBoundaryTooComplex;
    total.* += 1;
    try cuts.append(a, t);
}
noinline fn split(a: Alloc, segs: []Segment, eps: f64, vertices: *std.ArrayList(Vertex), parts: *std.ArrayList(Part)) !void {
    std.sort.heap(Segment, segs, {}, Segment.ordered);
    const cuts = try a.alloc(std.ArrayList(f64), segs.len);
    @memset(cuts, .empty);
    var total = segs.len;
    for (segs, 0..) |s, j| {
        const d = c.sub(s.b, s.a);
        const len = dist(s.a, s.b);
        if (len <= eps) continue;
        for (segs[j + 1 ..], j + 1..) |o, k| {
            if (o.minX() > @max(s.a[0], s.b[0]) + eps) break;
            if (@min(s.a[1], s.b[1]) > @max(o.a[1], o.b[1]) + eps or @max(s.a[1], s.b[1]) + eps < @min(o.a[1], o.b[1])) continue;
            const e = c.sub(o.b, o.a);
            const other = dist(o.a, o.b);
            if (other <= eps) continue;
            const r = c.sub(o.a, s.a);
            const cross = c.cross(d, e);
            if (@abs(cross) > 1e-12 * len * other) {
                const t = c.cross(r, e) / cross;
                const u = c.cross(r, d) / cross;
                if (t < -eps / len or t > 1 + eps / len or u < -eps / other or u > 1 + eps / other) continue;
                try cut(a, &cuts[j], t, eps / len, &total);
                try cut(a, &cuts[k], u, eps / other, &total);
            } else if (@abs(c.cross(d, r)) <= eps * len) {
                for ([2]XY{ o.a, o.b }) |v| try cut(a, &cuts[j], projection(v, s), eps / len, &total);
                for ([2]XY{ s.a, s.b }) |v| try cut(a, &cuts[k], projection(v, o), eps / other, &total);
            }
        }
    }
    for (segs, cuts) |s, *params| {
        try params.append(a, 1);
        std.sort.heap(f64, params.items, {}, std.sort.asc(f64));
        var prev = s.a;
        for (params.items) |t| {
            const next = interp(s, t);
            const u = vertices.items.len;
            try vertices.appendSlice(a, &.{ .{ .pt = prev, .slot = u }, .{ .pt = next, .slot = u + 1 } });
            try parts.append(a, .{ .u = u, .v = u + 1, .owner = s.owner, .height = s.height });
            prev = next;
        }
    }
}
const Edge = struct {
    u: usize,
    v: usize,
    owners: []Part,
    skip: bool = false,
    live: bool = true,
    fn other(e: Edge, u: usize) usize {
        return if (u == e.u) e.v else e.u;
    }
};
const Node = struct { pt: XY, adj: std.ArrayList(usize) = .empty };
const Order = struct {
    u: usize,
    nodes: []Node,
    edges: []Edge,
    fn less(o: Order, i: usize, j: usize) bool {
        const p = o.nodes[o.u].pt;
        const a = c.sub(o.nodes[o.edges[i].other(o.u)].pt, p);
        const b = c.sub(o.nodes[o.edges[j].other(o.u)].pt, p);
        return std.math.atan2(a[1], a[0]) < std.math.atan2(b[1], b[0]);
    }
};
noinline fn weld(g: *const Graph, vs: []Vertex, parts: []Part, eps: f64, nodes: *std.ArrayList(Node), edges: *std.ArrayList(Edge)) !void {
    const mapping = try g.a.alloc(usize, vs.len);
    std.sort.heap(Vertex, vs, {}, Vertex.less);
    var left: usize = 0;
    for (vs) |v| {
        while (left < nodes.items.len and nodes.items[left].pt[0] < v.pt[0] - eps) left += 1;
        mapping[v.slot] = for (nodes.items[left..], left..) |n, k| {
            if (dist(n.pt, v.pt) <= eps) break k;
        } else blk: {
            try nodes.append(g.a, .{ .pt = v.pt });
            break :blk nodes.items.len - 1;
        };
    }
    for (parts) |*p| {
        const u = mapping[p.u];
        const v = mapping[p.v];
        p.u = @min(u, v);
        p.v = @max(u, v);
    }
    std.sort.heap(Part, parts, {}, Part.less);
    var start: usize = 0;
    while (start < parts.len) {
        const p = parts[start];
        var end = start + 1;
        while (end < parts.len and parts[end].u == p.u and parts[end].v == p.v) end += 1;
        if (p.u != p.v) {
            const idx = edges.items.len;
            try edges.append(g.a, .{ .u = p.u, .v = p.v, .owners = parts[start..end] });
            try nodes.items[p.u].adj.append(g.a, idx);
            try nodes.items[p.v].adj.append(g.a, idx);
        }
        start = end;
    }
    var queue: std.ArrayList(usize) = .empty;
    for (nodes.items, 0..) |n, i| if (n.adj.items.len == 1) {
        try queue.append(g.a, i);
    };
    while (queue.pop()) |u| {
        const adj = &nodes.items[u].adj;
        if (adj.items.len != 1) continue;
        const k = adj.pop().?;
        edges.items[k].live = false;
        const v = edges.items[k].other(u);
        const other = &nodes.items[v].adj;
        _ = other.swapRemove(std.mem.indexOfScalar(usize, other.items, k).?);
        if (other.items.len == 1) try queue.append(g.a, v);
    }
    for (nodes.items, 0..) |n, u| std.sort.heap(usize, n.adj.items, Order{ .u = u, .nodes = nodes.items, .edges = edges.items }, Order.less);
}
noinline fn face(g: *const Graph, i: RoomDetectInput, scale: f64, nodes: []Node, edges: []Edge) !Result {
    for (0..65) |_| {
        var first: ?usize = null;
        var hit = std.math.inf(f64);
        var slope = hit;
        for (edges, 0..) |e, k| {
            if (!e.live or e.skip) continue;
            const a = nodes[e.u].pt;
            const b = nodes[e.v].pt;
            if ((a[1] > i.point[1]) == (b[1] > i.point[1])) continue;
            // At a shared vertex, compare intersections at y + infinitesimal.
            const dx = (b[0] - a[0]) / (b[1] - a[1]);
            const x = if (a[1] == i.point[1]) a[0] else if (b[1] == i.point[1]) b[0] else a[0] + (i.point[1] - a[1]) * dx;
            if (x > i.point[0] and (x < hit or x == hit and dx < slope)) {
                first = k;
                hit = x;
                slope = dx;
            }
        }
        const initial = first orelse return error.OpenRoomBoundary;
        const e = edges[initial];
        const start = if (nodes[e.u].pt[1] < nodes[e.v].pt[1]) e.u else e.v;
        var u = start;
        var k = initial;
        var cycle: std.ArrayList(XY) = .empty;
        var path: std.ArrayList(usize) = .empty;
        while (true) {
            if (path.items.len >= 2 * edges.len) return error.DegenerateRoomBoundary;
            try cycle.append(g.a, nodes[u].pt);
            try path.append(g.a, k);
            u = edges[k].other(u);
            const adj = nodes[u].adj.items;
            const idx = std.mem.indexOfScalar(usize, adj, k).?;
            k = adj[if (idx == 0) adj.len - 1 else idx - 1];
            if (u == start and k == initial) break;
        }
        if (c.rings.signedArea2(cycle.items) <= 0 or !c.rings.inside(cycle.items, i.point)) {
            for (path.items) |j| edges[j].skip = true;
            continue;
        }
        var ids: std.ArrayList(u64) = .empty;
        var height = std.math.inf(f64);
        for (path.items) |j| for (edges[j].owners) |p| if (p.owner != 0) {
            if (std.mem.indexOfScalar(u64, ids.items, p.owner) == null) try ids.append(g.a, p.owner);
            height = @min(height, p.height);
        };
        var outline: std.ArrayList(XY) = .empty;
        for (cycle.items, 0..) |p, j| {
            const a = cycle.items[(j + cycle.items.len - 1) % cycle.items.len];
            const b = cycle.items[(j + 1) % cycle.items.len];
            if (c.rings.pointSegment(p, a, b) > 1e-6 / scale) try outline.append(g.a, p);
        }
        const min_room_edge = 0.001 / scale;
        if (outline.items.len < 3) return error.DegenerateRoomBoundary;
        for (outline.items, 0..) |p, j| {
            const q = outline.items[(j + 1) % outline.items.len];
            if (!(dist(p, q) >= min_room_edge)) return error.DegenerateRoomBoundary;
        }
        c.rings.validate(g.a, &.{outline.items}, scale) catch |err| return if (err == error.OutOfMemory) err else error.DegenerateRoomBoundary;
        std.sort.heap(u64, ids.items, {}, std.sort.asc(u64));
        return .{ .storey_id = i.storey_id, .outline = outline.items, .area = c.rings.signedArea2(outline.items) / 2, .wall_ids = ids.items, .recommended_height = if (ids.items.len == 0) 3 / scale else height };
    }
    return error.RoomBoundaryTooComplex;
}
const ParentState = union(enum) {
    none,
    resolved: u64,
    err: anyerror,
};
const Candidate = struct {
    parent: ParentState = .none,
    seen_rel: u64 = 0,
    use_sorted: bool = false,
};

fn resolveContainmentParents(
    g: *const Graph,
    candidates: *std.AutoHashMapUnmanaged(u64, Candidate),
    rels: []const u64,
    for_sorted: bool,
) !void {
    var matched_in_r: std.ArrayList(u64) = .empty;
    for (rels) |r| {
        const record = g.lookup(r) orelse continue;
        const body = g.bytes(record);
        var touches_candidate = false;
        var pre = c.deps.ref_scan.Scanner.init(body);
        while (pre.next()) |member| {
            if (candidates.get(member)) |st| if (st.use_sorted == for_sorted and st.parent != .err) {
                touches_candidate = true;
                break;
            };
        }
        if (!touches_candidate) continue;

        const attr4 = g.attr(r, 4) catch |err| {
            if (err == error.OutOfMemory) return err;
            var raw = c.deps.ref_scan.Scanner.init(body);
            while (raw.next()) |member| if (candidates.getPtr(member)) |st| {
                if (st.use_sorted == for_sorted and st.parent != .err) st.parent = .{ .err = err };
            };
            continue;
        };
        var it = attr4.refs() catch |err| {
            if (err == error.OutOfMemory) return err;
            var raw = c.deps.ref_scan.Scanner.init(body);
            while (raw.next()) |member| if (candidates.getPtr(member)) |st| {
                if (st.use_sorted == for_sorted and st.parent != .err) st.parent = .{ .err = err };
            };
            continue;
        };
        matched_in_r.clearRetainingCapacity();
        var list_err: ?anyerror = null;
        while (it.next() catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            list_err = err;
            break :blk null;
        }) |member| {
            if (candidates.getPtr(member)) |st| if (st.use_sorted == for_sorted and st.parent != .err and st.seen_rel != r) {
                st.seen_rel = r;
                try matched_in_r.append(g.a, member);
            };
        }
        if (list_err) |err| {
            var raw = c.deps.ref_scan.Scanner.init(body);
            while (raw.next()) |member| if (candidates.getPtr(member)) |st| {
                if (st.use_sorted == for_sorted and st.parent != .err) st.parent = .{ .err = err };
            };
            continue;
        }
        var link_loaded = false;
        var link_result: anyerror!u64 = 0;
        for (matched_in_r.items) |member| {
            const st = candidates.getPtr(member).?;
            switch (st.parent) {
                .err => {},
                .resolved => st.parent = .{ .err = error.AmbiguousParent },
                .none => {
                    if (!link_loaded) {
                        link_result = g.link(r, 5);
                        link_loaded = true;
                    }
                    if (link_result) |parent_id| {
                        if (parent_id != 0) st.parent = .{ .resolved = parent_id };
                    } else |err| {
                        if (err == error.OutOfMemory) return err;
                        st.parent = .{ .err = err };
                    }
                },
            }
        }
    }
}

pub noinline fn detectRoomBoundary(g: *const Graph, i: RoomDetectInput) !Result {
    if (!g.isA(i.storey_id, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const context = try ctx.resolve(g, i.storey_id);
    const scale = context.metres_per_unit;
    try c.deps.construct.finite(&i.point);
    const tol = i.snap_tolerance orelse 0.005 / scale;
    const eps = 0.001 / scale;
    if (!(tol >= 0 and tol <= 0.05 / scale)) return error.InvalidDimensions;
    // Scan containment relationships once to gather candidate walls/curtain walls
    // on this storey AND mirror Graph.parent()'s exact per-candidate validation
    // order (file/scanRows order when unindexed or read-only; ascending relation
    // ID order when covered by a prepared overlay reference index), while
    // skipping unrelated rows with zero overhead and zero errors.
    var candidates: std.AutoHashMapUnmanaged(u64, Candidate) = .empty;
    var ids: std.ArrayList(u64) = .empty;
    var has_sorted = false;
    var has_unsorted = false;
    const containment_rels = try g.scanRows(0, 0, &.{"IFCRELCONTAINEDINSPATIALSTRUCTURE"});
    for (containment_rels) |r| {
        const record = g.lookup(r) orelse continue;
        if (!c.deps.ref_scan.contains(g.bytes(record), i.storey_id)) continue;
        if (try g.link(r, 5) == i.storey_id) {
            for (try g.refs(r, 4)) |id| if (g.isA(id, "IFCWALL") or i.include_curtain_walls and g.isA(id, "IFCCURTAINWALL")) {
                const gop = try candidates.getOrPut(g.a, id);
                if (!gop.found_existing) {
                    const use_sorted = if (g.o) |o|
                        if (o.reference_index) |*index| index.coversTarget(g.base, id) else false
                    else
                        false;
                    if (use_sorted) has_sorted = true else has_unsorted = true;
                    gop.value_ptr.* = .{ .use_sorted = use_sorted };
                    try ids.append(g.a, id);
                }
            };
        }
    }
    if (has_unsorted) try resolveContainmentParents(g, &candidates, containment_rels, false);
    if (has_sorted) {
        std.sort.heap(u64, containment_rels, {}, std.sort.asc(u64));
        try resolveContainmentParents(g, &candidates, containment_rels, true);
    }
    std.sort.heap(u64, ids.items, {}, std.sort.asc(u64));
    // Index all IfcShapeAspect reference targets once per query so unrelated
    // shape aspects never trigger repeated per-wall model scans.
    var shape_aspect_targets: c.ShapeAspectTargets = .empty;
    for (try g.scanRows(0, 0, &.{"IFCSHAPEASPECT"})) |aspect_id| {
        const record = g.lookup(aspect_id) orelse continue;
        var scan = c.deps.ref_scan.Scanner.init(g.bytes(record));
        while (scan.next()) |target_id| try shape_aspect_targets.put(g.a, target_id, {});
    }
    var segs: std.ArrayList(Segment) = .empty;
    for (ids.items) |id| {
        const storey_err: ?anyerror = switch (candidates.get(id).?.parent) {
            .resolved => |p| if (p == i.storey_id) null else error.AmbiguousParent,
            .none => error.MissingParent,
            .err => |e| e,
        };
        if (g.isA(id, "IFCWALL")) {
            if (wall.recognizeWallWithOptions(g, id, .{
                .check_sharing = false,
                .check_voids = false,
                .known_storey = i.storey_id,
                .known_storey_placement = context.placement,
                .storey_error = storey_err,
                .shape_aspect_targets = &shape_aspect_targets,
            })) |w| {
                if (tol >= w.thickness / 4) return error.InvalidDimensions;
                try append(g.a, &segs, &w.corners(), id, w.height, i.point, eps, true);
            } else |err| {
                if (err != error.NonRectangularProfile and err != error.UnsupportedBody) return err;
                const sweep = try c.readPolygonBodyChecked(g, id, true, &shape_aspect_targets);
                if (sweep.loops.len != 1) return error.UnsupportedBody;
                if (storey_err) |e| return e;
                const f = (try g.relativePlacement(try g.link(id, 5), context.placement)).compose(sweep.frame);
                if (!c.near(f.axes[2][2], 1)) return error.NonVerticalExtrusion;
                const pts = try g.a.alloc(XY, sweep.loops[0].len);
                for (sweep.loops[0], pts) |pt, *out| out.* = f.compose(.{ .origin = .{ pt[0], pt[1], 0 } }).origin[0..2].*;
                try append(g.a, &segs, pts, id, sweep.depth, i.point, eps, true);
            }
        } else {
            const w = try site.recognizeCurtainWallWithOptions(g, id, .{
                .check_sharing = false,
                .known_storey = i.storey_id,
                .known_storey_placement = context.placement,
                .storey_error = storey_err,
                .shape_aspect_targets = &shape_aspect_targets,
            });
            if (tol >= w.mullion_depth / 4) return error.InvalidDimensions;
            const d = c.sub(w.end_local, w.start_local);
            const v: XY = .{ -d[1] / w.length, d[0] / w.length };
            const h = w.mullion_depth / 2;
            try append(g.a, &segs, &.{ c.advance(w.start_local, v, -h), c.advance(w.end_local, v, -h), c.advance(w.end_local, v, h), c.advance(w.start_local, v, h) }, id, w.height, i.point, eps, true);
        }
    }
    for (i.extra_lines) |line| {
        for (line) |pt| try c.deps.construct.finite(&pt);
        try append(g.a, &segs, &line, 0, 0, i.point, eps, false);
    }
    if (tol > 0) snap(segs.items, tol, 1e-6 / scale);
    var vs: std.ArrayList(Vertex) = .empty;
    var parts: std.ArrayList(Part) = .empty;
    try split(g.a, segs.items, 1e-6 / scale, &vs, &parts);
    var nodes: std.ArrayList(Node) = .empty;
    var edges: std.ArrayList(Edge) = .empty;
    try weld(g, vs.items, parts.items, 1e-6 / scale, &nodes, &edges);
    return face(g, i, scale, nodes.items, edges.items);
}
