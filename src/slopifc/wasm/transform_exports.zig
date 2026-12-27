const std = @import("std");
const transform = @import("../edit/transform.zig");
const merge = @import("../edit/merge.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const Scanner = @import("../edit/ref_scan.zig").Scanner;
const pin = @import("../edit/pin.zig");
const models = @import("model.zig");
const mem = @import("memory.zig");
const types = @import("types.zig");
const edit_memory = @import("../edit/memory.zig");
const views = @import("view_exports.zig");
const Views = @import("view_state.zig").Views;
const EditState = @import("edit_state.zig").EditState;
const allocator = @import("view_state.zig").edit_allocator;

const max_plans = 8;
const max_chunk = 1 << 20;
const default_budget = 96 << 20;
// The donor buffer, its transferable copy and the target ABI input buffer.
const relay_buffers: usize = 3 * max_chunk;
var next_id: u32 = 1;

fn readBudget(bytes: *const [4]u8) !usize {
    const value = std.mem.readInt(u32, bytes, .little);
    if (value == 0) return error.InvalidArgument;
    return value;
}

const Memory = struct {
    live: usize = 0,
    peak: usize = 0,
    budget: usize = default_budget,
    reserved: usize = 0,
    refused: bool = false,

    fn classify(self: *Memory, err: anyerror) anyerror {
        return if (err == error.OutOfMemory and self.refused) error.MemoryLimit else err;
    }

    fn fits(self: *Memory, old: usize, size: usize) bool {
        // A failed resize/remap may fall back to alloc. Only the last attempt
        // determines whether the allocator or the plan limit refused it.
        self.refused = size > self.budget - self.reserved - (self.live - old);
        return !self.refused;
    }

    fn interface(self: *Memory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn update(self: *Memory, old: usize, size: usize) void {
        self.live = self.live - old + size;
        self.peak = @max(self.peak, self.live);
    }
    fn alloc(ctx: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (!self.fits(0, size)) return null;
        const ptr = allocator.rawAlloc(size, alignment, ra) orelse return null;
        self.update(0, size);
        return ptr;
    }
    fn resize(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) bool {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (!self.fits(bytes.len, size)) return false;
        if (!allocator.rawResize(bytes, alignment, size, ra)) return false;
        self.update(bytes.len, size);
        return true;
    }
    fn remap(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (!self.fits(bytes.len, size)) return null;
        const ptr = allocator.rawRemap(bytes, alignment, size, ra) orelse return null;
        self.update(bytes.len, size);
        return ptr;
    }
    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        allocator.rawFree(bytes, alignment, ra);
        self.update(bytes.len, 0);
    }
};

const Job = struct {
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    pull: union(enum) { single: transform.Pull, merge: merge.Pull },
    chunk: []u8,

    fn dispose(self: *Job, registry: *Views, a: std.mem.Allocator) void {
        if (self.pull == .merge) self.pull.merge.deinit();
        self.borrow.end();
        views.releaseSnapshot(registry, self.snapshot);
        a.free(self.chunk);
        a.destroy(self);
    }
};

const Stored = struct {
    id: u32,
    retained: bool,
    memory: Memory = .{},
    plan: ?transform.Plan = null,
    merge_plan: ?merge.Plan = null,
    relay_digest: ?[32]u8 = null,
    stage: ?Stage = null,
    planning: ?*SinglePlanning = null,
    job: ?*Job = null,
    report: []u8 = &.{},

    fn dispose(self: *Stored, registry: *Views) void {
        if (self.job) |job| job.dispose(registry, self.memory.interface());
        if (self.plan) |*plan| plan.deinit();
        if (self.merge_plan) |*plan| plan.deinit();
        if (self.planning) |stage| stage.dispose(registry, self.memory.interface());
        self.clearStage(registry);
        self.memory.interface().free(self.report);
        std.debug.assert(self.memory.live == 0);
        allocator.destroy(self);
    }

    fn clearStage(self: *Stored, registry: *Views) void {
        if (self.stage) |*stage| {
            stage.deinit(registry, self.memory.interface());
            self.memory.reserved = relay_buffers;
        }
        self.stage = null;
    }
};

const SinglePlanning = struct {
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    ids: []u64,
    planner: transform.Planner,

    fn dispose(self: *SinglePlanning, registry: *Views, a: std.mem.Allocator) void {
        self.planner.deinit();
        self.borrow.end();
        views.releaseSnapshot(registry, self.snapshot);
        a.free(self.ids);
        a.destroy(self);
    }
};

const Registry = struct {
    plans: std.ArrayList(*Stored) = .empty,
    conflict_report: ?*Stored = null,
    owner: *Views,
    donors: std.ArrayList(*Donor) = .empty,

    fn find(self: *Registry, id: u32) ?usize {
        for (self.plans.items, 0..) |item, i| if (item.id == id) return i;
        return null;
    }
    fn findDonor(self: *Registry, id: u32) ?usize {
        for (self.donors.items, 0..) |item, i| if (item.id == id) return i;
        return null;
    }
};

fn release(state: *EditState) void {
    const registry: *Registry = @ptrCast(@alignCast(state.transforms.?));
    for (registry.plans.items) |plan| plan.dispose(registry.owner);
    registry.plans.deinit(allocator);
    if (registry.conflict_report) |report| report.dispose(registry.owner);
    for (registry.donors.items) |donor| donor.dispose(registry.owner);
    registry.donors.deinit(allocator);
    allocator.destroy(registry);
}

fn ensureRegistry(model: *models.Model, nonce: u64) !*Registry {
    const owner = try views.ensureViews(model, nonce);
    const state = model.edit_abi.?;
    if (state.transforms) |ptr| return @ptrCast(@alignCast(ptr));
    const registry = try allocator.create(Registry);
    registry.* = .{ .owner = owner };
    state.transforms = registry;
    state.transform_release = release;
    return registry;
}

fn acquire(model: *models.Model, owner: *Views, view_id: u32, expected: ?pin.Stamp) !*pin.Snapshot {
    if (view_id != 0) {
        const index = owner.find(view_id) orelse return error.UnknownView;
        const view = owner.handles.items[index].snapshot;
        if (expected) |stamp| try pin.checkExpected(view.stamp, stamp);
        view.retain();
        return view;
    }
    owner.registry.dropStale(views.host(model, owner).stamp());
    return pin.acquire(views.host(model, owner), expected);
}

fn failure(err: anyerror) i32 {
    const status: types.Status = switch (err) {
        error.InvalidArgument, error.InvalidChunkSize, error.OpaqueEntityNotEditable => .invalid_argument,
        error.UnknownTransform, error.UnknownView => .invalid_handle,
        error.OutOfMemory, error.ResourceLimit, error.PinCapacity => .out_of_memory,
        else => .invalid_state,
    };
    return mem.fail(status, "transform: {s}", .{@errorName(err)});
}

const Response = extern struct { span: types.Span, id: u32 = 0 };
const PlanRequest = extern struct {
    version: u32,
    operation: u32,
    flags: u32,
    products: u32,
    branches: u32,
    expected: u32,
    owner: u64,
    revision: u64,
    storage: u64,
};
const PlanInput = struct { request: transform.Request, expected: ?pin.Stamp, ids: []u64 };

fn decode(bytes: []const u8, memory: *Memory) !PlanInput {
    if (bytes.len < @sizeOf(PlanRequest)) return error.InvalidArgument;
    const head: *align(1) const PlanRequest = @ptrCast(bytes.ptr);
    if (head.expected > 1) return error.InvalidArgument;
    const expected: ?pin.Stamp = if (head.expected == 1) .{ .owner = head.owner, .revision = head.revision, .storage = head.storage } else null;
    var payload = bytes[@sizeOf(PlanRequest)..];
    if (head.version == 2 and payload.len >= 4) {
        memory.budget = try readBudget(payload[0..4]);
        payload = payload[4..];
    } else if (head.version != 1) return error.InvalidArgument;
    const count = @as(u64, head.products) + head.branches;
    if (count * 8 != payload.len) return error.InvalidArgument;
    if (head.operation == 2 and count == 0 and head.flags > 0 and head.flags <= 3)
        return .{ .request = .{ .strip = @bitCast(head.flags) }, .expected = expected, .ids = &.{} };
    if (head.operation != 1 or head.flags != 0) return error.InvalidArgument;
    const a = memory.interface();
    const ids = try a.alloc(u64, @intCast(count));
    errdefer a.free(ids);
    for (ids, 0..) |*id, i| {
        id.* = std.mem.readInt(u64, payload[i * 8 ..][0..8], .little);
        if (id.* == 0) return error.InvalidArgument;
    }
    return .{ .request = .{ .extract = .{ .products = ids[0..head.products], .spatial_branches = ids[head.products..] } }, .expected = expected, .ids = ids };
}

pub export fn slopifc_wasm_edit_transform_plan(handle: u32, view_id: u32, nonce: u64, input: [*]const u8, len: u32, out: *align(1) Response) i32 {
    if (mem.validateOutput(Response, out, "invalid transform response")) |status| return status;
    if (!mem.validSlice(u8, input, len)) return failure(error.InvalidArgument);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |model| model,
    };
    out.* = planImpl(model, view_id, nonce, input[0..len]) catch |err| return failure(err);
    return types.ok;
}

