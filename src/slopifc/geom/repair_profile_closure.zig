//! Opt-in STEP correction for a profile outline that is closed more than once.
//! Some exporters append the first point to a polyline that already ends there.
//! The extra segment has no length, but an oblique extrusion of the outline is
//! rejected. Only exact copies of the first point are dropped, and only when
//! the corners that remain form a simple polygon. No coordinate changes, and
//! the closing reference is the first point itself, not a copy of it.
//! Tapered and lofted sweeps match profiles corner by corner, so every use of
//! the profile must be a plain extrusion.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const profile_rings = @import("../edit/profile_rings.zig");
const units = @import("../units.zig");
const Patch = @import("repair_patch.zig").Patch;
const IfcFile = parser.IfcFile;
const Point = profile_rings.Point;

/// Append one patch for each outline and return their number. Run this after
/// the other passes: an outline that `patches` already changes is left alone.
pub fn collect(file: *const IfcFile, allocator: std.mem.Allocator, patches: *std.ArrayList(Patch), incoming: []const u32) !usize {
    var profiles = file.byType("IFCARBITRARYCLOSEDPROFILEDEF");
    if (profiles.count() == 0) return 0;
    const metres = units.resolveLengthStrict(file) orelse return 0;
    var changed: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (patches.items) |patch| try changed.put(allocator, patch.id, {});
    var extrusions: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    var solids = file.byType("IFCEXTRUDEDAREASOLID");
    while (solids.next()) |solid| {
        // byType may include the tapered subtype.
        if (!solid.isType("IFCEXTRUDEDAREASOLID") or solid.args.len != 4) continue;
        const entry = try extrusions.getOrPutValue(allocator, solid.refIdAt(0) orelse continue, 0);
        entry.value_ptr.* += 1;
    }
    var count: usize = 0;
    while (profiles.next()) |profile| {
        // byType may include the subtype with voids.
        if (!profile.isType("IFCARBITRARYCLOSEDPROFILEDEF") or profile.args.len != 3) continue;
        if (!std.ascii.eqlIgnoreCase(profile.enumAt(0) orelse continue, ".AREA.")) continue;
        if (extrusions.get(profile.id) != incoming[file.rowById(profile.id).?]) continue;
        const curve = file.refAt(profile, 2) orelse continue;
        if (!curve.isType("IFCPOLYLINE") or curve.args.len != 1 or incoming[file.rowById(curve.id).?] != 1) continue;
        if (changed.contains(curve.id)) continue;
        const refs = curve.listAt(0) orelse continue;
        const corners = try cornerCount(file, allocator, refs, metres, &changed) orelse continue;
        var record = std.Io.Writer.Allocating.init(allocator);
        try record.writer.print("#{d}=IFCPOLYLINE((", .{curve.id});
        for (refs[0..corners]) |ref| try record.writer.print("#{d},", .{ref.value.asRef().?});
        try record.writer.print("#{d}));", .{refs[0].value.asRef().?});
        try patches.append(allocator, .{ .id = curve.id, .replacement = record.written() });
        count += 1;
    }
    return count;
}

/// Number of corners before the outline first closes, or null to leave it.
fn cornerCount(file: *const IfcFile, allocator: std.mem.Allocator, refs: []const parser.EntityInstance.Argument, metres: f64, changed: *const std.AutoHashMapUnmanaged(u64, void)) !?usize {
    if (refs.len < 5 or refs.len > profile_rings.max_points) return null;
    const first = planarPoint(file, refs[0]) orelse return null;
    // Most outlines stop here, before any allocation.
    for (refs[refs.len - 2 ..]) |ref| if (!same(first, planarPoint(file, ref) orelse return null)) return null;
    const points = try file.allocator.alloc(Point, refs.len);
    defer file.allocator.free(points);
    for (refs, points) |ref, *point| {
        point.* = planarPoint(file, ref) orelse return null;
        if (changed.contains(ref.value.asRef().?)) return null;
    }
    var corners = refs.len - 2;
    while (corners > 0 and same(first, points[corners - 1])) corners -= 1;
    if (corners < 3) return null;
    profile_rings.validate(allocator, &.{points[0..corners]}, metres) catch |err| return switch (err) {
        error.OutOfMemory => err,
        else => null,
    };
    return corners;
}

fn planarPoint(file: *const IfcFile, ref: parser.EntityInstance.Argument) ?Point {
    const point = file.cartesianPointAt(ref.value.asRef() orelse return null) orelse return null;
    if (point.n != 2 or !std.math.isFinite(point.c[0]) or !std.math.isFinite(point.c[1])) return null;
    return point.c[0..2].*;
}

fn same(a: Point, b: Point) bool {
    return a[0] == b[0] and a[1] == b[1];
}

const testing = std.testing;

const Fixture = struct {
    outline: []const u8 = "#1,#2,#3,#4,#5,#1",
    profile: []const u8 = "IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#10)",
    solid: []const u8 = "IFCEXTRUDEDAREASOLID(#11,$,$,4101.22)",
    p3: []const u8 = "5100.,180.",
    p5: []const u8 = "-5100.,-180.",
    extra: []const u8 = "",
};

