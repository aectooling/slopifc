//! Optional, lossy GLB display pass. Operates on one validated material
//! primitive after placement proofs and before crease normals compact the
//! surviving vertices. No source, cached master or clash mesh is modified.
const std = @import("std");
const vec = @import("vec.zig");
const V = vec.Vec3;

pub const minimum = 2048;

pub fn eligible(triangles: u32, occurrences: u32) bool {
    return triangles >= 8192 or (triangles >= minimum and @as(u64, triangles) * occurrences >= 65536);
}

test "select dense primitives or costly repeated geometry" {
    try std.testing.expect(!eligible(2047, 10000));
    try std.testing.expect(!eligible(8191, 8));
    try std.testing.expect(eligible(8192, 1));
    try std.testing.expect(eligible(2048, 32));
    try std.testing.expect(eligible(65536, 65536));
}

const max_degree = 32;
const frozen: u32 = 1 << 31;
const end = frozen - 1;
const removed = std.math.maxInt(u32);

const Mesh = struct {
    fields: []const f32,
    base: u32,
    indices: []u32,
    heads: []u32,
    next: []u32,
    min_altitude_squared: f64,

    fn position(m: Mesh, index: u32) V {
        const p = m.fields[3 * @as(usize, index - m.base) ..][0..3];
        return .{ p[0], p[1], p[2] };
    }

    fn link(m: Mesh, i: u32, corner: u32) void {
        const head = &m.heads[i - m.base];
        m.next[corner] = head.* & end;
        head.* = (head.* & frozen) | corner;
    }

    fn pin(m: Mesh, i: u32) void {
        m.heads[i - m.base] |= frozen;
    }

    // Pin a referenced witness for each bound. Extrema already used by
    // placement and glTF accessors must still occur in the compacted mesh.
    fn distanceLimit(m: Mesh) f64 {
        var lo = m.position(m.indices[0]);
        var hi = lo;
        var min_ids: [3]u32 = @splat(m.indices[0]);
        var max_ids = min_ids;
        for (m.heads, 0..) |head, i| {
            if (head == end) continue;
            const id = m.base + @as(u32, @intCast(i));
            const p = m.position(id);
            inline for (0..3) |axis| {
                if (p[axis] < lo[axis]) {
                    lo[axis] = p[axis];
                    min_ids[axis] = id;
                }
                if (p[axis] > hi[axis]) {
                    hi[axis] = p[axis];
                    max_ids[axis] = id;
                }
            }
        }
        for (min_ids) |i| m.pin(i);
        for (max_ids) |i| m.pin(i);
        const d = vec.sub(hi, lo);
        const limit = @min(0.01, @max(d[0], d[1], d[2]) / 128.0);
        return limit * limit;
    }
};

const Wedge = struct { corner: u32, a: u32, b: u32 };

// Require one consistently oriented cycle at each endpoint. Skip open
// borders, seams, disconnected fans and high valence. Count tombstones in
// the visit bound too, so a pathological vertex cannot force quadratic work.
fn fan(m: Mesh, id: u32, buffer: *[max_degree]Wedge) ?[]Wedge {
    var c = m.heads[id - m.base] & end;
    var n: usize = 0;
    var visited: usize = 0;
    while (c != end) : (c = m.next[c]) {
        if (visited == max_degree) return null;
        visited += 1;
        if (m.indices[c] == removed) continue;
        const i = c % 3;
        const a = m.indices[if (i == 2) c - 2 else c + 1];
        const b = m.indices[if (i == 0) c + 2 else c - 1];
        if (id == a or id == b or a == b) return null;
        for (buffer[0..n]) |w| if (w.a == a) return null;
        buffer[n] = .{ .corner = c, .a = a, .b = b };
        n += 1;
    }
    if (n < 3) return null;
    for (1..n) |i| {
        for (buffer[i..n]) |*w| {
            if (w.a == buffer[i - 1].b) {
                std.mem.swap(Wedge, &buffer[i], w);
                break;
            }
        } else return null;
    }
    if (buffer[n - 1].b != buffer[0].a) return null;
    return buffer[0..n];
}

fn aligned(a: V, b: V) bool {
    const d = vec.dot(a, b);
    // Within 15 degrees, excluding zero-area faces.
    const cosine = @cos(std.math.pi / 12.0);
    return d > 0 and d * d >= cosine * cosine * vec.dot(a, a) * vec.dot(b, b);
}

