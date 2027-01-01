//! Opt-in correction of thin, already triangulated IfcPolygonalFaceSets.
//! Work in source precision. Matching near-duplicate seam points here never
//! rewrites the shared coordinate list or welds the rest of the mesh.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const vec = @import("vec.zig");
const File = parser.IfcFile;
const Entity = parser.EntityInstance.EntityInstance;
const V = [3]f64;
const Tri = [3]u32;
const Face = struct {
    id: u64,
    t: Tri,
    state: enum { original, swapped, removed } = .original,
};

// Triangles below `thin_aspect` (height / longest edge) are candidates.
// New triangles must exceed `min_aspect`, well clear of that limit.
const thin_aspect = 1e-4;
const min_aspect = 1e-3;

pub const Limits = struct {
    seam: f64,
    height: f64,

    pub fn resolve(file: *const File) ?Limits {
        const unit = @import("../units.zig").resolveLengthStrict(file) orelse return null;
        if (!(unit > 0 and std.math.isFinite(unit))) return null;
        // The set can be reused by different representations. Respect
        // the finest explicit 3D precision, independently of repair-faces.
        var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
        var precision = std.math.inf(f64);
        while (contexts.next()) |ctx| {
            const dim = ctx.valueAt(2) orelse continue;
            if (dim != .integer or dim.integer != 3) continue;
            const p = (ctx.valueAt(3) orelse return null).asReal() orelse return null;
            if (!(p > 0 and std.math.isFinite(p))) return null;
            precision = @min(precision, p);
        }
        if (!std.math.isFinite(precision)) return null;
        return .{ .seam = @min(1e-6 / unit, precision / 100), .height = @min(1e-5 / unit, precision / 10) };
    }
};

fn area(points: []const V, t: Tri) V {
    const p = points[t[0]];
    return vec.cross(vec.sub(points[t[1]], p), vec.sub(points[t[2]], p));
}

fn longest(points: []const V, t: Tri) usize {
    var best: usize = 0;
    var span: f64 = 0;
    for (t, 0..) |a, i| {
        const v = vec.sub(points[a], points[t[(i + 1) % 3]]);
        const d = vec.dot(v, v);
        if (d > span) {
            best = i;
            span = d;
        }
    }
    return best;
}

fn rotate(t: Tri, i: usize) Tri {
    return .{ t[i], t[(i + 1) % 3], t[(i + 2) % 3] };
}

fn height(points: []const V, t: Tri) f64 {
    const p = rotate(t, longest(points, t));
    return vec.length(area(points, p)) / vec.distance(points[p[0]], points[p[1]]);
}

/// Longest edge, and the height over it.
pub const Shape = struct {
    span: f64,
    height: f64,

    pub fn of(points: []const V, t: Tri) Shape {
        const r = rotate(t, longest(points, t));
        const span = vec.distance(points[r[0]], points[r[1]]);
        // A face collapsed to one position has no edge to repair across.
        return .{ .span = span, .height = if (span == 0) 0 else vec.length(area(points, r)) / span };
    }

    pub fn thin(self: Shape, limits: Limits) bool {
        return self.height <= @min(limits.height, thin_aspect * self.span);
    }
};

fn near(p: V, q: V, tolerance: f64) bool {
    const v = vec.sub(p, q);
    return vec.dot(v, v) <= tolerance * tolerance;
}

fn viable(points: []const V, t: Tri, limits: Limits) bool {
    return height(points, t) > limits.height;
}

