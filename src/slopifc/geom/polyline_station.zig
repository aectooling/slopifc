//! Streaming station lookup shared by geometry and pinned-view comparison.
//! Distances and the roundoff allowance are in model units.
const std = @import("std");
const vec = @import("vec.zig");
const V3 = vec.Vec3;

pub const max_segments = 4096;

pub fn endSlack(station: f64) f64 {
    // Allow roundoff in the STEP decimal representation of the last station.
    return 1e-11 * @max(1, station);
}

pub const Frame = struct { origin: V3, x: V3, y: V3, z: V3 };

pub const Station = struct {
    remaining: f64,
    slack: f64,
    frame: ?Frame = null,

    pub fn init(distance: f64) ?Station {
        if (!std.math.isFinite(distance) or distance < 0) return null;
        return .{ .remaining = distance, .slack = endSlack(distance) };
    }

    /// Keep the incoming tangent at a bend. A two-point directrix defines
    /// a line which can extend past its second control point. Callers can
    /// continue past the station to validate the rest of the polyline.
    pub fn advance(self: *Station, a: V3, b: V3, two_points: bool) error{Unsupported}!void {
        const delta = vec.sub(b, a);
        const span = vec.length(delta);
        if (!(span > 0) or !std.math.isFinite(span)) return error.Unsupported;
        if (self.frame != null) return;
        const d = self.remaining;
        if (!two_points and d > span + self.slack) {
            self.remaining -= span;
            return;
        }
        const x = vec.normalize(delta) orelse return error.Unsupported;
        const y = vec.normalize(.{ -x[1], x[0], 0 }) orelse return error.Unsupported;
        const p = if (@abs(d - span) <= self.slack) b else vec.add(a, vec.scale(x, d));
        for (p) |v| if (!std.math.isFinite(v)) return error.Unsupported;
        self.frame = .{ .origin = p, .x = x, .y = y, .z = vec.cross(x, y) };
    }
};
