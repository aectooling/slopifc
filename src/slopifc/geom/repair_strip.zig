//! Some planar strips end in an edge narrower than the model precision.
//! After simplifying paired straight runs, the edge can be contracted if
//! it joins the strip to a single triangle and both vertex fans stay sound.
const std = @import("std");
const File = @import("../parser/parser.zig").IfcFile;
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const V = [3]f64;
const A = std.mem.Allocator;
pub const Edits = std.AutoArrayHashMapUnmanaged(u64, []const u64);
pub const Removed = std.AutoHashMapUnmanaged(u64, void);

fn point(file: *const File, id: u64) ?V {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 3) return null;
    for (p.c) |v| if (!std.math.isFinite(v)) return null;
    return p.c;
}

const Ring = struct {
    id: u64,
    loop: u64,
    refs: []const u64,
    forward: bool,
};

const max_faces = 16;
const max_corners = 12;
const Star = struct {
    rings: [max_faces]Ring = undefined,
    count: usize = 0,

    // Follow the link of a vertex through each incident face. One cycle
    // excludes an open fan, a bow tie and a duplicated edge.
    fn closed(self: *const Star, v: u64, file: *const File) bool {
        var from: [max_faces]V = undefined;
        var to: [max_faces]V = undefined;
        var n: usize = 0;
        for (self.rings[0..self.count]) |ring| {
            const r = ring.refs;
            const k = std.mem.indexOfScalar(u64, r, v) orelse continue;
            const a = point(file, r[(k + r.len - 1) % r.len]) orelse return false;
            const b = point(file, r[(k + 1) % r.len]) orelse return false;
            from[n] = if (ring.forward) a else b;
            to[n] = if (ring.forward) b else a;
            for (0..n) |i| if (std.meta.eql(from[n], from[i]) or std.meta.eql(to[n], to[i])) return false;
            n += 1;
        }
        if (n < 3) return false;
        var current: usize = 0;
        for (0..n) |step| {
            const next = for (from[0..n], 0..) |p, i| {
                if (std.meta.eql(to[current], p)) break i;
            } else return false;
            if (next == 0) return step + 1 == n;
            current = next;
        }
        return false;
    }
};

const Choice = struct {
    star: Star = .{},
    removed: u64 = 0,
    cosine: f64 = 1,
};

// A corner next to the tip can become slightly concave. Check simplicity
// in the face plane on both sides of the edit, including collinear overlaps.
fn separated(a: V, b: V, c: V, d: V, n: V) bool {
    const edge = vec.sub(b, a);
    const axis = vec.cross(n, edge);
    const x = vec.dot(axis, vec.sub(c, a));
    const y = vec.dot(axis, vec.sub(d, a));
    if ((x > 0 and y > 0) or (x < 0 and y < 0)) return true;
    const u = vec.dot(edge, vec.sub(c, a));
    const v = vec.dot(edge, vec.sub(d, a));
    return @max(u, v) < 0 or @min(u, v) > vec.dot(edge, edge);
}

fn normal(file: *const File, refs: []const u64, after: bool, unit: f64) ?V {
    var coords: [max_corners]V = undefined;
    const p = coords[0..refs.len];
    for (refs, p) |id, *out| out.* = point(file, id) orelse return null;
    var n: V = @splat(0);
    for (1..p.len - 1) |i| n = vec.add(n, vec.cross(vec.sub(p[i], p[0]), vec.sub(p[i + 1], p[0])));
    const size = vec.length(n);
    if (!(size > 0 and std.math.isFinite(size))) return null;
    n = vec.scale(n, 1 / size);
    for (p, 0..) |v, i| {
        const j = (i + 1) % p.len;
        const edge = vec.sub(p[j], v);
        if (after and p.len == 3 and !(size * unit >= 1e-6 * vec.length(edge))) return null;
        if (!(@abs(vec.dot(vec.sub(v, p[0]), n)) * unit <= 2e-7)) return null;
        const next = vec.sub(p[(j + 1) % p.len], p[j]);
        if (!(vec.dot(edge, edge) > 0)) return null;
        if (vec.dot(edge, next) < 0 and vec.dot(n, vec.cross(edge, next)) == 0) return null;
        for (@min(i + 2, p.len)..p.len) |k| {
            const l = (k + 1) % p.len;
            if (l == i) continue;
            if (!separated(v, p[j], p[k], p[l], n) and !separated(p[k], p[l], v, p[j], n)) return null;
        }
    }
    return n;
}

