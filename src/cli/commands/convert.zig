const std = @import("std");
const slopifc = @import("slopifc");
const samePath = @import("../context.zig").samePath;
const Context = @import("../context.zig").Context;
const ArgIterator = @import("../context.zig").ArgIterator;

const Io = std.Io;

const ConvertFlag = enum {
    output,
    geometry_scope,
    geometry_mode,
    geometry_report,
    diagnostic_capacity,
    product_ids,
    mesh_preview,
    dxf_layers,
    dxf_colors,
    dxf_geometry,
    dxf_units,
    step_mode,
    curve_chord_error,
    curve_max_angle,
    curve_max_segments,
    other,

    fn fromString(s: []const u8) ConvertFlag {
        if (std.mem.eql(u8, s, "--output") or std.mem.eql(u8, s, "-o")) return .output;
        if (std.mem.eql(u8, s, "--geometry-scope")) return .geometry_scope;
        if (std.mem.eql(u8, s, "--geometry-mode")) return .geometry_mode;
        if (std.mem.eql(u8, s, "--geometry-report")) return .geometry_report;
        if (std.mem.eql(u8, s, "--diagnostic-capacity")) return .diagnostic_capacity;
        if (std.mem.eql(u8, s, "--dxf-layers")) return .dxf_layers;
        if (std.mem.eql(u8, s, "--dxf-colors")) return .dxf_colors;
        if (std.mem.eql(u8, s, "--dxf-geometry")) return .dxf_geometry;
        if (std.mem.eql(u8, s, "--dxf-units")) return .dxf_units;
        if (std.mem.eql(u8, s, "--step-mode")) return .step_mode;
        if (std.mem.eql(u8, s, "--mesh-preview")) return .mesh_preview;
        if (std.mem.eql(u8, s, "--product-ids")) return .product_ids;
        if (std.mem.eql(u8, s, "--curve-chord-error-metres")) return .curve_chord_error;
        if (std.mem.eql(u8, s, "--curve-max-angle-radians")) return .curve_max_angle;
        if (std.mem.eql(u8, s, "--curve-max-segments")) return .curve_max_segments;
        return .other;
    }
};

