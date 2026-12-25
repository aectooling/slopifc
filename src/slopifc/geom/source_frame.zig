//! Bounded original-source arithmetic. Renderer arithmetic remains exclusively
//! in render_rounding. Unknown placement provenance declines the exception.
const std = @import("std");
const mapping = @import("mapping.zig");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;
const rounding = @import("render_rounding.zig");
const lazy = @import("../parser/lazy_value.zig");
pub const I = rounding.Interval;
pub fn exact(x: f64) I {
    return .{ .low = x, .high = x };
}
pub fn add(a: I, b: I) I {
    return rounding.subtract(a, .{ .low = -b.high, .high = -b.low });
}
pub fn finite(a: I) bool {
    return std.math.isFinite(a.low) and std.math.isFinite(a.high) and a.low <= a.high;
}

/// parseFloat's nearest f64 result is enclosed by its adjacent representable
/// values, including underflow to zero. Integer-to-f64 conversion is covered
/// by the same enclosure. This does not assume that a decimal was exact.
pub fn parsed(x: f64) ?I {
    const value = I{ .low = std.math.nextAfter(f64, x, -std.math.inf(f64)), .high = std.math.nextAfter(f64, x, std.math.inf(f64)) };
    return if (finite(value)) value else null;
}

/// Existing source-backed STEP reader, including packed eager point records.
pub fn rawAttribute(file: *const IfcFile, entity: Entity, index: u16) ?lazy.Value {
    if (file.cursorById(entity.id)) |cursor| return cursor.attribute(index);
    const tuple = lazy.scan(entity.source) orelse return null;
    if (tuple.kind != .list) return null;
    return tuple.child(index);
}

/// Different spellings conservatively decline; parsed equality is not enough.
pub fn sameScalar(first: lazy.Value, second: lazy.Value) bool {
    if ((first.kind != .real and first.kind != .integer) or (second.kind != .real and second.kind != .integer)) return false;
    return std.mem.eql(u8, first.text, second.text);
}

pub const Frame = struct {
    nominal: mapping.Mat4,
    values: [3][4]I,

    pub fn identity() Frame {
        var result = Frame{ .nominal = mapping.Mat4.identity(), .values = undefined };
        for (0..3) |r| for (0..4) |c| {
            result.values[r][c] = exact(if (r == c) 1 else 0);
        };
        return result;
    }
    pub fn point(self: Frame, p: [3]f64) ?[3]I {
        var bounds: [3]I = undefined;
        for (p, 0..) |coordinate, axis| bounds[axis] = parsed(coordinate) orelse return null;
        return self.pointBox(bounds);
    }
    pub fn pointBox(self: Frame, p: [3]I) ?[3]I {
        for (p) |coordinate| if (!finite(coordinate)) return null;
        var result: [3]I = undefined;
        for (0..3) |r| {
            for (self.values[r]) |coefficient| if (!finite(coefficient)) return null;
            result[r] = self.values[r][3];
            for (0..3) |c| result[r] = add(result[r], rounding.multiply(self.values[r][c], p[c]));
            if (!finite(result[r])) return null;
        }
        return result;
    }
    // Only singleton coefficients prove exact signed axes; nominal values
    // alone never remove authored uncertainty.
    fn exactAxes(self: Frame) bool {
        for (self.nominal.m[12..16], 0..) |x, i| if (x != @as(f64, if (i == 3) 1 else 0)) return false;
        var used: [3]bool = @splat(false);
        for (0..3) |r| {
            var found = false;
            for (0..3) |c| {
                const x = self.nominal.m[4 * r + c];
                const b = self.values[r][c];
                if (!finite(b) or b.low != x or b.high != x) return false;
                if (x == 0) continue;
                if ((x != 1 and x != -1) or found or used[c]) return false;
                found = true;
                used[c] = true;
            }
            if (!found) return false;
        }
        return true;
    }
    pub fn vector(self: Frame, p: [3]I) ?[3]I {
        for (p) |coordinate| if (!finite(coordinate)) return null;
        if (self.exactAxes()) {
            var result: [3]I = undefined;
            for (0..3) |r| for (0..3) |c| {
                const x = self.nominal.m[4 * r + c];
                if (x != 0) result[r] = if (x > 0) p[c] else .{ .low = -p[c].high, .high = -p[c].low };
            };
            return result;
        }
        var linear = self;
        for (0..3) |axis| linear.values[axis][3] = exact(0);
        return linear.pointBox(p);
    }
    pub fn compose(a: Frame, b: Frame) ?Frame {
        for (a.values) |row| for (row) |operand| if (!finite(operand)) return null;
        for (b.values) |row| for (row) |operand| if (!finite(operand)) return null;
        var result = Frame{ .nominal = mapping.Mat4.mul(a.nominal, b.nominal), .values = undefined };
        const exact_linear = a.exactAxes() and b.exactAxes();
        for (0..3) |r| for (0..4) |c| {
            if (c < 3 and exact_linear) {
                result.values[r][c] = exact(result.nominal.m[4 * r + c]);
                if (!finite(result.values[r][c])) return null;
                continue;
            }
            var value = if (c == 3) a.values[r][3] else exact(0);
            for (0..3) |k| value = add(value, rounding.multiply(a.values[r][k], b.values[k][c]));
            if (!finite(value)) return null;
            result.values[r][c] = value;
        };
        return result;
    }
};

