//! Render-only crease normals. Work on uploaded triangles after all topology
//! checks so a shading seam cannot turn into a hole during validation.
const std = @import("std");
const builtin = @import("builtin");
const vec = @import("vec.zig");
const V = vec.Vec3;

// Half-edges are grouped by their smaller endpoint, so each one only has to
// store the larger.
const Edge = struct {
    high: u32,
    corner: u32,

    fn at(indices: []const u32, corner: u32) Edge {
        return .{ .high = @max(indices[corner], indices[next(corner)]), .corner = corner };
    }

    fn low(e: Edge, indices: []const u32) u32 {
        return @min(indices[e.corner], indices[next(e.corner)]);
    }

    fn less(indices: []const u32, l: Edge, r: Edge) bool {
        const a = l.low(indices);
        const b = r.low(indices);
        return if (a != b) a < b else l.high < r.high;
    }

    fn lessHigh(_: void, l: Edge, r: Edge) bool {
        return l.high < r.high;
    }
};

fn next(i: u32) u32 {
    return if (i % 3 == 2) i - 2 else i + 1;
}

fn root(parent: []u32, start: u32) u32 {
    var i = start;
    while (parent[i] != i) {
        parent[i] = parent[parent[i]];
        i = parent[i];
    }
    return i;
}

fn join(parent: []u32, i: u32, j: u32) void {
    const a = root(parent, i);
    const b = root(parent, j);
    parent[@max(a, b)] = @min(a, b);
}

fn position(fields: []const f32, index: u32) V {
    const point = fields[3 * @as(usize, index) ..][0..3];
    return .{ point[0], point[1], point[2] };
}

fn unit(n: V) V {
    const length = vec.length(n);
    return if (length > 0 and std.math.isFinite(length)) vec.scale(n, 1 / length) else .{ 0, 0, 0 };
}

const Lanes = @Vector(4, f64);

// atan2Lanes is derived from s_atan.c and e_atan2.c of FreeBSD's msun, by way
// of musl and the Zig standard library:
//
// ====================================================
// Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
//
// Developed at SunPro, a Sun Microsystems, Inc. business.
// Permission to use, copy, modify, and distribute this
// software is freely granted, provided that this notice
// is preserved.
// ====================================================

/// `std.math.atan2(y, x)` in every lane, to the last bit, for y > 0 and finite x
/// that is zero or has y / |x| between 2^-26 and 2^60. Null leaves other inputs to
/// the scalar. The same operations in the same order, with branches as selections.
fn atan2Lanes(y: Lanes, x: Lanes) ?Lanes {
    const q = y / @abs(x);
    // A right angle has x = 0, as in most axis-aligned triangles. Its q is infinite,
    // which the last range below turns into exactly pi / 2. NaN fails the first test.
    const limited = @select(f64, x == @as(Lanes, @splat(0)), @as(Lanes, @splat(1)), q);
    if (!@reduce(.And, q > @as(Lanes, @splat(0x1p-26))) or !@reduce(.And, limited < @as(Lanes, @splat(0x1p60)))) return null;
    const one: Lanes = @splat(1);
    var num = q;
    var den = one;
    var hi: Lanes = @splat(0);
    var lo: Lanes = @splat(0);
    inline for (.{
        .{ 0.4375, @as(Lanes, @splat(2)) * q - one, @as(Lanes, @splat(2)) + q, 4.63647609000806093515e-01, 2.26987774529616870924e-17 },
        .{ 0.6875, q - one, q + one, 7.85398163397448278999e-01, 3.06161699786838301793e-17 },
        .{ 1.1875, q - @as(Lanes, @splat(1.5)), one + @as(Lanes, @splat(1.5)) * q, 9.82793723247329054082e-01, 1.39033110312309984516e-17 },
        .{ 2.4375, -one, q, 1.57079632679489655800e+00, 6.12323399573676603587e-17 },
    }) |range| {
        const in = q >= @as(Lanes, @splat(range[0]));
        num = @select(f64, in, range[1], num);
        den = @select(f64, in, range[2], den);
        hi = @select(f64, in, @as(Lanes, @splat(range[3])), hi);
        lo = @select(f64, in, @as(Lanes, @splat(range[4])), lo);
    }
    const t = num / den;
    const z = t * t;
    const w = z * z;
    var odd: Lanes = @splat(1.62858201153657823623e-02);
    inline for (.{ 4.97687799461593236017e-02, 6.66107313738753120669e-02, 9.09088713343650656196e-02, 1.42857142725034663711e-01, 3.33333333333329318027e-01 }) |c|
        odd = @as(Lanes, @splat(c)) + w * odd;
    var even: Lanes = @splat(-3.65315727442169155270e-02);
    inline for (.{ -5.83357013379057348645e-02, -7.69187620504482999495e-02, -1.11111104054623557880e-01, -1.99999999998764832476e-01 }) |c|
        even = @as(Lanes, @splat(c)) + w * even;
    const angle = hi - (t * (z * odd + w * even) - lo - t);
    const pi: Lanes = @splat(std.math.pi);
    const pi_lo: Lanes = @splat(1.2246467991473531772e-16);
    return @select(f64, x < @as(Lanes, @splat(0)), pi - (angle - pi_lo), angle);
}

