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
const Decimal = @import("../../parser/step_decimal.zig");
const vec = @import("../../geom/vec.zig");
const polyline = @import("../../geom/polyline_station.zig");
const Frame = polyline.Frame;
const Vector = polyline.Vector;
const Position = polyline.Position;
const ev = @import("evidence.zig");
const linear = @import("linear_placement.zig");
const cutoff = @import("direction_cutoff.zig");

pub const Status = enum(u8) { ok, absent, unsupported, cycle, dangling };

/// Column-major basis (x, y, z axes) and origin.
pub const Transform = struct {
    axes: [3][3]f64 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    origin: [3]f64 = .{ 0, 0, 0 },

    fn fromFrame(f: Frame) Transform {
        var out: Transform = .{ .axes = f.axes64() };
        for (f.origin, 0..) |v, i| out.origin[i] = @floatCast(v.hi);
        return out;
    }

    fn toFrame(self: Transform) Frame {
        var out: Frame = .{ .origin = polyline.position(widen(self.origin)) };
        for (&out.axes, self.axes) |*axis, v| axis.* = widen(v);
        return out;
    }

    pub fn compose(parent: Transform, local: Transform) Transform {
        var out: Transform = .{};
        for (0..3) |c| out.axes[c] = parent.apply(local.axes[c]);
        const moved = parent.apply(local.origin);
        for (0..3) |i| out.origin[i] = moved[i] + parent.origin[i];
        return out;
    }

    fn apply(self: Transform, v: [3]f64) [3]f64 {
        var out: [3]f64 = .{ 0, 0, 0 };
        for (0..3) |c| {
            for (0..3) |i| out[i] += self.axes[c][i] * v[c];
        }
        return out;
    }
};

// Check the same rigidity tolerance as geometry, without rounding the axes
// that will be used for a child's translation.
fn rigidBasis(f: Frame) bool {
    const axes = f.axes64();
    for (axes, 0..) |axis, i| {
        if (!(@abs(vec.dot(axis, axis) - 1) <= 1e-9)) return false;
        for (axes[0..i]) |other| {
            if (!(@abs(vec.dot(axis, other)) <= 1e-9)) return false;
        }
    }
    return true;
}

pub fn checkedCompose(parent: Frame, local: Frame) ?Frame {
    // A shared identity parent is common for storeys with many products.
    if (std.meta.eql(parent.axes, Frame.identity)) {
        if (std.meta.eql(parent.origin, (Frame{}).origin)) return local;
        var out = local;
        for (&out.origin, parent.origin) |*v, shift| v.* = v.add(shift);
        return out;
    }
    var out = parent;
    const rotated = !std.meta.eql(local.axes, Frame.identity);
    if (rotated) {
        for (&out.axes, local.axes) |*axis, v| axis.* = polyline.rotate(parent.axes, v);
    }
    if (!rigidBasis(out)) return null;
    // Products of rounded rotations accumulate a scale error. Remove it
    // before caching the parent, retaining even tiny angular components.
    if (rotated) {
        for (&out.axes) |*axis| axis.* = polyline.unit(axis.*) orelse return null;
    }
    out.origin = polyline.translate(parent.origin, parent.axes, local.origin);
    return out;
}

pub const Result = struct {
    status: Status,
    /// A memo hit must not bypass the chain depth limit.
    height: u16 = 0,
    transform: Frame = .{},
    /// The placement row that stopped the evaluation, for locators.
    at: u64 = 0,

    /// Only narrow a product's composed frame when formatting its report.
    pub fn reported(self: *const Result) Transform {
        return Transform.fromFrame(self.transform);
    }
};

const Pending = struct { row: pin.Row, local: Frame };

