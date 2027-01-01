//! Opt-in STEP correction for an open swept-disk rail that claims to close.
//! Some exporters end every rail, even a straight bar, with the transition
//! .CONTINUOUS. On the last segment of a composite curve that says the end
//! meets the start. Only .DISCONTINUOUS. leaves a curve open.
//! No segment is missing if the trims of the solid cover exactly the segments
//! that are there, so only the transition changes. No point, segment, trim or
//! sense does, and the swept solid stays the same.
const std = @import("std");
const diagnostics = @import("diagnostics.zig");
const mapping = @import("mapping.zig");
const parser = @import("../parser/parser.zig");
const swept_disk = @import("swept_disk.zig");
const trimParameter = @import("repair_closure.zig").trimParameter;
const units = @import("../units.zig");
const vec = @import("vec.zig");
const Patch = @import("repair_patch.zig").Patch;
const EntityInstance = parser.EntityInstance.EntityInstance;
const IfcFile = parser.IfcFile;

/// Append one patch for each rail and return their number. A segment that
/// `patches` already changes is left alone. No other pass edits segments.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !usize {
    if (file.record_store != null or file.sources.items.len != file.instanceCount()) return error.InvalidOptions;
    var solids = file.byType("IFCSWEPTDISKSOLID");
    if (solids.count() == 0) return 0;
    var changed: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (patches.items) |patch| try changed.put(allocator, patch.id, {});
    const turn: ?f64 = if (units.resolvePlaneAngle(file).factor()) |factor| 2 * std.math.pi / factor else null;
    var scratch = std.heap.ArenaAllocator.init(file.allocator);
    defer scratch.deinit();
    var count: usize = 0;
    while (solids.next()) |solid| {
        const last = openRailEnd(file, solid, turn, incoming) orelse continue;
        if (changed.contains(last.id)) continue;
        _ = scratch.reset(.retain_capacity);
        if (!try onlyClosureIsWrong(file, scratch.allocator(), solid, last.id)) continue;
        try patches.append(allocator, .{ .id = last.id, .replacement = try allocator.print(
            "#{d}=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,{s},#{d});",
            .{ last.id, last.enumAt(1).?, last.refIdAt(2).? },
        ) });
        count += 1;
    }
    return count;
}

/// The last segment of a rail that is open beyond doubt but claims to close.
fn openRailEnd(file: *const IfcFile, solid: EntityInstance, turn: ?f64, incoming: []const u32) ?EntityInstance {
    // byType may include the polygonal subtype.
    if (!solid.isType("IFCSWEPTDISKSOLID") or solid.args.len != 5) return null;
    const radius = solid.args[1].value.asReal() orelse return null;
    if ((solid.args[3].value.asReal() orelse return null) != 0) return null;
    const end = solid.args[4].value.asReal() orelse return null;
    const rail = file.refAt(solid, 0) orelse return null;
    if (!rail.isType("IFCCOMPOSITECURVE") or incoming[file.rowById(rail.id).?] != 1) return null;
    const segments = rail.listAt(0) orelse return null;
    if (segments.len == 0) return null;

    var length: f64 = 0;
    for (segments) |member| {
        const segment = file.byId(member.value.asRef() orelse return null) orelse return null;
        length += parameterLength(file.refAt(segment, 2) orelse return null, turn) orelse return null;
    }
    // A longer trim would mean that the curve lost a segment.
    if (!(@abs(end - length) <= 1e-9 * length)) return null;

    const first = file.byId(segments[0].value.asRef().?).?;
    const last = file.byId(segments[segments.len - 1].value.asRef().?).?;
    if (!last.isType("IFCCOMPOSITECURVESEGMENT") or last.args.len != 3 or incoming[file.rowById(last.id).?] != 1) return null;
    // The other transitions also promise a tangent at the closure.
    if (!std.ascii.eqlIgnoreCase(last.enumAt(0) orelse return null, ".CONTINUOUS.")) return null;
    const start = lineEnd(file, first, false) orelse return null;
    const stop = lineEnd(file, last, true) orelse return null;
    const gap = vec.sub(start.point, stop.point);
    const distance = vec.length(gap);
    // Ends within one diameter can be a ring that just misses its start.
    if (!(distance > 2 * radius) or !std.math.isFinite(distance)) return null;
    // Ends that face each other can be a ring with a piece missing.
    const facing = 0.7 * distance;
    if (vec.dot(stop.direction, gap) > facing and vec.dot(start.direction, gap) > facing) return null;
    return last;
}

/// Parameter length as a swept-disk trim counts it: one for each line, and the
/// angle of an arc in the unit of the file.
fn parameterLength(curve: EntityInstance, turn: ?f64) ?f64 {
    if (curve.isType("IFCPOLYLINE")) {
        const points = curve.listAt(0) orelse return null;
        return if (points.len < 2) null else @floatFromInt(points.len - 1);
    }
    if (!curve.isType("IFCTRIMMEDCURVE")) return null;
    const from = trimParameter(curve, 1) orelse return null;
    const to = trimParameter(curve, 2) orelse return null;
    const sense = curve.enumAt(3) orelse return null;
    const span = @mod(if (std.ascii.eqlIgnoreCase(sense, ".T.")) to - from else from - to, turn orelse return null);
    return if (span > 0) span else null;
}

