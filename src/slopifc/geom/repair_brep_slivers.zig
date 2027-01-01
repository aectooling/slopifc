//! Opt-in re-diagonalization of needle triangles in faceted B-rep shells.
//! A triangle whose tip lies almost on its long edge collapses in f32.
//! Swapping that edge with the triangle across it gives two sound faces on
//! the same four points. No point moves and no outer edge changes.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const IfcFile = parser.IfcFile;
const V = [3]f64;
const Patches = std.AutoHashMapUnmanaged(u64, []const u8);

/// A loop as it will be written, in the direction of the face normal.
const Ring = struct {
    face: u64,
    bound: u64,
    loop: u64,
    refs: []u64,
    points: []V,
    forward: bool,
    /// Range of the reference list within a pending patch of this loop.
    pending: ?[2]usize,
};

const Swap = struct {
    sliver: Ring,
    other: Ring,
    fresh: [2][3]u64,
    uses: u32 = 0,
    blocked: bool = false,
};

// The surface moves by at most the height of the needle, so keep that two
// orders below the finest 3D precision and never above a micrometre.
pub fn tolerance(file: *const IfcFile) ?f64 {
    const unit = @import("../units.zig").resolveLengthStrict(file) orelse return null;
    if (!(unit > 0 and std.math.isFinite(unit))) return null;
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    var precision = std.math.inf(f64);
    while (contexts.next()) |context| {
        const dim = context.valueAt(2) orelse continue;
        if (dim != .integer or dim.integer != 3) continue;
        const p = (context.valueAt(3) orelse return null).asReal() orelse return null;
        if (!(p > 0 and std.math.isFinite(p))) return null;
        precision = @min(precision, p);
    }
    if (!std.math.isFinite(precision)) return null;
    return @min(1e-6 / unit, precision / 100);
}

fn cross(p: [3]V) V {
    return vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]));
}

const Shape = struct { longest: usize, span: f64, height: f64 };

fn measure(p: [3]V) Shape {
    var s: Shape = .{ .longest = 0, .span = 0, .height = 0 };
    for (p, 0..) |a, i| {
        const d = vec.distance(a, p[(i + 1) % 3]);
        if (d > s.span) {
            s.longest = i;
            s.span = d;
        }
    }
    if (s.span > 0) s.height = vec.length(cross(p)) / s.span;
    return s;
}

fn needle(p: [3]V, eps: f64) bool {
    const s = measure(p);
    return s.height > 0 and s.height <= @min(eps, 1e-6 * s.span);
}

fn point(file: *const IfcFile, id: u64) ?V {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 3) return null;
    for (p.c) |x| if (!std.math.isFinite(x)) return null;
    return p.c;
}

fn same(a: V, b: V) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

fn uses(file: *const IfcFile, incoming: []const u32, id: u64) u32 {
    return incoming[file.rowById(id) orelse return 0];
}

/// Screen triangles during the face repair walk, before any splits.
/// Both the bound and loop must be private to be eligible for a swap.
pub fn candidate(file: *const IfcFile, refs: [3]u64, eps: f64) bool {
    var p: [3]V = undefined;
    for (refs, &p) |id, *v| v.* = point(file, id) orelse return false;
    const shape = measure(p);
    if (!(shape.height > 0 and shape.height <= @min(32 * eps, 4e-5 * shape.span))) return false;
    return shape.height <= @min(eps, 1e-6 * shape.span) or seamTipFor(p, eps, shape) != null;
}

fn addRing(file: *const IfcFile, a: std.mem.Allocator, rings: *std.ArrayList(Ring), base: Ring, refs: []const u64) !bool {
    if (refs.len < 3) return false;
    var ring = base;
    ring.refs = try a.dupe(u64, refs);
    if (!ring.forward) std.mem.reverse(u64, ring.refs);
    ring.points = try a.alloc(V, refs.len);
    for (ring.refs, ring.points) |id, *p| p.* = point(file, id) orelse return false;
    try rings.append(a, ring);
    return true;
}

