//! Compare v1 result store, page shapes and cursors (C1a).
//!
//! A result owns every byte it returns: summaries, detail entries and product
//! summaries are copied into the result arena, so returned pages survive the
//! endpoints. Value chunks beyond the preview re-read the pinned views and
//! fail with `EndpointExpired` once either is closed.
//!
//! Wire v1 is UTF-8 JSON with a fixed key order (`docs/plans/ifc-write-edit-m7/compare-v1.md`).
//! Express IDs, revisions and stamps are decimal strings. Page cursors are
//! opaque 128-hex-digit strings that bind the result, contract version,
//! endpoint stamps, page kind, filters and ordering.
const std = @import("std");
const polling = @import("control.zig");
const Control = polling.Control;
const types = @import("types.zig");
const descent = @import("descent.zig");
const groups_mod = @import("groups.zig");
const lazy = @import("../../parser/lazy_value.zig");
const step_string = @import("../../parser/step_string.zig");
const pin = @import("../pin.zig");

pub const Locator = struct {
    id: u64,
    type_name: []const u8,
    /// The raw key text; `guid_valid` says whether it is a valid GlobalId.
    guid: []const u8 = "",
    guid_valid: bool = false,
    /// Set in an entry's `locators` list: the side the row belongs to.
    side: ?types.Side = null,
    /// A readable name (membership targets), empty when none.
    name: []const u8 = "",
};

pub const Value = struct {
    kind: lazy.Kind,
    /// Wrapper type of a typed value, upper case.
    wrapper: []const u8 = "",
    /// Preview of the canonical-source STEP text.
    step: []const u8,
    /// Decoded scalar for strings, enumerators and numbers (empty otherwise).
    scalar: []const u8 = "",
    length: u64,
    truncated: bool,
    /// Unit qualification (`LENGTHUNIT` scale), when the value is dimensional.
    unit: []const u8 = "",
};

pub const FieldInfo = struct {
    key: []const u8,
    kind: []const u8,
    set: []const u8,
    path: []const []const u8,
    editable: bool,
    source_from: []const u8 = "",
    source_to: []const u8 = "",
};

pub const AttributeInfo = struct { index: u16, name: []const u8 };

pub const Entry = struct {
    section: types.Section,
    kind: types.Kind,
    method: types.Method,
    /// Ordering key: canonical GUID or owner path.
    key: []const u8,
    from: ?Locator = null,
    to: ?Locator = null,
    attribute: ?AttributeInfo = null,
    field: ?FieldInfo = null,
    role: []const u8 = "",
    path: []const descent.Step = &.{},
    routes: []const []const u8 = &.{},
    before: ?Value = null,
    after: ?Value = null,
    reason: ?types.Reason = null,
    detail: []const u8 = "",
    locators: []const Locator = &.{},
    count: u64 = 0,
    /// Report product keys (indices into `products` after finalize).
    products: []const u32 = &.{},
    subkey: u32 = 0,
    /// Side-local rows and attribute that hold Before/After, for `valueChunk`.
    source: ?ValueSource = null,
};

/// A compact added/removed root (56 bytes instead of a full entry), so a
/// pair of disjoint files keeps its identity rows within the report budget.
pub const Identity = struct {
    guid: [22]u8,
    kind: types.Kind,
    id: u64,
    type_name: []const u8,
    product: u32 = no_product,
};
pub const no_product: u32 = std.math.maxInt(u32);
/// Tagged entry reference before finalize: identity rows set this bit.
pub const identity_tag: u32 = 1 << 31;

pub const ValueSource = struct { from: u64 = 0, to: u64 = 0, attribute: u16 };

/// Copy up to `out.len` (at most 64 KiB) bytes of a value's verbatim STEP
/// text, starting at `offset`, from a pinned endpoint. Returns the bytes
/// written; `EndpointExpired` once the endpoint is closed.
pub fn valueChunk(borrow: *const pin.Borrow, id: u64, attribute: u16, offset: u64, out: []u8) !usize {
    if (out.len > types.max_chunk_bytes) return error.InvalidArgument;
    borrow.check() catch return error.EndpointExpired;
    const row = borrow.byId(id) orelse return error.UnknownEntity;
    const raw = borrow.attribute(row, attribute) orelse return error.MissingAttribute;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (offset > text.len) return error.InvalidArgument;
    const n = @min(out.len, text.len - @as(usize, @intCast(offset)));
    @memcpy(out[0..n], text[@intCast(offset)..][0..n]);
    return n;
}

pub const Product = struct {
    key: u32 = 0,
    method: types.Method,
    status: types.ProductStatus = .changed,
    /// Ordering key (canonical GUID or owner path).
    order: []const u8,
    from: ?Locator = null,
    to: ?Locator = null,
    counts: [types.Category.count]u32 = @splat(0),
    reasons: types.Reasons = .empty,
    partial: bool = false,
    type_changed: bool = false,
    entries: std.ArrayList(u32) = .empty,
    /// Distinct detail changes already counted, by (category, subject).
    counted: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn kept(self: *const Product) bool {
        if (self.status != .changed or self.type_changed or self.reasons.count() != 0) return true;
        for (self.counts) |count| if (count != 0) return true;
        return false;
    }
};

pub const Coverage = struct {
    state: types.CoverageState = .complete,
    reason: []const u8 = "",
    unresolved: u64 = 0,
};

pub const EndpointInfo = struct {
    name: []const u8,
    source_digest: [32]u8,
    owner: u64,
    revision: u64,
    storage: u64,
    schema: []const u8,
    utf8_bom: bool,
    live_rows: u64,
};

pub const UnitStatus = struct {
    unit_type: []const u8,
    reason: []const u8,
    from: []const u8,
    to: []const u8,
};