fn planImpl(model: *models.Model, view_id: u32, nonce: u64, input: []const u8) !Response {
    const registry = try ensureRegistry(model, nonce);
    const stored = try beginSingle(model, registry, view_id, input);
    errdefer registry.plans.swapRemove(registry.find(stored.id).?).dispose(registry.owner);
    return try stepSingle(registry, stored, std.math.maxInt(usize));
}

fn beginSingle(model: *models.Model, registry: *Registry, view_id: u32, input: []const u8) !*Stored {
    edit_memory.last_request = 0;
    if (registry.conflict_report) |report| report.dispose(registry.owner);
    registry.conflict_report = null;
    if (registry.plans.items.len >= max_plans or next_id == std.math.maxInt(u32)) return error.ResourceLimit;
    const stored = try allocator.create(Stored);
    stored.* = .{ .id = next_id, .retained = view_id != 0 };
    errdefer stored.dispose(registry.owner);
    const a = stored.memory.interface();
    const decoded = decode(input, &stored.memory) catch |err| return stored.memory.classify(err);
    errdefer a.free(decoded.ids);
    const snapshot = try acquire(model, registry.owner, view_id, decoded.expected);
    errdefer views.releaseSnapshot(registry.owner, snapshot);
    const stage = a.create(SinglePlanning) catch |err| return stored.memory.classify(err);
    errdefer a.destroy(stage);
    stage.snapshot = snapshot;
    stage.ids = decoded.ids;
    stage.borrow = try pin.Borrow.begin(snapshot);
    errdefer stage.borrow.end();
    stage.planner.init(a, &stage.borrow, decoded.request, .{}) catch |err| return stored.memory.classify(err);
    errdefer stage.planner.deinit();
    try registry.plans.append(allocator, stored);
    stored.planning = stage;
    next_id += 1;
    return stored;
}

