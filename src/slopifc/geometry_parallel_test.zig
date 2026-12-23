//! Threads must not show in any result: not in the arrays, the reports, the
//! batches or the products a limit excludes.
const std = @import("std");
const native = @import("native_geometry.zig");
const prepared = @import("geom/prepared_geometry.zig");
const diagnostics = @import("geom/diagnostics.zig");
const reports = @import("geometry_report.zig");
const batches = @import("geometry_batches.zig");
const curve_quality = @import("geom/curve_quality.zig");
const mesh_cache = @import("geom/mesh_cache.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;

const testing = std.testing;
const gpa = testing.allocator;
const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_coordinate_to_origin |
    prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

const header =
    \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
    \\#1=IFCDIRECTION((0.,0.,1.));#2=IFCDIRECTION((1.,0.,0.));#3=IFCCARTESIANPOINT((0.,0.,0.));
    \\#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);#5=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#3,1.,$);
    \\#6=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));
    \\#7=IFCTRIANGULATEDFACESET(#6,$,.T.,((1,2,3)),$);
    \\#8=IFCSHAPEREPRESENTATION($,'Body','Tessellation',(#7));#9=IFCPRODUCTDEFINITIONSHAPE($,$,(#8));
    \\
;
const footer = "ENDSEC;END-ISO-10303-21;";

fn load(source: []const u8) !IfcFile {
    var file = IfcFile.init(gpa, "parallel.ifc");
    errdefer file.deinit();
    try file.loadFromBytes(source);
    return file;
}

/// Every product maps its own four cylinders, so the mesh cache never hits and
/// stops admitting meshes half way, at a point that depends on timing. The
/// extra mapped items only raise the sharing ratio that switches it on.
/// Every 37th product claims to be closed but is not, and is left out.
fn mappedModel(count: usize) !IfcFile {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    for (0..count) |i| {
        const n = 100 * (i + 1);
        for (0..4) |k| {
            const m = n + 4 * k;
            const size = @as(f64, @floatFromInt(i * 4 + k + 1)) * 0.0137;
            try w.print("#{d}=IFCCIRCLEPROFILEDEF(.AREA.,$,$,{d:.4});#{d}=IFCDIRECTION(({d:.4},0.3,1.));#{d}=IFCEXTRUDEDAREASOLID(#{d},$,#{d},{d:.4});\n", .{ m, 0.1 + size, m + 1, size / 10, m + 2, m, m + 1, 1 + size });
        }
        try w.print("#{d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#{d},#{d},#{d},#{d}));#{d}=IFCREPRESENTATIONMAP(#4,#{d});\n", .{ n + 20, n + 2, n + 6, n + 10, n + 14, n + 21, n + 20 });
        try w.print("#{d}=IFCMAPPEDITEM(#{d},#5);#{d}=IFCMAPPEDITEM(#{d},#5);#{d}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#{d}));\n", .{ n + 22, n + 21, n + 23, n + 21, n + 24, n + 22 });
        try w.print("#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));#{d}=IFCAXIS2PLACEMENT3D(#{d},#1,#2);#{d}=IFCLOCALPLACEMENT($,#{d});\n", .{ n + 25, n + 24, n + 26, i * 3, n + 27, n + 26, n + 28, n + 27 });
        try w.print("#{d}=IFCWALL('{d}',$,$,$,$,#{d},#{d},$,$);\n", .{ n + 30, n, n + 28, if (i % 37 == 5) 9 else n + 25 });
    }
    try w.writeAll(footer);
    return load(out.written());
}

/// Tori: a fixed chord error gives larger ones more triangles and scratch.
fn torusModel(radii: []const f64) !IfcFile {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    for (radii, 0..) |radius, i| {
        const n = 100 * (i + 1);
        try writeTorus(w, n, radius);
        try w.print("#{d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#{d}));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ n + 5, n + 4, n + 6, n + 5 });
        try w.print("#{d}=IFCWALL('{d}',$,$,$,$,$,#{d},$,$);\n", .{ n + 30, n, n + 6 });
    }
    try w.writeAll(footer);
    return load(out.written());
}

/// `heavy` has a large torus of its own and the mapped one, `light` only the
/// mapped one. `unique` maps twelve small ones that no other product uses, and
/// `broken` has a curve for a body.
const Part = enum { heavy, light, small, unique, broken };

/// Products that share one large mapped torus, optionally through a second map.
fn sharedModel(parts: []const Part, nested: bool) !IfcFile {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    try writeTorus(w, 10, 6);
    try w.writeAll("#20=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#14));#21=IFCREPRESENTATIONMAP(#4,#20);#22=IFCMAPPEDITEM(#21,#5);\n");
    try w.writeAll("#23=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#22));#24=IFCREPRESENTATIONMAP(#4,#23);#26=IFCCARTESIANPOINT((1.,0.,0.));#25=IFCPOLYLINE((#3,#26));\n");
    const shared: usize = if (nested) 24 else 21;
    for (parts, 0..) |part, i| {
        const n = 100 * (i + 1);
        try writeTorus(w, n, if (part == .heavy) 6 else 0.1);
        if (part == .unique) {
            for (0..12) |k| try w.print("#{d}=IFCREVOLVEDAREASOLID(#{d},#4,#{d},6.283185307179586);", .{ n + 40 + k, n, n + 3 });
            try w.print("#{d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(", .{n + 5});
            for (0..12) |k| try w.print("{s}#{d}", .{ if (k == 0) "" else ",", n + 40 + k });
            // The second mapped item only raises the ratio that turns the cache on.
            try w.print("));#{d}=IFCREPRESENTATIONMAP(#4,#{d});#{d}=IFCMAPPEDITEM(#{d},#5);#{d}=IFCMAPPEDITEM(#{d},#5);\n", .{ n + 6, n + 5, n + 10, n + 6, n + 11, n + 6 });
        }
        try w.print("#{d}=IFCMAPPEDITEM(#{d},#5);#{d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(", .{ n + 7, shared, n + 8 });
        switch (part) {
            .heavy => try w.print("#{d},#{d}", .{ n + 4, n + 7 }),
            .light => try w.print("#{d}", .{n + 7}),
            .small => try w.print("#{d}", .{n + 4}),
            .broken => try w.writeAll("#25"),
            .unique => try w.print("#{d}", .{n + 10}),
        }
        try w.print("));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));#{d}=IFCWALL('{d}',$,$,$,$,$,#{d},$,$);\n", .{ n + 9, n + 8, n + 30, n, n + 9 });
    }
    try w.writeAll(footer);
    return load(out.written());
}

fn writeTorus(w: *std.Io.Writer, n: usize, radius: f64) !void {
    try w.print("#{d}=IFCCIRCLEPROFILEDEF(.AREA.,$,$,{d:.4});#{d}=IFCCARTESIANPOINT(({d:.4},0.,0.));#{d}=IFCDIRECTION((0.,1.,0.));#{d}=IFCAXIS1PLACEMENT(#{d},#{d});", .{ n, radius, n + 1, -3 * radius, n + 2, n + 3, n + 1, n + 2 });
    try w.print("#{d}=IFCREVOLVEDAREASOLID(#{d},#4,#{d},6.283185307179586);\n", .{ n + 4, n, n + 3 });
}

const Request = struct {
    ids: ?[]const u64 = null,
    mode: ?diagnostics.Mode = null,
    quality: ?curve_quality.Options = null,
    instancing: bool = false,
    cancellation: ?*const std.atomic.Value(u32) = null,
};

const Outcome = struct {
    hash: u64 = 0,
    /// A model that strict mode or a limit rejects: compared like any result.
    rejected: ?anyerror = null,
    products: diagnostics.Coverage = .{},
    batches: usize = 0,
};

fn addResult(hasher: *std.hash.Wyhash, result: *const native.Result) void {
    const storage = &result.render_storage;
    inline for (@typeInfo(@TypeOf(storage.*)).@"struct".field_names) |name| {
        const value = @field(storage, name);
        if (comptime std.mem.eql(u8, name, "vertex_chunks") or std.mem.eql(u8, name, "index_chunks")) {
            for (value.chunks, value.spans) |chunk, span| hasher.update(std.mem.sliceAsBytes(chunk[0..@intCast(span.len)]));
        } else hasher.update(std.mem.sliceAsBytes(value));
    }
    hasher.update(std.mem.asBytes(&result.products));
}

fn addReport(hasher: *std.hash.Wyhash, report: *const diagnostics.Report) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try reports.writeJson(&out.writer, report);
    hasher.update(out.written());
}

fn snapshot(allocator: std.mem.Allocator, file: *IfcFile, workers: u32, request: Request) !Outcome {
    var hasher = std.hash.Wyhash.init(0);
    var records: [8]diagnostics.Record = undefined;
    var report: diagnostics.Report = .{ .mode = request.mode orelse .best_effort, .records = &records };
    var result = native.prepare(allocator, file, flags, .{
        .express_ids = request.ids,
        .report = if (request.mode != null) &report else null,
        .quality = request.quality,
        .cancellation = request.cancellation,
        .execution = .{ .workers = workers, .instancing = request.instancing },
    }) catch |err| {
        if (err != error.IncompleteGeometry) return err;
        try addReport(&hasher, &report);
        return .{ .hash = hasher.final(), .rejected = err };
    };
    defer result.render_storage.deinit(allocator);
    addResult(&hasher, &result);
    if (request.mode != null) try addReport(&hasher, &report);
    return .{ .hash = hasher.final(), .products = result.products };
}

fn pull(allocator: std.mem.Allocator, file: *IfcFile, options: batches.Options, request: Request) !Outcome {
    var hasher = std.hash.Wyhash.init(0);
    var records: [8]diagnostics.Record = undefined;
    const iterator = try batches.Iterator.createWithQuality(allocator, file, flags, request.ids, options, request.cancellation, &records, request.quality);
    defer iterator.destroy();
    var outcome: Outcome = .{};
    var sum: diagnostics.Coverage = .{};
    while (iterator.next() catch |err| rejected: {
        if (err != error.IncompleteGeometry and err != error.GeometryTooLarge) return err;
        outcome.rejected = err;
        break :rejected null;
    }) |batch| {
        defer batch.destroy();
        addResult(&hasher, &batch.result);
        sum.add(batch.result.products);
        outcome.batches += 1;
    }
    const memory = iterator.memory();
    try testing.expect(memory.context_peak_bytes <= options.context_limit_bytes);
    try testing.expect(memory.output_peak_bytes <= options.output_limit_bytes);
    try testing.expect(sum.emitted == iterator.products.emitted);
    try addReport(&hasher, &iterator.report);
    outcome.hash = hasher.final();
    outcome.products = iterator.products;
    return outcome;
}

test "a shared geometry spanning many validation chunks matches serial output" {
    var parts: [97]Part = @splat(.light);
    // A second geometry and a failed product exercise cache changes and
    // ordered diagnostic replay across an uneven last chunk.
    parts[14] = .small;
    parts[67] = .broken;
    var file = try sharedModel(&parts, false);
    defer file.deinit();
    const request = Request{ .instancing = true, .mode = .best_effort };
    const serial = try snapshot(gpa, &file, 1, request);
    try testing.expectEqual(96, serial.products.emitted);
    for ([_]u32{ 2, 4, 8 }) |workers|
        try testing.expectEqual(serial, try snapshot(gpa, &file, workers, request));
}

test "snapshots do not depend on the threads while the mesh cache cuts off" {
    var file = try mappedModel(48);
    defer file.deinit();
    var ids: [24]u64 = undefined;
    for (&ids, 0..) |*id, i| id.* = 200 * i + 130;
    const bailouts = mesh_cache.bailouts.load(.monotonic);
    for ([_]Request{
        .{},
        .{ .instancing = true },
        .{ .mode = .best_effort },
        .{ .mode = .strict },
        .{ .ids = &ids, .mode = .best_effort },
        .{ .quality = .{ .chord_error_metres = 0.002, .max_angle_radians = 0.5 } },
    }) |request| {
        const serial = try snapshot(gpa, &file, 1, request);
        for ([_]u32{ 2, 8 }) |workers| try testing.expectEqual(serial, try snapshot(gpa, &file, workers, request));
    }
    // The fixture is pointless if the cache never gives up.
    try testing.expect(mesh_cache.bailouts.load(.monotonic) != bailouts);
    const products = (try snapshot(gpa, &file, 8, .{})).products;
    try testing.expectEqual(diagnostics.Coverage{ .with_body = 48, .emitted = 46, .left_out = 2 }, products);
}

test "batches do not depend on the threads while the mesh cache cuts off" {
    var file = try mappedModel(48);
    defer file.deinit();
    const ids = [_]u64{ 130, 330, 630, 3030, 4730 };
    for ([_]batches.Options{
        .{ .target_bytes = 64 * 1024 },
        .{ .target_bytes = 64 * 1024, .cache_limit_bytes = 200 * 1024 },
        .{ .mode = .strict },
    }) |base| for ([_]Request{ .{}, .{ .ids = &ids } }) |request| {
        var options = base;
        const serial = try pull(gpa, &file, options, request);
        for ([_]u32{ 2, 8 }) |workers| {
            options.workers = workers;
            try testing.expectEqual(serial, try pull(gpa, &file, options, request));
        }
        if (base.mode == .strict) {
            try testing.expectEqual(error.IncompleteGeometry, serial.rejected.?);
        } else {
            const expected: diagnostics.Coverage = if (request.ids == null) .{ .with_body = 48, .emitted = 46, .left_out = 2 } else .{ .with_body = 5, .emitted = 4, .left_out = 1 };
            try testing.expectEqual(expected, serial.products);
            if (request.ids == null) try testing.expect(serial.batches > 4);
        }
    };
}

test "limits exclude the same products at any thread count" {
    // The largest needs more scratch or more output than there is, which
    // excludes the product or ends the stream. The middle ones need most of the
    // scratch limit, which several threads then use at once.
    var radii: [40]f64 = undefined;
    for (&radii, 0..) |*radius, i| radius.* = switch (i % 20) {
        7 => 8,
        3, 4, 12 => 0.6,
        else => 0.1,
    };
    var file = try torusModel(&radii);
    defer file.deinit();
    const request: Request = .{ .quality = .{ .chord_error_metres = 0.0001, .max_angle_radians = 0.5 } };
    for ([_]batches.Options{
        .{ .scratch_limit_bytes = 3 * 1024 * 1024 },
        .{ .scratch_limit_bytes = 8 * 1024 * 1024, .output_limit_bytes = 8 * 1024 * 1024, .target_bytes = 1024 * 1024 },
    }) |base| {
        var options = base;
        const serial = try pull(gpa, &file, options, request);
        if (base.target_bytes == 1024 * 1024)
            try testing.expectEqual(error.GeometryTooLarge, serial.rejected.?)
        else
            try testing.expectEqual(diagnostics.Coverage{ .with_body = 40, .emitted = 38, .left_out = 2 }, serial.products);
        for ([_]u32{ 2, 3, 3 }) |workers| {
            options.workers = workers;
            try testing.expectEqual(serial, try pull(gpa, &file, options, request));
        }
    }
}

test "a limit does not notice what the mesh cache holds" {
    const h: Part, const l: Part, const s: Part = .{ .heavy, .light, .small };
    const rest: [12]Part = @splat(.small);
    const unshared: [12]Part = @splat(.unique);
    const heavy_first = .{ s, s, s, h } ++ rest ++ .{ l, l, h, l, l, l, h, l };
    const mib = 1024 * 1024;
    // At these limits the mapped mesh of a heavy product can only be built
    // apart from its own mesh. Otherwise it would depend on the other threads,
    // which walk later products early, whether the cache has it already.
    const Case = struct { parts: [24]Part = heavy_first, scratch: usize = 3_000_000, cache: usize = 32 * mib, chord: f64 = 0.002, nested: bool = false, emitted: u64 = 24 };
    for ([_]Case{
        .{ .scratch = 8_000_000, .chord = 0.001 },
        .{ .parts = .{ l, s, s, l } ++ rest ++ .{ h, l, l, h, s, s, h, l } },
        // The cache has no room for the mapped mesh.
        .{ .cache = 200 * 1024 },
        // It gives up on products that share nothing before any needs it.
        .{ .parts = .{ s, s, s, s } ++ unshared ++ .{ l, l, h, l, l, l, h, l } },
        .{ .nested = true },
        // Too little to build it at all.
        .{ .scratch = 2_000_000, .emitted = 15 },
    }) |case| {
        var file = try sharedModel(&case.parts, case.nested);
        defer file.deinit();
        const request: Request = .{ .quality = .{ .chord_error_metres = case.chord, .max_angle_radians = 0.5 } };
        const bailouts = mesh_cache.bailouts.load(.monotonic);
        var options: batches.Options = .{ .scratch_limit_bytes = case.scratch, .cache_limit_bytes = case.cache };
        const serial = try pull(gpa, &file, options, request);
        try testing.expectEqual(case.emitted, serial.products.emitted);
        for ([_]u32{ 2, 8 }) |workers| {
            options.workers = workers;
            try testing.expectEqual(serial, try pull(gpa, &file, options, request));
        }
        try testing.expectEqual(case.parts[4] == .unique, mesh_cache.bailouts.load(.monotonic) != bailouts);
    }
}

/// The iterator's memory after it returned everything.
fn memoryOf(file: *IfcFile, options: batches.Options, request: Request) !batches.Memory {
    const iterator = try batches.Iterator.createWithQuality(gpa, file, flags, request.ids, options, null, &.{}, request.quality);
    defer iterator.destroy();
    while (try iterator.next()) |batch| batch.destroy();
    try testing.expectEqual(0, iterator.products.left_out);
    return iterator.memory();
}

test "a product holds a mapped mesh once, however often it uses it" {
    const uses = 60;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    try writeTorus(w, 10, 1);
    try w.writeAll("#20=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#14));#21=IFCREPRESENTATIONMAP(#4,#20);\n");
    for (0..uses) |i| try w.print("#{d}=IFCMAPPEDITEM(#21,#5);", .{100 + i});
    for ([_]usize{ 1, uses }) |count| {
        const n = 1000 * count;
        try w.print("#{d}=IFCSHAPEREPRESENTATION($,'Body','MappedRepresentation',(#100", .{n});
        for (1..count) |i| try w.print(",#{d}", .{100 + i});
        try w.print("));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));#{d}=IFCWALL('{d}',$,$,$,$,$,#{d},$,$);\n", .{ n + 1, n, n + 2, n, n + 1 });
    }
    try w.writeAll(footer);
    var file = try load(out.written());
    defer file.deinit();
    const quality: curve_quality.Options = .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.5 };
    const expected = try pull(gpa, &file, .{}, .{ .quality = quality });
    try testing.expectEqual(@as(u64, 2), expected.products.emitted);
    // Without a cache every use would otherwise build its own.
    const options: batches.Options = .{ .cache_limit_bytes = 0 };
    try testing.expectEqual(expected, try pull(gpa, &file, options, .{ .quality = quality }));
    const once = try memoryOf(&file, options, .{ .ids = &.{1002}, .quality = quality });
    const often = try memoryOf(&file, options, .{ .ids = &.{1000 * uses + 2}, .quality = quality });
    try testing.expect(once.scratch_peak_bytes > 1024 * 1024);
    try testing.expect(often.scratch_peak_bytes < once.scratch_peak_bytes + 256 * 1024);
}

