const std = @import("std");
const t = std.testing;
const tr = @import("transform.zig");
const pin = @import("pin.zig");
const Model = @import("pin_test.zig").Model;
const a = t.allocator;

const fixture = @embedFile("fixtures/transform-ifc4.ifc.txt");

fn emit(plan: *const tr.Plan, input: *const pin.Borrow, allocator: std.mem.Allocator) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var pull = try tr.Pull.init(plan, input, .{});
    var chunk: [31]u8 = undefined;
    while (try pull.next(&chunk)) |bytes| {
        try output.appendSlice(allocator, bytes);
        try pull.accept();
    }
    const result = try pull.result();
    try t.expectEqual(output.items.len, result.emitted_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.blake2.Blake2s256.hash(output.items, &digest, .{});
    try t.expectEqual(digest, result.digest);
    return output.toOwnedSlice(allocator);
}

fn expectIDs(bytes: []const u8, present: []const u64, absent: []const u64) !void {
    const reopened = try Model.open(a, bytes, 42);
    defer reopened.deinit();
    const snapshot = try pin.acquire(reopened.host(), null);
    defer snapshot.releaseLocked();
    var view = try pin.Borrow.begin(snapshot);
    defer view.end();
    for (present) |id| try t.expect(view.byId(id) != null);
    for (absent) |id| try t.expect(view.byId(id) == null);
}

test "extract trims shared maps, properties, type and material, and checks feature inverses" {
    const owner = try Model.open(a, fixture, 1);
    defer owner.deinit();
    const snapshot = try pin.acquire(owner.host(), null);
    defer snapshot.releaseLocked();
    var input = try pin.Borrow.begin(snapshot);
    defer input.end();

    var plan = try tr.planTransform(a, &input, .{ .extract = .{ .products = &.{15} } }, .{});
    defer plan.deinit();
    try t.expectEqual(null, plan.conflict);
    const bytes = try emit(&plan, &input, a);
    defer a.free(bytes);
    try expectIDs(bytes, &.{ 6, 7, 8, 13, 14, 15, 19, 21, 25, 29, 31, 38, 39, 40, 41, 42, 44, 45, 46, 47, 58, 60 }, &.{ 9, 17, 20, 23, 26, 36, 48, 66 });
    try t.expect(std.mem.indexOf(u8, bytes, "(#15),#39);") != null);
    try t.expect(std.mem.indexOf(u8, bytes, "IFCLABEL('literal #17')") != null);

    var branch = try tr.planTransform(a, &input, .{ .extract = .{ .spatial_branches = &.{8} } }, .{});
    defer branch.deinit();
    try t.expectEqual(null, branch.conflict);
    const subtree = try emit(&branch, &input, a);
    defer a.free(subtree);
    try expectIDs(subtree, &.{ 8, 15, 19, 21, 22, 23, 24, 25, 26 }, &.{ 9, 17, 20 });

    try owner.overlay.begin();
    try owner.overlay.delete(owner.base(), input.byId(25).?.slot);
    _ = try owner.overlay.commit(owner.base());
    const broken = try pin.acquire(owner.host(), null);
    defer broken.releaseLocked();
    var current = try pin.Borrow.begin(broken);
    defer current.end();
    try t.expectError(error.EndpointExpired, tr.Pull.init(&plan, &current, .{}));
    var refused = try tr.planTransform(a, &current, .{ .extract = .{ .products = &.{21} } }, .{});
    defer refused.deinit();
    try t.expectEqual(.missing_required_inverse, refused.conflict.?.kind);
    try t.expectEqual(@as(u64, 21), refused.conflict.?.entity);
    try t.expectEqualStrings("VoidsElements", refused.conflict.?.role);
    try t.expectError(error.TransformConflict, tr.Pull.init(&refused, &current, .{}));
}
