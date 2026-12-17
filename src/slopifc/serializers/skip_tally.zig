//! Why a product produced no geometry of its own, so exports can report
//! "not exported directly" honestly instead of a bare skip count.
//!
//! The common case is an aggregation container (`IfcCurtainWall`, `IfcRoof`,
//! `IfcStair`): it carries no `Representation`, and its geometry lives on
//! `IfcRelAggregates` parts that export as their own objects. That is expected
//! decomposition, not lost geometry. A product with a `Body` representation
//! that did not produce a mesh is the actionable conversion gap.

const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");

const entity_mod = @import("../parser/entity_instance.zig");
const ifc_file_mod = @import("../parser/ifc_file.zig");

const EntityInstance = entity_mod.EntityInstance;
const IfcFile = ifc_file_mod.IfcFile;

/// IfcProduct.Representation attribute index.
const REPRESENTATION_ARG = 6;
/// IfcRelAggregates attribute indices.
const RELATING_OBJECT_ARG = 4;
const RELATED_OBJECTS_ARG = 5;

pub const SkipReason = enum {
    /// No own body mesh; aggregate descendants actually exported separately.
    decomposed,
    /// No Representation and no exported aggregate descendants.
    no_representation,
    /// Has only non-Body representations (for example Axis).
    non_body,
    /// Has a Body representation, but no mesh could be resolved from it.
    unresolved,

    pub fn label(self: SkipReason) []const u8 {
        return switch (self) {
            .decomposed => "decomposed into parts that exported separately",
            .no_representation => "no representation and no exported parts",
            .non_body => "non-Body representations only",
            .unresolved => "Body representation present but no geometry resolved",
        };
    }
};

/// Per-reason counts plus the leading types, sized to be copied by value.
///
/// `types[].name` borrows from the parsed `IfcFile`, which outlives the
/// serializer arena; the summary must not be used after the file is freed.
pub const MAX_REPORTED_TYPES = 8;

pub const TypeCount = struct {
    name: []const u8 = &.{},
    reason: SkipReason = .unresolved,
    count: usize = 0,
};

pub const SkipSummary = struct {
    decomposed: usize = 0,
    no_representation: usize = 0,
    non_body: usize = 0,
    unresolved: usize = 0,
    /// Successfully evaluated products with no remaining surface to export.
    empty: usize = 0,
    /// Sum of unique exported descendants per `decomposed` container. A part
    /// reachable from several containers contributes once to each container.
    /// Saturates at maxInt(usize) and sets `incomplete` on overflow.
    parts: usize = 0,

    types: [MAX_REPORTED_TYPES]TypeCount = @splat(.{}),
    types_len: usize = 0,
    /// (type, reason) pairs beyond `types_len`, and how many products they cover.
    types_omitted: usize = 0,
    products_omitted: usize = 0,
    /// Allocation failure or part-count overflow prevented a complete summary.
    incomplete: bool = false,

    pub fn total(self: SkipSummary) usize {
        return self.decomposed + self.no_representation + self.non_body + self.unresolved + self.empty;
    }

    fn addParts(self: *SkipSummary, amount: usize) void {
        if (addPartCount(usize, &self.parts, amount)) self.incomplete = true;
    }

    /// One indented line per non-empty reason, each with its type breakdown.
    /// `prefix` opens every line (e.g. `"  "` for stdout, `"# "` for OBJ).
    pub fn writeLines(self: SkipSummary, w: *std.Io.Writer, prefix: []const u8) !void {
        if (self.empty != 0) try w.print("{s}{d} geometry evaluated to empty\n", .{ prefix, self.empty });
        for ([_]SkipReason{ .decomposed, .no_representation, .non_body, .unresolved }) |reason| {
            const count = switch (reason) {
                .decomposed => self.decomposed,
                .no_representation => self.no_representation,
                .non_body => self.non_body,
                .unresolved => self.unresolved,
            };
            if (count == 0) continue;

            try w.print("{s}{d} {s}", .{ prefix, count, reason.label() });
            if (reason == .decomposed) {
                if (self.incomplete and self.parts == std.math.maxInt(usize)) {
                    try w.print(" (at least {d} part(s))", .{self.parts});
                } else {
                    try w.print(" ({d} part(s))", .{self.parts});
                }
            }

            var wrote_any = false;
            for (self.types[0..self.types_len]) |t| {
                if (t.reason != reason) continue;
                try w.writeAll(if (wrote_any) ", " else ": ");
                try w.print("{s} {d}", .{ t.name, t.count });
                wrote_any = true;
            }
            try w.writeAll("\n");
        }
        if (self.types_omitted > 0) {
            try w.print("{s}(+{d} more type(s), {d} product(s))\n", .{
                prefix,
                self.types_omitted,
                self.products_omitted,
            });
        }
        if (self.incomplete) try w.print("{s}(skip details may be incomplete: allocation failed or part count overflowed)\n", .{prefix});
    }
};

/// Shared by the native-width accumulator and a focused 32-bit regression.
fn addPartCount(comptime T: type, total: *T, amount: T) bool {
    const result = @addWithOverflow(total.*, amount);
    total.* = if (result[1] != 0) std.math.maxInt(T) else result[0];
    return result[1] != 0;
}

