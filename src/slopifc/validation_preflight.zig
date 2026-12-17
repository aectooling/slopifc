//! Diagnostic-delta preflight (M6 A1b): a complete multiset delta of
//! error-severity findings between a baseline and a candidate validation,
//! independent of how many diagnostics either report copies.
//!
//! Each side runs the shared validator (`validator.validateSource`) with a
//! `Collector`, which keys every finding and coverage row as it is emitted:
//! kind, code, severity, entity ID, attribute, rule and message, without
//! source offsets. A coverage key of a rule-pass row also carries a digest of
//! that row's decoded values (`Key.content`), so an edit inside a value the
//! validator cannot check is a new gap rather than an identical one. Counts
//! are exact up to `key_limit` distinct keys per side.
//!
//! A side is complete when its run did not stop (work budget, cancellation or
//! memory limit) and its collector kept every key. `compare` then decides:
//!
//! - `unknown` when the two sides use different accounting (schema release,
//!   profile or budget version), when either side is incomplete, or when the
//!   candidate meets a coverage gap the baseline did not (a coverage key whose
//!   candidate count exceeds the baseline's). A fixed schema-level gap, such
//!   as the bundled releases' metadata coverage notice, is identical on both
//!   sides and keeps the delta complete over the rules that ran.
//! - otherwise `new_errors` or `no_new_errors`.
//!
//! An `unknown` delta still reports what it proves. New findings are proven
//! when the baseline is complete (its counts are exact, the candidate's are
//! lower bounds); resolved findings when the candidate is complete.
//! Previews are capped by `max_rows`; the counts never are.
const std = @import("std");
const cold_host = @import("cold_host.zig").root_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const validator = cold_host.validator;
const diagnostic_mod = cold_host.parser_diagnostic;

const Allocator = std.mem.Allocator;
const DiagnosticCode = diagnostic_mod.DiagnosticCode;
const Severity = diagnostic_mod.Severity;

/// Distinct keys a side keeps by default. A side past it is incomplete.
pub const default_key_limit: u32 = 1 << 18;

pub const Key = struct {
    kind: validator.Kind,
    code: DiagnosticCode,
    severity: Severity,
    instance_id: ?u64,
    attribute: ?[]const u8,
    rule: ?[]const u8,
    message: []const u8,
    /// A coverage key of a rule-pass row also carries a digest of that row's
    /// decoded values (`validator.State.rowDigest`), so an edit inside a value
    /// the validator cannot check changes the key: the candidate then meets a
    /// gap the baseline lacks, and the delta is `unknown`. An unedited row
    /// decodes to the same values on both sides and keeps its key. Zero for
    /// findings and for rows without an instance (the schema-level notice).
    content: u64 = 0,

    fn order(lhs: Key, rhs: Key) std.math.Order {
        if (lhs.kind != rhs.kind) return std.math.order(@backingInt(lhs.kind), @backingInt(rhs.kind));
        const left_id = lhs.instance_id orelse std.math.maxInt(u64);
        const right_id = rhs.instance_id orelse std.math.maxInt(u64);
        if (left_id != right_id) return std.math.order(left_id, right_id);
        const path = std.mem.order(u8, lhs.attribute orelse "", rhs.attribute orelse "");
        if (path != .eq) return path;
        if (lhs.code != rhs.code) return std.math.order(@backingInt(lhs.code), @backingInt(rhs.code));
        const rule = std.mem.order(u8, lhs.rule orelse "", rhs.rule orelse "");
        if (rule != .eq) return rule;
        if (lhs.severity != rhs.severity) return std.math.order(@backingInt(lhs.severity), @backingInt(rhs.severity));
        const message = std.mem.order(u8, lhs.message, rhs.message);
        if (message != .eq) return message;
        if (lhs.content != rhs.content) return std.math.order(lhs.content, rhs.content);
        if ((lhs.instance_id == null) != (rhs.instance_id == null)) return std.math.order(@intFromBool(lhs.instance_id == null), @intFromBool(rhs.instance_id == null));
        if ((lhs.attribute == null) != (rhs.attribute == null)) return std.math.order(@intFromBool(lhs.attribute == null), @intFromBool(rhs.attribute == null));
        return std.math.order(@intFromBool(lhs.rule == null), @intFromBool(rhs.rule == null));
    }
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        var hasher = std.hash.Wyhash.init(0x6131_62);
        std.hash.autoHash(&hasher, key.kind);
        std.hash.autoHash(&hasher, key.code);
        std.hash.autoHash(&hasher, key.severity);
        std.hash.autoHash(&hasher, key.instance_id);
        hashText(&hasher, key.attribute);
        hashText(&hasher, key.rule);
        hashText(&hasher, key.message);
        std.hash.autoHash(&hasher, key.content);
        return hasher.final();
    }
    pub fn eql(_: KeyContext, lhs: Key, rhs: Key) bool {
        return lhs.kind == rhs.kind and lhs.code == rhs.code and lhs.severity == rhs.severity and
            lhs.instance_id == rhs.instance_id and textEql(lhs.attribute, rhs.attribute) and
            textEql(lhs.rule, rhs.rule) and std.mem.eql(u8, lhs.message, rhs.message) and lhs.content == rhs.content;
    }
    fn hashText(hasher: *std.hash.Wyhash, text: ?[]const u8) void {
        if (text) |value| {
            std.hash.autoHash(hasher, value.len + 1);
            hasher.update(value);
        } else std.hash.autoHash(hasher, @as(usize, 0));
    }
    fn textEql(lhs: ?[]const u8, rhs: ?[]const u8) bool {
        if (lhs == null or rhs == null) return lhs == null and rhs == null;
        return std.mem.eql(u8, lhs.?, rhs.?);
    }
};

