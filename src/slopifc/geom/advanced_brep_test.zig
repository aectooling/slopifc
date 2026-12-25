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
fn windowedPipe(w: *Writer, split: bool) !u64 {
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
