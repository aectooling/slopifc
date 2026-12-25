//! Property and column tables of an edited model. The tables are the same as
//! for a parsed file and are closed with the same calls. They are allocated
//! outside the owner's memory cap and can outlive the model.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const table = @import("semantic/table_abi.zig");
const reader = @import("semantic/reader.zig");
const Status = abi.Status;
const Error = abi.Error;
const Owner = session.Owner;
const Cancellation = session.Cancellation;

fn create(owner: ?*Owner, request: anytype, token: ?*Cancellation, out: anytype, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const wanted = request catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return abi.fail(err_out, err, .{});
    const committed = model.committedReader();
    const overlay = if (committed.overlay != null) committed.overlaySource() else undefined;
    const source: reader.Source = if (committed.overlay != null) .{ .overlay = &overlay } else committed.recordSource();
    target.* = wanted.build(model.schema, source, if (token) |t| t.asPoller() else null) catch |err| {
        const culprit = wanted.culprit(model.schema, source, err);
        return abi.fail(err_out, err, .{ .entity = culprit.entity, .attribute_name = culprit.column });
    };
    return .ok;
}

pub export fn slopifc_native_edit_property_table(owner: ?*Owner, ids: ?[*]const u64, count: u64, all: u32, include_type: u32, token: ?*Cancellation, out: ?*?*table.PropertyTable, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const wanted = table.PropertyRequest.init(ids, count, all, include_type) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return abi.fail(err_out, err, .{});
    const committed = model.committedReader();
    const overlay = if (committed.overlay != null) committed.overlaySource() else undefined;
    const source: reader.Source = if (committed.overlay != null) .{ .overlay = &overlay } else committed.recordSource();
    const poll = if (token) |t| t.asPoller() else null;
    if (poll) |p| p.check() catch |err| return abi.fail(err_out, err, .{});
    if (wanted.ids) |selected| for (selected) |id| {
        if (source.row(id) == null) return abi.fail(err_out, error.UnknownEntity, .{ .entity = id });
    };
    const cached = model.propertyIndex(source, poll) catch |err| return abi.fail(err_out, err, .{});
    target.* = wanted.build(model.schema, source, cached, poll) catch |err| {
        const culprit = wanted.culprit(model.schema, source, err);
        return abi.fail(err_out, err, .{ .entity = culprit.entity, .attribute_name = culprit.column });
    };
    return .ok;
}
pub export fn slopifc_native_edit_column_table(owner: ?*Owner, ids: ?[*]const u64, count: u64, columns: ?[*]const table.Column, column_count: u64, token: ?*Cancellation, out: ?*?*table.ColumnTable, err_out: ?*?*Error) Status {
    return create(owner, table.ColumnRequest.init(ids, count, columns, column_count), token, out, err_out);
}
