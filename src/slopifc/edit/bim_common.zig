//! Shared geometry and relationship primitives for interactive BIM edits.
pub const deps = @import("bim_host.zig").bim_dependencies;
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = deps.construct;
const Graph = ctx.Graph;
const V = ctx.Value;
const ref = ctx.ref;
const str = ctx.str;
const real = ctx.real;
const list = ctx.list;
const Vec3 = ctx.Vec3;
pub const XY = [2]f64;
pub const Color = [4]f64;
pub const Rect = struct { center: Vec3, w: f64, d: f64, h: f64, item: u64, skew: XY = .{ 0, 0 } };
pub const SingleId = struct { id: u64 };
pub fn point(g: *const Graph, coords: []const f64) !u64 {
    @branchHint(.cold);
    var v: [3]V = undefined;
    for (coords, 0..) |n, i| v[i] = real(n);
    return g.create("IFCCARTESIANPOINT", &.{list(v[0..coords.len])});
}
pub fn direction(g: *const Graph, v: Vec3) !u64 {
    @branchHint(.cold);
    return g.create("IFCDIRECTION", &.{list(&.{ real(v[0]), real(v[1]), real(v[2]) })});
}
pub fn axis3(g: *const Graph, xyz: Vec3, x: ?Vec3) !u64 {
    @branchHint(.cold);
    return g.create("IFCAXIS2PLACEMENT3D", &.{ ref(try point(g, &xyz)), ref(if (x != null) try direction(g, .{ 0, 0, 1 }) else 0), ref(if (x) |vec| try direction(g, vec) else 0) });
}
pub fn local(g: *const Graph, parent: u64, xyz: Vec3, x: ?Vec3) !u64 {
    @branchHint(.cold);
    return g.create("IFCLOCALPLACEMENT", &.{ ref(parent), ref(try axis3(g, xyz, x)) });
}
pub noinline fn positive(ns: []const f64) !void {
    @branchHint(.cold);
    try c.finite(ns);
    for (ns) |n| if (n <= 0) return error.InvalidDimensions;
}
pub fn box(g: *const Graph, center: Vec3, width: f64, depth: f64, height: f64) !u64 {
    @branchHint(.cold);
    try positive(&.{ width, depth, height });
    const pos = try g.create("IFCAXIS2PLACEMENT2D", &.{ ref(try point(g, &center[0..2].*)), .omitted });
    const profile = try g.create("IFCRECTANGLEPROFILEDEF", &.{ .{ .enumeration = "AREA" }, .omitted, ref(pos), real(width), real(depth) });
    return g.create("IFCEXTRUDEDAREASOLID", &.{ ref(profile), ref(try axis3(g, .{ 0, 0, center[2] }, null)), ref(try direction(g, .{ 0, 0, 1 })), real(height) });
}
pub fn style(g: *const Graph, rgba: Color) !V {
    return cachedStyle(g, rgba, null);
}

pub fn bodyStyles(g: *const Graph, rgba: ?Color, name: ?[]const u8) ![]const V {
    if (name) |label| {
        if (rgba == null) return error.InvalidColour;
        if (std.mem.trim(u8, label, " \t\r\n").len == 0) return error.MalformedValue;
    }
    const color = rgba orelse return &.{};
    return g.a.dupe(V, &.{try cachedStyle(g, color, name)});
}

fn cachedStyle(g: *const Graph, rgba: Color, name: ?[]const u8) !V {
    @branchHint(.cold);
    const overlay = g.o.?;
    const cache = &overlay.body_styles;
    var key: [5]u64 = undefined;
    for (rgba, key[0..4]) |component, *bits| bits.* = if (component == 0) 0 else @bitCast(component);
    // Do not keep a pointer into the command buffer. Verify the actual name
    // on every hit, just like the color, so collisions cannot merge styles.
    key[4] = if (name) |label| std.hash.Wyhash.hash(0, label) else 0;
    if (cache.get(key)) |id| {
        if (matchesStyle(g, id, rgba, name) catch false) return ref(id);
        _ = cache.remove(key);
    }
    const created = try namedStyle(g, rgba, if (name) |label| str(label) else .omitted, true);
    if (cache.count() < deps.max_intern_entries)
        cache.put(overlay.allocator, key, created.ref) catch {};
    return created;
}

