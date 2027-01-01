//! Restore the missing end of a rounded extrusion. Keep the representation
//! item (including its styling and all occurrences) and the old shell records.
//! Each new edge is shared by exactly two faces. A sloping cut through a
//! right circular cylinder is an ellipse with major radius r / cos(angle).
const std = @import("std");
const parser = @import("../parser/parser.zig");
const wedge = @import("advanced_wedge.zig");
const brep = @import("advanced_brep.zig");
const Work = @import("work.zig").Work;
const Quality = @import("curve_quality.zig").Resolved;
const vec = @import("vec.zig");
const Patch = @import("repair_patch.zig").Patch;
const V = vec.Vec3;
const A = std.mem.Allocator;
const File = parser.IfcFile;

const Builder = struct {
    last: u64,
    w: *std.Io.Writer,

    fn record(b: *Builder, comptime fmt: []const u8, args: anytype) !u64 {
        b.last = std.math.add(u64, b.last, 1) catch return error.ValueOutOfRange;
        try b.w.print("#{d}=" ++ fmt ++ ";\n", .{b.last} ++ args);
        return b.last;
    }

    fn real(x: f64, buffer: *[512]u8) ![]const u8 {
        const text = try std.fmt.bufPrint(buffer, "{d}", .{if (x == 0) 0 else x});
        if (std.mem.indexOfScalar(u8, text, '.') != null) return text;
        buffer[text.len] = '.';
        return buffer[0 .. text.len + 1];
    }

    fn triple(b: *Builder, comptime name: []const u8, p: V) !u64 {
        var bufs: [3][512]u8 = undefined;
        return b.record(name ++ "(({s},{s},{s}))", .{ try real(p[0], &bufs[0]), try real(p[1], &bufs[1]), try real(p[2], &bufs[2]) });
    }

    fn placement(b: *Builder, p: V, n: V, x: V) !u64 {
        return b.record("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{
            try b.triple("IFCCARTESIANPOINT", p), try b.triple("IFCDIRECTION", n), try b.triple("IFCDIRECTION", x),
        });
    }

    fn line(b: *Builder, p: V, d: V) !u64 {
        const dir = try b.triple("IFCDIRECTION", d);
        const v = try b.record("IFCVECTOR(#{d},1.)", .{dir});
        return b.record("IFCLINE(#{d},#{d})", .{ try b.triple("IFCCARTESIANPOINT", p), v });
    }

    fn edge(b: *Builder, from: u64, to: u64, curve: u64) !u64 {
        return b.record("IFCEDGECURVE(#{d},#{d},#{d},.T.)", .{ from, to, curve });
    }

    fn list(b: *Builder, comptime name: []const u8, ids: []const u64) !u64 {
        b.last = std.math.add(u64, b.last, 1) catch return error.ValueOutOfRange;
        try b.w.print("#{d}=" ++ name ++ "((", .{b.last});
        for (ids, 0..) |id, i| try b.w.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
        try b.w.writeAll("));\n");
        return b.last;
    }

    const Use = struct { u64, bool };
    fn face(b: *Builder, surface: u64, uses: []const Use) !u64 {
        var edges: [8]u64 = undefined;
        for (uses, 0..) |use, i| edges[i] = try b.record("IFCORIENTEDEDGE(*,*,#{d},{s})", .{ use[0], if (use[1]) ".T." else ".F." });
        const loop = try b.list("IFCEDGELOOP", edges[0..uses.len]);
        const bound = try b.record("IFCFACEOUTERBOUND(#{d},.T.)", .{loop});
        return b.record("IFCADVANCEDFACE((#{d}),#{d},.T.)", .{ bound, surface });
    }

    fn shell(b: *Builder, s: wedge.Sections) !?u64 {
        const axis = vec.scale(s.normal, -1);
        const cos = vec.dot(axis, s.top_normal);
        const major = vec.normalize(vec.sub(axis, vec.scale(s.top_normal, cos))) orelse return null;
        const across = vec.normalize(vec.cross(major, s.top_normal)) orelse return null;
        var buffers: [2][512]u8 = undefined;
        const r = try real(s.radius, &buffers[0]);
        const rx = try real(s.radius / cos, &buffers[1]);
        var upper: [8]V = undefined;
        var vertices: [2][8]u64 = undefined;
        var risers: [8]u64 = undefined;
        for (s.base, 0..) |p, i| {
            upper[i] = vec.add(p, vec.scale(axis, vec.dot(vec.sub(s.top_origin, p), s.top_normal) / cos));
            for ([_]V{ p, upper[i] }, 0..) |v, j| {
                vertices[j][i] = try b.record("IFCVERTEXPOINT(#{d})", .{try b.triple("IFCCARTESIANPOINT", v)});
            }
            risers[i] = try b.edge(vertices[0][i], vertices[1][i], try b.line(p, axis));
        }
        var faces: [10]u64 = undefined;
        var lower_edges: [8]Use = undefined;
        var upper_edges: [8]Use = undefined;
        for (s.base, 0..) |p, i| {
            const next = (i + 1) % 8;
            var surface: u64 = undefined;
            var lower_curve: u64 = undefined;
            var upper_curve: u64 = undefined;
            if (s.centres[i]) |c| {
                const centre = vec.add(c, vec.scale(axis, vec.dot(vec.sub(s.top_origin, c), s.top_normal) / cos));
                const frame = try b.placement(c, s.normal, across);
                surface = try b.record("IFCCYLINDRICALSURFACE(#{d},{s})", .{ frame, r });
                lower_curve = try b.record("IFCCIRCLE(#{d},{s})", .{ frame, r });
                const cut = try b.placement(centre, vec.scale(s.top_normal, -1), major);
                upper_curve = try b.record("IFCELLIPSE(#{d},{s},{s})", .{ cut, rx, r });
            } else {
                const tangent = vec.normalize(vec.sub(s.base[next], p)) orelse return null;
                const frame = try b.placement(p, vec.cross(tangent, s.normal), tangent);
                surface = try b.record("IFCPLANE(#{d})", .{frame});
                lower_curve = try b.line(p, tangent);
                upper_curve = try b.line(upper[i], vec.sub(upper[next], upper[i]));
            }
            const bottom = try b.edge(vertices[0][i], vertices[0][next], lower_curve);
            const top = try b.edge(vertices[1][i], vertices[1][next], upper_curve);
            lower_edges[i] = .{ bottom, true };
            upper_edges[7 - i] = .{ top, false };
            faces[i] = try b.face(surface, &.{ .{ bottom, false }, .{ risers[i], true }, .{ top, true }, .{ risers[next], false } });
        }
        faces[8] = try b.face(try b.record("IFCPLANE(#{d})", .{try b.placement(s.base[0], s.normal, across)}), &lower_edges);
        faces[9] = try b.face(try b.record("IFCPLANE(#{d})", .{try b.placement(s.top_origin, s.top_normal, major)}), &upper_edges);
        return try b.list("IFCCLOSEDSHELL", &faces);
    }
};

