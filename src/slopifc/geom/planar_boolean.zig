//! Regularized booleans of closed polyhedra as one planar arrangement.
//!
//! All operands enter together, so a wall with fifty openings is a single
//! evaluation instead of fifty cuts of an ever more fragmented mesh:
//!
//!   1. Weld every vertex and give coplanar triangles one shared plane. Only
//!      the outline of each solid's faces in a plane survives.
//!   2. Intersect the faces of crossing planes, then split all segments where
//!      they cross or pass a vertex, until nothing changes. Faces that meet
//!      now share their edges exactly.
//!   3. The segments divide each plane into regions. Winding numbers in front
//!      of and behind a region say whether it bounds the result.
//!   4. Join the regions that do into whole faces and triangulate those.
//!
//! One tolerance decides what coincides. It exceeds the rounding of the f32
//! mesh the result is stored in, so grazing and misaligned faces either merge
//! or stay a storable distance apart. All scratch belongs to the caller's arena.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const vec = geom.vec;
const triangulate = @import("face_triangulation.zig").triangulate;
const V = vec.Vec3;
const P = [2]f64;
const A = std.mem.Allocator;
const Tri = [3]u32;
const Solid = geom.taxonomy.Faceted;
const none = std.math.maxInt(u32);

pub const Op = enum {
    join,
    intersect,
    subtract,

    fn keeps(op: Op, left: bool, right: bool) bool {
        return switch (op) {
            .join => left or right,
            .intersect => left and right,
            .subtract => left and !right,
        };
    }
};
pub const Error = error{ OutOfMemory, BooleanOperationFailed };

/// Shared by every evaluation of one item, so a hostile model stays bounded.
pub const Budget = struct {
    /// Backs the memory of an evaluation, which is released when it ends.
    scratch: A,
    work: usize = 400_000_000,

    pub fn charge(self: *Budget, count: usize) Error!void {
        if (count > self.work) {
            self.work = 0;
            return error.BooleanOperationFailed;
        }
        self.work -= count;
    }
};

pub const Box = struct {
    lo: V = @splat(std.math.inf(f64)),
    hi: V = @splat(-std.math.inf(f64)),

    pub fn of(points: []const V) Box {
        var b: Box = .{};
        for (points) |p| b.add(p);
        return b;
    }

    pub fn add(b: *Box, p: V) void {
        for (0..3) |i| {
            b.lo[i] = @min(b.lo[i], p[i]);
            b.hi[i] = @max(b.hi[i], p[i]);
        }
    }

    pub fn merge(b: *Box, c: Box) void {
        for (0..3) |i| {
            b.lo[i] = @min(b.lo[i], c.lo[i]);
            b.hi[i] = @max(b.hi[i], c.hi[i]);
        }
    }

    /// Whether the boxes share more than `gap` along every axis. A negative
    /// gap accepts boxes that are up to that far apart.
    pub fn overlaps(b: Box, c: Box, gap: f64) bool {
        for (0..3) |i| if (@min(b.hi[i], c.hi[i]) - @max(b.lo[i], c.lo[i]) <= gap) return false;
        return true;
    }
};

/// Pairs of cutters in one arrangement whose boxes may overlap. A thousand
/// windows never meet, but the cutters of a long chain can all cross each other
/// outside the solid they cut, which would take quadratic work.
const meetings = 2000;

/// The union of `left`, combined with the union of `right`. Every operand is a
/// closed, outward oriented boundary. No triangles means an empty result, which
/// belongs to `a`.
pub fn evaluate(a: A, budget: *Budget, left: []const Solid, right: []const Solid, op: Op) Error!Solid {
    // The result reaches no further than the left side, except in a union.
    var measure: Measure = .{};
    for (left) |s| _ = measure.add(s);
    if (op == .join) for (right) |s| {
        _ = measure.add(s);
    };
    const eps = tolerance(measure.extent);
    if (measure.volume == 0) return .{ .verts = &.{}, .tris = &.{} };
    // Too thin for its distance from the origin: its faces would merge.
    if (!(eps * measure.area < 0.25 * measure.volume)) return error.BooleanOperationFailed;
    // A cutter that only touches the left side cannot remove volume.
    var cutters: std.ArrayList(Solid) = .empty;
    for (right) |s| {
        if (op == .join or measure.box.overlaps(.of(s.verts), eps)) try cutters.append(a, s);
    }
    if (op == .intersect and cutters.items.len == 0) return .{ .verts = &.{}, .tris = &.{} };
    if (op == .subtract) {
        var count = try together(a, budget, cutters.items);
        var others = cutters.items[count..];
        if (others.len > 0) {
            var rest = try evaluate(a, budget, left, cutters.items[0..count], .subtract);
            while (others.len > 0) : (others = others[count..]) {
                count = try together(a, budget, others);
                rest = try evaluate(a, budget, &.{rest}, others[0..count], .subtract);
            }
            return rest;
        }
    }
    return settle(a, budget, eps, left, cutters.items, op, false);
}

/// A coarser tolerance can absorb detail that is too fine to separate
/// consistently. Its largest value stays below 1/10000 of the extent.
fn settle(a: A, budget: *Budget, eps: f64, left: []const Solid, right: []const Solid, op: Op, simple: bool) Error!Solid {
    var scale: f64 = 1;
    while (true) : (scale *= 8) {
        return arrange(a, budget, eps * scale, left, right, op, simple) catch |err| {
            if (err == error.OutOfMemory or scale > 8 or budget.work == 0) return err;
            continue;
        };
    }
}

/// How many cutters, from the first, fit in one arrangement.
fn together(a: A, budget: *Budget, cutters: []const Solid) Error!usize {
    const boxes = try a.alloc(Box, cutters.len);
    var met: usize = 0;
    for (cutters, boxes, 0..) |s, *box, i| {
        box.* = .of(s.verts);
        try budget.charge(i);
        for (boxes[0..i]) |other| met += @intFromBool(box.overlaps(other, 0));
        if (met > meetings) return i;
    }
    return cutters.len;
}

fn arrange(a: A, budget: *Budget, eps: f64, left: []const Solid, right: []const Solid, op: Op, simple: bool) Error!Solid {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    var state: Arrangement = .{ .a = arena.allocator(), .budget = budget, .eps = eps, .op = op, .simple = simple };
    const solid = try state.run(left, right);
    return .{ .verts = try a.dupe(V, solid.verts), .tris = try a.dupe(Tri, solid.tris) };
}

/// The solid with its faces turned outward, or an error when its boundary has
/// gaps or crosses itself, or encloses nothing. Faces may touch along parts of
/// their edges.
pub fn close(a: A, budget: *Budget, source: Solid) Error!Solid {
    var solid = source;
    for (solid.verts) |p| for (p) |x| if (!std.math.isFinite(x)) return error.BooleanOperationFailed;
    var measure: Measure = .{};
    if (measure.add(solid) < 0) {
        const tris = try a.dupe(Tri, solid.tris);
        for (tris) |*t| std.mem.swap(u32, &t[1], &t[2]);
        solid.tris = tris;
    }
    const eps = tolerance(measure.extent);
    if (try convex(budget, eps, solid) and try welded(budget, eps, solid)) return solid;
    solid = try settle(a, budget, eps, &.{solid}, &.{}, .join, true);
    return if (solid.tris.len > 0) solid else error.BooleanOperationFailed;
}

/// Whether all vertices lie behind all faces.
fn convex(budget: *Budget, eps: f64, solid: Solid) Error!bool {
    for (solid.tris) |t| {
        try budget.charge(solid.verts.len);
        const p = solid.verts[t[0]];
        const n = vec.normalize(vec.cross(vec.sub(solid.verts[t[1]], p), vec.sub(solid.verts[t[2]], p))) orelse continue;
        for (solid.verts) |q| if (vec.dot(vec.sub(q, p), n) > eps) return false;
    }
    return true;
}

/// Whether the faces meet edge to edge, so that they need no arrangement.
fn welded(budget: *Budget, eps: f64, solid: Solid) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    const a = arena.allocator();
    var state: Arrangement = .{ .a = a, .budget = budget, .eps = eps, .op = .join };
    try state.admit(solid, 0);
    var edges: std.ArrayList(Edge) = .empty;
    for (state.faces.items) |f| for (0..3) |i| try edges.append(a, .{ .face = 0, .from = f.ids[i], .to = f.ids[(i + 1) % 3] });
    if (edges.items.len == 0) return error.BooleanOperationFailed;
    return balanced(edges.items);
}

const Measure = struct {
    extent: f64 = 0,
    box: Box = .{},
    area: f64 = 0,
    volume: f64 = 0,

    /// Returns the signed volume, negative when the solid is inside out.
    fn add(m: *Measure, s: Solid) f64 {
        for (s.verts) |p| {
            m.box.add(p);
            for (p) |x| m.extent = @max(m.extent, @abs(x));
        }
        var volume: f64 = 0;
        for (s.tris) |t| {
            const p = vec.sub(s.verts[t[0]], s.verts[0]);
            const n = vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]]));
            m.area += vec.length(n) / 2;
            volume += vec.dot(p, n) / 6;
        }
        m.volume += @abs(volume);
        return volume;
    }
};

