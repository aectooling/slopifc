//! Minimal-diff STEP save over an immutable base and an optional overlay.
//! The base and overlay must outlive the save. Calls are serialized with model
//! mutations and disposal by the owner (as with the other borrowed core APIs).
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const edit = cold_host.overlay;
const Scanner = cold_host.parser_step_tokenizer.StructuralScanner;

/// Find the statement end, excluding its trailing whitespace/comments, using
/// the parser's string, binary and comment-aware structural delimiter scanner.
pub fn statementEnd(record: []const u8) !usize {
    var scanner = Scanner.init(record, 0);
    while (try scanner.next()) |item| {
        if (item.byte == ';') return item.offset + 1;
    }
    return error.UnexpectedEof;
}

/// Refuse before delivering any bytes that cannot be reopened with u32 offsets.
/// Count the BOM too: this is a conservative whole-file limit.
pub fn addOutputLength(total: u64, extra: u64) !u64 {
    const result = std.math.add(u64, total, extra) catch return error.OutputTooLarge;
    if (result > std.math.maxInt(u32)) return error.OutputTooLarge;
    return result;
}

/// The committed save length, ignoring any pending transaction. Native
/// builders use it to refuse a batch that would pass the limit before
/// publication.
pub fn committedLength(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay) !u64 {
    var layout = try Layout.initCommitted(allocator, base, overlay);
    defer layout.deinit(allocator);
    return layout.length;
}

/// Bound the whole transaction once, after all batches have been staged.
/// In the common case the original file, all retained arena bodies, and
/// up to two separator bytes per slot fit without scanning a single row.
pub fn checkComposedLength(base: edit.Base, o: *edit.EditOverlay, limit: u32) !void {
    const pending = &o.pending.?;
    const slots = @as(u64, o.slotHighWater()) + pending.created.items.len;
    const upper = @as(u64, base.store.owned.len) + o.arena.usedBytes() + 2 * slots + 2;
    if (upper <= limit) return;

    // Near the limit, compare the last staged version of each changed row
    // to its committed version. Repeated writes must not count twice.
    var total: i64 = @intCast(try committedLength(o.allocator, base, o));
    const newline: i64 = if (o.dominant_newline == 2) 2 else 1;
    if (pending.header) |header| {
        total += header.body.len;
        total -= if (o.header) |old| old.body.len else @as(i64, @intCast(header.end - header.start));
    }
    var adds_rows = false;
    var latest = pending.latest.keyIterator();
    while (latest.next()) |row| {
        const before = o.state(base, row.*);
        const after = o.stagedState(base, row.*);
        const separator = if (row.* < o.base_rows) 0 else newline;
        const absent: i64 = if (row.* < o.base_rows) 1 else 0;
        total -= if (before == .record) @as(i64, @intCast(try statementEnd(o.bytes(base, before.record)))) + separator else absent;
        total += if (after == .record) @as(i64, @intCast(try statementEnd(o.bytes(base, after.record)))) + separator else absent;
        adds_rows = adds_rows or (row.* >= o.base_rows and before != .record and after == .record);
    }
    // The first appended row may also need a leading newline.
    if (adds_rows) total += newline;
    if (total > limit) return error.OutputTooLarge;
}

/// A save acknowledgement borrows the model. Store the bytes successfully before
/// calling markSaved; closing the model invalidates all outstanding tokens.
pub const SaveToken = struct {
    overlay: ?*edit.EditOverlay,
    overlay_slot: ?*const ?*edit.EditOverlay = null,
    revision: u64,

    pub fn check(self: SaveToken) !void {
        const current = if (self.overlay_slot) |slot| slot.* else self.overlay;
        // Lazy overlay creation leaves a base-only save valid at revision zero.
        if (self.overlay != null and current != self.overlay) return error.RevisionChanged;
        if (current) |o| {
            if (o.revision != self.revision) return error.RevisionChanged;
            if (o.pending != null) return error.TransactionActive;
        }
    }
};

/// Explicit host acknowledgement, shared by buffered and final pull acceptance.
/// A token from an older revision cannot clear the current dirty state.
pub fn markSaved(token: SaveToken) !void {
    try token.check();
    if (token.overlay) |o| try o.savePoint();
}

pub const Buffered = struct {
    bytes: []u8,
    token: SaveToken,
};

