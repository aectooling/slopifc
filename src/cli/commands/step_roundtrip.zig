const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    const in_path = try @import("../context.zig").singleFileArg(ctx, iter, "step-roundtrip", "<in.ifc>");

    const w = ctx.out;
    const err = ctx.err;

    var file1 = slopifc.parser.parseFile(ctx.io, ctx.allocator, in_path) catch |e| {
        try err.print("step-roundtrip: parse error: {s}\n", .{@errorName(e)});
        return e;
    };
    defer file1.deinit();

    const schema_in = file1.header.schemaName() orelse "(none)";
    try w.print("step-roundtrip: {s}\n", .{in_path});
    try w.print("  parsed schema: {s}\n", .{schema_in});
    try w.print("  parsed instances: {d}\n", .{file1.instanceCount()});

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    slopifc.serializers.step.write(&file1, &aw.writer) catch |e| {
        try err.print("step-roundtrip: write error: {s}\n", .{@errorName(e)});
        return e;
    };
    const out = aw.written();
    try w.print("  written bytes: {d}\n", .{out.len});

    var file2 = slopifc.parser.parseBytes(ctx.allocator, out, "roundtrip") catch |e| {
        try err.print("step-roundtrip: re-parse error: {s}\n", .{@errorName(e)});
        return e;
    };
    defer file2.deinit();

    const schema_out = file2.header.schemaName() orelse "(none)";
    try w.print("  reparsed schema: {s}\n", .{schema_out});
    try w.print("  reparsed instances: {d}\n", .{file2.instanceCount()});

    if (!std.mem.eql(u8, schema_in, schema_out)) {
        try err.print("step-roundtrip: FAIL — schema changed {s} -> {s}\n", .{ schema_in, schema_out });
        return error.Mismatch;
    }
    if (file1.instanceCount() != file2.instanceCount()) {
        try err.print("step-roundtrip: FAIL — instance count changed {d} -> {d}\n", .{ file1.instanceCount(), file2.instanceCount() });
        return error.Mismatch;
    }

    var i: usize = 0;
    while (i < file1.instanceCount()) : (i += 1) {
        const a_inst = file1.instanceAt(i);
        const b_inst = file2.instanceAt(i);
        if (a_inst.id != b_inst.id) {
            try err.print("step-roundtrip: FAIL — id at idx {d} differs {d} vs {d}\n", .{ i, a_inst.id, b_inst.id });
            return error.Mismatch;
        }
        if (!std.mem.eql(u8, a_inst.type_name, b_inst.type_name)) {
            try err.print("step-roundtrip: FAIL — type at idx {d} differs '{s}' vs '{s}'\n", .{ i, a_inst.type_name, b_inst.type_name });
            return error.Mismatch;
        }
    }

    try w.print("  roundtrip OK ({d} instances preserved)\n", .{file1.instanceCount()});
}
