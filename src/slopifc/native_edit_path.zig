//! A FIFO turn covers installation, verification and the first acknowledgement.
const std = @import("std");
const session = @import("native_edit_session.zig");
const fs = @import("native_edit_fs.zig");
const a = session.a;
const io = session.io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const default_timeout_ms = 30_000;
const max_slot_verifiers = 8;
const max_verifiers = 64;

pub const Options = struct {
    expected: ?u64 = null,
    cancellation: ?*session.Cancellation = null,
    timeout_ms: u32 = default_timeout_ms,
    replace: bool = true,
    acknowledge: bool = true,
    destination: ?*const PathIdentity = null,
    current_digest: ?[32]u8 = null,
};

/// Stable publication results. Operation failures prior to installation use the
/// normal edit status. A successful installation always returns its receipt.
pub const Publication = enum(u32) {
    installed = 1,
    installed_not_acknowledged = 2,
    superseded = 3,
    current = 4,
    destination_unverified = 5,
};

pub const Timings = extern struct {
    produce_ns: u64 = 0,
    flush_ns: u64 = 0,
    queue_ns: u64 = 0,
    replace_ns: u64 = 0,
    verify_ns: u64 = 0,
    mark_ns: u64 = 0,
    slot_ns: u64 = 0,
    verified_bytes: u64 = 0,
};

pub const View = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(View),
    reserved: u64 = 0,
    publication: Publication = .installed,
    cause: u32 = 0,
    identity_strength: u32 = 0, // 1 = file ID, 2 = path and digest
    has_current_identity: u32 = 0,
    revision: u64 = 0,
    generation: u64 = 0,
    byte_count: u64 = 0,
    installed_identity: fs.Identity = .{},
    current_identity: fs.Identity = .{},
    resolved_path: session.Bytes = .{},
    sha256: [32]u8 = @splat(0),
    timings: Timings = .{},
};

pub const Outcome = struct {
    view: View,
    name: []u8,

    fn create(resolved_path: []const u8) !*Outcome {
        const result = try a.create(Outcome);
        errdefer a.destroy(result);
        const name = try a.dupe(u8, resolved_path);
        result.* = .{ .view = .{ .resolved_path = .from(name) }, .name = name };
        return result;
    }
    pub fn release(self: *Outcome) void {
        a.free(self.name);
        a.destroy(self);
    }
};

pub const IdentityView = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(IdentityView),
    reserved: u64 = 0,
    identity_strength: u32,
    exists: u32,
    parent_identity: fs.Identity,
    file_identity: fs.Identity,
    canonical_parent: session.Bytes,
    canonical_leaf: session.Bytes,
    resolved_path: session.Bytes,
};

pub const PathIdentity = struct {
    destination: fs.Destination,
    entry: ?Entry,

    pub fn capture(name: []const u8) !*PathIdentity {
        const input = try fs.capture(name);
        defer a.free(input);
        const dest = try fs.resolve(input);
        errdefer dest.deinit();
        const entry = try readEntry(dest, null, null);
        const identity = try a.create(PathIdentity);
        identity.* = .{ .destination = dest, .entry = entry };
        return identity;
    }

    pub fn view(self: *const PathIdentity) IdentityView {
        const dest = self.destination;
        return .{
            .identity_strength = if (dest.parent_id != null) 1 else 2,
            .exists = @intFromBool(self.entry != null),
            .parent_identity = dest.parent_id orelse .{},
            .file_identity = if (self.entry) |entry| entry.id orelse .{} else .{},
            .canonical_parent = .from(dest.key_parent_path),
            .canonical_leaf = .from(dest.key_leaf),
            .resolved_path = .from(dest.absolute),
        };
    }

    pub fn release(self: *PathIdentity) void {
        self.destination.deinit();
        a.destroy(self);
    }
};

const Entry = struct {
    id: ?fs.Identity,
    stat: std.Io.File.Stat,
};

fn unchanged(before: std.Io.File.Stat, after: std.Io.File.Stat) bool {
    return before.kind == after.kind and before.size == after.size and before.inode == after.inode and
        before.mtime.nanoseconds == after.mtime.nanoseconds and before.ctime.nanoseconds == after.ctime.nanoseconds;
}