/// Save metadata has exactly one allocation: 4 bytes per authoritative touched
/// base row. Appended records are streamed from the overlay's existing ranges.
const Layout = struct {
    base: edit.Base,
    overlay: ?*edit.EditOverlay,
    rows: []u32 = &.{},
    prefix: usize = 0,
    append_at: usize,
    has_appends: bool = false,
    newline: []const u8 = "\n",
    leading_newline: bool = false,
    length: u64 = 0,

    fn deinit(self: *Layout, allocator: std.mem.Allocator) void {
        allocator.free(self.rows);
        self.rows = &.{};
    }
    fn init(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay) !Layout {
        if (overlay) |o| if (o.pending != null) return error.TransactionActive;
        return initCommitted(allocator, base, overlay);
    }
    /// The committed layout. The cursor reads committed states only, so a
    /// pending transaction does not affect it.
    fn initCommitted(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay) !Layout {
        const store = base.store;
        var self: Layout = .{ .base = base, .overlay = overlay, .append_at = store.owned.len };
        errdefer self.deinit(allocator);
        const o = overlay orelse {
            self.length = try addOutputLength(0, store.owned.len);
            return self;
        };
        if (o.base_rows != store.count()) return error.BaseMismatch;
        self.prefix = @intFromPtr(store.source.ptr) - @intFromPtr(store.owned.ptr);
        self.rows = try allocator.alloc(u32, o.touched.count());
        // The bitset is authoritative and iterates in ascending base-row order.
        // Preallocated map keys (including restored base states) are not edits.
        var touched = o.touched.iterator(.{});
        var count: usize = 0;
        while (touched.next()) |row| : (count += 1) self.rows[count] = @intCast(row);
        var appended: Cursor = .{};
        self.has_appends = appended.bulkSpan(&self) != null or appended.nextAppended(&self) != null;
        if (self.has_appends) {
            const base_end = self.prefix + store.record_starts[store.count()];
            var trailing = cold_host.parser_step_tokenizer.LazyTokenizer.init(store.owned[base_end..]);
            try trailing.skipTrivia();
            // Keep the last base statement's whitespace/comments beside it.
            // Insert before the remaining section terminator bytes.
            self.append_at = base_end + trailing.position();
            if (o.dominant_newline == 0) {
                const nl = dominantNewline(store.owned);
                o.dominant_newline = if (nl.len == 2) 2 else 1;
            }
            self.newline = if (o.dominant_newline == 2) "\r\n" else "\n";
            self.leading_newline = self.append_at == 0 or store.owned[self.append_at - 1] != '\n';
        }
        // Preflight length without retaining spans, including all separators.
        var cursor: Cursor = .{};
        while (try cursor.next(&self)) |span| self.length = try addOutputLength(self.length, span.len);
        return self;
    }
};

fn dominantNewline(text: []const u8) []const u8 {
    var crlf: usize = 0;
    var lf: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const end = @min(pos + 65536, text.len);
        countNewlinesChunk(text, pos, end, &crlf, &lf);
        pos = end;
    }
    return if (crlf > lf) "\r\n" else "\n"; // LF for an empty/tied base.
}

noinline fn countNewlinesChunk(text: []const u8, start: usize, end: usize, crlf_out: *usize, lf_out: *usize) void {
    var crlf: usize = 0;
    var total_nl: usize = 0;
    var i = start;
    if (@import("builtin").mode != .debug) {
        if (comptime std.simd.suggestVectorLength(u8)) |width| {
            const Vector = @Vector(width, u8);
            const nl_vec: Vector = @splat('\n');
            const cr_vec: Vector = @splat('\r');
            const MaskInt = @Int(.unsigned, width);
            var prev_cr: MaskInt = if (i != 0 and text[i - 1] == '\r') 1 else 0;
            while (end - i >= width) : (i += width) {
                const chunk: Vector = text[i..][0..width].*;
                const nl_mask: MaskInt = @bitCast(chunk == nl_vec);
                const cr_mask: MaskInt = @bitCast(chunk == cr_vec);
                const cr_before: MaskInt = (cr_mask << 1) | prev_cr;
                total_nl += @popCount(nl_mask);
                crlf += @popCount(nl_mask & cr_before);
                prev_cr = cr_mask >> (width - 1);
            }
        } else {
            // 32-byte SWAR '\n' scan: zero false negatives, skips 99%+ of chunks in one branch.
            const ones: u64 = 0x0101010101010101;
            const hi1: u64 = 0x8080808080808080;
            const nl_word: u64 = 0x0a0a0a0a0a0a0a0a;
            while (end - i >= 32) : (i += 32) {
                const w0 = std.mem.readInt(u64, text[i..][0..8], .little) ^ nl_word;
                const m0 = (w0 -% ones) & ~w0 & hi1;
                const w1 = std.mem.readInt(u64, text[i + 8 ..][0..8], .little) ^ nl_word;
                const m1 = (w1 -% ones) & ~w1 & hi1;
                const w2 = std.mem.readInt(u64, text[i + 16 ..][0..8], .little) ^ nl_word;
                const m2 = (w2 -% ones) & ~w2 & hi1;
                const w3 = std.mem.readInt(u64, text[i + 24 ..][0..8], .little) ^ nl_word;
                const m3 = (w3 -% ones) & ~w3 & hi1;
                if ((m0 | m1 | m2 | m3) != 0) {
                    inline for ([4]u64{ m0, m1, m2, m3 }, 0..) |mask_init, lane| {
                        var mask = mask_init;
                        const base_idx = i + lane * 8;
                        while (mask != 0) {
                            const idx = base_idx + (@ctz(mask) >> 3);
                            if (text[idx] == '\n') {
                                total_nl += 1;
                                if (idx != 0 and text[idx - 1] == '\r') crlf += 1;
                            }
                            mask &= mask - 1;
                        }
                    }
                }
            }
            while (end - i >= 8) : (i += 8) {
                const word = std.mem.readInt(u64, text[i..][0..8], .little) ^ nl_word;
                var mask = (word -% ones) & ~word & hi1;
                while (mask != 0) {
                    const idx = i + (@ctz(mask) >> 3);
                    if (text[idx] == '\n') {
                        total_nl += 1;
                        if (idx != 0 and text[idx - 1] == '\r') crlf += 1;
                    }
                    mask &= mask - 1;
                }
            }
        }
    }
    while (i < end) : (i += 1) {
        if (text[i] == '\n') {
            total_nl += 1;
            if (i != 0 and text[i - 1] == '\r') crlf += 1;
        }
    }
    crlf_out.* += crlf;
    lf_out.* += total_nl - crlf;
}

