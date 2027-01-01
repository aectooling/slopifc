//! IFC boolean trees and openings as operations on closed polyhedra. All
//! scratch belongs to a per-item arena, and coordinates stay f64 until the
//! finished solid is stored. The arena takes its memory from the allocator of
//! the mesh, because callers' scratch cannot take any back.
const std = @import("std");
const geom = @import("geom.zig").PolyContext;
const planar = @import("planar_boolean.zig");
const v = geom.vec;
const V = v.Vec3;
const A = std.mem.Allocator;
const Tri = [3]u32;
const mapping = geom.mapping;
const Mat4 = mapping.Mat4;
const File = geom.file.IfcFile;
const Entity = geom.entity.EntityInstance;
const Issues = geom.diagnostic.Issues;
const Quality = ?geom.quality_options.Resolved;
const Bound = geom.Bound;

pub const PolySolid = geom.taxonomy.Faceted;
pub const Budget = planar.Budget;
pub const Op = planar.Op;
pub const evaluate = planar.evaluate;
const E = planar.Error || error{UnsupportedBooleanOperand};

/// Any tree can be written with few entities that refer to shared operands
/// over and over. This bounds the visits, whatever the shape of the tree.
pub const max_nodes = 65_536;
const memory_limit = 64 * 1024 * 1024;

/// Whether the work on this thread was asked to end.
pub fn cancelled() bool {
    return if (planar.cancellation) |token| token.load(.monotonic) != 0 else false;
}

/// The finest distance that any context of the model declares to matter, or a
/// hundredth of a millimetre as most models do.
fn precisionOf(file: *const File) f64 {
    var finest: f64 = 0;
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    for (0..64) |_| {
        const context = contexts.next() orelse break;
        const value = (context.valueAt(3) orelse continue).asReal() orelse continue;
        if (std.math.isFinite(value) and value > 0 and (finest == 0 or value < finest)) finest = value;
    }
    return if (finest > 0) finest else 1e-5 / (geom.units.resolveLengthStrict(file) orelse 1);
}

/// How far apart coordinates count as equal in a solid whose largest is `extent`.
pub fn toleranceOf(file: *const File, extent: f64) f64 {
    return planar.Tolerance.init(precisionOf(file), extent).everywhere;
}

/// A closed operand whose faces point outward.
fn admit(a: A, budget: *Budget, solid: PolySolid, faces: planar.Faces) E!PolySolid {
    var closed = planar.close(a, budget, solid, faces) catch |err| return if (err == error.BooleanOperationFailed) error.UnsupportedBooleanOperand else err;
    closed.rounded = solid.rounded;
    closed.noise = solid.noise;
    return closed;
}

/// Shells that enclose their volume from the wrong side are common enough to
/// read, but they are reported.
fn outward(a: A, solid: PolySolid, issues: ?*Issues, id: u64) E!PolySolid {
    for (solid.tris) |t| for (t) |corner| if (corner >= solid.verts.len) return error.UnsupportedBooleanOperand;
    if (!(planar.volume6(solid) < 0)) return solid;
    geom.diagnostic.noteDetail(issues, .invalid_geometry, .invalid_direction, id);
    return flipped(a, solid);
}

/// The transform without signs, so that nothing cancels.
fn sizesOf(transform: Mat4) Mat4 {
    var sizes = transform;
    for (&sizes.m) |*x| x.* = @abs(x.*);
    return sizes;
}

/// Whether a row of a transform is one coordinate as it was, maybe turned
/// around. Nothing is summed up then, so that f64 rounds nothing.
fn takesOver(row: *const [4]f64) bool {
    var ones: usize = 0;
    for (row[0..3]) |x| {
        if (@abs(x) == 1) ones += 1 else if (x != 0) return false;
    }
    return ones == 1 and row[3] == 0;
}

fn flipped(a: A, solid: PolySolid) E!PolySolid {
    const tris = try a.dupe(Tri, solid.tris);
    for (tris) |*t| std.mem.swap(u32, &t[0], &t[1]);
    return .{
        .verts = solid.verts,
        .tris = tris,
        .verts_are_welded = solid.verts_are_welded,
        .rounded = solid.rounded,
        .noise = solid.noise,
    };
}

/// The volume between two outlines with corresponding points, whichever way
/// they turn. The caps are fans. Evaluation keeps only their outline, so a
/// concave cap may overlap itself here.
fn loft(a: A, base: []const V, top: []const V) E!PolySolid {
    if (base.len < 3 or base.len > std.math.maxInt(u32) / 8) return error.UnsupportedBooleanOperand;
    const n: u32 = @intCast(base.len);
    const verts = try std.mem.concat(a, V, &.{ base, top });
    var tris: std.ArrayList(Tri) = try .initCapacity(a, 4 * base.len - 4);
    for (1..n - 1) |i| {
        const k: u32 = @intCast(i);
        tris.appendAssumeCapacity(.{ 0, k + 1, k });
        tris.appendAssumeCapacity(.{ n, n + k, n + k + 1 });
    }
    for (0..n) |i| {
        const k: u32 = @intCast(i);
        const j = (k + 1) % n;
        tris.appendAssumeCapacity(.{ k, j, j + n });
        tris.appendAssumeCapacity(.{ k, j + n, k + n });
    }
    const solid: PolySolid = .{ .verts = verts, .tris = tris.items };
    return if (planar.volume6(solid) < 0) flipped(a, solid) else solid;
}

pub fn extrude(a: A, base: []const V, dir: V, depth: f64) E!PolySolid {
    if (!(depth > 0)) return error.UnsupportedBooleanOperand;
    const sweep = v.scale(v.normalize(dir) orelse return error.UnsupportedBooleanOperand, depth);
    const top = try a.alloc(V, base.len);
    for (base, top) |p, *q| q.* = v.add(p, sweep);
    return loft(a, base, top);
}

noinline fn refAt(file: *File, item: Entity, index: usize) !Entity {
    return @call(.never_inline, File.refAt, .{ file, item, index }) orelse error.InvalidBoolean;
}

noinline fn enumAt(item: Entity, index: usize) ![]const u8 {
    return item.enumAt(index) orelse error.InvalidBoolean;
}

noinline fn axisOrigin(frame: *const Mat4) V {
    return .{ frame.m[3], frame.m[7], frame.m[11] };
}

noinline fn axisZ(frame: *const Mat4) V {
    return .{ frame.m[2], frame.m[6], frame.m[10] };
}

fn placement3(file: *File, owner: Entity, index: usize) !Mat4 {
    const pos = try refAt(file, owner, index);
    if (!mapping.sameType(pos.type_name, "IFCAXIS2PLACEMENT3D")) return error.InvalidBoolean;
    return @call(.never_inline, mapping.strictAxisPlacementTransform, .{ file, pos.id }) orelse error.InvalidBoolean;
}

pub const Pocket = struct { ring: []V, direction: f64 };

pub fn horizontalPocket(a: A, file: *File, item: Entity) !Pocket {
    const surface = try refAt(file, item, 0);
    if (!surface.isType("IFCPLANE") or !mapping.sameType(try enumAt(item, 1), ".F.")) return error.InvalidBoolean;
    const plane = try placement3(file, surface, 0);
    const boundary = try mapping.mapHalfSpaceBoundary(file, a, item, null, null);
    if (@abs(axisZ(&plane)[2]) != 1 or @abs(axisZ(&boundary.frame)[2]) != 1) return error.InvalidBoolean;
    const ring = try a.alloc(V, boundary.points.len);
    for (boundary.points, ring) |xy, *p| {
        p.* = boundary.frame.transformPoint(.{ xy[0], xy[1], 0 });
        p[2] = axisOrigin(&plane)[2];
    }
    return .{ .ring = ring, .direction = axisZ(&plane)[2] };
}

const HalfSpacePlane = struct {
    frame: Mat4,
    origin: V,
    normal: V,
};

fn parseHalfSpacePlane(file: *File, item: Entity, box: planar.Box) !HalfSpacePlane {
    const surface = try refAt(file, item, 0);
    if (!surface.isType("IFCPLANE")) return error.UnsupportedBooleanOperand;
    const surface_frame = try placement3(file, surface, 0);
    const flag = try enumAt(item, 1);
    const agreement = mapping.sameType(flag, ".T.");
    if (!agreement and !mapping.sameType(flag, ".F.")) return error.InvalidBoolean;
    const origin = axisOrigin(&surface_frame);
    const normal = v.scale(axisZ(&surface_frame), if (agreement) 1 else -1);
    if (item.isType("IFCBOXEDHALFSPACE")) {
        // The unbounded plane is equivalent only when the enclosure contains
        // the entire operand. A partial enclosure adds clipping planes.
        const enclosure = try refAt(file, item, 2);
        if (!enclosure.isType("IFCBOUNDINGBOX") or enclosure.args.len != 4) return error.InvalidBoolean;
        const corner = mapping.strictCurvePoint(file, enclosure.args[0].value) catch return error.InvalidBoolean;
        for (corner, 0..) |lo, i| {
            const size = enclosure.args[i + 1].value.asReal() orelse return error.InvalidBoolean;
            const hi = lo + size;
            if (!std.math.isFinite(hi) or hi <= lo) return error.InvalidBoolean;
            if (lo > box.lo[i] or hi < box.hi[i]) return error.UnsupportedBooleanOperand;
        }
    }
    return .{ .frame = surface_frame, .origin = origin, .normal = normal };
}

/// The part of a half-space that can reach `box`, as a prism.
fn halfSpace(a: A, budget: *Budget, file: *File, item: Entity, box: planar.Box, issues: *Issues, quality: Quality) !PolySolid {
    const plane = try parseHalfSpacePlane(file, item, box);
    const origin = plane.origin;
    const normal = plane.normal;
    var frame = plane.frame;
    var points: ?[]const [2]f64 = null;
    var open = false;
    if (item.isType("IFCPOLYGONALBOUNDEDHALFSPACE")) {
        const boundary = mapping.mapHalfSpaceBoundary(file, a, item, issues, quality) catch |err| return if (err == error.MalformedGeometry) error.InvalidBoolean else err;
        open = boundary.open;
        if (!open) {
            var work: usize = geom.bridge_holes.max_work;
            geom.bridge_holes.validateSimple(1e-12, boundary.points, boundary.points.len == 3, &work) catch |err| return if (err == error.InvalidPolygon) error.InvalidBoolean else err;
        }
        frame = boundary.frame;
        points = boundary.points;
    }
    const slope = v.dot(normal, axisZ(&frame));
    if (@abs(slope) < 1e-10) return error.UnsupportedBooleanOperand;
    // In the frame of the boundary the box lies within `reach` of the origin.
    var reach: f64 = 0;
    for (0..8) |corner| {
        var p: V = undefined;
        for (&p, 0..) |*x, i| x.* = if (corner >> @intCast(i) & 1 == 0) box.lo[i] else box.hi[i];
        reach = @max(reach, v.distance(p, axisOrigin(&frame)));
    }
    reach += @max(1.0, reach * 1e-6);
    const corners = [_][2]f64{ .{ -reach, -reach }, .{ reach, -reach }, .{ reach, reach }, .{ -reach, reach } };
    const outline = points orelse &corners;
    const base = try a.alloc(V, outline.len);
    const top = try a.alloc(V, outline.len);
    // The material lies against the normal, up the axis or down.
    const up: f64 = if (slope > 0) -1 else 1;
    var far: f64 = if (points != null) blk: {
        var limit_z: f64 = -std.math.inf(f64);
        const z_axis = axisZ(&frame);
        const f_origin = axisOrigin(&frame);
        for (0..8) |corner| {
            var p: V = undefined;
            for (&p, 0..) |*x, i| x.* = if (corner >> @intCast(i) & 1 == 0) box.lo[i] else box.hi[i];
            limit_z = @max(limit_z, up * v.dot(v.sub(p, f_origin), z_axis));
        }
        break :blk limit_z + @max(1.0, @abs(limit_z) * 1e-6);
    } else reach;
    for (outline, base) |xy, *p| {
        const foot = frame.transformPoint(.{ xy[0], xy[1], 0 });
        p.* = .{ xy[0], xy[1], v.dot(normal, v.sub(origin, foot)) / slope };
        far = @max(far, up * p[2] + 1);
    }
    for (base, top) |*p, *q| {
        q.* = frame.transformPoint(.{ p[0], p[1], up * far });
        p.* = frame.transformPoint(p.*);
    }
    const prism = try loft(a, base, top);
    if (!open) return prism;
    // The line across a reported gap may cross the rest of the boundary. Keep
    // what that encloses in either direction.
    return evaluate(a, budget, &.{prism}, &.{try flipped(a, prism)}, .join);
}

fn isHalfSpace(item: Entity) bool {
    return item.isType("IFCHALFSPACESOLID") or item.isType("IFCBOXEDHALFSPACE") or item.isType("IFCPOLYGONALBOUNDEDHALFSPACE");
}

/// The union of `add` without the union of `cut`. Chains of operations gather
/// here, however long, and are evaluated together.
const Value = struct {
    add: std.ArrayList(PolySolid) = .empty,
    cut: std.ArrayList(PolySolid) = .empty,
    /// Contains the value, in coordinates of the item.
    box: planar.Box = .{},
};

