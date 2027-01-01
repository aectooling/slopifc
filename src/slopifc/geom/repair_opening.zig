//! Opt-in STEP correction for a rectangular opening that misses the end of its
//! host. Some exporters leave noise in the placement of an opening, so a cut
//! that should run out of a wall leaves a film there. When the film is thicker
//! than the declared precision, the cut must keep it, and when f32 cannot store
//! it, the result is refused.
//! The face of the host gives the coordinate the opening should have. Only the
//! origin of the opening's own placement moves, together with whatever fills
//! the opening, by less than f32 resolves there, and only when every face close
//! to it agrees.
const std = @import("std");
const mapping = @import("mapping.zig");
const parser = @import("../parser/parser.zig");
const units = @import("../units.zig");
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;
const Mat4 = mapping.Mat4;
const V3 = [3]f64;

/// How many declared precisions an opening may move.
const reach = 4;
const max_openings = 256;

/// The body of a product, if it is one box along the axes of its placement.
const Body = struct {
    lo: V3,
    hi: V3,
    precision: f64,

    fn read(file: *const IfcFile, product: EntityInstance) ?Body {
        const definition = file.refAt(product, 6) orelse return null;
        if (!definition.isType("IFCPRODUCTDEFINITIONSHAPE")) return null;
        var body: ?EntityInstance = null;
        for (definition.listAt(2) orelse return null) |ref| {
            const shape = file.byId(ref.value.asRef() orelse return null) orelse return null;
            if (!shape.isType("IFCSHAPEREPRESENTATION")) return null;
            if (!std.ascii.eqlIgnoreCase(shape.stringAt(1) orelse return null, "Body")) continue;
            if (body != null) return null;
            body = shape;
        }
        const shape = body orelse return null;
        const items = shape.listAt(3) orelse return null;
        if (items.len != 1) return null;
        const solid = file.byId(items[0].value.asRef() orelse return null) orelse return null;
        if (!solid.isType("IFCEXTRUDEDAREASOLID") or solid.args.len != 4) return null;
        const lo, const hi = outline(file, file.refAt(solid, 0) orelse return null) orelse return null;
        const along = mapping.strictPlacementDirection(file, solid, 2, 3, .{ 0, 0, 0 }) orelse return null;
        if (@abs(along[2]) != 1) return null;
        const depth = number(solid, 3) orelse return null;
        if (!(depth > 0)) return null;
        const frame = if ((solid.valueAt(1) orelse return null) == .omitted) Mat4.identity() else aligned(file, solid.refIdAt(1) orelse return null) orelse return null;
        return (Body{
            .lo = .{ lo[0], lo[1], @min(0, along[2] * depth) },
            .hi = .{ hi[0], hi[1], @max(0, along[2] * depth) },
            .precision = declaredPrecision(file, shape) orelse return null,
        }).moved(frame);
    }

    fn moved(self: Body, frame: Mat4) Body {
        const a = frame.transformPoint(self.lo);
        const b = frame.transformPoint(self.hi);
        var result = self;
        for (0..3) |k| {
            result.lo[k] = @min(a[k], b[k]);
            result.hi[k] = @max(a[k], b[k]);
        }
        return result;
    }

    fn faces(self: Body, axis: usize) [2]f64 {
        return .{ self.lo[axis], self.hi[axis] };
    }
};

fn number(item: EntityInstance, index: usize) ?f64 {
    const x = (item.valueAt(index) orelse return null).asReal() orelse return null;
    return if (std.math.isFinite(x)) x else null;
}

/// The precision of the context that a shape belongs to.
fn declaredPrecision(file: *const IfcFile, shape: EntityInstance) ?f64 {
    var context = file.refAt(shape, 0) orelse return null;
    if (context.isType("IFCGEOMETRICREPRESENTATIONSUBCONTEXT")) context = file.refAt(context, 6) orelse return null;
    if (!context.isType("IFCGEOMETRICREPRESENTATIONCONTEXT") or (number(context, 2) orelse return null) != 3) return null;
    const precision = number(context, 3) orelse return null;
    return if (precision > 0) precision else null;
}

