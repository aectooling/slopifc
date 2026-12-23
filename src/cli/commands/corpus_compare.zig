const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

const ArgumentValue = slopifc.parser.ArgumentValue;
const lazy_value = slopifc.parser.lazy_value;
const LazyValue = lazy_value.Value;
const step_binary = slopifc.parser.step_binary;

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    const path = try @import("../context.zig").singleFileArg(ctx, iter, "corpus-compare", "<file>");

    const source = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .unlimited);
    defer ctx.allocator.free(source);

    var parsed = try slopifc.parser.parseBytesWithOptions(ctx.allocator, source, path, .{});
    defer parsed.deinit();
    if (parsed.file == null) {
        const code = if (parsed.diagnostics.len == 0) 0 else @backingInt(parsed.diagnostics[0].code);
        try ctx.err.print("corpus-compare: strict parse failed, diagnostic={d}\n", .{code});
        return error.ParseFailed;
    }

    const lazy_source = try ctx.allocator.dupe(u8, source);
    var lazy = try slopifc.parser.RecordStore.initOwned(ctx.allocator, lazy_source);
    defer lazy.deinit();
    const eager = &parsed.file.?;
    const eager_schema = try compare(ctx.allocator, ctx.err, eager, &lazy);
    try ctx.out.print(
        "{{\"schema\":\"{s}\",\"entities\":{d},\"eager_lazy_equal\":true}}\n",
        .{ eager_schema, eager.instanceCount() },
    );
}

fn compare(
    allocator: std.mem.Allocator,
    err_writer: *std.Io.Writer,
    eager: *const slopifc.parser.IfcFile,
    lazy: *const slopifc.parser.RecordStore,
) ![]const u8 {
    const eager_schema = eager.header.schemaName() orelse return error.CorpusMismatch;
    if (!std.ascii.eqlIgnoreCase(eager_schema, lazy.schema()) or
        eager.instanceCount() != lazy.count()) return error.CorpusMismatch;

    var row_args: std.heap.ArenaAllocator = .init(allocator);
    defer row_args.deinit();
    for (0..eager.instanceCount()) |row| {
        const instance = eager.instanceAt(row);
        if ((lazy.idAt(row) orelse return error.CorpusMismatch) != instance.id) return error.CorpusMismatch;
        if (!std.ascii.eqlIgnoreCase(instance.type_name, lazy.typeAt(row) orelse return error.CorpusMismatch)) {
            return error.CorpusMismatch;
        }
        var args = instance.args;
        if (args.len == 0) {
            _ = row_args.reset(.retain_capacity);
            args = (try eager.materializeTypedArgsAt(row_args.allocator(), row)) orelse args;
        }
        if (args.len != lazy.attrCountAt(row)) return error.CorpusMismatch;
        for (args, 0..) |arg, index| {
            const raw = lazy.attrAt(row, index) orelse return error.CorpusMismatch;
            const value = lazy_value.scan(raw) orelse return error.CorpusMismatch;
            if (!try valuesEqual(allocator, arg.value, value, 0)) {
                try err_writer.print("corpus-compare: value mismatch at #{d}[{d}]\n", .{ instance.id, index });
                return error.CorpusMismatch;
            }
        }
    }

    return eager_schema;
}

fn valuesEqual(
    allocator: std.mem.Allocator,
    eager: ArgumentValue,
    lazy: LazyValue,
    depth: usize,
) std.mem.Allocator.Error!bool {
    if (depth > 64) return false;
    return switch (eager) {
        .omitted => lazy.kind == .omitted,
        .derived => lazy.kind == .derived,
        .integer => |value| lazy.kind == .integer and value == lazy.integer,
        .real => |value| lazy.kind == .real and @as(u64, @bitCast(value)) == @as(u64, @bitCast(lazy.real)),
        .string => |value| blk: {
            if (lazy.kind != .string) break :blk false;
            const decoded = try allocator.alloc(u8, lazy.payload.len);
            defer allocator.free(decoded);
            break :blk std.mem.eql(u8, value, lazy_value.decodeString(lazy.payload, decoded));
        },
        .enum_ => |value| lazy.kind == .enum_ and value.len >= 2 and
            std.ascii.eqlIgnoreCase(value[1 .. value.len - 1], lazy.payload),
        .ref_ => |value| lazy.kind == .ref and value == lazy.ref,
        .binary => |value| blk: {
            if (lazy.kind != .binary or value.bit_length != lazy.bit_length) break :blk false;
            const decoded = try allocator.alloc(u8, (lazy.text.len - 2) / 2);
            defer allocator.free(decoded);
            const bytes = step_binary.decodeInto(lazy.text, decoded) catch break :blk false;
            break :blk std.mem.eql(u8, value.data, bytes);
        },
        .list => |items| compareChildren(allocator, items, lazy, depth),
        .typed_wrapper => |wrapper| blk: {
            if (lazy.kind != .typed or !std.ascii.eqlIgnoreCase(wrapper.name, lazy.payload)) break :blk false;
            break :blk try compareChildren(allocator, wrapper.inner, lazy, depth);
        },
    };
}

fn compareChildren(
    allocator: std.mem.Allocator,
    eager: []const slopifc.parser.Argument,
    lazy: LazyValue,
    depth: usize,
) std.mem.Allocator.Error!bool {
    if (lazy.kind != .list and lazy.kind != .typed) return false;
    var children = lazy_value.ElementIterator.init(lazy.inner);
    for (eager) |item| {
        const raw = children.next() orelse return false;
        const child = lazy_value.scan(raw) orelse return false;
        if (!try valuesEqual(allocator, item.value, child, depth + 1)) return false;
    }
    return children.next() == null;
}
