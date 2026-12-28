const deps = @import("bim_common.zig").deps;
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = @import("bim_common.zig");
const Graph = ctx.Graph;
const openings = @import("roof_openings.zig");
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
    if (k == .roof) try openings.checkHosts(g, id) else if ((try g.related(id, "IFCRELVOIDSELEMENT")).len != 0) return error.UnsupportedBody;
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
    const ascent: XY = if (h > 1e-9)
        .{ -n[0] / h, -n[1] / h }
    else if (k == .roof) blk: {
        const fx = f.axes[0];
        const xh = std.math.hypot(fx[0], fx[1]);
        break :blk if (xh > 1e-9) .{ fx[0] / xh, fx[1] / xh } else .{ 1, 0 };
    } else .{ 1, 0 };
    return .{ .id = id, .storey = storey, .geometry = .{ .outline = sweep.loops[0], .voids = sweep.loops[1..], .z = z, .depth = sweep.depth, .pitch = pitch, .ascent = ascent }, .item = sweep.item, .shared_rep = try c.shared(g, id, 6, &.{}), .shared_at = try c.shared(g, id, 5, &.{}) };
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
fn bodyShapeId(g: *const Graph, product_id: u64) !u64 {
    const rep = try g.link(product_id, 6);
    if (rep == 0) return 0;
    for (try g.refs(rep, 2)) |shape_id| {
        if (g.eq(shape_id, 1, .string, "Body")) return shape_id;
    }
    return 0;
}
fn writeGeometry(g: *const Graph, context: ctx.Context, p: ?Product, s: Geometry, styles: []const V) !struct { at: u64, rep: u64, solid: u64 } {
    @branchHint(.cold);
    if (!std.math.isFinite(s.pitch) or s.pitch < 0 or s.pitch > max_pitch) return error.InvalidRoofPitch;
    try deps.construct.finite(&.{ s.z, s.ascent[0], s.ascent[1] });
    const tilted = s.pitch > 1e-9;
    const norm = std.math.hypot(s.ascent[0], s.ascent[1]);
    if (tilted and norm == 0) return error.InvalidRoofPitch;
    const u: XY = if (norm > 0) .{ s.ascent[0] / norm, s.ascent[1] / norm } else .{ 1, 0 };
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
    if (p) |old| {
        if (g.isA(old.id, "IFCROOF")) try openings.checkCuts(g, old.id, at, .{ .outline = loops[0], .depth = s.depth }, context.metres_per_unit);
    }
    return .{ .rep = rep, .at = at, .solid = solid };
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
        const changes_start = g.o.?.pending.?.changes.items.len;
        const old_body = try bodyShapeId(g, p.id);
        const shape = try writeGeometry(g, try ctx.resolve(g, p.storey), p, p.geometry, try c.stylesOf(g, p.item));
        try c.assignShape(g, p.id, shape.rep);
        const new_body = try bodyShapeId(g, p.id);
        var pairs: [2]deps.safe_delete.Replacement = undefined;
        var pair_count: usize = 0;
        if (old_body != 0 and old_body != new_body) {
            pairs[pair_count] = .{ .old = old_body, .new = new_body };
            pair_count += 1;
        }
        if (p.item != 0 and p.item != shape.solid) {
            pairs[pair_count] = .{ .old = p.item, .new = shape.solid };
            pair_count += 1;
        }
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, pairs[0..pair_count]);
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
        try openings.checkHosts(g, id);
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
    const changes_start = g.o.?.pending.?.changes.items.len;
    const axis = try c.axis3(g, f.origin, f.x);
    const at = if (old) |o| try c.changePlacement(g, o.roof_id, context.placement, axis, o.shared_placement) else try g.create("IFCLOCALPLACEMENT", &.{ ref(context.placement), ref(axis) });
    const roof = if (old) |o| o.roof_id else try c.createProduct(g, "IFCROOF", c.gid(i.random_bytes, 0), owner, i.name, at, 0, &.{ .omitted, .{ .enumeration = "GABLE_ROOF" } });
    const color: []const V = try c.bodyStyles(g, i.body_rgba, i.body_style_name);
    var ids: [2]u64 = undefined;
    var pairs: [4]deps.safe_delete.Replacement = undefined;
    var pair_count: usize = 0;
    const half = i.span / 2;
    for (&ids, 0..) |*id, k| {
        const prev = if (old) |o| o.slab_ids[k] else 0;
        const old_body = if (prev != 0) try bodyShapeId(g, prev) else 0;
        const old_solid = if (prev != 0) (try c.bodyItems(g, prev, false))[0] else 0;
        const private = if (prev != 0 and !try c.shared(g, prev, 6, &.{})) prev else 0;
        const styles = if (prev == 0) color else try c.stylesOf(g, old_solid);
        const profile = slopeProfile(half, half * @tan(i.pitch_radians), i.thickness / @cos(i.pitch_radians), k == 1);
        const item = try c.writePolygonSolid(g, &.{&profile}, f.length, context.metres_per_unit, styles);
        const rep = try c.definition(g, private, &.{try c.body(g, private, context.body_context, &.{ref(item)})});
        const slab_axis = try c.axisFull(g, slope_frame);
        if (prev != 0) {
            _ = try c.changePlacement(g, prev, at, slab_axis, try c.shared(g, prev, 5, &.{}));
            try c.assignShape(g, prev, rep);
            const y = if (k == 0) -half else half;
            const bounds = [_]XY{ .{ 0, 0 }, .{ f.length, 0 }, .{ f.length, y }, .{ 0, y } };
            try openings.checkCuts(g, prev, at, .{
                .outline = &bounds,
                .gradient = if (k == 0) @tan(i.pitch_radians) else -@tan(i.pitch_radians),
                .intercept = half * @tan(i.pitch_radians),
                .depth = i.thickness / @cos(i.pitch_radians),
            }, context.metres_per_unit);
            const new_body = try bodyShapeId(g, prev);
            if (old_body != 0 and old_body != new_body) {
                pairs[pair_count] = .{ .old = old_body, .new = new_body };
                pair_count += 1;
            }
            if (old_solid != 0 and old_solid != item) {
                pairs[pair_count] = .{ .old = old_solid, .new = item };
                pair_count += 1;
            }
            id.* = prev;
        } else {
            const placement = try g.create("IFCLOCALPLACEMENT", &.{ ref(at), ref(slab_axis) });
            id.* = try c.createProduct(g, "IFCSLAB", c.gid(i.random_bytes, k + 1), owner, i.name, placement, rep, &.{ .omitted, .{ .enumeration = "ROOF" } });
        }
    }
    if (old == null) {
        try c.relation(g, "IFCRELAGGREGATES", c.gid(i.random_bytes, 3), owner, ref(roof), ctx.list(&.{ ref(ids[0]), ref(ids[1]) }));
        try c.group(g, false, i.random_bytes, 4, owner, i.storey_id, roof);
    } else {
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, changes_start, pairs[0..pair_count]);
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
        const old_name = try c.readLabel(g, o.roof_id, 2);
        try g.set(o.roof_id, 2, ctx.str(n));
        for (o.slab_ids) |slab_id| {
            const slab_name = try c.readLabel(g, slab_id, 2);
            const matches_old = if (old_name) |old_label|
                (if (slab_name) |cur| std.mem.eql(u8, cur, old_label) else false)
            else
                slab_name == null;
            if (matches_old) try g.set(slab_id, 2, ctx.str(n));
        }
    }
    if (i.ridge_start == null and i.ridge_end == null and i.span == null and i.eave_z == null and i.thickness == null and i.pitch_radians == null) return .{ .wall_id = o.roof_id, .opening_id = o.slab_ids[0], .window_id = o.slab_ids[1] };
    return writeGable(g, .{ .storey_id = o.storey_id, .ridge_start = i.ridge_start orelse o.ridge_start, .ridge_end = i.ridge_end orelse o.ridge_end, .span = i.span orelse o.span, .eave_z = i.eave_z orelse o.eave_z, .thickness = i.thickness orelse o.thickness, .pitch_radians = i.pitch_radians orelse o.pitch_radians, .name = "", .random_bytes = &.{} }, o);
}

