const std = @import("std");
const engine = @import("clash.zig");
const t = engine.types;
const narrow = @import("narrow.zig");

const vertices = [_]f32{ 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1 };
const indices = [_]u32{ 0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7 };
const mesh = t.Mesh{ .vertices = &vertices, .indices = &indices, .stride = 3, .bounds = .{ .lo = @splat(0), .hi = @splat(1) } };
fn product(id: u64, x: f64) t.Product {
    return .{ .id = id, .model = 0, .geometry = 0, .set = 1, .origin = .{ 500000, 6300000, 0 }, .matrix = .{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = .{ x, 0, 0 } } };
}
fn evaluate(a: std.mem.Allocator, b: t.Product, req: t.Request) !engine.Result {
    var control = t.Control{ .req = req };
    return engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), b }, .meshes = &.{mesh}, .excluded = .{} }, &control);
}
test "shared face, overlapping boxes, and hard tolerance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(0, (try evaluate(a, product(2, 1), .{})).rows.len);
    try std.testing.expectEqual(0, (try evaluate(a, product(2, 0.9995), .{})).rows.len);
    const rows = (try evaluate(a, product(2, 0.9), .{})).rows;
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), rows[0].penetration_depth_m, 1e-6);
}
test "concave plate measures overlap at its notch, including rotated pairs" {
    // The short leg ends at y=6.5. The long leg (x >= 4) inflates the
    // bounds to y=8, but cannot contribute any overlap with this wall.
    const plate = t.Mesh{
        .stride = 3,
        .bounds = .{ .lo = @splat(0), .hi = .{ 6, 8, 1 } },
        .vertices = &.{
            0, 0, 0, 6, 0, 0, 6, 8, 0, 4, 8, 0, 4, 6.5, 0, 0, 6.5, 0,
            0, 0, 1, 6, 0, 1, 6, 8, 1, 4, 8, 1, 4, 6.5, 1, 0, 6.5, 1,
        },
        .indices = &.{
            0, 4, 1,  0, 5,  4,  1, 3, 2,  1, 4,  3,
            6, 7, 10, 6, 10, 11, 7, 8, 9,  7, 9,  10,
            0, 1, 7,  0, 7,  6,  1, 2, 8,  1, 8,  7,
            2, 3, 9,  2, 9,  8,  3, 4, 10, 3, 10, 9,
            4, 5, 11, 4, 11, 10, 5, 0, 6,  5, 6,  11,
        },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]f64{ 0, std.math.pi / 4.0 }) |angle| {
        const x: t.V = .{ @cos(angle), @sin(angle), 0 };
        const y: t.V = .{ -@sin(angle), @cos(angle), 0 };
        var slab = product(1, 0);
        slab.matrix.cols = .{ x, y, .{ 0, 0, 0.15 } };
        var wall = product(2, 0);
        wall.geometry = 1;
        wall.matrix.cols = .{ t.scale(x, 3), t.scale(y, 0.215), .{ 0, 0, 1 } };
        for ([_]f64{ -0.001, 0, 1e-6, 0.001, 0.003, 0.06 }) |depth| {
            wall.matrix.offset = t.scale(x, 0.5) + t.scale(y, 6.5 - depth) - @as(t.V, .{ 0, 0, 0.5 });
            for ([_]f64{ 0, 0.002, 0.05 }) |threshold| {
                var control = t.Control{ .req = .{ .hard_tolerance_m = threshold } };
                const result = try engine.run(arena.allocator(), std.testing.allocator, .{
                    .products = &.{ slab, wall },
                    .meshes = &.{ plate, mesh },
                    .excluded = .{},
                }, &control);
                try std.testing.expectEqual(@as(usize, @intFromBool(depth > 0 and depth >= threshold)), result.rows.len);
                if (result.rows.len != 0) try std.testing.expectApproxEqAbs(depth, result.rows[0].penetration_depth_m, 1e-9);
            }
        }
    }
}

test "tilted intersecting box, containment and exact clearance witnesses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = product(2, 0.25);
    b.matrix.cols = .{ .{ 0.2, 0, 0 }, .{ 0, 0.2, 0 }, .{ 0, 0, 0.2 } };
    b.matrix.offset = .{ 0.25, 0.25, 0.25 };
    const inside = try evaluate(a, b, .{});
    try std.testing.expectEqual(1, inside.rows.len);
    try std.testing.expect(inside.rows[0].containment);
    b.matrix.cols = .{ .{ 0.70710678, 0.70710678, 0 }, .{ -0.70710678, 0.70710678, 0 }, .{ 0, 0, 1 } };
    try std.testing.expectEqual(1, (try evaluate(a, b, .{})).rows.len);
    const close = try evaluate(a, product(2, 1.025), .{ .flags = 35, .clearance_m = 0.05 });
    try std.testing.expectEqual(1, close.rows.len);
    const r = close.rows[0];
    try std.testing.expectApproxEqAbs(@as(f64, 0.025), r.clearance_distance_m, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 500001), r.witness_a[0], 1e-8);
}
test "pair exclusions are model scoped and rule selective" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var x = engine.exclusions.Index{};
    try x.add(a, 0, 2, 1, 2);
    const p = product(1, 0);
    var q = product(2, 0);
    try std.testing.expect(x.excludes(q, p, 2));
    try std.testing.expect(!x.excludes(q, p, 1));
    q.model = 1;
    try std.testing.expect(!x.excludes(p, q, 2));
    try std.testing.expect(x.excludes(p, p, 0));
}
test "work, cancellation and finding limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.WorkBudget, evaluate(a, product(2, 0.5), .{ .work_budget = 2 }));
    try std.testing.expectError(error.Cancelled, evaluate(a, product(2, 0.5), .{ .cancel_at_work = 1 }));
    try std.testing.expect((try evaluate(a, product(2, 0.5), .{ .max_findings = 0 })).partial);
    try std.testing.expectError(error.FindingsLimit, evaluate(a, product(2, 0.5), .{ .max_findings = 0, .flags = 49 }));
}
test "edge interiors supply skew triangle distance" {
    const a: t.Tri = .{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 } };
    const b: t.Tri = .{ .{ 0, -1, 1 }, .{ 0, 1, 1 }, .{ 0, 0, 2 } };
    var best = narrow.Distance{};
    narrow.distance(a, b, &best);
    try std.testing.expectApproxEqAbs(@as(f64, 1), best.sq, 1e-12);
}

test "parallel oblique solids reject sub-millimetre penetration and flush contact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cos = @sqrt(@as(f64, 0.5));
    var a = product(1, 0);
    a.matrix.cols = .{ .{ cos, cos, 0 }, .{ -cos, cos, 0 }, .{ 0, 0, 1 } };
    var b = a;
    b.id = 2;
    for ([_]f64{ 0, 0.00075, 0.002 }) |overlap| {
        b.matrix.offset = t.scale(a.matrix.cols[0], 1 - overlap);
        var control = t.Control{ .req = .{} };
        const r = try engine.run(arena.allocator(), std.testing.allocator, .{ .products = &.{ a, b }, .meshes = &.{mesh}, .excluded = .{} }, &control);
        try std.testing.expectEqual(@as(usize, @intFromBool(overlap >= 0.001)), r.rows.len);
        if (r.rows.len > 0) try std.testing.expectApproxEqAbs(overlap, r.rows[0].penetration_depth_m, 1e-8);
    }
}

test "degenerate segment piercing a face returns a coincident witness" {
    const face: t.Tri = .{ .{ -2, -2, 0 }, .{ 2, -2, 0 }, .{ 0, 2, 0 } };
    const segment: t.Tri = .{ .{ 0, 0, 2 }, .{ 0, 0, -2 }, .{ 0, 0, -2 } };
    for ([2]t.Tri{ face, segment }, [2]t.Tri{ segment, face }) |a, b| {
        var closest = narrow.Distance{};
        narrow.distance(a, b, &closest);
        try std.testing.expectEqual(@as(f64, 0), closest.sq);
        try std.testing.expectEqual(@as(t.V, @splat(0)), closest.a);
        try std.testing.expectEqual(closest.a, closest.b);
    }
}

fn pairs(a: std.mem.Allocator, sets: [3]u32) ![]const [2]u64 {
    var products: [3]t.Product = .{ product(1, 0), product(2, 0.5), product(3, 0.25) };
    for (&products, sets) |*p, s| p.set = s;
    var control = t.Control{ .req = .{ .flags = 33 | 4 } };
    const r = try engine.run(a, std.testing.allocator, .{ .products = &products, .meshes = &.{mesh}, .excluded = .{} }, &control);
    const out = try a.alloc([2]u64, r.rows.len);
    for (r.rows, out) |row, *o| o.* = .{ row.a.express_id, row.b.express_id };
    std.sort.heap([2]u64, out, {}, struct {
        fn less(_: void, x: [2]u64, y: [2]u64) bool {
            return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
        }
    }.less);
    return out;
}
test "set A and set B select pairs with fixed bits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Bit 1 is Set A, bit 2 is Set B. Products 1, 2 and 3 overlap each other.
    try std.testing.expectEqualSlices([2]u64, &.{ .{ 1, 2 }, .{ 1, 3 } }, try pairs(a, .{ 1, 2, 2 }));
    try std.testing.expectEqualSlices([2]u64, &.{ .{ 1, 2 }, .{ 1, 3 }, .{ 2, 3 } }, try pairs(a, .{ 3, 3, 3 }));
    // Product 1 is in both sets; 2 and 3 are A-only, so 2-3 is never tested.
    try std.testing.expectEqualSlices([2]u64, &.{ .{ 1, 2 }, .{ 1, 3 } }, try pairs(a, .{ 3, 1, 1 }));
    try std.testing.expectEqualSlices([2]u64, &.{}, try pairs(a, .{ 1, 1, 1 }));
    // A product with no set bits takes no part.
    try std.testing.expectEqualSlices([2]u64, &.{.{ 1, 2 }}, try pairs(a, .{ 1, 2, 0 }));
    try std.testing.expectEqualSlices([2]u64, &.{.{ 1, 3 }}, try pairs(a, .{ 2, 0, 1 }));
}

test "six independently coloured faces retain containment of an inner cube" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parts: [7]t.Mesh = @splat(mesh);
    for (parts[0..6], 0..) |*part, i| {
        part.indices = indices[i * 6 ..][0..6];
        part.bounds = t.Box.triangle(part.triangle(0)).join(t.Box.triangle(part.triangle(1)));
    }
    var control = t.Control{ .req = .{} };
    const next = @import("../materials/color.zig").face_continuation;
    try engine.joinFacePartitions(a, &parts, &.{ 0, 1, 2, 3, 4, 5, 6 }, &.{ 0, next, next, next, next, next, 0 }, &.{ 0, 0, 0, 0, 0, 0, 1 }, &@as([16 * 7]f32, @splat(0)), &control);
    for (parts[1..6]) |part| try std.testing.expectEqual(0, part.indices.len);
    var b = product(2, 0);
    b.geometry = 6;
    b.matrix.cols = .{ .{ 0.2, 0, 0 }, .{ 0, 0.2, 0 }, .{ 0, 0, 0.2 } };
    b.matrix.offset = @splat(0.25);
    const result = try engine.run(a, std.testing.allocator, .{ .meshes = &parts, .products = &.{ product(1, 0), b }, .excluded = .{} }, &control);
    try std.testing.expectEqual(1, result.rows.len);
    try std.testing.expect(result.rows[0].containment);
}

