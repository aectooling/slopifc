//! Immutable compare data for one opened record store. No revision or
//! reference-index pin escapes the build.
//!
//! Built directly in a zero-hashing structural pass over the immutable base
//! store: roots (in slot order) + open-addressed GlobalId hash index, routing
//! edges, reverse holder edges for covered targets, placement validation, and
//! anonymous depth/cycle verification. Falls back to the full self-audit only
//! when a rare base anomaly (cycle, depth > 190, or incomplete attachment)
//! cannot be resolved structurally.
const std = @import("std");
const builtin = @import("builtin");
const pin = @import("../pin.zig");
const records = @import("../../parser/record_store.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ref_scan = @import("../ref_scan.zig");
const Control = @import("control.zig").Control;
const ev = @import("evidence.zig");
const identity = @import("identity.zig");
const placement = @import("placement.zig");
const routing = @import("routing.zig");
const types = @import("types.zig");
const units_mod = @import("units.zig");
const Resolver = @import("resolve.zig").Resolver;

pub const empty_rank: u32 = std.math.maxInt(u32);

const Holder = struct {
    target: u32,
    slot: u32,

    fn less(_: void, left: Holder, right: Holder) bool {
        return left.target < right.target or (left.target == right.target and left.slot < right.slot);
    }
};

pub const BuildOutcome = struct {
    needs_full_audit: bool = false,
};

pub const Census = struct {
    /// Base roots in ascending `slot` order (`rankOf` binary-searches directly).
    roots: []identity.Root = &.{},
    /// Open-addressed hash table with one bucket head per distinct valid 22-byte GlobalId.
    guid_table: []u32 = &.{},
    /// Intrusive rank-indexed next pointer chaining duplicate ranks within each GUID bucket.
    guid_next: []u32 = &.{},
    /// Total open-addressing probe steps performed while building `guid_table`.
    guid_insert_probes: usize = 0,
    /// Ranks of base roots with an invalid or duplicated GlobalId.
    irregular: []u32 = &.{},
    routing: routing.Routing = .{},
    holders: []Holder = &.{},
    dangling: []u32 = &.{},
    unresolved: []u32 = &.{},
    /// Includes cases where a capped audit could not identify every root.
    uncertified: types.Categories = .empty,
    /// An edit reaching an attachment forces a full scan (see covered()).
    attachments: ev.Attachments = .{},

    /// Populate all census structures without hashing normal base rows.
    /// Returns `needs_full_audit = true` if a rare base anomaly requires the
    /// full `(base, base)` audit to determine `unresolved` / `uncertified`.
    pub fn buildFast(self: *Census, a: std.mem.Allocator, base: *const pin.Borrow, table: *const ev.TypeTable, control: Control) !BuildOutcome {
        const store = base.snapshot.reader.file;
        const count = store.count();

        // Exact root count and presence flags from RecordStore metadata.
        var root_cap: usize = 0;
        var has_attachments = false;
        var has_products = false;
        var has_local_placements = false;
        if (store.present_types.len != 0 and store.type_counts.len != 0) {
            for (store.present_types) |tid| {
                const flags = table.flagsOf(tid);
                const c = store.type_counts[tid];
                if (flags.root) root_cap += c;
                if (flags.inverse_properties or flags.inverse_presentation) has_attachments = true;
                if (flags.product) has_products = true;
                if (flags.local_placement) has_local_placements = true;
            }
        } else {
            for (store.type_ids, 0..) |tid, i| {
                try control.rows(.traversal, i);
                const flags = table.flagsOf(tid);
                if (flags.root) root_cap += 1;
                if (flags.inverse_properties or flags.inverse_presentation) has_attachments = true;
                if (flags.product) has_products = true;
                if (flags.local_placement) has_local_placements = true;
            }
        }

        // Phase 1: Collect roots in ascending slot order, build GlobalId hash table,
        // find irregular roots (invalid / duplicate GUIDs), relationship slots and attachment slots.
        var roots: std.ArrayList(identity.Root) = .empty;
        errdefer roots.deinit(a);
        try roots.ensureTotalCapacityPrecise(a, root_cap);

        var guid_index = try GuidBuilder.init(self, a, root_cap);
        defer guid_index.deinit(a);

        var irregular_bits = try std.DynamicBitSetUnmanaged.initEmpty(a, root_cap);
        defer irregular_bits.deinit(a);
        var rel_slots: std.ArrayList(u32) = .empty;
        defer rel_slots.deinit(a);
        var attachment_slots: std.ArrayList(u32) = .empty;
        defer attachment_slots.deinit(a);

        for (0..count) |slot| {
            try control.rows(.traversal, slot);
            const tid = store.type_ids[slot];
            const flags = table.flagsOf(tid);
            if (has_attachments and (flags.inverse_properties or flags.inverse_presentation)) {
                try attachment_slots.append(a, @intCast(slot));
            }
            if (!flags.root) continue;
            const row: pin.Row = .{ .slot = @intCast(slot), .id = store.express_ids.at(slot), .type_id = tid };
            const root = identity.describe(base, row);
            const rank: u32 = @intCast(roots.items.len);
            try roots.append(a, root);
            if (flags.relationship and routing.spec(table, tid) != null) {
                try rel_slots.append(a, @intCast(slot));
            }
            if (!root.valid) {
                if (rank < irregular_bits.bit_length) irregular_bits.set(rank);
            } else {
                guid_index.insert(self, roots.items, &irregular_bits, rank, root.guid);
            }
        }
        guid_index.deinit(a);

        const irregular_count = irregular_bits.count();
        var irregular: std.ArrayList(u32) = .empty;
        errdefer irregular.deinit(a);
        try irregular.ensureTotalCapacityPrecise(a, irregular_count);
        var irregular_slots: std.DynamicBitSetUnmanaged = .{};
        defer irregular_slots.deinit(a);
        if (irregular_count != 0) {
            irregular_slots = try std.DynamicBitSetUnmanaged.initEmpty(a, count);
            var it = irregular_bits.iterator(.{});
            var k: usize = 0;
            while (it.next()) |rank| : (k += 1) {
                try control.rows(.traversal, k);
                irregular.appendAssumeCapacity(@intCast(rank));
                irregular_slots.set(roots.items[rank].slot);
            }
        }

        self.roots = try roots.toOwnedSlice(a);
        self.irregular = try irregular.toOwnedSlice(a);

        // Phase 2: Build routing directly from relationship slots.
        self.routing = try routing.buildFromSlots(a, base, table, rel_slots.items, control);

        // Phase 3: Single-pass reference scan for covered holders, dangling refs,
        // anonymous depth bound and uncovered anomalies (parallelized across chunks on native).
        const anon_depth = try a.alloc(u8, count);
        defer a.free(anon_depth);
        @memset(anon_depth, 0);

        var tainted: std.DynamicBitSetUnmanaged = .{};
        defer tainted.deinit(a);
        var has_uncovered_anomaly = false;
        var has_forward_anon_edge = false;
        var has_deep_anon = false;

        var holders: std.ArrayList(Holder) = .empty;
        errdefer holders.deinit(a);
        var dangling: std.ArrayList(u32) = .empty;
        errdefer dangling.deinit(a);
        var holders_sorted = true;
        var max_holder_target: u32 = 0;

        try scanReferences(
            a,
            base,
            table,
            &irregular_slots,
            anon_depth,
            &holders,
            &dangling,
            &tainted,
            &holders_sorted,
            &max_holder_target,
            &has_uncovered_anomaly,
            &has_forward_anon_edge,
            &has_deep_anon,
            control,
        );

        if (!holders_sorted) {
            try radixSortHolders(a, holders.items, max_holder_target, control);
        }
        var n_holders: usize = 0;
        for (holders.items, 0..) |edge, i| {
            try control.rows(.walk, i);
            if (n_holders != 0 and std.meta.eql(holders.items[n_holders - 1], edge)) continue;
            holders.items[n_holders] = edge;
            n_holders += 1;
        }
        holders.shrinkRetainingCapacity(n_holders);
        self.holders = try holders.toOwnedSlice(a);
        self.dangling = try dangling.toOwnedSlice(a);

        // Phase 4: Verify exact anonymous depth / acyclicity when any non-root row
        // references a higher slot (e.g. top-down STEP ordering).
        if (has_forward_anon_edge and !has_deep_anon) {
            has_deep_anon = try verifyAnonDepth(a, base, table, anon_depth, control);
        }

        // Phase 5: Validate project units (single IfcProject, O(1)).
        var dummy_dups: ev.GuidSet = .empty;
        defer dummy_dups.deinit(a);
        var work: ev.Work = .{ .control = control };
        const default_limits: types.Limits = .{};
        {
            var unit_ev = try ev.Evidence.init(a, base, table, &work, &dummy_dups, 0, default_limits.depth);
            defer unit_ev.deinit();
            var units = try units_mod.resolve(a, &unit_ev);
            defer units.deinit(a);
            for (units.entries.items, 0..) |entry, i| {
                try control.rows(.traversal, i);
                if (units_mod.compare(entry.unit, entry.unit) != .equivalent) {
                    self.uncertified.insert(.placement);
                    self.uncertified.insert(.representation);
                    self.uncertified.insert(.properties);
                    break;
                }
            }
        }

        // Phase 6: Build inverse attachments if any exist in the base store.
        if (attachment_slots.items.len != 0) {
            for (self.irregular, 0..) |rank, i| {
                try control.rows(.traversal, i);
                const root = self.roots[rank];
                if (root.valid) try dummy_dups.put(a, root.guid, {});
            }
            var att_ev = try ev.Evidence.init(a, base, table, &work, &dummy_dups, default_limits.memo_entries, default_limits.depth);
            defer att_ev.deinit();
            try self.attachments.build(&att_ev, attachment_slots.items);
            for (self.attachments.edges, 0..) |edge, i| {
                try control.rows(.traversal, i);
                if (edge.payload.flags.incomplete()) {
                    has_deep_anon = true;
                    break;
                }
            }
        }

        if (has_deep_anon) return .{ .needs_full_audit = true };

        // Phase 7: Validate placements & propagate any uncovered anomalies to owning roots.
        var unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer unresolved.deinit(a);

        if (has_products) {
            const deep_placement = try validatePlacements(a, base, table, self.roots, has_local_placements, &unresolved, control);
            if (deep_placement) return .{ .needs_full_audit = true };
        }

        if (has_uncovered_anomaly) {
            const overflow = try propagateTaint(a, base, table, &tainted, &unresolved, control);
            if (overflow) return .{ .needs_full_audit = true };
        }

        const issue_cap = default_limits.issues;
        if (unresolved.count() + self.irregular.len >= issue_cap) {
            return .{ .needs_full_audit = true };
        }

        if (unresolved.count() != 0) {
            self.unresolved = try a.alloc(u32, unresolved.count());
            var slots = unresolved.keyIterator();
            for (self.unresolved, 0..) |*slot, i| {
                try control.rows(.traversal, i);
                slot.* = slots.next().?.*;
            }
        }
        return .{ .needs_full_audit = false };
    }

    /// Finish indexing when populated via the rare full-audit fallback.
    pub fn indexFromAudit(census: *Census, a: std.mem.Allocator, base: *const pin.Borrow, table: *const ev.TypeTable, control: Control) !void {
        // Ensure roots are in ascending slot order for direct binary search.
        try control.sort(a, .traversal, identity.Root, census.roots, {}, struct {
            fn less(_: void, left: identity.Root, right: identity.Root) bool {
                return left.slot < right.slot;
            }
        }.less);

        const root_count = census.roots.len;
        var guid_index = try GuidBuilder.init(census, a, root_count);
        defer guid_index.deinit(a);

        var irregular_bits = try std.DynamicBitSetUnmanaged.initEmpty(a, root_count);
        defer irregular_bits.deinit(a);
        for (census.roots, 0..) |root, rank| {
            try control.rows(.traversal, rank);
            if (!root.valid) {
                irregular_bits.set(rank);
            } else {
                guid_index.insert(census, census.roots, &irregular_bits, @intCast(rank), root.guid);
            }
        }
        guid_index.deinit(a);
        var irregular: std.ArrayList(u32) = .empty;
        defer irregular.deinit(a);
        try irregular.ensureTotalCapacityPrecise(a, irregular_bits.count());
        var it = irregular_bits.iterator(.{});
        var k: usize = 0;
        while (it.next()) |rank| : (k += 1) {
            try control.rows(.traversal, k);
            irregular.appendAssumeCapacity(@intCast(rank));
        }
        census.irregular = try irregular.toOwnedSlice(a);
        try census.indexHolders(a, base, table, control);
    }

    pub fn deinit(self: *Census, a: std.mem.Allocator) void {
        self.attachments.deinit(a);
        a.free(self.roots);
        a.free(self.guid_table);
        a.free(self.guid_next);
        a.free(self.irregular);
        self.routing.deinit(a);
        a.free(self.holders);
        a.free(self.dangling);
        a.free(self.unresolved);
        self.* = .{};
    }

    pub fn bytes(self: *const Census) usize {
        return self.attachments.bytes() + self.roots.len * @sizeOf(identity.Root) +
            (self.guid_table.len + self.guid_next.len + self.irregular.len + self.dangling.len + self.unresolved.len) * @sizeOf(u32) +
            @as(usize, @intCast(self.routing.bytes())) + self.holders.len * @sizeOf(Holder);
    }

    pub fn rankOf(self: *const Census, slot: u32) ?u32 {
        const i = std.sort.lowerBound(identity.Root, self.roots, slot, struct {
            fn compare(key: u32, entry: identity.Root) std.math.Order {
                return std.math.order(key, entry.slot);
            }
        }.compare);
        return if (i < self.roots.len and self.roots[i].slot == slot) @intCast(i) else null;
    }

    /// Append every valid base root rank whose GlobalId equals `guid`, in ascending rank order.
    pub fn appendRootsWithGuid(self: *const Census, guid: [22]u8, a: std.mem.Allocator, out: *std.ArrayList(u32)) !void {
        if (self.guid_table.len == 0) return;
        const mask = self.guid_table.len - 1;
        var idx = hashGuid(guid) & mask;
        while (true) : (idx = (idx + 1) & mask) {
            const head = self.guid_table[idx];
            if (head == empty_rank) break;
            const root = self.roots[head];
            if (root.valid and std.mem.eql(u8, &root.guid, &guid)) {
                var cur = head;
                while (cur != empty_rank) : (cur = self.guid_next[cur]) {
                    try out.append(a, cur);
                }
                break;
            }
        }
    }

    /// Binary search over a GUID-sorted slice of roots (`delta.roots[side]`).
    pub fn rootsWithGuidSorted(roots: []const identity.Root, guid: [22]u8) []const identity.Root {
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
        var holders_sorted = true;
        var max_target: u32 = 0;
        for (0..store.count()) |slot| {
            try control.rows(.walk, slot);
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
                    const edge: Holder = .{ .target = target, .slot = @intCast(slot) };
                    if (holders.items.len != 0 and Holder.less({}, edge, holders.items[holders.items.len - 1])) {
                        holders_sorted = false;
                    }
                    if (target > max_target) max_target = target;
                    try holders.append(a, edge);
                }
            }
            if (missing) try dangling.append(a, @intCast(slot));
        }
        if (!holders_sorted) try radixSortHolders(a, holders.items, max_target, control);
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

const GuidBuilder = struct {
    tails: []u32 = &.{},

    fn init(census: *Census, a: std.mem.Allocator, root_count: usize) !GuidBuilder {
        std.debug.assert(census.guid_table.len == 0 and census.guid_next.len == 0);
        if (root_count == 0) return .{};
        const table_len: usize = try std.math.ceilPowerOfTwo(usize, @max(16, root_count * 2));
        census.guid_table = try a.alloc(u32, table_len);
        @memset(census.guid_table, empty_rank);
        census.guid_next = try a.alloc(u32, root_count);
        @memset(census.guid_next, empty_rank);
        const tails = try a.alloc(u32, table_len);
        @memset(tails, empty_rank);
        return .{ .tails = tails };
    }

    fn deinit(self: *GuidBuilder, a: std.mem.Allocator) void {
        a.free(self.tails);
        self.tails = &.{};
    }

    fn insert(
        self: *GuidBuilder,
        census: *Census,
        roots: []const identity.Root,
        irregular_bits: *std.DynamicBitSetUnmanaged,
        rank: u32,
        guid: [22]u8,
    ) void {
        if (census.guid_table.len == 0) return;
        std.debug.assert(rank < census.guid_next.len);
        const mask = census.guid_table.len - 1;
        var idx = hashGuid(guid) & mask;
        while (true) : (idx = (idx + 1) & mask) {
            census.guid_insert_probes += 1;
            const head = census.guid_table[idx];
            if (head == empty_rank) {
                census.guid_table[idx] = rank;
                self.tails[idx] = rank;
                return;
            }
            if (std.mem.eql(u8, &roots[head].guid, &guid)) {
                if (head < irregular_bits.bit_length) irregular_bits.set(head);
                if (rank < irregular_bits.bit_length) irregular_bits.set(rank);
                census.guid_next[self.tails[idx]] = rank;
                self.tails[idx] = rank;
                return;
            }
        }
    }
};

fn hashGuid(guid: [22]u8) usize {
    const a_word = std.mem.readInt(u64, guid[0..8], .little);
    const b_word = std.mem.readInt(u64, guid[8..16], .little);
    const c_word = std.mem.readInt(u64, guid[14..22], .little);
    var h = a_word ^ (b_word *% 0x9e3779b97f4a7c15) ^ (c_word *% 0xbf58476d1ce4e5b9);
    h ^= h >> 30;
    h *%= 0xbf58476d1ce4e5b9;
    h ^= h >> 27;
    return @truncate(h);
}

/// Stable 8-bit LSD radix sort by `Holder.target`. Preserves the ascending
/// `Holder.slot` order produced by scanning `0..store.count()`.
fn radixSortHolders(a: std.mem.Allocator, items: []Holder, max_target: u32, control: Control) !void {
    if (items.len <= 256) {
        try control.sort(a, .walk, Holder, items, {}, Holder.less);
        return;
    }
    const scratch = try a.alloc(Holder, items.len);
    defer a.free(scratch);
    var src = items;
    var dst = scratch;
    var shift: u5 = 0;
    while (true) {
        var counts: [256]usize = @splat(0);
        for (src, 0..) |edge, i| {
            try control.rows(.walk, i);
            counts[(edge.target >> shift) & 0xFF] += 1;
        }
        var offset: usize = 0;
        for (&counts) |*c| {
            const n = c.*;
            c.* = offset;
            offset += n;
        }
        for (src, 0..) |edge, i| {
            try control.rows(.walk, i);
            const bucket = (edge.target >> shift) & 0xFF;
            dst[counts[bucket]] = edge;
            counts[bucket] += 1;
        }
        std.mem.swap([]Holder, &src, &dst);
        if (shift == 24 or (max_target >> shift) <= 0xFF) break;
        shift += 8;
    }
    if (src.ptr != items.ptr) {
        var at: usize = 0;
        while (at < items.len) : (at += 256) {
            try control.check(.walk, at);
            const end = @min(at + 256, items.len);
            @memcpy(items[at..end], src[at..end]);
        }
    }
}

/// Non-recursive DFS proving no anonymous subgraph has a cycle or exceeds
/// depth 190. Returns true when a cycle or deep chain requires the full audit.
fn verifyAnonDepth(a: std.mem.Allocator, base: *const pin.Borrow, table: *const ev.TypeTable, state: []u8, control: Control) !bool {
    const store = base.snapshot.reader.file;
    const count = store.count();
    @memset(state, 0);

    const Frame = struct {
        slot: u32,
        scanner: ref_scan.Scanner,
        max_child: u8,
    };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a);
    var resolver: Resolver = .{};

    for (0..count) |start| {
        try control.rows(.walk, start);
        if (table.flagsOf(store.type_ids[start]).root or state[start] != 0) continue;
        const record = store.recordAt(start) orelse unreachable;
        state[start] = 1;
        try stack.append(a, .{ .slot = @intCast(start), .scanner = ref_scan.Scanner.init(record), .max_child = 0 });
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            var bytes_poll = control.bytePoll(.record_scan);
            if (try top.scanner.nextPolling(&bytes_poll)) |id| {
                const target = resolver.baseSlot(base, id) orelse continue;
                if (table.flagsOf(store.type_ids[target]).root) continue;
                const st = state[target];
                if (st == 1) return true; // Cycle among anonymous rows.
                if (st >= 2) {
                    const ch = (st - 2) +| 1;
                    if (ch > top.max_child) top.max_child = ch;
                    if (top.max_child > 190) return true;
                } else {
                    if (stack.items.len > 191) return true;
                    state[target] = 1;
                    const target_rec = store.recordAt(target) orelse unreachable;
                    try stack.append(a, .{ .slot = target, .scanner = ref_scan.Scanner.init(target_rec), .max_child = 0 });
                }
            } else {
                const finished = stack.pop().?;
                const h = @min(finished.max_child, 253);
                state[finished.slot] = h + 2;
                if (h > 190) return true;
                if (stack.items.len != 0) {
                    const parent = &stack.items[stack.items.len - 1];
                    const ch = h +| 1;
                    if (ch > parent.max_child) parent.max_child = ch;
                    if (parent.max_child > 190) return true;
                }
            }
        }
    }
    return false;
}

