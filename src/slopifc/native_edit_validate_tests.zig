//! Native live-validation C ABI: validate and preflight equal the
//! save/reopen oracle.
const std = @import("std");
const native = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const views = @import("native_edit_view.zig");
const live_validate = @import("native_edit_validate.zig");
const live = @import("edit/live_validation.zig");
const live_fixture = @import("edit/live_validation_test.zig");
const validator = @import("validator.zig");
const preflight = @import("validation_preflight.zig");
const parser = @import("parser/parser.zig");
const Schema = @import("schema/metadata.zig").Schema;
const Result = session.Result;
const Owner = session.Owner;
const View = views.View;
const Status = native.testing.EditStatus;
const a = std.testing.allocator;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

fn openOwner(source: []const u8) !*Owner {
    var handle: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, null, &handle, null));
    return handle.?;
}
fn close(owner: *Owner) void {
    native.slopifc_native_edit_close(owner);
    native.slopifc_native_edit_release(owner);
}
fn history(owner: *Owner, comptime operation: enum { undo, redo, clear }) !void {
    var result: ?*Result = null;
    const status = switch (operation) {
        .undo => native.slopifc_native_edit_undo(owner, null, &result, null),
        .redo => native.slopifc_native_edit_redo(owner, null, &result, null),
        .clear => native.slopifc_native_edit_clear_history(owner, null, &result, null),
    };
    try eq(Status.ok, status);
    result.?.release();
}
fn savedBytes(owner: *Owner) ![]u8 {
    var bytes: ?*Result = null;
    var save: ?*session.Save = null;
    try eq(Status.ok, native.slopifc_native_edit_save_buffered(owner, null, &bytes, &save, null));
    defer bytes.?.release();
    native.slopifc_native_edit_release_save(save);
    return a.dupe(u8, bytes.?.bytes);
}
/// Raw statements through the core overlay, published like an ABI commit.
fn rawEdit(owner: *Owner, context: anytype, comptime stage: fn (*Owner, @TypeOf(context)) anyerror!void) !void {
    owner.lock();
    defer owner.unlock();
    const old = owner.cursor();
    try owner.overlay.begin();
    errdefer owner.overlay.abort();
    try stage(owner, context);
    const summary = try owner.overlay.nativeCommit(owner.base());
    const result = try Result.create(2, summary.touched_ids.len);
    defer result.release();
    owner.mutation(result, summary, old);
}
fn replaceId(owner: *Owner, id: u64, text: []const u8) !void {
    try owner.overlay.replace(owner.base(), owner.base().baseRowForId(id).?, text);
}
const Edits = struct {
    /// Repair a SELECT, break another, drop a row, append a GlobalId repeat
    /// and a wrong-typed point.
    fn first(owner: *Owner, schema: Schema) !void {
        const base = owner.base();
        try replaceId(owner, 4900, "#4900=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL('fixed'),$);");
        try replaceId(owner, 6000, "#6000=IFCPROPERTYSINGLEVALUE('label',$,IFCLABEL(123),$);");
        try owner.overlay.delete(base, base.baseRowForId(4600).?);
        const id = try owner.overlay.reserveIds(base, 2);
        var buffer: [128]u8 = undefined;
        _ = try owner.overlay.create(base, try std.fmt.bufPrint(&buffer, "#{d}=IFCCARTESIANPOINT((7.,'y',9.));", .{id}));
        _ = try owner.overlay.create(base, switch (schema) {
            .ifc2x3 => try std.fmt.bufPrint(&buffer, "#{d}=IFCWALL('0123456789ABCDEFGHIJKL',$,'Wall',$,$,$,$,$);", .{id + 1}),
            else => try std.fmt.bufPrint(&buffer, "#{d}=IFCWALL('0123456789ABCDEFGHIJKL',$,'Wall',$,$,$,$,$,.NOTDEFINED.);", .{id + 1}),
        });
    }
    fn later(owner: *Owner, _: void) !void {
        try replaceId(owner, 4400, "#4400=IFCPROPERTYSINGLEVALUE('p',$,IFCCOMPLEXNUMBER((1.,2.)),$);");
    }
    /// A distinct change each round, so every commit adds history.
    fn round(owner: *Owner, index: usize) !void {
        var buffer: [96]u8 = undefined;
        try replaceId(owner, 6000, try std.fmt.bufPrint(&buffer, "#6000=IFCPROPERTYSINGLEVALUE('round {d}',$,IFCLABEL('x'),$);", .{index}));
    }
};

