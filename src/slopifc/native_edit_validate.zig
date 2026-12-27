//! Native live validation on an edit owner: M4-D's v1 report, M6 A1b's v2
//! report and the diagnostic-delta preflight, plus their C ABI (edit feature
//! bit 25, `SLOPIFC_EDIT_FEATURE_LIVE_VALIDATION`).
//!
//! Locking. A revision is pinned under the owner lock, then validated
//! without it, so commit, undo, redo and clear-history may advance the owner
//! while the report is built. Close revokes in-flight runs (CLOSED_MODEL).
//!
//! Memory. Reports, preflight keys and working memory come from the caller's
//! allocator (the C ABI uses the C heap), not the owner's edit budget. The
//! request's `memory_limit` bounds the working memory of each run and stops
//! it, as a work budget does; the owned JSON result outlives the pin, the
//! owner and close.
const std = @import("std");
const session = @import("native_edit_session.zig");
const live = @import("edit/live_validation.zig");
const OpenErrorDetail = @import("parser/record_store.zig").OpenErrorDetail;
const pins = session.pins;
const validator = @import("validator.zig");
const preflight = @import("validation_preflight.zig");

/// Edit ABI feature bit 25. #386 owns 7-13, #391 14-20, #387 21, GH E2
/// (#394) 22-23 and the M5-2b edit ledger 24 (bindings.md, feature bit and
/// status registry). Result kind 10: GH E2 holds 9, M7 C1a takes 11.
pub const feature_bit: u64 = 1 << 25;
pub const result_kind: u32 = 10;

pub const Request = struct {
    /// Null pins the current revision; otherwise it must equal the current
    /// stamp, or the request fails with EndpointExpired.
    expected: ?pins.Stamp = null,
    max_diagnostics: usize = 1_000,
    work_budget: ?u64 = null,
    budget_version: validator.BudgetVersion = .v1,
    memory_limit: ?usize = null,
    /// Preflight keys per side.
    key_limit: u32 = preflight.default_key_limit,
    cancellation: ?*const session.Cancellation = null,

    fn options(self: Request) live.Options {
        return .{
            .max_diagnostics = self.max_diagnostics,
            .work_budget = self.work_budget,
            .budget_version = self.budget_version,
            .memory_limit = self.memory_limit,
            .cancellation = if (self.cancellation) |token| .{ .context = token, .is_cancelled = cancelled } else null,
        };
    }
};

fn cancelled(context: *const anyopaque) bool {
    const token: *const session.Cancellation = @ptrCast(@alignCast(context));
    return token.requested.load(.acquire) != 0;
}

/// Validate a retained pin. Keep `handle` alive for the call.
pub fn validatePin(allocator: std.mem.Allocator, handle: session.Pin, request: Request) !live.Report {
    var borrow = try handle.borrow();
    defer borrow.end();
    return live.validate(allocator, &borrow, try live.bind(&borrow), request.options());
}

/// Pin the owner's committed revision and validate it.
pub fn validate(allocator: std.mem.Allocator, owner: *session.Owner, request: Request) !live.Report {
    const handle = try owner.acquirePin(request.expected);
    defer handle.release();
    return validatePin(allocator, handle, request);
}

/// The JSON report (format 1 for budget v1, 2 for v2) of a retained pin.
pub fn jsonPin(allocator: std.mem.Allocator, handle: session.Pin, request: Request) ![:0]u8 {
    return jsonPinWithDetail(allocator, handle, request, null);
}

fn jsonPinWithDetail(allocator: std.mem.Allocator, handle: session.Pin, request: Request, detail: ?*OpenErrorDetail) ![:0]u8 {
    var borrow = try handle.borrow();
    defer borrow.end();
    return live.jsonWithDetail(allocator, &borrow, request.options(), detail);
}

/// The JSON report of the owner's committed revision.
pub fn json(allocator: std.mem.Allocator, owner: *session.Owner, request: Request) ![:0]u8 {
    const handle = try owner.acquirePin(request.expected);
    defer handle.release();
    return jsonPin(allocator, handle, request);
}

/// Preflight JSON: the candidate's report and its delta against the
/// baseline (`validation_preflight.writeResultJson`). Both pins stay
/// retained by the caller for the call.
pub fn preflightPins(allocator: std.mem.Allocator, baseline: session.Pin, candidate: session.Pin, request: Request) ![:0]u8 {
    var base_borrow = try baseline.borrow();
    defer base_borrow.end();
    var borrow = try candidate.borrow();
    defer borrow.end();
    return live.preflightJson(allocator, &base_borrow, &borrow, request.options(), request.key_limit);
}

/// Preflight the owner's committed revision against its opened revision.
pub fn preflightOpened(allocator: std.mem.Allocator, owner: *session.Owner, request: Request) ![:0]u8 {
    const pair = try session.acquirePair(.{ .opened = owner }, .{ .current = .{ .owner = owner, .expected = request.expected } });
    defer pair[0].release();
    defer pair[1].release();
    return preflightPins(allocator, pair[0], pair[1], request);
}

pub const Verdict = validator.Verdict;

// ---------------------------------------------------------------------------
// C ABI

const abi = @import("native_edit_abi.zig");
const views = @import("native_edit_view.zig");
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Status = abi.Status;
const Error = abi.Error;

