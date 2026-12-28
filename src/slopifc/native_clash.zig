//! Native BVH clash detection over prepared geometry or a federation of readers. The optional file
//! adds element metadata (GlobalId, class, name, storey) and the relationship
//! exclusions the WASM scene derives (voids, fills, connections, assemblies).
const std = @import("std");
const c = @import("c_abi.zig");
const geometry = @import("native_geometry.zig");
const geom_abi = @import("geometry_abi.zig");
const GeometryReport = @import("geometry_report.zig").Owned;
const engine = @import("clash/clash.zig");
const Counter = @import("edit/compare/counter.zig").Counter;
const File = @import("native_file.zig").NativeFile;
const IfcFile = @import("parser/parser.zig").IfcFile;
const Instance = @import("parser/entity_instance.zig").EntityInstance;
const Argument = @import("parser/entity_instance.zig").Argument;
const Text = c.Text;
const t = engine.types;
const a = std.heap.c_allocator;
const Cancellation = std.atomic.Value(u32);

/// Mirrored in include/slopifc_native.h as SlopIfcClashOptions.
pub const Options = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Options),
    /// 1 hard, 2 clearance, 16 fail when max_findings is reached, 32 check containment.
    flags: u32 = 33,
    /// 1 hosted (voids/fills), 2 path-connected, 4 same assembly, 8 connected, 16 non-physical.
    exclusion_flags: u32 = 0x17,
    hard_tolerance_m: f64 = 0.001,
    clearance_m: f64 = 0,
    /// 0 is the engine default (50,000,000 steps).
    work_budget: u64 = 0,
    /// 0 is unlimited.
    memory_limit_bytes: u64 = 0,
    max_findings: u32 = 10_000,
    /// Bit 0: set_a is given; bit 1: set_b is given. An absent side is every element.
    set_flags: u32 = 0,
    set_a: ?[*]const u64 = null,
    set_a_count: u64 = 0,
    set_b: ?[*]const u64 = null,
    set_b_count: u64 = 0,
};
comptime {
    std.debug.assert(@sizeOf(Options) == 88 and @offsetOf(Options, "set_a") == 56);
}

pub const Report = struct { json: [:0]u8 };

const Error = error{ InvalidArgument, InvalidGeometry, Cancelled, WorkBudget, FindingsLimit, MemoryLimit, OutOfMemory, AggregateCycle };

fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
}

threadlocal var active_token: ?*const Cancellation = null;
fn poll() bool {
    const token = active_token orelse return false;
    return token.load(.acquire) != 0;
}

fn span(comptime T: type, s: geometry.Span) Error![]const T {
    if (s.len == 0) return &.{};
    const ptr = s.ptr orelse return error.InvalidGeometry;
    if (@intFromPtr(ptr) % @alignOf(T) != 0) return error.InvalidGeometry;
    return @as([*]const T, @ptrCast(@alignCast(ptr)))[0 .. std.math.cast(usize, s.len) orelse return error.InvalidGeometry];
}
fn column(comptime T: type, s: geometry.Span, n: usize) Error![]const T {
    const values = try span(T, s);
    if (values.len != n) return error.InvalidGeometry;
    return values;
}
fn finite(v: t.V) bool {
    return @reduce(.And, @abs(v) < @as(t.V, @splat(t.inf)));
}
fn ids(ptr: ?[*]const u64, count: u64) Error![]const u64 {
    if (count == 0) return &.{};
    return (ptr orelse return error.InvalidArgument)[0 .. std.math.cast(usize, count) orelse return error.InvalidArgument];
}

const IdSet = std.AutoHashMapUnmanaged(u64, void);
fn idSet(al: std.mem.Allocator, values: []const u64) !IdSet {
    var set: IdSet = .{};
    try set.ensureTotalCapacity(al, std.math.cast(u32, values.len) orelse return error.InvalidArgument);
    for (values) |id| set.putAssumeCapacity(id, {});
    return set;
}

