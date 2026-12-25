//! Read-only transforms over current or retained native edit endpoints.
const std = @import("std");
const session = @import("native_edit_session.zig");
const abi = @import("native_edit_abi.zig");
const views = @import("native_edit_view.zig");
const fs = @import("native_edit_fs.zig");
pub const core = @import("edit/transform.zig");
pub const merge = @import("edit/merge.zig");
const pins = session.pins;
const a = session.a;
const Cancellation = session.Cancellation;
const Allocator = std.mem.Allocator;

pub const feature_bit: u64 = 1 << 31;
pub const reason_entries = .{
    .{ "TransformConflict", abi.Status.transform_conflict },
    .{ "TransformIncomplete", abi.Status.transform_incomplete },
    .{ "SinkFailed", abi.Status.transform_incomplete },
};

pub const Request = union(enum) { single: core.Request, merge: merge.Request };

pub const Plan = struct {
    data: union(enum) { single: core.Plan, merge: merge.Plan },
    retained: bool,
    donor_retained: bool,

    pub fn deinit(self: *Plan) void {
        switch (self.data) {
            inline else => |*plan| plan.deinit(),
        }
    }
    pub fn stamp(self: *const Plan) pins.Stamp {
        return switch (self.data) {
            inline else => |plan| plan.stamp,
        };
    }
    pub fn summary(self: *const Plan) core.Summary {
        return switch (self.data) {
            inline else => |plan| plan.summary,
        };
    }
    pub fn conflict(self: *const Plan) ?core.Conflict {
        return switch (self.data) {
            inline else => |plan| plan.conflict,
        };
    }
    pub fn policy(self: *const Plan) core.Policy {
        return switch (self.data) {
            .single => |plan| plan.policy,
            .merge => |plan| .{ .merge = .{ .regenerate_donor_conflicts = plan.regenerate_donor_conflicts } },
        };
    }
    pub fn report(self: *const Plan, out: *std.Io.Writer, offset: u32, limit: u32) !void {
        const single = if (self.data == .single) &self.data.single else null;
        const pair = if (self.data == .merge) &self.data.merge else null;
        try std.json.Stringify.value(.{
            .stamp = self.stamp(),
            .donor_stamp = if (pair) |plan| plan.donor_stamp else null,
            .policy = self.policy(),
            .summary = self.summary(),
            .conflict = self.conflict(),
            .conflict_side = if (pair) |plan| if (plan.conflict != null) plan.conflict_side else null else null,
            .conflict_holder_side = if (pair) |plan| plan.conflict_holder_side else null,
            .expansions = if (single) |plan| plan.expansionPage(offset, limit) else &.{},
            .expansion_count = if (single) |plan| plan.expansions.items.len else 0,
            .omissions = if (single) |plan| plan.omissionPage(offset, limit) else &.{},
            .omission_count = if (single) |plan| plan.omissions.items.len else 0,
            .mappings = if (pair) |plan| plan.mappingPage(offset, limit) else &.{},
            .mapping_count = if (pair) |plan| plan.mappings.items.len else 0,
            .guid_changes = if (pair) |plan| page(merge.GuidChange, plan.guid_changes.items, offset, limit) else &.{},
            .guid_change_count = if (pair) |plan| plan.guid_changes.items.len else 0,
        }, .{ .emit_nonportable_numbers_as_strings = true }, out);
    }
};

pub fn page(comptime T: type, items: []const T, offset: u32, limit: u32) []const T {
    const start = @min(offset, items.len);
    return items[start..][0..@min(limit, items.len - start)];
}

fn acquire(input: session.PinRequest, donor: ?session.PinRequest) ![2]?session.Pin {
    if (donor) |other| {
        if (input.owner() == other.owner()) return error.WrongOwner;
        const pair = try session.acquirePair(input, other);
        return .{ pair[0], pair[1] };
    }
    return .{ try input.acquire(), null };
}

fn options(token: ?*const Cancellation) core.Options {
    return .{ .cancellation = if (token) |c| c.asPoller() else null };
}