/// Exact syntactic check for 0, 1, or -1 in any valid STEP integer/real
/// spelling (such as `0.0`, `0.000`, `0.E0`, `1.0`, `-1.00`), without relying
/// on parsed f64 equality. This avoids inferring zero from a rounded or
/// underflowed nonzero authored direction.
pub fn canonicalLiteral(value: lazy.Value, expected: f64) bool {
    if (value.kind != .real and value.kind != .integer) return false;
    if (expected != 0 and expected != 1 and expected != -1) return false;
    const text = value.text;
    if (text.len == 0) return false;
    var i: usize = 0;
    var negative = false;
    if (text[i] == '+' or text[i] == '-') {
        negative = text[i] == '-';
        i += 1;
    }
    if (expected == 1 and negative) return false;
    if (expected == -1 and !negative) return false;

    var digits: usize = 0;
    var dot: ?usize = null;
    var one_pos: ?usize = null;
    while (i < text.len and text[i] != 'e' and text[i] != 'E') : (i += 1) {
        const c = text[i];
        if (c == '.') {
            if (dot != null) return false;
            dot = digits;
        } else if (c >= '0' and c <= '9') {
            if (c != '0') {
                if (expected == 0 or c != '1' or one_pos != null) return false;
                one_pos = digits;
            }
            digits += 1;
        } else return false;
    }
    if (digits == 0) return false;
    if (expected != 0 and one_pos == null) return false;

    var exp: i64 = 0;
    if (i < text.len) {
        i += 1;
        var exp_neg = false;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) {
            exp_neg = text[i] == '-';
            i += 1;
        }
        if (i >= text.len) return false;
        const exp_start = i;
        while (i < text.len) : (i += 1) {
            if (text[i] < '0' or text[i] > '9') return false;
        }
        if (expected != 0) {
            const mag = std.fmt.parseInt(i64, text[exp_start..], 10) catch return false;
            exp = if (exp_neg) -mag else mag;
        }
    }
    if (expected == 0) return true;
    const int_digits: i64 = @intCast(dot orelse digits);
    const place: i64 = int_digits - 1 - @as(i64, @intCast(one_pos.?));
    return (std.math.add(i64, place, exp) catch return false) == 0;
}

