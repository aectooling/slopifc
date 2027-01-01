//! Editing-session reverse references. Base CSR never changes; live arena rows
//! are linked by both target and holder. Body handles are never retained here.
//! Overlays of one frozen base borrow a single immutable base segment
//! (`Shared`) and keep only their GUID filter copy and delta.
const std = @import("std");
const builtin = @import("builtin");
const wasm_sort = @import("../wasm_sort.zig");
const edit = @import("overlay.zig");
const storage = @import("arena.zig");
const mem = @import("memory.zig");
const Map = @import("map.zig").Map;
const scan = @import("ref_scan.zig");
const strings = @import("../parser/step_string.zig");
const Tokenizer = @import("../parser/step_tokenizer.zig").LazyTokenizer;
const none = std.math.maxInt(u32);
const Edge = extern struct { target: u64, holder: u32, prev: u32, next: u32, row_next: u32 };
/// A reference from an original constructed row to an ID outside its batch.
pub const BulkEdge = struct {
    target: u64,
    row: u32,

    fn lessThan(_: void, a: BulkEdge, b: BulkEdge) bool {
        return a.target < b.target or (a.target == b.target and a.row < b.row);
    }

    fn order(target: u64, edge: BulkEdge) std.math.Order {
        return std.math.order(target, edge.target);
    }
};
/// Immutable constructed rows stay separate from overrides tracked by sync().
/// Add each batch once. A GUID can be reused after its original row is
/// overridden, so keep links between originals with the same key.
const BulkIndex = struct {
    next: usize = 0,
    types: Map(u16, void) = .empty,
    guids: Map([22]u8, u32) = .empty,
    previous: Map(u32, u32) = .empty,

    fn clear(self: *BulkIndex, a: std.mem.Allocator) void {
        self.types.deinit(a);
        self.guids.deinit(a);
        self.previous.deinit(a);
        self.* = .{};
    }

    fn bytes(self: *const BulkIndex) usize {
        const size = @import("map.zig").bytes;
        return size(u16, void, &self.types) + size([22]u8, u32, &self.guids) + size(u32, u32, &self.previous);
    }

    fn matches(self: *const BulkIndex, permitted: []const bool) bool {
        var types = self.types.keyIterator();
        while (types.next()) |id| if (id.* < permitted.len and permitted[id.*]) return true;
        return false;
    }
};

const BulkDelta = struct {
    edges: ?[]BulkEdge = null,
    intra_edges: ?[]BulkEdge = null,

    fn deinit(self: *BulkDelta, a: std.mem.Allocator) void {
        if (self.edges) |edges| a.free(edges);
        if (self.intra_edges) |edges| a.free(edges);
        self.* = .{};
    }
};
pub const Info = extern struct {
    segment_bytes: u64 = 0,
    delta_bytes: u64 = 0,
    filter_bytes: u64 = 0,
    covered_targets: u64 = 0,
    edges: u64 = 0,
    build_peak: u64 = 0,
    fallback_scans: u64 = 0,
    scanned_bodies: u64 = 0,
    link_operations: u64 = 0,
    present: u32 = 0,
    /// bit 0: scan mode; bit 1: lazy OOM deferral; bits 2..31: cumulative
    /// saturating lazy-build fallback count. Reuses the ABI-10 reserved word.
    flags: u32 = 0,
};
pub fn bound(o: *const edit.EditOverlay) u32 {
    return o.slotHighWater() + if (o.pending) |p| @as(u32, @intCast(p.created.items.len)) else 0;
}
pub fn isA(base: edit.Base, t: u16, root: []const u8) bool {
    return t != edit.unknown_type and if (base.schema.entityIndex(root)) |r| base.schema.isA(t, r) else false;
}
/// Immutable subtype-inclusive masks shared by holder queries across a batch.
pub fn holderTypes(base: edit.Base, comptime roots: []const []const u8) []const bool {
    return switch (base.schema) {
        inline else => |schema| &comptime holderMask(schema, roots),
    };
}

fn holderMask(comptime schema: @import("../schema/metadata.zig").Schema, comptime roots: []const []const u8) [schema.entityCount()]bool {
    @setEvalBranchQuota(500_000);
    var flags: [schema.entityCount()]bool = @splat(false);
    for (roots) |name| {
        const root = schema.entityIndex(name).?;
        for (&flags, 0..) |*flag, t| flag.* = flag.* or schema.isA(@intCast(t), root);
    }
    return flags;
}

pub fn globalId(base: edit.Base, entry: edit.Entry, text: []const u8) ?[22]u8 {
    if (!isA(base, entry.type_id, "IFCROOT")) return null;
    return guidFromText(text);
}
pub fn guidFromText(text: []const u8) ?[22]u8 {
    const raw = edit.EditOverlay.attr(text, 0) orelse return null;
    if (raw.len == 24 and raw[0] == '\'' and raw[23] == '\'' and std.mem.indexOfScalar(u8, raw[1..23], '\\') == null) return raw[1..23].*;
    var tokens = Tokenizer.init(raw);
    const token = tokens.next() catch return null;
    if (token != .string) return null;
    var key: [22]u8 = undefined;
    const decoded = strings.decodeStringPayloadBounded(token.string[1 .. token.string.len - 1], &key) catch return null;
    return if (decoded.len == key.len) key else null;
}

