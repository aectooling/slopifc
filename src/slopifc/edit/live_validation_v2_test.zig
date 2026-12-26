//! v2 validation preflight against the eager oracle. Platform neutral:
//! compiled for the native core suite and for wasm32-wasi.
//!
//! Oracle. Delta accuracy is checked against the multiset difference of two
//! complete, uncapped eager reports.
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const pin_test = @import("pin_test.zig");
const live = @import("live_validation.zig");
const m4d = @import("live_validation_test.zig");
const header = @import("header.zig");
const validator = @import("../validator.zig");
const preflight = @import("../validation_preflight.zig");
const parser = @import("../parser/parser.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const Model = pin_test.Model;
const a = t.allocator;

const v2: validator.BudgetVersion = .v2;

fn options(base: validator.Options) validator.Options {
    var result = base;
    result.budget_version = v2;
    return result;
}

/// A reopened copy of a pinned revision. The file borrows `bytes`.
const Reopened = struct {
    bytes: []u8,
    file: parser.IfcFile,

    fn of(snapshot: *const pin.Snapshot) !*Reopened {
        const self = try a.create(Reopened);
        errdefer a.destroy(self);
        self.bytes = try pin_test.saveSnapshot(a, snapshot);
        errdefer a.free(self.bytes);
        self.file = parser.IfcFile.init(a, "saved.ifc");
        errdefer self.file.deinit();
        try self.file.loadFromBytes(self.bytes);
        return self;
    }
    fn deinit(self: *Reopened) void {
        self.file.deinit();
        a.free(self.bytes);
        a.destroy(self);
    }
};

fn stampInput(snapshot: *const pin.Snapshot) validator.InputStamp {
    return .{ .owner = snapshot.stamp.owner, .revision = snapshot.stamp.revision, .storage = snapshot.stamp.storage };
}

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

const Checkpoints = struct {
    items: std.ArrayList(*pin.Snapshot) = .empty,

    fn take(self: *Checkpoints, snapshot: *pin.Snapshot) !void {
        errdefer snapshot.releaseLocked();
        try self.items.append(a, snapshot);
    }
    fn deinit(self: *Checkpoints) void {
        for (self.items.items) |snapshot| snapshot.releaseLocked();
        self.items.deinit(a);
    }
};

/// Original, edited, undone, redone and appended/tombstoned revisions over
/// the M4-D fixture, plus the opened pin taken after the edits.
fn revisions(comptime schema: Schema, model: *Model, points: *Checkpoints) !void {
    const base = model.base();
    const o = &model.overlay;
    var buffer: [256]u8 = undefined;
    try points.take(try model.acquire()); // rev 0

    // Repair a SELECT (#4900), break another, append a GlobalId repeat
    // across base and overlay, a dangling-free polyloop and a point.
    try o.begin();
    try model.replace(4900, "#4900=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL('fixed'),$);");
    try model.replace(6000, "#6000=IFCPROPERTYSINGLEVALUE('label',$,IFCLABEL(123),$);");
    try o.delete(base, model.rowOf(4600));
    const first = try o.reserveIds(base, 3);
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((7.,8.,9.));", .{first}));
    _ = try o.create(base, try print(&buffer, "#{d}=IFCPOLYLOOP((#{d},#9000,#5800));", .{ first + 1, first }));
    _ = try o.create(base, try print(&buffer, comptime m4d.wallLine(schema, "{d}", "'0123456789ABCDEFGHIJKL'"), .{first + 2}));
    _ = try o.commit(base);
    try points.take(try model.acquire()); // rev 1

    // A repaired GlobalId, an appended row replaced and a header stamp.
    try o.begin();
    try model.replace(3700, comptime m4d.wallLine(schema, "3700", "'3700456789ABCDEFGHIJKL'"));
    try model.replace(first, try print(&buffer, "#{d}=IFCCARTESIANPOINT((7.,'y',9.));", .{first}));
    try header.stage(o, base, .{ .timestamp = "2026-11-23T10:00:00", .authors = &.{"A1b"}, .originating_system = "v2 test" });
    _ = try o.commit(base);
    try points.take(try model.acquire()); // rev 2

    _ = try o.undo();
    try points.take(try model.acquire()); // rev 3
    _ = try o.redo();
    try points.take(try model.acquire()); // rev 4
    _ = try o.undo();
    _ = try o.undo();
    try o.begin();
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((1.,1.));", .{try o.reserveIds(base, 1)}));
    try o.delete(base, model.rowOf(4000));
    _ = try o.commit(base);
    try points.take(try model.acquire()); // rev 7, tombstone + append
    try points.take(try pin.acquireOpened(model.host())); // the opened revision
}

/// Eager preflight over two parsed files, the oracle of the live preflight.
fn eagerPreflightJson(baseline: *parser.IfcFile, candidate: *parser.IfcFile, request: validator.Options, baseline_input: validator.InputStamp, candidate_input: validator.InputStamp, key_limit: u32) ![:0]u8 {
    const Eager = preflight.Side(validator.FileSource);
    var base_source: validator.FileSource = .{ .file = baseline };
    var base_request = request;
    base_request.max_diagnostics = 0;
    base_request.input = baseline_input;
    var base = try Eager.run(a, &base_source, try validator.bind(baseline.header.schemaName().?), base_request, key_limit);
    defer base.report.deinit();
    defer base.aggregate.deinit();
    var candidate_source: validator.FileSource = .{ .file = candidate };
    var candidate_request = request;
    candidate_request.input = candidate_input;
    var side = try Eager.run(a, &candidate_source, try validator.bind(candidate.header.schemaName().?), candidate_request, key_limit);
    defer side.report.deinit();
    defer side.aggregate.deinit();
    var delta = try preflight.compare(a, &base.aggregate, &side.aggregate, request.max_diagnostics);
    defer delta.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try preflight.writeResultJson(&output.writer, &side.report, &delta, &base.aggregate, &side.aggregate);
    return output.toOwnedSliceSentinel(0);
}

fn livePreflightJson(baseline: *const pin.Snapshot, candidate: *const pin.Snapshot, request: validator.Options, key_limit: u32) ![:0]u8 {
    var base_borrow = try pin.Borrow.begin(baseline);
    defer base_borrow.end();
    var borrow = try pin.Borrow.begin(candidate);
    defer borrow.end();
    return live.preflightJson(a, &base_borrow, &borrow, request, key_limit);
}

fn expectPreflightParity(baseline: *const pin.Snapshot, candidate: *const pin.Snapshot, request: validator.Options, key_limit: u32) !void {
    const left = try Reopened.of(baseline);
    defer left.deinit();
    const right = try Reopened.of(candidate);
    defer right.deinit();
    const expected = try eagerPreflightJson(&left.file, &right.file, request, stampInput(baseline), stampInput(candidate), key_limit);
    defer a.free(expected);
    const actual = try livePreflightJson(baseline, candidate, request, key_limit);
    defer a.free(actual);
    try t.expectEqualStrings(expected, actual);
}

fn livePreflight(baseline: *const pin.Snapshot, candidate: *const pin.Snapshot, request: validator.Options, key_limit: u32) !struct { base: preflight.Aggregate, result: live.Preflight } {
    var base_borrow = try pin.Borrow.begin(baseline);
    defer base_borrow.end();
    var base = try live.collectBaseline(a, &base_borrow, request, key_limit);
    errdefer base.deinit();
    var borrow = try pin.Borrow.begin(candidate);
    defer borrow.end();
    return .{ .base = base, .result = try live.preflightAgainst(a, &base, &borrow, request, key_limit) };
}

/// Count error findings of a complete, uncapped report by key.
fn findingMultiset(report: *const validator.ValidationReport, map: *std.StringHashMap(i64), sign: i64) !void {
    for (report.diagnostics) |diagnostic| {
        if (validator.kindOf(diagnostic.code) != .finding) continue;
        const key = try std.fmt.allocPrint(a, "{d}|{?d}|{s}|{s}|{s}", .{ @backingInt(diagnostic.code), diagnostic.instance_id, diagnostic.attribute_path orelse "", diagnostic.rule_id orelse "", diagnostic.message });
        const entry = try map.getOrPut(key);
        if (entry.found_existing) a.free(key) else entry.value_ptr.* = 0;
        entry.value_ptr.* += sign;
    }
}

/// Delta accuracy against an actual run: the multiset difference of two
/// complete eager reports with every diagnostic copied.
fn expectDeltaMatchesReports(baseline: *const pin.Snapshot, candidate: *const pin.Snapshot) !void {
    var full: [2]validator.ValidationReport = undefined;
    for ([_]*const pin.Snapshot{ baseline, candidate }, &full) |snapshot, *report| {
        const reopened = try Reopened.of(snapshot);
        defer reopened.deinit();
        report.* = try validator.validate(a, &reopened.file, try validator.bind(reopened.file.header.schemaName().?), options(.{ .max_diagnostics = std.math.maxInt(usize) }));
    }
    defer for (&full) |*report| report.deinit();
    var map = std.StringHashMap(i64).init(a);
    defer {
        var keys = map.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        map.deinit();
    }
    try findingMultiset(&full[0], &map, -1);
    try findingMultiset(&full[1], &map, 1);
    var new_errors: u64 = 0;
    var resolved_errors: u64 = 0;
    var values = map.valueIterator();
    while (values.next()) |value| {
        if (value.* > 0) new_errors += @intCast(value.*) else resolved_errors += @intCast(-value.*);
    }
    var run = try livePreflight(baseline, candidate, options(.{ .max_diagnostics = 0 }), preflight.default_key_limit);
    defer run.base.deinit();
    defer run.result.deinit();
    const delta = run.result.delta;
    try t.expectEqual(new_errors, delta.new_errors);
    try t.expectEqual(resolved_errors, delta.resolved_errors);
    try t.expectEqual(if (new_errors > 0) preflight.Status.new_errors else preflight.Status.no_new_errors, delta.status);
    // Zero preview rows, all counts.
    try t.expectEqual(@as(usize, 0), delta.new.len);
    try t.expectEqual(new_errors + delta.new_coverage > 0, delta.new_truncated);
}

test "preflight equals the eager oracle and the delta of two complete reports, across revisions and schemas" {
    inline for (.{ Schema.ifc2x3, Schema.ifc4, Schema.ifc4x3_add2 }) |schema| {
        const model = try Model.open(a, m4d.fixture(schema), 0x9F1);
        defer model.deinit();
        var points: Checkpoints = .{};
        defer points.deinit();
        try revisions(schema, model, &points);
        const opened = points.items.items[points.items.items.len - 1];
        for (points.items.items) |candidate| {
            try expectDeltaMatchesReports(opened, candidate);
            try expectPreflightParity(opened, candidate, options(.{}), preflight.default_key_limit);
            try expectPreflightParity(opened, candidate, options(.{ .max_diagnostics = 1 }), preflight.default_key_limit);
            try expectPreflightParity(opened, candidate, options(.{ .work_budget = 40 }), preflight.default_key_limit);
            try expectPreflightParity(opened, candidate, options(.{}), 3);
            // Revisions compare against each other too, not only the base.
            try expectDeltaMatchesReports(points.items.items[1], candidate);
        }
    }
}

test "an edit closes a hierarchy cycle even at cap zero, unless traversal stops before the closing edge" {
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCOMPLEXPROPERTY('a',$,'u',(#2));",
        "#2=IFCCOMPLEXPROPERTY('b',$,'u',(#3));",
        "#3=IFCPROPERTYSINGLEVALUE('c',$,$,$);",
    });
    const model = try Model.open(a, source, 98);
    defer model.deinit();
    const before = try model.acquire();
    defer before.releaseLocked();
    try model.overlay.begin();
    try model.replace(2, "#2=IFCCOMPLEXPROPERTY('b',$,'u',(#1));");
    _ = try model.overlay.commit(model.base());
    const after = try model.acquire();
    defer after.releaseLocked();
    try expectPreflightParity(before, after, options(.{}), preflight.default_key_limit);
    try expectDeltaMatchesReports(before, after);

    var borrow = try pin.Borrow.begin(after);
    defer borrow.end();
    const schema = try live.bind(&borrow);
    var full = try live.validate(a, &borrow, schema, options(.{ .max_diagnostics = 0 }));
    defer full.deinit();
    try t.expectEqual(validator.Verdict.invalid, full.report.verdict);
    try t.expectEqual(1, full.report.counts.error_findings);
    try t.expect(full.report.truncated);
    var short = try live.validate(a, &borrow, schema, options(.{ .work_budget = full.report.consumed_work - 1 }));
    defer short.deinit();
    try t.expectEqual(validator.StopReason.work_budget_exhausted, short.report.stop.?.reason);
    try t.expectEqual(validator.Pass.rule_pass, short.report.stop.?.pass);
    try t.expectEqual(0, short.report.counts.error_findings);
}

test "validation inverse counts survive edits and stop before checking an incomplete population" {
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCINDEXEDPOLYGONALFACE((1,2,3));",
        "#2=IFCINDEXEDPOLYGONALFACE((1,3,4));",
        "#3=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(1.,1.,0.),(0.,1.,0.)));",
        "#4=IFCPOLYGONALFACESET(#3,.F.,(#1,#2),$);",
    });
    const model = try Model.open(a, source, 98);
    defer model.deinit();
    const before = try model.acquire();
    defer before.releaseLocked();
    try model.overlay.begin();
    try model.replace(4, "#4=IFCPOLYGONALFACESET(#3,.F.,(#1),$);");
    _ = try model.overlay.commit(model.base());
    const after = try model.acquire();
    defer after.releaseLocked();
    try expectPreflightParity(before, after, options(.{}), preflight.default_key_limit);
    try expectDeltaMatchesReports(before, after);

    var borrow = try pin.Borrow.begin(after);
    defer borrow.end();
    const schema = try live.bind(&borrow);
    var full = try live.validate(a, &borrow, schema, options(.{}));
    defer full.deinit();
    try t.expectEqual(1, full.report.counts.error_findings);
    try t.expectEqual(2, full.report.diagnostics[0].instance_id.?);
    const reopened = try Reopened.of(after);
    defer reopened.deinit();
    // Interrupt the last FOR membership visit and each final bound check.
    for (0..4) |short| {
        var request = options(.{ .work_budget = full.report.consumed_work - short, .input = stampInput(after) });
        var expected = try validator.validate(a, &reopened.file, schema, request);
        defer expected.deinit();
        var actual = try live.validate(a, &borrow, schema, request);
        defer actual.deinit();
        try t.expectEqual(expected.stop, actual.report.stop);
        try t.expectEqual(expected.consumed_work, actual.report.consumed_work);
        try t.expectEqual(expected.counts, actual.report.counts);
        try t.expectEqual(@as(u64, @intFromBool(short == 0)), actual.report.counts.error_findings);
        if (short > 0) try t.expectEqual(validator.StopReason.work_budget_exhausted, actual.report.stop.?.reason);
        request.max_diagnostics = 0;
        var capped = try live.validate(a, &borrow, schema, request);
        defer capped.deinit();
        try t.expectEqual(actual.report.counts, capped.report.counts);
    }
}