const Tree = struct {
    a: A,
    file: *File,
    openings: *const geom.openings.OpeningsIndex,
    /// From coordinates of the item to those of the finished mesh. Solids are
    /// placed before any evaluation, so its tolerance fits the stored mesh.
    placement: Mat4 = .identity(),
    transform: Mat4,
    reflected: bool,
    /// The sizes of all that was summed up in `transform`, however little is left.
    sizes: Mat4,
    issues: *Issues,
    quality: Quality,
    budget: *Budget,
    nodes: *usize,
    /// Whether shells may enclose a solid without being declared closed.
    shells: bool = false,
    /// Only the host itself may have back-to-back boundary folds.
    folded_host: ?u64 = null,
    /// Whether an operand is bound to follow its source faces.
    faceted: bool = false,
    /// Whether any operand in this evaluation depends on `quality` and can be
    /// re-tessellated more coarsely on a resource limit.
    curved: bool = false,
    /// Total triangles produced by curved operands in this attempt.
    curved_tris: usize = 0,
    /// Whether any operand failed during construction (e.g. `max_segments` or
    /// per-leaf memory limit) before entering boolean evaluation.
    leaf_limit_failed: bool = false,
    /// Optional target AABB for single-leaf opening culling before `outward`/`admit`.
    clip_box: ?planar.Box = null,
    /// The entity to blame for a failure.
    culprit: u64 = 0,
    /// Memoized per-entity `CurveQuality` dependency checks (prevents exponential
    /// blowup on shared curve/profile/shell DAGs).
    quality_memo: std.AutoHashMapUnmanaged(u64, QualityState) = .empty,
    /// Persistent arena for memo tables that outlive temporary per-leaf arenas.
    memo_a: A = undefined,
    /// Total entity visits spent classifying curve/profile/shell quality dependency.
    quality_visits: usize = 0,

    /// A node whose operands are still being evaluated.
    const Step = struct { id: u64, op: Op, second: Entity, first: ?Value = null };

    /// Walks the tree with a stack of its own, so depth costs only memory.
    fn operand(tree: *Tree, root: Entity) geom.GeomError!Value {
        const a = tree.a;
        var stack: std.ArrayList(Step) = .empty;
        var active: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var item = root;
        descend: while (true) {
            tree.culprit = item.id;
            if (tree.nodes.* == 0) return error.BooleanDepthExceeded;
            tree.nodes.* -= 1;
            if (item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT")) {
                if ((try active.getOrPut(a, item.id)).found_existing) return error.BooleanCycle;
                const name = try enumAt(item, 0);
                const op: Op = if (mapping.sameType(name, ".UNION.")) .join else if (mapping.sameType(name, ".INTERSECTION.")) .intersect else if (mapping.sameType(name, ".DIFFERENCE.")) .subtract else return error.InvalidBoolean;
                if (op != .subtract and item.isType("IFCBOOLEANCLIPPINGRESULT")) return error.UnsupportedBooleanOperator;
                const first = try geom.reference(tree.file, item, 1, tree.issues);
                const second = try geom.reference(tree.file, item, 2, tree.issues);
                for ([_]Entity{ first, second }) |child| if (!geom.legal_operand(tree.file, child)) return geom.issue(tree.issues, error.InvalidBoolean, .unexpected_type, child.id);
                // The bounded operand of an intersection may be either one.
                const swap = op == .intersect and isHalfSpace(first) and !isHalfSpace(second);
                try stack.append(a, .{ .id = item.id, .op = op, .second = if (swap) first else second });
                item = if (swap) second else first;
                continue;
            }
            if (mapping.sameType(item.type_name, "IFCCSGSOLID")) {
                const solid = try geom.reference(tree.file, item, 0, tree.issues);
                if (!solid.isType("IFCBOOLEANRESULT") and !solid.isType("IFCBOOLEANCLIPPINGRESULT") and geom.primitive.kind(solid) == null) return error.InvalidBoolean;
                item = solid;
                continue;
            }
            var value = try tree.leaf(item);
            while (stack.items.len > 0) {
                const step = &stack.items[stack.items.len - 1];
                if (step.first) |first| {
                    tree.culprit = step.id;
                    value = try tree.combine(step.op, first, value);
                } else if (isHalfSpace(step.second)) {
                    value = try tree.clip(step.op, value, step.second);
                } else {
                    step.first = value;
                    item = step.second;
                    continue :descend;
                }
                _ = active.remove(step.id);
                stack.items.len -= 1;
            }
            return value;
        }
    }

    fn combine(tree: *Tree, op: Op, first: Value, second: Value) geom.GeomError!Value {
        const a = tree.a;
        var result = first;
        switch (op) {
            .subtract => try result.cut.appendSlice(a, try tree.solids(second)),
            .intersect => {
                result = .{ .box = first.box };
                try result.add.append(a, try evaluate(a, tree.budget, try tree.solids(first), try tree.solids(second), .intersect));
            },
            .join => {
                if (first.cut.items.len > 0) {
                    result = .{ .box = first.box };
                    try result.add.appendSlice(a, try tree.solids(first));
                }
                try result.add.appendSlice(a, try tree.solids(second));
                result.box.merge(second.box);
            },
        }
        return result;
    }

    fn solids(tree: *Tree, value: Value) E![]const PolySolid {
        if (value.cut.items.len == 0) return value.add.items;
        return tree.a.dupe(PolySolid, &.{try evaluate(tree.a, tree.budget, value.add.items, value.cut.items, .subtract)});
    }

    fn clip(tree: *Tree, op: Op, first: Value, item: Entity) geom.GeomError!Value {
        tree.culprit = item.id;
        // Without bounds there is no solid to return.
        if (op == .join) return error.UnsupportedBooleanOperand;
        if (item.isType("IFCPOLYGONALBOUNDEDHALFSPACE")) {
            if (try tree.curveUsesQuality(tree.file.refAt(item, 3), 0)) tree.curved = true;
            const cutter = halfSpace(tree.a, tree.budget, tree.file, item, first.box, tree.issues, tree.quality) catch |err| {
                if (err == error.GeometryTooLarge or err == error.OutOfMemory) tree.leaf_limit_failed = true;
                try geom.errors_mod.propagateResource(err);
                return if (err == error.InvalidBoolean) error.InvalidBoolean else error.UnsupportedBooleanOperand;
            };
            var second: Value = .{};
            try second.add.append(tree.a, try tree.place(cutter, .outlined, false));
            return tree.combine(op, first, second);
        }

        // Unbounded IfcHalfSpaceSolid / enclosing IfcBoxedHalfSpace: clip each
        // additive solid directly against the plane, avoiding O(K^2) mutual
        // prism intersections when many half-spaces meet at one tip (#314).
        const plane = parseHalfSpacePlane(tree.file, item, first.box) catch |err| {
            try geom.errors_mod.propagateResource(err);
            return if (err == error.InvalidBoolean) error.InvalidBoolean else error.UnsupportedBooleanOperand;
        };
        if (first.add.items.len == 0) {
            var empty = first;
            empty.cut.clearRetainingCapacity();
            empty.box = .{};
            return empty;
        }
        const cut_normal_local = if (op == .subtract) v.scale(plane.normal, -1) else plane.normal;
        const origin_w = tree.transform.transformPoint(plane.origin);
        const ax: V = .{ plane.frame.m[0], plane.frame.m[4], plane.frame.m[8] };
        const ay: V = .{ plane.frame.m[1], plane.frame.m[5], plane.frame.m[9] };
        const flip_tangents = v.dot(v.cross(ax, ay), cut_normal_local) < 0;
        const u_w = tree.transform.transformVec(if (flip_tangents) ay else ax);
        const w_w = tree.transform.transformVec(if (flip_tangents) ax else ay);
        const raw_n = v.cross(u_w, w_w);
        const cut_normal = v.normalize(if (tree.reflected) v.scale(raw_n, -1) else raw_n) orelse return error.InvalidBoolean;

        var next_add: std.ArrayList(PolySolid) = .empty;
        var direct_ok = true;
        for (first.add.items) |solid| {
            const clipped = planar.clipHalfSpace(tree.a, tree.budget, solid, origin_w, cut_normal) catch |err| {
                if (err == error.BooleanOperationFailed) {
                    direct_ok = false;
                    break;
                }
                return err;
            };
            if (clipped.tris.len > 0) try next_add.append(tree.a, clipped);
        }
        if (direct_ok) {
            var result: Value = .{ .add = next_add, .cut = first.cut, .box = first.box };
            if (next_add.items.len == 0) {
                result.cut.clearRetainingCapacity();
                result.box = .{};
            } else if (tree.transform.isIdentity()) {
                result.box = .{};
                for (next_add.items) |s| result.box.merge(.of(s.verts));
            }
            return result;
        }

        // Fallback for f32-rounded operands or sub-tolerance grazing cuts:
        // evaluate this single half-space immediately against `first.add` so
        // prisms never accumulate into O(K^2) mutual intersections.
        const cutter = halfSpace(tree.a, tree.budget, tree.file, item, first.box, tree.issues, tree.quality) catch |err| {
            try geom.errors_mod.propagateResource(err);
            return if (err == error.InvalidBoolean) error.InvalidBoolean else error.UnsupportedBooleanOperand;
        };
        const placed = try tree.place(cutter, .outlined, false);
        const clipped = try evaluate(tree.a, tree.budget, first.add.items, &.{placed}, op);
        var result: Value = .{ .cut = first.cut, .box = first.box };
        if (clipped.tris.len > 0) {
            try result.add.append(tree.a, clipped);
            if (tree.transform.isIdentity()) result.box = .of(clipped.verts);
        } else {
            result.cut.clearRetainingCapacity();
            result.box = .{};
        }
        return result;
    }

    /// The item as one closed solid.
    fn whole(tree: *Tree, item: Entity) geom.GeomError!PolySolid {
        const value = try tree.operand(item);
        if (value.add.items.len == 0) return .{ .verts = &.{}, .tris = &.{} };
        if (value.add.items.len == 1 and value.cut.items.len == 0) return value.add.items[0];
        tree.culprit = item.id;
        return evaluate(tree.a, tree.budget, value.add.items, value.cut.items, .subtract);
    }

    fn leaf(tree: *Tree, item: Entity) geom.GeomError!Value {
        const fast_convex = geom.primitive.kind(item) != null;
        if (fast_convex) {
            // CSG primitives freshly own their buffers and transform in-place;
            // keep them directly in `tree.a` to avoid duplicating large meshes
            // (e.g. 54 m spheres) against the 64 MiB item limit.
            var observed: Issues = .{};
            var leaf_curved = false;
            const read = tree.source(item, &observed, &leaf_curved);
            if (leaf_curved) tree.curved = true;
            tree.issues.merge(observed);
            const shape = read catch |err| {
                if (err == error.GeometryTooLarge or err == error.OutOfMemory) tree.leaf_limit_failed = true;
                try geom.errors_mod.propagateResource(err);
                return error.UnsupportedBooleanOperand;
            };
            if (leaf_curved) tree.curved_tris +|= shape.tris.len;
            tree.faceted = tree.faceted or geom.ordinary_faceted(item);
            var value: Value = .{ .box = .of(shape.verts) };
            if (tree.clip_box) |target| {
                var placed_box: planar.Box = .{};
                for (shape.verts) |p| placed_box.add(tree.transform.transformPoint(p));
                if (!target.overlaps(placed_box)) return value;
            }
            const faces: planar.Faces = if (observed.has(.face_void_fallback)) .outlined else .exact;
            try value.add.append(tree.a, try tree.place(try outward(tree.a, shape, tree.issues, item.id), faces, true));
            return value;
        }
        // Isolate temporary meshing, profile sampling, orientation and closure
        // scratch in a per-leaf arena so large boolean chains only retain the
        // admitted PolySolid buffers against the 64 MiB item limit.
        var leaf_arena = std.heap.ArenaAllocator.init(tree.budget.scratch);
        defer leaf_arena.deinit();
        const saved_a = tree.a;
        const leaf_a = leaf_arena.allocator();
        var observed: Issues = .{};
        var leaf_curved = false;
        const read = blk: {
            tree.a = leaf_a;
            defer tree.a = saved_a;
            break :blk tree.source(item, &observed, &leaf_curved);
        };
        if (leaf_curved) tree.curved = true;
        tree.issues.merge(observed);
        const shape = read catch |err| {
            if (err == error.GeometryTooLarge or err == error.OutOfMemory) tree.leaf_limit_failed = true;
            try geom.errors_mod.propagateResource(err);
            return error.UnsupportedBooleanOperand;
        };
        if (leaf_curved) tree.curved_tris +|= shape.tris.len;
        tree.faceted = tree.faceted or geom.ordinary_faceted(item);
        var value: Value = .{ .box = .of(shape.verts) };
        if (tree.clip_box) |target| {
            var placed_box: planar.Box = .{};
            for (shape.verts) |p| placed_box.add(tree.transform.transformPoint(p));
            const non_flat = placed_box.lo[0] < placed_box.hi[0] and placed_box.lo[1] < placed_box.hi[1] and placed_box.lo[2] < placed_box.hi[2];
            if (Cutting.boxesDisjoint(target, placed_box, 0) or (non_flat and !target.overlaps(placed_box))) return value;
        }
        // A hole that could not be cut into its face is reported, and lies on
        // the whole face as one that is turned over.
        const faces: planar.Faces = if (item.isType("IFCEXTRUDEDAREASOLID") or observed.has(.face_void_fallback))
            .outlined
        else if (tree.folded_host == item.id and item.isType("IFCPOLYGONALFACESET") and !observed.incomplete())
            .folded_host
        else
            .exact;
        const admitted = blk: {
            tree.a = leaf_a;
            defer tree.a = saved_a;
            break :blk try tree.place(try outward(leaf_a, shape, tree.issues, item.id), faces, false);
        };
        const cloned: PolySolid = .{
            .verts = try saved_a.dupe(V, admitted.verts),
            .tris = try saved_a.dupe(Tri, admitted.tris),
            .verts_are_welded = admitted.verts_are_welded,
            .rounded = admitted.rounded,
            .noise = admitted.noise,
        };
        try value.add.append(saved_a, cloned);
        return value;
    }

    fn place(tree: *Tree, shape: PolySolid, faces: planar.Faces, fast_convex: bool) E!PolySolid {
        var noise: V = @splat(0);
        for (&noise, 0..) |*n, axis| {
            if (takesOver(tree.transform.m[4 * axis ..][0..4])) continue;
            // f64 rounds each sum to 53 bits.
            const size = tree.sizes.m[4 * axis ..][0..4];
            for (shape.verts) |p| n.* = @max(n.*, 0x1p-50 * (size[0] * @abs(p[0]) + size[1] * @abs(p[1]) + size[2] * @abs(p[2]) + size[3]));
        }
        // Primitives freshly own their vertex and triangle buffers in `tree.a`,
        // so transforming and reflecting them in-place avoids duplicating large
        // meshes against the 64 MiB item limit.
        const verts: []const V = if (tree.transform.isIdentity()) shape.verts else if (fast_convex) blk: {
            const mutable = @constCast(shape.verts);
            for (mutable) |*p| p.* = tree.transform.transformPoint(p.*);
            break :blk mutable;
        } else blk: {
            const transformed = try tree.a.alloc(V, shape.verts.len);
            for (shape.verts, transformed) |p, *q| q.* = tree.transform.transformPoint(p);
            break :blk transformed;
        };
        var placed: PolySolid = .{
            .verts = verts,
            .tris = shape.tris,
            .verts_are_welded = shape.verts_are_welded,
            .rounded = shape.rounded,
            .noise = noise,
        };
        if (placed.rounded) |*frame| {
            frame.origin = tree.transform.transformPoint(frame.origin);
            for (&frame.axes) |*axis| axis.* = tree.transform.transformVec(axis.*);
        }
        const oriented: PolySolid = if (!tree.reflected) placed else if (fast_convex) blk: {
            const mutable_tris = @constCast(placed.tris);
            for (mutable_tris) |*t| std.mem.swap(u32, &t[0], &t[1]);
            break :blk placed;
        } else try flipped(tree.a, placed);
        if (fast_convex and try primitiveAlreadyClosed(tree.budget, oriented)) return oriented;
        return admit(tree.a, tree.budget, oriented, faces);
    }

    /// CSG primitives are built as welded, outward-oriented convex polyhedra.
    /// When the placed transform preserves non-degenerate triangles well above
    /// model tolerance, skip the O(F*V) `planar.close()` convexity check so
    /// high-tessellation spheres (#301) can enter direct half-space clipping.
    fn primitiveAlreadyClosed(budget: *Budget, solid: PolySolid) E!bool {
        if (!solid.verts_are_welded or solid.rounded != null or solid.tris.len < 4 or solid.verts.len < 4) return false;
        try budget.charge(solid.verts.len + solid.tris.len);
        var extent: f64 = 0;
        for (solid.verts) |p| {
            for (p) |x| {
                if (!std.math.isFinite(x)) return false;
                extent = @max(extent, @abs(x));
            }
        }
        const tol = planar.Tolerance.init(budget.precision, extent);
        var volume: f64 = 0;
        var film: f64 = 0;
        const origin = solid.verts[0];
        for (solid.tris) |t| {
            const p0 = solid.verts[t[0]];
            const p1 = solid.verts[t[1]];
            const p2 = solid.verts[t[2]];
            const e01 = v.sub(p1, p0);
            const e02 = v.sub(p2, p0);
            const e12 = v.sub(p2, p1);
            const cross = v.cross(e01, e02);
            const area2 = v.length(cross);
            const l0 = v.length(e01);
            const l1 = v.length(e02);
            const l2 = v.length(e12);
            const max_edge = @max(l0, @max(l1, l2));
            const min_edge = @min(l0, @min(l1, l2));
            const max_coord = @max(
                @max(@abs(p0[0]), @max(@abs(p0[1]), @abs(p0[2]))),
                @max(@max(@abs(p1[0]), @max(@abs(p1[1]), @abs(p1[2]))), @max(@abs(p2[0]), @max(@abs(p2[1]), @abs(p2[2])))),
            );
            const local_tol = @max(tol.everywhere, max_coord * tol.share);
            if (!(min_edge > 4 * local_tol) or !(max_edge > 0) or !(area2 > 4 * local_tol * max_edge)) return false;
            volume += v.dot(v.sub(p0, origin), cross) / 6.0;
            film += local_tol * area2 * 0.25;
        }
        return volume > film;
    }

    fn collectFaceted(tree: *Tree, item: Entity, issues: *Issues) !PolySolid {
        const scratch = tree.budget.scratch;
        const surface_model = item.isType("IFCSHELLBASEDSURFACEMODEL") or item.isType("IFCFACEBASEDSURFACEMODEL");
        const quality: Quality = if (tree.quality) |q| q else if (surface_model) blk: {
            const default_q = geom.quality_options.Resolved.init(tree.file, .{
                .chord_error_metres = 0.0005,
                .max_angle_radians = 0.35,
                .max_segments = 4096,
            }) catch |err| switch (err) {
                error.GeometryTooLarge => return error.GeometryTooLarge,
                error.InvalidOptions => return error.MalformedGeometry,
            };
            break :blk try geom.transform_quality(default_q, tree.placement, tree.transform, null);
        } else null;
        // Pre-shift distant faceted items near the origin before mapping.zig's
        // PositionTable runs f32 coordinate welding; otherwise distinct corners
        // of small holes or openings at kilometre-scale coordinates collapse.
        const anchor: ?V = if (geom.source_point(tree.file, item)) |pt| blk: {
            const mag = @max(@abs(pt[0]), @max(@abs(pt[1]), @abs(pt[2])));
            if (std.math.isFinite(pt[0]) and std.math.isFinite(pt[1]) and std.math.isFinite(pt[2]) and mag > 64.0) {
                break :blk .{ @round(pt[0]), @round(pt[1]), @round(pt[2]) };
            }
            break :blk null;
        } else null;
        var pre = Mat4.identity();
        if (anchor) |at| {
            pre.m[3] = -at[0];
            pre.m[7] = -at[1];
            pre.m[11] = -at[2];
        }
        const collected = (try mapping.collectFacetedWithQuality(tree.file, scratch, item, pre, issues, false, quality, false, null, planar.cancellation)) orelse return error.UnsupportedBooleanOperand;
        defer {
            scratch.free(collected.verts);
            scratch.free(collected.tris);
            if (collected.tri_faces.len != 0) scratch.free(collected.tri_faces);
        }
        const verts = try tree.a.dupe(V, collected.verts);
        var rounded = collected.rounded;
        if (anchor) |at| {
            for (verts) |*p| p.* = v.add(p.*, at);
            if (rounded) |*frame| frame.origin = v.add(frame.origin, at);
        }
        return .{
            .verts = verts,
            .tris = try tree.a.dupe(Tri, collected.tris),
            .verts_are_welded = collected.verts_are_welded,
            .rounded = rounded,
            .noise = collected.noise,
        };
    }

    fn source(tree: *Tree, item: Entity, issues: *Issues, is_curved: *bool) !PolySolid {
        const a = tree.a;
        const file = tree.file;
        const tapered = mapping.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
        const kind = geom.primitive.kind(item);
        if (kind != null or tapered) {
            const position = geom.solid_position(file, item, tapered) orelse return error.InvalidBoolean;
            if (kind) |k| {
                if (k == .sphere or k == .cylinder or k == .cone) is_curved.* = true;
                const shape = try geom.primitive.build(a, item, k, tree.quality);
                for (@constCast(shape.verts)) |*p| p.* = position.transformPoint(p.*);
                return shape;
            }
            if (try tree.profileUsesQuality(file.refAt(item, 0), 0) or try tree.profileUsesQuality(file.refAt(item, 4), 0)) is_curved.* = true;
            const schema = file.header.schemaName() orelse "";
            if (mapping.sameType(schema, "IFC2X3") or mapping.sameType(schema, "IFC2X3TC1")) return error.UnsupportedBooleanOperand;
            return geom.tapered.buildExact(file, a, item, position, false, tree.quality);
        }
        if (mapping.isAdvancedBrep(item)) {
            if (try tree.advancedBrepUsesQuality(item)) is_curved.* = true;
            var work: geom.Work = .{ .cancellation = planar.cancellation };
            return (try mapping.advanced_brep.collect(file, a, item, .identity(), tree.quality, &work)) orelse error.UnsupportedBooleanOperand;
        }
        if (tree.shells and !geom.is_closed(file, item) and geom.ordinary_faceted(item)) return tree.collectFaceted(item, issues);
        if (!geom.is_closed(file, item) or geom.invalid_placement(file, item)) return error.UnsupportedBooleanOperand;
        if (mapping.isFacetedBrep(item) and !(try refAt(file, item, 0)).isType("IFCCLOSEDSHELL")) return error.UnsupportedBooleanOperand;
        if (item.isType("IFCEXTRUDEDAREASOLID")) {
            if (try tree.profileUsesQuality(file.refAt(item, 0), 0)) is_curved.* = true;
            if (geom.has_voids(file, item)) {
                if (try tree.hollow(item)) |shape| return shape;
            } else {
                const node = (try mapping.mapExtrudedAreaSolidWithQuality(file, a, item, issues, tree.quality)) orelse return error.UnsupportedBooleanOperand;
                return extrude(a, node.extrude.base_loop, node.extrude.dir, node.extrude.depth);
            }
        }
        if (geom.closed_faceted(file, item)) return tree.collectFaceted(item, issues);
        if (item.isType("IFCFIXEDREFERENCESWEPTAREASOLID") or item.isType("IFCSURFACECURVESWEPTAREASOLID")) {
            if (try tree.profileUsesQuality(file.refAt(item, 0), 0) or try tree.curveUsesQuality(file.refAt(item, 2), 0)) is_curved.* = true;
        } else {
            is_curved.* = true;
        }
        // The others only come as f32 meshes, which are most exact around their
        // own middle. `quality` already accounts for the placement.
        var middle: V = @splat(0);
        // A revolution is stored around this point first. Around any other it would
        // be rounded twice. What is wrong with one is reported below.
        const revolution = mapping.mapRevolvedAreaSolidWithQuality(file, a, item, null, tree.quality) catch |err| invalid: {
            try geom.errors_mod.propagateResource(err);
            break :invalid null;
        };
        if (revolution) |r| middle = geom.revolution_anchor(r) orelse middle;
        while (true) {
            var frame: Mat4 = .identity();
            for (middle, 0..) |x, i| frame.m[4 * i + 3] = -x;
            var map_issues: Issues = .{};
            const mapped = try geom.map_item(a, tree.openings, file, a, item, frame, null, false, .identity(), null, &map_issues, tree.quality, null, planar.cancellation);
            const mesh = mapped orelse {
                if (mapping.isSweptDisk(item) and v.length(middle) == 0) {
                    return (try geom.swept_disk.collect(file, a, tree.budget.scratch, item, .identity(), tree.quality, issues)) orelse error.UnsupportedBooleanOperand;
                }
                issues.merge(map_issues);
                return error.UnsupportedBooleanOperand;
            };
            issues.merge(map_issues);
            var shape = try fromMesh(a, mesh);
            const box = planar.Box.of(shape.verts);
            const center = v.scale(v.add(box.lo, box.hi), 0.5);
            if (revolution == null and v.length(center) > v.distance(box.lo, box.hi) and v.length(middle) == 0) {
                middle = center;
                continue;
            }
            for (@constCast(shape.verts)) |*p| p.* = v.add(p.*, middle);
            shape.rounded = .{ .origin = middle };
            return shape;
        }
    }

    /// A sweep around the voids of its profile. Null when those are not known,
    /// or do not all lie inside it and beside each other.
    fn hollow(tree: *Tree, item: Entity) !?PolySolid {
        const a = tree.a;
        var observed: Issues = .{};
        const sweep = (try mapping.mapExtrudedWithVoidsWithQuality(tree.file, a, item, &observed, tree.quality)) orelse return null;
        if (observed.incomplete()) return null;
        const outer = try admit(a, tree.budget, try extrude(a, sweep.outer_loop, sweep.dir, sweep.depth), .outlined);
        const voids = try a.alloc(PolySolid, sweep.inner_loops.len);
        var volume6 = planar.volume6(outer);
        for (sweep.inner_loops, voids) |loop, *hole| {
            hole.* = try admit(a, tree.budget, try extrude(a, loop, sweep.dir, sweep.depth), .outlined);
            volume6 -= planar.volume6(hole.*);
        }
        const rest = try evaluate(a, tree.budget, &.{outer}, voids, .subtract);
        return if (@abs(planar.volume6(rest) - volume6) <= 1e-6 * volume6) rest else null;
    }

    fn noteQualityVisit(tree: *Tree) E!bool {
        if (comptime @import("builtin").is_test) test_last_quality_visits += 1;
        if (tree.quality_visits >= max_quality_visits) return false;
        tree.quality_visits += 1;
        if ((tree.quality_visits & 63) == 0 and cancelled()) return error.OutOfMemory;
        try tree.budget.charge(1);
        return true;
    }

    /// Whether sampling `curve` actually depends on `CurveQuality` (false for
    /// purely straight lines, polylines, and linear-only indexed/composite curves).
    fn curveUsesQuality(tree: *Tree, maybe_curve: ?Entity, depth: usize) E!bool {
        const curve = maybe_curve orelse return false;
        if (!try tree.noteQualityVisit()) return true;
        if (tree.quality_memo.get(curve.id)) |state| return state != .straight;
        if (curve.isType("IFCPOLYLINE") or curve.isType("IFCLINE")) return false;
        if (depth >= 32) return true;
        try tree.quality_memo.put(tree.memo_a, curve.id, .visiting);
        const curved = blk: {
            if (curve.isType("IFCINDEXEDPOLYCURVE")) {
                const segments = curve.valueAt(1) orelse break :blk false;
                if (segments == .omitted) break :blk false;
                const list = switch (segments) {
                    .list => |l| l,
                    else => break :blk true,
                };
                for (list) |entry| {
                    const seg = switch (entry.value) {
                        .typed_wrapper => |w| w,
                        else => break :blk true,
                    };
                    if (!std.ascii.eqlIgnoreCase(seg.name, "IFCLINEINDEX")) break :blk true;
                }
                break :blk false;
            }
            if (curve.isType("IFCTRIMMEDCURVE")) break :blk try tree.curveUsesQuality(tree.file.refAt(curve, 0), depth + 1);
            if (curve.isType("IFCCOMPOSITECURVE")) {
                const segs = curve.listAt(0) orelse break :blk true;
                for (segs) |entry| {
                    const seg = tree.file.byId(entry.value.asRef() orelse break :blk true) orelse break :blk true;
                    if (!seg.isType("IFCCOMPOSITECURVESEGMENT")) break :blk true;
                    if (try tree.curveUsesQuality(tree.file.refAt(seg, 2), depth + 1)) break :blk true;
                }
                break :blk false;
            }
            break :blk true;
        };
        try tree.quality_memo.put(tree.memo_a, curve.id, if (curved) .curved else .straight);
        return curved;
    }

    /// Whether sampling `prof` actually depends on `CurveQuality`.
    fn profileUsesQuality(tree: *Tree, maybe_prof: ?Entity, depth: usize) E!bool {
        const prof = maybe_prof orelse return false;
        if (!try tree.noteQualityVisit()) return true;
        if (tree.quality_memo.get(prof.id)) |state| return state != .straight;
        if (prof.isType("IFCRECTANGLEPROFILEDEF") or prof.isType("IFCTRAPEZIUMPROFILEDEF")) return false;
        if (prof.isType("IFCRECTANGLEHOLLOWPROFILEDEF")) return positiveRealAt(prof, 6) or positiveRealAt(prof, 7);
        if (prof.isType("IFCROUNDEDRECTANGLEPROFILEDEF")) return positiveRealAt(prof, 5);
        if (prof.isType("IFCCIRCLEPROFILEDEF") or prof.isType("IFCCIRCLEHOLLOWPROFILEDEF") or prof.isType("IFCELLIPSEPROFILEDEF")) return true;
        if (depth >= 32) return true;
        try tree.quality_memo.put(tree.memo_a, prof.id, .visiting);
        const curved = blk: {
            if (prof.isType("IFCDERIVEDPROFILEDEF") or prof.isType("IFCMIRROREDPROFILEDEF")) {
                break :blk try tree.profileUsesQuality(tree.file.refAt(prof, 2), depth + 1);
            }
            if (prof.isType("IFCCOMPOSITEPROFILEDEF")) {
                const list = prof.listAt(2) orelse break :blk true;
                for (list) |entry| {
                    if (try tree.profileUsesQuality(tree.file.byId(entry.value.asRef() orelse break :blk true), depth + 1)) break :blk true;
                }
                break :blk false;
            }
            if (prof.isType("IFCARBITRARYCLOSEDPROFILEDEF") or prof.isType("IFCARBITRARYOPENPROFILEDEF") or prof.isType("IFCCENTERLINEPROFILEDEF")) {
                break :blk try tree.curveUsesQuality(tree.file.refAt(prof, 2), depth + 1);
            }
            if (prof.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) {
                if (try tree.curveUsesQuality(tree.file.refAt(prof, 2), depth + 1)) break :blk true;
                const inners = prof.listAt(3) orelse break :blk false;
                for (inners) |entry| {
                    if (try tree.curveUsesQuality(tree.file.byId(entry.value.asRef() orelse break :blk true), depth + 1)) break :blk true;
                }
                break :blk false;
            }
            if (prof.isType("IFCISHAPEPROFILEDEF")) {
                const legacy = std.ascii.startsWithIgnoreCase(tree.file.header.schemaName() orelse "", "IFC2X3");
                break :blk positiveRealAt(prof, 7) or (!legacy and positiveRealAt(prof, 8));
            }
            if (prof.isType("IFCASYMMETRICISHAPEPROFILEDEF")) {
                const legacy = std.ascii.startsWithIgnoreCase(tree.file.header.schemaName() orelse "", "IFC2X3");
                break :blk positiveRealAt(prof, 7) or positiveRealAt(prof, 10) or (!legacy and (positiveRealAt(prof, 11) or positiveRealAt(prof, 13)));
            }
            if (prof.isType("IFCLSHAPEPROFILEDEF")) break :blk positiveRealAt(prof, 6) or positiveRealAt(prof, 7);
            if (prof.isType("IFCUSHAPEPROFILEDEF") or prof.isType("IFCZSHAPEPROFILEDEF")) break :blk positiveRealAt(prof, 7) or positiveRealAt(prof, 8);
            if (prof.isType("IFCCSHAPEPROFILEDEF")) break :blk positiveRealAt(prof, 7);
            if (prof.isType("IFCTSHAPEPROFILEDEF")) break :blk positiveRealAt(prof, 7) or positiveRealAt(prof, 8) or positiveRealAt(prof, 9);
            if (prof.isType("IFCCRANERAILASHAPEPROFILEDEF") or prof.isType("IFCCRANERAILFSHAPEPROFILEDEF")) break :blk positiveRealAt(prof, 5);
            break :blk true;
        };
        try tree.quality_memo.put(tree.memo_a, prof.id, if (curved) .curved else .straight);
        return curved;
    }

    fn shellUsesQuality(tree: *Tree, maybe_shell: ?Entity) E!bool {
        const shell = maybe_shell orelse return true;
        if (!try tree.noteQualityVisit()) return true;
        if (tree.quality_memo.get(shell.id)) |state| return state != .straight;
        try tree.quality_memo.put(tree.memo_a, shell.id, .visiting);
        const curved = blk: {
            const faces = shell.listAt(0) orelse break :blk true;
            for (faces) |f_entry| {
                if (!try tree.noteQualityVisit()) break :blk true;
                const face = tree.file.byId(f_entry.value.asRef() orelse break :blk true) orelse break :blk true;
                if (face.isType("IFCADVANCEDFACE")) {
                    const surf = tree.file.refAt(face, 1) orelse break :blk true;
                    if (!surf.isType("IFCPLANE")) break :blk true;
                }
                const bounds = face.listAt(0) orelse break :blk true;
                for (bounds) |b_entry| {
                    const fb_id = b_entry.value.asRef() orelse break :blk true;
                    const fb = mapping.faceBoundAt(tree.file, fb_id) orelse break :blk true;
                    const loop = tree.file.byId(fb.loop_id) orelse break :blk true;
                    if (loop.isType("IFCPOLYLOOP")) continue;
                    if (loop.isType("IFCEDGELOOP")) {
                        const edges = loop.listAt(0) orelse break :blk true;
                        for (edges) |e_entry| {
                            const oe = tree.file.byId(e_entry.value.asRef() orelse break :blk true) orelse break :blk true;
                            const ec = tree.file.refAt(oe, 2) orelse break :blk true;
                            if (!ec.isType("IFCEDGECURVE")) break :blk true;
                            if (try tree.curveUsesQuality(tree.file.refAt(ec, 2), 0)) break :blk true;
                        }
                    } else break :blk true;
                }
            }
            break :blk false;
        };
        try tree.quality_memo.put(tree.memo_a, shell.id, if (curved) .curved else .straight);
        return curved;
    }

    fn advancedBrepUsesQuality(tree: *Tree, item: Entity) E!bool {
        if (try tree.shellUsesQuality(tree.file.refAt(item, 0))) return true;
        if (item.isType("IFCADVANCEDBREPWITHVOIDS")) {
            const voids = item.listAt(1) orelse return true;
            for (voids) |v_entry| {
                if (try tree.shellUsesQuality(tree.file.byId(v_entry.value.asRef() orelse return true))) return true;
            }
        }
        return false;
    }
};

