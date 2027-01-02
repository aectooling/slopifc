//! Bounded native formatting for independent chunks. The caller prepares
//! jobs and owns the destination. Workers never write to it or borrow
//! anything shorter lived than the job.
const std = @import("std");
const builtin = @import("builtin");
const Writer = std.Io.Writer;
const io = std.Io.Threaded.global_single_threaded.io();

pub const buffer_size = 512 * 1024;
pub const max_workers = 8;

pub fn OrderedWriter(comptime Job: type) type {
    return OrderedWriterSized(Job, buffer_size);
}

fn OrderedWriterSized(comptime Job: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Lane = struct {
            thread: std.Thread,
            start: std.Io.Event,
            done: std.Io.Event,
            stop: bool,
            len: ?usize,
            job: Job,
            buffer: [capacity]u8,

            fn run(self: *Lane) void {
                while (true) {
                    self.start.waitUncancelable(io);
                    self.start.reset();
                    if (self.stop) return;
                    var local = Writer.fixed(&self.buffer);
                    if (self.job.write(&local)) |_| {
                        self.len = local.end;
                    } else |_| {
                        self.len = null;
                    }
                    self.done.set(io);
                }
            }
        };

        destination: *Writer,
        allocator: std.mem.Allocator,
        lanes: []Lane,
        active: usize = 0,
        pending: usize = 0,
        next: usize = 0,
        oldest: usize = 0,

        /// Allocation or spawn failure leaves the original serial path usable.
        pub fn init(w: *Writer, a: std.mem.Allocator, workers: usize) ?Self {
            if (comptime builtin.single_threaded) return null;
            if (workers < 2) return null;
            const lanes = a.alloc(Lane, @min(max_workers, workers)) catch return null;
            var self = Self{ .destination = w, .allocator = a, .lanes = lanes };
            for (lanes) |*lane| {
                lane.start = .unset;
                lane.done = .is_set;
                lane.stop = false;
                lane.thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, Lane.run, .{lane}) catch break;
                self.active += 1;
            }
            if (self.active == 0) {
                a.free(lanes);
                return null;
            }
            return self;
        }

        /// A failed destination write can leave all lanes occupied. Wait for
        /// each worker to return ownership before signalling shutdown.
        pub fn deinit(self: *Self) void {
            if (comptime builtin.single_threaded) return;
            for (self.lanes[0..self.active]) |*lane| {
                lane.done.waitUncancelable(io);
                lane.stop = true;
                lane.start.set(io);
            }
            for (self.lanes[0..self.active]) |*lane| lane.thread.join();
            self.allocator.free(self.lanes);
        }

        /// Fill the returned job in place, then call submit exactly once.
        pub fn acquire(self: *Self) !*Job {
            if (comptime builtin.single_threaded) unreachable;
            if (self.pending == self.active) try self.drainOne();
            return &self.lanes[self.next].job;
        }

        pub fn submit(self: *Self) void {
            if (comptime builtin.single_threaded) unreachable;
            const lane = &self.lanes[self.next];
            lane.done.reset();
            lane.start.set(io);
            self.pending += 1;
            self.next = (self.next + 1) % self.active;
        }

        pub fn flush(self: *Self) !void {
            if (comptime builtin.single_threaded) unreachable;
            while (self.pending != 0) try self.drainOne();
        }

        fn drainOne(self: *Self) !void {
            const lane = &self.lanes[self.oldest];
            lane.done.waitUncancelable(io);
            if (lane.len) |n| {
                try self.destination.writeAll(lane.buffer[0..n]);
            } else {
                // An oversized job has published no bytes. Stream it directly
                // so even an unbounded aggregate needs no larger buffer.
                try lane.job.write(self.destination);
            }
            self.pending -= 1;
            self.oldest = (self.oldest + 1) % self.active;
        }
    };
}