/// A placement whose axes are exactly axes of its parent.
fn aligned(file: *const IfcFile, id: u64) ?Mat4 {
    const frame = mapping.strictAxisPlacementTransform(file, id) orelse return null;
    for (0..3) |row| for (0..3) |column| {
        const x = @abs(frame.m[4 * row + column]);
        if (x != 0 and x != 1) return null;
    };
    return frame;
}

/// The corners of a rectangular profile along the axes of its solid.
fn outline(file: *const IfcFile, profile: EntityInstance) ?[2][2]f64 {
    if (!std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse return null, ".AREA.")) return null;
    if (profile.isType("IFCRECTANGLEPROFILEDEF")) {
        const x = (number(profile, 3) orelse return null) / 2;
        const y = (number(profile, 4) orelse return null) / 2;
        if (!(x > 0 and y > 0)) return null;
        const frame = if ((profile.valueAt(2) orelse return null) == .omitted) Mat4.identity() else aligned(file, profile.refIdAt(2) orelse return null) orelse return null;
        const a = frame.transformPoint(.{ -x, -y, 0 });
        const b = frame.transformPoint(.{ x, y, 0 });
        return .{ .{ @min(a[0], b[0]), @min(a[1], b[1]) }, .{ @max(a[0], b[0]), @max(a[1], b[1]) } };
    }
    if (!profile.isType("IFCARBITRARYCLOSEDPROFILEDEF")) return null;
    const line = file.refAt(profile, 2) orelse return null;
    if (!line.isType("IFCPOLYLINE")) return null;
    const refs = line.listAt(0) orelse return null;
    if (refs.len != 5) return null;
    var points: [5][2]f64 = undefined;
    for (&points, refs) |*p, ref| {
        const point = file.cartesianPointAt(ref.value.asRef() orelse return null) orelse return null;
        if (point.n != 2 or !std.math.isFinite(point.c[0]) or !std.math.isFinite(point.c[1])) return null;
        p.* = point.c[0..2].*;
    }
    if (!std.meta.eql(points[0], points[4])) return null;
    // Each side changes the coordinate that the one before it kept.
    const first: usize = if (points[0][0] != points[1][0]) 0 else 1;
    for (0..4) |i| {
        const axis = (first + i) % 2;
        if (points[i][axis] == points[i + 1][axis] or points[i][1 - axis] != points[i + 1][1 - axis]) return null;
    }
    const a = points[0];
    const b = points[2];
    return .{ .{ @min(a[0], b[0]), @min(a[1], b[1]) }, .{ @max(a[0], b[0]), @max(a[1], b[1]) } };
}

/// What f64 leaves of a sum at this coordinate.
fn rounding(x: f64) f64 {
    return @abs(x) * 0x1p-49;
}

/// Half the distance from a coordinate to the next f32 towards another.
fn halfStep(from: f64, towards: f64) f64 {
    const x: f32 = @floatCast(from);
    const inf = std.math.inf(f32);
    return @abs(@as(f64, std.math.nextAfter(f32, x, if (towards > from) inf else -inf)) - x) / 2;
}

