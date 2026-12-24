//! Exceptional proof of the original face's rounded boundary/coverage.
//! Does not generate, move, reorder or normalize any output data.
const std = @import("std");
const rounding = @import("render_rounding.zig");
const vec = @import("vec.zig");
const I = rounding.Interval;
const Point = [2]I;
const Point3 = [3]f64;
const Error = error{ OutOfMemory, MeshTooLarge };

pub const Face = struct {
    /// Unique original authored IDs in concatenated outer/hole order. Bridge
    /// copies must already refer back to these IDs, never invent new identity.
    source_ids: []const u64,
    /// Original f64 counterparts in the final frame, before f32 conversion.
    source: []const Point3,
    /// Absolute per-axis uncertainty of those f64 counterpart calculations.
    source_error: Point3,
    possible: []const [3]I,
    outer_len: usize,
    hole_lens: []const usize,
    triangles: []const [3]u32,
    precision: f64,
};

fn exact(value: f64) I {
    return .{ .low = value, .high = value };
}
fn enclose(value: f64, uncertainty: f64) I {
    if (uncertainty == 0) return exact(value);
    return .{ .low = rounding.subtract(exact(value), exact(uncertainty)).low, .high = add(exact(value), exact(uncertainty)).high };
}
fn negate(a: I) I {
    return .{ .low = -a.high, .high = -a.low };
}
fn add(a: I, b: I) I {
    return rounding.subtract(a, negate(b));
}
fn finite(a: I) bool {
    return std.math.isFinite(a.low) and std.math.isFinite(a.high) and a.low <= a.high;
}
fn sign(a: I) i8 {
    return if (a.low > 0) 1 else if (a.high < 0) -1 else 0;
}
fn sameSign(a: I, b: I) bool {
    return sign(a) != 0 and sign(a) == sign(b);
}
fn area(a: Point, b: Point, c: Point) ?I {
    // validateDomain establishes this for both buffers and their low representatives.
    return rounding.projectedAreaFiniteOrdered(.{ a, b, c });
}

inline fn areaSign(a: Point, b: Point, c: Point) ?i8 {
    return switch (rounding.projectedAreaSignFiniteOrdered(.{ a, b, c })) {
        .positive => 1,
        .negative => -1,
        .uncertain => sign(area(a, b, c) orelse return null),
    };
}

fn ringSign(points: []const Point) i8 {
    // Fast midpoint-radius pass over the ring sum; falls back to exact interval
    // arithmetic whenever the accumulated error band could reach zero.
    const eps = std.math.floatEps(f64);
    var det_sum: f64 = 0;
    var abs_det_sum: f64 = 0;
    var err_sum: f64 = 0;
    const p0 = points[0];
    for (1..points.len - 1) |i| {
        const est = rounding.projectedAreaEstimateFiniteOrdered(.{ p0, points[i], points[i + 1] });
        det_sum += est.det;
        abs_det_sum += @abs(est.det);
        err_sum += est.err;
    }
    const n_terms: f64 = @floatFromInt(points.len);
    const total_err = err_sum * (1.0 + 4.0 * n_terms * eps) + 4.0 * n_terms * eps * abs_det_sum + 16.0 * std.math.floatMin(f64);
    // Keep the exact running sum well below f64 overflow so the fast filter
    // never certifies a ring whose exact interval accumulation overflows.
    const safe_sum_limit: f64 = 0x1p1018;
    if (std.math.isFinite(det_sum) and std.math.isFinite(total_err) and
        abs_det_sum < safe_sum_limit and total_err < safe_sum_limit and
        @abs(det_sum) > total_err)
    {
        return if (det_sum > 0) 1 else -1;
    }
    var result = exact(0);
    for (1..points.len - 1) |i| result = add(result, area(points[0], points[i], points[i + 1]) orelse return 0);
    return if (finite(result)) sign(result) else 0;
}