pub const Execution = struct {
    fast_path: bool = false,
    fast_path_eligible: bool = false,
    fast_path_fallback: []const u8 = "",
    hashed_base_rows: u64 = 0,
    hashed_edited_rows: u64 = 0,
    walk_passes: u32 = 0,
    walk_marked: u64 = 0,
    /// Rows the first walk pass listed for later passes (ascending IDs).
    walk_forward_rows: u64 = 0,
    affected_roots: u64 = 0,
    nodes_hashed: u64 = 0,
    memo_hits: u64 = 0,
    memo_entries: u64 = 0,
    memo_refused: u64 = 0,
    descent_visits: u64 = 0,
    verified_coordinates: u64 = 0,
    changed_coordinates: u64 = 0,
    tolerance_payload_bytes: u64 = 0,
    tolerance_exhausted: bool = false,
    unverified_scopes: u64 = 0,
    work: u64 = 0,
    scratch_bytes: u64 = 0,
    routing_edges: u64 = 0,
    placement_visits: u64 = 0,
    issues_dropped: u64 = 0,
    phase_ns: struct { roots: u64 = 0, join: u64 = 0, prepare: u64 = 0, pairs: u64 = 0, products: u64 = 0, finalize: u64 = 0 } = .{},
};

pub const Status = enum(u8) { complete, partial, schema_mismatch, head };
pub const unknown_count = std.math.maxInt(u64);