/// Accumulates results during a serializer pass. Classification is deferred
/// until `summary`, after every exported product id is known.
pub const SkipTally = struct {
    const Key = struct { name: []const u8, reason: SkipReason };
    const KeyContext = struct {
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(@backingInt(k.reason));
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.reason == b.reason and std.mem.eql(u8, a.name, b.name);
        }
    };
    const Counts = std.HashMapUnmanaged(Key, usize, KeyContext, std.hash_map.default_max_load_percentage);

    alloc: std.mem.Allocator,
    file: *const IfcFile,
    /// Container id -> aggregated part ids. Empty when the file has no aggregates.
    parts_by_parent: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u64)) = .empty,
    exported_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// An incomplete index cannot provide an accurate descendant count.
    parts_incomplete: bool = false,
    skipped_incomplete: bool = false,
    skipped: std.ArrayListUnmanaged(EntityInstance) = .empty,
    empty: usize = 0,

    pub fn init(alloc: std.mem.Allocator, file: *const IfcFile) SkipTally {
        var self: SkipTally = .{ .alloc = alloc, .file = file };
        self.buildAggregates() catch {
            self.parts_incomplete = true;
            self.deinitAggregates();
        };
        return self;
    }

    fn deinitAggregates(self: *SkipTally) void {
        var it = self.parts_by_parent.valueIterator();
        while (it.next()) |list| list.deinit(self.alloc);
        self.parts_by_parent.deinit(self.alloc);
        self.parts_by_parent = .empty;
    }

    pub fn deinit(self: *SkipTally) void {
        self.deinitAggregates();
        self.exported_ids.deinit(self.alloc);
        self.skipped.deinit(self.alloc);
    }

    fn buildAggregates(self: *SkipTally) !void {
        var relationships = self.file.byType("IFCRELAGGREGATES");
        while (relationships.next()) |rel| {
            if (rel.args.len <= RELATED_OBJECTS_ARG) continue;
            const parent = switch (rel.args[RELATING_OBJECT_ARG].value) {
                .ref_ => |id| id,
                else => continue,
            };
            const children = switch (rel.args[RELATED_OBJECTS_ARG].value) {
                .list => |l| l,
                else => continue,
            };
            const gop = try self.parts_by_parent.getOrPut(self.alloc, parent);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            for (children) |child| {
                switch (child.value) {
                    .ref_ => |id| try gop.value_ptr.append(self.alloc, id),
                    else => {},
                }
            }
        }
    }

    pub fn recordExported(self: *SkipTally, inst: EntityInstance) void {
        self.exported_ids.put(self.alloc, inst.id, {}) catch {
            self.parts_incomplete = true;
        };
    }

    pub fn recordSkipped(self: *SkipTally, inst: EntityInstance) void {
        self.skipped.append(self.alloc, inst) catch {
            self.skipped_incomplete = true;
        };
    }

    pub fn recordEmpty(self: *SkipTally) void {
        self.empty += 1;
    }

    /// `parts_out` receives the number of distinct exported descendants,
    /// excluding the product itself even when an aggregate cycle reaches it.
    /// An exported descendant can itself have exported descendants.
    ///
    /// This API is best-effort: if an allocation for the aggregate index,
    /// exported IDs, or traversal fails, it reports zero parts rather than a
    /// misleading partial count. A product can consequently be classified as
    /// non-Body or unrepresented when its decomposition could not be checked.
    /// `summary` marks its results as incomplete if it encounters a failure.
    pub fn classify(self: *const SkipTally, inst: EntityInstance, parts_out: *usize) SkipReason {
        var traversal: Traversal = .{};
        defer traversal.deinit(self.alloc);
        return self.classifyWithTraversal(inst, parts_out, &traversal) catch self.classifyWithoutParts(inst);
    }

    fn classifyWithoutParts(self: *const SkipTally, inst: EntityInstance) SkipReason {
        return if (hasRepresentation(self.file, inst)) .non_body else .no_representation;
    }

    fn classifyWithTraversal(self: *const SkipTally, inst: EntityInstance, parts_out: *usize, traversal: *Traversal) !SkipReason {
        parts_out.* = 0;
        if (hasBodyRepresentation(self.file, inst)) return .unresolved;
        parts_out.* = try traversal.count(self.alloc, self, inst.id);
        if (parts_out.* > 0) return .decomposed;
        return self.classifyWithoutParts(inst);
    }

    /// An exact summary-local leaf certificate. Scan the cheaper index,
    /// bounded by the already-bounded tiny-walk work per skipped product.
    /// A declined certificate uses ordinary exact descendant traversal.
    fn exportedAreLeaves(self: *const SkipTally) bool {
        const parents = self.parts_by_parent.capacity();
        const exports = self.exported_ids.capacity();
        if (@min(parents, exports) > self.skipped.items.len *| 32) return false;
        if (parents <= exports) {
            var it = self.parts_by_parent.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.items.len != 0 and self.exported_ids.contains(entry.key_ptr.*)) return false;
            }
        } else {
            var it = self.exported_ids.keyIterator();
            while (it.next()) |id| {
                if (self.parts_by_parent.get(id.*)) |children| {
                    if (children.items.len != 0) return false;
                }
            }
        }
        return true;
    }

    /// Exact allocation-free walk for small graphs. Visited IDs deduplicate
    /// exports/cycles; a separate queue holds only nonempty parent lists.
    /// Parent lists are resolved once, so exported leaves are never queued.
    const SmallTraversal = struct {
        const Active = struct { id: u64, children: []const u64, allow_memo: bool = true };
        visited: [32]u64 = undefined,
        slots: [64]u8 = @splat(0),
        active: [32]Active = undefined,
        active_len: usize = 0,
        len: usize = 1,
        next: usize = 0,
        next_child: usize = 0,
        edges: usize = 0,
        count: usize = 0,
        target: usize = std.math.maxInt(usize),
        memo_cache: ?*const SummaryTraversal = null,
        // Stable node index for the blocked edge, never a pointer into a map.
        blocked: ?usize = null,
        exported_leaves: bool = false,
        parent_lookups: usize = 0,
        visited_probes: usize = 0,

        fn init(root: u64) SmallTraversal {
            var walk: SmallTraversal = .{};
            walk.visited[0] = root;
            walk.slots[hashSlot(root)] = 1;
            return walk;
        }

        fn hashSlot(id: u64) usize {
            return @intCast((id *% 0x9e3779b97f4a7c15) >> 58);
        }

        fn slotFor(self: *SmallTraversal, id: u64) usize {
            var slot = hashSlot(id);
            while (true) : (slot = (slot + 1) & 63) {
                if (@import("builtin").is_test) self.visited_probes += 1;
                const entry = self.slots[slot];
                if (entry == 0 or self.visited[entry - 1] == id) return slot;
            }
        }

        fn run(self: *SmallTraversal, tally: *const SkipTally) ?usize {
            if (tally.parts_incomplete or tally.exported_ids.count() == 0) return 0;
            if (self.active_len == 0) {
                if (@import("builtin").is_test) self.parent_lookups += 1;
                const root = tally.parts_by_parent.get(self.visited[0]) orelse return 0;
                self.active[0] = .{ .id = self.visited[0], .children = root.items };
                self.active_len = 1;
                if (root.items.len == 0) return 0;
            }
            if (self.target == std.math.maxInt(usize)) {
                self.target = tally.exported_ids.count() - @as(usize, @intFromBool(tally.exported_ids.contains(self.visited[0])));
            }
            if (self.count == self.target) return self.count;
            while (self.next < self.active_len) {
                const children = self.active[self.next].children;
                while (self.next_child < children.len) {
                    if (self.edges == 64) return null;
                    const id = children[self.next_child];
                    self.edges += 1;
                    const slot = self.slotFor(id);
                    if (self.slots[slot] == 0) {
                        const exported = tally.exported_ids.contains(id);
                        if (exported and self.count + 1 == self.target) {
                            self.count += 1;
                            return self.count;
                        }
                        const leaf = exported and self.exported_leaves;
                        if (@import("builtin").is_test and !leaf) self.parent_lookups += 1;
                        const parts = if (leaf) null else tally.parts_by_parent.get(id);
                        const descendants = if (parts) |list| list.items else &.{};
                        if (descendants.len != 0) {
                            if (self.memo_cache) |cache| {
                                if (cache.completedIndex(id)) |ni| {
                                    const known = cache.components.items[cache.nodes.values()[ni].component];
                                    if (known.set == 0) {
                                        self.next_child += 1;
                                        continue;
                                    }
                                    self.blocked = ni;
                                    return null;
                                }
                            }
                        }
                        if (exported or descendants.len != 0) {
                            if (self.len == self.visited.len) return null;
                            self.visited[self.len] = id;
                            self.slots[slot] = @intCast(self.len + 1);
                            self.len += 1;
                            if (exported) self.count += 1;
                            if (descendants.len != 0) {
                                self.active[self.active_len] = .{ .id = id, .children = descendants };
                                self.active_len += 1;
                            }
                        }
                    }
                    self.next_child += 1;
                }
                self.next += 1;
                self.next_child = 0;
            }
            return self.count;
        }
    };

    fn countSmallParts(self: *const SkipTally, root: u64) ?usize {
        var walk = SmallTraversal.init(root);
        return walk.run(self);
    }

    /// One exact root walker: tiny-prefix continuation, epoch deduplication,
    /// and the same range algebra used for completed-component exports.
    const Traversal = struct {
        visited: std.AutoHashMapUnmanaged(u64, usize) = .empty,
        visit_epoch: usize = 0,
        pending: std.ArrayListUnmanaged(SmallTraversal.Active) = .empty,
        direct_exports: std.ArrayListUnmanaged(u64) = .empty,
        query: SummaryTraversal.Union = .{},
        tracking: bool = false,
        exported_leaves: bool = false,
        root: u64 = 0,
        root_exported: bool = false,
        target: usize = 0,
        edges: usize = 0,
        fallback_edges: usize = 0,
        history_scans: usize = 0,

        fn deinit(self: *Traversal, alloc: std.mem.Allocator) void {
            self.visited.deinit(alloc);
            self.pending.deinit(alloc);
            self.direct_exports.deinit(alloc);
            self.query.deinit(alloc);
        }
        fn begin(self: *Traversal) void {
            if (self.visit_epoch == std.math.maxInt(usize)) {
                var stamps = self.visited.valueIterator();
                while (stamps.next()) |stamp| stamp.* = 0;
                self.visit_epoch = 0;
            }
            self.visit_epoch += 1;
            self.pending.clearRetainingCapacity();
            self.direct_exports.clearRetainingCapacity();
            self.query.reset();
            self.tracking = false;
        }
        fn count(self: *Traversal, alloc: std.mem.Allocator, tally: *const SkipTally, root: u64) !usize {
            if (tally.parts_incomplete or tally.exported_ids.count() == 0) return 0;
            const parts = tally.parts_by_parent.get(root) orelse return 0;
            self.root = root;
            self.root_exported = tally.exported_ids.contains(root);
            self.target = tally.exported_ids.count() - @as(usize, @intFromBool(self.root_exported));
            if (self.target == 0) return 0;
            self.begin();
            try self.visited.put(alloc, root, self.visit_epoch);
            try self.pending.append(alloc, .{ .id = root, .children = parts.items });
            return self.finish(alloc, tally, null, 0, 0, null);
        }
        fn resumeSmall(self: *Traversal, alloc: std.mem.Allocator, tally: *const SkipTally, small: *const SmallTraversal, memo: ?*SummaryTraversal) !usize {
            self.begin();
            self.root = small.visited[0];
            self.target = small.target;
            // The tiny target already proved root membership once.
            self.root_exported = small.target < tally.exported_ids.count();
            // Preserve history before seeding this root's epoch. Complete the
            // reused nonleaf, not all ancestors or all skipped roots.
            if (memo) |cache| {
                for (small.active[0..small.active_len]) |parent| {
                    if (parent.children.len == 0 or cache.memo(parent.id) != null) continue;
                    if (self.visited.get(parent.id)) |epoch| {
                        if (epoch != self.visit_epoch) try cache.ensure(alloc, tally, parent.id);
                    }
                }
                self.tracking = cache.nodes.count() != 0;
            }
            try self.visited.ensureUnusedCapacity(alloc, @intCast(small.len));
            for (small.visited[0..small.len]) |id| {
                self.visited.putAssumeCapacity(id, self.visit_epoch);
                if (self.tracking and id != self.root and tally.exported_ids.contains(id)) try self.direct_exports.append(alloc, id);
            }
            for (small.active[small.next..small.active_len]) |parent| try self.pending.append(alloc, parent);
            return self.finish(alloc, tally, memo, small.next_child, small.count, if (memo != null) small.blocked else null);
        }
        fn startTracking(self: *Traversal, alloc: std.mem.Allocator, tally: *const SkipTally) !void {
            if (self.tracking) return;
            self.tracking = true;
            // Only the first mid-walk demand needs this recovery. Later roots
            // start tracking from their bounded tiny prefix. Never scan once
            // per root or clear the persistent history on memo promotion.
            var it = self.visited.iterator();
            while (it.next()) |entry| {
                if (@import("builtin").is_test) self.history_scans += 1;
                if (entry.value_ptr.* == self.visit_epoch and entry.key_ptr.* != self.root and tally.exported_ids.contains(entry.key_ptr.*)) try self.direct_exports.append(alloc, entry.key_ptr.*);
            }
        }
        fn effectiveMemoCount(self: *Traversal, cache: *SummaryTraversal) usize {
            // A missing ordinal for an exported root may become known during
            // a later ensure. Only immutable non-exported status skips lookup.
            return self.query.count - @as(usize, @intFromBool(self.root_exported and self.query.contains(cache, cache.ordinal(self.root))));
        }
        fn answer(self: *Traversal, cache: ?*SummaryTraversal, scalar: usize) usize {
            if (self.query.count == 0) return scalar;
            const memo = cache.?;
            var total = self.effectiveMemoCount(memo);
            for (self.direct_exports.items) |id| {
                if (!self.query.contains(memo, memo.ordinal(id))) total += 1;
            }
            return total;
        }
        fn consume(self: *Traversal, alloc: std.mem.Allocator, tally: *const SkipTally, cache: *SummaryTraversal, handle: usize) !bool {
            if (handle == 0) return false;
            try self.startTracking(alloc, tally);
            try self.query.add(alloc, cache, handle);
            // Exclude an exported query root even when a child memo contains
            // it. Cardinality is only a global completion proof, never set ID.
            return self.effectiveMemoCount(cache) == self.target;
        }
        fn finish(self: *Traversal, alloc: std.mem.Allocator, tally: *const SkipTally, memo: ?*SummaryTraversal, first_child: usize, initial_count: usize, blocked: ?usize) !usize {
            var n = initial_count;
            if (n == self.target) return n;
            var next: usize = 0;
            var start_child = first_child;
            var handoff = blocked;
            while (next < self.pending.items.len) : (next += 1) {
                var parent = self.pending.items[next];
                if (memo) |cache| {
                    if (parent.allow_memo) {
                        if (cache.memo(parent.id)) |known| {
                            if (known.set != SummaryTraversal.unavailable) {
                                if (try self.consume(alloc, tally, cache, known.set)) return self.target;
                                start_child = 0;
                                handoff = null; // This whole parent memo supersedes the edge.
                                continue;
                            }
                            parent.allow_memo = false;
                        }
                    }
                }
                for (parent.children[start_child..]) |id| {
                    if (@import("builtin").is_test) {
                        self.edges += 1;
                        if (!parent.allow_memo and memo != null) self.fallback_edges += 1;
                    }
                    const carried = handoff;
                    handoff = null;
                    // Read only stable indices/borrowed adjacency before any
                    // ensure can grow the node array. Component sets are closed.
                    const exported = if (carried) |ni| memo.?.nodes.values()[ni].ordinal != SummaryTraversal.none else tally.exported_ids.contains(id);
                    const descendants = if (carried) |ni| memo.?.nodes.values()[ni].children else if (exported and self.exported_leaves) &.{} else if (tally.parts_by_parent.get(id)) |parts| parts.items else &.{};
                    var known: ?SummaryTraversal.Component = if (carried) |ni| memo.?.components.items[memo.?.nodes.values()[ni].component] else null;
                    if (!exported and descendants.len == 0) continue;
                    const gop = try self.visited.getOrPut(alloc, id);
                    if (gop.found_existing and gop.value_ptr.* == self.visit_epoch) continue;
                    const previous = gop.found_existing;
                    gop.value_ptr.* = self.visit_epoch;
                    const tracked_before = self.tracking;
                    var allow = parent.allow_memo;
                    if (descendants.len != 0 and allow) {
                        if (memo) |cache| {
                            if (known == null) known = cache.memo(id);
                            if (known == null and previous) {
                                try cache.ensure(alloc, tally, id);
                                known = cache.memo(id);
                            }
                            if (cache.nodes.count() != 0) try self.startTracking(alloc, tally);
                            if (known) |completed| {
                                if (completed.set != SummaryTraversal.unavailable) {
                                    if (try self.consume(alloc, tally, cache, completed.set)) return self.target;
                                    continue;
                                }
                                allow = false;
                            }
                        }
                    }
                    if (exported) {
                        n += 1;
                        if (tracked_before) try self.direct_exports.append(alloc, id);
                        if (n == self.target) return n;
                    }
                    if (descendants.len != 0) try self.pending.append(alloc, .{ .id = id, .children = descendants, .allow_memo = allow });
                }
                start_child = 0;
            }
            return self.answer(memo, n);
        }
    };

    /// Immutable exact export sets shared by completed SCCs and root queries.
    /// A storage refusal is unavailable; attempted allocation failure is OOM.
    const SummaryTraversal = struct {
        const none: usize = std.math.maxInt(usize);
        const unavailable = none;
        const Range = struct { start: usize, end: usize };
        const SetRecord = struct { offset: usize, len: usize, count: usize };
        const Component = struct { set: usize };
        const Node = struct {
            children: []const u64,
            low: usize,
            component: usize = none,
            next_member: usize,
            ordinal: usize = none,
        };
        const Frame = struct { node: usize, next_child: usize = 0 };

        /// One algebra for SCC closure and queries. A borrowed handle stays
        /// valid when the immutable pool grows. Scratch is copied only on a
        /// genuine union change, and is reused across components/queries.
        const Union = struct {
            handle: usize = 0,
            owned: bool = false,
            count: usize = 0,
            scratch: std.ArrayListUnmanaged(Range) = .empty,
            merged: std.ArrayListUnmanaged(Range) = .empty,

            fn deinit(self: *Union, alloc: std.mem.Allocator) void {
                self.scratch.deinit(alloc);
                self.merged.deinit(alloc);
            }
            fn reset(self: *Union) void {
                self.handle = 0;
                self.owned = false;
                self.count = 0;
            }
            fn view(self: *const Union, cache: *const SummaryTraversal) []const Range {
                return if (self.owned) self.scratch.items else cache.view(self.handle);
            }
            fn subset(cache: *SummaryTraversal, a: []const Range, b: []const Range) bool {
                var j: usize = 0;
                for (a) |r| {
                    while (j < b.len and b[j].end <= r.start) : (j += 1) {
                        if (@import("builtin").is_test) cache.subset_steps += 1;
                    }
                    if (@import("builtin").is_test) cache.subset_steps += 1;
                    if (j == b.len or b[j].start > r.start or b[j].end < r.end) return false;
                }
                return true;
            }
            fn add(self: *Union, alloc: std.mem.Allocator, cache: *SummaryTraversal, handle: usize) !void {
                std.debug.assert(handle != unavailable);
                if (handle == 0 or (!self.owned and self.handle == handle)) {
                    if (@import("builtin").is_test) cache.aliases += 1;
                    return;
                }
                try self.addView(alloc, cache, cache.view(handle), handle, cache.cardinality(handle));
            }
            fn addView(self: *Union, alloc: std.mem.Allocator, cache: *SummaryTraversal, other: []const Range, handle: usize, other_count: usize) !void {
                const current = self.view(cache);
                if (self.count != 0 and subset(cache, other, current)) {
                    if (@import("builtin").is_test) cache.aliases += 1;
                    return;
                }
                if (self.count == 0 or subset(cache, current, other)) {
                    if (handle != none) {
                        self.handle = handle;
                        self.owned = false;
                        self.count = other_count;
                        if (@import("builtin").is_test) cache.aliases += 1;
                        return;
                    }
                    self.scratch.clearRetainingCapacity();
                    try self.scratch.appendSlice(alloc, other);
                    if (@import("builtin").is_test) cache.range_copies += other.len;
                    self.owned = true;
                    self.count = other_count;
                    return;
                }
                self.merged.clearRetainingCapacity();
                var i: usize = 0;
                var j: usize = 0;
                while (i < current.len or j < other.len) {
                    if (@import("builtin").is_test) cache.merge_steps += 1;
                    const next = if (j == other.len or (i < current.len and current[i].start <= other[j].start)) blk: {
                        const r = current[i];
                        i += 1;
                        break :blk r;
                    } else blk: {
                        const r = other[j];
                        j += 1;
                        break :blk r;
                    };
                    const n = self.merged.items.len;
                    if (n != 0 and next.start <= self.merged.items[n - 1].end) {
                        self.merged.items[n - 1].end = @max(self.merged.items[n - 1].end, next.end);
                    } else {
                        try self.merged.append(alloc, next);
                        if (@import("builtin").is_test) cache.range_copies += 1;
                    }
                }
                var size: usize = 0;
                for (self.merged.items) |r| {
                    if (@import("builtin").is_test) cache.merge_steps += 1;
                    size = std.math.add(usize, size, r.end - r.start) catch return error.OutOfMemory;
                }
                std.mem.swap(std.ArrayListUnmanaged(Range), &self.scratch, &self.merged);
                self.owned = true;
                self.count = size;
            }
            fn contains(self: *const Union, cache: *SummaryTraversal, ord: usize) bool {
                if (ord == none) return false;
                const ranges = self.view(cache);
                var lo: usize = 0;
                var hi = ranges.len;
                while (lo < hi) {
                    if (@import("builtin").is_test) cache.membership_steps += 1;
                    const mid = lo + (hi - lo) / 2;
                    if (ord < ranges[mid].start) hi = mid else if (ord >= ranges[mid].end) lo = mid + 1 else return true;
                }
                return false;
            }
            fn publish(self: *const Union, alloc: std.mem.Allocator, cache: *SummaryTraversal) !usize {
                if (!self.owned) return self.handle;
                const total = std.math.add(usize, cache.ranges.items.len, self.scratch.items.len) catch return error.OutOfMemory;
                if (total > cache.credits) {
                    if (@import("builtin").is_test) cache.storage_refusals += 1;
                    return unavailable;
                }
                if (cache.sets.items.len >= none - 1) return error.OutOfMemory;
                const offset = cache.ranges.items.len;
                try cache.ranges.appendSlice(alloc, self.scratch.items);
                if (@import("builtin").is_test) cache.range_copies += self.scratch.items.len;
                try cache.sets.append(alloc, .{ .offset = offset, .len = self.scratch.items.len, .count = self.count });
                return cache.sets.items.len;
            }
        };

        nodes: std.AutoArrayHashMapUnmanaged(u64, Node) = .empty,
        frames: std.ArrayListUnmanaged(Frame) = .empty,
        components: std.ArrayListUnmanaged(Component) = .empty,
        sets: std.ArrayListUnmanaged(SetRecord) = .empty,
        ranges: std.ArrayListUnmanaged(Range) = .empty,
        builder: Union = .{},
        stack_head: usize = none,
        next_export: usize = 0,
        credits: usize = 0,
        discovery_edges: usize = 0,
        union_edges: usize = 0,
        ensure_calls: usize = 0,
        aliases: usize = 0,
        subset_steps: usize = 0,
        merge_steps: usize = 0,
        membership_steps: usize = 0,
        storage_refusals: usize = 0,
        range_copies: usize = 0,

        fn deinit(self: *SummaryTraversal, alloc: std.mem.Allocator) void {
            self.nodes.deinit(alloc);
            self.frames.deinit(alloc);
            self.components.deinit(alloc);
            self.sets.deinit(alloc);
            self.ranges.deinit(alloc);
            self.builder.deinit(alloc);
        }
        fn view(self: *const SummaryTraversal, handle: usize) []const Range {
            if (handle == 0) return &.{};
            std.debug.assert(handle != unavailable);
            const set = self.sets.items[handle - 1];
            return self.ranges.items[set.offset..][0..set.len];
        }
        fn cardinality(self: *const SummaryTraversal, handle: usize) usize {
            return if (handle == 0) 0 else self.sets.items[handle - 1].count;
        }
        fn ordinal(self: *const SummaryTraversal, id: u64) usize {
            return if (self.nodes.get(id)) |node| node.ordinal else none;
        }
        fn completedIndex(self: *const SummaryTraversal, id: u64) ?usize {
            if (self.nodes.count() == 0) return null;
            const ni = self.nodes.getIndex(id) orelse return null;
            return if (self.nodes.values()[ni].component == none) null else ni;
        }
        fn memo(self: *const SummaryTraversal, id: u64) ?Component {
            const ni = self.completedIndex(id) orelse return null;
            return self.components.items[self.nodes.values()[ni].component];
        }
        fn compactCount(self: *const SummaryTraversal, tally: *const SkipTally, root: u64) ?usize {
            const component = self.memo(root) orelse return null;
            if (component.set == unavailable) return null;
            return self.cardinality(component.set) - @as(usize, @intFromBool(tally.exported_ids.contains(root)));
        }
        fn push(self: *SummaryTraversal, alloc: std.mem.Allocator, tally: *const SkipTally, id: u64) !void {
            const ni = self.nodes.count();
            if (ni == none) return error.OutOfMemory;
            const children = if (tally.parts_by_parent.get(id)) |parts| parts.items else &.{};
            const credit = std.math.add(usize, children.len, 1) catch return error.OutOfMemory;
            const total = std.math.add(usize, self.credits, credit) catch return error.OutOfMemory;
            const gop = try self.nodes.getOrPut(alloc, id);
            std.debug.assert(!gop.found_existing);
            gop.value_ptr.* = .{ .children = children, .low = ni, .next_member = self.stack_head };
            self.credits = total;
            self.stack_head = ni;
            try self.frames.append(alloc, .{ .node = ni });
        }
        fn ensure(self: *SummaryTraversal, alloc: std.mem.Allocator, tally: *const SkipTally, root: u64) !void {
            if (tally.parts_incomplete or tally.exported_ids.count() == 0 or self.memo(root) != null) return;
            std.debug.assert(self.frames.items.len == 0 and self.stack_head == none);
            if (@import("builtin").is_test) self.ensure_calls += 1;
            try self.push(alloc, tally, root);
            while (self.frames.items.len != 0) {
                const fi = self.frames.items.len - 1;
                const ni = self.frames.items[fi].node;
                const children = self.nodes.values()[ni].children;
                const next = self.frames.items[fi].next_child;
                if (next < children.len) {
                    const id = children[next];
                    self.frames.items[fi].next_child = next + 1;
                    if (@import("builtin").is_test) self.discovery_edges += 1;
                    if (self.nodes.getIndex(id)) |child| {
                        if (self.nodes.values()[child].component == none) self.nodes.values()[ni].low = @min(self.nodes.values()[ni].low, child);
                    } else try self.push(alloc, tally, id);
                    continue;
                }
                _ = self.frames.pop();
                const low = self.nodes.values()[ni].low;
                if (low == ni) try self.close(alloc, tally, ni);
                if (self.frames.items.len != 0) {
                    const parent = self.frames.items[self.frames.items.len - 1].node;
                    self.nodes.values()[parent].low = @min(self.nodes.values()[parent].low, low);
                }
            }
        }
        fn close(self: *SummaryTraversal, alloc: std.mem.Allocator, tally: *const SkipTally, root: usize) !void {
            const ci = self.components.items.len;
            if (ci == none) return error.OutOfMemory;
            var head = none;
            const own_start = self.next_export;
            while (true) {
                const member = self.stack_head;
                const node = &self.nodes.values()[member];
                self.stack_head = node.next_member;
                node.component = ci;
                node.next_member = head;
                head = member;
                if (tally.exported_ids.contains(self.nodes.keys()[member])) {
                    node.ordinal = self.next_export;
                    self.next_export = std.math.add(usize, self.next_export, 1) catch return error.OutOfMemory;
                }
                if (member == root) break;
            }
            var best: usize = 0;
            var member = head;
            var failed = false;
            // Choose an alias candidate by size; size never proves containment.
            while (member != none) : (member = self.nodes.values()[member].next_member) {
                for (self.nodes.values()[member].children) |id| {
                    if (@import("builtin").is_test) self.union_edges += 1;
                    const child = self.nodes.values()[self.nodes.getIndex(id).?].component;
                    if (child == ci) continue;
                    std.debug.assert(child < ci);
                    const sub = self.components.items[child].set;
                    if (sub == unavailable) {
                        failed = true;
                        continue;
                    }
                    if (self.cardinality(sub) > self.cardinality(best)) best = sub;
                }
            }
            self.builder.reset();
            if (!failed) {
                try self.builder.add(alloc, self, best);
                member = head;
                while (member != none) : (member = self.nodes.values()[member].next_member) {
                    for (self.nodes.values()[member].children) |id| {
                        if (@import("builtin").is_test) self.union_edges += 1;
                        const child = self.nodes.values()[self.nodes.getIndex(id).?].component;
                        if (child == ci) continue;
                        try self.builder.add(alloc, self, self.components.items[child].set);
                    }
                }
                if (self.next_export != own_start) try self.builder.addView(alloc, self, &.{.{ .start = own_start, .end = self.next_export }}, none, self.next_export - own_start);
            }
            const handle = if (failed) unavailable else try self.builder.publish(alloc, self);
            try self.components.append(alloc, .{ .set = handle });
        }
        fn countFor(self: *const SummaryTraversal, tally: *const SkipTally, root: u64) usize {
            std.debug.assert(@import("builtin").is_test);
            if (self.compactCount(tally, root)) |value| return value;
            var walk: Traversal = .{};
            defer walk.deinit(tally.alloc);
            return walk.count(tally.alloc, tally, root) catch @panic("test traversal allocation failed");
        }
        fn noExportedChild(tally: *const SkipTally) bool {
            var remaining = tally.skipped.items.len *| 2 +| 16;
            var parents = tally.parts_by_parent.valueIterator();
            while (parents.next()) |parts| {
                if (remaining == 0) return false;
                remaining -= 1;
                for (parts.items) |id| {
                    if (remaining == 0) return false;
                    remaining -= 1;
                    if (tally.exported_ids.contains(id)) return false;
                }
            }
            return true;
        }
    };

    // Deterministic test observations; no counting work in production builds.
    const SummaryWork = struct {
        tiny_edges: usize = 0,
        direct_edges: usize = 0,
        fallback_edges: usize = 0,
        demanded_nodes: usize = 0,
        demand_calls: usize = 0,
        discovery_edges: usize = 0,
        union_edges: usize = 0,
        stored_ranges: usize = 0,
        storage_credits: usize = 0,
        storage_refusals: usize = 0,
        range_copies: usize = 0,
        aliases: usize = 0,
        subset_steps: usize = 0,
        merge_steps: usize = 0,
        membership_steps: usize = 0,
        history_scans: usize = 0,
    };
    var last_summary_work: SummaryWork = .{};

    /// Reason counts plus the largest (type, reason) groups, most first.
    pub fn summary(self: *const SkipTally) SkipSummary {
        var out: SkipSummary = .{
            .empty = self.empty,
            .incomplete = self.parts_incomplete or self.skipped_incomplete,
        };
        var counts: Counts = .empty;
        defer counts.deinit(self.alloc);
        var traversal: Traversal = .{};
        defer traversal.deinit(self.alloc);
        var cache: SummaryTraversal = .{};
        defer cache.deinit(self.alloc);
        var memo_enabled = true;
        var no_child_checked = false;
        var no_exported_children = false;
        var exported_leaves: ?bool = null;
        var tiny_edges: usize = 0;
        defer if (@import("builtin").is_test) {
            last_summary_work = .{
                .tiny_edges = tiny_edges,
                .direct_edges = traversal.edges - traversal.fallback_edges,
                .fallback_edges = traversal.fallback_edges,
                .demanded_nodes = cache.nodes.count(),
                .demand_calls = cache.ensure_calls,
                .discovery_edges = cache.discovery_edges,
                .union_edges = cache.union_edges,
                .stored_ranges = cache.ranges.items.len,
                .storage_credits = cache.credits,
                .storage_refusals = cache.storage_refusals,
                .range_copies = cache.range_copies,
                .aliases = cache.aliases,
                .subset_steps = cache.subset_steps,
                .merge_steps = cache.merge_steps,
                .membership_steps = cache.membership_steps,
                .history_scans = traversal.history_scans,
            };
        };

        for (self.skipped.items) |inst| {
            var parts: usize = 0;
            const reason: SkipReason = blk: {
                if (hasBodyRepresentation(self.file, inst)) break :blk .unresolved;
                if (no_exported_children) break :blk self.classifyWithoutParts(inst);
                if (memo_enabled) {
                    if (cache.compactCount(self, inst.id)) |count| {
                        parts = count;
                        break :blk if (parts > 0) .decomposed else self.classifyWithoutParts(inst);
                    }
                }
                var small = SmallTraversal.init(inst.id);
                small.exported_leaves = exported_leaves orelse false;
                small.memo_cache = if (memo_enabled) &cache else null;
                const small_count = small.run(self);
                if (@import("builtin").is_test) tiny_edges += small.edges;
                if (small_count) |count| {
                    if (exported_leaves == null and small.target != std.math.maxInt(usize) and count != small.target) {
                        exported_leaves = self.parts_incomplete or self.exported_ids.count() == 0 or self.exportedAreLeaves();
                        traversal.exported_leaves = exported_leaves.?;
                    }
                    parts = count;
                    break :blk if (parts > 0) .decomposed else self.classifyWithoutParts(inst);
                }
                if (!no_child_checked) {
                    no_child_checked = true;
                    no_exported_children = SummaryTraversal.noExportedChild(self);
                    if (no_exported_children) break :blk self.classifyWithoutParts(inst);
                }
                if (exported_leaves == null) {
                    exported_leaves = self.parts_incomplete or self.exported_ids.count() == 0 or self.exportedAreLeaves();
                    traversal.exported_leaves = exported_leaves.?;
                }
                parts = traversal.resumeSmall(self.alloc, self, &small, if (memo_enabled) &cache else null) catch {
                    out.incomplete = true;
                    // OOM is distinct from a declined pool publication. Never
                    // reuse an in-progress cache or a partial mixed result.
                    cache.deinit(self.alloc);
                    cache = .{};
                    memo_enabled = false;
                    parts = traversal.count(self.alloc, self, inst.id) catch break :blk self.classifyWithoutParts(inst);
                    break :blk if (parts > 0) .decomposed else self.classifyWithoutParts(inst);
                };
                break :blk if (parts > 0) .decomposed else self.classifyWithoutParts(inst);
            };
            switch (reason) {
                .decomposed => {
                    out.decomposed += 1;
                    out.addParts(parts);
                },
                .no_representation => out.no_representation += 1,
                .non_body => out.non_body += 1,
                .unresolved => out.unresolved += 1,
            }
            const gop = counts.getOrPut(self.alloc, .{ .name = inst.type_name, .reason = reason }) catch {
                out.incomplete = true;
                continue;
            };
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }

        var groups: std.ArrayListUnmanaged(TypeCount) = .empty;
        defer groups.deinit(self.alloc);
        var it = counts.iterator();
        while (it.next()) |entry| {
            groups.append(self.alloc, .{
                .name = entry.key_ptr.name,
                .reason = entry.key_ptr.reason,
                .count = entry.value_ptr.*,
            }) catch {
                out.incomplete = true;
                break;
            };
        }
        wasm_sort.sortUnstable(TypeCount, groups.items, {}, struct {
            fn lt(_: void, x: TypeCount, y: TypeCount) bool {
                if (x.count != y.count) return x.count > y.count;
                return switch (std.mem.order(u8, x.name, y.name)) {
                    .lt => true,
                    .gt => false,
                    .eq => @backingInt(x.reason) < @backingInt(y.reason),
                };
            }
        }.lt);

        const shown = @min(groups.items.len, MAX_REPORTED_TYPES);
        for (groups.items[0..shown], 0..) |g, i| out.types[i] = g;
        out.types_len = shown;
        out.types_omitted = groups.items.len - shown;
        for (groups.items[shown..]) |g| out.products_omitted += g.count;
        return out;
    }
};

