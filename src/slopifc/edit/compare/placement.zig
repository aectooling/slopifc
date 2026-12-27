//! Compare v1 placement: the composed object placement of a product on one
//! pinned view, in model length units (C1a). Viewer rebasing and the
//! context's world coordinate system are excluded; re-parenting with the same
//! composed transform is placement-equivalent.
//!
//! Local 2D/3D and polyline-based linear placements can be mixed in one
//! chain. Grid and other placements are `unsupported`; a cycle is `cycle`.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const vec = @import("../../geom/vec.zig");
const polyline = @import("../../geom/polyline_station.zig");
const ev = @import("evidence.zig");
const linear = @import("linear_placement.zig");
const cutoff = @import("direction_cutoff.zig");

pub const Status = enum(u8) { ok, absent, unsupported, cycle, dangling };

/// Column-major basis (x, y, z axes) and origin.
pub const Transform = struct {
    axes: [3][3]f64 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    origin: [3]f64 = .{ 0, 0, 0 },
    // Retain the rounding error across memo hits and parent composition.
    // Reports and numeric callers continue to use the f64 origin.
    origin_low: [3]f64 = @splat(0),

    pub fn withOrigin(self: Transform, p: [3]f128) ?Transform {
        var out = self;
        for (p, 0..) |v, i| {
            out.origin[i] = @floatCast(v);
            if (!std.math.isFinite(out.origin[i])) return null;
            out.origin_low[i] = @floatCast(v - out.origin[i]);
        }
        return out;
    }

    fn coordinate(self: Transform, i: usize) f128 {
        return @as(f128, self.origin[i]) + self.origin_low[i];
    }

    fn preciseOrigin(self: Transform) [3]f128 {
        return .{ self.coordinate(0), self.coordinate(1), self.coordinate(2) };
    }

    pub fn compose(parent: Transform, local: Transform) Transform {
        var out: Transform = .{};
        for (0..3) |c| out.axes[c] = parent.apply(local.axes[c]);
        const moved = parent.apply(local.origin);
        for (0..3) |i| out.origin[i] = moved[i] + parent.origin[i];
        return out;
    }

    pub fn checkedCompose(parent: Transform, local: Transform) ?Transform {
        // A shared identity parent is common for storeys with many products.
        if (std.meta.eql(parent.origin, (Transform{}).origin) and std.meta.eql(parent.axes, (Transform{}).axes))
            return if (local.rigidBasis()) local else null;
        var out = parent;
        for (0..3) |c| out.axes[c] = parent.apply(local.axes[c]);
        if (!out.rigidBasis()) return null;
        if (std.meta.eql(local.origin, (Transform{}).origin)) return out;
        return out.withOrigin(polyline.translate(parent.preciseOrigin(), parent.axes, local.preciseOrigin()));
    }

    // Match geometry's rigidity tolerance, including after parent composition.
    fn rigidBasis(self: Transform) bool {
        for (self.axes, 0..) |axis, i| {
            if (!(@abs(vec.dot(axis, axis) - 1) <= 1e-9)) return false;
            for (self.axes[0..i]) |other| {
                if (!(@abs(vec.dot(axis, other)) <= 1e-9)) return false;
            }
        }
        return true;
    }

    fn apply(self: Transform, v: [3]f64) [3]f64 {
        var out: [3]f64 = .{ 0, 0, 0 };
        for (0..3) |c| {
            for (0..3) |i| out[i] += self.axes[c][i] * v[c];
        }
        return out;
    }
};

pub const Result = struct {
    status: Status,
    /// A memo hit must not bypass the chain depth limit.
    height: u16 = 0,
    transform: Transform = .{},
    /// The placement row that stopped the evaluation, for locators.
    at: u64 = 0,
};

