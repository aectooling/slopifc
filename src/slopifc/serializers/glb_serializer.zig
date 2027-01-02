//! Binary glTF 2.0 from the shared render result. Binary payloads stream directly
//! from the owned chunks; only JSON metadata is buffered for its chunk length.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const native = host.native_geometry;
const prepared = host.prepared_geometry;
const real = host.edit_real;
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
    if (options.mesh_preview) flags |= prepared.glb_mesh_preview;
    if (options.scopes.building) flags |= prepared.prepare_flag_scope_building;
    if (options.scopes.analytical) flags |= prepared.prepare_flag_scope_analytical;
    if (options.scopes.void) flags |= prepared.prepare_flag_scope_void;
    if (options.subtractHostVoids()) flags |= prepared.prepare_flag_subtract_openings;
    return flags;
}

pub fn writePrepared(file: *common.IfcFile, storage: anytype, writer: *std.Io.Writer, options: common.ConvertGeomOptions) !common.ExportStats {
    if (storage.instance_geometry_indices.len == 0) return error.NoGeometryToExport;
    var filter = scope.ProductFilter.init(file, options);
    var stats: common.ExportStats = .{ .exported = storage.entity_express_ids.len };
    if (options.express_ids) |ids| {
        var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer selected.deinit(file.allocator);
        try selected.ensureTotalCapacity(file.allocator, @intCast(ids.len));
        for (ids) |id| selected.putAssumeCapacity(id, {});
        for (0..file.instanceCount()) |row| {
            if (!selected.contains(file.ids.items[row])) continue;
            if (filter.matchesAt(row)) stats.attempted += 1;
        }
    } else {
        for (0..file.instanceCount()) |row| {
            if (filter.matchesAt(row)) stats.attempted += 1;
        }
    }
    stats.skipped = stats.attempted -| stats.exported;
    for (storage.preview_source_triangles, 0..) |original, g| {
        const remaining = storage.geometry_index_counts[g] / 3;
        if (remaining == original) continue;
        stats.preview_meshes += 1;
        stats.preview_removed_triangles += original - remaining;
    }
    try writeResult(file, storage, writer);
    return stats;
}

// glTF reserves the all-ones index for primitive restart. The BIN chunk
// and the next vertex view remain four-byte aligned even for an odd count.
fn indexStride(preview: bool, vertices: u32) u32 {
    return if (preview and vertices <= std.math.maxInt(u16)) 2 else 4;
}

const Geometry = struct {
    base: u32,
    vertices: []const f32,
    indices: []const u32,
    bounds: []const f32,

    fn view(s: anytype, g: usize) Geometry {
        const base = s.geometry_vertex_offsets[g];
        const v = s.vertex_chunks.chunks[s.geometry_vertex_chunk_indices[g]];
        const i = s.index_chunks.chunks[s.geometry_index_chunk_indices[g]];
        return .{
            .base = base,
            .vertices = v[@as(usize, base) * 6 ..][0 .. @as(usize, s.geometry_vertex_counts[g]) * 6],
            .indices = i[s.geometry_index_offsets[g]..][0..s.geometry_index_counts[g]],
            .bounds = s.geometry_bounds[g * 6 ..][0..6],
        };
    }

    // Compare exactly the bytes that will be uploaded. Two chunks need
    // not use the same vertex base, and normals are part of the identity.
    fn same(a: Geometry, b: Geometry) bool {
        if (a.indices.len != b.indices.len or
            !std.mem.eql(u8, std.mem.sliceAsBytes(a.bounds), std.mem.sliceAsBytes(b.bounds)) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(a.vertices), std.mem.sliceAsBytes(b.vertices))) return false;
        for (a.indices, b.indices) |x, y| if (x - a.base != y - b.base) return false;
        return true;
    }
};

