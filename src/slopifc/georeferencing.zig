//! Opt-in engineering-to-map metadata. Geometry preparation never calls this.
//! Matrices are f64, column-major, and output numbers in the target MapUnit.
const std = @import("std");
const cold_host = @import("cold_host.zig").root_cold_dependencies;
const parser = cold_host.parser;
const registry = cold_host.schema_registry;
const units = cold_host.units;
const mapping = cold_host.geom_mapping;
const IfcFile = parser.IfcFile;
const Entity = parser.EntityInstance.EntityInstance;
const Mat4 = mapping.Mat4;

pub const Status = enum { supported, unsupported, invalid, ambiguous };
pub const Context = struct {
    id: []const u8,
    /// Null for a malformed subcontext parent; no recursive parent guessing.
    root_context_id: ?[]const u8,
    true_north: ?[2]f64 = null,
};
pub const ProjectedCRS = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    geodetic_datum: ?[]const u8 = null,
    vertical_datum: ?[]const u8 = null,
    map_projection: ?[]const u8 = null,
    map_zone: ?[]const u8 = null,
    map_unit_id: ?[]const u8 = null,
};
pub const Parameters = struct {
    first_coordinate: ?f64 = null,
    second_coordinate: ?f64 = null,
    height: ?f64 = null,
    eastings: ?f64 = null,
    northings: ?f64 = null,
    orthogonal_height: ?f64 = null,
    x_axis_abscissa: ?f64 = null,
    x_axis_ordinate: ?f64 = null,
    scale: ?f64 = null,
    factor_x: ?f64 = null,
    factor_y: ?f64 = null,
    factor_z: ?f64 = null,
};
pub const Operation = struct {
    id: []const u8,
    operation_type: []const u8,
    /// Verbatim STEP arguments preserve omitted, malformed and unsupported values.
    raw_arguments: []const u8,
    source_context_id: ?[]const u8,
    target_crs_id: ?[]const u8,
    project_id: ?[]const u8 = null,
    status: Status = .invalid,
    reason: ?[]const u8 = null,
    crs: ?ProjectedCRS = null,
    parameters: Parameters = .{},
    project_metres_per_unit: ?f64 = null,
    target_metres_per_unit: ?f64 = null,
    /// Informational only; never applied on top of the coordinate operation.
    true_north: ?[2]f64 = null,
    map_from_model_units: ?[16]f64 = null,
    map_from_model_metres: ?[16]f64 = null,
};
pub const Metadata = struct {
    schema: ?[]const u8,
    schema_supported: bool,
    matrix_layout: []const u8 = "column_major",
    contexts: []const Context,
    operations: []const Operation,
};
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    data: Metadata,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn isLegacy(name: []const u8) bool {
    const schema = registry.find(name) orelse return false;
    return schema.release == .ifc2x3_tc1;
}

const operation_types = [_][]const u8{ "IFCMAPCONVERSION", "IFCMAPCONVERSIONSCALED", "IFCRIGIDOPERATION", "IFCCOORDINATEOPERATION" };

/// Owned metadata survives file closure. Only allocation failure is an API error;
/// absent/unsupported/invalid georeferencing is represented in the returned data.
pub fn read(allocator: std.mem.Allocator, file: *const IfcFile) std.mem.Allocator.Error!Report {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const declared = file.header.schemaName();
    const schema = if (declared) |name| registry.find(name) else null;
    const legacy = if (schema) |s| s.release == .ifc2x3_tc1 else false;
    var contexts: std.ArrayList(Context) = .empty;
    for ([_][]const u8{ "IFCGEOMETRICREPRESENTATIONCONTEXT", "IFCGEOMETRICREPRESENTATIONSUBCONTEXT" }) |kind| {
        var it = file.byType(kind);
        while (it.next()) |context| {
            const root = rootContext(file, context);
            try contexts.append(a, .{
                .id = try idString(a, context.id),
                .root_context_id = if (root) |r| try idString(a, r.id) else null,
                .true_north = if (root) |r| trueNorth(file, r) else null,
            });
        }
    }
    var operations: std.ArrayList(Operation) = .empty;
    for (operation_types) |kind| {
        var it = file.byType(kind);
        while (it.next()) |operation| {
            try operations.append(a, try inspectOperation(a, file, operation, if (schema) |s| s.release else null));
        }
    }
    if (legacy) try @import("georeferencing_legacy.zig").append(a, file, &operations);
    // Count every declared operation, including invalid and unsupported ones.
    // A second declaration must never silently select the first CRS.
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    for (operations.items) |op| {
        const entry = try counts.getOrPut(a, op.source_context_id orelse continue);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }
    for (operations.items) |*op| {
        if (counts.get(op.source_context_id orelse continue).? > 1) {
            op.* = rejected(op.*, .ambiguous, "multiple_operations_for_source");
            op.map_from_model_units = null;
            op.map_from_model_metres = null;
        }
    }
    // Allocate before copying the arena into the result: a node allocated
    // after the copy would be recorded only in this local arena and leak.
    const schema_name = if (declared) |name| try a.dupe(u8, name) else null;
    const context_rows = try contexts.toOwnedSlice(a);
    const operation_rows = try operations.toOwnedSlice(a);
    return .{ .arena = arena, .data = .{
        .schema = schema_name,
        .schema_supported = schema != null,
        .contexts = context_rows,
        .operations = operation_rows,
    } };
}

