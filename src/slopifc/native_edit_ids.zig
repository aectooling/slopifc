const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const core = @import("ids/evaluator.zig").Engine(@import("ids_support.zig"));
fn run(owner: *session.Owner, program: []const u8, options: core.Options) !*session.Result {
    const held = try owner.acquirePin(null);
    defer held.release();
    var borrow = try held.borrow();
    defer borrow.end();
    const bytes = try core.evaluate(session.a, &borrow, program, options);
    errdefer session.a.free(bytes);
    const result = try session.Result.create(7, 0);
    result.bytes = bytes;
    result.view.bytes = .from(bytes);
    return result;
}
pub export fn slopifc_native_ids_evaluate(owner: ?*session.Owner, data: ?[*]const u8, len: u32, max_failures: u32, work: u64, memory: u32, token: ?*session.Cancellation, out: ?*?*session.Result, err_out: ?*?*abi.Error) abi.Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    if (owner == null or data == null) return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = run(owner.?, data.?[0..len], .{ .work_budget = work, .memory_limit = memory, .max_failures = max_failures, .control = .{ .cancellation = if (token) |t| &t.requested else null } }) catch |e| return abi.fail(err_out, e, .{});
    return .ok;
}

test "native IDS evaluate honours budgets and cancellation and refuses malformed programs" {
    const eq = std.testing.expectEqual;
    const program = @import("ids/tests.zig").all_rows;
    const source = "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n" ++
        "#1=IFCWALL('0123456789ABCDEFGHIJKL',$,'W',$,$,$,$,$,.NOTDEFINED.);\nENDSEC;\nEND-ISO-10303-21;\n";
    var owner: ?*session.Owner = null;
    try eq(abi.Status.ok, abi.slopifc_native_edit_open_bytes(source.ptr, source.len, null, &owner, null));
    defer {
        abi.slopifc_native_edit_close(owner);
        abi.slopifc_native_edit_release(owner);
    }
    var result: ?*session.Result = null;
    try eq(abi.Status.ok, slopifc_native_ids_evaluate(owner, program.ptr, program.len, 0, 10_000, 1 << 20, null, &result, null));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"verdict\":\"pass\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"applicableCount\":1") != null);
    result.?.release();

    try eq(abi.Status.ok, slopifc_native_ids_evaluate(owner, program.ptr, program.len, 0, 1, 1 << 20, null, &result, null));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"stop\":\"work_budget\"") != null);
    result.?.release();

    var token: session.Cancellation = .{};
    token.requested.store(1, .release);
    try eq(abi.Status.ok, slopifc_native_ids_evaluate(owner, program.ptr, program.len, 0, 10_000, 1 << 20, &token, &result, null));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"stop\":\"cancelled\"") != null);
    result.?.release();

    const broken = "IDS1\x01";
    try std.testing.expect(slopifc_native_ids_evaluate(owner, broken, broken.len, 0, 10_000, 1 << 20, null, &result, null) != .ok);
    try std.testing.expect(result == null);
    try eq(abi.Status.invalid_argument, slopifc_native_ids_evaluate(null, program.ptr, program.len, 0, 10_000, 1 << 20, null, &result, null));
}
