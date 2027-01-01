//! Exporters merge vertices that are closer than their modelling tolerance.
//! A corner can then lie on the wrong one of two nearby surfaces, off the
//! curves of its own edges. The surfaces are still exact: move each such
//! vertex back to the nearest point that all of its faces share. The shell
//! reader then checks every curve, trim and side of the corrected shell. The
//! result is for display: the authored vertices remain wrong, and callers keep
//! reporting them. A correction is bounded by the edges that meet in it, which
//! holds at any scale of the occurrence.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const tax = @import("taxonomy.zig");
const curve_quality = @import("curve_quality.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const Work = @import("work.zig").Work;
const V = tax.Point3;
const A = std.mem.Allocator;
const invalid = error.MalformedGeometry;
pub const Corrections = struct {
    positions: std.AutoHashMapUnmanaged(u64, V) = .empty,
};

/// A plane, or a cylinder around the placement's z axis.
const Surface = struct {
    id: u64,
    origin: V,
    axis: V,
    radius: ?f64,

    fn read(file: *const IfcFile, e: Entity) ?Surface {
        const cylinder = e.isType("IFCCYLINDRICALSURFACE");
        if (!cylinder and !e.isType("IFCPLANE")) return null;
        const position = file.refAt(e, 0) orelse return null;
        if (!position.isType("IFCAXIS2PLACEMENT3D")) return null;
        const frame = mapping.strictAxisPlacementTransform(file, position.id) orelse return null;
        const radius = if (cylinder) (e.valueAt(1) orelse return null).asReal() orelse return null else null;
        if (radius) |r| if (!(r > 0 and std.math.isFinite(r))) return null;
        return .{ .id = e.id, .origin = frame.transformPoint(@splat(0)), .axis = frame.transformVec(.{ 0, 0, 1 }), .radius = radius };
    }

    /// Signed distance and its unit gradient.
    fn distance(self: Surface, p: V) struct { value: f64, normal: V } {
        const d = vec.sub(p, self.origin);
        const height = vec.dot(d, self.axis);
        const radius = self.radius orelse return .{ .value = height, .normal = self.axis };
        const radial = vec.sub(d, vec.scale(self.axis, height));
        const length = vec.length(radial);
        return .{ .value = length - radius, .normal = if (length > 0) vec.scale(radial, 1 / length) else @splat(0) };
    }
};

const Corner = struct {
    surfaces: std.ArrayListUnmanaged(Surface) = .empty,
    shortest: f64 = std.math.inf(f64),

    fn add(self: *Corner, a: A, surface: Surface) !void {
        for (self.surfaces.items) |s| if (s.id == surface.id) return;
        try self.surfaces.append(a, surface);
    }

    fn misfit(self: Corner, p: V) f64 {
        var worst: f64 = 0;
        for (self.surfaces.items) |s| worst = @max(worst, @abs(s.distance(p).value));
        return worst;
    }

    /// Newton steps of minimum length onto every surface at once. Null if the
    /// corner already fits, or has no common point within reach.
    fn solve(self: Corner, start: V) ?V {
        // Radii merge, planes do not. A corner of planes alone stays as
        // authored for the planar retry, which knows the occurrence precision.
        for (self.surfaces.items) |s| {
            if (s.radius != null) break;
        } else return null;
        const tolerance = 1e-9 * @max(1e-3, self.shortest);
        if (self.misfit(start) <= 1e-7 * @min(1, self.shortest)) return null;
        var p = start;
        for (0..24) |_| {
            // A small diagonal term selects the shortest step whenever fewer
            // than three independent surfaces meet.
            var m: [3]V = .{ .{ 1e-9, 0, 0 }, .{ 0, 1e-9, 0 }, .{ 0, 0, 1e-9 } };
            var rhs: V = @splat(0);
            for (self.surfaces.items) |s| {
                const d = s.distance(p);
                for (&m, d.normal) |*row, n| row.* = vec.add(row.*, vec.scale(d.normal, n));
                rhs = vec.sub(rhs, vec.scale(d.normal, d.value));
            }
            const det = vec.dot(m[0], vec.cross(m[1], m[2]));
            p = vec.add(p, .{
                vec.dot(rhs, vec.cross(m[1], m[2])) / det,
                vec.dot(rhs, vec.cross(m[2], m[0])) / det,
                vec.dot(rhs, vec.cross(m[0], m[1])) / det,
            });
            if (self.misfit(p) <= tolerance) break;
        }
        // Merging only joins vertices that are close for the local features.
        const shift = vec.distance(p, start);
        return if (self.misfit(p) <= tolerance and shift <= self.shortest / 4) p else null;
    }
};

fn find(file: *const IfcFile, a: A, shell: Entity) mapping.Error!Corrections {
    var corners: std.AutoHashMapUnmanaged(u64, Corner) = .empty;
    // Only small, simple corner graphs qualify for this optional retry.
    var remaining: usize = 4096;
    if (!shell.isType("IFCCLOSEDSHELL")) return invalid;
    const faces = shell.listAt(0) orelse return invalid;
    if (faces.len == 0 or faces.len > 512) return invalid;
    for (faces) |face| {
        const f = file.byId(face.value.asRef() orelse return invalid) orelse return invalid;
        if (!f.isType("IFCADVANCEDFACE")) return invalid;
        const surface = Surface.read(file, file.refAt(f, 1) orelse return invalid);
        for (f.listAt(0) orelse return invalid) |bound| {
            const b = mapping.faceBoundAt(file, bound.value.asRef() orelse return invalid) orelse return invalid;
            const ring = file.byId(b.loop_id) orelse return invalid;
            if (!ring.isType("IFCEDGELOOP")) return invalid;
            const refs = ring.listAt(0) orelse return invalid;
            if (refs.len == 0 or refs.len > remaining) return invalid;
            remaining -= refs.len;
            for (refs) |ref| {
                const oe = file.byId(ref.value.asRef() orelse return invalid) orelse return invalid;
                if (!oe.isType("IFCORIENTEDEDGE")) return invalid;
                const edge = file.refAt(oe, 2) orelse return invalid;
                if (!edge.isType("IFCEDGECURVE")) return invalid;
                const ids = [2]u64{ edge.refIdAt(0) orelse return invalid, edge.refIdAt(1) orelse return invalid };
                const length = vec.distance(try vertexPoint(file, ids[0]), try vertexPoint(file, ids[1]));
                for (ids) |id| {
                    const slot = try corners.getOrPut(a, id);
                    if (!slot.found_existing) slot.value_ptr.* = .{};
                    if (surface) |s| try slot.value_ptr.add(a, s);
                    if (length > 0) slot.value_ptr.shortest = @min(slot.value_ptr.shortest, length);
                }
            }
        }
    }
    var corrected: Corrections = .{};
    var entries = corners.iterator();
    while (entries.next()) |entry| {
        const p = try vertexPoint(file, entry.key_ptr.*);
        const q = entry.value_ptr.solve(p) orelse continue;
        try corrected.positions.put(a, entry.key_ptr.*, q);
    }
    return corrected;
}

fn vertexPoint(file: *const IfcFile, id: u64) mapping.Error!V {
    const vertex = file.byId(id) orelse return invalid;
    if (!vertex.isType("IFCVERTEXPOINT")) return invalid;
    return mapping.strictCurvePoint(file, vertex.valueAt(0) orelse return invalid) catch invalid;
}

/// The closed shell with trims that approximate their surfaces. If corners seem
/// to have moved, first restore them. Where the restored shell does not close,
/// it was a surface that missed its edges, and the corners were right.
pub noinline fn recover(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved, work: *Work) mapping.Error!tax.Faceted {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const brep = @import("advanced_brep.zig");
    const corrected = find(file, arena.allocator(), file.refAt(item, 0) orelse return invalid) catch |err| none: {
        try @import("errors.zig").propagateResource(err);
        break :none Corrections{};
    };
    if (corrected.positions.count() > 0) {
        if (brep.collectRepaired(file, alloc, item, transform, quality, work, &corrected)) |solid| return solid orelse invalid else |err| {
            try @import("errors.zig").propagateResource(err);
        }
    }
    return (try brep.collectRepaired(file, alloc, item, transform, quality, work, &.{})) orelse invalid;
}

test "concentric shells recover a missing radius only with matching arcs and an anchored partner" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_annulus.ifc.txt"),
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "annulus.ifc");
    defer file.deinit();
    const item = file.byId(109).?;
    var work: Work = .{};
    try std.testing.expectError(invalid, @import("advanced_brep.zig").collect(&file, a, item, .identity(), null, &work));
    const solid = try recover(&file, a, item, .identity(), .{ .chord_error = 0.001, .max_angle = 0.03, .max_segments = 4096 }, &work);
    defer a.free(solid.verts);
    defer a.free(solid.tris);
    var volume: f64 = 0;
    for (solid.tris) |tri| volume += vec.dot(solid.verts[tri[0]], vec.cross(solid.verts[tri[1]], solid.verts[tri[2]])) / 6;
    // Height 7, radius 4 and bore radius 3. One rim was stored on the other.
    try std.testing.expectApproxEqAbs(@as(f64, 49 * std.math.pi), volume, 0.03);
    try std.testing.expectEqual(2 * solid.verts.len, solid.tris.len);
}

