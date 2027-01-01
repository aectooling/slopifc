//! Opt-in corrections for shell faces whose boundary is not a simple ring.
//!
//! It removes parts of a boundary that enclose nothing: a point written twice
//! in a row, an edge that is walked out and back again, and a face with only
//! two distinct corners. No point moves, and every edge that another face
//! relies on keeps its use count.
//!
//! In an open shell, a planar ring that crosses itself once is also cut there
//! into two faces. Every source edge stays, in its own direction, and the
//! crossing becomes a corner of the neighbouring faces too. Only lobes with
//! opposite winding qualify: they lie side by side, and the even-odd and
//! nonzero rules agree on them. See repair_surface_pinch.zig for solids.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const mapping = @import("mapping.zig");
const patching = @import("repair_patch.zig");
const slivers = @import("repair_brep_slivers.zig");
const writePoint = @import("repair_surface.zig").writePoint;
const collinear = @import("repair_rings.zig").collinear;
const vec = @import("vec.zig");
const Allocator = std.mem.Allocator;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;
const V = [3]f64;
const Key = [3]u64;
const Patches = std.AutoHashMapUnmanaged(u64, []const u8);
const Uses = std.AutoHashMapUnmanaged([2]Key, i32);

const max_ring = 512;
/// Every pair of edges is compared, so look for crossings in short rings only.
const max_crossed = 128;

pub const Stats = struct {
    /// Loops written without repeated points or retraced edges.
    loops: usize = 0,
    /// Faces with two distinct corners, removed from closed shells.
    faces: usize = 0,
    /// Faces of open shells cut in two where their outline crosses itself.
    crossings: usize = 0,
};

/// Run after every other pass. `changes` holds their whole-record patches and
/// `patches` the argument patches; a shell that either one touches is left
/// for a second run. `next` is the next unused ID, before and after.
pub fn collect(file: *const IfcFile, arena: Allocator, patches: *Patches, changes: []const patching.Patch, next: *u64, incoming: []const u32) !Stats {
    const eps = slivers.tolerance(file) orelse return .{};
    var claimed: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (changes) |change| try claimed.put(arena, change.id, {});
    var job: Job = .{ .file = file, .arena = arena, .patches = patches, .claimed = &claimed, .next = next, .incoming = incoming, .eps = eps };
    for ([_][]const u8{ "IFCOPENSHELL", "IFCCLOSEDSHELL" }) |kind| {
        var shells = file.byType(kind);
        while (shells.next()) |shell| {
            if (!job.private(shell.id) or !job.repeats(shell)) continue;
            try job.mend(shell);
        }
    }
    return job.stats;
}

const Ring = struct {
    face: u64,
    bound: u64,
    loop: u64,
    /// The face has no other bounds.
    single: bool,
    forward: bool,
    /// Point IDs and positions in the direction of the face normal.
    refs: []u64,
    points: []V,
};

