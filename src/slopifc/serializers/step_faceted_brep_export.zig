//! Faceted B-Rep STEP exporter (AP203-compatible FACETED_BREP / FACE_SURFACE+PLANE).
//! Arc extrusions upgrade to CYLINDRICAL_SURFACE analytic B-Reps via `geom.AnalyticExtrude`.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const step_common = @import("step_export_common.zig");
const step_presentation = @import("step_presentation.zig");
const tess = @import("tess.zig");
const geom = host.geom;
const mesh_faces = host.mesh_faces;
const vec = host.vec;
const units = host.units;
const Mesh = host.mesh.Mesh;
const IfcFile = common.IfcFile;

/// Part 21 REAL: shortest decimal + trailing '.' for whole values.
const StepReal = struct {
    v: f64,
    pub fn format(self: StepReal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        const s = std.fmt.float.render(&buf, self.v, .{ .mode = .decimal }) catch unreachable;
        try w.writeAll(s);
        if (std.mem.indexOfScalar(u8, s, '.') == null) try w.writeByte('.');
    }
};

fn sr(v: f64) StepReal {
    return .{ .v = v };
}

/// Write the IFC file's geometry as a faceted-B-Rep shape representation.
/// Geometry resolution is shared with OBJ/DXF/tessellated-STEP; this writer
/// only differs in how each resolved mesh is serialized.
pub fn write(
    file: *IfcFile,
    w: *std.Io.Writer,
    geom_opts: common.ConvertGeomOptions,
) !common.ExportStats {
    var prepared = try tess.PreparedGeometry.init(file, geom_opts, true, .collect, geom.targetAllocator());
    defer prepared.deinit();
    return writePreparedImpl(file, w, geom_opts, &prepared, false);
}

pub fn writePrepared(file: *IfcFile, w: *std.Io.Writer, geom_opts: common.ConvertGeomOptions, prepared: *tess.PreparedGeometry) !common.ExportStats {
    return writePreparedImpl(file, w, geom_opts, prepared, true);
}

fn writePreparedImpl(file: *IfcFile, w: *std.Io.Writer, geom_opts: common.ConvertGeomOptions, prepared: *tess.PreparedGeometry, stop_on_reject: bool) !common.ExportStats {
    const a = prepared.allocator();

    // Shared preparation already accounts for excluded/partial products.
    // Format-specific shell/triangle validation below still applies.

    if (prepared.bare_solid_ids.len != prepared.bare_meshes.len) {
        if (geom_opts.diagnostics) |report| report.fatal(.invalid_geometry);
        return error.IncompleteGeometry;
    }

    const length_unit = units.resolveLength(file);
    const coordinate_scale: f64 = if (length_unit.direct_si_prefix != null) 1 else length_unit.scale_to_metres;
    try prepared.validateCoordinateScale(@floatCast(coordinate_scale));

    // Probe every candidate before writing. A single unrepresentable item
    // requires a complete tessellated fallback, not a partial B-Rep export.
    const owned = prepared.preparation.allocator;
    // Candidate tables end with this attempt, even on tessellated fallback.
    var tables = std.heap.ArenaAllocator.init(owned);
    defer tables.deinit();
    const representable = try tables.allocator().alloc(?[]?PreparedSolid, prepared.exportable.len);
    @memset(representable, null);
    const bare_prepared = try tables.allocator().alloc(?PreparedBrep, prepared.bare_meshes.len);
    @memset(bare_prepared, null);
    defer {
        for (representable) |maybe_kinds| if (maybe_kinds) |kinds| {
            for (kinds) |maybe_solid| if (maybe_solid) |solid| {
                var value = solid;
                value.deinit(owned);
            };
        };
        for (bare_prepared) |maybe_brep| if (maybe_brep) |brep| {
            var value = brep;
            value.deinit(owned);
        };
    }
    var solid_arena = std.heap.ArenaAllocator.init(prepared.preparation.allocator);
    defer solid_arena.deinit();
    const solid_alloc = solid_arena.allocator();
    var representation_count: usize = 0;
    var rejected = false;
    preflight: {
        for (0..prepared.exportable.len) |ordinal| {
            const groups = prepared.productGroups(ordinal) orelse continue;
            const kinds = try tables.allocator().alloc(?PreparedSolid, groups.len);
            @memset(kinds, null);
            representable[ordinal] = kinds;
            for (groups, 0..) |*group, group_index| {
                if (group.mesh.nv == 0 or group.mesh.nt == 0) continue;
                kinds[group_index] = if (prepared.isLocal(ordinal)) local: {
                    var expanded = try tess.expandedMesh(solid_alloc, group.*);
                    defer expanded.deinit();
                    const value = .{ .mesh = expanded, .analytic_extrude = group.analytic_extrude };
                    break :local try prepareSolid(owned, solid_alloc, &value, coordinate_scale);
                } else try prepareSolid(owned, solid_alloc, group, coordinate_scale);
                if (kinds[group_index] != null) representation_count += 1 else rejected = true;
                _ = solid_arena.reset(.{ .retain_with_limit = 512 * 1024 });
                if (rejected and stop_on_reject) break :preflight;
            }
        }
        for (prepared.bare_meshes, 0..) |*item, i| {
            bare_prepared[i] = try prepareBrepSolid(owned, solid_alloc, &item.mesh, coordinate_scale);
            if (bare_prepared[i] != null) representation_count += 1 else rejected = true;
            _ = solid_arena.reset(.{ .retain_with_limit = 512 * 1024 });
            if (rejected and stop_on_reject) break :preflight;
        }
    }
    if (representation_count == 0 or rejected) {
        // A rejected item makes conversion fall back for the *whole* model.
        // In particular an analytic item can have a valid B-Rep candidate but
        // an already-collapsed f32 mesh. Do not silently lose it in that walk.
        try tess.checkGroups(prepared, solid_alloc, coordinate_scale, checkFallbackGroup);
        for (prepared.bare_meshes) |*item| {
            if (!meshCanRepresentFallback(&item.mesh, true)) return error.CollapsedTessellatedGeometry;
        }
        if (representation_count == 0) return error.NoGeometryToExport;
        return error.UnrepresentableBrepGeometry;
    }

    var stats: common.ExportStats = .{ .attempted = prepared.exportable.len + prepared.bare_meshes.len };
    var skips = common.SkipTally.init(a, file);
    defer skips.deinit();
    for (prepared.exportable, 0..) |i, ordinal| {
        const inst = file.instanceAt(i);
        if (prepared.productGroups(ordinal) != null) {
            stats.exported += 1;
            skips.recordExported(inst);
        } else {
            stats.skipped += 1;
            if (prepared.outcomes[ordinal] == .empty_geometry) skips.recordEmpty() else skips.recordSkipped(inst);
        }
    }
    // Bare fallback accounting remains candidate-based, matching the STEP
    // exporters' established contract.
    stats.exported += prepared.bare_meshes.len;
    stats.skips = skips.summary();

    var presentation = try step_presentation.Presentation.init(a, file);
    defer presentation.deinit();

    try step_common.writeHeader(w, step_common.faceted_brep);
    try step_common.writeProductScaffold(w, step_common.faceted_brep, length_unit.direct_si_prefix orelse "$");

    var next_id: usize = 14;
    // Faceted vs analytic solids need separate shape representations.
    var faceted_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer faceted_ids.deinit(a);
    var advanced_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer advanced_ids.deinit(a);

    for (prepared.exportable, 0..) |i, ordinal| {
        const groups = prepared.productGroups(ordinal) orelse continue;
        const kinds = representable[ordinal].?;
        const inst = file.instanceAt(i);
        const multi = step_presentation.eligibleItemCount(groups) > 1;
        for (groups, 0..) |*group, group_index| {
            var kind = kinds[group_index] orelse continue;
            kinds[group_index] = null;
            defer kind.deinit(owned);
            // IDs and labels survive the solid. Point/edge maps do not.
            defer _ = solid_arena.reset(.{ .retain_with_limit = 512 * 1024 });
            const label = try step_presentation.buildProductLabel(a, inst, group.item_id, multi);
            const brep_id = switch (kind) {
                .analytic => (try writeAnalyticBrepSolid(solid_alloc, w, label, group.analytic_extrude.?, coordinate_scale, &next_id)) orelse return error.UnrepresentableBrepGeometry,
                .faceted => |faceted| if (faceted.faces.len == 0 and prepared.isLocal(ordinal)) local: {
                    var expanded = try tess.expandedMesh(solid_alloc, group.*);
                    defer expanded.deinit();
                    break :local try writePreparedBrepSolid(solid_alloc, w, label, &expanded, coordinate_scale, &next_id, faceted);
                } else try writePreparedBrepSolid(solid_alloc, w, label, &group.mesh, coordinate_scale, &next_id, faceted),
            };
            switch (kind) {
                .analytic => try advanced_ids.append(a, brep_id),
                .faceted => try faceted_ids.append(a, brep_id),
            }
            try presentation.addProduct(file, inst, group.item_id, brep_id, label);
        }
    }
    for (prepared.bare_meshes, 0..) |*item, i| {
        const label = try a.print("IFCEXTRUDEDAREASOLID_{d}", .{item.solid_id});
        var solid = bare_prepared[i].?;
        bare_prepared[i] = null;
        defer solid.deinit(owned);
        defer _ = solid_arena.reset(.{ .retain_with_limit = 512 * 1024 });
        const brep_id = try writePreparedBrepSolid(solid_alloc, w, label, &item.mesh, coordinate_scale, &next_id, solid);
        try faceted_ids.append(a, brep_id);
        try presentation.addBare(file, item.solid_id, brep_id);
    }

    std.debug.assert(faceted_ids.items.len != 0 or advanced_ids.items.len != 0);

    // Multi-representation: readers import the union.
    if (faceted_ids.items.len != 0) {
        const representation_id = step_presentation.takeId(&next_id);
        try w.print("#{d}=FACETED_BREP_SHAPE_REPRESENTATION('IFC geometry',(", .{representation_id});
        for (faceted_ids.items, 0..) |id, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("#{d}", .{id});
        }
        try w.writeAll("),#13);\n");
        const shape_definition_id = step_presentation.takeId(&next_id);
        try w.print("#{d}=SHAPE_DEFINITION_REPRESENTATION(#8,#{d});\n", .{ shape_definition_id, representation_id });
    }
    if (advanced_ids.items.len != 0) {
        const representation_id = step_presentation.takeId(&next_id);
        try w.print("#{d}=ADVANCED_BREP_SHAPE_REPRESENTATION('IFC analytic geometry',(", .{representation_id});
        for (advanced_ids.items, 0..) |id, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("#{d}", .{id});
        }
        try w.writeAll("),#13);\n");
        const shape_definition_id = step_presentation.takeId(&next_id);
        try w.print("#{d}=SHAPE_DEFINITION_REPRESENTATION(#8,#{d});\n", .{ shape_definition_id, representation_id });
    }
    try presentation.emit(w, &next_id);
    const category_id = step_presentation.takeId(&next_id);
    try w.print("#{d}=PRODUCT_RELATED_PRODUCT_CATEGORY('part',$,(#4));\n", .{category_id});
    try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

    try common.checkCoordinateRefusals(prepared.coordinate_failures, geom_opts);
    return stats;
}