// Only accessor triples and their BIN ranges are shared. Keep every batch
// and node so materials, item IDs, names and transforms remain independent.
const Layout = struct {
    ids: []u32,
    unique: []u32,
    bytes: u32,

    fn init(a: std.mem.Allocator, s: anytype) !Layout {
        const count = s.geometry_vertex_counts.len;
        const ids = try a.alloc(u32, count);
        errdefer a.free(ids);
        var unique: std.ArrayList(u32) = .empty;
        defer unique.deinit(a);
        var lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer lookup.deinit(a);
        var bytes: u64 = 0;
        for (s.geometry_vertex_counts, s.geometry_index_counts, 0..) |vertices, indices, g| {
            const mesh = Geometry.view(s, g);
            if (!allFiniteF32(mesh.vertices) or !indicesInRange(mesh.indices, mesh.base, vertices)) return error.InvalidGeometry;
            const hash = std.hash.Wyhash.hash(indices, std.mem.sliceAsBytes(mesh.vertices));
            const entry = try lookup.getOrPut(a, hash);
            if (entry.found_existing and mesh.same(Geometry.view(s, entry.value_ptr.*))) {
                ids[g] = ids[entry.value_ptr.*];
                continue;
            }
            entry.value_ptr.* = @intCast(g);
            ids[g] = @intCast(unique.items.len);
            try unique.append(a, @intCast(g));
            const stride = indexStride(s.preview_source_triangles.len != 0, vertices);
            bytes += @as(u64, vertices) * 24 + std.mem.alignForward(u64, @as(u64, indices) * stride, 4);
            if (bytes > std.math.maxInt(u32)) return error.GeometryTooLarge;
        }
        return .{ .ids = ids, .unique = try unique.toOwnedSlice(a), .bytes = @intCast(bytes) };
    }

    fn deinit(self: Layout, a: std.mem.Allocator) void {
        a.free(self.ids);
        a.free(self.unique);
    }
};

fn allFiniteF32(values: []const f32) bool {
    const bits: []const u32 = @as([*]const u32, @ptrCast(values.ptr))[0..values.len];
    var i: usize = 0;
    if (comptime std.simd.suggestVectorLength(u32)) |vec_len| {
        const exp_mask: @Vector(vec_len, u32) = @splat(0x7f80_0000);
        while (i + vec_len <= bits.len) : (i += vec_len) {
            const v: @Vector(vec_len, u32) = bits[i..][0..vec_len].*;
            if (@reduce(.Or, (v & exp_mask) == exp_mask)) {
                @branchHint(.unlikely);
                return false;
            }
        }
    }
    for (bits[i..]) |b| if ((b & 0x7f80_0000) == 0x7f80_0000) return false;
    return true;
}

fn indicesInRange(indices: []const u32, vertex_offset: u32, vertex_count: u32) bool {
    if (vertex_offset <= std.math.maxInt(u32) - vertex_count) {
        @branchHint(.likely);
        var i: usize = 0;
        if (comptime std.simd.suggestVectorLength(u32)) |vec_len| {
            const v_off: @Vector(vec_len, u32) = @splat(vertex_offset);
            const v_cnt: @Vector(vec_len, u32) = @splat(vertex_count);
            while (i + vec_len <= indices.len) : (i += vec_len) {
                const v: @Vector(vec_len, u32) = indices[i..][0..vec_len].*;
                if (@reduce(.Or, (v -% v_off) >= v_cnt)) {
                    @branchHint(.unlikely);
                    return false;
                }
            }
        }
        for (indices[i..]) |idx| if ((idx -% vertex_offset) >= vertex_count) return false;
        return true;
    }
    for (indices) |idx| if (idx < vertex_offset or idx - vertex_offset >= vertex_count) return false;
    return true;
}

