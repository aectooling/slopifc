//! Columnar triangle mesh authoring. A batch occupies one edit transaction.
const std = @import("std");
const edit = @import("overlay.zig");
const memory = @import("memory.zig");
const storage = @import("arena.zig");
const real = @import("real.zig");

pub const Positions = union(enum) { f32: []const f32, f64: []const f64 };
pub const Columns = struct {
    positions: Positions,
    scale: f64 = 1.0,
    indices: []const u32,
    /// One (first vertex, first triangle) pair per mesh, in column order.
    offsets: []const u32,
    closed: []const u8,
};
pub const Metrics = extern struct {
    upper_bound: u64 = 0,
    body_bytes: u64 = 0,
    grow_calls: u64 = 0,
    committed_bytes: u64 = 0,
    committed_slack: u64 = 0,
    grow_ms: f64 = 0,
    checks_ms: f64 = 0,
    formatting_ms: f64 = 0,
    assembly_ms: f64 = 0,
    bookkeeping_ms: f64 = 0,
    commit_ms: f64 = 0,
};
pub const Clock = ?memory.Clock;
pub fn now(clock: Clock) f64 {
    return if (clock) |read| read() else 0;
}

/// Work units between cancellation polls. A unit is one record, coordinate
/// triple, triangle or validated scalar, so a chunk is a few milliseconds of
/// staging. Builders also poll at each phase boundary.
pub const poll_interval: u32 = 1 << 16;

/// Polls the overlay's `bulk_cancellation` between chunks of one batch. A
/// cancelled poll returns `error.Cancelled`; the builder's caller aborts the
/// transaction, so nothing is published.
pub const Poller = struct {
    cancellation: ?Cancellation,
    left: u32 = poll_interval,

    pub const Cancellation = @import("../parser/record_store.zig").RecordStore.Cancellation;

    pub fn of(o: *const edit.EditOverlay) Poller {
        return .{ .cancellation = o.bulk_cancellation };
    }
    /// Count `work` units and poll once a chunk's worth has accumulated.
    pub inline fn tick(self: *Poller, work: u64) error{Cancelled}!void {
        if (self.cancellation == null) return;
        if (work < self.left) {
            self.left -= @intCast(work);
            return;
        }
        try self.check();
    }
    /// Poll now, at a phase boundary, and start a new chunk.
    pub fn check(self: *Poller) error{Cancelled}!void {
        self.left = poll_interval;
        if (self.cancellation) |token| try token.check();
    }
};

const Kind = enum {
    point_list,
    face_set,
    point,
    loop,
    bound,
    face,
    shell,
    brep,
    connected_faces,
    face_model,

    fn name(comptime self: Kind) []const u8 {
        return switch (self) {
            .point_list => "IFCCARTESIANPOINTLIST3D",
            .face_set => "IFCTRIANGULATEDFACESET",
            .point => "IFCCARTESIANPOINT",
            .loop => "IFCPOLYLOOP",
            .bound => "IFCFACEOUTERBOUND",
            .face => "IFCFACE",
            .shell => "IFCCLOSEDSHELL",
            .brep => "IFCFACETEDBREP",
            .connected_faces => "IFCCONNECTEDFACESET",
            .face_model => "IFCFACEBASEDSURFACEMODEL",
        };
    }
};

const Mesh = struct {
    vertices: u32,
    triangles: u32,
    vertex_start: u32,
    triangle_start: u32,
    closed: bool,

    fn at(columns: Columns, index: usize, vertices: u32, triangles: u32) !Mesh {
        const v = columns.offsets[index * 2];
        const t = columns.offsets[index * 2 + 1];
        const last = index + 1 == columns.closed.len;
        const v_end = if (last) vertices else columns.offsets[index * 2 + 2];
        const t_end = if (last) triangles else columns.offsets[index * 2 + 3];
        if (v_end > vertices or v >= v_end or t_end > triangles or t >= t_end or columns.closed[index] > 1)
            return error.InvalidMeshOffsets;
        return .{
            .vertices = v_end - v,
            .triangles = t_end - t,
            .vertex_start = v,
            .triangle_start = t,
            .closed = columns.closed[index] == 1,
        };
    }
    fn rows(self: Mesh, legacy: bool, components: u32) u64 {
        if (!legacy) return 2;
        return @as(u64, self.vertices) + @as(u64, self.triangles) * 3 + 1 +
            (if (self.closed) @as(u64, 1) else components);
    }
    fn indices(self: Mesh, columns: Columns) []const u32 {
        return columns.indices[@as(usize, self.triangle_start) * 3 ..][0 .. @as(usize, self.triangles) * 3];
    }
};