const Map = std.HashMapUnmanaged(Key, u64, KeyContext, 80);

/// The bounded multiset one validation run fills. Key text is copied.
///
/// Allocation. The validator passes its run allocator to `add`, so keys are
/// charged to the run's memory limit. That allocator only counts on top of
/// `allocator`, which owns every byte and frees them in `deinit`.
pub const Collector = struct {
    allocator: Allocator,
    key_limit: u32 = default_key_limit,
    map: Map = .empty,
    /// A new key arrived once `key_limit` keys were kept.
    overflow: bool = false,
    /// Occurrences of keys that were not kept.
    dropped: u64 = 0,

    pub fn init(allocator: Allocator, key_limit: u32) Collector {
        return .{ .allocator = allocator, .key_limit = key_limit };
    }

    pub fn deinit(self: *Collector) void {
        var keys = self.map.keyIterator();
        while (keys.next()) |key| freeKey(self.allocator, key.*);
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Collector) u32 {
        return self.map.count();
    }

    /// Count one row. `key` text is borrowed; a new key is copied.
    pub fn add(self: *Collector, run: Allocator, key: Key) Allocator.Error!void {
        if (self.map.getPtr(key)) |occurrences| {
            occurrences.* +|= 1;
            return;
        }
        if (self.map.count() >= self.key_limit) {
            self.overflow = true;
            self.dropped +|= 1;
            return;
        }
        const owned = try copyKey(run, key);
        errdefer freeKey(run, owned);
        try self.map.putNoClobber(run, owned, 1);
    }

    /// A coverage gap that has no diagnostic row of its own: a complex
    /// instance the rule pass skips, or a value whose rule the validator
    /// cannot check (`validator.State.keyedGap`). Keyed by entity, attribute
    /// path, rule and the row's value digest (`Key.content`), with an empty
    /// message.
    pub fn addGap(self: *Collector, run: Allocator, instance_id: u64, attribute: ?[]const u8, rule: []const u8, content: u64) Allocator.Error!void {
        return self.add(run, .{
            .kind = .coverage,
            .code = .unsupported_validation_feature,
            .severity = .error_,
            .instance_id = instance_id,
            .attribute = attribute,
            .rule = rule,
            .message = "",
            .content = content,
        });
    }

    pub fn get(self: *const Collector, key: Key) u64 {
        return self.map.get(key) orelse 0;
    }
};