pub const Placements = struct {
    allocator: std.mem.Allocator,
    borrow: *const pin.Borrow,
    table: *const ev.TypeTable,
    work: *ev.Work,
    length_scale: f64,
    resolver: @import("resolve.zig").Resolver = .{},
    memo: std.AutoHashMapUnmanaged(u32, Result) = .empty,
    active: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// During the base census, retain local transforms only on reuse.
    census_seen: ?*std.DynamicBitSetUnmanaged = null,
    visits: u64 = 0,

    pub fn deinit(self: *Placements) void {
        self.memo.deinit(self.allocator);
        self.active.deinit(self.allocator);
        self.* = undefined;
    }

    /// The product's composed placement.
    pub fn ofProduct(self: *Placements, row: pin.Row) !Result {
        const info = self.table.of(row.type_id);
        if (info.placement == ev.none16) return .{ .status = .absent };
        const raw = self.borrow.attribute(row, info.placement) orelse return .{ .status = .absent };
        const value = lazy.scan(raw) orelse return .{ .status = .unsupported, .at = row.id };
        if (value.kind == .omitted) return .{ .status = .absent };
        if (value.kind != .ref) return .{ .status = .unsupported, .at = row.id };
        return self.ofPlacement(value.ref, 0);
    }

    fn ofPlacement(self: *Placements, id: u64, depth: u32) anyerror!Result {
        const borrow = self.borrow;
        if (depth > 256) return .{ .status = .cycle, .at = id };
        const row = borrow.byId(id) orelse return .{ .status = .dangling, .at = id };
        if (self.active.contains(row.slot)) return .{ .status = .cycle, .at = id };
        if (self.memo.get(row.slot)) |hit| {
            if (depth + hit.height > 256) return .{ .status = .cycle, .at = id };
            return hit;
        }
        self.visits += 1;
        try self.work.charge(1, borrow);
        try self.active.put(self.allocator, row.slot, {});
        defer _ = self.active.remove(row.slot);
        var invalid: Result = .{ .status = .unsupported, .at = id };
        const local = self.relative(row) catch |err| switch (err) {
            error.Unsupported => return self.store(row.slot, invalid),
            else => return err,
        };
        var result: Result = .{ .status = .ok, .transform = local };
        const raw = borrow.attribute(row, 0) orelse return self.store(row.slot, invalid);
        const parent = lazy.scan(raw) orelse return self.store(row.slot, invalid);
        if (parent.kind == .ref) {
            // A cached failure traversed the same links as a successful
            // composition. Keep its original locator when propagating it.
            var up = try self.ofPlacement(parent.ref, depth + 1);
            up.height += 1;
            if (up.status != .ok) return self.store(row.slot, up);
            invalid.height = up.height;
            result.transform = up.transform.checkedCompose(local) orelse return self.store(row.slot, invalid);
            result.height = up.height;
        } else if (parent.kind != .omitted) return self.store(row.slot, invalid);
        for (result.transform.origin) |v| if (!std.math.isFinite(v * self.length_scale)) return self.store(row.slot, invalid);
        if (self.census_seen) |seen| {
            if (self.table.is(row.type_id, self.table.ids.local_placement) and !seen.isSet(row.slot)) {
                seen.set(row.slot);
                return result;
            }
        }
        return self.store(row.slot, result);
    }

    fn relative(self: *Placements, row: pin.Row) !Transform {
        if (self.table.is(row.type_id, self.table.ids.local_placement)) {
            var attrs = self.borrow.attributes(row);
            _ = attrs.next() orelse return error.Unsupported;
            const raw = attrs.next() orelse return error.Unsupported;
            if (attrs.next() != null) return error.Unsupported;
            return self.localAxis(raw) orelse error.Unsupported;
        }
        if (std.mem.eql(u8, self.table.typeName(row.type_id), "IFCLINEARPLACEMENT")) return linear.evaluate(self, row);
        return error.Unsupported;
    }

    fn store(self: *Placements, slot: u32, result: Result) !Result {
        if (result.status != .cycle) try self.memo.put(self.allocator, slot, result);
        return result;
    }

    fn localAxis(self: *Placements, raw: []const u8) ?Transform {
        const value = lazy.scan(raw) orelse return null;
        if (value.kind != .ref) return null;
        const row = self.resolver.row(self.borrow, value.ref) orelse return null;
        const three = self.table.is(row.type_id, self.table.ids.axis3d);
        if (!three and !self.table.is(row.type_id, self.table.ids.axis2d)) return null;
        const dim: usize = if (three) 3 else 2;
        var attrs = self.borrow.attributes(row);
        const point = lazy.scan(attrs.next() orelse return null) orelse return null;
        const origin = self.localVector(point, self.table.ids.cartesian_point, dim) orelse return null;
        const first = lazy.scan(attrs.next() orelse return null) orelse return null;
        const ref = if (three) lazy.scan(attrs.next() orelse return null) orelse return null else first;
        if (attrs.next() != null or (first.kind == .omitted) != (ref.kind == .omitted)) return null;
        var result: Transform = .{ .origin = origin.values };
        if (ref.kind != .omitted) {
            const x = self.localVector(ref, self.table.ids.direction, dim) orelse return null;
            const z = if (three) self.localVector(first, self.table.ids.direction, dim) orelse return null else null;
            result = placementFrame(origin.values, z, x) orelse return null;
        }
        for (origin.values, origin.text.?, 0..) |v, token, i| {
            if (polyline.exactInteger(v, token)) continue;
            const precise = std.fmt.parseFloat(f128, token) catch return null;
            result.origin_low[i] = @floatCast(precise - v);
        }
        return result;
    }

    fn localVector(self: *Placements, value: lazy.Value, expected: ?u16, dim: usize) ?Coordinates {
        if (value.kind != .ref) return null;
        const row = self.resolver.row(self.borrow, value.ref) orelse return null;
        if (!self.table.is(row.type_id, expected)) return null;
        var attrs = self.borrow.attributes(row);
        const vector = coordinateList(attrs.next() orelse return null) orelse return null;
        if (vector.dimension != dim or attrs.next() != null) return null;
        return vector;
    }
};

