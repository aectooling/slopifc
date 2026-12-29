//! Staged command lists (feature STAGED_COMMANDS): the minimal native form of
//! the plan's staged transaction (bindings.md, "Transactions, staged name
//! resolution and values"). One call runs ordered property, add-set and named
//! commands in one overlay transaction and publishes once. A later command
//! resolves names over the staged view, so a set added by an earlier command
//! can be found and edited by name before publication. Any failure aborts
//! every staged row and pending graph change.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const helpers = @import("native_edit_helpers.zig");
const named = @import("native_edit_named.zig");
const properties = @import("edit/properties.zig");
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Bytes = session.Bytes;
const Cancellation = session.Cancellation;
const Status = abi.Status;
const Error = abi.Error;
const Context = abi.Context;

pub const feature_staged_commands: u64 = 1 << 13;

pub const Kind = enum(u32) {
    set_property_values = 1,
    add_property_set = 2,
    set_property = 3,
    set_attributes = 4,
};

/// One command. Only the fields of its kind are read; the others must keep
/// their zero defaults. An array element: descriptor_size must equal sizeof.
pub const Command = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Command),
    reserved: u64 = 0,
    kind: u32 = 0,
    reserved_kind: u32 = 0,
    /// SET_PROPERTY_VALUES: the indexed edits and their helper options
    /// (EXPECTED_REVISION, RANDOM_BYTES).
    property_edits: ?[*]const helpers.PropertyEdit = null,
    property_edit_count: u64 = 0,
    helper_options: ?*const helpers.HelperOptions = null,
    /// ADD_PROPERTY_SET.
    add_property_set: ?*const helpers.AddPropertySet = null,
    /// SET_PROPERTY: the set_property arguments.
    express_id: u64 = 0,
    set_name: Bytes = .{},
    property_name: Bytes = .{},
    value_wire_version: u32 = 1,
    reserved_value: u32 = 0,
    value: Bytes = .{},
    property_options: ?*const named.NamedPropertyOptions = null,
    /// SET_ATTRIBUTES: the set_attributes arguments.
    attribute_edits: ?[*]const named.NamedAttributeEdit = null,
    attribute_edit_count: u64 = 0,
    attribute_options: ?*const named.NamedOptions = null,
};

comptime {
    // Mirrored by the SLOPIFC_LAYOUT_ASSERT block in slopifc_native.h.
    if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Command) == 152 and @offsetOf(Command, "express_id") == 56 and
        @offsetOf(Command, "property_options") == 120 and @offsetOf(Command, "attribute_options") == 144);
}

/// Stage `commands` in order and publish once. The call-level options take
/// EXPECTED_REVISION and a cancellation token. On failure the error's
/// command index names the failing command (UINT64_MAX for the final
/// checks and publication); its other fields describe that command.
pub export fn slopifc_native_edit_apply_commands(owner: ?*Owner, commands_ptr: ?[*]const Command, count: u64, input: ?*const helpers.HelperOptions, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    helpers.clearOut(out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const settings = helpers.readSettings(input, helpers.flag_expected) catch |err| return abi.fail(err_out, err, .{});
    const commands = abi.readSlice(Command, commands_ptr, count) catch |err| return abi.fail(err_out, err, .{});
    if (commands.len == 0) return abi.fail(err_out, error.InvalidArgument, .{});
    for (commands, 0..) |command, i| {
        if (command.abi_version != 1 or command.descriptor_size != @sizeOf(Command) or command.reserved != 0 or command.reserved_kind != 0 or
            std.enums.fromInt(Kind, command.kind) == null)
            return failAt(err_out, error.InvalidArgument, .{}, i);
    }
    // Context text can point into scratch, so it outlives the error copy.
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    var context: Context = .{ .expected = settings.expected, .current = model.overlay.revision };
    var index: ?usize = null;
    target.* = run(model, commands, settings, scratch.allocator(), &index, &context) catch |err| return failAt(err_out, err, context, index);
    return .ok;
}

/// The failing command of an apply_commands error, or UINT64_MAX.
pub export fn slopifc_native_edit_error_command_index(handle: ?*const Error, out: ?*u64) Status {
    const err = handle orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    target.* = err.command_index;
    return .ok;
}

fn failAt(err_out: ?*?*Error, err: anyerror, context: Context, index: ?usize) Status {
    const status = abi.fail(err_out, err, context);
    if (err_out) |slot| if (slot.*) |owned| {
        owned.command_index = if (index) |i| i else abi.absent;
    };
    return status;
}

fn run(model: *Owner, commands: []const Command, settings: helpers.Settings, scratch: std.mem.Allocator, index: *?usize, context: *Context) !*Result {
    try model.checkMutable();
    try model.checkRevision(settings.expected);
    try Cancellation.check(settings.cancellation);
    if (model.overlay.pending != null) return error.TransactionActive;
    const retry_mark = model.retryMark();
    // Prepare before staging, so every command shares one synchronized index.
    try helpers.prepareIndex(model, settings.cancellation);
    const old = model.cursor();
    const result = try helpers.mutationResult(0);
    errdefer result.release();
    const extra = try helpers.Extra.create();
    result.helper = extra;
    const saved_context = context.*;
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        runAttempt(model, commands, settings, scratch, result, extra, old, index, context) catch |err| {
            if (err == error.OutOfMemory and attempt == 0 and model.recoverFromOom(retry_mark)) {
                index.* = null;
                context.* = saved_context;
                a.free(extra.routes);
                extra.routes = &.{};
                extra.view.property_set_id = 0;
                continue;
            }
            return err;
        };
        break;
    }
    return result;
}

