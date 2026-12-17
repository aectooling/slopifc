//! Read-view transport parity. Platform-neutral: also compiled for
//! wasm32-wasi. Paged reads are checked against the pinned borrow, against an
//! independent save/reopen of the same revision and, for inverse lookups,
//! against the reference index at that revision.
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const view = @import("read_view.zig");
const fixture = @import("read_view_fixture.zig");
const header = @import("header.zig");
const oracle = @import("pin_test.zig");
const Model = oracle.Model;
const a = t.allocator;

const page_sizes = [_]u32{ view.min_page_bytes, 4096, 64 * 1024, view.max_page_bytes };

/// Answers holders from the model's M2-B index at exactly its current stamp.
const ModelIndex = struct {
    model: *Model,
    calls: usize = 0,

    fn source(self: *ModelIndex) view.IndexSource {
        return .{ .context = self, .holders = holders };
    }
    fn holders(context: *anyopaque, stamp: pin.Stamp, target: u64, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u64 {
        const self: *ModelIndex = @ptrCast(@alignCast(context));
        const o = &self.model.overlay;
        if (!self.model.stamp().eql(stamp) or o.pending != null or o.reference_index == null) return null;
        self.calls += 1;
        return try o.referenceHolders(self.model.base(), target, allocator);
    }
};

const Row = struct { id: u64, type_id: u16, bytes: []u8 };
const Holder = struct { id: u64, attribute: u32, member: u32 };

fn freeRows(rows: []Row) void {
    for (rows) |row| a.free(row.bytes);
    a.free(rows);
}

/// Page a whole sequence, checking page bounds, cursor binding and fragments.
fn pageRows(borrow: *const pin.Borrow, request: view.Request, options: view.Options) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    errdefer {
        for (rows.items) |row| a.free(row.bytes);
        rows.deinit(a);
    }
    const buffer = try a.alloc(u8, request.page_bytes);
    defer a.free(buffer);
    var cursor: ?view.Cursor = null;
    var partial: ?std.ArrayList(u8) = null;
    defer if (partial) |*p| p.deinit(a);
    var pages: usize = 0;
    while (true) : (pages += 1) {
        const used = try view.read(borrow, request, cursor, buffer, options);
        try t.expect(used <= request.page_bytes);
        const page = try view.Decoded.parse(buffer[0..used]);
        try t.expectEqual(borrow.stamp().revision, page.header.next.revision);
        if (request.max_items != 0) try t.expect(page.header.count <= request.max_items);
        var fragments = page.fragments();
        var seen: u32 = 0;
        while (fragments.next()) |fragment| : (seen += 1) {
            const entry = fragment.entry;
            const whole = entry.flags & view.fragment_first != 0 and entry.flags & view.fragment_last != 0;
            // Only a row larger than an empty page is split. Its first and
            // middle fragments fill a page alone; its last opens a page.
            if (!whole and entry.flags & view.fragment_last == 0) try t.expectEqual(@as(u32, 1), page.header.count);
            if (!whole) try t.expectEqual(@as(u32, 0), seen);
            if (!whole) try t.expect(@sizeOf(view.RowEntry) + std.mem.alignForward(usize, entry.total_len, 8) > request.page_bytes - @sizeOf(view.PageHeader));
            if (entry.flags & view.fragment_first != 0) {
                try t.expect(partial == null);
                try t.expectEqual(@as(u32, 0), entry.fragment_offset);
                partial = .empty;
            }
            try t.expectEqual(@as(usize, entry.fragment_offset), partial.?.items.len);
            try partial.?.appendSlice(a, fragment.bytes);
            if (entry.flags & view.fragment_last != 0) {
                try t.expectEqual(@as(usize, entry.total_len), partial.?.items.len);
                try rows.append(a, .{ .id = entry.id, .type_id = entry.type_id, .bytes = try partial.?.toOwnedSlice(a) });
                partial = null;
            }
        }
        try t.expectEqual(page.header.count, seen);
        if (page.done()) break;
        // Progress: a page without entries must have stopped at the budget.
        if (page.header.count == 0) try t.expect(page.header.flags & view.page_budget != 0);
        cursor = page.header.next;
        try t.expect(pages < 1_000_000);
    }
    try t.expect(partial == null);
    // A finished cursor keeps answering an empty final page.
    const again = try view.read(borrow, request, cursor, buffer, options);
    if (cursor != null) try t.expect((try view.Decoded.parse(buffer[0..again])).done());
    return rows.toOwnedSlice(a);
}

