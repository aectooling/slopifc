//! Rigid occurrence updates in a registered render table. No meshes are
//! prepared during a move. The original table and its f64 placement bases survive
//! publications, so no later edit ever composes onto a rounded move result.
const std = @import("std");
const host = @import("cold_host.zig").edit_cold_dependencies;
const pin = host.pin;
const roles = host.role_index;
const placement = host.compare_placement;
const vec = host.geom.PolyContext.vec;
const Mat4 = host.geom.PolyContext.mapping.Mat4;
const Transform = placement.Transform;
const Frame = host.geom_prepared_geometry.RenderFrame;
const Allocator = std.mem.Allocator;
const Vec = [3]f64;
const end = std.math.maxInt(u32);

pub const Kind = enum(u3) {
    other,
    local,
    axis3,
    axis2,
    point,
    direction,
    aggregate,

    pub fn of(name: []const u8) Kind {
        if (std.mem.eql(u8, name, "IFCLOCALPLACEMENT")) return .local;
        if (std.mem.eql(u8, name, "IFCAXIS2PLACEMENT3D")) return .axis3;
        if (std.mem.eql(u8, name, "IFCAXIS2PLACEMENT2D")) return .axis2;
        if (std.mem.eql(u8, name, "IFCCARTESIANPOINT")) return .point;
        if (std.mem.eql(u8, name, "IFCDIRECTION")) return .direction;
        if (std.mem.eql(u8, name, "IFCRELAGGREGATES")) return .aggregate;
        return .other;
    }

    pub fn seed(self: Kind) bool {
        return self != .other and self != .aggregate;
    }
};

/// Instance order, including repeated and non-contiguous occurrences.
pub const Instances = struct {
    products: []const u64,
    matrices: []const [16]f32,
    precision: []const MeshPrecision.Summary,
};

