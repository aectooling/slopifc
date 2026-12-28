//! Additive authoring exports over the ordinary model and edit transaction.
const std = @import("std");
const authoring = @import("../edit/authoring.zig");
const header = @import("../edit/header.zig");
const properties = @import("../edit/properties.zig");
const values = @import("../edit/value.zig");
const models = @import("model.zig");
const session = @import("session_exports.zig");
const editing = @import("edit_exports.zig");
const mem = @import("memory.zig");
const types = @import("types.zig");
const Schema = @import("../schema/metadata.zig").Schema;
comptime {
    _ = @import("edit_tables.zig");
}
const safe = @import("../edit/safe_delete.zig");
const swept = @import("../edit/swept_solids.zig");
const meshes = @import("../edit/meshes.zig");
const products = @import("../edit/products.zig");
const Vec3 = @import("../edit/construct.zig").Vec3;

pub export fn slopifc_wasm_edit_create_model(schema_id: u32, timestamp_ptr: [*]const u8, timestamp_len: u32, out_handle: *align(1) u32) i32 {
    if (mem.misaligned(u32, out_handle)) return mem.fail(.invalid_argument, "out_handle is not 4-byte aligned", .{});
    out_handle.* = 0;
    const schema: Schema = switch (schema_id) {
        0 => .ifc4,
        1 => .ifc2x3,
        2 => .ifc4x3_add2,
        else => return mem.fail(.invalid_argument, "edit: UnsupportedSchema", .{}),
    };
    if (models.active != null) return mem.fail(.invalid_state, "this instance already owns a model", .{});
    const timestamp = mem.borrowed(timestamp_ptr, timestamp_len) orelse return editing.failure(error.InvalidHeaderStamp);
    var buffer: [authoring.empty_source_capacity]u8 = undefined;
    const source = authoring.emptySource(schema, timestamp, &buffer) catch |err| return editing.failure(err);
    const owned = mem.abi_allocator.dupe(u8, source) catch return mem.outOfMemory();
    return session.slopifc_wasm_open(owned.ptr, @intCast(owned.len), out_handle);
}

fn fields(input: values.Value, count: usize) ![]const values.Value {
    if (input != .list or input.list.len != count) return error.MalformedValue;
    return input.list;
}
fn string(input: values.Value) ![]const u8 {
    return if (input == .string) input.string else error.MalformedValue;
}
fn ref(input: values.Value) !u64 {
    return if (input == .ref) input.ref else error.MalformedValue;
}
fn integer(input: values.Value) !i64 {
    return if (input == .integer) input.integer else error.MalformedValue;
}
fn headerList(a: std.mem.Allocator, input: values.Value) ![]const []const u8 {
    if (input != .list or input.list.len > 4096) return error.MalformedValue;
    const items = try a.alloc([]const u8, input.list.len);
    for (input.list, items) |value, *item| item.* = try string(value);
    return items;
}

fn stamp(a: std.mem.Allocator, input: values.Value) !header.Stamp {
    if (input != .list) return error.MalformedValue;
    const args = input.list;
    if (args.len != 3 and args.len != 6 and args.len != 7) return error.MalformedValue;
    const extended = args.len >= 6;
    return .{
        .timestamp = try string(args[0]),
        .authors = try headerList(a, args[1]),
        .originating_system = try string(args[2]),
        .description = if (extended and args[3] != .omitted) try headerList(a, args[3]) else null,
        .organizations = if (extended and args[4] != .omitted) try headerList(a, args[4]) else null,
        .preprocessor_version = if (extended and args[5] != .omitted) try string(args[5]) else null,
        .name = if (args.len == 7 and args[6] != .omitted) try string(args[6]) else null,
    };
}
fn owner(input: values.Value) !authoring.Owner {
    const args = try fields(input, 6);
    return .{
        .person = try string(args[0]),
        .organization = try string(args[1]),
        .application = try string(args[2]),
        .application_identifier = try string(args[3]),
        .application_version = try string(args[4]),
        .timestamp = try integer(args[5]),
    };
}
fn spatial(input: values.Value) !authoring.Spatial {
    const args = try fields(input, 3);
    return .{ .site = try string(args[0]), .building = try string(args[1]), .storey = try string(args[2]) };
}
fn options(a: std.mem.Allocator, args: []const values.Value) !authoring.Options {
    return .{
        .project_name = try string(args[0]),
        .length_prefix = if (args[1] == .omitted) null else try string(args[1]),
        .spatial = if (args[2] == .omitted) null else try spatial(args[2]),
        .owner = if (args[3] == .omitted) null else try owner(args[3]),
        .header_stamp = if (args[4] == .omitted) null else try stamp(a, args[4]),
    };
}