fn load(result: *const geometry.Result, pass: engine.representations.Pass, o: Options, al: std.mem.Allocator, meshes: *std.ArrayList(t.Mesh), products: *std.ArrayList(t.Product), control: *t.Control) !void {
    const r = &result.render;
    const translations = result.render_storage.clash_translations;
    const base = meshes.items.len;
    const ng = r.geometry_count;
    const stride = r.vertex_stride;
    if (stride != 3 and stride != 6) return error.InvalidGeometry;
    const vertex_chunks = try span(geometry.Span, r.vertex_chunks);
    const index_chunks = try span(geometry.Span, r.index_chunks);
    const vci = try column(u32, r.geometry_vertex_chunk_indices, ng);
    const ici = try column(u32, r.geometry_index_chunk_indices, ng);
    const starts = try column(u32, r.geometry_index_offsets, ng);
    const counts = try column(u32, r.geometry_index_counts, ng);
    const vstarts = try column(u32, r.geometry_vertex_offsets, ng);
    const vcounts = try column(u32, r.geometry_vertex_counts, ng);
    for (0..ng) |i| {
        try control.tick();
        if (vci[i] >= vertex_chunks.len or ici[i] >= index_chunks.len) return error.InvalidGeometry;
        const vertices = try span(f32, vertex_chunks[vci[i]]);
        const indices = try span(u32, index_chunks[ici[i]]);
        const end = @as(u64, vstarts[i]) + vcounts[i];
        if (@as(u64, starts[i]) + counts[i] > indices.len or counts[i] % 3 != 0 or end * stride > vertices.len) return error.InvalidGeometry;
        const idx = indices[starts[i]..][0..counts[i]];
        var box = t.Box{};
        for (idx) |v| {
            try control.tick();
            if (v < vstarts[i] or v >= end) return error.InvalidGeometry;
            const xyz = vertices[@as(usize, v) * stride ..][0..3];
            const p: t.V = .{ xyz[0], xyz[1], xyz[2] };
            if (!finite(p)) return error.InvalidGeometry;
            box = box.join(t.Box.point(p));
        }
        try meshes.append(al, .{ .vertices = vertices, .indices = idx, .stride = stride, .bounds = box });
    }
    const ni = r.instance_count;
    const ne = r.entity_count;
    const gi = try column(u32, r.instance_geometry_indices, ni);
    const ei = try column(u32, r.instance_entity_indices, ni);
    const matrices = try column(f32, r.instance_matrices, try std.math.mul(usize, ni, 16));
    if (translations.len != 0 and translations.len != 3 * @as(usize, ni)) return error.InvalidGeometry;
    const flags = try column(u8, r.instance_flags, ni);
    try engine.joinFacePartitions(al, meshes.items[base..], gi, flags, ei, matrices, control);
    const express = try column(u64, r.entity_express_ids, ne);
    const origin_column = try column(f64, r.model_origin, 3);
    const origin: t.V = origin_column[0..3].*;
    if (!finite(origin)) return error.InvalidGeometry;

    const has_a = o.set_flags & 1 != 0;
    const has_b = o.set_flags & 2 != 0;
    const set_a = try idSet(al, try ids(o.set_a, o.set_a_count));
    const set_b = try idSet(al, try ids(o.set_b, o.set_b_count));
    for (0..ni) |i| {
        try control.tick();
        if (gi[i] >= ng or ei[i] >= ne) return error.InvalidGeometry;
        if (meshes.items[base + gi[i]].indices.len == 0) continue;
        const id = express[ei[i]];
        const set = @as(u32, @intFromBool(!has_a or set_a.contains(id))) | (@as(u32, @intFromBool(!has_b or set_b.contains(id))) << 1);
        if (set == 0) continue;
        const m = matrices[i * 16 ..];
        var matrix: t.Transform = undefined;
        for (0..4) |k| {
            const p: t.V = if (k == 3 and translations.len != 0)
                translations[3 * i ..][0..3].*
            else
                .{ m[k * 4], m[k * 4 + 1], m[k * 4 + 2] };
            if (!finite(p)) return error.InvalidGeometry;
            if (k == 3) matrix.offset = p else matrix.cols[k] = p;
        }
        const local = t.Product{ .id = id, .model = 0, .set = set, .origin = origin, .geometry = gi[i], .matrix = matrix };
        try products.append(al, try pass.instance(local, base) orelse continue);
    }
}

fn classIs(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, y);
}
fn nonPhysical(cls: []const u8) bool {
    for ([_][]const u8{ "IFCSPACE", "IFCOPENINGELEMENT", "IFCSITE", "IFCBUILDING", "IFCBUILDINGSTOREY", "IFCPROJECT", "IFCANNOTATION", "IFCVIRTUALELEMENT", "IFCVOIDINGFEATURE", "IFCGRID", "IFCEXTERNALSPATIALELEMENT" }) |name| if (classIs(name, cls)) return true;
    return false;
}
fn enumMatches(value: ?[]const u8, name: []const u8) bool {
    const raw = value orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, raw, "."), name);
}
fn allowsCustomProvisionType(predef: ?[]const u8) bool {
    const raw = predef orelse return true;
    const trimmed = std.mem.trim(u8, raw, ".");
    return trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "USERDEFINED") or std.ascii.eqlIgnoreCase(trimmed, "NOTDEFINED");
}
fn isProvisionForVoid(f: *const IfcFile, inst: Instance, types_map: *const std.AutoHashMapUnmanaged(u64, u64)) bool {
    if (!classIs(inst.type_name, "IFCBUILDINGELEMENTPROXY")) return false;
    const predef = inst.enumAt(8);
    if (enumMatches(predef, "PROVISIONFORVOID")) return true;
    if (allowsCustomProvisionType(predef)) {
        if (inst.stringAt(4)) |obj_type| if (std.ascii.eqlIgnoreCase(obj_type, "PROVISIONFORVOID")) return true;
    }
    if (types_map.get(inst.id)) |type_id| if (f.byId(type_id)) |ty| {
        if (classIs(ty.type_name, "IFCBUILDINGELEMENTPROXYTYPE")) {
            const ty_predef = ty.enumAt(9);
            if (enumMatches(ty_predef, "PROVISIONFORVOID")) return true;
            if (allowsCustomProvisionType(ty_predef)) {
                if (ty.stringAt(8)) |el_type| if (std.ascii.eqlIgnoreCase(el_type, "PROVISIONFORVOID")) return true;
            }
        }
    };
    return false;
}
fn refs(inst: Instance, index: usize) []const Argument {
    const value = inst.valueAt(index) orelse return &.{};
    return switch (value) {
        .list => |items| items,
        .ref_ => inst.args[index .. index + 1],
        else => &.{},
    };
}