const Job = struct {
    file: *const IfcFile,
    arena: Allocator,
    patches: *Patches,
    claimed: *const std.AutoHashMapUnmanaged(u64, void),
    next: *u64,
    incoming: []const u32,
    eps: f64,
    stats: Stats = .{},

    fn private(self: *const Job, id: u64) bool {
        return self.incoming[self.file.rowById(id) orelse return false] == 1;
    }

    fn taken(self: *const Job, id: u64) bool {
        return self.claimed.contains(id) or self.patches.contains(id);
    }

    fn newId(self: *Job) !u64 {
        const id = self.next.*;
        self.next.* = std.math.add(u64, id, 1) catch return error.ValueOutOfRange;
        return id;
    }

    /// Cheap screen: does any loop repeat a point or turn straight back, or
    /// cross itself in an open shell?
    fn repeats(self: *const Job, shell: EntityInstance) bool {
        const faces = shell.listAt(0) orelse return false;
        const open = shell.isType("IFCOPENSHELL");
        var points: [max_crossed]V = undefined;
        for (faces) |arg| {
            const bounds = self.file.faceBoundRefsAt(arg.value.asRef() orelse return false) orelse return false;
            for (bounds) |id| {
                const bound = mapping.faceBoundAt(self.file, id) orelse return false;
                const refs = self.file.polyLoopAt(bound.loop_id) orelse return false;
                if (refs.len < 3) return false;
                const corners = bounds.len == 1 and refs.len > 3;
                const crossable = open and corners and refs.len <= max_crossed;
                // Most of the time goes into finding points. Look each up once.
                const first = position(self.file, refs[0]) orelse return false;
                const second = position(self.file, refs[1]) orelse return false;
                if (same(first, second)) return true;
                points[0..2].* = .{ first, second };
                var a = first;
                var b = second;
                for (refs[2..], 2..) |ref, i| {
                    const c = position(self.file, ref) orelse return false;
                    if (same(b, c) or (corners and folded(a, b, c, self.eps))) return true;
                    if (crossable) points[i] = c;
                    a = b;
                    b = c;
                }
                if (same(b, first)) return true;
                if (corners and (folded(a, b, first, self.eps) or folded(b, first, second, self.eps))) return true;
                if (crossable and crossing(points[0..refs.len], self.eps) != null) return true;
            }
        }
        return false;
    }

    /// Every bound of the shell, or null if anything in it is unusual.
    fn load(self: *const Job, a: Allocator, shell: EntityInstance) !?[]Ring {
        if (shell.args.len != 1 or self.claimed.contains(shell.id)) return null;
        const open = shell.isType("IFCOPENSHELL");
        // An open shell may already have lost its collinear faces.
        if (!open and self.patches.contains(shell.id)) return null;
        var rings: std.ArrayList(Ring) = .empty;
        for (shell.listAt(0) orelse return null) |arg| {
            const face = arg.value.asRef() orelse return null;
            if (self.taken(face)) return null;
            if (open and self.private(face) and collinear(self.file, face)) continue;
            const bounds = self.file.faceBoundRefsAt(face) orelse return null;
            for (bounds) |id| {
                const entity = self.file.byId(id) orelse return null;
                if (!entity.isType("IFCFACEBOUND") and !entity.isType("IFCFACEOUTERBOUND")) return null;
                const bound = mapping.faceBoundAt(self.file, id) orelse return null;
                const source = self.file.polyLoopAt(bound.loop_id) orelse return null;
                if (source.len < 3 or self.taken(id) or self.taken(bound.loop_id)) return null;
                const refs = try a.dupe(u64, source);
                if (!bound.forward) std.mem.reverse(u64, refs);
                const points = try a.alloc(V, refs.len);
                for (refs, points) |ref, *p| {
                    if (self.taken(ref)) return null;
                    p.* = position(self.file, ref) orelse return null;
                }
                try rings.append(a, .{ .face = face, .bound = id, .loop = bound.loop_id, .single = bounds.len == 1, .forward = bound.forward, .refs = refs, .points = points });
            }
        }
        return rings.items;
    }

    fn editable(self: *const Job, ring: Ring) bool {
        return self.private(ring.face) and self.private(ring.bound) and self.private(ring.loop);
    }

    /// Queue the loop if its points differ from the source.
    fn writeLoop(self: *Job, ring: Ring, refs: []const u64) !bool {
        if (std.mem.eql(u64, ring.refs, refs)) return false;
        var text = std.Io.Writer.Allocating.init(self.arena);
        try writeRefs(&text.writer, refs, ring.forward);
        try self.patches.put(self.arena, ring.loop, text.written());
        return true;
    }

    fn mend(self: *Job, shell: EntityInstance) !void {
        var scratch = std.heap.ArenaAllocator.init(self.file.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const rings = try self.load(a, shell) orelse return;
        var uses: Uses = .empty;
        var corners: u32 = 0;
        for (rings) |ring| corners +|= @intCast(ring.points.len);
        try uses.ensureTotalCapacity(a, corners);
        for (rings) |ring| try count(&uses, a, ring.points, 1);

        // First drop exact repeats. Faces left with two corners are removed
        // together, after which each of their edges must still be paired.
        const clean = try a.alloc([]usize, rings.len);
        var names: std.AutoHashMapUnmanaged(Key, u64) = .empty;
        var dropped: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var joins = false;
        for (rings, clean) |ring, *kept| {
            kept.* = try distinct(a, ring.points);
            if (kept.len == ring.refs.len) continue;
            if (kept.len < 3) {
                if (!ring.single or !self.editable(ring) or !shell.isType("IFCCLOSEDSHELL")) return;
                try dropped.put(a, ring.face, {});
                for (ring.points, ring.refs, 0..) |p, ref, i| {
                    for (ring.points[0..i], ring.refs[0..i]) |q, other| {
                        if (ref != other and same(p, q)) joins = true;
                    }
                }
                try count(&uses, a, ring.points, -1);
                // Its neighbours meet at both ends once it has gone.
                for (kept.*) |i| _ = try names.getOrPutValue(a, key(ring.points[i]), ring.refs[i]);
            }
            // Every loop must name a merged corner by the same record, or
            // the neighbours are no longer joined by their point IDs.
            for (ring.points, 0..) |p, i| {
                const next = (i + 1) % ring.points.len;
                if (same(p, ring.points[next]) and ring.refs[i] != ring.refs[next]) _ = try names.getOrPutValue(a, key(p), ring.refs[i]);
            }
        }
        // Faces that repeat the same record leave their neighbours joined by
        // ID already. Removing them gains nothing, and would wait for a second
        // run if another pass has changed this shell.
        if (dropped.count() != 0 and !joins) return;
        for (rings, clean) |ring, kept| {
            if (kept.len != 2) continue;
            const p = key(ring.points[kept[0]]);
            const q = key(ring.points[kept[1]]);
            if (uses.get(.{ p, q }) != 1 or uses.get(.{ q, p }) != 1) return;
        }

        const closed = shell.isType("IFCCLOSEDSHELL");
        var created: std.ArrayList([2]Key) = .empty;
        const finals = try a.alloc([]u64, rings.len);
        const shapes = try a.alloc([]V, rings.len);
        for (rings, clean) |ring, *kept| {
            if (!ring.single or kept.len <= 3 or kept.len > max_ring or !self.editable(ring)) continue;
            const shorter = try unfold(a, ring.points, kept.*, self.eps, &uses, &created) orelse continue;
            // Corners on both sides of a slit are neighbours now, or one.
            for (shorter) |i| for (ring.points, ring.refs) |p, ref| {
                if (same(p, ring.points[i]) and ref != ring.refs[i]) _ = try names.getOrPutValue(a, key(p), ring.refs[i]);
            };
            kept.* = shorter;
        }
        for (rings, clean, finals, shapes) |ring, kept, *final, *shape| {
            final.* = try a.alloc(u64, kept.len);
            shape.* = try a.alloc(V, kept.len);
            for (kept, final.*, shape.*) |i, *ref, *p| {
                ref.* = names.get(key(ring.points[i])) orelse ring.refs[i];
                p.* = ring.points[i];
            }
            if (kept.len >= 3 and !std.mem.eql(u64, final.*, ring.refs) and !self.editable(ring)) return;
        }

        // In a closed shell a new edge needs exactly one opposite, counted
        // after every ring has reached its final form.
        if (closed) for (created.items) |e| {
            if (uses.get(e) != 1 or uses.get(.{ e[1], e[0] }) != 1) return;
        };
        var members: std.ArrayList(u64) = .empty;
        for (shell.listAt(0).?) |arg| {
            const face = arg.value.asRef().?;
            if (!dropped.contains(face)) try members.append(a, face);
        }
        // Fewer than four faces cannot enclose anything.
        if (dropped.count() != 0 and members.items.len < 4) return;

        // All checks have passed. Nothing was queued before this point.
        for (rings, clean, finals) |ring, kept, final| {
            if (kept.len >= 3 and try self.writeLoop(ring, final)) self.stats.loops += 1;
        }
        if (!closed) return self.cutCrossings(a, shell, rings, finals, shapes, &uses);
        if (dropped.count() == 0) return;
        var text = std.Io.Writer.Allocating.init(self.arena);
        try writeRefs(&text.writer, members.items, true);
        try self.patches.put(self.arena, shell.id, text.written());
        self.stats.faces += dropped.count();
    }

    /// Cut each crossed ring in two. `finals` and `shapes` hold the IDs and
    /// positions of every ring as it is now.
    fn cutCrossings(self: *Job, a: Allocator, shell: EntityInstance, rings: []const Ring, finals: [][]u64, shapes: [][]V, uses: *const Uses) !void {
        var members: std.ArrayList(u64) = .empty;
        var records = std.Io.Writer.Allocating.init(a);
        const w = &records.writer;
        for (rings, 0..) |ring, r| {
            const points = shapes[r];
            if (!ring.single or !self.editable(ring) or points.len < 4 or points.len > max_crossed) continue;
            const cut = crossing(points, self.eps) orelse continue;
            // At most one other face may share each crossed edge. Find both
            // before changing anything.
            var sharers: [2]?[2]usize = .{ null, null };
            var valid = true;
            for (cut.edges, &sharers) |edge, *sharer| {
                const from = points[edge];
                const to = points[(edge + 1) % points.len];
                const back = uses.get(.{ key(to), key(from) }) orelse 0;
                if (uses.get(.{ key(from), key(to) }) != 1 or back > 1) valid = false;
                if (back == 0) continue;
                for (rings, shapes, 0..) |other, shape, o| for (shape, 0..) |p, k| {
                    if (!same(p, to) or !same(shape[(k + 1) % shape.len], from)) continue;
                    sharer.* = .{ o, k };
                    if (o == r or !other.single or !self.editable(other)) valid = false;
                    // Inserting the same corner twice would pinch the neighbour.
                    for (shape) |q| if (!(vec.distance(q, cut.at) > 100 * self.eps)) {
                        valid = false;
                        break;
                    };
                };
                // Another cut has already divided this edge.
                if (sharer.* == null) valid = false;
            }
            if (!valid) continue;
            if (sharers[0] != null and sharers[1] != null and sharers[0].?[0] == sharers[1].?[0]) continue;

            const id = try self.newId();
            const plain = try std.fmt.allocPrint(a, "{f}", .{PointRecord{ .id = id, .p = cut.at }});
            try w.writeAll(plain);
            for (sharers) |sharer| {
                const o, const k = sharer orelse continue;
                finals[o] = try std.mem.concat(a, u64, &.{ finals[o][0 .. k + 1], &.{id}, finals[o][k + 1 ..] });
                shapes[o] = try std.mem.concat(a, V, &.{ shapes[o][0 .. k + 1], &.{cut.at}, shapes[o][k + 1 ..] });
                _ = try self.writeLoop(rings[o], finals[o]);
            }
            const i, const j = cut.edges;
            const refs = finals[r];
            const lobes = [2][]u64{
                try std.mem.concat(a, u64, &.{ &.{id}, refs[i + 1 .. j + 1] }),
                try std.mem.concat(a, u64, &.{ &.{id}, refs[j + 1 ..], refs[0 .. i + 1] }),
            };
            const corners = [2][]V{
                try std.mem.concat(a, V, &.{ &.{cut.at}, points[i + 1 .. j + 1] }),
                try std.mem.concat(a, V, &.{ &.{cut.at}, points[j + 1 ..], points[0 .. i + 1] }),
            };
            // The larger lobe keeps the records of the face.
            const keep: usize = @intFromBool(vec.length(localNormal(corners[1])) > vec.length(localNormal(corners[0])));
            finals[r] = lobes[keep];
            shapes[r] = corners[keep];
            _ = try self.writeLoop(ring, finals[r]);
            const loop = try self.newId();
            const bound = try self.newId();
            const face = try self.newId();
            try w.print(";\n#{d}=IFCPOLYLOOP", .{loop});
            try writeRefs(w, lobes[1 - keep], true);
            try w.print(";\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}))", .{ bound, loop, face, bound });
            try members.append(a, face);
            self.stats.crossings += 1;
        }
        if (members.items.len == 0) return;
        // The list may already have lost its collinear faces.
        var text = std.Io.Writer.Allocating.init(self.arena);
        const t = &text.writer;
        if (self.patches.get(shell.id)) |list| {
            if (!std.mem.endsWith(u8, list, "))")) return error.InvalidOptions;
            try t.writeAll(list[0 .. list.len - 2]);
        } else for (shell.listAt(0).?, 0..) |arg, k| {
            try t.print("{s}#{d}", .{ if (k == 0) "((" else ",", arg.value.asRef().? });
        }
        for (members.items) |face| try t.print(",#{d}", .{face});
        try t.writeAll("))");
        try t.writeAll(records.written());
        try self.patches.put(self.arena, shell.id, text.written());
    }
};

/// A point as a further record of a patch, which ends without a semicolon.
const PointRecord = struct {
    id: u64,
    p: V,

    pub fn format(self: PointRecord, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buffer: [1280]u8 = undefined;
        var text = std.Io.Writer.fixed(&buffer);
        writePoint(&text, self.id, self.p) catch return error.WriteFailed;
        try w.print(";{s}", .{std.mem.trimEnd(u8, text.buffered(), ";")});
    }
};

fn position(file: *const IfcFile, id: u64) ?V {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 3) return null;
    for (p.c) |c| if (!std.math.isFinite(c)) return null;
    return p.c;
}

