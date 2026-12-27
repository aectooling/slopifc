//! Live validation (M4-D): the eager `ifc-instance-v1` validator over a
//! pinned revision, without saving, reopening or projecting the model.
//!
//! The shared passes in `validator.validateSource` read the pinned revision's
//! saved-order row stream. Each rule-pass row is tokenized from its effective
//! record bytes into a bounded per-row argument arena, using the parser's
//! argument decoder, so attribute, aggregate, SELECT and reference checks see
//! the same values as a validation of the saved and reopened file.
//!
//! IDs. An edit owner refuses duplicate Express IDs when it opens, and edits
//! keep IDs unique, so the owner lookup proves uniqueness. The ID pass still
//! charges one v1 work unit per live row in saved order, keeping both inputs'
//! work stops identical, but builds no ID summary. References resolve through
//! `Borrow.byId`.
//!
//! Memory. Working memory is the UNIQUE index, copies of UNIQUE key strings
//! that a row decoded (escaped text), one row's argument tree and finding
//! messages while they are keyed; copied diagnostics belong to the report
//! (`validator.Options.memory_limit`). The record bytes stay in the pinned
//! base or overlay bodies.
//!
//! Text encoding matches the saved file's: the base encoding, adjusted for
//! edited bytes. A UTF-8 BOM base stays UTF-8. Otherwise the file is legacy
//! (ISO 8859-1) exactly when a byte >= 0x80 survives in the bytes the
//! minimal-diff writer emits (`writer.Cursor`):
//! - the effective header and the base bytes around the DATA records;
//! - every untouched base record, with its trailing trivia;
//! - the trailing trivia of every touched base row, replaced or deleted,
//!   which the writer keeps after the edited statement (or its tombstone);
//! - the statement of every edited or appended body, without its trailing
//!   trivia, which the writer strips.
//! The ID pass visits every live row, so it settles this before the rule
//! pass needs it.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const pin = cold_host.pin;
const validator = cold_host.validator;
const entity = cold_host.parser_entity_instance;
const tokenizer = cold_host.parser_step_tokenizer;
const character_decoder = cold_host.parser_character_decoder;
const statementEnd = cold_host.writer.statementEnd;
const preflight = cold_host.validation_preflight;
const header_parser = cold_host.parser_header;

const Argument = entity.Argument;
const Tokenizer = tokenizer.Tokenizer;
const OpenErrorDetail = cold_host.parser_record_store.OpenErrorDetail;

pub const Options = validator.Options;

/// A report plus the revision it describes.
pub const Report = struct {
    report: validator.ValidationReport,
    stamp: pin.Stamp,

    pub fn deinit(self: *Report) void {
        self.report.deinit();
        self.* = undefined;
    }
};

/// Row arena capacity kept between rows. A larger row frees its excess.
/// Tests keep none by default, so the testing allocator poisons every
/// finished row and a key that borrowed one fails its comparison; a test
/// sets `LiveSource.retained_row_bytes` to exercise production retention.
///
/// A memory-limited run retains nothing: shrinking a retained block can
/// allocate a fresh one inside `reset`, where a refusal would be swallowed
/// yet still counted, and a later genuine child failure would then be
/// reported as a memory stop. Without retention a reset only frees.
pub const production_retained_row_bytes: usize = 1 << 20;
const default_retained_row_bytes: usize = if (@import("builtin").is_test) 0 else production_retained_row_bytes;

