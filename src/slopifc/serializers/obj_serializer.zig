//! Wavefront OBJ serializer with tessellated geometry and optional MTL sidecar.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const tess = @import("tess.zig");
const Mesh = host.mesh.Mesh;
const geom = host.geom;
const color_mod = host.color;
const mat_table_mod = host.material_table;
const MaterialTable = mat_table_mod.MaterialTable;
const IfcFile = common.IfcFile;

/// Serialize as Wavefront OBJ. Optional `w_mtl`/`mtl_basename` emit a sidecar MTL.
pub fn write(
    file: *IfcFile,
    w: *std.Io.Writer,
    w_mtl: ?*std.Io.Writer,
    mtl_basename: ?[]const u8,
    geom_opts: common.ConvertGeomOptions,
) !common.ExportStats {
    const schema = file.header.schemaName() orelse "(unknown)";

    var color_index = try color_mod.ColorIndex.build(file, geom.targetAllocator());
    defer color_index.deinit(geom.targetAllocator());
    var options = geom_opts;
    options.internal_colors = &color_index;
    var prepared = try tess.PreparedGeometry.init(file, options, false, .stream, geom.targetAllocator());
    defer prepared.deinit();
    const a = prepared.allocator();
    const element_count = prepared.exportable.len;

    try w.writeAll("# slopifc Wavefront OBJ export\n");
    try w.print("# length unit to metres: {d}\n", .{host.units.resolveLength(file).scale_to_metres});
    try w.print("# source: {s}\n", .{file.source_name});
    try w.print("# schema: {s}\n", .{schema});
    try w.print("# instances: {d}\n", .{file.sourceInstanceCount()});
    try w.print("# elements: {d}\n", .{element_count});
    try w.writeAll(
        \\#
        \\# Geometry: IFC face sets pass through directly; ordinary extrusions
        \\# and revolutions are tessellated in pure Zig. Full-depth host
        \\# openings are clipped as a 2D profile hole before the sweep; other
        \\# openings and boolean results are evaluated on closed solids. Meshes
        \\# are emitted as o / v / vn / f lines. Unsupported entities fall through
        \\# to the compact diagnostic summary at the end of the file.
        \\
    );

    if (w_mtl != null and mtl_basename != null) {
        try w.print("\nmtllib {s}\n", .{mtl_basename.?});
    }

    const heap = prepared.preparation.allocator;
    var mat_table: MaterialTable = .{ .colors = &color_index };
    defer mat_table.deinit(heap);
    var material_names: MaterialNames = .{};
    defer material_names.deinit(heap);
    var normals = NormalTable.init(heap, max_cached_normals);
    defer normals.deinit();

    // Most placements fit in this scratch, reused after writeObject copies
    // the values. Leave the single-threaded WebAssembly stack unchanged.
    var scratch: tess.PlacementScratch = .{};
    defer scratch.deinit(heap);
    var v_off: u32 = 0;
    var geom_objs: usize = 0;
    var products_exported: usize = 0;
    var total_v: usize = 0;
    var total_f: usize = 0;

    var skips = common.SkipTally.init(a, file);
    defer skips.deinit();
    var skipped_total: usize = 0;

    var output: ObjWriter = .{ .cw = .{ .w = w } };
    defer output.deinit();
    for (prepared.exportable, 0..) |i, ordinal| {
        try prepared.advance(file, options, ordinal);
        if (ordinal == prepared.window.start) try output.considerPool(heap, &prepared);
        const inst = file.instanceAt(i);
        const groups = prepared.productGroups(ordinal) orelse {
            skipped_total += 1;
            if (prepared.outcomes[ordinal] == .empty_geometry) skips.recordEmpty() else skips.recordSkipped(inst);
            continue;
        };

        // Per-item material: IfcStyledItem on item wins over product association.
        const multi = groups.len > 1;
        products_exported += 1;
        skips.recordExported(inst);
        for (groups) |*g| {
            if (g.mesh.nv == 0 or g.mesh.nt == 0) continue;
            var name_buf: [96]u8 = undefined;
            const name = if (multi)
                (std.fmt.bufPrint(&name_buf, "{s}_{d}_{d}", .{ inst.type_name, inst.id, g.item_id }) catch inst.type_name)
            else
                (std.fmt.bufPrint(&name_buf, "{s}_{d}", .{ inst.type_name, inst.id }) catch inst.type_name);
            const material_name = if (w_mtl != null) blk: {
                const mat_idx = try mat_table.internItem(heap, file, inst, g.mapped_style_id orelse g.item_id);
                break :blk try material_names.nameFor(heap, mat_idx, mat_table.get(mat_idx).name);
            } else "";
            if (prepared.isLocal(ordinal)) {
                var expanded = try scratch.expand(heap, g.*);
                defer expanded.deinit();
                try writeObject(&output, name, &expanded, &v_off, &normals, material_name, w_mtl != null);
            } else try writeObject(&output, name, &g.mesh, &v_off, &normals, material_name, w_mtl != null);
            geom_objs += 1;
            total_v += g.mesh.nv;
            total_f += g.mesh.nt;
        }
    }

    // Preparation excludes boolean operands and successful empty products.
    var bare_scratch = std.heap.ArenaAllocator.init(heap);
    defer bare_scratch.deinit();
    for (prepared.bare_solid_ids) |id| {
        defer _ = bare_scratch.reset(.{ .retain_with_limit = 512 * 1024 });
        const solid = file.byId(id).?;
        var mesh = (try tess.tessellateBareForExportWithQualityReported(
            prepared.preparation.allocator,
            file,
            bare_scratch.allocator(),
            solid,
            prepared.preparation.curve_quality,
            geom_opts.diagnostics,
        )) orelse continue;
        defer mesh.deinit();
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "ExtrudedAreaSolid_{d}", .{solid.id}) catch "solid";
        const material_name = if (w_mtl != null) blk: {
            const mat_idx = try mat_table.intern(heap, mat_table_mod.DEFAULT_MATERIAL);
            break :blk try material_names.nameFor(heap, mat_idx, mat_table.get(mat_idx).name);
        } else "";
        try writeObject(&output, name, &mesh, &v_off, &normals, material_name, w_mtl != null);
        geom_objs += 1;
        total_v += mesh.nv;
        total_f += mesh.nt;
    }

    try output.flush();
    try w.print("# geometry totals: {d} object(s), {d} vertices, {d} triangles\n", .{ geom_objs, total_v, total_f });
    // Cache admission and online bailout depend on worker completion order.
    // Runtime telemetry is not part of the serialized model: including it here
    // made otherwise identical geometry differ across runs and thread counts.

    const skip_summary = skips.summary();
    if (skipped_total > 0) {
        try w.print("# {d} element(s) exported no geometry of their own:\n", .{skipped_total});
        try skip_summary.writeLines(w, "#   ");
    }

    const stats: common.ExportStats = .{
        .attempted = element_count,
        .exported = products_exported,
        .skipped = skipped_total,
        .skips = skip_summary,
    };

    if (w_mtl) |mw| {
        const table_entries = mat_table.entries();
        for (table_entries, 0..) |entry, i| {
            try mw.print("newmtl {s}\n", .{material_names.names.items[i]});
            try mw.print("Kd {d} {d} {d}\n", .{ entry.r, entry.g, entry.b });
            try mw.print("d {d}\n", .{entry.a});
            if (i + 1 < table_entries.len) try mw.writeByte('\n');
        }
    }

    try common.checkCoordinateRefusals(prepared.coordinate_failures, geom_opts);
    return stats;
}