fn same(a: V, b: V) bool {
    // Neighbours often share some coordinates, which makes early exits slow.
    return @reduce(.And, @as(@Vector(3, f64), a) == @as(@Vector(3, f64), b));
}

/// Adding zero gives both signed zeros one key.
fn key(p: V) Key {
    return .{ @bitCast(p[0] + 0.0), @bitCast(p[1] + 0.0), @bitCast(p[2] + 0.0) };
}

fn writeRefs(w: *std.Io.Writer, refs: []const u64, forward: bool) !void {
    try w.writeAll("((");
    for (0..refs.len) |i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{refs[if (forward) i else refs.len - 1 - i]});
    }
    try w.writeAll("))");
}

/// Add or remove the directed edges of a ring. Repeated points have none.
fn count(uses: *Uses, a: Allocator, points: []const V, step: i32) !void {
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        if (same(p, q)) continue;
        (try uses.getOrPutValue(a, .{ key(p), key(q) }, 0)).value_ptr.* += step;
    }
}

/// Indices of a ring without consecutive repeats.
fn distinct(a: Allocator, points: []const V) ![]usize {
    var kept: std.ArrayList(usize) = .empty;
    for (points, 0..) |p, i| {
        if (kept.items.len == 0 or !same(points[kept.getLast()], p)) try kept.append(a, i);
    }
    while (kept.items.len > 1 and same(points[kept.items[0]], points[kept.getLast()])) kept.items.len -= 1;
    return kept.items;
}

/// At b the boundary turns back along the edge it arrived on. An edge shorter
/// than the tolerance is within it at any angle, so the angle counts as well.
fn folded(a: V, b: V, c: V, eps: f64) bool {
    const u = vec.sub(a, b);
    const v = vec.sub(c, b);
    const along = vec.dot(u, v);
    // Turns of more than 45 degrees, decided in one branch. The sign alone is
    // rounding noise at a right angle. Values that overflow go on.
    if (@intFromBool(along <= 0) | @intFromBool(along * along < 0.5 * vec.dot(u, u) * vec.dot(v, v)) != 0) return false;
    if (!(along > 0)) return false;
    const lu = vec.length(u);
    const lv = vec.length(v);
    const area = vec.length(vec.cross(u, v));
    return area <= eps * @max(lu, lv) and area <= 1e-6 * lu * lv;
}

