//! BIM ABI v1 uses the edit Value codec. Structs are fixed-order tuples.
const deps = @import("bim_common.zig").deps;
const std = @import("std");
const b = @import("bim_wall.zig");
const site = @import("bim_site.zig");
const shell = @import("bim_shell.zig");
const assign = @import("bim_assign.zig");
const room = @import("bim_room.zig");
const ctx = @import("authoring_context.zig");
const values = deps.value;
const Diagnostic = @import("bim_diagnostic.zig");
const V = values.Value;
const Graph = ctx.Graph;
pub const byog = @import("byog.zig");

noinline fn read(a: std.mem.Allocator, comptime T: type, v: V, diag: *Diagnostic) error{ OutOfMemory, MalformedValue }!T {
    @branchHint(.cold);
    errdefer diag.expected(comptime Diagnostic.describe(T));
    if (T == u32) return if (v == .integer) std.math.cast(u32, v.integer) orelse error.MalformedValue else error.MalformedValue;
    if (T == bool) return if (v == .boolean) v.boolean else error.MalformedValue;
    if (T == u64) return if (v == .ref) v.ref else error.MalformedValue;
    if (T == f64) return if (v == .real64) v.real64 else error.MalformedValue;
    if (T == []const u8) return if (v == .string) v.string else error.MalformedValue;
    switch (@typeInfo(T)) {
        .optional => |info| return if (v == .omitted) null else try read(a, info.child, v, diag),
        .pointer => |info| {
            if (info.size != .slice or v != .list) return error.MalformedValue;
            const slice = try a.alloc(info.child, v.list.len);
            for (slice, v.list, 0..) |*slot, item, i| {
                errdefer diag.index(i);
                slot.* = try read(a, info.child, item, diag);
            }
            return slice;
        },
        .array => |info| {
            if (v != .list or v.list.len != info.len) return error.MalformedValue;
            var result: T = undefined;
            for (&result, v.list, 0..) |*slot, item, i| {
                errdefer diag.index(i);
                slot.* = try read(a, info.child, item, diag);
            }
            return result;
        },
        .@"enum" => return if (v == .enumeration) std.meta.stringToEnum(T, v.enumeration) orelse error.MalformedValue else error.MalformedValue,
        .@"struct" => {
            var result: T = undefined;
            try readFields(a, v, @ptrCast(&result), comptime fieldsFor(T), diag);
            return result;
        },
        else => @compileError("unsupported BIM input type"),
    }
}

