const std = @import("std");
const Product = @import("types.zig").Product;
pub const Edge = extern struct { a: u64, b: u64, flags: u32, reserved: u32 = 0 };
pub const Index = struct {
    const Key = struct { model: u32, a: u64, b: u64 };
    pairs: std.AutoHashMapUnmanaged(Key, u32) = .{},
    pub fn add(x: *Index, alloc: std.mem.Allocator, model: u32, a: u64, b: u64, flags: u32) !void {
        const e = try x.pairs.getOrPut(alloc, .{ .model = model, .a = @min(a, b), .b = @max(a, b) });
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* |= flags;
    }
    pub fn excludes(x: Index, a: Product, b: Product, flags: u32) bool {
        if (flags & 16 != 0 and (!a.physical or !b.physical)) return true;
        if (a.model != b.model) return false;
        if (a.id == b.id) return true;
        const fa = if (a.family == 0) a.id else a.family;
        const fb = if (b.family == 0) b.id else b.family;
        if (flags & 4 != 0 and fa == fb) return true;
        if (flags & 1 != 0 and (fa != a.id or fb != b.id) and x.related(a.model, fa, fb) & 1 != 0) return true;
        return x.related(a.model, a.id, b.id) & flags != 0;
    }
    fn related(x: Index, model: u32, a: u64, b: u64) u32 {
        return (x.pairs.get(.{ .model = model, .a = @min(a, b), .b = @max(a, b) }) orelse 0);
    }
};