/// The relationship pass of `wasm/clash_exports.zig` over the parsed entities.
fn metadata(model: u32, f: *const IfcFile, al: std.mem.Allocator, products: []t.Product, x: *engine.exclusions.Index, control: *t.Control) !void {
    const IdMap = std.AutoHashMapUnmanaged(u64, u64);
    var hosts: IdMap = .{};
    var parents: IdMap = .{};
    var spatial: IdMap = .{};
    var types_map: IdMap = .{};
    var fills: std.ArrayList([2]u64) = .empty;
    for (0..f.instanceCount()) |row| {
        try control.tick();
        const inst = f.instanceAt(row);
        const cls = inst.type_name;
        const path = classIs(cls, "IFCRELCONNECTSPATHELEMENTS");
        const general = classIs(cls, "IFCRELCONNECTSELEMENTS");
        const voids = classIs(cls, "IFCRELVOIDSELEMENT");
        const fill = classIs(cls, "IFCRELFILLSELEMENT");
        const agg = classIs(cls, "IFCRELAGGREGATES");
        const contained = classIs(cls, "IFCRELCONTAINEDINSPATIALSTRUCTURE");
        const by_type = classIs(cls, "IFCRELDEFINESBYTYPE");
        if (!path and !general and !voids and !fill and !agg and !contained and !by_type) continue;
        const left: usize = if (path or general) 5 else 4;
        if (agg) {
            const parent = inst.refIdAt(4) orelse continue;
            for (refs(inst, 5)) |child| if (child.value.asRef()) |id| try parents.put(al, id, parent);
            continue;
        }
        if (contained) {
            const structure = inst.refIdAt(5) orelse continue;
            for (refs(inst, 4)) |child| if (child.value.asRef()) |id| try spatial.put(al, id, structure);
            continue;
        }
        if (by_type) {
            const relating = inst.refIdAt(5) orelse continue;
            for (refs(inst, 4)) |child| if (child.value.asRef()) |id| try types_map.put(al, id, relating);
            continue;
        }
        const l = inst.refIdAt(left) orelse continue;
        const r = inst.refIdAt(left + 1) orelse continue;
        try x.add(al, model, l, r, if (path) 2 else if (general) 8 else 1);
        if (voids) try hosts.put(al, r, l);
        if (fill) try fills.append(al, .{ l, r });
    }
    // A filling clashes with neither its opening's host nor another filling of that opening.
    std.sort.heap([2]u64, fills.items, {}, struct {
        fn less(_: void, l: [2]u64, r: [2]u64) bool {
            return l[0] < r[0];
        }
    }.less);
    var first: usize = 0;
    for (fills.items, 0..) |item, i| {
        if (hosts.get(item[0])) |host| try x.add(al, model, host, item[1], 1);
        if (fills.items[first][0] != item[0]) first = i;
        for (fills.items[first..i]) |other| {
            try control.tick();
            try x.add(al, model, other[1], item[1], 1);
        }
    }
    for (products) |*p| {
        try control.tick();
        const inst = f.byId(p.id) orelse continue;
        p.ifc_class = inst.type_name;
        p.physical = !nonPhysical(inst.type_name) and !isProvisionForVoid(f, inst, &types_map);
        p.guid = inst.stringAt(0) orelse "";
        // EntityInstance.stringAt already returns decoded UTF-8.
        p.name = inst.stringAt(2) orelse "";
        var current = p.id;
        var storey = spatial.get(current);
        var steps: usize = 0;
        while (parents.get(current)) |parent| {
            try control.tick();
            steps += 1;
            if (steps > parents.count()) return error.AggregateCycle;
            const owner = f.byId(parent) orelse break;
            if (nonPhysical(owner.type_name)) break;
            current = parent;
            storey = storey orelse spatial.get(current);
        }
        p.family = current;
        if (storey) |id| if (f.byId(id)) |s| {
            p.storey_guid = s.stringAt(0) orelse "";
            p.storey = s.stringAt(2) orelse "";
        };
    }
}

fn validateOptions(o: Options) Error!void {
    if (o.abi_version != 1 or o.descriptor_size != @sizeOf(Options)) return error.InvalidArgument;
    if (o.flags & 3 == 0 or o.flags & ~@as(u32, 51) != 0 or o.exclusion_flags & ~@as(u32, 31) != 0 or o.set_flags > 3) return error.InvalidArgument;
    if (!std.math.isFinite(o.clearance_m) or !std.math.isFinite(o.hard_tolerance_m) or o.clearance_m < 0 or o.hard_tolerance_m < 0) return error.InvalidArgument;
}

const Source = struct {
    file: ?*File,
    first: *const geometry.Result,
    second: ?*const geometry.Result = null,
    validated: bool = true,
};

fn detectPrepared(sources: []const Source, align_maps: bool, plan: engine.representations.Plan, o: Options, token: ?*const Cancellation) anyerror![:0]u8 {
    var counter: Counter = .{ .child = a, .limit = o.memory_limit_bytes };
    return runScene(sources, align_maps, plan, o, token, &counter) catch |err| {
        if (err == error.OutOfMemory and counter.refused) return error.MemoryLimit;
        return err;
    };
}