/// Geometry-local certificate computed once, while the full table is still
/// available. Sorting by X bounds the candidate search on ordinary meshes.
/// Fixed scratch and a shared pair budget also bound pathological inputs.
pub const MeshPrecision = struct {
    pub const max_vertices = 4096;
    pub const max_indices = 6144;
    const max_pairs = 200_000;
    /// Local minimum, safe perturbation radius, local maximum. The bounds
    /// include any offset baked into the vertices. Zero radius means unknown.
    pub const Summary = [7]f32;
    const unknown: Summary = @splat(0);

    vertices: []const f32,
    stride: usize,

    inline fn point(self: MeshPrecision, i: usize) Vec {
        const p = self.vertices[i * self.stride ..][0..3];
        return .{ p[0], p[1], p[2] };
    }

    fn less(self: MeshPrecision, i: u16, j: u16) bool {
        const a = self.point(i);
        const b = self.point(j);
        for (a, b) |x, y| if (x != y) return x < y;
        return false;
    }

    /// AB vs CD, or ABC vs D. A gap along *any* axis is a lower bound
    /// on clearance. Project all endpoints even on a computed normal:
    /// an inaccurate axis for near-parallel features is still safe.
    inline fn gap(comptime edges: bool, a: Vec, b: Vec, c: Vec, d: Vec, axis: Vec) f64 {
        const p = vec.dot(a, axis);
        const q = vec.dot(b, axis);
        const r = vec.dot(c, axis);
        const s = vec.dot(d, axis);
        const separation = if (edges)
            @max(@min(p, q) - @max(r, s), @min(r, s) - @max(p, q))
        else
            @max(s - @max(p, q, r), @min(p, q, r) - s);
        if (!(separation > 0)) return 0;
        const length = vec.length(axis);
        return if (length > 0) separation / length else 0;
    }

    inline fn clearance(comptime edges: bool, a: Vec, b: Vec, c: Vec, d: Vec, target: f64) f64 {
        const u = vec.sub(b, a);
        const v = vec.sub(if (edges) d else a, c);
        const n = vec.cross(u, v);
        // Try the plane normal, then the in-plane edge normals.
        var best = gap(edges, a, b, c, d, n);
        if (best >= target) return best;
        best = @max(best, gap(edges, a, b, c, d, vec.cross(n, u)));
        if (best >= target) return best;
        best = @max(best, gap(edges, a, b, c, d, vec.cross(n, v)));
        if (best >= target) return best;
        if (!edges) return @max(best, gap(false, a, b, c, d, vec.cross(n, vec.sub(c, b))));
        // Parallel segments can separate along or across their direction.
        const across = vec.cross(u, vec.cross(u, vec.sub(c, a)));
        return @max(best, gap(true, a, b, c, d, u), gap(true, a, b, c, d, across));
    }

    fn squared(v: Vec) f64 {
        return vec.dot(v, v);
    }

    pub fn summarize(self: MeshPrecision, indices: []const u32, first: u32) Summary {
        @setFloatMode(.strict);
        if ((self.stride != 3 and self.stride != 6) or self.vertices.len % self.stride != 0 or
            indices.len == 0 or indices.len % 3 != 0 or indices.len > max_indices) return unknown;
        const count = self.vertices.len / self.stride;
        if (count == 0 or count > max_vertices) return unknown;
        for (indices) |i| if (i < first or i - first >= count) return unknown;

        // Weld coincident split normals. Ranks identify positions, not
        // vertex indices, and order the undirected edges by minimum X.
        var order: [max_vertices]u16 = undefined;
        var rank: [max_vertices]u16 = undefined;
        var edges: [max_indices]u32 = undefined;
        var min = self.point(0);
        var max = min;
        for (0..count) |i| {
            order[i] = @intCast(i);
            for (self.point(i), 0..) |x, j| {
                if (!std.math.isFinite(x)) return unknown;
                min[j] = @min(min[j], x);
                max[j] = @max(max[j], x);
            }
        }
        // These two sorts run once per mesh. Keep the heapsort bounded
        // but specialize its comparisons and swaps for the hot WASM path.
        std.sort.heap(u16, order[0..count], self, less);
        var distinct: usize = 0;
        for (order[0..count]) |i| {
            if (distinct == 0 or !std.meta.eql(self.point(i), self.point(order[distinct - 1]))) {
                order[distinct] = i;
                distinct += 1;
            }
            rank[i] = @intCast(distinct - 1);
        }

        // Use the renderer's volume origin. For displacement d <= h/64,
        // relative cross-product error <= 4d/h + 4(d/h)^2 < sin(5°).
        // Expanding the triple products bounds volume6 error by 8d times
        // the sum of squared lengths (each relative vector moves <= 2d).
        const origin = self.point(indices[0] - first);
        var volume6: f64 = 0;
        var sum: f64 = 0;
        var altitude2 = std.math.inf(f64);
        for (0..indices.len / 3) |i| {
            const tri = indices[i * 3 ..][0..3];
            for (0..3) |j| {
                const p: u32 = rank[tri[j] - first];
                const q: u32 = rank[tri[(j + 1) % 3] - first];
                edges[i * 3 + j] = (@min(p, q) << 16) | @max(p, q);
            }
            const a = self.point(tri[0] - first);
            const b = self.point(tri[1] - first);
            const c = self.point(tri[2] - first);
            const u = vec.sub(b, a);
            const v = vec.sub(c, a);
            const n = vec.cross(u, v);
            if (!(squared(n) > 0)) return unknown;
            altitude2 = @min(altitude2, squared(n) / @max(squared(u), squared(v), squared(vec.sub(c, b))));
            volume6 += vec.dot(vec.sub(a, origin), n);
            sum += squared(vec.sub(a, origin)) + squared(vec.sub(b, origin)) + squared(vec.sub(c, origin));
        }
        const roundoff = @as(f64, @floatFromInt(64 + 4 * indices.len)) * std.math.floatEps(f64) * @sqrt(sum);
        var radius = @min(@sqrt(altitude2) / 64, @abs(volume6) / (8 * sum) - roundoff);
        if (!(radius > 0)) return unknown;

        // First contact requires a vertex meeting a nonincident face or
        // two disjoint edges meeting. Each feature moves by at most the
        // maximum displacement of its vertices. Reserve a factor of two
        // and roundoff in the projected intervals and norm.
        const margin = 32 * std.math.floatEps(f64) * @max(-min[0], -min[1], -min[2], max[0], max[1], max[2]);
        var pairs: usize = 0;
        for (0..indices.len / 3) |i| {
            const tri = indices[i * 3 ..][0..3];
            const ia = rank[tri[0] - first];
            const ib = rank[tri[1] - first];
            const ic = rank[tri[2] - first];
            const a = self.point(order[ia]);
            const b = self.point(order[ib]);
            const c = self.point(order[ic]);
            const low = @min(a[0], b[0], c[0]) - 4 * radius;
            const high = @max(a[0], b[0], c[0]) + 4 * radius;
            var left: usize = 0;
            var right = distinct;
            while (left < right) {
                const mid = (left + right) / 2;
                if (self.point(order[mid])[0] < low) left = mid + 1 else right = mid;
            }
            vertices: for (left..distinct) |j| {
                const d = self.point(order[j]);
                if (d[0] > high) break;
                pairs += 1;
                if (pairs > max_pairs) return unknown;
                if (j == ia or j == ib or j == ic) continue;
                inline for (1..3) |k| {
                    if (d[k] < @min(a[k], b[k], c[k]) - 4 * radius or
                        d[k] > @max(a[k], b[k], c[k]) + 4 * radius) continue :vertices;
                }
                radius = @min(radius, (clearance(false, a, b, c, d, 4 * radius + margin) - margin) / 4);
                if (!(radius > 0)) return unknown;
            }
        }

        std.sort.heap(u32, edges[0..indices.len], {}, std.sort.asc(u32));
        var size: usize = 0;
        for (edges[0..indices.len]) |edge| {
            if (size != 0 and edge == edges[size - 1]) continue;
            edges[size] = edge;
            size += 1;
        }
        for (edges[0..size], 0..) |edge, i| {
            const ia = edge >> 16;
            const ib = edge & 0xffff;
            const a = self.point(order[ia]);
            const b = self.point(order[ib]);
            candidates: for (edges[i + 1 .. size]) |other| {
                const ic = other >> 16;
                const id = other & 0xffff;
                const c = self.point(order[ic]);
                if (c[0] > b[0] + 4 * radius) break;
                pairs += 1;
                if (pairs > max_pairs) return unknown;
                if (ia == ic or ia == id or ib == ic or ib == id) continue;
                const d = self.point(order[id]);
                inline for (1..3) |k| {
                    // Coordinates were checked finite above. Ordered selects
                    // avoid general NaN handling in the WASM inner loop.
                    const lo = if (c[k] < d[k]) c[k] else d[k];
                    const hi = if (c[k] > d[k]) c[k] else d[k];
                    if (@max(a[k], b[k]) + 4 * radius < lo or
                        hi + 4 * radius < @min(a[k], b[k])) continue :candidates;
                }
                radius = @min(radius, (clearance(true, a, b, c, d, 4 * radius + margin) - margin) / 4);
                if (!(radius > 0)) return unknown;
            }
        }
        return .{
            @floatCast(min[0]), @floatCast(min[1]), @floatCast(min[2]), @floatCast(radius * (1 - 0x1p-23)),
            @floatCast(max[0]), @floatCast(max[1]), @floatCast(max[2]),
        };
    }
};

pub const Moves = struct {
    rows: []u32,
    matrices: [][16]f32,
    fixed_origin: bool = false,

    pub fn deinit(self: Moves, a: Allocator) void {
        a.free(self.rows);
        a.free(self.matrices);
    }

    pub fn bytes(self: Moves) usize {
        return self.rows.len * (@sizeOf(u32) + @sizeOf([16]f32));
    }
};