/// Supplied exact unit axes have exact normalization and cross products. Other
/// real spellings and general rotations decline; no approximate basis margin.
fn axisDirection(file: *const IfcFile, owner: Entity, index: usize, expected: [3]f64) bool {
    const arg = owner.valueAt(index) orelse return false;
    if (arg == .omitted) return true;
    const direction = file.byId(arg.asRef() orelse return false) orelse return false;
    if (!direction.isType("IFCDIRECTION")) return false;
    const ratios = rawAttribute(file, direction, 0) orelse return false;
    if (ratios.kind != .list or ratios.childCount() != 3) return false;
    for (expected, 0..) |component, axis| {
        if (!canonicalLiteral(ratios.child(@intCast(axis)) orelse return false, component)) return false;
    }
    return true;
}

pub fn placement(file: *const IfcFile, entity: Entity) ?Frame {
    if (!entity.isType("IFCAXIS2PLACEMENT3D")) return null;
    const matrix = mapping.strictAxisPlacementTransform(file, entity.id) orelse return null;
    var used: [3]bool = @splat(false);
    for (0..3) |r| {
        var axis: ?usize = null;
        for (0..3) |c| {
            const x = matrix.m[4 * r + c];
            if (x == 0) continue;
            if ((x != 1 and x != -1) or axis != null or used[c]) return null;
            axis = c;
            used[c] = true;
        }
        if (axis == null) return null;
    }
    if (!axisDirection(file, entity, 1, .{ matrix.m[2], matrix.m[6], matrix.m[10] }) or
        !axisDirection(file, entity, 2, .{ matrix.m[0], matrix.m[4], matrix.m[8] })) return null;
    const origin = file.refAt(entity, 0) orelse return null;
    if (!origin.isType("IFCCARTESIANPOINT")) return null;
    const coordinates = file.cartesianPointAt(origin.id) orelse return null;
    if (coordinates.n != 3) return null;
    var result = Frame.identity();
    result.nominal = matrix;
    for (0..3) |r| {
        for (0..3) |c| {
            result.values[r][c] = exact(matrix.m[4 * r + c]);
        }
        const value = coordinates.c[r];
        if (value != matrix.m[4 * r + 3]) return null;
        result.values[r][3] = parsed(value) orelse return null;
    }
    return result;
}

pub fn product(file: *const IfcFile, owner: Entity) ?Frame {
    var result = Frame.identity();
    var value = owner.valueAt(5) orelse return null;
    var visited: [32]u64 = undefined;
    var count: usize = 0;
    while (value != .omitted) {
        const id = value.asRef() orelse return null;
        if (count == visited.len) return null;
        for (visited[0..count]) |old| if (old == id) return null;
        visited[count] = id;
        count += 1;
        const local = file.byId(id) orelse return null;
        if (!local.isType("IFCLOCALPLACEMENT")) return null;
        const relative = file.refAt(local, 1) orelse return null;
        result = Frame.compose(placement(file, relative) orelse return null, result) orelse return null;
        value = local.valueAt(0) orelse return null;
    }
    var issues: @import("diagnostics.zig").Issues = .{};
    const actual = mapping.productPlacementReported(file, owner, &issues);
    if (issues.incomplete() or !std.mem.eql(f64, &actual.m, &result.nominal.m)) return null;
    return result;
}

