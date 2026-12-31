const std = @import("std");
pub const types = @import("types.zig");
pub const representations = @import("representations.zig");
pub const exclusions = @import("exclusions.zig");
pub const report = @import("report.zig");
const narrow = @import("narrow.zig");
const envelope = @import("envelope.zig");
const bvh = @import("bvh.zig");
const Tree = bvh.Tree;
const Box = types.Box;
pub const Scene = struct { meshes: []const types.Mesh, products: []const types.Product, excluded: exclusions.Index };
pub const Result = struct { rows: []report.Finding, partial: bool, work: u64, excluded_pairs: u64 = 0 };
const ElementKey = struct { ma: u32, mb: u32, a: u64, b: u64 };
noinline fn shape(s: Scene, p: types.Product, origin: types.V, trees: []?Tree, comps: []?narrow.Components, arena: std.mem.Allocator, scratch: std.mem.Allocator, c: *types.Control) !narrow.Shape {
    const mesh = s.meshes[p.geometry];
    const n = mesh.indices.len / 3;
    if (n >= 16 and trees[p.geometry] == null) {
        if (n <= 8192) {
            const raw = try Tree.buildTriangles(scratch, mesh, c);
            defer raw.deinit(scratch);
            const nodes = try arena.dupe(bvh.Node, raw.nodes);
            errdefer arena.free(nodes);
            const ids = try arena.dupe(u32, raw.ids);
            trees[p.geometry] = .{ .nodes = nodes, .ids = ids, .has_dups = raw.has_dups };
        } else {
            const boxes = try scratch.alloc(Box, n);
            defer scratch.free(boxes);
            for (boxes, 0..) |*b, i| {
                try c.tick();
                b.* = Box.triangle(mesh.triangle(@intCast(i)));
            }
            const raw = try Tree.build(scratch, boxes, c);
            defer raw.deinit(scratch);
            const nodes = try arena.dupe(bvh.Node, raw.nodes);
            errdefer arena.free(nodes);
            const ids = try arena.dupe(u32, raw.ids);
            trees[p.geometry] = .{ .nodes = nodes, .ids = ids };
        }
    }
    var matrix = p.matrix;
    matrix.offset += p.origin - origin;
    return .{ .mesh = mesh, .m = matrix, .tree = trees[p.geometry], .flipped = matrix.determinant() < 0, .comps_slot = &comps[p.geometry], .cache_alloc = arena };
}
// Allocators are job-owned. Scratch dies on return. The result and its UUIDs
// live in the caller's result arena.
pub noinline fn run(result: std.mem.Allocator, scratch: std.mem.Allocator, s: Scene, c: *types.Control) !Result {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const alloc = arena.allocator();
    var rows: std.ArrayList(report.Finding) = .empty;
    var seen: std.AutoHashMapUnmanaged(ElementKey, usize) = .{};
    const trees = try alloc.alloc(?Tree, s.meshes.len);
    @memset(trees, null);
    const comps = try alloc.alloc(?narrow.Components, s.meshes.len);
    @memset(comps, null);
    const cylinders = try alloc.alloc(?envelope.Cylinder, s.meshes.len);
    @memset(cylinders, null);
    const boxes = try alloc.alloc(Box, s.products.len);
    var origin: types.V = @splat(types.inf);
    for (s.products) |p| origin = @min(origin, p.origin);
    for (s.products, boxes) |p, *b| {
        try c.tick();
        var m = p.matrix;
        m.offset += p.origin - origin;
        b.* = m.bounds(s.meshes[p.geometry].bounds);
    }
    const tree = blk: {
        const raw = try Tree.build(scratch, boxes, c);
        defer raw.deinit(scratch);
        const nodes = try alloc.dupe(bvh.Node, raw.nodes);
        errdefer alloc.free(nodes);
        const ids = try alloc.dupe(u32, raw.ids);
        break :blk Tree{ .nodes = nodes, .ids = ids };
    };
    const limit = if (c.req.flags & 2 != 0) c.req.clearance_m * c.req.clearance_m else 0;
    const cross_set = c.req.flags & 4 != 0;
    const between = c.req.flags & 64 != 0;
    const masks = try alloc.alloc(u32, if (cross_set) tree.nodes.len else 0);
    for (0..masks.len) |k| {
        const i = masks.len - 1 - k;
        const node = tree.nodes[i];
        var mask: u32 = 0;
        if (node.count == 0) {
            mask = masks[node.first] | masks[node.first + 1];
        } else for (tree.ids[node.first..][0..node.count]) |j| {
            mask |= s.products[j].set;
        }
        masks[i] = mask;
    }
    var partial = false;
    var excluded_pairs: u64 = 0;
    outer: for (s.products, 0..) |prod, i| {
        const desired = ((prod.set & 1) << 1) | ((prod.set & 2) >> 1);
        if (cross_set and desired == 0) continue;
        var stack: [65]u32 = undefined;
        stack[0] = 0;
        var sp: usize = 1;
        while (sp > 0) {
            try c.tick();
            sp -= 1;
            if (cross_set and masks[stack[sp]] & desired == 0) continue;
            const node = tree.nodes[stack[sp]];
            if (node.box().distance(boxes[i]) > limit) continue;
            if (node.count == 0) {
                stack[sp] = node.first;
                stack[sp + 1] = node.first + 1;
                sp += 2;
                continue;
            }
            for (tree.ids[node.first..][0..node.count]) |j| {
                if (i >= j) continue;
                const other = s.products[j];
                if (prod.model == other.model and (between or prod.id == other.id)) continue;
                if (cross_set and desired & other.set == 0) continue;
                if (boxes[i].distance(boxes[j]) > limit) continue;
                if (s.excluded.excludes(prod, other, c.req.exclusion_flags)) {
                    excluded_pairs += 1;
                    continue;
                }
                if (try envelope.reject(s.meshes, prod, other, boxes[i], boxes[j], origin, cylinders, c)) continue;
                const swap = prod.model > other.model or (prod.model == other.model and prod.id > other.id);
                const a = if (swap) other else prod;
                const b = if (swap) prod else other;
                const sa = try shape(s, a, origin, trees, comps, alloc, scratch, c);
                const sb = try shape(s, b, origin, trees, comps, alloc, scratch, c);
                const h = try narrow.inspect(scratch, sa, sb, c);
                const hard = h.depth > 0 and h.depth >= c.req.hard_tolerance_m;
                const kind: report.Kind = if (hard and c.req.flags & 1 != 0) .hard else if (!hard and h.closest.sq < limit) .clearance else continue;
                const box = if (hard) h.box else Box.point(h.closest.a).join(Box.point(h.closest.b));
                const k = ElementKey{ .ma = a.model, .mb = b.model, .a = a.id, .b = b.id };
                const idx = seen.get(k);
                if (idx == null and rows.items.len >= c.req.max_findings) {
                    if (c.req.flags & 16 != 0) return error.FindingsLimit;
                    partial = true;
                    break :outer;
                }
                var row = report.Finding{ .kind = kind, .a = report.Element.from(a), .b = report.Element.from(b), .clash_id = "", .clash_aabb = .{ box.lo + origin, box.hi + origin }, .contact_point = box.center() + origin, .penetration_depth_m = if (hard) h.depth else 0, .clearance_distance_m = if (hard) 0 else @sqrt(h.closest.sq), .containment = h.contained, .witness_a = if (hard) box.center() + origin else h.closest.a + origin, .witness_b = if (hard) box.center() + origin else h.closest.b + origin };
                if (idx) |n| {
                    if (!report.Finding.less({}, row, rows.items[n])) continue;
                }
                row.clash_id = try report.uuid(result, kind, a, b);
                if (idx) |n| rows.items[n] = row else {
                    try seen.put(alloc, k, rows.items.len);
                    try rows.append(result, row);
                }
            }
        }
    }
    if (c.poll) |poll| if (poll()) return error.Cancelled;
    std.sort.heap(report.Finding, rows.items, {}, report.Finding.less);
    return .{ .rows = rows.items, .partial = partial, .work = c.work, .excluded_pairs = excluded_pairs };
}

