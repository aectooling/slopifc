//! Raw write syntax must be a subset of syntax accepted by the real open paths.
const std = @import("std");
const edit = @import("overlay.zig");
const codec = @import("value.zig");
const records = @import("../parser/record_store.zig");
const parser = @import("../parser/parser.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const fixture = @import("../testing/step_fixture.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const schemas = [_]Schema{ .ifc2x3, .ifc4, .ifc4x3_add2 };
fn document(schema: Schema, comptime lines: []const []const u8) []const u8 {
    return switch (schema) {
        .ifc2x3 => fixture.document("IFC2X3", lines),
        .ifc4 => fixture.document("IFC4", lines),
        .ifc4x3_add2 => fixture.document("IFC4X3_ADD2", lines),
    };
}
fn reopen(schema: Schema, statement: []const u8) !void {
    // Assemble a complete exchange without invoking or modifying a writer.
    const empty = document(schema, &.{});
    const split = std.mem.indexOf(u8, empty, "DATA;\n").? + "DATA;\n".len;
    const bytes = try std.mem.concat(a, u8, &.{ empty[0..split], statement, "\n", empty[split..] });
    defer a.free(bytes);
    var opened = try parser.parseBytesWithOptions(a, bytes, "raw-overlay-property.ifc", .{ .mode = .strict });
    defer opened.deinit();
    try expect(!opened.hasErrors() and opened.file != null);
    try std.testing.expectEqual(@as(usize, 1), opened.file.?.instanceCount());
    // Also exercise the production compact-store opener used by WASM.
    var compact = try records.RecordStore.initOwned(a, try a.dupe(u8, bytes));
    defer compact.deinit();
    try std.testing.expectEqual(@as(usize, 1), compact.count());
    try std.testing.expectEqual(@as(u64, 1), compact.idAt(0).?);
}
fn accepted(base: edit.Base, text: []const u8, create: bool) !bool {
    var o = edit.EditOverlay.init(a, @intCast(base.store.count()));
    defer o.deinit();
    try o.begin();
    const row = if (create) blk: {
        try std.testing.expectEqual(@as(u64, 1), try o.reserveIds(base, 1));
        break :blk o.create(base, text) catch |err| {
            if (err == error.OutOfMemory) return err;
            try expect(o.pending == null and o.arena.usedBytes() == 0);
            return false;
        };
    } else blk: {
        o.replace(base, 0, text) catch |err| {
            if (err == error.OutOfMemory) return err;
            try expect(o.pending == null and o.arena.usedBytes() == 0);
            return false;
        };
        break :blk 0;
    };
    _ = o.commit(base) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    try reopen(base.schema, o.bytes(base, o.state(base, row).record));
    return true;
}
fn sampleStatement(allocator: std.mem.Allocator, random: std.Random) ![]u8 {
    var chars: [32]u8 = undefined;
    for (&chars) |*c| c.* = random.int(u7);
    var f32_value: f32 = @bitCast(random.int(u32));
    while (!std.math.isFinite(f32_value)) f32_value = @bitCast(random.int(u32));
    var f64_value: f64 = @bitCast(random.int(u64));
    while (!std.math.isFinite(f64_value)) f64_value = @bitCast(random.int(u64));
    const string: codec.Value = .{ .string = if (random.boolean()) &chars else "é😀'\\text" };
    const binary_data = [_]u8{ random.int(u8), random.int(u8) };
    const values = [_]codec.Value{
        .omitted,                 .derived,                         string,                             .{ .integer = random.int(i64) },                            .{ .real32 = f32_value }, .{ .real64 = f64_value },
        .{ .logical = .unknown }, .{ .boolean = random.boolean() }, .{ .enumeration = "USER_DEFINED" }, .{ .binary = .{ .data = &binary_data, .bit_length = 16 } }, .{ .ref = 1 },            .{ .list = &.{ .{ .list = &.{} }, .{ .typed = .{ .name = "IFCLABEL", .value = &string } } } },
    };
    const list = try codec.stepAlloc(allocator, .{ .list = &values });
    defer allocator.free(list);
    const name = if (random.boolean()) "IFCWALL" else "VENDOR_EXTENSION";
    return std.fmt.allocPrint(allocator, "/* lead ' ( */ #1={s}{s}; /* trailing ; ) */", .{ name, list });
}

test "raw write property every accepted generated or mutated statement reparses through real open paths" {
    var prng = std.Random.DefaultPrng.init(0x341342);
    const random = prng.random();
    for (schemas) |schema| {
        var source = try records.RecordStore.initOwned(a, try a.dupe(u8, document(schema, &.{"#1=IFCCARTESIANPOINT((0.,0.));"})));
        defer source.deinit();
        var empty = try records.RecordStore.initOwned(a, try a.dupe(u8, document(schema, &.{})));
        defer empty.deinit();
        const replace_base: edit.Base = .{ .store = &source, .schema = schema };
        const create_base: edit.Base = .{ .store = &empty, .schema = schema };
        var accepted_creates: usize = 0;
        var accepted_replacements: usize = 0;
        for (0..2048) |i| {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const allocator = arena.allocator();
            const valid = try sampleStatement(allocator, random);
            const position = random.intRangeLessThan(usize, 0, valid.len);
            const candidate: []const u8 = switch (i % 4) {
                0 => valid,
                1 => blk: {
                    valid[position] = random.int(u7);
                    break :blk valid;
                },
                2 => try std.mem.concat(allocator, u8, &.{ valid[0..position], &.{random.int(u7)}, valid[position..] }),
                else => valid[0..position],
            };
            accepted_creates += @intFromBool(try accepted(create_base, candidate, true));
            accepted_replacements += @intFromBool(try accepted(replace_base, candidate, false));
        }
        // At least all 512 unmodified generated statements pass each path.
        try expect(accepted_creates >= 512 and accepted_replacements >= 512);
    }
}
