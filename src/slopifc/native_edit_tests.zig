const std = @import("std");
const builtin = @import("builtin");
const native = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const publication = @import("native_edit_path.zig");
const fs = @import("native_edit_fs.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
const Status = native.testing.EditStatus;
const Options = native.testing.EditOptions;
const Result = session.Result;

const original = "\xef\xbb\xbfISO-10303-21;\r\nHEADER;\r\nFILE_SCHEMA(('IFC4'));\r\nENDSEC;\r\nDATA;\r\n" ++
    "#9007199254740993=IFCWALL('0123456789ABCDEFGHIJKL',$,'Before',$,$,$,$,$,.NOTDEFINED.); /* trivia */\r\n" ++
    "#3=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('Old'),$);\r\n#2=IFCCARTESIANPOINT((1.,2.));\r\nENDSEC;\r\nEND-ISO-10303-21;\r\n";
const wall = 9007199254740993;
const golden_name = "\x07\x03\x00\x00\x00New";
const golden_label = "\x0b\x08\x00\x00\x00IFCLABEL\x07\x05\x00\x00\x00Label";

fn model() !*session.Owner {
    var handle: ?*session.Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(original.ptr, original.len, null, &handle, null));
    return handle.?;
}

fn close(owner: *session.Owner) void {
    native.slopifc_native_edit_close(owner);
    native.slopifc_native_edit_release(owner);
}
test "IDS report owns its bytes after the model closes" {
    const owner = try model();
    var result: ?*Result = null;
    const program = @import("ids/tests.zig").all_rows;
    const status = @import("native_edit_ids.zig").slopifc_native_ids_evaluate(owner, program.ptr, program.len, 0, 10000, 1 << 20, null, &result, null);
    close(owner);
    try eq(Status.ok, status);
    defer result.?.release();
    try expect(std.mem.indexOf(u8, result.?.bytes, "\"applicableCount\":3") != null);
}
fn attribute(id: u64, i: u32, wire: []const u8) native.testing.AttributeEdit {
    return .{ .entity_id = id, .attribute_index = i, .value = .from(wire) };
}
fn commit(owner: *session.Owner, edits: []const native.testing.AttributeEdit) !*Result {
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_commit(owner, edits.ptr, edits.len, null, &result, null));
    return result.?;
}
fn editName(owner: *session.Owner) !void {
    const result = try commit(owner, &.{attribute(wall, 2, golden_name)});
    result.release();
}

fn editLabel(owner: *session.Owner) !void {
    const result = try commit(owner, &.{attribute(3, 2, golden_label)});
    result.release();
}

test "open enterEditing close isClosed getRevision commit getState getChangeSummary undo redo editError" {
    const owner = try model();
    defer close(owner);
    try eq(@as(usize, 3), owner.order.len);
    var revision: u64 = undefined;
    try eq(Status.ok, native.slopifc_native_edit_get_revision(owner, &revision, null));
    try eq(@as(u64, 0), revision);
    var result: ?*Result = try commit(owner, &.{ attribute(wall, 2, golden_name), attribute(3, 2, golden_label) });
    const retained = result.?;
    defer retained.release();
    try eq(@as(u64, 1), retained.view.state.revision);
    try eq(@as(u64, 1), retained.view.state.undo_count);
    try std.testing.expectEqualSlices(u64, &.{ wall, 3 }, retained.view.change.touched_ids.?[0..2]);
    const noop = try commit(owner, &.{attribute(wall, 2, golden_name)});
    defer noop.release();
    try eq(@as(u64, 1), noop.view.state.revision);
    try eq(@as(u64, 0), noop.view.change.touched_count);
    try eq(Status.ok, native.slopifc_native_edit_get_change_summary(owner, &result, null));
    try eq(@as(u64, 2), result.?.view.change.touched_count);
    result.?.release();

    const edits = [_]native.testing.AttributeEdit{ attribute(wall, 2, "\x07\x01\x00\x00\x00X"), attribute(wall, 5, "\x0a\xff\xff\xff\xff\xff\xff\xff\xff") };
    var error_handle: ?*native.testing.EditError = null;
    try eq(Status.missing_reference, native.slopifc_native_edit_commit(owner, &edits, edits.len, null, &result, &error_handle));
    try expect(result == null);
    defer native.slopifc_native_edit_error_release(error_handle);
    var view: native.testing.EditErrorView = undefined;
    try eq(Status.ok, native.slopifc_native_edit_error_view(error_handle, &view, @sizeOf(@TypeOf(view))));
    try eq(@as(u64, 1), view.request_index);
    try eq(wall, view.entity_id);
    try eq(std.math.maxInt(u64), view.referenced_id);
    try eq(Status.stale_revision, native.slopifc_native_edit_commit(owner, null, 0, &.{ .flags = 1, .expected_revision = 0 }, &result, null));

    try eq(Status.ok, native.slopifc_native_edit_undo(owner, null, &result, null));
    try eq(@as(u64, 2), result.?.view.state.revision);
    try eq(@as(u32, 0), result.?.view.state.dirty);
    result.?.release();
    try eq(Status.ok, native.slopifc_native_edit_redo(owner, null, &result, null));
    try eq(@as(u64, 3), result.?.view.state.revision);
    result.?.release();

    var receipt: ?*session.Save = null;
    try eq(Status.ok, native.slopifc_native_edit_save_buffered(owner, null, &result, &receipt, null));
    defer native.slopifc_native_edit_release_save(receipt);
    defer result.?.release();
    try expect(std.mem.indexOf(u8, result.?.bytes, "'New'") != null);
    try expect(std.mem.indexOf(u8, result.?.bytes, "IFCLABEL('Label')") != null);
    try expect(std.mem.indexOf(u8, result.?.bytes, "/* trivia */\r\n") != null);
    try expect(std.mem.startsWith(u8, result.?.bytes, "\xef\xbb\xbf"));
    native.slopifc_native_edit_close(owner);
    try eq(@as(u32, 1), native.slopifc_native_edit_is_closed(owner));
    try eq(Status.closed_model, native.slopifc_native_edit_get_revision(owner, &revision, null));
    try eq(@as(u64, 1), retained.view.state.revision);
    try eq(Status.invalid_argument, native.slopifc_native_edit_error_view(error_handle, &view, 0));
}