// Reuse one workspace across the open meshes. Only components containing a
// triangle produce a face set. Vertex identity is the mesh-local index.
const Topology = struct {
    const Node = struct { parent: u32, size: u32 };
    nodes: []Node = &.{},
    links: []u32 = &.{},

    fn root(nodes: []Node, vertex: u32) u32 {
        var i = vertex;
        while (nodes[i].parent != i) {
            nodes[i].parent = nodes[nodes[i].parent].parent;
            i = nodes[i].parent;
        }
        return i;
    }
    fn join(nodes: []Node, a: u32, b: u32) bool {
        var first = root(nodes, a);
        var second = root(nodes, b);
        if (first == second) return false;
        if (nodes[first].size < nodes[second].size) std.mem.swap(u32, &first, &second);
        nodes[second].parent = first;
        nodes[first].size += nodes[second].size;
        return true;
    }
    fn connect(self: Topology, vertices: u32, indices: []const u32) u32 {
        const nodes = self.nodes[0..vertices];
        @memset(nodes, .{ .parent = 0, .size = 0 });
        var components: u32 = 0;
        var triples = std.mem.window(u32, indices, 3, 3);
        while (triples.next()) |triangle| {
            for (triangle) |v| if (nodes[v].size == 0) {
                nodes[v] = .{ .parent = v, .size = 1 };
                components += 1;
            };
            components -= @intFromBool(join(nodes, triangle[0], triangle[1]));
            components -= @intFromBool(join(nodes, triangle[0], triangle[2]));
        }
        return components;
    }
    fn linkFaces(self: Topology, mesh: Mesh, indices: []const u32) []const Node {
        _ = self.connect(mesh.vertices, indices);
        const nodes = self.nodes[0..mesh.vertices];
        // Union sizes are no longer needed. The root now stores its first
        // face. Links use one-based face ordinals, with zero as the end.
        for (nodes) |*node| node.size = 0;
        var i = mesh.triangles;
        while (i > 0) {
            i -= 1;
            const node = &nodes[root(nodes, indices[@as(usize, i) * 3])];
            self.links[i] = node.size;
            node.size = i + 1;
        }
        return nodes;
    }
};

fn decimalDigits(value: u64) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (remaining /= 10) digits += 1;
    return digits;
}
pub fn coordinatesBound(comptime T: type) usize {
    // Sign, decimal point, E, sign and maximum exponent digits, plus
    // up to 9 or 17 significand digits. Add parentheses and commas.
    return 3 * (if (T == f32) @as(usize, 15) else 24) + 5;
}
fn recordBound(comptime kind: Kind, digits: usize, payload: u64) u64 {
    return bodyBound(kind.name(), digits, payload);
}

pub fn bodyBound(name: []const u8, digits: usize, payload: u64) u64 {
    // #id=NAME(payload);\n
    return @as(u64, 6 + digits + name.len) +| payload;
}
fn byteBound(comptime T: type, mesh: Mesh, legacy: bool, components: u32, digits: usize) u64 {
    const v: u64 = mesh.vertices;
    const t: u64 = mesh.triangles;
    const reference = digits + 1;
    if (!legacy) return recordBound(.point_list, digits, 5 + v * coordinatesBound(T)) +
        recordBound(.face_set, digits, reference + 15 + t * (3 * decimalDigits(v) + 5));
    const face_list = 2 + t * (reference + 1);
    const faces = v * recordBound(.point, digits, coordinatesBound(T)) +
        t * (recordBound(.loop, digits, 4 + 3 * reference) +
            recordBound(.bound, digits, reference + 4) +
            recordBound(.face, digits, reference + 2));
    return faces + if (mesh.closed)
        recordBound(.shell, digits, face_list) + recordBound(.brep, digits, reference)
    else
        @as(u64, components) * recordBound(.connected_faces, digits, 2) + face_list - 2 +
            recordBound(.face_model, digits, 2 + @as(u64, components) * (reference + 1));
}

