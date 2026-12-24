//! Private final caller for reviewed direct and mapped source proofs.
//! No output writes, mesh ownership, retained approval, or independent evaluator.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const geom = @import("geom.zig");
const mapping = @import("mapping.zig");
const frame = @import("source_frame.zig");
const rounding = @import("render_rounding.zig");
const slab = @import("slab_source.zig");
const tolerance = @import("render_tolerance.zig");
const identity_map = @import("identity_map_source.zig");
const Marker = @import("preparation_context.zig").SourceMarker;
const Error = @import("errors.zig").Error || error{Cancelled};

const canonicalContext = frame.canonicalContext;

fn samePath(a: identity_map.Path, b: identity_map.Path) bool {
    return a.selected_representation_id == b.selected_representation_id and a.mapped_item_id == b.mapped_item_id and
        a.source_map_id == b.source_map_id and a.source_placement_id == b.source_placement_id and
        a.target_operator_id == b.target_operator_id and a.mapped_representation_id == b.mapped_representation_id and
        a.leaf_item_id == b.leaf_item_id and a.leaf_ordinal == b.leaf_ordinal;
}

// The reference is the reviewed original accumulation/triangulation producer.
// Compare actual readonly fields; finite normals alone do not bind shading.
fn referenceFields(allocator: std.mem.Allocator, mapped: *const mapping.ExtrudedWithVoids, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, unit_scale: f64) Error!bool {
    var reference = slab.referenceMesh(allocator, allocator, mapped) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return false;
    };
    defer reference.deinit();
    if (vertices.len / stride != reference.nv or indices.len != reference.tris.len) return false;
    for (0..reference.nv) |i| for (0..3) |axis| {
        if (@as(u32, @bitCast(vertices[stride * i + axis])) != @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, reference.verts[3 * i + axis]) * unit_scale))))) return false;
        if (stride == 6 and @as(u32, @bitCast(vertices[stride * i + 3 + axis])) != @as(u32, @bitCast(reference.norms[3 * i + axis]))) return false;
    };
    for (indices, reference.tris) |actual, expected| if (actual - vertex_offset != expected) return false;
    return true;
}