const Harness = struct {
    sandbox: std.testing.TmpDir,
    root: []u8,

    fn init() !Harness {
        var temp = std.testing.tmpDir(.{ .iterate = true });
        errdefer temp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try temp.dir.realPath(io, &buf);
        const resolved = buf[0..len];
        return .{
            .sandbox = temp,
            .root = try a.dupe(u8, if (std.mem.startsWith(u8, resolved, "\\\\?\\")) resolved[4..] else resolved),
        };
    }
    fn deinit(self: *Harness) void {
        a.free(self.root);
        self.sandbox.cleanup();
    }
    fn name(self: Harness, leaf: []const u8) ![]u8 {
        return std.fs.path.join(a, &.{ self.root, leaf });
    }
    fn holds(self: Harness, leaf: []const u8, digest: [32]u8) !void {
        const bytes = try self.sandbox.dir.readFileAlloc(io, leaf, a, .unlimited);
        defer a.free(bytes);
        try eq(digest, sha256(bytes));
    }
    fn only(self: Harness, expected: []const []const u8) !void {
        var it = self.sandbox.dir.iterate();
        var count: usize = 0;
        while (try it.next(io)) |entry| {
            var found = false;
            for (expected) |leaf| found = found or std.mem.eql(u8, leaf, entry.name);
            try expect(found);
            count += 1;
        }
        try eq(expected.len, count);
    }
};

fn supportsAtomicNoReplace(dir: std.Io.Dir) !bool {
    if (builtin.os.tag != .linux) return true;
    const linux = std.os.linux;
    try dir.writeFile(io, .{ .sub_path = "rename-probe.tmp", .data = "" });
    defer dir.deleteFile(io, "rename-probe.tmp") catch {};
    return switch (linux.errno(linux.renameat2(
        dir.handle,
        "rename-probe.tmp",
        dir.handle,
        "rename-probe.ifc",
        .{ .NOREPLACE = true },
    ))) {
        .SUCCESS => blk: {
            try dir.deleteFile(io, "rename-probe.ifc");
            break :blk true;
        },
        .NOSYS, .OPNOTSUPP, .INVAL => false,
        else => error.TestUnexpectedResult,
    };
}

test "save atomic no-replace collision leaves the earlier file intact" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("target.ifc");
    defer a.free(name);
    const first = try model();
    defer close(first);
    const second = try model();
    defer close(second);
    try editName(second);
    const supported = try supportsAtomicNoReplace(box.sandbox.dir);
    if (!supported) {
        var result: ?*publication.Outcome = null;
        const options: Options = .{ .flags = 2 }; // SLOPIFC_EDIT_NO_REPLACE
        try eq(Status.unsupported_operation, native.slopifc_native_edit_save_publish_path(first, name.ptr, name.len, &options, &result, null));
        try expect(result == null);
        try box.only(&.{});
    }
    const good = try publication.publish(first, name, .{ .replace = !supported });
    defer good.release();
    if (publication.publish(second, name, .{ .replace = false })) |outcome| {
        outcome.release();
        return error.TestExpectedError;
    } else |err| {
        // Some providers report the existing entry before checking whether
        // they can honor the no-replace flag for an absent destination.
        if (err != error.DestinationExists and (supported or err != error.UnsupportedOperation)) return err;
    }
    try box.holds("target.ifc", good.view.sha256);
    try expect(!first.overlay.dirty() and second.overlay.dirty());
    const replacement = try publication.publish(second, name, .{});
    defer replacement.release();
    try box.holds("target.ifc", replacement.view.sha256);
    try expect(!second.overlay.dirty());
    try box.only(&.{"target.ifc"});
}

const Saver = struct {
    owner: *session.Owner,
    name: []const u8,
    options: publication.Options = .{},
    ready: *std.atomic.Value(u32),
    outcome: anyerror!*publication.Outcome = error.Unexpected,

    fn run(self: *Saver) void {
        _ = self.ready.fetchAdd(1, .acq_rel);
        while (self.ready.load(.acquire) < 2) std.atomic.spinLoopHint();
        self.outcome = publication.publish(self.owner, self.name, self.options);
    }
};

