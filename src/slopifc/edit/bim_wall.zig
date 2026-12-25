//! Interactive straight walls and hosted windows. Callers own one transaction
//! and a scratch arena per command. Every changed resource path is private.
const deps = @import("bim_common.zig").deps;
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = deps.construct;
const products = deps.products;
const Graph = ctx.Graph;
const V = ctx.Value;
const ref = ctx.ref;
const str = ctx.str;
const real = ctx.real;
const list = ctx.list;
const Vec3 = ctx.Vec3;
pub const XY = [2]f64;
pub const Color = [4]f64;
const common = @import("bim_common.zig");
const point = common.point;
const axis3 = common.axis3;
const local = common.local;
const positive = common.positive;
const box = common.box;
const style = common.style;
const applyStyle = common.applyStyle;
const stylesOf = common.stylesOf;
const shape = common.shape;
const definition = common.definition;
const body = common.body;
const gid = common.gid;
const relation = common.relation;
const layout = common.layout;
const near = common.near;
const checkAxes = common.checkAxes;
const rect = common.rect;
const bodyItems = common.bodyItems;
const singleBox = common.singleBox;
const shared = common.shared;
const assignShape = common.assignShape;
const inverse = common.inverse;
const changePlacement = common.changePlacement;

// Capture the old endpoints before shape() updates a private representation
// in place. Match by identifier, never by the order of the representations.
const ShapeEndpoints = struct {
    body: u64 = 0,
    axis: u64 = 0,
    solid: u64 = 0,
    line: u64 = 0,

    fn read(g: *const Graph, product_id: u64) !ShapeEndpoints {
        var out: ShapeEndpoints = .{};
        for (try g.refs(try g.link(product_id, 6), 2)) |rep| {
            const items = try g.refs(rep, 3);
            if (items.len != 1) return error.UnsupportedBody;
            if (g.eq(rep, 1, .string, "Body")) {
                out.body = rep;
                out.solid = items[0];
            } else if (g.eq(rep, 1, .string, "Axis")) {
                out.axis = rep;
                out.line = items[0];
            } else return error.UnsupportedBody;
        }
        return out;
    }
};

const Replacements = struct {
    start: usize,
    pairs: std.ArrayList(deps.safe_delete.Replacement) = .empty,

    fn begin(g: *const Graph) Replacements {
        return .{ .start = g.o.?.pending.?.changes.items.len };
    }

    fn assign(self: *Replacements, g: *const Graph, product_id: u64, before: ShapeEndpoints, definition_id: u64) !void {
        try assignShape(g, product_id, definition_id);
        const after = try ShapeEndpoints.read(g, product_id);
        inline for (.{ "body", "axis", "solid", "line" }) |field| {
            const old = @field(before, field);
            const new = @field(after, field);
            if (old != 0 and old != new) {
                if (new == 0) return error.UnsupportedBody;
                try self.pairs.append(g.a, .{ .old = old, .new = new });
            }
        }
    }

    fn finish(self: Replacements, g: *const Graph) !void {
        try deps.safe_delete.reclaimReplacedGeometry(g.o.?, g.base, self.start, self.pairs.items);
    }
};
pub const WallInput = struct {
    storey_id: u64,
    start: XY,
    end: XY,
    base_z: f64,
    thickness: f64,
    height: f64,
    justification: enum { center, left, right } = .center,
    name: []const u8,
    body_rgba: ?Color = null,
    owner_history: ?u64 = null,
    random_bytes: []const u8,
    body_style_name: ?[]const u8 = null,
};
pub const WindowInput = struct {
    wall_id: u64,
    offset_along_wall: f64,
    sill_height: f64,
    width: f64,
    height: f64,
    frame_width: f64,
    frame_depth: f64,
    name: []const u8,
    frame_rgba: Color = .{ 0.22, 0.24, 0.26, 1 },
    glass_rgba: Color = .{ 0.55, 0.78, 0.9, 0.35 },
    random_bytes: []const u8,
};
pub const Ids = struct { wall_id: u64, opening_id: u64 = 0, window_id: u64 = 0 };

fn wallShape(g: *const Graph, product_id: u64, context: *const ctx.Context, length: f64, thickness: f64, height: f64, detail: WallEnds, styles: []const V) !u64 {
    @branchHint(.cold);
    var solid = if (near(detail.skew[0], 0) and near(detail.skew[1], 0)) try box(g, .{ length / 2, 0, 0 }, length, thickness, height) else try common.writePolygonSolid(g, &.{&footprint(length, thickness, detail.skew)}, height, context.metres_per_unit, &.{});
    solid = try clippedItem(g, solid, detail, .{ 0, 0, 0 });
    try applyStyle(g, solid, styles);
    const b = try shape(g, product_id, context.body_context, "Body", if (detail.count > 0) "Clipping" else "SweptSolid", &.{ref(solid)});
    if (context.axis_context == 0) return definition(g, product_id, &.{b});
    const line = try g.create("IFCPOLYLINE", &.{list(&.{ ref(try point(g, &.{ 0, 0 })), ref(try point(g, &.{ length, 0 })) })});
    return definition(g, product_id, &.{ try shape(g, product_id, context.axis_context, "Axis", "Curve2D", &.{ref(line)}), b });
}

fn clippedItem(g: *const Graph, base: u64, detail: WallEnds, offset: Vec3) !u64 {
    var solid = base;
    for (detail.clips[0..detail.count]) |plane| {
        const n = plane.normal;
        // A reference direction in the XZ plane is perpendicular to
        // the removal normal, including when the wall runs across the ridge.
        const x: Vec3 = try c.unit(.{ n[2], 0, -n[0] });
        var origin = plane.origin;
        for (&origin, offset) |*v, d| v.* += d;
        const pos = try common.axisFull(g, .{ .origin = origin, .axes = .{ x, .{ 0, 1, 0 }, n } });
        const surface = try g.create("IFCPLANE", &.{ref(pos)});
        const half = try g.create("IFCHALFSPACESOLID", &.{ ref(surface), .{ .boolean = false } });
        solid = try g.create("IFCBOOLEANCLIPPINGRESULT", &.{ .{ .enumeration = "DIFFERENCE" }, ref(solid), ref(half) });
    }
    return solid;
}

