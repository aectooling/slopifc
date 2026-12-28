//! Optional project units, in ABI bit order. Only requested units belong to
//! the assignment. Derived units may need other named units as factors.
const edit = @import("overlay.zig");
const Value = edit.values.Value;

pub const Units = packed struct(u10) {
    mass: bool = false,
    time: bool = false,
    power: bool = false,
    pressure: bool = false,
    temperature: bool = false,
    force: bool = false,
    mass_density: bool = false,
    speed: bool = false,
    thermal_transmittance: bool = false,
    flow: bool = false,
};

fn enumeration(name: []const u8) Value {
    return .{ .enumeration = name };
}

const Builder = struct {
    o: *edit.EditOverlay,
    base: edit.Base,
    items: [14]Value = undefined,
    count: usize = 0,

    fn add(self: *Builder, unit: Value) void {
        self.items[self.count] = unit;
        self.count += 1;
    }

    fn create(self: *Builder, name: []const u8, attrs: []const Value) !Value {
        return .{ .ref = try self.o.createTyped(self.base, name, attrs) };
    }

    fn si(self: *Builder, kind: []const u8, prefix: Value, name: []const u8) !Value {
        return self.create("IFCSIUNIT", &.{ .derived, enumeration(kind), prefix, enumeration(name) });
    }

    fn hour(self: *Builder, second: Value) !Value {
        const dimensions = try self.create("IFCDIMENSIONALEXPONENTS", &.{
            .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 }, .{ .integer = 0 },
            .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 0 },
        });
        const seconds: Value = .{ .real64 = 3600 };
        const factor = try self.create("IFCMEASUREWITHUNIT", &.{
            .{ .typed = .{ .name = "IFCTIMEMEASURE", .value = &seconds } }, second,
        });
        return self.create("IFCCONVERSIONBASEDUNIT", &.{ dimensions, enumeration("TIMEUNIT"), .{ .string = "hour" }, factor });
    }

    fn element(self: *Builder, unit: Value, exponent: i64) !Value {
        return self.create("IFCDERIVEDUNITELEMENT", &.{ unit, .{ .integer = exponent } });
    }

    fn derived(self: *Builder, kind: []const u8, elements: []const Value) !void {
        const attrs = [_]Value{ .{ .list = elements }, enumeration(kind), .omitted, .omitted };
        // IFC4X3 adds the optional Name after UserDefinedType.
        self.add(try self.create("IFCDERIVEDUNIT", attrs[0..if (self.base.schema == .ifc4x3_add2) @as(usize, 4) else 3]));
    }
};

pub fn assignment(o: *edit.EditOverlay, base: edit.Base, prefix: Value, units: Units) !u64 {
    var b = Builder{ .o = o, .base = base };
    const length = try b.si("LENGTHUNIT", prefix, "METRE");
    b.add(length);
    b.add(try b.si("AREAUNIT", .omitted, "SQUARE_METRE"));
    b.add(try b.si("VOLUMEUNIT", .omitted, "CUBIC_METRE"));
    b.add(try b.si("PLANEANGLEUNIT", .omitted, "RADIAN"));

    const kilo = enumeration("KILO");
    const kg = if (units.mass or units.mass_density) try b.si("MASSUNIT", kilo, "GRAM") else Value.omitted;
    const second = if (units.time or units.speed or units.flow) try b.si("TIMEUNIT", .omitted, "SECOND") else Value.omitted;
    const watt = if (units.power or units.thermal_transmittance) try b.si("POWERUNIT", .omitted, "WATT") else Value.omitted;
    if (units.mass) b.add(kg);
    if (units.time) b.add(second);
    if (units.power) b.add(watt);
    if (units.pressure) b.add(try b.si("PRESSUREUNIT", kilo, "PASCAL"));
    if (units.temperature) b.add(try b.si("THERMODYNAMICTEMPERATUREUNIT", .omitted, "DEGREE_CELSIUS"));
    if (units.force) b.add(try b.si("FORCEUNIT", kilo, "NEWTON"));

    if (units.mass_density or units.speed or units.thermal_transmittance or units.flow) {
        const metre = if (prefix == .omitted) length else try b.si("LENGTHUNIT", .omitted, "METRE");
        if (units.mass_density) try b.derived("MASSDENSITYUNIT", &.{ try b.element(kg, 1), try b.element(metre, -3) });
        if (units.speed) try b.derived("LINEARVELOCITYUNIT", &.{ try b.element(metre, 1), try b.element(second, -1) });
        if (units.thermal_transmittance) {
            const kelvin = try b.si("THERMODYNAMICTEMPERATUREUNIT", .omitted, "KELVIN");
            try b.derived("THERMALTRANSMITTANCEUNIT", &.{ try b.element(watt, 1), try b.element(metre, -2), try b.element(kelvin, -1) });
        }
        if (units.flow) try b.derived("VOLUMETRICFLOWRATEUNIT", &.{ try b.element(metre, 3), try b.element(try b.hour(second), -1) });
    }
    return o.createTyped(base, "IFCUNITASSIGNMENT", &.{.{ .list = b.items[0..b.count] }});
}