test "of two saves that expect the same existing file, one wins and the other stays unsaved" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("target.ifc");
    defer a.free(name);
    // Without the swap mutex both succeed in about one round of six.
    for (0..100) |_| {
        try box.sandbox.dir.writeFile(io, .{ .sub_path = "target.ifc", .data = "old" });
        const seen = try publication.PathIdentity.capture(name);
        defer seen.release();
        var ready: std.atomic.Value(u32) = .init(0);
        var savers: [2]Saver = undefined;
        for (&savers) |*saver| saver.* = .{ .owner = try model(), .name = name, .options = .{ .destination = seen }, .ready = &ready };
        defer for (savers) |saver| close(saver.owner);
        try editName(savers[0].owner);
        try editLabel(savers[1].owner);
        const thread = try std.Thread.spawn(.{}, Saver.run, .{&savers[0]});
        savers[1].run();
        thread.join();
        var winners: usize = 0;
        for (savers) |saver| {
            if (saver.outcome) |outcome| {
                defer outcome.release();
                winners += 1;
                try expect(!saver.owner.overlay.dirty());
                try box.holds("target.ifc", outcome.view.sha256);
            } else |err| {
                try eq(error.DestinationChanged, err);
                try expect(saver.owner.overlay.dirty());
            }
        }
        try eq(@as(usize, 1), winners);
        try box.only(&.{"target.ifc"});
    }
}

test "looking at a destination does not disturb a save to it" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("target.ifc");
    defer a.free(name);
    const owner = try model();
    defer close(owner);
    const Looker = struct {
        fn run(path: []const u8, stop: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                const seen = publication.PathIdentity.capture(path) catch {
                    failed.store(true, .release);
                    return;
                };
                seen.release();
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var failed: std.atomic.Value(bool) = .init(false);
    {
        const looker = try std.Thread.spawn(.{}, Looker.run, .{ name, &stop, &failed });
        defer looker.join();
        defer stop.store(true, .release);
        // On Windows about every second save failed while looks took no turn.
        for (0..50) |_| (try publication.publish(owner, name, .{})).release();
    }
    try expect(!failed.load(.acquire));
}

/// Stands in for a server: resolving `path` does not return until `answer`.
const DeadServer = struct {
    var path: []const u8 = "";
    var calls_before: std.atomic.Value(u32) = .init(0);
    var waiting: std.atomic.Value(bool) = .init(false);
    var answer: std.atomic.Value(bool) = .init(false);
    var gave_up: std.atomic.Value(bool) = .init(false);

    fn resolve(name: []const u8) void {
        if (!std.mem.endsWith(u8, name, path)) return;
        if (calls_before.load(.acquire) > 0) {
            _ = calls_before.fetchSub(1, .acq_rel);
            return;
        }
        waiting.store(true, .release);
        // Bounded, so that a failure is reported and does not hang the tests.
        for (0..10_000) |_| {
            if (answer.load(.acquire)) return;
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        gave_up.store(true, .release);
    }
    fn look(name: []const u8) void {
        if (publication.PathIdentity.capture(name)) |seen| seen.release() else |_| {}
    }
    fn save(owner: *session.Owner, name: []const u8) void {
        if (publication.publish(owner, name, .{})) |outcome| outcome.release() else |_| {}
    }
};

test "a path that does not answer holds up no other save or look" {
    var box = try Harness.init();
    defer box.deinit();
    const local = try box.name("local.ifc");
    defer a.free(local);
    const remote = try box.name("remote.ifc");
    defer a.free(remote);
    const here = try model();
    defer close(here);
    const there = try model();
    defer close(there);
    DeadServer.path = "remote.ifc";
    fs.test_resolve = DeadServer.resolve;
    defer fs.test_resolve = null;
    // A look, a save as it starts, and a save before its swap.
    for ([_]struct { bool, u32 }{ .{ false, 0 }, .{ true, 0 }, .{ true, 1 } }) |case| {
        const saves, const calls_before = case;
        DeadServer.calls_before.store(calls_before, .release);
        DeadServer.waiting.store(false, .release);
        DeadServer.answer.store(false, .release);
        const thread = if (saves)
            try std.Thread.spawn(.{}, DeadServer.save, .{ there, remote })
        else
            try std.Thread.spawn(.{}, DeadServer.look, .{remote});
        {
            defer thread.join();
            defer DeadServer.answer.store(true, .release);
            while (!DeadServer.waiting.load(.acquire)) try std.Thread.yield();
            (try publication.publish(here, local, .{})).release();
            (try publication.PathIdentity.capture(local)).release();
        }
        try expect(!DeadServer.gave_up.load(.acquire));
    }
}

const WindowsSave = struct {
    status: Status = .invalid_argument,
    outcome: ?*publication.Outcome = null,
    err: ?*native.testing.EditError = null,

    fn deinit(self: WindowsSave) void {
        if (self.outcome) |outcome| outcome.release();
        native.slopifc_native_edit_error_release(self.err);
    }

    fn success(self: WindowsSave) !*publication.Outcome {
        try eq(Status.ok, self.status);
        try expect(self.err == null);
        return self.outcome orelse error.MissingOutcome;
    }
};

// Reserve the MSVC default stack explicitly. Zig's test executable can give
// ordinary worker threads a much larger reserve, masking debug DLL overflows.
fn windowsSave(owner: *session.Owner, name: []const u8) !WindowsSave {
    const w = std.os.windows;
    const Caller = struct {
        owner: *session.Owner,
        name: []const u8,
        result: WindowsSave = .{},

        extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (*@This()) callconv(.winapi) u32, *@This(), u32, ?*u32) callconv(.winapi) ?w.HANDLE;

        fn run(self: *@This()) callconv(.winapi) u32 {
            self.result.status = native.slopifc_native_edit_save_publish_path_ex(self.owner, self.name.ptr, self.name.len, null, null, null, 0, &self.result.outcome, &self.result.err);
            return 0;
        }
    };
    var caller: Caller = .{ .owner = owner, .name = name };
    const stack_size_param_is_a_reservation = 0x10000;
    const thread = Caller.CreateThread(null, 1024 * 1024, Caller.run, &caller, stack_size_param_is_a_reservation, null) orelse return error.ThreadCreationFailed;
    defer w.CloseHandle(thread);
    try eq(w.NTSTATUS.WAIT_0, w.ntdll.NtWaitForSingleObject(thread, .FALSE, null));
    return caller.result;
}

fn windowsReadOnlySave(box: Harness, owner: *session.Owner, name: []const u8, previous: *publication.Outcome) !void {
    const Win = struct {
        extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) std.os.windows.BOOL;
    };
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, previous.name);
    defer a.free(wide);
    try expect(Win.SetFileAttributesW(wide.ptr, 1).toBool()); // FILE_ATTRIBUTE_READONLY
    defer _ = Win.SetFileAttributesW(wide.ptr, 0x80); // FILE_ATTRIBUTE_NORMAL

    const saved_revision = owner.overlay.saved_revision;
    try editLabel(owner);
    const refused = try windowsSave(owner, name);
    defer refused.deinit();
    try eq(Status.replacement_failed, refused.status);
    try expect(refused.outcome == null and refused.err != null);
    try expect(std.mem.startsWith(u8, try refused.err.?.view.reason.slice(), "DestinationReadOnly:"));
    try expect(owner.overlay.dirty());
    try eq(saved_revision, owner.overlay.saved_revision);
    try box.holds("target.ifc", previous.view.sha256);
}

