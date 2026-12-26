//! Additive v1 builder ABI for swept solids, products and mapped items.
//! Columns are borrowed only for the call. By default each call commits one batch.
const std = @import("std");
const construct = @import("../edit/construct.zig");
const breps = @import("../edit/breps.zig");
const swept = @import("../edit/swept_solids.zig");
const products = @import("../edit/products.zig");
const mapped = @import("../edit/mapped_items.zig");
const memory = @import("../edit/memory.zig");
const editing = @import("edit_exports.zig");
const mesh = @import("mesh_exports.zig");
const mem = @import("memory.zig");
const models = @import("model.zig");
const types = @import("types.zig");
const Span = types.Span;
const Vec3 = construct.Vec3;
const timing_flag: u32 = 1;
/// Poll the host for cancellation between chunks.
const cancel_flag: u32 = 2;
const stable_ids_flag: u32 = 32;
/// The output span holds product IDs followed by local placement IDs.
const placement_ids_flag: u32 = 64;

/// Three spans of `[3]f64` rows. Both axis spans may be empty.
const Frames = extern struct {
    positions: Span,
    axes: Span,
    ref_directions: Span,
};

const SweptRequest = extern struct {
    version: u32,
    flags: u32,
    profile_kinds: Span,
    profile_parameters: Span,
    placements: Frames,
    kinds: Span,
    directions: Span,
    axis_origins: Span,
    depths_or_angles: Span,
    ids: Span,
    /// Polyline profiles: `[2]f64` ring points, u64 ring offsets (rings + 1)
    /// and u64 per-row ring offsets (rows + 1). All three may be `(0, 0)`
    /// when no row is a polyline; see `swept.Columns`.
    ring_points: Span,
    ring_offsets: Span,
    profile_ring_offsets: Span,
};

const ProductRequest = extern struct {
    version: u32,
    flags: u32,
    body_context: u64,
    owner_history: u64,
    kinds: Span,
    placements: Frames,
    containers: Span,
    items: Span,
    item_offsets: Span,
    names: Span,
    name_offsets: Span,
    name_present: Span,
    random_bytes: Span,
    ids: Span,
};

const MappedRequest = extern struct {
    version: u32,
    flags: u32,
    body_context: u64,
    items: Span,
    transforms: Frames,
    scales: Span,
    mirrored: Span,
    ids: Span,
};

const BrepRequest = extern struct {
    version: u32,
    flags: u32,
    encoding: u32,
    reserved: u32,
    item_kinds: Span,
    item_encodings: Span,
    surface_offsets: Span,
    curve_offsets: Span,
    vertex_offsets: Span,
    edge_offsets: Span,
    shell_offsets: Span,
    surface_kinds: Span,
    surface_real_offsets: Span,
    surface_reals: Span,
    surface_int_offsets: Span,
    surface_ints: Span,
    curve_kinds: Span,
    curve_real_offsets: Span,
    curve_reals: Span,
    curve_int_offsets: Span,
    curve_ints: Span,
    vertex_positions: Span,
    edge_vertices: Span,
    edge_curves: Span,
    edge_same_sense: Span,
    shell_closed: Span,
    shell_face_offsets: Span,
    face_surfaces: Span,
    face_same_sense: Span,
    face_loop_offsets: Span,
    loop_orientations: Span,
    loop_outer: Span,
    loop_edge_offsets: Span,
    loop_vertices: Span,
    use_edges: Span,
    use_orientations: Span,
    ids: Span,
};

pub const Metrics = extern struct {
    upper_bound: u64 = 0,
    body_bytes: u64 = 0,
    grow_calls: u64 = 0,
    committed_bytes: u64 = 0,
    committed_slack: u64 = 0,
    grow_ms: f64 = 0,
    checks_ms: f64 = 0,
    interning_ms: f64 = 0,
    formatting_ms: f64 = 0,
    assembly_ms: f64 = 0,
    bookkeeping_ms: f64 = 0,
    commit_ms: f64 = 0,
};