fn forward(a: Point, b: Point, c: Point) bool {
    var result = exact(0);
    for (0..2) |axis| result = add(result, rounding.multiply(rounding.subtract(b[axis], a[axis]), rounding.subtract(c[axis], b[axis])));
    return finite(result) and result.low > 0;
}

fn edgesSeparatedOriented(a: Point, b: Point, c: Point, d: Point) bool {
    const ab_c = areaSign(a, b, c) orelse return false;
    const ab_d = areaSign(a, b, d) orelse return false;
    if (ab_c != 0 and ab_c == ab_d) return true;
    const cd_a = areaSign(c, d, a) orelse return false;
    const cd_b = areaSign(c, d, b) orelse return false;
    return cd_a != 0 and cd_a == cd_b;
}

const Loop = struct { start: usize, len: usize };

// Division-free winding at a fixed representative of each possible box.
// Uniform edge separation proves the same containment for every choice.
fn inside(point: Point, polygon: []const Point) ?bool {
    const q: Point = .{ exact(point[0].low), exact(point[1].low) };
    var winding: i32 = 0;
    for (polygon, 0..) |point_a, i| {
        const point_b = polygon[(i + 1) % polygon.len];
        const a: Point = .{ exact(point_a[0].low), exact(point_a[1].low) };
        const b: Point = .{ exact(point_b[0].low), exact(point_b[1].low) };
        const up = a[1].low <= q[1].low and q[1].low < b[1].low;
        const down = b[1].low <= q[1].low and q[1].low < a[1].low;
        if (!up and !down) continue;
        const orientation = areaSign(a, b, q) orelse return null;
        if (orientation == 0) return null;
        if (up and orientation > 0) winding += 1;
        if (down and orientation < 0) winding -= 1;
    }
    return winding != 0;
}

const stack_points = 256;
const max_points = 4096;
const max_triangles = max_points + 2 * 16 - 2;