/// OBJ/MTL identifiers belong to material slots, because authored names need
/// not distinguish colors. Keep simple names and suffix any naming collision.
const MaterialNames = struct {
    names: std.ArrayListUnmanaged([]u8) = .empty,
    // The value is the next suffix to try if this token becomes a base.
    // Generated names also claim tokens, e.g. an authored "red_1" may
    // collide with the second material named "red".
    used: std.StringHashMapUnmanaged(usize) = .empty,

    fn deinit(self: *MaterialNames, a: std.mem.Allocator) void {
        self.used.deinit(a);
        for (self.names.items) |name| a.free(name);
        self.names.deinit(a);
    }

    fn nameFor(self: *MaterialNames, a: std.mem.Allocator, index: usize, authored: []const u8) ![]const u8 {
        if (index < self.names.items.len) return self.names.items[index];
        std.debug.assert(index == self.names.items.len);
        const base = try a.dupe(u8, if (authored.len == 0) "material" else authored);
        defer a.free(base);
        // A single ASCII token avoids whitespace, comments, control characters
        // and line continuations in either usemtl or newmtl statements.
        for (base) |*byte| {
            if (!std.ascii.isAlphanumeric(byte.*) and byte.* != '_' and byte.* != '-' and byte.* != '.') byte.* = '_';
        }
        var suffix = self.used.get(base) orelse 0;
        while (true) : (suffix += 1) {
            const candidate = if (suffix == 0)
                try a.dupe(u8, base)
            else
                try a.print("{s}_{d}", .{ base, suffix });
            errdefer a.free(candidate);
            if (self.used.contains(candidate)) {
                a.free(candidate);
                continue;
            }
            try self.names.ensureUnusedCapacity(a, 1);
            try self.used.putNoClobber(a, candidate, 1);
            // Insertion can relocate the map. Commit the cursor only after
            // both allocations succeed so a retry gets the same name.
            if (suffix != 0) self.used.getPtr(base).?.* = suffix + 1;
            self.names.appendAssumeCapacity(candidate);
            return candidate;
        }
    }
};

const ChunkWriter = tess.ChunkWriter;
// Up to 2^19 slots of 32 bytes (16 MiB). Clear and refill at the limit
// so nearby duplicate normals still reuse an index without unbounded growth.
const max_cached_normals = 262_144;

const NormalKey = struct {
    x: u64,
    y: u64,
    z: u64,

    fn init(x: f64, y: f64, z: f64) NormalKey {
        return .{
            .x = normalBits(x),
            .y = normalBits(y),
            .z = normalBits(z),
        };
    }

    fn normalBits(v: f64) u64 {
        // OBJ treats both zero signs as the same coordinate. Canonicalizing
        // them also lets axis-aligned faces reuse a single normal entry.
        return @bitCast(if (v == 0) @as(f64, 0) else v);
    }
};

