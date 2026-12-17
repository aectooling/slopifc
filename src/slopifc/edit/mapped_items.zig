//! One representation map and a column of individual 3D transformations.
const std = @import("std");
const c = @import("construct.zig");
const edit = c.edit;

pub const Columns = struct {
    body_context: u64,
    /// Source shape items in a common representation type. The source
    /// coordinate system has an identity mapping origin.
    items: []const u64,
    transforms: c.FrameColumns,
    /// Positive uniform scales. Empty means unit scale for every row.
    scales: []const f64 = &.{},
    /// Reverse the frame's Y axis for mirrored instances. Empty means no
    /// mirrors. Supply explicit X and Z axes when this column is present.
    scales_xyz: []const [3]f64 = &.{},
    mirrored: []const bool = &.{},
};

/// Stage the shared map and one mapped item per transform. Returns the map ID.
pub fn addMappedItems(o: *edit.EditOverlay, base: edit.Base, input: Columns, ids: []u64, metrics: *c.Metrics, clock: c.Clock) !u64 {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    metrics.* = .{};
    const checks = c.now(clock);
    const count = input.transforms.positions.len;
    if (!base.schemaBound()) return error.AuthoringRequiresSchema;
    if (count == 0 or count > std.math.maxInt(u32)) return c.fail(o, error.InvalidMappedItemColumns, .{ .column = "transforms.positions" });
    if (ids.len != count) return c.fail(o, error.InvalidMappedItemColumns, .{ .column = "ids" });
    if (input.items.len > std.math.maxInt(u32)) return c.fail(o, error.InvalidMappedItemColumns, .{ .column = "items" });
    if (input.scales.len != 0 and input.scales.len != count) return c.fail(o, error.InvalidMappedItemColumns, .{ .column = "scales" });
    if (input.mirrored.len != 0 and (input.mirrored.len != count or input.transforms.axes.len == 0))
        return c.fail(o, error.InvalidMappedItemColumns, .{ .column = "mirrored" });
    try input.transforms.validate(o, count, "transforms");
    for (input.scales, 0..) |scale, i| {
        if (!std.math.isFinite(scale)) return c.fail(o, error.NonFiniteReal, .{ .row = @intCast(i), .column = "scales" });
        if (scale <= 0) return c.fail(o, error.InvalidMappingScale, .{ .row = @intCast(i), .column = "scales" });
    }
    if (input.scales_xyz.len != 0 and (input.scales_xyz.len != count or input.scales.len != 0))
        return error.InvalidMappedItemColumns;
    for (input.scales_xyz) |row| {
        try c.finite(&row);
        for (row) |scale| if (scale <= 0) return error.InvalidMappingScale;
    }
    try c.bodyContext(o, base, input.body_context);
    var item_check: c.ItemCheck = .{};
    defer item_check.deinit(o.allocator);
    const kind = item_check.shapeKind(o, base, input.items) catch |err| return c.fail(o, err, .{ .column = "items" });
    metrics.checks_ms = c.now(clock) - checks;

    const interning = c.now(clock);
    var plan = try c.Plan.init(o, base);
    defer plan.deinit();
    const origin = try plan.axis3(try plan.point(.{ 0, 0, 0 }), 0, 0);
    const frames = input.transforms;
    const has_axes = frames.axes.len != 0;
    // Rotation around a common axis only needs one Z direction. Keep varying
    // directions in homogeneous record runs without per-instance intern keys.
    var common_z: u64 = 0;
    if (has_axes) common: {
        for (frames.axes[1..]) |axis| if (!std.mem.eql(f64, &axis, &frames.axes[0])) break :common;
        common_z = try plan.direction(try c.unit(frames.axes[0]));
    }
    metrics.interning_ms = c.now(clock) - interning;

    defer c.endGrowth();
    const per_row: u64 = if (!has_axes) 3 else if (common_z != 0) 5 else 6;
    var out = try plan.encode(2 + @as(u64, count) * per_row, @as(u64, input.items.len) * c.ref_bound, metrics, clock);
    const shape = try out.shape(input.body_context, kind, input.items);
    const map = out.id();
    var representation = try out.begin(.IFCREPRESENTATIONMAP, 0);
    representation.ref(origin);
    representation.put(",");
    representation.ref(shape);
    out.finish(&representation);

    const first_point = out.id();
    for (frames.positions) |position| _ = try out.point(position);
    const first_x = out.id();
    for (frames.ref_directions) |x| _ = try out.direction(try c.unit(x));
    const first_y = out.id();
    for (frames.axes, frames.ref_directions, 0..) |z, x, i| {
        const y = try c.unit(c.cross(try c.unit(z), try c.unit(x)));
        const mirror = input.mirrored.len != 0 and input.mirrored[i];
        _ = try out.direction(if (mirror) .{ -y[0], -y[1], -y[2] } else y);
    }
    const first_z = out.id();
    if (common_z == 0) for (frames.axes) |z| {
        _ = try out.direction(try c.unit(z));
    };
    const first_target = out.id();
    for (0..count) |i| {
        const xyz = if (input.scales_xyz.len != 0) input.scales_xyz[i] else [3]f64{ 1, 1, 1 };
        const anisotropic = xyz[0] != xyz[1] or xyz[0] != xyz[2];
        var transform = try out.begin(if (anisotropic) .IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM else .IFCCARTESIANTRANSFORMATIONOPERATOR3D, 0);
        transform.optionalRef(if (has_axes) first_x + i else 0);
        transform.put(",");
        transform.optionalRef(if (has_axes) first_y + i else 0);
        transform.put(",");
        transform.ref(first_point + i);
        transform.put(",");
        if (input.scales.len != 0) transform.number(input.scales[i]) else if (input.scales_xyz.len != 0) transform.number(xyz[0]) else transform.put("$");
        transform.put(",");
        transform.optionalRef(if (common_z != 0) common_z else if (has_axes) first_z + i else 0);
        if (anisotropic) {
            transform.put(",");
            transform.number(xyz[1]);
            transform.put(",");
            transform.number(xyz[2]);
        }
        out.finish(&transform);
    }
    for (ids, 0..) |*id, i| {
        id.* = out.id();
        var mapped = try out.begin(.IFCMAPPEDITEM, 0);
        mapped.ref(map);
        mapped.put(",");
        mapped.ref(first_target + i);
        out.finish(&mapped);
    }
    out.done();
    return map;
}
