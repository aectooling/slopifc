//! Native point table transport.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const Stamp = @import("native_edit_compare.zig").Stamp;
const Table = session.point_table.Table;
const Owner = session.Owner;
const Status = abi.Status;
const Error = abi.Error;
const Result = session.Result;

pub const reason_entries = .{.{ "DuplicatePointName", Status.invalid_state }};

fn readName(name: ?[*]const u8, length: u64) !?[]const u8 {
    if (name == null and length == 0) return null;
    const text = try (session.Bytes{ .ptr = name, .len = length }).slice();
    try Table.validateName(text);
    return text;
}

pub export fn slopifc_native_edit_point_retain(owner: ?*Owner, name: ?[*]const u8, length: u64, options: ?*const abi.Options, out: ?*Stamp, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = .{ .owner_generation = 0, .revision = 0, .storage_generation = 0 };
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const text = readName(name, length) catch |err| return abi.fail(err_out, err, .{});
    const opts = abi.readOptions(options, abi.expected_flag, false, false) catch |err| return abi.fail(err_out, err, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkMutable() catch |err| return abi.fail(err_out, err, .{});
    const expected = if (opts.flags & abi.expected_flag != 0) opts.expected_revision else null;
    model.checkRevision(expected) catch |err| return abi.fail(err_out, err, .{ .expected = expected, .current = model.overlay.revision });
    target.* = .fromPin(model.points.retain(model.pinHost(), text) catch |err| return abi.fail(err_out, err, .{}));
    return .ok;
}

pub export fn slopifc_native_edit_point_release(owner: ?*Owner, stamp: ?*const Stamp, name: ?[*]const u8, length: u64, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const text = readName(name, length) catch |err| return abi.fail(err_out, err, .{});
    if ((text == null) == (stamp == null)) return abi.fail(err_out, error.InvalidArgument, .{});
    if (stamp) |value| if (value.owner_generation != model.generation) return abi.fail(err_out, error.WrongOwner, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return abi.fail(err_out, err, .{});
    model.points.release(model.budget.allocator(), if (stamp) |value| value.toPin() else null, text) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

fn list(model: *Owner) !*Result {
    var output: std.Io.Writer.Allocating = .init(session.a);
    defer output.deinit();
    try model.points.writeList(model.pinHost(), &output.writer);
    const result = try Result.create(7, 0);
    errdefer result.release();
    result.bytes = try output.toOwnedSlice();
    result.view.bytes = .from(result.bytes);
    return result;
}

pub export fn slopifc_native_edit_point_list(owner: ?*Owner, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const model = owner orelse return abi.fail(err_out, error.InvalidArgument, .{});
    model.retain();
    defer model.release();
    model.lock();
    defer model.unlock();
    model.checkOpen() catch |err| return abi.fail(err_out, err, .{});
    target.* = list(model) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}
