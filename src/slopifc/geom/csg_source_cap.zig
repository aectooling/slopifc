//! Source material caps that must not be discarded by a coincidence shortcut.
//! Unknown/overlapping domains grant no proof and leave ordinary CSG unchanged.
const std = @import("std");
const mapping = @import("mapping.zig");
const frame = @import("source_frame.zig");
const bridge = @import("bridge_holes.zig");
const pure = @import("pure_mesh.zig");
const diagnostics = @import("diagnostics.zig");
const errors = @import("errors.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Point = [3]f64;
const Cap = struct { axis: usize, base: f64, low: frame.I, high: frame.I, end_high: bool };

fn cap(file: *const File, solid: Entity) ?Cap {
    if (!solid.isType("IFCEXTRUDEDAREASOLID")) return null;
    const profile = file.refAt(solid, 0) orelse return null;
    if (!std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse return null, ".AREA.")) return null;
    const basis = frame.placement(file, file.refAt(solid, 1) orelse return null) orelse return null;
    const sweep = frame.sweep(file, solid) orelse return null;
    if (sweep.nominal[0] != 0 or sweep.nominal[1] != 0) return null;
    const delta = basis.vector(sweep.possible) orelse return null;
    for (0..3) |axis| if (basis.nominal.m[4 * axis + 2] != 0) {
        const start = basis.values[axis][3];
        const end = frame.add(start, delta[axis]);
        if (!frame.finite(end)) return null;
        const forward = basis.nominal.m[4 * axis + 2] * sweep.nominal[2] > 0;
        const low = if (forward) start else end;
        const high = if (forward) end else start;
        if (low.high >= high.low) return null;
        return .{ .axis = axis, .base = basis.nominal.m[4 * axis + 3], .low = low, .high = high, .end_high = forward };
    };
    return null;
}

/// Flags follow the clipping planes: sweep end, then sweep base.
/// Source material evidence alone does not establish that clipping loses it.
pub fn protectedCaps(comptime max_depth: usize, a: std.mem.Allocator, file: *const File, first: Entity, second: Entity, quality: ?@import("curve_quality.zig").Resolved) ![2]bool {
    var solids: [max_depth + 2]Entity = undefined;
    solids[0] = first;
    solids[1] = second;
    var count: usize = 2;
    while (solids[0].isType("IFCBOOLEANRESULT") or solids[0].isType("IFCBOOLEANCLIPPINGRESULT")) {
        if (count == solids.len or !std.ascii.eqlIgnoreCase(solids[0].enumAt(0) orelse return .{ false, false }, ".DIFFERENCE.")) return .{ false, false };
        solids[count] = file.refAt(solids[0], 2) orelse return .{ false, false };
        solids[0] = file.refAt(solids[0], 1) orelse return .{ false, false };
        count += 1;
    }
    const host = cap(file, solids[0]) orelse return .{ false, false };
    const cutter = cap(file, second) orelse return .{ false, false };
    if (host.axis != cutter.axis) return .{ false, false };
    const top_gap = @import("render_rounding.zig").subtract(host.high, cutter.high);
    const bottom_gap = @import("render_rounding.zig").subtract(cutter.low, host.low);
    const top = cutter.high.low > host.low.high and top_gap.low > 0 and top_gap.high <= pure.coincidence_epsilon;
    const bottom = cutter.low.high < host.high.low and bottom_gap.low > 0 and bottom_gap.high <= pure.coincidence_epsilon;
    if (!top and !bottom) return .{ false, false };

    var loops: [max_depth + 2][]const Point = undefined;
    var used: usize = 0;
    defer for (loops[0..used]) |loop| a.free(loop);
    var total: usize = 0;
    for (solids[0..count]) |solid| {
        const planes = cap(file, solid) orelse return .{ false, false };
        if (planes.axis != host.axis) return .{ false, false };
        var issues: diagnostics.Issues = .{};
        const node = (mapping.mapExtrudedAreaSolidWithQuality(file, a, solid, &issues, quality) catch |err| {
            try errors.propagateResource(err);
            return .{ false, false };
        }) orelse return .{ false, false };
        if (node != .extrude) return .{ false, false };
        loops[used] = node.extrude.base_loop;
        used += 1;
        if (issues.incomplete()) return .{ false, false };
        for (node.extrude.base_loop) |p| {
            if (p[host.axis] != planes.base) return .{ false, false };
            for (p) |x| if (!std.math.isFinite(x)) return .{ false, false };
        }
        total = std.math.add(usize, total, node.extrude.base_loop.len) catch return .{ false, false };
        if ((std.math.mul(usize, total, total) catch return .{ false, false }) > bridge.max_work) return .{ false, false };
    }
    const points = try a.alloc([2]f64, total);
    defer a.free(points);
    var lengths: [max_depth + 1]usize = undefined;
    var offset: usize = 0;
    for (loops[0..used], 0..) |loop, i| {
        for (loop) |p| {
            points[offset] = .{ p[(host.axis + 1) % 3], p[(host.axis + 2) % 3] };
            offset += 1;
        }
        if (i != 0) lengths[i - 1] = loop.len;
    }
    bridge.validate(1e-10, a, points, loops[0].len, lengths[0 .. used - 1]) catch |err| {
        try errors.propagateResource(err);
        return .{ false, false };
    };
    return .{ if (cutter.end_high) top else bottom, if (cutter.end_high) bottom else top };
}
