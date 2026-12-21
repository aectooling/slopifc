//! Regularized booleans on bounded, oriented polyhedral boundaries. All scratch
//! belongs to the caller's per-tree arena. Mesh coordinates stay f64 between nodes.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const v = geom.vec;
const V = v.Vec3;
const A = std.mem.Allocator;
const Tri = [3]u32;
pub const PolySolid = geom.taxonomy.Faceted;
pub const Op = enum { join, intersect, subtract };
pub const max_faces = 4096;
pub const max_depth = 16;
const max_output = 32768;
const empty: PolySolid = .{ .verts = &.{}, .tris = &.{} };
const E = error{ OutOfMemory, BooleanOperationFailed, UnsupportedBooleanOperand };
pub const Budget = struct {
    work: usize = 200_000_000,
    polygons: usize = 65_536,

    fn charge(self: *Budget, count: usize) E!void {
        if (count > self.work) {
            return error.BooleanOperationFailed;
        }
        self.work -= count;
    }
};

// These run in every inner CSG loop. Inline them on all targets so the vectors
// stay in registers instead of passing through memory on each call.
inline fn normalAt(a: V, b: V, c: V) V {
    return cross(sub(b, a), sub(c, a));
}
inline fn distanceToPlane(p: V, origin: V, normal: V) f64 {
    return dot(sub(p, origin), normal);
}
inline fn add(a: V, b: V) V {
    return @call(.always_inline, v.add, .{ a, b });
}
inline fn sub(a: V, b: V) V {
    return @call(.always_inline, v.sub, .{ a, b });
}
inline fn cross(a: V, b: V) V {
    return @call(.always_inline, v.cross, .{ a, b });
}
inline fn scale(a: V, b: f64) V {
    return @call(.always_inline, v.scale, .{ a, b });
}
inline fn length(a: V) f64 {
    return @call(.always_inline, v.length, .{a});
}
inline fn dot(a: V, b: V) f64 {
    return @call(.always_inline, v.dot, .{ a, b });
}

pub const Box = struct {
    lo: V,
    hi: V,

    pub noinline fn of(points: []const V) Box {
        @branchHint(.cold);
        var b: Box = .{ .lo = points[0], .hi = points[0] };
        for (points[1..]) |p| for (0..3) |i| {
            b.lo[i] = @min(b.lo[i], p[i]);
            b.hi[i] = @max(b.hi[i], p[i]);
        };
        return b;
    }

    inline fn overlaps(b: Box, c: Box, eps: f64) bool {
        for (0..3) |i| if (b.lo[i] > c.hi[i] + eps or c.lo[i] > b.hi[i] + eps) return false;
        return true;
    }

    // Regularized subtraction cannot remove volume across a shared face,
    // edge or vertex. Do not subdivide a host along a touching cutter.
    pub fn overlapsVolume(b: Box, c: Box) bool {
        for (0..3) |i| if (b.hi[i] <= c.lo[i] or c.hi[i] <= b.lo[i]) return false;
        return true;
    }
};

const Face = struct {
    pts: [3]V,
    normal: V,
    box: Box,

    noinline fn faces(a: A, s: PolySolid, origin: V) E![]Face {
        @branchHint(.cold);
        const result = try @call(.never_inline, A.alloc, .{ a, Face, s.tris.len });
        for (s.tris, result) |t, *f| {
            for (t, 0..) |j, i| f.pts[i] = sub(s.verts[j], origin);
            const n = normalAt(f.pts[0], f.pts[1], f.pts[2]);
            const len = length(n);
            if (!(len > 0) or !std.math.isFinite(len)) return error.BooleanOperationFailed;
            f.normal = scale(n, 1 / len);
            f.box = Box.of(&f.pts);
        }
        return result;
    }
};

const Builder = struct {
    a: A,
    budget: *Budget,
    eps: f64,
    verts: std.ArrayList(V) = .empty,
    tris: std.ArrayList(Tri) = .empty,

    noinline fn point(b: *Builder, p: V) E!u32 {
        @branchHint(.cold);
        try b.budget.charge(b.verts.items.len);
        for (b.verts.items, 0..) |q, i| {
            if (@abs(p[0] - q[0]) <= b.eps and @abs(p[1] - q[1]) <= b.eps and @abs(p[2] - q[2]) <= b.eps) return @intCast(i);
        }
        try b.verts.append(b.a, p);
        return @intCast(b.verts.items.len - 1);
    }
    noinline fn triangle(b: *Builder, t: Tri) E!void {
        @branchHint(.cold);
        if (b.tris.items.len >= max_output) return error.BooleanOperationFailed;
        try b.tris.append(b.a, t);
    }
    fn solid(b: Builder) PolySolid {
        return .{ .verts = b.verts.items, .tris = b.tris.items, .verts_are_welded = true };
    }
};

/// Each directed edge stores its destination and the next edge with the same
/// origin. Its array index is also the triangle corner used by the link walk.
const Edges = struct {
    heads: []u32,
    links: []Link,
    budget: *Budget,
    const Link = struct { to: u32, next: u32 };
    const none = std.math.maxInt(u32);

    noinline fn find(edges: *const Edges, from: u32, to: u32) E!?u32 {
        var i = edges.heads[from];
        while (i != none) : (i = edges.links[i].next) {
            try edges.budget.charge(1);
            if (edges.links[i].to == to) return i;
        }
        return null;
    }

    noinline fn init(a: A, budget: *Budget, solid: PolySolid) E!Edges {
        const edges: Edges = .{
            .heads = try a.alloc(u32, solid.verts.len),
            .links = try a.alloc(Link, 3 * solid.tris.len),
            .budget = budget,
        };
        @memset(edges.heads, none);
        for (solid.tris, 0..) |t, i| for (t, 0..) |from, j| {
            const to = t[(j + 1) % 3];
            if (try edges.find(from, to) != null) return error.BooleanOperationFailed;
            const k = 3 * i + j;
            edges.links[k] = .{ .to = to, .next = edges.heads[from] };
            edges.heads[from] = @intCast(k);
        };
        return edges;
    }
};

pub noinline fn validate(a: A, budget: *Budget, s: PolySolid) E!void {
    @branchHint(.cold);
    if (s.tris.len == 0 or s.verts.len == 0) return error.BooleanOperationFailed;
    const edges = try Edges.init(a, budget, s);
    const visited = try @call(.never_inline, A.alloc, .{ a, bool, s.tris.len * 3 });
    const links = try @call(.never_inline, A.alloc, .{ a, bool, s.verts.len });
    @memset(visited, false);
    @memset(links, false);
    var volume: f64 = 0;
    const org = s.verts[0];
    for (s.tris, 0..) |t, i| {
        const p = s.verts[t[0]];
        const normal = normalAt(p, s.verts[t[1]], s.verts[t[2]]);
        if (!(dot(normal, normal) > 0)) return error.BooleanOperationFailed;
        volume += dot(sub(p, org), normal);
        // Each vertex link must form one cycle, including across cap seams.
        for (t, 0..) |id, j| {
            var k = 3 * i + j;
            if (visited[k]) continue;
            if (links[id]) return error.BooleanOperationFailed;
            links[id] = true;
            while (!visited[k]) {
                visited[k] = true;
                const other = s.tris[k / 3][(k % 3 + 2) % 3];
                k = (try edges.find(id, other)) orelse return error.BooleanOperationFailed;
            }
        }
    }
    if (!(volume > 0) or !std.math.isFinite(volume)) return error.BooleanOperationFailed;
}

/// Exact weld for producer meshes, including caps which duplicate positions.
pub noinline fn admit(a: A, budget: *Budget, src: PolySolid) E!PolySolid {
    if (src.tris.len == 0 or src.tris.len > max_faces or src.verts.len > max_faces * 3) return error.UnsupportedBooleanOperand;
    var b: Builder = .{ .a = a, .budget = budget, .eps = 0 };
    const ids = try @call(.never_inline, A.alloc, .{ a, u32, src.verts.len });
    for (src.verts, ids) |p, *id| {
        for (p) |x| if (!std.math.isFinite(x)) return error.UnsupportedBooleanOperand;
        id.* = try b.point(p);
    }
    for (src.tris) |t| {
        for (t) |id| if (id >= ids.len) return error.UnsupportedBooleanOperand;
        try b.triangle(.{ ids[t[0]], ids[t[1]], ids[t[2]] });
    }
    validate(a, budget, b.solid()) catch |err| return if (err == error.OutOfMemory) err else error.UnsupportedBooleanOperand;
    return b.solid();
}

