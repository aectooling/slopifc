//! In-memory conversion orchestration shared by the CLI and WASM package.
//!
//! Filesystem concerns (opening destinations and choosing names) stay in the
//! host adapter. This module owns the format dispatch and STEP geometry
//! fallback so every binding produces the same bytes.

const std = @import("std");
const serializers = @import("serializers/serializers.zig");
const geom_scope = @import("geom/scope.zig");

pub const Format = serializers.formatName.Format;

pub const StepMode = enum(u32) {
    none = 0,
    faceted_brep = 1,
    tessellated = 2,
};

pub const Result = struct {
    stats: ?serializers.common.ExportStats = null,
    step_mode: StepMode = .none,
};

pub const Outputs = struct {
    main: *std.Io.Writer,
    /// Required for OBJ so the primary file can reference its material file.
    sidecar: ?*std.Io.Writer = null,
    sidecar_name: ?[]const u8 = null,
};

pub fn write(
    file: *serializers.common.IfcFile,
    format: Format,
    outputs: Outputs,
    geom_options: geom_scope.ConvertGeomOptions,
) !Result {
    return writeWithGlb(file, format, outputs, geom_options, NativeGlbWriter{});
}

const NativeGlbWriter = struct {
    fn write(_: @This(), file: *serializers.common.IfcFile, writer: *std.Io.Writer, options: geom_scope.ConvertGeomOptions) !serializers.common.ExportStats {
        return serializers.glb.write(file, writer, options);
    }
};

/// Reuse the host's existing render-builder specialization for GLB preparation.
pub fn writeWithGlb(
    file: *serializers.common.IfcFile,
    format: Format,
    outputs: Outputs,
    geom_options: geom_scope.ConvertGeomOptions,
    glb_writer: anytype,
) !Result {
    if (geom_options.dxf != null and format != .dxf) return error.InvalidOptions;
    if (geom_options.step_mode != null and format != .step) return error.InvalidOptions;
    if (geom_options.mesh_preview and format != .glb) return error.InvalidOptions;
    if (geom_options.express_ids != null and !format.isGeometry()) return error.InvalidOptions;
    return switch (format) {
        .ifc => blk: {
            try serializers.step.write(file, outputs.main);
            break :blk .{};
        },
        .json => blk: {
            try serializers.json.write(file, outputs.main);
            break :blk .{};
        },
        .obj => blk: {
            const sidecar = outputs.sidecar orelse return error.MissingObjSidecar;
            const sidecar_name = outputs.sidecar_name orelse return error.MissingObjSidecarName;
            const stats = try serializers.obj.write(
                file,
                outputs.main,
                sidecar,
                sidecar_name,
                geom_options,
            );
            break :blk .{ .stats = stats };
        },
        .step => writeGeometryStep(file, outputs.main, geom_options),
        .dxf => blk: {
            const stats = try serializers.dxf.write(file, outputs.main, geom_options);
            break :blk .{ .stats = stats };
        },
        .glb => .{ .stats = try glb_writer.write(file, outputs.main, geom_options) },
    };
}

fn writeGeometryStep(
    file: *serializers.common.IfcFile,
    writer: *std.Io.Writer,
    geom_options: geom_scope.ConvertGeomOptions,
) !Result {
    const mode = geom_options.step_mode orelse .auto;
    var prepared = try serializers.tess.PreparedGeometry.init(file, geom_options, mode != .tessellated, .collect, @import("geom/geom.zig").targetAllocator());
    defer prepared.deinit();
    if (mode != .tessellated) {
        if (serializers.step_faceted_brep.writePrepared(file, writer, geom_options, &prepared)) |stats| {
            return .{ .stats = stats, .step_mode = .faceted_brep };
        } else |err| {
            if (mode == .brep or (err != error.NoGeometryToExport and err != error.UnrepresentableBrepGeometry)) {
                geometryStepFailure(geom_options, err);
                return err;
            }
        }
    }
    const stats = serializers.step_tessellated.writePrepared(file, writer, geom_options, &prepared) catch |err| {
        geometryStepFailure(geom_options, err);
        return err;
    };
    return .{ .stats = stats, .step_mode = .tessellated };
}

// A rejected B-Rep probe is not fatal when AP242 can represent the mesh. Only
// the final conversion failure belongs in the whole-result failure field.
fn geometryStepFailure(options: geom_scope.ConvertGeomOptions, err: anyerror) void {
    const report = options.diagnostics orelse return;
    if (report.failure != null) return;
    switch (err) {
        error.OutOfMemory => report.fatal(.out_of_memory),
        error.GeometryTooLarge => report.fatal(.resource_limit),
        error.IncompleteGeometry, error.UnrepresentableBrepGeometry, error.CollapsedTessellatedGeometry, error.NonFiniteMeshCoordinate, error.InvalidGeometryScale => report.fatal(.invalid_geometry),
        error.NoGeometryToExport => if (report.counts.exported_products != 0) {
            report.fatal(.invalid_geometry);
        },
        else => {}, // Product-local coordinate refusals keep their partial file.
    }
}