/// The immutable base segment of a frozen base, built once and borrowed by
/// every overlay's index. Its arena is private: no overlay allocates from it,
/// and nothing but `segment` writes it. It lives until the frozen base is
/// released, which every overlay's strong reference outlasts.
pub const Shared = struct {
    mutex: std.atomic.Mutex = .unlocked,
    allocator: std.mem.Allocator,
    arena: storage.Arena,
    /// A complete base index with an empty delta. Read-only once published.
    template: ?Index = null,
    /// Completed base segment builds (tests: a second overlay builds none).
    builds: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Shared {
        return .{ .allocator = allocator, .arena = .{ .allocator = allocator } };
    }
    pub fn deinit(self: *Shared) void {
        if (self.template) |*index| index.deinit(&self.arena);
        self.arena.deinit();
        self.* = undefined;
    }
    /// Build the segment on first use. Concurrent callers wait for it; a
    /// failed or cancelled build publishes nothing and the next caller retries.
    pub fn segment(self: *Shared, base: edit.Base, cap: u64, cancellation: ?Index.Cancellation) !*const Index {
        while (!self.mutex.tryLock()) {
            if (cancellation) |token| try token.check();
            if (builtin.single_threaded or builtin.target.cpu.arch == .wasm32) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
        }
        defer self.mutex.unlock();
        if (self.template == null) {
            errdefer self.arena.reclaimFreeIndexRuns();
            self.template = (try Index.buildImpl(false, self.allocator, &self.arena, base, cap, cancellation)).?;
            self.builds += 1;
        }
        return &self.template.?;
    }
};