pub const Result = extern struct {
    first_id: u64,
    revision: u64,
    record_count: u32,
    reserved: u32 = 0,
    /// Representation map ID for mapped items; zero for other builders.
    map_id: u64 = 0,
    metrics: Metrics,
};

comptime {
    // The ring spans above carry the polyline profiles' columns.
    std.debug.assert(@backingInt(swept.ProfileKind.polyline) == 3);
    std.debug.assert(@sizeOf(@typeInfo(@FieldType(swept.Columns, "ring_points")).pointer.child) == 16);
    std.debug.assert(@sizeOf(SweptRequest) == 112);
    std.debug.assert(@sizeOf(ProductRequest) == 120);
    std.debug.assert(@sizeOf(MappedRequest) == 72);
    std.debug.assert(@sizeOf(BrepRequest) == 280);
    std.debug.assert(@sizeOf(Result) == 128);
}

const Builder = enum { swept_solids, products, mapped_items, analytic_breps, byog };

/// Byte ranges of the borrowed columns. The ID output must not alias them.
const Ranges = struct {
    items: [32][2]u64 = undefined,
    len: usize = 0,

    fn add(self: *Ranges, span: Span, size: usize) void {
        if (span.len == 0) return;
        self.items[self.len] = .{ span.ptr, @as(u64, span.ptr) + @as(u64, span.len) * size };
        self.len += 1;
    }

    fn frames(self: *Ranges, f: Frames) void {
        self.add(f.positions, @sizeOf(Vec3));
        self.add(f.axes, @sizeOf(Vec3));
        self.add(f.ref_directions, @sizeOf(Vec3));
    }

    fn overlaps(self: *const Ranges, start: u64, end: u64) bool {
        for (self.items[0..self.len]) |range| if (start < range[1] and range[0] < end) return true;
        return false;
    }
};

const Invalid = error{InvalidColumns};

fn required(comptime T: type, span: Span) Invalid![]const T {
    return mesh.input(T, span) orelse error.InvalidColumns;
}

fn optional(comptime T: type, span: Span) Invalid![]const T {
    if (span.len == 0) return &.{};
    return required(T, span);
}

/// Number of valid byte values for an enum or flag column. The bytes are
/// reinterpreted as `T`, so its tags must be exactly `0..n-1`.
fn byteLimit(comptime T: type) comptime_int {
    if (T == bool) return 2;
    const info = @typeInfo(T).@"enum";
    if (info.tag_type != u8 or info.mode != .exhaustive) @compileError("builder byte column needs an exhaustive u8 enum: " ++ @typeName(T));
    for (info.field_values, 0..) |value, i| if (value != i) @compileError("builder byte column tags must be 0..n-1: " ++ @typeName(T));
    return info.field_values.len;
}

/// Enum and flag columns arrive as bytes. Check every value before the
/// builder reads them as Zig enums or booleans.
fn bytesAs(comptime T: type, span: Span) Invalid![]const T {
    const limit = comptime byteLimit(T);
    const bytes = try optional(u8, span);
    for (bytes, 0..) |byte, i| if (byte >= limit) {
        bad_row = @intCast(i);
        return error.InvalidColumns;
    };
    return @ptrCast(bytes);
}

/// Row of the last out-of-range enum or flag byte, reported once by `invalid`.
var bad_row: ?u32 = null;

fn frames(f: Frames) Invalid!construct.FrameColumns {
    return .{
        .positions = try required(Vec3, f.positions),
        .axes = try optional(Vec3, f.axes),
        .ref_directions = try optional(Vec3, f.ref_directions),
    };
}

/// Request-level refusals: a misaligned, out-of-memory or aliased span, an
/// unknown flag, or an out-of-range enum or flag byte.
noinline fn invalid(builder: Builder, column: []const u8) i32 {
    const row = bad_row;
    bad_row = null;
    if (row) |index| return mem.fail(.invalid_argument, "edit: {s}; builder {s}; request_index {d}; column {s}", .{ @errorName(error.InvalidColumns), @tagName(builder), index, column });
    return mem.fail(.invalid_argument, "edit: {s}; builder {s}; column {s}", .{ @errorName(error.InvalidColumns), @tagName(builder), column });
}

