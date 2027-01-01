//! Opt-in STEP correction for a swept host that misses the plane its cutters
//! start from. Some exporters leave noise in the origin of a plate, so a groove
//! that should run out of its end leaves a film there. When the film is thicker
//! than the declared precision, a boolean must keep it, and when f32 cannot
//! store it, the result is refused.
//! The cutters give the coordinate the host should have. Only the origin of the
//! host moves, by less than f32 resolves at its size, and only when every plane
//! of a cutter close to one of its ends asks for the same move.
//! `repair_notch.zig` has the opposite case, of a cutter that misses a side.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const toleranceOf = @import("poly_csg.zig").toleranceOf;
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;

const max_depth = 256;
const max_cutters = 1024;
/// How many declared precisions an origin may move.
const reach = 10;

/// An extrusion along a coordinate axis of the frame it shares with its boolean.
const Sweep = struct {
    placement: u64,
    point: u64,
    axis: usize,
    start: f64,
    end: f64,

    fn read(file: *const IfcFile, item: EntityInstance) ?Sweep {
        if (!item.isType("IFCEXTRUDEDAREASOLID") or item.args.len != 4) return null;
        const position = file.refAt(item, 1) orelse return null;
        if (!position.isType("IFCAXIS2PLACEMENT3D")) return null;
        const point = position.refIdAt(0) orelse return null;
        const origin = file.cartesianPointAt(point) orelse return null;
        if (origin.n != 3) return null;
        for (origin.c) |x| if (!std.math.isFinite(x)) return null;
        const along = principal(file.refAt(item, 2) orelse return null) orelse return null;
        if (along.axis != 2) return null;
        const axis = if (position.refIdAt(1)) |id| principal(file.byId(id) orelse return null) orelse return null else Principal{ .axis = 2, .sign = 1 };
        const depth = (item.valueAt(3) orelse return null).asReal() orelse return null;
        if (!std.math.isFinite(depth) or depth <= 0) return null;
        const start = origin.c[axis.axis];
        return .{ .placement = position.id, .point = point, .axis = axis.axis, .start = start, .end = start + axis.sign * along.sign * depth };
    }
};

const Principal = struct { axis: usize, sign: f64 };

/// A direction with a single component.
fn principal(direction: EntityInstance) ?Principal {
    if (!direction.isType("IFCDIRECTION")) return null;
    const ratios = direction.listAt(0) orelse return null;
    if (ratios.len != 3) return null;
    var found: ?Principal = null;
    for (ratios, 0..) |ratio, axis| {
        const x = ratio.value.asReal() orelse return null;
        if (!std.math.isFinite(x)) return null;
        if (x == 0) continue;
        if (found != null) return null;
        found = .{ .axis = axis, .sign = std.math.sign(x) };
    }
    return found;
}

fn isBoolean(item: EntityInstance) bool {
    return item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT");
}

/// The solid that a chain of differences cuts.
fn hostOf(file: *const IfcFile, root: EntityInstance) ?EntityInstance {
    var item = root;
    for (0..max_depth) |_| {
        if (!isBoolean(item)) return item;
        if (!std.ascii.eqlIgnoreCase(item.enumAt(0) orelse return null, ".DIFFERENCE.")) return null;
        item = file.refAt(item, 1) orelse return null;
    }
    return null;
}

/// What the planes of cutters say about the origin of a host.
const Evidence = struct {
    placement: u64,
    axis: usize,
    shift: f64,
    /// The coordinate where a cutter starts beside the host.
    target: ?f64 = null,
    blocked: bool = false,
};