/// The pinned row source for `validator.validateSource`.
pub const LiveSource = struct {
    borrow: *const pin.Borrow,
    /// Between `begin` and `end` the arenas allocate from the run allocator,
    /// which a memory limit counts; otherwise from this one.
    allocator: std.mem.Allocator,
    row_arena: std.heap.ArenaAllocator,
    /// UNIQUE key strings decoded into a row arena, kept for the whole call.
    key_arena: std.heap.ArenaAllocator,
    /// The current rule-pass record and its tokenizer, positioned at the
    /// argument list once `head` has read the type keyword.
    record: []const u8 = &.{},
    tokens: Tokenizer = undefined,
    failed_row: ?pin.Row = null,
    encoding: EncodingScan,
    retained_row_bytes: usize = default_retained_row_bytes,
    /// Set by `begin` for a memory-limited run: retain nothing.
    limited: bool = false,

    pub const Rows = struct {
        inner: pin.Rows,
        pub inline fn next(self: *Rows) error{ClosedModel}!?pin.Row {
            return self.inner.next();
        }
    };

    pub fn init(allocator: std.mem.Allocator, borrow: *const pin.Borrow) !LiveSource {
        return .{
            .borrow = borrow,
            .allocator = allocator,
            .row_arena = .init(allocator),
            .key_arena = .init(allocator),
            .encoding = try .init(borrow),
        };
    }
    pub fn deinit(self: *LiveSource) void {
        self.row_arena.deinit();
        self.key_arena.deinit();
        self.* = undefined;
    }

    pub fn count(self: *const LiveSource) usize {
        return self.borrow.count();
    }
    /// No ID summary: the owner lookup supplies unique IDs.
    pub fn reserveIds(_: *LiveSource, _: std.mem.Allocator, _: usize) error{}!void {}
    pub fn begin(self: *LiveSource, allocator: std.mem.Allocator, _: validator.BoundSchema, limited: bool) error{}!void {
        self.limited = limited;
        self.resetArenas(allocator);
    }
    pub fn end(self: *LiveSource, _: std.mem.Allocator) void {
        self.limited = false;
        self.resetArenas(self.allocator);
    }
    fn resetArenas(self: *LiveSource, allocator: std.mem.Allocator) void {
        self.row_arena.deinit();
        self.key_arena.deinit();
        self.row_arena = .init(allocator);
        self.key_arena = .init(allocator);
    }
    /// The effective header as a reopen parses it.
    pub fn headerFields(self: *const LiveSource, allocator: std.mem.Allocator) !u64 {
        return headerFieldsOf(allocator, self.borrow);
    }
    pub fn rows(self: *const LiveSource) Rows {
        return .{ .inner = self.borrow.rows() };
    }
    /// One logical ID-pass unit, already charged by the caller.
    pub fn indexRow(self: *LiveSource, _: *validator.State, row: pin.Row) !void {
        try self.encoding.visit(self.borrow.record(row));
    }
    pub fn legacyEncoding(self: *const LiveSource) bool {
        return self.encoding.legacy();
    }

    /// Read `#id=KEYWORD` from the effective record. Every live record is a
    /// simple instance: edit owners refuse a complex instance (`#id=(...)`)
    /// at open, and edits cannot create one.
    pub fn head(self: *LiveSource, row: pin.Row) !validator.RecordHead {
        self.record = self.borrow.record(row);
        self.tokens = Tokenizer.init(self.record);
        errdefer self.failed_row = row;
        if (try self.tokens.next() != .ref_) return error.MalformedToken;
        if (try self.tokens.next() != .equals) return error.MalformedToken;
        const kind = try self.tokens.next();
        std.debug.assert(kind != .l_paren);
        if (kind != .keyword or tokenizer.isExchangeMarker(kind.keyword)) return error.MalformedToken;
        const type_id = if (row.type_id < self.borrow.schema().entityCount()) row.type_id else null;
        return .{ .id = row.id, .type_name = kind.keyword, .type_id = type_id };
    }

    /// Decode the record's arguments into the row arena, as the eager parser
    /// does for the same statement.
    pub fn args(self: *LiveSource, row: pin.Row) ![]const Argument {
        errdefer self.failed_row = row;
        const arena = self.row_arena.allocator();
        var top: std.ArrayListUnmanaged(Argument) = .empty;
        var nested: std.ArrayListUnmanaged(Argument) = .empty;
        _ = try entity.parseArgsInto(&self.tokens, arena, &top, &nested);
        if (try self.tokens.next() != .semicolon) return error.MalformedToken;
        return top.items;
    }
    /// Only an unchanged snapshot and a tokenizer borrowing the indexed
    /// row itself can give a physical position in the input file.
    fn describeFailure(self: *const LiveSource, detail: *OpenErrorDetail, err: anyerror) void {
        const row = self.failed_row orelse return;
        // The row reader can omit a header-only overlay. Its replacement
        // may change both byte offsets and line numbers of every record.
        if (self.borrow.snapshot.overlay()) |overlay| if (!overlay.baseReadable() or overlay.header != null) return;
        const store = self.borrow.reader().file;
        const original = store.recordAt(row.slot) orelse return;
        if (original.ptr != self.tokens.buf.ptr or original.len != self.tokens.buf.len) return;
        const reason = switch (err) {
            inline error.MalformedToken, error.UnexpectedEof, error.NestingLimit, error.ValueOutOfRange, error.UnsupportedFeature, error.InvalidEncoding => |cause| cold_host.parser.Error_.describe(cause),
            else => return,
        };
        detail.bom_len = store.owned.len - store.source.len;
        detail.at(store.source, store.recordStart(row.slot) + self.tokens.diagnostic_pos, row.id, err, reason);
    }

    pub fn endRow(self: *LiveSource) void {
        _ = self.row_arena.reset(if (self.limited) .free_all else .{ .retain_with_limit = self.retained_row_bytes });
        self.record = &.{};
    }

    pub fn get(self: *const LiveSource, id: u64) ?validator.IdInfo {
        const row = self.borrow.byId(id) orelse return null;
        const type_id = if (row.type_id < self.borrow.schema().entityCount()) row.type_id else null;
        return .{ .count = 1, .type_id = type_id };
    }

    /// Undecoded text slices the pinned record, which outlives the call.
    /// Decoded text lives in the row arena, so copy it before the row ends.
    pub fn keepKey(self: *LiveSource, key: *validator.UniqueKey) !void {
        const start = @intFromPtr(self.record.ptr);
        for (key.parts[0..key.count]) |*part| switch (part.*) {
            .string => |text| {
                const at = @intFromPtr(text.ptr);
                if (at >= start and at + text.len <= start + self.record.len) continue;
                part.* = .{ .string = try self.key_arena.allocator().dupe(u8, text) };
            },
            .ref_ => {},
        };
    }
};

