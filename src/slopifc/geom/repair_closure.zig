//! Opt-in STEP correction for arc radii left in feet in a file of another unit.
//! Some exporters convert the centre, the trims and every neighbouring line of
//! a composite curve, but write IfcCircle.Radius and the semi-axes of an
//! IfcEllipse in their internal unit, feet. The arcs then miss their neighbours
//! and the curve is open.
//! The rest of the curve fixes each radius independently, so a radius changes
//! only when the foot conversion makes every join of its curve meet.
const std = @import("std");
const curves = @import("../analytic/curves.zig");
const mapping = @import("mapping.zig");
const parser = @import("../parser/parser.zig");
const units = @import("../units.zig");
const vec = @import("vec.zig");
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;
const V2 = [2]f64;

const metres_per_foot = 0.3048;

/// An end of a segment: a point of a line, or the centre of an arc and the
/// offset from it, which is proportional to the radii.
const End = struct {
    origin: V2,
    offset: V2 = .{ 0, 0 },

    fn at(self: End, scale: f64) V2 {
        return .{ self.origin[0] + scale * self.offset[0], self.origin[1] + scale * self.offset[1] };
    }
};

const Arc = struct { segment: u64, trimmed: u64, conic: u64, radius: f64 };
const Segment = struct { ends: [2]End, arc: ?Arc = null };

/// Distance below which the model itself treats two points as one.
fn declaredPrecision(file: *const IfcFile) ?f64 {
    var contexts = file.byType("IFCGEOMETRICREPRESENTATIONCONTEXT");
    var least: ?f64 = null;
    while (contexts.next()) |context| {
        if (((context.valueAt(2) orelse continue).asReal() orelse continue) != 3) continue;
        const value = curves.number(context, 3) catch continue;
        if (value > 0) least = @min(least orelse value, value);
    }
    return least;
}

fn planarPoint(file: *const IfcFile, id: u64) ?V2 {
    const p = file.cartesianPointAt(id) orelse return null;
    if (p.n != 2 or !std.math.isFinite(p.c[0]) or !std.math.isFinite(p.c[1])) return null;
    return p.c[0..2].*;
}

/// The value of a trim stated only as a parameter.
pub fn trimParameter(curve: EntityInstance, index: usize) ?f64 {
    const trim = curve.listAt(index) orelse return null;
    if (trim.len != 1) return null;
    const wrapper = switch (trim[0].value) {
        .typed_wrapper => |w| w,
        else => return null,
    };
    if (!std.ascii.eqlIgnoreCase(wrapper.name, "IFCPARAMETERVALUE") or wrapper.inner.len != 1) return null;
    const value = wrapper.inner[0].value.asReal() orelse return null;
    return if (std.math.isFinite(value)) value else null;
}

/// Both semi-axes of an ellipse, or the radius of a circle twice.
fn conicRadii(conic: EntityInstance) ?[2]f64 {
    const ellipse = conic.isType("IFCELLIPSE");
    if (!ellipse and !conic.isType("IFCCIRCLE")) return null;
    if (conic.args.len != @as(usize, if (ellipse) 3 else 2)) return null;
    const first = curves.number(conic, 1) catch return null;
    const last = if (ellipse) curves.number(conic, 2) catch return null else first;
    return if (first > 0 and last > 0) .{ first, last } else null;
}

/// A polyline or an arc of a circle or ellipse, in the direction the composite curve runs.
fn readSegment(file: *const IfcFile, id: u64, angle: f64) ?Segment {
    const segment = file.byId(id) orelse return null;
    if (!segment.isType("IFCCOMPOSITECURVESEGMENT")) return null;
    const forward = curves.boolean(segment, 1) catch return null;
    const curve = curves.ref(file, segment, 2) catch return null;
    var result: Segment = undefined;
    if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return null;
        if (points.len < 2) return null;
        result = .{ .ends = .{
            .{ .origin = planarPoint(file, points[0].value.asRef() orelse return null) orelse return null },
            .{ .origin = planarPoint(file, points[points.len - 1].value.asRef() orelse return null) orelse return null },
        } };
    } else if (curve.isType("IFCTRIMMEDCURVE")) {
        const conic = curves.ref(file, curve, 0) catch return null;
        const radii = conicRadii(conic) orelse return null;
        const position = curves.ref(file, conic, 0) catch return null;
        if (!position.isType("IFCAXIS2PLACEMENT2D")) return null;
        const m = (mapping.strictAxisPlacementTransform(file, position.id) orelse return null).m;
        result.arc = .{ .segment = id, .trimmed = curve.id, .conic = conic.id, .radius = @min(radii[0], radii[1]) };
        for (&result.ends, 1..) |*end, i| {
            const t = angle * (trimParameter(curve, i) orelse return null);
            const x = radii[0] * @cos(t);
            const y = radii[1] * @sin(t);
            end.* = .{ .origin = .{ m[3], m[7] }, .offset = .{ m[0] * x + m[1] * y, m[4] * x + m[5] * y } };
        }
    } else return null;
    if (!forward) std.mem.swap(End, &result.ends[0], &result.ends[1]);
    return result;
}