/// Bounded normal interning. Index assignment depends only on the key
/// sequence: a hit returns the cached index; a miss takes the next index and,
/// when `max_cached` keys are retained, first forgets every cached key.
///
/// One flat open-addressed table (at most half full) costs one cache miss per
/// lookup; consecutive triangles of a planar face usually share a normal and
/// are answered by the most recent entry without probing.
const NormalTable = struct {
    const Lookup = struct {
        index: u32,
        inserted: bool,
    };
    /// `index == 0` marks an empty slot; assigned indices start at 1.
    const Slot = struct {
        key: NormalKey,
        index: u32,
    };

    allocator: std.mem.Allocator,
    max_cached: usize,
    next_index: u32 = 0,
    count: usize = 0,
    slots: []Slot = &.{},
    /// Most recent lookup; valid while its key remains cached.
    recent: Slot = .{ .key = .{ .x = 0, .y = 0, .z = 0 }, .index = 0 },

    fn init(allocator: std.mem.Allocator, max_cached: usize) NormalTable {
        return .{ .allocator = allocator, .max_cached = max_cached };
    }

    fn deinit(self: *NormalTable) void {
        self.allocator.free(self.slots);
    }

    // Start small for flat faces and rectangular profiles. Grow in powers
    // of eight to limit rebuilds and temporary memory on curved meshes.
    fn grow(self: *NormalTable) !void {
        const old = self.slots;
        const wanted = if (old.len == 0) 128 else old.len *| 8;
        const capacity = try std.math.ceilPowerOfTwo(usize, @max(8, @min(wanted, self.max_cached *| 2)));
        self.slots = try self.allocator.alloc(Slot, capacity);
        @memset(self.slots, .{ .key = undefined, .index = 0 });
        for (old) |entry| {
            if (entry.index == 0) continue;
            var slot = self.slotFor(entry.key);
            while (self.slots[slot].index != 0) slot = (slot + 1) & (capacity - 1);
            self.slots[slot] = entry;
        }
        self.allocator.free(old);
    }

    fn slotFor(self: *const NormalTable, key: NormalKey) usize {
        var h = key.x *% 0x9E3779B97F4A7C15;
        h = (h ^ key.y) *% 0xC2B2AE3D27D4EB4F;
        h = (h ^ key.z) *% 0x165667B19E3779F9;
        // High product bits depend on every key bit; axis normals have zero
        // low mantissa bits. Capacity is a power of two of at least eight.
        const bits: u6 = @intCast(@ctz(self.slots.len));
        return @intCast(h >> @intCast(@as(u7, 64) - bits));
    }

    /// A hint only: start loading the slot an upcoming lookup probes first.
    fn prefetch(self: *const NormalTable, key: NormalKey) void {
        if (self.slots.len != 0) @prefetch(&self.slots[self.slotFor(key)], .{});
    }

    inline fn getOrPut(self: *NormalTable, key: NormalKey) !Lookup {
        if (self.max_cached == 0) {
            if (self.next_index == std.math.maxInt(u32)) return error.TooManyNormals;
            self.next_index += 1;
            return .{ .index = self.next_index, .inserted = true };
        }
        if (self.recent.index != 0 and std.meta.eql(self.recent.key, key)) {
            return .{ .index = self.recent.index, .inserted = false };
        }
        if (self.slots.len == 0) try self.grow();
        const mask = self.slots.len - 1;
        var slot = self.slotFor(key);
        while (self.slots[slot].index != 0) : (slot = (slot + 1) & mask) {
            if (std.meta.eql(self.slots[slot].key, key)) {
                self.recent = self.slots[slot];
                return .{ .index = self.slots[slot].index, .inserted = false };
            }
        }
        if (self.next_index == std.math.maxInt(u32)) return error.TooManyNormals;
        if (self.count >= self.max_cached) {
            @memset(self.slots, .{ .key = undefined, .index = 0 });
            self.count = 0;
            slot = self.slotFor(key);
        } else if (self.count == self.slots.len / 2) {
            try self.grow();
            slot = self.slotFor(key);
            while (self.slots[slot].index != 0) slot = (slot + 1) & (self.slots.len - 1);
        }
        self.next_index += 1;
        self.slots[slot] = .{ .key = key, .index = self.next_index };
        self.count += 1;
        self.recent = self.slots[slot];
        return .{ .index = self.next_index, .inserted = true };
    }
};

const ordered = @import("ordered_writer.zig");