/// Every input slice is borrowed from the actual final output allocations.
/// `vertices` starts at geometry-local vertex zero, `indices` stays absolute.
pub fn verifyReported(
    allocator: std.mem.Allocator,
    file: *const parser.IfcFile,
    marker: Marker,
    vertices: []const f32,
    indices: []const u32,
    stride: usize,
    vertex_offset: u32,
    vertex_count: usize,
    matrix: []const f32,
    origin: [3]f64,
    unit_scale: f64,
    quality: ?geom.curve_quality.Resolved,
    cancellation: ?*const std.atomic.Value(u32),
    detail: ?*@import("diagnostics.zig").Detail,
    nominal: ?mapping.Mat4,
    strict: bool,
) Error!bool {
    if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
    if (matrix.len != 16 or (stride != 3 and stride != 6) or
        vertex_count == 0 or vertex_count > 2 * slab.max_points or vertices.len != vertex_count * stride or
        indices.len == 0 or indices.len > 3 * slab.max_triangles or indices.len % 3 != 0) return false;
    for (matrix) |value| if (!std.math.isFinite(value)) return false;
    if (matrix[3] != 0 or matrix[7] != 0 or matrix[11] != 0 or matrix[15] != 1) return false;
    for (origin) |value| if (!std.math.isFinite(value)) return false;
    // Includes real serialized normals when present. No synthetic normal data.
    for (vertices) |value| if (!std.math.isFinite(value)) return false;
    for (indices) |index| if (index < vertex_offset or index - vertex_offset >= vertex_count) return false;
    const scale = frame.explicitLengthScale(file, unit_scale) orelse return false;
    const product = file.byId(marker.product_id) orelse return false;
    const item = file.byId(marker.item_id) orelse return false;
    if (product.refIdAt(6) != marker.shape_id) return false;
    const selected = switch (marker.kind) {
        .axis_voided => direct: {
            if (marker.mapped_path != null) return false;
            break :direct try geom.directSourceSelection(allocator, file, product, item, marker.analytical) orelse return false;
        },
        .mapped_axis_voided => mapped_path: {
            const path = marker.mapped_path orelse return false;
            const current = try geom.mappedVoidedSelection(allocator, file, product, item, marker.analytical) orelse return false;
            if (!samePath(path, current.path) or !canonicalContext(file, current.selection.root_representation_id)) return false;
            break :mapped_path current.selection;
        },
    };
    if (selected.representation_id != marker.representation_id or !canonicalContext(file, selected.representation_id)) return false;
    const source_precision = frame.parsed(selected.precision) orelse return false;
    const declared = rounding.multiply(source_precision, scale).low;
    if (declared <= 0) return false;
    // A context can declare less than binary32 holds (Revit writes 1e-9 m), and the
    // rounding of the stored local coordinates is no defect. Distance from the
    // origin earns no allowance here, and strict keeps the declared precision.
    var stored: [3]f64 = .{ 0, 0, 0 };
    if (nominal) |placement| for (0..vertex_count) |i| for (0..3) |axis| for (0..3) |column| {
        stored[axis] = @max(stored[axis], @abs(placement.m[4 * axis + column] * vertices[i * stride + column]));
    };
    const precision = if (strict) declared else tolerance.absolute(declared, stored);
    const outer = frame.product(file, product) orelse return false;

    var issues: geom.diagnostics.Issues = .{};
    const mapped = (slab.mapForCapture(allocator, file, item, &issues, quality) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return false;
    }) orelse return false;
    defer mapped.deinit(allocator);
    if (issues.incomplete()) return false;
    var witness = (try slab.captureVoided(allocator, file, item, outer, &mapped)) orelse return false;
    defer witness.deinit(allocator);
    if (witness.source.len != vertex_count) return false;
    var source_error = witness.source_error;
    for (&source_error) |*value| value.* = rounding.multiply(frame.exact(value.*), scale).high;
    if (!@import("faceted_error.zig").within(source_error, precision)) return false;
    if (marker.kind == .mapped_axis_voided or mapped.inner_loops.len != 0) {
        // Reference-backed profiles retain local positions/normals. The actual linear
        // normal transform must be the authenticated signed-axis product frame.
        for (0..3) |row| for (0..3) |column| {
            if (matrix[4 * column + row] != @as(f32, @floatCast(outer.nominal.m[4 * row + column]))) return false;
        };
        if (!try referenceFields(allocator, &mapped, vertices, indices, stride, vertex_offset, unit_scale)) return false;
    }
    if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;

    // Apply the authenticated positive length scale once, then the actual f64
    // descriptor origin. Recompute one total source error from these boxes;
    // the early error is not added a second time.
    for (&witness.sweep) |*value| value.* *= unit_scale;
    witness.source_error = .{ 0, 0, 0 };
    for (witness.source, witness.boxes) |*source, *box| {
        for (0..3) |axis| {
            source[axis] = source[axis] * unit_scale - origin[axis];
            box[axis] = rounding.multiply(box[axis], scale);
            box[axis] = rounding.subtract(box[axis], frame.exact(origin[axis]));
            const error_box = rounding.subtract(box[axis], frame.exact(source[axis]));
            if (!std.math.isFinite(source[axis]) or !frame.finite(box[axis]) or !frame.finite(error_box)) return false;
            const magnitude = @max(@abs(error_box.low), @abs(error_box.high));
            witness.source_error[axis] = @max(witness.source_error[axis], std.math.nextAfter(f64, magnitude, std.math.inf(f64)));
        }
    }

    const possible = try allocator.alloc([3]rounding.Interval, vertex_count);
    defer allocator.free(possible);
    var upload_translation: [3]rounding.Interval = undefined;
    if (nominal) |placement| for (0..3) |axis| {
        upload_translation[axis] = rounding.subtract(rounding.multiply(frame.exact(placement.m[4 * axis + 3]), scale), frame.exact(origin[axis]));
    };
    const prior = rounding.displacement(.{ frame.exact(witness.source_error[0]), frame.exact(witness.source_error[1]), frame.exact(witness.source_error[2]) }, .{ 0, 0, 0 });
    for (possible, 0..) |*point, i| {
        const actual = [3]f32{ vertices[i * stride], vertices[i * stride + 1], vertices[i * stride + 2] };
        if (nominal) |placement| {
            // Isolate source -> uploaded positions from shader quantization.
            var uploaded: [3]rounding.Interval = undefined;
            for (0..3) |axis| {
                uploaded[axis] = upload_translation[axis];
                for (0..3) |column| uploaded[axis] = frame.add(uploaded[axis], rounding.multiply(frame.exact(placement.m[4 * axis + column]), frame.exact(actual[column])));
            }
            if (std.math.nextAfter(f64, rounding.displacement(uploaded, witness.source[i]) + prior, std.math.inf(f64)) > precision) return false;
        }
        for (0..3) |axis| {
            point[axis] = rounding.rowInterval(.{ matrix[axis], matrix[4 + axis], matrix[8 + axis], matrix[12 + axis] }, actual) orelse return false;
        }
    }
    var magnitude: [3]f64 = .{ 0, 0, 0 };
    for (witness.source) |point| for (0..3) |axis| {
        magnitude[axis] = @max(magnitude[axis], @abs(point[axis]));
    };
    const render_precision = if (nominal != null) tolerance.absolute(precision, magnitude) else precision;
    var ignored: @import("diagnostics.zig").Detail = .precision_loss;
    const proved = slab.verifyAxisSweepTopologyReported(allocator, &witness, indices, vertex_offset, possible, render_precision, detail orelse &ignored) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return false;
    };
    if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
    return proved;
}

