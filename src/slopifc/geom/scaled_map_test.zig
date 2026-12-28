//! Render contracts for scaled IfcMappedItem leaves (#173).
const std = @import("std");
const testing = std.testing;
const a = testing.allocator;
const parser = @import("../parser/parser.zig");
const native = @import("../native_geometry.zig");
const batches = @import("../geometry_batches.zig");
const prepared = @import("prepared_geometry.zig");
const diagnostics = @import("diagnostics.zig");
const quality = @import("curve_quality.zig");
const vec = @import("vec.zig");

const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_include_normals |
    prepared.prepare_flag_subtract_openings | prepared.prepare_flag_include_bounds;
const adaptive = quality.Options{ .chord_error_metres = 0.0005, .max_angle_radians = 0.35 };
const context =
    \\#1=IFCCARTESIANPOINT((0.,0.,0.));
    \\#2=IFCAXIS2PLACEMENT3D(#1,$,$);
    \\#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
    \\#4=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
    \\#5=IFCUNITASSIGNMENT((#4));
    \\#6=IFCPROJECT('P',$,$,$,$,$,$,(#3),#5);
    \\#7=IFCDIRECTION((0.,0.,1.));
    \\#8=IFCDIRECTION((1.,0.,0.));
    \\#9=IFCDIRECTION((0.,-1.,0.));
;
const rod =
    \\#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.05);
    \\#11=IFCEXTRUDEDAREASOLID(#10,$,#7,1.);
;
const plane =
    \\#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,1.),(0.,1.,1.)));
    \\#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);
;
const axial =
    \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
    \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,2.25);
    \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,50.);
;
const mixed =
    \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.5,$);
    \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.75,$);
    \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,3.,$,1.,8.);
;

fn fixture(comptime source: []const u8, comptime transforms: []const u8, comptime extra: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        context,                                                source,                                       transforms,
        "#12=IFCSHAPEREPRESENTATION(#3,'Body','Model',(#11));", "#13=IFCREPRESENTATIONMAP(#2,#12);",          "#30=IFCMAPPEDITEM(#13,#20);",
        "#31=IFCMAPPEDITEM(#13,#21);",                          "#32=IFCMAPPEDITEM(#13,#22);",                "#33=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#30,#31,#32));",
        "#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));",            "#35=IFCMEMBER('member',$,$,$,$,$,#34,$,$);", extra,
    });
}

test "scaled maps keep the rod section and place both endpoints even at the segment limit" {
    var file = try parser.parseBytes(a, fixture(rod, axial, ""), "length.ifc");
    defer file.deinit();
    var q = adaptive;
    q.max_segments = 23;
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.prepare(a, &file, flags, .{ .quality = q, .report = &report });
    defer result.render_storage.deinit(a);
    const s = result.render_storage;
    try testing.expectEqualSlices(u32, &.{46}, s.geometry_vertex_counts);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, s.instance_geometry_indices);
    try testing.expectEqualSlices(u8, &.{ 0, 4, 4 }, s.instance_flags);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, s.batch_instance_counts);
    try testing.expectEqual(2, result.shared_cache_hits);
    for ([_]f32{ 1, 2.25, 50 }, 0..) |height, i| {
        const m = s.instance_matrices[16 * i ..][0..16];
        try testing.expectEqualSlices(f32, &.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, height, 0, 0, 0, 0, 1 }, m);
        const fields = s.vertex_chunks.chunks[0];
        for (0..23) |k| {
            const pair = fields[12 * k ..][0..12];
            try testing.expectApproxEqAbs(@as(f32, 0.05), @sqrt(pair[0] * pair[0] + pair[1] * pair[1]), 1e-7);
            try testing.expectEqual(@as(f32, 0), pair[2] * m[10]);
            try testing.expectEqual(height, pair[8] * m[10]);
        }
    }
    try testing.expect(s.model_bounds[5] >= 50 and s.model_bounds[5] < 50.001);
}