/// Constant-size state, regardless of appended count or output size. Each
/// untouched base run is returned as a single contiguous source slice.
const Cursor = struct {
    phase: enum { header_prefix, header_body, base_run, touched, append_leading, appended, append_newline, trailing, done } = .header_prefix,
    source_offset: usize = 0,
    touched_index: usize = 0,
    range_index: usize = 0,
    range_offset: u64 = 0,
    last_byte: ?u8 = null,
    deleted_gap: bool = false,
    pending_indent: []const u8 = "",
    queued: []const u8 = "",

    fn isWhitespace(byte: u8) bool {
        return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
    }
    fn isHorizontalSpace(byte: u8) bool {
        return byte == ' ' or byte == '\t';
    }
    fn isLineEnd(byte: u8) bool {
        return byte == '\n' or byte == '\r';
    }
    fn needsSeparator(prev: ?u8, after: u8) bool {
        const a = prev orelse return false;
        if (isWhitespace(a) or isWhitespace(after)) return false;
        if (a == ';') return false;
        return true;
    }
    /// If `after` begins with optional horizontal spaces followed by one line
    /// terminator (LF, CRLF or CR), return its byte length; otherwise null.
    fn trailingLineEnd(after: []const u8) ?usize {
        var i: usize = 0;
        while (i < after.len and isHorizontalSpace(after[i])) i += 1;
        if (i >= after.len) return null;
        if (after[i] == '\r') {
            return if (i + 1 < after.len and after[i + 1] == '\n') i + 2 else i + 1;
        }
        if (after[i] == '\n') return i + 1;
        return null;
    }
    fn emit(self: *Cursor, span: []const u8) []const u8 {
        std.debug.assert(span.len != 0);
        if (self.pending_indent.len != 0) {
            const indent = self.pending_indent;
            self.pending_indent = "";
            self.deleted_gap = false;
            self.queued = span;
            self.last_byte = indent[indent.len - 1];
            return indent;
        }
        if (self.deleted_gap) {
            self.deleted_gap = false;
            if (needsSeparator(self.last_byte, span[0])) {
                self.queued = span;
                self.last_byte = ' ';
                return " ";
            }
        }
        self.last_byte = span[span.len - 1];
        return span;
    }
    fn advance(self: *Cursor, range_length: u64, count: u32) void {
        self.range_offset += count;
        if (self.range_offset == range_length) {
            self.range_index += 1;
            self.range_offset = 0;
        }
    }
    fn bulkSpan(self: *Cursor, layout: *const Layout) ?[]const u8 {
        const o = layout.overlay orelse return null;
        if (layout.newline.len != 1 or o.bulk_overrides.count() != 0) return null;
        while (self.range_index < o.id_ranges.items.len) {
            const range = o.id_ranges.items[self.range_index];
            const length = range.last - range.first + 1;
            const row = range.slot_base + @as(u32, @intCast(self.range_offset));
            const batch = o.bulkAt(row) orelse return null;
            const offset = row - batch.first_row;
            const limit = offset + @min(batch.ids.count - offset, @as(u32, @intCast(length - self.range_offset)));
            if (!batch.live) {
                self.advance(length, limit - offset);
                continue;
            }
            const span = batch.span(&o.arena, offset, limit);
            self.advance(length, span.count);
            return span.bytes;
        }
        return null;
    }
    fn nextAppended(self: *Cursor, layout: *const Layout) ?edit.Entry {
        const o = layout.overlay orelse return null;
        while (self.range_index < o.id_ranges.items.len) {
            const range = o.id_ranges.items[self.range_index];
            const row = range.slot_base + @as(u32, @intCast(self.range_offset));
            self.advance(range.last - range.first + 1, 1);
            const state = o.state(layout.base, row);
            if (state == .record) return state.record;
        }
        return null;
    }
    fn next(self: *Cursor, layout: *const Layout) !?[]const u8 {
        if (self.queued.len != 0) {
            const span = self.queued;
            self.queued = "";
            self.last_byte = span[span.len - 1];
            return span;
        }
        const owned = layout.base.store.owned;
        while (true) switch (self.phase) {
            .header_prefix => {
                self.phase = .base_run;
                if (layout.overlay) |overlay| {
                    if (overlay.header) |patch| {
                        self.phase = .header_body;
                        if (patch.start != 0) return self.emit(owned[0..patch.start]);
                    }
                }
            },
            .header_body => {
                const overlay = layout.overlay.?;
                const patch = overlay.header.?;
                self.source_offset = patch.end;
                self.phase = .base_run;
                const body = overlay.bytes(layout.base, patch.body);
                if (body.len != 0) return self.emit(body);
            },
            .base_run => {
                if (self.touched_index < layout.rows.len) {
                    const row = layout.rows[self.touched_index];
                    const start = layout.prefix + layout.base.store.recordStart(row);
                    self.phase = .touched;
                    if (start != self.source_offset) {
                        var run = owned[self.source_offset..start];
                        var deferred_indent: []const u8 = "";
                        // If the upcoming base record is deleted, defer any
                        // leading line indentation until a surviving record or
                        // comment actually appears on this line; if all records
                        // on the line are deleted, the indent is dropped too.
                        if (layout.overlay.?.state(layout.base, row) != .record) {
                            var trimmed = run.len;
                            while (trimmed > 0 and isHorizontalSpace(run[trimmed - 1])) trimmed -= 1;
                            const starts_line = if (trimmed > 0)
                                isLineEnd(run[trimmed - 1])
                            else
                                (self.last_byte == null or isLineEnd(self.last_byte.?));
                            if (starts_line and trimmed < run.len) {
                                deferred_indent = run[trimmed..];
                                run = run[0..trimmed];
                            }
                        }
                        if (run.len != 0) {
                            const out = self.emit(run);
                            if (deferred_indent.len != 0 and self.pending_indent.len == 0) {
                                self.pending_indent = deferred_indent;
                            }
                            return out;
                        }
                        if (deferred_indent.len != 0 and self.pending_indent.len == 0) {
                            self.pending_indent = deferred_indent;
                        }
                    }
                } else {
                    self.phase = if (layout.has_appends) .append_leading else .done;
                    if (self.source_offset != layout.append_at) return self.emit(owned[self.source_offset..layout.append_at]);
                }
            },
            .touched => {
                const row = layout.rows[self.touched_index];
                const state = layout.overlay.?.state(layout.base, row);
                const start = layout.prefix + layout.base.store.recordStart(row);
                const base_end = try statementEnd(layout.base.store.recordAt(row).?);
                const rec_end = start + base_end;
                self.touched_index += 1;
                self.phase = .base_run;
                if (state == .record) {
                    self.source_offset = rec_end;
                    const replacement = layout.overlay.?.bytes(layout.base, state.record);
                    // Typed edits can retain the base record's trailing trivia.
                    // The source cursor emits that trivia exactly once.
                    return self.emit(replacement[0..try statementEnd(replacement)]);
                }
                // Deleted base record: if it occupied its own line, skip its
                // trailing horizontal whitespace and line break so zero bytes
                // remain. Otherwise defer separation to `emit` only when the
                // joined boundary bytes could merge tokens (e.g. /* or ENDSEC).
                const boundary = if (row + 1 < layout.base.store.count())
                    layout.prefix + layout.base.store.recordStart(row + 1)
                else
                    layout.append_at;
                if (self.last_byte == null or isLineEnd(self.last_byte.?)) {
                    if (trailingLineEnd(owned[rec_end..boundary])) |line_end| {
                        self.pending_indent = "";
                        self.source_offset = rec_end + line_end;
                        self.deleted_gap = true;
                        continue;
                    }
                }
                self.source_offset = rec_end;
                self.deleted_gap = true;
            },
            .append_leading => {
                self.phase = .appended;
                self.pending_indent = "";
                if (self.last_byte == null or !isLineEnd(self.last_byte.?)) return self.emit(layout.newline);
            },
            .appended => {
                if (self.bulkSpan(layout)) |span| {
                    if (span.len != 0) return self.emit(span);
                }
                if (self.nextAppended(layout)) |entry| {
                    self.phase = .append_newline;
                    const appended = layout.overlay.?.bytes(layout.base, entry);
                    // Helper clones can carry the original record's trivia;
                    // it stays with that original, never with the clone.
                    return self.emit(appended[0..try statementEnd(appended)]);
                }
                self.phase = .trailing;
            },
            .append_newline => {
                self.phase = .appended;
                return self.emit(layout.newline);
            },
            .trailing => {
                self.phase = .done;
                if (layout.append_at != owned.len) return self.emit(owned[layout.append_at..]);
            },
            .done => return null,
        };
    }
};