fn collapse(m: Mesh, src: u32, limit: f64) void {
    var buf: [max_degree]Wedge = undefined;
    const ring = fan(m, src, &buf) orelse return;
    // This also excludes the boundary of a tetrahedron.
    if (ring.len < 4) return;
    const p = m.position(src);
    var best = limit;
    var chosen: ?usize = null;
    for (ring, 0..) |w, i| {
        const v = vec.sub(m.position(w.a), p);
        const d = vec.dot(v, v);
        if (d > 0 and d <= best) {
            best = d;
            chosen = i;
        }
    }
    const start = chosen orelse return;
    const dst = ring[start].a;
    var other: [max_degree]Wedge = undefined;
    const adjacent = fan(m, dst, &other) orelse return;
    // Edge link condition: the only common neighbours must be the two
    // opposite vertices. Otherwise collapsing would pinch a hole shut.
    var shared: usize = 0;
    for (adjacent) |v| {
        for (ring) |w| if (v.a == w.a) {
            shared += 1;
            break;
        };
    }
    if (shared != 2) return;

    const q = m.position(dst);
    var old_area: f64 = 0;
    var new_area: f64 = 0;
    var previous: V = undefined;
    var a = q;
    for (0..ring.len) |i| {
        const w = ring[(start + i) % ring.len];
        const b = m.position(w.b);
        const old = vec.cross(vec.sub(a, p), vec.sub(b, p));
        old_area += vec.length(old);
        // The two removed faces must agree with the faces replacing them
        // on their respective sides of the edge, even at a sharp crease.
        if ((i == 1 or i == ring.len - 1) and !aligned(previous, old)) return;
        if (i != 0 and i != ring.len - 1) {
            const qa = vec.sub(a, q);
            const qb = vec.sub(b, q);
            const ab = vec.sub(b, a);
            const new = vec.cross(qa, qb);
            if (!aligned(old, new)) return;
            const longest = @max(vec.dot(qa, qa), vec.dot(qb, qb), vec.dot(ab, ab));
            if (!(vec.dot(new, new) > longest * m.min_altitude_squared)) return;
            new_area += vec.length(new);
        }
        a = b;
        previous = old;
    }
    if (@abs(old_area - new_area) > 0.01 * old_area) return;

    // Targets never move again. No chain of individually small edits can
    // carry a vertex farther than the original local distance limit.
    m.pin(dst);
    for (ring) |w| {
        if (w.a == dst or w.b == dst) {
            @memset(m.indices[w.corner - w.corner % 3 ..][0..3], removed);
        } else {
            m.indices[w.corner] = dst;
            m.link(dst, w.corner);
        }
    }
}

/// Each job owns one distinct index range. Positions are read-only. The
/// range table remains stable until all counts have been published.
pub const Job = struct {
    fields: []const f32,
    base: u32,
    indices: []u32,
    min_altitude: f64,
    kept: *?u32,
    workspace: []u32 = &.{},

    fn words(self: Job) usize {
        return self.fields.len / 3 +| self.indices.len;
    }
};

const Batch = struct {
    jobs: []Job,
    next: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    token: ?*const std.atomic.Value(u32),

    fn run(batch: *Batch) void {
        while (true) {
            const i = batch.next.fetchAdd(1, .monotonic);
            if (i >= batch.jobs.len) break;
            const job = batch.jobs[i];
            var buffer = std.heap.FixedBufferAllocator.init(std.mem.sliceAsBytes(job.workspace));
            job.kept.* = simplify(buffer.allocator(), job.fields, job.base, job.indices, job.min_altitude, batch.token) catch {
                batch.cancelled.store(true, .monotonic);
                break;
            };
        }
    }
};

