//! Immutable compare data for one opened record store. No revision or
//! reference-index pin escapes the build.
const std = @import("std");
const pin = @import("../pin.zig");
const ref_scan = @import("../ref_scan.zig");
const Control = @import("control.zig").Control;
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const routing = @import("routing.zig");
const Resolver = @import("resolve.zig").Resolver;

const SlotRank = struct {
    slot: u32,
    rank: u32,

    fn less(_: void, left: SlotRank, right: SlotRank) bool {
        return left.slot < right.slot;
    }
};

const Holder = struct {
    target: u32,
    slot: u32,

    fn less(_: void, left: Holder, right: Holder) bool {
        return left.target < right.target or (left.target == right.target and left.slot < right.slot);
    }
};

pub const Census = struct {
    roots: []identity.Root = &.{},
    by_slot: []SlotRank = &.{},
    irregular: []u32 = &.{},
    /// Base product ranks in slot order, for a single pass over member edges.
    products: []u32 = &.{},
    routing: routing.Routing = .{},
    holders: []Holder = &.{},
    dangling: []u32 = &.{},
    unresolved: []u32 = &.{},
    /// Includes cases where a capped audit could not identify every root.
    uncertified: @import("types.zig").Categories = .empty,

    /// An edit reaching an attachment forces a full scan (see covered()).
    attachments: ev.Attachments = .{},

    /// Finish the census using the root table and routing owned by the audit.
    pub fn index(census: *Census, a: std.mem.Allocator, base: *const pin.Borrow, table: *const ev.TypeTable, control: Control) !void {
        census.by_slot = try a.alloc(SlotRank, census.roots.len);

        var irregular: std.ArrayList(u32) = .empty;
        defer irregular.deinit(a);
        for (census.roots, census.by_slot, 0..) |root, *entry, rank| {
            try control.rows(.traversal, rank);
            entry.* = .{ .slot = root.slot, .rank = @intCast(rank) };
            if (!root.valid or census.collides(root.guid, rank)) try irregular.append(a, @intCast(rank));
        }
        census.irregular = try irregular.toOwnedSlice(a);
        try control.sort(a, .traversal, SlotRank, census.by_slot, {}, SlotRank.less);

        var products: std.ArrayList(u32) = .empty;
        defer products.deinit(a);
        for (census.by_slot, 0..) |entry, i| {
            try control.rows(.traversal, i);
            if (table.flagsOf(census.roots[entry.rank].type_id).product) try products.append(a, entry.rank);
        }
        census.products = try products.toOwnedSlice(a);

        try census.indexHolders(a, base, table, control);
    }

    pub fn deinit(self: *Census, a: std.mem.Allocator) void {
        self.attachments.deinit(a);
        a.free(self.roots);
        a.free(self.by_slot);
        a.free(self.irregular);
        a.free(self.products);
        self.routing.deinit(a);
        a.free(self.holders);
        a.free(self.dangling);
        a.free(self.unresolved);
        self.* = .{};
    }

    pub fn bytes(self: *const Census) usize {
        return self.attachments.bytes() + self.roots.len * @sizeOf(identity.Root) +
            self.by_slot.len * @sizeOf(SlotRank) + (self.irregular.len + self.products.len + self.dangling.len + self.unresolved.len) * @sizeOf(u32) +
            @as(usize, @intCast(self.routing.bytes())) + self.holders.len * @sizeOf(Holder);
    }

    fn collides(self: *const Census, guid: [22]u8, rank: usize) bool {
        // Invalid keys may sort between valid rows of the same group.
        return (rank != 0 and std.mem.eql(u8, &self.roots[rank - 1].guid, &guid)) or
            (rank + 1 < self.roots.len and std.mem.eql(u8, &self.roots[rank + 1].guid, &guid));
    }

    pub fn rankOf(self: *const Census, slot: u32) ?u32 {
        const i = std.sort.lowerBound(SlotRank, self.by_slot, slot, struct {
            fn compare(key: u32, entry: SlotRank) std.math.Order {
                return std.math.order(key, entry.slot);
            }
        }.compare);
        return if (i < self.by_slot.len and self.by_slot[i].slot == slot) self.by_slot[i].rank else null;
    }

    pub fn rootsWithGuid(roots: []const identity.Root, guid: [22]u8) []const identity.Root {
        const order = struct {
            fn compare(key: [22]u8, entry: identity.Root) std.math.Order {
                return std.mem.order(u8, &key, &entry.guid);
            }
        }.compare;
        const first = std.sort.lowerBound(identity.Root, roots, guid, order);
        const end = std.sort.upperBound(identity.Root, roots[first..], guid, order);
        return roots[first..][0..end];
    }

    pub fn holdersOf(self: *const Census, target: u32) []const Holder {
        const order = struct {
            fn compare(key: u32, entry: Holder) std.math.Order {
                return std.math.order(key, entry.target);
            }
        }.compare;
        const first = std.sort.lowerBound(Holder, self.holders, target, order);
        const end = std.sort.upperBound(Holder, self.holders[first..], target, order);
        return self.holders[first..][0..end];
    }

    fn indexHolders(self: *Census, a: std.mem.Allocator, base: *const pin.Borrow, table: *const ev.TypeTable, control: Control) !void {
        const store = base.snapshot.reader.file;
        var resolver: Resolver = .{};
        var holders: std.ArrayList(Holder) = .empty;
        defer holders.deinit(a);
        var dangling: std.ArrayList(u32) = .empty;
        defer dangling.deinit(a);
        for (0..store.count()) |slot| {
            try control.check(.walk, slot);
            const record = store.recordAt(slot) orelse unreachable;
            var bytes_poll = control.bytePoll(.record_scan);
            var refs = try ref_scan.Scanner.initPolling(record, &bytes_poll);
            var missing = false;
            var i: usize = 1;
            while (try refs.nextPolling(&bytes_poll)) |id| : (i += 1) {
                try control.rows(.walk, i);
                const target = resolver.baseSlot(base, id) orelse {
                    missing = true;
                    continue;
                };
                if (covered(table.flagsOf(store.type_ids[target]))) {
                    try holders.append(a, .{ .target = target, .slot = @intCast(slot) });
                }
            }
            if (missing) try dangling.append(a, @intCast(slot));
        }
        try control.sort(a, .walk, Holder, holders.items, {}, Holder.less);
        var n: usize = 0;
        for (holders.items, 0..) |edge, i| {
            try control.rows(.walk, i);
            if (n != 0 and std.meta.eql(holders.items[n - 1], edge)) continue;
            holders.items[n] = edge;
            n += 1;
        }
        holders.shrinkRetainingCapacity(n);
        self.holders = try holders.toOwnedSlice(a);
        self.dangling = try dangling.toOwnedSlice(a);
    }
};

/// Geometry and other anonymous targets use the scan path. Indexing their
/// references would make the census proportional to the geometry graph.
pub fn covered(flags: ev.TypeFlags) bool {
    return flags.root or flags.property or flags.quantity;
}

pub fn baseBorrow(endpoint: *const pin.Borrow, snapshot: *pin.Snapshot) pin.Borrow {
    snapshot.* = .{
        .stamp = endpoint.stamp(),
        .registry = endpoint.snapshot.registry,
        .allocator = undefined,
        .owner_overlay = null,
        .reader = endpoint.snapshot.reader,
        .bytes = 0,
    };
    snapshot.reader.overlay = null;
    return .{ .snapshot = snapshot };
}