/// Validate every product's `ObjectPlacement` and every referenced
/// `IfcLocalPlacement` chain without building transforms or HashMaps.
/// Returns true only if a placement chain exceeds 252 levels (rare fallback).
fn validatePlacements(
    a: std.mem.Allocator,
    base: *const pin.Borrow,
    table: *const ev.TypeTable,
    roots: []const identity.Root,
    has_local_placements: bool,
    unresolved: *std.AutoHashMapUnmanaged(u32, void),
    control: Control,
) !bool {
    const store = base.snapshot.reader.file;
    const count = store.count();
    // 0 = unvisited, 1 = on stack (cycle), 2 = invalid, 3..255 = valid (height = state - 3)
    const pstate: []u8 = if (has_local_placements) try a.alloc(u8, count) else &.{};
    defer if (has_local_placements) a.free(pstate);
    if (has_local_placements) @memset(pstate, 0);

    var resolver: Resolver = .{};
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a);

    for (roots, 0..) |root, i| {
        try control.rows(.traversal, i);
        const info = table.of(root.type_id);
        if (!info.flags.product or info.placement == ev.none16) continue;
        const row: pin.Row = .{ .slot = root.slot, .id = root.id, .type_id = root.type_id };
        const raw = base.attribute(row, info.placement) orelse continue;
        const value = lazy.scan(raw) orelse continue;
        if (value.kind == .omitted) continue;
        if (value.kind != .ref) {
            try unresolved.put(a, root.slot, {});
            continue;
        }
        const target = resolver.baseSlot(base, value.ref) orelse {
            try unresolved.put(a, root.slot, {});
            continue;
        };
        if (!table.is(store.type_ids[target], table.ids.local_placement)) {
            try unresolved.put(a, root.slot, {});
            continue;
        }
        if (pstate[target] >= 3) continue;
        if (pstate[target] == 2) {
            try unresolved.put(a, root.slot, {});
            continue;
        }
        // Walk the IfcLocalPlacement chain iteratively.
        stack.clearRetainingCapacity();
        var cur = target;
        var result_state: u8 = 3; // height 0 valid
        while (true) {
            const st = pstate[cur];
            if (st >= 3) {
                result_state = st;
                break;
            }
            if (st == 1 or st == 2) {
                result_state = 2;
                break;
            }
            if (stack.items.len > 252) return true;
            pstate[cur] = 1;
            try stack.append(a, cur);
            const precord = store.recordAt(cur) orelse {
                result_state = 2;
                break;
            };
            var pattrs = records.AttrIterator.init(precord);
            const parent_raw = pattrs.next();
            const rel_raw = pattrs.next() orelse {
                result_state = 2;
                break;
            };
            if (!validAxisPlacementRaw(base, table, &resolver, rel_raw)) {
                result_state = 2;
                break;
            }
            const p_raw = parent_raw orelse {
                result_state = 3;
                break;
            };
            const parent_val = lazy.scan(p_raw) orelse {
                result_state = 3;
                break;
            };
            if (parent_val.kind != .ref) {
                result_state = 3;
                break;
            }
            const parent_slot = resolver.baseSlot(base, parent_val.ref) orelse {
                result_state = 2;
                break;
            };
            if (!table.is(store.type_ids[parent_slot], table.ids.local_placement)) {
                result_state = 2;
                break;
            }
            cur = parent_slot;
        }
        if (result_state == 2) {
            for (stack.items) |s| pstate[s] = 2;
            try unresolved.put(a, root.slot, {});
        } else {
            var height: u16 = result_state - 3;
            while (stack.pop()) |s| {
                if (height > 252) return true;
                pstate[s] = @intCast(height + 3);
                height += 1;
            }
        }
    }
    return false;
}