fn stepSingle(registry: *Registry, stored: *Stored, quota: usize) !Response {
    stored.memory.refused = false;
    return advanceSingle(registry, stored, quota) catch |err| return stored.memory.classify(err);
}

fn advanceSingle(registry: *Registry, stored: *Stored, quota: usize) !Response {
    const stage = stored.planning orelse return error.NoActiveTransform;
    if (!try stage.planner.step(quota)) return .{ .id = stored.id, .span = empty.span };
    const pin_bytes = stage.snapshot.bytes;
    stored.plan = stage.planner.take();
    stage.dispose(registry.owner, stored.memory.interface());
    stored.planning = null;
    const plan = &stored.plan.?;
    const preview = plan.expansionPage(0, 64);
    const omission_preview = plan.omissionPage(0, 64);
    stored.report = try std.json.Stringify.valueAlloc(stored.memory.interface(), .{
        .stamp = plan.stamp,
        .summary = plan.summary,
        .expansions = preview,
        .expansions_truncated = plan.conflict != null and preview.len < plan.expansions.items.len,
        .omissions = omission_preview,
        .omissions_truncated = plan.conflict != null and omission_preview.len < plan.omissions.items.len,
        .conflict = plan.conflict,
        .scratch_peak = stored.memory.peak,
        .pin_bytes = pin_bytes,
    }, .{ .emit_nonportable_numbers_as_strings = true });
    if (plan.conflict != null) {
        plan.deinit();
        stored.plan = null;
        // The response borrows the report until the caller copies it.
        if (registry.conflict_report) |report| report.dispose(registry.owner);
        _ = registry.plans.swapRemove(registry.find(stored.id).?);
        registry.conflict_report = stored;
        return .{ .span = types.Span.of(stored.report) };
    }
    return .{ .span = types.Span.of(stored.report), .id = stored.id };
}

