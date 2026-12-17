//! Immutable reverse edges keyed by base record slot, plus a committed delta
//! of overlay rows that hold references. Index pages come from the shared
//! edit page pool and return to it on release.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const scan = cold_host.ref_scan;
const mem = cold_host.memory;
const Map = cold_host.map.Map;

pub const Budget = struct {
    retained: u64 = std.math.maxInt(u64),
    requested_peak: u64 = std.math.maxInt(u64),
    committed: u64 = std.math.maxInt(u64),

    fn unlimited(self: Budget) bool {
        return std.meta.eql(self, Budget{});
    }
};

pub const Phase = enum(u32) { idle, measure, count, fill, ready, deferred, released };
pub const Info = extern struct {
    phase: Phase = .idle,
    rows_done: u32 = 0,
    rows_total: u32 = 0,
    automatic_due: u32 = 0,
    /// 1 when the build in progress, or the ready index, started automatically.
    automatic: u32 = 0,
    reserved: u32 = 0,
    fallback_scans: u64 = 0,
    retained_bytes: u64 = 0,
    requested_peak_bytes: u64 = 0,
    committed_bytes: u64 = 0,
    delta_bytes: u64 = 0,
};

// A full scan traverses the final view once regardless of target count.
// Calibrated in full-scan equivalents (see the M2-B measurements).
pub const scans_before_build = if (mem.is_wasm) 8 else 6;
/// An automatic build may take at most this share of the remaining headroom.
pub const automatic_headroom_divisor = 2;
const page = if (mem.is_wasm) mem.page else 4096;

