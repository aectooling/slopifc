//! Lazy ABI-only edit/save ownership. Unedited reads retain just a null pointer.
const edit = @import("../edit/overlay.zig");
const writer = @import("../edit/writer.zig");
pub const empty_summary: edit.Summary = .{ .revision = 0, .touched_ids = &.{}, .relationship_records_changed = false, .geometry_affecting_changed = false };
pub const PreparedIndex = struct {
    arena: @import("../edit/arena.zig").Arena,
    index: ?edit.reference.Index = null,
    scan_mode: bool = false,
    retry_after_clear: bool = false,
    build_fallbacks: u30 = 0,
    pub fn deinit(self: *PreparedIndex) void {
        if (self.index) |*index| index.deinit(&self.arena);
        self.arena.deinit();
    }
    pub fn release(self: *PreparedIndex) void {
        if (self.index) |*index| index.deinit(&self.arena);
        self.index = null;
        self.arena.reclaimFreeIndexRuns();
        self.scan_mode = true;
        self.retry_after_clear = false;
    }
    pub fn reclaimForOom(self: *PreparedIndex) bool {
        if (self.index == null and !self.arena.hasFreeIndexRuns()) return false;
        const explicit_scan_mode = self.scan_mode and !self.retry_after_clear;
        self.release();
        if (!explicit_scan_mode) {
            self.retry_after_clear = true;
            self.build_fallbacks +|= 1;
        }
        return true;
    }
    pub fn flags(self: *const PreparedIndex) u32 {
        return @as(u32, @intFromBool(self.scan_mode)) |
            (@as(u32, @intFromBool(self.retry_after_clear)) << 1) |
            (@as(u32, self.build_fallbacks) << 2);
    }
};
pub const BufferedSave = struct {
    data: writer.Buffered,
    id: u32,
    /// The host issuer. Zero denotes an unowned save.
    owner: u64,
    storage: u64,
    acknowledged: bool = false,
};
pub const EditState = struct {
    diff_bytes: ?[]u8 = null,
    bim_bytes: ?[]u8 = null,
    visibility: ?@import("../edit/properties.zig").VisibilityCache = null,
    property_names: ?@import("../edit/properties.zig").PropertyNames = null,
    prepared_index: ?PreparedIndex = null,
    /// Moves into the overlay on its first transaction.
    prepared_delete_index: ?edit.delete_index.Cache = null,
    summary: edit.Summary = empty_summary,
    buffered_save: ?BufferedSave = null,
    pull_save: ?writer.Pull = null,
    pull_save_id: u32 = 0,
    /// The host's issuer for the pull (`save_begin_owned`), 0 if none: a
    /// token number from another instance can equal this pull's id.
    pull_save_owner: u64 = 0,
    /// M6 A1a read views over M4-A pins.
    views: @import("view_state.zig").Views = .{},
    /// Live geometry pins, role index and iterator (`live_exports.zig`),
    /// type-erased: read-only roots (the static fuel driver) that never
    /// import the live exports must not compile them through this module.
    transforms: ?*anyopaque = null,
    transform_release: ?*const fn (*EditState) void = null,
    live: ?*anyopaque = null,
    /// Set with `live`: releases it (close), and drops a stale pin head
    /// before clear-history so history chunks can be reclaimed.
    live_release: ?*const fn (*EditState) void = null,
    live_drop_stale: ?*const fn (*EditState, *anyopaque) void = null,
};
