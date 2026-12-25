const deps = @import("bim_common.zig").deps;
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = @import("bim_common.zig");
const Graph = ctx.Graph;
const XY = c.XY;
const Ring = c.Ring;
const Color = c.Color;
const SingleId = c.SingleId;
const V = ctx.Value;
const ref = ctx.ref;
const real = ctx.real;
const Kind = enum { slab, space, roof };
const slab_types = enum { FLOOR, ROOF, LANDING, BASESLAB, NOTDEFINED };
pub const SlabInput = struct { storey_id: u64, outline: Ring, voids: []const Ring = &.{}, base_z: f64, thickness: f64, predefined_type: slab_types = .FLOOR, name: []const u8, body_rgba: ?Color = null, owner_history: ?u64 = null, random_bytes: []const u8, body_style_name: ?[]const u8 = null };
pub const SlabUpdate = struct { slab_id: u64, outline: ?Ring = null, voids: ?[]const Ring = null, base_z: ?f64 = null, thickness: ?f64 = null, name: ?[]const u8 = null };
pub const SlabVoidInput = struct { slab_id: u64, void_ring: Ring };
pub const SpaceInput = struct { storey_id: u64, outline: Ring, base_z: f64 = 0, height: f64, name: []const u8, long_name: ?[]const u8 = null, body_rgba: ?Color = null, owner_history: ?u64 = null, random_bytes: []const u8, body_style_name: ?[]const u8 = null };
pub const SpaceUpdate = struct { space_id: u64, outline: ?Ring = null, base_z: ?f64 = null, height: ?f64 = null, name: ?[]const u8 = null, long_name: ?[]const u8 = null };
pub const RoofInput = struct { storey_id: u64, outline: Ring, eave_z: f64, thickness: f64, pitch_radians: f64 = 0, slope_direction: XY = .{ 1, 0 }, name: []const u8, body_rgba: ?Color = null, owner_history: ?u64 = null, random_bytes: []const u8, body_style_name: ?[]const u8 = null };
pub const RoofUpdate = struct { roof_id: u64, outline: ?Ring = null, eave_z: ?f64 = null, thickness: ?f64 = null, pitch_radians: ?f64 = null, slope_direction: ?XY = null, name: ?[]const u8 = null };

