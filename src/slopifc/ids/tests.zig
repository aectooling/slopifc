const std = @import("std");
const nfa = @import("nfa.zig");
const ir = @import("ir.zig");
const pin = @import("../edit/pin.zig");
const core = @import("evaluator.zig").Engine(@import("../ids_support.zig"));

// An empty applicability range selects the committed rows. The program has
// one unconstrained specification and no requirements, for ABI/budget tests.
pub const all_rows = "IDS1" ++ std.mem.asBytes(&[_]u32{ 1, 4, 1, 0, 0, 1 }) ++
    std.mem.asBytes(&[_]u32{ 0, 0, 0, 0, 0, 0, 0, 7, 1, 0xffffffff, 0, 0, 0, 0 });

fn allocationRun(a: std.mem.Allocator, b: *const pin.Borrow) !void {
    const bytes = core.evaluate(a, b, all_rows, .{}) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"verdict\":\"pass\"") != null);
}
test "IDS validates three schema views and releases every allocation on failure" {
    const a = std.testing.allocator;
    inline for (std.enums.values(@import("../schema/metadata.zig").Schema)) |schema| {
        const model = try @import("../edit/pin_test.zig").Model.open(a, @import("../edit/live_validation_test.zig").fixture(schema), 7);
        defer model.deinit();
        const snapshot = try model.acquire();
        defer snapshot.releaseLocked();
        var b = try pin.Borrow.begin(snapshot);
        defer b.end();
        try allocationRun(a, &b);
        if (schema == .ifc4) try @import("../testing/allocation_failures.zig").checkAllAllocationFailures(a, allocationRun, .{&b});
        const limited = try core.evaluate(a, &b, all_rows, .{ .work_budget = 1 });
        defer a.free(limited);
        try std.testing.expect(std.mem.indexOf(u8, limited, "\"stop\":\"work_budget\"") != null);
        const starved = try core.evaluate(a, &b, all_rows, .{ .memory_limit = 100 });
        defer a.free(starved);
        try std.testing.expect(std.mem.indexOf(u8, starved, "\"stop\":\"memory_limit\"") != null);
        var token = std.atomic.Value(u32).init(1);
        const stopped = try core.evaluate(a, &b, all_rows, .{ .control = .{ .cancellation = &token } });
        defer a.free(stopped);
        try std.testing.expect(std.mem.indexOf(u8, stopped, "\"stop\":\"cancelled\"") != null);
    }
}
test "anchored NFA terminates on nullable loops and repeated ambiguous input" {
    const s = [_]nfa.State{ .{ 3, 1, 2, 0 }, .{ 3, 0, 3, 0 }, .{ 0, 0, 0, 0 }, .{ 1, 0, 'a', 'a' } };
    try std.testing.expect(nfa.valid(&s));
    var text: [4097]u8 = @splat('a');
    try std.testing.expect(nfa.matches(&s, text[0..4096]));
    text[4096] = 'b';
    try std.testing.expect(!nfa.matches(&s, &text));
    try std.testing.expect(!nfa.valid(&.{.{ 4, 1, 0, 0 }}));
}
test "decoder rejects truncated headers and excessive counts" {
    try std.testing.expectError(error.InvalidProgram, ir.decode("IDS1"));
    try std.testing.expectError(error.InvalidProgram, ir.decode("IDS1" ++ @as([24]u8, @splat(255))));
}