fn runScene(sources: []const Source, align_maps: bool, plan: engine.representations.Plan, o: Options, token: ?*const Cancellation, counter: *Counter) ![:0]u8 {
    var arena = std.heap.ArenaAllocator.init(counter.interface());
    defer arena.deinit();
    const al = arena.allocator();
    const request = t.Request{
        .flags = plan.flags(o.flags) | (if (o.set_flags != 0) @as(u32, 4) else 0),
        .exclusion_flags = o.exclusion_flags,
        .hard_tolerance_m = o.hard_tolerance_m,
        .clearance_m = o.clearance_m,
        .work_budget = o.work_budget,
        .memory_limit_bytes = o.memory_limit_bytes,
        .max_findings = o.max_findings,
    };
    const previous = active_token;
    active_token = token;
    defer active_token = previous;
    var control = t.Control{ .req = request, .poll = if (token != null) poll else null };

    var meshes: std.ArrayList(t.Mesh) = .empty;
    var products: std.ArrayList(t.Product) = .empty;
    var excluded = engine.exclusions.Index{};
    var alignment = @import("native_clash_alignment.zig").Alignment{};
    for (sources, 0..) |source, index| {
        const start = products.items.len;
        try load(source.first, plan.first(), o, al, &meshes, &products, &control);
        if (source.second) |other| try load(other, plan.second().?, o, al, &meshes, &products, &control);
        const batch = products.items[start..];
        const model: u32 = @intCast(index);
        for (batch) |*product| product.model = model;
        if (source.file) |file| {
            const parsed = try c.geometryOf(file, source.validated);
            if (align_maps) try alignment.apply(al, counter.interface(), file, parsed, batch, &control);
            try metadata(model, parsed, al, batch, &excluded, &control);
        }
    }
    if (o.exclusion_flags & 16 != 0) {
        var write: usize = 0;
        for (products.items) |p| if (p.physical) {
            products.items[write] = p;
            write += 1;
        };
        products.items.len = write;
    }
    const result = if (products.items.len < 2)
        engine.Result{ .rows = &.{}, .partial = false, .work = control.work }
    else
        try engine.run(al, counter.interface(), .{ .meshes = meshes.items, .products = products.items, .excluded = excluded }, &control);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"version\":1,\"partial\":{},\"work\":{d},\"peak_bytes\":{d},\"count\":{d},\"excluded_pairs\":{d},\"findings\":", .{ result.partial, result.work, counter.peak, result.rows.len, result.excluded_pairs }) catch return error.OutOfMemory;
    engine.report.write(w, result.rows) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    return out.toOwnedSliceSentinel(0) catch error.OutOfMemory;
}

/// Hard and clearance clashes between the instances of one prepared geometry.
/// The file is optional; when given it must be the one the geometry was
/// prepared from. The report owns its JSON independently of both.
pub export fn slopifc_native_clash_detect(file: ?*File, prepared: ?*const geometry.Result, options: ?*const Options, token: ?*Cancellation, out: ?*?*Report) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = null;
    const r = prepared orelse return fail(1, "null geometry");
    const opts = if (options) |value| value.* else Options{};
    validateOptions(opts) catch return fail(1, "InvalidArgument");
    return finish(&.{.{ .file = file, .first = r, .validated = false }}, false, .{ .a = .{}, .b = .{} }, opts, token, o);
}

// These preparations never escape to a renderer. Unrebased f32 render
// validation can discard distant products before their f64 translations
// reach the detector. load keeps the origin and run restores world points.
fn useClashFrame(request: *geom_abi.Decoded) void {
    request.flags |= @import("geom/prepared_geometry.zig").prepare_flag_coordinate_to_origin;
    request.execution.clash_translations = true;
}

/// Prepare both sides from the same open file. This also works for immutable
/// projections of an edited revision. Neither geometry escapes this call.
/// Null geometry_b shares A, otherwise each descriptor has its own filters.
pub export fn slopifc_native_clash_detect_selected(
    file: ?*File,
    geometry_a: ?*const geom_abi.Options,
    geometry_b: ?*const geom_abi.Options,
    options: ?*const Options,
    token: ?*Cancellation,
    out: ?*?*Report,
    report_a: ?*?*GeometryReport,
    report_b: ?*?*GeometryReport,
    opening_fallbacks: ?*u64,
) u32 {
    if (out) |output| output.* = null;
    if (report_a) |output| output.* = null;
    if (report_b) |output| output.* = null;
    if (opening_fallbacks) |output| output.* = 0;
    const output = out orelse return fail(1, "null output");
    const source = file orelse return fail(1, "null source");
    const opts = if (options) |value| value.* else Options{};
    validateOptions(opts) catch return fail(1, "InvalidArgument");
    var left = geom_abi.decode(geometry_a) catch return fail(1, "Invalid geometry A options");
    useClashFrame(&left);
    var right = if (geometry_b) |value| geom_abi.decode(value) catch return fail(1, "Invalid geometry B options") else left;
    if ((report_a != null and report_a == report_b) or (left.mode != null and report_a == null) or
        (geometry_b != null and right.mode != null and report_b == null)) return fail(1, "Invalid geometry report outputs");
    const plan = engine.representations.Plan{ .a = left.representation, .b = right.representation, .separate = geometry_b != null };
    var first: ?*geometry.Result = null;
    var second: ?*geometry.Result = null;
    defer geom_abi.slopifc_geometry_close(first);
    defer geom_abi.slopifc_geometry_close(second);
    const status_a = geom_abi.prepareDecoded(source, left, token, &first, report_a);
    if (status_a != 0) return status_a;
    if (geometry_b != null) {
        useClashFrame(&right);
        const status_b = geom_abi.prepareDecoded(source, right, token, &second, report_b);
        if (status_b != 0) return status_b;
    }
    if (opening_fallbacks) |count| count.* = geom_abi.slopifc_geometry_opening_fallbacks(first) + geom_abi.slopifc_geometry_opening_fallbacks(second);
    return finish(&.{.{ .file = source, .first = first.?, .second = second }}, false, plan, opts, token, output);
}