fn validateDomain(allocator: std.mem.Allocator, points: []const Point, loops: []const Loop) Error!bool {
    const n = points.len;
    for (points) |point| for (point) |component| {
        if (!finite(component)) return false;
    };
    var stack_next: [stack_points]u16 = undefined;
    var stack_emin_x: [stack_points]f64 = undefined;
    var stack_emax_x: [stack_points]f64 = undefined;
    var stack_emin_y: [stack_points]f64 = undefined;
    var stack_emax_y: [stack_points]f64 = undefined;
    const heap = n > stack_points;
    const next_idx = if (!heap) stack_next[0..n] else try allocator.alloc(u16, n);
    defer if (heap) allocator.free(next_idx);
    const emin_x = if (!heap) stack_emin_x[0..n] else try allocator.alloc(f64, n);
    defer if (heap) allocator.free(emin_x);
    const emax_x = if (!heap) stack_emax_x[0..n] else try allocator.alloc(f64, n);
    defer if (heap) allocator.free(emax_x);
    const emin_y = if (!heap) stack_emin_y[0..n] else try allocator.alloc(f64, n);
    defer if (heap) allocator.free(emin_y);
    const emax_y = if (!heap) stack_emax_y[0..n] else try allocator.alloc(f64, n);
    defer if (heap) allocator.free(emax_y);
    for (loops) |loop| {
        var k: usize = 0;
        while (k + 1 < loop.len) : (k += 1) {
            next_idx[loop.start + k] = @intCast(loop.start + k + 1);
        }
        next_idx[loop.start + loop.len - 1] = @intCast(loop.start);
    }
    for (0..n) |i| {
        const ni: usize = next_idx[i];
        const nni: usize = next_idx[ni];
        const a = points[i];
        const an = points[ni];
        const turn = areaSign(a, an, points[nni]) orelse return false;
        if (turn == 0 and !forward(a, an, points[nni])) return false;
        emin_x[i] = rounding.minF64(a[0].low, an[0].low);
        emax_x[i] = rounding.maxF64(a[0].high, an[0].high);
        emin_y[i] = rounding.minF64(a[1].low, an[1].low);
        emax_y[i] = rounding.maxF64(a[1].high, an[1].high);
    }
    if (n >= 16) {
        // Sweep-line by emin_x: any edge with emin_x[j] > emax_x[i] is
        // guaranteed separated on X, turning O(n^2) checks into O(n log n)
        // with identical mathematical coverage.
        var stack_order: [stack_points]u16 = undefined;
        const order = if (!heap) stack_order[0..n] else try allocator.alloc(u16, n);
        defer if (heap) allocator.free(order);
        for (0..n) |i| order[i] = @intCast(i);
        if (!heap) {
            // Insertion sort is fast for mostly-ordered polygon edges (n <= 256).
            for (1..n) |k| {
                const key = order[k];
                const key_x = emin_x[key];
                var m = k;
                while (m > 0 and emin_x[order[m - 1]] > key_x) : (m -= 1) {
                    order[m] = order[m - 1];
                }
                order[m] = key;
            }
        } else {
            const Ctx = struct {
                xs: []const f64,
                fn less(ctx: @This(), a: u16, b: u16) bool {
                    return ctx.xs[a] < ctx.xs[b];
                }
            };
            std.sort.pdq(u16, order, Ctx{ .xs = emin_x }, Ctx.less);
        }
        for (0..n) |oi| {
            const i: usize = order[oi];
            const ni: usize = next_idx[i];
            const ai_max_x = emax_x[i];
            const ai_min_y = emin_y[i];
            const ai_max_y = emax_y[i];
            const a = points[i];
            const an = points[ni];
            for (oi + 1..n) |oj| {
                const j: usize = order[oj];
                if (emin_x[j] > ai_max_x) break;
                if (ai_max_y < emin_y[j] or emax_y[j] < ai_min_y) continue;
                const nj: usize = next_idx[j];
                if (ni == j or nj == i) continue;
                if (!edgesSeparatedOriented(a, an, points[j], points[nj])) return false;
            }
        }
    } else {
        for (0..n) |i| {
            const ni: usize = next_idx[i];
            const ai_min_x = emin_x[i];
            const ai_max_x = emax_x[i];
            const ai_min_y = emin_y[i];
            const ai_max_y = emax_y[i];
            const a = points[i];
            const an = points[ni];
            for (i + 1..n) |j| {
                const nj: usize = next_idx[j];
                if (ni == j or nj == i) continue;
                if (ai_max_x < emin_x[j] or emax_x[j] < ai_min_x or
                    ai_max_y < emin_y[j] or emax_y[j] < ai_min_y) continue;
                if (!edgesSeparatedOriented(a, an, points[j], points[nj])) return false;
            }
        }
    }
    const outer = points[0..loops[0].len];
    for (loops[1..], 1..) |hole, i| {
        if (!(inside(points[hole.start], outer) orelse return false)) return false;
        for (loops[1..i]) |other| {
            if (inside(points[hole.start], points[other.start..][0..other.len]) orelse return false) return false;
            if (inside(points[other.start], points[hole.start..][0..hole.len]) orelse return false) return false;
        }
    }
    return true;
}

const EdgeSlot = struct { key: u32 = 0, sum: i16 = 0 };