pub const Cache = struct {
    allocator: std.mem.Allocator,
    builder: ?Builder = null,
    index: ?Index = null,
    automatic_index: bool = false,
    delta: Delta = .{},
    /// Cross-range edges of live constructed batches, by batch index, built
    /// on first query. Used when no reference index holds the same edges.
    bulk_edges: std.ArrayList(?[]edit.reference.BulkEdge) = .empty,
    /// Explicit release opts out of automatic builds until an explicit step.
    released: bool = false,
    /// After a refused automatic build, retry only once the scan count
    /// reaches this value. Each refusal doubles the wait.
    retry_at: ?u64 = null,
    refusals: u6 = 0,

    pub fn init(a: std.mem.Allocator) Cache {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Cache) void {
        self.drop();
    }

    /// Discard a build in progress. A ready index is kept.
    pub fn cancel(self: *Cache) void {
        if (self.builder) |*builder| builder.index.release(self.allocator);
        self.builder = null;
    }

    fn drop(self: *Cache) void {
        self.cancel();
        if (self.index) |*index| index.release(self.allocator);
        self.index = null;
        self.automatic_index = false;
        self.delta.deinit(self.allocator);
        self.dropBulkEdges();
    }

    /// Free the cached cross-range edges. A reference index holds the same
    /// edges, so once it serves the delete route this copy is redundant.
    pub fn dropBulkEdges(self: *Cache) void {
        for (self.bulk_edges.items) |edges| if (edges) |slice| self.allocator.free(slice);
        self.bulk_edges.deinit(self.allocator);
        self.bulk_edges = .empty;
    }

    /// A batch that stops being live may be rebuilt differently on redo.
    pub fn discardBulk(self: *Cache, i: usize) void {
        if (i >= self.bulk_edges.items.len) return;
        if (self.bulk_edges.items[i]) |edges| self.allocator.free(edges);
        self.bulk_edges.items[i] = null;
    }

    pub fn bulkEdges(self: *Cache, o: *edit.EditOverlay, batch: edit.bulk.Batch, i: usize) ![]const edit.reference.BulkEdge {
        if (i >= self.bulk_edges.items.len) {
            const added = i + 1 - self.bulk_edges.items.len;
            @memset(try self.bulk_edges.addManyAsSlice(self.allocator, added), null);
        }
        if (self.bulk_edges.items[i] == null)
            self.bulk_edges.items[i] = try edit.reference.scanBulkEdges(self.allocator, o, batch, &o.delete_scanned_bodies);
        return self.bulk_edges.items[i].?;
    }

    fn bulkBytes(self: *const Cache) u64 {
        var total: u64 = self.bulk_edges.capacity * @sizeOf(?[]edit.reference.BulkEdge);
        for (self.bulk_edges.items) |edges| if (edges) |slice| {
            total += slice.len * @sizeOf(edit.reference.BulkEdge);
        };
        return total;
    }

    /// Return every index page. Deletes use the other query paths until an
    /// explicit build.
    pub fn release(self: *Cache) void {
        self.drop();
        self.released = true;
        self.retry_at = null;
        self.refusals = 0;
    }

    /// An optional cache must not fail an affordable edit. Drop it and let
    /// automatic preparation retry later.
    pub fn dropUnderPressure(self: *Cache, scans: u64) void {
        self.drop();
        self.deferRetry(scans);
        mem.noteRequest(0);
    }

    pub fn deferRetry(self: *Cache, scans: u64) void {
        const wait = std.math.shl(u64, scans_before_build, self.refusals);
        self.retry_at = scans +| wait;
        self.refusals +|= 1;
    }

    pub fn automaticDue(self: *const Cache, scans: u64) bool {
        if (self.index != null or self.released) return false;
        if (self.builder) |builder| return builder.automatic;
        if (scans < scans_before_build) return false;
        return if (self.retry_at) |at| scans >= at else true;
    }

    pub fn info(self: *const Cache, rows: u32, scans: u64) Info {
        var result: Info = .{ .rows_total = rows, .fallback_scans = scans, .automatic_due = @intFromBool(self.automaticDue(scans)) };
        if (self.index) |index| {
            result.phase = .ready;
            result.automatic = @intFromBool(self.automatic_index);
            result.rows_done = rows;
            result.retained_bytes = index.requestedBytes();
            result.requested_peak_bytes = index.peak;
            result.committed_bytes = index.committed;
            result.delta_bytes = self.delta.bytes() + self.bulkBytes();
        } else if (self.builder) |builder| {
            result.phase = builder.phase;
            result.rows_done = builder.row;
            result.automatic = @intFromBool(builder.automatic);
            result.requested_peak_bytes = builder.index.peak;
            result.committed_bytes = builder.index.committed;
        } else if (self.released) {
            result.phase = .released;
        } else if (self.retry_at) |at| {
            if (scans < at) result.phase = .deferred;
        }
        return result;
    }

    /// One chunk of source rows per call. Mutations can publish between calls.
    /// Only the final step reads the current committed overlay. An automatic
    /// step never takes over an explicit build, and starts only when due.
    pub fn step(self: *Cache, base: edit.Base, o: ?*const edit.EditOverlay, budget: Budget, rows: u32, automatic: bool, scans: u64) !void {
        if (self.index != null) return;
        if (automatic) {
            if (!self.automaticDue(scans)) return;
        } else {
            self.released = false;
            self.retry_at = null;
            self.refusals = 0;
            if (self.builder) |*active| {
                // An explicit call without limits continues an automatic build.
                if (active.automatic and budget.unlimited()) {
                    active.automatic = false;
                    active.budget = budget;
                } else if (active.automatic or !std.meta.eql(active.budget, budget)) self.cancel();
            }
        }
        errdefer {
            self.cancel();
            if (automatic) self.deferRetry(scans);
        }
        if (self.builder == null) {
            const limit = if (automatic) automaticBudget() else budget;
            self.builder = try Builder.init(base, limit, automatic);
        }
        const builder = &self.builder.?;
        if (!try builder.step(self.allocator, base, rows)) return;
        if (o) |overlay| try self.delta.initFrom(self.allocator, overlay);
        self.index = builder.index;
        self.automatic_index = builder.automatic;
        self.builder = null;
        self.refusals = 0;
        self.retry_at = null;
    }

    fn automaticBudget() Budget {
        const available = mem.availableBytes();
        if (available == std.math.maxInt(u64)) return .{};
        return .{ .committed = available / automatic_headroom_divisor };
    }
};