pub const Reader = extern struct {
    file: ?*File,
    options: ?*const geom_abi.Options,
};

/// Each reader owns one model ID (its index). Geometry is borrowed by the
/// scene until the report has been serialized, including on early exits.
pub export fn slopifc_native_clash_detect_readers(
    readers: ?[*]const Reader,
    count: u32,
    flags: u32,
    options: ?*const Options,
    token: ?*Cancellation,
    out: ?*?*Report,
    reports: ?[*]?*GeometryReport,
    opening_fallbacks: ?*u64,
) u32 {
    if (opening_fallbacks) |value| value.* = 0;
    const output = out orelse return fail(1, "null output");
    output.* = null;
    if (reports) |items| @memset(items[0..count], null);
    if (count == 0 or readers == null or flags & ~@as(u32, 3) != 0) return fail(1, "Invalid reader list or flags");
    var opts = if (options) |value| value.* else Options{};
    validateOptions(opts) catch return fail(1, "InvalidArgument");
    if (flags & 2 != 0) opts.flags |= 64;
    const sources = a.alloc(Source, count) catch return fail(5, "allocation failed");
    defer a.free(sources);
    var initialized: usize = 0;
    defer {
        for (sources[0..initialized]) |source| geom_abi.slopifc_geometry_close(@constCast(source.first));
    }
    for (readers.?[0..count], 0..) |reader, i| {
        const file = reader.file orelse return fail(1, "null reader");
        var request = geom_abi.decode(reader.options) catch return fail(1, "Invalid geometry options");
        if (request.mode != null and reports == null) return fail(1, "Missing geometry report outputs");
        useClashFrame(&request);
        var prepared: ?*geometry.Result = null;
        const status = geom_abi.prepareDecoded(file, request, token, &prepared, if (reports) |items| &items[i] else null);
        if (status != 0) return status;
        sources[i] = .{ .file = file, .first = prepared.? };
        initialized += 1;
        if (opening_fallbacks) |value| value.* += geom_abi.slopifc_geometry_opening_fallbacks(prepared);
    }
    return finish(sources, flags & 1 == 0, .{ .a = .{}, .b = .{} }, opts, token, output);
}

fn finish(sources: []const Source, align_maps: bool, plan: engine.representations.Plan, opts: Options, token: ?*Cancellation, o: *?*Report) u32 {
    const json = detectPrepared(sources, align_maps, plan, opts, token) catch |err| {
        switch (err) {
            error.IncompatibleGeoreferencing => return fail(1, "Incompatible or incomplete georeferencing. Use local alignment only for a shared engineering frame."),
            error.UnreadableRecord => return 3,
            error.InvalidArgument, error.InvalidGeometry => return fail(1, @errorName(err)),
            error.OutOfMemory => return fail(5, @errorName(err)),
            error.Cancelled => return fail(7, @errorName(err)),
            error.WorkBudget => c.setLastError("WorkBudget exceeded: increase WorkBudget (work_budget={d})", .{t.workBudget(opts.work_budget)}),
            error.FindingsLimit => c.setLastError("FindingsLimit exceeded: increase MaxClashes (max_findings, {d})", .{opts.max_findings}),
            error.MemoryLimit => c.setLastError("MemoryLimit exceeded: increase MemoryLimitBytes (memory_limit_bytes, {d} bytes)", .{opts.memory_limit_bytes}),
            else => return fail(8, @errorName(err)),
        }
        return 10;
    };
    const report = a.create(Report) catch {
        a.free(json);
        return fail(5, "allocation failed");
    };
    report.* = .{ .json = json };
    o.* = report;
    c.setLastError("", .{});
    return 0;
}

pub export fn slopifc_native_clash_report_json(report: ?*const Report, out: ?*Text) u32 {
    const o = out orelse return fail(1, "null output");
    o.* = .{};
    const r = report orelse return fail(1, "null report");
    o.* = .{ .ptr = r.json.ptr, .len = r.json.len };
    return 0;
}

pub export fn slopifc_native_clash_report_close(report: ?*Report) void {
    const r = report orelse return;
    a.free(r.json);
    a.destroy(r);
}