/// Stages an entire batch in an already-open, empty transaction. The caller
/// may commit or abort it. The output slots receive one representation ID per mesh.
pub fn stage(o: *edit.EditOverlay, base: edit.Base, input: Columns, ids: []align(1) u64, metrics: *Metrics, clock: Clock) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    metrics.* = .{};
    if (!base.schemaBound()) return error.MeshRequiresSchema;
    if (!(input.scale > 0) or !std.math.isFinite(input.scale)) return error.InvalidMappingScale;
    switch (input.positions) {
        inline else => |positions| try stageWidth(o, base, positions, input, ids, metrics, clock),
    }
}

fn stageWidth(o: *edit.EditOverlay, base: edit.Base, positions: anytype, input: Columns, ids: []align(1) u64, metrics: *Metrics, clock: Clock) !void {
    const T = @typeInfo(@TypeOf(positions)).pointer.child;
    const checks = now(clock);
    if (positions.len % 3 != 0 or input.indices.len % 3 != 0 or input.offsets.len % 2 != 0 or
        input.closed.len == 0 or input.offsets.len / 2 != input.closed.len or ids.len != input.closed.len or
        input.offsets[0] != 0 or input.offsets[1] != 0) return error.InvalidMeshColumns;
    const vertices = std.math.cast(u32, positions.len / 3) orelse return error.InvalidMeshColumns;
    const triangles = std.math.cast(u32, input.indices.len / 3) orelse return error.InvalidMeshColumns;
    const legacy = base.schema == .ifc2x3;
    var open_vertices: u32 = 0;
    var open_triangles: u32 = 0;
    var poller: Poller = .of(o);
    for (0..input.closed.len) |i| {
        const mesh = try Mesh.at(input, i, vertices, triangles);
        try poller.tick(@as(u64, mesh.triangles) + 1);
        if (legacy and !mesh.closed) {
            open_vertices = @max(open_vertices, mesh.vertices);
            open_triangles = @max(open_triangles, mesh.triangles);
        }
        var triples = std.mem.window(u32, mesh.indices(input), 3, 3);
        while (triples.next()) |triangle| {
            const a = triangle[0];
            const b = triangle[1];
            const c = triangle[2];
            if (a >= mesh.vertices or b >= mesh.vertices or c >= mesh.vertices or a == b or a == c or b == c)
                return error.InvalidMeshIndex;
        }
    }
    var block: usize = 0;
    while (block < positions.len) : (block += poll_interval) {
        try poller.tick(poll_interval);
        for (positions[block..][0..@min(poll_interval, positions.len - block)]) |position|
            if (!std.math.isFinite(position)) return error.NonFiniteReal;
    }

    const scratch = memory.exactAllocator(o.allocator);
    const component_counts = try scratch.alloc(u32, if (open_vertices != 0) input.closed.len else 0);
    defer scratch.free(component_counts);
    const nodes = try scratch.alloc(Topology.Node, open_vertices);
    defer scratch.free(nodes);
    var topology: Topology = .{ .nodes = nodes };
    var rows: u64 = 0;
    var bound: u64 = storage.page_bytes;
    var needs_links = false;
    for (0..input.closed.len) |i| {
        const mesh = try Mesh.at(input, i, vertices, triangles);
        if (legacy and !mesh.closed) try poller.tick(mesh.triangles);
        const components = if (legacy and !mesh.closed) topology.connect(mesh.vertices, mesh.indices(input)) else 0;
        if (component_counts.len != 0) component_counts[i] = components;
        needs_links = needs_links or components > 1;
        rows += mesh.rows(legacy, components);
        bound += if (input.scale == 1) byteBound(T, mesh, legacy, components, 20) else byteBound(f64, mesh, legacy, components, 20);
    }
    metrics.checks_ms = now(clock) - checks;
    try poller.check();

    const bookkeeping = now(clock);
    const count = std.math.cast(u32, rows) orelse return error.SlotOverflow;
    if (rows * @sizeOf(u32) > std.math.maxInt(usize)) return memory.unknownOutOfMemory();
    // Seed growth conservatively before allocating record offsets. The
    // actual ID width below tightens the reported per-batch bound.
    if (memory.is_wasm) {
        // A tessellated singleton writes just two records. Large dedicated
        // runs can grow exactly and reuse each other's returned tail pages.
        const reserve_bound = bound + rows * @sizeOf(u32);
        memory.setBulkBound(if (!legacy and input.closed.len == 1) @min(reserve_bound, storage.bulk_chunk_bytes) else reserve_bound);
    }
    defer if (memory.is_wasm) {
        memory.setBulkBound(0);
    };
    const batch = try o.beginBulk(base, count);
    const digits = decimalDigits(batch.ids.first + (count - 1));
    for (0..input.closed.len) |i| metrics.upper_bound += blk: {
        const m = try Mesh.at(input, i, vertices, triangles);
        const n = if (component_counts.len != 0) component_counts[i] else 0;
        break :blk if (input.scale == 1) byteBound(T, m, legacy, n, digits) else byteBound(f64, m, legacy, n, digits);
    };
    if (needs_links) topology.links = try scratch.alloc(u32, open_triangles);
    defer scratch.free(topology.links);
    try batch.types.ensureTotalCapacityPrecise(o.allocator, try std.math.mul(usize, input.closed.len, if (legacy) 6 else 2));
    const start = now(clock);
    const setup_ms = start - bookkeeping;
    metrics.bookkeeping_ms = setup_ms;
    var encoder: Encoder = .{
        .scale = input.scale,
        .batch = batch,
        .arena = &o.arena,
        .digits = digits,
        .clock = clock,
        .metrics = metrics,
        .poller = poller,
        .chunk_bytes = @intCast(@min(storage.bulk_chunk_bytes, std.mem.alignForward(u64, metrics.upper_bound, storage.page_bytes))),
    };
    for (0..input.closed.len) |i| {
        const mesh = try Mesh.at(input, i, vertices, triangles);
        const coords = positions[@as(usize, mesh.vertex_start) * 3 ..][0 .. @as(usize, mesh.vertices) * 3];
        const indices = mesh.indices(input);
        const components = if (component_counts.len != 0) component_counts[i] else 0;
        ids[i] = if (legacy)
            try encoder.legacy(T, base, mesh, coords, indices, topology, components)
        else
            try encoder.tessellated(T, base, mesh, coords, indices);
    }
    metrics.assembly_ms = @max(0, now(clock) - start - metrics.formatting_ms - (metrics.bookkeeping_ms - setup_ms));
    metrics.body_bytes = batch.used_bytes;
    std.debug.assert(encoder.row == count and metrics.body_bytes <= metrics.upper_bound);
}

