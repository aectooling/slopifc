//! Intern table for schema-neutral STEP entity type names.

const std = @import("std");
const Error = @import("error.zig").Error;

pub const TypeInterner = struct {
    /// First observed type-name spellings, indexed by stable id. Arena-owned.
    names: std.ArrayListUnmanaged([:0]const u8) = .empty,
    arena: std.heap.ArenaAllocator,
    ids: std.HashMapUnmanaged([]const u8, u16, NameContext, 80) = .empty,
    /// Direct-mapped cache of recent exact spellings in front of the
    /// case-folding index. Parsers repeat a few spellings millions of times;
    /// a byte-for-byte check against `names` makes a stale or colliding slot
    /// fall back to the index. Only `intern` updates it, so read-only
    /// lookups (`findId`, `name`) stay safe to share across threads.
    recent: [recent_slots]?u16 = @splat(null),

    const recent_slots = 64;

    fn recentSlot(raw: []const u8) usize {
        var h: u64 = @as(u64, raw.len) *% 0x9E3779B97F4A7C15;
        if (raw.len >= 8) {
            h ^= std.mem.readInt(u64, raw[0..8], .little);
            h ^= std.mem.readInt(u64, raw[raw.len - 8 ..][0..8], .little) *% 0xC2B2AE3D27D4EB4F;
        } else for (raw) |c| {
            h = (h ^ c) *% 0x100000001B3;
        }
        return @intCast((h ^ (h >> 29)) % recent_slots);
    }

    const NameContext = struct {
        pub fn hash(_: @This(), name_bytes: []const u8) u64 {
            var hasher = std.hash.Wyhash.init(0);
            var buffer: [64]u8 = undefined;
            var remaining = name_bytes;
            while (remaining.len > 0) {
                const n = @min(buffer.len, remaining.len);
                for (remaining[0..n], buffer[0..n]) |byte, *lower| {
                    lower.* = std.ascii.toLower(byte);
                }
                hasher.update(buffer[0..n]);
                remaining = remaining[n..];
            }
            return hasher.final();
        }

        pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    };

    pub fn init(backing: std.mem.Allocator) TypeInterner {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *TypeInterner, backing: std.mem.Allocator) void {
        self.ids.deinit(backing);
        self.names.deinit(backing);
        self.arena.deinit();
    }

    /// Intern `raw` case-insensitively; returns a stable `u16` id.
    pub fn intern(self: *TypeInterner, backing: std.mem.Allocator, raw: []const u8) Error!u16 {
        const slot = &self.recent[recentSlot(raw)];
        if (slot.*) |cached| {
            if (std.mem.eql(u8, self.names.items[cached], raw)) return cached;
        }
        if (self.findId(raw)) |id| {
            // Cache only the stored spelling; other case variants keep folding.
            if (std.mem.eql(u8, self.names.items[id], raw)) slot.* = id;
            return id;
        }
        if (self.names.items.len > std.math.maxInt(u16)) return Error.ResourceLimit;

        // Reserve both indexes before publishing an entry. An allocation failure
        // must not leave a name without an id, or consume a stable id.
        try self.ids.ensureUnusedCapacity(backing, 1);
        try self.names.ensureUnusedCapacity(backing, 1);
        const owned = try self.arena.allocator().dupeSentinel(u8, raw, 0);
        const id: u16 = @intCast(self.names.items.len);
        self.names.appendAssumeCapacity(owned);
        self.ids.putAssumeCapacityNoClobber(owned, id);
        slot.* = id;
        return id;
    }

    /// Resolve id to canonical string.
    pub fn name(self: *const TypeInterner, id: u16) [:0]const u8 {
        return self.names.items[id];
    }

    /// Case-insensitive reverse lookup for `byType`.
    pub fn findId(self: *const TypeInterner, query: []const u8) ?u16 {
        // At most four comparisons are cheaper than folding and hashing a name
        // in the native type-diversity benchmark. Keep this scan bounded.
        if (self.names.items.len <= 4) {
            for (self.names.items, 0..) |existing, i| {
                if (std.ascii.eqlIgnoreCase(existing, query)) return @intCast(i);
            }
            return null;
        }
        return self.ids.get(query);
    }

    pub fn count(self: *const TypeInterner) usize {
        return self.names.items.len;
    }
};
