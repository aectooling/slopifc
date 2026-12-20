//! Some exporters alias two distinct IfcVertexPoints to one Cartesian point
//! across a thin wall. Recover a corner only if its incident curves agree on
//! a unique intersection. The source graph and the other vertex stay intact.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const tax = @import("taxonomy.zig");
const curve_quality = @import("curve_quality.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const V = tax.Point3;
const A = std.mem.Allocator;
const invalid = error.MalformedGeometry;
pub const Corrections = struct {
    positions: std.AutoHashMapUnmanaged(u64, V) = .empty,
    radial: bool = false,
};

const Corner = struct {
    edges: [4]u64 = @splat(0),
    excess: bool = false,

    fn add(self: *Corner, id: u64) void {
        for (&self.edges) |*entry| {
            if (entry.* == id) return;
            if (entry.* == 0) {
                entry.* = id;
                return;
            }
        }
        self.excess = true;
    }

    fn intersection(self: Corner, file: *const IfcFile, vertex: Entity) ?V {
        if (self.excess or self.edges[2] == 0 or self.edges[3] != 0) return null;
        const p = mapping.strictCurvePoint(file, vertex.valueAt(0) orelse return null) catch return null;
        var circle: ?Entity = null;
        var on_line: ?V = null;
        var projected: ?V = null;
        var generator: V = undefined;
        var shortest: f64 = std.math.inf(f64);
        for (self.edges[0..3]) |id| {
            const e = file.byId(id) orelse return null;
            const other = file.refAt(e, if (e.refIdAt(0) == vertex.id) 1 else 0) orelse return null;
            const end = mapping.strictCurvePoint(file, other.valueAt(0) orelse return null) catch return null;
            const length = vec.distance(p, end);
            shortest = @min(shortest, length);
            const trim = file.refAt(e, 2) orelse return null;
            if (!trim.isType("IFCTRIMMEDCURVE")) return null;
            const c = file.refAt(trim, 0) orelse return null;
            if (c.isType("IFCCIRCLE")) {
                if (circle != null) return null;
                circle = c;
                continue;
            }
            if (!c.isType("IFCLINE")) return null;
            const origin = mapping.strictCurvePoint(file, c.valueAt(0) orelse return null) catch return null;
            const tangent = file.refAt(c, 1) orelse return null;
            if (!tangent.isType("IFCVECTOR") or tangent.refIdAt(0) == null) return null;
            const d = mapping.strictPlacementDirection(file, tangent, 0, 3, @splat(0)) orelse return null;
            if (!(vec.dot(d, d) > 0)) return null;
            const q = vec.add(origin, vec.scale(d, vec.dot(vec.sub(p, origin), d)));
            if (vec.distance(p, q) <= 1e-7 * @max(1, length)) {
                if (on_line != null) return null;
                on_line = d;
            } else {
                if (projected != null) return null;
                projected = q;
                generator = d;
            }
        }
        const q = projected orelse return null;
        const along = on_line orelse return null;
        const arc = circle orelse return null;
        const radius = (arc.valueAt(1) orelse return null).asReal() orelse return null;
        const axis = file.refAt(arc, 0) orelse return null;
        if (!axis.isType("IFCAXIS2PLACEMENT3D")) return null;
        const placement = mapping.strictAxisPlacementTransform(file, axis.id) orelse return null;
        const normal = placement.transformVec(.{ 0, 0, 1 });
        const arm = vec.sub(q, placement.transformPoint(@splat(0)));
        const shift = vec.sub(q, p);
        if (!(radius > 0 and std.math.isFinite(radius) and vec.length(shift) <= @min(radius / 20, shortest / 4))) return null;
        const tol = radius * 1e-6;
        if (!(@abs(vec.dot(along, generator)) <= 1e-8 and vec.length(vec.cross(normal, generator)) <= 1e-8 and
            vec.length(vec.cross(shift, along)) <= tol and @abs(vec.dot(normal, arm)) <= tol and
            @abs(vec.length(arm) - radius) <= tol)) return null;
        return q;
    }

    // Thin concentric walls can have both sets of rim vertices snapped
    // to one radius. Each rim consists of complementary semicircles with
    // the same centre and antipodal endpoints. Only the radius was lost.
    fn rim(self: Corner, file: *const IfcFile, vertex: Entity) ?Rim {
        if (self.excess or self.edges[2] == 0) return null;
        var result: ?Rim = null;
        var circles: usize = 0;
        for (self.edges) |id| {
            if (id == 0) break;
            const e = file.byId(id) orelse return null;
            const trim = file.refAt(e, 2) orelse return null;
            if (!trim.isType("IFCTRIMMEDCURVE")) return null;
            const c = file.refAt(trim, 0) orelse return null;
            if (c.isType("IFCLINE")) continue;
            if (!c.isType("IFCCIRCLE")) return null;
            const r = (c.valueAt(1) orelse return null).asReal() orelse return null;
            if (!(r > 0 and std.math.isFinite(r))) return null;
            const axis = file.refAt(c, 0) orelse return null;
            if (!axis.isType("IFCAXIS2PLACEMENT3D")) return null;
            const frame = mapping.strictAxisPlacementTransform(file, axis.id) orelse return null;
            const other = file.refAt(e, if (e.refIdAt(0) == vertex.id) 1 else 0) orelse return null;
            const next = Rim{ .radius = r, .centre = frame.transformPoint(@splat(0)), .normal = frame.transformVec(.{ 0, 0, 1 }), .opposite = other.id };
            if (result) |prev| {
                if (!prev.concentric(next) or @abs(prev.radius - next.radius) > r * 1e-7 or prev.opposite != other.id) return null;
            } else result = next;
            circles += 1;
        }
        if (circles != 2) return null;
        const ring = result.?;
        const p = mapping.strictCurvePoint(file, vertex.valueAt(0) orelse return null) catch return null;
        const opposite = file.byId(ring.opposite) orelse return null;
        const q = mapping.strictCurvePoint(file, opposite.valueAt(0) orelse return null) catch return null;
        const u = vec.normalize(vec.sub(p, ring.centre)) orelse return null;
        const v = vec.normalize(vec.sub(q, ring.centre)) orelse return null;
        if (!(vec.length(vec.add(u, v)) < 1e-7 and @abs(vec.dot(u, ring.normal)) < 1e-7)) return null;
        return ring;
    }
};

const Rim = struct {
    radius: f64,
    centre: V,
    normal: V,
    opposite: u64,

    fn concentric(self: Rim, other: Rim) bool {
        return vec.distance(self.centre, other.centre) <= @min(self.radius, other.radius) * 1e-7 and vec.length(vec.cross(self.normal, other.normal)) <= 1e-7;
    }

    fn correction(self: Rim, other: Rim, point: V) ?V {
        if (!self.concentric(other)) return null;
        const offset = vec.sub(point, self.centre);
        const r = vec.length(offset);
        // The partner must already lie on its own supporting circle.
        if (!(@abs(r - other.radius) < other.radius * 1e-7 and @abs(r - self.radius) > self.radius * 1e-6 and
            @min(self.radius, other.radius) * 1.5 >= @max(self.radius, other.radius))) return null;
        // Project first so changing the radius cannot amplify axial drift.
        const planar = vec.sub(offset, vec.scale(self.normal, vec.dot(offset, self.normal)));
        const direction = vec.normalize(planar) orelse return null;
        return vec.add(self.centre, vec.scale(direction, self.radius));
    }
};

fn find(file: *const IfcFile, a: A, shell: Entity) mapping.Error!Corrections {
    var corners: std.AutoHashMapUnmanaged(u64, Corner) = .empty;
    // Only small, simple corner graphs qualify for this optional retry.
    var remaining: usize = 4096;
    if (!shell.isType("IFCCLOSEDSHELL")) return invalid;
    const faces = shell.listAt(0) orelse return invalid;
    if (faces.len == 0 or faces.len > 512) return invalid;
    // Scratch lives in an arena, so avoid retaining each smaller table
    // while growing to the usual corner count of a quadrilateral shell.
    try corners.ensureTotalCapacity(a, @intCast(@min(faces.len + 2, 128)));
    for (faces) |face| {
        const f = file.byId(face.value.asRef() orelse return invalid) orelse return invalid;
        if (!f.isType("IFCADVANCEDFACE")) return invalid;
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
                for (0..2) |side| {
                    const id = edge.refIdAt(side) orelse return invalid;
                    const slot = try corners.getOrPut(a, id);
                    if (!slot.found_existing) slot.value_ptr.* = .{};
                    slot.value_ptr.add(edge.id);
                }
            }
        }
    }
    var points: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    try points.ensureTotalCapacity(a, corners.count());
    var corrected: Corrections = .{};
    var radial_count: usize = 0;
    var vertices = corners.iterator();
    while (vertices.next()) |entry| {
        const id = entry.key_ptr;
        const vertex = file.byId(id.*) orelse return invalid;
        if (!vertex.isType("IFCVERTEXPOINT")) return invalid;
        const point = vertex.refIdAt(0) orelse return invalid;
        const slot = try points.getOrPut(a, point);
        if (!slot.found_existing) {
            slot.value_ptr.* = id.*;
            continue;
        }
        const other = slot.value_ptr.*;
        if (other == 0) return invalid;
        slot.value_ptr.* = 0;
        const partner = corners.get(other).?;
        const partner_vertex = file.byId(other).?;
        const p = partner.intersection(file, partner_vertex);
        const q = entry.value_ptr.intersection(file, vertex);
        if (p != null and q != null) return invalid;
        if (p) |v| try corrected.positions.put(a, other, v);
        if (q) |v| try corrected.positions.put(a, id.*, v);
        if (p == null and q == null) {
            const a_rim = partner.rim(file, partner_vertex) orelse continue;
            const b_rim = entry.value_ptr.rim(file, vertex) orelse continue;
            const pt = mapping.strictCurvePoint(file, vertex.valueAt(0) orelse return invalid) catch return invalid;
            if (a_rim.correction(b_rim, pt)) |v| {
                try corrected.positions.put(a, other, v);
            } else if (b_rim.correction(a_rim, pt)) |v| {
                try corrected.positions.put(a, id.*, v);
            } else continue;
            radial_count += 1;
        }
    }
    if (corrected.positions.count() == 0) return invalid;
    if (radial_count != 0) {
        if (2 * radial_count != corners.count()) return invalid;
        corrected.radial = true;
    }
    return corrected;
}

