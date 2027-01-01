//! What booleans and openings owe their callers: no material is lost without a
//! report, strict exports refuse what they cannot represent, and best effort
//! keeps everything that can be cut.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const Model = @import("boolean_model.zig").Model;
const Detail = geom.diagnostic.Detail;
const Report = geom.diagnostic.Report;
const V = geom.vec.Vec3;
const testing = std.testing;

const Format = enum { obj, step, glb };

test "projected tenon with a missing sibling makes the host incomplete" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const post = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
    const host = try m.wall(post, &.{});
    const tenon = try m.box(.{ 0, 0, 1 }, .{ 0.5, 0.5, 2 });
    const feature = try m.product("IFCPROJECTIONELEMENT", 4, &.{ tenon, 999 });
    _ = try m.add("IFCRELPROJECTSELEMENT('r',$,$,$,#{d},#{d})", .{ host, feature });
    try testing.expectError(error.IncompleteGeometry, m.prepare(host, .strict));
    const result = try m.prepare(host, .best_effort);
    try testing.expectEqual(geom.diagnostic.Outcome.partial, result.outcome);
    try testing.expectEqual(geom.diagnostic.Reason.missing_reference, result.reason.?);
    try testing.expectApproxEqRel(@as(f64, 1.25), result.volume, 1e-5);
}

test "projected tenon is united with the host before the through cut" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const post = try m.box(.{ -0.05, -0.05, 0 }, .{ 0.05, 0.05, 1 });
    const hole = try m.box(.{ -0.01, -0.01, 0.9 }, .{ 0.01, 0.01, 1.1 });
    const host = try m.wall(post, &.{hole});
    const at = try m.placement(.{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 1, 0, 0 });
    const local = try m.add("IFCLOCALPLACEMENT(#4,#{d})", .{at});
    const tenon = try m.box(.{ -0.025, -0.025, 0 }, .{ 0.025, 0.025, 0.1 });
    const feature = try m.product("IFCPROJECTIONELEMENT", local, &.{tenon});
    _ = try m.add("IFCRELPROJECTSELEMENT('r',$,$,$,#{d},#{d})", .{ host, feature });
    _ = try m.expect(host, 0.01017);
    try expectExported(&m, 0.01017, 1e-7);
}

/// Exports the whole model. Returns the volume for OBJ, and zero for others.
fn exported(m: *Model, format: Format, mode: @FieldType(Report, "mode")) !f64 {
    var file = try m.parse();
    defer file.deinit();
    var report: Report = .{ .mode = mode };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    const w = &output.writer;
    switch (format) {
        .obj => _ = try @import("../serializers/obj_serializer.zig").write(&file, w, null, null, .{ .diagnostics = &report }),
        .step => _ = try @import("../serializers/step_tessellated_export.zig").write(&file, w, .{ .diagnostics = &report }),
        .glb => _ = try @import("../serializers/glb_serializer.zig").write(&file, w, .{ .diagnostics = &report }),
    }
    if (format != .obj) return 0;
    var points: std.ArrayList(V) = .empty;
    defer points.deinit(testing.allocator);
    var volume6: f64 = 0;
    var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = words.next() orelse continue;
        if (std.mem.eql(u8, kind, "v")) {
            var p: V = undefined;
            for (&p) |*x| x.* = try std.fmt.parseFloat(f64, words.next().?);
            try points.append(testing.allocator, p);
        } else if (std.mem.eql(u8, kind, "f")) {
            var corners: [3]V = undefined;
            for (&corners) |*p| {
                var index = std.mem.tokenizeScalar(u8, words.next().?, '/');
                // Measure from the model, which may be far from the origin.
                p.* = geom.vec.sub(points.items[try std.fmt.parseInt(usize, index.next().?, 10) - 1], points.items[0]);
            }
            volume6 += geom.vec.dot(corners[0], geom.vec.cross(corners[1], corners[2]));
        }
    }
    return volume6 / 6;
}

/// Every strict export accepts the model.
fn expectExported(m: *Model, volume: f64, tolerance: f64) !void {
    try testing.expectApproxEqAbs(volume, try exported(m, .obj, .strict), tolerance);
    for ([_]Format{ .step, .glb }) |format| _ = try exported(m, format, .strict);
}

/// Every strict export refuses the model.
fn expectRefused(m: *Model) !void {
    for (std.enums.values(Format)) |format| try testing.expectError(error.IncompleteGeometry, exported(m, format, .strict));
}

test "material that the declared precision tells apart is never welded away" {
    // A slab of half a metre that shares its model with a tower a thousand
    // kilometres away.
    var slab = try Model.init(testing.allocator);
    defer slab.text.deinit();
    try slab.declare(1e-5);
    _ = try slab.wall(try slab.boolean(.join, try slab.box(.{ -150, -150, 0 }, .{ 150, 150, 0.5 }), try slab.box(.{ 1_000_000, 0, 0 }, .{ 1_000_100, 100, 100 })), &.{});
    try expectExported(&slab, 45_000 + 1_000_000, 1);

    // The same with boxes that lean, whose planes pass far from the origin. The
    // plane below the thin one passes close to the far box, or not at all.
    for ([_]f64{ 800_000, 800_005 }) |x| {
        var lean = try Model.init(testing.allocator);
        defer lean.text.deinit();
        try lean.declare(1e-5);
        const thin = try lean.sweep(try lean.placement(.{ 0, 0, 0 }, .{ 3, 0, 4 }, .{ 4, 0, -3 }), .{ 30, 30 }, .{ 0, 0, 1 }, 0.01);
        const far = try lean.sweep(try lean.placement(.{ x, 0, -600_000 }, .{ 3, 0, 4 }, .{ 4, 0, -3 }), .{ 100, 100 }, .{ 0, 0, 1 }, 100);
        _ = try lean.wall(try lean.boolean(.join, thin, far), &.{});
        try expectExported(&lean, 30 * 30 * 0.01 + 1_000_000, 0.01);
    }

    // A thin roof over a pocket: 50 micrometres near the origin, and little more
    // than a step of f32 at a height of one and of ten kilometres.
    for ([_][2]f64{ .{ 0, 5e-5 }, .{ 1000, 6.5e-5 }, .{ 10_000, 1e-3 } }) |case| {
        const base, const roof = case;
        var cap = try Model.init(testing.allocator);
        defer cap.text.deinit();
        try cap.declare(1e-6);
        const wall = try cap.wall(try cap.boolean(.subtract, try cap.box(.{ -100, -100, base }, .{ 100, 100, base + 2 }), try cap.box(.{ -50, -50, base - 1 }, .{ 50, 50, base + 2 - roof })), &.{});
        // A pocket takes 28 triangles and a hole 32.
        try testing.expectEqual(28, (try cap.expect(wall, 200 * 200 * 2 - 100 * 100 * (2 - roof))).triangles);
        try expectExported(&cap, 200 * 200 * 2 - 100 * 100 * (2 - roof), 0.01 + 3e-4 * base);
    }

    // A layer of one micrometre is all that remains.
    var layer = try Model.init(testing.allocator);
    defer layer.text.deinit();
    try layer.declare(1e-8);
    _ = try layer.wall(try layer.boolean(.subtract, try layer.box(.{ -2, -2, 0 }, .{ 2, 2, 4 }), try layer.box(.{ -2.5, -2.5, -1 }, .{ 2.5, 2.5, 3.999999 })), &.{});
    try expectExported(&layer, 16e-6, 1e-6);

    // Where the model itself cannot tell the faces apart, nothing is left.
    var coarse = try Model.init(testing.allocator);
    defer coarse.text.deinit();
    try coarse.declare(1e-5);
    const gone = try coarse.wall(try coarse.boolean(.subtract, try coarse.box(.{ -2, -2, 0 }, .{ 2, 2, 4 }), try coarse.box(.{ -2.5, -2.5, -1 }, .{ 2.5, 2.5, 3.999999 })), &.{});
    try testing.expectEqual(0, (try coarse.prepare(gone, .strict)).triangles);
}

test "an operand that is only known as f32 does not coarsen the others" {
    // All that is left of a cube is a layer of one micrometre, or that is the
    // roof of a pocket. The rod stands apart, or cuts one edge of the cube.
    const thin = 1e-6;
    for ([_]bool{ false, true }) |pocket| for ([_]?f64{ null, 20, 2 }) |rod| {
        const half: f64 = if (pocket) 1 else 2.5;
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        var solid = try m.boolean(.subtract, try m.box(.{ -2, -2, 0 }, .{ 2, 2, 4 }), try m.box(.{ -half, -half, -1 }, .{ half, half, 4 - thin }));
        if (rod) |x| solid = try m.boolean(.subtract, solid, try m.rod(.{ x, 2, -100 }, .{ x, 2, 100 }, 1));
        _ = try m.wall(solid, &.{});
        var volume: f64 = if (pocket) 48 + 4 * thin else 16 * thin;
        if (pocket and rod == 2) volume -= std.math.pi;
        // The rod is round, but its mesh is not.
        try expectExported(&m, volume, if (pocket and rod == 2) 0.02 else 2 * thin);
    };
}

test "a rod ends on a face only if it is stored as the f32 next to it" {
    // Some hosts end one or four steps of f32 beyond the rod, some between two
    // numbers of f32. The steps are half as long below a power of two as above
    // it. The rods start where f32 is coarser than all that.
    const step = 0x1p-22;
    const Case = struct { lo: f64 = 0, hi: f64, end: f64, starts: [3]f64 = .{ -10, -20, -50 }, through: bool = false };
    const above = .{ 24, 40, 70 };
    for ([_]Case{
        .{ .hi = 4, .end = 3.99999904632568359375 },
        .{ .hi = 4, .end = 3.9999997615814208984375 },
        .{ .hi = 4 - 0.3 * step, .end = 4 - step },
        .{ .hi = 4, .end = 4, .through = true },
        .{ .hi = 4 + 0.7 * step, .end = 4 + 0.7 * step, .through = true },
        .{ .hi = 4 + step, .end = 4 + step, .through = true },
        .{ .hi = 4.0000002384188065, .end = 4 },
        .{ .hi = 4.00000071525551, .end = 4.00000071525551, .through = true },
        .{ .hi = 16, .end = 15.99999904632568359375 },
        .{ .hi = 16 - 2 * step, .end = 16 - 4 * step },
        .{ .hi = 16, .end = 16, .through = true },
        .{ .lo = 4 - step, .hi = 8, .end = 4, .starts = above },
        .{ .lo = 4 - 0.7 * step, .hi = 8, .end = 4, .starts = above },
        .{ .lo = 4, .hi = 8, .end = 4, .starts = above, .through = true },
        .{ .lo = 16 - 4 * step, .hi = 20, .end = 16, .starts = above },
        .{ .lo = 16, .hi = 20, .end = 16, .starts = above, .through = true },
    }) |case| for (case.starts) |start| for ([_]bool{ false, true }) |opening| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        const host = try m.box(.{ -2, -2, case.lo }, .{ 2, 2, case.hi });
        const rod = try m.rod(.{ 0, 0, start }, .{ 0, 0, case.end }, 1);
        const wall = if (opening) try m.wall(host, &.{rod}) else try m.wall(try m.boolean(.subtract, host, rod), &.{});
        const result = try m.prepare(wall, .strict);
        try testing.expectEqual(@as(usize, if (case.through) 272 else 268), result.triangles);
        try testing.expectApproxEqRel((16 - std.math.pi) * (case.hi - case.lo), result.volume, 1e-3);
        for (std.enums.values(Format)) |format| _ = try exported(&m, format, .strict);
    };
}

test "rods of neighbouring lengths do not end in the same place" {
    for ([_][2]f64{ .{ 4, 3.999999761581421 }, .{ 4, 4 }, .{ 16, 15.999999046325684 }, .{ 16, 16 } }) |ends| for ([_]bool{ false, true }) |opening| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        const host = try m.rod(@splat(0), .{ 0, 0, ends[0] }, 2);
        const rod = try m.rod(.{ 0, 0, -20 }, .{ 0, 0, ends[1] }, 1);
        const wall = if (opening) try m.wall(host, &.{rod}) else try m.wall(try m.boolean(.subtract, host, rod), &.{});
        // The end of the host stays closed unless the rod reaches it.
        const result = try m.prepare(wall, .strict);
        try testing.expectEqual(@as(usize, if (ends[0] == ends[1]) 512 else 508), result.triangles);
    };
}

test "an opening still ends in a face after f64 has rounded its placement" {
    // What f32 stores of the rods lies half way between two numbers. The opening
    // is placed in the frame of a wall that stands or lies, here or far away.
    const upright = .{ V{ 0, 0, 1 }, V{ 0.6, 0.8, 0 } };
    const lying = .{ V{ 0.6, 0.8, 0 }, V{ -0.48, 0.36, 0.8 } };
    for ([_]V{ @splat(0), .{ -1532.533, 1814.47, 1708.423 } }) |at| for ([_][2]V{ upright, lying }) |axes| for ([_][2]f64{ .{ 10.7, 28 }, .{ 8.88, 26 } }) |ends| for (1..9) |i| {
        const up: f64 = @as(f64, @floatFromInt(7 * i)) / 10;
        errdefer std.debug.print("{any} {any} {any} {d}\n", .{ at, axes, ends, up });
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        m.wall_placement = try m.add("IFCLOCALPLACEMENT($,#{d})", .{try m.placement(at, axes[0], axes[1])});
        m.opening_placement = try m.add("IFCLOCALPLACEMENT(#{d},#{d})", .{ m.wall_placement, try m.placement(.{ 0.1, 0.2, up }, .{ 0, 0, 1 }, .{ 0.28, 0.96, 0 }) });
        const host = try m.box(.{ -2, -2, ends[1] + up - 2 }, .{ 2, 2, ends[1] + up });
        const wall = try m.wall(host, &.{try m.rod(.{ 0, 0, ends[0] }, .{ 0, 0, ends[1] }, 1)});
        try testing.expectEqual(272, (try m.prepare(wall, .strict)).triangles);
        // This one is cut in the frame of the wall.
        _ = try exported(&m, .step, .strict);
    };
}

test "an opening still ends in a face of a host that f64 has rounded" {
    // Its map moves the host back from afar, whether or not it is a boolean.
    for ([_]bool{ false, true }) |notched| for ([_][2]f64{ .{ 10.7, 28 }, .{ 8.88, 26 } }) |ends| for (1..9) |i| {
        const up: f64 = @as(f64, @floatFromInt(1000 + 7 * i)) / 10;
        errdefer std.debug.print("{} {any} {d}\n", .{ notched, ends, up });
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        const top = ends[1] + up;
        var item = try m.box(.{ -2, -2, top - 2 }, .{ 2, 2, top });
        if (notched) item = try m.boolean(.subtract, item, try m.box(.{ 1.5, 1.5, top - 3 }, .{ 3, 3, top + 1 }));
        const wall = try m.wall(try m.mapped(item, .{ 0, 0, -up }), &.{try m.rod(.{ 0, 0, ends[0] }, .{ 0, 0, ends[1] }, 1)});
        try testing.expectEqual(@as(usize, if (notched) 280 else 272), (try m.prepare(wall, .strict)).triangles);
        for (std.enums.values(Format)) |format| _ = try exported(&m, format, .strict);
    };
}

test "what placing rounds stays with that opening and that axis" {
    // Hosts that end just beyond a tie, or just before the next one. It is less
    // than f64 may round at the hundreds of metres that one of the openings is
    // placed off and back, sideways, or that the rod is long.
    const Case = struct { away: f64 = 0, round: bool = true, start: f64 = -300, up: f64 = 1, half: f64 = 0x1p-22 };
    for ([_]Case{
        .{ .round = false, .start = -20 },
        .{ .round = false, .start = -20, .away = 100 },
        .{ .round = false, .start = -20, .away = -100 },
        // Far from its origin the rod is stored around its middle, where the
        // steps of f32 are twice as long.
        .{ .start = -20, .away = 100, .half = 0x1p-21 },
        .{ .start = -20, .away = -100, .half = 0x1p-21 },
        .{},
        .{ .away = 2 },
        .{ .away = -2 },
        .{ .away = 2, .up = -1 },
    }) |case| for ([_]bool{ false, true }) |through| {
        errdefer std.debug.print("{any} {}\n", .{ case, through });
        const away, const round = .{ case.away, case.round };
        const top = if (through) 4 + 3 * case.half - 0x1p-42 else 4 + case.half + 0x1p-42;
        const end = if (through) top else 4;
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-7);
        const placed = try m.add("IFCLOCALPLACEMENT($,#{d})", .{try m.placement(.{ away, 0, 0 }, .{ 0, 0, case.up }, .{ 1, 0, 0 })});
        const x: [2]f64 = if (round) .{ -away, 1.25 } else .{ 0, 1.25 - away };
        const rod = try m.rod(.{ x[0], 0, case.up * case.start }, .{ x[0], 0, case.up * end }, 1);
        const window = try m.box(.{ x[1], -0.25, -1 }, .{ x[1] + 0.5, 0.25, 5 });
        if (round) m.opening_placement = placed;
        const wall = try m.wall(try m.box(.{ -2, -2, 0 }, .{ 2, 2, top }), &.{rod});
        m.opening_placement = if (round) 4 else placed;
        try m.open(wall, window);
        try testing.expectEqual(@as(usize, if (through) 292 else 288), (try m.prepare(wall, .strict)).triangles);
        for (std.enums.values(Format)) |format| _ = try exported(&m, format, .strict);
    };
}

