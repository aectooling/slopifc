//! Synchronous bulk calls. The wrapper copies the spans before releasing the
//! result. No output allocation or second planning pass after a commit.
const std = @import("std");
const models = @import("model.zig");
const mem = @import("memory.zig");
const types = @import("types.zig");
const editing = @import("edit_exports.zig");
const values = @import("../edit/value.zig");
const safe = @import("../edit/safe_delete.zig");
const properties = @import("../semantic/property_table.zig");
const columns = @import("../semantic/column_table.zig");
const reader = @import("../semantic/reader.zig");
const a = mem.abi_allocator;
const Span = extern struct { ptr: u32, count: u32 };
const Output = extern struct { revision_or_skipped: u64, spans: [9]Span };
const Result = union(enum) { cleanup: safe.Result, properties: properties.Table, columns: columns.Table };
var current: ?Result = null;

pub export fn slopifc_wasm_edit_bulk_release_v1() void {
    if (current) |*result| switch (result.*) {
        .cleanup => |r| r.deinit(a),
        .properties => |*t| t.deinit(),
        .columns => |*t| t.deinit(),
    };
    current = null;
}

fn span(rows: anytype) Span {
    return .{ .ptr = if (rows.len == 0) 0 else mem.offsetOf(rows.ptr), .count = @intCast(rows.len) };
}

fn ids(scratch: std.mem.Allocator, input: values.Value) ![]const u64 {
    if (input != .list) return error.MalformedValue;
    const result = try scratch.alloc(u64, input.list.len);
    for (result, input.list) |*id, item| id.* = if (item == .ref) item.ref else return error.MalformedValue;
    return result;
}

const Op = enum(u32) { purge, member, products, types, shared, properties, columns };

fn run(model: *models.Model, op: Op, flag: bool, input: values.Value, scratch: std.mem.Allocator) !Result {
    if (input != .list) return error.MalformedValue;
    const args = input.list;
    if (op == .properties or op == .columns) {
        const source: reader.Source = if (model.overlay != null) .{ .overlay = model.semanticSource() } else .{
            .records = .{ .store = model.recordStore(), .lookup = .{ .context = model, .rowForExpressIdFn = models.semanticRowForExpressId } },
        };
        const schema = model.schema.bound.?;
        if (op == .properties) {
            if (args.len != 1) return error.MalformedValue;
            const selection = if (args[0] == .omitted) null else try ids(scratch, args[0]);
            return .{ .properties = try properties.build(a, schema, source, selection, .{ .include_type = flag }, null) };
        }
        if (args.len != 2 or args[1] != .list) return error.MalformedValue;
        const fields = try scratch.alloc(columns.Column, args[1].list.len);
        for (fields, args[1].list) |*field, item| field.* = switch (item) {
            .string => |name| if (name.len != 0) .{ .name = name } else return error.MalformedValue,
            .integer => |n| .{ .index = std.math.cast(u32, n) orelse return error.MalformedValue },
            else => return error.MalformedValue,
        };
        return .{ .columns = try columns.build(a, schema, source, try ids(scratch, args[0]), fields, null) };
    }
    const o = model.overlay.?;
    const base = model.editBase();
    const hook: safe.BeforeCommit = .{ .context = model, .run = @import("authoring_exports.zig").preflightDelete };
    return .{ .cleanup = switch (op) {
        .purge => blk: {
            const names = try scratch.alloc([]const u8, args.len);
            for (args, names) |item, *name| name.* = if (item == .string) item.string else return error.MalformedValue;
            break :blk try safe.purgeUnreferenced(o, base, .{ .types = names, .dry_run = flag, .before_commit = hook }, a);
        },
        .member => blk: {
            if (args.len != 3 or args[0] != .ref or args[1] != .ref or args[2] != .boolean) return error.MalformedValue;
            break :blk try safe.removeRelationshipMember(o, base, args[0].ref, args[1].ref, .{ .dry_run = flag, .cascade_dependents = args[2].boolean, .before_commit = hook }, a);
        },
        .products, .types, .shared => blk: {
            if (args.len != 3 or args[0] != .ref or args[2] != .binary) return error.MalformedValue;
            const owners = try ids(scratch, args[1]);
            const scope: safe.PropertyScope = switch (op) {
                .products => .{ .products = owners },
                .types => .{ .types = owners },
                else => if (owners.len == 0) .shared_definition else return error.MalformedValue,
            };
            break :blk try safe.dropPropertySet(o, base, args[0].ref, scope, .{ .dry_run = flag, .entropy = args[2].binary.data, .before_commit = hook }, a);
        },
        else => unreachable,
    } };
}