const QualityState = enum { visiting, straight, curved };
const max_quality_visits: usize = 65_536;

fn fromMesh(a: A, mesh: geom.MeshType) E!PolySolid {
    const verts = try a.alloc(V, mesh.nv);
    for (verts, 0..) |*p, i| p.* = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
    return .{ .verts = verts, .tris = std.mem.bytesAsSlice(Tri, std.mem.sliceAsBytes(mesh.tris)), .rounded = .{} };
}

/// Stores a finished solid. What f32 cannot tell apart where it lies would turn
/// a thin part into a hole, a narrow gap into faces inside the solid, or either
/// into nothing. That is reported, and best effort goes on without them.
fn store(mesh_alloc: A, a: A, budget: *Budget, exact: PolySolid, issues: ?*Issues, id: u64, stored: *?Bound) geom.GeomError!geom.MeshType {
    var solid = exact;
    var exact_bound: Bound = @splat(0);
    var was_collapsed = false;
    if (!try planar.storable(a, budget, solid)) lost: {
        if (try planar.settled(a, budget, solid)) |rest| {
            solid = rest;
            break :lost;
        }
        geom.diagnostic.noteDetail(issues, .invalid_geometry, .precision_loss, id);
        if (issues == null) return error.IncompleteGeometry;
        for (exact.verts) |p| {
            const q: [3]f32 = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
            try geom.absolute_error.cast(&exact_bound, p, q);
        }
        solid = try planar.collapsed(a, budget, solid);
        was_collapsed = true;
    }
    if (solid.tris.len == 0) return geom.MeshType.empty(mesh_alloc);
    const mesh = (try geom.build_mesh(mesh_alloc, solid, stored)) orelse return error.BooleanOperationFailed;
    if (was_collapsed) if (stored.*) |*b| {
        for (b, exact_bound) |*axis, eb| axis.* = @max(axis.*, eb);
    };
    return mesh;
}

