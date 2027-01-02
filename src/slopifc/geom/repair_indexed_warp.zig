//! Opt-in split of non-planar faces in an IfcPolygonalFaceSet.
//!
//! A face is replaced by the triangles that export already makes from it, so
//! the surface, its winding and its boundary stay the same. No point is added,
//! moved or removed. A set is only changed when every non-planar face in it
//! can be split. Otherwise it keeps its records, and its warning.
//!
//! A face with holes is split only if the triangles provably cover it once,
//! leave every hole open and are all thicker than the declared precision.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const vec = @import("vec.zig");
const mapping = @import("mapping.zig");
const planarity = @import("face_planarity.zig");
const indexed = @import("repair_indexed.zig");
const Allocator = std.mem.Allocator;
const File = parser.IfcFile;
const Entity = parser.EntityInstance.EntityInstance;
const Argument = parser.EntityInstance.Argument;
const V = [3]f64;
const Tri = [3]u32;

const max_ring = 512;
const max_holes = 64;

pub const Stats = struct {
    faces: usize = 0,
    triangles: usize = 0,
    /// Sets with a non-planar face that could not be split safely.
    refused_sets: usize = 0,
};

/// Replacement argument lists by record. New records follow the first one.
const Patches = std.AutoHashMapUnmanaged(u64, []const u8);

const Cut = struct {
    /// Position in the set's face list.
    at: usize,
    triangles: []const Tri,
    /// A triangle has no holes, so the record needs another type.
    voids: bool,
};

const Candidate = struct {
    set: Entity,
    cuts: []const Cut,
    /// A later pass could correct thin triangles once every face is one.
    unsettled: bool,
    uses: u32 = 0,
    /// At least one shape representation contains the set.
    shown: bool = false,
    map: ?Entity = null,
    refused: bool = false,
};

/// `last` is the highest ID in use. `precision` is in project units. The caller
/// must drop the records in `removed`, since a patch cannot change their type.
pub fn collectRemoving(file: *const File, arena: Allocator, patches: *Patches, removed: *indexed.Removed, last: *u64, incoming: []const u32, precision: f64) !Stats {
    var stats: Stats = .{};
    var sets = file.byType("IFCPOLYGONALFACESET");
    var found: std.AutoArrayHashMapUnmanaged(u64, Candidate) = .empty;
    var shared: indexed.Shared = .{ .a = arena };
    const limits = indexed.Limits.resolve(file);
    while (sets.next()) |set| {
        var scratch = std.heap.ArenaAllocator.init(file.allocator);
        defer scratch.deinit();
        switch (try plan(file, set, arena, scratch.allocator(), &shared, incoming, precision, limits)) {
            .unchanged => {},
            .refused => stats.refused_sets += 1,
            .split => |candidate| try found.put(arena, set.id, candidate),
        }
    }
    if (found.count() == 0) return stats;
    countUses(file, &found);
    for (found.values()) |c| {
        const uses = incoming[file.rowById(c.set.id).?];
        // A saturated count no longer says how many uses there are.
        if (c.refused or !c.shown or uses == std.math.maxInt(u32) or c.uses != uses or (c.unsettled and c.map == null)) {
            stats.refused_sets += 1;
            continue;
        }
        try write(arena, patches, removed, last, c);
        stats.faces += c.cuts.len;
        for (c.cuts) |cut| stats.triangles += cut.triangles.len;
    }
    return stats;
}

const Outcome = union(enum) { unchanged, refused, split: Candidate };