const Operation = enum { bootstrap, storeys, stamp, owner_history };
fn run(handle: u32, version: u32, ptr: [*]const u8, len: u32, comptime operation: Operation, output: anytype) i32 {
    @import("../edit/memory.zig").last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |model| model,
    };
    if (version != 1) return mem.fail(.abi_version, "edit value format version {d}; supported 1", .{version});
    if (len == 0 or !mem.validSlice(u8, ptr, len)) return mem.fail(.invalid_argument, "invalid edit value input span", .{});
    var input = values.decode(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decode(mem.abi_allocator, ptr[0..len]) catch |retry_err| return editing.failure(retry_err);
        }
        return editing.failure(err);
    };
    defer input.deinit();
    const is_composing = operation == .storeys and editing.composing(model);
    const can_retry = !is_composing or model.pendingIsEmpty();
    const id_mark: @import("../edit/overlay.zig").EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        var scratch: std.heap.ArenaAllocator = .init(mem.abi_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const status = if (operation == .storeys) editing.beginBuilder(handle, model) else editing.slopifc_wasm_edit_begin(handle);
        if (status != types.ok) return status;
        const result = stage(model, a, input.value, operation) catch |err| {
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
            if (err == error.InsufficientEntropy) {
                if (operation == .bootstrap) return editing.insufficientEntropy(authoring.requiredRandomBytes(input.value.list[2] != .omitted), .{});
                if (operation == .storeys) return editing.insufficientEntropy(authoring.storeyRandomBytes(input.value.list[2].list.len), .{});
            }
            if (operation == .storeys and err == error.InvalidContainerPlacement) {
                const detail = model.overlay.?.last_builder_failure.?;
                return mem.fail(.invalid_argument, "edit: InvalidContainerPlacement; builder storeys; column building; entity #{d}", .{detail.entity});
            }
            return if (operation == .owner_history) editing.propertyFailure(model, err, .{}) else editing.typedFailure(model, err);
        };
        if (operation == .storeys and output.len != result.len) {
            model.abortTransaction();
            return editing.failure(error.InvalidColumns);
        }
        if (operation == .storeys) {
            _ = editing.finishBuilder(model) catch |err| {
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
                return editing.failure(err);
            };
            @memcpy(output, result);
        } else {
            var revision: u64 = undefined;
            const committed = editing.slopifc_wasm_edit_commit(handle, &revision);
            if (committed != types.ok) {
                if (committed == @backingInt(types.Status.out_of_memory) and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                    if (model.overlay) |o| o.restoreIdCursor(id_mark);
                    continue;
                }
                return committed;
            }
            if (operation != .stamp) output.* = result;
        }
        return types.ok;
    }
}

