//! Compact STEP entity index for memory-constrained hosts.
//!
//! Owns the source once and stores roughly 10–12 bytes per entity after schema
//! binding: record starts (end derived from the next start), schema type IDs,
//! and adaptive Express IDs. Attributes are sliced from the source on demand.
//!
//! Schema binding is optional so this file stays inside the parser module
//! boundary used by the Python C ABI.

const std = @import("std");
const fast_hash = @import("../fast_hash.zig");
const character_decoder = @import("character_decoder.zig");
const step_binary = @import("step_binary.zig");
const step_string = @import("step_string.zig");
const step_tokenizer = @import("step_tokenizer.zig");
const Header_ = @import("header.zig");
const parse_error = @import("error.zig");
const step_fixture = @import("../testing/step_fixture.zig");
const schema_registry = @import("../schema/registry.zig");

const initial_calibration_records: usize = 4096;
const max_reservation_multiplier: usize = 64;

pub const ExpressIdColumn = union(enum) {
    u32: []u32,
    u64: []u64,

    pub fn len(self: ExpressIdColumn) usize {
        return switch (self) {
            .u32 => |ids| ids.len,
            .u64 => |ids| ids.len,
        };
    }

    pub fn at(self: ExpressIdColumn, index: usize) u64 {
        return switch (self) {
            .u32 => |ids| ids[index],
            .u64 => |ids| ids[index],
        };
    }

    pub fn deinit(self: *ExpressIdColumn, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .u32 => |ids| allocator.free(ids),
            .u64 => |ids| allocator.free(ids),
        }
        self.* = .{ .u32 = &.{} };
    }
};

/// Ordinary IFC IDs fit in u32. Build that representation directly and widen
/// only when the input requires it, avoiding a temporary full u64 column.
const IdBuilder = union(enum) {
    narrow: std.ArrayListUnmanaged(u32),
    wide: std.ArrayListUnmanaged(u64),

    fn deinit(self: *IdBuilder, allocator: std.mem.Allocator) void {
        switch (self.*) {
            inline else => |*ids| ids.deinit(allocator),
        }
    }

    fn append(self: *IdBuilder, allocator: std.mem.Allocator, id: u64) !void {
        switch (self.*) {
            .wide => |*ids| try ids.append(allocator, id),
            .narrow => |*ids| {
                if (id <= std.math.maxInt(u32)) {
                    try ids.append(allocator, @intCast(id));
                    return;
                }
                var wide: std.ArrayListUnmanaged(u64) = .empty;
                errdefer wide.deinit(allocator);
                try wide.ensureTotalCapacity(allocator, ids.items.len + 1);
                for (ids.items) |small| wide.appendAssumeCapacity(small);
                wide.appendAssumeCapacity(id);
                ids.deinit(allocator);
                self.* = .{ .wide = wide };
            },
        }
    }

    fn reserve(self: *IdBuilder, allocator: std.mem.Allocator, capacity: usize) !void {
        switch (self.*) {
            inline else => |*ids| try ids.ensureTotalCapacityPrecise(allocator, capacity),
        }
    }

    fn finish(self: *IdBuilder, allocator: std.mem.Allocator) !ExpressIdColumn {
        return switch (self.*) {
            .narrow => |*ids| .{ .u32 = try ids.toOwnedSlice(allocator) },
            .wide => |*ids| .{ .u64 = try ids.toOwnedSlice(allocator) },
        };
    }
};

/// Maps a STEP type token onto a dense type ID space (generated schema or local).
/// When used to bind a RecordStore, `context` and the data returned by
/// `entityName` must remain valid for the lifetime of that store.
pub const TypeLookup = struct {
    context: *const anyopaque,
    entityIndex: *const fn (context: *const anyopaque, name: []const u8) ?u16,
    entityCount: u16,
    entityName: *const fn (context: *const anyopaque, type_id: u16) []const u8,
};

/// Supported canonical schema names surfaced in user-facing schema diagnostics.
pub const known_schemas_list = "IFC2X3, IFC4, IFC4X3_ADD2";

/// Optional stack-allocated diagnostic detail populated on open failures
/// before an owned source buffer is released.
pub const OpenErrorDetail = struct {
    buf: [384]u8 = undefined,
    len: usize = 0,
    bom_len: usize = 0,

    /// The scanners work on the suffix after the BOM. Count physical lines
    /// only on failure, before the source is released. Never copy a record.
    pub noinline fn at(self: *OpenErrorDetail, source: []const u8, pos: usize, id: ?u64, err: anyerror, reason: []const u8) void {
        var line: u64 = 1;
        for (source[0..pos], 0..) |c, i| {
            if (c == '\r' or (c == '\n' and (i == 0 or source[i - 1] != '\r'))) line += 1;
        }
        var record: [24]u8 = undefined;
        const label = if (id) |n| std.fmt.bufPrint(&record, ", #{d}", .{n}) catch unreachable else "";
        self.set("{s} at line {d}, byte offset {d}{s}: {s}", .{ @errorName(err), line, pos + self.bom_len, label, reason });
    }

    fn escape(self: *OpenErrorDetail, source: []const u8, payload: []const u8, id: ?u64, err: anyerror) void {
        const start = @intFromPtr(payload.ptr) - @intFromPtr(source.ptr);
        const offset = step_string.failureOffset(payload) orelse return;
        self.escapeAt(source, start + offset, start + payload.len, id, err);
    }

    fn escapeAt(self: *OpenErrorDetail, source: []const u8, pos: usize, end: usize, id: ?u64, err: anyerror) void {
        var scratch: [96]u8 = undefined;
        const rest = std.mem.trimStart(u8, source[pos + 1 .. end], "\r\n");
        const reason = if (rest.len == 0) "incomplete STEP string escape" else switch (rest[0]) {
            'X' => "malformed hexadecimal STEP escape (expected hex digits and a valid terminator)",
            'P', 'S', 'N', 'F' => "malformed STEP string directive",
            else => if (std.ascii.isAlphabetic(rest[0]))
                std.fmt.bufPrint(&scratch, "\\{c} is not a STEP escape (use \\\\ for a literal backslash)", .{rest[0]}) catch unreachable
            else
                "malformed STEP string escape",
        };
        self.at(source, pos, id, err, reason);
    }

    pub fn slice(self: *const OpenErrorDetail) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }

    pub fn set(self: *OpenErrorDetail, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.bufPrint(&self.buf, fmt, args) catch return;
        self.len = msg.len;
    }

    pub fn setUnsupportedSchema(self: *OpenErrorDetail, schema_name: []const u8) void {
        var sanitized_buf: [260]u8 = undefined;
        const shown = sanitizeSchemaName(&sanitized_buf, schema_name);
        self.set("unknown schema '{s}'; known: {s}", .{
            shown,
            known_schemas_list,
        });
    }
};

