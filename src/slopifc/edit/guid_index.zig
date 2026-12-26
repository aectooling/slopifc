//! Exact GlobalId keys for typed creation and committed edit reads. The
//! reference index's base filter can rule out a key, but cannot return a row.
//! The owner lock (or the single WASM worker) guards this overlay-local map.
const std = @import("std");
const edit = @import("overlay.zig");
const reader = @import("reader.zig");
const Map = @import("map.zig").Map;
const Key = [22]u8;

const Match = struct {
    // Committed STEP winner. New keys can point past the published bound,
    // but staging never overwrites a committed winner.
    row: u32,
    // Multiplicity in the staged view. Removing one legacy duplicate must
    // not make the key available while another holder survives.
    count: u32,
};

pub const Index = struct {
    rows: Map(Key, Match) = .empty,
    revision: ?u64 = null,
    staged: usize = 0,
    append_only: bool = true,

    pub fn clear(self: *Index, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
        self.* = .{};
    }

    fn keyOf(o: *const edit.EditOverlay, base: edit.Base, state: edit.State) ?Key {
        if (state != .record or !base.schema.hasGlobalId(state.record.type_id)) return null;
        const raw = edit.EditOverlay.attr(o.bytes(base, state.record), 0) orelse return null;
        return reader.guidKey(raw);
    }

    fn addCommitted(self: *Index, o: *const edit.EditOverlay, base: edit.Base, row: u32) !void {
        const key = keyOf(o, base, o.state(base, row)) orelse return;
        const entry = try self.rows.getOrPut(o.allocator, key);
        const count = if (entry.found_existing) entry.value_ptr.count else 0;
        entry.value_ptr.* = .{ .row = row, .count = count + 1 };
    }

    pub fn ensure(self: *Index, o: *const edit.EditOverlay, base: edit.Base) !void {
        if (self.revision == o.revision) return;
        self.clear(o.allocator);
        errdefer self.clear(o.allocator);
        // Writer order is source order then appended Express ID order, even
        // when a reservation was filled out of order.
        for (0..o.base_rows) |row| try self.addCommitted(o, base, @intCast(row));
        for (o.id_ranges.items) |range| {
            const count: u32 = @intCast(range.last - range.first + 1);
            for (0..count) |offset|
                try self.addCommitted(o, base, range.slot_base + @as(u32, @intCast(offset)));
        }
        self.revision = o.revision;
    }

    pub fn findIndexed(self: *const Index, o: *const edit.EditOverlay, key: Key) ?u32 {
        std.debug.assert(self.revision == o.revision);
        const match = self.rows.get(key) orelse return null;
        return if (match.row < o.slotHighWater()) match.row else null;
    }

    /// Called immediately after staging a typed create. Consume each earlier
    /// raw, builder or typed change once, checking only the new typed row.
    pub fn checkCreate(self: *Index, o: *const edit.EditOverlay, base: edit.Base) !?Key {
        try self.ensure(o, base);
        errdefer self.clear(o.allocator);
        const changes = o.pending.?.changes.items;
        for (changes[self.staged..], self.staged..) |change, i| {
            if (keyOf(o, base, change.previous)) |old| {
                self.rows.getPtr(old).?.count -= 1;
                self.append_only = false;
            }
            const key = keyOf(o, base, change.next) orelse continue;
            const entry = try self.rows.getOrPut(o.allocator, key);
            if (!entry.found_existing) {
                // Replacements of published rows are private until commit.
                const row = if (change.operation == .create) change.row else reader.unresolved_entity_index;
                entry.value_ptr.* = .{ .row = row, .count = 0 };
            }
            if (entry.value_ptr.count != 0) {
                if (i + 1 == changes.len) {
                    self.staged = i;
                    return key;
                }
                // Raw duplicates are allowed. Recompute the winner in writer order.
                self.append_only = false;
            }
            if (change.operation != .create) self.append_only = false;
            entry.value_ptr.count += 1;
        }
        self.staged = changes.len;
        return null;
    }

    /// Carry fully indexed, unambiguous appends through publication without
    /// allocating. Other revisions rebuild lazily on the next use.
    pub fn publish(self: *Index, allocator: std.mem.Allocator, revision: u64, changes: usize) void {
        if (self.revision == null) return;
        if (self.revision != revision - 1 or !self.append_only or self.staged != changes) return self.clear(allocator);
        self.staged = 0;
        self.revision = revision;
    }
};