pub const Result = struct {
    arena_state: std.heap.ArenaAllocator,
    id: u64,
    mode: types.Mode,
    group_mode: types.GroupMode = .none,
    categories: types.Categories,
    status: Status = .complete,
    endpoints: [2]EndpointInfo,
    tolerance: f64 = 0,
    tolerance_source: []const u8 = "exact_unknown",
    frame: []const u8 = "compatible",
    unit_status: std.ArrayList(UnitStatus) = .empty,
    coverage: [types.Category.count]Coverage = @splat(.{}),
    /// Full entries and compact identity rows; `order` lists both, sorted.
    entries: std.ArrayList(Entry) = .empty,
    identity: std.ArrayList(Identity) = .empty,
    order: []u32 = &.{},
    materialized: ?[]Entry = null,
    products: std.ArrayList(Product) = .empty,
    groups: []groups_mod.Group = &.{},
    counts: struct {
        roots: [2]u64 = .{ 0, 0 },
        paired: u64 = 0,
        owner_path_pairs: u64 = 0,
        added: u64 = 0,
        removed: u64 = 0,
        type_changed: u64 = 0,
        duplicate_groups: u64 = 0,
        invalid: [2]u64 = .{ 0, 0 },
        unmatched: [2]u64 = .{ 0, 0 },
    } = .{},
    issue_cap: u32,
    issues: u32 = 0,
    preview_bytes: u32,
    page_rows: u32,
    execution: Execution = .{},

    pub fn arena(self: *Result) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// Lists that grow with the comparison live outside the arena, so
    /// growth frees the previous buffer.
    pub fn backing(self: *Result) std.mem.Allocator {
        return self.arena_state.child_allocator;
    }

    pub fn destroy(self: *Result) void {
        const b = self.arena_state.child_allocator;
        self.entries.deinit(b);
        self.identity.deinit(b);
        self.products.deinit(b);
        b.free(self.order);
        self.arena_state.deinit();
        b.destroy(self);
    }

    pub fn addIdentity(self: *Result, row: Identity) !u32 {
        const index: u32 = @intCast(self.identity.items.len);
        try self.identity.append(self.backing(), row);
        return index | identity_tag;
    }

    pub fn entryCount(self: *const Result) usize {
        return self.order.len;
    }

    /// Every entry in page order, materialised once into the result arena
    /// (tests, exports). Pages never need it.
    pub fn allEntries(self: *const Result) []const Entry {
        const mutable: *Result = @constCast(self);
        if (mutable.materialized) |list| return list;
        const list = mutable.arena().alloc(Entry, self.order.len) catch @panic("compare: out of memory materialising entries");
        for (list, 0..) |*e, i| e.* = self.entryAt(i);
        mutable.materialized = list;
        return list;
    }

    /// The entry at a page position (identity rows are materialised).
    pub fn entryAt(self: *const Result, position: usize) Entry {
        return self.entryOf(self.order[position]);
    }

    fn entryOf(self: *const Result, tag: u32) Entry {
        if (tag & identity_tag == 0) return self.entries.items[tag];
        const row = &self.identity.items[tag & ~identity_tag];
        const locator: Locator = .{ .id = row.id, .type_name = row.type_name, .guid = &row.guid, .guid_valid = true };
        return .{
            .section = .entity,
            .kind = row.kind,
            .method = .unpaired,
            .key = &row.guid,
            .from = if (row.kind == .removed) locator else null,
            .to = if (row.kind == .added) locator else null,
            .products = if (row.product == no_product) &.{} else @as(*const [1]u32, &row.product),
        };
    }

    /// Store one entry. Unresolved entries beyond the issue cap are counted.
    pub fn add(self: *Result, entry: Entry) !?u32 {
        if (entry.section == .unresolved) {
            if (self.issues >= self.issue_cap) {
                self.execution.issues_dropped += 1;
                return null;
            }
            self.issues += 1;
        }
        const index: u32 = @intCast(self.entries.items.len);
        try self.entries.append(self.backing(), entry);
        return index;
    }

    pub fn value(self: *Result, raw: []const u8, unit: []const u8, control: Control) !Value {
        const a = self.arena();
        const scanned = lazy.scan(raw);
        const step = if (scanned) |v| v.text else std.mem.trim(u8, raw, " \t\r\n");
        const n = @min(step.len, self.preview_bytes);
        var out: Value = .{
            .kind = if (scanned) |v| v.kind else .omitted,
            .step = try copyPreview(a, step[0..n], false, control),
            .length = step.len,
            .truncated = n < step.len,
            .unit = try copyPreview(a, unit, false, control),
        };
        var inner = scanned;
        if (scanned) |v| if (v.kind == .typed) {
            out.wrapper = try copyPreview(a, v.payload, true, control);
            inner = v.child(0);
        };
        if (inner) |v| switch (v.kind) {
            .string => {
                const buffer = try a.alloc(u8, @min(v.payload.len, self.preview_bytes));
                out.scalar = try decodePreview(v.payload[0..buffer.len], buffer, control);
            },
            .enum_ => out.scalar = try copyPreview(a, v.payload, false, control),
            .integer, .real => out.scalar = try copyPreview(a, v.text, false, control),
            else => {},
        };
        return out;
    }

    pub fn textValue(self: *Result, raw: []const u8, control: Control) !Value {
        const n = @min(raw.len, self.preview_bytes);
        const preview = try copyPreview(self.arena(), raw[0..n], false, control);
        return .{ .kind = .string, .step = preview, .scalar = preview, .length = raw.len, .truncated = n < raw.len };
    }

    /// Attribute one change to a product, once per (category, subject).
    pub fn attribute(self: *Result, product: u32, category: types.Category, subject: u64, entry: ?u32) !void {
        const p = &self.products.items[product];
        const key = (@as(u64, @backingInt(category)) << 56) ^ subject;
        const seen = try p.counted.getOrPut(self.arena(), key);
        if (!seen.found_existing) p.counts[@backingInt(category)] += 1;
        if (entry) |e| try p.entries.append(self.arena(), e);
    }

    pub fn markUnresolved(self: *Result, product: u32, reason: types.Reason, category: ?types.Category, entry: ?u32) !void {
        const p = &self.products.items[product];
        p.reasons.insert(reason);
        p.partial = true;
        if (category) |c| {
            self.coverage[@backingInt(c)].unresolved += 1;
            if (self.coverage[@backingInt(c)].state == .complete) self.coverage[@backingInt(c)].state = .partial;
        }
        if (entry) |e| try p.entries.append(self.arena(), e);
    }

    // -----------------------------------------------------------------------
    // Finalize: order entries and products, assign report keys.

    pub fn finalize(self: *Result, control: Control) !void {
        const a = self.arena();
        const b = self.backing();
        // Products: drop unchanged pairs, then order by key and locators.
        var kept: std.ArrayList(u32) = .empty;
        defer kept.deinit(b);
        for (self.products.items, 0..) |*p, i| {
            try control.rows(.finalization, i);
            if (!p.kept()) continue;
            if (p.status == .changed and !p.type_changed and p.reasons.count() != 0 and std.mem.allEqual(u32, &p.counts, 0)) p.status = .unresolved;
            try kept.append(b, @intCast(i));
        }
        const Ctx = struct {
            products: []const Product,
            fn less(ctx: @This(), x: u32, y: u32) bool {
                return productLess(&ctx.products[x], &ctx.products[y]);
            }
        };
        try control.sort(b, .finalization, u32, kept.items, Ctx{ .products = self.products.items }, Ctx.less);
        const remap = try b.alloc(u32, self.products.items.len);
        defer b.free(remap);
        for (remap, 0..) |*slot, i| {
            try control.rows(.finalization, i);
            slot.* = std.math.maxInt(u32);
        }
        var ordered: std.ArrayList(Product) = .empty;
        errdefer ordered.deinit(b);
        try ordered.ensureTotalCapacity(b, kept.items.len);
        for (kept.items, 0..) |old, new| {
            try control.rows(.finalization, new);
            remap[old] = @intCast(new);
            var p = self.products.items[old];
            p.key = @intCast(new);
            ordered.appendAssumeCapacity(p);
        }
        self.products.deinit(b);
        self.products = ordered;
        ordered = .empty;
        for (self.entries.items, 0..) |*e, i| {
            try control.rows(.finalization, i);
            var refs: std.ArrayList(u32) = .empty;
            for (e.products, 0..) |p, j| {
                try control.rows(.finalization, j);
                if (remap[p] != std.math.maxInt(u32)) try refs.append(a, remap[p]);
            }
            try control.sort(b, .finalization, u32, refs.items, {}, std.sort.asc(u32));
            e.products = refs.items;
        }
        for (self.identity.items, 0..) |*row, i| {
            try control.rows(.finalization, i);
            if (row.product != no_product) row.product = remap[row.product];
        }
        // One order over full entries and identity rows.
        const total = self.entries.items.len + self.identity.items.len;
        const order = try b.alloc(u32, total);
        errdefer b.free(order);
        for (0..self.entries.items.len) |i| {
            try control.rows(.finalization, i);
            order[i] = @intCast(i);
        }
        for (0..self.identity.items.len) |i| {
            try control.rows(.finalization, i);
            order[self.entries.items.len + i] = @as(u32, @intCast(i)) | identity_tag;
        }
        const ECtx = struct {
            result: *const Result,
            fn less(ctx: @This(), x: u32, y: u32) bool {
                const ex = ctx.result.entryOf(x);
                const ey = ctx.result.entryOf(y);
                return entryLess(&ex, &ey);
            }
        };
        try control.sort(b, .finalization, u32, order, ECtx{ .result = self }, ECtx.less);
        const full_position = try b.alloc(u32, self.entries.items.len);
        defer b.free(full_position);
        const identity_position = try b.alloc(u32, self.identity.items.len);
        defer b.free(identity_position);
        for (order, 0..) |tag, position| {
            try control.rows(.finalization, position);
            if (tag & identity_tag != 0) identity_position[tag & ~identity_tag] = @intCast(position) else full_position[tag] = @intCast(position);
        }
        for (self.products.items, 0..) |*p, i| {
            try control.rows(.finalization, i);
            var refs: std.ArrayList(u32) = .empty;
            for (p.entries.items, 0..) |tag, j| {
                try control.rows(.finalization, j);
                try refs.append(a, if (tag & identity_tag != 0) identity_position[tag & ~identity_tag] else full_position[tag]);
            }
            try control.sort(b, .finalization, u32, refs.items, {}, std.sort.asc(u32));
            // A product reached through several paths lists each entry once.
            var n: usize = 0;
            for (refs.items, 0..) |r, j| {
                try control.rows(.finalization, j);
                if (j != 0 and refs.items[j - 1] == r) continue;
                refs.items[n] = r;
                n += 1;
            }
            refs.shrinkRetainingCapacity(n);
            p.entries = refs;
        }
        self.order = order;
        for (self.coverage) |c| if (c.state == .partial) {
            self.status = .partial;
        };
        if (self.issues >= self.issue_cap and self.execution.issues_dropped != 0) self.status = .partial;
    }

    // -----------------------------------------------------------------------
    // Pages

    pub const PageKind = enum(u8) { entries = 1, products = 2, groups = 3 };

    pub const Filter = struct {
        section: ?types.Section = null,
        kind: ?types.Kind = null,
        product: ?u32 = null,
        /// Side-local product key: side and Express ID.
        side: ?types.Side = null,
        id: u64 = 0,
        status: ?types.ProductStatus = null,
        category: ?types.Category = null,
    };

    pub const Cursor = extern struct {
        magic: u32 = 0x31504343, // "CCP1"
        version: u32 = types.contract_version,
        result: u64,
        stamps: u64,
        filters: u64,
        kind: u32,
        reserved: u32 = 0,
        position: u64,
        total: u64,
        check: u64 = 0,
    };

    fn stampDigest(self: *const Result) u64 {
        var h = std.hash.Wyhash.init(types.contract_version);
        for (self.endpoints) |e| {
            h.update(std.mem.asBytes(&e.owner));
            h.update(std.mem.asBytes(&e.revision));
            h.update(std.mem.asBytes(&e.storage));
        }
        return h.final();
    }

    fn filterDigest(kind: PageKind, filter: Filter, rows: u32) u64 {
        var h = std.hash.Wyhash.init(@backingInt(kind));
        const fields = .{ if (filter.section) |s| @as(i32, @backingInt(s)) else -1, if (filter.kind) |k| @as(i32, @backingInt(k)) else -1, if (filter.product) |p| @as(i64, p) else -1, if (filter.side) |s| @as(i32, @backingInt(s)) else -1, filter.id, if (filter.status) |s| @as(i32, @backingInt(s)) else -1, if (filter.category) |c| @as(i32, @backingInt(c)) else -1 };
        inline for (fields) |f| h.update(std.mem.asBytes(&f));
        _ = rows;
        return h.final();
    }

    fn cursorCheck(c: Cursor) u64 {
        var copy = c;
        copy.check = 0;
        return std.hash.Wyhash.hash(0x5eed, std.mem.asBytes(&copy));
    }

    fn matchesEntry(entry: *const Entry, filter: Filter, control: Control) !bool {
        if (filter.section) |s| if (entry.section != s) return false;
        if (filter.kind) |k| if (entry.kind != k) return false;
        if (filter.side) |side| {
            const locator = if (side == .from) entry.from else entry.to;
            if (locator) |l| if (l.id == filter.id) return true;
            // Group and target locators carry their own side.
            for (entry.locators, 0..) |l, i| {
                try control.rows(.page_filter, i);
                if (l.side == side and l.id == filter.id) return true;
            }
            return false;
        }
        return true;
    }

    fn matchesProduct(product: *const Product, filter: Filter) bool {
        if (filter.status) |s| if (product.status != s) return false;
        if (filter.category) |c| if (product.counts[@backingInt(c)] == 0) return false;
        if (filter.side) |side| {
            const locator = if (side == .from) product.from else product.to;
            const l = locator orelse return false;
            if (l.id != filter.id) return false;
        }
        return true;
    }

    fn matchesGroup(group: *const groups_mod.Group, filter: Filter) bool {
        if (filter.section) |s| if (group.section != s) return false;
        if (filter.kind) |k| if (group.kind != k) return false;
        return true;
    }

    /// Write one page as JSON. `cursor` null starts the sequence.
    pub fn page(self: *const Result, w: *std.Io.Writer, kind: PageKind, filter: Filter, rows: u32, cursor: ?[]const u8) !void {
        _ = try self.pageWithCursor(w, kind, filter, rows, cursor);
    }

    /// Return the same cursor that was written to the page, if there is another page.
    pub fn pageWithCursor(self: *const Result, w: *std.Io.Writer, kind: PageKind, filter: Filter, rows: u32, cursor: ?[]const u8) !?Cursor {
        return self.pageWithCursorControlled(w, kind, filter, rows, cursor, .{});
    }

    pub fn pageWithCursorControlled(self: *const Result, w: *std.Io.Writer, kind: PageKind, filter: Filter, rows: u32, cursor: ?[]const u8, control: Control) !?Cursor {
        var buffer: [4096]u8 = undefined;
        var output = JsonOutput.init(w, control, &buffer);
        const next = self.writePage(&output.writer, kind, filter, rows, cursor, control) catch |err|
            return output.failure orelse err;
        output.writer.flush() catch |err| return output.failure orelse err;
        return next;
    }

    fn writePage(self: *const Result, w: *std.Io.Writer, kind: PageKind, filter: Filter, rows: u32, cursor: ?[]const u8, control: Control) !?Cursor {
        try control.check(.paging, 0);
        const limit = if (rows == 0) self.page_rows else rows;
        if (limit > types.max_page_rows) return error.InvalidArgument;
        if (self.status == .head) {
            if (cursor != null) return error.InvalidCursor;
            if (limit > self.page_rows or !std.meta.eql(filter, Filter{})) return error.InvalidArgument;
        }
        if (kind == .products and (filter.section != null or filter.kind != null or filter.product != null)) return error.InvalidArgument;
        if (kind == .entries and (filter.status != null or filter.category != null)) return error.InvalidArgument;
        if (kind == .groups) {
            if (self.group_mode == .none) return error.InvalidArgument;
            if (filter.product != null or filter.side != null or filter.status != null or filter.category != null) return error.InvalidArgument;
        }
        const filters = filterDigest(kind, filter, limit);
        var position: u64 = 0;
        if (cursor) |encoded| {
            const c = try decodeCursor(encoded);
            if (c.magic != 0x31504343 or c.version != types.contract_version or c.reserved != 0 or c.check != cursorCheck(c)) return error.InvalidCursor;
            if (c.result != self.id or c.stamps != self.stampDigest() or c.filters != filters or c.kind != @backingInt(kind)) return error.InvalidCursor;
            position = c.position;
        }
        // Candidate list: a product filter walks that product's entries only.
        var count: u64 = 0;
        var emitted: u32 = 0;
        var next: ?u64 = null;
        try w.print("{{\"version\":{d},\"page\":\"{s}\",\"rows\":[", .{ types.contract_version, @tagName(kind) });
        switch (kind) {
            .entries => {
                const indices: ?[]const u32 = if (filter.product) |p| blk: {
                    if (p >= self.products.items.len) return error.InvalidArgument;
                    break :blk self.products.items[p].entries.items;
                } else null;
                const total: u64 = if (indices) |list| list.len else self.order.len;
                if (position > total) return error.InvalidCursor;
                var i = position;
                while (i < total) : (i += 1) {
                    try control.rows(.paging, @intCast(i - position));
                    const index: u32 = if (indices) |list| list[@intCast(i)] else @intCast(i);
                    const entry = self.entryAt(index);
                    if (!try matchesEntry(&entry, filter, control)) continue;
                    if (emitted == limit) {
                        next = i;
                        break;
                    }
                    try control.check(.page_entry, emitted);
                    if (emitted != 0) try w.writeByte(',');
                    try self.writeEntry(w, index, &entry, control);
                    emitted += 1;
                }
                if (filter.section == null and filter.kind == null and filter.side == null) {
                    count = total;
                } else for (0..@intCast(total)) |k| {
                    try control.rows(.paging, k);
                    const index: u32 = if (indices) |list| list[k] else @intCast(k);
                    const entry = self.entryAt(index);
                    if (try matchesEntry(&entry, filter, control)) count += 1;
                }
            },
            .products => {
                const total: u64 = self.products.items.len;
                if (position > total) return error.InvalidCursor;
                var i = position;
                while (i < total) : (i += 1) {
                    try control.rows(.paging, @intCast(i - position));
                    const product = &self.products.items[@intCast(i)];
                    if (!matchesProduct(product, filter)) continue;
                    if (emitted == limit) {
                        next = i;
                        break;
                    }
                    try control.check(.page_entry, emitted);
                    if (emitted != 0) try w.writeByte(',');
                    try self.writeProduct(w, product);
                    emitted += 1;
                }
                if (self.status != .head) for (self.products.items, 0..) |*product, k| {
                    try control.rows(.paging, k);
                    if (matchesProduct(product, filter)) count += 1;
                };
            },
            .groups => {
                const total: u64 = self.groups.len;
                if (position > total) return error.InvalidCursor;
                var i = position;
                while (i < total) : (i += 1) {
                    try control.rows(.paging, @intCast(i - position));
                    const group = &self.groups[@intCast(i)];
                    if (!matchesGroup(group, filter)) continue;
                    if (emitted == limit) {
                        next = i;
                        break;
                    }
                    try control.check(.page_entry, emitted);
                    if (emitted != 0) try w.writeByte(',');
                    try groups_mod.writeGroup(w, @intCast(i), group, control);
                    emitted += 1;
                }
                if (filter.section == null and filter.kind == null) {
                    count = total;
                } else for (self.groups, 0..) |*group, k| {
                    try control.rows(.paging, k);
                    if (matchesGroup(group, filter)) count += 1;
                }
            },
        }
        if (self.status == .head) {
            try w.writeAll("],\"total\":null,\"next\":null}");
            return null;
        }
        try w.print("],\"total\":{d},\"next\":", .{count});
        var continuation: ?Cursor = null;
        if (next) |at| {
            var c: Cursor = .{ .result = self.id, .stamps = self.stampDigest(), .filters = filters, .kind = @backingInt(kind), .position = at, .total = count };
            c.check = cursorCheck(c);
            try w.writeByte('"');
            const bytes = std.mem.asBytes(&c);
            for (bytes) |b| try w.print("{x:0>2}", .{b});
            try w.writeByte('"');
            continuation = c;
        } else try w.writeAll("null");
        try w.writeByte('}');
        return continuation;
    }

    fn decodeCursor(encoded: []const u8) !Cursor {
        if (encoded.len != @sizeOf(Cursor) * 2) return error.InvalidCursor;
        var c: Cursor = undefined;
        const bytes = std.mem.asBytes(&c);
        for (bytes, 0..) |*b, i| b.* = std.fmt.parseInt(u8, encoded[i * 2 ..][0..2], 16) catch return error.InvalidCursor;
        return c;
    }

    // -----------------------------------------------------------------------
    // JSON

    /// The summary. `content_only` omits endpoint identity and execution, so
    /// two runs over equal content (fast path, two owners) compare bytewise.
    pub fn writeSummary(self: *const Result, w: *std.Io.Writer, content_only: bool) !void {
        return self.writeSummaryControlled(w, content_only, .{});
    }

    pub fn writeSummaryControlled(self: *const Result, w: *std.Io.Writer, content_only: bool, control: Control) !void {
        var buffer: [4096]u8 = undefined;
        var output = JsonOutput.init(w, control, &buffer);
        self.writeSummaryJson(&output.writer, content_only, control) catch |err|
            return output.failure orelse err;
        output.writer.flush() catch |err| return output.failure orelse err;
    }

    fn writeSummaryJson(self: *const Result, w: *std.Io.Writer, content_only: bool, control: Control) !void {
        try control.check(.finalization, 0);
        try w.print("{{\"version\":{d},\"evidence_version\":{d},\"mode\":\"{s}\"", .{ types.contract_version, types.evidence_version, @tagName(self.mode) });
        if (self.group_mode != .none) try w.print(",\"group\":\"{s}\"", .{@tagName(self.group_mode)});
        try w.print(",\"status\":\"{s}\",\"categories\":[", .{@tagName(self.status)});
        var first = true;
        inline for (comptime std.enums.values(types.Category)) |f_value| {
            const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
            const c: types.Category = @fromBackingInt(@intCast(f.value));
            if (self.categories.contains(c)) {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("\"{s}\"", .{f.name});
            }
        }
        try w.writeAll("],\"endpoints\":{");
        for (self.endpoints, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("\"{s}\":{{\"schema\":", .{if (i == 0) "from" else "to"});
            try str(w, e.schema);
            try w.print(",\"utf8_bom\":{},\"live_rows\":\"{d}\"", .{ e.utf8_bom, e.live_rows });
            if (!content_only) {
                try w.writeAll(",\"name\":");
                try str(w, e.name);
                try w.writeAll(",\"source_digest\":\"");
                for (e.source_digest) |b| try w.print("{x:0>2}", .{b});
                try w.print("\",\"owner\":\"{d}\",\"revision\":\"{d}\",\"storage\":\"{d}\"", .{ e.owner, e.revision, e.storage });
            }
            try w.writeByte('}');
        }
        try w.print("}},\"tolerance\":{{\"metres\":{e},\"source\":\"{s}\"}},\"frame\":\"{s}\",\"units\":[", .{ self.tolerance, self.tolerance_source, self.frame });
        for (self.unit_status.items, 0..) |u, i| {
            try control.rows(.finalization, i);
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"unit_type\":");
            try str(w, u.unit_type);
            try w.print(",\"reason\":\"{s}\",\"from\":", .{u.reason});
            try str(w, u.from);
            try w.writeAll(",\"to\":");
            try str(w, u.to);
            try w.writeByte('}');
        }
        const c = self.counts;
        try w.print("],\"counts\":{{\"roots\":{{\"from\":{d},\"to\":{d}}},\"paired\":{d},\"owner_path_pairs\":{d},\"added\":{d},\"removed\":{d},\"type_changed\":{d},\"duplicate_groups\":{d},\"invalid\":{{\"from\":{d},\"to\":{d}}},\"unmatched\":{{\"from\":{d},\"to\":{d}}}", .{ c.roots[0], c.roots[1], c.paired, c.owner_path_pairs, c.added, c.removed, c.type_changed, c.duplicate_groups, c.invalid[0], c.invalid[1], c.unmatched[0], c.unmatched[1] });
        if (self.status == .head) {
            try w.writeAll(",\"products\":null,\"entries\":null,\"issues_dropped\":null},\"coverage\":null");
        } else {
            var statuses: [4]u64 = @splat(0);
            for (self.products.items, 0..) |p, i| {
                try control.rows(.finalization, i);
                statuses[@backingInt(p.status)] += 1;
            }
            try w.print(",\"products\":{{\"added\":{d},\"removed\":{d},\"changed\":{d},\"unresolved\":{d}}},\"entries\":{{", .{ statuses[0], statuses[1], statuses[2], statuses[3] });
            var sections: [7]u64 = @splat(0);
            for (self.entries.items, 0..) |e, i| {
                try control.rows(.finalization, i);
                sections[@backingInt(e.section)] += 1;
            }
            sections[@backingInt(types.Section.entity)] += self.identity.items.len;
            inline for (comptime std.enums.values(types.Section), 0..) |f_value, i| {
                const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
                if (i != 0) try w.writeByte(',');
                try w.print("\"{s}\":{d}", .{ f.name, sections[i] });
            }
            try w.print("}},\"issues_dropped\":{d}", .{self.execution.issues_dropped});
            if (self.group_mode != .none) try w.print(",\"groups\":{d}", .{self.groups.len});
            try w.writeAll("},\"coverage\":{");
            inline for (comptime std.enums.values(types.Category), 0..) |f_value, i| {
                const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
                if (i != 0) try w.writeByte(',');
                const cov = self.coverage[i];
                try w.print("\"{s}\":{{\"state\":\"{s}\",\"reason\":", .{ f.name, @tagName(cov.state) });
                if (cov.reason.len == 0) try w.writeAll("null") else try str(w, cov.reason);
                try w.print(",\"unresolved\":{d}}}", .{cov.unresolved});
            }
            try w.writeByte('}');
        }
        if (!content_only) {
            const x = self.execution;
            try w.print(",\"execution\":{{\"fast_path\":{},\"fast_path_eligible\":{},\"fast_path_fallback\":", .{ x.fast_path, x.fast_path_eligible });
            if (x.fast_path_fallback.len == 0) try w.writeAll("null") else try str(w, x.fast_path_fallback);
            try w.print(",\"hashed_base_rows\":{d},\"hashed_edited_rows\":{d},\"walk_passes\":{d},\"walk_marked\":{d},\"walk_forward_rows\":{d},\"affected_roots\":{d},\"nodes_hashed\":{d},\"memo_hits\":{d},\"memo_entries\":{d},\"memo_refused\":{d},\"descent_visits\":{d},\"verified_coordinates\":{d},\"changed_coordinates\":{d},\"tolerance_payload_bytes\":{d},\"tolerance_exhausted\":{},\"unverified_scopes\":{d},\"work\":{d},\"scratch_bytes\":{d},\"routing_edges\":{d},\"placement_visits\":{d}", .{
                x.hashed_base_rows, x.hashed_edited_rows,   x.walk_passes,         x.walk_marked,             x.walk_forward_rows,   x.affected_roots,    x.nodes_hashed, x.memo_hits,     x.memo_entries,  x.memo_refused,
                x.descent_visits,   x.verified_coordinates, x.changed_coordinates, x.tolerance_payload_bytes, x.tolerance_exhausted, x.unverified_scopes, x.work,         x.scratch_bytes, x.routing_edges, x.placement_visits,
            });
            const t = x.phase_ns;
            try w.print(",\"phase_ns\":{{\"roots\":{d},\"join\":{d},\"prepare\":{d},\"pairs\":{d},\"products\":{d},\"finalize\":{d}}}}}", .{ t.roots, t.join, t.prepare, t.pairs, t.products, t.finalize });
        }
        try w.writeByte('}');
    }

    fn writeLocator(w: *std.Io.Writer, locator: ?Locator) !void {
        const l = locator orelse return w.writeAll("null");
        try w.print("{{\"id\":\"{d}\",\"type\":", .{l.id});
        try str(w, l.type_name);
        try w.writeAll(",\"guid\":");
        if (l.guid_valid) try str(w, l.guid) else try w.writeAll("null");
        if (!l.guid_valid and l.guid.len != 0) {
            try w.writeAll(",\"key\":");
            try str(w, l.guid);
        }
        if (l.side) |s| try w.print(",\"side\":\"{s}\"", .{@tagName(s)});
        if (l.name.len != 0) {
            try w.writeAll(",\"name\":");
            try str(w, l.name);
        }
        try w.writeByte('}');
    }

    pub fn writeValue(w: *std.Io.Writer, v: ?Value) !void {
        const x = v orelse return w.writeAll("null");
        try w.print("{{\"kind\":\"{s}\",\"type\":", .{@tagName(x.kind)});
        if (x.wrapper.len == 0) try w.writeAll("null") else try str(w, x.wrapper);
        try w.writeAll(",\"step\":");
        try str(w, x.step);
        try w.writeAll(",\"value\":");
        if (x.scalar.len == 0 and x.kind != .string) try w.writeAll("null") else try str(w, x.scalar);
        try w.print(",\"length\":{d},\"truncated\":{}", .{ x.length, x.truncated });
        if (x.unit.len != 0) {
            try w.writeAll(",\"unit\":");
            try str(w, x.unit);
        }
        try w.writeByte('}');
    }

    fn writeEntry(self: *const Result, w: *std.Io.Writer, index: u32, e: *const Entry, control: Control) !void {
        _ = self;
        try w.print("{{\"index\":{d},\"category\":\"{s}\",\"kind\":\"{s}\",\"method\":\"{s}\",\"key\":", .{ index, @tagName(e.section), @tagName(e.kind), @tagName(e.method) });
        try str(w, e.key);
        try w.writeAll(",\"from\":");
        try writeLocator(w, e.from);
        try w.writeAll(",\"to\":");
        try writeLocator(w, e.to);
        if (e.attribute) |at| {
            try w.print(",\"attribute\":{{\"index\":{d},\"name\":", .{at.index});
            try str(w, at.name);
            try w.writeByte('}');
        }
        if (e.field) |f| {
            try w.writeAll(",\"field\":{\"key\":");
            try str(w, f.key);
            try w.writeAll(",\"kind\":");
            try str(w, f.kind);
            try w.writeAll(",\"set\":");
            try str(w, f.set);
            try w.writeAll(",\"path\":[");
            for (f.path, 0..) |part, i| {
                try control.rows(.paging, i);
                if (i != 0) try w.writeByte(',');
                try str(w, part);
            }
            try w.print("],\"editable\":{},\"source\":{{\"from\":", .{f.editable});
            if (f.source_from.len == 0) try w.writeAll("null") else try str(w, f.source_from);
            try w.writeAll(",\"to\":");
            if (f.source_to.len == 0) try w.writeAll("null") else try str(w, f.source_to);
            try w.writeAll("}}");
        }
        if (e.role.len != 0) {
            try w.writeAll(",\"role\":");
            try str(w, e.role);
        }
        if (e.path.len != 0) {
            try w.writeAll(",\"path\":[");
            for (e.path, 0..) |step, i| {
                try control.rows(.paging, i);
                if (i != 0) try w.writeByte(',');
                if (step.member != descent.none) {
                    try w.print("{{\"member\":{d}}}", .{step.member});
                } else {
                    try w.print("{{\"attribute\":{d},\"type\":", .{step.attribute});
                    try str(w, step.type_name);
                    try w.print(",\"from\":\"{d}\",\"to\":\"{d}\"}}", .{ step.from, step.to });
                }
            }
            try w.writeByte(']');
        }
        if (e.routes.len != 0) {
            try w.writeAll(",\"routes\":[");
            for (e.routes, 0..) |route, i| {
                try control.rows(.paging, i);
                if (i != 0) try w.writeByte(',');
                try str(w, route);
            }
            try w.writeByte(']');
        }
        try w.writeAll(",\"before\":");
        try writeValue(w, e.before);
        try w.writeAll(",\"after\":");
        try writeValue(w, e.after);
        if (e.reason) |r| try w.print(",\"reason\":\"{s}\"", .{@tagName(r)});
        if (e.detail.len != 0) {
            try w.writeAll(",\"detail\":");
            try str(w, e.detail);
        }
        if (e.locators.len != 0) {
            try w.writeAll(",\"locators\":[");
            for (e.locators, 0..) |l, i| {
                try control.rows(.paging, i);
                if (i != 0) try w.writeByte(',');
                try writeLocator(w, l);
            }
            try w.writeByte(']');
        }
        if (e.count != 0) try w.print(",\"count\":{d}", .{e.count});
        if (e.source) |src| try w.print(",\"source\":{{\"from\":\"{d}\",\"to\":\"{d}\",\"attribute\":{d}}}", .{ src.from, src.to, src.attribute });
        try w.writeAll(",\"products\":[");
        for (e.products, 0..) |p, i| {
            try control.rows(.paging, i);
            if (i != 0) try w.writeByte(',');
            try w.print("{d}", .{p});
        }
        try w.writeAll("]}");
    }

    fn writeProduct(self: *const Result, w: *std.Io.Writer, p: *const Product) !void {
        try w.print("{{\"key\":{d},\"method\":\"{s}\",\"status\":\"{s}\",\"from\":", .{ p.key, @tagName(p.method), @tagName(p.status) });
        try writeLocator(w, p.from);
        try w.writeAll(",\"to\":");
        try writeLocator(w, p.to);
        try w.writeAll(",\"categories\":[");
        var first = true;
        inline for (comptime std.enums.values(types.Category), 0..) |f_value, i| {
            const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
            if (p.counts[i] != 0) {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("\"{s}\"", .{f.name});
            }
        }
        try w.writeAll("],\"counts\":{");
        inline for (comptime std.enums.values(types.Category), 0..) |f_value, i| {
            const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
            if (i != 0) try w.writeByte(',');
            const requested = self.categories.contains(@fromBackingInt(@intCast(f.value)));
            if (requested) try w.print("\"{s}\":{d}", .{ f.name, p.counts[i] }) else try w.print("\"{s}\":null", .{f.name});
        }
        try w.writeAll("},\"unresolved\":[");
        first = true;
        inline for (comptime std.enums.values(types.Reason)) |f_value| {
            const f = .{ .name = @tagName(f_value), .value = @backingInt(f_value) };
            if (p.reasons.contains(@fromBackingInt(@intCast(f.value)))) {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("\"{s}\"", .{f.name});
            }
        }
        try w.print("],\"type_changed\":{},\"coverage\":\"{s}\",\"entries\":{d}}}", .{ p.type_changed, if (p.partial) "partial" else "complete", p.entries.items.len });
    }
};