const Opening = struct {
    id: u64,
    placement: u64,
    axes: u64,
    point: u64,
    origin: V3,
    body: Body,
    shift: V3 = @splat(0),

    fn read(file: *const IfcFile, id: u64, parent: u64) ?Opening {
        const element = file.byId(id) orelse return null;
        if (!element.isType("IFCOPENINGELEMENT")) return null;
        const placement = file.refAt(element, 5) orelse return null;
        if (!placement.isType("IFCLOCALPLACEMENT") or placement.refIdAt(0) != parent) return null;
        const axes = file.refAt(placement, 1) orelse return null;
        if (!axes.isType("IFCAXIS2PLACEMENT3D")) return null;
        const frame = aligned(file, axes.id) orelse return null;
        const point = axes.refIdAt(0) orelse return null;
        const body = Body.read(file, element) orelse return null;
        return .{
            .id = id,
            .placement = placement.id,
            .axes = axes.id,
            .point = point,
            .origin = (file.cartesianPointAt(point) orelse return null).c,
            .body = body.moved(frame),
        };
    }

    /// Looks for films between the opening and the faces of its host.
    fn compare(self: *Opening, host: Body) void {
        const near = reach * host.precision;
        if (self.body.precision != host.precision) return;
        for (self.body.lo, self.body.hi, host.lo, host.hi) |lo, hi, from, to| {
            if (!(@min(hi, to) - @max(lo, from) > near)) return;
        }
        next: for (0..3) |axis| {
            var shift: ?f64 = null;
            var film = false;
            for (host.faces(axis), 0..) |face, i| for (self.body.faces(axis), 0..) |side, j| {
                const gap = face - side;
                if (!(@abs(gap) <= near)) continue;
                // Faces that already meet would part, and f32 stores a wider gap.
                if (i != j or @abs(gap) <= host.precision or @abs(gap) > halfStep(face, side)) continue :next;
                if (shift) |other| if (@abs(other - gap) > rounding(face) + rounding(other)) continue :next;
                shift = gap;
                film = film or (if (i == 0) gap < 0 else gap > 0);
            };
            if (film) self.shift[axis] = shift.?;
        }
    }

    /// Whether a side close to one of another opening would leave it.
    fn parts(self: Opening, other: Opening, axis: usize) bool {
        for (self.body.faces(axis)) |a| for (other.body.faces(axis)) |b| {
            if (@abs(a - b) > reach * self.body.precision) continue;
            if (@abs(a + self.shift[axis] - b - other.shift[axis]) > self.body.precision) return true;
        };
        return false;
    }

    fn moves(self: Opening) bool {
        return !std.meta.eql(self.shift, @as(V3, @splat(0)));
    }

    /// The origin after the move, without the noise of the sums.
    fn target(self: Opening) V3 {
        var result = self.origin;
        for (&result, self.shift, self.body.lo, self.body.hi) |*x, shift, lo, hi| {
            if (shift == 0) continue;
            x.* += shift;
            const slack = rounding(@max(@abs(lo), @abs(hi), @abs(x.*)));
            var scale: f64 = 1;
            for (0..16) |_| {
                const short = @round(x.* * scale) / scale;
                if (@abs(short - x.*) <= slack) {
                    x.* = short;
                    break;
                }
                scale *= 10;
            }
        }
        return result;
    }
};

/// Appends the openings of one host that should move.
fn visit(file: *const IfcFile, allocator: std.mem.Allocator, host_id: u64, ids: []const u64, voids: *const std.AutoHashMapUnmanaged(u64, u32), found: *std.ArrayList(Opening)) !void {
    if (ids.len > max_openings) return;
    const host = file.byId(host_id) orelse return;
    const placement = file.refAt(host, 5) orelse return;
    if (!placement.isType("IFCLOCALPLACEMENT")) return;
    const body = Body.read(file, host) orelse return;
    const openings = try allocator.alloc(Opening, ids.len);
    for (openings, ids) |*opening, id| {
        // An opening of unknown extent might meet any other.
        if (voids.get(id).? != 1) return;
        opening.* = Opening.read(file, id, placement.id) orelse return;
    }
    for (openings) |*opening| opening.compare(body);
    var changed = true;
    while (changed) {
        changed = false;
        for (openings, 0..) |*opening, i| for (0..3) |axis| {
            if (opening.shift[axis] == 0) continue;
            for (openings, 0..) |other, j| if (i != j and opening.parts(other, axis)) {
                opening.shift[axis] = 0;
                changed = true;
                break;
            };
        };
    }
    for (openings) |opening| if (opening.moves()) try found.append(allocator, opening);
}