const Geometry = struct { outline: Ring, voids: []const Ring = &.{}, z: f64, depth: f64, pitch: f64 = 0, ascent: XY = .{ 1, 0 } };
const Product = struct { id: u64, storey: u64, geometry: Geometry, item: u64, shared_rep: bool, shared_at: bool };
const max_pitch = std.math.pi * 75.0 / 180.0;
fn entity(k: Kind) []const u8 {
    @branchHint(.cold);
    return switch (k) {
        .slab => "IFCSLAB",
        .space => "IFCSPACE",
        .roof => "IFCROOF",
    };
}
fn roofType(pitch: f64) V {
    @branchHint(.cold);
    return .{ .enumeration = if (pitch > 1e-9) "SHED_ROOF" else "FLAT_ROOF" };
}
fn inspect(g: *const Graph, id: u64, k: Kind) !Product {
    @branchHint(.cold);
    if (!g.isA(id, entity(k))) return switch (k) {
        .slab => error.NotASlab,
        .space => error.NotASpace,
        .roof => error.NotARoof,
    };
    if ((try g.related(id, "IFCRELVOIDSELEMENT")).len != 0) return error.UnsupportedBody;
    const storey = c.parentOf(g, id, k == .space) catch |err| {
        if (k == .slab and err == error.MissingParent and g.eq(id, 8, .enum_, "ROOF")) {
            const parent = c.parentOf(g, id, true) catch |agg_err| return if (agg_err == error.MissingParent) err else agg_err;
            if (g.isA(parent, "IFCROOF") and g.eq(parent, 8, .enum_, "GABLE_ROOF")) return error.NonVerticalExtrusion;
        }
        return err;
    };
    if (!g.isA(storey, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const sweep = try c.readExtrudedPolygon(g, id);
    if (k != .slab and sweep.loops.len > 1) return error.UnsupportedBody;
    const f = (try g.relativePlacement(try g.link(id, 5), try g.link(storey, 5))).compose(sweep.frame);
    const n = f.axes[2];
    if (n[2] < @cos(max_pitch) - 1e-9 or (k != .roof and (!c.near(n[0], 0) or !c.near(n[1], 0)))) return error.UnsupportedPlacement;
    const h = std.math.hypot(n[0], n[1]);
    var pitch = std.math.atan2(h, n[2]);
    if (pitch > max_pitch and pitch <= max_pitch + 1e-9) pitch = max_pitch;
    var z = std.math.inf(f64);
    for (sweep.loops) |*ring| {
        const plan = try g.a.alloc(XY, ring.len);
        for (ring.*, plan) |v, *pt| {
            const pos = f.compose(.{ .origin = .{ v[0], v[1], 0 } }).origin;
            pt.* = pos[0..2].*;
            z = @min(z, pos[2]);
        }
        ring.* = plan;
    }
    return .{ .id = id, .storey = storey, .geometry = .{ .outline = sweep.loops[0], .voids = sweep.loops[1..], .z = z, .depth = sweep.depth, .pitch = pitch, .ascent = if (h > 1e-9) .{ -n[0] / h, -n[1] / h } else .{ 1, 0 } }, .item = sweep.item, .shared_rep = try c.shared(g, id, 6, &.{}), .shared_at = try c.shared(g, id, 5, &.{}) };
}
pub const RecognizedSlab = struct {
    slab_id: u64,
    storey_id: u64,
    base_z: f64,
    thickness: f64,
    outline: Ring,
    voids: []const Ring,
    shared_representation: bool,
    shared_placement: bool,
};
pub const RecognizedSpace = struct {
    space_id: u64,
    storey_id: u64,
    name: ?[]const u8,
    long_name: ?[]const u8,
    base_z: f64,
    height: f64,
    outline: Ring,
    shared_representation: bool,
    shared_placement: bool,
};
pub const RecognizedRoof = struct {
    roof_id: u64,
    storey_id: u64,
    eave_z: f64,
    thickness: f64,
    pitch_radians: f64,
    slope_direction: XY,
    outline: Ring,
    shared_representation: bool,
    shared_placement: bool,
};
pub fn recognizeSlab(g: *const Graph, id: u64) !RecognizedSlab {
    @branchHint(.cold);
    const p = try inspect(g, id, .slab);
    const s = p.geometry;
    return .{
        .slab_id = id,
        .storey_id = p.storey,
        .base_z = s.z,
        .thickness = s.depth,
        .outline = s.outline,
        .voids = s.voids,
        .shared_representation = p.shared_rep,
        .shared_placement = p.shared_at,
    };
}
pub fn recognizeSpace(g: *const Graph, id: u64) !RecognizedSpace {
    @branchHint(.cold);
    const p = try inspect(g, id, .space);
    const s = p.geometry;
    return .{
        .space_id = id,
        .storey_id = p.storey,
        .name = try c.readLabel(g, id, 2),
        .long_name = try c.readLabel(g, id, 7),
        .base_z = s.z,
        .height = s.depth,
        .outline = s.outline,
        .shared_representation = p.shared_rep,
        .shared_placement = p.shared_at,
    };
}
pub fn recognizeRoof(g: *const Graph, id: u64) !RecognizedRoof {
    @branchHint(.cold);
    const p = try inspect(g, id, .roof);
    const s = p.geometry;
    return .{
        .roof_id = id,
        .storey_id = p.storey,
        .eave_z = s.z,
        .thickness = s.depth,
        .pitch_radians = s.pitch,
        .slope_direction = s.ascent,
        .outline = s.outline,
        .shared_representation = p.shared_rep,
        .shared_placement = p.shared_at,
    };
}
fn writeGeometry(g: *const Graph, context: ctx.Context, p: ?Product, s: Geometry, styles: []const V) !struct { at: u64, rep: u64 } {
    @branchHint(.cold);
    if (!std.math.isFinite(s.pitch) or s.pitch < 0 or s.pitch > max_pitch) return error.InvalidRoofPitch;
    try deps.construct.finite(&.{ s.z, s.ascent[0], s.ascent[1] });
    const tilted = s.pitch > 1e-9;
    const norm = std.math.hypot(s.ascent[0], s.ascent[1]);
    if (tilted and norm == 0) return error.InvalidRoofPitch;
    const u: XY = if (tilted) .{ s.ascent[0] / norm, s.ascent[1] / norm } else .{ 1, 0 };
    const v: XY = .{ -u[1], u[0] };
    const cs = @cos(s.pitch);
    const sn = @sin(s.pitch);
    var lo: XY = @splat(std.math.inf(f64));
    var hi: XY = @splat(-std.math.inf(f64));
    for (s.outline) |pt| {
        const proj = XY{ pt[0] * u[0] + pt[1] * u[1], pt[0] * v[0] + pt[1] * v[1] };
        for (0..2) |k| {
            lo[k] = @min(lo[k], proj[k]);
            hi[k] = @max(hi[k], proj[k]);
        }
    }
    if (s.outline.len < 3) return error.DegenerateProfileRing;
    const x = if (tilted) lo[0] else (lo[0] + hi[0]) / 2;
    const y = (lo[1] + hi[1]) / 2;
    const loops = try g.a.alloc(Ring, s.voids.len + 1);
    for (loops, 0..) |*loop, i| {
        const input = c.rings.open(if (i == 0) s.outline else s.voids[i - 1]);
        const pts = try g.a.alloc(XY, input.len);
        for (input, pts) |pt, *out| out.* = .{ (pt[0] * u[0] + pt[1] * u[1] - x) / cs, pt[0] * v[0] + pt[1] * v[1] - y };
        loop.* = pts;
    }
    const solid = try c.writePolygonSolid(g, loops, s.depth, context.metres_per_unit, styles);
    const axis = try c.axisFull(g, .{ .origin = .{ x * u[0] + y * v[0], x * u[1] + y * v[1], s.z }, .axes = .{ .{ cs * u[0], cs * u[1], sn }, .{ v[0], v[1], 0 }, .{ -sn * u[0], -sn * u[1], cs } } });
    const private = if (p) |old| (if (old.shared_rep) @as(u64, 0) else old.id) else 0;
    const rep = try c.definition(g, private, &.{try c.body(g, private, context.body_context, &.{ref(solid)})});
    const at = if (p) |old| try c.changePlacement(g, old.id, context.placement, axis, old.shared_at) else try g.create("IFCLOCALPLACEMENT", &.{ ref(context.placement), ref(axis) });
    return .{ .rep = rep, .at = at };
}
fn create(g: *const Graph, k: Kind, storey: u64, name: []const u8, owner: ?u64, bytes: []const u8, s: Geometry, rgba: ?Color, style_name: ?[]const u8, tail: []const V) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    if (!g.isA(storey, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const context = try ctx.resolveWithOwner(g, storey, owner);
    try deps.products.checkGuids(g.o.?, g.base, bytes, 1, 2);
    const shape = try writeGeometry(g, context, null, s, try c.bodyStyles(g, rgba, style_name));
    const id = try c.createProduct(g, entity(k), c.gid(bytes, 0), context.owner_history, name, shape.at, shape.rep, tail);
    try c.group(g, k == .space, bytes, 1, context.owner_history, storey, id);
    return .{ .id = id };
}
pub fn createSlab(g: *const Graph, i: SlabInput) !SingleId {
    @branchHint(.cold);
    return create(g, .slab, i.storey_id, i.name, i.owner_history, i.random_bytes, .{ .outline = i.outline, .voids = i.voids, .z = i.base_z, .depth = i.thickness }, i.body_rgba, i.body_style_name, &.{ .omitted, .{ .enumeration = @tagName(i.predefined_type) } });
}
pub fn createSpace(g: *const Graph, i: SpaceInput) !SingleId {
    @branchHint(.cold);
    if (i.long_name) |s| try deps.authoring.validateName(g.base.schema, s);
    return create(g, .space, i.storey_id, i.name, i.owner_history, i.random_bytes, .{ .outline = i.outline, .z = i.base_z, .depth = i.height }, i.body_rgba, i.body_style_name, &.{ if (i.long_name) |s| ctx.str(s) else .omitted, .{ .enumeration = "ELEMENT" }, if (g.base.schema == .ifc2x3) .{ .enumeration = "INTERNAL" } else .omitted, real(i.base_z) });
}
pub fn createRoof(g: *const Graph, i: RoofInput) !SingleId {
    @branchHint(.cold);
    return create(g, .roof, i.storey_id, i.name, i.owner_history, i.random_bytes, .{ .outline = i.outline, .z = i.eave_z, .depth = i.thickness, .ascent = i.slope_direction, .pitch = i.pitch_radians }, i.body_rgba, i.body_style_name, &.{ .omitted, roofType(i.pitch_radians) });
}
fn update(g: *const Graph, p: Product, name: ?[]const u8, changed: bool) !SingleId {
    @branchHint(.cold);
    if (name) |n| {
        try deps.authoring.validateName(g.base.schema, n);
        try g.set(p.id, 2, ctx.str(n));
    }
    if (changed) {
        const shape = try writeGeometry(g, try ctx.resolve(g, p.storey), p, p.geometry, try c.stylesOf(g, p.item));
        try c.assignShape(g, p.id, shape.rep);
    }
    return .{ .id = p.id };
}
pub fn updateSlab(g: *const Graph, i: SlabUpdate) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    var p = try inspect(g, i.slab_id, .slab);
    const s = &p.geometry;
    s.z = i.base_z orelse s.z;
    s.depth = i.thickness orelse s.depth;
    s.outline = i.outline orelse s.outline;
    s.voids = i.voids orelse s.voids;
    return update(g, p, i.name, i.base_z != null or i.thickness != null or i.outline != null or i.voids != null);
}
pub fn addSlabVoid(g: *const Graph, i: SlabVoidInput) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    var p = try inspect(g, i.slab_id, .slab);
    const holes = try g.a.alloc(Ring, p.geometry.voids.len + 1);
    @memcpy(holes[0 .. holes.len - 1], p.geometry.voids);
    holes[holes.len - 1] = i.void_ring;
    p.geometry.voids = holes;
    return update(g, p, null, true);
}
pub fn updateSpace(g: *const Graph, i: SpaceUpdate) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    var p = try inspect(g, i.space_id, .space);
    const s = &p.geometry;
    s.z = i.base_z orelse s.z;
    s.depth = i.height orelse s.depth;
    s.outline = i.outline orelse s.outline;
    if (i.long_name) |n| {
        try deps.authoring.validateName(g.base.schema, n);
        try g.set(p.id, 7, ctx.str(n));
    }
    if (i.base_z) |z| try g.set(p.id, 10, real(z));
    return update(g, p, i.name, i.base_z != null or i.height != null or i.outline != null);
}
pub fn updateRoof(g: *const Graph, i: RoofUpdate) !SingleId {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    var p = try inspect(g, i.roof_id, .roof);
    const s = &p.geometry;
    s.z = i.eave_z orelse s.z;
    s.depth = i.thickness orelse s.depth;
    s.outline = i.outline orelse s.outline;
    s.pitch = i.pitch_radians orelse s.pitch;
    s.ascent = i.slope_direction orelse s.ascent;
    if (i.pitch_radians != null) try g.set(p.id, 8, roofType(s.pitch));
    return update(g, p, i.name, i.eave_z != null or i.thickness != null or i.outline != null or i.pitch_radians != null or i.slope_direction != null);
}