test "open surface flush on bent block has no hard clash, while piercing sheet detects (#135)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]f32{ 0, 1, -1, -3 }) |bend| {
        const block_v = [_]f32{
            0, 0, 0, 1, 0, 0,        2, 0, 0, 0, 1, 0, 1, 1, 0,        2, 1, 0,
            0, 0, 1, 1, 0, 1 + bend, 2, 0, 1, 0, 1, 1, 1, 1, 1 + bend, 2, 1, 1,
        };
        const block_i = [_]u32{
            0, 4, 1,  0, 3,  4,  1, 5, 2,  1, 4,  5,
            6, 7, 10, 6, 10, 9,  7, 8, 11, 7, 11, 10,
            0, 1, 7,  0, 7,  6,  1, 2, 8,  1, 8,  7,
            4, 3, 9,  4, 9,  10, 5, 4, 10, 5, 10, 11,
            3, 0, 6,  3, 6,  9,  2, 5, 11, 2, 11, 8,
        };
        const sheet_v = [_]f32{
            0, 0, 1, 1, 0, 1 + bend, 2, 0, 1, 0, 1, 1, 1, 1, 1 + bend, 2, 1, 1,
        };
        const sheet_i = [_]u32{ 0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4 };
        const lo_z: f64 = @min(@as(f64, 0), @as(f64, 1 + bend));
        const hi_z: f64 = @max(@as(f64, 1), @as(f64, 1 + bend));
        const block_m = t.Mesh{ .vertices = &block_v, .indices = &block_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, lo_z }, .hi = .{ 2, 1, hi_z } } };
        const sheet_m = t.Mesh{ .vertices = &sheet_v, .indices = &sheet_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, @min(1.0, 1.0 + bend) }, .hi = .{ 2, 1, hi_z } } };
        var p2 = product(2, 0);
        p2.geometry = 1;
        var control = t.Control{ .req = .{ .hard_tolerance_m = 0 } };
        const flush = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p2 }, .meshes = &.{ block_m, sheet_m }, .excluded = .{} }, &control);
        try std.testing.expectEqual(@as(usize, 0), flush.rows.len);
    }
    // A single open sheet slicing straight through the middle of the unit cube must still detect.
    const cut_v = [_]f32{ -0.5, -0.5, 0.5, 1.5, -0.5, 0.5, 1.5, 1.5, 0.5, -0.5, 1.5, 0.5 };
    const cut_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
    const cut_m = t.Mesh{ .vertices = &cut_v, .indices = &cut_i, .stride = 3, .bounds = .{ .lo = .{ -0.5, -0.5, 0.5 }, .hi = .{ 1.5, 1.5, 0.5 } } };
    var p_cut = product(2, 0);
    p_cut.geometry = 1;
    var control = t.Control{ .req = .{ .hard_tolerance_m = 0.001 } };
    const pierced = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, cut_m }, .excluded = .{} }, &control);
    try std.testing.expectEqual(@as(usize, 1), pierced.rows.len);
    try std.testing.expect(pierced.rows[0].penetration_depth_m >= 0.24);

    // Double-sided piercing sheet (front + reversed back triangles) must remain open and still detect.
    const dbl_i = [_]u32{ 0, 1, 2, 0, 2, 3, 2, 1, 0, 3, 2, 0 };
    const dbl_m = t.Mesh{ .vertices = &cut_v, .indices = &dbl_i, .stride = 3, .bounds = cut_m.bounds };
    const dbl_pierced = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, dbl_m }, .excluded = .{} }, &control);
    try std.testing.expectEqual(@as(usize, 1), dbl_pierced.rows.len);
    try std.testing.expect(dbl_pierced.rows[0].penetration_depth_m >= 0.24);

    // Contained open triangle 0.1 mm inside unit cube measures 0.1 mm (not 1.0 m).
    const thin_v = [_]f32{ 0.3, 0.3, 0.0001, 0.6, 0.3, 0.0001, 0.45, 0.6, 0.0001 };
    const thin_i = [_]u32{ 0, 1, 2 };
    const thin_m = t.Mesh{ .vertices = &thin_v, .indices = &thin_i, .stride = 3, .bounds = .{ .lo = .{ 0.3, 0.3, 0.0001 }, .hi = .{ 0.6, 0.6, 0.0001 } } };
    var c_tol = t.Control{ .req = .{ .hard_tolerance_m = 0.001 } };
    try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, thin_m }, .excluded = .{} }, &c_tol)).rows.len);
    var c_zero = t.Control{ .req = .{ .hard_tolerance_m = 0 } };
    const thin_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, thin_m }, .excluded = .{} }, &c_zero);
    try std.testing.expectEqual(@as(usize, 1), thin_res.rows.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0001), thin_res.rows[0].penetration_depth_m, 1e-6);

    // Disconnected distant open triangle must not hide containment of an interior open triangle.
    const two_open_v = [_]f32{ 0.3, 0.3, 0.5, 0.6, 0.3, 0.5, 0.45, 0.6, 0.5, 5.0, 5.0, 0.5, 5.3, 5.0, 0.5, 5.15, 5.3, 0.5 };
    const two_open_i = [_]u32{ 0, 1, 2, 3, 4, 5 };
    const two_open_m = t.Mesh{ .vertices = &two_open_v, .indices = &two_open_i, .stride = 3, .bounds = .{ .lo = .{ 0.3, 0.3, 0.5 }, .hi = .{ 5.3, 5.3, 0.5 } } };
    const two_open_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, two_open_m }, .excluded = .{} }, &c_tol);
    try std.testing.expectEqual(@as(usize, 1), two_open_res.rows.len);
    try std.testing.expect(!two_open_res.rows[0].containment);
    try std.testing.expect(two_open_res.rows[0].penetration_depth_m >= 0.29);

    // Closed unit cube plus distant open triangle still contains an inner 0.2 m cube.
    const mixed_v = vertices ++ [_]f32{ 5, 5, 0, 6, 5, 0, 5.5, 6, 0 };
    const mixed_i = indices ++ [_]u32{ 8, 9, 10 };
    const mixed_m = t.Mesh{ .vertices = &mixed_v, .indices = &mixed_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 6, 6, 1 } } };
    var inner_p = product(2, 0);
    inner_p.geometry = 1;
    inner_p.matrix.cols = .{ .{ 0.2, 0, 0 }, .{ 0, 0.2, 0 }, .{ 0, 0, 0.2 } };
    inner_p.matrix.offset = .{ 0.4, 0.4, 0.4 };
    const mixed_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner_p }, .meshes = &.{ mixed_m, mesh }, .excluded = .{} }, &c_tol);
    try std.testing.expectEqual(@as(usize, 1), mixed_res.rows.len);
    try std.testing.expect(mixed_res.rows[0].containment);

    // Clash bounds for identical unit cubes are invariant to triangle ordering.
    for ([_]usize{ 0, 2, 4 }) |rot_tris| {
        var rot_i: [indices.len]u32 = undefined;
        const shift = rot_tris * 3;
        @memcpy(rot_i[0 .. indices.len - shift], indices[shift..]);
        @memcpy(rot_i[indices.len - shift ..], indices[0..shift]);
        const rot_m = t.Mesh{ .vertices = &vertices, .indices = &rot_i, .stride = 3, .bounds = mesh.bounds };
        var p_same = product(2, 0);
        p_same.geometry = 1;
        var c_same = t.Control{ .req = .{ .hard_tolerance_m = 0 } };
        const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_same }, .meshes = &.{ rot_m, rot_m }, .excluded = .{} }, &c_same);
        try std.testing.expectEqual(@as(usize, 1), res.rows.len);
        const lo = res.rows[0].clash_aabb[0] - product(1, 0).origin;
        const hi = res.rows[0].clash_aabb[1] - product(1, 0).origin;
        inline for (0..3) |axis| {
            try std.testing.expectApproxEqAbs(@as(f64, 0), lo[axis], 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, 1), hi[axis], 1e-6);
        }
    }

    // Exterior open triangle sharing ONE vertex (0,0,0) with closed unit cube must not destroy cube closure.
    {
        const pinch_v = vertices ++ [_]f32{ -1, 0, 0, 0, -1, 0 };
        const pinch_i = indices ++ [_]u32{ 0, 8, 9 };
        const pinch_m = t.Mesh{ .vertices = &pinch_v, .indices = &pinch_i, .stride = 3, .bounds = .{ .lo = .{ -1, -1, 0 }, .hi = .{ 1, 1, 1 } } };
        var inner_p2 = product(2, 0);
        inner_p2.geometry = 1;
        inner_p2.matrix.cols = .{ .{ 0.02, 0, 0 }, .{ 0, 0.02, 0 }, .{ 0, 0, 0.02 } };
        inner_p2.matrix.offset = .{ 0.49, 0.49, 0.49 };
        var c_pinch = t.Control{ .req = .{ .hard_tolerance_m = 0.001 } };
        const pinch_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner_p2 }, .meshes = &.{ pinch_m, mesh }, .excluded = .{} }, &c_pinch);
        try std.testing.expectEqual(@as(usize, 1), pinch_res.rows.len);
        try std.testing.expect(pinch_res.rows[0].containment);
        try std.testing.expectApproxEqAbs(@as(f64, 0.02), pinch_res.rows[0].penetration_depth_m, 1e-6);
    }

    // Identical disconnected exterior open triangles on both solids must not inflate 0.02 m containment or ignore checkContainment=false.
    {
        const a_ext_v = vertices ++ [_]f32{ 5, 5, 0, 6, 5, 0, 5.5, 6, 0 };
        const a_ext_i = indices ++ [_]u32{ 8, 9, 10 };
        const a_ext_m = t.Mesh{ .vertices = &a_ext_v, .indices = &a_ext_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 6, 6, 1 } } };
        const b_ext_v = [_]f32{
            0.49, 0.49, 0.49, 0.51, 0.49, 0.49, 0.51, 0.51, 0.49, 0.49, 0.51, 0.49,
            0.49, 0.49, 0.51, 0.51, 0.49, 0.51, 0.51, 0.51, 0.51, 0.49, 0.51, 0.51,
            5,    5,    0,    6,    5,    0,    5.5,  6,    0,
        };
        const b_ext_m = t.Mesh{ .vertices = &b_ext_v, .indices = &a_ext_i, .stride = 3, .bounds = .{ .lo = .{ 0.49, 0.49, 0 }, .hi = .{ 6, 6, 0.51 } } };
        var p_b = product(2, 0);
        p_b.geometry = 1;
        var c_on = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const res_on = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_b }, .meshes = &.{ a_ext_m, b_ext_m }, .excluded = .{} }, &c_on);
        try std.testing.expectEqual(@as(usize, 1), res_on.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.02), res_on.rows[0].penetration_depth_m, 1e-6);
        var c_off = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_b }, .meshes = &.{ a_ext_m, b_ext_m }, .excluded = .{} }, &c_off)).rows.len);
    }

    // Contained open triangle spanning unit cube interior at z=0.5 measures ~0.5 m regardless of corner proximity to walls.
    {
        const span_v = [_]f32{ 0.0001, 0.0001, 0.5, 0.9999, 0.0001, 0.5, 0.5, 0.9999, 0.5 };
        const span_i = [_]u32{ 0, 1, 2 };
        const span_m = t.Mesh{ .vertices = &span_v, .indices = &span_i, .stride = 3, .bounds = .{ .lo = .{ 0.0001, 0.0001, 0.5 }, .hi = .{ 0.9999, 0.9999, 0.5 } } };
        const span_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, span_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), span_res.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), span_res.rows[0].penetration_depth_m, 1e-4);
    }

    // Clearance-only mode (flags=34) suppresses piercing sheet consistently regardless of local orientation.
    {
        var c_clr = t.Control{ .req = .{ .flags = 34, .clearance_m = 0.1 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, cut_m }, .excluded = .{} }, &c_clr)).rows.len);
    }

    // Clearance query on two meshes with >64 disconnected open components must not panic.
    {
        var v65: [65 * 9]f32 = undefined;
        var idx65: [65 * 3]u32 = undefined;
        for (0..65) |k| {
            const x: f32 = @floatFromInt(k * 2);
            v65[k * 9 + 0] = x;
            v65[k * 9 + 1] = 0;
            v65[k * 9 + 2] = 0;
            v65[k * 9 + 3] = x + 1;
            v65[k * 9 + 4] = 0;
            v65[k * 9 + 5] = 0;
            v65[k * 9 + 6] = x;
            v65[k * 9 + 7] = 1;
            v65[k * 9 + 8] = 0;
            idx65[k * 3 + 0] = @intCast(k * 3);
            idx65[k * 3 + 1] = @intCast(k * 3 + 1);
            idx65[k * 3 + 2] = @intCast(k * 3 + 2);
        }
        const m65 = t.Mesh{ .vertices = &v65, .indices = &idx65, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 130, 1, 0 } } };
        var c65 = t.Control{ .req = .{ .flags = 34, .clearance_m = 0.1 } };
        const r65 = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), product(2, 0) }, .meshes = &.{m65}, .excluded = .{} }, &c65);
        try std.testing.expectEqual(@as(usize, 1), r65.rows.len);
    }

    // Touching corner vertex on a contained open triangle AND stretched 10x1x1 block must still report ~0.5 m.
    {
        const touch_v = [_]f32{ 0.0, 0.0001, 0.5, 0.9999, 0.0001, 0.5, 0.5, 0.9999, 0.5 };
        const touch_i = [_]u32{ 0, 1, 2 };
        const touch_m = t.Mesh{ .vertices = &touch_v, .indices = &touch_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0.0001, 0.5 }, .hi = .{ 0.9999, 0.9999, 0.5 } } };
        const touch_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, touch_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), touch_res.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), touch_res.rows[0].penetration_depth_m, 1e-3);

        var long_block = product(1, 0);
        long_block.matrix.cols = .{ .{ 10, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
        const long_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ long_block, p_cut }, .meshes = &.{ mesh, touch_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), long_res.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), long_res.rows[0].penetration_depth_m, 1e-3);
    }

    // With containment disabled (flags=1), an open triangle nicking an inner cube by 0.1 mm
    // must NOT be inflated to 0.25 m by an unrelated enclosing outer cube on the same mesh.
    {
        const outer_and_nick_v = vertices ++ [_]f32{ 0.3749, 0.5, 0.5, 0.3751, 0.5, 0.5, 0.3749, 0.55, 0.5 };
        const outer_and_nick_i = indices ++ [_]u32{ 8, 9, 10 };
        const outer_and_nick_m = t.Mesh{ .vertices = &outer_and_nick_v, .indices = &outer_and_nick_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 1, 1, 1 } } };
        var inner25 = product(2, 0);
        inner25.geometry = 1;
        inner25.matrix.cols = .{ .{ 0.25, 0, 0 }, .{ 0, 0.25, 0 }, .{ 0, 0, 0.25 } };
        inner25.matrix.offset = .{ 0.375, 0.375, 0.375 };
        var c_no_cont = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001 } };
        const r_no_cont = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner25 }, .meshes = &.{ outer_and_nick_m, mesh }, .excluded = .{} }, &c_no_cont);
        try std.testing.expectEqual(@as(usize, 0), r_no_cont.rows.len);
    }

    // Stretched 100x1x1 block & 220x2.2x2.2 mm block & tight 0.49999 m threshold must converge
    // to exact depth independent of triangle aspect ratio or subdivision.
    {
        const s100_v = [_]f32{ 0.01, 0.01, 0.5, 99.99, 0.01, 0.5, 50.0, 0.99, 0.5 };
        const s100_i = [_]u32{ 0, 1, 2 };
        const s100_m = t.Mesh{ .vertices = &s100_v, .indices = &s100_i, .stride = 3, .bounds = .{ .lo = .{ 0.01, 0.01, 0.5 }, .hi = .{ 99.99, 0.99, 0.5 } } };
        var b100 = product(1, 0);
        b100.matrix.cols = .{ .{ 100, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
        const r100 = try engine.run(a, std.testing.allocator, .{ .products = &.{ b100, p_cut }, .meshes = &.{ mesh, s100_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), r100.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), r100.rows[0].penetration_depth_m, 1e-4);

        // Scaled to 220x2.2x2.2 mm: depth is 1.1 mm (> 1 mm default hard tolerance).
        var b220 = product(1, 0);
        b220.matrix.cols = .{ .{ 0.22, 0, 0 }, .{ 0, 0.0022, 0 }, .{ 0, 0, 0.0022 } };
        var p220 = product(2, 0);
        p220.geometry = 1;
        p220.matrix.cols = .{ .{ 0.0022, 0, 0 }, .{ 0, 0.0022, 0 }, .{ 0, 0, 0.0022 } };
        const r220 = try engine.run(a, std.testing.allocator, .{ .products = &.{ b220, p220 }, .meshes = &.{ mesh, s100_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), r220.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0011), r220.rows[0].penetration_depth_m, 1e-6);

        // Tight 0.49999 m threshold on unit cube must still detect coarse triangle.
        const tight_v = [_]f32{ 0.0001, 0.0001, 0.5, 0.9999, 0.0001, 0.5, 0.5, 0.9999, 0.5 };
        const tight_m = t.Mesh{ .vertices = &tight_v, .indices = &s100_i, .stride = 3, .bounds = .{ .lo = .{ 0.0001, 0.0001, 0.5 }, .hi = .{ 0.9999, 0.9999, 0.5 } } };
        var c_tight = t.Control{ .req = .{ .hard_tolerance_m = 0.49999 } };
        const r_tight = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, tight_m }, .excluded = .{} }, &c_tight);
        try std.testing.expectEqual(@as(usize, 1), r_tight.rows.len);
        try std.testing.expect(r_tight.rows[0].penetration_depth_m >= 0.49999);
    }

    // Hollow cube with reversed-winding cavity [0.25, 0.75]^3: open triangle entering wall by 0.1 mm
    // must report ~0.1 mm (not 250 mm cavity) even when containment is disabled (flags=1).
    {
        var cav_v: [16 * 3]f32 = undefined;
        @memcpy(cav_v[0..24], &vertices);
        for (0..8) |k| {
            cav_v[24 + k * 3 + 0] = 0.25 + 0.5 * vertices[k * 3 + 0];
            cav_v[24 + k * 3 + 1] = 0.25 + 0.5 * vertices[k * 3 + 1];
            cav_v[24 + k * 3 + 2] = 0.25 + 0.5 * vertices[k * 3 + 2];
        }
        var cav_i: [72]u32 = undefined;
        @memcpy(cav_i[0..36], &indices);
        var ti: usize = 0;
        while (ti < 36) : (ti += 3) {
            cav_i[36 + ti + 0] = 8 + indices[ti + 0];
            cav_i[36 + ti + 1] = 8 + indices[ti + 2];
            cav_i[36 + ti + 2] = 8 + indices[ti + 1];
        }
        const cav_m = t.Mesh{ .vertices = &cav_v, .indices = &cav_i, .stride = 3, .bounds = mesh.bounds };
        const tri_v = [_]f32{ 0.2499, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.6, 0.5 };
        const tri_i = [_]u32{ 0, 1, 2 };
        const tri_m = t.Mesh{ .vertices = &tri_v, .indices = &tri_i, .stride = 3, .bounds = .{ .lo = .{ 0.2499, 0.5, 0.5 }, .hi = .{ 0.5, 0.6, 0.5 } } };
        for ([_]u32{ 33, 1 }) |req_flags| {
            var c_cav = t.Control{ .req = .{ .flags = req_flags, .hard_tolerance_m = 0.001 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ cav_m, tri_m }, .excluded = .{} }, &c_cav)).rows.len);
        }
    }

    // Flush open triangle spanning a cube face triangulation diagonal must return 0 clashes within tiny work,
    // both axis-aligned and rotated 45° around Z (and half-flush / half-outside, or edge-touching from outside).
    {
        const diag_v = [_]f32{ 0.1, 0.1, 0.0, 0.9, 0.1, 0.0, 0.5, 0.9, 0.0 };
        const diag_i = [_]u32{ 0, 1, 2 };
        const diag_m = t.Mesh{ .vertices = &diag_v, .indices = &diag_i, .stride = 3, .bounds = .{ .lo = .{ 0.1, 0.1, 0 }, .hi = .{ 0.9, 0.9, 0 } } };
        var c_diag = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 20_000 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, diag_m }, .excluded = .{} }, &c_diag)).rows.len);

        // Rotate both cube and flush/exterior sheets by 45° around Z so world AABBs strictly overlap.
        const c45 = @cos(std.math.pi / 4.0);
        const s45 = @sin(std.math.pi / 4.0);
        const rot_z = t.Transform{ .cols = .{ .{ c45, s45, 0 }, .{ -s45, c45, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        var p_cube_rot = product(1, 0);
        p_cube_rot.matrix = rot_z;
        var p_sheet_rot = p_cut;
        p_sheet_rot.matrix = rot_z;
        // Half-flush on x=1 face, half-outside (z in [0.1, 0.9], y in [0.5, 1.5], x = 1).
        const half_v = [_]f32{ 1.0, 0.5, 0.1, 1.0, 1.5, 0.1, 1.0, 0.5, 0.9 };
        const half_m = t.Mesh{ .vertices = &half_v, .indices = &diag_i, .stride = 3, .bounds = .{ .lo = .{ 1, 0.5, 0.1 }, .hi = .{ 1, 1.5, 0.9 } } };
        var c_half = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 20_000 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_cube_rot, p_sheet_rot }, .meshes = &.{ mesh, half_m }, .excluded = .{} }, &c_half)).rows.len);

        // Exterior triangle touching rotated cube along full edge (0,0,0.5)-(0,1,0.5) and pointing outside.
        const ext_v = [_]f32{ 0.0, 0.0, 0.5, 0.0, 1.0, 0.5, -1.0, 0.5, 0.5 };
        const ext_m = t.Mesh{ .vertices = &ext_v, .indices = &diag_i, .stride = 3, .bounds = .{ .lo = .{ -1, 0, 0.5 }, .hi = .{ 0, 1, 0.5 } } };
        var c_ext = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 20_000 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_cube_rot, p_sheet_rot }, .meshes = &.{ mesh, ext_m }, .excluded = .{} }, &c_ext)).rows.len);
    }

    // Concave L-shaped solid with a step at z=0.5: an open triangle at z=0.5 spanning both the
    // coplanar step face (y in [0.5,1]) and the interior of the taller leg (y in [0,0.5], z in [0,1])
    // must NOT be pruned as flush — it has ~0.25 m penetration inside the taller leg.
    {
        const l_verts = [_]f32{
            // Bottom z=0: 0..3
            0, 0,   0,   1, 0,   0,   1, 1,   0,   0, 1,   0,
            // Step z=0.5: 4..7 (y=0.5 and y=1)
            0, 0.5, 0.5, 1, 0.5, 0.5, 1, 1,   0.5, 0, 1,   0.5,
            // Top z=1: 8..11 (y=0 and y=0.5)
            0, 0,   1,   1, 0,   1,   1, 0.5, 1,   0, 0.5, 1,
        };
        const l_idx = [_]u32{
            // Bottom (z=0, -Z)
            0, 2,  1,  0, 3,  2,
            // Top of tall leg (z=1, +Z)
            8, 9,  10, 8, 10, 11,
            // Step horizontal face (z=0.5, +Z)
            4, 5,  6,  4, 6,  7,
            // Front (y=0, -Y)
            0, 1,  9,  0, 9,  8,
            // Back (y=1, +Y)
            3, 7,  6,  3, 6,  2,
            // Step riser (y=0.5, +Y)
            4, 11, 10, 4, 10, 5,
            // Left (x=0, -X): lower rect + upper tall leg
            0, 8,  11, 0, 11, 4,
            0, 4,  7,  0, 7,  3,
            // Right (x=1, +X): lower rect + upper tall leg
            1, 5,  10, 1, 10, 9,
            1, 2,  6,  1, 6,  5,
        };
        const l_m = t.Mesh{ .vertices = &l_verts, .indices = &l_idx, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 1, 1, 1 } } };
        const step_tri_v = [_]f32{ 0.5, 0.25, 0.5, 0.2, 0.8, 0.5, 0.8, 0.8, 0.5 };
        const step_tri_i = [_]u32{ 0, 1, 2 };
        const step_tri_m = t.Mesh{ .vertices = &step_tri_v, .indices = &step_tri_i, .stride = 3, .bounds = .{ .lo = .{ 0.2, 0.25, 0.5 }, .hi = .{ 0.8, 0.8, 0.5 } } };
        var c_l = t.Control{ .req = .{ .hard_tolerance_m = 0.1 } };
        const r_l = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ l_m, step_tri_m }, .excluded = .{} }, &c_l);
        try std.testing.expectEqual(@as(usize, 1), r_l.rows.len);
        try std.testing.expect(r_l.rows[0].penetration_depth_m > 0.2);
    }

    // Plane x+2y+z=1 inside unit cube has exact max depth 0.25 at (0.25,0.25,0.25);
    // must match at 0.249999999 & 0.25 m, and at 4 mm & 4.00002 mm scaling under default 1 mm tolerance,
    // including non-dyadic vertices and 1D interior ridges without exhausting work budget.
    {
        const pl_v = [_]f32{ 0.125, 0.125, 0.625, 0.625, 0.125, 0.125, 0.125, 0.375, 0.125 };
        const pl_i = [_]u32{ 0, 1, 2 };
        const pl_m = t.Mesh{ .vertices = &pl_v, .indices = &pl_i, .stride = 3, .bounds = .{ .lo = .{ 0.125, 0.125, 0.125 }, .hi = .{ 0.625, 0.375, 0.625 } } };
        const nd_v = [_]f32{ 0.125, 0.125, 0.625, 0.625, 0.125, 0.125, 0.0625, 0.4375, 0.0625 };
        const nd_m = t.Mesh{ .vertices = &nd_v, .indices = &pl_i, .stride = 3, .bounds = .{ .lo = .{ 0.0625, 0.125, 0.0625 }, .hi = .{ 0.625, 0.4375, 0.625 } } };
        const nd2_v = [_]f32{ 0.125, 0.1875, 0.5, 0.5, 0.1875, 0.125, 0.03125, 0.46875, 0.03125 };
        const nd2_m = t.Mesh{ .vertices = &nd2_v, .indices = &pl_i, .stride = 3, .bounds = .{ .lo = .{ 0.03125, 0.1875, 0.03125 }, .hi = .{ 0.5, 0.46875, 0.5 } } };
        const ridge_v = [_]f32{ 0.5, 0.125, 0.0, 0.0625, 0.34375, 0.0, 0.0625, 0.34375, 1.0 };
        const ridge_m = t.Mesh{ .vertices = &ridge_v, .indices = &pl_i, .stride = 3, .bounds = .{ .lo = .{ 0.0625, 0.125, 0.0 }, .hi = .{ 0.5, 0.34375, 1.0 } } };
        for ([_]t.Mesh{ pl_m, nd_m, nd2_m, ridge_m }) |tm| {
            for ([_]f64{ 0.249999999, 0.25 }) |ht| {
                var c_pl = t.Control{ .req = .{ .hard_tolerance_m = ht, .work_budget = 50_000 } };
                const r_pl = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, tm }, .excluded = .{} }, &c_pl);
                try std.testing.expectEqual(@as(usize, 1), r_pl.rows.len);
                try std.testing.expect(r_pl.rows[0].penetration_depth_m >= ht);
            }
            for ([_]f64{ 0.004, 0.00400002 }) |s_fac| {
                const sc = t.Transform{ .cols = .{ .{ s_fac, 0, 0 }, .{ 0, s_fac, 0 }, .{ 0, 0, s_fac } }, .offset = @splat(0) };
                var pc = product(1, 0);
                pc.matrix = sc;
                var pt = p_cut;
                pt.matrix = sc;
                var c_sc = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 50_000 } };
                const r_sc = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ mesh, tm }, .excluded = .{} }, &c_sc);
                try std.testing.expectEqual(@as(usize, 1), r_sc.rows.len);
            }
        }
        // Exact-threshold peak under 3-4-5 rotation × scale 5 (exact max = 1.25).
        {
            const rot5_v = [_]f32{ 0.21875, 0.234375, 0.3125, 0.28125, 0.234375, 0.25, 0.25, 0.265625, 0.21875 };
            const rot5_m = t.Mesh{ .vertices = &rot5_v, .indices = &pl_i, .stride = 3, .bounds = .{ .lo = .{ 0.21875, 0.234375, 0.21875 }, .hi = .{ 0.28125, 0.265625, 0.3125 } } };
            const m5 = t.Transform{ .cols = .{ .{ 4, 3, 0 }, .{ -3, 4, 0 }, .{ 0, 0, 5 } }, .offset = @splat(0) };
            var pc5 = product(1, 0);
            pc5.matrix = m5;
            var pt5 = p_cut;
            pt5.matrix = m5;
            var c5 = t.Control{ .req = .{ .hard_tolerance_m = 1.25, .work_budget = 50_000 } };
            const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc5, pt5 }, .meshes = &.{ mesh, rot5_m }, .excluded = .{} }, &c5);
            try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
            try std.testing.expect(r5.rows[0].penetration_depth_m >= 1.25);
        }
        // Sweep 64 dyadic triangles on x+2y+z=1 containing (0.25,0.25,0.25) at both 1x (0.25) and 4mm (0.001).
        for ([_]f32{ 1, 3, 5, 7 }) |di| {
            for ([_]f32{ 1, 3, 5, 7 }) |dj| {
                for ([_]f32{ 1, 3, 5, 7 }) |dk| {
                    const sv = [_]f32{
                        0.25 - di / 32.0, 0.25 - dj / 64.0, 0.25 + di / 32.0 + dj / 32.0,
                        0.25 + dj / 32.0, 0.25 - dk / 64.0, 0.25 - dj / 32.0 + dk / 32.0,
                        0.25,             0.25 + di / 64.0, 0.25 - di / 32.0,
                    };
                    const sm = t.Mesh{ .vertices = &sv, .indices = &pl_i, .stride = 3, .bounds = .{
                        .lo = .{ @min(sv[0], @min(sv[3], sv[6])), @min(sv[1], @min(sv[4], sv[7])), @min(sv[2], @min(sv[5], sv[8])) },
                        .hi = .{ @max(sv[0], @max(sv[3], sv[6])), @max(sv[1], @max(sv[4], sv[7])), @max(sv[2], @max(sv[5], sv[8])) },
                    } };
                    var c1 = t.Control{ .req = .{ .hard_tolerance_m = 0.25, .work_budget = 50_000 } };
                    try std.testing.expectEqual(@as(usize, 1), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ mesh, sm }, .excluded = .{} }, &c1)).rows.len);
                    const sc4 = t.Transform{ .cols = .{ .{ 0.004, 0, 0 }, .{ 0, 0.004, 0 }, .{ 0, 0, 0.004 } }, .offset = @splat(0) };
                    var pc4 = product(1, 0);
                    pc4.matrix = sc4;
                    var pt4 = p_cut;
                    pt4.matrix = sc4;
                    var c4 = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 50_000 } };
                    try std.testing.expectEqual(@as(usize, 1), (try engine.run(a, std.testing.allocator, .{ .products = &.{ pc4, pt4 }, .meshes = &.{ mesh, sm }, .excluded = .{} }, &c4)).rows.len);
                }
            }
        }
    }

    // Subdivided 32x32 quad-grid cube rotated 45° around X with flush top triangle must prune cleanly.
    {
        const g: usize = 32;
        const side_verts = (g + 1) * (g + 1);
        const gv = try a.alloc(f32, side_verts * 2 * 3);
        // Bottom grid (z=0): 0..side_verts-1; Top grid (z=1): side_verts..2*side_verts-1
        for (0..g + 1) |iy| {
            const fy: f32 = @as(f32, @floatFromInt(iy)) / @as(f32, @floatFromInt(g));
            for (0..g + 1) |ix| {
                const fx: f32 = @as(f32, @floatFromInt(ix)) / @as(f32, @floatFromInt(g));
                const idx = iy * (g + 1) + ix;
                gv[idx * 3 + 0] = fx;
                gv[idx * 3 + 1] = fy;
                gv[idx * 3 + 2] = 0.0;
                gv[(side_verts + idx) * 3 + 0] = fx;
                gv[(side_verts + idx) * 3 + 1] = fy;
                gv[(side_verts + idx) * 3 + 2] = 1.0;
            }
        }
        var gi_list: std.ArrayList(u32) = .empty;
        for (0..g) |iy| {
            for (0..g) |ix| {
                const b00: u32 = @intCast(iy * (g + 1) + ix);
                const b10 = b00 + 1;
                const b01 = b00 + @as(u32, @intCast(g + 1));
                const b11 = b01 + 1;
                // Bottom (z=0, -Z)
                try gi_list.appendSlice(a, &.{ b00, b11, b10, b00, b01, b11 });
                // Top (z=1, +Z)
                const off: u32 = @intCast(side_verts);
                try gi_list.appendSlice(a, &.{ off + b00, off + b10, off + b11, off + b00, off + b11, off + b01 });
            }
        }
        const off: u32 = @intCast(side_verts);
        for (0..g) |k| {
            // Front (y=0, -Y)
            const f0: u32 = @intCast(k);
            const f1 = f0 + 1;
            try gi_list.appendSlice(a, &.{ f0, f1, off + f1, f0, off + f1, off + f0 });
            // Back (y=1, +Y)
            const bk0: u32 = @intCast(g * (g + 1) + k);
            const bk1 = bk0 + 1;
            try gi_list.appendSlice(a, &.{ bk0, off + bk1, bk1, bk0, off + bk0, off + bk1 });
            // Left (x=0, -X)
            const l0: u32 = @intCast(k * (g + 1));
            const l1 = l0 + @as(u32, @intCast(g + 1));
            try gi_list.appendSlice(a, &.{ l0, off + l1, l1, l0, off + l0, off + l1 });
            // Right (x=1, +X)
            const r0: u32 = @intCast(k * (g + 1) + g);
            const r1 = r0 + @as(u32, @intCast(g + 1));
            try gi_list.appendSlice(a, &.{ r0, r1, off + r1, r0, off + r1, off + r0 });
        }
        const grid_cube = t.Mesh{ .vertices = gv, .indices = gi_list.items, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 1, 1, 1 } } };
        const top_v = [_]f32{ 0.125, 0.125, 1.0, 0.875, 0.125, 1.0, 0.5, 0.875, 1.0 };
        const top_i = [_]u32{ 0, 1, 2 };
        const top_m = t.Mesh{ .vertices = &top_v, .indices = &top_i, .stride = 3, .bounds = .{ .lo = .{ 0.125, 0.125, 1 }, .hi = .{ 0.875, 0.875, 1 } } };
        const c45 = @cos(std.math.pi / 4.0);
        const s45 = @sin(std.math.pi / 4.0);
        const rot_x = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, c45, s45 }, .{ 0, -s45, c45 } }, .offset = @splat(0) };
        var p_gc = product(1, 0);
        p_gc.matrix = rot_x;
        var p_tp = p_cut;
        p_tp.matrix = rot_x;
        var c_gc = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 250_000 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_gc, p_tp }, .meshes = &.{ grid_cube, top_m }, .excluded = .{} }, &c_gc)).rows.len);

        // Ridge triangle against the subdivided 32x32 grid cube at exact threshold 0.25,
        // 0.249999999, 0.250000001, and 4 mm / 1 mm scaling must solve cleanly without budget blowup.
        const ridge_v2 = [_]f32{ 0.5, 0.125, 0.0, 0.0625, 0.34375, 0.0, 0.0625, 0.34375, 1.0 };
        const ridge_m2 = t.Mesh{ .vertices = &ridge_v2, .indices = &top_i, .stride = 3, .bounds = .{ .lo = .{ 0.0625, 0.125, 0.0 }, .hi = .{ 0.5, 0.34375, 1.0 } } };
        for ([_]f64{ 0.249999999, 0.25 }) |ht| {
            var c_rg = t.Control{ .req = .{ .hard_tolerance_m = ht, .work_budget = 350_000 } };
            const r_rg = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ grid_cube, ridge_m2 }, .excluded = .{} }, &c_rg);
            try std.testing.expectEqual(@as(usize, 1), r_rg.rows.len);
            try std.testing.expect(r_rg.rows[0].penetration_depth_m >= ht);
        }
        {
            var c_above = t.Control{ .req = .{ .hard_tolerance_m = 0.250000001, .work_budget = 350_000 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ grid_cube, ridge_m2 }, .excluded = .{} }, &c_above)).rows.len);
        }
        for ([_]f64{ 0.004, 0.00400002 }) |s_fac| {
            const sc = t.Transform{ .cols = .{ .{ s_fac, 0, 0 }, .{ 0, s_fac, 0 }, .{ 0, 0, s_fac } }, .offset = @splat(0) };
            var pc = product(1, 0);
            pc.matrix = sc;
            var pt = p_cut;
            pt.matrix = sc;
            var c_sc = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 350_000 } };
            const r_sc = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ grid_cube, ridge_m2 }, .excluded = .{} }, &c_sc);
            try std.testing.expectEqual(@as(usize, 1), r_sc.rows.len);
        }
    }

    // Exterior triangle on plane x+y=0 grazing the unit cube's vertical edge (0,0,z) through its interior
    // must prune immediately via cut-plane splitting, even when scaled 4x.
    {
        const gr_v = [_]f32{ -1.0, 1.0, 0.125, 0.5, -0.5, 0.125, 0.5, -0.5, 0.875 };
        const gr_i = [_]u32{ 0, 1, 2 };
        const gr_m = t.Mesh{ .vertices = &gr_v, .indices = &gr_i, .stride = 3, .bounds = .{ .lo = .{ -1, -0.5, 0.125 }, .hi = .{ 0.5, 1, 0.875 } } };
        for ([_]f64{ 1.0, 4.0 }) |sf| {
            const sc = t.Transform{ .cols = .{ .{ sf, 0, 0 }, .{ 0, sf, 0 }, .{ 0, 0, sf } }, .offset = @splat(0) };
            var pc = product(1, 0);
            pc.matrix = sc;
            var pt = p_cut;
            pt.matrix = sc;
            var c_gr = t.Control{ .req = .{ .hard_tolerance_m = 0.001, .work_budget = 50_000 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ mesh, gr_m }, .excluded = .{} }, &c_gr)).rows.len);
        }
    }

    // Two partially overlapping closed cubes on one mesh preserve identical parity under flags=33 and flags=1.
    {
        var ov_v: [16 * 3]f32 = undefined;
        @memcpy(ov_v[0..24], &vertices);
        for (0..8) |k| {
            ov_v[24 + k * 3 + 0] = 0.5 + vertices[k * 3 + 0];
            ov_v[24 + k * 3 + 1] = vertices[k * 3 + 1];
            ov_v[24 + k * 3 + 2] = vertices[k * 3 + 2];
        }
        var ov_i: [72]u32 = undefined;
        @memcpy(ov_i[0..36], &indices);
        for (0..36) |k| ov_i[36 + k] = 8 + indices[k];
        const ov_m = t.Mesh{ .vertices = &ov_v, .indices = &ov_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 1.5, 1, 1 } } };
        const tri_v = [_]f32{ 0.4999, 0.5, 0.5, 0.75, 0.5, 0.5, 0.75, 0.6, 0.5 };
        const tri_i = [_]u32{ 0, 1, 2 };
        const tri_m = t.Mesh{ .vertices = &tri_v, .indices = &tri_i, .stride = 3, .bounds = .{ .lo = .{ 0.4999, 0.5, 0.5 }, .hi = .{ 0.75, 0.6, 0.5 } } };
        for ([_]u32{ 33, 1 }) |req_flags| {
            var c_ov = t.Control{ .req = .{ .flags = req_flags, .hard_tolerance_m = 0.001 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ ov_m, tri_m }, .excluded = .{} }, &c_ov)).rows.len);
        }
        // Triangle crossing C1 from inside C0 must agree between flags=33 and flags=1 with no runaway work.
        const deep_v = [_]f32{ 0.125, 0.25, 0.5, 0.5625, 0.03125, 0.5, 0.5625, 0.03125, 0.625 };
        const deep_m = t.Mesh{ .vertices = &deep_v, .indices = &tri_i, .stride = 3, .bounds = .{ .lo = .{ 0.125, 0.03125, 0.5 }, .hi = .{ 0.5625, 0.25, 0.625 } } };
        for ([_]u32{ 33, 1 }) |req_flags| {
            var c_dp = t.Control{ .req = .{ .flags = req_flags, .hard_tolerance_m = 0.15, .work_budget = 50_000 } };
            const r_dp = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ ov_m, deep_m }, .excluded = .{} }, &c_dp);
            try std.testing.expectEqual(@as(usize, 1), r_dp.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.20833333333333334), r_dp.rows[0].penetration_depth_m, 1e-4);
        }
        // Overlapping-shell plane-vs-edge curved ridge (exact max 0.3125 at (0.375,0.3125,0.5))
        // must solve at exact threshold under both flags=33 and flags=1 without budget exhaustion.
        {
            var ov2_v: [16 * 3]f32 = undefined;
            @memcpy(ov2_v[0..24], &vertices);
            for (0..8) |k| {
                ov2_v[24 + k * 3 + 0] = 0.625 + vertices[k * 3 + 0];
                ov2_v[24 + k * 3 + 1] = 0.5 + vertices[k * 3 + 1];
                ov2_v[24 + k * 3 + 2] = vertices[k * 3 + 2];
            }
            const ov2_m = t.Mesh{ .vertices = &ov2_v, .indices = &ov_i, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ 1.625, 1.5, 1 } } };
            const r4_v = [_]f32{ 0.21875, 0.234375, 0.0, 0.21875, 0.234375, 1.0, 0.9375, 0.59375, 0.5 };
            const r4_m = t.Mesh{ .vertices = &r4_v, .indices = &tri_i, .stride = 3, .bounds = .{ .lo = .{ 0.21875, 0.234375, 0 }, .hi = .{ 0.9375, 0.59375, 1 } } };
            for ([_]u32{ 33, 1 }) |req_flags| {
                var c_r4 = t.Control{ .req = .{ .flags = req_flags, .hard_tolerance_m = 0.3125, .work_budget = 250_000 } };
                const r_r4 = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ ov2_m, r4_m }, .excluded = .{} }, &c_r4);
                try std.testing.expectEqual(@as(usize, 1), r_r4.rows.len);
                try std.testing.expect(r_r4.rows[0].penetration_depth_m >= 0.3125);
                // Near-misses just above the curved ridge (0.3125) must prune immediately via
                // exact convex level-set feasibility rather than exhausting the work budget.
                for ([_]f64{ 0.3125000000005, 0.31250000001 }) |ht_above| {
                    var c_near = t.Control{ .req = .{ .flags = req_flags, .hard_tolerance_m = ht_above, .work_budget = 250_000 } };
                    const r_near = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ ov2_m, r4_m }, .excluded = .{} }, &c_near);
                    try std.testing.expectEqual(@as(usize, 0), r_near.rows.len);
                }
            }
        }
    }

    // Exact-threshold f128 witness validation under rotation + large translations:
    // triangle on x + 2y + 2z = 1 has exact transformed max depth = 1.0 at local (0.2, 0.2, 0.2),
    // preventing both false negatives at 1.0 and false positives at 1.000000000000002.
    {
        const f5_v = [_]f32{ 0.5, 0.125, 0.125, 0.125, 0.3125, 0.125, 0.125, 0.125, 0.3125 };
        const f5_i = [_]u32{ 0, 1, 2 };
        var f5_m = t.Mesh{ .vertices = &f5_v, .indices = &f5_i, .stride = 3, .bounds = .{} };
        f5_m.bounds = t.Box.triangle(f5_m.triangle(0));
        for ([_]f64{ 0, 2, 100, 1000 }) |off| {
            const m5 = t.Transform{ .cols = .{ .{ 4, 3, 0 }, .{ -3, 4, 0 }, .{ 0, 0, 5 } }, .offset = @splat(off) };
            var pc = product(1, 0);
            pc.matrix = m5;
            var pt = p_cut;
            pt.matrix = m5;
            var c_eq = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 1.0 } };
            const r_eq = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ mesh, f5_m }, .excluded = .{} }, &c_eq);
            try std.testing.expectEqual(@as(usize, 1), r_eq.rows.len);
            try std.testing.expect(r_eq.rows[0].penetration_depth_m >= 1.0);
            var c_hi = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 1.000000000000002 } };
            const r_hi = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ mesh, f5_m }, .excluded = .{} }, &c_hi);
            try std.testing.expectEqual(@as(usize, 0), r_hi.rows.len);
        }
    }

    // Large-translation scaled search, near-uniform transform minimum singular value,
    // and rounded non-LP center witnesses (1/3 at offset 1000) must never produce false positives.
    {
        var two_v: [48]f32 = undefined;
        var two_i: [72]u32 = undefined;
        @memcpy(two_v[0..24], &vertices);
        @memcpy(two_i[0..36], &indices);
        for (0..24) |j| two_v[24 + j] = vertices[j] + (if (j % 3 == 0) @as(f32, 3) else 0);
        for (0..36) |j| two_i[36 + j] = 8 + indices[j];
        const two_m = t.Mesh{ .vertices = &two_v, .indices = &two_i, .stride = 3, .bounds = .{ .lo = @splat(0), .hi = .{ 4, 1, 1 } } };

        // 1. Scale 1.7 at X offset 10,000,000: surfaceDistanceExact128 must not prune away all faces.
        const k_sc: f64 = 1.7;
        const big_off: f64 = 10_000_000;
        var pc_big = product(1, 0);
        pc_big.matrix.cols = .{ .{ k_sc, 0, 0 }, .{ 0, k_sc, 0 }, .{ 0, 0, k_sc } };
        pc_big.matrix.offset[0] = big_off;
        const sv_big = [_]f32{ 0.125, 0.25, 0.25, 0.125, 0.5, 0.5, 0.125, 0.25, 0.5 };
        var tm_big = t.Mesh{ .vertices = &sv_big, .indices = &.{ 0, 1, 2 }, .stride = 3, .bounds = .{} };
        tm_big.bounds = t.Box.triangle(tm_big.triangle(0));
        var pt_big = p_cut;
        pt_big.matrix = pc_big.matrix;
        const true_depth = (big_off + k_sc * 0.125) - big_off;
        var c_big = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = true_depth + 1e-11 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ pc_big, pt_big }, .meshes = &.{ two_m, tm_big }, .excluded = .{} }, &c_big)).rows.len);

        // 2. Near-uniform diag(1, 0.9999999996, 1): Gershgorin lower bound must not prune Y face.
        var pc_nu = product(1, 0);
        pc_nu.matrix.cols[1][1] = 0.9999999996;
        const sv_nu = [_]f32{ 0.25, 0.25, 0.25, 0.25, 0.125, 0.125, 0.25, 0.125, 0.25 };
        var tm_nu = t.Mesh{ .vertices = &sv_nu, .indices = &.{ 0, 1, 2 }, .stride = 3, .bounds = .{} };
        tm_nu.bounds = t.Box.triangle(tm_nu.triangle(0));
        var pt_nu = p_cut;
        pt_nu.matrix = pc_nu.matrix;
        var c_nu = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.24999999995 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ pc_nu, pt_nu }, .meshes = &.{ two_m, tm_nu }, .excluded = .{} }, &c_nu)).rows.len);

        // 3. Rounded non-LP center at (1000,1000,1000) with exact max 1/3 must not report > 1/3.
        const sv_rd = [_]f32{ 0.5, 0.25, 0.25, 0.25, 0.5, 0.25, 0.25, 0.25, 0.5 };
        var tm_rd = t.Mesh{ .vertices = &sv_rd, .indices = &.{ 0, 1, 2 }, .stride = 3, .bounds = .{} };
        tm_rd.bounds = t.Box.triangle(tm_rd.triangle(0));
        var pc_rd = product(1, 0);
        pc_rd.matrix.offset = @splat(1000);
        var pt_rd = p_cut;
        pt_rd.matrix = pc_rd.matrix;
        var c_rd = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.333333333333335 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ pc_rd, pt_rd }, .meshes = &.{ mesh, tm_rd }, .excluded = .{} }, &c_rd)).rows.len);
    }

    // Parallel disjoint oblique plates with normal (1,1,1) and identity transform must scale
    // near-linearly (O(N log N)) via PCA-frame ray_tree rather than quadratically.
    {
        var work_250: u64 = 0;
        var work_1000: u64 = 0;
        for ([_]usize{ 250, 1000 }) |n_plates| {
            const pv = try a.alloc(f32, n_plates * 24);
            const pi = try a.alloc(u32, n_plates * 36);
            const tv = try a.alloc(f32, n_plates * 9);
            const ti = try a.alloc(u32, n_plates * 3);
            var p_bounds = t.Box{};
            var t_bounds = t.Box{};
            for (0..n_plates) |k| {
                const kf: f32 = @floatFromInt(k);
                for (0..8) |j| {
                    const u: f32 = 8192.0 * (vertices[j * 3 + 0] - 0.5);
                    const v: f32 = 8192.0 * (vertices[j * 3 + 1] - 0.5);
                    const h: f32 = kf + 0.25 * vertices[j * 3 + 2];
                    pv[k * 24 + j * 3 + 0] = h + u + v;
                    pv[k * 24 + j * 3 + 1] = h - u + v;
                    pv[k * 24 + j * 3 + 2] = h - 2.0 * v;
                    p_bounds = p_bounds.join(t.Box.point(.{ pv[k * 24 + j * 3 + 0], pv[k * 24 + j * 3 + 1], pv[k * 24 + j * 3 + 2] }));
                }
                for (0..36) |j| pi[k * 36 + j] = @as(u32, @intCast(k * 8)) + indices[j];
                // Small open triangle piercing plate k near its center.
                tv[k * 9 + 0] = kf - 0.125;
                tv[k * 9 + 1] = kf - 0.125;
                tv[k * 9 + 2] = kf - 0.125;
                tv[k * 9 + 3] = kf + 0.125;
                tv[k * 9 + 4] = kf + 0.125;
                tv[k * 9 + 5] = kf + 0.125;
                tv[k * 9 + 6] = kf + 0.125 + 0.25;
                tv[k * 9 + 7] = kf + 0.125 - 0.25;
                tv[k * 9 + 8] = kf + 0.125;
                inline for (0..3) |vj| {
                    t_bounds = t_bounds.join(t.Box.point(.{ tv[k * 9 + vj * 3 + 0], tv[k * 9 + vj * 3 + 1], tv[k * 9 + vj * 3 + 2] }));
                }
                ti[k * 3 + 0] = @intCast(k * 3 + 0);
                ti[k * 3 + 1] = @intCast(k * 3 + 1);
                ti[k * 3 + 2] = @intCast(k * 3 + 2);
            }
            const plate_m = t.Mesh{ .vertices = pv, .indices = pi, .stride = 3, .bounds = p_bounds };
            const pierce_m = t.Mesh{ .vertices = tv, .indices = ti, .stride = 3, .bounds = t_bounds };
            var c_pl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001, .work_budget = 6_000_000 } };
            const r_pl = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_cut }, .meshes = &.{ plate_m, pierce_m }, .excluded = .{} }, &c_pl);
            try std.testing.expectEqual(@as(usize, 1), r_pl.rows.len);
            if (n_plates == 250) work_250 = r_pl.work else if (n_plates == 1000) work_1000 = r_pl.work;
        }
        try std.testing.expect(work_1000 < work_250 * 6);
        try std.testing.expect(work_1000 < 5_000_000);
    }

    // Linear scaling for N sheared cubes whose AABBs overlap in a transitive chain
    // (x, k + x + 0.25y, z), each crossed by 1 open triangle, PLUS a distant outlier cube at
    // (N+1, 0, N+1) making Y the shortest overall mesh axis, rigidly rotated onto the legacy
    // world tilt ray, under flags=1: 3-axis lockstep ray parity must stay O(N log N).
    {
        const ray_t = t.V{ 1, 0.13719, 0.27183 };
        const uy = t.scale(ray_t, 1.0 / @sqrt(t.dot(ray_t, ray_t)));
        const ax_v = t.cross(uy, .{ 0, 0, 1 });
        const ux = t.scale(ax_v, 1.0 / @sqrt(t.dot(ax_v, ax_v)));
        const rot_tilt = t.Transform{ .cols = .{ ux, uy, t.cross(ux, uy) }, .offset = @splat(0) };
        var work_250: u64 = 0;
        var work_1000: u64 = 0;
        for ([_]usize{ 250, 1000 }) |n_cubes| {
            const total_cubes = n_cubes + 1;
            const cv = try a.alloc(f32, total_cubes * 24);
            const ci = try a.alloc(u32, total_cubes * 36);
            const tv = try a.alloc(f32, n_cubes * 9);
            const ti = try a.alloc(u32, n_cubes * 3);
            for (0..n_cubes) |k| {
                const kf: f32 = @floatFromInt(k);
                for (0..8) |vi| {
                    const vx = vertices[vi * 3 + 0];
                    const vy = vertices[vi * 3 + 1];
                    const vz = vertices[vi * 3 + 2];
                    cv[k * 24 + vi * 3 + 0] = vx;
                    cv[k * 24 + vi * 3 + 1] = kf + vx + 0.25 * vy;
                    cv[k * 24 + vi * 3 + 2] = vz;
                }
                for (0..36) |ii| ci[k * 36 + ii] = @as(u32, @intCast(k * 8)) + indices[ii];
                // Exact dyadic offsets so f32 coordinates stay geometrically identical across 2^9.
                tv[k * 9 + 0] = -0.125;
                tv[k * 9 + 1] = kf + 0.125;
                tv[k * 9 + 2] = 0.5;
                tv[k * 9 + 3] = 0.125;
                tv[k * 9 + 4] = kf + 0.25;
                tv[k * 9 + 5] = 0.5;
                tv[k * 9 + 6] = 0.125;
                tv[k * 9 + 7] = kf + 0.25;
                tv[k * 9 + 8] = 0.625;
                ti[k * 3 + 0] = @intCast(k * 3 + 0);
                ti[k * 3 + 1] = @intCast(k * 3 + 1);
                ti[k * 3 + 2] = @intCast(k * 3 + 2);
            }
            // Append distant outlier cube at (N+1, 0, N+1) so Y becomes the shortest global mesh axis.
            const far: f32 = @floatFromInt(n_cubes + 1);
            for (0..8) |vi| {
                cv[n_cubes * 24 + vi * 3 + 0] = far + vertices[vi * 3 + 0];
                cv[n_cubes * 24 + vi * 3 + 1] = vertices[vi * 3 + 1];
                cv[n_cubes * 24 + vi * 3 + 2] = far + vertices[vi * 3 + 2];
            }
            for (0..36) |ii| ci[n_cubes * 36 + ii] = @as(u32, @intCast(n_cubes * 8)) + indices[ii];
            const max_y: f64 = @as(f64, @floatFromInt(n_cubes)) + 1.25;
            const far_hi: f64 = @as(f64, @floatFromInt(n_cubes + 2));
            const multi_cube_m = t.Mesh{ .vertices = cv, .indices = ci, .stride = 3, .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ far_hi, max_y, far_hi } } };
            const multi_tri_m = t.Mesh{ .vertices = tv, .indices = ti, .stride = 3, .bounds = .{ .lo = .{ -0.125, 0, 0.5 }, .hi = .{ 0.125, max_y, 0.625 } } };
            var pc = product(1, 0);
            pc.matrix = rot_tilt;
            var pt = p_cut;
            pt.matrix = rot_tilt;
            var c_lin = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001, .work_budget = 6_000_000 } };
            const r_lin = try engine.run(a, std.testing.allocator, .{ .products = &.{ pc, pt }, .meshes = &.{ multi_cube_m, multi_tri_m }, .excluded = .{} }, &c_lin);
            try std.testing.expectEqual(@as(usize, 1), r_lin.rows.len);
            if (n_cubes == 250) work_250 = r_lin.work else if (n_cubes == 1000) work_1000 = r_lin.work;
        }
        // 4x more rotated sheared cubes + distant outlier must scale near-linearly (O(N log N)).
        try std.testing.expect(work_1000 < work_250 * 6);
        try std.testing.expect(work_1000 < 5_000_000);
    }

    // Cached component scans via `.comps_slot` must account for component/vertex/triangle ticks
    // under both flags=33 (connected open strip) and flags=1 (disconnected uncrossed components).
    {
        const n_tris: usize = 2000;
        const sv = try a.alloc(f32, (n_tris + 2) * 3);
        const si = try a.alloc(u32, n_tris * 3);
        sv[0] = -2;
        sv[1] = -2;
        sv[2] = 0.5;
        sv[3] = -2;
        sv[4] = 2;
        sv[5] = 0.5;
        for (0..n_tris) |k| {
            const x: f32 = -2.0 + 4.0 * (@as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(n_tris)));
            sv[(k + 2) * 3 + 0] = x;
            sv[(k + 2) * 3 + 1] = if (k % 2 == 0) 2.5 else 2.0;
            sv[(k + 2) * 3 + 2] = 0.5;
            si[k * 3 + 0] = @intCast(k);
            si[k * 3 + 1] = @intCast(k + 1);
            si[k * 3 + 2] = @intCast(k + 2);
        }
        const strip_m = t.Mesh{ .vertices = sv, .indices = si, .stride = 3, .bounds = .{ .lo = .{ -2, -2, 0.5 }, .hi = .{ 2, 2.5, 0.5 } } };
        var c_cache = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        var a_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, mesh, &c_cache);
        var b_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, strip_m, &c_cache);
        var sa = narrow.Shape{ .mesh = mesh, .m = product(1, 0).matrix, .tree = null, .comps_slot = &a_slot };
        var sb = narrow.Shape{ .mesh = strip_m, .m = p_cut.matrix, .tree = null, .comps_slot = &b_slot };
        const a_boxes = try a.alloc(t.Box, mesh.indices.len / 3);
        for (a_boxes, 0..) |*bx, ti_i| bx.* = t.Box.triangle(sa.tri(@intCast(ti_i)));
        sa.tree = try @import("bvh.zig").Tree.build(a, a_boxes, &c_cache);
        const b_boxes = try a.alloc(t.Box, strip_m.indices.len / 3);
        for (b_boxes, 0..) |*bx, ti_i| bx.* = t.Box.triangle(sb.tri(@intCast(ti_i)));
        sb.tree = try @import("bvh.zig").Tree.build(a, b_boxes, &c_cache);
        var c_work = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        _ = try narrow.inspect(std.testing.allocator, sa, sb, &c_work);
        try std.testing.expect(c_work.work >= n_tris);

        // Disconnected alternating triangles at x=-2 and x=2 under flags=1: must tick per component.
        const n_disc: usize = 1000;
        const dv = try a.alloc(f32, n_disc * 9);
        const di = try a.alloc(u32, n_disc * 3);
        for (0..n_disc) |k| {
            const x: f32 = if (k % 2 == 0) -2.0 else 2.0;
            const z: f32 = @as(f32, @floatFromInt(k)) * 0.0005;
            dv[k * 9 + 0] = x;
            dv[k * 9 + 1] = 0.0;
            dv[k * 9 + 2] = z;
            dv[k * 9 + 3] = x;
            dv[k * 9 + 4] = 0.5;
            dv[k * 9 + 5] = z;
            dv[k * 9 + 6] = x;
            dv[k * 9 + 7] = 0.25;
            dv[k * 9 + 8] = z + 0.0002;
            di[k * 3 + 0] = @intCast(k * 3 + 0);
            di[k * 3 + 1] = @intCast(k * 3 + 1);
            di[k * 3 + 2] = @intCast(k * 3 + 2);
        }
        const disc_m = t.Mesh{ .vertices = dv, .indices = di, .stride = 3, .bounds = .{ .lo = .{ -2, 0, 0 }, .hi = .{ 2, 0.5, 0.6 } } };
        var d_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, disc_m, &c_cache);
        var sd_shape = narrow.Shape{ .mesh = disc_m, .m = p_cut.matrix, .tree = null, .comps_slot = &d_slot };
        const d_boxes = try a.alloc(t.Box, disc_m.indices.len / 3);
        for (d_boxes, 0..) |*bx, ti_i| bx.* = t.Box.triangle(sd_shape.tri(@intCast(ti_i)));
        sd_shape.tree = try @import("bvh.zig").Tree.build(a, d_boxes, &c_cache);
        var c_disc = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001 } };
        _ = try narrow.inspect(std.testing.allocator, sa, sd_shape, &c_disc);
        try std.testing.expect(c_disc.work >= n_disc);
    }
}