test "Windows saves new and existing files on a 1 MiB caller stack" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var box = try Harness.init();
    defer box.deinit();
    const owner = try model();
    defer close(owner);
    const name = try box.name("target.ifc");
    defer a.free(name);
    for (0..2) |i| {
        if (i == 1) try editName(owner);
        const saved = try windowsSave(owner, name);
        defer saved.deinit();
        const outcome = try saved.success();
        try box.holds("target.ifc", outcome.view.sha256);
        if (i == 1) try windowsReadOnlySave(box, owner, name, outcome);
    }
    const missing = try box.name("missing/target.ifc");
    defer a.free(missing);
    try std.testing.expectError(error.FileNotFound, publication.publish(owner, missing, .{}));
    try box.only(&.{"target.ifc"});
}

test "Windows saves through a dangling link on a 1 MiB caller stack" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var box = try Harness.init();
    defer box.deinit();
    const owner = try model();
    defer close(owner);
    const name = try box.name("target.ifc");
    defer a.free(name);
    const link = try box.name("sub/link.ifc");
    defer a.free(link);
    try box.sandbox.dir.createDir(io, "sub", .default_dir);
    box.sandbox.dir.symLink(io, "..\\target.ifc", "sub/link.ifc", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.FileSystem => return error.SkipZigTest,
        else => return err,
    };
    try box.sandbox.dir.symLink(io, link, "alias.ifc", .{});
    const alias = try box.name("alias.ifc");
    defer a.free(alias);
    const direct = try publication.PathIdentity.capture(name);
    defer direct.release();
    const seen = try publication.PathIdentity.capture(link);
    defer seen.release();
    try expect(direct.destination.sameKey(seen.destination));
    const saved = try windowsSave(owner, alias);
    defer saved.deinit();
    const outcome = try saved.success();
    try box.holds("target.ifc", outcome.view.sha256);
    try windowsReadOnlySave(box, owner, alias, outcome);
    try box.only(&.{ "target.ifc", "sub", "alias.ifc" });
    const after = try publication.PathIdentity.capture(alias);
    defer after.release();
    try expect(direct.destination.sameKey(after.destination));
}

test "another spelling and a link name the same destination" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("Target.ifc");
    defer a.free(name);
    try box.sandbox.dir.writeFile(io, .{ .sub_path = "Target.ifc", .data = "old" });
    try box.sandbox.dir.createDir(io, "sub", .default_dir);
    const direct = try publication.PathIdentity.capture(name);
    defer direct.release();
    if (builtin.os.tag == .windows) {
        const spelled = try box.name("TARGET.IFC");
        defer a.free(spelled);
        const seen = try publication.PathIdentity.capture(spelled);
        defer seen.release();
        try expect(direct.destination.sameKey(seen.destination));
        try std.testing.expectEqualStrings(direct.destination.absolute, seen.destination.absolute);
    }
    const target = if (builtin.os.tag == .windows) "..\\Target.ifc" else "../Target.ifc";
    // Windows may not let this account create links.
    box.sandbox.dir.symLink(io, target, "sub/link.ifc", .{}) catch return error.SkipZigTest;
    const link = try box.name("sub/link.ifc");
    defer a.free(link);
    const owner = try model();
    defer close(owner);
    const outcome = try publication.publish(owner, link, .{ .destination = direct });
    defer outcome.release();
    try box.holds("Target.ifc", outcome.view.sha256);
}