const Ids = @import("bim_wall.zig").Ids;
pub const GableRoofInput = struct { storey_id: u64, ridge_start: XY, ridge_end: XY, span: f64, eave_z: f64, thickness: f64, pitch_radians: f64, name: []const u8, body_rgba: ?Color = null, owner_history: ?u64 = null, random_bytes: []const u8, body_style_name: ?[]const u8 = null };
pub const GableRoofUpdate = struct { roof_id: u64, ridge_start: ?XY = null, ridge_end: ?XY = null, span: ?f64 = null, eave_z: ?f64 = null, thickness: ?f64 = null, pitch_radians: ?f64 = null, name: ?[]const u8 = null };
pub const Gable = struct { roof_id: u64, storey_id: u64, ridge_start: XY, ridge_end: XY, span: f64, eave_z: f64, thickness: f64, pitch_radians: f64, slab_ids: [2]u64, shared_placement: bool };
const slope_frame: ctx.Transform = .{ .axes = .{ .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 } } };

fn slopeProfile(half: f64, rise: f64, vertical: f64, right: bool) [4]XY {
    const a: XY = if (right) .{ 0, rise } else .{ -half, 0 };
    const b: XY = if (right) .{ half, 0 } else .{ 0, rise };
    return .{ a, b, .{ b[0], b[1] + vertical }, .{ a[0], a[1] + vertical } };
}