// Copy numeric values before temporary meshes are released. Only the caller
// assigns indices and interns normals, so job boundaries never affect the OBJ.
const Line = union(enum) {
    vertex: [3]f64,
    normal: [3]f64,
    face: [4]u32,
    header: []const u8,

    fn fromVertex(mesh: anytype, index: usize) Line {
        const xyz = mesh.verts[3 * index ..][0..3];
        return .{ .vertex = .{ xyz[0], xyz[2], -xyz[1] } };
    }

    fn append(self: Line, cw: *ChunkWriter) !void {
        switch (self) {
            .header => |bytes| {
                try cw.flush();
                try cw.w.writeAll(bytes);
            },
            inline .vertex, .normal => |xyz, tag| {
                try cw.ensure(3 + 3 * ChunkWriter.f64_max_len + 3);
                cw.appendBytes(if (tag == .vertex) "v " else "vn ");
                inline for (xyz, 0..) |value, i| {
                    if (tag == .vertex) cw.appendCoordinate(value) else cw.appendFloat(value);
                    cw.appendByte(if (i == 2) '\n' else ' ');
                }
            },
            .face => |indices| {
                const va, const vb, const vc, const ni = indices;
                const f_line_max = 2 + 3 * (2 * ChunkWriter.u32_max_len + 2) + 3;
                var ni_buf: [ChunkWriter.u32_max_len]u8 = undefined;
                const ni_s = ni_buf[0..ChunkWriter.formatU32(&ni_buf, ni)];

                try cw.ensure(f_line_max);
                cw.appendBytes("f ");
                cw.appendU32(va);
                cw.appendBytes("//");
                cw.appendBytes(ni_s);
                cw.appendByte(' ');
                cw.appendU32(vb);
                cw.appendBytes("//");
                cw.appendBytes(ni_s);
                cw.appendByte(' ');
                cw.appendU32(vc);
                cw.appendBytes("//");
                cw.appendBytes(ni_s);
                cw.appendByte('\n');
            },
        }
    }
};

const ObjBatch = struct {
    const header_capacity = 16 * 1024;

    lines: [8192]Line,
    len: usize,
    headers: [header_capacity]u8,
    used: usize,

    pub fn write(self: *const ObjBatch, w: *std.Io.Writer) !void {
        var cw: ChunkWriter = .{ .w = w };
        for (self.lines[0..self.len]) |line| try line.append(&cw);
        try cw.flush();
    }
};

const ObjWriter = struct {
    const Pool = ordered.OrderedWriter(ObjBatch);
    cw: ChunkWriter,
    pool: ?Pool = null,
    current: ?*ObjBatch = null,

    lines_seen: usize = 0,
    attempted_pool: bool = false,

    // A light first batch tells us little about the remainder of the model.
    // Count each completed range once. Nothing may overtake the serial prefix.
    fn considerPool(self: *ObjWriter, a: std.mem.Allocator, prepared: *const tess.PreparedGeometry) !void {
        if (comptime @import("builtin").single_threaded) return;
        if (self.attempted_pool) return;
        var window_lines: usize = 0;
        count: for (prepared.window.start..prepared.window.end) |ordinal| {
            for (prepared.productGroups(ordinal) orelse continue) |g| {
                window_lines +|= @as(usize, g.mesh.nv) +| g.mesh.nt;
                if (window_lines >= per_worker * max_lanes) break :count;
            }
        }
        self.lines_seen +|= window_lines;
        const remaining = prepared.exportable.len - prepared.window.start;
        const lanes = self.laneCount(window_lines, remaining, prepared.window.end);
        if (lanes < 2) return;
        self.attempted_pool = true;
        try self.cw.flush();
        self.pool = Pool.init(self.cw.w, a, tess.threadCount(lanes));
    }

    const per_worker = 32768;
    // Leave room for geometry workers preparing the next window.
    const max_lanes = 6;

    fn laneCount(self: *const ObjWriter, window_lines: usize, remaining: usize, seen: usize) usize {
        if (self.lines_seen < per_worker) return 0;
        // A sparse prefix must not discount work already in the last window.
        const projected = @max(window_lines, self.lines_seen *| remaining / seen);
        return @min(max_lanes, projected / per_worker);
    }

    fn deinit(self: *ObjWriter) void {
        if (self.pool) |*pool| pool.deinit();
    }

    inline fn batch(self: *ObjWriter) !*ObjBatch {
        if (self.current) |job| return job;
        const job = try self.pool.?.acquire();
        job.len = 0;
        job.used = 0;
        self.current = job;
        return job;
    }

    // Vertices are contiguous within an object. Reserve a whole run before
    // copying so the hot loop never has to acquire or submit a worker.
    fn vertices(self: *ObjWriter, mesh: anytype) !void {
        var vi: usize = 0;
        if (self.pool == null) {
            while (vi < mesh.nv) : (vi += 1) try Line.fromVertex(mesh, vi).append(&self.cw);
            return;
        }
        while (vi < mesh.nv) {
            const job = try self.batch();
            const count = @min(mesh.nv - vi, job.lines.len - job.len);
            for (job.lines[job.len..][0..count], vi..) |*line, index| {
                line.* = Line.fromVertex(mesh, index);
            }
            job.len += count;
            vi += count;
            if (job.len == job.lines.len) self.submit();
        }
    }

    inline fn submit(self: *ObjWriter) void {
        self.pool.?.submit();
        self.current = null;
    }

    inline fn emit(self: *ObjWriter, line: Line) !void {
        if (self.pool == null) return line.append(&self.cw);
        const job = try self.batch();
        job.lines[job.len] = line;
        job.len += 1;
        if (job.len == job.lines.len) self.submit();
    }

    fn flush(self: *ObjWriter) !void {
        if (self.pool) |*pool| {
            if (self.current != null) self.submit();
            try pool.flush();
        } else try self.cw.flush();
    }

    fn header(self: *ObjWriter, name: []const u8, material: ?[]const u8) !void {
        if (self.pool != null) {
            // Object names often point into a reused stack buffer.
            const size = name.len + 3 + if (material) |mat| mat.len + 8 else 0;
            if (size <= ObjBatch.header_capacity) {
                var job = try self.batch();
                // Only an individually oversized header needs a serial write.
                if (size > job.headers.len - job.used) {
                    self.submit();
                    job = try self.batch();
                }
                var local = std.Io.Writer.fixed(job.headers[job.used..]);
                try writeHeader(&local, name, material);
                job.used += local.end;
                return self.emit(.{ .header = local.buffered() });
            }
        }
        try self.flush();
        try writeHeader(self.cw.w, name, material);
    }

    fn writeHeader(w: *std.Io.Writer, name: []const u8, material: ?[]const u8) !void {
        if (material) |mat| try w.print("usemtl {s}\n", .{mat});
        try w.print("o {s}\n", .{name});
    }
};