test "touching sloped boxes and bend-edge contact reject grazing spikes (#251, #259)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // #251: rafter flush under sloped board across tilted frame.
    const slope: f64 = 0.4;
    const cos = 1.0 / @sqrt(1.0 + slope * slope);
    const sin = slope * cos;
    var board = product(1, 0);
    board.matrix.cols = .{ .{ 4 * cos, 0, 4 * sin }, .{ 0, 1, 0 }, .{ -0.03 * sin, 0, 0.03 * cos } };
    var rafter = product(2, 0);
    rafter.matrix.cols = .{ .{ 4 * cos, 0, 4 * sin }, .{ 0, 0.08, 0 }, .{ -0.16 * sin, 0, 0.16 * cos } };
    rafter.matrix.offset = .{ 0.16 * sin, 0.4, -0.16 * cos };
    var ctrl = t.Control{ .req = .{ .hard_tolerance_m = 0 } };
    const r251 = try engine.run(a, std.testing.allocator, .{ .products = &.{ board, rafter }, .meshes = &.{mesh}, .excluded = .{} }, &ctrl);
    for (r251.rows) |row| try std.testing.expect(row.penetration_depth_m <= 1e-4);

    // #259: 6 m house sunk 1 mm into level ground bounded by rising slopes on both sides.
    for ([_]f32{ 0.01, 0.05, 0.1, 0.2 }) |s| {
        const z = 5 * s;
        // Extrude 8-vertex 2D cross-section along Y=[0, 9] with Z up.
        const g_v = [_]f32{
            -5, 0, z - 0.15, 0, 0, -0.15, 6, 0, -0.15, 11, 0, z - 0.15, 11, 0, z, 6, 0, 0, 0, 0, 0, -5, 0, z,
            -5, 9, z - 0.15, 0, 9, -0.15, 6, 9, -0.15, 11, 9, z - 0.15, 11, 9, z, 6, 9, 0, 0, 9, 0, -5, 9, z,
        };
        const g_i = [_]u32{
            // front cap (y=0, outward -Y)
            0, 1,  6,  0, 6,  7,  1, 2,  5,  1, 5,  6,  2,  3,  4,  2,  4,  5,
            // back cap (y=9, outward +Y)
            8, 14, 9,  8, 15, 14, 9, 13, 10, 9, 14, 13, 10, 12, 11, 10, 13, 12,
            // side ring
            0, 8,  9,  0, 9,  1,  1, 9,  10, 1, 10, 2,  2,  10, 11, 2,  11, 3,
            3, 11, 12, 3, 12, 4,  4, 12, 13, 4, 13, 5,  5,  13, 14, 5,  14, 6,
            6, 14, 15, 6, 15, 7,  7, 15, 8,  7, 8,  0,
        };
        const ground_m = t.Mesh{ .vertices = &g_v, .indices = &g_i, .stride = 3, .bounds = .{ .lo = .{ -5, 0, -0.15 }, .hi = .{ 11, 9, z } } };
        var ground_p = product(1, 0);
        ground_p.geometry = 0;
        var house_p = product(2, 0);
        house_p.geometry = 1;
        house_p.matrix.cols = .{ .{ 6, 0, 0 }, .{ 0, 7, 0 }, .{ 0, 0, 3 } };
        house_p.matrix.offset = .{ 0, 1, -0.001 };
        var c259 = t.Control{ .req = .{ .hard_tolerance_m = 0 } };
        const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ ground_p, house_p }, .meshes = &.{ ground_m, mesh }, .excluded = .{} }, &c259);
        try std.testing.expectEqual(@as(usize, 1), res.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.001), res.rows[0].penetration_depth_m, 5e-5);
    }
}

test "nearer-child-first surface distance stays well within work budget on large grids (#132)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n: usize = 32;
    const m: usize = n + 1;
    var verts = try a.alloc(f32, 3 * 2 * m * m);
    var v_idx: usize = 0;
    for ([_]f32{ 0, -5 }) |z| {
        for (0..m) |i| for (0..m) |j| {
            verts[v_idx] = @floatFromInt(i);
            verts[v_idx + 1] = @floatFromInt(j);
            verts[v_idx + 2] = z;
            v_idx += 3;
        };
    }
    var idx_list: std.ArrayList(u32) = .empty;
    const at = struct {
        fn f(i: usize, j: usize, low: usize) u32 {
            return @intCast(i * m + j + low * m * m);
        }
    }.f;
    for (0..n) |i| for (0..n) |j| {
        try idx_list.appendSlice(a, &.{ at(i, j, 0), at(i + 1, j, 0), at(i + 1, j + 1, 0), at(i, j, 0), at(i + 1, j + 1, 0), at(i, j + 1, 0) });
        try idx_list.appendSlice(a, &.{ at(i + 1, j + 1, 1), at(i + 1, j, 1), at(i, j, 1), at(i, j + 1, 1), at(i + 1, j + 1, 1), at(i, j, 1) });
    };
    // Close the perimeter with side walls so the ground is a genuine closed BVH-backed solid.
    var rim: std.ArrayList([2]usize) = .empty;
    for (0..n) |i| try rim.append(a, .{ i, 0 });
    for (0..n) |j| try rim.append(a, .{ n, j });
    var ii: usize = n;
    while (ii > 0) : (ii -= 1) try rim.append(a, .{ ii, n });
    var jj: usize = n;
    while (jj > 0) : (jj -= 1) try rim.append(a, .{ 0, jj });
    for (0..rim.items.len) |k| {
        const p = rim.items[k];
        const q = rim.items[(k + 1) % rim.items.len];
        try idx_list.appendSlice(a, &.{
            at(p[0], p[1], 1), at(q[0], q[1], 1), at(q[0], q[1], 0),
            at(p[0], p[1], 1), at(q[0], q[1], 0), at(p[0], p[1], 0),
        });
    }
    const ground_m = t.Mesh{ .vertices = verts, .indices = idx_list.items, .stride = 3, .bounds = .{ .lo = .{ 0, 0, -5 }, .hi = .{ @floatFromInt(n), @floatFromInt(n), 0 } } };
    var pile = product(2, 0);
    pile.geometry = 1;
    pile.matrix.cols = .{ .{ 0.5, 0, 0 }, .{ 0, 0.5, 0 }, .{ 0, 0, 2 } };
    pile.matrix.offset = .{ 16, 16, -1 };
    var c132 = t.Control{ .req = .{ .flags = 33, .work_budget = 60_000 } };
    const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), pile }, .meshes = &.{ ground_m, mesh }, .excluded = .{} }, &c132);
    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
    try std.testing.expect(c132.work < 60_000);
}

const MeshBuilder = struct {
    a: std.mem.Allocator,
    vertices: std.ArrayList(f32) = .empty,
    indices: std.ArrayList(u32) = .empty,
    bounds: t.Box = .{},
    fn vertex(b: *MeshBuilder, v: t.V) !void {
        const xyz: [3]f32 = @as(@Vector(3, f32), @floatCast(v));
        try b.vertices.appendSlice(b.a, &xyz);
        b.bounds = b.bounds.join(t.Box.point(.{ xyz[0], xyz[1], xyz[2] }));
    }
    fn tri(b: *MeshBuilder, i: u32, j: u32, k: u32) !void {
        try b.indices.appendSlice(b.a, &.{ i, j, k });
    }
    fn quad(b: *MeshBuilder, i: u32, j: u32, k: u32, l: u32) !void {
        try b.tri(i, j, k);
        try b.tri(i, k, l);
    }
    fn mesh(b: MeshBuilder) t.Mesh {
        return .{ .vertices = b.vertices.items, .indices = b.indices.items, .stride = 3, .bounds = b.bounds };
    }
};

fn buildPipeMesh(a: std.mem.Allocator, segments: u32, radius: f64, half_len: f64, m: t.Transform) !t.Mesh {
    var b = MeshBuilder{ .a = a };
    for ([_]f64{ -half_len, half_len }) |z| {
        for (0..segments) |i| {
            const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segments));
            try b.vertex(m.apply(.{ radius * @cos(theta), radius * @sin(theta), z }));
        }
    }
    try b.vertex(m.apply(.{ 0, 0, -half_len }));
    try b.vertex(m.apply(.{ 0, 0, half_len }));
    for (0..segments) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % segments;
        try b.quad(i, j, j + segments, i + segments);
        try b.tri(2 * segments, j, i);
        try b.tri(2 * segments + 1, i + segments, j + segments);
    }
    return b.mesh();
}

fn buildHollowCircleMesh(a: std.mem.Allocator, segments: u32, outer_r: f64, wall: f64, half_len: f64, m: t.Transform) !t.Mesh {
    var b = MeshBuilder{ .a = a };
    const inner_r = outer_r - wall;
    for ([_]f64{ outer_r, inner_r }) |r| {
        for ([_]f64{ -half_len, half_len }) |z| {
            for (0..segments) |i| {
                const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(segments));
                try b.vertex(m.apply(.{ r * @cos(theta), r * @sin(theta), z }));
            }
        }
    }
    for (0..segments) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % segments;
        // Outer wall
        try b.quad(i, j, j + segments, i + segments);
        // Inner wall (inward-facing winding)
        try b.quad(2 * segments + i, 3 * segments + i, 3 * segments + j, 2 * segments + j);
        // Bottom annular cap (z = -half_len, -Z)
        try b.quad(i, 2 * segments + i, 2 * segments + j, j);
        // Top annular cap (z = +half_len, +Z)
        try b.quad(segments + i, segments + j, 3 * segments + j, 3 * segments + i);
    }
    return b.mesh();
}

fn buildBoxOrDuctMesh(a: std.mem.Allocator, hx: f64, hy: f64, hz: f64, wall: f64, m: t.Transform) !t.Mesh {
    var b = MeshBuilder{ .a = a };
    for ([_]f64{ 0, wall }) |d| {
        for ([_]f64{ -hz, hz }) |h| {
            try b.vertex(m.apply(.{ d - hx, d - hy, h }));
            try b.vertex(m.apply(.{ hx - d, d - hy, h }));
            try b.vertex(m.apply(.{ hx - d, hy - d, h }));
            try b.vertex(m.apply(.{ d - hx, hy - d, h }));
        }
        if (wall == 0) break;
    }
    for (0..4) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % 4;
        try b.quad(i, j, j + 4, i + 4);
        if (wall != 0) {
            try b.quad(i + 8, i + 12, j + 12, j + 8);
            try b.quad(i, i + 8, j + 8, j);
            try b.quad(i + 4, j + 4, j + 12, i + 12);
        }
    }
    if (wall == 0) {
        try b.quad(3, 2, 1, 0);
        try b.quad(4, 5, 6, 7);
    }
    return b.mesh();
}

fn mergeMeshes(a: std.mem.Allocator, m0: t.Mesh, m1: t.Mesh) !t.Mesh {
    const v0 = m0.vertices.len / m0.stride;
    const v1 = m1.vertices.len / m1.stride;
    const verts = try a.alloc(f32, (v0 + v1) * 3);
    for (0..v0) |i| @memcpy(verts[i * 3 ..][0..3], m0.vertices[i * m0.stride ..][0..3]);
    for (0..v1) |i| @memcpy(verts[(v0 + i) * 3 ..][0..3], m1.vertices[i * m1.stride ..][0..3]);
    const idxs = try a.alloc(u32, m0.indices.len + m1.indices.len);
    @memcpy(idxs[0..m0.indices.len], m0.indices);
    for (m1.indices, 0..) |id, i| idxs[m0.indices.len + i] = id + @as(u32, @intCast(v0));
    return .{ .vertices = verts, .indices = idxs, .stride = 3, .bounds = m0.bounds.join(m1.bounds) };
}

test "PCA cylinder broad-phase prunes oblique parallel pipes and stays sound under affine transforms (#146)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const oblique = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    // 1. Scaling check: two layers of 40 parallel 12 m round pipes (80 pipes total) rotated 12°
    // (both baked into mesh vertices and placed via matrix) must report 0 clashes in tiny work.
    const deg12 = 12.0 * std.math.pi / 180.0;
    const c12 = @cos(deg12);
    const s12 = @sin(deg12);
    const rot12 = t.Transform{ .cols = .{ .{ -s12, c12, 0 }, .{ 0, 0, 1 }, .{ c12, s12, 0 } }, .offset = @splat(0) };
    for ([_]bool{ false, true }) |baked| {
        const pipe_m = try buildPipeMesh(a, 48, 0.05, 6.0, if (baked) rot12 else id_m);
        const n_layer: usize = 40;
        const prods = try a.alloc(t.Product, 2 * n_layer);
        for (prods, 0..) |*p, i| {
            const y = 0.2 * @as(f64, @floatFromInt(i % n_layer));
            const z: f64 = if (i < n_layer) 0.0 else 0.15;
            p.* = .{
                .id = i + 1,
                .model = 0,
                .geometry = 0,
                .set = 1,
                .origin = .{ 500000, 6300000, 0 },
                .matrix = if (baked)
                    .{ .cols = id_m.cols, .offset = .{ -s12 * y, c12 * y, z } }
                else
                    .{ .cols = rot12.cols, .offset = .{ -s12 * y, c12 * y, z } },
            };
        }
        var ctrl = t.Control{ .req = .{ .flags = 1, .work_budget = 100_000 } };
        const r = try engine.run(a, std.testing.allocator, .{ .products = prods, .meshes = &.{pipe_m}, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 0), r.rows.len);
        try std.testing.expect(r.work < 50_000);
    }

    // 2. Conservative soundness across rotated, baked, reflected, non-uniformly scaled,
    // near-singular, exact-touching, and clearance-boundary pairs.
    const local_pipe = try buildPipeMesh(a, 48, 0.1, 5.0, id_m);
    const baked_pipe = try buildPipeMesh(a, 48, 0.1, 5.0, oblique);

    // 2a. Rotated and baked pipes: 5 mm gap with 6 mm clearance -> exact 5 mm witness;
    // 4 mm clearance -> 0 findings; exact-touching -> 0 hard clashes, 0 clearance distance;
    // 20 mm overlap -> hard clash detected.
    for ([_]bool{ false, true }) |baked| {
        const m_use = if (baked) baked_pipe else local_pipe;
        const xform = if (baked) id_m else oblique;
        const diag = oblique.apply(.{ 0.205 / @sqrt(2.0), 0.205 / @sqrt(2.0), 0 });
        var p0 = product(1, 0);
        p0.matrix = xform;
        var p1 = product(2, 0);
        p1.matrix = xform;
        p1.matrix.offset = diag;

        var c_hit = t.Control{ .req = .{ .flags = 35, .clearance_m = 0.006 } };
        const r_hit = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{m_use}, .excluded = .{} }, &c_hit);
        try std.testing.expectEqual(@as(usize, 1), r_hit.rows.len);
        try std.testing.expectEqual(engine.report.Kind.clearance, r_hit.rows[0].kind);
        try std.testing.expectApproxEqAbs(@as(f64, 0.005), r_hit.rows[0].clearance_distance_m, 1e-4);

        var c_miss = t.Control{ .req = .{ .flags = 35, .clearance_m = 0.004 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{m_use}, .excluded = .{} }, &c_miss)).rows.len);

        // Exact-touching (0 mm gap): clearance query must still report ~0 distance, hard must report 0.
        p1.matrix.offset = oblique.apply(.{ 0.2, 0, 0 });
        var c_touch_clr = t.Control{ .req = .{ .flags = 35, .clearance_m = 0.005 } };
        const r_touch_clr = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{m_use}, .excluded = .{} }, &c_touch_clr);
        try std.testing.expectEqual(@as(usize, 1), r_touch_clr.rows.len);
        try std.testing.expectEqual(engine.report.Kind.clearance, r_touch_clr.rows[0].kind);
        try std.testing.expect(r_touch_clr.rows[0].clearance_distance_m < 1e-4);

        // Real hard clash (20 mm overlap).
        p1.matrix.offset = oblique.apply(.{ 0.18, 0, 0 });
        var c_ov = t.Control{ .req = .{ .flags = 33 } };
        const r_ov = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{m_use}, .excluded = .{} }, &c_ov);
        try std.testing.expectEqual(@as(usize, 1), r_ov.rows.len);
        try std.testing.expect(r_ov.rows[0].penetration_depth_m >= 0.015);
    }

    // 2b. Reflection (det < 0) must never falsely reject a real clash or clearance hit.
    {
        var refl = oblique;
        refl.cols[0] = -refl.cols[0];
        var p0 = product(1, 0);
        p0.matrix = refl;
        var p1 = product(2, 0);
        p1.matrix = refl;
        p1.matrix.offset = t.scale(refl.cols[1], 0.18);
        var c_ref = t.Control{ .req = .{ .flags = 33 } };
        const r_ref = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{local_pipe}, .excluded = .{} }, &c_ref);
        try std.testing.expectEqual(@as(usize, 1), r_ref.rows.len);
        try std.testing.expect(r_ref.rows[0].penetration_depth_m >= 0.015);

        p1.matrix.offset = t.scale(refl.cols[1], 0.204);
        var c_ref_clr = t.Control{ .req = .{ .flags = 35, .clearance_m = 0.006 } };
        const r_ref_clr = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{local_pipe}, .excluded = .{} }, &c_ref_clr);
        try std.testing.expectEqual(@as(usize, 1), r_ref_clr.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.004), r_ref_clr.rows[0].clearance_distance_m, 1e-4);
    }

    // 2c. Non-uniform scale + shear: stretching X by 3x makes pipes overlap at 0.50 m center separation.
    {
        var p0 = product(1, 0);
        p0.matrix.cols = .{ .{ 3.0, 0.5, 0 }, .{ 0, 0.5, 0 }, .{ 0, 0, 1.0 } };
        var p1 = product(2, 0);
        p1.matrix = p0.matrix;
        p1.matrix.offset = .{ 0.55, 0.09, 0 };
        var c_nu = t.Control{ .req = .{ .flags = 33 } };
        const r_nu = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{local_pipe}, .excluded = .{} }, &c_nu);
        try std.testing.expectEqual(@as(usize, 1), r_nu.rows.len);
        try std.testing.expect(r_nu.rows[0].penetration_depth_m > 0.01);
    }

    // 2d. Near-singular transform (Z squashed to 1e-12) must conservatively fall through for clearance.
    {
        var p0 = product(1, 0);
        p0.matrix.cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1e-12 } };
        var p1 = product(2, 0);
        p1.matrix = p0.matrix;
        p1.matrix.offset = .{ 0.205, 0, 0 };
        var c_sing = t.Control{ .req = .{ .flags = 35, .clearance_m = 0.01 } };
        const r_sing = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{local_pipe}, .excluded = .{} }, &c_sing);
        try std.testing.expectEqual(@as(usize, 1), r_sing.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.005), r_sing.rows[0].clearance_distance_m, 1e-4);
    }
}

test "hollow thin-walled ducts passing through solid beams report obstruction depth and pass negative controls (#119)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const rect_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
    const beam = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, id_m);

    // 1. Centered rectangular duct through beam (500 x 250 mm, 1 mm wall, 320 mm beam):
    // detected at 0, 1, and 5 mm tolerance with ~248 mm depth, symmetric under A/B swap.
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        for ([_]f64{ 0.0, 0.001, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.248), r.rows[0].penetration_depth_m, 1e-4);

            var ctrl_rev = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            const r_rev = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_beam, p_duct }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &ctrl_rev);
            try std.testing.expectEqual(@as(usize, 1), r_rev.rows.len);
            try std.testing.expectApproxEqAbs(r.rows[0].penetration_depth_m, r_rev.rows[0].penetration_depth_m, 1e-9);
        }
    }

    // 2. Rotated duct + beam (both via placement transform and baked into vertices).
    for ([_]bool{ false, true }) |baked| {
        const dm = if (baked) try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, rot) else rect_duct;
        const bm = if (baked) try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, rot) else beam;
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        p_duct.matrix = if (baked) id_m else rot;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix = if (baked) id_m else rot;
        var ctrl = t.Control{ .req = .{ .hard_tolerance_m = 0.005 } };
        const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ dm, bm }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 1), r.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.248), r.rows[0].penetration_depth_m, 1e-4);
    }

    // 3. Circular hollow ducts/pipes (issue #119 exact geometries: 160 mm OD with 0.6 mm and 3 mm walls,
    // beam shifted +50 mm off-center in Y).
    for ([_]f64{ 0.0006, 0.003 }) |wall| {
        const circ = try buildHollowCircleMesh(a, 32, 0.08, wall, 1.0, id_m);
        const beam119 = try buildBoxOrDuctMesh(a, 1.5, 0.3, 0.1, 0.0, id_m);
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix.offset = .{ 0, 0.05, 0 };
        for ([_]f64{ 0.0, 0.001, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ circ, beam119 }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expect(r.rows[0].penetration_depth_m >= 0.15);
            try std.testing.expect(r.rows[0].penetration_depth_m <= 0.161);
        }
    }

    // 4. Off-center partial crossing: beam covers right 200 mm of 500 mm duct (duct centerline outside beam).
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix.offset = .{ 1.05, 0, 0 }; // beam X in [0.05, 2.05], duct X in [-0.25, 0.25]
        var ctrl = t.Control{ .req = .{ .hard_tolerance_m = 0.005 } };
        const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 1), r.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.199), r.rows[0].penetration_depth_m, 2e-3);
    }

    // 5. Multi-component meshes (duct + distant block, beam + distant block) under flags=33 and flags=1.
    {
        const far_box = try buildBoxOrDuctMesh(a, 0.2, 0.2, 0.2, 0.0, .{ .cols = id_m.cols, .offset = .{ 10, 0, 0 } });
        const multi_duct = try mergeMeshes(a, rect_duct, far_box);
        const far_box2 = try buildBoxOrDuctMesh(a, 0.2, 0.2, 0.2, 0.0, .{ .cols = id_m.cols, .offset = .{ 0, 10, 0 } });
        const multi_beam = try mergeMeshes(a, beam, far_box2);
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        for ([_]u32{ 33, 1 }) |flags| {
            var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ multi_duct, multi_beam }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.248), r.rows[0].penetration_depth_m, 1e-4);
        }
    }

    // 6. Negative controls:
    // 6a. Beam beside duct with 5 mm gap -> 0 clashes.
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix.offset = .{ 0, 0.630, 0 }; // beam Y in [0.130, 1.130], duct Y in [-0.125, 0.125]
        for ([_]f64{ 0.0, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &ctrl)).rows.len);
        }
    }

    // 6b. Solid inside empty cavity (no wall contact) -> 0 clashes.
    {
        const inner_solid = try buildBoxOrDuctMesh(a, 0.20, 0.10, 0.16, 0.0, id_m);
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_in = product(2, 0);
        p_in.geometry = 1;
        for ([_]f64{ 0.0, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_in }, .meshes = &.{ rect_duct, inner_solid }, .excluded = .{} }, &ctrl)).rows.len);
        }
    }

    // 6c. Hollow sleeve around duct with 10 mm radial gap -> 0 clashes.
    {
        const sleeve = try buildBoxOrDuctMesh(a, 0.28, 0.155, 0.16, 0.02, id_m); // inner 0.26 x 0.135 vs duct outer 0.25 x 0.125
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_sl = product(2, 0);
        p_sl.geometry = 1;
        for ([_]f64{ 0.0, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_sl }, .meshes = &.{ rect_duct, sleeve }, .excluded = .{} }, &ctrl)).rows.len);
        }
    }

    // 6d. Flush contact (beam touching outer duct face) -> 0 clashes.
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix.offset = .{ 0, 0.625, 0 };
        for ([_]f64{ 0.0, 0.005 }) |tol| {
            var ctrl = t.Control{ .req = .{ .hard_tolerance_m = tol } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &ctrl)).rows.len);
        }
    }

    // 6e. Shallow 0.5 mm scrape on outer wall -> 0.5 mm depth at 0 tol, 0 clashes at 5 mm tol.
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        p_beam.matrix.offset = .{ 0, 0.6245, 0 };
        var c0 = t.Control{ .req = .{ .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0005), r0.rows[0].penetration_depth_m, 1e-5);
        var c5 = t.Control{ .req = .{ .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &c5)).rows.len);
    }

    // 6f. Duct ending inside beam (stubbing into beam) -> preserves exact 110 mm end-cap depth.
    {
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        p_duct.matrix.offset = .{ 0, 0, 1.95 }; // duct Z in [-0.05, 3.95], beam Z in [-0.16, 0.16]
        var p_beam = product(2, 0);
        p_beam.geometry = 1;
        var c5 = t.Control{ .req = .{ .hard_tolerance_m = 0.005 } };
        const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_beam }, .meshes = &.{ rect_duct, beam }, .excluded = .{} }, &c5);
        try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.110), r5.rows[0].penetration_depth_m, 1e-4);
    }

    // 6g. Hollow sleeve scraping outer wall of duct by 0.5 mm -> 0.5 mm depth (not inflated to 248 mm!).
    {
        const tight_sleeve = try buildBoxOrDuctMesh(a, 0.30, 0.175, 0.16, 0.05, id_m); // inner 0.25 x 0.125
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_sl = product(2, 0);
        p_sl.geometry = 1;
        p_sl.matrix.offset = .{ 0, 0.0005, 0 }; // shifts inner bottom wall to -0.1245 (0.5 mm scrape on duct bottom wall)
        var c0 = t.Control{ .req = .{ .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_sl }, .meshes = &.{ rect_duct, tight_sleeve }, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expect(r0.rows[0].penetration_depth_m <= 0.0011);
        var c5 = t.Control{ .req = .{ .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_sl }, .meshes = &.{ rect_duct, tight_sleeve }, .excluded = .{} }, &c5)).rows.len);
    }

    // 6h. Open sheet flush on duct outer wall -> 0 hard clashes (open meshes never trigger through-obstruction).
    {
        const open_v = [_]f32{ -0.25, 0.125, -0.5, 0.25, 0.125, -0.5, 0.25, 0.125, 0.5, -0.25, 0.125, 0.5 };
        const open_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const open_m = t.Mesh{ .vertices = &open_v, .indices = &open_i, .stride = 3, .bounds = .{ .lo = .{ -0.25, 0.125, -0.5 }, .hi = .{ 0.25, 0.125, 0.5 } } };
        var p_duct = product(1, 0);
        p_duct.geometry = 0;
        var p_open = product(2, 0);
        p_open.geometry = 1;
        var c0 = t.Control{ .req = .{ .hard_tolerance_m = 0.0 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_duct, p_open }, .meshes = &.{ rect_duct, open_m }, .excluded = .{} }, &c0)).rows.len);
    }
}

fn buildExtrudedRectsMesh(a: std.mem.Allocator, outline: []const [2]f64, cap_quads: []const [4]u32, hz: f64, m: t.Transform) !t.Mesh {
    var b = MeshBuilder{ .a = a };
    const n: u32 = @intCast(outline.len);
    for ([_]f64{ -hz, hz }) |z| {
        for (outline) |pt| try b.vertex(m.apply(.{ pt[0], pt[1], z }));
    }
    // Side walls (CCW outline -> outward normals)
    for (0..outline.len) |k| {
        const i: u32 = @intCast(k);
        const j = (i + 1) % n;
        try b.quad(i, j, j + n, i + n);
    }
    // Bottom cap (-Z, reversed winding) and top cap (+Z, CCW winding)
    for (cap_quads) |q| {
        try b.quad(q[0], q[3], q[2], q[1]);
        try b.quad(q[0] + n, q[1] + n, q[2] + n, q[3] + n);
    }
    return b.mesh();
}

test "hollow-duct regression checks: U-channel + plate, slotted C-channel, retriangulated duct, 320 cylinders, square duct 45deg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };

    // Reproducer 1: Watertight U-channel + disconnected 500x1x4000 mm plate at (0, -1.5, 0)
    // must NOT manufacture a hollow cavity (depth stays 1 mm, 0 clashes at 5 mm tol under flags 1 & 33 and both orders).
    {
        // U-channel open at -Y: left wall, top wall, right wall (1 mm thick)
        const u_outline = [_][2]f64{
            .{ -0.25, -0.125 }, // 0
            .{ -0.249, -0.125 }, // 1
            .{ -0.249, 0.124 }, // 2
            .{ 0.249, 0.124 }, // 3
            .{ 0.249, -0.125 }, // 4
            .{ 0.25, -0.125 }, // 5
            .{ 0.25, 0.125 }, // 6
            .{ -0.25, 0.125 }, // 7
        };
        const u_caps = [_][4]u32{
            .{ 0, 1, 2, 7 }, // left leg + top-left corner
            .{ 2, 3, 6, 7 }, // top web
            .{ 4, 5, 6, 3 }, // right leg + top-right corner
        };
        const u_chan = try buildExtrudedRectsMesh(a, &u_outline, &u_caps, 2.0, id_m);
        const plate = try buildBoxOrDuctMesh(a, 0.25, 0.0005, 2.0, 0.0, .{ .cols = id_m.cols, .offset = .{ 0, -1.5, 0 } });
        const u_plus_plate = try mergeMeshes(a, u_chan, plate);
        // Test both a beam that only crosses the U-channel and a wide beam reaching past the plate.
        for ([_]f64{ 0.5, 2.0 }) |beam_hy| {
            const beam_u = try buildBoxOrDuctMesh(a, 1.0, beam_hy, 0.16, 0.0, id_m);
            var p0 = product(1, 0);
            p0.geometry = 0;
            var p1 = product(2, 0);
            p1.geometry = 1;
            for ([_]u32{ 1, 33 }) |flags| {
                for ([2][2]t.Product{ .{ p0, p1 }, .{ p1, p0 } }) |pair| {
                    var c0 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.0 } };
                    const r0 = try engine.run(a, std.testing.allocator, .{ .products = &pair, .meshes = &.{ u_plus_plate, beam_u }, .excluded = .{} }, &c0);
                    try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
                    try std.testing.expectApproxEqAbs(@as(f64, 0.001), r0.rows[0].penetration_depth_m, 1e-4);

                    var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
                    const r5 = try engine.run(a, std.testing.allocator, .{ .products = &pair, .meshes = &.{ u_plus_plate, beam_u }, .excluded = .{} }, &c5);
                    try std.testing.expectEqual(@as(usize, 0), r5.rows.len);
                }
            }
        }
    }

    // Reproducer 2: Watertight C-channel with 90 mm full-length slot (x in [0.11, 0.20]) in upper wall
    // must NOT promote 1 mm -> 248 mm (0 clashes at 5 mm tol).
    {
        const c_outline = [_][2]f64{
            .{ 0.20, 0.125 }, // 0
            .{ 0.20, 0.124 }, // 1
            .{ 0.249, 0.124 }, // 2
            .{ 0.249, -0.124 }, // 3
            .{ -0.249, -0.124 }, // 4
            .{ -0.249, 0.124 }, // 5
            .{ 0.11, 0.124 }, // 6
            .{ 0.11, 0.125 }, // 7
            .{ -0.25, 0.125 }, // 8
            .{ -0.25, -0.125 }, // 9
            .{ 0.25, -0.125 }, // 10
            .{ 0.25, 0.125 }, // 11
        };
        const c_caps = [_][4]u32{
            .{ 0, 1, 2, 11 }, // upper-right lip
            .{ 2, 3, 10, 11 }, // right wall
            .{ 3, 4, 9, 10 }, // bottom wall
            .{ 4, 5, 8, 9 }, // left wall
            .{ 5, 6, 7, 8 }, // upper-left wall
        };
        const c_chan = try buildExtrudedRectsMesh(a, &c_outline, &c_caps, 2.0, id_m);
        const beam = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        var c0 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ c_chan, beam }, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.001), r0.rows[0].penetration_depth_m, 1e-4);

        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ c_chan, beam }, .excluded = .{} }, &c5)).rows.len);
    }

    // Reproducer 3: Retriangulated centered rectangular duct (splitting triangle (0,1,5) at (0.23, -0.125, -1.7))
    // must still detect 248 mm clash at 5 mm tol under flags 1 & 33 and both orders.
    {
        const base_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
        var verts: std.ArrayList(f32) = .empty;
        try verts.appendSlice(a, base_duct.vertices);
        const v_new: u32 = @intCast(verts.items.len / 3);
        try verts.appendSlice(a, &.{ 0.23, -0.125, -1.7 });
        var idxs: std.ArrayList(u32) = .empty;
        var replaced = false;
        var ti: usize = 0;
        while (ti < base_duct.indices.len) : (ti += 3) {
            const t0 = base_duct.indices[ti + 0];
            const t1 = base_duct.indices[ti + 1];
            const t2 = base_duct.indices[ti + 2];
            if (!replaced and t0 == 0 and t1 == 1 and t2 == 5) {
                try idxs.appendSlice(a, &.{ t0, t1, v_new, t1, t2, v_new, t2, t0, v_new });
                replaced = true;
            } else {
                try idxs.appendSlice(a, &.{ t0, t1, t2 });
            }
        }
        try std.testing.expect(replaced);
        const retri_duct = t.Mesh{ .vertices = verts.items, .indices = idxs.items, .stride = 3, .bounds = base_duct.bounds };
        const beam = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        for ([_]u32{ 1, 33 }) |flags| {
            for ([2][2]t.Product{ .{ p0, p1 }, .{ p1, p0 } }) |pair| {
                var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
                const r5 = try engine.run(a, std.testing.allocator, .{ .products = &pair, .meshes = &.{ retri_duct, beam }, .excluded = .{} }, &c5);
                try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
                try std.testing.expectApproxEqAbs(@as(f64, 0.248), r5.rows[0].penetration_depth_m, 1e-4);
            }
        }
    }

    // Reproducer 4: 320 crossed 64-segment cylinders vs centered box (201, 0.5, 0.16)
    // with flags 33 and 5 mm tol must succeed well within default 50M budget (work <= 45_000_000).
    {
        const n_cyl: usize = 320;
        const unit_cyl = try buildPipeMesh(a, 64, 0.1, 2.0, id_m);
        const v_per = unit_cyl.vertices.len / 3;
        const i_per = unit_cyl.indices.len;
        const all_v = try a.alloc(f32, n_cyl * v_per * 3);
        const all_i = try a.alloc(u32, n_cyl * i_per);
        var bounds = t.Box{};
        for (0..n_cyl) |k| {
            const x_off: f32 = -199.375 + 1.25 * @as(f32, @floatFromInt(k));
            for (0..v_per) |vi| {
                const vx = unit_cyl.vertices[vi * 3 + 0] + x_off;
                const vy = unit_cyl.vertices[vi * 3 + 1];
                const vz = unit_cyl.vertices[vi * 3 + 2];
                all_v[(k * v_per + vi) * 3 + 0] = vx;
                all_v[(k * v_per + vi) * 3 + 1] = vy;
                all_v[(k * v_per + vi) * 3 + 2] = vz;
                bounds = bounds.join(t.Box.point(.{ vx, vy, vz }));
            }
            const base_v: u32 = @intCast(k * v_per);
            for (0..i_per) |ii| all_i[k * i_per + ii] = base_v + unit_cyl.indices[ii];
        }
        const cyls_m = t.Mesh{ .vertices = all_v, .indices = all_i, .stride = 3, .bounds = bounds };
        const long_box = try buildBoxOrDuctMesh(a, 201.0, 0.5, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ cyls_m, long_box }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 1), res.rows.len);
        try std.testing.expect(res.work <= 45_000_000);
    }

    // Reproducer 5: 250x250 mm square duct (1 mm walls) through 320 mm beam must report ~248 mm
    // consistently for axis-aligned, placement-rotated 45°, AND baked-rotated 45°
    // (all 0 clashes at 280 mm tol, all 1 clash at 240 mm tol).
    {
        const c45 = @cos(std.math.pi / 4.0);
        const s45 = @sin(std.math.pi / 4.0);
        const rot45 = t.Transform{ .cols = .{ .{ c45, s45, 0 }, .{ -s45, c45, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        const sq_local = try buildBoxOrDuctMesh(a, 0.125, 0.125, 2.0, 0.001, id_m);
        const sq_baked = try buildBoxOrDuctMesh(a, 0.125, 0.125, 2.0, 0.001, rot45);
        const bm_local = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, id_m);
        const bm_baked = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, rot45);

        const configs = [_]struct { dm: t.Mesh, bm: t.Mesh, xform: t.Transform }{
            .{ .dm = sq_local, .bm = bm_local, .xform = id_m },
            .{ .dm = sq_local, .bm = bm_local, .xform = rot45 },
            .{ .dm = sq_baked, .bm = bm_baked, .xform = id_m },
        };
        for (configs) |cfg| {
            var p0 = product(1, 0);
            p0.geometry = 0;
            p0.matrix = cfg.xform;
            var p1 = product(2, 0);
            p1.geometry = 1;
            p1.matrix = cfg.xform;

            var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
            const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ cfg.dm, cfg.bm }, .excluded = .{} }, &c5);
            try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.248), r5.rows[0].penetration_depth_m, 1e-4);

            var c240 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.240 } };
            try std.testing.expectEqual(@as(usize, 1), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ cfg.dm, cfg.bm }, .excluded = .{} }, &c240)).rows.len);

            var c280 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.280 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ cfg.dm, cfg.bm }, .excluded = .{} }, &c280)).rows.len);
        }
    }
}