fn plan(file: *const File, set: Entity, arena: Allocator, a: Allocator, shared: *indexed.Shared, incoming: []const u32, precision: f64, limits: ?indexed.Limits) !Outcome {
    if (set.args.len != 4 or set.args[3].value != .omitted) return .unchanged;
    const members = set.listAt(2) orelse return .unchanged;
    const faces = try a.alloc(Entity, members.len);
    var polygons = false;
    for (members, faces) |arg, *face| {
        face.* = file.byId(arg.value.asRef() orelse return .unchanged) orelse return .unchanged;
        const plain = face.isType("IFCINDEXEDPOLYGONALFACE") and face.args.len == 1;
        if (!plain and !(face.isType("IFCINDEXEDPOLYGONALFACEWITHVOIDS") and face.args.len == 2)) return .unchanged;
        if (!plain or (face.listAt(0) orelse return .unchanged).len > 3) polygons = true;
    }
    if (!polygons) return .unchanged;
    const points = try shared.points(file, set.refIdAt(0) orelse return .unchanged, incoming, a) orelse return .unchanged;

    var cuts: std.ArrayList(Cut) = .empty;
    var refused = false;
    for (faces, 0..) |face, i| {
        const outer = try ring(a, points, face.listAt(0) orelse return .unchanged) orelse return .unchanged;
        const voids = face.args.len == 2;
        var holes: std.ArrayList([]const V) = .empty;
        var inners: std.ArrayList(Ring) = .empty;
        if (voids) for (face.listAt(1) orelse return .unchanged) |inner| {
            const hole = try ring(a, points, inner.value.asList() orelse return .unchanged) orelse return .unchanged;
            try holes.append(a, hole.points);
            try inners.append(a, hole);
        };
        // The same test as the non_planar_face diagnostic.
        if (planarity.deviation(outer.points, holes.items).lower_bound <= precision * (1 + 1e-10)) continue;
        if (outer.points.len > max_ring or incoming[file.rowById(face.id).?] != 1) {
            refused = true;
            break;
        }
        const triangles = (if (voids)
            try splitVoids(a, arena, outer, inners.items, holes.items, precision)
        else
            try splitRing(a, arena, outer, precision)) orelse {
            refused = true;
            break;
        };
        try cuts.append(arena, .{ .at = i, .triangles = triangles, .voids = voids });
    }
    if (refused) return .refused;
    if (cuts.items.len == 0) return .unchanged;
    switch (set.args[1].value) {
        .omitted => {},
        .enum_ => |flag| if (!isFlag(flag)) return .refused,
        else => return .refused,
    }
    if (try crowded(a, points, faces, cuts.items)) return .refused;
    return .{ .split = .{
        .set = set,
        .cuts = cuts.items,
        .unsettled = if (limits) |l| unsettled(points, faces, cuts.items, l) else false,
    } };
}

const Ring = struct { indices: []const u32, points: []const V };

fn ring(a: Allocator, points: []const V, list: []const Argument) !?Ring {
    if (list.len < 3) return null;
    const indices = try a.alloc(u32, list.len);
    const corners = try a.alloc(V, list.len);
    for (list, indices, corners) |arg, *index, *corner| {
        if (arg.value != .integer or arg.value.integer < 1 or arg.value.integer > points.len) return null;
        index.* = @intCast(arg.value.integer - 1);
        corner.* = points[index.*];
    }
    return .{ .indices = indices, .points = corners };
}

fn splitRing(a: Allocator, arena: Allocator, outer: Ring, precision: f64) !?[]const Tri {
    const local = try mapping.splitWarpedRing(a, outer.points, precision) orelse return null;
    const triangles = try arena.alloc(Tri, local.len);
    for (local, triangles) |t, *out| for (t, out) |corner, *index| {
        index.* = outer.indices[corner];
    };
    return triangles;
}