pub const Sweep = struct { nominal: [3]f64, possible: [3]I };
pub fn sweep(file: *const IfcFile, solid: Entity) ?Sweep {
    if (!solid.isType("IFCEXTRUDEDAREASOLID")) return null;
    const direction = file.refAt(solid, 2) orelse return null;
    if (!direction.isType("IFCDIRECTION")) return null;
    const ratios = direction.listAt(0) orelse return null;
    if (ratios.len != 3) return null;
    var raw: [3]f64 = undefined;
    var active: ?usize = null;
    for (ratios, 0..) |arg, axis| {
        raw[axis] = arg.value.asReal() orelse return null;
        if (raw[axis] == 0) continue;
        if ((raw[axis] != 1 and raw[axis] != -1) or active != null) return null;
        active = axis;
    }
    if (active == null) return null;
    const tokens = rawAttribute(file, direction, 0) orelse return null;
    if (tokens.kind != .list or tokens.childCount() != 3) return null;
    for (raw, 0..) |value, axis| if (!canonicalLiteral(tokens.child(@intCast(axis)) orelse return null, value)) return null;
    const depth = (solid.valueAt(3) orelse return null).asReal() orelse return null;
    if (!std.math.isFinite(depth) or depth <= 0) return null;
    const bound = parsed(depth) orelse return null;
    var result: Sweep = undefined;
    for (0..3) |axis| {
        result.nominal[axis] = raw[axis] * depth;
        result.possible[axis] = if (raw[axis] == 0) exact(0) else if (raw[axis] == 1) bound else .{ .low = -bound.high, .high = -bound.low };
        if (!finite(result.possible[axis])) return null;
    }
    return result;
}

const records = @import("../parser/record_store.zig");
const tokenizer = @import("../parser/step_tokenizer.zig");
const units = @import("../units.zig");
const Value = lazy.Value;
// Projected record slices may include trivia/section tail after their entity.
// Establish the first real semicolon boundary before asking lazy.scan for a
// complete tuple. Neither decoded absence nor raw iterator exhaustion proves it.
fn pointArguments(file: *const IfcFile, point: Entity) ?Value {
    if (file.cursorById(point.id)) |cursor| {
        const record = cursor.record();
        const start = records.argumentListStart(record) orelse return null;
        var scanner = tokenizer.StructuralScanner.init(record, start);
        while (scanner.next() catch return null) |item| {
            if (item.byte != ';') continue;
            const tuple = lazy.scan(record[start - 1 .. item.offset]) orelse return null;
            return if (tuple.kind == .list) tuple else null;
        }
        return null;
    }
    // Eager packed source retains its complete argument tuple; the normal
    // eager loader already consumed the required following entity semicolon.
    const tuple = lazy.scan(point.source) orelse return null;
    return if (tuple.kind == .list) tuple else null;
}

pub fn zeroOrigin(file: *const IfcFile, owner: Entity, attribute: usize) bool {
    const point = file.refAt(owner, attribute) orelse return false;
    if (!point.isType("IFCCARTESIANPOINT")) return false;
    const tuple = pointArguments(file, point) orelse return false;
    if (tuple.childCount() != 1) return false;
    const coordinates = tuple.child(0) orelse return false;
    if (coordinates.kind != .list or coordinates.childCount() != 3) return false;
    for (0..3) |axis| if (!canonicalLiteral(coordinates.child(@intCast(axis)) orelse return false, 0)) return false;
    return true;
}

/// The strict resolver has already bounded the chain and checked its dimensions,
/// offsets and SI base. Enclose each authored factor, not just the rounded product.
fn scaleBounds(file: *const IfcFile, unit: Entity) ?I {
    if (unit.isType("IFCSIUNIT")) {
        const scale = (units.resolveNamedLengthStrict(file, unit.id) orelse return null).scale_to_metres;
        return if (scale == 1) exact(1) else parsed(scale);
    }
    const factor = units.conversionFactor(file, unit) orelse return null;
    return rounding.multiply(parsed(factor.ratio) orelse return null, scaleBounds(file, factor.base) orelse return null);
}

