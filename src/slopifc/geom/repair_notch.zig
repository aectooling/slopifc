//! Opt-in STEP correction for a notch whose cutter starts just short of a side
//! of its host. The film it leaves is thicker than the declared precision, so a
//! boolean must keep it, but thinner than f32 resolves at the size of the host.
//! The cutter grows back to the side of the host. Its far end and everything
//! else stay. Only a cutter that already runs out of the host elsewhere
//! qualifies, because the film is then a loose flap. A pocket that is closed all
//! around keeps its cover, however thin. Every use of the cutter has to agree.
const std = @import("std");
const mapping = @import("mapping.zig");
const parser = @import("../parser/parser.zig");
const toleranceOf = @import("poly_csg.zig").toleranceOf;
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;
const V3 = [3]f64;

const max_depth = 256;
/// How many declared precisions a cutter may grow.
const reach = 10;

/// A rectangle swept along an axis of the frame it shares with its boolean.
const Bar = struct {
    lo: V3,
    hi: V3,
    /// The direction of the sweep.
    axis: usize,
    forward: bool,
    depth: f64,
    placement: u64,
    point: u64,

    fn read(file: *const IfcFile, item: EntityInstance) ?Bar {
        if (!item.isType("IFCEXTRUDEDAREASOLID") or item.args.len != 4) return null;
        const profile = file.refAt(item, 0) orelse return null;
        if (!profile.isType("IFCRECTANGLEPROFILEDEF")) return null;
        if (!std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse return null, ".AREA.")) return null;
        const x = (number(profile, 3) orelse return null) / 2;
        const y = (number(profile, 4) orelse return null) / 2;
        const depth = number(item, 3) orelse return null;
        if (!(x > 0 and y > 0 and depth > 0)) return null;
        const flat = if ((profile.valueAt(2) orelse return null) == .omitted) mapping.Mat4.identity() else blk: {
            const position = file.refAt(profile, 2) orelse return null;
            if (!position.isType("IFCAXIS2PLACEMENT2D")) return null;
            break :blk aligned(file, position.id) orelse return null;
        };
        const along = mapping.strictPlacementDirection(file, item, 2, 3, .{ 0, 0, 0 }) orelse return null;
        if (along[0] != 0 or along[1] != 0 or along[2] != 1) return null;
        const placement = file.refAt(item, 1) orelse return null;
        if (!placement.isType("IFCAXIS2PLACEMENT3D")) return null;
        const frame = aligned(file, placement.id) orelse return null;
        const a = frame.transformPoint(flat.transformPoint(.{ -x, -y, 0 }));
        var far = flat.transformPoint(.{ x, y, 0 });
        far[2] = depth;
        const b = frame.transformPoint(far);
        const direction = frame.transformVec(.{ 0, 0, 1 });
        const axis: usize = for (direction, 0..) |d, k| {
            if (d != 0) break k;
        } else return null;
        var bar: Bar = .{ .lo = undefined, .hi = undefined, .axis = axis, .forward = direction[axis] > 0, .depth = depth, .placement = placement.id, .point = placement.refIdAt(0) orelse return null };
        for (0..3) |k| {
            bar.lo[k] = @min(a[k], b[k]);
            bar.hi[k] = @max(a[k], b[k]);
        }
        return bar;
    }
};

fn number(item: EntityInstance, index: usize) ?f64 {
    const x = (item.valueAt(index) orelse return null).asReal() orelse return null;
    return if (std.math.isFinite(x)) x else null;
}

/// A placement whose axes are exactly axes of its parent.
fn aligned(file: *const IfcFile, id: u64) ?mapping.Mat4 {
    const frame = mapping.strictAxisPlacementTransform(file, id) orelse return null;
    for (0..3) |row| for (0..3) |column| {
        const x = @abs(frame.m[4 * row + column]);
        if (x != 0 and x != 1) return null;
    };
    return frame;
}

fn isDifference(item: EntityInstance) bool {
    if (!item.isType("IFCBOOLEANRESULT") and !item.isType("IFCBOOLEANCLIPPINGRESULT")) return false;
    return std.ascii.eqlIgnoreCase(item.enumAt(0) orelse return false, ".DIFFERENCE.");
}

/// The solid that a chain of differences cuts.
fn hostOf(file: *const IfcFile, root: EntityInstance) ?EntityInstance {
    var item = root;
    for (0..max_depth) |_| {
        if (!isDifference(item)) return item;
        item = file.refAt(item, 1) orelse return null;
    }
    return null;
}