/// Settles whether the saved form of a pinned revision is legacy encoded.
pub const EncodingScan = struct {
    /// The base has a UTF-8 BOM, which the saved file keeps.
    utf8: bool,
    /// The base itself has a byte >= 0x80, so surviving base rows can carry one.
    base_high: bool,
    /// The base source, to tell base record bytes from edited bodies.
    base: []const u8,
    high: bool,

    pub fn init(borrow: *const pin.Borrow) !EncodingScan {
        const store = borrow.snapshot.reader.file;
        const base_encoding = character_decoder.classify(store.owned);
        var self: EncodingScan = .{
            .utf8 = base_encoding == .utf8,
            .base_high = base_encoding == .iso_8859_1,
            .base = store.source,
            .high = false,
        };
        if (self.utf8) return self;
        const header = try borrow.header();
        for (header.spans) |span| self.high = self.high or hasHigh(span);
        if (!self.base_high or self.high) return self;
        // Base bytes the writer keeps around the records: from the header's
        // ENDSEC to the first record, and after the last one.
        const rows: usize = store.count();
        const header_end = try pin.headerEnd(store.source);
        const first = if (rows == 0) store.source.len else store.recordStart(0);
        const last = if (rows == 0) store.source.len else store.recordStart(rows - 1) + store.recordLen(rows - 1);
        self.high = hasHigh(store.source[header_end..@max(header_end, first)]) or hasHigh(store.source[last..]);
        // A touched base row's trailing trivia survives whatever replaced or
        // deleted its statement. O(touched rows), and only for a legacy base.
        const overlay = borrow.snapshot.overlay() orelse return self;
        var touched = overlay.touched.iterator(.{});
        while (!self.high) {
            const row = touched.next() orelse break;
            const record = store.recordAt(@intCast(row)).?;
            self.high = hasHigh(record[try statementEnd(record)..]);
        }
        return self;
    }

    pub fn visit(self: *EncodingScan, record: []const u8) !void {
        if (self.utf8 or self.high) return;
        const at = @intFromPtr(record.ptr);
        const base_start = @intFromPtr(self.base.ptr);
        const in_base = at >= base_start and at + record.len <= base_start + self.base.len;
        if (in_base) {
            // The writer copies a base record and its trivia verbatim. An
            // ASCII base contributes no high byte.
            self.high = self.base_high and hasHigh(record);
        } else {
            // An edited or appended body: the writer emits its statement only.
            self.high = hasHigh(record[0..try statementEnd(record)]);
        }
    }

    fn legacy(self: *const EncodingScan) bool {
        return !self.utf8 and self.high;
    }

    /// The saved file's classification, as `character_decoder.classify` would
    /// report it after every live record was visited (M4-C projections).
    pub fn encoding(self: *const EncodingScan) character_decoder.Encoding {
        if (self.utf8) return .utf8;
        return if (self.high) .iso_8859_1 else .ascii;
    }

    fn hasHigh(bytes: []const u8) bool {
        for (bytes) |byte| if (byte >= 0x80) return true;
        return false;
    }
};