noinline fn replaceClips(g: *const Graph, id: u64, w: Wall, ends: WallEnds) !void {
    var changes = Replacements.begin(g);
    const before = try ShapeEndpoints.read(g, id);
    const private = if (w.shared_representation) 0 else id;
    var top = try clippedItem(g, w.solid_id, ends, w.body_start);
    const styles = try wallStyles(g, w);
    if (styles.len != 0) {
        // Other representations may use the inner sweep with their own style.
        // Copy only its four attributes if the outer style differs.
        const inner = try stylesOf(g, top);
        const same = inner.len == styles.len and for (inner, styles) |a, b| {
            if (a.ref != b.ref) break false;
        } else true;
        if (!same) {
            if (ends.count == 0) top = try g.create("IFCEXTRUDEDAREASOLID", &.{ ref(try g.link(top, 0)), ref(try g.link(top, 1)), ref(try g.link(top, 2)), real(try ctx.number(try g.attr(top, 3))) });
            try applyStyle(g, top, styles);
        }
    }
    const old = try g.refs(try g.link(id, 6), 2);
    const reps = try g.a.alloc(V, old.len);
    for (old, reps) |r, *out| {
        if (g.eq(r, 1, .string, "Body")) out.* = try shape(g, private, try g.link(r, 0), "Body", if (ends.count == 0) "SweptSolid" else "Clipping", &.{ref(top)}) else if (private != 0) out.* = ref(r) else {
            const items = try g.refs(r, 3);
            const values = try g.a.alloc(V, items.len);
            for (items, values) |item, *v| v.* = ref(item);
            out.* = try shape(g, 0, try g.link(r, 0), "Axis", (try g.attr(r, 2)).payload, values);
        }
    }
    try changes.assign(g, id, before, try definition(g, private, reps));
    try changes.finish(g);
}

fn product(g: *const Graph, name: []const u8, id: [22]u8, owner: u64, label: []const u8, at: u64, rep: u64, h: f64, w: f64) !u64 {
    @branchHint(.cold);
    var attrs = [_]V{ .omitted, real(h), real(w), .omitted, .omitted, .omitted };
    const door = std.mem.eql(u8, name, "IFCDOOR");
    const window = door or std.mem.eql(u8, name, "IFCWINDOW");
    if (door) attrs[3] = .{ .enumeration = "DOOR" };
    const legacy = g.base.schema == .ifc2x3;
    if (!window) attrs[1] = .omitted;
    const count: usize = if (window) (if (legacy) @as(usize, 10) else 13) else (if (legacy) @as(usize, 8) else 9);
    return common.createProduct(g, name, id, owner, label, at, rep, attrs[0 .. count - 7]);
}