/// Whether each segment is walked as often forwards as backwards.
fn balanced(edges: []Edge) bool {
    std.mem.sortUnstable(Edge, edges, {}, Edge.undirected);
    var start: usize = 0;
    while (start < edges.len) {
        var sum: i32 = 0;
        var end = start;
        while (end < edges.len and !Edge.undirected({}, edges[start], edges[end])) : (end += 1) {
            sum += if (edges[end].from < edges[end].to) 1 else -1;
        }
        if (sum != 0) return false;
        start = end;
    }
    return true;
}

/// Five steps of f32 storage at the given coordinate magnitude.
pub fn tolerance(extent: f64) f64 {
    return @max(extent * 6e-7, 1e-12);
}

const Plane = struct {
    normal: V,
    origin: V,
    box: Box = .{},
    /// Range of `uses` while those are sorted by plane.
    first: u32 = 0,
    last: u32 = 0,

    fn distance(p: *const Plane, q: V) f64 {
        return vec.dot(vec.sub(q, p.origin), p.normal);
    }

    /// Counterclockwise around the normal, without dividing.
    fn project(p: *const Plane, q: V) P {
        const k = p.axis();
        const i = (k + 1) % 3;
        const j = (k + 2) % 3;
        return if (p.normal[k] > 0) .{ q[i], q[j] } else .{ q[j], q[i] };
    }

    fn axis(p: *const Plane) usize {
        var k: usize = 0;
        for (1..3) |i| if (@abs(p.normal[i]) > @abs(p.normal[k])) {
            k = i;
        };
        return k;
    }
};

const Face = struct { ids: Tri, plane: u32 = none };
/// A closed operand: a range of `faces` on the left (0) or right (1) side.
const Part = struct { side: u1, first: usize, last: usize, box: Box };
/// One segment as it lies in one plane. `turns` counts how often each side's
/// face outline runs from `lo` to `hi`.
const Use = struct {
    lo: u32,
    hi: u32,
    plane: u32,
    turns: [2]i32 = .{ 0, 0 },
    /// Regions left and right of `lo` to `hi`, then the change of the winding
    /// in front of the plane when crossing from right to left.
    regions: [2]u32 = .{ none, none },
    step: [2]i32 = .{ 0, 0 },

    fn byPlane(_: void, x: Use, y: Use) bool {
        if (x.plane != y.plane) return x.plane < y.plane;
        return if (x.lo != y.lo) x.lo < y.lo else x.hi < y.hi;
    }
    fn bySegment(_: void, x: Use, y: Use) bool {
        if (x.lo != y.lo) return x.lo < y.lo;
        return if (x.hi != y.hi) x.hi < y.hi else x.plane < y.plane;
    }
};
const Region = struct {
    /// How often each side's outward faces cover this region.
    cover: [2]i32 = .{ 0, 0 },
    /// Winding of each side in front of the plane.
    front: [2]i32 = .{ 0, 0 },
    area: f64 = 0,
    known: bool = false,
    /// 1 when the result has this region as a face along the plane normal,
    /// -1 when it faces the other way.
    keep: i2 = 0,

    fn covered(r: Region) bool {
        return r.cover[0] != 0 or r.cover[1] != 0;
    }
};
pub const Edge = struct {
    face: u32,
    from: u32,
    to: u32,

    fn undirected(_: void, x: Edge, y: Edge) bool {
        const a = [2]u32{ @min(x.from, x.to), @max(x.from, x.to) };
        const b = [2]u32{ @min(y.from, y.to), @max(y.from, y.to) };
        return if (a[0] != b[0]) a[0] < b[0] else a[1] < b[1];
    }
    fn byFace(_: void, x: Edge, y: Edge) bool {
        if (x.face != y.face) return x.face < y.face;
        return undirected({}, x, y);
    }
};

fn orient(a: P, b: P, c: P) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