pub fn writeFileJson(allocator: std.mem.Allocator, writer: *std.Io.Writer, file: *const IfcFile) !void {
    var report = try read(allocator, file);
    defer report.deinit();
    try std.json.Stringify.value(report.data, .{}, writer);
}

/// Owned, sentinel-terminated UTF-8 JSON, independent of the file.
pub fn fileJson(allocator: std.mem.Allocator, file: *const IfcFile) std.mem.Allocator.Error![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeFileJson(allocator, &output.writer, file) catch return error.OutOfMemory;
    return output.toOwnedSliceSentinel(0);
}

fn rootContext(file: *const IfcFile, context: Entity) ?Entity {
    if (context.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) return context;
    if (!context.isType("IFCGEOMETRICREPRESENTATIONSUBCONTEXT")) return null;
    const parent = file.refAt(context, 6) orelse return null;
    return if (parent.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) parent else null;
}

pub fn trueNorth(file: *const IfcFile, context: Entity) ?[2]f64 {
    const north = file.refAt(context, 5) orelse return null;
    if (!north.isType("IFCDIRECTION")) return null;
    const ratios = north.listAt(0) orelse return null;
    if (ratios.len != 2) return null;
    const x = ratios[0].value.asReal() orelse return null;
    const y = ratios[1].value.asReal() orelse return null;
    return if (std.math.isFinite(x) and std.math.isFinite(y)) .{ x, y } else null;
}