/// Evaluates a boolean item into one closed mesh, which is empty when nothing
/// remains, and subtracts the openings of `host`. `transform` places the item in
/// the frame of the mesh. The result is measured when one of its operands would
/// be.
pub noinline fn evaluateBooleanTree(mesh_alloc: A, openings: *const geom.openings.OpeningsIndex, file: *File, item: Entity, transform: Mat4, host: ?Entity, placement: Mat4, issues: ?*Issues, quality: Quality, measured: ?*?Bound) geom.GeomError!geom.MeshType {
    return evaluateBodies(mesh_alloc, openings, file, &.{.{ .item = item, .transform = transform }}, host, placement, issues, quality, measured);
}

fn positiveRealAt(item: Entity, index: usize) bool {
    const val = item.valueAt(index) orelse return false;
    const r = val.asReal() orelse return false;
    return std.math.isFinite(r) and r > 0;
}

/// Test-only counter recording attempts taken by the latest `evaluateBodies` call.
pub var test_last_evaluate_attempts: usize = 0;
/// Test-only counter recording entity visits in quality classification during the latest `evaluateBodies` call.
pub var test_last_quality_visits: usize = 0;
/// Test-only work budget override for exercising adaptive coarsening deterministically.
pub var test_work_budget_override: ?usize = null;