/// Require a single project with an explicit, unambiguous length assignment.
/// Both resolvers read an absent assignment as metres. An authenticated source
/// may not rest on that default, so the project has to state its unit.
pub fn explicitLengthScale(file: *const IfcFile, actual_scale: f64) ?I {
    if (!std.math.isFinite(actual_scale) or actual_scale <= 0 or
        (units.resolveLengthStrict(file) orelse return null) != actual_scale or
        units.resolveLength(file).scale_to_metres != actual_scale) return null;
    var projects = file.byType("IFCPROJECT");
    const project = projects.next() orelse return null;
    if (projects.next() != null) return null;
    const assignment = file.refAt(project, 8) orelse return null;
    if (!assignment.isType("IFCUNITASSIGNMENT")) return null;
    const assigned = assignment.listAt(0) orelse return null;
    for (assigned) |arg| {
        const unit = file.byId(arg.value.asRef() orelse return null) orelse return null;
        if (unit.isType("IFCMONETARYUNIT")) continue;
        const kind = unit.enumAt(1) orelse return null;
        if (!std.ascii.eqlIgnoreCase(kind, ".LENGTHUNIT.")) continue;
        const bounds = scaleBounds(file, unit) orelse return null;
        if (!finite(bounds) or bounds.low <= 0 or actual_scale < bounds.low or actual_scale > bounds.high) return null;
        return bounds;
    }
    return null;
}

test "explicit length scale encloses chained factors and rejects ambiguous or malformed units" {
    const parser = @import("../parser/parser.zig");
    const document = @import("../testing/step_fixture.zig").document;
    const a = std.testing.allocator;
    const source = comptime document("IFC4", &.{
        "#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
        "#2=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);",
        "#3=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(100.),#1);",
        "#4=IFCCONVERSIONBASEDUNIT(#2,.LENGTHUNIT.,'dm',#3);",
        "#5=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(10.),#4);",
        "#6=IFCCONVERSIONBASEDUNIT(#2,.LENGTHUNIT.,'m',#5);",
        "#7=IFCUNITASSIGNMENT((#6));",
        "#8=IFCPROJECT('project',$,$,$,$,$,$,$,#7);",
    });
    var file = try parser.parseBytes(a, source, "chained-units.ifc");
    defer file.deinit();
    const bounds = explicitLengthScale(&file, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expect(bounds.low < 1 and bounds.high > 1);
    try std.testing.expect(explicitLengthScale(&file, 0.1) == null);
    for ([_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "((#6))", .to = "((#6,#1))" },
        .{ .from = "(1,0,0,0,0,0,0)", .to = "(2,0,0,0,0,0,0)" },
        .{ .from = "(100.),#1", .to = "(100.),#6" },
        .{ .from = "IFCCONVERSIONBASEDUNIT(#2,.LENGTHUNIT.,'m',#5)", .to = "IFCCONVERSIONBASEDUNITWITHOFFSET(#2,.LENGTHUNIT.,'m',#5,1.)" },
    }) |change| {
        const invalid = try std.mem.replaceOwned(u8, a, source, change.from, change.to);
        defer a.free(invalid);
        var malformed = try parser.parseBytes(a, invalid, "invalid-units.ifc");
        defer malformed.deinit();
        try std.testing.expect(explicitLengthScale(&malformed, 1) == null);
    }
}

// The producer does not compose a context WCS. Do not silently claim a proof
// for a nonidentity or parse-equal-but-unknown authored context frame.
pub fn canonicalContext(file: *const IfcFile, rep_id: u64) bool {
    const rep = file.byId(rep_id) orelse return false;
    var context = file.refAt(rep, 0) orelse return false;
    if (context.isType("IFCGEOMETRICREPRESENTATIONSUBCONTEXT")) {
        context = file.refAt(context, 6) orelse return false;
    }
    if (!context.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) return false;
    const wcs = file.refAt(context, 4) orelse return false;
    const certified = placement(file, wcs) orelse return false;
    if (!certified.nominal.isIdentity()) return false;
    return zeroOrigin(file, wcs, 0);
}