/// Interior angles of a triangle.
fn angles(p: [3]V) [3]f64 {
    // WASM is built without SIMD, where evaluating every branch costs more.
    if (comptime !builtin.cpu.arch.isWasm()) {
        var a: [3]Lanes = undefined;
        var b: [3]Lanes = undefined;
        for (0..3) |axis| {
            const from: Lanes = .{ p[0][axis], p[1][axis], p[2][axis], p[0][axis] };
            a[axis] = Lanes{ p[1][axis], p[2][axis], p[0][axis], p[1][axis] } - from;
            b[axis] = Lanes{ p[2][axis], p[0][axis], p[1][axis], p[2][axis] } - from;
        }
        const n = [3]Lanes{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
        const sine = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (atan2Lanes(sine, a[0] * b[0] + a[1] * b[1] + a[2] * b[2])) |value| return .{ value[0], value[1], value[2] };
    }
    var result: [3]f64 = undefined;
    for (&result, 0..) |*angle, corner| {
        const a = vec.sub(p[(corner + 1) % 3], p[corner]);
        const b = vec.sub(p[(corner + 2) % 3], p[corner]);
        angle.* = std.math.atan2(vec.length(vec.cross(a, b)), vec.dot(a, b));
    }
    return result;
}

/// One mesh of a batch. `prepare` sets `size`, the floats `write` needs at `out`.
/// The caller then sets where that is: the slice, and its chunk and vertex.
pub const Job = struct {
    base: u32,
    vertex_count: u32,
    indices: []u32,
    size: usize = 0,
    out: []f32 = &.{},
    out_chunk: u32 = 0,
    out_vertex: u32 = 0,
    first_corner: usize = 0,
};

/// Shades a run of meshes of one input chunk on several threads. Between its
/// two passes the caller lays out the outputs in mesh order, so the result is
/// the one `Scratch` gives for one mesh after another.
pub const Batch = struct {
    /// Below this many corners, starting threads costs more than it saves.
    const min_corners = 32 * 1024;
    const max_workers = 8;

    jobs: []Job,
    /// The chunk's positions. `Job.base` counts its vertices.
    positions: []const f32,
    /// Each mesh has its own corners of these arrays.
    scratch: Scratch,
    workers: usize,

    /// The corners `Scratch` needs to shade these meshes in runs: as many as fit
    /// in `spare_bytes`, but never fewer than the largest mesh has. Null if one
    /// thread should shade the meshes in turn, as there is too little work.
    pub fn capacity(jobs: []const Job, threads: usize, spare_bytes: usize) ?usize {
        if (threads < 2 or jobs.len < 2) return null;
        var corners: usize = 0;
        var largest: usize = 0;
        for (jobs) |job| {
            corners += job.indices.len;
            largest = @max(largest, job.indices.len);
        }
        if (corners < min_corners) return null;
        return @min(corners, @max(largest, spare_bytes / Scratch.corner_bytes));
    }

    /// The longest run at the start of `jobs` that fits in `scratch`.
    pub fn init(jobs: []Job, scratch: Scratch, positions: []const f32, threads: usize) Batch {
        var corners: usize = 0;
        var count: usize = 0;
        for (jobs) |*job| {
            if (job.indices.len > scratch.parents.len - corners) break;
            job.first_corner = corners;
            corners += job.indices.len;
            count += 1;
        }
        return .{
            .jobs = jobs[0..count],
            .positions = positions,
            .scratch = scratch,
            .workers = if (corners < min_corners) 1 else @max(1, @min(threads, count, max_workers)),
        };
    }

    pub const Pass = enum { prepare, write };

    /// One team per shading operation. Helpers wait across the output layout
    /// step and subsequent batches, but never outlive the caller's scratch.
    /// The pool must stay at a fixed address from the first run to deinit.
    pub const Pool = if (builtin.single_threaded) struct {} else struct {
        const io = std.Io.Threaded.global_single_threaded.io();

        helpers: [max_workers - 1]Helper = @splat(.{}),
        started: usize = 0,

        const Worker = struct {
            batch: *const Batch,
            pass: Pass,
            next_job: std.atomic.Value(usize) = .init(0),
            // The only two errors, so which mesh failed first does not matter.
            cancelled: std.atomic.Value(bool) = .init(false),
            too_large: std.atomic.Value(bool) = .init(false),

            fn work(worker: *@This()) void {
                const batch = worker.batch;
                while (true) {
                    const index = worker.next_job.fetchAdd(1, .monotonic);
                    if (index >= batch.jobs.len) return;
                    const job = &batch.jobs[index];
                    const scratch = batch.scratch.part(job.first_corner, job.indices.len);
                    const fields = batch.positions[3 * @as(usize, job.base) ..][0 .. 3 * @as(usize, job.vertex_count)];
                    (switch (worker.pass) {
                        .prepare => if (scratch.prepare(fields, job.base, job.indices)) |size| {
                            job.size = size;
                        } else |err| err,
                        .write => scratch.write(fields, job.base, job.indices, job.out, job.out_vertex),
                    }) catch |err| {
                        (if (err == error.Cancelled) &worker.cancelled else &worker.too_large).store(true, .monotonic);
                        return;
                    };
                }
            }
        };

        const Helper = struct {
            thread: std.Thread = undefined,
            ready: std.Io.Event = .unset,
            done: std.Io.Event = .unset,
            task: ?*Worker = null,

            fn loop(self: *Helper) void {
                while (true) {
                    self.ready.waitUncancelable(io);
                    self.ready.reset();
                    const task = self.task orelse return;
                    task.work();
                    self.done.set(io);
                }
            }
        };

        pub fn deinit(self: *Pool) void {
            const active = self.helpers[0..self.started];
            for (active) |*h| {
                h.task = null;
                h.ready.set(io);
            }
            for (active) |*h| h.thread.join();
        }

        pub fn run(self: *Pool, batch: *const Batch, pass: Pass) error{ Cancelled, GeometryTooLarge }!void {
            const wanted = batch.workers - 1;
            while (self.started < wanted) : (self.started += 1) {
                const h = &self.helpers[self.started];
                h.thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Helper.loop, .{h}) catch break;
            }
            const active = self.helpers[0..@min(wanted, self.started)];
            var worker: Worker = .{ .batch = batch, .pass = pass };
            // Each event has a single waiter, which resets it. Even on error,
            // wait for every helper to release its borrow of this stack frame.
            for (active) |*h| {
                h.task = &worker;
                h.ready.set(io);
            }
            worker.work();
            for (active) |*h| {
                h.done.waitUncancelable(io);
                h.done.reset();
            }
            if (worker.cancelled.load(.monotonic)) return error.Cancelled;
            if (worker.too_large.load(.monotonic)) return error.GeometryTooLarge;
        }
    };
};

