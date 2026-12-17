//! WASM Compare exports reproduce the native golden through a model view and
//! a streamed store.
const std = @import("std");
const t = std.testing;
const c = @import("compare_exports.zig");
const v = @import("view_exports.zig");
const s = @import("session_exports.zig");
const types = @import("types.zig");
const helpers = @import("testing.zig");
const memory = @import("memory.zig");
const compare_test = @import("../edit/compare_test.zig");

const nonce: u64 = 0xc1b_5eed;

fn bytesOf(span: types.Span) []const u8 {
    if (span.len == 0) return "";
    const ptr: [*]const u8 = @ptrFromInt(memory.addressOf(span.ptr));
    return ptr[0..span.len];
}

fn openStore(source: []const u8, limit: u64) !c.StoreInfoV1 {
    var offset: u32 = 0;
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_source_alloc(@intCast(source.len), &offset));
    const ptr: [*]u8 = @ptrFromInt(memory.addressOf(offset));
    @memcpy(ptr[0..source.len], source);
    var info: c.StoreInfoV1 = .{};
    const status = c.slopifc_wasm_edit_compare_store_open(ptr, @intCast(source.len), nonce, limit, &info);
    if (status != types.ok) return error.StoreRefused;
    return info;
}

fn openedView(handle: u32) !u32 {
    var id: u32 = 0;
    try t.expectEqual(types.ok, v.slopifc_wasm_edit_view_acquire(handle, v.acquire_opened, 0, 0, 0, nonce, &id));
    return id;
}

fn run(handle: u32, request: c.RequestV1) !u32 {
    var job: u32 = 0;
    const status = c.slopifc_wasm_edit_compare_run(handle, &request, &job);
    if (status != types.ok) return error.RunRefused;
    return job;
}

/// The golden content stream: the content-only summary, then every entries
/// and products page at `rows` rows, each page without its `next` field.
fn content(job: u32, rows: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(t.allocator);
    var span: types.Span = .{};
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_summary(job, 1, &span));
    try out.appendSlice(t.allocator, bytesOf(span));
    for ([_]u32{ 1, 2 }) |kind| {
        var cursor: [128]u8 = undefined;
        var cursor_len: u32 = 0;
        while (true) {
            const request: c.PageRequestV1 = .{ .kind = kind, .rows = rows };
            const status = c.slopifc_wasm_edit_compare_page(job, &request, &cursor, cursor_len, &span);
            if (status != types.ok) {
                var message: types.Span = .{};
                _ = s.slopifc_wasm_last_error(&message);
                std.debug.print("page failed: {s}\n", .{bytesOf(message)});
                return error.PageFailed;
            }
            const page = bytesOf(span);
            const at = std.mem.lastIndexOf(u8, page, ",\"next\":").?;
            try out.append(t.allocator, '\n');
            try out.appendSlice(t.allocator, page[0..at]);
            const rest = page[at + ",\"next\":".len ..];
            if (std.mem.startsWith(u8, rest, "null")) break;
            const hex = rest[1..std.mem.indexOfScalarPos(u8, rest, 1, '"').?];
            @memcpy(cursor[0..hex.len], hex);
            cursor_len = @intCast(hex.len);
        }
    }
    return out.toOwnedSlice(t.allocator);
}

fn stats() c.StatsV1 {
    var out: c.StatsV1 = .{};
    _ = c.slopifc_wasm_edit_compare_stats(&out);
    return out;
}

test "compare exports reproduce the native golden v1 through a model view and a streamed store" {
    const pair = try compare_test.goldenPair(t.allocator);
    defer for (pair) |bytes| t.allocator.free(bytes);
    const handle = try helpers.openTestModel(pair[0]);
    defer _ = s.slopifc_wasm_close(handle);
    defer _ = c.slopifc_wasm_edit_compare_reset();
    const store = try openStore(pair[1], 0);
    try t.expect(store.id != 0 and store.owner != 0);
    try t.expectEqual(@as(u64, 60), store.live_rows);
    try t.expectEqualStrings("IFC4", std.mem.sliceTo(&store.schema, 0));
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pair[1], &expected_digest, .{});
    try t.expectEqualSlices(u8, &expected_digest, &store.digest);

    const view = try openedView(handle);
    const job = try run(handle, .{ .from = .{ .kind = c.endpoint_view, .id = view }, .to = .{ .kind = c.endpoint_store, .id = store.id } });
    const text = try content(job, 2);
    defer t.allocator.free(text);
    try t.expectEqualStrings(compare_test.golden_v1, text);

    var info: c.JobInfoV1 = .{};
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_job_info(job, &info));
    try t.expect(info.peak_bytes >= info.retained_bytes and info.retained_bytes > 0);
    try t.expect(info.entries > 0);

    // The full summary names both endpoints and their digests.
    var span: types.Span = .{};
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_summary(job, 0, &span));
    try t.expect(std.mem.indexOf(u8, bytesOf(span), "\"execution\"") != null);

    // A bound cursor from another kind or a forged one is refused.
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 1, .rows = 1 }, null, 0, &span));
    const page = bytesOf(span);
    const at = std.mem.indexOf(u8, page, "\"next\":\"").? + 8;
    var cursor: [128]u8 = undefined;
    @memcpy(&cursor, page[at..][0..128]);
    try t.expectEqual(@backingInt(types.Status.invalid_argument), c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 2, .rows = 1 }, &cursor, 128, &span));
    try helpers.expectLastError("compare: InvalidCursor");
    cursor[0] ^= 1;
    try t.expectEqual(@backingInt(types.Status.invalid_argument), c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 1, .rows = 1 }, &cursor, 128, &span));
    // The shared wire validation (C3's `wire.page`): an id filter needs a
    // side, and only -1 means "no filter" (native refuses the same requests).
    try t.expectEqual(@backingInt(types.Status.invalid_argument), c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 1, .id = 110 }, null, 0, &span));
    try t.expectEqual(@backingInt(types.Status.invalid_argument), c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 1, .section = -2 }, null, 0, &span));
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_page(job, &.{ .kind = 1, .side = 0, .id = 110 }, null, 0, &span));

    // Raw value chunks come from the leased endpoint.
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_value(job, 1, 1110, 2, 0, 64, &span));
    try t.expectEqualStrings("'Renamed'", bytesOf(span));

    // Closing the store refuses later reads; release returns its memory.
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_store_close(store.id));
    try t.expectEqual(@as(u32, 1), stats().stores);
    try t.expectEqual(@backingInt(types.Status.invalid_state), c.slopifc_wasm_edit_compare_summary(job, 1, &span));
    try helpers.expectLastError("compare: ClosedModel");
    try t.expectEqual(types.ok, c.slopifc_wasm_edit_compare_release(job));
    try t.expectEqual(@as(u32, 0), stats().stores);
    try t.expectEqual(@as(u32, 0), stats().jobs);
    try t.expectEqual(@as(u64, 0), stats().job_bytes);
}
