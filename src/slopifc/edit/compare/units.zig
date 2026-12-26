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
    exact: Affine,
};

const max_depth = 8;

const Affine = struct {
    const Step = struct {
        factor: Decimal,
        // null joins adjacent factors. A zero retains a scale at which
        // the translation has been carried into another unit.
        local: ?Decimal,
        denominator: Decimal = Decimal.one,
    };

    base: Decimal = Decimal.one,
    origin: Decimal = .{},
    wide: f128 = 1,
    steps: [max_depth]Step = undefined,
    count: usize = 0,

    fn init(base: Decimal, origin: Decimal) Affine {
        return .{ .base = base, .origin = origin, .wide = base.toFloat(f128) };
    }

    // In the units of step i, all shifts from i outwards contribute
    // local[i] + factor[i+1] * (local[i+1] + ...). Work backwards so
    // even a factor with a repeating inverse needs no rounding.
    fn cancel(steps: []Step) void {
        const last = steps.len - 1;
        var i = last;
        var sum = steps[i].local.?;
        var factor: ?Decimal = Decimal.one;
        while (i != 0) {
            if (factor) |f| factor = f.mul(steps[i].factor);
            sum = sum.mul(steps[i].factor) orelse return;
            i -= 1;
            const local = steps[i].local orelse continue;
            sum = sum.add(local) orelse return;
            if (sum.coefficient != 0) continue;
            for (steps[i..]) |*step| step.local = null;
            // A shifted reciprocal can return to a finite scale (e.g.
            // three thirds). Preserve that recovered ratio for later
            // conversions as well as the declared digits at this scale.
            const d = steps[i].denominator;
            if (d.coefficient != 1 and factor != null and factor.?.divideExact(d) != null)
                steps[last].local = .{};
            return;
        }
    }

    // Fold split shifts whenever their sum is exact in the next unit.
    // Work on a copy: a later shift may cancel only part of this span.
    fn combine(steps: []Step) void {
        for (steps, 0..) |*step, i| {
            const local = step.local orelse continue;
            var relative = Decimal.one;
            for (steps[i + 1 ..]) |*next| {
                relative = relative.mul(next.factor) orelse break;
                const other = next.local orelse continue;
                const moved = local.divideExact(relative) orelse break;
                next.local = other.add(moved) orelse break;
                step.local = .{};
                break;
            }
        }
    }

    fn append(self: *Affine, unit: *Unit, factor: Decimal, local: Decimal) ?void {
        self.steps[self.count] = .{ .factor = factor, .local = if (local.coefficient == 0) null else local };
        self.count += 1;
        if (local.coefficient == 0) {
            self.wide *= factor.toFloat(f128);
            unit.scale = @floatCast(self.wide);
            return;
        }

        cancel(self.steps[0..self.count]);
        var steps = self.steps;
        combine(steps[0..self.count]);
        const inner_offset = unit.offset;
        unit.exact_offset = self.origin;
        unit.divisor = Decimal.one;
        var scale = ExactScale.init(self.base);
        var rounded_shift: ?f64 = null;
        for (steps[0..self.count], 0..) |step, i| {
            scale.append(step.factor);
            const shift = step.local orelse continue;
            const numerator = scale.compose(unit, shift) orelse return null;
            scale.wide = numerator.toFloat(f128) / unit.divisor.toFloat(f128);
            // IFC defines local = component / factor + ConversionOffset.
            const delta = shift.mul(numerator) orelse return null;
            unit.exact_offset = unit.exact_offset.sub(delta) orelse return null;
            if (i == self.count - 1) {
                if (numerator.reduce(unit.divisor)) |r| self.steps[i].denominator = r.denominator;
                rounded_shift = (local.mul(numerator) orelse return null).ratio(unit.divisor);
            }
        }
        self.wide = scale.wide;
        unit.scale = @floatCast(self.wide);
        unit.offset = unit.exact_offset.ratio(unit.divisor);
        // Each prefix is resolved on return from resolveScale. Check the
        // original contribution even if the normalized span has no shifts.
        const contribution = rounded_shift orelse @as(f64, @floatCast(local.toFloat(f128) * self.wide));
        if (!std.math.isFinite(contribution) or !std.math.isFinite(unit.offset) or
            unit.offset == inner_offset or
            (inner_offset != 0 and unit.offset == -contribution) or
            (unit.exact_offset.coefficient != 0 and unit.offset == 0)) return null;
    }
};