/// A part may inherit a cut from an ancestor even when its own placement
/// chain is independent of that ancestor. Reject ambiguous/cyclic ancestry.
fn independent(view: roles.View, product: u64) bool {
    const features = comptime roles.maskOf(&.{ "rel_voids_element.relating_building_element", "rel_projects_element.relating_element", "rel_projects_element.related_feature_element" });
    const parents = comptime roles.maskOf(&.{"rel_aggregates.related_objects"});
    var id = product;
    for (0..64) |_| {
        var cuts = view.holders(id, features);
        if (cuts.next() != null) return false;
        var aggregates = view.holders(id, parents);
        const edge = aggregates.next() orelse return true;
        if (aggregates.next() != null) return false;
        const rel = view.borrow.rowAt(edge.slot) orelse return false;
        id = reference(view.borrow, rel, 4) orelse return false;
    }
    return false;
}

fn reference(p: *const pin.Borrow, row: pin.Row, attr: u32) ?u64 {
    const value = p.value(row, &.{attr}) catch return null;
    return if (value.kind == .ref) value.ref else null;
}

fn typeName(p: *const pin.Borrow, row: pin.Row) []const u8 {
    const schema = p.schema();
    return if (row.type_id < schema.entityCount()) schema.entityName(row.type_id) else "";
}

fn kind(p: *const pin.Borrow, row: pin.Row) Kind {
    return Kind.of(typeName(p, row));
}

fn linked(analysis: anytype, row: pin.Row, attr: u32) !?pin.Row {
    const p = analysis.pins[1];
    try analysis.visit();
    return p.byId(reference(p, row, attr) orelse return null);
}

/// Sharing and localization use the f64 transforms, before serialization to
/// the instance table. A pair of rigid matrices need not pass when composed.
const Rotation = struct {
    before: Mat4,
    after: Mat4,

    fn accepts(self: *const Rotation, local: Mat4) bool {
        return local.isRigid() and self.before.mul(local).isRigid() and self.after.mul(local).isRigid();
    }
};

/// The uploaded matrix has already lost its low bits. Use it only to
/// identify the local frame chosen by preparation, never as an operand
/// in a new placement. The row order need not follow representation order.
/// If two frames round alike at registration they must agree at the target.
const SourceFrames = struct {
    layout: *const Layout,
    placement: Rotation,
    first: u32,
    output: [][16]f32,
    matched: [max_siblings]bool = @splat(false),
    reference_product: bool,
    fixed_origin: bool,
    found_reference: bool = false,

    fn consider(self: *SourceFrames, local: Mat4) bool {
        const before = self.placement.before.mul(local);
        const after = self.placement.after.mul(local);
        if (self.reference_product and std.meta.eql(translation(before), self.layout.frame.reference)) {
            self.found_reference = true;
            // Changing the reference can reround any retained row. Only
            // switch frames when we are replacing every single matrix.
            if (!std.meta.eql(translation(after), self.layout.frame.reference)) return false;
        }
        const original = self.layout.serialize(before, false);
        const target = self.layout.serialize(after, self.fixed_origin);
        var index = self.first;
        for (self.output, 0..) |*out, j| {
            if (std.mem.eql(f32, &self.layout.matrices[index], &original)) {
                if (self.matched[j] and !std.mem.eql(f32, out, &target)) return false;
                self.matched[j] = true;
                out.* = target;
            }
            index = self.layout.next[index];
        }
        return true;
    }

    // Preparation may bake the linear part and defer only the offset.
    fn considerMap(self: *SourceFrames, local: Mat4) bool {
        if (local.isIdentity()) return true;
        if (!self.consider(local)) return false;
        var offset = Mat4.identity();
        for (0..3) |i| offset.m[4 * i + 3] = local.m[4 * i + 3];
        return offset.isIdentity() or std.mem.eql(f64, &local.m, &offset.m) or self.consider(offset);
    }
};

/// Preparation can localize faces at a source point, a rounded mesh
/// corner, or a master's AABB midpoint. An identity map and a common
/// binary grid keep all three on the half-grid, even after f32 rounding.
/// A nonzero anchor is then at least four times the displacement budget
/// and cannot round to the registered product frame on an accepted move.
const FacetedFrame = struct {
    grid: f64,
    remaining: usize = MeshPrecision.max_vertices,

    fn point(self: *FacetedFrame, raw: []const u8) bool {
        if (self.remaining == 0) return false;
        self.remaining -= 1;
        const coordinates = placement.coordinatesFromRaw(raw) orelse return false;
        for (coordinates) |v| {
            const ticks = v / self.grid;
            if (!std.math.isFinite(ticks) or ticks != @trunc(ticks)) return false;
        }
        return true;
    }

    // Only ordinary closed shells with polygon loops. Each reference
    // costs a visit and the fixed type sequence bounds recursion.
    fn shell(self: *FacetedFrame, analysis: anytype, row: pin.Row, depth: usize) error{ ClosedModel, Cancelled, Routed }!bool {
        const p = analysis.pins[1];
        const path = [_][]const u8{ "IFCCLOSEDSHELL", "IFCFACE", "IFCFACEOUTERBOUND", "IFCPOLYLOOP", "IFCCARTESIANPOINT" };
        if (!std.mem.eql(u8, typeName(p, row), path[depth])) return false;
        if (depth == path.len - 1) return self.point(p.attribute(row, 0) orelse return false);
        if (depth == 2) return self.shell(analysis, try linked(analysis, row, 0) orelse return false, depth + 1);
        const list = p.value(row, &.{0}) catch return false;
        var children = list.refs() catch return false;
        while (children.next() catch return false) |id| {
            try analysis.visit();
            if (!try self.shell(analysis, p.byId(id) orelse return false, depth + 1)) return false;
        }
        return children.saw_ref;
    }

    fn accepts(analysis: anytype, item: pin.Row, name: []const u8, mapped: Mat4, frames: *const SourceFrames) !bool {
        if (!mapped.isIdentity() or frames.output.len != 1 or !frames.matched[0]) return false;
        const step = 8 * max_displacement / frames.layout.scale;
        var check: FacetedFrame = .{ .grid = @exp2(@ceil(@log2(step))) };
        if (!(check.grid > 0) or !std.math.isFinite(check.grid)) return false;
        if (std.mem.eql(u8, name, "IFCFACETEDBREP"))
            return check.shell(analysis, try linked(analysis, item, 0) orelse return false, 0);
        if (!std.mem.eql(u8, name, "IFCTRIANGULATEDFACESET") and !std.mem.eql(u8, name, "IFCPOLYGONALFACESET")) return false;
        const p = analysis.pins[1];
        const points = try linked(analysis, item, 0) orelse return false;
        if (!std.mem.eql(u8, typeName(p, points), "IFCCARTESIANPOINTLIST3D")) return false;
        const list = p.value(points, &.{0}) catch return false;
        if (list.kind != .list) return false;
        var rows = host.parser_lazy_value.ElementIterator.init(list.inner);
        while (rows.nextChecked() catch return false) |raw| {
            try analysis.visit();
            if (!check.point(raw)) return false;
        }
        return check.remaining < MeshPrecision.max_vertices;
    }
};

