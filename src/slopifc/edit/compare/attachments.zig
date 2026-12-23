//! Inverse payloads belong to the anonymous node they describe. Exclude the
//! link back to that node so changing a shared layer does not pull unrelated
//! geometry into its hash. Sort by content, never by Express ID or file order.
const std = @import("std");
const ev = @import("evidence.zig");
const types = @import("types.zig");
const refs = @import("../ref_scan.zig");

const Edge = struct {
    target: u32,
    holder: u32,
    payload: ev.Digest,

    fn less(_: void, x: Edge, y: Edge) bool {
        if (x.target != y.target) return x.target < y.target;
        return std.mem.lessThan(u8, &x.payload.bytes, &y.payload.bytes);
    }
};

pub const Attachments = struct {
    edges: []Edge = &.{},
    targets: std.DynamicBitSetUnmanaged = .{},
    invalid: types.Categories = .empty,

    pub fn deinit(self: *Attachments, a: std.mem.Allocator) void {
        self.targets.deinit(a);
        a.free(self.edges);
        self.* = .{};
    }

    pub fn bytes(self: *const Attachments) usize {
        return self.edges.len * @sizeOf(Edge) + (self.targets.bit_length + 7) / 8;
    }

    pub fn contains(self: *const Attachments, slot: u32) bool {
        return slot < self.targets.bit_length and self.targets.isSet(slot);
    }

    pub fn of(self: *const Attachments, slot: u32) []const Edge {
        if (!self.contains(slot)) return &.{};
        const order = struct {
            fn compare(key: u32, edge: Edge) std.math.Order {
                return std.math.order(key, edge.target);
            }
        }.compare;
        const start = std.sort.lowerBound(Edge, self.edges, slot, order);
        const rest = self.edges[start..];
        return rest[0..std.sort.upperBound(Edge, rest, slot, order)];
    }

    pub fn build(self: *Attachments, main: *ev.Evidence, slots: []const u32) !void {
        if (slots.len == 0) return;
        const a = main.allocator;
        const borrow = main.borrow;
        const control = main.work.control orelse @import("control.zig").Control{};
        // Keep forward-only memo entries isolated from the augmented graph.
        var forward = try ev.Evidence.init(a, borrow, main.table, main.work, main.duplicates, main.limits.memo_entries, main.limits.depth);
        defer forward.deinit();
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(a);
        self.targets = try .initEmpty(a, borrow.slotBound());
        for (slots) |slot| {
            try main.work.charge(1, borrow);
            const row = borrow.rowAt(slot).?;
            const info = main.table.of(row.type_id);
            const category: types.Category = if (info.flags.inverse_properties) .properties else .representation;
            const raw = borrow.attribute(row, info.attachment_target) orelse {
                self.invalid.insert(category);
                continue;
            };
            var scan = refs.Scanner.initFragment(raw);
            var poll = control.bytePoll(.record_scan);
            var payload: ?ev.Digest = null;
            while (try scan.nextPolling(&poll)) |id| {
                try main.work.charge(1, borrow);
                const target = borrow.byId(id) orelse {
                    self.invalid.insert(category);
                    continue;
                };
                if (payload == null) payload = try forward.attachmentDigest(row, info.attachment_target);
                self.targets.set(target.slot);
                try edges.append(a, .{ .target = target.slot, .holder = slot, .payload = payload.? });
            }
            // IfcStyledItem.Item is optional for a forward-referenced style.
            if (payload == null and !(main.table.schema.attrIndex(row.type_id, "Item") != null and std.mem.eql(u8, std.mem.trim(u8, raw, " \r\n\t"), "$")))
                self.invalid.insert(category);
        }
        try control.sort(a, .hashing, Edge, edges.items, {}, Edge.less);
        self.edges = try edges.toOwnedSlice(a);
    }
};