/// The input stamp a live report carries.
pub fn inputOf(borrow: *const pin.Borrow) validator.InputStamp {
    const stamp = borrow.stamp();
    return .{ .owner = stamp.owner, .revision = stamp.revision, .storage = stamp.storage };
}

/// Validate the borrowed revision with an already bound schema. The report
/// carries the pin stamp as its input.
pub fn validate(
    allocator: std.mem.Allocator,
    borrow: *const pin.Borrow,
    schema: validator.BoundSchema,
    options: Options,
) !Report {
    var source = try LiveSource.init(allocator, borrow);
    defer source.deinit();
    var request = options;
    request.input = inputOf(borrow);
    return .{
        .report = try validator.validateSource(LiveSource, allocator, &source, schema, request),
        .stamp = borrow.stamp(),
    };
}

/// The bound schema of the pinned revision, as a reopened file declares it.
pub fn bind(borrow: *const pin.Borrow) !validator.BoundSchema {
    return validator.bind(borrow.schemaName());
}

/// Write the JSON report of `options.budget_version` (format 1 or 2),
/// identical to validating the saved file, apart from v2's input stamp.
pub fn writeJson(allocator: std.mem.Allocator, writer: *std.Io.Writer, borrow: *const pin.Borrow, options: Options) !void {
    return writeJsonWithDetail(allocator, writer, borrow, options, null);
}

fn writeJsonWithDetail(allocator: std.mem.Allocator, writer: *std.Io.Writer, borrow: *const pin.Borrow, options: Options, detail: ?*OpenErrorDetail) !void {
    var source = try LiveSource.init(allocator, borrow);
    defer source.deinit();
    var request = options;
    request.input = inputOf(borrow);
    validator.writeSourceJson(LiveSource, allocator, writer, borrow.schemaName(), &source, request) catch |err| {
        if (detail) |d| source.describeFailure(d, err);
        return err;
    };
}

/// Owned JSON, independent of the pin. Writer failure means OOM here.
pub fn json(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options) ![:0]u8 {
    return jsonWithDetail(allocator, borrow, options, null);
}

pub fn jsonWithDetail(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options, detail: ?*OpenErrorDetail) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeJsonWithDetail(allocator, &output.writer, borrow, options, detail) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return output.toOwnedSliceSentinel(0);
}