const Fragment = struct { pts: []const V };
fn intersection(p: V, q: V, dp: f64, dq: f64) V {
    // Evaluate shared edge intersections in canonical endpoint order.
    for (0..3) |i| {
        if (p[i] < q[i]) break;
        if (p[i] > q[i]) return add(q, scale(sub(p, q), dq / (dq - dp)));
    }
    return add(p, scale(sub(q, p), dp / (dp - dq)));
}

noinline fn partition(b: *Builder, list: *std.ArrayList(Fragment), plane_p: V, n: V, region: Box) E!void {
    @branchHint(.cold);
    const count = list.items.len;
    for (0..count) |ix| {
        const frag = list.items[ix];
        const pts = frag.pts;
        try b.budget.charge(pts.len);
        if (!region.overlaps(Box.of(pts), b.eps)) continue;
        var sides: u2 = 0;
        for (pts) |p| {
            const d = distanceToPlane(p, plane_p, n);
            if (d > b.eps) sides |= 1;
            if (d < -b.eps) sides |= 2;
        }
        if (sides != 3) continue;
        if (b.budget.polygons < 2) {
            return error.BooleanOperationFailed;
        }
        b.budget.polygons -= 2;
        const mem = try @call(.never_inline, A.alloc, .{ b.a, V, 2 * (pts.len + 2) });
        var front = std.ArrayList(V).initBuffer(mem[0 .. pts.len + 2]);
        var back = std.ArrayList(V).initBuffer(mem[pts.len + 2 ..]);
        var prev = pts[pts.len - 1];
        var d0 = distanceToPlane(prev, plane_p, n);
        for (pts) |p| {
            const d = distanceToPlane(p, plane_p, n);
            if ((d > b.eps and d0 < -b.eps) or (d < -b.eps and d0 > b.eps)) {
                const cut = intersection(prev, p, d0, d);
                front.appendBounded(cut) catch return error.BooleanOperationFailed;
                back.appendBounded(cut) catch return error.BooleanOperationFailed;
            }
            if (d >= -b.eps) front.appendBounded(p) catch return error.BooleanOperationFailed;
            if (d <= b.eps) back.appendBounded(p) catch return error.BooleanOperationFailed;
            prev = p;
            d0 = d;
        }
        list.items[ix] = .{ .pts = front.items };
        try list.append(b.a, .{ .pts = back.items });
    }
}

// Winding number classifies fragments in arbitrary oriented closed solids.
// Also distinguish coplanar contact from interior for the regularized truth table.
const Location = enum { outside, inside, same, opposite };
noinline fn locate(b: *Builder, p: V, normal: V, other: []const Face, bounds: Box) E!Location {
    @branchHint(.cold);
    try b.budget.charge(other.len);
    // A closed solid has winding number zero everywhere outside its bounds, so
    // only contact needs testing there. The eps margin keeps p clear of every
    // vertex, where the angle below skips faces.
    const enclosed = bounds.overlaps(.{ .lo = p, .hi = p }, b.eps);
    var angle: f64 = 0;
    for (other) |*f| {
        const a = sub(f.pts[0], p);
        const c = sub(f.pts[2], p);
        const q = sub(f.pts[1], p);
        const d = dot(a, f.normal);
        const cos_n = dot(normal, f.normal);
        if (@abs(d) <= b.eps and @abs(cos_n) > 1 - 1e-6) {
            for (f.pts, 0..) |x, i| {
                const e = sub(f.pts[(i + 1) % 3], x);
                if (dot(f.normal, cross(e, sub(p, x))) < -b.eps * length(e)) break;
            } else return if (cos_n > 0) .same else .opposite;
        }
        if (!enclosed) continue;
        // Signed solid angle avoids double counting a ray on a shared diagonal.
        const al = length(a);
        const bl = length(q);
        const cl = length(c);
        const abc = al * bl * cl;
        if (al <= b.eps or bl <= b.eps or cl <= b.eps) continue;
        const num = dot(a, cross(q, c));
        const divisor = abc + dot(a, q) * cl + dot(q, c) * al + dot(c, a) * bl;
        if (@abs(num) <= 1e-15 * abc and divisor <= 0) continue;
        angle += std.math.atan2(num, divisor);
    }
    return if (angle > std.math.pi) .inside else .outside;
}

noinline fn select(b: *Builder, source: []const Face, other: []const Face, op: Op, second: bool) E!void {
    @branchHint(.cold);
    var list: std.ArrayList(Fragment) = .empty;
    var partition_center: V = .{ 0, 0, 0 };
    for (other) |*g| partition_center = add(partition_center, g.pts[0]);
    partition_center = scale(partition_center, 1 / @as(f64, @floatFromInt(other.len)));
    var bounds = other[0].box;
    for (other[1..]) |*g| for (0..3) |i| {
        bounds.lo[i] = @min(bounds.lo[i], g.box.lo[i]);
        bounds.hi[i] = @max(bounds.hi[i], g.box.hi[i]);
    };
    for (source) |*f| {
        list.clearRetainingCapacity();
        try list.append(b.a, .{ .pts = &f.pts });
        if (other.len > 64) {
            // Split across the center of a finely tessellated operand before
            // tracing its perimeter on a coarse face (e.g. a sphere on a box).
            for (0..3) |i| {
                var axis: V = .{ 0, 0, 0 };
                axis[i] = 1;
                try partition(b, &list, partition_center, axis, f.box);
            }
        }
        try b.budget.charge(other.len);
        for (other) |*g| {
            if (!f.box.overlaps(g.box, b.eps)) continue;
            var lo = std.math.inf(f64);
            var hi = -lo;
            for (g.pts) |p| {
                const d = distanceToPlane(p, f.pts[0], f.normal);
                lo = @min(lo, d);
                hi = @max(hi, d);
            }
            if (lo > b.eps or hi < -b.eps) continue;
            if (lo >= -b.eps and hi <= b.eps) {
                for (g.pts, 0..) |p, i| {
                    const q = g.pts[(i + 1) % 3];
                    const edge = cross(sub(q, p), f.normal);
                    const edge_length = length(edge);
                    if (edge_length > 0) try partition(b, &list, p, scale(edge, 1 / edge_length), Box.of(&.{ p, q }));
                }
            } else try partition(b, &list, g.pts[0], g.normal, g.box);
        }
        for (list.items) |frag| {
            var center: V = .{ 0, 0, 0 };
            for (frag.pts) |p| center = add(center, p);
            center = scale(center, 1 / @as(f64, @floatFromInt(frag.pts.len)));
            const loc = try locate(b, center, f.normal, other, bounds);
            const keep = switch (loc) {
                .outside => op == .join or (op == .subtract and !second),
                .inside => op == .intersect or (op == .subtract and second),
                .same => !second and op != .subtract,
                .opposite => !second and op == .subtract,
            };
            if (!keep) continue;
            const root = try b.point(frag.pts[0]);
            var prev = try b.point(frag.pts[1]);
            for (frag.pts[2..]) |p| {
                const next = try b.point(p);
                const normal = normalAt(b.verts.items[root], b.verts.items[prev], b.verts.items[next]);
                if (length(normal) > b.eps * b.eps) try b.triangle(if (op == .subtract and second) .{ root, next, prev } else .{ root, prev, next });
                prev = next;
            }
        }
    }
}

noinline fn stitch(b: *Builder) E!void {
    @branchHint(.cold);
    const edges = try Edges.init(b.a, b.budget, b.solid());
    // Only unmatched edges can have a T-junction. Split them at existing seam
    // vertices, retaining orientation, then independently certify all links.
    var i: usize = 0;
    while (i < b.tris.items.len) {
        const t = b.tris.items[i];
        for (0..3) |j| {
            const first = t[j];
            const last = t[(j + 1) % 3];
            if (try edges.find(last, first) != null) continue;
            const p = b.verts.items[first];
            const e = sub(b.verts.items[last], p);
            const len = length(e);
            const unit = scale(e, 1 / len);
            try b.budget.charge(b.verts.items.len);
            var split: ?u32 = null;
            var closest = len - b.eps;
            for (b.verts.items, 0..) |q, k| {
                if (k == t[0] or k == t[1] or k == t[2]) continue;
                const delta = sub(q, p);
                const along = dot(delta, unit);
                if (along > b.eps and along < closest and length(cross(delta, unit)) <= b.eps) {
                    closest = along;
                    split = @intCast(k);
                }
            }
            if (split) |k| {
                const apex = t[(j + 2) % 3];
                b.tris.items[i] = .{ first, k, apex };
                try b.triangle(.{ k, last, apex });
                break;
            }
        } else {
            i += 1;
        }
    }
}