const End = struct { point: vec.Vec3, direction: vec.Vec3 };

/// The start or end of a straight segment and the unit direction of travel.
fn lineEnd(file: *const IfcFile, segment: EntityInstance, at_end: bool) ?End {
    const curve = file.refAt(segment, 2) orelse return null;
    if (!curve.isType("IFCPOLYLINE")) return null;
    const points = curve.listAt(0) orelse return null;
    if (points.len < 2) return null;
    const sense = segment.enumAt(1) orelse return null;
    const forward = std.ascii.eqlIgnoreCase(sense, ".T.");
    if (!forward and !std.ascii.eqlIgnoreCase(sense, ".F.")) return null;
    const tail = forward == at_end;
    const outer = mapping.strictCurvePoint(file, points[if (tail) points.len - 1 else 0].value) catch return null;
    const inner = mapping.strictCurvePoint(file, points[if (tail) points.len - 2 else 1].value) catch return null;
    const direction = vec.normalize(if (at_end) vec.sub(outer, inner) else vec.sub(inner, outer)) orelse return null;
    return .{ .point = outer, .direction = direction };
}

/// The reader checks every join, tangent and crossing. The closure must be its
/// only complaint, or the transition is not what is wrong with the rail.
fn onlyClosureIsWrong(file: *const IfcFile, scratch: std.mem.Allocator, solid: EntityInstance, last: u64) !bool {
    var issues: diagnostics.Issues = .{};
    const built = swept_disk.build(file, scratch, scratch, solid, mapping.Mat4.identity(), null, false, &issues) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    return built != null and issues.cause_count == 1 and issues.overflow_bits == 0 and
        issues.cause_details[0] == .invalid_composite_closure and issues.cause_ids[0] == last;
}

const testing = std.testing;

const Fixture = struct {
    solid: []const u8 = "IFCSWEPTDISKSOLID(#40,0.01,$,0.,183.)",
    transition: []const u8 = ".CONTINUOUS.",
    first: []const u8 = "IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#20)",
    last: []const u8 = ".T.,#24",
    /// End of the second leg, which starts at (0.9, 0, 0).
    end: []const u8 = "0.9,1.,0.",
    line: []const u8 = "IFCPOLYLINE((#15,#16))",
    rail: []const u8 = "IFCCOMPOSITECURVE((#30,#31,#32,#33,#34),.F.)",
    extra: []const u8 = "",
};

/// A U-bar: down one leg, a bend, along the back, a bend, and up the other leg.
fn bar(comptime f: Fixture) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC2X3", &.{
        "#1=IFCPROJECT('p',$,$,$,$,$,$,(#5),#2);",
        "#2=IFCUNITASSIGNMENT((#3,#4));",
        "#3=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#4=IFCCONVERSIONBASEDUNIT(#6,.PLANEANGLEUNIT.,'DEGREE',#7);",
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,$,$);",
        "#6=IFCDIMENSIONALEXPONENTS(0,0,0,0,0,0,0);",
        "#7=IFCMEASUREWITHUNIT(IFCPLANEANGLEMEASURE(0.017453292519943295),#8);",
        "#8=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);",
        "#11=IFCCARTESIANPOINT((0.,1.,0.));",
        "#12=IFCCARTESIANPOINT((0.,0.,0.));",
        "#13=IFCCARTESIANPOINT((0.1,-0.1,0.));",
        "#14=IFCCARTESIANPOINT((0.8,-0.1,0.));",
        "#15=IFCCARTESIANPOINT((0.9,0.,0.));",
        "#16=IFCCARTESIANPOINT((" ++ f.end ++ "));",
        "#17=IFCCARTESIANPOINT((0.1,0.,0.));",
        "#18=IFCCARTESIANPOINT((0.8,0.,0.));",
        "#20=IFCPOLYLINE((#11,#12));",
        "#21=IFCTRIMMEDCURVE(#26,(IFCPARAMETERVALUE(180.)),(IFCPARAMETERVALUE(270.)),.T.,.PARAMETER.);",
        "#22=IFCPOLYLINE((#13,#14));",
        "#23=IFCTRIMMEDCURVE(#27,(IFCPARAMETERVALUE(270.)),(IFCPARAMETERVALUE(360.)),.T.,.PARAMETER.);",
        "#24=" ++ f.line ++ ";",
        "#26=IFCCIRCLE(#28,0.1);",
        "#27=IFCCIRCLE(#29,0.1);",
        "#28=IFCAXIS2PLACEMENT3D(#17,$,$);",
        "#29=IFCAXIS2PLACEMENT3D(#18,$,$);",
        "#30=" ++ f.first ++ ";",
        "#31=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#21);",
        "#32=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#22);",
        "#33=IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.T.,#23);",
        "#34=IFCCOMPOSITECURVESEGMENT(" ++ f.transition ++ "," ++ f.last ++ ");",
        "#40=" ++ f.rail ++ ";",
        "#41=" ++ f.solid ++ ";",
        f.extra,
    });
}