/// Explicit full-result sink. The caller owns bytes; creating the result does
/// not acknowledge storage or alter dirty state. Call markSaved(result.token)
/// only after storage succeeds. All borrowed model lifetime rules still apply.
pub fn buffered(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay) !Buffered {
    const token: SaveToken = .{ .overlay = overlay, .revision = if (overlay) |o| o.revision else 0 };
    var layout = try Layout.init(allocator, base, overlay);
    defer layout.deinit(allocator);
    const bytes = try allocator.alloc(u8, @intCast(layout.length));
    errdefer allocator.free(bytes);
    var cursor: Cursor = .{};
    var offset: usize = 0;
    while (try cursor.next(&layout)) |span| {
        @memcpy(bytes[offset..][0..span.len], span);
        offset += span.len;
    }
    try token.check();
    return .{ .bytes = bytes, .token = token };
}

pub fn bufferedPinned(allocator: std.mem.Allocator, base: edit.Base, overlay_slot: *const ?*edit.EditOverlay) !Buffered {
    var result = try buffered(allocator, base, overlay_slot.*);
    result.token.overlay_slot = overlay_slot;
    return result;
}

/// One explicitly sized chunk plus 4 bytes per touched base row. No per-append
/// allocation. next() lends a chunk until accept(), cancel() or deinit(). Only
/// accept after successful consumption; final acceptance records the save point.
/// Mutations invalidate the save even if undo restores identical bytes. An open
/// transaction observed by next/accept permanently fails this writer, even if
/// later aborted unchanged; start a new save. Use initPinned for lazy overlays.
/// Calls are serialized with mutation; dispose before closing the borrowed model.
pub const Pull = struct {
    allocator: std.mem.Allocator,
    pin: SaveToken,
    storage_generation: u64,
    storage_invalidated: bool = false,
    layout: Layout,
    buffer: []u8,
    cursor: Cursor = .{},
    remaining: []const u8 = &.{},
    delivered: u64 = 0,
    status: enum { ready, pending, complete, cancelled, disposed, failed } = .ready,

    pub fn init(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay, chunk_size: usize) !Pull {
        if (chunk_size == 0) return error.InvalidChunkSize;
        var self = try initDelivery(allocator, base, overlay);
        errdefer self.deinit();
        self.buffer = try allocator.alloc(u8, @min(chunk_size, @as(usize, @intCast(self.layout.length))));
        return self;
    }
    /// Native delivery writes directly into the allocation owned by its chunk
    /// lease. The writer keeps only its cursor and borrowed source spans.
    pub fn initDelivery(allocator: std.mem.Allocator, base: edit.Base, overlay: ?*edit.EditOverlay) !Pull {
        return .{
            .allocator = allocator,
            .pin = .{ .overlay = overlay, .revision = if (overlay) |o| o.revision else 0 },
            .storage_generation = if (overlay) |o| o.storage_generation else 0,
            .layout = try Layout.init(allocator, base, overlay),
            .buffer = &.{},
        };
    }
    pub fn initPinned(allocator: std.mem.Allocator, base: edit.Base, overlay_slot: *const ?*edit.EditOverlay, chunk_size: usize) !Pull {
        var self = try init(allocator, base, overlay_slot.*, chunk_size);
        self.pin.overlay_slot = overlay_slot;
        return self;
    }
    /// Model-level clear revokes a pull even before an overlay is allocated.
    pub fn invalidateStorage(self: *Pull) void {
        self.storage_invalidated = true;
    }
    fn validate(self: *Pull) !void {
        switch (self.status) {
            .cancelled => return error.Cancelled,
            .disposed => return error.Disposed,
            .failed => return error.SaveFailed,
            else => {},
        }
        self.pin.check() catch |err| {
            self.status = .failed;
            return err;
        };
        if (self.storage_invalidated) {
            self.status = .failed;
            return error.StorageChanged;
        }
        if (self.pin.overlay) |overlay| {
            if (overlay.storage_generation != self.storage_generation) {
                self.status = .failed;
                return error.StorageChanged;
            }
        }
    }
    pub const State = enum(u32) { ready = 1, pending = 2, complete = 3, cancelled = 4, disposed = 5, failed = 6 };
    /// What the next call would find, without changing anything (M7 C2): a
    /// host asks whether its final acceptance landed. A moved revision or
    /// storage reads as failed. An open transaction is not a failure here;
    /// next/accept still refuse it.
    pub fn state(self: *const Pull) State {
        switch (self.status) {
            .ready, .pending => {},
            .complete => return .complete,
            .cancelled => return .cancelled,
            .disposed => return .disposed,
            .failed => return .failed,
        }
        self.pin.check() catch |err| if (err != error.TransactionActive) return .failed;
        if (self.storage_invalidated) return .failed;
        if (self.pin.overlay) |overlay| if (overlay.storage_generation != self.storage_generation) return .failed;
        return if (self.status == .pending) .pending else .ready;
    }
    pub fn next(self: *Pull) !?[]const u8 {
        return self.nextImpl(self.buffer, true);
    }
    pub fn nextDelivery(self: *Pull, destination: []u8) !?[]const u8 {
        return self.nextImpl(destination, false);
    }
    fn nextImpl(self: *Pull, destination: []u8, comptime acknowledge: bool) !?[]const u8 {
        if (self.status == .complete) return null;
        try self.validate();
        if (self.status == .pending) return error.ChunkPending;
        // Zero-copy fast path for Pull.next(): lend contiguous base or bulk runs
        // directly out of immutable linear memory instead of staging through buffer.
        if (acknowledge and destination.len != 0) {
            if (self.remaining.len >= destination.len) {
                const chunk = self.remaining[0..destination.len];
                self.remaining = self.remaining[destination.len..];
                self.delivered += chunk.len;
                self.status = .pending;
                return chunk;
            }
            if (self.remaining.len == 0) {
                if (try self.cursor.next(&self.layout)) |span| {
                    if (span.len >= destination.len) {
                        const chunk = span[0..destination.len];
                        self.remaining = span[destination.len..];
                        self.delivered += chunk.len;
                        self.status = .pending;
                        return chunk;
                    }
                    self.remaining = span;
                } else {
                    try markSaved(self.pin);
                    self.status = .complete;
                    return null;
                }
            }
        }
        var source: SaveSpans = .{ .cursor = &self.cursor, .layout = &self.layout };
        const used = (try copySpans(&source, &self.remaining, destination)).len;
        if (used == 0) {
            if (acknowledge) {
                try markSaved(self.pin);
                self.status = .complete;
                return null;
            }
            if (self.layout.length != 0) return error.SaveFailed;
        }
        self.delivered += used;
        self.status = .pending;
        return destination[0..used];
    }
    pub fn accept(self: *Pull) !void {
        try self.acceptImpl(true);
    }
    /// Native receipts acknowledge persistence separately from delivery.
    pub fn acceptDelivery(self: *Pull) !void {
        try self.acceptImpl(false);
    }
    fn acceptImpl(self: *Pull, comptime acknowledge: bool) !void {
        try self.validate();
        if (self.status != .pending) return error.NoPendingChunk;
        if (self.delivered == self.layout.length) {
            if (acknowledge) try markSaved(self.pin);
            self.status = .complete;
        } else self.status = .ready;
    }
    fn release(self: *Pull) void {
        self.layout.deinit(self.allocator);
        self.allocator.free(self.buffer);
        self.buffer = &.{};
        self.remaining = &.{};
    }
    pub fn cancel(self: *Pull) void {
        if (self.status == .disposed or self.status == .cancelled or self.status == .complete) return;
        self.release();
        self.status = .cancelled;
    }
    pub fn deinit(self: *Pull) void {
        if (self.status == .disposed) return;
        self.release();
        self.status = .disposed;
    }
};