/// Nonempty operands must be closed solids that passed `admit` or `validate`, or
/// earlier `combine` results. `locate` relies on it: outside the bounds of a closed
/// solid the winding number is zero, but an open shell would be misclassified.
pub noinline fn combine(a: A, budget: *Budget, lhs: PolySolid, rhs: PolySolid, op: Op) E!PolySolid {
    @branchHint(.cold);
    if (lhs.tris.len > max_faces or rhs.tris.len > max_faces or lhs.tris.len + rhs.tris.len > 6144) return error.UnsupportedBooleanOperand;
    if (lhs.tris.len == 0 or rhs.tris.len == 0) return switch (op) {
        .join => if (lhs.tris.len > 0) lhs else rhs,
        .subtract => lhs,
        .intersect => empty,
    };
    const l = Box.of(lhs.verts);
    const r = Box.of(rhs.verts);
    if (op == .subtract and !l.overlapsVolume(r)) return lhs;
    var org: V = undefined;
    var span: V = undefined;
    for (0..3) |i| {
        org[i] = (l.lo[i] + l.hi[i] + r.lo[i] + r.hi[i]) * 0.25;
        span[i] = @max(l.hi[i], r.hi[i]) - @min(l.lo[i], r.lo[i]);
    }
    const eps = std.math.clamp(length(span) * 1e-7, 1e-9, 1e-5);
    var b: Builder = .{ .a = a, .budget = budget, .eps = eps };
    if (!l.overlaps(r, 2 * eps)) {
        if (op != .join) return if (op == .subtract) lhs else empty;
        const pts = try @call(.never_inline, A.alloc, .{ a, V, lhs.verts.len + rhs.verts.len });
        const faces = try @call(.never_inline, A.alloc, .{ a, Tri, lhs.tris.len + rhs.tris.len });
        @memcpy(pts[0..lhs.verts.len], lhs.verts);
        @memcpy(pts[lhs.verts.len..], rhs.verts);
        @memcpy(faces[0..lhs.tris.len], lhs.tris);
        const offset: u32 = @intCast(lhs.verts.len);
        for (rhs.tris, faces[lhs.tris.len..]) |t, *dst| {
            dst.* = .{ t[0] + offset, t[1] + offset, t[2] + offset };
        }
        return .{ .verts = pts, .tris = faces, .verts_are_welded = true };
    }
    const left = try Face.faces(a, lhs, org);
    const right = try Face.faces(a, rhs, org);
    try select(&b, left, right, op, false);
    try select(&b, right, left, op, true);
    if (b.tris.items.len == 0) return empty;
    try stitch(&b);
    // Compact unreferenced vertices from skipped degenerate slivers.
    const remap = try @call(.never_inline, A.alloc, .{ a, u32, b.verts.items.len });
    const compact = try @call(.never_inline, A.alloc, .{ a, V, b.verts.items.len });
    const unused = std.math.maxInt(u32);
    @memset(remap, unused);
    var used_verts: u32 = 0;
    for (b.tris.items) |*t| for (t) |*id| {
        if (remap[id.*] == unused) {
            remap[id.*] = used_verts;
            compact[used_verts] = b.verts.items[id.*];
            used_verts += 1;
        }
        id.* = remap[id.*];
    };
    const solid: PolySolid = .{ .verts = compact[0..used_verts], .tris = b.tris.items, .verts_are_welded = true };
    try validate(a, budget, solid);
    for (compact[0..used_verts]) |*p| p.* = add(p.*, org);
    return solid;
}

const mapping = geom.mapping;
const File = geom.file.IfcFile;
const Entity = geom.entity.EntityInstance;

/// Caps share the same triangulation; the corresponding vertices may have
/// different heights when the half-space plane is oblique to the footprint.
noinline fn loft(a: A, base: []const V, top: []const V) !PolySolid {
    @branchHint(.cold);
    if (base.len < 3 or base.len > max_faces / 4) return error.UnsupportedBooleanOperand;
    const n: u32 = @intCast(base.len);
    const normal = v.newellUnitNormal(base) orelse return error.UnsupportedBooleanOperand;
    const cap = try geom.mesh_ops.triangulateLoop(a, base, normal);
    const verts = try @call(.never_inline, A.alloc, .{ a, V, 2 * n });
    @memcpy(verts[0..n], base);
    @memcpy(verts[n..], top);
    const tris = try @call(.never_inline, A.alloc, .{ a, Tri, 2 * (cap.len + n) });
    var list = std.ArrayList(Tri).initBuffer(tris);
    for (cap) |t| {
        list.appendAssumeCapacity(.{ t[2], t[1], t[0] });
        list.appendAssumeCapacity(.{ t[0] + n, t[1] + n, t[2] + n });
    }
    for (0..n) |i| {
        const j: u32 = @intCast((i + 1) % n);
        const k: u32 = @intCast(i);
        list.appendAssumeCapacity(.{ k, j, j + n });
        list.appendAssumeCapacity(.{ k, j + n, k + n });
    }
    if (dot(normal, sub(top[0], base[0])) < 0)
        for (tris) |*t| std.mem.swap(u32, &t[0], &t[1]);
    return .{ .verts = verts, .tris = tris };
}

pub noinline fn extrude(a: A, base: []const V, dir: V, depth: f64) !PolySolid {
    @branchHint(.cold);
    if (!(depth > 0) or base.len > max_faces / 4) return error.UnsupportedBooleanOperand;
    const sweep = scale(v.normalize(dir) orelse return error.UnsupportedBooleanOperand, depth);
    const top = try @call(.never_inline, A.alloc, .{ a, V, base.len });
    for (base, top) |p, *q| q.* = add(p, sweep);
    return loft(a, base, top);
}

noinline fn refAt(file: *File, item: Entity, index: usize) !Entity {
    return @call(.never_inline, File.refAt, .{ file, item, index }) orelse error.InvalidBoolean;
}

noinline fn enumAt(item: Entity, index: usize) ![]const u8 {
    return item.enumAt(index) orelse error.InvalidBoolean;
}

noinline fn axisOrigin(frame: *const mapping.Mat4) V {
    return .{ frame.m[3], frame.m[7], frame.m[11] };
}

noinline fn axisZ(frame: *const mapping.Mat4) V {
    return .{ frame.m[2], frame.m[6], frame.m[10] };
}

fn placement3(file: *File, owner: Entity, index: usize) !mapping.Mat4 {
    const pos = try refAt(file, owner, index);
    if (!mapping.sameType(pos.type_name, "IFCAXIS2PLACEMENT3D")) return error.InvalidBoolean;
    return @call(.never_inline, mapping.strictAxisPlacementTransform, .{ file, pos.id }) orelse error.InvalidBoolean;
}

fn appendPolyline(file: *File, line: Entity, reverse: bool, outline: *std.ArrayList([2]f64), a: A) !void {
    if (!mapping.sameType(line.type_name, "IFCPOLYLINE")) return error.UnsupportedBooleanOperand;
    const points = line.listAt(0) orelse return error.InvalidBoolean;
    if (points.len < 2 or points.len > max_faces / 4 + 1) return error.UnsupportedBooleanOperand;
    for (0..points.len) |i| {
        const j = if (reverse) points.len - i - 1 else i;
        const id = points[j].value.asRef() orelse return error.InvalidBoolean;
        const point = @call(.never_inline, File.cartesianPointAt, .{ file, id }) orelse return error.InvalidBoolean;
        if (point.n != 2) return error.InvalidBoolean;
        const xy = point.c[0..2].*;
        if (i == 0 and outline.items.len != 0) {
            if (!std.meta.eql(outline.items[outline.items.len - 1], xy)) return error.InvalidBoolean;
            continue;
        }
        if (outline.items.len >= max_faces / 4 + 1) return error.UnsupportedBooleanOperand;
        try outline.append(a, xy);
    }
}

noinline fn straightBoundary(a: A, file: *File, curve: Entity) ![]V {
    var outline: std.ArrayList([2]f64) = .empty;
    if (mapping.sameType(curve.type_name, "IFCCOMPOSITECURVE")) {
        const segments = curve.listAt(0) orelse return error.InvalidBoolean;
        if (segments.len > max_faces / 4) return error.UnsupportedBooleanOperand;
        for (segments) |arg| {
            const segment = @call(.never_inline, File.byId, .{ file, arg.value.asRef() orelse return error.InvalidBoolean }) orelse return error.InvalidBoolean;
            if (!mapping.sameType(segment.type_name, "IFCCOMPOSITECURVESEGMENT")) return error.InvalidBoolean;
            const sense = try enumAt(segment, 1);
            const reverse = mapping.sameType(sense, ".F.");
            if (!reverse and !mapping.sameType(sense, ".T.")) return error.InvalidBoolean;
            const line = try refAt(file, segment, 2);
            try appendPolyline(file, line, reverse, &outline, a);
        }
    } else try appendPolyline(file, curve, false, &outline, a);
    const ring = outline.items;
    if (ring.len < 4 or !std.meta.eql(ring[0], ring[ring.len - 1])) return error.InvalidBoolean;
    const unique = ring[0 .. ring.len - 1];
    var work: usize = geom.bridge_holes.max_work;
    try geom.bridge_holes.validateSimple(1e-12, unique, false, &work);
    const pts = try @call(.never_inline, A.alloc, .{ a, V, unique.len });
    for (unique, pts) |xy, *pt| pt.* = .{ xy[0], xy[1], 0 };
    return pts;
}