fn readEntry(dest: fs.Destination, digest: ?[32]u8, check: ?Check) !?Entry {
    const before_open = dest.parent.statFile(io, dest.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (before_open.kind != .file) return error.DestinationChanged;
    const file = try dest.open();
    defer file.close(io);
    const id = try fs.captureFileIdentity(file, dest.parent_id != null);
    const before = try file.stat(io);
    if (!unchanged(before_open, before)) return error.DestinationChanged;
    if (digest) |expected| {
        var sha: Sha256 = .init(.{});
        var block: [64 * 1024]u8 = undefined;
        var remaining = before.size;
        while (remaining > 0) {
            try check.?.run();
            const count = file.readStreaming(io, &.{block[0..@min(block.len, remaining)]}) catch |err| switch (err) {
                error.EndOfStream => return error.DestinationContentChanged,
                else => return err,
            };
            if (count == 0) return error.DestinationContentChanged;
            sha.update(block[0..count]);
            remaining -= count;
        }
        if (!std.mem.eql(u8, &sha.finalResult(), &expected)) return error.DestinationContentChanged;
        if (!unchanged(before, try file.stat(io))) return error.DestinationContentChanged;
    }
    return .{ .id = id, .stat = before };
}

fn sameEntry(expected: ?Entry, actual: ?Entry) bool {
    const entry = expected orelse return actual == null;
    const other = actual orelse return false;
    const id = entry.id orelse return other.id == null;
    return if (other.id) |current| id.eql(current) else false;
}

fn checkDestination(input: []const u8, rechecked: fs.Destination, options: Options, check: Check) !bool {
    if (options.destination == null and options.current_digest == null) return options.replace;
    if (options.destination) |expected| {
        if (!expected.destination.sameKey(rechecked)) return error.DestinationChanged;
        if (!sameEntry(expected.entry, try readEntry(rechecked, null, null))) return error.DestinationChanged;
    }
    const entry = try readEntry(rechecked, options.current_digest, check);
    if (options.destination) |expected| {
        if (!sameEntry(expected.entry, entry)) return error.DestinationChanged;
    }
    if (entry == null) {
        if (options.current_digest != null) return error.DestinationContentChanged;
        // Enforce absence atomically if the expected identity was absent.
        return false;
    }
    const latest = fs.resolve(input) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return error.DestinationChanged,
        else => return err,
    };
    defer latest.deinit();
    if (!rechecked.sameKey(latest)) return error.DestinationChanged;
    const current = try readEntry(latest, null, null);
    if (!sameEntry(entry, current)) return error.DestinationChanged;
    if (!unchanged(entry.?.stat, current.?.stat)) return error.DestinationContentChanged;
    return options.replace;
}

const Waiter = struct {
    next: ?*Waiter = null,
};

