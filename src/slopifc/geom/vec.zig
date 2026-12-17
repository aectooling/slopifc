//! Canonical vector operations shared by geometry mapping, tessellation, and
//! serialization.

const std = @import("std");
const taxonomy = @import("taxonomy.zig");

pub const Vec2 = [2]f64;
pub const Vec3 = taxonomy.Vec3;

/// Repository-wide near-zero threshold for vector normalization.
pub const normalization_tolerance: f64 = 1e-10;
const normalization_tolerance_squared = normalization_tolerance * normalization_tolerance;

pub fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn scale(v: Vec3, factor: f64) Vec3 {
    return .{ v[0] * factor, v[1] * factor, v[2] * factor };
}

pub fn dot(a: Vec3, b: Vec3) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn lengthSquared(v: Vec3) f64 {
    return dot(v, v);
}

pub fn length(v: Vec3) f64 {
    return @sqrt(lengthSquared(v));
}

pub fn distance(a: Vec3, b: Vec3) f64 {
    return length(sub(a, b));
}

/// Return a unit vector, rejecting non-finite and near-zero squared lengths.
pub fn normalize(v: Vec3) ?Vec3 {
    const length_squared = lengthSquared(v);
    if (!std.math.isFinite(length_squared) or length_squared <= normalization_tolerance_squared) return null;
    return scale(v, 1.0 / @sqrt(length_squared));
}

fn lengthSquared2(v: Vec2) f64 {
    return v[0] * v[0] + v[1] * v[1];
}

pub fn length2(v: Vec2) f64 {
    return @sqrt(lengthSquared2(v));
}

pub fn distance2(a: Vec2, b: Vec2) f64 {
    return length2(.{ a[0] - b[0], a[1] - b[1] });
}

pub fn normalize2(v: Vec2) ?Vec2 {
    const length_squared = lengthSquared2(v);
    if (!std.math.isFinite(length_squared) or length_squared <= normalization_tolerance_squared) return null;
    const inverse_length = 1.0 / @sqrt(length_squared);
    return .{ v[0] * inverse_length, v[1] * inverse_length };
}

/// Newell's method over a closed polygon loop. The result has magnitude twice
/// the polygon area and is not normalized.
pub fn newellNormal(loop: []const Vec3) Vec3 {
    var normal: Vec3 = .{ 0, 0, 0 };
    for (loop, 0..) |point, i| {
        const next = loop[(i + 1) % loop.len];
        normal[0] += (point[1] - next[1]) * (point[2] + next[2]);
        normal[1] += (point[2] - next[2]) * (point[0] + next[0]);
        normal[2] += (point[0] - next[0]) * (point[1] + next[1]);
    }
    return normal;
}

pub fn newellUnitNormal(loop: []const Vec3) ?Vec3 {
    return normalize(newellNormal(loop));
}