pub const EndPlane = struct { origin: V, inward: V };

// When bounded top cuts tile a rectangular wall, build the roof directly.
// Omit interior sides and require every seam to close in the welded solid.
noinline fn tiledRoof(allocator: A, scratch: A, file: *File, base: Entity, cuts: []const Entity, lower: ?EndPlane) !?geom.MeshType {
    if (cuts.len < 2 or !(try refAt(file, base, 0)).isType("IFCRECTANGLEPROFILEDEF")) return null;
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const a = arena.allocator();
    var issues: geom.diagnostic.Issues = .{};
    const node = (try mapping.mapExtrudedAreaSolidWithQuality(file, a, base, &issues, null)) orelse return null;
    if (node != .extrude or issues.incomplete()) return null;
    const ex = node.extrude;
    if (ex.base_loop.len != 4) return null;
    // The tiled end can face along the length of a beam. Compare footprints
    // and plane heights in the extrusion frame, then restore item coordinates.
    const placement = if (ex.dir[0] != 0 or ex.dir[1] != 0 or ex.dir[2] < 0)
        try placement3(file, base, 1)
    else
        mapping.Mat4.identity();
    const inverse = placement.invertOrthonormal();
    const dir = inverse.transformVec(ex.dir);
    if (dir[0] != 0 or dir[1] != 0 or dir[2] <= 0) return null;
    var corners: [4]V = undefined;
    for (ex.base_loop, &corners) |pt, *q| q.* = inverse.transformPoint(pt);
    const box = Box.of(&corners);
    if (box.lo[2] != box.hi[2]) return null;
    for (corners) |pt| for (0..2) |k| {
        if (pt[k] != box.lo[k] and pt[k] != box.hi[k]) return null;
    };
    var budget = Budget{};
    const eps = 1e-9;
    var b = Builder{ .a = a, .budget = &budget, .eps = eps };
    var area: f64 = 0;
    for (cuts) |cut| {
        const surface = try refAt(file, cut, 0);
        if (!surface.isType("IFCPLANE")) return null;
        const plane = mapping.Mat4.mul(inverse, try placement3(file, surface, 0));
        const frame = mapping.Mat4.mul(inverse, try placement3(file, cut, 2));
        const sense = try enumAt(cut, 1);
        if (!mapping.sameType(sense, ".T.") and !mapping.sameType(sense, ".F.")) return null;
        const normal = scale(axisZ(&plane), if (mapping.sameType(sense, ".T.")) 1 else -1);
        if (normal[2] >= -1e-9 or @abs(axisZ(&frame)[2]) != 1) return null;
        const bottom = try straightBoundary(a, file, try refAt(file, cut, 3));
        const top = try a.alloc(V, bottom.len);
        for (bottom, top) |*pt, *q| {
            pt.* = frame.transformPoint(pt.*);
            pt[2] = box.lo[2];
            for (0..2) |k| {
                if (@abs(pt[k] - box.lo[k]) <= eps) pt[k] = box.lo[k];
                if (@abs(pt[k] - box.hi[k]) <= eps) pt[k] = box.hi[k];
                if (pt[k] < box.lo[k] or pt[k] > box.hi[k]) return null;
            }
            q.* = pt.*;
            q[2] += dot(normal, sub(axisOrigin(&plane), pt.*)) / normal[2];
            if (q[2] <= pt[2] or q[2] > pt[2] + ex.depth + eps) return null;
        }
        const cell = try loft(a, bottom, top);
        for (cell.tris) |tri| {
            const x = cell.verts[tri[0]];
            const y = cell.verts[tri[1]];
            const z = cell.verts[tri[2]];
            const nz = cross(sub(y, x), sub(z, x))[2];
            if (nz == 0) {
                for (0..2) |k| {
                    if (x[k] == y[k] and y[k] == z[k] and (x[k] == box.lo[k] or x[k] == box.hi[k])) break;
                } else continue;
            } else if (nz > 0) area += nz / 2;
            try b.triangle(.{ try b.point(x), try b.point(y), try b.point(z) });
        }
    }
    const expected = (box.hi[0] - box.lo[0]) * (box.hi[1] - box.lo[1]);
    if (@abs(area - expected) > eps * expected) return null;
    // A nearly flush cut of the opposite end can collapse the thin triangles
    // produced by clipping the f32 mesh. Move that cap in f64 only if the
    // plane spans the entire footprint and stays strictly below the roof.
    if (lower) |end| {
        const normal = inverse.transformVec(end.inward);
        if (normal[2] <= 1e-9) return null;
        const origin = inverse.transformPoint(end.origin);
        for (b.verts.items) |*p| {
            const dz = dot(normal, sub(origin, p.*)) / normal[2];
            if (p[2] == box.lo[2]) {
                if (dz < -eps) return null;
                p[2] += @max(0, dz);
            } else if (dz >= -eps) return null;
        }
    }
    try validate(a, &budget, b.solid());
    for (b.verts.items) |*pt| pt.* = placement.transformPoint(pt.*);
    var mesh = (try geom.build_mesh(allocator, b.solid(), null)) orelse return null;
    errdefer mesh.deinit();
    if (!try castPreservesBoundary(a, b.solid(), mesh) or !(geom.volume6(mesh) > 0)) {
        mesh.deinit();
        return null;
    }
    return mesh;
}

pub noinline fn clipTiledEnd(allocator: A, scratch: A, file: *File, item: Entity, lower: ?EndPlane) !?geom.MeshType {
    var cuts: [max_depth]Entity = undefined;
    var n: usize = 0;
    var base = item;
    while (base.isType("IFCBOOLEANCLIPPINGRESULT") and n < cuts.len) {
        if (!mapping.sameType(try enumAt(base, 0), ".DIFFERENCE.")) return null;
        const cut = try refAt(file, base, 2);
        if (!cut.isType("IFCPOLYGONALBOUNDEDHALFSPACE")) return null;
        cuts[n] = cut;
        n += 1;
        base = try refAt(file, base, 1);
    }
    if (!base.isType("IFCEXTRUDEDAREASOLID")) return null;
    return tiledRoof(allocator, scratch, file, base, cuts[0..n], lower);
}

pub const Pocket = struct { ring: []V, direction: f64 };

pub fn horizontalPocket(a: A, file: *File, item: Entity) !Pocket {
    const surface = try refAt(file, item, 0);
    if (!surface.isType("IFCPLANE") or !mapping.sameType(try enumAt(item, 1), ".F.")) return error.InvalidBoolean;
    const plane = try placement3(file, surface, 0);
    const frame = try placement3(file, item, 2);
    if (@abs(axisZ(&plane)[2]) != 1 or @abs(axisZ(&frame)[2]) != 1) return error.InvalidBoolean;
    const base = try straightBoundary(a, file, try refAt(file, item, 3));
    for (base) |*pt| {
        pt.* = frame.transformPoint(pt.*);
        pt[2] = axisOrigin(&plane)[2];
    }
    return .{ .ring = base, .direction = axisZ(&plane)[2] };
}

// For an already tessellated host, sweep the bounded base plane far
// enough along the footprint axis to cover every vertex of the host.
pub noinline fn subtractBounded(allocator: A, scratch: A, file: *File, item: Entity, mesh: geom.mesh.Mesh) !geom.mesh.Mesh {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const a = arena.allocator();
    const surface = try refAt(file, item, 0);
    if (!surface.isType("IFCPLANE")) return error.UnsupportedBooleanOperand;
    const plane = try placement3(file, surface, 0);
    const frame = try placement3(file, item, 2);
    const flag = try enumAt(item, 1);
    if (!mapping.sameType(flag, ".T.") and !mapping.sameType(flag, ".F.")) return error.InvalidBoolean;
    const normal = scale(axisZ(&plane), if (mapping.sameType(flag, ".T.")) 1 else -1);
    const origin = axisOrigin(&plane);
    const axis = axisZ(&frame);
    const nz = dot(normal, axis);
    if (@abs(nz) < 1e-10) return error.UnsupportedBooleanOperand;
    const base = try straightBoundary(a, file, try refAt(file, item, 3));
    for (base) |*pt| {
        pt[2] = dot(normal, sub(origin, frame.transformPoint(pt.*))) / nz;
        pt.* = frame.transformPoint(pt.*);
    }
    var deepest: f64 = 0;
    for (0..mesh.nv) |i| {
        const p = mesh.verts[3 * i ..][0..3];
        deepest = @max(deepest, dot(normal, sub(origin, .{ p[0], p[1], p[2] })));
    }
    if (deepest == 0) return mesh.clone(allocator);
    const direction = scale(axis, if (nz > 0) -1 else 1);
    const depth = deepest / @abs(nz) + 1;
    // Starting at a different side avoids fragile intermediate slivers.
    for (0..@min(base.len, 4)) |_| {
        if (geom.mesh_ops.subtractPrism(allocator, a, mesh, base, direction, depth)) |result| return result else |err| {
            try geom.errors_mod.propagateResource(err);
            if (err == error.EmptyMesh) return err;
        }
        std.mem.rotate(V, base, 1);
    }
    return error.BooleanOperationFailed;
}

