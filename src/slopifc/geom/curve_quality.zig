//! Optional curve approximation quality, immutable for a preparation/cache lifetime.
const std = @import("std");
const units = @import("../units.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;

pub const Options = struct {
    /// Physical chord error used to choose curve samples. Downstream cleanup
    /// and float32 storage retain their existing limits; this is not a bound on
    /// the final mesh's distance from the analytic surface.
    chord_error_metres: f64,
    max_angle_radians: f64 = 0.1,
    max_segments: u32 = 4096,

    pub fn validate(self: Options) error{InvalidOptions}!void {
        if (!std.math.isFinite(self.chord_error_metres) or self.chord_error_metres <= 0 or
            !std.math.isFinite(self.max_angle_radians) or self.max_angle_radians <= 0 or
            self.max_angle_radians > std.math.pi or self.max_segments < 3)
            return error.InvalidOptions;
    }
};

pub const Error = error{ MalformedGeometry, GeometryTooLarge, OutOfMemory };

/// Chord counts shared by the sections of one loft, in sampling order. Every
/// section samples its n-th curve with the largest count any of them needs.
pub const Plan = struct {
    alloc: std.mem.Allocator,
    counts: std.ArrayListUnmanaged(usize) = .empty,
    next: usize = 0,
    /// A count grew after an earlier section had used it.
    grown: bool = false,

    fn take(self: *Plan, needed: usize) error{OutOfMemory}!usize {
        if (self.next == self.counts.items.len) try self.counts.append(self.alloc, needed);
        const count = &self.counts.items[self.next];
        self.next += 1;
        if (needed > count.*) {
            count.* = needed;
            self.grown = true;
        }
        return count.*;
    }
};

/// Local model-coordinate error, adjusted conservatively for composed mappings.
pub const Resolved = struct {
    chord_error: ?f64,
    max_angle: f64,
    max_segments: u32,
    /// Borrowed while the sections of a loft are sampled together.
    plan: ?*Plan = null,

    pub fn init(file: *const IfcFile, options: Options) error{ InvalidOptions, GeometryTooLarge }!Resolved {
        try options.validate();
        // Output conversion keeps the legacy unit policy. A malformed/ambiguous
        // model must not sample in one physical scale and emit in another.
        const scale: ?f64 = if (units.resolveLengthStrict(file)) |strict_scale|
            if (strict_scale == units.resolveLength(file).scale_to_metres) strict_scale else null
        else
            null;
        const tolerance: ?f64 = if (scale) |value| options.chord_error_metres / value else null;
        if (tolerance) |value| if (!std.math.isFinite(value) or value <= 0) return error.GeometryTooLarge;
        return .{
            .chord_error = tolerance,
            .max_angle = options.max_angle_radians,
            .max_segments = options.max_segments,
        };
    }

    pub fn withStretch(self: Resolved, stretch: f64) Error!Resolved {
        if (!std.math.isFinite(stretch) or stretch <= 0) return error.MalformedGeometry;
        var result = self;
        if (self.chord_error) |value| {
            const tolerance = value / stretch;
            if (!std.math.isFinite(tolerance) or tolerance <= 0) return error.GeometryTooLarge;
            result.chord_error = tolerance;
        }
        return result;
    }

    pub fn withTransform(self: Resolved, matrix: [16]f64) Error!Resolved {
        return self.withStretch(try stretchBound(matrix));
    }

    pub fn segments(self: Resolved, radius: f64, span: f64, minimum: u32) Error!usize {
        const tolerance = self.chord_error orelse return error.MalformedGeometry;
        if (!std.math.isFinite(radius) or radius <= 0 or !std.math.isFinite(span) or span <= 0)
            return error.MalformedGeometry;
        if (tolerance <= 0) return error.GeometryTooLarge;
        // 4 asin(sqrt(e / (2r))) avoids cancellation in acos(1 - e/r).
        const ratio = @min(tolerance / radius, 2.0);
        const chord_step = 4.0 * std.math.asin(@sqrt(ratio / 2.0));
        const step = @min(chord_step, self.max_angle);
        const needed = @max(@ceil(span / step), @as(f64, @floatFromInt(minimum)));
        if (!std.math.isFinite(needed) or needed > @as(f64, @floatFromInt(self.max_segments)))
            return error.GeometryTooLarge;
        const count: usize = @intFromFloat(needed);
        return if (self.plan) |plan| plan.take(count) else count;
    }
};

/// Conservative largest singular-value bound for the composed linear map.
/// Scaling before AᵀA avoids overflowing finite matrix coefficients. The
/// maximum absolute row sum of AᵀA bounds its largest eigenvalue.
pub fn stretchBound(matrix: [16]f64) Error!f64 {
    var largest: f64 = 0;
    for (0..3) |row| for (0..3) |column| {
        const value = matrix[4 * row + column];
        if (!std.math.isFinite(value)) return error.MalformedGeometry;
        largest = @max(largest, @abs(value));
    };
    if (largest == 0) return error.MalformedGeometry;
    var bound: f64 = 0;
    for (0..3) |row| {
        var sum: f64 = 0;
        for (0..3) |column| {
            var dot: f64 = 0;
            for (0..3) |k| dot += (matrix[4 * k + row] / largest) * (matrix[4 * k + column] / largest);
            sum += @abs(dot);
        }
        bound = @max(bound, sum);
    }
    const stretch = largest * @sqrt(bound);
    if (!std.math.isFinite(stretch) or stretch <= 0) return error.GeometryTooLarge;
    return stretch;
}

/// Reject impossible point-storage sizes before loops, additions, or allocation.
pub fn checkPointCount(count: usize, comptime Point: type) Error!void {
    if (count > std.math.maxInt(usize) / @sizeOf(Point) or count > std.math.maxInt(u32))
        return error.GeometryTooLarge;
}