/// One set of arrays per input chunk, reused by all its meshes.
pub const Scratch = struct {
    /// What `init` allocates for each corner.
    const corner_bytes = @sizeOf(u32) + @sizeOf(V) / 3 + @sizeOf(Edge);

    parents: []u32,
    faces: []V,
    edges: []Edge,
    cancellation: ?*const std.atomic.Value(u32),

    pub fn init(arena: std.mem.Allocator, corners: usize, cancellation: ?*const std.atomic.Value(u32)) !Scratch {
        return initBounded(arena, corners, cancellation, std.math.maxInt(usize));
    }

    // On very large meshes keep the union-find and edge table, but avoid
    // retaining 24 bytes of face normals per triangle. Recompute the same
    // unit normals at joins and during the final angle-weighted pass.
    pub fn initBounded(arena: std.mem.Allocator, corners: usize, cancellation: ?*const std.atomic.Value(u32), available: usize) !Scratch {
        return .{
            .parents = try arena.alloc(u32, corners),
            .faces = if (corners <= available / corner_bytes) try arena.alloc(V, corners / 3) else &.{},
            .edges = try arena.alloc(Edge, corners),
            .cancellation = cancellation,
        };
    }

    fn part(self: Scratch, first: usize, count: usize) Scratch {
        return .{
            .parents = self.parents[first..][0..count],
            .faces = if (self.faces.len == 0) &.{} else self.faces[first / 3 ..][0 .. count / 3],
            .edges = self.edges[first..][0..count],
            .cancellation = self.cancellation,
        };
    }

    fn poll(self: Scratch, index: usize) !void {
        if (index % 1024 == 0) if (self.cancellation) |token| if (token.load(.monotonic) != 0) return error.Cancelled;
    }

    // Reuse the union-find array as a counting-sort directory before any
    // joins. Most meshes use far fewer vertices than triangle corners.
    fn orderEdges(self: Scratch, base: u32, vertex_count: usize, indices: []const u32) !void {
        const edges = self.edges[0..indices.len];
        const sort = @import("../wasm_sort.zig").sortUnstable;
        if (vertex_count > indices.len or indices.len < 24) {
            for (edges, 0..) |*e, k| {
                try self.poll(k);
                e.* = .at(indices, @intCast(k));
            }
            sort(Edge, edges, indices, Edge.less);
            return;
        }

        const ends = self.parents[0..vertex_count];
        @memset(ends, 0);
        for (indices, 0..) |a, k| {
            try self.poll(k);
            const low = @min(a, indices[next(@intCast(k))]);
            ends[low - base] += 1;
        }
        var total: u32 = 0;
        for (ends, 0..) |*slot, i| {
            try self.poll(i);
            const n = slot.*;
            slot.* = total;
            total += n;
        }
        for (indices, 0..) |a, k| {
            try self.poll(k);
            const i: u32 = @intCast(k);
            const b = indices[next(i)];
            const slot = &ends[@min(a, b) - base];
            edges[slot.*] = .{ .high = @max(a, b), .corner = i };
            slot.* += 1;
        }
        // Few edges normally share a low endpoint. Keep a bounded sort
        // for high-valence fans and non-manifold inputs.
        var first: usize = 0;
        for (ends, 0..) |end, i| {
            try self.poll(i);
            const group = edges[first..end];
            if (group.len > 16) {
                sort(Edge, group, {}, Edge.lessHigh);
            } else if (group.len > 1) {
                std.sort.insertion(Edge, group, {}, Edge.lessHigh);
            }
            first = end;
        }
    }

    fn faceNormal(fields: []const f32, base: u32, t: *const [3]u32) V {
        const a = position(fields, t[0] - base);
        const b = position(fields, t[1] - base);
        const c = position(fields, t[2] - base);
        return unit(vec.cross(vec.sub(b, a), vec.sub(c, a)));
    }

    fn normal(self: Scratch, fields: []const f32, base: u32, indices: []const u32, ti: usize) V {
        if (self.faces.len != 0) return self.faces[ti];
        return faceNormal(fields, base, indices[ti * 3 ..][0..3]);
    }

    /// Each smooth fan has one output vertex. Only manifold edges with opposite
    /// directed uses can join two fans. Sharing just a point is not sufficient.
    pub fn prepare(self: Scratch, fields: []const f32, base: u32, indices: []const u32) !usize {
        const parents = self.parents[0..indices.len];
        const edges = self.edges[0..indices.len];
        if (self.faces.len != 0) {
            for (self.faces[0 .. indices.len / 3], 0..) |*n, ti| {
                try self.poll(ti);
                n.* = faceNormal(fields, base, indices[ti * 3 ..][0..3]);
            }
        }
        try self.orderEdges(base, fields.len / 3, indices);
        for (parents, 0..) |*p, i| p.* = @intCast(i);
        var first: usize = 0;
        while (first < edges.len) {
            const e = edges[first];
            try self.poll(first);
            const low = e.low(indices);
            var end = first + 1;
            while (end < edges.len and edges[end].high == e.high and edges[end].low(indices) == low) : (end += 1)
                try self.poll(end);
            if (end - first == 2 and low != e.high) {
                const i = e.corner;
                const j = edges[first + 1].corner;
                if (indices[i] != indices[j] and vec.dot(self.normal(fields, base, indices, i / 3), self.normal(fields, base, indices, j / 3)) >= @cos(std.math.pi / 6.0)) {
                    join(parents, i, next(j));
                    join(parents, next(i), j);
                }
            }
            first = end;
        }
        // Roots always precede their members. Flatten first, then replace each
        // root with its new vertex index as we visit the corners in input order.
        var count: usize = 0;
        for (parents, 0..) |*p, k| {
            try self.poll(k);
            p.* = root(parents, @intCast(k));
            if (p.* == k) count += 1;
        }
        return std.math.mul(usize, count, 6) catch error.GeometryTooLarge;
    }

    pub fn write(self: Scratch, fields: []const f32, base: u32, indices: []u32, out: []f32, offset: u32) !void {
        const parents = self.parents[0..indices.len];
        const count = out.len / 6;
        var written: u32 = 0;
        for (0..indices.len / 3) |ti| {
            try self.poll(ti);
            const t = indices[ti * 3 ..][0..3];
            const original = t.*;
            const direction = self.normal(fields, base, indices, ti);
            const p = [3]V{ position(fields, t[0] - base), position(fields, t[1] - base), position(fields, t[2] - base) };
            // Interior angles make a planar face's contribution independent
            // of how that face was triangulated.
            for (angles(p), 0..) |angle, corner| {
                const k = ti * 3 + corner;
                if (parents[k] == k) {
                    parents[k] = written;
                    const dst = out[6 * @as(usize, written) ..][0..6];
                    @memcpy(dst[0..3], fields[3 * @as(usize, original[corner] - base) ..][0..3]);
                    @memset(dst[3..6], 0);
                    written += 1;
                } else parents[k] = parents[parents[k]];
                const index = parents[k];
                t[corner] = offset + index;
                for (0..3) |axis| out[6 * @as(usize, index) + 3 + axis] += @floatCast(direction[axis] * angle);
            }
        }
        for (0..count) |i| {
            try self.poll(i);
            const n = out[6 * i + 3 ..][0..3];
            const average = unit(.{ n[0], n[1], n[2] });
            for (0..3) |axis| n[axis] = @floatCast(average[axis]);
        }
    }
};

