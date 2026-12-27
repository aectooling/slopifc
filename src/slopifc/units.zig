//! Canonical IFC unit resolution shared by serializers and renderers.
//!
//! Complete IFC models name their units through `IfcProject.UnitsInContext`.
//! Small focused fixtures sometimes omit the project, so a lone declared
//! assignment remains a documented fallback. Once a project is present,
//! unrelated declarations are never consulted.

const std = @import("std");
const parser = @import("parser/parser.zig");

const ArgumentValue = parser.ArgumentValue;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;

const max_conversion_depth: usize = 16;

pub const LengthUnit = struct {
    /// Multiplier from model coordinates to metres.
    scale_to_metres: f64 = 1,
    /// Prefix on a directly assigned `IfcSIUnit`, including the STEP dots.
    /// Conversion-based units have no preservable prefix and are emitted as
    /// metres after applying `scale_to_metres` to their coordinates.
    direct_si_prefix: ?[]const u8 = null,
};

pub const PlaneAngleUnit = union(enum) {
    /// No plane-angle unit is assigned; focused geometry defaults to radians.
    absent,
    scale_to_radians: f64,
    /// An assigned unit cannot provide a finite, positive angular scale.
    invalid,

    pub fn factor(self: PlaneAngleUnit) ?f64 {
        return switch (self) {
            .absent => 1,
            .scale_to_radians => |scale| scale,
            .invalid => null,
        };
    }
};

/// Resolve only when angular geometry needs it. Unrelated declarations and
/// human-readable unit names cannot override the project's unit assignment.
pub fn resolvePlaneAngle(file: *const IfcFile) PlaneAngleUnit {
    return switch (resolveStrict(file, .plane_angle)) {
        .absent => .absent,
        .invalid => .invalid,
        .scale => |scale| .{ .scale_to_radians = scale },
    };
}

/// Opt-in physical-accuracy consumers must distinguish unusable units from the
/// legacy neutral fallback. An absent length assignment still means metres.
pub fn resolveLengthStrict(file: *const IfcFile) ?f64 {
    return switch (resolveStrict(file, .length)) {
        .absent => 1,
        .invalid => null,
        .scale => |scale| scale,
    };
}

const StrictKind = enum { length, plane_angle };
const StrictScale = union(enum) { absent, scale: f64, invalid };

fn unitKind(comptime kind: StrictKind) []const u8 {
    return if (kind == .length) ".LENGTHUNIT." else ".PLANEANGLEUNIT.";
}

fn resolveStrict(file: *const IfcFile, comptime kind: StrictKind) StrictScale {
    var saw_project = false;
    var projects = file.byType("IFCPROJECT");
    while (projects.next()) |project| {
        saw_project = true;
        const value = project.valueAt(8) orelse continue;
        if (value == .omitted) continue;
        const id = value.asRef() orelse return .invalid;
        return resolveStrictAssignment(file, file.byId(id) orelse return .invalid, kind);
    }
    if (saw_project) return .absent;
    // As with length units, a declared assignment supports project-less fixtures.
    var assignments = file.byType("IFCUNITASSIGNMENT");
    if (assignments.next()) |assignment| return resolveStrictAssignment(file, assignment, kind);
    return .absent;
}

fn resolveStrictAssignment(file: *const IfcFile, assignment: EntityInstance, comptime kind: StrictKind) StrictScale {
    if (!assignment.isType("IFCUNITASSIGNMENT")) return .invalid;
    const units = assignment.listAt(0) orelse return .invalid;
    if (units.len == 0) return .invalid;
    var result: StrictScale = .absent;
    for (units) |arg| {
        const id = arg.value.asRef() orelse return .invalid;
        const unit = file.byId(id) orelse return .invalid;
        // Monetary units have no UnitType; neither resolver consumes them.
        if (unit.isType("IFCMONETARYUNIT")) continue;
        const actual_kind = unit.enumAt(1) orelse return .invalid;
        if (!std.ascii.eqlIgnoreCase(actual_kind, unitKind(kind))) continue;
        if (result != .absent) return .invalid;
        var visited: [max_conversion_depth]u64 = undefined;
        result = .{ .scale = strictUnitScale(file, unit, &visited, 0, kind) orelse return .invalid };
    }
    return result;
}

