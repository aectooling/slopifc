//! Owned adapter storage for the allocation-free core geometry report.
const std = @import("std");
pub const diagnostics = @import("geom/diagnostics.zig");

pub const Owned = struct {
    allocator: std.mem.Allocator,
    report: diagnostics.Report,
    json_bytes: ?[]u8 = null,

    pub fn create(allocator: std.mem.Allocator, mode: diagnostics.Mode, capacity: usize) !*Owned {
        const self = try allocator.create(Owned);
        errdefer allocator.destroy(self);
        const records = try allocator.alloc(diagnostics.Record, capacity);
        self.* = .{ .allocator = allocator, .report = .{ .mode = mode, .records = records } };
        return self;
    }
    pub fn destroy(self: *Owned) void {
        const allocator = self.allocator;
        if (self.json_bytes) |bytes| allocator.free(bytes);
        allocator.free(self.report.records);
        allocator.destroy(self);
    }
    /// Call after preparation. WASM calls this before sealing, never in a getter.
    pub fn json(self: *Owned) ![]const u8 {
        if (self.json_bytes) |bytes| return bytes;
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        writeJson(&output.writer, &self.report) catch return error.OutOfMemory;
        self.json_bytes = try output.toOwnedSlice();
        return self.json_bytes.?;
    }
};

/// Decimal strings preserve IFC IDs above JavaScript's exact integer range.
fn writeEnumCounts(writer: *std.Io.Writer, comptime Enum: type, values: anytype) !void {
    try writer.writeByte('{');
    inline for (@typeInfo(Enum).@"enum".field_names, 0..) |name, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("\"{s}\":{d}", .{ name, values[i] });
    }
    try writer.writeByte('}');
}

pub fn writeJson(writer: *std.Io.Writer, report: *const diagnostics.Report) !void {
    try writer.print("{{\"version\":2,\"mode\":\"{s}\",\"failure\":", .{@tagName(report.mode)});
    if (report.failure) |reason| try writer.print("\"{s}\"", .{@tagName(reason)}) else try writer.writeAll("null");
    try writer.print(",\"failure_product_id\":\"{d}\",\"failure_item_id\":\"{d}\",\"observed_count\":{d},\"stored_count\":{d},\"truncated\":{s},\"counts\":{{", .{ report.failure_product_id, report.failure_item_id, report.observed_count, report.stored_count, if (report.truncated()) "true" else "false" });
    inline for (.{ "attempted_products", "exported_products", "skipped_products" }, 0..) |name, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("\"{s}\":{d}", .{ name, @field(report.counts, name) });
    }
    try writer.writeAll(",\"products\":");
    try writeEnumCounts(writer, diagnostics.Outcome, report.counts.products);
    try writer.writeAll(",\"reasons\":");
    try writeEnumCounts(writer, diagnostics.Reason, report.counts.reasons);
    try writer.writeAll(",\"origins\":");
    try writeEnumCounts(writer, diagnostics.Origin, report.counts.origins);
    try writer.print(",\"fallback_products\":{d},\"occurrences\":{{", .{report.counts.fallback_products});
    inline for (.{ "attempted_items", "emitted_items", "empty_items", "unsupported_items", "failed_items", "partial_items" }, 0..) |name, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("\"{s}\":{d}", .{ name, @field(report.counts, name) });
    }
    try writer.print(",\"fallback_events\":{d},\"detail_overflow\":{d},\"reasons\":", .{ report.counts.fallback_count, report.counts.detail_overflow });
    try writeEnumCounts(writer, diagnostics.Reason, report.counts.occurrence_reasons);
    try writer.writeAll("}},\"records\":[");
    for (report.details(), 0..) |record, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("{{\"product_id\":\"{d}\",\"item_id\":\"{d}\",\"source_id\":\"{d}\",\"sub_id\":\"{d}\",\"reason\":\"{s}\",\"detail\":\"{s}\",\"origin\":\"{s}\",\"occurrences\":{d}", .{ record.product_id, record.item_id, record.source_id, record.sub_id, @tagName(record.reason), @tagName(record.detail), @tagName(diagnostics.origin(record.reason, record.detail)), record.occurrences });
        if (record.chord_error_metres > 0 and std.math.isFinite(record.chord_error_metres)) {
            try writer.print(",\"chord_error_metres\":{d}", .{record.chord_error_metres});
        }
        if (record.max_deviation_metres > 0 and std.math.isFinite(record.max_deviation_metres)) {
            try writer.print(",\"max_deviation_metres\":{d}", .{record.max_deviation_metres});
        }
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
}