/// Cut a face with holes as export does, then prove the result. Every ring
/// edge must occur once in its own direction, and every other edge once each
/// way. Triangles that all face along the outer ring then cover the face
/// exactly once, and none of them lies in a hole.
fn splitVoids(a: Allocator, arena: Allocator, outer: Ring, inners: []const Ring, holes: []const []const V, precision: f64) !?[]const Tri {
    if (holes.len == 0 or holes.len > max_holes) return null;
    const rings = try std.mem.concat(a, Ring, &.{ &.{outer}, inners });
    var corners: std.AutoHashMapUnmanaged(Key, struct { index: u32, point: V }) = .empty;
    for (rings) |r| for (r.indices, r.points) |index, p| {
        // Touching rings, also through a repeated point, are ambiguous.
        const entry = try corners.getOrPut(a, key(p));
        if (entry.found_existing or corners.count() > max_ring) return null;
        entry.value_ptr.* = .{ .index = index, .point = p };
    };
    const normal = vec.newellUnitNormal(outer.points) orelse return null;
    var verts: std.ArrayList(V) = .empty;
    var local: std.ArrayList(Tri) = .empty;
    mapping.appendPolygonWithHoles(a, &verts, &local, outer.points, holes, null, null) catch |err| switch (err) {
        error.GeometryTooLarge => return null,
        else => |e| return e,
    };
    if (local.items.len != corners.count() + 2 * holes.len - 2) return null;
    const triangles = try arena.alloc(Tri, local.items.len);
    var edges: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    for (local.items, triangles) |t, *out| {
        var p: [3]V = undefined;
        // Bridges to the holes repeat corners, so look them up by position.
        for (t, out, &p) |v, *index, *point| {
            const corner = corners.get(key(verts.items[v])) orelse return null;
            index.* = corner.index;
            point.* = corner.point;
        }
        if (!(vec.dot(normal, vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))) > 0)) return null;
        // A reader may merge the corners of a thinner face and tear the set.
        if (!(indexed.Shape.of(&p, .{ 0, 1, 2 }).height > precision)) return null;
        for (out, 0..) |u, i| if ((try edges.getOrPut(a, .{ u, out[(i + 1) % 3] })).found_existing) return null;
    }
    for (rings) |r| {
        var prev = r.indices[r.indices.len - 1];
        for (r.indices) |next| {
            if (!edges.remove(.{ prev, next }) or edges.contains(.{ next, prev })) return null;
            prev = next;
        }
    }
    var diagonals = edges.keyIterator();
    while (diagonals.next()) |d| if (!edges.contains(.{ d[1], d[0] })) return null;
    return triangles;
}

// Compare positions, since a point list may repeat a corner.
const Key = [3]u64;
const Edge = [2]Key;

fn key(p: V) Key {
    var k: Key = undefined;
    for (&k, p) |*bits, x| bits.* = if (x == 0) 0 else @bitCast(x);
    return k;
}

fn edge(p: V, q: V) Edge {
    var k: Edge = .{ key(p), key(q) };
    if (std.mem.order(u64, &k[0], &k[1]) == .gt) std.mem.swap(Key, &k[0], &k[1]);
    return k;
}

/// Whether a new diagonal would lie on an edge of the set, or on another
/// new diagonal. Either would put more than two faces on that edge.
fn crowded(a: Allocator, points: []const V, faces: []const Entity, cuts: []const Cut) !bool {
    var edges: std.AutoHashMapUnmanaged(Edge, void) = .empty;
    for (faces) |face| {
        try addRing(a, &edges, points, face.listAt(0).?);
        if (face.args.len == 2) for (face.listAt(1).?) |inner| try addRing(a, &edges, points, inner.value.asList().?);
    }
    for (cuts) |cut| {
        const face = faces[cut.at];
        for (cut.triangles) |t| for (t, 0..) |u, i| {
            const v = t[(i + 1) % 3];
            // Each diagonal occurs once in each direction. Take it once.
            if (u > v or authored(face, u, v)) continue;
            if ((try edges.getOrPut(a, edge(points[u], points[v]))).found_existing) return true;
        };
    }
    return false;
}

fn addRing(a: Allocator, edges: *std.AutoHashMapUnmanaged(Edge, void), points: []const V, list: []const Argument) !void {
    var prev: usize = @intCast(list[list.len - 1].value.integer - 1);
    for (list) |arg| {
        const next: usize = @intCast(arg.value.integer - 1);
        try edges.put(a, edge(points[prev], points[next]), {});
        prev = next;
    }
}

fn authored(face: Entity, u: u32, v: u32) bool {
    if (adjacent(face.listAt(0).?, u, v)) return true;
    if (face.args.len == 2) for (face.listAt(1).?) |inner| if (adjacent(inner.value.asList().?, u, v)) return true;
    return false;
}

