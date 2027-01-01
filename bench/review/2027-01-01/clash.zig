const std = @import("std");
const slopifc = @import("slopifc");
const clash = slopifc.clash;
const t = clash.types;

/// Build a closed subdivided rectangular box [0, sx] x [0, sy] x [0, sz] with `n x n` quads per face (12*n*n tris).
fn makeSubdivBox(alloc: std.mem.Allocator, sx: f64, sy: f64, sz: f64, n: u32) !t.Mesh {
    var verts: std.ArrayList(f32) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    const addFace = struct {
        fn run(al: std.mem.Allocator, vs: *std.ArrayList(f32), idx: *std.ArrayList(u32), origin: [3]f64, u: [3]f64, v: [3]f64, steps: u32) !void {
            const base: u32 = @intCast(vs.items.len / 3);
            const s_f: f64 = @floatFromInt(steps);
            for (0..steps + 1) |j| {
                const fv = @as(f64, @floatFromInt(j)) / s_f;
                for (0..steps + 1) |i| {
                    const fu = @as(f64, @floatFromInt(i)) / s_f;
                    try vs.appendSlice(al, &.{
                        @floatCast(origin[0] + u[0] * fu + v[0] * fv),
                        @floatCast(origin[1] + u[1] * fu + v[1] * fv),
                        @floatCast(origin[2] + u[2] * fu + v[2] * fv),
                    });
                }
            }
            const row = steps + 1;
            for (0..steps) |j| {
                for (0..steps) |i| {
                    const a: u32 = base + @as(u32, @intCast(j * row + i));
                    const b: u32 = a + 1;
                    const c: u32 = a + row + 1;
                    const d: u32 = a + row;
                    try idx.appendSlice(al, &.{ a, b, c, a, c, d });
                }
            }
        }
    }.run;
    // Outward-oriented faces
    try addFace(alloc, &verts, &indices, .{ 0, 0, 0 }, .{ 0, sy, 0 }, .{ sx, 0, 0 }, n); // z=0 (-z)
    try addFace(alloc, &verts, &indices, .{ 0, 0, sz }, .{ sx, 0, 0 }, .{ 0, sy, 0 }, n); // z=sz (+z)
    try addFace(alloc, &verts, &indices, .{ 0, 0, 0 }, .{ sx, 0, 0 }, .{ 0, 0, sz }, n); // y=0 (-y)
    try addFace(alloc, &verts, &indices, .{ 0, sy, 0 }, .{ 0, 0, sz }, .{ sx, 0, 0 }, n); // y=sy (+y)
    try addFace(alloc, &verts, &indices, .{ 0, 0, 0 }, .{ 0, 0, sz }, .{ 0, sy, 0 }, n); // x=0 (-x)
    try addFace(alloc, &verts, &indices, .{ sx, 0, 0 }, .{ 0, sy, 0 }, .{ 0, 0, sz }, n); // x=sx (+x)
    return .{
        .vertices = verts.items,
        .indices = indices.items,
        .stride = 3,
        .bounds = .{ .lo = .{ 0, 0, 0 }, .hi = .{ sx, sy, sz } },
    };
}

// Every product has its own geometry ID. The vertex buffers may be shared,
// but the engine must decide independently whether to build each index.
const Case = enum { flush, overlaps, separated, clearance, disjoint, witness };

// Flush faces have many equally close points. Bake the rotation into the
// vertices to exercise PCA tree traversal and compare the chosen witnesses.
fn obliqueBrace(a: std.mem.Allocator) !t.Mesh {
    var mesh = try makeSubdivBox(a, 4, 0.2, 0.25, 3);
    const vertices = try a.dupe(f32, mesh.vertices);
    mesh.vertices = vertices;
    mesh.bounds = t.Box.point(@splat(0));
    for (0..vertices.len / 3) |i| {
        const p = vertices[3 * i ..][0..3];
        const x = p[0];
        const y = p[1];
        p[0] = 0.8 * x - 0.6 * y;
        p[1] = 0.6 * x + 0.8 * y;
        mesh.bounds = mesh.bounds.join(t.Box.point(.{ p[0], p[1], p[2] }));
    }
    return mesh;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    for (std.meta.tags(Case)) |case| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const walls = case == .separated or case == .clearance;
        const clearance = walls or case == .witness;
        const count: usize = if (walls) 1000 else if (case == .witness) 2 else 2000;
        const mesh = switch (case) {
            .witness => try obliqueBrace(a),
            .separated, .clearance => try makeSubdivBox(a, 4, 0.2, 3, 3),
            else => try makeSubdivBox(a, 1, 1, 1, 3),
        };
        const meshes = try a.alloc(t.Mesh, count);
        @memset(meshes, mesh);
        const products = try a.alloc(t.Product, count);
        const angle: f64 = if (walls) 0.64577 else 0;
        const c = @cos(angle);
        const s = @sin(angle);
        const rot = t.Transform{ .cols = .{ .{ c, s, 0 }, .{ -s, c, 0 }, .{ 0, 0, 1 } }, .offset = @splat(0) };
        for (products, 0..) |*product, i| {
            const x: f64 = @floatFromInt(if (walls) i / 50 else i % 20);
            const y: f64 = @floatFromInt(if (walls) i % 50 else (i / 20) % 10);
            const z: f64 = @floatFromInt(if (walls) 0 else i / 200);
            var offset: t.V = .{ x, y, z };
            if (case == .witness) offset = .{ 0, 0, x * 0.25 };
            if (case == .overlaps and z == 5 and y == 5 and i % 2 == 1) offset[0] -= 0.05;
            if (case == .disjoint) offset *= @as(t.V, @splat(1.5));
            if (walls) {
                offset = .{ x * 5, y * @as(f64, if (case == .clearance) 0.25 else 0.5), 0 };
                if (case == .separated and i < 10 and i % 2 == 1) offset[1] -= 0.35;
            }
            product.* = .{
                .geometry = @intCast(i),
                .model = 0,
                .id = i + 1,
                .set = 3,
                .origin = @splat(0),
                .matrix = .{ .cols = rot.cols, .offset = rot.linear(offset) },
            };
        }
        const scene = clash.Scene{ .meshes = meshes, .products = products, .excluded = .{} };
        var digest: [32]u8 = undefined;
        var times: [7]i64 = undefined;
        const expected: usize = switch (case) {
            .flush, .disjoint => 0,
            .overlaps => 10,
            .separated => 5,
            .clearance => 980,
            .witness => 1,
        };
        for (0..times.len + 1) |run| {
            var result = std.heap.ArenaAllocator.init(allocator);
            defer result.deinit();
            var ctrl = t.Control{ .req = .{ .flags = if (clearance) 35 else 33, .hard_tolerance_m = 0.001, .clearance_m = if (clearance) 0.1 else 0 } };
            const start = std.Io.Clock.awake.now(init.io);
            const found = try clash.run(result.allocator(), allocator, scene, &ctrl);
            const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds();
            if (found.partial or found.excluded_pairs != 0 or found.rows.len != expected) return error.WrongResult;
            const bytes = try std.json.Stringify.valueAlloc(result.allocator(), found.rows, .{});
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            if (run == 0) {
                digest = hash;
            } else {
                if (!std.mem.eql(u8, &hash, &digest)) return error.UnstableResult;
                times[run - 1] = @intCast(elapsed);
            }
        }
        std.mem.sort(i64, &times, {}, std.sort.asc(i64));
        std.debug.print("{s} {d} rows {d:.3} ms {x}\n", .{
            @tagName(case), expected, @as(f64, @floatFromInt(times[times.len / 2])) / 1e6, digest,
        });
    }
}