test "a name with a wildcard is no other file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var box = try Harness.init();
    defer box.deinit();
    try box.sandbox.dir.writeFile(io, .{ .sub_path = "out1.ifc", .data = "old" });
    const owner = try model();
    defer close(owner);
    for ([_][]const u8{ "out?.ifc", "out*.ifc", "out>.ifc", "out<.ifc", "out1\"ifc" }) |leaf| {
        const name = try box.name(leaf);
        defer a.free(name);
        errdefer std.debug.print("with {s}\n", .{leaf});
        if (publication.publish(owner, name, .{})) |outcome| {
            outcome.release();
            return error.Saved;
        } else |_| {}
        if (publication.PathIdentity.capture(name)) |identity| {
            identity.release();
            return error.Found;
        } else |_| {}
        try box.sandbox.dir.access(io, "out1.ifc", .{});
        const kept = try box.sandbox.dir.readFileAlloc(io, "out1.ifc", a, .unlimited);
        defer a.free(kept);
        try std.testing.expectEqualStrings("old", kept);
    }
}

test "a save without memory leaves the old file and an unsaved model, or finishes" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("target.ifc");
    defer a.free(name);
    const heap = &session.test_heap;
    defer heap.fail_index = std.math.maxInt(usize);
    var refused: usize = 0;
    for (0..1000) |n| {
        const owner = try model();
        defer close(owner);
        try editName(owner);
        try box.sandbox.dir.writeFile(io, .{ .sub_path = "target.ifc", .data = "old" });
        var outcome: ?*publication.Outcome = null;
        heap.has_induced_failure = false;
        heap.fail_index = heap.alloc_index + n;
        const status = native.slopifc_native_edit_save_publish_path(owner, name.ptr, name.len, null, &outcome, null);
        heap.fail_index = std.math.maxInt(usize);
        try box.only(&.{"target.ifc"});
        if (status == .ok) {
            defer native.slopifc_native_edit_path_outcome_release(outcome);
            try box.holds("target.ifc", outcome.?.view.sha256);
            try expect(!owner.overlay.dirty());
            if (heap.has_induced_failure) continue;
            // The save point's own allocation is among the refusals.
            try expect(refused > 10);
            return;
        }
        refused += 1;
        try eq(Status.out_of_memory, status);
        try expect(outcome == null and owner.overlay.dirty());
        try eq(@as(u64, 0), owner.overlay.saved_revision);
        try box.holds("target.ifc", sha256("old"));
    }
    return error.TestUnexpectedResult;
}

fn sha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

test "an edit during a save refuses it or stays unsaved" {
    var box = try Harness.init();
    defer box.deinit();
    const name = try box.name("target.ifc");
    defer a.free(name);
    const owner = try model();
    defer close(owner);
    const Editor = struct {
        fn run(target: *session.Owner, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                editName(target) catch unreachable;
                var result: ?*Result = null;
                if (native.slopifc_native_edit_undo(target, null, &result, null) != .ok) unreachable;
                result.?.release();
                std.Thread.yield() catch {};
            }
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const editor = try std.Thread.spawn(.{}, Editor.run, .{ owner, &stop });
    defer editor.join();
    defer stop.store(true, .release);
    var last = sha256("old");
    try box.sandbox.dir.writeFile(io, .{ .sub_path = "target.ifc", .data = "old" });
    for (0..100) |_| {
        const outcome = publication.publish(owner, name, .{}) catch |err| {
            try eq(error.RevisionChanged, err);
            try box.holds("target.ifc", last);
            continue;
        };
        defer outcome.release();
        last = outcome.view.sha256;
        try box.holds("target.ifc", last);
        owner.lock();
        defer owner.unlock();
        try eq(outcome.view.revision, owner.overlay.saved_revision);
    }
}

const helpers = @import("native_edit_helpers.zig");
const commands = @import("native_edit_commands.zig");
const named = @import("native_edit_named.zig");

fn openRecords(records: []const u8) !*session.Owner {
    const bytes = try std.mem.concat(a, u8, &.{ "ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION((''),'2;1');\nFILE_NAME('','',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n", records, "ENDSEC;\nEND-ISO-10303-21;\n" });
    defer a.free(bytes);
    var handle: ?*session.Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(bytes.ptr, bytes.len, null, &handle, null));
    return handle.?;
}
fn setProperty(owner: *session.Owner, id: u64, set: []const u8, property: []const u8) Status {
    var result: ?*Result = null;
    const status = named.slopifc_native_edit_set_property(owner, id, set.ptr, set.len, property.ptr, property.len, 1, golden_name, golden_name.len, null, &result, null);
    if (result) |handle| handle.release();
    return status;
}