/// Report the native reason with the builder's row, column and entity.
noinline fn failure(model: *models.Model, err: anyerror, builder: Builder) i32 {
    if (err == error.OutOfMemory) return editing.failure(err);
    const detail: construct.Failure = if (model.overlay) |overlay| overlay.last_builder_failure orelse .{} else .{};
    var entity_buffer: [32]u8 = undefined;
    const entity = if (detail.entity == 0) "" else std.fmt.bufPrint(&entity_buffer, "; entity #{d}", .{detail.entity}) catch "";
    const entity_type_prefix = if (detail.entity_type.len == 0) "" else "; entity_type ";
    const entity_type_text = detail.entity_type[0..@min(detail.entity_type.len, 64)];
    const detail_text = detail.detailText();
    const received_text = if (detail.detail_kind == .value) detail_text else "";
    const received_prefix = if (received_text.len == 0) "" else "; received_kind ";
    const message_text = if (detail.detail_kind == .message) detail_text else "";
    const message_prefix = if (message_text.len == 0) "" else "; detail ";
    var row_buffer: [32]u8 = undefined;
    const row = if (detail.row) |index| std.fmt.bufPrint(&row_buffer, "; request_index {d}", .{index}) catch "" else "";
    var entropy_buffer: [48]u8 = undefined;
    const entropy = if (detail.required_bytes == 0) "" else std.fmt.bufPrint(&entropy_buffer, "; need at least {d} random bytes", .{detail.required_bytes}) catch "";
    var ring_buffer: [24]u8 = undefined;
    const ring = if (detail.ring) |index| std.fmt.bufPrint(&ring_buffer, "; ring {d}", .{index}) catch "" else "";
    var table_buffer: [32]u8 = undefined;
    const table_row = if (builder == .analytic_breps)
        if (detail.table_row) |index| std.fmt.bufPrint(&table_buffer, "; table_row {d}", .{index}) catch "" else ""
    else
        "";
    return mem.fail(if (builder == .analytic_breps) brepStatus(err) else editing.failureStatus(err), "edit: {s}; builder {s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}", .{
        @errorName(err), @tagName(builder), row, if (detail.column.len == 0) "" else "; column ", detail.column, ring, entity, entity_type_prefix, entity_type_text, received_prefix, received_text, message_prefix, message_text, entropy, table_row,
    });
}

fn brepStatus(err: anyerror) types.Status {
    return switch (err) {
        error.BrepIndexOutOfRange, error.BrepEmptyChildren, error.BrepOpenSolid, error.BrepMultipleOuterBounds, error.BrepDisconnectedShell, error.BrepUnusedRow, error.BrepUnpairedEdge, error.BrepLoopDiscontinuous, error.BrepSharedShellEdge, error.BrepEdgeOrientation, error.BrepTooFewPolyLoopPoints, error.BrepMissingOuterBound, error.BrepRepeatedPolyLoopVertex, error.BrepRepeatedPolyLoopPoint, error.BrepCoincidentPolyLoopEndpoints => .invalid_topology,
        error.InvalidBrepGeometry => .invalid_brep_geometry,
        error.BrepEncodingUnavailable => .brep_encoding_unavailable,
        else => editing.failureStatus(err),
    };
}

