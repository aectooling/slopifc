//! Bounded IFC instance validation, separate from schema-neutral parsing.

const repeat = cold_host.testing_repeat.repeat;
const std = @import("std");
const cold_host = @import("cold_host.zig").root_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const parser = cold_host.parser;
const diagnostic_mod = cold_host.parser_diagnostic;
const metadata = cold_host.schema_metadata;
const registry = cold_host.schema_registry;
const validation_types = metadata.validation_types;

const IfcFile = parser.IfcFile;
const Argument = parser.Argument;
const ArgumentValue = parser.ArgumentValue;
const Diagnostic = diagnostic_mod.Diagnostic;

pub const Profile = enum { ifc_instance_v1 };
pub const Verdict = enum { valid, invalid, indeterminate };

pub const Cancellation = struct {
    context: *const anyopaque,
    is_cancelled: *const fn (*const anyopaque) bool,
};

/// Work accounting. Version 1 is the legacy eager accounting: one unit per
/// row in the ID pass and one per row in the rule pass. Version 2 (M6 A1b)
/// adds, in this order, one unit per header field before the ID pass, and,
/// inside the rule pass, one per value token (every attribute slot and every
/// nested value visited) and one per rule member visit (each member an
/// aggregate UNIQUE rule hashes or records, each entity UNIQUE rule, each
/// inverse minimum seeded, each FOR member visited, each bound checked,
/// each hierarchy member collected and each stored edge traversed).
/// Every source charges the same units in the same order and stops before
/// the next unit once the budget is spent.
pub const BudgetVersion = enum(u8) { v1 = 1, v2 = 2 };

/// The report row classes of the v2 contract. Only findings decide
/// `invalid`; coverage notices and run-control stops decide completeness.
pub const Kind = enum { finding, coverage, run_control };

pub fn kindOf(code: diagnostic_mod.DiagnosticCode) Kind {
    return switch (code) {
        .unsupported_validation_feature => .coverage,
        .cancelled, .work_budget_exhausted, .memory_limit_exceeded => .run_control,
        else => .finding,
    };
}

/// The pass that asked for the unit that was not available.
pub const Pass = enum { header, id_pass, rule_pass };
pub const StopReason = enum { work_budget_exhausted, cancelled, memory_limit_exceeded };
pub const Stop = struct { pass: Pass, reason: StopReason };

/// Observed rows by class. Error and warning counts are findings only.
pub const Counts = struct {
    error_findings: u64 = 0,
    warning_findings: u64 = 0,
    coverage: u64 = 0,
    run_control: u64 = 0,
};

/// Schema-level profile coverage plus whether this run met a coverage gap.
pub const Coverage = struct {
    entities: u32,
    covered_entities: u32,
    /// No requested rule went unchecked: no coverage notice, no unsupported
    /// value, bound or key. Stops are reported separately in `stop`.
    complete: bool,
};

/// The revision a live report describes; null for an eager file.
pub const InputStamp = struct { owner: u64, revision: u64, storage: u64 };

pub const Options = struct {
    profile: Profile = .ifc_instance_v1,
    max_diagnostics: usize = 1_000,
    /// Version 1 charges one unit per record indexed and per record
    /// validated; version 2 also charges header fields, value tokens and rule
    /// member visits (`BudgetVersion`). Not a wall-clock limit.
    work_budget: ?u64 = null,
    cancellation: ?Cancellation = null,
    budget_version: BudgetVersion = .v1,
    /// Working-memory limit in requested bytes: row scratch, the ID summary,
    /// the UNIQUE index, key copies, inverse counts, hierarchy graphs, aggregate scratch, finding messages
    /// while they are keyed, and preflight keys. Reaching it stops the run
    /// (`memory_limit_exceeded`, a run-control stop), as a work budget does;
    /// it is not an error.
    ///
    /// Copied diagnostics are not working memory. `max_diagnostics` bounds
    /// them, and they come from the report allocator, never from this limit,
    /// so the cap cannot change counts, coverage, the stop or a preflight
    /// delta: a run charges the same bytes at the same points whatever it
    /// copies.
    memory_limit: ?usize = null,
    /// Receives every finding and coverage row as it is emitted, whatever
    /// `max_diagnostics` copies (`validation_preflight.zig`).
    collector: ?*preflight.Collector = null,
    /// Echoed into the report; it does not change validation.
    input: ?InputStamp = null,
};

const preflight = cold_host.validation_preflight;

/// Rule families of the bundled schemas that `ifc-instance-v1` does not run,
/// reported as omissions with their section counts.
pub const Omission = struct { rule: []const u8, sections: u32 };
pub fn omissions(entry: *const registry.Entry) [4]Omission {
    const inventory = entry.inventory;
    return .{
        .{ .rule = "where", .sections = inventory.where_sections },
        .{ .rule = "derive", .sections = inventory.derive_sections },
        .{ .rule = "global", .sections = inventory.global_rules },
        .{ .rule = "function", .sections = inventory.functions },
    };
}

pub const BoundSchema = struct {
    metadata: metadata.Schema,
    entry: *const registry.Entry,
};

pub fn bind(declared_name: []const u8) parser.Error!BoundSchema {
    const entry = registry.find(declared_name) orelse return parser.Error.UnsupportedSchema;
    return .{
        .metadata = switch (entry.release) {
            .ifc2x3_tc1 => .ifc2x3,
            .ifc4_add2_tc1 => .ifc4,
            .ifc4x3_add2 => .ifc4x3_add2,
        },
        .entry = entry,
    };
}

pub const ValidationReport = struct {
    allocator: std.mem.Allocator,
    verdict: Verdict,
    profile: Profile,
    schema_release: []const u8,
    diagnostics: []Diagnostic,
    stored_count: usize,
    observed_count: u64,
    truncated: bool,
    /// The fields below extend v1 in memory; v1 JSON omits them.
    budget_version: BudgetVersion = .v1,
    /// Units charged under `budget_version`, up to the stop.
    consumed_work: u64 = 0,
    work_budget: ?u64 = null,
    memory_limit: ?usize = null,
    stop: ?Stop = null,
    counts: Counts = .{},
    coverage: Coverage = .{ .entities = 0, .covered_entities = 0, .complete = false },
    /// The registry entry, for omissions. Static.
    entry: ?*const registry.Entry = null,
    input: ?InputStamp = null,
    /// Requested working-memory peak of the run, in bytes.
    memory_peak: usize = 0,

    pub fn deinit(self: *ValidationReport) void {
        for (self.diagnostics) |*diagnostic| diagnostic.deinit(self.allocator);
        self.allocator.free(self.diagnostics);
        self.allocator.free(self.schema_release);
        self.* = undefined;
    }
};

/// The report in the JSON format of its budget version: v1 reports keep
/// format 1 byte for byte; v2 reports write format 2 (`writeReportJsonV2`).
pub fn writeReportJson(writer: *std.Io.Writer, report: *const ValidationReport) std.Io.Writer.Error!void {
    if (report.budget_version == .v2) return writeReportJsonV2(writer, report);
    return writeReportJsonV1(writer, report);
}

/// JSON report format v1. Serialization borrows the report and allocates no
/// intermediate diagnostic copies. Express IDs are decimal strings so consumers
/// using IEEE-754 numbers can preserve all u64 values.
pub fn writeReportJsonV1(writer: *std.Io.Writer, report: *const ValidationReport) std.Io.Writer.Error!void {
    try std.json.Stringify.value(JsonReport{
        .phase = .validate,
        .verdict = report.verdict,
        .schema_release = report.schema_release,
        .stored_count = report.stored_count,
        .observed_count = report.observed_count,
        .truncated = report.truncated,
        .diagnostics = .{ .items = report.diagnostics },
    }, .{}, writer);
    try writer.writeByte('\n');
}

/// Parse/bind failures use the same envelope, with no validation verdict.
pub fn writeFailureJson(writer: *std.Io.Writer, phase: diagnostic_mod.DiagnosticPhase, diagnostics: []const Diagnostic) std.Io.Writer.Error!void {
    try std.json.Stringify.value(JsonReport{
        .phase = phase,
        .stored_count = diagnostics.len,
        .observed_count = diagnostics.len,
        .diagnostics = .{ .items = diagnostics },
    }, .{}, writer);
    try writer.writeByte('\n');
}

/// Validate an already parsed full file. Bind failures are reports, not verdicts.
/// This does not repeat the strict exchange-structure checks performed by the CLI.
pub fn writeFileJson(allocator: std.mem.Allocator, writer: *std.Io.Writer, file: *const IfcFile, options: Options) !void {
    var source: FileSource = .{ .file = file };
    return writeSourceJson(FileSource, allocator, writer, file.header.schemaName(), &source, options);
}

/// Bind `declared_schema`, then validate `source` (see `validateSource`) and
/// write its v1 report. A missing or unsupported schema writes a bind failure.
pub fn writeSourceJson(
    comptime Source: type,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    declared_schema: ?[]const u8,
    source: *Source,
    options: Options,
) !void {
    const failed: *const fn (*std.Io.Writer, usize, Diagnostic) std.Io.Writer.Error!void =
        if (options.budget_version == .v2) &writeBindFailureJsonV2 else &writeBindFailureJson;
    const declared = declared_schema orelse return failed(writer, options.max_diagnostics, .{
        .code = .missing_section,
        .phase = .bind,
        .severity = .error_,
        .message = "missing declared schema",
    });
    const schema = bind(declared) catch return failed(writer, options.max_diagnostics, .{
        .code = .unsupported_schema,
        .phase = .bind,
        .severity = .error_,
        .declared_schema_name = declared,
        .message = "unsupported declared schema",
    });
    var report = try validateSource(Source, allocator, source, schema, options);
    defer report.deinit();
    try writeReportJson(writer, &report);
}

/// Owned UTF-8 JSON, independent of the file. Writer failure means OOM here.
pub fn fileJson(allocator: std.mem.Allocator, file: *const IfcFile, options: Options) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeFileJson(allocator, &output.writer, file, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return output.toOwnedSliceSentinel(0);
}

pub fn writeBindFailureJson(writer: *std.Io.Writer, max_diagnostics: usize, diagnostic: Diagnostic) std.Io.Writer.Error!void {
    if (max_diagnostics > 0) return writeFailureJson(writer, .bind, &.{diagnostic});
    try std.json.Stringify.value(JsonReport{
        .phase = .bind,
        .stored_count = 0,
        .observed_count = 1,
        .truncated = true,
        .diagnostics = .{ .items = &.{} },
    }, .{}, writer);
    try writer.writeByte('\n');
}

const JsonReport = struct {
    format_version: u32 = 1,
    phase: diagnostic_mod.DiagnosticPhase,
    profile: []const u8 = "ifc-instance-v1",
    verdict: ?Verdict = null,
    schema_release: ?[]const u8 = null,
    stored_count: usize,
    observed_count: u64,
    truncated: bool = false,
    diagnostics: JsonDiagnostics,
};