pub fn createStraightWall(g: *const Graph, i: WallInput) !Ids {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    try g.requireSchema();
    try deps.authoring.validateName(g.base.schema, i.name);
    const context = try ctx.resolveWithOwner(g, i.storey_id, i.owner_history);
    const owner = context.owner_history;
    try products.checkGuids(g.o.?, g.base, i.random_bytes, 1, 2);
    var frame = try layout(i.start, i.end, i.base_z, i.thickness, i.height);
    const shift = i.thickness * switch (i.justification) {
        .center => @as(f64, 0),
        .left => @as(f64, 0.5),
        .right => @as(f64, -0.5),
    };
    frame.origin[0] -= frame.x[1] * shift;
    frame.origin[1] += frame.x[0] * shift;
    const at = try local(g, context.placement, frame.origin, frame.x);
    const rep = try wallShape(g, 0, &context, frame.length, i.thickness, i.height, .{}, try common.bodyStyles(g, i.body_rgba, i.body_style_name));
    const wall = try product(g, "IFCWALL", gid(i.random_bytes, 0), owner, i.name, at, rep, 0, 0);
    try relation(g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", gid(i.random_bytes, 1), owner, list(&.{ref(wall)}), ref(i.storey_id));
    return .{ .wall_id = wall };
}
const Rect = common.Rect;

const Plane = struct {
    origin: Vec3,
    normal: Vec3,
    fn distance(p: Plane, x: f64, y: f64, z: f64) f64 {
        return (x - p.origin[0]) * p.normal[0] + (y - p.origin[1]) * p.normal[1] + (z - p.origin[2]) * p.normal[2];
    }
};
const WallEnds = struct { skew: XY = .{ 0, 0 }, clips: [2]Plane = undefined, count: u32 = 0 };
fn footprint(length: f64, t: f64, skew: XY) [4]XY {
    return .{ .{ -skew[0], -t / 2 }, .{ length - skew[1], -t / 2 }, .{ length + skew[1], t / 2 }, .{ skew[0], t / 2 } };
}
pub const Wall = struct {
    ends: WallEnds,
    top_item_id: u64,
    length: f64,
    thickness: f64,
    height: f64,
    start_local: XY,
    end_local: XY,
    base_z: f64,
    storey_id: u64,
    local_origin: Vec3,
    x_dir: Vec3,
    opening_ids: []const u64,
    shared_representation: bool,
    shared_placement: bool,
    // Start of body centerline in occurrence coordinates (may be off-origin on imported walls).
    body_start: Vec3,
    solid_id: u64,
    pub fn corners(w: Wall) [4]XY {
        var pts = footprint(w.length, w.thickness, w.ends.skew);
        for (&pts) |*p| p.* = common.advance(common.advance(w.start_local, w.x_dir[0..2].*, p[0]), .{ -w.x_dir[1], w.x_dir[0] }, p[1]);
        return pts;
    }
};
pub const WallRecognizeOptions = struct {
    check_sharing: bool = true,
    check_voids: bool = true,
    known_storey: ?u64 = null,
    known_storey_placement: ?u64 = null,
    storey_error: ?anyerror = null,
    shape_aspect_targets: ?*const common.ShapeAspectTargets = null,
};
pub fn recognizeWall(g: *const Graph, id: u64) !Wall {
    return recognizeWallWithOptions(g, id, .{});
}
pub fn recognizeWallWithOptions(g: *const Graph, id: u64, options: WallRecognizeOptions) !Wall {
    @branchHint(.cold);
    try g.requireSchema();
    const entry = g.lookup(id) orelse return error.NotAWall;
    if (!g.base.schema.isA(entry.type_id, g.base.schema.entityIndex("IFCWALL").?)) return error.NotAWall;
    const items = try common.bodyItemsChecked(g, id, true, options.shape_aspect_targets);
    if (items.len != 1) return error.UnsupportedBody;
    var item = items[0];
    var detail: WallEnds = .{};
    while (g.is(item, "IFCBOOLEANCLIPPINGRESULT")) {
        if (detail.count == 2 or !g.eq(item, 0, .enum_, "DIFFERENCE")) return error.ClippedSolid;
        const half = try g.link(item, 2);
        if (!g.is(half, "IFCHALFSPACESOLID")) return error.ClippedSolid;
        const surface = try g.link(half, 0);
        if (!g.is(surface, "IFCPLANE")) return error.ClippedSolid;
        const plane = try g.axis(try g.link(surface, 0));
        var n = plane.axes[2];
        if (g.eq(half, 1, .enum_, "T")) {
            for (&n) |*v| v.* = -v.*;
        } else if (!g.eq(half, 1, .enum_, "F")) return error.ClippedSolid;
        if (n[2] <= 1e-6) return error.ClippedSolid;
        detail.clips[detail.count] = .{ .origin = plane.origin, .normal = n };
        detail.count += 1;
        item = try g.link(item, 1);
    }
    std.mem.reverse(Plane, detail.clips[0..detail.count]);
    const b = try common.readRect(g, item, true);
    detail.skew = b.skew;
    const storey = if (options.storey_error) |err| return err else options.known_storey orelse try g.parent(id, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5);
    const storey_placement = options.known_storey_placement orelse try g.link(storey, 5);
    const f = try g.relativePlacement(try g.link(id, 5), storey_placement);
    if (!near(f.axes[2][0], 0) or !near(f.axes[2][1], 0) or !near(f.axes[2][2], 1)) return error.UnsupportedPlacement;
    const start: Vec3 = .{ b.center[0] - b.w / 2, b.center[1], b.center[2] };
    for (detail.clips[0..detail.count]) |*p| for (0..3) |j| {
        p.origin[j] -= start[j];
    };
    const s = f.compose(.{ .origin = start }).origin;
    var openings: std.ArrayList(u64) = .empty;
    if (options.check_voids) {
        for (try g.related(id, "IFCRELVOIDSELEMENT")) |r| if (try g.link(r, 4) == id) {
            try openings.append(g.a, try g.link(r, 5));
        };
    }
    return .{
        .length = b.w,
        .thickness = b.d,
        .height = b.h,
        .start_local = s[0..2].*,
        .end_local = .{ s[0] + f.axes[0][0] * b.w, s[1] + f.axes[0][1] * b.w },
        .base_z = s[2],
        .storey_id = storey,
        .local_origin = f.origin,
        .x_dir = f.axes[0],
        .opening_ids = openings.items,
        .shared_representation = if (options.check_sharing) try shared(g, id, 6, &.{}) else false,
        .shared_placement = if (options.check_sharing) try shared(g, id, 5, openings.items) else false,
        .body_start = start,
        .solid_id = b.item,
        .top_item_id = items[0],
        .ends = detail,
    };
}

const Bounds = struct { offset: f64, sill: f64, w: f64, h: f64 };
fn openingBounds(g: *const Graph, id: u64, wall_id: u64, wall: Wall) !Bounds {
    @branchHint(.cold);
    const b = try singleBox(g, id, false);
    const f = try g.transform(try g.link(id, 5), try g.link(wall_id, 5));
    try checkAxes(f);
    if (@abs(f.origin[1] + b.center[1] - wall.body_start[1]) + wall.thickness / 2 > b.d / 2 + 1e-9) return error.UnsupportedBody;
    const x = f.origin[0] + b.center[0] - b.w / 2 - wall.body_start[0];
    const z = f.origin[2] + b.center[2] - wall.body_start[2];
    return .{ .offset = if (near(x, 0)) 0 else x, .sill = if (near(z, 0)) 0 else z, .w = b.w, .h = b.h };
}
fn fits(b: Bounds, length: f64, height: f64) !void {
    @branchHint(.cold);
    try positive(&.{ b.w, b.h });
    try c.finite(&.{ b.offset, b.sill });
    if (b.offset < 0 or b.sill < 0 or b.offset + b.w > length + 1e-9 or b.sill + b.h > height + 1e-9) return error.OpeningOutOfBounds;
}
fn validateOpening(g: *const Graph, wall: Wall, id: u64, exclude: u64, b: Bounds) !void {
    @branchHint(.cold);
    try fits(b, wall.length, wall.height);
    if (!safeAlong(b, wall.length, wall.ends.skew)) return error.OpeningOutOfBounds;
    if (wall.ends.count != 0) try openingClearance(b, wall.thickness, wall.ends, (try ctx.resolve(g, wall.storey_id)).metres_per_unit);
    for (wall.opening_ids) |other| {
        if (other == exclude) continue;
        const s = try openingBounds(g, other, id, wall);
        if (b.offset < s.offset + s.w and s.offset < b.offset + b.w and b.sill < s.sill + s.h and s.sill < b.sill + b.h) return error.OverlappingOpening;
    }
}
fn openingShape(g: *const Graph, product_id: u64, context: *const ctx.Context, b: Bounds, thickness: f64, center: Vec3) !u64 {
    @branchHint(.cold);
    const through = thickness + 2 * 0.001 / context.metres_per_unit;
    return definition(g, product_id, &.{try body(g, product_id, context.body_context, &.{ref(try box(g, center, b.w, through, b.h))})});
}
fn frameShape(g: *const Graph, product_id: u64, context: *const ctx.Context, b: Bounds, fw: f64, fd: f64, frame: []const V, glass: []const V, door: bool) !u64 {
    @branchHint(.cold);
    const sill: f64 = if (door) 0 else fw;
    const inner_height = b.h - fw - sill;
    try positive(&.{ fw, fd, b.w - 2 * fw, inner_height });
    const dx = (b.w - fw) / 2;
    var items: [5]V = undefined;
    for ([_]Vec3{ .{ 0, 0, 0 }, .{ 0, 0, b.h - fw }, .{ -dx, 0, sill }, .{ dx, 0, sill }, .{ 0, 0, sill } }, 0..) |pos, i| {
        if (door and i == 0) continue;
        const item = try box(g, pos, if (i < 2) b.w else if (i < 4) fw else b.w - 2 * fw, if (i == 4) fd / (if (door) @as(f64, 2) else 4) else fd, if (i < 2) fw else inner_height);
        try applyStyle(g, item, if (i == 4) glass else frame);
        items[i] = ref(item);
    }
    return definition(g, product_id, &.{try body(g, product_id, context.body_context, items[@intFromBool(door)..])});
}
fn openingOrigin(wall: Wall, b: Bounds) Vec3 {
    @branchHint(.cold);
    return .{ wall.body_start[0] + b.offset + b.w / 2, wall.body_start[1], wall.body_start[2] + b.sill };
}
pub fn placeHostedWindow(g: *const Graph, i: WindowInput) !Ids {
    @branchHint(.cold);
    return placeHostedOpening(g, i, false);
}
pub fn placeHostedDoor(g: *const Graph, i: DoorInput) !Ids {
    @branchHint(.cold);
    return placeHostedOpening(g, .{ .wall_id = i.wall_id, .offset_along_wall = i.offset_along_wall, .sill_height = i.sill_height, .width = i.width, .height = i.height, .frame_width = i.frame_width, .frame_depth = i.frame_depth, .name = i.name, .frame_rgba = i.frame_rgba, .glass_rgba = i.panel_rgba, .random_bytes = i.random_bytes }, true);
}
fn placeHostedOpening(g: *const Graph, i: WindowInput, door: bool) !Ids {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    try g.requireSchema();
    try deps.authoring.validateName(g.base.schema, i.name);
    const wall = try recognizeWall(g, i.wall_id);
    const b: Bounds = .{ .offset = i.offset_along_wall, .sill = i.sill_height, .w = i.width, .h = i.height };
    try validateOpening(g, wall, i.wall_id, 0, b);
    const context = try ctx.resolve(g, wall.storey_id);
    const owner = context.owner_history;
    try products.checkGuids(g.o.?, g.base, i.random_bytes, 2, 5);
    const at = try local(g, try g.link(i.wall_id, 5), openingOrigin(wall, b), null);
    const opening = try product(g, "IFCOPENINGELEMENT", gid(i.random_bytes, 0), owner, "Opening", at, try openingShape(g, 0, &context, b, wall.thickness, .{ 0, 0, 0 }), 0, 0);
    const win_shape = try frameShape(g, 0, &context, b, i.frame_width, i.frame_depth, &.{try style(g, i.frame_rgba)}, &.{try style(g, i.glass_rgba)}, door);
    const win = try product(g, if (door) "IFCDOOR" else "IFCWINDOW", gid(i.random_bytes, 1), owner, i.name, try local(g, at, .{ 0, 0, 0 }, null), win_shape, b.h, b.w);
    try relation(g, "IFCRELVOIDSELEMENT", gid(i.random_bytes, 2), owner, ref(i.wall_id), ref(opening));
    try relation(g, "IFCRELFILLSELEMENT", gid(i.random_bytes, 3), owner, ref(opening), ref(win));
    try relation(g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", gid(i.random_bytes, 4), owner, list(&.{ref(win)}), ref(wall.storey_id));
    return .{ .wall_id = i.wall_id, .opening_id = opening, .window_id = win };
}

pub const Window = struct { window_id: u64, opening_id: u64, wall_id: u64, offset_along_wall: f64, sill_height: f64, width: f64, height: f64, shared_representation: bool, shared_placement: bool };
pub fn recognizeHostedWindow(g: *const Graph, id: u64) !Window {
    @branchHint(.cold);
    try g.requireSchema();
    return (try windowAssembly(g, id, false)).window;
}
pub fn recognizeHostedDoor(g: *const Graph, id: u64) !Window {
    @branchHint(.cold);
    return (try windowAssembly(g, id, true)).window;
}
fn windowAssembly(g: *const Graph, id: u64, door: bool) !struct { window: Window, wall: Wall } {
    @branchHint(.cold);
    if (!g.isA(id, if (door) "IFCDOOR" else "IFCWINDOW")) return if (door) error.NotADoor else error.NotAWindow;
    const opening = try inverse(g, id, "IFCRELFILLSELEMENT", 5, 4);
    if (!g.isA(opening, "IFCOPENINGELEMENT")) return error.MissingOpening;
    const host = try inverse(g, opening, "IFCRELVOIDSELEMENT", 5, 4);
    const wall = try recognizeWall(g, host);
    const b = try openingBounds(g, opening, host, wall);
    return .{ .wall = wall, .window = .{ .window_id = id, .opening_id = opening, .wall_id = host, .offset_along_wall = b.offset, .sill_height = b.sill, .width = b.w, .height = b.h, .shared_representation = try shared(g, id, 6, &.{}), .shared_placement = try shared(g, id, 5, &.{}) } };
}
pub const WallUpdate = struct { wall_id: u64, start: ?XY = null, end: ?XY = null, base_z: ?f64 = null, thickness: ?f64 = null, height: ?f64 = null };
pub const WindowUpdate = struct { window_id: u64, offset_along_wall: ?f64 = null, sill_height: ?f64 = null, width: ?f64 = null, height: ?f64 = null };

fn moveOpening(g: *const Graph, opening: u64, parent: u64, origin: Vec3) !void {
    @branchHint(.cold);
    const old = try g.link(opening, 5);
    const fills = try common.openingFillings(g, opening);
    for (fills) |fill| {
        const win_at = try g.link(fill, 5);
        if (win_at == old) continue;
        if (!g.is(win_at, "IFCLOCALPLACEMENT") or try g.link(win_at, 0) != old) return error.UnsupportedPlacement;
    }
    if (try g.link(old, 0) == parent) {
        const frame = try g.axis(try g.link(old, 1));
        if (near(frame.origin[0], origin[0]) and near(frame.origin[1], origin[1]) and near(frame.origin[2], origin[2])) return;
    }
    const at = try changePlacement(g, opening, parent, try axis3(g, origin, null), try shared(g, opening, 5, fills));
    if (at != old) {
        for (fills) |fill| {
            const win_at = try g.link(fill, 5);
            if (win_at == old) {
                try g.set(fill, 5, ref(at));
                continue;
            }
            if (try g.link(win_at, 0) == at) continue;
            _ = try changePlacement(g, fill, at, try g.link(win_at, 1), try common.sharedExcept(g, fill, 5, &.{}, fills));
        }
    }
}
pub fn updateWall(g: *const Graph, i: WallUpdate) !Ids {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    try g.requireSchema();
    const w = try recognizeWall(g, i.wall_id);
    var ends = w.ends;
    if (i.start != null or i.end != null or i.thickness != null) {
        ends.skew = .{ 0, 0 };
        try removeConnections(g, i.wall_id);
    }
    var changes = Replacements.begin(g);
    const result = try reshapeWall(g, &changes, i, w, ends, 0, false);
    try changes.finish(g);
    return result;
}
noinline fn reshapeWall(g: *const Graph, changes: *Replacements, i: WallUpdate, w: Wall, detail: WallEnds, start_shift: f64, force: bool) !Ids {
    var ends = detail;
    const context = try ctx.resolve(g, w.storey_id);
    const t = i.thickness orelse w.thickness;
    if (t != w.thickness and try layerLocked(g, i.wall_id)) return error.MaterialLayerSetThicknessLocked;
    const h = i.height orelse w.height;
    const f = try layout(i.start orelse w.start_local, i.end orelse w.end_local, i.base_z orelse w.base_z, t, h);
    // Keep clipping planes fixed in the storey frame when the centerline moves.
    for (ends.clips[0..ends.count]) |*p| {
        const nx = w.x_dir[0] * p.normal[0] - w.x_dir[1] * p.normal[1];
        const ny = w.x_dir[1] * p.normal[0] + w.x_dir[0] * p.normal[1];
        const x = w.start_local[0] + w.x_dir[0] * p.origin[0] - w.x_dir[1] * p.origin[1] - f.origin[0];
        const y = w.start_local[1] + w.x_dir[1] * p.origin[0] + w.x_dir[0] * p.origin[1] - f.origin[1];
        p.origin = .{ x * f.x[0] + y * f.x[1], -x * f.x[1] + y * f.x[0], w.base_z + p.origin[2] - f.origin[2] };
        p.normal = .{ nx * f.x[0] + ny * f.x[1], -nx * f.x[1] + ny * f.x[0], p.normal[2] };
    }
    try activePlanes(&ends, f.length, t, h, context.metres_per_unit);
    const opening_bounds = try g.a.alloc(Bounds, w.opening_ids.len);
    for (w.opening_ids, opening_bounds) |id, *b| {
        b.* = try openingBounds(g, id, i.wall_id, w);
        b.offset -= start_shift;
        if (!safeAlong(b.*, f.length, ends.skew) and force) return error.JoinClipsOpening;
        try fits(b.*, f.length, h);
        try openingClearance(b.*, t, ends, context.metres_per_unit);
    }
    const changed_shape = force or ends.count != 0 or w.ends.count != 0 or !std.meta.eql(ends.skew, w.ends.skew) or !near(f.length, w.length) or t != w.thickness or h != w.height;
    const recenter = changed_shape and (w.body_start[0] != 0 or w.body_start[1] != 0 or w.body_start[2] != 0);
    const new_origin: Vec3 = if (changed_shape) f.origin else .{
        f.origin[0] - f.x[0] * w.body_start[0] + f.x[1] * w.body_start[1],
        f.origin[1] - f.x[1] * w.body_start[0] - f.x[0] * w.body_start[1],
        f.origin[2] - w.body_start[2],
    };
    const old_at = try g.link(i.wall_id, 5);
    const moving = i.start != null or i.end != null or i.base_z != null or recenter;
    const at = if (moving) try changePlacement(g, i.wall_id, context.placement, try axis3(g, new_origin, f.x), w.shared_placement) else old_at;
    for (w.opening_ids, opening_bounds) |id, b| {
        const ob = try singleBox(g, id, false);
        const base: Vec3 = if (changed_shape) .{ 0, 0, 0 } else w.body_start;
        const placement = try g.transform(try g.link(id, 5), old_at);
        var center = ob.center;
        if (t != w.thickness) {
            // Recenter the cut across the new wall while preserving the opening's
            // own origin and the fill's relative X, Y and Z coordinates.
            center[1] = w.body_start[1] - placement.origin[1];
            const private = if (try shared(g, id, 6, &.{})) 0 else id;
            const before = try ShapeEndpoints.read(g, id);
            try changes.assign(g, id, before, try openingShape(g, private, &context, b, t, center));
        }
        if (moving or t != w.thickness) try moveOpening(g, id, at, .{ base[0] + b.offset + b.w / 2 - center[0], base[1] - w.body_start[1] + placement.origin[1], base[2] + b.sill - center[2] });
    }
    if (changed_shape) {
        const before = try ShapeEndpoints.read(g, i.wall_id);
        try changes.assign(g, i.wall_id, before, try wallShape(g, if (w.shared_representation) 0 else i.wall_id, &context, f.length, t, h, ends, try wallStyles(g, w)));
    }
    return .{ .wall_id = i.wall_id };
}
/// Representation.Items is a SET. Identify the perimeter by dimensions and
/// position, independently of STEP order, before replacing a foreign frame.
fn readFrame(g: *const Graph, win: Window, door: bool) !struct { width: f64, depth: f64, styles: []const V, glass: []const V } {
    @branchHint(.cold);
    const items = try bodyItems(g, win.window_id, false);
    if (items.len != 5 - @as(usize, @intFromBool(door))) return error.UnsupportedWindowFrame;
    const at = try g.transform(try g.link(win.window_id, 5), try g.link(win.opening_id, 5));
    try checkAxes(at);
    for (at.origin) |coord| if (!near(coord, 0)) return error.UnsupportedWindowFrame;
    var rects: [5]Rect = undefined;
    var bottom: ?Rect = null;
    for (items, rects[0..items.len]) |item, *r| {
        r.* = rect(g, item) catch |err| return if (err == error.OutOfMemory) err else error.UnsupportedWindowFrame;
        if (near(r.center[2], if (door) win.height - r.h else 0) and near(r.w, win.width)) bottom = r.*;
    }
    const rail = bottom orelse return error.UnsupportedWindowFrame;
    const sill: f64 = if (door) 0 else rail.h;
    const inner_h = win.height - rail.h - sill;
    const dx = (win.width - rail.h) / 2;
    var mask: u5 = @intFromBool(door);
    var glass: u64 = 0;
    for (rects[0..items.len]) |r| {
        if (!near(r.center[1], 0)) return error.UnsupportedWindowFrame;
        const part: u3 = if (near(r.w, win.width) and near(r.h, rail.h) and near(r.d, rail.d) and near(r.center[0], 0))
            (if (near(r.center[2], 0)) @as(u3, 0) else if (near(r.center[2], win.height - rail.h)) @as(u3, 1) else return error.UnsupportedWindowFrame)
        else if (near(r.center[2], sill) and near(r.h, inner_h) and near(r.w, rail.h) and near(r.d, rail.d))
            (if (near(r.center[0], -dx)) @as(u3, 2) else if (near(r.center[0], dx)) @as(u3, 3) else return error.UnsupportedWindowFrame)
        else if (near(r.center[2], sill) and near(r.h, inner_h) and near(r.w, win.width - 2 * rail.h) and near(r.center[0], 0) and near(r.d, rail.d / (if (door) @as(f64, 2) else 4))) @as(u3, 4) else return error.UnsupportedWindowFrame;
        mask |= @as(u5, 1) << part;
        if (part == 4) glass = r.item;
    }
    if (mask != 31) return error.UnsupportedWindowFrame;
    return .{ .width = rail.h, .depth = rail.d, .styles = try stylesOf(g, rail.item), .glass = try stylesOf(g, glass) };
}
pub fn updateHostedWindow(g: *const Graph, i: WindowUpdate) !Ids {
    @branchHint(.cold);
    return updateHostedOpening(g, i, false);
}
pub fn updateHostedDoor(g: *const Graph, i: DoorUpdate) !Ids {
    @branchHint(.cold);
    return updateHostedOpening(g, .{ .window_id = i.door_id, .offset_along_wall = i.offset_along_wall, .sill_height = i.sill_height, .width = i.width, .height = i.height }, true);
}
fn updateHostedOpening(g: *const Graph, i: WindowUpdate, door: bool) !Ids {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    try g.requireSchema();
    const assembly = try windowAssembly(g, i.window_id, door);
    const win = assembly.window;
    const wall = assembly.wall;
    const context = try ctx.resolve(g, wall.storey_id);
    const b: Bounds = .{ .offset = i.offset_along_wall orelse win.offset_along_wall, .sill = i.sill_height orelse win.sill_height, .w = i.width orelse win.width, .h = i.height orelse win.height };
    try validateOpening(g, wall, win.wall_id, win.opening_id, b);
    const resize = b.w != win.width or b.h != win.height;
    if (resize and (try common.openingFillings(g, win.opening_id)).len > 1) return error.AmbiguousHost;
    const frame = if (resize) (readFrame(g, win, door) catch |err| return if (door and err != error.OutOfMemory) error.UnsupportedDoorFrame else err) else null;
    const ob = try singleBox(g, win.opening_id, false);
    var origin = openingOrigin(wall, b);
    if (!resize) for (0..3) |k| {
        origin[k] -= ob.center[k];
    };
    try moveOpening(g, win.opening_id, try g.link(win.wall_id, 5), origin);
    if (frame) |f| {
        try assignShape(g, win.opening_id, try openingShape(g, if (try shared(g, win.opening_id, 6, &.{})) 0 else win.opening_id, &context, b, wall.thickness, .{ 0, 0, 0 }));
        try assignShape(g, i.window_id, try frameShape(g, if (win.shared_representation) 0 else i.window_id, &context, b, f.width, f.depth, f.styles, f.glass, door));
        try g.set(i.window_id, 8, real(b.h));
        try g.set(i.window_id, 9, real(b.w));
    }
    return .{ .wall_id = win.wall_id, .opening_id = win.opening_id, .window_id = i.window_id };
}

fn hasLayers(g: *const Graph, id: u64) !bool {
    @branchHint(.cold);
    for (try g.related(id, "IFCRELASSOCIATESMATERIAL")) |r| {
        const material = try g.link(r, 5);
        if (g.is(material, "IFCMATERIALLAYERSET") or g.isA(material, "IFCMATERIALLAYERSETUSAGE")) return true;
    }
    return false;
}
fn layerLocked(g: *const Graph, id: u64) !bool {
    @branchHint(.cold);
    if (try hasLayers(g, id)) return true;
    for (try g.related(id, "IFCRELDEFINESBYTYPE")) |r| if (try hasLayers(g, try g.link(r, 5))) return true;
    return false;
}

pub const DoorInput = struct {
    wall_id: u64,
    offset_along_wall: f64,
    sill_height: f64 = 0,
    width: f64,
    height: f64,
    frame_width: f64,
    frame_depth: f64,
    name: []const u8,
    frame_rgba: Color = .{ 0.28, 0.22, 0.18, 1 },
    panel_rgba: Color = .{ 0.62, 0.48, 0.34, 1 },
    random_bytes: []const u8,
};
pub const DoorUpdate = struct { door_id: u64, offset_along_wall: ?f64 = null, sill_height: ?f64 = null, width: ?f64 = null, height: ?f64 = null };

fn safeAlong(b: Bounds, length: f64, skew: XY) bool {
    return b.offset + 1e-9 >= @abs(skew[0]) and b.offset + b.w <= length - @abs(skew[1]) + 1e-9;
}
fn wallStyles(g: *const Graph, w: Wall) ![]const V {
    const styles = try stylesOf(g, w.top_item_id);
    return if (styles.len == 0 and w.solid_id != w.top_item_id) stylesOf(g, w.solid_id) else styles;
}
fn openingClearance(b: Bounds, t: f64, ends: WallEnds, scale: f64) !void {
    for (ends.clips[0..ends.count]) |p| {
        const x = if (p.normal[0] > 0) b.offset + b.w else b.offset;
        const y = if (p.normal[1] > 0) t / 2 else -t / 2;
        if (p.distance(x, y, b.sill + b.h) > -0.001 / scale) return error.OpeningIntersectsRoofClip;
    }
}
fn activePlanes(ends: *WallEnds, length: f64, t: f64, h: f64, scale: f64) !void {
    const pts = footprint(length, t, ends.skew);
    var count: u32 = 0;
    for (ends.clips[0..ends.count]) |p| {
        var high = -std.math.inf(f64);
        for (pts) |v| high = @max(high, p.distance(v[0], v[1], 0));
        if (high + h * p.normal[2] <= 0.001 / scale) continue;
        if (high > -@max(0.01 / scale, 0.001 * h)) return error.ClipErasesWall;
        ends.clips[count] = p;
        count += 1;
    }
    ends.count = count;
}
const connection = "IFCRELCONNECTSPATHELEMENTS";
fn removeConnections(g: *const Graph, id: u64) !void {
    for (try g.related(id, connection)) |r| if (try g.link(r, 5) == id or try g.link(r, 6) == id) {
        try g.o.?.delete(g.base, try deps.properties.rowFor(g.o.?, g.base, r));
    };
}
pub const WallDetails = struct {
    wall_id: u64,
    start_skew: f64,
    end_skew: f64,
    safe_start_x: f64,
    safe_end_x: f64,
    clip_count: u32,
    connected_wall_ids: []const u64,
};
pub noinline fn recognizeWallDetails(g: *const Graph, id: u64) !WallDetails {
    const w = try recognizeWall(g, id);
    var ids: std.ArrayList(u64) = .empty;
    for (try g.related(id, connection)) |r| {
        const a = try g.link(r, 5);
        const b = try g.link(r, 6);
        if (a == id or b == id) try ids.append(g.a, if (a == id) b else a);
    }
    std.sort.heap(u64, ids.items, {}, std.sort.asc(u64));
    return .{
        .wall_id = id,
        .start_skew = w.ends.skew[0],
        .end_skew = w.ends.skew[1],
        .safe_start_x = @abs(w.ends.skew[0]),
        .safe_end_x = w.length - @abs(w.ends.skew[1]),
        .clip_count = w.ends.count,
        .connected_wall_ids = ids.items,
    };
}
pub noinline fn unjoinWall(g: *const Graph, id: u64) !common.SingleId {
    errdefer g.o.?.abort();
    const w = try recognizeWall(g, id);
    try removeConnections(g, id);
    var ends = w.ends;
    ends.skew = .{ 0, 0 };
    var changes = Replacements.begin(g);
    if (!std.meta.eql(ends.skew, w.ends.skew)) _ = try reshapeWall(g, &changes, .{ .wall_id = id }, w, ends, 0, true);
    try changes.finish(g);
    return .{ .id = id };
}

pub const WallJoinInput = struct { wall_a_id: u64, wall_b_id: u64, mode: enum { auto, l_miter, l_butt, t_butt } = .auto, max_extension: ?f64 = null, min_angle_radians: f64 = std.math.pi / 12.0, owner_history: ?u64 = null, random_bytes: []const u8 };
const End = enum {
    ATSTART,
    ATEND,
    ATPATH,
    fn away(e: End) f64 {
        return if (e == .ATEND) -1 else 1;
    }
    fn at(s: f64, length: f64, reach: f64) !End {
        if (s <= 1e-8) return .ATSTART;
        if (s >= length - 1e-8) return .ATEND;
        // A face-justified endpoint may lie inside the crossing wall's
        // footprint. Project its half-width onto this wall's axis.
        const start = s <= reach + 1e-8;
        const end = length - s <= reach + 1e-8;
        if (start and end) return error.AmbiguousWallJunction;
        return if (start) .ATSTART else if (end) .ATEND else .ATPATH;
    }
};
fn existingEnd(g: *const Graph, r: u64, id: u64) !End {
    const slot: usize = if (try g.link(r, 5) == id) 10 else 9;
    inline for (.{ End.ATSTART, End.ATEND, End.ATPATH }) |e| if (g.eq(r, slot, .enum_, @tagName(e))) return e;
    return error.InvalidJoinGeometry;
}
noinline fn trimEnd(g: *const Graph, changes: *Replacements, id: u64, w: Wall, end: End, s: f64, skew: f64, scale: f64) !void {
    if (end == .ATPATH) return;
    var ends = w.ends;
    const start = end == .ATSTART;
    ends.skew[@intFromBool(!start)] = skew;
    if (near(w.ends.skew[@intFromBool(!start)], skew) and near(s, if (start) 0 else w.length)) return;
    const p = common.advance(w.start_local, w.x_dir[0..2].*, s);
    const len = if (start) w.length - s else s;
    const pts = footprint(len, w.thickness, ends.skew);
    if (len - @abs(ends.skew[1] - ends.skew[0]) < common.rings.separation(&pts, scale)) return error.JoinCollapsesWall;
    common.rings.validate(g.a, &.{&pts}, scale) catch |err| return if (err == error.OutOfMemory) err else error.JoinCollapsesWall;
    _ = try reshapeWall(g, changes, .{ .wall_id = id, .start = if (start) p else null, .end = if (start) null else p }, w, ends, if (start) s else 0, true);
}
pub noinline fn joinWalls(g: *const Graph, i: WallJoinInput) !Ids {
    errdefer g.o.?.abort();
    const ids = [2]u64{ i.wall_a_id, i.wall_b_id };
    if (ids[0] == ids[1]) return error.SameWallJoin;
    const walls = [2]Wall{ try recognizeWall(g, ids[0]), try recognizeWall(g, ids[1]) };
    const a = walls[0];
    const b = walls[1];
    if (a.storey_id != b.storey_id) return error.CrossStoreyJoin;
    if (@max(a.base_z, b.base_z) >= @min(a.base_z + a.height, b.base_z + b.height)) return error.DisjointWallElevation;
    const ua = a.x_dir[0..2].*;
    const ub = b.x_dir[0..2].*;
    const cross = common.cross(ua, ub);
    const sine = @abs(cross);
    if (sine <= 1e-6) return error.ParallelOrCollinearWalls;
    const d = common.sub(b.start_local, a.start_local);
    var stations = [2]f64{ common.cross(d, ub) / cross, common.cross(d, ua) / cross };
    const extension = i.max_extension orelse 2 * @max(a.thickness, b.thickness);
    if (!(std.math.isFinite(extension) and extension >= 0 and i.min_angle_radians >= 0 and i.min_angle_radians <= std.math.pi / 2.0)) return error.InvalidJoinGeometry;
    var ends: [2]End = undefined;
    var rel: u64 = 0;
    for (walls, ids, stations, 0..) |w, id, s, k| {
        for (try g.related(id, connection)) |r| if (try g.link(r, 5) == ids[1 - k] or try g.link(r, 6) == ids[1 - k]) {
            if (rel != 0 and rel != r) return error.AmbiguousWallJunction;
            rel = r;
            ends[k] = try existingEnd(g, r, id);
        };
        if (rel == 0) ends[k] = try End.at(s, w.length, walls[1 - k].thickness / (2 * sine));
        if (rel == 0 and (s < -extension or s > w.length + extension)) return error.WallsDoNotMeet;
        for (try g.related(id, connection)) |r| {
            if (r == rel) continue;
            const prev = try existingEnd(g, r, id);
            if (ends[k] != .ATPATH) {
                if (prev == ends[k]) return error.AmbiguousWallJunction;
            } else if (prev != .ATPATH) {
                const other_id = if (try g.link(r, 5) == id) try g.link(r, 6) else try g.link(r, 5);
                if (recognizeWall(g, other_id)) |other| {
                    const uo = other.x_dir[0..2].*;
                    const cr = common.cross(w.x_dir[0..2].*, uo);
                    if (@abs(cr) > 1e-6) {
                        const s_prev = common.cross(common.sub(other.start_local, w.start_local), uo) / cr;
                        if (@abs(s - s_prev) <= other.thickness / (2 * @abs(cr)) + 1e-6) return error.AmbiguousWallJunction;
                    }
                } else |_| {}
            }
        }
    }
    if (ends[0] == .ATPATH and ends[1] == .ATPATH) return error.AmbiguousWallJunction;
    const tee = ends[0] == .ATPATH or ends[1] == .ATPATH;
    if (i.mode == .t_butt and ends[0] != .ATPATH or tee and (i.mode == .l_butt or i.mode == .l_miter) or !tee and i.mode == .t_butt) return error.InvalidJoinGeometry;
    const cosine = common.dot(ua, ub) * ends[0].away() * ends[1].away();
    const angle = std.math.atan2(sine, if (tee) @abs(cosine) else cosine);
    if (angle < i.min_angle_radians) return error.AcuteWallJoin;
    if (angle > std.math.pi - i.min_angle_radians) return error.ParallelOrCollinearWalls;
    const ha = a.thickness / 2;
    const hb = b.thickness / 2;
    var skews: XY = undefined;
    if (tee or i.mode == .l_butt) {
        skews = .{ ha * common.dot(ua, ub) / cross, -hb * common.dot(ua, ub) / cross };
        stations[0] += ends[0].away() * hb / sine * (if (tee) @as(f64, 1) else -1);
        stations[1] += ends[1].away() * ha / sine;
    } else {
        const signed = std.math.copysign(sine, cross * ends[0].away() * ends[1].away());
        skews = .{ (hb + ha * cosine) / signed, -(ha + hb * cosine) / signed };
    }
    const context = try ctx.resolveWithOwner(g, a.storey_id, i.owner_history);
    if (rel == 0) try products.checkGuids(g.o.?, g.base, i.random_bytes, 1, 1);
    var changes = Replacements.begin(g);
    for (walls, ids, ends, stations, skews) |w, id, e, s, sk| try trimEnd(g, &changes, id, w, e, s, sk, context.metres_per_unit);
    try changes.finish(g);
    if (rel == 0) {
        const guid = gid(i.random_bytes, 0);
        rel = try g.create(connection, &.{ str(&guid), ref(context.owner_history), .omitted, .omitted, .omitted, ref(ids[0]), ref(ids[1]), list(&.{}), list(&.{}), .{ .enumeration = @tagName(ends[1]) }, .{ .enumeration = @tagName(ends[0]) } });
    }
    return .{ .wall_id = ids[0], .opening_id = ids[1], .window_id = rel };
}
pub const WallRoofClipInput = struct { wall_id: u64, roof_id: u64 };
const shell = @import("bim_shell.zig");
fn transformPlane(f: ctx.Transform, p: Plane) Plane {
    const t = f.compose(.{ .origin = p.origin, .axes = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, p.normal } });
    return .{ .origin = t.origin, .normal = t.axes[2] };
}
pub noinline fn clipWallToRoof(g: *const Graph, i: WallRoofClipInput) !common.SingleId {
    errdefer g.o.?.abort();
    const w = try recognizeWall(g, i.wall_id);
    const wat = try g.link(i.wall_id, 5);
    var ends = w.ends;
    ends.count = 0;
    var f: ctx.Transform = undefined;
    var plan: common.Ring = undefined;
    if (g.isA(i.roof_id, "IFCSLAB") or g.eq(i.roof_id, 8, .enum_, "GABLE_ROOF")) {
        const roof = try shell.recognizeGableRoof(g, i.roof_id);
        f = try g.relativePlacement(try g.link(roof.roof_id, 5), wat);
        const len = std.math.hypot(roof.ridge_end[0] - roof.ridge_start[0], roof.ridge_end[1] - roof.ridge_start[1]);
        const h = roof.span / 2;
        plan = try g.a.dupe(XY, &.{ .{ 0, -h }, .{ len, -h }, .{ len, h }, .{ 0, h } });
        for (0..2) |k| ends.clips[k] = .{ .origin = .{ 0, 0, h * @tan(roof.pitch_radians) }, .normal = .{ 0, if (k == 0) -@sin(roof.pitch_radians) else @sin(roof.pitch_radians), @cos(roof.pitch_radians) } };
        ends.count = 2;
    } else {
        const roof = try shell.recognizeRoof(g, i.roof_id);
        f = try g.relativePlacement(try g.link(roof.storey_id, 5), wat);
        plan = roof.outline;
        const u = roof.slope_direction;
        var low = plan[0];
        for (plan) |pt| if (common.dot(pt, u) < common.dot(low, u)) {
            low = pt;
        };
        ends.clips[0] = .{ .origin = .{ low[0], low[1], roof.eave_z }, .normal = .{ -u[0] * @sin(roof.pitch_radians), -u[1] * @sin(roof.pitch_radians), @cos(roof.pitch_radians) } };
        ends.count = 1;
    }
    for (0..3) |k| f.origin[k] -= w.body_start[k];
    const projected = try g.a.alloc(XY, plan.len);
    for (plan, projected) |v, *out| out.* = f.compose(.{ .origin = .{ v[0], v[1], 0 } }).origin[0..2].*;
    const corners = footprint(w.length, w.thickness, ends.skew);
    if (!overlaps(&corners, projected)) return error.WallOutsideRoofFootprint;
    for (ends.clips[0..ends.count]) |*p| {
        p.* = transformPlane(f, p.*);
        if (p.normal[2] <= 1e-6) return error.UnsupportedPlacement;
    }
    const scale = (try ctx.resolve(g, w.storey_id)).metres_per_unit;
    try activePlanes(&ends, w.length, w.thickness, w.height, scale);
    if (ends.count == 0) return error.WallBelowRoof;
    for (w.opening_ids) |id| try openingClearance(try openingBounds(g, id, i.wall_id, w), w.thickness, ends, scale);
    try replaceClips(g, i.wall_id, w, ends);
    return .{ .id = i.wall_id };
}
fn overlaps(a: common.Ring, b: common.Ring) bool {
    if (common.rings.inside(a, b[0]) or common.rings.inside(b, a[0])) return true;
    for (a, 0..) |p, j| for (b, 0..) |q, k| {
        if (common.rings.segmentDistance(p, a[(j + 1) % a.len], q, b[(k + 1) % b.len]) <= 1e-9) return true;
    };
    return false;
}
pub noinline fn unclipWall(g: *const Graph, id: u64) !common.SingleId {
    errdefer g.o.?.abort();
    const w = try recognizeWall(g, id);
    if (w.ends.count != 0) {
        var ends = w.ends;
        ends.count = 0;
        try replaceClips(g, id, w, ends);
    }
    return .{ .id = id };
}