fn productLess(x: *const Product, y: *const Product) bool {
    const order = std.mem.order(u8, x.order, y.order);
    if (order != .eq) return order == .lt;
    const xs: u8 = if (x.from != null) 0 else 1;
    const ys: u8 = if (y.from != null) 0 else 1;
    if (xs != ys) return xs < ys;
    const xi = if (x.from) |l| l.id else x.to.?.id;
    const yi = if (y.from) |l| l.id else y.to.?.id;
    return xi < yi;
}

fn entryLess(x: *const Entry, y: *const Entry) bool {
    if (x.section != y.section) return @backingInt(x.section) < @backingInt(y.section);
    const order = std.mem.order(u8, x.key, y.key);
    if (order != .eq) return order == .lt;
    const xf: u64 = if (x.from) |l| l.id else 0;
    const yf: u64 = if (y.from) |l| l.id else 0;
    if (xf != yf) return xf < yf;
    const xt: u64 = if (x.to) |l| l.id else 0;
    const yt: u64 = if (y.to) |l| l.id else 0;
    if (xt != yt) return xt < yt;
    if (x.subkey != y.subkey) return x.subkey < y.subkey;
    const fo = std.mem.order(u8, if (x.field) |f| f.key else x.role, if (y.field) |f| f.key else y.role);
    if (fo != .eq) return fo == .lt;
    return @backingInt(x.kind) < @backingInt(y.kind);
}

