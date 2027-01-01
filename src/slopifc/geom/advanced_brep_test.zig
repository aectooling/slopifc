//! Solids with a known volume for the shapes that exporters write.
const std = @import("std");
const testing = std.testing;
const brep = @import("advanced_brep.zig");
const intersection = @import("advanced_intersection.zig");
const Quality = @import("curve_quality.zig").Resolved;
const Work = @import("work.zig").Work;
const Writer = @import("../testing/brep_writer.zig").Writer;
const closed_mesh = @import("../testing/closed_mesh.zig");
const vec = @import("vec.zig");
const V = vec.Vec3;
const pi = std.math.pi;
const fine = Quality{ .chord_error = 1e-4, .max_angle = 0.05, .max_segments = 4096 };
const up = V{ 0, 0, 1 };
const ahead = V{ 1, 0, 0 };

fn on(radius: f64, angle: f64, z: f64) V {
    return .{ radius * @cos(angle), radius * @sin(angle), z };
}

fn expectSolid(w: *Writer, item: u64, volume: f64, lo: V, hi: V, tolerance: f64) !void {
    var file = try w.parse();
    defer file.deinit();
    var work: Work = .{};
    const solid = (try brep.collect(&file, w.a, file.byId(item).?, .identity(), fine, &work)).?;
    try closed_mesh.expect(w.a, solid, volume, lo, hi, tolerance);
}

/// A unit cylinder whose top is the plane z = 2 + x. Its rim is an ellipse.
/// `splines` replaces the ellipse by that many quadratic spans, which leave
/// the cylinder by a third of a percent of the radius.
fn obliqueCylinder(w: *Writer, splines: usize) !u64 {
    const r2 = @sqrt(@as(f64, 2));
    const low = [2]V{ on(1, 0, 0), on(1, pi, 0) };
    const high = [2]V{ .{ 1, 0, 3 }, .{ -1, 0, 1 } };
    const v = [2]u64{ try w.vertex(low[0]), try w.vertex(low[1]) };
    const t = [2]u64{ try w.vertex(high[0]), try w.vertex(high[1]) };
    const base = try w.frame(@splat(0), up, ahead);
    const circle = try w.put("IFCCIRCLE(#{d},1.)", .{base});
    // The second arc of each rim is stored against the sense of its curve.
    const bottom = [2]i64{ try w.edge(v[0], v[1], circle, true), try w.edge(v[0], v[1], circle, false) };
    const seam = try w.straight(v[0], t[0], low[0], high[0]);
    var ring: std.ArrayListUnmanaged(i64) = .empty;
    if (splines == 0) {
        const ellipse = try w.put("IFCELLIPSE(#{d},{e},1.)", .{ try w.frame(.{ 0, 0, 2 }, .{ -1, 0, 1 }, .{ 1, 0, 1 }), r2 });
        try ring.appendSlice(w.a, &.{ try w.edge(t[0], t[1], ellipse, true), -try w.edge(t[0], t[1], ellipse, false) });
    } else {
        const step = 2 * pi / @as(f64, @floatFromInt(splines));
        var from = t[0];
        for (0..splines) |i| {
            const angle = step * @as(f64, @floatFromInt(i));
            var net = [3]V{ on(1, angle, 0), on(1 / @cos(step / 2), angle + step / 2, 0), on(1, angle + step, 0) };
            for (&net) |*p| p[2] = 2 + p[0];
            const to = if (i + 1 == splines) t[0] else try w.vertex(net[2]);
            try ring.append(w.a, try w.edge(from, to, try w.spline(&net), true));
            from = to;
        }
    }
    var wall: std.ArrayListUnmanaged(i64) = .empty;
    try wall.appendSlice(w.a, &.{ bottom[0], -bottom[1], seam });
    var i = ring.items.len;
    while (i > 0) : (i -= 1) try wall.append(w.a, -ring.items[i - 1]);
    try wall.append(w.a, -seam);
    return w.brep(&.{
        try w.face(try w.plane(up, ahead, @splat(0)), false, &.{&.{ bottom[1], -bottom[0] }}),
        try w.face(try w.plane(.{ -1, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 0, 2 }), true, &.{ring.items}),
        try w.face(try w.put("IFCCYLINDRICALSURFACE(#{d},1.)", .{base}), true, &.{wall.items}),
    });
}

test "elliptical rims follow both edge senses and close an oblique cylinder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var w = Writer{ .a = arena.allocator() };
    try expectSolid(&w, try obliqueCylinder(&w, 0), 2 * pi, .{ -1, -1, 0 }, .{ 1, 1, 3 }, 2e-2);
}

test "spline rims that only approximate their cylinder are drawn as a repair" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };
    const id = try obliqueCylinder(&w, 8);
    var file = try w.parse();
    defer file.deinit();
    const item = file.byId(id).?;
    var work: Work = .{};
    try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, item, .identity(), fine, &work));
    const solid = try intersection.recover(&file, a, item, .identity(), fine, &work);
    try closed_mesh.expect(a, solid, 2 * pi, .{ -1, -1, 0 }, .{ 1, 1, 3 }, 2e-2);
}

test "a lone elliptical face is drawn open and never passes as a solid" {
    const sector = 2 * pi / 3.0;
    const lid = @sqrt(@as(f64, 0.75));
    // The arc above the chord y = 0.5 of a 4 by 1 ellipse, and the arc below.
    for ([_]struct { bool, f64 }{ .{ true, 2 * (sector - lid) }, .{ false, 2 * (2 * pi - sector + lid) } }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const p = V{ 4 * lid, 0.5, 0 };
        const q = V{ -4 * lid, 0.5, 0 };
        const v = [2]u64{ try w.vertex(p), try w.vertex(q) };
        const ellipse = try w.put("IFCELLIPSE(#{d},4.,1.)", .{try w.frame(@splat(0), up, ahead)});
        const arc = try w.edge(v[0], v[1], ellipse, case[0]);
        const chord = try w.straight(v[1], v[0], q, p);
        const face = try w.face(try w.plane(up, ahead, @splat(0)), case[0], &.{&.{ arc, chord }});
        const item = try w.brep(&.{face});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), fine, &work));
        const sheet = try brep.collectOpen(&file, a, file.byId(item).?, .identity(), fine, &work);
        var area: f64 = 0;
        for (sheet.tris) |tri| {
            const o = sheet.verts[tri[0]];
            const twice = vec.cross(vec.sub(sheet.verts[tri[1]], o), vec.sub(sheet.verts[tri[2]], o))[2];
            try testing.expect((twice > 0) == case[0]);
            area += @abs(twice) / 2;
        }
        try testing.expectApproxEqAbs(case[1], area, 2e-3);
    }
}

/// A pipe of radii 1 and 2 and height 4 with a window through its wall. Some
/// exporters split such a wall into two face records on the same surface: the
/// window comes first, marked as the outer bound, and the real outer boundary
/// follows as a reversed inner bound.
pub fn windowedPipe(w: *Writer, split: bool) !u64 {
    const base = try w.frame(@splat(0), up, ahead);
    const radii = [2]f64{ 1, 2 };
    const angles = [2]f64{ -0.4, 0.4 };
    const levels = [2]f64{ 1, 3 };
    const seam_angle = pi;
    var faces: std.ArrayListUnmanaged(u64) = .empty;
    var rims: [2][2]i64 = undefined; // radius, level
    var corners: [2][2][2]u64 = undefined; // radius, level, angle
    var rungs: [2][2]i64 = undefined; // level arcs per radius, along the angle
    var posts: [2][2]i64 = undefined; // vertical edges per radius and angle
    for (radii, 0..) |r, k| {
        const start = on(r, seam_angle, 0);
        const end = on(r, seam_angle, 4);
        const v = [2]u64{ try w.vertex(start), try w.vertex(end) };
        for (v, [_]f64{ 0, 4 }, &rims[k]) |id, z, *rim|
            rim.* = try w.edge(id, id, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ 0, 0, z }, up, .{ -1, 0, 0 }), r }), true);
        const seam = try w.straight(v[0], v[1], start, end);
        for (levels, 0..) |z, l| for (angles, 0..) |angle, j| {
            corners[k][l][j] = try w.vertex(on(r, angle, z));
        };
        for (levels, 0..) |z, l| rungs[k][l] = try w.edge(corners[k][l][0], corners[k][l][1], try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ 0, 0, z }, up, ahead), r }), true);
        for (angles, 0..) |angle, j| posts[k][j] = try w.straight(corners[k][0][j], corners[k][1][j], on(r, angle, 1), on(r, angle, 3));
        const surface = try w.put("IFCCYLINDRICALSURFACE(#{d},{e})", .{ base, r });
        const outside = k == 1;
        const outer = [4]i64{ rims[k][0], seam, -rims[k][1], -seam };
        const window = [4]i64{ posts[k][0], rungs[k][1], -posts[k][1], -rungs[k][0] };
        var loops = [2][4]i64{ outer, window };
        if (!outside) for (&loops) |*loop| {
            std.mem.reverse(i64, loop);
            for (loop) |*edge| edge.* = -edge.*;
        };
        if (split) {
            try faces.append(w.a, try w.face(surface, outside, &.{&loops[1]}));
            try faces.append(w.a, try w.bounded(surface, outside, &.{try w.boundary(&loops[0], false, false)}));
        } else try faces.append(w.a, try w.face(surface, outside, &.{ &loops[0], &loops[1] }));
    }
    try faces.append(w.a, try w.face(try w.plane(up, ahead, @splat(0)), false, &.{ &.{-rims[1][0]}, &.{rims[0][0]} }));
    try faces.append(w.a, try w.face(try w.plane(up, ahead, .{ 0, 0, 4 }), true, &.{ &.{rims[1][1]}, &.{-rims[0][1]} }));
    var spokes: [2][2]i64 = undefined; // level, angle
    for (levels, 0..) |z, l| for (angles, 0..) |angle, j| {
        spokes[l][j] = try w.straight(corners[0][l][j], corners[1][l][j], on(1, angle, z), on(2, angle, z));
    };
    // The sill looks up and the head looks down into the opening.
    for (levels, 0..) |z, l| {
        var loop = [4]i64{ spokes[l][0], rungs[1][l], -spokes[l][1], -rungs[0][l] };
        if (l == 1) {
            std.mem.reverse(i64, &loop);
            for (&loop) |*edge| edge.* = -edge.*;
        }
        try faces.append(w.a, try w.face(try w.plane(up, ahead, .{ 0, 0, z }), l == 0, &.{&loop}));
    }
    for (angles, 0..) |angle, j| {
        const side = on(1, angle + pi / 2.0, 0);
        var loop = [4]i64{ spokes[0][j], posts[1][j], -spokes[1][j], -posts[0][j] };
        // Seen against `side`, this loop runs counter-clockwise.
        if (j == 0) {
            std.mem.reverse(i64, &loop);
            for (&loop) |*edge| edge.* = -edge.*;
        }
        try faces.append(w.a, try w.face(try w.plane(side, up, on(1, angle, 1)), j == 0, &.{&loop}));
    }
    return w.brep(faces.items);
}

test "cylinder walls keep a window, in one face or split into adjacent faces" {
    for ([_]bool{ false, true }) |split| {
        errdefer std.debug.print("split {}\n", .{split});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        try expectSolid(&w, try windowedPipe(&w, split), 12 * pi - 2.4, .{ -2, -2, 0 }, .{ 2, 2, 4 }, 2e-2);
    }
}

/// Half a unit disc of height 1. One corner of the curved wall is stored at
/// `radius`, as if merged with a vertex of a concentric cylinder. The line at
/// the opposite corner misses its vertices by `slip`. `wall` is the radius of
/// the surface under the wall, whose edges all have a radius of 1.
pub fn halfDisc(w: *Writer, radius: f64, slip: f64, wall: f64) !u64 {
    const base = try w.frame(@splat(0), up, ahead);
    const low = [2]V{ .{ radius, 0, 0 }, .{ -1, 0, 0 } };
    const high = [2]V{ .{ 1, 0, 1 }, .{ -1, 0, 1 } };
    var v: [2][2]u64 = undefined;
    for ([_][2]V{ low, high }, &v) |level, *ids| for (level, ids) |p, *id| {
        id.* = try w.vertex(p);
    };
    const arcs = [2]i64{
        try w.edge(v[0][0], v[0][1], try w.put("IFCCIRCLE(#{d},1.)", .{base}), true),
        try w.edge(v[1][0], v[1][1], try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(up, up, ahead)}), true),
    };
    const chords = [2]i64{ try w.straight(v[0][1], v[0][0], low[1], .{ 1, 0, 0 }), try w.straight(v[1][1], v[1][0], high[1], high[0]) };
    const posts = [2]i64{ try w.straight(v[0][0], v[1][0], .{ 1, 0, 0 }, high[0]), try w.straight(v[0][1], v[1][1], .{ -1 - slip, 0, 0 }, .{ -1 - slip, 0, 1 }) };
    return w.brep(&.{
        try w.face(try w.plane(up, ahead, @splat(0)), false, &.{&.{ -chords[0], -arcs[0] }}),
        try w.face(try w.plane(up, ahead, up), true, &.{&.{ arcs[1], chords[1] }}),
        try w.face(try w.plane(.{ 0, 1, 0 }, ahead, @splat(0)), false, &.{&.{ chords[0], posts[0], -chords[1], -posts[1] }}),
        try w.face(try w.put("IFCCYLINDRICALSURFACE(#{d},{e})", .{ base, wall }), true, &.{&.{ arcs[0], posts[1], -arcs[1], -posts[0] }}),
    });
}

test "a corner merged with a concentric radius returns to its own faces" {
    // The last corner is too far away to have been merged.
    // Correcting one corner excuses no defect elsewhere in the shell.
    for ([_]struct { f64, f64, bool }{
        .{ 0.98, 0, true }, .{ 1.03, 0, true }, .{ 0.6, 0, false }, .{ 0.98, 1e-3, false },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const id = try halfDisc(&w, case[0], case[1], 1);
        var file = try w.parse();
        defer file.deinit();
        const item = file.byId(id).?;
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, item, .identity(), fine, &work));
        const solid = intersection.recover(&file, a, item, .identity(), fine, &work);
        if (case[2]) {
            try closed_mesh.expect(a, try solid, pi / 2.0, .{ -1, 0, 0 }, .{ 1, 1, 1 }, 5e-3);
        } else try testing.expectError(error.MalformedGeometry, solid);
    }
}

/// Neither a cylinder nor a revolved arc may pass for the surface of edges
/// that it misses by more than the declared precision, however small a part
/// of its radius that is.
fn expectPrecision(w: *Writer, item: u64, quality: ?Quality, accepted: bool) !void {
    const origin = try w.point(@splat(0));
    _ = try w.put("IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#{d},$)", .{try w.put("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{origin})});
    var file = try w.parse();
    defer file.deinit();
    var work: Work = .{};
    const solid = brep.collect(&file, w.a, file.byId(item).?, .identity(), quality, &work);
    if (accepted) {
        try testing.expect((try solid) != null);
        return;
    }
    try testing.expectError(error.MalformedGeometry, solid);
    // It remains visible as a repair, which carries a diagnostic.
    _ = try intersection.recover(&file, w.a, file.byId(item).?, .identity(), quality, &work);
}

test "round faces hold their edges to the declared precision" {
    for ([_]struct { f64, bool }{ .{ 5e-6, true }, .{ 4e-4, false }, .{ 5e-4, false } }) |case| {
        errdefer std.debug.print("surface off by {d}\n", .{case[0]});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        try expectPrecision(&w, try halfDisc(&w, 1, 0, 1 + case[0]), fine, case[1]);
        w = Writer{ .a = arena.allocator() };
        try expectPrecision(&w, (try barrel(&w, 1.5 + case[0]))[0], fine, case[1]);
    }
}

/// A unit cube with a ruled rational top, whose first or last pair of control
/// points lies `off` above the straight edges around it.
fn ruledCube(w: *Writer, row: usize, off: f64) !u64 {
    var rows: [4][]const u8 = undefined;
    for (&rows, 0..) |*text, i| {
        const x = @as(f64, @floatFromInt(i)) / 3;
        const z = if (i == row) 1 + off else 1;
        text.* = try w.refs(&.{ try w.point(.{ x, 0, z }), try w.point(.{ x, 1, z }) });
    }
    const top = try w.put("IFCRATIONALBSPLINESURFACEWITHKNOTS(3,1,({s},{s},{s},{s}),.RULED_SURF.,.F.,.F.,.U.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.),(1.,1.),(1.,1.),(1.,1.)))", .{ rows[0], rows[1], rows[2], rows[3] });
    const corners = [4]V{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    const sides = [4]V{ .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ -1, 0, 0 } };
    var low: [4]u64 = undefined;
    var high: [4]u64 = undefined;
    for (corners, &low, &high) |p, *l, *h| {
        l.* = try w.vertex(p);
        h.* = try w.vertex(vec.add(p, up));
    }
    var posts: [4]i64 = undefined;
    var feet: [4]i64 = undefined;
    var brows: [4]i64 = undefined;
    for (0..4) |i| {
        const j = (i + 1) % 4;
        posts[i] = try w.straight(low[i], high[i], corners[i], vec.add(corners[i], up));
        feet[i] = try w.straight(low[i], low[j], corners[i], corners[j]);
        brows[i] = try w.straight(high[i], high[j], vec.add(corners[i], up), vec.add(corners[j], up));
    }
    var faces: [6]u64 = undefined;
    faces[0] = try w.face(try w.plane(up, ahead, @splat(0)), false, &.{&.{ -feet[3], -feet[2], -feet[1], -feet[0] }});
    faces[1] = try w.face(top, true, &.{&brows});
    for (sides, faces[2..], 0..) |normal, *face, i| {
        const j = (i + 1) % 4;
        face.* = try w.face(try w.plane(normal, up, corners[i]), true, &.{&.{ feet[i], posts[j], -brows[i], -posts[i] }});
    }
    return w.brep(&faces);
}

test "a ruled face holds both ends of its rails to the declared precision" {
    // The curve quality alone would let either defect pass.
    for ([_]?Quality{ null, .{ .chord_error = 1e-3, .max_angle = 0.2, .max_segments = 4096 } }) |quality| {
        for ([_]usize{ 0, 3 }) |row| for ([_]struct { f64, bool }{ .{ 0, true }, .{ 4e-6, true }, .{ 4e-4, false } }) |case| {
            errdefer std.debug.print("row {d} off by {d}\n", .{ row, case[0] });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var w = Writer{ .a = arena.allocator() };
            try expectPrecision(&w, try ruledCube(&w, row, case[0]), quality, case[1]);
        };
    }
}

test "a shell of curved edges stops without work or after a cancellation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };
    const id = try obliqueCylinder(&w, 0);
    var file = try w.parse();
    defer file.deinit();
    const token = @import("work.zig").Cancellation.init(1);
    for ([_]Work{ .{ .remaining = 0 }, .{ .cancellation = &token } }) |spent| {
        var work = spent;
        try testing.expectError(error.GeometryTooLarge, brep.collect(&file, a, file.byId(id).?, .identity(), fine, &work));
    }
}

test "a plane profile revolves about local Y with and without a surface position" {
    for ([_]bool{ false, true }) |placed| for ([_]bool{ false, true }) |polyline| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        const start = try w.put("IFCCARTESIANPOINT((0.4,0.))", .{});
        const curve = if (polyline)
            try w.put("IFCPOLYLINE((#{d},#{d}))", .{ start, try w.put("IFCCARTESIANPOINT((0.2,0.6))", .{}) })
        else blk: {
            const dir = try w.put("IFCDIRECTION((-0.2,0.6))", .{});
            const line = try w.put("IFCLINE(#{d},#{d})", .{ start, try w.put("IFCVECTOR(#{d},1.)", .{dir}) });
            break :blk try w.put("IFCTRIMMEDCURVE(#{d},(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE({e})),.T.,.PARAMETER.)", .{ line, @sqrt(@as(f64, 0.4)) });
        };
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{curve});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const origin: V = if (placed) .{ 1, 2, 3 } else @splat(0);
        const normal: V = if (placed) up else .{ 0, 1, 0 };
        const surface = if (placed)
            try w.put("IFCSURFACEOFREVOLUTION(#{d},#{d},#{d})", .{ profile, try w.frame(origin, .{ 0, -1, 0 }, ahead), axis })
        else
            try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ profile, axis });
        const end = vec.add(origin, vec.scale(normal, 0.6));
        const p = vec.add(origin, vec.scale(ahead, 0.4));
        const q = vec.add(end, vec.scale(ahead, 0.2));
        const a = try w.vertex(p);
        const b = try w.vertex(q);
        const low = try w.edge(a, a, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(origin, normal, ahead)}), true);
        const high = try w.edge(b, b, try w.put("IFCCIRCLE(#{d},0.2)", .{try w.frame(end, normal, ahead)}), true);
        const seam = try w.straight(a, b, p, q);
        const item = try w.brep(&.{
            try w.face(surface, true, &.{&.{ low, seam, -high, -seam }}),
            try w.face(try w.plane(normal, ahead, origin), false, &.{&.{-low}}),
            try w.face(try w.plane(normal, ahead, end), true, &.{&.{high}}),
        });
        const extent: V = if (placed) .{ 0.4, 0.4, 0 } else .{ 0.4, 0, 0.4 };
        try expectSolid(&w, item, pi * 0.056, vec.sub(origin, extent), vec.add(end, extent), 1e-3);
    };
}

const reach = 0.5;

