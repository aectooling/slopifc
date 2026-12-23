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
//! Coordinates count as equal within the precision the model declares, so what
//! it tells apart stays apart, wherever it is. The f32 mesh a result is stored in
//! may be coarser than that. `storable` tells whether the result survives there.
//! All scratch belongs to the caller's arena.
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
/// `GeometryTooLarge` means that the work limit was reached.
pub const Error = error{ OutOfMemory, GeometryTooLarge, BooleanOperationFailed };

/// Ends evaluations on this thread once it is not zero, as if memory ran out:
/// no fallback mistakes that for geometry that cannot be evaluated.
pub threadlocal var cancellation: ?*const std.atomic.Value(u32) = null;

const Purpose = enum {
    /// Always build the result.
    result,
    /// Build it only if the right side changes the left.
    cut,
    /// Check a boundary, which may not enclose anything twice.
    check,
    /// Check one that is a single piece whose faces join edge to edge, unless
    /// it never meets itself.
    contact,

    fn checks(purpose: Purpose) bool {
        return purpose == .check or purpose == .contact;
    }
};

/// What the faces of a boundary say about it.
pub const Faces = enum {
    /// Each has material right behind it.
    exact,
    /// None of them lie on each other either, as evaluation leaves them.
    apart,
    /// They come from outlines. A cap may cover a part of its plane and take it
    /// back, and a line that is walked both ways leaves two walls and nothing
    /// between them.
    outlined,
};

/// Shared by every evaluation of one item, so a hostile model stays bounded.
pub const Budget = struct {
    /// Backs the memory of an evaluation, which is released when it ends.
    scratch: A,
    work: usize = max_work,
    /// The finest distance the coordinates of the operands tell apart, or zero.
    precision: f64 = 0,
    /// Whether some faces came so close that storing them as f32 could join
    /// them or make them change places.
    narrow: bool = false,

    pub const max_work = 400_000_000;

    pub fn charge(self: *Budget, count: usize) Error!void {
        if (count > self.work) {
            self.work = 0;
            return error.GeometryTooLarge;
        }
        const before = self.work;
        self.work -= count;
        if ((before ^ self.work) >> 14 != 0) if (cancellation) |token| if (token.load(.monotonic) != 0) return error.OutOfMemory;
    }

    /// The work of comparing all of one set with all of another.
    pub fn chargePairs(self: *Budget, count: usize, others: usize) Error!void {
        return self.charge(std.math.mul(usize, count, others) catch std.math.maxInt(usize));
    }
};

/// Comparisons of finite numbers. The builtins also order NaN, which takes a
/// function call on some targets.
inline fn greater(a: f64, b: f64) f64 {
    return if (a > b) a else b;
}

inline fn lesser(a: f64, b: f64) f64 {
    return if (a < b) a else b;
}

/// The largest coordinate of a point.
fn magnitude(p: V) f64 {
    return greater(greater(@abs(p[0]), @abs(p[1])), @abs(p[2]));
}

/// How far apart points still count as equal.
pub const Tolerance = struct {
    everywhere: f64,
    /// The rounding of f64, by the size of the coordinates.
    share: f64 = 1e-14,

    /// Nothing but rounding.
    const finest: Tolerance = .init(0, 0);

    /// Some models declare centimetres, so the size of the model limits what
    /// they declare.
    pub fn init(precision: f64, extent: f64) Tolerance {
        return .{ .everywhere = greater(lesser(precision, extent * 6e-7), 1e-12) };
    }

    /// Rounding grows with the coordinates, but only where they are.
    fn at(t: Tolerance, p: V) f64 {
        return greater(t.everywhere, magnitude(p) * t.share);
    }

    /// Whether `p` lies on the plane.
    fn on(t: Tolerance, p: V, plane: *const Plane) bool {
        return @abs(plane.distance(p)) <= t.at(p);
    }

    /// How far along the way from one point to another `p` lies, and how many
    /// tolerances beside it.
    fn project(t: Tolerance, p: V, from: V, to: V) [2]f64 {
        const d = vec.sub(to, from);
        const o = vec.sub(p, from);
        const x = vec.dot(o, d) / vec.dot(d, d);
        return .{ x, vec.length(vec.sub(o, vec.scale(d, x))) / greater(t.at(from), t.at(to)) };
    }

    /// Whether `p` lies between two points, no more than this share of a
    /// tolerance beside the line through them.
    fn between(t: Tolerance, p: V, from: V, to: V, share: f64) bool {
        const x, const off = t.project(p, from, to);
        return x > 0 and x < 1 and off <= share;
    }

    /// The box with everything that may coincide with its contents, and more by
    /// a share of the coordinates.
    fn grow(t: Tolerance, box: Box, share: f64) Box {
        const slack = 2 * greater(t.at(box.lo), t.at(box.hi));
        var grown = box;
        for (&grown.lo, &grown.hi) |*lo, *hi| {
            lo.* -= slack + @abs(lo.*) * share;
            hi.* += slack + @abs(hi.*) * share;
        }
        return grown;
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
            b.lo[i] = lesser(b.lo[i], p[i]);
            b.hi[i] = greater(b.hi[i], p[i]);
        }
    }

    pub fn merge(b: *Box, c: Box) void {
        for (0..3) |i| {
            b.lo[i] = lesser(b.lo[i], c.lo[i]);
            b.hi[i] = greater(b.hi[i], c.hi[i]);
        }
    }

    /// Whether there is more than a gap of this width between the boxes.
    fn apart(b: Box, c: Box, gap: f64) bool {
        for (0..3) |i| if (greater(b.lo[i], c.lo[i]) - lesser(b.hi[i], c.hi[i]) > gap) return true;
        return false;
    }

    /// Whether the boxes share any volume.
    pub fn overlaps(b: Box, c: Box) bool {
        for (0..3) |i| if (lesser(b.hi[i], c.hi[i]) <= greater(b.lo[i], c.lo[i])) return false;
        return true;
    }
};

/// Pairs of cutters in one arrangement whose boxes may overlap. A thousand
/// windows never meet, but the cutters of a long chain can all cross each other
/// outside the solid they cut, which would take quadratic work.
const meetings = 2000;

/// The union of `left`, combined with the union of `right`. Every operand is a
/// closed, outward oriented boundary. The result is built anew even where
/// nothing is cut, belongs to `a`, and has no triangles when nothing remains.
pub fn evaluate(a: A, budget: *Budget, left: []const Solid, right: []const Solid, op: Op) Error!Solid {
    var result = (try combine(a, budget, left, right, op, .result)).?;
    for ([_][]const Solid{ left, right }) |side| for (side) |s| {
        for (&result.noise, s.noise) |*x, y| x.* = greater(x.*, y);
    };
    return result;
}

/// The solid without the union of `cutters`, or null when that changes nothing.
/// It keeps its own noise, so that no cutter blurs what the next one meets.
pub fn subtract(a: A, budget: *Budget, solid: Solid, cutters: []const Solid) Error!?Solid {
    var result = try combine(a, budget, &.{solid}, cutters, .subtract, .cut) orelse return null;
    result.noise = solid.noise;
    return result;
}

/// Operands have already passed close(). Eight corners alone do not
/// establish a box: every triangle must lie on a bounding plane too.
fn exactBox(s: Solid) ?Box {
    if (s.rounded != null or s.verts.len != 8 or s.tris.len != 12) return null;
    const b = Box.of(s.verts);
    var seen: u8 = 0;
    for (s.verts) |p| {
        var corner: u3 = 0;
        for (0..3) |axis| {
            if (p[axis] == b.hi[axis]) {
                corner |= @as(u3, 1) << @intCast(axis);
            } else if (p[axis] != b.lo[axis]) return null;
        }
        seen |= @as(u8, 1) << corner;
    }
    if (seen != 0xff) return null;
    for (s.tris) |tri| {
        const p = s.verts[tri[0]];
        for (0..3) |axis| {
            if (p[axis] == s.verts[tri[1]][axis] and p[axis] == s.verts[tri[2]][axis]) break;
        } else return null;
    }
    return b;
}

/// A strip must survive both the model tolerance and storage rounding.
fn separated(lo: f64, hi: f64, slack: f64) bool {
    const first: f32 = @floatCast(lo);
    const last: f32 = @floatCast(hi);
    // Mirror Plane.blurs for parallel coordinate planes. Leave narrow cases
    // to the arrangement, which sets Budget.narrow and triggers storable().
    const blur = (@abs(lo) + @abs(hi)) * 0x1p-24;
    return hi - lo > greater(slack, blur) and std.math.isFinite(first) and std.math.isFinite(last) and first < last;
}

/// Indices of the lower left corners of the first and last holes in a
/// horizontal strip. All strips share straight left and right margins.
const HoleRow = struct {
    first: u32,
    last: u32,

    fn before(axes: [2]usize, b: Box, c: Box) bool {
        const x, const y = axes;
        return if (b.lo[y] == c.lo[y]) b.lo[x] < c.lo[x] else b.lo[y] < c.lo[y];
    }

    fn collect(a: A, budget: *Budget, holes: []Box, axes: [2]usize, slack: f64) Error!?[]const HoleRow {
        const x, const y = axes;
        try budget.chargePairs(holes.len, 1 + @as(usize, std.math.log2_int(usize, holes.len)));
        std.mem.sort(Box, holes, axes, before);
        var rows: std.ArrayList(HoleRow) = .empty;
        var i: usize = 0;
        while (i < holes.len) {
            const first = i;
            if (holes[i].lo[x] != holes[0].lo[x]) return null;
            if (i != 0 and !separated(holes[i - 1].hi[y], holes[i].lo[y], slack)) return null;
            i += 1;
            while (i < holes.len and holes[i].lo[y] == holes[first].lo[y]) : (i += 1) {
                if (holes[i].hi[y] != holes[first].hi[y] or !separated(holes[i - 1].hi[x], holes[i].lo[x], slack)) return null;
            }
            if (rows.items.len > 0 and holes[i - 1].hi[x] != holes[rows.items[0].last / 4 - 1].hi[x]) return null;
            try rows.append(a, .{ .first = @intCast(4 * (first + 1)), .last = @intCast(4 * i) });
        }
        return rows.items;
    }

    /// Split the bands between rows along a diagonal. Fan each horizontal
    /// chain to the far corner of the other row, preserving every boundary
    /// edge. The two vertical margins are fans from the host corners.
    fn fill(a: A, budget: *Budget, rows: []const HoleRow, count: usize) Error![]const Tri {
        try budget.chargePairs(count, 12);
        var tris: std.ArrayList(Tri) = try .initCapacity(a, 6 * count + 2);
        tris.appendAssumeCapacity(.{ 0, 1, rows[0].last + 1 });
        for (rows, 0..) |row, i| {
            const below = if (i == 0) 0 else rows[i - 1].first + 3;
            const above = if (i + 1 == rows.len) 2 else rows[i + 1].last + 1;
            var k = row.first;
            while (k <= row.last) : (k += 4) {
                tris.appendAssumeCapacity(.{ below, k + 1, k });
                tris.appendAssumeCapacity(.{ k + 3, k + 2, above });
                if (k == row.last) break;
                // Continue both chains and fill the gap to the next hole.
                tris.appendAssumeCapacity(.{ below, k + 4, k + 1 });
                tris.appendAssumeCapacity(.{ k + 2, k + 7, above });
                tris.appendAssumeCapacity(.{ k + 1, k + 4, k + 7 });
                tris.appendAssumeCapacity(.{ k + 1, k + 7, k + 2 });
            }
            tris.appendAssumeCapacity(.{ 0, row.first, row.first + 3 });
            tris.appendAssumeCapacity(.{ 1, row.last + 2, row.last + 1 });
            if (i != 0) {
                tris.appendAssumeCapacity(.{ 0, below, row.first });
                tris.appendAssumeCapacity(.{ 1, row.last + 1, rows[i - 1].last + 2 });
            }
        }
        const last = rows[rows.len - 1];
        tris.appendAssumeCapacity(.{ last.first + 3, 2, 3 });
        tris.appendAssumeCapacity(.{ 0, last.first + 3, 3 });
        tris.appendAssumeCapacity(.{ 1, 2, last.last + 2 });
        return tris.items;
    }
};

