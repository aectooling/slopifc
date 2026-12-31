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
    /// Keys removed since the last build: the map's possible tombstones.
    removed: usize = 0,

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
            const previous = keyOf(o, base, change.previous);
            const next = keyOf(o, base, change.next);
            if (previous) |old| {
                // The same row keeps the same key, so its winner stands.
                if (o.keep_guid_index and std.meta.eql(previous, next)) continue;
                self.rows.getPtr(old).?.count -= 1;
                self.append_only = false;
            }
            const key = next orelse continue;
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

    /// Carry the map through publication without allocating. Only the keys
    /// these changes move are touched, so a lookup after an edit does not
    /// read the whole file again. When the winner would need writer order or
    /// the map would have to grow, drop it: the next use rebuilds it. Without
    /// `keep_guid_index` only a fully checked append keeps the map.
    pub fn publish(self: *Index, o: *const edit.EditOverlay, base: edit.Base, revision: u64, changes: []const edit.Change) void {
        if (self.revision == null) return;
        if (self.revision != revision - 1 or !self.append_only or
            (!o.keep_guid_index and self.staged != changes.len)) return self.clear(o.allocator);
        for (changes[self.staged..]) |change| {
            const previous = keyOf(o, base, change.previous);
            const next = keyOf(o, base, change.next);
            if (!self.move(previous, next, change.row)) return self.clear(o.allocator);
        }
        self.staged = 0;
        self.revision = revision;
    }

    /// Move one row between keys. False when the map can no longer name
    /// every winner. A row that keeps its key changes nothing: count and
    /// winner depend only on which rows hold it.
    fn move(self: *Index, previous: ?Key, next: ?Key, row: u32) bool {
        if (std.meta.eql(previous, next)) return true;
        if (previous) |old| {
            const held = self.rows.get(old) orelse return false;
            if (held.count != 1) return false;
            _ = self.rows.remove(old);
            // Removal leaves a tombstone that insertion need not reuse.
            // Rebuild at an eighth of the capacity so probes stay short.
            self.removed += 1;
            if (self.removed * 8 >= self.rows.capacity()) return false;
        }
        if (next) |new| {
            if (self.rows.available == 0 or self.rows.contains(new)) return false;
            self.rows.putAssumeCapacityNoClobber(new, .{ .row = row, .count = 1 });
        }
        return true;
    }
};