fn representationArgs(file: *const IfcFile, inst: EntityInstance) ?[]const entity_mod.Argument {
    if (inst.args.len <= REPRESENTATION_ARG) return null;
    const pds_id = switch (inst.args[REPRESENTATION_ARG].value) {
        .ref_ => |id| id,
        else => return null,
    };
    const pds = file.byId(pds_id) orelse return null;
    if (pds.args.len <= 2) return null;
    return switch (pds.args[2].value) {
        .list => |items| items,
        else => null,
    };
}

fn hasRepresentation(file: *const IfcFile, inst: EntityInstance) bool {
    const reps = representationArgs(file, inst) orelse return false;
    for (reps) |rep_arg| {
        const rep_id = switch (rep_arg.value) {
            .ref_ => |id| id,
            else => continue,
        };
        if (file.byId(rep_id) != null) return true;
    }
    return false;
}

fn hasBodyRepresentation(file: *const IfcFile, inst: EntityInstance) bool {
    const reps = representationArgs(file, inst) orelse return false;
    for (reps) |rep_arg| {
        const rep_id = switch (rep_arg.value) {
            .ref_ => |id| id,
            else => continue,
        };
        const rep = file.byId(rep_id) orelse continue;
        if (rep.args.len <= 1) continue;
        const ident = switch (rep.args[1].value) {
            .string => |s| s,
            else => continue,
        };
        if (std.ascii.eqlIgnoreCase(ident, "Body")) return true;
    }
    return false;
}

