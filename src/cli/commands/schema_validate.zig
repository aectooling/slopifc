const std = @import("std");
const slopifc = @import("slopifc");
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    var path: ?[]const u8 = null;
    var profile_seen = false;
    var json = false;
    var options = true;
    while (iter.next()) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
        } else if (options and std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (options and std.mem.eql(u8, arg, "--profile")) {
            const profile = iter.next() orelse return error.MissingArg;
            if (!std.mem.eql(u8, profile, "ifc-instance-v1")) {
                try ctx.err.print("schema-check: unsupported validation profile {s}\n", .{profile});
                return error.UnsupportedProfile;
            }
            profile_seen = true;
        } else if (options and arg.len > 1 and arg[0] == '-') {
            try ctx.err.print("schema-check: unexpected argument '{s}'\n", .{arg});
            return error.UnexpectedArg;
        } else if (path == null) {
            path = arg;
        } else {
            return error.UnexpectedArg;
        }
    }
    if (!profile_seen or path == null) {
        try ctx.err.writeAll("usage: zigcconvert schema-check --profile ifc-instance-v1 [--json] <file.ifc>\n");
        return error.MissingArg;
    }

    var parsed = try slopifc.parser.parseFileWithOptions(ctx.io, ctx.allocator, path.?, .{});
    defer parsed.deinit();
    try finish(ctx, &parsed, json);
}

fn finish(ctx: Context, parsed: *slopifc.parser.ParseResult, json: bool) !void {
    if (parsed.file == null) {
        if (json) {
            try slopifc.validator.writeFailureJson(ctx.out, .parse, parsed.diagnostics);
        } else {
            try printDiagnostics(ctx.err, parsed.diagnostics);
        }
        return error.ParseFailed;
    }

    const declared_name = parsed.file.?.header.schemaName() orelse {
        if (json) try slopifc.validator.writeFailureJson(ctx.out, .bind, &.{.{
            .code = .missing_section,
            .phase = .bind,
            .severity = .error_,
            .message = "missing declared schema",
        }});
        return error.MissingSection;
    };
    const bound = slopifc.validator.bind(declared_name) catch |err| {
        if (json) {
            try slopifc.validator.writeFailureJson(ctx.out, .bind, &.{.{
                .code = .unsupported_schema,
                .phase = .bind,
                .severity = .error_,
                .declared_schema_name = declared_name,
                .message = "unsupported declared schema",
            }});
        } else {
            try ctx.err.print("schema-check: unsupported schema {s}\n", .{declared_name});
        }
        return err;
    };
    var report = try slopifc.validator.validate(ctx.allocator, &parsed.file.?, bound, .{});
    defer report.deinit();
    if (json) {
        try slopifc.validator.writeReportJson(ctx.out, &report);
    } else {
        try printDiagnostics(ctx.err, report.diagnostics);
    }

    switch (report.verdict) {
        .valid => if (!json) try ctx.out.print("schema-check: OK, schema={s}, profile=ifc-instance-v1\n", .{report.schema_release}),
        .invalid => {
            if (!json) try ctx.err.print("schema-check: invalid, schema={s}, profile=ifc-instance-v1, diagnostics={d}/{d}\n", .{
                report.schema_release,
                report.stored_count,
                report.observed_count,
            });
            return error.ValidationInvalid;
        },
        .indeterminate => {
            if (!json) try ctx.err.print("schema-check: indeterminate, schema={s}, profile=ifc-instance-v1, diagnostics={d}/{d}\n", .{
                report.schema_release,
                report.stored_count,
                report.observed_count,
            });
            return error.ValidationIndeterminate;
        },
    }
}

fn printDiagnostics(writer: *std.Io.Writer, diagnostics: []const slopifc.parser.Diagnostic) !void {
    for (diagnostics) |diagnostic| {
        try writer.print("[{d}]", .{@backingInt(diagnostic.code)});
        if (diagnostic.byte_offset) |offset| try writer.print(" offset={d}", .{offset});
        if (diagnostic.instance_id) |id| try writer.print(" instance=#{d}", .{id});
        if (diagnostic.attribute_path) |path| try writer.print(" path={s}", .{path});
        try writer.print(" {s}\n", .{diagnostic.message});
    }
}