test "crease edges match the unordered endpoint pairs of a full sort" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = try Scratch.init(arena.allocator(), 768, null);
    var prng = std.Random.DefaultPrng.init(73);
    const random = prng.random();
    var data: [768]u32 = undefined;
    var reference: [768]Edge = undefined;
    const base = 129;
    // Include high-valence vertices, repeated/degenerate triangles and
    // sparse geometry with more vertices than referenced corners.
    for ([_]u32{ 1, 2, 3, 8, 53, 256, 1024 }) |n| {
        for ([_]usize{ 0, 3, 21, 24, 27, 285, 768 }) |count| {
            const indices = data[0..count];
            for (indices) |*index| index.* = base + random.uintLessThan(u32, n);
            for (0..count) |k| {
                const i: u32 = @intCast(k);
                reference[k] = .at(indices, i);
            }
            std.mem.sortUnstable(Edge, reference[0..count], indices, Edge.less);
            try scratch.orderEdges(base, n, indices);
            var seen: [768]bool = @splat(false);
            for (reference[0..count], scratch.edges[0..count]) |expected, actual| {
                try std.testing.expect(!seen[actual.corner]);
                seen[actual.corner] = true;
                try std.testing.expectEqual(expected.low(indices), actual.low(indices));
                try std.testing.expectEqual(expected.high, actual.high);
            }
        }
    }
}