pub noinline fn recognizeGableRoof(g: *const Graph, target: u64) !Gable {
    const roof = if (g.isA(target, "IFCSLAB")) c.parentOf(g, target, true) catch |err| return if (err == error.MissingParent) error.NotAGableRoof else err else target;
    if (!g.isA(roof, "IFCROOF") or !g.eq(roof, 8, .enum_, "GABLE_ROOF") or try g.link(roof, 6) != 0) return error.NotAGableRoof;
    var children: []const u64 = &.{};
    for (try g.related(roof, "IFCRELAGGREGATES")) |r| if (try g.link(r, 4) == roof) {
        if (children.len != 0) return error.NotAGableRoof;
        children = try g.refs(r, 5);
    };
    if (children.len != 2) return error.NotAGableRoof;
    if ((try g.related(roof, "IFCRELVOIDSELEMENT")).len != 0) return error.UnsupportedBody;
    const storey = try c.parentOf(g, roof, false);
    if (!g.isA(storey, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    const at = try g.link(roof, 5);
    const frame = try g.relativePlacement(at, try g.link(storey, 5));
    if (!c.near(frame.axes[2][2], 1)) return error.NotAGableRoof;
    var ids = [2]u64{ 0, 0 };
    var dims: [4]f64 = undefined;
    for (children, 0..) |id, index| {
        if (!g.isA(id, "IFCSLAB") or !g.eq(id, 8, .enum_, "ROOF")) return error.NotAGableRoof;
        if ((try g.related(id, "IFCRELVOIDSELEMENT")).len != 0) return error.UnsupportedBody;
        if (try c.parentOf(g, id, true) != roof) return error.NotAGableRoof;
        const s = try c.readExtrudedPolygon(g, id);
        const f = (try g.relativePlacement(try g.link(id, 5), at)).compose(s.frame);
        if (s.loops.len != 1 or s.loops[0].len != 4 or !c.near(f.axes[2][0], 1)) return error.NotAGableRoof;
        var pts: [4]XY = undefined;
        var half: f64 = 0;
        var ridge = std.math.inf(f64);
        var top: f64 = -std.math.inf(f64);
        for (s.loops[0], &pts) |pt, *out| {
            const pos = f.compose(.{ .origin = .{ pt[0], pt[1], 0 } }).origin;
            if (!c.near(pos[0], 0)) return error.NotAGableRoof;
            out.* = pos[1..3].*;
            if (@abs(pos[1]) > @abs(half)) half = pos[1];
            if (c.near(pos[1], 0)) {
                ridge = @min(ridge, pos[2]);
                top = @max(top, pos[2]);
            }
        }
        const vertical = top - ridge;
        const right = half > 0;
        if (ids[@intFromBool(right)] != 0 or !(ridge > 0 and vertical > 0 and @abs(half) > 0)) return error.NotAGableRoof;
        const expected = slopeProfile(@abs(half), ridge, vertical, right);
        var seen: [4]bool = @splat(false);
        for (pts) |pt| {
            for (expected, 0..) |v, k| {
                if (!seen[k] and c.near(v[0], pt[0]) and c.near(v[1], pt[1])) {
                    seen[k] = true;
                    break;
                }
            } else return error.NotAGableRoof;
        }
        if (@abs(c.rings.signedArea2(&pts)) < @abs(half) * vertical) return error.NotAGableRoof;
        const parameters = [4]f64{ @abs(half), ridge, vertical, s.depth };
        if (index == 0) dims = parameters else for (dims, parameters) |a, b| {
            if (!c.near(a, b)) return error.NotAGableRoof;
        }
        ids[@intFromBool(right)] = id;
    }
    const pitch = std.math.atan2(dims[1], dims[0]);
    if (pitch > max_pitch + 1e-9) return error.NotAGableRoof;
    return .{ .roof_id = roof, .storey_id = storey, .ridge_start = frame.origin[0..2].*, .ridge_end = frame.compose(.{ .origin = .{ dims[3], 0, 0 } }).origin[0..2].*, .span = 2 * dims[0], .eave_z = frame.origin[2], .thickness = dims[2] * @cos(pitch), .pitch_radians = @min(pitch, max_pitch), .slab_ids = ids, .shared_placement = try c.shared(g, roof, 5, &ids) };
}

noinline fn writeGable(g: *const Graph, i: GableRoofInput, old: ?Gable) !Ids {
    errdefer g.o.?.abort();
    if (!g.isA(i.storey_id, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
    if (!(i.pitch_radians > 0 and i.pitch_radians <= max_pitch)) return error.InvalidRoofPitch;
    const f = try c.layout(i.ridge_start, i.ridge_end, i.eave_z, i.span, i.thickness);
    const context = try ctx.resolveWithOwner(g, i.storey_id, i.owner_history);
    const owner = context.owner_history;
    if (old == null) try deps.products.checkGuids(g.o.?, g.base, i.random_bytes, 1, 5);
    const axis = try c.axis3(g, f.origin, f.x);
    const at = if (old) |o| try c.changePlacement(g, o.roof_id, context.placement, axis, o.shared_placement) else try g.create("IFCLOCALPLACEMENT", &.{ ref(context.placement), ref(axis) });
    const roof = if (old) |o| o.roof_id else try c.createProduct(g, "IFCROOF", c.gid(i.random_bytes, 0), owner, i.name, at, 0, &.{ .omitted, .{ .enumeration = "GABLE_ROOF" } });
    const color: []const V = try c.bodyStyles(g, i.body_rgba, i.body_style_name);
    var ids: [2]u64 = undefined;
    const half = i.span / 2;
    for (&ids, 0..) |*id, k| {
        const prev = if (old) |o| o.slab_ids[k] else 0;
        const private = if (prev != 0 and !try c.shared(g, prev, 6, &.{})) prev else 0;
        const styles = if (prev == 0) color else try c.stylesOf(g, (try c.bodyItems(g, prev, false))[0]);
        const profile = slopeProfile(half, half * @tan(i.pitch_radians), i.thickness / @cos(i.pitch_radians), k == 1);
        const item = try c.writePolygonSolid(g, &.{&profile}, f.length, context.metres_per_unit, styles);
        const rep = try c.definition(g, private, &.{try c.body(g, private, context.body_context, &.{ref(item)})});
        const slab_axis = try c.axisFull(g, slope_frame);
        if (prev != 0) {
            _ = try c.changePlacement(g, prev, at, slab_axis, try c.shared(g, prev, 5, &.{}));
            try c.assignShape(g, prev, rep);
            id.* = prev;
        } else {
            const placement = try g.create("IFCLOCALPLACEMENT", &.{ ref(at), ref(slab_axis) });
            id.* = try c.createProduct(g, "IFCSLAB", c.gid(i.random_bytes, k + 1), owner, i.name, placement, rep, &.{ .omitted, .{ .enumeration = "ROOF" } });
        }
    }
    if (old == null) {
        try c.relation(g, "IFCRELAGGREGATES", c.gid(i.random_bytes, 3), owner, ref(roof), ctx.list(&.{ ref(ids[0]), ref(ids[1]) }));
        try c.group(g, false, i.random_bytes, 4, owner, i.storey_id, roof);
    }
    return .{ .wall_id = roof, .opening_id = ids[0], .window_id = ids[1] };
}
pub noinline fn createGableRoof(g: *const Graph, i: GableRoofInput) !Ids {
    return writeGable(g, i, null);
}
pub noinline fn updateGableRoof(g: *const Graph, i: GableRoofUpdate) !Ids {
    errdefer g.o.?.abort();
    const o = try recognizeGableRoof(g, i.roof_id);
    if (i.name) |n| {
        try deps.authoring.validateName(g.base.schema, n);
        try g.set(o.roof_id, 2, ctx.str(n));
    }
    if (i.ridge_start == null and i.ridge_end == null and i.span == null and i.eave_z == null and i.thickness == null and i.pitch_radians == null) return .{ .wall_id = o.roof_id, .opening_id = o.slab_ids[0], .window_id = o.slab_ids[1] };
    return writeGable(g, .{ .storey_id = o.storey_id, .ridge_start = i.ridge_start orelse o.ridge_start, .ridge_end = i.ridge_end orelse o.ridge_end, .span = i.span orelse o.span, .eave_z = i.eave_z orelse o.eave_z, .thickness = i.thickness orelse o.thickness, .pitch_radians = i.pitch_radians orelse o.pitch_radians, .name = "", .random_bytes = &.{} }, o);
}
