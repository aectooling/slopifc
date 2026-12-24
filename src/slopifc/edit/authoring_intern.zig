//! Keys for small immutable records created by the columnar authoring builders.
const std = @import("std");

pub const max_entries = 4096;

pub const Kind = enum { point2, point3, direction, axis1, axis2, axis3, rectangle, circle, i_shape, circle_hollow, rectangle_hollow, polyline, arbitrary_closed, arbitrary_voids };
pub const Key = struct {
    values: [5]u64,
    kind: Kind,

    pub fn refs(kind: Kind, ids: [3]u64) Key {
        return .{ .kind = kind, .values = .{ ids[0], ids[1], ids[2], 0, 0 } };
    }

    pub fn reals(kind: Kind, values: []const f64) Key {
        var key: Key = .{ .kind = kind, .values = @splat(0) };
        for (values, 0..) |value, i| key.values[i] = if (value == 0) 0 else @bitCast(value);
        return key;
    }

    /// A variable-length reference list keyed by a 128-bit digest. Equal keys
    /// are confirmed against the referenced IDs before reuse; `salt`
    /// separates the rare lists whose digests collide.
    pub fn list(kind: Kind, head: u64, ids: []const u64, salt: u64) Key {
        const bytes = std.mem.sliceAsBytes(ids);
        var low = std.hash.Wyhash.init(0);
        low.update(std.mem.asBytes(&head));
        low.update(bytes);
        var high = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
        high.update(std.mem.asBytes(&head));
        high.update(bytes);
        return .{ .kind = kind, .values = .{ head, low.final(), high.final(), ids.len, salt } };
    }
};

const fast_hash = @import("../fast_hash.zig");

inline fn hashKey64(key: Key) u64 {
    var h: u64 = @backingInt(key.kind);
    inline for (0..5) |i| {
        h ^= key.values[i] +% 0x9e37_79b9_7f4a_7c15 +% (h << 6) +% (h >> 2);
    }
    return fast_hash.mix64(h);
}

inline fn eqlKey(a: Key, b: Key) bool {
    return a.kind == b.kind and
        a.values[0] == b.values[0] and
        a.values[1] == b.values[1] and
        a.values[2] == b.values[2] and
        a.values[3] == b.values[3] and
        a.values[4] == b.values[4];
}

pub const KeyContext = struct {
    pub fn hash(_: @This(), key: Key) u64 {
        return hashKey64(key);
    }
    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return eqlKey(a, b);
    }
};

pub const KeyArrayContext = struct {
    pub fn hash(_: @This(), key: Key) u32 {
        const h = hashKey64(key);
        return @truncate(h ^ (h >> 32));
    }
    pub fn eql(_: @This(), a: Key, b: Key, _: usize) bool {
        return eqlKey(a, b);
    }
};

pub const Entry = struct { id: u64, row: u32 };
pub const Cache = std.HashMapUnmanaged(Key, Entry, KeyContext, std.hash_map.default_max_load_percentage);