/// Sum of projected widths divided by their span estimates the number of
/// active intervals. Choose the sparser sweep even for a single row or column.
fn sweepAxes(boxes: []const Box, x: usize, y: usize) [2]usize {
    var extent: Box = .{};
    var widths: V = @splat(0);
    for (boxes) |box| {
        extent.merge(box);
        widths = vec.add(widths, vec.sub(box.hi, box.lo));
    }
    const span = vec.sub(extent.hi, extent.lo);
    return if (widths[x] * span[y] <= widths[y] * span[x]) .{ x, y } else .{ y, x };
}

test "the sparse axis follows a transposed row of long slots" {
    const boxes = [_]Box{
        .{ .lo = .{ 0, 0, 0 }, .hi = .{ 100, 1, 2 } },
        .{ .lo = .{ 0, 2, 0 }, .hi = .{ 100, 3, 2 } },
    };
    try std.testing.expectEqual([2]usize{ 1, 0 }, sweepAxes(&boxes, 0, 1));
    try std.testing.expectEqual([2]usize{ 1, 0 }, sweepAxes(&boxes, 1, 0));
}

/// Separated rectangular through cuts share a single planar arrangement on
/// the two opposite faces. Build it once, then connect corresponding edges.
/// A recess, touching holes, or an edge that can collapse at storage precision
/// goes through the general solver with all its snapping and repair rules.
fn perforatedBox(a: A, budget: *Budget, solid: Solid, cutters: []const Solid) Error!?Solid {
    const host = exactBox(solid) orelse return null;
    const first = exactBox(cutters[0]) orelse return null;
    const axis = for (0..3) |k| {
        if (first.lo[k] <= host.lo[k] and first.hi[k] >= host.hi[k]) break k;
    } else return null;
    const x = (axis + 1) % 3;
    const y = (axis + 2) % 3;
    const tolerance = toleranceOf(budget, &.{&.{solid}});
    var noise = magnitude(solid.noise);
    for (cutters) |cutter| noise = greater(noise, magnitude(cutter.noise));
    const slack = 4 * greater(noise, greater(tolerance.at(host.lo), tolerance.at(host.hi)));
    if (!separated(host.lo[axis], host.hi[axis], slack)) return null;
    var arena = std.heap.ArenaAllocator.init(budget.scratch);
    defer arena.deinit();
    const tmp = arena.allocator();
    const boxes = try tmp.alloc(Box, cutters.len + 1);
    boxes[0] = host;
    var slots: u32 = 0;
    for (cutters, boxes[1..]) |s, *b| {
        try budget.charge(20);
        b.* = exactBox(s) orelse return null;
        if (b.lo[axis] > host.lo[axis] or b.hi[axis] < host.hi[axis]) return null;
        // A slot can open onto one side of the host. Clamp that end
        // exactly to the outline. Corners and cuts across multiple sides
        // need the general arrangement.
        var sides: u32 = 0;
        for ([_]usize{ x, y }) |k| {
            if (b.lo[k] <= host.lo[k]) {
                b.lo[k] = host.lo[k];
                sides += 1;
            } else if (!separated(host.lo[k], b.lo[k], slack)) return null;
            if (b.hi[k] >= host.hi[k]) {
                b.hi[k] = host.hi[k];
                sides += 1;
            } else if (!separated(b.hi[k], host.hi[k], slack)) return null;
            if (!separated(b.lo[k], b.hi[k], slack)) return null;
        }
        if (sides > 1) return null;
        slots += sides;
    }
    const rows = if (slots == 0) try HoleRow.collect(tmp, budget, boxes[1..], .{ x, y }, slack) else null;
    if (rows == null) {
        const along, const across = sweepAxes(boxes[1..], x, y);
        std.mem.sort(Box, boxes[1..], along, struct {
            fn before(k: usize, b: Box, c: Box) bool {
                return b.lo[k] < c.lo[k];
            }
        }.before);
        for (boxes[1..], 1..) |b, i| {
            for (boxes[i + 1 ..]) |other| {
                try budget.charge(1);
                if (separated(b.hi[along], other.lo[along], slack)) break;
                if (!separated(b.hi[across], other.lo[across], slack) and !separated(other.hi[across], b.lo[across], slack)) return null;
            }
        }
    }
    const n: u32 = @intCast(4 * boxes.len);
    const points = try tmp.alloc(V, n);
    const stored = try tmp.alloc(V, n);
    const edges = try tmp.alloc(Edge, n);
    // Each slot removes one hole edge, replacing it with one extra
    // host edge. Walk the gaps in the direction of each host side.
    const Gap = struct {
        side: u32,
        position: f64,
        start: u32,
        end: u32,
        fn before(_: void, l: @This(), r: @This()) bool {
            return if (l.side == r.side) l.position < r.position else l.side < r.side;
        }
    };
    var gaps: std.ArrayList(Gap) = try .initCapacity(tmp, slots);
    var written: usize = 0;
    for (boxes, 0..) |b, i| {
        const offset: u32 = @intCast(i * 4);
        for (0..4) |j| {
            const k = offset + @as(u32, @intCast(j));
            const next = offset + (k + 1) % 4;
            var p = host.lo;
            p[x] = if (j == 1 or j == 2) b.hi[x] else b.lo[x];
            p[y] = if (j >= 2) b.hi[y] else b.lo[y];
            points[k] = p;
            for (&stored[k], p) |*value, coordinate| value.* = @as(f32, @floatCast(coordinate));
            if (i == 0) continue;
            const on_side = switch (j) {
                0 => b.lo[y] == host.lo[y],
                1 => b.hi[x] == host.hi[x],
                2 => b.hi[y] == host.hi[y],
                else => b.lo[x] == host.lo[x],
            };
            if (on_side) {
                const coordinate = p[if (j % 2 == 0) x else y];
                gaps.appendAssumeCapacity(.{ .side = @intCast(j), .position = if (j < 2) coordinate else -coordinate, .start = k, .end = next });
            } else {
                edges[written] = .{ .face = 0, .from = next, .to = k };
                written += 1;
            }
        }
    }
    std.mem.sort(Gap, gaps.items, {}, Gap.before);
    var cursor: usize = 0;
    for (0..4) |j| {
        var start: u32 = @intCast(j);
        while (cursor < gaps.items.len and gaps.items[cursor].side == j) : (cursor += 1) {
            const gap = gaps.items[cursor];
            edges[written] = .{ .face = 0, .from = start, .to = gap.start };
            written += 1;
            start = gap.end;
        }
        edges[written] = .{ .face = 0, .from = start, .to = @intCast((j + 1) % 4) };
        written += 1;
    }
    std.debug.assert(written == n);
    const cap = if (rows) |r| try HoleRow.fill(tmp, budget, r, cutters.len) else blk: {
        std.mem.sort(Edge, edges, {}, Edge.undirected);
        break :blk triangulate(tmp, budget, stored, .{ x, y }, edges) catch |err| return if (err == error.BooleanOperationFailed) null else err;
    };
    if (cap.len != 6 * cutters.len + 2 - 2 * slots) return null;
    for (cap) |tri| for ([_][]const V{ points, stored }) |positions| {
        const p = positions[tri[0]];
        const normal = vec.cross(vec.sub(positions[tri[1]], p), vec.sub(positions[tri[2]], p));
        if (!(normal[axis] > 0)) return null;
    };
    const verts = try a.alloc(V, 2 * n);
    @memcpy(verts[0..n], points);
    @memcpy(verts[n..], points);
    for (verts[n..]) |*p| p[axis] = host.hi[axis];
    const tris = try a.alloc(Tri, 2 * (cap.len + n));
    for (cap, 0..) |t, i| {
        tris[2 * i] = .{ t[2], t[1], t[0] };
        tris[2 * i + 1] = .{ t[0] + n, t[1] + n, t[2] + n };
    }
    for (edges, cap.len..) |e, i| {
        tris[2 * i] = .{ e.from, e.to, e.to + n };
        tris[2 * i + 1] = .{ e.from, e.to + n, e.from + n };
    }
    return .{ .verts = verts, .tris = tris, .noise = solid.noise };
}

fn combine(a: A, budget: *Budget, first: []const Solid, second: []const Solid, op: Op, purpose: Purpose) Error!?Solid {
    if (op == .subtract and first.len == 1 and second.len > 1) {
        if (try perforatedBox(a, budget, first[0], second)) |result| return result;
    }
    const left, const right = try focus(a, budget, first, second);
    // The result reaches no further than the left side, except in a union.
    const tolerance = toleranceOf(budget, &.{ left, if (op == .join) right else &.{} });
    // A cutter that only touches the left side cannot remove volume.
    var cutters: std.ArrayList(Solid) = .empty;
    try budget.chargePairs(left.len, right.len);
    for (right) |s| for (left) |body| if (op == .join or meet(tolerance, .of(body.verts), .of(s.verts))) {
        try cutters.append(a, s);
        break;
    };
    if (cutters.items.len == 0) {
        if (op == .intersect) return .{ .verts = &.{}, .tris = &.{} };
        if (purpose == .cut) return null;
    }
    var others = cutters.items;
    var rest: ?Solid = null;
    while (true) {
        const count = if (op == .subtract) try together(a, budget, others) else others.len;
        const body = if (rest) |*solid| solid[0..1] else left;
        const result = try settle(a, budget, tolerance, body, others[0..count], op, purpose, .outlined);
        if (result) |solid| rest = solid;
        others = others[count..];
        if (others.len == 0) return rest;
    }
}