fn Result(comptime operation: Operation) type {
    return switch (operation) {
        .bootstrap => authoring.Result,
        .storeys => []u64,
        .stamp => void,
        .owner_history => u64,
    };
}
fn stage(model: *models.Model, a: std.mem.Allocator, input: values.Value, comptime operation: Operation) !Result(operation) {
    const overlay = model.overlay.?;
    const base = model.editBase();
    switch (operation) {
        .bootstrap => {
            if (input != .list or input.list.len < 6 or input.list.len > 8) return error.MalformedValue;
            const args = input.list;
            if (args.len >= 7 and args[6] != .boolean) return error.MalformedValue;
            const entropy = args[5];
            if (entropy != .binary or entropy.binary.bit_length % 8 != 0) return error.MalformedValue;
            var config = try options(a, args);
            config.stable_ids = args.len >= 7 and args[6].boolean;
            if (args.len == 8) {
                if (args[7] != .integer) return error.MalformedValue;
                const mask = std.math.cast(u10, args[7].integer) orelse return error.MalformedValue;
                config.units = @bitCast(mask);
            }
            return authoring.bootstrap(overlay, base, config, entropy.binary.data);
        },
        .storeys => {
            if (input != .list or input.list.len < 4 or input.list.len > 6) return error.MalformedValue;
            const args = input.list;
            if (args[2] != .list) return error.MalformedValue;
            for (args[4..]) |flag| if (flag != .boolean) return error.MalformedValue;
            const stable = args.len >= 5 and args[4].boolean;
            const placements = args.len == 6 and args[5].boolean;
            const rows = try a.alloc(authoring.Storey, args[2].list.len);
            for (args[2].list, rows) |value, *row| {
                const pair = try fields(value, 2);
                if (pair[1] != .real64) return error.MalformedValue;
                row.* = .{ .name = try string(pair[0]), .elevation = pair[1].real64 };
            }
            const ids = try a.alloc(u64, if (placements) try std.math.mul(usize, rows.len, 2) else rows.len);
            const owner_history = if (args[1] == .omitted) 0 else try ref(args[1]);
            var metrics: authoring.BulkMetrics = .{};
            try authoring.addStoreysWithOptions(overlay, base, try ref(args[0]), rows, owner_history, try binary(args[3]), ids[0..rows.len], &metrics, .{
                .stable_ids = stable,
                .placement_ids = if (placements) ids[rows.len..] else null,
            });
            return ids;
        },
        .stamp => try header.stage(overlay, base, try stamp(a, input)),
        .owner_history => {
            const request: properties.OwnerHistory = if (input == .ref) .{ .existing = input.ref } else blk: {
                const args = try fields(input, 3);
                break :blk .{ .create_or_reuse = .{ .user = try ref(args[0]), .application = try ref(args[1]), .timestamp = try integer(args[2]) } };
            };
            return properties.ensureOwnerHistory(overlay, base, request);
        },
    }
}

pub export fn slopifc_wasm_edit_bootstrap(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: *align(1) authoring.Result) i32 {
    if (mem.validateOutput(authoring.Result, out, "invalid created ID output")) |status| return status;
    return run(handle, version, ptr, len, .bootstrap, out);
}

pub export fn slopifc_wasm_edit_storeys(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: [*]align(1) u64, count: u32) i32 {
    if (count == 0 or mem.misaligned(u64, out) or !mem.validSlice(u64, out, count)) return editing.failure(error.InvalidColumns);
    return run(handle, version, ptr, len, .storeys, @as([*]u64, @alignCast(out))[0..count]);
}

pub export fn slopifc_wasm_edit_stamp_header(handle: u32, version: u32, ptr: [*]const u8, len: u32) i32 {
    return run(handle, version, ptr, len, .stamp, {});
}

pub export fn slopifc_wasm_edit_ensure_owner_history(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: *align(1) u64) i32 {
    if (mem.validateOutput(u64, out, "invalid created ID output")) |status| return status;
    return run(handle, version, ptr, len, .owner_history, out);
}

const delete_preview_limit = 64;
const DeletePreview = extern struct {
    counts: [4]u32,
    ids: [4][delete_preview_limit]u64,
};

pub fn preflightDelete(context: *anyopaque, _: []const u64, _: []const u64, _: []const safe.Result.Created) !void {
    const model: *models.Model = @ptrCast(@alignCast(context));
    try model.preflightTransactionText();
}

pub export fn slopifc_wasm_edit_remove_products(handle: u32, ptr: [*]const u8, len: u32, preview: u32, out: *align(1) DeletePreview) i32 {
    return removeProducts(handle, ptr, len, preview, out, null, false);
}