/// Combine every additive operand in a single frame before cutting openings.
/// All operands share the same work, memory and depth limits. When curved
/// operands hit a resource limit, retry with progressively coarser curve
/// quality and record `resource_limit` on the resulting partial item (#301, #315).
pub noinline fn evaluateBodies(mesh_alloc: A, openings: *const geom.openings.OpeningsIndex, file: *File, bodies: []const mapping.BodyItem, host: ?Entity, placement: Mat4, issues: ?*Issues, quality: Quality, measured: ?*?Bound) geom.GeomError!geom.MeshType {
    @branchHint(.cold);
    const item = bodies[0].item;
    const transform = bodies[0].transform;
    const first_affine = geom.affine(transform) orelse return error.IncompleteGeometry;

    const max_coarsen_attempts: usize = 6;
    const target_curved_tris: f64 = 8_000.0;
    var current_quality = quality;
    var prev_chord: ?f64 = if (quality) |q| q.chord_error else null;
    var coarsened = false;
    var coarsen_culprit: u64 = 0;
    var prev_curved_tris: usize = std.math.maxInt(usize);
    var prev_leaf_limit_failed = false;
    var attempt: usize = 0;
    if (comptime @import("builtin").is_test) {
        test_last_evaluate_attempts = 0;
        test_last_quality_visits = 0;
    }

    while (true) : (attempt += 1) {
        if (cancelled()) return error.OutOfMemory;
        if (comptime @import("builtin").is_test) test_last_evaluate_attempts += 1;
        var limit = geom.limit.LimitedAllocator.init(mesh_alloc, memory_limit);
        var arena = std.heap.ArenaAllocator.init(limit.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var attempt_issues: Issues = .{};
        const report_issues: ?*Issues = if (issues != null) &attempt_issues else null;
        const local_quality = geom.transform_quality(current_quality, placement, transform, report_issues) catch |err| {
            if (issues) |dst| dst.merge(attempt_issues);
            try geom.errors_mod.propagateResource(err);
            return error.IncompleteGeometry;
        };
        const test_override: ?usize = if (comptime @import("builtin").is_test) test_work_budget_override else null;
        var budget: Budget = .{
            .scratch = limit.allocator(),
            .work = test_override orelse Budget.max_work,
            .cut_scale_remaining = if (test_override != null) 0 else 3 * Budget.max_work,
            .precision = precisionOf(file),
        };
        var nodes: usize = max_nodes;
        var tree: Tree = .{
            .a = a,
            .memo_a = a,
            .file = file,
            .openings = openings,
            .placement = placement,
            .transform = transform,
            .sizes = sizesOf(transform),
            .reflected = first_affine.reflected,
            .issues = &attempt_issues,
            .quality = local_quality,
            .budget = &budget,
            .nodes = &nodes,
        };
        var faceted = false;
        var bound: ?Bound = null;
        const solved: geom.GeomError!geom.MeshType = solve: {
            var solid = tree.whole(item) catch |err| break :solve err;
            if (bodies.len > 1) {
                const operands = a.alloc(PolySolid, bodies.len) catch |err| break :solve err;
                operands[0] = solid;
                for (bodies[1..], operands[1..]) |body, *operand| {
                    tree.transform = body.transform;
                    tree.sizes = sizesOf(body.transform);
                    tree.reflected = (geom.affine(body.transform) orelse {
                        tree.culprit = body.item.id;
                        break :solve error.InvalidBoolean;
                    }).reflected;
                    tree.quality = geom.transform_quality(current_quality, placement, body.transform, report_issues) catch |err| {
                        try geom.errors_mod.propagateResource(err);
                        break :solve error.IncompleteGeometry;
                    };
                    operand.* = tree.whole(body.item) catch |err| break :solve err;
                }
                tree.culprit = item.id;
                solid = evaluate(a, &budget, operands, &.{}, .subtract) catch |err| break :solve err;
            }
            faceted = tree.faceted;
            if (host) |h| if (solid.tris.len > 0) {
                var cutting: Cutting = .init(a, &budget, openings, file, h, placement, report_issues, current_quality);
                if (coarsened) {
                    if (openings.contains(h.id)) cutting.skipAll(.resource_limit);
                } else {
                    if (try cutting.apply(solid, &limit)) |rest| solid = rest;
                    if (cutting.incomplete and issues == null and !transform.isIdentity()) break :solve error.IncompleteGeometry;
                    faceted = faceted or cutting.faceted;
                }
            };
            // Release dead operand/cutter buffers before `store()` when they
            // dominate the arena and the final solid fits easily without
            // transiently exceeding the per-item memory limit.
            const solid_bytes = solid.verts.len * @sizeOf(V) + solid.tris.len * @sizeOf(Tri);
            if (solid.tris.len > 0 and limit.active_bytes > solid_bytes *| 2 and limit.active_bytes +| solid_bytes < memory_limit * 3 / 4) {
                var store_arena = std.heap.ArenaAllocator.init(limit.allocator());
                defer store_arena.deinit();
                const sa = store_arena.allocator();
                solid = .{
                    .verts = sa.dupe(V, solid.verts) catch |err| break :solve err,
                    .tris = sa.dupe(Tri, solid.tris) catch |err| break :solve err,
                    .verts_are_welded = solid.verts_are_welded,
                    .rounded = solid.rounded,
                    .noise = solid.noise,
                };
                _ = arena.reset(.free_all);
                break :solve store(mesh_alloc, sa, &budget, solid, report_issues, item.id, &bound);
            }
            break :solve store(mesh_alloc, a, &budget, solid, report_issues, item.id, &bound);
        };
        if (solved) |m| {
            var mesh = m;
            if (issues) |dst| {
                dst.merge(attempt_issues);
                if (coarsened) {
                    const chord_error_metres: f64 = if (current_quality) |q| blk: {
                        const scale = geom.units.resolveLengthStrict(file) orelse geom.units.resolveLength(file).scale_to_metres;
                        if (q.chord_error) |ce| {
                            const metres = ce * scale;
                            if (std.math.isFinite(metres) and metres > 0) break :blk metres;
                        }
                        break :blk 0;
                    } else 0;
                    geom.diagnostic.noteCoarsened(dst, .resource_limit, .resource_limit, coarsen_culprit, chord_error_metres);
                }
            } else if (attempt_issues.incomplete() or coarsened) {
                mesh.deinit();
                return error.IncompleteGeometry;
            }
            if (measured) |out| out.* = if (faceted) bound else null;
            return mesh;
        } else |err| {
            if (cancelled()) return error.OutOfMemory;
            const is_limit = exhausted(err, &budget, &limit) or err == error.GeometryTooLarge;
            if (is_limit and issues != null and tree.curved and attempt < max_coarsen_attempts) {
                if (current_quality) |*q| if (q.chord_error) |chord| {
                    if (tree.leaf_limit_failed) {
                        // An operand failed during construction (e.g. `max_segments`
                        // on a larger sibling while an earlier small curved operand
                        // already plateaued). Preserve and advance chord progress;
                        // also relax `max_angle` when the angle cap itself can block
                        // `max_segments` (or when repeated 0-triangle failures occur).
                        var changed = false;
                        const factor: f64 = if (tree.curved_tris > 0)
                            @max(4.0, @as(f64, @floatFromInt(tree.curved_tris)) / target_curved_tris)
                        else
                            4.0;
                        const next_chord = chord * factor;
                        if (std.math.isFinite(next_chord) and next_chord > chord) {
                            prev_chord = chord;
                            q.chord_error = next_chord;
                            changed = true;
                        }
                        const angle_blocks_segments = (std.math.tau / q.max_angle) > @as(f64, @floatFromInt(q.max_segments));
                        if (q.max_angle < std.math.pi / 4.0 and (angle_blocks_segments or (prev_leaf_limit_failed and tree.curved_tris == 0))) {
                            const next_angle = @min(std.math.pi / 4.0, q.max_angle * 2.0);
                            if (next_angle > q.max_angle) {
                                q.max_angle = next_angle;
                                changed = true;
                            }
                        }
                        if (changed) {
                            if (!coarsened) coarsen_culprit = if (tree.culprit != 0) tree.culprit else item.id;
                            coarsened = true;
                            if (tree.curved_tris > 0) prev_curved_tris = tree.curved_tris;
                            prev_leaf_limit_failed = true;
                            continue;
                        }
                    } else {
                        const progressed = if (tree.curved_tris > 0)
                            (attempt == 0 or prev_leaf_limit_failed or tree.curved_tris < prev_curved_tris)
                        else
                            true;
                        if (progressed) {
                            const ratio: f64 = if (tree.curved_tris > 0) @as(f64, @floatFromInt(tree.curved_tris)) / target_curved_tris else 4.0;
                            const factor: f64 = @max(4.0, ratio);
                            const next_chord = chord * factor;
                            if (std.math.isFinite(next_chord) and next_chord > chord) {
                                if (!coarsened) coarsen_culprit = if (tree.culprit != 0) tree.culprit else item.id;
                                coarsened = true;
                                if (tree.curved_tris > 0) prev_curved_tris = tree.curved_tris;
                                prev_leaf_limit_failed = false;
                                prev_chord = chord;
                                q.chord_error = next_chord;
                                continue;
                            }
                        } else if (q.max_angle < std.math.pi / 4.0) {
                            const next_angle = @min(std.math.pi / 4.0, q.max_angle * 2.0);
                            if (next_angle > q.max_angle) {
                                if (!coarsened) coarsen_culprit = if (tree.culprit != 0) tree.culprit else item.id;
                                coarsened = true;
                                prev_curved_tris = tree.curved_tris;
                                prev_leaf_limit_failed = false;
                                if (prev_chord) |pc| q.chord_error = pc;
                                q.max_angle = next_angle;
                                continue;
                            }
                        }
                    }
                };
            }
            if (issues) |dst| dst.merge(attempt_issues);
            const blame = if (tree.culprit != 0) tree.culprit else item.id;
            const detail: geom.diagnostic.Detail = switch (err) {
                error.UnsupportedBooleanOperand => .unsupported_operand,
                error.UnsupportedBooleanOperator => .unsupported_operator,
                error.BooleanDepthExceeded => .depth_limit,
                error.BooleanCycle => .cycle,
                error.InvalidBoolean => .invalid_attribute,
                error.BooleanOperationFailed => .boolean_operation_failed,
                else => if (exhausted(err, &budget, &limit)) {
                    return geom.issue(issues, error.BooleanOperationFailed, .resource_limit, blame);
                } else {
                    if (err == error.GeometryTooLarge) geom.diagnostic.noteDetail(issues, .resource_limit, .resource_limit, blame);
                    return err;
                },
            };
            return geom.issue(issues, err, detail, blame);
        }
    }
}

/// Whether the limits of this evaluation caused the error.
fn exhausted(err: anyerror, budget: *const Budget, limit: *const geom.limit.LimitedAllocator) bool {
    return err == error.GeometryTooLarge and budget.work == 0 or err == error.OutOfMemory and limit.last_failure_was_limit;
}

/// Subtracts one sweep from a closed mesh.
pub fn subtractSweep(mesh_alloc: A, a: A, file: *const File, mesh: geom.MeshType, base: []const V, dir: V, depth: f64) geom.GeomError!geom.MeshType {
    const body = try fromMesh(a, mesh);
    var budget: Budget = .{ .scratch = mesh_alloc, .precision = precisionOf(file) };
    const cutter = try admit(a, &budget, try extrude(a, base, dir, depth), .outlined);
    const rest = try evaluate(a, &budget, &.{try admit(a, &budget, body, .exact)}, &.{cutter}, .subtract);
    var stored: ?Bound = null;
    return store(mesh_alloc, a, &budget, rest, null, 0, &stored);
}

pub const Subtraction = struct {
    cut_any: bool = false,
    /// Some opening was reported instead of cut.
    incomplete: bool = false,
};

/// Subtracts all openings of `host` from one of its items, which `transform`
/// places in the frame of the mesh. Any solid may be a cutter. A mesh the item
/// has already stands in for it where it is no operand itself, and is replaced
/// only by a complete result, or by the item itself if the mesh is inside out.
/// `measured` is the bound of the mesh, if known, and
/// then of the result.
pub noinline fn subtractOpenings(mesh_alloc: A, openings: *const geom.openings.OpeningsIndex, file: *File, host: Entity, item: Entity, transform: Mat4, mesh: *?geom.MeshType, placement: Mat4, issues: ?*Issues, quality: Quality, measured: ?*?Bound) geom.GeomError!Subtraction {
    @branchHint(.cold);
    var limit = geom.limit.LimitedAllocator.init(mesh_alloc, memory_limit);
    var arena = std.heap.ArenaAllocator.init(limit.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var budget: Budget = .{ .scratch = limit.allocator(), .precision = precisionOf(file) };
    var cutting: Cutting = .init(a, &budget, openings, file, host, placement, issues, quality);
    var observed: Issues = .{};
    var store_issues: Issues = .{};
    var stored: ?Bound = null;
    const cut = solve: {
        const body = (cutting.body(item, transform, mesh.*, &observed) catch |err| break :solve err) orelse {
            try cutting.skipIntersecting(mesh.*, .unsupported_opening);
            return .{ .incomplete = cutting.incomplete };
        };
        const rest = try cutting.apply(body, &limit) orelse if (observed.has(.invalid_geometry)) body else return .{ .incomplete = cutting.incomplete };
        break :solve store(mesh_alloc, a, &budget, rest, if (issues != null) &store_issues else null, item.id, &stored);
    } catch |err| {
        if (exhausted(err, &budget, &limit)) {
            cutting.skipAll(.resource_limit);
            return .{ .incomplete = true };
        }
        if (err == error.BooleanOperationFailed and issues != null) {
            cutting.skipAll(.boolean_operation_failed);
            return .{ .incomplete = true };
        }
        return err;
    };
    if (issues) |seen| {
        seen.merge(observed);
        seen.merge(store_issues);
    }
    if (mesh.*) |*old| old.deinit();
    mesh.* = cut;
    const bound = stored orelse @as(Bound, @splat(0));
    if (cutting.progress) |p| {
        p.cut = true;
        if (cutting.faceted) p.faceted = bound;
    }
    if (measured) |out| if (out.* != null) {
        out.* = bound;
    };
    return .{ .cut_any = true, .incomplete = cutting.incomplete };
}

/// Cuts one solid by the openings of a product.
const Cutting = struct {
    a: A,
    budget: *Budget,
    index: *const geom.openings.OpeningsIndex,
    file: *File,
    host: u64,
    placement: Mat4,
    issues: ?*Issues,
    quality: Quality,
    progress: ?*geom.openings.Progress,
    incomplete: bool = false,
    /// Whether something cut the solid that is bound to follow its source faces.
    faceted: bool = false,

    const Cutter = struct { solid: PolySolid, opening: u64, faceted: bool = false };

    fn init(a: A, budget: *Budget, index: *const geom.openings.OpeningsIndex, file: *File, host: Entity, placement: Mat4, issues: ?*Issues, quality: Quality) Cutting {
        return .{ .a = a, .budget = budget, .index = index, .file = file, .host = host.id, .placement = placement, .issues = issues, .quality = quality, .progress = geom.openings.progressOf(index, host.id) };
    }

    fn skip(self: *Cutting, detail: geom.diagnostic.Detail, id: u64) void {
        geom.diagnostic.noteDetail(self.issues, .opening_fallback, detail, id);
        self.incomplete = true;
    }

    /// Reports once that no opening can be cut.
    fn skipAll(self: *Cutting, detail: geom.diagnostic.Detail) void {
        if (self.progress) |p| @memset(p.met, true);
        self.skip(detail, geom.openings.firstOpeningId(self.index, self.host));
    }

    /// When the host solid cannot be admitted for Boolean cutting, only report
    /// `detail` for openings whose bounds actually intersect the host mesh.
    /// Non-intersecting direct openings remain unmet so the caller records
    /// `opening_no_intersection`, while non-intersecting inherited openings
    /// produce zero diagnostics (matching extruded hosts).
    fn skipIntersecting(self: *Cutting, host_mesh: ?geom.MeshType, detail: geom.diagnostic.Detail) geom.GeomError!void {
        const m = host_mesh orelse {
            self.skipAll(detail);
            return;
        };
        if (m.nv == 0) {
            self.skipAll(detail);
            return;
        }
        var host_box: planar.Box = .{};
        for (0..m.nv) |vi| {
            host_box.add(.{ m.verts[3 * vi], m.verts[3 * vi + 1], m.verts[3 * vi + 2] });
        }
        var openings: std.ArrayList(Entity) = .empty;
        const direct = try geom.openings.openingsForHostIndexed(self.a, self.index, self.host, &openings);
        const met: []bool = if (self.progress) |p| p.met else &.{};
        const to_host = self.placement.invertOrthonormal();
        var nodes: usize = max_nodes;
        var probe = std.heap.ArenaAllocator.init(self.budget.scratch);
        defer probe.deinit();
        for (openings.items, 0..) |opening, i| {
            var skip_issues: Issues = .{};
            switch (geom.classify_opening(self.file, opening, &skip_issues)) {
                .none => {},
                .silent => {
                    if (i < met.len) met[i] = true;
                    continue;
                },
                .with_issues => {
                    if (i < met.len) met[i] = true;
                    if (self.issues) |dst| dst.mergeCauses(skip_issues);
                    self.incomplete = true;
                    continue;
                },
            }
            _ = probe.reset(.free_all);
            const probe_a = probe.allocator();
            var observed: Issues = .{};
            const position = mapping.productPlacementReported(self.file, opening, &observed);
            const items = try mapping.openingItems(self.file, probe_a, opening, &observed, if (self.progress) |p| p.selector else .{});
            const rep_incomplete = observed.incomplete();
            var reaches = false;
            for (items) |opening_item| {
                const transform = Mat4.mul(to_host, Mat4.mul(position, opening_item.transform));
                if (geom.affine(transform) == null) {
                    reaches = true;
                    break;
                }
                const fast_miss = self.misses(host_box, opening_item.item, transform) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    reaches = true;
                    break;
                };
                if (fast_miss) continue;
                if (try self.openingItemMissesBox(probe_a, host_box, opening_item.item, transform, &nodes)) continue;
                reaches = true;
                break;
            }
            if (!reaches) {
                if ((i < direct or rep_incomplete) and observed.incomplete()) {
                    if (i < met.len) met[i] = true;
                    if (self.issues) |dst| dst.mergeCauses(observed);
                    self.incomplete = true;
                }
                continue;
            }
            if (i < met.len) met[i] = true;
            self.skip(detail, opening.id);
        }
    }

    fn boxesDisjoint(a_box: planar.Box, b_box: planar.Box, pad: f64) bool {
        for (0..3) |i| {
            if (a_box.hi[i] + pad < b_box.lo[i] or b_box.hi[i] + pad < a_box.lo[i]) return true;
        }
        return false;
    }

    /// Conservative outward padding for sampled curved opening AABBs in
    /// host-local coordinates so inscribed polygons/arcs never falsely miss
    /// a genuinely intersecting host surface.
    fn curvedBoundsPad(self: *Cutting, item: Entity, box: planar.Box, local_quality: Quality, transform: Mat4) f64 {
        const half_diag = 0.5 * v.distance(box.lo, box.hi);
        const max_coord = @max(
            @max(@abs(box.lo[0]), @abs(box.hi[0])),
            @max(@max(@abs(box.lo[1]), @abs(box.hi[1])), @max(@abs(box.lo[2]), @abs(box.hi[2]))),
        );
        const tol_slack = @max(self.budget.precision, 1e-6) + max_coord * 0x1p-22;
        const stretch = geom.quality_options.stretchBound(transform.m) catch return std.math.inf(f64);
        const curve_pad: f64 = if (local_quality) |q| blk: {
            const seg_half = std.math.pi / @as(f64, @floatFromInt(@max(q.max_segments, 3)));
            const ang_half = @min(std.math.pi / 3.0, @max(0.5 * q.max_angle, seg_half));
            if (q.chord_error) |ce| {
                // Factor 2 covers composed curved sweeps (e.g. curved rail + circular cross-section).
                break :blk @max(2.0 * ce * stretch, half_diag * (1.0 - @cos(seg_half)));
            }
            break :blk 2.0 * half_diag * (1.0 - @cos(ang_half));
        } else blk: {
            const legacy_sagitta = half_diag * (1.0 - @cos(std.math.pi / 12.0));
            break :blk @max(legacy_sagitta, if (item.isType("IFCREVOLVEDAREASOLID")) 0.1 * stretch else 0.0);
        };
        if (!std.math.isFinite(curve_pad) or !std.math.isFinite(tol_slack)) return std.math.inf(f64);
        return curve_pad + tol_slack;
    }

    const BoundsProbe = enum { misses, hits, retry_coarse, failed };

    fn openingItemMissesBoxWithQuality(self: *Cutting, probe_a: A, host_box: planar.Box, item: Entity, transform: Mat4, reflected: bool, local_quality: Quality, nodes: *usize) geom.GeomError!BoundsProbe {
        var ignored: Issues = .{};
        var item_curved = false;
        var tree: Tree = .{
            .a = probe_a,
            .memo_a = probe_a,
            .file = self.file,
            .openings = self.index,
            .placement = self.placement,
            .transform = transform,
            .reflected = reflected,
            .sizes = sizesOf(transform),
            .issues = &ignored,
            .quality = local_quality,
            .budget = self.budget,
            .nodes = nodes,
            .shells = true,
        };
        if (tree.source(item, &ignored, &item_curved)) |bounds| {
            if (ignored.incomplete()) return .hits;
            var there: planar.Box = .{};
            for (bounds.verts) |p| there.add(transform.transformPoint(p));
            const pad: f64 = if (item_curved) self.curvedBoundsPad(item, there, local_quality, transform) else 0.0;
            return if (boxesDisjoint(host_box, there, pad)) .misses else .hits;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.GeometryTooLarge and local_quality != null and self.budget.work > 0) return .retry_coarse;
        }
        const value = tree.operand(item) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.GeometryTooLarge and local_quality != null and self.budget.work > 0) return .retry_coarse;
            return .failed;
        };
        for (value.add.items) |s| {
            const there = planar.Box.of(s.verts);
            const pad: f64 = if (tree.curved) self.curvedBoundsPad(item, there, local_quality, transform) else 0.0;
            if (!boxesDisjoint(host_box, there, pad)) return .hits;
        }
        return .misses;
    }

    fn openingItemMissesBox(self: *Cutting, probe_a: A, host_box: planar.Box, item: Entity, transform: Mat4, nodes: *usize) geom.GeomError!bool {
        const frame = geom.affine(transform) orelse return false;
        // Sampling limits (GeometryTooLarge) on an opening must never drop an
        // otherwise renderable host or misclassify a clearly distant opening:
        // fall back to a coarse bounds-only probe with conservative sagitta
        // padding before treating the opening as reaching.
        const local_quality: Quality = geom.transform_quality(self.quality, self.placement, transform, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GeometryTooLarge => null,
            else => return false,
        };
        return switch (try self.openingItemMissesBoxWithQuality(probe_a, host_box, item, transform, frame.reflected, local_quality, nodes)) {
            .misses => true,
            .hits, .failed => false,
            .retry_coarse => switch (try self.openingItemMissesBoxWithQuality(probe_a, host_box, item, transform, frame.reflected, null, nodes)) {
                .misses => true,
                .hits, .retry_coarse, .failed => false,
            },
        };
    }

    /// The item as a closed solid, or the mesh in its place.
    fn body(self: *Cutting, item: Entity, transform: Mat4, mesh: ?geom.MeshType, observed: *Issues) geom.GeomError!?PolySolid {
        var nodes: usize = max_nodes;
        var tree: Tree = .{
            .a = self.a,
            .memo_a = self.a,
            .file = self.file,
            .openings = self.index,
            .placement = self.placement,
            .transform = transform,
            .sizes = sizesOf(transform),
            .reflected = (geom.affine(transform) orelse return null).reflected,
            .issues = observed,
            .quality = geom.transform_quality(self.quality, self.placement, transform, null) catch |err| {
                try geom.errors_mod.propagateResource(err);
                return null;
            },
            .budget = self.budget,
            .nodes = &nodes,
            .shells = true,
            .folded_host = item.id,
        };
        return tree.whole(item) catch |err| {
            if (err == error.OutOfMemory or self.budget.work == 0) return err;
            observed.* = .{};
            const shape = try fromMesh(self.a, mesh orelse return null);
            return admit(self.a, self.budget, try outward(self.a, shape, observed, item.id), .exact) catch |failure| if (failure == error.UnsupportedBooleanOperand) null else failure;
        };
    }

    /// The solid without its openings, or null when it stays as it is. Openings
    /// that exceed a limit are reported and leave it whole.
    fn apply(self: *Cutting, solid: PolySolid, limit: *const geom.limit.LimitedAllocator) geom.GeomError!?PolySolid {
        self.budget.work = Budget.max_work;
        return self.run(solid) catch |err| {
            if (!exhausted(err, self.budget, limit)) return err;
            self.budget.work = Budget.max_work;
            self.skipAll(.resource_limit);
            return null;
        };
    }

    const MissState = enum(u8) { visiting, hit, miss };

    /// Cheap conservative AABB rejection before meshing or closing an opening.
    /// Uncertain bounds return `false` and fall through to the full path.
    fn misses(self: *Cutting, box: planar.Box, item: Entity, transform: Mat4) planar.Error!bool {
        var memo: std.AutoHashMapUnmanaged(u64, MissState) = .{};
        defer memo.deinit(self.budget.scratch);
        return self.missesAt(&memo, box, item, transform, 0);
    }

    fn missesAt(self: *Cutting, memo: *std.AutoHashMapUnmanaged(u64, MissState), box: planar.Box, item: Entity, transform: Mat4, depth: usize) planar.Error!bool {
        if (depth >= 16) return false;
        if (memo.get(item.id)) |state| return state == .miss;
        try memo.put(self.budget.scratch, item.id, .visiting);
        const result = try self.missesUncached(memo, box, item, transform, depth);
        try memo.put(self.budget.scratch, item.id, if (result) .miss else .hit);
        return result;
    }

    fn missesUncached(self: *Cutting, memo: *std.AutoHashMapUnmanaged(u64, MissState), box: planar.Box, item: Entity, transform: Mat4, depth: usize) planar.Error!bool {
        if (item.isType("IFCTRIANGULATEDFACESET") or item.isType("IFCPOLYGONALFACESET")) {
            const id = item.refIdAt(0) orelse (if (self.file.cursorById(item.id)) |c| c.refAt(0) else null) orelse return false;
            var bounds: planar.Box = .{};
            if (self.file.cursorById(id)) |cursor| {
                var coordinates = cursor.cartesianPointList3DCoordinates() orelse return false;
                while (coordinates.next()) |p| {
                    try self.budget.charge(1);
                    if (!extendBounds(&bounds, box, transform.transformPoint(p))) return false;
                }
                if (coordinates.discarded) return false;
            } else {
                const list = self.file.byId(id) orelse return false;
                for (list.listAt(0) orelse return false) |row| {
                    try self.budget.charge(1);
                    const values = switch (row.value) {
                        .list => |l| l,
                        else => return false,
                    };
                    if (values.len != 3) return false;
                    var p: V = undefined;
                    for (&p, values) |*x, value| x.* = value.value.asReal() orelse return false;
                    if (!extendBounds(&bounds, box, transform.transformPoint(p))) return false;
                }
            }
            return bounds.lo[0] <= bounds.hi[0];
        }
        if (item.isType("IFCFACETEDBREP") or item.isType("IFCFACETEDBREPWITHVOIDS")) {
            const shell = self.file.refAt(item, 0) orelse return false;
            var bounds: planar.Box = .{};
            if (!try self.scanShellBounds(&bounds, box, shell, transform)) return false;
            return bounds.lo[0] <= bounds.hi[0];
        }
        if (item.isType("IFCSHELLBASEDSURFACEMODEL") or item.isType("IFCFACEBASEDSURFACEMODEL")) {
            const shells = item.listAt(0) orelse return false;
            var bounds: planar.Box = .{};
            for (shells) |entry| {
                const shell = self.file.byId(entry.value.asRef() orelse return false) orelse return false;
                if (!try self.scanShellBounds(&bounds, box, shell, transform)) return false;
            }
            return bounds.lo[0] <= bounds.hi[0];
        }
        if (geom.primitive.kind(item)) |k| {
            const pos = geom.solid_position(self.file, item, false) orelse return false;
            const local_xform = Mat4.mul(transform, pos);
            var lo: V = undefined;
            var hi: V = undefined;
            switch (k) {
                .block => {
                    const lx = (item.valueAt(1) orelse return false).asReal() orelse return false;
                    const ly = (item.valueAt(2) orelse return false).asReal() orelse return false;
                    const lz = (item.valueAt(3) orelse return false).asReal() orelse return false;
                    if (!(lx > 0 and ly > 0 and lz > 0)) return false;
                    lo = .{ 0, 0, 0 };
                    hi = .{ lx, ly, lz };
                },
                .sphere => {
                    const r = (item.valueAt(1) orelse return false).asReal() orelse return false;
                    if (!(r > 0)) return false;
                    lo = .{ -r, -r, -r };
                    hi = .{ r, r, r };
                },
                .cylinder, .cone => {
                    const h = (item.valueAt(1) orelse return false).asReal() orelse return false;
                    const r = (item.valueAt(2) orelse return false).asReal() orelse return false;
                    if (!(h > 0 and r > 0)) return false;
                    lo = .{ -r, -r, 0 };
                    hi = .{ r, r, h };
                },
                .pyramid => {
                    const lx = (item.valueAt(1) orelse return false).asReal() orelse return false;
                    const ly = (item.valueAt(2) orelse return false).asReal() orelse return false;
                    const h = (item.valueAt(3) orelse return false).asReal() orelse return false;
                    if (!(lx > 0 and ly > 0 and h > 0)) return false;
                    lo = .{ 0, 0, 0 };
                    hi = .{ lx, ly, h };
                },
            }
            return self.boxCornersMiss(box, local_xform, lo, hi);
        }
        if (mapping.sameType(item.type_name, "IFCCSGSOLID")) {
            try self.budget.charge(1);
            const child = self.file.refAt(item, 0) orelse return false;
            return self.missesAt(memo, box, child, transform, depth + 1);
        }
        if (item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT")) {
            try self.budget.charge(1);
            const name = item.enumAt(0) orelse return false;
            const first = self.file.refAt(item, 1) orelse return false;
            const second = self.file.refAt(item, 2) orelse return false;
            if (mapping.sameType(name, ".DIFFERENCE.")) {
                return self.missesAt(memo, box, first, transform, depth + 1);
            } else if (mapping.sameType(name, ".INTERSECTION.")) {
                if (try self.missesAt(memo, box, first, transform, depth + 1)) return true;
                return self.missesAt(memo, box, second, transform, depth + 1);
            } else if (mapping.sameType(name, ".UNION.")) {
                if (!try self.missesAt(memo, box, first, transform, depth + 1)) return false;
                return self.missesAt(memo, box, second, transform, depth + 1);
            }
        }
        return false;
    }

    fn scanShellBounds(self: *Cutting, bounds: *planar.Box, box: planar.Box, shell: Entity, transform: Mat4) planar.Error!bool {
        const faces = shell.listAt(0) orelse return false;
        for (faces) |f_entry| {
            const face = self.file.byId(f_entry.value.asRef() orelse return false) orelse return false;
            const face_bounds = face.listAt(0) orelse return false;
            for (face_bounds) |b_entry| {
                const fb = self.file.byId(b_entry.value.asRef() orelse return false) orelse return false;
                const loop = self.file.refAt(fb, 0) orelse return false;
                if (!loop.isType("IFCPOLYLOOP")) return false;
                const poly = loop.listAt(0) orelse return false;
                for (poly) |p_entry| {
                    try self.budget.charge(1);
                    const pt = self.file.cartesianPointAt(p_entry.value.asRef() orelse return false) orelse return false;
                    if (!extendBounds(bounds, box, transform.transformPoint(pt.c))) return false;
                }
            }
        }
        return true;
    }

    fn boxCornersMiss(self: *Cutting, box: planar.Box, transform: Mat4, lo: V, hi: V) planar.Error!bool {
        try self.budget.charge(8);
        var bounds: planar.Box = .{};
        for (0..8) |mask| {
            const corner: V = .{
                if (mask & 1 != 0) hi[0] else lo[0],
                if (mask & 2 != 0) hi[1] else lo[1],
                if (mask & 4 != 0) hi[2] else lo[2],
            };
            if (!extendBounds(&bounds, box, transform.transformPoint(corner))) return false;
        }
        return bounds.lo[0] <= bounds.hi[0];
    }

    fn cloneSolid(dst: A, src: PolySolid) error{OutOfMemory}!PolySolid {
        return .{
            .verts = try dst.dupe(V, src.verts),
            .tris = try dst.dupe(Tri, src.tris),
            .verts_are_welded = src.verts_are_welded,
            .rounded = src.rounded,
            .noise = src.noise,
        };
    }

    fn extendBounds(bounds: *planar.Box, box: planar.Box, p: V) bool {
        for (p) |x| if (!std.math.isFinite(x)) return false;
        bounds.add(p);
        for (0..3) |i| if (bounds.hi[i] < box.lo[i] or bounds.lo[i] > box.hi[i]) return true;
        return false;
    }

    fn run(self: *Cutting, solid: PolySolid) geom.GeomError!?PolySolid {
        const a = self.a;
        const file = self.file;
        var openings: std.ArrayList(Entity) = .empty;
        const direct = try geom.openings.openingsForHostIndexed(a, self.index, self.host, &openings);
        // For each direct opening, whether it met an item or was reported.
        const met: []bool = if (self.progress) |p| p.met else &.{};
        const box = planar.Box.of(solid.verts);
        const to_host = self.placement.invertOrthonormal();
        var cutters: std.ArrayList(Cutter) = .empty;
        var nodes: usize = max_nodes;
        // Isolate per-opening meshing and closing in a resettable arena so many
        // distant openings do not accumulate memory in the host's 64 MiB arena.
        var probe = std.heap.ArenaAllocator.init(self.budget.scratch);
        defer probe.deinit();
        for (openings.items, 0..) |opening, i| {
            var skip_issues: Issues = .{};
            switch (geom.classify_opening(file, opening, &skip_issues)) {
                .none => {},
                .silent => {
                    if (i < met.len) met[i] = true;
                    continue;
                },
                .with_issues => {
                    if (i < met.len) met[i] = true;
                    if (self.issues) |dst| dst.mergeCauses(skip_issues);
                    self.incomplete = true;
                    continue;
                },
            }
            _ = probe.reset(.free_all);
            const probe_a = probe.allocator();
            var observed: Issues = .{};
            const position = mapping.productPlacementReported(file, opening, &observed);
            const items = try mapping.openingItems(file, probe_a, opening, &observed, if (self.progress) |p| p.selector else .{});
            const rep_incomplete = observed.incomplete();
            // An opening shared with other parts may miss this one. Only its
            // bounds need to be trustworthy then.
            var reaches = false;
            const first = cutters.items.len;
            for (items) |item| {
                const transform = Mat4.mul(to_host, Mat4.mul(position, item.transform));
                const sizes = Mat4.mul(sizesOf(to_host), Mat4.mul(sizesOf(position), sizesOf(item.transform)));
                const frame = geom.affine(transform) orelse {
                    observed.addDetail(.opening_fallback, .invalid_placement, opening.id);
                    continue;
                };
                if (try self.misses(box, item.item, transform)) continue;
                const saved_observed = observed;
                const local_quality = geom.transform_quality(self.quality, self.placement, transform, null) catch |err| {
                    if (err == error.GeometryTooLarge and self.budget.work > 0) {
                        if (try self.openingItemMissesBox(probe_a, box, item.item, transform, &nodes)) {
                            observed = saved_observed;
                            continue;
                        }
                    }
                    try geom.errors_mod.propagateResource(err);
                    observed.addDetail(.opening_fallback, .invalid_placement, opening.id);
                    continue;
                };
                const is_boolean = item.item.isType("IFCBOOLEANRESULT") or item.item.isType("IFCBOOLEANCLIPPINGRESULT") or mapping.sameType(item.item.type_name, "IFCCSGSOLID");
                var tree: Tree = .{
                    .a = probe_a,
                    .memo_a = probe_a,
                    .file = file,
                    .openings = self.index,
                    .placement = self.placement,
                    .transform = transform,
                    .reflected = frame.reflected,
                    .sizes = sizes,
                    .issues = &observed,
                    .quality = local_quality,
                    .budget = self.budget,
                    .nodes = &nodes,
                    .shells = true,
                    .clip_box = if (is_boolean) null else box,
                };
                const solids = solve: {
                    const value = tree.operand(item.item) catch |err| break :solve err;
                    break :solve tree.solids(value);
                } catch |err| {
                    if (err == error.OutOfMemory or self.budget.work == 0) return err;
                    if (err == error.GeometryTooLarge) {
                        // A tight curve-sampling cap on a distant opening must not
                        // drop a closed host; probe coarse padded bounds first.
                        if (try self.openingItemMissesBox(probe_a, box, item.item, transform, &nodes)) {
                            observed = saved_observed;
                            continue;
                        }
                        return error.GeometryTooLarge;
                    }
                    // The bounds of a shell with gaps still tell where it is.
                    if (try self.openingItemMissesBox(probe_a, box, item.item, transform, &nodes)) {
                        observed = saved_observed;
                        continue;
                    }
                    reaches = true;
                    if (!observed.has(.opening_fallback)) observed.addDetail(.opening_fallback, if (err == error.BooleanDepthExceeded) .resource_limit else .unsupported_opening, item.item.id);
                    continue;
                };
                // One that takes nothing from this item asks nothing of it.
                // A sub-tolerance film (e.g. re-cutting an already-cut hole
                // whose corners jitter within model precision) counts as reaching
                // without re-triangulating the host.
                for (solids) |cutter| switch (try planar.classifyRemoval(probe_a, self.budget, solid, cutter)) {
                    .none => {},
                    .film => reaches = true,
                    .cut => {
                        reaches = true;
                        try cutters.append(a, .{ .solid = try cloneSolid(a, cutter), .opening = opening.id, .faceted = tree.faceted });
                    },
                };
            }
            // It is reported when no item of the product loses anything.
            // An inherited opening with malformed representation diagnostics
            // cannot be silently ignored even when displaced from this part.
            if (!reaches and ((i >= direct and !rep_incomplete) or !observed.incomplete())) continue;
            if (i < met.len) met[i] = true;
            if (observed.incomplete()) {
                // A shell that is only inside out is cut nevertheless.
                var turned: Issues = .{};
                turned.addDetail(.invalid_geometry, .invalid_direction, 0);
                const cut = observed.bits == turned.bits and observed.detailsMask(.invalid_geometry) == turned.detailsMask(.invalid_geometry);
                if (!cut and !observed.has(.opening_fallback)) observed.addDetail(.opening_fallback, .unsupported_opening, opening.id);
                if (self.issues) |issues| issues.mergeCauses(observed);
                self.incomplete = true;
            }
            if (observed.has(.invalid_placement)) cutters.items.len = first;
        }
        if (cutters.items.len == 0) return null;
        if (localAnchor(solid)) |anchor| {
            const neg = v.scale(anchor, -1);
            const shifted_solid = try shiftSolid(a, solid, neg);
            const shifted_cutters = try a.alloc(Cutter, cutters.items.len);
            for (cutters.items, shifted_cutters) |c, *sc| {
                sc.* = .{ .solid = try shiftSolid(a, c.solid, neg), .opening = c.opening, .faceted = c.faceted };
            }
            const rest = (try self.cutAll(shifted_solid, shifted_cutters)) orelse return null;
            self.budget.narrow = true;
            return try shiftSolid(a, rest, anchor);
        }
        return self.cutAll(solid, cutters.items);
    }

    fn localAnchor(solid: PolySolid) ?V {
        if (solid.verts.len == 0) return null;
        const box = planar.Box.of(solid.verts);
        const center = v.scale(v.add(box.lo, box.hi), 0.5);
        const size = v.distance(box.lo, box.hi);
        const mag = @max(@abs(center[0]), @max(@abs(center[1]), @abs(center[2])));
        if (!std.math.isFinite(mag) or !(mag > @max(size, 64.0))) return null;
        return .{ @round(center[0]), @round(center[1]), @round(center[2]) };
    }

    fn shiftSolid(a: A, solid: PolySolid, delta: V) error{OutOfMemory}!PolySolid {
        const verts = try a.alloc(V, solid.verts.len);
        for (solid.verts, verts) |p, *q| q.* = v.add(p, delta);
        var out = solid;
        out.verts = verts;
        if (out.rounded) |*frame| frame.origin = v.add(frame.origin, delta);
        return out;
    }

    fn solidsOf(self: *Cutting, cutters: []const Cutter) error{OutOfMemory}![]const PolySolid {
        const solids = try self.a.alloc(PolySolid, cutters.len);
        for (cutters, solids) |cutter, *solid| solid.* = cutter.solid;
        return solids;
    }

    /// All cuts at once. If that fails, halve the list until only the openings
    /// that cannot be cut are left out. Null when nothing is cut.
    fn cutAll(self: *Cutting, solid: PolySolid, cutters: []const Cutter) error{OutOfMemory}!?PolySolid {
        const orig_vol6 = planar.volume6(solid);
        const rest: ?PolySolid = blk: {
            const candidate = (planar.subtract(self.a, self.budget, solid, try self.solidsOf(cutters)) catch |err| break :blk err) orelse break :blk null;
            // Regularized subtraction cannot add macroscopic material to the host solid.
            if (orig_vol6 > 0 and candidate.tris.len > 0) {
                const next_vol6 = planar.volume6(candidate);
                if (!std.math.isFinite(next_vol6) or next_vol6 > orig_vol6 + @max(orig_vol6 * 1e-5, 6e-6)) {
                    break :blk error.BooleanOperationFailed;
                }
            }
            break :blk candidate;
        } catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (cutters.len == 1 or err == error.GeometryTooLarge) {
                self.skip(if (err == error.GeometryTooLarge) .resource_limit else .boolean_operation_failed, cutters[0].opening);
                return null;
            }
            const half = cutters.len / 2;
            const first = try self.cutAll(solid, cutters[0..half]);
            return try self.cutAll(first orelse solid, cutters[half..]) orelse first;
        };
        if (rest != null) for (cutters) |cutter| {
            self.faceted = self.faceted or cutter.faceted;
        };
        return rest;
    }
};