test "angle lanes repeat the scalar arc tangent bit for bit" {
    var prng = std.Random.DefaultPrng.init(91);
    const random = prng.random();
    var lanes: usize = 0;
    for (0..200_000) |round| {
        var y: [4]f64 = undefined;
        var x: [4]f64 = undefined;
        for (&y, &x) |*b, *a| {
            a.* = (random.float(f64) - 0.5) * std.math.pow(f64, 2, @floatFromInt(random.intRangeAtMost(i32, -40, 40)));
            b.* = switch (round % 4) {
                // Both sides of the limits of each range, and the limits.
                0 => b: {
                    const limit: u64 = @bitCast(([_]f64{ 0x1p-26, 0.4375, 0.6875, 1, 1.1875, 2.4375, 0x1p60 })[random.uintLessThan(usize, 7)]);
                    a.* = if (random.boolean()) 1 else -1;
                    break :b @bitCast(limit + random.uintLessThan(u64, 5) - 2);
                },
                1 => @abs(a.*) * random.float(f64) * 4,
                2 => random.float(f64) * std.math.pow(f64, 2, @floatFromInt(random.intRangeAtMost(i32, -40, 40))),
                else => ([_]f64{ 0, 1, std.math.inf(f64), std.math.nan(f64), 1e-320 })[random.uintLessThan(usize, 5)],
            };
            if (round % 64 == 3) a.* = ([_]f64{ 0, -0.0, std.math.inf(f64), -std.math.inf(f64) })[random.uintLessThan(usize, 4)];
        }
        const actual = atan2Lanes(y, x) orelse continue;
        lanes += 1;
        for (y, x, @as([4]f64, actual)) |b, a, angle|
            try std.testing.expectEqual(@as(u64, @bitCast(std.math.atan2(b, a))), @as(u64, @bitCast(angle)));
    }
    try std.testing.expect(lanes > 50_000);
}