pub fn createPlan(a_: Allocator, input: session.PinRequest, donor: ?session.PinRequest, req: Request, token: ?*const Cancellation) !Plan {
    if ((req == .merge) != (donor != null)) return error.InvalidArgument;
    try Cancellation.check(token);
    const handles = try acquire(input, donor);
    defer for (handles) |handle| if (handle) |held| held.release();
    var target = try handles[0].?.borrow();
    defer target.end();
    return .{
        .retained = input != .current,
        .donor_retained = if (donor) |other| other != .current else false,
        .data = switch (req) {
            .single => |single| .{ .single = try core.planTransform(a_, &target, single, options(token)) },
            .merge => |request| pair: {
                var borrowed = try handles[1].?.borrow();
                defer borrowed.end();
                break :pair .{ .merge = try merge.planMerge(a_, &target, .{ .pinned = &borrowed }, request, options(token)) };
            },
        },
    };
}

fn expect(input: session.PinRequest, expected: pins.Stamp, retained: bool) !session.PinRequest {
    if (retained != (input != .current)) return error.InvalidArgument;
    return switch (input) {
        inline .current, .saved, .named => |selection, tag| blk: {
            if (selection.expected) |stamp| try pins.checkExpected(stamp, expected);
            var request = selection;
            request.expected = expected;
            break :blk @unionInit(session.PinRequest, @tagName(tag), request);
        },
        .retained => |held| blk: {
            try pins.checkExpected(held.stamp(), expected);
            break :blk input;
        },
        .revision => |point| blk: {
            try pins.checkExpected(point.stamp, expected);
            break :blk input;
        },
        .opened => input,
    };
}

const Pull = union(enum) {
    single: core.Pull,
    merge: merge.Pull,

    fn next(self: *Pull, bytes: []u8) !?[]const u8 {
        return switch (self.*) {
            inline else => |*p| p.next(bytes),
        };
    }
    fn accept(self: *Pull) !void {
        return switch (self.*) {
            inline else => |*p| p.accept(),
        };
    }
    fn result(self: *const Pull) !core.Result {
        return switch (self.*) {
            inline else => |*p| p.result(),
        };
    }
};

const Borrows = struct {
    target: pins.Borrow = undefined,
    donor: pins.Borrow = undefined,
    handles: [2]?session.Pin,

    fn begin(self: *Borrows) !void {
        self.target = try self.handles[0].?.borrow();
        errdefer self.target.end();
        if (self.handles[1]) |held| self.donor = try held.borrow();
    }
    fn end(self: *Borrows) void {
        if (self.handles[1] != null) self.donor.end();
        self.target.end();
    }
};

pub const Sink = struct {
    context: ?*anyopaque,
    consume: *const fn (?*anyopaque, []const u8) anyerror!void,
};

/// No owner lock or borrow is held during a sink callback. The two pins
/// keep the cursor's storage alive and each resumed call checks revocation.
pub fn write(a_: Allocator, p: *const Plan, input: session.PinRequest, donor: ?session.PinRequest, token: ?*const Cancellation, chunk_size: usize, sink: Sink, incomplete: *bool) !core.Result {
    incomplete.* = false;
    if ((p.data == .merge) != (donor != null) or chunk_size == 0 or chunk_size > session.max_chunk)
        return error.InvalidArgument;
    try Cancellation.check(token);
    if (p.conflict() != null) return error.TransformConflict;
    const handles = try acquire(
        try expect(input, p.stamp(), p.retained),
        if (donor) |other| try expect(other, p.data.merge.donor_stamp, p.donor_retained) else null,
    );
    defer for (handles) |handle| if (handle) |held| held.release();
    const buffer = try a_.alloc(u8, @min(chunk_size, p.summary().output_bytes));
    defer a_.free(buffer);
    var borrows: Borrows = .{ .handles = handles };
    var pull: Pull = start: {
        try borrows.begin();
        defer borrows.end();
        break :start switch (p.data) {
            .single => |*single| .{ .single = try core.Pull.init(single, &borrows.target, options(token)) },
            .merge => |*pair| .{ .merge = try merge.Pull.init(pair, &borrows.target, .{ .pinned = &borrows.donor }, options(token)) },
        };
    };
    defer if (pull == .merge) pull.merge.deinit();
    while (true) {
        const bytes = next: {
            try borrows.begin();
            defer borrows.end();
            break :next try pull.next(buffer);
        } orelse break;
        incomplete.* = true;
        try sink.consume(sink.context, bytes);
        try borrows.begin();
        defer borrows.end();
        try pull.accept();
    }
    try borrows.begin();
    defer borrows.end();
    const result = try pull.result();
    incomplete.* = false;
    return result;
}