pub fn run(ctx: Context, iter: *ArgIterator) !void {
    const allocator = ctx.allocator;
    const err = ctx.err;

    const in_path = iter.next() orelse {
        try err.print("usage: slopifc convert <in> --output <out> [--geometry-scope <building|analytical|void>]\n", .{});
        return error.MissingArg;
    };
    if (in_path.len > 1 and in_path[0] == '-') {
        try err.print("convert: unexpected argument '{s}'\n", .{in_path});
        return error.UnexpectedArg;
    }
    var out_path: []const u8 = "";
    var geom_opts = slopifc.geom.ConvertGeomOptions.defaultOptions();
    var report_path: ?[]const u8 = null;
    var mode: slopifc.geom.diagnostics.Mode = .best_effort;
    var mode_explicit = false;
    var capacity: usize = 0;
    var selected: std.ArrayList(u64) = .empty;
    defer selected.deinit(allocator);
    var chord_error: ?f64 = null;
    var max_angle: f64 = 0.1;
    var max_segments: u32 = 4096;
    var curve_limits_explicit = false;
    while (iter.next()) |a| {
        switch (ConvertFlag.fromString(a)) {
            .output => {
                out_path = iter.next() orelse {
                    try err.print("--output needs a path\n", .{});
                    return error.MissingArg;
                };
            },
            .geometry_scope => {
                const scope_arg = iter.next() orelse {
                    try err.print("--geometry-scope needs a value (building, analytical, void — comma-separated)\n", .{});
                    return error.MissingArg;
                };
                geom_opts.scopes = slopifc.geom.ConvertGeomOptions.parseScopesList(scope_arg) catch |e| {
                    try err.print("convert: invalid --geometry-scope '{s}': {s}\n", .{ scope_arg, @errorName(e) });
                    return e;
                };
            },
            .geometry_mode => {
                const value = iter.next() orelse return error.MissingArg;
                mode = std.meta.stringToEnum(slopifc.geom.diagnostics.Mode, value) orelse {
                    try err.print("convert: --geometry-mode must be best_effort or strict\n", .{});
                    return error.InvalidOptions;
                };
                mode_explicit = true;
            },
            .geometry_report => report_path = iter.next() orelse return error.MissingArg,
            .diagnostic_capacity => capacity = std.fmt.parseInt(usize, iter.next() orelse return error.MissingArg, 10) catch return error.InvalidOptions,
            .mesh_preview => geom_opts.mesh_preview = true,
            .dxf_layers, .dxf_colors, .dxf_geometry, .dxf_units => |flag| {
                const value = iter.next() orelse return error.MissingArg;
                var dxf = geom_opts.dxf orelse slopifc.geom.ConvertGeomOptions.Dxf{};
                const ok = switch (flag) {
                    inline .dxf_layers, .dxf_colors, .dxf_geometry, .dxf_units => |key| blk: {
                        const field = &@field(dxf, @tagName(key)[4..]);
                        field.* = std.meta.stringToEnum(@TypeOf(field.*), value) orelse break :blk false;
                        break :blk true;
                    },
                    else => unreachable,
                };
                if (!ok) {
                    try err.print("convert: invalid DXF option '{s}'\n", .{value});
                    return error.InvalidOptions;
                }
                geom_opts.dxf = dxf;
            },
            .step_mode => geom_opts.step_mode = std.meta.stringToEnum(slopifc.geom.ConvertGeomOptions.Step, iter.next() orelse return error.MissingArg) orelse return error.InvalidOptions,
            .product_ids => {
                const value = iter.next() orelse return error.MissingArg;
                var ids = std.mem.splitScalar(u8, value, ',');
                if (value.len != 0) while (ids.next()) |part| {
                    const id = std.fmt.parseInt(u64, std.mem.trim(u8, part, " \t"), 10) catch {
                        try err.print("convert: --product-ids requires comma-separated unsigned 64-bit IDs\n", .{});
                        return error.InvalidOptions;
                    };
                    try selected.append(allocator, id);
                };
                geom_opts.express_ids = selected.items;
            },
            .curve_chord_error => chord_error = std.fmt.parseFloat(f64, iter.next() orelse return error.MissingArg) catch return error.InvalidOptions,
            .curve_max_angle => {
                max_angle = std.fmt.parseFloat(f64, iter.next() orelse return error.MissingArg) catch return error.InvalidOptions;
                curve_limits_explicit = true;
            },
            .curve_max_segments => {
                max_segments = std.fmt.parseInt(u32, iter.next() orelse return error.MissingArg, 10) catch return error.InvalidOptions;
                curve_limits_explicit = true;
            },
            .other => {
                try err.print("convert: unexpected argument '{s}'\n", .{a});
                return error.UnexpectedArg;
            },
        }
    }
    if (out_path.len == 0) {
        try err.print("convert: --output is required\n", .{});
        return error.MissingArg;
    }
    const effective_out_path = slopifc.geom.scope.outputPathWithScopeSuffix(allocator, out_path, geom_opts.scopes) catch |e| {
        try err.print("convert: output path error: {s}\n", .{@errorName(e)});
        return e;
    };
    defer allocator.free(effective_out_path);

    const selected_format = slopifc.conversion.Format.fromExtension(std.fs.path.extension(effective_out_path));
    if ((geom_opts.dxf != null and selected_format != .dxf) or (geom_opts.step_mode != null and selected_format != .step)) {
        try err.writeAll("convert: DXF and STEP options require their matching output format\n");
        return error.InvalidOptions;
    }
    if (geom_opts.mesh_preview and (mode == .strict or !std.ascii.eqlIgnoreCase(std.fs.path.extension(effective_out_path), ".glb"))) {
        try err.print("convert: --mesh-preview requires best-effort GLB output\n", .{});
        return error.InvalidOptions;
    }
    if (chord_error) |value| {
        const quality: slopifc.geom.curve_quality.Options = .{
            .chord_error_metres = value,
            .max_angle_radians = max_angle,
            .max_segments = max_segments,
        };
        try quality.validate();
        const format = slopifc.conversion.Format.fromExtension(std.fs.path.extension(effective_out_path)) orelse return error.UnknownFormat;
        if (format == .ifc or format == .json) {
            try err.print("convert: curve quality requires OBJ, GLB, STEP, or DXF output\n", .{});
            return error.InvalidOptions;
        }
        geom_opts.curve_quality = quality;
    } else if (curve_limits_explicit) {
        try err.print("convert: curve limits require --curve-chord-error-metres\n", .{});
        return error.InvalidOptions;
    }

    if (report_path == null) {
        if (mode_explicit or capacity != 0) {
            try err.print("convert: diagnostic options require --geometry-report <path>\n", .{});
            return error.InvalidOptions;
        }
        return write(ctx, in_path, effective_out_path, geom_opts);
    }
    const report_name = report_path.?;
    if (try samePath(ctx, report_name, in_path) or try samePath(ctx, report_name, effective_out_path)) return error.InvalidOptions;
    const extension = std.fs.path.extension(effective_out_path);
    const format = slopifc.conversion.Format.fromExtension(extension) orelse return error.UnknownFormat;
    if (format == .ifc or format == .json) {
        try err.print("convert: geometry diagnostics require OBJ, GLB, STEP, or DXF output\n", .{});
        return error.InvalidOptions;
    }
    if (format == .obj) {
        const sidecar = try mtlSidecarPath(allocator, effective_out_path);
        defer allocator.free(sidecar);
        if (try samePath(ctx, report_name, sidecar)) return error.InvalidOptions;
    }
    const report = try slopifc.geometry_report.Owned.create(allocator, mode, capacity);
    defer report.destroy();
    geom_opts.diagnostics = &report.report;
    var conversion_error: ?anyerror = null;
    write(ctx, in_path, effective_out_path, geom_opts) catch |e| {
        conversion_error = e;
        switch (e) {
            error.OutOfMemory => report.report.fatal(.out_of_memory),
            error.GeometryTooLarge => report.report.fatal(.resource_limit),
            error.Cancelled => report.report.fatal(.cancelled),
            else => {},
        }
    };
    writeReport(ctx, report_name, &report.report, in_path, effective_out_path, format) catch |e| {
        err.print("convert: cannot write geometry report '{s}': {s}\n", .{ report_name, @errorName(e) }) catch {};
        return conversion_error orelse e;
    };
    if (conversion_error) |e| return e;
}

