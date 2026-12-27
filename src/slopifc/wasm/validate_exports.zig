//! M6 A1b worker transport: live validation and the diagnostic-delta
//! preflight over M4-A pins in the model's A1a view registry, so a
//! validation shares the head snapshot with the model's views.
//!
//! The worker thread is the owner lock, so each export runs to completion
//! against committed state; a staged transaction stays invisible. View id 0
//! means "pin for this call": the current committed revision for a
//! candidate (with EXPECTED_STAMP, refused unless current), the opened
//! revision for a preflight baseline. A nonzero id validates that view's
//! exact revision.
//!
//! Output. The JSON (`validator` format 1 or 2, or the preflight result) is
//! written to a buffer the host borrows until the next validation call or
//! close; the host copies or decodes it.
//!
//! Memory. Working memory, the JSON and the cached preflight baseline come
//! from the edit memory allocator, so they count against the edit memory
//! limit like pins. The request's `memory_limit` bounds each run's working
//! memory and stops it as run control. The single-slot baseline cache is
//! reused only for the same stamp, accounting, key limit, work budget and
//! memory limit, and only when complete (`Aggregate.reusable`), so a cached
//! answer equals the uncached one byte for byte; it is released on close.
const std = @import("std");
const models = @import("model.zig");
const Model = models.Model;
const mem = @import("memory.zig");
const types = @import("types.zig");
const pin = @import("../edit/pin.zig");
const live = @import("../edit/live_validation.zig");
const preflight = @import("../validation_preflight.zig");
const edit_memory = @import("../edit/memory.zig");
const views_api = @import("view_exports.zig");
const state_module = @import("view_state.zig");
const Views = state_module.Views;
const allocator = state_module.edit_allocator;
const ok = types.ok;

/// `out_flags` bit 0: the preflight reused the cached baseline.
pub const preflight_baseline_cached: u32 = 1 << 0;

const Target = struct { model: *Model, views: *Views, request: preflight.Decoded };
const Prepared = union(enum) { target: Target, status: i32 };

fn prepare(handle: u32, request: *align(1) const preflight.WireRequest, nonce: u64) Prepared {
    if (!mem.validSlice(preflight.WireRequest, request, 1)) return .{ .status = mem.fail(.invalid_argument, "invalid validate request", .{}) };
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return .{ .status = s },
        .model => |m| m,
    };
    const copy = request.*;
    const decoded = preflight.decodeWire(&copy) catch |err| return .{ .status = failure(err) };
    const views = views_api.ensureViews(model, nonce) catch |err| return .{ .status = failure(err) };
    return .{ .target = .{ .model = model, .views = views, .request = decoded } };
}

/// One retained snapshot reference: the view's, or one pinned for the call.
/// Release with `views_api.releaseSnapshot`.
fn resolve(target: Target, id: u32, comptime fallback: enum { current, opened }) !*pin.Snapshot {
    const views = target.views;
    if (id != 0) {
        if (fallback == .current and target.request.expected != null) return error.InvalidArgument;
        const index = views.find(id) orelse return error.UnknownView;
        if (views.registry.closed()) return error.ClosedModel;
        const snapshot = views.handles.items[index].snapshot;
        snapshot.retain();
        return snapshot;
    }
    views.registry.dropStale(views_api.host(target.model, views).stamp());
    const host = views_api.host(target.model, views);
    return switch (fallback) {
        .current => pin.acquire(host, if (target.request.expected) |s| .{ .owner = s.owner, .revision = s.revision, .storage = s.storage } else null),
        .opened => pin.acquireOpened(host),
    } catch |err| {
        if (err == error.ResourceLimit) edit_memory.noteRequest(@intCast(@min(pin.estimateBytes(host), std.math.maxInt(usize))));
        return err;
    };
}

/// Keep `allocation` until the next call; the host reads its first `len` bytes.
fn publish(views: *Views, allocation: []u8, len: usize, out: *align(1) types.Span) void {
    allocator.free(views.report);
    views.report = allocation;
    out.* = types.Span.of(allocation[0..len]);
}

fn failure(err: anyerror) i32 {
    if (err == error.UnknownView) return mem.fail(.invalid_handle, "view: UnknownView", .{});
    return views_api.failure(err);
}

/// The JSON report of view `view_id` (0: the current committed revision).
pub export fn slopifc_wasm_edit_view_validate(handle: u32, view_id: u32, request: *align(1) const preflight.WireRequest, nonce: u64, out: *align(1) types.Span) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid validate output")) |s| return s;
    const target = switch (prepare(handle, request, nonce)) {
        .status => |s| return s,
        .target => |t| t,
    };
    const snapshot = resolve(target, view_id, .current) catch |err| return failure(err);
    defer views_api.releaseSnapshot(target.views, snapshot);
    var borrow = pin.Borrow.begin(snapshot) catch |err| return failure(err);
    defer borrow.end();
    var detail: @import("../parser/record_store.zig").OpenErrorDetail = .{};
    const text = live.jsonWithDetail(allocator, &borrow, target.request.options, &detail) catch |err| {
        if (detail.slice()) |msg| return mem.fail(.invalid_state, "view: {s}", .{msg});
        return failure(err);
    };
    publish(target.views, text[0 .. text.len + 1], text.len, out);
    return ok;
}

/// The preflight JSON of `candidate_id` (0: current) against `baseline_id`
/// (0: the opened revision), reusing the cached baseline when it serves.
pub export fn slopifc_wasm_edit_view_preflight(handle: u32, baseline_id: u32, candidate_id: u32, request: *align(1) const preflight.WireRequest, nonce: u64, out: *align(1) types.Span, out_flags: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid preflight output")) |s| return s;
    if (mem.validateOutput(u32, out_flags, "invalid preflight flags output")) |s| return s;
    const target = switch (prepare(handle, request, nonce)) {
        .status => |s| return s,
        .target => |t| t,
    };
    const views = target.views;
    const options = target.request.options;
    const key_limit = target.request.key_limit;

    const base_snapshot = resolve(target, baseline_id, .opened) catch |err| return failure(err);
    defer views_api.releaseSnapshot(views, base_snapshot);
    const candidate = resolve(target, candidate_id, .current) catch |err| return failure(err);
    defer views_api.releaseSnapshot(views, candidate);

    var base_borrow = pin.Borrow.begin(base_snapshot) catch |err| return failure(err);
    defer base_borrow.end();
    const schema = live.bind(&base_borrow) catch |err| return failure(err);
    const accounting: preflight.Accounting = .{ .schema_release = schema.entry.release_name, .profile = options.profile, .budget_version = options.budget_version };
    var cached = false;
    if (views.baseline) |*held| {
        if (held.reusable(live.inputOf(&base_borrow), accounting, .{ .key_limit = key_limit, .work_budget = options.work_budget, .memory_limit = options.memory_limit })) {
            cached = true;
        } else {
            held.deinit();
            views.baseline = null;
        }
    }
    if (!cached) views.baseline = live.collectBaseline(allocator, &base_borrow, options, key_limit) catch |err| return failure(err);
    const baseline = &views.baseline.?;

    var borrow = pin.Borrow.begin(candidate) catch |err| return failure(err);
    defer borrow.end();
    var result = live.preflightAgainst(allocator, baseline, &borrow, options, key_limit) catch |err| return failure(err);
    defer result.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    result.writeJson(&output.writer, baseline) catch return failure(error.OutOfMemory);
    const text = output.toOwnedSlice() catch |err| return failure(err);
    publish(views, text, text.len, out);
    out_flags.* = if (cached) preflight_baseline_cached else 0;
    return ok;
}