fn testSeedBytes(comptime n: usize, seed: u32) [n]u8 {
    var state: u32 = 0x5eed ^ (seed *% 0x9e3779b9);
    if (state == 0) state = 1;
    var out: [n]u8 = undefined;
    for (&out) |*b| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        b.* = @truncate(state);
    }
    return out;
}

test "updateSlab, updateSpace, updateRoof, and updateGableRoof reclaim replaced geometry (#216)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 1);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "ShellReclaim",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    const outline = [_]XY{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3 }, .{ 0, 3 } };
    const r1 = testSeedBytes(32, 11);
    const r2 = testSeedBytes(32, 23);
    const r3 = testSeedBytes(32, 37);
    const r4 = testSeedBytes(80, 51);
    try o.begin();
    const slab = (try createSlab(&g, .{ .storey_id = boot.storey, .outline = &outline, .base_z = -0.2, .thickness = 0.2, .name = "Slab", .body_rgba = .{ 0.5, 0.5, 0.5, 1 }, .body_style_name = "Concrete", .random_bytes = &r1 })).id;
    const space = (try createSpace(&g, .{ .storey_id = boot.storey, .outline = &outline, .base_z = 0, .height = 2.6, .name = "Room", .body_rgba = .{ 0.2, 0.6, 0.8, 0.4 }, .random_bytes = &r2 })).id;
    const roof = (try createRoof(&g, .{ .storey_id = boot.storey, .outline = &outline, .eave_z = 2.6, .thickness = 0.2, .pitch_radians = 0.2, .slope_direction = .{ 0, 1 }, .name = "Roof", .body_rgba = .{ 0.6, 0.2, 0.2, 1 }, .random_bytes = &r3 })).id;
    const gable = (try createGableRoof(&g, .{ .storey_id = boot.storey, .ridge_start = .{ 10, 3 }, .ridge_end = .{ 16, 3 }, .span = 4, .eave_z = 2.6, .thickness = 0.2, .pitch_radians = 0.5, .name = "Gable", .body_rgba = .{ 0.4, 0.3, 0.2, 1 }, .random_bytes = &r4 })).wall_id;
    _ = try o.commit(base);

    const initial_live = o.live_count;
    for ([_]f64{ 5, 6, 7 }) |x| {
        const next_outline = [_]XY{ .{ 0, 0 }, .{ x, 0 }, .{ x, 3 }, .{ 0, 3 } };
        try o.begin();
        _ = try updateSlab(&g, .{ .slab_id = slab, .outline = &next_outline });
        _ = try updateSpace(&g, .{ .space_id = space, .outline = &next_outline });
        _ = try updateRoof(&g, .{ .roof_id = roof, .outline = &next_outline });
        _ = try updateGableRoof(&g, .{ .roof_id = gable, .span = x });
        _ = try o.commit(base);
    }
    try t.expectEqual(initial_live, o.live_count);
    try t.expectEqual(@as(usize, 5), (try g.related(0, "IFCEXTRUDEDAREASOLID")).len);
    try t.expectEqual(@as(usize, 5), (try g.related(0, "IFCSTYLEDITEM")).len);

    _ = try o.undo();
    _ = try o.undo();
    _ = try o.undo();
    try t.expectEqual(initial_live, o.live_count);
}