/// Truncate `text` to at most `max_bytes` on a UTF-8 codepoint boundary.
pub fn truncateUtf8(text: []const u8, max_bytes: usize) []const u8 {
    var end = @min(text.len, max_bytes);
    while (end > 0 and end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// Truncate `schema_name` to 64 bytes on a UTF-8 boundary (appending `"..."` if
/// shortened) and escape embedded NUL (`\x00`) bytes as literal `\x00` so C ABI
/// NUL-terminated error messages never truncate prematurely.
pub fn sanitizeSchemaName(out: *[260]u8, schema_name: []const u8) []const u8 {
    const prefix = truncateUtf8(schema_name, 64);
    var oi: usize = 0;
    for (prefix) |b| {
        if (b == 0) {
            @memcpy(out[oi..][0..4], "\\x00");
            oi += 4;
        } else {
            out[oi] = b;
            oi += 1;
        }
    }
    if (prefix.len < schema_name.len) {
        @memcpy(out[oi..][0..3], "...");
        oi += 3;
    }
    return out[0..oi];
}

/// A record with a value that the parser refuses.
pub const Unreadable = struct { row: u32, reason: parse_error.Error };

pub const RecordStore = struct {
    allocator: std.mem.Allocator,
    /// Whether `owned` was allocated by `allocator` and must be returned to it.
    /// A Compare store owns its source region itself.
    owns_source_allocation: bool = true,
    /// Original allocation; may be wider than `source` when a UTF-8 BOM was stripped.
    owned: []u8,
    source: []u8,
    /// `count + 1` entries: starts[i]..starts[i + 1] is record i (may include
    /// interstitial whitespace before the next `#`).
    record_starts: []u32,
    express_ids: ExpressIdColumn,
    /// Type IDs — local until `bindTypes`, then generated schema IDs.
    type_ids: []u16,
    /// Exact instance counts indexed by the active type-ID space.
    type_counts: []u32,
    /// Type IDs that occur in this file, in first-seen order.
    present_types: []u16,
    /// Largest Express ID observed while building the record index.
    max_express_id: u64,
    /// Borrowed type-name views into `source`. Empty after `bindTypes`.
    local_type_names: [][]const u8 = &.{},
    type_name_fn: ?*const fn (context: *const anyopaque, type_id: u16) []const u8 = null,
    type_name_ctx: *const anyopaque = undefined,
    schema_start: u32 = 0,
    schema_len: u32 = 0,
    decoded_schema_name: ?step_string.OwnedPayload = null,
    /// Longest quoted payload encountered while indexing entity records.
    /// Includes encoded STEP escapes, so it is a safe upper bound for decoded text.
    longest_string_span: usize = 0,
    /// Largest decoded binary scratch span required by any entity record.
    longest_binary_span: usize = 0,
    /// Materialized u64 Express-ID column for ABI spans when storage is u32.
    express_ids_u64: ?[]u64 = null,
    /// Set once, by the first projection or scan that checked every record.
    unreadable: std.atomic.Value(?*const Found) = .init(null),

    const Found = struct { items: []const Unreadable };

    /// Keeps the outcome of a check of every record. The first one stays.
    pub fn keepUnreadable(self: *const RecordStore, found: []const Unreadable) error{OutOfMemory}![]const Unreadable {
        const slot = &@constCast(self).unreadable;
        if (slot.load(.acquire)) |kept| return kept.items;
        const made = try self.allocator.create(Found);
        errdefer self.allocator.destroy(made);
        made.* = .{ .items = try self.allocator.dupe(Unreadable, found) };
        const kept = slot.cmpxchgStrong(null, made, .acq_rel, .acquire) orelse return made.items;
        self.allocator.free(made.items);
        self.allocator.destroy(made);
        return kept.?.items;
    }

    const Record = struct {
        id: u64,
        start: u32,
        end: u32,
        type_name: []const u8,
    };

    pub fn initOwned(allocator: std.mem.Allocator, owned_source: []u8) !RecordStore {
        return initOwnedWithLookup(allocator, owned_source, null);
    }

    pub fn initOwnedWithLookup(
        allocator: std.mem.Allocator,
        owned_source: []u8,
        lookup: ?TypeLookup,
    ) !RecordStore {
        return initWithLookup(allocator, owned_source, lookup, true, .plain, null, null);
    }

    pub const Cancellation = struct {
        context: *const anyopaque,
        requested: *const fn (*const anyopaque) bool,

        pub fn check(self: Cancellation) error{Cancelled}!void {
            if (self.requested(self.context)) return error.Cancelled;
        }
    };

    /// Native edit admission. The owned source transfers even on failure.
    pub fn initEditable(
        allocator: std.mem.Allocator,
        owned_source: []u8,
        lookup: TypeLookup,
        cancellation: ?Cancellation,
    ) !RecordStore {
        return initEditIndex(allocator, owned_source, lookup, true, true, cancellation, null);
    }

    /// Native edit attach (M5 PR 5): index another owner's retained source
    /// without copying it. The caller keeps the bytes alive and unchanged
    /// until `deinit`, which never frees them.
    pub fn initEditableBorrowed(
        allocator: std.mem.Allocator,
        source: []u8,
        lookup: TypeLookup,
        cancellation: ?Cancellation,
    ) !RecordStore {
        return initEditIndex(allocator, source, lookup, false, true, cancellation, null);
    }

    /// Index source bytes that the caller releases after `deinit` (used by WASM compare).
    pub fn initAdoptedWithLookup(
        allocator: std.mem.Allocator,
        owned_source: []u8,
        lookup: ?TypeLookup,
    ) !RecordStore {
        return initWithLookup(allocator, owned_source, lookup, false, .wasm, null, null);
    }

    /// Native file handles. Refuses the structural damage that the eager parser
    /// refuses: text between records, a record without its argument list or its
    /// semicolon, a second DATA section. Types stay local until
    /// `bindReaderTypes`. The owned source transfers even on failure.
    pub fn initReader(allocator: std.mem.Allocator, owned_source: []u8) !RecordStore {
        return initReaderWithDetail(allocator, owned_source, null);
    }

    pub fn initReaderWithDetail(allocator: std.mem.Allocator, owned_source: []u8, detail: ?*OpenErrorDetail) !RecordStore {
        return initWithLookup(allocator, owned_source, null, true, .reader, null, detail);
    }

    const OpaqueFailure = struct {
        pos: usize,
        consumed: usize,
        id: ?u64,
        expected: []const u8,
        problem: ?step_tokenizer.Tokenizer.Problem,

        fn report(f: OpaqueFailure, d: *OpenErrorDetail, source: []const u8, err: anyerror) void {
            var buf: [128]u8 = undefined;
            const reason = switch (err) {
                error.ComplexEntityNotEditable => "complex entity instance cannot be edited",
                error.ValueOutOfRange => parse_error.describe(error.ValueOutOfRange),
                error.NestingLimit => parse_error.describe(error.NestingLimit),
                error.MalformedToken, error.UnexpectedEof, error.UnsupportedFeature => if (f.problem) |problem| switch (problem) {
                    .escape => return d.escapeAt(source, f.pos, f.consumed - 1, f.id, err),
                    .comment => "unexpected end of file, expected '*/'",
                    .digits => "expected a decimal STEP id after '#'",
                    .string => "unexpected end of file, expected a closing apostrophe",
                    .binary => if (err == error.UnexpectedEof) "unexpected end of file in binary literal" else "malformed STEP binary literal",
                } else if (f.pos == source.len)
                    std.fmt.bufPrint(&buf, "unexpected end of file, {s}", .{f.expected}) catch unreachable
                else
                    f.expected,
                else => return,
            };
            d.at(source, f.pos, f.id, err, reason);
        }
    };

    /// Discover extension types using the strict parameter grammar, then build
    /// the usual record index with the complete type table and original bytes.
    pub fn indexOpaqueSource(allocator: std.mem.Allocator, owned: []u8, lookup: TypeLookup, comptime editable: bool, cancellation: ?Cancellation) !RecordStore {
        var failure: ?OpaqueFailure = null;
        return indexOpaqueWithDetail(allocator, owned, lookup, editable, cancellation, null, &failure);
    }

    noinline fn indexOpaqueWithDetail(allocator: std.mem.Allocator, owned: []u8, lookup: TypeLookup, comptime editable: bool, cancellation: ?Cancellation, detail: ?*OpenErrorDetail, failure: *?OpaqueFailure) !RecordStore {
        @branchHint(.cold);
        var bytes = owned;
        const source = stripBomInPlace(&bytes);
        const locations = try exchangeLocations(source, null);
        var tokens = step_tokenizer.Tokenizer.initStrict(source[locations.data_start..]);
        var spellings: OpaqueTypes = .empty;
        defer spellings.deinit(allocator);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(allocator);
        var row: usize = 0;
        while (true) : (row += 1) {
            if (cancellation) |token| if (row & 1023 == 0) try token.check();
            var expected: []const u8 = "expected a STEP record or ENDSEC;";
            var digits: ?[]const u8 = null;
            errdefer failure.* = .{
                .pos = locations.data_start + tokens.diagnostic_pos,
                .consumed = locations.data_start + tokens.pos,
                .problem = tokens.problem,
                .expected = expected,
                .id = if (digits) |text| step_tokenizer.parseU64Decimal(text) else null,
            };
            const head = try tokens.next();
            if (head == .keyword and std.ascii.eqlIgnoreCase(head.keyword, "ENDSEC")) break;
            if (head != .ref_) return error.MalformedToken;
            digits = head.ref_;
            expected = "expected '=' after STEP id";
            if (try tokens.next() != .equals) return error.MalformedToken;
            expected = "expected an entity type after '='";
            const kind = try tokens.next();
            if (kind == .l_paren) return error.ComplexEntityNotEditable;
            if (kind != .keyword or step_tokenizer.isExchangeMarker(kind.keyword)) return error.MalformedToken;
            if (lookup.entityIndex(lookup.context, kind.keyword) == null) {
                // The key hashes and compares ASCII-folded spellings. Keep the
                // first spelling as a borrowed display name.
                const entry = try spellings.getOrPut(allocator, kind.keyword);
                if (!entry.found_existing) {
                    const id = @as(usize, lookup.entityCount) + names.items.len;
                    if (id >= std.math.maxInt(u16)) return error.TooManyTypes;
                    entry.value_ptr.* = @intCast(id);
                    try names.append(allocator, kind.keyword);
                }
            }
            expected = "expected '(' after entity type";
            if (try tokens.next() != .l_paren) return error.MalformedToken;
            expected = "expected a valid STEP parameter list";
            try @import("entity_instance.zig").validateParameterList(&tokens, 0);
            expected = "expected ';' to end the record";
            if (try tokens.next() != .semicolon) return error.MalformedToken;
        }
        if (names.items.len == 0) return error.UnknownEntityType;

        const registry = try allocator.create(OpaqueNames);
        errdefer allocator.destroy(registry);
        registry.* = .{ .lookup = lookup, .names = try names.toOwnedSlice(allocator) };
        errdefer allocator.free(registry.names);
        const extended: ExtendedLookup = .{ .schema = lookup, .spellings = &spellings };
        var store = try initWithLookup(allocator, owned, .{
            .context = &extended,
            .entityIndex = ExtendedLookup.index,
            .entityCount = @intCast(@as(usize, lookup.entityCount) + registry.names.len),
            .entityName = OpaqueNames.resolve,
        }, false, if (editable) .editable else .wasm, cancellation, detail);
        store.type_name_ctx = registry;
        store.local_type_names = registry.names;
        return store;
    }

    pub fn initOwnedWithExtensions(allocator: std.mem.Allocator, source: []u8, lookup: TypeLookup) !RecordStore {
        return initEditIndex(allocator, source, lookup, true, false, null, null);
    }

    pub fn initEditIndex(allocator: std.mem.Allocator, source: []u8, lookup: TypeLookup, owns: bool, comptime editable: bool, cancellation: ?Cancellation, detail: ?*OpenErrorDetail) !RecordStore {
        errdefer if (owns) allocator.free(source);
        var store = initWithLookup(allocator, source, lookup, false, if (editable) .editable else .wasm, cancellation, detail) catch |err| reindex: {
            if (err != error.UnknownEntityType) return err;
            var failure: ?OpaqueFailure = null;
            break :reindex indexOpaqueWithDetail(allocator, source, lookup, editable, cancellation, detail, &failure) catch |cause| {
                if (failure) |f| if (detail) |d| f.report(d, source[d.bom_len..], cause);
                return cause;
            };
        };
        store.owns_source_allocation = owns;
        return store;
    }

    const Use = enum { plain, wasm, editable, reader };

    fn initWithLookup(
        allocator: std.mem.Allocator,
        owned_source: []u8,
        lookup: ?TypeLookup,
        owns_source_allocation: bool,
        comptime use: Use,
        cancellation: ?Cancellation,
        detail: ?*OpenErrorDetail,
    ) !RecordStore {
        var owned = owned_source;
        errdefer if (owns_source_allocation) allocator.free(owned);

        const source = stripBomInPlace(&owned);
        if (detail) |d| d.bom_len = owned.len - source.len;
        const locations = try exchangeLocations(source, detail);
        if (locations.schema_start > std.math.maxInt(u32) or
            locations.data_start > std.math.maxInt(u32) or
            locations.schema_len > std.math.maxInt(u32)) return error.OffsetOutOfRange;
        const schema_start: u32 = @intCast(locations.schema_start);
        const schema_len: u32 = @intCast(locations.schema_len);
        const raw = source[locations.schema_start .. locations.schema_start + locations.schema_len];
        const decoded_schema_name = step_string.decodeOwnedIfNeeded(allocator, raw) catch |err| {
            if (err != error.OutOfMemory) if (detail) |d| d.escape(source, raw, null, err);
            return err;
        };
        errdefer if (decoded_schema_name) |name| name.deinit(allocator);
        const data_start = locations.data_start;

        const type_cache_cap: usize = if (lookup) |l|
            @as(usize, l.entityCount) * 4
        else
            std.math.maxInt(usize);

        const initial_type_capacity: usize = if (lookup) |l| l.entityCount else 64;
        const initial_type_counts = try allocator.alloc(u32, initial_type_capacity);
        @memset(initial_type_counts, 0);

        const ScanState = struct {
            allocator: std.mem.Allocator,
            source: []const u8,
            lookup: ?TypeLookup,
            cancellation: ?Cancellation,
            type_cache_cap: usize,
            detail: ?*OpenErrorDetail,
            starts: std.ArrayListUnmanaged(u32) = .empty,
            ids: IdBuilder = .{ .narrow = .empty },
            type_ids: std.ArrayListUnmanaged(u16) = .empty,
            present_types: std.ArrayListUnmanaged(u16) = .empty,
            local_names: std.ArrayListUnmanaged([]const u8) = .empty,
            type_cache: std.HashMapUnmanaged([]const u8, u16, fast_hash.SliceContext, 80) = .empty,
            type_counts: []u32,
            first_start: u32 = 0,
            next_calibration: usize = initial_calibration_records,
            max_id: u64 = 0,
            longest_string_span: usize = 0,
            longest_binary_span: usize = 0,
            pos: usize,
            last_end: u32,
            last_type_name: []const u8 = &.{},
            last_type_id: u16 = 0,

            fn deinitOnError(s: *@This()) void {
                s.type_cache.deinit(s.allocator);
                s.allocator.free(s.type_counts);
                s.local_names.deinit(s.allocator);
                s.present_types.deinit(s.allocator);
                s.type_ids.deinit(s.allocator);
                s.ids.deinit(s.allocator);
                s.starts.deinit(s.allocator);
            }

            // Chunk into bounded noinline activations so V8 tiers this hot loop
            // up from Liftoff to TurboFan within a single large file open.
            noinline fn scanChunk(s: *@This()) !bool {
                var remaining: usize = 4096;
                while (remaining > 0) : (remaining -= 1) {
                    const record = (try nextRecord(use != .plain, s.source, &s.pos, &s.longest_string_span, &s.longest_binary_span, s.detail)) orelse return false;
                    if (use == .editable) {
                        if (record.type_name.len == 0) {
                            if (s.detail) |d| d.at(s.source, record.start, record.id, error.ComplexEntityNotEditable, "complex entity instance cannot be edited");
                            return error.ComplexEntityNotEditable;
                        }
                        if (s.cancellation) |token| {
                            if (s.starts.items.len & 1023 == 0) try token.check();
                        }
                    }
                    const type_id: u16 = blk: {
                        if (s.last_type_name.len != 0 and std.mem.eql(u8, record.type_name, s.last_type_name)) {
                            break :blk s.last_type_id;
                        }
                        const resolved: u16 = resolved_blk: {
                            if (s.type_cache.get(record.type_name)) |id| break :resolved_blk id;
                            const id = if (s.lookup) |l|
                                l.entityIndex(l.context, record.type_name) orelse
                                    return error.UnknownEntityType
                            else
                                try registerLocalType(s.allocator, record.type_name, &s.local_names, &s.type_counts);
                            if (s.type_cache.count() < s.type_cache_cap) {
                                try s.type_cache.put(s.allocator, record.type_name, id);
                            }
                            break :resolved_blk id;
                        };
                        s.last_type_name = record.type_name;
                        s.last_type_id = resolved;
                        break :blk resolved;
                    };

                    if (type_id >= s.type_counts.len) return error.UnknownEntityType;
                    if (s.type_counts[type_id] == 0) {
                        try s.present_types.append(s.allocator, type_id);
                    }
                    s.type_counts[type_id] += 1;
                    s.max_id = @max(s.max_id, record.id);
                    try s.starts.append(s.allocator, record.start);
                    try s.ids.append(s.allocator, record.id);
                    try s.type_ids.append(s.allocator, type_id);
                    s.last_end = record.end;

                    if (s.starts.items.len == 1) {
                        s.first_start = record.start;
                    } else if (s.starts.items.len == s.next_calibration) {
                        const indexed = s.starts.items.len;
                        const estimate = estimatedRecordCapacity(
                            indexed,
                            record.end - s.first_start,
                            s.source.len - @as(usize, record.end),
                        );
                        if (estimate > indexed) {
                            reserve: {
                                s.type_ids.ensureTotalCapacityPrecise(s.allocator, estimate) catch break :reserve;
                                s.starts.ensureTotalCapacityPrecise(s.allocator, estimate + 1) catch break :reserve;
                                s.ids.reserve(s.allocator, estimate) catch break :reserve;
                            }
                        }
                        s.next_calibration = @max(estimate, indexed + 1);
                    }
                }
                return true;
            }
        };
        var scan: ScanState = .{
            .allocator = allocator,
            .source = source,
            .lookup = lookup,
            .cancellation = cancellation,
            .type_cache_cap = type_cache_cap,
            .detail = detail,
            .type_counts = initial_type_counts,
            .pos = data_start,
            .last_end = @intCast(data_start),
        };
        errdefer scan.deinitOnError();
        while (try scan.scanChunk()) {}
        scan.type_cache.deinit(allocator);
        scan.type_cache = .empty;
        var tail: Boundary = .{ .tk = .init(source) };
        tail.tk.pos = scan.pos;
        scanEpilogue(&tail) catch |err| {
            if (detail) |d| {
                if (scan.starts.items.len != 0) {
                    const start = scan.starts.items[scan.starts.items.len - 1];
                    if (swallowedEndsec(source[start..scan.last_end])) |offset| {
                        const id: u64 = switch (scan.ids) {
                            inline else => |ids| ids.items[ids.items.len - 1],
                        };
                        d.at(source, start + offset, id, err, "expected ';' to end the record before ENDSEC");
                        return err;
                    }
                }
                tail.report(d, err);
            }
            return err;
        };
        try scan.starts.append(allocator, scan.last_end);

        // Shrink local type_counts to the used prefix when unbound.
        if (lookup == null and scan.local_names.items.len != scan.type_counts.len) {
            scan.type_counts = try allocator.realloc(scan.type_counts, scan.local_names.items.len);
        }

        var express_ids = try scan.ids.finish(allocator);
        errdefer express_ids.deinit(allocator);
        const record_starts = try scan.starts.toOwnedSlice(allocator);
        errdefer allocator.free(record_starts);
        const owned_type_ids = try scan.type_ids.toOwnedSlice(allocator);
        errdefer allocator.free(owned_type_ids);
        const owned_present_types = try scan.present_types.toOwnedSlice(allocator);
        errdefer allocator.free(owned_present_types);
        const local_type_names: [][]const u8 = if (lookup == null)
            try scan.local_names.toOwnedSlice(allocator)
        else blk: {
            scan.local_names.deinit(allocator);
            scan.local_names = .empty;
            break :blk &.{};
        };

        return .{
            .allocator = allocator,
            .owns_source_allocation = owns_source_allocation,
            .owned = owned,
            .source = source,
            .record_starts = record_starts,
            .express_ids = express_ids,
            .type_ids = owned_type_ids,
            .type_counts = scan.type_counts,
            .present_types = owned_present_types,
            .max_express_id = scan.max_id,
            .local_type_names = local_type_names,
            .type_name_fn = if (lookup) |l| l.entityName else null,
            .type_name_ctx = if (lookup) |l| l.context else undefined,
            .schema_start = schema_start,
            .schema_len = schema_len,
            .decoded_schema_name = decoded_schema_name,
            .longest_string_span = scan.longest_string_span,
            .longest_binary_span = scan.longest_binary_span,
        };
    }

    /// Replace local type IDs with generated schema IDs. No-op when already bound.
    /// If binding fails, the store remains unchanged and can be retried.
    pub fn bindTypes(self: *RecordStore, lookup: TypeLookup) !void {
        if (self.type_name_fn != null) return;
        if (self.local_type_names.len == 0) {
            // Already schema-bound at init, or empty file.
            if (self.type_name_fn == null and self.count() != 0) {
                // Unbound empty present set is fine; otherwise require names.
            }
            if (self.local_type_names.len == 0 and self.present_types.len == 0) {
                self.type_name_fn = lookup.entityName;
                self.type_name_ctx = lookup.context;
                return;
            }
        }

        const local_count = self.local_type_names.len;
        const map = try self.allocator.alloc(u16, local_count);
        defer self.allocator.free(map);
        for (self.local_type_names, map) |name, *slot| {
            slot.* = lookup.entityIndex(lookup.context, name) orelse
                return error.UnknownEntityType;
            if (slot.* >= lookup.entityCount) return error.UnknownEntityType;
        }

        const type_counts = try self.allocator.alloc(u32, lookup.entityCount);
        errdefer self.allocator.free(type_counts);
        @memset(type_counts, 0);

        var present: std.ArrayListUnmanaged(u16) = .empty;
        errdefer present.deinit(self.allocator);
        try present.ensureTotalCapacityPrecise(self.allocator, local_count);

        // Local spellings can differ only in case and resolve to the same schema
        // type. Aggregate their counts in first-seen order before remapping the
        // per-record column, which can be much larger than the type registry.
        for (self.present_types) |local_id| {
            const schema_id = map[local_id];
            if (type_counts[schema_id] == 0) {
                present.appendAssumeCapacity(schema_id);
            }
            type_counts[schema_id] += self.type_counts[local_id];
        }

        // This can allocate when several local spellings map to one schema ID.
        // Complete it before changing any of the store's owned columns.
        const owned_present_types = try present.toOwnedSlice(self.allocator);

        for (self.type_ids) |*type_id| type_id.* = map[type_id.*];
        self.allocator.free(self.type_counts);
        self.allocator.free(self.present_types);
        self.allocator.free(self.local_type_names);
        self.type_counts = type_counts;
        self.present_types = owned_present_types;
        self.local_type_names = &.{};
        self.type_name_fn = lookup.entityName;
        self.type_name_ctx = lookup.context;
    }

    /// Give every local type its schema ID, or an ID after the schema's when
    /// the schema lacks it. Spellings that differ only in case share an ID and
    /// the first spelling, which is what this store then reports as the name.
    /// The returned table of names is indexed by type ID, is empty for absent
    /// types, and must outlive the store. A failure leaves the store unchanged.
    pub fn bindReaderTypes(self: *RecordStore, lookup: ?TypeLookup, names_arena: std.mem.Allocator) ![]const [:0]const u8 {
        const schema_count: usize = if (lookup) |l| l.entityCount else 0;
        const map = try self.allocator.alloc(u16, self.local_type_names.len);
        defer self.allocator.free(map);
        var extensions: OpaqueTypes = .empty;
        defer extensions.deinit(self.allocator);
        var extension_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer extension_names.deinit(self.allocator);
        for (self.local_type_names, map) |name, *id| {
            if (lookup) |l| if (l.entityIndex(l.context, name)) |known| {
                id.* = known;
                continue;
            };
            const entry = try extensions.getOrPut(self.allocator, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = std.math.cast(u16, schema_count + extension_names.items.len) orelse return error.ResourceLimit;
                try extension_names.append(self.allocator, name);
            }
            id.* = entry.value_ptr.*;
        }

        const total = schema_count + extension_names.items.len;
        const names = try names_arena.alloc([:0]const u8, total);
        @memset(names, "");
        const type_counts = try self.allocator.alloc(u32, total);
        errdefer self.allocator.free(type_counts);
        @memset(type_counts, 0);
        var present: std.ArrayListUnmanaged(u16) = .empty;
        defer present.deinit(self.allocator);
        try present.ensureTotalCapacityPrecise(self.allocator, map.len);
        for (self.present_types) |local| {
            const id = map[local];
            if (type_counts[id] == 0) {
                present.appendAssumeCapacity(id);
                names[id] = try names_arena.dupeSentinel(u8, self.local_type_names[local], 0);
            }
            type_counts[id] += self.type_counts[local];
        }
        const owned_present = try present.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_present);
        const owned_extensions = try extension_names.toOwnedSlice(self.allocator);

        for (self.type_ids) |*id| id.* = map[id.*];
        self.allocator.free(self.type_counts);
        self.allocator.free(self.present_types);
        self.allocator.free(self.local_type_names);
        self.type_counts = type_counts;
        self.present_types = owned_present;
        self.local_type_names = owned_extensions;
        self.type_name_fn = readerTypeName;
        self.type_name_ctx = @ptrCast(names.ptr);
        return names;
    }

    fn readerTypeName(context: *const anyopaque, id: u16) []const u8 {
        const names: [*]const [:0]const u8 = @ptrCast(@alignCast(context));
        return names[id];
    }

    pub fn deinit(self: *RecordStore) void {
        if (self.local_type_names.len != 0 and self.type_name_fn == OpaqueNames.resolve)
            self.allocator.destroy(OpaqueNames.fromContext(self.type_name_ctx));
        if (self.decoded_schema_name) |name| name.deinit(self.allocator);
        if (self.express_ids_u64) |ids| self.allocator.free(ids);
        if (self.unreadable.raw) |found| {
            self.allocator.free(found.items);
            self.allocator.destroy(found);
        }
        self.express_ids.deinit(self.allocator);
        self.allocator.free(self.local_type_names);
        self.allocator.free(self.present_types);
        self.allocator.free(self.type_counts);
        self.allocator.free(self.type_ids);
        self.allocator.free(self.record_starts);
        if (self.owns_source_allocation) self.allocator.free(self.owned);
        self.* = undefined;
    }

    pub fn count(self: *const RecordStore) usize {
        return self.type_ids.len;
    }

    pub fn maxExpressId(self: *const RecordStore) u64 {
        return self.max_express_id;
    }

    pub fn typeIdCapacity(self: *const RecordStore) usize {
        return self.type_counts.len;
    }

    pub fn schemaTypeCapacity(self: *const RecordStore) usize {
        return if (self.type_name_fn == null) 0 else self.type_counts.len -| self.local_type_names.len;
    }

    pub const OpenDiagnostics = struct {
        opaque_count: u32 = 0,
        opaque_types: []const []const u8 = &.{},
    };

    pub fn openDiagnostics(self: *const RecordStore) OpenDiagnostics {
        if (self.type_name_fn != OpaqueNames.resolve) return .{};
        var diagnostics: OpenDiagnostics = .{ .opaque_types = self.local_type_names };
        for (self.type_counts[self.schemaTypeCapacity()..]) |type_count| diagnostics.opaque_count += type_count;
        return diagnostics;
    }

    pub fn opaqueTypeName(self: *const RecordStore, type_id: u16) ?[]const u8 {
        if (self.type_name_fn == null or type_id >= self.type_counts.len) return null;
        const first = self.schemaTypeCapacity();
        if (type_id < first) return null;
        return self.local_type_names[type_id - first];
    }

    pub fn opaqueTypeIndex(self: *const RecordStore, name: []const u8) ?u16 {
        if (self.type_name_fn == null) return null;
        const first = self.schemaTypeCapacity();
        for (self.local_type_names, first..) |candidate, id| {
            if (std.ascii.eqlIgnoreCase(candidate, name)) return @intCast(id);
        }
        return null;
    }

    pub fn typeIdAt(self: *const RecordStore, index: usize) ?u16 {
        if (index >= self.type_ids.len) return null;
        return self.type_ids[index];
    }

    pub fn presentTypeIdAt(self: *const RecordStore, type_index: usize) ?u16 {
        if (type_index >= self.present_types.len) return null;
        return self.present_types[type_index];
    }

    pub fn schema(self: *const RecordStore) []const u8 {
        if (self.decoded_schema_name) |name| return name.text;
        const start: usize = self.schema_start;
        return self.source[start .. start + self.schema_len];
    }

    /// Encoded byte length of the longest string payload in an entity record.
    pub fn longestStringSpan(self: *const RecordStore) usize {
        return self.longest_string_span;
    }

    pub fn longestDecodeSpan(self: *const RecordStore) usize {
        return @max(self.longest_string_span, self.longest_binary_span);
    }

    pub fn indexBytes(self: *const RecordStore) usize {
        const id_bytes = switch (self.express_ids) {
            .u32 => |ids| ids.len * @sizeOf(u32),
            .u64 => |ids| ids.len * @sizeOf(u64),
        };
        const u64_mirror = if (self.express_ids_u64) |ids|
            ids.len * @sizeOf(u64)
        else
            0;
        return self.record_starts.len * @sizeOf(u32) +
            id_bytes +
            self.type_ids.len * @sizeOf(u16) +
            self.type_counts.len * @sizeOf(u32) +
            self.present_types.len * @sizeOf(u16) +
            self.local_type_names.len * @sizeOf([]const u8) +
            (if (self.decoded_schema_name) |name| name.buffer.len else @as(usize, 0)) +
            u64_mirror;
    }

    pub fn idAt(self: *const RecordStore, index: usize) ?u64 {
        if (index >= self.count()) return null;
        return self.express_ids.at(index);
    }

    pub fn typeAt(self: *const RecordStore, index: usize) ?[]const u8 {
        if (index >= self.type_ids.len) return null;
        return self.typeName(self.type_ids[index]);
    }

    pub fn uniqueTypeCount(self: *const RecordStore) usize {
        return self.present_types.len;
    }

    pub fn typeNameAt(self: *const RecordStore, type_index: usize) ?[]const u8 {
        if (type_index >= self.present_types.len) return null;
        return self.typeName(self.present_types[type_index]);
    }

    pub fn typeInstanceCountAt(self: *const RecordStore, type_index: usize) u32 {
        if (type_index >= self.present_types.len) return 0;
        return self.type_counts[self.present_types[type_index]];
    }

    pub fn attrCountAt(self: *const RecordStore, index: usize) usize {
        const record = self.recordAt(index) orelse return 0;
        var it = AttrIterator.init(record);
        var count_: usize = 0;
        while (it.next() != null) count_ += 1;
        return count_;
    }

    pub fn attrAt(self: *const RecordStore, index: usize, attr_index: usize) ?[]const u8 {
        const record = self.recordAt(index) orelse return null;
        var it = AttrIterator.init(record);
        var i: usize = 0;
        while (it.next()) |value| : (i += 1) {
            if (i == attr_index) return std.mem.trim(u8, value, " \t\r\n");
        }
        return null;
    }

    pub fn recordAt(self: *const RecordStore, index: usize) ?[]const u8 {
        if (index >= self.count()) return null;
        const start: usize = self.record_starts[index];
        const end: usize = self.record_starts[index + 1];
        return self.source[start..end];
    }

    pub fn duplicate(self: *const RecordStore, detail: ?*OpenErrorDetail, row: usize) error{DuplicateId} {
        if (detail) |d| {
            d.bom_len = self.owned.len - self.source.len;
            d.at(self.source, self.recordStart(row), self.express_ids.at(row), error.DuplicateId, "duplicate STEP record id");
        }
        return error.DuplicateId;
    }

    pub fn recordStart(self: *const RecordStore, index: usize) u32 {
        return self.record_starts[index];
    }

    pub fn recordLen(self: *const RecordStore, index: usize) u32 {
        return self.record_starts[index + 1] - self.record_starts[index];
    }

    /// Contiguous u64 Express IDs for ABI zero-copy spans. Allocates once when
    /// the persistent column is packed as u32.
    pub fn expressIdsU64(self: *RecordStore) ![]u64 {
        switch (self.express_ids) {
            .u64 => |ids| return ids,
            .u32 => |ids| {
                if (self.express_ids_u64) |cached| return cached;
                const widened = try self.allocator.alloc(u64, ids.len);
                for (ids, widened) |id, *slot| slot.* = id;
                self.express_ids_u64 = widened;
                return widened;
            },
        }
    }

    fn typeName(self: *const RecordStore, type_id: u16) []const u8 {
        if (self.type_name_fn) |name_fn| return name_fn(self.type_name_ctx, type_id);
        return self.local_type_names[type_id];
    }

    fn stripBomInPlace(owned: *[]u8) []u8 {
        if (owned.len >= 3 and std.mem.eql(u8, owned.*[0..3], character_decoder.utf8_bom)) {
            return owned.*[3..];
        }
        return owned.*;
    }
};

// Only files with extensions need this resolver. Ordinary schema-bound reads
// keep calling their existing generated lookup with the original context.
const ExtendedLookup = struct {
    schema: TypeLookup,
    spellings: *const OpaqueTypes,

    fn index(context: *const anyopaque, name: []const u8) ?u16 {
        const self: *const ExtendedLookup = @ptrCast(@alignCast(context));
        return self.schema.entityIndex(self.schema.context, name) orelse self.spellings.get(name);
    }
};

const OpaqueNames = struct {
    lookup: TypeLookup,
    names: [][]const u8,
    fn fromContext(context: *const anyopaque) *OpaqueNames {
        return @ptrCast(@alignCast(@constCast(context)));
    }

    fn resolve(context: *const anyopaque, id: u16) []const u8 {
        const self: *const OpaqueNames = @ptrCast(@alignCast(context));
        if (id < self.lookup.entityCount) return self.lookup.entityName(self.lookup.context, id);
        return self.names[id - self.lookup.entityCount];
    }
};

fn estimatedRecordCapacity(indexed: usize, scanned_bytes: usize, remaining_bytes: usize) usize {
    // Round the average down so a dense suffix is not under-counted.
    const average_len = @max(scanned_bytes / indexed, 1);
    const predicted_total = indexed +| remaining_bytes / average_len;
    // Leave room for the sentinel in `record_starts`.
    const max_record_count = std.math.maxInt(usize) - 1;
    const growth_limit = @min(
        indexed *| max_reservation_multiplier,
        max_record_count,
    );
    return @min(predicted_total, growth_limit);
}

const ExchangeLocations = struct {
    schema_start: usize,
    schema_len: usize,
    data_start: usize,
};

/// The HEADER section as the eager parser reads it, and where DATA starts.
/// The caller owns the header.
pub fn readHeader(allocator: std.mem.Allocator, source: []const u8, data_start: *usize) !Header_.Header {
    var header: Header_.Header = .init(allocator);
    errdefer header.deinit();
    var tk = step_tokenizer.Tokenizer.init(source);
    const first = try tk.next();
    if (first != .keyword or !std.ascii.eqlIgnoreCase(first.keyword, "ISO-10303-21")) return error.NotStep;
    if (try tk.next() != .semicolon) return error.NotStep;
    while (true) {
        const section = switch (try tk.next()) {
            .keyword => |name| name,
            .eof => return error.UnexpectedEof,
            else => return error.MalformedToken,
        };
        if (std.ascii.eqlIgnoreCase(section, "END-ISO-10303-21")) return error.MissingSection;
        if (try tk.next() != .semicolon) return error.MalformedToken;
        if (std.ascii.eqlIgnoreCase(section, "DATA")) break;
        if (!std.ascii.eqlIgnoreCase(section, "HEADER")) return error.MalformedToken;
        try Header_.parse(&tk, &header);
    }
    if (header.schemaName() == null) return header.schemaError();
    data_start.* = tk.position();
    return header;
}

/// Track the start of the token being requested. The tokenizer otherwise
/// points past it on a mismatch. Used only for the header and epilogue.
const Boundary = struct {
    tk: step_tokenizer.Tokenizer,
    start: usize = 0,
    count_buf: [96]u8 = undefined,
    expected: []const u8 = "not a STEP file (missing ISO-10303-21; header)",

    fn next(self: *Boundary, expected: []const u8) !step_tokenizer.Token {
        self.expected = expected;
        defer self.start = self.tk.diagnostic_pos;
        return self.tk.next();
    }

    fn semi(self: *Boundary) !void {
        if (try self.next("expected ';'") != .semicolon) return error.MalformedToken;
    }

    fn report(self: Boundary, detail: ?*OpenErrorDetail, err: anyerror) void {
        const d = detail orelse return;
        const eof = err == error.UnexpectedEof or self.start == self.tk.buf.len;
        var buf: [160]u8 = undefined;
        const reason = if (self.tk.problem == .comment)
            "unexpected end of file, expected '*/'"
        else if (eof and err != error.NotStep)
            std.fmt.bufPrint(&buf, "unexpected end of file, {s}", .{self.expected}) catch unreachable
        else
            self.expected;
        d.at(self.tk.buf, if (eof) self.tk.buf.len else self.start, null, err, reason);
    }
};

/// Locate the schema payload and DATA body without allocating a header.
/// As in Header.parse, retain support for extension entries with a payload.
fn exchangeLocations(source: []const u8, detail: ?*OpenErrorDetail) !ExchangeLocations {
    var scan: Boundary = .{ .tk = .init(source) };
    return scanHeader(&scan) catch |err| {
        scan.report(detail, err);
        return err;
    };
}

fn scanHeader(scan: *Boundary) !ExchangeLocations {
    const prologue = try scan.next(scan.expected);
    if (prologue != .keyword or !std.ascii.eqlIgnoreCase(prologue.keyword, "ISO-10303-21")) return error.NotStep;
    if (try scan.next("expected ';' after ISO-10303-21") != .semicolon) return error.NotStep;

    var schema_pos: ?usize = null;
    var schema: Header_.FileSchemaInspection = .malformed;
    while (true) {
        const section = switch (try scan.next("expected HEADER or DATA section")) {
            .keyword => |name| name,
            .eof => return error.UnexpectedEof,
            else => return error.MalformedToken,
        };
        if (std.ascii.eqlIgnoreCase(section, "END-ISO-10303-21")) return error.MissingSection;
        const section_start = scan.start;
        try scan.semi();
        if (std.ascii.eqlIgnoreCase(section, "DATA")) {
            if (schema_pos == null) {
                scan.start = section_start;
                scan.expected = "missing FILE_SCHEMA in header";
                return error.MissingSection;
            }
            break;
        }
        if (!std.ascii.eqlIgnoreCase(section, "HEADER")) {
            scan.start = section_start;
            scan.expected = "unknown section, expected HEADER or DATA";
            return error.MalformedToken;
        }

        while (true) {
            switch (try scan.next("expected a header entry or ENDSEC")) {
                .eof => return error.UnexpectedEof,
                .keyword => |kw| {
                    if (std.ascii.eqlIgnoreCase(kw, "ENDSEC")) {
                        try scan.semi();
                        break;
                    }
                    const entry_start = scan.start;
                    const is_schema = std.ascii.eqlIgnoreCase(kw, "FILE_SCHEMA");
                    scan.expected = if (is_schema) "expected FILE_SCHEMA(('name'))" else "expected '(' after header entry name";
                    try scan.tk.skipTrivia();
                    scan.start = scan.tk.pos;
                    const payload = Header_.readBalancedParens(&scan.tk) catch |err| {
                        if (err == error.UnexpectedEof) {
                            scan.expected = "expected a complete header entry ending in ');'";
                        } else if (scan.start < scan.tk.buf.len and scan.tk.buf[scan.start] == '(') {
                            scan.start = scan.tk.diagnostic_pos;
                            scan.expected = if (is_schema) "malformed FILE_SCHEMA in header" else "invalid token in header entry";
                        }
                        return err;
                    };
                    try scan.semi();
                    if (is_schema) {
                        if (schema_pos != null) {
                            scan.start = entry_start;
                            scan.expected = "duplicate FILE_SCHEMA in header";
                            return error.MalformedToken;
                        }
                        schema_pos = entry_start;
                        schema = Header_.inspectFileSchemaPayload(payload);
                    }
                },
                else => {
                    while (true) {
                        const t = try scan.next("expected ';' after header entry");
                        if (t == .semicolon) break;
                        if (t == .eof) return error.UnexpectedEof;
                    }
                },
            }
        }
    }

    scan.start = schema_pos.?;
    switch (schema) {
        .single => |raw| return .{
            .schema_start = @intFromPtr(raw.ptr) - @intFromPtr(scan.tk.buf.ptr),
            .schema_len = raw.len,
            .data_start = scan.tk.position(),
        },
        .wrong_count => |count| {
            scan.expected = std.fmt.bufPrint(&scan.count_buf, "FILE_SCHEMA must name exactly one schema, found {d}", .{count}) catch unreachable;
            return error.UnknownSchema;
        },
        .malformed => {
            scan.expected = "malformed FILE_SCHEMA in header, expected FILE_SCHEMA(('name'))";
            return error.MalformedToken;
        },
    }
}

/// Plain names borrow the source. Escaped supported identifiers resolve to the
/// registry's static canonical name. Escaped unknown names retain raw spelling
/// because this allocation-free binding probe cannot own arbitrary decoded text.
pub fn schemaNameFromSource(source: []const u8) ?[]const u8 {
    return schemaNameFromSourceWithDetail(source, null) catch null;
}

/// Like `schemaNameFromSource`, but propagates the exact structural/schema
/// parse error and populates `detail` when the failure is a `FILE_SCHEMA`
/// cardinality or syntax problem.
pub fn schemaNameFromSourceWithDetail(source: []const u8, detail: ?*OpenErrorDetail) ![]const u8 {
    const decoded = if (std.mem.startsWith(u8, source, character_decoder.utf8_bom))
        source[character_decoder.utf8_bom.len..]
    else
        source;
    if (detail) |d| d.bom_len = source.len - decoded.len;
    const locations = try exchangeLocations(decoded, detail);
    const raw = decoded[locations.schema_start .. locations.schema_start + locations.schema_len];
    if (!step_string.needsDecoding(raw)) return raw;
    const max_identifier_len = comptime blk: {
        var len: usize = 0;
        for (schema_registry.entries) |entry| {
            len = @max(len, entry.canonical_identifier.len);
            for (entry.aliases) |alias| len = @max(len, alias.len);
        }
        break :blk len;
    };
    var buffer: [max_identifier_len]u8 = undefined;
    const res = step_string.decodeStringPayloadPrefixStrict(raw, &buffer) catch |err| {
        if (detail) |d| d.escape(decoded, raw, null, err);
        return err;
    };
    if (!res.truncated) {
        if (schema_registry.find(res.prefix)) |entry| return entry.canonical_identifier;
    }
    return raw;
}

/// Format an unsupported-schema diagnostic into `detail`, decoding any STEP
/// escapes in `raw_name` into stack scratch so the message displays the
/// effective schema name cleanly (even for oversized >64 KiB names).
pub fn formatUnsupportedSchemaDetail(detail: ?*OpenErrorDetail, raw_name: []const u8) void {
    const d = detail orelse return;
    if (!step_string.needsDecoding(raw_name)) {
        d.setUnsupportedSchema(raw_name);
        return;
    }
    // 68 bytes guarantees at least 65 decoded UTF-8 bytes whenever the schema
    // name exceeds 64 bytes (max UTF-8 codepoint is 4 bytes), so
    // `sanitizeSchemaName` always truncates on a 64-byte UTF-8 boundary and
    // appends "...".
    var decoded_buf: [68]u8 = undefined;
    const res = step_string.decodeStringPayloadPrefixStrict(raw_name, &decoded_buf) catch {
        d.setUnsupportedSchema(raw_name);
        return;
    };
    d.setUnsupportedSchema(res.prefix);
}

/// Assign the next local type ID to a type token seen for the first time,
/// growing the instance-count table to cover it. Unbound stores only.
fn registerLocalType(
    allocator: std.mem.Allocator,
    type_name: []const u8,
    local_names: *std.ArrayListUnmanaged([]const u8),
    type_counts: *[]u32,
) !u16 {
    if (local_names.items.len > std.math.maxInt(u16)) return error.TooManyTypes;
    const id: u16 = @intCast(local_names.items.len);
    try local_names.append(allocator, type_name);
    if (id >= type_counts.*.len) {
        const old_len = type_counts.*.len;
        const new_len = @max(old_len * 2, @as(usize, id) + 1);
        type_counts.* = try allocator.realloc(type_counts.*, new_len);
        @memset(type_counts.*[old_len..], 0);
    }
    return id;
}

const OpaqueTypes = std.HashMapUnmanaged([]const u8, u16, struct {
    pub fn hash(_: @This(), name: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (name) |c| hasher.update(&.{std.ascii.toLower(c)});
        return hasher.final();
    }
    pub fn eql(_: @This(), lhs: []const u8, rhs: []const u8) bool {
        return std.ascii.eqlIgnoreCase(lhs, rhs);
    }
}, std.hash_map.default_max_load_percentage);

const is_ident_char: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ('A'..'Z' + 1) |c| table[c] = true;
    for ('a'..'z' + 1) |c| table[c] = true;
    for ('0'..'9' + 1) |c| table[c] = true;
    table['_'] = true;
    break :blk table;
};

