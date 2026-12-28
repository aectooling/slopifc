//! Length stations on smooth polynomial B-splines. Keep knot parameters
//! separate from distances, including on straight, non-uniform rails.
const std = @import("std");
const Curve = @import("nurbs.zig").Curve;
const Frame = @import("mapping.zig").Mat4;
const Work = @import("work.zig").Work;
const vec = @import("vec.zig");

curve: Curve,
params: []const f64,
stations: []const f64,

const Rail = @This();

pub fn init(a: std.mem.Allocator, work: *Work, curve: Curve, chord: f64, angle: f64) !Rail {
    if (curve.basis.degree > 3) return error.UnsupportedEntity;
    var params: std.ArrayListUnmanaged(f64) = .empty;
    var spans = curve.basis.spans();
    try params.append(a, curve.basis.domain()[0]);
    const limit = Curve.Limit{ .turn = angle, .sagitta = chord, .count = 4097 };
    while (spans.next()) |span| {
        try curve.divide(a, work, &params, span[0], span[1], limit);
        try Curve.put(a, &params, span[1], limit);
    }
    const distances = try a.alloc(f64, params.items.len);
    distances[0] = 0;
    for (params.items[1..], 1..) |end, i| {
        const start = params.items[i - 1];
        try work.spend(5 * (curve.basis.degree + 1));
        const index = curve.basis.find(start);
        const incoming = vec.normalize(curve.on(index, end).tangent) orelse return error.UnsupportedEntity;
        const outgoing = vec.normalize(curve.at(end).tangent) orelse return error.UnsupportedEntity;
        if (vec.distance(incoming, outgoing) > 1e-10) return error.UnsupportedEntity;
        distances[i] = distances[i - 1] + length(curve, index, start, end);
        if (!std.math.isFinite(distances[i]) or distances[i] <= distances[i - 1]) return error.MalformedGeometry;
    }
    return .{ .curve = curve, .params = params.items, .stations = distances };
}

// Five-point Gauss-Legendre quadrature of speed on one already subdivided
// knot interval. Unlike chord sums, this includes the length around bends.
fn length(curve: Curve, index: usize, start: f64, end: f64) f64 {
    const half = (end - start) * 0.5;
    const mid = start + half;
    var sum = (128.0 / 225.0) * vec.length(curve.on(index, mid).tangent);
    for ([_]f64{ 0.5384693101056831, 0.9061798459386640 }, [_]f64{ 0.4786286704993665, 0.2369268850561891 }) |node, weight| {
        const delta = half * node;
        sum += weight * (vec.length(curve.on(index, mid - delta).tangent) + vec.length(curve.on(index, mid + delta).tangent));
    }
    return half * sum;
}

pub fn frame(self: Rail, station: f64) !Frame {
    if (station < 0) return error.MalformedGeometry;
    const i = std.sort.lowerBound(f64, self.stations, station, struct {
        fn compare(value: f64, item: f64) std.math.Order {
            return std.math.order(value, item);
        }
    }.compare);
    if (i == self.stations.len) return error.MalformedGeometry;
    var hi = self.params[i];
    if (station != self.stations[i]) {
        const start = self.params[i - 1];
        const index = self.curve.basis.find(start);
        var lo = start;
        for (0..53) |_| {
            const mid = lo + (hi - lo) * 0.5;
            if (mid == lo or mid == hi) break;
            if (length(self.curve, index, start, mid) < station - self.stations[i - 1]) lo = mid else hi = mid;
        }
    }
    const sample = self.curve.at(hi);
    const x = vec.normalize(sample.tangent) orelse return error.UnsupportedEntity;
    const y = vec.normalize(.{ -x[1], x[0], 0 }) orelse return error.UnsupportedEntity;
    return Frame.fromBasis(.{ .origin = sample.point, .x = x, .y = y, .z = vec.cross(x, y) });
}