/// Numbers from `lo` to `hi`. These two belong to it if it is `closed`.
const Interval = struct {
    lo: f64 = 0,
    hi: f64 = 0,
    closed: bool = true,

    /// All that rounds to this finite number of f32, up to half way to those next to
    /// it. What is just half way goes to the even one.
    fn around(x: f32) Interval {
        return .{ .lo = halfWay(x, -1), .hi = halfWay(x, 1), .closed = @as(u32, @bitCast(x)) & 1 == 0 };
    }

    fn halfWay(x: f32, side: f32) f64 {
        const next: f64 = std.math.nextAfter(f32, x, side * std.math.inf(f32));
        // Beyond the largest one, infinity stands for the next power of two.
        return 0.5 * (x + if (std.math.isInf(next)) std.math.copysign(@as(f64, 0x1p128), next) else next);
    }

    /// Whether they share a number. Ends that differ by no more than `noise` are
    /// taken for the same.
    fn meets(m: Interval, n: Interval, noise: f64) bool {
        if (m.lo + noise < n.hi and n.lo + noise < m.hi) return true;
        return m.closed and n.closed and m.lo <= n.hi + noise and n.lo <= m.hi + noise;
    }
};

/// Where a corner may have been before it was rounded to f32.
const Drift = struct {
    axes: [3]V,
    stored: [3]f64,
    cell: [3]Interval,

    fn init(frame: Solid.Frame, p: V) Drift {
        var drift: Drift = .{ .axes = frame.axes, .stored = undefined, .cell = undefined };
        for (&drift.stored, &drift.cell, coordinates(frame, p)) |*stored, *cell, x| {
            const nearest: f32 = @floatCast(x);
            stored.* = nearest;
            cell.* = .around(nearest);
        }
        return drift;
    }

    /// How far on it may have been from a point, in the direction of a normal.
    fn along(d: Drift, normal: V, from: [3]f64) Interval {
        var sum: Interval = .{};
        for (d.axes, d.cell, from) |axis, cell, x| {
            const slope = vec.dot(axis, normal);
            // An axis that placing has turned may lean by the rounding of f64.
            if (@abs(slope) < 0x1p-40) continue;
            const ends = [2]f64{ slope * (cell.lo - x), slope * (cell.hi - x) };
            sum.lo += lesser(ends[0], ends[1]);
            sum.hi += greater(ends[0], ends[1]);
            sum.closed = sum.closed and cell.closed;
        }
        return sum;
    }

    /// No less than the way to where it was, with some room for f64.
    fn length(d: Drift) f64 {
        var sum: f64 = 0;
        for (d.axes, d.stored, d.cell) |axis, x, cell| sum += vec.length(axis) * greater(x - cell.lo, cell.hi - x);
        return 0x1.01p0 * sum;
    }
};

/// The numbers of a point that are rounded in this frame.
fn coordinates(frame: Solid.Frame, p: V) [3]f64 {
    const f = frame.axes;
    const from = vec.sub(p, frame.origin);
    const size = vec.dot(f[0], vec.cross(f[1], f[2]));
    var result: [3]f64 = undefined;
    for (&result, 0..) |*x, i| x.* = vec.dot(from, vec.cross(f[(i + 1) % 3], f[(i + 2) % 3])) / size;
    return result;
}

/// Where a face of another solid passes a corner so closely that this very corner
/// may have been on it before rounding to f32, it was meant to lie there. Corners
/// that are exact stay.
fn focus(a: A, budget: *Budget, left: []const Solid, right: []const Solid) Error![2][]const Solid {
    const all = try std.mem.concat(a, Solid, &.{ left, right });
    // The furthest that any corner of a solid may have moved.
    const furthest = try a.alloc(f64, all.len);
    @memset(furthest, 0);
    for (all, 0..) |*s, i| if (s.rounded) |frame| {
        const verts = try a.dupe(V, s.verts);
        const drifts = try a.alloc(Drift, verts.len);
        for (verts, drifts) |p, *drift| {
            drift.* = .init(frame, p);
            furthest[i] = greater(furthest[i], drift.length());
        }
        // Orthogonal directions in which a corner has been moved to a face, and
        // must not move again.
        const fixed = try a.alloc([3]V, verts.len);
        @memset(fixed, @splat(@splat(0)));
        const box: Box = .of(verts);
        for (all, 0..) |other, j| {
            // Of two that are rounded, the second one moves.
            if (i == j or (other.rounded != null and j > i)) continue;
            const reach = furthest[i] + furthest[j];
            try budget.charge(other.tris.len);
            for (other.tris) |t| {
                const corners = [3]V{ other.verts[t[0]], other.verts[t[1]], other.verts[t[2]] };
                if (box.apart(.of(&corners), reach)) continue;
                const normal = vec.normalize(vec.cross(vec.sub(corners[1], corners[0]), vec.sub(corners[2], corners[0]))) orelse continue;
                var noise: f64 = 0;
                for (normal, s.noise, other.noise) |slope, ours, theirs| noise += @abs(slope) * (ours + theirs);
                try budget.charge(verts.len);
                for (verts, s.verts, drifts, fixed) |*p, from, drift, *directions| {
                    const height = vec.dot(vec.sub(from, corners[0]), normal);
                    if (@abs(height) > reach) continue;
                    const foot = vec.sub(from, vec.scale(normal, height));
                    const theirs: ?Drift = if (other.rounded) |f| .init(f, foot) else null;
                    const face: Interval = if (theirs) |d| d.along(normal, d.stored) else .{};
                    if (!drift.along(normal, coordinates(frame, foot)).meets(face, noise)) continue;
                    var free = normal;
                    for (directions) |d| free = vec.sub(free, vec.scale(d, vec.dot(normal, d)));
                    const slope = vec.length(free);
                    // It is on a face that is hardly turned against this one.
                    if (slope < 1e-3) continue;
                    const to = vec.sub(p.*, vec.scale(free, vec.dot(vec.sub(p.*, corners[0]), normal) / (slope * slope)));
                    if (vec.distance(to, from) > drift.length() + if (theirs) |d| d.length() else 0) continue;
                    p.* = to;
                    for (directions) |*d| if (magnitude(d.*) == 0) {
                        d.* = vec.scale(free, 1 / slope);
                        break;
                    };
                }
            }
        }
        s.verts = verts;
    };
    return .{ all[0..left.len], all[left.len..] };
}

/// Faces that graze each other can defeat one tolerance and not another. The
/// next one is finer, so it keeps all that the first would.
fn settle(a: A, budget: *Budget, first: Tolerance, left: []const Solid, right: []const Solid, op: Op, purpose: Purpose, faces: Faces) Error!?Solid {
    var tolerance = first;
    for (0..6) |_| {
        return arrange(a, budget, tolerance, left, right, op, purpose, faces) catch |err| {
            if (err != error.BooleanOperationFailed) return err;
            tolerance.everywhere /= 2;
            continue;
        };
    }
    return error.BooleanOperationFailed;
}

/// Whether two solids can share more than a film within the tolerance.
fn meet(tolerance: Tolerance, b: Box, c: Box) bool {
    for (0..3) |i| {
        if (!(lesser(b.hi[i], c.hi[i]) - greater(b.lo[i], c.lo[i]) > tolerance.everywhere)) return false;
    }
    return true;
}

fn toleranceOf(budget: *const Budget, sides: []const []const Solid) Tolerance {
    var extent: f64 = 0;
    for (sides) |side| for (side) |s| for (s.verts) |p| {
        extent = greater(extent, magnitude(p));
    };
    return .init(budget.precision, extent);
}

/// How many cutters, from the first, fit in one arrangement.
fn together(a: A, budget: *Budget, cutters: []const Solid) Error!usize {
    const boxes = try a.alloc(Box, cutters.len);
    var met: usize = 0;
    for (cutters, boxes, 0..) |s, *box, i| {
        box.* = .of(s.verts);
        try budget.charge(i);
        for (boxes[0..i]) |other| met += @intFromBool(box.overlaps(other));
        if (met > meetings) return i;
    }
    return cutters.len;
}

fn arrange(a: A, budget: *Budget, tolerance: Tolerance, left: []const Solid, right: []const Solid, op: Op, purpose: Purpose, faces: Faces) Error!?Solid {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    var state: Arrangement = .{ .a = arena.allocator(), .passing = .init(budget.scratch), .budget = budget, .tolerance = tolerance, .op = op, .purpose = purpose, .boundary = faces };
    defer state.passing.deinit();
    // Keep the large, growing arrays outside the arena so replacement
    // buffers release their predecessors against the same byte limit.
    defer state.uses.deinit(budget.scratch);
    defer state.spare.deinit(budget.scratch);
    defer state.planes.deinit(budget.scratch);
    defer state.regions.deinit(budget.scratch);
    const solid = (try state.run(left, right)) orelse return null;
    return .{ .verts = try a.dupe(V, solid.verts), .tris = try a.dupe(Tri, solid.tris) };
}

/// Accepts a boundary that encloses volume once, or an error when it has gaps,
/// crosses itself, is inside out or has a part without any thickness. Faces may
/// touch along parts of their edges.
pub fn close(a: A, budget: *Budget, solid: Solid, faces: Faces) Error!Solid {
    for (solid.verts) |p| for (p) |x| if (!std.math.isFinite(x)) return error.BooleanOperationFailed;
    const tolerance = toleranceOf(budget, &.{&.{solid}});
    const joined = try inspect(budget, tolerance, solid);
    if (joined and try convex(budget, tolerance, solid)) return solid;
    const closed = try settle(a, budget, tolerance, &.{solid}, &.{}, .join, if (joined) .contact else .check, faces) orelse return solid;
    return if (closed.tris.len > 0) closed else error.BooleanOperationFailed;
}

/// Whether an evaluated solid is still one when its corners are stored as f32.
/// Neither the material between two of its faces nor the space between them may
/// lose all its thickness, nor a triangle its area.
pub fn storable(a: A, budget: *Budget, solid: Solid) Error!bool {
    if (!budget.narrow or solid.tris.len == 0) return true;
    const stored = try narrowed(a, solid);
    for (stored.tris) |t| {
        const n = vec.cross(vec.sub(stored.verts[t[1]], stored.verts[t[0]]), vec.sub(stored.verts[t[2]], stored.verts[t[0]]));
        if (magnitude(n) == 0) return false;
    }
    const checked = check: {
        const joined = inspect(budget, .finest, stored) catch |err| break :check err;
        _ = arrange(a, budget, .finest, &.{stored}, &.{}, .join, if (joined) .contact else .check, .apart) catch |err| break :check err;
    };
    checked catch |err| return if (err == error.BooleanOperationFailed) false else err;
    return true;
}

