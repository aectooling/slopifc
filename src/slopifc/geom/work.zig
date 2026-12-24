//! Bounds the time that one item's curved geometry may take. Counts of
//! vertices and triangles cannot: a search over a large control net costs far
//! more than the single vertex it returns.
const std = @import("std");

pub const Cancellation = std.atomic.Value(u32);

const interval = 1 << 14;

/// One unit is about one control point blended into an evaluation.
pub const Work = struct {
    remaining: u64 = 1 << 29,
    /// The first charge polls, so that a cancelled preparation starts nothing.
    unpolled: u64 = interval,
    cancellation: ?*const Cancellation = null,

    /// Charge for work before doing it. A cancelled preparation has no work
    /// left: its caller, which owns the token, tells the two apart.
    pub fn spend(self: *Work, units: u64) error{GeometryTooLarge}!void {
        if (units > self.remaining) return error.GeometryTooLarge;
        self.remaining -= units;
        self.unpolled += units;
        if (self.unpolled < interval) return;
        self.unpolled = 0;
        if (self.cancelled()) return error.GeometryTooLarge;
    }

    pub fn cancelled(self: Work) bool {
        return if (self.cancellation) |token| token.load(.acquire) != 0 else false;
    }
};

test "work runs out and stops soon after a cancellation" {
    var small = Work{ .remaining = 10 };
    try small.spend(10);
    try std.testing.expectError(error.GeometryTooLarge, small.spend(1));
    var token = Cancellation.init(1);
    var work = Work{ .cancellation = &token };
    try std.testing.expectError(error.GeometryTooLarge, work.spend(1));
    token.store(0, .release);
    try work.spend(1);
    token.store(1, .release);
    var spent: usize = 0;
    while (spent < 1 << 20) : (spent += 100) work.spend(100) catch break;
    try std.testing.expect(spent < 1 << 15);
}
