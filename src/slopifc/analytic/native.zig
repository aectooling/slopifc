//! Shared native/Python exports. Context borrows the file; result owns its JSON.
const std = @import("std");
const q = @import("queries.zig");

const c = @import("../c_abi.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const a = std.heap.c_allocator;
const Result = struct { json: [:0]u8 };

fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
}
fn failure(err: anyerror) u32 {
    return fail(if (err == error.OutOfMemory) 5 else 3, @errorName(err));
}
fn success() u32 {
    c.setLastError("", .{});
    return 0;
}

pub export fn slopifc_analytic_context_create(file: ?*const File, out: ?*?*q.Context) u32 {
    @branchHint(.cold);
    const output = out orelse return fail(1, "null context output");
    output.* = null;
    const source = file orelse return fail(1, "null file");
    const value = q.Context.initFile(a, source) catch |err| return failure(err);
    const context = a.create(q.Context) catch return failure(error.OutOfMemory);
    context.* = value;
    output.* = context;
    return success();
}
pub export fn slopifc_analytic_context_close(context: ?*q.Context) void {
    @branchHint(.cold);
    if (context) |value| {
        value.deinit();
        a.destroy(value);
    }
}
pub export fn slopifc_analytic_query(context: ?*q.Context, ids: ?[*]align(1) const u64, count: u64, kinds: u32, out: ?*?*Result) u32 {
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
    var batch = query.query(a, selected, .{ .kinds = kinds }) catch |err| return failure(err);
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
    const parser = @import("../parser/parser.zig");
    const source = @embedFile("../testing/analytic.ifc.txt");
    var file = try parser.parseBytes(std.testing.allocator, source, "analytic.ifc");
    var file_open = true;
    defer if (file_open) file.deinit();
    var context: ?*q.Context = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_context_create(null, &context));
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_context_create(&file, &context));
    var context_open = true;
    defer if (context_open) slopifc_analytic_context_close(context);
    var result: ?*Result = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, 1, 1, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, std.math.maxInt(u64), 1, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, null, 0, 64, &result));
    const unaligned: [*]align(1) const u64 = @ptrFromInt(1);
    try std.testing.expectEqual(@as(u32, 1), slopifc_analytic_query(context, unaligned, 1, 63, &result));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_query(context, null, 0, 63, &result));
    slopifc_analytic_result_close(result);
    const ids = [_]u64{ std.math.maxInt(u64), 999, std.math.maxInt(u64) };
    try std.testing.expectEqual(@as(u32, 0), slopifc_analytic_query(context, &ids, ids.len, 63, &result));
    defer slopifc_analytic_result_close(result);
    slopifc_analytic_context_close(context);
    context_open = false;
    file.deinit();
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
