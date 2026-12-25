//! Exact delete-referrer query over the final staged view. Indexed routes
//! only choose candidate rows; every route reports through the same check.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const scan = cold_host.ref_scan;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
const Tokenizer = cold_host.parser_step_tokenizer.Tokenizer;
const IdSet = cold_host.map.Map(u64, void);
const mem = cold_host.memory;

pub const Referrer = struct {
    entity: u64,
    entity_type: []const u8,
    target: u64,
    attribute: ?u32,
};

pub const Refusal = struct {
    pub const limit = 64;
    // One entry per (live row, blocked target) pair, in slot order. A row
    // that references several targets has one entry per target, in token
    // order; each target's first token supplies the position. `total`
    // counts pairs.
    entries: [limit]Referrer = undefined,
    total: u32 = 0,
    names: std.heap.ArenaAllocator,
    complete: std.ArrayList(Referrer) = .empty,

    pub fn referrers(self: *const Refusal) []const Referrer {
        return self.entries[0..@min(self.total, limit)];
    }

    /// Helpers opt in to keeping every surviving holder, in slot order.
    pub fn allReferrers(self: *const Refusal) []const Referrer {
        return if (self.complete.items.len == 0) self.referrers() else self.complete.items;
    }
};

/// A helper may reuse the holder rows from its complete staged-view scan.
/// These are a superset of the holders for every ID in targets. Any row
/// changed by the pending transaction is checked again in its final state.
pub const HolderScan = struct { targets: *const IdSet, rows: []const u32 };

pub fn check(o: *edit.EditOverlay, base: edit.Base, scanned: ?HolderScan) !void {
    const p = &o.pending.?;
    if (!p.has_deletes) return;

    var targets: IdSet = .empty;
    defer targets.deinit(o.allocator);
    var first: ?u64 = null;
    for (p.changes.items) |change| {
        if (change.operation != .delete) continue;
        if (first) |id| {
            if (targets.count() == 0) try targets.put(o.allocator, id, {});
            try targets.put(o.allocator, change.entity, {});
        } else first = change.entity;
    }
    if (targets.count() == 0) {
        try checkTargets(o, base, first.?, scanned);
    } else {
        try checkTargets(o, base, &targets, scanned);
    }
    if (o.last_delete_refusal != null) return error.EntityReferenced;
}

fn checkTargets(o: *edit.EditOverlay, base: edit.Base, targets: anytype, scanned: ?HolderScan) !void {
    var rows: std.ArrayList(u32) = .empty;
    defer rows.deinit(o.allocator);
    // Every route yields a superset of the live referrer rows. checkRow
    // re-reads each candidate, so all routes report identical results.
    const collected = collectRows(o, base, targets, scanned, &rows) catch |err| blk: {
        if (err != error.OutOfMemory) return err;
        mem.noteRequest(0);
        break :blk false;
    };
    if (!collected) {
        rows.clearAndFree(o.allocator);
        o.delete_fallback_scans += 1;
        for (0..edit.reference.bound(o)) |row| try checkRow(o, base, @intCast(row), targets, true);
        return;
    }
    // Every candidate goes through checkRow and report, so each route counts
    // every matching row and honours complete_delete_refusal.
    wasm_sort.sortUnstable(u32, rows.items, {}, std.sort.asc(u32));
    var previous: ?u32 = null;
    for (rows.items) |row| {
        if (row == previous) continue;
        try checkRow(o, base, row, targets, false);
        previous = row;
    }
}