fn directRows(borrow: *const pin.Borrow, type_id: ?u16) ![]Row {
    var rows: std.ArrayList(Row) = .empty;
    errdefer {
        for (rows.items) |row| a.free(row.bytes);
        rows.deinit(a);
    }
    var iterator = if (type_id) |id| borrow.rowsOfType(id, true) else borrow.rows();
    while (try iterator.next()) |row| try rows.append(a, .{ .id = row.id, .type_id = row.type_id, .bytes = try a.dupe(u8, try borrow.statement(row)) });
    return rows.toOwnedSlice(a);
}

fn expectRows(expected: []const Row, actual: []const Row) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, r| {
        try t.expectEqual(e.id, r.id);
        try t.expectEqual(e.type_id, r.type_id);
        try t.expectEqualStrings(e.bytes, r.bytes);
    }
}

fn pageHolders(borrow: *const pin.Borrow, request: view.Request, options: view.Options, indexed: *bool) ![]Holder {
    var holders: std.ArrayList(Holder) = .empty;
    errdefer holders.deinit(a);
    const buffer = try a.alloc(u8, request.page_bytes);
    defer a.free(buffer);
    var cursor: ?view.Cursor = null;
    indexed.* = false;
    while (true) {
        const used = try view.read(borrow, request, cursor, buffer, options);
        const page = try view.Decoded.parse(buffer[0..used]);
        if (page.header.flags & view.page_indexed != 0) indexed.* = true;
        if (request.max_items != 0) try t.expect(page.header.count <= request.max_items);
        for (page.entries(view.HolderEntry)) |entry| {
            const row = borrow.byId(entry.id).?;
            try t.expectEqual(row.slot, entry.slot);
            try t.expectEqual(row.type_id, entry.type_id);
            try holders.append(a, .{ .id = entry.id, .attribute = entry.attribute, .member = entry.member });
        }
        if (page.done()) break;
        if (page.header.count == 0) try t.expect(page.header.flags & view.page_budget != 0);
        cursor = page.header.next;
    }
    return holders.toOwnedSlice(a);
}

fn directHolders(borrow: *const pin.Borrow, target: u64, role: pin.Role) ![]Holder {
    var holders: std.ArrayList(Holder) = .empty;
    errdefer holders.deinit(a);
    var scan = borrow.incoming(target, role, null);
    while (try scan.next()) |holder| try holders.append(a, .{ .id = holder.row.id, .attribute = holder.attribute, .member = holder.member });
    return holders.toOwnedSlice(a);
}

fn expectHolders(expected: []const Holder, actual: []const Holder) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, r| try t.expectEqual(e, r);
}

fn incomingRequest(target: u64, mode: view.Mode, page_bytes: u32, max_items: u32, budget: u64) view.Request {
    return .{ .kind = @backingInt(view.Kind.incoming), .target = target, .mode = @backingInt(mode), .page_bytes = page_bytes, .max_items = max_items, .scan_budget = budget };
}