const JsonDiagnostics = struct {
    items: []const Diagnostic,
    /// Format 2 adds each row's `kind`.
    kinds: bool = false,

    pub fn jsonStringify(self: JsonDiagnostics, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginArray();
        for (self.items) |diagnostic| {
            var id_buffer: [20]u8 = undefined;
            const instance_id: ?[]const u8 = if (diagnostic.instance_id) |id|
                std.fmt.bufPrint(&id_buffer, "{d}", .{id}) catch unreachable
            else
                null;
            if (self.kinds) {
                try json.write(.{
                    .kind = kindOf(diagnostic.code),
                    .code = @backingInt(diagnostic.code),
                    .name = @tagName(diagnostic.code),
                    .phase = diagnostic.phase,
                    .severity = if (diagnostic.severity == .error_) "error" else "warning",
                    .byte_offset = diagnostic.byte_offset,
                    .byte_length = diagnostic.byte_length,
                    .instance_id = instance_id,
                    .attribute_path = diagnostic.attribute_path,
                    .declared_schema_name = diagnostic.declared_schema_name,
                    .schema_release = diagnostic.schema_release,
                    .rule_id = diagnostic.rule_id,
                    .message = diagnostic.message,
                });
                continue;
            }
            try json.write(.{
                .code = @backingInt(diagnostic.code),
                .name = @tagName(diagnostic.code),
                .phase = diagnostic.phase,
                .severity = if (diagnostic.severity == .error_) "error" else "warning",
                .byte_offset = diagnostic.byte_offset,
                .byte_length = diagnostic.byte_length,
                .instance_id = instance_id,
                .attribute_path = diagnostic.attribute_path,
                .declared_schema_name = diagnostic.declared_schema_name,
                .schema_release = diagnostic.schema_release,
                .rule_id = diagnostic.rule_id,
                .message = diagnostic.message,
            });
        }
        try json.endArray();
    }
};

/// JSON report format v2 (budget version 2): format 1's fields, every
/// diagnostic's `kind`, and the run accounting. u64 stamps are decimal
/// strings. `writeReportJsonV2Body` writes it without the trailing newline,
/// for embedding.
pub fn writeReportJsonV2(writer: *std.Io.Writer, report: *const ValidationReport) std.Io.Writer.Error!void {
    try writeReportJsonV2Body(writer, report);
    try writer.writeByte('\n');
}

pub fn writeReportJsonV2Body(writer: *std.Io.Writer, report: *const ValidationReport) std.Io.Writer.Error!void {
    try std.json.Stringify.value(JsonReportV2{
        .phase = .validate,
        // A v1 preflight embeds its candidate in format 2 but keeps v1
        // accounting; the field says which.
        .budget_version = @backingInt(report.budget_version),
        .verdict = report.verdict,
        .schema_release = report.schema_release,
        .input = if (report.input) |stamp| .of(stamp) else null,
        .consumed_work = report.consumed_work,
        .limits = .{ .work_budget = report.work_budget, .memory_limit = report.memory_limit },
        .stop = report.stop,
        .counts = report.counts,
        .coverage = report.coverage,
        .omissions = if (report.entry) |entry| &omissions(entry) else &.{},
        .stored_count = report.stored_count,
        .observed_count = report.observed_count,
        .truncated = report.truncated,
        .diagnostics = .{ .items = report.diagnostics, .kinds = true },
    }, .{}, writer);
}

pub fn writeBindFailureJsonV2(writer: *std.Io.Writer, max_diagnostics: usize, diagnostic: Diagnostic) std.Io.Writer.Error!void {
    const stored = max_diagnostics > 0;
    try std.json.Stringify.value(JsonReportV2{
        .phase = .bind,
        .stored_count = @intFromBool(stored),
        .observed_count = 1,
        .truncated = !stored,
        .diagnostics = .{ .items = if (stored) &.{diagnostic} else &.{}, .kinds = true },
    }, .{}, writer);
    try writer.writeByte('\n');
}

/// A stamp as `{"owner","revision","storage"}` decimal strings.
pub const JsonStamp = struct {
    stamp: InputStamp,

    pub fn of(stamp: InputStamp) JsonStamp {
        return .{ .stamp = stamp };
    }
    pub fn jsonStringify(self: JsonStamp, json: *std.json.Stringify) std.Io.Writer.Error!void {
        var text: [3][20]u8 = undefined;
        try json.write(.{
            .owner = std.fmt.bufPrint(&text[0], "{d}", .{self.stamp.owner}) catch unreachable,
            .revision = std.fmt.bufPrint(&text[1], "{d}", .{self.stamp.revision}) catch unreachable,
            .storage = std.fmt.bufPrint(&text[2], "{d}", .{self.stamp.storage}) catch unreachable,
        });
    }
};

const JsonReportV2 = struct {
    format_version: u32 = 2,
    phase: diagnostic_mod.DiagnosticPhase,
    profile: []const u8 = "ifc-instance-v1",
    budget_version: u32 = 2,
    verdict: ?Verdict = null,
    schema_release: ?[]const u8 = null,
    input: ?JsonStamp = null,
    consumed_work: u64 = 0,
    limits: struct { work_budget: ?u64 = null, memory_limit: ?usize = null } = .{},
    stop: ?Stop = null,
    counts: Counts = .{},
    coverage: ?Coverage = null,
    omissions: []const Omission = &.{},
    stored_count: usize,
    observed_count: u64,
    truncated: bool = false,
    diagnostics: JsonDiagnostics,
};

pub const IdInfo = struct { count: u32, type_id: ?u16 };

pub const UniquePart = union(enum) { string: []const u8, ref_: u64 };
pub const UniqueKey = struct { rule: u8, count: u8, parts: [2]UniquePart };
const UniqueContext = struct {
    pub fn hash(_: @This(), key: UniqueKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        std.hash.autoHash(&hasher, key.rule);
        std.hash.autoHash(&hasher, key.count);
        for (key.parts[0..key.count]) |part| switch (part) {
            .string => |text| {
                std.hash.autoHash(&hasher, text.len);
                hasher.update(text);
            },
            .ref_ => |id| std.hash.autoHash(&hasher, id),
        };
        return hasher.final();
    }

    pub fn eql(_: @This(), a: UniqueKey, b: UniqueKey) bool {
        if (a.rule != b.rule or a.count != b.count) return false;
        for (a.parts[0..a.count], b.parts[0..b.count]) |left, right| {
            if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            switch (left) {
                .string => |text| if (!std.mem.eql(u8, text, right.string)) return false,
                .ref_ => |id| if (id != right.ref_) return false,
            }
        }
        return true;
    }
};
pub const UniqueIndex = std.HashMapUnmanaged(UniqueKey, u64, UniqueContext, 80);

pub const State = struct {
    /// Working memory: the run allocator, limited by `memory_limit`.
    allocator: std.mem.Allocator,
    /// The report's allocator, which owns copied diagnostics. Never limited.
    report_allocator: std.mem.Allocator,
    options: Options,
    schema: BoundSchema,
    diagnostics: std.ArrayListUnmanaged(Diagnostic) = .empty,
    observed: u64 = 0,
    invalid: bool = false,
    indeterminate: bool = false,
    legacy_source_encoding: bool = false,
    work_remaining: ?u64,
    stop_code: ?diagnostic_mod.DiagnosticCode = null,
    /// Units charged so far, under either budget version.
    consumed: u64 = 0,
    pass: Pass = .id_pass,
    stop_pass: Pass = .id_pass,
    counts: Counts = .{},
    /// A requested rule went unchecked (as `indeterminate`, minus stops).
    gap: bool = false,
    /// The rule-pass row being checked, whose decoded values key its coverage
    /// rows for preflight (`rowDigest`). Null outside a row's attribute checks.
    row: ?Row = null,

    const Row = struct { id: u64, type_id: u16, args: []const Argument, digest: ?u64 = null };

    /// Preflight content of a coverage row of `instance_id`: a digest of the
    /// current row's type and decoded values, computed once per row and only
    /// when a coverage row is keyed. Values decode identically from a live pin
    /// and from the saved and reopened file, so an unedited row keeps its key
    /// and an edited one gets a new key. Zero for findings and other rows.
    fn rowDigest(self: *State, kind: Kind, instance_id: ?u64) u64 {
        if (kind != .coverage) return 0;
        const row = if (self.row) |*current| current else return 0;
        if (instance_id != row.id) return 0;
        if (row.digest == null) {
            var hasher = std.hash.Wyhash.init(0x5c09e);
            std.hash.autoHash(&hasher, row.type_id);
            hashArguments(&hasher, row.args);
            // Zero means no content; keep every real digest distinct from it.
            row.digest = hasher.final() | 1;
        }
        return row.digest.?;
    }

    fn add(
        self: *State,
        code: diagnostic_mod.DiagnosticCode,
        instance_id: ?u64,
        path: ?[]const u8,
        comptime format: []const u8,
        args: anytype,
    ) !void {
        return self.addRule(code, instance_id, path, @tagName(code), format, args);
    }

    fn addRule(
        self: *State,
        code: diagnostic_mod.DiagnosticCode,
        instance_id: ?u64,
        path: ?[]const u8,
        rule_name: []const u8,
        comptime format: []const u8,
        args: anytype,
    ) !void {
        self.observed +|= 1;
        const kind = kindOf(code);
        switch (kind) {
            // Every finding the validator emits is error severity.
            .finding => self.counts.error_findings +|= 1,
            .coverage => self.counts.coverage +|= 1,
            .run_control => self.counts.run_control +|= 1,
        }
        if (self.options.collector) |collector| {
            if (kind != .run_control) return self.addCollected(collector, code, instance_id, path, rule_name, format, args);
        }
        if (self.diagnostics.items.len >= self.options.max_diagnostics) return;
        return self.store(code, instance_id, path, rule_name, try self.report_allocator.print(format, args));
    }

    /// Key the row for preflight, then copy it when the cap allows. The
    /// message is working memory while it is keyed, whether or not it is
    /// copied, so the cap never changes what the run charges.
    fn addCollected(
        self: *State,
        collector: *preflight.Collector,
        code: diagnostic_mod.DiagnosticCode,
        instance_id: ?u64,
        path: ?[]const u8,
        rule_name: []const u8,
        comptime format: []const u8,
        args: anytype,
    ) !void {
        const message = try self.allocator.print(format, args);
        defer self.allocator.free(message);
        try collector.add(self.allocator, .{
            .kind = kindOf(code),
            .code = code,
            .severity = .error_,
            .instance_id = instance_id,
            .attribute = path,
            .rule = rule_name,
            .message = message,
            .content = self.rowDigest(kindOf(code), instance_id),
        });
        if (self.diagnostics.items.len >= self.options.max_diagnostics) return;
        return self.store(code, instance_id, path, rule_name, try self.report_allocator.dupe(u8, message));
    }

    /// Copy one diagnostic into the report allocator, taking ownership of
    /// `message` (a report allocation).
    fn store(
        self: *State,
        code: diagnostic_mod.DiagnosticCode,
        instance_id: ?u64,
        path: ?[]const u8,
        rule_name: []const u8,
        message: []u8,
    ) !void {
        const report = self.report_allocator;
        errdefer report.free(message);
        const owned_path = if (path) |value| try report.dupe(u8, value) else null;
        errdefer if (owned_path) |value| report.free(value);
        const schema_release = try report.dupe(u8, self.schema.entry.release_name);
        errdefer report.free(schema_release);
        const rule_id = try report.dupe(u8, rule_name);
        errdefer report.free(rule_id);
        try self.diagnostics.append(report, .{
            .code = code,
            .phase = .validate,
            .severity = .error_,
            .instance_id = instance_id,
            .attribute_path = owned_path,
            .declared_schema_name = null,
            .schema_release = schema_release,
            .rule_id = rule_id,
            .message = message,
        });
    }

    fn markInvalid(self: *State) void {
        self.invalid = true;
    }

    fn stringLength(self: *const State, text: []const u8) ?usize {
        const count = std.unicode.utf8CountCodepoints(text) catch return null;
        // Ordinary opening preserves legacy bytes, potentially mixed with
        // UTF-8 from STEP escapes; do not guess their decoded character values.
        return if (self.legacy_source_encoding and count != text.len) null else count;
    }

    /// A rule could not be checked for this input: indeterminate, and the
    /// run's coverage is incomplete.
    fn markGap(self: *State) void {
        self.indeterminate = true;
        self.gap = true;
    }

    /// A gap that emits no diagnostic row of its own. It is still keyed for
    /// preflight (`Collector.addGap`), so a candidate that meets it where the
    /// baseline did not leaves the delta `unknown`. Reports, their rows and
    /// their counts are unchanged.
    fn keyedGap(self: *State, instance_id: u64, path: ?[]const u8, rule: []const u8) std.mem.Allocator.Error!void {
        self.markGap();
        if (self.options.collector) |collector| try collector.addGap(self.allocator, instance_id, path, rule, self.rowDigest(.coverage, instance_id));
    }

    fn stopWith(self: *State, code: diagnostic_mod.DiagnosticCode) void {
        self.indeterminate = true;
        self.stop_code = code;
        self.stop_pass = self.pass;
    }

    fn pollCancellation(self: *State) bool {
        if (self.stop_code != null) return false;
        if (self.options.cancellation) |cancel| {
            if (cancel.is_cancelled(cancel.context)) {
                self.stopWith(.cancelled);
                return false;
            }
        }
        return true;
    }

    fn hasWork(self: *State) bool {
        if (!self.pollCancellation()) return false;
        if (self.work_remaining) |remaining| {
            if (remaining == 0) {
                self.stopWith(.work_budget_exhausted);
                return false;
            }
        }
        return true;
    }

    fn consumeWork(self: *State) bool {
        if (!self.hasWork()) return false;
        if (self.work_remaining) |remaining| self.work_remaining = remaining - 1;
        self.consumed += 1;
        return true;
    }

    /// A v2 unit (value token or rule member visit). Version 1 only polls
    /// cancellation at the same point, as it always has.
    inline fn step(self: *State) bool {
        return if (self.options.budget_version == .v2) self.consumeWork() else self.pollCancellation();
    }

    /// A v2-only unit at a point version 1 never polled.
    inline fn charge(self: *State) bool {
        return if (self.options.budget_version == .v2) self.consumeWork() else true;
    }

    /// `n` v2 units at once, stopping before the first one the budget lacks.
    fn consumeUnits(self: *State, n: u64) bool {
        if (n == 0) return true;
        if (!self.hasWork()) return false;
        if (self.work_remaining) |remaining| {
            if (remaining < n) {
                self.consumed += remaining;
                self.work_remaining = 0;
                self.stopWith(.work_budget_exhausted);
                return false;
            }
            self.work_remaining = remaining - n;
        }
        self.consumed += n;
        return true;
    }
};

