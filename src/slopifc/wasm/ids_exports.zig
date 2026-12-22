const std = @import("std");
const core = @import("../ids/evaluator.zig").Engine(@import("../ids_support.zig"));
const compare = @import("compare_exports.zig");
const pin = @import("../edit/pin.zig");
const types = @import("types.zig");
const mem = @import("memory.zig");
const a = @import("page_heap.zig").allocator;
var report: []u8 = &.{};
pub export fn slopifc_wasm_edit_ids_abi_version() u32 {
    return 1;
}
pub export fn slopifc_wasm_edit_ids_last_error(out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid IDS error span")) |status| return status;
    return compare.slopifc_wasm_edit_compare_last_error(out);
}
/// Output span stays valid until the next evaluation in this instance.
pub export fn slopifc_wasm_edit_ids_evaluate_view(handle: u32, view: u32, ptr: [*]const u8, len: u32, max_failures: u32, work: u64, memory: u32, out: *align(1) types.Span) i32 {
    @branchHint(.cold);
    if (mem.validateOutput(types.Span, out, "invalid IDS report span")) |status| return status;
    if (!mem.validSlice(u8, ptr, len)) return mem.fail(.invalid_argument, "invalid IDS input span", .{});
    out.* = .{};
    a.free(report);
    report = &.{};
    const hold = compare.bind(handle, .{ .kind = compare.endpoint_view, .id = view }) catch |e| return mem.fail(.invalid_argument, "ids: {s}", .{@errorName(e)});
    defer hold.release();
    var b = pin.Borrow.begin(hold.snapshot()) catch return mem.fail(.invalid_argument, "ids: closed model", .{});
    defer b.end();
    report = core.evaluate(a, &b, ptr[0..len], .{ .max_failures = max_failures, .work_budget = work, .memory_limit = memory, .control = .{ .poll = .{ .context = &handle, .requested = compare.hostCancelled } } }) catch |e| return mem.fail(.invalid_argument, "ids: {s}", .{@errorName(e)});
    out.* = types.Span.of(report);
    return types.ok;
}
