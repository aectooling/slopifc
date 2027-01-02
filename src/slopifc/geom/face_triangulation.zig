//! Triangles for one planar face given as a set of directed boundary edges with
//! the material on their left. Holes, separate pieces and boundaries that touch
//! at a vertex are all fine. Every boundary vertex is used, so neighbouring
//! faces keep meeting edge to edge, and no triangle is degenerate.
//!
//! Coordinates are f32 values widened to f64. Dropping one axis keeps them
//! exact, so the orientation tests hold for the stored mesh as well.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const vec = geom.vec;
const planar = @import("planar_boolean.zig");
const bridge_holes = @import("bridge_holes.zig");
const convex_loop = @import("convex_loop.zig");
const V = vec.Vec3;
const P = [2]f64;
const A = std.mem.Allocator;
const Tri = [3]u32;
const Error = planar.Error;
const none = std.math.maxInt(u32);

fn orient(a: P, b: P, c: P) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

const Loop = struct {
    nodes: []u32,
    area: f64,
    left: u32 = 0,
    parent: u32 = none,
    bounds: Span = .{},

    fn before(points: []const P, x: Loop, y: Loop) bool {
        return leftOf(points[x.nodes[x.left]], points[y.nodes[y.left]]);
    }
};

fn leftOf(p: P, q: P) bool {
    return if (p[0] != q[0]) p[0] < q[0] else p[1] < q[1];
}

/// Bounds the memory for one face, which grows with its corners. A limit in
/// bytes would let WebAssembly give up earlier, where an arena takes more.
const max_face_corners = 100_000;

