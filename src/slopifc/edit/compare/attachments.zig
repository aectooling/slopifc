//! Inverse payloads belong to the node they describe. Exclude the
//! link back to that node so changing a shared layer does not pull unrelated
//! geometry into its hash. Sort by content, never by Express ID or file order.
const std = @import("std");
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const routing = @import("routing.zig");
const types = @import("types.zig");
const refs = @import("../ref_scan.zig");
const Control = @import("control.zig").Control;

const Context = struct {
    project: u32,
    duplicate: bool = false,
    used: bool = false,
};
const Contexts = std.AutoHashMapUnmanaged(u32, Context);

/// Only index declared project contexts when an operation exists. Most
/// contexts are distinct by content alone. For identical declarations,
/// distinguish a representation's context from an unused twin without
/// depending on STEP IDs, file order, or the geometry of the products.
fn indexContexts(forward: *ev.Evidence, roots: []const identity.Root, owners: *Contexts, invalid: *types.Categories) !void {
    const a = forward.allocator;
    const borrow = forward.borrow;
    const control = forward.work.control orelse Control{};
    var contexts: std.ArrayList(u32) = .empty;
    defer contexts.deinit(a);
    var seen: std.AutoHashMapUnmanaged([32]u8, u32) = .empty;
    defer seen.deinit(a);
    var duplicates = false;
    for (roots, 0..) |root, i| {
        try control.rows(.traversal, i);
        if (!forward.table.flagsOf(root.type_id).project) continue;
        contexts.clearRetainingCapacity();
        seen.clearRetainingCapacity();
        try routing.appendRefSlots(borrow, borrow.rowAt(root.slot).?, ev.project_contexts, &contexts, a, control);
        for (contexts.items) |slot| {
            try forward.work.charge(1, borrow);
            const owner = try owners.getOrPut(a, slot);
            if (owner.found_existing) {
                if (owner.value_ptr.project != root.slot) invalid.insert(.attributes);
                continue;
            }
            owner.value_ptr.* = .{ .project = root.slot };
            if (contexts.items.len == 1) continue;
            const first = try seen.getOrPut(a, (try forward.nodeDigest(slot)).bytes);
            if (!first.found_existing) {
                first.value_ptr.* = slot;
            } else {
                duplicates = true;
                owners.getPtr(first.value_ptr.*).?.duplicate = true;
                owner.value_ptr.duplicate = true;
            }
        }
    }
    if (!duplicates) return;
    const representation = forward.table.schema.entityIndex("IFCREPRESENTATION") orelse return;
    var rows = borrow.rowsOfType(representation, true);
    while (try control.nextRow(&rows)) |row| {
        try forward.work.charge(1, borrow);
        const ref = borrow.value(row, &.{0}) catch continue; // ContextOfItems
        if (ref.kind != .ref) continue;
        var ctx = borrow.byId(ref.ref) orelse continue;
        if (forward.table.is(ctx.type_id, forward.table.ids.geometric_subcontext)) {
            const parent = borrow.value(ctx, &.{6}) catch continue; // ParentContext
            if (parent.kind != .ref) continue;
            ctx = borrow.byId(parent.ref) orelse continue;
        }
        if (owners.getPtr(ctx.slot)) |owner| owner.used = true;
    }
}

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
        return self.edges.len * @sizeOf(Edge) + @divCeil(self.targets.bit_length, 8);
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

    pub fn build(self: *Attachments, main: *ev.Evidence, slots: []const u32, roots: []const identity.Root) !void {
        if (slots.len == 0) return;
        const a = main.allocator;
        const borrow = main.borrow;
        const control = main.work.control orelse Control{};
        // Keep forward-only memo entries isolated from the augmented graph.
        var forward = try ev.Evidence.init(a, borrow, main.table, main.work, main.duplicates, main.limits.memo_entries, main.limits.depth);
        defer forward.deinit();
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(a);
        var owners: Contexts = .empty;
        defer owners.deinit(a);
        var indexed_projects = false;
        self.targets = try .initEmpty(a, borrow.slotBound());
        for (slots) |slot| {
            try main.work.charge(1, borrow);
            const row = borrow.rowAt(slot).?;
            const info = main.table.of(row.type_id);
            if (info.flags.coordinate_operation) {
                // SourceCRS points back to a context. Attach the operation to
                // its project, never to the shared ContextOfItems reached by
                // every product. Keep both CRS references in the digest.
                if (!indexed_projects) {
                    try indexContexts(&forward, roots, &owners, &self.invalid);
                    indexed_projects = true;
                }
                const source = borrow.value(row, &.{0}) catch {
                    self.invalid.insert(.attributes);
                    continue;
                };
                const context = if (source.kind == .ref) borrow.byId(source.ref) else null;
                if (context == null) {
                    self.invalid.insert(.attributes);
                    continue;
                }
                const owner = owners.get(context.?.slot) orelse continue;
                var payload = try forward.nodeDigest(slot);
                if (owner.duplicate and owner.used) payload.bytes = try control.digest(.hashing, &([_]u8{'R'} ++ payload.bytes));
                self.targets.set(owner.project);
                try edges.append(a, .{ .target = owner.project, .holder = slot, .payload = payload });
                continue;
            }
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