fn stopReason(code: diagnostic_mod.DiagnosticCode) StopReason {
    return switch (code) {
        .cancelled => .cancelled,
        .work_budget_exhausted => .work_budget_exhausted,
        .memory_limit_exceeded => .memory_limit_exceeded,
        else => unreachable,
    };
}

/// Header fields as v2 charges them: the top-level parameters of
/// FILE_DESCRIPTION, FILE_NAME, FILE_SCHEMA and every other header entity,
/// as the parser keeps them (a repeated header entity keeps its last one).
pub fn headerFieldCount(header: *const parser.Header) u64 {
    var total: u64 = 0;
    for ([_]?[]const u8{ header.file_description, header.file_name, header.file_schema }) |payload| {
        if (payload) |text| total += parameterCount(text);
    }
    for (header.extras.items) |record| {
        // `KEYWORD(payload);`
        const open = std.mem.indexOfScalar(u8, record, '(') orelse continue;
        const close = std.mem.lastIndexOfScalar(u8, record, ')') orelse continue;
        if (close > open) total += parameterCount(record[open + 1 .. close]);
    }
    return total;
}

fn parameterCount(payload: []const u8) u64 {
    var tokens = cold_host.parser_step_tokenizer.Tokenizer.init(payload);
    var depth: usize = 0;
    var count: u64 = 0;
    var any = false;
    while (true) {
        const token = tokens.next() catch return count + 1;
        switch (token) {
            .eof => return if (any) count + 1 else 0,
            .l_paren => depth += 1,
            .r_paren => depth -|= 1,
            .comma => if (depth == 0) {
                count += 1;
            },
            else => {},
        }
        any = true;
    }
}

pub fn validate(
    allocator: std.mem.Allocator,
    file: *const IfcFile,
    schema: BoundSchema,
    options: Options,
) !ValidationReport {
    var source: FileSource = .{ .file = file };
    return validateSource(FileSource, allocator, &source, schema, options);
}

/// One record as the rule pass reads it. `type_name` is the source spelling;
/// an empty name marks a complex (multi-type) instance.
pub const RecordHead = struct { id: u64, type_name: []const u8, type_id: ?u16 };

/// The eager row source: an already parsed `IfcFile`. The ID pass builds the
/// file's ID summary, so duplicate rows the parser preserved are reported.
pub const FileSource = struct {
    file: *const IfcFile,
    ids: std.AutoHashMapUnmanaged(u64, IdInfo) = .empty,
    schema_types: []?u16 = &.{},
    /// Arguments of the current typed row, between `begin` and `end`.
    row_args: ?std.heap.ArenaAllocator = null,
    /// A memory limit counts the row arena, so it then keeps no spare capacity.
    row_reset: std.heap.ArenaAllocator.ResetMode = .retain_capacity,

    pub const Rows = struct {
        next_row: usize = 0,
        count: usize,
        pub inline fn next(self: *Rows) error{}!?usize {
            if (self.next_row >= self.count) return null;
            self.next_row += 1;
            return self.next_row - 1;
        }
    };

    pub inline fn count(self: *const FileSource) usize {
        return self.file.instanceCount();
    }
    pub inline fn reserveIds(self: *FileSource, allocator: std.mem.Allocator, capacity: usize) !void {
        try self.ids.ensureTotalCapacity(allocator, @intCast(capacity));
    }
    pub fn headerFields(self: *const FileSource, _: std.mem.Allocator) error{}!u64 {
        return headerFieldCount(&self.file.header);
    }
    /// Resolve each interned file type once. Rows then use an array lookup
    /// instead of folding and binary-searching the same name in both passes.
    pub fn begin(self: *FileSource, allocator: std.mem.Allocator, schema: BoundSchema, limited: bool) !void {
        self.row_args = .init(allocator);
        self.row_reset = if (limited) .free_all else .retain_capacity;
        self.schema_types = try allocator.alloc(?u16, self.file.types.count());
        for (self.schema_types, 0..) |*schema_type, local| {
            schema_type.* = schema.metadata.entityIndex(self.file.types.name(@intCast(local)));
        }
    }
    pub fn end(self: *FileSource, allocator: std.mem.Allocator) void {
        allocator.free(self.schema_types);
        self.ids.deinit(allocator);
        if (self.row_args) |*arena| arena.deinit();
    }
    pub inline fn legacyEncoding(self: *const FileSource) bool {
        return self.file.encoding == .iso_8859_1;
    }
    pub inline fn rows(self: *const FileSource) Rows {
        return .{ .count = self.file.instanceCount() };
    }
    pub inline fn indexRow(self: *FileSource, state: *State, row: usize) !void {
        const inst = self.file.instanceAt(row);
        const type_id = self.schema_types[self.file.typeIdAt(row)];
        const gop = try self.ids.getOrPut(state.allocator, inst.id);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .count = 1, .type_id = type_id };
        } else {
            gop.value_ptr.count +|= 1;
            state.markInvalid();
            try state.add(.duplicate_id, inst.id, null, "duplicate entity identifier #{d}", .{inst.id});
        }
    }
    pub inline fn head(self: *FileSource, row: usize) error{}!RecordHead {
        const inst = self.file.instanceAt(row);
        return .{ .id = inst.id, .type_name = inst.type_name, .type_id = self.schema_types[self.file.typeIdAt(row)] };
    }
    pub inline fn args(self: *FileSource, row: usize) ![]const Argument {
        const inst = self.file.instanceAt(row);
        if (inst.args.len != 0) return inst.args;
        const arena = &self.row_args.?;
        _ = arena.reset(self.row_reset);
        return (try self.file.materializeTypedArgsAt(arena.allocator(), row)) orelse inst.args;
    }
    pub inline fn endRow(_: *FileSource) void {}
    pub inline fn get(self: *const FileSource, id: u64) ?IdInfo {
        return self.ids.get(id);
    }
    /// Keys borrow parsed strings, which the file owns for the whole call.
    pub inline fn keepKey(_: *const FileSource, _: *UniqueKey) error{}!void {}
};

