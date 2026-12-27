//! Streaming station lookup shared by geometry and pinned-view comparison.
//! Distances and the roundoff allowance are in model units.
const std = @import("std");
const vec = @import("vec.zig");
const lazy = @import("../parser/lazy_value.zig");
const Decimal = @import("../parser/step_decimal.zig");
const Interval = @import("station_interval.zig");
const V3 = vec.Vec3;
pub const Vector = [3]f128;
pub const Basis = [3]Position;
pub const Coordinate = @import("placement_coordinate.zig");
pub const Position = [3]Coordinate;

pub fn position(v: Vector) Position {
    return .{ .{ .hi = v[0] }, .{ .hi = v[1] }, .{ .hi = v[2] } };
}

pub fn high(p: Position) Vector {
    return .{ p[0].hi, p[1].hi, p[2].hi };
}

pub const max_segments = 4096;

pub fn endSlack(station: anytype) @TypeOf(station) {
    // Allow roundoff in the STEP decimal representation of the last station.
    return 1e-11 * @max(1, station);
}

/// Keep the complete basis until the last child has been located. Rounding
/// even a unit vector to f64 can move a survey-scale child by nanometres.
pub const Frame = struct {
    origin: Position = @splat(.{}),
    axes: Basis = identity,

    pub const identity: Basis = .{ position(.{ 1, 0, 0 }), position(.{ 0, 1, 0 }), position(.{ 0, 0, 1 }) };

    pub fn axes64(self: *const Frame) [3]V3 {
        var out: [3]V3 = undefined;
        for (&out, self.axes) |*axis, v| axis.* = .{ @floatCast(v[0].hi), @floatCast(v[1].hi), @floatCast(v[2].hi) };
        return out;
    }
};

pub fn cross(a: Position, b: Position) Position {
    var result: Position = undefined;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        result[i] = a[j].product(b[k]).sub(a[k].product(b[j]));
    }
    return result;
}

pub fn normSquared(v: Vector) f128 {
    return v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
}

// Two Newton refinements reach binary128 precision from a binary64 seed
// without requiring a binary128 square root on WASM.
fn refinedRoot(squared: f128, seed: f128) f128 {
    const first = (seed + squared / seed) * 0.5;
    return (first + squared / first) * 0.5;
}

pub fn length(v: Vector) f128 {
    const m = @max(@abs(v[0]), @abs(v[1]), @abs(v[2]));
    if ((v[0] == 0 and v[1] == 0) or (v[2] == 0 and (v[0] == 0 or v[1] == 0))) return m;
    const squared = normSquared(v);
    if (squared >= std.math.floatMin(f64) and squared <= std.math.floatMax(f64))
        return refinedRoot(squared, @sqrt(@as(f64, @floatCast(squared))));
    // Only the seed needs a normal f64 squared length.
    const scaled = normSquared(.{ v[0] / m, v[1] / m, v[2] / m });
    return m * refinedRoot(scaled, @sqrt(@as(f64, @floatCast(scaled))));
}

// Retain the Newton correction both when normalizing a tangent and when
// subtracting a passed segment. Splitting a diagonal should not move a station.
fn correctedLength(direction: Position, magnitude: f128) Coordinate {
    var squared: Coordinate = .{};
    for (direction) |c| squared = squared.add(c.product(c));
    const residual = squared.sub((Coordinate{ .hi = magnitude }).mul(magnitude));
    return .{ .hi = magnitude, .lo = residual.hi / (2 * magnitude) };
}

pub fn unit(direction: Position) ?Position {
    const v = high(direction);
    const magnitude = length(v);
    if (!(magnitude > 0) or !std.math.isFinite(magnitude)) return null;
    if ((v[0] == 0 and v[1] == 0) or (v[2] == 0 and (v[0] == 0 or v[1] == 0)))
        return position(.{ std.math.sign(v[0]), std.math.sign(v[1]), std.math.sign(v[2]) });

    const norm = correctedLength(direction, magnitude);
    var out: Position = undefined;
    for (&out, direction) |*q, c| q.* = c.div(norm);
    return out;
}