const Plan = struct {
    file: *const IfcFile,
    allocator: std.mem.Allocator,
    /// By the origin of the host.
    hosts: std.AutoArrayHashMapUnmanaged(u64, Evidence) = .empty,

    fn compare(self: *Plan, host: Sweep, cutter: Sweep) !void {
        if (host.axis != cutter.axis) return;
        const extent = @max(@abs(host.start), @abs(host.end));
        const tolerance = toleranceOf(self.file, extent);
        // No more than half the distance between neighbouring f32.
        const limit = @min(reach * tolerance, extent * 0x1p-25);
        const rounding = extent * 0x1p-49;
        for ([_]f64{ host.start, host.end }, 0..) |plane, i| for ([_]f64{ cutter.start, cutter.end }, 0..) |other, j| {
            const shift = other - plane;
            if (!(@abs(shift) <= limit)) continue;
            const entry = try self.hosts.getOrPutValue(self.allocator, host.point, .{ .placement = host.placement, .axis = host.axis, .shift = shift });
            const seen = entry.value_ptr;
            // Planes that already meet would part.
            if (@abs(shift) <= tolerance or seen.placement != host.placement or seen.axis != host.axis or @abs(seen.shift - shift) > rounding) seen.blocked = true;
            const same_way = (host.end > host.start) == (cutter.end > cutter.start);
            if (i == 0 and j == 0 and same_way and seen.target == null) seen.target = other;
        };
    }

    fn visit(self: *Plan, node: EntityInstance) !void {
        const file = self.file;
        const host = Sweep.read(file, hostOf(file, node) orelse return) orelse return;
        // Whatever adds to the second operand cuts the host.
        var stack: [max_depth]u64 = undefined;
        var top: usize = 1;
        stack[0] = node.refIdAt(2) orelse return;
        for (0..max_cutters) |_| {
            if (top == 0) return;
            top -= 1;
            const item = file.byId(stack[top]) orelse continue;
            if (!isBoolean(item)) {
                if (Sweep.read(file, item)) |cutter| try self.compare(host, cutter);
                continue;
            }
            const operator = item.enumAt(0) orelse continue;
            const both = std.ascii.eqlIgnoreCase(operator, ".UNION.");
            if (!both and !std.ascii.eqlIgnoreCase(operator, ".DIFFERENCE.")) continue;
            for (1..if (both) 3 else 2) |index| {
                if (top == stack.len) return;
                stack[top] = item.refIdAt(index) orelse continue;
                top += 1;
            }
        }
    }
};

/// Appends a replacement for each origin to move. They live in `allocator`,
/// which should be an arena.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !void {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    var plan: Plan = .{ .file = file, .allocator = allocator };
    for ([_][]const u8{ "IFCBOOLEANRESULT", "IFCBOOLEANCLIPPINGRESULT" }) |kind| {
        var nodes = file.byType(kind);
        while (nodes.next()) |node| try plan.visit(node);
    }
    var wanted = false;
    for (plan.hosts.values()) |host| wanted = wanted or (!host.blocked and host.target != null);
    if (!wanted) return;

    // Anything else that refers to an origin would move too.
    const swept = try allocator.alloc(u32, file.instanceCount());
    @memset(swept, 0);
    var sweeps = file.byType("IFCEXTRUDEDAREASOLID");
    while (sweeps.next()) |sweep| {
        if (file.rowById(sweep.refIdAt(1) orelse continue)) |row| swept[row] += 1;
    }
    for (plan.hosts.keys(), plan.hosts.values()) |point, host| {
        const target = host.target orelse continue;
        if (host.blocked or incoming[file.rowById(point).?] != 1) continue;
        const placement = file.rowById(host.placement).?;
        if (incoming[placement] != swept[placement]) continue;
        var coordinates = file.cartesianPointAt(point).?.c;
        coordinates[host.axis] = target;
        var text: std.Io.Writer.Allocating = .init(allocator);
        try text.writer.print("#{d}=IFCCARTESIANPOINT((", .{point});
        for (coordinates, 0..) |x, i| {
            var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
            const real = try std.fmt.float.render(&buffer, x, .{ .mode = .decimal });
            // A STEP real needs a decimal point.
            try text.writer.print("{s}{s}{s}", .{ if (i == 0) "" else ",", real, if (std.mem.indexOfScalar(u8, real, '.') == null) "." else "" });
        }
        try text.writer.writeAll("));");
        try patches.append(allocator, .{ .id = point, .replacement = text.written() });
    }
}

