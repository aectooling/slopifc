//! Live geometry of edited models in the worker (M4-B part 2).
//!
//! Pinned revisions (M4-A) of the WASM owner, the render role index, and
//! selected or full preparation of a pinned revision, whole or in batches.
//! Every result is an owned live batch in this module's registry, read with
//! `slopifc_wasm_edit_live_batch_descriptor`/`_chunk` (the layouts of the
//! immutable batch exports) and released with `_close_batch`. A failed
//! preparation leaves every earlier batch readable.
//!
//! Isolation from the unedited read path (fuel read guard):
//! - Topology resolves through the per-preparation window store
//!   (`edit/scoped_geometry.zig`), never a hook in `IfcFile.cursorById`.
//! - State lives behind the type-erased `EditState.live`; `model.zig` and
//!   `edit_exports.zig` reach it only through function pointers, so a root
//!   that does not import this file (the static fuel driver) never compiles
//!   it. Live code keeps its own batch registry and hash-map contexts.
//!
//! Memory. Pins, the role index and per-preparation deltas use the edit
//! allocator, charged to the owner's edit memory limit. Preparation scratch
//! and output use the ABI allocator under the caller's byte cap, which is a
//! deterministic refusal: the same revision, scope and cap fail the same way.
//! A live iteration charges its projection and window to its context cap and
//! every byte it requests to its own byte cap (`live_geometry.Batches`).
//!
//! Statistics. `slopifc_wasm_edit_live_stats` reports the last live
//! operation of the model; `slopifc_wasm_edit_live_batch_stats` the active
//! iterator's own record, which later prepares and commits never touch.
//!
//! Owner identity. Pins carry an owner identity drawn, as read views draw
//! theirs (`view_exports.zig`), from the host nonce of the model's first pin
//! mixed with an instance counter, so stamps never alias across instances.
const std = @import("std");
const pin = @import("../edit/pin.zig");
const roles = @import("../edit/role_index.zig");
const scoped = @import("../edit/scoped_geometry.zig");
const representation = @import("representation.zig");
const live = @import("../live_geometry.zig");
const batches = @import("../geometry_batches.zig");
const curve_quality = @import("../geom/curve_quality.zig");
const geometry_report = @import("../geometry_report.zig");
const models = @import("model.zig");
const Model = models.Model;
const types = @import("types.zig");
const mem = @import("memory.zig");
const RenderDescriptor = types.RenderDescriptor;
const edit_memory = @import("../edit/memory.zig");
const ok = types.ok;
const abi_allocator = mem.abi_allocator;
/// Owner-charged allocator for pins, the role index and deltas.
const owner_allocator = if (types.is_wasm) edit_memory.allocator else abi_allocator;

/// 2: every export that takes a pin ID also takes the pin's owner identity
/// (M6-B1b), and the refresh exports (v1) that build on it take scene and
/// patch owners. 3: the geometry stream (`live_begin_stream` and friends,
/// `LiveStreamOptionsV1`), with the refresh exports at v2
/// (`refresh_full_begin`/`_next`). A host must refuse any other version
/// before calling them.
pub const live_abi_version: u32 = 3;

/// Pin handle and the stamp it holds.
pub const LivePin = extern struct {
    id: u32 = 0,
    reserved: u32 = 0,
    revision: u64 = 0,
    storage: u64 = 0,
    owner: u64 = 0,
};

pub const scope_full: u32 = 0;
pub const scope_selected: u32 = 1;

pub const LiveOptionsV1 = extern struct {
    version: u32 = 1,
    /// 0 full, 1 selected.
    scope: u32 = scope_full,
    /// Cap on every byte the preparation requests, result included; 0 is
    /// unbounded within the instance.
    limit_bytes: u64 = 0,
};

pub const LiveBatchOptionsV1 = extern struct {
    version: u32 = 1,
    scope: u32 = scope_full,
    target_bytes: u32 = 8 * 1024 * 1024,
    output_limit_bytes: u32 = 64 * 1024 * 1024,
    scratch_limit_bytes: u32 = 96 * 1024 * 1024,
    context_limit_bytes: u32 = 160 * 1024 * 1024,
    cache_limit_bytes: u32 = 64 * 1024 * 1024,
    /// 0 best effort, 1 strict.
    mode: u32 = 0,
    /// Cap on every byte the iteration holds requested at once, unreleased
    /// batches included; 0 is unbounded within the instance.
    limit_bytes: u64 = 0,
};

/// Statistics of the last live operation (prepare, begin or next batch).
pub const LiveStatsV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(LiveStatsV1),
    /// 0 hook, 1 window.
    topology: u32 = 0,
    scope: u32 = 0,
    /// `Status` of the operation.
    status: i32 = 0,
    /// 1 legacy cached.
    normal_mode: u32 = 0,
    preflight_enabled: u32 = 0,
    cache_enabled: u32 = 0,
    cache_bailed_out: u32 = 0,
    instance_count: u32 = 0,
    revision: u64 = 0,
    storage: u64 = 0,
    closure_rows: u64 = 0,
    projected_rows: u64 = 0,
    patched_rows: u64 = 0,
    window_rows: u64 = 0,
    window_bytes: u64 = 0,
    unresolved_references: u64 = 0,
    mapped_items: u64 = 0,
    representation_maps: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    cache_evictions: u64 = 0,
    /// Requested bytes: operation peak (refused or not; for an iterator, all
    /// it held at once), retained result, role index (owner lifetime) and
    /// this operation's delta.
    peak_bytes: u64 = 0,
    retained_bytes: u64 = 0,
    index_bytes: u64 = 0,
    delta_bytes: u64 = 0,
    /// Linear memory before and after the operation, in 64 KiB pages.
    pages_before: u32 = 0,
    pages_after: u32 = 0,
    /// Pins alive and their charged metadata.
    live_pins: u32 = 0,
    reserved: u32 = 0,
    pin_bytes: u64 = 0,
    /// Requested bytes of the live projection, window and selection of an
    /// iteration, charged to its context cap.
    projection_bytes: u64 = 0,
};

comptime {
    // Layout read by packages/wasm/src/abi/raw-api.ts.
    std.debug.assert(@sizeOf(LivePin) == 32);
    std.debug.assert(@offsetOf(LivePin, "owner") == 24);
    std.debug.assert(@sizeOf(LiveOptionsV1) == 16);
    std.debug.assert(@sizeOf(LiveBatchOptionsV1) == 40);
    std.debug.assert(@offsetOf(LiveBatchOptionsV1, "limit_bytes") == 32);
    std.debug.assert(@sizeOf(LiveStatsV1) == 208);
    std.debug.assert(@offsetOf(LiveStatsV1, "projection_bytes") == 200);
    std.debug.assert(@offsetOf(LiveStatsV1, "revision") == 40);
    std.debug.assert(@offsetOf(LiveStatsV1, "closure_rows") == 56);
    std.debug.assert(@offsetOf(LiveStatsV1, "peak_bytes") == 144);
    std.debug.assert(@offsetOf(LiveStatsV1, "pages_before") == 176);
    std.debug.assert(@offsetOf(LiveStatsV1, "pin_bytes") == 192);
    std.debug.assert(@backingInt(scoped.TopologyMode.window) == 1);
}