test "scaled maps bind uniform and radial stretch to the correct chord budget with or without retained masters" {
    var file = try parser.parseBytes(a, fixture(rod, mixed, ""), "size.ifc");
    defer file.deinit();
    for ([_]usize{ 0, 1, 1024 * 1024 }) |limit| {
        const iter = try batches.Iterator.createWithQuality(a, &file, flags, null, .{ .workers = 2, .mode = .strict, .cache_limit_bytes = limit }, null, &.{}, adaptive);
        defer iter.destroy();
        const batch = (try iter.next()).?;
        defer batch.destroy();
        const s = batch.result.render_storage;
        try testing.expectEqualSlices(u32, &.{ 0, 0, 1 }, s.instance_geometry_indices);
        try testing.expectEqual(2, s.geometry_vertex_counts.len);
        try testing.expect(s.geometry_vertex_counts[1] > s.geometry_vertex_counts[0]);
        for (s.instance_geometry_indices, 0..) |g, i| {
            const n: f64 = @floatFromInt(s.geometry_vertex_counts[g] / 2);
            const scale = s.instance_matrices[i * 16];
            try testing.expectEqual(([_]f32{ 1.5, 1.75, 3 })[i], scale);
            try testing.expect(0.05 * scale * (1 - @cos(std.math.pi / n)) <= adaptive.chord_error_metres);
        }
        try testing.expect(try iter.next() == null);
    }
}

test "scaled maps project stretch into the positioned solid plane" {
    const along_x =
        \\#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.05);
        \\#11=IFCEXTRUDEDAREASOLID(#10,#14,#7,1.);
        \\#14=IFCAXIS2PLACEMENT3D(#1,#8,#7);
    ;
    const scales =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,8.,$,1.,1.);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,8.);
    ;
    var file = try parser.parseBytes(a, fixture(along_x, scales, ""), "position.ifc");
    defer file.deinit();
    var result = try native.prepare(a, &file, flags, .{ .quality = adaptive });
    defer result.render_storage.deinit(a);
    const s = result.render_storage;
    try testing.expectEqualSlices(u32, &.{ 0, 0, 1 }, s.instance_geometry_indices);
    try testing.expectEqual(46, s.geometry_vertex_counts[0]);
    try testing.expect(s.geometry_vertex_counts[1] >= 126);
}

test "scaled maps compose nested rotations and translations with nonuniform scale and inverse-transpose normals" {
    const nested =
        \\#14=IFCCARTESIANPOINT((10.,20.,30.));
        \\#15=IFCDIRECTION((0.,1.,0.));
        \\#16=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#15,$,#14,2.,#7);
        \\#17=IFCREPRESENTATIONMAP(#2,#33);
        \\#18=IFCMAPPEDITEM(#17,#16);
        \\#19=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#18));
        \\#36=IFCPRODUCTDEFINITIONSHAPE($,$,(#19));
        \\#37=IFCMEMBER('nested',$,$,$,$,$,#36,$,$);
    ;
    var file = try parser.parseBytes(a, fixture(plane, mixed, nested), "nested.ifc");
    defer file.deinit();
    var result = try native.prepare(a, &file, flags, .{ .quality = adaptive, .express_ids = &.{37} });
    defer result.render_storage.deinit(a);
    const s = result.render_storage;
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, s.instance_geometry_indices);
    try testing.expectEqualSlices(u64, &.{11}, s.geometry_representation_item_ids);
    try testing.expectEqualSlices(u8, &.{ 4, 4, 4 }, s.instance_flags);
    const matrix = s.instance_matrices[32..48];
    try testing.expectEqualSlices(f32, &.{ 0, 6, 0, 0, -2, 0, 0, 0, 0, 0, 16, 0, 10, 20, 30, 1 }, matrix);
    const v = s.vertex_chunks.chunks[0];
    const normal = vec.normalize(.{ -v[4] / 2, v[3] / 6, v[5] / 16 }).?;
    const expected = vec.normalize(vec.cross(.{ 0, 6, 16 }, .{ -2, 0, 16 })).?;
    try testing.expectApproxEqAbs(@as(f64, 1), vec.dot(normal, expected), 1e-6);
    for ([_][3]f32{ .{ 10, 20, 30 }, .{ 10, 26, 46 }, .{ 8, 20, 46 } }) |point| for (point, 0..) |coordinate, axis| {
        try testing.expect(s.model_bounds[axis] <= coordinate and coordinate <= s.model_bounds[axis + 3]);
    };
}