// Read the shell after the planned face splits. A split keeps its bound's
// orientation and writes each part as `((#a,#b,#c))` in the loop's patch.
fn readShell(file: *const IfcFile, a: std.mem.Allocator, faces: []const parser.EntityInstance.Argument, patches: *const Patches) !?[]Ring {
    var rings: std.ArrayList(Ring) = .empty;
    for (faces) |arg| {
        const face = arg.value.asRef() orelse return null;
        // Compound splits may abandon their old bounds. Leave those shells.
        if (patches.contains(face)) return null;
        for (file.faceBoundRefsAt(face) orelse return null) |id| {
            const bound = mapping.faceBoundAt(file, id) orelse return null;
            if (patches.contains(id)) return null;
            var base: Ring = .{ .face = face, .bound = id, .loop = bound.loop_id, .refs = &.{}, .points = &.{}, .forward = bound.forward, .pending = null };
            const text = patches.get(bound.loop_id) orelse {
                if (!try addRing(file, a, &rings, base, file.polyLoopAt(bound.loop_id) orelse return null)) return null;
                continue;
            };
            var pos: usize = 0;
            var found = false;
            while (std.mem.indexOfPos(u8, text, pos, "((")) |open| {
                const end = std.mem.indexOfPos(u8, text, open, "))") orelse return null;
                pos = end + 2;
                var refs: std.ArrayList(u64) = .empty;
                var parts = std.mem.splitScalar(u8, text[open + 2 .. end], ',');
                while (parts.next()) |part| {
                    if (part.len < 2 or part[0] != '#') return null;
                    try refs.append(a, std.fmt.parseInt(u64, part[1..], 10) catch return null);
                }
                if (refs.items.len == 1) continue; // A new face's bound.
                base.pending = .{ open + 2, end };
                if (!try addRing(file, a, &rings, base, refs.items)) return null;
                found = true;
            }
            if (!found) return null;
        }
    }
    return rings.items;
}

// Find the swap for one needle, if all edges involved are unambiguous in
// this shell. Positions, not point IDs, decide whether two edges coincide.
fn plan(rings: []const Ring, index: usize, eps: f64) ?Swap {
    const sliver = rings[index];
    const shape = measure(sliver.points[0..3].*);
    const i = shape.longest;
    const u, const v, const c = .{ i, (i + 1) % 3, (i + 2) % 3 };
    const p = sliver.points;
    var mate: ?usize = null;
    var corner: usize = 0;
    for (rings, 0..) |ring, j| {
        if (j == index) continue;
        for (ring.points, 0..) |x, k| {
            const y = ring.points[(k + 1) % ring.points.len];
            if (same(x, p[u]) and same(y, p[v])) return null;
            if (!same(x, p[v]) or !same(y, p[u])) continue;
            if (mate != null) return null;
            mate = j;
            corner = (k + 2) % ring.points.len;
        }
    }
    const other = rings[mate orelse return null];
    if (other.refs.len != 3 or other.loop == sliver.loop) return null;
    const d = other.points[corner];
    // The new diagonal may not meet an edge already used by this shell.
    for (rings) |ring| for (ring.points, 0..) |x, k| {
        const y = ring.points[(k + 1) % ring.points.len];
        if ((same(x, p[c]) and same(y, d)) or (same(x, d) and same(y, p[c]))) return null;
    };
    const base = cross(other.points[0..3].*);
    const area = vec.length(base);
    if (!(area > 0 and std.math.isFinite(area))) return null;
    const normal = vec.scale(base, 1 / area);
    if (!(@abs(vec.dot(normal, vec.sub(p[c], p[u]))) <= eps)) return null;
    // Both results must be well shaped and face the neighbour's way. That
    // also puts the tip strictly between the ends of the long edge.
    for ([_][3]V{ .{ p[u], d, p[c] }, .{ d, p[v], p[c] } }) |t| {
        const s = measure(t);
        const n = cross(t);
        if (!(s.height > 100 * eps and s.height > 1e-3 * s.span and
            vec.dot(normal, n) >= (1 - 1e-6) * vec.length(n))) return null;
    }
    const tip = sliver.refs[c];
    const far = other.refs[corner];
    return .{ .sliver = sliver, .other = other, .fresh = .{ .{ sliver.refs[u], far, tip }, .{ far, sliver.refs[v], tip } } };
}