/// Cold source proof only. Reuse the STEP scalar grammar and keep its f64
/// value unchanged. A wide parse selects a half-box only when even its two
/// adjacent f128 values lie strictly on one side of the exact f64 nominal.
/// Equality/uncertainty keeps the original symmetric enclosure.
pub fn parsedLiteral(raw: []const u8, nominal: f64) ?I {
    @setFloatMode(.strict);
    if (raw.len == 0 or raw.len > 128 or !std.math.isFinite(nominal)) return null;
    const value = lazy.scan(raw) orelse return null;
    for (value.text) |c| if (!std.ascii.isDigit(c) and c != '+' and c != '-' and c != '.' and c != 'e' and c != 'E') return null;
    const actual: f64 = switch (value.kind) {
        .integer => @floatFromInt(value.integer),
        .real => value.real,
        else => return null,
    };
    if (@as(u64, @bitCast(actual)) != @as(u64, @bitCast(nominal))) return null;
    const fallback = parsed(nominal) orelse return null;
    const center: f128 = nominal;
    const wide: f128 = switch (value.kind) {
        .integer => @floatFromInt(value.integer),
        .real => std.fmt.parseFloat(f128, value.text) catch return fallback,
        else => unreachable,
    };
    if (!std.math.isFinite(wide)) return fallback;
    // Every i64 is exact in f128. Decimal reals retain wide-parse uncertainty.
    const low = if (value.kind == .integer) wide else std.math.nextAfter(f128, wide, -std.math.inf(f128));
    const high = if (value.kind == .integer) wide else std.math.nextAfter(f128, wide, std.math.inf(f128));
    if (high < center) return .{ .low = fallback.low, .high = nominal };
    if (low > center) return .{ .low = nominal, .high = fallback.high };
    if (value.kind == .integer and wide == center) return exact(nominal);
    return fallback;
}

test "canonicalLiteral accepts exact decimal and scientific spellings of 0, 1, -1 (#272)" {
    for ([_][]const u8{ "0", "0.", "+0", "+0.", "-0", "-0.", "0.0", "0.000", "+0.00", "-0.0", "0.E0", "0.0E-5", "0.0E+99" }) |raw| {
        const value = lazy.scan(raw) orelse return error.TestUnexpectedResult;
        try std.testing.expect(canonicalLiteral(value, 0));
        try std.testing.expect(!canonicalLiteral(value, 1));
        try std.testing.expect(!canonicalLiteral(value, -1));
    }
    for ([_][]const u8{ "1", "1.", "+1", "+1.", "1.0", "1.000", "+1.00", "01.00", "1.E0", "1.0E+0", "1.0E-0", "0.1E1", "10.E-1" }) |raw| {
        const value = lazy.scan(raw) orelse return error.TestUnexpectedResult;
        try std.testing.expect(canonicalLiteral(value, 1));
        try std.testing.expect(!canonicalLiteral(value, 0));
        try std.testing.expect(!canonicalLiteral(value, -1));
    }
    for ([_][]const u8{ "-1", "-1.", "-1.0", "-1.000", "-1.E0", "-0.1E1", "-10.E-1" }) |raw| {
        const value = lazy.scan(raw) orelse return error.TestUnexpectedResult;
        try std.testing.expect(canonicalLiteral(value, -1));
        try std.testing.expect(!canonicalLiteral(value, 0));
        try std.testing.expect(!canonicalLiteral(value, 1));
    }
    // Non-exact and underflowed literals must still be declined.
    for ([_]struct { raw: []const u8, expected: f64 }{
        .{ .raw = "1.E-400", .expected = 0 },
        .{ .raw = "-1.E-400", .expected = 0 },
        .{ .raw = "0.0001", .expected = 0 },
        .{ .raw = "0.99999999999999999", .expected = 1 },
        .{ .raw = "1.00000000000000001", .expected = 1 },
        .{ .raw = "1.1", .expected = 1 },
        .{ .raw = "2.", .expected = 1 },
        .{ .raw = "-1.00000000000000001", .expected = -1 },
    }) |case| {
        const value = lazy.scan(case.raw) orelse lazy.Value{ .kind = .real, .text = case.raw };
        try std.testing.expect(!canonicalLiteral(value, case.expected));
    }
}