test "scaled maps transform shared smooth extrusion normals and split sharp corners on request" {
    const box =
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
        \\#11=IFCEXTRUDEDAREASOLID(#10,$,#7,1.);
        \\#14=IFCDIRECTION((0.,1.,0.));
    ;
    const copies =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,4.);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM(#14,$,#1,3.,#7,0.5,6.);
    ;
    var file = try parser.parseBytes(a, fixture(box, copies, ""), "smooth.ifc");
    defer file.deinit();
    for ([_]bool{ false, true }) |crease| {
        const extra = if (crease) prepared.prepare_flag_crease_normals else 0;
        var result = try native.prepare(a, &file, flags | extra, .{ .quality = adaptive });
        defer result.render_storage.deinit(a);
        const s = result.render_storage;
        try testing.expectEqual(3, result.render.instance_count);
        const g = s.instance_geometry_indices[2];
        if (crease) {
            try testing.expectEqual(24, s.geometry_vertex_counts[g]);
            try testing.expectEqual(0, s.instance_flags[2]);
        } else {
            try testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, s.instance_geometry_indices);
            try testing.expectEqual(8, s.geometry_vertex_counts[g]);
            try testing.expectEqualSlices(f32, &.{ 0, 3, 0, 0, -0.5, 0, 0, 0, 0, 0, 6, 0, 0, 0, 0, 1 }, s.instance_matrices[32..48]);
        }
        const v = s.vertex_chunks.chunks[s.geometry_vertex_chunk_indices[g]];
        const indices = s.index_chunks.chunks[s.geometry_index_chunk_indices[g]][s.geometry_index_offsets[g]..][0..36];
        var sums: [8]vec.Vec3 = @splat(@splat(0));
        for (0..12) |i| {
            const face = indices[i * 3 ..][0..3];
            var p: [3]vec.Vec3 = undefined;
            for (face, &p) |index, *point| {
                const b = index * 6;
                point.* = if (crease) .{ v[b], v[b + 1], v[b + 2] } else .{ -0.5 * v[b + 1], 3 * v[b], 6 * v[b + 2] };
            }
            const n = vec.normalize(vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]))).?;
            for (face) |index| {
                const b = index * 6;
                if (crease) {
                    try testing.expectApproxEqAbs(@as(f64, 1), vec.dot(n, .{ v[b + 3], v[b + 4], v[b + 5] }), 1e-6);
                } else {
                    // A unit source face normal transforms with the reciprocal
                    // stretch along its world axis. Sum before normalizing.
                    sums[index] = vec.add(sums[index], .{ 2 * n[0], n[1] / 3, n[2] / 6 });
                }
            }
        }
        if (!crease) for (sums, 0..) |sum, i| {
            const b = 6 * i;
            const normal = vec.normalize(.{ -2 * v[b + 4], v[b + 3] / 3, v[b + 5] / 6 }).?;
            try testing.expectApproxEqAbs(@as(f64, 1), vec.dot(normal, vec.normalize(sum).?), 1e-6);
        };
    }
}

test "scaled maps do not admit a singular operator or let a coarse cached rod hide a segment limit" {
    const singular =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.5,$);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,0.);
    ;
    var invalid = try parser.parseBytes(a, fixture(plane, singular, ""), "singular.ifc");
    defer invalid.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    try testing.expectError(error.IncompleteGeometry, native.prepare(a, &invalid, flags, .{ .quality = adaptive, .report = &report }));
    const radial =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.01,$);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.02,$);
    ;
    var file = try parser.parseBytes(a, fixture(rod, radial, ""), "cap.ifc");
    defer file.deinit();
    var q = adaptive;
    q.max_segments = 23;
    // The next cache level needs 32. Exact sampling still fits.
    var result = try native.prepare(a, &file, flags, .{ .quality = q });
    defer result.render_storage.deinit(a);
    try testing.expectEqual(3, result.render.instance_count);
    var large = try parser.parseBytes(a, fixture(rod, mixed, ""), "radial.ifc");
    defer large.deinit();
    q.max_segments = 32;
    var excluded = try native.prepare(a, &large, flags, .{ .quality = q });
    defer excluded.render_storage.deinit(a);
    try testing.expectEqual(0, excluded.render.instance_count);
    try testing.expectEqual(1, excluded.products.left_out);
    var strict = diagnostics.Report{ .mode = .strict };
    try testing.expectError(error.GeometryTooLarge, native.prepare(a, &large, flags, .{ .quality = q, .report = &strict }));
}

