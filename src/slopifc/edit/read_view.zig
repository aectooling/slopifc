//! M6 A1a read-view transport over M4-A revision pins.
//!
//! One page encoder serves every M6 client transport: the native C ABI
//! (`native_edit_view.zig`) and the WASM worker (`wasm/view_exports.zig`).
//! Both call `read` on a `pin.Borrow`, so a page sequence is byte-identical
//! across transports for the same pinned revision and request.
//!
//! Pages are bounded by bytes (at most `max_page_bytes`, the M6 1 MiB
//! transferable page) and optionally by entry count and visited slots. Every
//! page carries its own resumable cursor, bound to the pin stamp and to the
//! request parameters. A row larger than an empty page is split into
//! fragments that fill whole pages, so arbitrarily large rows stream through
//! the same bounded buffer and reassemble exactly.
//!
//! Inverse lookups (`incoming`) run either as the M4-A pinned exact scan or,
//! when the owner can answer for exactly the pinned stamp, from the M2-B
//! reference index. Both produce the same holders in the same saved order
//! and save the same position (the next saved-order slot, plus the edge
//! iterator inside the current holder row), so a sequence may switch mode
//! on any page and still returns each holder exactly once.
//!
//! Cursor contract. A cursor is a value bound to the pin stamp (owner,
//! revision, storage) and to the request's kind, filters and target, never
//! to a handle: any view at the same stamp continues it. Replaying a cursor
//! returns the same items in the same order; when the `incoming` route
//! changes between the reads (the index answered the first, the head has
//! since moved, so `auto` scans), page boundaries and budget stops may
//! differ, but the continuation from every returned cursor stays exact.
//! Page bounds (`page_bytes`, `max_items`, `scan_budget`) and the inverse
//! `mode` may change between pages. Another
//! owner is `WrongOwner`. Another revision of the same owner, another kind,
//! filter or target, and any position the pinned revision cannot produce are
//! `InvalidCursor`. A finished cursor keeps returning an empty final page.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const pin = cold_host.pin;
const RecordCancellation = cold_host.parser_record_store.RecordStore.Cancellation;

pub const wire_version: u32 = 1;
pub const page_magic: u32 = 0x31505653; // "SVP1" little-endian
/// The M6 transferable page bound.
pub const max_page_bytes: u32 = 1 << 20;
/// Header plus one entry and at least 64 payload bytes.
pub const min_page_bytes: u32 = @sizeOf(PageHeader) + @sizeOf(RowEntry) + 64;
pub const default_page_bytes: u32 = 256 * 1024;
pub const none: u32 = std.math.maxInt(u32);
/// Visited slots, holder IDs or edges between cancellation polls.
const poll_slots: u64 = 4096;

/// Test-only work counters.
pub const testing = struct {
    /// Edges the indexed path examined, across every call.
    pub var indexed_edges: std.atomic.Value(usize) = .init(0);
};

pub const Kind = enum(u32) { rows = 1, incoming = 2, outgoing = 3, header = 4 };
pub const Mode = enum(u32) { auto = 0, scan = 1, index = 2 };

pub const request_include_subtypes: u32 = 1;

/// One page request. Zero `max_items` and `scan_budget` mean unbounded.
pub const Request = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Request),
    kind: u32,
    flags: u32 = 0,
    page_bytes: u32 = default_page_bytes,
    max_items: u32 = 0,
    /// rows: row type filter. incoming: holder type filter. `none` = any.
    type_id: u32 = none,
    /// incoming: holder attribute position. `none` = any.
    attribute: u32 = none,
    /// incoming: target ID. outgoing: holder ID.
    target: u64 = 0,
    /// rows/incoming: slots this call may visit.
    scan_budget: u64 = 0,
    /// incoming: `Mode`.
    mode: u32 = 0,
    reserved: u32 = 0,

    pub fn includeSubtypes(self: Request) bool {
        return self.flags & request_include_subtypes != 0;
    }
};

pub const cursor_started: u32 = 1;
pub const cursor_done: u32 = 2;
/// `row_slot` names a row whose emission is pending or partial.
pub const cursor_in_row: u32 = 4;
/// The last inverse page came from the index (informational).
pub const cursor_indexed: u32 = 8;
/// The last inverse page was scanned (informational).
pub const cursor_scan: u32 = 16;
/// The edge fields hold a reference scanner inside the current attribute.
pub const cursor_scanner: u32 = 32;
const cursor_flags: u32 = cursor_started | cursor_done | cursor_in_row | cursor_indexed | cursor_scan | cursor_scanner;