const Coordinate = struct {
    x: f64,
    id: u32,

    fn before(_: void, a: Coordinate, b: Coordinate) bool {
        return a.x < b.x;
    }

    fn lowerBound(list: []const Coordinate, x: f64) usize {
        var lo: usize = 0;
        var hi = list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (list[mid].x < x) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

const Arrangement = struct {
    a: A,
    budget: *Budget,
    eps: f64,
    op: Op,
    /// Refuse parts that overlap each other or are inside out.
    simple: bool = false,
    points: std.ArrayList(V) = .empty,
    /// Welding grid: the first point of a cell, then links between its points.
    cells: std.AutoHashMapUnmanaged([3]i64, u32) = .empty,
    chain: std.ArrayList(u32) = .empty,
    parts: std.ArrayList(Part) = .empty,
    faces: std.ArrayList(Face) = .empty,
    planes: std.ArrayList(Plane) = .empty,
    uses: std.ArrayList(Use) = .empty,
    regions: std.ArrayList(Region) = .empty,
    /// The points in order along each axis.
    sorted: [3][]Coordinate = @splat(&.{}),

    fn run(self: *Arrangement, left: []const Solid, right: []const Solid) Error!Solid {
        for (left) |s| try self.admit(s, 0);
        for (right) |s| try self.admit(s, 1);
        try self.assignPlanes();
        try self.outline();
        try self.intersectPlanes();
        try self.refine();
        if (!self.closed()) return error.BooleanOperationFailed;
        self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.divide(@intCast(i));
        }
        try self.unite();
        self.measureSteps();
        self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.classify(@intCast(i));
        }
        return self.build();
    }

    /// The existing point within the tolerance, or a new one.
    fn weld(self: *Arrangement, p: V) Error!u32 {
        const size = self.eps * 64;
        var lo: [3]i64 = undefined;
        var hi: [3]i64 = undefined;
        var home: [3]i64 = undefined;
        for (0..3) |i| {
            if (!(@abs(p[i]) < 1e15 * size)) return error.BooleanOperationFailed;
            lo[i] = @trunc(@floor((p[i] - self.eps) / size));
            hi[i] = @trunc(@floor((p[i] + self.eps) / size));
            home[i] = @trunc(@floor(p[i] / size));
        }
        var nearest: u32 = none;
        var best = self.eps;
        var x = lo[0];
        while (x <= hi[0]) : (x += 1) {
            var y = lo[1];
            while (y <= hi[1]) : (y += 1) {
                var z = lo[2];
                while (z <= hi[2]) : (z += 1) {
                    var id = self.cells.get(.{ x, y, z }) orelse none;
                    while (id != none) : (id = self.chain.items[id]) {
                        try self.budget.charge(1);
                        const d = vec.distance(p, self.points.items[id]);
                        if (d <= best) {
                            best = d;
                            nearest = id;
                        }
                    }
                }
            }
        }
        if (nearest != none) return nearest;
        const id: u32 = @intCast(self.points.items.len);
        const cell = try self.cells.getOrPutValue(self.a, home, none);
        try self.points.append(self.a, p);
        try self.chain.append(self.a, cell.value_ptr.*);
        cell.value_ptr.* = id;
        return id;
    }

    fn admit(self: *Arrangement, solid: Solid, side: u1) Error!void {
        const ids = try self.a.alloc(u32, solid.verts.len);
        for (solid.verts, ids) |p, *id| id.* = try self.weld(p);
        const first = self.faces.items.len;
        var box: Box = .{};
        for (solid.tris) |t| {
            const f = Tri{ ids[t[0]], ids[t[1]], ids[t[2]] };
            // A triangle that welds to a line leaves no gap: its two
            // remaining edges run along each other in opposite directions.
            if (f[0] == f[1] or f[1] == f[2] or f[2] == f[0]) continue;
            for (f) |id| box.add(self.points.items[id]);
            try self.faces.append(self.a, .{ .ids = f });
        }
        try self.parts.append(self.a, .{ .side = side, .first = first, .last = self.faces.items.len, .box = box });
    }

    /// Largest triangles first, so slivers follow a well defined plane.
    fn assignPlanes(self: *Arrangement) Error!void {
        const Ranked = struct {
            flat: bool,
            area: f64,
            face: u32,
            normal: V,
            fn larger(_: void, x: @This(), y: @This()) bool {
                if (x.flat != y.flat) return y.flat;
                return if (x.area != y.area) x.area > y.area else x.face < y.face;
            }
        };
        var ranked: std.ArrayList(Ranked) = .empty;
        const pts = self.points.items;
        for (self.faces.items, 0..) |f, i| {
            const u = vec.sub(pts[f.ids[1]], pts[f.ids[0]]);
            const w = vec.sub(pts[f.ids[2]], pts[f.ids[0]]);
            const n = vec.cross(u, w);
            const area = vec.length(n);
            const longest = @max(vec.length(u), vec.length(w), vec.distance(pts[f.ids[1]], pts[f.ids[2]]));
            // Faces that are only a line within the tolerance still hold their
            // neighbours together. They join a plane of those where possible.
            try ranked.append(self.a, .{
                .flat = area <= self.eps * longest,
                .area = area,
                .face = @intCast(i),
                .normal = vec.normalize(n) orelse vec.normalize(vec.cross(u, .{ 1, 0, 0 })) orelse vec.normalize(vec.cross(u, .{ 0, 1, 0 })) orelse continue,
            });
        }
        std.mem.sort(Ranked, ranked.items, {}, Ranked.larger);
        for (ranked.items) |r| {
            const f = &self.faces.items[r.face];
            try self.budget.charge(self.planes.items.len);
            for (self.planes.items, 0..) |*plane, i| {
                for (f.ids) |id| {
                    if (@abs(plane.distance(pts[id])) > self.eps) break;
                } else {
                    f.plane = @intCast(i);
                    break;
                }
            } else {
                f.plane = @intCast(self.planes.items.len);
                try self.planes.append(self.a, .{ .normal = r.normal, .origin = pts[f.ids[0]] });
            }
        }
    }

    fn addUse(self: *Arrangement, from: u32, to: u32, plane: u32, turns: [2]i32) Error!void {
        if (from == to) return;
        try self.uses.append(self.a, if (from < to)
            .{ .lo = from, .hi = to, .plane = plane, .turns = turns }
        else
            .{ .lo = to, .hi = from, .plane = plane, .turns = .{ -turns[0], -turns[1] } });
    }

    /// Edges between coplanar triangles of a solid cancel, diagonals included.
    fn outline(self: *Arrangement) Error!void {
        for (self.parts.items) |part| {
            var turns: [2]i32 = .{ 0, 0 };
            turns[part.side] = 1;
            for (self.faces.items[part.first..part.last]) |f| {
                if (f.plane == none) continue;
                for (0..3) |i| try self.addUse(f.ids[i], f.ids[(i + 1) % 3], f.plane, turns);
            }
        }
        self.groupByPlane();
        var kept: usize = 0;
        for (self.uses.items) |use| {
            if (use.turns[0] == 0 and use.turns[1] == 0) continue;
            self.uses.items[kept] = use;
            kept += 1;
        }
        self.uses.items.len = kept;
        self.groupByPlane();
    }

    /// Sort by plane, join duplicates and record each plane's range.
    fn groupByPlane(self: *Arrangement) void {
        std.mem.sortUnstable(Use, self.uses.items, {}, Use.byPlane);
        self.mergeUses();
        for (self.planes.items) |*p| {
            p.first = 0;
            p.last = 0;
            p.box = .{};
        }
        for (self.uses.items, 0..) |use, i| {
            const p = &self.planes.items[use.plane];
            if (p.last == 0) p.first = @intCast(i);
            p.last = @intCast(i + 1);
            p.box.add(self.points.items[use.lo]);
            p.box.add(self.points.items[use.hi]);
        }
    }

    fn mergeUses(self: *Arrangement) void {
        var kept: usize = 0;
        for (self.uses.items) |use| {
            if (kept > 0) {
                const last = &self.uses.items[kept - 1];
                if (last.lo == use.lo and last.hi == use.hi and last.plane == use.plane) {
                    for (&last.turns, use.turns) |*sum, n| sum.* += n;
                    continue;
                }
            }
            self.uses.items[kept] = use;
            kept += 1;
        }
        self.uses.items.len = kept;
    }

    fn usesOf(self: *Arrangement, plane: u32) []Use {
        const p = self.planes.items[plane];
        return self.uses.items[p.first..p.last];
    }

    fn intersectPlanes(self: *Arrangement) Error!void {
        const planes = self.planes.items;
        const order = try self.a.alloc(u32, planes.len);
        for (order, 0..) |*id, i| id.* = @intCast(i);
        std.mem.sort(u32, order, planes, struct {
            fn before(all: []Plane, x: u32, y: u32) bool {
                return if (all[x].box.lo[0] != all[y].box.lo[0]) all[x].box.lo[0] < all[y].box.lo[0] else x < y;
            }
        }.before);
        var tracer: Tracer = .{ .arrangement = self };
        for (order, 0..) |p, i| {
            for (order[i + 1 ..]) |q| {
                try self.budget.charge(1);
                if (planes[q].box.lo[0] > planes[p].box.hi[0] + self.eps) break;
                if (planes[p].box.overlaps(planes[q].box, -2 * self.eps)) try tracer.trace(@min(p, q), @max(p, q));
            }
        }
        try self.uses.appendSlice(self.a, tracer.found.items);
    }

    /// Split segments at crossings and at every point they pass within the
    /// tolerance. Moving a segment through such a point can cause another
    /// contact, so repeat until the arrangement is stable.
    fn refine(self: *Arrangement) Error!void {
        for (0..12) |_| {
            self.groupByPlane();
            try self.share();
            self.groupByPlane();
            const before = self.points.items.len;
            for (0..self.planes.items.len) |i| try self.cross(@intCast(i));
            if (!try self.split() and self.points.items.len == before) return;
        }
        return error.BooleanOperationFailed;
    }

    /// Give a segment to every plane that both its ends lie on. The planes
    /// around a segment then agree on where it is.
    fn share(self: *Arrangement) Error!void {
        try self.sortPoints();
        const pts = self.points.items;
        // The planes through each point, in order.
        var on: std.ArrayList([2]u32) = .empty;
        for (self.planes.items, 0..) |*plane, i| {
            if (plane.first == plane.last) continue;
            const range = self.candidates(plane.box);
            try self.budget.charge(range.len + 1);
            for (range) |c| {
                if (@abs(plane.distance(pts[c.id])) <= self.eps) try on.append(self.a, .{ c.id, @intCast(i) });
            }
        }
        const starts = try self.a.alloc(u32, pts.len + 1);
        @memset(starts, 0);
        for (on.items) |pair| starts[pair[0] + 1] += 1;
        for (starts[1..], starts[0..pts.len]) |*n, previous| n.* += previous;
        const planes = try self.a.alloc(u32, on.items.len);
        const filled = try self.a.dupe(u32, starts[0..pts.len]);
        for (on.items) |pair| {
            planes[filled[pair[0]]] = pair[1];
            filled[pair[0]] += 1;
        }
        std.mem.sortUnstable(Use, self.uses.items, {}, Use.bySegment);
        const count = self.uses.items.len;
        var i: usize = 0;
        while (i < count) {
            const lo = self.uses.items[i].lo;
            const hi = self.uses.items[i].hi;
            var others = planes[starts[hi]..starts[hi + 1]];
            for (planes[starts[lo]..starts[lo + 1]]) |plane| {
                while (others.len > 0 and others[0] < plane) others = others[1..];
                if (others.len == 0) break;
                if (others[0] != plane) continue;
                while (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi and self.uses.items[i].plane < plane) i += 1;
                if (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi and self.uses.items[i].plane == plane) continue;
                try self.uses.append(self.a, .{ .lo = lo, .hi = hi, .plane = plane });
            }
            while (i < count and self.uses.items[i].lo == lo and self.uses.items[i].hi == hi) i += 1;
        }
    }

    fn sortPoints(self: *Arrangement) Error!void {
        const pts = self.points.items;
        if (self.sorted[0].len == pts.len) return;
        for (&self.sorted, 0..) |*list, axis| {
            list.* = try self.a.alloc(Coordinate, pts.len);
            for (list.*, pts, 0..) |*c, p, i| c.* = .{ .x = p[axis], .id = @intCast(i) };
            std.mem.sortUnstable(Coordinate, list.*, {}, Coordinate.before);
        }
    }

    /// The points inside a box and others, from the axis with the fewest.
    fn candidates(self: *Arrangement, box: Box) []const Coordinate {
        var range: []const Coordinate = self.sorted[0];
        for (self.sorted, box.lo, box.hi) |list, lo, hi| {
            const first = Coordinate.lowerBound(list, lo - self.eps);
            const last = Coordinate.lowerBound(list, hi + self.eps);
            if (last - first < range.len) range = list[first..last];
        }
        return range;
    }

    fn cross(self: *Arrangement, index: u32) Error!void {
        const plane = &self.planes.items[index];
        const Segment = struct {
            lo: u32,
            hi: u32,
            a: P,
            b: P,
            fn left(s: @This()) f64 {
                return @min(s.a[0], s.b[0]);
            }
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.left() < y.left();
            }
        };
        const uses = self.usesOf(index);
        if (uses.len < 2) return;
        const segments = try self.a.alloc(Segment, uses.len);
        for (uses, segments) |use, *s| s.* = .{
            .lo = use.lo,
            .hi = use.hi,
            .a = plane.project(self.points.items[use.lo]),
            .b = plane.project(self.points.items[use.hi]),
        };
        std.mem.sort(Segment, segments, {}, Segment.before);
        for (segments, 0..) |s, i| {
            const right = @max(s.a[0], s.b[0]);
            const bottom = @min(s.a[1], s.b[1]);
            const top = @max(s.a[1], s.b[1]);
            for (segments[i + 1 ..], 0..) |t, n| {
                if (t.left() >= right) {
                    try self.budget.charge(n + 1);
                    break;
                }
                if (@max(t.a[1], t.b[1]) <= bottom or @min(t.a[1], t.b[1]) >= top) continue;
                if (s.lo == t.lo or s.lo == t.hi or s.hi == t.lo or s.hi == t.hi) continue;
                const c = orient(s.a, s.b, t.a);
                const d = orient(s.a, s.b, t.b);
                if ((c > 0) == (d > 0) or c == 0 or d == 0) continue;
                const e = orient(t.a, t.b, s.a);
                const f = orient(t.a, t.b, s.b);
                if ((e > 0) == (f > 0) or e == 0 or f == 0) continue;
                const from = self.points.items[s.lo];
                const to = self.points.items[s.hi];
                _ = try self.weld(vec.add(from, vec.scale(vec.sub(to, from), e / (e - f))));
            } else try self.budget.charge(segments.len - i);
        }
    }

    fn split(self: *Arrangement) Error!bool {
        try self.sortPoints();
        const pts = self.points.items;
        const Stop = struct {
            t: f64,
            id: u32,
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.t < y.t;
            }
        };
        var stops: std.ArrayList(Stop) = .empty;
        std.mem.sortUnstable(Use, self.uses.items, {}, Use.bySegment);
        const count = self.uses.items.len;
        var changed = false;
        var i: usize = 0;
        while (i < count) {
            const first = self.uses.items[i];
            var end = i + 1;
            while (end < count and self.uses.items[end].lo == first.lo and self.uses.items[end].hi == first.hi) end += 1;
            defer i = end;
            const from = pts[first.lo];
            const to = pts[first.hi];
            const length = vec.distance(from, to);
            const dir = vec.scale(vec.sub(to, from), 1 / length);
            const range = self.candidates(.of(&.{ from, to }));
            try self.budget.charge(range.len + 1);
            stops.clearRetainingCapacity();
            for (range) |candidate| {
                const id = candidate.id;
                if (id == first.lo or id == first.hi) continue;
                const offset = vec.sub(pts[id], from);
                const t = vec.dot(offset, dir);
                if (t <= 0 or t >= length) continue;
                if (vec.length(vec.sub(offset, vec.scale(dir, t))) > self.eps) continue;
                try stops.append(self.a, .{ .t = t, .id = id });
            }
            if (stops.items.len == 0) continue;
            changed = true;
            std.mem.sort(Stop, stops.items, {}, Stop.before);
            for (i..end) |k| {
                const use = self.uses.items[k];
                var prev = use.lo;
                for (stops.items) |stop| {
                    try self.addUse(prev, stop.id, use.plane, use.turns);
                    prev = stop.id;
                }
                try self.addUse(prev, use.hi, use.plane, use.turns);
                // Neutralize the original. It is dropped below.
                self.uses.items[k].lo = none;
            }
        }
        if (changed) {
            var kept: usize = 0;
            for (self.uses.items) |use| {
                if (use.lo == none) continue;
                self.uses.items[kept] = use;
                kept += 1;
            }
            self.uses.items.len = kept;
        }
        return changed;
    }

    /// Whether the faces of either side leave no open edge.
    fn closed(self: *Arrangement) bool {
        const uses = self.uses.items;
        std.mem.sortUnstable(Use, uses, {}, Use.bySegment);
        var sum: [2]i32 = .{ 0, 0 };
        for (uses, 0..) |use, i| {
            for (&sum, use.turns) |*s, n| s.* += n;
            if (i + 1 < uses.len and uses[i + 1].lo == use.lo and uses[i + 1].hi == use.hi) continue;
            if (sum[0] != 0 or sum[1] != 0) return false;
        }
        return true;
    }

    /// Trace the regions between a plane's segments and count how often the
    /// faces of either side cover each one.
    fn divide(self: *Arrangement, index: u32) Error!void {
        const a = self.a;
        const uses = self.usesOf(index);
        const plane = &self.planes.items[index];
        // Half edge 2i runs from lo to hi of segment i, 2i+1 runs back.
        const Half = struct {
            origin: u32,
            id: u32,
            d: P,
            fn before(_: void, x: @This(), y: @This()) bool {
                if (x.origin != y.origin) return x.origin < y.origin;
                if (x.half() != y.half()) return x.half() < y.half();
                const turn = x.d[0] * y.d[1] - x.d[1] * y.d[0];
                return if (turn != 0) turn > 0 else x.id < y.id;
            }
            /// Angles below zero, from zero to less than 180 degrees, and 180.
            fn half(x: @This()) u2 {
                if (x.d[1] != 0) return @intFromBool(x.d[1] > 0);
                return if (x.d[0] > 0) 1 else 2;
            }
        };
        const halves = try a.alloc(Half, uses.len * 2);
        for (uses, 0..) |use, i| {
            const p = plane.project(self.points.items[use.lo]);
            const q = plane.project(self.points.items[use.hi]);
            const d = P{ q[0] - p[0], q[1] - p[1] };
            halves[2 * i] = .{ .origin = use.lo, .id = @intCast(2 * i), .d = d };
            halves[2 * i + 1] = .{ .origin = use.hi, .id = @intCast(2 * i + 1), .d = .{ -d[0], -d[1] } };
        }
        std.mem.sort(Half, halves, {}, Half.before);
        try self.budget.charge(halves.len * 8);
        // The next edge around a region is the first one clockwise from the
        // way back.
        const next = try a.alloc(u32, halves.len);
        const vertex = try a.alloc(u32, halves.len);
        var nodes: std.ArrayList(struct { point: P, last: u32 }) = .empty;
        var start: usize = 0;
        while (start < halves.len) {
            var end = start + 1;
            while (end < halves.len and halves[end].origin == halves[start].origin) end += 1;
            for (start..end) |i| {
                const previous = halves[if (i == start) end - 1 else i - 1];
                next[halves[i].id ^ 1] = previous.id;
                vertex[halves[i].id] = @intCast(nodes.items.len);
            }
            try nodes.append(a, .{ .point = plane.project(self.points.items[halves[start].origin]), .last = halves[end - 1].id });
            start = end;
        }
        // Connected components of the segments.
        const root = try a.alloc(u32, nodes.items.len);
        for (root, 0..) |*r, i| r.* = @intCast(i);
        const find = struct {
            fn find(parents: []u32, i: u32) u32 {
                var r = i;
                while (parents[r] != r) {
                    parents[r] = parents[parents[r]];
                    r = parents[r];
                }
                return r;
            }
        }.find;
        for (0..uses.len) |i| root[find(root, vertex[2 * i])] = find(root, vertex[2 * i + 1]);

        const cycle = try a.alloc(u32, halves.len);
        @memset(cycle, none);
        var areas: std.ArrayList(f64) = .empty;
        for (0..halves.len) |first| {
            if (cycle[first] != none) continue;
            const id: u32 = @intCast(areas.items.len);
            const origin = nodes.items[vertex[first]].point;
            var area: f64 = 0;
            var h: u32 = @intCast(first);
            while (cycle[h] == none) : (h = next[h]) {
                cycle[h] = id;
                area += orient(origin, nodes.items[vertex[h]].point, nodes.items[vertex[h ^ 1]].point);
            }
            if (h != first) return error.BooleanOperationFailed;
            try areas.append(a, area);
        }
        // The cycle around a component passes its leftmost vertex on the
        // left. It belongs to the region that contains the component.
        const Outer = struct {
            node: u32,
            point: P,
            fn before(_: void, x: @This(), y: @This()) bool {
                return if (x.point[0] != y.point[0]) x.point[0] < y.point[0] else x.point[1] < y.point[1];
            }
        };
        const leftmost = try a.alloc(u32, nodes.items.len);
        @memset(leftmost, none);
        for (nodes.items, 0..) |node, i| {
            const best = &leftmost[find(root, @intCast(i))];
            if (best.* == none or Outer.before({}, .{ .node = 0, .point = node.point }, .{ .node = 0, .point = nodes.items[best.*].point })) best.* = @intCast(i);
        }
        var outers: std.ArrayList(Outer) = .empty;
        for (leftmost) |node| if (node != none) try outers.append(a, .{ .node = node, .point = nodes.items[node].point });
        std.mem.sort(Outer, outers.items, {}, Outer.before);

        const outside: u32 = @intCast(self.regions.items.len);
        try self.regions.append(a, .{});
        const region = try a.alloc(u32, areas.items.len);
        @memset(region, none);
        const pending = none - 1;
        for (outers.items) |outer| region[cycle[nodes.items[outer.node].last]] = pending;
        for (region, areas.items) |*r, area| if (r.* != pending) {
            r.* = @intCast(self.regions.items.len);
            try self.regions.append(a, .{ .area = area });
        };
        try self.budget.charge(outers.items.len * uses.len);
        for (outers.items) |outer| {
            // The nearest segment to the left has this component on the left
            // of its downward direction.
            var hit: u32 = none;
            var nearest = [2]f64{ -std.math.inf(f64), 0 };
            const own = find(root, outer.node);
            for (0..uses.len) |i| {
                var down: u32 = @intCast(2 * i);
                if (nodes.items[vertex[down]].point[1] < nodes.items[vertex[down ^ 1]].point[1]) down ^= 1;
                const high = nodes.items[vertex[down]].point;
                const low = nodes.items[vertex[down ^ 1]].point;
                if (!(low[1] <= outer.point[1] and outer.point[1] < high[1])) continue;
                const slope = (high[0] - low[0]) / (high[1] - low[1]);
                const x = low[0] + (outer.point[1] - low[1]) * slope;
                if (x > outer.point[0] or x < nearest[0] or (x == nearest[0] and slope < nearest[1])) continue;
                if (find(root, vertex[down]) == own) continue;
                nearest = .{ x, slope };
                hit = down;
            }
            const around = &region[cycle[nodes.items[outer.node].last]];
            around.* = if (hit == none) outside else region[cycle[hit]];
            // A component further left was resolved before this one.
            if (around.* >= pending) return error.BooleanOperationFailed;
            self.regions.items[around.*].area += areas.items[cycle[nodes.items[outer.node].last]];
        }
        for (uses, 0..) |*use, i| use.regions = .{ region[cycle[2 * i]], region[cycle[2 * i + 1]] };

        // Nothing covers the outside. Crossing an outline adds or removes it.
        const regions = self.regions.items;
        regions[outside].known = true;
        var changed = true;
        while (changed) {
            changed = false;
            try self.budget.charge(uses.len);
            for (uses) |use| {
                const l = &regions[use.regions[0]];
                const r = &regions[use.regions[1]];
                if (l.known == r.known) continue;
                for (0..2) |s| {
                    if (r.known) l.cover[s] = r.cover[s] + use.turns[s] else r.cover[s] = l.cover[s] - use.turns[s];
                }
                l.known = true;
                r.known = true;
                changed = true;
            }
        }
        for (uses) |use| for (0..2) |s| {
            if (regions[use.regions[0]].cover[s] != regions[use.regions[1]].cover[s] + use.turns[s]) return error.BooleanOperationFailed;
        };
        for (regions[outside..]) |*r| r.known = !r.covered();
    }

    /// Next to the line where two planes meet at a small angle, a region of
    /// one can have the same outline as a region of the other. Their faces
    /// coincide, so neither is in front. Give both to one plane.
    fn unite(self: *Arrangement) Error!void {
        const Outline = struct { sum: u64 = 0, count: u32 = 0, plane: u32 = none };
        const regions = self.regions.items;
        const outlines = try self.a.alloc(Outline, regions.len);
        @memset(outlines, .{});
        for (self.uses.items) |use| {
            if (use.regions[0] == use.regions[1]) continue;
            for (use.regions) |id| {
                const o = &outlines[id];
                o.sum +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u32{ use.lo, use.hi }));
                o.count += 1;
                o.plane = use.plane;
            }
        }
        var found: std.AutoHashMapUnmanaged([2]u64, u32) = .empty;
        for (regions, outlines, 0..) |*r, o, i| {
            if (!r.covered()) continue;
            const entry = try found.getOrPutValue(self.a, .{ o.sum, o.count }, @intCast(i));
            const first = entry.value_ptr.*;
            if (first == i) continue;
            const along = vec.dot(self.planes.items[o.plane].normal, self.planes.items[outlines[first].plane].normal) > 0;
            for (&regions[first].cover, &r.cover) |*sum, *n| {
                sum.* += if (along) n.* else -n.*;
                n.* = 0;
            }
            regions[first].known = !regions[first].covered();
            r.known = true;
        }
    }

    /// Walking in front of a plane across a segment passes every face that
    /// leaves the segment on that side.
    fn measureSteps(self: *Arrangement) void {
        const uses = self.uses.items;
        std.mem.sortUnstable(Use, uses, {}, Use.bySegment);
        var start: usize = 0;
        while (start < uses.len) {
            var end = start + 1;
            while (end < uses.len and uses[end].lo == uses[start].lo and uses[end].hi == uses[start].hi) end += 1;
            const dir = vec.sub(self.points.items[uses[start].hi], self.points.items[uses[start].lo]);
            for (uses[start..end]) |*use| for (uses[start..end]) |other| {
                if (other.plane == use.plane) continue;
                const side = vec.dot(dir, vec.cross(self.planes.items[use.plane].normal, self.planes.items[other.plane].normal));
                const cover = self.regions.items[other.regions[if (side > 0) 0 else 1]].cover;
                for (&use.step, cover) |*sum, n| sum.* += if (side > 0) n else -n;
            };
            start = end;
        }
    }

    /// Probe one region of each covered area, then step to its neighbours over
    /// the longest segments. The direction of one that is hardly longer than
    /// the tolerance says little about which faces are in front.
    fn classify(self: *Arrangement, index: u32) Error!void {
        const uses = self.usesOf(index);
        const regions = self.regions.items;
        const Border = struct {
            length: f64,
            use: u32,
            fn longer(_: void, x: @This(), y: @This()) bool {
                return if (x.length != y.length) x.length > y.length else x.use < y.use;
            }
        };
        var borders: std.ArrayList(Border) = .empty;
        for (uses, 0..) |use, i| {
            if (use.regions[0] == use.regions[1] or !regions[use.regions[0]].covered() or !regions[use.regions[1]].covered()) continue;
            try borders.append(self.a, .{ .length = vec.distance(self.points.items[use.lo], self.points.items[use.hi]), .use = @intCast(i) });
        }
        std.mem.sort(Border, borders.items, {}, Border.longer);
        while (true) {
            spread: while (true) {
                try self.budget.charge(borders.items.len + 1);
                for (borders.items) |border| {
                    const use = uses[border.use];
                    const l = &regions[use.regions[0]];
                    const r = &regions[use.regions[1]];
                    if (l.known == r.known) continue;
                    for (0..2) |s| {
                        if (r.known) l.front[s] = r.front[s] + use.step[s] else r.front[s] = l.front[s] - use.step[s];
                    }
                    l.known = true;
                    r.known = true;
                    continue :spread;
                }
                break;
            }
            var largest: u32 = none;
            for (uses) |use| for (use.regions) |id| {
                if (!regions[id].known and (largest == none or regions[id].area > regions[largest].area)) largest = id;
            };
            if (largest == none) break;
            regions[largest].front = try self.probe(index, largest);
            regions[largest].known = true;
        }
        for (uses) |use| for (use.regions) |id| {
            const r = &regions[id];
            if (!r.covered()) continue;
            if (self.simple and !(@min(r.front[0], r.front[0] + r.cover[0]) >= 0 and @max(r.front[0], r.front[0] + r.cover[0]) <= 1)) return error.BooleanOperationFailed;
            const front = self.op.keeps(r.front[0] > 0, r.front[1] > 0);
            const back = self.op.keeps(r.front[0] + r.cover[0] > 0, r.front[1] + r.cover[1] > 0);
            r.keep = if (front == back) 0 else if (back) 1 else -1;
        };
    }

    /// Winding numbers just in front of a point well inside the region.
    fn probe(self: *Arrangement, index: u32, region: u32) Error![2]i32 {
        // Another solid can touch the region at a point or along a line, where
        // its winding is ambiguous. Symmetric models do so half way.
        var best: Sample = .{ .clearance = -1 };
        for ([_]f64{ 0.5, 0.37, 0.71, 0.18, 0.86 }) |fraction| {
            const s = try self.sample(index, region, fraction);
            if (s.clearance > best.clearance) best = s;
            if (best.clearance > self.eps) break;
        }
        return best.winding;
    }

    /// `clearance` is the distance to the closest face the ray passes.
    const Sample = struct { winding: [2]i32 = .{ 0, 0 }, clearance: f64 = std.math.inf(f64) };

    fn sample(self: *Arrangement, index: u32, region: u32, fraction: f64) Error!Sample {
        const plane = &self.planes.items[index];
        const pts = self.points.items;
        // Scan the region between the two vertices furthest apart in height.
        var levels: std.ArrayList(f64) = .empty;
        const uses = self.usesOf(index);
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            try levels.append(self.a, plane.project(pts[use.lo])[1]);
            try levels.append(self.a, plane.project(pts[use.hi])[1]);
        }
        if (levels.items.len == 0) return error.BooleanOperationFailed;
        std.mem.sort(f64, levels.items, {}, std.sort.asc(f64));
        var y: f64 = levels.items[0];
        var gap: f64 = 0;
        for (levels.items[1..], levels.items[0 .. levels.items.len - 1]) |hi, lo| if (hi - lo > gap) {
            gap = hi - lo;
            y = lo + gap * fraction;
        };
        const Hit = struct {
            x: f64,
            on: V,
            fn before(_: void, a: @This(), b: @This()) bool {
                return a.x < b.x;
            }
        };
        var hits: std.ArrayList(Hit) = .empty;
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            const p = plane.project(pts[use.lo]);
            const q = plane.project(pts[use.hi]);
            if ((p[1] > y) == (q[1] > y)) continue;
            const t = (y - p[1]) / (q[1] - p[1]);
            try hits.append(self.a, .{ .x = p[0] + (q[0] - p[0]) * t, .on = vec.add(pts[use.lo], vec.scale(vec.sub(pts[use.hi], pts[use.lo]), t)) });
        }
        if (hits.items.len < 2) return error.BooleanOperationFailed;
        std.mem.sort(Hit, hits.items, {}, Hit.before);
        var point = hits.items[0].on;
        var width: f64 = 0;
        var i: usize = 0;
        while (i + 1 < hits.items.len) : (i += 2) {
            const w = hits.items[i + 1].x - hits.items[i].x;
            if (w <= width) continue;
            width = w;
            point = vec.add(hits.items[i].on, vec.scale(vec.sub(hits.items[i + 1].on, hits.items[i].on), fraction));
        }
        // Cast along the coordinate axis closest to the normal. Both
        // triangles at an edge decide alike on which side the ray passes.
        const k = plane.axis();
        const forward = plane.normal[k] > 0;
        const u = (k + 1) % 3;
        const w = (k + 2) % 3;
        var result: Sample = .{};
        for (self.parts.items) |part| {
            if (point[u] < part.box.lo[u] or point[u] > part.box.hi[u] or point[w] < part.box.lo[w] or point[w] > part.box.hi[w]) continue;
            if (if (forward) part.box.hi[k] < point[k] - self.eps else part.box.lo[k] > point[k] + self.eps) continue;
            try self.budget.charge(part.last - part.first);
            for (self.faces.items[part.first..part.last]) |f| {
                if (f.plane == index) continue;
                var inside = false;
                for (0..3) |c| {
                    const p = pts[f.ids[c]];
                    const q = pts[f.ids[(c + 1) % 3]];
                    if ((p[w] > point[w]) == (q[w] > point[w])) continue;
                    const lo, const hi = if (p[w] < q[w]) .{ p, q } else .{ q, p };
                    if ((point[u] - lo[u]) * (hi[w] - lo[w]) < (hi[u] - lo[u]) * (point[w] - lo[w])) inside = !inside;
                }
                if (!inside) continue;
                const p = pts[f.ids[0]];
                const n = vec.cross(vec.sub(pts[f.ids[1]], p), vec.sub(pts[f.ids[2]], p));
                if (n[k] == 0) continue;
                const height = vec.dot(vec.sub(p, point), n);
                result.clearance = @min(result.clearance, @abs(height) / vec.length(n));
                if ((height / n[k] > 0) != forward) continue;
                result.winding[part.side] += if ((n[k] > 0) == forward) 1 else -1;
            }
        }
        return result;
    }

    fn build(self: *Arrangement) Error!Solid {
        const a = self.a;
        // Face 2i faces along the normal of plane i, 2i+1 against it.
        var edges: std.ArrayList(Edge) = .empty;
        for (self.uses.items) |use| {
            const l = self.regions.items[use.regions[0]].keep;
            const r = self.regions.items[use.regions[1]].keep;
            if (l == r) continue;
            const face = 2 * use.plane;
            if (l == 1) try edges.append(a, .{ .face = face, .from = use.lo, .to = use.hi });
            if (r == 1) try edges.append(a, .{ .face = face, .from = use.hi, .to = use.lo });
            if (l == -1) try edges.append(a, .{ .face = face + 1, .from = use.hi, .to = use.lo });
            if (r == -1) try edges.append(a, .{ .face = face + 1, .from = use.lo, .to = use.hi });
        }
        if (edges.items.len == 0) return .{ .verts = &.{}, .tris = &.{} };
        if (!balanced(edges.items)) return error.BooleanOperationFailed;
        try self.straighten(&edges);
        std.mem.sortUnstable(Edge, edges.items, {}, Edge.byFace);
        // Triangulate the positions the stored mesh will have.
        const stored = try a.alloc(V, self.points.items.len);
        for (stored, self.points.items) |*q, p| for (q, p) |*x, y| {
            x.* = @as(f32, @floatCast(y));
        };
        var tris: std.ArrayList(Tri) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(self.budget.scratch);
        defer scratch.deinit();
        var start: usize = 0;
        while (start < edges.items.len) {
            defer _ = scratch.reset(.retain_capacity);
            var end = start + 1;
            while (end < edges.items.len and edges.items[end].face == edges.items[start].face) end += 1;
            const face = edges.items[start].face;
            var plane = self.planes.items[face / 2];
            if (face % 2 == 1) plane.normal = vec.scale(plane.normal, -1);
            const k = plane.axis();
            const u: usize = (k + 1) % 3;
            const w: usize = (k + 2) % 3;
            try tris.appendSlice(a, try triangulate(scratch.allocator(), self.budget, stored, if (plane.normal[k] > 0) .{ u, w } else .{ w, u }, edges.items[start..end]));
            start = end;
        }
        // Keep only the points the result uses.
        const ids = try a.alloc(u32, self.points.items.len);
        @memset(ids, none);
        var verts: std.ArrayList(V) = .empty;
        for (tris.items) |*t| for (t) |*id| {
            if (ids[id.*] == none) {
                ids[id.*] = @intCast(verts.items.len);
                try verts.append(a, self.points.items[id.*]);
            }
            id.* = ids[id.*];
        };
        return .{ .verts = verts.items, .tris = tris.items, .verts_are_welded = true };
    }

    /// Drop points in the middle of a straight edge, on all faces at once.
    fn straighten(self: *Arrangement, edges: *std.ArrayList(Edge)) Error!void {
        const a = self.a;
        const pts = self.points.items;
        // The two neighbours of a point, or `none` when it has more.
        const near = try a.alloc([2]u32, pts.len);
        @memset(near, .{ none, none });
        const corner = try a.alloc(bool, pts.len);
        @memset(corner, false);
        for (edges.items) |e| for ([_][2]u32{ .{ e.from, e.to }, .{ e.to, e.from } }) |pair| {
            const n = &near[pair[0]];
            if (n[0] == pair[1] or n[1] == pair[1]) continue;
            if (n[0] == none) n[0] = pair[1] else if (n[1] == none) n[1] = pair[1] else corner[pair[0]] = true;
        };
        const limit = self.eps * 0.5;
        const strays = struct {
            fn strays(p: V, from: V, to: V, most: f64) bool {
                const d = vec.sub(to, from);
                const length = vec.length(d);
                const o = vec.sub(p, from);
                const t = vec.dot(o, d) / length;
                return t <= 0 or t >= length or vec.length(vec.sub(o, vec.scale(d, t / length))) > most;
            }
        }.strays;
        for (near, corner, pts) |n, *c, p| {
            if (n[1] == none or strays(p, pts[n[0]], pts[n[1]], limit)) c.* = true;
        }
        // Many slight bends in a row can add up to a curve. Along each run
        // keep a point where the straight edge would leave the others.
        var passed: std.ArrayList(u32) = .empty;
        const visited = try a.dupe(bool, corner);
        for (edges.items) |e| for ([_][2]u32{ .{ e.from, e.to }, .{ e.to, e.from } }) |pair| {
            if (!corner[pair[0]] or visited[pair[1]]) continue;
            passed.clearRetainingCapacity();
            var anchor = pair[0];
            var prev = pair[0];
            var at = pair[1];
            while (true) {
                try self.budget.charge(passed.items.len + 1);
                for (passed.items) |id| if (strays(pts[id], pts[anchor], pts[at], limit)) {
                    corner[prev] = true;
                    anchor = prev;
                    passed.clearRetainingCapacity();
                    break;
                };
                if (visited[at]) break;
                visited[at] = true;
                try passed.append(a, at);
                const n = near[at];
                const following = if (n[0] == prev) n[1] else n[0];
                prev = at;
                at = following;
            }
        };
        var kept: usize = 0;
        for (edges.items) |e| {
            if (!corner[e.from]) continue;
            var prev = e.from;
            var at = e.to;
            while (!corner[at]) {
                const n = near[at];
                const following = if (n[0] == prev) n[1] else n[0];
                prev = at;
                at = following;
            }
            edges.items[kept] = .{ .face = e.face, .from = e.from, .to = at };
            kept += 1;
        }
        edges.items.len = kept;
    }
};