const testing = std.testing;
const Model = @import("boolean_model.zig").Model;

test "boxed half spaces require a valid enclosure covering the operand" {
    var model = try Model.init(testing.allocator);
    defer model.text.deinit();
    const cube = try model.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
    const level = try model.plane(.{ 0, 0, 0.6 }, .{ 0, 0, 1 });
    const enclosure = try model.add("IFCBOUNDINGBOX(#{d},3.,3.,3.)", .{try model.point(.{ -1, -1, -1 })});
    const half = try model.add("IFCBOXEDHALFSPACE(#{d},.F.,#{d})", .{ level, enclosure });
    _ = try model.expect(try model.wall(try model.boolean(.subtract, cube, half), &.{}), 0.6);
    const corner = try model.point(.{ 0, 0, 0 });
    for ([_]u64{
        try model.add("IFCBOUNDINGBOX(#{d},0.5,1.,1.)", .{corner}),
        try model.add("IFCBOUNDINGBOX(#{d},1.,1.,0.)", .{corner}),
        corner,
    }) |invalid| {
        const bounded = try model.add("IFCBOXEDHALFSPACE(#{d},.F.,#{d})", .{ level, invalid });
        const wall = try model.wall(try model.boolean(.subtract, cube, bounded), &.{});
        try testing.expectError(error.IncompleteGeometry, model.prepare(wall, .strict));
    }
}