fn validAxisPlacementRaw(base: *const pin.Borrow, table: *const ev.TypeTable, resolver: *Resolver, raw: []const u8) bool {
    const value = lazy.scan(raw) orelse return false;
    if (value.kind != .ref) return false;
    const slot = resolver.baseSlot(base, value.ref) orelse return false;
    const store = base.snapshot.reader.file;
    const tid = store.type_ids[slot];
    const three = table.is(tid, table.ids.axis3d);
    if (!three and !table.is(tid, table.ids.axis2d)) return false;

    const record = store.recordAt(slot) orelse return false;
    var attrs = records.AttrIterator.init(record);
    const a0 = attrs.next() orelse return false;
    const origin = readPointRaw(base, table, resolver, a0) orelse return false;
    const a1 = attrs.next();
    if (three) {
        const a2 = attrs.next();
        const o1 = a1 == null or isOmitted(a1.?);
        const o2 = a2 == null or isOmitted(a2.?);
        if (o1 and o2) return true;
        var z: [3]f64 = .{ 0, 0, 1 };
        var x: [3]f64 = .{ 1, 0, 0 };
        if (!o1) z = readDirection(base, table, resolver, a1.?) orelse return false;
        if (!o2) x = readDirection(base, table, resolver, a2.?) orelse return false;
        return placement.axisTransform(origin, z, x) != null;
    } else {
        if (a1 == null or isOmitted(a1.?)) return true;
        const x = readDirection(base, table, resolver, a1.?) orelse return false;
        return placement.axisTransform(origin, .{ 0, 0, 1 }, x) != null;
    }
}

