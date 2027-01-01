//! slopifc CLI.
//! Exit codes: 0 ok, 1 arguments, 2 parse, 3 geometry, 4 I/O,
//! 5 schema bind, 6 invalid, 7 indeterminate, 8 edit refused and
//! 9 output not installed.

const std = @import("std");
const builtin = @import("builtin");

const context = @import("context.zig");
const usage = @import("usage.zig");
const version_cmd = @import("commands/version.zig");
const parse_cmd = @import("commands/parse.zig");
const convert_cmd = @import("commands/convert.zig");
const step_roundtrip_cmd = @import("commands/step_roundtrip.zig");
const schema_entities_cmd = @import("commands/schema_check.zig");
const schema_validate_cmd = @import("commands/schema_validate.zig");
const corpus_compare_cmd = @import("commands/corpus_compare.zig");
const edit_cmd = @import("commands/edit.zig");
const transform_cmd = @import("commands/transform.zig");

const Io = std.Io;
const File = Io.File;
const Context = context.Context;

const Subcommand = enum {
    version,
    parse,
    step_roundtrip,
    repair_faces,
    repair_geometry,
    convert,
    schema_entities,
    schema_check,
    corpus_compare,
    compare,
    edit,
    create,
    session,
    extract,
    strip,
    merge,
    unknown,

    fn fromString(s: []const u8) Subcommand {
        const Entry = struct { name: []const u8, cmd: Subcommand };
        const map = [_]Entry{
            .{ .name = "version", .cmd = .version },
            .{ .name = "parse", .cmd = .parse },
            .{ .name = "step-roundtrip", .cmd = .step_roundtrip },
            .{ .name = "repair-geometry", .cmd = .repair_geometry },
            .{ .name = "repair-faces", .cmd = .repair_faces },
            .{ .name = "convert", .cmd = .convert },
            .{ .name = "schema-entities", .cmd = .schema_entities },
            .{ .name = "schema-check", .cmd = .schema_check },
            .{ .name = "corpus-compare", .cmd = .corpus_compare },
            .{ .name = "compare", .cmd = .compare },
            .{ .name = "edit", .cmd = .edit },
            .{ .name = "create", .cmd = .create },
            .{ .name = "session", .cmd = .session },
            .{ .name = "extract", .cmd = .extract },
            .{ .name = "strip", .cmd = .strip },
            .{ .name = "merge", .cmd = .merge },
        };
        for (map) |entry| {
            if (std.mem.eql(u8, s, entry.name)) return entry.cmd;
        }
        return .unknown;
    }
};

pub fn main(init: std.process.Init) void {
    mainFallible(init.io, init.minimal.args) catch |err| std.process.exit(exitStatus(err));
}

fn mainFallible(io: Io, args: std.process.Args) !void {
    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_allocator.deinit();
    const allocator = if (builtin.mode.runtimeSafety()) safe_allocator.allocator() else std.heap.c_allocator;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = File.stdout().writerStreaming(io, &stdout_buffer);
    defer stdout_writer.flush() catch {};
    const w = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = File.stderr().writerStreaming(io, &stderr_buffer);
    defer stderr_writer.flush() catch {};
    const err = &stderr_writer.interface;

    const ctx: Context = .{ .allocator = allocator, .io = io, .out = w, .err = err };

    var iter = try args.iterateAllocator(allocator);
    defer iter.deinit();
    _ = iter.next(); // skip exe name

    const sub = iter.next() orelse {
        try usage.print(w);
        try stdout_writer.flush();
        return;
    };

    switch (Subcommand.fromString(sub)) {
        .version => {
            if (iter.next()) |extra| {
                try err.print("version: unexpected argument '{s}'\n", .{extra});
                return error.UnexpectedArg;
            }
            try version_cmd.run(ctx);
        },
        .parse => try parse_cmd.run(ctx, &iter),
        .step_roundtrip => try step_roundtrip_cmd.run(ctx, &iter),
        .repair_faces, .repair_geometry => |cmd| @import("commands/repair_faces.zig").run(ctx, &iter, cmd == .repair_geometry) catch |e| {
            try err.print("{s}: {s}\n", .{ sub, @errorName(e) });
            return e;
        },
        .convert => try convert_cmd.run(ctx, &iter),
        .schema_entities => try schema_entities_cmd.run(ctx, &iter),
        .schema_check => try schema_validate_cmd.run(ctx, &iter),
        .corpus_compare => try corpus_compare_cmd.run(ctx, &iter),
        .compare => try edit_cmd.runCompare(ctx, &iter),
        .edit => try edit_cmd.runEdit(ctx, &iter),
        .create => try edit_cmd.runCreate(ctx, &iter),
        .session => try edit_cmd.runSession(ctx, &iter),
        .extract => try transform_cmd.run(ctx, &iter, .extract),
        .strip => try transform_cmd.run(ctx, &iter, .strip),
        .merge => try transform_cmd.run(ctx, &iter, .merge),
        .unknown => {
            try err.print("unknown subcommand: {s}\n", .{sub});
            try usage.print(w);
            return error.UnknownSubcommand;
        },
    }
    try stdout_writer.flush();
    try stderr_writer.flush();
}