/// Where the faces of two planes both cover the line the planes share.
///
/// A point is above, below or on the other plane, and an edge crosses it at
/// one place, whichever of its faces asks. So the pieces found for the faces
/// around an edge or a vertex always join.
const Tracer = struct {
    arrangement: *Arrangement,
    found: std.ArrayList(Use) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// Position along the line and height above the other plane, per end.
    ends: [2]std.ArrayList([2]P) = .{ .empty, .empty },

    const Event = struct {
        t: f64,
        id: u32,
        at: V,
        fn before(_: void, x: Event, y: Event) bool {
            return x.t < y.t;
        }
    };

    fn trace(self: *Tracer, p: u32, q: u32) Error!void {
        const s = self.arrangement;
        const planes = s.planes.items;
        const line = vec.cross(planes[p].normal, planes[q].normal);
        const sine = vec.length(line);
        const dir = vec.scale(line, 1 / @max(sine, 1e-12));
        self.events.clearRetainingCapacity();
        var reached = sine > 1e-12;
        for ([_][2]u32{ .{ p, q }, .{ q, p } }, &self.ends) |pair, *ends| {
            const other = &planes[pair[1]];
            const uses = s.usesOf(pair[0]);
            try s.budget.charge(uses.len);
            ends.clearRetainingCapacity();
            const before = self.events.items.len;
            for (uses) |use| {
                var end: [2]P = undefined;
                const at = [2]V{ s.points.items[use.lo], s.points.items[use.hi] };
                for (at, &end) |x, *e| {
                    const height = other.distance(x);
                    e.* = .{ vec.dot(vec.sub(x, planes[p].origin), dir), if (@abs(height) <= s.eps) 0 else height };
                }
                try ends.append(s.a, end);
                for ([_]u32{ use.lo, use.hi }, at, end) |id, x, e| {
                    if (e[1] == 0) try self.events.append(s.a, .{ .t = e[0], .id = id, .at = x });
                }
                if (end[0][1] * end[1][1] >= 0) continue;
                const part = end[0][1] / (end[0][1] - end[1][1]);
                try self.events.append(s.a, .{
                    .t = end[0][0] + (end[1][0] - end[0][0]) * part,
                    .id = none,
                    .at = vec.add(at[0], vec.scale(vec.sub(at[1], at[0]), part)),
                });
            }
            if (self.events.items.len - before < 2) reached = false;
        }
        if (!reached) return;
        std.mem.sort(Event, self.events.items, {}, Event.before);
        var last = self.events.items[0];
        for (self.events.items[1..]) |*event| {
            if (vec.distance(event.at, last.at) <= s.eps) {
                if (last.id == none) last.id = event.id;
                continue;
            }
            defer last = event.*;
            try s.budget.charge(self.ends[0].items.len + self.ends[1].items.len);
            const t = (last.t + event.t) * 0.5;
            if (!self.covered(0, p, t) or !self.covered(1, q, t)) continue;
            for ([_]*Event{ &last, event }) |e| if (e.id == none) {
                e.id = try s.weld(e.at);
            };
            if (last.id == event.id) continue;
            for ([_]u32{ p, q }) |plane| try self.found.append(s.a, .{ .lo = @min(last.id, event.id), .hi = @max(last.id, event.id), .plane = plane });
        }
    }

    /// Whether a face of either operand reaches this point of the line, from
    /// above or from below.
    fn covered(self: *Tracer, index: usize, plane: u32, t: f64) bool {
        var above: [2]i32 = .{ 0, 0 };
        var below: [2]i32 = .{ 0, 0 };
        for (self.arrangement.usesOf(plane), self.ends[index].items) |use, end| {
            if ((end[0][0] > t) == (end[1][0] > t)) continue;
            const h = end[0][1] + (end[1][1] - end[0][1]) * (t - end[0][0]) / (end[1][0] - end[0][0]);
            if (h == 0) continue;
            for (if (h > 0) &above else &below, use.turns) |*sum, n| sum.* += if (end[1][0] > end[0][0]) n else -n;
        }
        return above[0] != 0 or above[1] != 0 or below[0] != 0 or below[1] != 0;
    }
};

