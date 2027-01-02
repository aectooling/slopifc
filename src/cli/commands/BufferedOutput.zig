//! Overlap regular-file writes with production of the next OBJ block.
//! Only the sink is used asynchronously. The caller owns both buffers
//! and must join even when conversion fails before flushing.
const std = @import("std");
const Io = std.Io;
const Self = @This();

io: Io,
sink: *Io.Writer,
writer: Io.Writer,
spare: []u8,
pending: ?Io.Future(Io.Writer.Error!void) = null,
failed: bool = false,

pub fn init(io: Io, sink: *Io.Writer, buffer: []u8) Self {
    std.debug.assert(buffer.len >= 2 and buffer.len % 2 == 0);
    return .{
        .io = io,
        .sink = sink,
        .writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = buffer[0 .. buffer.len / 2] },
        .spare = buffer[buffer.len / 2 ..],
    };
}

pub fn join(self: *Self) Io.Writer.Error!void {
    if (self.failed) return error.WriteFailed;
    errdefer self.failed = true;
    if (self.pending) |*p| {
        defer self.pending = null;
        try p.await(self.io);
    }
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const self: *Self = @alignCast(@fieldParentPtr("writer", w));
    try self.join();
    errdefer self.failed = true;
    // A rebase can hide a tail in this buffer. Leave it in place.
    if (Io.Writer.countSplat(data, splat) == 0) {
        try self.sink.writeAll(w.buffered());
        w.end = 0;
        return 0;
    }
    const taken = try w.writeSplatHeaderLimit(&.{}, data, splat, .limited(w.unusedCapacityLen()));
    self.pending = self.io.async(Io.Writer.writeAll, .{ self.sink, w.buffered() });
    std.mem.swap([]u8, &w.buffer, &self.spare);
    w.end = 0;
    return taken;
}

fn flush(w: *Io.Writer) Io.Writer.Error!void {
    const self: *Self = @alignCast(@fieldParentPtr("writer", w));
    try self.join();
    errdefer self.failed = true;
    try self.sink.writeAll(w.buffered());
    w.end = 0;
    try self.sink.flush();
}

test "ordered blocks, split writes, repeated flushes and a preserved tail" {
    var storage: [256]u8 = undefined;
    var sink = Io.Writer.fixed(&storage);
    var buffer: [16]u8 = undefined;
    var out = init(std.testing.io, &sink, &buffer);
    defer out.join() catch {};
    const w = &out.writer;
    try w.writeAll("abc");
    try w.writeAll("defghijklmnopqrstuvwxyz");
    try w.flush();
    try w.flush();
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz", sink.buffered());

    try w.writeAll("1234567");
    try w.rebase(3, 4);
    try std.testing.expectEqualStrings("567", w.buffered());
    try w.writeAll("8");
    var pieces: [3][]const u8 = .{ "9", "0", "xy" };
    try w.writeSplatAll(&pieces, 7);
    try w.flush();
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuvwxyz1234567890xyxyxyxyxyxyxy", sink.buffered());
}

test "a pending sink error reaches the caller before the tail can be published" {
    var storage: [6]u8 = undefined;
    var sink = Io.Writer.fixed(&storage);
    var buffer: [16]u8 = undefined;
    var out = init(std.testing.io, &sink, &buffer);
    defer out.join() catch {};
    try out.writer.writeAll("12345678tail");
    try std.testing.expectError(error.WriteFailed, out.writer.flush());
    try std.testing.expectEqualStrings("123456", sink.buffered());
    try std.testing.expect(out.pending == null);
    try std.testing.expectError(error.WriteFailed, out.writer.flush());
    try std.testing.expectEqualStrings("tail", out.writer.buffered());
}

test "abandoning a conversion joins the pending write without flushing the tail" {
    var storage: [32]u8 = undefined;
    var sink = Io.Writer.fixed(&storage);
    var buffer: [16]u8 = undefined;
    var out = init(std.testing.io, &sink, &buffer);
    defer out.join() catch {};
    try out.writer.writeAll("abcdefghijk");
    try out.join();
    try std.testing.expectEqualStrings("abcdefgh", sink.buffered());
    try std.testing.expectEqualStrings("ijk", out.writer.buffered());
}
