//! M6 A1a native transport: internal M4-A revision pins as `SlopIfcEditView`
//! handles, and paged reads of a pinned revision through the shared
//! `edit/read_view.zig` encoder. Advertised by edit feature bit 21 (#386
//! M5-2 owns bits 7-13 and #391 M5-3 bits 14-20).
//!
//! Locking follows M4-A. Acquisition and release run under the owner lock
//! (`Owner.acquirePinLocked`, `Pin.release`). Reads hold only a pin borrow and
//! take the owner lock briefly, and only to ask the M2-B reference index for
//! holders at exactly the pinned stamp (`Owner.stampLocked`). Close revokes
//! admission first, so later reads fail with CLOSED_MODEL while release and
//! result access keep working. This module writes no process-wide state.
//!
//! Owner identity. A cursor binds the pin stamp, whose owner is the owner's
//! 64-bit `generation`, drawn from the OS CSPRNG when the owner is created.
//! Two native owners therefore share an identity only by a 2^-64 collision.
//!
//! M7 C3 extends the selector with public aliases, retained revisions and
//! `compare_views` under its own `compare_v1` bit, reusing this handle.
const std = @import("std");
const session = @import("native_edit_session.zig");
const abi = @import("native_edit_abi.zig");
const view = @import("edit/read_view.zig");
const pins = session.pins;
const a = session.a;
const Owner = session.Owner;
const Result = session.Result;
const Status = abi.Status;
const Error = abi.Error;

pub const feature_bit: u64 = 1 << 21;
pub const result_kind: u32 = 8;

/// Native codes for the view errors, by Zig error name. `native_edit_abi`
/// builds its `reasons` table as `initComptime(base_reason_entries ++
/// reason_entries)`, so no view error falls back to `internal_error`.
/// `IndexUnavailable` (MODE_INDEX when the index cannot answer for the
/// pinned stamp) is documented as INVALID_STATE with that last-error reason.
pub const reason_entries = .{
    .{ "EndpointExpired", Status.endpoint_expired },
    .{ "InvalidCursor", Status.invalid_cursor },
    .{ "PinCapacity", Status.resource_limit },
    .{ "IndexUnavailable", Status.invalid_state },
};

/// One retained pin reference. Release with `slopifc_native_edit_view_release`.
pub const View = struct {
    pin: session.Pin,
};

pub const selector_current: u32 = 0;
pub const selector_retained: u32 = 1;
/// The opened revision (M6 A1b, `native_edit_validate.feature_bit`).
pub const selector_opened: u32 = 2;
pub const selector_saved: u32 = 3;
pub const selector_revision: u32 = 4;
pub const selector_named: u32 = 5;
pub const selector_expected: u32 = 1;

pub const Selector = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Selector),
    reserved: u64 = 0,
    kind: u32 = selector_current,
    flags: u32 = 0,
    owner_generation: u64 = 0,
    revision: u64 = 0,
    storage_generation: u64 = 0,
    /// `selector_retained`: reacquire this view's exact revision.
    view: ?*View = null,
};

pub const SelectorV2 = extern struct {
    base: Selector = .{ .descriptor_size = @sizeOf(SelectorV2) },
    point: session.Bytes = .{},
};

pub const Stats = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Stats),
    live_snapshots: u32,
    max_snapshots: u32,
    metadata_bytes: u64,
    built: u64,
    shared: u64,
    refused_capacity: u64,
    refused_bytes: u64,
    /// Body bytes only pins keep out of reuse after a clear.
    retained_body_bytes: u64,
};

pub const StatsV2 = extern struct {
    base: Stats,
    comparison_close_waiters: u32,
    reserved: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Selector) == 56);
    std.debug.assert(@sizeOf(SelectorV2) == 72);
    std.debug.assert(@sizeOf(Stats) == 64);
}

