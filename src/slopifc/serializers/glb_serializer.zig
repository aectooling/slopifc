//! Binary glTF 2.0 from the shared render result. Binary payloads stream directly
//! from the owned chunks; only JSON metadata is buffered for its chunk length.
const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const native = host.native_geometry;
const prepared = host.prepared_geometry;
const scope = host.scope;

pub fn write(file: *common.IfcFile, writer: *std.Io.Writer, options: common.ConvertGeomOptions) !common.ExportStats {
    var result = try native.buildSelectedForGlb(file.allocator, file, prepareFlags(options), null, options.express_ids, options.diagnostics, options.curve_quality);
    defer result.render_storage.deinit(file.allocator);
    return writePrepared(file, &result.render_storage, writer, options);
}

/// The WASM adapter uses its existing builder specialization and owned storage.
pub fn prepareFlags(options: common.ConvertGeomOptions) u32 {
    var flags: u32 = prepared.prepare_flag_include_normals | prepared.prepare_flag_crease_normals | prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_coordinate_to_origin;
    if (options.scopes.building) flags |= prepared.prepare_flag_scope_building;
    if (options.scopes.analytical) flags |= prepared.prepare_flag_scope_analytical;
    if (options.scopes.void) flags |= prepared.prepare_flag_scope_void;
    if (options.subtractHostVoids()) flags |= prepared.prepare_flag_subtract_openings;
    return flags;
}

pub fn writePrepared(file: *common.IfcFile, storage: anytype, writer: *std.Io.Writer, options: common.ConvertGeomOptions) !common.ExportStats {
    if (storage.instance_geometry_indices.len == 0) return error.NoGeometryToExport;
    var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer selected.deinit(file.allocator);
    if (options.express_ids) |ids| for (ids) |id| {
        try selected.put(file.allocator, id, {});
    };
    var filter = scope.ProductFilter.init(file, options);
    var stats: common.ExportStats = .{ .exported = storage.entity_express_ids.len };
    for (0..file.instanceCount()) |row| {
        if (options.express_ids != null and !selected.contains(file.ids.items[row])) continue;
        if (filter.matchesAt(row)) stats.attempted += 1;
    }
    stats.skipped = stats.attempted -| stats.exported;
    try writeResult(file, storage, writer);
    return stats;
}

fn binaryLength(storage: anytype) !u32 {
    var bytes: u64 = 0;
    for (storage.geometry_vertex_counts, storage.geometry_index_counts) |vertices, indices| {
        bytes += @as(u64, vertices) * 24 + @as(u64, indices) * 4;
        if (bytes > std.math.maxInt(u32)) return error.GeometryTooLarge;
    }
    return @intCast(bytes);
}

fn writeResult(file: *common.IfcFile, storage: anytype, writer: *std.Io.Writer) !void {
    const bin_len = try binaryLength(storage);
    // glTF forbids non-finite numbers. Reject them before publishing a header.
    for (storage.geometry_vertex_counts, storage.geometry_index_counts, 0..) |vertex_count, index_count, geometry| {
        const vertex_offset: usize = storage.geometry_vertex_offsets[geometry];
        const vertices = storage.vertex_chunks.chunks[storage.geometry_vertex_chunk_indices[geometry]][vertex_offset * 6 ..][0 .. @as(usize, vertex_count) * 6];
        for (vertices) |value| if (!std.math.isFinite(value)) return error.InvalidGeometry;
        const indices = storage.index_chunks.chunks[storage.geometry_index_chunk_indices[geometry]][storage.geometry_index_offsets[geometry]..][0..index_count];
        for (indices) |index| if (index < vertex_offset or index - vertex_offset >= vertex_count) return error.InvalidGeometry;
    }
    for (storage.instance_matrices) |value| if (!std.math.isFinite(value)) return error.InvalidGeometry;
    for (storage.model_origin) |value| if (!std.math.isFinite(value)) return error.InvalidGeometry;
    for (storage.geometry_bounds) |value| if (!std.math.isFinite(value)) return error.InvalidGeometry;
    for (storage.material_rgba) |value| if (!std.math.isFinite(value) or value < 0 or value > 1) return error.InvalidGeometry;
    var json: std.Io.Writer.Allocating = .init(file.allocator);
    defer json.deinit();
    std.json.Stringify.value(Metadata(@TypeOf(storage.*)){ .file = file, .storage = storage, .bin_len = bin_len }, .{ .emit_null_optional_fields = false }, &json.writer) catch return error.OutOfMemory;
    const json_size = std.math.cast(u32, json.written().len) orelse return error.GeometryTooLarge;
    const json_len = (std.math.add(u32, json_size, 3) catch return error.GeometryTooLarge) & ~@as(u32, 3);
    const total_len = std.math.cast(u32, @as(u64, 28) + json_len + bin_len) orelse return error.GeometryTooLarge;
    try writer.writeAll("glTF");
    try writer.writeInt(u32, 2, .little);
    try writer.writeInt(u32, total_len, .little);
    try writer.writeInt(u32, json_len, .little);
    try writer.writeAll("JSON");
    try writer.writeAll(json.written());
    try writer.splatByteAll(' ', json_len - json.written().len);
    try writer.writeInt(u32, bin_len, .little);
    try writer.writeAll("BIN\x00");
    for (storage.geometry_vertex_counts, storage.geometry_index_counts, 0..) |vertex_count, index_count, geometry| {
        const vertex_offset: usize = storage.geometry_vertex_offsets[geometry];
        const vertices = storage.vertex_chunks.chunks[storage.geometry_vertex_chunk_indices[geometry]][vertex_offset * 6 ..][0 .. @as(usize, vertex_count) * 6];
        // GLB is little-endian regardless of the host architecture.
        if (@import("builtin").cpu.arch.endian() == .little) {
            try writer.writeAll(std.mem.sliceAsBytes(vertices));
        } else {
            for (vertices) |value| try writer.writeInt(u32, @bitCast(value), .little);
        }
        const index_offset: usize = storage.geometry_index_offsets[geometry];
        const indices = storage.index_chunks.chunks[storage.geometry_index_chunk_indices[geometry]][index_offset..][0..index_count];
        if (vertex_offset == 0 and @import("builtin").cpu.arch.endian() == .little) {
            try writer.writeAll(std.mem.sliceAsBytes(indices));
        } else {
            var batch: [1024]u32 = undefined;
            var pos: usize = 0;
            while (pos < indices.len) {
                const n: usize = @min(batch.len, indices.len - pos);
                for (indices[pos..][0..n], 0..) |index, k| {
                    batch[k] = std.mem.nativeToLittle(u32, @intCast(index - vertex_offset));
                }
                try writer.writeAll(std.mem.sliceAsBytes(batch[0..n]));
                pos += n;
            }
        }
    }
}