fn strictUnitScale(file: *const IfcFile, unit: EntityInstance, visited: *[max_conversion_depth]u64, depth: usize, comptime kind: StrictKind) ?f64 {
    if (depth == visited.len) return null;
    for (visited[0..depth]) |id| if (id == unit.id) return null;
    visited[depth] = unit.id;
    const actual_kind = unit.enumAt(1) orelse return null;
    if (!std.ascii.eqlIgnoreCase(actual_kind, unitKind(kind))) return null;
    if (unit.isType("IFCSIUNIT")) {
        if ((unit.valueAt(0) orelse return null) != .derived) return null;
        const name = unit.enumAt(3) orelse return null;
        if (!std.ascii.eqlIgnoreCase(name, if (kind == .length) ".METRE." else ".RADIAN.")) return null;
        const prefix = unit.valueAt(2) orelse return null;
        return switch (prefix) {
            .omitted => 1,
            .enum_ => |value| siPrefixScale(value),
            else => null,
        };
    }
    if (!unit.isType("IFCCONVERSIONBASEDUNIT") and !unit.isType("IFCCONVERSIONBASEDUNITWITHOFFSET")) return null;
    // Geometry displacements need a multiplicative scale, not an affine offset.
    if (unit.isType("IFCCONVERSIONBASEDUNITWITHOFFSET")) {
        const offset = (unit.valueAt(4) orelse return null).asReal() orelse return null;
        if (offset != 0) return null;
    }
    const dimensions = file.refAt(unit, 0) orelse return null;
    if (!dimensions.isType("IFCDIMENSIONALEXPONENTS") or dimensions.args.len != 7) return null;
    for (dimensions.args, 0..) |arg, index| switch (arg.value) {
        .integer => |exponent| if (exponent != @as(i64, if (kind == .length and index == 0) 1 else 0)) return null,
        else => return null,
    };
    const factor = conversionFactor(file, unit) orelse return null;
    const base_scale = strictUnitScale(file, factor.base, visited, depth + 1, kind) orelse return null;
    const scale = factor.ratio * base_scale;
    return if (validScale(scale)) scale else null;
}

/// Return a single factor for a conversion unit. The strict resolver validates
/// the dimensions and the complete chain separately.
pub fn conversionFactor(file: *const IfcFile, unit: EntityInstance) ?struct { ratio: f64, base: EntityInstance } {
    const measure = file.refAt(unit, 3) orelse return null;
    if (!measure.isType("IFCMEASUREWITHUNIT")) return null;
    const ratio = boundedNumericMeasure(measure.valueAt(0) orelse return null, 0) orelse return null;
    if (!validScale(ratio)) return null;
    return .{ .ratio = ratio, .base = file.refAt(measure, 1) orelse return null };
}

fn boundedNumericMeasure(value: ArgumentValue, depth: usize) ?f64 {
    if (depth == max_conversion_depth) return null;
    return switch (value) {
        .real => |number| number,
        .integer => |number| @floatFromInt(number),
        .typed_wrapper => |wrapper| if (wrapper.inner.len == 1)
            boundedNumericMeasure(wrapper.inner[0].value, depth + 1)
        else
            null,
        else => null,
    };
}

/// Resolve the file's effective length unit without allocating.
pub fn resolveLength(file: *const IfcFile) LengthUnit {
    var saw_project = false;
    var projects = file.byType("IFCPROJECT");
    while (projects.next()) |project| {
        saw_project = true;
        // UnitsInContext is attribute 8 in all bundled IFC schemas.
        const value = project.valueAt(8) orelse continue;
        if (value == .omitted) continue;
        const assignment_id = value.asRef() orelse return .{};
        const assignment = file.byId(assignment_id) orelse return .{};
        return resolveAssignment(file, assignment) orelse .{};
    }
    if (saw_project) return .{};

    var assignments = file.byType("IFCUNITASSIGNMENT");
    if (assignments.next()) |assignment| return resolveAssignment(file, assignment) orelse .{};
    return .{};
}

fn resolveAssignment(file: *const IfcFile, assignment: EntityInstance) ?LengthUnit {
    if (!std.ascii.eqlIgnoreCase(assignment.type_name, "IFCUNITASSIGNMENT") or assignment.args.len == 0) return null;
    const units = switch (assignment.args[0].value) {
        .list => |list| list,
        else => return null,
    };
    for (units) |arg| {
        const unit_id = switch (arg.value) {
            .ref_ => |id| id,
            else => continue,
        };
        const unit = file.byId(unit_id) orelse continue;
        var visited: [max_conversion_depth]u64 = undefined;
        if (resolveUnit(file, unit, &visited, 0, false)) |value| return value;
    }
    return null;
}