pub const Formatter = struct {
    bytes: []u8,
    len: usize = 0,

    pub fn put(self: *Formatter, bytes: []const u8) void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    pub fn byte(self: *Formatter, value: u8) void {
        self.bytes[self.len] = value;
        self.len += 1;
    }
    pub inline fn number(self: *Formatter, value: u64) void {
        self.len += real.formatU64(self.bytes[self.len..], value);
    }
    pub inline fn numberU32(self: *Formatter, value: u32) void {
        self.len += real.formatU32(self.bytes[self.len..], value);
    }
    pub fn ref(self: *Formatter, id: u64) void {
        self.byte('#');
        self.number(id);
    }
};

const coordinate_block = 128;
const Triple = struct {
    buffer: [coordinatesBound(f64)]u8,
    len: u8,
};
fn formatBlock(comptime T: type, scalars: []const T, output: []Triple) !void {
    for (output, 0..) |*tuple, i| {
        var p: usize = 0;
        const dst = &tuple.buffer;
        dst[p] = '(';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3], dst[p..]);
        dst[p] = ',';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3 + 1], dst[p..]);
        dst[p] = ',';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3 + 2], dst[p..]);
        dst[p] = ')';
        p += 1;
        tuple.len = @intCast(p);
    }
}

noinline fn formatPointsDirectChunk(comptime T: type, scalars: []const T, writer: *Formatter, first_point: bool) !void {
    const count = scalars.len / 3;
    var p = writer.len;
    const out = writer.bytes;
    for (0..count) |i| {
        if (!first_point or i != 0) {
            out[p] = ',';
            p += 1;
        }
        out[p] = '(';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3], out[p..]);
        out[p] = ',';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3 + 1], out[p..]);
        out[p] = ',';
        p += 1;
        p += try real.encodeMeshInto(T, scalars[i * 3 + 2], out[p..]);
        out[p] = ')';
        p += 1;
    }
    writer.len = p;
}

noinline fn formatTrianglesChunk(writer: *Formatter, indices: []const u32, first_tri: bool) void {
    const count = indices.len / 3;
    var p = writer.len;
    const out = writer.bytes;
    for (0..count) |i| {
        if (!first_tri or i != 0) {
            out[p] = ',';
            p += 1;
        }
        out[p] = '(';
        p += 1;
        p += real.formatU32(out[p..], indices[i * 3] + 1);
        out[p] = ',';
        p += 1;
        p += real.formatU32(out[p..], indices[i * 3 + 1] + 1);
        out[p] = ',';
        p += 1;
        p += real.formatU32(out[p..], indices[i * 3 + 2] + 1);
        out[p] = ')';
        p += 1;
    }
    writer.len = p;
}