fn writeReport(ctx: Context, path: []const u8, report: *const slopifc.geom.diagnostics.Report, in_path: []const u8, out_path: []const u8, format: slopifc.conversion.Format) !void {
    // Recheck after conversion: a report symlink may have pointed to a main
    // output/sidecar that did not exist during the preflight check.
    if (try samePath(ctx, path, in_path) or try samePath(ctx, path, out_path)) return error.InvalidOptions;
    if (format == .obj) {
        const sidecar = try mtlSidecarPath(ctx.allocator, out_path);
        defer ctx.allocator.free(sidecar);
        if (try samePath(ctx, path, sidecar)) return error.InvalidOptions;
    }
    var output = try Output.open(ctx.io, path, false);
    defer output.deinit(ctx.io);
    var buffer: [4096]u8 = undefined;
    var writer = output.file().writer(ctx.io, &buffer);
    try slopifc.geometry_report.writeJson(&writer.interface, report);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    if (output.atomic()) |stage| try stage.replace(ctx.io);
}

const Output = union(enum) {
    direct: Io.File,
    staged: Io.File.Atomic,

    fn open(io: Io, path: []const u8, strict: bool) !Output {
        const dir = Io.Dir.cwd();
        // Replacement operates on the directory entry. Never replace a link
        // or device: strict mode refuses it, and the default writes through it.
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => null,
            else => return e,
        };
        if (stat) |s| {
            if (s.kind != .file and !strict) return .{ .direct = try dir.createFile(io, path, .{}) };
            if (s.kind != .file) return error.InvalidDestinationPath;
            // Directory-level rename rights alone must not bypass a read-only output.
            const existing = try dir.openFile(io, path, .{ .mode = .write_only, .follow_symlinks = false });
            existing.close(io);
        }
        return .{ .staged = try dir.createFileAtomic(io, path, .{
            .replace = true,
            .permissions = if (stat) |s| s.permissions else .default_file,
        }) };
    }

    fn file(self: *Output) Io.File {
        return switch (self.*) {
            .direct => |f| f,
            .staged => |*stage| stage.file,
        };
    }

    fn atomic(self: *Output) ?*Io.File.Atomic {
        return if (self.* == .staged) &self.staged else null;
    }

    fn deinit(self: *Output, io: Io) void {
        switch (self.*) {
            .direct => |f| f.close(io),
            .staged => |*stage| stage.deinit(io),
        }
    }
};

// Reserve a unique name without requiring renameat2(RENAME_NOREPLACE),
// which some mounted filesystems reject even for an absent destination.
fn backupMaterial(dir: Io.Dir, io: Io, name: []const u8, backup: []const u8) !bool {
    const reservation = try dir.createFile(io, backup, .{ .exclusive = true });
    reservation.close(io);
    dir.rename(name, dir, backup, io) catch |err| {
        try dir.deleteFile(io, backup);
        if (err == error.FileNotFound) return false;
        return err;
    };
    return true;
}

