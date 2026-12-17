//! Edit-only instantiations: linking mutation code must not change inlining of
//! immutable readers' std.AutoHashMapUnmanaged implementations.
const std = @import("std");
pub fn Map(comptime K: type, comptime V: type) type {
    const Context = struct {
        pub fn hash(_: @This(), key: K) u64 {
            return std.hash_map.AutoContext(K).hash(.{}, key);
        }
        pub fn eql(_: @This(), a: K, b: K) bool {
            return std.hash_map.AutoContext(K).eql(.{}, a, b);
        }
    };
    return std.HashMapUnmanaged(K, V, Context, std.hash_map.default_max_load_percentage);
}

/// Exact requested allocation for std.HashMapUnmanaged's single backing block.
/// Kept alongside the edit-only instantiations; validated with a counting allocator.
pub fn bytes(comptime K: type, comptime V: type, map: *const Map(K, V)) usize {
    const cap = map.capacity();
    if (cap == 0) return 0;
    const Header = struct { values: [*]V, keys: [*]K, capacity: u32 };
    const key_align = if (@sizeOf(K) == 0) 1 else @alignOf(K);
    const value_align = if (@sizeOf(V) == 0) 1 else @alignOf(V);
    const keys = std.mem.alignForward(usize, @sizeOf(Header) + cap, key_align);
    const values = std.mem.alignForward(usize, keys + cap * @sizeOf(K), value_align);
    return std.mem.alignForward(usize, values + cap * @sizeOf(V), @max(@alignOf(Header), key_align, value_align));
}