fn resolveUnit(
    file: *const IfcFile,
    unit: EntityInstance,
    visited: *[max_conversion_depth]u64,
    depth: usize,
    comptime strict: bool,
) ?LengthUnit {
    if (depth >= max_conversion_depth) return null;
    for (visited[0..depth]) |id| {
        if (id == unit.id) return null;
    }
    visited[depth] = unit.id;

    if (std.ascii.eqlIgnoreCase(unit.type_name, "IFCSIUNIT")) return resolveSiUnit(unit);
    if (!std.ascii.eqlIgnoreCase(unit.type_name, "IFCCONVERSIONBASEDUNIT") and
        !std.ascii.eqlIgnoreCase(unit.type_name, "IFCCONVERSIONBASEDUNITWITHOFFSET")) return null;
    if (unit.args.len < 4) return null;
    if (strict) {
        const dimensions = file.refAt(unit, 0) orelse return null;
        if (!dimensions.isType("IFCDIMENSIONALEXPONENTS") or dimensions.args.len != 7) return null;
        for (dimensions.args, 0..) |dimension, i| {
            if (dimension.value != .integer or dimension.value.integer != @as(i64, if (i == 0) 1 else 0)) return null;
        }
    }
    if (strict and unit.isType("IFCCONVERSIONBASEDUNITWITHOFFSET")) {
        const offset = numericMeasure(unit.valueAt(4) orelse return null) orelse return null;
        if (offset != 0) return null;
    }
    switch (unit.args[1].value) {
        .enum_ => |actual| if (!std.ascii.eqlIgnoreCase(actual, ".LENGTHUNIT.")) return null,
        else => return null,
    }

    const measure_id = switch (unit.args[3].value) {
        .ref_ => |id| id,
        else => return null,
    };
    const measure = file.byId(measure_id) orelse return null;
    if (!std.ascii.eqlIgnoreCase(measure.type_name, "IFCMEASUREWITHUNIT") or measure.args.len < 2) return null;
    const factor = numericMeasure(measure.args[0].value) orelse return null;
    if (!validScale(factor)) return null;

    const base_id = switch (measure.args[1].value) {
        .ref_ => |id| id,
        else => return null,
    };
    const base = file.byId(base_id) orelse return null;
    const base_value = resolveUnit(file, base, visited, depth + 1, strict) orelse return null;
    const scale = factor * base_value.scale_to_metres;
    if (!validScale(scale)) return null;
    return .{ .scale_to_metres = scale, .direct_si_prefix = null };
}

/// Exact, explicit named length unit. No neutral-metre fallback or offset units.
pub fn resolveNamedLengthStrict(file: *const IfcFile, id: u64) ?LengthUnit {
    var visited: [max_conversion_depth]u64 = undefined;
    return resolveUnit(file, file.byId(id) orelse return null, &visited, 0, true);
}

/// Resolve this project's single length unit; missing, ambiguous or invalid units fail.
pub fn resolveProjectLengthStrict(file: *const IfcFile, project: EntityInstance) ?LengthUnit {
    if (!project.isType("IFCPROJECT")) return null;
    const assignment = file.refAt(project, 8) orelse return null;
    if (!assignment.isType("IFCUNITASSIGNMENT")) return null;
    const entries = assignment.listAt(0) orelse return null;
    var result: ?LengthUnit = null;
    for (entries) |entry| {
        const id = entry.value.asRef() orelse return null;
        const unit = file.byId(id) orelse return null;
        if (unit.isType("IFCMONETARYUNIT")) continue;
        const kind = unit.enumAt(1) orelse return null;
        if (!std.ascii.eqlIgnoreCase(kind, ".LENGTHUNIT.")) continue;
        if (result != null) return null;
        result = resolveNamedLengthStrict(file, id) orelse return null;
    }
    return result;
}

fn resolveSiUnit(unit: EntityInstance) ?LengthUnit {
    if (unit.args.len < 4) return null;
    const unit_type = switch (unit.args[1].value) {
        .enum_ => |value| value,
        else => return null,
    };
    const name = switch (unit.args[3].value) {
        .enum_ => |value| value,
        else => return null,
    };
    if (!std.ascii.eqlIgnoreCase(unit_type, ".LENGTHUNIT.") or
        !std.ascii.eqlIgnoreCase(name, ".METRE.")) return null;
    const prefix: []const u8 = switch (unit.args[2].value) {
        .omitted => "$",
        .enum_ => |value| value,
        else => return null,
    };
    const scale = siPrefixScale(prefix) orelse return null;
    return .{ .scale_to_metres = scale, .direct_si_prefix = prefix };
}