fn start(model: *models.Model, registry: *Registry, stored: *Stored, view_id: u32, bytes: u32) !void {
    if (stored.job != null or stored.planning != null) return error.TransformActive;
    if (stored.retained != (view_id != 0)) return error.InvalidArgument;
    if (bytes == 0 or bytes > max_chunk) return error.InvalidChunkSize;
    const snapshot = if (stored.merge_plan != null)
        (if (stored.stage) |*stage| stage.snapshot orelse return error.NoActiveTransform else return error.NoActiveTransform)
    else
        try acquire(model, registry.owner, view_id, stored.plan.?.stamp);
    if (stored.merge_plan != null) snapshot.retain();
    errdefer views.releaseSnapshot(registry.owner, snapshot);
    const a = stored.memory.interface();
    const job = try a.create(Job);
    errdefer a.destroy(job);
    job.snapshot = snapshot;
    job.borrow = try pin.Borrow.begin(snapshot);
    errdefer job.borrow.end();
    if (stored.merge_plan) |*plan| {
        const stage = &stored.stage.?;
        try stage.checkComplete();
        if (!std.mem.eql(u8, &stage.hash.finalResult(), &stored.relay_digest.?)) return error.TransformIncomplete;
        job.pull = .{ .merge = try merge.Pull.init(plan, &job.borrow, .{ .relay = &stage.relay }, .{}) };
    } else {
        job.pull = .{ .single = try transform.Pull.init(&stored.plan.?, &job.borrow, .{}) };
    }
    errdefer if (job.pull == .merge) job.pull.merge.deinit();
    const length = if (stored.merge_plan) |*plan| plan.summary.output_bytes else stored.plan.?.summary.output_bytes;
    job.chunk = try a.alloc(u8, @min(bytes, length));
    stored.job = job;
}

const Operation = enum(u32) { start = 1, next, accept, finish, cancel, release, expansions, mappings, guid_changes, omissions };
pub export fn slopifc_wasm_edit_transform_control(handle: u32, id: u32, operation: u32, view_id: u32, bytes: u32, out: *align(1) Response) i32 {
    if (mem.validateOutput(Response, out, "invalid transform response")) |status| return status;
    const op = std.enums.fromInt(Operation, operation) orelse return failure(error.InvalidArgument);
    const model = switch (models.requireModel(handle, &.{ .open, .editing, .preparing, .sealed })) {
        .status => |status| return status,
        .model => |model| model,
    };
    const state = model.edit_abi orelse return failure(error.UnknownTransform);
    const registry: *Registry = @ptrCast(@alignCast(state.transforms orelse return failure(error.UnknownTransform)));
    const index = registry.find(id) orelse return failure(error.UnknownTransform);
    const memory = &registry.plans.items[index].memory;
    memory.refused = false;
    out.* = control(model, registry, index, op, view_id, bytes) catch |err| return failure(memory.classify(err));
    return types.ok;
}