test "scaled maps keep reflections baked and crease angles in the scaled frame" {
    const reflected =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.5,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,2.,$,3.,4.);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,#9,#1,2.,$,3.,4.);
    ;
    var file = try parser.parseBytes(a, fixture(plane, reflected, ""), "mirror.ifc");
    defer file.deinit();
    for ([_]u32{ 0, prepared.prepare_flag_crease_normals }) |crease| {
        var result = try native.prepare(a, &file, flags | crease, .{ .quality = adaptive });
        defer result.render_storage.deinit(a);
        const s = result.render_storage;
        try testing.expectEqual(@as(u32, if (crease == 0) 2 else 3), result.render.geometry_count);
        const g = s.instance_geometry_indices[2];
        try testing.expectEqual(0, s.instance_flags[2]);
        try testing.expectEqualSlices(f32, &.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }, s.instance_matrices[32..48]);
        const v = s.vertex_chunks.chunks[0];
        var p: [3]vec.Vec3 = undefined;
        for (0..3) |i| {
            const base = 6 * s.index_chunks.chunks[0][s.geometry_index_offsets[g] + i];
            p[i] = .{ v[base], v[base + 1], v[base + 2] };
            try testing.expect(v[base + 3] < 0 and v[base + 4] > 0 and v[base + 5] > 0);
        }
        const normal = vec.cross(vec.sub(p[1], p[0]), vec.sub(p[2], p[0]));
        try testing.expectEqualSlices(f64, &.{ -12, 8, 6 }, &normal);
    }
}

test "scaled maps isolate a host with a through opening from the uncut copies" {
    const box =
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
        \\#11=IFCEXTRUDEDAREASOLID(#10,$,#7,1.);
    ;
    const opening =
        \\#40=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#30));
        \\#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));
        \\#42=IFCLOCALPLACEMENT($,#2);
        \\#43=IFCWALL('host',$,$,$,$,#42,#41,$,$);
        \\#44=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);
        \\#45=IFCEXTRUDEDAREASOLID(#44,$,#7,1.5);
        \\#46=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#45));
        \\#47=IFCPRODUCTDEFINITIONSHAPE($,$,(#46));
        \\#48=IFCOPENINGELEMENT('hole',$,$,$,$,#42,#47,$,.OPENING.);
        \\#49=IFCRELVOIDSELEMENT('cut',$,$,$,#43,#48);
    ;
    var file = try parser.parseBytes(a, fixture(box, mixed, opening), "cut.ifc");
    defer file.deinit();
    for ([_]bool{ false, true }) |subtract| {
        var result = try native.prepare(a, &file, if (subtract) flags else flags & ~prepared.prepare_flag_subtract_openings, .{ .quality = adaptive });
        defer result.render_storage.deinit(a);
        try testing.expectEqual(@as(u32, if (subtract) 2 else 1), result.render.geometry_count);
        var closed: [4]u8 = undefined;
        var areas: [4]f64 = undefined;
        var volumes: [4]f64 = undefined;
        try native.bodies(a, &result.render, &closed, &areas, &volumes);
        const s = result.render_storage;
        for (s.instance_entity_indices, 0..) |entity, i| if (s.entity_express_ids[entity] == 43) {
            try testing.expectEqual(1, closed[i]);
            try testing.expectApproxEqAbs(@as(f64, if (subtract) 12 else 13.5), volumes[i], 1e-5);
        };
    }
}

test "scaled maps retry from f64 when scaling would amplify a local cast beyond the source precision" {
    // 1.1 rounds up by 2.38e-8 locally. At 100000x that is over 2 mm,
    // while baking from the source gives exactly 110000 in binary32.
    const sloped =
        \\#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.1,0.,0.),(0.,1.,0.)));
        \\#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);
    ;
    const scales =
        \\#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,1.,$);
        \\#21=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,2.,$);
        \\#22=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,100000.,$);
    ;
    var file = try parser.parseBytes(a, fixture(sloped, scales, ""), "amplified.ifc");
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.prepare(a, &file, flags, .{ .report = &report });
    defer result.render_storage.deinit(a);
    const s = result.render_storage;
    try testing.expectEqualSlices(u32, &.{ 0, 0, 1 }, s.instance_geometry_indices);
    try testing.expectEqual(@as(f32, 110000), s.geometry_bounds[9]);
    try testing.expectEqual(@as(f32, 1), s.instance_matrices[32]);
}

