//! Convert an explicitly bounded IfcPolynomialCurve to one clamped Bezier
//! span so swept disks share spline subdivision, offsets and work limits.
const std = @import("std");
const mapping = @import("mapping.zig");
const nurbs = @import("nurbs.zig");
const diag = @import("diagnostics.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const File = @import("../parser/ifc_file.zig").IfcFile;
const V = [3]f64;

fn invalid(issues: ?*diag.Issues, id: u64, detail: diag.Detail) mapping.Error {
    diag.noteDetail(issues, .invalid_geometry, detail, id);
    return error.MalformedGeometry;
}

pub fn read(file: *const File, alloc: std.mem.Allocator, solid: Entity, rail: Entity, issues: ?*diag.Issues) mapping.Error!nurbs.Curve {
    const lo = solid.args[3].value.asReal() orelse return invalid(issues, solid.id, .invalid_attribute);
    const hi = solid.args[4].value.asReal() orelse return invalid(issues, solid.id, .invalid_attribute);
    if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo >= hi) return invalid(issues, solid.id, .invalid_attribute);
    if (rail.args.len != 4) return invalid(issues, rail.id, .invalid_attribute);
    const id = rail.refIdAt(0) orelse return invalid(issues, rail.id, .missing_reference);
    const position = file.byId(id) orelse return invalid(issues, rail.id, .missing_reference);
    if (!position.isType("IFCAXIS2PLACEMENT3D") or position.args.len != 3) return invalid(issues, id, .invalid_placement);
    const frame = mapping.strictAxisPlacementTransform(file, id) orelse return invalid(issues, id, .invalid_placement);

    var coefficients: [nurbs.max_degree + 1]V = @splat(.{ 0, 0, 0 });
    var degree: usize = 0;
    var axes: usize = 0;
    for (0..3) |axis| {
        if (rail.args[axis + 1].value == .omitted) continue;
        const list = rail.listAt(axis + 1) orelse return invalid(issues, rail.id, .invalid_attribute);
        // Accept singleton constants as authored in the #246 wire.
        if (list.len == 0) return invalid(issues, rail.id, .invalid_attribute);
        axes += 1;
        for (list, 0..) |arg, i| {
            const c = arg.value.asReal() orelse return invalid(issues, rail.id, .invalid_attribute);
            if (!std.math.isFinite(c)) return invalid(issues, rail.id, .invalid_attribute);
            if (c == 0) continue;
            if (i > nurbs.max_degree) {
                diag.noteDetail(issues, .unsupported_item, .unsupported_curve, rail.id);
                return error.UnsupportedEntity;
            }
            degree = @max(degree, i);
            coefficients[i][axis] = c;
        }
    }
    if (axes < 2) return invalid(issues, rail.id, .invalid_attribute);
    if (degree == 0) return invalid(issues, rail.id, .invalid_direction);

    // Horner in Bernstein form. Multiplication by t = (1-u)lo + u hi
    // blends adjacent controls. At either endpoint this is ordinary Horner.
    var controls: [nurbs.max_degree + 1]V = undefined;
    controls[0] = coefficients[degree];
    for (1..degree + 1) |d| {
        var j = d;
        while (true) {
            const w = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(d));
            for (0..3) |axis| {
                const left = if (j == d) 0 else (1 - w) * lo * controls[j][axis];
                const right = if (j == 0) 0 else w * hi * controls[j - 1][axis];
                controls[j][axis] = left + right + coefficients[degree - d][axis];
            }
            if (j == 0) break;
            j -= 1;
        }
    }
    const net = try alloc.alloc([4]f64, degree + 1);
    for (net, 0..) |*h, i| {
        const p = frame.transformPoint(controls[i]);
        for (p) |v| if (!std.math.isFinite(v)) return invalid(issues, rail.id, .invalid_point);
        h.* = .{ p[0], p[1], p[2], 1 };
    }
    const knots = try alloc.alloc(f64, 2 * net.len);
    @memset(knots[0..net.len], 0);
    @memset(knots[net.len..], 1);
    return .{ .basis = try nurbs.Basis.init(degree, knots), .net = net };
}
