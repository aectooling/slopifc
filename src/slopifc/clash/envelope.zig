//! Conservative PCA-aligned bounding cylinder broad-phase separation test.
//! Any inconclusive or degenerate projection always falls through to narrow phase.
const std = @import("std");
const t = @import("types.zig");
const V = t.V;
const dot = t.dot;
const scale = t.scale;
const cross = t.cross;

/// Maximum index count per mesh for which cylinder fitting is attempted.
/// Keeps broad-phase fitting fast for pipes, beams, ducts, and profiles while
/// skipping massive terrain/site meshes (>4,096 triangles).
pub const max_indices: usize = 12288;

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

fn magnitude(m: t.Transform, b: t.Box) f64 {
    var bound = @abs(m.offset);
    const p = @max(@abs(b.lo), @abs(b.hi));
    inline for (0..3) |i| bound += scale(@abs(m.cols[i]), p[i]);
    return @reduce(.Max, bound);
}

pub noinline fn reject(meshes: []const t.Mesh, p: t.Product, q: t.Product, origin: V, cache: []?Cylinder, c: *t.Control) !bool {
    const a = meshes[p.geometry];
    const b = meshes[q.geometry];
    if (a.indices.len < 3 or b.indices.len < 3) return false;
    if (@max(a.indices.len, b.indices.len) > max_indices) return false;
    try c.tick();
    var ma = p.matrix;
    ma.offset += p.origin - origin;
    var mb = q.matrix;
    mb.offset += q.origin - origin;
    const ca = ma.apply(a.bounds.center());
    const cb = mb.apply(b.bounds.center());
    const clearance = if (c.req.flags & 2 != 0 and c.req.clearance_m > 0) c.req.clearance_m else 0;
    const mag = magnitude(ma, a.bounds) + magnitude(mb, b.bounds);
    const margin = clearance + 1e-9 + 1e-13 * mag;
    if (!std.math.isFinite(margin)) return false;
    if (cache[p.geometry] == null) cache[p.geometry] = try Cylinder.fit(a, c);
    if (cache[q.geometry] == null) cache[q.geometry] = try Cylinder.fit(b, c);
    return cache[p.geometry].?.separated(cache[q.geometry].?, ma, mb, ca, cb, margin);
}