/// Begin, stage, commit and fill the result. `stage` returns the map ID or 0.
fn run(handle: u32, model: *models.Model, flags: u32, ids: []u64, out: *align(1) Result, comptime builder: Builder, context: anytype) i32 {
    const before_grows = memory.growCalls();
    const before_grow_ms = memory.bulk_grow_ms;
    memory.bulk_clock = if (types.is_wasm and flags & timing_flag != 0) mesh.clock else null;
    defer memory.bulk_clock = null;
    const now = memory.bulk_clock;
    const is_composing = editing.composing(model);
    const can_retry = !is_composing or model.pendingIsEmpty();
    const id_mark: @import("../edit/overlay.zig").EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const bookkeeping = if (now) |read| read() else 0;
        const status = editing.beginBuilder(handle, model);
        if (status != types.ok) {
            if (builder == .analytic_breps) @memset(ids, 0);
            return status;
        }
        const setup_ms = if (now) |read| read() - bookkeeping else 0;
        var metrics: construct.Metrics = .{};
        if (flags & cancel_flag != 0) model.overlay.?.bulk_cancellation = mesh.hostCancellation();
        const staged = context.stage(model.overlay.?, model.editBase(), ids, &metrics, memory.bulk_clock);
        model.overlay.?.bulk_cancellation = null;
        const map_id = staged catch |err| {
            model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and can_retry and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| {
                    o.restoreIdCursor(id_mark);
                    if (is_composing) {
                        o.begin() catch return editing.failure(error.OutOfMemory);
                        o.composeBuilders();
                    }
                }
                continue;
            }
            if (builder == .analytic_breps) @memset(ids, 0);
            return failure(model, err, builder);
        };
        const commit = if (now) |read| read() else 0;
        const summary = editing.finishBuilder(model) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and can_retry and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| {
                    o.restoreIdCursor(id_mark);
                    if (is_composing) {
                        o.begin() catch return editing.failure(error.OutOfMemory);
                        o.composeBuilders();
                    }
                }
                continue;
            }
            if (builder == .analytic_breps) @memset(ids, 0);
            return editing.failure(err);
        };
        const range = summary.created_range.?;
        out.* = .{
            .first_id = range.first,
            .revision = summary.revision,
            .record_count = range.count,
            .map_id = map_id,
            .metrics = .{
                .upper_bound = metrics.upper_bound,
                .body_bytes = metrics.body_bytes,
                .grow_calls = memory.growCalls() - before_grows,
                .committed_bytes = @as(u64, mem.noteWasmPages()) * memory.page,
                .committed_slack = memory.committedSlack(),
                .grow_ms = memory.bulk_grow_ms - before_grow_ms,
                .checks_ms = metrics.checks_ms,
                .interning_ms = metrics.interning_ms,
                .formatting_ms = metrics.formatting_ms,
                .assembly_ms = metrics.assembly_ms,
                .bookkeeping_ms = metrics.bookkeeping_ms + setup_ms,
                .commit_ms = if (now) |read| read() - commit else 0,
            },
        };
        return types.ok;
    }
}

/// Resolve an editable model and check the request header.
fn editable(handle: u32, request: anytype, comptime builder: Builder) union(enum) { status: i32, model: *models.Model } {
    memory.last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return .{ .status = status },
        .model => |m| m,
    };
    (if (builder == .byog) mesh.requireEditable(model) else mesh.requireBuilder(model)) catch |err| return .{ .status = editing.failure(err) };
    if (request.version != 1) return .{ .status = mem.fail(.abi_version, "{s} input version {d}; supported 1", .{ @tagName(builder), request.version }) };
    const allowed = switch (builder) {
        .byog => @as(u32, 31),
        .products => timing_flag | cancel_flag | stable_ids_flag | placement_ids_flag,
        else => timing_flag | cancel_flag,
    };
    if (request.flags & ~allowed != 0) return .{ .status = invalid(builder, "flags") };
    return .{ .model = model };
}

/// One writable ID per row, disjoint from every input column and the result.
/// Call it after every input column validates, so a bad input span is
/// reported against its own column rather than `ids`.
fn outputIds(ranges: *const Ranges, span: Span, out: *align(1) const Result) ?[]u64 {
    const ids = mesh.input(u64, span) orelse return null;
    const start = @as(u64, span.ptr);
    const end = start + @as(u64, span.len) * @sizeOf(u64);
    const out_start = @as(u64, mem.offsetOf(out));
    if (ranges.overlaps(start, end) or (out_start < end and start < out_start + @sizeOf(Result))) return null;
    return ids;
}

