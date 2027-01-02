//! AP242 tessellated STEP exporter (TRIANGULATED_SURFACE_SET).

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const step_common = @import("step_export_common.zig");
const step_presentation = @import("step_presentation.zig");
const tess = @import("tess.zig");
const geom = host.geom;
const units = host.units;
const Mesh = host.mesh.Mesh;
const IfcFile = common.IfcFile;

/// Write the IFC file's geometry as an AP242 tessellated shape
/// representation. Geometry resolution is shared with OBJ/DXF: pure-Zig
/// extrusions, revolutions, profile holes, and compatible host openings are
/// handled directly; unsupported or malformed boolean operations fail explicitly.
pub fn write(
    file: *IfcFile,
    w: *std.Io.Writer,
    geom_opts: common.ConvertGeomOptions,
) !common.ExportStats {
    var prepared = try tess.PreparedGeometry.init(file, geom_opts, false, .collect, geom.targetAllocator());
    defer prepared.deinit();
    return writePrepared(file, w, geom_opts, &prepared);
}

pub fn writePrepared(file: *IfcFile, w: *std.Io.Writer, geom_opts: common.ConvertGeomOptions, prepared: *tess.PreparedGeometry) !common.ExportStats {
    const a = prepared.allocator();

    // Shared preparation already accounts for excluded/partial products.
    // Format-specific shell/triangle validation below still applies.

    if (!prepared.hasProductGeometry() and prepared.bare_meshes.len == 0)
        return error.NoGeometryToExport;

    const length_unit = units.resolveLength(file);
    const coordinate_scale: f64 = if (length_unit.direct_si_prefix != null) 1 else length_unit.scale_to_metres;
    // Keep the established f32 scale/overflow checks even though STEP output
    // now retains the f64 conversion factor and the scaled coordinate.
    try prepared.validateCoordinateScale(@floatCast(coordinate_scale));
    try validateTessellatedGeometry(prepared, coordinate_scale);

    var stats: common.ExportStats = .{ .attempted = prepared.exportable.len };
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
    stats.attempted += prepared.bare_meshes.len;
    stats.exported += prepared.bare_meshes.len;
    stats.skips = skips.summary();

    var presentation = try step_presentation.Presentation.init(a, file);
    defer presentation.deinit();

    try step_common.writeHeader(w, step_common.tessellated);
    try step_common.writeProductScaffold(w, step_common.tessellated, length_unit.direct_si_prefix orelse "$");

    var next_id: usize = 14;
    var surface_ids: std.ArrayListUnmanaged(usize) = .empty;
    defer surface_ids.deinit(a);
    var batches: @import("ordered_writer.zig").GroupWriter(StepEntry, 512 * 1024) = .{
        .allocator = prepared.preparation.allocator,
        .destination = w,
        .workers = tess.threadCount(4),
    };
    defer batches.deinit();

    for (prepared.exportable, 0..) |i, ordinal| {
        const groups = prepared.productGroups(ordinal) orelse continue;
        const inst = file.instanceAt(i);
        const multi = step_presentation.eligibleItemCount(groups) > 1;
        for (groups) |*group| {
            if (group.mesh.nv == 0 or group.mesh.nt == 0) continue;
            const label = try step_presentation.buildProductLabel(a, inst, group.item_id, multi);
            // Reserve the coordinate list and surface IDs in source order.
            // Labels and groups stay alive until all batches have drained.
            const entry: StepEntry = .{
                .group = group,
                .local = prepared.isLocal(ordinal),
                .label = label,
                .scale = coordinate_scale,
                .first_id = next_id,
            };
            const surface_id = next_id + 1;
            next_id += 2;
            const estimate = 160 +| label.len *| 2 +| @as(usize, group.mesh.nv) *| 64 +| @as(usize, group.mesh.nt) *| 26;
            if (!try batches.enqueue(entry, estimate)) try entry.write(w);
            try surface_ids.append(a, surface_id);
            try presentation.addProduct(file, inst, group.item_id, surface_id, label);
        }
    }
    try batches.flush();
    for (prepared.bare_meshes) |*item| {
        const label = try a.print("IFCEXTRUDEDAREASOLID_{d}", .{item.solid_id});
        const surface_id = try writeMeshSet(w, label, &item.mesh, null, coordinate_scale, &next_id);
        try surface_ids.append(a, surface_id);
        try presentation.addBare(file, item.solid_id, surface_id);
    }

    const representation_id = step_presentation.takeId(&next_id);
    try w.print("#{d}=TESSELLATED_SHAPE_REPRESENTATION('IFC geometry',(", .{representation_id});
    for (surface_ids.items, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("#{d}", .{id});
    }
    try w.writeAll("),#13);\n");
    const shape_definition_id = step_presentation.takeId(&next_id);
    try w.print("#{d}=SHAPE_DEFINITION_REPRESENTATION(#8,#{d});\n", .{ shape_definition_id, representation_id });
    try presentation.emit(w, &next_id);
    const category_id = step_presentation.takeId(&next_id);
    try w.print("#{d}=PRODUCT_RELATED_PRODUCT_CATEGORY('part',$,(#4));\n", .{category_id});
    try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");

    try common.checkCoordinateRefusals(prepared.coordinate_failures, geom_opts);
    return stats;
}