// Install the material library first so the published OBJ references a
// complete sidecar. Two renames cannot be atomic as a pair. Retain the old
// sidecar until the OBJ replacement succeeds, and restore it on failure.
fn publish(ctx: Context, main: *Io.File.Atomic, sidecar: ?*Io.File.Atomic) !void {
    const io = ctx.io;
    const mtl = sidecar orelse return main.replace(io);
    const dir = mtl.dir;
    const name = mtl.dest_sub_path;
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const backup = "slopifc-" ++ std.fmt.hex(nonce) ++ ".mtl.bak";
    const saved = try backupMaterial(dir, io, name, backup);
    var installed = false;
    errdefer {
        if (saved) {
            dir.rename(backup, dir, name, io) catch |e| {
                ctx.err.print("convert: cannot restore '{s}' from sibling '{s}': {s}\n", .{ name, backup, @errorName(e) }) catch {};
            };
        } else if (installed) {
            dir.deleteFile(io, name) catch |e| {
                ctx.err.print("convert: cannot remove new '{s}': {s}\n", .{ name, @errorName(e) }) catch {};
            };
        }
    }
    try mtl.replace(io);
    installed = true;
    try main.replace(io);
    if (saved) dir.deleteFile(io, backup) catch |e| {
        ctx.err.print("convert: could not remove sidecar backup '{s}': {s}\n", .{ backup, @errorName(e) }) catch {};
    };
}

test "material backup cannot clobber an existing sibling" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "out.mtl", .data = "original" });
    try dir.writeFile(io, .{ .sub_path = "taken.bak", .data = "unrelated" });
    try std.testing.expectError(error.PathAlreadyExists, backupMaterial(dir, io, "out.mtl", "taken.bak"));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("original", try dir.readFile(io, "out.mtl", &buf));
    try std.testing.expectEqualStrings("unrelated", try dir.readFile(io, "taken.bak", &buf));
}

test "failed OBJ replacement rolls back an existing or new material library" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    var log: Io.Writer.Allocating = .init(std.testing.allocator);
    defer log.deinit();
    const ctx = Context{ .io = io, .allocator = std.testing.allocator, .out = &log.writer, .err = &log.writer };
    for ([_]bool{ false, true }) |existing| {
        var obj = try dir.createFileAtomic(io, "blocked.obj", .{ .replace = true });
        defer obj.deinit(io);
        var mtl = try dir.createFileAtomic(io, "out.mtl", .{ .replace = true });
        defer mtl.deinit(io);
        if (existing) try dir.writeFile(io, .{ .sub_path = "out.mtl", .data = "original" });
        // Simulate a directory appearing after staging.
        try dir.createDir(io, "blocked.obj", .default_dir);
        defer dir.deleteDir(io, "blocked.obj") catch unreachable;
        if (publish(ctx, &obj, &mtl)) return error.ExpectedFailure else |_| {}
        try std.testing.expect(!mtl.file_exists);
        if (existing) {
            const restored = try dir.readFileAlloc(io, "out.mtl", std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(restored);
            try std.testing.expectEqualStrings("original", restored);
        } else try std.testing.expectError(error.FileNotFound, dir.statFile(io, "out.mtl", .{}));
    }
}