pub noinline fn halfSpace(a: A, file: *File, item: Entity, left: PolySolid, issues: ?*geom.diagnostic.Issues, quality: ?geom.quality_options.Resolved) !PolySolid {
    @branchHint(.cold);
    const surface = try refAt(file, item, 0);
    if (!mapping.sameType(surface.type_name, "IFCPLANE")) return error.UnsupportedBooleanOperand;
    const surface_frame = try placement3(file, surface, 0);
    const flag = try enumAt(item, 1);
    const agreement = mapping.sameType(flag, ".T.");
    if (!agreement and !mapping.sameType(flag, ".F.")) return error.InvalidBoolean;
    const plane_origin = axisOrigin(&surface_frame);
    const plane_normal = scale(axisZ(&surface_frame), if (agreement) 1 else -1);
    const boundary = if (mapping.sameType(item.type_name, "IFCPOLYGONALBOUNDEDHALFSPACE"))
        mapping.mapHalfSpaceBoundary(file, a, item, issues, quality) catch |err| return if (err == error.MalformedGeometry) error.InvalidBoolean else err
    else
        null;
    const frame = if (boundary) |b| b.frame else surface_frame;
    const center = axisOrigin(&frame);
    const axis = axisZ(&frame);
    const nz = dot(plane_normal, axis);
    if (@abs(nz) < 1e-10) return error.UnsupportedBooleanOperand;
    // Every vertex and every point of the first solid projects inside
    // [-extent,extent] along each orthonormal footprint axis.
    var extent: f64 = 0;
    for (left.verts) |p| extent = @max(extent, length(sub(p, center)));
    extent += @max(1.0, extent * 1e-6);
    const base = if (boundary) |b| pts: {
        _ = geom.mesh_ops.requireSimpleLoop(b.points) catch |err| return if (err == error.MeshTooLarge) error.UnsupportedBooleanOperand else err;
        const pts = try @call(.never_inline, A.alloc, .{ a, V, b.points.len });
        for (b.points, pts) |xy, *p| p.* = .{ xy[0], xy[1], 0 };
        break :pts pts;
    } else try a.dupe(V, &.{ .{ -extent, -extent, 0 }, .{ extent, -extent, 0 }, .{ extent, extent, 0 }, .{ -extent, extent, 0 } });

    if (left.tris.len == 0) return empty;
    const top = try @call(.never_inline, A.alloc, .{ a, V, base.len });
    var far = if (nz > 0) -extent else extent;
    for (base) |*p| {
        const d = dot(plane_normal, sub(plane_origin, @call(.never_inline, mapping.Mat4.transformPoint, .{ frame, p.* }))) / nz;
        p[2] = d;
        far = if (nz > 0) @min(far, d) else @max(far, d);
    }
    far += if (nz > 0) -1.0 else @as(f64, 1.0);
    for (base, top) |*p, *q| {
        q.* = @call(.never_inline, mapping.Mat4.transformPoint, .{ frame, .{ p[0], p[1], far } });
        p.* = @call(.never_inline, mapping.Mat4.transformPoint, .{ frame, p.* });
    }
    return loft(a, base, top);
}

/// Certify that rounding preserves distinct positions and the orientation of
/// every triangle. The f64 half-edge certificate then also holds for the mesh.
pub noinline fn castPreservesBoundary(a: A, original: PolySolid, mesh: geom.mesh.Mesh) !bool {
    @branchHint(.cold);
    const Table = geom.vertex_maps.PositionTable;
    var positions = Table{};
    for (0..mesh.nv) |i| {
        var key: [3]u32 = undefined;
        for (mesh.verts[3 * i ..][0..3], 0..) |x, j| {
            if (!std.math.isFinite(x)) return false;
            key[j] = if (x == 0) 0 else @bitCast(x);
        }
        const entry = try @call(.never_inline, Table.getOrPut, .{ &positions, a, key });
        if (entry.found_existing) return false;
        entry.value_ptr.* = @intCast(i);
    }
    for (original.tris) |t| {
        var rounded: [3]V = undefined;
        for (t, 0..) |id, j| {
            const p = mesh.verts[3 * @as(usize, id) ..][0..3];
            rounded[j] = .{ p[0], p[1], p[2] };
        }
        if (!(dot(normalAt(original.verts[t[0]], original.verts[t[1]], original.verts[t[2]]), normalAt(rounded[0], rounded[1], rounded[2])) > 0)) return false;
    }
    return true;
}

noinline fn isRigidOrthonormal(m: geom.mapping.Mat4) bool {
    @branchHint(.cold);
    const aff = @call(.never_inline, geom.affine, .{m}) orelse return false;
    if (aff.reflected) return false;
    var c: [3]V = undefined;
    for (0..3) |j| c[j] = .{ m.m[j], m.m[4 + j], m.m[8 + j] };
    for (0..3) |j| {
        if (@abs(dot(c[j], c[j]) - 1) > 1e-6 or @abs(dot(c[j], c[(j + 1) % 3])) > 1e-6) return false;
    }
    return true;
}

// A mitre cutter may be the entire end of the sweep, already bounded by
// the same side faces. Recognize a pair of caps joined only by the sides
// of the profile. The cutter's triangulation and vertex order can differ.
fn hasSweepSides(s: PolySolid, order: ?[]const usize, axis: V) bool {
    const n = s.verts.len / 2;
    var caps = [_]usize{ 0, 0 };
    for (s.tris) |t| {
        var ids: [3]usize = undefined;
        for (t, &ids) |i, *j| j.* = if (order) |map| map[i] else i;
        const end = ids[0] / n;
        if (ids[1] / n == end and ids[2] / n == end) {
            const normal = normalAt(s.verts[t[0]], s.verts[t[1]], s.verts[t[2]]);
            if (if (end == 0) dot(normal, axis) >= 0 else dot(normal, axis) <= 0) return false;
            caps[end] += 1;
        } else {
            const i = ids[0] % n;
            const j = if (ids[1] % n != i) ids[1] % n else ids[2] % n;
            if ((i + 1) % n != j and (j + 1) % n != i) return false;
            for (ids) |k| if (k % n != i and k % n != j) return false;
        }
    }
    return caps[0] == n - 2 and caps[1] == n - 2;
}

noinline fn matchedEnd(a: A, budget: *Budget, lhs: PolySolid, rhs: PolySolid, tolerance: f64) E!?PolySolid {
    const n = lhs.verts.len / 2;
    if (n < 3 or n > 128 or lhs.verts.len != 2 * n or rhs.verts.len != 2 * n or
        lhs.tris.len != 4 * n - 4 or rhs.tris.len != 4 * n - 4) return null;
    const axis = v.normalize(sub(lhs.verts[n], lhs.verts[0])) orelse return null;
    if (!hasSweepSides(lhs, null, axis)) return null;
    try budget.charge(n * rhs.verts.len);
    const order = try a.alloc(usize, 2 * n);
    @memset(order, 2 * n);
    const points = try a.dupe(V, lhs.verts);
    var cut_base: ?bool = null;
    for (lhs.verts[0..n], lhs.verts[n..], 0..) |p, q, i| {
        const h = dot(sub(q, p), axis);
        if (h <= 2 * tolerance or length(cross(sub(q, p), axis)) > tolerance * 1e-3) return null;
        var end: ?usize = null;
        var cut: ?usize = null;
        for (rhs.verts, 0..) |r, j| {
            const d = sub(r, p);
            if (length(cross(d, axis)) > tolerance) continue;
            if (order[j] != 2 * n) return null;
            const base = length(d) <= tolerance;
            if (base or length(sub(r, q)) <= tolerance) {
                if (end != null or (cut_base != null and cut_base.? != base)) return null;
                cut_base = base;
                end = j;
            } else {
                const z = dot(d, axis);
                if (cut != null or z <= tolerance or z >= h - tolerance or length(cross(d, axis)) > 0.5 * tolerance) return null;
                cut = j;
            }
        }
        const endpoint = end orelse return null;
        const crossing = cut orelse return null;
        const index = if (cut_base.?) i else n + i;
        order[endpoint] = index;
        order[crossing] = if (cut_base.?) n + i else i;
        points[index] = add(p, scale(axis, dot(sub(rhs.verts[crossing], p), axis)));
    }
    if (!hasSweepSides(rhs, order, axis)) return null;
    const face = if (cut_base.?) points[0..n] else points[n..];
    const normal = v.newellUnitNormal(face) orelse return null;
    // Keep the cut planar even when the section dimensions on the two
    // operands differ slightly. Reserve half the allowance for this step.
    const origin = face[0];
    const alignment = dot(axis, normal);
    if (@abs(alignment) < 1e-6) return null;
    for (face) |*p| {
        const delta = distanceToPlane(p.*, origin, normal) / alignment;
        if (@abs(delta) > 0.5 * tolerance) return null;
        p.* = sub(p.*, scale(axis, delta));
    }
    const trimmed: PolySolid = .{ .verts = points, .tris = lhs.tris, .verts_are_welded = true };
    try validate(a, budget, trimmed);
    return trimmed;
}

