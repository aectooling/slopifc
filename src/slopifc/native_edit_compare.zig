//! Native lifetime and paging for the C1a comparison engine.
const std = @import("std");
const session = @import("native_edit_session.zig");
const core = @import("edit/compare.zig");
const polling = @import("edit/compare/control.zig");
const a = session.a;
const io = session.io;

pub const result_kind: u32 = 11;
pub const feature_bit: u64 = 1 << 26;
pub const head_feature_bit: u64 = 1 << 32;
pub const read_kind: u32 = 7;
pub const wire = @import("edit/compare/wire.zig");
pub const Request = core.Request;
pub const PageKind = core.Result.PageKind;
pub const Filter = core.Result.Filter;
pub const Census = core.engine.Census;

pub const Endpoint = struct {
    pin: session.Pin,
    name: []const u8 = "",
};

/// Protects admission, job links and snapshot release accounting.
/// Engine execution and JSON encoding never take this mutex.
var lifetime_mutex: std.Io.Mutex = .init;
var lifetime_changed: std.Io.Condition = .init;
threadlocal var in_admission_callback = false;
pub threadlocal var phase_probe: ?polling.Probe = null;

fn control(owners: Owners, token: ?*session.Cancellation) polling.Control {
    return .{
        .closed = .{ &owners[0].pins.revoked, &owners[1].pins.revoked },
        .cancellation = if (token) |value| &value.requested else null,
        .probe = phase_probe,
    };
}

pub fn inAdmissionCallback() bool {
    return in_admission_callback;
}

fn notifyAdmission(ext: *const CompareRequestV2) void {
    const callback = ext.admitted orelse return;
    const previous = in_admission_callback;
    in_admission_callback = true;
    defer in_admission_callback = previous;
    callback(ext.context);
}

const Owners = [2]*session.Owner;

fn startLocked(owners: Owners) void {
    owners[0].comparisons_pending += 1;
    if (owners[1] != owners[0]) owners[1].comparisons_pending += 1;
}

fn finishLocked(owners: Owners) void {
    owners[0].comparisons_pending -= 1;
    if (owners[1] != owners[0]) owners[1].comparisons_pending -= 1;
    if (owners[0].comparisons_pending == 0 or owners[1].comparisons_pending == 0)
        lifetime_changed.broadcast(io);
}

fn releaseSnapshots(owners: Owners, pins: [2]?session.Pin) void {
    for (pins) |maybe_pin| if (maybe_pin) |pin| pin.releaseSnapshot();
    lifetime_mutex.lockUncancelable(io);
    finishLocked(owners);
    lifetime_mutex.unlock(io);
}

fn releaseOwners(pins: [2]?session.Pin) void {
    // Releasing an attached owner can invoke a callback that closes a model.
    // Its snapshots are already gone and close no longer has to wait for us.
    for (pins) |maybe_pin| if (maybe_pin) |pin| pin.owner.release();
}

fn releaseJobPins(pins: [2]session.Pin) void {
    const retained = [2]?session.Pin{ pins[0], pins[1] };
    releaseSnapshots(.{ pins[0].owner, pins[1].owner }, retained);
    releaseOwners(retained);
}

pub const Link = struct {
    job: *Job,
    previous: *?*Link,
    next: ?*Link,

    fn init(self: *Link, job: *Job, head: *?*Link) void {
        self.* = .{ .job = job, .previous = head, .next = head.* };
        if (self.next) |next| next.previous = &self.next;
        head.* = self;
    }

    fn unlink(self: *Link) void {
        self.previous.* = self.next;
        if (self.next) |next| next.previous = self.previous;
    }
};