/// The mesh summary cannot certify the renderer's placed-prism test:
/// nonadjacent edges can meet without merging any pair of vertices. Require
/// a perpendicular sweep in the solid's own frame even for translations.
fn movableItem(analysis: anytype, item: pin.Row, rotation: ?*const Rotation, mapped: Mat4, via_map: bool, frames: *SourceFrames) !bool {
    const p = analysis.pins[1];
    const name = typeName(p, item);
    if (!std.mem.eql(u8, name, "IFCEXTRUDEDAREASOLID")) return FacetedFrame.accepts(analysis, item, name, mapped, frames);
    if (!frames.considerMap(mapped)) return false;
    try analysis.visit();
    const direction = vector(p, item, 2, 3, .{ 0, 0, 0 }) orelse return false;
    if (direction[0] != 0 or direction[1] != 0 or vec.normalize(direction) == null) return false;
    // Structural instancing can factor Position out of the solid and put
    // it in the instance transform. Check that path as well as a baked one.
    const may_retry = via_map and mapped.isRigid();
    const position = p.value(item, &.{1}) catch return false;
    if (position.kind != .omitted) {
        if (position.kind != .ref) return false;
        const axis = try linked(analysis, item, 1) orelse return false;
        if (kind(p, axis) != .axis3) return false;
        const local = try axisMatrix(p, axis, analysis, false) orelse return false;
        if (may_retry and (local.m[8] != 0 or local.m[9] != 0 or local.m[11] != 0 or @abs(local.m[10]) != 1)) return false;
        if (!local.isIdentity()) {
            if (mapped.isIdentity()) {
                if (!frames.considerMap(local)) return false;
            } else {
                // Localized mapped solids can retain the map's basis with
                // the transformed solid origin as their translation.
                var anchored = mapped;
                const at = mapped.transformPoint(.{ local.m[3], local.m[7], local.m[11] });
                for (0..3) |i| anchored.m[4 * i + 3] = at[i];
                if (!frames.considerMap(anchored)) return false;
            }
        }
        if (rotation) |turn| {
            if (!turn.accepts(mapped.mul(local))) return false;
        }
    }
    if (may_retry) {
        // A rigid mapped master can be rebuilt around its f32 box midpoint.
        // For a perpendicular sweep starting at Z=0 that puts the two caps
        // on opposite sides of zero. Require an endpoint at zero on every
        // possible row, since representation and instance order can differ.
        var index = frames.first;
        while (index != end) : (index = frames.layout.next[index]) {
            const bounds = frames.layout.precision[index];
            if (bounds[2] != 0 and bounds[6] != 0) return false;
        }
    }
    const profile = try linked(analysis, item, 0) orelse return false;
    const profile_name = typeName(p, profile);
    if (std.mem.eql(u8, profile_name, "IFCRECTANGLEPROFILEDEF")) return true;
    // Translation preserves sampling. Voided profiles have a separate
    // final source witness and must go back through preparation.
    if (rotation == null and (std.mem.eql(u8, profile_name, "IFCCIRCLEPROFILEDEF") or
        std.mem.eql(u8, profile_name, "IFCELLIPSEPROFILEDEF"))) return true;
    if (!std.mem.eql(u8, profile_name, "IFCARBITRARYCLOSEDPROFILEDEF")) return false;
    const curve = try linked(analysis, profile, 2) orelse return false;
    return std.mem.eql(u8, typeName(p, curve), "IFCPOLYLINE");
}

/// A nonuniform map can turn a normal sweep into an oblique one.
/// Compose MappingTarget * inverse(MappingOrigin) even on translations.
fn mapLevel(analysis: anytype, item: pin.Row, map: pin.Row, rotating: bool) !?Mat4 {
    const p = analysis.pins[1];
    const target = try linked(analysis, item, 1) orelse return null;
    if (!std.mem.eql(u8, typeName(p, target), "IFCCARTESIANTRANSFORMATIONOPERATOR3D")) return null;
    for ([_]u32{ 0, 1, 4 }) |i| {
        if ((p.value(target, &.{i}) catch return null).kind != .omitted) return null;
    }
    const scale = p.value(target, &.{3}) catch return null;
    const factor: f64 = switch (scale.kind) {
        .omitted => 1,
        .real => scale.real,
        .integer => @floatFromInt(scale.integer),
        else => return null,
    };
    if (!std.math.isFinite(factor) or factor <= 0 or (rotating and factor != 1)) return null;
    try analysis.visit();
    const point = vector(p, target, 2, 3, null) orelse return null;
    const axis = try linked(analysis, map, 0) orelse return null;
    const origin = try axisMatrix(p, axis, analysis, false) orelse return null;
    var operator = Mat4.identity();
    for (0..3) |i| {
        operator.m[4 * i + i] = factor;
        operator.m[4 * i + 3] = point[i];
    }
    return operator.mul(origin.invertOrthonormal());
}