test "threads take no context memory" {
    // A profile with a hole owes a marker for every item.
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    try w.writeAll("#30=IFCCARTESIANPOINTLIST2D(((0.,0.),(4.,0.),(4.,4.),(0.,4.)));#31=IFCINDEXEDPOLYCURVE(#30,$,.F.);#32=IFCCARTESIANPOINTLIST2D(((1.,1.),(2.,1.),(2.,2.),(1.,2.)));");
    try w.writeAll("#33=IFCINDEXEDPOLYCURVE(#32,$,.F.);#34=IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#31,(#33));\n");
    for (1..101) |i| {
        const n = 100 * i;
        for (0..12) |k| try w.print("#{d}=IFCEXTRUDEDAREASOLID(#34,#4,#1,{d}.);", .{ n + k, k + 1 });
        try w.print("#{d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#{d}", .{ n + 20, n });
        for (1..12) |k| try w.print(",#{d}", .{n + k});
        try w.print("));#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));#{d}=IFCWALL('{d}',$,$,$,$,$,#{d},$,$);\n", .{ n + 21, n + 20, n + 30, n, n + 21 });
    }
    try w.writeAll(footer);
    var file = try load(out.written());
    defer file.deinit();
    const serial = try memoryOf(&file, .{ .target_bytes = 64 * 1024 }, .{});
    for ([_]u32{ 2, 8 }) |workers| {
        const wide = try memoryOf(&file, .{ .target_bytes = 64 * 1024, .workers = workers }, .{});
        try testing.expectEqual(serial.context_peak_bytes, wide.context_peak_bytes);
    }
}