/// A barrel around the z axis. The arc of its staves has a radius of 1.5 about
/// (-0.5, 0) in the xz plane, and that of the surface under them has `minor`.
/// Returns the solid and the height of its top.
fn barrel(w: *Writer, minor: f64) !struct { u64, f64 } {
    const rim = -0.5 + 1.5 * @cos(@as(f64, reach));
    const top = 1.5 * @sin(@as(f64, reach));
    const side = V{ 0, -1, 0 };
    const profile = try w.put("IFCTRIMMEDCURVE(#{d},(IFCPARAMETERVALUE({e})),(IFCPARAMETERVALUE({e})),.T.,.PARAMETER.)", .{
        try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ -0.5, 0, 0 }, side, ahead), minor }), -reach, reach,
    });
    const surface = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{
        try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{profile}),
        try w.put("IFCAXIS1PLACEMENT(#{d},$)", .{try w.point(@splat(0))}),
    });
    var v: [2][2]u64 = undefined; // level, side
    var rims: [2][2]i64 = undefined;
    for ([_]f64{ -top, top }, &v, &rims) |z, *ids, *arcs| {
        for ([_]f64{ rim, -rim }, ids) |x, *id| id.* = try w.vertex(.{ x, 0, z });
        const circle = try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ 0, 0, z }, up, ahead), rim });
        for (arcs, 0..) |*arc, i| arc.* = try w.edge(ids[i], ids[1 - i], circle, true);
    }
    const staves = [2]i64{
        try w.edge(v[0][0], v[1][0], try w.put("IFCCIRCLE(#{d},1.5)", .{try w.frame(.{ -0.5, 0, 0 }, side, ahead)}), true),
        try w.edge(v[0][1], v[1][1], try w.put("IFCCIRCLE(#{d},1.5)", .{try w.frame(.{ 0.5, 0, 0 }, .{ 0, 1, 0 }, .{ -1, 0, 0 })}), true),
    };
    const item = try w.brep(&.{
        try w.face(try w.plane(up, ahead, .{ 0, 0, -top }), false, &.{&.{ -rims[0][1], -rims[0][0] }}),
        try w.face(try w.plane(up, ahead, .{ 0, 0, top }), true, &.{&rims[1]}),
        try w.face(surface, true, &.{&.{ rims[0][0], staves[1], -rims[1][0], -staves[0] }}),
        try w.face(surface, true, &.{&.{ rims[0][1], staves[0], -rims[1][1], -staves[1] }}),
    });
    return .{ item, top };
}

test "a revolved arc whose centre lies beyond the axis forms a barrel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var w = Writer{ .a = arena.allocator() };
    const item, const top = try barrel(&w, 1.5);
    // Integrate pi x^2 dz over the arc.
    const s = @sin(@as(f64, reach));
    const volume = 1.5 * pi * (0.5 * s - 1.5 * (reach + @sin(@as(f64, 2 * reach)) / 2) + 4.5 * (s - s * s * s / 3));
    try expectSolid(&w, item, volume, .{ -1, -1, -top }, .{ 1, 1, top }, 5e-3);
}

test "a spline surface, polynomial or rational, closes on its boundary curves" {
    for ([_]bool{ false, true }) |rational| {
        errdefer std.debug.print("rational {}\n", .{rational});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        const heights = [3]V{ .{ 1, 1.5, 1 }, .{ 1.5, 3, 1.5 }, .{ 1, 1.5, 1 } };
        var net: [9]u64 = undefined;
        for (heights, 0..) |row, i| for (row, 0..) |z, j| {
            net[i * 3 + j] = try w.point(.{ @as(f64, @floatFromInt(i)) / 2, @as(f64, @floatFromInt(j)) / 2, z });
        };
        const surface = try w.put("{s}(2,2,({s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.{s})", .{
            if (rational) "IFCRATIONALBSPLINESURFACEWITHKNOTS" else "IFCBSPLINESURFACEWITHKNOTS",
            try w.refs(net[0..3]),
            try w.refs(net[3..6]),
            try w.refs(net[6..9]),
            if (rational) ",((2.,2.,2.),(2.,2.,2.),(2.,2.,2.))" else "",
        });
        const corners = [4]V{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
        var low: [4]u64 = undefined;
        var high: [4]u64 = undefined;
        for (corners, &low, &high) |p, *l, *h| {
            l.* = try w.vertex(p);
            h.* = try w.vertex(vec.add(p, up));
        }
        var posts: [4]i64 = undefined;
        var feet: [4]i64 = undefined;
        var brows: [4]i64 = undefined;
        for (0..4) |i| {
            const j = (i + 1) % 4;
            posts[i] = try w.straight(low[i], high[i], corners[i], vec.add(corners[i], up));
            feet[i] = try w.straight(low[i], low[j], corners[i], corners[j]);
            var middle = vec.scale(vec.add(corners[i], corners[j]), 0.5);
            middle[2] = 1.5;
            brows[i] = try w.edge(high[i], high[j], try w.spline(&.{ vec.add(corners[i], up), middle, vec.add(corners[j], up) }), true);
        }
        var faces: [6]u64 = undefined;
        faces[0] = try w.face(try w.plane(up, ahead, @splat(0)), false, &.{&.{ -feet[3], -feet[2], -feet[1], -feet[0] }});
        faces[1] = try w.face(surface, true, &.{&brows});
        for (0..4) |i| {
            const j = (i + 1) % 4;
            const along = vec.sub(corners[j], corners[i]);
            faces[2 + i] = try w.face(try w.plane(vec.cross(along, up), along, corners[i]), true, &.{&.{ feet[i], posts[j], -brows[i], -posts[i] }});
        }
        // Over a uniform grid the volume is the mean of the net's heights.
        const crown = (1.0 + 2 * 1.5 + 1.0) / 16.0 * 2 + (1.5 + 2 * 3.0 + 1.5) / 8.0;
        try expectSolid(&w, try w.brep(&faces), 13.0 / 9.0, @splat(0), .{ 1, 1, crown }, 2e-3);
    }
}

const lab = false;

/// Writes round solids in a frame of their own, tilted against every axis.
const Turned = struct {
    w: Writer,
    const x = V{ 2.0 / 3.0, 2.0 / 3.0, 1.0 / 3.0 };
    const y = V{ -2.0 / 3.0, 1.0 / 3.0, 2.0 / 3.0 };
    const z = V{ 1.0 / 3.0, -2.0 / 3.0, 2.0 / 3.0 };
    const origin = V{ 30, -7, 4 };

    fn direction(p: V) V {
        return vec.add(vec.scale(x, p[0]), vec.add(vec.scale(y, p[1]), vec.scale(z, p[2])));
    }
    fn place(p: V) V {
        return vec.add(origin, direction(p));
    }
    fn vertex(t: *Turned, p: V) !u64 {
        return t.w.vertex(place(p));
    }
    fn frame(t: *Turned, at: V, axis: V, side: V) !u64 {
        return t.w.frame(place(at), direction(axis), direction(side));
    }
    fn plane(t: *Turned, normal: V, side: V, at: V) !u64 {
        return t.w.plane(direction(normal), direction(side), place(at));
    }
    fn arc(t: *Turned, from: u64, to: u64, at: V, axis: V, side: V, radius: f64) !i64 {
        return t.w.edge(from, to, try t.w.put("IFCCIRCLE(#{d},{e})", .{ try t.frame(at, axis, side), radius }), true);
    }
    /// A whole circle about z that starts at x.
    fn circle(t: *Turned, radius: f64, height: f64) !i64 {
        const v = try t.vertex(.{ radius, 0, height });
        return t.arc(v, v, .{ 0, 0, height }, up, ahead, radius);
    }
    fn sphere(t: *Turned, radius: f64) !u64 {
        return t.w.put("IFCSPHERICALSURFACE(#{d},{e})", .{ try t.frame(@splat(0), up, ahead), radius });
    }
    fn torus(t: *Turned, major: f64, minor: f64) !u64 {
        return t.w.put("IFCTOROIDALSURFACE(#{d},{e},{e})", .{ try t.frame(@splat(0), up, ahead), major, minor });
    }
    fn cylinder(t: *Turned, radius: f64) !u64 {
        return t.w.put("IFCCYLINDRICALSURFACE(#{d},{e})", .{ try t.frame(@splat(0), up, ahead), radius });
    }
};

const Round = enum {
    elbow_halves,
    elbow_seam,
    elbow_bands,
    long_elbow,
    ring,
    rounded_disc,
    dome,
    dome_seam,
    deep_dome,
    octant,
    ball_seam,
    ball_vertex,
    zone_seam,
    napkin_ring,

    const major = 3.0;
    const minor = 1.0;

    /// The solid, and the first of its round faces alone, as a shell.
    fn write(self: Round, t: *Turned) !struct { solid: u64, round: u64, volume: f64 } {
        const w = &t.w;
        const tube = pi * minor * minor * major; // per radian
        switch (self) {
            .elbow_halves, .elbow_seam, .elbow_bands, .long_elbow => {
                const turn: f64 = if (self == .long_elbow) 1.75 * pi else pi / 2.0;
                const c = @cos(turn);
                const s = @sin(turn);
                const out = V{ c, s, 0 };
                const a = try t.vertex(.{ major + minor, 0, 0 });
                const b = try t.vertex(vec.scale(out, major + minor));
                const surface = try t.torus(major, minor);
                const first = try t.plane(.{ 0, -1, 0 }, ahead, .{ major, 0, 0 });
                const last = try t.plane(.{ -s, c, 0 }, out, vec.scale(out, major));
                const mid = vec.scale(out, major);
                var faces: []const u64 = undefined;
                if (self == .elbow_halves) {
                    const d = try t.vertex(.{ major - minor, 0, 0 });
                    const e = try t.vertex(vec.scale(out, major - minor));
                    const far = try t.arc(a, b, @splat(0), up, ahead, major + minor);
                    const near = try t.arc(d, e, @splat(0), up, ahead, major - minor);
                    // Both circles begin outside and go up.
                    const lower = [2]i64{ try t.arc(a, d, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor), try t.arc(d, a, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor) };
                    const upper = [2]i64{ try t.arc(b, e, mid, .{ s, -c, 0 }, out, minor), try t.arc(e, b, mid, .{ s, -c, 0 }, out, minor) };
                    faces = try w.a.dupe(u64, &.{
                        try w.face(surface, true, &.{&.{ far, upper[0], -near, -lower[0] }}),
                        try w.face(surface, true, &.{&.{ near, upper[1], -far, -lower[1] }}),
                        try w.face(first, true, &.{&.{ lower[0], lower[1] }}),
                        try w.face(last, true, &.{&.{ -upper[1], -upper[0] }}),
                    });
                } else {
                    const lower = try t.arc(a, a, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
                    const upper = try t.arc(b, b, mid, .{ s, -c, 0 }, out, minor);
                    const side = if (self != .elbow_seam)
                        try w.face(surface, true, &.{ &.{-lower}, &.{upper} })
                    else seam: {
                        const far = try t.arc(a, b, @splat(0), up, ahead, major + minor);
                        break :seam try w.face(surface, true, &.{&.{ far, upper, -far, -lower }});
                    };
                    faces = try w.a.dupe(u64, &.{ side, try w.face(first, true, &.{&.{lower}}), try w.face(last, true, &.{&.{-upper}}) });
                }
                return .{ .solid = try w.brep(faces), .round = try w.brep(faces[0..1]), .volume = tube * turn };
            },
            .ring => {
                const a = try t.vertex(.{ major + minor, 0, 0 });
                const far = try t.arc(a, a, @splat(0), up, ahead, major + minor);
                const section = try t.arc(a, a, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
                const solid = try w.brep(&.{try w.face(try t.torus(major, minor), true, &.{&.{ far, section, -far, -section }})});
                return .{ .solid = solid, .round = solid, .volume = tube * 2 * pi };
            },
            .rounded_disc => {
                // A disc of thickness 1 whose upper edge is a quarter torus.
                const rim = try t.circle(major + minor, 0);
                const top = try t.circle(major, minor);
                const base = [_]u64{
                    try w.face(try t.torus(major, minor), true, &.{ &.{rim}, &.{-top} }),
                    try w.face(try t.plane(up, ahead, .{ 0, 0, minor }), true, &.{&.{top}}),
                    try w.face(try t.plane(.{ 0, 0, -1 }, ahead, @splat(0)), true, &.{&.{-rim}}),
                };
                // Pappus for the quarter disc outside the core.
                const quarter = pi / 4.0 * 2 * pi * (major + 4.0 / (3 * pi));
                return .{ .solid = try w.brep(&base), .round = try w.brep(base[0..1]), .volume = pi * major * major * minor + quarter };
            },
            .dome, .dome_seam, .deep_dome => {
                const height: f64 = if (self == .deep_dome) -minor * 0.9999 else 0;
                const radius = @sqrt(minor * minor - height * height);
                const v = try t.vertex(.{ radius, 0, height });
                const rim = try t.arc(v, v, .{ 0, 0, height }, up, ahead, radius);
                const surface = try t.sphere(minor);
                const cap = if (self != .dome_seam) try w.face(surface, true, &.{&.{rim}}) else seam: {
                    const seam = try t.arc(v, try t.vertex(.{ 0, 0, minor }), @splat(0), .{ 0, -1, 0 }, ahead, minor);
                    break :seam try w.face(surface, true, &.{&.{ rim, seam, -seam }});
                };
                const floor = try w.face(try t.plane(.{ 0, 0, -1 }, ahead, .{ 0, 0, height }), true, &.{&.{-rim}});
                const h = minor - height;
                return .{ .solid = try w.brep(&.{ cap, floor }), .round = try w.brep(&.{cap}), .volume = pi * h * h * (3 * minor - h) / 3 };
            },
            .octant => {
                const axes = [3]V{ ahead, .{ 0, 1, 0 }, up };
                var corners: [3]u64 = undefined;
                for (axes, &corners) |axis, *id| id.* = try t.vertex(axis);
                const centre = try t.vertex(@splat(0));
                var arcs: [3]i64 = undefined;
                var rays: [3]i64 = undefined;
                for (0..3) |i| {
                    arcs[i] = try t.arc(corners[i], corners[(i + 1) % 3], @splat(0), axes[(i + 2) % 3], axes[i], 1);
                    rays[i] = try w.straight(centre, corners[i], Turned.place(@splat(0)), Turned.place(axes[i]));
                }
                var faces = [4]u64{ try w.face(try t.sphere(1), true, &.{&arcs}), 0, 0, 0 };
                for (0..3) |i| faces[i + 1] = try w.face(try t.plane(vec.scale(axes[(i + 2) % 3], -1), axes[i], @splat(0)), true, &.{&.{ rays[(i + 1) % 3], -arcs[i], -rays[i] }});
                return .{ .solid = try w.brep(&faces), .round = try w.brep(faces[0..1]), .volume = pi / 6.0 };
            },
            .ball_seam, .ball_vertex => {
                const south = try t.vertex(.{ 0, 0, -1 });
                const bound = if (self == .ball_seam) seam: {
                    const seam = try t.arc(south, try t.vertex(up), @splat(0), .{ 0, -1, 0 }, .{ 0, 0, -1 }, 1);
                    break :seam try w.boundary(&.{ seam, -seam }, true, true);
                } else try w.put("IFCFACEOUTERBOUND(#{d},.T.)", .{try w.put("IFCVERTEXLOOP(#{d})", .{south})});
                const solid = try w.brep(&.{try w.bounded(try t.sphere(1), true, &.{bound})});
                return .{ .solid = solid, .round = solid, .volume = 4 * pi / 3.0 };
            },
            .zone_seam => {
                // Between the latitudes of 30 degrees south and north.
                const r = @sqrt(0.75);
                const low = try t.vertex(.{ r, 0, -0.5 });
                const high = try t.vertex(.{ r, 0, 0.5 });
                const rims = [2]i64{ try t.arc(low, low, .{ 0, 0, -0.5 }, up, ahead, r), try t.arc(high, high, .{ 0, 0, 0.5 }, up, ahead, r) };
                const seam = try t.arc(low, high, @splat(0), .{ 0, -1, 0 }, ahead, 1);
                const faces = [_]u64{
                    try w.face(try t.sphere(1), true, &.{&.{ rims[0], seam, -rims[1], -seam }}),
                    try w.face(try t.plane(up, ahead, .{ 0, 0, 0.5 }), true, &.{&.{rims[1]}}),
                    try w.face(try t.plane(.{ 0, 0, -1 }, ahead, .{ 0, 0, -0.5 }), true, &.{&.{-rims[0]}}),
                };
                return .{ .solid = try w.brep(&faces), .round = try w.brep(faces[0..1]), .volume = pi * (1 - 1.0 / 12.0) };
            },
            .napkin_ring => {
                // A ball with a round hole through it, no face with a seam.
                const r = 0.6;
                const rims = [2]i64{ try t.circle(r, -0.8), try t.circle(r, 0.8) };
                const faces = [_]u64{
                    try w.face(try t.sphere(1), true, &.{ &.{rims[0]}, &.{-rims[1]} }),
                    try w.face(try t.cylinder(r), false, &.{ &.{-rims[0]}, &.{rims[1]} }),
                };
                return .{ .solid = try w.brep(&faces), .round = try w.brep(faces[0..1]), .volume = pi * 1.6 * 1.6 * 1.6 / 6.0 };
            },
        }
    }

    /// A point of the round surface: around the axis, then around the tube or
    /// up from the equator.
    fn at(self: Round, uv: [2]f64) V {
        const centre: f64 = if (self == .elbow_bands) major else 0;
        const r = centre + @cos(uv[1]);
        return .{ r * @cos(uv[0]), r * @sin(uv[0]), @sin(uv[1]) };
    }

    /// How far a point lies from the round surface, and which way is out.
    fn off(self: Round, p: V) struct { f64, V } {
        const d = vec.sub(p, Turned.origin);
        switch (self) {
            .elbow_halves, .elbow_seam, .elbow_bands, .long_elbow, .ring, .rounded_disc => {
                const h = vec.dot(d, Turned.z);
                const centre = vec.scale(vec.normalize(vec.sub(d, vec.scale(Turned.z, h))).?, major);
                const out = vec.sub(d, centre);
                return .{ vec.length(out) - minor, vec.normalize(out).? };
            },
            else => return .{ vec.length(d) - 1, vec.normalize(d).? },
        }
    }
};

test "faces on a sphere or a torus close their solid, follow the surface and point outward" {
    for (std.enums.values(Round)) |shape| for ([_]f64{ 1e-2, 1e-3 }) |chord| {
        errdefer std.debug.print("{t} at {d}\n", .{ shape, chord });
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const item = try shape.write(&t);
        var file = try t.w.parse();
        defer file.deinit();
        const quality = Quality{ .chord_error = chord, .max_angle = 0.35, .max_segments = 4096 };
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item.solid).?, .identity(), quality, &work)).?;
        const found = try closed_mesh.measure(a, solid);
        // Every vertex is on the solid, so chords only take volume away, but
        // where the surface is hollow.
        try testing.expectApproxEqRel(item.volume, found.volume, 6 * chord);
        const sheet = if (item.round == item.solid) solid else try brep.collectOpen(&file, a, file.byId(item.round).?, .identity(), quality, &work);
        var worst: f64 = 0;
        var flattest: f64 = 1;
        for (sheet.tris) |tri| {
            const p = [3]V{ sheet.verts[tri[0]], sheet.verts[tri[1]], sheet.verts[tri[2]] };
            const normal = vec.normalize(vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))).?;
            for (0..7) |i| for (0..7 - i) |j| {
                const u = @as(f64, @floatFromInt(i)) / 6;
                const v = @as(f64, @floatFromInt(j)) / 6;
                const q = vec.add(p[0], vec.add(vec.scale(vec.sub(p[1], p[0]), u), vec.scale(vec.sub(p[2], p[0]), v)));
                const distance, const out = shape.off(q);
                worst = @max(worst, @abs(distance));
                flattest = @min(flattest, vec.dot(normal, out));
            };
            for (p) |corner| try testing.expect(@abs(shape.off(corner)[0]) < 1e-9);
        }
        if (lab) std.debug.print("{t:14} chord {e:7.0}  {d:6} triangles  volume {d:9.6} of {d:9.6} ({e:8.1})  off {e:8.2}  cos {d:.4}  work {d}\n", .{ shape, chord, solid.tris.len, found.volume, item.volume, found.volume / item.volume - 1, worst, flattest, (1 << 29) - work.remaining });
        // A cell of a grid can sag along both of its directions at once.
        try testing.expect(worst <= 2 * chord);
        try testing.expect(flattest > 0.7);
    };
}

/// A loop of polylines around a patch of the parameters, counterclockwise.
fn patch(t: *Turned, shape: Round, lo: [2]f64, hi: [2]f64) ![]const i64 {
    const steps = 24;
    const corners = [4][2]f64{ lo, .{ hi[0], lo[1] }, hi, .{ lo[0], hi[1] } };
    var ends: [4]u64 = undefined;
    for (corners, &ends) |uv, *id| id.* = try t.vertex(shape.at(uv));
    const edges = try t.w.a.alloc(i64, 4);
    for (edges, 0..) |*edge, i| {
        const from = corners[i];
        const to = corners[(i + 1) % 4];
        var points: [steps + 1]V = undefined;
        for (&points, 0..) |*p, k| {
            const s = @as(f64, @floatFromInt(k)) / steps;
            p.* = Turned.place(shape.at(.{ from[0] + (to[0] - from[0]) * s, from[1] + (to[1] - from[1]) * s }));
        }
        edge.* = try t.w.edge(ends[i], ends[(i + 1) % 4], try t.w.polyline(&points), true);
    }
    return edges;
}