fn copyKey(allocator: Allocator, key: Key) Allocator.Error!Key {
    var owned = key;
    owned.attribute = if (key.attribute) |text| try allocator.dupe(u8, text) else null;
    errdefer if (owned.attribute) |text| allocator.free(text);
    owned.rule = if (key.rule) |text| try allocator.dupe(u8, text) else null;
    errdefer if (owned.rule) |text| allocator.free(text);
    owned.message = try allocator.dupe(u8, key.message);
    return owned;
}

fn freeKey(allocator: Allocator, key: Key) void {
    if (key.attribute) |text| allocator.free(text);
    if (key.rule) |text| allocator.free(text);
    allocator.free(key.message);
}

/// What makes two sides comparable.
pub const Accounting = struct {
    /// Static registry text (`registry.Entry.release_name`).
    schema_release: []const u8,
    profile: validator.Profile,
    budget_version: validator.BudgetVersion,

    pub fn eql(self: Accounting, other: Accounting) bool {
        return std.mem.eql(u8, self.schema_release, other.schema_release) and
            self.profile == other.profile and self.budget_version == other.budget_version;
    }
};

/// One side's run, without its diagnostics.
pub const Summary = struct {
    input: ?validator.InputStamp,
    verdict: validator.Verdict,
    consumed_work: u64,
    work_budget: ?u64,
    memory_limit: ?usize,
    stop: ?validator.Stop,
    counts: validator.Counts,
    coverage_complete: bool,
    keys: u32,
    key_limit: u32,
    key_limit_reached: bool,

    pub fn complete(self: Summary) bool {
        return self.stop == null and !self.key_limit_reached;
    }
};

/// A side's multiset and summary, owned. A baseline aggregate can be cached
/// and reused for a later candidate (`reusable`).
pub const Aggregate = struct {
    collector: Collector,
    accounting: Accounting,
    summary: Summary,

    /// Take `collector` after the run that produced `report`.
    pub fn finish(collector: Collector, report: *const validator.ValidationReport) Aggregate {
        return .{
            .collector = collector,
            .accounting = .{
                .schema_release = if (report.entry) |entry| entry.release_name else "",
                .profile = report.profile,
                .budget_version = report.budget_version,
            },
            .summary = .{
                .input = report.input,
                .verdict = report.verdict,
                .consumed_work = report.consumed_work,
                .work_budget = report.work_budget,
                .memory_limit = report.memory_limit,
                .stop = report.stop,
                .counts = report.counts,
                .coverage_complete = report.coverage.complete,
                .keys = collector.count(),
                .key_limit = collector.key_limit,
                .key_limit_reached = collector.overflow,
            },
        };
    }

    pub fn deinit(self: *Aggregate) void {
        self.collector.deinit();
        self.* = undefined;
    }

    /// A cached baseline serves a request with the same input stamp,
    /// accounting and limits (key limit, work budget and memory limit), and
    /// only when it is complete. The baseline run is deterministic, so the
    /// warm answer is then the one a cold run of that request gives, byte for
    /// byte: a complete baseline made under looser limits does not serve a
    /// tighter request, which run cold could stop or overflow. An incomplete
    /// baseline is recomputed, so a retry (or a run after a cancellation)
    /// runs again. `max_diagnostics` is not a limit: a baseline copies none.
    pub fn reusable(self: *const Aggregate, input: validator.InputStamp, accounting: Accounting, limits: Limits) bool {
        const stamp = self.summary.input orelse return false;
        if (stamp.owner != input.owner or stamp.revision != input.revision or stamp.storage != input.storage) return false;
        const s = self.summary;
        if (s.key_limit != limits.key_limit or s.work_budget != limits.work_budget or s.memory_limit != limits.memory_limit) return false;
        return self.accounting.eql(accounting) and s.complete();
    }
};

/// The limits a baseline run was made under.
pub const Limits = struct {
    key_limit: u32,
    work_budget: ?u64 = null,
    memory_limit: ?usize = null,
};

pub const Status = enum { new_errors, no_new_errors, unknown };