fn control(model: *models.Model, registry: *Registry, index: usize, op: Operation, view_id: u32, bytes: u32) !Response {
    const item = registry.plans.items[index];
    const a = item.memory.interface();
    switch (op) {
        .start => try start(model, registry, item, view_id, bytes),
        .next => {
            const job = item.job orelse return error.NoActiveTransform;
            const chunk = (try switch (job.pull) {
                inline else => |*pull| pull.next(job.chunk),
            }) orelse "";
            return .{ .span = types.Span.of(chunk) };
        },
        .accept => switch ((item.job orelse return error.NoActiveTransform).pull) {
            inline else => |*pull| try pull.accept(),
        },
        .finish => {
            const job = item.job orelse return error.NoActiveTransform;
            const pin_bytes = if (item.stage) |*stage| stage.pin_bytes else job.snapshot.bytes;
            const result = try switch (job.pull) {
                inline else => |*pull| pull.result(),
            };
            job.dispose(registry.owner, a);
            item.job = null;
            item.clearStage(registry.owner);
            a.free(item.report);
            item.report = &.{};
            item.report = try std.json.Stringify.valueAlloc(a, .{
                .emitted_bytes = result.emitted_bytes,
                .digest = std.fmt.bytesToHex(result.digest, .lower),
                .digest_algorithm = transform.Result.digest_algorithm,
                .scratch_peak = item.memory.peak + if (item.merge_plan != null) relay_buffers else 0,
                .pin_bytes = pin_bytes,
            }, .{ .emit_nonportable_numbers_as_strings = true });
            return .{ .span = types.Span.of(item.report) };
        },
        .cancel => {
            if (item.job) |job| {
                job.dispose(registry.owner, a);
                item.job = null;
            }
            item.clearStage(registry.owner);
        },
        .release => registry.plans.swapRemove(index).dispose(registry.owner),
        .expansions, .mappings, .guid_changes, .omissions => {
            if (bytes == 0 or bytes > 256) return error.InvalidArgument;
            a.free(item.report);
            item.report = &.{};
            const json_options: std.json.Stringify.Options = .{ .emit_nonportable_numbers_as_strings = true };
            item.report = switch (op) {
                .expansions => try std.json.Stringify.valueAlloc(a, if (item.plan) |*plan| plan.expansionPage(view_id, bytes) else &.{}, json_options),
                .omissions => try std.json.Stringify.valueAlloc(a, if (item.plan) |*plan| plan.omissionPage(view_id, bytes) else &.{}, json_options),
                .mappings => try std.json.Stringify.valueAlloc(a, if (item.merge_plan) |*plan| plan.mappingPage(view_id, bytes) else &.{}, json_options),
                .guid_changes => guid: {
                    const list = if (item.merge_plan) |*plan| plan.guid_changes.items else &.{};
                    const offset = @min(view_id, list.len);
                    break :guid try std.json.Stringify.valueAlloc(a, list[offset..][0..@min(bytes, list.len - offset)], json_options);
                },
                else => unreachable,
            };
            return .{ .span = types.Span.of(item.report) };
        },
    }
    return .{ .span = .{ .ptr = 0, .len = 0 } };
}

const empty = Response{ .span = .{ .ptr = 0, .len = 0 } };
const Hash = std.crypto.hash.blake2.Blake2s256;

const Donor = struct {
    id: u32,
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    rows: pin.Rows,
    page: []u8,
    report: []u8 = &.{},
    remaining: []const u8 = &.{},
    closed_references: bool = true,

    fn dispose(self: *Donor, owner: *Views) void {
        self.borrow.end();
        views.releaseSnapshot(owner, self.snapshot);
        allocator.free(self.page);
        allocator.free(self.report);
        allocator.destroy(self);
    }

    fn next(self: *Donor) ![]const u8 {
        try self.borrow.check();
        var used: usize = 0;
        while (used < self.page.len) {
            if (self.remaining.len == 0) {
                if (self.page.len - used <= 4) break;
                const row = (try self.rows.next()) orelse break;
                self.remaining = try self.borrow.statement(row);
                if (self.closed_references) self.closed_references = self.checkReferences(self.remaining);
                std.mem.writeInt(u32, self.page[used..][0..4], @intCast(self.remaining.len), .little);
                used += 4;
            }
            const copy = @min(self.remaining.len, self.page.len - used);
            @memcpy(self.page[used..][0..copy], self.remaining[0..copy]);
            self.remaining = self.remaining[copy..];
            used += copy;
        }
        return self.page[0..used];
    }

    fn checkReferences(self: *Donor, row: []const u8) bool {
        var refs = Scanner.init(row);
        while (refs.nextChecked() catch return false) |id| {
            if (self.borrow.byId(id) == null) return false;
        }
        return true;
    }
};