pub export fn slopifc_wasm_edit_swept_solids(handle: u32, request: *align(1) const SweptRequest, out: *align(1) Result) i32 {
    if (mem.misaligned(SweptRequest, request) or mem.misaligned(Result, out)) return invalid(.swept_solids, "request");
    const r = request.*;
    const model = switch (editable(handle, r, .swept_solids)) {
        .status => |status| return status,
        .model => |m| m,
    };
    const columns: swept.Columns = .{
        .profile_kinds = bytesAs(swept.ProfileKind, r.profile_kinds) catch return invalid(.swept_solids, "profileKinds"),
        .profile_parameters = required([4]f64, r.profile_parameters) catch return invalid(.swept_solids, "profileParameters"),
        .placements = frames(r.placements) catch return invalid(.swept_solids, "placements"),
        .kinds = bytesAs(swept.SweepKind, r.kinds) catch return invalid(.swept_solids, "kinds"),
        .directions = required(Vec3, r.directions) catch return invalid(.swept_solids, "directions"),
        .axis_origins = optional(Vec3, r.axis_origins) catch return invalid(.swept_solids, "axisOrigins"),
        .depths_or_angles = required(f64, r.depths_or_angles) catch return invalid(.swept_solids, "depthsOrAngles"),
        // Offsets are checked against their columns before any row is read.
        .ring_points = optional([2]f64, r.ring_points) catch return invalid(.swept_solids, "ringPoints"),
        .ring_offsets = optional(u64, r.ring_offsets) catch return invalid(.swept_solids, "ringOffsets"),
        .profile_ring_offsets = optional(u64, r.profile_ring_offsets) catch return invalid(.swept_solids, "profileRingOffsets"),
    };
    var ranges: Ranges = .{};
    for ([_]struct { Span, usize }{
        .{ r.profile_kinds, 1 },        .{ r.profile_parameters, 32 }, .{ r.kinds, 1 },        .{ r.directions, 24 },
        .{ r.axis_origins, 24 },        .{ r.depths_or_angles, 8 },    .{ r.ring_points, 16 }, .{ r.ring_offsets, 8 },
        .{ r.profile_ring_offsets, 8 },
    }) |column| ranges.add(column[0], column[1]);
    ranges.frames(r.placements);
    const ids = outputIds(&ranges, r.ids, out) orelse return invalid(.swept_solids, "ids");
    return run(handle, model, r.flags, ids, out, .swept_solids, struct {
        columns: swept.Columns,
        fn stage(self: @This(), o: anytype, base: anytype, out_ids: []u64, metrics: *construct.Metrics, clock: construct.Clock) !u64 {
            try swept.addSweptSolids(o, base, self.columns, out_ids, metrics, clock);
            return 0;
        }
    }{ .columns = columns });
}

pub export fn slopifc_wasm_edit_products(handle: u32, request: *align(1) const ProductRequest, out: *align(1) Result) i32 {
    return productBatch(handle, request, null, out);
}

pub export fn slopifc_wasm_edit_products_v2(handle: u32, request: *align(1) const ProductRequest, ptr: u32, len: u32, out: *align(1) Result) i32 {
    return productBatch(handle, request, .{ .ptr = ptr, .len = len }, out);
}

