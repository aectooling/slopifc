const std = @import("std");
const slopifc = @import("slopifc");
const context = @import("../context.zig");

pub fn run(ctx: context.Context, iter: *context.ArgIterator) !void {
    const input = iter.next() orelse return error.MissingArg;
    const flag = iter.next() orelse return error.MissingArg;
    if (!std.mem.eql(u8, flag, "-o") and !std.mem.eql(u8, flag, "--output")) return error.UnexpectedArg;
    const output = iter.next() orelse return error.MissingArg;
    if (iter.next() != null) return error.UnexpectedArg;
    if (try context.samePath(ctx, input, output)) return error.InvalidOptions;
    var file = try slopifc.parser.parseFile(ctx.io, ctx.allocator, input);
    defer file.deinit();
    var staged = try std.Io.Dir.cwd().createFileAtomic(ctx.io, output, .{ .replace = false });
    defer staged.deinit(ctx.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = staged.file.writer(ctx.io, &buffer);
    const result = try slopifc.repair_faces.write(&file, &writer.interface);
    try writer.flush();
    staged.link(ctx.io) catch |err| switch (err) {
        error.PathAlreadyExists => return error.NotInstalled,
        else => return err,
    };
    try ctx.out.print("Split {d} warped face(s) into {d} triangles at precision {d} project units.\nRun convert with --geometry-report to check for remaining issues.\n", .{
        result.faces_split, result.triangles, result.precision,
    });
}
