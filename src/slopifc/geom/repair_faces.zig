//! The narrow repair-faces pass only splits warped, single-bound faces.
//! The extended repair-geometry pass also plans source corrections for
//! other shells, curves and solids. Both write a separate STEP document.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const patching = @import("repair_patch.zig");
const mapping = @import("mapping.zig");
const IfcFile = parser.IfcFile;
const indexed = @import("repair_indexed.zig");
const slivers = @import("repair_brep_slivers.zig");
const rings = @import("repair_rings.zig");
const Writer = std.Io.Writer;

pub const Result = struct {
    faces_split: usize = 0,
    triangles: usize = 0,
    lines_removed: usize = 0,
    seams: usize = 0,
    tips: usize = 0,
    advanced_records: usize = 0,
    rebuilt_shells: usize = 0,
    conics: usize = 0,
    open_rails: usize = 0,
    mirrors: usize = 0,
    islands: usize = 0,
    profile_closures: usize = 0,
    boundary: @import("repair_shell_boundary.zig").Stats = .{},
    hosts: usize = 0,
    cutters: usize = 0,
    openings: usize = 0,
    surface_records: usize = 0,
    surface: @import("repair_surface.zig").Stats = .{},
    indexed: indexed.Stats = .{},
    indexed_warp: @import("repair_indexed_warp.zig").Stats = .{},
    brep_diagonals: usize = 0,
    precision: f64,
};

// Coarsest explicit 3D precision so an unrelated, finer context cannot
// trigger a rewrite. Distances are measured in the original project units.
fn threshold(file: *const IfcFile) f64 {
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    var maximum: f64 = 0;
    while (contexts.next()) |context| {
        const dim = context.valueAt(2) orelse continue;
        if (dim != .integer or dim.integer != 3) continue;
        const value = (context.valueAt(3) orelse continue).asReal() orelse continue;
        if (std.math.isFinite(value)) maximum = @max(maximum, value);
    }
    return if (maximum > 0) maximum else 1e-5;
}

// A diagonal must be new in every shell using this face, including when
// two IFC point IDs describe the same position. Canonicalize signed zero.
const Key = [3]u64;
const Edge = [2]Key;
fn key(file: *const IfcFile, id: u64) ?Key {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 3) return null;
    var k: Key = undefined;
    for (&k, p.c) |*v, x| {
        if (!std.math.isFinite(x)) return null;
        v.* = if (x == 0) 0 else @bitCast(x);
    }
    return k;
}

fn edge(a: Key, b: Key) Edge {
    return if (std.mem.order(u64, &a, &b) == .lt) .{ a, b } else .{ b, a };
}

const Cut = struct {
    loop: u64,
    orientation: []const u8,
    triangles: []const [3]u32,
    compound: ?rings.Cut = null,
    uses: usize = 0,
    blocked: bool = false,
    trimmed: bool = false,
    seam_blocked: bool = false,
    extra: ?[]const u8 = null,
};

