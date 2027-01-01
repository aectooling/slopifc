const std = @import("std");
const slopifc = @import("slopifc");
const context = @import("../context.zig");

pub fn run(ctx: context.Context, iter: *context.ArgIterator, extended: bool) !void {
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
    const result = try slopifc.repair_faces.rewrite(&file, &writer.interface, extended);
    try writer.flush();
    staged.link(ctx.io) catch |err| switch (err) {
        error.PathAlreadyExists => return error.NotInstalled,
        else => return err,
    };
    if (extended) {
        try ctx.out.print("Split {d} faces into {d} triangles. Repaired {d} seams and {d} folded tips. Removed {d} collinear faces from open shells. Corrected {d} advanced B-rep records, rebuilt {d} shells, converted {d} conics from feet, rewrote {d} mirrored placements, aligned {d} hosts and {d} openings, extended {d} notch cutters, and updated {d} surface records. Split {d} pinched prisms, added {d} surface pieces, split {d} crossed shell faces, simplified {d} shell loops and removed {d} degenerate shell faces. Separated {d} disjoint covering faces and corrected {d} repeated profile closures. Simplified {d} shared subdivisions and contracted {d} strip tips. Removed {d} redundant indexed faces and changed {d} indexed and {d} faceted B-rep diagonals. Skipped {d} uncertain indexed sets.\nCorrected {d} open rail transitions. Split {d} warped indexed faces into {d} triangles and left {d} uncertain sets unsplit.\nCheck the new file with convert --geometry-report before use.\n", .{
            result.faces_split,          result.triangles,          result.seams,              result.tips,                   result.lines_removed,
            result.advanced_records,     result.rebuilt_shells,     result.conics,             result.mirrors,                result.hosts,
            result.openings,             result.cutters,            result.surface_records,    result.surface.pinched,        result.surface.pieces,
            result.boundary.crossings,   result.boundary.loops,     result.boundary.faces,     result.islands,                result.profile_closures,
            result.surface.samples,      result.surface.contracted, result.indexed.fins,       result.indexed.diagonals,      result.brep_diagonals,
            result.indexed.refused_sets, result.open_rails,         result.indexed_warp.faces, result.indexed_warp.triangles, result.indexed_warp.refused_sets,
        });
        return;
    }
    try ctx.out.print("Split {d} warped face(s) into {d} triangles at precision {d} project units.\nRun convert with --geometry-report to check for remaining issues.\n", .{
        result.faces_split, result.triangles, result.precision,
    });
}