/// The same selected source/domain witness, consumed by actual f64 text
/// positions in IFC units. No f32 instance matrix or automatic render origin
/// participates; the original source/context/unit restrictions are retained.
pub fn verifyText(allocator: std.mem.Allocator, file: *const parser.IfcFile, marker: Marker, mesh: @import("mesh.zig").Mesh, vertices: []const f64, quality: ?geom.curve_quality.Resolved) Error!bool {
    if (mesh.nv == 0 or mesh.nv > 2 * slab.max_points or mesh.tris.len > 3 * slab.max_triangles or vertices.len != @as(usize, mesh.nv) * 3) return false;
    const scale = @import("../units.zig").resolveLengthStrict(file) orelse return false;
    _ = frame.explicitLengthScale(file, scale) orelse return false;
    const product = file.byId(marker.product_id) orelse return false;
    const item = file.byId(marker.item_id) orelse return false;
    if (product.refIdAt(6) != marker.shape_id) return false;
    const selected = switch (marker.kind) {
        .axis_voided => direct: {
            if (marker.mapped_path != null) return false;
            break :direct try geom.directSourceSelection(allocator, file, product, item, marker.analytical) orelse return false;
        },
        .mapped_axis_voided => mapped_path: {
            const path = marker.mapped_path orelse return false;
            const current = try geom.mappedVoidedSelection(allocator, file, product, item, marker.analytical) orelse return false;
            if (!samePath(path, current.path) or !canonicalContext(file, current.selection.root_representation_id)) return false;
            break :mapped_path current.selection;
        },
    };
    if (selected.representation_id != marker.representation_id or !canonicalContext(file, selected.representation_id)) return false;
    const precision = (frame.parsed(selected.precision) orelse return false).low;
    const outer = frame.product(file, product) orelse return false;
    var issues: geom.diagnostics.Issues = .{};
    const mapped = (slab.mapForCapture(allocator, file, item, &issues, quality) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return false;
    }) orelse return false;
    defer mapped.deinit(allocator);
    if (issues.incomplete()) return false;
    var witness = (try slab.captureVoided(allocator, file, item, outer, &mapped)) orelse return false;
    defer witness.deinit(allocator);
    if (witness.source.len != mesh.nv) return false;
    if (marker.kind == .mapped_axis_voided or mapped.inner_loops.len != 0) {
        if (!try referenceFields(allocator, &mapped, mesh.verts, mesh.tris, 3, 0, 1)) return false;
    }
    const possible = try allocator.alloc([3]rounding.Interval, mesh.nv);
    defer allocator.free(possible);
    for (possible, 0..) |*p, i| for (0..3) |axis| {
        const coordinate = vertices[i * 3 + axis];
        if (!std.math.isFinite(coordinate)) return false;
        p[axis] = frame.exact(coordinate);
    };
    return slab.verifyAxisSweepTopology(allocator, &witness, mesh.tris, 0, possible, precision) catch |err| {
        try @import("errors.zig").propagateResource(err);
        return false;
    };
}