const Plan = struct {
    file: *const IfcFile,
    allocator: std.mem.Allocator,
    incoming: []const u32,
    extended: bool,
    cut_shells: std.ArrayList(u64) = .empty,
    thin_shells: std.ArrayList(u64) = .empty,
    sliver_eps: ?f64 = null,
    last: u64 = 0,
    expanded: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    patches: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    cuts: std.AutoHashMapUnmanaged(u64, Cut) = .empty,
    edges: std.AutoHashMapUnmanaged(Edge, u8) = .empty,
    result: Result,

    fn private(self: *const Plan, id: u64) bool {
        return self.incoming[self.file.rowById(id) orelse return false] == 1;
    }

    fn candidate(self: *Plan, face: u64, thin: *bool) !void {
        const file = self.file;
        if (self.cuts.contains(face)) return;
        const bounds = file.faceBoundRefsAt(face) orelse return;
        if (self.extended and (bounds.len != 1 or !self.private(bounds[0]))) {
            const cut = try rings.split(file, self.allocator, bounds, self.result.precision) orelse return;
            try self.cuts.put(self.allocator, face, .{ .loop = 0, .orientation = ".T.", .triangles = cut.triangles, .compound = cut });
            return;
        }
        if (bounds.len != 1 or !self.private(bounds[0])) return;
        const bound = file.byId(bounds[0]) orelse return;
        const outer = file.faceOuterBoundAt(bounds[0]);
        const loop = if (outer) |b| b.loop_ref else blk: {
            if (!bound.isType("IFCFACEBOUND") or bound.args.len != 2) return;
            break :blk bound.refIdAt(0) orelse return;
        };
        const orientation = if (outer) |b| b.orientation else bound.enumAt(1) orelse return;
        if (!std.ascii.eqlIgnoreCase(orientation, ".T.") and !std.ascii.eqlIgnoreCase(orientation, ".F.")) return;
        if (!self.private(loop)) return;
        const refs = file.polyLoopAt(loop) orelse return;
        if (refs.len == 3 and !thin.*) {
            thin.* = slivers.candidate(file, refs[0..3].*, self.sliver_eps orelse return);
            return;
        }
        if (refs.len < 4 or refs.len > 512) return;
        var buffer: [512][3]f64 = undefined;
        for (refs, 0..) |id, i| {
            const point = file.cartesianPointAt(id) orelse return;
            if (point.n != 3) return;
            buffer[i] = point.c;
        }
        const triangles = try mapping.splitWarpedRing(file.allocator, buffer[0..refs.len], self.result.precision) orelse {
            if (!self.extended or refs.len > 64 or @import("face_planarity.zig").deviation(buffer[0..refs.len], &.{}).lower_bound <= self.result.precision) return;
            const cut = try rings.split(file, self.allocator, bounds, self.result.precision) orelse return;
            try self.cuts.put(self.allocator, face, .{ .loop = 0, .orientation = ".T.", .triangles = cut.triangles, .compound = cut });
            return;
        };
        defer file.allocator.free(triangles);
        try self.cuts.put(self.allocator, face, .{
            .loop = loop,
            .orientation = orientation,
            .triangles = try self.allocator.dupe([3]u32, triangles),
        });
    }

    fn conflict(self: *Plan, k: Edge) !bool {
        const entry = try self.edges.getOrPut(self.file.allocator, k);
        if (entry.found_existing) return true;
        entry.value_ptr.* = 255;
        return false;
    }

    fn degree(self: *Plan, u: u64, v: u64) u8 {
        return self.edges.get(edge(key(self.file, u).?, key(self.file, v).?)) orelse 0;
    }

    // On a folded perimeter an extra tip can leave a long open edge
    // alongside an existing return edge. Only trim it if the three edge
    // counts all become two and the transverse offset is microscopic.
    fn trimFold(self: *Plan, group: rings.Cut) !?rings.Cut {
        const refs = group.refs;
        if (group.seam or refs.len != 5 or group.triangles.len != 3) return null;
        const vec = @import("vec.zig");
        const unit = @import("../units.zig").resolveLengthStrict(self.file) orelse return null;
        var tip: ?usize = null;
        for (refs, 0..) |id, i| {
            const prev = refs[(i + 4) % 5];
            const next = refs[(i + 1) % 5];
            const left = self.degree(prev, id);
            const right = self.degree(id, next);
            if (@min(left, right) != 1 or @max(left, right) != 3 or self.degree(prev, next) != 1) continue;
            const p = self.file.cartesianPointAt(id).?.c;
            const u = vec.sub(self.file.cartesianPointAt(prev).?.c, p);
            const v = vec.sub(self.file.cartesianPointAt(next).?.c, p);
            if (vec.dot(u, v) <= 0) continue;
            const span = @max(vec.length(u), vec.length(v));
            const off = vec.length(vec.cross(u, v)) / span;
            if (!(off * unit <= 1e-6 and off <= self.result.precision * 32 and off <= span * 1e-6)) continue;
            if (tip != null) return null;
            tip = i;
        }
        const skip = tip orelse return null;
        var pts: [4][3]f64 = undefined;
        var kept: [4]u64 = undefined;
        for (0..4) |i| {
            kept[i] = refs[(skip + i + 1) % 5];
            pts[i] = self.file.cartesianPointAt(kept[i]).?.c;
        }
        const tris = try mapping.splitWarpedRing(self.allocator, &pts, 0) orelse return null;
        for (tris[0], 0..) |u, i| {
            const v = tris[0][(i + 1) % 3];
            if (@max(u, v) - @min(u, v) != 2) continue;
            if (self.degree(kept[u], kept[v]) != 0) return null;
            // Reserve the affected edges at their new degrees. No later
            // trim in this shell may rely on the old incidence counts.
            const prev = refs[(skip + 4) % 5];
            const next = refs[(skip + 1) % 5];
            const tip_key = key(self.file, refs[skip]).?;
            for ([_]u64{ prev, next }) |adj| self.edges.getPtr(edge(key(self.file, adj).?, tip_key)).?.* -= 1;
            self.edges.getPtr(edge(key(self.file, prev).?, key(self.file, next).?)).?.* += 1;
            return .{ .refs = try self.allocator.dupe(u64, &kept), .triangles = tris, .internal = try self.allocator.dupe([2]u32, &.{.{ u, v }}) };
        }
        return null;
    }

    fn dropLines(self: *Plan, shell: parser.EntityInstance.EntityInstance) !void {
        const faces = shell.listAt(0) orelse return;
        if (faces.len < 2 or !self.private(shell.id)) return;
        var kept: std.ArrayList(u64) = .empty;
        defer kept.deinit(self.file.allocator);
        for (faces) |arg| {
            const face = arg.value.asRef() orelse return;
            if (self.private(face) and rings.collinear(self.file, face)) continue;
            try kept.append(self.file.allocator, face);
        }
        if (kept.items.len == 0 or kept.items.len == faces.len) return;
        self.result.lines_removed += faces.len - kept.items.len;
        try self.replaceList(shell.id, kept.items);
    }

    fn replaceList(self: *Plan, id: u64, refs: []const u64) !void {
        var buf = Writer.Allocating.init(self.allocator);
        try buf.writer.writeAll("((");
        for (refs, 0..) |ref, i| {
            if (i != 0) try buf.writer.writeByte(',');
            try buf.writer.print("#{d}", .{ref});
        }
        try buf.writer.writeAll("))");
        if (self.patches.contains(id)) return error.InvalidOptions;
        try self.patches.put(self.allocator, id, buf.written());
    }

    // Insert a contact into the opposite face as well. Otherwise a
    // notch creates T-junctions in a previously edge-paired shell.
    fn divideNeighbours(self: *Plan, face: u64, faces: []const parser.EntityInstance.Argument, group: rings.Cut) !bool {
        if (!self.private(face) or faces.len > 4096) return false;
        var arena = std.heap.ArenaAllocator.init(self.file.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var loops: std.AutoArrayHashMapUnmanaged(u64, []const u64) = .empty;
        const found = try a.alloc(bool, group.divisions.len);
        @memset(found, false);
        for (faces) |arg| {
            const other = arg.value.asRef().?;
            if (other == face) continue;
            const bounds = self.file.faceBoundRefsAt(other).?;
            for (bounds) |bid| {
                const loop = mapping.faceBoundAt(self.file, bid).?.loop_id;
                const refs = self.expanded.get(loop) orelse self.file.polyLoopAt(loop).?;
                var expanded: std.ArrayList(u64) = .empty;
                var start: usize = 0;
                for (refs, 0..) |u, i| {
                    const v = refs[(i + 1) % refs.len];
                    for (group.divisions, 0..) |d, which| {
                        if (!std.meta.eql(edge(key(self.file, u).?, key(self.file, v).?), edge(key(self.file, d.from).?, key(self.file, d.to).?))) continue;
                        if (!self.private(other) or !self.private(bid) or !self.private(loop) or self.cuts.contains(other) or self.patches.contains(loop)) return false;
                        try expanded.appendSlice(a, refs[start .. i + 1]);
                        const forward = std.meta.eql(key(self.file, u).?, key(self.file, d.from).?);
                        for (0..d.between.len) |k| try expanded.append(a, d.between[if (forward) k else d.between.len - 1 - k]);
                        start = i + 1;
                        if (found[which]) return false;
                        found[which] = true;
                        break;
                    }
                }
                if (start == 0) continue;
                try expanded.appendSlice(a, refs[start..]);
                try loops.put(a, loop, expanded.items);
            }
        }
        var claims: std.AutoHashMapUnmanaged(Edge, void) = .empty;
        for (found, group.divisions) |matched, d| {
            if (matched) continue;
            // Accept an opposite edge already split at these contacts.
            var u = d.from;
            for (0..d.between.len + 1) |i| {
                const v = if (i < d.between.len) d.between[i] else d.to;
                const segment = edge(key(self.file, u).?, key(self.file, v).?);
                if (self.edges.get(segment) != 1 or (try claims.getOrPut(a, segment)).found_existing) return false;
                u = v;
            }
        }
        // Only reserve the segments after all divisions have passed.
        // Two overlapping faces cannot both use the same opposite edge.
        var claimed = claims.keyIterator();
        while (claimed.next()) |segment| self.edges.getPtr(segment.*).?.* = 255;
        for (loops.keys(), loops.values()) |loop, refs| try self.expanded.put(self.allocator, loop, try self.allocator.dupe(u64, refs));
        return true;
    }

    // Alternate fan for a simple face when another face in the same
    // shell already uses the preferred diagonal. Every projected triangle
    // must have the same positive orientation as the original ring.
    fn otherFan(self: *Plan, refs: []const u64) !?[]const [3]u32 {
        if (refs.len > 64) return null;
        const vec = @import("vec.zig");
        var p: [64][3]f64 = undefined;
        for (refs, 0..) |id, i| p[i] = self.file.cartesianPointAt(id).?.c;
        const n = vec.newellUnitNormal(p[0..refs.len]) orelse return null;
        var tris: [62][3]u32 = undefined;
        attempts: for (0..refs.len) |i| {
            for (1..refs.len - 1) |j| {
                const u = (i + j) % refs.len;
                const v = (u + 1) % refs.len;
                if (j > 1 and self.degree(refs[i], refs[u]) != 0) continue :attempts;
                const area = vec.dot(n, vec.cross(vec.sub(p[u], p[i]), vec.sub(p[v], p[i])));
                if (!(area > 1e-18 and std.math.isFinite(area))) continue :attempts;
                tris[j - 1] = .{ @intCast(i), @intCast(u), @intCast(v) };
            }
            return try self.allocator.dupe([3]u32, tris[0 .. refs.len - 2]);
        }
        return null;
    }

    // A bridge written in both directions can be the same edge as a
    // neighbouring face. Express that hole explicitly, so adding a new
    // internal diagonal cannot make the shared edge non-manifold.
    fn separateSlit(self: *Plan, face: u64, group: rings.Cut) !void {
        if (!group.seam or group.divisions.len != 0 or !self.private(face)) return;
        const bounds = self.file.faceBoundRefsAt(face).?;
        const outer = mapping.faceBoundAt(self.file, bounds[0]).?;
        if (!outer.outer or !outer.forward or !self.private(bounds[0]) or !self.private(outer.loop_id)) return;
        const refs = self.file.polyLoopAt(outer.loop_id).?;
        const vec = @import("vec.zig");
        if (refs.len < 8 or refs.len > 64) return;
        var pts: [64][3]f64 = undefined;
        for (refs, 0..) |r, i| pts[i] = self.file.cartesianPointAt(r).?.c;
        const normal = vec.newellUnitNormal(pts[0..refs.len]) orelse return;
        for (0..refs.len) |i| {
            const start = (i + 1) % refs.len;
            for (3..refs.len - 4) |size| {
                const end = (start + size) % refs.len;
                if (!std.meta.eql(pts[start], pts[end]) or !std.meta.eql(pts[i], pts[(end + 1) % refs.len])) continue;
                var hole: [64]u64 = undefined;
                var points: [64][3]f64 = undefined;
                for (0..size) |j| {
                    hole[j] = refs[(start + j) % refs.len];
                    points[j] = pts[(start + j) % refs.len];
                }
                if (vec.dot(normal, vec.newellUnitNormal(points[0..size]) orelse continue) >= 0) continue;
                const m = refs.len - size - 2;
                var kept: [64]u64 = undefined;
                for (0..m) |j| kept[j] = refs[(end + 1 + j) % refs.len];
                try self.replaceList(outer.loop_id, kept[0..m]);
                self.last = std.math.add(u64, self.last, 2) catch return error.ValueOutOfRange;
                var replacement = Writer.Allocating.init(self.allocator);
                const w = &replacement.writer;
                try w.writeAll("((");
                for (bounds) |b| try w.print("#{d},", .{b});
                try w.print("#{d}));\n#{d}=IFCFACEBOUND(#{d},.T.);\n#{d}=IFCPOLYLOOP((", .{ self.last, self.last, self.last - 1, self.last - 1 });
                for (hole[0..size], 0..) |id, j| {
                    if (j != 0) try w.writeByte(',');
                    try w.print("#{d}", .{id});
                }
                try w.writeAll("))");
                try self.patches.put(self.allocator, face, replacement.written());
                self.result.seams += 1;
                return;
            }
        }
    }

    fn checkShell(self: *Plan, id: u64) !void {
        if (!self.private(id)) return;
        const file = self.file;
        const item = file.byId(id) orelse return;
        if (!item.isType("IFCCLOSEDSHELL") or item.args.len != 1) return;
        const faces = item.listAt(0) orelse return;
        var found = false;
        var thin = false;
        for (faces) |arg| {
            const face = arg.value.asRef() orelse return;
            try self.candidate(face, &thin);
            if (self.cuts.contains(face)) found = true;
        }
        // Preserve traversal order for shared faces. Most shells need
        // neither a second pass over their loops nor any output patches.
        if (thin) try self.thin_shells.append(self.allocator, id);
        if (!found) return;
        try self.cut_shells.append(self.allocator, id);
        self.edges.clearRetainingCapacity();
        for (faces) |arg| {
            const bounds = file.faceBoundRefsAt(arg.value.asRef().?) orelse return;
            for (bounds) |bound_id| {
                const bound = mapping.faceBoundAt(file, bound_id) orelse return;
                const refs = file.polyLoopAt(bound.loop_id) orelse return;
                if (refs.len < 3) return;
                var prev = key(file, refs[refs.len - 1]) orelse return;
                for (refs) |ref| {
                    const next = key(file, ref) orelse return;
                    const entry = try self.edges.getOrPutValue(file.allocator, edge(prev, next), 0);
                    entry.value_ptr.* +|= 1;
                    prev = next;
                }
            }
        }
        // Reserve new boundary segments before any other face chooses
        // a diagonal. An already subdivided neighbour owns its segments.
        if (self.extended) for (faces) |arg| {
            const cut = self.cuts.getPtr(arg.value.asRef().?) orelse continue;
            const group = cut.compound orelse continue;
            for (group.canceled) |pair| {
                const count = self.degree(group.refs[pair[0]], group.refs[pair[1]]);
                if (count == 3 or count > 4) {
                    cut.blocked = true;
                    cut.seam_blocked = true;
                }
            }
            for (group.divisions) |d| {
                var from = d.from;
                for (0..d.between.len + 1) |j| {
                    const to = if (j < d.between.len) d.between[j] else d.to;
                    _ = try self.edges.getOrPutValue(file.allocator, edge(key(file, from).?, key(file, to).?), 255);
                    from = to;
                }
            }
        };
        for (faces) |arg| {
            const cut = self.cuts.getPtr(arg.value.asRef().?) orelse continue;
            cut.uses += 1;
            if (cut.compound) |group| {
                if (self.private(arg.value.asRef().?)) {
                    if (try self.trimFold(group)) |new| {
                        cut.compound = new;
                        cut.triangles = new.triangles;
                        cut.trimmed = true;
                    }
                }
            }
            if (cut.compound) |group| {
                for (group.internal) |pair| {
                    const k = edge(key(file, group.refs[pair[0]]).?, key(file, group.refs[pair[1]]).?);
                    if (try self.conflict(k)) {
                        cut.blocked = true;
                    }
                }
                // Degree checks must use this shell's edges. The map is
                // reused for the next shell before applyShell runs.
                if (!cut.blocked and group.divisions.len != 0 and !try self.divideNeighbours(arg.value.asRef().?, faces, group)) {
                    cut.blocked = true;
                    cut.seam_blocked = true;
                }
                continue;
            }
            const refs = file.polyLoopAt(cut.loop).?;
            if (self.extended and self.private(arg.value.asRef().?) and refs.len <= 64) {
                test_cut: for (cut.triangles) |tri| {
                    for (tri, 0..) |a, i| {
                        const b = tri[(i + 1) % 3];
                        if (a >= b or a + 1 == b or (a == 0 and b + 1 == refs.len)) continue;
                        if (self.degree(refs[a], refs[b]) != 0) {
                            if (try self.otherFan(refs)) |tris| cut.triangles = tris;
                            break :test_cut;
                        }
                    }
                }
            }
            for (cut.triangles) |tri| {
                for (tri, 0..) |a, i| {
                    const b = tri[(i + 1) % 3];
                    // Internal edges occur twice, in opposite directions.
                    if (a >= b or a + 1 == b or (a == 0 and b + 1 == refs.len)) continue;
                    if (try self.conflict(edge(key(file, refs[a]).?, key(file, refs[b]).?))) cut.blocked = true;
                }
            }
        }
    }

    // The old outer and inner bounds may also be used by other faces.
    // Reuse private records, and clone shared ones without touching them.
    fn splitCompound(self: *Plan, face: u64, cut: *Cut, group: rings.Cut) !void {
        const bounds = self.file.faceBoundRefsAt(face).?;
        const a = self.allocator;
        var members = Writer.Allocating.init(a);
        var replacement = Writer.Allocating.init(a);
        const w = &replacement.writer;
        for (group.triangles, 0..) |t, i| {
            var pts = [3]u64{ group.refs[t[0]], group.refs[t[1]], group.refs[t[2]] };
            var reuse: ?u64 = null;
            if (i < bounds.len and self.private(bounds[i])) {
                const b = mapping.faceBoundAt(self.file, bounds[i]).?;
                if (self.private(b.loop_id)) {
                    if (!b.forward) std.mem.swap(u64, &pts[0], &pts[2]);
                    try self.patches.put(a, b.loop_id, try std.fmt.allocPrint(a, "((#{d},#{d},#{d}))", .{ pts[0], pts[1], pts[2] }));
                    reuse = bounds[i];
                }
            }
            const bound = reuse orelse blk: {
                self.last = std.math.add(u64, self.last, 2) catch return error.ValueOutOfRange;
                break :blk self.last;
            };
            if (i > 0) {
                self.last = std.math.add(u64, self.last, 1) catch return error.ValueOutOfRange;
                try members.writer.print(",#{d}", .{self.last});
                try w.print(";\n#{d}=IFCFACE", .{self.last});
            }
            try w.print("((#{d}))", .{bound});
            if (reuse == null) try w.print(";\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCPOLYLOOP((#{d},#{d},#{d}))", .{ bound, bound - 1, bound - 1, pts[0], pts[1], pts[2] });
        }
        cut.extra = members.written();
        try self.patches.put(a, face, replacement.written());
        self.result.faces_split += 1;
        self.result.triangles += group.triangles.len;
    }

    fn split(self: *Plan, cut: *Cut) !void {
        const refs = self.file.polyLoopAt(cut.loop).?;
        var members = Writer.Allocating.init(self.allocator);
        var replacement = Writer.Allocating.init(self.allocator);
        const w = &replacement.writer;
        for (cut.triangles, 0..) |tri, i| {
            if (i != 0) {
                self.last = std.math.add(u64, self.last, 3) catch return error.ValueOutOfRange;
                try members.writer.print(",#{d}", .{self.last});
                try w.print(";\n#{d}=IFCFACE((#{d}));\n#{d}=IFCFACEOUTERBOUND(#{d},{s});\n#{d}=IFCPOLYLOOP", .{
                    self.last, self.last - 1, self.last - 1, self.last - 2, cut.orientation, self.last - 2,
                });
            }
            try w.print("((#{d},#{d},#{d}))", .{ refs[tri[0]], refs[tri[1]], refs[tri[2]] });
        }
        cut.extra = members.written();
        try self.patches.put(self.allocator, cut.loop, replacement.written());
        self.result.faces_split += 1;
        self.result.triangles += cut.triangles.len;
    }

    fn applyShell(self: *Plan, id: u64) !void {
        if (!self.private(id)) return;
        const item = self.file.byId(id) orelse return;
        if (!item.isType("IFCCLOSEDSHELL") or item.args.len != 1) return;
        const faces = item.listAt(0) orelse return;
        var draft = Writer.Allocating.init(self.allocator);
        const w = &draft.writer;
        var written: usize = 0;
        for (faces, 0..) |arg, i| {
            const face = arg.value.asRef() orelse return;
            const cut = self.cuts.getPtr(face) orelse continue;
            // Every use must have passed checkShell. This excludes styles,
            // layers, other topology and saturated reference counts.
            const count = self.incoming[self.file.rowById(face).?];
            if (count >= 255 or count != cut.uses) continue;
            if (cut.blocked) {
                if (!cut.seam_blocked) if (cut.compound) |group| try self.separateSlit(face, group);
                continue;
            }
            if (cut.extra == null) {
                if (cut.compound) |group| {
                    if (group.seam) self.result.seams += 1;
                    if (cut.trimmed) self.result.tips += 1;
                    try self.splitCompound(face, cut, group);
                } else try self.split(cut);
            }
            if (written == 0) try w.writeAll("((");
            for (faces[written .. i + 1], written..) |entry, j| {
                if (j > 0) try w.writeByte(',');
                try w.print("#{d}", .{entry.value.asRef().?});
            }
            try w.writeAll(cut.extra.?);
            written = i + 1;
        }
        if (written == 0) return;
        for (faces[written..]) |entry| try w.print(",#{d}", .{entry.value.asRef().?});
        try w.writeAll("))");
        try self.patches.put(self.allocator, id, draft.written());
    }
};

/// Expects an eagerly parsed exchange file. The original bytes outside
/// changed argument lists are copied verbatim, including a UTF-8 BOM.
pub fn write(file: *const IfcFile, w: *Writer) !Result {
    return rewrite(file, w, false);
}

pub fn rewrite(file: *const IfcFile, w: *Writer, extended: bool) !Result {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    var arena = std.heap.ArenaAllocator.init(file.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var last: u64 = 0;
    const incoming = try patching.references(file, a, &last);
    var plan = Plan{
        .allocator = a,
        .extended = extended,
        .file = file,
        .incoming = incoming,
        .last = last,
        .result = .{ .precision = threshold(file) },
    };
    var removed: indexed.Removed = .empty;
    if (extended) {
        plan.result.indexed = try indexed.collect(file, a, incoming, &plan.patches, &removed);
        plan.result.indexed_warp = try @import("repair_indexed_warp.zig").collectRemoving(file, a, &plan.patches, &removed, &plan.last, incoming, plan.result.precision);
        var open = file.byType("IFCOPENSHELL");
        while (open.next()) |shell| try plan.dropLines(shell);
    }
    var solids = file.byType("IFCFACETEDBREP");
    defer plan.edges.deinit(file.allocator);
    if (extended and solids.count() != 0) plan.sliver_eps = slivers.tolerance(file);
    while (solids.next()) |solid| try plan.checkShell(solid.refIdAt(0) orelse continue);
    for (plan.cut_shells.items) |id| try plan.applyShell(id);
    var expansions = plan.expanded.iterator();
    while (expansions.next()) |e| try plan.replaceList(e.key_ptr.*, e.value_ptr.*);
    if (plan.sliver_eps) |eps| {
        plan.result.brep_diagonals = try slivers.collect(file, a, incoming, &plan.patches, &plan.result.seams, plan.thin_shells.items, eps);
    }
    var records: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    if (extended) {
        var changes: std.ArrayList(patching.Patch) = .empty;
        try @import("repair_attributes.zig").collect(file, a, &changes, &plan.last, incoming);
        plan.result.advanced_records = changes.items.len;
        var start = changes.items.len;
        try @import("repair_wedge.zig").collect(file, a, &changes, &plan.last);
        plan.result.rebuilt_shells = changes.items.len - start;
        start = changes.items.len;
        try @import("repair_closure.zig").collect(file, a, &changes, incoming);
        plan.result.conics = changes.items.len - start;
        plan.result.open_rails = try @import("repair_open_rail.zig").collect(file, a, &changes, incoming);
        plan.result.islands = try @import("repair_indexed_disjoint.zig").collect(file, a, &changes, &plan.last, incoming);
        plan.result.mirrors = try @import("repair_mirror.zig").collect(file, a, &changes, &plan.last, incoming);
        start = changes.items.len;
        try @import("repair_boolean.zig").collect(file, a, &changes, incoming);
        plan.result.hosts = changes.items.len - start;
        start = changes.items.len;
        try @import("repair_notch.zig").collect(file, a, &changes, incoming);
        // Each extended cutter has a new origin and sweep depth.
        plan.result.cutters = (changes.items.len - start) / 2;
        start = changes.items.len;
        try @import("repair_opening.zig").collect(file, a, &changes, incoming);
        plan.result.openings = changes.items.len - start;
        var next = std.math.add(u64, plan.last, 1) catch return error.ValueOutOfRange;
        start = changes.items.len;
        plan.result.surface = try @import("repair_surface.zig").collect(file, a, &changes, &next, incoming);
        plan.result.surface_records = changes.items.len - start;
        plan.result.profile_closures = try @import("repair_profile_closure.zig").collect(file, a, &changes, incoming);
        plan.result.boundary = try @import("repair_shell_boundary.zig").collect(file, a, &plan.patches, changes.items, &next, incoming);
        for (changes.items) |patch| {
            const text = std.mem.trim(u8, patch.replacement, " \n\r\t");
            if (!std.mem.endsWith(u8, text, ";") or file.rowById(patch.id) == null or plan.patches.contains(patch.id)) return error.InvalidOptions;
            const entry = try records.getOrPut(a, patch.id);
            if (entry.found_existing) return error.InvalidOptions;
            entry.value_ptr.* = text[0 .. text.len - 1];
        }
    }
    if (file.encoding == .utf8) try w.writeAll("\xef\xbb\xbf");
    var pos: usize = 0;
    for (file.ids.items, file.sources.items, 0..) |id, args, row| {
        const record = if (extended) records.get(id) else null;
        const drop = removed.contains(id);
        const change = if (drop) "" else record orelse plan.patches.get(id) orelse continue;
        const start = @intFromPtr(args.ptr) - @intFromPtr(file.source.ptr);
        // A correction may change the entity type. Find its label outside
        // comments, including when several records share one line.
        var begin = start;
        if (record != null or drop) {
            const prev = if (row == 0) 0 else @intFromPtr(file.sources.items[row - 1].ptr) - @intFromPtr(file.source.ptr) + file.sources.items[row - 1].len;
            var scan = @import("../parser/step_tokenizer.zig").StructuralScanner.init(file.source[0..start], prev);
            while (scan.nextTrusted()) |token| if (token.byte == '#') {
                begin = token.offset;
            };
            if (begin == start) return error.InvalidOptions;
        }
        try w.writeAll(file.source[pos..begin]);
        try w.writeAll(change);
        pos = start + args.len;
        if (drop) {
            // A private indexed face may not be left without its inverse
            // face-set use. Consume its terminator, even after a comment.
            var tail = @import("../parser/step_tokenizer.zig").StructuralScanner.init(file.source, pos);
            const end = tail.nextTrusted() orelse return error.InvalidOptions;
            if (end.byte != ';') return error.InvalidOptions;
            pos = end.offset + 1;
        }
    }
    try w.writeAll(file.source[pos..]);
    return plan.result;
}

test {
    _ = @import("repair_mirror.zig");
    _ = @import("repair_indexed_disjoint.zig");
    _ = @import("repair_indexed_warp.zig");
    _ = @import("repair_shell_boundary.zig");
    _ = @import("repair_profile_closure.zig");
}

fn fixture(comptime extra: []const u8) []const u8 {
    return "\xef\xbb\xbf" ++ @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCCARTESIANPOINT((1.,0.,0.));",
        "#3=IFCCARTESIANPOINT((1.,1.,0.125));",
        "#4=IFCCARTESIANPOINT((0.,1.,0.));",
        "#5=IFCPOLYLOOP((#1,#2,#3,#4));",
        "#6=IFCFACEOUTERBOUND(#5,.F.);",
        "#7=IFCFACE((#6));",
        "#8=IFCCLOSEDSHELL((#7));",
        "#9=IFCFACETEDBREP(#8);",
        "#10=IFCFOO('#5',/*#7*/#100);",
        extra,
    });
}