const testing = std.testing;
const Model = @import("boolean_model.zig").Model;

const Case = struct {
    precision: f64 = 1e-5,
    origin: f64 = 10500.0000119356,
    /// Where a second cutter starts, if there is one.
    second: ?f64 = null,
    /// Something else uses the origin of the plate.
    shared: bool = false,
};

const Built = struct { model: Model, wall: u32, point: u32 };

/// A plate along x with a groove over its whole length.
fn plate(case: Case) !Built {
    var m = try Model.init(testing.allocator);
    errdefer m.text.deinit();
    try m.declare(case.precision);
    const back = try m.direction(.{ -1, 0, 0 });
    const down = try m.direction(.{ 0, -1, 0 });
    const point = try m.add("IFCCARTESIANPOINT(({d:.10},0.,0.))", .{case.origin});
    const host = try m.sweep(try m.add("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{ point, back, down }), .{ 250, 1500 }, .{ 0, 0, 1 }, 10500);
    var solid = try m.boolean(.subtract, host, try m.sweep(try m.placement(.{ 10500, 65, -744 }, .{ -1, 0, 0 }, .{ 0, 0, -1 }), .{ 12, 80 }, .{ 0, 0, 1 }, 10500));
    if (case.second) |x| solid = try m.boolean(.subtract, solid, try m.sweep(try m.placement(.{ x, 65, 744 }, .{ -1, 0, 0 }, .{ 0, 0, -1 }), .{ 12, 80 }, .{ 0, 0, 1 }, 1250));
    if (case.shared) _ = try m.add("IFCVERTEXPOINT(#{d})", .{point});
    return .{ .wall = try m.wall(solid, &.{}), .point = point, .model = m };
}

fn expectPatch(case: Case, expected: bool) !void {
    var built = try plate(case);
    defer built.model.text.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var file = try built.model.parse();
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    try collect(&file, arena.allocator(), &patches, try @import("repair_patch.zig").references(&file, arena.allocator(), null));
    try testing.expectEqual(@intFromBool(expected), patches.items.len);
    if (!expected) return;
    try testing.expectEqual(built.point, patches.items[0].id);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena.allocator(), "#{d}=IFCCARTESIANPOINT((10500.,0.,0.));", .{built.point}), patches.items[0].replacement);
}

test "repair-boolean moves a plate to the plane its cutters start from" {
    try expectPatch(.{}, true);
    try expectPatch(.{ .second = 10500 }, true);
    // A cutter that ends inside the plate says nothing about its origin.
    try expectPatch(.{ .second = 9000 }, true);
}

test "repair-boolean leaves a plate alone without clear evidence" {
    // Within the declared precision the evaluation takes care of it.
    try expectPatch(.{ .origin = 10500.000005 }, false);
    // Far beyond the declared precision, or what f32 can store.
    try expectPatch(.{ .origin = 10500.0002 }, false);
    try expectPatch(.{ .origin = 10500.001, .precision = 2e-4 }, false);
    // Cutters that disagree, or one that already meets the plate.
    try expectPatch(.{ .second = 10500.00005 }, false);
    try expectPatch(.{ .second = 10500.0000119356 }, false);
    try expectPatch(.{ .shared = true }, false);
}

test "repair-boolean turns a refused plate into a complete one" {
    const Detail = @import("diagnostics.zig").Detail;
    var before = try plate(.{});
    defer before.model.text.deinit();
    try testing.expectError(error.IncompleteGeometry, before.model.prepare(before.wall, .strict));
    const fallback = try before.model.prepare(before.wall, .best_effort);
    try testing.expectEqual(@as(?Detail, .precision_loss), fallback.detail);
    // The origin that the patch writes.
    var after = try plate(.{ .origin = 10500 });
    defer after.model.text.deinit();
    const volume = 10500.0 * (250 * 1500 - 12 * 80);
    const repaired = try after.model.expect(after.wall, volume);
    try testing.expectEqual(fallback.triangles, repaired.triangles);
}