/// Largest gap between consecutive segments, with every radius times `scale`.
fn largestGap(segments: []const Segment, scale: f64) f64 {
    var gap: f64 = 0;
    var last = segments[segments.len - 1].ends[1].at(scale);
    for (segments) |segment| {
        gap = @max(gap, vec.distance2(last, segment.ends[0].at(scale)));
        last = segment.ends[1].at(scale);
    }
    return gap;
}

/// Append one patch for each circle or ellipse proven to have radii in feet.
/// Patches are whole records, `#id=IFCCIRCLE(...);`, and live in `allocator`.
/// Needs an eagerly parsed file. No other record changes.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !void {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    const metres = units.resolveLengthStrict(file) orelse return;
    const angle = units.resolvePlaneAngle(file).factor() orelse return;
    const precision = declaredPrecision(file) orelse return;
    const scale = metres_per_foot / metres;
    // In a file of feet there is nothing to convert.
    if (!std.math.isFinite(scale) or @abs(scale - 1) < 0.01) return;

    var segments: std.ArrayList(Segment) = .empty;
    var composites = file.byType("IFCCOMPOSITECURVE");
    next: while (composites.next()) |composite| {
        const members = composite.listAt(0) orelse continue;
        segments.clearRetainingCapacity();
        var least_radius = std.math.inf(f64);
        var lines = false;
        for (members) |member| {
            const segment = readSegment(file, member.value.asRef() orelse continue :next, angle) orelse continue :next;
            if (segment.arc) |arc| least_radius = @min(least_radius, arc.radius * scale) else lines = true;
            try segments.append(allocator, segment);
        }
        // Lines anchor the unit. Arcs alone could have wrong centres instead.
        if (!lines or !std.math.isFinite(least_radius)) continue;
        // A coarse declared precision must not pass for a match.
        const tolerance = @min(precision, 1e-5 * least_radius);
        if (largestGap(segments.items, 1) <= precision) continue;
        if (!(largestGap(segments.items, scale) <= tolerance)) continue;
        // The closure check assumed that *every* arc would change.
        // If one has another user, leave the entire curve as authored.
        for (segments.items) |segment| if (segment.arc) |arc| {
            for ([_]u64{ arc.segment, arc.trimmed, arc.conic }) |id| {
                if (incoming[file.rowById(id).?] != 1) continue :next;
            }
        };
        for (segments.items) |segment| if (segment.arc) |arc| {
            const conic = file.byId(arc.conic).?;
            var record = std.Io.Writer.Allocating.init(allocator);
            const w = &record.writer;
            const name = if (conic.isType("IFCELLIPSE")) "IFCELLIPSE" else "IFCCIRCLE";
            try w.print("#{d}={s}(#{d}", .{ arc.conic, name, conic.refIdAt(0).? });
            for (conic.args[1..]) |radius| {
                try w.writeByte(',');
                try writeReal(w, radius.value.asReal().? * scale);
            }
            try w.writeAll(");");
            try patches.append(allocator, .{ .id = arc.conic, .replacement = record.written() });
        };
    }
}

/// 15 digits hide the rounding of the unit factor, as in 12.000000000000002.
fn writeReal(w: *std.Io.Writer, value: f64) !void {
    var buffer: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    const digits = try std.fmt.bufPrint(&buffer, "{e:.14}", .{value});
    const text = try std.fmt.float.render(&buffer, try std.fmt.parseFloat(f64, digits), .{ .mode = .decimal });
    try w.writeAll(text);
    // A STEP real needs a decimal point.
    if (std.mem.indexOfScalar(u8, text, '.') == null) try w.writeByte('.');
}

test {
    _ = @import("repair_open_rail.zig");
}

const Fixture = struct {
    conic: []const u8 = "IFCCIRCLE(#14,10.)",
    /// Metres by default, where a foot is 0.3048.
    unit: []const u8 = "IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)",
    precision: []const u8 = "1.E-5",
    /// Radius of the arc in metres, as its neighbours state it.
    end: []const u8 = "3.048",
    /// The same for the end on Y, along the first axis of the conic.
    top: ?[]const u8 = null,
    reversed: bool = false,
    two_arcs: bool = false,
    extra: []const u8 = "",
};