const PinEntry = struct { id: u32, snapshot: *pin.Snapshot };

pub const LiveState = struct {
    registry: pin.Registry = .{},
    /// Adopted from the first pin's host nonce; zero until then.
    identity: u64 = 0,
    base: ?roles.Base = null,
    pins: std.ArrayList(PinEntry) = .empty,
    next_pin: u32 = 1,
    iterator: ?*live.Batches = null,
    /// The active geometry stream (`live_begin_stream`).
    stream: ?*live.Windows = null,
    /// The last live operation of the model.
    stats: LiveStatsV1 = .{},
    /// The active iterator's own record: its begin and its batches only.
    iterator_stats: LiveStatsV1 = .{},
    /// Cache bailouts before this state existed, so before any live
    /// preparation: the immutable preparations' (`mesh_cache.bailouts`).
    /// Null when the state was created while the model was still `.open`,
    /// before its immutable preparation: that preparation's bailout would
    /// land after the capture, so the snapshot's run is unknown.
    snapshot_bailouts: ?u32 = null,
    /// M6 B1 displayed scenes and their unpublished patches
    /// (`refresh_exports.zig`). Each holds its own pin references.
    scenes: std.ArrayList(SceneEntry) = .empty,
    patches: std.ArrayList(PatchEntry) = .empty,
    next_scene: u32 = 1,
    next_patch: u32 = 1,
    /// Optional per-model override for live/refresh geometry curve sampling.
    /// When `curve_quality_set` is false, live/refresh calls inherit
    /// `model.curve_quality_options`.
    curve_quality_set: bool = false,
    curve_quality_options: ?curve_quality.Options = null,
};

pub const SceneEntry = struct { id: u32, scene: *refresh.Scene };
pub const PatchEntry = struct { id: u32, patch: *refresh.Patch };
const refresh = @import("../edit/refresh.zig");

pub fn stateOf(model: *Model) !*LiveState {
    if (model.edit_abi == null) {
        const edit_state = try abi_allocator.create(@import("edit_state.zig").EditState);
        edit_state.* = .{};
        model.edit_abi = edit_state;
    }
    const edit_state = model.edit_abi.?;
    if (liveOf(edit_state)) |state| return state;
    const state = try abi_allocator.create(LiveState);
    state.* = .{ .snapshot_bailouts = if (model.state == .open) null else @import("../geom/mesh_cache.zig").bailouts.load(.monotonic) };
    edit_state.live = state;
    edit_state.live_release = releaseState;
    edit_state.live_drop_stale = dropStale;
    return state;
}

pub fn liveOf(edit_state: *const @import("edit_state.zig").EditState) ?*LiveState {
    return @ptrCast(@alignCast(edit_state.live orelse return null));
}

fn dropStale(edit_state: *@import("edit_state.zig").EditState, model: *anyopaque) void {
    _ = edit_state;
    dropStaleHead(@ptrCast(@alignCast(model)));
}

/// Release every pin, the iterator and the role index. Called from close
/// before the overlay is freed, and by `slopifc_wasm_edit_live_reset`.
pub fn releaseState(edit_state: *@import("edit_state.zig").EditState) void {
    const state = liveOf(edit_state) orelse return;
    if (state.iterator) |iterator| iterator.destroy();
    if (state.stream) |windows| windows.destroy();
    for (state.patches.items) |entry| entry.patch.destroy();
    state.patches.deinit(abi_allocator);
    for (state.scenes.items) |entry| entry.scene.close();
    state.scenes.deinit(abi_allocator);
    for (state.pins.items) |entry| entry.snapshot.releaseLocked();
    state.pins.deinit(abi_allocator);
    state.registry.revoke();
    if (state.base) |*base| base.deinit(owner_allocator);
    abi_allocator.destroy(state);
    edit_state.live = null;
    edit_state.live_release = null;
    edit_state.live_drop_stale = null;
}

/// Drop a cached pin head whose stamp is no longer current. Pins the host
/// still holds keep their chunks; the cache alone never does.
pub fn dropStaleHead(model: *Model) void {
    const edit_state = model.edit_abi orelse return;
    const state = liveOf(edit_state) orelse return;
    state.registry.dropStale(host(model, state).stamp());
}

pub fn host(model: *Model, state: *LiveState) pin.Host {
    return .{
        .registry = &state.registry,
        .overlay = model.overlay,
        .base = model.editBase(),
        .id_order = model.id_order,
        .allocator = owner_allocator,
        .headroom = edit_memory.availableBytes(),
        .identity = state.identity,
        .base_storage = model.base_storage_generation,
    };
}

pub fn requireLive(handle: u32) union(enum) { status: i32, model: *Model } {
    return switch (models.requireModel(handle, &.{ .open, .sealed, .editing })) {
        .status => |s| .{ .status = s },
        .model => |m| .{ .model = m },
    };
}

/// Statuses use the edit reason form (`edit: <Error>; geometry`), which
/// hosts map to stable codes and word as geometry refusals: a cap or address
/// refusal is `resource_limit`, a stale pin `stale_revision`, a coverage gap
/// `internal_error`.
pub fn failure(err: anyerror) i32 {
    if (err == error.OutOfMemory) return @import("edit_exports.zig").failure(err);
    const status: types.Status = switch (err) {
        error.GeometryTooLarge, error.ResourceLimit, error.PinCapacity, error.AddressWindow => .range,
        error.InvalidOptions => .invalid_argument,
        error.ClosedModel, error.IteratorActive, error.IteratorClosed, error.IteratorFailed, error.Cancelled, error.StaleResult, error.FullRefreshRequired, error.SceneMismatch, error.PinMismatch, error.RevisionChanged, error.StreamIncomplete, error.FrameUnavailable => .invalid_state,
        else => .geometry,
    };
    return mem.fail(status, "edit: {s}; geometry", .{@errorName(err)});
}

/// `failure`, with the record when one of this revision cannot be read.
fn failureIn(snapshot: *pin.Snapshot, err: anyerror) i32 {
    switch (err) {
        error.OutOfMemory, error.ResourceLimit, error.GeometryTooLarge => return failure(err),
        else => {},
    }
    var borrow = pin.Borrow.begin(snapshot) catch return failure(err);
    defer borrow.end();
    const damage = (scoped.damageOf(abi_allocator, &borrow) catch null) orelse return failure(err);
    defer damage.destroy();
    if (err != damage.reason) return failure(err);
    return mem.fail(.parse, "edit: {s}; geometry; entity #{d}", .{ @errorName(err), damage.id });
}

