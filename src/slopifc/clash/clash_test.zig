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
