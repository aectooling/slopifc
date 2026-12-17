//! M6 A1a worker transport: M4-A revision pins as view handles and paged
//! pinned reads through the shared `edit/read_view.zig` encoder.
//!
//! The worker thread is the owner lock. Each export runs to completion, so a
//! pin snapshots the committed state between queued requests, and a staged
//! transaction stays invisible. A handle is a u32 that is never reused within
//! the instance. Pages are borrowed until the next read or close; the host
//! copies or transfers them.
//!
//! Owner identity. Cursors and expected stamps bind the owner identity, so
//! it must differ between models in different instances, not only within
//! one. A freestanding module has no entropy source, so every acquisition
//! carries a nonzero host nonce (the SDK draws 64 random bits per call); a
//! model adopts the nonce of its first acquisition, mixed with an
//! instance-local counter so models of one instance differ even when a host
//! repeats a nonce. A host must not reuse a nonce across instances: the
//! counters of two instances start alike, so their first models would get
//! the same identity again and accept each other's cursors and stamps. The
//! identity is a uniqueness tag, not a secret.
//!
//! Memory. The page buffer and the index scratch come from the edit memory
//! allocator, so they count against edit memory like the pins themselves.
const std = @import("std");
const models = @import("model.zig");
const Model = models.Model;
const mem = @import("memory.zig");
const types = @import("types.zig");
const pin = @import("../edit/pin.zig");
const points = @import("../edit/points.zig");
const view = @import("../edit/read_view.zig");
const edit_memory = @import("../edit/memory.zig");
const state_module = @import("view_state.zig");
const ok = types.ok;
const allocator = mem.abi_allocator;
const snapshot_allocator = state_module.edit_allocator;

var next_view_id: u32 = 1;
var next_identity: u64 = 1;

/// Mix the host nonce with the instance counter; never zero. Live geometry
/// pins (`live_exports.zig`) draw their owner identities here too.
pub fn identityFrom(nonce: u64) u64 {
    const counter = next_identity;
    next_identity += 1;
    // splitmix64 finalizer, kept local so the read path's hash functions
    // gain no caller (and no inlining change) from this edit-only export.
    var mixed = nonce +% counter *% 0x9e3779b97f4a7c15;
    mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
    mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
    mixed ^= mixed >> 31;
    return if (mixed == 0) 1 else mixed;
}

pub const Stats = extern struct {
    live_views: u32,
    live_snapshots: u32,
    max_snapshots: u32,
    reserved: u32 = 0,
    metadata_bytes: u64,
    built: u64,
    shared: u64,
    refused_capacity: u64,
    refused_bytes: u64,
    retained_body_bytes: u64,
};

comptime {
    std.debug.assert(@sizeOf(Stats) == 64);
}

pub fn failure(err: anyerror) i32 {
    if (err == error.OutOfMemory) {
        if (edit_memory.last_request == 0) return mem.fail(.out_of_memory, "view: OutOfMemory", .{});
        return mem.fail(.out_of_memory, "view: OutOfMemory; requested bytes: {d}", .{edit_memory.last_request});
    }
    const status: types.Status = switch (err) {
        error.InvalidArgument, error.InvalidCursor, error.UnknownType, error.MissingEntropy => .invalid_argument,
        error.UnknownEntity, error.ValueTooLarge => .range,
        error.ResourceLimit, error.PinCapacity => .out_of_memory,
        else => .invalid_state,
    };
    return mem.fail(status, "view: {s}", .{@errorName(err)});
}

pub fn ensureViews(model: *Model, nonce: u64) !*state_module.Views {
    if (nonce == 0) return error.MissingEntropy;
    if (model.edit_abi == null) {
        const state = try allocator.create(@import("edit_state.zig").EditState);
        state.* = .{};
        model.edit_abi = state;
    }
    const views = &model.edit_abi.?.views;
    if (views.identity == 0) {
        views.identity = identityFrom(nonce);
        // A save can be acknowledged before the first host nonce. No handle
        // or explicit point can have seen the saved snapshot yet.
        if (views.points.saved_stamp) |*stamp| stamp.owner = views.identity;
        if (views.points.saved) |snapshot| snapshot.stamp.owner = views.identity;
    }
    return views;
}

pub fn host(model: *Model, views: *state_module.Views) pin.Host {
    return .{
        .registry = &views.registry,
        .overlay = model.overlay,
        .base = model.editBase(),
        .id_order = model.id_order,
        .allocator = snapshot_allocator,
        .headroom = edit_memory.availableBytes(),
        .identity = views.identity,
        .base_storage = model.base_storage_generation,
    };
}