fn adjacent(list: []const Argument, u: u32, v: u32) bool {
    var prev = list[list.len - 1].value.integer - 1;
    for (list) |arg| {
        const next = arg.value.integer - 1;
        if ((prev == u and next == v) or (prev == v and next == u)) return true;
        prev = next;
    }
    return false;
}

/// repair_indexed corrects thin triangles in sets made only of triangles.
/// Splitting must not hand it new work, or a second repair would differ.
fn unsettled(points: []const V, faces: []const Entity, cuts: []const Cut, limits: indexed.Limits) bool {
    var thin = false;
    var next: usize = 0;
    for (faces, 0..) |face, i| {
        if (next < cuts.len and cuts[next].at == i) {
            for (cuts[next].triangles) |t| thin = thin or indexed.Shape.of(points, t).thin(limits);
            next += 1;
            continue;
        }
        const list = face.listAt(0).?;
        if (face.args.len != 1 or list.len != 3) return false;
        var t: Tri = undefined;
        for (&t, list) |*index, arg| index.* = @intCast(arg.value.integer - 1);
        thin = thin or indexed.Shape.of(points, t).thin(limits);
    }
    return thin;
}

/// A set may appear in shape representations, have whole-item styles and one
/// colour map, which is extended here. Anything else may count its faces.
fn countUses(file: *const File, found: *std.AutoArrayHashMapUnmanaged(u64, Candidate)) void {
    var reps = file.byType("IFCSHAPEREPRESENTATION");
    while (reps.next()) |rep| {
        for (rep.listAt(3) orelse continue) |arg| {
            const c = found.getPtr(arg.value.asRef() orelse continue) orelse continue;
            c.uses +|= 1;
            c.shown = true;
        }
    }
    var styles = file.byType("IFCSTYLEDITEM");
    while (styles.next()) |style| {
        const c = found.getPtr(style.refIdAt(0) orelse continue) orelse continue;
        c.uses +|= 1;
    }
    var maps = file.byType("IFCINDEXEDCOLOURMAP");
    while (maps.next()) |map| {
        const c = found.getPtr(map.refIdAt(0) orelse continue) orelse continue;
        c.uses +|= 1;
        const index = map.listAt(3) orelse &.{};
        // The index list is replaced in the source text.
        if (c.map != null or map.args.len != 4 or index.len != c.set.listAt(2).?.len or
            std.mem.indexOf(u8, map.source, "/*") != null) c.refused = true;
        for (index) |arg| if (arg.value != .integer) {
            c.refused = true;
        };
        c.map = map;
    }
}

fn isFlag(flag: []const u8) bool {
    const name = std.mem.trim(u8, flag, ".");
    return std.ascii.eqlIgnoreCase(name, "T") or std.ascii.eqlIgnoreCase(name, "F");
}

/// The first triangle keeps the face ID. The others follow it in the set, so
/// triangles are exported in the same order as before.
fn write(a: Allocator, patches: *Patches, removed: *indexed.Removed, last: *u64, c: Candidate) !void {
    var members = std.Io.Writer.Allocating.init(a);
    var retyped = std.Io.Writer.Allocating.init(a);
    var colours = std.Io.Writer.Allocating.init(a);
    const w = &members.writer;
    try w.print("(#{d},", .{c.set.refIdAt(0).?});
    switch (c.set.args[1].value) {
        .enum_ => |flag| try w.print(".{s}.,(", .{std.mem.trim(u8, flag, ".")}),
        else => try w.writeAll("$,("),
    }
    const index = if (c.map) |map| map.listAt(3).? else null;
    var next: usize = 0;
    for (c.set.listAt(2).?, 0..) |arg, i| {
        const comma = if (i == 0) "" else ",";
        const id = arg.value.asRef().?;
        try w.print("{s}#{d}", .{ comma, id });
        if (index) |list| try colours.writer.print("{s}{d}", .{ comma, list[i].value.integer });
        if (next == c.cuts.len or c.cuts[next].at != i) continue;
        var face = std.Io.Writer.Allocating.init(a);
        for (c.cuts[next].triangles, 0..) |t, k| {
            if (k != 0) {
                last.* = std.math.add(u64, last.*, 1) catch return error.ValueOutOfRange;
                try face.writer.print(";\n#{d}=IFCINDEXEDPOLYGONALFACE", .{last.*});
                try w.print(",#{d}", .{last.*});
                if (index) |list| try colours.writer.print(",{d}", .{list[i].value.integer});
            }
            try face.writer.print("(({d},{d},{d}))", .{ t[0] + 1, t[1] + 1, t[2] + 1 });
        }
        if (c.cuts[next].voids) {
            try removed.put(a, id, {});
            try retyped.writer.print(";\n#{d}=IFCINDEXEDPOLYGONALFACE{s}", .{ id, face.written() });
        } else try patches.put(a, id, face.written());
        next += 1;
    }
    try w.print("),$){s}", .{retyped.written()});
    try patches.put(a, c.set.id, members.written());
    if (c.map) |map| {
        const head = map.source[0 .. std.mem.lastIndexOfScalar(u8, map.source, '(').? + 1];
        try patches.put(a, map.id, try a.print("{s}{s}))", .{ head, colours.written() }));
    }
}

