//! Rigid occurrence updates in a registered render table. No geometry readers
//! run during a move. The original table and its f64 placement bases survive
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
    /// Absolute local coordinate maxima and a safe local perturbation radius
    /// from the uploaded mesh. A zero radius means no proof for this row.
    precision: []const [4]f32,
};

pub const Moves = struct {
    rows: []u32,
    matrices: [][16]f32,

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

/// The mesh summary cannot certify the renderer's placed-prism test:
/// nonadjacent edges can meet without merging any pair of vertices. Require
/// a perpendicular sweep in the solid's own frame even for translations.
fn movableItem(analysis: anytype, item: pin.Row, rotation: ?*const Rotation, mapped: Mat4) !bool {
    const p = analysis.pins[1];
    const name = typeName(p, item);
    if (std.mem.eql(u8, name, "IFCTRIANGULATEDFACESET") or std.mem.eql(u8, name, "IFCPOLYGONALFACESET") or
        std.mem.eql(u8, name, "IFCFACETEDBREP") or std.mem.eql(u8, name, "IFCFACETEDBREPWITHVOIDS")) return true;
    if (!std.mem.eql(u8, name, "IFCEXTRUDEDAREASOLID")) return false;
    try analysis.visit();
    const direction = vector(p, item, 2, 3, .{ 0, 0, 0 }) orelse return false;
    if (direction[0] != 0 or direction[1] != 0 or vec.normalize(direction) == null) return false;
    // Structural instancing can factor Position out of the solid and put
    // it in the instance transform. Check that path as well as a baked one.
    const position = p.value(item, &.{1}) catch return false;
    if (position.kind != .omitted) {
        if (position.kind != .ref) return false;
        const axis = try linked(analysis, item, 1) orelse return false;
        if (kind(p, axis) != .axis3) return false;
        const local = try axisMatrix(p, axis, analysis) orelse return false;
        if (rotation) |turn| {
            if (!turn.accepts(mapped.mul(local))) return false;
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

/// A nonuniform map can turn a normal sweep into an oblique one. For a
/// translation we need only certify the operator is a similarity. For a
/// rotation compose MappingTarget * inverse(MappingOrigin) at every level.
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
    const origin = try axisMatrix(p, axis, analysis) orelse return null;
    if (!rotating) return Mat4.identity();
    var translation = Mat4.identity();
    for (0..3) |i| translation.m[4 * i + 3] = point[i];
    return translation.mul(origin.invertOrthonormal());
}

/// Follow every occurrence, including repeated mappings. The renderer's
/// 16-map depth limit also bounds cycles, and every edge costs a visit.
fn movableRepresentation(analysis: anytype, rep: pin.Row, depth: u8, remaining: *u32, rotation: ?*const Rotation, transform: Mat4) error{ ClosedModel, Cancelled, Routed }!bool {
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
            if (!try movableRepresentation(analysis, mapped, depth + 1, remaining, rotation, combined)) return false;
        } else {
            if (remaining.* == 0 or !try movableItem(analysis, item, rotation, transform)) return false;
            remaining.* -= 1;
        }
    }
    return items.saw_ref;
}

/// An omitted sibling could reappear even on translation. Check the whole
/// unchanged source graph. Rotation can also change transformedQuality by
/// one ulp, enough to cross a segment count or maxSegments boundary.
fn movableShape(analysis: anytype, product: pin.Row, rows: u32, rotation: ?*const Rotation) !bool {
    const p = analysis.pins[1];
    const shape = try linked(analysis, product, 6) orelse return false;
    if (!std.mem.eql(u8, typeName(p, shape), "IFCPRODUCTDEFINITIONSHAPE")) return false;
    const list = p.value(shape, &.{2}) catch return false;
    var reps = list.refs() catch return false;
    var remaining = rows;
    while (reps.next() catch return false) |id| {
        try analysis.visit();
        const rep = p.byId(id) orelse return false;
        if (!try movableRepresentation(analysis, rep, 0, &remaining, rotation, Mat4.identity())) return false;
    }
    return remaining == 0;
}

fn vector(p: *const pin.Borrow, axis: pin.Row, index: u32, dim: usize, default: ?Vec) ?Vec {
    const value = p.value(axis, &.{index}) catch return null;
    if (value.kind == .omitted) return default;
    if (value.kind != .ref) return null;
    const row = p.byId(value.ref) orelse return null;
    const expected: Kind = if (default == null) .point else .direction;
    if (kind(p, row) != expected) return null;
    const raw = p.attribute(row, 0) orelse return null;
    const coordinates = host.parser_lazy_value.scan(raw) orelse return null;
    if (coordinates.kind != .list or coordinates.childCount() != dim) return null;
    const v = placement.coordinatesFromRaw(raw) orelse return null;
    for (v) |component| if (!std.math.isFinite(component)) return null;
    return v;
}

fn axisMatrix(p: *const pin.Borrow, axis: pin.Row, budget: anytype) !?Mat4 {
    const dim: usize = switch (kind(p, axis)) {
        .axis3 => 3,
        .axis2 => 2,
        else => return null,
    };
    // One point and at most two directions.
    if (comptime @TypeOf(budget) != @TypeOf(null)) for (0..dim) |_| try budget.visit();
    const point = vector(p, axis, 0, dim, null) orelse return null;
    const z = if (dim == 3) vector(p, axis, 1, dim, .{ 0, 0, 1 }) orelse return null else Vec{ 0, 0, 1 };
    const x = vector(p, axis, if (dim == 3) 2 else 1, dim, .{ 1, 0, 0 }) orelse return null;
    // Match mapping.placement3Basis, including the renderer's rejection
    // of a short projected RefDirection. The compare reader accepts
    // shorter vectors, for which the rendered placement can be absent.
    const zn = vec.normalize(z) orelse return null;
    const xn = vec.normalize(vec.sub(x, vec.scale(zn, vec.dot(x, zn)))) orelse return null;
    if (@abs(vec.dot(xn, zn)) > vec.normalization_tolerance) return null;
    return Mat4.fromBasis(.{ .origin = point, .x = xn, .y = vec.cross(zn, xn), .z = zn });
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
        const basis = try axisMatrix(p, axis, budget) orelse return null;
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

/// Bound the point error of a binary32 affine evaluation in any order.
/// Linear coefficient rounding and shader arithmetic can change shape.
/// A common translation's serialization error only affects displacement.
fn precisionSafe(original: [16]f32, moved_matrix: [16]f32, precision: [4]f32, relative_error: f64, translation_error: f64) bool {
    @setFloatMode(.strict);
    for (precision) |v| if (!std.math.isFinite(v) or v < 0) return false;
    if (precision[3] == 0) return false;
    var old: Vec = @splat(0);
    var new: Vec = @splat(0);
    var columns: [3]Vec = undefined;
    for (0..3) |c| {
        for (0..3) |i| {
            const at = 4 * c + i;
            columns[c][i] = moved_matrix[at];
            old[i] += @abs(@as(f64, original[at])) * precision[c];
            new[i] += @abs(columns[c][i]) * precision[c];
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
    return displacement <= 0.0001 and error_radius + coefficients < precision[3] * lower / @sqrt(upper);
}

const Product = struct {
    original: ?Transform,
    first: u32 = end,
    count: u32 = 0,
};

pub const Layout = struct {
    products: roles.LiveMap(u64, Product) = .empty,
    next: []u32 = &.{},
    matrices: [][16]f32 = &.{},
    precision: [][4]f32 = &.{},
    scale: f64,
    frame: Frame,

    pub fn init(a: Allocator, view: roles.View, instances: Instances, frame: Frame) !Layout {
        if (instances.products.len != instances.matrices.len or instances.products.len != instances.precision.len) return error.InvalidOptions;
        // The same global rows and unit reader as a selected preparation.
        // No product roots, meshes, uploads or per-refresh unit scans.
        var globals: host.scoped_geometry.Projection = undefined;
        var stats: host.scoped_geometry.Stats = .{};
        try globals.init(a, view.borrow, .{ .scope = .{ .selected = &.{} }, .index = view }, &stats);
        defer globals.deinit();
        var self: Layout = .{ .scale = host.units.resolveLength(&globals.file).scale_to_metres, .frame = frame };
        errdefer self.deinit(a);
        self.matrices = try a.dupe([16]f32, instances.matrices);
        self.precision = try a.dupe([4]f32, instances.precision);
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

    /// Apply target * inverse(original) on the left, preserving every
    /// instance's local mapping, scale, reflection and mesh anchor.
    fn moved(self: *const Layout, before: Transform, after: Transform, matrix: [16]f32, precision: [4]f32) ?[16]f32 {
        @setFloatMode(.strict);
        const from = self.origin(before);
        const to = self.origin(after);
        var out = matrix;
        const translate_only = std.meta.eql(before.axes, after.axes);
        if (translate_only and std.meta.eql(before.origin, after.origin)) {
            return if (precisionSafe(matrix, matrix, precision, 0, 0)) matrix else null;
        }
        // For original B and target A, A(Bᵀ - B⁻¹) = A(BᵀB - I)B⁻¹.
        // With both defects below 1/2, ||A|| ||B⁻¹|| <= sqrt(3) < 2.
        // Allow another defect for amplification of input rounding, and
        // margin for the f64 Gram products, affine dots and frame arithmetic.
        const defect = if (translate_only) 0 else @max(basisDefect(before.axes), basisDefect(after.axes));
        if (!(defect < 0.5)) return null;
        const roundoff = 64 * std.math.floatEps(f64);
        const relative_error = 3 * defect + roundoff;
        const frame_size = vec.length(self.frame.origin) + @abs(self.scale) *
            (vec.length(before.origin) + vec.length(after.origin) + vec.length(self.frame.reference));
        var translation_error = roundoff * frame_size;
        for (0..4) |column| {
            if (translate_only and column != 3) continue;
            var v: Vec = undefined;
            for (0..3) |i| v[i] = matrix[column * 4 + i] - (if (column == 3) from[i] else 0);
            // The rebased matrix can be near zero while the mesh anchor
            // is very far from the placement whose basis we invert.
            if (column == 3) translation_error += relative_error * vec.length(v);
            const local = Vec{ vec.dot(before.axes[0], v), vec.dot(before.axes[1], v), vec.dot(before.axes[2], v) };
            for (0..3) |i| {
                const rotated = if (translate_only) v[i] else after.axes[0][i] * local[0] + after.axes[1][i] * local[1] + after.axes[2][i] * local[2];
                const n = rotated + (if (column == 3) to[i] else 0);
                const rounded: f32 = @floatCast(n);
                if (!std.math.isFinite(rounded)) return null;
                out[column * 4 + i] = rounded;
            }
        }
        return if (precisionSafe(matrix, out, precision, relative_error, translation_error)) out else null;
    }

    pub fn build(self: *const Layout, analysis: anytype) !?Moves {
        const p = analysis.pins[1];
        var count: usize = 0;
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
            count += product.count;
        }
        if (count == 0) return null;
        // Bound the output allocation even for one heavily instanced product.
        try analysis.checkRemaining(count);
        if (count > analysis.options.limit_bytes / (@sizeOf(u32) + @sizeOf([16]f32))) return error.ResourceLimit;
        const a = analysis.a;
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
            const rotation: ?*const Rotation = if (std.meta.eql(product.original.?.axes, target.axes)) null else &.{
                .before = asMatrix(product.original.?),
                .after = asMatrix(target),
            };
            if (!try movableShape(analysis, row, product.count, rotation)) return null;
            var index = product.first;
            while (index != end) : (index = self.next[index]) {
                try analysis.visit();
                rows[i] = index;
                matrices[i] = self.moved(product.original.?, target, self.matrices[index], self.precision[index]) orelse return null;
                i += 1;
            }
        }
        std.debug.assert(i == count);
        keep = true;
        return .{ .rows = rows, .matrices = matrices };
    }
};