fn Metadata(comptime StorageType: type) type {
    return struct {
        file: *common.IfcFile,
        storage: *const StorageType,
        bin_len: u32,

        pub fn jsonStringify(self: @This(), json: *std.json.Stringify) !void {
            const s = self.storage;
            try json.beginObject();
            try json.objectField("asset");
            try json.write(.{ .version = "2.0", .generator = "slopifc" });
            try json.objectField("scene");
            try json.write(@as(u32, 0));
            try json.objectField("scenes");
            try json.write(.{.{ .nodes = [_]u32{0} }});
            try json.objectField("nodes");
            try json.beginArray();
            try json.beginObject();
            try json.objectField("name");
            try json.write("IFC model (metres)");
            // IFC +Z up -> glTF +Y up, with the rebased origin restored in f64.
            try json.objectField("matrix");
            try json.write([_]f64{ 1, 0, 0, 0, 0, 0, -1, 0, 0, 1, 0, 0, s.model_origin[0], s.model_origin[2], -s.model_origin[1], 1 });
            try json.objectField("children");
            try json.beginArray();
            for (0..s.instance_geometry_indices.len) |index| try json.write(index + 1);
            try json.endArray();
            try json.endObject();
            for (s.batch_instance_offsets, s.batch_instance_counts, 0..) |offset, count, batch| {
                for (offset..@as(usize, offset) + count) |instance| {
                    const entity_id = s.entity_express_ids[s.instance_entity_indices[instance]];
                    const item_id = s.geometry_representation_item_ids[s.instance_geometry_indices[instance]];
                    var id_buffer: [20]u8 = undefined;
                    var item_buffer: [20]u8 = undefined;
                    const entity = self.file.byId(entity_id);
                    try json.write(.{
                        .mesh = batch,
                        .matrix = s.instance_matrices[instance * 16 ..][0..16],
                        .name = if (entity) |e| common.nameOf(e) else null,
                        .extras = .{
                            .ifcExpressId = std.fmt.bufPrint(&id_buffer, "{d}", .{entity_id}) catch unreachable,
                            .ifcRepresentationItemId = std.fmt.bufPrint(&item_buffer, "{d}", .{item_id}) catch unreachable,
                            .ifcGlobalId = if (entity) |e| common.guidOf(e) else null,
                        },
                    });
                }
            }
            try json.endArray();
            try json.objectField("meshes");
            try json.beginArray();
            for (s.batch_geometry_indices, s.batch_material_indices) |geometry, material| {
                try json.write(.{ .primitives = .{.{
                    .attributes = .{ .POSITION = geometry * 3, .NORMAL = geometry * 3 + 1 },
                    .indices = geometry * 3 + 2,
                    .material = material,
                }} });
            }
            try json.endArray();
            try json.objectField("materials");
            try json.beginArray();
            for (0..s.material_rgba.len / 4) |index| {
                const rgba = s.material_rgba[index * 4 ..][0..4];
                const name_start = s.material_name_offsets[index];
                const name_end = s.material_name_offsets[index + 1];
                try json.write(.{
                    .name = s.material_name_data[name_start..name_end],
                    .pbrMetallicRoughness = .{ .baseColorFactor = rgba, .metallicFactor = @as(f32, 0), .roughnessFactor = @as(f32, 1) },
                    .alphaMode = if (rgba[3] < 1) @as([]const u8, "BLEND") else "OPAQUE",
                });
            }
            try json.endArray();
            try json.objectField("buffers");
            try json.write(.{.{ .byteLength = self.bin_len }});
            try json.objectField("bufferViews");
            try json.beginArray();
            var byte_offset: u32 = 0;
            for (s.geometry_vertex_counts, s.geometry_index_counts) |vertices, indices| {
                const vertex_bytes = vertices * 24;
                const index_bytes = indices * 4;
                try json.write(.{ .buffer = @as(u32, 0), .byteOffset = byte_offset, .byteLength = vertex_bytes, .byteStride = @as(u32, 24), .target = @as(u32, 34962) });
                byte_offset += vertex_bytes;
                try json.write(.{ .buffer = @as(u32, 0), .byteOffset = byte_offset, .byteLength = index_bytes, .target = @as(u32, 34963) });
                byte_offset += index_bytes;
            }
            try json.endArray();
            try json.objectField("accessors");
            try json.beginArray();
            for (s.geometry_vertex_counts, s.geometry_index_counts, 0..) |vertices, indices, geometry| {
                const bounds = s.geometry_bounds[geometry * 6 ..][0..6];
                try json.write(.{ .bufferView = geometry * 2, .componentType = @as(u32, 5126), .count = vertices, .type = "VEC3", .min = bounds[0..3], .max = bounds[3..6] });
                try json.write(.{ .bufferView = geometry * 2, .byteOffset = @as(u32, 12), .componentType = @as(u32, 5126), .count = vertices, .type = "VEC3" });
                try json.write(.{ .bufferView = geometry * 2 + 1, .componentType = @as(u32, 5125), .count = indices, .type = "SCALAR" });
            }
            try json.endArray();
            try json.endObject();
        }
    };
}