/// The shared mesh uses f32 vertices. A valid B-Rep can therefore have a
/// collapsed tessellation, and writing that mesh would silently lose faces.
/// Check both the prepared geometry and its final scaled coordinates before
/// writing anything, including when this exporter is called directly.
fn validateTessellatedGeometry(prepared: *const tess.PreparedGeometry, scale: f64) !void {
    var scratch = std.heap.ArenaAllocator.init(prepared.preparation.allocator);
    defer scratch.deinit();
    try tess.checkGroups(prepared, scratch.allocator(), scale, validateGroupTriangles);
    for (prepared.bare_meshes) |item| try validateMeshTriangles(&item.mesh, scale);
}

/// One product group of `validateTessellatedGeometry` (`tess.checkGroups`).
fn validateGroupTriangles(placement: *tess.PlacementScratch, heap: std.mem.Allocator, local: bool, group: tess.ItemMesh, scale: f64) tess.GroupCheckError!void {
    if (local) {
        var expanded = try placement.expand(heap, group);
        defer expanded.deinit();
        try validateMeshTriangles(&expanded, scale);
    } else try validateMeshTriangles(&group.mesh, scale);
}

fn validateMeshTriangles(mesh: anytype, scale: f64) !void {
    for (0..mesh.nt) |i| {
        var points: [3][3]f64 = undefined;
        for (&points, 0..) |*point, corner| {
            const base = @as(usize, mesh.tris[i * 3 + corner]) * 3;
            for (point, 0..) |*coordinate, axis| coordinate.* = mesh.verts[base + axis];
        }
        if (!hasTriangleArea(points)) return error.CollapsedTessellatedGeometry;
        if (scale != 1) {
            for (&points) |*point| for (point) |*coordinate| {
                coordinate.* *= scale;
            };
            if (!hasTriangleArea(points)) return error.CollapsedTessellatedGeometry;
        }
    }
}

fn hasTriangleArea(points: [3][3]f64) bool {
    const ab = [3]f64{ points[1][0] - points[0][0], points[1][1] - points[0][1], points[1][2] - points[0][2] };
    const ac = [3]f64{ points[2][0] - points[0][0], points[2][1] - points[0][1], points[2][2] - points[0][2] };
    return ab[1] * ac[2] != ab[2] * ac[1] or
        ab[2] * ac[0] != ab[0] * ac[2] or
        ab[0] * ac[1] != ab[1] * ac[0];
}

/// A shortest f32 decimal round-trips to f32, but not necessarily to f64.
/// Small integers and common binary fractions are exactly represented by
/// both the f32 formatter and the f64 coordinate. The magnitude limits
/// ensure a shorter decimal cannot round to a different exact value.
fn appendCoordinate(chunk: *tess.ChunkWriter, value: f64) void {
    const max_exact_integer: f64 = 16_777_216;
    const magnitude = @abs(value);
    if ((magnitude <= max_exact_integer and @trunc(value) == value) or
        (magnitude < 131_072 and @trunc(value * 8) == value * 8) or
        (magnitude < 8_192 and @trunc(value * 16) == value * 16))
    {
        chunk.appendStepReal(@as(f32, @floatCast(value)));
    } else {
        chunk.appendStepReal(value);
    }
}

const StepEntry = struct {
    group: *const tess.ItemMesh,
    local: bool,
    label: []const u8,
    scale: f64,
    first_id: usize,

    pub fn writeBatch(entries: []const StepEntry, w: *std.Io.Writer, _: std.mem.Allocator) !void {
        for (entries) |entry| try entry.write(w);
    }

    fn write(self: StepEntry, w: *std.Io.Writer) !void {
        var id = self.first_id;
        // The point list consumes positions once, in vertex order. Preflight
        // already checked the same transform and triangle indices.
        const placement = if (self.local) host.text_geometry.world(self.group.*) else null;
        _ = try writeMeshSet(w, self.label, &self.group.mesh, placement, self.scale, &id);
        std.debug.assert(id == self.first_id + 2);
    }
};