/// The shared `ifc-instance-v1` passes over a row source, in source order.
///
/// Work accounting (`BudgetVersion`) charges the same units in the same
/// order, and checks cancellation at the same points, for every source. A
/// source supplies:
///
/// - `count()`, `reserveIds(allocator, capacity)`,
///   `begin(allocator, schema, limited)` and `end(allocator)`; `limited` says
///   a `memory_limit` counts the allocator, so a source should not keep
///   capacity it would have to reallocate;
/// - `headerFields(allocator)`, the header fields v2 charges
///   (`headerFieldCount` of the header a reopen would parse);
/// - `rows()`, an iterator restarted for each pass whose `next` returns the
///   next row in saved order, or null after the last;
/// - `indexRow(state, row)` for the ID pass. It records duplicate IDs, or
///   only takes the charged unit when the source proves IDs unique;
/// - `legacyEncoding()`, read once after the ID pass;
/// - `head(row)`, `args(row)` and `endRow()` for the rule pass. Arguments
///   may live only until `endRow`;
/// - `get(id) ?IdInfo` for reference targets, and `keepKey(key)` so a newly
///   stored UNIQUE key outlives its row.
///
/// Every allocation the source and the passes make goes through the
/// allocator given to `headerFields`, `reserveIds`, `begin` and `end`, which
/// is limited by `memory_limit` when one is set. The returned report and its
/// diagnostics belong to `allocator`.
pub fn validateSource(
    comptime Source: type,
    allocator: std.mem.Allocator,
    source: *Source,
    schema: BoundSchema,
    options: Options,
) !ValidationReport {
    // The limiter only counts: every pointer it returns belongs to
    // `allocator`, so the report frees through `allocator` directly.
    var limited: RunLimit = .{ .child = allocator, .limit = options.memory_limit orelse std.math.maxInt(usize) };
    const scratch = if (options.memory_limit != null) limited.allocator() else allocator;
    var state: State = .{
        .allocator = scratch,
        .report_allocator = allocator,
        .options = options,
        .schema = schema,
        .work_remaining = options.work_budget,
    };
    errdefer {
        for (state.diagnostics.items) |*diagnostic| diagnostic.deinit(allocator);
        state.diagnostics.deinit(allocator);
    }

    // Keys borrow parsed strings, or copies the source keeps, only for this
    // call; the owned report copies its diagnostics and never retains keys.
    var unique_index: UniqueIndex = .empty;
    defer unique_index.deinit(scratch);
    defer source.end(scratch);
    runPasses(Source, source, &state, &unique_index, schema) catch |err| switch (err) {
        error.OutOfMemory => {
            // Counted, not flagged: unwinding (a row arena reset in a
            // `defer`) may allocate again before this catch runs.
            if (options.memory_limit == null or limited.refusals == 0) return err;
            // A memory stop: findings so far stand, as at a work stop.
            if (state.stop_code == null) state.stopWith(.memory_limit_exceeded);
        },
        else => |other| return other,
    };
    // The stop and coverage rows are always recorded, past the limit.
    state.allocator = allocator;

    if (state.stop_code) |code| {
        try state.add(code, null, null, "validation stopped: {s}", .{@tagName(code)});
    }

    // Mixed SELECT uniqueness is still uncovered. These checks do not establish
    // complete profile coverage.
    // The profile therefore cannot return valid until that manifest reaches 100%.
    if (schema.entry.inventory.ifc_instance_v1_covered < schema.entry.inventory.entities) {
        state.markGap();
        try state.add(
            .unsupported_validation_feature,
            null,
            null,
            "{s} metadata coverage for ifc-instance-v1 is incomplete",
            .{schema.entry.release_name},
        );
    }

    const verdict: Verdict = if (state.invalid) .invalid else if (state.indeterminate) .indeterminate else .valid;
    wasm_sort.sort(Diagnostic, state.diagnostics.items, {}, diagnosticLessThan);
    const schema_release = try allocator.dupe(u8, schema.entry.release_name);
    errdefer allocator.free(schema_release);
    const diagnostics = try state.diagnostics.toOwnedSlice(allocator);
    return .{
        .allocator = allocator,
        .verdict = verdict,
        .profile = options.profile,
        .schema_release = schema_release,
        .diagnostics = diagnostics,
        .stored_count = diagnostics.len,
        .observed_count = state.observed,
        .truncated = state.observed > diagnostics.len,
        .budget_version = options.budget_version,
        .consumed_work = state.consumed,
        .work_budget = options.work_budget,
        .memory_limit = options.memory_limit,
        .stop = if (state.stop_code) |code| .{ .pass = state.stop_pass, .reason = stopReason(code) } else null,
        .counts = state.counts,
        .coverage = .{
            .entities = schema.entry.inventory.entities,
            .covered_entities = schema.entry.inventory.ifc_instance_v1_covered,
            .complete = !state.gap,
        },
        .entry = schema.entry,
        .input = options.input,
        .memory_peak = limited.peak,
    };
}

/// The working-memory limit of one run. It only counts on top of `child`,
/// which owns every byte, so memory it hands out may be freed through
/// `child` directly. Growth is never in place (callers allocate, copy and
/// free), so the charged peak, and with it the stop point, depends only on
/// the request sequence and not on whether the child heap could extend a
/// block. Refusals are counted rather than flagged: an allocation made while
/// an error unwinds must not hide the refusal that caused it.
const RunLimit = struct {
    child: std.mem.Allocator,
    limit: usize,
    active: usize = 0,
    peak: usize = 0,
    refusals: usize = 0,

    fn allocator(self: *RunLimit) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *RunLimit = @ptrCast(@alignCast(context));
        if (len > self.limit -| self.active) {
            self.refusals += 1;
            return null;
        }
        const ptr = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.active += len;
        self.peak = @max(self.peak, self.active);
        return ptr;
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *RunLimit = @ptrCast(@alignCast(context));
        if (new_len > memory.len or !self.child.rawResize(memory, alignment, new_len, ret)) return false;
        self.active -= memory.len - new_len;
        return true;
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *RunLimit = @ptrCast(@alignCast(context));
        if (new_len > memory.len) return null;
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        self.active -= memory.len - new_len;
        return ptr;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *RunLimit = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret);
        self.active -= memory.len;
    }
};

fn runPasses(
    comptime Source: type,
    source: *Source,
    state: *State,
    unique_index: *UniqueIndex,
    schema: BoundSchema,
) !void {
    const allocator = state.allocator;
    const options = state.options;
    if (options.budget_version == .v2) {
        state.pass = .header;
        _ = state.consumeUnits(try source.headerFields(allocator));
        state.pass = .id_pass;
    }
    const source_count = source.count();
    if (source_count > 0 and state.hasWork()) {
        const capacity = @min(source_count, state.work_remaining orelse source_count);
        try source.reserveIds(allocator, capacity);
    }
    try source.begin(allocator, schema, options.memory_limit != null);

    var id_rows = source.rows();
    while (try id_rows.next()) |row| {
        if (!state.consumeWork()) break;
        try source.indexRow(state, row);
    }
    state.legacy_source_encoding = source.legacyEncoding();

    state.pass = .rule_pass;
    // Rule masks have at most 64 bits. A separate map per rule avoids
    // padding a full-width Express ID with a second word for the ordinal.
    var inverse: [64]InverseMap = @splat(.empty);
    defer for (&inverse) |*entries| entries.deinit(allocator);
    var hierarchies = Hierarchies.init(schema.metadata);
    defer hierarchies.deinit(allocator);
    var source_row: u32 = 0;
    var rule_rows = source.rows();
    defer state.row = null;
    while (try rule_rows.next()) |row| : (source_row += 1) {
        state.row = null;
        if (!state.consumeWork()) break;
        defer source.endRow();
        const inst = try source.head(row);
        if (inst.type_name.len == 0) {
            try state.keyedGap(inst.id, null, "complex_instance");
            continue;
        }
        const type_id = inst.type_id orelse {
            state.markInvalid();
            try state.add(.unknown_entity, inst.id, null, "unknown entity type {s}", .{inst.type_name});
            continue;
        };
        if (schema.metadata.isAbstract(type_id)) {
            state.markInvalid();
            try state.add(.abstract_entity, inst.id, null, "abstract entity type {s} cannot be instantiated", .{inst.type_name});
        }

        const args = try source.args(row);
        state.row = .{ .id = inst.id, .type_id = type_id, .args = args };
        const expected_count = schema.metadata.totalAttributeCount(type_id);
        if (args.len != expected_count) {
            state.markInvalid();
            try state.add(.attribute_count, inst.id, null, "{s} expects {d} positional attributes, found {d}", .{
                inst.type_name,
                expected_count,
                args.len,
            });
        }

        const common_count = @min(args.len, expected_count);
        const derived_slots = schema.metadata.derivedSlotMask(type_id);
        for (args[0..common_count], 0..) |arg, attribute_index| {
            // v2: one unit per attribute slot, whatever it holds.
            if (!state.step()) break;
            const index: u16 = @intCast(attribute_index);
            const name = schema.metadata.attributeNameAt(type_id, index) orelse "?";
            const derived = index < 64 and derived_slots & (@as(u64, 1) << @as(u6, @intCast(index))) != 0;
            if (derived) {
                if (arg.value != .derived) {
                    state.markInvalid();
                    try state.add(.illegal_derived, inst.id, name, "derived attribute {s} requires the * marker", .{name});
                }
                continue;
            }
            if (arg.value == .derived) {
                state.markInvalid();
                try state.add(.illegal_derived, inst.id, name, "explicit attribute {s} cannot use the * marker", .{name});
                continue;
            }
            if (arg.value == .omitted and !schema.metadata.attributeOptionalAt(type_id, index)) {
                state.markInvalid();
                try state.add(.required_value, inst.id, name, "required attribute {s} is omitted", .{name});
                continue;
            }
            if (arg.value == .omitted) continue;
            try checkValue(state, source, inst.id, name, arg.value, schema.metadata.validationTypeAt(type_id, index), 0);
        }
        try checkEntityUnique(state, unique_index, source, inst.id, type_id, args);
        if (state.stop_code != null) break;
        try countInverse(state, &inverse, source, source_row, inst.id, type_id, args);
        if (state.stop_code != null) break;
        try hierarchies.collect(state, source, inst.id, type_id, args);
    }
    // Never infer missing links from a prefix of the model.
    state.row = null;
    if (state.stop_code != null) return;
    const rules = schema.metadata.validationTable().inverse_rules;
    // Schema order, then first observation order within each rule.
    for (rules, 0..) |rule, ordinal| {
        const entries = &inverse[ordinal];
        for (entries.keys(), entries.values()) |target, value| {
            if (!state.step()) return;
            if (value.count >= rule.lower and (rule.upper == null or value.count <= rule.upper.?)) continue;
            state.markInvalid();
            try state.addRule(.attribute_type, target, rule.name, "inverse_bounds", "inverse {s} has {d} referring instances outside its declared bounds", .{ rule.name, value.count });
        }
    }
    try hierarchies.aggregates.check(state, "IfcRelAggregates", "RelatedObjects");
    try hierarchies.placements.check(state, "IfcLocalPlacement", "PlacementRelTo");
    try hierarchies.properties.check(state, "IfcComplexProperty", "HasProperties");
}

// Only the named forward attributes participate. In particular, neither
// RelativePlacement nor other IfcRelDecomposes relationships are parent links.
const Hierarchies = struct {
    rel_aggregates: u16,
    object_definition: u16,
    local_placement: u16,
    complex_property: u16,
    aggregates: Hierarchy = .{},
    placements: Hierarchy = .{},
    properties: Hierarchy = .{},

    fn init(schema: metadata.Schema) Hierarchies {
        return .{
            .rel_aggregates = schema.entityIndex("IFCRELAGGREGATES").?,
            .object_definition = schema.entityIndex("IFCOBJECTDEFINITION").?,
            .local_placement = schema.entityIndex("IFCLOCALPLACEMENT").?,
            .complex_property = schema.entityIndex("IFCCOMPLEXPROPERTY").?,
        };
    }

    fn deinit(self: *Hierarchies, allocator: std.mem.Allocator) void {
        self.aggregates.deinit(allocator);
        self.placements.deinit(allocator);
        self.properties.deinit(allocator);
    }

    fn resolves(schema: metadata.Schema, ids: anytype, id: u64, expected: u16) bool {
        const info = ids.get(id) orelse return false;
        return info.count == 1 and schema.isA(info.type_id orelse return false, expected);
    }

    fn collect(self: *Hierarchies, state: *State, ids: anytype, owner: u64, type_id: u16, args: []const Argument) !void {
        const schema = state.schema.metadata;
        // These explicit positions are shared by all three bundled releases.
        if (type_id == self.local_placement) {
            if (args.len == 0 or args[0].value != .ref_ or !state.step()) return;
            const parent = args[0].value.ref_;
            if (resolves(schema, ids, owner, type_id) and resolves(schema, ids, parent, type_id))
                try self.placements.add(state.allocator, owner, parent, owner, Hierarchy.none);
            return;
        }
        const relation = type_id == self.rel_aggregates;
        if (!relation and type_id != self.complex_property) return;
        const slot: usize = if (relation) 5 else 3;
        if (args.len <= slot or args[slot].value != .list or !resolves(schema, ids, owner, type_id)) return;
        const from = if (relation) blk: {
            if (args[4].value != .ref_ or !resolves(schema, ids, args[4].value.ref_, self.object_definition)) return;
            break :blk args[4].value.ref_;
        } else owner;
        const graph = if (relation) &self.aggregates else &self.properties;
        const expected = if (relation) self.object_definition else self.complex_property;
        for (args[slot].value.list, 0..) |member, index| {
            if (!state.step()) return;
            if (member.value != .ref_ or !resolves(schema, ids, member.value.ref_, expected)) continue;
            try graph.add(state.allocator, from, member.value.ref_, owner, index);
        }
    }
};