/// One group of the whole-model fallback check (`tess.checkGroups`).
fn checkFallbackGroup(placement: *tess.PlacementScratch, heap: std.mem.Allocator, local: bool, group: tess.ItemMesh, _: f64) tess.GroupCheckError!void {
    if (local) {
        var expanded = try placement.expand(heap, group);
        defer expanded.deinit();
        if (!meshCanRepresentFallback(&expanded, group.analytic_extrude != null)) return error.CollapsedTessellatedGeometry;
    } else if (!meshCanRepresentFallback(&group.mesh, group.analytic_extrude != null)) return error.CollapsedTessellatedGeometry;
}

const SolidKind = enum { analytic, faceted };
const PreparedSolid = union(SolidKind) {
    analytic,
    faceted: PreparedBrep,

    fn deinit(self: *PreparedSolid, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .analytic => {},
            .faceted => |*faceted| faceted.deinit(allocator),
        }
    }
};

fn prepareSolid(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    group: anytype,
    coordinate_scale: f64,
) !?PreparedSolid {
    if (group.mesh.nv == 0 or group.mesh.nt == 0) return null;
    var buffer: [1024]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&buffer);
    var next_id: usize = 1;
    if (group.analytic_extrude) |analytic| {
        if (try writeAnalyticBrepSolid(scratch, &discarding.writer, "probe", analytic, coordinate_scale, &next_id) != null)
            return .analytic;
    }
    const faceted = (try prepareBrepSolid(allocator, scratch, &group.mesh, coordinate_scale)) orelse return null;
    return .{ .faceted = faceted };
}

/// Check the f32 mesh before asking the AP242 writer to serialize it. The
/// latter must also check its final scaled coordinates: a distinct triangle
/// can collapse during unit conversion or serialization.
fn meshCanRepresentFallback(mesh: anytype, require_volume: bool) bool {
    if (mesh.nv == 0 or mesh.nt == 0) return false;
    const origin = meshPoint(mesh, mesh.tris[0]);
    var volume6: f64 = 0;
    for (0..mesh.nt) |ti| {
        const offset = ti * 3;
        const p = meshPoint(mesh, mesh.tris[offset]);
        const q = meshPoint(mesh, mesh.tris[offset + 1]);
        const r = meshPoint(mesh, mesh.tris[offset + 2]);
        const cross = vec.cross(vec.sub(q, p), vec.sub(r, p));
        const area2 = vec.dot(cross, cross);
        if (!std.math.isFinite(area2) or area2 == 0) return false;
        if (require_volume) {
            volume6 += vec.dot(vec.sub(p, origin), vec.cross(vec.sub(q, origin), vec.sub(r, origin)));
        }
    }
    return !require_volume or (std.math.isFinite(volume6) and volume6 != 0);
}

test "faceted B-Rep rejects open, inconsistently oriented, and non-manifold shells before output" {
    const a = std.testing.allocator;
    const verts = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    const norms: [12]f32 = @splat(0);
    const cases = [_][]const u32{
        &.{ 0, 1, 2 }, // one open, nondegenerate face
        &.{ 0, 1, 2, 0, 1, 3, 1, 2, 3, 2, 0, 3 }, // one face wound backwards
        &.{ 0, 2, 1, 0, 1, 3, 1, 2, 3, 2, 0, 3, 0, 2, 1 }, // third use of an edge
    };
    for (cases) |tris| {
        var mesh = try Mesh.initCopy(a, &verts, &norms, tris);
        defer mesh.deinit();
        try mesh.validateForExport();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var next_id: usize = 14;
        try std.testing.expectEqual(@as(?usize, null), try writeBrepSolid(a, &out.writer, "invalid", &mesh, 1, &next_id));
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
        try std.testing.expectEqual(@as(usize, 14), next_id);
    }
    const two_vertices = [_]f32{
        0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1,
        3, 0, 0, 4, 0, 0, 3, 1, 0, 3, 0, 1,
    };
    const two_normals: [24]f32 = @splat(0);
    const two_shells = [_]u32{
        0, 2, 1, 0, 1, 3, 1, 2, 3, 2, 0, 3,
        4, 6, 5, 4, 5, 7, 5, 6, 7, 6, 4, 7,
    };
    var disconnected = try Mesh.initCopy(a, &two_vertices, &two_normals, &two_shells);
    defer disconnected.deinit();
    try std.testing.expectEqual(@as(?bool, null), try meshShellOrientation(a, &disconnected, 1));
}

// Read the emitted entity graph rather than checking the reconstruction's
// internal normals. This also detects loss of precision while writing STEP.
fn stepReferences(a: std.mem.Allocator, text: []const u8) ![]usize {
    var refs: std.ArrayListUnmanaged(usize) = .empty;
    errdefer refs.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '#') continue;
        const start = i + 1;
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
        if (end == start) return error.InvalidStepTestEntity;
        try refs.append(a, try std.fmt.parseUnsigned(usize, text[start..end], 10));
        i = end - 1;
    }
    return refs.toOwnedSlice(a);
}

fn stepVector(text: []const u8) !mesh_faces.Point3 {
    const start = (std.mem.indexOf(u8, text, "('',(") orelse return error.InvalidStepTestEntity) + 5;
    const end = std.mem.indexOfPos(u8, text, start, ")") orelse return error.InvalidStepTestEntity;
    var parts = std.mem.splitScalar(u8, text[start..end], ',');
    const x = try std.fmt.parseFloat(f64, parts.next() orelse return error.InvalidStepTestEntity);
    const y = try std.fmt.parseFloat(f64, parts.next() orelse return error.InvalidStepTestEntity);
    const z = try std.fmt.parseFloat(f64, parts.next() orelse return error.InvalidStepTestEntity);
    if (parts.next() != null) return error.InvalidStepTestEntity;
    return .{ x, y, z };
}

/// Quantized point key for dedup across face loops (f32 round-trip tolerance).
const PointKey = [3]u64;
const point_tolerance: f64 = 1e-4;

// Keep the rounded bins as floating-point bits. Finite mesh coordinates can
// exceed the i64 range after division by the tolerance (about 9.2e14).
fn quantizeScalar(value: f64, tolerance: f64) u64 {
    const rounded = @round(value / tolerance);
    return @bitCast(if (rounded == 0) @as(f64, 0) else rounded);
}

fn quantizePoint(p: mesh_faces.Point3, coordinate_scale: f64) PointKey {
    const scaled = scaledPoint(p, coordinate_scale);
    return .{
        quantizeScalar(scaled[0], point_tolerance),
        quantizeScalar(scaled[1], point_tolerance),
        quantizeScalar(scaled[2], point_tolerance),
    };
}

// Preserve the resolved f64 unit scale and use the same scaled coordinates
// for topology checks and STEP output. Plane preflight accounts for rounding.
fn scaledPoint(p: mesh_faces.Point3, coordinate_scale: f64) mesh_faces.Point3 {
    return .{
        p[0] * coordinate_scale,
        p[1] * coordinate_scale,
        p[2] * coordinate_scale,
    };
}

fn meshPoint(mesh: anytype, index: u32) mesh_faces.Point3 {
    const i: usize = @as(usize, index) * 3;
    return .{ mesh.verts[i], mesh.verts[i + 1], mesh.verts[i + 2] };
}

fn rootOf(parent: []usize, index: usize) usize {
    var root = index;
    while (parent[root] != root) root = parent[root];
    var current = index;
    while (parent[current] != root) {
        const next = parent[current];
        parent[current] = root;
        current = next;
    }
    return root;
}

fn join(parent: []usize, first: usize, second: usize) void {
    const a_root = rootOf(parent, first);
    const b_root = rootOf(parent, second);
    if (a_root != b_root) parent[a_root] = b_root;
}

const TriangleEdge = struct {
    triangle: usize,
    corner: usize,
    start: u32,
    paired: bool = false,
};

/// Check the topology in the same coordinate bins used for STEP points.
/// A single shell must have exactly two oppositely directed uses of every
/// edge, one connected face component, and one fan around each vertex.
/// The optional result is true for outward winding, false for inward winding.
fn meshShellOrientation(a: std.mem.Allocator, mesh: anytype, coordinate_scale: f64) !?bool {
    if (mesh.nt == 0 or mesh.nv == 0) return null;
    const vertex_ids = try a.alloc(u32, mesh.nv);
    defer a.free(vertex_ids);
    @memset(vertex_ids, std.math.maxInt(u32));
    const Vertex = struct { id: u32, point: mesh_faces.Point3 };
    var points = std.AutoHashMap(PointKey, Vertex).init(a);
    defer points.deinit();
    for (mesh.tris) |i| {
        if (vertex_ids[i] != std.math.maxInt(u32)) continue;
        const source_point = meshPoint(mesh, i);
        const point = scaledPoint(source_point, coordinate_scale);
        const entry = try points.getOrPut(quantizePoint(source_point, coordinate_scale));
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .id = i, .point = point };
        } else if (!std.mem.eql(f64, &entry.value_ptr.point, &point)) {
            // Deduplication would otherwise silently move one of the vertices.
            return null;
        }
        vertex_ids[i] = entry.value_ptr.id;
    }

    const triangles = try a.alloc(usize, mesh.nt);
    defer a.free(triangles);
    for (triangles, 0..) |*parent, i| parent.* = i;
    const corners = try a.alloc(usize, mesh.tris.len);
    defer a.free(corners);
    for (corners, 0..) |*parent, i| parent.* = i;
    var edges = std.AutoHashMap([2]u32, TriangleEdge).init(a);
    defer edges.deinit();
    const origin = scaledPoint(meshPoint(mesh, mesh.tris[0]), coordinate_scale);
    var volume6: f64 = 0;
    for (0..mesh.nt) |ti| {
        const offset = ti * 3;
        const p = [3]mesh_faces.Point3{
            scaledPoint(meshPoint(mesh, mesh.tris[offset]), coordinate_scale),
            scaledPoint(meshPoint(mesh, mesh.tris[offset + 1]), coordinate_scale),
            scaledPoint(meshPoint(mesh, mesh.tris[offset + 2]), coordinate_scale),
        };
        if (vec.normalize(vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))) == null) return null;
        volume6 += vec.dot(vec.sub(p[0], origin), vec.cross(vec.sub(p[1], origin), vec.sub(p[2], origin)));
        for (0..3) |j| {
            const start = vertex_ids[mesh.tris[offset + j]];
            const end = vertex_ids[mesh.tris[offset + (j + 1) % 3]];
            if (start == end) return null;
            const key: [2]u32 = if (start < end) .{ start, end } else .{ end, start };
            const entry = try edges.getOrPut(key);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .triangle = ti, .corner = offset + j, .start = start };
            } else {
                const previous = entry.value_ptr;
                if (previous.paired or previous.start != end) return null;
                previous.paired = true;
                join(triangles, previous.triangle, ti);
                const previous_end = (previous.corner / 3) * 3 + (previous.corner % 3 + 1) % 3;
                join(corners, previous.corner, offset + (j + 1) % 3);
                join(corners, previous_end, offset + j);
            }
        }
    }
    var edge_it = edges.valueIterator();
    while (edge_it.next()) |edge| if (!edge.paired) return null;
    const triangle_root = rootOf(triangles, 0);
    for (1..triangles.len) |i| if (rootOf(triangles, i) != triangle_root) return null;

    const vertex_fans = try a.alloc(usize, mesh.nv);
    defer a.free(vertex_fans);
    @memset(vertex_fans, std.math.maxInt(usize));
    for (mesh.tris, 0..) |index, corner| {
        const vertex = vertex_ids[index];
        const fan = rootOf(corners, corner);
        if (vertex_fans[vertex] == std.math.maxInt(usize)) {
            vertex_fans[vertex] = fan;
        } else if (vertex_fans[vertex] != fan) return null;
    }
    if (!std.math.isFinite(volume6) or volume6 == 0) return null;
    return volume6 > 0;
}