/// A bounded queue of mesh references. Output order follows enqueue order.
/// A caller must flush before retiring its geometry. Large, indivisible
/// groups use the serial path so the workers cannot multiply their scratch.
pub fn GroupWriter(comptime Entry: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Batch = struct {
            allocator: std.mem.Allocator,
            items: [128]Entry,
            len: usize,

            pub fn write(batch: *const Batch, w: *Writer) !void {
                try Entry.writeBatch(batch.items[0..batch.len], w, batch.allocator);
            }
        };
        const Pool = OrderedWriterSized(Batch, capacity);

        destination: *Writer,
        allocator: std.mem.Allocator,
        workers: usize,
        seen: usize = 0,
        pool: ?Pool = null,
        batch: ?*Batch = null,
        used: usize = 0,

        pub fn deinit(self: *Self) void {
            if (self.pool) |*pool| pool.deinit();
        }

        /// Estimate the encoded size only for scheduling. If the actual
        /// encoding overflows a lane, OrderedWriter retries on the caller.
        pub fn enqueue(self: *Self, entry: Entry, estimate: usize) !bool {
            if (comptime builtin.single_threaded) return false;
            if (self.workers < 2) return false;
            if (estimate > capacity) {
                try self.flush();
                return false;
            }
            if (self.pool == null) {
                self.seen +|= estimate;
                if (self.seen < capacity * 3) return false;
                self.pool = Pool.init(self.destination, self.allocator, self.workers) orelse {
                    self.workers = 0;
                    return false;
                };
            }
            // Leave room for variable-width numbers and names when packing
            // several groups together. One large group can use the full lane.
            if (self.batch != null and self.used + estimate > capacity * 4 / 5) self.submit();
            if (self.batch == null) {
                self.batch = try self.pool.?.acquire();
                self.batch.?.allocator = self.allocator;
                self.batch.?.len = 0;
            }
            const batch = self.batch.?;
            batch.items[batch.len] = entry;
            batch.len += 1;
            self.used += estimate;
            if (batch.len == batch.items.len) self.submit();
            return true;
        }

        fn submit(self: *Self) void {
            self.pool.?.submit();
            self.batch = null;
            self.used = 0;
        }

        pub fn flush(self: *Self) !void {
            if (self.batch != null) self.submit();
            if (self.pool) |*pool| try pool.flush();
        }
    };
}

test "group batches keep order through spill, serial fallback and sink failure" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const Entry = struct {
        value: u8,
        pub fn writeBatch(items: []const @This(), w: *Writer, _: std.mem.Allocator) !void {
            for (items) |item| try w.splatByteAll(item.value, 40);
        }
    };
    const a = std.testing.allocator;
    var output: Writer.Allocating = .init(a);
    defer output.deinit();
    var batches: GroupWriter(Entry, 64) = .{ .allocator = a, .destination = &output.writer, .workers = 2 };
    defer batches.deinit();
    // Two entries fit by estimate but exceed a worker buffer when rendered.
    // A known oversized job in the middle must drain its predecessors.
    for (0..24) |i| {
        const entry: Entry = .{ .value = @intCast(i) };
        if (!try batches.enqueue(entry, if (i == 15) 100 else 24))
            try Entry.writeBatch(&.{entry}, &output.writer, a);
    }
    try batches.flush();
    try std.testing.expectEqual(24 * 40, output.written().len);
    for (output.written(), 0..) |byte, i| try std.testing.expectEqual(i / 40, byte);

    var tiny: [3]u8 = undefined;
    var dest = Writer.fixed(&tiny);
    var failed: GroupWriter(Entry, 64) = .{ .allocator = a, .destination = &dest, .workers = 2, .seen = 192 };
    defer failed.deinit();
    for (0..2) |_| {
        if (!try failed.enqueue(.{ .value = 9 }, 64)) return error.WorkerUnavailable;
    }
    try std.testing.expectError(error.WriteFailed, failed.flush());
}