pub fn translate(origin: Position, axes: Basis, offset: Position) Position {
    var p = origin;
    for (axes, offset) |axis, distance| {
        if (distance.hi == 0) continue;
        for (&p, axis) |*v, component| {
            if (component.hi != 0) v.* = v.add(distance.product(component));
        }
    }
    return p;
}

// Compact integer spellings such as "100." are already exact in f64.
pub fn exactInteger(value: anytype, token: []const u8) bool {
    return value == 0 or (@abs(value) < 0x1p53 and token[token.len - 1] == '.');
}

pub fn number(v: lazy.Value) ?f128 {
    return switch (v.kind) {
        .integer => @floatFromInt(v.integer),
        .real => if (!Decimal.validReal(v.text)) null else if (exactInteger(v.real, v.text)) v.real else std.fmt.parseFloat(f128, v.text) catch null,
        else => null,
    };
}

pub const Distance = struct {
    value: f128,
    token: []const u8 = "",
};

pub fn distanceMeasure(measure: lazy.Value) ?Distance {
    if (measure.kind != .typed or
        !(std.ascii.eqlIgnoreCase(measure.payload, "IFCLENGTHMEASURE") or
            std.ascii.eqlIgnoreCase(measure.payload, "IFCNONNEGATIVELENGTHMEASURE"))) return null;
    const v = lazy.scan(measure.inner) orelse return null;
    return .{ .value = number(v) orelse return null, .token = v.text };
}

/// Preserve the STEP decimals until after subtraction. At a survey
/// northing of 6,000,000 m, rounding the endpoints to f64 first can
/// shorten a 10.1 m segment by more than the station snap allowance.
pub const Point = struct {
    coords: [3]f128 = @splat(0),
    dimension: usize = 0,
    tokens: [3][]const u8 = @splat(""),

    pub fn read(list: lazy.Value) ?Point {
        if (list.kind != .list) return null;
        var result: Point = .{};
        var it = lazy.ElementIterator.init(list.inner);
        while (it.nextChecked() catch return null) |raw| {
            if (result.dimension == 3) return null;
            const v = lazy.scan(raw) orelse return null;
            result.coords[result.dimension] = number(v) orelse return null;
            result.tokens[result.dimension] = v.text;
            result.dimension += 1;
        }
        return if (result.dimension >= 2) result else null;
    }

    fn decimalDifference(a: *const Point, b: *const Point, i: usize) ?Decimal {
        const start = Decimal.parse(a.tokens[i]) orelse return null;
        const end = Decimal.parse(b.tokens[i]) orelse return null;
        return end.sub(start);
    }

    // Express all deltas in the same decimal units. The length is decimal
    // exactly when the sum of squares in those units is a perfect square.
    fn decimalLength(a: *const Point, b: *const Point) ?Decimal {
        if (a.dimension != b.dimension or a.tokens[0].len == 0 or b.tokens[0].len == 0) return null;
        var delta: [3]Decimal = @splat(.{});
        var exponent: i32 = std.math.maxInt(i32);
        var count: usize = 0;
        var axis: usize = 0;
        for (0..a.dimension) |i| {
            if (std.mem.eql(u8, a.tokens[i], b.tokens[i])) continue;
            delta[i] = a.decimalDifference(b, i) orelse return null;
            if (delta[i].coefficient == 0) continue;
            exponent = @min(exponent, delta[i].exponent);
            count += 1;
            axis = i;
        }
        if (count == 0) return null;
        if (count == 1) return .{
            .coefficient = std.math.cast(i128, @abs(delta[axis].coefficient)) orelse return null,
            .exponent = exponent,
        };
        // Three squares of signed 128-bit coefficients fit in u256.
        var sum: u256 = 0;
        for (delta) |v| {
            if (v.coefficient == 0) continue;
            const n: u256 = @abs(v.aligned(exponent) orelse return null);
            sum += n * n;
        }
        const root = std.math.sqrt(sum);
        if (@as(u256, root) * root != sum) return null;
        return .{ .coefficient = std.math.cast(i128, root) orelse return null, .exponent = exponent };
    }

    // Even equal binary128 endpoints can give a nonzero slope. Subtract
    // the STEP values before deciding whether a segment is axis-aligned.
    fn difference(a: *const Point, b: *const Point, i: usize) Coordinate {
        const start = a.coords[i];
        const end = b.coords[i];
        const first = a.tokens[i];
        const last = b.tokens[i];
        if (start == end and std.mem.eql(u8, first, last)) return .{};
        if (first.len != 0 and last.len != 0) {
            if (exactInteger(start, first) and exactInteger(end, last)) return .{ .hi = end - start };
            if (a.decimalDifference(b, i)) |d| return Coordinate.fromDecimal(d);
        }
        return Coordinate.fromStep(end, last).sub(Coordinate.fromStep(start, first));
    }

    // Past the station only a finite, nonzero squared length is required.
    // Bounding each endpoint by sqrt(max)/4 leaves room for three squared
    // differences. One component separated by more than the rounding error
    // suffices. Close or extreme endpoints still take the full STEP path.
    fn clearlyValidSpan(a: *const Point, b: *const Point) bool {
        const limit = @sqrt(std.math.floatMax(f64)) / 4;
        var distinct = false;
        for (a.coords, b.coords) |start, end| {
            const x: f64 = @floatCast(start);
            const y: f64 = @floatCast(end);
            if (!(@abs(x) < limit and @abs(y) < limit)) return false;
            const error_bound = @max(@abs(x), @abs(y)) * (4 * std.math.floatEps(f64));
            if (@abs(y - x) > @max(error_bound, @sqrt(std.math.floatMin(f64)))) distinct = true;
        }
        return distinct;
    }
};

