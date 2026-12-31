//! Conservative OBB slab-bounds and PCA-aligned bounding cylinder broad-phase
//! rejection tests. Any inconclusive or degenerate projection always falls
//! through to narrow phase.
const std = @import("std");
const t = @import("types.zig");
const V = t.V;
const dot = t.dot;
const scale = t.scale;
const cross = t.cross;

const eps: f64 = 1e-9;

/// Maximum index count per mesh for which cylinder fitting is attempted.
/// Keeps broad-phase fitting fast for pipes, beams, ducts, and profiles while
/// skipping massive terrain/site meshes (>4,096 triangles).
pub const max_indices: usize = 12288;

const BoxBounds = struct {
    /// Conservative upper bound on any possible hard penetration depth between
    /// the two meshes (sound for closed-closed, closed-open, open-closed, and
    /// open-open pairs across world and both local OBB slab frames).
    hard_upper: f64 = t.inf,
    /// Conservative lower bound on Euclidean distance between the two meshes.
    sep_lower: f64 = 0,

    inline fn canHard(self: BoxBounds, hard_tol: f64) bool {
        return self.hard_upper > eps and self.hard_upper >= hard_tol;
    }

    inline fn canClearance(self: BoxBounds, clearance_m: f64) bool {
        return !(self.sep_lower > clearance_m + eps);
    }
};

fn direction(v: V) ?V {
    const l = @sqrt(dot(v, v));
    if (!(l > 1e-15) or !std.math.isFinite(l)) return null;
    return scale(v, 1.0 / l);
}

fn project(m: t.Transform, n: V) V {
    return .{ dot(m.cols[0], n), dot(m.cols[1], n), dot(m.cols[2], n) };
}

fn linear(m: t.Transform, v: V) V {
    return scale(m.cols[0], v[0]) + scale(m.cols[1], v[1]) + scale(m.cols[2], v[2]);
}

fn finiteVec(v: V) bool {
    const a: [3]f64 = v;
    return std.math.isFinite(a[0]) and std.math.isFinite(a[1]) and std.math.isFinite(a[2]);
}

fn point(mesh: t.Mesh, id: u32) V {
    const p = mesh.vertices[@as(usize, id) * mesh.stride ..][0..3];
    return .{ p[0], p[1], p[2] };
}

pub const Cylinder = struct {
    axis: V,
    half: f64,
    radius: f64,
    valid: bool,

    /// Power iteration on the second moment about `mesh.bounds.center()` proposes
    /// the cylinder axis. The second pass bounds EVERY indexed vertex axially and
    /// radially, so even a poor eigenvector still yields a sound convex envelope
    /// enclosing every triangle of `mesh`.
    pub noinline fn fit(mesh: t.Mesh, c: *t.Control) !Cylinder {
        const invalid = Cylinder{ .axis = .{ 0, 0, 1 }, .half = 0, .radius = 0, .valid = false };
        if (mesh.indices.len < 3) return invalid;
        const center = mesh.bounds.center();
        if (!finiteVec(center)) return invalid;
        var cov: [3]V = @splat(@splat(0));
        for (mesh.indices, 0..) |id, i| {
            if (i % 64 == 0) try c.tick();
            const v = point(mesh, id);
            if (!finiteVec(v)) return invalid;
            const p = v - center;
            inline for (0..3) |k| cov[k] += scale(p, p[k]);
        }
        const seed: V = if (cov[0][0] >= @max(cov[1][1], cov[2][2]))
            .{ 1, 0, 0 }
        else if (cov[1][1] >= cov[2][2])
            .{ 0, 1, 0 }
        else
            .{ 0, 0, 1 };
        var axis = seed;
        for (0..10) |_| {
            axis = direction(.{ dot(cov[0], axis), dot(cov[1], axis), dot(cov[2], axis) }) orelse break;
        }
        if (!finiteVec(axis)) return invalid;
        var r2: f64 = 0;
        var half: f64 = 0;
        for (mesh.indices, 0..) |id, i| {
            if (i % 64 == 0) try c.tick();
            const p = point(mesh, id) - center;
            const h = dot(p, axis);
            const perp = p - scale(axis, h);
            r2 = @max(r2, dot(perp, perp));
            half = @max(half, @abs(h));
        }
        const radius = @sqrt(r2);
        if (!std.math.isFinite(half) or !std.math.isFinite(radius)) return invalid;
        return .{ .axis = axis, .half = half, .radius = radius, .valid = true };
    }

    /// Exact support radius of `m(C)` along world unit direction `n` via the
    /// transpose linear map `v = A^T n`. Sound for arbitrary affine transforms
    /// (rotations, reflections, non-uniform scales, shears, and singular matrices).
    fn support(s: Cylinder, m: t.Transform, n: V) f64 {
        const v = project(m, n);
        const axial = dot(v, s.axis);
        const radial = cross(v, s.axis);
        return @abs(axial) * s.half + @sqrt(dot(radial, radial)) * s.radius;
    }

    fn separated(a: Cylinder, b: Cylinder, ma: t.Transform, mb: t.Transform, ca: V, cb: V, margin: f64) bool {
        if (!a.valid or !b.valid) return false;
        const d = cb - ca;
        if (!finiteVec(d)) return false;
        const u = direction(linear(ma, a.axis));
        const v = direction(linear(mb, b.axis));
        var candidates: [4]?V = .{ null, null, null, d };
        if (u) |uu| candidates[0] = d - scale(uu, dot(uu, d));
        if (v) |vv| candidates[1] = d - scale(vv, dot(vv, d));
        if (u != null and v != null) candidates[2] = cross(u.?, v.?);
        for (candidates) |cand| {
            const axis = cand orelse continue;
            const n = direction(axis) orelse continue;
            const sep = @abs(dot(d, n));
            const sa = a.support(ma, n);
            const sb = b.support(mb, n);
            const rhs = sa + sb + margin + 1e-13 * (sa + sb);
            if (std.math.isFinite(sep) and std.math.isFinite(rhs) and sep > rhs) return true;
        }
        return false;
    }
};