const parser = @import("../parser/parser.zig");

/// Curtain wall decomposed into two body-bearing plates, plus products that
/// are bare, Axis-only, and Body-bearing but unresolved.
const decomposition_src =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION((''),'2;1');
    \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
    \\FILE_SCHEMA(('IFC4'));
    \\ENDSEC;
    \\DATA;
    \\#1=IFCPRODUCTDEFINITIONSHAPE($,$,(#2));
    \\#2=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',($));
    \\#3=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));
    \\#4=IFCSHAPEREPRESENTATION($,'Axis','MappedRepresentation',($));
    \\#10=IFCCURTAINWALL('GC',$,'CW',$,$,$,$,$);
    \\#11=IFCPLATE('GP1',$,'P1',$,$,$,#1,$);
    \\#12=IFCPLATE('GP2',$,'P2',$,$,$,#1,$);
    \\#20=IFCBUILDINGELEMENTPROXY('GX',$,'X',$,$,$,$,$);
    \\#30=IFCWALL('GW',$,'W',$,$,$,#1,$);
    \\#31=IFCBEAM('GB',$,'B',$,$,$,#3,$);
    \\#40=IFCRELAGGREGATES('GA',$,$,$,#10,(#11,#12));
    \\ENDSEC;
    \\END-ISO-10303-21;