fn writeObject(
    output: *ObjWriter,
    name: []const u8,
    mesh: anytype,
    v_off: *u32,
    normals: *NormalTable,
    material_name: []const u8,
    emit_usemtl: bool,
) !void {
    try output.header(name, if (emit_usemtl) material_name else null);
    try output.vertices(mesh);

    // Normal interning is bound by memory latency on large models. Compute a
    // block of face normals and prefetch their table slots first; lookups,
    // index assignment and output still follow triangle order exactly.
    const block = 16;
    var faces: [block]struct { normal: [3]f64, key: NormalKey } = undefined;
    var first: usize = 0;
    while (first < mesh.nt) : (first += block) {
        const count = @min(block, mesh.nt - first);
        for (faces[0..count], first..) |*face, ti| {
            face.normal = objFaceNormal(mesh, ti);
            face.key = NormalKey.init(face.normal[0], face.normal[1], face.normal[2]);
            if (ti == first or !std.meta.eql(faces[ti - first - 1].key, face.key))
                normals.prefetch(face.key);
        }
        for (faces[0..count], first..) |face, ti| try writeFace(output, mesh, ti, face.normal, face.key, v_off.*, normals);
    }

    v_off.* += mesh.nv;
}

/// Flat face normal (v1-v0) x (v2-v0), unit length or zero, in OBJ Y-up axes.
fn objFaceNormal(mesh: anytype, ti: usize) [3]f64 {
    const va_i: usize = mesh.tris[3 * ti + 0];
    const vb_i: usize = mesh.tris[3 * ti + 1];
    const vc_i: usize = mesh.tris[3 * ti + 2];
    const ax = @as(f64, mesh.verts[3 * vb_i + 0]) - @as(f64, mesh.verts[3 * va_i + 0]);
    const ay = @as(f64, mesh.verts[3 * vb_i + 1]) - @as(f64, mesh.verts[3 * va_i + 1]);
    const az = @as(f64, mesh.verts[3 * vb_i + 2]) - @as(f64, mesh.verts[3 * va_i + 2]);
    const bx = @as(f64, mesh.verts[3 * vc_i + 0]) - @as(f64, mesh.verts[3 * va_i + 0]);
    const by = @as(f64, mesh.verts[3 * vc_i + 1]) - @as(f64, mesh.verts[3 * va_i + 1]);
    const bz = @as(f64, mesh.verts[3 * vc_i + 2]) - @as(f64, mesh.verts[3 * va_i + 2]);
    var nx = ay * bz - az * by;
    var ny = az * bx - ax * bz;
    var nz = ax * by - ay * bx;
    const len = @sqrt(nx * nx + ny * ny + nz * nz);
    if (len > 1e-12) {
        nx /= len;
        ny /= len;
        nz /= len;
    } else {
        nx = 0;
        ny = 0;
        nz = 0;
    }
    return .{ nx, nz, -ny };
}

inline fn writeFace(output: *ObjWriter, mesh: anytype, ti: usize, normal_value: [3]f64, key: NormalKey, v_off: u32, normals: *NormalTable) !void {
    const va_i: usize = mesh.tris[3 * ti + 0];
    const vb_i: usize = mesh.tris[3 * ti + 1];
    const vc_i: usize = mesh.tris[3 * ti + 2];
    const normal = try normals.getOrPut(key);
    if (normal.inserted) try output.emit(.{ .normal = normal_value });
    const ni = normal.index;
    const va = v_off + @as(u32, @intCast(va_i)) + 1;
    const vb = v_off + @as(u32, @intCast(vb_i)) + 1;
    const vc = v_off + @as(u32, @intCast(vc_i)) + 1;

    try output.emit(.{ .face = .{ va, vb, vc, ni } });
}

const parser = host.parser;