fn write(
    ctx: Context,
    in_path: []const u8,
    out_path: []const u8,
    geom_opts: slopifc.geom.ConvertGeomOptions,
) !void {
    const allocator = ctx.allocator;
    const io = ctx.io;
    const w = ctx.out;
    const err = ctx.err;

    const ext_start = std.mem.lastIndexOfScalar(u8, out_path, '.') orelse {
        try err.print("convert: output path has no extension; can't pick a format\n", .{});
        return error.MissingFormat;
    };
    const ext = out_path[ext_start..];
    const fmt = slopifc.conversion.Format.fromExtension(ext) orelse {
        try err.print("convert: unknown output format for extension '{s}'\n", .{ext});
        return error.UnknownFormat;
    };
    if (geom_opts.express_ids != null and !fmt.isGeometry()) {
        try err.print("convert: --product-ids requires OBJ, STEP, DXF or GLB output\n", .{});
        return error.InvalidOptions;
    }
    if (try samePath(ctx, in_path, out_path)) {
        try err.writeAll("convert: output must not overwrite the input file\n");
        return error.InvalidOptions;
    }
    if (fmt == .obj) {
        const sidecar = try mtlSidecarPath(allocator, out_path);
        defer allocator.free(sidecar);
        if (try samePath(ctx, in_path, sidecar) or try samePath(ctx, out_path, sidecar)) {
            try err.writeAll("convert: OBJ output, material sidecar, and input must be distinct files\n");
            return error.InvalidOptions;
        }
    }

    var file = slopifc.parser.parseFile(io, allocator, in_path) catch |e| {
        try err.print("convert: parse error: {s}\n", .{@errorName(e)});
        return e;
    };
    defer file.deinit();

    try w.print("convert: {s} ({s}) -> {s} ({s})\n", .{ in_path, file.header.schemaName() orelse "?", out_path, @tagName(fmt) });
    try w.print("  instances: {d}\n", .{file.instanceCount()});

    const strict = if (geom_opts.diagnostics) |report| report.mode == .strict else false;
    var out_file = Output.open(io, out_path, strict) catch |e| {
        try err.print("convert: cannot write '{s}': {s}\n", .{ out_path, @errorName(e) });
        return e;
    };
    defer out_file.deinit(io);
    // 512KB buffer — large OBJ exports otherwise syscall-bound.
    const buf = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(buf);
    // Only regular OBJ files use the two halves of the existing buffer.
    // Keep direct streams synchronous and honour explicitly serial exports.
    const overlap = fmt == .obj and out_file == .staged and !@import("builtin").single_threaded and !serialObj();
    var out_writer = out_file.file().writer(io, if (overlap) &.{} else buf);
    var buffered: ?@import("BufferedOutput.zig") = if (overlap) .init(io, &out_writer.interface, buf) else null;
    defer if (buffered) |*b| b.join() catch {};
    const ow = if (buffered) |*b| &b.writer else &out_writer.interface;

    var mtl_path_owned: ?[]u8 = null;
    defer if (mtl_path_owned) |path| allocator.free(path);
    var mtl_file: ?Output = null;
    defer if (mtl_file) |*f| f.deinit(io);
    var mtl_writer_storage: ?Io.File.Writer = null;
    var mtl_buf: [4096]u8 = undefined;
    var mtl_basename: ?[]const u8 = null;

    if (fmt == .obj) {
        const mtl_path = mtlSidecarPath(allocator, out_path) catch |e| {
            try err.print("convert: cannot derive .mtl sidecar path from '{s}': {s}\n", .{ out_path, @errorName(e) });
            return e;
        };
        mtl_path_owned = mtl_path;
        mtl_basename = std.fs.path.basename(mtl_path);
        // Creating the main output may resolve dangling symlinks that could
        // not be compared during preflight. Check before truncating a sidecar.
        if (try samePath(ctx, out_path, mtl_path)) return error.InvalidOptions;
        mtl_file = Output.open(io, mtl_path, strict) catch |e| {
            try err.print("convert: cannot open .mtl sidecar '{s}': {s}\n", .{ mtl_path, @errorName(e) });
            return e;
        };
        mtl_writer_storage = mtl_file.?.file().writer(io, &mtl_buf);
    }

    // Keep legacy successful partial exports visible without silently dropping
    // invalid geometry, including coordinate refusals accepted by best effort.
    // Detailed reports remain an explicit caller choice.
    var default_report: slopifc.geom.diagnostics.Report = .{};
    var effective_options = geom_opts;
    const default_reporting = fmt.isGeometry() and geom_opts.diagnostics == null;
    if (default_reporting) effective_options.diagnostics = &default_report;
    const result = slopifc.conversion.write(&file, fmt, .{
        .main = ow,
        .sidecar = if (mtl_writer_storage) |*writer| &writer.interface else null,
        .sidecar_name = mtl_basename,
    }, effective_options) catch |e| {
        if (default_reporting) printGeometryCoverage(err, &default_report) catch {};
        err.print("convert: {s} export failed: {s}\n", .{ @tagName(fmt), @errorName(e) }) catch {};
        return e;
    };
    var incomplete = false;
    if (fmt.isGeometry()) try warnLeftOut(err, effective_options.diagnostics.?);
    if (default_reporting) {
        try printGeometryCoverage(err, &default_report);
        const counts = default_report.counts;
        if (counts.failed_items != 0 or counts.products[@backingInt(slopifc.geom.diagnostics.Outcome.failed)] != 0 or
            counts.reasons[@backingInt(slopifc.geom.diagnostics.Reason.invalid_geometry)] != 0)
        {
            // The rest of the model is worth having: write it, and report status 3.
            try err.print("convert: {s} export is missing geometry: IncompleteGeometry\n", .{@tagName(fmt)});
            incomplete = true;
        }
    }
    if (overlap) try ow.flush() else try out_writer.flush();
    if (mtl_writer_storage) |*writer| try writer.flush();
    const staged_mtl: ?*Io.File.Atomic = if (mtl_file) |*mtl| mtl.atomic() else null;
    (if (out_file.atomic()) |main| publish(ctx, main, staged_mtl) else if (staged_mtl) |mtl| mtl.replace(io)) catch |e| {
        try err.print("convert: cannot replace '{s}', which another program may have open: {s}\n", .{ out_path, @errorName(e) });
        return e;
    };
    if (result.stats) |stats| try printExportStats(w, stats);
    switch (result.step_mode) {
        .faceted_brep => try w.print("  STEP mode: faceted B-Rep\n", .{}),
        .tessellated => try w.writeAll("  STEP mode: tessellated AP242\n"),
        .none => {},
    }

    try w.print("  wrote: {s}{s}\n", .{ out_path, if (fmt == .obj) " (+ .mtl sidecar)" else "" });
    if (incomplete) return error.IncompleteGeometry;
}