test "finished products wait within the scratch limit" {
    const radii: [160]f64 = @splat(0.3);
    var file = try torusModel(&radii);
    defer file.deinit();
    const request: Request = .{ .quality = .{ .chord_error_metres = 0.001, .max_angle_radians = 0.5 } };
    var options: batches.Options = .{ .scratch_limit_bytes = 400_000 };
    const serial = try memoryOf(&file, options, request);
    options.workers = 8;
    const wide = try memoryOf(&file, options, request);
    // The work of eight threads, what waits, the last product of each thread
    // and the run of eight that `next` needs.
    const limit = options.scratch_limit_bytes;
    try testing.expect(wide.scratch_peak_bytes < 8 * 2 * limit + limit + 16 * serial.scratch_peak_bytes);
}

test "the output limit counts the same meshes at any thread count" {
    const radii: [48]f64 = @splat(0.1);
    var file = try torusModel(&radii);
    defer file.deinit();
    const request: Request = .{ .quality = .{ .chord_error_metres = 0.0005, .max_angle_radians = 0.5 } };
    for ([_]usize{ 100_000, 120_000, 140_000, 160_000, 200_000 }) |output| {
        var options: batches.Options = .{ .target_bytes = 1, .output_limit_bytes = output, .scratch_limit_bytes = 8 * 1024 * 1024 };
        const serial = try pull(gpa, &file, options, request);
        try testing.expectEqual(@as(usize, if (output == 100_000) 0 else 48), serial.batches);
        for ([_]u32{ 2, 8 }) |workers| {
            options.workers = workers;
            try testing.expectEqual(serial, try pull(gpa, &file, options, request));
        }
    }
}