/// Triangles for the corners of `outer` and then of each hole, for faces with
/// more holes than the bridge search in `bridge_holes.zig` can afford. They
/// wind with `normal`, for corners that are stored relative to `origin`.
pub fn triangulateRings(allocator: A, outer: []const V, holes: []const []const V, origin: V, normal: V) error{ OutOfMemory, InvalidPolygon, MeshTooLarge }![]Tri {
    var corners = outer.len;
    for (holes) |hole| corners +|= hole.len;
    if (corners > max_face_corners) return error.MeshTooLarge;
    // The scratch memory of a product gives nothing back before the product ends.
    var arena = std.heap.ArenaAllocator.init(@import("preparation_context.zig").targetAllocator());
    defer arena.deinit();
    const tris = cutRings(arena.allocator(), outer, holes, origin, normal, null, &.{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.GeometryTooLarge, error.MeshTooLarge => error.MeshTooLarge,
        error.BooleanOperationFailed, error.InvalidPolygon => error.InvalidPolygon,
    };
    return allocator.dupe(Tri, tris);
}

/// Recovery for a rejected indexed face only. A repeated projected point
/// is insufficient: both visits must use the same exact 3D coordinates.
pub fn pinched(allocator: A, outer: []const V, holes: []const []const V, flat: []const P, lengths: []const usize) error{OutOfMemory}!?[]const Tri {
    if (flat.len > 512 or outer.len < 6 or holes.len == 0) return null;
    var pair: ?[2]u32 = null;
    for (outer, 0..) |p, i| {
        for (outer[0..i], 0..) |q, j| {
            if (!std.meta.eql(p, q)) continue;
            if (pair != null) return null;
            pair = .{ @intCast(j), @intCast(i) };
        }
    }
    const contact = pair orelse return null;
    const normal = vec.newellUnitNormal(outer) orelse return null;
    var arena = std.heap.ArenaAllocator.init(@import("preparation_context.zig").targetAllocator());
    defer arena.deinit();
    const a = arena.allocator();
    const expected = bridge_holes.validatePinch(a, flat, outer.len, lengths, contact) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const tris = cutRings(a, outer, holes, outer[0], normal, contact, lengths) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var twice: f64 = 0;
    for (tris) |t| {
        const signed = orient(flat[t[0]], flat[t[1]], flat[t[2]]);
        if (!(signed > 0)) return null;
        twice += signed;
    }
    if (!(@abs(twice * 0.5 - expected) <= expected * 1e-9)) return null;
    return try allocator.dupe(Tri, tris);
}

/// No triangle is degenerate or turned over and together they are bounded by
/// the rings, so the holes lie inside the outer ring and apart from each other.
/// Only a ring that crosses itself does not show in them.
fn cutRings(a: A, outer: []const V, holes: []const []const V, origin: V, normal: V, contact: ?[2]u32, lengths: []const usize) (Error || error{ InvalidPolygon, MeshTooLarge })![]const Tri {
    var drop: usize = 0;
    for (1..3) |k| if (@abs(normal[k]) > @abs(normal[drop])) {
        drop = k;
    };
    const next = (drop + 1) % 3;
    const last = (drop + 2) % 3;
    const axes: [2]usize = if (normal[drop] > 0) .{ next, last } else .{ last, next };

    var points: std.ArrayList(V) = .empty;
    var edges: std.ArrayList(planar.Edge) = .empty;
    var budget: planar.Budget = .{ .scratch = a };
    for (0..holes.len + 1) |r| {
        const corners = if (r == 0) outer else holes[r - 1];
        const first: u32 = @intCast(points.items.len);
        const ring = try a.alloc(P, corners.len);
        for (corners, ring) |p, *flat| {
            var stored: V = undefined;
            for (&stored, p, origin) |*value, coordinate, start| value.* = @as(f32, @floatCast(coordinate - start));
            try points.append(a, stored);
            flat.* = .{ stored[axes[0]], stored[axes[1]] };
        }
        const convex = convex_loop.weakConvexWinding(ring) != null;
        if (!convex) try budget.chargePairs(ring.len, ring.len);
        var work = bridge_holes.max_work;
        if (r != 0 or contact == null) try bridge_holes.validateSimple(0, ring, convex, &work);
        var area: f64 = 0;
        for (ring, 0..) |p, i| area += orient(ring[0], p, ring[(i + 1) % ring.len]);
        const forward = (area > 0) == (r == 0);
        for (0..ring.len) |i| {
            var from = first + @as(u32, @intCast(i));
            var to = first + @as(u32, @intCast((i + 1) % ring.len));
            if (contact) |pair| {
                if (from == pair[1]) from = pair[0];
                if (to == pair[1]) to = pair[0];
            }
            try edges.append(a, .{ .face = 0, .from = if (forward) from else to, .to = if (forward) to else from });
        }
    }
    if (contact) |pair| {
        // Rounding may introduce another touch or close a narrow gap.
        const flat = try a.alloc(P, points.items.len);
        for (flat, points.items) |*p, v| p.* = .{ v[axes[0]], v[axes[1]] };
        _ = try bridge_holes.validatePinch(a, flat, outer.len, lengths, pair);
    }
    std.mem.sort(planar.Edge, edges.items, {}, planar.Edge.undirected);
    return triangulate(a, &budget, points.items, axes, edges.items);
}

/// `edges` are sorted by their undirected end points. `axes` are the two
/// coordinates that show the face counterclockwise.
pub fn triangulate(a: A, budget: *planar.Budget, points: []const V, axes: [2]usize, edges: []planar.Edge) Error![]const Tri {
    // A seam walked both ways inside the face is not a boundary.
    var count: usize = 0;
    var i: usize = 0;
    while (i < edges.len) {
        const lo = @min(edges[i].from, edges[i].to);
        const hi = @max(edges[i].from, edges[i].to);
        var balance: i32 = 0;
        while (i < edges.len and @min(edges[i].from, edges[i].to) == lo and @max(edges[i].from, edges[i].to) == hi) : (i += 1) {
            balance += if (edges[i].from == lo) 1 else -1;
        }
        if (balance == 0) continue;
        if (balance != 1 and balance != -1) return error.BooleanOperationFailed;
        edges[count] = .{ .face = 0, .from = if (balance > 0) lo else hi, .to = if (balance > 0) hi else lo };
        count += 1;
    }
    if (count == 0) return &.{};
    if (count < 3) return error.BooleanOperationFailed;
    const outline = edges[0..count];
    std.mem.sort(planar.Edge, outline, {}, struct {
        fn before(_: void, x: planar.Edge, y: planar.Edge) bool {
            return if (x.from != y.from) x.from < y.from else x.to < y.to;
        }
    }.before);

    // Work on the face's own vertices.
    var ids: std.ArrayList(u32) = .empty;
    var flat: std.ArrayList(P) = .empty;
    var starts: std.ArrayList(u32) = .empty;
    for (outline, 0..) |e, k| {
        if (k > 0 and outline[k - 1].from == e.from) continue;
        try ids.append(a, e.from);
        try flat.append(a, .{ points[e.from][axes[0]], points[e.from][axes[1]] });
        try starts.append(a, @intCast(k));
    }
    try starts.append(a, @intCast(count));
    const targets = try a.alloc(u32, count);
    for (outline, targets) |e, *t| t.* = findNode(ids.items, e.to) orelse return error.BooleanOperationFailed;

    var face: Triangulator = .{ .a = a, .budget = budget, .flat = flat.items };
    // Follow the boundary. Where it touches itself, the first edge clockwise
    // from the way back keeps the same material on the left.
    var loops: std.ArrayList(Loop) = .empty;
    const used = try a.alloc(bool, count);
    @memset(used, false);
    for (0..ids.items.len) |node| for (starts.items[node]..starts.items[node + 1]) |first| {
        if (used[first]) continue;
        var nodes: std.ArrayList(u32) = .empty;
        var from: u32 = @intCast(node);
        var edge = first;
        while (!used[edge]) {
            used[edge] = true;
            try nodes.append(a, from);
            const to = targets[edge];
            const candidates = targets[starts.items[to]..starts.items[to + 1]];
            var best: usize = 0;
            for (candidates[1..], 1..) |target, n| {
                if (sooner(flat.items[to], flat.items[from], flat.items[target], flat.items[candidates[best]])) best = n;
            }
            edge = starts.items[to] + best;
            from = to;
        }
        if (edge != first or nodes.items.len < 3) return error.BooleanOperationFailed;
        var loop: Loop = .{ .nodes = nodes.items, .area = 0 };
        const origin = flat.items[nodes.items[0]];
        for (nodes.items, 0..) |n, k| {
            const p = flat.items[n];
            loop.bounds.include(p);
            loop.area += orient(origin, p, flat.items[nodes.items[(k + 1) % nodes.items.len]]);
            if (leftOf(p, flat.items[nodes.items[loop.left]])) loop.left = @intCast(k);
        }
        if (loop.area == 0) return error.BooleanOperationFailed;
        try loops.append(a, loop);
    };
    std.mem.sort(Loop, loops.items, @as([]const P, flat.items), Loop.before);
    for (loops.items) |*hole| {
        if (hole.area > 0) continue;
        const p = flat.items[hole.nodes[hole.left]];
        for (loops.items, 0..) |outer, k| {
            if (outer.area < 0 or (hole.parent != none and loops.items[hole.parent].area <= outer.area)) continue;
            try budget.charge(outer.nodes.len);
            if (contains(flat.items, outer.nodes, p)) hole.parent = @intCast(k);
        }
        if (hole.parent == none) return error.BooleanOperationFailed;
    }
    for (loops.items, 0..) |outer, k| {
        if (outer.area < 0) continue;
        face.ring.clearRetainingCapacity();
        try face.ring.appendSlice(a, outer.nodes);
        face.spans.clearRetainingCapacity();
        // Holes join from left to right, so each can reach the ring.
        for (loops.items, 0..) |hole, h| if (hole.parent == k) try face.join(loops.items, h);
        const start = face.tris.items.len;
        try face.clip();
        try face.improve(points, ids.items, start);
    }
    for (face.tris.items) |*t| for (t) |*n| {
        n.* = ids.items[n.*];
    };
    return face.tris.items;
}

fn findNode(ids: []const u32, id: u32) ?u32 {
    var lo: usize = 0;
    var hi = ids.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ids[mid] < id) lo = mid + 1 else hi = mid;
    }
    return if (lo < ids.len and ids[lo] == id) @intCast(lo) else null;
}

