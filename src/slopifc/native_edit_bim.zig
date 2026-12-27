//! JSON front end of BIM ABI v1 (`edit/bim_request.zig`). A request names a
//! command or query and its input fields by their Zig names:
//!
//!   {"command":"create_straight_wall","input":{"storey_id":42,"start":[0,0],...}}
//!   {"query":"recognize_wall","input":57}
//!
//! This layer converts the request to the edit Value tuple, runs the existing
//! `slopifc_native_edit_bim_command` or `_query`, and returns the encoded
//! result as JSON with the same field names. Absent `random_bytes` are drawn
//! from the OS. Revision checks, frozen models and errors are the command's own.
const std = @import("std");
const abi = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const create = @import("native_edit_create.zig");
const request = @import("edit/bim_request.zig");
const values = @import("edit/value.zig");
const wall = @import("edit/bim_wall.zig");
const site = @import("edit/bim_site.zig");
const shell = @import("edit/bim_shell.zig");
const room = @import("edit/bim_room.zig");
const ctx = @import("edit/authoring_context.zig");
const Diagnostic = @import("edit/bim_diagnostic.zig");
const V = values.Value;
const Json = std.json.Value;

fn Payload(comptime f: anytype) type {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    return @typeInfo(R).error_union.payload;
}
fn Input(comptime f: anytype) type {
    return @typeInfo(@TypeOf(f)).@"fn".param_types[1].?;
}

const W = Payload(wall.recognizeWall);
/// Query 2 encodes a tuple of these wall fields.
const WallInfo = struct {
    length: @FieldType(W, "length"),
    thickness: @FieldType(W, "thickness"),
    height: @FieldType(W, "height"),
    start_local: @FieldType(W, "start_local"),
    end_local: @FieldType(W, "end_local"),
    base_z: @FieldType(W, "base_z"),
    storey_id: @FieldType(W, "storey_id"),
    local_origin: @FieldType(W, "local_origin"),
    x_dir: @FieldType(W, "x_dir"),
    opening_ids: @FieldType(W, "opening_ids"),
    shared_representation: @FieldType(W, "shared_representation"),
    shared_placement: @FieldType(W, "shared_placement"),
};
const Query = struct { name: []const u8, opcode: i64, Input: type, Output: type };
const queries = [_]Query{
    .{ .name = "resolve", .opcode = 1, .Input = u64, .Output = Payload(ctx.resolve) },
    .{ .name = "recognize_wall", .opcode = 2, .Input = u64, .Output = WallInfo },
    .{ .name = "recognize_hosted_window", .opcode = 3, .Input = u64, .Output = Payload(wall.recognizeHostedWindow) },
    .{ .name = "recognize_storey", .opcode = 4, .Input = u64, .Output = Payload(site.recognizeStorey) },
    .{ .name = "recognize_grid", .opcode = 5, .Input = u64, .Output = Payload(site.recognizeGrid) },
    .{ .name = "recognize_slab", .opcode = 6, .Input = u64, .Output = Payload(shell.recognizeSlab) },
    .{ .name = "recognize_hosted_door", .opcode = 7, .Input = u64, .Output = Payload(wall.recognizeHostedDoor) },
    .{ .name = "recognize_space", .opcode = 8, .Input = u64, .Output = Payload(shell.recognizeSpace) },
    .{ .name = "recognize_roof", .opcode = 9, .Input = u64, .Output = Payload(shell.recognizeRoof) },
    .{ .name = "recognize_curtain_wall", .opcode = 10, .Input = u64, .Output = Payload(site.recognizeCurtainWall) },
    .{ .name = "recognize_wall_details", .opcode = 11, .Input = u64, .Output = Payload(wall.recognizeWallDetails) },
    .{ .name = "recognize_gable_roof", .opcode = 12, .Input = u64, .Output = Payload(shell.recognizeGableRoof) },
    .{ .name = "detect_room_boundary", .opcode = 13, .Input = room.RoomDetectInput, .Output = Payload(room.detectRoomBoundary) },
};

/// Enough GlobalId entropy for any command: a curtain wall of 64 x 32 panels.
const default_random_bytes = 16 * (4 + site.max_columns * (2 * site.max_rows + 2));

const ConvertError = error{ OutOfMemory, MalformedValue, EntropyUnavailable, Canceled };