fn singleStyleRef(g: *const Graph, id: u64, index: usize) !u64 {
    var refs = try (try g.attr(id, index)).refs();
    const target = try refs.next() orelse return error.InvalidReference;
    if (try refs.next() != null) return error.InvalidReference;
    return target;
}

// A command can be aborted or undone, and any of the records can be
// edited independently. Never let a cached ID override live STEP values.
fn matchesStyle(g: *const Graph, id: u64, rgba: Color, name: ?[]const u8) !bool {
    const surface = if (g.base.schema == .ifc2x3) blk: {
        if (!g.is(id, "IFCPRESENTATIONSTYLEASSIGNMENT")) return false;
        break :blk try singleStyleRef(g, id, 0);
    } else id;
    if (!g.is(surface, "IFCSURFACESTYLE") or !g.eq(surface, 1, .enum_, "BOTH")) return false;
    const current = try readLabel(g, surface, 0);
    if (name) |label| {
        if (!std.mem.eql(u8, current orelse return false, label)) return false;
    } else if (current != null) return false;
    const rendering = try singleStyleRef(g, surface, 2);
    if (!g.is(rendering, "IFCSURFACESTYLERENDERING") or
        try ctx.number(try g.attr(rendering, 1)) != 1 - rgba[3] or
        !g.eq(rendering, 8, .enum_, "NOTDEFINED")) return false;
    for (2..8) |i| if ((try g.attr(rendering, i)).kind != .omitted) return false;
    const rgb = try g.link(rendering, 0);
    if (!g.is(rgb, "IFCCOLOURRGB") or (try g.attr(rgb, 0)).kind != .omitted) return false;
    for (0..3) |i| if (try ctx.number(try g.attr(rgb, i + 1)) != rgba[i]) return false;
    return true;
}