pub const Job = struct {
    mutex: std.Io.Mutex = .init,
    allocation_mutex: std.Io.Mutex = .init,
    links: [2]Link = undefined,
    linked: usize = 0,
    pins: [2]session.Pin,
    report: ?*core.Result = null,
    budget: session.Budget,

    /// The engine hashes both sides of an evidence batch concurrently.
    fn allocator(self: *Job) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.allocation_mutex.lockUncancelable(io);
        defer self.allocation_mutex.unlock(io);
        return self.budget.allocator().rawAlloc(n, alignment, ra);
    }

    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.allocation_mutex.lockUncancelable(io);
        defer self.allocation_mutex.unlock(io);
        return self.budget.allocator().rawResize(bytes, alignment, n, ra);
    }

    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.allocation_mutex.lockUncancelable(io);
        defer self.allocation_mutex.unlock(io);
        return self.budget.allocator().rawRemap(bytes, alignment, n, ra);
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.allocation_mutex.lockUncancelable(io);
        defer self.allocation_mutex.unlock(io);
        self.budget.allocator().rawFree(bytes, alignment, ra);
    }

    fn check(self: *const Job) !void {
        if (self.linked == 0) return error.ClosedModel;
        for (self.pins) |pin| if (pin.owner.isClosed()) return error.ClosedModel;
    }

    /// lifetime_mutex held. Wait for active readers, then transfer the pins
    /// to the caller. The result continues to own its report allocation.
    fn detach(self: *Job, closing: ?*session.Owner) ?[2]session.Pin {
        if (!self.mutex.tryLock()) {
            if (closing) |owner| _ = owner.comparison_close_waiters.fetchAdd(1, .release);
            self.mutex.lockUncancelable(io);
            if (closing) |owner| _ = owner.comparison_close_waiters.fetchSub(1, .release);
        }
        defer self.mutex.unlock(io);
        if (self.linked == 0) return null;
        for (self.links[0..self.linked]) |*link| link.unlink();
        self.linked = 0;
        startLocked(.{ self.pins[0].owner, self.pins[1].owner });
        return self.pins;
    }

    pub fn destroy(self: *Job) void {
        lifetime_mutex.lockUncancelable(io);
        const pins = self.detach(null);
        lifetime_mutex.unlock(io);
        if (pins) |pair| releaseJobPins(pair);
        if (self.report) |report| report.destroy();
        a.destroy(self);
    }

    const Page = struct {
        result: *session.Result,
        next: ?core.Result.Cursor,
    };

    fn page(self: *Job, kind: PageKind, filter: Filter, rows: u32, cursor: ?[]const u8) !Page {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.check();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        const next = try self.report.?.pageWithCursorControlled(&output.writer, kind, filter, rows, cursor, control(.{ self.pins[0].owner, self.pins[1].owner }, null));
        try self.check();
        const result = try outputResult(read_kind, &output);
        result.view.final = @intFromBool(next == null);
        return .{ .result = result, .next = next };
    }

    pub fn value(self: *Job, side: core.types.Side, id: u64, attribute: u16, offset: u64, capacity: u32) !*session.Result {
        if (capacity == 0 or capacity > core.types.max_chunk_bytes) return error.InvalidArgument;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.check();
        var borrow = self.pins[@backingInt(side)].borrow() catch return error.ClosedModel;
        defer borrow.end();
        const result = try session.Result.create(read_kind, 0);
        errdefer result.release();
        result.bytes = try a.alloc(u8, capacity);
        const used = core.result.valueChunk(&borrow, id, attribute, offset, result.bytes) catch |err| switch (err) {
            error.EndpointExpired => return error.ClosedModel,
            else => return err,
        };
        try self.check();
        result.view.bytes = .from(result.bytes[0..used]);
        return result;
    }
};

pub fn revoke(owner: *session.Owner) void {
    while (true) {
        lifetime_mutex.lockUncancelable(io);
        while (owner.comparisons_pending != 0) {
            _ = owner.comparison_close_waiters.fetchAdd(1, .release);
            lifetime_changed.waitUncancelable(io, &lifetime_mutex);
            _ = owner.comparison_close_waiters.fetchSub(1, .release);
        }
        const pins = if (owner.comparisons) |link| link.job.detach(owner).? else null;
        lifetime_mutex.unlock(io);
        releaseJobPins(pins orelse return);
    }
}

pub fn closeWaiters(owner: *const session.Owner) u32 {
    return owner.comparison_close_waiters.load(.acquire);
}

fn outputResult(kind: u32, output: *std.Io.Writer.Allocating) !*session.Result {
    const result = try session.Result.create(kind, 0);
    errdefer result.release();
    result.bytes = try output.toOwnedSlice();
    result.view.bytes = .from(result.bytes);
    return result;
}

fn engineEndpoint(endpoint: Endpoint, borrow: *const session.pins.Borrow, poll: polling.Control) !core.Endpoint {
    const owner = endpoint.pin.owner;
    return .{
        .borrow = borrow,
        .name = endpoint.name,
        .source_digest = try owner.compareSourceDigest(poll),
    };
}

