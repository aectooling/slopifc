//! IFC boolean trees and openings as operations on closed polyhedra. All
//! scratch belongs to a per-item arena, and coordinates stay f64 until the
//! finished solid is stored. The arena takes its memory from the allocator of
//! the mesh, because callers' scratch cannot take any back.
const std = @import("std");
// In the browser build the size-optimized module shares the mapper's actual
// types and callbacks through its root. Direct CLI/test builds use the same
// context through their ordinary relative import.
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

pub const PolySolid = geom.taxonomy.Faceted;
pub const Budget = planar.Budget;
pub const Op = planar.Op;
pub const evaluate = planar.evaluate;
const E = error{ OutOfMemory, BooleanOperationFailed, UnsupportedBooleanOperand };

/// Any tree can be written with few entities that refer to shared operands
/// over and over. This bounds the visits, whatever the shape of the tree.
pub const max_nodes = 65_536;
const memory_limit = 64 * 1024 * 1024;

/// A closed operand with its faces turned outward.
pub fn admit(a: A, budget: *Budget, solid: PolySolid) E!PolySolid {
    for (solid.tris) |t| for (t) |id| if (id >= solid.verts.len) return error.UnsupportedBooleanOperand;
    return planar.close(a, budget, solid) catch |err| if (err == error.OutOfMemory or budget.work == 0) err else error.UnsupportedBooleanOperand;
}

/// The volume between two outlines with corresponding points. The caps are
/// fans. Evaluation keeps only their outline, so a concave cap may overlap
/// itself here.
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
    return .{ .verts = verts, .tris = tris.items };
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

/// The part of a half-space that can reach `box`, as a prism.
fn halfSpace(a: A, budget: *Budget, file: *File, item: Entity, box: planar.Box, issues: *Issues, quality: Quality) !PolySolid {
    const surface = try refAt(file, item, 0);
    if (!surface.isType("IFCPLANE")) return error.UnsupportedBooleanOperand;
    const surface_frame = try placement3(file, surface, 0);
    const flag = try enumAt(item, 1);
    const agreement = mapping.sameType(flag, ".T.");
    if (!agreement and !mapping.sameType(flag, ".F.")) return error.InvalidBoolean;
    const origin = axisOrigin(&surface_frame);
    const normal = v.scale(axisZ(&surface_frame), if (agreement) 1 else -1);
    var frame = surface_frame;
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
    var far = reach;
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
    return evaluate(a, budget, &.{prism}, &.{try loft(a, top, base)}, .join);
}