test "remove_products checks one selection and owns the batch result after close" {
    try expect(native.slopifc_native_edit_features() & helpers.feature_remove_products != 0);
    const remove = helpers.slopifc_native_edit_remove_products;
    const owner = try openRecords(
        \\#1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);
        \\#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);
        \\#3=IFCWALL('0000000000000000000003',$,'C',$,$,$,$,$,$);
        \\#4=IFCGROUP('0000000000000000000004',$,'G',$,$);
        \\#5=IFCRELASSIGNSTOGROUP('0000000000000000000005',$,$,$,(#1,#2,#3),$,#4);
        \\
    );
    defer native.slopifc_native_edit_release(owner);
    var result: ?*Result = null;
    try eq(Status.empty_products, remove(owner, null, 0, 0, null, &result, null));
    try eq(Status.invalid_argument, remove(owner, null, 1, 0, null, &result, null));
    try eq(Status.invalid_argument, remove(owner, &.{1}, 1, 64, null, &result, null));
    try eq(Status.duplicate_product, remove(owner, &.{ 1, 1 }, 2, 0, null, &result, null));
    try eq(Status.wrong_entity_type, remove(owner, &.{ 1, 4 }, 2, 0, null, &result, null));
    const targets = [_]u64{ 2, 1 };
    try eq(Status.referrers_blocked, remove(owner, &targets, 2, helpers.product_placement, null, &result, null));
    try expect(result == null);
    try eq(Status.ok, remove(owner, &targets, 2, 0, &.{ .flags = helpers.flag_dry_run }, &result, null));
    const preview = result.?;
    defer preview.release();
    try eq(0, preview.view.state.revision);
    try eq(0, preview.view.state.undo_count);
    try eq(Status.invalid_argument, remove(owner, null, 2, 0, null, &result, null));
    try expect(result == null);
    try eq(Status.ok, remove(owner, &targets, 2, 0, &.{ .flags = helpers.flag_expected, .expected_revision = 0 }, &result, null));
    const applied = result.?;
    defer applied.release();
    try eq(1, applied.view.state.revision);
    try eq(1, applied.view.state.undo_count);
    try eq(Status.ok, native.slopifc_native_edit_undo(owner, null, &result, null));
    try eq(5, result.?.view.state.entity_count);
    result.?.release();
    try eq(Status.ok, native.slopifc_native_edit_redo(owner, null, &result, null));
    try eq(3, result.?.view.state.entity_count);
    result.?.release();
    native.slopifc_native_edit_close(owner);
    for ([_]*Result{ preview, applied }, 0..) |handle, i| {
        var view: helpers.HelperView = undefined;
        try eq(Status.ok, helpers.slopifc_native_edit_result_helper_view(handle, &view, @sizeOf(helpers.HelperView)));
        try eq(i, view.applied);
        try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, view.removed_ids.?[0..view.removed_count]);
        try std.testing.expectEqualSlices(u64, &.{5}, view.updated_ids.?[0..view.updated_count]);
        var parts: ?[*]const u64 = undefined;
        var count: u64 = undefined;
        try eq(Status.ok, helpers.slopifc_native_edit_result_surviving_part_ids(handle, &parts, &count));
        try expect(parts == null and count == 0);
    }
}

const stair_records =
    \\#24=IFCSTAIR('0000000000000000000024',$,'Stair',$,$,$,$,$,$);
    \\#26=IFCSTAIRFLIGHT('0000000000000000000026',$,'Flight',$,$,$,$,$,$,$,$,$,$);
    \\#27=IFCRELAGGREGATES('0000000000000000000027',$,$,$,#24,(#26));
    \\
;

test "surviving part IDs belong to the removal result after undo and owner release" {
    try expect(native.slopifc_native_edit_features() & helpers.feature_surviving_part_ids != 0);
    const read = helpers.slopifc_native_edit_result_surviving_part_ids;
    const owner = try openRecords(stair_records);
    var result: ?*Result = null;
    var parts: ?[*]const u64 = undefined;
    var count: u64 = undefined;
    try eq(Status.invalid_argument, read(null, &parts, &count));
    try eq(Status.stale_revision, helpers.slopifc_native_edit_remove_product(owner, 24, 0, &.{ .flags = helpers.flag_expected, .expected_revision = 1 }, &result, null));
    try expect(result == null);
    try eq(Status.referrers_blocked, helpers.slopifc_native_edit_remove_product(owner, 24, helpers.product_placement, null, &result, null));
    try expect(result == null);
    try eq(Status.ok, helpers.slopifc_native_edit_remove_product(owner, 24, 0, &.{ .flags = helpers.flag_dry_run }, &result, null));
    const preview = result.?;
    defer preview.release();
    try eq(Status.ok, helpers.slopifc_native_edit_remove_products(owner, &.{24}, 1, 0, null, &result, null));
    const applied = result.?;
    defer applied.release();
    try eq(2, applied.view.change.touched_count);
    try eq(Status.ok, native.slopifc_native_edit_undo(owner, null, &result, null));
    try eq(Status.invalid_argument, read(result, &parts, &count));
    result.?.release();
    close(owner);
    for ([_]*Result{ preview, applied }) |handle| {
        try eq(Status.invalid_argument, read(handle, null, &count));
        try eq(Status.invalid_argument, read(handle, &parts, null));
        try eq(Status.ok, read(handle, &parts, &count));
        try std.testing.expectEqualSlices(u64, &.{26}, parts.?[0..count]);
    }
}