const Slot = struct {
    next: ?*Slot,
    refs: usize = 1,
    head: ?*Waiter = null,
    tail: ?*Waiter = null,
    occupied: bool = false,
    generation: u64 = 0,
    installed_id: ?fs.Identity = null,
    // The destination itself belongs to the receipt. The coordinator stores
    // only identity strings so it never closes filesystem handles under its lock.
    parent_id: ?fs.Identity,
    parent_path: []u8,
    leaf: []u8,

    fn append(self: *Slot, waiter: *Waiter) void {
        if (self.tail) |tail| tail.next = waiter else self.head = waiter;
        self.tail = waiter;
    }
    fn remove(self: *Slot, waiter: *Waiter) void {
        var previous: ?*Waiter = null;
        var node = self.head;
        while (node) |item| : (node = item.next) {
            if (item == waiter) {
                if (previous) |prev| prev.next = item.next else self.head = item.next;
                if (self.tail == item) self.tail = previous;
                return;
            }
            previous = item;
        }
        unreachable;
    }
    fn sameKey(self: Slot, dest: fs.Destination) bool {
        if (!std.mem.eql(u8, self.leaf, dest.key_leaf)) return false;
        if (self.parent_id) |id| return if (dest.parent_id) |other| id.eql(other) else false;
        return dest.parent_id == null and std.mem.eql(u8, self.parent_path, dest.key_parent_path);
    }
    fn acquire(dest: fs.Destination) !*Slot {
        gate.lockUncancelable(io);
        defer gate.unlock(io);
        var current = slots;
        while (current) |slot| : (current = slot.next) {
            if (!slot.sameKey(dest)) continue;
            slot.refs += 1;
            return slot;
        }
        const slot = try a.create(Slot);
        errdefer a.destroy(slot);
        const leaf = try a.dupe(u8, dest.key_leaf);
        errdefer a.free(leaf);
        slot.* = .{
            .next = slots,
            .parent_id = dest.parent_id,
            .parent_path = try a.dupe(u8, dest.key_parent_path),
            .leaf = leaf,
        };
        slots = slot;
        return slot;
    }
    fn release(self: *Slot) void {
        gate.lockUncancelable(io);
        defer gate.unlock(io);
        self.refs -= 1;
        if (self.refs != 0) return;
        var link = &slots;
        while (link.* != self) link = &link.*.?.next;
        link.* = self.next;
        a.free(self.leaf);
        a.free(self.parent_path);
        a.destroy(self);
    }
    fn enter(self: *Slot, check: Check) !void {
        var waiter: Waiter = .{};
        gate.lockUncancelable(io);
        defer gate.unlock(io);
        self.append(&waiter);
        defer self.remove(&waiter);
        while (true) {
            try check.run();
            if (self.head == &waiter and !self.occupied) {
                self.occupied = true;
                return;
            }
            const epoch = queue_epoch.load(.monotonic);
            gate.unlock(io);
            waitEpoch(&queue_epoch, epoch);
            gate.lockUncancelable(io);
        }
    }
    fn leave(self: *Slot) void {
        gate.lockUncancelable(io);
        self.occupied = false;
        gate.unlock(io);
        wake(&queue_epoch);
    }
};

var gate: std.Io.Mutex = .init;
var slots: ?*Slot = null;
var queue_epoch: std.atomic.Value(u32) = .init(0);
var verifiers: ?*Verification = null;

fn wake(target: *std.atomic.Value(u32)) void {
    _ = target.fetchAdd(1, .release);
    io.futexWake(u32, &target.raw, std.math.maxInt(u32));
}

fn waitEpoch(target: *const std.atomic.Value(u32), expected: u32) void {
    io.futexWaitTimeout(u32, &target.raw, expected, .{
        .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake },
    }) catch {};
}

pub const Receipt = struct {
    refs: std.atomic.Value(usize) = .init(1),
    revoked: std.atomic.Value(bool) = .init(false),
    owner: *session.Owner, // weak; tryRetain before using model state
    save_token: ?*session.Cancellation,
    revision: u64,
    storage: u64,
    length: u64,
    slot: *Slot,
    destination: fs.Destination,
    input: []u8,
    identity: ?fs.Identity,
    digest: [32]u8,
    generation: u64 = 0,
    // Only accessed during a destination turn.
    acknowledged: bool = false,
    superseded: bool = false,

    pub fn retain(self: *Receipt) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Receipt) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.slot.release();
        self.destination.deinit();
        a.free(self.input);
        session.Cancellation.release(self.save_token);
        self.owner.releaseWeak();
        a.destroy(self);
    }
    pub fn revoke(self: *Receipt) void {
        self.revoked.store(true, .release);
        wake(&queue_epoch);
    }
    fn fill(self: *const Receipt, view: *View) void {
        view.identity_strength = if (self.identity != null) 1 else 2;
        view.revision = self.revision;
        view.generation = self.generation;
        view.byte_count = self.length;
        view.installed_identity = self.identity orelse .{};
        view.sha256 = self.digest;
    }
};

const Check = struct {
    receipt: *const Receipt,
    token: ?*session.Cancellation,
    owner: ?*session.Owner = null,

    fn run(self: Check) !void {
        try session.Cancellation.check(self.token);
        if (self.receipt.revoked.load(.acquire)) return error.SaveReleased;
        if (self.owner) |owner| {
            try owner.checkOpen();
            try session.Cancellation.check(self.receipt.save_token);
        }
    }
};

pub fn signalWaiters() void {
    wake(&queue_epoch);
}

pub const Result = struct {
    outcome: *Outcome,
    receipt: *Receipt,
    cause: ?anyerror = null,
};

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}
fn elapsed(started: std.Io.Timestamp) u64 {
    return @intCast(@max(0, started.durationTo(now()).nanoseconds));
}