// Some faceted cutters trace the ends of an extruded layer with sub-micron
// discrepancies. Only retry a failed difference, using the selected body's
// precision. Keep the host fixed, and reject a collapsed or turned cutter.
noinline fn alignedDifference(a: A, budget: *Budget, lhs: PolySolid, rhs: PolySolid, tolerance: f64) E!PolySolid {
    return combine(a, budget, lhs, try alignedCutter(a, budget, lhs, rhs, tolerance), .subtract);
}

noinline fn alignedCutter(a: A, budget: *Budget, lhs: PolySolid, rhs: PolySolid, tolerance: f64) E!PolySolid {
    const box = Box.of(lhs.verts);
    const points = try a.dupe(V, rhs.verts);
    var changed = false;
    for (points) |*p| {
        const before = p.*;
        for (0..3) |j| {
            if (box.hi[j] - box.lo[j] <= 2 * tolerance) continue;
            if (@abs(p[j] - box.lo[j]) <= tolerance) p[j] = box.lo[j];
            if (@abs(p[j] - box.hi[j]) <= tolerance) p[j] = box.hi[j];
        }
        const displacement = length(sub(before, p.*));
        if (displacement > tolerance) return error.BooleanOperationFailed;
        changed = changed or displacement > 0;
    }
    if (!changed) return error.BooleanOperationFailed;
    for (rhs.tris) |t| {
        const old = normalAt(rhs.verts[t[0]], rhs.verts[t[1]], rhs.verts[t[2]]);
        const new = normalAt(points[t[0]], points[t[1]], points[t[2]]);
        if (length(sub(old, new)) > 0.01 * length(old)) return error.BooleanOperationFailed;
    }
    const cutter = admit(a, budget, .{ .verts = points, .tris = rhs.tris }) catch |err| return if (err == error.OutOfMemory) err else error.BooleanOperationFailed;
    if (cutter.verts.len != rhs.verts.len) return error.BooleanOperationFailed;
    return cutter;
}

const PolyTree = struct {
    a: std.mem.Allocator,
    file: *geom.SchemaFile,
    openings: *const geom.openings.OpeningsIndex,
    placement: geom.mapping.Mat4,
    accum: geom.mapping.Mat4,
    host: ?geom.Instance,
    subtract_voids: bool,
    issues: ?*geom.diagnostic.Issues,
    quality: ?geom.quality_options.Resolved,
    cancellation: ?*const std.atomic.Value(u32),
    budget: Budget = .{},
    culprit: u64 = 0,

    fn hasHostOpenings(tree: *const PolyTree, host_side: bool) bool {
        return host_side and tree.subtract_voids and if (tree.host) |h| tree.openings.contains(h.id) else false;
    }

    fn cutterTolerance(tree: *const PolyTree, frame: *const geom.frame) ?f64 {
        const product = tree.host orelse return null;
        var root = frame;
        while (root.parent) |p| root = p;
        const body = tree.file.byId(root.id) orelse return null;
        const precision = geom.product_precision(tree.file, product, body, false) orelse return null;
        const units = geom.length_scale(tree.file) orelse return null;
        return @min(precision, 1e-6 / units);
    }

    noinline fn operand(tree: *PolyTree, item: geom.Instance, parent: ?*const geom.frame, host_side: bool) geom.GeomError!PolySolid {
        @branchHint(.cold);
        tree.culprit = item.id;
        const wrapper = geom.mapping.sameType(item.type_name, "IFCCSGSOLID");
        if (wrapper or geom.mapping.sameType(item.type_name, "IFCBOOLEANRESULT") or geom.mapping.sameType(item.type_name, "IFCBOOLEANCLIPPINGRESULT")) {
            var ancestor = parent;
            while (ancestor) |p| : (ancestor = p.parent) if (p.id == item.id) return error.BooleanCycle;
            const frame = geom.frame{ .id = item.id, .parent = parent, .depth = if (parent) |p| p.depth + 1 else 1 };
            if (frame.depth > max_depth) return error.BooleanDepthExceeded;
            if (tree.budget.polygons == 0) return error.BooleanOperationFailed;
            tree.budget.polygons -= 1;
            if (wrapper) {
                const root = try @call(.never_inline, geom.reference, .{ tree.file, item, 0, tree.issues });
                if (!geom.mapping.sameType(root.type_name, "IFCBOOLEANRESULT") and !geom.mapping.sameType(root.type_name, "IFCBOOLEANCLIPPINGRESULT") and geom.primitive.kind(root) == null) return error.InvalidBoolean;
                return tree.operand(root, &frame, host_side);
            }
            const name = try enumAt(item, 0);
            const op: Op = if (geom.mapping.sameType(name, ".UNION.")) .join else if (geom.mapping.sameType(name, ".INTERSECTION.")) .intersect else if (geom.mapping.sameType(name, ".DIFFERENCE.")) .subtract else return error.InvalidBoolean;
            if (op != .subtract and geom.mapping.sameType(item.type_name, "IFCBOOLEANCLIPPINGRESULT")) return error.UnsupportedBooleanOperator;
            if (op == .join and tree.hasHostOpenings(host_side)) return error.UnsupportedBooleanOperand;
            const l = try @call(.never_inline, geom.reference, .{ tree.file, item, 1, tree.issues });
            const r = try @call(.never_inline, geom.reference, .{ tree.file, item, 2, tree.issues });
            for ([_]geom.Instance{ l, r }) |child| if (!@call(.never_inline, geom.legal_operand, .{ tree.file, child })) return @call(.never_inline, geom.issue, .{ tree.issues, error.InvalidBoolean, .unexpected_type, child.id });
            const lhs = try tree.operand(l, &frame, host_side);
            tree.culprit = r.id;
            const rhs = if (geom.mapping.sameType(r.type_name, "IFCPOLYGONALBOUNDEDHALFSPACE") or geom.mapping.sameType(r.type_name, "IFCHALFSPACESOLID")) hs: {
                if (op == .join) return error.UnsupportedBooleanOperand;
                const cutter = halfSpace(tree.a, tree.file, r, lhs, tree.issues, tree.quality) catch |err| {
                    try geom.errors_mod.propagateResource(err);
                    return if (err == error.InvalidBoolean) error.InvalidBoolean else error.UnsupportedBooleanOperand;
                };
                break :hs if (cutter.tris.len == 0) cutter else try admit(tree.a, &tree.budget, cutter);
            } else try tree.operand(r, &frame, false);
            tree.culprit = item.id;
            const faceted_cut = op == .subtract and host_side and r.isType("IFCFACETEDBREP") and
                tree.accum.isIdentity() and !tree.hasHostOpenings(true);
            // Preserve the sweep layout for a second mitre on the other end.
            // The general operation splits coincident faces into fragments.
            if (faceted_cut and lhs.verts.len == rhs.verts.len and lhs.verts.len <= 256) {
                if (tree.cutterTolerance(&frame)) |tolerance| {
                    if (try matchedEnd(tree.a, &tree.budget, lhs, rhs, tolerance)) |trimmed| return trimmed;
                }
            }
            const result = combine(tree.a, &tree.budget, lhs, rhs, op) catch |err| {
                if (err != error.BooleanOperationFailed or !faceted_cut) return err;
                return alignedDifference(tree.a, &tree.budget, lhs, rhs, tree.cutterTolerance(&frame) orelse return err);
            };
            // A valid f64 cut can still lose a seam on conversion to f32.
            // Retry only boxes with a through cutter on both wall planes.
            if (faceted_cut and lhs.verts.len == 8 and lhs.tris.len == 12 and rhs.verts.len <= 64 and
                result.tris.len != 0 and result.verts.ptr != lhs.verts.ptr)
            {
                const box = Box.of(lhs.verts);
                for (lhs.verts) |p| for (0..3) |j| {
                    if (p[j] != box.lo[j] and p[j] != box.hi[j]) return result;
                };
                const tolerance = tree.cutterTolerance(&frame) orelse return result;
                for (rhs.verts) |p| if (@min(@abs(p[1] - box.lo[1]), @abs(p[1] - box.hi[1])) > tolerance) return result;
                const mesh = (try geom.build_mesh(tree.a, result, null)) orelse return result;
                if (try castPreservesBoundary(tree.a, result, mesh)) return result;
                const cutter = alignedCutter(tree.a, &tree.budget, lhs, rhs, tolerance) catch |err| {
                    try geom.errors_mod.propagateResource(err);
                    return result;
                };
                const grid = try geom.orthogonal_openings.subtract(tree.a, lhs, &.{cutter}) orelse return result;
                if (grid.tris.len == 0) return result;
                try validate(tree.a, &tree.budget, grid);
                return grid;
            }
            return result;
        }
        const solid = tree.leaf(item, host_side) catch |err| {
            try geom.errors_mod.propagateResource(err);
            return error.UnsupportedBooleanOperand;
        };
        return admit(tree.a, &tree.budget, solid);
    }

    noinline fn leaf(tree: *PolyTree, item: geom.Instance, host_side: bool) !PolySolid {
        @branchHint(.cold);
        const a = tree.a;
        const cut_host = tree.hasHostOpenings(host_side);
        if (cut_host and !mapping.sameType(item.type_name, "IFCEXTRUDEDAREASOLID")) return error.UnsupportedBooleanOperand;
        const tapered = geom.mapping.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
        const kind = geom.primitive.kind(item);
        if (kind != null or tapered) {
            const pos = geom.solid_position(tree.file, item, tapered) orelse return error.InvalidBoolean;
            if (kind) |k| {
                const s = try geom.primitive.build(a, item, k, tree.quality);
                for (@constCast(s.verts)) |*p| p.* = @call(.never_inline, geom.mapping.Mat4.transformPoint, .{ pos, p.* });
                return s;
            }
            const schema = tree.file.header.schemaName() orelse "";
            if (geom.mapping.sameType(schema, "IFC2X3") or geom.mapping.sameType(schema, "IFC2X3TC1")) return error.UnsupportedBooleanOperand;
            var precision = false;
            return geom.tapered.build(tree.file, a, item, pos, false, tree.quality, null, &precision);
        }
        if (!@call(.never_inline, geom.is_closed, .{ tree.file, item }) or @call(.never_inline, geom.invalid_placement, .{ tree.file, item })) return error.UnsupportedBooleanOperand;
        if (geom.mapping.sameType(item.type_name, "IFCEXTRUDEDAREASOLID") and !cut_host) {
            if (!@call(.never_inline, geom.has_voids, .{ tree.file, item })) {
                const node = (try geom.mapping.mapExtrudedAreaSolidWithQuality(tree.file, a, item, tree.issues, tree.quality)) orelse return error.UnsupportedBooleanOperand;
                const e = node.extrude;
                return extrude(a, e.base_loop, e.dir, e.depth);
            }
        }
        if (@call(.never_inline, geom.closed_faceted, .{ tree.file, item })) return (try geom.mapping.collectFacetedReported(tree.file, a, item, geom.mapping.Mat4.identity(), tree.issues)) orelse error.UnsupportedBooleanOperand;
        var host_placement = tree.placement;
        if (cut_host) {
            if (!isRigidOrthonormal(tree.accum)) return error.UnsupportedBooleanOperand;
            host_placement = @call(.never_inline, geom.mat_mul, .{ tree.placement, tree.accum });
        }
        const mesh = (try geom.map_item(a, tree.openings, tree.file, a, item, geom.mapping.Mat4.identity(), tree.host, cut_host, host_placement, null, null, tree.issues, tree.quality, null, tree.cancellation)) orelse return error.UnsupportedBooleanOperand;
        if (mesh.nt > max_faces or mesh.nv > 3 * max_faces) return error.UnsupportedBooleanOperand;
        const verts = try @call(.never_inline, std.mem.Allocator.alloc, .{ a, geom.taxonomy.Point3, mesh.nv });
        for (verts, 0..) |*p, i| p.* = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
        return .{ .verts = verts, .tris = std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(mesh.tris)) };
    }
};