test "a band around a torus or a sphere keeps its holes, wherever its cut would fall" {
    // The cut would run along v = 0 of the elbow. The sphere has none.
    for ([_]Round{ .elbow_bands, .napkin_ring }) |shape| for ([_][2]f64{ .{ 0.5, -0.4 }, .{ 0.5, 0.05 }, .{ 0.02, -0.3 }, .{ 0.9, 2.8 } }) |at| {
        const torus = shape == .elbow_bands;
        if (!torus and at[1] > 1) continue;
        errdefer std.debug.print("{t} with a hole at {any}\n", .{ shape, at });
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const w = &t.w;
        const size = [2]f64{ 0.5, 0.6 };
        const hole = try patch(&t, shape, at, .{ at[0] + size[0], at[1] + size[1] });
        std.mem.reverse(i64, @constCast(hole));
        for (@constCast(hole)) |*edge| edge.* = -edge.*;
        var area: f64 = undefined;
        const loops: [2]i64 = if (torus) bands: {
            const lower = try t.vertex(.{ Round.major + Round.minor, 0, 0 });
            const upper = try t.vertex(.{ 0, Round.major + Round.minor, 0 });
            area = pi / 2.0 * 2 * pi * Round.major - size[0] * (Round.major * size[1] + @sin(at[1] + size[1]) - @sin(at[1]));
            break :bands .{ -try t.arc(lower, lower, .{ Round.major, 0, 0 }, .{ 0, -1, 0 }, ahead, 1), try t.arc(upper, upper, .{ 0, Round.major, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, 1) };
        } else zone: {
            area = 2 * pi * 1.6 - size[0] * (@sin(at[1] + size[1]) - @sin(at[1]));
            break :zone .{ try t.circle(0.6, -0.8), -try t.circle(0.6, 0.8) };
        };
        const item = try w.brep(&.{try w.face(if (torus) try t.torus(Round.major, Round.minor) else try t.sphere(1), true, &.{ loops[0..1], hole, loops[1..2] })});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const sheet = try brep.collectOpen(&file, a, file.byId(item).?, .identity(), .{ .chord_error = 1e-3, .max_angle = 0.35, .max_segments = 4096 }, &work);
        var found: f64 = 0;
        for (sheet.tris) |tri| found += vec.length(vec.cross(vec.sub(sheet.verts[tri[1]], sheet.verts[tri[0]]), vec.sub(sheet.verts[tri[2]], sheet.verts[tri[0]]))) / 2;
        try testing.expectApproxEqRel(area, found, 2e-3);
    };
}

test "a ball inside a box is a void when its sphere faces inward" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |outward| {
        var w = Writer{ .a = a };
        const box = try w.box(@splat(-2), @splat(4));
        const pole = try w.put("IFCVERTEXLOOP(#{d})", .{try w.vertex(up)});
        const ball = try w.bounded(try w.put("IFCSPHERICALSURFACE(#{d},1.)", .{try w.frame(@splat(0), up, ahead)}), outward, &.{try w.put("IFCFACEOUTERBOUND(#{d},.T.)", .{pole})});
        const item = try w.put("IFCADVANCEDBREPWITHVOIDS(#{d},(#{d}))", .{ box - 1, try w.put("IFCCLOSEDSHELL((#{d}))", .{ball}) });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), fine, &work)).?;
        const sign: f64 = if (outward) 1 else -1;
        try closed_mesh.expect(a, solid, 64 + sign * 4 * pi / 3.0, @splat(-2), @splat(2), 1e-2);
    }
}

/// A wing of two wavy cubic faces, the upper one and its mirror image.
fn wing(w: *Writer, length: f64) !u64 {
    const heights = [_]f64{ 0, 0.4, 0.48, 0 };
    const chords = [_]f64{ 0, 0, 1.6, 4 };
    const stations = [_]f64{ 0, 1.0 / 3.0, 2.0 / 3.0, 1 };
    const swell = [_]f64{ 0, 1.3, 0.8, 0 };
    const corners = [4]V{ @splat(0), .{ 4, 0, 0 }, .{ 4, length, 0 }, .{ 0, length, 0 } };
    var ids: [4]u64 = undefined;
    for (corners, &ids) |p, *id| id.* = try w.vertex(p);
    var edges: [4]i64 = undefined;
    for (&edges, 0..) |*edge, i| edge.* = try w.straight(ids[i], ids[(i + 1) % 4], corners[i], corners[(i + 1) % 4]);
    var faces: [2]u64 = undefined;
    for (&faces, [_]f64{ 1, -1 }) |*face, sign| {
        var rows: [4][]const u8 = undefined;
        for (&rows, chords, heights) |*row, x, z| {
            var points: [4]u64 = undefined;
            for (&points, stations, swell) |*p, v, s| p.* = try w.point(.{ x, length * v, sign * z * s });
            row.* = try w.refs(&points);
        }
        const surface = try w.put("IFCBSPLINESURFACEWITHKNOTS(3,3,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(4,4),(0.,1.),(0.,1.),.UNSPECIFIED.)", .{ rows[0], rows[1], rows[2], rows[3] });
        const under = [4]i64{ -edges[3], -edges[2], -edges[1], -edges[0] };
        face.* = try w.face(surface, sign > 0, &.{if (sign > 0) &edges else &under});
    }
    return w.brep(&faces);
}

test "a display solid without enough work starts again coarser, whole and closed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };
    const id = try wing(&w, 10);
    var file = try w.parse();
    defer file.deinit();
    const item = file.byId(id).?;
    const quality = Quality{ .chord_error = 1e-3, .max_angle = 0.35, .max_segments = 4096 };
    var culprit: ?u64 = null;
    var ample: Work = .{};
    const exact = (try brep.collectForDisplay(&file, a, item, .identity(), quality, &ample, &culprit)).?;
    try testing.expectEqual(null, culprit);
    // Enough for one of the two faces.
    const scarce = ((1 << 29) - ample.remaining) * 3 / 4;
    var work = Work{ .remaining = scarce };
    try testing.expectError(error.GeometryTooLarge, brep.collect(&file, a, item, .identity(), quality, &work));
    work = .{ .remaining = scarce };
    const coarse = (try brep.collectForDisplay(&file, a, item, .identity(), quality, &work, &culprit)).?;
    try testing.expect(file.byId(culprit.?).?.isType("IFCBSPLINESURFACEWITHKNOTS"));
    try testing.expect(coarse.tris.len < exact.tris.len / 2);
    const volume = (try closed_mesh.measure(a, exact)).volume;
    try testing.expectApproxEqRel(volume, (try closed_mesh.measure(a, coarse)).volume, 1e-2);
    // A product's scratch takes nothing back before the product is done. All
    // tries together need no more of it than one without a limit on its work.
    const Scratch = @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator;
    var roomy = Scratch.init(testing.allocator, 1 << 30, 1 << 16);
    defer roomy.deinit();
    ample = .{};
    _ = try brep.collectForDisplay(&file, roomy.allocator(), item, .identity(), quality, &ample, &culprit);
    var tight = Scratch.init(testing.allocator, roomy.high_water_bytes, 1 << 16);
    defer tight.deinit();
    work = .{ .remaining = scarce };
    _ = try brep.collectForDisplay(&file, tight.allocator(), item, .identity(), quality, &work, &culprit);
    // Without a chord error there is nothing to relax, and a cancellation ends
    // the first try.
    work = .{ .remaining = 1 };
    try testing.expectError(error.GeometryTooLarge, brep.collectForDisplay(&file, a, item, .identity(), null, &work, &culprit));
    var token = @import("work.zig").Cancellation.init(1);
    work = .{ .cancellation = &token };
    try testing.expectError(error.GeometryTooLarge, brep.collectForDisplay(&file, a, item, .identity(), quality, &work, &culprit));
}

/// Exact rational quadratic NURBS quarter-circle arc from start along +axis toward end.
fn nurbsQuarterArc(t: *Turned, from: u64, to: u64, centre: V, u_dir: V, v_dir: V, radius: f64) !i64 {
    const p0 = try t.w.point(Turned.place(vec.add(centre, vec.scale(u_dir, radius))));
    const p1 = try t.w.point(Turned.place(vec.add(centre, vec.add(vec.scale(u_dir, radius), vec.scale(v_dir, radius)))));
    const p2 = try t.w.point(Turned.place(vec.add(centre, vec.scale(v_dir, radius))));
    const w_mid = @sqrt(0.5);
    const curve = try t.w.put(
        "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.CIRCULAR_ARC.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,{e},1.))",
        .{ p0, p1, p2, w_mid },
    );
    return t.w.edge(from, to, curve, true);
}

test "sphere and torus faces accept ellipse and B-spline trims" {
    const quality = Quality{ .chord_error = 2e-3, .max_angle = 0.35, .max_segments = 4096 };
    // 1) Sphere dome bounded by a full IfcEllipse (equal semi-axes) on a tilted frame.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const v = try t.vertex(ahead);
        const rim = try t.w.edge(v, v, try t.w.put("IFCELLIPSE(#{d},1.,1.)", .{try t.frame(@splat(0), up, ahead)}), true);
        const item = try t.w.brep(&.{
            try t.w.face(try t.sphere(1), true, &.{&.{rim}}),
            try t.w.face(try t.plane(.{ 0, 0, -1 }, ahead, @splat(0)), true, &.{&.{-rim}}),
        });
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work)).?;
        const found = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(2.0 * pi / 3.0, found.volume, 1e-2);
    }
    // 2) Sphere octant bounded by rational quadratic B-spline arcs.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const axes = [3]V{ ahead, .{ 0, 1, 0 }, up };
        var corners: [3]u64 = undefined;
        for (axes, &corners) |axis, *id| id.* = try t.vertex(axis);
        const centre = try t.vertex(@splat(0));
        var arcs: [3]i64 = undefined;
        var rays: [3]i64 = undefined;
        for (0..3) |i| {
            arcs[i] = try nurbsQuarterArc(&t, corners[i], corners[(i + 1) % 3], @splat(0), axes[i], axes[(i + 1) % 3], 1);
            rays[i] = try t.w.straight(centre, corners[i], Turned.place(@splat(0)), Turned.place(axes[i]));
        }
        var faces = [4]u64{ try t.w.face(try t.sphere(1), true, &.{&arcs}), 0, 0, 0 };
        for (0..3) |i| faces[i + 1] = try t.w.face(try t.plane(vec.scale(axes[(i + 2) % 3], -1), axes[i], @splat(0)), true, &.{&.{ rays[(i + 1) % 3], -arcs[i], -rays[i] }});
        const item = try t.w.brep(&faces);
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work)).?;
        const found = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(pi / 6.0, found.volume, 1e-2);
    }
    // 3) Torus elbow bounded by IfcEllipse rims and rational B-spline meridians.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = Round.major;
        const minor = Round.minor;
        const p_a = try t.vertex(.{ major + minor, 0, 0 });
        const p_b = try t.vertex(.{ 0, major + minor, 0 });
        const p_c = try t.vertex(.{ major - minor, 0, 0 });
        const p_d = try t.vertex(.{ 0, major - minor, 0 });
        const p_t0 = try t.vertex(.{ major, 0, minor });
        const p_t1 = try t.vertex(.{ 0, major, minor });
        const p_b0 = try t.vertex(.{ major, 0, -minor });
        const p_b1 = try t.vertex(.{ 0, major, -minor });
        // Outer and inner parallels as IfcEllipse; tube meridians as rational B-splines.
        const far = try t.w.edge(p_a, p_b, try t.w.put("IFCELLIPSE(#{d},{e},{e})", .{ try t.frame(@splat(0), up, ahead), major + minor, major + minor }), true);
        const near = try t.w.edge(p_c, p_d, try t.w.put("IFCELLIPSE(#{d},{e},{e})", .{ try t.frame(@splat(0), up, ahead), major - minor, major - minor }), true);
        const lo0 = try nurbsQuarterArc(&t, p_a, p_t0, .{ major, 0, 0 }, ahead, up, minor);
        const lo1 = try nurbsQuarterArc(&t, p_t0, p_c, .{ major, 0, 0 }, up, .{ -1, 0, 0 }, minor);
        const lo2 = try nurbsQuarterArc(&t, p_c, p_b0, .{ major, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, -1 }, minor);
        const lo3 = try nurbsQuarterArc(&t, p_b0, p_a, .{ major, 0, 0 }, .{ 0, 0, -1 }, ahead, minor);
        const hi0 = try nurbsQuarterArc(&t, p_b, p_t1, .{ 0, major, 0 }, .{ 0, 1, 0 }, up, minor);
        const hi1 = try nurbsQuarterArc(&t, p_t1, p_d, .{ 0, major, 0 }, up, .{ 0, -1, 0 }, minor);
        const hi2 = try nurbsQuarterArc(&t, p_d, p_b1, .{ 0, major, 0 }, .{ 0, -1, 0 }, .{ 0, 0, -1 }, minor);
        const hi3 = try nurbsQuarterArc(&t, p_b1, p_b, .{ 0, major, 0 }, .{ 0, 0, -1 }, .{ 0, 1, 0 }, minor);
        const surface = try t.torus(major, minor);
        const first = try t.plane(.{ 0, -1, 0 }, ahead, .{ major, 0, 0 });
        const last = try t.plane(.{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, major, 0 });
        const item = try t.w.brep(&.{
            try t.w.face(surface, true, &.{&.{ far, hi0, hi1, -near, -lo1, -lo0 }}),
            try t.w.face(surface, true, &.{&.{ near, hi2, hi3, -far, -lo3, -lo2 }}),
            try t.w.face(first, true, &.{&.{ lo0, lo1, lo2, lo3 }}),
            try t.w.face(last, true, &.{&.{ -hi3, -hi2, -hi1, -hi0 }}),
        });
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work)).?;
        const found = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(pi * minor * minor * major * pi / 2.0, found.volume, 1e-2);
    }
}

test "sphere and torus edge-case rejections report clean diagnostics" {
    const quality = Quality{ .chord_error = 2e-3, .max_angle = 0.35, .max_segments = 4096 };
    // 1) Self-intersecting tori (minor == major and minor > major) and non-positive radii fail cleanly.
    for ([_][2]f64{ .{ 1.0, 1.0 }, .{ 1.0, 1.5 }, .{ 2.0, 0.0 }, .{ 2.0, -0.5 } }) |radii| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = radii[0];
        const minor = radii[1];
        const r_loop = @max(minor, 0.5);
        const v = try t.vertex(.{ major + r_loop, 0, 0 });
        const rim = try t.arc(v, v, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, r_loop);
        const item = try t.w.brep(&.{try t.w.face(try t.torus(major, minor), true, &.{&.{rim}})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit));
    }
    // 2) Unsupported single-loop wrap on a torus reports UnsupportedEntity naming the surface.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const v = try t.vertex(.{ Round.major + Round.minor, 0, 0 });
        const meridian = try t.arc(v, v, .{ Round.major, 0, 0 }, .{ 0, -1, 0 }, ahead, Round.minor);
        const surf = try t.torus(Round.major, Round.minor);
        const item = try t.w.brep(&.{try t.w.face(surf, true, &.{&.{meridian}})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.UnsupportedEntity, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit));
        try testing.expectEqual(surf, culprit);
    }
    // 3) Off-surface loop on a sphere reports MalformedGeometry, never UnsupportedEntity.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const rim = try t.circle(2.0, 0.0);
        const item = try t.w.brep(&.{try t.w.face(try t.sphere(1.0), true, &.{&.{rim}})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit));
    }
    // 4) Non-positive sphere radius and malformed vertex loop report MalformedGeometry.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const pole = try t.w.put("IFCVERTEXLOOP(#{d})", .{try t.vertex(up)});
        const item = try t.w.brep(&.{try t.w.bounded(try t.sphere(0.0), true, &.{try t.w.put("IFCFACEOUTERBOUND(#{d},.T.)", .{pole})})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
    // 5) Unsupported surface type names the offending surface ID in culprit.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const rim = try t.circle(1.0, 0.0);
        const cone = try t.w.put("IFCCONICALSURFACE(#{d},1.,0.5)", .{try t.frame(@splat(0), up, ahead)});
        const item = try t.w.brep(&.{try t.w.face(cone, true, &.{&.{rim}})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.UnsupportedEntity, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit));
        try testing.expectEqual(cone, culprit);
    }
    // 6) Inward-facing torus band (same_sense = false) as a void inside a box closes with reduced volume.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const box = try w.box(.{ -6, -6, -6 }, .{ 12, 12, 12 });
        const major: f64 = 3.0;
        const minor: f64 = 1.0;
        const p_a = try w.vertex(.{ major + minor, 0, 0 });
        const p_b = try w.vertex(.{ 0, major + minor, 0 });
        const lower = try w.edge(p_a, p_a, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ major, 0, 0 }, .{ 0, -1, 0 }, ahead), minor }), true);
        const upper = try w.edge(p_b, p_b, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ 0, major, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }), minor }), true);
        const surf = try w.put("IFCTOROIDALSURFACE(#{d},{e},{e})", .{ try w.frame(@splat(0), up, ahead), major, minor });
        const first = try w.plane(.{ 0, -1, 0 }, ahead, .{ major, 0, 0 });
        const last = try w.plane(.{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, major, 0 });
        // Reversed loops and same_sense = false carve the elbow as a void.
        const void_shell = try w.put("IFCCLOSEDSHELL((#{d},#{d},#{d}))", .{
            try w.face(surf, false, &.{ &.{lower}, &.{-upper} }),
            try w.face(first, false, &.{&.{-lower}}),
            try w.face(last, false, &.{&.{upper}}),
        });
        const item = try w.put("IFCADVANCEDBREPWITHVOIDS(#{d},(#{d}))", .{ box - 1, void_shell });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work)).?;
        const expected = 12.0 * 12.0 * 12.0 - pi * minor * minor * major * pi / 2.0;
        try closed_mesh.expect(a, solid, expected, .{ -6, -6, -6 }, .{ 6, 6, 6 }, 2e-2);
    }
    // 7) Multi-turn seam-bounded torus loops (2 and 3 revolutions) reject periodic self-overlap.
    for ([_]usize{ 2, 3 }) |turns| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = Round.major;
        const minor = Round.minor;
        const steps_per_rev: usize = 96;
        const total_steps = turns * steps_per_rev;
        const pts = try a.alloc(V, total_steps + 1);
        for (pts, 0..) |*p, i| {
            const angle = std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps_per_rev));
            p.* = Turned.place(.{ (major + minor) * @cos(angle), (major + minor) * @sin(angle), 0 });
        }
        const v = try t.vertex(.{ major + minor, 0, 0 });
        const parallel = try t.w.edge(v, v, try t.w.polyline(pts), true);
        const meridian = try t.arc(v, v, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
        const item = try t.w.brep(&.{try t.w.face(try t.torus(major, minor), true, &.{&.{ parallel, meridian, -parallel, -meridian }})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
    // 8) Off-surface sphere vertex loop and off-surface paired seam both fail cleanly,
    //    and valid seamed spheres compact away unreferenced seam vertices.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const far_v = try t.vertex(.{ 0, 0, 100 });
        const vloop = try t.w.put("IFCVERTEXLOOP(#{d})", .{far_v});
        const item = try t.w.brep(&.{try t.w.bounded(try t.sphere(1), true, &.{try t.w.put("IFCFACEOUTERBOUND(#{d},.T.)", .{vloop})})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const south = try t.vertex(.{ 0, 0, -100 });
        const north = try t.vertex(.{ 0, 0, 100 });
        const bad_seam = try t.arc(south, north, @splat(0), .{ 0, -1, 0 }, .{ 0, 0, -1 }, 100);
        const item = try t.w.brep(&.{try t.w.face(try t.sphere(1), true, &.{&.{ bad_seam, -bad_seam }})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const shape = try Round.ball_seam.write(&t);
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(shape.solid).?, .identity(), quality, &work)).?;
        const referenced = try a.alloc(bool, solid.verts.len);
        @memset(referenced, false);
        for (solid.tris) |tri| for (tri) |vi| {
            referenced[vi] = true;
        };
        for (referenced) |used| try testing.expect(used);
    }
}

test "reversed octant on a sphere routes to stereographic complement and closes a full ball" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = Turned{ .w = .{ .a = a } };
    const axes = [3]V{ ahead, .{ 0, 1, 0 }, up };
    var corners: [3]u64 = undefined;
    for (axes, &corners) |axis, *id| id.* = try t.vertex(axis);
    var arcs: [3]i64 = undefined;
    for (0..3) |i| {
        arcs[i] = try t.arc(corners[i], corners[(i + 1) % 3], @splat(0), axes[(i + 2) % 3], axes[i], 1);
    }
    const surf = try t.sphere(1);
    const small = try t.w.face(surf, true, &.{&arcs});
    const complement = try t.w.face(surf, true, &.{&.{ -arcs[2], -arcs[1], -arcs[0] }});
    const comp_only = try t.w.brep(&.{complement});
    const whole = try t.w.brep(&.{ small, complement });
    var file = try t.w.parse();
    defer file.deinit();
    const quality = Quality{ .chord_error = 2e-3, .max_angle = 0.35, .max_segments = 4096 };
    var work: Work = .{};
    const sheet = try brep.collectOpen(&file, a, file.byId(comp_only).?, .identity(), quality, &work);
    var area_sum: f64 = 0;
    for (sheet.tris) |tri| {
        const p = [3]V{ sheet.verts[tri[0]], sheet.verts[tri[1]], sheet.verts[tri[2]] };
        const cross = vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]));
        const mid = vec.scale(vec.add(p[0], vec.add(p[1], p[2])), 1.0 / 3.0);
        try testing.expect(vec.dot(cross, vec.sub(mid, Turned.origin)) > 0);
        area_sum += vec.length(cross) / 2;
    }
    try testing.expectApproxEqRel(3.5 * pi, area_sum, 1e-2);
    const solid = (try brep.collect(&file, a, file.byId(whole).?, .identity(), quality, &work)).?;
    const found = try closed_mesh.measure(a, solid);
    try testing.expectApproxEqRel(4.0 * pi / 3.0, found.volume, 1e-2);
}