fn productBatch(handle: u32, request: *align(1) const ProductRequest, attributes: ?Span, out: *align(1) Result) i32 {
    if (mem.misaligned(ProductRequest, request) or mem.misaligned(Result, out)) return invalid(.products, "request");
    const r = request.*;
    const model = switch (editable(handle, r, .products)) {
        .status => |status| return status,
        .model => |m| m,
    };
    var columns: products.Columns = .{
        .attributes = if (attributes) |span| required(u8, span) catch return invalid(.products, "attributes") else null,
        .stable_ids = r.flags & stable_ids_flag != 0,
        .kinds = bytesAs(products.Kind, r.kinds) catch return invalid(.products, "kinds"),
        .placements = frames(r.placements) catch return invalid(.products, "placements"),
        .containers = required(u64, r.containers) catch return invalid(.products, "containers"),
        .body_context = r.body_context,
        .owner_history = r.owner_history,
        .items = optional(u64, r.items) catch return invalid(.products, "items"),
        .item_offsets = required(u64, r.item_offsets) catch return invalid(.products, "itemOffsets"),
        .names = optional(u8, r.names) catch return invalid(.products, "names"),
        .name_offsets = optional(u64, r.name_offsets) catch return invalid(.products, "names"),
        .name_present = bytesAs(bool, r.name_present) catch return invalid(.products, "names"),
        .random_bytes = optional(u8, r.random_bytes) catch return invalid(.products, "randomBytes"),
    };
    var ranges: Ranges = .{};
    for ([_]struct { Span, usize }{
        .{ r.kinds, 1 }, .{ r.containers, 8 },   .{ r.items, 8 },        .{ r.item_offsets, 8 },
        .{ r.names, 1 }, .{ r.name_offsets, 8 }, .{ r.name_present, 1 }, .{ r.random_bytes, 1 },
    }) |column| ranges.add(column[0], column[1]);
    ranges.frames(r.placements);
    if (attributes) |span| ranges.add(span, 1);
    const ids = outputIds(&ranges, r.ids, out) orelse return invalid(.products, "ids");
    const count = columns.kinds.len;
    if (r.flags & placement_ids_flag != 0) {
        if (ids.len % 2 != 0 or ids.len / 2 != count) return invalid(.products, "ids");
        columns.placement_ids = ids[count..];
    } else if (ids.len != count) return invalid(.products, "ids");
    return run(handle, model, r.flags, ids[0..count], out, .products, struct {
        columns: products.Columns,
        fn stage(self: @This(), o: anytype, base: anytype, out_ids: []u64, metrics: *construct.Metrics, clock: construct.Clock) !u64 {
            try products.addProducts(o, base, self.columns, out_ids, metrics, clock);
            return 0;
        }
    }{ .columns = columns });
}

pub export fn slopifc_wasm_edit_mapped_items(handle: u32, request: *align(1) const MappedRequest, out: *align(1) Result) i32 {
    if (mem.misaligned(MappedRequest, request) or mem.misaligned(Result, out)) return invalid(.mapped_items, "request");
    const r = request.*;
    const model = switch (editable(handle, r, .mapped_items)) {
        .status => |status| return status,
        .model => |m| m,
    };
    const columns: mapped.Columns = .{
        .body_context = r.body_context,
        .items = optional(u64, r.items) catch return invalid(.mapped_items, "items"),
        .transforms = frames(r.transforms) catch return invalid(.mapped_items, "transforms"),
        .scales = optional(f64, r.scales) catch return invalid(.mapped_items, "scales"),
        .mirrored = bytesAs(bool, r.mirrored) catch return invalid(.mapped_items, "mirrored"),
    };
    var ranges: Ranges = .{};
    for ([_]struct { Span, usize }{ .{ r.items, 8 }, .{ r.scales, 8 }, .{ r.mirrored, 1 } }) |column| ranges.add(column[0], column[1]);
    ranges.frames(r.transforms);
    const ids = outputIds(&ranges, r.ids, out) orelse return invalid(.mapped_items, "ids");
    return run(handle, model, r.flags, ids, out, .mapped_items, struct {
        columns: mapped.Columns,
        fn stage(self: @This(), o: anytype, base: anytype, out_ids: []u64, metrics: *construct.Metrics, clock: construct.Clock) !u64 {
            return mapped.addMappedItems(o, base, self.columns, out_ids, metrics, clock);
        }
    }{ .columns = columns });
}

