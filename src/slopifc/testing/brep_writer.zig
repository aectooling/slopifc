//! Writes the STEP text of small advanced breps, so that a test can state a
//! solid as vertices, edges and faces instead of some hundred entity lines.
const std = @import("std");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const V = [3]f64;

pub const Writer = struct {
    /// An arena.
    a: std.mem.Allocator,
    text: std.ArrayListUnmanaged(u8) = .empty,
    last: u64 = 0,

    pub fn put(w: *Writer, comptime format: []const u8, args: anytype) !u64 {
        w.last += 1;
        try w.text.appendSlice(w.a, try std.fmt.allocPrint(w.a, "#{d}=", .{w.last}));
        try w.text.appendSlice(w.a, try std.fmt.allocPrint(w.a, format, args));
        try w.text.appendSlice(w.a, ";\n");
        return w.last;
    }

    fn triple(w: *Writer, comptime name: []const u8, p: V) !u64 {
        return w.put(name ++ "(({e},{e},{e}))", .{ p[0], p[1], p[2] });
    }

    pub fn point(w: *Writer, p: V) !u64 {
        return w.triple("IFCCARTESIANPOINT", p);
    }

    pub fn vertex(w: *Writer, p: V) !u64 {
        return w.put("IFCVERTEXPOINT(#{d})", .{try w.point(p)});
    }

    pub fn frame(w: *Writer, origin: V, z: V, x: V) !u64 {
        return w.put("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{ try w.point(origin), try w.triple("IFCDIRECTION", z), try w.triple("IFCDIRECTION", x) });
    }

    /// The parenthesized references of a list of entities.
    pub fn refs(w: *Writer, ids: []const u64) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        for (ids, 0..) |id, i| try out.appendSlice(w.a, try std.fmt.allocPrint(w.a, "{s}#{d}", .{ if (i == 0) "(" else ",", id }));
        try out.append(w.a, ')');
        return out.items;
    }

    pub fn polyline(w: *Writer, points: []const V) !u64 {
        const ids = try w.a.alloc(u64, points.len);
        for (points, ids) |p, *id| id.* = try w.point(p);
        return w.put("IFCPOLYLINE({s})", .{try w.refs(ids)});
    }

    /// One Bezier span.
    pub fn spline(w: *Writer, points: []const V) !u64 {
        const ids = try w.a.alloc(u64, points.len);
        for (points, ids) |p, *id| id.* = try w.point(p);
        return w.put("IFCBSPLINECURVEWITHKNOTS({d},{s},.UNSPECIFIED.,.F.,.F.,({d},{d}),(0.,1.),.UNSPECIFIED.)", .{ points.len - 1, try w.refs(ids), points.len, points.len });
    }

    pub fn edge(w: *Writer, from: u64, to: u64, curve: u64, same_sense: bool) !i64 {
        return @intCast(try w.put("IFCEDGECURVE(#{d},#{d},#{d},{s})", .{ from, to, curve, if (same_sense) ".T." else ".F." }));
    }

    pub fn straight(w: *Writer, from: u64, to: u64, p: V, q: V) !i64 {
        return w.edge(from, to, try w.polyline(&.{ p, q }), true);
    }

    /// Each loop lists its edges; a negative edge is walked backwards.
    pub fn face(w: *Writer, surface: u64, same_sense: bool, loops: []const []const i64) !u64 {
        const bounds = try w.a.alloc(u64, loops.len);
        for (loops, bounds, 0..) |ring, *bound, i| bound.* = try w.boundary(ring, i == 0, true);
        return w.bounded(surface, same_sense, bounds);
    }

    pub fn boundary(w: *Writer, ring: []const i64, outer: bool, orientation: bool) !u64 {
        const edges = try w.a.alloc(u64, ring.len);
        for (ring, edges) |signed, *id| id.* = try w.put("IFCORIENTEDEDGE(*,*,#{d},{s})", .{ @abs(signed), if (signed > 0) ".T." else ".F." });
        const loop = try w.put("IFCEDGELOOP({s})", .{try w.refs(edges)});
        return w.put("{s}(#{d},{s})", .{ if (outer) "IFCFACEOUTERBOUND" else "IFCFACEBOUND", loop, if (orientation) ".T." else ".F." });
    }

    pub fn bounded(w: *Writer, surface: u64, same_sense: bool, bounds: []const u64) !u64 {
        return w.put("IFCADVANCEDFACE({s},#{d},{s})", .{ try w.refs(bounds), surface, if (same_sense) ".T." else ".F." });
    }

    pub fn plane(w: *Writer, normal: V, x: V, origin: V) !u64 {
        return w.put("IFCPLANE(#{d})", .{try w.frame(origin, normal, x)});
    }

    pub fn brep(w: *Writer, faces: []const u64) !u64 {
        return w.put("IFCADVANCEDBREP(#{d})", .{try w.put("IFCCLOSEDSHELL({s})", .{try w.refs(faces)})});
    }

    pub fn box(w: *Writer, lo: V, size: V) !u64 {
        var p: [8]V = undefined;
        var v: [8]u64 = undefined;
        for (&p, &v, 0..) |*corner, *id, i| {
            for (corner, lo, size, 0..) |*x, from, length, axis| x.* = from + if (i >> @intCast(axis) & 1 == 1) length else 0;
            id.* = try w.vertex(corner.*);
        }
        // Around each face, seen from outside: x, y and z, low and high.
        const rings = [6][4]u8{ .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 } };
        var edges: [8][8]i64 = @splat(@splat(0));
        var faces: [6]u64 = undefined;
        for (rings, &faces, 0..) |ring, *id, f| {
            var loop: [4]i64 = undefined;
            for (&loop, ring, 0..) |*edge_id, from, i| {
                const to = ring[(i + 1) % 4];
                if (edges[from][to] == 0) {
                    edges[from][to] = try w.straight(v[from], v[to], p[from], p[to]);
                    edges[to][from] = -edges[from][to];
                }
                edge_id.* = edges[from][to];
            }
            var normal: V = @splat(0);
            normal[f / 2] = if (f % 2 == 1) 1 else -1;
            var x: V = @splat(0);
            x[(f / 2 + 1) % 3] = 1;
            id.* = try w.face(try w.plane(normal, x, p[ring[0]]), true, &.{&loop});
        }
        return w.brep(&faces);
    }

    /// Three slabs of 2 mm by 0.5 m by 1 m, 42 km from their own origin, as a
    /// face set, an advanced brep and a swept area. Each appears in a product
    /// of its own and again in one that maps it by a quarter turn. There a
    /// binary32 step is 4 mm.
    pub const far_corner = V{ 42412.963, 36819.602, 78.003 };
    pub fn farSlabs(w: *Writer, precision: []const u8) ![6]u64 {
        const o = far_corner;
        const origin = try w.point(@splat(0));
        const axes = try w.put("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{origin});
        const model = try w.put("IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{s},#{d},$)", .{ precision, axes });
        const units = try w.put("IFCUNITASSIGNMENT((#{d}))", .{try w.put("IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)", .{})});
        _ = try w.put("IFCPROJECT('p',$,$,$,$,$,$,(#{d}),#{d})", .{ model, units });
        var rows: std.ArrayListUnmanaged(u8) = .empty;
        for (0..8) |i| try rows.appendSlice(w.a, try std.fmt.allocPrint(w.a, "{s}({e},{e},{e})", .{
            if (i == 0) "" else ",",                     o[0] + if (i & 1 != 0) @as(f64, 0.002) else 0,
            o[1] + if (i & 2 != 0) @as(f64, 0.5) else 0, o[2] + if (i & 4 != 0) @as(f64, 1) else 0,
        }));
        const middle = V{ o[0] + 0.001, o[1] + 0.25, o[2] };
        const items = [3]u64{
            try w.put("IFCTRIANGULATEDFACESET(#{d},$,.T.,((1,5,7),(1,7,3),(2,4,8),(2,8,6),(1,2,6),(1,6,5),(3,7,8),(3,8,4),(1,3,4),(1,4,2),(5,6,8),(5,8,7)),$)", .{
                try w.put("IFCCARTESIANPOINTLIST3D(({s}))", .{rows.items}),
            }),
            try w.box(o, .{ 0.002, 0.5, 1 }),
            try w.put("IFCFIXEDREFERENCESWEPTAREASOLID(#{d},$,#{d},$,$,#{d})", .{
                try w.put("IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.002,0.5)", .{}),
                try w.polyline(&.{ middle, .{ middle[0], middle[1], middle[2] + 1 } }),
                try w.triple("IFCDIRECTION", .{ 1, 0, 0 }),
            }),
        };
        const turn = try w.put("IFCCARTESIANTRANSFORMATIONOPERATOR3D(#{d},#{d},#{d},1.,$)", .{ try w.triple("IFCDIRECTION", .{ 0, 1, 0 }), try w.triple("IFCDIRECTION", .{ -1, 0, 0 }), origin });
        var products: [6]u64 = undefined;
        for (items, 0..) |item, i| {
            const shape = try w.put("IFCSHAPEREPRESENTATION(#{d},'Body',$,(#{d}))", .{ model, item });
            const map = try w.put("IFCREPRESENTATIONMAP(#{d},#{d})", .{ axes, shape });
            const mapped = try w.put("IFCMAPPEDITEM(#{d},#{d})", .{ map, turn });
            const again = try w.put("IFCSHAPEREPRESENTATION(#{d},'Body','MappedRepresentation',(#{d}))", .{ model, mapped });
            for ([_]u64{ shape, again }, 0..) |representation, k| products[2 * i + k] = try w.put("IFCBUILDINGELEMENTPROXY('slab {d}',$,$,$,$,$,#{d},$,$)", .{
                2 * i + k, try w.put("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}))", .{representation}),
            });
        }
        return products;
    }

    pub fn parse(w: *Writer) !IfcFile {
        const text = try std.fmt.allocPrint(w.a, "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
            "FILE_NAME('t','2026',('a'),('a'),'a','a','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n{s}ENDSEC;\nEND-ISO-10303-21;\n", .{w.text.items});
        return @import("../parser/parser.zig").parseBytes(w.a, text, "brep.ifc");
    }
};
