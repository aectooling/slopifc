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

    // A thin roof over a pocket: 50 micrometres near the origin, and little more
    // than a step of f32 at a height of one and of ten kilometres. Only one that
    // no mesh there could hold is left out.
    for ([_]struct { f64, f64, usize }{ .{ 0, 5e-5, 28 }, .{ 1000, 6.5e-5, 28 }, .{ 10_000, 1e-3, 28 }, .{ 1000, 2e-5, 32 } }) |case| {
        const base, const roof, const triangles = case;
        var cap = try Model.init(testing.allocator);
        defer cap.text.deinit();
        try cap.declare(1e-6);
        const wall = try cap.wall(try cap.boolean(.subtract, try cap.box(.{ -100, -100, base }, .{ 100, 100, base + 2 }), try cap.box(.{ -50, -50, base - 1 }, .{ 50, 50, base + 2 - roof })), &.{});
        // A pocket takes 28 triangles and a hole 32.
        try testing.expectEqual(triangles, (try cap.expect(wall, 200 * 200 * 2 - 100 * 100 * (2 - roof))).triangles);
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
    // One pair of faces that lie on each other.
    const sheet = [_][4]u8{ outward[0], inward[0], outward[1], inward[1] };
    const cases = [_]struct { []const [4]u8, ?Detail }{
        .{ &outward, null },
        .{ &(outward ++ outward), .unsupported_operand },
        .{ &sheet, .unsupported_operand },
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
                continue;
            };
            // The model is large enough to be cancelled in the middle.
            try testing.expect(after > 50);
            result.render_storage.deinit(canceller.allocator());
            return;
        }
    }
}