test "rounding counts from where an operand was stored, not from its host" {
    // The coordinates of the opening are far from those of the wall and lean
    // against them. Around its own middle it is as exact as near the origin.
    const half = @sqrt(0.5);
    for ([_]f64{ 5e-6, 0 }, [_]f64{ 1e-6, 1e-7 }) |gap, precision| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(precision);
        m.opening_placement = try m.add("IFCLOCALPLACEMENT($,#{d})", .{try m.placement(.{ 300, 0, 0 }, .{ half, 0, half }, .{ half, 0, -half })});
        var ends: [2]V = undefined;
        for (&ends, [_]f64{ -10, 4 - gap }) |*p, z| p.* = .{ -half * (300 + z), 0, half * (z - 300) };
        const wall = try m.wall(try m.box(.{ -2, -2, 0 }, .{ 2, 2, 4 }), &.{try m.rod(ends[0], ends[1], 1)});
        const result = try m.prepare(wall, .strict);
        if (gap > 0) try testing.expectEqual(268, result.triangles);
        try testing.expectApproxEqRel(64 - 4 * std.math.pi, result.volume, 1e-3);
    }
}

test "an operand that is only known as f32 still ends on a face" {
    // The ends of the rods lie in faces of the cube and on each other. f32 has
    // moved them further from there than the model tells points apart.
    const x, const y, const top = .{ 0.137, 0.211, 3.3 };
    for (std.enums.values(enum { none, through, opening, blind, onto, longer, turned })) |how| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-9);
        const cube = try m.box(.{ x - 2, y - 2, 0 }, .{ x + 2, y + 2, top });
        const rod = try m.rod(.{ x, y, if (how == .blind) 1.3 else 0 }, .{ x, y, top }, 0.5);
        const above = try m.rod(.{ x, y, top }, .{ x, y, 4.6 }, 0.5);
        const cylinder = try m.revolution(.{ x, y, 0 }, 0.5, top, 2 * std.math.pi);
        const wall = switch (how) {
            .none => try m.wall(try m.boolean(.intersect, rod, cube), &.{}),
            .through, .blind => try m.wall(try m.boolean(.subtract, cube, rod), &.{}),
            .opening => try m.wall(cube, &.{rod}),
            .onto => try m.wall(try m.boolean(.join, cube, above), &.{}),
            .longer => try m.wall(try m.boolean(.join, rod, above), &.{}),
            .turned => try m.wall(try m.boolean(.subtract, cube, cylinder), &.{}),
        };
        const quarter = 0.25 * std.math.pi;
        const volume: f64 = switch (how) {
            .none => quarter * top,
            .through, .opening, .turned => (16 - quarter) * top,
            .blind => 16 * top - quarter * (top - 1.3),
            .onto => 16 * top + quarter * (4.6 - top),
            .longer => quarter * 4.6,
        };
        // A rod of 64 sides has 252 triangles.
        const result = try m.prepare(wall, .strict);
        try testing.expectApproxEqRel(volume, result.volume, 5e-3);
        try testing.expectEqual(@as(usize, switch (how) {
            .none, .longer => 252,
            .through, .opening => 272,
            .blind, .onto => 268,
            .turned => 68,
        }), result.triangles);
    }
}

test "every profile and sweep is an operand" {
    const Shape = enum { l, t, rounded, ellipse, derived, hollow, bend, hollow_bend, rail };
    for (std.enums.values(Shape)) |shape| {
        errdefer std.debug.print("{t}\n", .{shape});
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-6);
        const profile = switch (shape) {
            .l => try m.add("IFCLSHAPEPROFILEDEF(.AREA.,$,$,2.,1.6,0.3,0.1,0.05,$)", .{}),
            .t => try m.add("IFCTSHAPEPROFILEDEF(.AREA.,$,$,2.,1.6,0.3,0.4,0.1,0.05,0.05,$,$)", .{}),
            .ellipse => try m.add("IFCELLIPSEPROFILEDEF(.AREA.,$,$,1.,0.6)", .{}),
            .rounded, .derived, .bend, .rail => try m.add("IFCROUNDEDRECTANGLEPROFILEDEF(.AREA.,$,$,2.,1.2,0.3)", .{}),
            .hollow, .hollow_bend => try m.add("IFCRECTANGLEHOLLOWPROFILEDEF(.AREA.,$,$,2.,1.2,0.1,0.1,0.2)", .{}),
        };
        const solid = switch (shape) {
            .l, .t, .rounded, .ellipse, .hollow => try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,2.)", .{profile}),
            .derived => derived: {
                const origin = try m.add("IFCCARTESIANPOINT((0.1,0.2))", .{});
                const turn = try m.add("IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#{d},0.7)", .{origin});
                break :derived try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,2.)", .{try m.add("IFCDERIVEDPROFILEDEF(.AREA.,$,#{d},#{d},$)", .{ profile, turn })});
            },
            // Around a line along y, beside the profile.
            .bend, .hollow_bend => bend: {
                const axis = try m.add("IFCAXIS1PLACEMENT(#{d},#{d})", .{ try m.point(.{ 3, 0, 0 }), try m.direction(.{ 0, 1, 0 }) });
                break :bend try m.add("IFCREVOLVEDAREASOLID(#{d},#3,#{d},{d:.15})", .{ profile, axis, 0.4 * std.math.pi });
            },
            .rail => try m.add("IFCFIXEDREFERENCESWEPTAREASOLID(#{d},$,#{d},$,$,#{d})", .{ profile, try m.polyline(&.{ 2, try m.point(.{ 0, 0, 2 }) }), try m.direction(.{ 1, 0, 0 }) }),
        };
        // The faces of this one meet those of the shape at an angle or not at all.
        const lo, const hi = .{ V{ -0.613, -0.817, 0.25 }, V{ 2.5, 3, 1.1 } };
        const box = try m.box(lo, hi);
        var volumes: [6]f64 = undefined;
        for (&volumes, [_]u32{
            try m.wall(solid, &.{}),
            try m.wall(try m.boolean(.subtract, box, solid), &.{}),
            try m.wall(try m.boolean(.intersect, solid, box), &.{}),
            try m.wall(try m.boolean(.join, box, solid), &.{}),
            try m.wall(try m.boolean(.subtract, solid, box), &.{}),
            try m.wall(box, &.{solid}),
        }) |*volume, wall| {
            const result = try m.prepare(wall, .strict);
            try testing.expectEqual(geom.diagnostic.Outcome.complete, result.outcome);
            volume.* = result.volume;
        }
        const whole, const cut, const common, const sum, const rest, const opened = volumes;
        const size = (hi[0] - lo[0]) * (hi[1] - lo[1]) * (hi[2] - lo[2]);
        try testing.expect(common > 0.05 and rest > 0.05);
        try testing.expectApproxEqAbs(size - common, cut, 1e-6);
        try testing.expectApproxEqAbs(size - common, opened, 1e-6);
        try testing.expectApproxEqAbs(size + whole - common, sum, 1e-6);
        try testing.expectApproxEqAbs(whole - common, rest, 1e-6);
    }
}

test "a gap too narrow for world f32 survives only in a local storage frame" {
    // Slots through a cube, the space between two cubes, and a shallow recess,
    // whose sides f32 stores in the same place.
    for ([_][3]f64{ .{ 1e-6, 1030, 1e-4 }, .{ 1e-5, 800_000, 0.05 } }) |case| for ([_]enum { boolean, opening, between, recess }{ .boolean, .opening, .between, .recess }) |how| {
        const precision, const x, const gap = case;
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(precision);
        const cube = try m.box(.{ x - 2, 0, 0 }, .{ x + 2, 4, 4 });
        const slot = try m.box(.{ x - gap / 2, -1, -1 }, .{ x + gap / 2, 5, 5 });
        const wall = switch (how) {
            .boolean => try m.wall(try m.boolean(.subtract, cube, slot), &.{}),
            .opening => try m.wall(cube, &.{slot}),
            .between => try m.wall(try m.boolean(.join, try m.box(.{ x - 2, 0, 0 }, .{ x - gap / 2, 4, 4 }), try m.box(.{ x + gap / 2, 0, 0 }, .{ x + 2, 4, 4 })), &.{}),
            .recess => try m.wall(cube, &.{try m.box(.{ x + 2 - gap / 40, 1, 1 }, .{ x + 3, 3, 3 })}),
        };
        // The unrebased walk cannot keep either gap. At 800 km the spacing
        // exceeds the render budget, so the exporters retain the position
        // separately and the stored mesh can represent the cut (#80).
        try testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
        if (x == 800_000) {
            const removed = if (how == .recess) 2 * 2 * (gap / 40) else 4 * 4 * gap;
            try expectExported(&m, 64 - removed, 1e-5);
            try testing.expectApproxEqAbs(64 - removed, try exported(&m, .obj, .best_effort), 1e-5);
        } else {
            try expectRefused(&m);
            try testing.expectApproxEqRel(64, try exported(&m, .obj, .best_effort), 1e-5);
        }
    };
}

test "a part too thin for the stored mesh takes nothing else with it" {
    // A thin slab near the origin, and a plate that f32 cannot hold: apart from
    // it, and at the end of a post on it.
    for ([_]bool{ false, true }) |post| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const height = 800_000;
        var solid = try m.boolean(.join, try m.box(.{ -15, -15, 0 }, .{ 15, 15, 0.01 }), try m.box(.{ -2, -2, height - 0.005 }, .{ 2, 2, height + 0.005 }));
        if (post) solid = try m.boolean(.join, solid, try m.box(.{ -1, -1, 0 }, .{ 1, 1, height }));
        _ = try m.wall(solid, &.{});
        try expectRefused(&m);
        const volume: f64 = if (post) 9 + 4 * (height - 0.01) else 9;
        try testing.expectApproxEqRel(volume, try exported(&m, .obj, .best_effort), 1e-6);
    }
}

test "a half-space that only touches a wall keeps no rounding of its outline" {
    // The side at y = -0.1 has corners that leave it by a few 1e-15, so a
    // triangle between them has an area in f64 and none in f32.
    for ([_]f64{ 0, -1 }) |z| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const corners = [_][2]f64{ .{ 6.29461735605502, -0.0999999999999727 }, .{ 6.5259393608926, 0.100000000000022 }, .{ 6.40586996750854, 0.10000000000001 }, .{ 0, 0.100000000000024 }, .{ 0, -0.0999999999999679 }, .{ 2.97591431099089, -0.0999999999999863 }, .{ 3.10591431099088, -0.0999999999999853 }, .{ 5.87509256269459, -0.099999999999967 }, .{ 6.13948058394283, -0.0999999999999691 } };
        var ids: [corners.len]u32 = undefined;
        for (corners, &ids) |c, *id| id.* = try m.add("IFCCARTESIANPOINT(({d:.16},{d:.16}))", .{ c[0], c[1] });
        const line = try m.add("IFCPOLYLINE((#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d}))", .{ ids[0], ids[1], ids[2], ids[3], ids[4], ids[5], ids[6], ids[7], ids[8], ids[0] });
        const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{line});
        const at = try m.placement(.{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 });
        const body = try m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#{d},3.61)", .{ profile, at, try m.direction(.{ 0, 0, 1 }) });
        const plane = try m.add("IFCPLANE(#{d})", .{try m.placement(.{ 0, 0, z }, .{ 0, 0, 1 }, .{ 1, 0, 0 })});
        const wall = try m.wall(try m.boolean(.subtract, body, try m.add("IFCHALFSPACESOLID(#{d},.T.)", .{plane})), &.{});
        const volume = (6.29461735605502 + 6.5259393608926) / 2.0 * 0.2 * 3.61;
        try expectExported(&m, volume, 1e-5);
        const result = try m.prepare(wall, .best_effort);
        try testing.expectEqual(null, result.detail);
        try testing.expectEqual(12, result.triangles);
    }
}

test "a part too thin for the stored mesh is refused and reported" {
    // At a height of one kilometre f32 has steps of 61 micrometres.
    const host = [2]V{ .{ -100, -100, 1000 }, .{ 100, 100, 1002 } };
    const cases = [_]struct { [2]V, f64, usize }{
        // The roof of a pocket, whose loss would make it a hole.
        .{ .{ .{ -50, -50, 999 }, .{ 50, 50, 1001.99998 } }, 200 * 200 * 2 - 100 * 100 * 2, 32 },
        // All that is left of the host.
        .{ .{ .{ -110, -110, 999 }, .{ 110, 110, 1001.99998 } }, 0, 0 },
    };
    for (cases) |case| for ([_]bool{ false, true }) |opening| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-6);
        const solid = try m.box(host[0], host[1]);
        const cutter = try m.box(case[0][0], case[0][1]);
        const wall = try m.wall(if (opening) solid else try m.boolean(.subtract, solid, cutter), if (opening) &.{cutter} else &.{});
        try testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
        try expectRefused(&m);
        const result = try m.prepare(wall, .best_effort);
        try testing.expectEqual(Detail.precision_loss, result.detail);
        // Best effort leaves no faces that lie on each other.
        try testing.expectApproxEqAbs(case[1], result.volume, 1);
        try testing.expectEqual(case[2], result.triangles);
    };
}

test "openings do not excuse a faceted host from the declared precision" {
    // Stored in f32, a corner at 1000.00003 m is 30 micrometres off. A model
    // that declares one micrometre does not accept that, whether an opening
    // is absent, misses or cuts.
    const cutters = [_]?[2]V{ null, .{ .{ 19.5, 19.5, 0 }, .{ 20.5, 20.5, 1 } }, .{ .{ 1001, 1, 0 }, .{ 1003, 3, 2 } } };
    for (cutters) |cutter| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-6);
        const host = try m.brep(.{ 1000.00003, 0, 0 }, .{ 1004.00003, 4, 4 });
        const opening = if (cutter) |c| try m.box(c[0], c[1]) else null;
        _ = try m.wall(host, if (opening) |id| &.{id} else &.{});
        for ([_]Format{ .obj, .step }) |format| try testing.expectError(error.IncompleteGeometry, exported(&m, format, .strict));
        const whole: f64 = if (cutter != null and cutter.?[0][0] > 1000) 64 - 8 else 64;
        try testing.expectApproxEqAbs(whole, try exported(&m, .obj, .best_effort), 0.01);
    }
    // Nor does a host excuse the opening whose faces it keeps.
    var opened = try Model.init(testing.allocator);
    defer opened.text.deinit();
    try opened.declare(1e-6);
    _ = try opened.wall(try opened.box(.{ 999, -1, 1 }, .{ 1005, 5, 3 }), &.{try opened.brep(.{ 1000.00003, 0, 0 }, .{ 1004.00003, 4, 4 })});
    try expectRefused(&opened);
    try testing.expectApproxEqAbs(72 - 32, try exported(&opened, .obj, .best_effort), 0.01);
    // Nor does a boolean excuse its operands.
    var cut = try Model.init(testing.allocator);
    defer cut.text.deinit();
    try cut.declare(1e-6);
    _ = try cut.wall(try cut.boolean(.subtract, try cut.brep(.{ 1000.00003, 0, 0 }, .{ 1004.00003, 4, 4 }), try cut.box(.{ 1001, 1, 0 }, .{ 1003, 3, 2 })), &.{});
    try expectRefused(&cut);
    // The same corners fit where f32 can store them.
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-6);
    _ = try m.wall(try m.brep(.{ 0, 0, 0 }, .{ 4, 4, 4 }), &.{try m.box(.{ 1, 1, 0 }, .{ 3, 3, 2 })});
    try expectExported(&m, 64 - 8, 1e-4);
}

test "a host keeps what one opening cuts when another misses it" {
    const recess = [2]V{ .{ 1, 1, 0.5 }, .{ 3, 3, 1.5 } };
    const beside = [2]V{ .{ 19, 19, 0 }, .{ 21, 21, 1 } };
    const cases = [_]struct { []const [2]V, f64, ?Detail }{
        .{ &.{recess}, 94, null },
        .{ &.{beside}, 96, .opening_no_intersection },
        .{ &.{ recess, beside }, 94, .opening_no_intersection },
        .{ &.{ beside, recess }, 94, .opening_no_intersection },
    };
    for (cases) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        // A plate around a hole, so its own mesh can stand in for it.
        const profile = try m.add("IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#{d},(#{d}))", .{ try m.rectangle(.{ 0, 0 }, .{ 10, 10 }), try m.rectangle(.{ 4, 4 }, .{ 6, 6 }) });
        const plate = try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,1.)", .{profile});
        var openings: [2]u32 = undefined;
        for (case[0], openings[0..case[0].len]) |cutter, *id| id.* = try m.box(cutter[0], cutter[1]);
        const wall = try m.wall(plate, openings[0..case[0].len]);
        const result = try m.prepare(wall, .best_effort);
        try testing.expectApproxEqRel(case[1], result.volume, 1e-5);
        try testing.expectEqual(case[2], result.detail);
        try testing.expectApproxEqRel(case[1], try exported(&m, .obj, .best_effort), 1e-5);
        for ([_]Format{ .step, .glb }) |format| _ = try exported(&m, format, .best_effort);
    }
}

test "a boundary that encloses volume twice, not at all or from outside is refused" {
    const outward = Model.box_faces;
    var inward = outward;
    for (&inward) |*face| std.mem.reverse(u8, face);
    // Pairs of faces that lie on each other: alone and on a face of a box.
    const sheet = [_][4]u8{ outward[0], inward[0], outward[1], inward[1] };
    const attached = [_][4]u8{ outward[0], inward[0] };
    // Across a box they are the walls of two prisms.
    const across = [_][4]u8{ .{ 0, 1, 7, 6 }, .{ 6, 7, 1, 0 } };
    const cases = [_]struct { []const [4]u8, ?Detail }{
        .{ &outward, null },
        .{ &(outward ++ outward), .unsupported_operand },
        .{ &sheet, .unsupported_operand },
        .{ &(outward ++ attached), .unsupported_operand },
        .{ &(outward ++ across), null },
        .{ &inward, .invalid_direction },
    };
    for (cases) |case| for ([_]bool{ false, true }) |second| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const solid = try m.brepOf(.{ 0, 0, 0 }, .{ 4, 4, 4 }, case[0]);
        const box = try m.box(.{ 3, 1, 1 }, .{ 5, 3, 3 });
        const wall = try m.wall(try m.boolean(.join, if (second) box else solid, if (second) solid else box), &.{});
        if (case[1]) |detail| {
            try testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
            try expectRefused(&m);
            const result = try m.prepare(wall, .best_effort);
            try testing.expectEqual(detail, result.detail);
            // A shell that is only inside out still tells what it encloses.
            try testing.expectApproxEqRel(@as(f64, if (detail == .invalid_direction) 68 else 0), result.volume, 1e-5);
        } else try expectExported(&m, 68, 1e-4);
    };
}