pub fn findPin(state: *LiveState, id: u32) ?*pin.Snapshot {
    for (state.pins.items) |entry| if (entry.id == id) return entry.snapshot;
    return null;
}

/// Pin IDs count from 1 in every model, so a host holding pins of two
/// models can name another model's pin by mistake. Every export that takes
/// a pin ID also takes the owner identity the pin reported
/// (`LivePin.owner`); a mismatch is refused (`PinMismatch`, invalid_state)
/// before the pin is used or released.
fn ownedPin(state: *LiveState, id: u32, owner: u64) union(enum) { status: i32, snapshot: *pin.Snapshot } {
    const snapshot = findPin(state, id) orelse return .{ .status = mem.fail(.invalid_handle, "invalid live pin", .{}) };
    if (snapshot.stamp.owner != owner) return .{ .status = failure(error.PinMismatch) };
    return .{ .snapshot = snapshot };
}

pub fn ensureIndex(model: *Model, state: *LiveState) !*const roles.Base {
    if (state.base == null) state.base = try roles.Base.build(owner_allocator, model.editBase().store, model.schema.bound.?);
    return &state.base.?;
}

fn selection(ids: ?[*]align(1) const u64, count: u32) !?[]const u64 {
    const ptr = ids orelse return if (count == 0) null else error.InvalidOptions;
    if (count == 0) return &.{};
    if (@intFromPtr(ptr) % @alignOf(u64) != 0 or !mem.validSlice(u64, ptr, count)) return error.InvalidOptions;
    return @alignCast(ptr[0..count]);
}

pub fn begin(state: *LiveState, snapshot: *pin.Snapshot, scope: u32) void {
    state.stats = .{
        .topology = @backingInt(scoped.default_topology),
        .scope = scope,
        .revision = snapshot.stamp.revision,
        .storage = snapshot.stamp.storage,
        .pages_before = mem.noteWasmPages(),
    };
}

pub fn record(state: *LiveState, stats: scoped.Stats, status: i32) void {
    recordInto(&state.stats, state, stats, status);
}

pub fn recordInto(out: *LiveStatsV1, state: *const LiveState, stats: scoped.Stats, status: i32) void {
    out.status = status;
    out.peak_bytes = stats.peak_bytes;
    out.projection_bytes = stats.projection_bytes;
    out.topology = @backingInt(stats.topology);
    out.normal_mode = @backingInt(stats.admission.normal_mode);
    out.preflight_enabled = @intFromBool(stats.admission.preflight_enabled);
    out.cache_enabled = @intFromBool(stats.admission.enabled);
    out.cache_bailed_out = @intFromBool(stats.admission.bailed_out);
    out.closure_rows = stats.closure_rows;
    out.projected_rows = stats.projected_rows;
    out.patched_rows = stats.patched_rows;
    out.window_rows = stats.window_rows;
    out.window_bytes = stats.window_bytes;
    out.unresolved_references = stats.unresolved_references;
    out.mapped_items = stats.admission.mapped_items;
    out.representation_maps = stats.admission.representation_maps;
    out.cache_hits = stats.admission.hits;
    out.cache_misses = stats.admission.misses;
    out.cache_evictions = stats.admission.evictions;
    out.index_bytes = if (state.base) |*base| base.bytes() else 0;
    out.pages_after = mem.noteWasmPages();
    out.live_pins = state.registry.stats.live_snapshots;
    out.pin_bytes = state.registry.stats.metadata_bytes;
}

/// Pin the committed revision. Repeated pins at one stamp share a snapshot.
/// `nonce` is nonzero host entropy; the model's first pin adopts it, mixed
/// with an instance counter, as its owner identity (zero is refused).
pub export fn slopifc_wasm_edit_live_pin(handle: u32, nonce: u64, out: *align(1) LivePin) i32 {
    if (mem.validateOutput(LivePin, out, "invalid live pin output")) |s| return s;
    out.* = .{};
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (nonce == 0) return mem.fail(.invalid_argument, "live pin requires a nonzero host nonce", .{});
    const state = stateOf(model) catch |err| return failure(err);
    if (state.next_pin == std.math.maxInt(u32)) return mem.fail(.range, "live pin handles exhausted", .{});
    state.pins.ensureUnusedCapacity(abi_allocator, 1) catch |err| return failure(err);
    if (state.identity == 0) state.identity = @import("view_exports.zig").identityFrom(nonce);
    const h = host(model, state);
    state.registry.dropStale(h.stamp());
    const snapshot = pin.acquire(host(model, state), null) catch |err| return failure(err);
    const id = state.next_pin;
    state.next_pin += 1;
    state.pins.appendAssumeCapacity(.{ .id = id, .snapshot = snapshot });
    out.* = .{ .id = id, .revision = snapshot.stamp.revision, .storage = snapshot.stamp.storage, .owner = snapshot.stamp.owner };
    return ok;
}

/// Release a pin of this model. Another model's pin (`owner` differs) is
/// refused and nothing is released; an unknown ID is a no-op.
pub export fn slopifc_wasm_edit_live_pin_release(handle: u32, id: u32, owner: u64) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const edit_state = model.edit_abi orelse return ok;
    const state = liveOf(edit_state) orelse return ok;
    for (state.pins.items, 0..) |entry, i| if (entry.id == id) {
        if (entry.snapshot.stamp.owner != owner) return failure(error.PinMismatch);
        entry.snapshot.releaseLocked();
        _ = state.pins.swapRemove(i);
        // Let a clear-history reclaim what only a stale head still holds.
        state.registry.invalidateUnshared();
        return ok;
    };
    return ok;
}

/// Prepare one pinned revision; `out_batch` receives an owned batch handle.
/// A refusal (cap, coverage or memory) leaves earlier batches readable.
pub export fn slopifc_wasm_edit_live_prepare(handle: u32, pin_id: u32, owner: u64, flags: u32, ids: ?[*]align(1) const u64, count: u32, options_ptr: ?*align(1) const LiveOptionsV1, out_ptr: ?*align(1) u32) i32 {
    return preparePinned(handle, pin_id, owner, flags, ids, count, options_ptr, out_ptr);
}

/// Prepare the exact revision pinned by a read-view handle. View acquisition
/// requires an unsealed model. Version 2 options append an engineering origin.
pub export fn slopifc_wasm_edit_live_prepare_view(handle: u32, view_id: u32, flags: u32, ids: ?[*]align(1) const u64, count: u32, options_ptr: ?*align(1) const LiveOptionsV1, out_ptr: ?*align(1) u32) i32 {
    return preparePinned(handle, view_id, null, flags, ids, count, options_ptr, out_ptr);
}