test "strict mode names the product and the reason" {
    var parts: [24]Part = @splat(.small);
    parts[17] = .broken;
    var file = try sharedModel(&parts, false);
    defer file.deinit();
    for ([_]u32{ 1, 2, 8 }) |workers| {
        var report: diagnostics.Report = .{ .mode = .strict };
        try testing.expectError(error.IncompleteGeometry, native.prepare(gpa, &file, flags, .{ .report = &report, .execution = .{ .workers = workers } }));
        try testing.expectEqual(.invalid_geometry, report.failure.?);
        try testing.expectEqual(1830, report.failure_product_id);
    }
}

/// Acts at the nth allocation, whichever thread makes it.
const Trap = struct {
    remaining: std.atomic.Value(isize),
    action: union(enum) { cancel: *std.atomic.Value(u32), refuse_one, refuse_all },

    fn allocator(self: *Trap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn refuses(self: *Trap) bool {
        const left = self.remaining.fetchSub(1, .monotonic);
        switch (self.action) {
            .cancel => |token| {
                if (left == 0) token.store(1, .release);
                return false;
            },
            .refuse_one => return left == 0,
            .refuse_all => return left <= 0,
        }
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Trap = @ptrCast(@alignCast(ctx));
        return if (self.refuses()) null else gpa.rawAlloc(len, alignment, ret);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        return gpa.rawResize(memory, alignment, len, ret);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        return gpa.rawRemap(memory, alignment, len, ret);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        gpa.rawFree(memory, alignment, ret);
    }
};

/// How many allocations a preparation makes.
fn allocations(file: *IfcFile, batched: bool) !usize {
    var trap: Trap = .{ .remaining = .init(std.math.maxInt(isize)), .action = .refuse_one };
    _ = if (batched) try pull(trap.allocator(), file, .{ .workers = 3, .target_bytes = 64 * 1024 }, .{}) else try snapshot(trap.allocator(), file, 3, .{});
    return @intCast(std.math.maxInt(isize) - trap.remaining.load(.monotonic));
}

test "refused memory gives the serial result or an error, never part of it" {
    var file = try mappedModel(16);
    defer file.deinit();
    for ([_]bool{ false, true }) |batched| {
        const options: batches.Options = .{ .workers = 3, .target_bytes = 64 * 1024 };
        const serial = if (batched) try pull(gpa, &file, .{ .target_bytes = 64 * 1024 }, .{}) else try snapshot(gpa, &file, 1, .{});
        const total = try allocations(&file, batched);
        var failures: usize = 0;
        // The first allocations are the setup of the threads themselves.
        for (0..32) |i| {
            const at = if (i < 20) i else total * (i - 20) / 12;
            for ([_]Trap{ .{ .remaining = .init(@intCast(at)), .action = .refuse_one }, .{ .remaining = .init(@intCast(at)), .action = .refuse_all } }) |start| {
                var trap = start;
                const outcome = if (batched) pull(trap.allocator(), &file, options, .{}) else snapshot(trap.allocator(), &file, 3, .{});
                if (outcome) |value| {
                    try testing.expectEqual(serial, value);
                } else |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    failures += 1;
                }
            }
        }
        try testing.expect(failures > 16);
    }
}

test "cancellation stops every thread and returns no result" {
    var file = try mappedModel(16);
    defer file.deinit();
    for ([_]bool{ false, true }) |batched| {
        const total = try allocations(&file, batched);
        for (0..30) |i| {
            var token: std.atomic.Value(u32) = .init(0);
            // The last allocations may come after the last check.
            var trap: Trap = .{ .remaining = .init(@intCast(total * i / 40)), .action = .{ .cancel = &token } };
            const request: Request = .{ .cancellation = &token };
            try testing.expectError(error.Cancelled, if (batched)
                pull(trap.allocator(), &file, .{ .workers = 3, .target_bytes = 64 * 1024 }, request)
            else
                snapshot(trap.allocator(), &file, 3, request));
        }
    }
}