pub noinline fn recover(file: *const IfcFile, alloc: A, item: Entity, transform: mapping.Mat4, quality: ?curve_quality.Resolved) mapping.Error!tax.Faceted {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const corrected = try find(file, arena.allocator(), file.refAt(item, 0) orelse return invalid);
    return (try @import("advanced_brep.zig").collectCorrected(file, alloc, item, transform, quality, &corrected)) orelse invalid;
}

test "shared point recovery needs two perpendicular lines and a confirming circle" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((1.02,0.,0.));",
        "#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCCARTESIANPOINT((1.,0.,1.));",
        "#4=IFCCARTESIANPOINT((0.,1.,0.));",
        "#5=IFCDIRECTION((1.,0.,0.));",
        "#6=IFCDIRECTION((0.,0.,1.));",
        "#7=IFCVECTOR(#5,1.);",
        "#8=IFCVECTOR(#6,1.);",
        "#9=IFCAXIS2PLACEMENT3D(#2,#6,#5);",
        "#10=IFCVERTEXPOINT(#1);",
        "#11=IFCVERTEXPOINT(#2);",
        "#12=IFCVERTEXPOINT(#3);",
        "#13=IFCVERTEXPOINT(#4);",
        "#14=IFCVERTEXPOINT(#1);",
        "#15=IFCLINE(#2,#7);",
        "#16=IFCLINE(#3,#8);",
        "#17=IFCCIRCLE(#9,1.);",
        "#18=IFCCIRCLE(#9,0.99);",
        "#19=IFCTRIMMEDCURVE(#15,(#2),(#1),.T.,.CARTESIAN.);",
        "#20=IFCTRIMMEDCURVE(#16,(#1),(#3),.T.,.CARTESIAN.);",
        "#21=IFCTRIMMEDCURVE(#17,(#1),(#4),.T.,.CARTESIAN.);",
        "#22=IFCTRIMMEDCURVE(#18,(#1),(#4),.T.,.CARTESIAN.);",
        "#23=IFCEDGECURVE(#11,#10,#19,.T.);",
        "#24=IFCEDGECURVE(#10,#12,#20,.T.);",
        "#25=IFCEDGECURVE(#10,#13,#21,.T.);",
        "#26=IFCEDGECURVE(#10,#13,#22,.T.);",
        "#27=IFCEDGECURVE(#11,#14,#19,.T.);",
        "#28=IFCORIENTEDEDGE(*,*,#23,.T.);",
        "#29=IFCORIENTEDEDGE(*,*,#24,.T.);",
        "#30=IFCORIENTEDEDGE(*,*,#25,.T.);",
        "#31=IFCORIENTEDEDGE(*,*,#27,.T.);",
        // Minimal incidence lists exercise candidate discovery separately.
        // These do not form closed loops, so full recovery must still fail.
        "#32=IFCEDGELOOP((#28,#29,#30));",
        "#33=IFCEDGELOOP((#28,#29,#30,#31));",
        "#34=IFCFACEOUTERBOUND(#32,.T.);",
        "#35=IFCFACEOUTERBOUND(#33,.T.);",
        "#36=IFCPLANE(#9);",
        "#37=IFCADVANCEDFACE((#34),#36,.T.);",
        "#38=IFCADVANCEDFACE((#35),#36,.T.);",
        "#39=IFCCLOSEDSHELL((#37));",
        "#40=IFCCLOSEDSHELL((#38));",
        "#41=IFCADVANCEDBREP(#40);",
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "alias.ifc");
    defer file.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectError(invalid, find(&file, arena.allocator(), file.byId(39).?));
    const candidates = try find(&file, arena.allocator(), file.byId(40).?);
    try std.testing.expectEqual(1, candidates.positions.count());
    try std.testing.expectEqual(V{ 1, 0, 0 }, candidates.positions.get(10).?);
    try std.testing.expect(candidates.positions.get(14) == null);
    const conflicting = Corner{ .edges = .{ 23, 24, 26, 0 } };
    try std.testing.expect(conflicting.intersection(&file, file.byId(10).?) == null);
    try std.testing.expectError(invalid, recover(&file, a, file.byId(41).?, .identity(), null));
}