/// What a solid encloses once its corners are stored as f32. Only faces that then
/// lie on each other or change places are lost, and those that come as close to
/// that as it takes to get a solid which can be stored. Without one it fails.
pub fn collapsed(a: A, budget: *Budget, solid: Solid) Error!Solid {
    const stored = try narrowed(a, solid);
    var tolerance: Tolerance = .finest;
    for ([_]f64{ tolerance.share, 0x1p-24, 0x1p-23, 0x1p-22, 0x1p-21, 0x1p-20, 0x1p-19 }) |share| {
        tolerance.share = share;
        const rest = (arrange(a, budget, tolerance, &.{stored}, &.{}, .join, .result, .outlined) catch |err| if (err == error.BooleanOperationFailed) continue else return err).?;
        if (try storable(a, budget, rest)) return rest;
    }
    return error.BooleanOperationFailed;
}

fn narrowed(a: A, solid: Solid) Error!Solid {
    const verts = try a.alloc(V, solid.verts.len);
    for (solid.verts, verts) |p, *q| for (p, q) |x, *y| {
        y.* = @as(f32, @floatCast(x));
    };
    return .{ .verts = verts, .tris = solid.tris };
}

/// Whether the cutter takes more than a film from the solid. Their boxes may
/// overlap without that. One that cannot be cut may do so.
pub fn removes(a: A, budget: *Budget, solid: Solid, cutter: Solid) Error!bool {
    const box: Box = .of(solid.verts);
    const other: Box = .of(cutter.verts);
    if (!box.overlaps(other)) return false;
    // The middle of what the boxes share is mostly well inside both.
    var middle: V = undefined;
    for (&middle, 0..) |*x, i| x.* = (greater(box.lo[i], other.lo[i]) + lesser(box.hi[i], other.hi[i])) / 2;
    const depth = 4 * toleranceOf(budget, &.{&.{solid}}).at(middle);
    if (contains(cutter, middle, depth) and contains(solid, middle, depth)) return true;
    const rest = subtract(a, budget, solid, &.{cutter}) catch |err| return if (err == error.BooleanOperationFailed) true else err;
    return rest != null;
}

/// Whether the solid is one piece whose faces join edge to edge, two at each.
/// One without volume inside is an error.
fn inspect(budget: *Budget, tolerance: Tolerance, solid: Solid) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(budget.scratch);
    defer arena.deinit();
    const a = arena.allocator();
    try budget.charge(8 * solid.tris.len);
    var volume: f64 = 0;
    // The two faces of a sheet each move by half its thickness.
    var film: f64 = 0;
    for (solid.tris) |t| {
        const p = solid.verts[t[0]];
        const n = vec.scale(vec.cross(vec.sub(solid.verts[t[1]], p), vec.sub(solid.verts[t[2]], p)), 0.5);
        volume += vec.dot(vec.sub(p, solid.verts[0]), n) / 3;
        film += tolerance.at(p) * vec.length(n) / 2;
    }
    if (!(volume > film)) return error.BooleanOperationFailed;
    var ids: std.AutoHashMapUnmanaged([3]u64, u32) = .empty;
    const same = try a.alloc(u32, solid.verts.len);
    for (solid.verts, same, 0..) |p, *id, i| {
        id.* = (try ids.getOrPutValue(a, @bitCast(V{ p[0] + 0.0, p[1] + 0.0, p[2] + 0.0 }), @intCast(i))).value_ptr.*;
    }
    const edges = try a.alloc(Edge, 3 * solid.tris.len);
    const root = try a.alloc(u32, solid.tris.len);
    for (solid.tris, root, 0..) |t, *r, i| {
        r.* = @intCast(i);
        for (0..3) |k| edges[3 * i + k] = .{ .face = @intCast(i), .from = same[t[k]], .to = same[t[(k + 1) % 3]] };
    }
    std.mem.sortUnstable(Edge, edges, {}, Edge.undirected);
    var i: usize = 0;
    while (i < edges.len) : (i += 2) {
        const x = edges[i];
        if (i + 1 == edges.len or x.from == x.to or x.from != edges[i + 1].to or x.to != edges[i + 1].from) return false;
        if (i + 2 < edges.len and !Edge.undirected({}, x, edges[i + 2])) return false;
        root[find(root, x.face)] = find(root, edges[i + 1].face);
    }
    for (0..root.len) |face| if (find(root, @intCast(face)) != find(root, 0)) return false;
    return true;
}

fn find(root: []u32, id: u32) u32 {
    var r = id;
    while (root[r] != r) {
        root[r] = root[root[r]];
        r = root[r];
    }
    return r;
}

/// Six times the signed volume, which is negative when faces turn inward.
pub fn volume6(s: Solid) f64 {
    var volume: f64 = 0;
    for (s.tris) |t| volume += vec.dot(vec.sub(s.verts[t[0]], s.verts[0]), vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]])));
    return volume;
}

/// Whether a point is inside the solid and nowhere near its faces. All faces at
/// an edge decide alike on which side the ray passes.
fn contains(solid: Solid, p: V, depth: f64) bool {
    var inside = false;
    for (solid.tris) |t| {
        const a = vec.sub(solid.verts[t[0]], p);
        const b = vec.sub(solid.verts[t[1]], p);
        const c = vec.sub(solid.verts[t[2]], p);
        const n = vec.cross(vec.sub(b, a), vec.sub(c, a));
        if (@abs(vec.dot(a, n)) <= depth * vec.length(n)) {
            const box: Box = .of(&.{ a, b, c });
            for (box.lo, box.hi) |lo, hi| {
                if (lo > depth or hi < -depth) break;
            } else return false;
        }
        var crossed = false;
        for ([_][2]V{ .{ a, b }, .{ b, c }, .{ c, a } }) |edge| {
            const lo, const hi = if (edge[0][1] < edge[1][1]) edge else .{ edge[1], edge[0] };
            if ((lo[1] > 0) == (hi[1] > 0)) continue;
            if (lo[1] * (hi[0] - lo[0]) < lo[0] * (hi[1] - lo[1])) crossed = !crossed;
        }
        if (!crossed) continue;
        if (n[2] != 0 and vec.dot(a, n) / n[2] > 0) inside = !inside;
    }
    return inside;
}