pub const Index = struct {
    allocator: std.mem.Allocator,
    /// The owned header run (bitmap, ranks, offsets, filter, owner rows), or
    /// for a borrowed index the run holding only its GUID filter copy.
    header_run: u32,
    edge_run: ?u32 = null,
    /// Near-dense files key coverage by ID, sparse/u64 files by row.
    by_id: bool,
    bitmap: []u32,
    ranks: []u32,
    offsets: []u32,
    holders: []u32 = &.{},
    filter: []u32,
    owner_rows: []u32,
    edges: std.ArrayList(Edge) = .empty,
    targets: Map(u64, u32) = .empty,
    rows: Map(u32, u32) = .empty,
    guid_rows: Map(u32, [22]u8) = .empty,
    /// How many `guid_rows` entries hold each GlobalId, so a duplicate check is one lookup
    /// instead of a walk of every staged GlobalId.
    guid_counts: Map([22]u8, u32) = .empty,
    bulk_index: BulkIndex = .{},
    bulk_deltas: std.ArrayList(BulkDelta) = .empty,
    free_head: u32 = none,
    free_count: u32 = 0,
    info: Info,
    highest: u64 = 0,

    /// Public ABI can prove refusal before allocating its small owner as well.
    pub fn checkBudget(arena: *storage.Arena, base: edit.Base, cap: u64) !void {
        _ = try buildImpl(true, arena.allocator, arena, base, cap, null);
    }
    pub fn build(a: std.mem.Allocator, arena: *storage.Arena, base: edit.Base, cap: u64) !Index {
        return (try buildImpl(false, a, arena, base, cap, null)).?;
    }
    /// Polls between record blocks; a cancelled build publishes nothing.
    pub fn buildCancellable(a: std.mem.Allocator, arena: *storage.Arena, base: edit.Base, cap: u64, cancellation: Cancellation) !Index {
        return (try buildImpl(false, a, arena, base, cap, cancellation)).?;
    }
    /// Borrow a frozen base's segment. Only the GUID filter is copied, because
    /// sync adds staged GlobalIds to it; every other base slice stays shared
    /// and read-only. `cap` bounds the segment as it does an owned build.
    pub fn borrow(a: std.mem.Allocator, arena: *storage.Arena, template: *const Index, cap: u64) !Index {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        const retained = template.info.segment_bytes + template.info.filter_bytes;
        if (retained > cap) {
            mem.noteRequest(@intCast(@min(retained, std.math.maxInt(usize))));
            return error.OutOfMemory;
        }
        const filter_bytes = template.filter.len * 4;
        const run = try arena.indexRun(filter_bytes);
        const filter: []u32 = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(arena.chunks.items[run].bytes[0..filter_bytes])));
        @memcpy(filter, template.filter);
        var info = template.info;
        info.scanned_bodies = 0;
        info.build_peak = arena.chunks.items[run].bytes.len;
        return .{
            .allocator = a,
            .header_run = run,
            .by_id = template.by_id,
            .bitmap = template.bitmap,
            .ranks = template.ranks,
            .offsets = template.offsets,
            .holders = template.holders,
            .filter = filter,
            .owner_rows = template.owner_rows,
            .info = info,
            .highest = template.highest,
        };
    }
    pub const Cancellation = @import("../parser/record_store.zig").RecordStore.Cancellation;
    inline fn poll(cancellation: ?Cancellation, row: usize) error{Cancelled}!void {
        if (cancellation) |token| if (row & 4095 == 0) try token.check();
    }
    fn buildImpl(comptime probe_only: bool, a: std.mem.Allocator, arena: *storage.Arena, base: edit.Base, cap: u64, cancellation: ?Cancellation) !?Index {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        const reserve = 2 * storage.page_bytes + if (probe_only) @as(usize, storage.page_bytes) else 0;
        const n = base.store.count();
        const by_id = base.store.max_express_id <= @as(u64, n) * 2 + 1024;
        const keys: usize = if (by_id) @intCast(base.store.max_express_id + 1) else n;
        const words = @divCeil(keys, 32);
        const blocks = words;
        const Schema = @import("../schema/metadata.zig").Schema;
        const kind_capacity = comptime @max(Schema.ifc2x3.entityCount(), Schema.ifc4.entityCount(), Schema.ifc4x3_add2.entityCount());
        var kind_storage: [kind_capacity]u8 = undefined;
        const kinds = kind_storage[0..base.schema.entityCount()];
        const root_tid = base.schema.entityIndex("IFCROOT");
        const prop_abs_tid = base.schema.entityIndex("IFCPROPERTYABSTRACTION");
        const prop_tid = base.schema.entityIndex("IFCPROPERTY");
        const qty_tid = base.schema.entityIndex("IFCPHYSICALQUANTITY");
        const prod_rep_tid = base.schema.entityIndex("IFCPRODUCTREPRESENTATION");
        const rep_tid = base.schema.entityIndex("IFCREPRESENTATION");
        const rep_ctx_tid = base.schema.entityIndex("IFCREPRESENTATIONCONTEXT");
        const owner_tid = base.schema.entityIndex("IFCOWNERHISTORY");
        for (kinds, 0..) |*kind, t| {
            const id: u16 = @intCast(t);
            const root = if (root_tid) |r| base.schema.isA(id, r) else false;
            const covered_t = root or
                (if (prop_abs_tid) |r| base.schema.isA(id, r) else false) or
                (if (prop_tid) |r| base.schema.isA(id, r) else false) or
                (if (qty_tid) |r| base.schema.isA(id, r) else false) or
                (if (prod_rep_tid) |r| base.schema.isA(id, r) else false) or
                (if (rep_tid) |r| base.schema.isA(id, r) else false) or
                (if (rep_ctx_tid) |r| base.schema.isA(id, r) else false);
            const owner_t = if (owner_tid) |r| base.schema.isA(id, r) else false;
            kind.* = @as(u8, @intFromBool(covered_t)) | (@as(u8, @intFromBool(root)) << 1) | (@as(u8, @intFromBool(owner_t)) << 2);
        }
        var covered: usize = 0;
        var roots: usize = 0;
        var owners: usize = 0;
        for (base.store.type_ids) |t| {
            const kind = if (base.schemaBound() and t < kinds.len) kinds[t] else 1;
            covered += kind & 1;
            roots += (kind >> 1) & 1;
            owners += (kind >> 2) & 1;
        }
        // 16 bits/root, rounded to a power of two for cheap probes. Monotonic
        // insertions preserve the superset across undo and divergent histories.
        const filter_words = try std.math.ceilPowerOfTwo(usize, @max(32, (roots + 1) / 2));
        const header_words = words + blocks + covered + 1 + filter_words + owners;
        const header_size = std.math.mul(usize, header_words, 4) catch return mem.unknownOutOfMemory();
        const rounded_header = std.mem.alignForward(usize, @max(header_size, 1), storage.page_bytes);
        if (@as(u64, rounded_header) + storage.page_bytes > cap) {
            mem.noteRequest(rounded_header + storage.page_bytes);
            return error.OutOfMemory;
        }
        // Normally two scans suffice. Under a host cap or tight address-space
        // headroom, prove the exact budget WITHOUT scratch allocations first.
        // The slower resolver-based pass is only needed when the byte-derived
        // upper bound cannot prove that count storage may safely grow.
        const worst = @as(u64, rounded_header) + std.mem.alignForward(u64, @max(@as(u64, base.store.source.len) * 2, 1), storage.page_bytes);
        if (worst > cap or worst + mem.prepareCost(n) + reserve > mem.availableBytes()) {
            var count: u64 = 0;
            for (0..n) |row| {
                var refs = scan.Scanner.init(base.store.recordAt(row).?);
                while (refs.next()) |id| {
                    const target_row = base.baseRowForId(id) orelse continue;
                    const target_type = base.store.type_ids[target_row];
                    const kind = if (base.schemaBound() and target_type < kinds.len) kinds[target_type] else 1;
                    if (kind & 1 != 0) count += 1;
                }
            }
            if (count > std.math.maxInt(u32)) return mem.unknownOutOfMemory();
            const edge_bytes = std.math.mul(usize, @intCast(count), 4) catch return mem.unknownOutOfMemory();
            if (edge_bytes > std.math.maxInt(usize) - (storage.page_bytes - 1)) return mem.unknownOutOfMemory();
            const rounded_edges = std.mem.alignForward(usize, @max(edge_bytes, 1), storage.page_bytes);
            var used: ?usize = null;
            var needed: u64 = 0;
            var retained: u64 = 0;
            for ([_]usize{ rounded_header, rounded_edges }) |size| {
                var best: ?usize = null;
                for (arena.chunks.items, 0..) |chunk, i| {
                    if (used == i or !chunk.reusable() or chunk.bytes.len != size) continue;
                    if (best == null or chunk.bytes.len < arena.chunks.items[best.?].bytes.len) best = i;
                }
                if (best) |i| {
                    used = i;
                    retained += arena.chunks.items[i].bytes.len;
                } else {
                    needed += size;
                    retained += size;
                }
            }
            if (retained > cap or needed + mem.prepareCost(n) + reserve > mem.availableBytes()) {
                mem.noteRequest(@intCast(@min(retained, std.math.maxInt(usize))));
                return error.OutOfMemory;
            }
        }
        if (probe_only) return null;
        // Pre-commit cold edit-metadata headroom before taking high-end index
        // runs so the index lands at the top of committed memory rather than
        // splitting the tail free run before memory grows.
        try mem.prepareForEdit(n);
        const run = try arena.indexRun(header_size);
        errdefer arena.releaseIndexRun(run);
        const all: []u32 = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(arena.chunks.items[run].bytes[0..header_size])));
        @memset(all, 0);
        var self: Index = .{
            .allocator = a,
            .header_run = run,
            .by_id = by_id,
            .bitmap = all[0..words],
            .ranks = all[words..][0..blocks],
            .offsets = all[words + blocks ..][0 .. covered + 1],
            .filter = all[words + blocks + covered + 1 ..][0..filter_words],
            .owner_rows = all[header_words - owners ..],
            .info = .{ .present = 1, .covered_targets = covered, .filter_bytes = filter_words * 4 },
        };
        var owner: usize = 0;
        for (base.store.type_ids, 0..) |t, row| {
            const kind = if (base.schemaBound() and t < kinds.len) kinds[t] else 1;
            if (kind & 1 != 0) {
                const key: usize = if (by_id) @intCast(base.store.express_ids.at(row)) else row;
                self.bitmap[key / 32] |= @as(u32, 1) << @intCast(key % 32);
            }
            if (kind & 4 != 0) {
                self.owner_rows[owner] = @intCast(row);
                owner += 1;
            }
        }
        var rank: u32 = 0;
        for (self.bitmap, 0..) |word, w| {
            self.ranks[w] = rank;
            rank += @popCount(word);
        }
        const has_edge = try a.alloc(u32, @divCeil(n, 32));
        defer a.free(has_edge);
        @memset(has_edge, 0);
        var highest: u64 = base.store.max_express_id;
        var row_start: usize = 0;
        while (row_start < n) {
            try poll(cancellation, row_start);
            const row_end = @min(row_start + 4096, n);
            self.countChunk(base, kinds, has_edge, row_start, row_end, &highest);
            row_start = row_end;
        }
        if (self.info.edges > std.math.maxInt(u32)) return mem.unknownOutOfMemory();
        const edge_count: usize = @intCast(self.info.edges);
        const edge_size = std.math.mul(usize, edge_count, 4) catch return mem.unknownOutOfMemory();
        if (edge_size > std.math.maxInt(usize) - (storage.page_bytes - 1)) return mem.unknownOutOfMemory();
        const retained = @as(u64, arena.chunks.items[run].bytes.len) + std.mem.alignForward(usize, @max(edge_size, 1), storage.page_bytes);
        // Exact preflight between count and fill; retain headroom for the edit.
        const requests = [_]mem.Request{.{ .bytes = (arena.chunks.items.len + 1) * @sizeOf(storage.Chunk), .alignment = .of(storage.Chunk) }};
        const metadata = mem.cost(&requests);
        if (retained > cap or arena.indexRunCost(edge_size) + (metadata.needed -| metadata.reused) + mem.prepareCost(n) + reserve > mem.availableBytes()) {
            mem.noteRequest(@intCast(@min(retained, std.math.maxInt(usize))));
            return error.OutOfMemory;
        }
        const edge_run = try arena.indexRun(edge_size);
        errdefer arena.releaseIndexRun(edge_run);
        self.edge_run = edge_run;
        self.holders = std.mem.bytesAsSlice(u32, @as([]align(4) u8, @alignCast(arena.chunks.items[edge_run].bytes[0..edge_size])));
        var sum: u32 = 0;
        for (self.offsets) |*count| {
            const old = count.*;
            count.* = sum;
            sum += old;
        }
        var scanned_fill: usize = 0;
        for (has_edge, 0..) |word, word_idx| {
            const base_row = word_idx * 32;
            try poll(cancellation, base_row);
            var bits = word;
            while (bits != 0) {
                const bit: u5 = @intCast(@ctz(bits));
                bits &= bits - 1;
                const row = base_row + bit;
                self.fillRecord(base, base.store.recordAt(row).?, @intCast(row));
                scanned_fill += 1;
            }
        }
        if (cancellation) |token| try token.check();
        var i = self.offsets.len - 1;
        while (i > 0) : (i -= 1) self.offsets[i] = self.offsets[i - 1];
        self.offsets[0] = 0;
        self.info.segment_bytes = arena.chunks.items[run].bytes.len + arena.chunks.items[edge_run].bytes.len - self.info.filter_bytes;
        self.info.edges = edge_count;
        self.info.build_peak = retained + kinds.len;
        self.info.scanned_bodies = n + scanned_fill;
        self.highest = highest;
        return self;
    }
    noinline fn countChunk(self: *Index, base: edit.Base, kinds: []const u8, has_edge: []u32, start: usize, end: usize, highest_out: *u64) void {
        var highest = highest_out.*;
        var total_edges: u64 = 0;
        const type_ids = base.store.type_ids;
        for (start..end) |row| {
            const text = base.store.recordAt(row).?;
            var refs = scan.Scanner.init(text);
            var count: u32 = 0;
            while (refs.next()) |id| {
                if (id > highest) highest = id;
                if (self.slot(base, id)) |s| {
                    self.offsets[s] +|= 1;
                    count += 1;
                }
            }
            if (count != 0) {
                total_edges += count;
                has_edge[row / 32] |= @as(u32, 1) << @intCast(row % 32);
            }
            const t = type_ids[row];
            if (t < kinds.len and kinds[t] & 2 != 0) if (guidFromText(text)) |id| self.addGuid(id);
        }
        self.info.edges += total_edges;
        highest_out.* = highest;
    }
    noinline fn fillRecord(self: *Index, base: edit.Base, text: []const u8, row: u32) void {
        var refs = scan.Scanner.init(text);
        while (refs.next()) |id| if (self.slot(base, id)) |s| {
            self.holders[self.offsets[s]] = row;
            self.offsets[s] += 1;
        };
    }
    inline fn slot(self: *const Index, base: edit.Base, id: u64) ?usize {
        const key: usize = if (self.by_id) std.math.cast(usize, id) orelse return null else base.baseRowForId(id) orelse return null;
        const w = key / 32;
        if (w >= self.bitmap.len) return null;
        const bit: u5 = @intCast(key % 32);
        if (self.bitmap[w] & (@as(u32, 1) << bit) == 0) return null;
        var rank = self.ranks[w];
        rank += @popCount(self.bitmap[w] & ((@as(u32, 1) << bit) - 1));
        return rank;
    }
    pub fn deinit(self: *Index, arena: *storage.Arena) void {
        if (self.edge_run) |run| arena.releaseIndexRun(run);
        arena.releaseIndexRun(self.header_run);
        self.edges.deinit(self.allocator);
        self.targets.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.guid_rows.deinit(self.allocator);
        self.guid_counts.deinit(self.allocator);
        for (self.bulk_deltas.items) |*delta| delta.deinit(self.allocator);
        self.bulk_index.clear(self.allocator);
        self.bulk_deltas.deinit(self.allocator);
    }

    pub fn discardBulk(self: *Index, i: usize) void {
        if (i < self.bulk_index.next) self.bulk_index.clear(self.allocator);
        if (i < self.bulk_deltas.items.len) self.bulk_deltas.items[i].deinit(self.allocator);
    }

    fn bulkDelta(self: *Index, i: usize) !*BulkDelta {
        if (i >= self.bulk_deltas.items.len) {
            const added = i + 1 - self.bulk_deltas.items.len;
            @memset(try self.bulk_deltas.addManyAsSlice(self.allocator, added), .{});
        }
        return &self.bulk_deltas.items[i];
    }

    pub fn bulkEdges(self: *Index, o: *edit.EditOverlay, batch: edit.bulk.Batch, i: usize) ![]const BulkEdge {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        const delta = try self.bulkDelta(i);
        if (delta.edges == null) delta.edges = try scanBulkEdges(self.allocator, o, batch, &self.info.scanned_bodies);
        return delta.edges.?;
    }

    pub fn bulkIntraEdges(self: *Index, o: *edit.EditOverlay, batch: edit.bulk.Batch, i: usize) ![]const BulkEdge {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        const delta = try self.bulkDelta(i);
        if (delta.intra_edges == null) delta.intra_edges = try scanBulkIntraEdges(self.allocator, o, batch, &self.info.scanned_bodies);
        return delta.intra_edges.?;
    }

    fn syncBulk(self: *Index, o: *edit.EditOverlay, base: edit.Base) !void {
        const index = &self.bulk_index;
        if (index.next == o.bulk_batches.items.len) return;
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        const a = self.allocator;
        // A partially indexed batch cannot be replayed over its own links.
        errdefer index.clear(a);
        const root = base.schema.entityIndex("IFCROOT") orelse edit.unknown_type;
        while (index.next < o.bulk_batches.items.len) : (index.next += 1) {
            const batch = o.bulk_batches.items[index.next];
            if (!batch.live) continue;
            for (batch.types.items, 0..) |run, j| {
                try index.types.put(a, run.type_id, {});
                if (!batch.cross_range_refs or run.type_id == edit.unknown_type or root == edit.unknown_type or !base.schema.isA(run.type_id, root)) continue;
                const end = if (j + 1 < batch.types.items.len) batch.types.items[j + 1].first else batch.ids.count;
                for (run.first..end) |offset| {
                    const record = batch.record(@intCast(offset));
                    self.info.scanned_bodies += 1;
                    const id = guidFromText(o.arena.body(record.handle, record.len)) orelse continue;
                    const row = batch.first_row + @as(u32, @intCast(offset));
                    const head = try index.guids.getOrPut(a, id);
                    if (head.found_existing) try index.previous.put(a, row, head.value_ptr.*);
                    head.value_ptr.* = row;
                }
            }
        }
    }

    pub fn hasAnyBulkGuids(self: *Index, o: *edit.EditOverlay, base: edit.Base) !bool {
        try self.syncBulk(o, base);
        return self.bulk_index.guids.count() != 0;
    }

    pub fn hasBulkGuid(self: *Index, o: *edit.EditOverlay, base: edit.Base, id: [22]u8) !bool {
        try self.syncBulk(o, base);
        var current = self.bulk_index.guids.get(id);
        while (current) |row| : (current = self.bulk_index.previous.get(row)) {
            if (o.isBulkOriginal(row, o.stagedState(base, row))) return true;
        }
        return false;
    }
    fn guidHash(id: [22]u8) u64 {
        var h: u64 = 14695981039346656037;
        for (id) |c| h = (h ^ c) *% 1099511628211;
        return h ^ (h >> 32);
    }
    pub fn addGuid(self: *Index, id: [22]u8) void {
        const hash = guidHash(id);
        for ([_]u64{ hash, std.math.rotl(u64, hash, 21), std.math.rotl(u64, hash, 42) }) |h| {
            const bit: usize = @intCast(h & (@as(u64, self.filter.len) * 32 - 1));
            self.filter[bit / 32] |= @as(u32, 1) << @intCast(bit % 32);
        }
    }
    /// Probes only the immutable base GUID filter (never polluted by delta/staged rows).
    pub fn mayHaveBaseGuid(self: *const Index, id: [22]u8) bool {
        const hash = guidHash(id);
        for ([_]u64{ hash, std.math.rotl(u64, hash, 21), std.math.rotl(u64, hash, 42) }) |h| {
            const bit: usize = @intCast(h & (@as(u64, self.filter.len) * 32 - 1));
            if (self.filter[bit / 32] & (@as(u32, 1) << @intCast(bit % 32)) == 0) return false;
        }
        return true;
    }
    /// True if `id` may exist in the base store or currently exists in staged/overlay rows.
    pub fn mayHaveGuid(self: *const Index, id: [22]u8) bool {
        return self.mayHaveBaseGuid(id) or self.stagedGuidCount(id) != 0;
    }
    fn unlink(self: *Index, row: u32) void {
        var cursor = self.rows.get(row) orelse return;
        while (cursor != none) {
            const e = self.edges.items[cursor];
            if (e.prev != none) self.edges.items[e.prev].next = e.next else self.targets.getPtr(e.target).?.* = e.next;
            if (e.next != none) self.edges.items[e.next].prev = e.prev;
            if (self.targets.get(e.target).? == none) _ = self.targets.remove(e.target);
            self.edges.items[cursor].next = self.free_head;
            self.free_head = cursor;
            self.free_count += 1;
            self.info.link_operations += 1;
            cursor = e.row_next;
        }
        _ = self.rows.remove(row);
    }
    fn uncountGuid(self: *Index, id: [22]u8) void {
        const count = self.guid_counts.getPtr(id) orelse return;
        count.* -= 1;
        if (count.* == 0) _ = self.guid_counts.remove(id);
    }
    /// Staged rows that hold `id` as their GlobalId.
    pub fn stagedGuidCount(self: *const Index, id: [22]u8) u32 {
        return self.guid_counts.get(id) orelse 0;
    }
    pub fn sync(self: *Index, o: *edit.EditOverlay, base: edit.Base) !void {
        // Walk the dense dirty list, not the set: `stage` keeps the set's
        // capacity at the size of the whole transaction, and helpers sync
        // several times per write, so cost must follow the rows touched since
        // the last sync. An empty list costs nothing.
        if (o.reference_dirty_rows.items.len == 0) return;
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        for (o.reference_dirty_rows.items) |row| {
            const state = o.stagedState(base, row);
            const indexed = state == .record and state.record.handle == .arena and !o.isBulkOriginal(row, state);
            var count: u32 = 0;
            if (indexed) {
                var refs = scan.Scanner.init(o.bytes(base, state.record));
                while (refs.next() != null) count = std.math.add(u32, count, 1) catch return mem.unknownOutOfMemory();
            }
            // All fallible reservations precede unlinking. On failure this row
            // remains dirty and its old chains remain internally consistent.
            try self.edges.ensureUnusedCapacity(self.allocator, count -| self.free_count);
            try self.targets.ensureUnusedCapacity(self.allocator, count);
            try self.rows.ensureUnusedCapacity(self.allocator, 1);
            try self.guid_rows.ensureUnusedCapacity(self.allocator, 1);
            try self.guid_counts.ensureUnusedCapacity(self.allocator, 1);
            self.unlink(row);
            if (self.guid_rows.fetchRemove(row)) |old| self.uncountGuid(old.value);
            if (!indexed) continue;
            self.info.scanned_bodies += 1;
            if (globalId(base, state.record, o.bytes(base, state.record))) |id| {
                self.guid_rows.putAssumeCapacity(row, id);
                const held = self.guid_counts.getOrPutAssumeCapacity(id);
                held.value_ptr.* = if (held.found_existing) held.value_ptr.* + 1 else 1;
            }
            var refs = scan.Scanner.init(o.bytes(base, state.record));
            var row_head: u32 = none;
            while (refs.next()) |id| {
                const target = self.targets.getOrPutAssumeCapacity(id);
                if (!target.found_existing) target.value_ptr.* = none;
                const i = if (self.free_head != none) reuse: {
                    const i = self.free_head;
                    self.free_head = self.edges.items[i].next;
                    self.free_count -= 1;
                    break :reuse i;
                } else append: {
                    self.edges.appendAssumeCapacity(undefined);
                    break :append @as(u32, @intCast(self.edges.items.len - 1));
                };
                const head = target.value_ptr.*;
                self.edges.items[i] = .{ .target = id, .holder = row, .prev = none, .next = head, .row_next = row_head };
                if (head != none) self.edges.items[head].prev = i;
                target.value_ptr.* = i;
                row_head = i;
                self.info.link_operations += 1;
            }
            if (row_head != none) self.rows.putAssumeCapacity(row, row_head);
        }
        o.clearReferenceDirty();
    }
    pub fn stats(self: *const Index, dirty_bytes: usize) Info {
        var result = self.info;
        result.delta_bytes = self.edges.capacity * @sizeOf(Edge) +
            @import("map.zig").bytes(u64, u32, &self.targets) +
            @import("map.zig").bytes(u32, u32, &self.rows) +
            @import("map.zig").bytes(u32, [22]u8, &self.guid_rows) +
            @import("map.zig").bytes([22]u8, u32, &self.guid_counts) + dirty_bytes;
        result.delta_bytes += self.bulk_index.bytes() + self.bulk_deltas.capacity * @sizeOf(BulkDelta);
        for (self.bulk_deltas.items) |delta| {
            if (delta.edges) |edges| result.delta_bytes += edges.len * @sizeOf(BulkEdge);
            if (delta.intra_edges) |edges| result.delta_bytes += edges.len * @sizeOf(BulkEdge);
        }
        return result;
    }
    /// True when the base contribution can be answered without scanning rows.
    pub fn coversTarget(self: *const Index, base: edit.Base, target: u64) bool {
        return target > @max(base.store.max_express_id, self.highest) or self.slot(base, target) != null;
    }

    /// Borrow sorted base rows for a covered target before an overlay exists.
    pub fn baseHolderRows(self: *const Index, base: edit.Base, target: u64) ?[]const u32 {
        const s = self.slot(base, target) orelse return null;
        return self.holders[self.offsets[s]..self.offsets[s + 1]];
    }

    /// After sync, append exact live holder slots. Repeated tokens can emit a
    /// slot more than once. Callers choose how to deduplicate and order them.
    pub fn appendHolderRows(self: *Index, o: *edit.EditOverlay, base: edit.Base, target: u64, a: std.mem.Allocator, rows: *std.ArrayList(u32)) !void {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        try self.appendIndexedRows(o, base, target, a, rows);
        try appendBulkEdgeRows(o, base, target, a, rows, self);
    }

    fn appendIndexedRows(self: *Index, o: *edit.EditOverlay, base: edit.Base, target: u64, a: std.mem.Allocator, rows: *std.ArrayList(u32)) !void {
        if (self.slot(base, target)) |s| {
            for (self.holders[self.offsets[s]..self.offsets[s + 1]]) |row| {
                const state = o.stagedState(base, row);
                if (state == .record and state.record.handle == .base) try rows.append(a, row);
            }
        } else if (!self.coversTarget(base, target)) {
            self.info.fallback_scans += 1;
            for (0..base.store.count()) |r| {
                const row: u32 = @intCast(r);
                const state = o.stagedState(base, row);
                if (state != .record or state.record.handle != .base) continue;
                self.info.scanned_bodies += 1;
                if (scan.contains(o.bytes(base, state.record), target)) try rows.append(a, row);
            }
        }
        var cursor = self.targets.get(target) orelse none;
        while (cursor != none) {
            const e = self.edges.items[cursor];
            try rows.append(a, e.holder);
            cursor = e.next;
        }
    }

    /// Whether the live holder rows of `target` are exactly `holder_row`.
    /// Stops at the second distinct holder, so a record that thousands of
    /// sets share costs the same as a private one.
    pub fn soleHolder(self: *Index, o: *edit.EditOverlay, base: edit.Base, target: u64, holder_row: u32, a: std.mem.Allocator) !bool {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        try self.sync(o, base);
        var found = false;
        var cursor = self.targets.get(target) orelse none;
        while (cursor != none) : (cursor = self.edges.items[cursor].next) {
            if (self.edges.items[cursor].holder != holder_row) return false;
            found = true;
        }
        if (self.slot(base, target)) |s| for (self.holders[self.offsets[s]..self.offsets[s + 1]]) |row| {
            const state = o.stagedState(base, row);
            if (state != .record or state.record.handle != .base) continue;
            if (row != holder_row) return false;
            found = true;
        };
        // The rest needs the full query: holders in constructed batches, and
        // base rows naming an ID the base segment does not cover.
        if (o.bulk_batches.items.len != 0 or !self.coversTarget(base, target)) {
            const all = try self.holdersFor(o, base, target, a);
            defer a.free(all);
            return all.len == 1 and all[0] == o.idAt(base, holder_row);
        }
        return found;
    }

    /// Base lists are row-ordered. Public results preserve Discovery's numeric
    /// holder-ID order, including files whose records are not ID-ordered.
    pub fn holdersFor(self: *Index, o: *edit.EditOverlay, base: edit.Base, target: u64, a: std.mem.Allocator) ![]u64 {
        return self.holdersOfTypes(o, base, target, null, a);
    }

    /// Holders of the permitted types only. They are filtered before sorting:
    /// a storey can have one containment per element, none of them wanted.
    pub fn holdersOfTypes(self: *Index, o: *edit.EditOverlay, base: edit.Base, target: u64, permitted: ?[]const bool, a: std.mem.Allocator) ![]u64 {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        // If the requested holder families never occur in the builders,
        // only original base rows and live overrides can contribute.
        const include_bulk = if (permitted) |types| include: {
            try self.syncBulk(o, base);
            break :include self.bulk_index.matches(types);
        } else o.bulk_batches.items.len != 0;
        try self.sync(o, base);
        var rows: std.ArrayList(u32) = .empty;
        defer rows.deinit(a);
        try self.appendIndexedRows(o, base, target, a, &rows);
        if (include_bulk) {
            // Cross-range edges omit local topology. Index the target's own
            // batch lazily once so repeated queries (e.g. ReplaceProductGeometry)
            // answer in O(log batch_size) instead of scanning the batch each time.
            for (o.bulk_batches.items, 0..) |batch, i| {
                if (!batch.live or target < batch.ids.first or target - batch.ids.first >= batch.ids.count) continue;
                const intra = try self.bulkIntraEdges(o, batch, i);
                const start = std.sort.lowerBound(BulkEdge, intra, target, BulkEdge.order);
                for (intra[start..]) |edge| {
                    if (edge.target != target) break;
                    const state = o.stagedState(base, edge.row);
                    if (allows(permitted, state) and o.isBulkOriginal(edge.row, state)) try rows.append(a, edge.row);
                }
                break;
            }
            try appendBulkEdgeRows(o, base, target, a, &rows, self);
        }
        if (permitted) |types| {
            var kept: usize = 0;
            for (rows.items) |row| if (allows(types, o.stagedState(base, row))) {
                rows.items[kept] = row;
                kept += 1;
            };
            rows.shrinkRetainingCapacity(kept);
        }
        wasm_sort.sortUnstable(u32, rows.items, {}, std.sort.asc(u32));
        var result: std.ArrayList(u64) = .empty;
        errdefer result.deinit(a);
        var previous: ?u32 = null;
        for (rows.items) |row| {
            if (previous == row) continue;
            previous = row;
            try result.append(a, o.idAt(base, row));
        }
        wasm_sort.sortUnstable(u64, result.items, {}, std.sort.asc(u64));
        return result.toOwnedSlice(a);
    }
};