test "angle lanes match at every range limit and leave special values to the scalar" {
    const inf = std.math.inf(f64);
    const nan = std.math.nan(f64);
    // Both sides of each limit, at several magnitudes and in both quadrants.
    for ([_]f64{ 0x1p-27, 0x1p-26, 0.4375, 0.6875, 1, 1.1875, 2.4375, 0x1p26, 0x1p60, 0x1p64 }) |limit| {
        for ([_]f64{ 1, 0x1p-200, 0x1p200, 0x1p-500, 0x1p500 }) |scale| for ([_]f64{ 1, -1 }) |sign| {
            const near: u64 = @bitCast(limit * scale);
            for (0..9) |step| {
                const y: f64 = @bitCast(near + step - 4);
                const x = sign * scale;
                const q = y / scale;
                const lanes = atan2Lanes(@splat(y), @splat(x));
                try std.testing.expectEqual(q > 0x1p-26 and q < 0x1p60, lanes != null);
                if (lanes) |angle| for (@as([4]f64, angle)) |lane|
                    try std.testing.expectEqual(@as(u64, @bitCast(std.math.atan2(y, x))), @as(u64, @bitCast(lane)));
            }
        };
    }
    // One special value in any lane sends all of them to the scalar.
    for ([_][2]f64{
        .{ 0, 1 },      .{ 0, -1 },     .{ -0.0, 1 },    .{ -0.0, -1 }, .{ 0, 0 },     .{ 0, -0.0 },   .{ nan, 0 }, .{ nan, -0.0 },
        .{ inf, 1 },    .{ inf, -1 },   .{ 1, inf },     .{ 1, -inf },  .{ inf, inf }, .{ inf, -inf }, .{ nan, 1 }, .{ 1, nan },
        .{ 5e-324, 1 }, .{ 1, 5e-324 }, .{ 1, -5e-324 },
    }) |case| for (0..4) |lane| {
        var y: [4]f64 = @splat(1);
        var x: [4]f64 = @splat(1);
        y[lane], x[lane] = case;
        try std.testing.expect(atan2Lanes(y, x) == null);
    };
    // A right angle in any lane does not.
    for ([_]f64{ 5e-324, 0x1p-500, 1, 0x1p500, std.math.floatMax(f64), inf }) |opposite| for ([_]f64{ 0, -0.0 }) |zero| for (0..4) |lane| {
        var y: [4]f64 = .{ 1, 2, 3, 4 };
        var x: [4]f64 = .{ 1, -1, 5, -0.5 };
        y[lane] = opposite;
        x[lane] = zero;
        const actual: [4]f64 = atan2Lanes(y, x).?;
        for (y, x, actual) |b, a, angle|
            try std.testing.expectEqual(@as(u64, @bitCast(std.math.atan2(b, a))), @as(u64, @bitCast(angle)));
    };
    // Whole triangles: ordinary, right-angled, needles, collapsed and not finite.
    var prng = std.Random.DefaultPrng.init(29);
    const random = prng.random();
    for (0..50_000) |round| {
        var p: [3]V = undefined;
        for (&p) |*point| for (point) |*c| {
            c.* = @as(f32, @floatCast((random.float(f64) - 0.5) * 100));
        };
        switch (round % 8) {
            0 => p = .{ .{ 0, 0, 0 }, .{ p[0][0], 0, 0 }, .{ 0, p[0][1], 0 } },
            1 => p[1] = p[0],
            2 => p[2] = vec.add(p[0], vec.scale(vec.sub(p[1], p[0]), 2)),
            3 => p[2] = vec.add(p[1], .{ 0x1p-60, 0, 0 }),
            4 => p[random.uintLessThan(usize, 3)][0] = if (random.boolean()) inf else nan,
            else => {},
        }
        for (angles(p), 0..) |actual, corner| {
            const a = vec.sub(p[(corner + 1) % 3], p[corner]);
            const b = vec.sub(p[(corner + 2) % 3], p[corner]);
            const expected = std.math.atan2(vec.length(vec.cross(a, b)), vec.dot(a, b));
            if (std.math.isNan(expected)) try std.testing.expect(std.math.isNan(actual)) else try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(actual)));
        }
    }
}

