const std = @import("std");
const Io = std.Io;

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
};
pub const ArgIterator = std.process.Args.Iterator;

/// Read the sole input path for commands that have no options. A leading `--`
/// permits a file name that would otherwise look like an option.
pub fn singleFileArg(ctx: Context, iter: *ArgIterator, command: []const u8, usage: []const u8) ![]const u8 {
    const first = iter.next() orelse {
        try ctx.err.print("usage: zigcconvert {s} {s}\n", .{ command, usage });
        return error.MissingArg;
    };
    const path = if (std.mem.eql(u8, first, "--")) iter.next() orelse {
        try ctx.err.print("usage: zigcconvert {s} {s}\n", .{ command, usage });
        return error.MissingArg;
    } else blk: {
        if (first.len > 1 and first[0] == '-') {
            try ctx.err.print("{s}: unexpected argument '{s}'\n", .{ command, first });
            return error.UnexpectedArg;
        }
        break :blk first;
    };
    if (iter.next()) |extra| {
        try ctx.err.print("{s}: unexpected argument '{s}'\n", .{ command, extra });
        return error.UnexpectedArg;
    }
    return path;
}

/// Check input/output aliases, including relative paths and existing linked files.
pub fn samePath(ctx: Context, first: []const u8, second: []const u8) !bool {
    const allocator = ctx.allocator;
    const a = try std.fs.path.resolve(allocator, &.{first});
    defer allocator.free(a);
    const b = try std.fs.path.resolve(allocator, &.{second});
    defer allocator.free(b);
    if (if (@import("builtin").target.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b)) return true;
    const first_stat = Io.Dir.cwd().statFile(ctx.io, first, .{}) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return e,
    };
    const second_stat = Io.Dir.cwd().statFile(ctx.io, second, .{}) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return e,
    };
    // stat follows symlinks; hard links share the same inode/file index. Io.Stat
    // omits the filesystem ID, so conservatively reject matching identity and
    // metadata rather than risk truncating an aliased source or output.
    return first_stat.inode != 0 and first_stat.inode == second_stat.inode and
        first_stat.size == second_stat.size and std.meta.eql(first_stat.mtime, second_stat.mtime) and
        std.meta.eql(first_stat.ctime, second_stat.ctime);
}