test "inward faceted shells remove volume" {
    var model = try Model.init(testing.allocator);
    defer model.text.deinit();
    const outer = try model.brep(.{ 0, 0, 0 }, .{ 1, 1, 1 });
    var inward = Model.box_faces;
    for (&inward) |*face| std.mem.reverse(u8, face);
    const inner = try model.brepOf(.{ 0.25, 0.25, 0.25 }, .{ 0.75, 0.75, 0.75 }, &inward);
    // Model.brepOf writes the closed shell directly before its B-rep.
    const hollow = try model.add("IFCFACETEDBREPWITHVOIDS(#{d},(#{d}))", .{ outer - 1, inner - 1 });
    _ = try model.expect(try model.wall(hollow, &.{}), 0.875);
}

test "separate slots can open on all four edges alongside closed holes" {
    var model = try Model.init(testing.allocator);
    defer model.text.deinit();
    var item = try model.box(.{ 0, 0, 0 }, .{ 10, 10, 1 });
    // Deliberately visit one side out of order.
    for ([_][2]V{
        .{ .{ 6, -1, -1 }, .{ 7, 1, 2 } },
        .{ .{ 2, -1, -1 }, .{ 3, 1, 2 } },
        .{ .{ -1, 5, -1 }, .{ 1, 6, 2 } },
        .{ .{ 4, 9, -1 }, .{ 5, 11, 2 } },
        .{ .{ 9, 2, -1 }, .{ 11, 3, 2 } },
        .{ .{ 4, 4, -1 }, .{ 5, 5, 2 } },
    }) |cut| item = try model.boolean(.subtract, item, try model.box(cut[0], cut[1]));
    const result = try model.expect(try model.wall(item, &.{}), 94);
    try testing.expectEqual(12 + 16 * 5 + 20, result.triangles);
}

test "perforated walls retain all through openings within the item budget" {
    for ([_][2]usize{ .{ 50, 40 }, .{ 100, 40 }, .{ 4000, 1 }, .{ 1, 4000 } }) |grid| {
        const columns, const rows = grid;
        var model = try Model.init(testing.allocator);
        defer model.text.deinit();
        const width = 1.5 * @as(f64, @floatFromInt(columns));
        const height = 1.5 * @as(f64, @floatFromInt(rows));
        const wall = try model.wall(try model.box(.{ 0, 0, 0 }, .{ width, 0.25, height }), &.{});
        for (0..rows) |row| for (0..columns) |col| {
            const x = 1.5 * @as(f64, @floatFromInt(col)) + 0.25;
            const z = 1.5 * @as(f64, @floatFromInt(row)) + 0.25;
            try model.open(wall, try model.box(.{ x, -0.125, z }, .{ x + 1, 0.375, z + 1 }));
        };
        const count = columns * rows;
        const result = try model.expect(wall, 0.3125 * @as(f64, @floatFromInt(count)));
        try testing.expectEqual(12 + 20 * count, result.triangles);
    }
}

test "a placed operand still tells which numbers were rounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Its outline has a seam, so that its faces are made anew.
    var shape = try extrude(a, &.{ .{ 1, 2, 3 }, .{ 4, 2, 3 }, .{ 7, 2, 3 }, .{ 7, 7, 3 }, .{ 4, 7, 3 }, .{ 4, 2, 3 }, .{ 4, 7, 3 }, .{ 1, 7, 3 } }, .{ 0, 0, 1 }, 60);
    shape.rounded = .{ .origin = .{ 1, 2, 30 } };
    // Turned, stretched and moved, and once also mirrored.
    for ([_]f64{ 2, -2 }) |stretch| {
        var budget: Budget = .{ .scratch = testing.allocator, .precision = 1e-6 };
        var tree: Tree = undefined;
        tree.a = a;
        tree.budget = &budget;
        tree.reflected = stretch < 0;
        tree.transform = .{ .m = .{ 0.6, -0.8 * stretch, 0, 300, 0.8, 0.6 * stretch, 0, -40, 0, 0, 1, 7, 0, 0, 0, 1 } };
        tree.sizes = sizesOf(tree.transform);
        const placed = try tree.place(shape, .outlined, false);
        for (placed.noise) |x| try testing.expect(x > 0 and x < 1e-12);
        const frame = placed.rounded.?;
        try testing.expectEqual(8, placed.verts.len);
        for (placed.verts) |p| {
            var nearest = std.math.inf(f64);
            for (shape.verts) |from| {
                var to = frame.origin;
                for (frame.axes, v.sub(from, shape.rounded.?.origin)) |axis, x| to = v.add(to, v.scale(axis, x));
                nearest = @min(nearest, v.distance(p, to));
            }
            try testing.expect(nearest < 1e-12);
        }
        // Only the axes along which something is summed up are rounded.
        const turn = stretch / 2;
        for ([_][4]f64{ .{ 0, turn, 0, 0 }, .{ 0, turn, 0, 2 }, .{ 0, turn, 1, 0 }, .{ 1e-16, turn, 0, 0 } }, 0..) |row, i| {
            tree.transform.m[4..8].* = row;
            tree.sizes = sizesOf(tree.transform);
            try testing.expectEqual(i == 0, (try tree.place(shape, .outlined, false)).noise[1] == 0);
        }
    }
}

test "a faceted brep is an operand, an opening and a host" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const block = try m.box(.{ 0, 0, 0 }, .{ 4, 2, 3 });
    const shell = try m.brep(.{ 0, 0, 0 }, .{ 4, 2, 3 });
    const notch = try m.brep(.{ 1, -1, 1 }, .{ 2, 3, 2 });
    const post = try m.box(.{ 3, 0.5, -1 }, .{ 3.5, 1, 4 });
    const parts = [_]struct { u32, []const u32, f64 }{
        .{ try m.boolean(.subtract, block, notch), &.{}, 24 - 2 },
        .{ try m.boolean(.subtract, shell, post), &.{}, 24 - 0.75 },
        .{ try m.boolean(.intersect, shell, notch), &.{}, 2 },
        .{ try m.boolean(.join, shell, notch), &.{}, 24 + 2 },
        .{ block, &.{notch}, 24 - 2 },
        .{ shell, &.{post}, 24 - 0.75 },
        .{ shell, &.{ notch, post }, 24 - 2 - 0.75 },
        .{ try m.boolean(.subtract, shell, notch), &.{post}, 24 - 2 - 0.75 },
    };
    for (parts) |part| _ = try m.expect(try m.wall(part[0], part[1]), part[2]);
}

test "chains of hundreds of operations nest on either side" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    // Cuts of one block, each applied to the result of the one before.
    var left = try m.box(.{ 0, 0, 0 }, .{ 150, 1, 1 });
    for (0..150) |i| {
        const x: f64 = @floatFromInt(i);
        left = try m.boolean(.subtract, left, try m.brep(.{ x + 0.25, -1, 0.5 }, .{ x + 0.75, 2, 2 }));
        left = try m.boolean(.subtract, left, try m.halfSpace(.{ 149.7 - x / 1000, 0, 0 }, .{ 1, 0, 0 }));
    }
    // The last half-space leaves x < 149.551. The last notch starts at 149.25.
    _ = try m.expect(try m.wall(left, &.{}), 149.551 - 149 * 0.25 - 0.301 * 0.5);
    // A - (B - (C - ...)) with ever smaller boxes leaves every other shell.
    var right = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
    for (2..202) |i| right = try m.boolean(.subtract, try m.box(.{ 0, 0, 0 }, .{ @floatFromInt(i), 1, 1 }), right);
    _ = try m.expect(try m.wall(right, &.{}), 101);
}

test "cyclic and endlessly shared trees end with a report" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const block = try m.box(.{ 0, 0, 0 }, .{ 1, 1, 1 });
    const cycle = m.next;
    _ = try m.add("IFCBOOLEANRESULT(.DIFFERENCE.,#{d},#{d})", .{ cycle + 1, block });
    _ = try m.add("IFCBOOLEANRESULT(.UNION.,#{d},#{d})", .{ block, cycle });
    const looped = try m.prepare(try m.wall(cycle, &.{}), .best_effort);
    try testing.expectEqual(geom.diagnostic.Detail.cycle, looped.detail.?);
    // Forty doublings of one block.
    var shared = block;
    for (0..40) |_| shared = try m.boolean(.join, shared, shared);
    const doubled = try m.wall(shared, &.{});
    const stopped = try m.prepare(doubled, .best_effort);
    try testing.expectEqual(0, stopped.triangles);
    try testing.expect(stopped.detail.? == .depth_limit or stopped.detail.? == .resource_limit);
    try testing.expectError(error.IncompleteGeometry, m.prepare(doubled, .strict));
}

test "flush, grazing and slightly misaligned openings cut through" {
    // How far the opening passes the faces of the wall on either side, or
    // falls short of them.
    for ([_]f64{ 0, 1e-12, 1e-9, 3e-8, 1e-7, -1e-12, -1e-9, -3e-8, -1e-7, 1e-6, 1e-5, 1e-3 }) |over| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        const lo: V = .{ 1, 0 - over, 1 };
        const hi: V = .{ 2, 0.2 + over, 2 };
        const beside: [2]V = .{ .{ 2 + over, -over, 1 }, .{ 2.5, 0.2 + over, 2 - over } };
        const door: [2]V = .{ .{ 3, -over, 0 - over }, .{ 3.5, 0.2 + over, 2 } };
        for ([_]bool{ false, true }) |faceted| {
            const host = if (faceted) try m.brep(@splat(0), .{ 4, 0.2, 3 }) else try m.box(@splat(0), .{ 4, 0.2, 3 });
            const openings = [_]u32{
                if (faceted) try m.brep(lo, hi) else try m.box(lo, hi),
                try m.brep(beside[0], beside[1]),
                try m.box(door[0], door[1]),
            };
            const result = try m.expect(try m.wall(host, &openings), 2.4 - 0.2 - (0.5 - over) * (1 - over) * 0.2 - 0.2);
            if (@abs(over) < 2e-7) try testing.expectEqual(48, result.triangles);
        }
    }
}

test "strips thinner than a tenth of a millimetre survive between openings" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const strip = 61e-6;
    const host = try m.box(@splat(0), .{ 4, 0.2, 3 });
    const openings = [_]u32{ try m.brep(.{ 1, -1, 1 }, .{ 2, 1, 2 }), try m.box(.{ 2 + strip, -1, 1 }, .{ 3, 1, 2 }) };
    const result = try m.prepare(try m.wall(host, &openings), .strict);
    try testing.expectApproxEqAbs(@as(f64, 2.4 - 0.4 + strip * 0.2), result.volume, 2e-6);
}