fn input(stamp: session.pins.Stamp) validator.InputStamp {
    return .{ .owner = stamp.owner, .revision = stamp.revision, .storage = stamp.storage };
}

/// The eager JSON of `bytes` after a fresh parse, echoing `stamp`.
fn reopenedJson(bytes: []const u8, options: validator.Options, stamp: session.pins.Stamp) ![:0]u8 {
    var file = parser.IfcFile.init(a, "saved.ifc");
    defer file.deinit();
    try file.loadFromBytes(bytes);
    var with_input = options;
    with_input.input = input(stamp);
    return validator.fileJson(a, &file, with_input);
}

/// The eager preflight of two byte strings: the native oracle.
fn reopenedPreflight(baseline: []const u8, candidate: []const u8, options: validator.Options, stamps: [2]session.pins.Stamp, key_limit: u32) ![:0]u8 {
    var files: [2]parser.IfcFile = .{ parser.IfcFile.init(a, "opened.ifc"), parser.IfcFile.init(a, "saved.ifc") };
    defer for (&files) |*file| file.deinit();
    try files[0].loadFromBytes(baseline);
    try files[1].loadFromBytes(candidate);
    const Eager = preflight.Side(validator.FileSource);
    var sources: [2]validator.FileSource = .{ .{ .file = &files[0] }, .{ .file = &files[1] } };
    var base_options = options;
    base_options.max_diagnostics = 0;
    base_options.input = input(stamps[0]);
    var base = try Eager.run(a, &sources[0], try validator.bind(files[0].header.schemaName().?), base_options, key_limit);
    defer base.report.deinit();
    defer base.aggregate.deinit();
    var candidate_options = options;
    candidate_options.input = input(stamps[1]);
    var side = try Eager.run(a, &sources[1], try validator.bind(files[1].header.schemaName().?), candidate_options, key_limit);
    defer side.report.deinit();
    defer side.aggregate.deinit();
    var delta = try preflight.compare(a, &base.aggregate, &side.aggregate, options.max_diagnostics);
    defer delta.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try preflight.writeResultJson(&output.writer, &side.report, &delta, &base.aggregate, &side.aggregate);
    return output.toOwnedSliceSentinel(0);
}

fn request(options: struct { version: u32 = 2, max_diagnostics: u64 = 1_000, work_budget: ?u64 = null, memory_limit: ?u64 = null, expected: ?session.pins.Stamp = null, key_limit: u32 = 0 }) live_validate.ValidateRequest {
    var flags: u32 = 0;
    if (options.work_budget != null) flags |= live_validate.flag_work_budget;
    if (options.memory_limit != null) flags |= live_validate.flag_memory_limit;
    if (options.expected != null) flags |= live_validate.flag_expected_stamp;
    const stamp = options.expected orelse session.pins.Stamp{ .owner = 0, .revision = 0, .storage = 0 };
    return .{
        .budget_version = options.version,
        .flags = flags,
        .key_limit = options.key_limit,
        .max_diagnostics = options.max_diagnostics,
        .work_budget = options.work_budget orelse 0,
        .memory_limit = options.memory_limit orelse 0,
        .owner_generation = stamp.owner,
        .revision = stamp.revision,
        .storage_generation = stamp.storage,
    };
}

const Call = struct {
    result: *Result,
    fn text(self: Call) []const u8 {
        return self.result.bytes[0 .. self.result.bytes.len - 1];
    }
};

fn callValidate(model: ?*Owner, view: ?*const View, input_request: live_validate.ValidateRequest, token: ?*session.Cancellation) !Call {
    var result: ?*Result = null;
    var failure: ?*native.Error = null;
    const status = live_validate.slopifc_native_edit_validate(model, view, &input_request, token, &result, &failure);
    defer native.slopifc_native_edit_error_release(failure);
    if (status != .ok) return error.TestUnexpectedStatus;
    try eq(live_validate.result_kind, result.?.view.kind);
    return .{ .result = result.? };
}