/// Install a finished transform with the filesystem adapter used by edit
/// publication. The separate destination is created exclusively.
pub fn publish(a_: Allocator, p: *const Plan, input: session.PinRequest, donor: ?session.PinRequest, path: []const u8, chunk_size: usize) !core.Result {
    const name = try fs.capture(path);
    defer a.free(name);
    const dest = try fs.resolve(name);
    defer dest.deinit();
    var temp = try fs.Temporary.create(dest);
    defer temp.deinit(dest);
    var incomplete = false;
    const file = struct {
        fn consume(context: ?*anyopaque, bytes: []const u8) !void {
            const target: *std.Io.File = @ptrCast(@alignCast(context.?));
            try target.writeStreamingAll(session.io, bytes);
        }
    };
    const result = try write(a_, p, input, donor, null, chunk_size, .{ .context = &temp.file, .consume = file.consume }, &incomplete);
    try temp.file.sync(session.io);
    if ((try temp.file.stat(session.io)).size != result.emitted_bytes) return error.TransformIncomplete;
    var buffer: [64 * 1024]u8 = undefined;
    var verified: u64 = 0;
    var hash = std.crypto.hash.blake2.Blake2s256.init(.{});
    while (verified < result.emitted_bytes) {
        const bytes = buffer[0..@min(buffer.len, result.emitted_bytes - verified)];
        if (try temp.file.readPositionalAll(session.io, bytes, verified) != bytes.len) return error.TransformIncomplete;
        hash.update(bytes);
        verified += bytes.len;
    }
    if (!std.mem.eql(u8, &hash.finalResult(), &result.digest)) return error.TransformIncomplete;
    try temp.preparePermissions(dest, false);
    const check = try fs.resolve(name);
    defer check.deinit();
    if (!dest.sameKey(check)) return error.DestinationChanged;
    try temp.install(dest, false);
    return result;
}

pub const WireRequest = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(WireRequest),
    reserved: u64 = 0,
    operation: u32,
    flags: u32 = 0,
    products: ?[*]const u64 = null,
    product_count: u64 = 0,
    spatial_branches: ?[*]const u64 = null,
    spatial_branch_count: u64 = 0,
    entropy: [16]u8 = @splat(0),

    fn decode(self: WireRequest) !Request {
        if (self.abi_version != 1 or self.descriptor_size != @sizeOf(WireRequest) or self.reserved != 0)
            return error.InvalidArgument;
        const products = try abi.readSlice(u64, self.products, self.product_count);
        const branches = try abi.readSlice(u64, self.spatial_branches, self.spatial_branch_count);
        if (self.operation != 1 and (products.len != 0 or branches.len != 0)) return error.InvalidArgument;
        return switch (self.operation) {
            1 => if (self.flags == 0) .{ .single = .{ .extract = .{ .products = products, .spatial_branches = branches } } } else error.InvalidArgument,
            2 => if (self.flags > 0 and self.flags <= 3) .{ .single = .{ .strip = @bitCast(self.flags) } } else error.InvalidArgument,
            3 => if (self.flags <= 3 and self.flags != 2) .{ .merge = .{
                .regenerate_donor_conflicts = self.flags & 1 != 0,
                .entropy = if (self.flags & 2 != 0) self.entropy else null,
            } } else error.InvalidArgument,
            else => error.InvalidArgument,
        };
    }
};

pub const Receipt = extern struct {
    const Stamp = extern struct {
        owner: u64 = 0,
        revision: u64 = 0,
        storage: u64 = 0,

        fn encode(value: pins.Stamp) Stamp {
            return .{ .owner = value.owner, .revision = value.revision, .storage = value.storage };
        }
    };
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(Receipt),
    incomplete: u32 = 0,
    operation: u32 = 0,
    input: Stamp = .{},
    donor: Stamp = .{},
    emitted_bytes: u64 = 0,
    blake2s_256: [32]u8 = @splat(0),
};

