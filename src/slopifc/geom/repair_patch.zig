//! An arena-owned source replacement for an existing entity.
pub const Patch = struct {
    id: u64,
    replacement: []const u8,
};

const std = @import("std");
const File = @import("../parser/ifc_file.zig").IfcFile;
const Scanner = @import("../edit/ref_scan.zig").Scanner;

/// Count every use once for the whole plan, including styles, foreign
/// records, and other users outside the geometry graph. A dangling
/// reference still reserves its ID when creating new entities.
pub fn references(file: *const File, a: std.mem.Allocator, last: ?*u64) ![]const u32 {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    const incoming = try a.alloc(u32, file.instanceCount());
    errdefer a.free(incoming);
    @memset(incoming, 0);
    for (file.ids.items, file.sources.items) |id, args| {
        if (last) |ceiling| ceiling.* = @max(ceiling.*, id);
        var scanner = Scanner.initFragment(args);
        while (try scanner.nextChecked()) |ref| {
            if (last) |ceiling| ceiling.* = @max(ceiling.*, ref);
            if (file.rowById(ref)) |row| incoming[row] +|= 1;
        }
    }
    return incoming;
}