test "updateGableRoof syncs matching slab names and preserves custom overrides (#213)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 3);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "GableRename",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    const roof_rand = testSeedBytes(80, 17);
    try o.begin();
    const ids = try createGableRoof(&g, .{
        .storey_id = boot.storey,
        .ridge_start = .{ 0, 3 },
        .ridge_end = .{ 8, 3 },
        .span = 6,
        .eave_z = 2.5,
        .thickness = 0.2,
        .pitch_radians = 0.6,
        .name = "House",
        .random_bytes = &roof_rand,
    });
    _ = try o.commit(base);

    try o.begin();
    _ = try updateGableRoof(&g, .{ .roof_id = ids.wall_id, .name = "Barn" });
    _ = try o.commit(base);
    try t.expectEqualStrings("Barn", (try c.readLabel(&g, ids.wall_id, 2)).?);
    try t.expectEqualStrings("Barn", (try c.readLabel(&g, ids.opening_id, 2)).?);
    try t.expectEqualStrings("Barn", (try c.readLabel(&g, ids.window_id, 2)).?);

    // Custom-named slab keeps its override while the matching slab syncs.
    try o.begin();
    try g.set(ids.opening_id, 2, ctx.str("South Slope"));
    _ = try o.commit(base);
    try o.begin();
    _ = try updateGableRoof(&g, .{ .roof_id = ids.wall_id, .name = "Shed" });
    _ = try o.commit(base);
    try t.expectEqualStrings("Shed", (try c.readLabel(&g, ids.wall_id, 2)).?);
    try t.expectEqualStrings("South Slope", (try c.readLabel(&g, ids.opening_id, 2)).?);
    try t.expectEqualStrings("Shed", (try c.readLabel(&g, ids.window_id, 2)).?);

    _ = try o.undo();
    try t.expectEqualStrings("Barn", (try c.readLabel(&g, ids.wall_id, 2)).?);
    try t.expectEqualStrings("South Slope", (try c.readLabel(&g, ids.opening_id, 2)).?);
    try t.expectEqualStrings("Barn", (try c.readLabel(&g, ids.window_id, 2)).?);
}