const DeleteResultV2 = extern struct {
    preview: DeletePreview,
    surviving_ptr: u32,
    surviving_count: u32,
};

/// Both modes require 2072 writable bytes. Only previews fill the first 2064.
/// On success the caller owns the complete surviving IDs and releases them
/// with slopifc_wasm_ids_free(ptr, count). An empty list returns (0, 0).
pub export fn slopifc_wasm_edit_remove_products_v2(handle: u32, ptr: [*]const u8, len: u32, preview: u32, cascade_parts: u32, output: ?*align(1) DeleteResultV2) i32 {
    const out = output orelse return editing.failure(error.MalformedValue);
    if (cascade_parts > 1) return editing.failure(error.MalformedValue);
    if (mem.validateOutput(DeleteResultV2, out, "invalid product removal output")) |status| return status;
    return removeProducts(handle, ptr, len, preview, &out.preview, out, cascade_parts == 1);
}

fn removeProducts(handle: u32, ptr: [*]const u8, len: u32, preview: u32, out: *align(1) DeletePreview, details: ?*align(1) DeleteResultV2, cascade_parts: bool) i32 {
    @import("../edit/memory.zig").last_request = 0;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |m| m,
    };
    if (preview > 1 or len == 0 or !mem.validSlice(u8, ptr, len)) return editing.failure(error.MalformedValue);
    if (preview == 1) {
        if (mem.validateOutput(DeletePreview, out, "invalid delete preview output")) |status| return status;
    }
    @import("mesh_exports.zig").requireEditable(model) catch |err| return editing.failure(err);
    var input = values.decode(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decode(mem.abi_allocator, ptr[0..len]) catch |retry_err| return editing.failure(retry_err);
        }
        return editing.failure(err);
    };
    defer input.deinit();
    if (input.value != .list) return editing.failure(error.MalformedValue);
    const ids = mem.abi_allocator.alloc(u64, input.value.list.len) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk mem.abi_allocator.alloc(u64, input.value.list.len) catch |retry_err| return editing.failure(retry_err);
        }
        return editing.failure(err);
    };
    defer mem.abi_allocator.free(ids);
    for (input.value.list, ids) |item, *id| id.* = ref(item) catch |err| return editing.failure(err);
    if (model.overlay == null) {
        const status = editing.slopifc_wasm_edit_begin(handle);
        if (status != types.ok) return status;
        model.abortTransaction();
    }
    const id_mark = model.overlay.?.idCursor();
    var attempt: u8 = 0;
    var result = while (true) : (attempt += 1) {
        break safe.removeProducts(model.overlay.?, model.editBase(), ids, .{
            .dry_run = preview == 1,
            .cascade_parts = cascade_parts,
            .report_retained = preview == 1,
            .before_commit = .{ .context = model, .run = preflightDelete },
        }, mem.abi_allocator) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                model.overlay.?.restoreIdCursor(id_mark);
                continue;
            }
            return editing.typedFailure(model, err);
        };
    };
    defer result.deinit(mem.abi_allocator);
    if (result.summary) |summary| model.recordPublication(summary);
    if (details) |output| {
        const parts = result.surviving_part_ids;
        output.surviving_ptr = if (parts.len == 0) 0 else mem.offsetOf(parts.ptr);
        output.surviving_count = @intCast(parts.len);
        result.surviving_part_ids = &.{};
    }
    if (preview == 1) {
        for ([_][]const u64{ result.removed_ids, result.updated_ids, result.retained_ids }, 0..) |rows, i| {
            out.counts[i] = @intCast(rows.len);
            const count = @min(rows.len, delete_preview_limit);
            @memcpy(out.ids[i][0..count], rows[0..count]);
        }
        const relationship = model.schema.entityIndex("IFCRELATIONSHIP").?;
        out.counts[3] = 0;
        for (result.removed_ids) |id| {
            const row = model.indexOfExpressId(id);
            if (row == types.unresolved_entity_index) continue;
            const kind = model.typeIdAt(row);
            if (kind == @import("../edit/overlay.zig").unknown_type or !model.schema.isA(kind, relationship)) continue;
            if (out.counts[3] < delete_preview_limit) out.ids[3][out.counts[3]] = id;
            out.counts[3] += 1;
        }
    }
    return types.ok;
}