/// Cross-range edges of one constructed batch, sorted by target. Edges to
/// the batch's own range are omitted: a query for such a target visits the
/// whole batch instead.
pub fn scanBulkEdges(a: std.mem.Allocator, o: *edit.EditOverlay, batch: edit.bulk.Batch, scanned: *u64) ![]BulkEdge {
    var edges: std.ArrayList(BulkEdge) = .empty;
    errdefer edges.deinit(a);
    for (0..batch.ids.count) |offset| {
        const row = batch.first_row + @as(u32, @intCast(offset));
        const record = batch.record(@intCast(offset));
        scanned.* += 1;
        var refs = scan.Scanner.init(o.arena.body(record.handle, record.len));
        while (refs.next()) |target| {
            if (target < batch.ids.first or target - batch.ids.first >= batch.ids.count)
                try edges.append(a, .{ .target = target, .row = row });
        }
    }
    wasm_sort.sortUnstable(BulkEdge, edges.items, {}, BulkEdge.lessThan);
    return edges.toOwnedSlice(a);
}

/// Intra-batch edges of one constructed batch, sorted by target. Built lazily
/// on first intra-batch holder query so repeated lookups avoid scanning the batch.
pub fn scanBulkIntraEdges(a: std.mem.Allocator, o: *edit.EditOverlay, batch: edit.bulk.Batch, scanned: *u64) ![]BulkEdge {
    var edges: std.ArrayList(BulkEdge) = .empty;
    errdefer edges.deinit(a);
    for (0..batch.ids.count) |offset| {
        const row = batch.first_row + @as(u32, @intCast(offset));
        const record = batch.record(@intCast(offset));
        scanned.* += 1;
        var refs = scan.Scanner.init(o.arena.body(record.handle, record.len));
        while (refs.next()) |target| {
            if (target >= batch.ids.first and target - batch.ids.first < batch.ids.count)
                try edges.append(a, .{ .target = target, .row = row });
        }
    }
    wasm_sort.sortUnstable(BulkEdge, edges.items, {}, BulkEdge.lessThan);
    return edges.toOwnedSlice(a);
}