pub noinline fn evaluateBooleanTree(mesh_alloc: std.mem.Allocator, openings: *const geom.openings.OpeningsIndex, file: *geom.SchemaFile, alloc: std.mem.Allocator, item: geom.Instance, accum: geom.mapping.Mat4, host: ?geom.Instance, subtract_voids: bool, placement: geom.mapping.Mat4, parent: ?*const geom.frame, issues: ?*geom.diagnostic.Issues, quality: ?geom.quality_options.Resolved, cancellation: ?*const std.atomic.Value(u32)) geom.GeomError!?geom.MeshType {
    @branchHint(.cold);
    var limit = geom.limit.LimitedAllocator.init(alloc, 32 * 1024 * 1024);
    var arena = std.heap.ArenaAllocator.init(limit.allocator());
    defer arena.deinit();
    const local_quality = @call(.never_inline, geom.transform_quality, .{ quality, placement, accum, issues }) catch |err| {
        try geom.errors_mod.propagateResource(err);
        return error.IncompleteGeometry;
    };
    var local_issues: geom.diagnostic.Issues = .{};
    var tree = PolyTree{ .file = file, .a = arena.allocator(), .openings = openings, .placement = placement, .accum = accum, .issues = issues orelse &local_issues, .quality = local_quality, .host = host, .subtract_voids = subtract_voids, .cancellation = cancellation };
    const solid = tree.operand(item, parent, true) catch |err| {
        if (err == error.OutOfMemory and limit.last_failure_was_limit) return @call(.never_inline, geom.issue, .{ issues, error.BooleanOperationFailed, .boolean_operation_failed, tree.culprit });
        const detail: geom.diagnostic.Detail = switch (err) {
            error.UnsupportedBooleanOperand => .unsupported_operand,
            error.UnsupportedBooleanOperator => .unsupported_operator,
            error.BooleanDepthExceeded => .depth_limit,
            error.BooleanCycle => .cycle,
            error.BooleanOperationFailed => .boolean_operation_failed,
            error.InvalidBoolean => .invalid_attribute,
            else => return err,
        };
        return @call(.never_inline, geom.issue, .{ issues, err, detail, tree.culprit });
    };
    if (tree.issues.?.incomplete()) return error.IncompleteGeometry;
    if (solid.tris.len == 0) return @call(.never_inline, geom.issue, .{ issues, error.BooleanOperationFailed, .boolean_operation_failed, item.id });
    for (@constCast(solid.verts)) |*p| p.* = @call(.never_inline, geom.mapping.Mat4.transformPoint, .{ accum, p.* });
    if ((@call(.never_inline, geom.affine, .{accum}) orelse return error.IncompleteGeometry).reflected) for (@constCast(solid.tris)) |*t| std.mem.swap(u32, &t[0], &t[1]);
    var mesh = (try @call(.never_inline, geom.build_mesh, .{ mesh_alloc, solid, null })) orelse return error.BooleanOperationFailed;
    errdefer mesh.deinit();
    const preserved = castPreservesBoundary(arena.allocator(), solid, mesh) catch |err| {
        if (!limit.last_failure_was_limit) return err;
        return geom.issue(issues, error.BooleanOperationFailed, .boolean_operation_failed, item.id);
    };
    if (!preserved or !(@call(.never_inline, geom.volume6, .{mesh}) > 0)) return @call(.never_inline, geom.issue, .{ issues, error.BooleanOperationFailed, .boolean_operation_failed, item.id });
    return mesh;
}

fn unitBox(a: A, x: f64) !PolySolid {
    return extrude(a, &.{ .{ x, 0, 0 }, .{ x + 1, 0, 0 }, .{ x + 1, 1, 0 }, .{ x, 1, 0 } }, .{ 0, 0, 1 }, 1);
}