fn coordinates(input: values.Value) !Vec3 {
    const args = try fields(input, 3);
    var result: Vec3 = undefined;
    for (args, &result) |arg, *component| {
        if (arg != .real64 or !std.math.isFinite(arg.real64)) return error.NonFiniteReal;
        component.* = arg.real64;
    }
    return result;
}

fn binary(input: values.Value) ![]const u8 {
    if (input != .binary or input.binary.bit_length % 8 != 0) return error.MalformedValue;
    return input.binary.data;
}

fn meshColumn(a: std.mem.Allocator, comptime T: type, input: values.Value, limit: usize) ![]T {
    const bytes = try binary(input);
    if (bytes.len == 0 or bytes.len % @sizeOf(T) != 0 or bytes.len / @sizeOf(T) > limit) return error.InvalidMeshColumns;
    const result = try a.alloc(T, bytes.len / @sizeOf(T));
    for (result, 0..) |*item, i| {
        const bits = std.mem.readInt(if (T == f64) u64 else u32, bytes[i * @sizeOf(T) ..][0..@sizeOf(T)], .little);
        item.* = @bitCast(bits);
    }
    return result;
}

fn stageProduct(model: *models.Model, a: std.mem.Allocator, input: values.Value) !u64 {
    const args = try fields(input, 7);
    const kind = std.enums.fromInt(products.Kind, try integer(args[0])) orelse return error.UnsupportedAuthoringType;
    const container = try ref(args[1]);
    const context = try ref(args[2]);
    const owner_history = if (args[3] == .omitted) 0 else try ref(args[3]);
    const name_and_position = try fields(args[4], 2);
    const name = try string(name_and_position[0]);
    const position = try coordinates(name_and_position[1]);
    const entropy = try binary(args[5]);
    const geometry = args[6];
    const o = model.overlay.?;
    const base = model.editBase();
    o.composeBuilders();
    var item: [1]u64 = undefined;
    var metrics: @import("../edit/construct.zig").Metrics = .{};
    if (geometry == .list and geometry.list.len == 3) {
        const size = try coordinates(geometry);
        try swept.addSweptSolids(o, base, .{
            .profile_kinds = &.{.rectangle},
            .profile_parameters = &.{.{ size[0], size[1], 0, 0 }},
            .placements = .{ .positions = &.{.{ 0, 0, 0 }} },
            .kinds = &.{.extrusion},
            .directions = &.{.{ 0, 0, 1 }},
            .depths_or_angles = &.{size[2]},
        }, &item, &metrics, null);
    } else {
        const mesh = try fields(geometry, 2);
        var mesh_metrics: meshes.Metrics = .{};
        try meshes.stage(o, base, .{
            .positions = .{ .f64 = try meshColumn(a, f64, mesh[0], 60_000) },
            .indices = try meshColumn(a, u32, mesh[1], 120_000),
            .offsets = &.{ 0, 0 },
            .closed = &.{0},
        }, &item, &mesh_metrics, null);
    }
    try o.stageConstructedBatch(base);
    var id: [1]u64 = undefined;
    try products.addProducts(o, base, .{
        .kinds = &.{kind},
        .placements = .{ .positions = &.{position} },
        .containers = &.{container},
        .body_context = context,
        .owner_history = owner_history,
        .items = &item,
        .item_offsets = &.{ 0, 1 },
        .names = name,
        .name_offsets = &.{ 0, name.len },
        .random_bytes = entropy,
    }, &id, &metrics, null);
    try o.stageConstructedBatch(base);
    return id[0];
}