const testing = std.testing;

fn testBox(a: A, lo: V, hi: V) !Solid {
    const verts = try a.alloc(V, 8);
    for (verts, 0..) |*p, i| for (p, 0..) |*x, axis| {
        x.* = if (i >> @intCast(axis) & 1 == 0) lo[axis] else hi[axis];
    };
    return .{ .verts = verts, .tris = &.{
        .{ 0, 2, 1 }, .{ 1, 2, 3 }, .{ 4, 5, 6 }, .{ 5, 7, 6 },
        .{ 0, 1, 4 }, .{ 1, 5, 4 }, .{ 2, 6, 3 }, .{ 3, 6, 7 },
        .{ 0, 4, 2 }, .{ 2, 4, 6 }, .{ 1, 3, 5 }, .{ 3, 7, 5 },
    } };
}

fn testVolume(s: Solid) f64 {
    var sum: f64 = 0;
    for (s.tris) |t| sum += vec.dot(vec.sub(s.verts[t[0]], s.verts[0]), vec.cross(vec.sub(s.verts[t[1]], s.verts[0]), vec.sub(s.verts[t[2]], s.verts[0])));
    return sum / 6;
}

/// Closed, without degenerate triangles, and of the given volume.
fn expectSolid(a: A, s: Solid, volume: f64, precision: f64) !void {
    var edges: std.AutoHashMapUnmanaged([2]u32, i32) = .empty;
    for (s.tris) |t| for (0..3) |i| {
        const from = t[i];
        const to = t[(i + 1) % 3];
        const entry = try edges.getOrPutValue(a, .{ @min(from, to), @max(from, to) }, 0);
        entry.value_ptr.* += if (from < to) 1 else -1;
    };
    var it = edges.valueIterator();
    while (it.next()) |n| try testing.expectEqual(0, n.*);
    for (s.tris) |t| try testing.expect(vec.length(vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]]))) > 0);
    try testing.expectApproxEqAbs(volume, testVolume(s), precision);
}