// Only echo a short, printable identifier. Never include input values.
fn identifier(diag: *Diagnostic, key: []const u8) void {
    var tmp: [48]u8 = undefined;
    const n = @min(key.len, tmp.len);
    for (key[0..n], 0..) |ch, i| tmp[i] = if (std.ascii.isAlphanumeric(ch) or ch == '_') ch else '?';
    if (key.len > n) diag.prepend("...");
    diag.prepend(if (n == 0) "<empty>" else tmp[0..n]);
}

fn checkFields(comptime T: type, object: std.json.ObjectMap, diag: *Diagnostic) !void {
    const fields = @typeInfo(T).@"struct".field_names;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        inline for (fields) |name| {
            if (std.mem.eql(u8, name, key)) break;
        } else {
            const list = comptime Diagnostic.names(fields);
            const shown = comptime if (list.len <= 140) list else list[0..std.mem.lastIndexOfScalar(u8, list[0..137], ',').?] ++ "...";
            diag.prepend(shown);
            diag.prepend(": unknown field, expected one of ");
            identifier(diag, key);
            diag.prepend(".");
            return error.MalformedValue;
        }
    }
}

fn toValue(comptime T: type, al: std.mem.Allocator, j: Json, comptime random: bool, diag: *Diagnostic) ConvertError!V {
    errdefer diag.expected(if (random) "a base64 string of random bytes" else comptime Diagnostic.describe(T));
    if (random) {
        const text = switch (j) {
            .string => |s| s,
            else => return error.MalformedValue,
        };
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(text) catch return error.MalformedValue;
        const data = try al.alloc(u8, size);
        decoder.decode(data, text) catch return error.MalformedValue;
        return .{ .binary = .{ .data = data, .bit_length = @as(u64, data.len) * 8 } };
    }
    if (T == u32) return switch (j) {
        .integer => |n| if (std.math.cast(u32, n)) |v| .{ .integer = v } else error.MalformedValue,
        else => error.MalformedValue,
    };
    if (T == u64) return switch (j) {
        .integer => |n| if (n > 0) .{ .ref = @intCast(n) } else error.MalformedValue,
        .number_string, .string => |s| blk: {
            const parsed = std.fmt.parseInt(u64, s, 10) catch return error.MalformedValue;
            break :blk if (parsed > 0) .{ .ref = parsed } else error.MalformedValue;
        },
        else => error.MalformedValue,
    };
    if (T == f64) return switch (j) {
        .integer => |n| .{ .real64 = @floatFromInt(n) },
        .float => |f| .{ .real64 = f },
        .number_string => |s| .{ .real64 = std.fmt.parseFloat(f64, s) catch return error.MalformedValue },
        else => error.MalformedValue,
    };
    if (T == bool) return switch (j) {
        .bool => |b| .{ .boolean = b },
        else => error.MalformedValue,
    };
    if (T == []const u8) return switch (j) {
        .string => |s| .{ .string = s },
        else => error.MalformedValue,
    };
    switch (@typeInfo(T)) {
        .optional => |info| return if (j == .null) .omitted else toValue(info.child, al, j, false, diag),
        .@"enum" => return switch (j) {
            .string => |s| if (std.meta.stringToEnum(T, s) != null) .{ .enumeration = s } else error.MalformedValue,
            else => error.MalformedValue,
        },
        .array, .pointer => {
            const Child = std.meta.Child(T);
            const items = switch (j) {
                .array => |list| list.items,
                else => return error.MalformedValue,
            };
            if (@typeInfo(T) == .array and items.len != @typeInfo(T).array.len) return error.MalformedValue;
            const out = try al.alloc(V, items.len);
            for (items, out, 0..) |item, *slot, i| {
                errdefer diag.index(i);
                slot.* = try toValue(Child, al, item, false, diag);
            }
            return .{ .list = out };
        },
        .@"struct" => |info| {
            const object = switch (j) {
                .object => |o| o,
                else => return error.MalformedValue,
            };
            try checkFields(T, object, diag);
            const out = try al.alloc(V, info.field_names.len);
            inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                errdefer diag.field(name);
                const random_field = comptime std.mem.eql(u8, name, "random_bytes");
                out[i] = if (object.get(name)) |field| (if (field == .null) .omitted else try toValue(Field, al, field, random_field, diag)) else if (random_field) blk: {
                    const data = try al.alloc(u8, default_random_bytes);
                    try session.randomSecure(data);
                    break :blk .{ .binary = .{ .data = data, .bit_length = @as(u64, data.len) * 8 } };
                } else .omitted;
            }
            return .{ .list = out };
        },
        else => @compileError("unsupported BIM input field " ++ @typeName(T)),
    }
}