fn inspectOperation(a: std.mem.Allocator, file: *const IfcFile, entity: Entity, release: ?registry.Release) !Operation {
    var result: Operation = .{
        .id = try idString(a, entity.id),
        .operation_type = try a.dupe(u8, entity.type_name),
        .raw_arguments = try a.dupe(u8, entity.source),
        .source_context_id = try refString(a, entity, 0),
        .target_crs_id = try refString(a, entity, 1),
    };
    const target = file.refAt(entity, 1);
    if (target) |crs| if (crs.isType("IFCPROJECTEDCRS")) {
        result.crs = .{
            .name = try stringCopy(a, crs, 0),
            .description = try stringCopy(a, crs, 1),
            .geodetic_datum = try stringCopy(a, crs, 2),
            .vertical_datum = try stringCopy(a, crs, 3),
            .map_projection = try stringCopy(a, crs, 4),
            .map_zone = try stringCopy(a, crs, 5),
            .map_unit_id = try refString(a, crs, 6),
        };
    };
    const rigid = entity.isType("IFCRIGIDOPERATION");
    result.parameters = if (rigid) .{ .first_coordinate = rigidLength(entity, 2), .second_coordinate = rigidLength(entity, 3), .height = number(entity, 4) } else .{
        .eastings = number(entity, 2),
        .northings = number(entity, 3),
        .orthogonal_height = number(entity, 4),
        .x_axis_abscissa = number(entity, 5),
        .x_axis_ordinate = number(entity, 6),
        .scale = number(entity, 7),
        .factor_x = number(entity, 8),
        .factor_y = number(entity, 9),
        .factor_z = number(entity, 10),
    };
    if (release == null or release == .ifc2x3_tc1) return rejected(result, .unsupported, "unsupported_schema");
    const scaled = entity.isType("IFCMAPCONVERSIONSCALED");
    if ((!entity.isType("IFCMAPCONVERSION") and !scaled and !rigid) or ((scaled or rigid) and release != .ifc4x3_add2)) return rejected(result, .unsupported, "unsupported_operation");
    const context = file.refAt(entity, 0) orelse return rejected(result, .invalid, "invalid_source_context");
    if (!context.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) {
        return rejected(result, if (context.isType("IFCPROJECTEDCRS") or context.isType("IFCGEOGRAPHICCRS")) .unsupported else .invalid, "source_must_be_root_context");
    }
    const dimension = number(context, 2) orelse return rejected(result, .invalid, "invalid_context_dimension");
    if (dimension != 2 and dimension != 3) return rejected(result, .invalid, "invalid_context_dimension");
    const crs = target orelse return rejected(result, .invalid, "invalid_target_crs");
    if (!crs.isType("IFCPROJECTEDCRS")) return rejected(result, .unsupported, "unsupported_target_crs");
    if (crs.stringAt(0) == null) return rejected(result, .invalid, "invalid_target_crs");
    var project: ?Entity = null;
    var projects = file.byType("IFCPROJECT");
    while (projects.next()) |candidate| {
        for (candidate.listAt(7) orelse continue) |entry| {
            if (entry.value.asRef() != context.id) continue;
            if (project != null and project.?.id != candidate.id) return rejected(result, .ambiguous, "multiple_projects_for_context");
            project = candidate;
        }
    }
    const owner = project orelse return rejected(result, .invalid, "missing_project_for_context");
    result.project_id = try idString(a, owner.id);
    const source_unit = units.resolveProjectLengthStrict(file, owner) orelse return rejected(result, .invalid, "invalid_project_length_unit");
    result.project_metres_per_unit = source_unit.scale_to_metres;
    const target_unit_value = crs.valueAt(6) orelse return rejected(result, .invalid, "invalid_map_unit");
    const target_unit = if (target_unit_value == .omitted) source_unit else units.resolveNamedLengthStrict(file, target_unit_value.asRef() orelse return rejected(result, .invalid, "invalid_map_unit")) orelse return rejected(result, .invalid, "invalid_map_unit");
    result.target_metres_per_unit = target_unit.scale_to_metres;
    const wcs = worldPlacement(file, context, dimension) orelse return rejected(result, .invalid, "invalid_world_coordinate_system");
    result.true_north = trueNorth(file, context);
    if (rigid) {
        if (typedNumber(entity, 2, "IFCPLANEANGLEMEASURE") != null and typedNumber(entity, 3, "IFCPLANEANGLEMEASURE") != null)
            return rejected(result, .unsupported, "rigid_angular_coordinates");
        const x = rigidLength(entity, 2) orelse return rejected(result, .invalid, "invalid_rigid_coordinates");
        const y = rigidLength(entity, 3) orelse return rejected(result, .invalid, "invalid_rigid_coordinates");
        const z = optionalNumber(entity, 4, 0) orelse return rejected(result, .invalid, "invalid_rigid_height");
        if (source_unit.scale_to_metres != target_unit.scale_to_metres) return rejected(result, .unsupported, "rigid_unequal_length_units");
        var translation = Mat4.identity();
        translation.m[3] = x;
        translation.m[7] = y;
        translation.m[11] = z;
        const from_units = Mat4.mul(translation, wcs.invertOrthonormal());
        var inverse_units = Mat4.identity();
        inverse_units.m[0] = 1 / source_unit.scale_to_metres;
        inverse_units.m[5] = inverse_units.m[0];
        inverse_units.m[10] = inverse_units.m[0];
        const from_metres = Mat4.mul(from_units, inverse_units);
        for ([_]Mat4{ from_units, from_metres }) |matrix| for (matrix.m) |v| {
            if (!std.math.isFinite(v)) return rejected(result, .invalid, "nonfinite_transform");
        };
        result.map_from_model_units = columnMajor(from_units);
        result.map_from_model_metres = columnMajor(from_metres);
        result.status = .supported;
        return result;
    }
    if (optionalNumber(entity, 5, 1) == null or optionalNumber(entity, 6, 0) == null or optionalNumber(entity, 7, 1) == null)
        return rejected(result, .invalid, "invalid_parameters");
    return mapConversion(result, wcs, scaled);
}

pub fn worldPlacement(file: *const IfcFile, context: Entity, dimension: f64) ?Mat4 {
    const wcs_id = context.refIdAt(4) orelse return null;
    const placement = file.byId(wcs_id) orelse return null;
    if (!placement.isType(if (dimension == 3) "IFCAXIS2PLACEMENT3D" else "IFCAXIS2PLACEMENT2D")) return null;
    return mapping.strictAxisPlacementTransform(file, wcs_id);
}