test "boxes combine in every relative position" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), @splat(2));
    // Apart, touching, overlapping by half, flush on one side, equal and
    // enclosed, independently along each axis.
    const spans = [_][2]f64{ .{ 3, 4 }, .{ 2, 3 }, .{ 1, 3 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0.5, 1.5 }, .{ -1, 3 } };
    for (spans) |x| for (spans) |y| for (spans) |z| {
        const cutter = try testBox(a, .{ x[0], y[0], z[0] }, .{ x[1], y[1], z[1] });
        var common: f64 = 1;
        for ([_][2]f64{ x, y, z }) |s| common *= @max(0, @min(s[1], 2) - @max(s[0], 0));
        const size = (x[1] - x[0]) * (y[1] - y[0]) * (z[1] - z[0]);
        var budget: Budget = .{ .scratch = testing.allocator };
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract), 8 - common, 1e-9);
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .intersect), common, 1e-9);
        try expectSolid(a, try evaluate(a, &budget, &.{host}, &.{cutter}, .join), 8 + size - common, 1e-9);
    };
}

test "many openings leave only the faces they need" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 400;
    const wall = try testBox(a, .{ 0, 0, 0 }, .{ 2 * count, 0.3, 3 });
    var cutters: std.ArrayList(Solid) = .empty;
    for (0..count) |i| {
        const x: f64 = @floatFromInt(2 * i);
        // Depths alternate between flush with the wall and passing through it.
        const over: f64 = if (i % 2 == 0) 0 else 0.1;
        try cutters.append(a, try testBox(a, .{ x + 0.5, -over, 1 }, .{ x + 1.5, 0.3 + over, 2 }));
    }
    // Openings that do not meet share one arrangement. In groups, each would
    // work through the wall and all earlier openings again.
    var budget: Budget = .{ .scratch = testing.allocator, .work = 100_000_000 };
    const result = try evaluate(a, &budget, &.{wall}, cutters.items, .subtract);
    try expectSolid(a, result, 2 * count * 0.3 * 3 - count * 0.3, 1e-6);
    // Every hole adds eight reveal triangles and at most eight on each side.
    try testing.expect(result.tris.len <= 12 + count * 24);
}