test "survivor result allocation failure cannot publish a partial removal" {
    const heap = &session.test_heap;
    defer heap.fail_index = std.math.maxInt(usize);
    var refused: usize = 0;
    for (0..1000) |n| {
        const owner = try openRecords(stair_records);
        defer close(owner);
        var result: ?*Result = null;
        heap.has_induced_failure = false;
        heap.fail_index = heap.alloc_index + n;
        const status = helpers.slopifc_native_edit_remove_product(owner, 24, 0, null, &result, null);
        heap.fail_index = std.math.maxInt(usize);
        if (status == .ok) {
            defer result.?.release();
            var parts: ?[*]const u64 = undefined;
            var count: u64 = undefined;
            try eq(Status.ok, helpers.slopifc_native_edit_result_surviving_part_ids(result, &parts, &count));
            try std.testing.expectEqualSlices(u64, &.{26}, parts.?[0..count]);
            try eq(1, result.?.view.state.undo_count);
            if (heap.has_induced_failure) continue;
            try expect(refused > 0);
            return;
        }
        refused += 1;
        try eq(Status.out_of_memory, status);
        try expect(result == null and owner.overlay.pending == null);
        try eq(0, owner.overlay.revision);
        try eq(0, owner.state().undo_count);
        try eq(3, owner.state().entity_count);
    }
    return error.TestUnexpectedResult;
}

test "edits refuse records with missing attributes instead of reading past them" {
    // The wall reads P from its type; #6 is a same-named set without HasProperties.
    const short_set = try openRecords(
        \\#1=IFCWALL('0000000000000000000001',$,'W',$,$,$,$,$,$);
        \\#2=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('a'),$);
        \\#3=IFCPROPERTYSET('0000000000000000000003',$,'Pset_X',$,(#2));
        \\#4=IFCWALLTYPE('0000000000000000000004',$,'T',$,$,(#3),$,$,$,.STANDARD.);
        \\#5=IFCRELDEFINESBYTYPE('0000000000000000000005',$,$,$,(#1),#4);
        \\#6=IFCPROPERTYSET('0000000000000000000006',$,'Pset_X',$);
        \\#7=IFCRELDEFINESBYPROPERTIES('0000000000000000000007',$,$,$,(#1),#6);
        \\
    );
    defer close(short_set);
    try expect(setProperty(short_set, 1, "Pset_X", "P") != .ok);
    var edit: helpers.PropertyEdit = .{ .products = &.{1}, .product_count = 1, .property_set = 3, .property = 2, .value = .from(golden_name) };
    var result: ?*Result = null;
    try expect(helpers.slopifc_native_edit_set_property_value(short_set, &edit, null, &result, null) != .ok);

    const short_relationships = try openRecords(
        \\#1=IFCWALL('0000000000000000000001',$,'W',$,$,$,$,$,$);
        \\#2=IFCWALL('0000000000000000000002',$,'V',$,$,$,$,$,$);
        \\#3=IFCRELDEFINESBYPROPERTIES('0000000000000000000003',$,$,$,(#1));
        \\#4=IFCRELDEFINESBYTYPE('0000000000000000000004',$,$,$,(#1));
        \\
    );
    defer close(short_relationships);
    const members: helpers.MembershipEdit = .{ .relationship = 3, .add = &.{2}, .add_count = 1 };
    try expect(helpers.slopifc_native_edit_update_relationship_members(short_relationships, @ptrCast(&members), 1, null, &result, null) != .ok);
    // Role 4 is the assigned type: a relationship that names none gives none.
    try eq(Status.ok, helpers.slopifc_native_edit_reference_owners(short_relationships, 1, 4, null, &result, null));
    result.?.release();
    result = null;

    // The set names itself, so it is both the record to delete and its own child.
    const own_child = try openRecords(
        \\#1=IFCWALL('0000000000000000000001',$,'W',$,$,$,$,$,$);
        \\#3=IFCPROPERTYSET('0000000000000000000003',#3,'Pset_X',$,(#3));
        \\#7=IFCRELDEFINESBYPROPERTIES('0000000000000000000007',$,$,$,(#1),#3);
        \\
    );
    defer close(own_child);
    if (helpers.slopifc_native_edit_drop_property_set(own_child, 3, 2, null, 0, null, &result, null) == .ok) result.?.release();
}