test "a generator authored through a merged vertex follows it to the radius of its correct end" {
    const a = std.testing.allocator;
    const quality: curve_quality.Resolved = .{ .chord_error = 0.001, .max_angle = 0.03, .max_segments = 4096 };
    // The bore keeps its own radius at the bottom of one generator. The line of
    // that generator still starts at the top vertex, stored on the outer rim.
    for ([_]bool{ true, false }) |anchored| {
        var src: []u8 = try a.dupe(u8, @import("../testing/step_fixture.zig").document("IFC4", &.{
            @embedFile("../testing/advanced_annulus.ifc.txt"),
            "#110=IFCCARTESIANPOINT((3.,0.,0.));",
            "#111=IFCCARTESIANPOINT((3.5,0.,7.));",
        }));
        defer a.free(src);
        for ([_][2][]const u8{
            .{ "#37=IFCVERTEXPOINT(#28)", "#37=IFCVERTEXPOINT(#110)" },
            .{ "#40=IFCTRIMMEDCURVE(#39,(#28),(#29)", "#40=IFCTRIMMEDCURVE(#39,(#110),(#29)" },
            .{ "#42=IFCTRIMMEDCURVE(#39,(#29),(#28)", "#42=IFCTRIMMEDCURVE(#39,(#29),(#110)" },
            .{ "#54=IFCTRIMMEDCURVE(#53,(#8),(#28)", "#54=IFCTRIMMEDCURVE(#53,(#8),(#110)" },
            .{ "#53=IFCLINE(#8,", if (anchored) "#53=IFCLINE(#8," else "#53=IFCLINE(#111," },
        }) |change| {
            try std.testing.expectEqual(1, std.mem.count(u8, src, change[0]));
            const next = try std.mem.replaceOwned(u8, a, src, change[0], change[1]);
            a.free(src);
            src = next;
        }
        var file = try @import("../parser/parser.zig").parseBytes(a, src, "annulus-generator.ifc");
        defer file.deinit();
        const item = file.byId(109).?;
        var work: Work = .{};
        try std.testing.expectError(invalid, @import("advanced_brep.zig").collect(&file, a, item, .identity(), quality, &work));
        if (!anchored) {
            // A line through neither place of the vertex belongs to neither.
            try std.testing.expectError(invalid, recover(&file, a, item, .identity(), quality, &work));
            continue;
        }
        const solid = try recover(&file, a, item, .identity(), quality, &work);
        defer a.free(solid.verts);
        defer a.free(solid.tris);
        var volume: f64 = 0;
        for (solid.tris) |tri| volume += vec.dot(solid.verts[tri[0]], vec.cross(solid.verts[tri[1]], solid.verts[tri[2]])) / 6;
        try std.testing.expectApproxEqAbs(@as(f64, 49 * std.math.pi), volume, 0.03);
        try std.testing.expectEqual(2 * solid.verts.len, solid.tris.len);
    }
}