// Keep only IDs and positions, never row scratch. Adjacency lists and roots
// follow saved order, including multiple relationships for the same parent.
const Hierarchy = struct {
    const none = std.math.maxInt(usize);
    const Edge = struct { target: u64, owner: u64, index: usize, next: usize = none };
    const Node = struct {
        cursor: usize = none,
        tail: usize = none,
        parent: usize = none,
        color: enum { unseen, active, done } = .unseen,
    };
    nodes: std.AutoArrayHashMapUnmanaged(u64, Node) = .empty,
    edges: std.ArrayListUnmanaged(Edge) = .empty,

    fn deinit(self: *Hierarchy, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
        self.edges.deinit(allocator);
    }

    fn add(self: *Hierarchy, allocator: std.mem.Allocator, from: u64, target: u64, owner: u64, index: usize) !void {
        const node = (try self.nodes.getOrPutValue(allocator, from, .{})).value_ptr;
        const pos = self.edges.items.len;
        try self.edges.append(allocator, .{ .target = target, .owner = owner, .index = index });
        if (node.tail == none) node.cursor = pos else self.edges.items[node.tail].next = pos;
        node.tail = pos;
    }

    // Iterative DFS. Parent indices form the active stack. Each cursor only
    // advances, so even a DAG with exponentially many paths visits each edge
    // once. A target without outgoing edges cannot close a cycle.
    fn check(self: *Hierarchy, state: *State, comptime entity: []const u8, comptime attribute: []const u8) !void {
        const nodes = self.nodes.values();
        for (nodes, 0..) |*root, start| {
            if (!state.pollCancellation()) return;
            if (root.color != .unseen) continue;
            root.color = .active;
            var current = start;
            while (current != none) {
                const node = &nodes[current];
                if (node.cursor == none) {
                    if (!state.pollCancellation()) return;
                    node.color = .done;
                    current = node.parent;
                    continue;
                }
                if (!state.step()) return;
                const edge = self.edges.items[node.cursor];
                node.cursor = edge.next;
                const next = self.nodes.getIndex(edge.target) orelse continue;
                switch (nodes[next].color) {
                    .unseen => {
                        nodes[next].color = .active;
                        nodes[next].parent = current;
                        current = next;
                    },
                    .done => continue,
                    .active => {
                        var storage: ChildPath = .{};
                        defer storage.deinit(state.allocator);
                        const path = if (edge.index == none) attribute else try storage.print(state.allocator, attribute, edge.index);
                        state.markInvalid();
                        try state.addRule(
                            .reference_cycle,
                            edge.owner,
                            path,
                            entity ++ "." ++ attribute,
                            entity ++ " #{d} {s} closes a cycle from #{d} to #{d}",
                            .{ edge.owner, path, self.nodes.keys()[current], edge.target },
                        );
                    },
                }
            }
        }
    }
};

// Both sources have at most u32 rows. Track the referring row rather than
// its ID to deduplicate repeated members in a SET without narrowing any IDs.
const InverseMap = std.AutoArrayHashMapUnmanaged(u64, struct { last_row: u32 = 0, count: u32 = 0 });

fn countInverse(state: *State, index: []InverseMap, ids: anytype, source_row: u32, owner: u64, type_id: u16, args: []const Argument) !void {
    const table = state.schema.metadata.validationTable();
    if (table.inverse_rules.len == 0) return;
    var required = table.inverse_required[type_id];
    while (required != 0) : (required &= required - 1) {
        if (!state.step()) return;
        _ = try index[@ctz(required)].getOrPutValue(state.allocator, owner, .{});
    }
    var mask = table.inverse_sources[type_id];
    while (mask != 0) {
        // Several inverse declarations can use the same forward slot, e.g.
        // RelatedElements. Resolve each member once for all possible owners.
        const slot = table.inverse_rules[@ctz(mask)].slot;
        var group: u64 = 0;
        var remaining = mask;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const ordinal = @ctz(remaining);
            if (table.inverse_rules[ordinal].slot == slot) group |= @as(u64, 1) << @intCast(ordinal);
        }
        mask &= ~group;
        if (slot >= args.len) continue;
        const field = args[slot];
        const members = if (field.value == .list) field.value.list else @as([]const Argument, &.{field});
        for (members) |member| {
            // Keep v2 accounting at one unit per rule-member pair.
            if (state.options.budget_version == .v2) {
                if (!state.consumeUnits(@popCount(group))) return;
            } else if (!state.pollCancellation()) return;
            if (member.value != .ref_) continue;
            const target = member.value.ref_;
            const info = ids.get(target) orelse continue;
            if (info.count != 1) continue;
            const actual = info.type_id orelse continue;
            var candidates = group;
            while (candidates != 0) : (candidates &= candidates - 1) {
                const ordinal = @ctz(candidates);
                if (!state.schema.metadata.isA(actual, table.inverse_rules[ordinal].owner)) continue;
                const entry = try index[ordinal].getOrPutValue(state.allocator, target, .{});
                const value = entry.value_ptr;
                if (value.count != 0 and value.last_row == source_row) continue;
                value.last_row = source_row;
                value.count += 1;
            }
        }
    }
}

fn diagnosticLessThan(_: void, lhs: Diagnostic, rhs: Diagnostic) bool {
    const lhs_offset = lhs.byte_offset orelse std.math.maxInt(u64);
    const rhs_offset = rhs.byte_offset orelse std.math.maxInt(u64);
    if (lhs_offset != rhs_offset) return lhs_offset < rhs_offset;
    const lhs_id = lhs.instance_id orelse std.math.maxInt(u64);
    const rhs_id = rhs.instance_id orelse std.math.maxInt(u64);
    if (lhs_id != rhs_id) return lhs_id < rhs_id;
    const path_order = std.mem.order(u8, lhs.attribute_path orelse "", rhs.attribute_path orelse "");
    if (path_order != .eq) return path_order == .lt;
    return @backingInt(lhs.code) < @backingInt(rhs.code);
}

fn enumLiteral(value: []const u8) []const u8 {
    return if (value.len >= 2 and value[0] == '.' and value[value.len - 1] == '.') value[1 .. value.len - 1] else value;
}

fn typeMismatch(state: *State, owner_id: u64, path: []const u8) !void {
    state.markInvalid();
    try state.add(.attribute_type, owner_id, path, "attribute {s} does not match its declared type", .{path});
}

fn checkEntityUnique(state: *State, index: *UniqueIndex, ids: anytype, owner_id: u64, type_id: u16, args: []const Argument) !void {
    const table = state.schema.metadata.validationTable();
    var mask = table.uniqueMask(type_id);
    while (mask != 0) {
        // v2: one unit per entity UNIQUE rule evaluated.
        if (!state.step()) return;
        const ordinal = @ctz(mask);
        mask &= mask - 1;
        const rule = table.unique_rules[ordinal];
        const name = table.uniqueName(rule);
        var key: UniqueKey = .{ .rule = @intCast(ordinal), .count = rule.count, .parts = undefined };
        var checkable = rule.supported;
        var path: ?[]const u8 = null;
        if (checkable) for (rule.attributes[0..rule.count], 0..) |slot, field| {
            path = state.schema.metadata.attributeNameAt(type_id, slot);
            const node = table.node(state.schema.metadata.validationTypeAt(rule.owner, slot));
            if (slot >= args.len) {
                checkable = false;
                break;
            }
            const value = args[slot].value;
            if (node.kind == .string and value == .string and state.stringLength(value.string) != null) {
                key.parts[field] = .{ .string = value.string };
            } else if (node.kind == .entity and value == .ref_) {
                const target = ids.get(value.ref_);
                if (target == null or target.?.count != 1 or target.?.type_id == null or !state.schema.metadata.isA(target.?.type_id.?, node.target)) {
                    checkable = false;
                    break;
                }
                key.parts[field] = .{ .ref_ = value.ref_ };
            } else {
                checkable = false;
                break;
            }
        };
        if (!checkable) {
            state.markGap();
            try state.addRule(.unsupported_validation_feature, owner_id, path, name, "UNIQUE rule {s} has an unavailable or unsupported key", .{name});
            continue;
        }
        const entry = try index.getOrPut(state.allocator, key);
        if (entry.found_existing) {
            state.markInvalid();
            try state.addRule(.duplicate_unique, owner_id, if (rule.count == 1) path else null, name, "UNIQUE rule {s} repeats a key first seen at #{d}", .{ name, entry.value_ptr.* });
        } else {
            entry.value_ptr.* = owner_id;
            try ids.keepKey(entry.key_ptr);
        }
    }
}

/// Preflight row content (`State.rowDigest`): every decoded value, tagged by
/// its kind. The parser bounds the nesting depth.
fn hashArguments(hasher: *std.hash.Wyhash, args: []const Argument) void {
    std.hash.autoHash(hasher, args.len);
    for (args) |arg| hashArgument(hasher, arg.value);
}

fn hashArgument(hasher: *std.hash.Wyhash, value: ArgumentValue) void {
    hasher.update(&.{@backingInt(std.meta.activeTag(value))});
    switch (value) {
        .omitted, .derived => {},
        .integer => |integer| std.hash.autoHash(hasher, integer),
        .real => |real| std.hash.autoHash(hasher, @as(u64, @bitCast(real))),
        .string, .enum_ => |text| {
            std.hash.autoHash(hasher, text.len);
            hasher.update(text);
        },
        .ref_ => |id| std.hash.autoHash(hasher, id),
        .binary => |binary| {
            std.hash.autoHash(hasher, binary.bit_length);
            std.hash.autoHash(hasher, binary.data.len);
            hasher.update(binary.data);
        },
        .list => |items| hashArguments(hasher, items),
        .typed_wrapper => |wrapper| {
            std.hash.autoHash(hasher, wrapper.name.len);
            hasher.update(wrapper.name);
            hashArguments(hasher, wrapper.inner);
        },
    }
}

/// Each recursive call descends a value, never an alias graph. Codegen resolves
/// aliases; the bound also protects callers constructing argument trees directly.
const NumericKey = union(enum) { integer: i64, real: f64 };