pub const Station = struct {
    distance: Distance,
    // Keep the exact prefix until a non-decimal or oversized span intervenes.
    prefix: ?Decimal = .{},
    interval: ?Interval = null,
    refining: bool = false,
    remaining: Coordinate,
    slack: f128,
    frame: ?Frame = null,
    /// Length of the segment that supplied the frame. The remaining
    /// distance is still measured from this segment's start.
    segment_length: f128 = 0,

    pub fn init(distance: Distance) ?Station {
        if (!std.math.isFinite(@as(f64, @floatCast(distance.value))) or distance.value < 0) return null;
        return .{
            .distance = distance,
            .remaining = Coordinate.fromStep(distance.value, distance.token),
            .slack = endSlack(distance.value),
        };
    }

    fn endpoint(self: *const Station, a: *const Point, b: *const Point) ?Decimal {
        if (self.distance.token.len == 0) return null;
        const prefix = self.prefix orelse return null;
        var step = a.decimalLength(b) orelse return null;
        step.coefficient = -step.coefficient;
        return prefix.sub(step);
    }

    // When possible subtract the exact decimal prefix in one operation.
    // Otherwise retain the compensated differences of individual spans.
    fn localDistance(self: *const Station) Coordinate {
        const prefix = self.prefix orelse return self.remaining;
        if (prefix.coefficient == 0) return self.remaining;
        return Coordinate.fromStep(self.distance.value, self.distance.token).sub(Coordinate.fromDecimal(prefix));
    }

    fn decimalSnap(self: *const Station, end: Decimal) ?bool {
        const station = Decimal.parse(self.distance.token) orelse return null;
        var error_at_end = station.sub(end) orelse return null;
        if (error_at_end.coefficient == std.math.minInt(i128)) return null;
        if (error_at_end.coefficient < 0) error_at_end.coefficient = -error_at_end.coefficient;
        var allowance = if ((station.sub(Decimal.one) orelse return null).coefficient > 0) station else Decimal.one;
        allowance.exponent -= 11;
        return (error_at_end.sub(allowance) orelse return null).coefficient <= 0;
    }

    fn refine(self: *Station, a: *const Point, b: *const Point, needed: bool) error{Refine}!void {
        if (needed and !self.refining) {
            const interval = Interval.init(self.distance.token) orelse return;
            const passed = self.prefix == null or self.prefix.?.coefficient != 0;
            if (passed) self.* = Station.init(self.distance).?;
            self.interval = interval;
            self.refining = true;
            if (passed) return error.Refine;
        }
        if (self.interval) |*interval| {
            if (!interval.advance(a.tokens[0..a.dimension], b.tokens[0..b.dimension])) self.interval = null;
        }
    }

    fn withinSlack(self: *const Station, residual: Coordinate) bool {
        if (self.interval) |*interval| return interval.snaps();
        // Numeric geometry queries can lack the STEP source.
        // Compare |station - end| * 10^11 <= max(1, station) without
        // rounding the allowance or discarding either remainder.
        const station = Coordinate.fromStep(self.distance.value, self.distance.token);
        const one: Coordinate = .{ .hi = 1 };
        const limit = if (station.sub(one).hi > 0) station else one;
        const scaled = residual.mul(if (residual.hi < 0) -1e11 else 1e11);
        return scaled.sub(limit).hi <= 0;
    }

    /// Keep the incoming tangent at a bend. A two-point directrix defines
    /// a line which can extend past its second control point. Callers can
    /// continue past the station to validate the rest of the polyline.
    /// On Refine the station has reset. Replay the same vertices once,
    /// so only a boundary query needs integer roots for its whole prefix.
    pub fn advance(self: *Station, a: Point, b: Point, two_points: bool) error{ Unsupported, Refine }!void {
        if (self.frame != null and a.clearlyValidSpan(&b)) return;
        var direction: Position = undefined;
        var components: usize = 0;
        var axis: usize = 0;
        var squared: f128 = 0;
        for (&direction, 0..) |*component, i| {
            component.* = a.difference(&b, i);
            if (component.hi == 0) continue;
            components += 1;
            axis = i;
            squared += component.hi * component.hi;
        }
        // Keep the existing finite f64 length check.
        const seed: f128 = @sqrt(@as(f64, @floatCast(squared)));
        if (!(seed > 0) or !std.math.isFinite(seed)) return error.Unsupported;
        if (self.frame != null) return;
        // Axis-aligned segments have an exact span and need no wide divisions.
        const span = if (components == 1) @abs(direction[axis].hi) else refinedRoot(squared, seed);
        const d = self.remaining.hi;
        // Near either boundary, rounding even the station itself to f128
        // can change an inclusive comparison. The filter only selects the
        // arithmetic. The actual allowance remains 1e-11 * max(1, station).
        const near_end = @abs(d - span) <= 2 * self.slack;
        var snap = false;
        if (near_end or (!two_points and d > span)) {
            const end = self.endpoint(&a, &b);
            const exact = if (near_end and end != null) self.decimalSnap(end.?) else null;
            try self.refine(&a, &b, near_end and exact == null);
            const residual = if (end == null or (near_end and exact == null)) blk: {
                const step = if (components == 1) direction[axis].mul(std.math.sign(direction[axis].hi)) else correctedLength(direction, span);
                break :blk self.localDistance().sub(step);
            } else self.remaining.sub(.{ .hi = span }); // Estimate only while the exact prefix is available.
            snap = near_end and (exact orelse self.withinSlack(residual));
            if (!two_points and !snap and residual.hi > 0) {
                self.remaining = residual;
                self.prefix = end;
                return;
            }
        }
        if (!(span > vec.normalization_tolerance)) return error.Unsupported;
        const x = unit(direction) orelse return error.Unsupported;
        var p: Position = undefined;
        const start = if (snap) &b else &a;
        const along = if (snap) Coordinate{} else self.localDistance();
        for (0..3) |i| {
            p[i] = Coordinate.fromStep(start.coords[i], start.tokens[i]);
            if (!snap and x[i].hi != 0) p[i] = p[i].add(along.product(x[i]));
            if (!std.math.isFinite(@as(f64, @floatCast(p[i].hi)))) return error.Unsupported;
        }
        const left: Position = .{ x[1].mul(-1), x[0], .{} };
        // For a horizontal tangent, a quarter turn already gives unit Y.
        const axes: Basis = if (x[2].hi == 0) .{ x, left, Frame.identity[2] } else blk: {
            if (normSquared(high(left)) <= vec.normalization_tolerance * vec.normalization_tolerance) return error.Unsupported;
            const y = unit(left) orelse return error.Unsupported;
            break :blk .{ x, y, cross(x, y) };
        };
        self.segment_length = span;
        self.frame = .{ .origin = p, .axes = axes };
    }
};