fn singleMap(comptime source: []const u8, comptime operator: []const u8) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        context,                                                               source,                                      operator,
        "#12=IFCSHAPEREPRESENTATION(#3,'Body','Model',(#11));",                "#13=IFCREPRESENTATIONMAP(#2,#12);",         "#30=IFCMAPPEDITEM(#13,#20);",
        "#33=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#30));", "#34=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));", "#35=IFCMEMBER('member',$,$,$,$,$,#34,$,$);",
    });
}

fn expectBakedSpan(bytes: []const u8, axis: usize, expected: f32) !void {
    var file = try parser.parseBytes(a, bytes, "precision.ifc");
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.prepare(a, &file, flags | prepared.prepare_flag_coordinate_to_origin, .{ .quality = adaptive, .report = &report });
    defer result.render_storage.deinit(a);
    const s = result.render_storage;
    try testing.expectEqual(1, result.render.instance_count);
    try testing.expectEqual(@as(f32, 1), s.instance_matrices[5 * axis]);
    try testing.expectEqual(expected, s.geometry_bounds[axis + 3] - s.geometry_bounds[axis]);
}

test "scaled maps bake a distant triangle when the rounded scale loses its offset cancellation" {
    const triangle =
        \\#10=IFCCARTESIANPOINTLIST3D(((15000.,0.,0.),(15010.,0.,0.),(15000.,10.,0.)));
        \\#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);
        \\#14=IFCCARTESIANPOINT((-61500.,0.,0.));
    ;
    try expectBakedSpan(singleMap(triangle, "#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#14,4.1,$);"), 0, 41);
}

test "scaled maps bake a long extrusion when axial matrix rounding exceeds precision" {
    const column =
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);
        \\#11=IFCEXTRUDEDAREASOLID(#10,$,#7,50000.);
    ;
    try expectBakedSpan(singleMap(column, "#20=IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM($,$,#1,1.,$,1.,1.1);"), 2, 55000);
}

test "scaled maps include the SI upload in the strict source budget" {
    const triangle =
        \\#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(100.,0.,0.),(0.,100.,0.)));
        \\#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);
    ;
    const bytes = singleMap(triangle, "#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,10.,$);");
    const mm = try std.mem.replaceOwned(u8, a, bytes, "$,.METRE.", ".MILLI.,.METRE.");
    defer a.free(mm);
    try expectBakedSpan(mm, 0, 1);
}

test "scaled maps preserve the normal of a tiny YZ triangle enlarged to a metre" {
    const triangle =
        \\#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(0.,4.76837158203125E-7,0.),(0.,0.,4.76837158203125E-7)));
        \\#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);
    ;
    const bytes = singleMap(triangle, "#20=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#1,2097152.,$);");
    var file = try parser.parseBytes(a, bytes, "normal.ifc");
    defer file.deinit();
    var result = try native.prepare(a, &file, flags, .{ .quality = adaptive });
    defer result.render_storage.deinit(a);
    try testing.expectEqual(1, result.render.instance_count);
    const v = result.render_storage.vertex_chunks.chunks[0];
    for (0..3) |i| try testing.expectEqualSlices(f32, &.{ 1, 0, 0 }, v[6 * i + 3 ..][0..3]);
}