/// Whether all vertices lie behind all faces.
fn convex(budget: *Budget, tolerance: Tolerance, solid: Solid) Error!bool {
    for (solid.tris) |t| {
        try budget.charge(solid.verts.len);
        const p = solid.verts[t[0]];
        const n = vec.normalize(vec.cross(vec.sub(solid.verts[t[1]], p), vec.sub(solid.verts[t[2]], p))) orelse continue;
        for (solid.verts) |q| {
            const height = vec.dot(vec.sub(q, p), n);
            if (height > tolerance.at(q)) return false;
        }
    }
    return true;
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

    /// Whether `q` could land on the plane or behind it once it and the corners
    /// in the plane are stored as f32.
    fn blurs(p: *const Plane, q: V) bool {
        var blur: f64 = 0;
        for (p.normal, q, p.box.lo, p.box.hi) |n, x, lo, hi| blur += @abs(n) * (@abs(x) + greater(@abs(lo), @abs(hi)));
        return @abs(p.distance(q)) <= blur * 0x1p-24;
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
/// A contiguous batch of faces on the left (0) or right (1) side.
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
};
/// A point where another segment of the same plane crosses this one.
const Crossing = struct {
    lo: u32,
    hi: u32,
    id: u32,

    fn before(_: void, x: Crossing, y: Crossing) bool {
        if (x.lo != y.lo) return x.lo < y.lo;
        return if (x.hi != y.hi) x.hi < y.hi else x.id < y.id;
    }
};
const Region = struct {
    /// How often each side's outward faces cover this region.
    cover: [2]i32 = .{ 0, 0 },
    /// Winding of each side in front of the plane.
    front: [2]i32 = .{ 0, 0 },
    area: f64 = 0,
    known: bool = false,
    /// How it bounds the left side, the right side and the result: 1 as a face
    /// along the plane normal, -1 against it.
    bounds: [3]i32 = @splat(0),

    fn covered(r: Region) bool {
        return r.cover[0] != 0 or r.cover[1] != 0;
    }
};
pub const Edge = struct {
    face: u32,
    from: u32,
    to: u32,

    pub fn undirected(_: void, x: Edge, y: Edge) bool {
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
    /// Memory for the work on one plane.
    passing: std.heap.ArenaAllocator,
    budget: *Budget,
    tolerance: Tolerance,
    op: Op,
    purpose: Purpose,
    boundary: Faces = .outlined,
    /// Whether two faces meet other than along an edge of both.
    contact: bool = false,
    /// Whether the right side changes any face of the left.
    changed: bool = false,
    /// Size of the welding grid.
    cell: f64 = 0,
    points: std.ArrayList(V) = .empty,
    /// Welding grid: the first point of a cell, then links between its points.
    cells: std.AutoHashMapUnmanaged([3]i64, u32) = .empty,
    chain: std.ArrayList(u32) = .empty,
    parts: std.ArrayList(Part) = .empty,
    faces: std.ArrayList(Face) = .empty,
    planes: std.ArrayList(Plane) = .empty,
    uses: std.ArrayList(Use) = .empty,
    /// Memory for sorting those.
    spare: std.ArrayList(Use) = .empty,
    starts: std.ArrayList(u32) = .empty,
    regions: std.ArrayList(Region) = .empty,
    crossings: std.ArrayList(Crossing) = .empty,
    /// The points in order along each axis.
    sorted: [3][]Coordinate = @splat(&.{}),

    /// Whether to count faces that lie on each other. The left side is alone
    /// then. The right one takes its faces against the normal of their plane.
    fn layers(self: *const Arrangement) bool {
        return self.boundary != .outlined;
    }

    /// Null when the only solid on the left can stay as it is.
    fn run(self: *Arrangement, left: []const Solid, right: []const Solid) Error!?Solid {
        var vertices: usize = 0;
        var triangles: usize = 0;
        for ([_][]const Solid{ left, right }) |side| for (side) |s| {
            vertices +|= s.verts.len;
            triangles = std.math.add(usize, triangles, s.tris.len) catch return error.GeometryTooLarge;
        };
        // Arena growth would retain every previous backing array.
        if (triangles > 1024) {
            // A closed triangle mesh usually has about half as many welded
            // vertices as faces. Triangle soups can supply six times that
            // many raw points. Let disconnected shells grow as necessary.
            const estimate = @min(vertices, triangles / 2 + 1024);
            const cells = std.math.cast(u32, estimate) orelse return error.GeometryTooLarge;
            try self.faces.ensureTotalCapacityPrecise(self.a, triangles);
            try self.points.ensureTotalCapacityPrecise(self.a, estimate);
            try self.chain.ensureTotalCapacityPrecise(self.a, estimate);
            try self.cells.ensureTotalCapacity(self.a, cells);
        }
        for ([_][]const Solid{ left, right }) |side| for (side) |s| for (s.verts) |p| {
            self.cell = greater(self.cell, 64 * self.tolerance.at(p));
        };
        for (left) |s| try self.admit(s, 0);
        for (right) |s| try self.admit(s, 1);
        try self.assignPlanes();
        try self.outline();
        try self.intersectPlanes();
        // One piece that never meets itself has one inside, and `inspect` found
        // it to be the right one.
        if (self.purpose == .contact and !self.contact) return null;
        try self.refine();
        if (!try self.closed()) return error.BooleanOperationFailed;
        try self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.divide(@intCast(i));
        }
        try self.unite();
        try self.measureSteps();
        try self.groupByPlane();
        for (self.planes.items, 0..) |plane, i| {
            if (plane.first != plane.last) try self.classify(@intCast(i));
        }
        if (!try self.consistent()) return error.BooleanOperationFailed;
        if (self.purpose == .cut and !self.changed) return null;
        // The final sort is complete. Reuse its budget for triangulation.
        self.spare.deinit(self.budget.scratch);
        self.spare = .empty;
        return try self.build();
    }

    /// The existing point within the tolerance, or a new one.
    fn weld(self: *Arrangement, p: V) Error!u32 {
        const slack = self.tolerance.at(p);
        var lo: [3]i64 = undefined;
        var hi: [3]i64 = undefined;
        var home: [3]i64 = undefined;
        for (0..3) |i| {
            if (!(@abs(p[i]) < 1e15 * self.cell)) return error.BooleanOperationFailed;
            lo[i] = @trunc(@floor((p[i] - slack) / self.cell));
            hi[i] = @trunc(@floor((p[i] + slack) / self.cell));
            home[i] = @trunc(@floor(p[i] / self.cell));
        }
        var nearest: u32 = none;
        var best = slack;
        var x = lo[0];
        while (x <= hi[0]) : (x += 1) {
            var y = lo[1];
            while (y <= hi[1]) : (y += 1) {
                var z = lo[2];
                while (z <= hi[2]) : (z += 1) {
                    var id = self.cells.get(.{ x, y, z }) orelse none;
                    while (id != none) : (id = self.chain.items[id]) {
                        try self.budget.charge(1);
                        const d = vec.distance(self.points.items[id], p);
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
        var first = self.faces.items.len;
        var box: Box = .{};
        for (solid.tris) |t| {
            const f = Tri{ ids[t[0]], ids[t[1]], ids[t[2]] };
            // A triangle that welds to a line leaves no gap: its two
            // remaining edges run along each other in opposite directions.
            if (f[0] == f[1] or f[1] == f[2] or f[2] == f[0]) continue;
            for (f) |id| box.add(self.points.items[id]);
            try self.faces.append(self.a, .{ .ids = f });
            // A winding ray need only visit nearby patches of a large mesh.
            // Keep source order and the same per-triangle inclusion rules.
            if (self.faces.items.len - first == 64) {
                try self.parts.append(self.a, .{ .side = side, .first = first, .last = self.faces.items.len, .box = box });
                first = self.faces.items.len;
                box = .{};
            }
        }
        if (first != self.faces.items.len) try self.parts.append(self.a, .{ .side = side, .first = first, .last = self.faces.items.len, .box = box });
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
        defer ranked.deinit(self.budget.scratch);
        try ranked.ensureTotalCapacityPrecise(self.budget.scratch, self.faces.items.len);
        const pts = self.points.items;
        for (self.faces.items, 0..) |f, i| {
            const corners = [3]V{ pts[f.ids[0]], pts[f.ids[1]], pts[f.ids[2]] };
            const u = vec.sub(corners[1], corners[0]);
            const n = vec.cross(u, vec.sub(corners[2], corners[0]));
            var flat = false;
            for (0..3) |k| flat = flat or self.tolerance.between(corners[k], corners[(k + 1) % 3], corners[(k + 2) % 3], 1);
            // Faces that are only a line within the tolerance still hold their
            // neighbours together. They join a plane of those where possible.
            try ranked.append(self.budget.scratch, .{
                .flat = flat,
                .area = vec.length(n),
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
                    if (!self.tolerance.on(pts[id], plane)) break;
                } else {
                    f.plane = @intCast(i);
                    break;
                }
            } else {
                f.plane = @intCast(self.planes.items.len);
                try self.planes.append(self.budget.scratch, .{ .normal = r.normal, .origin = pts[f.ids[0]] });
            }
        }
    }

    /// Sorts by three numbers, the last one first. They are all small, so count
    /// instead of comparing.
    fn sortUses(self: *Arrangement, comptime keys: [3]enum { lo, hi, plane }) Error!void {
        const count = self.uses.items.len;
        try self.spare.ensureTotalCapacityPrecise(self.budget.scratch, count);
        self.spare.items.len = count;
        inline for (keys) |key| {
            const name = @tagName(key);
            const limit = if (key == .plane) self.planes.items.len else self.points.items.len;
            try self.starts.resize(self.a, limit + 1);
            const starts = self.starts.items;
            @memset(starts, 0);
            for (self.uses.items) |*use| starts[@field(use, name) + 1] += 1;
            for (starts[1..], starts[0..limit]) |*n, before| n.* += before;
            for (self.uses.items) |*use| {
                const at = &starts[@field(use, name)];
                self.spare.items[at.*] = use.*;
                at.* += 1;
            }
            std.mem.swap(std.ArrayList(Use), &self.uses, &self.spare);
        }
    }

    fn addUse(self: *Arrangement, from: u32, to: u32, plane: u32, turns: [2]i32) Error!void {
        if (from == to) return;
        try self.uses.append(self.budget.scratch, if (from < to)
            .{ .lo = from, .hi = to, .plane = plane, .turns = turns }
        else
            .{ .lo = to, .hi = from, .plane = plane, .turns = .{ -turns[0], -turns[1] } });
    }

    /// Edges between coplanar triangles of a solid cancel, diagonals included.
    fn outline(self: *Arrangement) Error!void {
        try self.uses.ensureTotalCapacityPrecise(self.budget.scratch, 3 * self.faces.items.len);
        const seen = try self.a.alloc([2]bool, self.planes.items.len);
        @memset(seen, .{ false, false });
        const pts = self.points.items;
        for (self.parts.items) |part| {
            for (self.faces.items[part.first..part.last]) |f| {
                if (f.plane == none) continue;
                var side = part.side;
                if (self.layers()) {
                    const n = vec.cross(vec.sub(pts[f.ids[1]], pts[f.ids[0]]), vec.sub(pts[f.ids[2]], pts[f.ids[0]]));
                    side = @intFromBool(vec.dot(n, self.planes.items[f.plane].normal) < 0);
                    seen[f.plane][side] = true;
                    if (seen[f.plane][1 - side]) self.contact = true;
                }
                var turns: [2]i32 = .{ 0, 0 };
                turns[side] = 1;
                for (0..3) |i| try self.addUse(f.ids[i], f.ids[(i + 1) % 3], f.plane, turns);
            }
        }
        try self.sortUses(.{ .hi, .lo, .plane });
        self.mergeUses();
        var kept: usize = 0;
        for (self.uses.items) |use| {
            if (use.turns[0] == 0 and use.turns[1] == 0) continue;
            self.uses.items[kept] = use;
            kept += 1;
        }
        self.uses.items.len = kept;
        self.findRanges();
        self.measurePlanes();
    }

    /// Sort by plane, join duplicates and record each plane's range.
    fn groupByPlane(self: *Arrangement) Error!void {
        try self.sortUses(.{ .hi, .lo, .plane });
        self.mergeUses();
        self.findRanges();
    }

    fn findRanges(self: *Arrangement) void {
        for (self.planes.items) |*p| {
            p.first = 0;
            p.last = 0;
        }
        for (self.uses.items, 0..) |use, i| {
            const p = &self.planes.items[use.plane];
            if (p.last == 0) p.first = @intCast(i);
            p.last = @intCast(i + 1);
        }
    }

    /// The box around each plane's segments.
    fn measurePlanes(self: *Arrangement) void {
        for (self.planes.items) |*p| p.box = .{};
        for (self.uses.items) |use| {
            const p = &self.planes.items[use.plane];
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
        var used: std.ArrayList(u32) = .empty;
        const boxes = try self.a.alloc(Box, planes.len);
        for (planes, boxes, 0..) |plane, *box, i| {
            // Faces that cancel out leave a plane without any segments.
            if (plane.first == plane.last) continue;
            box.* = self.tolerance.grow(plane.box, 0x1p-23);
            try used.append(self.a, @intCast(i));
        }
        const order = used.items;
        std.mem.sort(u32, order, boxes, struct {
            fn before(all: []Box, x: u32, y: u32) bool {
                return if (all[x].lo[0] != all[y].lo[0]) all[x].lo[0] < all[y].lo[0] else x < y;
            }
        }.before);
        var tracer: Tracer = .{ .arrangement = self };
        for (order, 0..) |p, i| {
            for (order[i + 1 ..]) |q| {
                try self.budget.charge(1);
                if (boxes[q].lo[0] > boxes[p].hi[0]) break;
                if (boxes[p].overlaps(boxes[q])) try tracer.trace(@min(p, q), @max(p, q));
            }
        }
        try self.uses.appendSlice(self.budget.scratch, tracer.found.items);
    }

    /// Split segments at crossings and at every point they pass within the
    /// tolerance. Moving a segment through such a point can cause another
    /// contact, so repeat until the arrangement is stable.
    fn refine(self: *Arrangement) Error!void {
        for (0..6) |_| {
            try self.share();
            try self.groupByPlane();
            const before = self.points.items.len;
            for (0..self.planes.items.len) |i| try self.cross(@intCast(i));
            if (!try self.split() and self.points.items.len == before) return;
        }
        return error.BooleanOperationFailed;
    }

    /// Give a segment to every plane that both its ends lie on. The planes
    /// around a segment then agree on where it is.
    fn share(self: *Arrangement) Error!void {
        try self.sortUses(.{ .plane, .hi, .lo });
        self.mergeUses();
        self.measurePlanes();
        try self.sortPoints();
        const pts = self.points.items;
        // The planes through each point, in order.
        var on: std.ArrayList([2]u32) = .empty;
        defer on.deinit(self.budget.scratch);
        for (self.planes.items, 0..) |*plane, i| {
            if (plane.first == plane.last) continue;
            const near = self.tolerance.grow(plane.box, 0x1p-23);
            const range = self.candidates(near);
            try self.budget.charge(range.len + 1);
            for (range) |c| {
                const p = pts[c.id];
                if (self.tolerance.on(p, plane)) {
                    try on.append(self.budget.scratch, .{ c.id, @intCast(i) });
                } else if (!self.budget.narrow and plane.blurs(p)) self.budget.narrow = true;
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
                try self.uses.append(self.budget.scratch, .{ .lo = lo, .hi = hi, .plane = plane });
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
    fn candidates(self: *Arrangement, near: Box) []const Coordinate {
        var range: []const Coordinate = self.sorted[0];
        for (self.sorted, near.lo, near.hi) |list, lo, hi| {
            const first = Coordinate.lowerBound(list, lo);
            const last = Coordinate.lowerBound(list, hi);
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
                return lesser(s.a[0], s.b[0]);
            }
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.left() < y.left();
            }
        };
        const uses = self.usesOf(index);
        if (uses.len < 2) return;
        defer _ = self.passing.reset(.retain_capacity);
        const segments = try self.passing.allocator().alloc(Segment, uses.len);
        for (uses, segments) |use, *s| s.* = .{
            .lo = use.lo,
            .hi = use.hi,
            .a = plane.project(self.points.items[use.lo]),
            .b = plane.project(self.points.items[use.hi]),
        };
        std.mem.sort(Segment, segments, {}, Segment.before);
        for (segments, 0..) |s, i| {
            const right = greater(s.a[0], s.b[0]);
            const bottom = lesser(s.a[1], s.b[1]);
            const top = greater(s.a[1], s.b[1]);
            for (segments[i + 1 ..], 0..) |t, n| {
                if (t.left() >= right) {
                    try self.budget.charge(n + 1);
                    break;
                }
                if (greater(t.a[1], t.b[1]) <= bottom or lesser(t.a[1], t.b[1]) >= top) continue;
                if (s.lo == t.lo or s.lo == t.hi or s.hi == t.lo or s.hi == t.hi) continue;
                const c = orient(s.a, s.b, t.a);
                const d = orient(s.a, s.b, t.b);
                if ((c > 0) == (d > 0) or c == 0 or d == 0) continue;
                const e = orient(t.a, t.b, s.a);
                const f = orient(t.a, t.b, s.b);
                if ((e > 0) == (f > 0) or e == 0 or f == 0) continue;
                // Within the plane they meet, but one may pass above the other.
                const p = self.pointAt(s.lo, s.hi, e / (e - f));
                const q = self.pointAt(t.lo, t.hi, c / (c - d));
                const id = try self.weld(vec.scale(vec.add(p, q), 0.5));
                for ([_][2]u32{ .{ s.lo, s.hi }, .{ t.lo, t.hi } }) |ends| {
                    if (id != ends[0] and id != ends[1]) try self.crossings.append(self.a, .{ .lo = ends[0], .hi = ends[1], .id = id });
                }
            } else try self.budget.charge(segments.len - i);
        }
    }

    /// The point at a share of the way from one point to another.
    fn pointAt(self: *Arrangement, from: u32, to: u32, t: f64) V {
        const p = self.points.items[from];
        return vec.add(p, vec.scale(vec.sub(self.points.items[to], p), t));
    }

    fn split(self: *Arrangement) Error!bool {
        try self.sortPoints();
        std.mem.sortUnstable(Crossing, self.crossings.items, {}, Crossing.before);
        var crossings = self.crossings.items;
        defer self.crossings.clearRetainingCapacity();
        const pts = self.points.items;
        const Stop = struct {
            t: f64,
            id: u32,
            fn before(_: void, x: @This(), y: @This()) bool {
                return x.t < y.t;
            }
        };
        var stops: std.ArrayList(Stop) = .empty;
        try self.sortUses(.{ .plane, .hi, .lo });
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
            const range = self.candidates(self.tolerance.grow(.of(&.{ from, to }), 0));
            try self.budget.charge(range.len + 1);
            stops.clearRetainingCapacity();
            for (range) |candidate| {
                const id = candidate.id;
                if (id == first.lo or id == first.hi) continue;
                if (self.tolerance.between(pts[id], from, to, 1)) try stops.append(self.a, .{ .t = self.tolerance.project(pts[id], from, to)[0], .id = id });
            }
            while (crossings.len > 0 and Crossing.before({}, crossings[0], .{ .lo = first.lo, .hi = first.hi, .id = 0 })) crossings = crossings[1..];
            while (crossings.len > 0 and crossings[0].lo == first.lo and crossings[0].hi == first.hi) : (crossings = crossings[1..]) {
                const id = crossings[0].id;
                for (stops.items) |stop| {
                    if (stop.id == id) break;
                } else if (self.tolerance.between(pts[id], from, to, std.math.inf(f64))) try stops.append(self.a, .{ .t = self.tolerance.project(pts[id], from, to)[0], .id = id });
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
    fn closed(self: *Arrangement) Error!bool {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        var sum: [2]i32 = .{ 0, 0 };
        var first: usize = 0;
        for (uses, 0..) |use, i| {
            for (&sum, use.turns) |*s, n| s.* += n;
            if (i + 1 < uses.len and uses[i + 1].lo == use.lo and uses[i + 1].hi == use.hi) continue;
            if (self.layers()) {
                // A face that turns around into its own plane is a sheet.
                if (sum[0] != 0 and uses[first].plane == use.plane) return false;
                sum = .{ sum[0] + sum[1], 0 };
            }
            if (sum[0] != 0 or sum[1] != 0) return false;
            first = i + 1;
        }
        return true;
    }

    /// Trace the regions between a plane's segments and count how often the
    /// faces of either side cover each one.
    fn divide(self: *Arrangement, index: u32) Error!void {
        const a = self.passing.allocator();
        defer _ = self.passing.reset(.retain_capacity);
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
        try self.budget.chargePairs(halves.len, 8);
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
        try self.regions.append(self.budget.scratch, .{});
        const region = try a.alloc(u32, areas.items.len);
        @memset(region, none);
        const pending = none - 1;
        for (outers.items) |outer| region[cycle[nodes.items[outer.node].last]] = pending;
        for (region, areas.items) |*r, area| if (r.* != pending) {
            r.* = @intCast(self.regions.items.len);
            try self.regions.append(self.budget.scratch, .{ .area = area });
        };
        try self.budget.chargePairs(outers.items.len, uses.len);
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
        const Outline = struct { sum: u64 = 0, count: u32 = 0, left: bool = false };
        const regions = self.regions.items;
        const outlines = try self.a.alloc(Outline, regions.len);
        @memset(outlines, .{});
        for (self.uses.items) |use| {
            if (use.regions[0] == use.regions[1]) continue;
            for (use.regions, [_]bool{ true, false }) |id, left| {
                const o = &outlines[id];
                // All planes have their segments in the same order.
                if (o.count == 0) o.left = left;
                o.sum +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u32{ use.lo, use.hi }));
                o.count += 1;
            }
        }
        var found: std.AutoHashMapUnmanaged([2]u64, u32) = .empty;
        for (regions, outlines, 0..) |*r, o, i| {
            if (!r.covered()) continue;
            const entry = try found.getOrPutValue(self.a, .{ o.sum, o.count }, @intCast(i));
            const first = entry.value_ptr.*;
            if (first == i) continue;
            const alike = o.left == outlines[first].left;
            // Seen from the other side, what is along a normal is against it.
            if (!alike and self.layers()) std.mem.swap(i32, &r.cover[0], &r.cover[1]);
            for (&regions[first].cover, r.cover) |*sum, n| sum.* += if (alike) n else -n;
            r.cover = .{ 0, 0 };
            regions[first].known = !regions[first].covered();
            r.known = true;
        }
    }

    /// Walking in front of a plane across a segment passes every face that
    /// leaves the segment on that side.
    fn measureSteps(self: *Arrangement) Error!void {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        var start: usize = 0;
        while (start < uses.len) {
            var end = start + 1;
            while (end < uses.len and uses[end].lo == uses[start].lo and uses[end].hi == uses[start].hi) end += 1;
            try self.budget.chargePairs(end - start, end - start);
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
        const a = self.passing.allocator();
        defer _ = self.passing.reset(.retain_capacity);
        var borders: std.ArrayList(Border) = .empty;
        for (uses, 0..) |use, i| {
            if (use.regions[0] == use.regions[1] or !regions[use.regions[0]].covered() or !regions[use.regions[1]].covered()) continue;
            try borders.append(a, .{ .length = vec.distance(self.points.items[use.lo], self.points.items[use.hi]), .use = @intCast(i) });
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
            var winding = [2][2]i32{ r.front, .{ r.front[0] + r.cover[0], r.front[1] + r.cover[1] } };
            if (self.layers()) {
                if (self.boundary == .apart and r.cover[0] != 0 and r.cover[1] != 0) return error.BooleanOperationFailed;
                // Between two faces that lie on each other there is nothing. So
                // every face takes one layer of what is on its inner side.
                for (&winding) |*w| w.* = .{ w[0] + w[1], 0 };
                if (winding[0][0] != -r.cover[1] or winding[1][0] != r.cover[0]) return error.BooleanOperationFailed;
            }
            if (self.purpose.checks()) for (winding) |w| if (w[0] < 0 or w[0] > 1) return error.BooleanOperationFailed;
            const front = [2]bool{ winding[0][0] > 0, winding[0][1] > 0 };
            const back = [2]bool{ winding[1][0] > 0, winding[1][1] > 0 };
            for (&r.bounds, [_]bool{ front[0], front[1], self.op.keeps(front[0], front[1]) }, [_]bool{ back[0], back[1], self.op.keeps(back[0], back[1]) }) |*bound, before, behind| {
                bound.* = @as(i32, @intFromBool(behind)) - @intFromBool(before);
            }
            if (r.bounds[2] != r.bounds[0]) self.changed = true;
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
            if (best.clearance > 1) break;
        }
        return best.winding;
    }

    /// `clearance` is the distance to the closest face the ray passes, in
    /// tolerances.
    const Sample = struct { winding: [2]i32 = .{ 0, 0 }, clearance: f64 = std.math.inf(f64) };

    fn sample(self: *Arrangement, index: u32, region: u32, fraction: f64) Error!Sample {
        const plane = &self.planes.items[index];
        const pts = self.points.items;
        const a = self.passing.allocator();
        // Scan the region between the two vertices furthest apart in height.
        var levels: std.ArrayList(f64) = .empty;
        const uses = self.usesOf(index);
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            try levels.append(a, plane.project(pts[use.lo])[1]);
            try levels.append(a, plane.project(pts[use.hi])[1]);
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
            fn before(_: void, left: @This(), right: @This()) bool {
                return left.x < right.x;
            }
        };
        var hits: std.ArrayList(Hit) = .empty;
        for (uses) |use| {
            if ((use.regions[0] == region) == (use.regions[1] == region)) continue;
            const p = plane.project(pts[use.lo]);
            const q = plane.project(pts[use.hi]);
            if ((p[1] > y) == (q[1] > y)) continue;
            const t = (y - p[1]) / (q[1] - p[1]);
            try hits.append(a, .{ .x = p[0] + (q[0] - p[0]) * t, .on = vec.add(pts[use.lo], vec.scale(vec.sub(pts[use.hi], pts[use.lo]), t)) });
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
        const slack = self.tolerance.at(point);
        const u = (k + 1) % 3;
        const w = (k + 2) % 3;
        var result: Sample = .{};
        try self.budget.charge(self.parts.items.len);
        for (self.parts.items) |part| {
            if (point[u] < part.box.lo[u] or point[u] > part.box.hi[u] or point[w] < part.box.lo[w] or point[w] > part.box.hi[w]) continue;
            if (if (forward) part.box.hi[k] < point[k] - slack else part.box.lo[k] > point[k] + slack) continue;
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
                result.clearance = @min(result.clearance, @abs(height) / (vec.length(n) * slack));
                if ((height / n[k] > 0) != forward) continue;
                result.winding[part.side] += if ((n[k] > 0) == forward) 1 else -1;
            }
        }
        return result;
    }

    /// Whether the faces of both sides and those of the result leave no open
    /// edge. A wrong winding tears at least one of them, but not always the
    /// result: that may lack the faces altogether.
    fn consistent(self: *Arrangement) Error!bool {
        try self.sortUses(.{ .plane, .hi, .lo });
        const uses = self.uses.items;
        var sum: [3]i32 = @splat(0);
        for (uses, 0..) |use, i| {
            for (&sum, self.regions.items[use.regions[0]].bounds, self.regions.items[use.regions[1]].bounds) |*x, l, r| x.* += l - r;
            if (i + 1 < uses.len and uses[i + 1].lo == use.lo and uses[i + 1].hi == use.hi) continue;
            for (sum) |x| if (x != 0) return false;
        }
        return true;
    }

    fn build(self: *Arrangement) Error!Solid {
        const a = self.a;
        // Face 2i faces along the normal of plane i, 2i+1 against it.
        var edges: std.ArrayList(Edge) = .empty;
        for (self.uses.items) |use| {
            const l = self.regions.items[use.regions[0]].bounds[2];
            const r = self.regions.items[use.regions[1]].bounds[2];
            if (l == r) continue;
            const face = 2 * use.plane;
            if (l == 1) try edges.append(a, .{ .face = face, .from = use.lo, .to = use.hi });
            if (r == 1) try edges.append(a, .{ .face = face, .from = use.hi, .to = use.lo });
            if (l == -1) try edges.append(a, .{ .face = face + 1, .from = use.hi, .to = use.lo });
            if (r == -1) try edges.append(a, .{ .face = face + 1, .from = use.lo, .to = use.hi });
        }
        if (edges.items.len == 0) return .{ .verts = &.{}, .tris = &.{} };
        try self.straighten(&edges);
        std.mem.sortUnstable(Edge, edges.items, {}, Edge.byFace);
        // Triangulate the positions the stored mesh will have. Where a narrow
        // face crosses itself in those, use the exact ones.
        const stored = try a.alloc(V, self.points.items.len);
        for (stored, self.points.items) |*q, p| for (q, p) |*x, y| {
            x.* = @as(f32, @floatCast(y));
        };
        var tris: std.ArrayList(Tri) = .empty;
        var start: usize = 0;
        while (start < edges.items.len) {
            defer _ = self.passing.reset(.retain_capacity);
            var end = start + 1;
            while (end < edges.items.len and edges.items[end].face == edges.items[start].face) end += 1;
            const face = edges.items[start].face;
            var plane = self.planes.items[face / 2];
            if (face % 2 == 1) plane.normal = vec.scale(plane.normal, -1);
            const k = plane.axis();
            const u: usize = (k + 1) % 3;
            const w: usize = (k + 2) % 3;
            const axes: [2]usize = if (plane.normal[k] > 0) .{ u, w } else .{ w, u };
            const boundary = edges.items[start..end];
            const found = triangulate(self.passing.allocator(), self.budget, stored, axes, boundary) catch |err| exact: {
                if (err != error.BooleanOperationFailed) return err;
                break :exact try triangulate(self.passing.allocator(), self.budget, self.points.items, axes, boundary);
            };
            try tris.appendSlice(a, found);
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
        for (near, corner, pts) |n, *c, p| {
            if (n[1] == none or !self.tolerance.between(p, pts[n[0]], pts[n[1]], 0.5)) c.* = true;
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
                for (passed.items) |id| if (!self.tolerance.between(pts[id], pts[anchor], pts[at], 0.5)) {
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
                    const apart = @abs(height) > s.tolerance.at(x);
                    e.* = .{ vec.dot(vec.sub(x, planes[p].origin), dir), if (apart) height else 0 };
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
            if (vec.distance(last.at, event.at) <= s.tolerance.at(event.at)) {
                if (last.id == none) last.id = event.id;
                continue;
            }
            defer last = event.*;
            try s.budget.charge(self.ends[0].items.len + self.ends[1].items.len);
            const t = (last.t + event.t) * 0.5;
            const sides = [2]u2{ self.covered(0, p, t), self.covered(1, q, t) };
            if (sides[0] == 0 or sides[1] == 0) continue;
            // At an edge each plane has a face on one side only.
            if (sides[0] == 2 or sides[1] == 2) s.contact = true;
            for ([_]*Event{ &last, event }) |e| if (e.id == none) {
                e.id = try s.weld(e.at);
            };
            if (last.id == event.id) continue;
            for ([_]u32{ p, q }) |plane| try self.found.append(s.a, .{ .lo = @min(last.id, event.id), .hi = @max(last.id, event.id), .plane = plane });
        }
    }

    /// On how many sides, above and below, a face of either operand reaches
    /// this point of the line.
    fn covered(self: *Tracer, index: usize, plane: u32, t: f64) u2 {
        var above: [2]i32 = .{ 0, 0 };
        var below: [2]i32 = .{ 0, 0 };
        for (self.arrangement.usesOf(plane), self.ends[index].items) |use, end| {
            if ((end[0][0] > t) == (end[1][0] > t)) continue;
            const h = end[0][1] + (end[1][1] - end[0][1]) * (t - end[0][0]) / (end[1][0] - end[0][0]);
            if (h == 0) continue;
            for (if (h > 0) &above else &below, use.turns) |*sum, n| sum.* += if (end[1][0] > end[0][0]) n else -n;
        }
        return @as(u2, @intFromBool(above[0] != 0 or above[1] != 0)) + @intFromBool(below[0] != 0 or below[1] != 0);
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

/// What the models of these tests declare.
const test_precision = 1e-6;

test "perforation defers gaps obscured by placement noise or storage rounding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const host = try testBox(a, .{ 0, 0, 0 }, .{ 10, 10, 1 });
    const left = try testBox(a, .{ 1, 1, -1 }, .{ 5, 9, 2 });
    var right = try testBox(a, .{ 5.001, 1, -1 }, .{ 9, 9, 2 });
    try testing.expect(try perforatedBox(a, &budget, host, &.{ left, right }) != null);
    right.noise = .{ 0.001, 0, 0 };
    try testing.expect(try perforatedBox(a, &budget, host, &.{ left, right }) == null);
    // Adjacent f32 values can still lie within the plane blur radius.
    try testing.expect(!separated(5, 5 + 0x1p-21, 0));
}

test "long rows of rectangular slots retain closure in either orientation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cutters = try a.alloc(Solid, 512);
    for (0..2) |axis| {
        var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
        var end: V = .{ 2, 2, 1 };
        end[axis] = 1025;
        const host = try testBox(a, .{ 0, 0, 0 }, end);
        for (cutters, 0..) |*cutter, i| {
            var lo: V = .{ -1, -1, -1 };
            var hi: V = .{ 1, 1, 2 };
            lo[axis] = @floatFromInt(i * 2 + 1);
            hi[axis] = lo[axis] + 1;
            cutter.* = try testBox(a, lo, hi);
        }
        const result = (try perforatedBox(a, &budget, host, cutters)) orelse return error.TestUnexpectedResult;
        try expectSolid(a, result, 1538, test_precision);
    }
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
        const solid = close(a, &budget, .{ .verts = verts, .tris = tris }, .exact);
        if (case.volume) |volume| try expectSolid(a, try solid, volume, 1e-9) else try testing.expectError(error.BooleanOperationFailed, solid);
        // One solid alone, from both sides.
        const turned_only: Solid = .{ .verts = case.other.verts, .tris = tris[12..] };
        for (tris[12..]) |*t| for (t) |*id| {
            id.* -= 8;
        };
        const single = close(a, &budget, turned_only, .exact);
        if (case.turn) try testing.expectError(error.BooleanOperationFailed, single) else _ = try single;
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| for (0..3) |axis| for ([_]usize{ 5, 8 }) |corner| {
        // No face uses the last one.
        const verts = try std.mem.concat(a, V, &.{ outside.verts, &.{@splat(0)} });
        verts[corner][axis] = bad;
        var budget: Budget = .{ .scratch = testing.allocator };
        for ([_]Faces{ .exact, .outlined }) |faces| try testing.expectError(error.BooleanOperationFailed, close(a, &budget, .{ .verts = verts, .tris = outside.tris }, faces));
    };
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
        try expectSolid(a, result, 1000 * 200 * 3000 - 500 * depth * 1000, 2 * 1000 * 3000 * test_precision);
    };
}

test "distant material does not coarsen the tolerance" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A slot of a tenth of a millimetre at one end of a beam, and films that
    // thin beside a box a thousand kilometres away.
    for ([_]f64{ 10, 1e3, 1e6 }) |far| {
        const beam = try testBox(a, @splat(0), .{ far, 1, 1 });
        const slot = try testBox(a, .{ 0.5, -1, 0.5 }, .{ 0.5001, 2, 2 });
        var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
        const cut = try evaluate(a, &budget, &.{beam}, &.{slot}, .subtract);
        try testing.expectEqual(28, cut.tris.len);
        try expectSolid(a, cut, far - 0.5 * 0.0001, far * 1e-6);
        const film = try testBox(a, @splat(0), .{ 1, 1, 0.0001 });
        const away = try testBox(a, @splat(far), @splat(far + 1));
        const both = try evaluate(a, &budget, &.{film}, &.{away}, .join);
        try testing.expectEqual(24, both.tris.len);
        try expectSolid(a, both, 1.0001, 1e-6 + far * 1e-9);
    }
}

test "solids just outside each other's bounds stay separate at high aspect ratios" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
    const bar = try testBox(a, .{ -1e4, -1e-4, -1e-4 }, .{ 1e4, 1e-4, 1e-4 });
    // The gap is 15 micrometres.
    const z = 1.15e-4;
    const tetrahedron: Solid = .{
        .verts = &.{ .{ 0, 10, z }, .{ -750, -5, z }, .{ 750, -5, z }, .{ 500, 10, z + 1e-3 } },
        .tris = &.{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 1, 2, 3 }, .{ 2, 0, 3 } },
    };
    try testing.expectEqual(16, (try evaluate(a, &budget, &.{bar}, &.{tetrahedron}, .join)).tris.len);
    try testing.expectEqual(12, (try evaluate(a, &budget, &.{bar}, &.{tetrahedron}, .subtract)).tris.len);
}

test "an interval holds exactly what f32 rounds to its number" {
    var random: std.Random.DefaultPrng = .init(1);
    // Zero, the subnormal ones and their end, powers of two and the largest.
    const special = [_]u32{ 0, 1, 2, 3, 0x7ffffe, 0x7fffff, 0x800000, 0x800001, 0x3f7fffff, 0x3f800000, 0x3f800001, 0x407fffff, 0x40800000, 0x40800001, 0x417fffff, 0x41800000, 0x7f7ffffe, 0x7f7fffff };
    for (0..1000) |i| for ([_]u32{ 0, 1 << 31 }) |sign| {
        const bits = if (i < special.len) special[i] else random.random().uintLessThan(u32, 0x7f800000);
        const x: f32 = @bitCast(bits | sign);
        const all: Interval = .around(x);
        try testing.expect(all.lo < x and x < all.hi);
        for ([_]f64{ all.lo, x, all.hi }) |p| for ([_]f64{ -std.math.inf(f64), p, std.math.inf(f64) }) |side| {
            const near = std.math.nextAfter(f64, p, side);
            const inside = @as(f32, @floatCast(near)) == x;
            try testing.expectEqual(inside, all.meets(.{ .lo = near, .hi = near }, 0));
            // The same along an axis, in either direction.
            const drift: Drift = .init(.{}, .{ 0, x, 0 });
            for ([_]f64{ -1, 1 }) |way| try testing.expectEqual(inside, drift.along(.{ 0, way, 0 }, .{ 0, near, 0 }).meets(.{}, 0));
        };
        // Of what is half way between two numbers, only one takes it.
        try testing.expect(all.meets(all, 0));
        if (bits < 0x7f7fffff) {
            const next: Interval = .around(@bitCast((bits + 1) | sign));
            try testing.expect(all.lo == next.hi or all.hi == next.lo);
            try testing.expect(!all.meets(next, 0) and !next.meets(all, 0));
        }
    };
}

test "a tie belongs to one number, to the last bit unless placing rounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bit = 0x1p-50;
    const Noise = enum { none, host, cutter, sideways, other };
    // Hosts that end half way above an even number, and half way above an odd.
    for ([_]f64{ 4, 4 - 0x1p-22 }, [_]f64{ 4 + 0x1p-22, 4 - 0x1p-23 }, [_]bool{ true, false }) |end, tie, even| {
        for ([_]f64{ -bit, 0, bit }) |off| for (std.enums.values(Noise)) |noise| for ([_]bool{ false, true }) |twice| {
            var host = try testBox(a, .{ -2, -2, 0 }, .{ 2, 2, tie + off });
            // One of its edges lies on the axis, where f32 leaves no other room.
            var cutter = try testBox(a, .{ 0, 0, -20 }, .{ 1, 1, end });
            cutter.rounded = .{};
            var other = try testBox(a, .{ -1.5, -1.5, -1 }, .{ -1, -1, 5 });
            switch (noise) {
                .none => {},
                .host => host.noise = .{ 0, 0, 4 * bit },
                .cutter => cutter.noise = .{ 0, 0, 4 * bit },
                .sideways => cutter.noise = .{ 1e-9, 1e-9, 0 },
                .other => other.noise = @splat(1e-9),
            }
            var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-9 };
            // Both at once, or one after the other.
            const cut = if (twice) (try subtract(a, &budget, (try subtract(a, &budget, host, &.{other})).?, &.{cutter})).? else try evaluate(a, &budget, &.{host}, &.{ cutter, other }, .subtract);
            const through = if (off == 0 or noise == .host or noise == .cutter) even else off < 0;
            try testing.expectEqual(@as(usize, if (through) 52 else 48), cut.tris.len);
            var kept: usize = 0;
            for (cut.verts) |p| kept += @intFromBool(p[2] == end);
            try testing.expectEqual(@as(usize, if (through) 0 else 4), kept);
        };
    }
}

test "a rounded corner moves only as far as rounding moved it there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Cutters that end a micrometre below the top of a cube, or at it but for
    // rounding. One starts far below, one lies across. f32 is coarser than a
    // micrometre at their far ends, but only along their length.
    const far = 20;
    const top = 3.3;
    const cube = try testBox(a, .{ -2, -2, 0 }, .{ 2, 2, top });
    for ([_]f64{ top - 1e-6, @as(f32, top) }, [_]bool{ true, false }) |end, roof| {
        for ([_][2]V{ .{ .{ -1, -1, -far }, .{ 1, 1, end } }, .{ .{ -far, -1, 1 }, .{ far, 1, end } } }, [_]f64{ 2 * 2 * top, 4 * 2 * (top - 1) }, [_]f64{ 4, 8 }) |corners, taken, area| for ([_]f64{ 0, 0.7 }) |angle| {
            var cutter = try testBox(a, corners[0], corners[1]);
            cutter = try turned(a, cutter, 2, angle, @splat(0));
            cutter.rounded = .{ .axes = .{ .{ @cos(angle), @sin(angle), 0 }, .{ -@sin(angle), @cos(angle), 0 }, .{ 0, 0, 1 } } };
            var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-9 };
            const cut = try evaluate(a, &budget, &.{try turned(a, cube, 2, angle, @splat(0))}, &.{cutter}, .subtract);
            const left = 16 * top - taken + if (roof) area * 1e-6 else 0;
            try expectSolid(a, cut, left, 1e-9);
        };
    }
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
    var budget: Budget = .{ .scratch = testing.allocator, .precision = test_precision };
    const tolerance = toleranceOf(&budget, &.{ &.{host}, others });
    const whole = testVolume(host);
    var precision: f64 = 0;
    for (0..1 + others.len) |i| {
        const s = if (i == 0) host else others[i - 1];
        for (s.tris) |t| precision += 2 * tolerance.everywhere * vec.length(vec.cross(vec.sub(s.verts[t[1]], s.verts[t[0]]), vec.sub(s.verts[t[2]], s.verts[t[0]])));
    }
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
            const cutter = try turned(a, box, axis, sign * slope, .{ 1.3, 2 + sign * gap * test_precision, 0.5 });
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

test "winding rays skip disjoint patches of the same tessellation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = a };
    var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .finest, .cell = 1e-8, .op = .subtract, .purpose = .cut };
    const body = try testBox(a, @splat(0), @splat(1));
    const remote = try testBox(a, @splat(20), @splat(21));
    const verts = try std.mem.concat(a, V, &.{ body.verts, remote.verts });
    const tris = try a.alloc(Tri, body.tris.len + 256);
    @memcpy(tris[0..body.tris.len], body.tris);
    for (tris[body.tris.len..], 0..) |*t, i| {
        for (t, remote.tris[i % remote.tris.len]) |*id, j| id.* = j + @as(u32, @intCast(body.verts.len));
    }
    try state.admit(.{ .verts = verts, .tris = tris }, 0);
    try state.assignPlanes();
    try state.outline();
    const bottom = state.faces.items[0].plane;
    try state.divide(bottom);
    budget.work = 100;
    try state.classify(bottom);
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
            for (&shift) |*x| x.* += (r.float(f64) - 0.5) * 4 * test_precision;
            s.* = try turned(a, s.*, 0, 0, shift);
        }
        _ = try expectConsistent(a, solids[0], others);
        // What f32 makes of it is a solid that can be stored, or an error.
        var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-5, .narrow = true };
        const joined = try evaluate(a, &budget, solids[0..1], others, .join);
        const kept = collapsed(a, &budget, joined) catch |err| {
            try testing.expectEqual(error.BooleanOperationFailed, err);
            continue;
        };
        try testing.expect(try storable(a, &budget, kept));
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
            // The same cutter rounded, and a box of which too little is left.
            var rounded = cutter;
            rounded.rounded = .{};
            const box = try testBox(a, @splat(1000), @splat(1002));
            const most = try testBox(a, @splat(999), .{ 1003, 1003, 1001.99998 });
            budget.precision = 1e-6;
            try testing.expect(try removes(a, &budget, box, most));
            const rest = try evaluate(a, &budget, &.{ host, box }, &.{ rounded, most }, .subtract);
            try testing.expect(!try storable(a, &budget, rest));
            try testing.expectEqual(32, (try collapsed(a, &budget, rest)).tris.len);
        }
    };
    try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(testing.allocator, Check.run, .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try testBox(a, @splat(0), @splat(2));
    const cutter = try testBox(a, @splat(1), @splat(3));
    var budget: Budget = .{ .scratch = testing.allocator, .work = 100 };
    try testing.expectError(error.GeometryTooLarge, evaluate(a, &budget, &.{host}, &.{cutter}, .subtract));
}