test "repair-faces splits a private warped ring and preserves points, orientation and dangling refs" {
    const a = std.testing.allocator;
    const source = comptime fixture("");
    var file = try parser.parseBytes(a, source, "input");
    defer file.deinit();
    var result = Writer.Allocating.init(a);
    defer result.deinit();
    const stats = try write(&file, &result.writer);
    try std.testing.expectEqual(1, stats.faces_split);
    try std.testing.expectEqual(2, stats.triangles);
    try std.testing.expect(std.mem.startsWith(u8, result.written(), "\xef\xbb\xbf"));
    var repaired = try parser.parseBytes(a, result.written(), "split");
    defer repaired.deinit();
    const members = repaired.byId(8).?.listAt(0).?;
    try std.testing.expectEqual(2, members.len);
    try std.testing.expectEqual(7, members[0].value.asRef().?);
    try std.testing.expectEqual(103, members[1].value.asRef().?);
    try std.testing.expect(repaired.byId(100) == null);
    for (1..5) |id| try std.testing.expectEqual(file.cartesianPointAt(id).?, repaired.cartesianPointAt(id).?);
    for (members) |member| {
        const bound = repaired.faceOuterBoundAt(repaired.faceBoundRefsAt(member.value.asRef().?).?[0]).?;
        try std.testing.expectEqualStrings(".F.", bound.orientation);
        try std.testing.expectEqual(3, repaired.polyLoopAt(bound.loop_ref).?.len);
    }
    var second = Writer.Allocating.init(a);
    defer second.deinit();
    try std.testing.expectEqual(0, (try write(&repaired, &second.writer)).faces_split);
    try std.testing.expectEqualStrings(result.written(), second.written());
}