inline fn isOmitted(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or (trimmed.len == 1 and trimmed[0] == '$')) return true;
    if (trimmed[0] == '#') return false;
    const value = lazy.scan(trimmed) orelse return true;
    return value.kind == .omitted;
}

fn readPointRaw(base: *const pin.Borrow, table: *const ev.TypeTable, resolver: *Resolver, raw: []const u8) ?[3]f64 {
    const value = lazy.scan(raw) orelse return null;
    if (value.kind != .ref) return null;
    const slot = resolver.baseSlot(base, value.ref) orelse return null;
    const store = base.snapshot.reader.file;
    const tid = store.type_ids[slot];
    if (!table.is(tid, table.ids.cartesian_point)) return null;
    const record = store.recordAt(slot) orelse return null;
    var attrs = records.AttrIterator.init(record);
    return placement.coordinatesFromRaw(attrs.next() orelse return null);
}

fn readDirection(base: *const pin.Borrow, table: *const ev.TypeTable, resolver: *Resolver, raw: []const u8) ?[3]f64 {
    const value = lazy.scan(raw) orelse return null;
    if (value.kind != .ref) return null;
    const slot = resolver.baseSlot(base, value.ref) orelse return null;
    const store = base.snapshot.reader.file;
    const tid = store.type_ids[slot];
    if (!table.is(tid, table.ids.direction)) return null;
    const record = store.recordAt(slot) orelse return null;
    var attrs = records.AttrIterator.init(record);
    return placement.coordinatesFromRaw(attrs.next() orelse return null);
}