fn format(a: std.mem.Allocator, ring: Ring, t: [3]u64, patches: *const Patches) ![]const u8 {
    const x, const z = if (ring.forward) .{ t[0], t[2] } else .{ t[2], t[0] };
    const range = ring.pending orelse return std.fmt.allocPrint(a, "((#{d},#{d},#{d}))", .{ x, t[1], z });
    const text = patches.get(ring.loop).?;
    return std.fmt.allocPrint(a, "{s}#{d},#{d},#{d}{s}", .{ text[0..range[0]], x, t[1], z, text[range[1]..] });
}

// Two triangles meet at the end of a densely subdivided crease. A very
// short first segment can leave a needle on each side of the crease. Extend
// both triangles to the same existing sample, shortening the two polygons
// behind them. All four faces and the outside boundary stay in place.
const Tip = struct { start: usize, joint: usize };

fn seamTip(p: [3]V, eps: f64) ?Tip {
    return seamTipFor(p, eps, measure(p));
}

fn seamTipFor(p: [3]V, eps: f64, shape: Shape) ?Tip {
    const j = (shape.longest + 2) % 3;
    const a = shape.longest;
    const b = (a + 1) % 3;
    const i = if (vec.distance(p[a], p[j]) < vec.distance(p[b], p[j])) a else b;
    const len = vec.distance(p[i], p[j]);
    if (!(shape.height > 0 and shape.height <= @min(32 * eps, 4e-5 * shape.span) and len > eps and len <= 200 * eps)) return null;
    return .{ .start = i, .joint = j };
}

const Side = struct {
    tri: Ring,
    polygon: Ring,
    joint: usize,
    forward: bool,

    fn at(self: Side, step: usize) usize {
        const n = self.polygon.refs.len;
        return (self.joint + (if (self.forward) step else n - step)) % n;
    }

    // Traverse from the triangle along the crease, irrespective of winding.
    fn find(tri: Ring, polygons: [2]Ring, start: u64, joint: u64) ?Side {
        const k = std.mem.indexOfScalar(u64, tri.refs, joint) orelse return null;
        const forward = tri.refs[(k + 2) % 3] == start;
        if (!forward and tri.refs[(k + 1) % 3] != start) return null;
        const outside = tri.refs[(k + (if (forward) @as(usize, 1) else 2)) % 3];
        for (polygons) |ring| {
            const i = std.mem.indexOfScalar(u64, ring.refs, joint) orelse return null;
            const side = Side{ .tri = tri, .polygon = ring, .joint = i, .forward = forward };
            if (ring.refs[side.at(ring.refs.len - 1)] == outside) return side;
        }
        return null;
    }

    fn safe(self: Side, steps: usize, eps: f64, gain: f64) bool {
        const r = self.polygon;
        const prev = r.points[self.at(r.refs.len - 1)];
        const end = r.points[self.at(steps)];
        const joint = r.points[self.joint];
        const n = vec.newellUnitNormal(r.points) orelse return false;
        const normal = if (self.forward) n else vec.scale(n, -1);
        // The new diagonal must lie inside a planar polygon. It must
        // separate the old samples from every retained corner.
        const axis = vec.cross(normal, vec.sub(end, prev));
        for (0..r.refs.len - 1) |i| {
            const delta = vec.sub(r.points[self.at(i)], prev);
            if (!(@abs(vec.dot(delta, normal)) <= eps * 0.01)) return false;
            if (i < steps and !(vec.dot(delta, axis) < 0)) return false;
            if (i > steps and !(vec.dot(delta, axis) > 0)) return false;
        }
        var fresh = self.tri.points[0..3].*;
        for (&fresh) |*p| if (same(p.*, joint)) {
            p.* = end;
        };
        const old = cross(self.tri.points[0..3].*);
        const new = cross(fresh);
        const cosine = @cos(std.math.pi / 360.0);
        if (!(vec.dot(old, new) >= cosine * vec.length(old) * vec.length(new) and
            vec.dot(new, n) >= cosine * vec.length(new))) return false;
        return measure(fresh).height > @max(gain * measure(self.tri.points[0..3].*).height, 50 * eps);
    }

    fn write(self: Side, a: std.mem.Allocator, steps: usize, patches: *Patches) !void {
        const ring = self.polygon;
        var t = self.tri.refs[0..3].*;
        for (&t) |*id| if (id.* == ring.refs[self.joint]) {
            id.* = ring.refs[self.at(steps)];
        };
        try patches.put(a, self.tri.loop, try format(a, self.tri, t, patches));
        var out = std.Io.Writer.Allocating.init(a);
        try out.writer.writeAll("((");
        const count = ring.refs.len - steps;
        for (0..count) |i| {
            if (i != 0) try out.writer.writeByte(',');
            const k = if (self.forward == ring.forward) steps + i else ring.refs.len - 1 - i;
            try out.writer.print("#{d}", .{ring.refs[self.at(k)]});
        }
        try out.writer.writeAll("))");
        try patches.put(a, ring.loop, out.written());
    }
};