/// Route order: a helper's complete holder scan when it covers every
/// target, then the delete index when ready, then the reference index when
/// it covers every target, then the overlay alone when no base row can name
/// any target. Returns false when only a full scan can answer.
fn collectRows(o: *edit.EditOverlay, base: edit.Base, targets: anytype, scanned: ?HolderScan, rows: *std.ArrayList(u32)) !bool {
    if (scanned) |holders| {
        var ids = Targets(@TypeOf(targets)).init(targets);
        const covered = while (ids.next()) |id| {
            if (!holders.targets.contains(id)) break false;
        } else true;
        if (covered) {
            try rows.appendSlice(o.allocator, holders.rows);
            for (o.pending.?.changes.items) |change| try rows.append(o.allocator, change.row);
            return true;
        }
    }
    if (o.delete_cache) |*cache| if (cache.index) |*index| {
        var ids = Targets(@TypeOf(targets)).init(targets);
        while (ids.next()) |id| {
            if (aboveBase(o, base, id)) continue;
            // A dangling ID can still occur in untouched base rows.
            const target_row = index.rowForId(base, id) orelse return false;
            for (index.incoming(target_row)) |row| {
                const state = o.stagedState(base, row);
                if (state == .record and state.record.handle == .base) try rows.append(o.allocator, row);
            }
        }
        var delta = cache.delta.rows.iterator();
        while (delta.next()) |entry| {
            if (deltaMatches(entry.value_ptr.*, targets)) try rows.append(o.allocator, entry.key_ptr.*);
        }
        try appendPending(o, rows);
        try appendBulk(o, targets, rows);
        // Reuse the reference index's per-batch edges when it has them, and
        // free any copy the cache built before the reference index existed.
        if (o.reference_index) |*reference| {
            const borrow_guard = mem.borrowReferenceIndex();
            defer borrow_guard.release();
            cache.dropBulkEdges();
            try appendCrossBatch(o, base, targets, rows, reference);
        } else try appendCrossBatch(o, base, targets, rows, cache);
        return true;
    };
    if (o.reference_index) |*index| covered: {
        const borrow_guard = mem.borrowReferenceIndex();
        defer borrow_guard.release();
        var ids = Targets(@TypeOf(targets)).init(targets);
        while (ids.next()) |id| if (!index.coversTarget(base, id)) break :covered;
        try index.sync(o, base);
        ids = Targets(@TypeOf(targets)).init(targets);
        while (ids.next()) |id| try index.appendHolderRows(o, base, id, o.allocator, rows);
        try appendBulk(o, targets, rows);
        return true;
    }
    var ids = Targets(@TypeOf(targets)).init(targets);
    while (ids.next()) |id| if (!aboveBase(o, base, id)) return false;
    // Entities created in this session: only overlay rows can refer to them.
    var touched = o.touched_map.keyIterator();
    while (touched.next()) |row| try rows.append(o.allocator, row.*);
    for (o.base_rows..edit.reference.bound(o)) |row| try rows.append(o.allocator, @intCast(row));
    try appendPending(o, rows);
    return true;
}

/// No base record names an ID above the greatest base definition or
/// reference. The bound is known once any index or ID reservation ran.
fn aboveBase(o: *const edit.EditOverlay, base: edit.Base, id: u64) bool {
    const highest = o.highest_base_reference orelse return false;
    return id > @max(highest, base.store.max_express_id);
}

fn appendPending(o: *edit.EditOverlay, rows: *std.ArrayList(u32)) !void {
    var staged = o.pending.?.latest.keyIterator();
    while (staged.next()) |row| try rows.append(o.allocator, row.*);
}

/// Original constructed rows are kept out of both indexes. A bulk target
/// adds its own batch's rows. Holders in other batches come from the
/// cross-range edges (appendCrossBatch, or appendHolderRows).
fn appendBulk(o: *edit.EditOverlay, targets: anytype, rows: *std.ArrayList(u32)) !void {
    if (o.bulk_batches.items.len == 0) return;
    var seen: ?u32 = null;
    var ids = Targets(@TypeOf(targets)).init(targets);
    while (ids.next()) |id| {
        const row = o.appendedRow(id) orelse continue;
        const batch = o.bulkAt(row) orelse continue;
        if (seen == batch.first_row) continue;
        seen = batch.first_row;
        if (batch.live) for (0..batch.ids.count) |i| try rows.append(o.allocator, batch.first_row + @as(u32, @intCast(i)));
    }
}

/// Constructed rows in other batches that hold any target: products hold
/// base storeys, placements, contexts and solids from earlier batches.
fn appendCrossBatch(o: *edit.EditOverlay, base: edit.Base, targets: anytype, rows: *std.ArrayList(u32), source: anytype) !void {
    if (o.bulk_batches.items.len == 0) return;
    var ids = Targets(@TypeOf(targets)).init(targets);
    while (ids.next()) |id| try edit.reference.appendBulkEdgeRows(o, base, id, o.allocator, rows, source);
}