pub fn publish(owner: *session.Owner, name: []const u8, options: Options) !Result {
    return publishWithInstallHook(owner, name, options, null);
}

/// The native capacity probe injects one mark allocation failure here.
pub fn publishWithInstallHook(
    owner: *session.Owner,
    name: []const u8,
    options: Options,
    comptime after_install: ?*const fn (*Receipt) void,
) !Result {
    try owner.checkOpen();
    try session.Cancellation.check(options.cancellation);
    const input = try fs.capture(name);
    errdefer a.free(input);
    const destination = try fs.resolve(input);
    errdefer destination.deinit();
    if (options.destination) |expected| {
        if (!expected.destination.sameKey(destination)) return error.DestinationChanged;
    }

    const save = blk: {
        owner.lock();
        defer owner.unlock();
        break :blk try session.Save.begin(owner, options.expected, options.cancellation, session.default_chunk, true);
    };
    defer save.release();
    const started = now();
    var temp = try fs.Temporary.create(destination);
    defer temp.deinit(destination);
    var digest: Sha256 = .init(.{});
    var byte_count: u64 = 0;
    while (try save.next()) |chunk| {
        defer chunk.release();
        try save.checkRevocation();
        try temp.file.writeStreamingAll(io, chunk.bytes);
        digest.update(chunk.bytes);
        byte_count += chunk.bytes.len;
        try save.accept(chunk.view.ordinal);
    }
    std.debug.assert(byte_count == save.length);
    const produced = elapsed(started);
    const flushing = now();
    try temp.file.sync(io);
    const flushed = elapsed(flushing);

    const receipt = try a.create(Receipt);
    errdefer a.destroy(receipt);
    const outcome = try Outcome.create(destination.absolute);
    errdefer outcome.release();
    const slot = try Slot.acquire(destination);
    errdefer slot.release();
    receipt.* = .{
        .slot = slot,
        .owner = owner,
        .save_token = save.token,
        .revision = save.revision,
        .storage = save.storage,
        .length = save.length,
        .destination = destination,
        .input = input,
        .identity = try fs.captureFileIdentity(temp.file, destination.parent_id != null),
        .digest = digest.finalResult(),
    };
    const view = &outcome.view;
    view.timings.produce_ns = produced;
    view.timings.flush_ns = flushed;
    const queued = now();
    const check: Check = .{ .receipt = receipt, .token = options.cancellation, .owner = owner };
    try slot.enter(check);
    const entered = now();
    defer {
        view.timings.slot_ns = elapsed(entered);
        slot.leave();
    }
    view.timings.queue_ns = @intCast(queued.durationTo(entered).nanoseconds);

    try temp.preparePermissions(destination, options.replace);
    const rechecked = fs.resolve(input) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return error.DestinationChanged,
        else => return err,
    };
    defer rechecked.deinit();
    if (!destination.sameKey(rechecked)) return error.DestinationChanged;
    const replace = try checkDestination(input, rechecked, options, check);
    {
        owner.lock();
        defer owner.unlock();
        try save.check();
    }
    try check.run();
    const generation = try std.math.add(u64, slot.generation, 1);
    const replacing = now();
    temp.install(destination, replace) catch |err| return switch (err) {
        error.DestinationExists => if (options.replace and !replace) error.DestinationChanged else err,
        else => err,
    };

    owner.retainWeak();
    session.Cancellation.retain(save.token);
    view.timings.replace_ns = elapsed(replacing);

    slot.generation = generation;
    slot.installed_id = receipt.identity;
    receipt.generation = generation;
    receipt.fill(view);
    if (after_install) |hook| hook(receipt);
    const cause = if (options.acknowledge) failure(verifyAndMark(receipt, check, options, view)) else null;
    view.publication = if (cause == null) .installed else if (cause.? == error.Superseded) .superseded else .installed_not_acknowledged;
    return .{ .outcome = outcome, .receipt = receipt, .cause = cause };
}

pub const Observation = struct { outcome: *Outcome, cause: ?anyerror = null };