test "an operand may touch itself but not overlap itself or turn inside out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outside = try testBox(a, @splat(0), @splat(1));
    const inside = try testBox(a, .{ 0.5, 0.5, 0.5 }, @splat(1.5));
    const beside = try testBox(a, .{ 1, 1, 0 }, .{ 2, 2, 1 });
    const Case = struct { other: Solid, turn: bool, volume: ?f64 };
    for ([_]Case{
        .{ .other = beside, .turn = false, .volume = 2 },
        .{ .other = inside, .turn = false, .volume = null },
        .{ .other = beside, .turn = true, .volume = null },
        .{ .other = outside, .turn = true, .volume = null },
        // A cavity inside, which is as it should be.
        .{ .other = try testBox(a, @splat(0.25), @splat(0.75)), .turn = true, .volume = 0.875 },
    }) |case| {
        const verts = try std.mem.concat(a, V, &.{ outside.verts, case.other.verts });
        const tris = try std.mem.concat(a, Tri, &.{ outside.tris, case.other.tris });
        for (tris[12..]) |*t| {
            for (t) |*id| id.* += 8;
            if (case.turn) std.mem.swap(u32, &t[0], &t[1]);
        }
        var budget: Budget = .{ .scratch = testing.allocator };
        const solid = close(a, &budget, .{ .verts = verts, .tris = tris });
        if (case.volume) |volume| try expectSolid(a, try solid, volume, 1e-9) else try testing.expectError(error.BooleanOperationFailed, solid);
    }
}