fn corrected(file: *const File, id: u64, a: A, last: *u64, metres: f64) !?[]const u8 {
    var work: Work = .{};
    var sections: wedge.Sections = undefined;
    const item = file.byId(id) orelse return null;
    _ = wedge.reconstruct(file, a, item, .identity(), null, &work, &sections) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    var buf = std.Io.Writer.Allocating.init(a);
    const w = &buf.writer;
    try w.writeAll("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n");
    const start = buf.written().len;
    var b = Builder{ .w = w, .last = last.* };
    const shell = try b.shell(sections) orelse return null;
    try w.print("#{d}=IFCADVANCEDBREP(#{d});", .{ id, shell });
    const end = buf.written().len;
    try w.writeAll("\nENDSEC;\nEND-ISO-10303-21;\n");
    var fixed = try parser.parseBytes(a, buf.written(), "wedge.ifc");
    defer fixed.deinit();
    for ([_]?f64{ null, 1e-4, 1e-5 }) |chord| {
        work = .{};
        const quality: ?Quality = if (chord) |c| .{ .chord_error = c / metres, .max_angle = 0.1, .max_segments = 4096 } else null;
        const mesh = brep.collect(&fixed, a, fixed.byId(id).?, .identity(), quality, &work) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        if (mesh == null or mesh.?.tris.len == 0) return null;
    }
    last.* = b.last;
    return buf.written()[start..end];
}

pub fn collect(file: *const File, allocator: A, patches: *std.ArrayList(Patch), last: *u64) !void {
    const metres = @import("../units.zig").resolveLengthStrict(file) orelse return;
    var solids = file.byType("IFCADVANCEDBREP");
    while (solids.next()) |solid| {
        const shell = file.refAt(solid, 0) orelse continue;
        if (!shell.isType("IFCCLOSEDSHELL") or (shell.listAt(0) orelse continue).len != 9) continue;
        var arena = std.heap.ArenaAllocator.init(file.allocator);
        defer arena.deinit();
        const text = try corrected(file, solid.id, arena.allocator(), last, metres) orelse continue;
        try patches.append(allocator, .{ .id = solid.id, .replacement = try allocator.dupe(u8, text) });
    }
}

test "repair-geometry restores an analytic end face without faceting the cylinders" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{@embedFile("../testing/advanced_wedge.ifc.txt")});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(a, src, "wedge.ifc");
    defer file.deinit();
    var last: u64 = 231;
    const text = try corrected(&file, 227, a, &last, 0.001) orelse return error.MissingRepair;
    try std.testing.expectEqual(10, std.mem.count(u8, text, "IFCADVANCEDFACE("));
    try std.testing.expectEqual(4, std.mem.count(u8, text, "IFCELLIPSE("));
    try std.testing.expectEqual(4, std.mem.count(u8, text, "IFCCIRCLE("));
    const saved = last;
    for ([_]u64{ 229, 231 }) |id| try std.testing.expect(try corrected(&file, id, a, &last, 0.001) == null);
    try std.testing.expectEqual(saved, last);
}
