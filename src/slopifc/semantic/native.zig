//! Shared native/Python exports. Context borrows the file and does not change
//! after creation, so queries may overlap on one context; result owns its
//! JSON or binary (format 1, see binary.zig) bytes.
const std = @import("std");
const q = @import("queries.zig");
pub const Context = q.Context;
const wire = @import("json.zig");
const binary = @import("binary.zig");
const c = @import("../c_abi.zig");
const File = @import("../native_file.zig").NativeFile;
const a = std.heap.c_allocator;
pub const Result = union(enum) { json: [:0]u8, binary: []u8 };
/// SlopIfcCancellation: nonzero once requested.
const Cancellation = std.atomic.Value(u32);

fn fail(status: u32, message: []const u8) u32 {
    c.setLastError("{s}", .{message});
    return status;
}
fn failure(err: anyerror) u32 {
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

/// Builds the relation index that every query on the context reads. A nullable
/// token is polled meanwhile; a cancelled call returns 7 and gives no context.
pub export fn slopifc_semantic_context_create(file: ?*const File, token: ?*Cancellation, out: ?*?*Context) u32 {
    const output = out orelse return fail(1, "null context output");
    output.* = null;
    const source = file orelse return fail(1, "null file");
    if (source.schema == null) {
        c.setUnsupportedSchemaError(source);
        return 3;
    }
    var value = Context.initRecords(a, &source.store, source.idLookup()) catch |err| return failure(err);
    _ = value.prepareIndex(poller(token)) catch |err| {
        const id = value.diagnostic.express_id orelse return failure(err);
        if (err == error.OutOfMemory or err == error.Cancelled) return failure(err);
        c.setLastError("#{d}: {s}", .{ id, @errorName(err) });
        return 3;
    };
    const context = a.create(Context) catch {
        value.deinit();
        return failure(error.OutOfMemory);
    };
    context.* = value;
    output.* = context;
    return success();
}
pub export fn slopifc_semantic_context_close(context: ?*Context) void {
    if (context) |value| {
        value.deinit();
        a.destroy(value);
    }
}
fn selection(ids: ?[*]align(1) const u64, count: u64, include_type: u32) error{InvalidArgument}![]const u64 {
    if (include_type > 1 or count > std.math.maxInt(usize) / @sizeOf(u64)) {
        _ = fail(1, "invalid semantic query options");
        return error.InvalidArgument;
    }
    if (count == 0) return &.{};
    const pointer = ids orelse {
        _ = fail(1, "null semantic IDs");
        return error.InvalidArgument;
    };
    if (@intFromPtr(pointer) % @alignOf(u64) != 0) {
        _ = fail(1, "unaligned semantic IDs");
        return error.InvalidArgument;
    }
    return @alignCast(pointer[0..@intCast(count)]);
}
pub export fn slopifc_semantic_query(context: ?*Context, ids: ?[*]align(1) const u64, count: u64, include_type: u32, out: ?*?*Result) u32 {
    const output = out orelse return fail(1, "null result output");
    output.* = null;
    const query = context orelse return fail(1, "null semantic context");
    const selected = selection(ids, count, include_type) catch return 1;
    var batch = query.query(a, selected, .{ .include_type = include_type == 1 }) catch |err| return failure(err);
    defer batch.deinit();
    const result = a.create(Result) catch return failure(error.OutOfMemory);
    result.* = .{ .json = wire.owned(a, &batch) catch |err| {
        a.destroy(result);
        return failure(err);
    } };
    output.* = result;
    return success();
}
fn requested(context: *const anyopaque) bool {
    const token: *const Cancellation = @ptrCast(@alignCast(context));
    return token.load(.acquire) != 0;
}
fn poller(token: ?*Cancellation) binary.Poll {
    return if (token) |t| .{ .context = t, .requested = requested } else null;
}
/// The same selection as slopifc_semantic_query, encoded as binary format 1.
/// A nullable token is polled between products; a cancelled query returns 7
/// and publishes no result.
pub export fn slopifc_semantic_query_binary(context: ?*Context, ids: ?[*]align(1) const u64, count: u64, include_type: u32, token: ?*Cancellation, out: ?*?*Result) u32 {
    const output = out orelse return fail(1, "null result output");
    output.* = null;
    const query = context orelse return fail(1, "null semantic context");
    const selected = selection(ids, count, include_type) catch return 1;
    const poll = poller(token);
    var batch = query.queryCancellable(a, selected, .{ .include_type = include_type == 1 }, poll) catch |err| return failure(err);
    defer batch.deinit();
    const result = a.create(Result) catch return failure(error.OutOfMemory);
    result.* = .{ .binary = binary.owned(a, &batch, poll) catch |err| {
        a.destroy(result);
        return failure(err);
    } };
    output.* = result;
    return success();
}
/// Copies a result's JSON or binary span to the outputs; the span lasts until result close.
fn span(result: ?*const Result, comptime kind: std.meta.Tag(Result), out_pointer: ?*?[*]const u8, out_length: ?*u64) u32 {
    // Clear every supplied output even when another argument is invalid.
    if (out_pointer) |output| output.* = null;
    if (out_length) |output| output.* = 0;
    const name = if (kind == .json) "JSON" else "binary";
    const pointer = out_pointer orelse return fail(1, "null " ++ name ++ " pointer output");
    const length = out_length orelse return fail(1, "null " ++ name ++ " length output");
    const value = result orelse return fail(1, "null semantic result");
    if (value.* != kind) return fail(1, "not a " ++ name ++ " semantic result");
    const bytes = @field(value.*, @tagName(kind));
    pointer.* = bytes.ptr;
    length.* = bytes.len;
    return success();
}
pub export fn slopifc_semantic_json(result: ?*const Result, out_pointer: ?*?[*]const u8, out_length: ?*u64) u32 {
    return span(result, .json, out_pointer, out_length);
}
/// The bytes of a binary result; the span lasts until result close.
pub export fn slopifc_semantic_binary(result: ?*const Result, out_pointer: ?*?[*]const u8, out_length: ?*u64) u32 {
    return span(result, .binary, out_pointer, out_length);
}
pub export fn slopifc_semantic_result_close(result: ?*Result) void {
    if (result) |value| {
        switch (value.*) {
            .json => |bytes| a.free(bytes),
            .binary => |bytes| a.free(bytes),
        }
        a.destroy(value);
    }
}

test "semantic native query validates spans and owns JSON beyond file closure" {
    const file = try File.openBytes(std.testing.allocator, @embedFile("../testing/semantic.ifc.txt"));
    var file_open = true;
    defer if (file_open) file.close();
    var context: ?*Context = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_context_create(null, null, &context));
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_context_create(file, null, &context));
    var context_open = true;
    defer if (context_open) slopifc_semantic_context_close(context);
    var result: ?*Result = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_query(context, null, 1, 1, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_query(context, null, std.math.maxInt(u64), 1, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_query(context, null, 0, 2, &result));
    try std.testing.expect(result == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_query(context, null, 0, 1, &result));
    slopifc_semantic_result_close(result);
    const ids = [_]u64{ std.math.maxInt(u64), 999, std.math.maxInt(u64) };
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_query(context, &ids, ids.len, 1, &result));
    defer slopifc_semantic_result_close(result);
    slopifc_semantic_context_close(context);
    context_open = false;
    file.close();
    file_open = false;
    var pointer: ?[*]const u8 = null;
    var length: u64 = 0;
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_json(result, &pointer, &length));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, pointer.?[0..@intCast(length)], .{});
    defer parsed.deinit();
    const products = parsed.value.object.get("products").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), products.len);
    try std.testing.expectEqualStrings("18446744073709551615", products[0].object.get("express_id").?.string);
    try std.testing.expectEqualStrings("missing", products[1].object.get("status").?.string);
    try std.testing.expectEqual(@as(usize, 4), products[0].object.get("assignments").?.array.items.len);
}