fn rebaseIndicesToBytes(comptime Index: type, dst: []u8, src: []const u32, vertex_offset: u32) void {
    const little = comptime builtin.cpu.arch.endian() == .little;
    var k: usize = 0;
    if (comptime std.simd.suggestVectorLength(u32)) |vec_len| {
        const v_off: @Vector(vec_len, u32) = @splat(vertex_offset);
        while (k + vec_len <= src.len) : (k += vec_len) {
            const v: @Vector(vec_len, u32) = src[k..][0..vec_len].*;
            var shifted: @Vector(vec_len, Index) = @truncate(v -% v_off);
            if (!little) shifted = @byteSwap(shifted);
            const arr: [vec_len]Index = shifted;
            @memcpy(dst[k * @sizeOf(Index) ..][0 .. vec_len * @sizeOf(Index)], std.mem.asBytes(&arr));
        }
    }
    while (k < src.len) : (k += 1) {
        const val = std.mem.nativeToLittle(Index, @intCast(src[k] - vertex_offset));
        @memcpy(dst[k * @sizeOf(Index) ..][0..@sizeOf(Index)], std.mem.asBytes(&val));
    }
}

fn writeRebasedIndices(comptime Index: type, writer: *std.Io.Writer, indices: []const u32, vertex_offset: u32) !void {
    const little = comptime builtin.cpu.arch.endian() == .little;
    if (Index == u32 and vertex_offset == 0 and little) {
        try writer.writeAll(std.mem.sliceAsBytes(indices));
        return;
    }
    var pos: usize = 0;
    if (writer.buffer.len >= 64) {
        while (pos < indices.len) {
            const remaining: usize = indices.len - pos;
            const min_count: usize = @min(remaining, 16);
            const dst = try writer.writableSliceGreedy(min_count * @sizeOf(Index));
            const n: usize = @min(remaining, dst.len / @sizeOf(Index));
            rebaseIndicesToBytes(Index, dst[0 .. n * @sizeOf(Index)], indices[pos..][0..n], vertex_offset);
            writer.advance(n * @sizeOf(Index));
            pos += n;
        }
        return;
    }
    var batch: [1024]Index = undefined;
    while (pos < indices.len) {
        const n: usize = @min(batch.len, indices.len - pos);
        const bytes = std.mem.sliceAsBytes(batch[0..n]);
        rebaseIndicesToBytes(Index, bytes, indices[pos..][0..n], vertex_offset);
        try writer.writeAll(bytes);
        pos += n;
    }
}

fn writeResult(file: *common.IfcFile, storage: anytype, writer: *std.Io.Writer) !void {
    // Validate every source range, including duplicates, before writing.
    const layout = try Layout.init(file.allocator, storage);
    defer layout.deinit(file.allocator);
    const bin_len = layout.bytes;
    if (!allFiniteF32(storage.instance_matrices)) return error.InvalidGeometry;
    for (storage.model_origin) |value| if (!std.math.isFinite(value)) return error.InvalidGeometry;
    if (!allFiniteF32(storage.geometry_bounds)) return error.InvalidGeometry;
    for (storage.material_rgba) |value| if (!std.math.isFinite(value) or value < 0 or value > 1) return error.InvalidGeometry;

    // Pre-size JSON buffer from exact entity counts to avoid growth copies;
    // fall back to empty init under tight memory limits.
    const estimated = estimateJsonSize(storage);
    var json: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(file.allocator, estimated) catch .init(file.allocator);
    defer json.deinit();
    try writeMetadataJson(file, storage, layout, &json);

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
    for (layout.unique) |geometry| {
        const mesh = Geometry.view(storage, geometry);
        const vertices = mesh.vertices;
        // GLB is little-endian regardless of the host architecture.
        if (comptime builtin.cpu.arch.endian() == .little) {
            try writer.writeAll(std.mem.sliceAsBytes(vertices));
        } else {
            for (vertices) |value| try writer.writeInt(u32, @bitCast(value), .little);
        }
        if (indexStride(storage.preview_source_triangles.len != 0, storage.geometry_vertex_counts[geometry]) == 2) {
            try writeRebasedIndices(u16, writer, mesh.indices, mesh.base);
            if (mesh.indices.len % 2 != 0) try writer.writeAll(&.{ 0, 0 });
        } else try writeRebasedIndices(u32, writer, mesh.indices, mesh.base);
    }
}