fn perimeter(points: []const V) f64 {
    var total: f64 = 0;
    for (points, 0..) |p, i| total += vec.distance(p, points[(i + 1) % points.len]);
    return total;
}

/// Newell's sum relative to the first point, for models far from the origin.
fn localNormal(points: []const V) V {
    var normal: V = .{ 0, 0, 0 };
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        normal = vec.add(normal, vec.cross(vec.sub(p, points[0]), vec.sub(q, points[0])));
    }
    return normal;
}

/// Remove edges that are walked out and back. They may not be used by any
/// other face, and what remains must be one simple ring of the same area.
/// Updates `uses`, lists the new edges in `created` and returns the shorter
/// ring. Returns null without any change if the ring does not qualify.
fn unfold(a: Allocator, points: []const V, kept: []const usize, eps: f64, uses: *Uses, created: *std.ArrayList([2]Key)) !?[]usize {
    var left: std.ArrayList(usize) = .empty;
    try left.appendSlice(a, kept);
    var i: usize = 0;
    while (i < left.items.len) {
        const n = left.items.len;
        const before = points[left.items[(i + n - 1) % n]];
        const after = points[left.items[(i + 1) % n]];
        if (!same(before, points[left.items[i]]) and !folded(before, points[left.items[i]], after, eps)) {
            i += 1;
            continue;
        }
        if (n == 3) return null;
        _ = left.orderedRemove(i);
        // The neighbours have a new corner. Look at them again.
        i = 0;
    }
    if (left.items.len == kept.len) return null;
    const old = try a.alloc(V, kept.len);
    for (kept, old) |k, *p| p.* = points[k];
    const new = try a.alloc(V, left.items.len);
    for (left.items, new) |k, *p| p.* = points[k];

    const flat = try flatten(a, new, eps) orelse return null;
    if (!simple(flat)) return null;
    // Retraced edges add no area beyond their own width.
    const change = vec.length(vec.sub(localNormal(old), localNormal(new))) / 2;
    if (!(change <= eps * perimeter(old)) or !(vec.length(localNormal(new)) / 2 > eps * perimeter(new))) return null;

    // Compare how often, not just whether, each edge is used. An edge that
    // this ring gives up may not be used by another face in either direction.
    // A new one may have a single opposite, and nothing else.
    try count(uses, a, old, -1);
    var change_in: Uses = .empty;
    try count(&change_in, a, new, 1);
    try count(&change_in, a, old, -1);
    var own: Uses = .empty;
    try count(&own, a, new, 1);
    var valid = true;
    const before_count = created.items.len;
    var edges = change_in.iterator();
    while (edges.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        const e = entry.key_ptr.*;
        const back = [2]Key{ e[1], e[0] };
        const along = uses.get(e) orelse 0;
        const against = uses.get(back) orelse 0;
        if (entry.value_ptr.* < 0) {
            if (along != 0 or against != 0) valid = false;
        } else {
            if (own.get(e) != 1 or own.contains(back) or along != 0 or against > 1) valid = false;
            try created.append(a, e);
        }
    }
    if (!valid) created.items.len = before_count;
    try count(uses, a, if (valid) new else old, 1);
    return if (valid) left.items else null;
}

/// Project a planar ring along its dominant axis, or return null.
fn flatten(a: Allocator, points: []const V, eps: f64) !?[][2]f64 {
    const flat = try a.alloc([2]f64, points.len);
    return if (flattenInto(points, eps, flat) != null) flat else null;
}

/// The same into `flat`. Returns the unit normal.
fn flattenInto(points: []const V, eps: f64, flat: [][2]f64) ?V {
    const normal = vec.areaUnitNormal(dominantNormal(points)) orelse return null;
    var k: usize = 0;
    for (1..3) |i| if (@abs(normal[i]) > @abs(normal[k])) {
        k = i;
    };
    for (points, flat[0..points.len]) |p, *q| {
        const d = vec.sub(p, points[0]);
        if (!(@abs(vec.dot(d, normal)) <= eps)) return null;
        q.* = .{ d[(k + 1) % 3], d[(k + 2) % 3] };
    }
    return normal;
}

/// The widest corner seen from the first point.
fn dominantNormal(points: []const V) V {
    var best: V = .{ 0, 0, 0 };
    for (points, 0..) |p, i| {
        const n = vec.cross(vec.sub(p, points[0]), vec.sub(points[(i + 1) % points.len], points[0]));
        if (vec.dot(n, n) > vec.dot(best, best)) best = n;
    }
    return best;
}

fn turn(a: [2]f64, b: [2]f64, c: [2]f64) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

/// No two separate edges touch or cross.
fn simple(p: []const [2]f64) bool {
    const n = p.len;
    for (0..n - 1) |i| {
        const a = p[i];
        const b = p[(i + 1) % n];
        for (i + 2..n) |j| {
            if (i == 0 and j == n - 1) continue;
            const c = p[j];
            const d = p[(j + 1) % n];
            if (apart(a, b, c, d)) continue;
            if (turn(a, b, c) * turn(a, b, d) <= 0 and turn(c, d, a) * turn(c, d, b) <= 0) return false;
        }
    }
    return true;
}

const Crossing = struct { edges: [2]usize, at: V };