pub export fn slopifc_native_edit_transform_plan(model: ?*session.Owner, selector: ?*const views.Selector, donor_model: ?*session.Owner, donor_selector: ?*const views.Selector, request: ?*const WireRequest, token: ?*Cancellation, out: ?*?*Plan, err_out: ?*?*abi.Error) abi.Status {
    abi.reset(err_out);
    const result = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    result.* = null;
    const wire = request orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (wire.abi_version != 1 or wire.descriptor_size != @sizeOf(WireRequest)) return abi.fail(err_out, error.InvalidArgument, .{});
    const req = wire.decode() catch |err| return abi.fail(err_out, err, .{});
    const primary = views.request(model, selector) catch |err| return abi.fail(err_out, err, .{});
    const donor = donorRequest(donor_model, donor_selector) catch |err| return abi.fail(err_out, err, .{});
    const owned = a.create(Plan) catch |err| return abi.fail(err_out, err, .{});
    owned.* = createPlan(a, primary, donor, req, token) catch |err| {
        a.destroy(owned);
        return abi.fail(err_out, err, .{});
    };
    result.* = owned;
    return .ok;
}

fn donorRequest(model: ?*session.Owner, selector: ?*const views.Selector) !?session.PinRequest {
    if (model == null and selector == null) return null;
    return try views.request(model, selector);
}

pub export fn slopifc_native_edit_transform_report(p: ?*const Plan, offset: u32, limit: u32, out: ?*?*session.Result, err_out: ?*?*abi.Error) abi.Status {
    abi.reset(err_out);
    const slot = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    slot.* = null;
    if (limit > 256) return abi.fail(err_out, error.InvalidArgument, .{});
    const input = p orelse return abi.fail(err_out, error.InvalidArgument, .{});
    slot.* = ownedReport(input, offset, limit) catch |err| return abi.fail(err_out, err, .{});
    return .ok;
}

fn ownedReport(p: *const Plan, offset: u32, limit: u32) !*session.Result {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    p.report(&output.writer, offset, limit) catch return error.OutOfMemory;
    const bytes = try output.toOwnedSlice();
    errdefer a.free(bytes);
    const result = try session.Result.create(7, 0);
    result.bytes = bytes;
    result.view.bytes = session.Bytes.from(bytes);
    return result;
}

const Callback = *const fn (?*anyopaque, [*]const u8, u64) callconv(.c) u32;
const CallbackContext = struct {
    callback: Callback,
    context: ?*anyopaque,
    fn consume(ctx: ?*anyopaque, bytes: []const u8) !void {
        const self: *CallbackContext = @ptrCast(@alignCast(ctx.?));
        if (self.callback(self.context, bytes.ptr, bytes.len) != 0) return error.SinkFailed;
    }
};

pub export fn slopifc_native_edit_transform_write(p: ?*const Plan, model: ?*session.Owner, selector: ?*const views.Selector, donor_model: ?*session.Owner, donor_selector: ?*const views.Selector, token: ?*Cancellation, chunk_size: u32, callback: ?Callback, context: ?*anyopaque, out: ?*Receipt, capacity: u32, err_out: ?*?*abi.Error) abi.Status {
    abi.reset(err_out);
    const result = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (capacity < @sizeOf(Receipt)) return abi.fail(err_out, error.InvalidArgument, .{});
    result.* = .{};
    const input = p orelse return abi.fail(err_out, error.InvalidArgument, .{});
    var sink: CallbackContext = .{ .callback = callback orelse return abi.fail(err_out, error.InvalidArgument, .{}), .context = context };
    const primary = views.request(model, selector) catch |err| return abi.fail(err_out, err, .{});
    const donor = donorRequest(donor_model, donor_selector) catch |err| return abi.fail(err_out, err, .{});
    Cancellation.retain(token);
    defer Cancellation.release(token);
    var incomplete = false;
    const receipt = write(a, input, primary, donor, token, chunk_size, .{ .context = &sink, .consume = CallbackContext.consume }, &incomplete) catch |err| {
        result.incomplete = @intFromBool(incomplete);
        return abi.fail(err_out, err, .{});
    };
    result.operation = switch (receipt.policy) {
        .extract => 1,
        .strip => 2,
        .merge => 3,
    };
    result.input = Receipt.Stamp.encode(receipt.input);
    if (receipt.donor) |stamp| result.donor = Receipt.Stamp.encode(stamp);
    result.emitted_bytes = receipt.emitted_bytes;
    result.blake2s_256 = receipt.digest;
    return .ok;
}

pub export fn slopifc_native_edit_transform_release(p: ?*Plan) void {
    if (p) |input| {
        input.deinit();
        a.destroy(input);
    }
}