fn isHalfSpace(item: Entity) bool {
    return item.isType("IFCHALFSPACESOLID") or item.isType("IFCPOLYGONALBOUNDEDHALFSPACE");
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
    transform: Mat4,
    reflected: bool,
    issues: *Issues,
    quality: Quality,
    budget: *Budget,
    nodes: *usize,
    /// The entity to blame for a failure.
    culprit: u64 = 0,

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
                try stack.append(a, .{ .id = item.id, .op = op, .second = second });
                item = first;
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
        const cutter = halfSpace(tree.a, tree.budget, tree.file, item, first.box, tree.issues, tree.quality) catch |err| {
            try geom.errors_mod.propagateResource(err);
            return if (err == error.InvalidBoolean) error.InvalidBoolean else error.UnsupportedBooleanOperand;
        };
        var second: Value = .{};
        try second.add.append(tree.a, try tree.place(cutter));
        return tree.combine(op, first, second);
    }

    fn leaf(tree: *Tree, item: Entity) geom.GeomError!Value {
        const solid = tree.source(item) catch |err| {
            try geom.errors_mod.propagateResource(err);
            return error.UnsupportedBooleanOperand;
        };
        var value: Value = .{ .box = .of(solid.verts) };
        try value.add.append(tree.a, try tree.place(solid));
        return value;
    }

    fn place(tree: *Tree, solid: PolySolid) E!PolySolid {
        const verts = try tree.a.alloc(V, solid.verts.len);
        for (solid.verts, verts) |p, *q| q.* = tree.transform.transformPoint(p);
        const tris = try tree.a.dupe(Tri, solid.tris);
        if (tree.reflected) for (tris) |*t| std.mem.swap(u32, &t[0], &t[1]);
        return admit(tree.a, tree.budget, .{ .verts = verts, .tris = tris });
    }

    fn source(tree: *Tree, item: Entity) !PolySolid {
        const a = tree.a;
        const file = tree.file;
        const tapered = mapping.sameType(item.type_name, "IFCEXTRUDEDAREASOLIDTAPERED");
        const kind = geom.primitive.kind(item);
        if (kind != null or tapered) {
            const position = geom.solid_position(file, item, tapered) orelse return error.InvalidBoolean;
            if (kind) |k| {
                const solid = try geom.primitive.build(a, item, k, tree.quality);
                for (@constCast(solid.verts)) |*p| p.* = position.transformPoint(p.*);
                return solid;
            }
            const schema = file.header.schemaName() orelse "";
            if (mapping.sameType(schema, "IFC2X3") or mapping.sameType(schema, "IFC2X3TC1")) return error.UnsupportedBooleanOperand;
            var precision = false;
            return geom.tapered.build(file, a, item, position, false, tree.quality, null, &precision);
        }
        if (item.isType("IFCADVANCEDBREP")) return (try mapping.advanced_brep.collect(file, a, item, .identity(), tree.quality)) orelse error.UnsupportedBooleanOperand;
        if (!geom.is_closed(file, item) or geom.invalid_placement(file, item)) return error.UnsupportedBooleanOperand;
        if (item.isType("IFCFACETEDBREP") and !(try refAt(file, item, 0)).isType("IFCCLOSEDSHELL")) return error.UnsupportedBooleanOperand;
        if (item.isType("IFCEXTRUDEDAREASOLID") and !geom.has_voids(file, item)) {
            const node = (try mapping.mapExtrudedAreaSolidWithQuality(file, a, item, tree.issues, tree.quality)) orelse return error.UnsupportedBooleanOperand;
            return extrude(a, node.extrude.base_loop, node.extrude.dir, node.extrude.depth);
        }
        if (geom.closed_faceted(file, item)) return (try mapping.collectFacetedReported(file, a, item, .identity(), tree.issues)) orelse error.UnsupportedBooleanOperand;
        // `quality` already accounts for the placement.
        const mesh = (try geom.map_item(a, tree.openings, file, a, item, .identity(), null, false, .identity(), null, tree.issues, tree.quality, null)) orelse return error.UnsupportedBooleanOperand;
        return fromMesh(a, mesh);
    }
};

fn fromMesh(a: A, mesh: geom.MeshType) E!PolySolid {
    const verts = try a.alloc(V, mesh.nv);
    for (verts, 0..) |*p, i| p.* = .{ mesh.verts[3 * i], mesh.verts[3 * i + 1], mesh.verts[3 * i + 2] };
    return .{ .verts = verts, .tris = std.mem.bytesAsSlice(Tri, std.mem.sliceAsBytes(mesh.tris)) };
}

fn toMesh(allocator: A, solid: PolySolid) geom.GeomError!geom.MeshType {
    if (solid.tris.len == 0) return geom.MeshType.empty(allocator);
    return (try geom.build_mesh(allocator, solid, null)) orelse error.BooleanOperationFailed;
}

