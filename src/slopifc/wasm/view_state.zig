//! Per-model M4-A pin registry and M6 A1a view handles for the WASM worker.
//! The worker thread is the owner lock: every call runs to completion before
//! the next queued request, so pins snapshot between requests.
const std = @import("std");
const pin = @import("../edit/pin.zig");
const types = @import("types.zig");

/// Pins, the page buffer and index scratch are charged to edit memory.
pub const edit_allocator = if (types.is_wasm) @import("../edit/memory.zig").allocator else @import("memory.zig").abi_allocator;

/// Live handles per model. Handles can share one snapshot; distinct
/// snapshots are separately capped by the registry (`pin.Limits`).
pub const max_views = 64;

pub const Handle = struct { id: u32, snapshot: *pin.Snapshot };

pub const Views = struct {
    registry: pin.Registry = .{},
    points: @import("../edit/points.zig").Table = .{},
    /// Owner identity for stamps, assigned on first acquisition from the
    /// host nonce (see `view_exports.zig`).
    identity: u64 = 0,
    handles: std.ArrayList(Handle) = .empty,
    /// The last page, borrowed by the host until the next read or close.
    /// Allocated from `edit_allocator`.
    page: []u8 = &.{},
    /// M6 A1b: the last validation or preflight JSON, borrowed by the host
    /// until the next validation call or close, and the cached preflight
    /// baseline. Both from `edit_allocator`.
    report: []u8 = &.{},
    point_list: []u8 = &.{},
    baseline: ?@import("../validation_preflight.zig").Aggregate = null,

    pub fn find(self: *Views, id: u32) ?usize {
        if (id == 0) return null;
        for (self.handles.items, 0..) |item, index| if (item.id == id) return index;
        return null;
    }

    /// Close: revoke admission, release every handle and the head cache.
    /// Runs before the model frees its overlay, whose chunks the pins count.
    pub fn deinit(self: *Views, allocator: std.mem.Allocator) void {
        self.registry.revokeAdmission();
        for (self.handles.items) |item| item.snapshot.releaseLocked();
        self.handles.deinit(allocator);
        self.registry.invalidate();
        std.debug.assert(self.registry.stats.live_snapshots == 0);
        self.points.deinit(edit_allocator);
        std.debug.assert(self.points.registry.stats.live_snapshots == 0);
        edit_allocator.free(self.page);
        edit_allocator.free(self.report);
        allocator.free(self.point_list);
        if (self.baseline) |*cached| cached.deinit();
        self.* = undefined;
    }
};