const OriginOptions = extern struct { options: LiveOptionsV1, origin: [3]f64 };
const prepare_flag_coordinate_to_origin: u32 = 0x40;

comptime {
    std.debug.assert(@sizeOf(OriginOptions) == 40);
    std.debug.assert(@offsetOf(OriginOptions, "origin") == 16);
}

fn preparePinned(handle: u32, id: u32, live_owner: ?u64, flags: u32, ids: ?[*]align(1) const u64, count: u32, options_ptr: ?*align(1) const LiveOptionsV1, out_ptr: ?*align(1) u32) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const out_batch = out_ptr orelse return mem.fail(.invalid_argument, "invalid batch output", .{});
    if (mem.validateOutput(u32, out_batch, "invalid batch output")) |s| return s;
    out_batch.* = 0;
    const options = options_ptr orelse return mem.fail(.invalid_argument, "invalid live options pointer", .{});
    if (@intFromPtr(options) % @alignOf(LiveOptionsV1) != 0 or !mem.validSlice(LiveOptionsV1, @as([*]align(1) const LiveOptionsV1, @ptrCast(options)), 1)) return mem.fail(.invalid_argument, "invalid live options pointer", .{});
    const o = options.*;
    if (o.version < 1 or o.version > 4 or o.scope > scope_selected) return mem.fail(.invalid_argument, "invalid live options", .{});
    var frame: scoped.RenderFrame = .{};
    // Versions 3 and 4 append a selector after the origin slots. Only 4 fixes the origin.
    const selector: representation.Selector = if (o.version >= 3)
        representation.appended(OriginOptions, options) catch |err| return failure(err)
    else
        .{};
    if (o.version == 2 or o.version == 4) {
        if ((flags & prepare_flag_coordinate_to_origin) == 0) return failure(error.InvalidOptions);
        const extended: *align(1) const OriginOptions = @ptrCast(options);
        if (!mem.validSlice(OriginOptions, extended, 1)) return failure(error.InvalidOptions);
        for (extended.origin) |coordinate| if (!std.math.isFinite(coordinate)) return failure(error.InvalidOptions);
        frame = .{ .fixed = true, .origin = extended.origin };
    }
    var view_snapshot: ?*pin.Snapshot = null;
    if (live_owner == null) {
        if (model.state == .sealed) return mem.fail(.invalid_state, "model is sealed", .{});
        const edit_state = model.edit_abi orelse return mem.fail(.invalid_handle, "view: UnknownView", .{});
        const index = edit_state.views.find(id) orelse return mem.fail(.invalid_handle, "view: UnknownView", .{});
        view_snapshot = edit_state.views.handles.items[index].snapshot;
    }
    const state = stateOf(model) catch |err| return failure(err);
    const snapshot = if (live_owner) |owner| switch (ownedPin(state, id, owner)) {
        .status => |s| return s,
        .snapshot => |p| p,
    } else view_snapshot.?;
    begin(state, snapshot, o.scope);
    const selected = selection(ids, count) catch |err| return failure(err);
    if ((o.scope == scope_selected) != (selected != null)) return mem.fail(.invalid_argument, "selected scope requires IDs, full scope none", .{});
    var stats: scoped.Stats = .{};
    const status = prepareInto(model, state, snapshot, flags, selected, selector, o, if (frame.fixed) &frame else null, &stats, out_batch);
    record(state, stats, status);
    return status;
}

fn prepareInto(model: *Model, state: *LiveState, snapshot: *pin.Snapshot, request_flags: u32, selected: ?[]const u64, selector: representation.Selector, o: LiveOptionsV1, frame: ?*scoped.RenderFrame, stats: *scoped.Stats, out_batch: *align(1) u32) i32 {
    // Private opt-in for the session clash uploader. Keep ordinary live batches unchanged.
    const clash = request_flags & (1 << 31) != 0;
    const flags = request_flags & 0x7fffffff;
    live.validateFlags(flags) catch |err| return failure(err);
    reserveBatch() catch |err| return failure(err);
    if (!selector.isDefault()) {
        const batch = prepareRepresentation(model, state, snapshot, flags, selected, selector, frame, limitOf(o.limit_bytes), stats, clash) catch |err| return failureIn(snapshot, err);
        state.stats.retained_bytes = batch.output.active_bytes;
        state.stats.instance_count = batch.result.render.instance_count;
        out_batch.* = registerBatch(batch);
        return ok;
    }
    var borrow = pin.Borrow.begin(snapshot) catch |err| return failure(err);
    defer borrow.end();
    var delta: roles.Delta = .{};
    defer delta.deinit(owner_allocator);
    var view: ?roles.View = null;
    if (selected != null) {
        const base = ensureIndex(model, state) catch |err| return failure(err);
        delta = roles.Delta.build(owner_allocator, &borrow, base) catch |err| return failure(err);
        view = .{ .base = base, .delta = &delta, .borrow = &borrow };
        state.stats.delta_bytes = delta.bytes();
    }
    const batch = live.prepare(abi_allocator, &borrow, .{
        .clash_translations = clash,
        .flags = flags,
        .scope = if (selected) |s| .{ .selected = s } else .full,
        .index = view,
        .frame = frame,
        .quality = curveQuality(model, state),
        .limit_bytes = limitOf(o.limit_bytes),
    }, stats) catch |err| return failure(err);
    state.stats.retained_bytes = batch.output.active_bytes;
    state.stats.instance_count = batch.result.render.instance_count;
    out_batch.* = registerBatch(batch);
    return ok;
}

/// Reuse the live iterator's pinned projection, cache admission, selection and
/// capped allocator. Build once without a batch boundary, even for zero matches.
fn prepareRepresentation(model: *Model, state: *LiveState, snapshot: *pin.Snapshot, flags: u32, ids: ?[]const u64, selector: representation.Selector, frame: ?*scoped.RenderFrame, limit: usize, stats: *scoped.Stats, clash: bool) !*batches.Batch {
    const context = try live.Batches.create(abi_allocator, snapshot, .{
        .flags = flags,
        .ids = ids,
        .index = if (ids != null) try ensureIndex(model, state) else null,
        .index_allocator = owner_allocator,
        .batch = .{ .representation = selector, .context_limit_bytes = std.math.maxInt(usize), .cache_limit_bytes = @import("../geom/mesh_cache.zig").defaultBudgetBytes },
        .quality = curveQuality(model, state),
        .limit_bytes = limit,
    }, stats);
    defer context.destroy();
    defer stats.peak_bytes = context.requested().peak;
    const it = context.iterator;
    const batch = batches.createStandalone(it.backing, limit) catch |err| return if (context.budget.refused) error.ResourceLimit else err;
    errdefer batches.discardStandalone(batch);
    const previous = context.projection.bind();
    defer context.projection.unbind(previous);
    batch.result = models.render_impl.buildWithContext(batch.output.allocator(), it.file, scoped.Lookup{ .borrow = &context.borrow }, flags, null, &it.report, .{
        .preparation = &it.preparation,
        .product_scratch = &it.scratch,
        .scratch_backing_limit = &it.scratch_limit.last_failure_was_limit,
        .colors = &it.colors,
        .selection = if (ids != null) &it.selected else null,
        .selector = it.options.representation,
        .execution = .{ .clash_translations = clash },
        .frame = frame,
    }, null) catch |err| return if (err == error.OutOfMemory and (context.budget.refused or batch.output.last_failure_was_limit)) error.ResourceLimit else err;
    context.projection.finish() catch |err| return if (context.budget.refused) error.ResourceLimit else err;
    stats.* = context.projection.stats;
    const cache = &it.preparation.map_meshes;
    stats.admission.enabled = !cache.disabled.load(.acquire) and !cache.bailed_out;
    stats.admission.bailed_out = cache.bailed_out;
    stats.admission.hits = cache.hits;
    stats.admission.misses = cache.misses;
    stats.admission.evictions = cache.evictions;
    batches.sealStandalone(batch);
    return batch;
}