test "torus grid rejects meridian sweeps past one revolution and reversed contractible bounds" {
    const quality = Quality{ .chord_error = 2e-3, .max_angle = 0.35, .max_segments = 4096 };
    // 1) A 5*pi/2 polyline meridian paired with a 3*pi/2 circular meridian on a
    //    major=3, minor=1 torus wraps twice around the tube and must fail cleanly.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = Round.major;
        const minor = Round.minor;
        const v0 = try t.vertex(.{ major + minor, 0, 0 });
        const v1 = try t.vertex(.{ major, 0, minor });
        const outer = try t.arc(v0, v0, @splat(0), up, ahead, major + minor);
        const top = try t.arc(v1, v1, .{ 0, 0, minor }, up, ahead, major);
        // 5*pi/2 meridian polyline from v0 (theta=0) to v1 (theta=5*pi/2).
        const steps: usize = 120;
        const pts = try a.alloc(V, steps + 1);
        for (pts, 0..) |*p, i| {
            const theta = 2.5 * pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            p.* = Turned.place(.{ major + minor * @cos(theta), 0, minor * @sin(theta) });
        }
        const long_meridian = try t.w.edge(v0, v1, try t.w.polyline(pts), true);
        // 3*pi/2 circular meridian from v1 (theta=pi/2) back to v0 (theta=2*pi).
        const short_meridian = try t.arc(v1, v0, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
        const surf = try t.torus(major, minor);
        const item = try t.w.brep(&.{
            try t.w.face(surf, true, &.{&.{ outer, long_meridian, -top, -long_meridian }}),
            try t.w.face(surf, true, &.{&.{ top, short_meridian, -outer, -short_meridian }}),
        });
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
    // 2) Reversed contractible torus patch (U, V in [0, pi/2], same_sense = true)
    //    never silently flips into the 8.97-area interior patch; it rejects
    //    cleanly as UnsupportedEntity naming the IfcToroidalSurface.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = Round.major;
        const minor = Round.minor;
        const p00 = try t.vertex(.{ major + minor, 0, 0 });
        const p10 = try t.vertex(.{ 0, major + minor, 0 });
        const p11 = try t.vertex(.{ 0, major, minor });
        const p01 = try t.vertex(.{ major, 0, minor });
        const e_bot = try t.arc(p00, p10, @splat(0), up, ahead, major + minor);
        const e_right = try t.arc(p10, p11, .{ 0, major, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, minor);
        const e_top = try t.arc(p01, p11, .{ 0, 0, minor }, up, ahead, major);
        const e_left = try t.arc(p00, p01, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
        const surf = try t.torus(major, minor);
        const forward = try t.w.face(surf, true, &.{&.{ e_bot, e_right, -e_top, -e_left }});
        const reversed = try t.w.face(surf, true, &.{&.{ e_left, e_top, -e_right, -e_bot }});
        const rev_only = try t.w.brep(&.{reversed});
        const combined = try t.w.brep(&.{ forward, reversed });
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.UnsupportedEntity, brep.collectOpen(&file, a, file.byId(rev_only).?, .identity(), quality, &work));
        try testing.expectError(error.UnsupportedEntity, brep.collectForDisplay(&file, a, file.byId(rev_only).?, .identity(), quality, &work, &culprit));
        try testing.expectEqual(surf, culprit);
        culprit = null;
        try testing.expectError(error.UnsupportedEntity, brep.collectForDisplay(&file, a, file.byId(combined).?, .identity(), quality, &work, &culprit));
        try testing.expectEqual(surf, culprit);
    }
    // 3) A right-side meridian polyline that bulges past 2*pi between generated
    //    grid rows must still be rejected at side breakpoints as MalformedGeometry.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const major = Round.major;
        const minor = Round.minor;
        const end_u = std.math.tau - 0.005;
        const p00 = try t.vertex(.{ major + minor, 0, 0 });
        const p10 = try t.vertex(.{ (major + minor) * @cos(end_u), (major + minor) * @sin(end_u), 0 });
        const p11 = try t.vertex(.{ major * @cos(end_u), major * @sin(end_u), minor });
        const p01 = try t.vertex(.{ major, 0, minor });
        const e_bot = try t.arc(p00, p10, @splat(0), up, ahead, major + minor);
        const e_top = try t.arc(p01, p11, .{ 0, 0, minor }, up, ahead, major);
        const e_left = try t.arc(p00, p01, .{ major, 0, 0 }, .{ 0, -1, 0 }, ahead, minor);
        var pts: [13]V = undefined;
        for (&pts, 0..) |*p, i| {
            const v = @as(f64, @floatFromInt(i)) * pi / 24.0;
            const u: f64 = if (i == 6) 0.003 else -0.005;
            const rad = major + minor * @cos(v);
            p.* = Turned.place(.{ rad * @cos(u), rad * @sin(u), minor * @sin(v) });
        }
        const e_right = try t.w.edge(p10, p11, try t.w.polyline(&pts), true);
        const surf = try t.torus(major, minor);
        const item = try t.w.brep(&.{try t.w.face(surf, true, &.{&.{ e_bot, e_right, -e_top, -e_left }})});
        var file = try t.w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collectOpen(&file, a, file.byId(item).?, .identity(), quality, &work));
    }
}

test "a cubic B-spline advanced brep face with zero-length boundary spans closes with full volume (#285)" {
    const gaps = [_]f64{ 0.3, 0.001, 0.0 };
    for (gaps) |gap| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        var front: [10]V = undefined;
        var rear: [10]V = undefined;
        for ([_]struct { y: f64, g: f64, out: *[10]V }{
            .{ .y = 0, .g = gap, .out = &front },
            .{ .y = 1, .g = 0.3, .out = &rear },
        }) |row| {
            const stops = [4]V{ .{ 0, row.y, 1 }, .{ row.g, row.y, 1 }, .{ 1 - row.g, row.y, 1 }, .{ 1, row.y, 1 } };
            row.out[0] = stops[0];
            for (0..3) |seg| for (1..4) |k| {
                const t = @as(f64, @floatFromInt(k)) / 3.0;
                row.out[seg * 3 + k] = vec.add(stops[seg], vec.scale(vec.sub(stops[seg + 1], stops[seg]), t));
            };
        }
        var net_rows: [10][]const u8 = undefined;
        for (0..10) |i| {
            var cols: [4]u64 = undefined;
            for (0..4) |k| {
                const t = @as(f64, @floatFromInt(k)) / 3.0;
                cols[k] = try w.point(vec.add(front[i], vec.scale(vec.sub(rear[i], front[i]), t)));
            }
            net_rows[i] = try w.refs(&cols);
        }
        var net_buf: std.ArrayListUnmanaged(u8) = .empty;
        for (net_rows, 0..) |r, i| {
            if (i != 0) try net_buf.append(w.a, ',');
            try net_buf.appendSlice(w.a, r);
        }
        const top_surface = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(3,3,({s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,3,3,4),(4,4),(0.,1.,2.,3.),(0.,1.),.UNSPECIFIED.)",
            .{net_buf.items},
        );
        const A = V{ 0, 0, 0 };
        const B = V{ 1, 0, 0 };
        const C = V{ 1, 1, 0 };
        const D = V{ 0, 1, 0 };
        const a = front[0];
        const b = front[9];
        const c = rear[9];
        const d = rear[0];
        const vA = try w.vertex(A);
        const vB = try w.vertex(B);
        const vC = try w.vertex(C);
        const vD = try w.vertex(D);
        const va = try w.vertex(a);
        const vb = try w.vertex(b);
        const vc = try w.vertex(c);
        const vd = try w.vertex(d);

        var front_pts: [10]u64 = undefined;
        var rear_pts: [10]u64 = undefined;
        for (0..10) |i| {
            front_pts[i] = try w.point(front[i]);
            rear_pts[i] = try w.point(rear[i]);
        }
        const front_curve = try w.put("IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.F.,.F.,(4,3,3,4),(0.,1.,2.,3.),.UNSPECIFIED.)", .{try w.refs(&front_pts)});
        const rear_curve = try w.put("IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.F.,.F.,(4,3,3,4),(0.,1.,2.,3.),.UNSPECIFIED.)", .{try w.refs(&rear_pts)});
        const e_ab = try w.edge(va, vb, front_curve, true);
        const e_dc = try w.edge(vd, vc, rear_curve, true);
        const e_bc = try w.straight(vb, vc, b, c);
        const e_da = try w.straight(vd, va, d, a);
        const e_AB = try w.straight(vA, vB, A, B);
        const e_BC = try w.straight(vB, vC, B, C);
        const e_CD = try w.straight(vC, vD, C, D);
        const e_DA = try w.straight(vD, vA, D, A);
        const e_Aa = try w.straight(vA, va, A, a);
        const e_Bb = try w.straight(vB, vb, B, b);
        const e_Cc = try w.straight(vC, vc, C, c);
        const e_Dd = try w.straight(vD, vd, D, d);

        const faces = [6]u64{
            try w.face(top_surface, true, &.{&.{ e_ab, e_bc, -e_dc, e_da }}),
            try w.face(try w.plane(.{ 0, 0, -1 }, .{ 1, 0, 0 }, A), true, &.{&.{ -e_CD, -e_BC, -e_AB, -e_DA }}),
            try w.face(try w.plane(.{ 0, -1, 0 }, .{ 1, 0, 0 }, A), true, &.{&.{ e_AB, e_Bb, -e_ab, -e_Aa }}),
            try w.face(try w.plane(.{ 0, 1, 0 }, .{ 1, 0, 0 }, C), true, &.{&.{ e_CD, e_Dd, e_dc, -e_Cc }}),
            try w.face(try w.plane(.{ 1, 0, 0 }, .{ 0, 1, 0 }, B), true, &.{&.{ e_BC, e_Cc, -e_bc, -e_Bb }}),
            try w.face(try w.plane(.{ -1, 0, 0 }, .{ 0, 1, 0 }, D), true, &.{&.{ e_DA, e_Aa, -e_da, -e_Dd }}),
        };
        try expectSolid(&w, try w.brep(&faces), 1.0, @splat(0), .{ 1, 1, 1 }, 1e-6);
    }
}

test "entirely collapsed B-spline edge on a far thin box is rejected as MalformedGeometry" {
    const Kind = enum { cubic, rational_cubic_unit, rational_linear_unequal, rational_cubic_unequal };
    for ([_]Kind{ .cubic, .rational_cubic_unit, .rational_linear_unequal, .rational_cubic_unequal }) |kind| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var w = Writer{ .a = arena.allocator() };
        const lo = V{ 1e8, 0, 0 };
        const size = V{ 1, 1, 1e-6 };
        var p: [8]V = undefined;
        var v: [8]u64 = undefined;
        for (&p, &v, 0..) |*corner, *id, i| {
            for (corner, lo, size, 0..) |*x, from, length, axis| x.* = from + if (i >> @intCast(axis) & 1 == 1) length else 0;
            id.* = try w.vertex(corner.*);
        }
        const collapsed_pt = try w.point(p[0]);
        const collapsed_curve = switch (kind) {
            .cubic => try w.put("IFCBSPLINECURVEWITHKNOTS(3,(#{d},#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.)", .{ collapsed_pt, collapsed_pt, collapsed_pt, collapsed_pt }),
            .rational_cubic_unit => try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#{d},#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.,(1.,1.,1.,1.))", .{ collapsed_pt, collapsed_pt, collapsed_pt, collapsed_pt }),
            .rational_linear_unequal => try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.,(0.01,2.74))", .{ collapsed_pt, collapsed_pt }),
            .rational_cubic_unequal => try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(3,(#{d},#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.,(1.,0.69,1.,1.))", .{ collapsed_pt, collapsed_pt, collapsed_pt, collapsed_pt }),
        };
        const rings = [6][4]u8{ .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 } };
        var edges: [8][8]i64 = @splat(@splat(0));
        var faces: [6]u64 = undefined;
        for (rings, &faces, 0..) |ring, *id, f| {
            var loop: [4]i64 = undefined;
            for (&loop, ring, 0..) |*edge_id, from, i| {
                const to = ring[(i + 1) % 4];
                if (edges[from][to] == 0) {
                    edges[from][to] = if (from == 0 and to == 4)
                        try w.edge(v[from], v[to], collapsed_curve, true)
                    else
                        try w.straight(v[from], v[to], p[from], p[to]);
                    edges[to][from] = -edges[from][to];
                }
                edge_id.* = edges[from][to];
            }
            var normal: V = @splat(0);
            normal[f / 2] = if (f % 2 == 1) 1 else -1;
            var x: V = @splat(0);
            x[(f / 2 + 1) % 3] = 1;
            id.* = try w.face(try w.plane(normal, x, p[ring[0]]), true, &.{&loop});
        }
        const item = try w.brep(&faces);
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(
            error.MalformedGeometry,
            brep.collect(&file, w.a, file.byId(item).?, .identity(), fine, &work),
        );
    }
}

test "curved IfcAdvancedFace in IfcShellBasedSurfaceModel and IfcFaceBasedSurfaceModel preserves dome curvature and rejects unsupported surfaces (#293)" {
    const mapping = @import("mapping.zig");
    const diag = @import("diagnostics.zig");
    for ([_]f64{ 0.0, 1.0 }) |bow| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        // Declare metre units so surface model default curve quality resolves to 0.5 mm.
        const si = try w.put("IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)", .{});
        const unit_assign = try w.put("IFCUNITASSIGNMENT((#{d}))", .{si});
        _ = try w.put("IFCPROJECT('0000000000000000000293',$,'P',$,$,$,$,$,#{d})", .{unit_assign});

        var net: [4][4]u64 = undefined;
        var net_pts: [4][4]V = undefined;
        for (0..4) |i| {
            for (0..4) |j| {
                const z: f64 = if ((i == 1 or i == 2) and (j == 1 or j == 2)) 40.0 / 9.0 else 0.0;
                const y: f64 = 10.0 * @as(f64, @floatFromInt(j)) / 3.0 - (if (j == 0 and (i == 1 or i == 2)) bow else 0.0);
                net_pts[i][j] = .{ 10.0 * @as(f64, @floatFromInt(i)) / 3.0, y, z };
                net[i][j] = try w.point(net_pts[i][j]);
            }
        }
        const corners = [4]u64{ net[0][0], net[3][0], net[3][3], net[0][3] };
        const corner_pts = [4]V{ net_pts[0][0], net_pts[3][0], net_pts[3][3], net_pts[0][3] };
        var verts: [4]u64 = undefined;
        for (corners, &verts) |pt, *v| v.* = try w.put("IFCVERTEXPOINT(#{d})", .{pt});
        const front_pts = [4]u64{ net[0][0], net[1][0], net[2][0], net[3][0] };
        const front = try w.put("IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.)", .{try w.refs(&front_pts)});
        const edges = [4]i64{
            try w.edge(verts[0], verts[1], front, true),
            try w.straight(verts[1], verts[2], corner_pts[1], corner_pts[2]),
            try w.straight(verts[2], verts[3], corner_pts[2], corner_pts[3]),
            try w.straight(verts[3], verts[0], corner_pts[3], corner_pts[0]),
        };
        var row_strs: [4][]const u8 = undefined;
        for (0..4) |i| row_strs[i] = try w.refs(&net[i]);
        const dome_surf = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(3,3,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(4,4),(0.,1.),(0.,1.),.UNSPECIFIED.)",
            .{ row_strs[0], row_strs[1], row_strs[2], row_strs[3] },
        );
        const dome_face = try w.face(dome_surf, true, &.{&edges});
        const rev_edges = [4]i64{ -edges[3], -edges[2], -edges[1], -edges[0] };
        const base_face = try w.face(try w.plane(.{ 0, 0, -1 }, .{ 1, 0, 0 }, @splat(0)), false, &.{&rev_edges});

        const open_shell = try w.put("IFCOPENSHELL((#{d}))", .{dome_face});
        const sbsm = try w.put("IFCSHELLBASEDSURFACEMODEL((#{d}))", .{open_shell});
        const cfs = try w.put("IFCCONNECTEDFACESET((#{d}))", .{dome_face});
        const fbsm = try w.put("IFCFACEBASEDSURFACEMODEL((#{d}))", .{cfs});
        const planar_shell = try w.put("IFCOPENSHELL((#{d}))", .{base_face});
        const planar_sbsm = try w.put("IFCSHELLBASEDSURFACEMODEL((#{d}))", .{planar_shell});

        // Unsupported curved surface (IfcRectangularTrimmedSurface) must fail closed with UnsupportedEntity.
        const unsup_surf = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,1.,1.,.T.,.T.)", .{dome_surf});
        const unsup_face = try w.face(unsup_surf, true, &.{&edges});
        const unsup_shell = try w.put("IFCOPENSHELL((#{d}))", .{unsup_face});
        const unsup_sbsm = try w.put("IFCSHELLBASEDSURFACEMODEL((#{d}))", .{unsup_shell});

        var file = try w.parse();
        defer file.deinit();

        const dome_quality = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
        for ([_]u64{ sbsm, fbsm }) |model_id| {
            var issues: diag.Issues = .{};
            const faceted = (try mapping.collectFacetedWithQuality(&file, a, file.byId(model_id).?, .identity(), &issues, false, dome_quality, true, null, null)).?;
            try testing.expect(!issues.incomplete());
            try testing.expect(faceted.tris.len > 1000);
            var z_max: f64 = -std.math.inf(f64);
            var y_min: f64 = std.math.inf(f64);
            for (faceted.verts) |p| {
                z_max = @max(z_max, p[2]);
                y_min = @min(y_min, p[1]);
            }
            try testing.expectApproxEqAbs(@as(f64, 2.5), z_max, 0.01);
            try testing.expectApproxEqAbs(if (bow > 0) @as(f64, -0.75) else @as(f64, 0.0), y_min, 0.01);
        }

        // Planar IfcAdvancedFace with straight or curved B-spline trim in a surface model.
        {
            var issues: diag.Issues = .{};
            const faceted = (try mapping.collectFacetedWithQuality(&file, a, file.byId(planar_sbsm).?, .identity(), &issues, false, dome_quality, true, null, null)).?;
            try testing.expect(!issues.incomplete());
            var z_max: f64 = -std.math.inf(f64);
            var y_min: f64 = std.math.inf(f64);
            for (faceted.verts) |p| {
                z_max = @max(z_max, @abs(p[2]));
                y_min = @min(y_min, p[1]);
            }
            try testing.expect(z_max <= 1e-9);
            try testing.expectApproxEqAbs(if (bow > 0) @as(f64, -0.75) else @as(f64, 0.0), y_min, 0.01);
            if (bow > 0) try testing.expect(faceted.tris.len > 10);
        }

        // Unsupported curved surface must never flatten to a 2-triangle polygon.
        {
            var issues: diag.Issues = .{};
            try testing.expectError(
                error.UnsupportedEntity,
                mapping.collectFacetedWithQuality(&file, a, file.byId(unsup_sbsm).?, .identity(), &issues, false, dome_quality, true, null, null),
            );
            try testing.expect(issues.has(.unsupported_item));
        }
    }
}

test "closed ruled 3x1 B-spline face matches 6-face volume and scales linearly (#313)" {
    const buildLeaningOval = struct {
        fn build(w: *Writer, one_face: bool) !u64 {
            const size: f64 = 12.0;
            var net: [6][2]f64 = undefined;
            for (0..6) |i| {
                const ang = pi * @as(f64, @floatFromInt(i)) / 3.0;
                net[i] = .{ (size / 2.0) * @cos(ang), 0.3 * size * @sin(ang) };
            }
            const parts = [3][4]f64{
                .{ 1.0 / 6.0, 4.0 / 6.0, 1.0 / 6.0, 0.0 },
                .{ 0.0, 2.0 / 3.0, 1.0 / 3.0, 0.0 },
                .{ 0.0, 1.0 / 3.0, 2.0 / 3.0, 0.0 },
            };
            var rows_pts: [2][19]V = undefined;
            var rows_ids: [2][19]u64 = undefined;
            for ([_][2]f64{ .{ -4.0, 0.0 }, .{ 4.0, 16.0 } }, 0..) |lz, r| {
                for (0..6) |i| {
                    for (parts, 0..) |row, p_idx| {
                        var xy = [2]f64{ 0, 0 };
                        for (row, 0..) |weight, k| {
                            xy[0] += weight * net[(i + k) % 6][0];
                            xy[1] += weight * net[(i + k) % 6][1];
                        }
                        const idx = i * 3 + p_idx;
                        rows_pts[r][idx] = .{ xy[0] + lz[0], xy[1], lz[1] };
                        rows_ids[r][idx] = try w.point(rows_pts[r][idx]);
                    }
                }
                rows_pts[r][18] = rows_pts[r][0];
                rows_ids[r][18] = rows_ids[r][0];
            }
            const step: usize = if (one_face) 18 else 3;
            const count: usize = if (one_face) 1 else 6;
            var ends: [2][6]u64 = undefined;
            for (0..2) |r| for (0..count) |i| {
                ends[r][i] = try w.put("IFCVERTEXPOINT(#{d})", .{rows_ids[r][i * step]});
            };
            var rings: [2][6]i64 = undefined;
            for (0..2) |r| for (0..count) |i| {
                const seg = rows_ids[r][i * step .. (i + 1) * step + 1];
                const curve = if (one_face)
                    try w.put("IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.T.,.F.,(4,3,3,3,3,3,4),(0.,1.,2.,3.,4.,5.,6.),.UNSPECIFIED.)", .{try w.refs(seg)})
                else
                    try w.put("IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.F.,.F.,(4,4),(0.,1.),.UNSPECIFIED.)", .{try w.refs(seg)});
                rings[r][i] = try w.edge(ends[r][i], ends[r][(i + 1) % count], curve, true);
            };
            var up_edges: [6]i64 = undefined;
            for (0..count) |i| {
                const pl = try w.put("IFCPOLYLINE((#{d},#{d}))", .{ rows_ids[0][i * step], rows_ids[1][i * step] });
                up_edges[i] = try w.edge(ends[0][i], ends[1][i], pl, true);
            }
            var faces: std.ArrayListUnmanaged(u64) = .empty;
            for (0..count) |i| {
                var net_buf: std.ArrayListUnmanaged(u8) = .empty;
                for (0..step + 1) |k| {
                    if (k != 0) try net_buf.append(w.a, ',');
                    const pair = [2]u64{ rows_ids[0][i * step + k], rows_ids[1][i * step + k] };
                    try net_buf.appendSlice(w.a, try w.refs(&pair));
                }
                const surf = if (one_face)
                    try w.put("IFCBSPLINESURFACEWITHKNOTS(3,1,({s}),.UNSPECIFIED.,.T.,.F.,.F.,(4,3,3,3,3,3,4),(2,2),(0.,1.,2.,3.,4.,5.,6.),(0.,1.),.UNSPECIFIED.)", .{net_buf.items})
                else
                    try w.put("IFCBSPLINESURFACEWITHKNOTS(3,1,({s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.)", .{net_buf.items});
                const loop = [4]i64{ rings[0][i], up_edges[(i + 1) % count], -rings[1][i], -up_edges[i] };
                try faces.append(w.a, try w.face(surf, true, &.{&loop}));
            }
            var bot_loop: [6]i64 = undefined;
            var top_loop: [6]i64 = undefined;
            for (0..count) |i| {
                bot_loop[i] = -rings[0][count - 1 - i];
                top_loop[i] = rings[1][i];
            }
            try faces.append(w.a, try w.face(try w.plane(up, ahead, .{ 0, 0, 0 }), false, &.{bot_loop[0..count]}));
            try faces.append(w.a, try w.face(try w.plane(up, ahead, .{ 0, 0, 16 }), true, &.{top_loop[0..count]}));
            return w.brep(faces.items);
        }
    }.build;

    for ([_]f64{ 8e-3, 2e-3, 5e-4 }) |chord| {
        const quality = Quality{ .chord_error = chord, .max_angle = 0.35, .max_segments = 4096 };
        var one_tris: usize = 0;
        var six_tris: usize = 0;
        for ([_]bool{ true, false }) |one_face| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var w = Writer{ .a = a };
            const id = try buildLeaningOval(&w, one_face);
            var file = try w.parse();
            defer file.deinit();
            var work: Work = .{};
            const solid = (try brep.collect(&file, a, file.byId(id).?, .identity(), quality, &work)).?;
            try closed_mesh.expect(a, solid, 750.5, .{ -9.0, -3.0, 0 }, .{ 9.0, 3.0, 16 }, 0.6);
            if (one_face) one_tris = solid.tris.len else six_tris = solid.tris.len;
        }
        try testing.expectEqual(six_tris, one_tris);
        if (chord == 5e-4) try testing.expect(one_tris >= 1500);
    }
}