pub const Index = struct {
    offsets: []u32 = &.{},
    holders: []u32 = &.{},
    peak: u64 = 0,
    committed: u64 = 0,
    /// Greatest base definition or reference ID. Nothing in the base can
    /// refer to a larger ID.
    highest: u64 = 0,

    fn release(self: *Index, a: std.mem.Allocator) void {
        freeRun(a, self.offsets);
        freeRun(a, self.holders);
        self.* = .{};
    }

    fn requestedBytes(self: Index) u64 {
        return (@as(u64, self.offsets.len) + self.holders.len) * 4;
    }

    pub fn rowForId(_: *const Index, base: edit.Base, id: u64) ?u32 {
        const count = base.store.count();
        if (count == 0 or id > base.store.max_express_id) return null;
        // Contiguous runs usually resolve with one checked column access.
        const guess = id -% base.store.express_ids.at(0);
        if (guess < count and base.store.express_ids.at(@intCast(guess)) == id) return @intCast(guess);
        return base.baseRowForId(id);
    }

    pub fn incoming(self: *const Index, row: u32) []const u32 {
        return self.holders[self.offsets[row]..self.offsets[row + 1]];
    }
};

fn runBytes(words: usize) u64 {
    return std.mem.alignForward(u64, @as(u64, words) * 4, page);
}

fn allocRun(a: std.mem.Allocator, words: usize) ![]u32 {
    if (words == 0) return &.{};
    if (!mem.is_wasm) return a.alloc(u32, words);
    const ptr = mem.grow(@intCast(runBytes(words))) orelse return error.OutOfMemory;
    const start: [*]u32 = @ptrCast(@alignCast(ptr));
    return start[0..words];
}

fn freeRun(a: std.mem.Allocator, words: []u32) void {
    if (words.len == 0) return;
    if (!mem.is_wasm) return a.free(words);
    const bytes: [*]u8 = @ptrCast(words.ptr);
    mem.releasePages(bytes[0..@intCast(runBytes(words.len))]);
}