/// Follow every occurrence, including repeated mappings. The renderer's
/// 16-map depth limit also bounds cycles, and every edge costs a visit.
fn movableRepresentation(analysis: anytype, rep: pin.Row, depth: u8, remaining: *u32, rotation: ?*const Rotation, transform: Mat4, frames: *SourceFrames) error{ ClosedModel, Cancelled, Routed }!bool {
    const p = analysis.pins[1];
    if (!std.mem.eql(u8, typeName(p, rep), "IFCSHAPEREPRESENTATION")) return false;
    const list = p.value(rep, &.{3}) catch return false;
    var items = list.refs() catch return false;
    while (items.next() catch return false) |id| {
        try analysis.visit();
        const item = p.byId(id) orelse return false;
        if (std.mem.eql(u8, typeName(p, item), "IFCMAPPEDITEM")) {
            if (depth == 16) return false;
            const map = try linked(analysis, item, 0) orelse return false;
            if (!std.mem.eql(u8, typeName(p, map), "IFCREPRESENTATIONMAP")) return false;
            const level = try mapLevel(analysis, item, map, rotation != null) orelse return false;
            const combined = transform.mul(level);
            if (rotation) |turn| {
                if (!turn.accepts(combined)) return false;
            }
            const mapped = try linked(analysis, map, 1) orelse return false;
            if (!try movableRepresentation(analysis, mapped, depth + 1, remaining, rotation, combined, frames)) return false;
        } else {
            if (remaining.* == 0 or !try movableItem(analysis, item, rotation, transform, depth != 0, frames)) return false;
            remaining.* -= 1;
        }
    }
    return items.saw_ref;
}

/// An omitted sibling could reappear even on translation. Check the whole
/// unchanged source graph. Rotation can also change transformedQuality by
/// one ulp, enough to cross a segment count or maxSegments boundary.
fn movableShape(analysis: anytype, product: pin.Row, rows: u32, rotation: ?*const Rotation, frames: *SourceFrames) !bool {
    // Unmapped meshes and fully baked mappings use the product frame.
    if (!frames.consider(Mat4.identity())) return false;
    const p = analysis.pins[1];
    const shape = try linked(analysis, product, 6) orelse return false;
    if (!std.mem.eql(u8, typeName(p, shape), "IFCPRODUCTDEFINITIONSHAPE")) return false;
    const list = p.value(shape, &.{2}) catch return false;
    var reps = list.refs() catch return false;
    var remaining = rows;
    while (reps.next() catch return false) |id| {
        try analysis.visit();
        const rep = p.byId(id) orelse return false;
        if (!try movableRepresentation(analysis, rep, 0, &remaining, rotation, Mat4.identity(), frames)) return false;
    }
    return remaining == 0 and std.mem.allEqual(bool, frames.matched[0..rows], true);
}

const PlacementVector = struct {
    values: Vec,
    source: ?host.parser_lazy_value.Value = null,
};

fn vector(p: *const pin.Borrow, axis: pin.Row, index: u32, dim: usize, default: ?Vec) ?Vec {
    return (readVector(p, axis, index, dim, default) orelse return null).values;
}

fn readVector(p: *const pin.Borrow, axis: pin.Row, index: u32, dim: usize, default: ?Vec) ?PlacementVector {
    const value = p.value(axis, &.{index}) catch return null;
    if (value.kind == .omitted) return .{ .values = default orelse return null };
    if (value.kind != .ref) return null;
    const row = p.byId(value.ref) orelse return null;
    const expected: Kind = if (default == null) .point else .direction;
    if (kind(p, row) != expected) return null;
    const raw = p.attribute(row, 0) orelse return null;
    const coords = placement.coordinateList(raw, null) orelse return null;
    if (coords.dimension != dim) return null;
    for (coords.values) |component| if (!std.math.isFinite(component)) return null;
    return .{ .values = coords.values, .source = host.parser_lazy_value.scan(raw) orelse return null };
}

fn axisMatrix(p: *const pin.Borrow, axis: pin.Row, budget: anytype, comptime product_local: bool) !?Mat4 {
    const dim: usize = switch (kind(p, axis)) {
        .axis3 => 3,
        .axis2 => 2,
        else => return null,
    };
    // One point and at most two directions.
    if (comptime @TypeOf(budget) != @TypeOf(null)) for (0..dim) |_| try budget.visit();
    const point = vector(p, axis, 0, dim, null) orelse return null;
    const up = PlacementVector{ .values = .{ 0, 0, 1 } };
    const axis_z = if (dim == 3) readVector(p, axis, 1, dim, up.values) orelse return null else up;
    const ref_x = readVector(p, axis, if (dim == 3) 2 else 1, dim, .{ 1, 0, 0 }) orelse return null;
    const z = axis_z.values;
    const x = ref_x.values;
    // Match mapping.placement3Basis, including the renderer's rejection
    // of a short projected RefDirection. The compare reader accepts
    // shorter vectors, for which the rendered placement can be absent.
    const zn = vec.normalize(z) orelse return null;
    const xn = vec.normalize(vec.sub(x, vec.scale(zn, vec.dot(x, zn)))) orelse return null;
    if (@abs(vec.dot(xn, zn)) > vec.normalization_tolerance) return null;
    const projected = Mat4.fromBasis(.{ .origin = point, .x = xn, .y = vec.cross(zn, xn), .z = zn });
    // Match mapping.localAxisTransform only for explicit product directions.
    // Maps, solid positions and near-parallel pairs below the STEP cutoff
    // use the validated projection above.
    if (!product_local or ref_x.source == null or (dim == 3 and axis_z.source == null)) return projected;
    const linear = host.geom_linear_axis;
    const ref = linear.sourceDirection(ref_x.source.?, dim) orelse return null;
    if (dim == 2) {
        const dir = linear.reference2D(ref) orelse return null;
        return Mat4.fromBasis(.{ .origin = point, .x = dir, .y = .{ -dir[1], dir[0], 0 }, .z = zn });
    }
    const normal = linear.sourceDirection(axis_z.source.?, dim) orelse return null;
    var result = linear.orientation(normal, ref, false) orelse return projected;
    for (point, 0..) |v, i| result.m[4 * i + 3] = v;
    return result;
}

fn asMatrix(t: Transform) Mat4 {
    return Mat4.fromBasis(.{ .origin = t.origin, .x = t.axes[0], .y = t.axes[1], .z = t.axes[2] });
}