pub fn mapConversion(operation: Operation, wcs: Mat4, scaled: bool) Operation {
    var result = operation;
    const p = result.parameters;
    const east = p.eastings orelse return rejected(result, .invalid, "invalid_parameters");
    const north = p.northings orelse return rejected(result, .invalid, "invalid_parameters");
    const height = p.orthogonal_height orelse return rejected(result, .invalid, "invalid_parameters");
    var ax = p.x_axis_abscissa orelse 1;
    var ay = p.x_axis_ordinate orelse 0;
    const axis_magnitude = @max(@abs(ax), @abs(ay));
    if (axis_magnitude == 0) return rejected(result, .invalid, "invalid_axis");
    ax /= axis_magnitude;
    ay /= axis_magnitude;
    const axis_length = @sqrt(ax * ax + ay * ay);
    ax /= axis_length;
    ay /= axis_length;
    const scale = p.scale orelse 1;
    if (scale == 0) return rejected(result, .invalid, "invalid_scale");
    const fx = if (scaled) p.factor_x orelse return rejected(result, .invalid, "invalid_factors") else 1;
    const fy = if (scaled) p.factor_y orelse return rejected(result, .invalid, "invalid_factors") else 1;
    const fz = if (scaled) p.factor_z orelse return rejected(result, .invalid, "invalid_factors") else 1;
    if (fx == 0 or fy == 0 or fz == 0) return rejected(result, .invalid, "invalid_factors");
    const conversion: Mat4 = .{ .m = .{ scale * fx * ax, -scale * fy * ay, 0, east, scale * fx * ay, scale * fy * ax, 0, north, 0, 0, scale * fz, height, 0, 0, 0, 1 } };
    const from_units = Mat4.mul(conversion, wcs.invertOrthonormal());
    var inverse_units = Mat4.identity();
    inverse_units.m[0] = 1 / result.project_metres_per_unit.?;
    inverse_units.m[5] = inverse_units.m[0];
    inverse_units.m[10] = inverse_units.m[0];
    const from_metres = Mat4.mul(from_units, inverse_units);
    for ([_]Mat4{ from_units, from_metres }) |matrix| {
        for (matrix.m) |value| if (!std.math.isFinite(value)) return rejected(result, .invalid, "nonfinite_transform");
        for (0..3) |column| {
            if (matrix.m[column] == 0 and matrix.m[4 + column] == 0 and matrix.m[8 + column] == 0) return rejected(result, .invalid, "degenerate_transform");
        }
    }
    result.map_from_model_units = columnMajor(from_units);
    result.map_from_model_metres = columnMajor(from_metres);
    result.status = .supported;
    return result;
}

pub fn rejected(result: Operation, status: Status, reason: []const u8) Operation {
    var copy = result;
    copy.status = status;
    copy.reason = reason;
    return copy;
}
fn rigidLength(entity: Entity, index: usize) ?f64 {
    return typedNumber(entity, index, "IFCLENGTHMEASURE");
}
pub fn typedNumber(entity: Entity, index: usize, name: []const u8) ?f64 {
    const v = entity.valueAt(index) orelse return null;
    if (v != .typed_wrapper) return null;
    const w = v.typed_wrapper;
    if (!std.ascii.eqlIgnoreCase(w.name, name) or w.inner.len != 1) return null;
    const n = w.inner[0].value.asReal() orelse return null;
    return if (std.math.isFinite(n)) n else null;
}
fn number(entity: Entity, index: usize) ?f64 {
    const value = (entity.valueAt(index) orelse return null).asReal() orelse return null;
    return if (std.math.isFinite(value)) value else null;
}
fn optionalNumber(entity: Entity, index: usize, default: f64) ?f64 {
    const value = entity.valueAt(index) orelse return null;
    return if (value == .omitted) default else number(entity, index);
}
pub fn idString(a: std.mem.Allocator, id: u64) ![]const u8 {
    return a.print("{d}", .{id});
}
fn refString(a: std.mem.Allocator, entity: Entity, index: usize) !?[]const u8 {
    return if (entity.refIdAt(index)) |id| try idString(a, id) else null;
}
fn stringCopy(a: std.mem.Allocator, entity: Entity, index: usize) !?[]const u8 {
    return if (entity.stringAt(index)) |value| try a.dupe(u8, value) else null;
}
fn columnMajor(matrix: Mat4) [16]f64 {
    var output: [16]f64 = undefined;
    for (0..4) |row| for (0..4) |column| {
        output[column * 4 + row] = matrix.m[row * 4 + column];
    };
    return output;
}

const fixture = cold_host.testing_georeferencing_fixture;
const step_fixture = cold_host.testing_step_fixture;