// The field table preserves declaration (wire) order independently of Zig's
// native layout. Reusing scalar decoders keeps large BIM tuples inexpensive.
const DecodeError = error{ OutOfMemory, MalformedValue };
/// Commands by their wire name, in opcode order (opcode = index + 1).
pub const commands = .{ .create_straight_wall = b.createStraightWall, .place_hosted_window = b.placeHostedWindow, .update_wall = b.updateWall, .update_hosted_window = b.updateHostedWindow, .create_storey = site.createStorey, .update_storey = site.updateStorey, .create_grid = site.createGrid, .update_grid = site.updateGrid, .create_slab = shell.createSlab, .update_slab = shell.updateSlab, .add_slab_void = shell.addSlabVoid, .place_hosted_door = b.placeHostedDoor, .update_hosted_door = b.updateHostedDoor, .create_space = shell.createSpace, .update_space = shell.updateSpace, .create_roof = shell.createRoof, .update_roof = shell.updateRoof, .create_curtain_wall = site.createCurtainWall, .update_curtain_wall = site.updateCurtainWall, .join_walls = b.joinWalls, .unjoin_wall = b.unjoinWall, .create_gable_roof = shell.createGableRoof, .update_gable_roof = shell.updateGableRoof, .clip_wall_to_roof = b.clipWallToRoof, .unclip_wall = b.unclipWall, .move_to_storey = @import("bim_move_to_storey.zig").moveToStorey, .move_elements = @import("bim_move_to_storey.zig").moveElements, .set_container = @import("bim_move_to_storey.zig").setContainer, .set_type = assign.setType, .set_material = assign.setMaterial };
pub const command_names = @typeInfo(@TypeOf(commands)).@"struct".field_names;
const FieldReader = struct { name: []const u8, offset: u16, codec: u8, trailing: bool };
const Decoder = *const fn (std.mem.Allocator, V, [*]u8, *Diagnostic) DecodeError!void;
fn reader(comptime T: type, comptime default: ?T, comptime binary: bool) Decoder {
    return struct {
        fn decode(a: std.mem.Allocator, v: V, dst: [*]u8, diag: *Diagnostic) DecodeError!void {
            const out: *T = @ptrCast(@alignCast(dst));
            if (default) |value| if (v == .omitted) {
                out.* = value;
                return;
            };
            if (binary) {
                errdefer diag.expected("a pool of random bytes");
                if (v != .binary or v.binary.bit_length % 8 != 0) return error.MalformedValue;
                out.* = v.binary.data;
            } else out.* = try read(a, T, v, diag);
        }
    }.decode;
}
fn fieldDecoder(comptime T: type, comptime index: usize) Decoder {
    const info = @typeInfo(T).@"struct";
    const Field = info.field_types[index];
    return reader(Field, info.field_attrs[index].defaultValue(Field), std.mem.eql(u8, info.field_names[index], "random_bytes"));
}
fn inputType(comptime command: anytype) type {
    return @typeInfo(@TypeOf(command)).@"fn".param_types[1].?;
}
// A byte index avoids two dynamic WASM relocations per tuple field.
const decoders = blk: {
    @setEvalBranchQuota(50000);
    var types: [3 + command_names.len]type = undefined;
    types[0] = site.GridAxisInput;
    types[1] = site.GridAxisUpdate;
    types[2] = room.RoomDetectInput;
    for (command_names, 0..) |name, i| types[i + 3] = inputType(@field(commands, name));
    var table: []const Decoder = &.{};
    for (types) |T| {
        if (T == u64) continue;
        for (0..@typeInfo(T).@"struct".field_names.len) |i| {
            const decode = fieldDecoder(T, i);
            if (std.mem.indexOfScalar(Decoder, table, decode) == null) table = table ++ .{decode};
        }
    }
    break :blk table;
};
fn fieldsFor(comptime T: type) []const FieldReader {
    @setEvalBranchQuota(10000);
    const info = @typeInfo(T).@"struct";
    var fields: [info.field_names.len]FieldReader = undefined;
    for (info.field_names, 0..) |name, i| fields[i] = .{
        .name = name,
        .offset = @offsetOf(T, name),
        .codec = @intCast(std.mem.indexOfScalar(Decoder, decoders, fieldDecoder(T, i)).?),
        // Older ABI v1 callers omit these trailing fields.
        .trailing = std.mem.eql(u8, name, "body_style_name") or (T == b.WallUpdate and std.mem.eql(u8, name, "joints")),
    };
    const result = fields;
    return &result;
}
noinline fn readFields(a: std.mem.Allocator, v: V, result: [*]u8, fields: []const FieldReader, diag: *Diagnostic) DecodeError!void {
    if (v != .list or v.list.len > fields.len) return error.MalformedValue;
    for (fields, 0..) |field, i| {
        const item: V = if (i < v.list.len) v.list[i] else if (field.trailing) .omitted else return error.MalformedValue;
        errdefer diag.field(field.name);
        try decoders[field.codec](a, item, result + field.offset, diag);
    }
}

const Output = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    noinline fn append(self: *Output, data: []const u8) !void {
        try self.bytes.appendSlice(self.a, data);
    }
    fn scalar(self: *Output, tag: u8, comptime T: type, n: T) !void {
        var buf: [1 + @sizeOf(T)]u8 = undefined;
        buf[0] = tag;
        std.mem.writeInt(T, buf[1..], n, .little);
        try self.append(&buf);
    }
    noinline fn write(self: *Output, x: anytype) error{ OutOfMemory, NonFiniteReal }!void {
        const T = @TypeOf(x);
        if (T == u32) return self.scalar(2, i64, x);
        if (T == []const u8) {
            try self.scalar(7, u32, @intCast(x.len));
            return self.append(x);
        }
        if (T == u64) return if (x == 0) self.append(&.{0}) else self.scalar(10, u64, x);
        if (T == f64) {
            if (!std.math.isFinite(x)) return error.NonFiniteReal;
            return self.scalar(4, u64, @bitCast(x));
        }
        if (T == bool) return self.scalar(5, u8, @intFromBool(x));
        switch (@typeInfo(T)) {
            .optional => if (x) |value| try self.write(value) else try self.append(&.{0}),
            .array, .pointer => {
                try self.scalar(12, u32, @intCast(x.len));
                for (x) |v| try self.write(v);
            },
            .@"struct" => |info| {
                try self.scalar(12, u32, info.field_names.len);
                inline for (info.field_names) |name| try self.write(@field(x, name));
            },
            else => @compileError("unsupported BIM result"),
        }
    }
};
// Preserve the original error and any structured builder context (notably
// required_bytes). Only attach detail once the command has actually failed.
noinline fn commandFailure(g: *const Graph, err: anyerror, label: []const u8, diag: *Diagnostic) void {
    const overlay = g.o.?;
    const failure = overlay.last_builder_failure orelse deps.construct.Failure{};
    var tmp: [80]u8 = undefined;
    switch (err) {
        error.MalformedValue => if (diag.text().len == 0) return,
        error.InsufficientEntropy => diag.prepend(std.fmt.bufPrint(&tmp, ".random_bytes: need at least {d} random bytes", .{failure.required_bytes}) catch unreachable),
        error.InvalidEntropyColumns => diag.prepend(".random_bytes: expected a multiple of 16 bytes"),
        error.InvalidDimensions => {
            if (failure.detail_kind == .message) {
                diag.prepend(failure.detailText());
                diag.prepend(".");
            }
            if (diag.text().len == 0) return;
        },
        else => return,
    }
    diag.prepend(label);
    overlay.last_builder_failure = failure.withMessage(diag.text());
}