fn numericMeasure(value: ArgumentValue) ?f64 {
    return switch (value) {
        .real => |number| number,
        .integer => |number| @floatFromInt(number),
        .typed_wrapper => |wrapper| if (wrapper.inner.len == 1)
            numericMeasure(wrapper.inner[0].value)
        else
            null,
        else => null,
    };
}

fn validScale(scale: f64) bool {
    return std.math.isFinite(scale) and scale > 0;
}

pub fn siPrefixScale(prefix: []const u8) ?f64 {
    return siPrefixScaleAs(f64, prefix);
}

/// Round decimal powers directly to the precision used by the caller.
pub fn siPrefixScaleAs(comptime Float: type, prefix: []const u8) ?Float {
    const scales = [_]struct { []const u8, Float }{
        .{ "$", 1 },
        .{ ".EXA.", 1e18 },
        .{ ".PETA.", 1e15 },
        .{ ".TERA.", 1e12 },
        .{ ".GIGA.", 1e9 },
        .{ ".MEGA.", 1e6 },
        .{ ".KILO.", 1e3 },
        .{ ".HECTO.", 1e2 },
        .{ ".DECA.", 1e1 },
        .{ ".DECI.", 1e-1 },
        .{ ".CENTI.", 1e-2 },
        .{ ".MILLI.", 1e-3 },
        .{ ".MICRO.", 1e-6 },
        .{ ".NANO.", 1e-9 },
        .{ ".PICO.", 1e-12 },
        .{ ".FEMTO.", 1e-15 },
        .{ ".ATTO.", 1e-18 },
    };
    for (scales) |entry| {
        if (std.ascii.eqlIgnoreCase(prefix, entry[0])) return entry[1];
    }
    return null;
}

fn parseFixture(comptime body: []const u8) !IfcFile {
    const document =
        "ISO-10303-21;\n" ++
        "HEADER;\n" ++
        "FILE_DESCRIPTION((''),'2;1');\n" ++
        "FILE_NAME('units','2026',(''),(''),'','','');\n" ++
        "FILE_SCHEMA(('IFC4'));\n" ++
        "ENDSEC;\n" ++
        "DATA;\n" ++ body ++ "\n" ++
        "ENDSEC;\n" ++
        "END-ISO-10303-21;";
    return parser.parseBytes(std.testing.allocator, document, "units.ifc");
}

test "conversion-based and nested conversion units resolve recursively" {
    var file = try parseFixture(
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
            "#2=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(0.3048),#1);\n" ++
            "#3=IFCCONVERSIONBASEDUNIT($,.LENGTHUNIT.,'FOOT',#2);\n" ++
            "#4=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(3),#3);\n" ++
            "#5=IFCCONVERSIONBASEDUNIT($,.LENGTHUNIT.,'YARD',#4);\n" ++
            "#6=IFCUNITASSIGNMENT((#5));\n" ++
            "#7=IFCPROJECT('g',$,$,$,$,$,$,$,#6);",
    );
    defer file.deinit();
    const result = resolveLength(&file);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9144), result.scale_to_metres, 1e-12);
    try std.testing.expectEqual(@as(?[]const u8, null), result.direct_si_prefix);
}

test "plane angles use assigned SI prefixes and nested conversion scales in each schema" {
    const fixture = @import("testing/step_fixture.zig");
    inline for (.{ "IFC2X3", "IFC4", "IFC4X3_ADD2" }) |schema| {
        inline for (.{
            .{ "#8", @as(f64, 0.001) },
            .{ "#5", @as(f64, std.math.pi / 360.0) },
        }) |case| {
            const source = fixture.document(schema, &.{
                "#1=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);",
                "#2=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
                "#3=IFCMEASUREWITHUNIT(IFCRATIOMEASURE(0.017453292519943295),#2);",
                "#4=IFCCONVERSIONBASEDUNIT(#1,.PLANEANGLEUNIT.,'arbitrary label',#3);",
                "#5=IFCCONVERSIONBASEDUNIT(#1,.PLANEANGLEUNIT.,'half that unit',#6);",
                "#6=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.5),#4);",
                "#7=IFCUNITASSIGNMENT((#4));", // Unrelated declaration must not win.
                "#8=IFCSIUNIT(*,.PLANEANGLEUNIT.,.MILLI.,.RADIAN.);",
                "#9=IFCUNITASSIGNMENT((" ++ case[0] ++ "));",
                "#10=IFCPROJECT('project',$,$,$,$,$,$,$,#9);",
            });
            var file = try parser.parseBytes(std.testing.allocator, source, "angles.ifc");
            defer file.deinit();
            const unit = resolvePlaneAngle(&file);
            try std.testing.expect(unit == .scale_to_radians);
            try std.testing.expectApproxEqAbs(case[1], unit.factor().?, 1e-15);
        }
    }
}