fn startsWithIgnoreCase(source: []const u8, expected: []const u8) bool {
    return source.len >= expected.len and std.ascii.eqlIgnoreCase(source[0..expected.len], expected);
}

const RecordFailure = struct {
    pos: usize = 0,
    id: ?u64 = null,
    reason: []const u8 = "unexpected end of file, expected '*/'",
};

fn nextRecord(comptime strict: bool, source: []const u8, position: *usize, longest_string_span: *usize, longest_binary_span: *usize, detail: ?*OpenErrorDetail) !?RecordStore.Record {
    var failure: RecordFailure = .{};
    return scanRecord(strict, source, position, longest_string_span, longest_binary_span, detail, &failure) catch |err| {
        if (detail) |d| {
            if (d.len == 0) {
                const pos = if (err == error.UnexpectedEof) source.len else failure.pos;
                var buf: [128]u8 = undefined;
                const reason = if (pos == source.len and std.mem.startsWith(u8, failure.reason, "expected"))
                    std.fmt.bufPrint(&buf, "unexpected end of file, {s}", .{failure.reason}) catch unreachable
                else
                    failure.reason;
                d.at(source, pos, failure.id, err, reason);
            }
        }
        return err;
    };
}

fn scanRecord(
    comptime strict: bool,
    source: []const u8,
    position: *usize,
    longest_string_span: *usize,
    longest_binary_span: *usize,
    detail: ?*OpenErrorDetail,
    failure: *RecordFailure,
) !?RecordStore.Record {
    var scan_pos = position.*;
    var depth: usize = 0;
    while (scan_pos < source.len) {
        while (scan_pos < source.len) {
            const ws = source[scan_pos];
            if (ws == '\n' or ws == '\r' or ws == ' ' or ws == '\t') {
                scan_pos += 1;
                continue;
            }
            break;
        }
        if (scan_pos >= source.len) break;
        if (source[scan_pos] != '#') {
            try skipTriviaAt(source, &scan_pos);
            if (scan_pos >= source.len) break;
            if (strict and source[scan_pos] != '#') {
                // The epilogue check names anything but the section's end.
                position.* = scan_pos;
                return null;
            }
            switch (source[scan_pos]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                'E', 'e' => if (depth == 0 and startsWithIgnoreCase(source[scan_pos..], "ENDSEC;")) {
                    position.* = scan_pos;
                    return null;
                },
                '\'' => {
                    _ = try scanString(source, &scan_pos, null, null);
                    continue;
                },
                '"' => {
                    _ = try scanBinary(source, &scan_pos);
                    continue;
                },
                else => {},
            }
            if (source[scan_pos] != '#') {
                scan_pos += 1;
                continue;
            }
        }
        const start = scan_pos;
        const digits_start = start + 1;
        var pos = digits_start;
        var record_id: ?u64 = null;
        var reason: []const u8 = "expected a decimal STEP id after '#'";
        errdefer failure.* = .{
            .pos = pos,
            .id = record_id,
            .reason = reason,
        };
        var id32: u32 = 0;
        const fast_end = @min(source.len, digits_start +| 9);
        while (pos < fast_end) : (pos += 1) {
            const d = source[pos] -% '0';
            if (d > 9) break;
            id32 = id32 * 10 + d;
        }
        const id: u64 = if (pos < source.len and (source[pos] -% '0') <= 9) id_wide: {
            reason = "STEP id exceeds the unsigned 64-bit range";
            var id64: u64 = id32;
            while (pos < source.len) : (pos += 1) {
                const d = source[pos] -% '0';
                if (d > 9) break;
                if (id64 > std.math.maxInt(u64) / 10) return error.MalformedToken;
                const mul = id64 * 10;
                if (mul > @as(u64, std.math.maxInt(u64)) - d) return error.MalformedToken;
                id64 = mul + d;
            }
            break :id_wide id64;
        } else id_narrow: {
            if (pos == digits_start) return error.MalformedToken;
            break :id_narrow id32;
        };
        record_id = id;
        reason = "expected '=' after STEP id";
        if (pos >= source.len or source[pos] != '=') {
            try skipRecordTrivia(source, &pos, &reason);
            if (pos >= source.len or source[pos] != '=') return error.MalformedToken;
        }
        pos += 1;
        if (pos < source.len and (source[pos] <= ' ' or source[pos] == '/')) {
            try skipRecordTrivia(source, &pos, &reason);
        }
        reason = "expected an entity type after '='";
        const type_start = pos;
        while (pos < source.len and is_ident_char[source[pos]]) pos += 1;
        const type_name = if (pos != type_start)
            source[type_start..pos]
        else if (pos < source.len and source[pos] == '(')
            source[pos..pos]
        else
            return error.MalformedToken;
        if (strict and type_name.len != 0 and !step_tokenizer.isIdentStart(type_name[0])) {
            pos = type_start;
            return error.MalformedToken;
        }
        reason = "expected '(' after entity type";
        if (strict and (pos >= source.len or source[pos] != '(')) {
            try skipRecordTrivia(source, &pos, &reason);
            if (pos >= source.len) return error.UnexpectedEof;
            if (source[pos] != '(') return error.MalformedToken;
        }

        reason = "unexpected end of file, expected ';' to end the record";
        while (pos < source.len) {
            pos = recordDelimiter(source, pos);
            if (pos == source.len) break;
            switch (source[pos]) {
                '\'' => {
                    const span = scanString(source, &pos, detail, id) catch |err| {
                        reason = "unexpected end of file, expected a closing apostrophe";
                        return err;
                    };
                    longest_string_span.* = @max(longest_string_span.*, span);
                    continue;
                },
                '"' => {
                    const span = scanBinary(source, &pos) catch |err| {
                        reason = if (err == error.UnexpectedEof) "unexpected end of file in binary literal" else "malformed STEP binary literal";
                        return err;
                    };
                    longest_binary_span.* = @max(longest_binary_span.*, span);
                    continue;
                },
                '/' => if (pos + 1 < source.len and source[pos + 1] == '*') {
                    try skipRecordTrivia(source, &pos, &reason);
                    continue;
                },
                ';' => {
                    const end = pos + 1;
                    position.* = end;
                    if (start > std.math.maxInt(u32) or end > std.math.maxInt(u32)) {
                        return error.OffsetOutOfRange;
                    }
                    return .{
                        .id = id,
                        .start = @intCast(start),
                        .end = @intCast(end),
                        .type_name = type_name,
                    };
                },
                // A missing semicolon would hide the next record in this one.
                '=' => {
                    reason = "unexpected '=' inside record, expected ';' before another assignment";
                    return error.MalformedToken;
                },
                else => {},
            }
            pos += 1;
        }
        return error.UnexpectedEof;
    }
    position.* = source.len;
    return null;
}