test "native clash finds overlapping walls, honours sets and clearance" {
    const native = @import("native_abi.zig");
    const geometry_abi = @import("geometry_abi.zig");
    const src =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));#2=IFCDIRECTION((1.,0.,0.));#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);#5=IFCLOCALPLACEMENT($,#4);
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.0,0.2);#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,3.0);
        \\#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
        \\#20=IFCWALL('0000000000000000000020',$,'A',$,$,#5,#13,$,$);
        \\#22=IFCCARTESIANPOINT((1.,0.1,0.));#23=IFCAXIS2PLACEMENT3D(#22,#1,#2);#24=IFCLOCALPLACEMENT($,#23);
        \\#21=IFCWALL('0000000000000000000021',$,'B',$,$,#24,#13,$,$);
        \\#30=IFCCARTESIANPOINT((0.,1.,0.));#31=IFCAXIS2PLACEMENT3D(#30,#1,#2);#32=IFCLOCALPLACEMENT($,#31);
        \\#33=IFCWALL('0000000000000000000033',$,'C',$,$,#32,#13,$,$);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var file: ?*File = null;
    try std.testing.expectEqual(@as(u32, 0), native.slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer native.slopifc_native_close(file);
    var prepared: ?*geometry.Result = null;
    try std.testing.expectEqual(@as(u32, 0), geometry_abi.slopifc_native_geometry_prepare(file, &.{ .flags = 0x08 | 0x20 | 0x80 }, null, &prepared, null));
    defer geometry_abi.slopifc_geometry_close(prepared);

    var report: ?*Report = null;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_clash_detect(file, prepared, null, null, &report));
    var json: Text = undefined;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_clash_report_json(report, &json));
    const all = json.ptr.?[0..json.len];
    try std.testing.expect(std.mem.indexOf(u8, all, "\"count\":1,") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"kind\":\"hard\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"guid\":\"0000000000000000000020\"") != null);
    slopifc_native_clash_report_close(report);

    // Set A = {33} has nothing within reach without clearance.
    const only: [1]u64 = .{33};
    var options = Options{ .set_flags = 1, .set_a = &only, .set_a_count = 1 };
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_clash_detect(null, prepared, &options, null, &report));
    _ = slopifc_native_clash_report_json(report, &json);
    try std.testing.expect(std.mem.indexOf(u8, json.ptr.?[0..json.len], "\"count\":0,") != null);
    slopifc_native_clash_report_close(report);

    // A 1 m clearance finds the 0.8 m and 0.7 m gaps to both walls.
    options.flags = 3;
    options.clearance_m = 1;
    try std.testing.expectEqual(@as(u32, 0), slopifc_native_clash_detect(null, prepared, &options, null, &report));
    _ = slopifc_native_clash_report_json(report, &json);
    try std.testing.expect(std.mem.indexOf(u8, json.ptr.?[0..json.len], "\"count\":2,") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.ptr.?[0..json.len], "\"kind\":\"clearance\"") != null);
    slopifc_native_clash_report_close(report);

    var cancelled = Cancellation.init(1);
    try std.testing.expectEqual(@as(u32, 7), slopifc_native_clash_detect(null, prepared, null, &cancelled, &report));
    try std.testing.expect(report == null);
    options.flags = 0;
    try std.testing.expectEqual(@as(u32, 1), slopifc_native_clash_detect(null, prepared, &options, null, &report));
}

test "clash translations charge only source-backed preparations and preserve render matrices" {
    const prep = @import("geom/prepared_geometry.zig");
    const flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin;
    const alloc = std.testing.allocator;
    var file = try @import("parser/parser.zig").parseBytes(alloc, @embedFile("testing/clash-placement.ifc.txt"), "placement.ifc");
    defer file.deinit();
    var plain = try geometry.prepare(alloc, &file, flags, .{});
    defer plain.render_storage.deinit(alloc);
    var precise = try geometry.prepare(alloc, &file, flags, .{ .execution = .{ .clash_translations = true } });
    defer precise.render_storage.deinit(alloc);

    try std.testing.expectEqual(0, plain.render_storage.clash_translations.len);
    try std.testing.expectEqual(9, precise.render_storage.clash_translations.len);
    try std.testing.expectEqualSlices(f32, plain.render_storage.instance_matrices, precise.render_storage.instance_matrices);
    const bytes = 9 * @sizeOf(f64);
    try std.testing.expectEqual(plain.render_data_bytes + bytes, precise.render_data_bytes);
    try std.testing.expectEqual(plain.render_capacity_bytes + bytes, precise.render_capacity_bytes);
}