test "crossed cubic rails get a bounded display retry and stay out of solids (#363)" {
    const src = @embedFile("../testing/advanced_step.ifc.txt");
    var file = try @import("../parser/parser.zig").parseBytes(testing.allocator, src, "step.ifc");
    defer file.deinit();
    const item = file.byId(173).?;
    const quality = Quality{ .chord_error = 0.0005, .max_angle = 0.35, .max_segments = 4096 };
    const Scratch = @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator;
    var scratch = Scratch.init(testing.allocator, 1 << 20, 1 << 16);
    defer scratch.deinit();
    const a = scratch.allocator();
    var work: Work = .{};
    try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, item, .identity(), quality, &work));
    try testing.expect((1 << 29) - work.remaining < 1 << 20);

    scratch.reset();
    var culprit: ?u64 = null;
    work = .{};
    const solid = (try brep.collectForDisplay(&file, a, item, .identity(), quality, &work, &culprit)).?;
    try testing.expectEqual(@as(?u64, 84), culprit);
    try testing.expect((1 << 29) - work.remaining < 1 << 21);
    try testing.expect(solid.tris.len < 1024);
    // Integral of the repaired cubic thickness times the plan Jacobian.
    try closed_mesh.expect(testing.allocator, solid, 0.34931853, .{ 2.553522577, -4.832610295, 2.618481323 }, .{ 4.467274722, -2.522524299, 2.86875 }, 0.0005);

    // Even two retries cannot cover the 1.52 mm crossing at this chord.
    scratch.reset();
    var tight = quality;
    tight.chord_error = 0.00005;
    work = .{};
    culprit = null;
    try testing.expectError(error.GeometryTooLarge, brep.collectForDisplay(&file, a, item, .identity(), tight, &work, &culprit));
    try testing.expectEqual(@as(?u64, 84), culprit);
    scratch.reset();
    var token = @import("work.zig").Cancellation.init(1);
    work = .{ .cancellation = &token };
    try testing.expectError(error.GeometryTooLarge, brep.collectForDisplay(&file, a, item, .identity(), quality, &work, &culprit));
}

test "standalone B-spline and rectangular trimmed surfaces (#295)" {
    const trimmed = @import("trimmed_surface.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };

    // 4x4 m bicubic Bezier dome: middle 4 control points at z = 3.0 -> exact crown z = 3 * 3/4 * 3/4 = 1.6875 m.
    var net: [4][4]u64 = undefined;
    var row_strs: [4][]const u8 = undefined;
    for (0..4) |i| {
        for (0..4) |j| {
            const z: f64 = if (i > 0 and i < 3 and j > 0 and j < 3) 3.0 else 0.0;
            net[i][j] = try w.point(.{ 4.0 * @as(f64, @floatFromInt(i)) / 3.0, 4.0 * @as(f64, @floatFromInt(j)) / 3.0, z });
        }
        row_strs[i] = try w.refs(&net[i]);
    }
    const dome = try w.put(
        "IFCBSPLINESURFACEWITHKNOTS(3,3,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(4,4),(0.,1.),(0.,1.),.UNSPECIFIED.)",
        .{ row_strs[0], row_strs[1], row_strs[2], row_strs[3] },
    );
    const rational_dome = try w.put(
        "IFCRATIONALBSPLINESURFACEWITHKNOTS(3,3,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(4,4),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.,1.,1.),(1.,2.,2.,1.),(1.,2.,2.,1.),(1.,1.,1.,1.)))",
        .{ row_strs[0], row_strs[1], row_strs[2], row_strs[3] },
    );
    const quarter_dome = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.5,0.5,1.,1.,.T.,.T.)", .{dome});
    const flipped_quarter = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},1.,0.5,0.5,1.,.F.,.T.)", .{dome});
    const flat_plane = try w.plane(up, ahead, @splat(0));
    const rect_plane = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,4.,4.,.T.,.T.)", .{flat_plane});

    // Elementary & swept surfaces under IfcRectangularTrimmedSurface.
    const origin_frame = try w.frame(@splat(0), up, ahead);
    const cyl = try w.put("IFCCYLINDRICALSURFACE(#{d},2.)", .{origin_frame});
    const cyl_quarter = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{e},3.,.T.,.T.)", .{ cyl, std.math.pi * 0.5 });
    const cyl_wrap = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},{e},0.,{e},3.,.T.,.T.)", .{ cyl, 1.5 * std.math.pi, 0.5 * std.math.pi });
    const cyl_comp = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{e},3.,.F.,.T.)", .{ cyl, std.math.pi * 0.5 });
    const sph = try w.put("IFCSPHERICALSURFACE(#{d},2.)", .{origin_frame});
    const sph_hemi = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{e},{e},.T.,.T.)", .{ sph, std.math.tau, std.math.pi * 0.5 });
    const tor = try w.put("IFCTOROIDALSURFACE(#{d},3.,1.)", .{origin_frame});
    const tor_patch = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{e},{e},.T.,.T.)", .{ tor, std.math.pi * 0.5, std.math.pi });

    const p0 = try w.point(.{ 1, 0, 0 });
    const p1 = try w.point(.{ 1, 0, 2 });
    const gen_pl = try w.put("IFCPOLYLINE((#{d},#{d}))", .{ p0, p1 });
    const gen_prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{gen_pl});
    const dir_y = try w.put("IFCDIRECTION((0.,1.,0.))", .{});
    const ext_surf = try w.put("IFCSURFACEOFLINEAREXTRUSION(#{d},$,#{d},4.)", .{ gen_prof, dir_y });
    const ext_trim = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,1.,0.5,.T.,.T.)", .{ext_surf});
    const axis_z = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(.{ 0, 0, 0 }), try w.put("IFCDIRECTION((0.,0.,1.))", .{}) });
    const rev_surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ gen_prof, axis_z });
    const rev_trim = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{e},1.,.T.,.T.)", .{ rev_surf, std.math.pi });

    // Invalid trims & unsupported basis surface.
    const bad_zero = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.5,0.5,0.5,1.,.T.,.T.)", .{dome});
    const bad_sense = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.5,0.5,1.,1.,.F.,.T.)", .{dome});
    const bad_domain = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},-0.1,0.5,1.,1.,.T.,.T.)", .{dome});
    const bad_sph_v = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,1.,2.0,.T.,.T.)", .{sph});
    const bad_cyl_span = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,7.0,1.,.T.,.T.)", .{cyl});
    const cone = try w.put("IFCCONICALSURFACE(#{d},1.,0.5)", .{origin_frame});
    const unsup_trim = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,1.,1.,.T.,.T.)", .{cone});

    var file = try w.parse();
    defer file.deinit();

    const q_fine = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    const q_coarse = Quality{ .chord_error = 2e-2, .max_angle = 0.5, .max_segments = 4096 };

    const meshArea = struct {
        fn area(m: @import("taxonomy.zig").Faceted) f64 {
            var sum: f64 = 0;
            for (m.tris) |t| {
                const pa = m.verts[t[0]];
                sum += 0.5 * vec.length(vec.cross(vec.sub(m.verts[t[1]], pa), vec.sub(m.verts[t[2]], pa)));
            }
            return sum;
        }
        fn maxZ(m: @import("taxonomy.zig").Faceted) f64 {
            var z: f64 = -std.math.inf(f64);
            for (m.verts) |p| z = @max(z, p[2]);
            return z;
        }
    };

    // 1. Whole dome & quarter dome crown height = 1.6875 m; quality sensitivity.
    var work: Work = .{};
    var culprit: ?u64 = null;
    const dome_fine = try trimmed.collectStandalone(&file, a, file.byId(dome).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectEqual(@as(?u64, null), culprit);
    try testing.expectApproxEqAbs(@as(f64, 1.6875), meshArea.maxZ(dome_fine), 1e-3);

    const dome_coarse = try trimmed.collectStandalone(&file, a, file.byId(dome).?, .identity(), q_coarse, &work, &culprit, true);
    try testing.expect(dome_fine.tris.len > dome_coarse.tris.len);

    // 2. Rational dome (higher interior weight pulls crown above 1.6875 m).
    const rat_mesh = try trimmed.collectStandalone(&file, a, file.byId(rational_dome).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expect(meshArea.maxZ(rat_mesh) > 2.0);

    // 3. Quarter dome & flipped sense.
    const q_mesh = try trimmed.collectStandalone(&file, a, file.byId(quarter_dome).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqAbs(@as(f64, 1.6875), meshArea.maxZ(q_mesh), 1e-3);
    for (q_mesh.verts) |p| {
        try testing.expect(p[0] >= 2.0 - 1e-6 and p[1] >= 2.0 - 1e-6);
    }
    const flip_mesh = try trimmed.collectStandalone(&file, a, file.byId(flipped_quarter).?, .identity(), q_fine, &work, &culprit, true);
    var sum_nz_pos: f64 = 0;
    for (q_mesh.tris) |t| sum_nz_pos += vec.cross(vec.sub(q_mesh.verts[t[1]], q_mesh.verts[t[0]]), vec.sub(q_mesh.verts[t[2]], q_mesh.verts[t[0]]))[2];
    var sum_nz_neg: f64 = 0;
    for (flip_mesh.tris) |t| sum_nz_neg += vec.cross(vec.sub(flip_mesh.verts[t[1]], flip_mesh.verts[t[0]]), vec.sub(flip_mesh.verts[t[2]], flip_mesh.verts[t[0]]))[2];
    try testing.expect(sum_nz_pos > 0 and sum_nz_neg < 0);

    // 4. Planar rectangle: exact 2 triangles, area 16.
    const plane_mesh = try trimmed.collectStandalone(&file, a, file.byId(rect_plane).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectEqual(@as(usize, 2), plane_mesh.tris.len);
    try testing.expectApproxEqAbs(@as(f64, 16.0), meshArea.area(plane_mesh), 1e-9);

    // 5. Elementary & swept rectangular trims.
    const cyl_q_mesh = try trimmed.collectStandalone(&file, a, file.byId(cyl_quarter).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 2.0 * (std.math.pi * 0.5) * 3.0), meshArea.area(cyl_q_mesh), 2e-3);

    const cyl_w_mesh = try trimmed.collectStandalone(&file, a, file.byId(cyl_wrap).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 2.0 * std.math.pi * 3.0), meshArea.area(cyl_w_mesh), 2e-3);

    const cyl_c_mesh = try trimmed.collectStandalone(&file, a, file.byId(cyl_comp).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 2.0 * (1.5 * std.math.pi) * 3.0), meshArea.area(cyl_c_mesh), 2e-3);

    const sph_mesh = try trimmed.collectStandalone(&file, a, file.byId(sph_hemi).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 2.0 * std.math.pi * 4.0), meshArea.area(sph_mesh), 5e-3);

    const tor_mesh = try trimmed.collectStandalone(&file, a, file.byId(tor_patch).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 0.25 * 0.5 * 4.0 * std.math.pi * std.math.pi * 3.0 * 1.0), meshArea.area(tor_mesh), 1e-2);

    const ext_mesh = try trimmed.collectStandalone(&file, a, file.byId(ext_trim).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqAbs(@as(f64, 4.0), meshArea.area(ext_mesh), 1e-9);

    const rev_mesh = try trimmed.collectStandalone(&file, a, file.byId(rev_trim).?, .identity(), q_fine, &work, &culprit, true);
    try testing.expectApproxEqRel(@as(f64, 2.0 * std.math.pi), meshArea.area(rev_mesh), 5e-3);

    // 6. Invalid trims fail closed with MalformedGeometry; unsupported basis fails with UnsupportedEntity.
    for ([_]u64{ bad_zero, bad_sense, bad_domain, bad_sph_v, bad_cyl_span }) |bad_id| {
        try testing.expectError(error.MalformedGeometry, trimmed.collectStandalone(&file, a, file.byId(bad_id).?, .identity(), q_fine, &work, &culprit, true));
    }
    culprit = null;
    try testing.expectError(error.UnsupportedEntity, trimmed.collectStandalone(&file, a, file.byId(unsup_trim).?, .identity(), q_fine, &work, &culprit, true));
    try testing.expectEqual(@as(?u64, cone), culprit);

    // 7. Display coarsening with resource_limit culprit when work budget is tight.
    var ample: Work = .{};
    var ample_culprit: ?u64 = null;
    const exact_dome = try trimmed.collectStandalone(&file, a, file.byId(dome).?, .identity(), q_fine, &ample, &ample_culprit, true);
    try testing.expectEqual(@as(?u64, null), ample_culprit);
    const scarce = ((1 << 29) - ample.remaining) / 2;
    var coarse_work = Work{ .remaining = scarce };
    var reduced: ?u64 = null;
    try testing.expectError(error.GeometryTooLarge, trimmed.collectStandalone(&file, a, file.byId(dome).?, .identity(), q_fine, &coarse_work, &reduced, false));
    coarse_work = Work{ .remaining = scarce };
    reduced = null;
    const coarsened = try trimmed.collectStandalone(&file, a, file.byId(dome).?, .identity(), q_fine, &coarse_work, &reduced, true);
    try testing.expectEqual(@as(?u64, dome), reduced);
    try testing.expect(coarsened.tris.len < exact_dome.tris.len);
    try testing.expectApproxEqAbs(@as(f64, 1.6875), meshArea.maxZ(coarsened), 1e-2);
}

test "standalone B-spline orientation and strict max_segments caps (Round-1 #6 and #7)" {
    const trimmed = @import("trimmed_surface.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };

    // #6A: Regular degree-(1,1) planar trapezoid [(0,0,0),(1,0,0)] / [(0,0.01,0),(1,1,0)].
    const t00 = try w.point(.{ 0, 0, 0 });
    const t01 = try w.point(.{ 1, 0, 0 });
    const t10 = try w.point(.{ 0, 0.01, 0 });
    const t11 = try w.point(.{ 1, 1, 0 });
    const trap = try w.put(
        "IFCBSPLINESURFACEWITHKNOTS(1,1,((#{d},#{d}),(#{d},#{d})),.UNSPECIFIED.,.F.,.F.,.F.,(2,2),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.)",
        .{ t00, t01, t10, t11 },
    );

    // #6B: Curved 100:1 skewed biquadratic patch (non-planar) — zero reversed triangles.
    var c_rows: [3][3]u64 = undefined;
    for (0..3) |i| {
        const u: f64 = @as(f64, @floatFromInt(i)) * 0.5;
        for (0..3) |j| {
            const v: f64 = @as(f64, @floatFromInt(j)) * 0.5;
            const z: f64 = if (i == 1 and j == 1) 0.25 else 0.0;
            c_rows[i][j] = try w.point(.{ v, u * (0.01 + 0.99 * v), z });
        }
    }
    const curved_trap = try w.put(
        "IFCBSPLINESURFACEWITHKNOTS(2,2,((#{d},#{d},#{d}),(#{d},#{d},#{d}),(#{d},#{d},#{d})),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.)",
        .{ c_rows[0][0], c_rows[0][1], c_rows[0][2], c_rows[1][0], c_rows[1][1], c_rows[1][2], c_rows[2][0], c_rows[2][1], c_rows[2][2] },
    );

    // #7A: Radius-2 full cylinder needing 141 segments at 0.5 mm chord error.
    const origin_frame = try w.put("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{t00});
    const cyl = try w.put("IFCCYLINDRICALSURFACE(#{d},2.)", .{origin_frame});
    const full_cyl = try w.put("IFCRECTANGULARTRIMMEDSURFACE(#{d},0.,0.,{d:.15},2.,.T.,.T.)", .{ cyl, std.math.tau });

    // #7B: Rational quarter-cylinder B-spline (radius 2, height 2).
    const r00 = try w.point(.{ 2, 0, 0 });
    const r01 = try w.point(.{ 2, 0, 2 });
    const r10 = try w.point(.{ 2, 2, 0 });
    const r11 = try w.point(.{ 2, 2, 2 });
    const r20 = try w.point(.{ 0, 2, 0 });
    const r21 = try w.point(.{ 0, 2, 2 });
    const w_mid = @sqrt(0.5);
    const q_cyl_bspline = try w.put(
        "IFCRATIONALBSPLINESURFACEWITHKNOTS(2,1,((#{d},#{d}),(#{d},#{d}),(#{d},#{d})),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.),({d:.15},{d:.15}),(1.,1.)))",
        .{ r00, r01, r10, r11, r20, r21, w_mid, w_mid },
    );

    var file = try w.parse();
    defer file.deinit();

    const q_default = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    var work: Work = .{};
    var culprit: ?u64 = null;

    // #6A: Planar trapezoid emits exactly 2 triangles, area 0.505, every normal strictly -Z.
    const trap_mesh = try trimmed.collectStandalone(&file, a, file.byId(trap).?, .identity(), q_default, &work, &culprit, false);
    try testing.expectEqual(@as(usize, 2), trap_mesh.tris.len);
    var trap_area: f64 = 0;
    for (trap_mesh.tris) |t| {
        const n = vec.cross(vec.sub(trap_mesh.verts[t[1]], trap_mesh.verts[t[0]]), vec.sub(trap_mesh.verts[t[2]], trap_mesh.verts[t[0]]));
        try testing.expect(n[2] < 0);
        trap_area += 0.5 * vec.length(n);
    }
    try testing.expectApproxEqAbs(@as(f64, 0.505), trap_area, 1e-12);

    // #6B: Curved 100:1 skewed patch has zero reversed triangles (every tri normal has nz < 0).
    const ctrap_mesh = try trimmed.collectStandalone(&file, a, file.byId(curved_trap).?, .identity(), q_default, &work, &culprit, false);
    try testing.expect(ctrap_mesh.tris.len >= 4);
    for (ctrap_mesh.tris) |t| {
        const n = vec.cross(vec.sub(ctrap_mesh.verts[t[1]], ctrap_mesh.verts[t[0]]), vec.sub(ctrap_mesh.verts[t[2]], ctrap_mesh.verts[t[0]]));
        try testing.expect(n[2] < 0);
    }

    // #7A: Radius-2 full cylinder with max_segments = 100 fails in BOTH strict and display modes (never coarsens to 71).
    const q_cap100 = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 100 };
    for ([_]bool{ false, true }) |disp| {
        work = .{};
        culprit = null;
        try testing.expectError(error.GeometryTooLarge, trimmed.collectStandalone(&file, a, file.byId(full_cyl).?, .identity(), q_cap100, &work, &culprit, disp));
    }

    // #7B: Rational quarter-cylinder B-spline with max_segments = 3 fails in BOTH strict and display modes.
    const q_cap3 = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 3 };
    for ([_]bool{ false, true }) |disp| {
        work = .{};
        culprit = null;
        try testing.expectError(error.GeometryTooLarge, trimmed.collectStandalone(&file, a, file.byId(q_cyl_bspline).?, .identity(), q_cap3, &work, &culprit, disp));
    }
}