test "a sheet is refused wherever it lies" {
    // Beside a box, inside it, and standing on a face of it from either side.
    for ([_][2]V{ .{ .{ 6, 1, 1 }, .{ 6, 3, 3 } }, .{ .{ 2, 1, 1 }, .{ 2, 3, 3 } }, .{ .{ 2, 1, 4 }, .{ 2, 3, 6 } }, .{ .{ 2, 1, 2 }, .{ 2, 3, 4 } } }) |sheet| {
        const lo, const hi = sheet;
        var corners: [12]V = undefined;
        for (corners[0..8], 0..) |*p, i| p.* = .{ if (i & 1 == 0) 0 else 4, if (i & 2 == 0) 0 else 4, if (i & 4 == 0) 0 else 4 };
        corners[8..].* = .{ lo, .{ lo[0], hi[1], lo[2] }, hi, .{ lo[0], lo[1], hi[2] } };
        const faces = [_][]const []const u8{ &.{&.{ 8, 9, 10, 11 }}, &.{&.{ 11, 10, 9, 8 }}, &.{&Model.box_faces[0]}, &.{&Model.box_faces[1]}, &.{&Model.box_faces[2]}, &.{&Model.box_faces[3]}, &.{&Model.box_faces[4]}, &.{&Model.box_faces[5]} };
        for ([_]bool{ false, true }) |clean| {
            var m = try Model.init(testing.allocator);
            defer m.text.deinit();
            const solid = try m.shell(&corners, if (clean) faces[2..] else &faces);
            const wall = try m.wall(try m.boolean(.subtract, solid, try m.box(.{ -1, 0, -1 }, .{ 0.5, 4, 5 })), &.{});
            if (clean) {
                _ = try m.expect(wall, 64 - 8);
                continue;
            }
            try testing.expectEqual(Detail.unsupported_operand, (try m.prepare(wall, .best_effort)).detail);
            try expectRefused(&m);
        }
    }
}

test "an operand that cannot be built is reported with its cause" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const nothing = try m.revolution(.{ 2, 2, 0 }, 1, 4, 0);
    const wall = try m.wall(try m.boolean(.subtract, try m.box(.{ 0, 0, 0 }, .{ 4, 4, 4 }), nothing), &.{});
    const result = try m.prepare(wall, .best_effort);
    try testing.expectEqual(Detail.invalid_dimension, result.detail);
    try testing.expectEqual(Detail.unsupported_operand, result.second);
    try expectRefused(&m);
}

test "a host that is inside out is cut like any other and reported" {
    var inward = Model.box_faces;
    for (&inward) |*face| std.mem.reverse(u8, face);
    // Turning the opening around as well makes no difference.
    for ([_]*const [6][4]u8{ &Model.box_faces, &inward }) |faces| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const wall = try m.wall(try m.brepOf(.{ 0, 0, 0 }, .{ 4, 4, 4 }, &inward), &.{try m.brepOf(.{ 1, 1, 1 }, .{ 3, 3, 3 }, faces)});
        const result = try m.prepare(wall, .best_effort);
        try testing.expectApproxEqRel(64 - 8, result.volume, 1e-5);
        try testing.expectEqual(Detail.invalid_direction, result.detail);
        try expectRefused(&m);
    }
}

test "every item of a host that is inside out is turned around" {
    var inward = Model.box_faces;
    for (&inward) |*face| std.mem.reverse(u8, face);
    // The opening cuts the other item, this one, or neither.
    for ([_]struct { f64, f64, ?Detail }{ .{ 21, 8, null }, .{ 1, 8, null }, .{ 11, 0, .opening_no_intersection } }) |case| for ([_]bool{ false, true }) |last| {
        const x, const cut, const other = case;
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const turned = try m.brepOf(.{ 0, 0, 0 }, .{ 4, 4, 4 }, &inward);
        const right = try m.brep(.{ 20, 0, 0 }, .{ 24, 4, 4 });
        const wall = try m.wallOf(if (last) &.{ right, turned } else &.{ turned, right }, &.{try m.box(.{ x, 1, 1 }, .{ x + 2, 3, 3 })});
        try expectRefused(&m);
        const result = try m.prepare(wall, .best_effort);
        try testing.expectApproxEqRel(128 - cut, result.volume, 1e-5);
        try testing.expectEqual(Detail.invalid_direction, result.detail);
        try testing.expectEqual(other, result.second);
    };
}

test "only an item that a faceted opening cuts owes its precision" {
    // The faceted opening cuts one item. The other has a gap there and a corner
    // that f32 cannot hold as exactly, from a plain opening.
    for ([_]bool{ false, true }) |faceted| for ([_]bool{ false, true }) |last| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-6);
        const solid = try m.box(.{ 999, -1, 0 }, .{ 1005, 5, 4 });
        const split = try m.boolean(.join, try m.box(.{ 994, 0, 0 }, .{ 998, 4, 4 }), try m.box(.{ 1006, 0, 0 }, .{ 1010, 4, 4 }));
        const hole = [2]V{ .{ 1000, 1, 1 }, .{ 1004, 3, 3 } };
        const wall = try m.wallOf(if (last) &.{ split, solid } else &.{ solid, split }, &.{
            if (faceted) try m.brep(hole[0], hole[1]) else try m.box(hole[0], hole[1]),
            try m.box(.{ 1007.00003, 1, 1 }, .{ 1009.00003, 3, 3 }),
        });
        _ = try m.expect(wall, 144 + 128 - 16 - 8);
        try expectExported(&m, 144 + 128 - 16 - 8, 0.01);
    };
}

test "a hole that cannot be cut into a face is still open in the solid" {
    // The hole shares a part of the outline of its face, which is reported and
    // leaves the hole as a face that lies on the whole one, turned over.
    const corners = [_]V{
        .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 4, 0 }, .{ 0, 4, 0 }, .{ 1, 0, 0 }, .{ 3, 0, 0 }, .{ 3, 2, 0 }, .{ 1, 2, 0 },
        .{ 0, 0, 4 }, .{ 4, 0, 4 }, .{ 4, 4, 4 }, .{ 0, 4, 4 }, .{ 1, 0, 4 }, .{ 3, 0, 4 }, .{ 3, 2, 4 }, .{ 1, 2, 4 },
    };
    const faces = [_][]const []const u8{
        &.{ &.{ 0, 3, 2, 1 }, &.{ 4, 5, 6, 7 } },
        &.{ &.{ 8, 9, 10, 11 }, &.{ 12, 15, 14, 13 } },
        &.{&.{ 0, 4, 12, 8 }},
        &.{&.{ 5, 1, 9, 13 }},
        &.{&.{ 1, 2, 10, 9 }},
        &.{&.{ 2, 3, 11, 10 }},
        &.{&.{ 3, 0, 8, 11 }},
        &.{&.{ 4, 7, 15, 12 }},
        &.{&.{ 7, 6, 14, 15 }},
        &.{&.{ 6, 5, 13, 14 }},
    };
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const wall = try m.wall(try m.boolean(.subtract, try m.shell(&corners, &faces), try m.box(.{ -1, 3, 1 }, .{ 5, 5, 3 })), &.{});
    const result = try m.prepare(wall, .best_effort);
    try testing.expectApproxEqRel(64 - 16 - 8, result.volume, 1e-5);
    try testing.expectEqual(geom.diagnostic.Reason.face_void_fallback, result.reason);
    try expectRefused(&m);
}

test "a mirrored placement does not turn a solid inside out" {
    for ([_][]const u8{ "1.", "-1." }) |x| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const solid = try m.boolean(.subtract, try m.brep(.{ 1, 1, 1 }, .{ 5, 5, 5 }), try m.box(.{ 2, 2, 0 }, .{ 3, 3, 6 }));
        const shape = try m.add("IFCSHAPEREPRESENTATION($,'Body','CSG',(#{d}))", .{solid});
        const map = try m.add("IFCREPRESENTATIONMAP(#3,#{d})", .{shape});
        const axis = try m.add("IFCDIRECTION(({s},0.,0.))", .{x});
        const operator = try m.add("IFCCARTESIANTRANSFORMATIONOPERATOR3D(#{d},#{d},#2,1.,#1)", .{ axis, try m.add("IFCDIRECTION((0.,1.,0.))", .{}) });
        _ = try m.expect(try m.wall(try m.add("IFCMAPPEDITEM(#{d},#{d})", .{ map, operator }), &.{}), 64 - 4);
    }
}

test "an opening misses its host only when it misses every item" {
    const near = [2]V{ .{ 0, 0, 0 }, .{ 4, 4, 4 } };
    const far = [2]V{ .{ 20, 0, 0 }, .{ 24, 4, 4 } };
    for ([_]bool{ false, true }) |faceted| for ([_]struct { [2]V, f64, ?Detail }{
        .{ .{ .{ 1, 1, 1 }, .{ 3, 3, 5 } }, 128 - 12, null },
        .{ .{ .{ 1, 1, -1 }, .{ 3, 3, 5 } }, 128 - 16, null },
        .{ .{ .{ 10, 1, -1 }, .{ 12, 3, 5 } }, 128, .opening_no_intersection },
    }) |case| for ([_]bool{ false, true }) |hosts| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        var items: [2]u32 = undefined;
        for (&items, [_][2]V{ near, far }) |*id, at| id.* = if (hosts) try m.brep(at[0], at[1]) else try m.box(at[0], at[1]);
        const cutter = case[0];
        const wall = try m.wallOf(&items, &.{if (faceted) try m.brep(cutter[0], cutter[1]) else try m.box(cutter[0], cutter[1])});
        if (case[2]) |detail| {
            const result = try m.prepare(wall, .best_effort);
            try testing.expectApproxEqRel(case[1], result.volume, 1e-5);
            try testing.expectEqual(detail, result.detail);
            try testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
            try expectRefused(&m);
        } else {
            _ = try m.expect(wall, case[1]);
            try expectExported(&m, case[1], 1e-3);
        }
    };
}

test "an opening misses its host when it meets no material" {
    const cases = [_]struct { [2]V, f64, ?Detail }{
        // Between the two halves of the host, on one of them and in one.
        .{ .{ .{ 5, 1, -1 }, .{ 7, 3, 5 } }, 128, .opening_no_intersection },
        .{ .{ .{ 4, 1, -1 }, .{ 8, 3, 5 } }, 128, .opening_no_intersection },
        .{ .{ .{ 3, 1, -1 }, .{ 7, 3, 5 } }, 128 - 8, null },
        // Less than the precision of a hundredth of a millimetre into one.
        .{ .{ .{ 3.999996, 1, -1 }, .{ 7, 3, 5 } }, 128, .opening_no_intersection },
        .{ .{ .{ 1, 1, 3.999996 }, .{ 3, 3, 5 } }, 128, .opening_no_intersection },
    };
    for ([_]bool{ false, true }) |hollow| for (cases) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        // Either half may also be what a void leaves of a plate.
        const outer = try m.rectangle(.{ 0, 0 }, .{ 12, 6 });
        const profile = try m.add("IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#{d},(#{d}))", .{ outer, try m.rectangle(.{ 4, 1 }, .{ 8, 5 }) });
        const host = if (hollow)
            try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,4.)", .{profile})
        else
            try m.boolean(.join, try m.box(.{ 0, 0, 0 }, .{ 4, 4, 4 }), try m.box(.{ 8, 0, 0 }, .{ 12, 4, 4 }));
        const wall = try m.wall(host, &.{try m.box(case[0][0], case[0][1])});
        const volume = case[1] + @as(f64, if (hollow) 12 * 6 * 4 - 4 * 4 * 4 - 128 else 0);
        const result = try m.prepare(wall, .best_effort);
        try testing.expectApproxEqRel(volume, result.volume, 1e-5);
        try testing.expectEqual(case[2], result.detail);
        if (case[2] == null) try expectExported(&m, volume, 1e-3) else try expectRefused(&m);
    };
}

test "an opening cuts exactly where it runs" {
    // It drifts by eight millimetres on its way through the host, whose side it
    // is open to.
    var tilted = try Model.init(testing.allocator);
    defer tilted.text.deinit();
    try tilted.declare(1e-5);
    const drift = 0.0004;
    const leaning = try tilted.sweep(try tilted.placement(.{ 2, 2, -1 }, .{ 0, 0, 1 }, .{ 1, 0, 0 }), .{ 2, 2 }, .{ drift, 0, 1 }, 22);
    const wall = try tilted.wall(try tilted.box(.{ 0, 0, 0 }, .{ 4, 4, 20 }), &.{leaning});
    try testing.expectApproxEqAbs(8 * 20 * 4 - 80 * (2 + 11 * drift), (try tilted.expect(wall, 320 - 80)).moment, 1e-3);

    // It ends less than a micrometre below the surface, or by half of what a
    // model declares that is far too coarse for its size.
    for ([_][2]f64{ .{ 1e-8, 8e-7 }, .{ 0.01, 0.005 } }) |case| {
        const precision, const rest = case;
        var deep = try Model.init(testing.allocator);
        defer deep.text.deinit();
        try deep.declare(precision);
        const slab = try deep.wall(try deep.box(.{ 0, 0, 0 }, .{ 4, 4, 1 }), &.{try deep.box(.{ 1, 1, -1 }, .{ 3, 3, 1 - rest })});
        try testing.expectEqual(28, (try deep.expect(slab, 16 - 4 * (1 - rest))).triangles);
    }
}

test "an opening with too many operations is a resource limit" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    // Every operation takes the one before twice.
    var solid = try m.box(.{ 1, 1, -1 }, .{ 3, 3, 5 });
    for (0..17) |_| solid = try m.boolean(.join, solid, solid);
    const wall = try m.wall(try m.box(.{ 0, 0, 0 }, .{ 4, 4, 4 }), &.{solid});
    const result = try m.prepare(wall, .best_effort);
    try testing.expectEqual(Detail.resource_limit, result.detail);
    try testing.expectApproxEqRel(64, result.volume, 1e-5);
    try expectRefused(&m);
}

test "a half-space may be either operand of an intersection" {
    for ([_]bool{ false, true }) |first| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const box = try m.box(.{ 0, 0, 0 }, .{ 4, 4, 4 });
        const below = try m.halfSpace(.{ 0, 0, 2 }, .{ 0, 0, -1 });
        const result = try m.expect(try m.wall(try m.boolean(.intersect, if (first) below else box, if (first) box else below), &.{}), 32);
        try testing.expectEqual(12, result.triangles);
    }
    // Two have no bounds to cut each other to.
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const wall = try m.wall(try m.boolean(.intersect, try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 }), try m.halfSpace(.{ 0, 0, 2 }, .{ 0, 0, -1 })), &.{});
    try testing.expectEqual(Detail.unsupported_operand, (try m.prepare(wall, .best_effort)).detail);
}

/// Asks for cancellation once this many more allocations were made.
const Canceller = struct {
    left: usize,
    token: std.atomic.Value(u32) = .init(0),

    fn allocator(self: *Canceller) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, at: usize) ?[*]u8 {
        const self: *Canceller = @ptrCast(@alignCast(ptr));
        if (self.left == 0) self.token.store(1, .release) else self.left -= 1;
        return testing.allocator.rawAlloc(len, alignment, at);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, at: usize) bool {
        return testing.allocator.rawResize(memory, alignment, len, at);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, at: usize) ?[*]u8 {
        return testing.allocator.rawRemap(memory, alignment, len, at);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, at: usize) void {
        testing.allocator.rawFree(memory, alignment, at);
    }
};

test "a render cancelled during a boolean ends as cancelled" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    var solid = try m.brep(.{ 0, 0, 0 }, .{ 20, 4, 4 });
    for (0..6) |i| {
        const x: f64 = @floatFromInt(3 * i + 1);
        solid = try m.boolean(.subtract, solid, try m.brep(.{ x, -1, 1 }, .{ x + 1, 5, 2 }));
    }
    _ = try m.wall(solid, &.{try m.box(.{ 1, 1, -1 }, .{ 19, 2, 5 })});
    var file = try m.parse();
    defer file.deinit();
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    var after: usize = 0;
    while (true) : (after += 1) {
        for ([_]@FieldType(Report, "mode"){ .strict, .best_effort }) |mode| {
            var report: Report = .{ .mode = mode };
            var canceller: Canceller = .{ .left = after };
            var result = native.buildSelectedReportedQuality(canceller.allocator(), &file, prepared.prepare_flag_scope_building | prepared.prepare_flag_subtract_openings, &canceller.token, null, &report, null) catch |err| {
                try testing.expectEqual(error.Cancelled, err);
                try testing.expectEqual(.cancelled, report.failure);
                try testing.expectEqual(0, report.counts.reasons[@backingInt(geom.diagnostic.Reason.out_of_memory)]);
                continue;
            };
            // The model is large enough to be cancelled in the middle.
            try testing.expect(after > 50);
            result.render_storage.deinit(canceller.allocator());
            return;
        }
    }
}

