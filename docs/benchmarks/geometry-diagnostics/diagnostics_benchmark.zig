const std = @import("std");
const native = @import("native");
const signature = @typeInfo(@TypeOf(native.buildReported)).@"fn";
const IfcFile = @typeInfo(signature.param_types[1].?).pointer.child;
const Report = @typeInfo(@typeInfo(signature.param_types[4].?).optional.child).pointer.child;
const Record = @typeInfo(@FieldType(Report, "records")).pointer.child;

fn fingerprint(storage: *const native.Result) u64 {
    var hash = std.hash.Wyhash.init(0);
    inline for (@typeInfo(@TypeOf(storage.render_storage)).@"struct".field_names) |field| {
        const value = @field(storage.render_storage, field);
        if (@typeInfo(@TypeOf(value)) == .pointer) {
            hash.update(std.mem.sliceAsBytes(value));
        } else {
            // Only used payload belongs in the hash, never spare chunk capacity.
            for (value.spans) |span| {
                if (span.len == 0) continue;
                const bytes: [*]const u8 = @ptrCast(span.ptr.?);
                hash.update(bytes[0 .. @as(usize, @intCast(span.len)) * 4]);
            }
        }
    }
    return hash.final();
}

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.c_allocator;
    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.MissingPath;
    const iterations = if (args.next()) |arg| try std.fmt.parseInt(usize, arg, 10) else 21;
    const flags = if (args.next()) |arg| try std.fmt.parseInt(u32, arg, 0) else 0x188;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .unlimited);
    defer alloc.free(bytes);
    var file = IfcFile.init(alloc, path);
    defer file.deinit();
    try file.loadFromBytes(bytes);
    var output_buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &output_buffer);
    defer stdout.interface.flush() catch {};
    const names = [_][]const u8{ "off", "summary", "detail128" };
    for (0..iterations + 2) |round| {
        for (0..3) |offset| {
            const mode = (round + offset) % 3;
            var records: [128]Record = undefined;
            var report = Report{ .records = if (mode == 2) &records else &.{} };
            const start = std.Io.Timestamp.now(init.io, .awake);
            var result = try native.buildReported(alloc, &file, flags, null, if (mode == 0) null else &report);
            const elapsed = start.durationTo(std.Io.Timestamp.now(init.io, .awake)).nanoseconds;
            defer result.render_storage.deinit(alloc);
            if (round < 2) continue;
            try stdout.interface.print("{{\"round\":{d},\"mode\":\"{s}\",\"ns\":{d},\"hash\":\"{x}\",\"instances\":{d},\"geometries\":{d},\"cache_hits\":{d},\"cache_misses\":{d},\"cache_retained\":{d},\"cache_evictions\":{d},\"scratch_high_water\":{d},\"render_bytes\":{d},\"observed\":{d},\"stored\":{d},\"coverage\":", .{
                round - 2,                               names[mode],              elapsed,                    fingerprint(&result),               result.render.instance_count,
                result.render.geometry_count,            result.shared_cache_hits, result.shared_cache_misses, result.shared_cache_retained_bytes, result.shared_cache_evictions,
                result.prepare_scratch_high_water_bytes, result.render_data_bytes, report.observed_count,      report.stored_count,
            });
            try std.json.Stringify.value(report.counts, .{}, &stdout.interface);
            if (round == 2 and mode == 2) {
                try stdout.interface.writeAll(",\"details\":");
                try std.json.Stringify.value(report.details(), .{}, &stdout.interface);
            }
            try stdout.interface.writeAll("}\n");
        }
    }
}