fn estimateJsonSize(storage: anytype) usize {
    return @as(usize, 512) +|
        (storage.instance_geometry_indices.len *| 320) +|
        (storage.batch_geometry_indices.len *| 96) +|
        (storage.geometry_vertex_counts.len *| 448) +|
        ((storage.material_rgba.len / 4) *| 128);
}

const JsonBuf = struct {
    allocating: *std.Io.Writer.Allocating,
    const f64_max_len = std.fmt.float.bufferSize(.decimal, f64);

    inline fn ensure(self: *JsonBuf, n: usize) error{OutOfMemory}!void {
        const w = &self.allocating.writer;
        if (w.buffer.len - w.end >= n) {
            @branchHint(.likely);
            return;
        }
        try self.allocating.ensureUnusedCapacity(n);
    }

    inline fn bytes(self: *JsonBuf, s: []const u8) void {
        const w = &self.allocating.writer;
        @memcpy(w.buffer[w.end..][0..s.len], s);
        w.end += s.len;
    }

    inline fn byte(self: *JsonBuf, b: u8) void {
        const w = &self.allocating.writer;
        w.buffer[w.end] = b;
        w.end += 1;
    }

    inline fn uint32(self: *JsonBuf, v: u32) void {
        const w = &self.allocating.writer;
        w.end += real.formatU32(w.buffer[w.end..], v);
    }

    inline fn uint64(self: *JsonBuf, v: u64) void {
        const w = &self.allocating.writer;
        w.end += real.formatU64(w.buffer[w.end..], v);
    }

    inline fn float(self: *JsonBuf, value: anytype) void {
        const x: f64 = @floatCast(value);
        const bits: u64 = @bitCast(x);
        const w = &self.allocating.writer;
        if (bits == 0) {
            w.buffer[w.end] = '0';
            w.end += 1;
            return;
        }
        if (bits == comptime @as(u64, @bitCast(@as(f64, 1.0)))) {
            w.buffer[w.end] = '1';
            w.end += 1;
            return;
        }
        if (bits == comptime @as(u64, @bitCast(@as(f64, -1.0)))) {
            w.buffer[w.end..][0..2].* = "-1".*;
            w.end += 2;
            return;
        }
        const dst = w.buffer[w.end..];
        if (real.formatDecimalPlain(f64, x, dst)) |n| {
            w.end += n;
            return;
        }
        w.end += (std.fmt.float.render(dst, x, .{ .mode = .decimal }) catch unreachable).len;
    }

    inline fn floatSlice(self: *JsonBuf, comptime n: usize, values: *const [n]f32) void {
        inline for (0..n) |i| {
            if (i != 0) self.byte(',');
            self.float(values[i]);
        }
    }

    fn writeBytes(self: *JsonBuf, s: []const u8) error{OutOfMemory}!void {
        try self.ensure(s.len);
        self.bytes(s);
    }

    /// Matches `std.json.Stringify.write([]const u8)`: direct copy for plain
    /// ASCII, JSON escaping for valid UTF-8, byte-array for invalid UTF-8.
    fn jsonString(self: *JsonBuf, s: []const u8) error{OutOfMemory}!void {
        if (isPlainAsciiJson(s)) {
            @branchHint(.likely);
            if (s.len > std.math.maxInt(usize) - 2) return error.OutOfMemory;
            try self.ensure(s.len + 2);
            self.byte('"');
            self.bytes(s);
            self.byte('"');
            return;
        }
        return self.jsonStringSlow(s);
    }

    noinline fn jsonStringSlow(self: *JsonBuf, s: []const u8) error{OutOfMemory}!void {
        @branchHint(.cold);
        if (std.unicode.utf8ValidateSlice(s)) {
            std.json.Stringify.encodeJsonString(s, .{}, &self.allocating.writer) catch return error.OutOfMemory;
            return;
        }
        if (s.len > (std.math.maxInt(usize) - 2) / 4) return error.OutOfMemory;
        try self.ensure(2 + s.len * 4);
        self.byte('[');
        for (s, 0..) |b, i| {
            if (i != 0) self.byte(',');
            self.uint32(b);
        }
        self.byte(']');
    }
};