pub fn limitOf(bytes: u64) usize {
    return if (bytes == 0) std.math.maxInt(usize) else std.math.cast(usize, bytes) orelse std.math.maxInt(usize);
}

/// Begin batch iteration over one pinned revision; one live iterator at a time.
pub export fn slopifc_wasm_edit_live_begin_batches(handle: u32, pin_id: u32, owner: u64, flags: u32, ids: ?[*]align(1) const u64, count: u32, options_ptr: ?*align(1) const LiveBatchOptionsV1) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const options = options_ptr orelse return mem.fail(.invalid_argument, "invalid live batch options pointer", .{});
    if (@intFromPtr(options) % @alignOf(LiveBatchOptionsV1) != 0 or !mem.validSlice(LiveBatchOptionsV1, @as([*]align(1) const LiveBatchOptionsV1, @ptrCast(options)), 1)) return mem.fail(.invalid_argument, "invalid live batch options pointer", .{});
    const o = options.*;
    const selector: representation.Selector = switch (o.version) {
        1 => .{},
        2 => representation.appended(LiveBatchOptionsV1, options) catch |err| return failure(err),
        else => return failure(error.InvalidOptions),
    };
    if (o.scope > scope_selected or o.mode > 1) return mem.fail(.invalid_argument, "invalid live batch options", .{});
    const state = stateOf(model) catch |err| return failure(err);
    if (state.iterator != null or state.stream != null) return failure(error.IteratorActive);
    const snapshot = switch (ownedPin(state, pin_id, owner)) {
        .status => |s| return s,
        .snapshot => |p| p,
    };
    begin(state, snapshot, o.scope);
    const selected = selection(ids, count) catch |err| return failure(err);
    if ((o.scope == scope_selected) != (selected != null)) return mem.fail(.invalid_argument, "selected scope requires IDs, full scope none", .{});
    var stats: scoped.Stats = .{};
    const base: ?*const roles.Base = if (selected != null) ensureIndex(model, state) catch |err| return failure(err) else null;
    state.iterator = live.Batches.create(abi_allocator, snapshot, .{
        .flags = flags,
        .ids = selected,
        .index = base,
        .index_allocator = owner_allocator,
        .batch = .{
            .representation = selector,
            .target_bytes = o.target_bytes,
            .output_limit_bytes = o.output_limit_bytes,
            .scratch_limit_bytes = o.scratch_limit_bytes,
            .context_limit_bytes = o.context_limit_bytes,
            .cache_limit_bytes = o.cache_limit_bytes,
            .mode = if (o.mode == 0) .best_effort else .strict,
        },
        .quality = curveQuality(model, state),
        .limit_bytes = limitOf(o.limit_bytes),
    }, &stats) catch |err| {
        const status = failureIn(snapshot, err);
        record(state, stats, status);
        return status;
    };
    record(state, stats, ok);
    state.iterator_stats = state.stats;
    return ok;
}

/// The next owned batch handle, or 0 when the iteration is exhausted. Updates
/// the iterator's own record and the model's last-operation record.
pub export fn slopifc_wasm_edit_live_next_batch(handle: u32, out: *align(1) u32) i32 {
    if (mem.validateOutput(u32, out, "invalid batch output")) |s| return s;
    out.* = 0;
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    const iterator = state.iterator orelse return failure(error.IteratorClosed);
    const own = &state.iterator_stats;
    reserveBatch() catch |err| return failure(err);
    own.pages_before = mem.noteWasmPages();
    own.instance_count = 0;
    own.retained_bytes = 0;
    const batch = iterator.next() catch |err| {
        const status = failure(err);
        recordInto(own, state, iterator.stats, status);
        state.stats = own.*;
        return status;
    };
    recordInto(own, state, iterator.stats, ok);
    if (batch) |value| {
        own.instance_count = value.result.render.instance_count;
        own.retained_bytes = value.retainedBytes();
        out.* = registerBatch(value);
    }
    state.stats = own.*;
    return ok;
}

pub export fn slopifc_wasm_edit_live_close_batches(handle: u32) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const edit_state = model.edit_abi orelse return ok;
    const state = liveOf(edit_state) orelse return ok;
    if (state.iterator) |iterator| iterator.destroy();
    state.iterator = null;
    return ok;
}

/// The active iterator's own statistics (`LiveStatsV1`).
pub export fn slopifc_wasm_edit_live_batch_stats(handle: u32, out: *align(1) LiveStatsV1) i32 {
    if (mem.validateOutput(LiveStatsV1, out, "invalid live stats output")) |s| return s;
    out.* = .{};
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    if (state.iterator == null) return failure(error.IteratorClosed);
    out.* = state.iterator_stats;
    return ok;
}

/// Nine u32 counters in `geometry_batches.Memory` field order.
pub export fn slopifc_wasm_edit_live_batch_memory(handle: u32, out: *align(1) [9]u32) i32 {
    if (mem.validateOutput([9]u32, out, "invalid memory output")) |s| return s;
    out.* = @splat(0);
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    const iterator = state.iterator orelse return failure(error.IteratorClosed);
    const memory = iterator.memory();
    var result: [9]u32 = undefined;
    inline for (@typeInfo(batches.Memory).@"struct".field_names, 0..) |field, i| {
        result[i] = mem.saturatingU32(@field(memory, field));
    }
    out.* = result;
    return ok;
}

/// Statistics of the last live operation, including its admission record.
pub export fn slopifc_wasm_edit_live_stats(handle: u32, out: *align(1) LiveStatsV1) i32 {
    if (mem.validateOutput(LiveStatsV1, out, "invalid live stats output")) |s| return s;
    out.* = .{};
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    out.* = state.stats;
    return ok;
}