test "repair-faces leaves shared topology, face styles and in-tolerance faces intact" {
    const a = std.testing.allocator;
    inline for (.{
        "#11=IFCSTYLEDITEM(#7,(),$);",
        "#11=IFCFACEBOUND(#5,.T.);",
        "#11=IFCFACE((#6));",
        "#11=IFCCLOSEDSHELL((#7));",
        "#11=IFCCARTESIANPOINT((1.,0.,-0.));#12=IFCPOLYLOOP((#11,#4,#1));#13=IFCFACEOUTERBOUND(#12,.T.);#14=IFCFACE((#13));#15=IFCCLOSEDSHELL((#7,#14));#16=IFCFACETEDBREP(#15);",
        "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Body',3,1.E-5,#1,$);#12=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.5,#1,$);",
        "#11=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.5,#1,$);",
    }) |extra| {
        const source = comptime fixture(extra);
        var file = try parser.parseBytes(a, source, "shared");
        defer file.deinit();
        var result = Writer.Allocating.init(a);
        defer result.deinit();
        try std.testing.expectEqual(0, (try write(&file, &result.writer)).faces_split);
        try std.testing.expectEqualStrings(source, result.written());
    }
}

test "repair-faces splits a face shared only by checked shells once" {
    const a = std.testing.allocator;
    const source = comptime fixture("#11=IFCCLOSEDSHELL((#7));#12=IFCFACETEDBREP(#11);");
    var file = try parser.parseBytes(a, source, "shared");
    defer file.deinit();
    var result = Writer.Allocating.init(a);
    defer result.deinit();
    try std.testing.expectEqual(1, (try write(&file, &result.writer)).faces_split);
    try std.testing.expectEqual(2, std.mem.count(u8, result.written(), "IFCCLOSEDSHELL((#7,#103))"));
}