test "half-spaces trim a filleted beam across, along and beside its fillets" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const profile = try m.add("IFCISHAPEPROFILEDEF(.AREA.,$,$,0.18,0.171,0.006,0.0095,0.015,$,$)", .{});
    const beam = try m.add("IFCEXTRUDEDAREASOLID(#{d},$,#1,4.)", .{profile});
    const whole = (try m.prepare(try m.wall(beam, &.{}), .strict)).volume;
    // Through the axis at half length, so that half of it stays.
    for ([_]V{ .{ 0, 0, 1 }, .{ 0.3, 0.2, 1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 0.6, 0.8, 0 } }) |normal| {
        const cut = try m.boolean(.subtract, beam, try m.halfSpace(.{ 0, 0, 2 }, normal));
        _ = try m.expect(try m.wall(cut, &.{}), whole / 2);
    }
    // Along the inner face of a flange, where the fillets end tangentially,
    // and along the face of the web, where they start.
    const tips = try m.boolean(.subtract, beam, try m.halfSpace(.{ 0, -0.0855 + 0.0095, 0 }, .{ 0, 1, 0 }));
    _ = try m.expect(try m.wall(tips, &.{}), 0.18 * 0.0095 * 4);
    const side = try m.boolean(.subtract, beam, try m.halfSpace(.{ -0.003 - 0.015, 0, 0 }, .{ 1, 0, 0 }));
    _ = try m.expect(try m.wall(side, &.{}), 2 * 0.072 * 0.0095 * 4);
}

test "a mitre that follows the section of a filleted beam" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const profile = try m.add("IFCISHAPEPROFILEDEF(.AREA.,$,$,0.2,0.19,0.0065,0.01,0.018,$,$)", .{});
    const beam = try m.add("IFCEXTRUDEDAREASOLID(#{d},$,#1,4.)", .{profile});
    const whole = (try m.prepare(try m.wall(beam, &.{}), .strict)).volume;
    // The boundary runs along the faces of the beam and cuts the corners of
    // its fillets.
    const quarter = [_][2]f64{ .{ 0.1, 0.095 }, .{ 0.1, 0.085 }, .{ 0.02125, 0.085 }, .{ 0.00325, 0.067 } };
    var ids: [17]u32 = undefined;
    for (ids[0..16], 0..) |*id, i| {
        const p = quarter[if (i / 4 % 2 == 0) i % 4 else 3 - i % 4];
        id.* = try m.add("IFCCARTESIANPOINT(({d:.6},{d:.6}))", .{ if (i < 8) p[0] else -p[0], if (i / 4 % 3 == 0) p[1] else -p[1] });
    }
    ids[16] = ids[0];
    const boundary = try m.polyline(&ids);
    for ([_]V{ .{ 0, 0, 1 }, .{ 0.3, 0.2, 1 }, .{ 0, 1, 1 }, .{ 1, 0, 0.3 }, .{ -0.7, 0.4, 0.5 } }) |normal| {
        const end = try m.add("IFCPOLYGONALBOUNDEDHALFSPACE(#{d},.F.,#3,#{d})", .{ try m.plane(.{ 0, 0, 2 }, normal), boundary });
        for ([_]Op{ .subtract, .intersect }) |op| _ = try m.expect(try m.wall(try m.boolean(op, beam, end), &.{}), whole / 2);
    }
}

test "walls and slabs with many openings keep only the triangles they need" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    for ([_]V{ .{ 60, 0.3, 9 }, .{ 9, 60, 0.3 } }) |size| for ([_]bool{ false, true }) |recess| {
        var openings: [48]u32 = undefined;
        // The openings pass through the smallest dimension, or stop half way.
        const thin: usize = if (size[1] < 1) 1 else 2;
        const long: usize = if (thin == 1) 0 else 1;
        const rest = 3 - thin - long;
        for (&openings, 0..) |*opening, i| {
            var lo: V = undefined;
            var hi: V = undefined;
            lo[long] = @as(f64, @floatFromInt(i % 16)) * 3.7 + 0.31;
            hi[long] = lo[long] + 1.3;
            lo[rest] = @as(f64, @floatFromInt(i / 16)) * 2.9 + 0.17;
            hi[rest] = lo[rest] + 2.1;
            lo[thin] = if (recess) 0.15 else -0.1;
            hi[thin] = 0.4;
            opening.* = if (i % 3 == 0) try m.box(lo, hi) else try m.brep(lo, hi);
        }
        const removed: f64 = 48 * 1.3 * 2.1 * @as(f64, if (recess) 0.15 else 0.3);
        const result = try m.expect(try m.wall(try m.box(@splat(0), size), &openings), size[0] * size[1] * size[2] - removed);
        // A face with n rectangular holes takes 6n + 2 triangles, and the sides
        // of a hole take 8. A recess has two more at its end.
        const n = openings.len;
        try testing.expect(result.triangles <= if (recess) 6 * n + 2 + 10 + 10 * n else 2 * (6 * n + 2) + 8 + 8 * n);
    };
}

test "a boundary may use trimmed lines, while arcs in the wrong unit are reported" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const block = try m.box(.{ -2, -2, 0 }, .{ 2, 2, 3 });
    const surface = try m.add("IFCPLANE(#{d})", .{try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ 0, 0, 2 })})});
    // A square of 2 by 2 from trimmed lines, one of them running backwards.
    var segments: [4]u32 = undefined;
    const corners = [_][2]f64{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    for (&segments, 0..) |*segment, i| {
        const from = corners[if (i == 2) 3 else i];
        const to = corners[if (i == 2) 2 else (i + 1) % 4];
        const origin = try m.add("IFCCARTESIANPOINT(({d:.6},{d:.6}))", .{ from[0], from[1] });
        const direction = try m.add("IFCDIRECTION(({d:.6},{d:.6}))", .{ (to[0] - from[0]) / 2, (to[1] - from[1]) / 2 });
        const line = try m.add("IFCLINE(#{d},#{d})", .{ origin, try m.add("IFCVECTOR(#{d},1.)", .{direction}) });
        const trimmed = try m.add("IFCTRIMMEDCURVE(#{d},(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(2.)),.T.,.PARAMETER.)", .{line});
        segment.* = try m.add("IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,{s},#{d})", .{ if (i == 2) ".F." else ".T.", trimmed });
    }
    const boundary = try m.add("IFCCOMPOSITECURVE((#{d},#{d},#{d},#{d}),.F.)", .{ segments[0], segments[1], segments[2], segments[3] });
    const square = try m.add("IFCPOLYGONALBOUNDEDHALFSPACE(#{d},.F.,#3,#{d})", .{ surface, boundary });
    _ = try m.expect(try m.wall(try m.boolean(.subtract, block, square), &.{}), 48 - 4);

    // A ring segment whose radii are in feet, so that its arcs are far from
    // the lines that should join them.
    const centre = try m.add("IFCAXIS2PLACEMENT2D(#{d},$)", .{try m.add("IFCCARTESIANPOINT((-5.,0.))", .{})});
    var pieces: [4]u32 = undefined;
    for ([_]f64{ 5.5, 5 }, [_]usize{ 0, 2 }) |radius, i| {
        const circle = try m.add("IFCCIRCLE(#{d},{d:.9})", .{ centre, radius / 0.3048 });
        const arc = try m.add("IFCTRIMMEDCURVE(#{d},(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(0.1)),.T.,.PARAMETER.)", .{circle});
        pieces[i] = try m.add("IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,{s},#{d})", .{ if (i == 0) ".T." else ".F.", arc });
        const angle: f64 = if (i == 0) 0.1 else 0;
        const from = try m.add("IFCCARTESIANPOINT(({d:.15},{d:.15}))", .{ radius * @cos(angle) - 5, radius * @sin(angle) });
        const to = try m.add("IFCCARTESIANPOINT(({d:.15},{d:.15}))", .{ (10.5 - radius) * @cos(angle) - 5, (10.5 - radius) * @sin(angle) });
        pieces[i + 1] = try m.add("IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#{d})", .{try m.polyline(&.{ from, to })});
    }
    const ring = try m.add("IFCCOMPOSITECURVE((#{d},#{d},#{d},#{d}),.F.)", .{ pieces[0], pieces[1], pieces[2], pieces[3] });
    const wrong = try m.add("IFCPOLYGONALBOUNDEDHALFSPACE(#{d},.F.,#3,#{d})", .{ surface, ring });
    const part = try m.wall(try m.boolean(.subtract, block, wrong), &.{});
    const result = try m.prepare(part, .best_effort);
    try testing.expectEqual(geom.diagnostic.Outcome.partial, result.outcome);
    try testing.expectEqual(geom.diagnostic.Detail.invalid_composite_closure, result.detail.?);
    try testing.expectApproxEqRel(@as(f64, 48), result.volume, 0.01);
    try testing.expectError(error.IncompleteGeometry, m.prepare(part, .strict));
}

test "outlines that cross themselves are refused, while seams and spikes are harmless" {
    const bowtie = [_][2]f64{ .{ -1, -1 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 } };
    const star = [_][2]f64{ .{ 0, 2 }, .{ 1.2, -1.6 }, .{ -1.9, 0.6 }, .{ 1.9, 0.6 }, .{ -1.2, -1.6 } };
    const spike = [_][2]f64{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ 1, 3 }, .{ 1, 1 }, .{ -1, 1 } };
    // A square with a square hole, joined by a seam walked both ways.
    const seam = [_][2]f64{ .{ -2, -2 }, .{ 2, -2 }, .{ 2, 2 }, .{ -2, 2 }, .{ -2, -2 }, .{ -1, -1 }, .{ -1, 1 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, -1 } };
    const Case = struct { outline: []const [2]f64, removed: ?f64 };
    for ([_]Case{
        .{ .outline = &bowtie, .removed = null },
        .{ .outline = &star, .removed = null },
        .{ .outline = &spike, .removed = 4 },
        .{ .outline = &seam, .removed = 12 },
    }) |case| {
        var m = try Model.init(testing.allocator);
        defer m.text.deinit();
        var ids: [16]u32 = undefined;
        for (case.outline, ids[0..case.outline.len]) |p, *id| id.* = try m.add("IFCCARTESIANPOINT(({d:.6},{d:.6}))", .{ p[0], p[1] });
        ids[case.outline.len] = ids[0];
        const profile = try m.add("IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#{d})", .{try m.polyline(ids[0 .. case.outline.len + 1])});
        const cutter = try m.add("IFCEXTRUDEDAREASOLID(#{d},$,#1,1.)", .{profile});
        const block = try m.box(.{ -5, -5, 0 }, .{ 5, 5, 2 });
        const cut = try m.wall(try m.boolean(.subtract, block, cutter), &.{});
        const pierced = try m.wall(block, &.{cutter});
        for ([_]u32{ cut, pierced }) |wall| {
            if (case.removed) |volume| {
                _ = try m.expect(wall, 200 - volume);
                continue;
            }
            try testing.expectError(error.IncompleteGeometry, m.prepare(wall, .strict));
            const result = try m.prepare(wall, .best_effort);
            try testing.expectEqual(if (wall == cut) geom.diagnostic.Detail.unsupported_operand else .unsupported_opening, result.detail.?);
            try testing.expectApproxEqAbs(@as(f64, if (wall == cut) 0 else 200), result.volume, 1e-3);
        }
    }
}

test "a solid minus itself is evaluated and empty" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const block = try m.box(.{ 0, 0, 0 }, .{ 4, 2, 3 });
    const result = try m.prepare(try m.wall(try m.boolean(.subtract, block, try m.brep(.{ 0, 0, 0 }, .{ 4, 2, 3 })), &.{}), .strict);
    try testing.expectEqual(0, result.triangles);
    try testing.expectEqual(null, result.detail);
}

test "tessellated cutters are rejected only when their entire placed point list misses" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const points = try m.add("IFCCARTESIANPOINTLIST3D(((20.,0.,0.),(21.,0.,0.),(20.,1.,0.),(20.,0.,1.)))", .{});
    const pit = try m.add("IFCTRIANGULATEDFACESET(#{d},$,.T.,((1,3,2),(1,2,4),(2,3,4),(3,1,4)),$)", .{points});
    var file = try m.parse();
    defer file.deinit();
    var budget: Budget = .{ .scratch = testing.allocator, .work = 4 };
    var cutting: Cutting = .{ .a = testing.allocator, .budget = &budget, .index = undefined, .file = &file, .host = 0, .placement = .identity(), .issues = null, .quality = null, .progress = null };
    const host: planar.Box = .{ .lo = @splat(0), .hi = @splat(1) };
    try testing.expect(try cutting.misses(host, file.byId(pit).?, .identity()));
    try testing.expectEqual(0, budget.work);
    var placed = Mat4.identity();
    placed.m[3] = -20;
    budget.work = 4;
    try testing.expect(!try cutting.misses(host, file.byId(pit).?, placed));
}

test "openings that cannot be cut leave the others in place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outline = [_]V{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 4, 1, 0 }, .{ 0, 1, 0 } };
    const body = try extrude(a, &outline, .{ 0, 0, 1 }, 1);
    var cutters: [3]Cutting.Cutter = undefined;
    for (&cutters, 0..) |*cutter, i| {
        var hole = outline;
        for (&hole) |*p| p.* = .{ @as(f64, @floatFromInt(i)) + 0.25 + p[0] / 8, p[1], -1 };
        cutter.* = .{ .solid = try extrude(a, &hole, .{ 0, 0, 1 }, 3), .opening = 10 + i };
    }
    // A face is missing, so the evaluation cannot close the result.
    cutters[1].solid.tris = cutters[1].solid.tris[2..];
    var issues: Issues = .{};
    var budget: Budget = .{ .scratch = testing.allocator };
    var cutting: Cutting = .{ .a = a, .budget = &budget, .index = undefined, .file = undefined, .host = 0, .placement = .identity(), .issues = &issues, .quality = null, .progress = null };
    try testing.expectApproxEqAbs(@as(f64, 3), solidVolume((try cutting.cutAll(body, &cutters)).?), 1e-6);
    try testing.expect(issues.has(.opening_fallback) and issues.cause_ids[0] == 11);
    // Without any work left the part stays whole.
    issues = .{};
    budget.work = 10;
    try testing.expectEqual(null, try cutting.cutAll(body, cutters[0..1]));
    try testing.expectEqual(geom.diagnostic.Detail.resource_limit, issues.cause_details[0]);
}

fn solidVolume(s: PolySolid) f64 {
    var sum: f64 = 0;
    for (s.tris) |t| sum += v.dot(s.verts[t[0]], v.cross(s.verts[t[1]], s.verts[t[2]]));
    return sum / 6;
}

test "allocation failures in trees and openings are returned" {
    var m = try Model.init(testing.allocator);
    defer m.text.deinit();
    const tree = try m.boolean(.subtract, try m.box(.{ 0, 0, 0 }, .{ 4, 2, 3 }), try m.brep(.{ 1, -1, 1 }, .{ 2, 3, 2 }));
    const host = try m.wall(tree, &.{try m.brep(.{ 3, -1, 1 }, .{ 3.5, 3, 2 })});
    const source = try std.mem.concat(testing.allocator, u8, &.{ m.text.written(), "ENDSEC;\nEND-ISO-10303-21;\n" });
    defer testing.allocator.free(source);
    var file = try geom.step_parser.parseBytes(testing.allocator, source, "model.ifc");
    defer file.deinit();
    var openings = try geom.openings.buildOpeningsIndex(&file, testing.allocator);
    defer geom.openings.deinitOpeningsIndex(&openings, testing.allocator);
    const Case = struct {
        fn run(a: A, f: *File, index: *const geom.openings.OpeningsIndex, item: Entity, wall: Entity) !void {
            var mesh: ?geom.MeshType = try evaluateBooleanTree(a, index, f, item, .identity(), wall, .identity(), null, null, null);
            defer mesh.?.deinit();
            const result = try subtractOpenings(a, index, f, wall, item, .identity(), &mesh, .identity(), null, null, null);
            try testing.expect(result.cut_any and !result.incomplete);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{ &file, &openings, file.byId(tree).?, file.byId(host).? });
}
