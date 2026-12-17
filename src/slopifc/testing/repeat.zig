//! Build repeated byte strings in compile-time fixtures.
pub fn repeat(comptime bytes: []const u8, comptime count: usize) [bytes.len * count]u8 {
    return @bitCast(@as([count][bytes.len]u8, @splat(bytes[0..bytes.len].*)));
}

test "repeat preserves byte sequences and empty fixtures" {
    const std = @import("std");
    try std.testing.expectEqualStrings("ééé", &repeat("é", 3));
    try std.testing.expectEqualStrings("", &repeat("x", 0));
    try std.testing.expectEqualStrings("", &repeat("", 2));
}