/// Whether the direction to `x` comes before the one to `y`, turning
/// clockwise around `at` from `back`.
fn sooner(at: P, back: P, x: P, y: P) bool {
    const sx = orient(at, back, x);
    const sy = orient(at, back, y);
    if ((sx < 0) != (sy < 0)) return sx < 0;
    return orient(at, x, y) < 0;
}

fn contains(flat: []const P, nodes: []const u32, p: P) bool {
    var inside = false;
    for (nodes, 0..) |n, i| {
        const a = flat[n];
        const b = flat[nodes[(i + 1) % nodes.len]];
        if ((a[1] > p[1]) == (b[1] > p[1])) continue;
        const lo, const hi = if (a[1] < b[1]) .{ a, b } else .{ b, a };
        if (orient(lo, hi, p) > 0) inside = !inside;
    }
    return inside;
}

/// Consecutive ring edges, including their end points. A splice changes
/// only the span containing the selected vertex. Lengths rather than
/// absolute indices leave subsequent spans valid when the ring grows.
const Span = struct {
    len: usize = 0,
    low: P = @splat(std.math.inf(f64)),
    high: P = @splat(-std.math.inf(f64)),

    fn include(self: *Span, p: P) void {
        for (0..2) |k| {
            self.low[k] = @min(self.low[k], p[k]);
            self.high[k] = @max(self.high[k], p[k]);
        }
    }

    fn near(self: Span, p: P, distance: f64) bool {
        const dx = @max(0, self.low[0] - p[0], p[0] - self.high[0]);
        const dy = @max(0, self.low[1] - p[1], p[1] - self.high[1]);
        return dx * dx + dy * dy <= distance;
    }

    fn overlaps(self: Span, p: P, q: P) bool {
        for (0..2) |k| {
            if (self.high[k] < @min(p[k], q[k]) or self.low[k] > @max(p[k], q[k])) return false;
        }
        return true;
    }
};