/// Skip ordinary record bytes in blocks. Only quotes, comment openers, `'='`
/// (which signals a missing semicolon before the next record) and the
/// terminating semicolon need inspection. Use native SIMD where available; the
/// word-at-a-time fallback also benefits baseline wasm builds without requiring
/// simd128 or reading beyond the source slice.
fn recordDelimiter(source: []const u8, start: usize) usize {
    var pos = start;
    // Strings often follow '(' or ',' immediately, where loading a whole
    // vector is more expensive than a couple of scalar comparisons.
    const prefix_end = @min(source.len - pos, 4) + pos;
    while (pos < prefix_end) : (pos += 1) {
        switch (source[pos]) {
            '\'', '"', '/', ';', '=' => return pos,
            else => {},
        }
    }
    if (@import("builtin").mode != .debug) {
        if (comptime std.simd.suggestVectorLength(u8)) |width| {
            const Vector = @Vector(width, u8);
            while (source.len - pos >= width) : (pos += width) {
                const bytes: Vector = source[pos..][0..width].*;
                const special = (bytes == @as(Vector, @splat('\''))) |
                    (bytes == @as(Vector, @splat('"'))) |
                    (bytes == @as(Vector, @splat('/'))) |
                    (bytes == @as(Vector, @splat(';'))) |
                    (bytes == @as(Vector, @splat('=')));
                if (std.simd.firstTrue(special)) |offset| return pos + offset;
            }
        } else {
            return recordDelimiterWords(source, pos);
        }
    }
    while (pos < source.len) : (pos += 1) {
        switch (source[pos]) {
            '\'', '"', '/', ';', '=' => return pos,
            else => {},
        }
    }
    return pos;
}

