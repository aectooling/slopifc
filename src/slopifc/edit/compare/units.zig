//! Compare v1 units: the project unit assignment of one pinned view, resolved
//! semantically by unit type (C1a).
//!
//! SI prefixes, conversion factors and offsets and derived-unit composition
//! give each assigned unit a scale relative to the SI base. Context-dependent
//! units compare by their canonical digest. Two effective units are
//! equivalent when both resolve to the same scale and offset, both are equal
//! context-dependent declarations, or neither side assigns that unit type.
const std = @import("std");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const siPrefixScale = @import("../../units.zig").siPrefixScale;
const ev = @import("evidence.zig");
const Control = @import("control.zig").Control;
const Coordinate = @import("../../geom/placement_coordinate.zig");
const Decimal = @import("../../parser/step_decimal.zig");

pub const State = enum(u8) { resolved, contextual, unresolved, absent };

pub const Unit = struct {
    state: State = .absent,
    scale: f64 = 1,
    offset: f64 = 0,
    // SI = (scale numerator * local + exact_offset) / divisor. Keeping
    // a common divisor makes a rounded reciprocal compose like any factor.
    exact_offset: Decimal = .{},
    divisor: Decimal = Decimal.one,
    digest: [32]u8 = @splat(0),
    /// Side-local declaration row (0 when absent).
    id: u64 = 0,
};

pub const Entry = struct {
    /// Upper-case unit type enumerator without dots, e.g. `LENGTHUNIT`.
    unit_type: []const u8,
    unit: Unit,
};

pub const Units = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// The project and unit assignment rows (0 when missing).
    project: u64 = 0,
    assignment: u64 = 0,
    /// Valid declared precisions of geometric contexts, in model length units.
    precision: ?f128 = null,
    /// Retain the project length factor before rounding it for unit reports.
    placement_scale: Coordinate = .{ .hi = 1 },

    pub fn deinit(self: *Units, a: std.mem.Allocator) void {
        self.entries.deinit(a);
        self.* = undefined;
    }

    pub fn get(self: *const Units, unit_type: []const u8) Unit {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.unit_type, unit_type)) return entry.unit;
        return .{};
    }

    /// Length unit scale in metres, when it is resolved (1 when absent).
    pub fn lengthScale(self: *const Units) ?f64 {
        const unit = self.get("LENGTHUNIT");
        return switch (unit.state) {
            .resolved => unit.scale,
            .absent => 1,
            else => null,
        };
    }
};

pub const Comparison = enum(u8) { equivalent, different, unresolved };

pub fn compare(left: Unit, right: Unit) Comparison {
    if (left.state == .absent and right.state == .absent) return .equivalent;
    if (left.state == .resolved and right.state == .resolved) {
        const tolerance = 1e-12 * @max(@abs(left.scale), @abs(right.scale));
        if (@abs(left.scale - right.scale) <= tolerance and sameOffset(left, right)) return .equivalent;
        return .different;
    }
    if ((left.state == .contextual and right.state == .contextual) or (left.state == .unresolved and right.state == .unresolved)) {
        return if (std.mem.eql(u8, &left.digest, &right.digest)) .equivalent else .unresolved;
    }
    if ((left.state == .resolved or left.state == .absent) and (right.state == .resolved or right.state == .absent)) return .different;
    return .unresolved;
}

fn sameOffset(left: Unit, right: Unit) bool {
    if (std.meta.eql(left.divisor, right.divisor)) return std.meta.eql(left.exact_offset, right.exact_offset);
    return Decimal.equalProducts(left.exact_offset, right.divisor, right.exact_offset, left.divisor);
}

/// Resolve the project's unit assignment and the context precision.
pub fn resolve(a: std.mem.Allocator, evidence: *ev.Evidence) !Units {
    const project_type = evidence.table.ids.project orelse return .{};
    var rows = evidence.borrow.rowsOfType(project_type, true);
    const control = evidence.work.control orelse Control{};
    const project = try control.nextRow(&rows) orelse return .{};
    return resolveProject(a, evidence, project);
}