test "tapered extrusion boolean at >=64 m and distant faceted-brep openings (#147, #116)" {
    // #147: box minus circular tapered cone at x = 64 m and x = 100 m.
    for ([_]f64{ 64, 100 }) |x| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const box = try m.box(.{ x - 5, -5, 0 }, .{ x + 5, 5, 3 });
        const pos = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ x, 0, -1 })});
        const c1 = try m.add("IFCCIRCLEPROFILEDEF(.AREA.,$,$,1.)", .{});
        const c2 = try m.add("IFCCIRCLEPROFILEDEF(.AREA.,$,$,3.)", .{});
        const cone = try m.add("IFCEXTRUDEDAREASOLIDTAPERED(#{d},#{d},#1,5.,#{d})", .{ c1, pos, c2 });
        const wall = try m.wall(try m.boolean(.subtract, box, cone), &.{});
        const result = try m.prepare(wall, .strict);
        try testing.expectApproxEqAbs(@as(f64, 261.18), result.volume, 0.25);
    }

    // #116: 60 faceted-brep openings on an aggregate where 59 lie far from the part are culled cleanly.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const host = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
        const part = try m.wall(host, &.{});
        const assembly = try m.add("IFCELEMENTASSEMBLY('a',$,$,$,$,#4,$,$,$,$)", .{});
        _ = try m.add("IFCRELAGGREGATES('g',$,$,$,#{d},(#{d}))", .{ assembly, part });
        for (0..60) |k| {
            const ox: f64 = @floatFromInt(20 * k);
            try m.open(assembly, try m.brep(.{ ox - 1, -1, 0.8 }, .{ ox + 1, 1, 1.1 }));
        }
        const result = try m.prepare(part, .strict);
        try testing.expectApproxEqAbs(@as(f64, 0.8), result.volume, 1e-4);
    }

    // Shared Boolean DAG opening preflight must memoize rather than expand 2^15 times.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const host = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
        const part = try m.wall(host, &.{});
        const assembly = try m.add("IFCELEMENTASSEMBLY('a',$,$,$,$,#4,$,$,$,$)", .{});
        _ = try m.add("IFCRELAGGREGATES('g',$,$,$,#{d},(#{d}))", .{ assembly, part });
        try m.open(assembly, try m.brep(.{ -1, -1, 0.8 }, .{ 1, 1, 1.1 }));
        var node = try m.add("IFCBLOCK(#{d},1.,1.,1.)", .{try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 100, 0, 0 })})});
        for (0..15) |_| node = try m.boolean(.join, node, node);
        try m.open(assembly, node);
        const result = try m.prepare(part, .strict);
        try testing.expectApproxEqAbs(@as(f64, 0.8), result.volume, 1e-4);
    }
}

/// Appends a wavy 240 x 180 x 20 m `IfcTriangulatedFaceSet` ground block over an
/// `n x n` grid (`4*n*n + 8*n` triangles) and returns its entity id and uncut volume.
/// When `split_corner` is set, one triangle uses a duplicated copy of that vertex
/// index so the localized frontier does not join edge-to-edge and must fall back.
fn addWavyGroundFaceSet(m: *Model, n: usize, split_corner: ?usize) !struct { id: u32, volume: f64 } {
    const dim = n + 1;
    const low: usize = dim * dim;
    const nf: f64 = @floatFromInt(n);
    var pts = try testing.allocator.alloc(V, 2 * low);
    defer testing.allocator.free(pts);
    for (0..dim) |i| for (0..dim) |j| {
        const fi: f64 = @floatFromInt(i);
        const fj: f64 = @floatFromInt(j);
        const x = 240.0 * fi / nf;
        const y = 180.0 * fj / nf;
        const z = @round(400.0 * @sin(fi * 60.0 / nf) * @cos(fj * 40.0 / nf)) / 1000.0;
        pts[i * dim + j] = .{ x, y, z };
        pts[low + i * dim + j] = .{ x, y, -20.0 };
    };

    const point_list = m.next;
    try m.text.writer.print("#{d}=IFCCARTESIANPOINTLIST3D((", .{point_list});
    for (pts, 0..) |p, idx| {
        if (idx > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("({d:.6},{d:.6},{d:.6})", .{ p[0], p[1], p[2] });
    }
    if (split_corner) |sc| {
        const p = pts[sc];
        try m.text.writer.print(",({d:.6},{d:.6},{d:.6})", .{ p[0], p[1], p[2] });
    }
    try m.text.writer.writeAll("));\n");
    m.next += 1;

    const face_set = m.next;
    try m.text.writer.print("#{d}=IFCTRIANGULATEDFACESET(#{d},$,.T.,(", .{ face_set, point_list });
    var first = true;
    var volume6: f64 = 0;
    var split_applied = false;
    const emit = struct {
        fn tri(writer: anytype, is_first: *bool, vol6: *f64, verts: []const V, a: usize, b: usize, c: usize, a_out: usize) !void {
            if (!is_first.*) try writer.writeByte(',');
            is_first.* = false;
            try writer.print("({d},{d},{d})", .{ a_out + 1, b + 1, c + 1 });
            const pa = verts[a];
            const pb = verts[b];
            const pc = verts[c];
            vol6.* += geom.vec.dot(pa, geom.vec.cross(pb, pc));
        }
    }.tri;
    const dup_idx = 2 * low;
    for (0..n) |i| for (0..n) |j| {
        const a = i * dim + j;
        const b = (i + 1) * dim + j;
        const c = (i + 1) * dim + j + 1;
        const d = i * dim + j + 1;
        const a1 = if (split_corner != null and !split_applied and a == split_corner.?) blk: {
            split_applied = true;
            break :blk dup_idx;
        } else a;
        try emit(&m.text.writer, &first, &volume6, pts, a, b, c, a1);
        try emit(&m.text.writer, &first, &volume6, pts, a, c, d, a);
        try emit(&m.text.writer, &first, &volume6, pts, c + low, b + low, a + low, c + low);
        try emit(&m.text.writer, &first, &volume6, pts, d + low, c + low, a + low, d + low);
    };
    for (0..n) |k| {
        const edges = [_][2]usize{
            .{ k * dim, (k + 1) * dim },
            .{ n * dim + k, n * dim + k + 1 },
            .{ (k + 1) * dim + n, k * dim + n },
            .{ k + 1, k },
        };
        for (edges) |e| {
            try emit(&m.text.writer, &first, &volume6, pts, e[0] + low, e[1] + low, e[1], e[0] + low);
            try emit(&m.text.writer, &first, &volume6, pts, e[0] + low, e[1], e[0], e[0] + low);
        }
    }
    try m.text.writer.writeAll("),$);\n");
    m.next += 1;
    return .{ .id = face_set, .volume = volume6 / 6.0 };
}

test "large wavy ground mesh pit cut stays sub-linear and closes seam fallbacks (#133)" {
    // 90 x 90 wavy top -> 33,120 triangles (the exact threshold where #133 tripped resource_limit).
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const ground = try addWavyGroundFaceSet(&m, 90, null);
        const pit = try m.box(.{ 102, 73, -10 }, .{ 158, 107, 5 });
        const host = try m.wall(ground.id, &.{pit});
        const result = try m.prepare(host, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, result.outcome);
        try testing.expectEqual(@as(?Detail, null), result.detail);
        const cut_volume = ground.volume - result.volume;
        try testing.expectApproxEqAbs(@as(f64, 19030.0), cut_volume, 30.0);
    }

    // Fallback seam closure and volume equivalence: a 20 x 20 wavy ground (1,760 triangles > Far.least)
    // with one duplicated vertex index along the pit frontier must fall back to full evaluation and
    // produce the exact same closed volume as the welded mesh.
    const pit_lo: V = .{ 102, 73, -10 };
    const pit_hi: V = .{ 158, 107, 5 };
    var welded_vol: f64 = 0;
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const ground = try addWavyGroundFaceSet(&m, 20, null);
        const host = try m.wall(ground.id, &.{try m.box(pit_lo, pit_hi)});
        const res = try m.prepare(host, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        welded_vol = res.volume;
    }
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        // Cell (8, 8) lies on the boundary of the pit in the 20 x 20 grid (x=96..108, y=72..81).
        const ground = try addWavyGroundFaceSet(&m, 20, 8 * 21 + 8);
        const host = try m.wall(ground.id, &.{try m.box(pit_lo, pit_hi)});
        const res = try m.prepare(host, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectApproxEqRel(welded_vol, res.volume, 1e-6);
    }
}

const QualityResult = struct {
    volume: f64,
    triangles: usize,
    outcome: geom.diagnostic.Outcome,
    reason: ?geom.diagnostic.Reason,
    detail: ?Detail,
    sub_id: u64,
    chord_error_metres: f32 = 0,
};

fn prepareWithCurveQuality(m: *Model, id: u32, quality: @import("curve_quality.zig").Options) !QualityResult {
    return prepareWithCurveQualityMode(m, id, quality, .strict);
}

fn prepareWithCurveQualityMode(m: *Model, id: u32, quality: @import("curve_quality.zig").Options, mode: @FieldType(Report, "mode")) !QualityResult {
    return prepareWithCurveQualityOpts(m, id, quality, mode, false);
}

fn prepareWithCurveQualityOpts(m: *Model, id: u32, quality: @import("curve_quality.zig").Options, mode: @FieldType(Report, "mode"), for_render: bool) !QualityResult {
    const full = @import("geom.zig");
    const a = testing.allocator;
    var file = try m.parse();
    defer file.deinit();
    var context = try full.PreparationContext.initWithQuality(a, &file, 0, quality);
    defer context.deinit();
    var records: [8]geom.diagnostic.Record = undefined;
    var report: Report = .{ .mode = mode, .records = &records };
    const opts: full.ConvertGeomOptions = .{ .diagnostics = &report, .curve_quality = quality };
    const groups = (if (for_render)
        try full.walkElementGroupedForRender(&context, &file, a, a, file.byId(id).?, opts)
    else
        try full.walkElementGrouped(&context, &file, a, file.byId(id).?, opts, false)) orelse try a.alloc(full.ItemMesh, 0);
    defer {
        for (groups) |*g| g.mesh.deinit();
        a.free(groups);
    }
    var volume: f64 = 0;
    var triangles: usize = 0;
    for (groups) |group| {
        // Verify closed mesh by f32 edge orientation cancellation.
        var edges: std.AutoHashMapUnmanaged([2][3]u32, i32) = .empty;
        defer edges.deinit(a);
        for (0..group.mesh.nt) |t| for (0..3) |i| {
            var ends: [2][3]u32 = undefined;
            for (&ends, [_]usize{ i, (i + 1) % 3 }) |*end, corner| for (end, 0..) |*x, axis| {
                x.* = @bitCast(group.mesh.verts[3 * group.mesh.tris[3 * t + corner] + axis] + 0);
            };
            const forward = std.mem.order(u32, &ends[0], &ends[1]) == .lt;
            if (!forward) std.mem.swap([3]u32, &ends[0], &ends[1]);
            const entry = try edges.getOrPutValue(a, ends, 0);
            entry.value_ptr.* += if (forward) 1 else -1;
        };
        var it = edges.valueIterator();
        while (it.next()) |sum| try testing.expectEqual(@as(i32, 0), sum.*);
        volume += full.meshSignedVolume6(group.mesh) / 6.0;
        triangles += group.mesh.nt;
    }
    var outcome: geom.diagnostic.Outcome = undefined;
    for (std.enums.values(geom.diagnostic.Outcome)) |o| {
        if (report.counts.products[@backingInt(o)] == 1) outcome = o;
    }
    return .{
        .volume = volume,
        .triangles = triangles,
        .outcome = outcome,
        .reason = if (report.details().len > 0) report.details()[0].reason else null,
        .detail = if (report.details().len > 0) report.details()[0].detail else null,
        .sub_id = if (report.details().len > 0) report.details()[0].sub_id else 0,
        .chord_error_metres = if (report.details().len > 0) report.details()[0].chord_error_metres else 0,
    };
}

fn buildWeirModel(m: *Model, notches: usize, as_chain: bool) !struct { host: u32, expected_volume: f64 } {
    try m.declare(1e-5);
    const nf: f64 = @floatFromInt(notches);
    const radius = nf * 0.2 / (2.0 * std.math.pi);
    const ring_profile = try m.add("IFCCIRCLEHOLLOWPROFILEDEF(.AREA.,$,$,{d:.12},0.004)", .{radius});
    var body = try m.add("IFCEXTRUDEDAREASOLID(#{d},$,#1,0.3)", .{ring_profile});

    const p0 = try m.add("IFCCARTESIANPOINT((0.,-0.06))", .{});
    const p1 = try m.add("IFCCARTESIANPOINT((0.07,0.01))", .{});
    const p2 = try m.add("IFCCARTESIANPOINT((-0.07,0.01))", .{});
    const notch_poly = try m.polyline(&.{ p0, p1, p2, p0 });
    const notch_profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{notch_poly});

    var cuts = try testing.allocator.alloc(u32, notches);
    defer testing.allocator.free(cuts);
    for (0..notches) |i| {
        const angle = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / nf;
        const c = @cos(angle);
        const s = @sin(angle);
        const at = try m.placement(.{ (radius - 0.05) * c, (radius - 0.05) * s, 0.3 }, .{ c, s, 0 }, .{ -s, c, 0 });
        cuts[i] = try m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#1,0.1)", .{ notch_profile, at });
    }

    const host = if (as_chain) blk: {
        for (cuts) |cut| body = try m.boolean(.subtract, body, cut);
        break :blk try m.wall(body, &.{});
    } else try m.wall(body, cuts);

    const expected = 2.0 * std.math.pi * (radius - 0.002) * 0.004 * 0.3 - nf * 0.06 * 0.06 * 0.004;
    return .{ .host = host, .expected_volume = expected };
}

test "thin hollow circular plate with 240 notched openings matches boolean chain (#148)" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };

    // Exact #148 reproducer: 240 radial notches as IfcOpeningElement on a 4 mm thin circular weir.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const weir = try buildWeirModel(&m, 240, false);
        const res = try prepareWithCurveQuality(&m, weir.host, quality);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectEqual(@as(?Detail, null), res.detail);
        try testing.expectApproxEqAbs(weir.expected_volume, res.volume, 1e-4);
    }

    // Volume equivalence between IfcOpeningElement voids and an IfcBooleanResult DIFFERENCE chain.
    {
        var m_open = try Model.init(testing.allocator);
        defer m_open.text.deinit();
        const open_weir = try buildWeirModel(&m_open, 24, false);
        const open_res = try prepareWithCurveQuality(&m_open, open_weir.host, quality);

        var m_chain = try Model.init(testing.allocator);
        defer m_chain.text.deinit();
        const chain_weir = try buildWeirModel(&m_chain, 24, true);
        const chain_res = try prepareWithCurveQuality(&m_chain, chain_weir.host, quality);

        try testing.expectEqual(geom.diagnostic.Outcome.complete, open_res.outcome);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, chain_res.outcome);
        try testing.expectApproxEqAbs(chain_res.volume, open_res.volume, 1e-6);
    }
}

test "review292 IFC rounded opening" {
    var m = try Model.init(std.testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-6);
    const body = try m.boolean(.join, try m.box(.{ 0, 0, 999 }, .{ 1, 1, 1000.00002 }), try m.box(.{ 2, 0, 999 }, .{ 3, 1, 1000.00002 }));
    const opening = try m.rod(.{ 1.5, 0.5, 1000 }, .{ 1.5, 0.5, 4000 }, 1.5);
    const wall = try m.wall(body, &.{opening});
    const result = try m.prepare(wall, .best_effort);
    try testing.expectEqual(Detail.opening_no_intersection, result.detail);
    try std.testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
}

fn buildPencilTip(m: *Model, cuts: usize, agreement: bool) !u32 {
    try m.declare(1e-5);
    var item = try m.box(.{ -0.5, -0.5, 0 }, .{ 0.5, 0.5, 6 });
    const flag = if (agreement) ".T." else ".F.";
    const sign: f64 = if (agreement) -1.0 else 1.0;
    const nf: f64 = @floatFromInt(cuts);
    for (0..cuts) |i| {
        const turn = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / nf;
        const c = @cos(turn);
        const s = @sin(turn);
        const at = try m.placement(.{ 0.4 * c, 0.4 * s, 6.0 }, .{ sign * 0.8 * c, sign * 0.8 * s, sign * 0.6 }, .{ -s, c, 0.0 });
        const pl = try m.add("IFCPLANE(#{d})", .{at});
        const hs = try m.add("IFCHALFSPACESOLID(#{d},{s})", .{ pl, flag });
        item = try m.add("IFCBOOLEANCLIPPINGRESULT(.DIFFERENCE.,#{d},#{d})", .{ item, hs });
    }
    return m.wall(item, &.{});
}

test "many half-spaces at one tip, both agreement flags, non-convex host, empty cut, and 400 slots (#314)" {
    // 32, 48, 128, and 400 half-spaces meeting at one tip (AgreementFlag = .F.).
    var vol_32: f64 = 0;
    for ([_]usize{ 32, 48, 128, 400 }) |cuts| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const host = try buildPencilTip(&m, cuts, false);
        const res = try m.prepare(host, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectEqual(@as(?Detail, null), res.detail);
        try testing.expect(res.triangles > 0);
        try testing.expect(res.volume > 5.5 and res.volume < 6.0);
        if (cuts == 32) vol_32 = res.volume;
    }

    // AgreementFlag = .T. with negated normal matches AgreementFlag = .F. exactly.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const host = try buildPencilTip(&m, 32, true);
        const res = try m.prepare(host, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectApproxEqRel(vol_32, res.volume, 1e-6);
    }

    // Non-convex host (hollow rectangular extrusion) cut obliquely by a half-space
    // produces a watertight cross-section with an interior hole.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const outer = try m.rectangle(.{ -2, -2 }, .{ 2, 2 });
        const inner = try m.rectangle(.{ -1, -1 }, .{ 1, 1 });
        const profile = try m.add("IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#{d},(#{d}))", .{ outer, inner });
        const hollow = try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,4.)", .{profile});
        const cut = try m.boolean(.subtract, hollow, try m.halfSpace(.{ 0, 0, 2 }, .{ 0.2, 0.3, 1.0 }));
        _ = try m.expect(try m.wall(cut, &.{}), 24.0);
    }

    // Non-convex U-shaped host cut across its two legs produces a disconnected multi-loop cap.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const arch = try m.boolean(.subtract, try m.box(.{ 0, 0, 0 }, .{ 4, 1, 3 }), try m.box(.{ 1, -1, -1 }, .{ 3, 2, 2 }));
        const cut = try m.boolean(.subtract, arch, try m.halfSpace(.{ 0, 0, 1 }, .{ 0, 0, 1 }));
        _ = try m.expect(try m.wall(cut, &.{}), 2.0);
    }

    // Empty-cut case: half-space clips away the entire solid cleanly.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const box = try m.box(.{ -0.5, -0.5, 0 }, .{ 0.5, 0.5, 6 });
        const cut = try m.boolean(.subtract, box, try m.halfSpace(.{ 0, 0, -1 }, .{ 0, 0, 1 }));
        const res = try m.prepare(try m.wall(cut, &.{}), .strict);
        try testing.expectEqual(@as(usize, 0), res.triangles);
        try testing.expectEqual(@as(?Detail, null), res.detail);
    }

    // 400 disjoint slots remain fast and accurate.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        var item = try m.box(.{ -0.5, -0.5, 0 }, .{ 0.5, 0.5, 6 });
        const cuts: usize = 400;
        const cf: f64 = @floatFromInt(cuts);
        for (0..cuts) |i| {
            const z0 = 6.0 * (@as(f64, @floatFromInt(i)) + 0.25) / cf;
            const slot = try m.box(.{ 0.4, -1.0, z0 }, .{ 0.6, 1.0, z0 + 3.0 / cf });
            item = try m.boolean(.subtract, item, slot);
        }
        const res = try m.prepare(try m.wall(item, &.{}), .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectApproxEqRel(@as(f64, 5.7), res.volume, 1e-4);
    }
}