test "selected native preparation uses only the chosen mapped root and counts no absent products (#267)" {
    const prep = @import("geom/prepared_geometry.zig");
    const flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin | prep.prepare_flag_include_bounds;
    const alloc = std.testing.allocator;
    var file = try @import("parser/parser.zig").parseBytes(alloc, @embedFile("testing/representation-contexts.ifc.txt"), "contexts.ifc");
    defer file.deinit();
    const Case = struct { selector: engine.representations.Selector, x: ?f64 };
    for ([_]Case{
        .{ .selector = .{ .identifier = "Stage 14" }, .x = 6 },
        .{ .selector = .{ .identifier = "Closed" }, .x = 0 },
        .{ .selector = .{ .identifier = "Body", .target_scale = 0.05 }, .x = 2 },
        .{ .selector = .{ .context_id = 22 }, .x = 4 },
        .{ .selector = .{ .identifier = "Stage 15" }, .x = null },
        .{ .selector = .{ .identifier = "Body", .target_scale = 0.02 }, .x = null },
        .{ .selector = .{ .identifier = "Body", .context_id = 23 }, .x = null },
    }) |case| {
        var strict: @import("geom/diagnostics.zig").Report = .{ .mode = .strict };
        var result = try geometry.prepare(alloc, &file, flags, .{ .representation = case.selector, .report = &strict, .execution = .{ .workers = 2 } });
        defer result.render_storage.deinit(alloc);
        const n: u32 = @intFromBool(case.x != null);
        try std.testing.expectEqual(n, strict.counts.attempted_products);
        try std.testing.expectEqual(n, result.render.instance_count);
        try std.testing.expectEqual(0, result.render.products_left_out);
        if (case.x) |x| {
            try std.testing.expectEqualSlices(u64, &.{51}, result.render_storage.entity_express_ids);
            const b = result.render_storage.model_bounds;
            try std.testing.expectApproxEqAbs(x, result.render_storage.model_origin[0] + (b[0] + b[3]) * 0.5, 1e-6);
        }
    }
    try std.testing.expectError(error.InvalidOptions, geometry.prepare(alloc, &file, flags, .{ .representation = .{ .target_scale = 0 } }));
}

fn testOptions(flags: u32, selection: engine.representations.Selector) geom_abi.OptionsV2 {
    var result = geom_abi.OptionsV2{ .base = .{ .flags = flags }, .selector_flags = 0 };
    if (!selection.isDefault()) {
        result.base.abi_version = 2;
        result.base.descriptor_size = @sizeOf(geom_abi.OptionsV2);
    }
    if (selection.identifier) |name| {
        result.selector_flags |= 1;
        result.identifier = name.ptr;
        result.identifier_len = name.len;
    }
    if (selection.context_id) |id| {
        result.selector_flags |= 2;
        result.context_id = id;
    }
    if (selection.target_scale) |scale| {
        result.selector_flags |= 4;
        result.target_scale = scale;
    }
    return result;
}

fn testSelected(file: *File, flags: u32, selection_a: engine.representations.Selector, selection_b: engine.representations.Selector, o: Options) !*Report {
    const left = testOptions(flags, selection_a);
    const right = testOptions(flags, selection_b);
    var report: ?*Report = null;
    try std.testing.expectEqual(0, slopifc_native_clash_detect_selected(file, &left.base, if (selection_a.eql(selection_b)) null else &right.base, &o, null, &report, null, null, null));
    return report.?;
}

test "real prepared Clearance versus Body reports the issue's 400 mm and leaves model unchanged (#267)" {
    const native = @import("native_abi.zig");
    const src = @embedFile("testing/clearance.ifc.txt");
    var file: ?*File = null;
    try std.testing.expectEqual(@as(u32, 0), native.slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer native.slopifc_native_close(file);
    const prep = @import("geom/prepared_geometry.zig");
    const flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin;
    const area = engine.representations.Selector{ .identifier = "Clearance" };
    const body = engine.representations.Selector{ .identifier = "Body" };
    const cupboard = [_]u64{18};
    const bin = [_]u64{27};
    const Case = struct { left: engine.representations.Selector = .{}, right: engine.representations.Selector = .{}, options: Options = .{}, hit: bool = false };
    for ([_]Case{
        .{},
        .{ .left = area, .hit = true },
        .{ .right = area, .hit = true },
        .{ .left = area, .right = body, .options = .{ .set_flags = 1, .set_a = &cupboard, .set_a_count = 1 }, .hit = true },
        .{ .left = area, .right = body, .options = .{ .set_flags = 1, .set_a = &bin, .set_a_count = 1 } },
        .{ .left = area, .right = body, .options = .{ .set_flags = 2 } },
        .{ .left = area, .right = area },
        .{ .left = .{ .identifier = "Missing" } },
        .{},
    }) |case| {
        const finding = try testSelected(file.?, flags, case.left, case.right, case.options);
        defer slopifc_native_clash_report_close(finding);
        const json = finding.json;
        try std.testing.expect(std.mem.indexOf(u8, json, if (case.hit) "\"count\":1," else "\"count\":0,") != null);
        if (case.hit) {
            try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"Cupboard\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"Bin\"") != null);
            const field = "\"penetration_depth_m\":";
            const value = json[(std.mem.indexOf(u8, json, field) orelse return error.MissingDepth) + field.len ..];
            const distance = try std.fmt.parseFloat(f64, value[0..std.mem.indexOfScalar(u8, value, ',').?]);
            try std.testing.expectApproxEqAbs(@as(f64, 0.4), distance, 1e-6);
        }
    }
}

test "stage against one Body scale respects shared maps, separate origins and self exclusion (#267)" {
    const native = @import("native_abi.zig");
    const src = @embedFile("testing/representation-contexts.ifc.txt");
    var file: ?*File = null;
    try std.testing.expectEqual(@as(u32, 0), native.slopifc_native_open_bytes(src.ptr, src.len, &file));
    defer native.slopifc_native_close(file);
    const prep = @import("geom/prepared_geometry.zig");
    const flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin;
    const Case = struct { name: []const u8, scale: f64, hit: bool };
    for ([_]Case{
        .{ .name = "Stage 14", .scale = 1, .hit = true },
        .{ .name = "Stage 14", .scale = 0.05, .hit = false },
        .{ .name = "Closed", .scale = 1, .hit = false },
    }) |case| {
        const finding = try testSelected(file.?, flags, .{ .identifier = case.name }, .{ .identifier = "Body", .target_scale = case.scale }, .{ .exclusion_flags = 0 });
        defer slopifc_native_clash_report_close(finding);
        const json = finding.json;
        try std.testing.expect(std.mem.indexOf(u8, json, if (case.hit) "\"count\":1," else "\"count\":0,") != null);
    }
}