test "text export keeps independent faceted solids after direct and mapped scratch reuse" {
    const a = std.testing.allocator;
    const source = comptime host.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
        "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#6=IFCUNITASSIGNMENT((#5));",
        "#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);",
        "#8=IFCCARTESIANPOINT((1.,0.,0.));",
        "#9=IFCCARTESIANPOINT((0.,1.,0.));",
        "#10=IFCCARTESIANPOINT((0.,0.,2.));",
        "#11=IFCCARTESIANPOINT((0.,0.,7.));",
        "#12=IFCPOLYLOOP((#1,#9,#8));#13=IFCFACEOUTERBOUND(#12,.T.);#14=IFCFACE((#13));",
        "#15=IFCPOLYLOOP((#1,#8,#10));#16=IFCFACEOUTERBOUND(#15,.T.);#17=IFCFACE((#16));",
        "#18=IFCPOLYLOOP((#8,#9,#10));#19=IFCFACEOUTERBOUND(#18,.T.);#20=IFCFACE((#19));",
        "#21=IFCPOLYLOOP((#9,#1,#10));#22=IFCFACEOUTERBOUND(#21,.T.);#23=IFCFACE((#22));",
        "#24=IFCPOLYLOOP((#1,#8,#11));#25=IFCFACEOUTERBOUND(#24,.T.);#26=IFCFACE((#25));",
        "#27=IFCPOLYLOOP((#8,#9,#11));#28=IFCFACEOUTERBOUND(#27,.T.);#29=IFCFACE((#28));",
        "#30=IFCPOLYLOOP((#9,#1,#11));#31=IFCFACEOUTERBOUND(#30,.T.);#32=IFCFACE((#31));",
        "#33=IFCCLOSEDSHELL((#14,#17,#20,#23));#34=IFCFACETEDBREP(#33);",
        "#35=IFCCLOSEDSHELL((#14,#26,#29,#32));#36=IFCFACETEDBREP(#35);",
        "#37=IFCSHAPEREPRESENTATION(#4,'Body','Brep',(#34,#36));",
        "#38=IFCPRODUCTDEFINITIONSHAPE($,$,(#37));",
        "#39=IFCREPRESENTATIONMAP(#2,#37);",
        "#40=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#8,1.,$);",
        "#41=IFCMAPPEDITEM(#39,#40);",
        "#42=IFCSHAPEREPRESENTATION(#4,'Body','MappedRepresentation',(#41));",
        "#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));",
        "#50=IFCCOLUMN('direct',$,$,$,$,#3,#38,$,$);",
        "#44=IFCCARTESIANPOINT((2.,0.,0.));",
        "#45=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#44,1.,$);",
        "#46=IFCMAPPEDITEM(#39,#45);",
        "#47=IFCSHAPEREPRESENTATION(#4,'Body','MappedRepresentation',(#46));",
        "#48=IFCPRODUCTDEFINITIONSHAPE($,$,(#47));",
        "#51=IFCCOLUMN('mapped',$,$,$,$,#3,#43,$,$);",
        "#52=IFCCOLUMN('again',$,$,$,$,#3,#48,$,$);",
    });
    var file = try parser.parseBytes(a, source, "solids.ifc");
    defer file.deinit();
    var prepared = try tess.PreparedGeometry.init(&file, .{}, false, .stream, a);
    defer prepared.deinit();
    // The final batch has already joined its workers. Both occurrences
    // must still reference the same live master at different placements.
    const mapped = prepared.productGroups(1).?;
    const repeated = prepared.productGroups(2).?;
    for (mapped, repeated) |first, second| {
        try std.testing.expect(first.mesh.borrowed and second.mesh.borrowed);
        try std.testing.expectEqual(first.mesh.verts.ptr, second.mesh.verts.ptr);
        try std.testing.expectEqual(first.mesh.tris.ptr, second.mesh.tris.ptr);
    }
    for (0..3) |ordinal| {
        try prepared.advance(&file, .{}, ordinal);
        try std.testing.expect(prepared.isLocal(ordinal));
        const groups = prepared.productGroups(ordinal).?;
        try std.testing.expectEqual(2, groups.len);
        for (groups, [_]f64{ 2, 7 }) |group, height| {
            var mesh = try tess.expandedMesh(a, group);
            defer mesh.deinit();
            try std.testing.expectEqual(4, mesh.nt);
            var max_z: f64 = 0;
            var min_x: f64 = std.math.inf(f64);
            for (0..mesh.nv) |i| {
                min_x = @min(min_x, mesh.verts[3 * i]);
                max_z = @max(max_z, mesh.verts[3 * i + 2]);
            }
            try std.testing.expectEqual(height, max_z);
            try std.testing.expectEqual(@as(f64, @floatFromInt(ordinal)), min_x);
        }
    }
}

test "OBJ: material suffixes skip authored tokens and can themselves become bases" {
    const a = std.testing.allocator;
    var names: MaterialNames = .{};
    defer names.deinit(a);
    const input = [_][]const u8{ "red!", "red__1", "red#", "red__2", "red__4", "red ", "red!", "", "material" };
    const expected = [_][]const u8{ "red_", "red__1", "red__2", "red__2_1", "red__4", "red__3", "red__5", "material", "material_1" };
    for (input, expected, 0..) |name, token, i| try std.testing.expectEqualStrings(token, try names.nameFor(a, i, name));
    for (input, expected, 0..) |name, token, i| try std.testing.expectEqualStrings(token, try names.nameFor(a, i, name));
}