const Stage = struct {
    snapshot: ?*pin.Snapshot,
    relay: merge.Relay,
    rows: u32,
    pin_bytes: u64,
    pending: []u8 = &.{},
    written: usize = 0,
    hash: Hash = .init(.{}),
    request: merge.Request,
    planning: ?*PairPlanning = null,

    fn deinit(self: *Stage, owner: *Views, a: std.mem.Allocator) void {
        if (self.planning) |work| work.dispose(a);
        self.relay.deinit(a);
        a.free(self.pending);
        if (self.snapshot) |snapshot| views.releaseSnapshot(owner, snapshot);
    }

    fn add(self: *Stage, a: std.mem.Allocator, page_bytes: []const u8) !void {
        if (page_bytes.len == 0 or page_bytes.len > max_chunk) return error.InvalidArgument;
        self.hash.update(page_bytes);
        var bytes = page_bytes;
        while (bytes.len != 0) {
            if (self.pending.len == 0) {
                if (self.relay.records.items.len >= self.rows or bytes.len <= 4) return error.InvalidArgument;
                const length = std.mem.readInt(u32, bytes[0..4], .little);
                if (length == 0) return error.InvalidArgument;
                self.pending = try a.alloc(u8, length);
                self.written = 0;
                bytes = bytes[4..];
            }
            const count = @min(bytes.len, self.pending.len - self.written);
            @memcpy(self.pending[self.written..][0..count], bytes[0..count]);
            self.written += count;
            bytes = bytes[count..];
            if (self.written == self.pending.len) {
                try self.relay.add(a, self.pending);
                self.pending = &.{};
            }
        }
    }

    fn checkComplete(self: *const Stage) !void {
        if (self.pending.len != 0 or self.relay.records.items.len != self.rows) return error.TransformIncomplete;
    }
};

const PairPlanning = struct {
    borrow: pin.Borrow,
    planner: merge.Planner,

    fn create(stage: *Stage, a: std.mem.Allocator) !*PairPlanning {
        const work = try a.create(PairPlanning);
        errdefer a.destroy(work);
        work.borrow = try pin.Borrow.begin(stage.snapshot.?);
        errdefer work.borrow.end();
        try work.planner.init(a, &work.borrow, .{ .relay = &stage.relay }, stage.request, .{});
        return work;
    }

    fn dispose(self: *PairPlanning, a: std.mem.Allocator) void {
        self.planner.deinit();
        self.borrow.end();
        a.destroy(self);
    }
};

const RelayOperation = enum(u32) { donor_open = 1, donor_next, donor_check, donor_close, target_open, target_add, target_plan, single_open, single_step };
pub export fn slopifc_wasm_edit_transform_relay(handle: u32, id: u32, operation: u32, view_id: u32, nonce: u64, input: [*]const u8, len: u32, out: *align(1) Response) i32 {
    if (mem.validateOutput(Response, out, "invalid transform relay response")) |status| return status;
    if (!mem.validSlice(u8, input, len)) return failure(error.InvalidArgument);
    const op = std.enums.fromInt(RelayOperation, operation) orelse return failure(error.InvalidArgument);
    const model = switch (models.requireModel(handle, &.{ .open, .editing })) {
        .status => |status| return status,
        .model => |model| model,
    };
    const registry = ensureRegistry(model, nonce) catch |err| return failure(err);
    out.* = relayControl(model, registry, id, op, view_id, input[0..len]) catch |err| return failure(err);
    return types.ok;
}

fn readStamp(bytes: *const [24]u8) pin.Stamp {
    return .{
        .owner = std.mem.readInt(u64, bytes[0..8], .little),
        .revision = std.mem.readInt(u64, bytes[8..16], .little),
        .storage = std.mem.readInt(u64, bytes[16..24], .little),
    };
}

