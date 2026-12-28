const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const Extra = @import("native_edit_helpers.zig").Extra;
const bodies = @import("edit/replace_bodies.zig");

pub fn stage(model: *session.Owner, products: ?[*]const u64, items: ?[*]const u64, styles: ?[*]const u64, count: u64, context: *abi.Context) !*session.Result {
    if (count == 0 or count > std.math.maxInt(usize) / @sizeOf(u64) or products == null or items == null) return error.InvalidColumns;
    for ([_]?[*]const u64{ products, items, styles }) |column| {
        if (@intFromPtr(column) % @alignOf(u64) != 0) return error.InvalidColumns;
    }
    const n: usize = @intCast(count);
    var arena = std.heap.ArenaAllocator.init(model.budget.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const o = &model.overlay;
    const start = o.pending.?.changes.items.len;
    try bodies.stage(&.{ .o = o, .base = model.base(), .a = a }, products.?[0..n], items.?[0..n], if (styles) |s| s[0..n] else null, &context.request_index);
    const result = try session.Result.create(2, 0);
    errdefer result.release();
    const extra = try Extra.create();
    result.helper = extra;
    var removed: std.ArrayList(u64) = .empty;
    for (o.pending.?.changes.items[start..]) |change| {
        if (change.operation == .delete) try removed.append(a, change.entity);
    }
    const bytes = @sizeOf(session.Result) + @sizeOf(Extra) + removed.items.len * @sizeOf(u64);
    try model.budget.charge(bytes);
    defer model.budget.discharge(bytes);
    extra.removed = try session.a.dupe(u64, removed.items);
    std.mem.sortUnstable(u64, extra.removed, {}, std.sort.asc(u64));
    extra.finish();
    return result;
}
