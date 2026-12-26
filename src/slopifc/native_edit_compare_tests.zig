const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const views = @import("native_edit_view.zig");
const compare = @import("native_edit_compare.zig");
const fixture = @import("edit/compare_test.zig");
const eq = std.testing.expectEqual;
const expect = std.testing.expect;
const strings = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const Owner = session.Owner;
const Result = session.Result;
fn open(bytes: []const u8) !*Owner {
    var owner: ?*Owner = null;
    try eq(.ok, abi.slopifc_native_edit_open_bytes(bytes.ptr, bytes.len, null, &owner, null));
    return owner.?;
}

fn close(owner: *Owner) void {
    abi.slopifc_native_edit_close(owner);
    abi.slopifc_native_edit_release(owner);
}

fn pin(owner: *Owner, selector: *const views.Selector) !*views.View {
    var handle: ?*views.View = null;
    try eq(.ok, views.slopifc_native_edit_view_acquire(owner, selector, &handle, null));
    return handle.?;
}

fn run(from: *const views.View, to: *const views.View, request: compare.CompareRequest) !*Result {
    var result: ?*Result = null;
    try eq(.ok, compare.slopifc_native_edit_compare_views(from, to, &request, null, &result, null));
    return result.?;
}

fn page(job: *Result, request: compare.wire.PageRequestV1, cursor: ?*const compare.Cursor, next: *compare.Cursor) !*Result {
    var result: ?*Result = null;
    try eq(.ok, compare.slopifc_native_edit_compare_page(job, &request, cursor, next, &result, null));
    try eq(@as(u32, 7), result.?.view.kind);
    return result.?;
}

fn content(job: *Result, rows: u32) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try output.writer.writeAll(job.compare_content);
    for ([_]u32{ 1, 2 }) |kind| {
        var continuation: ?compare.Cursor = null;
        var next: compare.Cursor = .{};
        while (true) {
            const result = try page(job, .{ .kind = kind, .rows = rows }, if (continuation) |*value| value else null, &next);
            defer result.release();
            const end = std.mem.lastIndexOf(u8, result.bytes, ",\"next\":").?;
            try output.writer.writeByte('\n');
            try output.writer.writeAll(result.bytes[0..end]);
            if (result.view.final != 0) {
                try eq(compare.Cursor{}, next);
                break;
            }
            continuation = next;
        }
    }
    return output.toOwnedSlice();
}

test "C3 native golden, typed summary, wrong-job filter and corrupted cursors" {
    const source = try fixture.goldenPair(a);
    defer for (source) |bytes| a.free(bytes);
    const left = try open(source[0]);
    defer close(left);
    const right = try open(source[1]);
    defer close(right);
    const before = try pin(left, &.{ .kind = views.selector_opened });
    defer views.release(before);
    const after = try pin(right, &.{ .kind = views.selector_opened });
    defer views.release(after);
    const job = try run(before, after, .{});
    defer job.release();
    try eq(@as(u32, 11), job.view.kind);
    var typed: compare.ResultView = undefined;
    try eq(.ok, compare.slopifc_native_edit_result_compare_view(job, &typed, @sizeOf(compare.ResultView)));
    try eq(@as(u32, 0), typed.flags);
    try strings(job.bytes, try typed.summary.slice());
    const actual = try content(job, 2);
    defer a.free(actual);
    try strings(fixture.golden_v1, actual);
    const other = try run(before, after, .{});
    defer other.release();
    var next: compare.Cursor = .{};
    const first = try page(job, .{ .rows = 1 }, null, &next);
    defer first.release();
    try expect(first.view.final == 0);
    var out: ?*Result = null;
    try eq(.invalid_cursor, compare.slopifc_native_edit_compare_page(other, &.{ .rows = 1 }, &next, null, &out, null));
    try eq(.invalid_cursor, compare.slopifc_native_edit_compare_page(job, &.{ .rows = 1, .section = 0 }, &next, null, &out, null));
    var bad = next;
    bad.bytes[10] ^= 1;
    try eq(.invalid_cursor, compare.slopifc_native_edit_compare_page(job, &.{}, &bad, null, &out, null));
    var next2: compare.Cursor = .{};
    const second = try page(job, .{ .rows = 1 }, &next, &next2);
    defer second.release();
    const replay = try page(job, .{ .rows = 1 }, &next, &next2);
    defer replay.release();
    try strings(second.bytes, replay.bytes);

    // Ungrouped job rejects groups page (kind = 3).
    try eq(.invalid_argument, compare.slopifc_native_edit_compare_page(job, &.{ .kind = 3 }, null, null, &out, null));
}

test "C3 native compare grouping (#343): same_change pages, cursors, and filters" {
    const source = try fixture.goldenPair(a);
    defer for (source) |bytes| a.free(bytes);
    const left = try open(source[0]);
    defer close(left);
    const right = try open(source[1]);
    defer close(right);
    const before = try pin(left, &.{ .kind = views.selector_opened });
    defer views.release(before);
    const after = try pin(right, &.{ .kind = views.selector_opened });
    defer views.release(after);

    var req: compare.CompareRequest = .{};
    req.base.flags = compare.wire.flag_group_same_change;
    const job = try run(before, after, req);
    defer job.release();

    try expect(std.mem.indexOf(u8, job.compare_content, "\"group\":\"same_change\"") != null);
    // In goldenPair, 2 walls share the exact same Pset_WallCommon.FireRating change (EI60 -> EI90),
    // so 11 entries collapse into 10 groups.
    try expect(std.mem.indexOf(u8, job.compare_content, "\"groups\":10") != null);

    var next: compare.Cursor = .{};
    const p1 = try page(job, .{ .kind = 3, .rows = 2 }, null, &next);
    defer p1.release();
    try expect(p1.view.final == 0);
    try expect(std.mem.indexOf(u8, p1.bytes, "\"page\":\"groups\"") != null);
    try expect(std.mem.indexOf(u8, p1.bytes, "\"total\":10") != null);
    // First group has count 2 (FireRating EI60 -> EI90 on 2 walls).
    try expect(std.mem.indexOf(u8, p1.bytes, "\"count\":2") != null);

    // Passing a groups cursor to an entries page must fail with invalid_cursor.
    var out: ?*Result = null;
    try eq(.invalid_cursor, compare.slopifc_native_edit_compare_page(job, &.{ .kind = 1, .rows = 2 }, &next, null, &out, null));

    // Product/status filters are rejected on groups pages.
    try eq(.invalid_argument, compare.slopifc_native_edit_compare_page(job, &.{ .kind = 3, .status = 0 }, null, null, &out, null));

    // Section filter works on groups pages (property section = 2).
    var next_prop: compare.Cursor = .{};
    const prop_page = try page(job, .{ .kind = 3, .section = 2, .rows = 10 }, null, &next_prop);
    defer prop_page.release();
    try expect(prop_page.view.final != 0);
    try expect(std.mem.indexOf(u8, prop_page.bytes, "\"total\":1") != null);
}