pub export fn slopifc_wasm_edit_create_product(handle: u32, ptr: [*]const u8, len: u32, out: *align(1) u64) i32 {
    @import("../edit/memory.zig").last_request = 0;
    if (mem.validateOutput(u64, out, "invalid created ID output")) |status| return status;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |m| m,
    };
    if (len == 0 or len > 1_000_000 or !mem.validSlice(u8, ptr, len)) return editing.failure(error.MalformedValue);
    var input = values.decode(mem.abi_allocator, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decode(mem.abi_allocator, ptr[0..len]) catch |retry_err| return editing.failure(retry_err);
        }
        return editing.failure(err);
    };
    defer input.deinit();
    const id_mark: @import("../edit/overlay.zig").EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        var arena: std.heap.ArenaAllocator = .init(mem.abi_allocator);
        defer arena.deinit();
        const status = editing.slopifc_wasm_edit_begin(handle);
        if (status != types.ok) return status;
        const id = stageProduct(model, arena.allocator(), input.value) catch |err| {
            model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            return editing.typedFailure(model, err);
        };
        _ = model.commitTransaction() catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            return editing.typedFailure(model, err);
        };
        out.* = id;
        return types.ok;
    }
}
fn bimFailure(model: *models.Model, err: anyerror, command: bool) i32 {
    if (command) if (model.overlay.?.last_builder_failure) |*detail| {
        if (detail.detail_kind == .message and (err == error.MalformedValue or err == error.InvalidDimensions or
            err == error.InsufficientEntropy or err == error.InvalidEntropyColumns))
            return mem.fail(editing.failureStatus(err), "edit: {s}; bim {s}", .{ @errorName(err), detail.detailText() });
    };
    return editing.typedFailure(model, err);
}