fn extendSeam(file: *const IfcFile, a: std.mem.Allocator, incoming: []const u32, rings: []const Ring, tri: Ring, tip: Tip, eps: f64, patches: *Patches, claims: *const std.AutoHashMapUnmanaged(u64, u64)) !bool {
    const start = tri.refs[tip.start];
    const joint = tri.refs[tip.joint];
    if (uses(file, incoming, joint) != 4) return false;
    var mate: ?Ring = null;
    var polygons: [2]Ring = undefined;
    var count: usize = 0;
    for (rings) |ring| {
        if (std.mem.indexOfScalar(u64, ring.refs, joint) == null) continue;
        if (patches.contains(ring.loop) or claims.contains(ring.loop) or file.faceBoundRefsAt(ring.face).?.len != 1 or
            !file.byId(ring.face).?.isType("IFCFACE")) return false;
        for ([_]u64{ ring.face, ring.bound, ring.loop }) |id| if (uses(file, incoming, id) != 1) return false;
        if (ring.loop == tri.loop) continue;
        if (ring.refs.len == 3) {
            if (mate != null) return false;
            mate = ring;
        } else {
            if (count == 2 or ring.refs.len < 5 or ring.refs.len > 32) return false;
            polygons[count] = ring;
            count += 1;
        }
    }
    if (count != 2) return false;
    const left = Side.find(tri, polygons, start, joint) orelse return false;
    const right = Side.find(mate orelse return false, polygons, start, joint) orelse return false;
    if (left.forward == right.forward or left.polygon.loop == right.polygon.loop) return false;
    const p = tri.points[tip.start];
    const limit = @min(left.polygon.refs.len, right.polygon.refs.len) - 3;
    var steps: usize = 0;
    while (steps < limit) {
        const ref = left.polygon.refs[left.at(steps + 1)];
        if (ref != right.polygon.refs[right.at(steps + 1)] or uses(file, incoming, ref) != 2) break;
        steps += 1;
    }
    if (steps < 2) return false;
    // The full run must already follow the chord from the first vertex
    // to the retained sample. Reject even slight backtracking.
    const edge = vec.sub(left.polygon.points[left.at(steps)], p);
    const length = vec.length(edge);
    if (!(length <= 1000 * eps)) return false;
    var last: f64 = 0;
    for (0..steps) |k| {
        const d = vec.sub(left.polygon.points[left.at(k)], p);
        const offset = vec.dot(d, edge);
        if (!(offset > last and offset < length * length and vec.length(vec.cross(d, edge)) <= 0.25 * eps * length)) return false;
        last = offset;
    }
    if (!left.safe(steps, eps, 3) or !right.safe(steps, eps, 1)) return false;
    // A second point ID could still reference a sample by position.
    for (rings) |ring| for (ring.points, ring.refs) |v, id| {
        for (0..steps + 1) |k| {
            const j = left.at(k);
            if (id != left.polygon.refs[j] and same(v, left.polygon.points[j])) return false;
        }
    };
    try left.write(a, steps, patches);
    try right.write(a, steps, patches);
    return true;
}