fn isPlainAsciiJson(s: []const u8) bool {
    var i: usize = 0;
    if (comptime std.simd.suggestVectorLength(u8)) |vec_len| {
        const Vec = @Vector(vec_len, u8);
        const low: Vec = @splat(0x20);
        const high: Vec = @splat(0x7f);
        const quote: Vec = @splat('"');
        const slash: Vec = @splat('\\');
        while (i + vec_len <= s.len) : (i += vec_len) {
            const v: Vec = s[i..][0..vec_len].*;
            if (@reduce(.Or, (v < low) | (v >= high) | (v == quote) | (v == slash))) return false;
        }
    }
    for (s[i..]) |c| if (c < 0x20 or c >= 0x7f or c == '"' or c == '\\') return false;
    return true;
}

fn writeChildren(jb: *JsonBuf, instance_count: usize) error{OutOfMemory}!void {
    // One comma and up to ten decimal digits per u32 instance index.
    var idx: usize = 0;
    while (idx < instance_count) {
        const chunk: usize = @min(1024, instance_count - idx);
        try jb.ensure(chunk * 11);
        for (idx..idx + chunk) |index| {
            if (index != 0) jb.byte(',');
            jb.uint64(index + 1);
        }
        idx += chunk;
    }
}

test "GLB child indices span a full chunk and a one-element tail" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var jb: JsonBuf = .{ .allocating = &out };
    try writeChildren(&jb, 0);
    try std.testing.expectEqual(0, out.written().len);
    try writeChildren(&jb, 1025);
    var children = std.mem.splitScalar(u8, out.written(), ',');
    for (1..1026) |i| {
        const token = children.next() orelse return error.MissingChild;
        try std.testing.expectEqual(i, try std.fmt.parseInt(usize, token, 10));
    }
    try std.testing.expect(children.next() == null);
}

