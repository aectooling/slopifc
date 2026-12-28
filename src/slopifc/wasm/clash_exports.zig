//! Clash scenes borrow immutable render columns. Uploaded columns have one
//! owner block per model. The run arena and scene staging share a byte cap.
const std = @import("std");
const abi = @import("types.zig");
const engine = @import("../clash/clash.zig");
const t = engine.types;
const representations = engine.representations;
const compare = @import("compare_exports.zig");
const pin = @import("../edit/pin.zig");
const Counter = compare.Counter;
const groups = @import("../clash/summary.zig");
const A = @import("page_heap.zig").allocator;
const Span = abi.Span;
const Render = abi.RenderDescriptor;
const limit: u64 = 128 << 20;
const host = struct {
    extern fn slopifc_wasm_edit_clash_translations(u32, u32, *Span) i32;
    extern fn slopifc_wasm_render_descriptor(u32, *u32) i32;
    extern fn slopifc_wasm_semantic_index_descriptor(u32, *u32) i32;
    extern fn slopifc_wasm_entity_line(u32, u32, *Span) i32;
    extern fn slopifc_wasm_product_anchor(u32, u64, *[4]f64) i32;
    extern fn slopifc_wasm_source_digest(u32, *[32]u8) i32;
    extern fn slopifc_wasm_model_info(u32, *abi.ModelInfo) i32;
};
const wire = t.Wire(Span);
const Meta = wire.Meta;
const Model = wire.Model;
const Info = wire.Info;
const Page = wire.Page;
const Ingest = wire.Ingest;
const Member = wire.Member;
comptime {
    std.debug.assert(@sizeOf(Model) == 48 and @offsetOf(Model, "meta") == 24 and @sizeOf(Meta) == 56 and @offsetOf(Meta, "elevation_m") == 48);
    std.debug.assert(@sizeOf(Info) == 56 and @offsetOf(Info, "work") == 16 and @sizeOf(Ingest) == 16 and @sizeOf(Page) == 48 and @sizeOf(Member) == 16);
}
const Block = struct { data: []align(8) u8, adopted: bool = false };
// A v2 upload carries one source and, at reserved, an optional second
// RenderDescriptor offset in the same owned block. Metadata is read once.
const Source = struct { translations: [2]Span = .{ .{}, .{} }, desc: Model, render: Render, second: ?Render = null, hold: compare.Hold = .none, sealed: u32 = 0, semantic: ?*const abi.SemanticIndexDescriptor = null };
const Job = struct { id: u32, counter: Counter, arena: std.heap.ArenaAllocator, result: engine.Result, digests: []groups.ModelDigest, ingest_ns: u64, detect_ns: u64, output: []u8 = &.{} };
const Scene = struct {
    id: u32,
    counter: Counter,
    blocks: std.ArrayList(Block) = .empty,
    models: std.ArrayList(Source) = .empty,
    job: ?*Job = null,
    next: ?*Scene = null,
    fn block(s: *Scene, ptr: u32) ?*Block {
        for (s.blocks.items) |*b| if (@intFromPtr(b.data.ptr) == ptr) return b;
        return null;
    }
    fn release(s: *Scene) void {
        if (s.job) |j| {
            j.counter.interface().free(j.output);
            j.arena.deinit();
            s.counter.interface().destroy(j);
            s.job = null;
        }
    }
    fn readable(s: *Scene) bool {
        for (s.models.items) |src| {
            if (src.desc.version == 2 and src.hold == .none and !hasSealedSource()) return false;
            if (src.sealed != 0) {
                var descriptor: u32 = 0;
                if (host.slopifc_wasm_render_descriptor(src.sealed, &descriptor) != 0 or descriptor != src.desc.render) return false;
            }
        }
        return true;
    }
    fn close(s: *Scene) void {
        s.release();
        const a = s.counter.interface();
        for (s.blocks.items) |b| a.free(b.data);
        s.blocks.deinit(a);
        for (s.models.items) |m| m.hold.release();
        s.models.deinit(a);
        A.destroy(s);
    }
};
var head: ?*Scene = null;
var serial: u32 = 0;
var error_buffer: [96]u8 = undefined;
var message: []const u8 = "";
fn fail(e: anyerror) i32 {
    @branchHint(.cold);
    const name = @errorName(e);
    message = std.fmt.bufPrint(&error_buffer, "clash: {s}", .{name}) catch "clash: error";
    return if (e == error.OutOfMemory) -4 else -3;
}
fn badPtr(comptime T: type, p: anytype) bool {
    return @intFromPtr(p) == 0 or @import("memory.zig").misaligned(T, p);
}
fn id() u32 {
    serial +%= 1;
    if (serial == 0) serial = 1;
    return serial;
}
fn scene(key: u32) ?*Scene {
    var it = head;
    while (it) |s| : (it = s.next) if (s.id == key) return s;
    return null;
}
fn owner(key: u32) ?*Scene {
    var it = head;
    while (it) |s| : (it = s.next) if (s.job != null and s.job.?.id == key) return s;
    return null;
}
pub export fn slopifc_wasm_edit_clash_abi_version() u32 {
    return 2;
}
pub export fn slopifc_wasm_edit_clash_last_error(out: *align(1) Span) i32 {
    if (badPtr(Span, out)) return fail(error.InvalidPointer);
    out.* = Span.of(message);
    return 0;
}
pub export fn slopifc_wasm_edit_clash_scene_create(bytes: u64, out: *align(1) u32) i32 {
    if (badPtr(u32, out)) return fail(error.InvalidPointer);
    const s = A.create(Scene) catch return fail(error.OutOfMemory);
    s.* = .{ .id = id(), .counter = .{ .child = A, .limit = if (bytes == 0) limit else bytes }, .next = head };
    head = s;
    out.* = s.id;
    return 0;
}
pub export fn slopifc_wasm_edit_clash_scene_alloc(key: u32, len: u32, out: *align(1) u32) i32 {
    if (badPtr(u32, out)) return fail(error.InvalidPointer);
    const s = scene(key) orelse return fail(error.UnknownScene);
    if (len == 0) return fail(error.InvalidBuffer);
    const a = s.counter.interface();
    const data = a.alignedAlloc(u8, .@"8", len) catch return fail(error.OutOfMemory);
    s.blocks.append(a, .{ .data = data }) catch {
        a.free(data);
        return fail(error.OutOfMemory);
    };
    out.* = @intFromPtr(data.ptr);
    return 0;
}
pub export fn slopifc_wasm_edit_clash_scene_free(key: u32, ptr: u32) i32 {
    const s = scene(key) orelse return fail(error.UnknownScene);
    for (s.blocks.items, 0..) |b, i| {
        if (@intFromPtr(b.data.ptr) != ptr) continue;
        if (b.adopted) return fail(error.AdoptedBuffer);
        s.counter.interface().free(b.data);
        _ = s.blocks.swapRemove(i);
        return 0;
    }
    return fail(error.UnknownBuffer);
}
fn append(s: *Scene, src: Source) !void {
    if (s.job != null) return error.ActiveJob;
    for (s.models.items) |m| if (m.desc.model == src.desc.model) return error.DuplicateModel;
    try s.models.append(s.counter.interface(), src);
}
fn hasSealedSource() bool {
    var info: abi.ModelInfo = .{};
    return host.slopifc_wasm_model_info(abi.model_handle, &info) == 0 and info.state == @backingInt(abi.State.sealed);
}
pub export fn slopifc_wasm_edit_clash_scene_add_buffers(key: u32, d: *align(1) const Model, view: u32) i32 {
    return addBuffers(key, d, view, null);
}
/// Session-only sidecars live in the same owned block as the render columns.
pub export fn slopifc_wasm_edit_clash_scene_add_prepared(key: u32, d: *align(1) const Model, view: u32, offsets: u32) i32 {
    return addBuffers(key, d, view, offsets);
}
fn addBuffers(key: u32, d: *align(1) const Model, view: u32, offsets: ?u32) i32 {
    if (badPtr(Model, d)) return fail(error.InvalidPointer);
    const s = scene(key) orelse return fail(error.UnknownScene);
    const b = s.block(d.block) orelse return fail(error.UnknownBuffer);
    if (b.adopted or d.size != 48) return fail(error.InvalidDescriptor);
    switch (d.version) {
        1 => if (d.reserved != 0) return fail(error.InvalidDescriptor),
        2 => {
            if (d.model != 0 or d.meta.len != 0 or d.edges.len != 0) return fail(error.InvalidDescriptor);
            if (view == 0 and !hasSealedSource()) return fail(error.UnpreparedModel);
        },
        3 => if (view != 0 or offsets == null) return fail(error.InvalidDescriptor),
        else => return fail(error.InvalidDescriptor),
    }
    const second = if (d.reserved == 0) null else (slice(Render, .{ .ptr = d.reserved, .len = 1 }, b.data) catch |e| return fail(e))[0];
    const render = slice(Render, .{ .ptr = d.render, .len = 1 }, b.data) catch |e| return fail(e);
    var translations: [2]Span = .{ .{}, .{} };
    if (offsets) |ptr| {
        const spans = slice(Span, .{ .ptr = ptr, .len = 2 }, b.data) catch |e| return fail(e);
        translations = spans[0..2].*;
        if (translations[0].len != @as(u64, render[0].instance_count) * 3 or
            translations[1].len != (if (second) |r| @as(u64, r.instance_count) * 3 else 0)) return fail(error.InvalidColumn);
    }
    const hold: compare.Hold = if (view == 0) .none else compare.bind(abi.model_handle, .{ .kind = compare.endpoint_view, .id = view }) catch |e| return fail(e);
    append(s, .{ .translations = translations, .desc = d.*, .render = render[0], .second = second, .hold = hold }) catch |e| {
        hold.release();
        return fail(e);
    };
    b.adopted = true;
    return 0;
}
pub export fn slopifc_wasm_edit_clash_scene_add_sealed(key: u32, handle: u32, opt: *align(1) const Ingest) i32 {
    if (badPtr(Ingest, opt)) return fail(error.InvalidPointer);
    const s = scene(key) orelse return fail(error.UnknownScene);
    if (opt.version != 1 or opt.size != 16 or opt.reserved != 0) return fail(error.InvalidDescriptor);
    var ptr: u32 = 0;
    var sem: u32 = 0;
    if (host.slopifc_wasm_render_descriptor(handle, &ptr) != 0 or host.slopifc_wasm_semantic_index_descriptor(handle, &sem) != 0) return fail(error.UnpreparedModel);
    var offsets: Span = .{};
    if (host.slopifc_wasm_edit_clash_translations(handle, 0, &offsets) != 0) return fail(error.UnpreparedModel);
    const render = @as(*const Render, @ptrFromInt(ptr)).*;
    if (offsets.len != @as(u64, render.instance_count) * 3) return fail(error.InvalidColumn);
    append(s, .{ .translations = .{ offsets, .{} }, .desc = .{ .version = 1, .size = 48, .model = opt.model, .block = 0, .render = ptr, .meta = .{}, .edges = .{}, .digest = .{} }, .render = render, .sealed = handle, .semantic = @ptrFromInt(sem) }) catch |e| return fail(e);
    return 0;
}
fn slice(comptime T: type, sp: Span, b: ?[]const u8) ![]const T {
    if (sp.len == 0) return &.{};
    const begin: u64 = if (b) |v| @intFromPtr(v.ptr) else 1;
    const end: u64 = if (b) |v| begin + v.len else @as(u64, @wasmMemorySize(0)) * 65536;
    if (sp.ptr < begin or sp.ptr % @alignOf(T) != 0 or @as(u64, sp.ptr) + @as(u64, sp.len) * @sizeOf(T) > end) return error.InvalidSpan;
    return @as([*]const T, @ptrFromInt(sp.ptr))[0..sp.len];
}
fn col(comptime T: type, sp: Span, b: ?[]const u8, n: usize) ![]const T {
    if (sp.len != n) return error.InvalidColumn;
    return slice(T, sp, b);
}
/// Set bits per (model, id). Id 0 holds the bits of a whole-model member.
const Sets = struct {
    map: std.AutoHashMapUnmanaged(struct { model: u32, id: u64 }, u32) = .{},
    fn init(a: std.mem.Allocator, members: []const Member, c: *t.Control) !Sets {
        var sets: Sets = .{};
        for (members) |m| {
            try c.tick();
            if (m.sets == 0 or m.sets > 3) return error.InvalidRequest;
            const slot = try sets.map.getOrPutValue(a, .{ .model = m.model, .id = m.id }, 0);
            slot.value_ptr.* |= m.sets;
        }
        return sets;
    }
    fn bits(sets: *const Sets, model: u32, eid: u64) u32 {
        return (sets.map.get(.{ .model = model, .id = 0 }) orelse 0) | (sets.map.get(.{ .model = model, .id = eid }) orelse 0);
    }
};
fn load(s: *Scene, src: Source, sets: ?*const Sets, meshes: *std.ArrayList(t.Mesh), products: *std.ArrayList(t.Product), excluded: *engine.exclusions.Index, a: std.mem.Allocator, c: *t.Control) ![]const u8 {
    @branchHint(.cold);
    const d = src.desc;
    const b: ?[]const u8 = if (src.sealed != 0) null else s.block(d.block).?.data;
    const first_product = products.items.len;
    var digest = try slice(u8, d.digest, b);
    if (src.sealed != 0) {
        var hash: [32]u8 = undefined;
        if (host.slopifc_wasm_source_digest(src.sealed, &hash) != 0) return error.ClosedModel;
        digest = try a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
    }
    const plan: representations.Plan = .{ .a = .{}, .b = .{}, .separate = src.second != null };
    c.req.flags = plan.flags(c.req.flags);
    try loadRender(src.render, src.translations[0], plan.first(), d, b, digest, sets, meshes, products, a, c);
    if (src.second) |second| try loadRender(second, src.translations[1], plan.second().?, d, b, digest, sets, meshes, products, a, c);
    return finishLoad(src, b, digest, first_product, products, excluded, a, c);
}
fn loadRender(r: Render, translations: Span, pass: representations.Pass, d: Model, b: ?[]const u8, digest: []const u8, sets: ?*const Sets, meshes: *std.ArrayList(t.Mesh), products: *std.ArrayList(t.Product), a: std.mem.Allocator, c: *t.Control) !void {
    const sealed = b == null;
    const ng = r.geometry_count;
    const ni = r.instance_count;
    const ne = r.entity_count;
    const stride = r.vertex_stride;
    if (stride != 3 and stride != 6) return error.InvalidStride;
    const vc = try slice(Span, r.vertex_chunks, b);
    const ic = try slice(Span, r.index_chunks, b);
    const vci = try col(u32, r.geometry_vertex_chunk_indices, b, ng);
    const ici = try col(u32, r.geometry_index_chunk_indices, b, ng);
    const starts = try col(u32, r.geometry_index_offsets, b, ng);
    const counts = try col(u32, r.geometry_index_counts, b, ng);
    const vstarts = try col(u32, r.geometry_vertex_offsets, b, ng);
    const vcounts = try col(u32, r.geometry_vertex_counts, b, ng);
    const base: u32 = @intCast(meshes.items.len);
    const bounds = try slice(f32, r.geometry_bounds, b);
    if (bounds.len != 0 and bounds.len != @as(u64, ng) * 6) return error.InvalidBounds;
    for (0..ng) |i| {
        try c.tick();
        if (vci[i] >= vc.len or ici[i] >= ic.len) return error.InvalidChunk;
        const vertices = try slice(f32, vc[vci[i]], b);
        const indices = try slice(u32, ic[ici[i]], b);
        const end = @as(u64, vstarts[i]) + vcounts[i];
        if (@as(u64, starts[i]) + counts[i] > indices.len or counts[i] % 3 != 0 or end * stride > vertices.len) return error.InvalidGeometry;
        const idx = indices[starts[i]..][0..counts[i]];
        var box = t.Box{};
        const from_descriptor = sealed and bounds.len != 0;
        if (from_descriptor) {
            const v = bounds[i * 6 ..];
            box = .{ .lo = .{ v[0], v[1], v[2] }, .hi = .{ v[3], v[4], v[5] } };
        }
        if (!from_descriptor) for (idx) |v| {
            try c.tick();
            if (v < vstarts[i] or v >= end) return error.InvalidIndex;
            const xyz = vertices[v * stride ..][0..3];
            const p: t.V = .{ xyz[0], xyz[1], xyz[2] };
            if (!finite(p)) return error.InvalidVertex;
            box = box.join(t.Box.point(p));
        };
        try meshes.append(a, .{ .vertices = vertices, .indices = idx, .stride = stride, .bounds = box });
    }
    const gi = try col(u32, r.instance_geometry_indices, b, ni);
    const ei = try col(u32, r.instance_entity_indices, b, ni);
    const matrices = try col(f32, r.instance_matrices, b, try std.math.mul(usize, ni, 16));
    const offsets = if (translations.len == 0) &.{} else try col(f64, translations, b, try std.math.mul(usize, ni, 3));
    if (r.instance_flags.len != 0) {
        const flags = try col(u8, r.instance_flags, b, ni);
        try engine.joinFacePartitions(a, meshes.items[base..], gi, flags, ei, matrices, c);
    }
    const ids = try col(u64, r.entity_express_ids, b, ne);
    const org = try col(f64, r.model_origin, b, 3);
    const origin: t.V = org[0..3].*;
    if (!finite(origin)) return error.InvalidOrigin;
    const meta = if (d.version == 3) &.{} else try slice(Meta, d.meta, b);
    if (meta.len != 0 and meta.len != ne) return error.InvalidMetadata;
    for (0..ni) |i| {
        try c.tick();
        if (gi[i] >= ng or ei[i] >= ne) return error.InvalidInstance;
        if (meshes.items[base + gi[i]].indices.len == 0) continue;
        const m = matrices[i * 16 ..];
        var matrix: t.Transform = undefined;
        for (0..4) |k| {
            const p: t.V = .{ m[k * 4], m[k * 4 + 1], m[k * 4 + 2] };
            if (!finite(p)) return error.InvalidMatrix;
            if (k == 3) matrix.offset = p else matrix.cols[k] = p;
        }
        if (offsets.len != 0) {
            matrix.offset = offsets[3 * i ..][0..3].*;
            if (!finite(matrix.offset)) return error.InvalidMatrix;
        }
        const set = if (sets) |v| v.bits(d.model, ids[ei[i]]) else 3;
        var prod = (try pass.instance(.{ .id = ids[ei[i]], .model = d.model, .set = set, .origin = origin, .geometry = gi[i], .matrix = matrix, .digest = digest }, base)) orelse continue;
        if (meta.len != 0) {
            const v = meta[ei[i]];
            prod.guid = try slice(u8, v.guid, b);
            prod.name = try slice(u8, v.name, b);
            prod.storey = try slice(u8, v.storey, b);
            prod.storey_guid = try slice(u8, v.storey_guid, b);
            if (v.has_elevation != 0) {
                if (!std.math.isFinite(v.elevation_m)) return error.InvalidMetadata;
                prod.elevation_m = v.elevation_m;
            }
            prod.ifc_class = try slice(u8, v.ifc_class, b);
            prod.physical = v.physical != 0 and !nonPhysical(prod.ifc_class);
        }
        if (c.req.exclusion_flags & 16 == 0 or prod.physical) try products.append(a, prod);
    }
}
fn finishLoad(src: Source, b: ?[]const u8, digest: []const u8, first_product: usize, products: *std.ArrayList(t.Product), excluded: *engine.exclusions.Index, a: std.mem.Allocator, c: *t.Control) ![]const u8 {
    const d = src.desc;
    if (d.version == 3) {
        try loadFederation(d, b.?, products.items[first_product..], excluded, a, c);
    } else for (try slice(engine.exclusions.Edge, d.edges, b)) |edge| {
        try c.tick();
        try excluded.add(a, d.model, edge.a, edge.b, edge.flags);
    }
    if (src.sealed != 0) try metadata(src.sealed, null, src.semantic, d.model, products.items[first_product..], excluded, a, c);
    if (d.version == 2 and src.hold == .none) try metadata(abi.model_handle, null, null, d.model, products.items[first_product..], excluded, a, c);
    if (src.hold == .view) {
        var borrow = try pin.Borrow.begin(src.hold.view.snapshot);
        defer borrow.end();
        try metadata(abi.model_handle, &borrow, null, d.model, products.items[first_product..], excluded, a, c);
    }
    if (c.req.exclusion_flags & 16 != 0) {
        var write = first_product;
        for (products.items[first_product..]) |product| {
            if (!product.physical) continue;
            products.items[write] = product;
            write += 1;
        }
        products.items.len = write;
    }
    return digest;
}
fn finite(v: t.V) bool {
    return @reduce(.And, @abs(v) < @as(t.V, @splat(t.inf)));
}
fn nanos() u64 {
    const emit = @extern(*const fn (u32, u32, u32) callconv(.c) i32, .{ .name = "slopifc_wasm_emit", .library_name = "env" });
    var ms: f64 = 0;
    if (emit(0xffffffff, @intFromPtr(&ms), 8) != 0 or !(ms >= 0 and ms < 1.8e13)) return 0;
    return @intFromFloat(ms * 1e6);
}
fn poll() bool {
    const emit = @extern(*const fn (u32, u32, u32) callconv(.c) i32, .{ .name = "slopifc_wasm_emit", .library_name = "env" });
    var flag: u32 = 0;
    return emit(0xfffffffe, @intFromPtr(&flag), 4) == 0 and flag != 0;
}
fn execute(s: *Scene, req: t.Request) !u32 {
    if (s.job != null) return error.ActiveJob;
    if (!s.readable()) return error.ClosedModel;
    if (req.version != 2 or req.size != 96 or !std.math.isFinite(req.clearance_m) or !std.math.isFinite(req.hard_tolerance_m) or req.hard_tolerance_m < 0 or req.clearance_m < 0 or req.flags & 3 == 0 or req.flags & ~@as(u32, 127) != 0 or req.max_tri_bvh_leaf != 4 or !std.mem.allEqual(u32, &req.reserved, 0)) return error.InvalidRequest;
    if (req.flags & 4 == 0 and (req.members_ptr != 0 or req.members_len != 0)) return error.InvalidRequest;
    const j = try s.counter.interface().create(Job);
    errdefer s.counter.interface().destroy(j);
    j.counter = .{ .child = s.counter.interface(), .limit = if (req.memory_limit_bytes == 0) limit else req.memory_limit_bytes };
    const mem = j.counter.interface();
    j.arena = std.heap.ArenaAllocator.init(mem);
    errdefer j.arena.deinit();
    const a = j.arena.allocator();

    var meshes: std.ArrayList(t.Mesh) = .empty;
    var products: std.ArrayList(t.Product) = .empty;
    var excluded = engine.exclusions.Index{};
    var control = t.Control{ .req = req, .poll = if (req.flags & 8 != 0) poll else null };
    // Metadata was read in the session owners before the scene was uploaded.
    // Charge it before any further ticks, including set construction.
    for (s.models.items) |m| {
        if (m.desc.version != 3) continue;
        const block = s.block(m.desc.block) orelse return error.UnknownBuffer;
        const bytes = try slice(u8, m.desc.meta, block.data);
        if (bytes.len < @sizeOf(Packet)) return error.InvalidMetadata;
        const packet = std.mem.bytesAsValue(Packet, bytes[0..@sizeOf(Packet)]);
        if (packet.work > t.workBudget(req.work_budget) - control.work) return error.WorkBudget;
        control.work += packet.work;
    }
    const started = nanos();
    var sets: ?Sets = null;
    if (req.flags & 4 != 0) sets = try Sets.init(a, try slice(Member, .{ .ptr = req.members_ptr, .len = req.members_len }, null), &control);
    j.digests = try a.alloc(groups.ModelDigest, s.models.items.len);
    for (s.models.items, j.digests) |m, *item| {
        item.* = .{ .model_id = m.desc.model, .digest = load(s, m, if (sets) |*v| v else null, &meshes, &products, &excluded, a, &control) catch |err|
            return if (err == error.OutOfMemory and (j.counter.refused or s.counter.refused)) error.MemoryLimit else err };
    }
    std.sort.heap(groups.ModelDigest, j.digests, {}, groups.ModelDigest.less);
    const loaded = nanos();
    j.ingest_ns = loaded -| started;
    j.result = engine.run(a, mem, .{ .meshes = meshes.items, .products = products.items, .excluded = excluded }, &control) catch |err|
        return if (err == error.OutOfMemory and (j.counter.refused or s.counter.refused)) error.MemoryLimit else err;
    j.detect_ns = nanos() -| loaded;
    j.id = id();
    j.output = &.{};
    s.job = j;
    return j.id;
}
pub export fn slopifc_wasm_edit_clash_run(key: u32, req: *align(1) const t.Request, out: *align(1) u32) i32 {
    if (badPtr(t.Request, req) or badPtr(u32, out)) return fail(error.InvalidPointer);
    const s = scene(key) orelse return fail(error.UnknownScene);
    out.* = execute(s, req.*) catch |e| return fail(e);
    return 0;
}
pub export fn slopifc_wasm_edit_clash_job_info(key: u32, out: *align(1) Info) i32 {
    if (badPtr(Info, out)) return fail(error.InvalidPointer);
    const s = owner(key) orelse return fail(error.UnknownJob);
    const j = s.job.?;
    out.* = .{ .count = @intCast(j.result.rows.len), .status = @intFromBool(j.result.partial), .work = j.result.work, .peak_bytes = s.counter.peak, .retained_bytes = s.counter.live, .ingest_ns = j.ingest_ns, .detect_ns = j.detect_ns };
    return 0;
}
fn json(j: *Job, value: anytype, out: *align(1) Span) i32 {
    @branchHint(.cold);
    const a = j.counter.interface();
    a.free(j.output);
    j.output = &.{};
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    engine.report.write(&output.writer, value) catch return fail(error.OutOfMemory);
    j.output = output.toOwnedSlice() catch return fail(error.OutOfMemory);
    out.* = Span.of(j.output);
    return 0;
}
pub export fn slopifc_wasm_edit_clash_summary(key: u32, out: *align(1) Span) i32 {
    @branchHint(.cold);
    if (badPtr(Span, out)) return fail(error.InvalidPointer);
    const s = owner(key) orelse return fail(error.UnknownJob);
    const j = s.job.?;
    if (!s.readable()) return fail(error.ClosedModel);
    var scratch = std.heap.ArenaAllocator.init(j.counter.interface());
    defer scratch.deinit();
    var summary = groups.build(scratch.allocator(), j.result.rows, j.result.partial, s.counter.peak) catch |e| return fail(e);
    summary.excluded_pairs = j.result.excluded_pairs;
    summary.model_digests = j.digests;
    summary.ingest_ns = j.ingest_ns;
    summary.detect_ns = j.detect_ns;
    return json(j, summary, out);
}
pub export fn slopifc_wasm_edit_clash_page(key: u32, req: *align(1) const Page, out: *align(1) Span) i32 {
    @branchHint(.cold);
    if (badPtr(Page, req) or badPtr(Span, out)) return fail(error.InvalidPointer);
    const s = owner(key) orelse return fail(error.UnknownJob);
    const j = s.job.?;
    if (!s.readable()) return fail(error.ClosedModel);
    if (req.count > 500 or req.offset > j.result.rows.len) return fail(error.InvalidPage);
    if (req.kind > 2) return fail(error.InvalidPage);
    if (req.kind == 0 and req.element == 0 and req.storey.len == 0 and req.discipline_a.len == 0 and req.discipline_b.len == 0) {
        const rest = j.result.rows[req.offset..];
        return json(j, rest[0..@min(req.count, rest.len)], out);
    }
    const storey = slice(u8, req.storey, null) catch |e| return fail(e);
    const da = slice(u8, req.discipline_a, null) catch |e| return fail(e);
    const db = slice(u8, req.discipline_b, null) catch |e| return fail(e);
    const a = j.counter.interface();
    var rows: std.ArrayList(engine.report.Finding) = .empty;
    defer rows.deinit(a);
    var skip = req.offset;
    for (j.result.rows) |row| {
        if (rows.items.len == req.count) break;
        if (req.kind != 0 and (req.kind == 1) != (row.kind == .hard)) continue;
        if (req.element != 0 and !(row.a.model_id == req.model and row.a.express_id == req.element) and !(row.b.model_id == req.model and row.b.express_id == req.element)) continue;
        if (storey.len != 0 and !std.mem.eql(u8, storey, row.a.storey) and !std.mem.eql(u8, storey, row.b.storey)) continue;
        if (da.len != 0 or db.len != 0) {
            const x = engine.report.discipline(row.a.ifc_class);
            const y = engine.report.discipline(row.b.ifc_class);
            if (!(std.mem.eql(u8, x, da) and std.mem.eql(u8, y, db)) and !(std.mem.eql(u8, y, da) and std.mem.eql(u8, x, db))) continue;
        }
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        rows.append(a, row) catch return fail(error.OutOfMemory);
    }
    return json(j, rows.items, out);
}
pub export fn slopifc_wasm_edit_clash_job_release(key: u32) i32 {
    const s = owner(key) orelse return fail(error.UnknownJob);
    s.release();
    return 0;
}
pub export fn slopifc_wasm_edit_clash_scene_close(key: u32) i32 {
    var link = &head;
    while (link.*) |s| {
        if (s.id == key) {
            link.* = s.next;
            s.close();
            return 0;
        }
        link = &s.next;
    }
    return fail(error.UnknownScene);
}
pub fn modelClosed() void {
    var it = head;
    while (it) |s| {
        it = s.next;
        for (s.models.items) |m| if (m.sealed != 0 or m.hold == .view or m.desc.version == 2) {
            _ = slopifc_wasm_edit_clash_scene_close(s.id);
            break;
        };
    }
}
pub export fn slopifc_wasm_edit_clash_reset() i32 {
    while (head) |s| _ = slopifc_wasm_edit_clash_scene_close(s.id);
    return 0;
}