const ExactScale = struct {
    // Keep the declared product alongside the recovered ratio. A complete
    // decimal at a shift can convey digits absent from the ratio.
    declared: ?Decimal = Decimal.one,
    numerator: Decimal = Decimal.one,
    // A terminating declared product can override the recovered numerator
    // at a shift. Every translation at that scale must use the same value.
    literal_numerator: ?Decimal = null,
    wide: f128 = 1,
    // Part of the origin expressible in the current local units.
    translation: Decimal = .{},
    // Factors between shifts commute, including the factor on the shift.
    factors: [max_depth]Decimal = undefined,
    count: usize = 0,

    fn init(base: Decimal) ExactScale {
        return .{ .declared = base, .numerator = base, .wide = base.toFloat(f128) };
    }

    fn append(s: *ExactScale, factor: Decimal) void {
        s.wide *= factor.toFloat(f128);
        s.factors[s.count] = factor;
        s.count += 1;
    }

    fn lessThan(_: void, a: Decimal, b: Decimal) bool {
        if (a.coefficient == b.coefficient) return a.exponent < b.exponent;
        return a.coefficient < b.coefficient;
    }

    const Group = struct {
        mask: usize,
        factor: Decimal,
        numerator: Decimal,
        divisor: Decimal = Decimal.one,
    };

    fn productOf(s: *const ExactScale, mask: usize) ?Decimal {
        var factor = Decimal.one;
        var bits = mask;
        while (bits != 0) : (bits &= bits - 1) {
            factor = factor.mul(s.factors[@ctz(bits)]) orelse return null;
        }
        return factor;
    }

    // Exact identities take precedence over inferred reciprocals. Remove
    // the largest unit product in canonical order, so no part of it can
    // combine with an unrelated factor to suggest a rounded divisor.
    fn removeIdentities(s: *ExactScale) void {
        var identity: usize = 0;
        var mask = s.allFactors();
        while (mask != 0) : (mask -= 1) {
            if (@popCount(mask) <= @popCount(identity)) continue;
            const product = s.productOf(mask) orelse continue;
            if (std.meta.eql(product, Decimal.one)) identity = mask;
        }
        if (identity == 0) return;
        var count: usize = 0;
        for (s.factors[0..s.count]) |factor| {
            if (identity & 1 == 0) {
                s.factors[count] = factor;
                count += 1;
            }
            identity >>= 1;
        }
        s.count = count;
    }

    fn allFactors(s: *const ExactScale) usize {
        return (@as(usize, 1) << @intCast(s.count)) - 1;
    }

    // Prefer a reciprocal of the complete scale. If it is split across
    // declarations, an unrelated factor must not hide it in one order
    // but reveal it in another. Use the fewest factors that establish
    // a reciprocal, in canonical order. At depth eight there are at
    // most 255 nonempty subsets, and only one for a single conversion.
    fn group(s: *const ExactScale, remaining: usize, divisor: Decimal) ?Group {
        var mask = remaining;
        var best: ?Group = null;
        while (mask != 0) : (mask = (mask - 1) & remaining) {
            const factor = s.productOf(mask) orelse continue;
            const product = s.numerator.mul(factor) orelse continue;
            var g: Group = .{ .mask = mask, .factor = factor, .numerator = product };
            if (product.roundedDivisor()) |d| {
                g.numerator = Decimal.one;
                g.divisor = d;
            } else if (factor.roundedDivisor()) |d| {
                g.numerator = s.numerator;
                g.divisor = d;
            } else {
                if (mask == remaining) best = g;
                if (std.meta.eql(divisor, Decimal.one)) continue;
                const reduced = product.reduce(divisor) orelse continue;
                g.divisor = reduced.numerator.roundedDivisor() orelse continue;
                g.numerator = reduced.shared;
            }
            if (mask == remaining) return g;
            if (best == null or std.meta.eql(best.?.divisor, Decimal.one) or
                @popCount(mask) < @popCount(best.?.mask)) best = g;
        }
        return best;
    }

    // Apply a change of scale to just the translations sharing the
    // product. The fixed contribution is already in SI.
    fn rebase(s: *ExactScale, unit: *Unit, numerator: Decimal, divisor: Decimal) ?void {
        const prior = s.translation.mul(s.numerator) orelse return null;
        const fixed = unit.exact_offset.sub(prior) orelse return null;
        const carried = s.translation.mul(numerator) orelse return null;
        unit.divisor = unit.divisor.mul(divisor) orelse return null;
        const scaled = fixed.mul(divisor) orelse return null;
        unit.exact_offset = scaled.add(carried) orelse return null;
    }

    // Once shifts cancel, a scale reproducible by one rounded reciprocal
    // is the same input to the next group as its unshifted declaration.
    fn restore(s: *ExactScale, unit: *Unit) void {
        s.translation = .{};
        const literal = s.declared orelse return;
        const d = literal.roundedDivisor() orelse return;
        if (!Decimal.equalProducts(s.numerator, d, unit.divisor, Decimal.one)) return;
        s.factors[s.count] = literal;
        s.count += 1;
        s.declared = Decimal.one;
        s.numerator = Decimal.one;
        unit.divisor = Decimal.one;
    }

    fn compose(s: *ExactScale, unit: *Unit, local: Decimal) ?Decimal {
        if (unit.exact_offset.coefficient == 0) s.restore(unit);
        std.mem.sort(Decimal, s.factors[0..s.count], {}, lessThan);
        s.removeIdentities();
        if (s.count == 0) {
            if (s.literal_numerator) |literal| return literal;
        }
        s.literal_numerator = null;
        for (s.factors[0..s.count]) |factor| {
            if (s.declared) |previous| s.declared = previous.mul(factor);
        }
        // Recovering an independent reciprocal leaves the remaining
        // factors as a decimal numerator. Preserve its full spelling
        // whether the reciprocal preceded this shift or is found here.
        var declared: ?Decimal = null;
        var divisor = Decimal.one;
        var remaining = s.allFactors();
        while (remaining != 0) {
            if (declared == null) {
                const product = if (s.productOf(remaining)) |raw| s.numerator.mul(raw) else null;
                if (product) |p| if (p.hasShortestMantissa()) {
                    declared = p;
                };
            }
            const g = s.group(remaining, unit.divisor) orelse return null;
            remaining &= ~g.mask;
            if (s.translation.coefficient != 0) s.translation = s.translation.divideExact(g.factor) orelse .{};
            s.numerator = s.numerator.mul(g.factor) orelse return null;
            if (!std.meta.eql(g.divisor, Decimal.one)) {
                s.rebase(unit, g.numerator, g.divisor) orelse return null;
                if (declared != null) divisor = divisor.mul(g.divisor) orelse return null;
                s.numerator = g.numerator;
            }
        }
        s.count = 0;

        // A surviving shift fixes the declared numerator for subsequent
        // products too. Otherwise a change of scale with a repeating
        // inverse can silently use different scales for the two terms.
        // A carried or cancelled shift leaves the recovered ratio free.
        for ([_]?Decimal{ s.declared, declared }, [_]Decimal{ unit.divisor, divisor }) |candidate, d| {
            const literal = candidate orelse continue;
            if (std.meta.eql(d, Decimal.one) or !literal.hasShortestMantissa() or
                s.numerator.divideExact(d) == null) continue;
            const exact = literal.mul(d) orelse return null;
            s.rebase(unit, exact, Decimal.one) orelse return null;
            s.translation = .{};
            if (local.coefficient != 0) s.numerator = exact;
            s.literal_numerator = exact;
            return exact;
        }
        s.translation = s.translation.sub(local) orelse .{};
        return s.numerator;
    }
};

fn resolveScale(evidence: *ev.Evidence, row: pin.Row, depth: u32, scale: *Scale) !Unit {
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
        if (scale.* == .exact or (depth != 0 and unit.scale != 1)) {
            // All SI prefixes are powers of ten.
            const exponent: i32 = @intFromFloat(@round(@log10(prefix_scale)));
            const decimal: Decimal = .{ .coefficient = 1, .exponent = power * exponent - @as(i32, if (base == 1) 0 else 3) };
            if (scale.* == .exact) scale.exact = .init(decimal, unit.exact_offset) else scale.plain = decimal.toFloat(f128);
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
        switch (scale.*) {
            .exact => |*s| {
                const multiplier = Decimal.parse(value) orelse return unit;
                if (multiplier.coefficient <= 0) return unit;
                s.append(&unit, multiplier, local) orelse return unit;
            },
            .plain => |*s| {
                s.* *= std.fmt.parseFloat(f128, value) catch return unit;
                unit.scale = @floatCast(s.*);
            },
        }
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
        if (scale.* == .exact) scale.exact = .init(Decimal.fromFloat(derived) orelse return unit, .{}) else scale.plain = derived;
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