test "concentric shells recover a missing radius only with matching arcs and an anchored partner" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        @embedFile("../testing/advanced_annulus.ifc.txt"),
    });
    const a = std.testing.allocator;
    var file = try @import("../parser/parser.zig").parseBytes(a, src, "annulus.ifc");
    defer file.deinit();
    const item = file.byId(109).?;
    try std.testing.expectError(invalid, @import("advanced_brep.zig").collect(&file, a, item, .identity(), null));
    const solid = try recover(&file, a, item, .identity(), .{ .chord_error = 0.001, .max_angle = 0.03, .max_segments = 4096 });
    defer a.free(solid.verts);
    defer a.free(solid.tris);
    var volume: f64 = 0;
    for (solid.tris) |tri| volume += vec.dot(solid.verts[tri[0]], vec.cross(solid.verts[tri[1]], solid.verts[tri[2]])) / 6;
    // Height 7, radius 4 and bore radius 3.
    try std.testing.expectApproxEqAbs(@as(f64, 49 * std.math.pi), volume, 0.03);
    try std.testing.expectEqual(2 * solid.verts.len, solid.tris.len);

    const outer = Rim{ .radius = 4, .centre = @splat(0), .normal = .{ 0, 0, 1 }, .opposite = 5 };
    var inner = outer;
    inner.radius = 3;
    try std.testing.expect(inner.correction(outer, .{ 3.5, 0, 0 }) == null);
    inner.centre[0] = 0.01;
    try std.testing.expect(inner.correction(outer, .{ 4, 0, 0 }) == null);
}