fn writeString(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.value(s, .{}, w);
}

fn writeJson(comptime T: type, w: *std.Io.Writer, v: V) (std.Io.Writer.Error || error{MalformedValue})!void {
    if (T == u32) return if (v == .integer) w.print("{d}", .{v.integer}) else error.MalformedValue;
    if (T == u64) return switch (v) {
        .omitted => w.writeAll("0"),
        .ref => |id| w.print("{d}", .{id}),
        else => error.MalformedValue,
    };
    if (T == f64) return if (v == .real64) w.print("{d}", .{v.real64}) else error.MalformedValue;
    if (T == bool) return if (v == .boolean) w.writeAll(if (v.boolean) "true" else "false") else error.MalformedValue;
    if (T == []const u8) return if (v == .string) writeString(w, v.string) else error.MalformedValue;
    switch (@typeInfo(T)) {
        .optional => |info| return if (v == .omitted) w.writeAll("null") else writeJson(info.child, w, v),
        .array, .pointer => {
            if (v != .list) return error.MalformedValue;
            try w.writeByte('[');
            for (v.list, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try writeJson(std.meta.Child(T), w, item);
            }
            try w.writeByte(']');
        },
        .@"struct" => |info| {
            if (v != .list or v.list.len != info.field_names.len) return error.MalformedValue;
            try w.writeByte(if (info.is_tuple) '[' else '{');
            inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                if (i != 0) try w.writeByte(',');
                if (!info.is_tuple) {
                    try writeString(w, name);
                    try w.writeByte(':');
                }
                try writeJson(Field, w, v.list[i]);
            }
            try w.writeByte(if (info.is_tuple) ']' else '}');
        },
        else => @compileError("unsupported BIM result field " ++ @typeName(T)),
    }
}

const Prepared = struct { encoded: []u8, command: bool, index: usize };