fn windowFixture(comptime hole: []const u8, comptime extra: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((10.,0.,0.));",
        "#3=IFCCARTESIANPOINT((10.,6.,0.));#4=IFCCARTESIANPOINT((0.,6.,0.));",
        "#5=IFCPOLYLOOP((#1,#2,#3,#4));#6=IFCFACEOUTERBOUND(#5,.T.);",
        "#7=IFCFACE((#6,#16));#8=IFCCLOSEDSHELL((#7,#27));#9=IFCFACETEDBREP(#8);",
        hole,
        "#13=IFCCARTESIANPOINT((7.,4.,0.));#14=IFCCARTESIANPOINT((3.,4.,0.));",
        "#15=IFCPOLYLOOP((#11,#12,#13,#14));#16=IFCFACEBOUND(#15,.F.);",
        "#21=IFCCARTESIANPOINT((0.,0.,-1.));#22=IFCCARTESIANPOINT((10.,0.,-1.));",
        "#25=IFCPOLYLOOP((#2,#1,#21,#22));#26=IFCFACEOUTERBOUND(#25,.T.);#27=IFCFACE((#26));",
        extra,
    });
}

const contact = "#11=IFCCARTESIANPOINT((3.,0.,0.));#12=IFCCARTESIANPOINT((7.,0.,0.));";

