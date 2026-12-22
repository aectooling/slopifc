const std = @import("std");
const builtin = @import("builtin");
const native = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const publication = @import("native_edit_path.zig");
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

fn expectNoReplaceCollision(result: anyerror!publication.Result, supported: bool) !void {
    const installed = result catch |err| {
        // Some providers report the existing entry before checking whether
        // they can honor the no-replace flag for an absent destination.
        if (err == error.DestinationExists or (!supported and err == error.UnsupportedOperation)) return;
        return err;
    };
    installed.receipt.release();
    installed.outcome.release();
    return error.TestExpectedError;
}

test "save atomic no-replace collision leaves earlier generation and bytes intact" {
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
        var receipt: ?*publication.Receipt = null;
        const options: Options = .{ .flags = 2 }; // SLOPIFC_EDIT_NO_REPLACE
        try eq(Status.unsupported_operation, native.slopifc_native_edit_save_publish_path(
            first,
            name.ptr,
            name.len,
            &options,
            &result,
            &receipt,
            null,
        ));
        try expect(result == null and receipt == null);
        try box.only(&.{});
    }
    const good = try publication.publish(first, name, .{ .replace = !supported });
    defer good.receipt.release();
    defer good.outcome.release();
    try expect(good.cause == null);
    try expectNoReplaceCollision(publication.publish(second, name, .{ .replace = false }), supported);
    const status = try publication.observe(good.receipt, .{}, false);
    defer status.outcome.release();
    try expect(status.cause == null);
    const replacement = try publication.publish(first, name, .{});
    defer replacement.receipt.release();
    defer replacement.outcome.release();
    try expect(replacement.cause == null);
    try eq(good.outcome.view.generation + 1, replacement.outcome.view.generation);
    try std.testing.expectEqualSlices(u8, &good.outcome.view.sha256, &replacement.outcome.view.sha256);
    try expect(!first.overlay.dirty());
    const old = try publication.observe(good.receipt, .{}, false);
    defer old.outcome.release();
    try eq(error.Superseded, old.cause.?);
    try box.only(&.{"target.ifc"});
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