fn sphereMinusSphereVolume(r_big: f64, r_small: f64, dist: f64) f64 {
    const x = (dist * dist + r_big * r_big - r_small * r_small) / (2.0 * dist);
    const h1 = r_big - x;
    const h2 = r_small - (dist - x);
    const v_lens = (std.math.pi / 3.0) * (h1 * h1 * (3.0 * r_big - h1) + h2 * h2 * (3.0 * r_small - h2));
    return (4.0 / 3.0) * std.math.pi * r_big * r_big * r_big - v_lens;
}

test "large spheres cut by half-space and smaller sphere at 0.5 mm chord error (#301)" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };

    // 2.4 m, 10 m, and 54 m spheres cut by IfcHalfSpaceSolid draw strictly at full 0.5 mm quality.
    for ([_]f64{ 2.4, 10.0, 54.0 }) |radius| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const sphere = try m.add("IFCSPHERE(#3,{d:.6})", .{radius});
        const hs = try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 });
        const cut = try m.boolean(.subtract, sphere, hs);
        const host = try m.wall(cut, &.{});
        const res = try prepareWithCurveQualityMode(&m, host, quality, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectEqual(@as(?Detail, null), res.detail);
        try testing.expect(res.triangles > 0);
        const expected = (2.0 / 3.0) * std.math.pi * radius * radius * radius;
        try testing.expectApproxEqRel(expected, res.volume, 1e-2);
    }

    // 2.4 m, 10 m, and 54 m spheres cut by an overlapping smaller sphere at 0.5 mm chord error.
    for ([_]f64{ 2.4, 10.0, 54.0 }) |radius| {
        const r_small = 0.4 * radius;
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const big = try m.add("IFCSPHERE(#3,{d:.6})", .{radius});
        const offset = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ radius, 0, 0 })});
        const small = try m.add("IFCSPHERE(#{d},{d:.6})", .{ offset, r_small });
        const cut = try m.boolean(.subtract, big, small);
        const host = try m.wall(cut, &.{});
        const res = try prepareWithCurveQualityOpts(&m, host, quality, .best_effort, true);
        try testing.expect(res.triangles > 0);
        const expected = sphereMinusSphereVolume(radius, r_small, radius);
        try testing.expectApproxEqRel(expected, res.volume, 2e-2);
        if (radius >= 54.0) {
            try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
            try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
            try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
            try testing.expect(res.sub_id != 0);
            try testing.expectError(error.IncompleteGeometry, prepareWithCurveQualityOpts(&m, host, quality, .strict, true));
        } else {
            try testing.expect(res.outcome == .complete or res.outcome == .partial);
            if (res.outcome == .partial) {
                try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
                try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
            }
        }
    }
}

fn addTwistedOvalBrep(m: *Model, x: f64, lean: f64, twist: f64) !u32 {
    var net: [6][2]f64 = undefined;
    for (&net, 0..) |*pt, i| {
        const a = std.math.pi * @as(f64, @floatFromInt(i)) / 3.0;
        pt.* = .{ 2.5 * @cos(a), 1.5 * @sin(a) };
    }
    const parts = [_][4]f64{
        .{ 1.0 / 6.0, 4.0 / 6.0, 1.0 / 6.0, 0.0 },
        .{ 0.0, 2.0 / 3.0, 1.0 / 3.0, 0.0 },
        .{ 0.0, 1.0 / 3.0, 2.0 / 3.0, 0.0 },
    };
    var curve: [18][2]f64 = undefined;
    for (0..6) |i| for (parts, 0..) |row, r| {
        var cx: f64 = 0;
        var cy: f64 = 0;
        for (row, 0..) |w, k| {
            cx += w * net[(i + k) % 6][0];
            cy += w * net[(i + k) % 6][1];
        }
        curve[i * 3 + r] = .{ cx, cy };
    };

    var rows: [2][19]u32 = undefined;
    const levels = [_]struct { dx: f64, t: f64, z: f64 }{
        .{ .dx = 0.0, .t = 0.0, .z = 0.0 },
        .{ .dx = lean, .t = twist, .z = 16.0 },
    };
    for (levels, 0..) |lv, li| {
        for (curve, 0..) |p, pi| {
            const px = x + lv.dx + p[0] * @cos(lv.t) - p[1] * @sin(lv.t);
            const py = p[0] * @sin(lv.t) + p[1] * @cos(lv.t);
            rows[li][pi] = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9},{d:.9}))", .{ px, py, lv.z });
        }
        rows[li][18] = rows[li][0];
    }

    var ends: [2]u32 = undefined;
    var rings: [2][2]u32 = undefined;
    for (0..2) |li| {
        ends[li] = try m.add("IFCVERTEXPOINT(#{d})", .{rows[li][0]});
        const bsc = m.next;
        try m.text.writer.print("#{d}=IFCBSPLINECURVEWITHKNOTS(3,(", .{bsc});
        for (rows[li], 0..) |pid, pi| {
            if (pi > 0) try m.text.writer.writeByte(',');
            try m.text.writer.print("#{d}", .{pid});
        }
        try m.text.writer.writeAll("),.UNSPECIFIED.,.T.,.F.,(4,3,3,3,3,3,4),(0.,1.,2.,3.,4.,5.,6.),.UNSPECIFIED.);\n");
        m.next += 1;
        const ec = try m.add("IFCEDGECURVE(#{d},#{d},#{d},.T.)", .{ ends[li], ends[li], bsc });
        rings[li][0] = try m.add("IFCORIENTEDEDGE(*,*,#{d},.T.)", .{ec});
        rings[li][1] = try m.add("IFCORIENTEDEDGE(*,*,#{d},.F.)", .{ec});
    }

    const seam_line = try m.polyline(&.{ rows[0][0], rows[1][0] });
    const seam_ec = try m.add("IFCEDGECURVE(#{d},#{d},#{d},.T.)", .{ ends[0], ends[1], seam_line });
    const up0 = try m.add("IFCORIENTEDEDGE(*,*,#{d},.T.)", .{seam_ec});
    const up1 = try m.add("IFCORIENTEDEDGE(*,*,#{d},.F.)", .{seam_ec});

    const side_surf = m.next;
    try m.text.writer.print("#{d}=IFCBSPLINESURFACEWITHKNOTS(3,1,(", .{side_surf});
    for (0..19) |pi| {
        if (pi > 0) try m.text.writer.writeByte(',');
        try m.text.writer.print("(#{d},#{d})", .{ rows[0][pi], rows[1][pi] });
    }
    try m.text.writer.writeAll("),.UNSPECIFIED.,.T.,.F.,.F.,(4,3,3,3,3,3,4),(2,2),(0.,1.,2.,3.,4.,5.,6.),(0.,1.),.UNSPECIFIED.);\n");
    m.next += 1;

    const side_loop = try m.add("IFCEDGELOOP((#{d},#{d},#{d},#{d}))", .{ rings[0][0], up0, rings[1][1], up1 });
    const side_face = try m.add("IFCADVANCEDFACE((#{d}),#{d},.T.)", .{ try m.add("IFCFACEOUTERBOUND(#{d},.T.)", .{side_loop}), side_surf });

    const bot_plane = try m.add("IFCPLANE(#3)", .{});
    const bot_loop = try m.add("IFCEDGELOOP((#{d}))", .{rings[0][1]});
    const bot_face = try m.add("IFCADVANCEDFACE((#{d}),#{d},.F.)", .{ try m.add("IFCFACEOUTERBOUND(#{d},.T.)", .{bot_loop}), bot_plane });

    const top_at = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 0, 0, 16 })});
    const top_plane = try m.add("IFCPLANE(#{d})", .{top_at});
    const top_loop = try m.add("IFCEDGELOOP((#{d}))", .{rings[1][0]});
    const top_face = try m.add("IFCADVANCEDFACE((#{d}),#{d},.T.)", .{ try m.add("IFCFACEOUTERBOUND(#{d},.T.)", .{top_loop}), top_plane });

    const shell_id = try m.add("IFCCLOSEDSHELL((#{d},#{d},#{d}))", .{ side_face, bot_face, top_face });
    return m.add("IFCADVANCEDBREP(#{d})", .{shell_id});
}

test "twisted leaning ruled B-spline AdvancedBrep boolean coarsens cleanly (#315)" {
    const twist = 5.0 * std.math.pi / 180.0;
    const cases = [_]struct { chord: f64, angle: f64 }{
        .{ .chord = 0.0005, .angle = 0.35 },
        .{ .chord = 0.002, .angle = 0.8 },
    };
    for (cases) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const a = try addTwistedOvalBrep(&m, 0.0, 1.5, twist);
        const b = try addTwistedOvalBrep(&m, 3.0, -1.5, -twist);
        const cut = try m.boolean(.subtract, b, a);
        const host = try m.wall(cut, &.{});
        const quality: @import("curve_quality.zig").Options = .{
            .chord_error_metres = case.chord,
            .max_angle_radians = case.angle,
            .max_segments = 4096,
        };
        const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expect(res.sub_id != 0);
        try testing.expect(res.triangles > 0);
        try testing.expectApproxEqAbs(@as(f64, 57.2), res.volume, 1.0);
        try testing.expectError(error.IncompleteGeometry, prepareWithCurveQualityMode(&m, host, quality, .strict));
    }
}

test "concave U-profile extrusion caps have exact non-overlapping outward triangles (#314)" {
    const full = @import("geom.zig");
    const a = testing.allocator;
    const pts = [_][2]f64{
        .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 3, 4 },
        .{ 3, 1 }, .{ 1, 1 }, .{ 1, 4 }, .{ 0, 4 },
    };
    const cases = [_]struct { cut_z: f64, expected_vol: f64, top_z: f64 }{
        .{ .cut_z = 2.0, .expected_vol = 20.0, .top_z = 2.0 },
        .{ .cut_z = 4.0, .expected_vol = 40.0, .top_z = 4.0 },
        .{ .cut_z = 6.0, .expected_vol = 40.0, .top_z = 4.0 },
    };
    for (cases) |case| {
        var m = try Model.init(a);
        defer m.text.deinit();
        try m.declare(1e-5);
        var pids: [9]u32 = undefined;
        for (pts, 0..) |p, i| pids[i] = try m.add("IFCCARTESIANPOINT(({d:.6},{d:.6}))", .{ p[0], p[1] });
        pids[8] = pids[0];
        const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{try m.polyline(&pids)});
        const extrude = try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,4.)", .{profile});
        const cut = try m.boolean(.subtract, extrude, try m.halfSpace(.{ 0, 0, case.cut_z }, .{ 0, 0, 1 }));
        const host = try m.wall(cut, &.{});

        var file = try m.parse();
        defer file.deinit();
        var context = try full.PreparationContext.init(a, &file);
        defer context.deinit();
        var records: [4]geom.diagnostic.Record = undefined;
        var report: Report = .{ .mode = .strict, .records = &records };
        const groups = (try full.walkElementGrouped(&context, &file, a, file.byId(host).?, .{ .diagnostics = &report }, false)).?;
        defer {
            for (groups) |*g| g.mesh.deinit();
            a.free(groups);
        }
        try testing.expectEqual(@as(usize, 0), report.details().len);
        var volume: f64 = 0;
        var cap_abs_area: f64 = 0;
        var reversed_cap_area: f64 = 0;
        for (groups) |group| {
            volume += full.meshSignedVolume6(group.mesh) / 6.0;
            for (0..group.mesh.nt) |t| {
                const v0 = group.mesh.tris[3 * t];
                const v1 = group.mesh.tris[3 * t + 1];
                const v2 = group.mesh.tris[3 * t + 2];
                const p0: V = .{ group.mesh.verts[3 * v0], group.mesh.verts[3 * v0 + 1], group.mesh.verts[3 * v0 + 2] };
                const p1: V = .{ group.mesh.verts[3 * v1], group.mesh.verts[3 * v1 + 1], group.mesh.verts[3 * v1 + 2] };
                const p2: V = .{ group.mesh.verts[3 * v2], group.mesh.verts[3 * v2 + 1], group.mesh.verts[3 * v2 + 2] };
                const cross = geom.vec.cross(geom.vec.sub(p1, p0), geom.vec.sub(p2, p0));
                const area = 0.5 * geom.vec.length(cross);
                if (@abs(cross[2]) > 0.99 * geom.vec.length(cross)) {
                    cap_abs_area += area;
                    const mean_z = (p0[2] + p1[2] + p2[2]) / 3.0;
                    if (@abs(mean_z) < 0.01 and cross[2] > 0) reversed_cap_area += area;
                    if (@abs(mean_z - case.top_z) < 0.01 and cross[2] < 0) reversed_cap_area += area;
                }
            }
        }
        try testing.expectApproxEqAbs(case.expected_vol, volume, 1e-4);
        try testing.expectApproxEqAbs(@as(f64, 20.0), cap_abs_area, 1e-4);
        try testing.expectEqual(@as(f64, 0.0), reversed_cap_area);
    }
}

test "reflected 54 m sphere cut by half-space keeps full quality (#301)" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const sphere = try m.add("IFCSPHERE(#3,54.)", .{});
    const hs = try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 });
    const cut = try m.boolean(.subtract, sphere, hs);
    const rep = try m.add("IFCSHAPEREPRESENTATION(#{d},'Body','CSG',(#{d}))", .{ m.context.?, cut });
    const map = try m.add("IFCREPRESENTATIONMAP(#3,#{d})", .{rep});
    const neg_x = try m.add("IFCDIRECTION((-1.,0.,0.))", .{});
    const pos_y = try m.add("IFCDIRECTION((0.,1.,0.))", .{});
    const op = try m.add("IFCCARTESIANTRANSFORMATIONOPERATOR3D(#{d},#{d},#2,1.,#1)", .{ neg_x, pos_y });
    const mapped = try m.add("IFCMAPPEDITEM(#{d},#{d})", .{ map, op });
    const host = try m.wall(mapped, &.{});
    const res = try prepareWithCurveQualityMode(&m, host, quality, .strict);
    try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
    try testing.expectEqual(@as(?Detail, null), res.detail);
    try testing.expectEqual(@as(usize, 267_544), res.triangles);
    const expected = (2.0 / 3.0) * std.math.pi * 54.0 * 54.0 * 54.0;
    try testing.expectApproxEqRel(expected, res.volume, 1e-2);
}

test "cancelled boolean terminates immediately without coarsening retries" {
    const poly = @import("poly_csg.zig");
    const planar = @import("planar_boolean.zig");
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const sphere = try m.add("IFCSPHERE(#3,300.)", .{});
    const hs = try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 });
    const cut = try m.boolean(.subtract, sphere, hs);
    _ = try m.wall(cut, &.{});
    var file = try m.parse();
    defer file.deinit();
    var openings = try geom.openings.buildOpeningsIndex(&file, testing.allocator);
    defer geom.openings.deinitOpeningsIndex(&openings, testing.allocator);
    const resolved = try @import("curve_quality.zig").Resolved.init(&file, .{
        .chord_error_metres = 0.0001,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    });

    // Pre-cancelled: 0 attempts executed.
    {
        var token: std.atomic.Value(u32) = .init(1);
        planar.cancellation = &token;
        defer planar.cancellation = null;
        var issues: geom.diagnostic.Issues = .{};
        try testing.expectError(
            error.OutOfMemory,
            poly.evaluateBooleanTree(testing.allocator, &openings, &file, file.byId(cut).?, .identity(), null, .identity(), &issues, resolved, null),
        );
        try testing.expectEqual(@as(usize, 0), poly.test_last_evaluate_attempts);
    }

    // Cancelled mid-attempt (while hitting the 64 MiB limit on a 300 m sphere):
    // must abort immediately after 1 attempt with zero retry evaluations.
    {
        var canceller: Canceller = .{ .left = 0 };
        planar.cancellation = &canceller.token;
        defer planar.cancellation = null;
        var issues: geom.diagnostic.Issues = .{};
        try testing.expectError(
            error.OutOfMemory,
            poly.evaluateBooleanTree(canceller.allocator(), &openings, &file, file.byId(cut).?, .identity(), null, .identity(), &issues, resolved, null),
        );
        try testing.expectEqual(@as(u32, 1), canceller.token.load(.acquire));
        try testing.expectEqual(@as(usize, 1), poly.test_last_evaluate_attempts);
    }
}