fn verifyBoundaryOnTable(
    table: []EdgeSlot,
    used: []bool,
    n: usize,
    outer_len: usize,
    hole_lens: []const usize,
    reverse_holes: []const bool,
    triangles: []const [3]u32,
    max_distinct: usize,
) bool {
    const cap: u32 = @intCast(table.len);
    const mask: u32 = cap - 1;
    const shift: u5 = @intCast(32 - @ctz(cap));
    var distinct: usize = 0;
    var nonzero: usize = 0;

    for (triangles) |triangle| {
        inline for (0..3) |c| {
            const v = triangle[c];
            if (v >= n) return false;
            used[v] = true;
        }
        inline for (0..3) |corner| {
            const a = triangle[corner];
            const b = triangle[(corner + 1) % 3];
            if (a == b) return false;
            const low: u16 = @intCast(if (a < b) a else b);
            const high: u16 = @intCast(if (a < b) b else a);
            const key: u32 = (@as(u32, low) << 16) | high;
            const dir: i16 = if (a < b) 1 else -1;
            var idx: u32 = (key *% 0x9e37_79b1) >> shift;
            while (true) : (idx = (idx + 1) & mask) {
                const slot = &table[idx];
                if (slot.key == 0) {
                    distinct += 1;
                    if (distinct > max_distinct) return false;
                    slot.key = key;
                    slot.sum = dir;
                    nonzero += 1;
                    break;
                }
                if (slot.key == key) {
                    const prev = slot.sum;
                    const next = prev + dir;
                    slot.sum = next;
                    if (prev == 0) {
                        nonzero += 1;
                    } else if (next == 0) {
                        nonzero -= 1;
                    }
                    break;
                }
            }
        }
    }
    for (used[0..n]) |present| if (!present) return false;

    var start: usize = 0;
    for (0..hole_lens.len + 1) |ri| {
        const len = if (ri == 0) outer_len else hole_lens[ri - 1];
        const reverse = ri != 0 and reverse_holes[ri - 1];
        for (0..len) |j| {
            const u = start + j;
            const v = start + if (j + 1 < len) j + 1 else 0;
            const a = if (reverse) v else u;
            const b = if (reverse) u else v;
            const low: u16 = @intCast(if (a < b) a else b);
            const high: u16 = @intCast(if (a < b) b else a);
            const key: u32 = (@as(u32, low) << 16) | high;
            const dir: i16 = if (a < b) -1 else 1;
            var idx: u32 = (key *% 0x9e37_79b1) >> shift;
            while (true) : (idx = (idx + 1) & mask) {
                const slot = &table[idx];
                if (slot.key == 0) return false;
                if (slot.key == key) {
                    const prev = slot.sum;
                    const next = prev + dir;
                    slot.sum = next;
                    if (prev == 0) {
                        nonzero += 1;
                    } else if (next == 0) {
                        nonzero -= 1;
                    }
                    break;
                }
            }
        }
        start += len;
    }
    return nonzero == 0;
}

fn verifyBoundaryWithTable(
    comptime cap: usize,
    n: usize,
    outer_len: usize,
    hole_lens: []const usize,
    reverse_holes: []const bool,
    triangles: []const [3]u32,
    max_distinct: usize,
) bool {
    var table: [cap]EdgeSlot = @splat(.{});
    var used: [stack_points]bool = @splat(false);
    return verifyBoundaryOnTable(&table, used[0..n], n, outer_len, hole_lens, reverse_holes, triangles, max_distinct);
}

/// Integer boundary only; strict geometry/domain proofs remain the caller's duty.
/// This predicate alone does not prove exact edge incidence or valid coverage.
pub fn verifyBoundary(allocator: std.mem.Allocator, n: usize, outer_len: usize, hole_lens: []const usize, reverse_holes: []const bool, triangles: []const [3]u32) Error!bool {
    if (n < 3 or n > max_points or outer_len < 3 or outer_len > n or hole_lens.len > 16 or
        reverse_holes.len != hole_lens.len or triangles.len != n + 2 * hole_lens.len - 2) return false;
    var total = outer_len;
    for (hole_lens) |len| {
        if (len < 3 or len > n - total) return false;
        total += len;
    }
    if (total != n) return false;
    // Every cancelling undirected edge appears at least twice, so at most
    // (triangles.len * 3 + n) / 2 distinct edges can ever all sum to zero.
    const max_distinct = (triangles.len * 3 + n) / 2;
    if (n <= stack_points) {
        if (max_distinct <= 64) {
            return verifyBoundaryWithTable(128, n, outer_len, hole_lens, reverse_holes, triangles, max_distinct);
        } else if (max_distinct <= 256) {
            return verifyBoundaryWithTable(512, n, outer_len, hole_lens, reverse_holes, triangles, max_distinct);
        } else if (max_distinct <= 512) {
            return verifyBoundaryWithTable(1024, n, outer_len, hole_lens, reverse_holes, triangles, max_distinct);
        }
    }
    const cap = std.math.ceilPowerOfTwo(usize, max_distinct * 2) catch return error.MeshTooLarge;
    const table = try allocator.alloc(EdgeSlot, cap);
    defer allocator.free(table);
    @memset(table, .{});
    const used = try allocator.alloc(bool, n);
    defer allocator.free(used);
    @memset(used, false);
    return verifyBoundaryOnTable(table, used, n, outer_len, hole_lens, reverse_holes, triangles, max_distinct);
}