// Other faces along a thin triangle's longest edge. `with` runs in the
// same direction and `against` is rotated to start on the shared edge.
const Base = struct {
    t: Tri,
    span: f64,
    h: f64,
    forward: usize = 0,
    reverse: usize = 0,
    tip_uses: usize = 0,
    with: usize = 0,
    with_face: Tri = undefined,
    opposite: usize = 0,
    against: Tri = undefined,

    fn find(points: []const V, faces: []const Face, i: usize, eps: f64) ?Base {
        const t = rotate(faces[i].t, longest(points, faces[i].t));
        const u, const v, const c = t;
        if (@min(vec.distance(points[u], points[c]), vec.distance(points[v], points[c])) <= 4 * eps) return null;
        var base: Base = .{ .t = t, .span = vec.distance(points[u], points[v]), .h = height(points, t) };
        for (faces, 0..) |f, j| {
            if (j == i or f.state == .removed) continue;
            for (f.t, 0..) |x, k| {
                const y = f.t[(k + 1) % 3];
                if (near(points[x], points[c], eps)) base.tip_uses += 1;
                if (near(points[x], points[u], eps) and near(points[y], points[v], eps)) {
                    base.forward += 1;
                    base.with = j;
                    base.with_face = rotate(f.t, k);
                }
                if (near(points[x], points[v], eps) and near(points[y], points[u], eps)) {
                    base.reverse += 1;
                    base.opposite = j;
                    base.against = rotate(f.t, k);
                }
            }
        }
        return base;
    }
};

// A dangling collinear fin has a private tip, two free sides, and a base
// already paired in both directions by two sound faces without the fin.
fn isFin(points: []const V, faces: []const Face, i: usize, limits: Limits) bool {
    const eps = limits.seam;
    const base = Base.find(points, faces, i, eps) orelse return false;
    if (base.forward != 1 or base.reverse != 1 or base.tip_uses != 0 or base.with == base.opposite) return false;
    if (base.h > @min(eps, 1e-11 * base.span)) return false;
    const p = base.with_face;
    const q = base.against;
    // Both can be close to the fin, yet too far apart to meet without it.
    return near(points[p[0]], points[q[1]], eps) and near(points[p[1]], points[q[0]], eps) and
        viable(points, p, limits) and viable(points, q, limits);
}

const Swap = struct {
    thin: usize,
    opposite: usize,
    pair: [2]Tri,
    diagonal: [2]u32,

    fn conflicts(self: Swap, other: Swap, points: []const V, eps: f64) bool {
        if (self.opposite == other.opposite) return true;
        const c, const d = self.diagonal;
        const x, const y = other.diagonal;
        return (near(points[c], points[x], eps) and near(points[d], points[y], eps)) or
            (near(points[c], points[y], eps) and near(points[d], points[x], eps));
    }
};

fn planSwap(points: []const V, faces: []const Face, i: usize, limits: Limits) ?Swap {
    const eps = limits.seam;
    const base = Base.find(points, faces, i, eps) orelse return null;
    if (base.reverse != 1 or base.forward != 0) return null;
    const u, const v, const c = base.t;
    const a, const b, const d = base.against;
    if (vec.distance(points[c], points[d]) <= 4 * eps) return null;
    // Reject a duplicate diagonal. Reusing the sound face's endpoints
    // must never tear an exactly matched edge on the other two sides.
    for (faces, 0..) |f, j| {
        if (j == i or j == base.opposite or f.state == .removed) continue;
        for (f.t, 0..) |x, k| {
            if (!near(points[x], points[c], eps)) continue;
            for ([_]u32{ f.t[(k + 1) % 3], f.t[(k + 2) % 3] }) |y| {
                if (near(points[y], points[d], eps)) return null;
                if (u != b and (y == u or (near(points[y], points[u], eps) and !near(points[y], points[b], eps)))) return null;
                if (v != a and (y == v or (near(points[y], points[v], eps) and !near(points[y], points[a], eps)))) return null;
            }
        }
    }
    if (!viable(points, base.against, limits)) return null;
    const normal = vec.scale(area(points, base.against), 1 / vec.length(area(points, base.against)));
    if (!(@abs(vec.dot(normal, vec.sub(points[c], points[a]))) <= eps)) return null;
    // A meaningful old triangle must already face the same way. Below
    // seam precision its normal can be almost arbitrary after rounding.
    const old = area(points, base.t);
    const cosine = @cos(std.math.pi / 360.0);
    if (base.h > eps and !(vec.dot(normal, old) >= cosine * vec.length(old))) return null;
    const pair = [2]Tri{ .{ b, d, c }, .{ d, a, c } };
    for (pair) |fresh| {
        const n = area(points, fresh);
        const k = longest(points, fresh);
        const span = vec.distance(points[fresh[k]], points[fresh[(k + 1) % 3]]);
        if (!(height(points, fresh) > @max(4 * base.h, limits.height, min_aspect * span) and
            vec.dot(normal, n) >= cosine * vec.length(n))) return null;
    }
    return .{ .thin = i, .opposite = base.opposite, .pair = pair, .diagonal = .{ c, d } };
}

