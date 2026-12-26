//! Rigid occurrence updates in a registered render table. No geometry readers
//! run during a move. The original table and its f64 placement bases survive
//! publications, so no later edit ever composes onto a rounded move result.
const std = @import("std");
const host = @import("cold_host.zig").edit_cold_dependencies;
const pin = host.pin;
const roles = host.role_index;
const placement = host.compare_placement;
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

fn kind(p: *const pin.Borrow, row: pin.Row) Kind {
    const schema = p.schema();
    if (row.type_id >= schema.entityCount()) return .other;
    return Kind.of(schema.entityName(row.type_id));
}

fn vector(p: *const pin.Borrow, axis: pin.Row, index: u32, dim: usize, default: ?Vec) ?Vec {
    const value = p.value(axis, &.{index}) catch return null;
    if (value.kind == .omitted) return default;
    if (value.kind != .ref) return null;
    const row = p.byId(value.ref) orelse return null;
    const expected: Kind = if (index == 0) .point else .direction;
    if (kind(p, row) != expected) return null;
    const raw = p.attribute(row, 0) orelse return null;
    const coordinates = host.parser_lazy_value.scan(raw) orelse return null;
    if (coordinates.kind != .list or coordinates.childCount() != dim) return null;
    const v = placement.coordinatesFromRaw(raw) orelse return null;
    for (v) |component| if (!std.math.isFinite(component)) return null;
    return v;
}

/// Match mapping.productPlacementCached's leaf-to-root order, accepting only
/// well-formed local chains. A bounded loop also refuses cycles.
fn resolve(p: *const pin.Borrow, product: pin.Row, budget: anytype) !?Transform {
    var id = reference(p, product, 5) orelse return null;
    var result: Transform = .{};
    for (0..64) |_| {
        if (comptime @TypeOf(budget) != @TypeOf(null)) {
            // One placement, its basis, point and at most two directions.
            for (0..5) |_| try budget.visit();
        }
        const local = p.byId(id) orelse return null;
        if (kind(p, local) != .local) return null;
        const axis = p.byId(reference(p, local, 1) orelse return null) orelse return null;
        const dim: usize = switch (kind(p, axis)) {
            .axis3 => 3,
            .axis2 => 2,
            else => return null,
        };
        const point = vector(p, axis, 0, dim, null) orelse return null;
        const z = if (dim == 3) vector(p, axis, 1, dim, .{ 0, 0, 1 }) orelse return null else Vec{ 0, 0, 1 };
        const x = vector(p, axis, if (dim == 3) 2 else 1, dim, .{ 1, 0, 0 }) orelse return null;
        const basis = placement.axisTransform(point, z, x) orelse return null;
        // Near-parallel axes can leave an ill-conditioned projected X.
        if (@abs(dot(basis.axes[0], basis.axes[2])) > 1e-10) return null;
        result = Transform.compose(basis, result);
        const parent = p.value(local, &.{0}) catch return null;
        if (parent.kind == .omitted) return result;
        if (parent.kind != .ref) return null;
        id = parent.ref;
    }
    return null;
}

fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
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
    scale: f64,
    frame: Frame,

    pub fn init(a: Allocator, view: roles.View, instances: Instances, frame: Frame) !Layout {
        if (instances.products.len != instances.matrices.len) return error.InvalidOptions;
        // The same global rows and unit reader as a selected preparation.
        // No product roots, meshes, uploads or per-refresh unit scans.
        var globals: host.scoped_geometry.Projection = undefined;
        var stats: host.scoped_geometry.Stats = .{};
        try globals.init(a, view.borrow, .{ .scope = .{ .selected = &.{} }, .index = view }, &stats);
        defer globals.deinit();
        var self: Layout = .{ .scale = host.units.resolveLength(&globals.file).scale_to_metres, .frame = frame };
        errdefer self.deinit(a);
        self.matrices = try a.dupe([16]f32, instances.matrices);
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
    fn moved(self: *const Layout, before: Transform, after: Transform, matrix: [16]f32) ?[16]f32 {
        const from = self.origin(before);
        const to = self.origin(after);
        var out = matrix;
        const translate_only = std.meta.eql(before.axes, after.axes);
        if (translate_only and std.meta.eql(before.origin, after.origin)) return matrix;
        for (0..4) |column| {
            if (translate_only and column != 3) continue;
            var v: Vec = undefined;
            for (0..3) |i| v[i] = matrix[column * 4 + i] - (if (column == 3) from[i] else 0);
            const local = Vec{ dot(before.axes[0], v), dot(before.axes[1], v), dot(before.axes[2], v) };
            for (0..3) |i| {
                const rotated = if (translate_only) v[i] else after.axes[0][i] * local[0] + after.axes[1][i] * local[1] + after.axes[2][i] * local[2];
                const n = rotated + (if (column == 3) to[i] else 0);
                const rounded: f32 = @floatCast(n);
                if (!std.math.isFinite(rounded)) return null;
                // At 2^10 metres the next binary32 bin exceeds the 0.1 mm
                // render resolution cap. Defer to full precision checks.
                if (column == 3 and @abs(n) >= 1024) return null;
                out[column * 4 + i] = rounded;
            }
        }
        return out;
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
            var index = product.first;
            while (index != end) : (index = self.next[index]) {
                try analysis.visit();
                rows[i] = index;
                matrices[i] = self.moved(product.original.?, target, self.matrices[index]) orelse return null;
                i += 1;
            }
        }
        std.debug.assert(i == count);
        keep = true;
        return .{ .rows = rows, .matrices = matrices };
    }
};