fn getCensus(context: *anyopaque, borrow: *const session.pins.Borrow, table: *const core.evidence.TypeTable, poll: polling.Control, abort: ?core.engine.AbortEndpoints) !*const Census {
    const job: *Job = @ptrCast(@alignCast(context));
    const owner = job.pins[0].owner.store_owner orelse job.pins[0].owner;
    try poll.check(.walk, 0);
    if (!owner.compare_census_mutex.tryLock()) return error.CensusBuildBusy;
    defer owner.compare_census_mutex.unlock(io);
    if (owner.compare_census) |*cached| return cached;

    // A finite owner budget is for the store and edits. The census size is
    // only known after building it, so skip cold caches on those owners.
    if (owner.budget.cap != 0) return error.CensusOwnerCapped;
    var census = try core.engine.buildCensus(job.allocator(), borrow, table, poll, abort);
    errdefer census.deinit(job.allocator());
    try poll.check(.census_publish, 0);
    if (!owner.mutex.tryLock()) return error.CensusPublishBusy;
    defer owner.unlock();
    const bytes = census.bytes();
    owner.budget.charge(bytes) catch return error.CensusOwnerCapped;
    job.budget.discharge(bytes);
    owner.compare_census = census;
    return &owner.compare_census.?;
}

const Admission = struct {
    owners: Owners,
    kept: [2]?session.Pin = @splat(null),
    borrows: [2]?session.pins.Borrow = @splat(null),
    pending: bool = true,

    fn endBorrows(self: *Admission) void {
        for (&self.borrows) |*slot| {
            if (slot.*) |*borrow| borrow.end();
            slot.* = null;
        }
    }

    fn abandon(self: *Admission) void {
        if (!self.pending) return;
        self.endBorrows();
        releaseSnapshots(self.owners, self.kept);
        self.pending = false;
    }

    fn abortEngine(context: *anyopaque) void {
        const self: *Admission = @ptrCast(@alignCast(context));
        self.abandon();
    }
};

fn run(job: *Job, admission: *Admission, from: Endpoint, to: Endpoint, input: Request) !*core.Result {
    defer admission.endBorrows();
    admission.borrows[0] = try job.pins[0].borrow();
    admission.borrows[1] = try job.pins[1].borrow();
    var request = input;
    request.abort_endpoints = .{ .context = admission, .release = Admission.abortEngine };
    var left = try engineEndpoint(from, &admission.borrows[0].?, request.control);
    const right = try engineEndpoint(to, &admission.borrows[1].?, request.control);
    left.census = .{ .context = job, .get = getCensus };
    return core.compare(job.allocator(), left, right, request);
}

fn admit(owners: Owners, token: ?*session.Cancellation) !void {
    lifetime_mutex.lockUncancelable(io);
    defer lifetime_mutex.unlock(io);
    for (owners) |owner| try owner.checkOpen();
    try session.Cancellation.check(token);
    startLocked(owners);
}