test "validation inverse index growth is subject to the run memory limit" {
    // Every face has a mandatory ToFaceSet, so each row seeds a counter.
    // The peak is reached growing the index, after several complete rows.
    const source = comptime blk: {
        @setEvalBranchQuota(200000);
        var rows: [128][]const u8 = undefined;
        for (&rows, 1..) |*row, i| row.* = std.fmt.comptimePrint("#{d}=IFCINDEXEDPOLYGONALFACE((1,2,3));", .{i});
        break :blk @import("../testing/step_fixture.zig").document("IFC4", &rows);
    };
    const model = try Model.open(a, source, 98);
    defer model.deinit();
    const snapshot = try model.acquire();
    defer snapshot.releaseLocked();
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    const schema = try live.bind(&borrow);
    var full = try live.validate(a, &borrow, schema, options(.{ .memory_limit = std.math.maxInt(usize) }));
    defer full.deinit();
    try t.expectEqual(128, full.report.counts.error_findings);
    for ([_]usize{ 0, 1000 }) |cap| {
        var limited = try live.validate(a, &borrow, schema, options(.{ .memory_limit = full.report.memory_peak - 1, .max_diagnostics = cap }));
        defer limited.deinit();
        try t.expectEqual(validator.StopReason.memory_limit_exceeded, limited.report.stop.?.reason);
        try t.expectEqual(validator.Pass.rule_pass, limited.report.stop.?.pass);
        try t.expectEqual(0, limited.report.counts.error_findings);
        try t.expect(limited.report.consumed_work < full.report.consumed_work);
    }
}