/// Opaque resume state. Start a sequence with a zeroed cursor (or none).
pub const Cursor = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Cursor),
    kind: u32 = 0,
    flags: u32 = 0,
    owner: u64 = 0,
    revision: u64 = 0,
    storage: u64 = 0,
    /// Digest of the request parameters the cursor belongs to.
    query: u64 = 0,
    slot: u32 = 0,
    range: u32 = 0,
    offset: u64 = 0,
    /// Work charged over the whole sequence: slots visited by scans plus
    /// holder rows entered from the index. Never past the position.
    scanned: u64 = 0,
    row_slot: u32 = 0,
    reserved: u32 = 0,
    /// rows/header: bytes of the current row already emitted.
    inner: u64 = 0,
    /// rows: statement length of `row_slot`.
    skip: u64 = 0,
    /// Edge iterator of `row_slot` (outgoing, and incoming inside a row), so
    /// a wide row resumes in O(1) rather than rescanning its references.
    attribute_pos: u32 = 0,
    attribute_done: u32 = 0,
    fragment_start: u32 = 0,
    fragment_len: u32 = 0,
    fragment_pos: u32 = 0,
    attribute: u32 = 0,
    member: u32 = 0,
    reserved_edge: u32 = 0,

    pub fn isStart(self: Cursor) bool {
        return self.flags & cursor_started == 0;
    }
};

pub const page_done: u32 = 1;
/// The call stopped at `scan_budget`; the cursor resumes losslessly.
pub const page_budget: u32 = 2;
/// The holders came from the reference index.
pub const page_indexed: u32 = 4;

pub const PageHeader = extern struct {
    magic: u32 = page_magic,
    version: u32 = wire_version,
    kind: u32,
    flags: u32 = 0,
    count: u32 = 0,
    /// Total page length including this header.
    length: u32 = @sizeOf(PageHeader),
    reserved: u64 = 0,
    /// Slots visited by this call.
    scanned: u64 = 0,
    next: Cursor,
};

pub const fragment_first: u16 = 1;
pub const fragment_last: u16 = 2;

/// rows and header entries, each followed by `fragment_len` bytes padded to 8.
pub const RowEntry = extern struct {
    id: u64,
    slot: u32,
    type_id: u16,
    flags: u16,
    total_len: u32,
    fragment_offset: u32,
    fragment_len: u32,
    reserved: u32 = 0,
};

pub const HolderEntry = extern struct {
    id: u64,
    slot: u32,
    type_id: u16,
    reserved: u16 = 0,
    attribute: u32,
    member: u32,
};

pub const EdgeEntry = extern struct {
    attribute: u32,
    member: u32,
    target: u64,
};

pub const Info = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Info),
    owner: u64,
    revision: u64,
    storage: u64,
    live_count: u64,
    slot_bound: u64,
    base_rows: u64,
    header_bytes: u64,
    utf8_bom: u32,
    schema_len: u32,
    schema: [32]u8,
};

comptime {
    std.debug.assert(@sizeOf(Request) == 56);
    std.debug.assert(@sizeOf(Cursor) == 128);
    std.debug.assert(@sizeOf(PageHeader) == 168);
    std.debug.assert(@sizeOf(RowEntry) == 32);
    std.debug.assert(@sizeOf(HolderEntry) == 24);
    std.debug.assert(@sizeOf(EdgeEntry) == 16);
    std.debug.assert(@sizeOf(Info) == 104);
}

pub fn info(borrow: *const pin.Borrow) !Info {
    const stamp = borrow.stamp();
    const name = borrow.schemaName();
    var result: Info = .{
        .owner = stamp.owner,
        .revision = stamp.revision,
        .storage = stamp.storage,
        .live_count = borrow.count(),
        .slot_bound = borrow.slotBound(),
        .base_rows = if (borrow.snapshot.overlay()) |o| o.base_rows else borrow.snapshot.reader.file.count(),
        .header_bytes = (try borrow.header()).len(),
        .utf8_bom = @intFromBool(borrow.encoding().utf8_bom),
        .schema_len = @intCast(@min(name.len, 32)),
        .schema = @splat(0),
    };
    @memcpy(result.schema[0..result.schema_len], name[0..result.schema_len]);
    return result;
}