/// Propagate uncovered anomalies (e.g. a dangling reference inside an anonymous
/// geometry row) upward to owning roots. Returns true if it exceeds bounds and
/// should fall back to the full self-audit.
fn propagateTaint(
    a: std.mem.Allocator,
    base: *const pin.Borrow,
    table: *const ev.TypeTable,
    tainted: *std.DynamicBitSetUnmanaged,
    unresolved: *std.AutoHashMapUnmanaged(u32, void),
    control: Control,
) !bool {
    const store = base.snapshot.reader.file;
    const count = store.count();
    var resolver: Resolver = .{};
    var pass: u32 = 0;
    while (pass < 16) : (pass += 1) {
        var changed = false;
        for (0..count) |slot| {
            try control.rows(.walk, slot);
            if (tainted.isSet(slot)) continue;
            const tid = store.type_ids[slot];
            const flags = table.flagsOf(tid);
            const record = store.recordAt(slot) orelse unreachable;
            var bytes_poll = control.bytePoll(.record_scan);
            var refs = try ref_scan.Scanner.initPolling(record, &bytes_poll);
            while (try refs.nextPolling(&bytes_poll)) |id| {
                const target = resolver.baseSlot(base, id) orelse continue;
                if (!tainted.isSet(target)) continue;
                if (flags.root) {
                    try unresolved.put(a, @intCast(slot), {});
                    if (unresolved.count() >= 1024) return true;
                } else {
                    tainted.set(slot);
                    changed = true;
                }
                break;
            }
        }
        if (!changed) return false;
    }
    return true;
}