/// Bit-identical direct serializer for glTF 2.0 metadata JSON.
fn writeMetadataJson(file: *common.IfcFile, s: anytype, layout: Layout, allocating: *std.Io.Writer.Allocating) error{OutOfMemory}!void {
    var jb: JsonBuf = .{ .allocating = allocating };

    // IFC +Z up -> glTF +Y up, with the rebased origin restored in f64.
    try jb.ensure(192 + 3 * JsonBuf.f64_max_len);
    jb.bytes("{\"asset\":{\"version\":\"2.0\",\"generator\":\"slopifc\"},\"scene\":0,\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"name\":\"IFC model (metres)\",\"matrix\":[1,0,0,0,0,0,-1,0,0,1,0,0,");
    jb.float(s.model_origin[0]);
    jb.byte(',');
    jb.float(s.model_origin[2]);
    jb.byte(',');
    jb.float(-s.model_origin[1]);
    jb.bytes(",1],\"children\":[");

    try writeChildren(&jb, s.instance_geometry_indices.len);
    try jb.writeBytes("]}");

    for (s.batch_instance_offsets, s.batch_instance_counts, 0..) |offset, count, batch| {
        for (offset..@as(usize, offset) + count) |instance| {
            const entity_id = s.entity_express_ids[s.instance_entity_indices[instance]];
            const item_id = s.geometry_representation_item_ids[s.instance_geometry_indices[instance]];
            const entity = file.byId(entity_id);
            try jb.ensure(32 + 16 * (JsonBuf.f64_max_len + 1));
            jb.bytes(",{\"mesh\":");
            jb.uint64(batch);
            jb.bytes(",\"matrix\":[");
            jb.floatSlice(16, s.instance_matrices[instance * 16 ..][0..16]);
            jb.byte(']');
            if (entity) |e| if (common.nameOf(e)) |name| {
                try jb.writeBytes(",\"name\":");
                try jb.jsonString(name);
            };
            try jb.ensure(112);
            jb.bytes(",\"extras\":{\"ifcExpressId\":\"");
            jb.uint64(entity_id);
            jb.bytes("\",\"ifcRepresentationItemId\":\"");
            jb.uint64(item_id);
            jb.byte('"');
            if (entity) |e| if (common.guidOf(e)) |guid| {
                try jb.writeBytes(",\"ifcGlobalId\":");
                try jb.jsonString(guid);
            };
            try jb.writeBytes("}}");
        }
    }

    try jb.writeBytes("],\"meshes\":[");
    for (s.batch_geometry_indices, s.batch_material_indices, 0..) |geometry, material, i| {
        try jb.ensure(160);
        if (i != 0) jb.byte(',');
        const g3: u64 = @as(u64, layout.ids[geometry]) * 3;
        jb.bytes("{\"primitives\":[{\"attributes\":{\"POSITION\":");
        jb.uint64(g3);
        jb.bytes(",\"NORMAL\":");
        jb.uint64(g3 + 1);
        jb.bytes("},\"indices\":");
        jb.uint64(g3 + 2);
        jb.bytes(",\"material\":");
        jb.uint32(material);
        jb.bytes("}]");
        if (s.preview_source_triangles.len != 0 and s.preview_source_triangles[geometry] != s.geometry_index_counts[geometry] / 3) {
            try jb.ensure(96);
            jb.bytes(",\"extras\":{\"slopifcMeshPreview\":true,\"originalTriangles\":");
            jb.uint32(s.preview_source_triangles[geometry]);
            jb.byte('}');
        }
        jb.byte('}');
    }

    try jb.writeBytes("],\"materials\":[");
    for (0..s.material_rgba.len / 4) |index| {
        const rgba = s.material_rgba[index * 4 ..][0..4];
        try jb.ensure(16);
        if (index != 0) jb.byte(',');
        jb.bytes("{\"name\":");
        try jb.jsonString(s.material_name_data[s.material_name_offsets[index]..s.material_name_offsets[index + 1]]);
        try jb.ensure(112 + 4 * (JsonBuf.f64_max_len + 1));
        jb.bytes(",\"pbrMetallicRoughness\":{\"baseColorFactor\":[");
        jb.floatSlice(4, rgba);
        jb.bytes("],\"metallicFactor\":0,\"roughnessFactor\":1},\"alphaMode\":\"");
        jb.bytes(if (rgba[3] < 1) "BLEND\"}" else "OPAQUE\"}");
    }

    try jb.ensure(64);
    jb.bytes("],\"buffers\":[{\"byteLength\":");
    jb.uint32(layout.bytes);
    jb.bytes("}],\"bufferViews\":[");
    var byte_offset: u32 = 0;
    for (layout.unique, 0..) |g, i| {
        const vertices = s.geometry_vertex_counts[g];
        const indices = s.geometry_index_counts[g];
        const vertex_bytes = vertices * 24;
        const index_bytes = indices * indexStride(s.preview_source_triangles.len != 0, vertices);
        try jb.ensure(192);
        if (i != 0) jb.byte(',');
        jb.bytes("{\"buffer\":0,\"byteOffset\":");
        jb.uint32(byte_offset);
        jb.bytes(",\"byteLength\":");
        jb.uint32(vertex_bytes);
        jb.bytes(",\"byteStride\":24,\"target\":34962},{\"buffer\":0,\"byteOffset\":");
        byte_offset += vertex_bytes;
        jb.uint32(byte_offset);
        jb.bytes(",\"byteLength\":");
        jb.uint32(index_bytes);
        jb.bytes(",\"target\":34963}");
        byte_offset += std.mem.alignForward(u32, index_bytes, 4);
    }

    try jb.writeBytes("],\"accessors\":[");
    for (layout.unique, 0..) |geometry, i| {
        const vertices = s.geometry_vertex_counts[geometry];
        const indices = s.geometry_index_counts[geometry];
        const bounds = s.geometry_bounds[geometry * 6 ..][0..6];
        const bv: u64 = @as(u64, i) * 2;
        try jb.ensure(320 + 6 * (JsonBuf.f64_max_len + 1));
        if (i != 0) jb.byte(',');
        jb.bytes("{\"bufferView\":");
        jb.uint64(bv);
        jb.bytes(",\"componentType\":5126,\"count\":");
        jb.uint32(vertices);
        jb.bytes(",\"type\":\"VEC3\",\"min\":[");
        jb.floatSlice(3, bounds[0..3]);
        jb.bytes("],\"max\":[");
        jb.floatSlice(3, bounds[3..6]);
        jb.bytes("]},{\"bufferView\":");
        jb.uint64(bv);
        jb.bytes(",\"byteOffset\":12,\"componentType\":5126,\"count\":");
        jb.uint32(vertices);
        jb.bytes(",\"type\":\"VEC3\"},{\"bufferView\":");
        jb.uint64(bv + 1);
        jb.bytes(if (indexStride(s.preview_source_triangles.len != 0, vertices) == 2) ",\"componentType\":5123,\"count\":" else ",\"componentType\":5125,\"count\":");
        jb.uint32(indices);
        jb.bytes(",\"type\":\"SCALAR\"}");
    }
    try jb.writeBytes("]}");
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

test "GLB SIMD validation, JSON parity, and index rebasing" {
    const a = std.testing.allocator;
    var verts: [35]f32 = @splat(1.25);
    try std.testing.expect(allFiniteF32(&verts));
    for (0..verts.len) |pos| {
        for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
            verts[pos] = bad;
            try std.testing.expect(!allFiniteF32(&verts));
            verts[pos] = 1.25;
        }
    }

    var idxs: [35]u32 = undefined;
    for (&idxs, 0..) |*slot, i| slot.* = @intCast(100 + (i % 12));
    try std.testing.expect(indicesInRange(&idxs, 100, 12));
    for (0..idxs.len) |pos| {
        const saved = idxs[pos];
        idxs[pos] = 99;
        try std.testing.expect(!indicesInRange(&idxs, 100, 12));
        idxs[pos] = 112;
        try std.testing.expect(!indicesInRange(&idxs, 100, 12));
        idxs[pos] = saved;
    }
    try std.testing.expect(indicesInRange(&.{ 0xffff_fffe, 0xffff_ffff }, 0xffff_fffe, 2));
    try std.testing.expect(!indicesInRange(&.{ 0xffff_fffd, 0xffff_ffff }, 0xffff_fffe, 2));

    for ([_]f32{ 0.0, -0.0, 1.0, -1.0, 0.5, 1.0 / 3.0, -12345.678, 1e-30, 1e30, std.math.floatTrueMin(f32), -std.math.floatMax(f32) }) |v| {
        var expected: std.Io.Writer.Allocating = .init(a);
        defer expected.deinit();
        try std.json.Stringify.value(v, .{}, &expected.writer);
        var actual: std.Io.Writer.Allocating = .init(a);
        defer actual.deinit();
        var jb: JsonBuf = .{ .allocating = &actual };
        try jb.ensure(JsonBuf.f64_max_len);
        jb.float(v);
        try std.testing.expectEqualStrings(expected.written(), actual.written());
    }
    for ([_][]const u8{ "", "2O2Fr$t4X7Zf8NOew3FLOH", "quote\"slash\\ctrl\x01\n\t\r", "caf\xc3\xa9 \xf0\x9f\x8f\xa0", "invalid\xff\xfeutf8" }) |s| {
        var expected: std.Io.Writer.Allocating = .init(a);
        defer expected.deinit();
        try std.json.Stringify.value(s, .{}, &expected.writer);
        var actual: std.Io.Writer.Allocating = .init(a);
        defer actual.deinit();
        var jb: JsonBuf = .{ .allocating = &actual };
        try jb.jsonString(s);
        try std.testing.expectEqualStrings(expected.written(), actual.written());
    }

    var src: [67]u32 = undefined;
    var expected_bin: [67 * 4]u8 = undefined;
    for (&src, 0..) |*slot, i| {
        slot.* = @intCast(500 + i * 3);
        std.mem.writeInt(u32, expected_bin[i * 4 ..][0..4], slot.* - 500, .little);
    }
    var buffered_out: std.Io.Writer.Allocating = try .initCapacity(a, 128);
    defer buffered_out.deinit();
    try writeRebasedIndices(u32, &buffered_out.writer, &src, 500);
    try std.testing.expectEqualSlices(u8, &expected_bin, buffered_out.written());

    var tiny_out: [67 * 4]u8 = undefined;
    var fixed_w = std.Io.Writer.fixed(&tiny_out);
    try writeRebasedIndices(u32, &fixed_w, &src, 500);
    try std.testing.expectEqualSlices(u8, &expected_bin, fixed_w.buffered());
}