/// Emit one coordinate list + triangle set and advance `next_id`. Returns the
/// TRIANGULATED_SURFACE_SET entity id.
fn writeMeshSet(
    w: *std.Io.Writer,
    name: []const u8,
    mesh: *const Mesh,
    placement: ?host.mapping.Mat4,
    coordinate_scale: f64,
    next_id: *usize,
) !usize {
    const coordinates_id = next_id.*;
    next_id.* += 1;
    const surface_id = next_id.*;
    next_id.* += 1;

    try w.print("#{d}=CARTESIAN_POINT_LIST_3D(", .{coordinates_id});
    try common.writeStepString(w, name);
    try w.writeAll(",(");
    var chunk: tess.ChunkWriter = .{ .w = w };
    for (0..mesh.nv) |i| {
        try chunk.ensure(3 * (tess.ChunkWriter.f64_max_len + 1) + 5);
        if (i != 0) chunk.appendByte(',');
        chunk.appendByte('(');
        const p = if (placement) |matrix|
            try host.text_geometry.placedPoint(matrix, mesh, i)
        else
            host.text_geometry.point(mesh, @intCast(i));
        appendCoordinate(&chunk, p[0] * coordinate_scale);
        chunk.appendByte(',');
        appendCoordinate(&chunk, p[1] * coordinate_scale);
        chunk.appendByte(',');
        appendCoordinate(&chunk, p[2] * coordinate_scale);
        chunk.appendByte(')');
    }
    try chunk.flush();
    try w.writeAll("));\n");

    try w.print("#{d}=TRIANGULATED_SURFACE_SET(", .{surface_id});
    try common.writeStepString(w, name);
    try w.print(",#{d},{d},(),(),(", .{ coordinates_id, mesh.nv });
    for (0..mesh.nt) |i| {
        try chunk.ensure(3 * tess.ChunkWriter.u32_max_len + 5);
        if (i != 0) chunk.appendByte(',');
        chunk.appendByte('(');
        chunk.appendU32(mesh.tris[i * 3] + 1);
        chunk.appendByte(',');
        chunk.appendU32(mesh.tris[i * 3 + 1] + 1);
        chunk.appendByte(',');
        chunk.appendU32(mesh.tris[i * 3 + 2] + 1);
        chunk.appendByte(')');
    }
    try chunk.flush();
    try w.writeAll("));\n");
    return surface_id;
}

test "tessellated STEP mesh set uses AP242 one-based triangle indices" {
    const a = std.testing.allocator;
    const verts = [_]f32{ 0, 0, 0, 1.5, 0, 0, 0, 2.25, 0 };
    const norms = [_]f32{ 0, 0, 1, 0, 0, 1, 0, 0, 1 };
    const tris = [_]u32{ 0, 1, 2 };
    var mesh = try Mesh.initCopy(a, &verts, &norms, &tris);
    defer mesh.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var next_id: usize = 14;
    const surface_id = try writeMeshSet(&aw.writer, "triangle", &mesh, null, 1, &next_id);
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    try std.testing.expectEqual(@as(usize, 15), surface_id);
    try std.testing.expectEqual(@as(usize, 16), next_id);
    try std.testing.expect(std.mem.indexOf(u8, out, "#14=CARTESIAN_POINT_LIST_3D('triangle',((0.,0.,0.),(1.5,0.,0.),(0.,2.25,0.)));") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#15=TRIANGULATED_SURFACE_SET('triangle',#14,3,(),(),((1,2,3)));") != null);
}

test "tessellated STEP coordinate formatting round trips f64 values" {
    const values = [_]f64{
        0,                               -1,                             16_777_216, 16_777_217, @as(f64, @as(f32, 0.1)),
        1.5,                             100000.125,                     131072.125, 0.0625,     8192.0625,
        @as(f64, 1000000.0625) * 0.3048, @as(f64, 1000000.125) * 0.3048, 1e30,       1e-90,
    };
    for (values) |value| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var chunk: tess.ChunkWriter = .{ .w = &output.writer };
        try chunk.ensure(tess.ChunkWriter.f64_max_len + 1);
        appendCoordinate(&chunk, value);
        try chunk.flush();
        try std.testing.expect(std.mem.indexOfScalar(u8, output.written(), '.') != null);
        try std.testing.expectEqual(value, try std.fmt.parseFloat(f64, output.written()));
    }
}