/// Append the original rows of live cross-range batches that reference
/// target from outside its own batch. `source.bulkEdges(o, batch, i)` returns
/// the cached edges of batch i. Overridden rows are tracked elsewhere.
pub fn appendBulkEdgeRows(o: *edit.EditOverlay, base: edit.Base, target: u64, a: std.mem.Allocator, rows: *std.ArrayList(u32), source: anytype) !void {
    for (o.bulk_batches.items, 0..) |batch, i| {
        if (!batch.live or !batch.cross_range_refs) continue;
        if (target >= batch.ids.first and target - batch.ids.first < batch.ids.count) continue;
        const edges = try source.bulkEdges(o, batch, i);
        const start = std.sort.lowerBound(BulkEdge, edges, target, BulkEdge.order);
        for (edges[start..]) |edge| {
            if (edge.target != target) break;
            if (o.isBulkOriginal(edge.row, o.stagedState(base, edge.row))) try rows.append(a, edge.row);
        }
    }
}

fn allows(permitted: ?[]const bool, state: edit.State) bool {
    if (state != .record) return false;
    const types = permitted orelse return true;
    return state.record.type_id < types.len and types[state.record.type_id];
}

/// Zero-retention mode also serves as the deliberately simple oracle.
pub fn exactHolders(o: *edit.EditOverlay, base: edit.Base, target: u64, permitted: ?[]const bool, a: std.mem.Allocator) ![]u64 {
    var result: std.ArrayList(u64) = .empty;
    errdefer result.deinit(a);
    for (0..bound(o)) |r| {
        const row: u32 = @intCast(r);
        const state = o.stagedState(base, row);
        if (allows(permitted, state) and scan.contains(o.bytes(base, state.record), target)) try result.append(a, o.idAt(base, row));
    }
    wasm_sort.sortUnstable(u64, result.items, {}, std.sort.asc(u64));
    return result.toOwnedSlice(a);
}