/// Appends a replacement for each origin to move. They live in `allocator`,
/// which should be an arena.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !void {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    // Without one certain length unit the precision means nothing either.
    _ = units.resolveLengthStrict(file) orelse return;

    var hosts: std.AutoArrayHashMapUnmanaged(u64, std.ArrayList(u64)) = .empty;
    var voids: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var relations = file.byType("IFCRELVOIDSELEMENT");
    while (relations.next()) |relation| {
        const host = relation.refIdAt(4) orelse continue;
        const opening = relation.refIdAt(5) orelse continue;
        const openings = try hosts.getOrPutValue(allocator, host, .empty);
        try openings.value_ptr.append(allocator, opening);
        const count = try voids.getOrPutValue(allocator, opening, 0);
        count.value_ptr.* += 1;
    }
    // A projection may cover the face that an opening should reach.
    var projections = file.byType("IFCRELPROJECTSELEMENT");
    while (projections.next()) |relation| _ = hosts.swapRemove(relation.refIdAt(4) orelse continue);

    var found: std.ArrayList(Opening) = .empty;
    for (hosts.keys(), hosts.values()) |host, openings| try visit(file, allocator, host, openings.items, &voids, &found);
    if (found.items.len == 0) return;

    // Anything else that refers to an origin would move too.
    // Except for what fills the opening, which stays where it is inside it.
    var fillings: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var fills = file.byType("IFCRELFILLSELEMENT");
    while (fills.next()) |relation| {
        const opening = file.refAt(relation, 4) orelse continue;
        const element = file.refAt(relation, 5) orelse continue;
        const placement = file.refAt(element, 5) orelse continue;
        if (!placement.isType("IFCLOCALPLACEMENT") or incoming[file.rowById(placement.id) orelse continue] != 1) continue;
        const parent = placement.refIdAt(0) orelse continue;
        if (opening.refIdAt(5) != parent or (try seen.fetchPut(allocator, placement.id, {})) != null) continue;
        const count = try fillings.getOrPutValue(allocator, parent, 0);
        count.value_ptr.* += 1;
    }

    for (found.items) |opening| {
        if (incoming[file.rowById(opening.point) orelse continue] != 1) continue;
        if (incoming[file.rowById(opening.axes) orelse continue] != 1) continue;
        if (incoming[file.rowById(opening.placement) orelse continue] != 1 + (fillings.get(opening.placement) orelse 0)) continue;
        var text: std.Io.Writer.Allocating = .init(allocator);
        try text.writer.print("#{d}=IFCCARTESIANPOINT((", .{opening.point});
        for (opening.target(), 0..) |x, i| {
            var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
            const real = try std.fmt.float.render(&buffer, x, .{ .mode = .decimal });
            // A STEP real needs a decimal point.
            try text.writer.print("{s}{s}{s}", .{ if (i == 0) "" else ",", real, if (std.mem.indexOfScalar(u8, real, '.') == null) "." else "" });
        }
        try text.writer.writeAll("));");
        try patches.append(allocator, .{ .id = opening.point, .replacement = text.written() });
    }
}

const testing = std.testing;
const Model = @import("boolean_model.zig").Model;

const Case = struct {
    precision: f64 = 1e-5,
    x: f64 = 4758.99997319,
    width: f64 = 940,
    /// The x of a second opening, above the first one.
    second: ?f64 = null,
    /// Turns the opening about z.
    turn: V3 = .{ 1, 0, 0 },
    round: bool = false,
    extra: enum { none, point, placement, filling, unrelated_filling, projection, second_host } = .none,
};

const Built = struct { model: Model, wall: u32, point: u32 };

/// A wall along x with an opening at its far end.
fn walled(case: Case) !Built {
    var m = try Model.init(testing.allocator);
    errdefer m.text.deinit();
    try m.declare(case.precision);
    m.wall_placement = try m.add("IFCLOCALPLACEMENT(#4,#3)", .{});
    const outline_points = try m.rectangle(.{ 0, -57 }, .{ 5229, 57 });
    const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{outline_points});
    const wall = try m.wall(try m.add("IFCEXTRUDEDAREASOLID(#{d},#3,#1,1760.)", .{profile}), &.{});
    const point = try m.add("IFCCARTESIANPOINT(({d:.10},0.,0.))", .{case.x});
    const axes = try m.add("IFCAXIS2PLACEMENT3D(#{d},#1,#{d})", .{ point, try m.direction(case.turn) });
    m.opening_placement = try m.add("IFCLOCALPLACEMENT(#{d},#{d})", .{ m.wall_placement, axes });
    const half = case.width / 2;
    const opening = if (case.round) try m.rod(.{ 0, -99, 400 }, .{ 0, 99, 400 }, 100) else try m.box(.{ -half, -114, -10 }, .{ half, 114, 800 });
    const element = try m.product("IFCOPENINGELEMENT", m.opening_placement, &.{opening});
    _ = try m.add("IFCRELVOIDSELEMENT('r',$,$,$,#{d},#{d})", .{ wall, element });
    const placement = m.opening_placement;
    if (case.second) |x| {
        m.opening_placement = try m.add("IFCLOCALPLACEMENT(#{d},#{d})", .{ m.wall_placement, try m.placement(.{ x, 0, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 }) });
        try m.open(wall, try m.box(.{ -470, -114, 900 }, .{ 470, 114, 1800 }));
    }
    switch (case.extra) {
        .none => {},
        .point => _ = try m.add("IFCVERTEXPOINT(#{d})", .{point}),
        .placement => _ = try m.product("IFCBUILDINGELEMENTPROXY", placement, &.{opening}),
        .filling, .unrelated_filling => {
            const window = try m.add("IFCWINDOW('w',$,$,$,$,#{d},$,$,$,$)", .{try m.add("IFCLOCALPLACEMENT(#{d},#3)", .{placement})});
            if (case.extra == .filling) _ = try m.add("IFCRELFILLSELEMENT('f',$,$,$,#{d},#{d})", .{ element, window });
        },
        .projection => _ = try m.add("IFCRELPROJECTSELEMENT('j',$,$,$,#{d},#{d})", .{ wall, element }),
        .second_host => _ = try m.add("IFCRELVOIDSELEMENT('s',$,$,$,#{d},#{d})", .{ try m.wall(try m.brep(.{ 0, 0, 0 }, .{ 1, 1, 1 }), &.{}), element }),
    }
    return .{ .wall = wall, .point = point, .model = m };
}