fn exitStatus(err: anyerror) u8 {
    return switch (err) {
        error.UnknownSubcommand,
        error.MissingArg,
        error.UnexpectedArg,
        error.InvalidOptions,
        error.UnsupportedProfile,
        error.UnknownGeometryScope,
        error.MissingFormat,
        error.UnknownFormat,
        => 1,
        error.ParseFailed,
        error.NotStep,
        error.UnexpectedEof,
        error.InvalidEncoding,
        error.MalformedToken,
        error.ValueOutOfRange,
        error.NestingLimit,
        error.ResourceLimit,
        error.UnsupportedFeature,
        error.MissingSection,
        error.DuplicateId,
        error.UnknownRef,
        error.CorpusMismatch,
        => 2,
        error.GeometryFailed,
        error.IncompleteGeometry,
        error.CollapsedTessellatedGeometry,
        error.UnrepresentableExportCoordinates,
        error.InvalidGeometryScale,
        error.UnsupportedBooleanOperator,
        error.UnsupportedBooleanOperand,
        error.InvalidBoolean,
        error.BooleanCycle,
        error.BooleanDepthExceeded,
        error.BooleanOperationFailed,
        error.GeometryTooLarge,
        error.NoGeometryToExport,
        => 3,
        error.FileNotFound,
        error.AccessDenied,
        error.IsDir,
        error.IoError,
        error.FileTooBig,
        error.OutOfMemory,
        => 4,
        error.UnsupportedSchema, error.UnknownSchema, error.SchemaMismatch => 5,
        error.ValidationInvalid => 6,
        error.ValidationIndeterminate => 7,
        error.EditRefused => 8,
        error.NotInstalled => 9,
        else => 4,
    };
}

test "validation command failures have stable distinct exit statuses" {
    try std.testing.expectEqual(@as(u8, 2), exitStatus(error.ParseFailed));
    try std.testing.expectEqual(@as(u8, 2), exitStatus(error.DuplicateId));
    try std.testing.expectEqual(@as(u8, 2), exitStatus(error.UnknownRef));
    try std.testing.expectEqual(@as(u8, 2), exitStatus(error.ResourceLimit));
    try std.testing.expectEqual(@as(u8, 3), exitStatus(error.NoGeometryToExport));
    try std.testing.expectEqual(@as(u8, 4), exitStatus(error.FileNotFound));
    try std.testing.expectEqual(@as(u8, 3), exitStatus(error.CollapsedTessellatedGeometry));
    try std.testing.expectEqual(@as(u8, 5), exitStatus(error.UnsupportedSchema));
    try std.testing.expectEqual(@as(u8, 6), exitStatus(error.ValidationInvalid));
    try std.testing.expectEqual(@as(u8, 7), exitStatus(error.ValidationIndeterminate));
    try std.testing.expectEqual(@as(u8, 8), exitStatus(error.EditRefused));
    try std.testing.expectEqual(@as(u8, 9), exitStatus(error.NotInstalled));
}

test {
    std.testing.refAllDecls(convert_cmd);
    std.testing.refAllDecls(schema_validate_cmd);
    std.testing.refAllDecls(edit_cmd);
}