test "OBJ: failing to reserve a material name never consumes a suffix" {
    const a = std.testing.allocator;
    var names: MaterialNames = .{};
    defer names.deinit(a);
    _ = try names.nameFor(a, 0, "coat");
    // Force the first candidate allocation after the sanitized base to fail.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, names.nameFor(failing.allocator(), 1, "coat"));
    try std.testing.expectEqualStrings("coat_1", try names.nameFor(a, 1, "coat"));
}

test "OBJ: normal indices survive growth, hits at capacity and cache resets" {
    var table = NormalTable.init(std.testing.allocator, 1025);
    defer table.deinit();
    for (0..1025) |i| {
        const result = try table.getOrPut(.{ .x = i, .y = 0, .z = 0 });
        try std.testing.expect(result.inserted);
        try std.testing.expectEqual(i + 1, result.index);
        if (i == 0) try std.testing.expectEqual(128, table.slots.len);
    }
    for (0..1025) |i| {
        const result = try table.getOrPut(.{ .x = i, .y = 0, .z = 0 });
        try std.testing.expect(!result.inserted);
        try std.testing.expectEqual(i + 1, result.index);
    }
    try std.testing.expectEqual(1026, (try table.getOrPut(NormalKey.init(1, 0, 0))).index);
    try std.testing.expectEqual(1027, (try table.getOrPut(NormalKey.init(0, 0, 0))).index);
    try std.testing.expectEqual(1027, (try table.getOrPut(NormalKey.init(-0.0, 0, 0))).index);
}

test "OBJ: failed normal growth keeps existing indices and the next unused index" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var table = NormalTable.init(failing.allocator(), max_cached_normals);
    defer table.deinit();
    for (0..64) |i| _ = try table.getOrPut(.{ .x = i, .y = 0, .z = 0 });
    try std.testing.expectError(error.OutOfMemory, table.getOrPut(NormalKey.init(1, 1, 1)));
    try std.testing.expectEqual(64, table.next_index);
    try std.testing.expectEqual(1, (try table.getOrPut(NormalKey.init(0, 0, 0))).index);
}

test "OBJ: ChunkWriter renders floats and ints byte-identically to {d}" {
    const a = std.testing.allocator;

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var cw: ChunkWriter = .{ .w = &aw.writer };

    var expected: std.Io.Writer.Allocating = .init(a);
    defer expected.deinit();

    const f32_vals = [_]f32{
        0.0,                        -0.0,
        1.0,                        -1.0,
        1.0 / 3.0,                  0.1,
        1e30,                       -1e30,
        1e-30,                      -1e-30,
        std.math.floatTrueMin(f32), -std.math.floatTrueMin(f32),
        std.math.floatMax(f32),     12345.678,
        -0.025400000386,            3250.75,
    };
    for (f32_vals) |v| {
        try cw.ensure(ChunkWriter.f32_max_len + 1);
        cw.appendFloat(v);
        cw.appendByte('\n');
        try expected.writer.print("{d}\n", .{v});
    }

    const f64_vals = [_]f64{
        0.0,                        -0.0,
        1.0,                        -1.0,
        1.0 / 3.0,                  0.1,
        1e30,                       -1e30,
        1e-30,                      -1e-30,
        std.math.floatTrueMin(f64), -std.math.floatTrueMin(f64),
        0.7071067811865476,         -0.5773502691896258,
    };
    for (f64_vals) |v| {
        try cw.ensure(ChunkWriter.f64_max_len + 1);
        cw.appendFloat(v);
        cw.appendByte('\n');
        try expected.writer.print("{d}\n", .{v});
    }

    const u32_vals = [_]u32{ 0, 1, 9, 10, 99, 100, 1234, 4294967295 };
    for (u32_vals) |v| {
        try cw.ensure(ChunkWriter.u32_max_len + 1);
        cw.appendU32(v);
        cw.appendByte('\n');
        try expected.writer.print("{d}\n", .{v});
    }

    try cw.flush();
    try std.testing.expectEqualStrings(expected.writer.buffered(), aw.writer.buffered());
}

test "OBJ: ordered formatting owns names and preserves batches across oversized headers" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    var reference = std.Io.Writer.Allocating.init(a);
    defer reference.deinit();
    var actual = std.Io.Writer.Allocating.init(a);
    defer actual.deinit();
    var serial = ObjWriter{ .cw = .{ .w = &reference.writer } };
    var parallel = ObjWriter{
        .cw = .{ .w = &actual.writer },
        .pool = ObjWriter.Pool.init(&actual.writer, a, 2) orelse return error.WorkerUnavailable,
    };
    defer parallel.deinit();
    const long: [17 * 1024]u8 = @splat('x');
    var name_buf: [32]u8 = undefined;
    for (0..80) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "object_{d}", .{i});
        for ([_]*ObjWriter{ &serial, &parallel }) |out| {
            try out.header(name, if (i == 39) &long else "surface");
            for (0..350) |j| {
                try out.emit(.{ .vertex = .{ @floatFromInt(j), 0.0125, -0.0 } });
                try out.emit(.{ .normal = .{ 0, 0, 1 } });
                try out.emit(.{ .face = .{ 1, 2, 3, @intCast(i + 1) } });
            }
        }
    }
    try serial.flush();
    try parallel.flush();
    try std.testing.expectEqualStrings(reference.written(), actual.written());
}