const Fixture = struct {
    closed: []const u8 = "$",
    points: []const u8 = "(0.,0.,0.),(1.,0.,0.),(1.,1.,0.002),(0.,1.,0.),(0.,2.,0.)",
    faces: []const u8 = "#7,#8",
    kind: []const u8 = "",
    quad: []const u8 = "(1,2,3,4)",
    other: []const u8 = "#8=IFCINDEXEDPOLYGONALFACE((4,3,5));",
    extra: []const u8 = "",
    items: []const u8 = "#5",
};

fn fixture(comptime f: Fixture) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
        "#2=IFCAXIS2PLACEMENT3D(#3,$,$);#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(" ++ f.items ++ "));",
        "#5=IFCPOLYGONALFACESET(#6," ++ f.closed ++ ",(" ++ f.faces ++ "),$);",
        "#6=IFCCARTESIANPOINTLIST3D((" ++ f.points ++ "));",
        "#7=IFCINDEXEDPOLYGONALFACE" ++ f.kind ++ "(" ++ f.quad ++ ");",
        f.other ++ f.extra,
        "#90=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#91=IFCUNITASSIGNMENT((#90));",
        "#92=IFCPROJECT('0',$,$,$,$,$,$,(#1),#91);",
    });
}

const Expected = struct { set: []const u8, face: []const u8, fresh: []const u8, map: ?[]const u8 = null };

/// A warped square with one square hole, unless `f` says otherwise.
fn holed(comptime f: Fixture) []const u8 {
    comptime var g = f;
    g.kind = "WITHVOIDS";
    if (std.mem.eql(u8, f.quad, (Fixture{}).quad)) g.quad = "(1,2,3,4),((6,7,8,9))";
    if (std.mem.eql(u8, f.points, (Fixture{}).points)) g.points = square ++ ",(1.,1.,0.),(1.,2.,0.),(2.,2.,0.),(2.,1.,0.)";
    return fixture(g);
}

const square = "(0.,0.,0.),(3.,0.,0.),(3.,3.,0.002),(0.,3.,0.),(0.,4.,0.)";