/// Deliver one bounded chunk from a cursor that lends immutable byte runs.
/// Used by both save and transform delivery, with separate acknowledgement.
pub fn copySpans(cursor: anytype, remaining: *[]const u8, destination: []u8) ![]const u8 {
    var used: usize = 0;
    while (used < destination.len) {
        if (remaining.len == 0) remaining.* = (try cursor.next()) orelse break;
        const count = @min(destination.len - used, remaining.len);
        @memcpy(destination[used..][0..count], remaining.*[0..count]);
        remaining.* = remaining.*[count..];
        used += count;
    }
    return destination[0..used];
}

const SaveSpans = struct {
    cursor: *Cursor,
    layout: *const Layout,

    fn next(self: SaveSpans) !?[]const u8 {
        return self.cursor.next(self.layout);
    }
};

pub const RecordChoice = union(enum) { keep, drop, replace: []const u8 };

/// Stream record selection over a frozen input. Runs of unchanged base
/// records borrow the source directly, while appends and changed attributes
/// lend their own spans. The committed header and original tail are reused.
pub const Filtered = struct {
    const Mask = std.DynamicBitSetUnmanaged;
    rows: cold_host.pin.Rows,
    header: cold_host.pin.Header,
    retained: Mask,
    unchanged: Mask,
    context: *const anyopaque,
    choice: *const fn (*const anyopaque, u32) RecordChoice,
    phase: enum { header, prefix, data, trailing, done } = .header,
    header_span: usize = 0,
    pending: []const u8 = "",
    pending_newline: bool = false,
    at_line_start: bool = false,
    /// Indentation after the last emitted line break. It belongs to the next
    /// source record, so it is written only before a record that is kept.
    indent: []const u8 = "",
    /// A span to return on the next call, after a held indent.
    queued: []const u8 = "",
    cancellation: ?cold_host.parser_record_store.RecordStore.Cancellation,
    /// Emit an empty span immediately before the epilogue to let an outer
    /// cursor insert additional DATA statements.
    pause_before_tail: bool = false,

    pub fn init(
        borrow: *const cold_host.pin.Borrow,
        retained: Mask,
        unchanged: Mask,
        context: *const anyopaque,
        choice: *const fn (*const anyopaque, u32) RecordChoice,
        cancellation: ?cold_host.parser_record_store.RecordStore.Cancellation,
    ) !Filtered {
        return .{
            .rows = borrow.rows(),
            .header = try borrow.header(),
            .retained = retained,
            .unchanged = unchanged,
            .context = context,
            .choice = choice,
            .cancellation = cancellation,
        };
    }

    fn runEnd(mask: Mask, start: u32, limit: u32, comptime matching: bool) u32 {
        const width = @bitSizeOf(Mask.MaskInt);
        var word = start / width;
        var skip: std.math.Log2Int(Mask.MaskInt) = @truncate(start % width);
        while (word * width < limit) : (word += 1) {
            const hits = (if (matching) ~mask.masks[word] else mask.masks[word]) >> skip;
            if (hits != 0) return @min(limit, word * width + @as(u32, skip) + @ctz(hits));
            skip = 0;
        }
        return limit;
    }

    fn advanceBase(self: *Filtered, end: u32) !void {
        self.rows.scanned += end - self.rows.slot;
        self.rows.slot = end;
        try self.rows.borrow.check();
        if (self.cancellation) |cancel| try cancel.check();
    }

    pub fn next(self: *Filtered) !?[]const u8 {
        return self.nextWithin(null);
    }

    pub fn nextWithin(self: *Filtered, scan_limit: ?u64) !?[]const u8 {
        const borrow = self.rows.borrow;
        const store = borrow.reader().file;
        const bom = store.owned.len - store.source.len;
        const committed_header_end = try self.headerEndOfSource(bom);
        while (true) switch (self.phase) {
            .header => {
                if (self.header_span == self.header.spans.len) {
                    self.phase = .prefix;
                    continue;
                }
                const span = self.header.spans[self.header_span];
                self.header_span += 1;
                if (span.len != 0) return span;
            },
            .prefix => {
                self.phase = .data;
                const end = if (store.count() == 0)
                    committed_header_end + try statementEnd(store.source[committed_header_end..])
                else
                    store.recordStart(0);
                if (end > committed_header_end) return self.dataSpan(store.source[committed_header_end..end]);
            },
            .data => {
                if (self.queued.len != 0) {
                    const bytes = self.queued;
                    self.queued = "";
                    return bytes;
                }
                if (self.pending.len != 0) {
                    const bytes = self.pending;
                    self.pending = "";
                    return self.dataSpan(bytes);
                }
                if (self.pending_newline) {
                    self.pending_newline = false;
                    return self.dataSpan(self.newline());
                }
                const start = self.rows.slot;
                if (scan_limit) |limit| if (self.rows.scanned >= limit) return error.ScanBudget;
                if (start < store.count()) {
                    const available = if (scan_limit) |limit| limit - self.rows.scanned else 4096;
                    const limit = @min(@as(u32, @intCast(store.count())), start +| @as(u32, @intCast(@min(available, 4096))));
                    if (!self.retained.isSet(start)) {
                        try self.advanceBase(runEnd(self.retained, start, limit, false));
                        continue;
                    }
                    if (self.unchanged.isSet(start)) {
                        const end = runEnd(self.unchanged, start, limit, true);
                        try self.advanceBase(end);
                        return self.recordSpan(store.source[store.recordStart(start)..store.recordStart(end)], start);
                    }
                }
                const row = (try self.rows.nextWithin(scan_limit)) orelse {
                    self.phase = .trailing;
                    if (self.pause_before_tail) return "";
                    continue;
                };
                if (self.rows.scanned & 1023 == 0) if (self.cancellation) |cancel| try cancel.check();
                const choice = self.choice(self.context, row.slot);
                if (choice == .drop) continue;
                const bytes = if (choice == .replace) choice.replace else borrow.record(row);
                if (row.slot < store.count()) {
                    const original = store.recordAt(row.slot).?;
                    self.pending = original[try statementEnd(original)..];
                    return self.recordSpan(bytes[0..try statementEnd(bytes)], row.slot);
                }
                self.pending_newline = true;
                return self.recordSpan(bytes[0..try statementEnd(bytes)], row.slot);
            },
            .trailing => {
                self.phase = .done;
                const end = if (store.count() == 0)
                    committed_header_end + try statementEnd(store.source[committed_header_end..])
                else
                    store.recordStart(store.count());
                const tail = store.source[end..];
                const held = self.indent;
                self.indent = "";
                if (store.count() != 0 and !self.retained.isSet(store.count() - 1) and self.at_line_start) {
                    // The retained run already supplied a line separator, and
                    // the held indentation belonged to a dropped record. Skip
                    // the dropped record's separator; leave epilogue comments
                    // and their indentation intact.
                    const trivia_len = tail.len - std.mem.trimStart(u8, tail, " \t\r\n").len;
                    if (firstLineEnd(tail[0..trivia_len])) |after| return tail[after..];
                    return tail;
                }
                if (held.len != 0) {
                    self.queued = tail;
                    return held;
                }
                return tail;
            },
            .done => {
                if (self.queued.len == 0) return null;
                const bytes = self.queued;
                self.queued = "";
                return bytes;
            },
        };
    }

    fn isLineEnd(byte: u8) bool {
        return byte == '\n' or byte == '\r';
    }

    /// Offset just past the first line terminator (LF, CRLF or CR).
    fn firstLineEnd(trivia: []const u8) ?usize {
        const at = std.mem.indexOfAny(u8, trivia, "\r\n") orelse return null;
        if (trivia[at] == '\r' and at + 1 < trivia.len and trivia[at + 1] == '\n') return at + 2;
        return at + 1;
    }

    fn dataSpan(self: *Filtered, span: []const u8) []const u8 {
        const text = std.mem.trimEnd(u8, span, " \t");
        if (text.len == 0) return span;
        self.at_line_start = isLineEnd(text[text.len - 1]);
        if (!self.at_line_start) return span;
        // Hold the indentation after the line break for the next kept record.
        self.indent = span[text.len..];
        return text;
    }

    /// A span that starts with kept source record `slot` (or a new record
    /// when `slot` is past the source). Write its indentation first. At the
    /// start of an output line, a source record uses its own source
    /// indentation, or none if it does not start a line in the source; a new
    /// record uses the held one. Mid-line, the held indentation is kept.
    fn recordSpan(self: *Filtered, span: []const u8, slot: u32) []const u8 {
        var before = self.indent;
        self.indent = "";
        const store = self.rows.borrow.reader().file;
        if (self.at_line_start and slot < store.count()) {
            const at = store.recordStart(slot);
            var i = at;
            while (i > 0 and (store.source[i - 1] == ' ' or store.source[i - 1] == '\t')) i -= 1;
            // A record that does not start a line in the source (it followed
            // dropped records on the same line) gets no indentation: the
            // held indent belonged to the first dropped record.
            before = if (i == 0 or isLineEnd(store.source[i - 1])) store.source[i..at] else "";
        }
        const out = self.dataSpan(span);
        if (before.len == 0) return out;
        self.queued = out;
        return before;
    }

    fn headerEndOfSource(self: *const Filtered, bom: usize) !usize {
        // The last header span always ends at the original header boundary.
        const store = self.rows.borrow.reader().file;
        const end = if (self.header.spans[2].len > 0) self.header.spans[2] else self.header.spans[0];
        return @intFromPtr(end.ptr) + end.len - @intFromPtr(store.owned.ptr) - bom;
    }

    pub fn newline(self: *const Filtered) []const u8 {
        const source = self.rows.borrow.reader().file.source;
        const first = std.mem.indexOfScalar(u8, source, '\n') orelse return "\n";
        return if (first > 0 and source[first - 1] == '\r') "\r\n" else "\n";
    }
};