test "scaled maps survive a postponed 40 km batch in millimetres with and without a cache" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const source = try std.mem.replaceOwned(u8, a, @embedFile("../testing/geometry.ifc.txt"), "1002000.", "41002000.");
    defer a.free(source);
    const scaled = try std.mem.replaceOwned(u8, a, source, "3D($,$,#1,1.,$)", "3DNONUNIFORM($,$,#1,1.,$,1.,2.5)");
    defer a.free(scaled);
    var file = try parser.parseBytes(a, scaled, "spatial.ifc");
    defer file.deinit();
    for ([_]usize{ 0, 1024 * 1024 }) |limit| {
        const iter = try batches.Iterator.createWithQuality(a, &file, flags | prepared.prepare_flag_coordinate_to_origin, null, .{ .workers = 2, .cache_limit_bytes = limit }, null, &.{}, adaptive);
        defer iter.destroy();
        for ([_]f64{ 1000, 41002 }) |x| {
            const batch = (try iter.next()).?;
            defer batch.destroy();
            const s = batch.result.render_storage;
            try testing.expectEqual(1, batch.result.render.instance_count);
            try testing.expectApproxEqAbs(x, s.model_origin[0], 1e-6);
            try testing.expectApproxEqAbs(@as(f64, 3.75), s.model_origin[2], 1e-6);
            try testing.expectEqual(@as(f32, 2.5), s.instance_matrices[10]);
            try testing.expectEqual(@as(f32, 3), s.geometry_bounds[5]);
        }
        try testing.expect(try iter.next() == null);
    }
}

fn placedMaps(comptime x: []const u8, comptime other: []const u8, comptime reverse: bool) []const u8 {
    const scaled =
        "#14=IFCCARTESIANPOINT((" ++ x ++ ",0.,0.));\n" ++
        \\#100=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#14,10.,$);
        \\#101=IFCMAPPEDITEM(#13,#100);
        \\#103=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#101));
        \\#104=IFCPRODUCTDEFINITIONSHAPE($,$,(#103));
        \\#105=IFCMEMBER('a',$,$,$,$,$,#104,$,$);
        ;
    const second =
        "#15=IFCCARTESIANPOINT((" ++ other ++ ",0.,0.));\n" ++
        \\#110=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#15,10.,$);
        \\#111=IFCMAPPEDITEM(#13,#110);
        \\#113=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#111));
        \\#114=IFCPRODUCTDEFINITIONSHAPE($,$,(#113));
        \\#115=IFCMEMBER('b',$,$,$,$,$,#114,$,$);
        ;
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        context,
        "#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(5.1,0.,0.),(0.,1.,0.)));",
        "#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);",
        "#12=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#11));",
        "#13=IFCREPRESENTATIONMAP(#2,#12);",
        if (reverse) second else scaled,
        if (reverse) scaled else second,
    });
}

fn expectComplete(report: *const diagnostics.Report) !void {
    try testing.expectEqual(2, report.counts.attempted_products);
    try testing.expectEqual(2, report.counts.exported_products);
    try testing.expectEqual(2, report.counts.emitted_items);
    try testing.expectEqual(0, report.observed_count);
    try testing.expectEqual(null, report.failure);
}

test "scaled maps retry with the final origin and count each product once" {
    // The local error in f32(5.1) * 10 fits alone. Translation after
    // rebasing uses the remaining budget even for an exact absolute offset.
    inline for (.{
        .{ "32768.0009999", "-32819.0009999", diagnostics.Mode.best_effort },
        .{ "4096.0000999", "-4147.0000999", diagnostics.Mode.strict },
        .{ "1000000.", "934412.9980002", diagnostics.Mode.best_effort },
        .{ "1000000.", "991756.9998002", diagnostics.Mode.strict },
    }) |case| {
        inline for (.{ false, true }) |reverse| {
            var file = try parser.parseBytes(a, placedMaps(case[0], case[1], reverse), "placed.ifc");
            defer file.deinit();
            const options = flags | prepared.prepare_flag_coordinate_to_origin;
            var report = diagnostics.Report{ .mode = case[2] };
            var result = try native.prepare(a, &file, options, .{ .report = &report });
            defer result.render_storage.deinit(a);
            try testing.expectEqual(2, result.render.instance_count);
            try expectComplete(&report);
            if (!@import("builtin").single_threaded) for ([_]usize{ 0, 1, 1024 * 1024 }) |limit| {
                const iter = try batches.Iterator.create(a, &file, options, null, .{ .mode = case[2], .workers = 2, .cache_limit_bytes = limit }, null, &.{});
                defer iter.destroy();
                var count: usize = 0;
                while (try iter.next()) |batch| {
                    defer batch.destroy();
                    count += batch.result.render.instance_count;
                }
                try testing.expectEqual(2, count);
                try expectComplete(&iter.report);
            };
        }
    }
}