const Triangulator = struct {
    a: A,
    budget: *planar.Budget,
    flat: []const P,
    ring: std.ArrayList(u32) = .empty,
    spans: std.ArrayList(Span) = .empty,
    tris: std.ArrayList(Tri) = .empty,

    fn indexSplice(self: *Triangulator, at: usize, start: usize, len: usize) Error!void {
        const ring = self.ring.items;
        const block = 32;
        const count = @divCeil(len, block);
        try self.budget.charge(len + self.spans.items.len - at);
        if (count > 1) _ = try self.spans.addManyAt(self.a, at, count - 1);
        for (self.spans.items[at..][0..count], 0..) |*span, j| {
            const first = start + j * block;
            const end = @min(first + block, start + len);
            span.* = .{ .len = end - first };
            for (ring[first..end]) |id| span.include(self.flat[id]);
            span.include(self.flat[ring[end % ring.len]]);
        }
    }

    /// Connect a hole to the ring by an edge walked both ways, to the nearest
    /// vertex it can reach.
    fn join(self: *Triangulator, loops: []const Loop, index: usize) Error!void {
        const hole = loops[index];
        const m = hole.nodes[hole.left];
        const from = self.flat[m];
        const ring = self.ring.items;
        if (self.spans.items.len == 0) {
            try self.spans.append(self.a, .{});
            try self.indexSplice(0, 0, ring.len);
        }
        const Choice = struct {
            distance: f64,
            at: usize,
            fn before(x: @This(), y: @This()) bool {
                return if (x.distance != y.distance) x.distance < y.distance else x.at < y.at;
            }
        };
        var tried: Choice = .{ .distance = -1, .at = 0 };
        choose: while (true) {
            var choice: Choice = .{ .distance = std.math.inf(f64), .at = ring.len };
            try self.budget.charge(self.spans.items.len);
            var offset: usize = 0;
            var selected: usize = 0;
            var start: usize = 0;
            for (self.spans.items, 0..) |span, j| {
                defer offset += span.len;
                if (!span.near(from, choice.distance)) continue;
                try self.budget.charge(span.len);
                for (ring[offset..][0..span.len], offset..) |n, i| {
                    const d = P{ self.flat[n][0] - from[0], self.flat[n][1] - from[1] };
                    const other: Choice = .{ .distance = d[0] * d[0] + d[1] * d[1], .at = i };
                    if (tried.before(other) and other.before(choice)) {
                        choice = other;
                        selected = j;
                        start = offset;
                    }
                }
            }
            if (choice.at == ring.len) return error.BooleanOperationFailed;
            tried = choice;
            const i = choice.at;
            const r = ring[i];
            // The connection must leave the ring into the material.
            const before = self.flat[ring[(i + ring.len - 1) % ring.len]];
            const after = self.flat[ring[(i + 1) % ring.len]];
            const p = self.flat[r];
            if (orient(before, p, after) > 0) {
                if (!(orient(p, after, from) > 0 and orient(p, from, before) > 0)) continue;
            } else if (orient(p, before, from) >= 0 and orient(p, from, after) >= 0) continue;
            try self.budget.charge(self.spans.items.len);
            offset = 0;
            for (self.spans.items) |span| {
                defer offset += span.len;
                if (span.overlaps(from, p) and try self.blocked(ring, offset, span.len, r, m)) continue :choose;
            }
            for (loops[index..]) |other| {
                try self.budget.charge(1);
                // The loops are sorted by their leftmost point.
                if (other.bounds.low[0] > @max(from[0], p[0])) break;
                if (other.parent != hole.parent or !other.bounds.overlaps(from, p)) continue;
                if (try self.blocked(other.nodes, 0, other.nodes.len, r, m)) continue :choose;
            }
            try self.budget.charge(ring.len - i);
            const added = try self.ring.addManyAt(self.a, i + 1, hole.nodes.len + 2);
            const tail = hole.nodes[hole.left..];
            @memcpy(added[0..tail.len], tail);
            @memcpy(added[tail.len..][0..hole.left], hole.nodes[0..hole.left]);
            added[hole.nodes.len..][0..2].* = .{ m, r };
            try self.indexSplice(selected, start, self.spans.items[selected].len + added.len);
            return;
        }
    }

    fn blocked(self: *Triangulator, nodes: []const u32, start: usize, len: usize, r: u32, m: u32) Error!bool {
        try self.budget.charge(len);
        const p = self.flat[r];
        const q = self.flat[m];
        for (nodes[start..][0..len], start..) |n, i| {
            const k = nodes[(i + 1) % nodes.len];
            const c = self.flat[n];
            const d = self.flat[k];
            const side_c = orient(p, q, c);
            if (n != r and n != m and side_c == 0 and between(p, q, c)) return true;
            if (n == r or n == m or k == r or k == m) continue;
            const side_d = orient(p, q, d);
            if ((side_c > 0) == (side_d > 0) or side_c == 0 or side_d == 0) continue;
            if ((orient(c, d, p) > 0) != (orient(c, d, q) > 0)) return true;
        }
        return false;
    }

    /// Cut off corners that contain no other vertex. None is left early only
    /// if the boundary crosses itself.
    fn clip(self: *Triangulator) Error!void {
        const ring = self.ring.items;
        const n: u32 = @intCast(ring.len);
        const next = try self.a.alloc(u32, n);
        const prev = try self.a.alloc(u32, n);
        const convex = try self.a.alloc(bool, n);
        for (0..n) |i| {
            next[i] = @intCast((i + 1) % n);
            prev[i] = @intCast((i + n - 1) % n);
        }
        for (convex, 0..) |*c, i| c.* = self.corner(prev[i], @intCast(i), next[i]) > 0;
        // Only these can lie in an ear. Corners never stop being convex.
        // A long row of slots can share either coordinate. Index both so an
        // ear tests only the smaller of the two candidate sets.
        const count = std.mem.countScalar(bool, convex, false);
        var hollow: [2][]Hollow = undefined;
        for (&hollow, 0..) |*index, axis| {
            index.* = try self.a.alloc(Hollow, count);
            var j: usize = 0;
            for (convex, 0..) |c, i| if (!c) {
                index.*[j] = .{ .coordinate = self.flat[ring[i]][axis], .at = @intCast(i) };
                j += 1;
            };
            std.mem.sort(Hollow, index.*, {}, Hollow.before);
        }
        var left = n;
        var misses: u32 = 0;
        var i: u32 = 0;
        while (left > 3) {
            if (misses == left) return error.BooleanOperationFailed;
            const p = prev[i];
            const q = next[i];
            if (!convex[i] or !try self.isEar(p, i, q, convex, hollow)) {
                i = q;
                misses += 1;
                continue;
            }
            misses = 0;
            left -= 1;
            try self.tris.append(self.a, .{ ring[p], ring[i], ring[q] });
            next[p] = q;
            prev[q] = p;
            for ([_]u32{ p, q }) |k| convex[k] = self.corner(prev[k], k, next[k]) > 0;
            // Mark the removed corner, then skip one to avoid a fan.
            convex[i] = true;
            i = next[q];
        }
        const p = prev[i];
        const q = next[i];
        if (!(self.corner(p, i, q) > 0)) return error.BooleanOperationFailed;
        try self.tris.append(self.a, .{ ring[p], ring[i], ring[q] });
    }

    fn corner(self: *Triangulator, p: u32, i: u32, q: u32) f64 {
        const ring = self.ring.items;
        return orient(self.flat[ring[p]], self.flat[ring[i]], self.flat[ring[q]]);
    }

    /// A corner that is not convex, ordered by one coordinate.
    const Hollow = struct {
        coordinate: f64,
        at: u32,

        fn before(_: void, a: Hollow, b: Hollow) bool {
            return a.coordinate < b.coordinate;
        }

        fn against(x: f64, item: Hollow) std.math.Order {
            return std.math.order(x, item.coordinate);
        }

        /// Keep the part of this sorted range that can lie on or left of
        /// a -> b. At a fixed coordinate, orient is largest at one extreme
        /// of the other axis. There it varies monotonically along the range,
        /// so strictly negative values rule out a whole prefix or suffix.
        fn trim(items: []Hollow, axis: usize, other: []const Hollow, a: P, b: P, budget: *planar.Budget) Error![]Hollow {
            const high = if (axis == 0) b[0] > a[0] else b[1] < a[1];
            const increasing = if (axis == 0) b[1] < a[1] else b[0] > a[0];
            var w: P = undefined;
            w[1 - axis] = other[if (high) other.len - 1 else 0].coordinate;
            var lo: usize = 0;
            var hi = items.len;
            while (lo < hi) {
                try budget.charge(1);
                const mid = lo + (hi - lo) / 2;
                w[axis] = items[mid].coordinate;
                if ((orient(a, b, w) < 0) == increasing) lo = mid + 1 else hi = mid;
            }
            return if (increasing) items[lo..] else items[0..lo];
        }
    };

    fn isEar(self: *Triangulator, p: u32, i: u32, q: u32, convex: []const bool, hollow: [2][]Hollow) Error!bool {
        const ring = self.ring.items;
        const a = self.flat[ring[p]];
        const b = self.flat[ring[i]];
        const c = self.flat[ring[q]];
        var candidates = hollow[0];
        var along: usize = 0;
        for (hollow, 0..) |index, axis| {
            const first = std.sort.lowerBound(Hollow, index, @min(a[axis], b[axis], c[axis]), Hollow.against);
            const count = std.sort.upperBound(Hollow, index[first..], @max(a[axis], b[axis], c[axis]), Hollow.against);
            if (count < candidates.len) {
                candidates = index[first..][0..count];
                along = axis;
            }
            if (candidates.len == 0) break;
        }
        // Long, thin ears can span most of a row of slots even when
        // they only touch that row at one end.
        if (candidates.len > 32) {
            const other = hollow[1 - along];
            candidates = try Hollow.trim(candidates, along, other, a, b, self.budget);
            candidates = try Hollow.trim(candidates, along, other, b, c, self.budget);
            candidates = try Hollow.trim(candidates, along, other, c, a, self.budget);
        }
        try self.budget.charge(candidates.len + 1);
        for (candidates) |item| {
            const k = item.at;
            const node = ring[k];
            if (convex[k] or node == ring[p] or node == ring[i] or node == ring[q]) continue;
            const w = self.flat[node];
            if (orient(a, b, w) >= 0 and orient(b, c, w) >= 0 and orient(c, a, w) >= 0) return false;
        }
        return true;
    }

    /// Flip diagonals until each pair of triangles is Delaunay. The widest
    /// triangles survive later placement and rounding best.
    fn improve(self: *Triangulator, points: []const V, ids: []const u32, start: usize) Error!void {
        const tris = self.tris.items[start..];
        if (tris.len < 2) return;
        const Side = struct {
            lo: u32,
            hi: u32,
            at: u32,
            fn before(_: void, x: @This(), y: @This()) bool {
                if (x.lo != y.lo) return x.lo < y.lo;
                return if (x.hi != y.hi) x.hi < y.hi else x.at < y.at;
            }
        };
        // Triangle side 3t+i runs from corner i to corner i+1.
        const sides = try self.a.alloc(Side, tris.len * 3);
        for (tris, 0..) |t, n| for (0..3) |i| {
            const x = t[i];
            const y = t[(i + 1) % 3];
            sides[3 * n + i] = .{ .lo = @min(x, y), .hi = @max(x, y), .at = @intCast(3 * n + i) };
        };
        std.mem.sort(Side, sides, {}, Side.before);
        const across = try self.a.alloc(u32, sides.len);
        @memset(across, none);
        var i: usize = 0;
        while (i + 1 < sides.len) : (i += 1) {
            if (sides[i].lo != sides[i + 1].lo or sides[i].hi != sides[i + 1].hi) continue;
            across[sides[i].at] = sides[i + 1].at;
            across[sides[i + 1].at] = sides[i].at;
            i += 1;
        }
        var open: std.ArrayList(u32) = .empty;
        for (0..sides.len) |k| try open.append(self.a, @intCast(k));
        var flips = tris.len * 64;
        while (open.pop()) |at| {
            const twin = across[at];
            if (twin == none) continue;
            try self.budget.charge(1);
            const t = &tris[at / 3];
            const s = &tris[twin / 3];
            const j = at % 3;
            const k = twin % 3;
            const x = t[j];
            const y = t[(j + 1) % 3];
            const top = t[(j + 2) % 3];
            const low = s[(k + 2) % 3];
            if (!(orient(self.flat[x], self.flat[low], self.flat[top]) > 0 and orient(self.flat[low], self.flat[y], self.flat[top]) > 0)) continue;
            const above = angle(points[ids[top]], points[ids[x]], points[ids[y]]);
            const below = angle(points[ids[low]], points[ids[x]], points[ids[y]]);
            // The sine of the summed angles is negative beyond 180 degrees.
            if (!(above[1] * below[0] + above[0] * below[1] < -1e-9)) continue;
            if (flips == 0) return;
            flips -= 1;
            const t_next = across[at / 3 * 3 + (j + 1) % 3];
            const t_last = across[at / 3 * 3 + (j + 2) % 3];
            const s_next = across[twin / 3 * 3 + (k + 1) % 3];
            const s_last = across[twin / 3 * 3 + (k + 2) % 3];
            t.* = .{ x, low, top };
            s.* = .{ low, y, top };
            const t0 = at / 3 * 3;
            const s0 = twin / 3 * 3;
            for ([_][2]u32{ .{ t0, s_next }, .{ t0 + 1, s0 + 2 }, .{ t0 + 2, t_last }, .{ s0, s_last }, .{ s0 + 1, t_next } }) |pair| {
                across[pair[0]] = pair[1];
                if (pair[1] != none) across[pair[1]] = pair[0];
            }
            try open.appendSlice(self.a, &.{ t0, t0 + 2, s0, s0 + 1 });
        }
    }

    /// Cosine and sine of the angle at `p` between `x` and `y`.
    fn angle(p: V, x: V, y: V) P {
        const u = vec.sub(x, p);
        const w = vec.sub(y, p);
        const scale = vec.length(u) * vec.length(w);
        return .{ vec.dot(u, w) / scale, vec.length(vec.cross(u, w)) / scale };
    }
};