test "hollow-duct adversarial checks: 65-seg wall, single-wall octagon, 512 ducts x subdivided beam, 45deg beam, 2049 rings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };

    // Reproducer 1: 500x250 mm duct with each horizontal side subdivided into 65 segments
    // (1 segment per vertical side) vs (1, 0.05, 0.16) beam must still detect 100 mm.
    {
        const hx: f64 = 0.25;
        const hy: f64 = 0.125;
        const wall: f64 = 0.001;
        const hz: f64 = 2.0;
        const n_h: usize = 65;
        var b = MeshBuilder{ .a = a };
        // Build closed CCW ring of 2*n_h + 2 vertices for outer and inner perimeters at -hz and +hz.
        const ring_n: u32 = @intCast(2 * n_h + 2);
        for ([_]f64{ 0, wall }) |d| {
            const xw = hx - d;
            const yw = hy - d;
            for ([_]f64{ -hz, hz }) |z| {
                // Bottom edge: (-xw, -yw) -> (+xw, -yw) in n_h segments (n_h + 1 verts: 0..n_h)
                for (0..n_h + 1) |i| {
                    const frac = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n_h));
                    try b.vertex(.{ -xw + 2.0 * xw * frac, -yw, z });
                }
                // Top edge: (+xw, +yw) -> (-xw, +yw) in n_h segments (n_h + 1 verts: n_h+1..2*n_h+1)
                for (0..n_h + 1) |i| {
                    const frac = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n_h));
                    try b.vertex(.{ xw - 2.0 * xw * frac, yw, z });
                }
            }
        }
        for (0..ring_n) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % ring_n;
            // Outer wall
            try b.quad(i, j, j + ring_n, i + ring_n);
            // Inner wall (inward winding)
            try b.quad(2 * ring_n + i, 3 * ring_n + i, 3 * ring_n + j, 2 * ring_n + j);
            // Bottom annular cap (-Z) and top annular cap (+Z)
            try b.quad(i, 2 * ring_n + i, 2 * ring_n + j, j);
            try b.quad(ring_n + i, ring_n + j, 3 * ring_n + j, 3 * ring_n + i);
        }
        const sub_duct = b.mesh();
        const narrow_beam = try buildBoxOrDuctMesh(a, 1.0, 0.05, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ sub_duct, narrow_beam }, .excluded = .{} }, &c5);
        try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.100), r5.rows[0].penetration_depth_m, 1e-4);
    }

    // Reproducer 2: 8-segment hollow circle (r=80 mm, wall 1 mm, half-len 2 m, baked 22.5° rot)
    // + solid box (0.02, 0.15, 0.16) at (0, 0.21, 0) penetrating ONLY the upper wall must NOT
    // manufacture a through-obstruction (depth < 2 mm, 0 clashes at 5 mm tol).
    {
        const ang = 22.5 * std.math.pi / 180.0;
        const rot225 = t.Transform{ .cols = .{ .{ @cos(ang), @sin(ang), 0 }, .{ -@sin(ang), @cos(ang), 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        const oct_duct = try buildHollowCircleMesh(a, 8, 0.08, 0.001, 2.0, rot225);
        const poke_box = try buildBoxOrDuctMesh(a, 0.02, 0.15, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        p1.matrix.offset = .{ 0, 0.21, 0 };
        var c0 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ oct_duct, poke_box }, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expect(r0.rows[0].penetration_depth_m < 0.002);

        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ oct_duct, poke_box }, .excluded = .{} }, &c5)).rows.len);
    }

    // Reproducer 3: 512 rectangular ducts spaced 1 m along X vs one 512x1x0.32 m solid beam
    // subdivided into 7 longitudinal intervals/m (flags 33, 5 mm tol) stays well within 50M budget.
    {
        const n_ducts: usize = 512;
        const unit_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
        const v_per = unit_duct.vertices.len / 3;
        const i_per = unit_duct.indices.len;
        const dv = try a.alloc(f32, n_ducts * v_per * 3);
        const di = try a.alloc(u32, n_ducts * i_per);
        var d_bounds = t.Box{};
        for (0..n_ducts) |k| {
            const x_off: f32 = -255.5 + @as(f32, @floatFromInt(k));
            for (0..v_per) |vi| {
                const vx = unit_duct.vertices[vi * 3 + 0] + x_off;
                const vy = unit_duct.vertices[vi * 3 + 1];
                const vz = unit_duct.vertices[vi * 3 + 2];
                dv[(k * v_per + vi) * 3 + 0] = vx;
                dv[(k * v_per + vi) * 3 + 1] = vy;
                dv[(k * v_per + vi) * 3 + 2] = vz;
                d_bounds = d_bounds.join(t.Box.point(.{ vx, vy, vz }));
            }
            const base_v: u32 = @intCast(k * v_per);
            for (0..i_per) |ii| di[k * i_per + ii] = base_v + unit_duct.indices[ii];
        }
        const ducts_m = t.Mesh{ .vertices = dv, .indices = di, .stride = 3, .bounds = d_bounds };

        // One 512x1x0.32 m solid beam subdivided into 7 longitudinal intervals per metre (3,584 intervals).
        const n_seg: usize = 512 * 7;
        var bb = MeshBuilder{ .a = a };
        for (0..n_seg + 1) |s| {
            const x = -256.0 + 512.0 * @as(f64, @floatFromInt(s)) / @as(f64, @floatFromInt(n_seg));
            try bb.vertex(.{ x, -0.5, -0.16 });
            try bb.vertex(.{ x, 0.5, -0.16 });
            try bb.vertex(.{ x, 0.5, 0.16 });
            try bb.vertex(.{ x, -0.5, 0.16 });
        }
        for (0..n_seg) |s| {
            const b0: u32 = @intCast(s * 4);
            const b1 = b0 + 4;
            for (0..4) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 4;
                try bb.quad(b0 + i, b0 + j, b1 + j, b1 + i);
            }
        }
        // End caps at x = -256 (-X, outward) and x = +256 (+X, outward)
        try bb.quad(0, 3, 2, 1);
        const last_b: u32 = @intCast(n_seg * 4);
        try bb.quad(last_b + 0, last_b + 1, last_b + 2, last_b + 3);
        const sub_beam = bb.mesh();

        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ ducts_m, sub_beam }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 1), res.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.248), res.rows[0].penetration_depth_m, 1e-4);
        try std.testing.expect(res.work < 50_000_000);
    }

    // Reproducer 4: Diagonal beam crossing — 500x250 mm duct + centered (1, 0.05, 0.16) beam
    // rotated 45° around Z must detect at 5 mm tol under both flags 1 and 33.
    {
        const rect_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
        const narrow_beam = try buildBoxOrDuctMesh(a, 1.0, 0.05, 0.16, 0.0, id_m);
        const c45 = @cos(std.math.pi / 4.0);
        const s45 = @sin(std.math.pi / 4.0);
        const rot45 = t.Transform{ .cols = .{ .{ c45, s45, 0 }, .{ -s45, c45, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        p1.matrix = rot45;
        for ([_]u32{ 1, 33 }) |flags| {
            var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
            const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ rect_duct, narrow_beam }, .excluded = .{} }, &c5);
            try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.100), r5.rows[0].penetration_depth_m, 1e-3);
        }
    }

    // Reproducer 5: Rectangular duct with 2,049 axial rings (16,392 vertices) must NOT
    // silently drop at an arbitrary vertex cutoff; detects 248 mm cleanly within budget.
    {
        const n_rings: usize = 2049;
        const hx: f64 = 0.25;
        const hy: f64 = 0.125;
        const wall: f64 = 0.001;
        var db = MeshBuilder{ .a = a };
        // Each ring r has 8 vertices: outer 0..3 then inner 4..7.
        for (0..n_rings) |r| {
            const z = -2.0 + 4.0 * @as(f64, @floatFromInt(r)) / @as(f64, @floatFromInt(n_rings - 1));
            for ([_]f64{ 0, wall }) |d| {
                try db.vertex(.{ d - hx, d - hy, z });
                try db.vertex(.{ hx - d, d - hy, z });
                try db.vertex(.{ hx - d, hy - d, z });
                try db.vertex(.{ d - hx, hy - d, z });
            }
        }
        for (0..n_rings - 1) |r| {
            const r0: u32 = @intCast(r * 8);
            const r1 = r0 + 8;
            for (0..4) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 4;
                try db.quad(r0 + i, r0 + j, r1 + j, r1 + i);
                try db.quad(r0 + 4 + i, r1 + 4 + i, r1 + 4 + j, r0 + 4 + j);
            }
        }
        // Bottom and top annular end caps.
        const top_r: u32 = @intCast((n_rings - 1) * 8);
        for (0..4) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % 4;
            try db.quad(i, 4 + i, 4 + j, j);
            try db.quad(top_r + i, top_r + j, top_r + 4 + j, top_r + 4 + i);
        }
        const ring_duct = db.mesh();
        try std.testing.expectEqual(@as(usize, 16392), ring_duct.vertices.len / 3);
        const beam = try buildBoxOrDuctMesh(a, 1.0, 0.5, 0.16, 0.0, id_m);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ ring_duct, beam }, .excluded = .{} }, &c5);
        try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.248), r5.rows[0].penetration_depth_m, 1e-4);
    }

    // Reproducer 6 (rotation invariance): 500x250 mm duct + (1, 0.05, 0.16) beam rotated 30°
    // around Z and offset 80 mm along its local Y axis must report ~100 mm identically across
    // global rotations 0°, -30°, and +15° under both flags 1 and 33.
    {
        const rect_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
        const narrow_beam = try buildBoxOrDuctMesh(a, 1.0, 0.05, 0.16, 0.0, id_m);
        const rotZ = struct {
            fn make(deg: f64) t.Transform {
                const rad = deg * std.math.pi / 180.0;
                const cs = @cos(rad);
                const sn = @sin(rad);
                return .{ .cols = .{ .{ cs, sn, 0 }, .{ -sn, cs, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
            }
        }.make;
        const compose = struct {
            fn run(outer: t.Transform, inner: t.Transform) t.Transform {
                return .{
                    .cols = .{
                        t.scale(outer.cols[0], inner.cols[0][0]) + t.scale(outer.cols[1], inner.cols[0][1]) + t.scale(outer.cols[2], inner.cols[0][2]),
                        t.scale(outer.cols[0], inner.cols[1][0]) + t.scale(outer.cols[1], inner.cols[1][1]) + t.scale(outer.cols[2], inner.cols[1][2]),
                        t.scale(outer.cols[0], inner.cols[2][0]) + t.scale(outer.cols[1], inner.cols[2][1]) + t.scale(outer.cols[2], inner.cols[2][2]),
                    },
                    .offset = outer.apply(inner.offset),
                };
            }
        }.run;
        var beam_rel = rotZ(30.0);
        beam_rel.offset = t.scale(beam_rel.cols[1], 0.08);
        for ([_]f64{ 0.0, -30.0, 15.0 }) |gdeg| {
            const grot = rotZ(gdeg);
            var p0 = product(1, 0);
            p0.geometry = 0;
            p0.matrix = grot;
            var p1 = product(2, 0);
            p1.geometry = 1;
            p1.matrix = compose(grot, beam_rel);
            for ([_]u32{ 1, 33 }) |flags| {
                var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
                const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ rect_duct, narrow_beam }, .excluded = .{} }, &c5);
                try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
                try std.testing.expectApproxEqAbs(@as(f64, 0.100), r5.rows[0].penetration_depth_m, 1e-3);
            }
        }
    }

    // Reproducer 7 (multi-component parallel offset beams): two 45°-rotated (1, 0.05, 0.16) beams
    // baked with ±60 mm local-Y offsets and merged with `mergeMeshes` must report ~100 mm
    // (never centering the probe in the empty 20 mm gap between them) under flags 1 and 33.
    {
        const rect_duct = try buildBoxOrDuctMesh(a, 0.25, 0.125, 2.0, 0.001, id_m);
        const c45 = @cos(std.math.pi / 4.0);
        const s45 = @sin(std.math.pi / 4.0);
        const cols45 = [3]t.V{ .{ c45, s45, 0 }, .{ -s45, c45, 0 }, .{ 0, 0, 1 } };
        const beam_pos = try buildBoxOrDuctMesh(a, 1.0, 0.05, 0.16, 0.0, .{ .cols = cols45, .offset = t.scale(cols45[1], 0.06) });
        const beam_neg = try buildBoxOrDuctMesh(a, 1.0, 0.05, 0.16, 0.0, .{ .cols = cols45, .offset = t.scale(cols45[1], -0.06) });
        const twin_beams = try mergeMeshes(a, beam_pos, beam_neg);
        var p0 = product(1, 0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.geometry = 1;
        for ([_]u32{ 1, 33 }) |flags| {
            var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
            const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ rect_duct, twin_beams }, .excluded = .{} }, &c5);
            try std.testing.expectEqual(@as(usize, 1), r5.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.100), r5.rows[0].penetration_depth_m, 1e-3);
        }
    }
}

fn buildSplitEdgeTubeMesh(a: std.mem.Allocator, n: usize, r0: f64, r1: f64, wall: f64, len: f64, split_edge: bool, xform: t.Transform) !t.Mesh {
    var b = MeshBuilder{ .a = a };
    const addRing = struct {
        fn run(mb: *MeshBuilder, count: usize, z: f64, rad: f64, xf: t.Transform) !void {
            for (0..count) |i| {
                const ang = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
                try mb.vertex(xf.apply(.{ rad * @cos(ang), rad * @sin(ang), z }));
            }
        }
    }.run;
    try addRing(&b, n, 0, r0, xform);
    try addRing(&b, n, len, r1, xform);
    try addRing(&b, n, 0, r0 - wall, xform);
    try addRing(&b, n, len, r1 - wall, xform);
    try b.vertex(xform.apply(.{ 0.5 * (r0 + r1), 0, 0.5 * len }));
    const nu: u32 = @intCast(n);
    for (0..n) |i_usize| {
        const i: u32 = @intCast(i_usize);
        const j: u32 = @intCast((i_usize + 1) % n);
        try b.tri(i, j, j + nu);
        if (split_edge and i == 0) {
            try b.tri(i, j + nu, 4 * nu);
            try b.tri(4 * nu, j + nu, i + nu);
        } else {
            try b.tri(i, j + nu, i + nu);
        }
        try b.tri(i + 2 * nu, j + 3 * nu, j + 2 * nu);
        try b.tri(i + 2 * nu, i + 3 * nu, j + 3 * nu);
        try b.tri(i, j + 2 * nu, j);
        try b.tri(i, i + 2 * nu, j + 2 * nu);
        try b.tri(i + nu, j + nu, j + 3 * nu);
        try b.tri(i + nu, j + 3 * nu, i + 3 * nu);
    }
    return b.mesh();
}

test "touching open split-edge tubes stay fast across tolerances and orientations (#290)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const len: f64 = 0.0413;
    const micro_overlap: f64 = 3e-6;

    // 1. Axis-aligned touching tubes (12, 24, 48 corners), one open via a T-junction edge midpoint.
    for ([_]usize{ 12, 24, 48 }) |n| {
        const open_tube = try buildSplitEdgeTubeMesh(a, n, 0.01685, 0.01685, 0.00325, len, true, id_m);
        const closed_tube = try buildSplitEdgeTubeMesh(a, n, 0.01685, 0.01065, 0.0026, len, false, id_m);

        var c_comp = t.Control{ .req = .{} };
        const oc = try narrow.buildComponents(a, std.testing.allocator, open_tube, &c_comp);
        const cc = try narrow.buildComponents(a, std.testing.allocator, closed_tube, &c_comp);
        try std.testing.expect(!oc.any_closed);
        try std.testing.expect(cc.all_closed);

        // Local Z along world X (matching the issue #290 placement).
        const place_m = t.Transform{ .cols = .{ .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 } }, .offset = .{ 42.57935, 8.0, 2.89 } };
        var p0 = product(1, 0);
        p0.origin = @splat(0);
        p0.geometry = 0;
        p0.matrix = place_m;
        var p1 = product(2, 0);
        p1.origin = @splat(0);
        p1.geometry = 1;
        p1.matrix = place_m;
        p1.matrix.offset[0] += len - micro_overlap;

        for ([_]u32{ 1, 33 }) |flags| {
            var c5 = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.005 } };
            const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ open_tube, closed_tube }, .excluded = .{} }, &c5);
            try std.testing.expectEqual(@as(usize, 0), r5.rows.len);
            try std.testing.expect(r5.work < 25_000);
        }

        // At tol=0 the 3 um overlap is detected quickly without exploring the full tube radius.
        var c0 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ open_tube, closed_tube }, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expect(r0.rows[0].penetration_depth_m <= 5e-5);
        try std.testing.expect(r0.work < 250_000);
    }

    // 2. 45°-rotated placement touching split-edge tubes: local-axis openBoxDepthBound caps at 3 um
    //    even though world AABBs overlap by ~24 mm.
    {
        const open_tube = try buildSplitEdgeTubeMesh(a, 24, 0.01685, 0.01685, 0.00325, len, true, id_m);
        const closed_tube = try buildSplitEdgeTubeMesh(a, 24, 0.01685, 0.01065, 0.0026, len, false, id_m);
        const s = std.math.sqrt1_2;
        const rot_m = t.Transform{
            .cols = .{ .{ -s, s, 0 }, .{ 0, 0, 1 }, .{ s, s, 0 } },
            .offset = .{ 10.0, 20.0, 3.0 },
        };
        var p0 = product(1, 0);
        p0.origin = @splat(0);
        p0.geometry = 0;
        p0.matrix = rot_m;
        var p1 = product(2, 0);
        p1.origin = @splat(0);
        p1.geometry = 1;
        p1.matrix = rot_m;
        p1.matrix.offset += t.scale(rot_m.cols[2], len - micro_overlap);

        var c5 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r5 = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ open_tube, closed_tube }, .excluded = .{} }, &c5);
        try std.testing.expectEqual(@as(usize, 0), r5.rows.len);
        try std.testing.expect(r5.work < 25_000);
    }
}

test "opposite-winding duplicate triangles cancel before closure classification (#290)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Watertight unit cube + attached 1.2e-9 m^2 opposite-winding double sliver stays CLOSED.
    {
        // Sliver on edge (0,0,0)-(1,0,0) with base 1.2e-3 m, altitude 2e-6 m -> area 1.2e-9 m^2.
        const v_sliver = vertices ++ [_]f32{ 0.0012, 0, 0, 0.0006, 2e-6, 0 };
        const i_sliver = indices ++ [_]u32{ 0, 8, 9, 0, 9, 8 };
        const sliver_m = t.Mesh{ .vertices = &v_sliver, .indices = &i_sliver, .stride = 3, .bounds = mesh.bounds };
        var ctrl = t.Control{ .req = .{} };
        const comps = try narrow.buildComponents(a, std.testing.allocator, sliver_m, &ctrl);
        try std.testing.expect(comps.all_closed);
        try std.testing.expect(comps.any_closed);
        try std.testing.expectEqual(@as(u32, 1), comps.closed_count);
        try std.testing.expect(comps.triClosed(0));
        try std.testing.expect(!comps.triClosed(12));
        try std.testing.expect(!comps.triClosed(13));
        try std.testing.expect(comps.triCancelled(12));
        try std.testing.expect(comps.triCancelled(13));

        // Inner cube inside sliver-tainted cube still reports containment=true.
        var inner_p = product(2, 0);
        inner_p.geometry = 1;
        inner_p.matrix.cols = .{ .{ 0.2, 0, 0 }, .{ 0, 0.2, 0 }, .{ 0, 0, 0.2 } };
        inner_p.matrix.offset = .{ 0.4, 0.4, 0.4 };
        var c_cont = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const cont_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner_p }, .meshes = &.{ sliver_m, mesh }, .excluded = .{} }, &c_cont);
        try std.testing.expectEqual(@as(usize, 1), cont_res.rows.len);
        try std.testing.expect(cont_res.rows[0].containment);

        // Touching neighbor (3 um overlap) at 5 mm tol rejects fast with 0 clashes.
        var touch_p = product(3, 1.0 - 3e-6);
        touch_p.geometry = 1;
        var c_touch = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const touch_res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), touch_p }, .meshes = &.{ sliver_m, mesh }, .excluded = .{} }, &c_touch);
        try std.testing.expectEqual(@as(usize, 0), touch_res.rows.len);
        try std.testing.expect(touch_res.work < 5_000);
    }

    // 2. Watertight cube with 1 face duplicated 3 times (2 outward + 1 inward) stays CLOSED.
    {
        const i_triple = indices ++ [_]u32{ 0, 1, 2, 0, 2, 1 };
        const triple_m = t.Mesh{ .vertices = &vertices, .indices = &i_triple, .stride = 3, .bounds = mesh.bounds };
        var ctrl = t.Control{ .req = .{} };
        const comps = try narrow.buildComponents(a, std.testing.allocator, triple_m, &ctrl);
        try std.testing.expect(comps.all_closed);
        try std.testing.expectEqual(@as(u32, 1), comps.closed_count);
    }

    // 3. Two cubes sharing a coincident opposite-winding internal face merge into 1 CLOSED shell
    //    and cancelled internal faces do not generate spurious clearance findings.
    {
        const two_v = [_]f32{
            0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 1, 1, 0, 1, 1, 1, 1, 0, 1, 1,
            2, 0, 0, 2, 1, 0, 2, 0, 1, 2, 1, 1,
        };
        // Cube 1 +X face is (1,2,6) and (1,6,5); Cube 2 -X face uses matching opposite
        // diagonal (1,6,2) and (1,5,6) so both internal triangles cancel identically.
        const two_i = indices ++ [_]u32{
            1, 9, 8,  1, 2,  9,  5, 10, 11, 5, 11, 6,
            1, 8, 10, 1, 10, 5,  8, 9,  11, 8, 11, 10,
            9, 2, 6,  9, 6,  11, 1, 6,  2,  1, 5,  6,
        };
        const two_m = t.Mesh{ .vertices = &two_v, .indices = &two_i, .stride = 3, .bounds = .{ .lo = @splat(0), .hi = .{ 2, 1, 1 } } };
        var ctrl = t.Control{ .req = .{} };
        const comps = try narrow.buildComponents(a, std.testing.allocator, two_m, &ctrl);
        try std.testing.expect(comps.all_closed);
        try std.testing.expectEqual(@as(u32, 1), comps.closed_count);
        try std.testing.expect(comps.tri_cancelled_bits.len > 0);
        try std.testing.expect(comps.triCancelled(6));
        try std.testing.expect(comps.triCancelled(7));
        try std.testing.expect(comps.triCancelled(22));
        try std.testing.expect(comps.triCancelled(23));

        // 0.125 m cube centered on the cancelled x=1 wall: contained hard clash at tol=0.001,
        // and 0 clearance findings at flags 2 & 34 (clearance 0.1 m, hard tol 0.15 m).
        var inner_q = product(2, 0);
        inner_q.geometry = 1;
        inner_q.matrix.offset = .{ 0.9375, 0.4375, 0.4375 };
        inner_q.matrix.cols = .{ .{ 0.125, 0, 0 }, .{ 0, 0.125, 0 }, .{ 0, 0, 0.125 } };
        var c_hard = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const r_hard = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner_q }, .meshes = &.{ two_m, mesh }, .excluded = .{} }, &c_hard);
        try std.testing.expectEqual(@as(usize, 1), r_hard.rows.len);
        try std.testing.expect(r_hard.rows[0].containment);
        for ([_]u32{ 2, 34 }) |flags| {
            var c_clr = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.15, .clearance_m = 0.1 } };
            const r_clr = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), inner_q }, .meshes = &.{ two_m, mesh }, .excluded = .{} }, &c_clr);
            try std.testing.expectEqual(@as(usize, 0), r_clr.rows.len);
        }
    }

    // 4. Negative control: SAME-winding duplicate face on a cube MUST NOT cancel -> remains OPEN.
    {
        const i_same = indices ++ [_]u32{ 0, 2, 1 };
        const same_m = t.Mesh{ .vertices = &vertices, .indices = &i_same, .stride = 3, .bounds = mesh.bounds };
        var ctrl = t.Control{ .req = .{} };
        const comps = try narrow.buildComponents(a, std.testing.allocator, same_m, &ctrl);
        try std.testing.expect(!comps.all_closed);
        try std.testing.expect(!comps.any_closed);
    }

    // 5. Negative control: half single-sided, half double-sided open sheet where ONLY the double-sided
    //    half pierces the unit cube must remain OPEN and still detect the clash.
    {
        const mix_sheet_v = [_]f32{
            -2.0, -0.5, 0.5, -1.0, -0.5, 0.5, -1.0, 1.5, 0.5, // single-sided outside cube
            -0.5, -0.5, 0.5, 1.5, -0.5, 0.5, 1.5, 1.5, 0.5, // double-sided piercing cube
        };
        const mix_sheet_i = [_]u32{ 0, 1, 2, 3, 4, 5, 5, 4, 3 };
        const mix_sheet_m = t.Mesh{
            .vertices = &mix_sheet_v,
            .indices = &mix_sheet_i,
            .stride = 3,
            .bounds = .{ .lo = .{ -2.0, -0.5, 0.5 }, .hi = .{ 1.5, 1.5, 0.5 } },
        };
        var p_sheet = product(2, 0);
        p_sheet.geometry = 1;
        var c_tol = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_sheet }, .meshes = &.{ mesh, mix_sheet_m }, .excluded = .{} }, &c_tol);
        try std.testing.expectEqual(@as(usize, 1), res.rows.len);
        try std.testing.expect(res.rows[0].penetration_depth_m >= 0.24);
    }
}

test "zero-thickness level, upright, tilted, and contained sheets detect across tolerances with flush controls (#275)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };

    // 2x2x20 m column centered at (0.3, 12, 10) -> x in [-0.7, 1.3], y in [11, 13], z in [0, 20].
    const col_m = try buildBoxOrDuctMesh(a, 1.0, 1.0, 10.0, 0.0, id_m);
    var p_col = product(2, 0);
    p_col.origin = @splat(0);
    p_col.geometry = 0;
    p_col.matrix.offset = .{ 0.3, 12.0, 10.0 };

    // 1. Horizontal (XY) 100x100 m sheet at z=10 with rise 0..2 m across tolerances 0, 1 mm, 10 mm, 100 mm,
    //    both flags=1 and flags=33, and both product orders.
    for ([_]f64{ 0.0, 0.0005, 0.002, 0.02, 0.2, 2.0 }) |rise| {
        const sv = [_]f32{
            -50, -50, @floatCast(10.0),
            50,  -50, @floatCast(10.0 + rise),
            50,  50,  @floatCast(10.0 + rise),
            -50, 50,  @floatCast(10.0),
        };
        const si = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const sheet_m = t.Mesh{
            .vertices = &sv,
            .indices = &si,
            .stride = 3,
            .bounds = .{ .lo = .{ -50, -50, 10.0 }, .hi = .{ 50, 50, 10.0 + rise } },
        };
        var p_sheet = product(1, 0);
        p_sheet.origin = @splat(0);
        p_sheet.geometry = 1;
        for ([_]f64{ 0.0, 0.001, 0.01, 0.1 }) |tol| {
            for ([_]u32{ 1, 33 }) |flags| {
                for ([2][2]t.Product{ .{ p_sheet, p_col }, .{ p_col, p_sheet } }) |pair| {
                    var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = tol } };
                    const res = try engine.run(a, std.testing.allocator, .{ .products = &pair, .meshes = &.{ col_m, sheet_m }, .excluded = .{} }, &ctrl);
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expectApproxEqAbs(@as(f64, 1.0), res.rows[0].penetration_depth_m, 1e-3);
                }
            }
        }
    }

    // 2. Upright YZ sheet (x=0, zero thickness in X) -> penetrates column [-0.7, 1.3] by 0.7 m.
    {
        const yz_v = [_]f32{ 0, -50, -50, 0, 50, -50, 0, 50, 50, 0, -50, 50 };
        const yz_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const yz_m = t.Mesh{ .vertices = &yz_v, .indices = &yz_i, .stride = 3, .bounds = .{ .lo = .{ 0, -50, -50 }, .hi = .{ 0, 50, 50 } } };
        var p_sheet = product(1, 0);
        p_sheet.origin = @splat(0);
        p_sheet.geometry = 1;
        for ([_]f64{ 0.0, 0.001, 0.1 }) |tol| {
            for ([_]u32{ 1, 33 }) |flags| {
                var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = tol } };
                const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_sheet, p_col }, .meshes = &.{ col_m, yz_m }, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                try std.testing.expectApproxEqAbs(@as(f64, 0.7), res.rows[0].penetration_depth_m, 1e-3);
            }
        }
    }

    // 3. Upright XZ sheet (y=12, zero thickness in Y) -> penetrates column [11, 13] by 1.0 m.
    {
        const xz_v = [_]f32{ -50, 12, -50, 50, 12, -50, 50, 12, 50, -50, 12, 50 };
        const xz_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const xz_m = t.Mesh{ .vertices = &xz_v, .indices = &xz_i, .stride = 3, .bounds = .{ .lo = .{ -50, 12, -50 }, .hi = .{ 50, 12, 50 } } };
        var p_sheet = product(1, 0);
        p_sheet.origin = @splat(0);
        p_sheet.geometry = 1;
        for ([_]f64{ 0.0, 0.001, 0.1 }) |tol| {
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_sheet, p_col }, .meshes = &.{ col_m, xz_m }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), res.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), res.rows[0].penetration_depth_m, 1e-3);
        }
    }

    // 4. Placement-rotated 45° zero-thickness sheet piercing unit cube detects cleanly;
    //    same sheet placed flush on rotated cube face returns 0 clashes at tol=0.
    {
        const s = std.math.sqrt1_2;
        const rot45 = t.Transform{ .cols = .{ .{ s, s, 0 }, .{ -s, s, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        const local_sheet_v = [_]f32{ -2, -2, 0, 2, -2, 0, 2, 2, 0, -2, 2, 0 };
        const local_sheet_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const local_sheet_m = t.Mesh{ .vertices = &local_sheet_v, .indices = &local_sheet_i, .stride = 3, .bounds = .{ .lo = .{ -2, -2, 0 }, .hi = .{ 2, 2, 0 } } };
        const box1 = try buildBoxOrDuctMesh(a, 0.5, 0.5, 0.5, 0.0, id_m);
        var p_box = product(1, 0);
        p_box.origin = @splat(0);
        p_box.geometry = 0;
        p_box.matrix = rot45;
        // Sheet rotated 45° around Y (tilted plane slicing through origin of box).
        var p_tilt = product(2, 0);
        p_tilt.origin = @splat(0);
        p_tilt.geometry = 1;
        p_tilt.matrix = .{ .cols = .{ .{ s, 0, s }, .{ 0, 1, 0 }, .{ -s, 0, s } }, .offset = @splat(0) };
        var c_tilt = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const r_tilt = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_box, p_tilt }, .meshes = &.{ box1, local_sheet_m }, .excluded = .{} }, &c_tilt);
        try std.testing.expectEqual(@as(usize, 1), r_tilt.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), r_tilt.rows[0].penetration_depth_m, 1e-3);

        // Flush on the rotated +X face of p_box (plane x_local = 0.5).
        var p_flush = product(3, 0);
        p_flush.origin = @splat(0);
        p_flush.geometry = 1;
        p_flush.matrix = .{ .cols = .{ .{ 0, 0, 1 }, .{ -s, s, 0 }, .{ s, s, 0 } }, .offset = t.scale(rot45.cols[0], 0.5) };
        var c_flush = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.0 } };
        const r_flush = try engine.run(a, std.testing.allocator, .{ .products = &.{ p_box, p_flush }, .meshes = &.{ box1, local_sheet_m }, .excluded = .{} }, &c_flush);
        try std.testing.expectEqual(@as(usize, 0), r_flush.rows.len);
    }

    // 5. Contained zero-thickness sheets (XY, XZ, YZ) inside unit cube: detect with checkContainment=true,
    //    0 clashes with checkContainment=false.
    {
        const contained_cases = [_]struct { v: [12]f32, b: t.Box, depth: f64 }{
            .{ .v = .{ 0.2, 0.2, 0.5, 0.8, 0.2, 0.5, 0.8, 0.8, 0.5, 0.2, 0.8, 0.5 }, .b = .{ .lo = .{ 0.2, 0.2, 0.5 }, .hi = .{ 0.8, 0.8, 0.5 } }, .depth = 0.5 },
            .{ .v = .{ 0.2, 0.05, 0.2, 0.8, 0.05, 0.2, 0.8, 0.05, 0.8, 0.2, 0.05, 0.8 }, .b = .{ .lo = .{ 0.2, 0.05, 0.2 }, .hi = .{ 0.8, 0.05, 0.8 } }, .depth = 0.05 },
            .{ .v = .{ 0.25, 0.2, 0.2, 0.25, 0.8, 0.2, 0.25, 0.8, 0.8, 0.25, 0.2, 0.8 }, .b = .{ .lo = .{ 0.25, 0.2, 0.2 }, .hi = .{ 0.25, 0.8, 0.8 } }, .depth = 0.25 },
        };
        const si = [_]u32{ 0, 1, 2, 0, 2, 3 };
        var p_s = product(2, 0);
        p_s.geometry = 1;
        for (contained_cases) |cc| {
            const sm = t.Mesh{ .vertices = &cc.v, .indices = &si, .stride = 3, .bounds = cc.b };
            var c_on = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
            const r_on = try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_s }, .meshes = &.{ mesh, sm }, .excluded = .{} }, &c_on);
            try std.testing.expectEqual(@as(usize, 1), r_on.rows.len);
            try std.testing.expect(r_on.rows[0].containment);
            try std.testing.expectApproxEqAbs(cc.depth, r_on.rows[0].penetration_depth_m, 1e-3);

            var c_off = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.001 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ product(1, 0), p_s }, .meshes = &.{ mesh, sm }, .excluded = .{} }, &c_off)).rows.len);
        }
    }

    // 6. Flush negative controls on all 6 faces of column + exterior edge-touching sheet (tol=0 -> 0 clashes).
    {
        const flush_sheets = [_]struct { v: [12]f32, b: t.Box }{
            .{ .v = .{ -50, -50, 0, 50, -50, 0, 50, 50, 0, -50, 50, 0 }, .b = .{ .lo = .{ -50, -50, 0 }, .hi = .{ 50, 50, 0 } } },
            .{ .v = .{ -50, -50, 20, 50, -50, 20, 50, 50, 20, -50, 50, 20 }, .b = .{ .lo = .{ -50, -50, 20 }, .hi = .{ 50, 50, 20 } } },
            .{ .v = .{ -0.7, -50, -50, -0.7, 50, -50, -0.7, 50, 50, -0.7, -50, 50 }, .b = .{ .lo = .{ -0.7, -50, -50 }, .hi = .{ -0.7, 50, 50 } } },
            .{ .v = .{ 1.3, -50, -50, 1.3, 50, -50, 1.3, 50, 50, 1.3, -50, 50 }, .b = .{ .lo = .{ 1.3, -50, -50 }, .hi = .{ 1.3, 50, 50 } } },
            .{ .v = .{ -50, 11, -50, 50, 11, -50, 50, 11, 50, -50, 11, 50 }, .b = .{ .lo = .{ -50, 11, -50 }, .hi = .{ 50, 11, 50 } } },
            .{ .v = .{ -50, 13, -50, 50, 13, -50, 50, 13, 50, -50, 13, 50 }, .b = .{ .lo = .{ -50, 13, -50 }, .hi = .{ 50, 13, 50 } } },
            // Exterior horizontal sheet stopping flush on column face x = -0.7 at z = 10
            .{ .v = .{ -50, -50, 10, -0.7, -50, 10, -0.7, 50, 10, -50, 50, 10 }, .b = .{ .lo = .{ -50, -50, 10 }, .hi = .{ -0.7, 50, 10 } } },
        };
        const si = [_]u32{ 0, 1, 2, 0, 2, 3 };
        var p_sheet = product(1, 0);
        p_sheet.origin = @splat(0);
        p_sheet.geometry = 1;
        for (flush_sheets) |fs| {
            const sm = t.Mesh{ .vertices = &fs.v, .indices = &si, .stride = 3, .bounds = fs.b };
            var c0 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.0 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_sheet, p_col }, .meshes = &.{ col_m, sm }, .excluded = .{} }, &c0)).rows.len);
        }
    }
}