test "semantic native binary query: validation, cancellation and ownership" {
    const file = try File.openBytes(std.testing.allocator, @embedFile("../testing/semantic.ifc.txt"));
    var file_open = true;
    defer if (file_open) file.close();
    var context: ?*Context = null;
    var token = Cancellation.init(1);
    try std.testing.expectEqual(@as(u32, 7), slopifc_semantic_context_create(file, &token, &context));
    try std.testing.expect(context == null);
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_context_create(file, null, &context));
    var context_open = true;
    defer if (context_open) slopifc_semantic_context_close(context);
    var result: ?*Result = null;
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_query_binary(context, null, 1, 1, null, &result));
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_query_binary(context, null, 0, 2, null, &result));
    const ids = [_]u64{ std.math.maxInt(u64), 999 };
    try std.testing.expectEqual(@as(u32, 7), slopifc_semantic_query_binary(context, &ids, ids.len, 1, &token, &result));
    try std.testing.expect(result == null);
    token.store(0, .release);
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_query_binary(context, &ids, ids.len, 1, &token, &result));
    defer slopifc_semantic_result_close(result);
    var pointer: ?[*]const u8 = null;
    var length: u64 = 0;
    // A binary result has no JSON span and the reverse.
    try std.testing.expectEqual(@as(u32, 1), slopifc_semantic_json(result, &pointer, &length));
    slopifc_semantic_context_close(context);
    context_open = false;
    file.close();
    file_open = false;
    try std.testing.expectEqual(@as(u32, 0), slopifc_semantic_binary(result, &pointer, &length));
    const bytes = pointer.?[0..@intCast(length)];
    const header = std.mem.bytesToValue(binary.Header, bytes[0..@sizeOf(binary.Header)]);
    try std.testing.expectEqualStrings("SLSB", &header.magic);
    try std.testing.expectEqual(@as(u32, 2), header.products);
}

test "a semantic query polls before each product" {
    const Countdown = struct {
        left: u32,
        fn poll(context: *const anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            if (self.left == 0) return true;
            self.left -= 1;
            return false;
        }
    };
    const file = try File.openBytes(std.testing.allocator, @embedFile("../testing/semantic.ifc.txt"));
    defer file.close();
    var context = try q.Context.initRecords(std.testing.allocator, &file.store, file.idLookup());
    defer context.deinit();
    _ = try context.prepareIndex(null);
    // One poll on entry and one for each distinct ID.
    const ids = [_]u64{ std.math.maxInt(u64), 999, 999, 998 };
    for (0..4) |polls| {
        var countdown: Countdown = .{ .left = @intCast(polls) };
        try std.testing.expectError(error.Cancelled, context.queryCancellable(std.testing.allocator, &ids, .{}, .{ .context = &countdown, .requested = Countdown.poll }));
    }
    var countdown: Countdown = .{ .left = 4 };
    var batch = try context.queryCancellable(std.testing.allocator, &ids, .{}, .{ .context = &countdown, .requested = Countdown.poll });
    defer batch.deinit();
    try std.testing.expectEqual(@as(usize, 3), batch.products.len);
}
