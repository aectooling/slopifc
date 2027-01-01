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
    return struct {
        const Self = @This();
        const Lane = struct {
            thread: std.Thread,
            start: std.Io.Event,
            done: std.Io.Event,
            stop: bool,
            len: ?usize,
            job: Job,
            buffer: [buffer_size]u8,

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
                lane.thread.join();
            }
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