/// Scan/index parity at the model's current revision: every live target,
/// unscoped and role-scoped, paged with resumes inside wide rows, budget
/// stops and both modes, equals the direct pinned scan; the indexed holder
/// set equals `referenceHolders`.
fn expectIndexParity(model: *Model, borrow: *const pin.Borrow) !void {
    var index: ModelIndex = .{ .model = model };
    const options: view.Options = .{ .scratch = a, .index = index.source() };
    var rows = borrow.rows();
    const polyline = borrow.schema().entityIndex("IFCPOLYLINE").?;
    while (try rows.next()) |row| {
        for ([_]pin.Role{ .{}, .{ .type_id = polyline, .attribute = 0 } }) |role| {
            const expected = try directHolders(borrow, row.id, role);
            defer a.free(expected);
            const ids = try model.overlay.referenceHolders(model.base(), row.id, a);
            defer a.free(ids);
            if (role.type_id == null) {
                // The index's holder IDs are exactly the distinct scanned holders.
                var distinct: std.ArrayList(u64) = .empty;
                defer distinct.deinit(a);
                for (expected) |holder| if (std.mem.indexOfScalar(u64, distinct.items, holder.id) == null) try distinct.append(a, holder.id);
                std.mem.sort(u64, distinct.items, {}, std.sort.asc(u64));
                try t.expectEqualSlices(u64, ids, distinct.items);
            }
            // Wide targets page in a handful of large pages: an indexed
            // page recomputes the holder list, so tiny pages are quadratic.
            const small = expected.len <= 64;
            const few: u32 = @intCast(expected.len / 4 + 1);
            for ([_]view.Mode{ .scan, .index, .auto }) |mode| {
                for ([_][3]u64{ .{ 64 * 1024, 0, 0 }, .{ view.min_page_bytes, 7, 0 }, .{ 64 * 1024, 0, 1 }, .{ view.min_page_bytes, 1, 2 } }) |bounds| {
                    const page_bytes: u32 = if (small) @intCast(bounds[0]) else 64 * 1024;
                    const max_items: u32 = if (bounds[1] == 0) 0 else if (small) @intCast(bounds[1]) else few;
                    var request = incomingRequest(row.id, mode, page_bytes, max_items, bounds[2]);
                    if (role.type_id) |type_id| {
                        request.type_id = type_id;
                        request.flags = view.request_include_subtypes;
                        request.attribute = role.attribute.?;
                    }
                    var indexed = false;
                    const actual = try pageHolders(borrow, request, options, &indexed);
                    defer a.free(actual);
                    try expectHolders(expected, actual);
                    try t.expectEqual(mode != .scan, indexed);
                }
            }
        }
    }
    try t.expect(index.calls != 0);
}

/// Rows, outgoing edges and header of a pinned revision, paged at every
/// page size, equal the direct borrow and the reopened save.
fn expectTransport(borrow: *const pin.Borrow, reopened: *const pin.Borrow) !void {
    const expected = try directRows(reopened, null);
    defer freeRows(expected);
    const direct = try directRows(borrow, null);
    defer freeRows(direct);
    try expectRows(expected, direct);
    const options: view.Options = .{ .scratch = a };
    for (page_sizes) |size| {
        for ([_][2]u32{ .{ 0, 0 }, .{ 2, 0 }, .{ 0, 1 } }) |bounds| {
            // The smallest page fragments a 1.3 MB row 20,000 times; once is enough.
            if (size == view.min_page_bytes and bounds[0] + bounds[1] != 0) continue;
            const request: view.Request = .{ .kind = @backingInt(view.Kind.rows), .page_bytes = size, .max_items = bounds[0], .scan_budget = bounds[1] };
            const paged = try pageRows(borrow, request, options);
            defer freeRows(paged);
            try expectRows(expected, paged);
        }
    }
    // A type-scoped sequence with a one-slot budget.
    const point = borrow.schema().entityIndex("IFCCARTESIANPOINT").?;
    const typed_expected = try directRows(reopened, point);
    defer freeRows(typed_expected);
    const typed = try pageRows(borrow, .{ .kind = @backingInt(view.Kind.rows), .type_id = point, .flags = view.request_include_subtypes, .page_bytes = 4096, .scan_budget = 1 }, options);
    defer freeRows(typed);
    try expectRows(typed_expected, typed);

    // Outgoing edges of every row, through small pages.
    var rows = borrow.rows();
    while (try rows.next()) |row| {
        const right = reopened.byId(row.id).?;
        var direct_edges = reopened.outgoing(right);
        const buffer = try a.alloc(u8, view.min_page_bytes);
        defer a.free(buffer);
        var cursor: ?view.Cursor = null;
        const request: view.Request = .{ .kind = @backingInt(view.Kind.outgoing), .target = row.id, .page_bytes = view.min_page_bytes, .max_items = 5 };
        while (true) {
            const used = try view.read(borrow, request, cursor, buffer, options);
            const page = try view.Decoded.parse(buffer[0..used]);
            for (page.entries(view.EdgeEntry)) |entry| {
                const edge = direct_edges.next().?;
                try t.expectEqual(edge.attribute, entry.attribute);
                try t.expectEqual(edge.member, entry.member);
                try t.expectEqual(edge.target, entry.target);
            }
            if (page.done()) break;
            cursor = page.header.next;
        }
        try t.expectEqual(null, direct_edges.next());
    }

    // Header bytes through the smallest page.
    const want = try joinHeader(try reopened.header());
    defer a.free(want);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(a);
    const buffer = try a.alloc(u8, view.min_page_bytes);
    defer a.free(buffer);
    var cursor: ?view.Cursor = null;
    while (true) {
        const used = try view.read(borrow, .{ .kind = @backingInt(view.Kind.header), .page_bytes = view.min_page_bytes }, cursor, buffer, options);
        const page = try view.Decoded.parse(buffer[0..used]);
        var fragments = page.fragments();
        while (fragments.next()) |fragment| try got.appendSlice(a, fragment.bytes);
        if (page.done()) break;
        cursor = page.header.next;
    }
    try t.expectEqualStrings(want, got.items);
}