pub fn coordinatesFromRaw(raw: []const u8) ?[3]f64 {
    return (coordinateList(raw) orelse return null).values;
}

pub const Coordinates = struct {
    values: vec.Vec3,
    dimension: usize = 3,
    // Borrowed from the pin only for the duration of frame construction.
    text: ?[3][]const u8 = null,

    // Integer products and differences are exact in f64 here. A nonzero
    // cross has length >= 1, while |a||b| <= 3 * 2^38 < 10^12. Check the
    // spelling too: a non-integer STEP ratio can round to an integer.
    fn smallIntegers(self: Coordinates) bool {
        for (self.values, 0..) |v, i| {
            if (v == 0) continue;
            if (!(@abs(v) <= 0x1p19) or @trunc(v) != v) return false;
            if (self.text) |tokens| {
                const s = tokens[i];
                if (std.mem.indexOfAny(u8, s, ".eE")) |pos| {
                    if (s[pos] != '.' or !std.mem.allEqual(u8, s[pos + 1 ..], '0')) return false;
                }
            }
        }
        return true;
    }

    fn wide(self: Coordinates) ?[3]f128 {
        const tokens = self.text orelse return .{ self.values[0], self.values[1], self.values[2] };
        var out: [3]f128 = undefined;
        for (&out, tokens) |*v, token| v.* = std.fmt.parseFloat(f128, token) catch return null;
        return out;
    }
};

pub fn coordinateList(raw: []const u8) ?Coordinates {
    const list = lazy.scan(raw) orelse return null;
    if (list.kind != .list) return null;
    var out: [3]f64 = .{ 0, 0, 0 };
    var tokens: [3][]const u8 = @splat("0");
    var elements = lazy.ElementIterator.init(list.inner);
    var i: usize = 0;
    while (elements.nextChecked() catch return null) |element| : (i += 1) {
        if (i == 3) return null;
        const value = lazy.scan(element) orelse return null;
        tokens[i] = value.text;
        out[i] = switch (value.kind) {
            .real => value.real,
            .integer => @floatFromInt(value.integer),
            else => return null,
        };
    }
    if (i < 2) return null;
    return .{ .values = out, .dimension = i, .text = tokens };
}