fn between(p: P, q: P, x: P) bool {
    const d = P{ q[0] - p[0], q[1] - p[1] };
    const t = (x[0] - p[0]) * d[0] + (x[1] - p[1]) * d[1];
    return t > 0 and t < d[0] * d[0] + d[1] * d[1];
}

test "ear pruning keeps boundary points in either search direction" {
    const Hollow = Triangulator.Hollow;
    var items: [9]Hollow = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .coordinate = @as(f64, @floatFromInt(i)) - 4, .at = @intCast(i) };
    const other = items[2..7];
    var budget: planar.Budget = .{ .scratch = std.testing.allocator };
    for (0..2) |axis| {
        for ([_]P{ .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 } }) |end| {
            const kept = try Hollow.trim(&items, axis, other, .{ 0, 0 }, end, &budget);
            // Compare with testing both extremes, including equality at the diagonal.
            for (items) |item| {
                const x = item.coordinate;
                const lo: P = if (axis == 0) .{ x, -2 } else .{ -2, x };
                const hi: P = if (axis == 0) .{ x, 2 } else .{ 2, x };
                const possible = orient(.{ 0, 0 }, end, lo) >= 0 or orient(.{ 0, 0 }, end, hi) >= 0;
                try std.testing.expectEqual(possible, x >= kept[0].coordinate and x <= kept[kept.len - 1].coordinate);
            }
        }
    }
}