pub fn request(model: ?*Owner, selector: ?*const Selector) !session.PinRequest {
    const s = selector orelse return .{ .current = .{ .owner = model orelse return error.InvalidArgument } };
    if (s.abi_version != 1 or (s.descriptor_size != @sizeOf(Selector) and s.descriptor_size != @sizeOf(SelectorV2)) or s.reserved != 0)
        return error.InvalidArgument;
    const point = if (s.descriptor_size == @sizeOf(SelectorV2)) try @as(*const SelectorV2, @ptrCast(s)).point.slice() else "";
    if (s.kind != selector_named and point.len != 0) return error.InvalidArgument;
    switch (s.kind) {
        selector_current => {
            if (s.flags & ~selector_expected != 0 or s.view != null) return error.InvalidArgument;
            const owner = model orelse return error.InvalidArgument;
            const expected: ?pins.Stamp = if (s.flags & selector_expected != 0)
                .{ .owner = s.owner_generation, .revision = s.revision, .storage = s.storage_generation }
            else
                null;
            return .{ .current = .{ .owner = owner, .expected = expected } };
        },
        selector_retained => {
            if (s.flags != 0 or s.owner_generation != 0 or s.revision != 0 or s.storage_generation != 0) return error.InvalidArgument;
            const handle = s.view orelse return error.InvalidArgument;
            if (model) |owner| if (owner != handle.pin.owner) return error.WrongOwner;
            return .{ .retained = handle.pin };
        },
        selector_opened => {
            if (s.flags != 0 or s.owner_generation != 0 or s.revision != 0 or s.storage_generation != 0 or s.view != null) return error.InvalidArgument;
            return .{ .opened = model orelse return error.InvalidArgument };
        },
        selector_saved, selector_revision, selector_named => {
            if (s.view != null or s.flags & ~selector_expected != 0) return error.InvalidArgument;
            const owner = model orelse return error.InvalidArgument;
            const stamp: pins.Stamp = .{ .owner = s.owner_generation, .revision = s.revision, .storage = s.storage_generation };
            if (s.kind == selector_revision) {
                if (s.flags != 0) return error.InvalidArgument;
                return .{ .revision = .{ .owner = owner, .stamp = stamp } };
            }
            const expected = s.flags & selector_expected != 0;
            if (!expected and !stamp.eql(.{ .owner = 0, .revision = 0, .storage = 0 })) return error.InvalidArgument;
            const wanted = if (expected) stamp else null;
            if (s.kind == selector_saved) return .{ .saved = .{ .owner = owner, .expected = wanted } };
            try session.point_table.Table.validateName(point);
            return .{ .named = .{ .owner = owner, .name = point, .expected = wanted } };
        },
        else => return error.InvalidArgument,
    }
}

pub fn wrap(pin: session.Pin) !*View {
    const handle = a.create(View) catch |err| {
        pin.release();
        return err;
    };
    handle.* = .{ .pin = pin };
    return handle;
}

/// Acquire against an expected stamp, or reacquire a retained view.
pub fn acquire(model: ?*Owner, selector: ?*const Selector) !*View {
    const resolved = try request(model, selector);
    return wrap(try resolved.acquire());
}

/// Same-owner pairs resolve under one lock; a cross-owner pair unwinds the
/// first pin when the second owner refuses (M4-A `acquirePair`).
pub fn acquirePair(first_model: ?*Owner, first: ?*const Selector, second_model: ?*Owner, second: ?*const Selector) ![2]*View {
    const pair = try session.acquirePair(try request(first_model, first), try request(second_model, second));
    const left = wrap(pair[0]) catch |err| {
        pair[1].release();
        return err;
    };
    const right = wrap(pair[1]) catch |err| {
        release(left);
        return err;
    };
    return .{ left, right };
}

pub fn release(handle: *View) void {
    const pin = handle.pin;
    a.destroy(handle);
    pin.release();
}

pub fn info(handle: *const View) !view.Info {
    var borrow = try handle.pin.borrow();
    defer borrow.end();
    return view.info(&borrow);
}

