//! Opt-in STEP correction for mirrored instances written with a negative scale.
//! IFC requires Scale > 0 and states a reflection by the sense of Axis2. Some
//! exporters factor a mirrored block into a right-handed basis and Scale = -1.
//! The sum Scale * (x * Axis1 + y * Axis2 + z * Axis3) does not change when
//! the scale and all three axes are negated together, so the same placement
//! can be written validly. Nothing is inferred from the surrounding model.
const std = @import("std");
const mapping = @import("mapping.zig");
const parser = @import("../parser/parser.zig");
const vec = @import("vec.zig");
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;
const V3 = [3]f64;

/// Rounding allowed in axes that are meant to be orthonormal.
const tolerance = 1e-9;

// Positions of Axis1, Axis2 and Axis3 in the operator.
const slots = [3]usize{ 0, 1, 4 };

const Mirror = struct { scale: f64, ids: [3]u64, axes: [3]V3 };

/// Only a complete, right-handed orthonormal basis makes the written sum and
/// IFC's own projection of the axes agree. Leave any other operator alone.
fn read(file: *const IfcFile, operator: EntityInstance) ?Mirror {
    if (operator.args.len != 5) return null;
    const scale = (operator.valueAt(3) orelse return null).asReal() orelse return null;
    if (!std.math.isFinite(scale) or scale >= 0) return null;
    const origin = file.cartesianPointAt(operator.refIdAt(2) orelse return null) orelse return null;
    if (origin.n != 3) return null;
    for (origin.c) |v| if (!std.math.isFinite(v)) return null;

    var result: Mirror = .{ .scale = scale, .ids = undefined, .axes = undefined };
    for (slots, &result.ids, &result.axes) |slot, *id, *axis| {
        id.* = operator.refIdAt(slot) orelse return null;
        // Validates the type, the dimension and every ratio.
        _ = mapping.strictPlacementDirection(file, operator, slot, 3, .{ 0, 0, 0 }) orelse return null;
        for (file.byId(id.*).?.listAt(0).?, axis) |ratio, *v| v.* = ratio.value.asReal().?;
        if (@abs(vec.length(axis.*) - 1) > tolerance) return null;
    }
    const x, const y, const z = result.axes;
    for (vec.cross(x, y), z) |a, b| if (@abs(a - b) > tolerance) return null;
    return if (@abs(vec.dot(x, y)) <= tolerance) result else null;
}

/// Patch every such operator and return their number. An axis that only the
/// operator uses is negated in place. A shared one gets a new record, with an
/// ID above `last`, the highest ID in use.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), last: *u64, incoming: []const u32) !usize {
    var count: usize = 0;
    var operators = file.byType("IFCCARTESIANTRANSFORMATIONOPERATOR3D");
    while (operators.next()) |operator| {
        // byType may include the nonuniform subtype, which has more scales.
        if (!operator.isType("IFCCARTESIANTRANSFORMATIONOPERATOR3D")) continue;
        var mirror = read(file, operator) orelse continue;
        var record = std.Io.Writer.Allocating.init(allocator);
        const w = &record.writer;
        for (&mirror.ids, mirror.axes) |*id, axis| {
            if (incoming[file.rowById(id.*).?] == 1) {
                var direction = std.Io.Writer.Allocating.init(allocator);
                try writeDirection(&direction.writer, id.*, axis);
                try patches.append(allocator, .{ .id = id.*, .replacement = direction.written() });
            } else {
                last.* = std.math.add(u64, last.*, 1) catch return error.ValueOutOfRange;
                id.* = last.*;
                try writeDirection(w, id.*, axis);
                try w.writeByte('\n');
            }
        }
        try w.print("#{d}=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#{d},#{d},#{d},", .{ operator.id, mirror.ids[0], mirror.ids[1], operator.refIdAt(2).? });
        try writeReal(w, -mirror.scale);
        try w.print(",#{d});", .{mirror.ids[2]});
        try patches.append(allocator, .{ .id = operator.id, .replacement = record.written() });
        count += 1;
    }
    return count;
}

fn writeDirection(w: *std.Io.Writer, id: u64, axis: V3) !void {
    try w.print("#{d}=IFCDIRECTION((", .{id});
    for (axis, 0..) |v, i| {
        if (i != 0) try w.writeByte(',');
        // Subtracting from zero never writes a negative zero.
        try writeReal(w, 0 - v);
    }
    try w.writeAll("));");
}

/// Shortest digits that read back as the same number.
fn writeReal(w: *std.Io.Writer, value: f64) !void {
    var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    const text = try std.fmt.float.render(&buffer, value, .{ .mode = .decimal });
    try w.writeAll(text);
    // A STEP real needs a decimal point.
    if (std.mem.indexOfScalar(u8, text, '.') == null) try w.writeByte('.');
}

const Fixture = struct {
    operator: []const u8 = "IFCCARTESIANTRANSFORMATIONOPERATOR3D(#4,#5,#3,-1.,#6)",
    x: []const u8 = "-0.6,0.8,0.",
    y: []const u8 = "0.8,0.6,0.",
    z: []const u8 = "0.,0.,-1.",
    extra: []const u8 = "",
};