/// The single point where a planar ring passes through itself, if that
/// divides it into two simple lobes with opposite winding. The lobes may
/// touch at a corner they share, but nowhere else.
fn crossing(points: []const V, eps: f64) ?Crossing {
    const n = points.len;
    std.debug.assert(n >= 4 and n <= max_crossed);
    var flat: [max_crossed][2]f64 = undefined;
    const normal = flattenInto(points, eps, &flat) orelse return null;
    // A fold along an edge is not a crossing.
    for (0..n) |i| {
        const b = flat[(i + 1) % n];
        if (!meetAtCorner(.{ flat[i], b }, .{ b, flat[(i + 2) % n] })) return null;
    }
    var found: ?Crossing = null;
    for (0..n - 2) |i| {
        for (i + 2..n) |j| {
            if (i == 0 and j == n - 1) continue;
            const a = flat[i];
            const b = flat[i + 1];
            const c = flat[j];
            const d = flat[(j + 1) % n];
            if (apart(a, b, c, d)) continue;
            const abc = turn(a, b, c);
            const abd = turn(a, b, d);
            const cda = turn(c, d, a);
            const cdb = turn(c, d, b);
            if (abc * abd > 0 or cda * cdb > 0) continue;
            if (abc * abd < 0 and cda * cdb < 0) {
                if (found != null) return null;
                const t = cda / (cda - cdb);
                found = .{ .edges = .{ i, j }, .at = vec.add(points[i], vec.scale(vec.sub(points[i + 1], points[i]), t)) };
                continue;
            }
            // Otherwise the two edges may only meet in an equal corner.
            if (!meetAtCorner(.{ a, b }, .{ c, d })) return null;
        }
    }
    const cut = found orelse return null;
    // Keep the new corner clear of the others by the file's precision.
    const clear = 100 * eps;
    for (points) |p| if (!(vec.distance(p, cut.at) > clear)) return null;
    const i, const j = cut.edges;
    // Two additional contacts can hide an overlap. One lobe may enter the
    // other at one shared corner and leave at the next without crossing an edge.
    var touched = false;
    for (flat[i + 1 .. j + 1]) |p| for (j + 1..i + n + 1) |k| {
        const q = flat[k % n];
        if (p[0] != q[0] or p[1] != q[1]) continue;
        if (touched) return null;
        touched = true;
    };
    var areas: [2]f64 = undefined;
    for (&areas, [2][2]usize{ .{ i + 1, j }, .{ j + 1, i + n } }) |*area, span| {
        var lobe: [max_crossed + 1]V = undefined;
        lobe[0] = cut.at;
        const size = span[1] - span[0] + 2;
        for (lobe[1..size], span[0]..) |*p, k| p.* = points[k % n];
        // A corner that one lobe visits twice could enclose a hole.
        for (lobe[0..size], 0..) |p, k| for (lobe[0..k]) |q| if (same(p, q)) return null;
        area.* = vec.dot(normal, localNormal(lobe[0..size])) / 2;
        if (!(@abs(area.*) > clear * perimeter(lobe[0..size]))) return null;
    }
    return if (areas[0] * areas[1] < 0) cut else null;
}

fn apart(a: [2]f64, b: [2]f64, c: [2]f64, d: [2]f64) bool {
    return @max(a[0], b[0]) < @min(c[0], d[0]) or @max(c[0], d[0]) < @min(a[0], b[0]) or
        @max(a[1], b[1]) < @min(c[1], d[1]) or @max(c[1], d[1]) < @min(a[1], b[1]);
}

/// The edges share an end, and do not run along each other from there.
fn meetAtCorner(e: [2][2]f64, f: [2][2]f64) bool {
    for (e, 0..) |p, i| for (f, 0..) |q, j| {
        if (p[0] != q[0] or p[1] != q[1]) continue;
        const u = [2]f64{ e[1 - i][0] - p[0], e[1 - i][1] - p[1] };
        const v = [2]f64{ f[1 - j][0] - p[0], f[1 - j][1] - p[1] };
        return u[0] * v[1] - u[1] * v[0] != 0 or u[0] * v[0] + u[1] * v[1] < 0;
    };
    return false;
}

// Tests go through the whole repair-geometry pass.

fn repair(source: []const u8, expected: Stats) ![]u8 {
    var file = try parser.parseBytes(std.testing.allocator, source, "boundary");
    defer file.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const result = try @import("repair_faces.zig").rewrite(&file, &out.writer, true);
    try std.testing.expectEqual(expected, result.boundary);
    return out.toOwnedSlice();
}

fn expectUntouched(source: []const u8) !void {
    const out = try repair(source, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(source, out);
}

const Measure = struct { volume: f64 = 0, area: f64 = 0, open: usize = 0, faces: usize = 0, shells: usize = 0 };

/// Measure every shell a solid or surface model uses. `open` counts directed
/// edges, by point ID, that do not have exactly one opposite in their shell.
fn measure(source: []const u8) !Measure {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, source, "measure");
    defer file.deinit();
    var result: Measure = .{};
    for ([_][]const u8{ "IFCOPENSHELL", "IFCCLOSEDSHELL" }) |kind| {
        var shells = file.byType(kind);
        while (shells.next()) |shell| {
            result.shells += 1;
            var edges: std.AutoHashMapUnmanaged([2]u64, i32) = .empty;
            defer edges.deinit(a);
            for (shell.listAt(0).?) |arg| {
                result.faces += 1;
                const bound = mapping.faceBoundAt(&file, file.faceBoundRefsAt(arg.value.asRef().?).?[0]).?;
                const refs = file.polyLoopAt(bound.loop_id).?;
                var points: [32]V = undefined;
                for (refs, 0..) |_, i| {
                    const u = refs[if (bound.forward) i else refs.len - 1 - i];
                    const v = refs[if (bound.forward) (i + 1) % refs.len else (2 * refs.len - 2 - i) % refs.len];
                    points[i] = position(&file, u).?;
                    (try edges.getOrPutValue(a, .{ u, v }, 0)).value_ptr.* += 1;
                }
                const normal = localNormal(points[0..refs.len]);
                result.area += vec.length(normal) / 2;
                result.volume += vec.dot(points[0], normal) / 6;
            }
            var it = edges.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != 1 or edges.get(.{ e.key_ptr[1], e.key_ptr[0] }) != 1) result.open += 1;
            }
        }
    }
    return result;
}

fn document(comptime body: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,$,$);",
        "#2=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#3=IFCUNITASSIGNMENT((#2));",
        "#4=IFCPROJECT('p',$,$,$,$,$,$,(#1),#3);",
        body,
    });
}

const square = "#10=IFCCARTESIANPOINT((0.,0.,0.));\n#11=IFCCARTESIANPOINT((9.,0.,0.));\n" ++
    "#12=IFCCARTESIANPOINT((9.,9.,0.));\n#13=IFCCARTESIANPOINT((0.,9.,0.));\n";

/// One ring in an open shell, with a second face if `other` is given.
fn sheet(comptime ring: []const u8, comptime points: []const u8, comptime other: []const u8) []const u8 {
    return document(square ++ points ++ "#20=IFCPOLYLOOP((" ++ ring ++ "));\n#21=IFCFACEOUTERBOUND(#20,.T.);\n#22=IFCFACE((#21));\n" ++
        (if (other.len == 0) "" else "#30=IFCPOLYLOOP((" ++ other ++ "));\n#31=IFCFACEOUTERBOUND(#30,.T.);\n#32=IFCFACE((#31));\n") ++
        "#40=IFCOPENSHELL((#22" ++ (if (other.len == 0) "" else ",#32") ++ "));\n#41=IFCSHELLBASEDSURFACEMODEL((#40));\n");
}