pub export fn slopifc_wasm_edit_analytic_breps(handle: u32, request: *align(1) const BrepRequest, out: *align(1) Result) i32 {
    const builder = .analytic_breps;
    if (mem.misaligned(BrepRequest, request) or mem.misaligned(Result, out)) return invalid(builder, "request");
    const r = request.*;
    const model = switch (editable(handle, r, builder)) {
        .status => |status| return status,
        .model => |m| m,
    };
    if (r.reserved != 0) return invalid(builder, "reserved");
    var columns: breps.Columns = .{ .encoding = r.encoding };
    var ranges: Ranges = .{};
    inline for (comptime std.meta.fieldNames(@TypeOf(breps.names))) |field| {
        const T = @typeInfo(@FieldType(breps.Columns, field)).pointer.child;
        const span = @field(r, field);
        @field(columns, field) = optional(T, span) catch return invalid(builder, @field(breps.names, field));
        ranges.add(span, @sizeOf(T));
    }
    if (columns.item_kinds.len == 0) return invalid(builder, "itemKinds");
    const start = @as(u64, mem.offsetOf(out));
    if (ranges.overlaps(start, start + @sizeOf(Result))) return invalid(builder, "result");
    const ids = outputIds(&ranges, r.ids, out) orelse return invalid(builder, "ids");
    return run(handle, model, r.flags, ids, out, builder, struct {
        columns: breps.Columns,
        fn stage(self: @This(), o: anytype, base: anytype, out_ids: []u64, metrics: *construct.Metrics, clock: construct.Clock) !u64 {
            try breps.addBreps(o, base, self.columns, out_ids, metrics, clock);
            return 0;
        }
    }{ .columns = columns });
}

const ByogRequest = extern struct {
    version: u32,
    flags: u32,
    mode: u32,
    reserved: u32,
    col_positions: Span,
    col_indices: Span,
    col_offsets: Span,
    col_closed: Span,
    col_materials: Span,
    col_rgba: Span,
    col_flags: Span,
    col_names: Span,
    col_name_offsets: Span,
    col_parts: Span,
    col_groups: Span,
    col_nodes: Span,
    col_positions_xyz: Span,
    col_axes: Span,
    col_refs: Span,
    col_scales: Span,
    col_mirrored: Span,
    col_wire: Span,
    ids: Span,
    maps: Span,
};