/// Evaluates a boolean item into one closed mesh, which is empty when nothing
/// remains. `transform` places the item in the frame of the mesh.
pub noinline fn evaluateBooleanTree(mesh_alloc: A, openings: *const geom.openings.OpeningsIndex, file: *File, item: Entity, transform: Mat4, placement: Mat4, issues: ?*Issues, quality: Quality) geom.GeomError!geom.MeshType {
    @branchHint(.cold);
    var limit = geom.limit.LimitedAllocator.init(mesh_alloc, memory_limit);
    var arena = std.heap.ArenaAllocator.init(limit.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const local_quality = geom.transform_quality(quality, placement, transform, issues) catch |err| {
        try geom.errors_mod.propagateResource(err);
        return error.IncompleteGeometry;
    };
    var unreported: Issues = .{};
    var budget: Budget = .{ .scratch = limit.allocator() };
    var nodes: usize = max_nodes;
    var tree: Tree = .{
        .a = a,
        .file = file,
        .openings = openings,
        .transform = transform,
        .reflected = (geom.affine(transform) orelse return error.IncompleteGeometry).reflected,
        .issues = issues orelse &unreported,
        .quality = local_quality,
        .budget = &budget,
        .nodes = &nodes,
    };
    const solid = solve: {
        const value = tree.operand(item) catch |err| break :solve err;
        tree.culprit = item.id;
        break :solve evaluate(a, &budget, value.add.items, value.cut.items, .subtract);
    } catch |err| {
        const detail: geom.diagnostic.Detail = switch (err) {
            error.UnsupportedBooleanOperand => .unsupported_operand,
            error.UnsupportedBooleanOperator => .unsupported_operator,
            error.BooleanDepthExceeded => .depth_limit,
            error.BooleanCycle => .cycle,
            error.InvalidBoolean => .invalid_attribute,
            error.BooleanOperationFailed => if (budget.work == 0) .resource_limit else .boolean_operation_failed,
            error.OutOfMemory => if (limit.last_failure_was_limit) return geom.issue(issues, error.BooleanOperationFailed, .resource_limit, tree.culprit) else return err,
            else => return err,
        };
        return geom.issue(issues, err, detail, tree.culprit);
    };
    if (issues == null and unreported.incomplete()) return error.IncompleteGeometry;
    return toMesh(mesh_alloc, solid);
}

/// Subtracts one sweep from a closed mesh.
pub fn subtractSweep(mesh_alloc: A, a: A, mesh: geom.MeshType, base: []const V, dir: V, depth: f64) geom.GeomError!geom.MeshType {
    var budget: Budget = .{ .scratch = mesh_alloc };
    const body = try admit(a, &budget, try fromMesh(a, mesh));
    return toMesh(mesh_alloc, try evaluate(a, &budget, &.{body}, &.{try admit(a, &budget, try extrude(a, base, dir, depth))}, .subtract));
}

pub const Subtraction = struct {
    cut_any: bool = false,
    /// Some opening was reported instead of cut.
    incomplete: bool = false,
};

/// Subtracts all openings of `host` from one of its finished items. The mesh
/// is replaced only by a complete result, and any other solid may be a cutter.
/// `report_misses` includes sweeps among the host's own openings that miss it.
pub noinline fn subtractOpenings(mesh_alloc: A, openings: *const geom.openings.OpeningsIndex, file: *File, host: Entity, mesh: *geom.MeshType, placement: Mat4, report_misses: bool, issues: ?*Issues, quality: Quality) geom.GeomError!Subtraction {
    @branchHint(.cold);
    var limit = geom.limit.LimitedAllocator.init(mesh_alloc, memory_limit);
    var arena = std.heap.ArenaAllocator.init(limit.allocator());
    defer arena.deinit();
    var cutting: Cutting = .{ .a = arena.allocator(), .issues = issues, .report_misses = report_misses, .budget = .{ .scratch = limit.allocator() } };
    const solid = cutting.run(openings, file, host, mesh.*, placement, quality) catch |err| {
        if (err != error.OutOfMemory or !limit.last_failure_was_limit) return err;
        cutting.skip(.resource_limit, geom.openings.firstOpeningId(openings, host.id));
        return .{ .incomplete = true };
    };
    const result = solid orelse return .{ .incomplete = cutting.incomplete };
    const cut = try toMesh(mesh_alloc, result);
    mesh.deinit();
    mesh.* = cut;
    return .{ .cut_any = true, .incomplete = cutting.incomplete };
}

const Cutting = struct {
    a: A,
    issues: ?*Issues,
    report_misses: bool,
    budget: Budget,
    incomplete: bool = false,

    const Cutter = struct { solid: PolySolid, opening: u64 };

    fn skip(self: *Cutting, detail: geom.diagnostic.Detail, id: u64) void {
        geom.diagnostic.noteDetail(self.issues, .opening_fallback, detail, id);
        self.incomplete = true;
    }

    fn run(self: *Cutting, index: *const geom.openings.OpeningsIndex, file: *File, host: Entity, mesh: geom.MeshType, placement: Mat4, quality: Quality) geom.GeomError!?PolySolid {
        const a = self.a;
        var openings: std.ArrayList(Entity) = .empty;
        const direct = try geom.openings.openingsForHostIndexed(a, index, host.id, &openings);
        if (openings.items.len == 0) {
            self.skip(.unsupported_opening, geom.openings.firstOpeningId(index, host.id));
            return null;
        }
        const body = admit(a, &self.budget, try fromMesh(a, mesh)) catch |err| {
            if (err == error.OutOfMemory) return err;
            self.skip(.unsupported_opening, openings.items[0].id);
            return null;
        };
        const box = planar.Box.of(body.verts);
        const to_host = placement.invertOrthonormal();
        var cutters: std.ArrayList(Cutter) = .empty;
        var nodes: usize = max_nodes;
        for (openings.items, 0..) |opening, i| {
            var observed: Issues = .{};
            const position = mapping.productPlacementReported(file, opening, &observed);
            const items = try mapping.openingItems(file, a, opening, &observed);
            // An opening shared with other parts may miss this one. Only its
            // bounds need to be trustworthy then.
            var reaches = false;
            var swept = true;
            var failure: ?u64 = null;
            const first = cutters.items.len;
            for (items) |item| {
                swept = swept and item.item.isType("IFCEXTRUDEDAREASOLID");
                const transform = Mat4.mul(to_host, Mat4.mul(position, item.transform));
                const frame = geom.affine(transform) orelse {
                    observed.addDetail(.opening_fallback, .invalid_placement, opening.id);
                    continue;
                };
                const local_quality = geom.transform_quality(quality, placement, transform, null) catch |err| {
                    try geom.errors_mod.propagateResource(err);
                    observed.addDetail(.opening_fallback, .invalid_placement, opening.id);
                    continue;
                };
                var tree: Tree = .{ .a = a, .file = file, .openings = index, .transform = transform, .reflected = frame.reflected, .issues = &observed, .quality = local_quality, .budget = &self.budget, .nodes = &nodes };
                const solids = solve: {
                    const value = tree.operand(item.item) catch |err| break :solve err;
                    break :solve tree.solids(value);
                } catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (failure == null) failure = item.item.id;
                    // The bounds of a shell with gaps still tell where it is.
                    const bounds = tree.source(item.item) catch |reason| {
                        try geom.errors_mod.propagateResource(reason);
                        reaches = true;
                        continue;
                    };
                    var far: planar.Box = .{};
                    for (bounds.verts) |p| far.add(transform.transformPoint(p));
                    if (box.overlaps(far, 0)) reaches = true;
                    continue;
                };
                for (solids) |solid| if (solid.tris.len > 0 and box.overlaps(.of(solid.verts), 0)) {
                    reaches = true;
                    try cutters.append(a, .{ .solid = solid, .opening = opening.id });
                };
            }
            if (failure != null and reaches) observed.addDetail(.opening_fallback, .unsupported_opening, failure.?);
            if (!reaches and observed.bits == 0) {
                if (i < direct and (self.report_misses or !swept)) self.skip(.opening_no_intersection, opening.id);
                continue;
            }
            if (!reaches and i >= direct) continue;
            if (observed.incomplete()) {
                if (!observed.has(.opening_fallback)) observed.addDetail(.opening_fallback, .unsupported_opening, opening.id);
                if (self.issues) |issues| issues.merge(observed);
                self.incomplete = true;
            }
            if (observed.has(.invalid_placement)) cutters.items.len = first;
        }
        if (cutters.items.len == 0) return null;
        return try self.cutAll(body, cutters.items);
    }

    /// All cuts at once. If that fails, halve the list until only the openings
    /// that cannot be cut are left out.
    fn cutAll(self: *Cutting, body: PolySolid, cutters: []const Cutter) error{OutOfMemory}!PolySolid {
        const solids = try self.a.alloc(PolySolid, cutters.len);
        for (cutters, solids) |cutter, *solid| solid.* = cutter.solid;
        return evaluate(self.a, &self.budget, &.{body}, solids, .subtract) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (cutters.len == 1 or self.budget.work == 0) {
                self.skip(if (self.budget.work == 0) .resource_limit else .boolean_operation_failed, cutters[0].opening);
                return body;
            }
            const half = cutters.len / 2;
            return self.cutAll(try self.cutAll(body, cutters[0..half]), cutters[half..]);
        };
    }
};