pub fn str(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try w.print("\\u{x:0>4}", .{c}),
            else => {
                if (c >= 0x80) {
                    // Pass valid UTF-8 through; escape invalid bytes.
                    const n = std.unicode.utf8ByteSequenceLength(c) catch {
                        try w.print("\\u{x:0>4}", .{c});
                        continue;
                    };
                    if (i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
                        try w.writeAll(s[i..][0..n]);
                        i += n - 1;
                    } else try w.print("\\u{x:0>4}", .{c});
                } else try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn copyPreview(a: std.mem.Allocator, input: []const u8, comptime upper: bool, control: Control) ![]const u8 {
    const output = try a.alloc(u8, input.len);
    var at: usize = 0;
    while (at < input.len) {
        try control.check(.preview_copy, at);
        const end = at + @min(input.len - at, polling.bytes_per_check);
        if (upper) {
            for (output[at..end], input[at..end]) |*out, byte| out.* = std.ascii.toUpper(byte);
        } else @memcpy(output[at..end], input[at..end]);
        at = end;
    }
    return output;
}

pub fn decodePreview(payload: []const u8, output: []u8, control: Control) ![]const u8 {
    var poll = control.bytePoll(.preview_decode);
    try poll.restart();
    if (payload.len <= polling.bytes_per_check) return lazy.decodeString(payload, output);
    return step_string.decodeStringPayloadPolling(payload, output, &poll);
}

/// Count bytes across the entire JSON output, including escapes, numbers and
/// punctuation. One budget covers every string and row.
const JsonOutput = struct {
    inner: *std.Io.Writer,
    control: Control,
    bytes: usize = 0,
    failure: ?error{ ClosedModel, Cancelled } = null,
    writer: std.Io.Writer,

    fn init(inner: *std.Io.Writer, control: Control, buffer: []u8) JsonOutput {
        return .{ .inner = inner, .control = control, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn write(self: *JsonOutput, bytes: []const u8) std.Io.Writer.Error!void {
        var at: usize = 0;
        while (at < bytes.len) {
            const used = self.bytes % polling.bytes_per_check;
            if (used == 0) self.control.check(.serialization, self.bytes) catch |err| {
                self.failure = err;
                return error.WriteFailed;
            };
            const end = at + @min(bytes.len - at, polling.bytes_per_check - used);
            try self.inner.writeAll(bytes[at..end]);
            self.bytes += end - at;
            at = end;
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *JsonOutput = @alignCast(@fieldParentPtr("writer", w));
        try self.write(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            try self.write(part);
            consumed += part.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len != 0) for (0..splat) |_| {
            try self.write(pattern);
            consumed += pattern.len;
        };
        return consumed;
    }
};