pub fn verify(allocator: std.mem.Allocator, face: Face) Error!bool {
    return verifyImpl(true, false, allocator, face);
}

/// Exact planar product caller owns source provenance and any positional budget.
/// Preserve prescribed hole directions without repeating a generic plane fit.
pub fn verifyPrescribedPlanarDomain(allocator: std.mem.Allocator, face: Face) Error!bool {
    return verifyImpl(false, true, allocator, face);
}

fn verifyImpl(comptime metric: bool, comptime prescribed: bool, allocator: std.mem.Allocator, face: Face) Error!bool {
    @setFloatMode(.strict);
    const n = face.source.len;
    if (n < 3 or n > max_points or face.hole_lens.len > 16 or face.triangles.len > max_triangles or
        face.source_ids.len != n or face.possible.len != n or face.outer_len < 3 or face.outer_len > n or
        (metric and (!std.math.isFinite(face.precision) or face.precision <= 0))) return false;
    var loops: [17]Loop = undefined;
    loops[0] = .{ .start = 0, .len = face.outer_len };
    var offset = face.outer_len;
    for (face.hole_lens, 1..) |len, i| {
        if (len < 3 or len > n - offset) return false;
        loops[i] = .{ .start = offset, .len = len };
        offset += len;
    }
    const rings = loops[0 .. face.hole_lens.len + 1];
    if (offset != n or face.triangles.len != n + 2 * face.hole_lens.len - 2) return false;
    for (face.source_error) |value| if (!std.math.isFinite(value) or value < 0) return false;
    const source_error = rounding.displacement(.{ exact(face.source_error[0]), exact(face.source_error[1]), exact(face.source_error[2]) }, .{ 0, 0, 0 });
    if (n <= stack_points) {
        for (face.source_ids, 0..) |id, i| {
            for (face.source_ids[i + 1 ..]) |other| if (id == other) return false;
        }
    } else {
        const sorted_ids = try allocator.dupe(u64, face.source_ids);
        defer allocator.free(sorted_ids);
        std.sort.pdq(u64, sorted_ids, {}, std.sort.asc(u64));
        for (1..n) |i| if (sorted_ids[i] == sorted_ids[i - 1]) return false;
    }
    for (0..n) |i| {
        for (face.source[i], face.possible[i]) |coordinate, possible| if (!std.math.isFinite(coordinate) or !finite(possible)) return false;
        if (metric) {
            const displacement = std.math.nextAfter(f64, rounding.displacement(face.possible[i], face.source[i]) + source_error, std.math.inf(f64));
            if (!std.math.isFinite(displacement) or displacement > face.precision) return false;
        }
    }
    const normal = vec.newellNormal(face.source[0..face.outer_len]);
    var norm2 = exact(0);
    for (normal) |component| norm2 = add(norm2, rounding.multiply(exact(component), exact(component)));
    if (!finite(norm2) or norm2.low <= 0) return false;
    // Any explicitly bounded plane suffices. This does not assume the source
    // face's tiny post-transform residual is an authored boundary feature.
    if (metric) {
        const tolerance2 = rounding.multiply(exact(face.precision), exact(face.precision));
        const allowed = rounding.multiply(tolerance2, norm2);
        for (face.source) |point| {
            var residual = exact(0);
            for (0..3) |axis| {
                const p = enclose(point[axis], face.source_error[axis]);
                const origin = enclose(face.source[0][axis], face.source_error[axis]);
                residual = add(residual, rounding.multiply(rounding.subtract(p, origin), exact(normal[axis])));
            }
            const largest = rounding.maxF64(@abs(residual.low), @abs(residual.high));
            const distance = rounding.multiply(exact(largest), exact(largest));
            if (!finite(residual) or !finite(distance) or !finite(allowed) or distance.high > allowed.low) return false;
        }
    }
    var drop: usize = 0;
    for (1..3) |axis| if (@abs(normal[axis]) > @abs(normal[drop])) {
        drop = axis;
    };
    const x = (drop + 1) % 3;
    const y = (drop + 2) % 3;
    // Extrusion sides and common caps (up to 64 vertices) need no heap scratch.
    var source_buffer: [64]Point = undefined;
    const source = if (n <= source_buffer.len) source_buffer[0..n] else try allocator.alloc(Point, n);
    defer if (n > source_buffer.len) allocator.free(source);
    var possible_buffer: [64]Point = undefined;
    const possible = if (n <= possible_buffer.len) possible_buffer[0..n] else try allocator.alloc(Point, n);
    defer if (n > possible_buffer.len) allocator.free(possible);
    // Reuse only this call's validated projected inputs, including endpoint bits.
    var identical = true;
    for (0..n) |i| {
        source[i] = .{ enclose(face.source[i][x], face.source_error[x]), enclose(face.source[i][y], face.source_error[y]) };
        possible[i] = .{ face.possible[i][x], face.possible[i][y] };
        for (source[i], possible[i]) |a, b| identical = identical and @as(u64, @bitCast(a.low)) == @as(u64, @bitCast(b.low)) and @as(u64, @bitCast(a.high)) == @as(u64, @bitCast(b.high));
    }
    if (!try validateDomain(allocator, source, rings) or (!identical and !try validateDomain(allocator, possible, rings))) return false;
    const winding = ringSign(source[0..face.outer_len]);
    if (winding == 0 or (!identical and ringSign(possible[0..face.outer_len]) != winding)) return false;
    var reverse_holes: [16]bool = undefined;
    for (rings[1..], 0..) |loop, i| {
        const source_winding = ringSign(source[loop.start..][0..loop.len]);
        if (source_winding == 0 or (!identical and ringSign(possible[loop.start..][0..loop.len]) != source_winding)) return false;
        reverse_holes[i] = source_winding == winding;
        if (prescribed and reverse_holes[i]) return false;
    }
    if (!try verifyBoundary(allocator, n, face.outer_len, face.hole_lens, reverse_holes[0..face.hole_lens.len], face.triangles)) return false;
    for (face.triangles) |triangle| {
        const fast = rounding.projectedAreaSignFiniteOrdered(.{ possible[triangle[0]], possible[triangle[1]], possible[triangle[2]] });
        if ((winding > 0 and fast == .positive) or (winding < 0 and fast == .negative)) continue;
        if ((winding > 0 and fast == .negative) or (winding < 0 and fast == .positive)) return false;
        const projected = area(possible[triangle[0]], possible[triangle[1]], possible[triangle[2]]) orelse return false;
        if ((winding > 0 and projected.low < 0) or (winding < 0 and projected.high > 0)) return false;
        if (projected.low == 0 and projected.high == 0) {
            // A zero in one projection could hide a vertical 3D flap. A zero
            // ear must have provably zero area in every coordinate plane.
            for (0..3) |axis| {
                const a = (axis + 1) % 3;
                const b = (axis + 2) % 3;
                var p: [3]Point = undefined;
                for (triangle, 0..) |vertex, i| p[i] = .{ face.possible[vertex][a], face.possible[vertex][b] };
                const component = rounding.projectedArea(p) orelse return false;
                if (component.low != 0 or component.high != 0) return false;
            }
        }
    }
    return true;
}
