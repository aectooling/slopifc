//! wasm32 selector borrowed only for the call. Iterators copy the identifier.
const mem = @import("memory.zig");
const std = @import("std");
pub const Selector = @import("../geom/representation.zig").Selector;

pub const Wire = extern struct {
    size: u32,
    flags: u32,
    identifier: u32,
    length: u32,
    context_id: u64,
    target_scale: f64,

    pub fn read(ptr: ?*align(1) const Wire) error{InvalidOptions}!Selector {
        const p = ptr orelse return error.InvalidOptions;
        if (mem.misaligned(Wire, p)) return error.InvalidOptions;
        const w = p.*;
        if (w.size != @sizeOf(Wire) or w.flags == 0 or w.flags > 7) return error.InvalidOptions;
        var result: Selector = .{};
        if (w.flags & 1 != 0) {
            if (w.identifier == 0) return error.InvalidOptions;
            result.identifier = mem.borrowed(@ptrFromInt(w.identifier), w.length) orelse return error.InvalidOptions;
        } else if (w.identifier != 0 or w.length != 0) return error.InvalidOptions;
        if (w.flags & 2 != 0) result.context_id = w.context_id else if (w.context_id != 0) return error.InvalidOptions;
        if (w.flags & 4 != 0) result.target_scale = w.target_scale else if (w.target_scale != 0) return error.InvalidOptions;
        try result.validate();
        return result;
    }
};

comptime {
    std.debug.assert(@sizeOf(Wire) == 32 and @offsetOf(Wire, "context_id") == 16 and @offsetOf(Wire, "target_scale") == 24);
}

/// Read the append-only extension only after checking its full extent.
pub fn appended(comptime Base: type, ptr: anytype) !Selector {
    const Extended = extern struct { base: Base, selector: Wire };
    const extended: *align(1) const Extended = @ptrCast(ptr);
    if (mem.misaligned(Extended, extended)) return error.InvalidOptions;
    return Wire.read(&extended.selector);
}