test "long rows of slots clip within budget on either axis" {
    const slots = 512;
    var flat: [4 * slots + 4]P = undefined;
    flat[0] = .{ 0, 0 };
    for (0..slots) |i| {
        const x: f64 = @floatFromInt(4 * i + 1);
        flat[4 * i + 1 ..][0..4].* = .{ .{ x, 0 }, .{ x, 1 }, .{ x + 2, 1 }, .{ x + 2, 0 } };
    }
    flat[flat.len - 3 ..].* = .{ .{ 4 * slots, 0 }, .{ 4 * slots, 2 }, .{ 0, 2 } };
    for (0..2) |_| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Scanning the full axis ranges takes over 500,000 charges.
        var budget: planar.Budget = .{ .scratch = a, .work = 64_000 };
        var face: Triangulator = .{ .a = a, .budget = &budget, .flat = &flat };
        for (0..flat.len) |i| try face.ring.append(a, @intCast(i));
        try face.clip();
        try std.testing.expectEqual(flat.len - 2, face.tris.items.len);
        var area: f64 = 0;
        for (face.tris.items) |t| {
            const twice = orient(flat[t[0]], flat[t[1]], flat[t[2]]);
            try std.testing.expect(twice > 0);
            area += twice / 2;
        }
        try std.testing.expectEqual(6 * slots, area);
        for (&flat) |*p| {
            const x = p[0];
            p.* = .{ -p[1], x };
        }
    }
}