pub const Reasons = struct {
    incompatible: bool = false,
    baseline_stopped: bool = false,
    candidate_stopped: bool = false,
    baseline_key_limit: bool = false,
    candidate_key_limit: bool = false,
    coverage_changed: bool = false,

    fn any(self: Reasons) bool {
        return self.incompatible or self.baseline_stopped or self.candidate_stopped or
            self.baseline_key_limit or self.candidate_key_limit or self.coverage_changed;
    }

    pub fn jsonStringify(self: Reasons, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginArray();
        inline for (@typeInfo(Reasons).@"struct".field_names) |name| {
            if (@field(self, name)) try json.write(name);
        }
        try json.endArray();
    }
};

/// A preview row. `key` borrows the aggregate it came from.
pub const Entry = struct { key: Key, count: u64 };

pub const Delta = struct {
    allocator: Allocator,
    status: Status,
    reasons: Reasons,
    accounting: Accounting,
    /// Error-severity finding occurrences in the candidate beyond the
    /// baseline (proven when the baseline is complete).
    new_errors: u64,
    /// ... and in the baseline beyond the candidate (proven when the
    /// candidate is complete).
    resolved_errors: u64,
    new_coverage: u64,
    resolved_coverage: u64,
    new: []Entry,
    new_truncated: bool,
    resolved: []Entry,
    resolved_truncated: bool,
    max_rows: usize,

    pub fn deinit(self: *Delta) void {
        self.allocator.free(self.new);
        self.allocator.free(self.resolved);
        self.* = undefined;
    }
};

/// Compare two sides. The delta borrows both aggregates' key text.
pub fn compare(allocator: Allocator, baseline: *const Aggregate, candidate: *const Aggregate, max_rows: usize) Allocator.Error!Delta {
    var reasons: Reasons = .{
        .incompatible = !baseline.accounting.eql(candidate.accounting),
        .baseline_stopped = baseline.summary.stop != null,
        .candidate_stopped = candidate.summary.stop != null,
        .baseline_key_limit = baseline.summary.key_limit_reached,
        .candidate_key_limit = candidate.summary.key_limit_reached,
    };
    // Keys of different schemas or profiles are not comparable.
    const comparable = !reasons.incompatible;
    const new_proven = comparable and baseline.summary.complete();
    const resolved_proven = comparable and candidate.summary.complete();

    var new: std.ArrayList(Entry) = .empty;
    defer new.deinit(allocator);
    var resolved: std.ArrayList(Entry) = .empty;
    defer resolved.deinit(allocator);
    var totals: struct { new_errors: u64 = 0, resolved_errors: u64 = 0, new_coverage: u64 = 0, resolved_coverage: u64 = 0 } = .{};

    if (comparable) {
        var candidate_keys = candidate.collector.map.iterator();
        while (candidate_keys.next()) |item| {
            const have = baseline.collector.get(item.key_ptr.*);
            if (item.value_ptr.* <= have) continue;
            const excess = item.value_ptr.* - have;
            // A candidate gap the baseline lacks may hide a finding, whether
            // or not either side is complete.
            if (item.key_ptr.kind == .coverage) reasons.coverage_changed = true;
            if (!new_proven) continue;
            tally(item.key_ptr.*, excess, &totals.new_errors, &totals.new_coverage);
            try new.append(allocator, .{ .key = item.key_ptr.*, .count = excess });
        }
        if (resolved_proven) {
            var baseline_keys = baseline.collector.map.iterator();
            while (baseline_keys.next()) |item| {
                const have = candidate.collector.get(item.key_ptr.*);
                if (item.value_ptr.* <= have) continue;
                const missing = item.value_ptr.* - have;
                tally(item.key_ptr.*, missing, &totals.resolved_errors, &totals.resolved_coverage);
                try resolved.append(allocator, .{ .key = item.key_ptr.*, .count = missing });
            }
        }
    }
    sortEntries(new.items);
    sortEntries(resolved.items);
    const new_truncated = new.items.len > max_rows;
    const resolved_truncated = resolved.items.len > max_rows;
    new.shrinkRetainingCapacity(@min(new.items.len, max_rows));
    resolved.shrinkRetainingCapacity(@min(resolved.items.len, max_rows));
    const new_rows = try new.toOwnedSlice(allocator);
    errdefer allocator.free(new_rows);
    const resolved_rows = try resolved.toOwnedSlice(allocator);

    const status: Status = if (reasons.any()) .unknown else if (totals.new_errors > 0) .new_errors else .no_new_errors;
    return .{
        .allocator = allocator,
        .status = status,
        .reasons = reasons,
        .accounting = candidate.accounting,
        .new_errors = totals.new_errors,
        .resolved_errors = totals.resolved_errors,
        .new_coverage = totals.new_coverage,
        .resolved_coverage = totals.resolved_coverage,
        .new = new_rows,
        .new_truncated = new_truncated,
        .resolved = resolved_rows,
        .resolved_truncated = resolved_truncated,
        .max_rows = max_rows,
    };
}