/// Partition a single reservation before starting workers. Never turn a
/// parallel allocation failure into a lower level of detail on one worker.
pub fn runJobs(jobs: []Job, scratch: *@import("../reusable_scratch_allocator.zig").ReusableScratchAllocator, threads: usize, cancellation: ?*const std.atomic.Value(u32)) error{Cancelled}!void {
    if (!@import("builtin").single_threaded and jobs.len > 1 and threads > 1) parallel: {
        var words: usize = 0;
        var largest: usize = 0;
        for (jobs) |job| {
            words +|= job.words();
            largest = @max(largest, job.words());
        }
        // A parallel batch must not be the reason for reserving the arena's
        // second block. If any mesh already needs it, use up to 32 MiB.
        const first = scratch.chunk_bytes / @sizeOf(u32);
        const capacity = if (largest > first) 8 * 1024 * 1024 else first;
        if (largest > capacity or words < 64 * 1024) break :parallel;
        scratch.restart();
        const memory = scratch.allocator().alloc(u32, @min(words, capacity)) catch break :parallel;
        var done: usize = 0;
        while (done < jobs.len) {
            var spare = memory;
            const start = done;
            while (done < jobs.len) : (done += 1) {
                const job = &jobs[done];
                if (job.words() > spare.len) break;
                job.workspace = spare[0..job.words()];
                spare = spare[job.words()..];
            }
            var batch = Batch{ .jobs = jobs[start..done], .token = cancellation };
            var helpers: [7]std.Thread = undefined;
            var started: usize = 0;
            const workers = @min(batch.jobs.len, threads, helpers.len + 1, 1 + (memory.len - spare.len) / (64 * 1024));
            while (started + 1 < workers) : (started += 1)
                helpers[started] = std.Thread.spawn(.{}, Batch.run, .{&batch}) catch break;
            batch.run();
            for (helpers[0..started]) |helper| helper.join();
            if (batch.cancelled.load(.monotonic)) return error.Cancelled;
        }
        return;
    }
    for (jobs) |job| {
        scratch.restart();
        job.kept.* = try simplify(scratch.allocator(), job.fields, job.base, job.indices, job.min_altitude, cancellation);
    }
}

/// The caller discards the render on cancellation. All scratch allocations
/// precede mutation, so a missing workspace can always leave the mesh intact.
pub fn simplify(allocator: std.mem.Allocator, fields: []const f32, base: u32, indices: []u32, min_altitude: f64, cancellation: ?*const std.atomic.Value(u32)) error{Cancelled}!u32 {
    if (!std.math.isFinite(min_altitude) or indices.len >= end or indices.len == 0) return @intCast(indices.len);
    const nv = fields.len / 3;
    const workspace = allocator.alloc(u32, nv + indices.len) catch return @intCast(indices.len);
    defer allocator.free(workspace);
    const m: Mesh = .{
        .fields = fields,
        .base = base,
        .indices = indices,
        .heads = workspace[0..nv],
        .next = workspace[nv..],
        .min_altitude_squared = min_altitude * min_altitude,
    };
    @memset(m.heads, end);
    for (indices, 0..) |id, corner| {
        if (corner % 8192 == 0) if (cancellation) |t| if (t.load(.monotonic) != 0) return error.Cancelled;
        m.link(id, @intCast(corner));
    }
    const limit = m.distanceLimit();
    for (m.heads, 0..) |head, i| {
        if (i % 1024 == 0) if (cancellation) |t| if (t.load(.monotonic) != 0) return error.Cancelled;
        if (head < end) collapse(m, base + @as(u32, @intCast(i)), limit);
    }
    var count: u32 = 0;
    for (indices) |id| {
        if (id == removed) continue;
        indices[count] = id;
        count += 1;
    }
    return count;
}