test "an indexed face can return to an exact corner around a cutout, preserving a second hole" {
    const a = std.testing.allocator;
    const outer = [_]V{
        .{ 0, 0, 0 }, .{ 8, 0, 0 }, .{ 8, 8, 0 }, .{ 0, 8, 0 },
        .{ 0, 4, 0 }, .{ 2, 5, 0 }, .{ 2, 3, 0 }, .{ 0, 4, 0 },
    };
    const hole = [_]V{ .{ 5, 3, 0 }, .{ 5, 5, 0 }, .{ 7, 5, 0 }, .{ 7, 3, 0 } };
    var flat: [outer.len + hole.len]P = undefined;
    for (outer ++ hole, &flat) |v, *p| p.* = .{ v[0], v[1] };
    const tris = try pinched(a, &outer, &.{&hole}, &flat, &.{4}) orelse return error.MissingFace;
    defer a.free(tris);
    var area: f64 = 0;
    for (tris) |t| {
        const signed = orient(flat[t[0]], flat[t[1]], flat[t[2]]) / 2;
        try std.testing.expect(signed > 0);
        area += signed;
    }
    try std.testing.expectEqual(58, area);

    var changed = outer;
    changed[7][2] = 1e-12;
    try std.testing.expect(try pinched(a, &changed, &.{&hole}, &flat, &.{4}) == null);
    // Same orientation would double-cover the inset.
    changed = outer;
    std.mem.swap(V, &changed[5], &changed[6]);
    std.mem.swap(P, &flat[5], &flat[6]);
    try std.testing.expect(try pinched(a, &changed, &.{&hole}, &flat, &.{4}) == null);
    // A crossing is still rejected even when the contact itself is exact.
    changed[5] = .{ 9, 5, 0 };
    changed[6] = .{ 2, 3, 0 };
    flat[5] = .{ 9, 5 };
    flat[6] = .{ 2, 3 };
    try std.testing.expect(try pinched(a, &changed, &.{&hole}, &flat, &.{4}) == null);
    // A narrow gap to the rectangular hole disappears on f32 conversion.
    changed[5] = .{ 5 - 1e-8, 4, 0 };
    flat[5] = .{ 5 - 1e-8, 4 };
    try std.testing.expect(try pinched(a, &changed, &.{&hole}, &flat, &.{4}) == null);
}