test "zero-triangle max_segments failure relaxes max_angle and preserves culprit sub_id" {
    // 1 m sphere with max_segments=64 fails with 0 triangles on attempt 0 for both:
    // - angle-limited (chord=2 mm, max_angle=0.08 -> 79 > 64)
    // - chord-limited (chord=0.1 mm, max_angle=0.35 -> 223 > 64)
    // Repeated zero-triangle retries must relax both chord_error and max_angle so
    // both recover cleanly with resource_limit attributed to the sphere.
    const recover_cases = [_]struct { chord: f64, angle: f64 }{
        .{ .chord = 0.002, .angle = 0.08 },
        .{ .chord = 0.0001, .angle = 0.35 },
    };
    for (recover_cases) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const sphere = try m.add("IFCSPHERE(#3,1.)", .{});
        const hs = try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 });
        const cut = try m.boolean(.subtract, sphere, hs);
        const host = try m.wall(cut, &.{});
        const quality: @import("curve_quality.zig").Options = .{
            .chord_error_metres = case.chord,
            .max_angle_radians = case.angle,
            .max_segments = 64,
        };
        const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expectEqual(@as(u64, sphere), res.sub_id);
        try testing.expect(res.triangles > 0);
        try testing.expectApproxEqRel((2.0 / 3.0) * std.math.pi, res.volume, 3e-2);
    }

    // When max_segments is below the sphere minimum (16), all retries exhaust and
    // the failing operand sub_id is preserved (never 0).
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const sphere = try m.add("IFCSPHERE(#3,1.)", .{});
        const hs = try m.halfSpace(.{ 0, 0, 0 }, .{ 0, 0, 1 });
        const cut = try m.boolean(.subtract, sphere, hs);
        const host = try m.wall(cut, &.{});
        const quality: @import("curve_quality.zig").Options = .{
            .chord_error_metres = 0.002,
            .max_angle_radians = 0.08,
            .max_segments = 4,
        };
        const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.failed, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expectEqual(@as(u64, sphere), res.sub_id);
        try testing.expectEqual(@as(usize, 0), res.triangles);
    }
}

test "straight-edged operands do not trigger wasteful coarsening retries" {
    const poly = @import("poly_csg.zig");
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const pts = [_][2]f64{
        .{ 0, 0 }, .{ 4, 0 }, .{ 4, 4 }, .{ 3, 4 },
        .{ 3, 1 }, .{ 1, 1 }, .{ 1, 4 }, .{ 0, 4 },
    };
    var pids: [9]u32 = undefined;
    for (pts, 0..) |p, i| pids[i] = try m.add("IFCCARTESIANPOINT(({d:.6},{d:.6}))", .{ p[0], p[1] });
    pids[8] = pids[0];
    const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{try m.polyline(&pids)});
    var solid = try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,4.)", .{profile});
    // Repeat shared unions until the work/memory budget is exceeded on a purely straight-polyline extrusion.
    for (0..16) |_| solid = try m.boolean(.join, solid, solid);
    const host = try m.wall(solid, &.{});
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
    try testing.expectEqual(geom.diagnostic.Outcome.failed, res.outcome);
    try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
    try testing.expectEqual(@as(usize, 1), poly.test_last_evaluate_attempts);

    // Planar IfcAdvancedBrep cube with typed IFCFACEOUTERBOUND and straight
    // polyline edges must also take 1 attempt under resource exhaustion.
    {
        var am = try Model.init(testing.allocator);
        defer am.text.deinit();
        try am.declare(1e-5);
        const corners = [_]V{
            .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 2, 2, 0 }, .{ 0, 2, 0 },
            .{ 0, 0, 2 }, .{ 2, 0, 2 }, .{ 2, 2, 2 }, .{ 0, 2, 2 },
        };
        var cp: [8]u32 = undefined;
        var vp: [8]u32 = undefined;
        for (corners, 0..) |c, i| {
            cp[i] = try am.point(c);
            vp[i] = try am.add("IFCVERTEXPOINT(#{d})", .{cp[i]});
        }
        const edge_ends = [_][2]usize{
            .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 },
            .{ 4, 5 }, .{ 5, 6 }, .{ 6, 7 }, .{ 7, 4 },
            .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
        };
        var ec: [12]u32 = undefined;
        for (edge_ends, 0..) |ee, i| {
            const pl = try am.polyline(&.{ cp[ee[0]], cp[ee[1]] });
            ec[i] = try am.add("IFCEDGECURVE(#{d},#{d},#{d},.T.)", .{ vp[ee[0]], vp[ee[1]], pl });
        }
        const face_defs = [_]struct {
            origin: V,
            normal: V,
            ref: V,
            edges: [4]struct { usize, bool },
        }{
            .{ .origin = .{ 0, 0, 0 }, .normal = .{ 0, 0, -1 }, .ref = .{ 1, 0, 0 }, .edges = .{ .{ 3, false }, .{ 2, false }, .{ 1, false }, .{ 0, false } } },
            .{ .origin = .{ 0, 0, 2 }, .normal = .{ 0, 0, 1 }, .ref = .{ 1, 0, 0 }, .edges = .{ .{ 4, true }, .{ 5, true }, .{ 6, true }, .{ 7, true } } },
            .{ .origin = .{ 0, 0, 0 }, .normal = .{ 0, -1, 0 }, .ref = .{ 1, 0, 0 }, .edges = .{ .{ 0, true }, .{ 9, true }, .{ 4, false }, .{ 8, false } } },
            .{ .origin = .{ 2, 2, 0 }, .normal = .{ 0, 1, 0 }, .ref = .{ -1, 0, 0 }, .edges = .{ .{ 2, true }, .{ 11, true }, .{ 6, false }, .{ 10, false } } },
            .{ .origin = .{ 0, 2, 0 }, .normal = .{ -1, 0, 0 }, .ref = .{ 0, -1, 0 }, .edges = .{ .{ 3, true }, .{ 8, true }, .{ 7, false }, .{ 11, false } } },
            .{ .origin = .{ 2, 0, 0 }, .normal = .{ 1, 0, 0 }, .ref = .{ 0, 1, 0 }, .edges = .{ .{ 1, true }, .{ 10, true }, .{ 5, false }, .{ 9, false } } },
        };
        var face_ids: [6]u32 = undefined;
        for (face_defs, 0..) |fd, fi| {
            var oe: [4]u32 = undefined;
            for (fd.edges, 0..) |e, ei| {
                oe[ei] = try am.add("IFCORIENTEDEDGE(*,*,#{d},{s})", .{ ec[e[0]], if (e[1]) ".T." else ".F." });
            }
            const loop = try am.add("IFCEDGELOOP((#{d},#{d},#{d},#{d}))", .{ oe[0], oe[1], oe[2], oe[3] });
            const bound = try am.add("IFCFACEOUTERBOUND(#{d},.T.)", .{loop});
            const place = try am.placement(fd.origin, fd.normal, fd.ref);
            const plane = try am.add("IFCPLANE(#{d})", .{place});
            face_ids[fi] = try am.add("IFCADVANCEDFACE((#{d}),#{d},.T.)", .{ bound, plane });
        }
        const shell = try am.add("IFCCLOSEDSHELL((#{d},#{d},#{d},#{d},#{d},#{d}))", .{
            face_ids[0], face_ids[1], face_ids[2], face_ids[3], face_ids[4], face_ids[5],
        });
        const brep = try am.add("IFCADVANCEDBREP(#{d})", .{shell});
        // Verify the planar IfcAdvancedBrep cube itself is valid first.
        const single_host = try am.wall(try am.boolean(.subtract, brep, try am.halfSpace(.{ 0, 0, 10 }, .{ 0, 0, 1 })), &.{});
        const ok = try prepareWithCurveQualityMode(&am, single_host, quality, .strict);
        try testing.expectApproxEqAbs(@as(f64, 8.0), ok.volume, 1e-4);

        // Now repeat unions to exhaust work/memory budget: must take exactly 1 attempt.
        var brep_solid = brep;
        for (0..16) |_| brep_solid = try am.boolean(.join, brep_solid, brep_solid);
        const fail_host = try am.wall(brep_solid, &.{});
        const fail_res = try prepareWithCurveQualityMode(&am, fail_host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.failed, fail_res.outcome);
        try testing.expectEqual(@as(?Detail, .resource_limit), fail_res.detail);
        try testing.expectEqual(@as(usize, 1), poly.test_last_evaluate_attempts);
    }
}

test "shared composite-curve DAG quality classification stays O(V)" {
    const poly = @import("poly_csg.zig");
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    try m.declare(1e-5);
    const p0 = try m.add("IFCCARTESIANPOINT((0.,0.))", .{});
    const p1 = try m.add("IFCCARTESIANPOINT((1.,0.))", .{});
    var cur = try m.polyline(&.{ p0, p1 });
    // 6 levels x 8-way sharing -> 299,593 tree visits without memoization, O(V) with memoization.
    for (0..6) |_| {
        var segs: [8]u32 = undefined;
        for (&segs) |*s| s.* = try m.add("IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#{d})", .{cur});
        cur = try m.add("IFCCOMPOSITECURVE((#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d}),.F.)", .{
            segs[0], segs[1], segs[2], segs[3], segs[4], segs[5], segs[6], segs[7],
        });
    }
    const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{cur});
    const extrude = try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,2.)", .{profile});
    const cut = try m.boolean(.subtract, extrude, try m.halfSpace(.{ 0, 0, 1 }, .{ 0, 0, 1 }));
    const host = try m.wall(cut, &.{});
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    _ = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
    try testing.expect(poly.test_last_quality_visits > 0);
    try testing.expect(poly.test_last_quality_visits <= 100);
    try testing.expectEqual(@as(usize, 1), poly.test_last_evaluate_attempts);
}

test "intersection resource_limit blames the boolean node regardless of operand order" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    for ([_]bool{ false, true }) |swap| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const sphere = try m.add("IFCSPHERE(#3,54.)", .{});
        const box = try m.box(.{ -60, -60, -60 }, .{ 60, 60, 0 });
        const inter = try m.boolean(.intersect, if (swap) box else sphere, if (swap) sphere else box);
        const host = try m.wall(inter, &.{});
        const res = try prepareWithCurveQualityOpts(&m, host, quality, .best_effort, true);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expectEqual(@as(u64, inter), res.sub_id);
        const expected = (2.0 / 3.0) * std.math.pi * 54.0 * 54.0 * 54.0;
        try testing.expectApproxEqRel(expected, res.volume, 2e-2);
    }
}

test "Reference-only opening is not subtracted and emits zero diagnostics (#236)" {
    const Case = struct { reps: []const []const u8, volume: f64, detail: ?Detail, strict_ok: bool };
    for ([_]Case{
        .{ .reps = &.{"Body"}, .volume = 2.2, .detail = null, .strict_ok = true },
        .{ .reps = &.{"Reference"}, .volume = 2.4, .detail = null, .strict_ok = true },
        .{ .reps = &.{"reference"}, .volume = 2.4, .detail = null, .strict_ok = true },
        .{ .reps = &.{ "Reference", "Body" }, .volume = 2.2, .detail = null, .strict_ok = true },
        .{ .reps = &.{"Box"}, .volume = 2.2, .detail = .alternate_representation, .strict_ok = false },
    }) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const wall_solid = try m.box(.{ 0, 0, 0 }, .{ 4, 0.2, 3 });
        const host = try m.wall(wall_solid, &.{});
        const cut_solid = try m.box(.{ 1, -0.1, 1 }, .{ 2, 0.3, 2 });
        var rep_ids: [2]u32 = undefined;
        for (case.reps, 0..) |ident, i| {
            rep_ids[i] = try m.add("IFCSHAPEREPRESENTATION(#5,'{s}','SweptSolid',(#{d}))", .{ ident, cut_solid });
        }
        const shape = if (case.reps.len == 1)
            try m.add("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}))", .{rep_ids[0]})
        else
            try m.add("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d},#{d}))", .{ rep_ids[0], rep_ids[1] });
        const opening = try m.add("IFCOPENINGELEMENT('op',$,$,$,$,#4,#{d},$,.OPENING.)", .{shape});
        _ = try m.add("IFCRELVOIDSELEMENT('v',$,$,$,#{d},#{d})", .{ host, opening });
        const res = try m.prepare(host, .best_effort);
        try testing.expectApproxEqAbs(case.volume, res.volume, 1e-3);
        try testing.expectEqual(case.detail, res.detail);
        if (case.strict_ok) {
            const strict = try m.prepare(host, .strict);
            try testing.expectApproxEqAbs(case.volume, strict.volume, 1e-3);
            try testing.expectEqual(@as(?Detail, null), strict.detail);
        } else {
            try testing.expectError(error.IncompleteGeometry, m.prepare(host, .strict));
        }
    }
}

test "openings cut straight and bent IfcSweptDiskSolid and report opening_no_intersection when disjoint (#188)" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    const Kind = enum { straight, bent, polygonal };
    for ([_]Kind{ .straight, .bent, .polygonal }) |kind| {
        for ([_]bool{ false, true }) |far| {
            var m = try Model.init(testing.allocator);
            defer m.text.deinit();
            try m.declare(1e-5);
            const solid = switch (kind) {
                .straight => try m.rod(.{ 0, 0, 0 }, .{ 2, 0, 0 }, 0.01),
                .bent => blk: {
                    const line = try m.polyline(&.{
                        try m.point(.{ 0, 0, 0 }),
                        try m.point(.{ 1, 0, 0 }),
                        try m.point(.{ 2, 0, 0.3 }),
                    });
                    break :blk try m.add("IFCSWEPTDISKSOLID(#{d},0.01,$,$,$)", .{line});
                },
                .polygonal => blk: {
                    const line = try m.polyline(&.{
                        try m.point(.{ 0, 0, 0 }),
                        try m.point(.{ 1, 0, 0 }),
                        try m.point(.{ 2, 0, 0.3 }),
                    });
                    break :blk try m.add("IFCSWEPTDISKSOLIDPOLYGONAL(#{d},0.01,$,$,$,0.05)", .{line});
                },
            };
            const x0: f64 = if (far) 3.9 else 0.4;
            const cutter = try m.box(.{ x0, -0.1, -0.1 }, .{ x0 + 0.2, 0.1, 0.1 });
            const host = try m.wall(solid, &.{cutter});
            const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
            const cm3 = res.volume * 1e6;
            if (far) {
                try testing.expect(cm3 > 610.0);
                try testing.expectEqual(@as(?Detail, .opening_no_intersection), res.detail);
            } else {
                try testing.expect(cm3 > 550.0 and cm3 < 575.0);
                try testing.expectEqual(@as(?Detail, null), res.detail);
                try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
                const strict = try prepareWithCurveQuality(&m, host, quality);
                try testing.expectApproxEqRel(res.volume, strict.volume, 1e-4);
            }
        }
    }
}

test "unsupported open host checks opening bounding box before reporting unsupported_opening (#188)" {
    const full = @import("geom.zig");
    for ([_]bool{ true, false }) |disjoint| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        // An open single-triangle sheet cannot be admitted as a closed solid for Boolean cutting.
        const pts = try m.add("IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(2.,0.,0.),(0.,2.,0.)))", .{});
        const sheet = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.F.,((1,2,3)),$)", .{pts});
        const cutter = if (disjoint)
            try m.box(.{ 10, 10, -1 }, .{ 11, 11, 1 })
        else
            try m.box(.{ 0.2, 0.2, -1 }, .{ 0.8, 0.8, 1 });
        const host = try m.wall(sheet, &.{cutter});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 1), report.details().len);
        try testing.expectEqual(if (disjoint) Detail.opening_no_intersection else Detail.unsupported_opening, report.details()[0].detail);
    }
}

test "curved opening bounds padding prevents false disjoint on open sheet (#188)" {
    const full = @import("geom.zig");
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    for ([_]bool{ false, true }) |inherited| {
        for ([_]bool{ false, true }) |bent| {
            var m = try Model.init(testing.allocator);
            defer m.text.deinit();
            try m.declare(1e-5);
            const pts = try m.add("IFCCARTESIANPOINTLIST3D(((0.2,-0.2,0.00995),(0.8,0.,0.00995),(0.2,0.2,0.00995)))", .{});
            const sheet = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.F.,((1,2,3)),$)", .{pts});
            const cutter = if (bent) blk: {
                const line = try m.polyline(&.{
                    try m.point(.{ 0, 0, 0 }),
                    try m.point(.{ 1, 0, 0 }),
                    try m.point(.{ 2, 0, 0.3 }),
                });
                break :blk try m.add("IFCSWEPTDISKSOLID(#{d},0.01,$,$,$)", .{line});
            } else try m.rod(.{ 0, 0, 0 }, .{ 2, 0, 0 }, 0.01);
            const host = if (inherited) blk: {
                const part = try m.wall(sheet, &.{});
                const parent = try m.add("IFCELEMENTASSEMBLY('asm',$,$,$,$,#4,$,$,$,$)", .{});
                _ = try m.add("IFCRELAGGREGATES('agg',$,$,$,#{d},(#{d}))", .{ parent, part });
                try m.open(parent, cutter);
                break :blk part;
            } else try m.wall(sheet, &.{cutter});
            var file = try m.parse();
            defer file.deinit();
            var ctx = try full.PreparationContext.initWithQuality(testing.allocator, &file, 0, quality);
            defer ctx.deinit();
            var records: [8]geom.diagnostic.Record = undefined;
            var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
            const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
            defer {
                for (groups) |*g| g.mesh.deinit();
                testing.allocator.free(groups);
            }
            try testing.expectEqual(@as(usize, 1), report.details().len);
            try testing.expectEqual(Detail.unsupported_opening, report.details()[0].detail);
        }
    }
}

