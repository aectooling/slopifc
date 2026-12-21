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

    pub fn parse(w: *Writer) !IfcFile {
        const text = try std.fmt.allocPrint(w.a, "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
            "FILE_NAME('t','2026',('a'),('a'),'a','a','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n{s}ENDSEC;\nEND-ISO-10303-21;\n", .{w.text.items});
        return @import("../parser/parser.zig").parseBytes(w.a, text, "brep.ifc");
    }
};