test "standalone extreme-weight rational bilinear patch never panics on grid sync (Round-2 #1)" {
    const trimmed = @import("trimmed_surface.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Writer{ .a = a };

    const p00 = try w.point(.{ 0, 0, 0 });
    const p01 = try w.point(.{ 0, 1, 0 });
    const p10 = try w.point(.{ 10, 0, 0 });
    const p11 = try w.point(.{ 10, 1, 1 });
    const rat_patch = try w.put(
        "IFCRATIONALBSPLINESURFACEWITHKNOTS(1,1,((#{d},#{d}),(#{d},#{d})),.UNSPECIFIED.,.F.,.F.,.F.,(2,2),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.,((1.,1.),(1.E6,1.E6)))",
        .{ p00, p01, p10, p11 },
    );

    var file = try w.parse();
    defer file.deinit();

    const q = Quality{ .chord_error = 0.005, .max_angle = 0.35, .max_segments = 1024 };
    var work: Work = .{};
    var culprit: ?u64 = null;
    const mesh = try trimmed.collectStandalone(&file, a, file.byId(rat_patch).?, .identity(), q, &work, &culprit, false);
    try testing.expect(mesh.tris.len >= 2);
    try testing.expectEqual(@as(?u64, null), culprit);
    for (mesh.tris) |t| {
        const pa = mesh.verts[t[0]];
        const pb = mesh.verts[t[1]];
        const pc = mesh.verts[t[2]];
        const n = vec.cross(vec.sub(pb, pa), vec.sub(pc, pa));
        try testing.expect(vec.length(n) > 0);
        try testing.expect(n[2] > 0);
    }
}

test "hyperboloid wedge near neck (#337)" {
    const A: f64 = 0.9;
    const S: f64 = 0.6;
    const FAR: f64 = 6.0;
    const Bow = struct {
        pts: [3]V,
        w: [3]f64,
    };
    const cutHyperbola = struct {
        fn run(p: [2]f64, q: [2]f64) Bow {
            const dx = q[0] - p[0];
            const dy = q[1] - p[1];
            const long = @sqrt(dx * dx + dy * dy);
            const ux = dx / long;
            const uy = dy / long;
            const t = p[0] * ux + p[1] * uy;
            const fx = p[0] - ux * t;
            const fy = p[1] - uy * t;
            const rest = fx * fx + fy * fy - A * A;
            const h = @sqrt(@abs(rest));
            if (rest > 0) {
                const lo = std.math.asinh(t / h);
                const hi = std.math.asinh((t + long) / h);
                const m = 0.5 * (lo + hi);
                const wm = std.math.cosh(0.5 * (hi - lo));
                const at = struct {
                    fn f(fx_: f64, fy_: f64, ux_: f64, uy_: f64, h_: f64, c: f64, s: f64) V {
                        return .{ fx_ + ux_ * h_ * s, fy_ + uy_ * h_ * s, -S * h_ * c };
                    }
                }.f;
                return .{
                    .pts = .{
                        at(fx, fy, ux, uy, h, std.math.cosh(lo), std.math.sinh(lo)),
                        at(fx, fy, ux, uy, h, std.math.cosh(m) / wm, std.math.sinh(m) / wm),
                        at(fx, fy, ux, uy, h, std.math.cosh(hi), std.math.sinh(hi)),
                    },
                    .w = .{ 1.0, wm, 1.0 },
                };
            }
            const k: f64 = if (t > 0) 1.0 else -1.0;
            const lo = k * std.math.acosh(@abs(t) / h);
            const hi = k * std.math.acosh(@abs(t + long) / h);
            const m = 0.5 * (lo + hi);
            const wm = std.math.cosh(0.5 * (hi - lo));
            const at = struct {
                fn f(fx_: f64, fy_: f64, ux_: f64, uy_: f64, h_: f64, k_: f64, c: f64, s: f64) V {
                    return .{ fx_ + k_ * ux_ * h_ * c, fy_ + k_ * uy_ * h_ * c, -k_ * S * h_ * s };
                }
            }.f;
            return .{
                .pts = .{
                    at(fx, fy, ux, uy, h, k, std.math.cosh(lo), std.math.sinh(lo)),
                    at(fx, fy, ux, uy, h, k, std.math.cosh(m) / wm, std.math.sinh(m) / wm),
                    at(fx, fy, ux, uy, h, k, std.math.cosh(hi), std.math.sinh(hi)),
                },
                .w = .{ 1.0, wm, 1.0 },
            };
        }
    }.run;

    const quality = Quality{ .chord_error = 5e-4, .max_angle = 0.35, .max_segments = 4096 };
    const cases = [_]struct { d: f64, expected: f64, straight_ruling: bool }{
        .{ .d = 0.5, .expected = 7.570, .straight_ruling = false },
        .{ .d = 0.7, .expected = 7.666, .straight_ruling = false },
        .{ .d = 0.8, .expected = 7.720, .straight_ruling = false },
        .{ .d = 0.899, .expected = 7.778, .straight_ruling = false },
        .{ .d = 0.900, .expected = 7.7786, .straight_ruling = true },
        .{ .d = 0.93, .expected = 7.796, .straight_ruling = false },
        .{ .d = 1.0, .expected = 7.840, .straight_ruling = false },
        .{ .d = 1.1, .expected = 7.905, .straight_ruling = false },
        .{ .d = 1.2, .expected = 7.973, .straight_ruling = false },
    };
    for (cases) |c| {
        const d = c.d;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const plan = [3][2]f64{ .{ 1.2, d }, .{ 4.5, d }, .{ 4.5, d + 1.5 } };
        var low: [3]V = undefined;
        var high: [3]V = undefined;
        var v_low: [3]u64 = undefined;
        var v_high: [3]u64 = undefined;
        for (plan, 0..) |pt, i| {
            low[i] = .{ pt[0], pt[1], -S * @sqrt(pt[0] * pt[0] + pt[1] * pt[1] - A * A) };
            high[i] = .{ pt[0], pt[1], 1.0 };
            v_low[i] = try w.vertex(low[i]);
            v_high[i] = try w.vertex(high[i]);
        }
        var under: [3]i64 = undefined;
        var over: [3]i64 = undefined;
        var up_e: [3]i64 = undefined;
        for (0..3) |i| {
            const j = (i + 1) % 3;
            if (i == 0 and c.straight_ruling) {
                // Exact neck distance d = A = 0.9: plane cuts the hyperboloid in a straight ruling.
                under[i] = try w.straight(v_low[i], v_low[j], low[i], low[j]);
            } else {
                const b = cutHyperbola(plan[i], plan[j]);
                const p0 = try w.point(b.pts[0]);
                const p1 = try w.point(b.pts[1]);
                const p2 = try w.point(b.pts[2]);
                const crv = try w.put(
                    "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,({e},{e},{e}))",
                    .{ p0, p1, p2, b.w[0], b.w[1], b.w[2] },
                );
                under[i] = try w.edge(v_low[i], v_low[j], crv, true);
            }
            over[i] = try w.straight(v_high[i], v_high[j], high[i], high[j]);
            up_e[i] = try w.straight(v_low[i], v_high[i], low[i], high[i]);
        }
        var ang_min: f64 = std.math.inf(f64);
        var ang_max: f64 = -std.math.inf(f64);
        for (plan) |pt| {
            const ang = std.math.atan2(pt[1], pt[0]);
            ang_min = @min(ang_min, ang);
            ang_max = @max(ang_max, ang);
        }
        const a0 = ang_min - 0.02;
        const b0 = ang_max + 0.02;
        const cm = @cos(0.5 * (b0 - a0));
        const mid_a = 0.5 * (a0 + b0);
        const hi_r = std.math.acosh(FAR / A);
        const wm = std.math.cosh(0.5 * hi_r);
        const r_pts = [3][2]f64{
            .{ A, 0.0 },
            .{ A * std.math.cosh(0.5 * hi_r) / wm, -S * A * std.math.sinh(0.5 * hi_r) / wm },
            .{ A * std.math.cosh(hi_r), -S * A * std.math.sinh(hi_r) },
        };
        const r_w = [3]f64{ 1.0, wm, 1.0 };
        const dirs = [3][2]f64{
            .{ @cos(a0), @sin(a0) },
            .{ @cos(mid_a) / cm, @sin(mid_a) / cm },
            .{ @cos(b0), @sin(b0) },
        };
        const u_w = [3]f64{ 1.0, cm, 1.0 };
        var row_strs: [3][]const u8 = undefined;
        for (0..3) |i| {
            var row_ids: [3]u64 = undefined;
            for (0..3) |j| {
                row_ids[j] = try w.point(.{ dirs[i][0] * r_pts[j][0], dirs[i][1] * r_pts[j][0], r_pts[j][1] });
            }
            row_strs[i] = try w.refs(&row_ids);
        }
        const hyper_patch = try w.put(
            "IFCRATIONALBSPLINESURFACEWITHKNOTS(2,2,({s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.,(({e},{e},{e}),({e},{e},{e}),({e},{e},{e})))",
            .{
                row_strs[0],     row_strs[1],     row_strs[2],
                u_w[0] * r_w[0], u_w[0] * r_w[1], u_w[0] * r_w[2],
                u_w[1] * r_w[0], u_w[1] * r_w[1], u_w[1] * r_w[2],
                u_w[2] * r_w[0], u_w[2] * r_w[1], u_w[2] * r_w[2],
            },
        );
        var faces: [5]u64 = undefined;
        faces[0] = try w.face(hyper_patch, true, &.{&.{ -under[2], -under[1], -under[0] }});
        faces[1] = try w.face(try w.plane(up, ahead, .{ 0, 0, 1 }), true, &.{&over});
        for (0..3) |i| {
            const j = (i + 1) % 3;
            const p = low[i];
            const q = low[j];
            faces[2 + i] = try w.face(
                try w.plane(.{ q[1] - p[1], p[0] - q[0], 0 }, .{ q[0] - p[0], q[1] - p[1], 0 }, p),
                true,
                &.{&.{ under[i], up_e[j], -over[i], -up_e[i] }},
            );
        }
        const item = try w.brep(&faces);
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        const solid = (try brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit)).?;
        try testing.expectEqual(@as(?u64, null), culprit);
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(c.expected, m.volume, 1e-3);
    }

    // Negative control: an edge lifted off the hyperboloid must still fail closed
    // and report the offending surface/curve culprit.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const d: f64 = 0.899;
        const plan = [3][2]f64{ .{ 1.2, d }, .{ 4.5, d }, .{ 4.5, d + 1.5 } };
        var low: [3]V = undefined;
        var v_low: [3]u64 = undefined;
        for (plan, 0..) |pt, i| {
            low[i] = .{ pt[0], pt[1], -S * @sqrt(pt[0] * pt[0] + pt[1] * pt[1] - A * A) };
            v_low[i] = try w.vertex(low[i]);
        }
        // Perturb middle control point of under[0] off the hyperboloid by 0.05 m.
        const b0_cut = cutHyperbola(plan[0], plan[1]);
        const bad_mid = try w.point(.{ b0_cut.pts[1][0], b0_cut.pts[1][1], b0_cut.pts[1][2] + 0.05 });
        const bad_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,({e},{e},{e}))",
            .{ try w.point(b0_cut.pts[0]), bad_mid, try w.point(b0_cut.pts[2]), b0_cut.w[0], b0_cut.w[1], b0_cut.w[2] },
        );
        const b1_cut = cutHyperbola(plan[1], plan[2]);
        const crv1 = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,({e},{e},{e}))",
            .{ try w.point(b1_cut.pts[0]), try w.point(b1_cut.pts[1]), try w.point(b1_cut.pts[2]), b1_cut.w[0], b1_cut.w[1], b1_cut.w[2] },
        );
        const b2_cut = cutHyperbola(plan[2], plan[0]);
        const crv2 = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,({e},{e},{e}))",
            .{ try w.point(b2_cut.pts[0]), try w.point(b2_cut.pts[1]), try w.point(b2_cut.pts[2]), b2_cut.w[0], b2_cut.w[1], b2_cut.w[2] },
        );
        const under = [3]i64{
            try w.edge(v_low[0], v_low[1], bad_crv, true),
            try w.edge(v_low[1], v_low[2], crv1, true),
            try w.edge(v_low[2], v_low[0], crv2, true),
        };
        var ang_min: f64 = std.math.inf(f64);
        var ang_max: f64 = -std.math.inf(f64);
        for (plan) |pt| {
            const ang = std.math.atan2(pt[1], pt[0]);
            ang_min = @min(ang_min, ang);
            ang_max = @max(ang_max, ang);
        }
        const a0 = ang_min - 0.02;
        const b0 = ang_max + 0.02;
        const cm = @cos(0.5 * (b0 - a0));
        const mid_a = 0.5 * (a0 + b0);
        const hi_r = std.math.acosh(FAR / A);
        const wm = std.math.cosh(0.5 * hi_r);
        const r_pts = [3][2]f64{
            .{ A, 0.0 },
            .{ A * std.math.cosh(0.5 * hi_r) / wm, -S * A * std.math.sinh(0.5 * hi_r) / wm },
            .{ A * std.math.cosh(hi_r), -S * A * std.math.sinh(hi_r) },
        };
        const r_w = [3]f64{ 1.0, wm, 1.0 };
        const dirs = [3][2]f64{
            .{ @cos(a0), @sin(a0) },
            .{ @cos(mid_a) / cm, @sin(mid_a) / cm },
            .{ @cos(b0), @sin(b0) },
        };
        const u_w = [3]f64{ 1.0, cm, 1.0 };
        var row_strs: [3][]const u8 = undefined;
        for (0..3) |i| {
            var row_ids: [3]u64 = undefined;
            for (0..3) |j| {
                row_ids[j] = try w.point(.{ dirs[i][0] * r_pts[j][0], dirs[i][1] * r_pts[j][0], r_pts[j][1] });
            }
            row_strs[i] = try w.refs(&row_ids);
        }
        const hyper_patch = try w.put(
            "IFCRATIONALBSPLINESURFACEWITHKNOTS(2,2,({s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(3,3),(3,3),(0.,1.),(0.,1.),.UNSPECIFIED.,(({e},{e},{e}),({e},{e},{e}),({e},{e},{e})))",
            .{
                row_strs[0],     row_strs[1],     row_strs[2],
                u_w[0] * r_w[0], u_w[0] * r_w[1], u_w[0] * r_w[2],
                u_w[1] * r_w[0], u_w[1] * r_w[1], u_w[1] * r_w[2],
                u_w[2] * r_w[0], u_w[2] * r_w[1], u_w[2] * r_w[2],
            },
        );
        const item = try w.brep(&.{try w.face(hyper_patch, true, &.{&.{ -under[2], -under[1], -under[0] }})});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), quality, &work, &culprit));
        try testing.expectEqual(@as(?u64, hyper_patch), culprit);
    }
}

test "revolved B-spline advanced faces cover full seam, sector, poles, holes, SameSense=.F., tilted frames, and rejections (#338)" {
    const q_fine = Quality{ .chord_error = 1e-4, .max_angle = 0.1, .max_segments = 4096 };
    const q_coarse = Quality{ .chord_error = 1e-2, .max_angle = 0.5, .max_segments = 4096 };

    // 1) Exact #338 reproducer: degree-1 B-spline cone (0.1759 m3) and degree-2 rational hyperbola waist (0.1930 m3),
    //    both with and without non-default Position on IfcSurfaceOfRevolution.
    const R: f64 = 0.4;
    const r: f64 = 0.2;
    const H: f64 = 0.6;
    const Y = V{ 0, 1, 0 };
    for ([_]bool{ false, true }) |rational| for ([_]bool{ false, true }) |placed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const top_r: f64 = if (rational) R else r;
        const p2_0 = try w.put("IFCCARTESIANPOINT(({e},0.))", .{R});
        const p2_mid = try w.put("IFCCARTESIANPOINT(({e},{e}))", .{ r, H * 0.5 });
        const p2_1 = try w.put("IFCCARTESIANPOINT(({e},{e}))", .{ top_r, H });
        const prof_crv = if (rational)
            try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,2.,1.))", .{ p2_0, p2_mid, p2_1 })
        else
            try w.put("IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)", .{ p2_0, p2_1 });
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const origin: V = if (placed) .{ 1, 2, 3 } else @splat(0);
        const normal: V = if (placed) up else Y;
        const surf = if (placed)
            try w.put("IFCSURFACEOFREVOLUTION(#{d},#{d},#{d})", .{ profile, try w.frame(origin, .{ 0, -1, 0 }, ahead), axis })
        else
            try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ profile, axis });
        const end_o = vec.add(origin, vec.scale(normal, H));
        const low_p = vec.add(origin, vec.scale(ahead, R));
        const mid_p = vec.add(vec.add(origin, vec.scale(normal, H * 0.5)), vec.scale(ahead, r));
        const high_p = vec.add(end_o, vec.scale(ahead, top_r));
        const v_low = try w.vertex(low_p);
        const v_high = try w.vertex(high_p);
        const c0 = try w.edge(v_low, v_low, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(origin, normal, ahead), R }), true);
        const c1 = try w.edge(v_high, v_high, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(end_o, normal, ahead), top_r }), true);
        const seam_crv = if (rational)
            try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,2.,1.))", .{ try w.point(low_p), try w.point(mid_p), try w.point(high_p) })
        else
            try w.put("IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)", .{ try w.point(low_p), try w.point(high_p) });
        const seam = try w.edge(v_low, v_high, seam_crv, true);
        const item = try w.brep(&.{
            try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }}),
            try w.face(try w.plane(vec.scale(normal, -1), ahead, origin), true, &.{&.{-c0}}),
            try w.face(try w.plane(normal, ahead, end_o), true, &.{&.{c1}}),
        });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_fine, &work)).?;
        const expected_vol: f64 = if (rational) 0.1930 else pi * 0.056;
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(expected_vol, m.volume, 2e-3);
        if (rational and !placed) {
            // CurveQuality sensitivity: finer quality yields strictly more triangles than coarse.
            var work_c: Work = .{};
            const coarse = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_coarse, &work_c)).?;
            try testing.expect(solid.tris.len > coarse.tris.len);
        }
    };

    // 2) Partial 90-degree angular sector + pole-touching dome (both 3-edge seamed and 1-edge seamless)
    //    using a rational quadratic quarter-circle B-spline profile revolved about tilted axis.
    for ([_]u8{ 0, 1, 2 }) |mode| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = Turned{ .w = .{ .a = a } };
        const w = &t.w;
        const s2 = @sqrt(0.5);
        // Quarter-circle B-spline in local XZ: (1,0,0), (1,0,1), (0,0,1), weights (1, sqrt(0.5), 1).
        const prof_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,{e},1.))",
            .{ try w.point(.{ 1, 0, 0 }), try w.point(.{ 1, 0, 1 }), try w.point(.{ 0, 0, 1 }), s2 },
        );
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,0.,1.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},#{d},#{d})", .{ profile, try t.frame(@splat(0), up, ahead), axis });

        const item = switch (mode) {
            0 => blk: {
                // 3-edge seamed hemisphere dome touching north pole (0,0,1).
                const v_rim = try t.vertex(ahead);
                const v_pole = try t.vertex(up);
                const rim = try t.arc(v_rim, v_rim, @splat(0), up, ahead, 1.0);
                const seam = try nurbsQuarterArc(&t, v_rim, v_pole, @splat(0), ahead, up, 1.0);
                break :blk try w.brep(&.{
                    try w.face(surf, true, &.{&.{ rim, seam, -seam }}),
                    try w.face(try t.plane(.{ 0, 0, -1 }, ahead, @splat(0)), true, &.{&.{-rim}}),
                });
            },
            1 => blk: {
                // 1-edge seamless hemisphere dome touching north pole (0,0,1).
                const rim = try t.circle(1.0, 0.0);
                break :blk try w.brep(&.{
                    try w.face(surf, true, &.{&.{rim}}),
                    try w.face(try t.plane(.{ 0, 0, -1 }, ahead, @splat(0)), true, &.{&.{-rim}}),
                });
            },
            else => blk: {
                // 90-degree octant dome sector touching north pole (3-edge partial sector).
                const v_x = try t.vertex(ahead);
                const v_y = try t.vertex(.{ 0, 1, 0 });
                const v_z = try t.vertex(up);
                const v_o = try t.vertex(@splat(0));
                const arc_xy = try t.arc(v_x, v_y, @splat(0), up, ahead, 1.0);
                const m_x = try nurbsQuarterArc(&t, v_x, v_z, @splat(0), ahead, up, 1.0);
                const m_y = try nurbsQuarterArc(&t, v_y, v_z, @splat(0), .{ 0, 1, 0 }, up, 1.0);
                const r_x = try w.straight(v_o, v_x, Turned.place(@splat(0)), Turned.place(ahead));
                const r_y = try w.straight(v_o, v_y, Turned.place(@splat(0)), Turned.place(.{ 0, 1, 0 }));
                const r_z = try w.straight(v_o, v_z, Turned.place(@splat(0)), Turned.place(up));
                break :blk try w.brep(&.{
                    try w.face(surf, true, &.{&.{ arc_xy, m_y, -m_x }}),
                    try w.face(try t.plane(.{ 0, 0, -1 }, ahead, @splat(0)), true, &.{&.{ r_y, -arc_xy, -r_x }}),
                    try w.face(try t.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{ r_x, m_x, -r_z }}),
                    try w.face(try t.plane(.{ -1, 0, 0 }, .{ 0, 1, 0 }, @splat(0)), true, &.{&.{ r_z, -m_y, -r_y }}),
                });
            },
        };
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_fine, &work)).?;
        const m = try closed_mesh.measure(a, solid);
        const expected: f64 = if (mode == 2) pi / 6.0 else 2.0 * pi / 3.0;
        try testing.expectApproxEqRel(expected, m.volume, 2e-3);
    }

    // 3) Revolved B-spline face with SameSense = .F. (void inside a box) AND interior hole (trimmed_surface path).
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const box = try w.box(.{ -2, -2, -2 }, .{ 4, 4, 4 });
        const prof_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,2.,1.))",
            .{ try w.put("IFCCARTESIANPOINT((0.4,0.))", .{}), try w.put("IFCCARTESIANPOINT((0.2,0.3))", .{}), try w.put("IFCCARTESIANPOINT((0.4,0.6))", .{}) },
        );
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ profile, axis });
        const v_low = try w.vertex(.{ R, 0, 0 });
        const v_high = try w.vertex(.{ R, H, 0 });
        const c0 = try w.edge(v_low, v_low, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(@splat(0), Y, ahead), R }), true);
        const c1 = try w.edge(v_high, v_high, try w.put("IFCCIRCLE(#{d},{e})", .{ try w.frame(.{ 0, H, 0 }, Y, ahead), R }), true);
        const seam_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,2.,1.))",
            .{ try w.point(.{ R, 0, 0 }), try w.point(.{ r, H * 0.5, 0 }), try w.point(.{ R, H, 0 }) },
        );
        const seam = try w.edge(v_low, v_high, seam_crv, true);
        // Reversed loops + SameSense = .F. carve the revolved hyperbola as a void.
        const void_shell = try w.put("IFCCLOSEDSHELL((#{d},#{d},#{d}))", .{
            try w.face(surf, false, &.{&.{ seam, c1, -seam, -c0 }}),
            try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), false, &.{&.{c0}}),
            try w.face(try w.plane(Y, ahead, .{ 0, H, 0 }), false, &.{&.{-c1}}),
        });
        const item = try w.put("IFCADVANCEDBREPWITHVOIDS(#{d},(#{d}))", .{ box - 1, void_shell });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_fine, &work)).?;
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(64.0 - 0.1930, m.volume, 1e-3);
    }

    // 4) Revolved B-spline cylinder wall with an interior window hole (exercises trimmed_surface Revolution directly)
    //    and IfcArbitraryClosedProfileDef support.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        // Straight vertical degree-1 B-spline at r = 1, z in [0, 4] revolved around +Z.
        const prof_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)",
            .{ try w.point(.{ 1, 0, 0 }), try w.point(.{ 1, 0, 4 }) },
        );
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,0.,1.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ profile, axis });
        // Full 360-degree wall as a two-loop band (no seam) with a rectangular window hole.
        const v0 = try w.vertex(.{ 1, 0, 0 });
        const v1 = try w.vertex(.{ 1, 0, 4 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(@splat(0), up, ahead)}), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(.{ 0, 0, 4 }, up, ahead)}), true);
        const a0: f64 = 0.5;
        const a1: f64 = 1.5;
        const w00 = try w.vertex(on(1, a0, 1));
        const w10 = try w.vertex(on(1, a1, 1));
        const w11 = try w.vertex(on(1, a1, 3));
        const w01 = try w.vertex(on(1, a0, 3));
        const arc_lo = try w.edge(w00, w10, try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(.{ 0, 0, 1 }, up, ahead)}), true);
        const arc_hi = try w.edge(w01, w11, try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(.{ 0, 0, 3 }, up, ahead)}), true);
        const post0 = try w.straight(w00, w01, on(1, a0, 1), on(1, a0, 3));
        const post1 = try w.straight(w10, w11, on(1, a1, 1), on(1, a1, 3));
        // Clockwise window hole on outer wall: post0 -> arc_hi -> -post1 -> -arc_lo.
        const wall = try w.face(surf, true, &.{ &.{c0}, &.{-c1}, &.{ post0, arc_hi, -post1, -arc_lo } });
        const item = try w.brep(&.{wall});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const sheet = try brep.collectOpen(&file, a, file.byId(item).?, .identity(), q_fine, &work);
        var area_sum: f64 = 0;
        for (sheet.tris) |tri| {
            const pa = sheet.verts[tri[0]];
            area_sum += 0.5 * vec.length(vec.cross(vec.sub(sheet.verts[tri[1]], pa), vec.sub(sheet.verts[tri[2]], pa)));
        }
        // Cylinder area 2*pi*1*4 minus window 1.0 rad * 2.0 m = 8*pi - 2.
        try testing.expectApproxEqRel(8.0 * pi - 2.0, area_sum, 2e-3);
    }

    // 5) Negative control: off-surface edge on IfcSurfaceOfRevolution with B-spline profile fails closed,
    //    and a closed B-spline profile (IfcArbitraryClosedProfileDef) revolves into a watertight torus.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        // Closed rational quadratic circle of radius 1 centered at (3, 0, 0) in XZ plane, revolved around +Z.
        const s2 = @sqrt(0.5);
        const cp_coords = [9]V{
            .{ 4, 0, 0 },  .{ 4, 0, 1 },  .{ 3, 0, 1 },  .{ 2, 0, 1 }, .{ 2, 0, 0 },
            .{ 2, 0, -1 }, .{ 3, 0, -1 }, .{ 4, 0, -1 }, .{ 4, 0, 0 },
        };
        var cp_ids: [9]u64 = undefined;
        for (cp_coords, &cp_ids) |pt, *id| id.* = try w.point(pt);
        const closed_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(2,{s},.UNSPECIFIED.,.T.,.F.,(3,2,2,2,3),(0.,1.,2.,3.,4.),.UNSPECIFIED.,(1.,{e},1.,{e},1.,{e},1.,{e},1.))",
            .{ try w.refs(&cp_ids), s2, s2, s2, s2 },
        );
        const closed_prof = try w.put("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{closed_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,0.,1.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ closed_prof, axis });
        const v_a = try w.vertex(.{ 4, 0, 0 });
        const far = try w.edge(v_a, v_a, try w.put("IFCCIRCLE(#{d},4.)", .{try w.frame(@splat(0), up, ahead)}), true);
        const section = try w.edge(v_a, v_a, try w.put("IFCCIRCLE(#{d},1.)", .{try w.frame(.{ 3, 0, 0 }, .{ 0, -1, 0 }, ahead)}), true);
        const item = try w.brep(&.{try w.face(surf, true, &.{&.{ far, section, -far, -section }})});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), .{ .chord_error = 2e-3, .max_angle = 0.25, .max_segments = 4096 }, &work)).?;
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(2.0 * pi * pi * 3.0 * 1.0 * 1.0, m.volume, 5e-3);
    }

    // 6) Negative controls: off-surface edge and constant/degenerate B-spline profile fail closed,
    //    and edge failures report the failing edge/curve culprit.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const prof_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)",
            .{ try w.put("IFCCARTESIANPOINT((0.4,0.))", .{}), try w.put("IFCCARTESIANPOINT((0.4,0.6))", .{}) },
        );
        const profile = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ profile, axis });
        // Rim at wrong radius 0.8 instead of 0.4!
        const v_low = try w.vertex(.{ 0.8, 0, 0 });
        const v_high = try w.vertex(.{ 0.8, H, 0 });
        const c0 = try w.edge(v_low, v_low, try w.put("IFCCIRCLE(#{d},0.8)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const c1 = try w.edge(v_high, v_high, try w.put("IFCCIRCLE(#{d},0.8)", .{try w.frame(.{ 0, H, 0 }, Y, ahead)}), true);
        const seam = try w.straight(v_low, v_high, .{ 0.8, 0, 0 }, .{ 0.8, H, 0 });
        const item = try w.brep(&.{try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }})});
        // Degenerate constant profile (identical control points).
        const deg_pt = try w.put("IFCCARTESIANPOINT((0.4,0.))", .{});
        const deg_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)", .{ deg_pt, deg_pt });
        const deg_prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{deg_crv});
        const deg_surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ deg_prof, axis });
        const deg_item = try w.brep(&.{try w.face(deg_surf, true, &.{&.{ c0, seam, -c1, -seam }})});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(item).?, .identity(), q_fine, &work, &culprit));
        try testing.expectEqual(@as(?u64, surf), culprit);
        culprit = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(deg_item).?, .identity(), q_fine, &work, &culprit));
        try testing.expectEqual(@as(?u64, deg_surf), culprit);
    }
}