const Builder = struct {
    phase: Phase,
    row: u32 = 0,
    budget: Budget,
    automatic: bool,
    index: Index = .{},
    edge_count: u64 = 0,

    fn init(base: edit.Base, budget: Budget, automatic: bool) !Builder {
        const n = base.store.count();
        var self: Builder = .{ .phase = .measure, .budget = budget, .automatic = automatic };
        self.index.highest = base.store.max_express_id;
        if (!self.fits(n, 0)) return overBudget(headerBytes(n));
        // Each token needs at least two source bytes. With normal headroom,
        // count straight into the offset column. Tight budgets get an exact
        // allocation-free sizing pass before any page is requested.
        if (self.fits(n, base.store.source.len / 2)) self.phase = .count;
        return self;
    }

    fn headerBytes(n: usize) u64 {
        return (@as(u64, n) + 1) * 4;
    }

    fn fits(self: *const Builder, rows: usize, edges: u64) bool {
        const header_bytes = headerBytes(rows);
        const max_run = std.math.maxInt(usize) - (page - 1);
        if (edges > std.math.maxInt(u32) or header_bytes > max_run or edges * 4 > max_run) return false;
        const requested = header_bytes + edges * 4;
        if (requested > self.budget.retained or requested > self.budget.requested_peak) return false;
        const committed = runBytes(rows + 1) + runBytes(@intCast(edges));
        return committed <= self.budget.committed and committed <= mem.availableBytes() +| self.index.committed;
    }

    fn overBudget(bytes: u64) error{OutOfMemory} {
        mem.noteRequest(@intCast(@min(bytes, std.math.maxInt(usize))));
        return error.OutOfMemory;
    }

    fn allocateHeader(self: *Builder, a: std.mem.Allocator, n: usize) !void {
        self.index.offsets = try allocRun(a, n + 1);
        @memset(self.index.offsets, 0);
        self.index.committed = runBytes(n + 1);
        self.index.peak = self.index.requestedBytes();
    }

    fn step(self: *Builder, a: std.mem.Allocator, base: edit.Base, rows: u32) !bool {
        const n: u32 = @intCast(base.store.count());
        if (self.phase == .count and self.row == 0 and self.index.offsets.len == 0) try self.allocateHeader(a, n);
        const stop = @min(n, self.row +| rows);
        while (self.row < stop) : (self.row += 1) {
            const text = base.store.recordAt(self.row).?;
            switch (self.phase) {
                .measure => self.measure(base, text),
                .count => self.count(base, text),
                .fill => self.fill(base, text),
                else => unreachable,
            }
        }
        if (self.row != n) return false;
        switch (self.phase) {
            .measure => {
                if (!self.fits(n, self.edge_count)) return overBudget(headerBytes(n) + self.edge_count * 4);
                self.phase = .count;
                self.row = 0;
                self.edge_count = 0;
                self.index.highest = base.store.max_express_id;
                try self.allocateHeader(a, n);
            },
            .count => {
                if (!self.fits(n, self.edge_count)) return overBudget(headerBytes(n) + self.edge_count * 4);
                self.index.holders = try allocRun(a, @intCast(self.edge_count));
                self.index.committed += runBytes(@intCast(self.edge_count));
                self.index.peak = self.index.requestedBytes();
                var sum: u32 = 0;
                for (self.index.offsets) |*offset| {
                    const previous = offset.*;
                    offset.* = sum;
                    sum += previous;
                }
                self.phase = .fill;
                self.row = 0;
            },
            .fill => {
                const offsets = self.index.offsets;
                std.mem.copyBackwards(u32, offsets[1..], offsets[0 .. offsets.len - 1]);
                offsets[0] = 0;
                return true;
            },
            else => unreachable,
        }
        return false;
    }

    noinline fn measure(self: *Builder, base: edit.Base, text: []const u8) void {
        var refs = scan.Scanner.init(text);
        while (refs.next()) |id| {
            self.edge_count += @intFromBool(self.index.rowForId(base, id) != null);
        }
    }

    noinline fn count(self: *Builder, base: edit.Base, text: []const u8) void {
        var refs = scan.Scanner.init(text);
        while (refs.next()) |id| {
            self.index.highest = @max(self.index.highest, id);
            const row = self.index.rowForId(base, id) orelse continue;
            self.index.offsets[row] +|= 1;
            self.edge_count += 1;
        }
    }

    noinline fn fill(self: *Builder, base: edit.Base, text: []const u8) void {
        var refs = scan.Scanner.init(text);
        while (refs.next()) |id| {
            const row = self.index.rowForId(base, id) orelse continue;
            const offset = &self.index.offsets[row];
            self.index.holders[offset.*] = self.row;
            offset.* += 1;
        }
    }
};

pub const Direction = enum { forward, backward };

