const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;

pub fn run(ctx: Context) !void {
    try ctx.out.print("slopifc {s}\n", .{slopifc.version});
}