fn contract(file: *const File, a: A, unit: f64, old: *const Star, src: u64, dst: u64) !?Choice {
    var choice: Choice = .{};
    for (old.rings[0..old.count]) |ring| {
        var r = ring;
        const refs = ring.refs;
        if (std.mem.indexOfScalar(u64, refs, src)) |k| {
            const new = try a.alloc(u64, refs.len);
            var count: usize = 0;
            const both = std.mem.indexOfScalar(u64, refs, dst) != null;
            if (both and refs[(k + 1) % refs.len] != dst and refs[(k + refs.len - 1) % refs.len] != dst) return null;
            for (refs) |id| {
                if (both and id == src) continue;
                new[count] = if (id == src) dst else id;
                count += 1;
            }
            if (count == 2) {
                if (choice.removed != 0 or !both) return null;
                choice.removed = ring.id;
                continue;
            }
            r.refs = new[0..count];
            const before = normal(file, refs, false, unit) orelse return null;
            const after = normal(file, r.refs, true, unit) orelse return null;
            const dot = vec.dot(before, after);
            if (!(dot >= @cos(std.math.pi / 360.0))) return null;
            choice.cosine = @min(choice.cosine, dot);
        }
        choice.star.rings[choice.star.count] = r;
        choice.star.count += 1;
    }
    if (choice.removed == 0 or !choice.star.closed(dst, file)) return null;
    return choice;
}

fn incident(file: *const File, incoming: []const u32, faces: []const u64, edits: *const Edits, claimed: *const Removed, u: u64, v: u64) ?Star {
    const p = point(file, u) orelse return null;
    const q = point(file, v) orelse return null;
    var uses = [2]u32{ 0, 0 };
    var star: Star = .{};
    var common: usize = 0;
    for (faces) |id| {
        const bounds = file.faceBoundRefsAt(id) orelse return null;
        for (bounds) |bid| {
            const b = mapping.faceBoundAt(file, bid) orelse return null;
            const refs = edits.get(b.loop_id) orelse file.polyLoopAt(b.loop_id) orelse return null;
            var found = [2]bool{ false, false };
            for (refs) |ref| {
                const x = point(file, ref) orelse return null;
                if (ref != u and ref != v) {
                    if (std.meta.eql(x, p) or std.meta.eql(x, q)) return null;
                    continue;
                }
                const index: usize = @intFromBool(ref == v);
                if (found[index]) return null;
                found[index] = true;
                uses[index] += 1;
            }
            if (!found[0] and !found[1]) continue;
            if (bounds.len != 1 or refs.len < 3 or refs.len > max_corners or star.count == max_faces or claimed.contains(id)) return null;
            if (!file.byId(id).?.isType("IFCFACE")) return null;
            for ([_]u64{ id, bid, b.loop_id }) |ref| if (incoming[file.rowById(ref).?] != 1) return null;
            if (found[0] and found[1]) common += 1;
            star.rings[star.count] = .{ .id = id, .loop = b.loop_id, .refs = refs, .forward = b.forward };
            star.count += 1;
        }
    }
    if (common != 2 or uses[0] != incoming[file.rowById(u).?] or uses[1] != incoming[file.rowById(v).?]) return null;
    if (!star.closed(u, file) or !star.closed(v, file)) return null;
    return star;
}

pub fn simplify(file: *const File, a: A, unit: f64, incoming: []const u32, faces: []const u64, edits: *Edits, removed: *Removed) !void {
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    var precision = std.math.inf(f64);
    while (contexts.next()) |ctx| {
        const dim = ctx.valueAt(2) orelse continue;
        if (dim != .integer or dim.integer != 3) continue;
        const v = (ctx.valueAt(3) orelse return).asReal() orelse return;
        if (!(v > 0 and std.math.isFinite(v))) return;
        precision = @min(precision, v);
    }
    if (!std.math.isFinite(precision)) return;
    const limit = @min(2e-7 / unit, precision / 32);
    var claimed: Removed = .empty;
    var attempts: usize = 0;
    // Only strips just reduced to four corners are eligible. Changes
    // must be disjoint, including the faces around both ends of the edge.
    const before = edits.count();
    for (0..before) |i| {
        const refs = edits.values()[i];
        if (refs.len != 4) continue;
        for (refs, 0..) |u, k| {
            const v = refs[(k + 1) % 4];
            const gap = vec.distance(point(file, u).?, point(file, v).?);
            if (!(gap > 0 and gap <= limit)) continue;
            if (attempts >= 16) return;
            attempts += 1;
            const star = incident(file, incoming, faces, edits, &claimed, u, v) orelse continue;
            var best = try contract(file, a, unit, &star, u, v);
            if (try contract(file, a, unit, &star, v, u)) |other| {
                if (best == null or other.cosine > best.?.cosine) best = other;
            }
            const choice = best orelse continue;
            for (star.rings[0..star.count]) |r| try claimed.put(a, r.id, {});
            try removed.put(a, choice.removed, {});
            for (choice.star.rings[0..choice.star.count]) |r| {
                if (r.refs.ptr != file.polyLoopAt(r.loop).?.ptr) try edits.put(a, r.loop, r.refs);
            }
            break;
        }
    }
}