fn checkVolumes(backing: A) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try admit(a, &budget, try unitBox(a, 0));
    for ([_]f64{ 0, 0.5, 1, 2 }) |x| {
        const other = try admit(a, &budget, try unitBox(a, x));
        const overlap = @max(0, 1 - x);
        for ([_]Op{ .join, .intersect, .subtract }, [_]f64{ 2 - overlap, overlap, 1 - overlap }) |op, expected| {
            const s = try combine(a, &budget, box, other, op);
            var volume: f64 = 0;
            for (s.tris) |t| volume += v.dot(s.verts[t[0]], v.cross(s.verts[t[1]], s.verts[t[2]])) / 6;
            try std.testing.expectApproxEqAbs(expected, volume, 1e-10);
        }
    }
}
test "remote and touching cutters do not disqualify the remaining openings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try unitBox(a, 0);
    const remote = try extrude(a, &.{ .{ 0, -2, 0 }, .{ 1, -2, 0 }, .{ 1, -1, 0 }, .{ 0, -1.00001, 0 } }, .{ 0, 0, 1 }, 1);
    const touching = try unitBox(a, 1);
    const narrow = try unitBox(a, 1 - 1e-9);
    const left = try unitBox(a, -0.5);
    const bounds = Box.of(host.verts);
    try std.testing.expect(!bounds.overlapsVolume(Box.of(remote.verts)));
    try std.testing.expect(!bounds.overlapsVolume(Box.of(touching.verts)));
    try std.testing.expect(bounds.overlapsVolume(Box.of(narrow.verts)));
    try std.testing.expect(bounds.overlapsVolume(Box.of(left.verts)));
}

test "regularized identical, overlapping, face-touching and disjoint cubes" {
    try checkVolumes(std.testing.allocator);
}

test "touching difference preserves the original boundary without subdivision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try admit(a, &budget, try unitBox(a, 0));
    const touching = try admit(a, &budget, try unitBox(a, 1));
    budget.work = 0;
    const result = try combine(a, &budget, box, touching, .subtract);
    try std.testing.expect(result.tris.ptr == box.tris.ptr);
}

test "mitred wall batches straight openings before one oblique cutter in either order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const z: V = .{ 0, 0, 1 };
    const wall = try admit(a, &budget, try extrude(a, &.{ .{ 0, 0, 0 }, .{ 10, 0, 0 }, .{ 9.5, 1, 0 }, .{ 0, 1, 0 } }, z, 3));
    const door = try admit(a, &budget, try extrude(a, &.{ .{ 1, -1, -1 }, .{ 2, -1, -1 }, .{ 2, 2, -1 }, .{ 1, 2, -1 } }, z, 3));
    const sloped = try admit(a, &budget, try extrude(a, &.{ .{ 6, -1, -1 }, .{ 7, -1, -1 }, .{ 7.6, 2, -1 }, .{ 6.6, 2, -1 } }, z, 3));
    const openings = geom.orthogonal_openings;
    for ([_][2]PolySolid{ .{ door, sloped }, .{ sloped, door } }) |cutters| {
        const batch = (try openings.batch(a, wall, &cutters)).?;
        try std.testing.expectEqual(1, batch.remaining.len);
        try std.testing.expect(batch.remaining[0].verts.ptr == sloped.verts.ptr);
        try validate(a, &budget, batch.grid);
        const result = try combine(a, &budget, batch.grid, batch.remaining[0], .subtract);
        var volume: f64 = 0;
        for (result.tris) |t| volume += dot(result.verts[t[0]], cross(result.verts[t[1]], result.verts[t[2]])) / 6;
        try std.testing.expectApproxEqAbs(@as(f64, 9.75 * 3 - 2 * 2), volume, 1e-10);
    }
    try std.testing.expect(try openings.batch(a, wall, &.{ door, sloped, sloped }) == null);
}

test "faceted difference aligns within precision and refuses collapsed faces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try admit(a, &budget, try unitBox(a, 0));
    const cutter = try admit(a, &budget, try unitBox(a, 0.5));
    const points = @constCast(cutter.verts);
    for (points) |*p| {
        if (p[1] == 1) p[1] -= 0.0000004;
    }
    try std.testing.expectError(error.BooleanOperationFailed, alignedDifference(a, &budget, box, cutter, 1e-8));
    const result = try alignedDifference(a, &budget, box, cutter, 1e-6);
    var volume: f64 = 0;
    for (result.tris) |t| volume += dot(result.verts[t[0]], cross(result.verts[t[1]], result.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), volume, 1e-10);
    for (points) |*p| {
        if (p[1] > 0) p[1] = 0.0000004;
    }
    try std.testing.expectError(error.BooleanOperationFailed, alignedDifference(a, &budget, box, cutter, 1e-6));
}

test "matching mitre cutters trim both ends, rejecting an unmatched or warped cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try admit(a, &budget, try unitBox(a, 0));
    const cutter = try admit(a, &budget, try unitBox(a, 0.0000002));
    const points = @constCast(cutter.verts);
    for (points[4..], 0..) |*p, i| p[2] = if (i < 2) 0.25 else 0.125;
    try std.testing.expect(try matchedEnd(a, &budget, box, cutter, 1e-8) == null);
    const first = (try matchedEnd(a, &budget, box, cutter, 1e-6)).?;
    for (points[0..4]) |*p| p[2] = 0.75;
    for (points[4..]) |*p| p[2] = 1;
    const second = (try matchedEnd(a, &budget, first, cutter, 1e-6)).?;
    var volume: f64 = 0;
    for (second.tris) |t| volume += dot(second.verts[t[0]], cross(second.verts[t[1]], second.verts[t[2]])) / 6;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5625), volume, 1e-10);
    points[0][2] -= 0.1;
    try std.testing.expect(try matchedEnd(a, &budget, first, cutter, 1e-6) == null);
}

fn allocationCase(backing: A) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    var budget = Budget{};
    const a = arena.allocator();
    const left = try admit(a, &budget, try unitBox(a, 0));
    const right = try admit(a, &budget, try unitBox(a, 0.5));
    _ = try combine(a, &budget, left, right, .subtract);
}
test "CSG releases tree scratch at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

test "solids just outside each other's bounds stay separate at high aspect ratios" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try admit(a, &budget, try extrude(a, &.{ .{ -1e4, -1e-4, -1e-4 }, .{ 1e4, -1e-4, -1e-4 }, .{ 1e4, 1e-4, -1e-4 }, .{ -1e4, 1e-4, -1e-4 } }, .{ 0, 0, 1 }, 2e-4));
    // The 1.5e-5 gap exceeds eps but not the 2 eps of the disjoint exit in
    // combine. Rounding in the summed solid angles used to exceed pi here.
    const z = 1.15e-4;
    const tetrahedron = try admit(a, &budget, .{
        .verts = &.{ .{ 0, 10, z }, .{ -750, -5, z }, .{ 750, -5, z }, .{ 500, 10, z + 1e-3 } },
        .tris = &.{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 1, 2, 3 }, .{ 2, 0, 3 } },
    });
    const joined = try combine(a, &budget, box, tetrahedron, .join);
    try std.testing.expectEqual(@as(usize, 16), joined.tris.len);
}

test "refuse open meshes, repeated directed edges, face and work limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const box = try unitBox(a, 0);
    var malformed = box;
    malformed.tris = box.tris[1..];
    try std.testing.expectError(error.UnsupportedBooleanOperand, admit(a, &budget, malformed));
    const tris = try @call(.never_inline, A.alloc, .{ a, Tri, max_faces + 1 });
    @memset(tris, box.tris[0]);
    malformed.tris = tris;
    try std.testing.expectError(error.UnsupportedBooleanOperand, admit(a, &budget, malformed));
    malformed.tris = tris[0..4];
    try std.testing.expectError(error.UnsupportedBooleanOperand, admit(a, &budget, malformed));
    budget.work = 1;
    try std.testing.expectError(error.BooleanOperationFailed, combine(a, &budget, box, box, .join));
}

test "high-segment cylinder boolean succeeds without depth failure or orphan vertices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget = Budget{};
    const n = 72;
    var ring: [n]V = undefined;
    for (0..n) |i| {
        const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        ring[i] = .{ 0.5 + 0.3 * @cos(theta), 0.5 + 0.3 * @sin(theta), 0.0 };
    }
    const box = try admit(a, &budget, try unitBox(a, 0));
    const cyl = try admit(a, &budget, try extrude(a, &ring, .{ 0, 0, 1 }, 2.0));
    const s = try combine(a, &budget, box, cyl, .subtract);
    var used = try a.alloc(bool, s.verts.len);
    @memset(used, false);
    var vol: f64 = 0;
    for (s.tris) |t| {
        for (t) |id| used[id] = true;
        vol += v.dot(s.verts[t[0]], v.cross(s.verts[t[1]], s.verts[t[2]])) / 6;
    }
    for (used) |u| try std.testing.expect(u);
    try std.testing.expectApproxEqAbs(1.0 - std.math.pi * 0.09, vol, 2e-3);
}