fn expectPatch(case: Case, expected: ?[]const u8) !void {
    var built = try walled(case);
    defer built.model.text.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var file = try built.model.parse();
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    try collect(&file, arena.allocator(), &patches, try @import("repair_patch.zig").references(&file, arena.allocator(), null));
    const x = expected orelse return testing.expectEqual(0, patches.items.len);
    try testing.expectEqual(1, patches.items.len);
    try testing.expectEqual(built.point, patches.items[0].id);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena.allocator(), "#{d}=IFCCARTESIANPOINT(({s},0.,0.));", .{ built.point, x }), patches.items[0].replacement);
}

test "repair-opening moves an opening to the end of its host" {
    try expectPatch(.{}, "4759.");
    try expectPatch(.{ .turn = .{ -1, 0, 0 } }, "4759.");
    try expectPatch(.{ .x = 4758.74997319, .width = 940.5 }, "4758.75");
    // Another opening that already ends there, or one that is elsewhere.
    try expectPatch(.{ .second = 4759 }, "4759.");
    try expectPatch(.{ .second = 1541 }, "4759.");
    // The window inside the opening moves along.
    try expectPatch(.{ .extra = .filling }, "4759.");
}

test "repair-opening leaves an opening alone without clear evidence" {
    try expectPatch(.{ .x = 4759 }, null);
    // Within the declared precision, or far beyond it.
    try expectPatch(.{ .x = 4758.999995 }, null);
    try expectPatch(.{ .x = 4758.99995 }, null);
    // More than f32 needs to store the film.
    try expectPatch(.{ .x = 4758.9997, .precision = 1e-4 }, null);
    // Past the end there is no film.
    try expectPatch(.{ .x = 4759.00002681 }, null);
    // The other end already meets the host.
    try expectPatch(.{ .x = 2614.499985, .width = 5228.99997 }, null);
    // Another opening would part from this one.
    try expectPatch(.{ .second = 3818.99997319 }, null);
}

test "repair-opening leaves shared and unsupported openings alone" {
    for ([_]Case{
        .{ .extra = .point },
        .{ .extra = .placement },
        .{ .extra = .unrelated_filling },
        .{ .extra = .projection },
        .{ .extra = .second_host },
        .{ .turn = .{ 1, 1e-7, 0 } },
        .{ .round = true },
    }) |case| try expectPatch(case, null);
}

test "repair-opening turns a refused wall into a complete one" {
    const Detail = @import("diagnostics.zig").Detail;
    var before = try walled(.{});
    defer before.model.text.deinit();
    try testing.expectError(error.IncompleteGeometry, before.model.prepare(before.wall, .strict));
    const fallback = try before.model.prepare(before.wall, .best_effort);
    try testing.expectEqual(@as(?Detail, .precision_loss), fallback.detail);
    // The origin that the patch writes.
    var after = try walled(.{ .x = 4759 });
    defer after.model.text.deinit();
    _ = try after.model.expect(after.wall, 114.0 * (5229 * 1760 - 940 * 800));
}