/// The renderer emits adjacent geometry rows per colour, with matching
/// occurrence runs. Reconstruct the original shell once, before the BVH
/// treats its individual open faces as independent solids. Both loaders
/// skip the now-empty continuation meshes.
pub fn joinFacePartitions(a: std.mem.Allocator, meshes: []types.Mesh, geometry: []const u32, flags: []const u8, entities: []const u32, matrices: []const f32, c: *types.Control) !void {
    const continuation = @import("../materials/color.zig").face_continuation;
    var i: usize = 0;
    while (i < flags.len) {
        if (i % 1024 == 0) try c.tick();
        if (flags[i] & continuation == 0) {
            i += 1;
            continue;
        }
        if (i == 0 or geometry[i - 1] >= meshes.len) return error.InvalidGeometry;
        const first = geometry[i - 1];
        var start = i - 1;
        while (start > 0 and geometry[start - 1] == first) start -= 1;
        const count = i - start;
        var end: usize = first + 1;
        var n = meshes[first].indices.len;
        while (i < flags.len and flags[i] & continuation != 0) : (end += 1) {
            if (end >= meshes.len or count > flags.len - i) return error.InvalidGeometry;
            for (0..count) |k| {
                try c.tick();
                if (geometry[i + k] != end or flags[i + k] & continuation == 0 or entities[i + k] != entities[start + k] or
                    !std.mem.eql(f32, matrices[(i + k) * 16 ..][0..16], matrices[(start + k) * 16 ..][0..16])) return error.InvalidGeometry;
            }
            n = try std.math.add(usize, n, meshes[end].indices.len);
            i += count;
        }
        if (n > std.math.maxInt(u32)) return error.InvalidGeometry;
        const xyz = try a.alloc(f32, try std.math.mul(usize, n, 3));
        const indices = try a.alloc(u32, n);
        var cursor: usize = 0;
        var bounds = Box{};
        for (meshes[first..end]) |*part| {
            bounds = bounds.join(part.bounds);
            for (part.indices) |v| {
                try c.tick();
                @memcpy(xyz[cursor * 3 ..][0..3], part.vertices[@as(usize, v) * part.stride ..][0..3]);
                indices[cursor] = @intCast(cursor);
                cursor += 1;
            }
            part.indices = &.{};
        }
        meshes[first] = .{ .vertices = xyz, .indices = indices, .stride = 3, .bounds = bounds };
    }
}
