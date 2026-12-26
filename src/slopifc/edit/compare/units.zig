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
const Decimal = @import("unit_decimal.zig");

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
    precision: ?f64 = null,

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
                    const unit = try resolveUnit(evidence, row, 0);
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
            if (precision.kind != .real or !(precision.real > 0) or !std.math.isFinite(precision.real)) continue;
            self.precision = if (self.precision) |p| @min(p, precision.real) else precision.real;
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
    var scale: Scale = .{ .plain = 1 };
    var unit = try resolveScale(evidence, row, depth, &scale);
    if (unit.state == .unresolved) unit.digest = (try evidence.nodeDigest(row.slot)).bytes;
    return unit;
}

// Scale-only chains keep their wide products, even through an intermediate
// subnormal f64. A shift needs the exact decimal product of all its factors.
const Scale = union(enum) {
    plain: f128,
    exact: ExactScale,
};

const ExactScale = struct {
    // SI scale = product * shared / Unit.divisor. A factor cancelled
    // from the scale can still be needed by the offset.
    product: Decimal = Decimal.one,
    shared: Decimal = Decimal.one,
    // Keep the spelling before reciprocal recovery across cancelling
    // translations. A later product may itself be a complete decimal.
    declared: ?Decimal = null,
    // Part of the origin expressible in the current local units, with
    // the same unrounded product as the scale.
    translation: Decimal = .{},

    // Return the part of the previous offset to combine with this shift
    // over the updated divisor. The rest stays in unit.exact_offset.
    fn compose(s: *ExactScale, unit: *Unit, multiplier: Decimal, local: Decimal) ?Decimal {
        s.product = s.product.mul(multiplier) orelse return null;
        if (s.declared) |previous| s.declared = previous.mul(multiplier);
        if (unit.exact_offset.coefficient == 0) {
            s.translation = .{};
        } else if (s.translation.coefficient != 0) {
            s.translation = s.translation.divideExact(multiplier) orelse .{};
        }
        // Check every product before the next factor can hide a rounded
        // reciprocal, even when this step contributes no shift.
        var reciprocal = s.product.roundedDivisor();
        if (reciprocal == null and !std.meta.eql(s.shared, unit.divisor)) {
            const full = s.product.mul(s.shared) orelse return null;
            const reduced = full.reduce(unit.divisor) orelse return null;
            // Only adopt the reduction if it reveals a new reciprocal.
            // Rewriting 1/1.8 as 5/9 would fold 5 into the next factor.
            reciprocal = reduced.numerator.roundedDivisor();
            if (reciprocal != null) {
                s.product = reduced.numerator;
                s.shared = reduced.shared;
            } else if (local.coefficient != 0 and unit.exact_offset.coefficient == 0 and
                std.meta.eql(reduced.shared, unit.divisor))
            {
                // When both scales terminate and no origin depends on
                // the divisor, preserve a complete decimal spelling of
                // the product (e.g. 0.333...3 * 3). Only the product at
                // the shift can supply this evidence, never a prefix.
                if (s.declared) |literal| if (literal.hasShortestMantissa()) {
                    s.* = .{ .product = literal };
                    unit.divisor = Decimal.one;
                };
            }
        }
        if (reciprocal) |divisor| {
            if (std.meta.eql(s.shared, unit.divisor)) s.declared = s.product;
            // Apply the same reciprocal to the scale and any translations
            // that share it. Earlier SI contributions keep their value.
            const carried = s.translation.mul(s.shared) orelse return null;
            const prior = carried.mul(s.product) orelse return null;
            const fixed = unit.exact_offset.sub(prior) orelse return null;
            unit.divisor = unit.divisor.mul(divisor) orelse return null;
            unit.exact_offset = fixed.mul(divisor) orelse return null;
            s.product = Decimal.one;
            s.translation = .{};
            return carried;
        }
        // This local form is optional. If the sum is too wide, keep the
        // contributions in the checked SI offset instead.
        s.translation = s.translation.sub(local) orelse .{};
        return .{};
    }
};

fn resolveScale(evidence: *ev.Evidence, row: pin.Row, depth: u32, scale: *Scale) !Unit {
    const borrow = evidence.borrow;
    try evidence.work.checkNow(borrow);
    const table = evidence.table;
    var unit: Unit = .{ .id = row.id, .state = .unresolved };
    if (depth > 8) return unit;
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
        if (scale.* == .exact or (depth != 0 and unit.scale != 1)) {
            // All SI prefixes are powers of ten.
            const exponent: i32 = @intFromFloat(@round(@log10(prefix_scale)));
            const decimal: Decimal = .{ .coefficient = 1, .exponent = power * exponent - @as(i32, if (base == 1) 0 else 3) };
            if (scale.* == .exact) scale.exact.product = decimal else scale.plain = decimal.toFloat(f128);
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
        const shifted = local.coefficient != 0;
        if (shifted) scale.* = .{ .exact = .{} };
        const inner = try resolveScale(evidence, inner_row, depth + 1, scale);
        if (inner.state != .resolved) return unit;
        unit.offset = inner.offset;
        unit.exact_offset = inner.exact_offset;
        unit.divisor = inner.divisor;
        var carried: Decimal = .{};
        var numerator = Decimal.one;
        switch (scale.*) {
            .exact => |*s| {
                const multiplier = Decimal.parse(value) orelse return unit;
                if (multiplier.coefficient <= 0) return unit;
                carried = s.compose(&unit, multiplier, local) orelse return unit;
                numerator = s.product.mul(s.shared) orelse return unit;
                unit.scale = numerator.ratio(unit.divisor);
            },
            .plain => |*s| {
                s.* *= std.fmt.parseFloat(f128, value) catch return unit;
                unit.scale = @floatCast(s.*);
            },
        }
        if (!std.math.isFinite(unit.scale) or unit.scale <= 0) return unit;
        if (shifted or carried.coefficient != 0) {
            // IFC defines local = component / factor + ConversionOffset.
            // Undo the local offset before scaling into SI.
            const shift = local.mul(numerator) orelse return unit;
            const rounded_shift = shift.ratio(unit.divisor);
            const net_shift = shift.sub(carried) orelse return unit;
            unit.exact_offset = unit.exact_offset.sub(net_shift) orelse return unit;
            unit.offset = unit.exact_offset.ratio(unit.divisor);
            // Both contributions must survive in the reported f64 transform.
            if (!std.math.isFinite(rounded_shift) or !std.math.isFinite(unit.offset) or
                (shifted and unit.offset == inner.offset) or
                (shifted and inner.offset != 0 and unit.offset == -rounded_shift) or
                (unit.exact_offset.coefficient != 0 and unit.offset == 0)) return unit;
        }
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
        if (scale.* == .exact) scale.exact.product = Decimal.fromFloat(derived) orelse return unit else scale.plain = derived;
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