fn checkWindow(bytes: []const u8, expected: f64, notch: bool) !void {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, bytes, "source");
    defer file.deinit();
    var buf = Writer.Allocating.init(a);
    defer buf.deinit();
    const stats = try rewrite(&file, &buf.writer, true);
    try std.testing.expectEqual(1, stats.faces_split);
    var fixed = try parser.parseBytes(a, buf.written(), "result");
    defer fixed.deinit();
    if (notch) try std.testing.expectEqualSlices(u64, &.{ 2, 12, 11, 1, 21, 22 }, fixed.polyLoopAt(25).?);
    var area: f64 = 0;
    const vec = @import("vec.zig");
    for (fixed.byId(8).?.listAt(0).?) |arg| {
        const face = arg.value.asRef().?;
        if (face == 27) continue;
        const bounds = fixed.faceBoundRefsAt(face).?;
        try std.testing.expectEqual(1, bounds.len);
        const bound = mapping.faceBoundAt(&fixed, bounds[0]).?;
        const refs = fixed.polyLoopAt(bound.loop_id).?;
        try std.testing.expectEqual(3, refs.len);
        var tri: [3][3]f64 = undefined;
        for (refs, &tri) |id, *p| p.* = fixed.cartesianPointAt(id).?.c;
        const twice = vec.cross(vec.sub(tri[1], tri[0]), vec.sub(tri[2], tri[0]))[2];
        try std.testing.expect(if (bound.forward) twice > 0 else twice < 0);
        area += @abs(twice) * 0.5;
    }
    try std.testing.expectApproxEqAbs(expected, area, 1e-10);
    var again = Writer.Allocating.init(a);
    defer again.deinit();
    _ = try rewrite(&fixed, &again.writer, true);
    try std.testing.expectEqualStrings(buf.written(), again.written());
}

test "repair-geometry preserves the void and winding of a warped face" {
    try checkWindow(comptime windowFixture("#11=IFCCARTESIANPOINT((3.,1.,0.01));#12=IFCCARTESIANPOINT((7.,1.,0.));", ""), 48, false);
}

test "repair-geometry splices a notch and splits the adjoining edge" {
    try checkWindow(comptime windowFixture(contact, ""), 44, true);
}

test "repair-geometry does not move nearby holes or split a shared neighbour" {
    inline for (.{
        windowFixture(contact, "#28=IFCFACEBOUND(#25,.F.);"),
        windowFixture("#11=IFCCARTESIANPOINT((3.,0.00000001,0.));#12=IFCCARTESIANPOINT((7.,0.00000001,0.));", ""),
        windowFixture("#11=IFCCARTESIANPOINT((3.,-1.,0.));#12=IFCCARTESIANPOINT((7.,1.,0.));", ""),
    }) |src| {
        var file = try parser.parseBytes(std.testing.allocator, src, "source");
        defer file.deinit();
        var buf = Writer.Allocating.init(std.testing.allocator);
        defer buf.deinit();
        _ = try rewrite(&file, &buf.writer, true);
        try std.testing.expectEqualStrings(src, buf.written());
    }
}

test "repair-geometry excludes collinear faces only from open shells" {
    const src = comptime fixture("#20=IFCCARTESIANPOINT((2.,0.,0.));#21=IFCPOLYLOOP((#1,#2,#20));#22=IFCFACEOUTERBOUND(#21,.T.);#23=IFCFACE((#22));#24=IFCOPENSHELL((#23,#7));#25=IFCSHELLBASEDSURFACEMODEL((#24));");
    var file = try parser.parseBytes(std.testing.allocator, src, "source");
    defer file.deinit();
    var buf = Writer.Allocating.init(std.testing.allocator);
    defer buf.deinit();
    const stats = try rewrite(&file, &buf.writer, true);
    try std.testing.expectEqual(1, stats.lines_removed);
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "IFCOPENSHELL((#7))") != null);
}

test "repair-geometry rejects a same-winding hole alongside a touching void" {
    const source = comptime @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((10.,0.,0.));",
        "#3=IFCCARTESIANPOINT((10.,10.,0.));#4=IFCCARTESIANPOINT((0.,10.,0.));",
        "#5=IFCPOLYLOOP((#1,#2,#3,#4));#6=IFCFACEOUTERBOUND(#5,.T.);",
        "#7=IFCCARTESIANPOINT((0.,0.,0.));#8=IFCCARTESIANPOINT((1.,3.,0.));",
        "#9=IFCCARTESIANPOINT((3.,1.,0.));#10=IFCPOLYLOOP((#7,#8,#9));",
        "#11=IFCFACEBOUND(#10,.T.);#12=IFCCARTESIANPOINT((6.,6.,0.));",
        "#13=IFCCARTESIANPOINT((8.,6.,0.));#14=IFCCARTESIANPOINT((8.,8.,0.));",
        "#15=IFCCARTESIANPOINT((6.,8.,0.));#16=IFCPOLYLOOP((#12,#13,#14,#15));",
        "#17=IFCFACEBOUND(#16,.T.);#18=IFCFACE((#6,#11,#17));",
        "#19=IFCCLOSEDSHELL((#18));#20=IFCFACETEDBREP(#19);",
    });
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, source, "touching");
    defer file.deinit();
    var buf = Writer.Allocating.init(a);
    defer buf.deinit();
    const stats = try rewrite(&file, &buf.writer, true);
    try std.testing.expectEqual(0, stats.faces_split);
    try std.testing.expectEqualStrings(source, buf.written());
}