pub const Delta = struct {
    // The overlay already publishes a touched-base bitset atomically with
    // its rows. This map only holds rows that contribute references.
    rows: Map(u32, []u64) = .empty,
    ref_bytes: u64 = 0,

    pub fn bytes(self: *const Delta) u64 {
        return self.ref_bytes + cold_host.map.bytes(u32, []u64, &self.rows);
    }

    fn deinit(self: *Delta, a: std.mem.Allocator) void {
        var it = self.rows.valueIterator();
        while (it.next()) |refs| a.free(refs.*);
        self.rows.deinit(a);
        self.* = .{};
    }

    fn initFrom(self: *Delta, a: std.mem.Allocator, o: *const edit.EditOverlay) !void {
        errdefer self.deinit(a);
        var touched = o.touched_map.iterator();
        while (touched.next()) |entry| try self.add(a, o, entry.key_ptr.*, entry.value_ptr.*);
        for (o.appended.items, 0..) |state, i| try self.add(a, o, o.ordinaryRow(@intCast(i)), state);
        var overrides = o.bulk_overrides.iterator();
        while (overrides.next()) |entry| try self.add(a, o, entry.key_ptr.*, entry.value_ptr.*);
    }

    fn add(self: *Delta, a: std.mem.Allocator, o: *const edit.EditOverlay, row: u32, state: edit.State) !void {
        const refs = try collect(a, o, row, state);
        if (refs.len == 0) return;
        errdefer a.free(refs);
        try self.rows.put(a, row, refs);
        self.ref_bytes += @as(u64, refs.len) * 8;
    }

    /// Only rows that gain references allocate. Rows that lose them are
    /// removed during publication without allocating.
    pub fn prepare(self: *Delta, a: std.mem.Allocator, o: *const edit.EditOverlay, changes: []const edit.Change, direction: Direction) !Update {
        var update: Update = .{};
        errdefer update.deinit(a);
        for (0..changes.len) |i| {
            const change = changes[if (direction == .forward) i else changes.len - i - 1];
            const state = if (direction == .forward) change.next else change.previous;
            const refs = try collect(a, o, change.row, state);
            if (refs.len == 0) continue;
            errdefer a.free(refs);
            try update.rows.append(a, .{ .position = @intCast(i), .refs = refs });
        }
        try self.rows.ensureUnusedCapacity(a, @intCast(update.rows.items.len));
        return update;
    }

    fn collect(a: std.mem.Allocator, o: *const edit.EditOverlay, row: u32, state: edit.State) ![]u64 {
        if (state != .record or state.record.handle != .arena) return &.{};
        // Original constructed rows stay out of the delta. A query visits a
        // bulk target's own batch, plus the per-batch cross-range edges.
        if (o.isBulkConstructed(row, state)) return &.{};
        const text = o.arena.body(state.record.handle.arena, state.record.len);
        var refs = scan.Scanner.init(text);
        var count: usize = 0;
        while (refs.next() != null) count += 1;
        if (count == 0) return &.{};
        const result = try a.alloc(u64, count);
        refs = scan.Scanner.init(text);
        for (result) |*id| id.* = refs.next().?;
        wasm_sort.sortUnstable(u64, result, {}, std.sort.asc(u64));
        return result;
    }

    pub fn contains(refs: []const u64, target: u64) bool {
        var lo: usize = 0;
        var hi = refs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (refs[mid] == target) return true;
            if (refs[mid] < target) lo = mid + 1 else hi = mid;
        }
        return false;
    }

    const Row = struct { position: u32, refs: []u64 };
    pub const Update = struct {
        rows: std.ArrayList(Row) = .empty,

        /// Apply the same changes in the same direction as prepare. Consumes
        /// the update: `a` must be the allocator that prepared it.
        pub fn publish(self: *Update, delta: *Delta, a: std.mem.Allocator, changes: []const edit.Change, direction: Direction) void {
            var next: usize = 0;
            for (0..changes.len) |i| {
                const slot = changes[if (direction == .forward) i else changes.len - i - 1].row;
                if (delta.rows.fetchRemove(slot)) |old| {
                    delta.ref_bytes -= @as(u64, old.value.len) * 8;
                    a.free(old.value);
                }
                if (next == self.rows.items.len or self.rows.items[next].position != i) continue;
                const refs = self.rows.items[next].refs;
                delta.rows.putAssumeCapacity(slot, refs);
                delta.ref_bytes += @as(u64, refs.len) * 8;
                next += 1;
            }
            // The reference slices now belong to the delta.
            self.rows.deinit(a);
            self.* = .{};
        }

        pub fn deinit(self: *Update, a: std.mem.Allocator) void {
            for (self.rows.items) |row| a.free(row.refs);
            self.rows.deinit(a);
        }
    };
};