test "unusable explicit root never borrows a working Body with or without diagnostics (#267)" {
    const mapping = @import("geom/mapping.zig");
    const diagnostics = @import("geom/diagnostics.zig");
    const src = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
        "#4=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#3));",
        "#5=IFCSHAPEREPRESENTATION($,'Clearance','SweptSolid',(#999));",
        "#6=IFCPRODUCTDEFINITIONSHAPE($,$,(#4,#5));",
        "#7=IFCWALL('w',$,$,$,$,$,#6,$,$);",
    });
    const alloc = std.testing.allocator;
    var file = try @import("parser/parser.zig").parseBytes(alloc, src, "unusable.ifc");
    defer file.deinit();
    const product = file.byId(7).?;
    const selector: engine.representations.Selector = .{ .identifier = "Clearance" };
    const plain = try mapping.resolveStyledProductItemsSelected(&file, alloc, product, false, null, selector);
    defer if (plain) |items| alloc.free(items);
    var report: diagnostics.Report = .{ .capture_details = false };
    var observer = diagnostics.Product{ .report = &report, .id = 7 };
    const observed = try mapping.resolveProductItemsReportedSelected(&file, alloc, product, &observer, false, null, selector);
    defer if (observed) |items| alloc.free(items);
    try std.testing.expect(plain == null and observed == null);
    try std.testing.expect(observer.issues.has(.missing_reference));
    try std.testing.expect(!observer.issues.has(.representation_fallback));
}

test "parallel preparation keeps the selected shared map at its own scale (#267)" {
    const prep = @import("geom/prepared_geometry.zig");
    const flags = prep.prepare_flag_scope_building | prep.prepare_flag_coordinate_to_origin | prep.prepare_flag_include_bounds;
    const alloc = std.testing.allocator;
    const fixture = @embedFile("testing/representation-contexts.ifc.txt");
    var source: std.Io.Writer.Allocating = .init(alloc);
    defer source.deinit();
    try source.writer.writeAll(fixture[0..std.mem.lastIndexOf(u8, fixture, "ENDSEC;").?]);
    for (100..124) |id| try source.writer.print("#{d}=IFCBEAM('beam{d}',$,$,$,$,#7,#50,$,$);\n", .{ id, id });
    try source.writer.writeAll("ENDSEC;END-ISO-10303-21;");
    var file = try @import("parser/parser.zig").parseBytes(alloc, source.written(), "parallel.ifc");
    defer file.deinit();
    for ([_]u32{ 1, 2 }) |workers| {
        var result = try geometry.prepare(alloc, &file, flags, .{ .representation = .{ .identifier = "Body", .target_scale = 0.05 }, .execution = .{ .workers = workers, .instancing = true } });
        defer result.render_storage.deinit(alloc);
        try std.testing.expectEqual(25, result.render.instance_count);
        try std.testing.expectEqual(1, result.render.geometry_count);
        const b = result.render_storage.model_bounds;
        try std.testing.expectApproxEqAbs(@as(f64, 2), result.render_storage.model_origin[0] + (b[0] + b[3]) * 0.5, 1e-6);
    }
}

test "native clash federation keeps duplicate IDs distinct and filters before the findings limit" {
    const native = @import("native_abi.zig");
    const bytes = @embedFile("testing/clash-placement.ifc.txt");
    var file: ?*File = null;
    try std.testing.expectEqual(0, native.slopifc_native_open_bytes(bytes.ptr, bytes.len, &file));
    defer native.slopifc_native_close(file);
    const options = testOptions(0x08 | 0x20 | 0x80, .{});
    const reader = Reader{ .file = file, .options = &options.base };
    const readers = [_]Reader{ reader, reader };
    // Three coincident pairs (including #27 at 20000.001 m) and both
    // directions of the 1.1 mm overlap. Render rebasing was not requested.
    const limits = Options{ .flags = 49, .max_findings = 5 };
    var report: ?*Report = null;
    try std.testing.expectEqual(1, slopifc_native_clash_detect_readers(null, 0, 0, null, null, &report, null, null));
    try std.testing.expectEqual(0, slopifc_native_clash_detect_readers(&readers, 2, 2, &limits, null, &report, null, null));
    defer slopifc_native_clash_report_close(report);
    const json = report.?.json;
    try std.testing.expectEqual(5, std.mem.count(u8, json, "\"model_id\":0"));
    try std.testing.expectEqual(5, std.mem.count(u8, json, "\"model_id\":1"));
    var failed: ?*Report = null;
    try std.testing.expectEqual(10, slopifc_native_clash_detect_readers(&readers, 2, 0, &limits, null, &failed, null, null));
    try std.testing.expect(failed == null);
}
