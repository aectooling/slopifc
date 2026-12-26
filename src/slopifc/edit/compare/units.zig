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

pub const State = enum(u8) { resolved, contextual, unresolved, absent };

pub const Unit = struct {
    state: State = .absent,
    scale: f64 = 1,
    offset: f64 = 0,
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
        // Equivalent conversions via different bases (e.g. Fahrenheit via
        // Kelvin or Celsius) can round one step apart. Keep zero distinct.
        const same_offset = std.math.approxEqRel(f64, left.offset, right.offset, std.math.floatEps(f64));
        if (@abs(left.scale - right.scale) <= tolerance and same_offset) return .equivalent;
        return .different;
    }
    if ((left.state == .contextual and right.state == .contextual) or (left.state == .unresolved and right.state == .unresolved)) {
        return if (std.mem.eql(u8, &left.digest, &right.digest)) .equivalent else .unresolved;
    }
    if ((left.state == .resolved or left.state == .absent) and (right.state == .resolved or right.state == .absent)) return .different;
    return .unresolved;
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

fn siNameScale(name: []const u8) ?struct { scale: f64, offset: f128 } {
    if (std.mem.eql(u8, name, "GRAM")) return .{ .scale = 0.001, .offset = 0 };
    if (std.mem.eql(u8, name, "DEGREE_CELSIUS")) return .{ .scale = 1, .offset = 273.15 };
    return .{ .scale = 1, .offset = 0 };
}

/// Resolve one unit row (explicit property or quantity units use this too).
/// A declaration that cannot be resolved keeps its canonical digest, so two
/// identical unresolved declarations are still equivalent.
pub fn resolveUnit(evidence: *ev.Evidence, row: pin.Row, depth: u32) anyerror!Unit {
    var affine: Affine = .{};
    var unit = try resolveScale(evidence, row, depth, &affine);
    if (unit.state == .unresolved) unit.digest = (try evidence.nodeDigest(row.slot)).bytes;
    return unit;
}

// Keep the STEP decimals in wider precision until the whole conversion
// chain has been composed. Widening an already rounded f64 would preserve
// its error, e.g. in 273.15 - 273 or 273.15 - 273150 * 0.001.
const Affine = struct {
    scale: f128 = 1,
    offset: f128 = 0,
    offset_terms: f128 = 0,

    fn subtract(self: *Affine, shift: f128) void {
        self.offset -= shift;
        self.offset_terms += @abs(shift);
        // Each term includes at most eight parsed factors and products.
        // Only remove roundoff at complete cancellation, then start fresh
        // so even a tiny subsequent shift remains distinct from zero.
        if (@abs(self.offset) <= 16 * std.math.floatEps(f128) * self.offset_terms) {
            self.offset = 0;
            self.offset_terms = 0;
        }
    }
};

fn resolveScale(evidence: *ev.Evidence, row: pin.Row, depth: u32, affine: *Affine) !Unit {
    const borrow = evidence.borrow;
    try evidence.work.checkNow(borrow);
    const table = evidence.table;
    var unit: Unit = .{ .id = row.id, .state = .unresolved };
    if (depth > 8) return unit;
    if (table.is(row.type_id, table.ids.si_unit)) {
        const name = enumAt(borrow, row, 3) orelse return unit;
        const base = siNameScale(name) orelse return unit;
        var scale = base.scale;
        if (borrow.attribute(row, 2)) |raw| if (lazy.scan(raw)) |prefix| if (prefix.kind == .enum_) {
            scale *= siPrefixScale(prefix.text) orelse return unit;
        };
        const power: f64 = if (std.mem.startsWith(u8, name, "SQUARE_")) 2 else if (std.mem.startsWith(u8, name, "CUBIC_")) 3 else 1;
        const prefixed = scale / base.scale;
        unit.scale = base.scale * std.math.pow(f64, prefixed, power);
        unit.offset = @floatCast(base.offset);
        affine.offset = base.offset;
        affine.offset_terms = @abs(base.offset);
        if (depth != 0 and unit.scale != 1) {
            // SI scales are decimal powers. Recover the prefix before
            // multiplying by any conversion factors.
            var buf: [64]u8 = undefined;
            const decimal = std.fmt.bufPrint(&buf, "{e}", .{unit.scale}) catch unreachable;
            affine.scale = std.fmt.parseFloat(f128, decimal) catch return unit;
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
        const inner = try resolveScale(evidence, inner_row, depth + 1, affine);
        if (inner.state != .resolved) return unit;
        affine.scale *= value;
        unit.scale = @floatCast(affine.scale);
        if (!std.math.isFinite(unit.scale) or unit.scale <= 0) return unit;
        unit.offset = inner.offset;
        if (table.is(row.type_id, table.ids.conversion_offset_unit)) {
            const offset_raw = borrow.attribute(row, 4) orelse return unit;
            const offset = lazy.scan(offset_raw) orelse return unit;
            if (offset.kind != .real and offset.kind != .integer) return unit;
            // IFC defines local = component / factor + ConversionOffset.
            // Undo the local offset before scaling into SI.
            const local_offset = std.fmt.parseFloat(f128, offset.text) catch return unit;
            const shift = local_offset * affine.scale;
            const rounded_shift: f64 = @floatCast(shift);
            affine.subtract(shift);
            unit.offset = @floatCast(affine.offset);
            // Both contributions must survive in the reported f64 transform.
            if (!std.math.isFinite(rounded_shift) or !std.math.isFinite(unit.offset) or
                (local_offset != 0 and unit.offset == inner.offset) or
                (inner.offset != 0 and unit.offset == -rounded_shift) or
                (affine.offset != 0 and unit.offset == 0)) return unit;
        }
        unit.state = .resolved;
        return unit;
    }
    if (table.is(row.type_id, table.ids.derived_unit)) {
        const raw = borrow.attribute(row, 0) orelse return unit;
        const list = lazy.scan(raw) orelse return unit;
        if (list.kind != .list) return unit;
        var scale: f64 = 1;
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
            scale *= std.math.pow(f64, resolved.scale, @floatFromInt(exponent.integer));
        }
        unit.scale = scale;
        affine.scale = scale;
        unit.state = .resolved;
        return unit;
    }
    // Context-dependent and monetary units: equal declarations only.
    const digest = try evidence.nodeDigest(row.slot);
    unit.digest = digest.bytes;
    unit.state = .contextual;
    return unit;
}

fn numericValue(borrow: *const pin.Borrow, row: pin.Row, index: u32) ?f128 {
    const raw = borrow.attribute(row, index) orelse return null;
    var value = lazy.scan(raw) orelse return null;
    if (value.kind == .typed) value = value.child(0) orelse return null;
    return switch (value.kind) {
        .real => std.fmt.parseFloat(f128, value.text) catch null,
        .integer => @floatFromInt(value.integer),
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