fn deltaMatches(refs: []const u64, targets: anytype) bool {
    if (@TypeOf(targets) == u64) return edit.delete_index.Delta.contains(refs, targets);
    for (refs) |id| if (targets.contains(id)) return true;
    return false;
}

fn Targets(comptime T: type) type {
    return struct {
        single: ?u64 = null,
        keys: if (T == u64) void else IdSet.KeyIterator = undefined,

        fn init(targets: T) @This() {
            return if (T == u64) .{ .single = targets } else .{ .keys = targets.keyIterator() };
        }
        fn next(self: *@This()) ?u64 {
            if (T == u64) {
                defer self.single = null;
                return self.single;
            }
            return if (self.keys.next()) |id| id.* else null;
        }
    };
}

fn checkRow(o: *edit.EditOverlay, base: edit.Base, row: u32, targets: anytype, comptime fallback: bool) !void {
    const state = o.stagedState(base, row);
    if (state != .record) return;
    if (fallback) o.delete_scanned_bodies += 1;
    const body = o.bytes(base, state.record);
    var refs = scan.Scanner.init(body);
    if (@TypeOf(targets) == u64) {
        while (refs.next()) |id| if (id == targets) return report(o, base, row, state.record, body, id, refs.pos);
        return;
    }
    // One entry per distinct blocked target the row names, at that target's
    // first token, so every target's referrer group is complete.
    var few: [8]u64 = undefined;
    var seen: std.ArrayList(u64) = .initBuffer(&few);
    var more: IdSet = .empty;
    defer more.deinit(o.allocator);
    while (refs.next()) |id| {
        if (!targets.contains(id)) continue;
        if (std.mem.indexOfScalar(u64, seen.items, id) != null or more.contains(id)) continue;
        if (seen.items.len < few.len) seen.appendAssumeCapacity(id) else try more.put(o.allocator, id, {});
        try report(o, base, row, state.record, body, id, refs.pos);
    }
}

fn firstComponent(body: []const u8) []const u8 {
    var tokens = Tokenizer.init(body);
    _ = tokens.next() catch return "";
    _ = tokens.next() catch return "";
    if ((tokens.next() catch return "") != .l_paren) return "";
    return switch (tokens.next() catch return "") {
        .keyword => |name| name,
        else => "",
    };
}

noinline fn report(o: *edit.EditOverlay, base: edit.Base, row: u32, entry: edit.Entry, body: []const u8, target: u64, token_end: usize) !void {
    if (o.last_delete_refusal == null) {
        const refusal = try o.allocator.create(Refusal);
        refusal.* = .{ .names = .init(o.allocator) };
        o.last_delete_refusal = refusal;
    }
    const refusal = o.last_delete_refusal.?;
    if (refusal.total < Refusal.limit or o.complete_delete_refusal) {
        const simple_name = switch (entry.handle) {
            .base => base.store.typeAt(row).?,
            .arena => if (entry.type_id != edit.unknown_type)
                base.schema.entityName(entry.type_id)
            else blk: {
                // Staged bodies are rewound on commit failure. Own any name
                // that could otherwise refer into those bodies.
                var tokens = Tokenizer.init(body);
                _ = try tokens.next();
                _ = try tokens.next();
                const name = (try tokens.next()).keyword;
                break :blk try refusal.names.allocator().dupe(u8, name);
            },
        };
        var attribute: ?u32 = null;
        if (simple_name.len != 0) {
            var attrs = AttrIterator.init(body);
            var i: u32 = 0;
            while (attrs.next()) |raw| : (i += 1) {
                const start = @intFromPtr(raw.ptr) - @intFromPtr(body.ptr);
                if (token_end <= start) break;
                if (token_end > start + raw.len) continue;
                attribute = i;
                break;
            }
        }
        const name = if (simple_name.len == 0) firstComponent(body) else simple_name;
        const referrer: Referrer = .{ .entity = o.idAt(base, row), .entity_type = name, .target = target, .attribute = attribute };
        if (refusal.total < Refusal.limit) {
            refusal.entries[refusal.total] = referrer;
        } else {
            const allocator = refusal.names.allocator();
            if (refusal.total == Refusal.limit) try refusal.complete.appendSlice(allocator, refusal.entries[0..]);
            try refusal.complete.append(allocator, referrer);
        }
    }
    refusal.total += 1;
}
