//! At the thin end of a ruled shell the curved rail can overshoot the
//! planar one. Subdivision cannot remove this crossing. On a coarser
//! display retry, move the two end controls just inside the plane. The
//! shared edges, both side patches and the connecting patch must agree.
const std = @import("std");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const Surface = @import("nurbs.zig").Surface;
const Context = @import("advanced_brep.zig").Context;
const V = vec.Vec3;
const invalid = error.MalformedGeometry;

fn cubic(s: Surface) bool {
    if (s.u.degree != 3 or s.v.degree != 1 or s.net.len != 8) return false;
    for (s.net) |p| if (p[3] != 1) return false;
    const u = s.u.knots;
    const v = s.v.knots;
    return u[0] == u[3] and u[4] == u[7] and v[0] == v[1] and v[2] == v[3];
}

fn ruling(ctx: *Context, edges: []const u64, p: V, q: V) ?[2]u32 {
    for (edges) |id| {
        const e = ctx.edges.get(id).?;
        if (e.count != 0 or !(ctx.file.byId(e.curve_id) orelse continue).isType("IFCLINE")) continue;
        const a = ctx.verts.items[e.start];
        const b = ctx.verts.items[e.end];
        if (std.mem.eql(f64, &a, &p) and std.mem.eql(f64, &b, &q)) return .{ e.start, e.end };
        if (std.mem.eql(f64, &a, &q) and std.mem.eql(f64, &b, &p)) return .{ e.end, e.start };
    }
    return null;
}

const Tip = struct {
    id: u32,
    fixed: u32,
    to: V,
    edge: u64,
    // Bezier control points in order from the moving end.
    rail: [4]V,
    uses: usize = 0,

    fn matches(self: Tip, s: Surface, end: usize, col: usize) bool {
        for (self.rail, 0..) |p, i| {
            const row = if (end == 0) i else 3 - i;
            if (!std.mem.eql(f64, &p, s.net[2 * row + col][0..3])) return false;
        }
        return true;
    }
};

