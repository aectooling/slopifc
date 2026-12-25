//! Saves a model to a path: writes a temporary beside the destination, checks
//! that the destination is still the expected one, then swaps it in atomically.
const std = @import("std");
const session = @import("native_edit_session.zig");
const fs = @import("native_edit_fs.zig");
const a = session.a;
const io = session.io;
const Sha256 = @import("sha256.zig").Sha256;

/// Held from the destination check until the swap is done. Otherwise two saves
/// in this process could both pass the check, and the second would replace a
/// file its caller never saw. One mutex serves all paths, so saves to different
/// paths wait for each other here, and a waiting save sees a cancel when it
/// gets its turn. Writing and flushing the temporary stay outside.
///
/// Looking at a destination takes the mutex too: a look opens the file, and
/// Windows refuses to replace a file that is open.
///
/// Resolve paths before taking it. A server that does not answer would
/// otherwise hold up every save. While it is held, work only in the folder
/// that `fs.resolve` opened.
///
/// Lock order: this mutex, then the lock of the model being saved. Run no user
/// callback and wait for no other model while holding either.
var swap_mutex: std.Io.Mutex = .init;

pub const Options = struct {
    expected: ?u64 = null,
    cancellation: ?*session.Cancellation = null,
    replace: bool = true,
    /// Move the model's saved revision. Off for delivery-only exports.
    acknowledge: bool = true,
    destination: ?*const PathIdentity = null,
    current_digest: ?[32]u8 = null,
};

pub const Timings = extern struct {
    produce_ns: u64 = 0,
    flush_ns: u64 = 0,
    queue_ns: u64 = 0,
    replace_ns: u64 = 0,
};

pub const View = extern struct {
    abi_version: u32 = 1,
    descriptor_size: u32 = @sizeOf(View),
    reserved: u64 = 0,
    identity_strength: u32 = 0, // 1 = file ID, 2 = path and digest
    revision: u64 = 0,
    byte_count: u64 = 0,
    installed_identity: fs.Identity = .{},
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
        swap_mutex.lockUncancelable(io);
        defer swap_mutex.unlock(io);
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

fn readEntry(dest: fs.Destination, digest: ?[32]u8, save: ?*const session.Save) !?Entry {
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
            try save.?.checkRevocation();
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

fn checkDestination(dest: fs.Destination, options: Options, save: *const session.Save) !bool {
    if (options.destination == null and options.current_digest == null) return options.replace;
    if (options.destination) |expected| {
        if (!sameEntry(expected.entry, try readEntry(dest, null, null))) return error.DestinationChanged;
    }
    const entry = try readEntry(dest, options.current_digest, save);
    if (options.destination) |expected| {
        if (!sameEntry(expected.entry, entry)) return error.DestinationChanged;
    }
    if (entry == null) {
        if (options.current_digest != null) return error.DestinationContentChanged;
        // Enforce absence atomically if the expected identity was absent.
        return false;
    }
    const current = try readEntry(dest, null, null);
    if (!sameEntry(entry, current)) return error.DestinationChanged;
    if (!unchanged(entry.?.stat, current.?.stat)) return error.DestinationContentChanged;
    return options.replace;
}

fn elapsed(started: std.Io.Timestamp) u64 {
    return @intCast(@max(0, started.durationTo(now()).nanoseconds));
}
fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

/// Everything that can fail, memory included, happens before the swap: an
/// error means the old file is in place and the model is as unsaved as before.
pub fn publish(owner: *session.Owner, name: []const u8, options: Options) !*Outcome {
    try owner.checkOpen();
    try session.Cancellation.check(options.cancellation);
    const input = try fs.capture(name);
    defer a.free(input);
    const destination = try fs.resolve(input);
    defer destination.deinit();
    if (options.destination) |expected| {
        if (!expected.destination.sameKey(destination)) return error.DestinationChanged;
    }

    const save = blk: {
        owner.lock();
        defer owner.unlock();
        break :blk try session.Save.begin(owner, options.expected, options.cancellation, session.default_chunk);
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
    const produce_ns = elapsed(started);
    const flushing = now();
    try temp.file.sync(io);
    const flush_ns = elapsed(flushing);

    const identity = try fs.captureFileIdentity(temp.file, destination.parent_id != null);
    const outcome = try Outcome.create(destination.absolute);
    errdefer outcome.release();
    const view = &outcome.view;
    view.identity_strength = if (identity != null) 1 else 2;
    view.revision = save.revision;
    view.byte_count = save.length;
    view.installed_identity = identity orelse .{};
    view.sha256 = digest.finalResult();
    view.timings = .{ .produce_ns = produce_ns, .flush_ns = flush_ns };

    {
        const rechecked = fs.resolve(input) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return error.DestinationChanged,
            else => return err,
        };
        defer rechecked.deinit();
        if (!destination.sameKey(rechecked)) return error.DestinationChanged;
    }

    const queued = now();
    swap_mutex.lockUncancelable(io);
    defer swap_mutex.unlock(io);
    view.timings.queue_ns = elapsed(queued);
    try save.checkRevocation();
    try temp.preparePermissions(destination, options.replace);
    const replace = try checkDestination(destination, options, save);

    // No edit can land between the last revision check and the save point.
    owner.lock();
    defer owner.unlock();
    try save.check();
    var point = if (options.acknowledge) try owner.prepareSavePoint() else null;
    errdefer if (point) |*unused| owner.dropSavePoint(unused);
    const replacing = now();
    temp.install(destination, replace) catch |err| return switch (err) {
        error.DestinationExists => if (options.replace and !replace) error.DestinationChanged else err,
        else => err,
    };
    view.timings.replace_ns = elapsed(replacing);
    if (point) |ready| owner.commitSavePoint(ready);
    return outcome;
}