pub const Placements = struct {
    allocator: std.mem.Allocator,
    borrow: *const pin.Borrow,
    table: *const ev.TypeTable,
    work: *ev.Work,
    length_scale: f64,
    resolver: @import("resolve.zig").Resolver = .{},
    memo: std.AutoHashMapUnmanaged(u32, Result) = .empty,
    // Insertion order doubles as the path back down from the parent.
    active: std.AutoArrayHashMapUnmanaged(u32, Pending) = .empty,
    // Repeated products can share an axis placement. Keep one basis per
    // pin, after resolving and charging all of the referenced records.
    last_basis: ?struct { slot: u32, axes: polyline.Basis } = null,
    /// During the base census, retain local transforms only on reuse.
    census_seen: ?*std.DynamicBitSetUnmanaged = null,
    visits: u64 = 0,

    pub fn deinit(self: *Placements) void {
        self.memo.deinit(self.allocator);
        self.active.deinit(self.allocator);
        self.* = undefined;
    }

    /// The product's composed placement.
    pub inline fn ofProduct(self: *Placements, row: pin.Row) !Result {
        const info = self.table.of(row.type_id);
        if (info.placement == ev.none16) return .{ .status = .absent };
        const raw = self.borrow.attribute(row, info.placement) orelse return .{ .status = .absent };
        const value = lazy.scan(raw) orelse return .{ .status = .unsupported, .at = row.id };
        if (value.kind == .omitted) return .{ .status = .absent };
        if (value.kind != .ref) return .{ .status = .unsupported, .at = row.id };
        return self.ofPlacement(value.ref);
    }

    fn ofPlacement(self: *Placements, id: u64) !Result {
        // Keep at most 257 pending frames off the WASM call stack. A depth
        // failure is specific to this traversal and must never be cached.
        defer if (self.active.count() != 0) self.active.clearRetainingCapacity();
        var result = try self.ascend(id);
        if (result.status == .cycle) return result;
        while (self.active.pop()) |entry| {
            const row = entry.value.row;
            // Propagated failures use the original locator and count the
            // same parent links as successful compositions.
            result.height += 1;
            if (result.status != .ok) {
                result = try self.store(row.slot, result);
                continue;
            }
            const composed = checkedCompose(result.transform, entry.value.local) orelse {
                result = try self.store(row.slot, .{ .status = .unsupported, .height = result.height, .at = row.id });
                continue;
            };
            result = try self.finish(row, composed, result.height);
        }
        return result;
    }

    fn ascend(self: *Placements, start: u64) !Result {
        const borrow = self.borrow;
        var id = start;
        while (true) {
            const depth = self.active.count();
            if (depth > 256) return .{ .status = .cycle, .at = id };
            const row = borrow.byId(id) orelse return .{ .status = .dangling, .at = id };
            if (self.active.contains(row.slot)) return .{ .status = .cycle, .at = id };
            if (self.memo.get(row.slot)) |hit| {
                if (depth + hit.height > 256) return .{ .status = .cycle, .at = id };
                return hit;
            }
            self.visits += 1;
            try self.work.charge(1, borrow);
            const invalid: Result = .{ .status = .unsupported, .at = id };
            const local = self.relative(row) catch |err| switch (err) {
                error.Unsupported => return self.store(row.slot, invalid),
                else => return err,
            };
            const raw = borrow.attribute(row, 0) orelse return self.store(row.slot, invalid);
            const parent = lazy.scan(raw) orelse return self.store(row.slot, invalid);
            if (parent.kind == .omitted) return self.finish(row, local, 0);
            if (parent.kind != .ref) return self.store(row.slot, invalid);
            try self.active.put(self.allocator, row.slot, .{ .row = row, .local = local });
            id = parent.ref;
        }
    }

    fn finish(self: *Placements, row: pin.Row, transform: Frame, height: u16) !Result {
        for (transform.origin) |v| {
            if (!std.math.isFinite(@as(f64, @floatCast(v.hi)) * self.length_scale))
                return self.store(row.slot, .{ .status = .unsupported, .at = row.id, .height = height });
        }
        const result: Result = .{ .status = .ok, .transform = transform, .height = height };
        if (self.census_seen) |seen| {
            if (self.table.is(row.type_id, self.table.ids.local_placement) and !seen.isSet(row.slot)) {
                seen.set(row.slot);
                return result;
            }
        }
        return self.store(row.slot, result);
    }

    fn relative(self: *Placements, row: pin.Row) !Frame {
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

    fn localAxis(self: *Placements, raw: []const u8) ?Frame {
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
        var p = polyline.position(widen(origin.values));
        if (origin.text) |tokens| {
            for (&p, tokens) |*v, token| v.* = polyline.Coordinate.fromStep(v.hi, token);
        }
        if (ref.kind == .omitted) return .{ .origin = p };
        const x = self.localVector(ref, self.table.ids.direction, dim) orelse return null;
        const z = if (three) self.localVector(first, self.table.ids.direction, dim) orelse return null else null;
        return self.oriented(row, p, z, x);
    }

    pub fn oriented(self: *Placements, row: pin.Row, origin: Position, axis: ?Coordinates, ref: ?Coordinates) ?Frame {
        if (self.last_basis) |*last| {
            if (last.slot == row.slot) return .{ .origin = origin, .axes = last.axes };
        }
        const result = placementFrame(origin, axis, ref) orelse return null;
        self.last_basis = .{ .slot = row.slot, .axes = result.axes };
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
        for (&out, tokens, self.values) |*v, token, value|
            v.* = if (polyline.exactInteger(value, token)) value else std.fmt.parseFloat(f128, token) catch return null;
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
            .real => if (Decimal.validReal(value.text)) value.real else return null,
            .integer => @floatFromInt(value.integer),
            else => return null,
        };
    }
    if (i < 2) return null;
    return .{ .values = out, .dimension = i, .text = tokens };
}