fn tally(key: Key, occurrences: u64, errors: *u64, coverage: *u64) void {
    switch (key.kind) {
        .finding => if (key.severity == .error_) {
            errors.* +|= occurrences;
        },
        .coverage => coverage.* +|= occurrences,
        .run_control => {},
    }
}

fn entryLessThan(_: void, lhs: Entry, rhs: Entry) bool {
    return Key.order(lhs.key, rhs.key) == .lt;
}

fn sortEntries(entries: []Entry) void {
    wasm_sort.sortUnstable(Entry, entries, {}, entryLessThan);
}

// ---------------------------------------------------------------------------
// JSON

/// `{"format_version":1,"report":<candidate report>,"delta":<delta>}`: the
/// candidate's own report (format 2) and the delta, from one preflight.
pub fn writeResultJson(writer: *std.Io.Writer, report: *const validator.ValidationReport, delta: *const Delta, baseline: *const Aggregate, candidate: *const Aggregate) std.Io.Writer.Error!void {
    try writer.writeAll("{\"format_version\":1,\"report\":");
    try validator.writeReportJsonV2Body(writer, report);
    try writer.writeAll(",\"delta\":");
    try writeDeltaJson(writer, delta, baseline, candidate);
    try writer.writeAll("}\n");
}

/// Delta format 1. Every count is exact (or a proven bound when `unknown`);
/// the `new` and `resolved` previews hold at most `max_rows` rows each.
pub fn writeDeltaJson(writer: *std.Io.Writer, delta: *const Delta, baseline: *const Aggregate, candidate: *const Aggregate) std.Io.Writer.Error!void {
    try std.json.Stringify.value(.{
        .format_version = @as(u32, 1),
        .status = delta.status,
        .reasons = delta.reasons,
        .profile = "ifc-instance-v1",
        .budget_version = @backingInt(delta.accounting.budget_version),
        .schema_release = delta.accounting.schema_release,
        .baseline = JsonSummary{ .aggregate = baseline },
        .candidate = JsonSummary{ .aggregate = candidate },
        .new_errors = delta.new_errors,
        .resolved_errors = delta.resolved_errors,
        .new_coverage = delta.new_coverage,
        .resolved_coverage = delta.resolved_coverage,
        .max_rows = delta.max_rows,
        .new = JsonEntries{ .items = delta.new },
        .new_truncated = delta.new_truncated,
        .resolved = JsonEntries{ .items = delta.resolved },
        .resolved_truncated = delta.resolved_truncated,
    }, .{}, writer);
}

const JsonSummary = struct {
    aggregate: *const Aggregate,

    pub fn jsonStringify(self: JsonSummary, json: *std.json.Stringify) std.Io.Writer.Error!void {
        const s = self.aggregate.summary;
        try json.write(.{
            .input = if (s.input) |stamp| validator.JsonStamp.of(stamp) else null,
            .schema_release = self.aggregate.accounting.schema_release,
            .verdict = s.verdict,
            .consumed_work = s.consumed_work,
            .limits = .{ .work_budget = s.work_budget, .memory_limit = s.memory_limit, .key_limit = s.key_limit },
            .stop = s.stop,
            .counts = s.counts,
            .coverage_complete = s.coverage_complete,
            .keys = s.keys,
            .key_limit_reached = s.key_limit_reached,
            .complete = s.complete(),
        });
    }
};