/// Header fields of the pinned revision, as v2 charges them: the effective
/// header parsed the way a reopen parses it. The scratch copy is charged to
/// `allocator` (the run allocator) and released before returning.
pub fn headerFieldsOf(allocator: std.mem.Allocator, borrow: *const pin.Borrow) !u64 {
    const header = try borrow.header();
    const bytes = try allocator.alloc(u8, header.len());
    defer allocator.free(bytes);
    var at: usize = 0;
    for (header.spans) |span| {
        @memcpy(bytes[at..][0..span.len], span);
        at += span.len;
    }
    const bom = "\xEF\xBB\xBF";
    const text = if (std.mem.startsWith(u8, bytes, bom)) bytes[bom.len..] else bytes;
    var tokens = Tokenizer.init(text);
    while (true) {
        const token = try tokens.next();
        if (token == .eof) return 0;
        if (token == .keyword and std.ascii.eqlIgnoreCase(token.keyword, "HEADER")) break;
    }
    if (try tokens.next() != .semicolon) return error.MalformedToken;
    var parsed = header_parser.Header.init(allocator);
    defer parsed.deinit();
    try header_parser.parse(&tokens, &parsed);
    return validator.headerFieldCount(&parsed);
}

// ---------------------------------------------------------------------------
// Diagnostic-delta preflight (M6 A1b)

/// One side of a preflight over a pinned revision: its report (diagnostics
/// capped by `options.max_diagnostics`) and its keyed aggregate.
pub const Side = struct {
    report: validator.ValidationReport,
    aggregate: preflight.Aggregate,

    pub fn deinit(self: *Side) void {
        self.report.deinit();
        self.aggregate.deinit();
        self.* = undefined;
    }
};

/// Validate the borrowed revision and key every finding and coverage row.
/// The aggregate's input is the pin stamp, so it can serve as a cached
/// baseline (`Aggregate.reusable`).
pub fn collect(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options, key_limit: u32) !Side {
    const schema = try bind(borrow);
    var source = try LiveSource.init(allocator, borrow);
    defer source.deinit();
    var request = options;
    request.input = inputOf(borrow);
    const side = try preflight.Side(LiveSource).run(allocator, &source, schema, request, key_limit);
    return .{ .report = side.report, .aggregate = side.aggregate };
}

/// A baseline side: the aggregate only (no diagnostic copies).
pub fn collectBaseline(allocator: std.mem.Allocator, borrow: *const pin.Borrow, options: Options, key_limit: u32) !preflight.Aggregate {
    var request = options;
    request.max_diagnostics = 0;
    var side = try collect(allocator, borrow, request, key_limit);
    side.report.deinit();
    return side.aggregate;
}

/// A candidate's report, aggregate and delta against `baseline`. The delta
/// borrows the baseline's key text: keep the baseline alive while it is used.
pub const Preflight = struct {
    candidate: Side,
    delta: preflight.Delta,

    pub fn deinit(self: *Preflight) void {
        self.delta.deinit();
        self.candidate.deinit();
        self.* = undefined;
    }

    pub fn writeJson(self: *const Preflight, writer: *std.Io.Writer, baseline: *const preflight.Aggregate) std.Io.Writer.Error!void {
        return preflight.writeResultJson(writer, &self.candidate.report, &self.delta, baseline, &self.candidate.aggregate);
    }
};

/// Validate the candidate and compare it with `baseline`. Delta previews
/// hold at most `options.max_diagnostics` rows each, as the report does.
pub fn preflightAgainst(allocator: std.mem.Allocator, baseline: *const preflight.Aggregate, candidate: *const pin.Borrow, options: Options, key_limit: u32) !Preflight {
    var side = try collect(allocator, candidate, options, key_limit);
    errdefer side.deinit();
    const delta = try preflight.compare(allocator, baseline, &side.aggregate, options.max_diagnostics);
    return .{ .candidate = side, .delta = delta };
}

/// Baseline and candidate in one call, as owned JSON.
pub fn preflightJson(allocator: std.mem.Allocator, baseline: *const pin.Borrow, candidate: *const pin.Borrow, options: Options, key_limit: u32) ![:0]u8 {
    var base = try collectBaseline(allocator, baseline, options, key_limit);
    defer base.deinit();
    var result = try preflightAgainst(allocator, &base, candidate, options, key_limit);
    defer result.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    result.writeJson(&output.writer, &base) catch return error.OutOfMemory;
    return output.toOwnedSliceSentinel(0);
}