fn runAttempt(model: *Owner, commands: []const Command, settings: helpers.Settings, scratch: std.mem.Allocator, result: *Result, extra: *helpers.Extra, old: session.Cursor, index: *?usize, context: *Context) !void {
    var routes: std.ArrayList(properties.ValueRoute) = .empty;
    defer routes.deinit(a);
    var set_id: u64 = 0;

    const o = &model.overlay;
    try o.begin();
    errdefer o.abort();
    model.staging = true;
    defer model.staging = false;
    var memberships: properties.Memberships = .init(o.allocator);
    defer memberships.deinit();
    model.memberships = &memberships;
    defer model.memberships = null;
    var renames: named.Renames = .{};
    for (commands, 0..) |command, i| {
        index.* = i;
        renames.command = i;
        try Cancellation.check(settings.cancellation);
        switch (@as(Kind, @fromBackingInt(@intCast(command.kind)))) {
            .set_property, .set_property_values => {},
            // Reads or writes relationship records directly.
            .add_property_set, .set_attributes => try memberships.write(o, model.base()),
        }
        var inner: Context = .{ .expected = settings.expected, .current = o.revision };
        const staged = stage(model, command, scratch, &inner, &renames) catch |err| {
            context.* = inner;
            return err;
        };
        defer staged.release();
        // A command that fails aborts the transaction; one that returns staged into it.
        if (o.pending == null) return error.NoTransaction;
        if (staged.helper) |view| {
            if (command.kind == @backingInt(Kind.add_property_set)) set_id = view.view.property_set_id;
            try routes.appendSlice(a, view.routes);
        }
    }
    index.* = null;
    try memberships.write(o, model.base());
    renames.command = null;
    renames.validate(model, context, settings.cancellation) catch |err| {
        index.* = renames.command;
        return err;
    };
    extra.routes = try a.dupe(properties.ValueRoute, routes.items);
    extra.view.property_set_id = set_id;
    extra.finish();
    // Final deferred checks and publication run once, outside staging.
    model.staging = false;
    try helpers.publish(model, result, old, settings.cancellation);
}

fn stage(model: *Owner, command: Command, scratch: std.mem.Allocator, context: *Context, renames: *named.Renames) !*Result {
    return switch (@as(Kind, @fromBackingInt(@intCast(command.kind)))) {
        .set_property_values => blk: {
            const settings = try helpers.readSettings(command.helper_options, helpers.flag_expected | helpers.flag_random_bytes);
            context.expected = settings.expected;
            const rows = try abi.readSlice(helpers.PropertyEdit, command.property_edits, command.property_edit_count);
            break :blk helpers.propertyValuesLocked(model, rows, settings, scratch, context);
        },
        .add_property_set => helpers.addPropertySetLocked(model, command.add_property_set orelse return error.InvalidArgument, .{}, scratch, context),
        .set_property => named.setPropertyLocked(model, command.express_id, command.set_name, command.property_name, command.value_wire_version, command.value, command.property_options, scratch, context),
        .set_attributes => blk: {
            const rows = try abi.readSlice(named.NamedAttributeEdit, command.attribute_edits, command.attribute_edit_count);
            break :blk named.setAttributesLocked(model, rows, command.attribute_options, scratch, context, renames);
        },
    };
}