fn openDonor(model: *models.Model, registry: *Registry, view_id: u32, input: []const u8) !Response {
    // Optional little-endian budget follows the legacy empty or stamped request.
    const budget = switch (input.len) {
        0, 24 => default_budget,
        4, 28 => try readBudget(input[input.len - 4 ..][0..4]),
        else => return error.InvalidArgument,
    };
    if (budget < relay_buffers) return error.MemoryLimit;
    if (registry.donors.items.len >= max_plans or next_id == std.math.maxInt(u32)) return error.ResourceLimit;
    const snapshot = try acquire(model, registry.owner, view_id, if (input.len < 24) null else readStamp(input[0..24]));
    errdefer views.releaseSnapshot(registry.owner, snapshot);
    if (snapshot.bytes > budget - relay_buffers) return error.MemoryLimit;
    const donor = try allocator.create(Donor);
    errdefer allocator.destroy(donor);
    donor.* = .{
        .id = next_id,
        .snapshot = snapshot,
        .borrow = try pin.Borrow.begin(snapshot),
        .rows = undefined,
        .page = &.{},
    };
    errdefer donor.borrow.end();
    if (!donor.borrow.reader().editBase().schemaBound()) return error.UnsupportedSchema;
    donor.rows = donor.borrow.rows();
    donor.page = try allocator.alloc(u8, max_chunk);
    errdefer allocator.free(donor.page);
    donor.report = try std.json.Stringify.valueAlloc(allocator, .{
        .stamp = snapshot.stamp,
        .schema = @backingInt(donor.borrow.schema()),
        .bom = donor.borrow.encoding().utf8_bom,
        .rows = donor.borrow.count(),
        .pin_bytes = snapshot.bytes,
    }, .{ .emit_nonportable_numbers_as_strings = true });
    errdefer allocator.free(donor.report);
    try registry.donors.append(allocator, donor);
    next_id += 1;
    return .{ .id = donor.id, .span = types.Span.of(donor.report) };
}

fn openTarget(model: *models.Model, registry: *Registry, id: u32, view_id: u32, input: []const u8) !Response {
    const budget = switch (input.len) {
        80 => default_budget,
        84 => try readBudget(input[80..84]),
        else => return error.InvalidArgument,
    };
    if (budget < relay_buffers) return error.MemoryLimit;
    const schema = std.enums.fromInt(Schema, input[48]) orelse return error.InvalidArgument;
    const flags = input[50];
    if (input[49] > 1 or flags > 7 or flags & 3 == 2 or input[51] > 1) return error.InvalidArgument;
    const donor_stamp = readStamp(input[24..48]);
    const rows = std.mem.readInt(u32, input[52..56], .little);
    const existing = if (id == 0) null else registry.plans.items[registry.find(id) orelse return error.UnknownTransform];
    const expected = if (existing) |item| blk: {
        if (item.job != null or item.stage != null) return error.TransformActive;
        if (item.retained != (view_id != 0) or item.memory.budget != budget) return error.InvalidArgument;
        const plan = &(item.merge_plan orelse return error.UnknownTransform);
        try pin.checkExpected(donor_stamp, plan.donor_stamp);
        break :blk plan.stamp;
    } else if (input[51] != 0) readStamp(input[0..24]) else null;
    const snapshot = try acquire(model, registry.owner, view_id, expected);
    errdefer views.releaseSnapshot(registry.owner, snapshot);
    if (snapshot.stamp.owner == donor_stamp.owner) return error.WrongOwner;
    const pin_bytes = snapshot.bytes +| std.mem.readInt(u64, input[72..80], .little);
    if (pin_bytes > budget - relay_buffers) return error.MemoryLimit;
    const reserved = relay_buffers + @as(usize, @intCast(pin_bytes));
    if (existing) |held| if (held.memory.live > budget - reserved) return error.MemoryLimit;
    const item = existing orelse blk: {
        if (registry.plans.items.len >= max_plans or next_id == std.math.maxInt(u32)) return error.ResourceLimit;
        const created = try allocator.create(Stored);
        errdefer allocator.destroy(created);
        created.* = .{ .id = next_id, .retained = view_id != 0, .memory = .{ .budget = budget } };
        try registry.plans.append(allocator, created);
        next_id += 1;
        break :blk created;
    };
    item.memory.reserved = reserved;
    item.stage = .{
        .snapshot = snapshot,
        .relay = .{ .stamp = donor_stamp, .schema = schema, .bom = input[49] != 0 },
        .rows = rows,
        .pin_bytes = pin_bytes,
        .request = .{
            .regenerate_donor_conflicts = flags & 1 != 0,
            .join_spaces_and_zones = flags & 4 != 0,
            .entropy = if (flags & 2 != 0) input[56..72].* else null,
        },
    };
    return .{ .id = item.id, .span = empty.span };
}