test "wave6 round1 regressions: saddle accuracy, off-surface chords, crossing meridians, knot-inserted seams, U-turn branch, max_segments, two-pole spindle, and edge-flag culprit" {
    const Y = V{ 0, 1, 0 };
    const q_half_mm = Quality{ .chord_error = 5e-4, .max_angle = 0.25, .max_segments = 4096 };

    // 1) Reparameterized degree-3x1 saddle z = 0.5*x*y with straight ruling boundaries:
    //    must refine accurately (< 0.55 mm normal error), with zero reversed triangles.
    for ([_]f64{ 0.001, 0.2 }) |eps| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        // Exact degree 3 in u x degree 1 in v representation of z = 0.5*x*y over
        // x(u)=4u, y_bot(u)=-eps+4*eps*u*(1-u), y_top(u)=1+eps+4*eps*u*(1-u).
        const pts_u = [4][2]V{
            .{ .{ 0.0, -eps, 0.0 }, .{ 0.0, 1.0 + eps, 0.0 } },
            .{ .{ 4.0 / 3.0, eps / 3.0, -2.0 * eps / 3.0 }, .{ 4.0 / 3.0, 1.0 + 7.0 * eps / 3.0, 2.0 * (1.0 + eps) / 3.0 } },
            .{ .{ 8.0 / 3.0, eps / 3.0, 4.0 * eps / 3.0 }, .{ 8.0 / 3.0, 1.0 + 7.0 * eps / 3.0, 4.0 / 3.0 + 4.0 * eps } },
            .{ .{ 4.0, -eps, -2.0 * eps }, .{ 4.0, 1.0 + eps, 2.0 * (1.0 + eps) } },
        };
        var rows: [4][]const u8 = undefined;
        for (0..4) |r| {
            var cols: [2]u64 = undefined;
            for (0..2) |c| cols[c] = try w.point(pts_u[r][c]);
            rows[r] = try w.refs(&cols);
        }
        const surf = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(3,1,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.)",
            .{ rows[0], rows[1], rows[2], rows[3] },
        );
        const c0 = V{ 0, 0, 0 };
        const c1 = V{ 4, 0, 0 };
        const c2 = V{ 4, 1, 2 };
        const c3 = V{ 0, 1, 0 };
        const v0 = try w.vertex(c0);
        const v1 = try w.vertex(c1);
        const v2 = try w.vertex(c2);
        const v3 = try w.vertex(c3);
        const e0 = try w.edge(v3, v0, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c3), try w.point(c0) }), true);
        const e1 = try w.edge(v0, v1, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c0), try w.point(c1) }), true);
        const e2 = try w.edge(v1, v2, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c1), try w.point(c2) }), true);
        const e3 = try w.edge(v2, v3, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c2), try w.point(c3) }), true);
        const f_id = try w.face(surf, true, &.{&.{ e0, e1, e2, e3 }});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        const mesh = try brep.collectSurfaceFaces(&file, a, &.{f_id}, .identity(), q_half_mm, &work, &culprit, false);
        try testing.expect(mesh.tris.len > 500);
        var area_xy: f64 = 0;
        for (mesh.tris) |t| {
            const p0 = mesh.verts[t[0]];
            const p1 = mesh.verts[t[1]];
            const p2 = mesh.verts[t[2]];
            const a2 = (p1[0] - p0[0]) * (p2[1] - p0[1]) - (p1[1] - p0[1]) * (p2[0] - p0[0]);
            try testing.expect(a2 > 0);
            area_xy += 0.5 * a2;
            const samples = [_]V{
                .{ (p0[0] + p1[0] + p2[0]) / 3.0, (p0[1] + p1[1] + p2[1]) / 3.0, (p0[2] + p1[2] + p2[2]) / 3.0 },
                .{ 0.5 * (p0[0] + p1[0]), 0.5 * (p0[1] + p1[1]), 0.5 * (p0[2] + p1[2]) },
                .{ 0.5 * (p1[0] + p2[0]), 0.5 * (p1[1] + p2[1]), 0.5 * (p1[2] + p2[2]) },
                .{ 0.5 * (p2[0] + p0[0]), 0.5 * (p2[1] + p0[1]), 0.5 * (p2[2] + p0[2]) },
            };
            for (samples) |pt| {
                const dz = @abs(pt[2] - 0.5 * pt[0] * pt[1]);
                const gn = @sqrt(1.0 + 0.25 * pt[0] * pt[0] + 0.25 * pt[1] * pt[1]);
                try testing.expect(dz / gn <= 6e-4);
            }
        }
        try testing.expectApproxEqAbs(4.0, area_xy, 1e-6);
    }

    // 2) Off-surface straight vertical seam on a revolved hyperbola is rejected,
    //    and a malformed IfcEdgeCurve SameSense flag attributes culprit to the edge ID.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const p0 = try w.put("IFCCARTESIANPOINT((0.4,0.))", .{});
        const p1 = try w.put("IFCCARTESIANPOINT((0.2,0.3))", .{});
        const p2 = try w.put("IFCCARTESIANPOINT((0.4,0.6))", .{});
        const prof_crv = try w.put("IFCRATIONALBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.,(1.,2.,1.))", .{ p0, p1, p2 });
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v_low = try w.vertex(.{ 0.4, 0, 0 });
        const v_hi = try w.vertex(.{ 0.4, 0.6, 0 });
        const c0 = try w.edge(v_low, v_low, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const c1 = try w.edge(v_hi, v_hi, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(.{ 0, 0.6, 0 }, Y, ahead)}), true);
        const bad_seam_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS(1,(#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(2,2),(0.,1.),.UNSPECIFIED.)",
            .{ try w.point(.{ 0.4, 0, 0 }), try w.point(.{ 0.4, 0.6, 0 }) },
        );
        const bad_seam = try w.edge(v_low, v_hi, bad_seam_crv, true);
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const bad_seam_brep = try w.brep(&.{ try w.face(surf, true, &.{&.{ c0, bad_seam, -c1, -bad_seam }}), bot_f, top_f });
        // SameSense = $ on IfcEdgeCurve must point culprit at edge_id (not bad_seam_crv).
        const bad_flag_edge = try w.put("IFCEDGECURVE(#{d},#{d},#{d},$)", .{ v_low, v_hi, bad_seam_crv });
        const bf_i: i64 = @intCast(bad_flag_edge);
        const bad_flag_brep = try w.brep(&.{ try w.face(surf, true, &.{&.{ c0, bf_i, -c1, -bf_i }}), bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(bad_seam_brep).?, .identity(), q_half_mm, &work, &culprit));
        culprit = null;
        try testing.expectError(error.MalformedGeometry, brep.collectForDisplay(&file, a, file.byId(bad_flag_brep).?, .identity(), q_half_mm, &work, &culprit));
        try testing.expectEqual(@as(?u64, bad_flag_edge), culprit);
    }

    // 3) Self-crossing and axis-crossing revolution profiles are rejected cleanly.
    for ([_][]const [2]f64{
        &.{ .{ 0.4, 0.0 }, .{ 0.2, 0.7 }, .{ 0.65, 0.15 }, .{ 0.0, 0.8 } },
        &.{ .{ 0.4, 0.0 }, .{ -0.3, 0.4 }, .{ 0.0, 0.7 } },
    }) |pts2d| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const ids = try a.alloc(u64, pts2d.len);
        for (pts2d, ids) |pt, *id| id.* = try w.put("IFCCARTESIANPOINT(({d},{d}))", .{ pt[0], pt[1] });
        var mults: std.ArrayListUnmanaged(u8) = .empty;
        var knots_str: std.ArrayListUnmanaged(u8) = .empty;
        for (0..pts2d.len) |i| {
            if (i > 0) {
                try mults.append(a, ',');
                try knots_str.append(a, ',');
            }
            try mults.append(a, if (i == 0 or i + 1 == pts2d.len) '2' else '1');
            try knots_str.print(a, "{d}", .{@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(pts2d.len - 1))});
        }
        const crv = try w.put("IFCBSPLINECURVEWITHKNOTS(1,{s},.UNSPECIFIED.,.F.,.F.,({s}),({s}),.UNSPECIFIED.)", .{ try w.refs(ids), mults.items, knots_str.items });
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v_low = try w.vertex(.{ 0.4, 0, 0 });
        const v_top = try w.vertex(.{ 0, pts2d[pts2d.len - 1][1], 0 });
        const c0 = try w.edge(v_low, v_low, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const ids3 = try a.alloc(u64, pts2d.len);
        for (pts2d, ids3) |pt, *id| id.* = try w.point(.{ pt[0], pt[1], 0 });
        const seam_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(1,{s},.UNSPECIFIED.,.F.,.F.,({s}),({s}),.UNSPECIFIED.)", .{ try w.refs(ids3), mults.items, knots_str.items });
        const seam = try w.edge(v_low, v_top, seam_crv, true);
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const item = try w.brep(&.{ try w.face(surf, true, &.{&.{ c0, seam, -seam }}), bot_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work));
    }

    // 4) Multi-branch non-monotonic U-turn meridian trimmed to the first branch (seamed & two-loop band).
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const m_pts = [4][2]f64{ .{ 0.4, 0.0 }, .{ 0.4, 0.6 }, .{ 0.42, 0.6 }, .{ 0.42, 0.1 } };
        var m_ids: [4]u64 = undefined;
        for (m_pts, &m_ids) |pt, *id| id.* = try w.put("IFCCARTESIANPOINT(({d},{d}))", .{ pt[0], pt[1] });
        const prof_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(1,{s},.UNSPECIFIED.,.F.,.F.,(2,1,1,2),(0.,0.4,0.5,1.),.UNSPECIFIED.)", .{try w.refs(&m_ids)});
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v0 = try w.vertex(.{ 0.4, 0.3, 0 });
        const v1 = try w.vertex(.{ 0.4, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(.{ 0, 0.3, 0 }, Y, ahead)}), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},0.4)", .{try w.frame(.{ 0, 0.6, 0 }, Y, ahead)}), true);
        const seam = try w.straight(v0, v1, .{ 0.4, 0.3, 0 }, .{ 0.4, 0.6, 0 });
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, .{ 0, 0.3, 0 }), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const seamed_item = try w.brep(&.{ try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }}), bot_f, top_f });
        const band_item = try w.brep(&.{ try w.face(surf, true, &.{ &.{c0}, &.{-c1} }), bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        const exact_vol = pi * 0.4 * 0.4 * 0.3;
        for ([_]u64{ seamed_item, band_item }) |it| {
            var work: Work = .{};
            const solid = (try brep.collect(&file, a, file.byId(it).?, .identity(), q_half_mm, &work)).?;
            const m = try closed_mesh.measure(a, solid);
            try testing.expectApproxEqRel(exact_vol, m.volume, 2e-3);
        }
    }

    // 5) Consistent max_segments cap on barrel (seamed vs two-loop band both reject with GeometryTooLarge).
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const bp0 = try w.put("IFCCARTESIANPOINT((0.01,0.))", .{});
        const bp1 = try w.put("IFCCARTESIANPOINT((1.,0.3))", .{});
        const bp2 = try w.put("IFCCARTESIANPOINT((0.01,0.6))", .{});
        const prof_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{ bp0, bp1, bp2 });
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v0 = try w.vertex(.{ 0.01, 0, 0 });
        const v1 = try w.vertex(.{ 0.01, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},0.01)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},0.01)", .{try w.frame(.{ 0, 0.6, 0 }, Y, ahead)}), true);
        const s_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
            try w.point(.{ 0.01, 0, 0 }), try w.point(.{ 1.0, 0.3, 0 }), try w.point(.{ 0.01, 0.6, 0 }),
        });
        const seam = try w.edge(v0, v1, s_crv, true);
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const seamed_barrel = try w.brep(&.{ try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }}), bot_f, top_f });
        const band_barrel = try w.brep(&.{ try w.face(surf, true, &.{ &.{c0}, &.{-c1} }), bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        const tight = Quality{ .chord_error = 1e-3, .max_angle = 1.0, .max_segments = 8 };
        for ([_]u64{ seamed_barrel, band_barrel }) |it| {
            var work: Work = .{};
            try testing.expectError(error.GeometryTooLarge, brep.collect(&file, a, file.byId(it).?, .identity(), tight, &work));
        }
    }

    // 6) Single-face two-pole spindle (2-edge loop: seam forward & backward) closes watertight with exact volume.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const sp0 = try w.put("IFCCARTESIANPOINT((0.,0.))", .{});
        const sp1 = try w.put("IFCCARTESIANPOINT((0.6,0.3))", .{});
        const sp2 = try w.put("IFCCARTESIANPOINT((0.,0.6))", .{});
        const prof_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{ sp0, sp1, sp2 });
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v_lo = try w.vertex(.{ 0, 0, 0 });
        const v_hi = try w.vertex(.{ 0, 0.6, 0 });
        const seam_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
            try w.point(.{ 0, 0, 0 }), try w.point(.{ 0.6, 0.3, 0 }), try w.point(.{ 0, 0.6, 0 }),
        });
        const seam = try w.edge(v_lo, v_hi, seam_crv, true);
        const spindle_item = try w.brep(&.{try w.face(surf, true, &.{&.{ seam, -seam }})});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(spindle_item).?, .identity(), q_half_mm, &work)).?;
        // r(t) = 1.2*t*(1-t), y(t) = 0.6*t => V = pi * int_0^1 r(t)^2 * 0.6 dt = pi * 1.44 * 0.6 / 30 = 0.090477868...
        const exact_vol = pi * 1.44 * 0.6 / 30.0;
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(exact_vol, m.volume, 5e-3);
    }
}

