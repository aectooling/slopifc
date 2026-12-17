//! Compare v1 placement: the composed object placement of a product on one
//! pinned view, in model length units (C1a). Viewer rebasing and the
//! context's world coordinate system are excluded; re-parenting with the same
//! composed transform is placement-equivalent.
//!
//! Supported: `IfcLocalPlacement` chains of `IfcAxis2Placement3D` and
//! `IfcAxis2Placement2D`. Grid, linear and other placements are
//! `unsupported`; a cyclic chain is `cycle`.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");

pub const Status = enum(u8) { ok, absent, unsupported, cycle, dangling };

/// Column-major basis (x, y, z axes) and origin.
pub const Transform = struct {
    axes: [3][3]f64 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    origin: [3]f64 = .{ 0, 0, 0 },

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

pub const Result = struct {
    status: Status,
    transform: Transform = .{},
    /// The placement row that stopped the evaluation, for locators.
    at: u64 = 0,
};

pub const Placements = struct {
    evidence: *ev.Evidence,
    memo: std.AutoHashMapUnmanaged(u32, Result) = .empty,
    active: std.AutoHashMapUnmanaged(u32, void) = .empty,
    visits: u64 = 0,

    pub fn deinit(self: *Placements) void {
        self.memo.deinit(self.evidence.allocator);
        self.active.deinit(self.evidence.allocator);
        self.* = undefined;
    }

    /// The product's composed placement.
    pub fn ofProduct(self: *Placements, row: pin.Row) !Result {
        const info = self.evidence.table.of(row.type_id);
        if (info.placement == ev.none16) return .{ .status = .absent };
        const raw = self.evidence.borrow.attribute(row, info.placement) orelse return .{ .status = .absent };
        const value = lazy.scan(raw) orelse return .{ .status = .absent };
        if (value.kind == .omitted) return .{ .status = .absent };
        if (value.kind != .ref) return .{ .status = .unsupported, .at = row.id };
        return self.ofPlacement(value.ref, 0);
    }

    fn ofPlacement(self: *Placements, id: u64, depth: u32) anyerror!Result {
        const borrow = self.evidence.borrow;
        const table = self.evidence.table;
        const row = borrow.byId(id) orelse return .{ .status = .dangling, .at = id };
        if (self.memo.get(row.slot)) |hit| return hit;
        if (self.active.contains(row.slot) or depth > 256) return .{ .status = .cycle, .at = id };
        self.visits += 1;
        try self.evidence.work.charge(1, borrow);
        if (!table.is(row.type_id, table.ids.local_placement)) return .{ .status = .unsupported, .at = id };
        try self.active.put(self.evidence.allocator, row.slot, {});
        defer _ = self.active.remove(row.slot);
        var result: Result = .{ .status = .ok };
        const local = self.axisPlacement(row, 1) catch return self.store(row.slot, .{ .status = .unsupported, .at = id });
        result.transform = local;
        if (borrow.attribute(row, 0)) |raw| if (lazy.scan(raw)) |parent| if (parent.kind == .ref) {
            const up = try self.ofPlacement(parent.ref, depth + 1);
            if (up.status != .ok) return self.store(row.slot, up);
            result.transform = Transform.compose(up.transform, local);
        };
        return self.store(row.slot, result);
    }

    fn store(self: *Placements, slot: u32, result: Result) !Result {
        if (result.status != .cycle) try self.memo.put(self.evidence.allocator, slot, result);
        return result;
    }

    fn axisPlacement(self: *Placements, holder: pin.Row, index: u32) !Transform {
        const borrow = self.evidence.borrow;
        const table = self.evidence.table;
        const raw = borrow.attribute(holder, index) orelse return error.Unsupported;
        const value = lazy.scan(raw) orelse return error.Unsupported;
        if (value.kind != .ref) return error.Unsupported;
        const row = borrow.byId(value.ref) orelse return error.Unsupported;
        const three = table.is(row.type_id, table.ids.axis3d);
        if (!three and !table.is(row.type_id, table.ids.axis2d)) return error.Unsupported;
        const origin = try self.point(row, 0);
        var z: [3]f64 = .{ 0, 0, 1 };
        var x: [3]f64 = .{ 1, 0, 0 };
        if (three) {
            if (try self.direction(row, 1)) |axis| z = axis;
            if (try self.direction(row, 2)) |ref| x = ref;
        } else if (try self.direction(row, 1)) |ref| x = ref;
        return axisTransform(origin, z, x) orelse error.Unsupported;
    }

    fn point(self: *Placements, holder: pin.Row, index: u32) ![3]f64 {
        const borrow = self.evidence.borrow;
        const raw = borrow.attribute(holder, index) orelse return error.Unsupported;
        const value = lazy.scan(raw) orelse return error.Unsupported;
        if (value.kind != .ref) return error.Unsupported;
        const row = borrow.byId(value.ref) orelse return error.Unsupported;
        if (!self.evidence.table.is(row.type_id, self.evidence.table.ids.cartesian_point)) return error.Unsupported;
        return coordinates(borrow, row) orelse error.Unsupported;
    }

    fn direction(self: *Placements, holder: pin.Row, index: u32) !?[3]f64 {
        const borrow = self.evidence.borrow;
        const raw = borrow.attribute(holder, index) orelse return null;
        const value = lazy.scan(raw) orelse return null;
        if (value.kind == .omitted) return null;
        if (value.kind != .ref) return error.Unsupported;
        const row = borrow.byId(value.ref) orelse return error.Unsupported;
        if (!self.evidence.table.is(row.type_id, self.evidence.table.ids.direction)) return error.Unsupported;
        return coordinates(borrow, row) orelse error.Unsupported;
    }
};

fn coordinates(borrow: *const pin.Borrow, row: pin.Row) ?[3]f64 {
    return coordinatesFromRaw(borrow.attribute(row, 0) orelse return null);
}

pub fn coordinatesFromRaw(raw: []const u8) ?[3]f64 {
    const list = lazy.scan(raw) orelse return null;
    if (list.kind != .list) return null;
    var out: [3]f64 = .{ 0, 0, 0 };
    var elements = lazy.ElementIterator.init(list.inner);
    var i: usize = 0;
    while (elements.next()) |element| : (i += 1) {
        if (i == 3) return null;
        const value = lazy.scan(element) orelse return null;
        out[i] = switch (value.kind) {
            .real => value.real,
            .integer => @floatFromInt(value.integer),
            else => return null,
        };
    }
    if (i < 2) return null;
    return out;
}

pub fn axisTransform(origin: [3]f64, axis: [3]f64, direction: [3]f64) ?Transform {
    const z = normalize(axis) orelse return null;
    var x = direction;
    // Project RefDirection onto the plane normal to Axis.
    const d = dot(x, z);
    for (0..3) |i| x[i] -= d * z[i];
    x = normalize(x) orelse return null;
    return .{ .origin = origin, .axes = .{ x, cross(z, x), z } };
}

fn dot(x: [3]f64, y: [3]f64) f64 {
    return x[0] * y[0] + x[1] * y[1] + x[2] * y[2];
}
fn cross(x: [3]f64, y: [3]f64) [3]f64 {
    return .{ x[1] * y[2] - x[2] * y[1], x[2] * y[0] - x[0] * y[2], x[0] * y[1] - x[1] * y[0] };
}
fn normalize(v: [3]f64) ?[3]f64 {
    const n = @sqrt(dot(v, v));
    if (!(n > 1e-12) or !std.math.isFinite(n)) return null;
    return .{ v[0] / n, v[1] / n, v[2] / n };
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
        const d = left.origin[i] * left_scale - right.origin[i] * right_scale;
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
