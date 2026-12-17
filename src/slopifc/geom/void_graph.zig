//! IfcRelVoidsElement host-to-opening lookup for geometry subtraction.

const std = @import("std");

const entity_mod = @import("../parser/entity_instance.zig");
const ifc_file_mod = @import("../parser/ifc_file.zig");

const EntityInstance = entity_mod.EntityInstance;
const IfcFile = ifc_file_mod.IfcFile;

/// Host id -> related opening elements (a host may have several).
pub const OpeningList = std.ArrayListUnmanaged(EntityInstance);
pub const OpeningsIndex = std.AutoHashMapUnmanaged(u64, OpeningList);

/// `live_geometry.openingsIndex` is a separate copy for geometry-stream
/// windows (fuel read guard): keep the two in step; a parity test compares
/// them.
pub fn buildOpeningsIndex(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
) !OpeningsIndex {
    var idx: OpeningsIndex = .empty;
    errdefer deinitOpeningsIndex(&idx, alloc);

    var relationships = file.byType("IFCRELVOIDSELEMENT");
    while (relationships.next()) |inst| {
        const host_id = inst.refIdAt(4) orelse continue; // RelatingBuildingElement
        // Keep an unresolved dependency visible to the host's reported walk.
        // Legacy mappers still skip this non-geometric placeholder.
        const opening = file.refAt(inst, 5) orelse EntityInstance{
            .id = inst.refIdAt(5) orelse 0,
            .type_name = "",
            .args = &.{},
            .source = "",
        };
        const entry = try idx.getOrPut(alloc, host_id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(alloc, opening);
    }
    return idx;
}

pub fn deinitOpeningsIndex(idx: *OpeningsIndex, alloc: std.mem.Allocator) void {
    var it = idx.valueIterator();
    while (it.next()) |openings| openings.deinit(alloc);
    idx.deinit(alloc);
}

pub fn hostHasOpeningsIndexed(idx: *const OpeningsIndex, host_id: u64) bool {
    return idx.contains(host_id);
}

pub fn openingsForHostIndexed(
    alloc: std.mem.Allocator,
    idx: *const OpeningsIndex,
    host_id: u64,
    out: *std.ArrayListUnmanaged(EntityInstance),
) !void {
    if (idx.get(host_id)) |openings| {
        try out.appendSlice(alloc, openings.items);
    }
}

const parser = @import("../parser/parser.zig");