/// Match mapping.productPlacementCached's leaf-to-root order, accepting only
/// well-formed local chains. A bounded loop also refuses cycles.
fn resolve(p: *const pin.Borrow, product: pin.Row, budget: anytype) !?Transform {
    var id = reference(p, product, 5) orelse return null;
    var result = Mat4.identity();
    for (0..64) |_| {
        if (comptime @TypeOf(budget) != @TypeOf(null)) {
            try budget.visit(); // placement
            try budget.visit(); // basis
        }
        const local = p.byId(id) orelse return null;
        if (kind(p, local) != .local) return null;
        const axis = p.byId(reference(p, local, 1) orelse return null) orelse return null;
        const basis = try axisMatrix(p, axis, budget, true) orelse return null;
        result = basis.mul(result);
        const parent = p.value(local, &.{0}) catch return null;
        if (parent.kind == .omitted) {
            // Even small projection residuals can accumulate past the
            // renderer's rigidity test. Check both registration and target.
            if (!result.isRigid()) return null;
            const m = result.m;
            return .{
                .origin = .{ m[3], m[7], m[11] },
                .axes = .{ .{ m[0], m[4], m[8] }, .{ m[1], m[5], m[9] }, .{ m[2], m[6], m[10] } },
            };
        }
        if (parent.kind != .ref) return null;
        id = parent.ref;
    }
    return null;
}

/// Maximum absolute row sum of BᵀB - I bounds its spectral norm. Measure
/// the composed basis, since errors from several placements can combine.
fn basisDefect(axes: [3]Vec) f64 {
    @setFloatMode(.strict);
    var defect: f64 = 0;
    for (axes, 0..) |axis, i| {
        const row = @abs(vec.dot(axis, axis) - 1) +
            @abs(vec.dot(axis, axes[(i + 1) % 3])) +
            @abs(vec.dot(axis, axes[(i + 2) % 3]));
        if (!std.math.isFinite(row)) return std.math.inf(f64);
        defect = @max(defect, row);
    }
    return defect;
}

const max_displacement = 0.0001;

/// Bound the point error of a binary32 affine evaluation in any order.
/// Linear coefficient rounding and shader arithmetic can change shape.
/// A common translation's serialization error only affects displacement.
fn precisionSafe(original: [16]f32, moved_matrix: [16]f32, precision: MeshPrecision.Summary, relative_error: f64, translation_error: f64) bool {
    @setFloatMode(.strict);
    for (precision) |v| if (!std.math.isFinite(v)) return false;
    if (precision[3] <= 0) return false;
    var old: Vec = @splat(0);
    var new: Vec = @splat(0);
    var columns: [3]Vec = undefined;
    for (0..3) |c| {
        if (precision[c] > precision[c + 4]) return false;
        const magnitude = @max(@abs(precision[c]), @abs(precision[c + 4]));
        for (0..3) |i| {
            const at = 4 * c + i;
            columns[c][i] = moved_matrix[at];
            old[i] += @abs(@as(f64, original[at])) * magnitude;
            new[i] += @abs(columns[c][i]) * magnitude;
        }
    }
    // Gershgorin bounds for LᵀL account for mapped scales and reflections.
    // Lower bounds on distance and altitude scaling are sigma_min and
    // sigma_min² / sigma_max (area divided by longest edge), respectively.
    var lower: f64 = std.math.inf(f64);
    var upper: f64 = 0;
    for (columns, 0..) |column, i| {
        const diagonal = vec.dot(column, column);
        const off = @abs(vec.dot(column, columns[(i + 1) % 3])) + @abs(vec.dot(column, columns[(i + 2) % 3]));
        lower = @min(lower, diagonal - off);
        upper = @max(upper, diagonal + off);
    }
    if (!(lower > 0) or !std.math.isFinite(upper)) return false;

    // A point passes through two matrix serializations (the original
    // rounding rotates rigidly) and at most four binary32 operations along
    // any path in the affine dot product. Include margin for higher orders.
    const u: f64 = 0x1p-24 * 1.00001;
    const basis_error = relative_error * vec.length(old);
    const coefficients = basis_error + u * (vec.length(old) + vec.length(new));
    var evaluation: Vec = undefined;
    for (0..3) |i| {
        old[i] += @abs(@as(f64, original[12 + i]));
        new[i] += @abs(@as(f64, moved_matrix[12 + i]));
        // A signed coordinate permutation needs only the final addition.
        var terms: usize = 0;
        var unit = true;
        for (columns) |column| {
            if (column[i] == 0) continue;
            terms += 1;
            unit = unit and @abs(column[i]) == 1;
        }
        evaluation[i] = (if (unit and terms == 1) u else 4 * u) * new[i];
    }
    const error_radius = vec.length(evaluation);
    const displacement = translation_error + basis_error + error_radius + u * (vec.length(old) + vec.length(new));
    return displacement <= max_displacement and error_radius + coefficients < precision[3] * lower / @sqrt(upper);
}

/// Different rows round their translations independently. Enclose each
/// transformed local box, allowing the full per-row displacement budget
/// and binary32 evaluation even for the original display. A separating
/// world axis is sufficient. Overlapping boxes are inconclusive.
const Bounds = struct {
    low: Vec,
    high: Vec,

    fn interval(matrix: *const [16]f32, precision: *const MeshPrecision.Summary, i: usize) [2]f64 {
        @setFloatMode(.strict);
        var low: f64 = matrix[12 + i];
        var high = low;
        var magnitude = @abs(low);
        for (0..3) |j| {
            const coefficient: f64 = matrix[4 * j + i];
            const a = coefficient * precision[j];
            const b = coefficient * precision[4 + j];
            low += @min(a, b);
            high += @max(a, b);
            magnitude += @max(@abs(a), @abs(b));
        }
        const margin = max_displacement + 4 * 0x1p-24 * 1.00001 * magnitude;
        return .{ low - margin, high + margin };
    }

    fn of(matrix: *const [16]f32, precision: *const MeshPrecision.Summary) Bounds {
        var box: Bounds = undefined;
        for (0..3) |i| {
            box.low[i], box.high[i] = interval(matrix, precision, i);
        }
        return box;
    }

    fn separated(a: Bounds, b: Bounds) bool {
        for (0..3) |i| if (a.high[i] < b.low[i] or b.high[i] < a.low[i]) return true;
        return false;
    }
};