fn bim(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: [*]u8, capacity: u32, needed: *align(1) u32, command: bool) i32 {
    @import("../edit/memory.zig").last_request = 0;
    if (version != 1) return mem.fail(.abi_version, "unsupported BIM version", .{});
    if (len == 0) return editing.failure(error.MalformedValue);
    if (mem.validateOutput(u32, needed, "invalid BIM length")) |s| return s;
    if (!mem.validSlice(u8, out, capacity) or !mem.validSlice(u8, ptr, len)) return editing.failure(error.MalformedValue);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .model => |m| m,
        .status => |s| return s,
    };
    if (model.overlay) |o| if (o.pending != null) return editing.failure(error.TransactionActive);
    const edit = @import("../edit/overlay.zig");

    const id_mark: edit.EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        var arena = std.heap.ArenaAllocator.init(mem.abi_allocator);
        defer arena.deinit();
        if (command) {
            const status = editing.slopifc_wasm_edit_begin(handle);
            if (status != types.ok) return status;
        }
        const prepared: ?*const edit.reference.Index = if (model.edit_abi) |state| blk: {
            if (state.prepared_index) |*p| if (p.index) |*idx| break :blk idx;
            break :blk null;
        } else null;
        const run_result = run: {
            const borrow_guard = if (prepared != null) @import("../edit/memory.zig").borrowReferenceIndex() else null;
            defer if (borrow_guard) |g| g.release();
            break :run @import("../edit/bim_request.zig").run(&.{ .base = model.editBase(), .o = model.overlay, .prepared = prepared, .a = arena.allocator() }, ptr[0..len], command);
        };
        const bytes = run_result catch |err| {
            if (command) model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (command) if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            return bimFailure(model, err, command);
        };
        needed.* = @intCast(bytes.len);
        if (bytes.len > capacity) {
            if (command) model.abortTransaction();
            return types.ok;
        }
        if (command) {
            var revision: u64 = 0;
            const status = editing.slopifc_wasm_edit_commit(handle, &revision);
            if (status != types.ok) {
                if (status == @backingInt(types.Status.out_of_memory) and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                    if (model.overlay) |o| o.restoreIdCursor(id_mark);
                    continue;
                }
                return status;
            }
        }
        @memcpy(out[0..bytes.len], bytes);
        return types.ok;
    }
}
pub export fn slopifc_wasm_edit_bim_query(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: [*]u8, capacity: u32, needed: *align(1) u32) i32 {
    return bim(handle, version, ptr, len, out, capacity, needed, false);
}
pub export fn slopifc_wasm_edit_bim_command(handle: u32, version: u32, ptr: [*]const u8, len: u32, out: [*]u8, capacity: u32, needed: *align(1) u32) i32 {
    return bim(handle, version, ptr, len, out, capacity, needed, true);
}
/// Runs a BIM query or command once and stores the variable-length result on the
/// model's edit state so the caller never has to retry a mutating command when
/// the answer exceeds a fixed scratch buffer. Borrowed until the next BIM call
/// or model disposal.
pub export fn slopifc_wasm_edit_bim_exec(handle: u32, version: u32, ptr: [*]const u8, len: u32, command: u32, out: *align(1) types.Span) i32 {
    @import("../edit/memory.zig").last_request = 0;
    if (version != 1) return mem.fail(.abi_version, "unsupported BIM version", .{});
    if (command > 1 or len == 0) return editing.failure(error.MalformedValue);
    if (mem.validateOutput(types.Span, out, "invalid BIM output")) |s| return s;
    if (!mem.validSlice(u8, ptr, len)) return editing.failure(error.MalformedValue);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .model => |m| m,
        .status => |s| return s,
    };
    if (model.overlay) |o| if (o.pending != null) return editing.failure(error.TransactionActive);
    const is_command = command == 1;
    const edit = @import("../edit/overlay.zig");

    const id_mark: edit.EditOverlay.IdCursor = if (model.overlay) |o| o.idCursor() else .{ .next = 0, .first = null, .exhausted = false };
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (model.edit_abi == null) {
            const state = mem.abi_allocator.create(@import("edit_state.zig").EditState) catch {
                if (attempt == 0 and model.reclaimReferenceIndexForOom()) continue;
                return editing.failure(error.OutOfMemory);
            };
            state.* = .{};
            model.edit_abi = state;
        }
        var arena = std.heap.ArenaAllocator.init(mem.abi_allocator);
        defer arena.deinit();
        if (is_command) {
            const status = editing.slopifc_wasm_edit_begin(handle);
            if (status != types.ok) return status;
        }
        const prepared: ?*const edit.reference.Index = if (model.edit_abi) |state| blk: {
            if (state.prepared_index) |*p| if (p.index) |*idx| break :blk idx;
            break :blk null;
        } else null;
        const run_result = run: {
            const borrow_guard = if (prepared != null) @import("../edit/memory.zig").borrowReferenceIndex() else null;
            defer if (borrow_guard) |g| g.release();
            break :run @import("../edit/bim_request.zig").run(&.{ .base = model.editBase(), .o = model.overlay, .prepared = prepared, .a = arena.allocator() }, ptr[0..len], is_command);
        };
        const bytes = run_result catch |err| {
            if (is_command) model.abortTransaction();
            if (err == error.OutOfMemory and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (is_command) if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            return bimFailure(model, err, is_command);
        };
        const owned = mem.abi_allocator.dupe(u8, bytes) catch {
            if (is_command) model.abortTransaction();
            if (attempt == 0 and model.reclaimReferenceIndexForOom()) {
                if (is_command) if (model.overlay) |o| o.restoreIdCursor(id_mark);
                continue;
            }
            return editing.failure(error.OutOfMemory);
        };
        if (is_command) {
            var revision: u64 = 0;
            const status = editing.slopifc_wasm_edit_commit(handle, &revision);
            if (status != types.ok) {
                mem.abi_allocator.free(owned);
                if (status == @backingInt(types.Status.out_of_memory) and attempt == 0 and model.reclaimReferenceIndexForOom()) {
                    if (model.overlay) |o| o.restoreIdCursor(id_mark);
                    continue;
                }
                return status;
            }
        }
        if (model.edit_abi.?.bim_bytes) |old| mem.abi_allocator.free(old);
        model.edit_abi.?.bim_bytes = owned;
        out.* = types.Span.of(owned);
        return types.ok;
    }
}