const JsonEntries = struct {
    items: []const Entry,

    pub fn jsonStringify(self: JsonEntries, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginArray();
        for (self.items) |entry| {
            var id_buffer: [20]u8 = undefined;
            const key = entry.key;
            try json.write(.{
                .kind = key.kind,
                .code = @backingInt(key.code),
                .name = @tagName(key.code),
                .severity = if (key.severity == .error_) "error" else "warning",
                .instance_id = if (key.instance_id) |id| std.fmt.bufPrint(&id_buffer, "{d}", .{id}) catch unreachable else null,
                .attribute_path = key.attribute,
                .rule_id = key.rule,
                .message = key.message,
                .count = entry.count,
            });
        }
        try json.endArray();
    }
};

// ---------------------------------------------------------------------------
// Wire request (native `SlopIfcEditValidateRequest`, WASM validate exports)

pub const flag_work_budget: u32 = 1 << 0;
pub const flag_memory_limit: u32 = 1 << 1;
pub const flag_expected_stamp: u32 = 1 << 2;
const known_flags = flag_work_budget | flag_memory_limit | flag_expected_stamp;
pub const profile_ifc_instance_v1: u32 = 1;

/// One validate or preflight request, 72 bytes, little-endian on both
/// transports. `descriptor_size` must be exactly its size; a later
/// extension accepts both sizes.
pub const WireRequest = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(WireRequest),
    profile: u32 = profile_ifc_instance_v1,
    /// 1 (legacy v1 report and accounting) or 2.
    budget_version: u32 = 2,
    flags: u32 = 0,
    /// Preflight keys kept per side; 0 is `default_key_limit`.
    key_limit: u32 = 0,
    /// Copied diagnostics, and rows per delta preview.
    max_diagnostics: u64 = 1_000,
    work_budget: u64 = 0,
    memory_limit: u64 = 0,
    /// EXPECTED_STAMP: the current (candidate) revision must be this one.
    owner_generation: u64 = 0,
    revision: u64 = 0,
    storage_generation: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(WireRequest) == 72);
    std.debug.assert(@offsetOf(WireRequest, "max_diagnostics") == 24);
    std.debug.assert(@offsetOf(WireRequest, "owner_generation") == 48);
}

pub const Decoded = struct {
    options: validator.Options,
    key_limit: u32,
    expected: ?validator.InputStamp,
};

pub fn decodeWire(request: *const WireRequest) error{InvalidArgument}!Decoded {
    const r = request.*;
    if (r.abi_version != 1 or r.descriptor_size != @sizeOf(WireRequest)) return error.InvalidArgument;
    if (r.profile != profile_ifc_instance_v1 or r.flags & ~known_flags != 0) return error.InvalidArgument;
    const version: validator.BudgetVersion = switch (r.budget_version) {
        1 => .v1,
        2 => .v2,
        else => return error.InvalidArgument,
    };
    return .{
        .options = .{
            .max_diagnostics = std.math.cast(usize, r.max_diagnostics) orelse std.math.maxInt(usize),
            .work_budget = if (r.flags & flag_work_budget != 0) r.work_budget else null,
            .budget_version = version,
            .memory_limit = if (r.flags & flag_memory_limit != 0) std.math.cast(usize, r.memory_limit) orelse std.math.maxInt(usize) else null,
        },
        .key_limit = if (r.key_limit == 0) default_key_limit else r.key_limit,
        .expected = if (r.flags & flag_expected_stamp != 0) .{ .owner = r.owner_generation, .revision = r.revision, .storage = r.storage_generation } else null,
    };
}

// ---------------------------------------------------------------------------
// Driver

/// One side's run: the report (diagnostics capped by `options`) and its
/// aggregate. On error nothing is retained.
pub fn Side(comptime Source: type) type {
    return struct {
        pub fn run(allocator: Allocator, source: *Source, schema: validator.BoundSchema, options: validator.Options, key_limit: u32) !struct { report: validator.ValidationReport, aggregate: Aggregate } {
            var collector = Collector.init(allocator, key_limit);
            errdefer collector.deinit();
            var request = options;
            request.collector = &collector;
            var report = try validator.validateSource(Source, allocator, source, schema, request);
            return .{ .report = report, .aggregate = Aggregate.finish(collector, &report) };
        }
    };
}