test "updateRoof preserves slope direction across a level pitch (#211)" {
    const t = std.testing;
    const edit = deps.construct.edit;
    const authoring = deps.authoring;
    var store = try authoring.emptyStore(t.allocator, .ifc4);
    defer store.deinit();
    const base: edit.Base = .{ .store = &store, .schema = .ifc4 };
    var o = edit.EditOverlay.init(t.allocator, 0);
    defer o.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: Graph = .{ .o = &o, .base = base, .a = arena.allocator() };

    const boot_rand = testSeedBytes(112, 5);
    try o.begin();
    const boot = try authoring.bootstrap(&o, base, .{
        .project_name = "RoofDir",
        .spatial = .{ .site = "S", .building = "B", .storey = "G" },
    }, &boot_rand);
    _ = try o.commit(base);

    const outline = [_]XY{ .{ 0, 0 }, .{ 4, 0 }, .{ 4, 3 }, .{ 0, 3 } };
    const roof_rand = testSeedBytes(32, 29);
    try o.begin();
    const roof = (try createRoof(&g, .{
        .storey_id = boot.storey,
        .outline = &outline,
        .eave_z = 2.5,
        .thickness = 0.2,
        .pitch_radians = 0.2,
        .slope_direction = .{ 0, 1 },
        .name = "Shed",
        .random_bytes = &roof_rand,
    })).id;
    _ = try o.commit(base);

    try o.begin();
    _ = try updateRoof(&g, .{ .roof_id = roof, .pitch_radians = 0 });
    _ = try o.commit(base);
    const flat = try recognizeRoof(&g, roof);
    try t.expectApproxEqAbs(@as(f64, 0), flat.pitch_radians, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0), flat.slope_direction[0], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 1), flat.slope_direction[1], 1e-9);

    try o.begin();
    _ = try updateRoof(&g, .{ .roof_id = roof, .pitch_radians = 0.2 });
    _ = try o.commit(base);
    const sloped = try recognizeRoof(&g, roof);
    try t.expectApproxEqAbs(@as(f64, 0.2), sloped.pitch_radians, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 0), sloped.slope_direction[0], 1e-9);
    try t.expectApproxEqAbs(@as(f64, 1), sloped.slope_direction[1], 1e-9);
}