fn joinHeader(value: pin.Header) ![]u8 {
    return std.mem.concat(a, u8, &value.spans);
}

/// Inverse scans of an old pin equal the reopened save's scans.
fn expectReopenedHolders(borrow: *const pin.Borrow, reopened: *const pin.Borrow) !void {
    var rows = reopened.rows();
    while (try rows.next()) |row| {
        const expected = try directHolders(reopened, row.id, .{});
        defer a.free(expected);
        var indexed = false;
        const actual = try pageHolders(borrow, incomingRequest(row.id, .auto, view.min_page_bytes, 0, 3), .{ .scratch = a }, &indexed);
        defer a.free(actual);
        try t.expect(!indexed);
        try expectHolders(expected, actual);
    }
}

const Checkpoint = struct { snapshot: *pin.Snapshot, bytes: []u8 };

fn checkpoint(model: *Model, list: *std.ArrayList(Checkpoint)) !void {
    const snapshot = try model.acquire();
    errdefer snapshot.releaseLocked();
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    try expectIndexParity(model, &borrow);
    const bytes = try model.save();
    errdefer a.free(bytes);
    try list.append(a, .{ .snapshot = snapshot, .bytes = bytes });
}

test "scan/index and save/reopen parity for paged rows, edges, holders and header across replacement, append, tombstone and undo/redo" {
    const source = try fixture.source(a);
    defer a.free(source);
    const model = try Model.open(a, source, 41);
    defer model.deinit();
    const base = model.base();
    const o = &model.overlay;
    try o.prepareReferenceIndex(base, std.math.maxInt(u64));
    var points: std.ArrayList(Checkpoint) = .empty;
    defer {
        for (points.items) |item| {
            item.snapshot.releaseLocked();
            a.free(item.bytes);
        }
        points.deinit(a);
    }
    try checkpoint(model, &points); // base rows

    try o.begin();
    try model.replace(3, fixture.replacement);
    try t.expectEqual(@as(u64, 7), try o.reserveIds(base, 1));
    _ = try o.create(base, fixture.appended);
    try o.delete(base, model.rowOf(fixture.deleted));
    _ = try o.commit(base);
    try checkpoint(model, &points); // replacement, append, tombstone

    try o.begin();
    try model.replace(4, fixture.shortened);
    try header.stage(o, base, .{ .timestamp = "2026-11-23T10:00:00", .authors = &.{"A1a"}, .originating_system = "read view test" });
    _ = try o.commit(base);
    try checkpoint(model, &points);

    _ = try o.undo();
    try checkpoint(model, &points); // undo
    _ = try o.redo();
    try checkpoint(model, &points); // redo

    // Every pin still reads its exact revision after the head moved on.
    for (points.items) |item| {
        const reopened = try Model.open(a, item.bytes, 0xbeef);
        defer reopened.deinit();
        const right = try reopened.acquire();
        defer right.releaseLocked();
        var left_borrow = try pin.Borrow.begin(item.snapshot);
        defer left_borrow.end();
        var right_borrow = try pin.Borrow.begin(right);
        defer right_borrow.end();
        try expectTransport(&left_borrow, &right_borrow);
        try expectReopenedHolders(&left_borrow, &right_borrow);
    }
}