/// A rail of only the last segment, drawn through `points`.
fn lineOnly(comptime points: []const u8, comptime end: []const u8, comptime extra: []const u8) []const u8 {
    return bar(.{
        .rail = "IFCCOMPOSITECURVE((#34),.F.)",
        .line = "IFCPOLYLINE((" ++ points ++ "))",
        .solid = "IFCSWEPTDISKSOLID(#40,0.01,$,0.," ++ end ++ ")",
        .extra = extra,
    });
}

fn expectPatch(source: []const u8, expected: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(testing.allocator, source, "rail");
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    const count = try collect(&file, a, &patches, try @import("repair_patch.zig").references(&file, a, null));
    try testing.expectEqual(@as(usize, if (expected == null) 0 else 1), count);
    try testing.expectEqual(count, patches.items.len);
    if (expected) |text| {
        try testing.expectEqual(34, patches.items[0].id);
        try testing.expectEqualStrings(text, patches.items[0].replacement);
    }
}

const opened = "#34=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.T.,#24);";

test "repair-open-rail opens a bent and a straight bar" {
    try expectPatch(comptime bar(.{}), opened);
    try expectPatch(comptime lineOnly("#15,#16", "1.", ""), opened);
    try expectPatch(comptime bar(.{ .last = ".F.,#24", .line = "IFCPOLYLINE((#16,#15))" }), "#34=IFCCOMPOSITECURVESEGMENT(.DISCONTINUOUS.,.F.,#24);");
}

test "repair-open-rail keeps the solid and needs no second pass" {
    const before = comptime bar(.{});
    const after = comptime bar(.{ .transition = ".DISCONTINUOUS." });
    try expectPatch(after, null);
    var meshes: [2]swept_disk.Result = undefined;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ before, after }, &meshes, [_]u8{ 1, 0 }) |source, *mesh, complaints| {
        var file = try parser.parseBytes(testing.allocator, source, "rail");
        defer file.deinit();
        var issues: diagnostics.Issues = .{};
        mesh.* = (try swept_disk.build(&file, arena.allocator(), arena.allocator(), file.byId(41).?, mapping.Mat4.identity(), null, false, &issues)).?;
        try testing.expectEqual(complaints, issues.cause_count);
    }
    try testing.expectEqualDeep(meshes[0].mesh, meshes[1].mesh);
}

test "repair-open-rail needs trims that cover exactly the segments" {
    // One more line, a part of the rail, and no statement at all.
    inline for (.{ "0.,184.", "0.,182.", "1.,183.", "$,183.", "0.,$" }) |trims|
        try expectPatch(comptime bar(.{ .solid = "IFCSWEPTDISKSOLID(#40,0.01,$," ++ trims ++ ")" }), null);
}

test "repair-open-rail leaves a ring that nearly closes" {
    // Three sides of a square, then back to 1.5 cm from the start.
    const corners = "#51=IFCCARTESIANPOINT((0.,0.,5.));#52=IFCCARTESIANPOINT((1.,0.,5.));#53=IFCCARTESIANPOINT((1.,1.,5.));#54=IFCCARTESIANPOINT((0.,1.,5.));";
    try expectPatch(comptime lineOnly("#51,#52,#53,#54,#55", "4.", corners ++ "#55=IFCCARTESIANPOINT((0.,0.015,5.));"), null);
    // The ends face each other across a gap in one side.
    try expectPatch(comptime lineOnly("#56,#52,#53,#54,#51,#55", "5.", corners ++ "#56=IFCCARTESIANPOINT((0.6,0.,5.));#55=IFCCARTESIANPOINT((0.3,0.,5.));"), null);
}

test "repair-open-rail leaves a rail with any other fault" {
    // The first leg runs backwards, away from the bend.
    try expectPatch(comptime bar(.{ .first = "IFCCOMPOSITECURVESEGMENT(.CONTINUOUS.,.F.,#20)" }), null);
    // A gap before the last leg, a declared crossing, and a stronger claim.
    try expectPatch(comptime bar(.{ .line = "IFCPOLYLINE((#18,#16))" }), null);
    try expectPatch(comptime bar(.{ .rail = "IFCCOMPOSITECURVE((#30,#31,#32,#33,#34),.T.)" }), null);
    try expectPatch(comptime bar(.{ .transition = ".CONTSAMEGRADIENT." }), null);
}

test "repair-open-rail leaves shared and already changed records" {
    inline for (.{ "#34", "#40" }) |shared|
        try expectPatch(comptime bar(.{ .extra = "#60=IFCFOO(" ++ shared ++ ");" }), null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(testing.allocator, comptime bar(.{}), "rail");
    defer file.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    try patches.append(a, .{ .id = 34, .replacement = "" });
    try testing.expectEqual(0, try collect(&file, a, &patches, try @import("repair_patch.zig").references(&file, a, null)));
}
