//! Explicit retained points over immutable M4-A snapshots. The caller holds
//! the owner lock for every operation except revokeAdmission and drain.
const std = @import("std");
const pin = @import("pin.zig");

pub const max_points = 16;
pub const max_point_snapshots = 8;

pub const Point = struct {
    name: ?[]const u8,
    snapshot: *pin.Snapshot,
};

pub const Selector = union(enum) {
    saved: ?pin.Stamp,
    revision: pin.Stamp,
    named: struct { name: []const u8, expected: ?pin.Stamp },
};

pub const Table = struct {
    // Snapshots still borrowed after a point is dropped no longer count
    // against the point quota. Their bytes stay charged to the owner.
    registry: pin.Registry = .{ .limits = .{ .max_snapshots = std.math.maxInt(u32) } },
    entries: std.ArrayList(Point) = .empty,
    saved: ?*pin.Snapshot = null,
    saved_stamp: ?pin.Stamp = null,
    save_generation: u64 = 0,

    pub fn validateName(name: []const u8) !void {
        if (name.len == 0 or name.len > 128 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidArgument;
        for ([_][]const u8{ "original", "saved", "current" }) |alias|
            if (std.mem.eql(u8, name, alias)) return error.InvalidArgument;
    }

    pub fn named(self: *const Table, name: []const u8) ?*pin.Snapshot {
        for (self.entries.items) |p| {
            if (p.name) |key| if (std.mem.eql(u8, key, name)) return p.snapshot;
        }
        return null;
    }

    pub fn revision(self: *const Table, stamp: pin.Stamp) ?*pin.Snapshot {
        for (self.entries.items) |p| if (p.snapshot.stamp.eql(stamp)) return p.snapshot;
        return null;
    }

    /// Resolve and acquire one reference under the caller's owner lock.
    pub fn acquire(self: *const Table, host: pin.Host, selector: Selector) !*pin.Snapshot {
        const snapshot = switch (selector) {
            .saved => |expected| saved: {
                const stamp = self.saved_stamp orelse pin.openedStamp(host);
                if (expected) |wanted| try pin.checkExpected(stamp, wanted);
                if (self.saved_stamp == null) return pin.acquireOpened(host);
                break :saved self.saved orelse return error.EndpointExpired;
            },
            .revision => |wanted| revision: {
                if (wanted.owner != host.identity) return error.WrongOwner;
                if (self.revision(wanted) orelse self.savedAt(wanted)) |point| break :revision point;
                if (wanted.eql(host.stamp())) return pin.acquire(host, wanted);
                if (wanted.eql(pin.openedStamp(host))) return pin.acquireOpened(host);
                return error.EndpointExpired;
            },
            .named => |request| named: {
                if (request.expected) |wanted| if (wanted.owner != host.identity) return error.WrongOwner;
                const point = self.named(request.name) orelse return error.EndpointExpired;
                if (request.expected) |wanted| try pin.checkExpected(point.stamp, wanted);
                break :named point;
            },
        };
        snapshot.retain();
        return snapshot;
    }

    pub fn snapshotCount(self: *const Table) u32 {
        var count: u32 = 0;
        for (self.entries.items, 0..) |p, i| {
            for (self.entries.items[0..i]) |before| {
                if (before.snapshot == p.snapshot) break;
            } else count += 1;
        }
        return count;
    }

    pub fn retain(self: *Table, host: pin.Host, name: ?[]const u8) !pin.Stamp {
        const stamp = host.stamp();
        if (name) |key| {
            try validateName(key);
            if (self.named(key) != null) return error.DuplicatePointName;
        } else for (self.entries.items) |p| {
            if (p.name == null and p.snapshot.stamp.eql(stamp)) return stamp;
        }
        const retained = self.revision(stamp);
        if (self.entries.items.len == max_points or
            (retained == null and self.snapshotCount() == max_point_snapshots)) return error.PinCapacity;
        const existing = retained orelse self.savedAt(stamp);

        const a = host.allocator;
        const owned_name = if (name) |key| try a.dupe(u8, key) else null;
        errdefer if (owned_name) |key| a.free(key);
        try self.entries.ensureUnusedCapacity(a, 1);
        const snapshot = if (existing) |p| blk: {
            p.retain();
            break :blk p;
        } else try self.buildSnapshot(host);
        self.entries.appendAssumeCapacity(.{ .name = owned_name, .snapshot = snapshot });
        return stamp;
    }

    fn buildSnapshot(self: *Table, host: pin.Host) !*pin.Snapshot {
        var source = host;
        source.registry = &self.registry;
        // No head is kept in this table; only an explicit point owns a lease.
        defer self.registry.invalidate();
        return pin.acquire(source, null);
    }

    fn savedAt(self: *const Table, stamp: pin.Stamp) ?*pin.Snapshot {
        const saved = self.saved orelse return null;
        return if (saved.stamp.eql(stamp)) saved else null;
    }

    pub fn nextSaveGeneration(self: *const Table) error{RevisionOverflow}!u64 {
        return std.math.add(u64, self.save_generation, 1) catch error.RevisionOverflow;
    }

    /// Called after the acknowledgement. An identical saved snapshot may be
    /// reused. Otherwise release the old lease before recomputing headroom.
    pub fn startAcknowledgement(self: *Table, stamp: pin.Stamp, generation: u64) bool {
        self.save_generation = generation;
        if (self.saved_stamp) |previous| {
            if (previous.eql(stamp) and self.saved != null) return false;
        }
        if (self.saved) |p| p.releaseLocked();
        self.saved = null;
        self.saved_stamp = stamp;
        return true;
    }

    /// A failed allocation expires the alias and preserves the M5 baseline.
    pub fn captureSaved(self: *Table, host: pin.Host) void {
        if (self.revision(host.stamp())) |snapshot| {
            snapshot.retain();
            self.saved = snapshot;
            return;
        }
        self.saved = self.buildSnapshot(host) catch null;
    }

    pub fn release(self: *Table, a: std.mem.Allocator, stamp: ?pin.Stamp, name: ?[]const u8) !void {
        for (self.entries.items, 0..) |p, i| {
            const matches = if (name) |key|
                if (p.name) |candidate| std.mem.eql(u8, key, candidate) else false
            else
                p.name == null and p.snapshot.stamp.eql(stamp.?);
            if (!matches) continue;
            self.remove(a, i);
            return;
        }
        return error.EndpointExpired;
    }

    fn remove(self: *Table, a: std.mem.Allocator, index: usize) void {
        const point = self.entries.orderedRemove(index);
        if (point.name) |key| a.free(key);
        point.snapshot.releaseLocked();
    }

    pub fn clearHistory(self: *Table, a: std.mem.Allocator) void {
        var i = self.entries.items.len;
        while (i != 0) {
            i -= 1;
            if (self.entries.items[i].name == null) self.remove(a, i);
        }
    }

    pub fn writeList(self: *const Table, host: pin.Host, w: *std.Io.Writer) !void {
        const current = host.stamp();
        const saved = self.saved_stamp orelse pin.openedStamp(host);
        try w.print("{{\"owner\":\"{d}\",\"current\":{{\"revision\":\"{d}\",\"storage\":\"{d}\"}},\"points\":[", .{ current.owner, current.revision, current.storage });
        try w.writeAll("{\"kind\":\"original\",\"revision\":\"0\",\"storage\":\"0\"}");
        try w.print(",{{\"kind\":\"saved\",\"revision\":\"{d}\",\"storage\":\"{d}\",\"save_generation\":\"{d}\",\"retained\":{}}}", .{
            saved.revision, saved.storage, self.save_generation, self.saved_stamp == null or self.saved != null,
        });
        for (self.entries.items) |point| {
            if (point.name) |name| {
                try w.writeAll(",{\"kind\":\"named\",\"name\":");
                try std.json.Stringify.value(name, .{}, w);
            } else {
                try w.writeAll(",{\"kind\":\"revision\"");
            }
            const stamp = point.snapshot.stamp;
            try w.print(",\"revision\":\"{d}\",\"storage\":\"{d}\"}}", .{ stamp.revision, stamp.storage });
        }
        try w.print("],\"capacity\":{{\"points\":{d},\"max_points\":{d},\"point_snapshots\":{d},\"max_point_snapshots\":{d},\"metadata_bytes\":\"{d}\"}}}}", .{
            self.entries.items.len, max_points, self.snapshotCount(), max_point_snapshots, self.registry.stats.metadata_bytes,
        });
    }

    pub fn deinit(self: *Table, a: std.mem.Allocator) void {
        while (self.entries.items.len != 0) self.remove(a, self.entries.items.len - 1);
        self.entries.deinit(a);
        self.entries = .empty;
        if (self.saved) |p| p.releaseLocked();
        self.saved = null;
    }
};