fn dividedFixture(comptime other: bool) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCCARTESIANPOINT((10.,0.,0.));",
        "#3=IFCCARTESIANPOINT((10.,10.,0.));#4=IFCCARTESIANPOINT((0.,10.,0.));",
        "#5=IFCPOLYLOOP((#1,#2,#3,#4));#6=IFCFACEOUTERBOUND(#5,.T.);",
        "#7=IFCCARTESIANPOINT((5.,0.,0.));#8=IFCCARTESIANPOINT((4.,3.,0.));",
        "#9=IFCCARTESIANPOINT((6.,3.,0.));#10=IFCPOLYLOOP((#7,#8,#9));",
        "#11=IFCFACEBOUND(#10,.T.);#12=IFCFACE((#6,#11));",
        "#13=IFCCARTESIANPOINT((0.,0.,-5.));#14=IFCCARTESIANPOINT((10.,0.,-5.));",
        "#15=IFCPOLYLOOP((#2,#7,#1,#13,#14));#16=IFCFACEOUTERBOUND(#15,.T.);",
        "#17=IFCFACE((#16));",
        if (other) "#18=IFCCLOSEDSHELL((#12,#17,#30,#34));" else "#18=IFCCLOSEDSHELL((#12,#17));",
        if (other)
            "#20=IFCCARTESIANPOINT((12.,0.,0.));#21=IFCCARTESIANPOINT((12.,0.,10.));" ++
                "#22=IFCCARTESIANPOINT((0.,0.,10.));#23=IFCPOLYLOOP((#1,#20,#21,#22));" ++
                "#24=IFCFACEOUTERBOUND(#23,.T.);#25=IFCCARTESIANPOINT((4.,0.,3.));" ++
                "#26=IFCCARTESIANPOINT((6.,0.,3.));#27=IFCPOLYLOOP((#7,#25,#26));" ++
                "#28=IFCFACEBOUND(#27,.T.);#30=IFCFACE((#24,#28));" ++
                "#31=IFCCARTESIANPOINT((12.,-2.,0.));#32=IFCPOLYLOOP((#20,#7,#31));" ++
                "#33=IFCFACEOUTERBOUND(#32,.T.);#34=IFCFACE((#33));"
        else
            "",

        "#19=IFCFACETEDBREP(#18);",
    });
}

test "repair-geometry accepts an already divided adjacent edge only once" {
    inline for (.{ false, true }) |other| {
        const source = comptime dividedFixture(other);
        const a = std.testing.allocator;
        var file = try parser.parseBytes(a, source, "touching");
        defer file.deinit();
        var buf = Writer.Allocating.init(a);
        defer buf.deinit();
        const stats = try rewrite(&file, &buf.writer, true);
        try std.testing.expectEqual(1, stats.faces_split);
        try std.testing.expectEqual(1, std.mem.count(u8, buf.written(), "#15=IFCPOLYLOOP((#2,#7,#1,#13,#14))"));
    }
}

fn indexedFixture(comptime coords: []const u8, comptime more: []const u8, comptime members: []const u8, comptime extra: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-4,#2,$);",
        "#2=IFCAXIS2PLACEMENT3D(#3,$,$);#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(#5));",
        "#5=IFCPOLYGONALFACESET(#6,$,(#7,#8" ++ members ++ "),$);",
        "#6=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.)," ++ coords ++ "));",
        "#7=IFCINDEXEDPOLYGONALFACE((1,2,3))/* ; #100 */;#8=IFCINDEXEDPOLYGONALFACE((2,1,4));",
        more,
        extra,
    });
}

fn checkIndexed(source: []const u8, fins: usize, diagonals: usize) !void {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, source, "indexed");
    defer file.deinit();
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    _ = try write(&file, &out.writer);
    try std.testing.expectEqualStrings(source, out.written());
    var first = Writer.Allocating.init(a);
    defer first.deinit();
    const stats = try rewrite(&file, &first.writer, true);
    try std.testing.expectEqual(fins, stats.indexed.fins);
    try std.testing.expectEqual(diagonals, stats.indexed.diagonals);
    if (fins + diagonals == 0) return std.testing.expectEqualStrings(source, first.written());
    var fixed = try parser.parseBytes(a, first.written(), "fixed");
    defer fixed.deinit();
    try std.testing.expectEqual(2, fixed.byId(5).?.listAt(2).?.len);
    if (fins != 0) try std.testing.expect(fixed.byId(7) == null);
    if (diagonals != 0) {
        try std.testing.expectEqualStrings("((1,4,3))", fixed.sources.items[fixed.rowById(7).?]);
        try std.testing.expectEqualStrings("((4,2,3))", fixed.sources.items[fixed.rowById(8).?]);
    }
    var second = Writer.Allocating.init(a);
    defer second.deinit();
    _ = try rewrite(&fixed, &second.writer, true);
    try std.testing.expectEqualStrings(first.written(), second.written());
}

test "repair-geometry removes a private collinear fin only over a paired edge" {
    const xyz = "(0.5,0.,1.E-15),(0.,-1.,0.),(0.,0.,1.)";
    const third = "#9=IFCINDEXEDPOLYGONALFACE((1,2,5));";
    try checkIndexed(comptime indexedFixture(xyz, third, ",#9", ""), 1, 0);
    try checkIndexed(comptime indexedFixture(xyz, third, ",#9", "#10=IFCSTYLEDITEM(#7,(),$);"), 0, 0);
    try checkIndexed(comptime indexedFixture(xyz, third, ",#9", "#10=IFCINDEXEDCOLOURMAP(#5,$,#99,(1,1,1));"), 0, 0);
    try checkIndexed(comptime indexedFixture(xyz, third ++ "#11=IFCINDEXEDPOLYGONALFACE((3,4,5));", ",#9,#11", ""), 0, 0);
    try checkIndexed(comptime indexedFixture("(0.5,0.000002,0.),(0.,-1.,0.),(0.,0.,1.)", third, ",#9", ""), 0, 0);
}

test "repair-geometry preserves the perimeter and avoids duplicate diagonals, shared records and creases" {
    const flat = "(0.5,0.000003,0.),(0.5,-1.,0.)";
    try checkIndexed(comptime indexedFixture(flat, "", "", "#9=IFCSTYLEDITEM(#5,(),$);"), 0, 1);
    try checkIndexed(comptime indexedFixture(flat, "", "", "#9=IFCPOLYGONALFACESET(#6,$,(#7),$);"), 0, 0);
    try checkIndexed(comptime indexedFixture(flat, "#9=IFCINDEXEDPOLYGONALFACE((3,4,1));", ",#9", ""), 0, 0);
    try checkIndexed(comptime indexedFixture("(0.5,0.,0.000003),(0.5,-1.,0.)", "", "", ""), 0, 0);
    try checkIndexed(comptime indexedFixture("(0.5,0.00003,0.),(0.5,-1.,0.)", "", "", ""), 0, 0);
}

const StripCase = struct {
    adjacent: []const u8 = "#7,#4,#3,#2,#1",
    orientation: []const u8 = ".T.",
    members: []const u8 = "#12,#15,#18,#21",
    sample: []const u8 = "-0.00002",
    precision: []const u8 = "1.E-5",
    extra: []const u8 = "",
};