/// Reuse the project encountered by a caller's row scan.
pub fn resolveProject(a: std.mem.Allocator, evidence: *ev.Evidence, project: pin.Row) !Units {
    var self: Units = .{};
    errdefer self.deinit(a);
    const borrow = evidence.borrow;
    const table = evidence.table;
    self.project = project.id;
    // IfcContext/IfcProject: ..., RepresentationContexts (7), UnitsInContext (8).
    if (borrow.attribute(project, 8)) |raw| if (lazy.scan(raw)) |value| if (value.kind == .ref) {
        if (borrow.byId(value.ref)) |assignment| {
            self.assignment = assignment.id;
            if (borrow.attribute(assignment, 0)) |list_raw| if (lazy.scan(list_raw)) |list| if (list.kind == .list) {
                var elements = lazy.ElementIterator.init(list.inner);
                while (elements.next()) |element| {
                    try evidence.work.checkNow(borrow);
                    const member = lazy.scan(element) orelse continue;
                    if (member.kind != .ref) continue;
                    const row = borrow.byId(member.ref) orelse continue;
                    const unit_type = unitTypeOf(evidence, row) orelse continue;
                    const length = std.mem.eql(u8, unit_type, "LENGTHUNIT");
                    const unit = try resolveWithScale(evidence, row, 0, if (length) &self.placement_scale else null);
                    try self.entries.append(a, .{ .unit_type = unit_type, .unit = unit });
                }
            };
        }
    };
    if (borrow.attribute(project, 7)) |raw| if (lazy.scan(raw)) |list| if (list.kind == .list) {
        var elements = lazy.ElementIterator.init(list.inner);
        while (elements.next()) |element| {
            try evidence.work.checkNow(borrow);
            const member = lazy.scan(element) orelse continue;
            if (member.kind != .ref) continue;
            const row = borrow.byId(member.ref) orelse continue;
            if (!table.is(row.type_id, table.ids.geometric_context) or table.is(row.type_id, table.ids.geometric_subcontext)) continue;
            const precision_raw = borrow.attribute(row, 3) orelse continue;
            const precision = lazy.scan(precision_raw) orelse continue;
            if (precision.kind != .real or !(precision.real > 0) or !std.math.isFinite(precision.real) or
                !Decimal.validReal(precision.text)) continue;
            // Keep the STEP decimal through conversion to metres. Rounding
            // 0.09 mm before scaling makes the declared tolerance too small.
            const wide = std.fmt.parseFloat(f128, precision.text) catch continue;
            self.precision = if (self.precision) |p| @min(p, wide) else wide;
        }
    };
    // A repeated unit type makes that dimension unresolved.
    var i: usize = 0;
    while (i < self.entries.items.len) : (i += 1) {
        var j = i + 1;
        while (j < self.entries.items.len) {
            try evidence.work.checkNow(borrow);
            if (std.mem.eql(u8, self.entries.items[i].unit_type, self.entries.items[j].unit_type)) {
                self.entries.items[i].unit.state = .unresolved;
                if (std.mem.eql(u8, self.entries.items[i].unit_type, "LENGTHUNIT")) self.placement_scale = .{ .hi = 1 };
                _ = self.entries.orderedRemove(j);
            } else j += 1;
        }
    }
    return self;
}

fn enumAt(borrow: *const pin.Borrow, row: pin.Row, index: u32) ?[]const u8 {
    const raw = borrow.attribute(row, index) orelse return null;
    const value = lazy.scan(raw) orelse return null;
    return if (value.kind == .enum_) value.payload else null;
}

/// `UnitType` of a named or derived unit; `MONETARYUNIT` for currencies.
pub fn unitTypeOf(evidence: *ev.Evidence, row: pin.Row) ?[]const u8 {
    const table = evidence.table;
    if (table.is(row.type_id, table.ids.derived_unit)) return enumAt(evidence.borrow, row, 1);
    if (std.mem.eql(u8, table.typeName(row.type_id), "IFCMONETARYUNIT")) return "MONETARYUNIT";
    if (table.is(row.type_id, table.ids.si_unit) or table.is(row.type_id, table.ids.conversion_unit) or table.is(row.type_id, table.ids.context_unit))
        return enumAt(evidence.borrow, row, 1);
    return null;
}

/// Resolve one unit row (explicit property or quantity units use this too).
/// A declaration that cannot be resolved keeps its canonical digest, so two
/// identical unresolved declarations are still equivalent.
pub fn resolveUnit(evidence: *ev.Evidence, row: pin.Row, depth: u32) anyerror!Unit {
    return resolveWithScale(evidence, row, depth, null);
}