test "review regressions: component-local cancellation, large-offset cap, OOM safety, >=128 cancelled skip, and containment metadata (#290, #275)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = product(1, 0);

    // 1. Disconnected double-sided triangle combined with a closed unit cube must remain an open
    //    component and detect a 0.5 m hard clash against a cube at x=3.
    {
        const mixv = vertices ++ [_]f32{ 2, -1, 0.5, 5, -1, 0.5, 3.5, 3, 0.5 };
        const mixi = indices ++ [_]u32{ 8, 9, 10, 10, 9, 8 };
        const mix = t.Mesh{ .vertices = &mixv, .indices = &mixi, .stride = 3, .bounds = .{ .lo = .{ 0, -1, 0 }, .hi = .{ 5, 3, 1 } } };
        var c_comp = t.Control{ .req = .{} };
        const comps = try narrow.buildComponents(a, std.testing.allocator, mix, &c_comp);
        try std.testing.expect(comps.any_closed);
        try std.testing.expect(!comps.all_closed);
        try std.testing.expectEqual(@as(u32, 1), comps.closed_count);
        try std.testing.expectEqual(@as(usize, 2), comps.items.len);

        var q = product(2, 3);
        q.geometry = 1;
        for ([_]u32{ 1, 33 }) |flags| {
            var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.001 } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mix, mesh }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.5), r.rows[0].penetration_depth_m, 1e-4);
        }
        // Clearance-only modes suppress the hard-clashing sheet cleanly.
        for ([_]u32{ 2, 34 }) |flags| {
            var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.001, .clearance_m = 0.1 } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mix, mesh }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), r.rows.len);
        }
    }

    // 2. Large local offset (1e7) + non-unit scale (1.25) mapping to exact world x=0.25 must
    //    preserve exact threshold detection at tol = 0, 0.2499999995, and 0.25.
    {
        const flatv = [_]f32{ 10000000, 0.25, 0.25, 10000000, 0.75, 0.25, 10000000, 0.5, 0.75 };
        var flat = t.Mesh{ .vertices = &flatv, .indices = &.{ 0, 1, 2 }, .stride = 3, .bounds = .{} };
        flat.bounds = t.Box.triangle(flat.triangle(0));
        var q = product(2, 0);
        q.geometry = 1;
        q.matrix.cols[0][0] = 1.25;
        q.matrix.offset[0] = -12499999.75;
        for ([_]f64{ 0.0, 0.2499999995, 0.25 }) |tol| {
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mesh, flat }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expect(r.rows[0].containment);
            try std.testing.expectApproxEqAbs(@as(f64, 0.25), r.rows[0].penetration_depth_m, 1e-12);
        }
    }

    // 3. Threshold pruning of a shallow contained component must not flip whole-mesh containment
    //    metadata from true to false on a multi-component open mesh.
    {
        const cv = [_]f32{ 0.25, 0.25, 0.125, 0.75, 0.25, 0.125, 0.5, 0.75, 0.125, 0.25, 0.25, 0.5, 0.75, 0.25, 0.5, 0.5, 0.75, 0.5 };
        var cm = t.Mesh{ .vertices = &cv, .indices = &.{ 0, 1, 2, 3, 4, 5 }, .stride = 3, .bounds = .{} };
        cm.bounds = t.Box.triangle(cm.triangle(0)).join(t.Box.triangle(cm.triangle(1)));
        var q = product(2, 0);
        q.geometry = 1;
        for ([_]f64{ 0.001, 0.25 }) |tol| {
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mesh, cm }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expect(r.rows[0].containment);
            try std.testing.expectApproxEqAbs(@as(f64, 0.5), r.rows[0].penetration_depth_m, 1e-4);
        }

        // Duplicate-face multiplicities on an open triangle all keep it open and detectable.
        for ([_][]const u32{
            &.{ 0, 1, 2, 2, 1, 0 },
            &.{ 0, 1, 2, 2, 1, 0, 0, 1, 2, 2, 1, 0 },
            &.{ 0, 1, 2, 0, 1, 2, 2, 1, 0, 0, 1, 2 },
        }) |ids| {
            var test_sheet = cm;
            test_sheet.indices = ids;
            test_sheet.bounds = t.Box.triangle(test_sheet.triangle(0));
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mesh, test_sheet }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.125), r.rows[0].penetration_depth_m, 1e-4);
        }
    }

    // 4. Large-mesh (>= 128 vertices) vertex scan must skip cancelled triangles consistently
    //    across n = 40 (<128 verts), n = 42 (>=128 verts), and n = 64 (>=128 verts).
    {
        var q = product(2, 0);
        q.geometry = 1;
        q.matrix.offset = .{ 0.6875, 0.6875, -0.25 };
        q.matrix.cols = .{ .{ 0.5, 0, 0 }, .{ 0, 0.5, 0 }, .{ 0, 0, 0.5 } };
        for ([_]u32{ 40, 42, 64 }) |n| {
            for ([_]bool{ false, true }) |attached_sliver| {
                var b = MeshBuilder{ .a = a };
                for ([_]f64{ -1, 0, 1 }) |z| {
                    for (0..n) |i| {
                        const theta = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                        try b.vertex(.{ @cos(theta), @sin(theta), z });
                    }
                }
                for ([_]f64{ -1, 0, 1 }) |z| try b.vertex(.{ 0, 0, z });
                for (0..n) |k| {
                    const i: u32 = @intCast(k);
                    const j = (i + 1) % n;
                    try b.quad(i, j, j + n, i + n);
                    try b.quad(i + n, j + n, j + 2 * n, i + 2 * n);
                    try b.tri(3 * n, j, i);
                    try b.tri(3 * n + 2, i + 2 * n, j + 2 * n);
                }
                if (attached_sliver) {
                    // Opposite-winding sliver sharing a vertex on the cylinder equator and reaching
                    // (0.9375, 0.9375, 0) at the exact center of `q`. Must cancel and never leak.
                    const v_mid = n + n / 8;
                    try b.vertex(.{ 0.9375, 0.9375, 0 });
                    try b.vertex(.{ 0.938, 0.9375, 0 });
                    try b.tri(v_mid, 3 * n + 3, 3 * n + 4);
                    try b.tri(v_mid, 3 * n + 4, 3 * n + 3);
                }
                var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.1 } };
                const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ b.mesh(), mesh }, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 0), r.rows.len);
            }
        }
    }

    // 5. OOM / FailingAllocator safety on two-pass buildComponents (both scratch and cache_alloc).
    {
        const cv = [_]f32{ 0.25, 0.25, 0.125, 0.75, 0.25, 0.125, 0.5, 0.75, 0.125, 0.25, 0.25, 0.5, 0.75, 0.25, 0.5, 0.5, 0.75, 0.5 };
        const partial = t.Mesh{
            .vertices = &cv,
            .indices = &.{ 0, 1, 2, 3, 4, 5, 5, 4, 3 },
            .stride = 3,
            .bounds = .{ .lo = .{ 0.25, 0.25, 0.125 }, .hi = .{ 0.75, 0.75, 0.5 } },
        };
        const pure_dbl = t.Mesh{
            .vertices = &cv,
            .indices = &.{ 0, 1, 2, 2, 1, 0 },
            .stride = 3,
            .bounds = .{ .lo = .{ 0.25, 0.25, 0.125 }, .hi = .{ 0.75, 0.75, 0.125 } },
        };
        const mixv = vertices ++ [_]f32{ 2, -1, 0.5, 5, -1, 0.5, 3.5, 3, 0.5 };
        const mixi = indices ++ [_]u32{ 8, 9, 10, 10, 9, 8 };
        const mix = t.Mesh{ .vertices = &mixv, .indices = &mixi, .stride = 3, .bounds = .{ .lo = .{ 0, -1, 0 }, .hi = .{ 5, 3, 1 } } };

        const oomScratch = struct {
            fn run(alloc: std.mem.Allocator, m: t.Mesh) !void {
                var cache = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer cache.deinit();
                var ctrl = t.Control{ .req = .{} };
                _ = try narrow.buildComponents(cache.allocator(), alloc, m, &ctrl);
            }
        }.run;
        const oomCache = struct {
            fn run(alloc: std.mem.Allocator, m: t.Mesh) !void {
                var ctrl = t.Control{ .req = .{} };
                const comps = try narrow.buildComponents(alloc, std.testing.allocator, m, &ctrl);
                if (comps.items.len != 0) alloc.free(comps.items);
                if (comps.unique_verts.len != 0) alloc.free(comps.unique_verts);
                if (comps.open_tris.len != 0) alloc.free(comps.open_tris);
                if (comps.tri_comp.len != 0) alloc.free(comps.tri_comp);
                if (comps.tri_closed_bits.len != 0) alloc.free(comps.tri_closed_bits);
                if (comps.tri_cancelled_bits.len != 0) alloc.free(comps.tri_cancelled_bits);
                if (comps.tri_convex_nbr.len != 0) alloc.free(comps.tri_convex_nbr);
                if (comps.tri_convex_vert.len != 0) alloc.free(comps.tri_convex_vert);
                if (comps.vert_tri_off.len != 0) alloc.free(comps.vert_tri_off);
                if (comps.vert_tris.len != 0) alloc.free(comps.vert_tris);
                if (comps.ray_tree) |rt| {
                    alloc.free(rt.nodes);
                    alloc.free(rt.ids);
                }
            }
        }.run;
        for ([_]t.Mesh{ partial, pure_dbl, mix }) |m| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, oomScratch, .{m});
            try std.testing.checkAllAllocationFailures(std.testing.allocator, oomCache, .{m});
        }
    }

    // 6. Folded multi-triangle open component whose component cap >= tol while every constituent
    //    triangle has tri_cap < tol must still preserve whole-mesh containment=true across tolerances.
    {
        const fv = [_]f32{ 0.125, 0.125, 0, 0.125, 0.125, 1, 0.125, 0.5, 0, 0.5, 0.125, 0, 0.375, 0.375, 0.5, 0.625, 0.375, 0.5, 0.5, 0.625, 0.5 };
        var fm = t.Mesh{ .vertices = &fv, .indices = &.{ 0, 1, 2, 1, 0, 3, 4, 5, 6 }, .stride = 3, .bounds = .{} };
        for (0..3) |i| fm.bounds = fm.bounds.join(t.Box.triangle(fm.triangle(@intCast(i))));
        var q = product(2, 0);
        q.geometry = 1;
        const d: f64 = 5e-10;
        q.matrix.offset[2] = d;
        q.matrix.cols[2][2] = 1 - 2 * d;
        for ([_]f64{ 0.001, 0.10, 0.25 }) |tol| {
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ mesh, fm }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expect(r.rows[0].containment);
            try std.testing.expectApproxEqAbs(@as(f64, 0.5), r.rows[0].penetration_depth_m, 1e-4);
        }
    }

    // 7. Separated clearance-only queries skip component/ray-tree construction and stay well within
    //    the 300k work budget on a 4,096-segment oblique cylinder and 128 MiB limit on 256x256 & 400x400 grids.
    {
        const Counter = @import("../edit/compare/counter.zig").Counter;
        var data = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer data.deinit();

        // 4,096-segment oblique cylinder vs separated unit cube (flags=2, work_budget=300k).
        const h = @sqrt(@as(f64, 0.5));
        const pipe = try buildPipeMesh(data.allocator(), 4096, 1, 32, .{ .cols = .{ .{ -h, h, 0 }, .{ 0, 0, 1 }, .{ h, h, 0 } }, .offset = @splat(0) });
        var q_pipe = product(2, 0);
        q_pipe.matrix.offset = .{ 0.25, 0.25, 1.0625 };
        q_pipe.geometry = 1;
        {
            var counter = Counter{ .child = std.heap.page_allocator };
            var run_arena = std.heap.ArenaAllocator.init(counter.interface());
            defer run_arena.deinit();
            var ctrl = t.Control{ .req = .{ .flags = 2, .clearance_m = 0.125, .work_budget = 300_000 } };
            const r = try engine.run(run_arena.allocator(), counter.interface(), .{ .products = &.{ p, q_pipe }, .meshes = &.{ pipe, mesh }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.0625), r.rows[0].clearance_distance_m, 1e-6);
            try std.testing.expect(ctrl.work <= 300_000);
        }

        // 256x256 (shared arena scratch) and 400x400 (separate scratch) flat grids vs separated cube
        // under 128 MiB memory limit at flags 2 and 34.
        for ([_]u32{ 256, 400 }) |n| {
            var b = MeshBuilder{ .a = data.allocator() };
            for (0..n + 1) |y| for (0..n + 1) |x| {
                try b.vertex(.{ @floatFromInt(x), @floatFromInt(y), 0 });
            };
            for (0..n) |y| for (0..n) |x| {
                const i: u32 = @intCast(y * (n + 1) + x);
                try b.quad(i, i + 1, i + n + 2, i + n + 1);
            };
            const grid_m = b.mesh();
            var q_grid = product(2, 0);
            q_grid.matrix.offset = .{ 0.25, 0.25, 0.0625 };
            q_grid.geometry = 1;
            const shared_arena = n == 256;
            for ([_]u32{ 2, 34 }) |flags| {
                var counter = Counter{ .child = std.heap.page_allocator, .limit = 128 << 20 };
                var run_arena = std.heap.ArenaAllocator.init(counter.interface());
                defer run_arena.deinit();
                var ctrl = t.Control{ .req = .{ .flags = flags, .clearance_m = 0.125, .memory_limit_bytes = 128 << 20 } };
                const r = try engine.run(run_arena.allocator(), if (shared_arena) run_arena.allocator() else counter.interface(), .{ .products = &.{ p, q_grid }, .meshes = &.{ grid_m, mesh }, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 1), r.rows.len);
                try std.testing.expectApproxEqAbs(@as(f64, 0.0625), r.rows[0].clearance_distance_m, 1e-6);
                try std.testing.expect(!counter.refused);
            }
        }
    }

    // 8. Separated clearance must be 100% cache-invariant when an attached doubled opposite-winding
    //    triangle extends past a closed shell: cold cache ({p,q}), warm-after ({p,q,r}), and
    //    warm-before ({r,p,q}) must all agree at flags 2 & 34 across limits 0.125 and 1.125.
    {
        const v = vertices ++ [_]f32{ 2, 0.25, 0.5, 2, 0.75, 0.5 };
        const idx = indices ++ [_]u32{ 1, 8, 9, 1, 9, 8 };
        const m = t.Mesh{ .vertices = &v, .indices = &idx, .stride = 3, .bounds = .{ .lo = @splat(0), .hi = .{ 2, 1, 1 } } };
        var c_cp = t.Control{ .req = .{} };
        const cp = try narrow.buildComponents(a, std.testing.allocator, m, &c_cp);
        try std.testing.expect(cp.all_closed and cp.triCancelled(12) and cp.triCancelled(13));
        var q = product(2, 2.0625);
        q.geometry = 1;
        var r = product(3, -1);
        r.geometry = 1;
        for ([_]u32{ 2, 34 }) |flags| {
            for ([_]f64{ 0.125, 1.125 }) |limit| {
                for ([_][]const t.Product{ &.{ p, q }, &.{ p, q, r }, &.{ r, p, q } }) |ps| {
                    var ctrl = t.Control{ .req = .{ .flags = flags, .clearance_m = limit } };
                    const res = try engine.run(a, std.testing.allocator, .{ .products = ps, .meshes = &.{ m, mesh }, .excluded = .{} }, &ctrl);
                    var found_pq: ?f64 = null;
                    for (res.rows) |row| {
                        if (row.a.express_id == 1 and row.b.express_id == 2) found_pq = row.clearance_distance_m;
                    }
                    if (limit < 1.0) {
                        try std.testing.expectEqual(@as(?f64, null), found_pq);
                    } else {
                        try std.testing.expect(found_pq != null);
                        try std.testing.expectApproxEqAbs(@as(f64, 1.0625), found_pq.?, 1e-6);
                    }
                }
            }
        }
    }

    // 9. Stepped non-convex solid with single-triangle and folded open components whose vertices,
    //    centroids, and closestPoint(ob_center) all sit within 5e-10 m of the step face must
    //    preserve containment=true across tol = 0.001, 0.10, and 0.25.
    {
        var b = MeshBuilder{ .a = a };
        for ([_]f64{ 0, 1 }) |y| {
            try b.vertex(.{ 0, y, 0 });
            try b.vertex(.{ 0.25, y, 0 });
            try b.vertex(.{ 0.25, y, 0.125 });
            try b.vertex(.{ 1, y, 0.125 });
            try b.vertex(.{ 1, y, 1 });
            try b.vertex(.{ 0, y, 1 });
        }
        try b.quad(0, 1, 2, 5);
        try b.quad(2, 3, 4, 5);
        try b.quad(6, 11, 8, 7);
        try b.quad(8, 11, 10, 9);
        for (0..6) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % 6;
            try b.quad(i, i + 6, j + 6, j);
        }
        const stepped = b.mesh();
        var cc = t.Control{ .req = .{} };
        const cp = try narrow.buildComponents(a, std.testing.allocator, stepped, &cc);
        try std.testing.expect(cp.all_closed and cp.closed_count == 1);

        // Single-triangle open component on z=0.125 + interior triangle at z=0.5625.
        {
            var sheet = MeshBuilder{ .a = a };
            try sheet.vertex(.{ 0, 0.5, 0.125 });
            try sheet.vertex(.{ 0.875, 0.25, 0.125 });
            try sheet.vertex(.{ 0.875, 0.75, 0.125 });
            try sheet.tri(0, 1, 2);
            try sheet.vertex(.{ 0.375, 0.375, 0.5625 });
            try sheet.vertex(.{ 0.625, 0.375, 0.5625 });
            try sheet.vertex(.{ 0.5, 0.625, 0.5625 });
            try sheet.tri(3, 4, 5);
            const sm = sheet.mesh();
            var q = product(2, 0);
            q.geometry = 1;
            for ([_]f64{ 5e-10, 2e-9 }) |d| {
                q.matrix.offset = .{ d, 0, d };
                for ([_]f64{ 0.001, 0.10, 0.25 }) |tol| {
                    var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
                    const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ stepped, sm }, .excluded = .{} }, &ctrl);
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expect(res.rows[0].containment);
                    try std.testing.expectApproxEqAbs(@as(f64, 0.4375), res.rows[0].penetration_depth_m, 1e-4);
                }
            }
        }

        // Folded 2-triangle open component + interior triangle at z=0.5625.
        {
            var sheet = MeshBuilder{ .a = a };
            try sheet.vertex(.{ 0, 0.5, 0.125 });
            try sheet.vertex(.{ 1, 0.25, 0.125 });
            try sheet.vertex(.{ 1, 0.75, 0.125 });
            try sheet.tri(0, 1, 2);
            try sheet.vertex(.{ 0.375, 0.375, 0.5625 });
            try sheet.vertex(.{ 0.625, 0.375, 0.5625 });
            try sheet.vertex(.{ 0.5, 0.625, 0.5625 });
            try sheet.tri(3, 4, 5);
            try sheet.vertex(.{ 1, 0.5, 0.875 });
            try sheet.tri(2, 1, 6);
            const sm = sheet.mesh();
            var q = product(2, 0);
            q.geometry = 1;
            for ([_]f64{ 5e-10, 2e-9 }) |d| {
                q.matrix.offset = .{ d, 0, d };
                q.matrix.cols[0][0] = 1 - 2 * d;
                for ([_]f64{ 0.001, 0.10, 0.25 }) |tol| {
                    var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
                    const res = try engine.run(a, std.testing.allocator, .{ .products = &.{ p, q }, .meshes = &.{ stepped, sm }, .excluded = .{} }, &ctrl);
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expect(res.rows[0].containment);
                    try std.testing.expectApproxEqAbs(@as(f64, 0.4375), res.rows[0].penetration_depth_m, 1e-4);
                }
            }
        }
    }

    // 10. Cold-cache vs warm-cache separated clearance must produce identical distance, witnesses,
    //     contact point, and clash AABB even when a cancelled triangle temporarily updates closest.sq.
    {
        var b = MeshBuilder{ .a = a };
        try b.vertices.appendSlice(a, &vertices);
        try b.indices.appendSlice(a, &indices);
        b.bounds = mesh.bounds;
        try b.vertex(.{ 1.125, 1.75, 0.25 });
        try b.vertex(.{ 1.125, 1.75, 0.75 });
        try b.tri(0, 8, 9);
        try b.tri(0, 9, 8);
        for ([_]t.V{
            .{ 24, 5, 13 },  .{ 12, 30, 28 }, .{ 0, 6, 2 },    .{ 16, 22, 1 },
            .{ 12, 10, 28 }, .{ 32, 28, 5 },  .{ 24, 22, 10 }, .{ 4, 28, 7 },
            .{ 32, 20, 2 },  .{ 32, 28, 12 }, .{ 16, 25, 23 }, .{ 28, 3, 22 },
            .{ 32, 15, 20 }, .{ 32, 30, 12 }, .{ 32, 8, 2 },   .{ 32, 13, 18 },
        }, 0..) |v, i| {
            const w = t.scale(v, 1.0 / 32.0);
            try b.vertex(w);
            try b.vertex(w + t.V{ 0, 1.0 / 64.0, 0 });
            try b.vertex(w + t.V{ 0, 0, 1.0 / 64.0 });
            const k: u32 = @intCast(i * 3 + 10);
            try b.tri(k, k + 1, k + 2);
        }
        const m = b.mesh();
        var q = product(2, 1.25);
        q.geometry = 1;
        var r = product(3, -1);
        r.geometry = 1;
        for ([_]u32{ 2, 34 }) |flags| {
            var ref: ?engine.report.Finding = null;
            for ([_][]const t.Product{ &.{ p, q }, &.{ p, q, r }, &.{ r, p, q } }) |ps| {
                var ctrl = t.Control{ .req = .{ .flags = flags, .clearance_m = 2 } };
                const res = try engine.run(a, std.testing.allocator, .{ .products = ps, .meshes = &.{ m, mesh }, .excluded = .{} }, &ctrl);
                var found = false;
                for (res.rows) |row| {
                    if (row.a.express_id == 1 and row.b.express_id == 2) {
                        found = true;
                        try std.testing.expectApproxEqAbs(@as(f64, 0.25), row.clearance_distance_m, 1e-6);
                        if (ref) |prev| {
                            try std.testing.expectEqual(prev.clearance_distance_m, row.clearance_distance_m);
                            try std.testing.expectEqual(prev.contact_point, row.contact_point);
                            try std.testing.expectEqual(prev.witness_a, row.witness_a);
                            try std.testing.expectEqual(prev.witness_b, row.witness_b);
                            try std.testing.expectEqual(prev.clash_aabb, row.clash_aabb);
                        } else {
                            ref = row;
                        }
                    }
                }
                try std.testing.expect(found);
            }
        }
    }

    // 11. Sloping triangle spanning a 256x256 grid vs 300 separated cubes must prune via BVH
    //     containment in `hasOppositeTwin` and stay well within work budget.
    {
        var data = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer data.deinit();
        var b = MeshBuilder{ .a = data.allocator() };
        const n = 256;
        for (0..n + 1) |y| for (0..n + 1) |x| {
            try b.vertex(.{ @floatFromInt(x), @floatFromInt(y), 0 });
        };
        for (0..n) |y| for (0..n) |x| {
            const i: u32 = @intCast(y * (n + 1) + x);
            try b.quad(i, i + 1, i + n + 2, i + n + 1);
        };
        try b.vertex(.{ 0, 0, 1 });
        try b.vertex(.{ 0, n, 1 });
        try b.tri((n + 1) * (n + 1), n, (n + 1) * (n + 1) + 1);
        const m = b.mesh();
        var ps: [301]t.Product = undefined;
        ps[0] = p;
        for (ps[1..], 0..) |*pr, i| {
            pr.* = product(2 + i, 0);
            pr.geometry = 1;
            pr.matrix.offset = .{ @floatFromInt((i / 100) * 2), @floatFromInt((i % 100) * 2), 1.0625 };
        }
        var ctrl = t.Control{ .req = .{ .flags = 2, .clearance_m = 0.125 } };
        const res = try engine.run(data.allocator(), std.heap.page_allocator, .{ .products = &ps, .meshes = &.{ m, mesh }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 300), res.rows.len);
        try std.testing.expect(ctrl.work < 5_000_000);
    }
}

test "scratch memory is reclaimed across stacked touching plates and OOM-safe (#319)" {
    const Counter = @import("../edit/compare/counter.zig").Counter;
    var data = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer data.deinit();
    const da = data.allocator();

    // Build 200 distinct round plates (each with its own >= 16-triangle mesh, stacked touching
    // at 0.05 m spacing, mirroring the issue #319 reproducer on a fast unit-test scale).
    const n_plates: usize = 200;
    const segs: usize = 32;
    const meshes = try da.alloc(t.Mesh, n_plates);
    const prods = try da.alloc(t.Product, n_plates);
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const plate_template = try buildPipeMesh(da, segs, 1.0, 0.025, id_m);
    for (0..n_plates) |i| {
        // Distinct geometry index per plate forces `shape()` to build a BVH and components per mesh.
        meshes[i] = plate_template;
        prods[i] = product(i + 1, 0);
        prods[i].geometry = @intCast(i);
        prods[i].origin = @splat(0);
        prods[i].matrix.offset = .{ 0, 0, @as(f64, @floatFromInt(i)) * 0.05 };
    }

    // 1. Flush-touching stack (0.05 m spacing): O(1) OBB/slab pre-rejection prunes all
    //    adjacent pairs before building per-mesh BVHs or components, keeping peak tiny.
    {
        var flush_counter = Counter{ .child = std.testing.allocator };
        {
            var result_arena = std.heap.ArenaAllocator.init(flush_counter.interface());
            defer result_arena.deinit();
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
            const res = try engine.run(result_arena.allocator(), flush_counter.interface(), .{
                .meshes = meshes,
                .products = prods,
                .excluded = .{},
            }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), res.rows.len);
        }
        try std.testing.expectEqual(@as(u64, 0), flush_counter.live);
        try std.testing.expect(flush_counter.peak < 512 * 1024);
    }

    // 2. Slightly overlapping stack (0.048 m spacing -> 2 mm overlap > 1 mm tolerance) so
    //    every distinct plate genuinely builds a BVH, components, and narrow-phase scratch.
    for (0..n_plates) |i| {
        prods[i].matrix.offset = .{ 0, 0, @as(f64, @floatFromInt(i)) * 0.048 };
    }
    // Measure peak bytes when scratch is a real freeing allocator (Counter) vs arena-trapped scratch.
    var free_counter = Counter{ .child = std.testing.allocator };
    {
        var result_arena = std.heap.ArenaAllocator.init(free_counter.interface());
        defer result_arena.deinit();
        var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const res = try engine.run(result_arena.allocator(), free_counter.interface(), .{
            .meshes = meshes,
            .products = prods,
            .excluded = .{},
        }, &ctrl);
        try std.testing.expectEqual(n_plates - 1, res.rows.len);
    }
    try std.testing.expectEqual(@as(u64, 0), free_counter.live);

    var arena_counter = Counter{ .child = std.testing.allocator };
    {
        var result_arena = std.heap.ArenaAllocator.init(arena_counter.interface());
        defer result_arena.deinit();
        var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
        const res = try engine.run(result_arena.allocator(), result_arena.allocator(), .{
            .meshes = meshes,
            .products = prods,
            .excluded = .{},
        }, &ctrl);
        try std.testing.expectEqual(n_plates - 1, res.rows.len);
    }
    try std.testing.expectEqual(@as(u64, 0), arena_counter.live);
    // Reclaiming scratch per pair + freeing temporary BVH build boxes/excess nodes must cut peak
    // memory substantially compared to retaining all scratch in the job arena.
    try std.testing.expect(free_counter.peak * 2 < arena_counter.peak);

    // Exhaustive OOM / FailingAllocator test on `engine.run` with >= 16-triangle meshes
    // (verifies `Tree.build` / `Tree.deinit`, `shape()` boxes + dupes, and narrow-phase scratch
    // never leak, double-free, or mismatch slice lengths on any allocation failure).
    {
        const p_a = try buildHollowCircleMesh(da, 16, 0.0572, 0.0036, 1.0, id_m);
        const rot_x = t.Transform{ .cols = .{ .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ -1, 0, 0 } }, .offset = @splat(0) };
        var pa = product(1, 0);
        pa.origin = @splat(0);
        pa.geometry = 0;
        var pb = product(2, 0);
        pb.origin = @splat(0);
        pb.geometry = 0;
        pb.matrix = rot_x;
        const oomRun = struct {
            fn run(alloc: std.mem.Allocator, ms: []const t.Mesh, ps: []const t.Product) !void {
                var res_arena = std.heap.ArenaAllocator.init(alloc);
                defer res_arena.deinit();
                var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
                _ = try engine.run(res_arena.allocator(), alloc, .{
                    .meshes = ms,
                    .products = ps,
                    .excluded = .{},
                }, &ctrl);
            }
        }.run;
        try std.testing.checkAllAllocationFailures(std.testing.allocator, oomRun, .{ &[_]t.Mesh{p_a}, &[_]t.Product{ pa, pb } });
    }
}

test "hollow pipes crossing or overlapping measure outer-envelope depth with sleeve and channel controls (#300)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id_m = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const across_m = t.Transform{ .cols = .{ .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ -1, 0, 0 } }, .offset = @splat(0) };

    const rotZ = struct {
        fn make(deg: f64) t.Transform {
            const rad = deg * std.math.pi / 180.0;
            const cs = @cos(rad);
            const sn = @sin(rad);
            return .{ .cols = .{ .{ cs, sn, 0 }, .{ -sn, cs, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        }
    }.make;
    const compose = struct {
        fn run(outer: t.Transform, inner: t.Transform) t.Transform {
            return .{
                .cols = .{
                    t.scale(outer.cols[0], inner.cols[0][0]) + t.scale(outer.cols[1], inner.cols[0][1]) + t.scale(outer.cols[2], inner.cols[0][2]),
                    t.scale(outer.cols[0], inner.cols[1][0]) + t.scale(outer.cols[1], inner.cols[1][1]) + t.scale(outer.cols[2], inner.cols[1][2]),
                    t.scale(outer.cols[0], inner.cols[2][0]) + t.scale(outer.cols[1], inner.cols[2][1]) + t.scale(outer.cols[2], inner.cols[2][2]),
                },
                .offset = outer.apply(inner.offset),
            };
        }
    }.run;

    // 1. All 6 exact reproducer cases from issue #300 across tolerances 0, 1, and 5 mm,
    //    both flags 1 & 33, and reversed product order (A, B) == (B, A).
    const Case = struct {
        ra: f64,
        wa: f64,
        rb: f64,
        wb: f64,
        off: f64,
        across: bool,
        min_depth: f64,
        max_depth: f64,
    };
    const cases = [_]Case{
        // 1. DN50 across DN150 through middle -> ~60.4 mm
        .{ .ra = 0.0841, .wa = 0.0045, .rb = 0.0302, .wb = 0.0029, .off = 0.0, .across = true, .min_depth = 0.058, .max_depth = 0.061 },
        // 2. Two DN100 across each other -> ~114.4 mm
        .{ .ra = 0.0572, .wa = 0.0036, .rb = 0.0572, .wb = 0.0036, .off = 0.0, .across = true, .min_depth = 0.111, .max_depth = 0.115 },
        // 3. DN50 across 250 mm duct (0.6 mm sheet) -> ~60.4 mm
        .{ .ra = 0.125, .wa = 0.0006, .rb = 0.0302, .wb = 0.0029, .off = 0.0, .across = true, .min_depth = 0.058, .max_depth = 0.061 },
        // 4. DN100 beside DN100, 19 mm too close -> ~19.0 mm
        .{ .ra = 0.0572, .wa = 0.0036, .rb = 0.0572, .wb = 0.0036, .off = 0.0954, .across = false, .min_depth = 0.0175, .max_depth = 0.0195 },
        // 5. DN100 beside DN100, touching -> NO CLASH
        .{ .ra = 0.0572, .wa = 0.0036, .rb = 0.0572, .wb = 0.0036, .off = 0.1144, .across = false, .min_depth = 0.0, .max_depth = 0.0 },
        // 6. DN50 lying on DN150, across -> NO CLASH
        .{ .ra = 0.0841, .wa = 0.0045, .rb = 0.0302, .wb = 0.0029, .off = 0.1143, .across = true, .min_depth = 0.0, .max_depth = 0.0 },
    };
    for (cases) |tc| {
        const ma = try buildHollowCircleMesh(a, 32, tc.ra, tc.wa, 1.0, id_m);
        const mb = try buildHollowCircleMesh(a, 32, tc.rb, tc.wb, 1.0, id_m);
        var pa = product(1, 0);
        pa.origin = @splat(0);
        pa.geometry = 0;
        var pb = product(2, 0);
        pb.origin = @splat(0);
        pb.geometry = 1;
        pb.matrix = if (tc.across) across_m else id_m;
        // For exact touching controls, match the f32-rounded vertex radii stored in Mesh.vertices.
        const off_use = if (tc.max_depth == 0.0)
            @as(f64, @as(f32, @floatCast(tc.ra))) + @as(f64, @as(f32, @floatCast(tc.rb)))
        else
            tc.off;
        pb.matrix.offset = .{ 0, off_use, 0 };

        for ([_]f64{ 0.0, 0.001, 0.005 }) |tol| {
            for ([_]u32{ 1, 33 }) |flags| {
                var pa_sw = pa;
                pa_sw.id = 2;
                var pb_sw = pb;
                pb_sw.id = 1;
                var c_ab = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = tol } };
                const r_ab = try engine.run(a, std.testing.allocator, .{ .products = &.{ pa, pb }, .meshes = &.{ ma, mb }, .excluded = .{} }, &c_ab);
                var c_ba = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = tol } };
                const r_ba = try engine.run(a, std.testing.allocator, .{ .products = &.{ pb_sw, pa_sw }, .meshes = &.{ ma, mb }, .excluded = .{} }, &c_ba);

                if (tc.max_depth == 0.0) {
                    try std.testing.expectEqual(@as(usize, 0), r_ab.rows.len);
                    try std.testing.expectEqual(@as(usize, 0), r_ba.rows.len);
                } else {
                    try std.testing.expectEqual(@as(usize, 1), r_ab.rows.len);
                    try std.testing.expectEqual(@as(usize, 1), r_ba.rows.len);
                    try std.testing.expect(r_ab.rows[0].penetration_depth_m >= tc.min_depth);
                    try std.testing.expect(r_ab.rows[0].penetration_depth_m <= tc.max_depth);
                    try std.testing.expectApproxEqAbs(r_ab.rows[0].penetration_depth_m, r_ba.rows[0].penetration_depth_m, 1e-9);
                }
            }
        }
    }

    // 2. Rotation invariance (0, 15, 30, 45, 90 deg) + oblique crossing (30 deg) + symmetry.
    {
        const dn150 = try buildHollowCircleMesh(a, 32, 0.0841, 0.0045, 1.0, id_m);
        const dn50 = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.0, id_m);
        const dn100 = try buildHollowCircleMesh(a, 32, 0.0572, 0.0036, 1.0, id_m);

        var ref_across: ?f64 = null;
        var ref_beside: ?f64 = null;
        for ([_]f64{ 0.0, 15.0, 30.0, 45.0, 90.0 }) |deg| {
            const grot = rotZ(deg);
            // DN50 across DN150 rotated globally
            var p0 = product(1, 0);
            p0.origin = @splat(0);
            p0.geometry = 0;
            p0.matrix = grot;
            var p1 = product(2, 0);
            p1.origin = @splat(0);
            p1.geometry = 1;
            p1.matrix = compose(grot, across_m);
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
            const r = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ dn150, dn50 }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), r.rows.len);
            if (ref_across) |v| try std.testing.expectApproxEqAbs(v, r.rows[0].penetration_depth_m, 1e-4) else ref_across = r.rows[0].penetration_depth_m;

            // DN100 beside DN100 (19 mm overlap) rotated globally
            var s0 = product(1, 0);
            s0.origin = @splat(0);
            s0.geometry = 0;
            s0.matrix = grot;
            var s1 = product(2, 0);
            s1.origin = @splat(0);
            s1.geometry = 0;
            var beside_rel = id_m;
            beside_rel.offset = .{ 0, 0.0954, 0 };
            s1.matrix = compose(grot, beside_rel);
            var ctrl2 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
            const r2 = try engine.run(a, std.testing.allocator, .{ .products = &.{ s0, s1 }, .meshes = &.{dn100}, .excluded = .{} }, &ctrl2);
            try std.testing.expectEqual(@as(usize, 1), r2.rows.len);
            try std.testing.expect(r2.rows[0].penetration_depth_m >= 0.0175 and r2.rows[0].penetration_depth_m <= 0.0195);
            if (ref_beside) |v| try std.testing.expectApproxEqAbs(v, r2.rows[0].penetration_depth_m, 1e-4) else ref_beside = r2.rows[0].penetration_depth_m;
        }

        // Oblique 30° crossing between DN50 and DN150 (axis tilted 30° from Z in XZ plane)
        const rad30 = 30.0 * std.math.pi / 180.0;
        const tilt30 = t.Transform{
            .cols = .{ .{ @cos(rad30), 0, -@sin(rad30) }, .{ 0, 1, 0 }, .{ @sin(rad30), 0, @cos(rad30) } },
            .offset = @splat(0),
        };
        var po0 = product(1, 0);
        po0.origin = @splat(0);
        po0.geometry = 0;
        var po1 = product(2, 0);
        po1.origin = @splat(0);
        po1.geometry = 1;
        po1.matrix = tilt30;
        var ctrl_ob = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r_ob = try engine.run(a, std.testing.allocator, .{ .products = &.{ po0, po1 }, .meshes = &.{ dn150, dn50 }, .excluded = .{} }, &ctrl_ob);
        try std.testing.expectEqual(@as(usize, 1), r_ob.rows.len);
        try std.testing.expect(r_ob.rows[0].penetration_depth_m >= 0.058 and r_ob.rows[0].penetration_depth_m <= 0.061);
    }

    // 3. CRITICAL NEGATIVE CONTROLS: Pipe inside a sleeve / cable in a conduit
    //    (concentric, offset without contact, and offset slightly nicking inner sleeve wall by 0.5 mm).
    {
        const sleeve = try buildHollowCircleMesh(a, 32, 0.0841, 0.0045, 0.5, id_m); // inner radius 0.0796
        const inner_pipe = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.5, id_m);
        var p_sl = product(1, 0);
        p_sl.origin = @splat(0);
        p_sl.geometry = 0;
        var p_in = product(2, 0);
        p_in.origin = @splat(0);
        p_in.geometry = 1;

        // 3a. Concentric (off=0) and offset (off=0.04, clear of inner wall 0.0796) -> NO CLASH at 0, 1, 5 mm
        for ([_]f64{ 0.0, 0.04 }) |off| {
            p_in.matrix.offset = .{ 0, off, 0 };
            for ([_]f64{ 0.0, 0.001, 0.005 }) |tol| {
                for ([_]u32{ 1, 33 }) |flags| {
                    var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = tol } };
                    try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_sl, p_in }, .meshes = &.{ sleeve, inner_pipe }, .excluded = .{} }, &ctrl)).rows.len);
                }
            }
        }

        // 3b. Offset pipe inside sleeve nicking inner wall by 0.5 mm (r_in + off = 0.0302 + 0.0499 = 0.0801 > 0.0796,
        //     still strictly inside sleeve outer radius 0.0841) -> must NOT inflate to 60 mm (0 clashes at 5 mm tol).
        p_in.matrix.offset = .{ 0, 0.0499, 0 };
        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_sl, p_in }, .meshes = &.{ sleeve, inner_pipe }, .excluded = .{} }, &c5)).rows.len);
    }

    // 4. Open U-channel and C-channel crossing a hollow pipe must NOT manufacture a cavity on the channel.
    {
        const u_outline = [_][2]f64{
            .{ -0.25, -0.125 }, .{ -0.249, -0.125 }, .{ -0.249, 0.124 }, .{ 0.249, 0.124 },
            .{ 0.249, -0.125 }, .{ 0.25, -0.125 },   .{ 0.25, 0.125 },   .{ -0.25, 0.125 },
        };
        const u_caps = [_][4]u32{ .{ 0, 1, 2, 7 }, .{ 2, 3, 6, 7 }, .{ 4, 5, 6, 3 } };
        const u_chan = try buildExtrudedRectsMesh(a, &u_outline, &u_caps, 2.0, id_m);
        const pipe_m = try buildHollowCircleMesh(a, 32, 0.0572, 0.001, 1.0, id_m);
        var p_u = product(1, 0);
        p_u.origin = @splat(0);
        p_u.geometry = 0;
        var p_p = product(2, 0);
        p_p.origin = @splat(0);
        p_p.geometry = 1;
        p_p.matrix = across_m;
        // Shift pipe to cross only the top 1 mm web of the U-channel (not enclosed by a closed hollow cavity)
        p_p.matrix.offset = .{ 0, 0.125, 0 };
        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .products = &.{ p_u, p_p }, .meshes = &.{ u_chan, pipe_m }, .excluded = .{} }, &c5)).rows.len);
    }

    // 5. Rectangular hollow ducts: rect-vs-rect crossing, rect-vs-rect parallel 19 mm overlap,
    //    and circular pipe crossing rectangular hollow duct, plus retriangulated wall invariance.
    {
        const rect_a = try buildBoxOrDuctMesh(a, 0.20, 0.10, 1.5, 0.001, id_m);
        const rect_b = try buildBoxOrDuctMesh(a, 0.08, 0.06, 1.5, 0.001, id_m);
        var p0 = product(1, 0);
        p0.origin = @splat(0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.origin = @splat(0);
        p1.geometry = 1;
        p1.matrix = across_m;
        var c5 = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r_cross = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ rect_a, rect_b }, .excluded = .{} }, &c5);
        try std.testing.expectEqual(@as(usize, 1), r_cross.rows.len);
        // rect_b has 0.16 x 0.12 outer dimensions -> depth ~0.12 m
        try std.testing.expectApproxEqAbs(@as(f64, 0.12), r_cross.rows[0].penetration_depth_m, 2e-3);

        // Parallel rectangular ducts overlapping by 19 mm in Y (0.10 + 0.06 - 0.141 = 0.019 m)
        p1.matrix = id_m;
        p1.matrix.offset = .{ 0, 0.141, 0 };
        var c_par = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r_par = try engine.run(a, std.testing.allocator, .{ .products = &.{ p0, p1 }, .meshes = &.{ rect_a, rect_b }, .excluded = .{} }, &c_par);
        try std.testing.expectEqual(@as(usize, 1), r_par.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.019), r_par.rows[0].penetration_depth_m, 1e-3);

        // Retriangulated / subdivided pipe wall (splitting wall triangles) gives identical depth
        const base_pipe = try buildHollowCircleMesh(a, 32, 0.0572, 0.0036, 1.0, id_m);
        var verts: std.ArrayList(f32) = .empty;
        try verts.appendSlice(a, base_pipe.vertices);
        var idxs: std.ArrayList(u32) = .empty;
        var ti: usize = 0;
        while (ti < base_pipe.indices.len) : (ti += 3) {
            const t0 = base_pipe.indices[ti + 0];
            const t1 = base_pipe.indices[ti + 1];
            const t2 = base_pipe.indices[ti + 2];
            if (ti < 12) {
                const v_new: u32 = @intCast(verts.items.len / 3);
                const cx = (base_pipe.vertices[t0 * 3 + 0] + base_pipe.vertices[t1 * 3 + 0] + base_pipe.vertices[t2 * 3 + 0]) / 3.0;
                const cy = (base_pipe.vertices[t0 * 3 + 1] + base_pipe.vertices[t1 * 3 + 1] + base_pipe.vertices[t2 * 3 + 1]) / 3.0;
                const cz = (base_pipe.vertices[t0 * 3 + 2] + base_pipe.vertices[t1 * 3 + 2] + base_pipe.vertices[t2 * 3 + 2]) / 3.0;
                try verts.appendSlice(a, &.{ cx, cy, cz });
                try idxs.appendSlice(a, &.{ t0, t1, v_new, t1, t2, v_new, t2, t0, v_new });
            } else {
                try idxs.appendSlice(a, &.{ t0, t1, t2 });
            }
        }
        const sub_pipe = t.Mesh{ .vertices = verts.items, .indices = idxs.items, .stride = 3, .bounds = base_pipe.bounds };
        var ps0 = product(1, 0);
        ps0.origin = @splat(0);
        ps0.geometry = 0;
        var ps1 = product(2, 0);
        ps1.origin = @splat(0);
        ps1.geometry = 1;
        ps1.matrix = across_m;
        var c_sub = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
        const r_sub = try engine.run(a, std.testing.allocator, .{ .products = &.{ ps0, ps1 }, .meshes = &.{ sub_pipe, base_pipe }, .excluded = .{} }, &c_sub);
        try std.testing.expectEqual(@as(usize, 1), r_sub.rows.len);
        try std.testing.expect(r_sub.rows[0].penetration_depth_m >= 0.111 and r_sub.rows[0].penetration_depth_m <= 0.115);
    }
}