const ChunkResult = struct {
    holders: std.ArrayList(Holder) = .empty,
    dangling: std.ArrayList(u32) = .empty,
    tainted_slots: std.ArrayList(u32) = .empty,
    holders_sorted: bool = true,
    max_holder_target: u32 = 0,
    max_local_depth: u8 = 0,
    has_forward_anon_edge: bool = false,
    has_deep_anon: bool = false,
    err: ?anyerror = null,

    fn deinit(self: *ChunkResult, a: std.mem.Allocator) void {
        self.holders.deinit(a);
        self.dangling.deinit(a);
        self.tainted_slots.deinit(a);
    }
};

fn scanChunk(
    a: std.mem.Allocator,
    base: *const pin.Borrow,
    table: *const ev.TypeTable,
    irregular_slots: *const std.DynamicBitSetUnmanaged,
    anon_depth: []u8,
    start: usize,
    end: usize,
    control: Control,
    out: *ChunkResult,
) !void {
    const store = base.snapshot.reader.file;
    var resolver: Resolver = .{};
    for (start..end) |slot| {
        try control.rows(.walk, slot - start);
        const tid = store.type_ids[slot];
        const flags = table.flagsOf(tid);
        const record = store.recordAt(slot) orelse unreachable;
        var bytes_poll = control.bytePoll(.record_scan);
        var refs = try ref_scan.Scanner.initPolling(record, &bytes_poll);
        var missing = false;
        var max_d: u16 = 0;
        var i: usize = 1;
        while (try refs.nextPolling(&bytes_poll)) |id| : (i += 1) {
            try control.rows(.walk, i);
            const target = resolver.baseSlot(base, id) orelse {
                missing = true;
                continue;
            };
            const tflags = table.flagsOf(store.type_ids[target]);
            if (covered(tflags)) {
                const edge: Holder = .{ .target = target, .slot = @intCast(slot) };
                if (out.holders.items.len != 0 and Holder.less({}, edge, out.holders.items[out.holders.items.len - 1])) {
                    out.holders_sorted = false;
                }
                if (target > out.max_holder_target) out.max_holder_target = target;
                try out.holders.append(a, edge);
            }
            if (!flags.root) {
                if (tflags.root) {
                    if (irregular_slots.bit_length != 0 and irregular_slots.isSet(target)) {
                        try out.tainted_slots.append(a, @intCast(slot));
                    }
                } else {
                    if (target < slot) {
                        if (target >= start) {
                            const d = @as(u16, anon_depth[target]) + 1;
                            if (d > max_d) max_d = d;
                        }
                    } else {
                        out.has_forward_anon_edge = true;
                    }
                }
            }
        }
        if (missing) {
            try out.dangling.append(a, @intCast(slot));
            if (!covered(flags)) try out.tainted_slots.append(a, @intCast(slot));
        }
        if (!flags.root) {
            const clamped: u8 = @intCast(@min(max_d, 255));
            anon_depth[slot] = clamped;
            if (clamped > out.max_local_depth) out.max_local_depth = clamped;
            if (max_d > 190) out.has_deep_anon = true;
        }
    }
}