/// The cache admission a preparation of this pin would use, without preparing.
/// A scene compares it with its own record and routes a change to a full refresh.
pub export fn slopifc_wasm_edit_live_admission(handle: u32, pin_id: u32, owner: u64, out: *align(1) LiveStatsV1) i32 {
    if (mem.validateOutput(LiveStatsV1, out, "invalid live stats output")) |s| return s;
    out.* = .{};
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    const snapshot = switch (ownedPin(state, pin_id, owner)) {
        .status => |s| return s,
        .snapshot => |p| p,
    };
    var borrow = pin.Borrow.begin(snapshot) catch |err| return failure(err);
    defer borrow.end();
    const admission = scoped.admissionOf(&borrow);
    out.* = .{
        .revision = snapshot.stamp.revision,
        .storage = snapshot.stamp.storage,
        .normal_mode = @backingInt(admission.normal_mode),
        .preflight_enabled = @intFromBool(admission.preflight_enabled),
        .mapped_items = admission.mapped_items,
        .representation_maps = admission.representation_maps,
    };
    return ok;
}

pub fn curveQuality(model: *const Model, state: *const LiveState) ?curve_quality.Options {
    return if (state.curve_quality_set) state.curve_quality_options else model.curve_quality_options;
}

/// Configure curve sampling for subsequent live-geometry and refresh calls.
/// mode 0 = legacy (null), mode 1 = adaptive options, mode 2 = inherit model's
/// `prepare()` curve quality. Allowed while open, sealed or editing; never
/// mutates `model.curve_quality_options`.
pub export fn slopifc_wasm_edit_live_curve_quality(
    handle: u32,
    mode: u32,
    chord_error_metres: f64,
    max_angle_radians: f64,
    max_segments: u32,
) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const next_set: bool, const next_options: ?curve_quality.Options = switch (mode) {
        0 => .{ true, null },
        1 => blk: {
            const options: curve_quality.Options = .{
                .chord_error_metres = chord_error_metres,
                .max_angle_radians = max_angle_radians,
                .max_segments = max_segments,
            };
            options.validate() catch return mem.fail(.invalid_argument, "invalid curve sampling error, angle or segment cap", .{});
            break :blk .{ true, options };
        },
        2 => .{ false, null },
        else => return mem.fail(.invalid_argument, "invalid curve sampling error, angle or segment cap", .{}),
    };
    const state = stateOf(model) catch |err| return failure(err);
    state.curve_quality_set = next_set;
    state.curve_quality_options = next_options;
    return ok;
}

/// Release every live pin, the live iterator and the role index.
pub export fn slopifc_wasm_edit_live_reset(handle: u32) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    if (model.edit_abi) |edit_state| releaseState(edit_state);
    return ok;
}

export fn slopifc_wasm_edit_live_version() u32 {
    return live_abi_version;
}

// ---------------------------------------------------------------------------
// Edited full geometry as a stream of product windows (M6 geometry stream,
// docs/plans/ifc-write-edit-m6/geometry-stream.md). One stream per model,
// apart from the batch iterator. Each `next` prepares at most one window, so
// a host that pulls one window at a time can cancel or dispose between
// windows; a window that yields no instance returns state `pending`.

pub const LiveStreamOptionsV1 = extern struct {
    version: u32 = 1,
    target_bytes: u32 = 8 * 1024 * 1024,
    output_limit_bytes: u32 = 64 * 1024 * 1024,
    scratch_limit_bytes: u32 = 96 * 1024 * 1024,
    context_limit_bytes: u32 = 160 * 1024 * 1024,
    cache_limit_bytes: u32 = 64 * 1024 * 1024,
    /// 0 best effort, 1 strict.
    mode: u32 = 0,
    /// Window cut: record bytes of a window's closure.
    window_bytes: u32 = 2 * 1024 * 1024,
    /// Cap on every byte the stream holds requested at once, unreleased
    /// batches included; 0 is unbounded within the instance.
    limit_bytes: u64 = 0,
    /// 1: render in the fixed frame `reference`/`origin` (a displayed
    /// scene's); 0: the first batch captures one. A refresh stream always
    /// uses its scene's frame and ignores these.
    has_frame: u32 = 0,
    reserved: u32 = 0,
    reference: [3]f64 = .{ 0, 0, 0 },
    origin: [3]f64 = .{ 0, 0, 0 },
};

pub const stream_done: u32 = 0;
pub const stream_batch: u32 = 1;
pub const stream_pending: u32 = 2;

/// A stream's summary: mode, windows, frame, exclusions and cache run.
pub const LiveStreamInfoV1 = extern struct {
    version: u32 = 1,
    size: u32 = @sizeOf(LiveStreamInfoV1),
    /// 0 base, 1 window, 2 walk.
    mode: u32 = 0,
    /// 0 hook, 1 window.
    topology: u32 = 0,
    /// 1 once every window is prepared.
    finished: u32 = 0,
    /// 1 once the frame is fixed (given, or captured by the first batch).
    has_frame: u32 = 0,
    faces_are_leaves: u32 = 0,
    pre_enabled: u32 = 0,
    preflight_enabled: u32 = 0,
    cache_enabled: u32 = 0,
    cache_bailed_out: u32 = 0,
    reserved: u32 = 0,
    revision: u64 = 0,
    storage: u64 = 0,
    products: u64 = 0,
    windows: u64 = 0,
    batches: u64 = 0,
    rendered_products: u64 = 0,
    /// Products excluded for a resource limit: such a stream does not publish.
    resource_exclusions: u64 = 0,
    closure_rows: u64 = 0,
    projected_rows: u64 = 0,
    /// Requested bytes: the stream's peak (all it held at once), its shared
    /// ID table, full window, role delta and largest window projection.
    peak_bytes: u64 = 0,
    table_bytes: u64 = 0,
    full_window_bytes: u64 = 0,
    delta_bytes: u64 = 0,
    max_window_bytes: u64 = 0,
    cache_hits: u64 = 0,
    cache_misses: u64 = 0,
    cache_evictions: u64 = 0,
    reference: [3]f64 = .{ 0, 0, 0 },
    origin: [3]f64 = .{ 0, 0, 0 },
};

comptime {
    // Layouts read by packages/wasm/src/abi/raw-api.ts.
    std.debug.assert(@sizeOf(LiveStreamOptionsV1) == 96);
    std.debug.assert(@offsetOf(LiveStreamOptionsV1, "limit_bytes") == 32);
    std.debug.assert(@offsetOf(LiveStreamOptionsV1, "reference") == 48);
    std.debug.assert(@sizeOf(LiveStreamInfoV1) == 232);
    std.debug.assert(@offsetOf(LiveStreamInfoV1, "revision") == 48);
    std.debug.assert(@offsetOf(LiveStreamInfoV1, "peak_bytes") == 120);
    std.debug.assert(@offsetOf(LiveStreamInfoV1, "reference") == 184);
    std.debug.assert(@backingInt(live.StreamMode.walk) == 2);
}