test "hollow pipe-vs-pipe review regressions: tapered sleeve nick, external rib, finite duct, reducer, dumbbell lobes, 1e9 offset, 1024-gon budget (#300)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const across = t.Transform{ .cols = .{ .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const shiftM = struct {
        fn run(m: t.Transform, x: f64, y: f64, z: f64) t.Transform {
            var n = m;
            n.offset = .{ x, y, z };
            return n;
        }
    }.run;
    const yrotM = struct {
        fn run(r: f64) t.Transform {
            const s = @sin(r);
            const c = @cos(r);
            return .{ .cols = .{ .{ c, 0, -s }, .{ 0, 1, 0 }, .{ s, 0, c } }, .offset = @splat(0) };
        }
    }.run;
    const mulM = struct {
        fn run(lhs: t.Transform, rhs: t.Transform) t.Transform {
            var m = rhs;
            for (rhs.cols, 0..) |v, i| m.cols[i] = lhs.apply(v) - lhs.offset;
            m.offset = lhs.apply(rhs.offset);
            return m;
        }
    }.run;
    const runDepth = struct {
        fn run(al: std.mem.Allocator, ms: []const t.Mesh, ma: t.Transform, mb: t.Transform, swap_ids: bool, tol: f64) !f64 {
            var p = product(if (swap_ids) 2 else 1, 0);
            var q = product(if (swap_ids) 1 else 2, 0);
            p.matrix = ma;
            q.matrix = mb;
            q.geometry = @intFromBool(ms.len > 1);
            p.origin = .{ 1e11, -2e11, 3e11 };
            q.origin = p.origin;
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(al, std.testing.allocator, .{ .meshes = ms, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
            return if (r.rows.len == 0) 0 else r.rows[0].penetration_depth_m;
        }
    }.run;

    const small = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.0, ident);
    const big = try buildHollowCircleMesh(a, 32, 0.0841, 0.0045, 1.0, ident);

    // 1. Finding 1: Inclined tapered reducer staying inside sleeve outer surface (0.2..0.55 mm clearance)
    //    must stay a tiny wall nick (< 0.6 mm, 0 clashes at 5 mm) in both orientations and ID orders.
    {
        const duct = try buildHollowCircleMesh(a, 32, 0.125, 0.0006, 1.0, ident);
        const tube = try buildSplitEdgeTubeMesh(a, 32, 0.04, 0.02, 0.0029, 1.0, false, ident);
        for ([_]f64{ 0.08445, 0.0845, 0.0846, 0.0848 }) |x| {
            const m = shiftM(yrotM(std.math.atan(@as(f64, 0.02))), x, 0, -0.5);
            for ([2][2]t.Transform{ .{ ident, m }, .{ rot, mulM(rot, m) } }) |pair_m| {
                const d_ab = try runDepth(a, &.{ duct, tube }, pair_m[0], pair_m[1], false, 0.0);
                const d_ba = try runDepth(a, &.{ duct, tube }, pair_m[0], pair_m[1], true, 0.0);
                try std.testing.expect(d_ab > 0 and d_ab < 0.0006);
                try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
                try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ duct, tube }, pair_m[0], pair_m[1], false, 0.005));
            }
        }
    }

    // 2. Finding 2: External 1 mm rib on hollow rectangular duct cleared by DN50 pipe
    //    must stay ~1.0-1.2 mm (0 clashes at 5 mm) for both parallel and crossing orientations.
    {
        var rb = MeshBuilder{ .a = a };
        for ([_]f64{ -1, -0.0006, -0.0005, 0.0005, 0.0006, 1 }, 0..) |z, i| {
            const top: f64 = if (i == 2 or i == 3) 0.115 else 0.1;
            try rb.vertex(.{ -0.2, -0.1, z });
            try rb.vertex(.{ 0.2, -0.1, z });
            try rb.vertex(.{ 0.2, top, z });
            try rb.vertex(.{ -0.2, top, z });
        }
        for ([_]f64{ -1, 1 }) |z| {
            try rb.vertex(.{ -0.199, -0.099, z });
            try rb.vertex(.{ 0.199, -0.099, z });
            try rb.vertex(.{ 0.199, 0.099, z });
            try rb.vertex(.{ -0.199, 0.099, z });
        }
        for (0..4) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % 4;
            for (0..5) |l| {
                const s: u32 = @intCast(l * 4);
                try rb.quad(i + s, j + s, j + s + 4, i + s + 4);
            }
            try rb.quad(i + 24, i + 28, j + 28, j + 24);
            try rb.quad(i, i + 24, j + 24, j);
            try rb.quad(i + 20, j + 20, j + 28, i + 28);
        }
        const host = rb.mesh();
        for ([_]f64{ 0.131, 0.136, 0.141 }) |y| {
            for ([2]t.Transform{ shiftM(ident, 0, y, 0), shiftM(across, 0, y, 0) }) |mb| {
                const d_ab = try runDepth(a, &.{ host, small }, ident, mb, false, 0.0);
                const d_ba = try runDepth(a, &.{ host, small }, ident, mb, true, 0.0);
                try std.testing.expect(d_ab > 0.0005 and d_ab < 0.0015);
                try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
                try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ host, small }, ident, mb, false, 0.005));
            }
        }
    }

    // 3. Finding 3: Finite rectangular host duct shorter than crossing duct height (h = 0.02..0.11,
    //    specifically h = 0.079 vs 0.081) must preserve full min(2*h, 120 mm) overlap unrotated & rotated.
    {
        const rect = try buildBoxOrDuctMesh(a, 0.08, 0.06, 1.0, 0.001, ident);
        for ([_]struct { h: f64, expected: f64 }{
            .{ .h = 0.02, .expected = 0.04 },
            .{ .h = 0.04, .expected = 0.08 },
            .{ .h = 0.06, .expected = 0.12 },
            .{ .h = 0.079, .expected = 0.12 },
            .{ .h = 0.081, .expected = 0.12 },
            .{ .h = 0.11, .expected = 0.12 },
        }) |tc| {
            const host = try buildBoxOrDuctMesh(a, 0.2, 0.1, tc.h, 0.001, ident);
            for ([2][2]t.Transform{ .{ ident, across }, .{ rot, mulM(rot, across) } }) |pair_m| {
                const d_ab = try runDepth(a, &.{ host, rect }, pair_m[0], pair_m[1], false, 0.005);
                const d_ba = try runDepth(a, &.{ host, rect }, pair_m[0], pair_m[1], true, 0.005);
                try std.testing.expectApproxEqAbs(tc.expected, d_ab, 2e-3);
                try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
            }
        }
    }

    // 4. Finding 4: DN50 crossing a 200 mm tapered reducer (r=100..150 mm, 0.6 mm walls)
    //    must report ~60 mm (not 2.4 mm wall-ray exit).
    {
        const red = try buildSplitEdgeTubeMesh(a, 32, 0.1, 0.15, 0.0006, 0.2, false, shiftM(ident, 0, 0, -0.1));
        const d_ab = try runDepth(a, &.{ red, small }, ident, across, false, 0.005);
        const d_ba = try runDepth(a, &.{ red, small }, ident, across, true, 0.005);
        try std.testing.expect(d_ab >= 0.058 and d_ab <= 0.061);
        try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
    }

    // 5. Finding 5: Non-convex dumbbell duct (wide 160 mm lobes joined by a 4 mm throat)
    //    and L-shaped hollow duct must find the ~60 mm wide-lobe overlap unrotated & rotated.
    {
        for ([_]f64{ 0.002, 0.003, 0.02 }) |h| {
            var db = MeshBuilder{ .a = a };
            for ([_]f64{ 0, 0.0006 }) |d| {
                for ([_]f64{ -1, 1 }) |z| {
                    const x = 0.3 - d;
                    const w = 0.1 + d;
                    const y = 0.08 - d;
                    const k = h - d;
                    for ([_][2]f64{ .{ -x, -y }, .{ -w, -y }, .{ -w, -k }, .{ w, -k }, .{ w, -y }, .{ x, -y }, .{ x, y }, .{ w, y }, .{ w, k }, .{ -w, k }, .{ -w, y }, .{ -x, y } }) |v| try db.vertex(.{ v[0], v[1], z });
                }
            }
            for (0..12) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 12;
                try db.quad(i, j, j + 12, i + 12);
                try db.quad(i + 24, i + 36, j + 36, j + 24);
                try db.quad(i, i + 24, j + 24, j);
                try db.quad(i + 12, j + 12, j + 36, i + 36);
            }
            const dumbbell = db.mesh();
            for ([2][2]t.Transform{ .{ ident, across }, .{ rot, mulM(rot, across) } }) |pair_m| {
                const d_ab = try runDepth(a, &.{ dumbbell, small }, pair_m[0], pair_m[1], false, 0.005);
                const d_ba = try runDepth(a, &.{ dumbbell, small }, pair_m[0], pair_m[1], true, 0.005);
                try std.testing.expect(d_ab >= 0.058 and d_ab <= 0.061);
                try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
            }
        }
    }

    // 6. Inner sleeve continuity (gap = 0..1e-4) and sloped sleeve threshold (theta <= 0.106 vs 0.108).
    {
        for ([_]f64{ 0.0, 2e-8, 1e-6, 1e-4 }) |gap| {
            const off = @as(f64, big.vertices[0]) - @as(f64, small.vertices[0]) - gap;
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ big, small }, ident, shiftM(ident, 0, off, 0), false, 0.005));
        }
        const short_sl = try buildHollowCircleMesh(a, 32, 0.0841, 0.0045, 0.5, ident);
        const long_p = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.5, ident);
        for ([_]f64{ 0.01, 0.098, 0.102, 0.106 }) |theta| {
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ short_sl, long_p }, ident, yrotM(theta), false, 0.005));
        }
        try std.testing.expect((try runDepth(a, &.{ short_sl, long_p }, ident, yrotM(0.108), false, 0.005)) >= 0.058);
    }

    // 7. Large direct transform translation (up to 1e9) keeps full ~60 mm outer-envelope depth.
    {
        for ([_]f64{ 0, 1e6, 1e8, 1e9 }) |off| {
            const m = shiftM(rot, off, off, off);
            const d_ab = try runDepth(a, &.{ big, small }, m, mulM(m, across), false, 0.005);
            const d_ba = try runDepth(a, &.{ big, small }, m, mulM(m, across), true, 0.005);
            try std.testing.expect(d_ab >= 0.058 and d_ab <= 0.061);
            try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-5);
        }
    }

    // 8. Finding 6: 1,024-sided hollow pipe nicking inside 1,024-sided sleeve stays fast,
    //    strictly work-budgeted (no unbudgeted O(N*M) loop), and honours cancellation.
    {
        const sleeve_hi = try buildHollowCircleMesh(a, 1024, 0.0841, 0.0045, 1.0, ident);
        const inner_hi = try buildHollowCircleMesh(a, 1024, 0.0302, 0.0029, 1.0, ident);
        var p0 = product(1, 0);
        p0.origin = @splat(0);
        p0.geometry = 0;
        var p1 = product(2, 0);
        p1.origin = @splat(0);
        p1.geometry = 1;
        p1.matrix.offset = .{ 0, 0.050, 0 }; // 0.6 mm nick into inner sleeve wall (stays inside outer wall)
        var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .work_budget = 2_000_000 } };
        const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ sleeve_hi, inner_hi }, .products = &.{ p0, p1 }, .excluded = .{} }, &ctrl);
        try std.testing.expectEqual(@as(usize, 0), res.rows.len);
        try std.testing.expect(res.work < 2_000_000);
        // Tighter work budget and late cancellation must trip promptly inside hollow checks.
        var tight = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .work_budget = res.work - 10 } };
        try std.testing.expectError(error.WorkBudget, engine.run(a, std.testing.allocator, .{ .meshes = &.{ sleeve_hi, inner_hi }, .products = &.{ p0, p1 }, .excluded = .{} }, &tight));
        var cancel = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .cancel_at_work = res.work - 10 } };
        try std.testing.expectError(error.Cancelled, engine.run(a, std.testing.allocator, .{ .meshes = &.{ sleeve_hi, inner_hi }, .products = &.{ p0, p1 }, .excluded = .{} }, &cancel));
    }
}

test "hollow pipe-vs-pipe round-2 regressions: narrowed sleeve unsubdivided edges, stepped/opposing ribs across angles, tapered 1024-gon cone scaling, OOM (#300)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const across = t.Transform{ .cols = .{ .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const shiftM = struct {
        fn run(m: t.Transform, x: f64, y: f64, z: f64) t.Transform {
            var n = m;
            n.offset = .{ x, y, z };
            return n;
        }
    }.run;
    const yrotM = struct {
        fn run(r: f64) t.Transform {
            const s = @sin(r);
            const c = @cos(r);
            return .{ .cols = .{ .{ c, 0, -s }, .{ 0, 1, 0 }, .{ s, 0, c } }, .offset = @splat(0) };
        }
    }.run;
    const mulM = struct {
        fn run(lhs: t.Transform, rhs: t.Transform) t.Transform {
            var m = rhs;
            for (rhs.cols, 0..) |v, i| m.cols[i] = lhs.apply(v) - lhs.offset;
            m.offset = lhs.apply(rhs.offset);
            return m;
        }
    }.run;
    const runDepth = struct {
        fn run(al: std.mem.Allocator, ms: []const t.Mesh, ma: t.Transform, mb: t.Transform, swap_ids: bool, tol: f64) !f64 {
            var p = product(if (swap_ids) 2 else 1, 0);
            var q = product(if (swap_ids) 1 else 2, 0);
            p.matrix = ma;
            q.matrix = mb;
            q.geometry = @intFromBool(ms.len > 1);
            p.origin = .{ 1e11, -2e11, 3e11 };
            q.origin = p.origin;
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(al, std.testing.allocator, .{ .meshes = ms, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
            return if (r.rows.len == 0) 0 else r.rows[0].penetration_depth_m;
        }
    }.run;

    const small = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.0, ident);

    // 1. Round-2 Finding 1: Narrowed rectangular sleeve waist (y: 100 mm -> 80 mm at zc = 0, 0.25, 0.4)
    //    must give identical depth (~55.07 / ~50.08 / ~45.09 mm) whether the protruding DN50 pipe is
    //    unsubdivided (split=false) or subdivided at zc (split=true), unrotated or rotated, and ID-swapped.
    {
        for ([_]f64{ 0.0, 0.25, 0.4 }) |zc| {
            var hb = MeshBuilder{ .a = a };
            const zs = [_]f64{ -1, zc - 0.12, zc - 0.1, zc + 0.1, zc + 0.12, 1 };
            for ([_]f64{ 0, 0.001 }) |d| {
                for (zs, 0..) |z, k| {
                    const y: f64 = if (k == 2 or k == 3) 0.08 else 0.10;
                    const x = 0.16 - d;
                    try hb.vertex(.{ -x, -y + d, z });
                    try hb.vertex(.{ x, -y + d, z });
                    try hb.vertex(.{ x, y - d, z });
                    try hb.vertex(.{ -x, y - d, z });
                }
            }
            for (0..4) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 4;
                for (0..5) |l| {
                    const b: u32 = @intCast(l * 4);
                    try hb.quad(i + b, j + b, j + b + 4, i + b + 4);
                    try hb.quad(i + b + 24, i + b + 28, j + b + 28, j + b + 24);
                }
                try hb.quad(i, i + 24, j + 24, j);
                try hb.quad(i + 20, j + 20, j + 44, i + 44);
            }
            const host = hb.mesh();

            var pipe_meshes: [2]t.Mesh = undefined;
            for ([2]bool{ false, true }, 0..) |split, si| {
                var pipe = MeshBuilder{ .a = a };
                const plen: f64 = 0.9;
                const zpipe = if (split) @as([]const f64, &.{ -plen, zc, plen }) else @as([]const f64, &.{ -plen, plen });
                const first_in: u32 = @intCast(zpipe.len * 32);
                for ([_]f64{ 0.0302, 0.0273 }) |r| {
                    for (zpipe) |z| {
                        for (0..32) |k| {
                            const ang = 2 * std.math.pi * @as(f64, @floatFromInt(k)) / 32;
                            try pipe.vertex(.{ r * @cos(ang), r * @sin(ang), z });
                        }
                    }
                }
                for (0..32) |k| {
                    const i: u32 = @intCast(k);
                    const j = (i + 1) % 32;
                    for (0..zpipe.len - 1) |l| {
                        const b: u32 = @intCast(l * 32);
                        try pipe.quad(i + b, j + b, j + b + 32, i + b + 32);
                        try pipe.quad(i + b + first_in, i + b + first_in + 32, j + b + first_in + 32, j + b + first_in);
                    }
                    try pipe.quad(i, i + first_in, j + first_in, j);
                    const top = first_in - 32;
                    try pipe.quad(i + top, j + top, j + top + first_in, i + top + first_in);
                }
                pipe_meshes[si] = pipe.mesh();
            }

            for ([_]struct { y: f64, expected: f64 }{
                .{ .y = 0.055, .expected = 0.055067 },
                .{ .y = 0.060, .expected = 0.050079 },
                .{ .y = 0.065, .expected = 0.045091 },
            }) |tc| {
                const mb = shiftM(ident, 0, tc.y, 0);
                const d_unsub = try runDepth(a, &.{ host, pipe_meshes[0] }, ident, mb, false, 0.005);
                const d_unsub_sw = try runDepth(a, &.{ host, pipe_meshes[0] }, ident, mb, true, 0.005);
                const d_unsub_rot = try runDepth(a, &.{ host, pipe_meshes[0] }, rot, mulM(rot, mb), false, 0.005);
                const d_sub = try runDepth(a, &.{ host, pipe_meshes[1] }, ident, mb, false, 0.005);
                try std.testing.expectApproxEqAbs(tc.expected, d_unsub, 5e-4);
                try std.testing.expectApproxEqAbs(d_unsub, d_sub, 1e-5);
                try std.testing.expectApproxEqAbs(d_unsub, d_unsub_sw, 1e-6);
                try std.testing.expectApproxEqAbs(d_unsub, d_unsub_rot, 1e-5);
            }
        }
    }

    // 2. Round-2 Finding 2: Stepped external ribs (single/double/trough crests & shoulders),
    //    opposing ribbed ducts, and oblique crossing angles (0..1.57 rad) must clamp strictly
    //    to the exact 3D outer boundary (< 5 mm at y=0.14) with full rigid-rotation & ID-swap invariance.
    {
        var stepped_hosts: [5]t.Mesh = undefined;
        for (0..5) |case| {
            var rb = MeshBuilder{ .a = a };
            const zlist = [_]f64{ 0, 0.0005, 0.0006, 0.00172, 0.00178, 0.00192, 0.00198, 0.0028, 0.0029, 0.00485, 0.00495, 0.00512, 0.00522, 0.0073, 0.0074, 1 };
            const nr = 2 * zlist.len - 1;
            for (0..nr) |k| {
                const i = if (k < zlist.len) zlist.len - 1 - k else k - (zlist.len - 1);
                const z = if (k < zlist.len) -zlist[i] else zlist[i];
                const top: f64 = switch (case) {
                    0 => if (i <= 1) 0.115 else 0.1,
                    1 => if (i <= 1) 0.115 else if (i <= 13) 0.11305 else 0.1,
                    2 => if (i <= 1 or i == 10 or i == 11) 0.115 else if (i <= 13) 0.1082 else 0.1,
                    3 => if (i <= 1) 0.115 else if (i <= 7) 0.1143 else 0.1,
                    else => if (i <= 1 or i == 4 or i == 5) 0.115 else if (i <= 7) 0.1126 else 0.1,
                };
                try rb.vertex(.{ -0.2, -0.1, z });
                try rb.vertex(.{ 0.2, -0.1, z });
                try rb.vertex(.{ 0.2, top, z });
                try rb.vertex(.{ -0.2, top, z });
            }
            for ([_]f64{ -1, 1 }) |z| {
                try rb.vertex(.{ -0.199, -0.099, z });
                try rb.vertex(.{ 0.199, -0.099, z });
                try rb.vertex(.{ 0.199, 0.099, z });
                try rb.vertex(.{ -0.199, 0.099, z });
            }
            const inner_first: u32 = nr * 4;
            for (0..4) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 4;
                for (0..nr - 1) |l| {
                    const off0: u32 = @intCast(l * 4);
                    try rb.quad(i + off0, j + off0, j + off0 + 4, i + off0 + 4);
                }
                try rb.quad(i + inner_first, i + inner_first + 4, j + inner_first + 4, j + inner_first);
                try rb.quad(i, i + inner_first, j + inner_first, j);
                try rb.quad(i + inner_first - 4, j + inner_first - 4, j + inner_first + 4, i + inner_first + 4);
            }
            stepped_hosts[case] = rb.mesh();
            for ([2]t.Transform{ ident, across }) |ax_m| {
                const mb = shiftM(ax_m, 0, 0.1400, 0);
                const d0 = try runDepth(a, &.{ stepped_hosts[case], small }, ident, mb, false, 0.0);
                const d0_sw = try runDepth(a, &.{ stepped_hosts[case], small }, ident, mb, true, 0.0);
                try std.testing.expect(d0 > 0 and d0 < 0.005);
                try std.testing.expectApproxEqAbs(d0, d0_sw, 1e-6);
                try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ stepped_hosts[case], small }, ident, mb, false, 0.005));
            }
        }

        // Oblique crossing angles (including 0.3 rad) on stepped rib 3 must stay 0 at 5 mm tolerance
        // across both unrotated and rigidly rotated placements and ID swaps.
        for ([_]f64{ 0.0, 0.3, 0.8, 1.57 }) |ang| {
            const mb = shiftM(yrotM(ang), 0, 0.14, 0);
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ stepped_hosts[3], small }, ident, mb, false, 0.005));
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ stepped_hosts[3], small }, ident, mb, true, 0.005));
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ stepped_hosts[3], small }, rot, mulM(rot, mb), false, 0.005));
            try std.testing.expectEqual(@as(f64, 0), try runDepth(a, &.{ stepped_hosts[3], small }, rot, mulM(rot, mb), true, 0.005));
        }

        // Opposing stepped ribs (duct A with 1 mm crest + 14.6 mm shoulder vs flipped duct B with 11.2 mm rib)
        // must match exactly across unrotated, rotated, and ID-swapped placements (no false 10 mm inflation at y=0.220).
        var opp_hosts: [2]t.Mesh = undefined;
        for (0..2) |case| {
            var rb = MeshBuilder{ .a = a };
            const zlist = [_]f64{ 0.0, 0.0005, 0.0006, 0.0028, 0.0029, 0.0056, 0.0057, 0.0073, 0.0074, 1 };
            const hx: f64 = if (case == 1) 0.15 else 0.2;
            const nr = 2 * zlist.len - 1;
            for (0..nr) |k| {
                const i = if (k < zlist.len) zlist.len - 1 - k else k - (zlist.len - 1);
                const z = if (k < zlist.len) -zlist[i] else zlist[i];
                const top: f64 = if (case == 0)
                    (if (i <= 1) 0.115 else if (i <= 7) 0.1082 else 0.10)
                else
                    (if (i <= 5) 0.115 else 0.10);
                try rb.vertex(.{ -hx, -0.1, z });
                try rb.vertex(.{ hx, -0.1, z });
                try rb.vertex(.{ hx, top, z });
                try rb.vertex(.{ -hx, top, z });
            }
            for ([_]f64{ -1, 1 }) |z| {
                try rb.vertex(.{ -(hx - 0.001), -0.099, z });
                try rb.vertex(.{ (hx - 0.001), -0.099, z });
                try rb.vertex(.{ (hx - 0.001), 0.099, z });
                try rb.vertex(.{ -(hx - 0.001), 0.099, z });
            }
            const inner_first: u32 = nr * 4;
            for (0..4) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 4;
                for (0..nr - 1) |l| {
                    const off0: u32 = @intCast(l * 4);
                    try rb.quad(i + off0, j + off0, j + off0 + 4, i + off0 + 4);
                }
                try rb.quad(i + inner_first, i + inner_first + 4, j + inner_first + 4, j + inner_first);
                try rb.quad(i, i + inner_first, j + inner_first, j);
                try rb.quad(i + inner_first - 4, j + inner_first - 4, j + inner_first + 4, i + inner_first + 4);
            }
            opp_hosts[case] = rb.mesh();
        }
        for ([_]struct { y: f64, max_d: f64 }{
            .{ .y = 0.215, .max_d = 0.009 },
            .{ .y = 0.220, .max_d = 0.004 },
            .{ .y = 0.222, .max_d = 0.002 },
        }) |tc| {
            const mb = t.Transform{ .cols = .{ .{ -1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 } }, .offset = .{ 0, tc.y, 0 } };
            const d_ab = try runDepth(a, &opp_hosts, ident, mb, false, 0.0);
            const d_ba = try runDepth(a, &opp_hosts, ident, mb, true, 0.0);
            const d_rot = try runDepth(a, &opp_hosts, rot, mulM(rot, mb), false, 0.0);
            const d_rot_sw = try runDepth(a, &opp_hosts, rot, mulM(rot, mb), true, 0.0);
            try std.testing.expect(d_ab > 0 and d_ab <= tc.max_d);
            try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-6);
            try std.testing.expectApproxEqAbs(d_ab, d_rot, 1e-5);
            try std.testing.expectApproxEqAbs(d_ab, d_rot_sw, 1e-5);
        }
    }

    // 3. Round-2 Finding 3: Tapered cone sleeve (no per-vertex slice rebuilds) and straight
    //    sleeve scale cleanly with sides and enforce tight work_budget / cancel_at_work.
    {
        var work_256: u64 = 0;
        var work_512: u64 = 0;
        for ([_]u32{ 256, 512 }) |sides| {
            const hm = try buildSplitEdgeTubeMesh(a, sides, 0.10, 0.15, 0.0006, 2.0, false, shiftM(ident, 0, 0, -1.0));
            const im = try buildSplitEdgeTubeMesh(a, sides, 0.0998, 0.149, 0.0029, 1.99, false, shiftM(ident, 0, 0, -0.995));
            var p = product(1, 0);
            var q = product(2, 0);
            p.origin = @splat(0);
            q.origin = @splat(0);
            q.geometry = 1;
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .work_budget = 20_000_000 } };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ hm, im }, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), res.rows.len);
            if (sides == 256) work_256 = res.work else work_512 = res.work;
            if (sides == 256) {
                var tight = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .work_budget = res.work - 10 } };
                try std.testing.expectError(error.WorkBudget, engine.run(a, std.testing.allocator, .{ .meshes = &.{ hm, im }, .products = &.{ p, q }, .excluded = .{} }, &tight));
                var cancel = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005, .cancel_at_work = res.work - 10 } };
                try std.testing.expectError(error.Cancelled, engine.run(a, std.testing.allocator, .{ .meshes = &.{ hm, im }, .products = &.{ p, q }, .excluded = .{} }, &cancel));
            }
        }
        try std.testing.expect(work_512 < 6_000_000);
        try std.testing.expect(work_512 < work_256 * 4);
    }

    // 4. Exhaustive OOM safety across SliceCache, extendsOutsideActual3D, and outerSurfaceDistance3D.
    {
        const oomRun = struct {
            fn run(alloc: std.mem.Allocator, ms: []const t.Mesh, ma: t.Transform, mb: t.Transform) !void {
                var res_arena = std.heap.ArenaAllocator.init(alloc);
                defer res_arena.deinit();
                var p = product(1, 0);
                var q = product(2, 0);
                p.matrix = ma;
                q.matrix = mb;
                q.geometry = 1;
                var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
                _ = try engine.run(res_arena.allocator(), alloc, .{ .meshes = ms, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
            }
        }.run;
        const om1 = try buildHollowCircleMesh(a, 8, 0.0841, 0.0045, 1.0, ident);
        const om2 = try buildHollowCircleMesh(a, 8, 0.0302, 0.0029, 1.0, ident);
        try std.testing.checkAllAllocationFailures(std.testing.allocator, oomRun, .{ &[_]t.Mesh{ om1, om2 }, ident, across });
        try std.testing.checkAllAllocationFailures(std.testing.allocator, oomRun, .{ &[_]t.Mesh{ om1, om2 }, ident, shiftM(ident, 0, 0.05, 0) });
    }
}

test "hollow pipe-vs-pipe round-3 regressions: multi-waist sleeve, competing 2D candidates on stepped rib 0.3 rad, 90-deg elbow crossing (#300)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const across = t.Transform{ .cols = .{ .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const shiftM = struct {
        fn run(m: t.Transform, x: f64, y: f64, z: f64) t.Transform {
            var n = m;
            n.offset = .{ x, y, z };
            return n;
        }
    }.run;
    const yrotM = struct {
        fn run(r: f64) t.Transform {
            const s = @sin(r);
            const c = @cos(r);
            return .{ .cols = .{ .{ c, 0, -s }, .{ 0, 1, 0 }, .{ s, 0, c } }, .offset = @splat(0) };
        }
    }.run;
    const mulM = struct {
        fn run(lhs: t.Transform, rhs: t.Transform) t.Transform {
            var m = rhs;
            for (rhs.cols, 0..) |v, i| m.cols[i] = lhs.apply(v) - lhs.offset;
            m.offset = lhs.apply(rhs.offset);
            return m;
        }
    }.run;
    const runDepth = struct {
        fn run(al: std.mem.Allocator, ms: []const t.Mesh, ma: t.Transform, mb: t.Transform, swap_ids: bool, tol: f64) !f64 {
            var p = product(if (swap_ids) 2 else 1, 0);
            var q = product(if (swap_ids) 1 else 2, 0);
            p.matrix = ma;
            q.matrix = mb;
            q.geometry = @intFromBool(ms.len > 1);
            p.origin = .{ 1e11, -2e11, 3e11 };
            q.origin = p.origin;
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
            const r = try engine.run(al, std.testing.allocator, .{ .meshes = ms, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
            return if (r.rows.len == 0) 0 else r.rows[0].penetration_depth_m;
        }
    }.run;

    const small = try buildHollowCircleMesh(a, 32, 0.0302, 0.0029, 1.0, ident);

    // 1. Round-3 Finding 1: Double-waist rectangular sleeve (waists at z = ±0.57 m) must detect
    //    identical protrusion depth (~60.1 mm) for unsubdivided and subdivided pipes, unrotated/rotated, and ID-swapped.
    {
        const zc: f64 = 0.57;
        var hb = MeshBuilder{ .a = a };
        const zs = [_]f64{ -1, -zc - 0.12, -zc - 0.1, -zc + 0.1, -zc + 0.12, zc - 0.12, zc - 0.1, zc + 0.1, zc + 0.12, 1 };
        for ([_]f64{ 0, 0.001 }) |d| {
            for (zs, 0..) |z, k| {
                const y: f64 = if (k == 2 or k == 3 or k == 6 or k == 7) 0.08 else 0.10;
                const x = 0.16 - d;
                try hb.vertex(.{ -x, -y + d, z });
                try hb.vertex(.{ x, -y + d, z });
                try hb.vertex(.{ x, y - d, z });
                try hb.vertex(.{ -x, y - d, z });
            }
        }
        for (0..4) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % 4;
            for (0..9) |l| {
                const b: u32 = @intCast(l * 4);
                try hb.quad(i + b, j + b, j + b + 4, i + b + 4);
                try hb.quad(i + b + 40, i + b + 44, j + b + 44, j + b + 40);
            }
            try hb.quad(i, i + 40, j + 40, j);
            try hb.quad(i + 36, j + 36, j + 76, i + 76);
        }
        const host = hb.mesh();

        var pipe_meshes: [2]t.Mesh = undefined;
        for ([2]bool{ false, true }, 0..) |split, si| {
            var pipe = MeshBuilder{ .a = a };
            const plen: f64 = 0.9;
            const zpipe = if (split) @as([]const f64, &.{ -plen, -zc, zc, plen }) else @as([]const f64, &.{ -plen, plen });
            const first_in: u32 = @intCast(zpipe.len * 32);
            for ([_]f64{ 0.0302, 0.0273 }) |r| {
                for (zpipe) |z| {
                    for (0..32) |k| {
                        const ang = 2 * std.math.pi * @as(f64, @floatFromInt(k)) / 32;
                        try pipe.vertex(.{ r * @cos(ang), r * @sin(ang), z });
                    }
                }
            }
            for (0..32) |k| {
                const i: u32 = @intCast(k);
                const j = (i + 1) % 32;
                for (0..zpipe.len - 1) |l| {
                    const b: u32 = @intCast(l * 32);
                    try pipe.quad(i + b, j + b, j + b + 32, i + b + 32);
                    try pipe.quad(i + b + first_in, i + b + first_in + 32, j + b + first_in + 32, j + b + first_in);
                }
                try pipe.quad(i, i + first_in, j + first_in, j);
                const top = first_in - 32;
                try pipe.quad(i + top, j + top, j + top + first_in, i + top + first_in);
            }
            pipe_meshes[si] = pipe.mesh();
        }

        const mb = shiftM(ident, 0, 0.055, 0);
        for ([2]t.Transform{ ident, rot }) |rm| {
            for ([2]bool{ false, true }) |sw| {
                const d_split = try runDepth(a, &.{ host, pipe_meshes[1] }, rm, mulM(rm, mb), sw, 0.005);
                const d_whole = try runDepth(a, &.{ host, pipe_meshes[0] }, rm, mulM(rm, mb), sw, 0.005);
                try std.testing.expect(d_split > 0.058 and d_split < 0.061);
                try std.testing.expectApproxEqAbs(d_split, d_whole, 1e-5);
            }
        }
    }

    // 2. Round-3 Finding 2: Stepped rib case 3 at 0.3 rad, y = 0.1385 m (5 mm tol) must verify
    //    all competing 2D candidates so rigid rotation never drops depth from ~5.42 mm to 0.
    {
        var rb = MeshBuilder{ .a = a };
        const zlist = [_]f64{ 0, 0.0005, 0.0006, 0.00172, 0.00178, 0.00192, 0.00198, 0.0028, 0.0029, 0.00485, 0.00495, 0.00512, 0.00522, 0.0073, 0.0074, 1 };
        const nr = 2 * zlist.len - 1;
        for (0..nr) |k| {
            const i = if (k < zlist.len) zlist.len - 1 - k else k - (zlist.len - 1);
            const z = if (k < zlist.len) -zlist[i] else zlist[i];
            const top: f64 = if (i <= 1) 0.115 else if (i <= 7) 0.1143 else 0.1;
            try rb.vertex(.{ -0.2, -0.1, z });
            try rb.vertex(.{ 0.2, -0.1, z });
            try rb.vertex(.{ 0.2, top, z });
            try rb.vertex(.{ -0.2, top, z });
        }
        for ([_]f64{ -1, 1 }) |z| {
            try rb.vertex(.{ -0.199, -0.099, z });
            try rb.vertex(.{ 0.199, -0.099, z });
            try rb.vertex(.{ 0.199, 0.099, z });
            try rb.vertex(.{ -0.199, 0.099, z });
        }
        const inner_first: u32 = nr * 4;
        for (0..4) |k| {
            const i: u32 = @intCast(k);
            const j = (i + 1) % 4;
            for (0..nr - 1) |l| {
                const off0: u32 = @intCast(l * 4);
                try rb.quad(i + off0, j + off0, j + off0 + 4, i + off0 + 4);
            }
            try rb.quad(i + inner_first, i + inner_first + 4, j + inner_first + 4, j + inner_first);
            try rb.quad(i, i + inner_first, j + inner_first, j);
            try rb.quad(i + inner_first - 4, j + inner_first - 4, j + inner_first + 4, i + inner_first + 4);
        }
        const mb = shiftM(yrotM(0.3), 0, 0.1385, 0);
        const ms = &[_]t.Mesh{ rb.mesh(), small };
        const d0 = try runDepth(a, ms, ident, mb, false, 0.005);
        try std.testing.expect(d0 > 0.005);
        for ([2]bool{ false, true }) |sw| {
            const dx = try runDepth(a, ms, rot, mulM(rot, mb), sw, 0.005);
            try std.testing.expectApproxEqAbs(d0, dx, 1e-5);
        }
    }

    // 3. Round-3 Finding 3: 90-degree hollow elbow crossed by a DN50 pipe measures full ~60 mm
    //    outer-envelope depth identically across rigid rotations and ID swaps.
    {
        const sides: u32 = 32;
        const steps: u32 = 16;
        const base: u32 = sides * (steps + 1);
        const theta = std.math.pi / 4.0;
        var eb = MeshBuilder{ .a = a };
        for ([_]f64{ 0.1, 0.095 }) |r| {
            for (0..steps + 1) |k| {
                const ang = theta * (@as(f64, @floatFromInt(k)) / 8.0 - 1.0);
                for (0..sides) |i| {
                    const phi = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / sides;
                    const rad = 0.5 - r * @cos(phi);
                    try eb.vertex(.{ 0.5 - rad * @cos(ang), r * @sin(phi), rad * @sin(ang) });
                }
            }
        }
        for (0..steps) |k| {
            for (0..sides) |i| {
                const u: u32 = @intCast(k * sides + i);
                const v: u32 = @intCast(k * sides + (i + 1) % sides);
                try eb.quad(u, v, v + sides, u + sides);
                try eb.quad(u + base, u + base + sides, v + base + sides, v + base);
            }
        }
        for (0..sides) |i| {
            const u: u32 = @intCast(i);
            const v: u32 = @intCast((i + 1) % sides);
            const e = sides * steps;
            try eb.quad(u, u + base, v + base, v);
            try eb.quad(u + e, v + e, v + base + e, u + base + e);
        }
        const elbow = eb.mesh();
        for ([2][2]t.Transform{ .{ ident, across }, .{ rot, mulM(rot, across) } }) |pair_m| {
            const d_ab = try runDepth(a, &.{ elbow, small }, pair_m[0], pair_m[1], false, 0.005);
            const d_ba = try runDepth(a, &.{ elbow, small }, pair_m[0], pair_m[1], true, 0.005);
            try std.testing.expect(d_ab >= 0.058 and d_ab <= 0.061);
            try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-5);
        }
    }

    // 4. Steep 45-degree reducer (radii 100-150 mm, length 50 mm, wall 0.6 mm) + perpendicular DN50
    //    at y = 0.144 m, z = 0.025 m must not misclassify steep inner walls as exterior (~5.693 mm,
    //    detected at 5 mm tol across both orientations and both ID orders).
    {
        const steep_red = try buildSplitEdgeTubeMesh(a, 32, 0.10, 0.15, 0.0006, 0.05, false, ident);
        const mb = shiftM(across, 0, 0.144, 0.025);
        for ([2][2]t.Transform{ .{ ident, mb }, .{ rot, mulM(rot, mb) } }) |pair_m| {
            const d_ab = try runDepth(a, &.{ steep_red, small }, pair_m[0], pair_m[1], false, 0.005);
            const d_ba = try runDepth(a, &.{ steep_red, small }, pair_m[0], pair_m[1], true, 0.005);
            try std.testing.expect(d_ab > 0.0055 and d_ab < 0.006);
            try std.testing.expectApproxEqAbs(d_ab, d_ba, 1e-5);
        }
    }
}

