//! Small IFC models over generated solids, for the tests of booleans and
//! openings.
const std = @import("std");
const full = @import("geom.zig");
const geom = full.PolyContext;
const v = geom.vec;
const V = v.Vec3;
const A = std.mem.Allocator;
const File = geom.file.IfcFile;
const Op = @import("planar_boolean.zig").Op;
const testing = std.testing;

/// Writes a small model whose parts are products over generated solids.
pub const Model = struct {
    text: std.Io.Writer.Allocating,
    next: u32 = 100,
    /// The context of the shapes that follow, if the model declares any.
    context: ?u32 = null,
    /// The placements of the walls and openings that follow.
    wall_placement: u32 = 4,
    opening_placement: u32 = 4,

    const header = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('t','2026',('a'),('a'),'a','a','');\n" ++
        "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCDIRECTION((0.,0.,1.));\n#2=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);\n#4=IFCLOCALPLACEMENT($,#3);\n";

    pub fn init(a: A) !Model {
        var model: Model = .{ .text = .init(a) };
        try model.text.writer.writeAll(header);
        return model;
    }

    pub fn add(m: *Model, comptime format: []const u8, args: anytype) !u32 {
        try m.text.writer.print("#{d}=", .{m.next});
        try m.text.writer.print(format ++ ";\n", args);
        m.next += 1;
        return m.next - 1;
    }

    pub fn point(m: *Model, p: V) !u32 {
        return m.add("IFCCARTESIANPOINT(({d:.15},{d:.15},{d:.15}))", .{ p[0], p[1], p[2] });
    }

    pub fn polyline(m: *Model, points: []const u32) !u32 {
        return m.list("IFCPOLYLINE", points);
    }

    /// An entity whose only value is a list of others.
    fn list(m: *Model, kind: []const u8, ids: []const u32) !u32 {
        try m.text.writer.print("#{d}={s}((", .{ m.next, kind });
        for (ids, 0..) |id, i| try m.text.writer.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
        try m.text.writer.writeAll("));\n");
        m.next += 1;
        return m.next - 1;
    }

    /// Declares metres and the precision of the shapes that follow.
    pub fn declare(m: *Model, precision: f64) !void {
        try m.declareLength(precision, "$");
    }

    pub fn declareLength(m: *Model, precision: f64, prefix: []const u8) !void {
        m.context = try m.add("IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{d:.12},#3,$)", .{precision});
        const units = try m.add("IFCUNITASSIGNMENT((#{d}))", .{try m.add("IFCSIUNIT(*,.LENGTHUNIT.,{s},.METRE.)", .{prefix})});
        _ = try m.add("IFCPROJECT('project',$,$,$,$,$,$,(#{d}),#{d})", .{ m.context.?, units });
    }

    /// Six quadrilaterals around a box, facing outward. Bit 0 of a corner
    /// chooses its x from `hi`, bit 1 its y and bit 2 its z.
    pub const box_faces = [_][4]u8{ .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 } };

    /// A faceted solid over the corners of a box.
    pub fn brepOf(m: *Model, lo: V, hi: V, quads: []const [4]u8) !u32 {
        var corners: [8]V = undefined;
        for (&corners, 0..) |*p, i| p.* = .{ if (i & 1 == 0) lo[0] else hi[0], if (i & 2 == 0) lo[1] else hi[1], if (i & 4 == 0) lo[2] else hi[2] };
        var faces: [16][1][]const u8 = undefined;
        var bounds: [16][]const []const u8 = undefined;
        for (quads, faces[0..quads.len], bounds[0..quads.len]) |*quad, *face, *bound| {
            face.* = .{quad};
            bound.* = face;
        }
        return m.shell(&corners, bounds[0..quads.len]);
    }

    /// A faceted solid. The first bound of a face is its outline, the others
    /// are holes.
    pub fn shell(m: *Model, corners: []const V, faces: []const []const []const u8) !u32 {
        var points: [16]u32 = undefined;
        for (corners, points[0..corners.len]) |p, *id| id.* = try m.point(p);
        var ids: [16]u32 = undefined;
        for (faces, ids[0..faces.len]) |face, *id| {
            var bounds: [4]u32 = undefined;
            for (face, bounds[0..face.len], 0..) |ring, *bound, i| {
                var loop: [16]u32 = undefined;
                for (ring, loop[0..ring.len]) |corner, *point_id| point_id.* = points[corner];
                bound.* = try m.add("{s}(#{d},.T.)", .{ if (i == 0) "IFCFACEOUTERBOUND" else "IFCFACEBOUND", try m.list("IFCPOLYLOOP", loop[0..ring.len]) });
            }
            id.* = try m.list("IFCFACE", bounds[0..face.len]);
        }
        return m.add("IFCFACETEDBREP(#{d})", .{try m.list("IFCCLOSEDSHELL", ids[0..faces.len])});
    }

    /// An extrusion along z.
    pub fn box(m: *Model, lo: V, hi: V) !u32 {
        const at = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, lo[2] })});
        return m.sweep(at, .{ hi[0] - lo[0], hi[1] - lo[1] }, .{ 0, 0, 1 }, hi[2] - lo[2]);
    }

    /// A rectangle around a placement, swept along any direction from it.
    pub fn sweep(m: *Model, at: u32, size: [2]f64, along: V, depth: f64) !u32 {
        const profile = try m.add("IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{d:.15},{d:.15})", .{ size[0], size[1] });
        return m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#{d},{d:.15})", .{ profile, at, try m.direction(along), depth });
    }

    /// A round rod.
    pub fn rod(m: *Model, from: V, to: V, radius: f64) !u32 {
        const line = try m.polyline(&.{ try m.point(from), try m.point(to) });
        return m.add("IFCSWEPTDISKSOLID(#{d},{d:.15},$,$,$)", .{ line, radius });
    }

    /// A cylinder along z, as the revolution of a rectangle that starts at the
    /// top of its axis.
    pub fn revolution(m: *Model, at: V, radius: f64, height: f64, angle: f64) !u32 {
        const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{try m.rectangle(.{ 0, height }, .{ radius, 0 })});
        const position = try m.placement(at, .{ 0, -1, 0 }, .{ 1, 0, 0 });
        const axis = try m.add("IFCAXIS1PLACEMENT(#2,#{d})", .{try m.direction(.{ 0, 1, 0 })});
        return m.add("IFCREVOLVEDAREASOLID(#{d},#{d},#{d},{d:.15})", .{ profile, position, axis, angle });
    }

    pub fn direction(m: *Model, d: V) !u32 {
        return m.add("IFCDIRECTION(({d:.15},{d:.15},{d:.15}))", .{ d[0], d[1], d[2] });
    }

    pub fn brep(m: *Model, lo: V, hi: V) !u32 {
        return m.brepOf(lo, hi, &box_faces);
    }

    /// A closed outline in the plane of a profile.
    pub fn rectangle(m: *Model, lo: [2]f64, hi: [2]f64) !u32 {
        var points: [5]u32 = undefined;
        for (points[0..4], [_][2]f64{ lo, .{ hi[0], lo[1] }, hi, .{ lo[0], hi[1] } }) |*id, p| id.* = try m.add("IFCCARTESIANPOINT(({d:.15},{d:.15}))", .{ p[0], p[1] });
        points[4] = points[0];
        return m.polyline(&points);
    }

    pub fn halfSpace(m: *Model, origin: V, normal: V) !u32 {
        return m.add("IFCHALFSPACESOLID(#{d},.F.)", .{try m.plane(origin, normal)});
    }

    pub fn plane(m: *Model, origin: V, normal: V) !u32 {
        return m.add("IFCPLANE(#{d})", .{try m.placement(origin, normal, if (normal[0] != 0) v.cross(normal, .{ 0, 1, 1 }) else v.cross(normal, .{ 1, 0, 0 }))});
    }

    pub fn placement(m: *Model, origin: V, axis: V, x: V) !u32 {
        return m.add("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{ try m.point(origin), try m.direction(axis), try m.direction(x) });
    }

    pub fn boolean(m: *Model, op: Op, left: u32, right: u32) !u32 {
        return m.add("IFCBOOLEANRESULT(.{s}.,#{d},#{d})", .{ switch (op) {
            .join => "UNION",
            .intersect => "INTERSECTION",
            .subtract => "DIFFERENCE",
        }, left, right });
    }

    /// An item that a map moves.
    pub fn mapped(m: *Model, item: u32, by: V) !u32 {
        const shape = try m.add("IFCSHAPEREPRESENTATION(#{d},'Body','SolidModel',(#{d}))", .{ m.context.?, item });
        const map = try m.add("IFCREPRESENTATIONMAP(#3,#{d})", .{shape});
        return m.add("IFCMAPPEDITEM(#{d},#{d})", .{ map, try m.add("IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#{d},1.,$)", .{try m.point(by)}) });
    }

    /// A wall over one item, with an opening element per opening item.
    pub fn wall(m: *Model, item: u32, openings: []const u32) !u32 {
        return m.wallOf(&.{item}, openings);
    }

    pub fn wallOf(m: *Model, items: []const u32, openings: []const u32) !u32 {
        const host = try m.product("IFCWALL", m.wall_placement, items);
        for (openings) |opening| try m.open(host, opening);
        return host;
    }

    pub fn open(m: *Model, host: u32, opening: u32) !void {
        const element = try m.product("IFCOPENINGELEMENT", m.opening_placement, &.{opening});
        _ = try m.add("IFCRELVOIDSELEMENT('r',$,$,$,#{d},#{d})", .{ host, element });
    }

    pub fn product(m: *Model, comptime kind: []const u8, at: u32, items: []const u32) !u32 {
        const shape = m.next;
        try m.text.writer.print("#{d}=IFCSHAPEREPRESENTATION(", .{shape});
        if (m.context) |id| try m.text.writer.print("#{d}", .{id}) else try m.text.writer.writeAll("$");
        try m.text.writer.writeAll(",'Body','SolidModel',(");
        for (items, 0..) |id, i| try m.text.writer.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
        try m.text.writer.writeAll("));\n");
        m.next += 1;
        const definition = try m.add("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}))", .{shape});
        return m.add(kind ++ "('p',$,$,$,$,#{d},#{d},$,$)", .{ at, definition });
    }

    /// `moment` is the volume times the x of its middle.
    pub const Result = struct { volume: f64 = 0, moment: f64 = 0, triangles: usize = 0, outcome: geom.diagnostic.Outcome, reason: ?geom.diagnostic.Reason = null, detail: ?geom.diagnostic.Detail = null, second: ?geom.diagnostic.Detail = null, sub_id: u64 = 0 };

    /// The finished model, which the caller frees.
    pub fn parse(m: *Model) !File {
        const source = try std.mem.concat(testing.allocator, u8, &.{ m.text.written(), "ENDSEC;\nEND-ISO-10303-21;\n" });
        defer testing.allocator.free(source);
        return geom.step_parser.parseBytes(testing.allocator, source, "model.ifc");
    }

    /// Prepares one product, strictly unless `mode` says otherwise, and checks
    /// that its mesh is closed.
    pub fn prepare(m: *Model, id: u32, mode: @FieldType(geom.diagnostic.Report, "mode")) !Result {
        const a = testing.allocator;
        var file = try m.parse();
        defer file.deinit();
        var context = try full.PreparationContext.init(a, &file);
        defer context.deinit();
        var records: [4]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = mode, .records = &records };
        const groups = (try full.walkElementGrouped(&context, &file, a, file.byId(id).?, .{ .diagnostics = &report }, false)) orelse try a.alloc(full.ItemMesh, 0);
        defer {
            for (groups) |*g| g.mesh.deinit();
            a.free(groups);
        }
        var result: Result = .{ .outcome = undefined };
        for (std.enums.values(geom.diagnostic.Outcome)) |outcome| {
            if (report.counts.products[@backingInt(outcome)] == 1) result.outcome = outcome;
        }
        if (report.details().len > 0) {
            const first = report.details()[0];
            result.reason = first.reason;
            result.detail = first.detail;
            result.sub_id = first.sub_id;
            for (report.details()[1..]) |record| if (result.second == null and record.detail != first.detail) {
                result.second = record.detail;
            };
        }
        for (groups) |group| {
            try expectClosed(group.mesh);
            result.volume += full.meshSignedVolume6(group.mesh) / 6;
            for (0..group.mesh.nt) |t| {
                var corners: [3]V = undefined;
                for (&corners, group.mesh.tris[3 * t ..][0..3]) |*p, i| for (p, group.mesh.verts[3 * i ..][0..3]) |*x, y| {
                    x.* = y;
                };
                result.moment += v.dot(corners[0], v.cross(corners[1], corners[2])) / 6 * (corners[0][0] + corners[1][0] + corners[2][0]) / 4;
            }
            result.triangles += group.mesh.nt;
        }
        return result;
    }

    pub fn expect(m: *Model, id: u32, volume: f64) !Result {
        const result = try m.prepare(id, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, result.outcome);
        try testing.expectApproxEqRel(volume, result.volume, 1e-5);
        return result;
    }
};

fn expectClosed(mesh: geom.MeshType) !void {
    var edges: std.AutoHashMapUnmanaged([2][3]u32, i32) = .empty;
    defer edges.deinit(testing.allocator);
    for (0..mesh.nt) |t| for (0..3) |i| {
        var ends: [2][3]u32 = undefined;
        for (&ends, [_]usize{ i, (i + 1) % 3 }) |*end, corner| for (end, 0..) |*x, axis| {
            x.* = @bitCast(mesh.verts[3 * mesh.tris[3 * t + corner] + axis] + 0);
        };
        const forward = std.mem.order(u32, &ends[0], &ends[1]) == .lt;
        if (!forward) std.mem.swap([3]u32, &ends[0], &ends[1]);
        const entry = try edges.getOrPutValue(testing.allocator, ends, 0);
        entry.value_ptr.* += if (forward) 1 else -1;
    };
    var it = edges.valueIterator();
    while (it.next()) |sum| try testing.expectEqual(0, sum.*);
}