test "opening curve limits preserve renderable open host (#188)" {
    const full = @import("geom.zig");
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 8,
    };
    for ([_]bool{ false, true }) |inherited| {
        for ([_]bool{ true, false }) |far| {
            var m = try Model.init(testing.allocator);
            defer m.text.deinit();
            try m.declare(1e-5);
            const pts = try m.add("IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)))", .{});
            const sheet = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.F.,((1,2,3)),$)", .{pts});
            const cutter = if (far)
                try m.rod(.{ 50, 0, 0 }, .{ 52, 0, 0 }, 0.05)
            else
                try m.rod(.{ 0, 0, 0 }, .{ 2, 0, 0 }, 0.05);
            const host = if (inherited) blk: {
                const part = try m.wall(sheet, &.{});
                const parent = try m.add("IFCELEMENTASSEMBLY('asm',$,$,$,$,#4,$,$,$,$)", .{});
                _ = try m.add("IFCRELAGGREGATES('agg',$,$,$,#{d},(#{d}))", .{ parent, part });
                try m.open(parent, cutter);
                break :blk part;
            } else try m.wall(sheet, &.{cutter});
            var file = try m.parse();
            defer file.deinit();
            var ctx = try full.PreparationContext.initWithQuality(testing.allocator, &file, 0, quality);
            defer ctx.deinit();
            var records: [8]geom.diagnostic.Record = undefined;
            var report: geom.diagnostic.Report = .{ .mode = if (far and inherited) .strict else .best_effort, .capture_details = true, .records = &records };
            const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
            defer {
                for (groups) |*g| g.mesh.deinit();
                testing.allocator.free(groups);
            }
            try testing.expectEqual(@as(usize, 1), groups.len);
            if (far and inherited) {
                try testing.expectEqual(@as(usize, 0), report.details().len);
            } else if (far) {
                try testing.expectEqual(@as(usize, 1), report.details().len);
                try testing.expectEqual(Detail.opening_no_intersection, report.details()[0].detail);
            } else {
                try testing.expectEqual(@as(usize, 1), report.details().len);
                try testing.expectEqual(Detail.unsupported_opening, report.details()[0].detail);
            }
        }
    }
}

test "planar_boolean storable rejects non-finite f32 overflow even when narrow is false" {
    const planar = @import("planar_boolean.zig");
    var budget: planar.Budget = .{ .scratch = testing.allocator, .precision = 1e-5, .narrow = false };
    const verts = [_]V{
        .{ 1e40, 0, 0 },
        .{ 2e40, 0, 0 },
        .{ 1e40, 1e40, 0 },
        .{ 1e40, 0, 1e40 },
    };
    const tris = [_][3]u32{
        .{ 0, 2, 1 },
        .{ 0, 1, 3 },
        .{ 1, 2, 3 },
        .{ 2, 0, 3 },
    };
    try testing.expect(!(try planar.storable(testing.allocator, &budget, .{ .verts = &verts, .tris = &tris })));
}

test "opening curve limits preserve closed host for distant rod (#188)" {
    const full = @import("geom.zig");
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 8,
    };
    for ([_]bool{ false, true }) |inherited| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const plate = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 0.1 });
        const cutter = try m.rod(.{ 50, 0, 0 }, .{ 52, 0, 0 }, 0.05);
        const host = if (inherited) blk: {
            const part = try m.wall(plate, &.{});
            const parent = try m.add("IFCELEMENTASSEMBLY('asm',$,$,$,$,#4,$,$,$,$)", .{});
            _ = try m.add("IFCRELAGGREGATES('agg',$,$,$,#{d},(#{d}))", .{ parent, part });
            try m.open(parent, cutter);
            break :blk part;
        } else try m.wall(plate, &.{cutter});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.initWithQuality(testing.allocator, &file, 0, quality);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = if (inherited) .strict else .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 1), groups.len);
        if (inherited) {
            try testing.expectEqual(@as(usize, 0), report.details().len);
        } else {
            try testing.expectEqual(@as(usize, 1), report.details().len);
            try testing.expectEqual(Detail.opening_no_intersection, report.details()[0].detail);
        }
    }
}

test "thin 0.5 mm plate cuts small square opening and complete removal cleanly at 500 m (#235)" {
    const full = @import("geom.zig");
    // Case 1: 0.5 mm square through-opening in a 0.5 mm thick plate with 0.1 mm precision -> carved (32 tris).
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(0.0001);
        const pts = try m.add("IFCCARTESIANPOINTLIST3D(((500.,500.,0.),(501.,500.,0.),(501.,501.,0.),(500.,501.,0.),(500.,500.,0.0005),(501.,500.,0.0005),(501.,501.,0.0005),(500.,501.,0.0005)))", .{});
        const plate = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$)", .{pts});
        const cutter = try m.box(.{ 500.49975, 500.49975, -0.1 }, .{ 500.50025, 500.50025, 0.1 });
        const host = try m.wall(plate, &.{cutter});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var report: geom.diagnostic.Report = .{ .mode = .strict };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 0), report.observed_count);
        try testing.expectEqual(@as(usize, 1), groups.len);
        try testing.expectEqual(@as(u32, 32), groups[0].mesh.nt);
    }
    // Case 2: 3 m opening completely removing a 0.5 mm thick plate with 0.25 mm precision -> empty.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(0.00025);
        const pts = try m.add("IFCCARTESIANPOINTLIST3D(((500.,500.,0.),(501.,500.,0.),(501.,501.,0.),(500.,501.,0.),(500.,500.,0.0005),(501.,500.,0.0005),(501.,501.,0.0005),(500.,501.,0.0005)))", .{});
        const plate = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.T.,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$)", .{pts});
        const cutter = try m.box(.{ 499.0, 499.0, -0.1 }, .{ 502.0, 502.0, 0.1 });
        const host = try m.wall(plate, &.{cutter});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var report: geom.diagnostic.Report = .{ .mode = .strict };
        const groups = try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true);
        defer if (groups) |gs| {
            for (gs) |*g| g.mesh.deinit();
            testing.allocator.free(gs);
        };
        try testing.expectEqual(@as(usize, 0), report.observed_count);
        const total_tris: u32 = if (groups) |gs| blk: {
            var n: u32 = 0;
            for (gs) |g| n += g.mesh.nt;
            break :blk n;
        } else 0;
        try testing.expectEqual(@as(u32, 0), total_tris);
    }
}

test "shapeless IfcEarthworksCut and IfcOpeningElement skip cleanly without opening_fallback (#154)" {
    const full = @import("geom.zig");
    const parser = @import("../parser/parser.zig");
    const step = @import("../testing/step_fixture.zig");

    const base_decls =
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
        "#2=IFCUNITASSIGNMENT((#1));\n" ++
        "#3=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);\n" ++
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n" ++
        "#6=IFCPROJECT('P',$,'P',$,$,$,$,(#5),#2);\n" ++
        "#7=IFCLOCALPLACEMENT($,#4);\n" ++
        "#8=IFCDIRECTION((0.,0.,1.));\n" ++
        "#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,10.,10.);\n" ++
        "#11=IFCEXTRUDEDAREASOLID(#10,#4,#8,1.);\n" ++
        "#12=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#11));\n" ++
        "#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));\n" ++
        "#14=IFCGEOTECHNICALSTRATUM('G',$,'Ground',$,$,#7,#13,$,.SOLID.);\n" ++
        "#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);\n" ++
        "#21=IFCEXTRUDEDAREASOLID(#20,#4,#8,1.);\n" ++
        "#22=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#21));\n" ++
        "#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));\n" ++
        "#24=IFCPRODUCTDEFINITIONSHAPE($,$,());\n";

    // 1) Issue #154 exact cases on IFC4X3_ADD2: (1 shaped, 0 shapeless), (0, 1), (1, 1),
    //    plus empty IfcProductDefinitionShape($,$,()) and IfcOpeningElement with $.
    const clean_cases = .{
        .{
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#23,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            @as(u32, 32),
        },
        .{
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,$,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            @as(u32, 12),
        },
        .{
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#23,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);\n" ++
                "#32=IFCEARTHWORKSCUT('C2',$,'Cut2',$,$,#7,$,$,.EXCAVATION.);\n#33=IFCRELVOIDSELEMENT('V2',$,$,$,#14,#32);",
            @as(u32, 32),
        },
        .{
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#24,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            @as(u32, 12),
        },
        .{
            "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,$,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            @as(u32, 12),
        },
        .{
            "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#24,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);\n" ++
                "#32=IFCOPENINGELEMENT('O2',$,'Op2',$,$,#7,#23,$,.OPENING.);\n#33=IFCRELVOIDSELEMENT('V2',$,$,$,#14,#32);",
            @as(u32, 32),
        },
        // Inherited shapeless opening on parent assembly (both alone and mixed with direct shaped cut).
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,$,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            @as(u32, 12),
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,$,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);\n" ++
                "#32=IFCEARTHWORKSCUT('C2',$,'Cut2',$,$,#7,#23,$,.EXCAVATION.);\n#33=IFCRELVOIDSELEMENT('V2',$,$,$,#14,#32);",
            @as(u32, 32),
        },
        // Direct shapeless opening + inherited shaped cut on parent assembly.
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#23,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);\n" ++
                "#32=IFCEARTHWORKSCUT('C2',$,'Cut2',$,$,#7,$,$,.EXCAVATION.);\n#33=IFCRELVOIDSELEMENT('V2',$,$,$,#14,#32);",
            @as(u32, 32),
        },
    };
    inline for (clean_cases) |case| {
        const src = step.document("IFC4X3_ADD2", &.{ base_decls, case[0] });
        inline for (.{ geom.diagnostic.Mode.best_effort, geom.diagnostic.Mode.strict }) |mode| {
            var file = try parser.parseBytes(testing.allocator, src, "cut154.ifc");
            defer file.deinit();
            var ctx = try full.PreparationContext.init(testing.allocator, &file);
            defer ctx.deinit();
            var records: [8]geom.diagnostic.Record = undefined;
            var report: geom.diagnostic.Report = .{ .mode = mode, .capture_details = true, .records = &records };
            const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(14).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
            defer {
                for (groups) |*g| g.mesh.deinit();
                testing.allocator.free(groups);
            }
            try testing.expectEqual(@as(u64, 0), report.observed_count);
            try testing.expectEqual(@as(usize, 0), report.details().len);
            try testing.expectEqual(@as(usize, 1), groups.len);
            try testing.expectEqual(case[1], groups[0].mesh.nt);
        }
    }

    // 2) Broken references (dangling #ref, wrong entity type, non-subtraction target,
    //    malformed sibling alongside Reference, or malformed inherited opening) MUST still
    //    report opening_fallback and fail strict mode.
    const broken_cases = .{
        .{
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#99999,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.missing_reference,
        },
        .{
            "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#3,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        // Non-subtraction targets (IfcProject, IfcProjectLibrary, IfcWall with $, Reference,
        // Reference+#3, or Reference+#999999 — direct and inherited) must report opening_fallback
        // and leave the best-effort host completely uncut (12 triangles).
        .{
            "#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#6);",
            Detail.invalid_attribute,
        },
        .{
            "#30=IFCPROJECTLIBRARY('L1',$,'Lib',$,$,$,$,$,#2);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#30=IFCWALL('W1',$,'EmptyWall',$,$,#7,$,$,$);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));\n" ++
                "#30=IFCWALL('W1',$,'RefWall',$,$,#7,#26,$,$);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n" ++
                "#30=IFCWALL('W1',$,'RefWall',$,$,#7,#26,$,$);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n" ++
                "#30=IFCWALL('W1',$,'RefWall',$,$,#7,#26,$,$);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n" ++
                "#30=IFCWALL('W1',$,'RefWall',$,$,#7,#26,$,$);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.invalid_attribute,
        },
        // IfcMaterialDefinitionRepresentation and IfcPresentationLayerAssignment are not IfcProductDefinitionShape
        // and must NEVER subtract a host even when attribute 2 holds a Body representation list.
        .{
            "#29=IFCMATERIAL('M',$,$);\n#28=IFCMATERIALDEFINITIONREPRESENTATION($,$,(),#29);\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#28,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#28=IFCPRESENTATIONLAYERASSIGNMENT('L',$,(#22),$);\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#28,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        // Malformed siblings alongside a Reference representation must report opening_fallback
        // AND keep the best-effort host uncut (12 triangles, never subtracting Reference).
        .{
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.missing_reference,
        },
        .{
            "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
            Detail.invalid_attribute,
        },
        // Displaced inherited openings with malformed Reference siblings must still report opening_fallback.
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#42=IFCCARTESIANPOINT((100.,0.,0.));\n#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n#44=IFCLOCALPLACEMENT($,#43);\n" ++
                "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#999999));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#44,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.missing_reference,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#42=IFCCARTESIANPOINT((100.,0.,0.));\n#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n#44=IFCLOCALPLACEMENT($,#43);\n" ++
                "#25=IFCSHAPEREPRESENTATION(#5,'Reference','SweptSolid',(#21));\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25,#3));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#44,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.invalid_attribute,
        },
        // Displaced inherited opening with Body + malformed sibling (#999999 or #3 in either order).
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#42=IFCCARTESIANPOINT((100.,0.,0.));\n#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n#44=IFCLOCALPLACEMENT($,#43);\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#999999));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#44,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.missing_reference,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#42=IFCCARTESIANPOINT((100.,0.,0.));\n#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n#44=IFCLOCALPLACEMENT($,#43);\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#44,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#42=IFCCARTESIANPOINT((100.,0.,0.));\n#43=IFCAXIS2PLACEMENT3D(#42,$,$);\n#44=IFCLOCALPLACEMENT($,#43);\n" ++
                "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#44,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.invalid_attribute,
        },
        // Malformed inherited openings (dangling #ref, wrong-type Representation, non-subtraction target).
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,#999999,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.missing_reference,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#3,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
            Detail.invalid_attribute,
        },
        .{
            "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n" ++
                "#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#6);",
            Detail.invalid_attribute,
        },
    };
    inline for (broken_cases) |case| {
        const src = step.document("IFC4X3_ADD2", &.{ base_decls, case[0] });
        var file = try parser.parseBytes(testing.allocator, src, "broken154.ifc");
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(14).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        // Best-effort host must remain completely uncut (12 triangles, never subtracting Reference or PresentationLayerAssignment).
        try testing.expectEqual(@as(usize, 1), groups.len);
        try testing.expectEqual(@as(u32, 12), groups[0].mesh.nt);
        var found = false;
        for (report.details()) |rec| {
            if (rec.reason == geom.diagnostic.Reason.opening_fallback and rec.detail == case[1]) {
                found = true;
                break;
            }
        }
        try testing.expect(found);

        var strict: geom.diagnostic.Report = .{ .mode = .strict };
        try testing.expectError(error.IncompleteGeometry, full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(14).?, .{ .diagnostics = &strict }, true));
    }

    // 2b) Intersecting direct & inherited openings with Body + wrong-type sibling (#22,#3) / (#3,#22):
    //     retain the valid Body cut in best_effort (32 tris) while reporting opening_fallback and failing strict!
    const body_plus_bad_cases = .{
        "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
        "#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
        "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#22,#3));\n#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
        "#40=IFCELEMENTASSEMBLY('A1',$,'Asm',$,$,#7,$,$,$,$);\n#41=IFCRELAGGREGATES('AG',$,$,$,#40,(#14));\n#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#3,#22));\n#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#40,#30);",
    };
    inline for (body_plus_bad_cases) |extra| {
        const src = step.document("IFC4X3_ADD2", &.{ base_decls, extra });
        var file = try parser.parseBytes(testing.allocator, src, "bodybad154.ifc");
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(14).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 1), groups.len);
        try testing.expectEqual(@as(u32, 32), groups[0].mesh.nt);
        var found = false;
        for (report.details()) |rec| {
            if (rec.reason == geom.diagnostic.Reason.opening_fallback and rec.detail == Detail.invalid_attribute) {
                found = true;
                break;
            }
        }
        try testing.expect(found);

        var strict: geom.diagnostic.Report = .{ .mode = .strict };
        try testing.expectError(error.IncompleteGeometry, full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(14).?, .{ .diagnostics = &strict }, true));
    }

    // 3) Direct poly_csg.subtractOpenings with an unfiltered OpeningsIndex:
    //    - skips shapeless openings cleanly,
    //    - flags Body + wrong-type sibling (#22,#3) and (#3,#22) as incomplete with opening_fallback.
    {
        const poly = @import("poly_csg.zig");
        const src = step.document("IFC4X3_ADD2", &.{
            base_decls,
            "#30=IFCEARTHWORKSCUT('C1',$,'Cut',$,$,#7,$,$,.EXCAVATION.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
        });
        var file = try parser.parseBytes(testing.allocator, src, "direct154.ifc");
        defer file.deinit();
        var openings = try geom.openings.buildOpeningsIndex(&file, testing.allocator);
        defer geom.openings.deinitOpeningsIndex(&openings, testing.allocator);
        var mesh: ?geom.MeshType = null;
        var issues: geom.diagnostic.Issues = .{};
        const sub = try poly.subtractOpenings(testing.allocator, &openings, &file, file.byId(14).?, file.byId(11).?, geom.mapping.Mat4.identity(), &mesh, geom.mapping.Mat4.identity(), &issues, null, null);
        if (mesh) |*m| m.deinit();
        try testing.expect(!sub.cut_any);
        try testing.expect(!sub.incomplete);
        try testing.expect(!issues.incomplete());
    }
    inline for (.{ "(#22,#3)", "(#3,#22)" }) |pair| {
        const poly = @import("poly_csg.zig");
        const src = step.document("IFC4X3_ADD2", &.{
            base_decls,
            "#26=IFCPRODUCTDEFINITIONSHAPE($,$," ++ pair ++ ");\n" ++
                "#30=IFCOPENINGELEMENT('O1',$,'Op',$,$,#7,#26,$,.OPENING.);\n#31=IFCRELVOIDSELEMENT('V1',$,$,$,#14,#30);",
        });
        var file = try parser.parseBytes(testing.allocator, src, "directbodybad154.ifc");
        defer file.deinit();
        var openings = try geom.openings.buildOpeningsIndex(&file, testing.allocator);
        defer geom.openings.deinitOpeningsIndex(&openings, testing.allocator);
        var mesh: ?geom.MeshType = null;
        var issues: geom.diagnostic.Issues = .{};
        const sub = try poly.subtractOpenings(testing.allocator, &openings, &file, file.byId(14).?, file.byId(11).?, geom.mapping.Mat4.identity(), &mesh, geom.mapping.Mat4.identity(), &issues, null, null);
        defer if (mesh) |*m| m.deinit();
        try testing.expect(sub.cut_any);
        try testing.expect(sub.incomplete);
        try testing.expect(issues.has(.opening_fallback));
    }
}