/// Numeric callers (merge and authoring) have no STEP text to revisit.
pub fn axisTransform(origin: vec.Vec3, axis: vec.Vec3, direction: ?vec.Vec3) ?Transform {
    const result = placementFrame(polyline.position(widen(origin)), .{ .values = axis }, if (direction) |d| .{ .values = d } else null) orelse return null;
    return Transform.fromFrame(result);
}

fn widen(v: vec.Vec3) Vector {
    return .{ v[0], v[1], v[2] };
}

fn placementFrame(origin: Position, axis: ?Coordinates, direction: ?Coordinates) ?Frame {
    const a = axis orelse Coordinates{ .values = .{ 0, 0, 1 }, .text = .{ "0", "0", "1" } };
    const b = direction orelse Coordinates{ .values = .{ 1, 0, 0 }, .text = .{ "1", "0", "0" } };
    // Even a well-separated pair can have a cancelling cross component.
    if (a.smallIntegers() and b.smallIntegers()) {
        const cross = vec.cross(a.values, b.values);
        if (vec.dot(cross, cross) != 0) {
            if (a.values[0] == 0 and a.values[1] == 0 and a.values[2] > 0 and cross[0] == 0 and cross[1] > 0)
                return .{ .origin = origin };
            return frame(origin, widen(a.values), widen(cross));
        }
    }
    return preciseFrame(origin, a, b, direction == null);
}

// Cancellation can lose twelve decimal places even for a valid pair.
// Widening already-rounded f64 ratios cannot recover those digits. The
// products and their squares fit in f128 for every finite STEP f64 input.
noinline fn preciseFrame(origin: Position, axis: Coordinates, ref: Coordinates, omitted: bool) ?Frame {
    const a = axis.wide() orelse return null;
    const b = ref.wide() orelse return null;
    var cross = polyline.cross(a, b);
    // |a x b| / (|a| |b|) is the sine of the angle. Only an omitted
    // linear reference permits a fallback to local Y.
    const squared = polyline.normSquared(cross);
    const limit = 1e-24 * polyline.normSquared(a) * polyline.normSquared(b);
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
    } else if (axis.text != null and ref.text != null) {
        // Even away from the cutoff, two same-sign products can cancel
        // exactly in STEP but leave a spurious component in binary128.
        for (0..3) |i| {
            const j = (i + 1) % 3;
            const k = (i + 2) % 3;
            if ((a[j] * b[k]) * (a[k] * b[j]) <= 0) continue;
            cross[i] = cutoff.crossComponent(axis.text.?, ref.text.?, j, k, cross[i]) orelse return null;
        }
    }
    return frame(origin, a, cross);
}

fn frame(origin: Position, axis: Vector, cross: Vector) ?Frame {
    const z = polyline.unit(axis) orelse return null;
    const y = polyline.unit(cross) orelse return null;
    const result: Frame = .{ .origin = origin, .axes = .{ polyline.cross(y, z), y, z } };
    return if (rigidBasis(result)) result else null;
}

pub const Delta = struct {
    /// Euclidean origin distance in metres.
    translation: f64,
    /// Largest displacement of a one-metre basis vector, in metres.
    basis: f64,
};

fn distance(a: Vector, b: Vector) f128 {
    return polyline.length(.{ a[0] - b[0], a[1] - b[1], a[2] - b[2] });
}

fn originDistance(left: *const Frame, left_scale: f128, right: *const Frame, right_scale: f128) f128 {
    var displacement: Vector = undefined;
    if (left_scale == right_scale) {
        if (std.meta.eql(left.origin, right.origin)) return 0;
        for (&displacement, left.origin, right.origin) |*d, a, b| d.* = a.sub(b).hi;
        return polyline.length(displacement) * left_scale;
    }
    for (&displacement, left.origin, right.origin) |*d, a, b| d.* = a.mul(left_scale).sub(b.mul(right_scale)).hi;
    return polyline.length(displacement);
}

/// A near-equal pair of rounded axes can lose the rotation that decides
/// the comparison. Keep the cached precision through both distances.
pub fn frameDelta(left: *const Frame, left_scale: f128, right: *const Frame, right_scale: f128) Delta {
    var basis: f128 = 0;
    for (left.axes, right.axes) |a, b| {
        if (!std.meta.eql(a, b)) basis = @max(basis, distance(a, b));
    }
    return .{ .translation = @floatCast(originDistance(left, left_scale, right, right_scale)), .basis = @floatCast(basis) };
}

/// Numeric transforms used by merge have no cached STEP frame.
pub fn delta(left: Transform, left_scale: f128, right: Transform, right_scale: f128) Delta {
    return frameDelta(&left.toFrame(), left_scale, &right.toFrame(), right_scale);
}