const max_siblings = 64;
const Sibling = struct { original: Bounds, target: Bounds };

/// Sweep all moving rows, including distinct products under a common
/// placement. Sort the result in place to keep the same byte cap. The
/// active set bounds both scratch and candidate checks per visited row.
const Sweep = struct {
    layout: *const Layout,
    moves: Moves,
    target: bool,
    axis: usize = 0,

    fn matrix(self: Sweep, i: usize) *const [16]f32 {
        return if (self.target) &self.moves.matrices[i] else &self.layout.matrices[self.moves.rows[i]];
    }

    fn bounds(self: Sweep, i: usize) Bounds {
        return Bounds.of(self.matrix(i), &self.layout.precision[self.moves.rows[i]]);
    }

    fn low(self: Sweep, i: usize) f64 {
        return Bounds.interval(self.matrix(i), &self.layout.precision[self.moves.rows[i]], self.axis)[0];
    }

    pub fn lessThan(self: Sweep, i: usize, j: usize) bool {
        return self.low(i) < self.low(j);
    }

    pub fn swap(self: Sweep, i: usize, j: usize) void {
        std.mem.swap(u32, &self.moves.rows[i], &self.moves.rows[j]);
        std.mem.swap([16]f32, &self.moves.matrices[i], &self.moves.matrices[j]);
    }

    /// Exact copies of one placed definition are already coincident. An
    /// equal box or rounded matrix alone cannot establish that identity.
    /// Within each product we have already proved the rows disjoint.
    fn sameOccurrence(self: Sweep, analysis: anytype, i: usize, j: usize) !bool {
        const a = self.moves.rows[i];
        const b = self.moves.rows[j];
        const l = self.layout;
        if (l.owners[a] == l.owners[b] or !std.meta.eql(l.matrices[a], l.matrices[b]) or
            !std.meta.eql(self.moves.matrices[i], self.moves.matrices[j]) or
            !std.meta.eql(l.precision[a], l.precision[b])) return false;
        const p = analysis.pins[1];
        try analysis.visit();
        const left = p.byId(l.owners[a]) orelse return false;
        try analysis.visit();
        const right = p.byId(l.owners[b]) orelse return false;
        if (left.type_id != right.type_id) return false;
        for ([_]u32{ 5, 6 }) |attr| {
            const id = reference(p, left, attr) orelse return false;
            if (id != (reference(p, right, attr) orelse return false)) return false;
        }
        return true;
    }

    fn separated(self: *Sweep, analysis: anytype) !bool {
        try analysis.check();
        const count = self.moves.rows.len;
        // Prefer the widest spread of interval starts. A crowded projection
        // may still exceed the fixed capacity, in which case decline moves.
        var min = self.bounds(0).low;
        var max = min;
        for (1..count) |i| {
            for (self.bounds(i).low, 0..) |v, axis| {
                min[axis] = @min(min[axis], v);
                max[axis] = @max(max[axis], v);
            }
        }
        for (1..3) |axis| {
            if (max[axis] - min[axis] > max[self.axis] - min[self.axis]) self.axis = axis;
        }
        std.sort.heapContext(0, count, self.*);
        const Active = struct { box: Bounds, index: usize };
        var active: [128]Active = undefined;
        var n: usize = 0;
        rows: for (0..count) |i| {
            if (i & 1023 == 0) try analysis.check();
            const box = self.bounds(i);
            var j: usize = 0;
            while (j < n) {
                const other = active[j];
                if (other.box.high[self.axis] < box.low[self.axis]) {
                    n -= 1;
                    active[j] = active[n];
                    continue;
                }
                if (!box.separated(other.box)) {
                    if (try self.sameOccurrence(analysis, i, other.index)) continue :rows;
                    return false;
                }
                j += 1;
            }
            if (n == active.len) return false;
            active[n] = .{ .box = box, .index = i };
            n += 1;
        }
        return true;
    }
};

const Product = struct {
    original: ?Transform,
    first: u32 = end,
    count: u32 = 0,
};

fn translation(matrix: Mat4) Vec {
    return .{ matrix.m[3], matrix.m[7], matrix.m[11] };
}

fn lengthScale(a: Allocator, view: roles.View) !f64 {
    var globals: host.scoped_geometry.Projection = undefined;
    var stats: host.scoped_geometry.Stats = .{};
    try globals.init(a, view.borrow, .{ .scope = .{ .selected = &.{} }, .index = view }, &stats);
    defer globals.deinit();
    return host.units.resolveLength(&globals.file).scale_to_metres;
}