;

test "classify: separates bare, non-Body, and unresolved Body products" {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, decomposition_src, "decomposition.ifc");
    defer file.deinit();

    var tally = SkipTally.init(a, &file);
    defer tally.deinit();

    var parts: usize = 0;
    try std.testing.expectEqual(SkipReason.no_representation, tally.classify(file.byId(20).?, &parts));
    try std.testing.expectEqual(@as(usize, 0), parts);
    try std.testing.expectEqual(SkipReason.non_body, tally.classify(file.byId(31).?, &parts));
    // A Body representation the serializer could not tessellate is a real gap.
    try std.testing.expectEqual(SkipReason.unresolved, tally.classify(file.byId(30).?, &parts));
}

// Deliberately straightforward reference for differential tests: visit every
// reachable ID, including leaves, with no summary shortcuts or SCC cache.
fn expectIntervalBounds(cache: *const SkipTally.SummaryTraversal) !void {
    try std.testing.expect(cache.ranges.items.len <= cache.credits);
    try std.testing.expect(cache.components.items.len <= cache.nodes.count());
}

fn ensureTestRoots(alloc: std.mem.Allocator, tally: *const SkipTally, cache: *SkipTally.SummaryTraversal) !void {
    if (tally.parts_incomplete or tally.exported_ids.count() == 0 or SkipTally.SummaryTraversal.noExportedChild(tally)) return;
    for (tally.skipped.items) |root| {
        if (!hasBodyRepresentation(tally.file, root) and tally.parts_by_parent.contains(root.id)) try cache.ensure(alloc, tally, root.id);
    }
}