pub const Rulings = struct {
    tips: [2]Tip = undefined,
    count: usize = 0,
    retry: bool = false,
    cap: bool = false,
    joined: bool = false,

    pub fn reset(self: *Rulings) void {
        self.* = .{ .retry = true };
    }

    pub fn inspect(self: *Rulings, ctx: *Context, s: Surface, edges: []const u64) mapping.Error!void {
        if (!cubic(s) or ctx.surface_model) return;
        const start = vec.sub(s.net[1][0..3].*, s.net[0][0..3].*);
        const stop = vec.sub(s.net[7][0..3].*, s.net[6][0..3].*);
        if (vec.dot(start, stop) >= 0) return;
        const end: usize = if (vec.length(start) < vec.length(stop)) 0 else 6;
        const p = s.net[end][0..3].*;
        const q = s.net[end + 1][0..3].*;
        const gap = vec.distance(p, q);
        const axis = vec.normalize(vec.sub(q, p)) orelse return;
        // Require a full patch. A trim can stop before a fold in its basis.
        const ids = ruling(ctx, edges, p, q) orelse return;
        const other = ruling(ctx, edges, s.net[6 - end][0..3].*, s.net[7 - end][0..3].*) orelse return;
        // Parallel rulings with a single sign change in the Bernstein
        // coefficients have exactly one crossing. Keep the level rail fixed.
        var level = [2]bool{ true, true };
        for (0..4) |i| {
            if (2 * i == end) continue;
            const x = s.net[2 * i][0..3].*;
            const y = s.net[2 * i + 1][0..3].*;
            const delta = vec.sub(x, y);
            if (!(vec.dot(delta, axis) > 0 and vec.length(vec.cross(delta, axis)) <= 1e-9 * vec.length(delta))) return;
            if (@abs(vec.dot(vec.sub(x, p), axis)) > 1e-9 * gap) level[0] = false;
            if (@abs(vec.dot(vec.sub(y, q), axis)) > 1e-9 * gap) level[1] = false;
        }
        if (!level[0] and !level[1]) return;
        const col: usize = if (level[0]) 1 else 0;
        const width = vec.distance(ctx.verts.items[other[0]], ctx.verts.items[other[1]]);
        if (!ctx.display or !(gap <= 0.01 * width)) return invalid;
        const chord = (ctx.quality orelse return invalid).chord_error orelse return invalid;
        const clearance = mapping.sourceTolerance(ctx.file, &.{ p, q }, width);
        if (!self.retry or gap + clearance > chord) return error.GeometryTooLarge;
        if (self.count == self.tips.len) return invalid;

        for (edges) |id| {
            const e = ctx.edges.get(id).?;
            if (!(e.start == ids[col] and e.end == other[col]) and !(e.end == ids[col] and e.start == other[col])) continue;
            const curve = ctx.file.byId(e.curve_id) orelse return invalid;
            if (!curve.isType("IFCBSPLINECURVEWITHKNOTS") or (curve.valueAt(0) orelse return invalid).asReal() != 3) return invalid;
            const refs = curve.listAt(1) orelse return invalid;
            if (refs.len != 4 or (curve.listAt(5) orelse return invalid).len != 2) return invalid;
            var rail: [4]V = undefined;
            for (&rail, 0..) |*cp, i| {
                const j = if ((e.start == ids[col]) == e.forward) i else 3 - i;
                cp.* = mapping.strictCurvePoint(ctx.file, refs[j].value) catch return invalid;
            }
            const to = if (level[0]) vec.sub(p, vec.scale(axis, clearance)) else vec.add(q, vec.scale(axis, clearance));
            const tip = Tip{ .id = ids[col], .fixed = ids[1 - col], .to = to, .edge = id, .rail = rail };
            if (!tip.matches(s, end, col)) return invalid;
            self.tips[self.count] = tip;
            self.count += 1;
            return;
        }
        return invalid;
    }

    pub fn noteCap(self: *Rulings, ids: []const u32) void {
        if (self.count != 2 or ids.len != 4) return;
        for (self.tips) |tip| {
            if (std.mem.indexOfScalar(u32, ids, tip.id) == null or std.mem.indexOfScalar(u32, ids, tip.fixed) == null) return;
        }
        self.cap = true;
    }

    // Project against the original net first. Use the corrected control
    // for both refinement and the normal checks, including f32 publication.
    pub fn adjust(self: *Rulings, ctx: *Context, s: *Surface, ids: []const u32) mapping.Error!void {
        if (self.count == 0) return;
        var changed: ?usize = null;
        for (self.tips[0..self.count]) |*tip| {
            if (std.mem.indexOfScalar(u32, ids, tip.id) == null) continue;
            if (!cubic(s.*)) return invalid;
            const i = for ([_]usize{ 0, 1, 6, 7 }) |i| {
                if (tip.matches(s.*, i - i % 2, i % 2)) break i;
            } else return invalid;
            if (changed) |prev| {
                if (prev / 2 != i / 2 or prev == i) return invalid;
                self.joined = true;
            }
            const net = try ctx.alloc.dupe([4]f64, s.net);
            net[i][0..3].* = tip.to;
            s.net = net;
            tip.uses += 1;
            changed = i;
        }
    }

    pub fn finish(self: *Rulings, ctx: *Context) mapping.Error!void {
        if (self.count == 0) return;
        if (!self.cap or !self.joined) return invalid;
        // Move shared samples only after all faces have checked the original
        // trims. The endpoint Bernstein basis bounds the displacement by
        // the same amount as the change to the control point.
        for (self.tips) |tip| {
            if (tip.uses != 2) return invalid;
            const e = ctx.edges.get(tip.edge).?;
            const params = e.params orelse return invalid;
            if (params.len != e.count + 2) return invalid;
            const from = if (e.start == tip.id) params[params.len - 1] else params[0];
            const to = if (e.start == tip.id) params[0] else params[params.len - 1];
            const shift = vec.sub(tip.to, ctx.verts.items[tip.id]);
            try ctx.work.spend(8 * @as(u64, e.count));
            for (ctx.verts.items[e.first..][0..e.count], params[1..][0..e.count]) |*point, u| {
                const t = (u - from) / (to - from);
                if (!(t >= 0 and t <= 1)) return invalid;
                point.* = vec.add(point.*, vec.scale(shift, t * t * t));
            }
            ctx.verts.items[tip.id] = tip.to;
        }
    }
};