pub fn observe(receipt: *Receipt, options: Options, mark: bool) !Observation {
    const owner = if (mark) blk: {
        if (!receipt.owner.tryRetain()) return error.ClosedModel;
        break :blk receipt.owner;
    } else null;
    defer if (owner) |model| model.release();
    const outcome = try Outcome.create(receipt.destination.absolute);
    errdefer outcome.release();
    const view = &outcome.view;
    receipt.fill(view);
    const queued = now();
    const check: Check = .{ .receipt = receipt, .token = options.cancellation, .owner = owner };
    try receipt.slot.enter(check);
    const entered = now();
    defer {
        view.timings.slot_ns = elapsed(entered);
        receipt.slot.leave();
    }
    view.timings.queue_ns = @intCast(queued.durationTo(entered).nanoseconds);
    const cause = if (mark)
        failure(verifyAndMark(receipt, check, options, view))
    else
        failure(verify(receipt, check, options.timeout_ms, view));
    view.publication = if (cause) |err| switch (err) {
        error.Superseded => .superseded,
        error.DestinationUnverified => if (mark and !receipt.acknowledged) .installed_not_acknowledged else .destination_unverified,
        else => if (mark and !receipt.acknowledged) .installed_not_acknowledged else return err,
    } else if (mark) .installed else .current;
    return .{ .outcome = outcome, .cause = cause };
}

fn failure(result: anyerror!void) ?anyerror {
    result catch |err| return err;
    return null;
}

fn verifyAndMark(receipt: *Receipt, check: Check, options: Options, view: *View) !void {
    try verify(receipt, check, options.timeout_ms, view);
    const started = now();
    defer view.timings.mark_ns = elapsed(started);
    const owner = check.owner.?;
    owner.lock();
    defer owner.unlock();
    try check.run();
    try owner.checkSaveRevision(receipt.revision, receipt.storage);
    try owner.checkRevision(options.expected);
    if (receipt.acknowledged) return;
    try owner.savePoint();
    receipt.acknowledged = true;
}

fn verify(receipt: *Receipt, check: Check, timeout_ms: u32, view: *View) !void {
    try check.run();
    if (receipt.slot.generation != receipt.generation) {
        if (receipt.slot.installed_id) |id| {
            view.current_identity = id;
            view.has_current_identity = 1;
        }
        receipt.superseded = true;
    }
    if (receipt.superseded) return error.Superseded;
    const started = now();
    defer view.timings.verify_ns = elapsed(started);
    const task = Verification.start(receipt) catch return error.DestinationUnverified;
    defer {
        task.abandoned.store(true, .release);
        task.release();
        joinVerifiers(false);
    }
    const deadline = started.addDuration(.fromMilliseconds(if (timeout_ms == 0) default_timeout_ms else timeout_ms));
    while (task.done.load(.acquire) == 0) {
        try check.run();
        if (now().nanoseconds >= deadline.nanoseconds) return error.DestinationUnverified;
        waitEpoch(&task.done, 0);
    }
    try check.run();
    if (now().nanoseconds >= deadline.nanoseconds) return error.DestinationUnverified;
    view.timings.verified_bytes = task.bytes;
    if (task.observed) |id| {
        view.current_identity = id;
        view.has_current_identity = 1;
    }
    if (task.err) |err| {
        if (err == error.Superseded) receipt.superseded = true;
        return err;
    }
}