fn recordDelimiterWords(source: []const u8, start: usize) usize {
    var pos = start;
    const ones: u64 = 0x0101010101010101;
    const highs: u64 = 0x8080808080808080;
    while (source.len - pos >= 16) : (pos += 16) {
        const bytes0 = std.mem.readInt(u64, source[pos..][0..8], .little);
        var special0: u64 = 0;
        inline for ("'\"/;=") |byte| {
            const matches = bytes0 ^ (@as(u64, byte) * ones);
            special0 |= (matches -% ones) & ~matches;
        }
        const bytes1 = std.mem.readInt(u64, source[pos + 8 ..][0..8], .little);
        var special1: u64 = 0;
        inline for ("'\"/;=") |byte| {
            const matches = bytes1 ^ (@as(u64, byte) * ones);
            special1 |= (matches -% ones) & ~matches;
        }
        const hits0 = special0 & highs;
        const hits1 = special1 & highs;
        if ((hits0 | hits1) != 0) {
            if (hits0 != 0) return pos + @as(usize, @intCast(@ctz(hits0) >> 3));
            return pos + 8 + @as(usize, @intCast(@ctz(hits1) >> 3));
        }
    }
    while (source.len - pos >= 8) : (pos += 8) {
        const bytes = std.mem.readInt(u64, source[pos..][0..8], .little);
        var special: u64 = 0;
        inline for ("'\"/;=") |byte| {
            const matches = bytes ^ (@as(u64, byte) * ones);
            special |= (matches -% ones) & ~matches;
        }
        const hits = special & highs;
        // Subtraction can also mark a byte after a match through borrowing,
        // but the first marked byte is always an exact match. The explicit
        // little-endian load makes trailing-zero order match source order.
        if (hits != 0) return pos + @as(usize, @intCast(@ctz(hits) / 8));
    }
    while (pos < source.len) : (pos += 1) {
        switch (source[pos]) {
            '\'', '"', '/', ';', '=' => return pos,
            else => {},
        }
    }
    return pos;
}