const FaceEdge = struct { face: usize, start: usize, paired: bool = false };

// Use local displacements rather than Newell's world-coordinate sums, which
// can lose the normal when a small face is translated far from the origin.
fn loopNormal(loop: []const mesh_faces.Point3) ?Vec3 {
    if (loop.len < 3) return null;
    var normal: Vec3 = .{ 0, 0, 0 };
    const origin = loop[0];
    for (1..loop.len - 1) |i| {
        normal = vec.add(normal, vec.cross(vec.sub(loop[i], origin), vec.sub(loop[i + 1], origin)));
    }
    return vec.normalize(normal);
}

// Match the STEP representation context's distance uncertainty. Besides the
// computed residual, reserve a conservative f64 rounding budget for the
// written coordinates and direction. If that budget alone is too large, a
// tessellated fallback is safer than asserting an unreliable B-Rep plane.
fn facePointsOnPlane(outer: []const mesh_faces.Point3, holes: []const []mesh_faces.Point3, coordinate_scale: f64) bool {
    return facePointsOnSelectedPlane(outer, holes, coordinate_scale, null);
}

fn facePointsOnSelectedPlane(outer: []const mesh_faces.Point3, holes: []const []mesh_faces.Point3, coordinate_scale: f64, plane: ?mesh_faces.FacePlane) bool {
    const normal = if (plane) |p| p.normal else loopNormal(outer) orelse return false;
    const origin = scaledPoint(if (plane) |p| p.origin else outer[0], coordinate_scale);
    const tolerance = 1e-7;
    const fp_epsilon = std.math.floatEps(f64);
    for (0..holes.len + 1) |li| {
        const loop = if (li == 0) outer else holes[li - 1];
        for (loop) |source| {
            const point = scaledPoint(source, coordinate_scale);
            const displacement = vec.sub(point, origin);
            var roundoff: f64 = 0;
            for (0..3) |axis| {
                roundoff += 2 * fp_epsilon * @abs(normal[axis]) * (@abs(point[axis]) + @abs(origin[axis]));
                roundoff += 4 * fp_epsilon * @abs(displacement[axis]);
            }
            const residual = @abs(vec.dot(normal, displacement));
            if (!std.math.isFinite(residual + roundoff) or residual + roundoff > tolerance) return false;
        }
    }
    return true;
}

/// Reconstruction can simplify neighboring boundaries differently. Only use
/// the merged faces when their emitted loops still form one closed shell;
/// otherwise the original validated triangles retain all boundary vertices.
fn facesFormClosedShell(a: std.mem.Allocator, faces: []const mesh_faces.Face, coordinate_scale: f64) !bool {
    if (faces.len == 0) return false;
    const parents = try a.alloc(usize, faces.len);
    defer a.free(parents);
    for (parents, 0..) |*parent, i| parent.* = i;
    var points = std.AutoHashMap(PointKey, usize).init(a);
    defer points.deinit();
    var edges = std.AutoHashMap([2]usize, FaceEdge).init(a);
    defer edges.deinit();
    for (faces, 0..) |face, fi| {
        if (!facePointsOnSelectedPlane(face.outer, face.holes, coordinate_scale, face.plane)) return false;
        const normal = if (face.plane) |p| p.normal else loopNormal(face.outer) orelse return false;
        for (face.holes) |hole| {
            const hole_normal = loopNormal(hole) orelse return false;
            if (vec.dot(normal, hole_normal) >= 0) return false;
        }
        // Include the outer loop followed by all holes in the same edge map.
        for (0..face.holes.len + 1) |li| {
            const loop = if (li == 0) face.outer else face.holes[li - 1];
            if (loop.len < 3) return false;
            for (loop, 0..) |p, i| {
                const p_key = quantizePoint(p, coordinate_scale);
                const q_key = quantizePoint(loop[(i + 1) % loop.len], coordinate_scale);
                const p_entry = try points.getOrPut(p_key);
                if (!p_entry.found_existing) p_entry.value_ptr.* = points.count() - 1;
                const start = p_entry.value_ptr.*;
                const q_entry = try points.getOrPut(q_key);
                if (!q_entry.found_existing) q_entry.value_ptr.* = points.count() - 1;
                const end = q_entry.value_ptr.*;
                if (start == end) return false;
                const key: [2]usize = if (start < end) .{ start, end } else .{ end, start };
                const edge = try edges.getOrPut(key);
                if (!edge.found_existing) {
                    edge.value_ptr.* = .{ .face = fi, .start = start };
                } else {
                    if (edge.value_ptr.paired or edge.value_ptr.start != end) return false;
                    edge.value_ptr.paired = true;
                    join(parents, edge.value_ptr.face, fi);
                }
            }
        }
    }
    var edge_it = edges.valueIterator();
    while (edge_it.next()) |edge| if (!edge.paired) return false;
    const root = rootOf(parents, 0);
    for (1..parents.len) |i| if (rootOf(parents, i) != root) return false;
    return true;
}

fn quantizeDirection(d: Vec3) PointKey {
    return .{
        @bitCast(if (d[0] == 0) @as(f64, 0) else d[0]),
        @bitCast(if (d[1] == 0) @as(f64, 0) else d[1]),
        @bitCast(if (d[2] == 0) @as(f64, 0) else d[2]),
    };
}

/// Emit a `DIRECTION` for `d` if not already seen this solid (axis-aligned
/// models reuse a handful of normals across thousands of faces).
fn getOrCreateDirection(
    w: *std.Io.Writer,
    dir_ids: *std.AutoHashMap(PointKey, usize),
    d: Vec3,
    next_id: *usize,
) !usize {
    const entry = try dir_ids.getOrPut(quantizeDirection(d));
    if (entry.found_existing) return entry.value_ptr.*;
    const id = next_id.*;
    next_id.* += 1;
    entry.value_ptr.* = id;
    try w.print("#{d}=DIRECTION('',({f},{f},{f}));\n", .{ id, sr(d[0]), sr(d[1]), sr(d[2]) });
    return id;
}

const PreparedBrep = struct {
    reverse: bool,
    faces: []mesh_faces.Face = &.{},
    holes: [][]mesh_faces.Point3 = &.{},
    points: []mesh_faces.Point3 = &.{},

    fn deinit(self: *PreparedBrep, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.holes);
        allocator.free(self.faces);
        self.* = undefined;
    }

    // The loops outlive the per-solid arena. Pack the accepted boundaries
    // into flat arrays instead of retaining a heap allocation per polygon.
    fn retain(allocator: std.mem.Allocator, faces: []const mesh_faces.Face, reverse: bool) !PreparedBrep {
        var holes: usize = 0;
        var points: usize = 0;
        for (faces) |face| {
            holes += face.holes.len;
            points += face.outer.len;
            for (face.holes) |hole| points += hole.len;
        }
        var result: PreparedBrep = .{ .reverse = reverse };
        errdefer result.deinit(allocator);
        result.faces = try allocator.alloc(mesh_faces.Face, faces.len);
        result.holes = try allocator.alloc([]mesh_faces.Point3, holes);
        result.points = try allocator.alloc(mesh_faces.Point3, points);
        var remaining_holes = result.holes;
        var remaining_points = result.points;
        for (faces, result.faces) |face, *copy| {
            copy.* = .{
                .plane = face.plane,
                .outer = remaining_points[0..face.outer.len],
                .holes = remaining_holes[0..face.holes.len],
            };
            @memcpy(copy.outer, face.outer);
            remaining_points = remaining_points[face.outer.len..];
            remaining_holes = remaining_holes[face.holes.len..];
            for (face.holes, copy.holes) |hole, *target| {
                target.* = remaining_points[0..hole.len];
                @memcpy(target.*, hole);
                remaining_points = remaining_points[hole.len..];
            }
        }
        return result;
    }
};

test "retained STEP boundaries survive scratch reuse and partial allocation failure" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var outer = [_]mesh_faces.Point3{ .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 0, 4, 0 } };
            var inner = [_]mesh_faces.Point3{ .{ 1, 1, 0 }, .{ 1, 2, 0 }, .{ 2, 1, 0 } };
            var holes = [_][]mesh_faces.Point3{&inner};
            const faces = [_]mesh_faces.Face{
                .{ .outer = &outer, .holes = &holes, .plane = .{ .origin = .{ 0, 0, 0 }, .normal = .{ 0, 0, 1 } } },
                .{ .outer = &inner, .holes = &.{} },
            };
            var saved = try PreparedBrep.retain(a, &faces, true);
            defer saved.deinit(a);
            outer[1][0] = 9;
            inner[2][0] = 7;
            holes[0] = &outer;
            try std.testing.expectEqual(4, saved.faces[0].outer[1][0]);
            try std.testing.expectEqual(2, saved.faces[0].holes[0][2][0]);
            try std.testing.expectEqual(2, saved.faces[1].outer[2][0]);
            try std.testing.expectEqual(0, saved.faces[1].holes.len);
            try std.testing.expect(saved.reverse and saved.faces[0].plane.?.normal[2] == 1);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

fn prepareBrepSolid(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    mesh: anytype,
    coordinate_scale: f64,
) !?PreparedBrep {
    const outward_winding = (try meshShellOrientation(scratch, mesh, coordinate_scale)) orelse return null;
    const faces = try mesh_faces.extractPlanarFacesWithin(scratch, scratch, mesh.*, coordinate_scale, 1e-7);
    defer mesh_faces.freeFaces(scratch, faces);
    // When no triangles merged the mesh already holds all the boundaries.
    if (faces.len != mesh.nt and try facesFormClosedShell(scratch, faces, coordinate_scale))
        return try PreparedBrep.retain(allocator, faces, !outward_winding);

    // Check before emitting anything. If even a triangle cannot be written
    // with a reliable plane, preflight selects the tessellated exporter.
    for (0..mesh.nt) |ti| {
        const offset = ti * 3;
        const triangle = [3]mesh_faces.Point3{
            meshPoint(mesh, mesh.tris[offset]),
            meshPoint(mesh, mesh.tris[offset + 1]),
            meshPoint(mesh, mesh.tris[offset + 2]),
        };
        if (!facePointsOnPlane(&triangle, &.{}, coordinate_scale)) return null;
    }
    return .{ .reverse = !outward_winding };
}

/// Reconstruct planar faces as FACETED_BREP. Each face needs an explicit PLANE
/// (geometry-less FACE is skipped by OpenCascade importers).
fn writeBrepSolid(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    mesh: anytype,
    coordinate_scale: f64,
    next_id: *usize,
) !?usize {
    var prepared = (try prepareBrepSolid(a, a, mesh, coordinate_scale)) orelse return null;
    defer prepared.deinit(a);
    return try writePreparedBrepSolid(a, w, name, mesh, coordinate_scale, next_id, prepared);
}