pub export fn slopifc_wasm_edit_bulk_v1(handle: u32, operation: u32, flag: u32, ptr: [*]const u8, len: u32, output: ?*align(1) Output) i32 {
    const out = output orelse return editing.failure(error.MalformedValue);
    if (mem.validateOutput(Output, out, "invalid bulk output")) |status| return status;
    if (current != null) return editing.failure(error.InvalidState);
    const op = std.enums.fromInt(Op, operation) orelse return editing.failure(error.MalformedValue);
    const read = op == .properties or op == .columns;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |m| m,
    };
    if (flag > 1 or len == 0 or !mem.validSlice(u8, ptr, len)) return editing.failure(error.MalformedValue);
    if (!read) {
        @import("mesh_exports.zig").requireEditable(model) catch |err| return editing.failure(err);
        if (model.overlay == null) {
            const status = editing.slopifc_wasm_edit_begin(handle);
            if (status != types.ok) return status;
            model.abortTransaction();
        }
    }
    var input = values.decodeBorrowed(a, ptr[0..len]) catch |err| blk: {
        if (err == error.OutOfMemory and model.reclaimReferenceIndexForOom()) {
            break :blk values.decodeBorrowed(a, ptr[0..len]) catch |failure| return editing.failure(failure);
        }
        return editing.failure(err);
    };
    defer input.deinit();
    var retry = true;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const mark = if (!read) model.overlay.?.idCursor() else null;
        current = run(model, op, flag == 1, input.value, arena.allocator()) catch |err| {
            if (mark) |cursor| model.overlay.?.restoreIdCursor(cursor);
            if (err == error.OutOfMemory and retry and model.reclaimReferenceIndexForOom()) {
                retry = false;
                continue;
            }
            if (err == error.UnknownAttribute or err == error.UnknownType) return mem.fail(.invalid_argument, "bulk: {s}", .{@errorName(err)});
            return if (read) editing.failure(err) else editing.typedFailure(model, err);
        };
        break;
    }
    switch (current.?) {
        .cleanup => |r| {
            if (r.summary) |summary| model.recordPublication(summary);
            comptime {
                if (@sizeOf(safe.Result.Created) != 32 or @offsetOf(safe.Result.Created, "id") != 0 or @offsetOf(safe.Result.Created, "global_id") != 8) @compileError("unexpected creation layout");
            }
            out.revision_or_skipped = r.revision;
            out.spans[0] = span(r.removed_ids);
            out.spans[1] = span(r.updated_ids);
            out.spans[2] = span(r.created);
        },
        inline .properties, .columns => |t| {
            out.revision_or_skipped = t.data.skipped;
            out.spans[0] = span(t.data.values.items);
            out.spans[1] = span(t.data.symbols.items);
            out.spans[2] = span(t.data.text.items);
            if (op == .properties) {
                const p = current.?.properties;
                out.spans[3] = span(p.products.items);
                out.spans[4] = span(p.assignments.items);
                out.spans[5] = span(p.sets.items);
                out.spans[6] = span(p.members.items);
                out.spans[7] = span(p.properties.items);
                out.spans[8] = span(p.units.items);
            }
        },
    }
    return types.ok;
}