/// Plan `source`, apply the patches as text, and plan the result again.
fn check(source: []const u8, stats: Stats, expected: ?Expected) !void {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, source, "warp");
    defer file.deinit();
    const references = @import("repair_patch.zig").references;
    var last: u64 = 0;
    var patches: Patches = .empty;
    var removed: indexed.Removed = .empty;
    const incoming = try references(&file, a, &last);
    try t.expectEqual(stats, try collectRemoving(&file, a, &patches, &removed, &last, incoming, 1e-5));
    const want = expected orelse return t.expectEqual(0, patches.count());
    try t.expectEqualStrings(want.set, patches.get(5).?);
    if (want.map) |map| try t.expectEqualStrings(map, patches.get(20).?);

    var out = std.Io.Writer.Allocating.init(a);
    var pos: usize = 0;
    for (file.ids.items, file.sources.items) |id, args| {
        const patch = patches.get(id) orelse continue;
        const start = @intFromPtr(args.ptr) - @intFromPtr(file.source.ptr);
        try out.writer.print("{s}{s}", .{ file.source[pos..start], patch });
        pos = start + args.len;
    }
    try out.writer.writeAll(file.source[pos..]);
    var fixed = try parser.parseBytes(a, out.written(), "fixed");
    defer fixed.deinit();
    try t.expectEqualStrings(want.face, fixed.sources.items[fixed.rowById(7).?]);
    try t.expectEqualStrings(want.fresh, fixed.sources.items[fixed.rowById(93).?]);
    var again: Patches = .empty;
    last = 0;
    const uses = try references(&fixed, a, &last);
    try t.expectEqual(Stats{}, try collectRemoving(&fixed, a, &again, &removed, &last, uses, 1e-5));
    try t.expectEqual(0, again.count());
    try t.expectEqual(0, removed.count());

    // Same triangles, in the same order, before and after.
    const before = (try mapping.collectFaceted(&file, a, file.byId(5).?, .identity())).?;
    const after = (try mapping.collectFaceted(&fixed, a, fixed.byId(5).?, .identity())).?;
    try t.expectEqualSlices(Tri, before.tris, after.tris);
    try t.expectEqualSlices(V, before.verts, after.verts);
}