/// Numeric callers (merge and authoring) have no STEP text to revisit.
pub fn axisTransform(origin: vec.Vec3, axis: vec.Vec3, direction: ?vec.Vec3) ?Transform {
    return placementFrame(origin, .{ .values = axis }, if (direction) |d| .{ .values = d } else null);
}

pub fn placementFrame(origin: vec.Vec3, axis: ?Coordinates, direction: ?Coordinates) ?Transform {
    const a = axis orelse Coordinates{ .values = .{ 0, 0, 1 }, .text = .{ "0", "0", "1" } };
    const b = direction orelse Coordinates{ .values = .{ 1, 0, 0 }, .text = .{ "1", "0", "0" } };
    // Even a well-separated pair can have a cancelling cross component.
    if (a.smallIntegers() and b.smallIntegers()) {
        const cross = vec.cross(a.values, b.values);
        if (vec.dot(cross, cross) != 0) return frame(origin, a.values, cross);
    }
    return preciseFrame(origin, a, b, direction == null);
}

fn normSquared(v: [3]f128) f128 {
    return v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
}

// Cancellation can lose twelve decimal places even for a valid pair.
// Widening already-rounded f64 ratios cannot recover those digits. The
// products and their squares fit in f128 for every finite STEP f64 input.
noinline fn preciseFrame(origin: vec.Vec3, axis: Coordinates, ref: Coordinates, omitted: bool) ?Transform {
    const a = axis.wide() orelse return null;
    const b = ref.wide() orelse return null;
    var cross: [3]f128 = .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
    // |a x b| / (|a| |b|) is the sine of the angle. Only an omitted
    // linear reference permits a fallback to local Y.
    const squared = normSquared(cross);
    const limit = 1e-24 * normSquared(a) * normSquared(b);
    // In f128 a cross component can lose ~12 decimal places at the
    // cutoff. Use the original decimals to decide close calls on either
    // side. The filter only selects the arithmetic, never the tolerance.
    const usable = if (axis.text != null and ref.text != null and limit > 0 and
        squared >= limit / 2 and squared <= limit * 2)
        cutoff.above(axis.text.?, ref.text.?) orelse return null
    else
        squared > limit;
    if (!usable) {
        if (!omitted) return null;
        cross = .{ -a[2], 0, a[0] };
    }
    return frame(origin, a, cross);
}

fn unit(v: anytype) ?vec.Vec3 {
    const m = @max(@abs(v[0]), @abs(v[1]), @abs(v[2]));
    if (!(m > 0) or !std.math.isFinite(m)) return null;
    return vec.normalize(.{ @floatCast(v[0] / m), @floatCast(v[1] / m), @floatCast(v[2] / m) });
}

fn frame(origin: vec.Vec3, axis: anytype, cross: @TypeOf(axis)) ?Transform {
    const z = unit(axis) orelse return null;
    const y = unit(cross) orelse return null;
    const result: Transform = .{ .origin = origin, .axes = .{ vec.cross(y, z), y, z } };
    return if (result.rigidBasis()) result else null;
}

pub const Delta = struct {
    /// Euclidean origin distance in metres.
    translation: f64,
    /// Largest displacement of a one-metre basis vector, in metres.
    basis: f64,
};

/// Placement difference after scaling both origins to metres.
pub fn delta(left: Transform, left_scale: f64, right: Transform, right_scale: f64) Delta {
    var t: f64 = 0;
    for (0..3) |i| {
        // Subtract like units before scaling. Nearby high parts subtract
        // exactly, but the low parts can decide a nanometre or 1 mm test.
        const d: f64 = if (left_scale == right_scale)
            ((left.origin[i] - right.origin[i]) + (left.origin_low[i] - right.origin_low[i])) * left_scale
        else
            @floatCast(left.coordinate(i) * left_scale - right.coordinate(i) * right_scale);
        t += d * d;
    }
    var basis: f64 = 0;
    for (0..3) |c| {
        var b: f64 = 0;
        for (0..3) |i| {
            const d = left.axes[c][i] - right.axes[c][i];
            b += d * d;
        }
        basis = @max(basis, @sqrt(b));
    }
    return .{ .translation = @sqrt(t), .basis = basis };
}