const Encoder = struct {
    scale: f64,
    batch: *edit.bulk.Batch,
    arena: *storage.Arena,
    digits: usize,
    chunk_bytes: usize,
    clock: Clock,
    metrics: *Metrics,
    poller: Poller,
    row: u32 = 0,
    handle: storage.Handle = undefined,

    fn run(self: *Encoder, base: edit.Base, comptime kind: Kind) void {
        self.batch.types.appendAssumeCapacity(.{ .first = self.row, .type_id = base.schema.entityIndex(kind.name()).? });
    }
    fn id(self: *const Encoder) u64 {
        return self.batch.ids.first + self.row;
    }
    fn begin(self: *Encoder, comptime kind: Kind, payload: u64) !Formatter {
        const bound = std.math.cast(usize, recordBound(kind, self.digits, payload)) orelse return memory.unknownOutOfMemory();
        try self.poller.tick(1);
        const previous = self.batch.chunks.items.len;
        const tail = if (previous != 0) self.arena.chunks.items[self.handle.chunk] else null;
        const acquire = if (tail) |chunk| chunk.dedicated or chunk.bytes.len - chunk.used < bound or bound > self.chunk_bytes else true;
        const start = if (acquire) now(self.clock) else 0;
        const region = try self.batch.beginRecord(self.arena, self.row, bound, self.chunk_bytes);
        if (acquire) self.metrics.bookkeeping_ms += now(self.clock) - start;
        self.handle = region.handle;
        var writer: Formatter = .{ .bytes = region.bytes };
        writer.ref(self.id());
        // Inline static text into the writer. The same schema names are
        // already present for type lookup in the linked module.
        inline for (comptime "=" ++ kind.name() ++ "(") |character| writer.byte(character);
        return writer;
    }
    fn finish(self: *Encoder, writer: *Formatter) void {
        writer.put(");\n");
        self.batch.finishRecord(self.arena, self.row, self.handle, writer.len);
        self.row += 1;
    }
    fn points(self: *Encoder, comptime T: type, coordinates: []const T, list: ?*Formatter) !void {
        if (self.scale != 1) {
            var block: [coordinate_block * 3]f64 = undefined;
            var start: usize = 0;
            while (start < coordinates.len) {
                const n = @min(coordinates.len - start, block.len);
                try self.poller.tick(n / 3);
                for (block[0..n], coordinates[start..][0..n]) |*dst, src| {
                    dst.* = @as(f64, src) * self.scale;
                    if (!std.math.isFinite(dst.*)) return error.NonFiniteReal;
                }
                if (list) |writer| {
                    try formatPointsDirectChunk(f64, block[0..n], writer, start == 0);
                } else {
                    var tuples: [coordinate_block]Triple = undefined;
                    try formatBlock(f64, block[0..n], tuples[0 .. n / 3]);
                    for (tuples[0 .. n / 3]) |tuple| {
                        var writer = try self.begin(.point, coordinatesBound(f64));
                        writer.put(tuple.buffer[0..tuple.len]);
                        self.finish(&writer);
                    }
                }
                start += n;
            }
            return;
        }
        if (list) |writer| {
            var start: usize = 0;
            while (start < coordinates.len) {
                const n: usize = @min(coordinate_block, (coordinates.len - start) / 3);
                try self.poller.tick(n);
                const time = now(self.clock);
                try formatPointsDirectChunk(T, coordinates[start..][0 .. n * 3], writer, start == 0);
                self.metrics.formatting_ms += now(self.clock) - time;
                start += n * 3;
            }
            return;
        }
        var formatted: [coordinate_block]Triple = undefined;
        var start: usize = 0;
        while (start < coordinates.len) {
            const n: usize = @min(coordinate_block, (coordinates.len - start) / 3);
            try self.poller.tick(n);
            const time = now(self.clock);
            try formatBlock(T, coordinates[start..][0 .. n * 3], formatted[0..n]);
            self.metrics.formatting_ms += now(self.clock) - time;
            for (formatted[0..n]) |tuple| {
                var writer = try self.begin(.point, coordinatesBound(T));
                writer.put(tuple.buffer[0..tuple.len]);
                self.finish(&writer);
            }
            start += n * 3;
        }
    }
    fn tessellated(self: *Encoder, comptime T: type, base: edit.Base, mesh: Mesh, coords: []const T, indices: []const u32) !u64 {
        self.run(base, .point_list);
        const points_id = self.id();
        var point_list = try self.begin(.point_list, 5 + @as(u64, mesh.vertices) * (if (self.scale == 1) coordinatesBound(T) else coordinatesBound(f64)));
        point_list.byte('(');
        try self.points(T, coords, &point_list);
        point_list.byte(')');
        if (base.schema == .ifc4x3_add2) point_list.put(",$");
        self.finish(&point_list);

        self.run(base, .face_set);
        const face_set_id = self.id();
        var face_set = try self.begin(.face_set, self.digits + 16 + @as(u64, mesh.triangles) * (3 * decimalDigits(mesh.vertices) + 5));
        face_set.ref(points_id);
        face_set.put(if (mesh.closed) ",$,.T.,(" else ",$,.F.,(");
        var tri_start: usize = 0;
        while (tri_start < mesh.triangles) {
            const chunk: usize = @min(@as(usize, 256), mesh.triangles - tri_start);
            try self.poller.tick(chunk);
            formatTrianglesChunk(&face_set, indices[tri_start * 3 ..][0 .. chunk * 3], tri_start == 0);
            tri_start += chunk;
        }
        face_set.put("),$");
        self.finish(&face_set);
        return face_set_id;
    }
    fn legacy(self: *Encoder, comptime T: type, base: edit.Base, mesh: Mesh, coords: []const T, indices: []const u32, topology: Topology, components: u32) !u64 {
        const reference = self.digits + 1;
        self.run(base, .point);
        const first_point = self.id();
        try self.points(T, coords, null);
        self.run(base, .loop);
        const first_loop = self.id();
        for (0..mesh.triangles) |i| {
            var loop = try self.begin(.loop, 4 + 3 * reference);
            loop.byte('(');
            for (indices[i * 3 ..][0..3], 0..) |index, j| {
                if (j != 0) loop.byte(',');
                loop.ref(first_point + index);
            }
            loop.byte(')');
            self.finish(&loop);
        }
        self.run(base, .bound);
        const first_bound = self.id();
        for (0..mesh.triangles) |i| {
            var bound = try self.begin(.bound, reference + 4);
            bound.ref(first_loop + i);
            bound.put(",.T.");
            self.finish(&bound);
        }
        self.run(base, .face);
        const first_face = self.id();
        for (0..mesh.triangles) |i| {
            var face = try self.begin(.face, reference + 2);
            face.byte('(');
            face.ref(first_bound + i);
            face.byte(')');
            self.finish(&face);
        }
        if (mesh.closed) {
            self.run(base, .shell);
            const shell_id = self.id();
            try self.referenceList(.shell, first_face, mesh.triangles);
            self.run(base, .brep);
            const result = self.id();
            var brep = try self.begin(.brep, reference);
            brep.ref(shell_id);
            self.finish(&brep);
            return result;
        }
        self.run(base, .connected_faces);
        const first_set = self.id();
        if (components == 1) {
            try self.referenceList(.connected_faces, first_face, mesh.triangles);
        } else {
            for (topology.linkFaces(mesh, indices)) |node| {
                if (node.size != 0) try self.connectedFaces(first_face, node.size, topology.links);
            }
        }
        self.run(base, .face_model);
        const result = self.id();
        try self.referenceList(.face_model, first_set, components);
        return result;
    }
    fn connectedFaces(self: *Encoder, first_face: u64, head: u32, links: []const u32) !void {
        var count: u64 = 0;
        var face = head;
        while (face != 0) : (face = links[face - 1]) count += 1;
        var writer = try self.begin(.connected_faces, 1 + count * (self.digits + 2));
        writer.byte('(');
        face = head;
        while (face != 0) : (face = links[face - 1]) {
            if (face != head) writer.byte(',');
            writer.ref(first_face + face - 1);
        }
        writer.byte(')');
        self.finish(&writer);
    }
    fn referenceList(self: *Encoder, comptime kind: Kind, first: u64, count: u32) !void {
        try self.poller.tick(count);
        var writer = try self.begin(kind, 1 + @as(u64, count) * (self.digits + 2));
        writer.byte('(');
        for (0..count) |i| {
            if (i != 0) writer.byte(',');
            writer.ref(first + i);
        }
        writer.byte(')');
        self.finish(&writer);
    }
};