/// Call once all planned splits and edge divisions are in `patches`.
/// Returns the number of swapped edges. `allocator` must be an arena.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, incoming: []const u32, patches: *Patches, seams: *usize, shells: []const u64, eps: f64) !usize {
    var swaps: std.AutoArrayHashMapUnmanaged(u64, Swap) = .empty;
    // One swap per loop. A rejected swap keeps its claim, which only makes
    // the plan more cautious.
    var claims: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    for (shells) |id| {
        const shell = file.byId(id) orelse continue;
        if (!shell.isType("IFCCLOSEDSHELL") or shell.args.len != 1 or uses(file, incoming, shell.id) != 1) continue;
        const faces = shell.listAt(0) orelse continue;
        var arena = std.heap.ArenaAllocator.init(file.allocator);
        defer arena.deinit();
        const rings = try readShell(file, arena.allocator(), faces, patches) orelse continue;
        var diagonals: std.ArrayList([2]V) = .empty;
        var tried: usize = 0;
        each: for (rings, 0..) |ring, i| {
            if (ring.refs.len != 3 or ring.pending != null or !needle(ring.points[0..3].*, eps)) continue;
            // Each attempt scans the shell. Bound the work on bad input.
            tried += 1;
            if (tried > 64) break;
            var swap = plan(rings, i, eps) orelse continue;
            const count = uses(file, incoming, ring.face);
            if (count == 0 or count == std.math.maxInt(u32) or uses(file, incoming, swap.other.face) != count) continue;
            for ([_]Ring{ swap.sliver, swap.other }) |r| {
                // The face may have only this bound, and nothing else may
                // refer to either record.
                if (file.faceBoundRefsAt(r.face).?.len != 1 or uses(file, incoming, r.bound) != 1 or uses(file, incoming, r.loop) != 1) continue :each;
                const claim = try claims.getOrPutValue(allocator, r.loop, ring.face);
                if (claim.value_ptr.* != ring.face) continue :each;
            }
            const ends = [2]V{ point(file, swap.fresh[0][1]).?, point(file, swap.fresh[0][2]).? };
            for (diagonals.items) |e| {
                if ((same(e[0], ends[0]) and same(e[1], ends[1])) or (same(e[0], ends[1]) and same(e[1], ends[0]))) continue :each;
            }
            try diagonals.append(arena.allocator(), ends);
            // Every shell sharing these faces must agree on the same swap.
            const entry = try swaps.getOrPut(allocator, ring.face);
            if (!entry.found_existing) {
                swap.sliver.refs = &.{};
                swap.sliver.points = &.{};
                swap.other.refs = &.{};
                swap.other.points = &.{};
                entry.value_ptr.* = swap;
            } else if (!std.meta.eql(entry.value_ptr.fresh, swap.fresh) or entry.value_ptr.other.loop != swap.other.loop or
                !std.meta.eql(entry.value_ptr.other.pending, swap.other.pending)) entry.value_ptr.blocked = true;
            entry.value_ptr.uses += 1;
        }
        var attempts: usize = 0;
        for (rings) |ring| {
            if (ring.refs.len != 3 or patches.contains(ring.loop)) continue;
            const tip = seamTip(ring.points[0..3].*, eps) orelse continue;
            if (uses(file, incoming, ring.refs[tip.joint]) != 4) continue;
            if (attempts == 16) break;
            attempts += 1;
            if (try extendSeam(file, allocator, incoming, rings, ring, tip, eps, patches, &claims)) seams.* += 1;
        }
    }
    var changed: usize = 0;
    for (swaps.keys(), swaps.values()) |face, swap| {
        if (swap.blocked or swap.uses != uses(file, incoming, face)) continue;
        const first = try format(allocator, swap.sliver, swap.fresh[0], patches);
        const second = try format(allocator, swap.other, swap.fresh[1], patches);
        try patches.put(allocator, swap.sliver.loop, first);
        try patches.put(allocator, swap.other.loop, second);
        changed += 1;
    }
    return changed;
}