fn scanString(source: []const u8, position: *usize, detail: ?*OpenErrorDetail, id: ?u64) !usize {
    std.debug.assert(position.* < source.len and source[position.*] == '\'');
    const payload_start = position.* + 1;
    var pos = payload_start;
    var needs_validation = false;
    while (pos < source.len) {
        pos = stringDelimiter(source, pos);
        if (pos >= source.len) break;
        if (source[pos] == '\\') {
            needs_validation = true;
            pos += 1;
            continue;
        }
        if (step_tokenizer.doubledQuoteEnd(source, pos)) |after| {
            needs_validation = true;
            pos = after;
            continue;
        }
        if (needs_validation) {
            const payload = source[payload_start..pos];
            step_string.validateStringPayloadStrict(payload) catch |err| {
                if (detail) |d| d.escape(source, payload, id, err);
                return err;
            };
        }
        position.* = pos + 1;
        return pos - payload_start;
    }
    return error.UnexpectedEof;
}

fn stringDelimiter(source: []const u8, start: usize) usize {
    var pos = start;
    if (@import("builtin").mode != .debug) {
        if (comptime std.simd.suggestVectorLength(u8)) |width| {
            const Vector = @Vector(width, u8);
            while (source.len - pos >= width) : (pos += width) {
                const bytes: Vector = source[pos..][0..width].*;
                const special = (bytes == @as(Vector, @splat('\''))) |
                    (bytes == @as(Vector, @splat('\\')));
                if (std.simd.firstTrue(special)) |offset| return pos + offset;
            }
        } else {
            const ones: u64 = 0x0101010101010101;
            const highs: u64 = 0x8080808080808080;
            while (source.len - pos >= 8) : (pos += 8) {
                const bytes = std.mem.readInt(u64, source[pos..][0..8], .little);
                const q = bytes ^ (@as(u64, '\'') * ones);
                const b = bytes ^ (@as(u64, '\\') * ones);
                const hits = (((q -% ones) & ~q) | ((b -% ones) & ~b)) & highs;
                if (hits != 0) return pos + @as(usize, @intCast(@ctz(hits) / 8));
            }
        }
    }
    while (pos < source.len) : (pos += 1) {
        const c = source[pos];
        if (c == '\'' or c == '\\') return pos;
    }
    return pos;
}

fn scanBinary(source: []const u8, position: *usize) !usize {
    std.debug.assert(position.* < source.len and source[position.*] == '"');
    const start = position.*;
    var pos = start + 1;
    while (pos < source.len and source[pos] != '"') : (pos += 1) {
        if (!step_tokenizer.isHex(source[pos])) {
            position.* = pos;
            return error.MalformedToken;
        }
    }
    if (pos >= source.len) return error.UnexpectedEof;
    const bit_length = try step_binary.inspect(source[start .. pos + 1]);
    position.* = pos + 1;
    return @intCast((bit_length + 7) / 8);
}

/// The fast scanner stops at the next unquoted semicolon, which may
/// actually belong to ENDSEC. Only after a failed epilogue, check whether
/// this exact marker follows the final record's balanced argument list.
fn swallowedEndsec(record: []const u8) ?usize {
    var scan = step_tokenizer.StructuralScanner.init(record, 0);
    var depth: usize = 0;
    while (scan.nextTrusted()) |item| switch (item.byte) {
        '(' => depth += 1,
        ')' => {
            if (depth == 0) return null;
            depth -= 1;
            if (depth != 0) continue;
            var pos = scan.pos;
            skipTriviaAt(record, &pos) catch return null;
            const marker = pos;
            if (!startsWithIgnoreCase(record[pos..], "ENDSEC")) return null;
            pos += "ENDSEC".len;
            skipTriviaAt(record, &pos) catch return null;
            return if (std.mem.eql(u8, record[pos..], ";")) marker else null;
        },
        else => {},
    };
    return null;
}

/// Validate the tail after the last record: `ENDSEC;` followed by
/// `END-ISO-10303-21;`, then only whitespace, comments, or NUL padding octets
/// (ISO 10303-21 §5.2 ignores control octets such as NUL left by disk copies).
/// Any other trailing text after `END-ISO-10303-21;` is rejected.
fn scanEpilogue(scan: *Boundary) !void {
    const source = scan.tk.buf;
    inline for (.{ "ENDSEC", "END-ISO-10303-21" }) |marker| {
        const token = try scan.next("expected " ++ marker ++ ";");
        if (token == .eof) return error.UnexpectedEof;
        if (token != .keyword or !std.ascii.eqlIgnoreCase(token.keyword, marker)) return error.MalformedToken;
        try scan.semi();
    }
    scan.expected = "expected end of file after END-ISO-10303-21;";
    skipTrailingTriviaAndNul(source, &scan.tk.pos) catch |err| {
        scan.tk.problem = .comment;
        return err;
    };
    scan.start = scan.tk.pos;
    if (scan.tk.pos != source.len) return error.MalformedToken;
}

fn skipTrailingTriviaAndNul(source: []const u8, position: *usize) !void {
    while (position.* < source.len) {
        const c = source[position.*];
        if (c == 0 or std.ascii.isWhitespace(c)) {
            position.* += 1;
            continue;
        }
        if (c == '/' and position.* + 1 < source.len and source[position.* + 1] == '*') {
            const end = std.mem.indexOf(u8, source[position.* + 2 ..], "*/") orelse
                return error.UnexpectedEof;
            position.* += end + 4;
            continue;
        }
        return;
    }
}

fn skipRecordTrivia(source: []const u8, position: *usize, reason: *[]const u8) !void {
    errdefer reason.* = "unexpected end of file, expected '*/'";
    try skipTriviaAt(source, position);
}