fn numericKey(value: ArgumentValue) ?NumericKey {
    return switch (value) {
        .integer => |integer| .{ .integer = integer },
        .real => |real| if (!std.math.isFinite(real)) null else
        // The upper endpoint is exclusive: maxInt(i64) rounds to 2^63 as
        // f64. Convert exact integral reals to integers, never the reverse.
        if (real >= -9223372036854775808.0 and real < 9223372036854775808.0 and @trunc(real) == real)
            .{ .integer = @intFromFloat(real) }
        else
            .{ .real = real },
        else => null,
    };
}

const ValueKey = struct { value: ArgumentValue, hash: u64 };
const ValueContext = struct {
    pub fn hash(_: @This(), key: ValueKey) u64 {
        return key.hash;
    }
    pub fn eql(_: @This(), left: ValueKey, right: ValueKey) bool {
        return homogeneousEqual(left.value, right.value);
    }
};
const ValueIndex = std.HashMapUnmanaged(ValueKey, void, ValueContext, 80);
const HashStatus = enum { matched, invalid, unknown };

/// Only hashes supported declared shapes. The borrowed key is retained within
/// this aggregate check; the parsed file owns its payload throughout validation.
fn hashHomogeneous(state: *State, hasher: *std.hash.Wyhash, value: ArgumentValue, type_id: u16, depth: usize) HashStatus {
    // v2: one unit per value the aggregate UNIQUE rule visits.
    if (!state.step() or depth > cold_host.parser_entity_instance.max_aggregate_nesting) return .unknown;
    const node = state.schema.metadata.validationTable().node(type_id);
    switch (node.kind) {
        .integer, .number => {
            if (node.kind == .integer and value != .integer) return .invalid;
            const numeric = numericKey(value) orelse return .invalid;
            switch (numeric) {
                .integer => |integer| {
                    hasher.update(&.{0});
                    std.hash.autoHash(hasher, integer);
                },
                .real => |real| {
                    hasher.update(&.{1});
                    std.hash.autoHash(hasher, @as(u64, @bitCast(real)));
                },
            }
        },
        .string => {
            if (value != .string) return .invalid;
            if (state.stringLength(value.string) == null) return .unknown;
            hasher.update(&.{2});
            std.hash.autoHash(hasher, value.string.len);
            hasher.update(value.string);
        },
        .list => {
            if (value != .list) return .invalid;
            hasher.update(&.{3});
            std.hash.autoHash(hasher, value.list.len);
            for (value.list) |child| {
                const status = hashHomogeneous(state, hasher, child.value, node.target, depth + 1);
                if (status != .matched) return status;
            }
        },
        else => return .unknown,
    }
    return .matched;
}

/// Hashing has checked the declared shape and bounded the recursive depth.
/// Full comparison resolves hash collisions without equating ordered lists by
/// their hash, length, or the underlying f64 representation of wide integers.
fn homogeneousEqual(left: ArgumentValue, right: ArgumentValue) bool {
    if (numericKey(left)) |a| {
        const b = numericKey(right) orelse return false;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .integer => |v| v == b.integer,
            .real => |v| v == b.real,
        };
    }
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .string => |text| std.mem.eql(u8, text, right.string),
        .list => |items| blk: {
            if (items.len != right.list.len) break :blk false;
            for (items, right.list) |a, b| if (!homogeneousEqual(a.value, b.value)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

/// Aggregate member path storage. Diagnostics copy retained paths, so ordinary
/// paths are formatted on the stack instead of allocated per aggregate member.
/// The path borrows `self` and lives until `deinit`.
const ChildPath = struct {
    buffer: [256]u8 = undefined,
    heap: ?[]u8 = null,

    fn print(self: *ChildPath, allocator: std.mem.Allocator, path: []const u8, index: usize) std.mem.Allocator.Error![]const u8 {
        return std.fmt.bufPrint(&self.buffer, "{s}[{d}]", .{ path, index }) catch {
            self.heap = try allocator.print("{s}[{d}]", .{ path, index });
            return self.heap.?;
        };
    }

    fn deinit(self: *ChildPath, allocator: std.mem.Allocator) void {
        if (self.heap) |owned| allocator.free(owned);
    }
};

fn checkValue(
    state: *State,
    ids: anytype,
    owner_id: u64,
    path: []const u8,
    value: ArgumentValue,
    type_id: ?u16,
    depth: usize,
) std.mem.Allocator.Error!void {
    // v2: one unit per nested value token; the attribute loop charged the top.
    if (!(if (depth > 0) state.step() else state.pollCancellation())) return;
    if (depth > cold_host.parser_entity_instance.max_aggregate_nesting) {
        try state.keyedGap(owner_id, path, "aggregate_nesting");
        return;
    }
    if (value == .derived) {
        state.markInvalid();
        try state.add(.illegal_derived, owner_id, path, "the * marker is only allowed in a redeclared derived attribute slot", .{});
        return;
    }
    const table = state.schema.metadata.validationTable();
    const node = table.node(type_id);
    // Unchecked rules: dynamic bounds, and UNIQUE members that are neither
    // references nor one declared value shape (a SET of a mixed SELECT such
    // as IfcTrimmingSelect).
    if (node.flags & validation_types.unknown_bounds != 0) try state.keyedGap(owner_id, path, "aggregate_bounds");
    if (node.flags & validation_types.unique != 0 and node.flags & (validation_types.unique_references | validation_types.unique_values) == 0)
        try state.keyedGap(owner_id, path, "aggregate_unique");

    // An unsupported expression can still contain dangling references. Walk it
    // without guessing its type or treating missing coverage as a mismatch.
    if (node.kind == .unsupported) {
        // Its members are walked untyped (a null type) and belong to this
        // gap; only a declared unsupported type, or the top slot, is keyed.
        if (type_id != null or depth == 0) try state.keyedGap(owner_id, path, "unsupported_type") else state.markGap();
        const children = switch (value) {
            .ref_ => |target| return checkReference(state, ids, owner_id, path, target, null),
            .list => |items| items,
            .typed_wrapper => |wrapper| wrapper.inner,
            else => return,
        };
        for (children, 0..) |child, index| {
            if (!state.pollCancellation()) break;
            var child_storage: ChildPath = .{};
            defer child_storage.deinit(state.allocator);
            const child_path = try child_storage.print(state.allocator, path, index);
            try checkValue(state, ids, owner_id, child_path, child.value, null, depth + 1);
        }
        return;
    }
    if (node.kind == .select) return checkSelect(state, ids, owner_id, path, value, node, depth);

    const matches = switch (node.kind) {
        .unsupported, .select => unreachable,
        .number => value == .integer or value == .real,
        .integer => value == .integer,
        .string => value == .string,
        // Divide before rounding up: neither bit_length + 7 nor data.len * 8
        // is safe for arbitrary in-memory values.
        .binary => value == .binary and
            value.binary.bit_length / 8 + @intFromBool(value.binary.bit_length % 8 != 0) <= value.binary.data.len,
        .boolean, .logical => value == .enum_ and blk: {
            const literal = enumLiteral(value.enum_);
            break :blk std.ascii.eqlIgnoreCase(literal, "T") or std.ascii.eqlIgnoreCase(literal, "F") or
                (node.kind == .logical and std.ascii.eqlIgnoreCase(literal, "U"));
        },
        .enumeration => value == .enum_ and table.enumContains(node, enumLiteral(value.enum_)),
        .entity => blk: {
            if (value != .ref_) break :blk false;
            try checkReference(state, ids, owner_id, path, value.ref_, node.target);
            break :blk true;
        },
        .list, .set, .array, .bag => blk: {
            if (value != .list) break :blk false;
            const items = value.list;
            var bounds_match = true;
            if (node.kind == .array) {
                if (node.flags & validation_types.unknown_bounds == 0) {
                    const count = @as(i64, node.upper) - node.lower + 1;
                    bounds_match = count >= 0 and items.len == @as(u64, @intCast(count));
                }
            } else {
                if (node.lower >= 0 and items.len < @as(u32, @intCast(node.lower))) bounds_match = false;
                if (node.upper >= 0 and items.len > @as(u32, @intCast(node.upper))) bounds_match = false;
            }
            if (!bounds_match) {
                state.markInvalid();
                try state.add(.attribute_type, owner_id, path, "aggregate {s} has {d} elements outside its declared bounds", .{ path, items.len });
            }
            var references: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer references.deinit(state.allocator);
            var values: ValueIndex = .empty;
            defer values.deinit(state.allocator);
            for (items, 0..) |child, index| {
                if (!state.pollCancellation()) break;
                if (child.value == .omitted and node.kind == .array and node.flags & validation_types.optional_element != 0) continue;
                var child_storage: ChildPath = .{};
                defer child_storage.deinit(state.allocator);
                const child_path = try child_storage.print(state.allocator, path, index);
                if (node.flags & validation_types.unique_references != 0 and items.len > 1 and child.value == .ref_) {
                    // v2: one unit per member the reference UNIQUE rule records.
                    if (!state.charge()) break;
                    const entry = try references.getOrPut(state.allocator, child.value.ref_);
                    if (entry.found_existing) {
                        state.markInvalid();
                        try state.add(.duplicate_aggregate, owner_id, child_path, "aggregate {s} repeats entity reference #{d}", .{ path, child.value.ref_ });
                    }
                }
                if (node.flags & validation_types.unique_values != 0 and items.len > 1) {
                    var hasher = std.hash.Wyhash.init(0);
                    const status = hashHomogeneous(state, &hasher, child.value, node.target, depth + 1);
                    if (state.stop_code != null) break;
                    switch (status) {
                        .matched => {
                            const entry = try values.getOrPut(state.allocator, .{ .value = child.value, .hash = hasher.final() });
                            if (entry.found_existing) {
                                state.markInvalid();
                                try state.add(.duplicate_aggregate, owner_id, child_path, "aggregate {s} repeats a value", .{path});
                            }
                        },
                        .unknown => {
                            state.markGap();
                            try state.add(.unsupported_validation_feature, owner_id, child_path, "cannot establish value equality for aggregate {s}", .{path});
                        },
                        .invalid => {}, // The ordinary child check reports its type error.
                    }
                }
                try checkValue(state, ids, owner_id, child_path, child.value, node.target, depth + 1);
            }
            break :blk true;
        },
    };
    if (!matches) return typeMismatch(state, owner_id, path);
    if (node.flags & validation_types.width != 0) {
        const length: u64 = switch (value) {
            .string => |text| blk: {
                const count = state.stringLength(text);
                if (count == null) {
                    state.markGap();
                    try state.add(.unsupported_validation_feature, owner_id, path, "cannot check string width without established UTF-8 encoding", .{});
                    return;
                }
                break :blk count.?;
            },
            .binary => |binary| binary.bit_length,
            else => unreachable,
        };
        const declared: u64 = @intCast(node.upper);
        const fixed_width = node.flags & validation_types.fixed != 0;
        if (length > declared or (fixed_width and length != declared)) {
            state.markInvalid();
            try state.add(.attribute_type, owner_id, path, "attribute {s} has width {d}; expected {s}{d}", .{ path, length, if (fixed_width) "exactly " else "at most ", declared });
        }
    }
}

fn checkSelect(
    state: *State,
    ids: anytype,
    owner_id: u64,
    path: []const u8,
    value: ArgumentValue,
    node: validation_types.Node,
    depth: usize,
) std.mem.Allocator.Error!void {
    const table = state.schema.metadata.validationTable();
    switch (value) {
        .ref_ => |target| {
            const info = (try resolveReference(state, ids, owner_id, path, target)) orelse return;
            if (info.type_id) |actual| {
                for (table.selectMembers(node)) |member| {
                    if (!state.pollCancellation()) return;
                    const alternative = table.node(table.select_alternatives[member].type_id);
                    if (alternative.kind == .entity and state.schema.metadata.isA(actual, alternative.target)) return;
                }
            }
            state.markInvalid();
            try state.add(.wrong_reference_target, owner_id, path, "reference #{d} is not an entity alternative of the declared SELECT", .{target});
        },
        .typed_wrapper => |wrapper| {
            const member = table.selectMember(node, wrapper.name) orelse return typeMismatch(state, owner_id, path);
            // Entities are written as references. Non-entity alternatives carry
            // their exact declared name and one parameter, possibly an aggregate
            // or another typed parameter for an alias of a SELECT.
            if (wrapper.inner.len != 1 or table.node(member).kind == .entity) return typeMismatch(state, owner_id, path);
            try checkValue(state, ids, owner_id, path, wrapper.inner[0].value, member, depth + 1);
        },
        else => try typeMismatch(state, owner_id, path),
    }
}

fn checkReference(
    state: *State,
    ids: anytype,
    owner_id: u64,
    path: []const u8,
    target_id: u64,
    expected_type: ?u16,
) std.mem.Allocator.Error!void {
    const info = (try resolveReference(state, ids, owner_id, path, target_id)) orelse return;
    if (expected_type) |expected| {
        if (info.type_id == null or !state.schema.metadata.isA(info.type_id.?, expected)) {
            state.markInvalid();
            try state.add(.wrong_reference_target, owner_id, path, "reference #{d} is not a {s}", .{ target_id, state.schema.metadata.entityName(expected) });
        }
    }
}

fn resolveReference(
    state: *State,
    ids: anytype,
    owner_id: u64,
    path: []const u8,
    target_id: u64,
) std.mem.Allocator.Error!?IdInfo {
    const info = ids.get(target_id) orelse {
        state.markInvalid();
        try state.add(.dangling_reference, owner_id, path, "reference #{d} does not resolve", .{target_id});
        return null;
    };
    if (info.count != 1) {
        state.markInvalid();
        try state.add(.ambiguous_reference, owner_id, path, "reference #{d} resolves to {d} records", .{ target_id, info.count });
        return null;
    }
    return info;
}

fn expectDiagnostic(report: ValidationReport, code: diagnostic_mod.DiagnosticCode, id: u64, path: []const u8) !void {
    try std.testing.expectEqual(Verdict.invalid, report.verdict);
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.code == code and diagnostic.instance_id == id and
            std.mem.eql(u8, diagnostic.attribute_path orelse "", path)) return;
    }
    return error.TestExpectedDiagnostic;
}