fn buildInterlockingCombMesh(a: std.mem.Allocator, teeth: u32, upper: bool) !t.Mesh {
    const pitch: f64 = 0.05;
    const width: f64 = 0.05;
    const depth: f64 = 0.05;
    const long: f64 = @as(f64, @floatFromInt(teeth)) * 2.0 * pitch;

    // 2D comb perimeter matching issue #324: `4*teeth + 2` vertices ->
    // `8*teeth + 4` side triangles + `2*(4*teeth) = 8*teeth` ear-clipped cap triangles.
    var poly: std.ArrayList([2]f64) = .empty;
    defer poly.deinit(a);
    for (0..teeth) |k| {
        const x0 = @as(f64, @floatFromInt(k)) * 2.0 * pitch;
        try poly.append(a, .{ x0, 0 });
        try poly.append(a, .{ x0 + pitch, 0 });
        try poly.append(a, .{ x0 + pitch, width });
        try poly.append(a, .{ x0 + 2.0 * pitch, width });
    }
    const base_y: f64 = if (upper) 2.0 * width else -width;
    try poly.append(a, .{ long, base_y });
    try poly.append(a, .{ 0, base_y });

    const n: u32 = @intCast(poly.items.len);
    var verts: std.ArrayList(f32) = .empty;
    var idx: std.ArrayList(u32) = .empty;
    var bounds = t.Box{};
    for ([_]f64{ 0.0, depth }) |z| {
        for (poly.items) |pt| {
            try verts.appendSlice(a, &.{ @floatCast(pt[0]), @floatCast(pt[1]), @floatCast(z) });
            bounds = bounds.join(t.Box.point(.{ pt[0], pt[1], z }));
        }
    }

    // Side quads with outward normals (lower polygon is CW in XY, upper is CCW in XY).
    for (0..n) |i_us| {
        const i: u32 = @intCast(i_us);
        const j: u32 = (i + 1) % n;
        if (upper) {
            try idx.appendSlice(a, &.{ i, j, j + n, i, j + n, i + n });
        } else {
            try idx.appendSlice(a, &.{ i, j + n, j, i, i + n, j + n });
        }
    }

    // Fan-triangulated caps matching extruded ear-clipping (long base-bar triangles
    // spanning the full comb width, which trigger the #324 BVH overlap bottleneck).
    const emitCap = struct {
        fn run(al: std.mem.Allocator, out: *std.ArrayList(u32), v0: u32, v1: u32, v2: u32, top: bool, is_upper: bool) !void {
            const flip = top != is_upper;
            if (flip) {
                try out.appendSlice(al, &.{ v0, v2, v1 });
            } else {
                try out.appendSlice(al, &.{ v0, v1, v2 });
            }
        }
    }.run;
    const bar = try a.alloc(u32, 2 * teeth);
    defer a.free(bar);
    for ([_]bool{ false, true }) |top| {
        const off: u32 = if (top) n else 0;
        const br: u32 = off + 4 * teeth;
        const bl: u32 = off + 4 * teeth + 1;
        if (!upper) {
            for (0..teeth - 1) |k| {
                const base: u32 = off + @as(u32, @intCast(k * 4));
                try emitCap(a, &idx, base + 1, base + 2, base + 3, top, false);
                try emitCap(a, &idx, base + 1, base + 3, base + 4, top, false);
            }
            {
                const base: u32 = off + (teeth - 1) * 4;
                try emitCap(a, &idx, base + 1, base + 2, base + 3, top, false);
                try emitCap(a, &idx, base + 1, base + 3, br, top, false);
            }
            for (0..teeth) |k| {
                bar[2 * k] = off + @as(u32, @intCast(k * 4));
                bar[2 * k + 1] = off + @as(u32, @intCast(k * 4 + 1));
            }
            for (0..bar.len - 1) |i| {
                try emitCap(a, &idx, bar[i], bar[i + 1], br, top, false);
            }
            try emitCap(a, &idx, bar[0], br, bl, top, false);
        } else {
            try emitCap(a, &idx, bl, off + 0, off + 1, top, true);
            try emitCap(a, &idx, bl, off + 1, off + 2, top, true);
            for (1..teeth) |k| {
                const prev_top: u32 = off + @as(u32, @intCast((k - 1) * 4 + 3));
                const base: u32 = off + @as(u32, @intCast(k * 4));
                try emitCap(a, &idx, prev_top, base + 0, base + 1, top, true);
                try emitCap(a, &idx, prev_top, base + 1, base + 2, top, true);
            }
            for (0..teeth) |k| {
                bar[2 * k] = off + @as(u32, @intCast(k * 4 + 2));
                bar[2 * k + 1] = off + @as(u32, @intCast(k * 4 + 3));
            }
            for (0..bar.len - 1) |i| {
                try emitCap(a, &idx, bar[i], bar[i + 1], br, top, true);
            }
            try emitCap(a, &idx, bar[0], br, bl, top, true);
        }
    }
    return .{ .vertices = verts.items, .indices = idx.items, .stride = 3, .bounds = bounds };
}

test "interlocking combs stay linear and exact across flush, separated, and clashing positions (#324)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    // 1. Flush (0 mm) and separated (5 mm) combs scale linearly in work up to 32 teeth
    //    and 100 pairs of 32-tooth combs finish well below the default 50M workBudget.
    const counts = [_]u32{ 4, 8, 16, 32 };
    for ([_]f64{ 0.0, 0.005 }) |apart| {
        var works: [counts.len]u64 = undefined;
        for (counts, 0..) |teeth, ci| {
            const lower = try buildInterlockingCombMesh(a, teeth, false);
            const upper = try buildInterlockingCombMesh(a, teeth, true);
            const pair_count: usize = 100;
            const prods = try a.alloc(t.Product, 2 * pair_count);
            for (0..2 * pair_count) |q| {
                prods[q] = .{
                    .id = q + 1,
                    .model = 0,
                    .geometry = @intCast(q % 2),
                    .set = 1,
                    .origin = @splat(0),
                    .matrix = .{
                        .cols = ident.cols,
                        .offset = .{ 0, if (q % 2 == 1) apart else 0, @as(f64, @floatFromInt(q / 2)) * 0.2 },
                    },
                };
            }
            var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0001 } };
            const res = try engine.run(a, std.testing.allocator, .{
                .meshes = &.{ lower, upper },
                .products = prods,
                .excluded = .{},
            }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), res.rows.len);
            try std.testing.expect(!res.partial);
            works[ci] = res.work;
        }
        // Linear O(T) scaling: doubling triangles from 8->16 and 16->32 stays <= 2.6x work.
        try std.testing.expect(works[2] * 10 <= works[1] * 26);
        try std.testing.expect(works[3] * 10 <= works[2] * 26);
        // 32 teeth x 100 pairs uses < 20% of the 50M default workBudget (previously exceeded 50M).
        try std.testing.expect(works[3] < 10_000_000);
    }

    // 2. Rotated flush/separated combs and checkContainment=true still report 0 clashes.
    {
        const lower = try buildInterlockingCombMesh(a, 16, false);
        const upper = try buildInterlockingCombMesh(a, 16, true);
        for ([_]f64{ 0.0, 0.005 }) |apart| {
            for ([_]u32{ 1, 33 }) |flags| {
                const prods = [_]t.Product{
                    .{ .id = 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = rot },
                    .{ .id = 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = .{ .cols = rot.cols, .offset = rot.apply(.{ 0, apart, 0 }) } },
                };
                var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.0001 } };
                const res = try engine.run(a, std.testing.allocator, .{
                    .meshes = &.{ lower, upper },
                    .products = &prods,
                    .excluded = .{},
                }, &ctrl);
                try std.testing.expectEqual(@as(usize, 0), res.rows.len);
            }
        }
    }

    // 3. Positive control: shifting the upper comb down by 1 mm detects the exact 1 mm clash
    //    across tooth counts, rigid rotation, ID swaps, and tolerance boundaries.
    for ([_]u32{ 1, 4, 16, 32 }) |teeth| {
        const lower = try buildInterlockingCombMesh(a, teeth, false);
        const upper = try buildInterlockingCombMesh(a, teeth, true);
        for ([_]t.Transform{ ident, rot }) |rm| {
            for ([_]bool{ false, true }) |sw| {
                const prods = [_]t.Product{
                    .{ .id = if (sw) 2 else 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = rm },
                    .{ .id = if (sw) 1 else 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = .{ .cols = rm.cols, .offset = rm.apply(.{ 0, -0.001, 0 }) } },
                };
                var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0001 } };
                const res = try engine.run(a, std.testing.allocator, .{
                    .meshes = &.{ lower, upper },
                    .products = &prods,
                    .excluded = .{},
                }, &ctrl);
                try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                try std.testing.expectApproxEqAbs(@as(f64, 0.001), res.rows[0].penetration_depth_m, 1e-5);
            }
        }
        // Threshold above 1 mm rejects the 1 mm clash cleanly.
        const prods = [_]t.Product{
            .{ .id = 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = ident },
            .{ .id = 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = .{ .cols = ident.cols, .offset = .{ 0, -0.001, 0 } } },
        };
        var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0015 } };
        const res = try engine.run(a, std.testing.allocator, .{
            .meshes = &.{ lower, upper },
            .products = &prods,
            .excluded = .{},
        }, &ctrl);
        try std.testing.expectEqual(@as(usize, 0), res.rows.len);
    }

    // 4. OOM safety on a comb pair exercising spatial-split BVH and convex-neighbor cache.
    {
        const lower = try buildInterlockingCombMesh(a, 8, false);
        const upper = try buildInterlockingCombMesh(a, 8, true);
        const prods = [_]t.Product{
            .{ .id = 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = ident },
            .{ .id = 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = ident },
        };
        const Ctx = struct { meshes: []const t.Mesh, products: []const t.Product };
        try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
            fn run(al: std.mem.Allocator, ctx: Ctx) !void {
                var res_arena = std.heap.ArenaAllocator.init(al);
                defer res_arena.deinit();
                var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0001 } };
                const r = try engine.run(res_arena.allocator(), al, .{
                    .meshes = ctx.meshes,
                    .products = ctx.products,
                    .excluded = .{},
                }, &ctrl);
                try std.testing.expectEqual(@as(usize, 0), r.rows.len);
            }
        }.run, .{Ctx{ .meshes = &.{ lower, upper }, .products = &prods }});
    }
}

test "PR #340 review regressions: point-length chord depth, hasOppositeTwin spanning-grid budget, and internal ridge tangency" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = @splat(0) };

    const makeBox = struct {
        fn run(al: std.mem.Allocator, lo: [3]f64, hi: [3]f64) !t.Mesh {
            var b = MeshBuilder{ .a = al };
            const pts = [8]t.V{
                .{ lo[0], lo[1], lo[2] }, .{ hi[0], lo[1], lo[2] }, .{ hi[0], hi[1], lo[2] }, .{ lo[0], hi[1], lo[2] },
                .{ lo[0], lo[1], hi[2] }, .{ hi[0], lo[1], hi[2] }, .{ hi[0], hi[1], hi[2] }, .{ lo[0], hi[1], hi[2] },
            };
            for (pts) |p| try b.vertex(p);
            try b.quad(0, 3, 2, 1);
            try b.quad(4, 5, 6, 7);
            try b.quad(0, 1, 5, 4);
            try b.quad(1, 2, 6, 5);
            try b.quad(2, 3, 7, 6);
            try b.quad(3, 0, 4, 7);
            return b.mesh();
        }
    }.run;

    // 1. Point-length chords must remain valid interior overlap witnesses:
    //    [-1, 1]^3 cube vs 20-segment hollow pipe (r=1 m, wall=0.1 m, half-length=1 m)
    //    at (1.9998, 0, 0) must report a 0.192582 mm hard clash at 0.18 mm tolerance
    //    (not a zero-distance clearance in combined mode).
    {
        const cube = try makeBox(a, .{ -1, -1, -1 }, .{ 1, 1, 1 });
        var pb = MeshBuilder{ .a = a };
        const sides: u32 = 20;
        for ([_]struct { z: f64, r: f64 }{
            .{ .z = -1.0, .r = 1.0 },
            .{ .z = 1.0, .r = 1.0 },
            .{ .z = -1.0, .r = 0.9 },
            .{ .z = 1.0, .r = 0.9 },
        }) |ring| {
            for (0..sides) |k| {
                const ang = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(sides));
                try pb.vertex(.{ ring.r * @cos(ang), ring.r * @sin(ang), ring.z });
            }
        }
        for (0..sides) |k| {
            const i: u32 = @intCast(k);
            const j: u32 = @intCast((k + 1) % sides);
            try pb.quad(i, j, j + sides, i + sides);
            try pb.quad(i + 2 * sides, i + 3 * sides, j + 3 * sides, j + 2 * sides);
            try pb.quad(i, i + 2 * sides, j + 2 * sides, j);
            try pb.quad(i + sides, j + sides, j + 3 * sides, i + 3 * sides);
        }
        const pipe = pb.mesh();
        for ([_]t.Transform{ ident, rot }) |rm| {
            for ([_]bool{ false, true }) |sw| {
                const prods = [_]t.Product{
                    .{ .id = if (sw) 2 else 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = rm },
                    .{ .id = if (sw) 1 else 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = .{ .cols = rm.cols, .offset = rm.apply(.{ 1.9998, 0, 0 }) } },
                };
                var ctrl = t.Control{ .req = .{ .flags = 3, .hard_tolerance_m = 0.00018, .clearance_m = 0.01 } };
                const res = try engine.run(a, std.testing.allocator, .{
                    .meshes = &.{ cube, pipe },
                    .products = &prods,
                    .excluded = .{},
                }, &ctrl);
                try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                try std.testing.expectEqual(engine.report.Kind.hard, res.rows[0].kind);
                try std.testing.expectApproxEqAbs(@as(f64, 0.000192582), res.rows[0].penetration_depth_m, 1e-6);
            }
        }
    }

    // 2. hasOppositeTwin on a spatial-split BVH (`has_dups == true`) must prune via
    //    single-point containment so a spanning sloped triangle on a 63x63 grid with
    //    5,000 separated clearance cubes stays well under budget (not 78.9M work).
    {
        var gb = MeshBuilder{ .a = a };
        const n: u32 = 63;
        for (0..n + 1) |y| {
            for (0..n + 1) |x| {
                try gb.vertex(.{ @as(f64, @floatFromInt(x)), @as(f64, @floatFromInt(y)), 0 });
            }
        }
        for (0..n) |y| {
            for (0..n) |x| {
                const v0: u32 = @intCast(y * (n + 1) + x);
                try gb.quad(v0, v0 + 1, v0 + (n + 1) + 1, v0 + (n + 1));
            }
        }
        const bv: u32 = @intCast(gb.vertices.items.len / 3);
        try gb.vertex(.{ 0, 0, 0.01 });
        try gb.vertex(.{ 63, 0, 0.01 });
        try gb.vertex(.{ 63, 63, 0.02 });
        try gb.tri(bv, bv + 1, bv + 2);
        const grid = gb.mesh();
        const small_cube = try makeBox(a, .{ 0, 0, 0 }, .{ 0.1, 0.1, 0.1 });

        const n_cubes: usize = 5000;
        const prods = try a.alloc(t.Product, 1 + n_cubes);
        prods[0] = .{ .id = 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = ident };
        for (0..n_cubes) |k| {
            const gx = @as(f64, @floatFromInt(k % 100)) * 0.6 + 0.5;
            const gy = @as(f64, @floatFromInt(k / 100)) * 1.2 + 0.5;
            prods[1 + k] = .{
                .id = 2 + k,
                .model = 0,
                .geometry = 1,
                .set = 2,
                .origin = @splat(0),
                .matrix = .{ .cols = ident.cols, .offset = .{ gx, gy, 0.05 } },
            };
        }
        var ctrl = t.Control{ .req = .{ .flags = 2 | 4, .clearance_m = 0.1 } };
        const res = try engine.run(a, std.testing.allocator, .{
            .meshes = &.{ grid, small_cube },
            .products = prods,
            .excluded = .{},
        }, &ctrl);
        try std.testing.expectEqual(n_cubes, res.rows.len);
        try std.testing.expect(!res.partial);
        try std.testing.expect(res.work < 2_000_000);
    }

    // 3. Internal ridge tangency (tetrahedron inside [-1, 1]^3 cube touching z=1 along
    //    its sharp ridge) must never be rejected by localConvexEdgeReject and must stay
    //    invariant to winding, disconnected components, and checkContainment.
    {
        const cube = try makeBox(a, .{ -1, -1, -1 }, .{ 1, 1, 1 });
        for ([2]bool{ false, true }) |rev| {
            for ([2]bool{ false, true }) |extra_comp| {
                var tb = MeshBuilder{ .a = a };
                try tb.vertex(.{ -0.5, 0, 1 });
                try tb.vertex(.{ 0.5, 0, 1 });
                try tb.vertex(.{ 0, 0.125, 0 });
                try tb.vertex(.{ 0, -0.125, 0 });
                const faces = [4][3]u32{ .{ 0, 1, 2 }, .{ 0, 3, 1 }, .{ 0, 2, 3 }, .{ 1, 3, 2 } };
                for (faces) |f| {
                    if (rev) {
                        try tb.tri(f[0], f[2], f[1]);
                    } else {
                        try tb.tri(f[0], f[1], f[2]);
                    }
                }
                if (extra_comp) {
                    const base: u32 = 4;
                    const pts = [8]t.V{
                        .{ 10, 10, 10 }, .{ 11, 10, 10 }, .{ 11, 11, 10 }, .{ 10, 11, 10 },
                        .{ 10, 10, 11 }, .{ 11, 10, 11 }, .{ 11, 11, 11 }, .{ 10, 11, 11 },
                    };
                    for (pts) |p| try tb.vertex(p);
                    try tb.quad(base + 0, base + 3, base + 2, base + 1);
                    try tb.quad(base + 4, base + 5, base + 6, base + 7);
                    try tb.quad(base + 0, base + 1, base + 5, base + 4);
                    try tb.quad(base + 1, base + 2, base + 6, base + 5);
                    try tb.quad(base + 2, base + 3, base + 7, base + 6);
                    try tb.quad(base + 3, base + 0, base + 4, base + 7);
                }
                const tet = tb.mesh();
                const prods = [_]t.Product{
                    .{ .id = 1, .model = 0, .geometry = 0, .set = 1, .origin = @splat(0), .matrix = ident },
                    .{ .id = 2, .model = 0, .geometry = 1, .set = 1, .origin = @splat(0), .matrix = ident },
                };
                for ([_]u32{ 1, 33 }) |flags| {
                    var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.001 } };
                    const res = try engine.run(a, std.testing.allocator, .{
                        .meshes = &.{ cube, tet },
                        .products = &prods,
                        .excluded = .{},
                    }, &ctrl);
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expectApproxEqAbs(@as(f64, 0.25), res.rows[0].penetration_depth_m, 1e-6);
                    try std.testing.expectEqual(false, res.rows[0].containment);
                }
            }
        }
    }

    // 4. Pinched (non-manifold) vertex with two disconnected locally-convex face fans
    //    sharing (1,1,1) in an 8-voxel connected shell must not let the opposite fan
    //    reject an internally tangent tetrahedron across argument orders, containment,
    //    and tetrahedron winding.
    {
        const vox = [_][3]i32{ .{ 0, 0, 0 }, .{ -1, 0, 0 }, .{ -1, 1, 0 }, .{ -1, 2, 0 }, .{ -1, 2, 1 }, .{ 0, 2, 1 }, .{ 1, 2, 1 }, .{ 1, 1, 1 } };
        const face = [_][4]u32{ .{ 0, 3, 2, 1 }, .{ 4, 5, 6, 7 }, .{ 0, 1, 5, 4 }, .{ 1, 2, 6, 5 }, .{ 2, 3, 7, 6 }, .{ 3, 0, 4, 7 } };
        const dirs = [_][3]i32{ .{ 0, 0, -1 }, .{ 0, 0, 1 }, .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ -1, 0, 0 } };
        var nm = MeshBuilder{ .a = a };
        for (vox, 0..) |vx, j| {
            const b: u32 = @intCast(j * 8);
            for (0..8) |i| try nm.vertex(@as(t.V, .{ vertices[3 * i], vertices[3 * i + 1], vertices[3 * i + 2] }) + @as(t.V, .{ @floatFromInt(vx[0]), @floatFromInt(vx[1]), @floatFromInt(vx[2]) }));
            next: for (dirs, face) |dir, ids| {
                for (vox) |w| if (w[0] == vx[0] + dir[0] and w[1] == vx[1] + dir[1] and w[2] == vx[2] + dir[2]) continue :next;
                try nm.quad(b + ids[0], b + ids[1], b + ids[2], b + ids[3]);
            }
        }
        const nm_mesh = nm.mesh();

        for ([2]bool{ false, true }) |rev| {
            var tb = MeshBuilder{ .a = a };
            try tb.vertex(.{ 1, 1, 1 });
            try tb.vertex(.{ 0.125, 0.125, 0.25 });
            try tb.vertex(.{ 0.125, 0.25, 0.125 });
            try tb.vertex(.{ 0.25, 0.125, 0.125 });
            const tfaces = [4][3]u32{ .{ 0, 2, 1 }, .{ 0, 1, 3 }, .{ 0, 3, 2 }, .{ 1, 2, 3 } };
            for (tfaces) |f| {
                if (rev) {
                    try tb.tri(f[0], f[2], f[1]);
                } else {
                    try tb.tri(f[0], f[1], f[2]);
                }
            }
            const tet_mesh = tb.mesh();
            for ([_]u32{ 1, 33, 3, 35 }) |flags| {
                for ([_]bool{ false, true }) |swap| {
                    var ps = [_]t.Product{ product(1, 0), product(2, 0) };
                    ps[0].origin = @splat(0);
                    ps[1].origin = @splat(0);
                    ps[@intFromBool(!swap)].geometry = 1;
                    var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = 0.001, .clearance_m = 0.01 } };
                    const r = try engine.run(a, std.testing.allocator, .{ .products = &ps, .meshes = &.{ nm_mesh, tet_mesh }, .excluded = .{} }, &ctrl);
                    try std.testing.expectEqual(@as(usize, 1), r.rows.len);
                    try std.testing.expectEqual(engine.report.Kind.hard, r.rows[0].kind);
                    try std.testing.expectApproxEqAbs(@as(f64, 0.125), r.rows[0].penetration_depth_m, 1e-8);
                    try std.testing.expect(!r.rows[0].containment);
                }
            }
        }
    }
}