fn writePreparedBrepSolid(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    mesh: anytype,
    coordinate_scale: f64,
    next_id: *usize,
    prepared: PreparedBrep,
) !usize {
    var chunk: tess.ChunkWriter = .{ .w = w };
    var point_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer point_ids.deinit();
    var dir_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer dir_ids.deinit();
    var face_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer face_ids.deinit(a);

    if (prepared.faces.len != 0) {
        for (prepared.faces) |face| {
            try face_ids.append(a, try writeBrepFace(a, w, &chunk, &point_ids, &dir_ids, face.outer, face.holes, face.plane, prepared.reverse, coordinate_scale, next_id));
        }
    } else {
        for (0..mesh.nt) |ti| {
            const offset = ti * 3;
            const triangle = [3]mesh_faces.Point3{
                meshPoint(mesh, mesh.tris[offset]),
                meshPoint(mesh, mesh.tris[offset + 1]),
                meshPoint(mesh, mesh.tris[offset + 2]),
            };
            try face_ids.append(a, try writeBrepFace(a, w, &chunk, &point_ids, &dir_ids, &triangle, &.{}, null, prepared.reverse, coordinate_scale, next_id));
        }
    }

    const shell_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CLOSED_SHELL(", .{shell_id});
    try common.writeStepString(w, name);
    try w.writeAll(",(");
    for (face_ids.items, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
    try w.writeAll("));\n");

    const brep_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACETED_BREP(", .{brep_id});
    try common.writeStepString(w, name);
    try w.print(",#{d});\n", .{shell_id});
    return brep_id;
}

fn writeBrepFace(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    dir_ids: *std.AutoHashMap(PointKey, usize),
    outer: []const mesh_faces.Point3,
    holes: []const []mesh_faces.Point3,
    plane: ?mesh_faces.FacePlane,
    reverse: bool,
    coordinate_scale: f64,
    next_id: *usize,
) !usize {
    const normal = if (plane) |p| p.normal else loopNormal(outer) orelse return error.UnrepresentableBrepGeometry;
    const outward = if (reverse) vec.scale(normal, -1) else normal;
    const outer_loop_id = try writePolyLoop(a, w, chunk, point_ids, outer, reverse, coordinate_scale, next_id);
    const outer_bound_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACE_OUTER_BOUND('',#{d},.T.);\n", .{ outer_bound_id, outer_loop_id });

    var bound_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer bound_ids.deinit(a);
    try bound_ids.append(a, outer_bound_id);
    for (holes) |hole| {
        const loop_id = try writePolyLoop(a, w, chunk, point_ids, hole, reverse, coordinate_scale, next_id);
        const bound_id = next_id.*;
        next_id.* += 1;
        try w.print("#{d}=FACE_BOUND('',#{d},.T.);\n", .{ bound_id, loop_id });
        try bound_ids.append(a, bound_id);
    }
    var origin_id: ?usize = null;
    if (plane) |p| {
        for (outer) |point| {
            if (std.mem.eql(f64, &point, &p.origin)) {
                origin_id = try getOrCreatePoint(a, w, chunk, point_ids, point, coordinate_scale, next_id);
                break;
            }
        }
        if (origin_id == null) {
            // A fitted origin can fall in the same coarse point bin as a loop
            // vertex. It must not be replaced by that vertex's point ID.
            try chunk.flush();
            origin_id = next_id.*;
            next_id.* += 1;
            const origin = scaledPoint(p.origin, coordinate_scale);
            try w.print("#{d}=CARTESIAN_POINT('',({f},{f},{f}));\n", .{ origin_id.?, sr(origin[0]), sr(origin[1]), sr(origin[2]) });
        }
    } else {
        origin_id = try getOrCreatePoint(a, w, chunk, point_ids, outer[0], coordinate_scale, next_id);
    }
    const z_id = try getOrCreateDirection(w, dir_ids, outward, next_id);
    const placement_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=AXIS2_PLACEMENT_3D('',#{d},#{d},$);\n", .{ placement_id, origin_id.?, z_id });
    const plane_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=PLANE('',#{d});\n", .{ plane_id, placement_id });
    const face_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACE_SURFACE('',(", .{face_id});
    for (bound_ids.items, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
    try w.print("),#{d},.T.);\n", .{plane_id});
    return face_id;
}

/// Emit a `CARTESIAN_POINT` for `p` if not already seen (by `point_ids`,
/// quantized to `point_tolerance`) this solid, else reuse the existing
/// entity id. Shared by `writePolyLoop` and the analytic-B-Rep vertex/edge
/// builders below, so a straight face's corner and a curved face's vertex at
/// the same coordinate reference the identical `CARTESIAN_POINT`.
fn getOrCreatePoint(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    p: mesh_faces.Point3,
    coordinate_scale: f64,
    next_id: *usize,
) !usize {
    _ = a;
    const key = quantizePoint(p, coordinate_scale);
    const entry = try point_ids.getOrPut(key);
    if (entry.found_existing) return entry.value_ptr.*;
    const id = next_id.*;
    next_id.* += 1;
    entry.value_ptr.* = id;

    const scaled = scaledPoint(p, coordinate_scale);
    try w.print("#{d}=CARTESIAN_POINT('',(", .{id});
    try chunk.ensure(3 * (tess.ChunkWriter.f64_max_len + 1) + 5);
    chunk.appendStepReal(scaled[0]);
    chunk.appendByte(',');
    chunk.appendStepReal(scaled[1]);
    chunk.appendByte(',');
    chunk.appendStepReal(scaled[2]);
    try chunk.flush();
    try w.writeAll("));\n");
    return id;
}

/// Emit a `CARTESIAN_POINT` for each loop point (deduped via `point_ids`),
/// then a `POLY_LOOP` referencing them in order. Returns the `POLY_LOOP`
/// entity id.
fn writePolyLoop(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    loop: []const mesh_faces.Point3,
    reverse: bool,
    coordinate_scale: f64,
    next_id: *usize,
) !usize {
    const ids = try a.alloc(usize, loop.len);
    defer a.free(ids);
    for (0..loop.len) |i| {
        const p = loop[if (reverse) loop.len - 1 - i else i];
        ids[i] = try getOrCreatePoint(a, w, chunk, point_ids, p, coordinate_scale, next_id);
    }
    const loop_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=POLY_LOOP('',(", .{loop_id});
    for (ids, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
    try w.writeAll("));\n");
    return loop_id;
}

// Analytic B-Rep: CYLINDRICAL_SURFACE for arced extrusions.

const Point3 = mesh_faces.Point3;
const Vec3 = mesh_faces.Vec3;
const ProfileEdge = geom.profile_curves.ProfileEdge;
const Arc = geom.profile_curves.Arc;

fn pointsClose(a: Point3, b: Point3) bool {
    return vec.distance(a, b) <= point_tolerance;
}

/// An edge curve already emitted for this solid: its `EDGE_CURVE` entity id,
/// plus the quantized coordinate of whichever endpoint corresponds to that
/// curve's own vertex1 ("natural start") — a caller traversing the edge from
/// that same point uses sense `.T.`, from the other endpoint uses `.F.`.
const EdgeRef = struct { edge_curve_id: usize, natural_a: PointKey };

const EdgeKey = struct {
    a: PointKey,
    b: PointKey,
    radius_q: u64,
    center: PointKey = .{ 0, 0, 0 },
    arc_axis: PointKey = .{ 0, 0, 0 },
};

fn pointKeyOrder(a: PointKey, b: PointKey) std.math.Order {
    for (0..3) |i| {
        if (a[i] < b[i]) return .lt;
        if (a[i] > b[i]) return .gt;
    }
    return .eq;
}

fn canonicalEdgeKey(ka: PointKey, kb: PointKey, radius_q: u64) EdgeKey {
    return if (pointKeyOrder(ka, kb) != .gt)
        .{ .a = ka, .b = kb, .radius_q = radius_q }
    else
        .{ .a = kb, .b = ka, .radius_q = radius_q };
}

/// Emit (or reuse) a `VERTEX_POINT` at `p`, deduped by coordinate.
fn getOrCreateVertex(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    vertex_ids: *std.AutoHashMap(PointKey, usize),
    p: Point3,
    coordinate_scale: f64,
    next_id: *usize,
) !usize {
    const key = quantizePoint(p, coordinate_scale);
    const entry = try vertex_ids.getOrPut(key);
    if (entry.found_existing) return entry.value_ptr.*;
    const point_id = try getOrCreatePoint(a, w, chunk, point_ids, p, coordinate_scale, next_id);
    const id = next_id.*;
    next_id.* += 1;
    entry.value_ptr.* = id;
    try w.print("#{d}=VERTEX_POINT('',#{d});\n", .{ id, point_id });
    return id;
}

/// `AXIS2_PLACEMENT_3D` at `origin` with Z axis `z` and reference (X) axis
/// `x`. `x` need not be exactly perpendicular to `z` — this doesn't
/// Gram-Schmidt it (every call site here already passes a `z`/`x` pair
/// that's perpendicular by construction).
fn writeAxis2Placement3d(
    w: *std.Io.Writer,
    next_id: *usize,
    origin: Point3,
    z: Vec3,
    x: Vec3,
    coordinate_scale: f64,
) !usize {
    const origin_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CARTESIAN_POINT('',({f},{f},{f}));\n", .{
        origin_id, sr(origin[0] * coordinate_scale), sr(origin[1] * coordinate_scale), sr(origin[2] * coordinate_scale),
    });
    const z_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=DIRECTION('',({f},{f},{f}));\n", .{ z_id, sr(z[0]), sr(z[1]), sr(z[2]) });
    const x_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=DIRECTION('',({f},{f},{f}));\n", .{ x_id, sr(x[0]), sr(x[1]), sr(x[2]) });
    const placement_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=AXIS2_PLACEMENT_3D('',#{d},#{d},#{d});\n", .{ placement_id, origin_id, z_id, x_id });
    return placement_id;
}

fn writePlaneSurface(
    w: *std.Io.Writer,
    next_id: *usize,
    origin: Point3,
    outward_normal: Vec3,
    ref_x: Vec3,
    coordinate_scale: f64,
) !usize {
    const placement_id = try writeAxis2Placement3d(w, next_id, origin, outward_normal, ref_x, coordinate_scale);
    const id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=PLANE('',#{d});\n", .{ id, placement_id });
    return id;
}

fn writeCylindricalSurface(
    w: *std.Io.Writer,
    next_id: *usize,
    axis_origin: Point3,
    axis: Vec3,
    ref_x: Vec3,
    radius: f64,
    coordinate_scale: f64,
) !usize {
    const placement_id = try writeAxis2Placement3d(w, next_id, axis_origin, axis, ref_x, coordinate_scale);
    const id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CYLINDRICAL_SURFACE('',#{d},{f});\n", .{ id, placement_id, sr(radius * coordinate_scale) });
    return id;
}

/// Emit (or reuse, keyed by endpoint coordinates) a straight `LINE`-based
/// `EDGE_CURVE` from `pa` to `pb`.
fn getOrCreateLineEdge(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    vertex_ids: *std.AutoHashMap(PointKey, usize),
    edge_ids: *std.AutoHashMap(EdgeKey, EdgeRef),
    pa: Point3,
    pb: Point3,
    coordinate_scale: f64,
    next_id: *usize,
) !?EdgeRef {
    const ka = quantizePoint(pa, coordinate_scale);
    const kb = quantizePoint(pb, coordinate_scale);
    const key = canonicalEdgeKey(ka, kb, 0);
    const entry = try edge_ids.getOrPut(key);
    if (entry.found_existing) return entry.value_ptr.*;

    const dir = vec.normalize(vec.sub(pb, pa)) orelse {
        _ = edge_ids.remove(key);
        return null;
    };
    const length = vec.distance(pa, pb);
    const va = try getOrCreateVertex(a, w, chunk, point_ids, vertex_ids, pa, coordinate_scale, next_id);
    const vb = try getOrCreateVertex(a, w, chunk, point_ids, vertex_ids, pb, coordinate_scale, next_id);
    const dir_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=DIRECTION('',({f},{f},{f}));\n", .{ dir_id, sr(dir[0]), sr(dir[1]), sr(dir[2]) });
    const vec_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=VECTOR('',#{d},{f});\n", .{ vec_id, dir_id, sr(length * coordinate_scale) });
    const origin_id = try getOrCreatePoint(a, w, chunk, point_ids, pa, coordinate_scale, next_id);
    const line_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=LINE('',#{d},#{d});\n", .{ line_id, origin_id, vec_id });
    const edge_curve_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=EDGE_CURVE('',#{d},#{d},#{d},.T.);\n", .{ edge_curve_id, va, vb, line_id });

    const ref: EdgeRef = .{ .edge_curve_id = edge_curve_id, .natural_a = ka };
    entry.value_ptr.* = ref;
    return ref;
}

/// Emit (or reuse, keyed by endpoints, center, radius and arc sense) a `CIRCLE`-based
/// `EDGE_CURVE` for `arc` (already translated to its final bottom/top
/// position). A closed full circle (`arc.a` == `arc.b`) naturally becomes an
/// `EDGE_CURVE` whose two vertices are the same `VERTEX_POINT` — the
/// standard STEP idiom for a full-circle edge.
fn getOrCreateArcEdge(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    vertex_ids: *std.AutoHashMap(PointKey, usize),
    edge_ids: *std.AutoHashMap(EdgeKey, EdgeRef),
    arc: Arc,
    coordinate_scale: f64,
    next_id: *usize,
) !?EdgeRef {
    const ka = quantizePoint(arc.a, coordinate_scale);
    const kb = quantizePoint(arc.b, coordinate_scale);
    const scaled_radius = arc.radius * coordinate_scale;
    const radius_q: u64 = @bitCast(if (scaled_radius == 0) @as(f64, 0) else scaled_radius);
    var key = canonicalEdgeKey(ka, kb, radius_q);
    key.center = quantizeDirection(scaledPoint(arc.center, coordinate_scale));
    // Reversing both endpoints and axis describes the same arc. Reversing
    // only the endpoints selects the complementary arc on the same circle.
    key.arc_axis = quantizeDirection(if (pointKeyOrder(ka, kb) == .gt) vec.scale(arc.axis, -1) else arc.axis);
    const entry = try edge_ids.getOrPut(key);
    if (entry.found_existing) return entry.value_ptr.*;

    const ref_x = vec.normalize(vec.sub(arc.a, arc.center)) orelse {
        _ = edge_ids.remove(key);
        return null;
    };
    const va = try getOrCreateVertex(a, w, chunk, point_ids, vertex_ids, arc.a, coordinate_scale, next_id);
    const vb = try getOrCreateVertex(a, w, chunk, point_ids, vertex_ids, arc.b, coordinate_scale, next_id);
    const placement_id = try writeAxis2Placement3d(w, next_id, arc.center, arc.axis, ref_x, coordinate_scale);
    const circle_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CIRCLE('',#{d},{f});\n", .{ circle_id, placement_id, sr(arc.radius * coordinate_scale) });
    const edge_curve_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=EDGE_CURVE('',#{d},#{d},#{d},.T.);\n", .{ edge_curve_id, va, vb, circle_id });

    const ref: EdgeRef = .{ .edge_curve_id = edge_curve_id, .natural_a = ka };
    entry.value_ptr.* = ref;
    return ref;
}

fn writeOrientedEdge(w: *std.Io.Writer, next_id: *usize, edge: EdgeRef, sense: bool) !usize {
    const id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=ORIENTED_EDGE('',*,*,#{d},{s});\n", .{ id, edge.edge_curve_id, if (sense) ".T." else ".F." });
    return id;
}

fn writeEdgeLoop(a: std.mem.Allocator, w: *std.Io.Writer, next_id: *usize, oriented_edge_ids: []const usize) !usize {
    _ = a;
    const id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=EDGE_LOOP('',(", .{id});
    for (oriented_edge_ids, 0..) |eid, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{eid});
    }
    try w.writeAll("));\n");
    return id;
}

fn writeAdvancedFace(w: *std.Io.Writer, next_id: *usize, edge_loop_id: usize, surface_id: usize) !usize {
    const bound_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACE_OUTER_BOUND('',#{d},.T.);\n", .{ bound_id, edge_loop_id });
    const face_id = next_id.*;
    next_id.* += 1;
    // same_sense always .T. — see module doc above.
    try w.print("#{d}=ADVANCED_FACE('',(#{d}),#{d},.T.);\n", .{ face_id, bound_id, surface_id });
    return face_id;
}

// Reserve part of the declared 1e-7 STEP uncertainty for each relationship:
// an edge can be shared by a circle, cylindrical side and planar cap, and
// their individual rounding errors must not add up beyond that uncertainty.
const analytic_precision_limit: f64 = 1e-8;

fn analyticRoundoff(p: Point3, q: Point3) f64 {
    const eps = std.math.floatEps(f64);
    var bound: f64 = 0;
    for (0..3) |axis| {
        bound += 2 * eps * (@abs(p[axis]) + @abs(q[axis]));
        bound += 8 * eps * @abs(p[axis] - q[axis]);
    }
    return bound;
}

fn analyticPlaneContains(point: Point3, origin: Point3, normal: Vec3, coordinate_scale: f64) bool {
    const p = scaledPoint(point, coordinate_scale);
    const q = scaledPoint(origin, coordinate_scale);
    const residual = @abs(vec.dot(normal, vec.sub(p, q)));
    const total = residual + analyticRoundoff(p, q);
    return std.math.isFinite(total) and total <= analytic_precision_limit;
}

fn analyticLineIsReliable(a: Point3, b: Point3, coordinate_scale: f64) bool {
    const direction = vec.normalize(vec.sub(b, a)) orelse return false;
    const pa = scaledPoint(a, coordinate_scale);
    const pb = scaledPoint(b, coordinate_scale);
    const residual = vec.length(vec.cross(vec.sub(pb, pa), direction));
    const total = residual + analyticRoundoff(pa, pb);
    return std.math.isFinite(total) and total <= analytic_precision_limit and
        pointKeyOrder(quantizePoint(a, coordinate_scale), quantizePoint(b, coordinate_scale)) != .eq;
}

fn analyticCirclePointIsReliable(point: Point3, center: Point3, axis: Vec3, radius: f64, coordinate_scale: f64) bool {
    const p = scaledPoint(point, coordinate_scale);
    const c = scaledPoint(center, coordinate_scale);
    const scaled_radius = radius * coordinate_scale;
    if (!std.math.isFinite(scaled_radius) or scaled_radius <= 0) return false;
    const displacement = vec.sub(p, c);
    const bound = analyticRoundoff(p, c) + 4 * std.math.floatEps(f64) * scaled_radius;
    const radial = @abs(vec.length(displacement) - scaled_radius) + bound;
    const axial = @abs(vec.dot(displacement, axis)) + bound;
    return std.math.isFinite(radial) and std.math.isFinite(axial) and
        radial <= analytic_precision_limit and axial <= analytic_precision_limit;
}

fn registerAnalyticPoint(points: *std.AutoHashMap(PointKey, Point3), point: Point3, coordinate_scale: f64) !bool {
    const p = scaledPoint(point, coordinate_scale);
    for (p) |component| if (!std.math.isFinite(component)) return false;
    const entry = try points.getOrPut(quantizePoint(point, coordinate_scale));
    if (!entry.found_existing) {
        entry.value_ptr.* = p;
        return true;
    }
    // Point/vertex registries reuse a point ID for an entire coordinate bin.
    // Reusing it for a different point would move an analytic edge endpoint.
    return std.mem.eql(f64, &entry.value_ptr.*, &p);
}

/// Validate the actual scaled geometry that the analytic writer will emit.
/// Tests cover both ends of every edge, both caps and the side surfaces;
/// rejected profiles can use the validated faceted/tessellated mesh instead.
fn analyticProfileIsReliable(a: std.mem.Allocator, ae: geom.AnalyticExtrude, coordinate_scale: f64) !bool {
    if (ae.edges.len == 0 or !std.math.isFinite(coordinate_scale) or coordinate_scale <= 0 or
        !std.math.isFinite(ae.depth)) return false;
    const direction = vec.normalize(ae.dir) orelse return false;
    const sweep = vec.scale(direction, ae.depth);
    var cap_axis_opt: ?Vec3 = null;
    for (ae.edges) |edge| if (edge == .arc) {
        cap_axis_opt = vec.normalize(edge.arc.axis);
        break;
    };
    const cap_axis = cap_axis_opt orelse return false;
    const cap_origin = profileEndpoints(ae.edges[0])[0];
    const top_origin = vec.add(cap_origin, sweep);
    // The emitted cylindrical side has the profile axis, not an oblique
    // extrusion axis. Its two rims must lie on that same cylinder.
    const sweep_tangent = vec.length(vec.cross(vec.scale(sweep, coordinate_scale), cap_axis));
    const sweep_budget = analyticRoundoff(scaledPoint(top_origin, coordinate_scale), scaledPoint(cap_origin, coordinate_scale));
    if (!std.math.isFinite(sweep_tangent + sweep_budget) or sweep_tangent + sweep_budget > analytic_precision_limit) return false;

    var points = std.AutoHashMap(PointKey, Point3).init(a);
    defer points.deinit();
    for (ae.edges) |edge| {
        const endpoints = profileEndpoints(edge);
        const top_a = vec.add(endpoints[0], sweep);
        const top_b = vec.add(endpoints[1], sweep);
        for ([_]Point3{ endpoints[0], endpoints[1], top_a, top_b }) |point| {
            if (!try registerAnalyticPoint(&points, point, coordinate_scale)) return false;
        }
        for (endpoints) |point| {
            if (!analyticPlaneContains(point, cap_origin, cap_axis, coordinate_scale) or
                !analyticPlaneContains(vec.add(point, sweep), top_origin, cap_axis, coordinate_scale)) return false;
        }
        if (!analyticLineIsReliable(endpoints[0], top_a, coordinate_scale) or
            !analyticLineIsReliable(endpoints[1], top_b, coordinate_scale)) return false;

        switch (edge) {
            .line => |line| {
                if (!analyticLineIsReliable(line.a, line.b, coordinate_scale) or
                    !analyticLineIsReliable(top_a, top_b, coordinate_scale)) return false;
                const edge_direction = vec.normalize(vec.sub(line.b, line.a)) orelse return false;
                const side_normal = vec.normalize(vec.cross(edge_direction, cap_axis)) orelse return false;
                for ([_]Point3{ line.b, top_a, top_b }) |point| {
                    if (!analyticPlaneContains(point, line.a, side_normal, coordinate_scale)) return false;
                }
            },
            .arc => |arc| {
                const axis = vec.normalize(arc.axis) orelse return false;
                const reference = vec.normalize(vec.sub(arc.a, arc.center)) orelse return false;
                if (vec.normalize(vec.cross(axis, reference)) == null) return false;
                const top_center = vec.add(arc.center, sweep);
                const center = scaledPoint(arc.center, coordinate_scale);
                const translated_center = scaledPoint(top_center, coordinate_scale);
                const scaled_radius = arc.radius * coordinate_scale;
                const axis_error = vec.length(vec.cross(axis, cap_axis)) * scaled_radius;
                const shift_error = vec.length(vec.cross(vec.sub(translated_center, center), axis));
                const bound = analyticRoundoff(center, translated_center);
                if (!std.math.isFinite(axis_error + shift_error + bound) or scaled_radius <= 0 or
                    axis_error + shift_error + bound > analytic_precision_limit) return false;
                if (!analyticPlaneContains(arc.center, cap_origin, cap_axis, coordinate_scale) or
                    !analyticPlaneContains(top_center, top_origin, cap_axis, coordinate_scale)) return false;
                if (!analyticCirclePointIsReliable(arc.a, arc.center, axis, arc.radius, coordinate_scale) or
                    !analyticCirclePointIsReliable(arc.b, arc.center, axis, arc.radius, coordinate_scale) or
                    !analyticCirclePointIsReliable(top_a, top_center, axis, arc.radius, coordinate_scale) or
                    !analyticCirclePointIsReliable(top_b, top_center, axis, arc.radius, coordinate_scale)) return false;
                if (ae.edges.len == 1 and !std.mem.eql(f64, &arc.a, &arc.b)) return false;
            },
        }
    }
    return true;
}

/// Dispatch to the single-full-circle case (`writeCylinderSolid` — a plain
/// round column/pipe, the entire profile is one closed arc) or the general
/// mixed line/arc profile case (`writeMixedProfileSolid`). Returns `null` on
/// any degeneracy the caller should treat as "fall back to the tessellated
/// mesh reconstruction" (`writeBrepSolid`) rather than a hard error, so a
/// weird-but-real element still exports.
fn writeAnalyticBrepSolid(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    ae: geom.AnalyticExtrude,
    coordinate_scale: f64,
    next_id: *usize,
) !?usize {
    if (!try analyticProfileIsReliable(a, ae, coordinate_scale)) return null;
    if (ae.edges.len == 1 and ae.edges[0] == .arc and pointsClose(ae.edges[0].arc.a, ae.edges[0].arc.b)) {
        return writeCylinderSolid(a, w, name, ae.edges[0].arc, ae.dir, ae.depth, coordinate_scale, next_id);
    }
    if (ae.edges.len < 2) return null;
    // The side faces and caps must share a continuous profile loop in the
    // same coordinate bins used by the edge and vertex registries.
    for (ae.edges, 0..) |edge, i| {
        const endpoints = profileEndpoints(edge);
        const next = profileEndpoints(ae.edges[(i + 1) % ae.edges.len]);
        const start = quantizePoint(endpoints[0], coordinate_scale);
        const end = quantizePoint(endpoints[1], coordinate_scale);
        if (pointKeyOrder(start, end) == .eq or
            pointKeyOrder(end, quantizePoint(next[0], coordinate_scale)) != .eq) return null;
    }
    return writeMixedProfileSolid(a, w, name, ae, coordinate_scale, next_id);
}

fn profileEndpoints(edge: ProfileEdge) [2]Point3 {
    return switch (edge) {
        .line => |line| .{ line.a, line.b },
        .arc => |arc| .{ arc.a, arc.b },
    };
}

/// The whole profile is a single closed circle (round column/pipe): 2
/// `PLANE` disk caps + 1 `CYLINDRICAL_SURFACE` lateral face, independent of
/// how finely the source arc was tessellated.
fn writeCylinderSolid(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    arc: Arc,
    dir: Vec3,
    depth: f64,
    coordinate_scale: f64,
    next_id: *usize,
) !?usize {
    const unit_dir = vec.normalize(dir) orelse return null;
    const sweep = vec.scale(unit_dir, depth);
    const facing = vec.dot(arc.axis, sweep);
    if (@abs(facing) < 1e-9) return null;
    const loop_points_toward_top = facing > 0;
    const ref_x = vec.normalize(vec.sub(arc.a, arc.center)) orelse return null;

    var chunk: tess.ChunkWriter = .{ .w = w };
    var point_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer point_ids.deinit();
    var vertex_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer vertex_ids.deinit();

    const top_a = vec.add(arc.a, sweep);
    const top_center = vec.add(arc.center, sweep);
    if (pointKeyOrder(quantizePoint(arc.a, coordinate_scale), quantizePoint(top_a, coordinate_scale)) == .eq) return null;

    const bottom_vertex = try getOrCreateVertex(a, w, &chunk, &point_ids, &vertex_ids, arc.a, coordinate_scale, next_id);
    const bottom_placement = try writeAxis2Placement3d(w, next_id, arc.center, arc.axis, ref_x, coordinate_scale);
    const bottom_circle_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CIRCLE('',#{d},{f});\n", .{ bottom_circle_id, bottom_placement, sr(arc.radius * coordinate_scale) });
    const bottom_curve_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=EDGE_CURVE('',#{d},#{d},#{d},.T.);\n", .{ bottom_curve_id, bottom_vertex, bottom_vertex, bottom_circle_id });
    const bottom_edge: EdgeRef = .{ .edge_curve_id = bottom_curve_id, .natural_a = quantizePoint(arc.a, coordinate_scale) };

    const top_vertex = try getOrCreateVertex(a, w, &chunk, &point_ids, &vertex_ids, top_a, coordinate_scale, next_id);
    const top_placement = try writeAxis2Placement3d(w, next_id, top_center, arc.axis, ref_x, coordinate_scale);
    const top_circle_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CIRCLE('',#{d},{f});\n", .{ top_circle_id, top_placement, sr(arc.radius * coordinate_scale) });
    const top_curve_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=EDGE_CURVE('',#{d},#{d},#{d},.T.);\n", .{ top_curve_id, top_vertex, top_vertex, top_circle_id });
    const top_edge: EdgeRef = .{ .edge_curve_id = top_curve_id, .natural_a = quantizePoint(top_a, coordinate_scale) };

    // Side (cylindrical) face: bottom rim forward, top rim reversed, when
    // loop_points_toward_top -- mirrored otherwise. Same rule as the
    // straight-quad side faces in writeMixedProfileSolid. The two rims are
    // disjoint closed circles, so they must be two separate face bounds — an
    // EDGE_LOOP is a single connected path, and readers mis-sew a face whose
    // "loop" is two disconnected circles.
    const side_bottom_oe = try writeOrientedEdge(w, next_id, bottom_edge, loop_points_toward_top);
    const side_top_oe = try writeOrientedEdge(w, next_id, top_edge, !loop_points_toward_top);
    const side_bottom_loop = try writeEdgeLoop(a, w, next_id, &.{side_bottom_oe});
    const side_top_loop = try writeEdgeLoop(a, w, next_id, &.{side_top_oe});
    const cyl_surface = try writeCylindricalSurface(w, next_id, arc.center, arc.axis, ref_x, arc.radius, coordinate_scale);
    const side_bottom_bound = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACE_OUTER_BOUND('',#{d},.T.);\n", .{ side_bottom_bound, side_bottom_loop });
    const side_top_bound = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=FACE_BOUND('',#{d},.T.);\n", .{ side_top_bound, side_top_loop });
    const side_face = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=ADVANCED_FACE('',(#{d},#{d}),#{d},.T.);\n", .{ side_face, side_bottom_bound, side_top_bound, cyl_surface });

    // Caps: outward normal is -axis on whichever end faces "backward" along
    // the sweep. Traversal direction is the opposite of the side face's, so
    // the shared rim edge is used once each way (a valid closed 2-manifold).
    const bottom_outward = if (loop_points_toward_top) vec.scale(arc.axis, -1) else arc.axis;
    const top_outward = if (loop_points_toward_top) arc.axis else vec.scale(arc.axis, -1);

    const bottom_oe_cap = try writeOrientedEdge(w, next_id, bottom_edge, !loop_points_toward_top);
    const bottom_loop = try writeEdgeLoop(a, w, next_id, &.{bottom_oe_cap});
    const bottom_surface = try writePlaneSurface(w, next_id, arc.center, bottom_outward, ref_x, coordinate_scale);
    const bottom_face = try writeAdvancedFace(w, next_id, bottom_loop, bottom_surface);

    const top_oe_cap = try writeOrientedEdge(w, next_id, top_edge, loop_points_toward_top);
    const top_loop = try writeEdgeLoop(a, w, next_id, &.{top_oe_cap});
    const top_surface = try writePlaneSurface(w, next_id, top_center, top_outward, ref_x, coordinate_scale);
    const top_face = try writeAdvancedFace(w, next_id, top_loop, top_surface);

    const shell_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CLOSED_SHELL(", .{shell_id});
    try common.writeStepString(w, name);
    try w.print(",(#{d},#{d},#{d}));\n", .{ side_face, bottom_face, top_face });
    const brep_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=MANIFOLD_SOLID_BREP(", .{brep_id});
    try common.writeStepString(w, name);
    try w.print(",#{d});\n", .{shell_id});
    return brep_id;
}

/// General profile: at least one straight edge alongside one or more arcs
/// (a filleted rectangle, a curved wall's arc-and-line boundary, ...). Every
/// arc here is guaranteed open (`profile_curves.buildProfileEdges` never
/// mixes a closed full-circle run with other edges), so edge direction is
/// always inferred by matching the traversing point's coordinate against
/// each edge's own `natural_a`.
fn writeMixedProfileSolid(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    name: []const u8,
    ae: geom.AnalyticExtrude,
    coordinate_scale: f64,
    next_id: *usize,
) !?usize {
    const unit_dir = vec.normalize(ae.dir) orelse return null;
    const sweep = vec.scale(unit_dir, ae.depth);

    // The profile's plane normal: reuse the first arc's own `axis` rather
    // than re-deriving one via Newell's method over the edge corners. Two
    // reasons: `buildProfileEdges` guarantees at least one arc is present
    // here, and a sparse corner list (e.g. this module's own D-shape test —
    // one arc plus one chord, just 2 corners) makes Newell's method
    // degenerate. `profile_curves.zig` derives each arc's `axis` from a
    // sub-chain of the same consistently-wound loop, so its sign already
    // agrees with the whole profile's winding regardless of which arc (or
    // how many) the profile has.
    var loop_normal_opt: ?Vec3 = null;
    for (ae.edges) |e| {
        if (e == .arc) {
            loop_normal_opt = e.arc.axis;
            break;
        }
    }
    const loop_normal = loop_normal_opt orelse return null;
    const facing = vec.dot(loop_normal, sweep);
    if (@abs(facing) < 1e-9) return null;
    const loop_points_toward_top = facing > 0;

    var chunk: tess.ChunkWriter = .{ .w = w };
    var point_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer point_ids.deinit();
    var vertex_ids = std.AutoHashMap(PointKey, usize).init(a);
    defer vertex_ids.deinit();
    var edge_ids = std.AutoHashMap(EdgeKey, EdgeRef).init(a);
    defer edge_ids.deinit();

    var face_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer face_ids.deinit(a);

    for (ae.edges) |e| {
        switch (e) {
            .line => |l| {
                // Straight side faces must also be ADVANCED_FACEs (PLANE +
                // EDGE_LOOP): the shell's arc faces are edge-based, and a
                // poly_loop face can't share EDGE_CURVEs with them — the shell
                // wouldn't be topologically closed, and mixing geometry-less
                // FACEs into an advanced brep makes importers drop them.
                const bottom_a = l.a;
                const bottom_b = l.b;
                const top_a = vec.add(l.a, sweep);
                const top_b = vec.add(l.b, sweep);
                const edge_dir = vec.normalize(vec.sub(l.b, l.a)) orelse continue;
                // Outward normal: traversal direction crossed with the
                // profile's winding normal (interior is to the traversal's
                // left, for either winding — loop_normal's sign follows the
                // winding).
                const outward = vec.normalize(.{
                    edge_dir[1] * loop_normal[2] - edge_dir[2] * loop_normal[1],
                    edge_dir[2] * loop_normal[0] - edge_dir[0] * loop_normal[2],
                    edge_dir[0] * loop_normal[1] - edge_dir[1] * loop_normal[0],
                }) orelse continue;

                const bottom_edge = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom_a, bottom_b, coordinate_scale, next_id)) orelse continue;
                const top_edge = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, top_a, top_b, coordinate_scale, next_id)) orelse continue;
                const seam_b = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom_b, top_b, coordinate_scale, next_id)) orelse continue;
                const seam_a = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom_a, top_a, coordinate_scale, next_id)) orelse continue;

                const bottom_a_key = quantizePoint(bottom_a, coordinate_scale);
                const bottom_b_key = quantizePoint(bottom_b, coordinate_scale);
                const top_a_key = quantizePoint(top_a, coordinate_scale);
                const top_b_key = quantizePoint(top_b, coordinate_scale);

                var oriented: [4]usize = undefined;
                if (loop_points_toward_top) {
                    oriented[0] = try writeOrientedEdge(w, next_id, bottom_edge, pointKeyOrder(bottom_a_key, bottom_edge.natural_a) == .eq);
                    oriented[1] = try writeOrientedEdge(w, next_id, seam_b, pointKeyOrder(bottom_b_key, seam_b.natural_a) == .eq);
                    oriented[2] = try writeOrientedEdge(w, next_id, top_edge, pointKeyOrder(top_b_key, top_edge.natural_a) == .eq);
                    oriented[3] = try writeOrientedEdge(w, next_id, seam_a, pointKeyOrder(top_a_key, seam_a.natural_a) == .eq);
                } else {
                    oriented[0] = try writeOrientedEdge(w, next_id, seam_a, pointKeyOrder(bottom_a_key, seam_a.natural_a) == .eq);
                    oriented[1] = try writeOrientedEdge(w, next_id, top_edge, pointKeyOrder(top_a_key, top_edge.natural_a) == .eq);
                    oriented[2] = try writeOrientedEdge(w, next_id, seam_b, pointKeyOrder(top_b_key, seam_b.natural_a) == .eq);
                    oriented[3] = try writeOrientedEdge(w, next_id, bottom_edge, pointKeyOrder(bottom_b_key, bottom_edge.natural_a) == .eq);
                }
                const edge_loop = try writeEdgeLoop(a, w, next_id, &oriented);
                const surface = try writePlaneSurface(w, next_id, bottom_a, outward, edge_dir, coordinate_scale);
                const face_id = try writeAdvancedFace(w, next_id, edge_loop, surface);
                try face_ids.append(a, face_id);
            },
            .arc => |arc| {
                const bottom = arc;
                const top: Arc = .{
                    .a = vec.add(arc.a, sweep),
                    .b = vec.add(arc.b, sweep),
                    .center = vec.add(arc.center, sweep),
                    .axis = arc.axis,
                    .radius = arc.radius,
                };
                const bottom_edge = (try getOrCreateArcEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom, coordinate_scale, next_id)) orelse continue;
                const top_edge = (try getOrCreateArcEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, top, coordinate_scale, next_id)) orelse continue;
                const seam_b = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom.b, top.b, coordinate_scale, next_id)) orelse continue;
                const seam_a = (try getOrCreateLineEdge(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, bottom.a, top.a, coordinate_scale, next_id)) orelse continue;

                const bottom_a_key = quantizePoint(bottom.a, coordinate_scale);
                const bottom_b_key = quantizePoint(bottom.b, coordinate_scale);
                const top_a_key = quantizePoint(top.a, coordinate_scale);
                const top_b_key = quantizePoint(top.b, coordinate_scale);

                var oriented: [4]usize = undefined;
                if (loop_points_toward_top) {
                    oriented[0] = try writeOrientedEdge(w, next_id, bottom_edge, pointKeyOrder(bottom_a_key, bottom_edge.natural_a) == .eq);
                    oriented[1] = try writeOrientedEdge(w, next_id, seam_b, pointKeyOrder(bottom_b_key, seam_b.natural_a) == .eq);
                    oriented[2] = try writeOrientedEdge(w, next_id, top_edge, pointKeyOrder(top_b_key, top_edge.natural_a) == .eq);
                    oriented[3] = try writeOrientedEdge(w, next_id, seam_a, pointKeyOrder(top_a_key, seam_a.natural_a) == .eq);
                } else {
                    oriented[0] = try writeOrientedEdge(w, next_id, seam_a, pointKeyOrder(bottom_a_key, seam_a.natural_a) == .eq);
                    oriented[1] = try writeOrientedEdge(w, next_id, top_edge, pointKeyOrder(top_a_key, top_edge.natural_a) == .eq);
                    oriented[2] = try writeOrientedEdge(w, next_id, seam_b, pointKeyOrder(top_b_key, seam_b.natural_a) == .eq);
                    oriented[3] = try writeOrientedEdge(w, next_id, bottom_edge, pointKeyOrder(bottom_b_key, bottom_edge.natural_a) == .eq);
                }
                const edge_loop = try writeEdgeLoop(a, w, next_id, &oriented);
                const ref_x = vec.normalize(vec.sub(arc.a, arc.center)) orelse continue;
                const surface = try writeCylindricalSurface(w, next_id, arc.center, arc.axis, ref_x, arc.radius, coordinate_scale);
                const face_id = try writeAdvancedFace(w, next_id, edge_loop, surface);
                try face_ids.append(a, face_id);
            },
        }
    }

    // Caps: the profile edges at bottom Z-offset (traversed reversed when
    // loop_points_toward_top) and top Z-offset (forward when
    // loop_points_toward_top) -- see the module doc comment.
    const bottom_normal = if (loop_points_toward_top) vec.scale(loop_normal, -1) else loop_normal;
    const top_normal = if (loop_points_toward_top) loop_normal else vec.scale(loop_normal, -1);
    if (try writeMixedCapFace(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, ae.edges, .{ 0, 0, 0 }, !loop_points_toward_top, bottom_normal, coordinate_scale, next_id)) |bottom_face| {
        try face_ids.append(a, bottom_face);
    }
    if (try writeMixedCapFace(a, w, &chunk, &point_ids, &vertex_ids, &edge_ids, ae.edges, sweep, loop_points_toward_top, top_normal, coordinate_scale, next_id)) |top_face| {
        try face_ids.append(a, top_face);
    }

    if (face_ids.items.len != ae.edges.len + 2) return null;
    const shell_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=CLOSED_SHELL(", .{shell_id});
    try common.writeStepString(w, name);
    try w.writeAll(",(");
    for (face_ids.items, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
    try w.writeAll("));\n");
    const brep_id = next_id.*;
    next_id.* += 1;
    try w.print("#{d}=MANIFOLD_SOLID_BREP(", .{brep_id});
    try common.writeStepString(w, name);
    try w.print(",#{d});\n", .{shell_id});
    return brep_id;
}

/// One planar cap (bottom at `offset = 0`, top at `offset = sweep`), bounded
/// by the profile's edges translated by `offset` and traversed forward
/// (`forward = true`) or reversed. Line and arc boundary segments reuse the
/// same `getOrCreate*Edge` registries the side faces populated, so a rim arc
/// is the identical `EDGE_CURVE` on both the cap and its matching side face.
fn writeMixedCapFace(
    a: std.mem.Allocator,
    w: *std.Io.Writer,
    chunk: *tess.ChunkWriter,
    point_ids: *std.AutoHashMap(PointKey, usize),
    vertex_ids: *std.AutoHashMap(PointKey, usize),
    edge_ids: *std.AutoHashMap(EdgeKey, EdgeRef),
    edges: []const ProfileEdge,
    offset: Vec3,
    forward: bool,
    outward_normal: Vec3,
    coordinate_scale: f64,
    next_id: *usize,
) !?usize {
    const n = edges.len;
    var oriented: std.ArrayListUnmanaged(usize) = .empty;
    defer oriented.deinit(a);

    for (0..n) |i| {
        const idx = if (forward) i else n - 1 - i;
        switch (edges[idx]) {
            .line => |l| {
                const pa = vec.add(l.a, offset);
                const pb = vec.add(l.b, offset);
                const edge = (try getOrCreateLineEdge(a, w, chunk, point_ids, vertex_ids, edge_ids, pa, pb, coordinate_scale, next_id)) orelse continue;
                const from = if (forward) pa else pb;
                const from_key = quantizePoint(from, coordinate_scale);
                try oriented.append(a, try writeOrientedEdge(w, next_id, edge, pointKeyOrder(from_key, edge.natural_a) == .eq));
            },
            .arc => |arc0| {
                const arc: Arc = .{
                    .a = vec.add(arc0.a, offset),
                    .b = vec.add(arc0.b, offset),
                    .center = vec.add(arc0.center, offset),
                    .axis = arc0.axis,
                    .radius = arc0.radius,
                };
                const edge = (try getOrCreateArcEdge(a, w, chunk, point_ids, vertex_ids, edge_ids, arc, coordinate_scale, next_id)) orelse continue;
                const from = if (forward) arc.a else arc.b;
                const from_key = quantizePoint(from, coordinate_scale);
                try oriented.append(a, try writeOrientedEdge(w, next_id, edge, pointKeyOrder(from_key, edge.natural_a) == .eq));
            },
        }
    }
    if (oriented.items.len != n) return null;

    const edge_loop = try writeEdgeLoop(a, w, next_id, oriented.items);
    const any_point: Point3 = switch (edges[0]) {
        .line => |l| vec.add(l.a, offset),
        .arc => |arc| vec.add(arc.a, offset),
    };
    const ref_x = perpendicularTo(outward_normal);
    const surface = try writePlaneSurface(w, next_id, any_point, outward_normal, ref_x, coordinate_scale);
    return try writeAdvancedFace(w, next_id, edge_loop, surface);
}

/// Any unit vector perpendicular to `n` (`n` must already be unit length) —
/// picked arbitrarily since a `PLANE`'s reference direction only fixes an
/// otherwise-irrelevant parametrization origin.
fn perpendicularTo(n: Vec3) Vec3 {
    const helper: Vec3 = if (@abs(n[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const cx = helper[1] * n[2] - helper[2] * n[1];
    const cy = helper[2] * n[0] - helper[0] * n[2];
    const cz = helper[0] * n[1] - helper[1] * n[0];
    return vec.normalize(.{ cx, cy, cz }) orelse .{ 1, 0, 0 };
}

test "faceted B-Rep STEP emits a box as 6 quad faces in one FACETED_BREP" {
    const a = std.testing.allocator;
    const verts = [_]f32{
        0, 0, 0, 2, 0, 0, 2, 2, 0, 0, 2, 0,
        0, 0, 2, 2, 0, 2, 2, 2, 2, 0, 2, 2,
    };
    const norms: [24]f32 = @splat(0);
    const tris = [_]u32{
        0, 1, 2, 0, 2, 3,
        4, 6, 5, 4, 7, 6,
        0, 4, 5, 0, 5, 1,
        1, 5, 6, 1, 6, 2,
        2, 6, 7, 2, 7, 3,
        3, 7, 4, 3, 4, 0,
    };
    var mesh = try Mesh.initCopy(a, &verts, &norms, &tris);
    defer mesh.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var next_id: usize = 14;
    const brep_id = try writeBrepSolid(a, &aw.writer, "box", &mesh, 1, &next_id);
    try std.testing.expect(brep_id != null);
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    // Every face carries an explicit PLANE via FACE_SURFACE — geometry-less
    // plain FACEs are skipped entirely by OpenCascade-based importers.
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, out, "=FACE_SURFACE('',("));
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, out, "=PLANE("));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out, "=FACE('',("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=FACETED_BREP("));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out, "=MANIFOLD_SOLID_BREP("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=CLOSED_SHELL("));
    // Points are shared across faces by coordinate (plane origins reuse loop
    // corners): a box has exactly 8 distinct corners, not 6 faces * 4 points.
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, out, "=CARTESIAN_POINT("));
    // Part 21 REALs must contain a decimal point — whole-number coordinates
    // must not degrade to integer literals ("0" / "2").
    try std.testing.expect(std.mem.indexOf(u8, out, "(0.,0.,0.)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "(2.,2.,2.)") != null);
}

const parser = host.parser;

// -----------------------------------------------------------------------------
// Analytic B-Rep tests
// -----------------------------------------------------------------------------

const AnalyticEdgeCounts = struct {
    circles: usize = 0,
    lines: usize = 0,
    rim_centers: [2]Point3 = undefined,
};

/// Decode emitted STEP entities and check the written vertices against their
/// written curves, independently of the analytic preflight calculations.
fn checkWrittenAnalyticEdges(a: std.mem.Allocator, text: []const u8) !AnalyticEdgeCounts {
    var entities = std.AutoHashMap(usize, []const u8).init(a);
    defer entities.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidStepTestEntity;
        try entities.put(try std.fmt.parseUnsigned(usize, line[1..equals], 10), line[equals + 1 ..]);
    }
    var counts: AnalyticEdgeCounts = .{};
    var it = entities.valueIterator();
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.*, "EDGE_CURVE(")) continue;
        const edge_refs = try stepReferences(a, entry.*);
        defer a.free(edge_refs);
        if (edge_refs.len != 3) return error.InvalidStepTestEntity;
        var points: [2]Point3 = undefined;
        for (0..2) |i| {
            const vertex = entities.get(edge_refs[i]) orelse return error.InvalidStepTestEntity;
            const vertex_refs = try stepReferences(a, vertex);
            defer a.free(vertex_refs);
            if (vertex_refs.len != 1) return error.InvalidStepTestEntity;
            points[i] = try stepVector(entities.get(vertex_refs[0]) orelse return error.InvalidStepTestEntity);
        }
        const curve = entities.get(edge_refs[2]) orelse return error.InvalidStepTestEntity;
        const curve_refs = try stepReferences(a, curve);
        defer a.free(curve_refs);
        if (std.mem.startsWith(u8, curve, "CIRCLE(")) {
            counts.circles += 1;
            if (curve_refs.len != 1) return error.InvalidStepTestEntity;
            const placement = entities.get(curve_refs[0]) orelse return error.InvalidStepTestEntity;
            const placement_refs = try stepReferences(a, placement);
            defer a.free(placement_refs);
            if (placement_refs.len < 2) return error.InvalidStepTestEntity;
            const center = try stepVector(entities.get(placement_refs[0]) orelse return error.InvalidStepTestEntity);
            if (counts.circles <= counts.rim_centers.len) counts.rim_centers[counts.circles - 1] = center;
            const axis = vec.normalize(try stepVector(entities.get(placement_refs[1]) orelse return error.InvalidStepTestEntity)) orelse return error.InvalidStepTestEntity;
            const comma = std.mem.lastIndexOfScalar(u8, curve, ',') orelse return error.InvalidStepTestEntity;
            const end = std.mem.indexOfPos(u8, curve, comma, ")") orelse return error.InvalidStepTestEntity;
            const radius = try std.fmt.parseFloat(f64, curve[comma + 1 .. end]);
            for (points) |point| {
                const relative = vec.sub(point, center);
                try std.testing.expect(@abs(vec.length(relative) - radius) <= 1e-7);
                try std.testing.expect(@abs(vec.dot(relative, axis)) <= 1e-7);
            }
        } else if (std.mem.startsWith(u8, curve, "LINE(")) {
            counts.lines += 1;
            if (curve_refs.len != 2) return error.InvalidStepTestEntity;
            const origin = try stepVector(entities.get(curve_refs[0]) orelse return error.InvalidStepTestEntity);
            const vector = entities.get(curve_refs[1]) orelse return error.InvalidStepTestEntity;
            const vector_refs = try stepReferences(a, vector);
            defer a.free(vector_refs);
            if (vector_refs.len != 1) return error.InvalidStepTestEntity;
            const direction = vec.normalize(try stepVector(entities.get(vector_refs[0]) orelse return error.InvalidStepTestEntity)) orelse return error.InvalidStepTestEntity;
            for (points) |point| try std.testing.expect(vec.length(vec.cross(vec.sub(point, origin), direction)) <= 1e-7);
        } else return error.InvalidStepTestEntity;
    }
    return counts;
}

test "faceted B-Rep STEP: a precision below f32 storage keeps the analytic cylinder" {
    const a = std.testing.allocator;
    const source =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));
        \\#2=IFCDIRECTION((1.,0.,0.));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);
        \\#5=IFCCARTESIANPOINT(({d},{d},0.3));
        \\#6=IFCAXIS2PLACEMENT3D(#5,{s});
        \\#7=IFCLOCALPLACEMENT($,#6);
        \\#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,{s},#4,$);
        \\#9=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#10=IFCUNITASSIGNMENT((#9));
        \\#11=IFCPROJECT('project',$,$,$,$,$,$,(#8),#10);
        \\#12=IFCCIRCLEPROFILEDEF(.AREA.,$,$,{s});
        \\#13=IFCEXTRUDEDAREASOLID(#12,#4,#1,3.1);
        \\#14=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#13));
        \\#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));
        \\#20=IFCCOLUMN('GC',$,'Column',$,$,#7,#15,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    for ([_]struct { x: f64, y: f64, radius: []const u8, rotated: bool = false, precision: []const u8 = "1.E-9", strict_reject: bool = false }{
        .{ .x = 10.1, .y = 20.2, .radius = "0.15" },
        .{ .x = 100.1, .y = 200.2, .radius = "0.15", .strict_reject = true },
        .{ .x = 100.1, .y = 200.2, .radius = "7." },
        .{ .x = 100.1, .y = 200.2, .radius = "7.", .precision = "1.E-5" },
        .{ .x = 2500.1, .y = 1750.2, .radius = "10." },
        .{ .x = 2500.1, .y = 1750.2, .radius = "10.", .rotated = true },
    }) |case| {
        const input = try std.fmt.allocPrint(a, source, .{ case.x, case.y, if (case.rotated) "#2,#1" else "#1,#2", case.precision, case.radius });
        defer a.free(input);
        var file = try parser.parseBytes(a, input, "fine-precision-column.ifc");
        defer file.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        _ = try write(&file, &output.writer, common.ConvertGeomOptions.defaultOptions());
        const out = output.written();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=MANIFOLD_SOLID_BREP("));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=CYLINDRICAL_SURFACE("));
        const edges = try checkWrittenAnalyticEdges(a, out);
        try std.testing.expectEqual(@as(usize, 2), edges.circles);
        const base: Point3 = .{ case.x, case.y, 0.3 };
        const top = vec.add(base, if (case.rotated) .{ 3.1, 0, 0 } else .{ 0, 0, 3.1 });
        for ([_]Point3{ base, top }) |p| {
            try std.testing.expect(vec.length(vec.sub(p, edges.rim_centers[0])) < 1e-7 or
                vec.length(vec.sub(p, edges.rim_centers[1])) < 1e-7);
        }
        var strict: geom.diagnostics.Report = .{ .mode = .strict };
        var strict_output: std.Io.Writer.Allocating = .init(a);
        defer strict_output.deinit();
        const result = write(&file, &strict_output.writer, .{ .diagnostics = &strict });
        if (case.strict_reject) {
            try std.testing.expectError(error.IncompleteGeometry, result);
            try std.testing.expectEqual(@as(usize, 0), strict_output.written().len);
        } else {
            _ = try result;
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, strict_output.written(), "=CYLINDRICAL_SURFACE("));
        }
    }
}

test "faceted B-Rep STEP: round column collapses to 1 cylinder + 2 disks, independent of tessellation" {
    const a = std.testing.allocator;
    const source =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));
        \\#2=IFCDIRECTION((1.,0.,0.));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);
        \\#5=IFCLOCALPLACEMENT($,#4);
        \\#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.5);
        \\#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,3.0);
        \\#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));
        \\#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
        \\#20=IFCCOLUMN('GC',$,'Column',$,$,#5,#13,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(a, source, "column.ifc");
    defer file.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const stats = try write(&file, &aw.writer, common.ConvertGeomOptions.defaultOptions());
    try std.testing.expectEqual(@as(usize, 1), stats.exported);

    const out = try aw.toOwnedSlice();
    defer a.free(out);

    try step_presentation.validateReferences(a, out);
    const edge_counts = try checkWrittenAnalyticEdges(a, out);
    try std.testing.expectEqual(@as(usize, 2), edge_counts.circles);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=MANIFOLD_SOLID_BREP("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "=CYLINDRICAL_SURFACE("));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "=PLANE("));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out, "=ADVANCED_FACE("));
    // The tessellated-mesh fallback (many small quad `FACE`/`POLY_LOOP`
    // facets) must not have fired for this solid.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out, "=FACE('',("));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out, "=POLY_LOOP("));
}