test "hierarchy cycles report the closing edge in each schema, including non-first members" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        const source = cold_host.testing_step_fixture.document(release, &.{
            "#1=IFCBUILDINGSTOREY('0000000000000000000001',$,$,$,$,$,$,$,.ELEMENT.,0.);",
            "#2=IFCBUILDINGSTOREY('0000000000000000000002',$,$,$,$,$,$,$,.ELEMENT.,0.);",
            "#3=IFCBUILDINGSTOREY('0000000000000000000003',$,$,$,$,$,$,$,.ELEMENT.,0.);",
            "#4=IFCRELAGGREGATES('0000000000000000000004',$,$,$,#1,(#2));",
            "#5=IFCRELAGGREGATES('0000000000000000000005',$,$,$,#2,(#3,#1));",
            "#6=IFCLOCALPLACEMENT(#7,#9);",
            "#7=IFCLOCALPLACEMENT(#18446744073709551615,#9);",
            "#18446744073709551615=IFCLOCALPLACEMENT(#6,#9);",
            "#9=IFCAXIS2PLACEMENT3D(#10,$,$);",
            "#10=IFCCARTESIANPOINT((0.,0.,0.));",
            "#11=IFCCOMPLEXPROPERTY('A',$,'U',(#12));",
            "#12=IFCCOMPLEXPROPERTY('B',$,'U',(#13,#11));",
            "#13=IFCPROPERTYSINGLEVALUE('C',$,$,$);",
        });
        var file = IfcFile.init(std.testing.allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        var report = try validate(std.testing.allocator, &file, try bind(release), .{});
        defer report.deinit();
        try expectDiagnostic(report, .reference_cycle, 5, "RelatedObjects[1]");
        try expectDiagnostic(report, .reference_cycle, std.math.maxInt(u64), "PlacementRelTo");
        try expectDiagnostic(report, .reference_cycle, 12, "HasProperties[1]");
        try std.testing.expectEqual(2 * file.instanceCount(), report.consumed_work);
    }
}

test "hierarchy cycles ignore ambiguous endpoints, wrong slots and other relationship types" {
    const source = cold_host.testing_step_fixture.document("IFC4", &.{
        "#1=IFCLOCALPLACEMENT($,#1);",
        "#2=IFCCOMPLEXPROPERTY('A',$,'U',(#3));",
        "#3=IFCCOMPLEXPROPERTY('B',$,'U',(#2));",
        "#3=IFCPROPERTYSINGLEVALUE('C',$,$,$);",
        "#4=IFCRELAGGREGATES('0000000000000000000004',$,$,$,#1,(#1));",
        "#5=IFCGROUP('0000000000000000000005',$,$,$,$);",
        "#6=IFCGROUP('0000000000000000000006',$,$,$,$);",
        "#7=IFCRELAGGREGATES('0000000000000000000007',$,$,$,#5,(#6));",
        "#8=IFCRELNESTS('0000000000000000000008',$,$,$,#6,(#5));",
    });
    var file = IfcFile.init(std.testing.allocator, "");
    defer file.deinit();
    try file.loadFromBytesOptions(source, false, true);
    var report = try validate(std.testing.allocator, &file, try bind("IFC4"), .{});
    defer report.deinit();
    try expectDiagnostic(report, .ambiguous_reference, 2, "HasProperties[0]");
    for (report.diagnostics) |d| try std.testing.expect(d.code != .reference_cycle);
}

test "inverse source slots resolve once per member and charge every applicable rule" {
    const schema = try bind("IFC4");
    const source_type = schema.metadata.entityIndex("IFCRELCONTAINEDINSPATIALSTRUCTURE").?;
    const table = schema.metadata.validationTable();
    const rules = table.inverse_sources[source_type];
    const target = std.math.maxInt(u64);
    const Probe = struct {
        calls: usize = 0,
        element: u16,
        fn get(self: *@This(), id: u64) ?IdInfo {
            self.calls += 1;
            return if (id == target) .{ .count = 1, .type_id = self.element } else null;
        }
    };
    var probe = Probe{ .element = schema.metadata.entityIndex("IFCWALL").? };
    const allocator = std.testing.allocator;
    var state = State{ .allocator = allocator, .report_allocator = allocator, .options = .{ .budget_version = .v2 }, .schema = schema, .work_remaining = null };
    var index: [64]InverseMap = @splat(.empty);
    defer for (&index) |*map| map.deinit(allocator);
    const ref = Argument{ .value = .{ .ref_ = target } };
    var args: [5]Argument = @splat(.{ .value = .omitted });
    args[4].value = .{ .list = &.{ ref, ref } };
    try countInverse(&state, &index, &probe, 0, 1, source_type, &args);
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expect(@popCount(rules) > 1);
    try std.testing.expectEqual(2 * @as(u64, @popCount(rules)), state.consumed);
    var entries: usize = 0;
    for (&index) |*map| if (map.get(target)) |v| {
        try std.testing.expectEqual(1, v.count);
        entries += 1;
    };
    try std.testing.expectEqual(1, entries);
}

test "inverse bounds count distinct referrers, including inherited slots and absent links" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        const source = cold_host.testing_step_fixture.document(release, &.{
            "#1=IFCLOCALPLACEMENT($,#10);",
            "#2=IFCLOCALPLACEMENT($,#10);",
            "#3=IFCBUILDINGELEMENTPROXY('0123456789012345678901',$,$,$,$,#1,$,$,$);",
            "#4=IFCBUILDINGELEMENTPROXY('0123456789012345678902',$,$,$,$,#1,$,$,$);",
            "#5=IFCGROUP('0123456789012345678903',$,$,$,$);",
            "#6=IFCRELASSIGNSTOGROUP('0123456789012345678904',$,$,$,(#3),$,#5);",
            "#7=IFCRELASSIGNSTOGROUP('0123456789012345678905',$,$,$,(#4),$,#5);",
            "#8=IFCRELCONTAINEDINSPATIALSTRUCTURE('0123456789012345678906',$,$,$,(#3,#4,#4),#12);",
            "#9=IFCRELCONTAINEDINSPATIALSTRUCTURE('0123456789012345678907',$,$,$,(#3),#12);",
            "#10=IFCAXIS2PLACEMENT3D(#11,$,$);",
            "#11=IFCCARTESIANPOINT((0.,0.,0.));",
            "#12=IFCBUILDINGSTOREY('0123456789012345678908',$,$,$,$,$,$,$,.ELEMENT.,0.);",
        });
        var file = IfcFile.init(std.testing.allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        var report = try validate(std.testing.allocator, &file, try bind(release), .{ .budget_version = .v2 });
        defer report.deinit();
        try expectDiagnostic(report, .attribute_type, 3, "ContainedInStructure");
        const legacy = std.mem.eql(u8, release, "IFC2X3");
        if (legacy) {
            try expectDiagnostic(report, .attribute_type, 1, "PlacesObject");
            try expectDiagnostic(report, .attribute_type, 2, "PlacesObject");
            try expectDiagnostic(report, .attribute_type, 5, "IsGroupedBy");
        }
        var inverse_count: usize = 0;
        for (report.diagnostics) |d| {
            if (std.mem.startsWith(u8, d.message, "inverse ")) inverse_count += 1;
        }
        try std.testing.expectEqual(@as(usize, if (legacy) 4 else 1), inverse_count);
    }
}

