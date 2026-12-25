const std = @import("std");
const merge = @import("merge.zig");
const pin = @import("pin.zig");
const Model = @import("pin_test.zig").Model;
const a = std.testing.allocator;
const eq = std.testing.expectEqual;
const expect = std.testing.expect;

pub const target = @embedFile("fixtures/merge-target.ifc.txt");
pub const donor = @embedFile("fixtures/merge-donor.ifc.txt");

const Pair = struct {
    target_model: *Model,
    donor_model: *Model,
    target_pin: *pin.Snapshot,
    donor_pin: *pin.Snapshot,
    left: pin.Borrow,
    right: pin.Borrow,

    fn open(left: []const u8, right: []const u8) !Pair {
        const target_model = try Model.openWithExtensions(a, left, 1);
        errdefer target_model.deinit();
        const donor_model = try Model.openWithExtensions(a, right, 2);
        errdefer donor_model.deinit();
        const target_pin = try pin.acquire(target_model.host(), null);
        errdefer target_pin.releaseLocked();
        const donor_pin = try pin.acquire(donor_model.host(), null);
        errdefer donor_pin.releaseLocked();
        var base = try pin.Borrow.begin(target_pin);
        errdefer base.end();
        return .{
            .target_model = target_model,
            .donor_model = donor_model,
            .target_pin = target_pin,
            .donor_pin = donor_pin,
            .left = base,
            .right = try pin.Borrow.begin(donor_pin),
        };
    }

    fn deinit(self: *Pair) void {
        self.right.end();
        self.left.end();
        self.donor_pin.releaseLocked();
        self.target_pin.releaseLocked();
        self.donor_model.deinit();
        self.target_model.deinit();
    }
};

fn output(pair: *Pair, plan: *const merge.Plan, donor_input: merge.Source) ![]u8 {
    var pull = try merge.Pull.init(plan, &pair.left, donor_input, .{});
    defer pull.deinit();
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var buffer: [47]u8 = undefined;
    while (try pull.next(&buffer)) |bytes| {
        try result.appendSlice(a, bytes);
        try pull.accept();
    }
    const receipt = try pull.result();
    var hash: [32]u8 = undefined;
    std.crypto.hash.blake2.Blake2s256.hash(result.items, &hash, .{});
    try eq(hash, receipt.digest);
    try eq(result.items.len, receipt.emitted_bytes);
    return result.toOwnedSlice(a);
}

test "merge joins compatible spatial anchors and rewrites only actual donor tokens" {
    const extra = "#29=IFCPROPERTYSINGLEVALUE('Binary',$,IFCBINARY(\"0ABCD\"),$);\n";
    const with_binary = try std.mem.replaceOwned(u8, a, donor, "#22=", extra ++ "#22=");
    defer a.free(with_binary);
    var pair = try Pair.open(target, with_binary);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{}, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    try eq(pair.right.count(), plan.mappings.items.len);
    const high = 9007199254740993;
    const wall = for (plan.mappings.items) |item| {
        if (item.donor == high) break item.target;
    } else return error.TestUnexpectedResult;
    try expect(wall > high);
    try eq(@as(usize, 3), plan.mappingPage(1, 3).len);
    const bytes = try output(&pair, &plan, source);
    defer a.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "IFCLABEL('quoted #1')") != null);
    try expect(std.mem.indexOf(u8, bytes, "/* #6 */") != null);
    try expect(std.mem.indexOf(u8, bytes, "IFCBINARY(\"0ABCD\")") != null);

    const reopened = try Model.open(a, bytes, 3);
    defer reopened.deinit();
    const snapshot = try pin.acquire(reopened.host(), null);
    defer snapshot.releaseLocked();
    var view = try pin.Borrow.begin(snapshot);
    defer view.end();
    try eq(plan.summary.output_rows, view.count());
    try eq(@as(u32, 1), plan.patches.count());
    var rows = pair.left.rows();
    while (try rows.next()) |row| {
        if (row.id == 18) continue;
        try std.testing.expectEqualStrings(try pair.left.statement(row), try view.statement(view.byId(row.id).?));
    }
    var projects = view.rowsOfType(view.schema().entityIndex("IFCPROJECT").?, false);
    try eq(@as(u64, 6), (try projects.next()).?.id);
    try eq(null, try projects.next());
    const members = try std.fmt.allocPrint(a, "(#{d},#{d})", .{ high, wall });
    defer a.free(members);
    try std.testing.expectEqualStrings(members, view.attribute(view.byId(18).?, 4).?);
    const placement = (try view.value(view.byId(wall).?, &.{5})).ref;
    try eq(@as(u64, 15), (try view.value(view.byId(placement).?, &.{0})).ref);

    var relay: merge.Relay = .{ .stamp = pair.right.stamp(), .schema = pair.right.schema(), .bom = false };
    defer relay.deinit(a);
    var donor_rows = pair.right.rows();
    while (try donor_rows.next()) |row| {
        const statement = try a.dupe(u8, try pair.right.statement(row));
        errdefer a.free(statement);
        try relay.add(a, statement);
    }
    const relayed: merge.Source = .{ .relay = &relay };
    var paired = try merge.planMerge(a, &pair.left, relayed, .{}, .{});
    defer paired.deinit();
    const replay = try output(&pair, &paired, relayed);
    defer a.free(replay);
    try std.testing.expectEqualStrings(bytes, replay);
}

test "merge decodes wrapped GlobalIds and context strings (#163)" {
    const with_wrapped_ctx = try std.mem.replaceOwned(u8, a, donor, "'Model'", "'Mo\ndel'");
    defer a.free(with_wrapped_ctx);
    const with_wrapped_site = try std.mem.replaceOwned(u8, a, with_wrapped_ctx, "'0000000000000000000007'", "'0000000000\r\n000000000007'");
    defer a.free(with_wrapped_site);
    const with_wrapped_wall = try std.mem.replaceOwned(u8, a, with_wrapped_site, "'1000000000000000000017'", "'1000000000\\N\\000000000017'");
    defer a.free(with_wrapped_wall);

    var pair = try Pair.open(target, with_wrapped_wall);
    defer pair.deinit();
    const source: merge.Source = .{ .pinned = &pair.right };
    var plan = try merge.planMerge(a, &pair.left, source, .{}, .{});
    defer plan.deinit();
    try eq(null, plan.conflict);
    const bytes = try output(&pair, &plan, source);
    defer a.free(bytes);
    const reopened = try Model.open(a, bytes, 4);
    defer reopened.deinit();
}