/// A file with products missing looks like any other, so say so even when a
/// report was requested.
fn warnLeftOut(writer: *Io.Writer, report: *const slopifc.geom.diagnostics.Report) !void {
    const products = slopifc.geom.diagnostics.Coverage.of(&report.counts);
    if (products.left_out == 0) return;
    try writer.print("convert: warning: {d} of {d} products with a body are missing from the output\n", .{ products.left_out, products.with_body });
}

fn printGeometryCoverage(writer: *Io.Writer, report: *const slopifc.geom.diagnostics.Report) !void {
    const counts = report.counts;
    const incomplete_products = counts.products[@backingInt(slopifc.geom.diagnostics.Outcome.partial)] +
        counts.products[@backingInt(slopifc.geom.diagnostics.Outcome.failed)] +
        counts.products[@backingInt(slopifc.geom.diagnostics.Outcome.unsupported)];
    if (incomplete_products == 0 and counts.partial_items == 0 and counts.failed_items == 0 and
        counts.unsupported_items == 0 and counts.fallback_count == 0) return;
    try writer.print("convert: geometry coverage: {d} incomplete products, {d} partial items, {d} failed items, {d} unsupported items, {d} fallbacks\n", .{
        incomplete_products, counts.partial_items, counts.failed_items, counts.unsupported_items, counts.fallback_count,
    });
}

fn serialObj() bool {
    const value = std.c.getenv("SLOPIFC_OBJ_THREADS") orelse return false;
    return (std.fmt.parseUnsigned(usize, std.mem.span(value), 10) catch return false) == 1;
}

fn mtlSidecarPath(allocator: std.mem.Allocator, obj_path: []const u8) ![]u8 {
    const dot = std.mem.lastIndexOfScalar(u8, obj_path, '.') orelse {
        return error.NoObjExtension;
    };
    return allocator.print("{s}.mtl", .{obj_path[0..dot]});
}

fn printExportStats(w: *std.Io.Writer, stats: slopifc.serializers.common.ExportStats) !void {
    if (stats.preview_meshes != 0) try w.print("  Display preview simplified {d} meshes, removing {d} triangles before packing\n", .{ stats.preview_meshes, stats.preview_removed_triangles });
    if (stats.attempted == 0) return;
    if (stats.skips.total() != stats.skipped) {
        // Some formats use render preparation, which currently reports product
        // counts without the serializer's categorized skip reasons.
        try w.print("  exported: {d} of {d} selected products; {d} without emitted geometry\n", .{
            stats.exported, stats.attempted, stats.skipped,
        });
        if (stats.skips.incomplete) try stats.skips.writeLines(w, "    ");
        return;
    }
    const directly_exportable = stats.exported + stats.skips.unresolved;
    try w.print("  exported: {d} of {d} directly exportable elements\n", .{
        stats.exported,
        directly_exportable,
    });
    if (stats.skipped == 0) return;

    try w.print("  {d} other element(s) not exported directly:\n", .{stats.skipped});
    try stats.skips.writeLines(w, "    ");
}