const testing = std.testing;

/// Writes a small model whose parts are products over generated solids.
const Model = struct {
    text: std.Io.Writer.Allocating,
    next: u32 = 100,

    const header = "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('t','2026',('a'),('a'),'a','a','');\n" ++
        "FILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCDIRECTION((0.,0.,1.));\n#2=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
        "#3=IFCAXIS2PLACEMENT3D(#2,$,$);\n#4=IFCLOCALPLACEMENT($,#3);\n";

    fn init(a: A) !Model {
        var model: Model = .{ .text = .init(a) };
        try model.text.writer.writeAll(header);
        return model;
    }

    fn add(m: *Model, comptime format: []const u8, args: anytype) !u32 {
        try m.text.writer.print("#{d}=", .{m.next});
        try m.text.writer.print(format ++ ";\n", args);
        m.next += 1;
        return m.next - 1;
    }

    fn point(m: *Model, p: V) !u32 {
        return m.add("IFCCARTESIANPOINT(({d:.15},{d:.15},{d:.15}))", .{ p[0], p[1], p[2] });
    }

    fn polyline(m: *Model, points: []const u32) !u32 {
        try m.text.writer.print("#{d}=IFCPOLYLINE((", .{m.next});
        for (points, 0..) |id, i| try m.text.writer.print("{s}#{d}", .{ if (i == 0) "" else ",", id });
        try m.text.writer.writeAll("));\n");
        m.next += 1;
        return m.next - 1;
    }

    /// An extrusion along z.
    fn box(m: *Model, lo: V, hi: V) !u32 {
        const at = try m.add("IFCAXIS2PLACEMENT3D(#{d},$,$)", .{try m.point(.{ (lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, lo[2] })});
        const profile = try m.add("IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{d:.15},{d:.15})", .{ hi[0] - lo[0], hi[1] - lo[1] });
        return m.add("IFCEXTRUDEDAREASOLID(#{d},#{d},#1,{d:.15})", .{ profile, at, hi[2] - lo[2] });
    }

    fn brep(m: *Model, lo: V, hi: V) !u32 {
        var corners: [8]u32 = undefined;
        for (&corners, 0..) |*id, i| id.* = try m.point(.{ if (i & 1 == 0) lo[0] else hi[0], if (i & 2 == 0) lo[1] else hi[1], if (i & 4 == 0) lo[2] else hi[2] });
        var faces: [6]u32 = undefined;
        for (&faces, [_][4]u8{ .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 }, .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 }, .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 } }) |*face, q| {
            const loop = try m.add("IFCPOLYLOOP((#{d},#{d},#{d},#{d}))", .{ corners[q[0]], corners[q[1]], corners[q[2]], corners[q[3]] });
            face.* = try m.add("IFCFACE((#{d}))", .{try m.add("IFCFACEOUTERBOUND(#{d},.T.)", .{loop})});
        }
        const shell = try m.add("IFCCLOSEDSHELL((#{d},#{d},#{d},#{d},#{d},#{d}))", .{ faces[0], faces[1], faces[2], faces[3], faces[4], faces[5] });
        return m.add("IFCFACETEDBREP(#{d})", .{shell});
    }

    fn halfSpace(m: *Model, origin: V, normal: V) !u32 {
        return m.add("IFCHALFSPACESOLID(#{d},.F.)", .{try m.plane(origin, normal)});
    }

    fn plane(m: *Model, origin: V, normal: V) !u32 {
        const axis = try m.add("IFCDIRECTION(({d:.15},{d:.15},{d:.15}))", .{ normal[0], normal[1], normal[2] });
        const x = if (normal[0] != 0) v.cross(normal, .{ 0, 1, 1 }) else v.cross(normal, .{ 1, 0, 0 });
        const side = try m.add("IFCDIRECTION(({d:.15},{d:.15},{d:.15}))", .{ x[0], x[1], x[2] });
        const at = try m.add("IFCAXIS2PLACEMENT3D(#{d},#{d},#{d})", .{ try m.point(origin), axis, side });
        return m.add("IFCPLANE(#{d})", .{at});
    }

    fn boolean(m: *Model, op: Op, left: u32, right: u32) !u32 {
        return m.add("IFCBOOLEANRESULT(.{s}.,#{d},#{d})", .{ switch (op) {
            .join => "UNION",
            .intersect => "INTERSECTION",
            .subtract => "DIFFERENCE",
        }, left, right });
    }

    /// A wall over one item, with an opening element per opening item.
    fn wall(m: *Model, item: u32, openings: []const u32) !u32 {
        const host = try m.product("IFCWALL", item);
        for (openings) |opening| {
            const element = try m.product("IFCOPENINGELEMENT", opening);
            _ = try m.add("IFCRELVOIDSELEMENT('r',$,$,$,#{d},#{d})", .{ host, element });
        }
        return host;
    }

    fn product(m: *Model, comptime kind: []const u8, item: u32) !u32 {
        const shape = try m.add("IFCSHAPEREPRESENTATION($,'Body','SolidModel',(#{d}))", .{item});
        const definition = try m.add("IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}))", .{shape});
        return m.add(kind ++ "('p',$,$,$,$,#4,#{d},$,$)", .{definition});
    }

    const Result = struct { volume: f64 = 0, triangles: usize = 0, outcome: geom.diagnostic.Outcome, reason: ?geom.diagnostic.Reason = null, detail: ?geom.diagnostic.Detail = null, sub_id: u64 = 0 };

    /// Prepares one product, strictly unless `mode` says otherwise, and checks
    /// that its mesh is closed.
    fn prepare(m: *Model, id: u32, mode: @FieldType(geom.diagnostic.Report, "mode")) !Result {
        const full = @import("geom.zig");
        const a = testing.allocator;
        const source = try std.mem.concat(a, u8, &.{ m.text.written(), "ENDSEC;\nEND-ISO-10303-21;\n" });
        defer a.free(source);
        var file = try geom.step_parser.parseBytes(a, source, "model.ifc");
        defer file.deinit();
        var context = try full.PreparationContext.init(a, &file);
        defer context.deinit();
        var records: [4]geom.diagnostic.Record = undefined;
        var report: geom.diagnostic.Report = .{ .mode = mode, .records = &records };
        const groups = (try full.walkElementGrouped(&context, &file, a, file.byId(id).?, .{ .diagnostics = &report }, false)) orelse try a.alloc(full.ItemMesh, 0);
        defer {
            for (groups) |*g| g.mesh.deinit();
            a.free(groups);
        }
        var result: Result = .{ .outcome = undefined };
        for (std.enums.values(geom.diagnostic.Outcome)) |outcome| {
            if (report.counts.products[@backingInt(outcome)] == 1) result.outcome = outcome;
        }
        if (report.details().len > 0) {
            const first = report.details()[0];
            result.reason = first.reason;
            result.detail = first.detail;
            result.sub_id = first.sub_id;
        }
        for (groups) |group| {
            try expectClosed(group.mesh);
            result.volume += full.meshSignedVolume6(group.mesh) / 6;
            result.triangles += group.mesh.nt;
        }
        return result;
    }

    fn expect(m: *Model, id: u32, volume: f64) !Result {
        const result = try m.prepare(id, .strict);
        try testing.expectEqual(geom.diagnostic.Outcome.complete, result.outcome);
        try testing.expectApproxEqRel(volume, result.volume, 1e-5);
        return result;
    }
};