test "faces closer than the tolerance merge and wider gaps survive" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), .{ 1000, 200, 3000 });
    for ([_]f64{ 0, 1e-12, 1e-7, 1e-4, 1e-3, 1.7e-3, 1.9e-3, 3e-3, 1e-2, 0.1 }) |gap| for ([_]f64{ -1, 1 }) |sign| {
        const cutter = try testBox(a, .{ 200, sign * gap, 500 }, .{ 700, 200 - sign * gap, 1500 });
        var budget: Budget = .{ .scratch = testing.allocator };
        const result = try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract);
        const depth = 200 - 2 * @max(0, sign * gap);
        // Both wall faces may move by the tolerance.
        try expectSolid(a, result, 1000 * 200 * 3000 - 500 * depth * 1000, 2 * 1000 * 3000 * tolerance(3000));
    };
}

test "a solid minus itself is empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try testBox(a, @splat(0), @splat(1));
    var budget: Budget = .{ .scratch = testing.allocator };
    try testing.expectEqual(0, (try evaluate(a, &budget, &.{box}, &.{box}, .subtract)).tris.len);
    try expectSolid(a, try evaluate(a, &budget, &.{box}, &.{box}, .join), 1, 1e-12);
}

fn turned(a: A, s: Solid, k: usize, angle: f64, shift: V) !Solid {
    const verts = try a.dupe(V, s.verts);
    for (verts) |*p| {
        const q = p.*;
        const i = (k + 1) % 3;
        const j = (k + 2) % 3;
        p[i] = q[i] * @cos(angle) - q[j] * @sin(angle);
        p[j] = q[i] * @sin(angle) + q[j] * @cos(angle);
        p.* = vec.add(p.*, shift);
    }
    return .{ .verts = verts, .tris = s.tris };
}

/// What the operations keep and remove must add up, whatever the overlap.
fn expectConsistent(a: A, host: Solid, others: []const Solid) !f64 {
    var budget: Budget = .{ .scratch = testing.allocator };
    var measure: Measure = .{};
    const whole = measure.add(host);
    for (others) |s| _ = measure.add(s);
    const precision = 4 * tolerance(measure.extent) * measure.area;
    const common = testVolume(try evaluate(a, &budget, &.{host}, others, .intersect));
    const added = testVolume(try evaluate(a, &budget, others, &.{}, .join));
    try expectSolid(a, try evaluate(a, &budget, &.{host}, others, .subtract), whole - common, precision);
    try expectSolid(a, try evaluate(a, &budget, try std.mem.concat(a, Solid, &.{ &.{host}, others }), &.{}, .join), whole + added - common, precision);
    return common;
}

test "rotated operands stay closed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box = try testBox(a, @splat(-1), @splat(1));
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..200) |_| {
        // Two rotations about coordinate axes reach a general position.
        const once = try turned(a, box, 2, r.float(f64) * 6, @splat(0));
        const other = try turned(a, once, 0, r.float(f64) * 6, .{ r.float(f64) - 0.5, r.float(f64) - 0.5, r.float(f64) - 0.5 });
        const common = try expectConsistent(a, box, &.{other});
        try testing.expect(common > 0 and common < 8);
    }
}

test "an edge that starts next to a face and leaves it slowly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 2, 2, 4 });
    // Less than the tolerance away at one end, far beyond it at the other.
    for ([_]f64{ 1e-6, 1e-5, 3e-4, 2e-3, 0.02 }) |slope| for ([_]f64{ 0, 0.3, 0.6, 0.9, 1.2, 3 }) |gap| {
        for ([_]f64{ -1, 1 }) |sign| for (0..2) |axis| {
            const box = try testBox(a, .{ 0, 0, 0 }, .{ 1, 1, 2.5 });
            const cutter = try turned(a, box, axis, sign * slope, .{ 1.3, 2 + sign * gap * tolerance(4), 0.5 });
            _ = try expectConsistent(a, host, &.{cutter});
        };
    };
}

test "a solid that touches the middle of a face" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 2, 2, 2 });
    const box = try testBox(a, @splat(0), @splat(1));
    // With an edge, and then with a corner.
    const edge = try turned(a, box, 2, -0.7, .{ 2, 1, 0.5 });
    const corner = try turned(a, try turned(a, box, 2, -0.7, @splat(0)), 1, 0.7, .{ 2, 1, 1 });
    for ([_]Solid{ edge, corner }) |other| try testing.expectApproxEqAbs(0, try expectConsistent(a, host, &.{other}), 1e-9);
}

fn testPrism(a: A, sides: u32, size: V) !Solid {
    const verts = try a.alloc(V, 2 * sides);
    for (verts, 0..) |*p, i| {
        const angle = std.math.tau * @as(f64, @floatFromInt(i % sides)) / @as(f64, @floatFromInt(sides));
        p.* = .{ size[0] * @cos(angle), size[1] * @sin(angle), if (i < sides) 0 else size[2] };
    }
    var tris: std.ArrayList(Tri) = .empty;
    for (1..sides - 1) |i| {
        const k: u32 = @intCast(i);
        try tris.appendSlice(a, &.{ .{ 0, k + 1, k }, .{ sides, sides + k, sides + k + 1 } });
    }
    for (0..sides) |i| {
        const k: u32 = @intCast(i);
        const n = (k + 1) % sides;
        try tris.appendSlice(a, &.{ .{ k, n, n + sides }, .{ k, n + sides, k + sides } });
    }
    return .{ .verts = verts, .tris = tris.items };
}

test "solids that graze each other keep their volume" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..450) |seed| {
        var random: std.Random.DefaultPrng = .init(seed);
        const r = random.random();
        defer _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var solids: [4]Solid = undefined;
        for (&solids) |*s| {
            const size = V{ 0.2 + r.float(f64), 0.2 + r.float(f64), 0.2 + 3 * r.float(f64) };
            s.* = if (r.boolean()) try testBox(a, @splat(0), size) else try testPrism(a, 3 + r.uintLessThan(u32, 30), size);
        }
        // A corner of each other solid lies a few tolerances from an edge of
        // the host, and their faces are parallel, nearly so, or at any angle.
        const host = solids[0].verts;
        const others = solids[1..][0 .. 1 + r.uintLessThan(usize, 3)];
        for (others) |*s| {
            const spread = [_]f64{ 0, 1e-5, 0.02, 6 };
            for (0..3) |k| s.* = try turned(a, s.*, k, (r.float(f64) - 0.5) * spread[r.uintLessThan(usize, 4)], @splat(0));
            const from = host[r.uintLessThan(usize, host.len)];
            const to = host[r.uintLessThan(usize, host.len)];
            var shift = vec.sub(vec.add(from, vec.scale(vec.sub(to, from), r.float(f64))), s.verts[r.uintLessThan(usize, s.verts.len)]);
            for (&shift) |*x| x.* += (r.float(f64) - 0.5) * 4 * tolerance(4);
            s.* = try turned(a, s.*, 0, 0, shift);
        }
        _ = try expectConsistent(a, solids[0], others);
    }
}

test "allocation failure and an exhausted budget are reported" {
    const Check = struct {
        fn run(gpa: A) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const host = try testBox(a, @splat(0), @splat(2));
            const cutter = try testBox(a, .{ 0.5, 0, 0.5 }, .{ 1.5, 2, 1.5 });
            var budget: Budget = .{ .scratch = gpa };
            try testing.expectEqual(32, (try evaluate(a, &budget, &.{host}, &.{cutter}, .subtract)).tris.len);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), @splat(2));
    const cutter = try testBox(a, @splat(1), @splat(3));
    var budget: Budget = .{ .scratch = testing.allocator, .work = 100 };
    try testing.expectError(error.BooleanOperationFailed, evaluate(a, &budget, &.{host}, &.{cutter}, .subtract));
}
