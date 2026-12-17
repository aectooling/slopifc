//! Compile against either checkout's native_geometry.zig module (see README).
const std = @import("std");
const native = @import("native");
const signature = @typeInfo(@TypeOf(native.buildReported)).@"fn";
const IfcFile = @typeInfo(signature.param_types[1].?).pointer.child;
const Report = @typeInfo(@typeInfo(signature.param_types[4].?).optional.child).pointer.child;

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.c_allocator;
    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.MissingPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, alloc, .unlimited);
    defer alloc.free(bytes);
    var file = IfcFile.init(alloc, path);
    defer file.deinit();
    try file.loadFromBytes(bytes);
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    defer stdout.interface.flush() catch {};
    for (0..10) |round| {
        var report: Report = .{};
        const start = std.Io.Timestamp.now(init.io, .awake);
        var result = try native.buildReported(alloc, &file, 0x1e8, null, &report);
        const ns = start.durationTo(std.Io.Timestamp.now(init.io, .awake)).nanoseconds;
        defer result.render_storage.deinit(alloc);
        if (round == 0) continue;
        var triangles: u64 = 0;
        for (result.render_storage.geometry_index_counts) |count| triangles += count / 3;
        try stdout.interface.print("{{\"round\":{d},\"ns\":{d},\"instances\":{d},\"meshes\":{d},\"triangles\":{d},\"scratch_high_water\":{d},\"cache_retained\":{d},\"render_bytes\":{d},\"render_capacity\":{d}}}\n", .{
            round,                                   ns,                                 result.render.instance_count, result.render.geometry_count, triangles,
            result.prepare_scratch_high_water_bytes, result.shared_cache_retained_bytes, result.render_data_bytes,     result.render_capacity_bytes,
        });
    }
}