fn expectClosed(mesh: geom.MeshType) !void {
    var edges: std.AutoHashMapUnmanaged([2][3]u32, i32) = .empty;
    defer edges.deinit(testing.allocator);
    for (0..mesh.nt) |t| for (0..3) |i| {
        var ends: [2][3]u32 = undefined;
        for (&ends, [_]usize{ i, (i + 1) % 3 }) |*end, corner| for (end, 0..) |*x, axis| {
            x.* = @bitCast(mesh.verts[3 * mesh.tris[3 * t + corner] + axis] + 0);
        };
        const forward = std.mem.order(u32, &ends[0], &ends[1]) == .lt;
        if (!forward) std.mem.swap([3]u32, &ends[0], &ends[1]);
        const entry = try edges.getOrPutValue(testing.allocator, ends, 0);
        entry.value_ptr.* += if (forward) 1 else -1;
    };
    var it = edges.valueIterator();
    while (it.next()) |sum| try testing.expectEqual(0, sum.*);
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
    var cutting: Cutting = .{ .a = a, .issues = &issues, .report_misses = false, .budget = .{ .scratch = testing.allocator } };
    var rest = try cutting.cutAll(body, &cutters);
    try testing.expectApproxEqAbs(@as(f64, 3), solidVolume(rest), 1e-6);
    try testing.expect(issues.has(.opening_fallback) and issues.cause_ids[0] == 11);
    // Without any work left the part stays whole.
    issues = .{};
    cutting = .{ .a = a, .issues = &issues, .report_misses = false, .budget = .{ .scratch = testing.allocator, .work = 10 } };
    rest = try cutting.cutAll(body, cutters[0..1]);
    try testing.expectApproxEqAbs(@as(f64, 4), solidVolume(rest), 1e-6);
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
            var mesh = try evaluateBooleanTree(a, index, f, item, .identity(), .identity(), null, null);
            defer mesh.deinit();
            const result = try subtractOpenings(a, index, f, wall, &mesh, .identity(), false, null, null);
            try testing.expect(result.cut_any and !result.incomplete);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{ &file, &openings, file.byId(tree).?, file.byId(host).? });
}