fn scanReferences(
    a: std.mem.Allocator,
    base: *const pin.Borrow,
    table: *const ev.TypeTable,
    irregular_slots: *const std.DynamicBitSetUnmanaged,
    anon_depth: []u8,
    holders: *std.ArrayList(Holder),
    dangling: *std.ArrayList(u32),
    tainted: *std.DynamicBitSetUnmanaged,
    holders_sorted: *bool,
    max_holder_target: *u32,
    has_uncovered_anomaly: *bool,
    has_forward_anon_edge: *bool,
    has_deep_anon: *bool,
    control: Control,
) !void {
    const store = base.snapshot.reader.file;
    const count = store.count();
    const max_workers: usize = 8;
    const can_parallel = !builtin.single_threaded and count >= 32_768 and control.poll == null and control.probe == null;
    const worker_count: usize = if (can_parallel) @min(max_workers, @max(@as(usize, 1), std.Thread.getCpuCount() catch 1)) else 1;

    if (worker_count <= 1) {
        var single: ChunkResult = .{};
        defer single.deinit(a);
        try scanChunk(a, base, table, irregular_slots, anon_depth, 0, count, control, &single);
        holders.* = single.holders;
        single.holders = .empty;
        dangling.* = single.dangling;
        single.dangling = .empty;
        holders_sorted.* = single.holders_sorted;
        max_holder_target.* = single.max_holder_target;
        has_forward_anon_edge.* = single.has_forward_anon_edge;
        has_deep_anon.* = single.has_deep_anon;
        if (single.tainted_slots.items.len != 0) {
            tainted.* = try std.DynamicBitSetUnmanaged.initEmpty(a, count);
            for (single.tainted_slots.items) |slot| tainted.set(slot);
            has_uncovered_anomaly.* = true;
        }
        return;
    }

    var chunks: [max_workers]ChunkResult = @splat(.{});
    defer for (chunks[0..worker_count]) |*chunk| chunk.deinit(a);
    var threads: [max_workers]?std.Thread = @splat(null);
    const chunk_len = (count + worker_count - 1) / worker_count;

    const Worker = struct {
        fn run(
            alloc: std.mem.Allocator,
            b: *const pin.Borrow,
            tbl: *const ev.TypeTable,
            irreg: *const std.DynamicBitSetUnmanaged,
            depth: []u8,
            s: usize,
            e: usize,
            ctrl: Control,
            res: *ChunkResult,
        ) void {
            scanChunk(alloc, b, tbl, irreg, depth, s, e, ctrl, res) catch |err| {
                res.err = err;
            };
        }
    };

    for (1..worker_count) |w| {
        const s = @min(w * chunk_len, count);
        const e = @min(s + chunk_len, count);
        if (s < e) {
            threads[w] = std.Thread.spawn(.{}, Worker.run, .{ a, base, table, irregular_slots, anon_depth, s, e, control, &chunks[w] }) catch null;
            if (threads[w] == null) {
                Worker.run(a, base, table, irregular_slots, anon_depth, s, e, control, &chunks[w]);
            }
        }
    }
    const first_end = @min(chunk_len, count);
    Worker.run(a, base, table, irregular_slots, anon_depth, 0, first_end, control, &chunks[0]);

    for (threads[1..worker_count]) |maybe_thread| {
        if (maybe_thread) |thread| thread.join();
    }
    for (chunks[0..worker_count]) |chunk| {
        if (chunk.err) |err| return err;
    }

    // Merge chunk results in strictly ascending slot order.
    var total_holders: usize = 0;
    var total_dangling: usize = 0;
    var total_tainted: usize = 0;
    for (chunks[0..worker_count]) |chunk| {
        total_holders += chunk.holders.items.len;
        total_dangling += chunk.dangling.items.len;
        total_tainted += chunk.tainted_slots.items.len;
        if (!chunk.holders_sorted) holders_sorted.* = false;
        if (chunk.max_holder_target > max_holder_target.*) max_holder_target.* = chunk.max_holder_target;
        if (chunk.has_forward_anon_edge) has_forward_anon_edge.* = true;
        if (chunk.has_deep_anon) has_deep_anon.* = true;
    }

    try holders.ensureTotalCapacityPrecise(a, total_holders);
    try dangling.ensureTotalCapacityPrecise(a, total_dangling);
    if (total_tainted != 0) {
        tainted.* = try std.DynamicBitSetUnmanaged.initEmpty(a, count);
        has_uncovered_anomaly.* = true;
    }

    for (chunks[0..worker_count]) |chunk| {
        if (chunk.holders.items.len != 0) {
            if (holders.items.len != 0 and Holder.less({}, chunk.holders.items[0], holders.items[holders.items.len - 1])) {
                holders_sorted.* = false;
            }
            holders.appendSliceAssumeCapacity(chunk.holders.items);
        }
        dangling.appendSliceAssumeCapacity(chunk.dangling.items);
        for (chunk.tainted_slots.items) |slot| tainted.set(slot);
    }

    // Every anonymous edge satisfies target < slot when has_forward_anon_edge is false,
    // so any path crosses each chunk boundary at most once. The global path length is
    // bounded by sum(max_local_depth) + (worker_count - 1); only verify via DFS if > 190.
    if (!has_forward_anon_edge.* and !has_deep_anon.*) {
        var upper_bound: u32 = @intCast(worker_count - 1);
        for (chunks[0..worker_count]) |chunk| upper_bound += chunk.max_local_depth;
        if (upper_bound > 190) has_forward_anon_edge.* = true;
    }
}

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