pub const Layout = struct {
    products: roles.LiveMap(u64, Product) = .empty,
    owners: []u64 = &.{},
    next: []u32 = &.{},
    matrices: [][16]f32 = &.{},
    precision: []MeshPrecision.Summary = &.{},
    scale: f64,
    frame: Frame,

    pub fn init(a: Allocator, view: roles.View, instances: Instances, frame: Frame) !Layout {
        if (instances.products.len != instances.matrices.len or instances.products.len != instances.precision.len) return error.InvalidOptions;
        // The same global rows and unit reader as a selected preparation.
        // No product roots, meshes, uploads or per-refresh unit scans.
        var self: Layout = .{ .scale = try lengthScale(a, view), .frame = frame };
        errdefer self.deinit(a);
        self.owners = try a.dupe(u64, instances.products);
        self.matrices = try a.dupe([16]f32, instances.matrices);
        self.precision = try a.dupe(MeshPrecision.Summary, instances.precision);
        self.next = try a.alloc(u32, instances.products.len);
        var i = instances.products.len;
        while (i != 0) {
            i -= 1;
            const id = instances.products[i];
            const entry = try self.products.getOrPut(a, id);
            const product = entry.value_ptr;
            if (!entry.found_existing) {
                const row = view.borrow.byId(id) orelse return error.InvalidOptions;
                product.* = .{ .original = if (independent(view, id)) try resolve(view.borrow, row, null) else null };
            }
            self.next[i] = product.first;
            product.first = @intCast(i);
            product.count += 1;
        }
        return self;
    }

    pub fn deinit(self: *Layout, a: Allocator) void {
        self.products.deinit(a);
        a.free(self.owners);
        a.free(self.matrices);
        a.free(self.precision);
        a.free(self.next);
        self.* = undefined;
    }

    fn origin(self: *const Layout, t: Transform) Vec {
        var out: Vec = undefined;
        for (0..3) |i| {
            const ref = self.frame.reference[i];
            out[i] = (t.origin[i] - ref) * self.scale - (self.frame.origin[i] - ref * self.scale);
        }
        return out;
    }

    /// Match prepared_geometry.appendMatrix, including subtraction of
    /// the file-space reference before scaling to metres.
    fn serialize(self: *const Layout, matrix: Mat4, fixed_origin: bool) [16]f32 {
        @setFloatMode(.strict);
        var out: [16]f32 = undefined;
        for (0..4) |column| {
            for (0..4) |row| {
                const value = matrix.m[row * 4 + column];
                out[column * 4 + row] = @floatCast(if (column == 3 and row < 3) blk: {
                    const ref = if (fixed_origin) 0 else self.frame.reference[row];
                    break :blk (value - ref) * self.scale - (self.frame.origin[row] - ref * self.scale);
                } else value);
            }
        }
        return out;
    }

    fn accurate(self: *const Layout, before: Transform, after: Transform, matrix: [16]f32, out: [16]f32, precision: MeshPrecision.Summary) bool {
        @setFloatMode(.strict);
        for (out) |v| if (!std.math.isFinite(v)) return false;
        const translate_only = std.meta.eql(before.axes, after.axes);
        if (translate_only and std.meta.eql(before.origin, after.origin)) {
            return precisionSafe(matrix, out, precision, 0, 0);
        }
        // Keep the rigid displacement bound, including amplification of
        // basis defects at anchors far from the product placement.
        const defect = if (translate_only) 0 else @max(basisDefect(before.axes), basisDefect(after.axes));
        if (!(defect < 0.5)) return false;
        const roundoff = 64 * std.math.floatEps(f64);
        const relative_error = 3 * defect + roundoff;
        const frame_size = vec.length(self.frame.origin) + @abs(self.scale) *
            (vec.length(before.origin) + vec.length(after.origin) + vec.length(self.frame.reference));
        const anchor = vec.sub(.{ matrix[12], matrix[13], matrix[14] }, self.origin(before));
        const translation_error = roundoff * frame_size + relative_error * vec.length(anchor);
        return precisionSafe(matrix, out, precision, relative_error, translation_error);
    }

    pub fn build(self: *const Layout, analysis: anytype) !?Moves {
        try analysis.check();
        const p = analysis.pins[1];
        var count: usize = 0;
        var products: usize = 0;
        var it = analysis.products.keyIterator();
        while (it.next()) |id| {
            const row = p.byId(id.*) orelse return null;
            const product = self.products.getPtr(id.*) orelse {
                // Assemblies can have no body. A missing represented product
                // may have failed its original preparation and needs a retry.
                if (analysis.renderable(p, id.*, analysis.options.flags.?)) return null;
                continue;
            };
            if (product.original == null) return null;
            if (!analysis.visited.contains(reference(p, row, 5) orelse return null)) continue;
            if (product.count > max_siblings) return null;
            products += 1;
            count += product.count;
        }
        if (count == 0) return null;
        // Bound the output allocation even for one heavily instanced product.
        try analysis.checkRemaining(count);
        if (count > analysis.options.limit_bytes / (@sizeOf(u32) + @sizeOf([16]f32))) return error.ResourceLimit;
        const a = analysis.a;
        // With complete coverage there are no retained rows. Serialize
        // directly in the displayed origin, as a fixed-origin redraw does.
        const fixed_origin = analysis.options.reference_product == 0 or count == self.owners.len;
        const rows = try a.alloc(u32, count);
        var keep = false;
        defer if (!keep) a.free(rows);
        const matrices = try a.alloc([16]f32, count);
        defer if (!keep) a.free(matrices);
        var i: usize = 0;
        it = analysis.products.keyIterator();
        while (it.next()) |id| {
            const product = self.products.getPtr(id.*) orelse continue;
            const row = p.byId(id.*).?;
            if (!analysis.visited.contains(reference(p, row, 5).?)) continue;
            const target = try resolve(p, row, analysis) orelse return null;
            var frames: SourceFrames = .{
                .layout = self,
                .reference_product = !fixed_origin and id.* == analysis.options.reference_product,
                .fixed_origin = fixed_origin,
                .placement = .{ .before = asMatrix(product.original.?), .after = asMatrix(target) },
                .first = product.first,
                .output = matrices[i..][0..product.count],
            };
            const rotation = if (std.meta.eql(product.original.?.axes, target.axes)) null else &frames.placement;
            if (!try movableShape(analysis, row, product.count, rotation, &frames)) return null;
            if (frames.reference_product and !frames.found_reference) return null;
            var siblings: [max_siblings]Sibling = undefined;
            const start = i;
            var index = product.first;
            while (index != end) : (index = self.next[index]) {
                try analysis.visit();
                rows[i] = index;
                if (!self.accurate(product.original.?, target, self.matrices[index], matrices[i], self.precision[index])) return null;
                if (product.count > 1) {
                    const current: Sibling = .{
                        .original = Bounds.of(&self.matrices[index], &self.precision[index]),
                        .target = Bounds.of(&matrices[i], &self.precision[index]),
                    };
                    for (siblings[0 .. i - start]) |other| {
                        try analysis.visit();
                        if (!current.original.separated(other.original) or !current.target.separated(other.target)) return null;
                    }
                    siblings[i - start] = current;
                }
                i += 1;
            }
        }
        std.debug.assert(i == count);
        const moves: Moves = .{ .rows = rows, .matrices = matrices, .fixed_origin = fixed_origin };
        if (products > 1) {
            for ([_]bool{ false, true }) |target| {
                var sweep: Sweep = .{ .layout = self, .moves = moves, .target = target };
                if (!try sweep.separated(analysis)) return null;
            }
        }
        keep = true;
        return moves;
    }
};