test "project with omitted UnitsInContext ignores unused and library assignments (#162)" {
    const units_mm =
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
        "#2=IFCUNITASSIGNMENT((#1));\n";
    const library_m =
        "#21=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n" ++
        "#22=IFCUNITASSIGNMENT((#21));\n" ++
        "#23=IFCPROJECTLIBRARY('lib',$,'Library',$,$,$,$,$,#22);\n";
    const library_mm =
        "#21=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n" ++
        "#22=IFCUNITASSIGNMENT((#21));\n" ++
        "#23=IFCPROJECTLIBRARY('lib',$,'Library',$,$,$,$,$,#22);\n";

    // Project assigns millimetres: library before or after must not override.
    inline for (.{
        units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,#2);",
        units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,#2);\n" ++ library_m,
        library_m ++ units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,#2);",
    }) |body| {
        var file = try parseFixture(body);
        defer file.deinit();
        try std.testing.expectEqual(@as(f64, 0.001), resolveLength(&file).scale_to_metres);
        try std.testing.expectEqual(@as(?f64, 0.001), resolveLengthStrict(&file));
    }

    // Project omits UnitsInContext ($): unused or library units must not win,
    // and resolveLength / resolveLengthStrict must agree on metres.
    inline for (.{
        units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,$);",
        "#3=IFCPROJECT('p',$,$,$,$,$,$,$,$);",
        library_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,$);",
        "#3=IFCPROJECT('p',$,$,$,$,$,$,$,$);\n" ++ library_mm,
        // Truncated project with fewer than 9 attributes also prevents fallback.
        units_mm ++ "#3=IFCPROJECT('p');",
    }) |body| {
        var file = try parseFixture(body);
        defer file.deinit();
        try std.testing.expectEqual(@as(f64, 1.0), resolveLength(&file).scale_to_metres);
        try std.testing.expectEqual(@as(?f64, 1.0), resolveLengthStrict(&file));
    }

    // Project with invalid, dangling, or conflicting UnitsInContext must not
    // silently pick up an unrelated assignment, and strict must still reject it.
    inline for (.{
        units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,#999);",
        units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,'bad');",
        units_mm ++ "#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n#11=IFCUNITASSIGNMENT((#1,#10));\n#3=IFCPROJECT('p',$,$,$,$,$,$,$,#11);",
    }) |body| {
        var file = try parseFixture(body);
        defer file.deinit();
        try std.testing.expectEqual(@as(?f64, null), resolveLengthStrict(&file));
    }
    {
        var file = try parseFixture(units_mm ++ "#3=IFCPROJECT('p',$,$,$,$,$,$,$,#999);");
        defer file.deinit();
        try std.testing.expectEqual(@as(f64, 1.0), resolveLength(&file).scale_to_metres);
    }

    // Project-less fixtures keep the lone-assignment fallback and stay consistent
    // when multiple assignments exist.
    {
        var file = try parseFixture(units_mm);
        defer file.deinit();
        try std.testing.expectEqual(@as(f64, 0.001), resolveLength(&file).scale_to_metres);
        try std.testing.expectEqual(@as(?f64, 0.001), resolveLengthStrict(&file));
    }
    {
        var file = try parseFixture(
            "#10=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);\n" ++
                "#11=IFCUNITASSIGNMENT((#10));\n" ++
                units_mm,
        );
        defer file.deinit();
        try std.testing.expectEqual(@as(f64, 1.0), resolveLength(&file).scale_to_metres);
        try std.testing.expectEqual(@as(?f64, 1.0), resolveLengthStrict(&file));
    }
}