// A flat kite with the tip #4 almost on the long edge #1-#2.
fn fixture(comptime mate: []const u8, comptime extra: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#90=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);#91=IFCUNITASSIGNMENT((#90));",
        "#92=IFCPROJECT('0YvctVUKr0kugbFTf53O9L',$,'p',$,$,$,$,(#93),#91);",
        "#93=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,$,$);",
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((400.,0.,0.));",
        "#3=IFCCARTESIANPOINT((200.,-60.,0.));#4=IFCCARTESIANPOINT((190.,0.00000006,0.));",
        "#5=IFCCARTESIANPOINT((200.,-60.,-50.));",
        "#10=IFCPOLYLOOP((#1,#2,#4));#11=IFCFACEOUTERBOUND(#10,.T.);#12=IFCFACE((#11));",
        mate,
        "#22=IFCFACE((#21));#30=IFCCLOSEDSHELL((#12,#22));#31=IFCFACETEDBREP(#30);",
        extra,
    });
}

const plain = "#20=IFCPOLYLOOP((#2,#1,#3));#21=IFCFACEOUTERBOUND(#20,.T.);";

fn check(source: []const u8, pending: ?[]const u8, expected: usize, first: []const u8, second: []const u8) !void {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, source, "needle");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const incoming = try @import("repair_patch.zig").references(&file, arena.allocator(), null);
    var patches: Patches = .empty;
    if (pending) |text| try patches.put(arena.allocator(), 20, text);
    var seams: usize = 0;
    var shells: std.ArrayList(u64) = .empty;
    var solids = file.byType("IFCFACETEDBREP");
    while (solids.next()) |solid| try shells.append(arena.allocator(), solid.refIdAt(0).?);
    try std.testing.expectEqual(expected, try collect(&file, arena.allocator(), incoming, &patches, &seams, shells.items, tolerance(&file).?));
    if (expected == 0) {
        try std.testing.expectEqual(@as(u32, @intFromBool(pending != null)), patches.count());
        return;
    }
    try std.testing.expectEqual(2, patches.count());
    try std.testing.expectEqualStrings(first, patches.get(10).?);
    try std.testing.expectEqualStrings(second, patches.get(20).?);
}

test "needle swaps its long edge and keeps the winding of both bounds" {
    try check(comptime fixture(plain, ""), null, 1, "((#1,#3,#4))", "((#3,#2,#4))");
    try check(comptime fixture("#20=IFCPOLYLOOP((#3,#1,#2));#21=IFCFACEOUTERBOUND(#20,.F.);", ""), null, 1, "((#1,#3,#4))", "((#4,#2,#3))");
}

test "needle swaps with one part of a pending split" {
    const quad = "#20=IFCPOLYLOOP((#2,#1,#5,#3));#21=IFCFACEOUTERBOUND(#20,.T.);";
    const tail = ";\n#102=IFCFACE((#101));\n#101=IFCFACEOUTERBOUND(#100,.T.);\n#100=IFCPOLYLOOP";
    try check(comptime fixture(quad, ""), "((#1,#5,#3))" ++ tail ++ "((#2,#1,#3))", 1, "((#1,#3,#4))", "((#1,#5,#3))" ++ tail ++ "((#3,#2,#4))");
    // Unsplit, the neighbour is not a triangle.
    try check(comptime fixture(quad, ""), null, 0, "", "");
}