/// Close can see the admission before any pins are retained and can see the
/// completed report before admission ends. Failure releases pins before waking close.
fn compare(from: Endpoint, to: Endpoint, input: Request, memory: u64, token: ?*session.Cancellation, extension: ?*const CompareRequestV2) !*session.Result {
    const owners = [2]*session.Owner{ from.pin.owner, to.pin.owner };
    try admit(owners, token);
    var admission: Admission = .{ .owners = owners };
    var unused_job: ?*Job = null;
    var unused_report: ?*core.Result = null;
    var unused_result: ?*session.Result = null;
    errdefer {
        admission.abandon();
        if (unused_result) |result| result.release();
        if (unused_report) |report| report.destroy();
        if (unused_job) |job| a.destroy(job);
        releaseOwners(admission.kept);
    }
    const left = try from.pin.retain();
    admission.kept[0] = left;
    const right = try to.pin.retain();
    admission.kept[1] = right;
    const pair = [2]session.Pin{ left, right };
    session.Cancellation.retain(token);
    defer session.Cancellation.release(token);
    const job = try a.create(Job);
    unused_job = job;
    job.* = .{ .pins = pair, .budget = .{ .cap = memory } };
    if (extension) |ext| notifyAdmission(ext);
    for (owners) |owner| try owner.checkOpen();
    try session.Cancellation.check(token);
    var request = input;
    request.control = control(owners, token);
    const report = run(job, &admission, from, to, request) catch |err| {
        for (owners) |owner| try owner.checkOpen();
        return capError(job, err);
    };
    unused_report = report;
    try request.control.check(.finalization, 0);
    var nonce: [8]u8 = undefined;
    try session.randomSecure(&nonce);
    report.id = std.mem.readInt(u64, &nonce, .little);

    const result = try session.Result.create(result_kind, 0);
    unused_result = result;
    result.bytes = summary(job, report, false, request.control) catch |err| return capError(job, err);
    result.view.bytes = .from(result.bytes);
    try request.control.check(.finalization, 0);
    result.compare_content = summary(job, report, true, request.control) catch |err| return capError(job, err);
    result.compare_view = .{
        .status = @backingInt(report.status),
        .flags = @as(u32, @intFromBool(report.execution.fast_path)) |
            (@as(u32, @intFromBool(report.execution.fast_path_eligible)) << 1),
        .fast_path_fallback = fallbackCode(report.execution.fast_path_fallback),
        .page_rows = report.page_rows,
        .hashed_base_rows = report.execution.hashed_base_rows,
        .hashed_edited_rows = report.execution.hashed_edited_rows,
        .entries = if (report.status == .head) core.result.unknown_count else report.entryCount(),
        .products = if (report.status == .head) core.result.unknown_count else report.products.items.len,
        .scratch_peak_bytes = job.budget.peak,
        .result_bytes = job.budget.live,
        .from = .fromPin(left.stamp()),
        .to = .fromPin(right.stamp()),
        .summary = .from(result.bytes),
        .content_summary = .from(result.compare_content),
    };

    lifetime_mutex.lockUncancelable(io);
    defer lifetime_mutex.unlock(io);
    for (pair) |pin| try pin.owner.checkOpen();
    try session.Cancellation.check(token);
    job.report = report;
    job.links[0].init(job, &pair[0].owner.comparisons);
    job.linked = 1;
    if (pair[0].owner != pair[1].owner) {
        job.links[job.linked].init(job, &pair[1].owner.comparisons);
        job.linked += 1;
    }
    result.comparison = job;
    finishLocked(owners);
    return result;
}

const abi = @import("native_edit_abi.zig");
const views = @import("native_edit_view.zig");
const View = views.View;
const Result = session.Result;
const Status = abi.Status;
const Error = abi.Error;
const Bytes = session.Bytes;

pub const reason_entries = .{
    .{ "UnsupportedVersion", Status.unsupported_version },
    .{ "CapacityExceeded", Status.capacity_exceeded },
};

pub const CompareRequest = extern struct {
    base: wire.RequestV1 = .{ .size = @sizeOf(CompareRequest) },
    from_name: Bytes = .{},
    to_name: Bytes = .{},
};

pub const CompareRequestV2 = extern struct {
    base: CompareRequest = .{ .base = .{ .size = @sizeOf(CompareRequestV2) } },
    admitted: ?*const fn (?*anyopaque) callconv(.c) void = null,
    context: ?*anyopaque = null,
};

pub const Cursor = extern struct {
    bytes: [wire.cursor_bytes]u8 = @splat(0),
};

pub const Stamp = extern struct {
    owner_generation: u64,
    revision: u64,
    storage_generation: u64,

    pub fn fromPin(value: session.pins.Stamp) Stamp {
        return .{ .owner_generation = value.owner, .revision = value.revision, .storage_generation = value.storage };
    }

    pub fn toPin(self: Stamp) session.pins.Stamp {
        return .{ .owner = self.owner_generation, .revision = self.revision, .storage = self.storage_generation };
    }
};

pub const ResultView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(ResultView),
    contract_version: u32 = core.types.contract_version,
    evidence_version: u32 = core.types.evidence_version,
    status: u32,
    flags: u32,
    fast_path_fallback: u32,
    page_rows: u32,
    hashed_base_rows: u64,
    hashed_edited_rows: u64,
    entries: u64,
    products: u64,
    scratch_peak_bytes: u64,
    result_bytes: u64,
    from: Stamp,
    to: Stamp,
    summary: Bytes,
    content_summary: Bytes,
};

fn capError(job: *const Job, err: anyerror) anyerror {
    return if (err == error.OutOfMemory and job.budget.refused_capacity) error.CapacityExceeded else err;
}