fn transformed(matrix: [16]f64, point: [3]f64) [3]f64 {
    var result: [3]f64 = undefined;
    for (0..3) |i| result[i] = matrix[i] * point[0] + matrix[4 + i] * point[1] + matrix[8 + i] * point[2] + matrix[12 + i];
    return result;
}
fn expectPoint(expected: [3]f64, actual: [3]f64) !void {
    for (expected, actual) |e, v| try std.testing.expectApproxEqAbs(e, v, 1e-9);
}

test "contexts report true north without a coordinate operation" {
    const source = step_fixture.document("IFC2X3", &.{
        "#1=IFCDIRECTION((-0.28,0.96));",
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.00001,#4,#1);",
        "#3=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#2,$,.MODEL_VIEW.,$);",
        "#4=IFCAXIS2PLACEMENT3D(#5,$,$);",
        "#5=IFCCARTESIANPOINT((0.,0.,0.));",
    });
    var file = try parser.parseBytes(std.testing.allocator, source, "north.ifc");
    defer file.deinit();
    var report = try read(std.testing.allocator, &file);
    defer report.deinit();
    try std.testing.expectEqual(0, report.data.operations.len);
    try std.testing.expectEqual(2, report.data.contexts.len);
    for (report.data.contexts) |context| try std.testing.expectEqual([2]f64{ -0.28, 0.96 }, context.true_north.?);
}

test "georeferencing: WCS inverse, rotation, unit composition and owned u64 metadata" {
    var file = try parser.parseBytes(std.testing.allocator, fixture.source, "map.ifc");
    var report = try read(std.testing.allocator, &file);
    defer report.deinit();
    file.deinit();
    const op = report.data.operations[0];
    try std.testing.expectEqual(Status.supported, op.status);
    try std.testing.expectEqualStrings("18446744073709551615", op.id);
    try std.testing.expectEqualStrings("EPSG:1234", op.crs.?.name.?);
    try std.testing.expectEqual(@as(f64, 0.001), op.project_metres_per_unit.?);
    try std.testing.expectEqual(@as(f64, 1), op.target_metres_per_unit.?);
    try expectPoint(.{ 500.6, 600.8, 11 }, transformed(op.map_from_model_units.?, .{ 1000, 3000, 4000 }));
    try expectPoint(.{ 500.6, 600.8, 11 }, transformed(op.map_from_model_metres.?, .{ 1, 3, 4 }));
    try std.testing.expectEqual(op.true_north.?, report.data.contexts[0].true_north.?);
    try std.testing.expect(report.data.contexts[1].true_north == null);
    try std.testing.expectEqualStrings("10", report.data.contexts[3].root_context_id.?);
    try std.testing.expectEqual(@as(?[]const u8, null), report.data.contexts[4].root_context_id);
}

test "rigid translation composes inverse rotated WCS in inherited millimetres" {
    const source = step_fixture.document("IFC4X3_ADD2", &(fixture.entities ++ .{
        "#40=IFCRIGIDOPERATION(#10,#22,IFCLENGTHMEASURE(100.),IFCLENGTHMEASURE(200.),3.);",
    }));
    var file = try parser.parseBytes(std.testing.allocator, source, "rigid.ifc");
    defer file.deinit();
    var report = try read(std.testing.allocator, &file);
    defer report.deinit();
    const op = report.data.operations[0];
    try std.testing.expectEqual(Status.supported, op.status);
    try expectPoint(.{ 104, 205, 9 }, transformed(op.map_from_model_units.?, .{ 995, 2004, 3006 }));
    try expectPoint(.{ 104, 205, 9 }, transformed(op.map_from_model_metres.?, .{ 0.995, 2.004, 3.006 }));
    try std.testing.expect(op.parameters.eastings == null);
    const json = try fileJson(std.testing.allocator, &file);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "first_coordinate") != null);
}

test "IFC2X3 project property sets place the control point independently of true north" {
    var file = try parser.parseBytes(std.testing.allocator, @embedFile("testing/georeferencing-ifc2x3.ifc.txt"), "map.ifc");
    var report = try read(std.testing.allocator, &file);
    defer report.deinit();
    file.deinit();
    try std.testing.expect(report.data.schema_supported);
    try std.testing.expectEqual(1, report.data.operations.len);
    const op = report.data.operations[0];
    try std.testing.expectEqual(Status.supported, op.status);
    try std.testing.expectEqualStrings("ePSet_MapConversion", op.operation_type);
    try std.testing.expectEqualStrings("EPSG:4095", op.crs.?.name.?);
    try std.testing.expectEqual([2]f64{ 0.6, 0.8 }, op.true_north.?);
    try expectPoint(.{ 651283.4, 1172346.8, 6 }, transformed(op.map_from_model_metres.?, .{ 10, 0, 0 }));
}