fn resolveWithScale(evidence: *ev.Evidence, row: pin.Row, depth: u32, placement_scale: ?*Coordinate) anyerror!Unit {
    var scale: Scale = if (placement_scale != null) .{ .length = Decimal.one } else .{ .plain = 1 };
    var unit = try resolveScale(evidence, row, depth, &scale, depth != 0 or placement_scale != null);
    if (unit.state == .unresolved) unit.digest = (try evidence.nodeDigest(row.slot)).bytes;
    if (unit.state == .resolved) {
        if (placement_scale) |out| out.* = switch (scale) {
            .length => |d| Coordinate.fromDecimal(d),
            .wide_length => |v| v,
            .plain => |v| .{ .hi = v },
            .exact => unreachable, // The outermost shift consumes the divisor.
        };
    }
    return unit;
}

const max_depth = 8;

// Only a conversion with a nonzero shift needs an exact scale. For those
// prefixes the scale and SI origin share Unit.divisor. Outside that prefix,
// keep the wide scale through intermediate binary64 subnormals.
const Scale = union(enum) {
    // Compose project length factors before rounding to binary. Overflow
    // falls back to the wide path, unlike a mandatory exact affine scale.
    length: Decimal,
    wide_length: Coordinate,
    plain: f128,
    exact: Decimal,
};

// The STEP spelling of a Fahrenheit or Rankine degree represents 1/1.8 K.
// Accept its exact rescalings by powers of two and ten (e.g. half a degree
// or a millidegree). Every other factor retains all its declared digits.
// A normalized finite decimal is such a rescaling iff its coefficient
// has no prime factors other than 2 and 5.
fn rankineMultiple(factor: Decimal) ?Decimal {
    const degree: Decimal = .{ .coefficient = 5_555_555_555_555_556, .exponent = -16 };
    const multiple = factor.divideExact(degree) orelse return null;
    var c = multiple.coefficient;
    while (@rem(c, 5) == 0) c = @divExact(c, 5);
    return if (std.math.isPowerOfTwo(@as(u128, @intCast(c)))) multiple else null;
}

fn convert(unit: *Unit, scale: *Scale, value: []const u8, temperature: bool, local: Decimal, outer: std.meta.Tag(Scale)) ?void {
    const factor = if (temperature or scale.* == .length or scale.* == .exact) Decimal.parse(value) else null;
    if (factor) |f| if (f.coefficient <= 0) return null;
    const degrees = if (temperature and factor != null) rankineMultiple(factor.?) else null;
    const divisor: Decimal = if (degrees != null) .{ .coefficient = 18, .exponent = -1 } else Decimal.one;
    if (scale.* == .length) {
        if (!temperature and factor != null) {
            if (scale.length.mul(factor.?)) |product| {
                scale.length = product;
                unit.scale = @floatCast(product.toFloat(f128));
                return;
            }
        }
        const accumulated = Coordinate.fromDecimal(scale.length);
        scale.* = .{ .wide_length = accumulated };
    }
    if (scale.* == .wide_length) {
        const wide = std.fmt.parseFloat(f128, value) catch return null;
        const multiplier: Coordinate = if (degrees) |d|
            Coordinate.fromDecimal(d).div(Coordinate.fromDecimal(divisor))
        else if (Decimal.validReal(value)) Coordinate.fromStep(wide, value) else .{ .hi = wide };
        scale.wide_length = scale.wide_length.product(multiplier);
        unit.scale = @floatCast(scale.wide_length.hi);
        return;
    }
    if (scale.* == .plain) {
        const multiplier = if (degrees) |d| d.toFloat(f128) / divisor.toFloat(f128) else std.fmt.parseFloat(f128, value) catch return null;
        scale.plain *= multiplier;
        unit.scale = @floatCast(scale.plain);
        return;
    }

    // IFC defines local = component / factor + ConversionOffset.
    // For SI = S * component + B, compose S' = S * factor, B' = B - S' * offset.
    // Only change the representation of B when extending the common divisor.
    const numerator = scale.exact.mul(degrees orelse factor orelse return null) orelse return null;
    unit.divisor = unit.divisor.mul(divisor) orelse return null;
    unit.exact_offset = unit.exact_offset.mul(divisor) orelse return null;
    const wide = numerator.toFloat(f128) / unit.divisor.toFloat(f128);
    unit.scale = @floatCast(wide);
    // Resume the caller's scale representation after the outermost shift.
    // Cancelling shifts must preserve the same length factor as direct SI.
    scale.* = switch (outer) {
        .exact => .{ .exact = numerator },
        .plain => .{ .plain = wide },
        .length => if (numerator.divideExact(unit.divisor)) |d|
            .{ .length = d }
        else
            .{ .wide_length = Coordinate.fromDecimal(numerator).div(Coordinate.fromDecimal(unit.divisor)) },
        .wide_length => unreachable, // Only entered while unwinding nested conversions.
    };
    if (local.coefficient == 0) return;

    const delta = local.mul(numerator) orelse return null;
    unit.exact_offset = unit.exact_offset.sub(delta) orelse return null;
    const offset = unit.exact_offset.ratio(unit.divisor);
    const contribution = delta.ratio(unit.divisor);
    // Reject a lost contribution at this prefix, even if later shifts cancel.
    if (!std.math.isFinite(offset) or (unit.exact_offset.coefficient != 0 and offset == 0) or
        !std.math.isFinite(contribution) or offset == unit.offset or
        (unit.offset != 0 and offset == -contribution)) return null;
    unit.offset = offset;
}