// Explicit precision and units keep serializer fixtures on the certified geometry path.
const test_context =
    "#900001=IFCCARTESIANPOINT((0.,0.,0.));\n" ++
    "#900002=IFCAXIS2PLACEMENT3D(#900001,$,$);\n" ++
    "#900003=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#900002,$);";
const test_metres =
    "#900004=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
    "#900005=IFCUNITASSIGNMENT((#900004));";

test "STEP conversion keeps closed, open, and mixed item geometry" {
    const fixture = @import("testing/step_fixture.zig");
    const parser = @import("parser/parser.zig");
    const presentation = serializers.step_presentation;
    const a = std.testing.allocator;
    const cases = .{
        .{ fixture.document("IFC4", &.{
            test_context,                                                    test_metres,
            "#1=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",                  "#2=IFCEXTRUDEDAREASOLID(#1,$,$,2.);",
            "#10=IFCSHAPEREPRESENTATION(#900003,'Body','SweptSolid',(#2));", "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));",
            "#12=IFCWALL('closed',$,$,$,$,$,#11,$,$);",
        }), StepMode.faceted_brep, @as(usize, 1) },
        .{ fixture.document("IFC4", &.{
            test_context,                                                      test_metres,
            "#3=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));", "#4=IFCTRIANGULATEDFACESET(#3,$,.F.,((1,2,3)),$);",
            "#10=IFCSHAPEREPRESENTATION(#900003,'Body','Tessellation',(#4));", "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));",
            "#12=IFCWALL('open',$,$,$,$,$,#11,$,$);",
        }), StepMode.tessellated, @as(usize, 1) },
        .{ fixture.document("IFC4", &.{
            test_context,                                                      test_metres,
            "#1=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",                    "#2=IFCEXTRUDEDAREASOLID(#1,$,$,2.);",
            "#3=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));", "#4=IFCTRIANGULATEDFACESET(#3,$,.F.,((1,2,3)),$);",
            "#5=IFCCIRCLEPROFILEDEF(.AREA.,$,$,1.);",                          "#6=IFCEXTRUDEDAREASOLID(#5,$,$,2.);",
            "#10=IFCSHAPEREPRESENTATION(#900003,'Body','Mixed',(#2,#4,#6));",  "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));",
            "#12=IFCWALL('mixed',$,$,$,$,$,#11,$,$);",
        }), StepMode.tessellated, @as(usize, 3) },
    };
    inline for (cases, 0..) |case, index| {
        var file = try parser.parseBytes(a, case[0], "shells.ifc");
        defer file.deinit();
        if (index != 0) {
            var direct: std.Io.Writer.Allocating = .init(a);
            defer direct.deinit();
            try std.testing.expectError(if (index == 1) error.NoGeometryToExport else error.UnrepresentableBrepGeometry, serializers.step_faceted_brep.write(&file, &direct.writer, .{}));
            try std.testing.expectEqual(@as(usize, 0), direct.written().len);
        }
        if (index != 0) {
            var forced: std.Io.Writer.Allocating = .init(a);
            defer forced.deinit();
            try std.testing.expectError(if (index == 1) error.NoGeometryToExport else error.UnrepresentableBrepGeometry, write(&file, .step, .{ .main = &forced.writer }, .{ .step_mode = .brep }));
            try std.testing.expectEqual(0, forced.written().len);
        }
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var report: @import("geom/diagnostics.zig").Report = .{};
        const result = try write(&file, .step, .{ .main = &output.writer }, .{ .diagnostics = &report });
        try std.testing.expectEqual(case[1], result.step_mode);
        try std.testing.expectEqual(@as(usize, 1), result.stats.?.exported);
        try std.testing.expectEqual(@as(usize, 0), result.stats.?.skipped);
        try std.testing.expectEqual(@as(u64, 1), report.counts.attempted_products);
        try std.testing.expectEqual(@as(u64, 1), report.counts.exported_products);
        if (case[1] == .tessellated) {
            try std.testing.expectEqual(case[2], std.mem.count(u8, output.written(), "=TRIANGULATED_SURFACE_SET("));
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, output.written(), "=CLOSED_SHELL("));
        } else {
            try std.testing.expectEqual(case[2], std.mem.count(u8, output.written(), "=FACETED_BREP("));
        }
        try presentation.validateReferences(a, output.written());
        if (index == 1) {
            var strict: @import("geom/diagnostics.zig").Report = .{ .mode = .strict };
            var strict_output: std.Io.Writer.Allocating = .init(a);
            defer strict_output.deinit();
            const strict_result = try write(&file, .step, .{ .main = &strict_output.writer }, .{ .diagnostics = &strict });
            try std.testing.expectEqual(StepMode.tessellated, strict_result.step_mode);
            try std.testing.expectEqual(@as(u64, 1), strict.counts.attempted_products);
        }
    }
}

// Behavioral coverage for the tessellated fallback's coordinate precision lives
// in `serializers/serializers.zig` so test imports stay within that module.