test "GLB preserves instances, identity, metre units, transparency and coordinate frame" {
    const a = std.testing.allocator;
    var file = common.IfcFile.init(a, "geometry.ifc");
    defer file.deinit();
    try file.loadFromBytes(@embedFile("../testing/geometry.ifc.txt"));
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    const stats = try write(&file, &output.writer, .{});
    try std.testing.expectEqual(@as(usize, 2), stats.exported);
    const bytes = output.written();
    try std.testing.expectEqualStrings("glTF", bytes[0..4]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[4..8], .little));
    try std.testing.expectEqual(bytes.len, std.mem.readInt(u32, bytes[8..12], .little));
    const json_len = std.mem.readInt(u32, bytes[12..16], .little);
    try std.testing.expectEqual(@as(u32, 0), json_len % 4);
    try std.testing.expectEqualStrings("JSON", bytes[16..20]);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes[20..][0..json_len], .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const nodes = root.get("nodes").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try std.testing.expectEqual(@as(usize, 1), root.get("meshes").?.array.items.len);
    try std.testing.expectEqual(nodes[1].object.get("mesh").?.integer, nodes[2].object.get("mesh").?.integer);
    try std.testing.expectEqualStrings("4294967396", nodes[2].object.get("extras").?.object.get("ifcExpressId").?.string);
    const material = root.get("materials").?.array.items[0].object;
    try std.testing.expectEqualStrings("BLEND", material.get("alphaMode").?.string);
    const rgba = material.get("pbrMetallicRoughness").?.object.get("baseColorFactor").?.array.items;
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), jsonNumber(rgba[3]), 0.00001);
    const accessor = root.get("accessors").?.array.items[0].object;
    // Six sharp faces with four independent corners, shared by both nodes.
    try std.testing.expectEqual(24, accessor.get("count").?.integer);
    try std.testing.expectEqual(24, root.get("accessors").?.array.items[1].object.get("count").?.integer);
    const minimum = accessor.get("min").?.array.items;
    const maximum = accessor.get("max").?.array.items;
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), jsonNumber(maximum[0]) - jsonNumber(minimum[0]), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f64, 3), jsonNumber(maximum[2]) - jsonNumber(minimum[2]), 0.00001);
    const transform = nodes[0].object.get("matrix").?.array.items;
    try std.testing.expectEqual(@as(f64, -1), jsonNumber(transform[6]));
    try std.testing.expectEqual(@as(f64, 1), jsonNumber(transform[9]));
    const first = nodes[1].object.get("matrix").?.array.items;
    const second = nodes[2].object.get("matrix").?.array.items;
    try std.testing.expectApproxEqAbs(@as(f64, 1000), jsonNumber(transform[12]) + jsonNumber(first[12]), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f64, 1002), jsonNumber(transform[12]) + jsonNumber(second[12]), 0.00001);
    const bin_header = bytes[20 + json_len ..][0..8];
    try std.testing.expectEqualStrings("BIN\x00", bin_header[4..8]);
    try std.testing.expectEqual(bytes.len - 28 - json_len, std.mem.readInt(u32, bin_header[0..4], .little));
}

fn jsonNumber(value: std.json.Value) f64 {
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => unreachable,
    };
}