fn prepare(al: std.mem.Allocator, bytes: []const u8, diag: *Diagnostic) ConvertError!Prepared {
    const parsed = std.json.parseFromSliceLeaky(Json, al, bytes, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedValue;
    const object = switch (parsed) {
        .object => |o| o,
        else => return error.MalformedValue,
    };
    const input = object.get("input") orelse return error.MalformedValue;
    const command = object.get("command");
    const query = object.get("query");
    if ((command == null) == (query == null) or object.count() != 2) return error.MalformedValue;
    const name = switch (command orelse query.?) {
        .string => |s| s,
        else => return error.MalformedValue,
    };
    var payload: V = undefined;
    var opcode: i64 = 0;
    var index: usize = 0;
    if (command != null) {
        inline for (request.command_names, 0..) |label, i| {
            const handler = @field(request.commands, label);
            if (opcode == 0 and std.mem.eql(u8, name, label)) {
                errdefer diag.prepend(label);
                const In = Input(handler);
                // Scalar-ID wall commands (`unjoin_wall`, `unclip_wall`) accept either a bare
                // entity ID or `{"wall_id": id}` like every other wall command.
                if (In == u64 and input == .object) {
                    try checkFields(struct { wall_id: u64 }, input.object, diag);
                    errdefer diag.field("wall_id");
                    payload = try toValue(u64, al, input.object.get("wall_id") orelse .null, false, diag);
                } else {
                    payload = try toValue(In, al, input, false, diag);
                }
                opcode = i + 1;
                index = i;
            }
        }
        if (opcode == 0) {
            diag.prepend(": unknown BIM command, expected a command such as create_straight_wall");
            identifier(diag, name);
            return error.MalformedValue;
        }
    } else inline for (queries, 0..) |q, i| {
        if (opcode == 0 and std.mem.eql(u8, name, q.name)) {
            // Keep query errors unchanged.
            var ignored: Diagnostic = .{};
            payload = try toValue(q.Input, al, input, false, &ignored);
            opcode = q.opcode;
            index = i;
        }
    }
    if (opcode == 0) return error.MalformedValue;
    const tuple = try al.alloc(V, 2);
    tuple[0] = .{ .integer = opcode };
    tuple[1] = payload;
    const encoded = values.encode(al, .{ .list = tuple }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedValue;
    return .{ .encoded = encoded, .command = command != null, .index = index };
}

fn json(al: std.mem.Allocator, prepared: Prepared, encoded: []const u8) ![]u8 {
    var decoded = try values.decode(al, encoded);
    defer decoded.deinit();
    var out: std.Io.Writer.Allocating = .init(session.a);
    defer out.deinit();
    if (prepared.command) {
        inline for (request.command_names, 0..) |label, i| if (i == prepared.index) try writeJson(Payload(@field(request.commands, label)), &out.writer, decoded.value);
    } else inline for (queries, 0..) |q, i| if (i == prepared.index) try writeJson(q.Output, &out.writer, decoded.value);
    return out.toOwnedSlice();
}

/// Runs one named BIM command or query. The result's bytes are its JSON; a
/// command's result also carries the published state and change like every
/// other mutation. Options are the command's (expected revision, cancellation).
pub export fn slopifc_native_edit_bim_execute(owner: ?*session.Owner, request_json: ?[*]const u8, request_len: u64, input: ?*const abi.Options, out: ?*?*session.Result, err_out: ?*?*abi.Error) abi.Status {
    abi.reset(err_out);
    const target = out orelse return abi.fail(err_out, error.InvalidArgument, .{});
    target.* = null;
    const ptr = request_json orelse return abi.fail(err_out, error.InvalidArgument, .{});
    if (request_len == 0 or request_len > 4 * 1024 * 1024) return abi.fail(err_out, error.InvalidArgument, .{});
    var arena = std.heap.ArenaAllocator.init(session.a);
    defer arena.deinit();
    const al = arena.allocator();
    var diag: Diagnostic = .{};
    const prepared = prepare(al, ptr[0..@intCast(request_len)], &diag) catch |err| return abi.fail(err_out, err, .{
        .detail_message = if (err == error.MalformedValue and diag.text().len != 0) diag.text() else null,
    });
    // Pre-allocate a fallback JSON payload before running a mutating command so
    // a committed revision is never reported as a failed call if response encoding fails (M1).
    var committed_fallback: ?[]u8 = if (prepared.command)
        session.a.dupe(u8, "{\"committed\":true,\"encoding_error\":true}") catch return abi.fail(err_out, error.OutOfMemory, .{})
    else
        null;
    defer if (committed_fallback) |fb| session.a.free(fb);
    const call = if (prepared.command) &create.slopifc_native_edit_bim_command else &create.slopifc_native_edit_bim_query;
    var result: ?*session.Result = null;
    const status = call(owner, 1, prepared.encoded.ptr, prepared.encoded.len, input, &result, err_out);
    if (status != .ok) return status;
    const owned = result.?;
    const text = json(al, prepared, owned.bytes) catch |err| blk: {
        if (committed_fallback) |fb| {
            committed_fallback = null;
            break :blk fb;
        }
        owned.release();
        return abi.fail(err_out, err, .{});
    };
    session.a.free(owned.bytes);
    owned.bytes = text;
    owned.view.bytes = .from(text);
    target.* = owned;
    return .ok;
}

test "BIM JSON authors a wall with a window and a slab, and recognizes the wall" {
    const native = abi.testing;
    var model: ?*session.Owner = null;
    try std.testing.expectEqual(native.EditStatus.ok, create.slopifc_native_edit_create(0, "2026-12-13T00:00:00Z", 20, null, &model, null));
    const owner = model.?;
    defer {
        abi.slopifc_native_edit_close(owner);
        abi.slopifc_native_edit_release(owner);
    }
    var boot: create.Bootstrap = .{ .flags = 1, .project_name = .from("BIM"), .site = .from("Site"), .building = .from("Building"), .storey = .from("Ground") };
    var result: ?*session.Result = null;
    try std.testing.expectEqual(native.EditStatus.ok, create.slopifc_native_edit_bootstrap(owner, &boot, null, &result, null));
    const storey = result.?.created.?.bootstrap.storey;
    result.?.release();

    var buffer: [512]u8 = undefined;
    const wall_text = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_straight_wall\",\"input\":{{\"storey_id\":{d},\"start\":[0,0],\"end\":[5,0],\"base_z\":0,\"thickness\":0.2,\"height\":3,\"name\":\"Wall\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, wall_text.ptr, wall_text.len, null, &result, null));
    const wall_json = result.?.bytes;
    try std.testing.expect(std.mem.startsWith(u8, wall_json, "{\"wall_id\":"));
    try std.testing.expectEqual(@as(u64, 1), result.?.view.state.revision - 1);
    const id = try std.fmt.parseInt(u64, wall_json[11..std.mem.indexOfScalar(u8, wall_json, ',').?], 10);
    result.?.release();

    const window = try std.fmt.bufPrint(&buffer, "{{\"command\":\"place_hosted_window\",\"input\":{{\"wall_id\":{d},\"offset_along_wall\":1,\"sill_height\":0.9,\"width\":1.2,\"height\":1.2,\"frame_width\":0.05,\"frame_depth\":0.08,\"name\":\"W1\"}}}}", .{id});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, window.ptr, window.len, null, &result, null));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"window_id\":0") == null);
    result.?.release();

    const slab = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_slab\",\"input\":{{\"storey_id\":{d},\"outline\":[[0,0],[5,0],[5,4],[0,4]],\"base_z\":-0.2,\"thickness\":0.2,\"name\":\"Floor\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, slab.ptr, slab.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"id\":"));
    result.?.release();

    const query = try std.fmt.bufPrint(&buffer, "{{\"query\":\"recognize_wall\",\"input\":{d}}}", .{id});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, query.ptr, query.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"length\":5,\"thickness\":0.2,\"height\":3,"));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"opening_ids\":[") != null);
    result.?.release();

    // Unknown fields, names and stale revisions are refused before anything is staged.
    var failure: ?*abi.Error = null;
    const unknown = "{\"command\":\"create_straight_wall\",\"input\":{\"storey\":1}}";
    try std.testing.expectEqual(native.EditStatus.invalid_value, slopifc_native_edit_bim_execute(owner, unknown, unknown.len, null, &result, &failure));
    try std.testing.expect(std.mem.containsAtLeast(u8, try failure.?.view.reason.slice(), 1, "create_straight_wall.storey: unknown field"));
    abi.slopifc_native_edit_error_release(failure);
    const stale: native.EditOptions = .{ .flags = 1, .expected_revision = 1 };
    const again = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_slab\",\"input\":{{\"storey_id\":{d},\"outline\":[[0,0],[1,0],[1,1]],\"base_z\":0,\"thickness\":0.2}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.stale_revision, slopifc_native_edit_bim_execute(owner, again.ptr, again.len, &stale, &result, null));
    try std.testing.expect(result == null);
}