test "wave6 round2 regressions: interior axis dips/tangency, f32-quantized saddle slivers, rotated/reversed spindles, single-span multi-branch projection, and merged meridian max_segments" {
    const Y = V{ 0, 1, 0 };
    const q_half_mm = Quality{ .chord_error = 5e-4, .max_angle = 0.25, .max_segments = 4096 };

    // 1) Quadratic meridian r(t) = (t - 0.4)^2 - eps: interior axis crossing
    //    between discrete samples (eps = 2e-5) and interior tangency (eps = 0)
    //    must be rejected for both seamed and two-loop banded faces.
    for ([_]struct { eps: f64, band: bool }{
        .{ .eps = 2e-5, .band = false },
        .{ .eps = 2e-5, .band = true },
        .{ .eps = 0.0, .band = false },
    }) |tc| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const r0 = 0.16 - tc.eps;
        const r1 = -0.24 - tc.eps;
        const r2 = 0.36 - tc.eps;
        const prof_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)",
            .{
                try w.put("IFCCARTESIANPOINT(({d},0.))", .{r0}),
                try w.put("IFCCARTESIANPOINT(({d},0.3))", .{r1}),
                try w.put("IFCCARTESIANPOINT(({d},0.6))", .{r2}),
            },
        );
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v0 = try w.vertex(.{ r0, 0, 0 });
        const v1 = try w.vertex(.{ r2, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},{d})", .{ try w.frame(@splat(0), Y, ahead), r0 }), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},{d})", .{ try w.frame(.{ 0, 0.6, 0 }, Y, ahead), r2 }), true);
        const s_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
            try w.point(.{ r0, 0, 0 }), try w.point(.{ r1, 0.3, 0 }), try w.point(.{ r2, 0.6, 0 }),
        });
        const seam = try w.edge(v0, v1, s_crv, true);
        const side = if (tc.band)
            try w.face(surf, true, &.{ &.{c0}, &.{-c1} })
        else
            try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }});
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const item = try w.brep(&.{ side, bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work));
    }

    // 2) Near-stationary cubic saddle x=[0, 3.99999, 0.00001, 4] on z = 0.5*x*y:
    //    every triangle must remain strictly positively oriented AFTER f32 quantization.
    for ([_]f64{ 5e-4, 1e-3, 1.5e-3, 1.69e-3, 1.7e-3, 1.71e-3 }) |chord| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const pts_u = [4][2]V{
            .{ .{ 0.0, 0.0, 0.0 }, .{ 0.0, 1.0, 0.0 } },
            .{ .{ 3.99999, 0.0, 0.0 }, .{ 3.99999, 1.0, 1.999995 } },
            .{ .{ 0.00001, 0.0, 0.0 }, .{ 0.00001, 1.0, 0.000005 } },
            .{ .{ 4.0, 0.0, 0.0 }, .{ 4.0, 1.0, 2.0 } },
        };
        var rows: [4][]const u8 = undefined;
        for (0..4) |r| {
            var cols: [2]u64 = undefined;
            for (0..2) |c| cols[c] = try w.point(pts_u[r][c]);
            rows[r] = try w.refs(&cols);
        }
        const surf = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(3,1,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.)",
            .{ rows[0], rows[1], rows[2], rows[3] },
        );
        const c0 = V{ 0, 0, 0 };
        const c1 = V{ 4, 0, 0 };
        const c2 = V{ 4, 1, 2 };
        const c3 = V{ 0, 1, 0 };
        const v0 = try w.vertex(c0);
        const v1 = try w.vertex(c1);
        const v2 = try w.vertex(c2);
        const v3 = try w.vertex(c3);
        const e0 = try w.edge(v3, v0, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c3), try w.point(c0) }), true);
        const e1 = try w.edge(v0, v1, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c0), try w.point(c1) }), true);
        const e2 = try w.edge(v1, v2, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c1), try w.point(c2) }), true);
        const e3 = try w.edge(v2, v3, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c2), try w.point(c3) }), true);
        const f_id = try w.face(surf, true, &.{&.{ e0, e1, e2, e3 }});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        const mesh = try brep.collectSurfaceFaces(&file, a, &.{f_id}, .identity(), .{ .chord_error = chord, .max_angle = 0.25, .max_segments = 4096 }, &work, &culprit, false);
        try testing.expect(mesh.tris.len > 500);
        for (mesh.tris) |t| {
            const p0 = V{ @as(f32, @floatCast(mesh.verts[t[0]][0])), @as(f32, @floatCast(mesh.verts[t[0]][1])), @as(f32, @floatCast(mesh.verts[t[0]][2])) };
            const p1 = V{ @as(f32, @floatCast(mesh.verts[t[1]][0])), @as(f32, @floatCast(mesh.verts[t[1]][1])), @as(f32, @floatCast(mesh.verts[t[1]][2])) };
            const p2 = V{ @as(f32, @floatCast(mesh.verts[t[2]][0])), @as(f32, @floatCast(mesh.verts[t[2]][1])), @as(f32, @floatCast(mesh.verts[t[2]][2])) };
            const tri_n = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
            const m = V{ (p0[0] + p1[0] + p2[0]) / 3.0, (p0[1] + p1[1] + p2[1]) / 3.0, (p0[2] + p1[2] + p2[2]) / 3.0 };
            const exact_n = V{ -0.5 * m[1], -0.5 * m[0], 1.0 };
            try testing.expect(vec.dot(tri_n, exact_n) > 0);
        }
    }

    // 3) Single-face two-pole spindle: rotated loop order (-seam, seam) and
    //    reversed profile with SameSense = .F. match control volume watertight.
    {
        const exact_vol = pi * 1.44 * 0.6 / 30.0;
        for ([_]struct { rotated: bool, reversed_prof: bool }{
            .{ .rotated = false, .reversed_prof = false },
            .{ .rotated = true, .reversed_prof = false },
            .{ .rotated = false, .reversed_prof = true },
            .{ .rotated = true, .reversed_prof = true },
        }) |cfg| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var w = Writer{ .a = a };
            const sp0 = try w.put("IFCCARTESIANPOINT((0.,0.))", .{});
            const sp1 = try w.put("IFCCARTESIANPOINT((0.6,0.3))", .{});
            const sp2 = try w.put("IFCCARTESIANPOINT((0.,0.6))", .{});
            const prof_crv = if (cfg.reversed_prof)
                try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{ sp2, sp1, sp0 })
            else
                try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{ sp0, sp1, sp2 });
            const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
            const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
            const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
            const v_lo = try w.vertex(.{ 0, 0, 0 });
            const v_hi = try w.vertex(.{ 0, 0.6, 0 });
            const seam_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
                try w.point(.{ 0, 0, 0 }), try w.point(.{ 0.6, 0.3, 0 }), try w.point(.{ 0, 0.6, 0 }),
            });
            const seam = try w.edge(v_lo, v_hi, seam_crv, true);
            const loop_edges = if (cfg.rotated) [2]i64{ -seam, seam } else [2]i64{ seam, -seam };
            const item = try w.brep(&.{try w.face(surf, !cfg.reversed_prof, &.{&loop_edges})});
            var file = try w.parse();
            defer file.deinit();
            var work: Work = .{};
            const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work)).?;
            const m = try closed_mesh.measure(a, solid);
            try testing.expectApproxEqRel(exact_vol, m.volume, 5e-3);
        }
    }

    // 4) Single-span quadratic multi-branch meridian [(0.4,0), (0.41,0.8), (0.42,-0.4)]
    //    trimmed to t in [0.25, 0.30]: seamed at 0, 1.2, 3.8 rad + two-loop band.
    {
        for ([_]struct { band: bool, phi: f64 }{
            .{ .band = false, .phi = 0.0 },
            .{ .band = false, .phi = 1.2 },
            .{ .band = false, .phi = 3.8 },
            .{ .band = true, .phi = 0.0 },
        }) |cfg| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var w = Writer{ .a = a };
            const prof_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
                try w.put("IFCCARTESIANPOINT((0.4,0.))", .{}),
                try w.put("IFCCARTESIANPOINT((0.41,0.8))", .{}),
                try w.put("IFCCARTESIANPOINT((0.42,-0.4))", .{}),
            });
            const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
            const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
            const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
            const cp = @cos(cfg.phi);
            const sp = @sin(cfg.phi);
            const p_lo = V{ 0.405 * cp, 0.275, -0.405 * sp };
            const p_mid = V{ 0.4055 * cp, 0.29, -0.4055 * sp };
            const p_hi = V{ 0.406 * cp, 0.3, -0.406 * sp };
            const v0 = try w.vertex(p_lo);
            const v1 = try w.vertex(p_hi);
            const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},0.405)", .{try w.frame(.{ 0, 0.275, 0 }, Y, ahead)}), true);
            const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},0.406)", .{try w.frame(.{ 0, 0.3, 0 }, Y, ahead)}), true);
            const s_crv = try w.put("IFCBSPLINECURVEWITHKNOTS(2,(#{d},#{d},#{d}),.UNSPECIFIED.,.F.,.F.,(3,3),(0.,1.),.UNSPECIFIED.)", .{
                try w.point(p_lo), try w.point(p_mid), try w.point(p_hi),
            });
            const seam = try w.edge(v0, v1, s_crv, true);
            const side = if (cfg.band)
                try w.face(surf, true, &.{ &.{c0}, &.{-c1} })
            else
                try w.face(surf, true, &.{&.{ c0, seam, -c1, -seam }});
            const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, .{ 0, 0.275, 0 }), true, &.{&.{-c0}});
            const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.3, 0 }), true, &.{&.{c1}});
            const item = try w.brep(&.{ side, bot_f, top_f });
            var file = try w.parse();
            defer file.deinit();
            var work: Work = .{};
            const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work)).?;
            const m = try closed_mesh.measure(a, solid);
            // Exact integral pi * int_{0.25}^{0.30} (0.4 + 0.02t)^2 * (1.6 - 4t) dt ≈ 0.012914 m^3
            try testing.expectApproxEqRel(0.012914, m.volume, 5e-3);
        }
    }
}

test "wave6 round3 regressions: bezier meridian axis validation, higher-order endpoint poles, and translated saddle collapse repair" {
    const Y = V{ 0, 1, 0 };
    const q_half_mm = Quality{ .chord_error = 5e-4, .max_angle = 0.25, .max_segments = 4096 };

    // 1) Quartic planar tangency/crossing, spatial 3D tangency, and pre-repeated-knot
    //    tangency must all be strictly rejected by exact Bezier de Casteljau checks.
    const BadMeridian = struct {
        deg: usize,
        mults: []const u8,
        knots: []const u8,
        pts: []const V,
    };
    const bad_cases = [_]BadMeridian{
        // cross-0: quartic tangency at t=0.4
        .{
            .deg = 4,
            .mults = "5,5",
            .knots = "0.,1.",
            .pts = &.{
                .{ 0.097212, 0.0, 0.0 },
                .{ -0.132303, 0.15, 0.0 },
                .{ 0.1794445, 0.3, 0.0 },
                .{ -0.2425455, 0.45, 0.0 },
                .{ 0.326727, 0.6, 0.0 },
            },
        },
        // cross-1e-07: quartic crossing at t=0.4
        .{
            .deg = 4,
            .mults = "5,5",
            .knots = "0.,1.",
            .pts = &.{
                .{ 0.097212 - 1e-7, 0.0, 0.0 },
                .{ -0.132303 - 1e-7, 0.15, 0.0 },
                .{ 0.1794445 - 1e-7, 0.3, 0.0 },
                .{ -0.2425455 - 1e-7, 0.45, 0.0 },
                .{ 0.326727 - 1e-7, 0.6, 0.0 },
            },
        },
        // spatial-0.4-0.0003: non-planar 3D interior touch at t=0.4
        .{
            .deg = 4,
            .mults = "5,5",
            .knots = "0.,1.",
            .pts = &.{
                .{ 0.097212, 0.0, 0.0 },
                .{ -0.132303, 0.15, 1.2e-5 },
                .{ 0.1794445, 0.3, -2.4e-5 },
                .{ -0.2425455, 0.45, 2.7e-5 },
                .{ 0.326727, 0.6, 0.0 },
            },
        },
        // knot-0.99-0: tangency right before repeated interior knot at 0.5
        .{
            .deg = 2,
            .mults = "3,2,3",
            .knots = "0.,0.5,1.",
            .pts = &.{
                .{ 0.9801, 0.0, 0.0 },
                .{ -0.0099, 0.15, 0.0 },
                .{ 0.0001, 0.3, 0.0 },
                .{ 0.00008, 0.45, 0.0 },
                .{ 0.36, 0.6, 0.0 },
            },
        },
    };
    for (bad_cases) |bc| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const p_ids = try a.alloc(u64, bc.pts.len);
        for (bc.pts, p_ids) |pt, *id| id.* = try w.point(pt);
        const prof_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS({d},{s},.UNSPECIFIED.,.F.,.F.,({s}),({s}),.UNSPECIFIED.)",
            .{ bc.deg, try w.refs(p_ids), bc.mults, bc.knots },
        );
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const r0 = bc.pts[0][0];
        const r1 = bc.pts[bc.pts.len - 1][0];
        const v0 = try w.vertex(.{ r0, 0, 0 });
        const v1 = try w.vertex(.{ r1, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},{d})", .{ try w.frame(@splat(0), Y, ahead), r0 }), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},{d})", .{ try w.frame(.{ 0, 0.6, 0 }, Y, ahead), r1 }), true);
        const side = try w.face(surf, true, &.{ &.{c0}, &.{-c1} });
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const item = try w.brep(&.{ side, bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work));
    }

    // 2) Valid higher-order endpoint poles: reparameterized degree-4 spindle (u = t^2)
    //    and cubic endpoint-tangency spindles (pole-0-0, pole-1-0) must succeed watertight.
    const GoodSpindle = struct {
        deg: usize,
        mults: []const u8,
        pts: []const [2]f64,
        vol: f64,
    };
    for ([_]GoodSpindle{
        .{
            .deg = 4,
            .mults = "5,5",
            .pts = &.{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 }, .{ 0.2, 0.1 }, .{ 0.6, 0.3 }, .{ 0.0, 0.6 } },
            .vol = pi * 1.44 * 0.6 / 30.0,
        },
        .{
            .deg = 3,
            .mults = "4,4",
            .pts = &.{ .{ 0.0, 0.0 }, .{ 0.0, 0.2 }, .{ 0.6, 0.4 }, .{ 0.0, 0.6 } },
            .vol = 0.0580,
        },
        .{
            .deg = 3,
            .mults = "4,4",
            .pts = &.{ .{ 0.0, 0.0 }, .{ 0.6, 0.2 }, .{ 0.0, 0.4 }, .{ 0.0, 0.6 } },
            .vol = 0.0580,
        },
    }) |gs| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const p2_ids = try a.alloc(u64, gs.pts.len);
        const p3_ids = try a.alloc(u64, gs.pts.len);
        for (gs.pts, p2_ids, p3_ids) |pt, *id2, *id3| {
            id2.* = try w.put("IFCCARTESIANPOINT(({d},{d}))", .{ pt[0], pt[1] });
            id3.* = try w.point(.{ pt[0], pt[1], 0 });
        }
        const prof_crv = try w.put("IFCBSPLINECURVEWITHKNOTS({d},{s},.UNSPECIFIED.,.F.,.F.,({s}),(0.,1.),.UNSPECIFIED.)", .{ gs.deg, try w.refs(p2_ids), gs.mults });
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v_lo = try w.vertex(.{ 0, 0, 0 });
        const v_hi = try w.vertex(.{ 0, 0.6, 0 });
        const seam_crv = try w.put("IFCBSPLINECURVEWITHKNOTS({d},{s},.UNSPECIFIED.,.F.,.F.,({s}),(0.,1.),.UNSPECIFIED.)", .{ gs.deg, try w.refs(p3_ids), gs.mults });
        const seam = try w.edge(v_lo, v_hi, seam_crv, true);
        const item = try w.brep(&.{try w.face(surf, true, &.{&.{ seam, -seam }})});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        const solid = (try brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work)).?;
        const m = try closed_mesh.measure(a, solid);
        try testing.expectApproxEqRel(gs.vol, m.volume, 1e-2);
    }

    // 3) Baked +10 m X-translated near-stationary saddle at 0.0005: zero f32 normal
    //    flips and zero negative/zero projected XY determinants.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const dx: f64 = 10.0;
        const pts_u = [4][2]V{
            .{ .{ dx + 0.0, 0.0, 0.0 }, .{ dx + 0.0, 1.0, 0.0 } },
            .{ .{ dx + 3.99999, 0.0, 0.0 }, .{ dx + 3.99999, 1.0, 1.999995 } },
            .{ .{ dx + 0.00001, 0.0, 0.0 }, .{ dx + 0.00001, 1.0, 0.000005 } },
            .{ .{ dx + 4.0, 0.0, 0.0 }, .{ dx + 4.0, 1.0, 2.0 } },
        };
        var rows: [4][]const u8 = undefined;
        for (0..4) |r| {
            var cols: [2]u64 = undefined;
            for (0..2) |c| cols[c] = try w.point(pts_u[r][c]);
            rows[r] = try w.refs(&cols);
        }
        const surf = try w.put(
            "IFCBSPLINESURFACEWITHKNOTS(3,1,({s},{s},{s},{s}),.UNSPECIFIED.,.F.,.F.,.F.,(4,4),(2,2),(0.,1.),(0.,1.),.UNSPECIFIED.)",
            .{ rows[0], rows[1], rows[2], rows[3] },
        );
        const c0 = V{ dx + 0, 0, 0 };
        const c1 = V{ dx + 4, 0, 0 };
        const c2 = V{ dx + 4, 1, 2 };
        const c3 = V{ dx + 0, 1, 0 };
        const v0 = try w.vertex(c0);
        const v1 = try w.vertex(c1);
        const v2 = try w.vertex(c2);
        const v3 = try w.vertex(c3);
        const e0 = try w.edge(v3, v0, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c3), try w.point(c0) }), true);
        const e1 = try w.edge(v0, v1, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c0), try w.point(c1) }), true);
        const e2 = try w.edge(v1, v2, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c1), try w.point(c2) }), true);
        const e3 = try w.edge(v2, v3, try w.put("IFCPOLYLINE((#{d},#{d}))", .{ try w.point(c2), try w.point(c3) }), true);
        const f_id = try w.face(surf, true, &.{&.{ e0, e1, e2, e3 }});
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        var culprit: ?u64 = null;
        const mesh = try brep.collectSurfaceFaces(&file, a, &.{f_id}, .identity(), q_half_mm, &work, &culprit, false);
        var area_xy: f64 = 0;
        for (mesh.tris) |t| {
            const p0 = V{ @as(f32, @floatCast(mesh.verts[t[0]][0])), @as(f32, @floatCast(mesh.verts[t[0]][1])), @as(f32, @floatCast(mesh.verts[t[0]][2])) };
            const p1 = V{ @as(f32, @floatCast(mesh.verts[t[1]][0])), @as(f32, @floatCast(mesh.verts[t[1]][1])), @as(f32, @floatCast(mesh.verts[t[1]][2])) };
            const p2 = V{ @as(f32, @floatCast(mesh.verts[t[2]][0])), @as(f32, @floatCast(mesh.verts[t[2]][1])), @as(f32, @floatCast(mesh.verts[t[2]][2])) };
            const tri_n = vec.cross(vec.sub(p1, p0), vec.sub(p2, p0));
            try testing.expect(tri_n[2] > 0);
            area_xy += 0.5 * tri_n[2];
        }
        try testing.expectApproxEqAbs(4.0, area_xy, 1e-4);
    }
}

test "wave6 round4 regressions: uncertified rational depth exhaustion and ULP knot span selection" {
    const q_half_mm = Quality{ .chord_error = 5e-4, .max_angle = 0.25, .max_segments = 4096 };
    const Y = V{ 0, 1, 0 };

    // 1) Extreme-weight rational degree-4 Bezier crossing inside the first depth-40 interval
    //    must fail closed when subdivision budget is exhausted on an uncertified sub-span.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const pts = [_]V{
            .{ 0.3, 0.0, 0.0 },
            .{ 0.3, 0.0001, 0.0 },
            .{ -1.0, 0.0002, 0.0 },
            .{ 0.3, 0.0003, 0.0 },
            .{ 0.3, 0.6, 0.0 },
        };
        var p_ids: [pts.len]u64 = undefined;
        for (pts, &p_ids) |pt, *id| id.* = try w.point(pt);
        const prof_crv = try w.put(
            "IFCRATIONALBSPLINECURVEWITHKNOTS(4,{s},.UNSPECIFIED.,.F.,.F.,(5,5),(0.,1.),.UNSPECIFIED.,(1.E-42,1.E-28,1.E-14,1.,1.))",
            .{try w.refs(&p_ids)},
        );
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v0 = try w.vertex(.{ 0.3, 0, 0 });
        const v1 = try w.vertex(.{ 0.3, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},0.3)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},0.3)", .{try w.frame(.{ 0, 0.6, 0 }, Y, ahead)}), true);
        const side = try w.face(surf, true, &.{ &.{c0}, &.{-c1} });
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const item = try w.brep(&.{ side, bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work));
    }

    // 2) Adjacent representable knots where 0.5*(sp[0]+sp[1]) == sp[1]: span lookup must
    //    select sp[0]'s span rather than skipping to the following cylinder span.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var w = Writer{ .a = a };
        const pts = [_]V{
            .{ 0.3, 0.0, 0.0 },
            .{ -0.4, -0.2, 0.0 },
            .{ -0.4, -0.1, 0.0 },
            .{ 0.3, 1.0e-10, 0.0 },
            .{ 0.3, 0.2, 0.0 },
            .{ 0.3, 0.4, 0.0 },
            .{ 0.3, 0.6, 0.0 },
        };
        var p_ids: [pts.len]u64 = undefined;
        for (pts, &p_ids) |pt, *id| id.* = try w.point(pt);
        const prof_crv = try w.put(
            "IFCBSPLINECURVEWITHKNOTS(3,{s},.UNSPECIFIED.,.F.,.F.,(4,3,4),(0.5000000000000001,0.5000000000000002,1.),.UNSPECIFIED.)",
            .{try w.refs(&p_ids)},
        );
        const prof = try w.put("IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#{d})", .{prof_crv});
        const axis = try w.put("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try w.point(@splat(0)), try w.put("IFCDIRECTION((0.,1.,0.))", .{}) });
        const surf = try w.put("IFCSURFACEOFREVOLUTION(#{d},$,#{d})", .{ prof, axis });
        const v0 = try w.vertex(.{ 0.3, 0, 0 });
        const v1 = try w.vertex(.{ 0.3, 0.6, 0 });
        const c0 = try w.edge(v0, v0, try w.put("IFCCIRCLE(#{d},0.3)", .{try w.frame(@splat(0), Y, ahead)}), true);
        const c1 = try w.edge(v1, v1, try w.put("IFCCIRCLE(#{d},0.3)", .{try w.frame(.{ 0, 0.6, 0 }, Y, ahead)}), true);
        const side = try w.face(surf, true, &.{ &.{c0}, &.{-c1} });
        const bot_f = try w.face(try w.plane(.{ 0, -1, 0 }, ahead, @splat(0)), true, &.{&.{-c0}});
        const top_f = try w.face(try w.plane(Y, ahead, .{ 0, 0.6, 0 }), true, &.{&.{c1}});
        const item = try w.brep(&.{ side, bot_f, top_f });
        var file = try w.parse();
        defer file.deinit();
        var work: Work = .{};
        try testing.expectError(error.MalformedGeometry, brep.collect(&file, a, file.byId(item).?, .identity(), q_half_mm, &work));
    }
}