fn summary(job: *Job, report: *const core.Result, content_only: bool, poll: polling.Control) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(job.budget.allocator());
    defer output.deinit();
    try report.writeSummaryControlled(&output.writer, content_only, poll);
    const bytes = output.written();
    job.budget.charge(bytes.len) catch return error.CapacityExceeded;
    return a.dupe(u8, bytes);
}

fn fallbackCode(reason: []const u8) u32 {
    for ([_][]const u8{ "", "global_context", "walk_overflow", "depth_limit", "disabled" }, 0..) |name, i|
        if (std.mem.eql(u8, name, reason)) return @intCast(i);
    return 5;
}

fn endpointName(bytes: Bytes) ![]const u8 {
    const name = try bytes.slice();
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidArgument;
    return name;
}

pub export fn slopifc_native_edit_compare_views(from: ?*const View, to: ?*const View, input: ?*const CompareRequest, token: ?*session.Cancellation, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const left = from orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const right = to orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const extension = if (input) |value| blk: {
        if (value.base.version != wire.contract_version) return abi.fail(err_out, error.UnsupportedVersion, .{});
        break :blk switch (value.base.size) {
            @sizeOf(CompareRequest) => null,
            @sizeOf(CompareRequestV2) => @as(*const CompareRequestV2, @ptrCast(value)),
            else => return abi.fail(err_out, error.InvalidArgument, .{}),
        };
    } else null;
    const opts = if (input) |value| value.* else CompareRequest{};
    const request = wire.request(opts.base, opts.base.size, wire.flag_tolerance | wire.flag_fast_path_off | wire.flag_head | wire.flag_group_same_change) catch |err| return abi.fail(err_out, err, .{});
    const from_name = endpointName(opts.from_name) catch |err| return abi.fail(err_out, err, .{});
    const to_name = endpointName(opts.to_name) catch |err| return abi.fail(err_out, err, .{});
    target.* = compare(
        .{ .pin = left.pin, .name = from_name },
        .{ .pin = right.pin, .name = to_name },
        request,
        opts.base.scratch_limit_bytes,
        token,
        extension,
    ) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

pub export fn slopifc_native_edit_result_compare_view(result: ?*const Result, out: ?*ResultView, capacity: u32) Status {
    const handle = result orelse return .invalid_argument;
    const target = out orelse return .invalid_argument;
    if (capacity < @sizeOf(ResultView)) return .invalid_argument;
    target.* = handle.compare_view orelse return .invalid_argument;
    return .ok;
}

pub export fn slopifc_native_edit_compare_page(result: ?*const Result, input: ?*const wire.PageRequestV1, cursor: ?*const Cursor, out_next: ?*Cursor, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    // The caller may reuse a cursor buffer as the output.
    const resume_at = if (cursor) |value| std.fmt.bytesToHex(value.bytes, .lower) else null;
    if (out_next) |next| next.* = .{};
    const handle = result orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const job = handle.comparison orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const desc = input orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (desc.size != @sizeOf(wire.PageRequestV1)) return abi.fail(err_out, error.InvalidArgument, .{});
    const decoded = wire.page(desc.*) catch |err| return abi.fail(err_out, err, .{});
    const page = job.page(decoded.kind, decoded.filter, decoded.rows, if (resume_at) |*value| value else null) catch |err| return abi.fail(err_out, err, .{});
    if (out_next) |next| if (page.next) |value| {
        next.bytes = std.mem.toBytes(value);
    };
    target.* = page.result;
    return .ok;
}

pub export fn slopifc_native_edit_compare_value(result: ?*const Result, side: u32, id: u64, attribute: u32, offset: u64, length: u32, out: ?*?*Result, err_out: ?*?*Error) Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const handle = result orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const job = handle.comparison orelse return abi.fail(err_out, error.InvalidArgument, .{});
    const endpoint: core.types.Side = switch (side) {
        0 => .from,
        1 => .to,
        else => return abi.fail(err_out, error.InvalidArgument, .{}),
    };
    const index = std.math.cast(u16, attribute) orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = job.value(endpoint, id, index, offset, length) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

comptime {
    std.debug.assert(@sizeOf(CompareRequest) == 144);
    std.debug.assert(@offsetOf(CompareRequestV2, "admitted") == 144);
    std.debug.assert(@sizeOf(Cursor) == 64);
    std.debug.assert(@sizeOf(ResultView) == 160);
}