fn expectLoop(source: []const u8, loop: []const u8) !void {
    const first = try repair(source, .{ .loops = 1 });
    defer std.testing.allocator.free(first);
    const line = try std.fmt.allocPrint(std.testing.allocator, "#20=IFCPOLYLOOP(({s}));\n", .{loop});
    defer std.testing.allocator.free(line);
    try std.testing.expect(std.mem.indexOf(u8, first, line) != null);
    const second = try repair(first, .{});
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "repair-boundary removes a retraced slit and its repeated end" {
    const points = "#14=IFCCARTESIANPOINT((4.,0.,0.));\n#15=IFCCARTESIANPOINT((4.,5.,0.));\n#16=IFCCARTESIANPOINT((4.,5.,0.));\n";
    try expectLoop(comptime sheet("#10,#14,#15,#16,#16,#14,#11,#12,#13", points, ""), "#10,#14,#11,#12,#13");
}

test "repair-boundary removes a spike along an extended edge" {
    // #14 lies beyond #11 on the line through #10, within rounding.
    const points = "#14=IFCCARTESIANPOINT((40.,1.E-12,0.));\n#15=IFCCARTESIANPOINT((40.,1.E-12,0.));\n";
    try expectLoop(comptime sheet("#10,#14,#15,#11,#12", points, ""), "#10,#11,#12");
}

test "repair-boundary keeps retraced edges that carry meaning" {
    // The tip is wider than the file's precision allows.
    try expectUntouched(comptime sheet("#10,#14,#11,#12", "#14=IFCCARTESIANPOINT((40.,-0.001,0.));\n", ""));
    // Another face is attached to the spike.
    const points = "#14=IFCCARTESIANPOINT((40.,0.,0.));\n#15=IFCCARTESIANPOINT((40.,0.,7.));\n";
    try expectUntouched(comptime sheet("#10,#14,#11,#12", points, "#14,#11,#15"));
    // The ring also crosses itself away from the spike.
    try expectUntouched(comptime sheet("#10,#14,#11,#13,#12", "#14=IFCCARTESIANPOINT((40.,0.,0.));\n", ""));
    // A triangle this thin has no simple ring left.
    try expectUntouched(comptime sheet("#10,#11,#14", "#14=IFCCARTESIANPOINT((4.,1.E-12,0.));\n", ""));
}

/// A wedge whose sharp edge is written as a face of no width, as in
/// ISSUE_126_model.ifc. The corners there have two records each.
fn wedge(comptime collapsed: []const u8, comptime extra: []const u8) []const u8 {
    const rings = [_][]const u8{ "#12,#11,#10,#15", "#13,#14,#17,#16", "#10,#11,#14,#13", "#11,#12,#17,#14", "#15,#10,#13,#16", collapsed };
    comptime var text: []const u8 = "#10=IFCCARTESIANPOINT((0.,0.,0.));\n#11=IFCCARTESIANPOINT((8.,0.,0.));\n#12=IFCCARTESIANPOINT((8.,6.,0.));\n" ++
        "#13=IFCCARTESIANPOINT((0.,0.,2.));\n#14=IFCCARTESIANPOINT((8.,0.,2.));\n#15=IFCCARTESIANPOINT((8.,6.,0.));\n" ++
        "#16=IFCCARTESIANPOINT((8.,6.,2.));\n#17=IFCCARTESIANPOINT((8.,6.,2.));\n";
    comptime var faces: []const u8 = "";
    inline for (rings, 0..) |ring, i| {
        text = text ++ std.fmt.comptimePrint("#{d}=IFCPOLYLOOP(({s}));\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ 20 + i, ring, 30 + i, 20 + i, 40 + i, 30 + i });
        faces = faces ++ std.fmt.comptimePrint("{s}#{d}", .{ if (i == 0) "" else ",", 40 + i });
    }
    return document(text ++ "#50=IFCCLOSEDSHELL((" ++ faces ++ "));\n#51=IFCFACETEDBREP(#50);\n" ++ extra);
}

/// A box with one more face. `height` is that of the corner at (8, 6).
fn box(comptime collapsed: []const u8, comptime height: []const u8) []const u8 {
    const rings = [_][]const u8{ "#13,#12,#11,#10", "#14,#15,#16,#17", "#10,#11,#15,#14", "#11,#12,#16,#15", "#12,#13,#17,#16", "#13,#10,#14,#17", collapsed };
    comptime var text: []const u8 = "#10=IFCCARTESIANPOINT((0.,0.,0.));\n#11=IFCCARTESIANPOINT((8.,0.,0.));\n#12=IFCCARTESIANPOINT((8.,6.,0.));\n" ++
        "#13=IFCCARTESIANPOINT((0.,6.,0.));\n#14=IFCCARTESIANPOINT((0.,0.,2.));\n#15=IFCCARTESIANPOINT((8.,0.,2.));\n" ++
        "#16=IFCCARTESIANPOINT((8.,6.," ++ height ++ "));\n#17=IFCCARTESIANPOINT((0.,6.,2.));\n";
    comptime var faces: []const u8 = "";
    inline for (rings, 0..) |ring, i| {
        text = text ++ std.fmt.comptimePrint("#{d}=IFCPOLYLOOP(({s}));\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ 20 + i, ring, 30 + i, 20 + i, 40 + i, 30 + i });
        faces = faces ++ std.fmt.comptimePrint("{s}#{d}", .{ if (i == 0) "" else ",", 40 + i });
    }
    return document(text ++ "#50=IFCCLOSEDSHELL((" ++ faces ++ "));\n#51=IFCFACETEDBREP(#50);\n");
}

test "repair-boundary removes a face without width and joins its neighbours" {
    const source = comptime wedge("#12,#15,#16,#17", "");
    const first = try repair(source, .{ .loops = 4, .faces = 1 });
    defer std.testing.allocator.free(first);
    const m = try measure(first);
    try std.testing.expectEqual(@as(usize, 5), m.faces);
    // By ID, each edge now has exactly one opposite.
    try std.testing.expectEqual(@as(usize, 0), m.open);
    try std.testing.expectApproxEqAbs(@as(f64, 48), m.volume, 1e-12);
    const second = try repair(first, .{});
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "repair-boundary keeps a narrow face that has width or other users" {
    // A third record at a different height leaves three distinct corners.
    // Only the repeated points go; the face itself stays.
    const narrow = comptime wedge("#12,#15,#16,#18", "#18=IFCCARTESIANPOINT((8.,6.,1.));\n");
    const out = try repair(narrow, .{ .loops = 5 });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 6), (try measure(out)).faces);
    try expectUntouched(comptime wedge("#12,#15,#16,#17", "#60=IFCSTYLEDITEM(#45,(#61),$);\n"));
    try expectUntouched(comptime wedge("#12,#15,#16,#17", "#60=IFCFACETEDBREP(#50);\n"));
}

test "repair-boundary keeps faces that repeat one point record" {
    // As in ISSUE_102_M3D-CON-CD.ifc: #10 twice, then #11. Both neighbours
    // name the same records, so the shell is joined by ID with or without it.
    const collapsed = "#10,#10,#11";
    try expectUntouched(comptime box(collapsed, "2."));
    // The top is warped here, so the first run splits it and changes the
    // shell. The second run must not find the collapsed face then.
    const first = try repair(comptime box(collapsed, "2.5"), .{});
    defer std.testing.allocator.free(first);
    try std.testing.expect((try measure(first)).faces > 7);
    const second = try repair(first, .{});
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "repair-boundary never empties a closed shell" {
    // Every ring names one corner only.
    const face = "#20=IFCPOLYLOOP((#10,#11,#12));\n#21=IFCFACEOUTERBOUND(#20,.T.);\n#22=IFCFACE((#21));\n";
    const other = "#30=IFCPOLYLOOP((#12,#11,#10));\n#31=IFCFACEOUTERBOUND(#30,.T.);\n#32=IFCFACE((#31));\n";
    const points = "#10=IFCCARTESIANPOINT((1.,1.,1.));\n#11=IFCCARTESIANPOINT((1.,1.,1.));\n#12=IFCCARTESIANPOINT((1.,1.,1.));\n";
    try expectUntouched(comptime document(points ++ face ++ other ++ "#50=IFCCLOSEDSHELL((#22,#32));\n#51=IFCFACETEDBREP(#50);\n"));
}

test "repair-boundary needs an opposite for a new edge in a closed shell" {
    // The same spike that an open shell gives up. Nothing closes the new edge.
    const source = comptime document(square ++ "#14=IFCCARTESIANPOINT((40.,0.,0.));\n#20=IFCPOLYLOOP((#10,#14,#11,#12));\n" ++
        "#21=IFCFACEOUTERBOUND(#20,.T.);\n#22=IFCFACE((#21));\n#50=IFCCLOSEDSHELL((#22));\n#51=IFCFACETEDBREP(#50);\n");
    try expectUntouched(source);
}

test "repair-boundary keeps a corner next to a very short edge" {
    // The edge from #11 to #14 is half the tolerance long, at 84 degrees.
    try expectUntouched(comptime sheet("#10,#11,#14,#12", "#14=IFCCARTESIANPOINT((8.999999994774,4.97E-8,0.));\n", ""));
}

test "repair-boundary counts how often an edge is retraced" {
    // #14 is the middle of the edge from #10 to #11, which the ring uses
    // twice. Two other faces rely on both uses.
    const points = "#14=IFCCARTESIANPOINT((4.5,0.,0.));\n#15=IFCCARTESIANPOINT((0.,0.,7.));\n#16=IFCCARTESIANPOINT((0.,0.,-7.));\n";
    const ring = "#10,#11,#14,#10,#11,#12,#13";
    const source = comptime document(square ++ points ++ "#20=IFCPOLYLOOP((" ++ ring ++ "));\n#21=IFCFACEOUTERBOUND(#20,.T.);\n#22=IFCFACE((#21));\n" ++
        "#30=IFCPOLYLOOP((#11,#10,#15));\n#31=IFCFACEOUTERBOUND(#30,.T.);\n#32=IFCFACE((#31));\n" ++
        "#33=IFCPOLYLOOP((#11,#10,#16));\n#34=IFCFACEOUTERBOUND(#33,.T.);\n#35=IFCFACE((#34));\n" ++
        "#40=IFCOPENSHELL((#22,#32,#35));\n#41=IFCSHELLBASEDSURFACEMODEL((#40));\n");
    try expectUntouched(source);
    // On its own the same ring loses the extra lap.
    try expectLoopCorners(comptime sheet(ring, points, ""), 4);
}

fn expectLoopCorners(source: []const u8, corners: usize) !void {
    const out = try repair(source, .{ .loops = 1 });
    defer std.testing.allocator.free(out);
    var file = try parser.parseBytes(std.testing.allocator, out, "corners");
    defer file.deinit();
    try std.testing.expectEqual(corners, file.polyLoopAt(20).?.len);
}

test "repair-boundary joins both sides of a slit for the neighbours" {
    // The slit leaves from #14 and comes back to #16 at the same position.
    // The two neighbours each use one of them.
    const points = "#14=IFCCARTESIANPOINT((4.,0.,0.));\n#15=IFCCARTESIANPOINT((4.,5.,0.));\n#16=IFCCARTESIANPOINT((4.,0.,0.));\n#17=IFCCARTESIANPOINT((4.,0.,7.));\n";
    const source = comptime document(square ++ points ++ "#20=IFCPOLYLOOP((#10,#14,#15,#16,#11,#12,#13));\n#21=IFCFACEOUTERBOUND(#20,.T.);\n#22=IFCFACE((#21));\n" ++
        "#30=IFCPOLYLOOP((#14,#10,#17));\n#31=IFCFACEOUTERBOUND(#30,.T.);\n#32=IFCFACE((#31));\n" ++
        "#33=IFCPOLYLOOP((#11,#16,#17));\n#34=IFCFACEOUTERBOUND(#33,.T.);\n#35=IFCFACE((#34));\n" ++
        "#40=IFCOPENSHELL((#22,#32,#35));\n#41=IFCSHELLBASEDSURFACEMODEL((#40));\n");
    const out = try repair(source, .{ .loops = 2 });
    defer std.testing.allocator.free(out);
    var file = try parser.parseBytes(std.testing.allocator, out, "slit");
    defer file.deinit();
    const ring = file.polyLoopAt(20).?;
    try std.testing.expectEqual(@as(usize, 5), ring.len);
    const shared = ring[1];
    try std.testing.expect(std.mem.indexOfScalar(u64, file.polyLoopAt(30).?, shared) != null);
    try std.testing.expect(std.mem.indexOfScalar(u64, file.polyLoopAt(33).?, shared) != null);
}

// As in ISSUE_126_model.ifc: a strip whose end reaches into its own cap. The
// two also touch at #15. The crossing is at (9, 8).
const capped = "#10,#11,#12,#15,#16,#17,#18,#15";
const capped_points = "#14=IFCCARTESIANPOINT((0.,9.,1.));\n#15=IFCCARTESIANPOINT((0.,8.,0.));\n#16=IFCCARTESIANPOINT((0.,12.,0.));\n" ++
    "#17=IFCCARTESIANPOINT((12.,12.,0.));\n#18=IFCCARTESIANPOINT((12.,8.,0.));\n";

test "repair-boundary cuts a crossed face of an open shell in two" {
    // The neighbour stands on the crossed edge from #11 to #12.
    const source = comptime sheet(capped, capped_points, "#12,#11,#14");
    const first = try repair(source, .{ .crossings = 1 });
    defer std.testing.allocator.free(first);
    var file = try parser.parseBytes(std.testing.allocator, first, "cut");
    defer file.deinit();
    const faces = file.byId(40).?.listAt(0).?;
    try std.testing.expectEqual(@as(usize, 3), faces.len);
    // The source winds around each region once, in opposite directions.
    var areas: [2]f64 = undefined;
    var edges: usize = 0;
    for ([2]usize{ 0, 2 }, &areas) |f, *area| {
        const bound = mapping.faceBoundAt(&file, file.faceBoundRefsAt(faces[f].value.asRef().?).?[0]).?;
        const refs = file.polyLoopAt(bound.loop_id).?;
        var points: [16]V = undefined;
        for (refs, points[0..refs.len]) |ref, *p| p.* = position(&file, ref).?;
        const flat = (try flatten(std.testing.allocator, points[0..refs.len], 1e-9)).?;
        defer std.testing.allocator.free(flat);
        try std.testing.expect(simple(flat));
        area.* = localNormal(points[0..refs.len])[2] / 2;
        edges += refs.len;
    }
    try std.testing.expect(areas[0] * areas[1] < 0);
    // Eight source edges, two of them divided.
    try std.testing.expectEqual(@as(usize, 10), edges);
    // The signed area of the source ring does not change.
    const before = [_]V{ .{ 0, 0, 0 }, .{ 9, 0, 0 }, .{ 9, 9, 0 }, .{ 0, 8, 0 }, .{ 0, 12, 0 }, .{ 12, 12, 0 }, .{ 12, 8, 0 }, .{ 0, 8, 0 } };
    try std.testing.expectApproxEqAbs(localNormal(&before)[2] / 2, areas[0] + areas[1], 1e-12);
    // The neighbour has the new corner too.
    try std.testing.expectEqual(@as(usize, 4), file.polyLoopAt(30).?.len);
    const second = try repair(first, .{});
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "repair-boundary leaves crossings with an uncertain region" {
    // An adjacent face would visit the new corner twice.
    try expectUntouched(comptime sheet("#10,#12,#11,#13", "", "#13,#11,#12,#10"));
    try expectUntouched(comptime sheet(capped, capped_points ++ "#19=IFCCARTESIANPOINT((9.,8.,0.));\n#24=IFCCARTESIANPOINT((9.,0.,2.));\n#25=IFCCARTESIANPOINT((9.,9.,2.));\n", "#12,#11,#24,#19,#25"));
    const points = "#14=IFCCARTESIANPOINT((3.,9.,0.));\n#15=IFCCARTESIANPOINT((3.,3.,0.));\n#16=IFCCARTESIANPOINT((6.,3.,0.));\n" ++
        "#17=IFCCARTESIANPOINT((6.,6.,0.));\n#18=IFCCARTESIANPOINT((0.,6.,0.));\n#19=IFCCARTESIANPOINT((6.,6.,1.));\n";
    // A loop inside a loop, with equal winding.
    try expectUntouched(comptime sheet("#10,#11,#12,#14,#15,#16,#17,#18", points, ""));
    // Not planar.
    try expectUntouched(comptime sheet("#10,#12,#11,#19", points, ""));
    // A second user of the face, and two other faces on a crossed edge.
    try expectUntouched(comptime sheet("#10,#12,#11,#13", "#60=IFCSTYLEDITEM(#22,(#61),$);\n", ""));
    try expectUntouched(comptime sheet("#10,#12,#11,#13", points ++ "#33=IFCFACE((#31));\n", "#12,#10,#19"));
}

test "repair-boundary rejects lobes that overlap between two shared corners" {
    // A proper crossing at (0,0) and an overlap through (4,4) and (8,4).
    const outline = [_]V{
        .{ 2, 2, 0 },  .{ 4, 4, 0 },  .{ 8, 4, 0 },  .{ 8, -4, 0 },  .{ 2, -2, 0 },
        .{ -2, 2, 0 }, .{ -2, 6, 0 }, .{ 3, 6, 0 },  .{ 4, 4, 0 },   .{ 6, 2, 0 },
        .{ 8, 4, 0 },  .{ 6, 7, 0 },  .{ -5, 7, 0 }, .{ -5, -2, 0 }, .{ -2, -2, 0 },
    };
    try std.testing.expect(crossing(&outline, 1e-9) == null);
}

test "repair-boundary finds the same folds without the early exit" {
    var prng = std.Random.DefaultPrng.init(449);
    const random = prng.random();
    const eps = 1e-5;
    var found: usize = 0;
    for (0..20000) |_| {
        var b: V = undefined;
        var u: V = undefined;
        var v: V = undefined;
        for (&b, &u, &v) |*p, *q, *r| {
            p.* = random.float(f64) * 1000;
            q.* = random.float(f64) - 0.5;
            r.* = random.float(f64) - 0.5;
        }
        // From a plain corner to an exact fold.
        const blend = std.math.pow(f64, 10, -random.float(f64) * 12);
        const size = std.math.pow(f64, 10, random.float(f64) * 8 - 4);
        const a = vec.add(b, vec.scale(u, size));
        const c = vec.add(b, vec.add(vec.scale(u, size / 2), vec.scale(v, size * blend)));
        const p = vec.sub(a, b);
        const q = vec.sub(c, b);
        const area = vec.length(vec.cross(p, q));
        const lp = vec.length(p);
        const lq = vec.length(q);
        const expected = vec.dot(p, q) > 0 and area <= eps * @max(lp, lq) and area <= 1e-6 * lp * lq;
        try std.testing.expectEqual(expected, folded(a, b, c, eps));
        found += @intFromBool(expected);
    }
    try std.testing.expect(found > 1000 and found < 19000);
}