test "OBJ: a dense last product after empty windows still starts the pool" {
    const writer = ObjWriter{ .cw = undefined, .lines_seen = 500_000 };
    try std.testing.expectEqual(ObjWriter.max_lanes, writer.laneCount(500_000, 1, 1000));
    try std.testing.expectEqual(0, writer.laneCount(30, 1, 1000));
}

test "OBJ: header rollover keeps jobs ordered and bulk vertex copies can span lanes" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    var actual = std.Io.Writer.Allocating.init(a);
    defer actual.deinit();
    var reference = std.Io.Writer.Allocating.init(a);
    defer reference.deinit();
    var parallel = ObjWriter{
        .cw = .{ .w = &actual.writer },
        .pool = ObjWriter.Pool.init(&actual.writer, a, 2) orelse return error.WorkerUnavailable,
    };
    defer parallel.deinit();
    var serial = ObjWriter{ .cw = .{ .w = &reference.writer } };
    const name: [9000]u8 = @splat('a');
    const count = 2 * 8192 + 1;
    const values = try a.alloc(f64, 3 * count);
    defer a.free(values);
    for (values, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) * 0.125;
    const mesh = .{ .nv = @as(u32, count), .verts = values };
    for ([_]*ObjWriter{ &serial, &parallel }) |out| {
        try out.header(&name, "first");
        try out.header(&name, null);
        try out.vertices(&mesh);
        try out.header("tail", "last");
        try out.flush();
    }
    try std.testing.expectEqualStrings(reference.written(), actual.written());
}

test "OBJ: oversized numeric batch streams once and propagates destination failure" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const a = std.testing.allocator;
    var actual = std.Io.Writer.Allocating.init(a);
    defer actual.deinit();
    var tiny: [32]u8 = undefined;
    var failing = std.Io.Writer.fixed(&tiny);
    const line = Line{ .normal = @splat(-0.0005773502691896257) };
    var reference = std.Io.Writer.Allocating.init(a);
    defer reference.deinit();
    var cw = ChunkWriter{ .w = &reference.writer };
    for (0..8192) |_| try line.append(&cw);
    try cw.flush();
    try std.testing.expect(reference.written().len > ordered.buffer_size);
    for ([_]*std.Io.Writer{ &actual.writer, &failing }) |dest| {
        var out = ObjWriter{
            .cw = .{ .w = dest },
            .pool = ObjWriter.Pool.init(dest, a, 2) orelse return error.WorkerUnavailable,
        };
        defer out.deinit();
        for (0..8192) |_| try out.emit(line);
        if (dest == &failing) {
            try std.testing.expectError(error.WriteFailed, out.flush());
        } else {
            try out.flush();
            try std.testing.expectEqualStrings(reference.written(), actual.written());
        }
    }
}

test "OBJ: writes IFC Z-up coordinates as right-handed Y-up" {
    const a = std.testing.allocator;
    const verts = [_]f32{
        1, 2, 3,
        4, 2, 3,
        1, 2, 5,
    };
    const norms: [9]f32 = @splat(0);
    const tris = [_]u32{ 0, 1, 2 };
    var mesh = try Mesh.initCopy(a, &verts, &norms, &tris);
    defer mesh.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var v_off: u32 = 0;
    var normals = NormalTable.init(a, max_cached_normals);
    defer normals.deinit();
    var output = ObjWriter{ .cw = .{ .w = &aw.writer } };
    try writeObject(&output, "axes", &mesh, &v_off, &normals, "default", false);
    try output.flush();
    const out = aw.writer.buffered();

    try std.testing.expect(std.mem.indexOf(u8, out, "v 1 3 -2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "v 4 3 -2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "v 1 5 -2\n") != null);
    // The original triangle normal is -IFC Y, which becomes +OBJ Z.
    try std.testing.expect(std.mem.indexOf(u8, out, "vn 0 0 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "f 1//1 2//1 3//1\n") != null);
}

test "OBJ: emits v/f lines for an IfcExtrudedAreaSolid (rectangle profile)" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('r','2024',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC2X3'));
        \\ENDSEC;
        \\DATA;
        \\#11=IFCDIRECTION((0.,0.,1.));
        \\#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,3.0,3.0);
        \\#21=IFCEXTRUDEDAREASOLID(#20,$,#11,4.6);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(a, src, "r.ifc");
    defer file.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    _ = try write(&file, &aw.writer, null, null, common.ConvertGeomOptions.defaultOptions());
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    // Real mesh data present.
    try std.testing.expect(std.mem.indexOf(u8, out, "\nv ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\nvn ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\nf ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "o ExtrudedAreaSolid_21") != null);

    // Plausible vertex count for a box-like extrusion (>= 8 corners).
    const v_lines = std.mem.count(u8, out, "\nv ");
    const f_lines = std.mem.count(u8, out, "\nf ");
    try std.testing.expect(v_lines >= 8);
    try std.testing.expect(f_lines >= 8);
}