fn addGraphEdge(tally: *SkipTally, alloc: std.mem.Allocator, from: u64, to: u64) !void {
    const gop = try tally.parts_by_parent.getOrPut(alloc, from);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(alloc, to);
}

test "summary: shuffled fragmented DAGs and SCCs match an adjacency oracle in both representations" {
    const a = std.testing.allocator;
    const n = 96;
    var file = try parser.parseBytes(a, decomposition_src, "shuffled-closures.ifc");
    defer file.deinit();
    const base = file.byId(20).?;
    var seed: u64 = 0x3918_5021_87af_3821;
    const Random = struct {
        fn next(state: *u64) usize {
            state.* ^= state.* << 13;
            state.* ^= state.* >> 7;
            state.* ^= state.* << 17;
            return @intCast(state.* & 0xffffffff);
        }
    };
    for (0..48) |case| {
        var tally = SkipTally.init(a, &file);
        defer tally.deinit();
        tally.deinitAggregates();
        var order: [n]usize = undefined;
        for (&order, 0..) |*entry, i| entry.* = i;
        var k: usize = n;
        while (k > 1) {
            k -= 1;
            std.mem.swap(usize, &order[k], &order[Random.next(&seed) % (k + 1)]);
        }
        var edges: [n][n]bool = @splat(@splat(false));
        var exported: [n]bool = @splat(false);
        const export_count = ([_]usize{ 0, 1, 63, 64, 65, n })[case % 6];
        for (order, 0..) |i, rank| {
            exported[i] = rank < export_count;
            if (case % 2 == 0) edges[i][order[(rank / 4) * 4 + (rank + 1) % 4]] = true;
            if (rank + 1 < n) {
                for (0..3) |_| edges[i][order[rank + 1 + Random.next(&seed) % (n - rank - 1)]] = true;
            }
        }
        for (0..n) |i| {
            var inst = base;
            inst.id = @intCast(1000 + i);
            tally.recordSkipped(inst);
            if (exported[i]) tally.recordExported(inst);
            // Self/parallel edges must not multiply exports or change SCCs.
            try addGraphEdge(&tally, a, inst.id, inst.id);
            for (0..n) |j| {
                if (edges[i][j]) {
                    try addGraphEdge(&tally, a, inst.id, @intCast(1000 + j));
                    if ((i + j) % 7 == 0) try addGraphEdge(&tally, a, inst.id, @intCast(1000 + j));
                }
            }
        }
        var expected: [n]usize = @splat(0);
        for (0..n) |root| {
            var seen: [n]bool = @splat(false);
            var queue: [n]usize = undefined;
            var len: usize = 1;
            queue[0] = root;
            seen[root] = true;
            var next: usize = 0;
            while (next < len) : (next += 1) {
                for (0..n) |j| {
                    if (edges[queue[next]][j] and !seen[j]) {
                        seen[j] = true;
                        queue[len] = j;
                        len += 1;
                        if (exported[j]) expected[root] += 1;
                    }
                }
            }
        }
        var cache: SkipTally.SummaryTraversal = .{};
        defer cache.deinit(a);
        try ensureTestRoots(a, &tally, &cache);
        try expectIntervalBounds(&cache);
        try expectIntervalBounds(&cache);
        for (expected, 0..) |count, i| try std.testing.expectEqual(count, cache.countFor(&tally, @intCast(1000 + i)));
        if (export_count != 0) {
            for (cache.components.items) |*component| component.set = SkipTally.SummaryTraversal.unavailable;
            for (expected, 0..) |count, i| try std.testing.expectEqual(count, cache.countFor(&tally, @intCast(1000 + i)));
        }
        var total: usize = 0;
        for (expected) |count| total += count;
        const summary = tally.summary();
        try std.testing.expect(!summary.incomplete);
        try std.testing.expectEqual(total, summary.parts);
    }
}