fn stripFixture(comptime case: StripCase) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((-0.00012,-0.00003,0.));",
        "#2=IFCCARTESIANPOINT((-0.00008," ++ case.sample ++ ",0.));",
        "#3=IFCCARTESIANPOINT((-0.00004,-0.00001,0.));",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
        "#5=IFCCARTESIANPOINT((0.,5.E-8,0.));",
        "#6=IFCCARTESIANPOINT((-0.00012,0.0001,0.));",
        "#7=IFCCARTESIANPOINT((0.0002,-0.00002,0.));",
        "#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ case.precision ++ ",#9,$);",
        "#9=IFCAXIS2PLACEMENT3D(#7,$,$);",
        "#10=IFCPOLYLOOP((#1,#2,#3,#4,#5,#6));",
        "#11=IFCFACEOUTERBOUND(#10,.T.);#12=IFCFACE((#11));",
        "#13=IFCPOLYLOOP((" ++ case.adjacent ++ "));",
        "#14=IFCFACEOUTERBOUND(#13," ++ case.orientation ++ ");#15=IFCFACE((#14));",
        "#16=IFCPOLYLOOP((#5,#4,#7));",
        "#17=IFCFACEOUTERBOUND(#16,.T.);#18=IFCFACE((#17));",
        "#19=IFCPOLYLOOP((#6,#5,#7));",
        "#20=IFCFACEOUTERBOUND(#19,.T.);#21=IFCFACE((#20));",
        "#22=IFCCONNECTEDFACESET((" ++ case.members ++ "));",
        "#23=IFCFACEBASEDSURFACEMODEL((#22));",
        "#24=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);#25=IFCUNITASSIGNMENT((#24));",
        "#26=IFCPROJECT('p',$,$,$,$,$,$,(#8),#25);",
        case.extra,
    });
}

fn checkStrip(comptime case: StripCase, samples: usize, tips: usize) !void {
    const source = comptime stripFixture(case);
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, source, "strip");
    defer file.deinit();
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    const stats = try rewrite(&file, &out.writer, true);
    try std.testing.expectEqual(samples, stats.surface.samples);
    try std.testing.expectEqual(tips, stats.surface.contracted);
    if (samples == 0) return std.testing.expectEqualStrings(source, out.written());
    var fixed = try parser.parseBytes(a, out.written(), "repaired strip");
    defer fixed.deinit();
    try std.testing.expectEqual(4 - tips, fixed.polyLoopAt(10).?.len);
    try std.testing.expectEqual(3, fixed.polyLoopAt(13).?.len);
    if (tips != 0) try std.testing.expectEqual(3, fixed.byId(22).?.listAt(0).?.len);
    var second = Writer.Allocating.init(a);
    defer second.deinit();
    _ = try rewrite(&fixed, &second.writer, true);
    try std.testing.expectEqualStrings(out.written(), second.written());
}

test "repair-geometry contracts only a closed strip tip within the declared precision" {
    try checkStrip(.{}, 2, 1);
    try checkStrip(.{ .adjacent = "#1,#2,#3,#4,#7", .orientation = ".F." }, 2, 1);
    try checkStrip(.{ .members = "#12,#15,#18" }, 2, 0);
    try checkStrip(.{ .precision = "1.E-7" }, 2, 0);
    try checkStrip(.{ .extra = "#27=IFCVERTEXPOINT(#5);" }, 2, 0);
}

test "repair-geometry keeps unmatched, curved and multiply used subdivisions" {
    try checkStrip(.{ .orientation = ".F." }, 0, 0);
    try checkStrip(.{ .members = "#12,#18,#21" }, 0, 0);
    try checkStrip(.{ .sample = "-0.000020000008" }, 0, 0);
    try checkStrip(.{ .extra = "#27=IFCVERTEXPOINT(#2);" }, 0, 0);
    const extra = "#27=IFCCARTESIANPOINT((-0.00008,-0.00002,0.));" ++
        "#28=IFCFACEOUTERBOUND(#29,.T.);#30=IFCFACE((#28));";
    try checkStrip(.{ .extra = extra ++ "#29=IFCPOLYLOOP((#27,#6,#7));", .members = "#12,#15,#18,#21,#30" }, 0, 0);
    try checkStrip(.{ .extra = extra ++ "#29=IFCPOLYLOOP((#1,#4,#7));", .members = "#12,#15,#18,#21,#30" }, 0, 0);
}

fn seamFixture(comptime middle: []const u8, comptime extra: []const u8, comptime orientation: []const u8, comptime reverse: bool) []const u8 {
    const wall = if (reverse) "#8,#3,#4,#5,#6" else "#6,#5,#4,#3,#8";
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,100.,0.));#2=IFCCARTESIANPOINT((0.,0.,0.));",
        "#3=IFCCARTESIANPOINT((0.002,0.015,0.));",
        "#4=IFCCARTESIANPOINT((" ++ middle ++ ",0.03,0.));",
        "#5=IFCCARTESIANPOINT((0.008,0.06,0.));#6=IFCCARTESIANPOINT((0.016,0.12,0.));",
        "#7=IFCCARTESIANPOINT((1.,5.,0.));#8=IFCCARTESIANPOINT((0.,0.,0.02));",
        "#10=IFCPOLYLOOP((#1,#2,#3));#11=IFCFACEOUTERBOUND(#10,.T.);#12=IFCFACE((#11));",
        "#13=IFCPOLYLOOP((#3,#2,#8));#14=IFCFACEOUTERBOUND(#13,.T.);#15=IFCFACE((#14));",
        "#16=IFCPOLYLOOP((#1,#3,#4,#5,#6,#7));#17=IFCFACEOUTERBOUND(#16,.T.);#18=IFCFACE((#17));",
        "#19=IFCPOLYLOOP((" ++ wall ++ "));#20=IFCFACEOUTERBOUND(#19," ++ orientation ++ ");#21=IFCFACE((#20));",
        "#22=IFCCLOSEDSHELL((#12,#15,#18,#21));#23=IFCFACETEDBREP(#22);",
        "#24=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);#25=IFCUNITASSIGNMENT((#24));",
        "#26=IFCPROJECT('p',$,$,$,$,$,$,(#27),#25);#27=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.01,$,$);",
        extra,
    });
}

test "repair-geometry extends both sides of a straight crease, leaving authored boundaries alone" {
    const a = std.testing.allocator;
    inline for (.{
        .{ "0.004", "", ".T.", false, true },
        .{ "0.004", "", ".F.", true, true },
        .{ "0.0041", "", ".T.", false, false },
        .{ "0.004", "#28=IFCVERTEXPOINT(#4);", ".T.", false, false },
        .{ "0.004", "", ".F.", false, false },
    }) |case| {
        const source = comptime seamFixture(case[0], case[1], case[2], case[3]);
        var file = try parser.parseBytes(a, source, "crease");
        defer file.deinit();
        var out = Writer.Allocating.init(a);
        defer out.deinit();
        const stats = try rewrite(&file, &out.writer, true);
        try std.testing.expectEqual(@as(usize, @intFromBool(case[4])), stats.seams);
        if (!case[4]) {
            try std.testing.expectEqualStrings(source, out.written());
        } else {
            var fixed = try parser.parseBytes(a, out.written(), "fixed crease");
            defer fixed.deinit();
            try std.testing.expectEqualSlices(u64, &.{ 1, 2, 5 }, fixed.polyLoopAt(10).?);
            try std.testing.expectEqualSlices(u64, &.{ 5, 2, 8 }, fixed.polyLoopAt(13).?);
            try std.testing.expectEqualSlices(u64, &.{ 5, 6, 7, 1 }, fixed.polyLoopAt(16).?);
            try std.testing.expectEqualSlices(u64, if (case[3]) &.{ 5, 6, 8 } else &.{ 8, 6, 5 }, fixed.polyLoopAt(19).?);
            var again = Writer.Allocating.init(a);
            defer again.deinit();
            _ = try rewrite(&fixed, &again.writer, true);
            try std.testing.expectEqualStrings(out.written(), again.written());
        }
    }
}