pub const flag_work_budget = preflight.flag_work_budget;
pub const flag_memory_limit = preflight.flag_memory_limit;
pub const flag_expected_stamp = preflight.flag_expected_stamp;
pub const profile_ifc_instance_v1 = preflight.profile_ifc_instance_v1;

/// `SlopIfcEditValidateRequest`, shared with the WASM exports.
pub const ValidateRequest = preflight.WireRequest;

fn decode(input: ?*const ValidateRequest, token: ?*session.Cancellation) !Request {
    const decoded = try preflight.decodeWire(input orelse return error.InvalidArgument);
    return .{
        .expected = if (decoded.expected) |stamp| .{ .owner = stamp.owner, .revision = stamp.revision, .storage = stamp.storage } else null,
        .max_diagnostics = decoded.options.max_diagnostics,
        .work_budget = decoded.options.work_budget,
        .budget_version = decoded.options.budget_version,
        .memory_limit = decoded.options.memory_limit,
        .key_limit = decoded.key_limit,
        .cancellation = token,
    };
}

/// A view given with a model must belong to it; an expected stamp only
/// applies to the current revision, never to a view's.
fn ownerOf(model: ?*Owner, view: ?*const views.View) !*Owner {
    if (view) |handle| {
        if (model) |owner| if (owner != handle.pin.owner) return error.WrongOwner;
        return handle.pin.owner;
    }
    return model orelse error.InvalidArgument;
}

fn finish(json_bytes: [:0]u8, stamp: pins.Stamp) !*Result {
    errdefer a.free(json_bytes);
    const result = try Result.create(result_kind, 0);
    // `Result.release` frees `bytes` with the C heap, like this JSON.
    result.bytes = json_bytes[0 .. json_bytes.len + 1];
    result.view.bytes = session.Bytes.from(json_bytes);
    result.view.state.owner_generation = stamp.owner;
    result.view.state.revision = stamp.revision;
    result.view.state.storage_generation = stamp.storage;
    return result;
}

/// The C calls refuse an already cancelled token before pinning, as other
/// native reads do; a token cancelled during the run stops it instead, and
/// the report says so (`stop.reason`).
fn validateC(model: ?*Owner, view: ?*const views.View, request: Request, detail: *OpenErrorDetail) !*Result {
    try session.Cancellation.check(request.cancellation);
    const owner = try ownerOf(model, view);
    if (view != null and request.expected != null) return error.InvalidArgument;
    const handle = if (view) |held| try held.pin.retain() else try owner.acquirePin(request.expected);
    defer handle.release();
    return finish(try jsonPinWithDetail(a, handle, request, detail), handle.stamp());
}

fn preflightC(model: ?*Owner, baseline: ?*const views.View, candidate: ?*const views.View, request: Request) !*Result {
    try session.Cancellation.check(request.cancellation);
    const owner = try ownerOf(model, candidate);
    if (candidate != null and request.expected != null) return error.InvalidArgument;
    // Both revisions must be one model's, with or without a model argument:
    // a delta between two models is not a preflight.
    if (baseline) |held| if (held.pin.owner != owner) return error.WrongOwner;
    const base = if (baseline) |held| try held.pin.retain() else try owner.acquireOpenedPin();
    defer base.release();
    const pinned = if (candidate) |held| try held.pin.retain() else try owner.acquirePin(request.expected);
    defer pinned.release();
    return finish(try preflightPins(a, base, pinned, request), pinned.stamp());
}

/// The JSON report of `view`'s revision, or of the model's current one when
/// `view` is null (with EXPECTED_STAMP, refused with ENDPOINT_EXPIRED unless
/// current). Result kind 10: UTF-8 JSON in `bytes`, owned, outliving close.
pub export fn slopifc_native_edit_validate(model: ?*Owner, view: ?*const views.View, request: ?*const ValidateRequest, token: ?*session.Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const decoded = decode(request, token) catch |err| return abi.fail(err_out, err, .{});
    if (model) |owner| owner.retain();
    defer if (model) |owner| owner.release();
    var detail: OpenErrorDetail = .{};
    target.* = validateC(model, view, decoded, &detail) catch |err| {
        var context = expectedContext(model, decoded);
        context.detail_message = detail.slice();
        return abi.fail(err_out, err, context);
    };
    return .ok;
}

/// Preflight JSON (`{"format_version":1,"report":...,"delta":...}`): the
/// candidate's v2 report and its diagnostic delta against the baseline.
/// A null baseline is the model's opened revision; a null candidate its
/// current one. Result kind 10, as `slopifc_native_edit_validate`.
pub export fn slopifc_native_edit_validate_preflight(model: ?*Owner, baseline: ?*const views.View, candidate: ?*const views.View, request: ?*const ValidateRequest, token: ?*session.Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const decoded = decode(request, token) catch |err| return abi.fail(err_out, err, .{});
    if (model) |owner| owner.retain();
    defer if (model) |owner| owner.release();
    target.* = preflightC(model, baseline, candidate, decoded) catch |err| return abi.fail(err_out, err, expectedContext(model, decoded));
    return .ok;
}

fn expectedContext(model: ?*Owner, request: Request) abi.Context {
    const stamp = request.expected orelse return .{};
    const owner = model orelse return .{ .expected = stamp.revision };
    owner.lock();
    defer owner.unlock();
    return .{ .expected = stamp.revision, .current = owner.overlay.revision };
}