fn jsonNumber(value: std.json.Value) f64 {
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => unreachable,
    };
}

test "preview rebases before narrowing and reserves the restart value" {
    try std.testing.expectEqual(2, indexStride(true, 65535));
    try std.testing.expectEqual(4, indexStride(true, 65536));
    try std.testing.expectEqual(4, indexStride(false, 3));
    var raw: [66]u8 = undefined;
    var indices: [33]u32 = undefined;
    for (&indices, 0..) |*value, i| value.* = 1000000 + @as(u32, @intCast(i * 2047));
    indices[32] = 1000000 + 65534;
    var fixed: std.Io.Writer = .fixed(&raw);
    try writeRebasedIndices(u16, &fixed, &indices, 1000000);
    for (indices, 0..) |index, i| try std.testing.expectEqual(index - 1000000, std.mem.readInt(u16, raw[2 * i ..][0..2], .little));
}

test "GLB shares payload across bases but distinguishes winding and normals" {
    const a = std.testing.allocator;
    const points = [_]f32{ 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 1 };
    var vertices = points ++ points ++ points ++ points;
    vertices[3 * points.len + 5] = -1;
    var indices = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 8, 7, 9, 10, 11 };
    const zero: [4]u32 = @splat(0);
    const counts: [4]u32 = @splat(3);
    const offsets = [_]u32{ 0, 3, 6, 9 };
    const box = [_]f32{ 0, 0, 0, 1, 1, 0 };
    const bounds = box ++ box ++ box ++ box;
    const storage = .{
        .geometry_vertex_counts = &counts,
        .geometry_index_counts = &counts,
        .geometry_vertex_offsets = &offsets,
        .geometry_index_offsets = &offsets,
        .geometry_vertex_chunk_indices = &zero,
        .geometry_index_chunk_indices = &zero,
        .geometry_bounds = &bounds,
        .vertex_chunks = .{ .chunks = [_][]const f32{&vertices} },
        .index_chunks = .{ .chunks = [_][]const u32{&indices} },
        .preview_source_triangles = &[_]u32{},
    };
    const layout = try Layout.init(a, storage);
    defer layout.deinit(a);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 1, 2 }, layout.ids);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3 }, layout.unique);
    try std.testing.expectEqual(3 * (72 + 12), layout.bytes);
    indices[4] = 1;
    try std.testing.expectError(error.InvalidGeometry, Layout.init(a, storage));
}