pub export fn slopifc_wasm_edit_byog(handle: u32, request: *align(1) const ByogRequest, out: *align(1) Result) i32 {
    if (mem.misaligned(ByogRequest, request) or mem.misaligned(Result, out)) return invalid(.byog, "request");
    const r = request.*;
    const model = switch (editable(handle, r, .byog)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (r.reserved != 0 or r.mode > 1) return invalid(.byog, "mode");
    var ranges: Ranges = .{};
    ranges.add(.{ .ptr = mem.offsetOf(request), .len = 1 }, @sizeOf(ByogRequest));
    const byog = @import("../edit/bim_request.zig").byog;
    const positions: @FieldType(@FieldType(byog.Asset, "mesh"), "positions") = if (r.flags & 4 != 0)
        .{ .f32 = required(f32, r.col_positions) catch return invalid(.byog, "positions") }
    else
        .{ .f64 = required(f64, r.col_positions) catch return invalid(.byog, "positions") };
    ranges.add(r.col_positions, if (r.flags & 4 != 0) 4 else 8);
    const indices = optional(u32, r.col_indices) catch return invalid(.byog, "indices");
    ranges.add(r.col_indices, @sizeOf(u32));
    const offsets = optional(u32, r.col_offsets) catch return invalid(.byog, "offsets");
    ranges.add(r.col_offsets, @sizeOf(u32));
    const closed = optional(u8, r.col_closed) catch return invalid(.byog, "closed");
    ranges.add(r.col_closed, @sizeOf(u8));
    const materials = optional(i32, r.col_materials) catch return invalid(.byog, "materials");
    ranges.add(r.col_materials, @sizeOf(i32));
    const rgba = optional([4]f64, r.col_rgba) catch return invalid(.byog, "rgba");
    ranges.add(r.col_rgba, @sizeOf([4]f64));
    const flags = optional(u8, r.col_flags) catch return invalid(.byog, "flags");
    ranges.add(r.col_flags, @sizeOf(u8));
    const names = optional(u8, r.col_names) catch return invalid(.byog, "names");
    ranges.add(r.col_names, @sizeOf(u8));
    const name_offsets = optional(u64, r.col_name_offsets) catch return invalid(.byog, "name_offsets");
    ranges.add(r.col_name_offsets, @sizeOf(u64));
    const parts = optional(u32, r.col_parts) catch return invalid(.byog, "parts");
    ranges.add(r.col_parts, @sizeOf(u32));
    const groups = optional(u64, r.col_groups) catch return invalid(.byog, "groups");
    ranges.add(r.col_groups, @sizeOf(u64));
    const nodes = optional(u32, r.col_nodes) catch return invalid(.byog, "nodes");
    ranges.add(r.col_nodes, @sizeOf(u32));
    const positions_xyz = optional(Vec3, r.col_positions_xyz) catch return invalid(.byog, "positions_xyz");
    ranges.add(r.col_positions_xyz, @sizeOf(Vec3));
    const axes = optional(Vec3, r.col_axes) catch return invalid(.byog, "axes");
    ranges.add(r.col_axes, @sizeOf(Vec3));
    const refs = optional(Vec3, r.col_refs) catch return invalid(.byog, "refs");
    ranges.add(r.col_refs, @sizeOf(Vec3));
    const scales = optional(Vec3, r.col_scales) catch return invalid(.byog, "scales");
    ranges.add(r.col_scales, @sizeOf(Vec3));
    const mirrored = optional(u8, r.col_mirrored) catch return invalid(.byog, "mirrored");
    ranges.add(r.col_mirrored, @sizeOf(u8));
    const wire = optional(u8, r.col_wire) catch return invalid(.byog, "wire");
    ranges.add(r.col_wire, @sizeOf(u8));

    for (mirrored) |v| if (v > 1) return invalid(.byog, "mirrored");
    if (ranges.overlaps(mem.offsetOf(out), @as(u64, mem.offsetOf(out)) + @sizeOf(Result))) return invalid(.byog, "out");
    const ids = outputIds(&ranges, r.ids, out) orelse return invalid(.byog, "ids");
    ranges.add(r.ids, 8);
    const maps = outputIds(&ranges, r.maps, out) orelse return invalid(.byog, "maps");
    const id_mark: @import("../edit/overlay.zig").EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        const begin = editing.slopifc_wasm_edit_begin(handle);
        if (begin != types.ok) return begin;
        var arena = std.heap.ArenaAllocator.init(mem.abi_allocator);
        defer arena.deinit();
        if (r.flags & 2 != 0) model.overlay.?.bulk_cancellation = mesh.hostCancellation();
        defer model.overlay.?.bulk_cancellation = null;
        byog.stage(&.{ .a = arena.allocator(), .o = model.overlay, .base = model.editBase() }, .{ .mesh = .{ .positions = positions, .indices = indices, .offsets = offsets, .closed = closed }, .materials = materials, .rgba = rgba, .flags = flags, .names = names, .name_offsets = name_offsets, .parts = parts, .groups = groups, .nodes = nodes, .frames = .{ .positions = positions_xyz, .axes = axes, .ref_directions = refs }, .scales = scales, .mirrored = @ptrCast(mirrored) }, wire, r.mode, r.flags, ids, maps) catch |err| {
            model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            @memset(ids, 0);
            @memset(maps, 0);
            return editing.typedFailure(model, err);
        };
        var revision: u64 = 0;
        const status = editing.slopifc_wasm_edit_commit(handle, &revision);
        if (status != types.ok) {
            if (status == @backingInt(types.Status.out_of_memory) and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            @memset(ids, 0);
            @memset(maps, 0);
            return status;
        }
        out.* = .{ .first_id = 0, .revision = revision, .record_count = 0, .metrics = .{} };
        return types.ok;
    }
}