/// The side of the host that the cutter should start from.
fn sideFor(file: *const IfcFile, host: Bar, cutter: Bar, unit: f64) ?f64 {
    const k = cutter.axis;
    // The ends of a host belong to the correction of its origin.
    if (k == host.axis) return null;
    var extent: f64 = 0;
    for (host.lo, host.hi) |lo, hi| extent = @max(extent, @abs(lo), @abs(hi));
    const tolerance = toleranceOf(file, extent);
    // No more than half the distance between neighbouring f32.
    const limit = @min(reach * tolerance, extent * 0x1p-25, 1e-7 / unit);
    const side = if (cutter.forward) host.lo[k] else host.hi[k];
    const gap = if (cutter.forward) cutter.lo[k] - side else side - cutter.hi[k];
    if (!(gap > tolerance and gap <= limit and cutter.depth > limit)) return null;
    var open = false;
    for (0..3) |other| {
        if (!(@min(cutter.hi[other], host.hi[other]) - @max(cutter.lo[other], host.lo[other]) > limit)) return null;
        if (other == k) continue;
        open = open or host.lo[other] - cutter.lo[other] > limit or cutter.hi[other] - host.hi[other] > limit;
    }
    return if (open) side else null;
}

const Use = struct { bar: Bar, side: ?f64, count: u32 = 0 };

/// Appends replacements for the origin and the depth of each cutter to grow.
/// They live in `allocator`, which should be an arena.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !void {
    const unit = @import("../units.zig").resolveLengthStrict(file) orelse return;
    if (!(unit > 0 and std.math.isFinite(unit))) return;
    var cutters: std.AutoArrayHashMapUnmanaged(u64, Use) = .empty;
    for ([_][]const u8{ "IFCBOOLEANRESULT", "IFCBOOLEANCLIPPINGRESULT" }) |kind| {
        var nodes = file.byType(kind);
        while (nodes.next()) |node| {
            if (!isDifference(node)) continue;
            const item = file.refAt(node, 2) orelse continue;
            const entry = try cutters.getOrPut(allocator, item.id);
            const use = entry.value_ptr;
            if (!entry.found_existing) {
                const bar = Bar.read(file, item) orelse {
                    _ = cutters.pop();
                    continue;
                };
                use.* = .{ .bar = bar, .side = null };
            }
            const host = if (hostOf(file, node)) |solid| Bar.read(file, solid) else null;
            const side = if (host) |bar| sideFor(file, bar, use.bar, unit) else null;
            if (use.count == 0) use.side = side else if (!std.meta.eql(use.side, side)) use.side = null;
            use.count += 1;
        }
    }
    for (cutters.keys(), cutters.values()) |id, use| {
        const side = use.side orelse continue;
        const bar = use.bar;
        // Anything else that refers to the cutter would change too.
        if (incoming[file.rowById(id).?] != use.count or incoming[file.rowById(bar.placement).?] != 1 or incoming[file.rowById(bar.point).?] != 1) continue;
        var origin = (file.cartesianPointAt(bar.point) orelse continue).c;
        const gap = @abs(side - origin[bar.axis]);
        if (!(gap > 0 and gap * unit <= 1e-7)) continue;
        origin[bar.axis] = side;
        var point: std.Io.Writer.Allocating = .init(allocator);
        try point.writer.print("#{d}=IFCCARTESIANPOINT((", .{bar.point});
        for (origin, 0..) |x, i| {
            if (i > 0) try point.writer.writeByte(',');
            try writeReal(&point.writer, x);
        }
        try point.writer.writeAll("));");
        const solid = file.byId(id).?;
        var sweep: std.Io.Writer.Allocating = .init(allocator);
        try sweep.writer.print("#{d}=IFCEXTRUDEDAREASOLID(#{d},#{d},#{d},", .{ id, solid.refIdAt(0).?, bar.placement, solid.refIdAt(2).? });
        try writeReal(&sweep.writer, bar.depth + gap);
        try sweep.writer.writeAll(");");
        try patches.append(allocator, .{ .id = bar.point, .replacement = point.written() });
        try patches.append(allocator, .{ .id = id, .replacement = sweep.written() });
    }
}

fn writeReal(w: *std.Io.Writer, x: f64) !void {
    var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    const real = try std.fmt.float.render(&buffer, x, .{ .mode = .decimal });
    // A STEP real needs a decimal point.
    try w.print("{s}{s}", .{ real, if (std.mem.indexOfScalar(u8, real, '.') == null) "." else "" });
}

const testing = std.testing;
const Model = @import("boolean_model.zig").Model;

/// The numbers of ISSUE_021: a plate along x, notched at its far end.
const Case = struct {
    precision: f64 = 1e-5,
    millimetres: bool = true,
    invalid_position: bool = false,
    top: f64 = 449.99992599898,
    depth: f64 = 370.01,
    /// The middle of the notch along the plate and across it.
    at: [2]f64 = .{ 5168, 20 },
    /// The depth of the plate that a second chain cuts with the same cutter.
    second: ?f64 = null,
    shared: enum { nothing, point, placement, solid } = .nothing,
    operator: @import("planar_boolean.zig").Op = .subtract,
};

const Built = struct { model: Model, wall: u32, point: u32, cutter: u32 };

fn beam(m: *Model, height: f64) !u32 {
    return m.sweep(try m.placement(.{ 5177.5, 0, 0 }, .{ -1, 0, 0 }, .{ 0, -1, 0 }), .{ 140, height }, .{ 0, 0, 1 }, 5177.5);
}