fn buildVaultModel339(m: *Model, n: usize) !u32 {
    try m.declare(1e-5);
    const a_neck: f64 = 0.75;
    const slope: f64 = 0.6;
    const pitch: f64 = 1.9;
    const top_z: f64 = 2.6;
    const low_z: f64 = -0.8;
    const h: f64 = @as(f64, @floatFromInt(n)) * pitch / 2.0;

    // Stone block [-h, h] x [-h, h] x [low_z, top_z].
    const sq0 = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9}))", .{ -h, -h });
    const sq1 = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9}))", .{ h, -h });
    const sq2 = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9}))", .{ h, h });
    const sq3 = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9}))", .{ -h, h });
    const block_poly = try m.polyline(&.{ sq0, sq1, sq2, sq3, sq0 });
    const block_prof = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{block_poly});
    const block_pos = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 0, 0, low_z })});
    var stone = try m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#1,{d:.9})", .{ block_prof, block_pos, top_z - low_z });

    // Hyperbolic revolution profile (16 straight pieces from r=4 down to r=0.75).
    const max_acosh = std.math.acosh(4.0 / a_neck);
    var ring: [21]u32 = undefined;
    var count: usize = 0;
    const neck_4 = 1.5 - slope * @sqrt(@max(0.0, 16.0 - a_neck * a_neck));
    ring[count] = try m.add("IFCCARTESIANPOINT((0.,{d:.9}))", .{neck_4});
    count += 1;
    var k: usize = 16;
    while (true) : (k -= 1) {
        const r = a_neck * std.math.cosh(max_acosh * @as(f64, @floatFromInt(k)) / 16.0);
        const z = 1.5 - slope * @sqrt(@max(0.0, r * r - a_neck * a_neck));
        ring[count] = try m.add("IFCCARTESIANPOINT(({d:.9},{d:.9}))", .{ r, z });
        count += 1;
        if (k == 0) break;
    }
    ring[count] = try m.add("IFCCARTESIANPOINT(({d:.9},4.))", .{a_neck});
    count += 1;
    ring[count] = try m.add("IFCCARTESIANPOINT((0.,4.))", .{});
    count += 1;
    ring[count] = ring[0];
    count += 1;
    const outline = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{try m.polyline(ring[0..count])});
    const rev_axis = try m.add("IFCAXIS1PLACEMENT(#{d},#{d})", .{
        try m.point(.{ 0, 0, 0 }),
        try m.add("IFCDIRECTION((0.,1.,0.))", .{}),
    });
    const axis_z = try m.add("IFCDIRECTION((0.,-1.,0.))", .{});
    const axis_x = try m.add("IFCDIRECTION((1.,0.,0.))", .{});
    const nf: f64 = @floatFromInt(n);
    for (0..n * n) |i| {
        const ix: f64 = @floatFromInt(i % n);
        const iy: f64 = @floatFromInt(i / n);
        const at = try m.add("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{
            try m.point(.{ pitch * (ix - (nf - 1.0) / 2.0), pitch * (iy - (nf - 1.0) / 2.0), 0 }),
            axis_z,
            axis_x,
        });
        const opening = try m.add("IFCREVOLVEDAREASOLID(#{d},#{d},#{d},{d:.12})", .{ outline, at, rev_axis, 2.0 * std.math.pi });
        stone = try m.boolean(.subtract, stone, opening);
    }
    return try m.wall(stone, &.{});
}

test "many revolved vault openings stay exact without resource_limit (#339)" {
    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };
    const cases = [_]struct { n: usize, expected_vol: f64 }{
        .{ .n = 1, .expected_vol = 2.628 },
        .{ .n = 2, .expected_vol = 10.513 },
        .{ .n = 4, .expected_vol = 42.050 },
    };
    for (cases) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const host = try buildVaultModel339(&m, case.n);
        const be = try prepareWithCurveQualityOpts(&m, host, quality, .best_effort, true);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, null), be.reason);
        try testing.expectEqual(@as(?Detail, null), be.detail);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, be.outcome);
        try testing.expectEqual(@as(f32, 0), be.chord_error_metres);
        // 16 straight hyperbola pieces lie ~0.08% inside the exact curve.
        try testing.expectApproxEqRel(case.expected_vol, be.volume, 2e-3);

        const res = try prepareWithCurveQualityOpts(&m, host, quality, .strict, true);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, null), res.reason);
        try testing.expectEqual(@as(?Detail, null), res.detail);
        try testing.expectEqual(@as(f32, 0), res.chord_error_metres);
        try testing.expectApproxEqRel(case.expected_vol, res.volume, 2e-3);
    }
}

test "adaptive coarsening records chord_error_metres in diagnostics and JSON (#339)" {
    const poly = @import("poly_csg.zig");
    const reports = @import("../geometry_report.zig");
    const full = @import("geom.zig");
    // Chord error fits in padding. #278 caches the raw and guarded maxima
    // for planarity and reports only the raw one.
    try testing.expectEqual(@as(usize, 56), @sizeOf(geom.diagnostic.Record));
    try testing.expectEqual(@as(usize, 80), @sizeOf(geom.diagnostic.Issues));

    const quality: @import("curve_quality.zig").Options = .{
        .chord_error_metres = 0.0005,
        .max_angle_radians = 0.35,
        .max_segments = 4096,
    };

    // 1) Natural coarsening on 54 m sphere minus 21.6 m sphere reports chord_error_metres > 0.0005.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const big = try m.add("IFCSPHERE(#3,54.)", .{});
        const pos = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 54, 0, 0 })});
        const small = try m.add("IFCSPHERE(#{d},21.6)", .{pos});
        const cut = try m.boolean(.subtract, big, small);
        const host = try m.wall(cut, &.{});
        const res = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expect(res.chord_error_metres > 0.0005 and std.math.isFinite(res.chord_error_metres));

        // Verify JSON report includes chord_error_metres matching the Zig record.
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.initWithQuality(testing.allocator, &file, 0, quality);
        defer ctx.deinit();
        const owned = try reports.Owned.create(testing.allocator, .best_effort, 4);
        defer owned.destroy();
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &owned.report, .curve_quality = quality }, false)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, try owned.json(), .{});
        defer parsed.deinit();
        const rec = parsed.value.object.get("records").?.array.items[0].object;
        try testing.expectApproxEqRel(@as(f64, res.chord_error_metres), rec.get("chord_error_metres").?.float, 1e-5);
    }

    // 2) Under tight work budgets on a 4-opening vault, heavier coarsening reports a larger chord_error_metres.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const host = try buildVaultModel339(&m, 2);
        defer poly.test_work_budget_override = null;

        poly.test_work_budget_override = 6_000_000;
        const mild = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, mild.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), mild.reason);
        try testing.expect(mild.chord_error_metres > 0.0005);

        poly.test_work_budget_override = 1_500_000;
        const heavy = try prepareWithCurveQualityMode(&m, host, quality, .best_effort);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, heavy.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), heavy.reason);
        try testing.expect(heavy.chord_error_metres > mild.chord_error_metres);

        // Strict mode still rejects coarsening.
        try testing.expectError(error.IncompleteGeometry, prepareWithCurveQualityMode(&m, host, quality, .strict));
    }

    // 3) Mixed-size curved operands (0.02 m / 0.01 m sphere minus 4 m sphere)
    //    under tight max_segments=64: small first operand plateaus at max_angle
    //    while large second operand needs chord progress to clear max_segments.
    for ([_]f64{ 0.02, 0.01 }) |r_small| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const small = try m.add("IFCSPHERE(#3,{d:.6})", .{r_small});
        const pos = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 4.0, 0, 0 })});
        const large = try m.add("IFCSPHERE(#{d},4.)", .{pos});
        const cut = try m.boolean(.subtract, small, large);
        const host = try m.wall(cut, &.{});
        const tight_seg: @import("curve_quality.zig").Options = .{
            .chord_error_metres = 0.0005,
            .max_angle_radians = 0.35,
            .max_segments = 64,
        };
        const res = try prepareWithCurveQualityOpts(&m, host, tight_seg, .best_effort, true);
        try testing.expectEqual(geom.diagnostic.Outcome.partial, res.outcome);
        try testing.expectEqual(@as(?geom.diagnostic.Reason, .resource_limit), res.reason);
        try testing.expectEqual(@as(?Detail, .resource_limit), res.detail);
        try testing.expect(res.triangles > 0);
        try testing.expect(res.chord_error_metres > 0.0005 and std.math.isFinite(res.chord_error_metres));
        // The coarsened inscribed 4 m sphere removes part of the small sphere
        // (up to its chord_error_metres inset), leaving a valid positive solid.
        const full_small = (4.0 / 3.0) * std.math.pi * r_small * r_small * r_small;
        try testing.expect(res.volume > 0.3 * full_small and res.volume <= 1.01 * full_small);
    }
}

test "IfcTriangulatedFaceSet opening with omitted Closed cuts when watertight and refuses open sheets" {
    const full = @import("geom.zig");
    // 1) Watertight TFS opening with Closed=$ cuts exact volume in strict mode.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const wall = try m.box(.{ 0, 0, 0 }, .{ 4, 0.2, 3 });
        const pts = try m.add("IFCCARTESIANPOINTLIST3D(((1.,-0.5,1.),(2.,-0.5,1.),(2.,0.7,1.),(1.,0.7,1.),(1.,-0.5,2.),(2.,-0.5,2.),(2.,0.7,2.),(1.,0.7,2.)))", .{});
        const cutter = try m.add("IFCTRIANGULATEDFACESET(#{d},$,$,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$)", .{pts});
        const host = try m.wall(wall, &.{cutter});
        const res = try m.prepare(host, .strict);
        try testing.expectEqual(@as(?Detail, null), res.detail);
        try testing.expectApproxEqAbs(@as(f64, 4.0 * 0.2 * 3.0 - 1.0 * 0.2 * 1.0), res.volume, 1e-5);
    }
    // 2) Disjoint watertight TFS opening with Closed=$ reports opening_no_intersection.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const wall = try m.box(.{ 0, 0, 0 }, .{ 4, 0.2, 3 });
        const pts = try m.add("IFCCARTESIANPOINTLIST3D(((10.,-0.5,1.),(11.,-0.5,1.),(11.,0.7,1.),(10.,0.7,1.),(10.,-0.5,2.),(11.,-0.5,2.),(11.,0.7,2.),(10.,0.7,2.)))", .{});
        const cutter = try m.add("IFCTRIANGULATEDFACESET(#{d},$,$,((4,3,2),(4,2,1),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$)", .{pts});
        const host = try m.wall(wall, &.{cutter});
        const res = try m.prepare(host, .best_effort);
        try testing.expectEqual(@as(?Detail, .opening_no_intersection), res.detail);
        try testing.expectApproxEqAbs(@as(f64, 4.0 * 0.2 * 3.0), res.volume, 1e-5);
    }
    // 3) Open single-triangle TFS opening with Closed=$ still reports unsupported_opening
    //    when intersecting and opening_no_intersection when disjoint.
    for ([_]bool{ false, true }) |disjoint| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const wall = try m.box(.{ 0, 0, 0 }, .{ 4, 0.2, 3 });
        const pts = if (disjoint)
            try m.add("IFCCARTESIANPOINTLIST3D(((10.,0.,1.),(11.,0.,1.),(10.,0.,2.)))", .{})
        else
            try m.add("IFCCARTESIANPOINTLIST3D(((1.,0.1,1.),(2.,0.1,1.),(1.,0.1,2.)))", .{});
        const sheet = try m.add("IFCTRIANGULATEDFACESET(#{d},$,$,((1,2,3)),$)", .{pts});
        const host = try m.wall(wall, &.{sheet});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 1), report.details().len);
        try testing.expectEqual(if (disjoint) Detail.opening_no_intersection else Detail.unsupported_opening, report.details()[0].detail);
    }
}

test "faceted host with zero-thickness coplanar flap cuts openings while inverted pinch host stays unsupported" {
    const full = @import("geom.zig");
    // 1) Box [0.4, 3.2] x [0, 0.1] x [0, 4] with a zero-thickness back-to-back coplanar
    //    flap on z = 4 extending across [0, 0.4] (Revit/Archicad wall overhang pattern).
    for ([_]bool{ false, true }) |disjoint| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        const pts = try m.add(
            "IFCCARTESIANPOINTLIST3D((" ++
                "(0.4,0.1,0.),(3.2,0.1,0.),(3.2,0.,0.),(0.4,0.,0.)," ++
                "(0.,0.1,4.),(0.4,0.1,4.),(0.4,0.,4.),(0.,0.,4.)," ++
                "(3.2,0.1,4.),(3.2,0.,4.)))",
            .{},
        );
        const f0 = try m.add("IFCINDEXEDPOLYGONALFACE((1,2,3,4))", .{});
        const f1 = try m.add("IFCINDEXEDPOLYGONALFACE((5,6,7,8))", .{});
        const f2 = try m.add("IFCINDEXEDPOLYGONALFACE((9,6,5,8,7,10))", .{});
        const f3 = try m.add("IFCINDEXEDPOLYGONALFACE((1,6,9,2))", .{});
        const f4 = try m.add("IFCINDEXEDPOLYGONALFACE((6,1,4,7))", .{});
        const f5 = try m.add("IFCINDEXEDPOLYGONALFACE((4,3,10,7))", .{});
        const f6 = try m.add("IFCINDEXEDPOLYGONALFACE((2,9,10,3))", .{});
        const pfs = try m.add("IFCPOLYGONALFACESET(#{d},.T.,(#{d},#{d},#{d},#{d},#{d},#{d},#{d}),$)", .{ pts, f0, f1, f2, f3, f4, f5, f6 });
        const cutter = if (disjoint)
            try m.box(.{ 10, -0.5, 1 }, .{ 11, 0.5, 3 })
        else
            try m.box(.{ 1.0, -0.5, 1.0 }, .{ 2.0, 0.5, 3.0 });
        const host = try m.wall(pfs, &.{cutter});
        if (!disjoint) {
            const res = try m.prepare(host, .strict);
            try testing.expectEqual(@as(?Detail, null), res.detail);
            try testing.expectApproxEqAbs(@as(f64, 2.8 * 0.1 * 4.0 - 1.0 * 0.1 * 2.0), res.volume, 1e-5);
        } else {
            const res = try m.prepare(host, .best_effort);
            try testing.expectEqual(@as(?Detail, .opening_no_intersection), res.detail);
            try testing.expectApproxEqAbs(@as(f64, 2.8 * 0.1 * 4.0), res.volume, 1e-5);
        }
    }

    // 2) Host with two boxes meeting along a pinch edge where one box is inside-out
    //    (negative winding) must still be refused with unsupported_opening.
    {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        try m.declare(1e-5);
        // Box A: [1, 3] x [0, 0.2] x [0, 2] (outward); Box B: [0, 1] x [0, 0.2] x [2, 3] (inside-out)
        // sharing pinch edge (1, 0, 2)-(1, 0.2, 2) via merged crossing faces on z=2 and x=1.
        const pts = try m.add(
            "IFCCARTESIANPOINTLIST3D((" ++
                "(1.,0.,0.),(3.,0.,0.),(3.,0.2,0.),(1.,0.2,0.)," ++
                "(1.,0.,2.),(3.,0.,2.),(3.,0.2,2.),(1.,0.2,2.)," ++
                "(0.,0.,2.),(0.,0.2,2.),(0.,0.,3.),(0.,0.2,3.),(1.,0.,3.),(1.,0.2,3.)))",
            .{},
        );
        const f0 = try m.add("IFCINDEXEDPOLYGONALFACE((1,4,3,2))", .{});
        const f1 = try m.add("IFCINDEXEDPOLYGONALFACE((2,3,7,6))", .{});
        const f2 = try m.add("IFCINDEXEDPOLYGONALFACE((1,2,6,5))", .{});
        const f3 = try m.add("IFCINDEXEDPOLYGONALFACE((3,4,8,7))", .{});
        const f4 = try m.add("IFCINDEXEDPOLYGONALFACE((5,6,7,8,10,9))", .{});
        const f5 = try m.add("IFCINDEXEDPOLYGONALFACE((1,5,13,14,8,4))", .{});
        const f6 = try m.add("IFCINDEXEDPOLYGONALFACE((11,9,10,12))", .{});
        const f7 = try m.add("IFCINDEXEDPOLYGONALFACE((13,11,12,14))", .{});
        const f8 = try m.add("IFCINDEXEDPOLYGONALFACE((5,9,11,13))", .{});
        const f9 = try m.add("IFCINDEXEDPOLYGONALFACE((8,14,12,10))", .{});
        const pfs = try m.add("IFCPOLYGONALFACESET(#{d},.T.,(#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d},#{d}),$)", .{ pts, f0, f1, f2, f3, f4, f5, f6, f7, f8, f9 });
        const cutter = try m.box(.{ 1.5, -0.5, 0.5 }, .{ 2.5, 0.5, 1.5 });
        const host = try m.wall(pfs, &.{cutter});
        var file = try m.parse();
        defer file.deinit();
        var ctx = try full.PreparationContext.init(testing.allocator, &file);
        defer ctx.deinit();
        var records: [8]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = .best_effort, .capture_details = true, .records = &records };
        const groups = (try full.walkElementGrouped(&ctx, &file, testing.allocator, file.byId(host).?, .{ .diagnostics = &report }, true)) orelse return error.TestUnexpectedResult;
        defer {
            for (groups) |*g| g.mesh.deinit();
            testing.allocator.free(groups);
        }
        try testing.expectEqual(@as(usize, 1), report.details().len);
        try testing.expectEqual(Detail.unsupported_opening, report.details()[0].detail);
    }
}

test {
    _ = @import("repair_boolean.zig");
}