pub const Removed = std.AutoHashMapUnmanaged(u64, void);

pub const Stats = struct {
    fins: usize = 0,
    diagonals: usize = 0,
    /// Triangulated sets with thin triangles that were left untouched
    /// because at least one could not be corrected safely.
    refused_sets: usize = 0,
};

const Args = std.AutoHashMapUnmanaged(u64, []const u8);

pub fn collect(file: *const File, allocator: std.mem.Allocator, incoming: []const u32, patches: *Args, removed: *Removed) !Stats {
    var stats: Stats = .{};
    var sets = file.byType("IFCPOLYGONALFACESET");
    var set = sets.next() orelse return stats;
    const limits = Limits.resolve(file) orelse return stats;
    // Only shape references and whole-item styles are independent of
    // face order. In particular, honour indexed colour and texture maps.
    var uses: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer uses.deinit(file.allocator);
    var reps = file.byType("IFCSHAPEREPRESENTATION");
    while (reps.next()) |rep| {
        for (rep.listAt(3) orelse continue) |arg| {
            const id = arg.value.asRef() orelse continue;
            const item = file.byId(id) orelse continue;
            if (!item.isType("IFCPOLYGONALFACESET")) continue;
            (try uses.getOrPutValue(file.allocator, id, 0)).value_ptr.* +|= 1;
        }
    }
    var styles = file.byType("IFCSTYLEDITEM");
    while (styles.next()) |style| {
        const id = style.refIdAt(0) orelse continue;
        if (uses.getPtr(id)) |count| count.* +|= 1;
    }
    // Sets can share one large point list, so parse a shared list once.
    var shared_arena = std.heap.ArenaAllocator.init(file.allocator);
    defer shared_arena.deinit();
    var shared: Shared = .{ .a = shared_arena.allocator() };
    while (true) : (set = sets.next() orelse break) {
        const count = uses.get(set.id) orelse 0;
        const owned = count != 0 and count != std.math.maxInt(u32) and incoming[file.rowById(set.id).?] == count;
        var arena = std.heap.ArenaAllocator.init(file.allocator);
        defer arena.deinit();
        const faces = switch (try repairSet(file, set, incoming, arena.allocator(), &shared, limits, owned)) {
            .unchanged => continue,
            .refused => {
                stats.refused_sets += 1;
                continue;
            },
            .repaired => |faces| faces,
        };
        var dropped: usize = 0;
        var swaps: usize = 0;
        for (faces) |f| switch (f.state) {
            .original => {},
            .removed => {
                try removed.put(allocator, f.id, {});
                dropped += 1;
            },
            .swapped => {
                try patches.put(allocator, f.id, try std.fmt.allocPrint(allocator, "(({d},{d},{d}))", .{ f.t[0] + 1, f.t[1] + 1, f.t[2] + 1 }));
                swaps += 1;
            },
        };
        if (dropped > 0) {
            // Fins are only removed when Closed is omitted. Swaps leave the
            // set record alone, so an explicit flag keeps its spelling.
            var draft = std.Io.Writer.Allocating.init(allocator);
            try draft.writer.print("(#{d},$,(", .{set.refIdAt(0).?});
            var first = true;
            for (faces) |f| {
                if (f.state == .removed) continue;
                if (!first) try draft.writer.writeByte(',');
                try draft.writer.print("#{d}", .{f.id});
                first = false;
            }
            try draft.writer.writeAll("),$)");
            try patches.put(allocator, set.id, draft.written());
        }
        stats.fins += dropped;
        stats.diagonals += swaps / 2;
    }
    return stats;
}