test "a command list on one shared property set writes its relationship once" {
    const count = 400;
    var records: std.Io.Writer.Allocating = .init(a);
    defer records.deinit();
    const w = &records.writer;
    try w.writeAll("#1=IFCPROPERTYSINGLEVALUE('P',$,IFCLABEL('v'),$);\n#2=IFCPROPERTYSET('0000000000000000000002',$,'S',$,(#1));\n#3=IFCRELDEFINESBYPROPERTIES('0000000000000000000003',$,$,$,(");
    for (0..count) |i| try w.print("{s}#{d}", .{ if (i == 0) "" else ",", 1000 + i });
    try w.writeAll("),#2);\n");
    for (0..count) |i| try w.print("#{d}=IFCWALL('000000000000000000{d:0>4}',$,'w',$,$,$,$,$,$);\n", .{ 1000 + i, 1000 + i });
    const owner = try openRecords(records.written());
    defer close(owner);

    // Every wall but the last gets its own value, so each leaves the shared set.
    var edits: [count - 1]commands.Command = undefined;
    for (&edits, 0..) |*command, i| command.* = .{
        .kind = 3,
        .express_id = 1000 + i,
        .set_name = .from("S"),
        .property_name = .from("P"),
        .value = .from(golden_name),
    };
    var result: ?*Result = null;
    try eq(Status.ok, commands.slopifc_native_edit_apply_commands(owner, &edits, edits.len, null, &result, null));
    result.?.release();

    var relationship_writes: usize = 0;
    for (owner.overlay.history.items) |transaction| for (transaction.changes.items) |change| {
        if (change.entity == 3) relationship_writes += 1;
    };
    try eq(@as(usize, 1), relationship_writes);
    const row = (try @import("edit/checks.zig").rowForId(&owner.overlay, owner.base(), 3)).?;
    const text = owner.overlay.bytes(owner.base(), owner.overlay.state(owner.base(), row).record);
    try expect(std.mem.indexOf(u8, text, "(#1399)") != null);
    // The wall that stayed keeps the shared value.
    try eq(Status.ok, setProperty(owner, 1399, "S", "P"));
}

test "one value and one type check read committed and edited records" {
    const owner = try model();
    defer close(owner);
    for ([_][]const u8{ "Before", "New" }) |name| {
        var value: @import("c_abi.zig").Value = .{};
        var storage: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_value(owner, wall, &.{2}, 1, &value, &storage, null));
        // The descriptor stays readable when the record changes, because the result owns the text.
        if (std.mem.eql(u8, name, "Before")) try editName(owner);
        defer storage.?.release();
        try std.testing.expectEqualStrings(name, value.value.text_ptr.?[0..value.value.text_len]);
    }
    var value: @import("c_abi.zig").Value = .{};
    var storage: ?*Result = null;
    // A list only counts its children, and a value without text has no storage.
    try eq(Status.ok, native.slopifc_native_edit_value(owner, 2, &.{0}, 1, &value, &storage, null));
    try expect(storage == null and value.value.child_count == 2);
    try eq(Status.ok, native.slopifc_native_edit_value(owner, 2, &.{ 0, 1 }, 2, &value, &storage, null));
    try expect(storage == null and value.value.real == 2);
    try eq(Status.unknown_entity, native.slopifc_native_edit_value(owner, 99, &.{0}, 1, &value, &storage, null));
    try eq(Status.attribute_index, native.slopifc_native_edit_value(owner, wall, &.{99}, 1, &value, &storage, null));
    try expect(storage == null);

    var yes: u32 = undefined;
    for ([_]struct { []const u8, u32 }{ .{ "IfcWall", 1 }, .{ "IFCPRODUCT", 1 }, .{ "ifcslab", 0 }, .{ "NoSuchType", 0 } }) |case| {
        try eq(Status.ok, native.slopifc_native_edit_is_a(owner, wall, case[0].ptr, case[0].len, &yes, null));
        try eq(case[1], yes);
    }
    try eq(Status.unknown_entity, native.slopifc_native_edit_is_a(owner, 99, "IfcWall", 7, &yes, null));
}

test "metadata of many entities stops when its token is requested" {
    const owner = try model();
    defer close(owner);
    var token: ?*session.Cancellation = null;
    try eq(Status.ok, native.slopifc_native_edit_cancel_create(&token));
    defer native.slopifc_native_edit_cancel_release(token);
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_project_metadata(owner, &.{ wall, 2 }, 2, token, &result, null));
    result.?.release();
    native.slopifc_native_edit_cancel_request(token);
    result = null;
    try eq(Status.cancelled, native.slopifc_native_edit_project_metadata(owner, &.{ wall, 2 }, 2, token, &result, null));
    try expect(result == null);
}

test "opening a path longer than 32,767 bytes returns an io_error instead of crashing (#185)" {
    const long_path = try a.alloc(u8, 40_000);
    defer a.free(long_path);
    @memset(long_path, 'x');
    var handle: ?*session.Owner = null;
    var err_handle: ?*native.testing.EditError = null;
    const status = native.slopifc_native_edit_open_path(long_path.ptr, long_path.len, null, &handle, &err_handle);
    try eq(Status.io_error, status);
    try expect(handle == null);
    try expect(err_handle != null);
    defer native.slopifc_native_edit_error_release(err_handle);
    var view: native.testing.EditErrorView = undefined;
    try eq(Status.ok, native.slopifc_native_edit_error_view(err_handle, &view, @sizeOf(@TypeOf(view))));
    const reason = view.reason.ptr.?[0..@intCast(view.reason.len)];
    try expect(std.mem.startsWith(u8, reason, "NameTooLong:"));

    // Truncated multibyte UTF-8 tail must return BadPathName without panicking in calcUtf16LeLen.
    const owner = try model();
    defer close(owner);
    const bad_utf8 = [_]u8{ 'a', 0xe2 };
    try std.testing.expectError(error.BadPathName, session.readSource(owner, &bad_utf8, null));
}
