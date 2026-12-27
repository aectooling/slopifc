//! Streaming station lookup shared by geometry and pinned-view comparison.
//! Distances and the roundoff allowance are in model units.
const std = @import("std");
const vec = @import("vec.zig");
const lazy = @import("../parser/lazy_value.zig");
const V3 = vec.Vec3;

pub const max_segments = 4096;

pub fn endSlack(station: f64) f64 {
    // Allow roundoff in the STEP decimal representation of the last station.
    return 1e-11 * @max(1, station);
}

pub const Frame = struct { origin: [3]f128, axes: [3]V3 };

/// Apply a translation in the moving frame before rounding the origin.
/// The spacing between f64 northings can exceed the comparison tolerance.
pub fn translate(origin: [3]f128, axes: [3]V3, offset: [3]f128) [3]f128 {
    var p = origin;
    for (axes, offset) |axis, distance| {
        if (distance == 0) continue;
        for (&p, axis) |*v, component| {
            if (component != 0) v.* += distance * component;
        }
    }
    return p;
}

// Compact integer spellings such as "100." are already exact in f64.
pub fn exactInteger(value: f64, token: []const u8) bool {
    return value == 0 or (@abs(value) < 0x1p53 and token[token.len - 1] == '.');
}

pub fn number(v: lazy.Value) ?f128 {
    return switch (v.kind) {
        .integer => @floatFromInt(v.integer),
        .real => if (exactInteger(v.real, v.text)) v.real else std.fmt.parseFloat(f128, v.text) catch null,
        else => null,
    };
}

/// Preserve the STEP decimals until after subtraction. At a survey
/// northing of 6,000,000 m, rounding the endpoints to f64 first can
/// shorten a 10.1 m segment by more than the station snap allowance.
pub const Point = struct {
    coords: [3]f128 = @splat(0),
    dimension: usize = 0,

    pub fn read(list: lazy.Value) ?Point {
        if (list.kind != .list) return null;
        var result: Point = .{};
        var it = lazy.ElementIterator.init(list.inner);
        while (it.nextChecked() catch return null) |raw| {
            if (result.dimension == 3) return null;
            const v = lazy.scan(raw) orelse return null;
            result.coords[result.dimension] = number(v) orelse return null;
            result.dimension += 1;
        }
        return if (result.dimension >= 2) result else null;
    }
};

pub const Station = struct {
    remaining: f128,
    slack: f64,
    frame: ?Frame = null,

    pub fn init(distance: f128) ?Station {
        if (!std.math.isFinite(@as(f64, @floatCast(distance))) or distance < 0) return null;
        return .{ .remaining = distance, .slack = endSlack(@floatCast(distance)) };
    }

    /// Keep the incoming tangent at a bend. A two-point directrix defines
    /// a line which can extend past its second control point. Callers can
    /// continue past the station to validate the rest of the polyline.
    pub fn advance(self: *Station, a: Point, b: Point, two_points: bool) error{Unsupported}!void {
        var delta: [3]f128 = @splat(0);
        var components: usize = 0;
        var axis: usize = 0;
        var squared: f128 = 0;
        for (a.coords, b.coords, 0..) |start, end, i| {
            if (start == end) continue;
            components += 1;
            axis = i;
            delta[i] = end - start;
            squared += delta[i] * delta[i];
        }
        // Keep the existing finite f64 length check. One Newton step
        // recovers precision for the remaining distance and unit tangent
        // without requiring a binary128 square root on WASM.
        const seed: f128 = @sqrt(@as(f64, @floatCast(squared)));
        if (!(seed > 0) or !std.math.isFinite(seed)) return error.Unsupported;
        if (self.frame != null) return;
        // Axis-aligned segments have an exact span and need no wide divisions.
        const span = if (components == 1) @abs(delta[axis]) else (seed + squared / seed) * 0.5;
        const d = self.remaining;
        if (!two_points and d > span + self.slack) {
            self.remaining -= span;
            return;
        }
        if (!(span > vec.normalization_tolerance)) return error.Unsupported;
        const snap = @abs(d - span) <= self.slack;
        var x: V3 = undefined;
        var p: [3]f128 = undefined;
        for (0..3) |i| {
            const tangent = if (components == 1) std.math.sign(delta[i]) else delta[i] / span;
            x[i] = @floatCast(tangent);
            p[i] = if (snap) b.coords[i] else a.coords[i] + tangent * d;
            if (!std.math.isFinite(@as(f64, @floatCast(p[i])))) return error.Unsupported;
        }
        const y = vec.normalize(.{ -x[1], x[0], 0 }) orelse return error.Unsupported;
        self.frame = .{ .origin = p, .axes = .{ x, y, vec.cross(x, y) } };
    }
};