test "entity UNIQUE checks inherited populations and string tuples independently" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        const suffix = comptime if (std.mem.eql(u8, release, "IFC2X3")) ");" else ",$);";
        const source = cold_host.testing_step_fixture.document(release, &.{
            "#1=IFCORGANIZATION($,'developer',$,$,$);",
            "#2=IFCAPPLICATION(#1,'v1','Program','app');",
            "#3=IFCAPPLICATION(#1,'v2','Program','second');",
            "#4=IFCAPPLICATION(#1,'v1','Different','third');",
            "#5=IFCAPPLICATION(#1,'v1','Program','other');",
            "#6=IFCAPPLICATION(#1,'v3','Other','app');",
            "#7=IFCPROPERTYENUMERATION('app',(IFCLABEL('x')),$);",
            "#8=IFCPROPERTYENUMERATION('App',(IFCLABEL('x')),$);",
            "#9=IFCPROPERTYENUMERATION('\\X2\\006100700070\\X0\\',(IFCLABEL('x')),$);",
            "#10=IFCOWNERHISTORY(#13,#2,$,.ADDED.,$,$,$,123);",
            "#11=IFCWALL('0123456789012345678901',#10,$,$,$,$,$,$" ++ suffix,
            "#12=IFCBEAM('0123456789012345678901',#10,$,$,$,$,$,$" ++ suffix,
            "#13=IFCPERSONANDORGANIZATION(#14,#1,$);",
            "#14=IFCPERSON($,$,'person',$,$,$,$,$);",
        });
        var file = IfcFile.init(std.testing.allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        var report = try validate(std.testing.allocator, &file, try bind(release), .{});
        defer report.deinit();
        try expectUniqueRule(report, .duplicate_unique, 5, "IfcApplication.UR2");
        try expectUniqueRule(report, .duplicate_unique, 6, "IfcApplication.UR1");
        try expectUniqueRule(report, .duplicate_unique, 9, "IfcPropertyEnumeration.UR1");
        try expectUniqueRule(report, .duplicate_unique, 12, "IfcRoot.UR1");
        try std.testing.expectEqual(@as(u64, 5), report.observed_count);
        var capped = try validate(std.testing.allocator, &file, try bind(release), .{ .max_diagnostics = 0 });
        defer capped.deinit();
        try std.testing.expectEqual(Verdict.invalid, capped.verdict);
        try std.testing.expectEqual(report.observed_count, capped.observed_count);
        if (std.mem.eql(u8, release, "IFC4")) {
            try cold_host.testing_allocation_failures.checkAllAllocationFailures(std.testing.allocator, checkJsonAllocationFailure, .{&file});
            const Cancel = struct {
                checks: usize = 0,
                fn poll(context: *const anyopaque) bool {
                    const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
                    self.checks += 1;
                    return self.checks >= 30;
                }
            };
            var cancel: Cancel = .{};
            var stopped = try validate(std.testing.allocator, &file, try bind(release), .{ .cancellation = .{ .context = &cancel, .is_cancelled = Cancel.poll } });
            defer stopped.deinit();
            try std.testing.expectEqual(Verdict.indeterminate, stopped.verdict);
            var cancelled = false;
            for (stopped.diagnostics) |item| cancelled = cancelled or item.code == .cancelled;
            try std.testing.expect(cancelled);
        }
    }
}

fn expectUniqueRule(report: ValidationReport, code: diagnostic_mod.DiagnosticCode, id: u64, name: []const u8) !void {
    for (report.diagnostics) |item| {
        if (item.code == code and item.instance_id == id and item.rule_id != null and std.mem.eql(u8, item.rule_id.?, name)) return;
    }
    return error.TestExpectedDiagnostic;
}

test "SELECT closure checks named payloads and entity alternatives across releases" {
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |release| {
        const source = cold_host.testing_step_fixture.document(release, &.{
            "#1=IFCPROPERTYSINGLEVALUE('label',$,IFCLABEL('text'),$);",
            "#2=IFCPROPERTYSINGLEVALUE('complex',$,IFCCOMPLEXNUMBER((1.,2.)),$);",
            "#3=IFCCOLOURRGB($,1.,1.,1.);",
            "#4=IFCSURFACESTYLERENDERING(#3,$,IFCNORMALISEDRATIOMEASURE(0.5),#3,$,$,$,$,.NOTDEFINED.);",
            if (std.mem.eql(u8, release, "IFC2X3")) "#5=IFCMATERIAL('material');" else "#5=IFCMATERIAL('material',$,$);",
            "#6=IFCPROPERTYREFERENCEVALUE('material',$,$,#5);",
        });
        var file = IfcFile.init(std.testing.allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        var report = try validate(std.testing.allocator, &file, try bind(release), .{});
        defer report.deinit();
        try std.testing.expectEqual(Verdict.indeterminate, report.verdict);
        for (report.diagnostics) |diagnostic| try std.testing.expectEqual(diagnostic_mod.DiagnosticCode.unsupported_validation_feature, diagnostic.code);

        const bad = cold_host.testing_step_fixture.document(release, &.{
            "#1=IFCCOLOURRGB($,1.,1.,1.);",
            // Same underlying REAL is insufficient: only the named ratio is a member.
            "#2=IFCSURFACESTYLERENDERING(#1,$,IFCRATIOMEASURE(0.5),$,$,$,$,$,.NOTDEFINED.);",
            "#3=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL(123),$);",
            "#4=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL(),$);",
            "#5=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL('a','b'),$);",
            "#6=IFCPROPERTYSINGLEVALUE('p',$,IFCSIMPLEVALUE(IFCLABEL('a')),$);",
            "#7=IFCPROPERTYSINGLEVALUE('p',$,'untyped',$);",
            "#8=IFCPROPERTYSINGLEVALUE('p',$,IFCCOMPLEXNUMBER((1.)),$);",
            "#9=IFCPROPERTYSINGLEVALUE('p',$,IFCCOMPLEXNUMBER((1.,'x')),$);",
            "#10=IFCPROPERTYSINGLEVALUE('p',$,#1,$);",
            "#11=IFCPROPERTYREFERENCEVALUE('p',$,$,#1);",
            "#12=IFCSURFACESTYLERENDERING(#1,$,IFCCOLOURRGB(#1),$,$,$,$,$,.NOTDEFINED.);",
            "#13=IFCPROPERTYSINGLEVALUE('p',$,IFCUNKNOWN('a'),$);",
            "#14=IFCPROPERTYREFERENCEVALUE('p',$,$,#999);",
        });
        var bad_file = IfcFile.init(std.testing.allocator, "");
        defer bad_file.deinit();
        try bad_file.loadFromBytes(bad);
        var bad_report = try validate(std.testing.allocator, &bad_file, try bind(release), .{});
        defer bad_report.deinit();
        try expectDiagnostic(bad_report, .attribute_type, 2, "DiffuseColour");
        for ([_]u64{ 3, 4, 5, 6, 7, 8, 13 }) |id| try expectDiagnostic(bad_report, .attribute_type, id, "NominalValue");
        try expectDiagnostic(bad_report, .attribute_type, 9, "NominalValue[1]");
        try expectDiagnostic(bad_report, .wrong_reference_target, 10, "NominalValue");
        try expectDiagnostic(bad_report, .wrong_reference_target, 11, "PropertyReference");
        try expectDiagnostic(bad_report, .attribute_type, 12, "DiffuseColour");
        try expectDiagnostic(bad_report, .dangling_reference, 14, "PropertyReference");
        if (std.mem.eql(u8, release, "IFC4")) try cold_host.testing_allocation_failures.checkAllAllocationFailures(std.testing.allocator, checkJsonAllocationFailure, .{&bad_file});
    }
}

fn checkJsonAllocationFailure(allocator: std.mem.Allocator, file: *const IfcFile) !void {
    const json = try fileJson(allocator, file, .{});
    defer allocator.free(json);
}

test "validation JSON preserves diagnostic fields, escaped text and u64 IDs" {
    const diagnostic: Diagnostic = .{
        .code = .wrong_reference_target,
        .phase = .validate,
        .severity = .error_,
        .instance_id = std.math.maxInt(u64),
        .attribute_path = "Points[0]",
        .message = "unexpected \"target\"\nnext line",
    };
    var diagnostics = [_]Diagnostic{diagnostic};
    const report: ValidationReport = .{
        .allocator = std.testing.allocator,
        .verdict = .invalid,
        .profile = .ifc_instance_v1,
        .schema_release = "IFC4 ADD2 TC1",
        .diagnostics = &diagnostics,
        .stored_count = 1,
        .observed_count = 2,
        .truncated = true,
    };
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeReportJson(&output.writer, &report);
    var decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer decoded.deinit();
    const object = decoded.value.object;
    try std.testing.expectEqual(@as(i64, 1), object.get("format_version").?.integer);
    try std.testing.expectEqualStrings("invalid", object.get("verdict").?.string);
    try std.testing.expectEqual(@as(i64, 2), object.get("observed_count").?.integer);
    try std.testing.expect(object.get("truncated").?.bool);
    const item = object.get("diagnostics").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 109), item.get("code").?.integer);
    try std.testing.expectEqualStrings("18446744073709551615", item.get("instance_id").?.string);
    try std.testing.expectEqualStrings(diagnostic.message, item.get("message").?.string);
    try std.testing.expectEqualStrings("Points[0]", item.get("attribute_path").?.string);
    try std.testing.expect(item.get("byte_offset").? == .null);
}

test "overlapping first validations of a fresh file give the serial report" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    // Point, face, bound and loop rows are the typed ones, whose arguments a
    // validation has to build.
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n#1=IFCWALL('bad guid',$,$,$,$,$,$,$,$);\n");
    for (1..4000) |i| {
        const id = i * 10;
        try text.writer.print("#{d}=IFCCARTESIANPOINT(({d}.,2,3.));\n#{d}=IFCPOLYLOOP((#{d},#{d},#1));\n#{d}=IFCFACEOUTERBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ id, i, id + 1, id, id, id + 2, id + 1, id + 3, id + 2 });
    }
    try text.writer.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
    const source = text.written();
    const run = struct {
        fn run(gate: *std.atomic.Value(bool), file: *const IfcFile, out: *?[:0]u8) void {
            while (!gate.load(.acquire)) std.atomic.spinLoopHint();
            out.* = fileJson(std.testing.allocator, file, .{}) catch null;
        }
    }.run;
    const expected = blk: {
        var file = IfcFile.init(allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        break :blk try fileJson(allocator, &file, .{});
    };
    defer allocator.free(expected);
    for (0..12) |_| {
        var file = IfcFile.init(allocator, "");
        defer file.deinit();
        try file.loadFromBytes(source);
        const arena = file.arena;
        var gate: std.atomic.Value(bool) = .init(false);
        var threads: [8]std.Thread = undefined;
        var reports: [threads.len]?[:0]u8 = @splat(null);
        defer for (reports) |report| if (report) |json| allocator.free(json);
        var started: usize = 0;
        {
            defer for (threads[0..started]) |thread| thread.join();
            defer gate.store(true, .release);
            for (&threads, &reports) |*thread, *report| {
                thread.* = try std.Thread.spawn(.{}, run, .{ &gate, &file, report });
                started += 1;
            }
        }
        // Timing decides whether writes collide, so also check there were none.
        try std.testing.expectEqual(arena, file.arena);
        for (reports) |report| try std.testing.expectEqualStrings(expected, report orelse return error.ValidationFailed);
    }
}

test "a typed record whose ID is a preserved duplicate is checked with its own arguments" {
    const source = cold_host.testing_step_fixture.document("IFC4", &.{
        "#1=IFCPERSON($,'Name',$,$,$,$,$,$);",
        "#1=IFCCARTESIANPOINT((1.,2.));",
    });
    var file = IfcFile.init(std.testing.allocator, "");
    defer file.deinit();
    try file.loadFromBytesOptions(source, false, true);
    var report = try validate(std.testing.allocator, &file, try bind("IFC4"), .{});
    defer report.deinit();
    for (report.diagnostics) |diagnostic| try std.testing.expect(diagnostic.code != .attribute_count);
}