/// Input is [integer opcode, payload]. Command results are encoded before commit.
pub fn run(g: *const Graph, bytes: []const u8, command: bool) ![]u8 {
    @branchHint(.cold);
    try g.requireSchema();
    if (bytes.len > 1024 * 1024) return error.MalformedValue;
    var input = try values.decodeBorrowed(g.a, bytes);
    defer input.deinit();
    const req = input.value;
    if (req != .list or req.list.len != 2 or req.list[0] != .integer) return error.MalformedValue;
    const op = req.list[0].integer;
    const payload = req.list[1];
    var out: Output = .{ .a = g.a };
    var diagnostic: Diagnostic = .{};
    const diag = &diagnostic;
    if (command) switch (op) {
        inline 1...command_names.len => |code| {
            const label = command_names[code - 1];
            const handler = @field(commands, label);
            const T = inputType(handler);
            const args = read(g.a, T, payload, diag) catch |err| {
                commandFailure(g, err, label, diag);
                return err;
            };
            const result = handler(g, args) catch |err| {
                if (err == error.InvalidDimensions and T != u64 and g.o.?.last_builder_failure == null) {
                    inline for (.{ "thickness", "height", "width", "frame_width", "frame_depth", "span" }) |field| {
                        if (@hasField(T, field)) {
                            const n: ?f64 = @field(args, field);
                            if (n != null and n.? <= 0) {
                                diag.prepend("." ++ field ++ ": expected a positive number");
                                break;
                            }
                        }
                    }
                }
                commandFailure(g, err, label, diag);
                return err;
            };
            // Six-field update_wall requests expect the original Ids tuple.
            // Sending the seventh field (even omitted) opts into diagnostics.
            if (T == b.WallUpdate and payload.list.len == 6) {
                try out.write(b.Ids{ .wall_id = result.wall_id });
            } else try out.write(result);
        },
        else => return error.UnsupportedBimOperation,
    } else switch (op) {
        1 => try out.write(try ctx.resolve(g, try read(g.a, u64, payload, diag))),
        2 => blk: {
            const w = try b.recognizeWall(g, try read(g.a, u64, payload, diag));
            break :blk try out.write(.{ w.length, w.thickness, w.height, w.start_local, w.end_local, w.base_z, w.storey_id, w.local_origin, w.x_dir, w.opening_ids, w.shared_representation, w.shared_placement });
        },
        3 => try out.write(try b.recognizeHostedWindow(g, try read(g.a, u64, payload, diag))),
        4 => try out.write(try site.recognizeStorey(g, try read(g.a, u64, payload, diag))),
        5 => try out.write(try site.recognizeGrid(g, try read(g.a, u64, payload, diag))),
        6 => try out.write(try shell.recognizeSlab(g, try read(g.a, u64, payload, diag))),
        7 => try out.write(try b.recognizeHostedDoor(g, try read(g.a, u64, payload, diag))),
        8 => try out.write(try shell.recognizeSpace(g, try read(g.a, u64, payload, diag))),
        9 => try out.write(try shell.recognizeRoof(g, try read(g.a, u64, payload, diag))),
        11 => try out.write(try b.recognizeWallDetails(g, try read(g.a, u64, payload, diag))),
        12 => try out.write(try shell.recognizeGableRoof(g, try read(g.a, u64, payload, diag))),
        13 => try out.write(try room.detectRoomBoundary(g, try read(g.a, room.RoomDetectInput, payload, diag))),
        10 => try out.write(try site.recognizeCurtainWall(g, try read(g.a, u64, payload, diag))),
        else => return error.UnsupportedBimOperation,
    }
    return out.bytes.items;
}