/// The M2-B index answers only for exactly the pinned stamp, outside a
/// staged transaction. The holder list is allocated from the owner budget
/// under the lock; the reader frees it through `Charged`, the same budget.
fn indexHolders(context: *anyopaque, stamp: pins.Stamp, target: u64, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u64 {
    _ = allocator;
    const owner: *Owner = @ptrCast(@alignCast(context));
    owner.lock();
    defer owner.unlock();
    if (owner.isClosed() or !owner.stampLocked().eql(stamp)) return null;
    if (owner.overlay.pending != null or owner.overlay.reference_index == null) return null;
    return try owner.overlay.referenceHolders(owner.base(), target, owner.budget.allocator());
}

/// Index scratch for a lock-free read, charged to the owner's edit memory
/// budget: each allocation takes the owner lock around the budget, which is
/// otherwise only touched under that lock. Never called with the lock held.
const Charged = struct {
    owner: *Owner,

    fn allocator(self: *Charged) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn budget(ctx: *anyopaque) *Owner {
        const self: *Charged = @ptrCast(@alignCast(ctx));
        return self.owner;
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const owner = budget(ctx);
        owner.lock();
        defer owner.unlock();
        return owner.budget.allocator().rawAlloc(n, alignment, ra);
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const owner = budget(ctx);
        owner.lock();
        defer owner.unlock();
        return owner.budget.allocator().rawResize(bytes, alignment, n, ra);
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const owner = budget(ctx);
        owner.lock();
        defer owner.unlock();
        return owner.budget.allocator().rawRemap(bytes, alignment, n, ra);
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const owner = budget(ctx);
        owner.lock();
        defer owner.unlock();
        owner.budget.allocator().rawFree(bytes, alignment, ra);
    }
};

/// One page as an owned result (kind 8). `cursor` null starts the sequence.
pub fn readPage(handle: *const View, page_request: view.Request, cursor: ?view.Cursor, token: ?*session.Cancellation) !*Result {
    try session.Cancellation.check(token);
    if (page_request.page_bytes < view.min_page_bytes or page_request.page_bytes > view.max_page_bytes) return error.InvalidArgument;
    const result = try Result.create(result_kind, 0);
    errdefer result.release();
    result.bytes = try a.alloc(u8, page_request.page_bytes);
    var borrow = try handle.pin.borrow();
    defer borrow.end();
    var charged: Charged = .{ .owner = handle.pin.owner };
    const used = try view.read(&borrow, page_request, cursor, result.bytes, .{
        .scratch = charged.allocator(),
        .cancellation = if (token) |t| t.asPoller() else null,
        .index = .{ .context = handle.pin.owner, .holders = indexHolders },
    });
    result.view.bytes = session.Bytes.from(result.bytes[0..used]);
    result.view.state.owner_generation = handle.pin.stamp().owner;
    result.view.state.revision = handle.pin.stamp().revision;
    result.view.state.storage_generation = handle.pin.stamp().storage;
    return result;
}

pub fn stats(owner: *Owner) Stats {
    owner.lock();
    defer owner.unlock();
    const s = owner.pins.stats;
    return .{
        .live_snapshots = s.live_snapshots,
        .max_snapshots = owner.pins.limits.max_snapshots,
        .metadata_bytes = s.metadata_bytes,
        .built = s.built,
        .shared = s.shared,
        .refused_capacity = s.refused_capacity,
        .refused_bytes = s.refused_bytes,
        .retained_body_bytes = pins.retainedBodyBytes(&owner.overlay),
    };
}

// ---------------------------------------------------------------------------
// C ABI

pub export fn slopifc_native_edit_view_acquire(model: ?*Owner, selector: ?*const Selector, out: ?*?*View, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    if (model) |owner| owner.retain();
    defer if (model) |owner| owner.release();
    target.* = acquire(model, selector) catch |err| return abi.fail(err_out, err, expectedContext(model, selector));
    return .ok;
}
pub export fn slopifc_native_edit_view_acquire_pair(first_model: ?*Owner, first: ?*const Selector, second_model: ?*Owner, second: ?*const Selector, out_first: ?*?*View, out_second: ?*?*View, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    if (out_first) |target| target.* = null;
    if (out_second) |target| target.* = null;
    const left = out_first orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const right = out_second orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (left == right) return abi.fail(err_out, error.InvalidArgument, .{});
    if (first_model) |owner| owner.retain();
    defer if (first_model) |owner| owner.release();
    if (second_model) |owner| owner.retain();
    defer if (second_model) |owner| owner.release();
    const pair = acquirePair(first_model, first, second_model, second) catch |err| return abi.fail(err_out, err, .{});
    left.* = pair[0];
    right.* = pair[1];
    return .ok;
}
pub export fn slopifc_native_edit_view_release(handle: ?*View) void {
    if (handle) |value| release(value);
}
pub export fn slopifc_native_edit_view_info(handle: ?*const View, out: ?*view.Info, capacity: u32, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const value = handle orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (capacity < @sizeOf(view.Info)) return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = info(value) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}
/// The cursor is read through an unaligned pointer, so a caller may keep it
/// in a byte buffer; the header type is 8-byte aligned all the same.
pub export fn slopifc_native_edit_view_read(handle: ?*const View, page_request: ?*const view.Request, cursor: ?*align(1) const view.Cursor, token: ?*session.Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const value = handle orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const input = page_request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    // Exactly the documented size: a later extension accepts both sizes.
    if (input.abi_version != 1 or input.descriptor_size != @sizeOf(view.Request)) return abi.fail(err_out, error.InvalidArgument, .{});
    const resume_at: ?view.Cursor = if (cursor) |c| c.* else null;
    const stamp = value.pin.stamp();
    target.* = readPage(value, input.*, resume_at, token) catch |err| return abi.fail(err_out, err, .{
        .entity = if (input.kind == @backingInt(view.Kind.incoming) or input.kind == @backingInt(view.Kind.outgoing)) input.target else 0,
        .expected = if (resume_at) |c| if (c.isStart()) null else c.revision else null,
        .current = stamp.revision,
    });
    return .ok;
}
pub export fn slopifc_native_edit_view_stats(model: ?*Owner, out: ?*Stats, capacity: u32, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const owner = model orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (capacity < @sizeOf(Stats)) return abi.fail(err_out, error.InvalidArgument, .{});
    owner.retain();
    defer owner.release();
    if (capacity >= @sizeOf(StatsV2)) {
        var base = stats(owner);
        base.descriptor_size = @sizeOf(StatsV2);
        const extended: *StatsV2 = @ptrCast(target);
        extended.* = .{ .base = base, .comparison_close_waiters = @import("native_edit_compare.zig").closeWaiters(owner) };
    } else target.* = stats(owner);
    return .ok;
}

fn expectedContext(model: ?*Owner, selector: ?*const Selector) abi.Context {
    const s = selector orelse return .{};
    if (s.kind != selector_current or s.flags & selector_expected == 0) return .{};
    const owner = model orelse return .{ .expected = s.revision };
    owner.lock();
    defer owner.unlock();
    return .{ .expected = s.revision, .current = owner.overlay.revision };
}