fn referencePartCount(alloc: std.mem.Allocator, tally: *const SkipTally, root: u64) !usize {
    var visited: std.AutoHashMapUnmanaged(u64, bool) = .empty;
    defer visited.deinit(alloc);
    var pending: std.ArrayListUnmanaged(u64) = .empty;
    defer pending.deinit(alloc);
    try visited.put(alloc, root, true);
    try pending.append(alloc, root);
    var count: usize = 0;
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const children = tally.parts_by_parent.get(pending.items[next]) orelse continue;
        for (children.items) |id| {
            const gop = try visited.getOrPut(alloc, id);
            if (gop.found_existing) continue;
            gop.value_ptr.* = true;
            if (tally.exported_ids.contains(id)) count += 1;
            try pending.append(alloc, id);
        }
    }
    return count;
}

test "summary: randomized larger cyclic and acyclic graphs match exact walks" {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, decomposition_src, "summary-batched-differential.ifc");
    defer file.deinit();
    var tally = SkipTally.init(a, &file);
    defer tally.deinit();
    const base = file.byId(20).?;
    var random: u64 = 0xa476_23bc_8d51_0f94;
    const Random = struct {
        fn next(state: *u64) u64 {
            state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
            return state.* >> 32;
        }
    };
    for (0..32) |case| {
        tally.deinitAggregates();
        tally.exported_ids.clearRetainingCapacity();
        tally.skipped.clearRetainingCapacity();
        const n = 96;
        for (0..n) |i| {
            var inst = base;
            inst.id = @intCast(1000 + i);
            tally.recordSkipped(inst);
            tally.recordExported(inst); // exported roots must exclude themselves
            const gop = try tally.parts_by_parent.getOrPut(a, inst.id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            if (i + 1 < n) try gop.value_ptr.append(a, inst.id + 1);
            for (0..3) |_| {
                if (case >= 16 and i + 1 == n) break;
                const target = if (case < 16)
                    Random.next(&random) % n
                else
                    i + 1 + Random.next(&random) % (n - 1 - i);
                try gop.value_ptr.append(a, 1000 + target);
            }
        }
        for (0..80) |i| {
            var disconnected = base;
            disconnected.id = @intCast(100000 + i);
            tally.recordExported(disconnected);
        }
        var cache: SkipTally.SummaryTraversal = .{};
        defer cache.deinit(a);
        try ensureTestRoots(a, &tally, &cache);
        try expectIntervalBounds(&cache);
        try expectIntervalBounds(&cache);
        var direct: SkipTally.Traversal = .{};
        defer direct.deinit(a);
        var expected_total: usize = 0;
        for (tally.skipped.items) |root| {
            const expected = try referencePartCount(a, &tally, root.id);
            try std.testing.expectEqual(expected, try direct.count(a, &tally, root.id));
            var small = SkipTally.SmallTraversal.init(root.id);
            const resumed = small.run(&tally) orelse (try direct.resumeSmall(a, &tally, &small, null));
            try std.testing.expectEqual(expected, resumed);
            try std.testing.expectEqual(expected, cache.countFor(&tally, root.id));
            expected_total += expected;
        }
        const summary = tally.summary();
        try std.testing.expect(!summary.incomplete);
        try std.testing.expectEqual(expected_total, summary.parts);
    }
}