test "needle is swapped once when two shells share both faces" {
    try check(comptime fixture(plain, "#40=IFCCLOSEDSHELL((#22,#12));#41=IFCFACETEDBREP(#40);"), null, 1, "((#1,#3,#4))", "((#3,#2,#4))");
}

test "needle stays when its surroundings are shared, styled, folded or bent" {
    const add = "#50=IFCFACEOUTERBOUND(#49,.T.);#51=IFCFACE((#50));#52=IFCCLOSEDSHELL((#12,#22,#51));#53=IFCFACETEDBREP(#52);";
    inline for (.{
        "#40=IFCSTYLEDITEM(#12,(),$);",
        "#40=IFCSTYLEDITEM(#22,(),$);",
        "#40=IFCFACEBOUND(#20,.T.);",
        "#40=IFCFACE((#11));",
        "#40=IFCOPENSHELL((#12,#22));",
        "#40=IFCCLOSEDSHELL((#12));#41=IFCFACETEDBREP(#40);",
        // The second shell already uses the long edge, then the diagonal,
        // the latter through a different point record.
        "#49=IFCPOLYLOOP((#1,#2,#5));" ++ add,
        "#48=IFCCARTESIANPOINT((200.,-60.,-0.));#49=IFCPOLYLOOP((#4,#48,#5));" ++ add,
    }) |extra| try check(comptime fixture(plain, extra), null, 0, "", "");
    // Same winding, a fold along the long edge, and a repeated corner.
    inline for (.{ "(#1,#2,#3)", "(#2,#1,#5)", "(#2,#1,#1)" }, .{ 0, 1, 0 }) |refs, expected| {
        const mate = "#20=IFCPOLYLOOP(" ++ refs ++ ");#21=IFCFACEOUTERBOUND(#20,.T.);";
        try check(comptime fixture(mate, ""), null, expected, "((#1,#5,#4))", "((#5,#2,#4))");
    }
}

test "repair-geometry finds a shared needle alongside an ordinary shell and leaves repair-faces unchanged" {
    const a = std.testing.allocator;
    const extra =
        "#40=IFCCLOSEDSHELL((#22,#12));#41=IFCFACETEDBREP(#40);" ++
        "#50=IFCPOLYLOOP((#1,#2,#5));#51=IFCFACEOUTERBOUND(#50,.T.);#52=IFCFACE((#51));" ++
        "#53=IFCCLOSEDSHELL((#52));#54=IFCFACETEDBREP(#53);";
    const source = comptime fixture(plain, extra);
    var file = try parser.parseBytes(a, source, "shared needle");
    defer file.deinit();
    const faces = @import("repair_faces.zig");
    var narrow = std.Io.Writer.Allocating.init(a);
    defer narrow.deinit();
    try std.testing.expectEqual(0, (try faces.write(&file, &narrow.writer)).brep_diagonals);
    try std.testing.expectEqualStrings(source, narrow.written());
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try std.testing.expectEqual(1, (try faces.rewrite(&file, &out.writer, true)).brep_diagonals);
    var repaired = try parser.parseBytes(a, out.written(), "swapped");
    defer repaired.deinit();
    try std.testing.expectEqualSlices(u64, &.{ 1, 3, 4 }, repaired.polyLoopAt(10).?);
    try std.testing.expectEqualSlices(u64, &.{ 3, 2, 4 }, repaired.polyLoopAt(20).?);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 5 }, repaired.polyLoopAt(50).?);
    var again = std.Io.Writer.Allocating.init(a);
    defer again.deinit();
    try std.testing.expectEqual(0, (try faces.rewrite(&repaired, &again.writer, true)).brep_diagonals);
    try std.testing.expectEqualStrings(out.written(), again.written());
}