fn skipTriviaAt(source: []const u8, position: *usize) !void {
    while (position.* < source.len) {
        if (std.ascii.isWhitespace(source[position.*])) {
            position.* += 1;
            continue;
        }
        if (source[position.*] == '/' and position.* + 1 < source.len and source[position.* + 1] == '*') {
            const end = std.mem.indexOf(u8, source[position.* + 2 ..], "*/") orelse
                return error.UnexpectedEof;
            position.* += end + 4;
            continue;
        }
        return;
    }
}

/// Position just inside the first argument tuple, ignoring comment and string
/// punctuation in the record prefix.
pub fn argumentListStart(record: []const u8) ?usize {
    // Most record prefixes have no comments or quoted tokens. Find the first
    // opener in blocks, but defer to the structural scanner as soon as any
    // byte could change the meaning of a later parenthesis.
    var pos: usize = 0;
    if (@import("builtin").mode != .debug) {
        if (comptime std.simd.suggestVectorLength(u8)) |width| {
            const Vector = @Vector(width, u8);
            while (record.len - pos >= width) : (pos += width) {
                const bytes: Vector = record[pos..][0..width].*;
                const special = (bytes == @as(Vector, @splat('('))) |
                    (bytes == @as(Vector, @splat('\''))) |
                    (bytes == @as(Vector, @splat('"'))) |
                    (bytes == @as(Vector, @splat('/')));
                if (std.simd.firstTrue(special)) |offset| {
                    pos += offset;
                    break;
                }
            }
        }
    }
    while (pos < record.len) : (pos += 1) {
        switch (record[pos]) {
            '(' => return pos + 1,
            '\'', '"', '/' => break,
            else => {},
        }
    }
    if (pos == record.len) return null;

    // No quote or comment opener preceded pos, so starting here is equivalent
    // to scanning the entire prefix, including for malformed trivia.
    var scanner = step_tokenizer.StructuralScanner.init(record, pos);
    while (scanner.nextTrusted()) |item| {
        if (item.byte == '(') return item.offset + 1;
    }
    return null;
}

pub const AttrIterator = struct {
    record: []const u8,
    pos: usize,
    done: bool = false,

    pub fn init(record: []const u8) AttrIterator {
        const start = argumentListStart(record) orelse return .{ .record = record, .pos = record.len, .done = true };
        if (start < record.len) {
            const first = record[start];
            if (first == ')') return .{ .record = record, .pos = start, .done = true };
            if (!std.ascii.isWhitespace(first) and first != '/') return .{ .record = record, .pos = start };
        }
        var tokens = step_tokenizer.LazyTokenizer.init(record[start..]);
        tokens.skipTrivia() catch return .{ .record = record, .pos = start };
        // A closing paren before the first value is an empty tuple; an empty
        // slice after a comma remains a visible (malformed) positional value.
        return .{ .record = record, .pos = start, .done = tokens.peek() == ')' };
    }

    pub fn next(self: *AttrIterator) ?[]const u8 {
        if (self.done or self.pos >= self.record.len) return null;
        const start = self.pos;
        var depth: usize = 0;
        var scanner = step_tokenizer.StructuralScanner.init(self.record, self.pos);
        while (scanner.nextTrusted()) |item| {
            self.pos = item.offset + 1;
            switch (item.byte) {
                '(' => {
                    depth += 1;
                    if (depth == 1 and self.record.len >= 256)
                        skipAggregateBlocks(&scanner, &depth);
                },
                ')' => {
                    if (depth == 0) {
                        self.done = true;
                        return self.record[start..item.offset];
                    }
                    depth -= 1;
                },
                ',' => if (depth == 0) {
                    return self.record[start..item.offset];
                },
                else => {},
            }
        }
        self.done = true;
        return null;
    }
};

/// Inside an aggregate only parentheses affect the next attribute boundary.
/// Dense normals and indices can span megabytes. Leave the first block with
/// a possible string, binary or comment to the regular structural scanner.
fn skipAggregateBlocks(scanner: *step_tokenizer.StructuralScanner, depth: *usize) void {
    if (comptime std.simd.suggestVectorLength(u8) == null) return;
    const Block = @Vector(16, u8);
    while (scanner.buf.len - scanner.pos >= 16) : (scanner.pos += 16) {
        const bytes: Block = scanner.buf[scanner.pos..][0..16].*;
        if (@reduce(.Or, (bytes == @as(Block, @splat('\''))) |
            (bytes == @as(Block, @splat('"'))) |
            (bytes == @as(Block, @splat('/'))))) return;
        var parens: u16 = @bitCast((bytes == @as(Block, @splat('('))) |
            (bytes == @as(Block, @splat(')'))));
        while (parens != 0) : (parens &= parens - 1) {
            const pos = scanner.pos + @ctz(parens);
            if (scanner.buf[pos] == '(') {
                depth.* += 1;
            } else {
                depth.* -= 1;
                if (depth.* == 0) {
                    scanner.pos = pos + 1;
                    return;
                }
            }
        }
    }
}

test "dense aggregate boundaries survive nested tuples, trivia and quoted delimiters" {
    var buffer: [1024]u8 = undefined;
    const rows = comptime blk: {
        var text: []const u8 = "";
        for (0..28) |_| text = text ++ "(1.,2.,3.),";
        break :blk text;
    };
    const blanks: [32]u8 = @splat(' ');
    for (0..32) |padding| {
        const spaces = blanks[0..padding];
        for ([_][]const u8{ "4.", "'a''),('", "/* ),( */5.", "\"0ABC\"", "((6.),7.)" }) |last| {
            const record = try std.fmt.bufPrint(&buffer, "#1=T(#2,({s}{s}{s}),.T.,((3,2,1)),$);", .{ rows, spaces, last });
            var attrs = AttrIterator.init(record);
            try std.testing.expectEqualStrings("#2", attrs.next().?);
            try std.testing.expectEqual(2 + rows.len + padding + last.len, attrs.next().?.len);
            try std.testing.expectEqualStrings(".T.", attrs.next().?);
            try std.testing.expectEqualStrings("((3,2,1))", attrs.next().?);
            try std.testing.expectEqualStrings("$", attrs.next().?);
            try std.testing.expect(attrs.next() == null);
        }
        const truncated = try std.fmt.bufPrint(&buffer, "#1=T(({s}{s}(1.,2.,3.)", .{ rows, spaces });
        var attrs = AttrIterator.init(truncated);
        try std.testing.expect(attrs.next() == null);
    }
}

test "record block scans match scalar boundaries for every byte and alignment" {
    var buffer: [160]u8 = undefined;
    for (0..256) |byte| {
        @memset(&buffer, @intCast(byte));
        // Includes the no-delimiter case, every boundary, all high-bit bytes,
        // and an ordinary byte following a delimiter that can cause a borrow.
        for (0..buffer.len + 1) |end| {
            const source = buffer[0..end];
            for (0..@min(end + 1, 32)) |start| {
                const expected = std.mem.indexOfAnyPos(u8, source, start, "'\"/;=") orelse end;
                try std.testing.expectEqual(expected, recordDelimiter(source, start));
                try std.testing.expectEqual(expected, recordDelimiterWords(source, start));
            }
        }
    }
    for ("'\"/;=") |delimiter| {
        for (0..buffer.len) |offset| {
            @memset(&buffer, 'a');
            buffer[offset] = delimiter;
            if (offset + 1 < buffer.len) buffer[offset + 1] = delimiter ^ 1;
            for (0..offset + 1) |start| {
                try std.testing.expectEqual(offset, recordDelimiter(&buffer, start));
                try std.testing.expectEqual(offset, recordDelimiterWords(&buffer, start));
                // Truncating exactly before/after a delimiter exercises tails.
                try std.testing.expectEqual(offset, recordDelimiter(buffer[0..offset], start));
                try std.testing.expectEqual(offset, recordDelimiterWords(buffer[0..offset], start));
            }
        }
    }
}

test "record store indexes and decodes attributes on demand" {
    const source = try std.testing.allocator.dupe(u8, step_fixture.document("IFC4", &.{
        "#1=IFCWALL('g',$,'Wall',(#2,#3));",
        "#2=IFCCARTESIANPOINT((1.,2.,3.));",
    }));
    var file = try RecordStore.initOwned(std.testing.allocator, source);
    defer file.deinit();
    try std.testing.expectEqual(@as(usize, 2), file.count());
    try std.testing.expectEqualStrings("IFC4", file.schema());
    try std.testing.expectEqualStrings("IFCWALL", file.typeAt(0).?);
    try std.testing.expectEqual(@as(usize, 2), file.uniqueTypeCount());
    try std.testing.expectEqualStrings("IFCCARTESIANPOINT", file.typeNameAt(1).?);
    try std.testing.expectEqual(@as(u32, 1), file.typeInstanceCountAt(0));
    try std.testing.expectEqualStrings("'Wall'", file.attrAt(0, 2).?);
    try std.testing.expectEqual(@as(usize, 4), file.attrCountAt(0));
    try std.testing.expectEqual(@as(usize, 4), file.longestStringSpan());
    try std.testing.expect(file.express_ids == .u32);
    try std.testing.expectEqual(@as(u64, 2), file.maxExpressId());
    try std.testing.expectEqual(@as(?u16, 0), file.presentTypeIdAt(0));
    try std.testing.expectEqual(file.type_counts.len, file.typeIdCapacity());
}

test "schema and DATA discovery ignore marker text in comments and strings" {
    const source = try std.testing.allocator.dupe(
        u8,
        "ISO-10303-21;/* FILE_SCHEMA(('BAD')); DATA; */" ++
            "HEADER;FILE_DESCRIPTION(('DATA;'),'2;1');" ++
            "FILE_SCHEMA(('IFC4'));ENDSEC;/* DATA; */DATA;" ++
            "#1=IFCWALL('FILE_SCHEMA((''BAD'')); DATA;',$);" ++
            "ENDSEC;END-ISO-10303-21;",
    );
    var file = try RecordStore.initOwned(std.testing.allocator, source);
    defer file.deinit();
    try std.testing.expectEqualStrings("IFC4", file.schema());
    try std.testing.expectEqual(@as(usize, 1), file.count());
    try std.testing.expectEqual(@as(u64, 1), file.idAt(0).?);
}

test "short vendor extension type names do not read past slice bounds" {
    const source = try std.testing.allocator.dupe(u8, @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=A();",
        "#2=AB();",
        "#3=ABC();",
        "#4=VEND();",
        "#5=VENDE();",
        "#6=VENDOR();",
        "#7=VENDORS();",
        "#8=VEND();",
    }));
    var file = try RecordStore.initOwned(std.testing.allocator, source);
    defer file.deinit();
    try std.testing.expectEqual(@as(usize, 8), file.count());
    try std.testing.expectEqualStrings("VEND", file.typeAt(3).?);
    try std.testing.expectEqualStrings("VENDOR", file.typeAt(5).?);
    try std.testing.expectEqual(file.typeIdAt(3), file.typeIdAt(7));
}