test "summary + writeLines: groups by reason with a per-type breakdown" {
    const a = std.testing.allocator;
    var file = try parser.parseBytes(a, decomposition_src, "decomposition.ifc");
    defer file.deinit();

    var tally = SkipTally.init(a, &file);
    defer tally.deinit();
    tally.recordExported(file.byId(11).?);
    tally.recordExported(file.byId(12).?);
    tally.recordSkipped(file.byId(10).?); // curtain wall -> decomposed
    tally.recordSkipped(file.byId(20).?); // proxy -> no representation
    tally.recordSkipped(file.byId(31).?); // beam -> non-Body only
    tally.recordSkipped(file.byId(30).?); // wall -> unresolved

    const s = tally.summary();
    try std.testing.expectEqual(@as(usize, 4), s.total());
    try std.testing.expectEqual(@as(usize, 1), s.decomposed);
    try std.testing.expectEqual(@as(usize, 2), s.parts);
    try std.testing.expectEqual(@as(usize, 1), s.no_representation);
    try std.testing.expectEqual(@as(usize, 1), s.non_body);
    try std.testing.expectEqual(@as(usize, 1), s.unresolved);
    try std.testing.expectEqual(@as(usize, 4), s.types_len);

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try s.writeLines(&aw.writer, "  ");
    try std.testing.expectEqualStrings(
        \\  1 decomposed into parts that exported separately (2 part(s)): IFCCURTAINWALL 1
        \\  1 no representation and no exported parts: IFCBUILDINGELEMENTPROXY 1
        \\  1 non-Body representations only: IFCBEAM 1
        \\  1 Body representation present but no geometry resolved: IFCWALL 1
        \\
    , aw.written());
}