pub fn namedStyle(g: *const Graph, rgba: Color, name: V, both: bool) !V {
    try c.finite(&rgba);
    for (rgba) |v| if (v < 0 or v > 1) return error.InvalidColour;
    const rgb = ref(try g.create("IFCCOLOURRGB", &.{ .omitted, real(rgba[0]), real(rgba[1]), real(rgba[2]) }));
    const rendering = try g.create("IFCSURFACESTYLERENDERING", &.{ rgb, real(1 - rgba[3]), .omitted, .omitted, .omitted, .omitted, .omitted, .omitted, .{ .enumeration = "NOTDEFINED" } });
    const surface = ref(try g.create("IFCSURFACESTYLE", &.{ name, .{ .enumeration = if (both) "BOTH" else "POSITIVE" }, list(&.{ref(rendering)}) }));
    return if (g.base.schema == .ifc2x3) ref(try g.create("IFCPRESENTATIONSTYLEASSIGNMENT", &.{list(&.{surface})})) else surface;
}
pub fn applyStyle(g: *const Graph, item: u64, styles: []const V) !void {
    @branchHint(.cold);
    if (styles.len > 0) _ = try g.create("IFCSTYLEDITEM", &.{ ref(item), list(styles), .omitted });
}
pub fn stylesOf(g: *const Graph, item: u64) ![]const V {
    @branchHint(.cold);
    for (try g.related(item, "IFCSTYLEDITEM")) |id| if (try g.link(id, 0) == item) {
        const ids = try g.refs(id, 1);
        const vals = try g.a.alloc(V, ids.len);
        for (ids, vals) |i, *v| v.* = ref(i);
        return vals;
    };
    return &.{};
}
pub fn shape(g: *const Graph, product_id: u64, context: u64, label: []const u8, kind: []const u8, items: []const V) !V {
    @branchHint(.cold);
    // Keep a private shape's identity and inverse membership (IfcShapeModel.WR11).
    // A shared definition or shape instead gets a private path from the occurrence.
    if (product_id != 0) {
        const pds = try g.link(product_id, 6);
        for (try g.refs(pds, 2)) |old| {
            if (!g.eq(old, 1, .string, label)) continue;
            if (!g.is(old, "IFCSHAPEREPRESENTATION")) return error.UnsupportedBody;
            const holders = try g.holders(old, &.{ "IFCPRODUCTREPRESENTATION", "IFCSHAPEASPECT", "IFCREPRESENTATIONMAP" });
            for (holders) |h| {
                if (h != pds) break;
            } else {
                try g.set(old, 0, ref(context));
                try g.set(old, 2, str(kind));
                try g.set(old, 3, list(items));
                return ref(old);
            }
        }
    }
    return ref(try g.create("IFCSHAPEREPRESENTATION", &.{ ref(context), str(label), str(kind), list(items) }));
}
pub fn definition(g: *const Graph, product_id: u64, reps: []const V) !u64 {
    @branchHint(.cold);
    if (product_id != 0) {
        // Refuse to silently discard an unrelated plan, footprint or clearance representation.
        for (try g.refs(try g.link(product_id, 6), 2)) |old| {
            const label = try g.attr(old, 1);
            for (reps) |rep| {
                if (g.eq(rep.ref, 1, .string, label.payload)) break;
            } else return error.UnsupportedBody;
        }
    }
    if (product_id != 0) {
        const id = try g.link(product_id, 6);
        try g.set(id, 2, list(reps));
        return id;
    }
    return g.create("IFCPRODUCTDEFINITIONSHAPE", &.{ .omitted, .omitted, list(reps) });
}
pub fn body(g: *const Graph, product_id: u64, context: u64, items: []const V) !V {
    @branchHint(.cold);
    return shape(g, product_id, context, "Body", "SweptSolid", items);
}
pub fn gid(bytes: []const u8, i: usize) [22]u8 {
    @branchHint(.cold);
    return deps.authoring.globalId(bytes[16 * i ..][0..16].*);
}
pub fn relation(g: *const Graph, name: []const u8, id: [22]u8, owner: u64, a: V, b: V) !void {
    @branchHint(.cold);
    _ = try g.create(name, &.{ str(&id), ref(owner), .omitted, .omitted, a, b });
}
pub noinline fn layout(start: XY, end: XY, z: f64, t: f64, h: f64) !struct { length: f64, x: Vec3, origin: Vec3 } {
    @branchHint(.cold);
    try positive(&.{ t, h });
    try c.finite(&.{ start[0], start[1], end[0], end[1], z });
    const dx = end[0] - start[0];
    const dy = end[1] - start[1];
    const scale = @max(@abs(dx), @abs(dy));
    try positive(&.{scale});
    const x = dx / scale;
    const y = dy / scale;
    const len = scale * @sqrt(x * x + y * y);
    try positive(&.{len});
    return .{ .length = len, .x = .{ dx / len, dy / len, 0 }, .origin = .{ start[0], start[1], z } };
}
pub fn near(x: f64, y: f64) bool {
    @branchHint(.cold);
    return @abs(x - y) <= 1e-9;
}
pub noinline fn checkAxes(frame: ctx.Transform) !void {
    @branchHint(.cold);
    for (frame.axes, 0..) |a, j| for (a, 0..) |n, k| if (!near(n, if (j == k) 1 else 0)) return error.UnsupportedPlacement;
}
pub fn rect(g: *const Graph, item: u64) !Rect {
    return readRect(g, item, false);
}
pub noinline fn readRect(g: *const Graph, item: u64, allow_skew: bool) !Rect {
    @branchHint(.cold);
    if (g.is(item, "IFCMAPPEDITEM")) return error.MappedRepresentation;
    if (g.is(item, "IFCBOOLEANCLIPPINGRESULT") or g.is(item, "IFCBOOLEANRESULT")) return error.ClippedSolid;
    if (!g.is(item, "IFCEXTRUDEDAREASOLID")) return error.MeshHost;
    const p = try g.link(item, 0);
    if (!g.eq(p, 0, .enum_, "AREA")) return error.NonRectangularProfile;
    const dir = try c.unit(try g.vector(try g.link(item, 2), "IFCDIRECTION"));
    if (!near(dir[0], 0) or !near(dir[1], 0) or !near(dir[2], 1)) return error.NonVerticalExtrusion;
    const solid_frame = try g.axis(try g.link(item, 1));
    if (g.is(p, "IFCARBITRARYCLOSEDPROFILEDEF")) {
        try checkAxes(solid_frame);
        const pts = try readPolyline2d(g, try g.link(p, 2), true);
        if (pts.len != 4 or std.meta.eql(pts[1], pts[3])) return error.NonRectangularProfile;
        // Walk the two horizontal sides in opposite directions. This also
        // excludes bow ties and profiles with more than two distinct Y rows.
        const k: usize = if (near(pts[0][1], pts[1][1])) 0 else 1;
        var a = pts[k];
        var b = pts[k + 1];
        var d = pts[(k + 3) % 4];
        var e = pts[(k + 2) % 4];
        if (!near(a[1], b[1]) or !near(d[1], e[1])) return error.NonRectangularProfile;
        if (a[1] > d[1]) {
            std.mem.swap(XY, &a, &d);
            std.mem.swap(XY, &b, &e);
        }
        if (a[0] > b[0]) {
            std.mem.swap(XY, &a, &b);
            std.mem.swap(XY, &d, &e);
        }
        if (a[0] >= b[0] or d[0] >= e[0] or near(a[1], d[1])) return error.NonRectangularProfile;
        const skew = XY{ (d[0] - a[0]) / 2, (e[0] - b[0]) / 2 };
        if (!allow_skew and (!near(skew[0], 0) or !near(skew[1], 0))) return error.NonRectangularProfile;
        const h = try ctx.number(try g.attr(item, 3));
        const w = ((b[0] - a[0]) + (e[0] - d[0])) / 2;
        const t = d[1] - a[1];
        try positive(&.{ w, t, h });
        return .{ .center = .{ solid_frame.origin[0] + (a[0] + d[0] + w) / 2, solid_frame.origin[1] + (a[1] + d[1]) / 2, solid_frame.origin[2] }, .w = w, .d = t, .h = h, .item = item, .skew = skew };
    }
    if (!g.is(p, "IFCRECTANGLEPROFILEDEF")) return error.NonRectangularProfile;
    const f = solid_frame.compose(try g.axis(try g.link(p, 2)));
    try checkAxes(f);
    const w = try ctx.number(try g.attr(p, 3));
    const d = try ctx.number(try g.attr(p, 4));
    const h = try ctx.number(try g.attr(item, 3));
    try positive(&.{ w, d, h });
    return .{ .center = f.origin, .w = w, .d = d, .h = h, .item = item };
}
pub const ShapeAspectTargets = std.AutoHashMapUnmanaged(u64, void);
pub fn bodyItems(g: *const Graph, id: u64, allow_axis: bool) ![]u64 {
    return bodyItemsChecked(g, id, allow_axis, null);
}
pub fn bodyItemsChecked(g: *const Graph, id: u64, allow_axis: bool, shape_aspect_targets: ?*const ShapeAspectTargets) ![]u64 {
    @branchHint(.cold);
    const rep = try g.link(id, 6);
    if (rep == 0) return error.MissingBody;
    const has_aspect = if (shape_aspect_targets) |targets| targets.contains(rep) else (try g.related(rep, "IFCSHAPEASPECT")).len != 0;
    if (has_aspect) return error.UnsupportedBody;
    var axis_seen = false;
    var found: u64 = 0;
    for (try g.refs(rep, 2)) |shape_id| if (g.eq(shape_id, 1, .string, "Body")) {
        if (found != 0) return error.AmbiguousBody;
        found = shape_id;
        if (!g.is(shape_id, "IFCSHAPEREPRESENTATION")) return error.UnsupportedBody;
    } else {
        if (!allow_axis or axis_seen or !g.is(shape_id, "IFCSHAPEREPRESENTATION") or !g.eq(shape_id, 1, .string, "Axis")) return error.UnsupportedBody;
        axis_seen = true;
    };
    if (found == 0) return error.MissingBody;
    return g.refs(found, 3);
}
pub noinline fn singleBox(g: *const Graph, id: u64, allow_axis: bool) !Rect {
    @branchHint(.cold);
    const items = try bodyItems(g, id, allow_axis);
    if (items.len != 1) return error.UnsupportedBody;
    return rect(g, items[0]);
}
/// All building elements filling `opening` via `IfcRelFillsElement`.
/// IFC allows `IfcOpeningElement.HasFillings` to hold zero, one, or many
/// fillings (e.g. an old door and a masonry infill sharing one opening).
pub noinline fn openingFillings(g: *const Graph, opening: u64) ![]const u64 {
    @branchHint(.cold);
    var out: std.ArrayList(u64) = .empty;
    for (try g.related(opening, "IFCRELFILLSELEMENT")) |r| if (try g.link(r, 4) == opening) {
        const fill = try g.link(r, 5);
        if (fill == 0) continue;
        if (!g.isA(fill, "IFCELEMENT") or g.isA(fill, "IFCOPENINGELEMENT")) return error.AmbiguousHost;
        if (std.mem.indexOfScalar(u64, out.items, fill) == null) try out.append(g.a, fill);
    };
    return out.items;
}
pub fn shared(g: *const Graph, id: u64, slot: usize, owned: []const u64) anyerror!bool {
    @branchHint(.cold);
    return sharedExcept(g, id, slot, owned, &.{});
}
pub fn sharedExcept(g: *const Graph, id: u64, slot: usize, owned: []const u64, allowed_products: []const u64) anyerror!bool {
    @branchHint(.cold);
    const target = try g.link(id, slot);
    if (target == 0) return false;
    const names: []const []const u8 = if (slot == 5) &.{ "IFCPRODUCT", "IFCLOCALPLACEMENT" } else &.{"IFCPRODUCT"};
    for (try g.holders(target, names)) |h| {
        if (h == id) continue;
        if (g.is(h, "IFCLOCALPLACEMENT")) {
            if (try g.link(h, 0) != target) continue;
            for (owned) |child| {
                if (child == 0 or try g.link(child, 5) != h) continue;
                // An owned branch can itself carry an unrelated occurrence.
                const is_opening = g.isA(child, "IFCOPENINGELEMENT");
                const fills = if (is_opening) try openingFillings(g, child) else &.{};
                const sibling_allowed: []const u64 = if (is_opening) &.{} else owned;
                if (try sharedExcept(g, child, 5, fills, sibling_allowed)) return true;
                break;
            } else return true;
        } else if (try g.link(h, slot) == target) {
            if (std.mem.indexOfScalar(u64, allowed_products, h) != null) continue;
            if (slot == 5 and std.mem.indexOfScalar(u64, owned, h) != null) continue;
            return true;
        }
    }
    return false;
}
pub fn assignShape(g: *const Graph, id: u64, shape_id: u64) !void {
    @branchHint(.cold);
    if (try g.link(id, 6) != shape_id) try g.set(id, 6, ref(shape_id));
}
pub noinline fn inverse(g: *const Graph, id: u64, name: []const u8, slot: usize, other: usize) !u64 {
    @branchHint(.cold);
    var out: u64 = 0;
    for (try g.related(id, name)) |r| if (try g.link(r, slot) == id) {
        if (out != 0) return error.AmbiguousHost;
        out = try g.link(r, other);
    };
    return out;
}
pub fn changePlacement(g: *const Graph, occurrence: u64, parent: u64, axis: u64, branched: bool) !u64 {
    @branchHint(.cold);
    const previous = try g.link(occurrence, 5);
    if (!branched) {
        if (try g.link(previous, 0) != parent) try g.set(previous, 0, ref(parent));
        try g.set(previous, 1, ref(axis));
        return previous;
    }
    const copy = try g.create("IFCLOCALPLACEMENT", &.{ ref(parent), ref(axis) });
    try g.set(occurrence, 5, ref(copy));
    return copy;
}