pub fn captureSaved(model: *Model, generation: u64) void {
    const views = &model.edit_abi.?.views;
    const table = &views.points;
    if (table.startAcknowledgement(host(model, views).stamp(), generation))
        table.captureSaved(host(model, views));
}

fn register(views: *state_module.Views, snapshot: *pin.Snapshot) !u32 {
    errdefer releaseSnapshot(views, snapshot);
    if (views.handles.items.len >= state_module.max_views) return error.PinCapacity;
    if (next_view_id == std.math.maxInt(u32)) return error.ResourceLimit;
    try views.handles.append(allocator, .{ .id = next_view_id, .snapshot = snapshot });
    next_view_id += 1;
    return next_view_id - 1;
}

/// Drop one reference. The head cache is kept only while another handle
/// shares it, so a publication or clear can reclaim unpinned bodies without
/// a hook in every mutation export.
pub fn releaseSnapshot(views: *state_module.Views, snapshot: *pin.Snapshot) void {
    snapshot.releaseLocked();
    views.registry.invalidateUnshared();
}

pub const acquire_expected: u32 = 1 << 0;
/// M6 A1b: pin the opened revision (`pin.acquireOpened`) instead.
pub const acquire_opened: u32 = 1 << 1;
const acquire_saved: u32 = 1 << 2;
const acquire_revision: u32 = 1 << 3;
const acquire_named: u32 = 1 << 4;

/// Pin the committed state. `flags` bit 0 requires the stamp
/// (`owner`, `revision`, `storage`) to be current, else EndpointExpired;
/// bit 1 pins the opened revision instead (no stamp, not with bit 0).
/// `nonce` is nonzero host entropy; the model's first acquisition adopts it
/// into the owner identity (zero is `view: MissingEntropy`).
pub export fn slopifc_wasm_edit_view_acquire(handle: u32, flags: u32, owner: u64, revision: u64, storage: u64, nonce: u64, out_view: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_view, "invalid view output")) |s| return s;
    if (flags > (acquire_expected | acquire_opened) or flags == (acquire_expected | acquire_opened))
        return mem.fail(.invalid_argument, "view: invalid acquire flags", .{});
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views = ensureViews(model, nonce) catch |err| return failure(err);
    const expected: ?pin.Stamp = if (flags & acquire_expected != 0) .{ .owner = owner, .revision = revision, .storage = storage } else null;
    views.registry.dropStale(host(model, views).stamp());
    const target = host(model, views);
    const acquired = if (flags & acquire_opened != 0) pin.acquireOpened(target) else pin.acquire(target, expected);
    const snapshot = acquired catch |err| {
        if (err == error.ResourceLimit) edit_memory.noteRequest(@intCast(@min(pin.estimateBytes(target), std.math.maxInt(usize))));
        return failure(err);
    };
    out_view.* = register(views, snapshot) catch |err| return failure(err);
    return ok;
}

fn pointName(ptr: ?[*]const u8, len: u32) !?[]const u8 {
    const name = ptr orelse return if (len == 0) null else error.InvalidArgument;
    if (len > 128 or !mem.validSlice(u8, name, len)) return error.InvalidArgument;
    const bytes = name[0..len];
    try points.Table.validateName(bytes);
    return bytes;
}

/// The point selectors take the same expected-stamp flag as view_acquire.
/// A revision selector requires a stamp. Only named takes a name.
pub export fn slopifc_wasm_edit_view_acquire_point(handle: u32, flags: u32, owner: u64, revision: u64, storage: u64, nonce: u64, name: ?[*]const u8, len: u32, out_view: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_view, "invalid view output")) |s| return s;
    const text = pointName(name, len) catch |err| return failure(err);
    const kind = flags & ~acquire_expected;
    if ((kind == acquire_named) != (text != null)) return failure(error.InvalidArgument);
    const stamp: ?pin.Stamp = if (flags & acquire_expected != 0) .{ .owner = owner, .revision = revision, .storage = storage } else null;
    const selector: points.Selector = switch (kind) {
        acquire_saved => .{ .saved = stamp },
        acquire_revision => .{ .revision = stamp orelse return failure(error.InvalidArgument) },
        acquire_named => .{ .named = .{ .name = text.?, .expected = stamp } },
        else => return failure(error.InvalidArgument),
    };
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views = ensureViews(model, nonce) catch |err| return failure(err);
    views.registry.dropStale(host(model, views).stamp());
    const target = host(model, views);
    const snapshot = views.points.acquire(target, selector) catch |err| {
        if (err == error.ResourceLimit) edit_memory.noteRequest(@intCast(@min(pin.estimateBytes(target), std.math.maxInt(usize))));
        return failure(err);
    };
    out_view.* = register(views, snapshot) catch |err| return failure(err);
    return ok;
}