fn validBox(b: t.Box) bool {
    return finiteVec(b.lo) and finiteVec(b.hi) and @reduce(.And, b.lo <= b.hi);
}

fn magnitude(m: t.Transform, b: t.Box) f64 {
    var bound = @abs(m.offset);
    const p = @max(@abs(b.lo), @abs(b.hi));
    inline for (0..3) |i| bound += scale(@abs(m.cols[i]), p[i]);
    return @reduce(.Max, bound);
}

inline fn isAxisAligned(m: t.Transform) bool {
    inline for (0..3) |ci| {
        const col: [3]f64 = m.cols[ci];
        const nz = @as(u8, @intFromBool(col[0] != 0)) +
            @as(u8, @intFromBool(col[1] != 0)) +
            @as(u8, @intFromBool(col[2] != 0));
        if (nz > 1) return false;
    }
    return true;
}

inline fn colsEqual(a: [3]V, b: [3]V) bool {
    inline for (0..3) |i| {
        if (!@reduce(.And, a[i] == b[i])) return false;
    }
    return true;
}

inline fn updateWorldAxes(wa: t.Box, wb: t.Box, world_err: f64, out: *BoxBounds) void {
    const a_lo: [3]f64 = wa.lo;
    const a_hi: [3]f64 = wa.hi;
    const b_lo: [3]f64 = wb.lo;
    const b_hi: [3]f64 = wb.hi;
    inline for (0..3) |i| {
        const signed_ov = @min(a_hi[i] - b_lo[i], b_hi[i] - a_lo[i]);
        if (std.math.isFinite(signed_ov)) {
            out.hard_upper = @min(out.hard_upper, signed_ov + world_err);
            if (signed_ov < 0) {
                out.sep_lower = @max(out.sep_lower, -signed_ov - world_err);
            }
        }
    }
}