/// Joinable workers hold a slot reference for quota accounting. They never
/// borrow the receipt, touch a model or update a publication.
const Verification = struct {
    refs: std.atomic.Value(u32) = .init(2),
    done: std.atomic.Value(u32) = .init(0),
    abandoned: std.atomic.Value(bool) = .init(false),
    input: []u8,
    key_leaf: []u8,
    parent_path: []u8,
    parent_id: ?fs.Identity,
    installed_id: ?fs.Identity,
    digest: [32]u8,
    expected_length: u64,
    observed: ?fs.Identity = null,
    bytes: u64 = 0,
    err: ?anyerror = null,
    next: ?*Verification = null,
    thread: std.Thread = undefined,
    slot: *Slot,

    fn start(receipt: *const Receipt) !*Verification {
        joinVerifiers(false);
        const input = try a.dupe(u8, receipt.input);
        errdefer a.free(input);
        const leaf = try a.dupe(u8, receipt.destination.key_leaf);
        errdefer a.free(leaf);
        const parent = try a.dupe(u8, receipt.destination.key_parent_path);
        errdefer a.free(parent);
        const task = try a.create(Verification);
        errdefer a.destroy(task);
        task.* = .{
            .input = input,
            .key_leaf = leaf,
            .parent_path = parent,
            .parent_id = receipt.destination.parent_id,
            .installed_id = receipt.identity,
            .digest = receipt.digest,
            .expected_length = receipt.length,
            .slot = receipt.slot,
        };
        gate.lockUncancelable(io);
        defer gate.unlock(io);
        var total: usize = 0;
        var local: usize = 0;
        var current = verifiers;
        while (current) |worker| : (current = worker.next) {
            total += 1;
            local += @intFromBool(worker.slot == task.slot);
        }
        if (local >= max_slot_verifiers or total >= max_verifiers) return error.DestinationUnverified;
        task.thread = try std.Thread.spawn(.{}, run, .{task});
        task.slot.refs += 1;
        task.next = verifiers;
        verifiers = task;
        return task;
    }
    fn release(self: *Verification) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        a.free(self.input);
        a.free(self.key_leaf);
        a.free(self.parent_path);
        a.destroy(self);
    }
    fn run(self: *Verification) void {
        self.read() catch |err| {
            self.err = if (err == error.Superseded or err == error.FileNotFound or err == error.NotDir or err == error.SymLinkLoop)
                error.Superseded
            else
                error.DestinationUnverified;
        };
        wake(&self.done);
    }
    fn resolve(self: *Verification) !fs.Destination {
        const dest = try fs.resolve(self.input);
        errdefer dest.deinit();
        if (!std.mem.eql(u8, dest.key_leaf, self.key_leaf)) return error.Superseded;
        if (self.parent_id) |id| {
            if (dest.parent_id == null or !id.eql(dest.parent_id.?)) return error.Superseded;
        } else if (dest.parent_id != null or !std.mem.eql(u8, self.parent_path, dest.key_parent_path)) {
            return error.Superseded;
        }
        return dest;
    }
    fn read(self: *Verification) !void {
        if (self.abandoned.load(.acquire)) return error.Cancelled;
        const dest = try self.resolve();
        defer dest.deinit();
        const file = try dest.open();
        defer file.close(io);
        if (self.abandoned.load(.acquire)) return error.Cancelled;
        if (self.installed_id) |id| {
            self.observed = try fs.fileIdentity(file, true);
            if (!self.observed.?.eql(id)) return error.Superseded;
        }
        const before = try file.stat(io);
        if (before.kind != .file or before.size != self.expected_length) return error.Superseded;
        var sha: Sha256 = .init(.{});
        var block: [256 * 1024]u8 = undefined;
        while (self.bytes < self.expected_length) {
            const count = file.readStreaming(io, &.{block[0..@min(block.len, self.expected_length - self.bytes)]}) catch |err| {
                if (err == error.EndOfStream) return error.Superseded;
                return err;
            };
            if (count == 0) return error.Superseded;
            if (self.abandoned.load(.acquire)) return error.Cancelled;
            sha.update(block[0..count]);
            self.bytes += count;
        }
        if (!std.mem.eql(u8, &sha.finalResult(), &self.digest)) return error.Superseded;
        const after = try file.stat(io);
        if (!unchanged(before, after)) return error.Superseded;
        const again = try self.resolve();
        defer again.deinit();
        const observed_file = try again.open();
        defer observed_file.close(io);
        if (self.installed_id) |id| {
            self.observed = try fs.fileIdentity(observed_file, true);
            if (!self.observed.?.eql(id)) return error.Superseded;
        }
        if (!unchanged(after, try observed_file.stat(io))) return error.Superseded;
    }
};

fn joinVerifiers(all: bool) void {
    var joining: ?*Verification = null;
    gate.lockUncancelable(io);
    var link = &verifiers;
    while (link.*) |task| {
        if (all or task.done.load(.acquire) != 0) {
            link.* = task.next;
            task.next = joining;
            joining = task;
        } else {
            link = &task.next;
        }
    }
    gate.unlock(io);
    while (joining) |task| {
        joining = task.next;
        task.thread.join();
        task.slot.release();
        task.release();
    }
}

/// The embedding host must exclude all library calls before draining for unload.
pub fn drainVerifiers() void {
    joinVerifiers(true);
}