test "steps around one edge cost every pair of its faces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 1000;
    for ([_]usize{ count * count, count * count - 1 }) |work| {
        var budget: Budget = .{ .scratch = a, .work = work };
        var state: Arrangement = .{ .a = a, .passing = .init(a), .budget = &budget, .tolerance = .init(0, 1), .op = .join, .purpose = .result };
        try state.points.appendSlice(a, &.{ @splat(0), .{ 0, 0, 1 } });
        // Every half plane covers the right side of the edge.
        try state.regions.appendSlice(a, &.{ .{}, .{ .cover = .{ 1, 0 } } });
        for (0..count) |i| {
            const angle = std.math.tau * @as(f64, @floatFromInt(i)) / count;
            try state.planes.append(a, .{ .normal = .{ -@sin(angle), @cos(angle), 0 }, .origin = @splat(0) });
            try state.uses.append(a, .{ .lo = 0, .hi = 1, .plane = @intCast(i), .regions = .{ 0, 1 } });
        }
        if (work < count * count) {
            try testing.expectError(error.GeometryTooLarge, state.measureSteps());
        } else {
            try state.measureSteps();
            try testing.expectEqual(0, budget.work);
        }
    }
}

test "cancelling ends an evaluation at the next check, like missing memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plate = try testBox(a, .{ -20, -20, 0 }, .{ 20, 20, 1 });
    const post = try testPrism(a, 200, .{ 10, 10, 2 });
    var budget: Budget = .{ .scratch = testing.allocator };
    const allowed = budget.work;
    _ = try evaluate(a, &budget, &.{plate}, &.{post}, .subtract);
    try testing.expect(allowed - budget.work > 1 << 16);
    var token: std.atomic.Value(u32) = .init(1);
    cancellation = &token;
    defer cancellation = null;
    budget = .{ .scratch = testing.allocator };
    try testing.expectError(error.OutOfMemory, evaluate(a, &budget, &.{plate}, &.{post}, .subtract));
    try testing.expect(allowed - budget.work < 1 << 15);
}