test "BIM JSON queries all return named objects and unjoin/unclip accept wall_id or scalar (#189, #191)" {
    comptime {
        for (queries) |q| {
            const info = @typeInfo(q.Output);
            if (info != .@"struct" or info.@"struct".is_tuple)
                @compileError("BIM query " ++ q.name ++ " must return a named struct");
        }
        for (request.command_names) |label| {
            const out_t = Payload(@field(request.commands, label));
            const info = @typeInfo(out_t);
            if (info != .@"struct" or info.@"struct".is_tuple)
                @compileError("BIM command " ++ label ++ " must return a named struct");
        }
    }

    const native = abi.testing;
    var model: ?*session.Owner = null;
    try std.testing.expectEqual(native.EditStatus.ok, create.slopifc_native_edit_create(0, "2026-12-13T00:00:00Z", 20, null, &model, null));
    const owner = model.?;
    defer {
        abi.slopifc_native_edit_close(owner);
        abi.slopifc_native_edit_release(owner);
    }
    var boot: create.Bootstrap = .{ .flags = 1, .project_name = .from("BIM"), .site = .from("Site"), .building = .from("Building"), .storey = .from("Ground") };
    var result: ?*session.Result = null;
    try std.testing.expectEqual(native.EditStatus.ok, create.slopifc_native_edit_bootstrap(owner, &boot, null, &result, null));
    const storey = result.?.created.?.bootstrap.storey;
    result.?.release();

    var buffer: [512]u8 = undefined;
    const w1_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_straight_wall\",\"input\":{{\"storey_id\":{d},\"start\":[0,0],\"end\":[4,0],\"base_z\":0,\"thickness\":0.2,\"height\":3,\"name\":\"A\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, w1_req.ptr, w1_req.len, null, &result, null));
    const wall_a = try std.fmt.parseInt(u64, result.?.bytes[11..std.mem.indexOfScalar(u8, result.?.bytes, ',').?], 10);
    result.?.release();

    const w2_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_straight_wall\",\"input\":{{\"storey_id\":{d},\"start\":[4,0],\"end\":[4,3],\"base_z\":0,\"thickness\":0.2,\"height\":3,\"name\":\"B\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, w2_req.ptr, w2_req.len, null, &result, null));
    const wall_b = try std.fmt.parseInt(u64, result.?.bytes[11..std.mem.indexOfScalar(u8, result.?.bytes, ',').?], 10);
    result.?.release();

    const join_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"join_walls\",\"input\":{{\"wall_a_id\":{d},\"wall_b_id\":{d}}}}}", .{ wall_a, wall_b });
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, join_req.ptr, join_req.len, null, &result, null));
    result.?.release();

    // #191: recognize_wall_details returns a JSON object with named fields.
    const details_req = try std.fmt.bufPrint(&buffer, "{{\"query\":\"recognize_wall_details\",\"input\":{d}}}", .{wall_a});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, details_req.ptr, details_req.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"wall_id\":"));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"connected_wall_ids\":[") != null);
    result.?.release();

    // #189: unjoin_wall accepts {"wall_id": ...} as well as bare scalar ID, and refuses unknown keys.
    const bad_unjoin = try std.fmt.bufPrint(&buffer, "{{\"command\":\"unjoin_wall\",\"input\":{{\"id\":{d}}}}}", .{wall_a});
    try std.testing.expectEqual(native.EditStatus.invalid_value, slopifc_native_edit_bim_execute(owner, bad_unjoin.ptr, bad_unjoin.len, null, &result, null));

    const obj_unjoin = try std.fmt.bufPrint(&buffer, "{{\"command\":\"unjoin_wall\",\"input\":{{\"wall_id\":{d}}}}}", .{wall_a});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, obj_unjoin.ptr, obj_unjoin.len, null, &result, null));
    result.?.release();

    const scalar_unjoin = try std.fmt.bufPrint(&buffer, "{{\"command\":\"unjoin_wall\",\"input\":{d}}}", .{wall_a});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, scalar_unjoin.ptr, scalar_unjoin.len, null, &result, null));
    result.?.release();

    // #191: recognize_slab, recognize_space, recognize_roof return JSON objects with named fields.
    const slab_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_slab\",\"input\":{{\"storey_id\":{d},\"outline\":[[0,0],[5,0],[5,4]],\"base_z\":0,\"thickness\":0.25,\"name\":\"S\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, slab_req.ptr, slab_req.len, null, &result, null));
    const slab_id = try std.fmt.parseInt(u64, result.?.bytes[6 .. result.?.bytes.len - 1], 10);
    result.?.release();
    const r_slab = try std.fmt.bufPrint(&buffer, "{{\"query\":\"recognize_slab\",\"input\":{d}}}", .{slab_id});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, r_slab.ptr, r_slab.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"slab_id\":"));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"thickness\":0.25") != null);
    result.?.release();

    const space_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_space\",\"input\":{{\"storey_id\":{d},\"outline\":[[0,0],[5,0],[5,4]],\"base_z\":0,\"height\":2.5,\"name\":\"Room\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, space_req.ptr, space_req.len, null, &result, null));
    const space_id = try std.fmt.parseInt(u64, result.?.bytes[6 .. result.?.bytes.len - 1], 10);
    result.?.release();
    const r_space = try std.fmt.bufPrint(&buffer, "{{\"query\":\"recognize_space\",\"input\":{d}}}", .{space_id});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, r_space.ptr, r_space.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"space_id\":"));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"height\":2.5") != null);
    result.?.release();

    const roof_req = try std.fmt.bufPrint(&buffer, "{{\"command\":\"create_roof\",\"input\":{{\"storey_id\":{d},\"outline\":[[0,0],[5,0],[5,4]],\"eave_z\":2.5,\"thickness\":0.25,\"pitch_radians\":0.3,\"name\":\"R\"}}}}", .{storey});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, roof_req.ptr, roof_req.len, null, &result, null));
    const roof_id = try std.fmt.parseInt(u64, result.?.bytes[6 .. result.?.bytes.len - 1], 10);
    result.?.release();
    const r_roof = try std.fmt.bufPrint(&buffer, "{{\"query\":\"recognize_roof\",\"input\":{d}}}", .{roof_id});
    try std.testing.expectEqual(native.EditStatus.ok, slopifc_native_edit_bim_execute(owner, r_roof.ptr, r_roof.len, null, &result, null));
    try std.testing.expect(std.mem.startsWith(u8, result.?.bytes, "{\"roof_id\":"));
    try std.testing.expect(std.mem.indexOf(u8, result.?.bytes, "\"pitch_radians\":") != null);
    result.?.release();
}