pub export fn slopifc_wasm_edit_point_retain(handle: u32, nonce: u64, name: ?[*]const u8, len: u32, check_revision: u32, revision: u64, out_stamp: *align(1) [3]u64) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput([3]u64, out_stamp, "invalid point stamp output")) |s| return s;
    if (check_revision > 1) return failure(error.InvalidArgument);
    const text = pointName(name, len) catch |err| return failure(err);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views = ensureViews(model, nonce) catch |err| return failure(err);
    const target = host(model, views);
    const current = target.stamp().revision;
    if (check_revision != 0 and current != revision)
        return mem.fail(.invalid_state, "edit: RevisionChanged; expected revision {d}, current revision {d}", .{ revision, current });
    const stamp = views.points.retain(target, text) catch |err| return failure(err);
    out_stamp.* = .{ stamp.owner, stamp.revision, stamp.storage };
    return ok;
}

pub export fn slopifc_wasm_edit_point_release(handle: u32, nonce: u64, name: ?[*]const u8, len: u32, owner: u64, revision: u64, storage: u64) i32 {
    edit_memory.last_request = 0;
    const text = pointName(name, len) catch |err| return failure(err);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views = ensureViews(model, nonce) catch |err| return failure(err);
    if (text == null and owner != views.identity) return failure(error.WrongOwner);
    const stamp: ?pin.Stamp = if (text == null) .{ .owner = owner, .revision = revision, .storage = storage } else null;
    views.points.release(snapshot_allocator, stamp, text) catch |err| return failure(err);
    return ok;
}

pub export fn slopifc_wasm_edit_point_list(handle: u32, nonce: u64, out: *align(1) types.Span) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid point list output")) |s| return s;
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views = ensureViews(model, nonce) catch |err| return failure(err);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    views.points.writeList(host(model, views), &output.writer) catch |err| return failure(err);
    const json = output.toOwnedSlice() catch |err| return failure(err);
    allocator.free(views.point_list);
    views.point_list = json;
    out.* = types.Span.of(json);
    return ok;
}

const Found = struct { model: *Model, views: *state_module.Views, index: usize };
const Lookup = union(enum) { found: Found, status: i32 };

/// Reads need an allocatable model; release and stats also accept a
/// prepared one, so a sealed model can still drop its pins.
fn lookup(handle: u32, id: u32, comptime reading: bool) Lookup {
    const allowed: []const types.State = if (reading) &.{ .open, .editing } else &.{ .open, .editing, .preparing, .sealed };
    const model = switch (models.requireModel(handle, allowed)) {
        .status => |s| return .{ .status = s },
        .model => |m| m,
    };
    const state = model.edit_abi orelse return .{ .status = mem.fail(.invalid_handle, "view: UnknownView", .{}) };
    const index = state.views.find(id) orelse return .{ .status = mem.fail(.invalid_handle, "view: UnknownView", .{}) };
    return .{ .found = .{ .model = model, .views = &state.views, .index = index } };
}

/// Reacquire the exact revision of an existing view as a new handle.
pub export fn slopifc_wasm_edit_view_retain(handle: u32, id: u32, out_view: *align(1) u32) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(u32, out_view, "invalid view output")) |s| return s;
    const found = switch (lookup(handle, id, true)) {
        .status => |s| return s,
        .found => |f| f,
    };
    if (found.views.registry.closed()) return failure(error.ClosedModel);
    const snapshot = found.views.handles.items[found.index].snapshot;
    snapshot.retain();
    out_view.* = register(found.views, snapshot) catch |err| return failure(err);
    return ok;
}

pub export fn slopifc_wasm_edit_view_release(handle: u32, id: u32) i32 {
    edit_memory.last_request = 0;
    const found = switch (lookup(handle, id, false)) {
        .status => |s| return s,
        .found => |f| f,
    };
    const item = found.views.handles.swapRemove(found.index);
    releaseSnapshot(found.views, item.snapshot);
    return ok;
}

