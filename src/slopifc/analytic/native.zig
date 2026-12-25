//! Shared native/Python exports. Context borrows the file and does not change
//! after creation, so queries may overlap on one context; result owns its JSON.
const std = @import("std");
const q = @import("queries.zig");
pub const Context = q.Context;

const c = @import("../c_abi.zig");
const File = @import("../native_file.zig").NativeFile;
const a = std.heap.c_allocator;
pub const Result = struct { json: [:0]u8 };
/// SlopIfcCancellation: nonzero once requested.
const Cancellation = std.atomic.Value(u32);

fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
}
fn failure(err: anyerror) u32 {
    if (err == error.UnreadableRecord) return 3; // The last error names it.
    return fail(switch (err) {
        error.OutOfMemory => 5,
        error.Cancelled => 7,
        else => 3,
    }, @errorName(err));
}
fn success() u32 {
    c.setLastError("", .{});
    return 0;
}

pub export fn slopifc_analytic_context_create(file: ?*File, out: ?*?*Context) u32 {
    @branchHint(.cold);
    const output = out orelse return fail(1, "null context output");
    output.* = null;
    const source = file orelse return fail(1, "null file");
    if (source.schema == null) {
        c.setUnsupportedSchemaError(source);
        return 3;
    }
    var value = Context.initFile(a, c.geometryOf(source, false) catch |err| return failure(err)) catch |err| return failure(err);
    const context = a.create(Context) catch {
        value.deinit();
        return failure(error.OutOfMemory);
    };
    context.* = value;
    output.* = context;
    return success();
}
pub export fn slopifc_analytic_context_close(context: ?*Context) void {
    @branchHint(.cold);
    if (context) |value| {
        value.deinit();
        a.destroy(value);
    }
}
fn requested(context: *const anyopaque) bool {
    const token: *const Cancellation = @ptrCast(@alignCast(context));
    return token.load(.acquire) != 0;
}
/// A nullable token is polled between products; a cancelled query returns 7.
pub export fn slopifc_analytic_query(context: ?*const Context, ids: ?[*]align(1) const u64, count: u64, kinds: u32, token: ?*Cancellation, out: ?*?*Result) u32 {
    @branchHint(.cold);
    const output = out orelse return fail(1, "null result output");
    output.* = null;
    const query = context orelse return fail(1, "null analytic context");
    if (kinds & ~q.types.all_kinds != 0 or count > std.math.maxInt(usize) / @sizeOf(u64)) return fail(1, "invalid analytic query options");
    const selected: []const u64 = if (count == 0) &.{} else blk: {
        const pointer = ids orelse return fail(1, "null analytic IDs");
        if (@intFromPtr(pointer) % @alignOf(u64) != 0) return fail(1, "unaligned analytic IDs");
        break :blk @alignCast(pointer[0..@intCast(count)]);
    };
    var batch = query.queryCancellable(a, selected, .{ .kinds = kinds }, if (token) |t| .{ .context = t, .requested = requested } else null) catch |err| return failure(err);
    defer batch.deinit();
    const result = a.create(Result) catch return failure(error.OutOfMemory);
    result.json = batch.json(a) catch |err| {
        a.destroy(result);
        return failure(err);
    };
    output.* = result;
    return success();
}
pub export fn slopifc_analytic_json(result: ?*const Result, out_pointer: ?*?[*]const u8, out_length: ?*u64) u32 {
    @branchHint(.cold);
    // Clear every supplied output even when another argument is invalid.
    if (out_pointer) |output| output.* = null;
    if (out_length) |output| output.* = 0;
    const pointer = out_pointer orelse return fail(1, "null JSON pointer output");
    const length = out_length orelse return fail(1, "null JSON length output");
    const value = result orelse return fail(1, "null analytic result");
    pointer.* = value.json.ptr;
    length.* = value.json.len;
    return success();
}
pub export fn slopifc_analytic_result_close(result: ?*Result) void {
    @branchHint(.cold);
    if (result) |value| {
        a.free(value.json);
        a.destroy(value);
    }
}

test "analytic native query validates spans and owns JSON beyond file closure" {
    const file = try File.openBytes(std.testing.allocator, @embedFile("../testing/analytic.ifc.txt"));
    var file_open = true;
    defer if (file_open) file.close();
    var context: ?*Context = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_context_create(null, &context));
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_context_create(file, &context));
    var context_open = true;
    defer if (context_open) slopifc_analytic_context_close(context);
    var result: ?*Result = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, 1, 1, null, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, std.math.maxInt(u64), 1, null, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, 0, 64, null, &result));
    const unaligned: [*]align(1) const u64 = @ptrFromInt(1);
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, unaligned, 1, 63, null, &result));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_query(context, null, 0, 63, null, &result));
    slopifc_analytic_result_close(result);
    const ids = [_]u64{ std.math.maxInt(u64), 999, std.math.maxInt(u64) };
    var token = Cancellation.init(1);
    try std.testing.expectEqual(@as(u32, 7), slopifc_analytic_query(context, &ids, ids.len, 63, &token, &result));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_query(context, &ids, ids.len, 63, null, &result));
    defer slopifc_analytic_result_close(result);
    slopifc_analytic_context_close(context);
    context_open = false;
    file.close();
    file_open = false;
    var pointer: ?[*]const u8 = null;
    var length: u64 = 0;
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_json(null, &pointer, &length));
    try std.testing.expect(pointer == null and length == 0);
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_json(result, &pointer, &length));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, pointer.?[0..@intCast(length)], .{});
    defer parsed.deinit();
    const products = parsed.value.object.get("products").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), products.len);
    try std.testing.expectEqualStrings("18446744073709551615", products[0].object.get("express_id").?.string);
    try std.testing.expectEqualStrings("missing", products[1].object.get("status").?.string);
    try std.testing.expectEqual(@as(usize, 2), products[0].object.get("records").?.array.items.len);
}

test "an analytic query polls before each product" {
    const Countdown = struct {
        left: u32,
        fn poll(context: *const anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            if (self.left == 0) return true;
            self.left -= 1;
            return false;
        }
    };
    var file = try @import("../parser/parser.zig").parseBytes(std.testing.allocator, @embedFile("../testing/analytic.ifc.txt"), "analytic.ifc");
    defer file.deinit();
    var context = try q.Context.initFile(std.testing.allocator, &file);
    defer context.deinit();
    const ids = [_]u64{ std.math.maxInt(u64), 999, 999, 998 };
    for (0..4) |polls| {
        var countdown: Countdown = .{ .left = @intCast(polls) };
        const result = context.queryCancellable(std.testing.allocator, &ids, .{}, .{ .context = &countdown, .requested = Countdown.poll });
        if (polls < 3) {
            try std.testing.expectError(error.Cancelled, result);
        } else {
            var batch = try result;
            defer batch.deinit();
            try std.testing.expectEqual(@as(usize, 3), batch.products.len);
        }
    }
}