const Attr = @import("../parser/record_store.zig").AttrIterator;
const lazy = @import("../parser/lazy_value.zig");
noinline fn attr(line: []const u8, index: u32) ?lazy.Value {
    var it = Attr.init(line);
    for (0..index) |_| _ = it.next() orelse return null;
    return lazy.scan(it.next() orelse return null);
}
fn metadata(handle: u32, borrow: ?*pin.Borrow, sem: ?*const abi.SemanticIndexDescriptor, model: u32, products: []t.Product, x: *engine.exclusions.Index, a: std.mem.Allocator, c: *t.Control) !void {
    @branchHint(.cold);
    var info: abi.ModelInfo = .{};
    if (host.slopifc_wasm_model_info(handle, &info) != 0) return error.ClosedModel;
    const Row = struct { cls: []const u8, line: []const u8 };
    var rows: std.AutoHashMapUnmanaged(u64, Row) = .{};
    const IdMap = std.HashMapUnmanaged(u64, u64, @import("../fast_hash.zig").U64Context, 80);
    var hosts: IdMap = .{};
    var fills: std.ArrayList([2]u64) = .empty;
    var parents: IdMap = .{};
    var spatial: IdMap = .{};
    var types_map: IdMap = .{};
    const row_ids = try a.alloc(u64, if (sem != null) info.slot_high_water else 0);
    @memset(row_ids, 0);
    for (0..if (borrow) |v| v.slotBound() else info.slot_high_water) |i| {
        try c.tick();
        var sp: Span = .{};
        const line = if (borrow) |v| v.record(v.rowAt(@intCast(i)) orelse continue) else blk: {
            if (host.slopifc_wasm_entity_line(handle, @intCast(i), &sp) != 0) continue;
            break :blk sp.bytes();
        };
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const open = std.mem.indexOfScalar(u8, line, '(') orelse continue;
        if (open <= eq or eq < 2) continue;
        const eid = std.fmt.parseInt(u64, std.mem.trim(u8, line[1..eq], " \t"), 10) catch continue;
        const cls = std.mem.trim(u8, line[eq + 1 .. open], " \t\r\n");
        if (sem != null) row_ids[i] = eid;
        try rows.put(a, eid, .{ .cls = cls, .line = line });
        const path = classIs(cls, "IFCRELCONNECTSPATHELEMENTS");
        const general = classIs(cls, "IFCRELCONNECTSELEMENTS");
        const voids = classIs(cls, "IFCRELVOIDSELEMENT");
        const fill = classIs(cls, "IFCRELFILLSELEMENT");
        const agg = classIs(cls, "IFCRELAGGREGATES");
        const contained = classIs(cls, "IFCRELCONTAINEDINSPATIALSTRUCTURE");
        const by_type = classIs(cls, "IFCRELDEFINESBYTYPE");
        const sem_spatial = sem != null and (sem.?.feature_flags & abi.semantic_feature_spatial) != 0;
        const sem_agg = sem != null and (sem.?.feature_flags & abi.semantic_feature_aggregate) != 0;
        const sem_type = sem != null and (sem.?.feature_flags & abi.semantic_feature_type) != 0;
        if ((sem_agg and agg) or (sem_spatial and contained) or (sem_type and by_type)) continue;
        if (!path and !general and !voids and !fill and !agg and !contained and !by_type) continue;
        const l = attr(line, if (path or general) 5 else 4) orelse continue;
        const r = attr(line, if (path or general) 6 else 5) orelse continue;
        if (agg or contained or by_type) {
            const list = if (agg) r else l;
            var refs = list.refs() catch continue;
            while (try refs.next()) |child| {
                try c.tick();
                if (agg) {
                    try parents.put(a, child, l.ref);
                } else if (contained) {
                    try spatial.put(a, child, r.ref);
                } else {
                    try types_map.put(a, child, r.ref);
                }
            }
            continue;
        }
        try x.add(a, model, l.ref, r.ref, if (path) 2 else if (general) 8 else 1);
        if (voids) try hosts.put(a, r.ref, l.ref);
        if (fill) try fills.append(a, .{ l.ref, r.ref });
    }
    if (sem) |desc| {
        const subjects = try slice(u32, desc.subject_entity_indices, null);
        const offsets = try slice(u32, desc.edge_offsets, null);
        const kinds = try slice(u8, desc.edge_kinds, null);
        const targets = try slice(u32, desc.target_entity_indices, null);
        for (subjects, 0..) |subject, i| {
            for (offsets[i]..offsets[i + 1]) |k| {
                try c.tick();
                switch (kinds[k]) {
                    3 => try types_map.put(a, row_ids[subject], row_ids[targets[k]]),
                    4 => try spatial.put(a, row_ids[subject], row_ids[targets[k]]),
                    5 => try parents.put(a, row_ids[subject], row_ids[targets[k]]),
                    else => {},
                }
            }
        }
    }
    // Group by opening once. Unrelated openings incur no pairwise work.
    std.sort.heap([2]u64, fills.items, {}, struct {
        fn less(_: void, l: [2]u64, r: [2]u64) bool {
            return l[0] < r[0];
        }
    }.less);
    var first: usize = 0;
    for (fills.items, 0..) |f, i| {
        if (hosts.get(f[0])) |h| try x.add(a, model, h, f[1], 1);
        if (fills.items[first][0] != f[0]) first = i;
        for (fills.items[first..i]) |g| {
            try c.tick();
            try x.add(a, model, g[1], f[1], 1);
        }
    }

    for (products) |*p| {
        try c.tick();
        const row = rows.get(p.id) orelse continue;
        p.guid = (attr(row.line, 0) orelse continue).payload;
        p.name = if (attr(row.line, 2)) |v| v.payload else "";
        p.ifc_class = row.cls;
        const provision_void = blk: {
            if (!classIs(row.cls, "IFCBUILDINGELEMENTPROXY")) break :blk false;
            const predef = attr(row.line, 8);
            const predef_text = if (predef) |v| std.mem.trim(u8, v.payload, ".") else "";
            if (std.ascii.eqlIgnoreCase(predef_text, "PROVISIONFORVOID")) break :blk true;
            if (predef_text.len == 0 or std.mem.eql(u8, predef_text, "$") or
                std.ascii.eqlIgnoreCase(predef_text, "USERDEFINED") or std.ascii.eqlIgnoreCase(predef_text, "NOTDEFINED"))
            {
                if (attr(row.line, 4)) |obj| {
                    const obj_text = try decoded(a, obj.payload);
                    if (std.ascii.eqlIgnoreCase(obj_text, "PROVISIONFORVOID")) break :blk true;
                }
            }
            if (types_map.get(p.id)) |type_id| if (rows.get(type_id)) |tr| {
                if (classIs(tr.cls, "IFCBUILDINGELEMENTPROXYTYPE")) {
                    const ty_predef = attr(tr.line, 9);
                    const ty_text = if (ty_predef) |v| std.mem.trim(u8, v.payload, ".") else "";
                    if (std.ascii.eqlIgnoreCase(ty_text, "PROVISIONFORVOID")) break :blk true;
                    if (ty_text.len == 0 or std.mem.eql(u8, ty_text, "$") or
                        std.ascii.eqlIgnoreCase(ty_text, "USERDEFINED") or std.ascii.eqlIgnoreCase(ty_text, "NOTDEFINED"))
                    {
                        if (attr(tr.line, 8)) |el| {
                            const el_text = try decoded(a, el.payload);
                            if (std.ascii.eqlIgnoreCase(el_text, "PROVISIONFORVOID")) break :blk true;
                        }
                    }
                }
            };
            break :blk false;
        };
        p.physical = !nonPhysical(row.cls) and !provision_void;
        var cur = p.id;
        var storey = spatial.get(cur);
        var steps: usize = 0;
        while (parents.get(cur)) |parent| {
            try c.tick();
            steps += 1;
            if (steps > parents.count()) return error.AggregateCycle;
            const r = rows.get(parent) orelse break;
            if (nonPhysical(r.cls)) break;
            cur = parent;
            storey = storey orelse spatial.get(cur);
        }
        if (storey) |st| {
            if (rows.get(st)) |r| {
                if (sem != null) {
                    var anchor: [4]f64 = undefined;
                    if (host.slopifc_wasm_product_anchor(handle, st, &anchor) == 0 and anchor[0] != 0) p.elevation_m = anchor[3] + p.origin[2];
                }
                p.storey_guid = if (attr(r.line, 0)) |v| v.payload else "";
                p.storey = if (attr(r.line, 2)) |v| v.payload else "";
            }
        }
        p.name = try decoded(a, p.name);
        p.storey = try decoded(a, p.storey);
        p.family = cur;
    }
}
noinline fn classIs(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
noinline fn nonPhysical(cls: []const u8) bool {
    for ([_][]const u8{ "IFCSPACE", "IFCOPENINGELEMENT", "IFCSITE", "IFCBUILDING", "IFCBUILDINGSTOREY", "IFCPROJECT", "IFCANNOTATION", "IFCVIRTUALELEMENT", "IFCVOIDINGFEATURE", "IFCGRID", "IFCEXTERNALSPATIALELEMENT" }) |name| if (classIs(name, cls)) return true;
    return false;
}

fn decoded(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return if (try @import("../parser/step_string.zig").decodeOwnedIfNeeded(a, text)) |owned| owned.text else text;
}

// A v3 upload carries a relocatable metadata packet in meta, and optionally a
// column-major map transform (metres to metres) in edges. No source pointers
// or borrowed strings may cross the boundary between session instances.
const Packet = extern struct { rows: u32, edges: u32, work: u64 };
const RowMeta = extern struct { id: u64, family: u64, fields: Meta };
const Edge = engine.exclusions.Edge;

pub export fn slopifc_wasm_edit_clash_pack(key: u32, view: u32, ids: u32, budget: u64, prior: u64, cancel_at: u64, out: *align(1) Span) i32 {
    if (badPtr(Span, out)) return fail(error.InvalidPointer);
    const s = scene(key) orelse return fail(error.UnknownScene);
    const source: []const u64 = if (ids == 0) &.{} else blk: {
        const block = s.block(ids) orelse return fail(error.UnknownBuffer);
        if (block.data.len % 8 != 0) return fail(error.InvalidColumn);
        break :blk std.mem.bytesAsSlice(u64, block.data);
    };
    if (prior > t.workBudget(budget)) return fail(error.WorkBudget);
    var control = t.Control{ .req = .{ .work_budget = budget, .cancel_at_work = cancel_at }, .work = prior, .poll = poll };
    out.* = pack(s, view, source, &control) catch |err| return fail(err);
    return 0;
}

fn pack(s: *Scene, view: u32, ids: []const u64, c: *t.Control) !Span {
    const alloc = s.counter.interface();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const prior = c.work;
    var x = engine.exclusions.Index{};
    const products = try a.alloc(t.Product, ids.len);
    for (ids, products) |eid, *p| p.* = .{ .id = eid, .model = 0, .set = 3, .geometry = 0, .matrix = undefined, .origin = @splat(0) };
    const hold: compare.Hold = if (view == 0) .none else try compare.bind(abi.model_handle, .{ .kind = compare.endpoint_view, .id = view });
    defer hold.release();
    if (hold == .none and !hasSealedSource()) return error.UnpreparedModel;
    var borrow = if (hold == .view) try pin.Borrow.begin(hold.view.snapshot) else null;
    defer if (borrow) |*v| v.end();
    var sem: u32 = 0;
    if (view == 0) {
        var ptr: u32 = 0;
        if (host.slopifc_wasm_render_descriptor(abi.model_handle, &ptr) == 0 and
            host.slopifc_wasm_semantic_index_descriptor(abi.model_handle, &sem) == 0)
        {
            const render: *const Render = @ptrFromInt(ptr);
            const origin = try col(f64, render.model_origin, null, 3);
            for (products) |*p| p.origin = origin[0..3].*;
        }
    }
    try metadata(abi.model_handle, if (borrow) |*v| v else null, if (sem == 0) null else @ptrFromInt(sem), 0, products, &x, a, c);

    const edge_start = @sizeOf(Packet) + ids.len * @sizeOf(RowMeta);
    var cursor = edge_start + x.pairs.count() * @sizeOf(Edge);
    var size = cursor;
    for (products) |p| {
        inline for (.{ "guid", "ifc_class", "name", "storey", "storey_guid" }) |field|
            size = try std.math.add(usize, size, @field(p, field).len);
    }
    const bytes = try alloc.alignedAlloc(u8, .@"8", size);
    errdefer alloc.free(bytes);
    @memset(bytes, 0);
    std.mem.bytesAsValue(Packet, bytes[0..@sizeOf(Packet)]).* = .{ .rows = ids.len, .edges = x.pairs.count(), .work = c.work - prior };
    const rows = std.mem.bytesAsSlice(RowMeta, bytes[@sizeOf(Packet)..edge_start]);
    for (products, rows) |p, *row| {
        row.* = .{ .id = p.id, .family = p.family, .fields = .{
            .physical = @intFromBool(p.physical),
            .has_elevation = @intFromBool(p.elevation_m != null),
            .elevation_m = p.elevation_m orelse 0,
        } };
        inline for (.{ "guid", "ifc_class", "name", "storey", "storey_guid" }) |field| {
            const text = @field(p, field);
            @field(row.fields, field) = .{ .ptr = cursor, .len = text.len };
            @memcpy(bytes[cursor..][0..text.len], text);
            cursor += text.len;
        }
    }
    var it = x.pairs.iterator();
    for (std.mem.bytesAsSlice(Edge, bytes[edge_start..][0 .. x.pairs.count() * @sizeOf(Edge)])) |*edge| {
        const e = it.next().?;
        edge.* = .{ .a = e.key_ptr.a, .b = e.key_ptr.b, .flags = e.value_ptr.* };
    }
    try s.blocks.append(alloc, .{ .data = bytes });
    return Span.of(bytes);
}

fn loadFederation(d: Model, b: []const u8, products: []t.Product, excluded: *engine.exclusions.Index, a: std.mem.Allocator, c: *t.Control) !void {
    const packet = try slice(u8, d.meta, b);
    if (packet.len < @sizeOf(Packet) or d.meta.ptr % 8 != 0) return error.InvalidMetadata;
    const header = std.mem.bytesAsValue(Packet, packet[0..@sizeOf(Packet)]).*;
    const rows = try slice(RowMeta, .{ .ptr = d.meta.ptr + @sizeOf(Packet), .len = header.rows }, packet);
    const edges = try slice(Edge, .{ .ptr = d.meta.ptr + @sizeOf(Packet) + rows.len * @sizeOf(RowMeta), .len = header.edges }, packet);
    var by_id: std.AutoHashMapUnmanaged(u64, *const RowMeta) = .{};
    for (rows) |*row| {
        try c.tick();
        try by_id.put(a, row.id, row);
    }
    for (edges) |edge| {
        try c.tick();
        try excluded.add(a, d.model, edge.a, edge.b, edge.flags);
    }
    var map: ?t.Transform = null;
    if (d.edges.len != 0) {
        const m = try col(f64, d.edges, b, 16);
        for (m) |v| if (!std.math.isFinite(v)) return error.InvalidMatrix;
        map = .{ .cols = .{ m[0..3].*, m[4..7].*, m[8..11].* }, .offset = m[12..15].* };
    }
    for (products) |*p| {
        try c.tick();
        const row = by_id.get(p.id) orelse return error.InvalidMetadata;
        p.family = row.family;
        p.physical = row.fields.physical != 0;
        if (row.fields.has_elevation != 0) {
            const z = row.fields.elevation_m;
            const elevation = if (map) |m| m.apply(.{ 0, 0, z })[2] else z;
            if (!std.math.isFinite(elevation)) return error.InvalidMetadata;
            p.elevation_m = elevation;
        }
        inline for (.{ "guid", "ifc_class", "name", "storey", "storey_guid" }) |field| {
            const sp = @field(row.fields, field);
            if (@as(u64, sp.ptr) + sp.len > packet.len) return error.InvalidMetadata;
            @field(p, field) = packet[sp.ptr..][0..sp.len];
        }
        if (map) |transform| {
            p.origin = transform.apply(p.origin);
            p.matrix.offset = transform.linear(p.matrix.offset);
            for (&p.matrix.cols) |*v| v.* = transform.linear(v.*);
            if (!finite(p.origin) or !finite(p.matrix.offset)) return error.InvalidMatrix;
            for (p.matrix.cols) |v| if (!finite(v)) return error.InvalidMatrix;
        }
    }
}