pub fn readStreamOptions(ptr: ?*align(1) const LiveStreamOptionsV1) ?LiveStreamOptionsV1 {
    const options = ptr orelse return null;
    if (@intFromPtr(options) % @alignOf(LiveStreamOptionsV1) != 0 or !mem.validSlice(LiveStreamOptionsV1, @as([*]align(1) const LiveStreamOptionsV1, @ptrCast(options)), 1)) return null;
    const o = options.*;
    if (o.version != 1 or o.mode > 1 or o.has_frame > 1 or o.window_bytes == 0) return null;
    for (o.reference ++ o.origin) |value| if (!std.math.isFinite(value)) return null;
    return o;
}

pub fn streamBatchOptions(o: LiveStreamOptionsV1) batches.Options {
    return .{
        .target_bytes = o.target_bytes,
        .output_limit_bytes = o.output_limit_bytes,
        .scratch_limit_bytes = o.scratch_limit_bytes,
        .context_limit_bytes = o.context_limit_bytes,
        .cache_limit_bytes = o.cache_limit_bytes,
        .mode = if (o.mode == 0) .best_effort else .strict,
    };
}

/// The stream's statistics as the model's last-operation record.
pub fn recordStream(out: *LiveStatsV1, state: *const LiveState, stats: live.StreamStats, status: i32) void {
    out.status = status;
    out.topology = @backingInt(stats.topology);
    out.peak_bytes = stats.peak_bytes;
    out.projection_bytes = stats.max_window_bytes;
    out.delta_bytes = stats.delta_bytes;
    out.normal_mode = @backingInt(stats.admission.normal_mode);
    out.preflight_enabled = @intFromBool(stats.admission.preflight_enabled);
    out.cache_enabled = @intFromBool(stats.admission.enabled);
    out.cache_bailed_out = @intFromBool(stats.admission.bailed_out);
    out.closure_rows = stats.closure_rows;
    out.projected_rows = stats.projected_rows;
    out.patched_rows = stats.patched_rows;
    out.window_bytes = stats.full_window_bytes;
    out.unresolved_references = stats.unresolved_references;
    out.mapped_items = stats.admission.mapped_items;
    out.representation_maps = stats.admission.representation_maps;
    out.cache_hits = stats.admission.hits;
    out.cache_misses = stats.admission.misses;
    out.cache_evictions = stats.admission.evictions;
    out.index_bytes = if (state.base) |*base| base.bytes() else 0;
    out.pages_after = mem.noteWasmPages();
    out.live_pins = state.registry.stats.live_snapshots;
    out.pin_bytes = state.registry.stats.metadata_bytes;
}

pub fn streamInfo(windows: *const live.Windows) LiveStreamInfoV1 {
    const s = windows.stats;
    return .{
        .mode = @backingInt(s.mode),
        .topology = @backingInt(s.topology),
        .finished = @intFromBool(windows.finished()),
        .has_frame = @intFromBool(windows.frame.fixed),
        .faces_are_leaves = @intFromBool(s.facts.faces_are_leaves),
        .pre_enabled = @intFromBool(s.pre_enabled),
        .preflight_enabled = @intFromBool(s.admission.preflight_enabled),
        .cache_enabled = @intFromBool(s.admission.enabled),
        .cache_bailed_out = @intFromBool(s.admission.bailed_out),
        .revision = windows.snapshot.stamp.revision,
        .storage = windows.snapshot.stamp.storage,
        .products = s.products,
        .windows = s.windows,
        .batches = s.batches,
        .rendered_products = s.rendered_products,
        .resource_exclusions = windows.resourceExclusions(),
        .closure_rows = s.closure_rows,
        .projected_rows = s.projected_rows,
        .peak_bytes = s.peak_bytes,
        .table_bytes = s.table_bytes,
        .full_window_bytes = s.full_window_bytes,
        .delta_bytes = s.delta_bytes,
        .max_window_bytes = s.max_window_bytes,
        .cache_hits = s.admission.hits,
        .cache_misses = s.admission.misses,
        .cache_evictions = s.admission.evictions,
        .reference = windows.frame.reference,
        .origin = windows.frame.origin,
    };
}

/// One pull of `windows`: an owned batch handle in `out_batch` (state 1),
/// a window without instances (2), or the end (0). Records the stream into
/// the model's last-operation statistics.
pub fn pullStream(state: *LiveState, windows: *live.Windows, out_batch: *align(1) u32, out_state: *align(1) u32) i32 {
    reserveBatch() catch |err| return failure(err);
    state.stats = .{ .scope = scope_full, .revision = windows.snapshot.stamp.revision, .storage = windows.snapshot.stamp.storage, .pages_before = mem.noteWasmPages() };
    const step = windows.next() catch |err| {
        const status = failure(err);
        recordStream(&state.stats, state, windows.stats, status);
        return status;
    };
    recordStream(&state.stats, state, windows.stats, ok);
    switch (step) {
        .batch => |batch| {
            state.stats.instance_count = batch.result.render.instance_count;
            state.stats.retained_bytes = batch.retainedBytes();
            out_batch.* = registerBatch(batch);
            out_state.* = stream_batch;
        },
        .pending => out_state.* = stream_pending,
        .done => out_state.* = stream_done,
    }
    return ok;
}

/// Begin a stream of the pinned revision's full scene. One stream at a time,
/// and not while the batch iterator is active.
pub export fn slopifc_wasm_edit_live_begin_stream(handle: u32, pin_id: u32, owner: u64, flags: u32, options_ptr: ?*align(1) const LiveStreamOptionsV1) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const o = readStreamOptions(options_ptr) orelse return mem.fail(.invalid_argument, "invalid live stream options", .{});
    live.validateFlags(flags) catch |err| return failure(err);
    const state = stateOf(model) catch |err| return failure(err);
    if (state.stream != null or state.iterator != null) return failure(error.IteratorActive);
    const snapshot = switch (ownedPin(state, pin_id, owner)) {
        .status => |s| return s,
        .snapshot => |p| p,
    };
    begin(state, snapshot, scope_full);
    const base = ensureIndex(model, state) catch |err| return failure(err);
    var stats: live.StreamStats = .{};
    state.stream = live.Windows.create(abi_allocator, snapshot, .{
        .flags = flags,
        .index = base,
        .batch = streamBatchOptions(o),
        .window_bytes = o.window_bytes,
        .quality = curveQuality(model, state),
        .frame = if (o.has_frame == 1) .{ .fixed = true, .reference = o.reference, .origin = o.origin } else null,
        .limit_bytes = limitOf(o.limit_bytes),
    }, &stats) catch |err| {
        const status = failureIn(snapshot, err);
        recordStream(&state.stats, state, stats, status);
        return status;
    };
    recordStream(&state.stats, state, stats, ok);
    return ok;
}