test "nested length factors preserve the decimal product when widening" {
    const t = std.testing;
    var unit: Unit = .{};
    var scale: Scale = .{ .length = Decimal.one };
    const factor = "1.000000000000001";
    // The square fits the checked coefficient. The cube needs 46 digits.
    for (0..2) |_| convert(&unit, &scale, factor, false, .{}, .length) orelse return error.TestUnexpectedResult;
    try t.expect(scale == .length);
    convert(&unit, &scale, factor, false, .{}, .length) orelse return error.TestUnexpectedResult;
    try t.expect(scale == .wide_length);
    const expected = Coordinate.fromStep(1, "1.000000000000003000000000000003000000000000001");
    try t.expect(@abs(scale.wide_length.sub(expected).hi) < 1e-60);
}

fn resolveScale(evidence: *ev.Evidence, row: pin.Row, depth: u32, scale: *Scale, need_wide: bool) !Unit {
    const borrow = evidence.borrow;
    try evidence.work.checkNow(borrow);
    const table = evidence.table;
    var unit: Unit = .{ .id = row.id, .state = .unresolved };
    if (depth > max_depth) return unit;
    if (table.is(row.type_id, table.ids.si_unit)) {
        const name = enumAt(borrow, row, 3) orelse return unit;
        const base: f64 = if (std.mem.eql(u8, name, "GRAM")) 0.001 else 1;
        var prefix_scale: f64 = 1;
        if (borrow.attribute(row, 2)) |raw| if (lazy.scan(raw)) |prefix| if (prefix.kind == .enum_) {
            prefix_scale = siPrefixScale(prefix.text) orelse return unit;
        };
        const power: i32 = if (std.mem.startsWith(u8, name, "SQUARE_")) 2 else if (std.mem.startsWith(u8, name, "CUBIC_")) 3 else 1;
        unit.scale = base * std.math.pow(f64, prefix_scale, @floatFromInt(power));
        if (std.mem.eql(u8, name, "DEGREE_CELSIUS")) {
            unit.exact_offset = .{ .coefficient = 27315, .exponent = -2 };
            unit.offset = 273.15;
        }
        // A direct project length needs the same precision as a nested SI factor.
        if (scale.* == .exact or (need_wide and unit.scale != 1)) {
            // All SI prefixes are powers of ten.
            const exponent: i32 = @intFromFloat(@round(@log10(prefix_scale)));
            const decimal: Decimal = .{ .coefficient = 1, .exponent = power * exponent - @as(i32, if (base == 1) 0 else 3) };
            switch (scale.*) {
                .length => scale.length = decimal,
                .wide_length => unreachable, // Only entered while unwinding nested conversions.
                .exact => scale.exact = decimal,
                .plain => scale.plain = decimal.toFloat(f128),
            }
        }
        unit.state = .resolved;
        return unit;
    }
    if (table.is(row.type_id, table.ids.conversion_unit)) {
        const factor_raw = borrow.attribute(row, 3) orelse return unit;
        const factor = lazy.scan(factor_raw) orelse return unit;
        if (factor.kind != .ref) return unit;
        const measure = borrow.byId(factor.ref) orelse return unit;
        if (!table.is(measure.type_id, table.ids.measure_with_unit)) return unit;
        const value = numericValue(borrow, measure, 0) orelse return unit;
        const component_raw = borrow.attribute(measure, 1) orelse return unit;
        const component = lazy.scan(component_raw) orelse return unit;
        if (component.kind != .ref) return unit;
        const inner_row = borrow.byId(component.ref) orelse return unit;
        const local: Decimal = if (table.is(row.type_id, table.ids.conversion_offset_unit)) blk: {
            const offset_raw = borrow.attribute(row, 4) orelse return unit;
            const offset = lazy.scan(offset_raw) orelse return unit;
            if (offset.kind != .real and offset.kind != .integer) return unit;
            break :blk Decimal.parse(offset.text) orelse return unit;
        } else .{};
        const outer = std.meta.activeTag(scale.*);
        if (local.coefficient != 0) scale.* = .{ .exact = Decimal.one };
        const inner = try resolveScale(evidence, inner_row, depth + 1, scale, true);
        if (inner.state != .resolved) return unit;
        unit.offset = inner.offset;
        unit.exact_offset = inner.exact_offset;
        unit.divisor = inner.divisor;
        const temperature = std.mem.eql(u8, enumAt(borrow, row, 1) orelse "", "THERMODYNAMICTEMPERATUREUNIT");
        convert(&unit, scale, value, temperature, local, outer) orelse return unit;
        if (!std.math.isFinite(unit.scale) or unit.scale <= 0) return unit;
        unit.state = .resolved;
        return unit;
    }
    if (table.is(row.type_id, table.ids.derived_unit)) {
        const raw = borrow.attribute(row, 0) orelse return unit;
        const list = lazy.scan(raw) orelse return unit;
        if (list.kind != .list) return unit;
        var derived: f64 = 1;
        var elements = lazy.ElementIterator.init(list.inner);
        while (elements.next()) |element| {
            try evidence.work.checkNow(borrow);
            const member = lazy.scan(element) orelse return unit;
            if (member.kind != .ref) return unit;
            const element_row = borrow.byId(member.ref) orelse return unit;
            const unit_raw = borrow.attribute(element_row, 0) orelse return unit;
            const unit_ref = lazy.scan(unit_raw) orelse return unit;
            const exponent_raw = borrow.attribute(element_row, 1) orelse return unit;
            const exponent = lazy.scan(exponent_raw) orelse return unit;
            if (unit_ref.kind != .ref or exponent.kind != .integer) return unit;
            const named = borrow.byId(unit_ref.ref) orelse return unit;
            const resolved = try resolveUnit(evidence, named, depth + 1);
            if (resolved.state != .resolved or resolved.offset != 0) return unit;
            derived *= std.math.pow(f64, resolved.scale, @floatFromInt(exponent.integer));
        }
        unit.scale = derived;
        if (scale.* == .exact) scale.exact = Decimal.fromFloat(derived) orelse return unit else scale.* = .{ .plain = derived };
        unit.state = .resolved;
        return unit;
    }
    // Context-dependent and monetary units: equal declarations only.
    const digest = try evidence.nodeDigest(row.slot);
    unit.digest = digest.bytes;
    unit.state = .contextual;
    return unit;
}