/// A quarter disc: out along X, the arc to Y, and home. Or the other way round.
fn quarter(comptime f: Fixture) []const u8 {
    const ahead = if (f.reversed) ".F." else ".T.";
    const back = if (f.reversed) ".T." else ".F.";
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('p',$,$,$,$,$,$,(#5),#2);",
        "#2=IFCUNITASSIGNMENT((#3,#4));",
        "#3=" ++ f.unit ++ ";",
        "#4=IFCCONVERSIONBASEDUNIT(#6,.PLANEANGLEUNIT.,'DEGREE',#7);",
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3," ++ f.precision ++ ",$,$);",
        "#6=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);",
        "#7=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#8);",
        "#8=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#10=IFCCARTESIANPOINT((0.,0.));",
        "#11=IFCCARTESIANPOINT((" ++ f.end ++ ",0.));",
        "#12=IFCCARTESIANPOINT((0.," ++ (f.top orelse f.end) ++ "));",
        "#13=IFCDIRECTION((0.,1.));",
        "#14=IFCAXIS2PLACEMENT2D(#10,#13);",
        "#15=" ++ f.conic ++ ";",
        "#16=IFCTRIMMEDCURVE(#15,(IFCPARAMETERVALUE(270.)),(IFCPARAMETERVALUE(0.)),.T.,.PARAMETER.);",
        "#17=IFCPOLYLINE((#10,#11));",
        "#18=IFCPOLYLINE((#10,#12));",
        "#20=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.," ++ ahead ++ ",#17);",
        "#21=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.," ++ ahead ++ ",#16);",
        "#22=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.," ++ back ++ ",#18);",
        "#23=IFCCOMPOSITECURVE((" ++ (if (f.two_arcs) "#20,#21,#26,#28" else if (f.reversed) "#22,#21,#20" else "#20,#21,#22") ++ "),.F.);",
        f.extra,
    });
}

fn imperial(comptime metres: []const u8) []const u8 {
    return "#50=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);\n#51=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(" ++ metres ++ "),#52);\n#52=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);";
}

fn expectPatches(source: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var file = try parser.parseBytes(std.testing.allocator, source, "closure");
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    try collect(&file, arena.allocator(), &patches, try @import("repair_patch.zig").references(&file, arena.allocator(), null));
    try std.testing.expectEqual(expected.len, patches.items.len);
    for (expected, patches.items) |text, patch| {
        try std.testing.expectEqual(15, patch.id);
        try std.testing.expectEqualStrings(text, patch.replacement);
    }
}

test "repair-closure converts a radius in feet to the unit of the file" {
    try expectPatches(comptime quarter(.{}), &.{"#15=IFCCIRCLE(#14,3.048);"});
    try expectPatches(comptime quarter(.{ .reversed = true }), &.{"#15=IFCCIRCLE(#14,3.048);"});
}

test "repair-closure converts both semi-axes of an ellipse" {
    try expectPatches(comptime quarter(.{ .conic = "IFCELLIPSE(#14,20.,10.)", .top = "6.096" }), &.{"#15=IFCELLIPSE(#14,6.096,3.048);"});
    // One axis in feet is not the fault this explains.
    try expectPatches(comptime quarter(.{ .conic = "IFCELLIPSE(#14,6.096,10.)", .top = "6.096" }), &.{});
}

test "repair-closure writes a whole radius as a STEP real" {
    try expectPatches(comptime quarter(.{ .unit = "IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.)", .end = "3048." }), &.{"#15=IFCCIRCLE(#14,3048.);"});
    try expectPatches(comptime quarter(.{ .unit = "IFCCONVERSIONBASEDUNIT(#50,.LENGTHUNIT.,'INCH',#51)", .end = "120.", .extra = imperial("0.0254") }), &.{"#15=IFCCIRCLE(#14,120.);"});
}

test "repair-closure changes nothing once the curve is closed" {
    try expectPatches(comptime quarter(.{ .conic = "IFCCIRCLE(#14,3.048)" }), &.{});
}

test "repair-closure leaves a gap that the foot conversion does not explain" {
    try expectPatches(comptime quarter(.{ .conic = "IFCCIRCLE(#14,9.99)" }), &.{});
    try expectPatches(comptime quarter(.{ .conic = "IFCCIRCLE(#14,3.)" }), &.{});
    // A coarse precision does not turn a near miss into a match.
    try expectPatches(comptime quarter(.{ .conic = "IFCCIRCLE(#14,9.99)", .precision = "0.1" }), &.{});
    // Without a declared precision there is no measure of "meets".
    try expectPatches(comptime quarter(.{ .precision = "$" }), &.{});
}

test "repair-closure leaves a file in feet alone" {
    try expectPatches(comptime quarter(.{
        .unit = "IFCCONVERSIONBASEDUNIT(#50,.LENGTHUNIT.,'FOOT',#51)",
        .extra = imperial("0.3048"),
    }), &.{});
}

test "repair-closure keeps an arc that anything else uses" {
    inline for (.{ "#15", "#16", "#21" }) |shared|
        try expectPatches(comptime quarter(.{ .extra = "#30=IFCFOO(" ++ shared ++ ");" }), &.{});
}

test "repair-closure leaves every arc alone if only one is shared" {
    try expectPatches(comptime quarter(.{ .two_arcs = true, .extra = "#24=IFCCIRCLE(#14,10.);#25=IFCTRIMMEDCURVE(#24,(IFCPARAMETERVALUE(0.)),(IFCPARAMETERVALUE(90.)),.T.,.PARAMETER.);" ++
        "#26=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#25);#27=IFCCARTESIANPOINT((-3.048,0.));" ++
        "#28=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#29);#29=IFCPOLYLINE((#27,#10));" ++
        "#30=IFCSTYLEDITEM(#24,(),$);" }), &.{});
}