pub const rings = deps.profile_rings;
const lazy = deps.lazy_value;
pub const Ring = []const XY;
pub fn readLabel(g: *const Graph, id: u64, slot: usize) !?[]const u8 {
    @branchHint(.cold);
    const v = try g.attr(id, slot);
    if (v.kind == .omitted) return null;
    if (v.kind != .string) return error.MalformedValue;
    return lazy.decodeString(v.payload, try g.a.alloc(u8, v.payload.len));
}
pub fn readPolyline2d(g: *const Graph, curve: u64, closed: bool) ![]const XY {
    @branchHint(.cold);
    var pts: std.ArrayList(XY) = .empty;
    if (g.is(curve, "IFCPOLYLINE")) {
        for (try g.refs(curve, 0)) |id| {
            if (!g.is(id, "IFCCARTESIANPOINT")) return error.UnsupportedBody;
            try pts.append(g.a, try readXY(try g.attr(id, 0)));
        }
    } else if (g.is(curve, "IFCINDEXEDPOLYCURVE") and (try g.attr(curve, 1)).kind == .omitted) {
        const id = try g.link(curve, 0);
        if (!g.is(id, "IFCCARTESIANPOINTLIST2D")) return error.UnsupportedBody;
        var it = lazy.ElementIterator.init((try g.attr(id, 0)).inner);
        while (it.next()) |raw| try pts.append(g.a, try readXY(lazy.scan(raw) orelse return error.UnsupportedBody));
    } else return error.UnsupportedBody;
    if (!closed) return pts.items;
    const open = rings.open(pts.items);
    if (open.len == pts.items.len or open.len < 3) return error.UnsupportedBody;
    return open;
}
fn readXY(v: lazy.Value) !XY {
    @branchHint(.cold);
    if (v.kind != .list or v.childCount() != 2) return error.UnsupportedBody;
    return .{ try ctx.number(v.child(0) orelse return error.UnsupportedBody), try ctx.number(v.child(1) orelse return error.UnsupportedBody) };
}
pub fn axisFull(g: *const Graph, f: ctx.Transform) !u64 {
    @branchHint(.cold);
    return g.create("IFCAXIS2PLACEMENT3D", &.{ ref(try point(g, &f.origin)), ref(try direction(g, f.axes[2])), ref(try direction(g, f.axes[0])) });
}
pub fn createProduct(g: *const Graph, name: []const u8, id: [22]u8, owner: u64, title: []const u8, at: u64, rep: u64, tail: []const V) !u64 {
    @branchHint(.cold);
    try deps.authoring.validateName(g.base.schema, title);
    var attrs: [13]V = undefined;
    attrs[0..7].* = .{ str(&id), ref(owner), str(title), .omitted, .omitted, ref(at), ref(rep) };
    @memcpy(attrs[7..][0..tail.len], tail);
    return g.create(name, attrs[0 .. 7 + tail.len]);
}
pub fn group(g: *const Graph, aggregate: bool, bytes: []const u8, index: usize, owner: u64, parent: u64, child: u64) !void {
    @branchHint(.cold);
    const children = list(&.{ref(child)});
    if (aggregate) try relation(g, "IFCRELAGGREGATES", gid(bytes, index), owner, ref(parent), children) else try relation(g, "IFCRELCONTAINEDINSPATIALSTRUCTURE", gid(bytes, index), owner, children, ref(parent));
}
pub fn parentOf(g: *const Graph, id: u64, aggregate: bool) !u64 {
    @branchHint(.cold);
    if (aggregate) return g.parent(id, "IFCRELAGGREGATES", 5, 4);
    var path: [64]u64 = undefined;
    var seen = std.ArrayList(u64).initBuffer(&path);
    var current = id;
    while (true) {
        if (std.mem.indexOfScalar(u64, seen.items, current) != null) return error.CyclicAggregation;
        seen.appendBounded(current) catch return error.CyclicAggregation;
        if (g.parent(current, "IFCRELCONTAINEDINSPATIALSTRUCTURE", 4, 5)) |container| {
            return container;
        } else |err| if (err != error.MissingParent) return err;
        // Parts aggregated under an element whole (such as IfcElementAssembly)
        // inherit spatial containment from their enclosing whole. Keep gable
        // roof slope slabs returning MissingParent so bim_shell can classify
        // them as NonVerticalExtrusion.
        const whole = g.parent(current, "IFCRELAGGREGATES", 5, 4) catch |agg_err| {
            return if (agg_err == error.MissingParent) error.MissingParent else agg_err;
        };
        if (!g.isA(whole, "IFCELEMENT")) return error.MissingParent;
        if (g.isA(current, "IFCSLAB") and g.eq(current, 8, .enum_, "ROOF") and g.isA(whole, "IFCROOF") and g.eq(whole, 8, .enum_, "GABLE_ROOF")) {
            return error.MissingParent;
        }
        current = whole;
    }
}
pub fn polyline(g: *const Graph, pts: Ring, close: bool, reverse: bool) !u64 {
    @branchHint(.cold);
    const entries = try g.a.alloc(V, pts.len + @intFromBool(close));
    for (0..pts.len) |i| entries[i] = ref(try point(g, &pts[if (reverse and i > 0) pts.len - i else i]));
    if (close) entries[pts.len] = entries[0];
    return g.create("IFCPOLYLINE", &.{list(entries)});
}
pub fn writePolygonSolid(g: *const Graph, loops: []const Ring, depth: f64, scale: f64, styles: []const V) !u64 {
    @branchHint(.cold);
    try positive(&.{depth});
    try rings.validate(g.a, loops, scale);
    const curves = try g.a.alloc(V, loops.len);
    for (loops, 0..) |ring, i| curves[i] = ref(try polyline(g, ring, true, (rings.signedArea2(ring) > 0) != (i == 0)));
    const attrs = [_]V{ .{ .enumeration = "AREA" }, .omitted, curves[0], list(curves[1..]) };
    const profile = if (curves.len == 1) try g.create("IFCARBITRARYCLOSEDPROFILEDEF", attrs[0..3]) else try g.create("IFCARBITRARYPROFILEDEFWITHVOIDS", &attrs);
    const item = try g.create("IFCEXTRUDEDAREASOLID", &.{ ref(profile), ref(try axis3(g, .{ 0, 0, 0 }, null)), ref(try direction(g, .{ 0, 0, 1 })), real(depth) });
    try applyStyle(g, item, styles);
    return item;
}
pub const Sweep = struct { loops: []Ring, frame: ctx.Transform, depth: f64, item: u64 };
pub fn readExtrudedPolygon(g: *const Graph, id: u64) !Sweep {
    return readPolygonBody(g, id, false);
}
pub noinline fn readPolygonBody(g: *const Graph, id: u64, allow_axis: bool) !Sweep {
    return readPolygonBodyChecked(g, id, allow_axis, null);
}
pub noinline fn readPolygonBodyChecked(g: *const Graph, id: u64, allow_axis: bool, shape_aspect_targets: ?*const ShapeAspectTargets) !Sweep {
    @branchHint(.cold);
    const items = try bodyItemsChecked(g, id, allow_axis, shape_aspect_targets);
    if (items.len != 1 or !g.is(items[0], "IFCEXTRUDEDAREASOLID")) return error.UnsupportedBody;
    const item = items[0];
    const p = try g.link(item, 0);
    if (!g.eq(p, 0, .enum_, "AREA")) return error.UnsupportedBody;
    var frame = try g.axis(try g.link(item, 1));
    const dir = try c.unit(try g.vector(try g.link(item, 2), "IFCDIRECTION"));
    if (!near(@abs(dir[2]), 1) or !near(dir[0], 0) or !near(dir[1], 0)) return error.NonVerticalExtrusion;
    const depth = try ctx.number(try g.attr(item, 3));
    try positive(&.{depth});
    if (dir[2] < 0) frame = frame.compose(.{ .origin = .{ 0, 0, -depth } });
    var loops: std.ArrayList(Ring) = .empty;
    if (g.is(p, "IFCRECTANGLEPROFILEDEF")) {
        const x = (try ctx.number(try g.attr(p, 3))) / 2;
        const y = (try ctx.number(try g.attr(p, 4))) / 2;
        try positive(&.{ x, y });
        frame = frame.compose(try g.axis(try g.link(p, 2)));
        try loops.append(g.a, try g.a.dupe(XY, &.{ .{ -x, -y }, .{ x, -y }, .{ x, y }, .{ -x, y } }));
    } else if (g.is(p, "IFCARBITRARYCLOSEDPROFILEDEF") or g.is(p, "IFCARBITRARYPROFILEDEFWITHVOIDS")) {
        try loops.append(g.a, try readPolyline2d(g, try g.link(p, 2), true));
        if (g.is(p, "IFCARBITRARYPROFILEDEFWITHVOIDS")) for (try g.refs(p, 3)) |inner| try loops.append(g.a, try readPolyline2d(g, inner, true));
    } else return error.UnsupportedBody;
    return .{ .loops = loops.items, .frame = frame, .depth = depth, .item = item };
}

pub fn sub(a: XY, b: XY) XY {
    return .{ a[0] - b[0], a[1] - b[1] };
}
pub fn dot(a: XY, b: XY) f64 {
    return a[0] * b[0] + a[1] * b[1];
}
pub fn cross(a: XY, b: XY) f64 {
    return a[0] * b[1] - a[1] * b[0];
}
pub fn advance(a: XY, d: XY, t: f64) XY {
    return .{ a[0] + d[0] * t, a[1] + d[1] * t };
}