fn numericValue(borrow: *const pin.Borrow, row: pin.Row, index: u32) ?[]const u8 {
    const raw = borrow.attribute(row, index) orelse return null;
    var value = lazy.scan(raw) orelse return null;
    if (value.kind == .typed) value = value.child(0) orelse return null;
    return switch (value.kind) {
        .real, .integer => value.text,
        else => null,
    };
}

/// The unit type a measure wrapper name depends on, e.g. `IFCLENGTHMEASURE`
/// → `LENGTHUNIT`. Null for unit-independent types (labels, counts, ratios).
pub fn measureUnitType(buffer: *[64]u8, wrapper: []const u8) ?[]const u8 {
    var upper: [64]u8 = undefined;
    if (wrapper.len > upper.len) return null;
    for (wrapper, 0..) |c, i| upper[i] = std.ascii.toUpper(c);
    const name = upper[0..wrapper.len];
    if (!std.mem.startsWith(u8, name, "IFC") or !std.mem.endsWith(u8, name, "MEASURE")) return null;
    var core = name[3 .. name.len - "MEASURE".len];
    const dimensionless = [_][]const u8{ "COUNT", "RATIO", "NORMALISEDRATIO", "POSITIVERATIO", "NUMERIC", "CONTEXTDEPENDENT", "DESCRIPTIVE", "COMPLEXNUMBER", "PARAMETERVALUE" };
    for (dimensionless) |d| if (std.mem.eql(u8, core, d)) return null;
    for ([_][]const u8{ "POSITIVE", "NONNEGATIVE" }) |prefix| {
        if (std.mem.startsWith(u8, core, prefix)) core = core[prefix.len..];
    }
    if (core.len + 4 > buffer.len) return null;
    @memcpy(buffer[0..core.len], core);
    @memcpy(buffer[core.len..][0..4], "UNIT");
    return buffer[0 .. core.len + 4];
}