/// Repair a set with a holed face, then repair the result again. `area` is
/// that of the set along Z. A filled hole or a doubled triangle changes it.
fn checkHoled(source: []const u8, stats: Stats, area: f64, map: ?[]const u8) !void {
    const t = std.testing;
    const repair = @import("repair_faces.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, source, "holed");
    defer file.deinit();
    var out = std.Io.Writer.Allocating.init(a);
    try t.expectEqual(stats, (try repair.rewrite(&file, &out.writer, true)).indexed_warp);
    if (stats.faces == 0) return t.expectEqualStrings(source, out.written());
    var fixed = try parser.parseBytes(a, out.written(), "fixed");
    defer fixed.deinit();
    try t.expectEqual(file.instanceCount() + stats.triangles - stats.faces, fixed.instanceCount());
    var left = fixed.byType("IFCINDEXEDPOLYGONALFACEWITHVOIDS");
    try t.expectEqual(null, left.next());
    if (map) |want| try t.expectEqualStrings(want, fixed.sources.items[fixed.rowById(20).?]);
    var again = std.Io.Writer.Allocating.init(a);
    _ = try repair.rewrite(&fixed, &again.writer, true);
    try t.expectEqualStrings(out.written(), again.written());

    // Same triangles, in the same order, before and after.
    const before = (try mapping.collectFaceted(&file, a, file.byId(5).?, .identity())).?;
    const after = (try mapping.collectFaceted(&fixed, a, fixed.byId(5).?, .identity())).?;
    try t.expectEqualSlices(Tri, before.tris, after.tris);
    try t.expectEqualSlices(V, before.verts, after.verts);
    var twice: f64 = 0;
    for (after.tris) |tri| {
        const p, const q, const r = .{ after.verts[tri[0]], after.verts[tri[1]], after.verts[tri[2]] };
        twice += vec.cross(vec.sub(q, p), vec.sub(r, p))[2];
    }
    try t.expectApproxEqAbs(area, twice / 2, 1e-12);
}

const split_once: Stats = .{ .faces = 1, .triangles = 2 };

test "repair-geometry splits a warped indexed quad into its exported triangles" {
    const face: Expected = .{ .set = "(#6,$,(#7,#93,#8),$)", .face = "((4,1,2))", .fresh = "((2,3,4))" };
    try check(comptime fixture(.{}), split_once, face);
    try check(comptime fixture(.{ .closed = ".F." }), split_once, .{ .set = "(#6,.F.,(#7,#93,#8),$)", .face = face.face, .fresh = face.fresh });
    // The opposite winding stays opposite.
    try check(comptime fixture(.{ .quad = "(4,3,2,1)", .other = "#8=IFCINDEXEDPOLYGONALFACE((5,3,4));" }), split_once, .{ .set = face.set, .face = "((4,3,2))", .fresh = "((4,2,1))" });
}

test "repair-geometry repeats the colour of a split indexed face" {
    const map = "#20=IFCINDEXEDCOLOURMAP(#5,0.5,#21,(2,1));#21=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,1.,0.)));#22=IFCSTYLEDITEM(#5,(),$);";
    try check(comptime fixture(.{ .extra = map }), split_once, .{
        .set = "(#6,$,(#7,#93,#8),$)",
        .face = "((4,1,2))",
        .fresh = "((2,3,4))",
        .map = "(#5,0.5,#21,(2,2,1))",
    });
}

test "repair-geometry keeps warped indexed faces it cannot split safely" {
    const refused: Stats = .{ .refused_sets = 1 };
    inline for (.{
        // Styled or shared faces, an unknown user, and unusable colour maps.
        "#20=IFCSTYLEDITEM(#7,(),$);",
        "#20=IFCPOLYGONALFACESET(#6,$,(#8),$);#21=IFCPOLYGONALFACESET(#6,$,(#8,#8),$);#22=IFCSTYLEDITEM(#7,(),$);",
        "#20=IFCINDEXEDPOLYGONALTEXTUREMAP((),#5,$,());",
        "#20=IFCINDEXEDCOLOURMAP(#5,$,#99,(1));",
        "#20=IFCINDEXEDCOLOURMAP(#5,$,#99,(1,1/*,1*/));",
        "#20=IFCINDEXEDCOLOURMAP(#5,$,#99,(1,1));#21=IFCINDEXEDCOLOURMAP(#5,$,#99,(1,1));",
    }) |extra| try check(comptime fixture(.{ .extra = extra }), refused, null);
    // The diagonal is already an edge, here through a repeated point.
    const repeated = "(0.,0.,0.),(1.,0.,0.),(1.,1.,0.002),(0.,1.,0.),(0.,2.,0.),(1.,0.,-0.)";
    try check(comptime fixture(.{ .points = repeated, .other = "#8=IFCINDEXEDPOLYGONALFACE((4,6,5));" }), refused, null);
    // A crossed ring has no unambiguous surface.
    try check(comptime fixture(.{ .quad = "(1,3,2,4)" }), refused, null);
}

test "repair-geometry keeps a warped set that no shape representation contains" {
    const refused: Stats = .{ .refused_sets = 1 };
    inline for (.{ "", "#20=IFCSTYLEDITEM(#5,(),$);", "#20=IFCINDEXEDCOLOURMAP(#5,$,#99,(1,1));" }) |extra|
        try check(comptime fixture(.{ .items = "", .extra = extra }), refused, null);
}

test "repair-geometry keeps a warped set whose use count is saturated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, comptime fixture(.{}), "saturated");
    defer file.deinit();
    for ([_]u64{ 5, 7 }) |id| {
        var last: u64 = 0;
        var patches: Patches = .empty;
        var removed: indexed.Removed = .empty;
        const uses = try a.dupe(u32, try @import("repair_patch.zig").references(&file, a, &last));
        uses[file.rowById(id).?] = std.math.maxInt(u32);
        try std.testing.expectEqual(Stats{ .refused_sets = 1 }, try collectRemoving(&file, a, &patches, &removed, &last, uses, 1e-5));
        try std.testing.expectEqual(0, patches.count());
    }
}

test "repair-geometry leaves thin triangles to the indexed repair" {
    // Once split, this set has only triangles and the last one is thin.
    const points = "(0.,0.,0.),(1.,0.,0.),(1.,1.,0.002),(0.,1.,0.),(0.5,-0.000001,0.)";
    const thin = "#8=IFCINDEXEDPOLYGONALFACE((2,1,5));";
    try check(comptime fixture(.{ .points = points, .other = thin }), .{ .refused_sets = 1 }, null);
}

test "repair-geometry ignores flat indexed faces" {
    try check(comptime fixture(.{ .points = "(0.,0.,0.),(1.,0.,0.),(1.,1.,0.),(0.,1.,0.),(0.,2.,0.)" }), .{}, null);
}