/// The roof of IfcOpenHouse_IFC4.ifc: #5 repeats #1 under another ID.
fn roof(comptime f: Fixture) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((-5100.,-180.));",
        "#2=IFCCARTESIANPOINT((5100.,-180.));",
        "#3=IFCCARTESIANPOINT((" ++ f.p3 ++ "));",
        "#4=IFCCARTESIANPOINT((-5100.,180.));",
        "#5=IFCCARTESIANPOINT((" ++ f.p5 ++ "));",
        "#10=IFCPOLYLINE((" ++ f.outline ++ "));",
        "#11=" ++ f.profile ++ ";",
        "#12=" ++ f.solid ++ ";",
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
        "#21=IFCUNITASSIGNMENT((#20));",
        "#22=IFCPROJECT('p',$,'P',$,$,$,$,$,#21);",
        f.extra,
    });
}

/// The collected replacement, or null when the outline is left alone.
fn repaired(a: std.mem.Allocator, source: []const u8, patches: *std.ArrayList(Patch)) !?[]const u8 {
    var file = try parser.parseBytes(testing.allocator, source, "closure");
    defer file.deinit();
    const incoming = try @import("repair_patch.zig").references(&file, a, null);
    const before = patches.items.len;
    const count = try collect(&file, a, patches, incoming);
    try testing.expectEqual(count, patches.items.len - before);
    return if (count == 0) null else patches.items[before].replacement;
}

fn expectOutline(source: []const u8, expected: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var patches: std.ArrayList(Patch) = .empty;
    const actual = try repaired(arena.allocator(), source, &patches);
    if (expected) |text| try testing.expectEqualStrings(text, actual orelse return error.TestUnexpectedResult) else try testing.expect(actual == null);
}

test "repair-profile-closure closes an outline once" {
    const once = "#10=IFCPOLYLINE((#1,#2,#3,#4,#1));";
    try expectOutline(comptime roof(.{}), once);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#4,#5,#1,#5,#5" }), once);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#4,#1,#1" }), once);
    // The result needs no second repair, and a single closing copy is valid.
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#4,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#4,#5" }), null);
}

test "repair-profile-closure leaves anything but an exact repeat" {
    // Near the first point, but not on it.
    try expectOutline(comptime roof(.{ .p5 = "-5100.,-179.9999999" }), null);
    // Repeats elsewhere, and an open outline.
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#2,#3,#4,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#2,#3,#4,#5,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#4" }), null);
    // Three coordinates, or a missing point.
    try expectOutline(comptime roof(.{ .p3 = "5100.,180.,0." }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#99,#5,#1" }), null);
}

test "repair-profile-closure needs a simple polygon" {
    try expectOutline(comptime roof(.{ .outline = "#1,#3,#2,#4,#5,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#5,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#3,#2,#5,#1" }), null);
    try expectOutline(comptime roof(.{ .outline = "#1,#2,#1,#3,#4,#5,#1" }), null);
    // All corners on one line.
    try expectOutline(comptime roof(.{ .p3 = "0.,-180.", .outline = "#1,#2,#3,#5,#1" }), null);
}

test "repair-profile-closure needs every use to be a plain extrusion" {
    const once = "#10=IFCPOLYLINE((#1,#2,#3,#4,#1));";
    try expectOutline(comptime roof(.{ .extra = "#13=IFCEXTRUDEDAREASOLID(#11,$,$,1.);" }), once);
    // A tapered sweep matches corners, at either end, alone or beside an extrusion.
    try expectOutline(comptime roof(.{ .solid = "IFCEXTRUDEDAREASOLIDTAPERED(#11,$,$,1.,#14)" }), null);
    try expectOutline(comptime roof(.{ .extra = "#13=IFCEXTRUDEDAREASOLIDTAPERED(#14,$,$,1.,#11);" }), null);
    try expectOutline(comptime roof(.{ .extra = "#13=IFCSECTIONEDSPINE($,(#11,#14),());" }), null);
    try expectOutline(comptime roof(.{ .extra = "#13=IFCDERIVEDPROFILEDEF(.AREA.,$,#11,$,$);" }), null);
    try expectOutline(comptime roof(.{ .solid = "IFCREVOLVEDAREASOLID(#11,$,$,1.)" }), null);
    // No use at all, a curve profile, and a record of the wrong length.
    try expectOutline(comptime roof(.{ .solid = "IFCEXTRUDEDAREASOLID($,$,$,1.)" }), null);
    try expectOutline(comptime roof(.{ .profile = "IFCARBITRARYCLOSEDPROFILEDEF(.CURVE.,$,#10)" }), null);
    try expectOutline(comptime roof(.{ .profile = "IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#10,$)" }), null);
}

test "repair-profile-closure leaves shared, voided and already changed outlines" {
    try expectOutline(comptime roof(.{ .extra = "#30=IFCGEOMETRICSET((#10));" }), null);
    try expectOutline(comptime roof(.{ .profile = "IFCARBITRARYPROFILEDEFWITHVOIDS(.AREA.,$,#10,())" }), null);
    try expectOutline(comptime roof(.{ .profile = "IFCARBITRARYOPENPROFILEDEF(.CURVE.,$,#10)" }), null);
    for ([_]u64{ 3, 10 }) |id| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var patches: std.ArrayList(Patch) = .empty;
        try patches.append(arena.allocator(), .{ .id = id, .replacement = "" });
        try testing.expect(try repaired(arena.allocator(), comptime roof(.{}), &patches) == null);
    }
}