test "owned geometry report preserves u64 IDs, bounded records and JSON lifetime" {
    const a = std.testing.allocator;
    const owned = try Owned.create(a, .strict, 1);
    defer owned.destroy();
    var product = diagnostics.Product{ .report = &owned.report, .id = std.math.maxInt(u64) };
    var issues: diagnostics.Issues = .{};
    issues.add(.unsupported_item);
    product.item(9007199254740993, .unsupported, issues);
    product.item(2, .unsupported, issues);
    try std.testing.expect(product.finish());
    const bytes = try owned.json();
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), object.get("version").?.integer);
    try std.testing.expectEqualStrings("0", object.get("failure_product_id").?.string);
    try std.testing.expectEqualStrings("0", object.get("failure_item_id").?.string);
    try std.testing.expect(!object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 1), object.get("observed_count").?.integer);
    const record = object.get("records").?.array.items[0].object;
    try std.testing.expectEqualStrings("18446744073709551615", record.get("product_id").?.string);
    try std.testing.expectEqualStrings("9007199254740993", record.get("item_id").?.string);
    try std.testing.expectEqualStrings("9007199254740993", record.get("source_id").?.string);
    try std.testing.expectEqualStrings("0", record.get("sub_id").?.string);
    try std.testing.expectEqualStrings("unsupported_type", record.get("detail").?.string);
    try std.testing.expectEqualStrings("engine", record.get("origin").?.string);
    try std.testing.expectEqual(@as(i64, 2), record.get("occurrences").?.integer);
    const counts = object.get("counts").?.object;
    try std.testing.expectEqual(@as(usize, 8), counts.count());
    try std.testing.expect(counts.get("attempted_items") == null);
    try std.testing.expect(counts.get("fallback_count") == null);
    try std.testing.expectEqual(@as(i64, 1), counts.get("reasons").?.object.get("unsupported_item").?.integer);
    try std.testing.expectEqual(@as(i64, 2), counts.get("occurrences").?.object.get("reasons").?.object.get("unsupported_item").?.integer);
    try std.testing.expect((try owned.json()).ptr == bytes.ptr);
}

fn allocationFailureCase(allocator: std.mem.Allocator) !void {
    const owned = try Owned.create(allocator, .best_effort, 2);
    defer owned.destroy();
    _ = try owned.json();
}

test "report allocation and serialization failures release owned storage" {
    try @import("testing/allocation_failures.zig").checkAllAllocationFailures(std.testing.allocator, allocationFailureCase, .{});
}

test "JSON signals sparse detail overflow even when every public record fits" {
    const owned = try Owned.create(std.testing.allocator, .best_effort, 32);
    defer owned.destroy();
    var issues: diagnostics.Issues = .{};
    for ([_]diagnostics.Detail{ .too_few_points, .missing_reference, .invalid_point, .self_intersecting_loop, .non_planar_loop }) |detail| issues.addDetail(.dropped_topology, detail, 1);
    var product: diagnostics.Product = .{ .report = &owned.report, .id = 1 };
    product.item(2, .partial, issues);
    _ = product.finish();
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try owned.json(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("counts").?.object.get("occurrences").?.object.get("detail_overflow").?.integer);
}

test "JSON omits chord_error_metres when zero and emits maximum when coarsened" {
    const owned = try Owned.create(std.testing.allocator, .best_effort, 4);
    defer owned.destroy();
    var product: diagnostics.Product = .{ .report = &owned.report, .id = 42 };
    var first: diagnostics.Issues = .{};
    first.noteCoarsened(.resource_limit, .resource_limit, 10, 0.008);
    product.item(10, .partial, first);
    var second: diagnostics.Issues = .{};
    second.noteCoarsened(.resource_limit, .resource_limit, 11, 0.025);
    product.item(11, .partial, second);
    var plain: diagnostics.Issues = .{};
    plain.add(.unsupported_item);
    product.item(12, .unsupported, plain);
    _ = product.finish();
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try owned.json(), .{});
    defer parsed.deinit();
    const records = parsed.value.object.get("records").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), records.len);
    for (records) |entry| {
        const obj = entry.object;
        if (std.mem.eql(u8, obj.get("reason").?.string, "resource_limit")) {
            try std.testing.expectEqual(@as(i64, 2), obj.get("occurrences").?.integer);
            try std.testing.expectApproxEqAbs(@as(f64, 0.025), obj.get("chord_error_metres").?.float, 1e-6);
        } else {
            try std.testing.expect(obj.get("chord_error_metres") == null);
        }
    }
}