test "a batch declines small work, splits large work and stops when cancelled" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const indices = try a.alloc(u32, 3 * 16 * 1024);
    for (indices, 0..) |*index, i| index.* = @intCast(i % 3);
    var jobs: [3]Job = @splat(.{ .base = 0, .vertex_count = 3, .indices = indices });
    for (jobs[1..]) |*job| job.indices = try a.dupe(u32, indices);
    try std.testing.expect(Batch.capacity(&jobs, 1, 1 << 30) == null);
    try std.testing.expect(Batch.capacity(jobs[0..1], 8, 1 << 30) == null);
    var small = jobs;
    for (&small) |*job| job.indices = job.indices[0..300];
    try std.testing.expect(Batch.capacity(&small, 8, 1 << 30) == null);
    // Without room to spare, one mesh at a time. Never more than all of them.
    try std.testing.expectEqual(indices.len, Batch.capacity(&jobs, 8, 0).?);
    try std.testing.expectEqual(3 * indices.len, Batch.capacity(&jobs, 8, 1 << 30).?);
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    var cancel = std.atomic.Value(u32).init(1);
    const scratch = try Scratch.init(a, 2 * indices.len + 3, &cancel);
    const batch: Batch = .init(&jobs, scratch, &positions, 8);
    try std.testing.expectEqual(2, batch.jobs.len);
    try std.testing.expectEqual(2, batch.workers);
    var pool: Batch.Pool = .{};
    defer pool.deinit();
    try std.testing.expectError(error.Cancelled, pool.run(&batch, .prepare));
    cancel.store(0, .monotonic);
    try pool.run(&batch, .prepare);
    // Every edge has more than two uses, so no corner shares a vertex.
    for (batch.jobs) |job| try std.testing.expectEqual(6 * indices.len, job.size);
    for (batch.jobs) |*job| job.out = try a.alloc(f32, job.size);
    try pool.run(&batch, .write);
    try std.testing.expectEqualSlices(f32, jobs[0].out, jobs[1].out);
    try std.testing.expectEqualSlices(u32, jobs[0].indices, jobs[1].indices);
    const tail = Batch.init(jobs[2..], scratch, &positions, 8);
    try std.testing.expectEqual(1, tail.workers);
    try pool.run(&tail, .prepare);
    try std.testing.expectEqual(jobs[0].size, jobs[2].size);
}

test "on-demand face normals keep the same fan splits, normals and rebased indices" {
    const fields = [_]f32{ 0, 0, 0, 1, 0, 0, 1, 1, 0.05, 0, 1, 0, 0, 0, 1 };
    const source = [_]u32{ 7, 8, 9, 7, 9, 10, 8, 7, 11, 7, 10, 11 };
    var first = source;
    var second = source;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const full = try Scratch.init(arena.allocator(), source.len, null);
    const lean = try Scratch.initBounded(arena.allocator(), source.len, null, source.len * 12);
    try std.testing.expectEqual(0, lean.faces.len);
    const n = try full.prepare(&fields, 7, &first);
    try std.testing.expectEqual(n, try lean.prepare(&fields, 7, &second));
    const a = try arena.allocator().alloc(f32, n);
    const b = try arena.allocator().alloc(f32, n);
    try full.write(&fields, 7, &first, a, 19);
    try lean.write(&fields, 7, &second, b, 19);
    try std.testing.expectEqualSlices(u32, &first, &second);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}