test "repair-geometry splits a warped indexed face around its holes" {
    const once: Stats = .{ .faces = 1, .triangles = 8 };
    try checkHoled(comptime holed(.{}), once, 9.5, null);
    // The opposite winding stays opposite.
    try checkHoled(comptime holed(.{ .quad = "(4,3,2,1),((9,8,7,6))", .other = "#8=IFCINDEXEDPOLYGONALFACE((5,3,4));" }), once, -9.5, null);
    // Only a corner of the hole leaves the plane.
    const lifted = "(0.,0.,0.),(3.,0.,0.),(3.,3.,0.),(0.,3.,0.),(0.,4.,0.),(1.,1.,0.),(1.,2.,0.),(2.,2.,0.002),(2.,1.,0.)";
    try checkHoled(comptime holed(.{ .points = lifted }), once, 9.5, null);
    // Two holes, beside a warped face without any.
    const two = square ++ ",(1.,1.,0.),(1.,2.,0.),(2.,2.,0.),(2.,1.,0.),(2.2,2.2,0.),(2.2,2.5,0.),(2.5,2.5,0.),(3.,4.,0.)";
    try checkHoled(comptime holed(.{
        .points = two,
        .quad = "(1,2,3,4),((6,7,8,9),(10,11,12))",
        .other = "#8=IFCINDEXEDPOLYGONALFACE((4,3,13,5));",
    }), .{ .faces = 2, .triangles = 15 }, 10.955, null);
}

test "repair-geometry repeats the colour of a split indexed face with holes" {
    const map = "#20=IFCINDEXEDCOLOURMAP(#5,0.5,#21,(2,1));#21=IFCCOLOURRGBLIST(((1.,0.,0.),(0.,1.,0.)));#22=IFCSTYLEDITEM(#5,(),$);";
    try checkHoled(comptime holed(.{ .extra = map }), .{ .faces = 1, .triangles = 8 }, 9.5, "(#5,0.5,#21,(2,2,2,2,2,2,2,2,1))");
}

test "repair-geometry keeps a warped indexed face whose holes are uncertain" {
    const refused: Stats = .{ .refused_sets = 1 };
    inline for (.{
        // A hole that turns the same way as its face, or crosses itself.
        Fixture{ .quad = "(1,2,3,4),((9,8,7,6))" },
        Fixture{ .quad = "(1,2,3,4),((6,8,7,9))" },
        // The same hole twice, and two holes that share a corner.
        Fixture{ .quad = "(1,2,3,4),((6,7,8,9),(6,7,8,9))" },
        Fixture{ .points = square ++ ",(1.,1.,0.),(1.,2.,0.),(2.,2.,0.),(2.,1.,0.),(2.,2.5,0.),(2.5,2.5,0.)", .quad = "(1,2,3,4),((6,7,8,9),(8,10,11))" },
        // A hole on the boundary, across it, outside it and inside another.
        Fixture{ .points = square ++ ",(0.,1.,0.),(0.,2.,0.),(2.,2.,0.),(2.,1.,0.)" },
        Fixture{ .points = square ++ ",(-1.,1.,0.),(-1.,2.,0.),(2.,2.,0.),(2.,1.,0.)" },
        Fixture{ .points = square ++ ",(5.,1.,0.),(5.,2.,0.),(6.,2.,0.),(6.,1.,0.)" },
        Fixture{ .points = square ++ ",(1.,1.,0.),(1.,2.,0.),(2.,2.,0.),(2.,1.,0.),(1.2,1.2,0.),(1.2,1.5,0.),(1.5,1.5,0.)", .quad = "(1,2,3,4),((6,7,8,9),(10,11,12))" },
        // The strip beside this hole is thinner than the precision.
        Fixture{ .points = square ++ ",(0.000005,1.,0.),(0.000005,2.,0.),(2.,2.,0.),(2.,1.,0.)" },
        // Another use of the face, and an edge where a bridge would lie.
        Fixture{ .extra = "#20=IFCSTYLEDITEM(#7,(),$);" },
        Fixture{ .other = "#8=IFCINDEXEDPOLYGONALFACE((1,6,5));" },
    }) |f| try checkHoled(comptime holed(f), refused, 0, null);
}