pub const Shared = struct {
    a: std.mem.Allocator,
    lists: std.AutoHashMapUnmanaged(u64, ?[]const V) = .empty,

    pub fn points(self: *Shared, file: *const File, id: u64, incoming: []const u32, scratch: std.mem.Allocator) !?[]const V {
        const row = file.rowById(id) orelse return null;
        if (incoming[row] <= 1) return readPoints(file, id, scratch);
        if (self.lists.get(id)) |known| return known;
        const parsed = try readPoints(file, id, self.a);
        try self.lists.put(self.a, id, parsed);
        return parsed;
    }
};

fn readPoints(file: *const File, id: u64, a: std.mem.Allocator) !?[]const V {
    const list = file.byId(id) orelse return null;
    if (!list.isType("IFCCARTESIANPOINTLIST3D")) return null;
    const coords = list.listAt(0) orelse return null;
    if (coords.len < 4 or coords.len > std.math.maxInt(u32)) return null;
    const points = try a.alloc(V, coords.len);
    for (coords, points) |arg, *p| {
        const row = arg.value.asList() orelse return null;
        if (row.len != 3) return null;
        for (row, p) |val, *x| {
            x.* = val.value.asReal() orelse return null;
            if (!std.math.isFinite(x.*)) return null;
        }
    }
    return points;
}

const Outcome = union(enum) {
    /// No thin triangles, or not a plain triangulated set.
    unchanged,
    refused,
    repaired: []const Face,
};

// Plan the entire set before changing any records. Each replacement is
// taller than the eligibility limit, so a second repair leaves it alone.
fn repairSet(file: *const File, set: Entity, incoming: []const u32, a: std.mem.Allocator, shared: *Shared, limits: Limits, owned: bool) !Outcome {
    if (set.args.len != 4 or set.args[3].value != .omitted) return .unchanged;
    const closed_omitted = switch (set.args[1].value) {
        .omitted => true,
        .enum_ => |flag| explicit: {
            const name = std.mem.trim(u8, flag, ".");
            if (!std.ascii.eqlIgnoreCase(name, "T") and !std.ascii.eqlIgnoreCase(name, "F")) return .unchanged;
            break :explicit false;
        },
        else => return .unchanged,
    };
    const members = set.listAt(2) orelse return .unchanged;
    if (members.len < 2) return .unchanged;
    const points = try shared.points(file, set.refIdAt(0) orelse return .unchanged, incoming, a) orelse return .unchanged;
    const faces = try a.alloc(Face, members.len);
    var candidates: std.ArrayList(usize) = .empty;
    var allowed = owned;
    const capacity = @min(64, 2_000_000 / members.len);
    for (members, faces, 0..) |arg, *f, i| {
        const id = arg.value.asRef() orelse return .unchanged;
        const raw = file.byId(id) orelse return .unchanged;
        if (!raw.isType("IFCINDEXEDPOLYGONALFACE") or raw.args.len != 1) return .unchanged;
        if (incoming[file.rowById(id).?] != 1) allowed = false;
        const indices = raw.listAt(0) orelse return .unchanged;
        if (indices.len != 3) return .unchanged;
        f.* = .{ .id = id, .t = undefined };
        for (indices, &f.t) |ix, *p| {
            if (ix.value != .integer or ix.value.integer <= 0 or ix.value.integer > points.len) return .unchanged;
            p.* = @intCast(ix.value.integer - 1);
        }
        const shape = Shape.of(points, f.t);
        if (!std.math.isFinite(shape.span) or !std.math.isFinite(shape.height)) return .unchanged;
        if (shape.span == 0) allowed = false;
        if (shape.thin(limits)) {
            if (candidates.items.len < capacity) try candidates.append(a, i) else allowed = false;
        }
    }
    if (candidates.items.len == 0) return .unchanged;
    if (!allowed) return .refused;
    // Decide every fin before removing any, then every swap before making
    // any, so the result never depends on the order of the members.
    var fins: std.ArrayList(usize) = .empty;
    for (candidates.items) |i| if (isFin(points, faces, i, limits)) try fins.append(a, i);
    if (fins.items.len != 0 and !closed_omitted) return .refused;
    for (fins.items) |i| faces[i].state = .removed;
    var swaps: std.ArrayList(Swap) = .empty;
    for (candidates.items) |i| {
        if (faces[i].state == .removed) continue;
        const swap = planSwap(points, faces, i, limits) orelse return .refused;
        for (swaps.items) |other| if (swap.conflicts(other, points, limits.seam)) return .refused;
        try swaps.append(a, swap);
    }
    for (swaps.items) |swap| {
        faces[swap.thin].t = swap.pair[0];
        faces[swap.thin].state = .swapped;
        faces[swap.opposite].t = swap.pair[1];
        faces[swap.opposite].state = .swapped;
    }
    return .{ .repaired = faces };
}