/// A mirrored, upright instance, as in ISSUE_034_HouseZ.ifc.
fn mapped(comptime f: Fixture) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC2X3", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCARTESIANPOINT((10.,20.,1000.));",
        "#4=IFCDIRECTION((" ++ f.x ++ "));",
        "#5=IFCDIRECTION((" ++ f.y ++ "));",
        "#6=IFCDIRECTION((" ++ f.z ++ "));",
        "#7=" ++ f.operator ++ ";",
        "#8=IFCREPRESENTATIONMAP(#2,#10);",
        "#9=IFCMAPPEDITEM(#8,#7);",
        "#10=IFCSHAPEREPRESENTATION($,'Body','Brep',());",
        f.extra,
    });
}

fn repaired(source: []const u8, mirrors: usize) ![]u8 {
    var file = try parser.parseBytes(std.testing.allocator, source, "mirror");
    defer file.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const result = try @import("repair_faces.zig").rewrite(&file, &out.writer, true);
    try std.testing.expectEqual(mirrors, result.mirrors);
    return out.toOwnedSlice();
}

/// Repair, check that the strict reader now gives the matrix the source
/// states, and that a second pass writes the same bytes.
fn expectMirror(source: []const u8, scale: f64) !void {
    const first = try repaired(source, 1);
    defer std.testing.allocator.free(first);
    const second = try repaired(first, 0);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(first, second);

    var before = try parser.parseBytes(std.testing.allocator, source, "before");
    defer before.deinit();
    var after = try parser.parseBytes(std.testing.allocator, first, "after");
    defer after.deinit();
    try std.testing.expect(mapping.strictMappedItemTransform(&before, before.byId(9).?) == null);
    const m = (mapping.strictMappedItemTransform(&after, after.byId(9).?) orelse return error.TestUnexpectedResult).m;
    const axes = [3]V3{ .{ -0.6, 0.8, 0 }, .{ 0.8, 0.6, 0 }, .{ 0, 0, -1 } };
    for (axes, 0..) |axis, column| for (axis, 0..) |v, row| {
        try std.testing.expectApproxEqAbs(scale * v, m[row * 4 + column], 1e-12);
    };
    for ([3]f64{ 10, 20, 1000 }, 0..) |v, row| try std.testing.expectEqual(v, m[row * 4 + 3]);
}

fn expectUntouched(source: []const u8) !void {
    const out = try repaired(source, 0);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(source, out);
}

test "repair-mirror states a negative scale as a reflected basis" {
    try expectMirror(comptime mapped(.{}), -1);
    try expectMirror(comptime mapped(.{ .operator = "IFCCARTESIANTRANSFORMATIONOPERATOR3D(#4,#5,#3,-2.5,#6)" }), -2.5);
}

test "repair-mirror keeps an axis that anything else uses" {
    const source = comptime mapped(.{ .extra = "#20=IFCAXIS2PLACEMENT3D(#1,#6,#4);" });
    try expectMirror(source, -1);
    const out = try repaired(source, 1);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "#6=IFCDIRECTION((0.,0.,-1.));") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#4=IFCDIRECTION((-0.6,0.8,0.));") != null);
    // #5 belongs to the operator alone.
    try std.testing.expect(std.mem.indexOf(u8, out, "#5=IFCDIRECTION((-0.8,-0.6,0.));") != null);
}

test "repair-mirror leaves operators whose meaning is not certain" {
    const Op = "IFCCARTESIANTRANSFORMATIONOPERATOR3D";
    // Already valid, zero, or without a complete basis.
    try expectUntouched(comptime mapped(.{ .operator = Op ++ "(#4,#5,#3,1.,#6)" }));
    try expectUntouched(comptime mapped(.{ .operator = Op ++ "(#4,#5,#3,0.,#6)" }));
    try expectUntouched(comptime mapped(.{ .operator = Op ++ "($,$,#3,-1.,$)" }));
    try expectUntouched(comptime mapped(.{ .operator = Op ++ "(#4,$,#3,-1.,#6)" }));
    // Left-handed already: the sign and the basis state two reflections.
    try expectUntouched(comptime mapped(.{ .z = "0.,0.,1." }));
    // Not unit length, not perpendicular, zero.
    try expectUntouched(comptime mapped(.{ .x = "-1.2,1.6,0." }));
    try expectUntouched(comptime mapped(.{ .x = "-1.,0.,0." }));
    try expectUntouched(comptime mapped(.{ .x = "0.,0.,0." }));
    // The signs of separate scales are a different statement.
    try expectUntouched(comptime mapped(.{ .operator = Op ++ "NONUNIFORM(#4,#5,#3,-1.,#6,-1.,-1.)" }));
}

test "repair-mirror leaves room labels drawn with curves and text" {
    // The other HouseZ finding. There is no surface to recover.
    try expectUntouched(comptime mapped(.{
        .operator = "IFCCARTESIANTRANSFORMATIONOPERATOR3D(#4,#5,#3,1.,#6)",
        .extra = "#30=IFCPOLYLINE((#1,#3));\n#31=IFCGEOMETRICSET((#30));\n" ++
            "#32=IFCSHAPEREPRESENTATION($,'Body','GeometricSet',(#31));\n#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));\n" ++
            "#34=IFCPROXY('p',$,'Bedroom',$,$,$,#33,.PRODUCT.,$);",
    }));
}