fn plate(case: Case) !Built {
    var m = try Model.init(testing.allocator);
    errdefer m.text.deinit();
    try m.declareLength(case.precision, if (case.millimetres) ".MILLI." else "$");
    const body = try beam(&m, 900);
    const point = try m.point(.{ case.at[0], case.at[1], case.top });
    const at = try m.add("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{ point, try m.direction(.{ 0, 0, -1 }), try m.direction(.{ 1, 0, 0 }) });
    const cutter = if (case.invalid_position) blk: {
        const position = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 0, 0, 5 })});
        const profile = try m.add("IFCRECTANGLEPROFILEDEF(.AREA.,$,#{d},20.,100.)", .{position});
        break :blk try m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#1,{d:.15})", .{ profile, at, case.depth });
    } else try m.sweep(at, .{ 20, 100 }, .{ 0, 0, 1 }, case.depth);
    // Some exporters cut with the same solid twice.
    const solid = try m.boolean(case.operator, try m.boolean(case.operator, body, cutter), cutter);
    if (case.second) |height| _ = try m.boolean(.subtract, try beam(&m, height), cutter);
    switch (case.shared) {
        .nothing => {},
        .point => _ = try m.add("IFCVERTEXPOINT(#{d})", .{point}),
        .placement => _ = try m.add("IFCLOCALPLACEMENT($,#{d})", .{at}),
        .solid => _ = try m.add("IFCSTYLEDITEM(#{d},(),$)", .{cutter}),
    }
    return .{ .wall = try m.wall(solid, &.{}), .point = point, .cutter = cutter, .model = m };
}

fn expectPatches(case: Case, expected: bool) !void {
    var built = try plate(case);
    defer built.model.text.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try built.model.parse();
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    try collect(&file, a, &patches, try @import("repair_patch.zig").references(&file, a, null));
    try testing.expectEqual(@as(usize, if (expected) 2 else 0), patches.items.len);
    if (!expected) return;
    try testing.expectEqual(built.point, patches.items[0].id);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "#{d}=IFCCARTESIANPOINT((5168.,20.,450.));", .{built.point}), patches.items[0].replacement);
    try testing.expectEqual(built.cutter, patches.items[1].id);
    // The far end stays where it was.
    const text = patches.items[1].replacement;
    const depth = try std.fmt.parseFloat(f64, text[std.mem.lastIndexOfScalar(u8, text, ',').? + 1 .. text.len - 2]);
    try testing.expectApproxEqAbs(case.top - case.depth, 450 - depth, 1e-12);
}

test "repair-notch grows a cutter to the side of its host" {
    try expectPatches(.{}, true);
    // Another plate that agrees.
    try expectPatches(.{ .second = 900 }, true);
}

test "repair-notch leaves a cutter alone without clear evidence" {
    try expectPatches(.{ .invalid_position = true, .top = 454.99992599898 }, false);
    // The same numbers in metres would exceed the 100 nm limit.
    try expectPatches(.{ .millimetres = false }, false);
    // A pocket that is closed all around may have a cover.
    try expectPatches(.{ .at = .{ 2500, 0 } }, false);
    // A cutter that only meets the end of the plate.
    try expectPatches(.{ .at = .{ 5167.5, 0 } }, false);
    // Beside the plate.
    try expectPatches(.{ .at = .{ 5200, 20 } }, false);
    // Repaired already, or within the declared precision.
    try expectPatches(.{ .top = 450 }, false);
    try expectPatches(.{ .top = 449.999995 }, false);
    // It runs out of the side already.
    try expectPatches(.{ .top = 450.00007 }, false);
    // Far beyond the declared precision, or what f32 can store.
    try expectPatches(.{ .top = 449.9998 }, false);
    try expectPatches(.{ .top = 449.999, .precision = 2e-4 }, false);
    // No deeper than the film.
    try expectPatches(.{ .depth = 5e-5 }, false);
    // Another host that disagrees.
    try expectPatches(.{ .second = 1000 }, false);
    for ([_]@FieldType(Case, "shared"){ .point, .placement, .solid }) |shared| try expectPatches(.{ .shared = shared }, false);
    try expectPatches(.{ .operator = .join }, false);
}

test "repair-notch removes only the film" {
    var before = try plate(.{});
    defer before.model.text.deinit();
    // These coordinates still hold the film. It is lost when an export scales
    // and places them.
    const film = try before.model.prepare(before.wall, .strict);
    // The records that the patches write.
    var after = try plate(.{ .top = 450, .depth = 370.01007400102 });
    defer after.model.text.deinit();
    // The notch covers 19.5 by 100 of the plate.
    const repaired = try after.model.expect(after.wall, 5177.5 * 140 * 900 - 19.5 * 100 * 370.01007400102);
    try testing.expect(repaired.triangles < film.triangles);
}