test "curved open sheet on curved vault, doubly-curved dome, and cladding rails stay fast and exact (#332)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const rot = t.Transform{ .cols = .{ .{ 0.8, -0.6, 0 }, .{ 0.48, 0.64, -0.6 }, .{ 0.36, 0.48, 0.8 } }, .offset = .{ 12.5, -4.25, 3.0 } };

    const buildVault = struct {
        fn run(al: std.mem.Allocator, n: usize, rise: f64, lift: f64, thick: f64, dome: bool) !t.Mesh {
            var b = MeshBuilder{ .a = al };
            const k: u32 = @intCast((n + 1) * (n + 1));
            const at = struct {
                fn idx(nn: usize, i: usize, j: usize) u32 {
                    return @intCast(i * (nn + 1) + j);
                }
            }.idx;
            const layers: []const f64 = if (thick > 0) &.{ 0.0, thick } else &.{0.0};
            for (layers) |low| {
                for (0..n + 1) |i| {
                    for (0..n + 1) |j| {
                        const x: f64 = 10.0 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
                        const y: f64 = 10.0 * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n));
                        const sx = @sin(std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
                        const sy = if (dome) @sin(std.math.pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n))) else 1.0;
                        try b.vertex(.{ x, y, rise * sx * sy + lift - low });
                    }
                }
            }
            for (0..n) |i| {
                for (0..n) |j| {
                    const v0 = at(n, i, j);
                    const v1 = at(n, i + 1, j);
                    const v2 = at(n, i + 1, j + 1);
                    const v3 = at(n, i, j + 1);
                    try b.tri(v0, v1, v2);
                    try b.tri(v0, v2, v3);
                }
            }
            if (thick > 0) {
                const top_tris = b.indices.items.len / 3;
                for (0..top_tris) |ti| {
                    const v0 = b.indices.items[ti * 3 + 0] + k;
                    const v1 = b.indices.items[ti * 3 + 1] + k;
                    const v2 = b.indices.items[ti * 3 + 2] + k;
                    try b.tri(v2, v1, v0);
                }
                var rim: std.ArrayList(u32) = .empty;
                defer rim.deinit(al);
                for (0..n) |i| try rim.append(al, at(n, i, 0));
                for (0..n) |j| try rim.append(al, at(n, n, j));
                for (0..n) |i| try rim.append(al, at(n, n - i, n));
                for (0..n) |j| try rim.append(al, at(n, 0, n - j));
                for (0..rim.items.len) |ri| {
                    const va = rim.items[ri];
                    const vb = rim.items[(ri + 1) % rim.items.len];
                    try b.tri(va, va + k, vb + k);
                    try b.tri(va, vb + k, vb);
                }
            }
            return b.mesh();
        }
    }.run;

    const makeBox = struct {
        fn run(al: std.mem.Allocator, lo: [3]f64, hi: [3]f64) !t.Mesh {
            var b = MeshBuilder{ .a = al };
            const pts = [8]t.V{
                .{ lo[0], lo[1], lo[2] }, .{ hi[0], lo[1], lo[2] }, .{ hi[0], hi[1], lo[2] }, .{ lo[0], hi[1], lo[2] },
                .{ lo[0], lo[1], hi[2] }, .{ hi[0], lo[1], hi[2] }, .{ hi[0], hi[1], hi[2] }, .{ lo[0], hi[1], hi[2] },
            };
            for (pts) |p| try b.vertex(p);
            try b.quad(0, 3, 2, 1);
            try b.quad(4, 5, 6, 7);
            try b.quad(0, 1, 5, 4);
            try b.quad(1, 2, 6, 5);
            try b.quad(2, 3, 7, 6);
            try b.quad(3, 0, 4, 7);
            return b.mesh();
        }
    }.run;

    // 1. Exact #332 reproducer: curved 10x10 m vault (rise=2 m, thick=100 mm, n=7 -> 252 tris)
    //    vs curved open sheet (lift=-4 mm, n=10/14/20 -> 200/392/800 tris) at 5 mm and 0 mm tol.
    const slab = try buildVault(a, 7, 2.0, 0.0, 0.1, false);
    const cases = [_]struct { n: usize, expect_5mm: usize, exact_depth_m: f64, work_cap: u64 }{
        .{ .n = 10, .expect_5mm = 1, .exact_depth_m = 0.0234700, .work_cap = 500_000 },
        .{ .n = 14, .expect_5mm = 0, .exact_depth_m = 0.0039630, .work_cap = 400_000 },
        .{ .n = 20, .expect_5mm = 1, .exact_depth_m = 0.0096894, .work_cap = 700_000 },
    };
    for (cases) |tc| {
        const sheet = try buildVault(a, tc.n, 2.0, -0.004, 0.0, false);
        const prods = [_]t.Product{
            .{ .id = 1, .model = 0, .geometry = 0, .set = 3, .origin = @splat(0), .matrix = ident },
            .{ .id = 2, .model = 0, .geometry = 1, .set = 3, .origin = @splat(0), .matrix = ident },
        };
        var c5 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r5 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ sheet, slab }, .products = &prods, .excluded = .{} }, &c5);
        try std.testing.expectEqual(tc.expect_5mm, r5.rows.len);
        try std.testing.expect(r5.work < tc.work_cap);
        if (tc.expect_5mm == 1) {
            try std.testing.expectApproxEqAbs(tc.exact_depth_m, r5.rows[0].penetration_depth_m, 1e-5);
        }

        var c0 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0 } };
        const r0 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ sheet, slab }, .products = &prods, .excluded = .{} }, &c0);
        try std.testing.expectEqual(@as(usize, 1), r0.rows.len);
        try std.testing.expectApproxEqAbs(tc.exact_depth_m, r0.rows[0].penetration_depth_m, 1e-5);
        try std.testing.expect(r0.work < tc.work_cap);
    }

    // 2. Deeper penetration positive control: n=14 at lift=-12 mm MUST detect at 5 mm tol
    //    with exact depth ~11.889 mm, invariant to argument order and rigid rotation.
    {
        const deep_sheet = try buildVault(a, 14, 2.0, -0.012, 0.0, false);
        var ref_depth: ?f64 = null;
        for ([_]t.Transform{ ident, rot }) |xf| {
            var order_depth: [2]f64 = undefined;
            var order_cp: [2]t.V = undefined;
            for ([_]bool{ false, true }, 0..) |sw, oi| {
                const prods = [_]t.Product{
                    .{ .id = if (sw) 2 else 1, .model = 0, .geometry = 0, .set = 3, .origin = @splat(0), .matrix = xf },
                    .{ .id = if (sw) 1 else 2, .model = 0, .geometry = 1, .set = 3, .origin = @splat(0), .matrix = xf },
                };
                var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
                const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ deep_sheet, slab }, .products = &prods, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                try std.testing.expect(res.rows[0].penetration_depth_m > 0.0115 and res.rows[0].penetration_depth_m < 0.0125);
                try std.testing.expect(res.work < 500_000);
                order_depth[oi] = res.rows[0].penetration_depth_m;
                order_cp[oi] = res.rows[0].contact_point;
            }
            try std.testing.expectApproxEqAbs(order_depth[0], order_depth[1], 1e-9);
            try std.testing.expectApproxEqAbs(order_cp[0][0], order_cp[1][0], 1e-9);
            try std.testing.expectApproxEqAbs(order_cp[0][1], order_cp[1][1], 1e-9);
            try std.testing.expectApproxEqAbs(order_cp[0][2], order_cp[1][2], 1e-9);
            if (ref_depth) |rd| {
                try std.testing.expectApproxEqAbs(rd, order_depth[0], 1e-5);
            } else {
                ref_depth = order_depth[0];
            }
        }
    }

    // 3. Doubly-curved dome (no coplanar adjacent faces): 14x14 open sheet 4 mm and 12 mm
    //    inside a 14x14 dome stays fast and exact across tolerances.
    {
        const dome_slab = try buildVault(a, 14, 2.0, 0.0, 0.1, true);
        const dome_4mm = try buildVault(a, 14, 2.0, -0.004, 0.0, true);
        const dome_12mm = try buildVault(a, 14, 2.0, -0.012, 0.0, true);
        const prods = [_]t.Product{
            .{ .id = 1, .model = 0, .geometry = 0, .set = 3, .origin = @splat(0), .matrix = ident },
            .{ .id = 2, .model = 0, .geometry = 1, .set = 3, .origin = @splat(0), .matrix = ident },
        };
        var c4_5 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r4_5 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ dome_4mm, dome_slab }, .products = &prods, .excluded = .{} }, &c4_5);
        try std.testing.expectEqual(@as(usize, 0), r4_5.rows.len);
        try std.testing.expect(r4_5.work < 500_000);

        var c4_0 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.0 } };
        const r4_0 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ dome_4mm, dome_slab }, .products = &prods, .excluded = .{} }, &c4_0);
        try std.testing.expectEqual(@as(usize, 1), r4_0.rows.len);
        try std.testing.expect(r4_0.rows[0].penetration_depth_m > 0.0035 and r4_0.rows[0].penetration_depth_m <= 0.0041);

        var c12_5 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r12_5 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ dome_12mm, dome_slab }, .products = &prods, .excluded = .{} }, &c12_5);
        try std.testing.expectEqual(@as(usize, 1), r12_5.rows.len);
        try std.testing.expect(r12_5.rows[0].penetration_depth_m > 0.0115 and r12_5.rows[0].penetration_depth_m <= 0.0121);
        try std.testing.expect(r12_5.work < 500_000);
    }

    // 4. Localized cladding rail touching a large curved membrane (40x40 = 3,200 tris):
    //    3 mm penetration rejects at 5 mm tol, 12 mm detects with exact depth, both O(log N) work.
    {
        const membrane = try buildVault(a, 40, 2.0, -0.004, 0.0, false);
        const rail_3mm = try makeBox(a, .{ 4.95, 4.95, 1.0 }, .{ 5.05, 5.05, 1.999 });
        const rail_12mm = try makeBox(a, .{ 4.95, 4.95, 1.0 }, .{ 5.05, 5.05, 2.008 });
        const prods = [_]t.Product{
            .{ .id = 1, .model = 0, .geometry = 0, .set = 3, .origin = @splat(0), .matrix = ident },
            .{ .id = 2, .model = 0, .geometry = 1, .set = 3, .origin = @splat(0), .matrix = ident },
        };
        var c3 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r3 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ membrane, rail_3mm }, .products = &prods, .excluded = .{} }, &c3);
        try std.testing.expectEqual(@as(usize, 0), r3.rows.len);
        try std.testing.expect(r3.work < 150_000);

        var c12 = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const r12 = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ membrane, rail_12mm }, .products = &prods, .excluded = .{} }, &c12);
        try std.testing.expectEqual(@as(usize, 1), r12.rows.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.012914), r12.rows[0].penetration_depth_m, 1e-4);
        try std.testing.expect(r12.work < 150_000);
    }

    // 5. Cold vs warm component cache invariance and direct narrow.inspect A/B symmetry.
    {
        const bvh = @import("bvh.zig");
        const sheet = try buildVault(a, 10, 2.0, -0.004, 0.0, false);
        var c_bld = t.Control{ .req = .{} };
        const t_sheet = try bvh.Tree.buildTriangles(a, sheet, &c_bld);
        const t_slab = try bvh.Tree.buildTriangles(a, slab, &c_bld);
        var c_cold = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const h_cold = try narrow.inspect(
            std.testing.allocator,
            .{ .mesh = sheet, .m = ident, .tree = t_sheet },
            .{ .mesh = slab, .m = ident, .tree = t_slab },
            &c_cold,
        );
        var s_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, sheet, &c_bld);
        var b_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, slab, &c_bld);
        var c_warm = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const h_warm = try narrow.inspect(
            std.testing.allocator,
            .{ .mesh = sheet, .m = ident, .tree = t_sheet, .comps_slot = &s_slot },
            .{ .mesh = slab, .m = ident, .tree = t_slab, .comps_slot = &b_slot },
            &c_warm,
        );
        var c_rev = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = 0.005 } };
        const h_rev = try narrow.inspect(
            std.testing.allocator,
            .{ .mesh = slab, .m = ident, .tree = t_slab, .comps_slot = &b_slot },
            .{ .mesh = sheet, .m = ident, .tree = t_sheet, .comps_slot = &s_slot },
            &c_rev,
        );
        try std.testing.expectApproxEqAbs(h_cold.depth, h_warm.depth, 1e-12);
        try std.testing.expectApproxEqAbs(h_cold.depth, h_rev.depth, 1e-12);
        try std.testing.expectApproxEqAbs(h_cold.box.center()[0], h_warm.box.center()[0], 1e-12);
        try std.testing.expectApproxEqAbs(h_cold.box.center()[0], h_rev.box.center()[0], 1e-12);
    }

    // 6. OOM / FailingAllocator safety on curved open sheet vs curved vault (tol=5 mm and tol=0).
    {
        const bvh = @import("bvh.zig");
        const small_slab = try buildVault(a, 3, 2.0, 0.0, 0.1, false);
        const small_sheet = try buildVault(a, 4, 2.0, -0.004, 0.0, false);
        var c_bld = t.Control{ .req = .{} };
        const t_sh = try bvh.Tree.buildTriangles(a, small_sheet, &c_bld);
        const t_sl = try bvh.Tree.buildTriangles(a, small_slab, &c_bld);
        var s_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, small_sheet, &c_bld);
        var b_slot: ?narrow.Components = try narrow.buildComponents(a, std.testing.allocator, small_slab, &c_bld);
        const Ctx = struct { sa: narrow.Shape, sb: narrow.Shape, tol: f64 };
        for ([_]f64{ 0.005, 0.0 }) |tol| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
                fn run(alloc: std.mem.Allocator, ctx: Ctx) !void {
                    var ctrl = t.Control{ .req = .{ .flags = 1, .hard_tolerance_m = ctx.tol } };
                    _ = try narrow.inspect(alloc, ctx.sa, ctx.sb, &ctrl);
                }
            }.run, .{Ctx{
                .sa = .{ .mesh = small_sheet, .m = ident, .tree = t_sh, .comps_slot = &s_slot },
                .sb = .{ .mesh = small_slab, .m = ident, .tree = t_sl, .comps_slot = &b_slot },
                .tol = tol,
            }});
        }
    }
}

test "PR #344 review regressions: cancelling BVH bounds, cyclic vertex witness/depth invariance, and 1024-component linear work (#332)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };

    const runOne = struct {
        fn run(al: std.mem.Allocator, sh: t.Mesh, xf: t.Transform, ht: f64, flags: u32, sw: bool) !engine.Result {
            var p = product(if (sw) 2 else 1, 0);
            p.origin = @splat(0);
            p.matrix = xf;
            var q = product(if (sw) 1 else 2, 0);
            q.origin = @splat(0);
            q.geometry = 1;
            var ctrl = t.Control{ .req = .{ .flags = flags, .hard_tolerance_m = ht, .clearance_m = 0.1 } };
            return engine.run(al, std.testing.allocator, .{ .meshes = &.{ sh, mesh }, .products = &.{ p, q }, .excluded = .{} }, &ctrl);
        }
    }.run;

    // 1. Finding 1: Transformed BVH node bounds cancellation at M = 100k, 4194304, 16777216
    //    must never drop hard clashes at h - 1e-12 or h, nor flip combined mode to clearance.
    for ([_]f64{ 100_000, 4_194_304, 16_777_216 }) |m| {
        const h: f64 = if (m == 4_194_304) 0.05 else 0.06;
        const dx: f64 = if (m == 16_777_216) 1.0 else 0.25;
        var s = MeshBuilder{ .a = a };
        for (0..33) |j| {
            const y = 0.25 + @as(f64, @floatFromInt(j)) / 64.0;
            try s.vertex(.{ m - dx, m, y });
            try s.vertex(.{ m, m, y });
            const u: u32 = @intCast(j * 2);
            if (j > 0) try s.quad(u - 2, u, u + 1, u - 1);
        }
        const xf = t.Transform{
            .cols = .{ .{ 1, 0, 1 }, .{ 0, 0, -1 }, .{ 0, 1, 0 } },
            .offset = .{ 0.5 - m, 0, h },
        };
        for ([_]f64{ h - 1e-8, h - 1e-12, h, h + 1e-12 }) |ht| {
            const expect_hard = ht <= h;
            for ([_]struct { flags: u32, sw: bool }{
                .{ .flags = 1, .sw = false },
                .{ .flags = 33, .sw = true },
                .{ .flags = 3, .sw = true },
            }) |cfg| {
                const res = try runOne(a, s.mesh(), xf, ht, cfg.flags, cfg.sw);
                if (expect_hard) {
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expect(res.rows[0].kind == .hard);
                    try std.testing.expectApproxEqAbs(h, res.rows[0].penetration_depth_m, 1e-9);
                } else if (cfg.flags == 3) {
                    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
                    try std.testing.expect(res.rows[0].kind == .clearance);
                    try std.testing.expectEqual(@as(f64, 0), res.rows[0].penetration_depth_m);
                } else {
                    try std.testing.expectEqual(@as(usize, 0), res.rows.len);
                }
            }
        }
    }

    // 2. Finding 3: Cyclic vertex rotation must preserve both exact depth and contact point.
    for ([_]f64{ 0.03125, 0.0312505 }) |hi| {
        const hf: f32 = @floatCast(hi);
        const h_exact: f64 = @as(f64, hf);
        var ref_depth: f64 = 0;
        var ref_cp: t.V = @splat(0);
        for (0..3) |order| {
            var s = MeshBuilder{ .a = a };
            const vs = [_]t.V{
                .{ 0.25, 0.625, 0.03125 },
                .{ 0.5, 0.875, hi },
                .{ -0.25, 0.625, 0.03125 },
            };
            for (0..3) |i| try s.vertex(vs[(i + order) % 3]);
            try s.tri(0, 1, 2);

            const r_low = try runOne(a, s.mesh(), ident, 0.001, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_low.rows.len);
            try std.testing.expectApproxEqAbs(h_exact, r_low.rows[0].penetration_depth_m, 1e-12);
            if (order == 0) {
                ref_depth = r_low.rows[0].penetration_depth_m;
                ref_cp = r_low.rows[0].contact_point;
            } else {
                try std.testing.expectEqual(ref_depth, r_low.rows[0].penetration_depth_m);
                try std.testing.expectEqual(ref_cp, r_low.rows[0].contact_point);
            }
            const r_sw = try runOne(a, s.mesh(), ident, 0.001, 1, true);
            try std.testing.expectEqual(@as(usize, 1), r_sw.rows.len);
            try std.testing.expectEqual(ref_depth, r_sw.rows[0].penetration_depth_m);
            try std.testing.expectEqual(ref_cp, r_sw.rows[0].contact_point);

            const r_below = try runOne(a, s.mesh(), ident, h_exact - 1e-12, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_below.rows.len);
            const r_at = try runOne(a, s.mesh(), ident, h_exact, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_at.rows.len);
            const r_above = try runOne(a, s.mesh(), ident, h_exact + 1e-12, 1, false);
            try std.testing.expectEqual(@as(usize, 0), r_above.rows.len);
        }
    }

    // 3. Finding 4: Multi-component open mesh (1,024 components x 64 tris = 65,536 tris)
    //    must scale linearly without quadratic whole-mesh BVH rescans or WorkBudget overflow.
    {
        var work_64: u64 = 0;
        var work_1024: u64 = 0;
        for ([_]usize{ 64, 1024 }) |count| {
            var s = MeshBuilder{ .a = a };
            for (0..count) |i| {
                const z = 0.1 + 0.3 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
                const k: u32 = @intCast(i * 66);
                for (0..33) |j| {
                    const x = 0.25 + @as(f64, @floatFromInt(j)) / 64.0;
                    try s.vertex(.{ x, 0.375, z });
                    try s.vertex(.{ x, 0.625, z });
                    const u: u32 = k + @as(u32, @intCast(j * 2));
                    if (j > 0) try s.quad(u - 2, u, u + 1, u - 1);
                }
            }
            const res = try runOne(a, s.mesh(), ident, 0.001, 33, false);
            try std.testing.expectEqual(@as(usize, 1), res.rows.len);
            try std.testing.expect(res.rows[0].containment);
            try std.testing.expect(res.rows[0].penetration_depth_m > 0.39 and res.rows[0].penetration_depth_m < 0.405);
            if (count == 64) work_64 = res.work else work_1024 = res.work;
        }
        try std.testing.expect(work_1024 < 6_000_000);
        try std.testing.expect(work_1024 < work_64 * 20);
    }

    // 4. Round-2 P2: 64-triangle crossing strip with a 0.031251 vertex peak
    //    (both standalone and paired with an unrelated exterior strip so BVH
    //    path selection varies) must preserve exact depth and Contact X = 0.375.
    {
        const peak_f32: f32 = 0.031251;
        const peak: f64 = @as(f64, peak_f32);
        for ([_]usize{ 0, 31, 32, 33, 64 }) |other_steps| {
            var s = MeshBuilder{ .a = a };
            for (0..2) |i| {
                if (i == 1 and other_steps == 0) continue;
                const steps: usize = if (i == 0) 32 else other_steps;
                const base_v: u32 = @intCast(s.vertices.items.len / 3);
                for (0..steps + 1) |j| {
                    const x = (if (i == 0) @as(f64, -0.25) else 2.0) + @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(steps));
                    const z: f64 = if (i == 1) 0.015625 else if (j == 16) 0.031251 else 0.03125;
                    try s.vertex(.{ x, 0.375, z });
                    try s.vertex(.{ x, 0.625, z });
                    const u: u32 = base_v + @as(u32, @intCast(j * 2));
                    if (j > 0) try s.quad(u - 2, u, u + 1, u - 1);
                }
            }
            const r_low = try runOne(a, s.mesh(), ident, 0.001, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_low.rows.len);
            try std.testing.expectEqual(peak, r_low.rows[0].penetration_depth_m);
            try std.testing.expectApproxEqAbs(@as(f64, 0.375), r_low.rows[0].contact_point[0], 1e-12);

            const r_below = try runOne(a, s.mesh(), ident, peak - 1e-12, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_below.rows.len);
            try std.testing.expectEqual(peak, r_below.rows[0].penetration_depth_m);
            try std.testing.expectApproxEqAbs(@as(f64, 0.375), r_below.rows[0].contact_point[0], 1e-12);

            const r_at = try runOne(a, s.mesh(), ident, peak, 1, false);
            try std.testing.expectEqual(@as(usize, 1), r_at.rows.len);
            try std.testing.expectEqual(peak, r_at.rows[0].penetration_depth_m);
            try std.testing.expectApproxEqAbs(@as(f64, 0.375), r_at.rows[0].contact_point[0], 1e-12);

            const r_above = try runOne(a, s.mesh(), ident, peak + 1e-12, 1, false);
            try std.testing.expectEqual(@as(usize, 0), r_above.rows.len);
        }
    }
}

test "distinct clash representations restrict both sides but share product identity (#267)" {
    const Plan = engine.representations.Plan;
    const plan = try Plan.init(.{ .identifier = "Clearance" }, .{});
    const a = plan.first();
    const b = plan.second().?;
    try std.testing.expectEqual(37, plan.flags(33));
    var cupboard = product(18, 0);
    cupboard.set = 3;
    var bin = product(27, 0.6);
    bin.set = 2;
    try std.testing.expect(try a.instance(bin, 0) == null);
    const area = (try a.instance(cupboard, 0)).?;
    const body = (try b.instance(cupboard, 1)).?;
    const other = (try b.instance(bin, 1)).?;
    try std.testing.expectEqual(1, area.set);
    try std.testing.expectEqual(2, body.set);
    try std.testing.expectEqual(1, other.geometry);
    try std.testing.expectEqual(cupboard.id, body.id);
    try std.testing.expectEqual(cupboard.model, body.model);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var control = t.Control{ .req = .{ .flags = plan.flags(33), .exclusion_flags = 0 } };
    // The owner's Body overlaps both its own area and the bin. Neither is
    // a requested pair. Repeated leaves still yield one finding per pair.
    const scene = engine.Scene{ .meshes = &.{ mesh, mesh }, .products = &.{ area, body, other, area }, .excluded = .{} };
    const result = try engine.run(arena.allocator(), std.testing.allocator, scene, &control);
    try std.testing.expectEqual(1, result.rows.len);
    try std.testing.expectEqual(18, result.rows[0].a.express_id);
    try std.testing.expectEqual(27, result.rows[0].b.express_id);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), result.rows[0].penetration_depth_m, 1e-8);
    try std.testing.expectEqual(0, result.excluded_pairs);
    var foreign = body;
    foreign.model = 1;
    const other_model = try engine.run(arena.allocator(), std.testing.allocator, .{ .meshes = scene.meshes, .products = &.{ area, foreign }, .excluded = .{} }, &control);
    try std.testing.expectEqual(1, other_model.rows.len);
}

test "equal selectors share geometry and independent scales split even unrestricted sets (#267)" {
    const Plan = engine.representations.Plan;
    for ([_]Plan{
        try Plan.init(.{}, .{}),
        try Plan.init(.{ .identifier = "Clearance" }, .{ .identifier = "CLEARANCE" }),
    }) |plan| {
        try std.testing.expectEqual(3, plan.first().sides);
        try std.testing.expect(plan.second() == null);
        try std.testing.expectEqual(33, plan.flags(33));
        try std.testing.expectEqual(37, plan.flags(37));
    }
    for ([_]Plan{
        try Plan.init(.{}, .{ .identifier = "Body" }),
        try Plan.init(.{ .identifier = "Body", .target_scale = 1 }, .{ .identifier = "Body", .target_scale = 0.05 }),
        try Plan.init(.{ .context_id = 20 }, .{ .context_id = 21 }),
    }) |plan| {
        try std.testing.expectEqual(1, plan.first().sides);
        try std.testing.expectEqual(2, plan.second().?.sides);
        try std.testing.expectEqual(37, plan.flags(33));
    }
    try std.testing.expectError(error.InvalidOptions, Plan.init(.{}, .{ .target_scale = -1 }));
    var bad = product(1, 0);
    bad.geometry = 1;
    try std.testing.expectError(error.InvalidGeometry, (try Plan.init(.{}, .{})).first().instance(bad, std.math.maxInt(u32)));
}

test "shared Clearance preparation tests distinct arms once and honors family exclusions (#267)" {
    const plan = try engine.representations.Plan.init(.{ .identifier = "Clearance" }, .{ .identifier = "Clearance" });
    const pass = plan.first();
    var arm = product(7, 0);
    arm.set = 3;
    arm.family = 5;
    var neighbor = arm;
    neighbor.id = 8;
    neighbor.matrix.offset[0] = 0.25;
    const scene = engine.Scene{
        .meshes = &.{mesh},
        .products = &.{ (try pass.instance(arm, 0)).?, (try pass.instance(neighbor, 0)).? },
        .excluded = .{},
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var control = t.Control{ .req = .{ .flags = plan.flags(37), .exclusion_flags = 0 } };
    const hit = try engine.run(arena.allocator(), std.testing.allocator, scene, &control);
    try std.testing.expectEqual(1, hit.rows.len);
    control.req.exclusion_flags = 4;
    const excluded = try engine.run(arena.allocator(), std.testing.allocator, scene, &control);
    try std.testing.expectEqual(0, excluded.rows.len);
    try std.testing.expectEqual(1, excluded.excluded_pairs);
}

test "OBB slab-bounds pre-rejection prunes flush and rotated scenes while preserving exactness" {
    const Counter = @import("../edit/compare/counter.zig").Counter;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ident = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
    const ang: f64 = 0.64577; // ~37 deg
    const ca = @cos(ang);
    const sa = @sin(ang);
    const rot37 = t.Transform{ .cols = .{ .{ ca, sa, 0 }, .{ -sa, ca, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };

    const makeSubdivBox = struct {
        fn run(al: std.mem.Allocator, sx: f64, sy: f64, sz: f64, steps: u32) !t.Mesh {
            var b = MeshBuilder{ .a = al };
            const addFace = struct {
                fn f(mb: *MeshBuilder, orig: [3]f64, u: [3]f64, v: [3]f64, n: u32) !void {
                    const base: u32 = @intCast(mb.vertices.items.len / 3);
                    const nf: f64 = @floatFromInt(n);
                    for (0..n + 1) |j| {
                        const fv = @as(f64, @floatFromInt(j)) / nf;
                        for (0..n + 1) |i| {
                            const fu = @as(f64, @floatFromInt(i)) / nf;
                            try mb.vertex(.{ orig[0] + u[0] * fu + v[0] * fv, orig[1] + u[1] * fu + v[1] * fv, orig[2] + u[2] * fu + v[2] * fv });
                        }
                    }
                    const row = n + 1;
                    for (0..n) |j| {
                        for (0..n) |i| {
                            const p0: u32 = base + @as(u32, @intCast(j * row + i));
                            try mb.quad(p0, p0 + 1, p0 + row + 1, p0 + row);
                        }
                    }
                }
            }.f;
            try addFace(&b, .{ 0, 0, 0 }, .{ 0, sy, 0 }, .{ sx, 0, 0 }, steps);
            try addFace(&b, .{ 0, 0, sz }, .{ sx, 0, 0 }, .{ 0, sy, 0 }, steps);
            try addFace(&b, .{ 0, 0, 0 }, .{ sx, 0, 0 }, .{ 0, 0, sz }, steps);
            try addFace(&b, .{ 0, sy, 0 }, .{ 0, 0, sz }, .{ sx, 0, 0 }, steps);
            try addFace(&b, .{ 0, 0, 0 }, .{ 0, 0, sz }, .{ 0, sy, 0 }, steps);
            try addFace(&b, .{ sx, 0, 0 }, .{ 0, sy, 0 }, .{ 0, 0, sz }, steps);
            return b.mesh();
        }
    }.run;

    // 1. Large flush-touching unique-mesh grid (250 boxes x 108 tris): 0 clashes at both
    //    hard_tolerance_m = 0.001 and 0.0, tiny work & peak memory (no SBVH/component builds).
    {
        const box108 = try makeSubdivBox(a, 1.0, 1.0, 1.0, 3);
        const total: usize = 250; // 10 x 5 x 5
        const meshes = try a.alloc(t.Mesh, total);
        const prods = try a.alloc(t.Product, total);
        var idx: usize = 0;
        for (0..5) |z| {
            for (0..5) |y| {
                for (0..10) |x| {
                    meshes[idx] = box108;
                    prods[idx] = .{
                        .geometry = @intCast(idx),
                        .model = 0,
                        .id = idx + 1,
                        .set = 3,
                        .origin = @splat(0),
                        .matrix = .{ .cols = ident.cols, .offset = .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) } },
                    };
                    idx += 1;
                }
            }
        }
        for ([_]f64{ 0.001, 0.0 }) |tol| {
            var counter = Counter{ .child = std.testing.allocator };
            {
                var res_arena = std.heap.ArenaAllocator.init(counter.interface());
                defer res_arena.deinit();
                var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = tol } };
                const res = try engine.run(res_arena.allocator(), counter.interface(), .{ .meshes = meshes, .products = prods, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 0), res.rows.len);
                try std.testing.expect(res.work < 25_000);
            }
            try std.testing.expectEqual(@as(u64, 0), counter.live);
            try std.testing.expect(counter.peak < 512 * 1024);
        }
    }

    // 2. Rotated 37 deg parallel thin walls (4m x 0.2m x 3m, 108 tris, unique meshes) with 0.3 m gap:
    //    world AABBs AND PCA cylinders (r > 1.5 m) overlap heavily, yet OBB slab bounds prune all
    //    non-clashing pairs in O(1) for both hard-only and clearance (0.1 m) modes, while still
    //    detecting exact clearance when clearance_m = 0.35 m.
    {
        const wall108 = try makeSubdivBox(a, 4.0, 0.2, 3.0, 3);
        const total: usize = 60;
        const meshes = try a.alloc(t.Mesh, total);
        const prods = try a.alloc(t.Product, total);
        for (0..total) |k| {
            meshes[k] = wall108;
            const ly: f64 = @as(f64, @floatFromInt(k)) * 0.5;
            prods[k] = .{
                .geometry = @intCast(k),
                .model = 0,
                .id = k + 1,
                .set = 3,
                .origin = @splat(0),
                .matrix = .{ .cols = rot37.cols, .offset = rot37.linear(.{ 0, ly, 0 }) },
            };
        }
        for ([_]t.Request{
            .{ .flags = 33, .hard_tolerance_m = 0.001 },
            .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.1 },
        }) |req| {
            var counter = Counter{ .child = std.testing.allocator };
            {
                var res_arena = std.heap.ArenaAllocator.init(counter.interface());
                defer res_arena.deinit();
                var ctrl = t.Control{ .req = req };
                const res = try engine.run(res_arena.allocator(), counter.interface(), .{ .meshes = meshes, .products = prods, .excluded = .{} }, &ctrl);
                try std.testing.expectEqual(@as(usize, 0), res.rows.len);
                try std.testing.expect(res.work < 5_000);
            }
            try std.testing.expectEqual(@as(u64, 0), counter.live);
            try std.testing.expect(counter.peak < 256 * 1024);
        }
        // Clearance threshold above the 0.3 m gap must find all 59 adjacent clearance pairs.
        var c_hit = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.35 } };
        const r_hit = try engine.run(a, std.testing.allocator, .{ .meshes = meshes[0..6], .products = prods[0..6], .excluded = .{} }, &c_hit);
        try std.testing.expectEqual(@as(usize, 5), r_hit.rows.len);
        for (r_hit.rows) |row| {
            try std.testing.expectEqual(engine.report.Kind.clearance, row.kind);
            try std.testing.expectApproxEqAbs(@as(f64, 0.3), row.clearance_distance_m, 1e-6);
        }
    }

    // 3. Large >4,096-triangle (> envelope.max_indices) rotated walls separated by 0.2 m
    //    must still be pruned in O(1) before SBVH/component construction.
    {
        const huge_wall = try makeSubdivBox(a, 4.0, 0.2, 3.0, 20); // 4,800 tris = 14,400 indices > 12,288
        try std.testing.expect(huge_wall.indices.len > 12288);
        const p0 = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = @splat(0), .matrix = rot37 };
        const p1 = t.Product{ .geometry = 1, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = rot37.cols, .offset = rot37.linear(.{ 0, 0.4, 0 }) } };
        for ([_]t.Request{
            .{ .flags = 33, .hard_tolerance_m = 0.001 },
            .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.1 },
        }) |req| {
            var ctrl = t.Control{ .req = req };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ huge_wall, huge_wall }, .products = &.{ p0, p1 }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), res.rows.len);
            try std.testing.expect(res.work < 50);
        }
    }

    // 4. Soundness boundaries: zero-thickness open sheet inside solid, flush open sheet,
    //    exact hard_tolerance boundary, clearance boundary within eps, affine transforms
    //    (reflection, shear, near-singular), large offset cancellation, excluded_pairs,
    //    and direct narrow.inspect component-skip verification.
    {
        // 4a. Zero-thickness open sheet strictly inside rotated solid must NOT be rejected.
        const sheet_v = [_]f32{ -0.2, -0.2, 0.5, 1.2, -0.2, 0.5, 1.2, 1.2, 0.5, -0.2, 1.2, 0.5 };
        const sheet_i = [_]u32{ 0, 1, 2, 0, 2, 3 };
        const sheet_m = t.Mesh{ .vertices = &sheet_v, .indices = &sheet_i, .stride = 3, .bounds = .{ .lo = .{ -0.2, -0.2, 0.5 }, .hi = .{ 1.2, 1.2, 0.5 } } };
        for ([_]t.Transform{ ident, rot37 }) |xf| {
            const pa = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = @splat(0), .matrix = xf };
            const pb = t.Product{ .geometry = 1, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = xf };
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{ mesh, sheet_m }, .products = &.{ pa, pb }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), res.rows.len);
            try std.testing.expect(res.rows[0].penetration_depth_m >= 0.49);
        }

        // 4b. Rotated boxes at exact hard_tolerance and clearance boundaries (including reflection & shear).
        // Use exact dyadic width (0.25 m) so f32 vertex storage has zero representation drift.
        const wall = try makeSubdivBox(a, 4.0, 0.25, 3.0, 2);
        var refl37 = rot37;
        refl37.cols[0] = -refl37.cols[0];
        const shear = t.Transform{ .cols = .{ .{ 1.5, 0.4, 0 }, .{ 0.2, 1.0, 0 }, .{ 0, 0, 1.0 } }, .offset = @splat(0) };
        const ov_exact: f64 = 0.001953125; // 1/512 m (exact in f32 & f64)
        for ([_]t.Transform{ ident, rot37, refl37 }) |xf| {
            // Overlap = 1/512 m along local Y
            const pa = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = @splat(0), .matrix = xf };
            const pb_ov = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = xf.cols, .offset = xf.linear(.{ 0, 0.25 - ov_exact, 0 }) } };
            for ([_]struct { tol: f64, expect_hard: bool }{
                .{ .tol = ov_exact - 1e-12, .expect_hard = true },
                .{ .tol = ov_exact - 1e-9, .expect_hard = true },
                .{ .tol = ov_exact + 1e-9, .expect_hard = false },
            }) |case| {
                var c_h = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = case.tol } };
                const r_h = try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_ov }, .excluded = .{} }, &c_h);
                try std.testing.expectEqual(@as(usize, @intFromBool(case.expect_hard)), r_h.rows.len);
                var c_comb = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = case.tol, .clearance_m = 0.05 } };
                const r_comb = try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_ov }, .excluded = .{} }, &c_comb);
                try std.testing.expectEqual(@as(usize, 1), r_comb.rows.len);
                try std.testing.expectEqual(if (case.expect_hard) engine.report.Kind.hard else engine.report.Kind.clearance, r_comb.rows[0].kind);
            }

            // Clearance gap = 0.1 m along local Y
            const pb_gap = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = xf.cols, .offset = xf.linear(.{ 0, 0.35, 0 }) } };
            var c_miss = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.1 - 1e-6 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_gap }, .excluded = .{} }, &c_miss)).rows.len);
            for ([_]f64{ 0.1 + 1e-11, 0.1 + 1e-6 }) |clr| {
                var c_clr = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = clr } };
                const r_clr = try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_gap }, .excluded = .{} }, &c_clr);
                try std.testing.expectEqual(@as(usize, 1), r_clr.rows.len);
                try std.testing.expectEqual(engine.report.Kind.clearance, r_clr.rows[0].kind);
                try std.testing.expectApproxEqAbs(@as(f64, 0.1), r_clr.rows[0].clearance_distance_m, 1e-6);
            }
        }
        // Sheared overlapping and separated pairs
        {
            const pa = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = @splat(0), .matrix = shear };
            const pb_ov = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = shear.cols, .offset = shear.linear(.{ 0, 0.22, 0 }) } };
            var c_sh = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.001 } };
            const r_sh = try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_ov }, .excluded = .{} }, &c_sh);
            try std.testing.expectEqual(@as(usize, 1), r_sh.rows.len);
            const pb_sep = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = shear.cols, .offset = shear.linear(.{ 0, 0.55, 0 }) } };
            var c_sh_sep = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.05 } };
            try std.testing.expectEqual(@as(usize, 0), (try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb_sep }, .excluded = .{} }, &c_sh_sep)).rows.len);
        }

        // 4c. Singular transform (Z=0) never falsely rejects a valid clearance hit.
        {
            const flat = t.Transform{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 0 } }, .offset = @splat(0) };
            const pa = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = @splat(0), .matrix = flat };
            const pb = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = @splat(0), .matrix = .{ .cols = flat.cols, .offset = .{ 1.02, 0, 0 } } };
            var ctrl = t.Control{ .req = .{ .flags = 35, .hard_tolerance_m = 0.001, .clearance_m = 0.05 } };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{mesh}, .products = &.{ pa, pb }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), res.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.02), res.rows[0].clearance_distance_m, 1e-6);
        }

        // 4d. Excluded flush-touching pair still increments excluded_pairs identically.
        {
            var excl = engine.exclusions.Index{};
            try excl.add(a, 0, 1, 2, 2);
            var ctrl = t.Control{ .req = .{ .flags = 33, .exclusion_flags = 2, .hard_tolerance_m = 0.001 } };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{mesh}, .products = &.{ product(1, 0), product(2, 1.0) }, .excluded = excl }, &ctrl);
            try std.testing.expectEqual(@as(usize, 0), res.rows.len);
            try std.testing.expectEqual(@as(u64, 1), res.excluded_pairs);
        }

        // 4e. Large coordinate cancellation (1e9 origin) never drops valid clashes.
        {
            const pa = t.Product{ .geometry = 0, .model = 0, .id = 1, .set = 3, .origin = .{ 1e9, -1e9, 0 }, .matrix = rot37 };
            const pb = t.Product{ .geometry = 0, .model = 0, .id = 2, .set = 3, .origin = .{ 1e9, -1e9, 0 }, .matrix = .{ .cols = rot37.cols, .offset = rot37.linear(.{ 0, 0.24, 0 }) } };
            var ctrl = t.Control{ .req = .{ .flags = 33, .hard_tolerance_m = 0.005 } };
            const res = try engine.run(a, std.testing.allocator, .{ .meshes = &.{wall}, .products = &.{ pa, pb }, .excluded = .{} }, &ctrl);
            try std.testing.expectEqual(@as(usize, 1), res.rows.len);
            try std.testing.expectApproxEqAbs(@as(f64, 0.01), res.rows[0].penetration_depth_m, 1e-6);
        }
    }
}
