const std = @import("std");

pub const Status = enum { pass, fail, indeterminate, unsupported_pattern, skipped };
pub const Summary = struct {
    specId: []const u8,
    name: []const u8,
    status: Status = .pass,
    applicableCount: u32 = 0,
    passedCount: u32 = 0,
    failedCount: u32 = 0,
    unsupportedCount: u32 = 0,
    minOccurs: u32,
    maxOccurs: u32,
};
pub const Failure = struct {
    expressId: []const u8,
    globalId: ?[]const u8,
    entityType: []const u8,
    specIndex: u32,
    specId: []const u8,
    facetIndex: u32,
    facetKind: @import("ir.zig").Kind,
    cardinality: @import("ir.zig").Card,
    status: Status,
    expected: []const u8,
    actual: ?[]const u8,
};
pub fn Report(comptime support: type) type {
    return struct {
        const pin = support.pin;
        specs: [64]Summary = undefined,
        count: usize = 0,
        failures: std.ArrayList(Failure) = .empty,
        total: u64 = 0,
        pub fn json(self: *@This(), a: std.mem.Allocator, b: *const pin.Borrow, stop: ?enum { work_budget, memory_limit, cancelled }, work: u64) ![]u8 {
            @branchHint(.cold);
            var verdict: Status = .pass;
            for (self.specs[0..self.count]) |*s| {
                if (s.status == .skipped) continue;
                if (stop != null) s.status = .indeterminate else if (s.status != .unsupported_pattern and (s.applicableCount < s.minOccurs or s.applicableCount > s.maxOccurs or s.failedCount != 0)) s.status = .fail;
                if (s.status == .fail) verdict = .fail else if (s.status != .pass and verdict == .pass) verdict = .indeterminate;
            }
            const stamp = b.stamp();
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            const w = &out.writer;
            try w.print("{{\"version\":1,\"stamp\":{{\"owner\":\"{d}\",\"revision\":\"{d}\",\"storage\":\"{d}\"}},\"schema\":", .{ stamp.owner, stamp.revision, stamp.storage });
            try str(w, b.schemaName());
            try w.print(",\"verdict\":\"{s}\",\"stop\":", .{@tagName(if (stop != null) Status.indeterminate else verdict)});
            try optional(w, if (stop) |s| @tagName(s) else null);
            // The deterministic core has no clock on freestanding WASM.
            try w.print(",\"elapsed_ms\":null,\"consumed_work\":{d},\"specifications\":[", .{work});
            for (self.specs[0..self.count], 0..) |s, i| {
                if (i != 0) try w.writeByte(',');
                try w.writeAll("{\"specId\":");
                try str(w, s.specId);
                try w.writeAll(",\"name\":");
                try str(w, s.name);
                try w.print(",\"status\":\"{s}\",\"applicableCount\":{d},\"passedCount\":{d},\"failedCount\":{d},\"unsupportedCount\":{d},\"minOccurs\":{d},\"maxOccurs\":{d}}}", .{ @tagName(s.status), s.applicableCount, s.passedCount, s.failedCount, s.unsupportedCount, s.minOccurs, s.maxOccurs });
            }
            try w.writeAll("],\"failures\":[");
            for (self.failures.items, 0..) |f, i| {
                if (i != 0) try w.writeByte(',');
                try w.writeAll("{\"expressId\":");
                try str(w, f.expressId);
                try w.writeAll(",\"globalId\":");
                try optional(w, f.globalId);
                try w.writeAll(",\"entityType\":");
                try str(w, f.entityType);
                try w.print(",\"specIndex\":{d},\"specId\":", .{f.specIndex});
                try str(w, f.specId);
                try w.print(",\"facetIndex\":{d},\"facetKind\":\"{s}\",\"cardinality\":\"{s}\",\"status\":\"fail\",\"expected\":", .{ f.facetIndex, @tagName(f.facetKind), @tagName(f.cardinality) });
                try str(w, f.expected);
                try w.writeAll(",\"actual\":");
                try optional(w, f.actual);
                try w.writeByte('}');
            }
            try w.print("],\"totalFailures\":{d},\"truncated\":{}}}", .{ self.total, self.total > self.failures.items.len });
            return out.toOwnedSlice();
        }
        const str = support.result.str;
        fn optional(w: *std.Io.Writer, s: ?[]const u8) !void {
            if (s) |value| try str(w, value) else try w.writeAll("null");
        }
    };
}
