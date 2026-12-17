const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    const path = try @import("../context.zig").singleFileArg(ctx, iter, "parse", "<file>");

    var file = slopifc.parser.parseFile(ctx.io, ctx.allocator, path) catch |e| {
        try ctx.err.print("parse error: {s}: {s}\n", .{ @errorName(e), slopifc.parser.Error_.describe(e) });
        return e;
    };
    defer file.deinit();

    const w = ctx.out;
    try w.print("file: {s}\n", .{path});
    const schema = file.header.schemaName() orelse "(none)";
    try w.print("schema: {s}\n", .{schema});
    try w.print("encoding: {s}\n", .{@tagName(file.encoding)});
    try w.print("instances: {d}\n", .{file.instanceCount()});

    if (file.header.file_description) |fd| {
        try w.print("FILE_DESCRIPTION: {s}\n", .{fd});
    }
    if (file.header.file_name) |fn_| {
        try w.print("FILE_NAME: {s}\n", .{fn_});
    }
}