fn updateFrame(box_a: t.Box, box_b: t.Box, frame_m: t.Transform, world_mag: f64, out: *BoxBounds) void {
    if (!validBox(box_a) or !validBox(box_b)) return;
    const volume = @abs(frame_m.determinant());
    if (!(volume > 1e-12) or !std.math.isFinite(volume)) return;
    const cols = frame_m.cols;
    const c0 = @sqrt(dot(cols[0], cols[0]));
    const c1 = @sqrt(dot(cols[1], cols[1]));
    const c2 = @sqrt(dot(cols[2], cols[2]));
    const det_cond = @max(1.0, (c0 * c1 * c2) / volume);
    if (!std.math.isFinite(det_cond)) return;
    const a_lo: [3]f64 = box_a.lo;
    const a_hi: [3]f64 = box_a.hi;
    const b_lo: [3]f64 = box_b.lo;
    const b_hi: [3]f64 = box_b.hi;
    inline for (0..3) |i| {
        const n = cross(cols[(i + 1) % 3], cols[(i + 2) % 3]);
        const n_len = @sqrt(dot(n, n));
        if (n_len > 0 and std.math.isFinite(n_len)) {
            const scale_i = volume / n_len;
            const loc_mag = @max(@max(@abs(a_lo[i]), @abs(a_hi[i])), @max(@abs(b_lo[i]), @abs(b_hi[i])));
            const axis_err = 64.0 * std.math.floatEps(f64) * det_cond * @max(world_mag, loc_mag * scale_i);
            const signed_ov = @min(a_hi[i] - b_lo[i], b_hi[i] - a_lo[i]);
            const scaled_ov = signed_ov * scale_i;
            if (std.math.isFinite(axis_err) and std.math.isFinite(scaled_ov)) {
                out.hard_upper = @min(out.hard_upper, scaled_ov + axis_err);
                if (scaled_ov < 0) {
                    out.sep_lower = @max(out.sep_lower, -scaled_ov - axis_err);
                }
            }
        }
    }
}

inline fn canReject(bounds: BoxBounds, hard_tol: f64, want_clearance: bool, clearance_m: f64) bool {
    return !bounds.canHard(hard_tol) and (!want_clearance or !bounds.canClearance(clearance_m));
}

pub noinline fn reject(
    meshes: []const t.Mesh,
    p: t.Product,
    q: t.Product,
    wa: t.Box,
    wb: t.Box,
    origin: V,
    cache: []?Cylinder,
    c: *t.Control,
) !bool {
    const a = meshes[p.geometry];
    const b = meshes[q.geometry];
    try c.tick();
    if (a.indices.len < 3 or b.indices.len < 3) return true;
    var ma = p.matrix;
    ma.offset += p.origin - origin;
    var mb = q.matrix;
    mb.offset += q.origin - origin;
    const want_clearance = c.req.flags & 2 != 0 and c.req.clearance_m > 0;
    const clearance = if (want_clearance) c.req.clearance_m else 0;
    const hard_tol = c.req.hard_tolerance_m;

    // 1. O(1) conservative slab bounds across world and local OBB axes.
    //    Prunes flush-touching, sub-tolerance, and OBB-separated pairs (even on
    //    >4,096-triangle meshes) before cylinder fitting, SBVH construction, or
    //    topology extraction.
    const mag_a = magnitude(ma, a.bounds);
    const mag_b = magnitude(mb, b.bounds);
    const world_mag = @max(@max(mag_a, mag_b), 1.0);
    if (std.math.isFinite(world_mag) and validBox(a.bounds) and validBox(b.bounds) and validBox(wa) and validBox(wb)) {
        var bounds = BoxBounds{};
        const world_err = 64.0 * std.math.floatEps(f64) * world_mag;
        updateWorldAxes(wa, wb, world_err, &bounds);
        if (canReject(bounds, hard_tol, want_clearance, clearance)) return true;

        const a_rotated = !isAxisAligned(ma);
        if (a_rotated) {
            if (ma.relative(mb)) |a_from_b| {
                updateFrame(a.bounds, a_from_b.bounds(b.bounds), ma, world_mag, &bounds);
                if (canReject(bounds, hard_tol, want_clearance, clearance)) return true;
            }
        }
        if (!isAxisAligned(mb) and !(a_rotated and colsEqual(ma.cols, mb.cols))) {
            if (mb.relative(ma)) |b_from_a| {
                updateFrame(b_from_a.bounds(a.bounds), b.bounds, mb, world_mag, &bounds);
                if (canReject(bounds, hard_tol, want_clearance, clearance)) return true;
            }
        }
    }

    // 2. PCA-aligned bounding cylinder broad-phase separation test (prunes
    //    oblique geometry baked into local vertices with identity matrices).
    if (@max(a.indices.len, b.indices.len) > max_indices) return false;
    const ca = ma.apply(a.bounds.center());
    const cb = mb.apply(b.bounds.center());
    const mag = mag_a + mag_b;
    const margin = clearance + 1e-9 + 1e-13 * mag;
    if (!std.math.isFinite(margin)) return false;
    if (cache[p.geometry] == null) cache[p.geometry] = try Cylinder.fit(a, c);
    if (cache[q.geometry] == null) cache[q.geometry] = try Cylinder.fit(b, c);
    return cache[p.geometry].?.separated(cache[q.geometry].?, ma, mb, ca, cb, margin);
}