test "reader and editor record stores agree on damaged STEP files (#161)" {
    const allocator = std.testing.allocator;
    const Schema = @import("../schema/metadata.zig").Schema;
    const ifc4 = Schema.ifc4;
    const lookup: TypeLookup = .{
        .context = &ifc4,
        .entityIndex = struct {
            fn f(ctx: *const anyopaque, name: []const u8) ?u16 {
                return @as(*const Schema, @ptrCast(@alignCast(ctx))).entityIndex(name);
            }
        }.f,
        .entityCount = ifc4.entityCount(),
        .entityName = struct {
            fn f(ctx: *const anyopaque, id: u16) []const u8 {
                return @as(*const Schema, @ptrCast(@alignCast(ctx))).entityName(id);
            }
        }.f,
    };
    const head =
        "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
        "FILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n";
    const records = "#1=IFCORGANIZATION($,'Office',$,$,$);\n#2=IFCORGANIZATION($,'Builder',$,$,$);\n";
    const end = "ENDSEC;\nEND-ISO-10303-21;\n";
    const good = head ++ records ++ end;

    // 1. Good file opens identically across reader, editable, and WASM paths.
    {
        var r = try RecordStore.initReader(allocator, try allocator.dupe(u8, good));
        defer r.deinit();
        var e = try RecordStore.initEditable(allocator, try allocator.dupe(u8, good), lookup, null);
        defer e.deinit();
        var w = try RecordStore.initOwnedWithExtensions(allocator, try allocator.dupe(u8, good), lookup);
        defer w.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.count());
        try std.testing.expectEqual(@as(usize, 2), e.count());
        try std.testing.expectEqual(@as(usize, 2), w.count());
    }

    // 2. Trailing zero bytes after END-ISO-10303-21; open identically.
    {
        const zeros: [512]u8 = @splat(0);
        const padded = good ++ zeros;
        var r = try RecordStore.initReader(allocator, try allocator.dupe(u8, padded));
        defer r.deinit();
        var e = try RecordStore.initEditable(allocator, try allocator.dupe(u8, padded), lookup, null);
        defer e.deinit();
        var w = try RecordStore.initOwnedWithExtensions(allocator, try allocator.dupe(u8, padded), lookup);
        defer w.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.count());
        try std.testing.expectEqual(@as(usize, 2), e.count());
        try std.testing.expectEqual(@as(usize, 2), w.count());
    }

    // 3. Trailing non-trivia text after END-ISO-10303-21; rejected by all three.
    {
        const trailing = good ++ "ISO-10303-21;\n";
        try std.testing.expectError(error.MalformedToken, RecordStore.initReader(allocator, try allocator.dupe(u8, trailing)));
        try std.testing.expectError(error.MalformedToken, RecordStore.initEditable(allocator, try allocator.dupe(u8, trailing), lookup, null));
        try std.testing.expectError(error.MalformedToken, RecordStore.initOwnedWithExtensions(allocator, try allocator.dupe(u8, trailing), lookup));
    }

    // 4. Missing ';' after #1 rejected by all three (never silently drops #2).
    {
        const no_semi = head ++ "#1=IFCORGANIZATION($,'Office',$,$,$)\n#2=IFCORGANIZATION($,'Builder',$,$,$);\n" ++ end;
        try std.testing.expectError(error.MalformedToken, RecordStore.initReader(allocator, try allocator.dupe(u8, no_semi)));
        try std.testing.expectError(error.MalformedToken, RecordStore.initEditable(allocator, try allocator.dupe(u8, no_semi), lookup, null));
        try std.testing.expectError(error.MalformedToken, RecordStore.initOwnedWithExtensions(allocator, try allocator.dupe(u8, no_semi), lookup));
    }

    // 5. Missing ENDSEC; after HEADER rejected by all three.
    {
        const no_endsec =
            "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\n" ++
            "FILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nDATA;\n" ++ records ++ end;
        try std.testing.expectError(error.MalformedToken, RecordStore.initReader(allocator, try allocator.dupe(u8, no_endsec)));
        try std.testing.expectError(error.MalformedToken, RecordStore.initEditable(allocator, try allocator.dupe(u8, no_endsec), lookup, null));
        try std.testing.expectError(error.MalformedToken, RecordStore.initOwnedWithExtensions(allocator, try allocator.dupe(u8, no_endsec), lookup));
    }
}

test "FILE_SCHEMA cardinality and unknown schema diagnostics (#159)" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        schema_expr: []const u8,
        expected_detail: []const u8,
    }{
        .{ .schema_expr = "()", .expected_detail = "FILE_SCHEMA must name exactly one schema, found 0" },
        .{ .schema_expr = "('IFC4','IFC2X3')", .expected_detail = "FILE_SCHEMA must name exactly one schema, found 2" },
        .{ .schema_expr = "('IFC4','IFC4')", .expected_detail = "FILE_SCHEMA must name exactly one schema, found 2" },
    };

    for (cases) |case| {
        const doc = try std.fmt.allocPrint(
            allocator,
            "ISO-10303-21;HEADER;FILE_SCHEMA({s});ENDSEC;DATA;ENDSEC;END-ISO-10303-21;",
            .{case.schema_expr},
        );
        defer allocator.free(doc);

        var reader_detail: OpenErrorDetail = .{};
        try std.testing.expectError(
            error.UnknownSchema,
            RecordStore.initReaderWithDetail(allocator, try allocator.dupe(u8, doc), &reader_detail),
        );
        try std.testing.expect(std.mem.endsWith(u8, reader_detail.slice().?, case.expected_detail));

        var edit_detail: OpenErrorDetail = .{};
        try std.testing.expectError(
            error.UnknownSchema,
            schemaNameFromSourceWithDetail(doc, &edit_detail),
        );
        try std.testing.expect(std.mem.endsWith(u8, edit_detail.slice().?, case.expected_detail));
    }

    var unknown_detail: OpenErrorDetail = .{};
    formatUnsupportedSchemaDetail(&unknown_detail, "IFC4X3");
    try std.testing.expectEqualStrings(
        "unknown schema 'IFC4X3'; known: IFC2X3, IFC4, IFC4X3_ADD2",
        unknown_detail.slice().?,
    );

    // Malformed bare identifier FILE_SCHEMA(IFC4); rejected on all paths.
    const bare_doc = "ISO-10303-21;HEADER;FILE_SCHEMA(IFC4);ENDSEC;DATA;ENDSEC;END-ISO-10303-21;";
    try std.testing.expectError(error.MalformedToken, RecordStore.initReader(allocator, try allocator.dupe(u8, bare_doc)));
    try std.testing.expectError(error.MalformedToken, schemaNameFromSourceWithDetail(bare_doc, null));

    // Duplicate FILE_SCHEMA statements rejected even when second is valid.
    for ([_][]const u8{
        "ISO-10303-21;HEADER;FILE_SCHEMA(());FILE_SCHEMA(('IFC4'));ENDSEC;DATA;ENDSEC;END-ISO-10303-21;",
        "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));FILE_SCHEMA(('IFC4'));ENDSEC;DATA;ENDSEC;END-ISO-10303-21;",
    }) |dup_doc| {
        var dup_reader_detail: OpenErrorDetail = .{};
        try std.testing.expectError(
            error.MalformedToken,
            RecordStore.initReaderWithDetail(allocator, try allocator.dupe(u8, dup_doc), &dup_reader_detail),
        );
        try std.testing.expect(std.mem.endsWith(u8, dup_reader_detail.slice().?, "duplicate FILE_SCHEMA in header"));
        var dup_edit_detail: OpenErrorDetail = .{};
        try std.testing.expectError(error.MalformedToken, schemaNameFromSourceWithDetail(dup_doc, &dup_edit_detail));
        try std.testing.expect(std.mem.endsWith(u8, dup_edit_detail.slice().?, "duplicate FILE_SCHEMA in header"));
    }

    // Oversized (>64 KiB) schema name does not fail with OffsetOutOfRange.
    {
        const long_name = try allocator.alloc(u8, 70_000);
        defer allocator.free(long_name);
        @memset(long_name, 'X');
        const long_doc = try std.fmt.allocPrint(
            allocator,
            "ISO-10303-21;HEADER;FILE_SCHEMA(('{s}'));ENDSEC;DATA;ENDSEC;END-ISO-10303-21;",
            .{long_name},
        );
        defer allocator.free(long_doc);
        var r = try RecordStore.initReader(allocator, try allocator.dupe(u8, long_doc));
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 70_000), r.schema().len);

        var long_detail: OpenErrorDetail = .{};
        formatUnsupportedSchemaDetail(&long_detail, long_name);
        const msg = long_detail.slice().?;
        try std.testing.expect(std.mem.indexOf(u8, msg, "...'; known: IFC2X3, IFC4, IFC4X3_ADD2") != null);
    }

    // Embedded NUL byte (\X\00) in schema name is escaped so C-string diagnostics never truncate.
    {
        var nul_detail: OpenErrorDetail = .{};
        formatUnsupportedSchemaDetail(&nul_detail, "ABC\\X\\00XYZ");
        const msg = nul_detail.slice().?;
        try std.testing.expect(std.mem.indexOfScalar(u8, msg, 0) == null);
        try std.testing.expectEqualStrings(
            "unknown schema 'ABC\\x00XYZ'; known: IFC2X3, IFC4, IFC4X3_ADD2",
            msg,
        );
    }

    // Malformed escape past known-schema length still fails with MalformedToken (not UnknownSchema).
    {
        const bad_suffix_doc = "ISO-10303-21;HEADER;FILE_SCHEMA(('ABCDEFGHIJKL\\Q\\ZZ'));ENDSEC;DATA;ENDSEC;END-ISO-10303-21;";
        try std.testing.expectError(error.MalformedToken, RecordStore.initReader(allocator, try allocator.dupe(u8, bad_suffix_doc)));
        try std.testing.expectError(error.MalformedToken, schemaNameFromSourceWithDetail(bad_suffix_doc, null));
    }

    // Known schema prefix with trailing character must not falsely match the known schema.
    {
        const prefix_doc = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4X3_ADD2\\N\\X'));ENDSEC;DATA;ENDSEC;END-ISO-10303-21;";
        const raw = try schemaNameFromSourceWithDetail(prefix_doc, null);
        try std.testing.expect(schema_registry.find(raw) == null);
    }

    // Oversized schema with leading \X\00 escape formats decoded sanitized prefix (not raw \X\00).
    {
        const tail = try allocator.alloc(u8, 70_000);
        defer allocator.free(tail);
        @memset(tail, 'A');
        const raw_long = try std.fmt.allocPrint(allocator, "ABC\\X\\00XYZ{s}", .{tail});
        defer allocator.free(raw_long);
        var long_nul_detail: OpenErrorDetail = .{};
        formatUnsupportedSchemaDetail(&long_nul_detail, raw_long);
        const msg = long_nul_detail.slice().?;
        try std.testing.expect(std.mem.indexOfScalar(u8, msg, 0) == null);
        try std.testing.expect(std.mem.startsWith(u8, msg, "unknown schema 'ABC\\x00XYZAAA"));
        try std.testing.expect(std.mem.endsWith(u8, msg, "...'; known: IFC2X3, IFC4, IFC4X3_ADD2"));
    }

    // Split doubled apostrophes inside entity records ('O'\n'Brien', 'O'\r\n'Brien').
    {
        const split_doc =
            "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n" ++
            "#1=IFCORGANIZATION($,'O'\n'Brien',$,$,$);\n" ++
            "#2=IFCORGANIZATION($,'O'\r\n'Brien',$,$,$);\n" ++
            "ENDSEC;END-ISO-10303-21;\n";
        var r = try RecordStore.initReader(allocator, try allocator.dupe(u8, split_doc));
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.count());
        var out_buf: [32]u8 = undefined;
        for (0..2) |row| {
            const raw = r.attrAt(row, 1).?;
            try std.testing.expectEqualStrings("O'Brien", try step_string.decodeStringPayloadStrict(raw[1 .. raw.len - 1], &out_buf));
        }
    }
}