// Points 1 and 2 span the shared edge. Face #7 is the thin one.
fn fixture(comptime closed: []const u8, comptime coords: []const u8, comptime members: []const u8, comptime records: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-4,#2,$);",
        "#2=IFCAXIS2PLACEMENT3D(#3,$,$);#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(#5));",
        "#5=IFCPOLYGONALFACESET(#6," ++ closed ++ ",(" ++ members ++ "),$);",
        "#6=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.)," ++ coords ++ "));",
        "#7=IFCINDEXEDPOLYGONALFACE((1,2,3));",
        records,
    });
}

const sound = "#8=IFCINDEXEDPOLYGONALFACE((2,1,4));";
const flat = "(0.5,0.000003,0.),(0.5,-1.,0.)";

// A refused set must be byte-identical. A repaired one must be stable.
fn check(source: []const u8, expected: Stats, set_args: ?[]const u8) !void {
    const a = std.testing.allocator;
    const rewrite = @import("repair_faces.zig").rewrite;
    var file = try parser.parseBytes(a, source, "indexed");
    defer file.deinit();
    var first = std.Io.Writer.Allocating.init(a);
    defer first.deinit();
    try std.testing.expectEqual(expected, (try rewrite(&file, &first.writer, true)).indexed);
    if (expected.fins + expected.diagonals == 0) try std.testing.expectEqualStrings(source, first.written());
    var fixed = try parser.parseBytes(a, first.written(), "fixed");
    defer fixed.deinit();
    if (set_args) |args| try std.testing.expectEqualStrings(args, fixed.sources.items[fixed.rowById(5).?]);
    var second = std.Io.Writer.Allocating.init(a);
    defer second.deinit();
    const again = (try rewrite(&fixed, &second.writer, true)).indexed;
    try std.testing.expectEqual(Stats{ .refused_sets = expected.refused_sets }, again);
    try std.testing.expectEqualStrings(first.written(), second.written());
}

test "repair-geometry keeps an explicit closed flag and never drops its fins" {
    try check(comptime fixture(".T.", flat, "#7,#8", sound), .{ .diagonals = 1 }, "(#6,.T.,(#7,#8),$)");
    try check(comptime fixture(".F.", flat, "#7,#8", sound), .{ .diagonals = 1 }, "(#6,.F.,(#7,#8),$)");
    const fin = "(0.5,0.,1.E-15),(0.,-1.,0.),(0.,0.,1.)";
    const pair = sound ++ "#9=IFCINDEXEDPOLYGONALFACE((1,2,5));";
    try check(comptime fixture("$", fin, "#7,#8,#9", pair), .{ .fins = 1 }, "(#6,$,(#8,#9),$)");
    try check(comptime fixture(".T.", fin, "#7,#8,#9", pair), .{ .refused_sets = 1 }, null);
    try check(comptime fixture(".F.", fin, "#7,#8,#9", pair), .{ .refused_sets = 1 }, null);
}