/// Pull the stream once; see `pullStream`. Failure is terminal: close it.
pub export fn slopifc_wasm_edit_live_stream_next(handle: u32, out_batch: *align(1) u32, out_state: *align(1) u32) i32 {
    if (mem.validateOutput(u32, out_batch, "invalid batch output")) |s| return s;
    if (mem.validateOutput(u32, out_state, "invalid stream state output")) |s| return s;
    out_batch.* = 0;
    out_state.* = stream_done;
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    const windows = state.stream orelse return failure(error.IteratorClosed);
    return pullStream(state, windows, out_batch, out_state);
}

/// The active stream's summary (`LiveStreamInfoV1`).
pub export fn slopifc_wasm_edit_live_stream_info(handle: u32, out: *align(1) LiveStreamInfoV1) i32 {
    if (mem.validateOutput(LiveStreamInfoV1, out, "invalid live stream info output")) |s| return s;
    out.* = .{};
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const state = stateOf(model) catch |err| return failure(err);
    const windows = state.stream orelse return failure(error.IteratorClosed);
    out.* = streamInfo(windows);
    return ok;
}

/// Close the stream, mid-way or drained; returned batches stay valid.
pub export fn slopifc_wasm_edit_live_close_stream(handle: u32) i32 {
    const model = switch (requireLive(handle)) {
        .status => |s| return s,
        .model => |m| m,
    };
    const edit_state = model.edit_abi orelse return ok;
    const state = liveOf(edit_state) orelse return ok;
    if (state.stream) |windows| windows.destroy();
    state.stream = null;
    return ok;
}

// ---------------------------------------------------------------------------
// Live batch registry
//
// Live batches have their own handles, descriptor, chunk and close exports.
// Sharing the immutable batch registry (`batch_exports.zig`) perturbed the
// optimised code of unrelated read exports in the static fuel driver, so the
// live path keeps no reference to it. Handles are instance-wide and never
// reused; the layouts equal `slopifc_wasm_batch_descriptor`/`_chunk`.

const LiveBatch = struct { id: u32, batch: *batches.Batch };
var live_batches: std.ArrayList(LiveBatch) = .empty;
var next_live_batch: u32 = 1;

pub fn reserveBatch() !void {
    if (next_live_batch == std.math.maxInt(u32)) return error.ResourceLimit;
    try live_batches.ensureUnusedCapacity(abi_allocator, 1);
}

pub fn registerBatch(batch: *batches.Batch) u32 {
    const id = next_live_batch;
    next_live_batch += 1;
    live_batches.appendAssumeCapacity(.{ .id = id, .batch = batch });
    return id;
}

fn findBatch(id: u32) ?*batches.Batch {
    for (live_batches.items) |entry| if (entry.id == id) return entry.batch;
    return null;
}

/// Private bridge for the separately compiled clash object and session uploader.
/// Batch zero borrows the sealed render, otherwise the span lives until batch close.
pub export fn slopifc_wasm_edit_clash_translations(handle: u32, id: u32, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid clash translations output")) |s| return s;
    const storage = if (id == 0) sealed: {
        const model = switch (models.requireBaseModel(handle, &.{.sealed})) {
            .status => |s| return s,
            .model => |m| m,
        };
        break :sealed &model.render_storage;
    } else &(findBatch(id) orelse return mem.fail(.invalid_handle, "invalid live batch handle", .{})).result.render_storage;
    out.* = types.Span.ofSlice(f64, storage.clash_translations);
    return ok;
}

/// Release an owned live batch; it outlives its pin, iterator and model.
pub export fn slopifc_wasm_edit_live_close_batch(id: u32) i32 {
    for (live_batches.items, 0..) |entry, i| if (entry.id == id) {
        entry.batch.destroy();
        _ = live_batches.swapRemove(i);
        if (live_batches.items.len == 0) {
            live_batches.deinit(abi_allocator);
            live_batches = .empty;
        }
        return ok;
    };
    return ok;
}

/// The batch's render descriptor in the WASM layout, chunk tables by count.
pub export fn slopifc_wasm_edit_live_batch_descriptor(id: u32, out: *align(1) RenderDescriptor) i32 {
    if (mem.validateOutput(RenderDescriptor, out, "invalid batch descriptor output")) |s| return s;
    out.* = .{};
    const batch = findBatch(id) orelse return mem.fail(.invalid_handle, "invalid live batch handle", .{});
    const source = batch.result.render;
    var result: RenderDescriptor = .{};
    inline for (@typeInfo(RenderDescriptor).@"struct".field_names) |name| {
        if (comptime !std.mem.eql(u8, name, "abi_version") and !std.mem.eql(u8, name, "descriptor_size") and !std.mem.eql(u8, name, "vertex_data") and !std.mem.eql(u8, name, "indices") and !std.mem.eql(u8, name, "vertex_chunks") and !std.mem.eql(u8, name, "index_chunks")) {
            if (comptime @TypeOf(@field(result, name)) == types.Span) {
                const span = @field(source, name);
                @field(result, name) = .{ .ptr = if (span.ptr) |p| mem.offsetOf(p) else 0, .len = std.math.cast(u32, span.len) orelse return mem.fail(.range, "batch span too large", .{}) };
            } else @field(result, name) = @field(source, name);
        }
    }
    result.feature_flags |= types.render_feature_chunk_counts;
    result.vertex_chunks.len = std.math.cast(u32, source.vertex_chunks.len) orelse return mem.fail(.range, "too many vertex chunks", .{});
    result.index_chunks.len = std.math.cast(u32, source.index_chunks.len) orelse return mem.fail(.range, "too many index chunks", .{});
    out.* = result;
    return ok;
}

/// kind 0 selects vertex floats, kind 1 index u32 values.
pub export fn slopifc_wasm_edit_live_batch_chunk(id: u32, kind: u32, index: u32, out: *align(1) types.Span) i32 {
    if (mem.validateOutput(types.Span, out, "invalid batch chunk output")) |s| return s;
    out.* = .{};
    const batch = findBatch(id) orelse return mem.fail(.invalid_handle, "invalid live batch handle", .{});
    const storage = &batch.result.render_storage;
    const spans = switch (kind) {
        0 => storage.vertex_chunks.spans,
        1 => storage.index_chunks.spans,
        else => return mem.fail(.invalid_argument, "invalid chunk kind", .{}),
    };
    if (index >= spans.len) return mem.fail(.range, "invalid chunk index", .{});
    const span = spans[index];
    out.* = .{ .ptr = if (span.ptr) |p| mem.offsetOf(p) else 0, .len = std.math.cast(u32, span.len) orelse return mem.fail(.range, "chunk too large", .{}) };
    return ok;
}