test "an offset planar patch keeps its perimeter, winding, area and disconnected triangle" {
    const a = std.testing.allocator;
    const side = 9;
    const n = side * side;
    const base = 29;
    var fields: [(n + 3) * 3]f32 = @splat(0);
    for (0..n) |i| {
        fields[3 * i] = @floatFromInt(i % side);
        fields[3 * i + 1] = @floatFromInt(i / side);
    }
    fields[3 * n] = 512;
    fields[3 * (n + 1)] = 511;
    fields[3 * (n + 2)] = 511;
    fields[3 * (n + 2) + 1] = 1;
    var original: [(side - 1) * (side - 1) * 6 + 3]u32 = undefined;
    var count: usize = 0;
    for (0..side - 1) |y| {
        for (0..side - 1) |x| {
            const i: u32 = @intCast(base + y * side + x);
            original[count..][0..6].* = .{ i, i + 1, i + side, i + side, i + 1, i + side + 1 };
            count += 6;
        }
    }
    original[count..][0..3].* = .{ base + n, base + n + 1, base + n + 2 };
    for (&fields) |*v| v.* /= 128;
    var indices = original;
    var cancelled: std.atomic.Value(u32) = .init(1);
    try std.testing.expectError(error.Cancelled, simplify(a, &fields, base, &indices, 0, &cancelled));
    try std.testing.expectEqual(original.len, try simplify(std.testing.failing_allocator, &fields, base, &indices, 0, null));
    try std.testing.expectEqualSlices(u32, &original, &indices);
    // An instance far from the origin may not have enough precision
    // for these triangles. No new face may then be substituted.
    try std.testing.expectEqual(original.len, try simplify(a, &fields, base, &indices, 1, null));
    try std.testing.expectEqualSlices(u32, &original, &indices);
    const end_index = try simplify(a, &fields, base, &indices, 0, null);
    try std.testing.expect(end_index < original.len);
    try std.testing.expectEqualSlices(u32, original[count..], indices[end_index - 3 .. end_index]);
    var area: f32 = 0;
    var used: [n]bool = @splat(false);
    for (0..(end_index / 3 - 1)) |tri| {
        var p: [3][2]f32 = undefined;
        for (indices[tri * 3 ..][0..3], 0..) |v, i| {
            used[v - base] = true;
            p[i] = fields[3 * (v - base) ..][0..2].*;
        }
        const twice = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[1][1] - p[0][1]) * (p[2][0] - p[0][0]);
        try std.testing.expect(twice > 0);
        area += twice / 2;
    }
    for (used, 0..) |present, i| {
        if (i < side or i >= n - side or i % side == 0 or i % side == side - 1)
            try std.testing.expect(present);
    }
    try std.testing.expectEqual(64.0 / (128.0 * 128.0), area);
    var replay = original;
    try std.testing.expectEqual(end_index, try simplify(a, &fields, base, &replay, 0, null));
    try std.testing.expectEqualSlices(u32, indices[0..end_index], replay[0..end_index]);
}

test "nearby vertices on an open seam, a folded octahedron and a nonmanifold fan stay separate" {
    var fields: [9 * 3]f32 = @splat(0);
    const points = [_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ -1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 }, .{ 1024, 0, 0 }, .{ 1024, 1, 0 }, .{ 1024, 0, 1 } };
    for (points, 0..) |p, i| fields[3 * i ..][0..3].* = p;
    for (&fields) |*v| v.* /= 256;
    const oct = [_]u32{ 0, 1, 4, 1, 2, 4, 2, 3, 4, 3, 0, 4, 1, 0, 5, 2, 1, 5, 3, 2, 5, 0, 3, 5 };
    const far = [_]u32{ 6, 7, 8 };
    inline for (.{ oct ++ far, oct[0..12].* ++ far, oct ++ far ++ [_]u32{ 0, 1, 4 } }) |source| {
        var indices = source;
        try std.testing.expectEqual(source.len, try simplify(std.testing.allocator, &fields, 0, &indices, 0, null));
        try std.testing.expectEqualSlices(u32, &source, &indices);
    }
}

test "independent preview jobs match the serial pass across workspace batches" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    const side = 65;
    const fields = try a.alloc(f32, side * side * 3);
    defer a.free(fields);
    for (0..side * side) |i| {
        fields[3 * i ..][0..3].* = .{ @as(f32, @floatFromInt(i % side)) / 1024, @as(f32, @floatFromInt(i / side)) / 256, 0 };
    }
    const corners = (side - 1) * (side - 1) * 6;
    const data = try a.alloc(u32, 5 * corners);
    defer a.free(data);
    const source = data[0..corners];
    for (0..corners / 6) |k| {
        const i: u32 = @intCast(7 + k + k / (side - 1));
        source[6 * k ..][0..6].* = .{ i, i + 1, i + side, i + side, i + 1, i + side + 1 };
    }
    var counts: [4]?u32 = @splat(null);
    var jobs: [4]Job = undefined;
    for (&jobs, 0..) |*job, i| {
        const tris = data[(i + 1) * corners ..][0..corners];
        @memcpy(tris, source);
        job.* = .{ .fields = fields, .indices = tris, .base = 7, .min_altitude = 0, .kept = &counts[i] };
    }
    var scratch = @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator.init(a, 384 * 1024, 384 * 1024);
    defer scratch.deinit();
    var cancel = std.atomic.Value(u32).init(1);
    try std.testing.expectError(error.Cancelled, runJobs(&jobs, &scratch, 4, &cancel));
    const kept = try simplify(a, fields, 7, source, 0, null);
    try std.testing.expect(kept < corners);
    try runJobs(&jobs, &scratch, 4, null);
    for (jobs) |job| {
        try std.testing.expectEqual(kept, job.kept.*.?);
        try std.testing.expectEqualSlices(u32, source[0..kept], job.indices[0..kept]);
    }
}
