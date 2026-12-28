//! Convert an explicitly bounded IfcPolynomialCurve to one clamped Bezier
//! span so swept disks share spline subdivision, offsets and work limits.
const std = @import("std");
const mapping = @import("mapping.zig");
const nurbs = @import("nurbs.zig");
const diag = @import("diagnostics.zig");
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const File = @import("../parser/ifc_file.zig").IfcFile;
const Wide = [3]f128;

fn invalid(issues: ?*diag.Issues, id: u64, detail: diag.Detail) mapping.Error {
    diag.noteDetail(issues, .invalid_geometry, detail, id);
    return error.MalformedGeometry;
}

pub fn read(file: *const File, alloc: std.mem.Allocator, solid: Entity, rail: Entity, tolerance: f64, issues: ?*diag.Issues) mapping.Error!nurbs.Curve {
    const lo = solid.args[3].value.asReal() orelse return invalid(issues, solid.id, .invalid_attribute);
    const hi = solid.args[4].value.asReal() orelse return invalid(issues, solid.id, .invalid_attribute);
    if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo >= hi) return invalid(issues, solid.id, .invalid_attribute);
    if (rail.args.len != 4) return invalid(issues, rail.id, .invalid_attribute);
    const id = rail.refIdAt(0) orelse return invalid(issues, rail.id, .missing_reference);
    const position = file.byId(id) orelse return invalid(issues, rail.id, .missing_reference);
    if (!position.isType("IFCAXIS2PLACEMENT3D") or position.args.len != 3) return invalid(issues, id, .invalid_placement);
    const frame = mapping.strictAxisPlacementTransform(file, id) orelse return invalid(issues, id, .invalid_placement);

    var coefficients: [nurbs.max_degree + 1]Wide = @splat(.{ 0, 0, 0 });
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

    // Bound roundoff even when a large parameter shift cancels almost all
    // significant digits. Absolute Horner at max |t| dominates every blend.
    // Allow eight epsilons per stage for weights, products and sums.
    const magnitude: f128 = @max(@abs(lo), @abs(hi));
    var majorant = coefficients[degree];
    for (&majorant) |*v| v.* = @abs(v.*);
    for (1..degree + 1) |d| {
        for (&majorant, coefficients[degree - d]) |*v, c| v.* = magnitude * v.* + @abs(c);
    }
    for (majorant) |v| {
        const bound = v * @as(f128, @floatFromInt(8 * degree)) * std.math.floatEps(f128);
        if (!std.math.isFinite(bound) or bound > tolerance) return invalid(issues, rail.id, .precision_loss);
    }

    // Horner in Bernstein form. Multiplication by t = (1-u)lo + u hi
    // blends adjacent controls. At either endpoint this is ordinary Horner.
    var controls: [nurbs.max_degree + 1]Wide = undefined;
    controls[0] = coefficients[degree];
    for (1..degree + 1) |d| {
        var j = d;
        while (true) {
            const w = @as(f128, @floatFromInt(j)) / @as(f128, @floatFromInt(d));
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
        // Apply the placement before narrowing, including its translation.
        for (0..3) |axis| {
            const row = frame.m[4 * axis ..][0..4];
            var value: f128 = row[3];
            for (controls[i], row[0..3]) |c, factor| value += c * factor;
            h[axis] = @floatCast(value);
            if (!std.math.isFinite(h[axis]) or @abs(value - h[axis]) > tolerance) return invalid(issues, rail.id, .precision_loss);
        }
        h[3] = 1;
    }
    const knots = try alloc.alloc(f64, 2 * net.len);
    @memset(knots[0..net.len], 0);
    @memset(knots[net.len..], 1);
    return .{ .basis = try nurbs.Basis.init(degree, knots), .net = net };
}

/// A degree-n Bezier's second derivative is a convex combination of
/// n(n-1) times the second differences of its controls on [0,1].
pub fn secondDerivativeBound(curve: nurbs.Curve) f64 {
    const n = curve.basis.degree;
    var largest: f64 = 0;
    for (1..n) |i| {
        var difference: [3]f64 = undefined;
        for (0..3) |axis| {
            const center = curve.net[i][axis];
            difference[axis] = (curve.net[i + 1][axis] - center) - (center - curve.net[i - 1][axis]);
        }
        largest = @max(largest, @import("vec.zig").length(difference));
    }
    return largest * @as(f64, @floatFromInt(n * (n - 1)));
}