pub export fn slopifc_wasm_edit_view_info(handle: u32, id: u32, out: *align(1) view.Info) i32 {
    edit_memory.last_request = 0;
    if (mem.misaligned(u64, out)) return mem.fail(.invalid_argument, "invalid view info output", .{});
    const found = switch (lookup(handle, id, true)) {
        .status => |s| return s,
        .found => |f| f,
    };
    var borrow = pin.Borrow.begin(found.views.handles.items[found.index].snapshot) catch |err| return failure(err);
    defer borrow.end();
    out.* = view.info(&borrow) catch |err| return failure(err);
    return ok;
}

const IndexContext = struct { model: *Model };

/// The M2-B index answers only for exactly the pinned stamp, outside a
/// staged transaction (the worker thread holds the owner).
fn indexHolders(context: *anyopaque, stamp: pin.Stamp, target: u64, scratch: std.mem.Allocator) error{OutOfMemory}!?[]u64 {
    const ctx: *IndexContext = @ptrCast(@alignCast(context));
    const model = ctx.model;
    const overlay = model.overlay orelse return null;
    if (overlay.pending != null or overlay.reference_index == null) return null;
    const views = &model.edit_abi.?.views;
    if (!host(model, views).stamp().eql(stamp)) return null;
    // Out of edit memory is OUT_OF_MEMORY in index mode (as natively), not
    // IndexUnavailable; auto mode then falls back to the exact scan.
    return try overlay.referenceHolders(model.editBase(), target, scratch);
}

/// Read one page. A null `cursor` starts the sequence. The page is borrowed until the next read, release-all or close.
pub export fn slopifc_wasm_edit_view_read(handle: u32, id: u32, request: *align(1) const view.Request, cursor: ?*align(1) const view.Cursor, out: *align(1) types.Span) i32 {
    edit_memory.last_request = 0;
    if (mem.validateOutput(types.Span, out, "invalid view page output")) |s| return s;
    if (!mem.validSlice(view.Request, request, 1)) return mem.fail(.invalid_argument, "invalid view request", .{});
    const found = switch (lookup(handle, id, true)) {
        .status => |s| return s,
        .found => |f| f,
    };
    const input = request.*;
    if (input.abi_version != 1 or input.descriptor_size != @sizeOf(view.Request) or input.page_bytes < view.min_page_bytes or input.page_bytes > view.max_page_bytes)
        return mem.fail(.invalid_argument, "view: InvalidArgument", .{});
    const resume_at: ?view.Cursor = if (cursor) |ptr| resume_at: {
        if (!mem.validSlice(view.Cursor, ptr, 1)) return mem.fail(.invalid_argument, "invalid view cursor", .{});
        break :resume_at ptr.*;
    } else null;
    const views = found.views;
    if (views.page.len < input.page_bytes) {
        const grown = snapshot_allocator.alloc(u8, input.page_bytes) catch |err| {
            edit_memory.noteRequest(input.page_bytes);
            return failure(err);
        };
        snapshot_allocator.free(views.page);
        views.page = grown;
    }
    var borrow = pin.Borrow.begin(views.handles.items[found.index].snapshot) catch |err| return failure(err);
    defer borrow.end();
    var context: IndexContext = .{ .model = found.model };
    const used = view.read(&borrow, input, resume_at, views.page, .{
        .scratch = snapshot_allocator,
        .index = .{ .context = &context, .holders = indexHolders },
    }) catch |err| return failure(err);
    out.* = types.Span.of(views.page[0..used]);
    return ok;
}

pub export fn slopifc_wasm_edit_view_stats(handle: u32, out: *align(1) Stats) i32 {
    edit_memory.last_request = 0;
    if (mem.misaligned(u64, out)) return mem.fail(.invalid_argument, "invalid view stats output", .{});
    const model = switch (models.requireModel(handle, &.{ .open, .editing, .preparing, .sealed })) {
        .status => |s| return s,
        .model => |m| m,
    };
    const views: ?*state_module.Views = if (model.edit_abi) |state| &state.views else null;
    const s: pin.Stats = if (views) |v| v.registry.stats else .{};
    out.* = .{
        .live_views = if (views) |v| @intCast(v.handles.items.len) else 0,
        .live_snapshots = s.live_snapshots,
        .max_snapshots = if (views) |v| v.registry.limits.max_snapshots else (pin.Limits{}).max_snapshots,
        .metadata_bytes = s.metadata_bytes,
        .built = s.built,
        .shared = s.shared,
        .refused_capacity = s.refused_capacity,
        .refused_bytes = s.refused_bytes,
        .retained_body_bytes = if (model.overlay) |o| pin.retainedBodyBytes(o) else 0,
    };
    return ok;
}