test "scaled maps still share when large offsets cancel at the final origin" {
    var file = try parser.parseBytes(a, placedMaps("1000000.", "1000051.", false), "nearby.ifc");
    defer file.deinit();
    var report = diagnostics.Report{ .mode = .strict };
    var result = try native.prepare(a, &file, flags | prepared.prepare_flag_coordinate_to_origin, .{ .report = &report });
    defer result.render_storage.deinit(a);
    try expectComplete(&report);
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, result.render_storage.instance_geometry_indices);
    try testing.expectEqual(10, result.render_storage.instance_matrices[0]);
}

test "scaled maps rebuild the frame when a direct neighbour fails final precision" {
    // The scaled rightmost vertex moves the midpoint by half a micrometre.
    // The first case also fails the scale itself. In the other two cases
    // only the direct neighbour fails, so retrying that item cannot help.
    inline for (.{
        .{ "991756.9998002", "1000000.", diagnostics.Mode.strict, 995903.9999001 },
        .{ "991693.", "999999.0000999", diagnostics.Mode.strict, 995872.0 },
        .{ "934349.", "999999.00490615", diagnostics.Mode.best_effort, 967200.0 },
    }) |case| {
        const bytes = comptime @import("../testing/step_fixture.zig").document("IFC4", &.{
            context,
            "#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(5.1,0.,0.),(0.,1.,0.)));",
            "#11=IFCTRIANGULATEDFACESET(#10,$,.F.,((1,2,3)),$);",
            "#12=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#11));",
            "#13=IFCREPRESENTATIONMAP(#2,#12);",
            "#14=IFCCARTESIANPOINT((1000000.,0.,0.));",
            "#100=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#14,10.,$);",
            "#101=IFCMAPPEDITEM(#13,#100);",
            "#103=IFCSHAPEREPRESENTATION(#3,'Body','MappedRepresentation',(#101));",
            "#104=IFCPRODUCTDEFINITIONSHAPE($,$,(#103));",
            "#105=IFCMEMBER('a',$,$,$,$,$,#104,$,$);",
            "#15=IFCCARTESIANPOINT((" ++ case[0] ++ ",0.,0.));",
            "#110=IFCAXIS2PLACEMENT3D(#15,$,$);",
            "#111=IFCLOCALPLACEMENT($,#110);",
            "#116=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(51.,0.,0.),(0.,10.,0.)));",
            "#117=IFCTRIANGULATEDFACESET(#116,$,.F.,((1,2,3)),$);",
            "#118=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#117));",
            "#114=IFCPRODUCTDEFINITIONSHAPE($,$,(#118));",
            "#115=IFCMEMBER('b',$,$,$,$,#111,#114,$,$);",
            "#16=IFCCARTESIANPOINT((" ++ case[1] ++ ",0.,0.));",
            "#120=IFCAXIS2PLACEMENT3D(#16,$,$);",
            "#121=IFCLOCALPLACEMENT($,#120);",
            "#126=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,10.,0.)));",
            "#127=IFCTRIANGULATEDFACESET(#126,$,.F.,((1,2,3)),$);",
            "#128=IFCSHAPEREPRESENTATION(#3,'Body','Tessellation',(#127));",
            "#124=IFCPRODUCTDEFINITIONSHAPE($,$,(#128));",
            "#125=IFCMEMBER('c',$,$,$,$,#121,#124,$,$);",
        });
        var file = try parser.parseBytes(a, bytes, "neighbour.ifc");
        defer file.deinit();
        var report = diagnostics.Report{ .mode = case[2] };
        var result = try native.prepare(a, &file, flags | prepared.prepare_flag_coordinate_to_origin, .{ .report = &report });
        defer result.render_storage.deinit(a);
        try testing.expectEqual(3, result.render.instance_count);
        try testing.expectApproxEqAbs(@as(f64, case[3]), result.render_storage.model_origin[0], 1e-9);
        try testing.expectEqual(3, report.counts.attempted_products);
        try testing.expectEqual(3, report.counts.exported_products);
        try testing.expectEqual(3, report.counts.emitted_items);
        try testing.expectEqual(0, report.observed_count);
        try testing.expectEqual(null, report.failure);
    }
}