fn finishPlan(item: *Stored, registry: *Registry) !Response {
    if (item.merge_plan != null) return error.TransformActive;
    const stage = if (item.stage) |*held| held else return error.NoActiveTransform;
    try stage.checkComplete();
    const a = item.memory.interface();
    if (stage.planning == null) stage.planning = try PairPlanning.create(stage, a);
    const work = stage.planning.?;
    if (!try work.planner.step(64 << 10)) return .{ .id = item.id, .span = empty.span };
    item.merge_plan = work.planner.take();
    work.dispose(a);
    stage.planning = null;
    item.relay_digest = stage.hash.finalResult();
    const plan = &item.merge_plan.?;
    item.report = try std.json.Stringify.valueAlloc(a, .{
        .stamp = plan.stamp,
        .donor_stamp = plan.donor_stamp,
        .summary = plan.summary,
        .conflict = plan.conflict,
        .conflict_side = if (plan.conflict != null) plan.conflict_side else null,
        .conflict_holder_side = plan.conflict_holder_side,
        .mapping_count = plan.mappings.items.len,
        .guid_change_count = plan.guid_changes.items.len,
        .expansions = @as([]const transform.Expansion, &.{}),
        .omissions = @as([]const transform.Omission, &.{}),
        .scratch_peak = item.memory.peak + relay_buffers,
        .pin_bytes = stage.pin_bytes,
    }, .{ .emit_nonportable_numbers_as_strings = true });
    item.clearStage(registry.owner);
    return .{ .id = item.id, .span = types.Span.of(item.report) };
}

fn relayControl(model: *models.Model, registry: *Registry, id: u32, op: RelayOperation, view_id: u32, input: []const u8) !Response {
    switch (op) {
        .single_open => return .{ .id = (try beginSingle(model, registry, view_id, input)).id, .span = empty.span },
        .single_step => {
            const item = registry.plans.items[registry.find(id) orelse return error.UnknownTransform];
            return stepSingle(registry, item, 64 << 10);
        },
        .donor_open => return openDonor(model, registry, view_id, input),
        .donor_next, .donor_check, .donor_close => {
            const index = registry.findDonor(id) orelse return error.UnknownTransform;
            const donor = registry.donors.items[index];
            switch (op) {
                .donor_next => return .{ .span = types.Span.of(try donor.next()) },
                .donor_check => {
                    try donor.borrow.check();
                    if (input.len == 0 and !donor.closed_references) return error.TransformConflict;
                },
                .donor_close => registry.donors.swapRemove(index).dispose(registry.owner),
                else => unreachable,
            }
        },
        .target_open => return openTarget(model, registry, id, view_id, input),
        .target_add, .target_plan => {
            const item = registry.plans.items[registry.find(id) orelse return error.UnknownTransform];
            if (item.job != null) return error.TransformActive;
            item.memory.refused = false;
            if (op == .target_plan) return finishPlan(item, registry) catch |err| return item.memory.classify(err);
            const stage = if (item.stage) |*held| held else return error.NoActiveTransform;
            if (stage.planning != null) return error.TransformActive;
            stage.add(item.memory.interface(), input) catch |err| return item.memory.classify(err);
        },
    }
    return empty;
}