fn callPreflight(model: ?*Owner, baseline: ?*const View, candidate: ?*const View, input_request: live_validate.ValidateRequest) !Call {
    var result: ?*Result = null;
    var failure: ?*native.Error = null;
    const status = live_validate.slopifc_native_edit_validate_preflight(model, baseline, candidate, &input_request, null, &result, &failure);
    defer native.slopifc_native_edit_error_release(failure);
    if (status != .ok) return error.TestUnexpectedStatus;
    return .{ .result = result.? };
}

fn acquireView(owner: *Owner, kind: u32) !*View {
    var selector: views.Selector = .{ .kind = kind };
    var handle: ?*View = null;
    try eq(Status.ok, views.slopifc_native_edit_view_acquire(owner, &selector, &handle, null));
    return handle.?;
}

test "native validate and preflight equal the save/reopen oracle on IFC2X3, IFC4 and IFC4X3" {
    inline for (.{ Schema.ifc2x3, Schema.ifc4, Schema.ifc4x3_add2 }) |schema| {
        const source = live_fixture.fixture(schema);
        const owner = try openOwner(source);
        defer close(owner);
        const opened_view = try acquireView(owner, views.selector_opened);
        defer views.slopifc_native_edit_view_release(opened_view);
        try rawEdit(owner, schema, Edits.first);
        const saved = try savedBytes(owner);
        defer a.free(saved);
        const stamp = owner.stamp();
        const opened_stamp = opened_view.pin.stamp();
        try eq(@as(u64, 0), opened_stamp.revision);

        // v2 and v1 reports of the current revision, by model and by view.
        for ([_]?u64{ null, 0, 7, 41, 1_000_000 }) |budget| {
            for ([_]u64{ 0, 2, 1_000 }) |cap| {
                const expected = try reopenedJson(saved, .{ .budget_version = .v2, .work_budget = budget, .max_diagnostics = cap }, stamp);
                defer a.free(expected);
                const call = try callValidate(owner, null, request(.{ .work_budget = budget, .max_diagnostics = cap }), null);
                defer call.result.release();
                try std.testing.expectEqualStrings(expected, call.text());
                try eq(stamp.revision, call.result.view.state.revision);
            }
        }
        const legacy = try reopenedJson(saved, .{}, stamp);
        defer a.free(legacy);
        const legacy_call = try callValidate(owner, null, request(.{ .version = 1 }), null);
        defer legacy_call.result.release();
        try std.testing.expectEqualStrings(legacy, legacy_call.text());

        // Preflight against the opened revision (null baseline, or the
        // opened view), and against a retained current view after a commit.
        const current_view = try acquireView(owner, views.selector_current);
        defer views.slopifc_native_edit_view_release(current_view);
        for ([_]?u64{ null, 30 }) |budget| {
            for ([_]u32{ 0, 2 }) |key_limit| {
                const expected = try reopenedPreflight(source, saved, .{ .budget_version = .v2, .work_budget = budget, .max_diagnostics = 3 }, .{ opened_stamp, stamp }, if (key_limit == 0) preflight.default_key_limit else key_limit);
                defer a.free(expected);
                const by_model = try callPreflight(owner, null, null, request(.{ .work_budget = budget, .max_diagnostics = 3, .key_limit = key_limit }));
                defer by_model.result.release();
                try std.testing.expectEqualStrings(expected, by_model.text());
                const by_views = try callPreflight(null, opened_view, current_view, request(.{ .work_budget = budget, .max_diagnostics = 3, .key_limit = key_limit }));
                defer by_views.result.release();
                try std.testing.expectEqualStrings(expected, by_views.text());
            }
        }
        try rawEdit(owner, {}, Edits.later);
        const retained_expected = try reopenedPreflight(source, saved, .{ .budget_version = .v2, .max_diagnostics = 1_000 }, .{ opened_stamp, stamp }, preflight.default_key_limit);
        defer a.free(retained_expected);
        const retained = try callPreflight(owner, null, current_view, request(.{}));
        defer retained.result.release();
        try std.testing.expectEqualStrings(retained_expected, retained.text());
        try expect(std.mem.indexOf(u8, retained.text(), "\"status\":\"new_errors\"") != null);
    }
}