test "repair-geometry matches indexed seams without welding distant sides" {
    const copies = flat ++ ",(0.,-0.0000005,0.),(1.,-0.0000005,0.)";
    try check(comptime fixture("$", copies, "#7,#8", "#8=IFCINDEXEDPOLYGONALFACE((6,5,4));"), .{ .diagonals = 1 }, null);
    // Each side is within 1e-6 of the fin. Only the first pair also meets.
    const records = "#8=IFCINDEXEDPOLYGONALFACE((6,5,4));#9=IFCINDEXEDPOLYGONALFACE((7,8,9));";
    const fin = "(0.5,0.,1.E-15),(0.5,-1.,0.),(0.,-0.0000004,0.),(1.,-0.0000004,0.),";
    try check(comptime fixture("$", fin ++ "(0.,0.0000004,0.),(1.,0.0000004,0.),(0.5,1.,0.)", "#7,#8,#9", records), .{ .fins = 1 }, null);
    try check(comptime fixture("$", fin ++ "(0.,0.0000008,0.),(1.,0.0000008,0.),(0.5,1.,0.)", "#7,#8,#9", records), .{ .refused_sets = 1 }, null);
}

test "repair-geometry refuses duplicate edges, competing swaps and low replacements" {
    const more = flat ++ ",(0.5,0.,1.)";
    try check(comptime fixture("$", more, "#7,#8,#9", sound ++ "#9=IFCINDEXEDPOLYGONALFACE((2,1,5));"), .{ .refused_sets = 1 }, null);
    // Two thin faces border the same sound face, in either order.
    const rival = flat ++ ",(0.750003,-0.5,0.)";
    const records = sound ++ "#9=IFCINDEXEDPOLYGONALFACE((4,2,5));";
    const thin = "#8=IFCINDEXEDPOLYGONALFACE((2,1,4));#9=IFCINDEXEDPOLYGONALFACE((2,4,5));";
    try check(comptime fixture("$", rival, "#7,#8,#9", thin), .{ .refused_sets = 1 }, null);
    try check(comptime fixture("$", rival, "#9,#8,#7", thin), .{ .refused_sets = 1 }, null);
    try check(comptime fixture("$", rival, "#7,#8,#9", records), .{ .refused_sets = 1 }, null);
    // 0.3 mm tall over 0.5 m is above the absolute limit, but too thin.
    try check(comptime fixture("$", "(0.5,0.000003,0.),(0.5,-0.0003,0.)", "#7,#8", sound), .{ .refused_sets = 1 }, null);
}

test "repair-geometry leaves a set whole when one thin face cannot be corrected" {
    inline for (.{ "(1,1,4)", "(5,6,7)", "(5,6,8)" }) |bad| {
        const coords = flat ++ ",(3.,0.,0.),(3.,0.,0.),(3.,0.,0.),(4.,0.,0.)";
        try check(comptime fixture("$", coords, "#7,#8,#9", sound ++ "#9=IFCINDEXEDPOLYGONALFACE(" ++ bad ++ ");"), .{ .refused_sets = 1 }, null);
    }
    // Styled faces are never rewritten, and sound sets are not counted.
    try check(comptime fixture("$", flat, "#7,#8", sound ++ "#10=IFCSTYLEDITEM(#7,(),$);"), .{ .refused_sets = 1 }, null);
    try check(comptime fixture("$", "(0.5,1.,0.),(0.5,-1.,0.)", "#7,#8", sound ++ "#10=IFCSTYLEDITEM(#7,(),$);"), .{}, null);
}

test "repair-geometry repairs sets that share a point list" {
    const second = sound ++ "#9=IFCINDEXEDPOLYGONALFACE((1,2,3));#10=IFCINDEXEDPOLYGONALFACE((2,1,4));" ++
        "#11=IFCPOLYGONALFACESET(#6,.T.,(#9,#10),$);#12=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(#11));";
    try check(comptime fixture("$", flat, "#7,#8", second), .{ .diagonals = 2 }, null);
}