/// Answers `incoming` from the owner's reference index. `holders` returns
/// the live holder IDs of `target` at exactly `stamp`, or null when the
/// owner cannot answer for that stamp (head moved, staged edits, no index).
pub const IndexSource = struct {
    context: *anyopaque,
    holders: *const fn (context: *anyopaque, stamp: pin.Stamp, target: u64, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u64,
};

pub const Options = struct {
    /// Index-mode sorting and the returned holder list.
    scratch: std.mem.Allocator,
    cancellation: ?RecordCancellation = null,
    index: ?IndexSource = null,
};

/// Fill `out` with one page. `out.len` must be at least `request.page_bytes`.
/// A null or zeroed cursor starts the sequence. Returns the page length.
/// A failed call leaves the caller's cursor valid for a retry.
pub fn read(borrow: *const pin.Borrow, request: Request, cursor: ?Cursor, out: []u8, options: Options) !usize {
    if (request.abi_version != 1 or request.descriptor_size != @sizeOf(Request) or request.reserved != 0) return error.InvalidArgument;
    const kind = std.enums.fromInt(Kind, request.kind) orelse return error.InvalidArgument;
    if (request.flags & ~request_include_subtypes != 0) return error.InvalidArgument;
    if (request.page_bytes < min_page_bytes or request.page_bytes > max_page_bytes or out.len < request.page_bytes) return error.InvalidArgument;
    const mode = std.enums.fromInt(Mode, request.mode) orelse return error.InvalidArgument;
    if (kind != .incoming and (request.mode != 0 or request.attribute != none)) return error.InvalidArgument;
    if ((kind == .outgoing or kind == .header) and (request.type_id != none or request.scan_budget != 0 or request.flags != 0)) return error.InvalidArgument;
    if (kind == .header and request.target != 0) return error.InvalidArgument;
    if (kind == .rows and request.target != 0) return error.InvalidArgument;
    if (request.type_id != none and request.type_id >= borrow.snapshot.reader.file.typeIdCapacity()) return error.UnknownType;
    try borrow.check();

    const stamp = borrow.stamp();
    const query = digest(request);
    var state: Cursor = cursor orelse .{};
    if (state.isStart()) {
        state = .{ .kind = request.kind, .flags = cursor_started, .owner = stamp.owner, .revision = stamp.revision, .storage = stamp.storage, .query = query };
    } else {
        if (state.abi_version != 1 or state.descriptor_size != @sizeOf(Cursor) or state.reserved != 0 or state.reserved_edge != 0 or state.flags & ~cursor_flags != 0) return error.InvalidCursor;
        if (state.owner != stamp.owner) return error.WrongOwner;
        // Another revision of this owner: the cursor belongs to another view.
        if (state.revision != stamp.revision or state.storage != stamp.storage) return error.InvalidCursor;
        if (state.kind != request.kind or state.query != query) return error.InvalidCursor;
        if (state.flags & cursor_done == 0) try validate(borrow, kind, request, state);
    }
    var page: Page = .{ .out = out[0..request.page_bytes], .header = .{ .kind = request.kind, .next = state } };
    if (state.flags & cursor_done != 0) {
        page.header.flags |= page_done;
    } else switch (kind) {
        .rows => try readRows(borrow, request, &page, options),
        .incoming => try readIncoming(borrow, request, mode, &page, options),
        .outgoing => try readOutgoing(borrow, request, &page),
        .header => try readHeader(borrow, &page),
    }
    if (page.header.flags & page_done != 0) page.header.next.flags |= cursor_done;
    page.header.length = @intCast(page.used);
    @memcpy(out[0..@sizeOf(PageHeader)], std.mem.asBytes(&page.header));
    return page.used;
}

fn digest(request: Request) u64 {
    var hash = std.hash.Wyhash.init(wire_version);
    hash.update(std.mem.asBytes(&request.kind));
    hash.update(std.mem.asBytes(&request.flags));
    hash.update(std.mem.asBytes(&request.type_id));
    hash.update(std.mem.asBytes(&request.attribute));
    hash.update(std.mem.asBytes(&request.target));
    // Every mode pages the same holders in the same saved order from the
    // same position, so the mode may change between pages. (The constant
    // keeps wire-version-1 digests stable.)
    hash.update(std.mem.asBytes(&@as(u32, 0)));
    return hash.final();
}

fn baseRows(borrow: *const pin.Borrow) u32 {
    if (borrow.snapshot.overlay()) |o| return o.base_rows;
    return @intCast(borrow.snapshot.reader.file.count());
}

const IdRange = @typeInfo(@FieldType(@FieldType(cold_host.overlay.EditOverlay, "id_ranges"), "items")).pointer.child;

fn idRanges(borrow: *const pin.Borrow) []const IdRange {
    const o = borrow.snapshot.overlay() orelse return &.{};
    return o.id_ranges.items;
}

fn rangeCount(range: IdRange) u64 {
    return range.last - range.first + 1;
}

/// Saved-order index of the cursor's next unvisited slot. Refuses a
/// position `pin.Rows` cannot reach at this revision.
fn positionKey(borrow: *const pin.Borrow, state: Cursor) error{InvalidCursor}!u64 {
    const base_rows = baseRows(borrow);
    if (state.slot < base_rows) {
        if (state.range != 0 or state.offset != 0) return error.InvalidCursor;
        return state.slot;
    }
    if (state.slot != base_rows) return error.InvalidCursor;
    const ranges = idRanges(borrow);
    if (state.range > ranges.len) return error.InvalidCursor;
    var key: u64 = base_rows;
    for (ranges[0..state.range]) |range| key += rangeCount(range);
    if (state.range == ranges.len) {
        if (state.offset != 0) return error.InvalidCursor;
    } else if (state.offset >= rangeCount(ranges[state.range])) return error.InvalidCursor;
    return key + state.offset;
}

/// Store the `pin.Rows` position of saved-order index `key`.
fn setPosition(borrow: *const pin.Borrow, state: *Cursor, key: u64) void {
    const base_rows = baseRows(borrow);
    if (key < base_rows) {
        state.slot = @intCast(key);
        state.range = 0;
        state.offset = 0;
        return;
    }
    const ranges = idRanges(borrow);
    state.slot = base_rows;
    var rest = key - base_rows;
    for (ranges, 0..) |range, index| {
        if (rest < rangeCount(range)) {
            state.range = @intCast(index);
            state.offset = rest;
            return;
        }
        rest -= rangeCount(range);
    }
    state.range = @intCast(ranges.len);
    state.offset = 0;
}

fn edgesClear(state: Cursor) bool {
    return state.flags & cursor_scanner == 0 and state.attribute_pos == 0 and state.attribute_done == 0 and
        state.fragment_start == 0 and state.fragment_len == 0 and state.fragment_pos == 0 and state.attribute == 0 and state.member == 0;
}

/// Check every position field of a continuing cursor against the pinned
/// revision, so a cursor this revision cannot produce is refused up front.
fn validate(borrow: *const pin.Borrow, kind: Kind, request: Request, state: Cursor) !void {
    const in_row = state.flags & cursor_in_row != 0;
    switch (kind) {
        .rows, .incoming => {
            const key = try positionKey(borrow, state);
            if (state.scanned > key) return error.InvalidCursor;
            if (kind == .incoming and (state.inner != 0 or state.skip != 0)) return error.InvalidCursor;
            if (!in_row) {
                if (state.row_slot != 0 or state.inner != 0 or state.skip != 0 or !edgesClear(state)) return error.InvalidCursor;
                return;
            }
            // The row in progress is the one just before the position.
            const row = borrow.rowAt(state.row_slot) orelse return error.InvalidCursor;
            const row_key = savedKey(borrow, row.slot);
            if (row_key == std.math.maxInt(u64) or row_key + 1 != key) return error.InvalidCursor;
            if (request.type_id != none and !borrow.snapshot.reader.matchesType(row.type_id, @intCast(request.type_id), request.includeSubtypes())) return error.InvalidCursor;
            if (kind == .incoming) {
                _ = try restoreEdges(borrow, row, state);
                return;
            }
            if (!edgesClear(state)) return error.InvalidCursor;
            const record = borrow.record(row);
            if (state.skip == 0 or state.skip > record.len or record[@intCast(state.skip - 1)] != ';' or state.inner >= state.skip) return error.InvalidCursor;
        },
        .outgoing => {
            if (state.slot != 0 or state.range != 0 or state.offset != 0 or state.scanned != 0 or state.inner != 0 or state.skip != 0) return error.InvalidCursor;
            if (!in_row) {
                if (state.row_slot != 0 or !edgesClear(state)) return error.InvalidCursor;
                return;
            }
            const row = borrow.byId(request.target) orelse return error.UnknownEntity;
            if (state.row_slot != row.slot) return error.InvalidCursor;
            _ = try restoreEdges(borrow, row, state);
        },
        .header => {
            if (in_row or state.slot != 0 or state.range != 0 or state.offset != 0 or state.scanned != 0 or state.skip != 0 or state.row_slot != 0 or !edgesClear(state)) return error.InvalidCursor;
            // `readHeader` bounds `inner` by the header length.
        },
    }
}

/// Poll cancellation, then close.
fn poll(borrow: *const pin.Borrow, options: Options) !void {
    if (options.cancellation) |token| try token.check();
    try borrow.check();
}

const Page = struct {
    out: []u8,
    used: usize = @sizeOf(PageHeader),
    header: PageHeader,

    fn room(self: *const Page) usize {
        return self.out.len - self.used;
    }
    fn put(self: *Page, value: anytype) void {
        const bytes = std.mem.asBytes(&value);
        @memcpy(self.out[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        self.header.count += 1;
    }
    fn payload(self: *Page, bytes: []const u8) void {
        @memcpy(self.out[self.used..][0..bytes.len], bytes);
        const padded = std.mem.alignForward(usize, bytes.len, 8);
        @memset(self.out[self.used + bytes.len ..][0 .. padded - bytes.len], 0);
        self.used += padded;
    }
    fn full(self: *const Page, max_items: u32) bool {
        return max_items != 0 and self.header.count >= max_items;
    }
};

fn rowsFrom(borrow: *const pin.Borrow, state: Cursor, type_id: u32, subtypes: bool) pin.Rows {
    var rows = if (type_id == none) borrow.rows() else borrow.rowsOfType(@intCast(type_id), subtypes);
    rows.slot = state.slot;
    rows.range = state.range;
    rows.offset = state.offset;
    rows.scanned = state.scanned;
    return rows;
}

fn saveRows(state: *Cursor, rows: pin.Rows) void {
    state.slot = rows.slot;
    state.range = @intCast(rows.range);
    state.offset = rows.offset;
    state.scanned = rows.scanned;
}

/// The next row within this call's budget, polling cancellation and close
/// every `poll_slots` visited slots. Null with `page_budget` set on a stop.
fn nextRow(rows: *pin.Rows, limit: ?u64, page: *Page, options: Options) !?pin.Row {
    while (true) {
        const chunk = rows.scanned +| poll_slots;
        const bound = if (limit) |value| @min(value, chunk) else chunk;
        if (rows.nextWithin(bound)) |row| {
            return row;
        } else |err| switch (err) {
            error.ScanBudget => {
                if (limit != null and rows.scanned >= limit.?) {
                    page.header.flags |= page_budget;
                    return null;
                }
                try poll(rows.borrow, options);
            },
            error.ClosedModel => return error.ClosedModel,
        }
    }
}

fn readRows(borrow: *const pin.Borrow, request: Request, page: *Page, options: Options) !void {
    const state = &page.header.next;
    var rows = rowsFrom(borrow, state.*, request.type_id, request.includeSubtypes());
    const start = rows.scanned;
    const limit: ?u64 = if (request.scan_budget == 0) null else start +| request.scan_budget;
    defer page.header.scanned = rows.scanned - start;
    while (!page.full(request.max_items)) {
        const row = if (state.flags & cursor_in_row != 0)
            borrow.rowAt(state.row_slot) orelse return error.InvalidCursor
        else
            try nextRow(&rows, limit, page, options) orelse break;
        if (state.flags & cursor_in_row == 0) {
            saveRows(state, rows);
            state.flags |= cursor_in_row;
            state.row_slot = row.slot;
            state.inner = 0;
            const length = (try borrow.statement(row)).len;
            if (length > std.math.maxInt(u32)) return error.ValueTooLarge;
            state.skip = length;
        }
        // The cached length spares a rescan of a fragmented row per page.
        const record = borrow.record(row);
        if (state.skip == 0 or state.skip > record.len or record[@intCast(state.skip - 1)] != ';') return error.InvalidCursor;
        const bytes = record[0..@intCast(state.skip)];
        if (state.inner > bytes.len) return error.InvalidCursor;
        const offset: usize = @intCast(state.inner);
        const rest = bytes.len - offset;
        const need = @sizeOf(RowEntry) + std.mem.alignForward(usize, rest, 8);
        // Fragment only a row that cannot fit on an empty page.
        if (need > page.room() and page.header.count != 0) break;
        const capacity = (page.room() - @sizeOf(RowEntry)) & ~@as(usize, 7);
        const take = @min(rest, capacity);
        page.put(RowEntry{
            .id = row.id,
            .slot = row.slot,
            .type_id = row.type_id,
            .flags = (if (offset == 0) fragment_first else 0) | (if (take == rest) fragment_last else 0),
            .total_len = @intCast(bytes.len),
            .fragment_offset = @intCast(offset),
            .fragment_len = @intCast(take),
        });
        page.payload(bytes[offset..][0..take]);
        if (take < rest) {
            state.inner += take;
            return;
        }
        state.flags &= ~cursor_in_row;
        state.inner = 0;
        state.skip = 0;
        state.row_slot = 0;
    }
    saveRows(state, rows);
    if (state.flags & cursor_in_row == 0 and page.header.flags & page_budget == 0 and exhausted(rows)) page.header.flags |= page_done;
}

/// True when no slot remains. Visits nothing: a zero-slot budget stops
/// before the first unvisited slot.
fn exhausted(rows: pin.Rows) bool {
    var probe = rows;
    const next = probe.nextWithin(probe.scanned) catch return false;
    return next == null;
}

fn readHeader(borrow: *const pin.Borrow, page: *Page) !void {
    const state = &page.header.next;
    const parts = try borrow.header();
    const total = parts.len();
    if (total > std.math.maxInt(u32)) return error.ValueTooLarge;
    if (state.inner > total) return error.InvalidCursor;
    const offset: usize = @intCast(state.inner);
    const capacity = (page.room() - @sizeOf(RowEntry)) & ~@as(usize, 7);
    const take = @min(total - offset, capacity);
    page.put(RowEntry{
        .id = 0,
        .slot = none,
        .type_id = 0,
        .flags = (if (offset == 0) fragment_first else 0) | (if (offset + take == total) fragment_last else 0),
        .total_len = @intCast(total),
        .fragment_offset = @intCast(offset),
        .fragment_len = @intCast(take),
    });
    // Copy the requested window out of the three header spans.
    var written: usize = 0;
    var position: usize = 0;
    for (parts.spans) |span| {
        const lo = @max(position, offset);
        const hi = @min(position + span.len, offset + take);
        if (lo < hi) {
            @memcpy(page.out[page.used + written ..][0 .. hi - lo], span[lo - position .. hi - position]);
            written += hi - lo;
        }
        position += span.len;
    }
    const padded = std.mem.alignForward(usize, take, 8);
    @memset(page.out[page.used + take ..][0 .. padded - take], 0);
    page.used += padded;
    state.inner += take;
    if (state.inner == total) page.header.flags |= page_done;
}

fn saveEdges(state: *Cursor, record: []const u8, edges: pin.Outgoing) void {
    state.attribute_pos = @intCast(edges.attributes.pos);
    state.attribute_done = @intFromBool(edges.attributes.done);
    state.attribute = edges.attribute;
    state.member = edges.member;
    if (edges.scanner) |scanner| {
        state.flags |= cursor_scanner;
        state.fragment_start = @intCast(@intFromPtr(scanner.text.ptr) - @intFromPtr(record.ptr));
        state.fragment_len = @intCast(scanner.text.len);
        state.fragment_pos = @intCast(scanner.pos);
    } else {
        state.flags &= ~cursor_scanner;
        state.fragment_start = 0;
        state.fragment_len = 0;
        state.fragment_pos = 0;
    }
}

fn clearEdges(state: *Cursor) void {
    state.flags &= ~cursor_scanner;
    state.attribute_pos = 0;
    state.attribute_done = 0;
    state.fragment_start = 0;
    state.fragment_len = 0;
    state.fragment_pos = 0;
    state.attribute = 0;
    state.member = 0;
}

/// Rebuild a row's edge iterator at the saved position, bounds-checked.
fn restoreEdges(borrow: *const pin.Borrow, row: pin.Row, state: Cursor) !pin.Outgoing {
    const record = borrow.record(row);
    var edges = borrow.outgoing(row);
    if (state.attribute_pos > record.len or state.attribute_done > 1) return error.InvalidCursor;
    edges.attributes.pos = state.attribute_pos;
    edges.attributes.done = state.attribute_done == 1;
    edges.attribute = state.attribute;
    edges.member = state.member;
    edges.scanner = null;
    if (state.flags & cursor_scanner != 0) {
        // The scanner walks the attribute the iterator returned last.
        const end = @as(u64, state.fragment_start) + state.fragment_len;
        if (end > state.attribute_pos or state.fragment_pos > state.fragment_len or state.attribute == 0) return error.InvalidCursor;
        var scanner = cold_host.ref_scan.Scanner.initFragment(record[state.fragment_start..@intCast(end)]);
        scanner.pos = state.fragment_pos;
        edges.scanner = scanner;
    } else if (state.fragment_start != 0 or state.fragment_len != 0 or state.fragment_pos != 0) return error.InvalidCursor;
    return edges;
}

fn readOutgoing(borrow: *const pin.Borrow, request: Request, page: *Page) !void {
    const state = &page.header.next;
    const row = borrow.byId(request.target) orelse return error.UnknownEntity;
    const record = borrow.record(row);
    if (record.len > std.math.maxInt(u32)) return error.ValueTooLarge;
    var edges = if (state.flags & cursor_in_row != 0) try restoreEdges(borrow, row, state.*) else borrow.outgoing(row);
    var emitted: u64 = 0;
    while (!page.full(request.max_items) and page.room() >= @sizeOf(EdgeEntry)) {
        const edge = edges.next() orelse {
            page.header.flags |= page_done;
            break;
        };
        page.put(EdgeEntry{ .attribute = edge.attribute, .member = edge.member, .target = edge.target });
        emitted += 1;
        if (emitted & 4095 == 0) try borrow.check();
    }
    if (page.header.flags & page_done == 0) {
        var probe = edges;
        if (probe.next() == null) page.header.flags |= page_done;
    }
    state.flags |= cursor_in_row;
    state.row_slot = row.slot;
    saveEdges(state, record, edges);
}

fn roleOf(request: Request) pin.Role {
    return .{
        .type_id = if (request.type_id == none) null else @intCast(request.type_id),
        .include_subtypes = request.includeSubtypes(),
        .attribute = if (request.attribute == none) null else request.attribute,
    };
}

fn putHolder(page: *Page, holder: pin.Holder) void {
    page.put(HolderEntry{
        .id = holder.row.id,
        .slot = holder.row.slot,
        .type_id = holder.row.type_id,
        .attribute = holder.attribute,
        .member = holder.member,
    });
}

fn readIncoming(borrow: *const pin.Borrow, request: Request, mode: Mode, page: *Page, options: Options) !void {
    const state = &page.header.next;
    if (mode != .scan) {
        if (try readIndexed(borrow, request, mode, page, options)) return;
        if (mode == .index) return error.IndexUnavailable;
    }
    // Scan on from the saved position, whichever path saved it.
    state.flags = (state.flags | cursor_scan) & ~cursor_indexed;
    var scan = borrow.incoming(request.target, roleOf(request), null);
    scan.rows = rowsFrom(borrow, state.*, request.type_id, request.includeSubtypes());
    const start = scan.rows.scanned;
    const limit: ?u64 = if (request.scan_budget == 0) null else start +| request.scan_budget;
    defer page.header.scanned = scan.rows.scanned - start;
    if (state.flags & cursor_in_row != 0) {
        // Resume inside the row at the saved edge position.
        const row = borrow.rowAt(state.row_slot) orelse return error.InvalidCursor;
        scan.current = row;
        scan.edges = try restoreEdges(borrow, row, state.*);
    }
    while (!page.full(request.max_items) and page.room() >= @sizeOf(HolderEntry)) {
        const chunk = scan.rows.scanned +| poll_slots;
        scan.limit = if (limit) |value| @min(value, chunk) else chunk;
        const holder = scan.next() catch |err| switch (err) {
            error.ScanBudget => {
                if (limit != null and scan.rows.scanned >= limit.?) {
                    page.header.flags |= page_budget;
                    break;
                }
                try poll(borrow, options);
                continue;
            },
            error.ClosedModel => return error.ClosedModel,
        } orelse {
            page.header.flags |= page_done;
            break;
        };
        putHolder(page, holder);
    }
    // Resume inside the current row, or at the first unvisited slot.
    saveRows(state, scan.rows);
    if (scan.current) |row| {
        state.flags |= cursor_in_row;
        state.row_slot = row.slot;
        saveEdges(state, borrow.record(row), scan.edges);
    } else {
        state.flags &= ~cursor_in_row;
        state.row_slot = 0;
        clearEdges(state);
    }
}

/// Saved-order key: base slots first, then appends in ID-range order.
fn savedKey(borrow: *const pin.Borrow, slot: u32) u64 {
    const o = borrow.snapshot.overlay() orelse return slot;
    if (slot < o.base_rows) return slot;
    var before: u64 = o.base_rows;
    for (o.id_ranges.items) |range| {
        const count = range.last - range.first + 1;
        if (slot >= range.slot_base and slot - range.slot_base < count) return before + (slot - range.slot_base);
        before += count;
    }
    return std.math.maxInt(u64);
}

/// Holders from the M2-B index, continuing from the saved position. Each
/// page fetches the holder IDs, keeps those at or after the position and
/// sorts only those, then walks edges from the saved edge iterator, so a
/// page costs O(H + R log R + page) for H holders and R still ahead of the
/// position, not a rewalk of every edge already emitted. `scan_budget`
/// bounds the holder rows entered; cancellation and close are polled every
/// `poll_slots` holder IDs and edges. False when the index cannot answer
/// (auto mode then scans on from the same position).
fn readIndexed(borrow: *const pin.Borrow, request: Request, mode: Mode, page: *Page, options: Options) !bool {
    const source = options.index orelse return false;
    const state = &page.header.next;
    const ids = (source.holders(source.context, borrow.stamp(), request.target, options.scratch) catch |err| switch (err) {
        // A cache that cannot be grown falls back to the exact scan.
        error.OutOfMemory => return if (mode == .index) error.OutOfMemory else false,
    }) orelse return false;
    defer options.scratch.free(ids);
    const from = try positionKey(borrow, state.*);
    const Keyed = struct { key: u64, row: pin.Row };
    var ahead: std.ArrayList(Keyed) = .empty;
    defer ahead.deinit(options.scratch);
    const role = roleOf(request);
    for (ids, 1..) |id, visited| {
        if (visited % poll_slots == 0) try poll(borrow, options);
        const row = borrow.byId(id) orelse continue;
        const key = savedKey(borrow, row.slot);
        // A slot outside every range has no saved position (cannot happen
        // while the ranges cover every live append); never page it.
        if (key == std.math.maxInt(u64) or key < from) continue;
        if (role.type_id) |type_id| if (!borrow.snapshot.reader.matchesType(row.type_id, type_id, role.include_subtypes)) continue;
        ahead.append(options.scratch, .{ .key = key, .row = row }) catch |err| switch (err) {
            error.OutOfMemory => return if (mode == .index) error.OutOfMemory else false,
        };
    }
    wasm_sort.sortUnstable(Keyed, ahead.items, {}, struct {
        fn less(_: void, l: Keyed, r: Keyed) bool {
            return l.key < r.key;
        }
    }.less);

    state.flags = (state.flags | cursor_indexed) & ~cursor_scan;
    page.header.flags |= page_indexed;
    const start = state.scanned;
    const limit: ?u64 = if (request.scan_budget == 0) null else start +| request.scan_budget;
    defer page.header.scanned = state.scanned - start;
    var current: ?pin.Row = null;
    var edges: pin.Outgoing = undefined;
    if (state.flags & cursor_in_row != 0) {
        const row = borrow.rowAt(state.row_slot) orelse return error.InvalidCursor;
        current = row;
        edges = try restoreEdges(borrow, row, state.*);
    }
    var next: usize = 0;
    var examined: u64 = 0;
    defer if (@import("builtin").is_test) {
        _ = testing.indexed_edges.fetchAdd(@intCast(examined), .monotonic);
    };
    walk: while (true) {
        if (current == null) {
            if (next == ahead.items.len) {
                page.header.flags |= page_done;
                break;
            }
            if (limit) |bound| if (state.scanned >= bound) {
                page.header.flags |= page_budget;
                break;
            };
            if (page.full(request.max_items) or page.room() < @sizeOf(HolderEntry)) break;
            const item = ahead.items[next];
            next += 1;
            current = item.row;
            edges = borrow.outgoing(item.row);
            state.scanned += 1;
            setPosition(borrow, state, item.key + 1);
        }
        while (true) {
            if (page.full(request.max_items) or page.room() < @sizeOf(HolderEntry)) break :walk;
            const edge = edges.next() orelse {
                current = null;
                break;
            };
            examined += 1;
            if (examined % poll_slots == 0) try poll(borrow, options);
            if (edge.target != request.target) continue;
            if (role.attribute) |wanted| if (edge.attribute != wanted) continue;
            putHolder(page, .{ .row = current.?, .attribute = edge.attribute, .member = edge.member });
        }
    }
    if (current) |row| {
        state.flags |= cursor_in_row;
        state.row_slot = row.slot;
        saveEdges(state, borrow.record(row), edges);
    } else {
        state.flags &= ~cursor_in_row;
        state.row_slot = 0;
        clearEdges(state);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Decoding, shared by native tests and documented for hosts.

pub const Decoded = struct {
    header: PageHeader,
    body: []const u8,

    pub fn parse(bytes: []const u8) !Decoded {
        if (bytes.len < @sizeOf(PageHeader)) return error.InvalidPage;
        var header: PageHeader = undefined;
        @memcpy(std.mem.asBytes(&header), bytes[0..@sizeOf(PageHeader)]);
        if (header.magic != page_magic or header.version != wire_version or header.length != bytes.len) return error.InvalidPage;
        return .{ .header = header, .body = bytes[@sizeOf(PageHeader)..] };
    }
    pub fn done(self: Decoded) bool {
        return self.header.flags & page_done != 0;
    }

    pub const Fragment = struct { entry: RowEntry, bytes: []const u8 };
    pub const Fragments = struct {
        body: []const u8,
        offset: usize = 0,
        pub fn next(self: *Fragments) ?Fragment {
            if (self.offset >= self.body.len) return null;
            var entry: RowEntry = undefined;
            @memcpy(std.mem.asBytes(&entry), self.body[self.offset..][0..@sizeOf(RowEntry)]);
            self.offset += @sizeOf(RowEntry);
            const bytes = self.body[self.offset..][0..entry.fragment_len];
            self.offset += std.mem.alignForward(usize, entry.fragment_len, 8);
            return .{ .entry = entry, .bytes = bytes };
        }
    };
    pub fn fragments(self: Decoded) Fragments {
        return .{ .body = self.body };
    }
    pub fn entries(self: Decoded, comptime T: type) []align(1) const T {
        return std.mem.bytesAsSlice(T, self.body[0 .. self.header.count * @sizeOf(T)]);
    }
};
