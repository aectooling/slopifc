//! Record truth over retained overlay handles. Never scans untouched base rows.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const edit = cold_host.overlay;
const writer = cold_host.writer;
pub const Baseline = enum(u32) { original = 0, saved = 1 };

fn integer(comptime T: type, out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(allocator, &bytes);
}
fn text(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: ?[]const u8) !void {
    try integer(u32, out, allocator, if (value) |v| @intCast(v.len) else std.math.maxInt(u32));
    if (value) |v| try out.appendSlice(allocator, v);
}
pub fn statement(bytes: []const u8) ![]const u8 {
    return std.mem.trim(u8, bytes[0..try writer.statementEnd(bytes)], " \t\r\n");
}
fn body(o: *const edit.EditOverlay, base: edit.Base, state: edit.State) !?[]const u8 {
    return if (state == .record) try statement(o.bytes(base, state.record)) else null;
}
fn same(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}
fn attribute(raw: ?[]const u8, index: u32) ?[]const u8 {
    return if (raw) |bytes| edit.EditOverlay.attr(bytes, index) else null;
}
fn row(out: *std.ArrayList(u8), allocator: std.mem.Allocator, o: *const edit.EditOverlay, base: edit.Base, slot: u32, baseline: Baseline) !bool {
    const previous = if (baseline == .saved) o.savedState(base, slot) else if (slot < o.base_rows) edit.EditOverlay.original(base, slot) else edit.State.inactive;
    const a = try body(o, base, previous);
    const b = try body(o, base, o.state(base, slot));
    if (same(a, b)) return false;
    try integer(u64, out, allocator, o.idAt(base, slot));
    try integer(u32, out, allocator, if (a == null) 1 else if (b == null) 2 else 0);
    try integer(u32, out, allocator, @intFromBool(o.geometryChanged(base, previous, o.state(base, slot))));
    try text(out, allocator, a);
    try text(out, allocator, b);
    const count_offset = out.items.len;
    try integer(u32, out, allocator, 0);
    var count: u32 = 0;
    const length = @max(if (a) |v| edit.EditOverlay.attrCount(v) else 0, if (b) |v| edit.EditOverlay.attrCount(v) else 0);
    for (0..length) |index| {
        const old = attribute(a, @intCast(index));
        const new = attribute(b, @intCast(index));
        if (same(old, new)) continue;
        try integer(u32, out, allocator, @intCast(index));
        try text(out, allocator, old);
        try text(out, allocator, new);
        count += 1;
    }
    std.mem.writeInt(u32, out.items[count_offset..][0..4], count, .little);
    return true;
}
/// v1 wire: version,u32 count,u64 revision,u64 baseline revision, then records.
/// Record: u64 ID,u32 kind,u32 geometry-affecting flag,nullable length-prefixed UTF8 old/new statements,
/// u32 attribute count followed by u32 index and nullable UTF8 old/new tokens.
/// v2 adds a u32 header-changed flag before the records. Emit v1 for row-only diffs.
pub fn encode(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*const edit.EditOverlay, baseline: Baseline) ![]u8 {
    const header_changed = if (overlay) |o| o.headerChanged(base, if (baseline == .saved) o.saved_header else null) else false;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try integer(u32, &out, allocator, if (header_changed) 2 else 1);
    try integer(u32, &out, allocator, 0);
    try integer(u64, &out, allocator, if (overlay) |o| o.revision else 0);
    try integer(u64, &out, allocator, if (overlay) |o| if (baseline == .saved) o.saved_revision else 0 else 0);
    if (header_changed) try integer(u32, &out, allocator, 1);
    var count: u32 = 0;
    if (overlay) |o| {
        if (o.pending != null) return error.TransactionActive;
        var touched = o.touched_map.keyIterator();
        while (touched.next()) |slot| if (try row(&out, allocator, o, base, slot.*, baseline)) {
            count += 1;
        };
        // Appended slots keep stable IDs even after undo or branch abandonment.
        for (o.base_rows..o.slotHighWater()) |slot| if (try row(&out, allocator, o, base, @intCast(slot), baseline)) {
            count += 1;
        };
    }
    std.mem.writeInt(u32, out.items[4..8], count, .little);
    return out.toOwnedSlice(allocator);
}
