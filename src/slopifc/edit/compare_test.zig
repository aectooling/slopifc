//! Compare engine smoke and the native golden v1 wire output. Platform-neutral:
//! also compiled for wasm32-wasi.
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const compare = @import("compare.zig");
const Model = @import("pin_test.zig").Model;
const a = t.allocator;

pub const Fixture = struct {
    /// GUID of fixture root `n` (22 valid characters).
    pub fn guid(buffer: *[22]u8, n: u32) []const u8 {
        _ = std.fmt.bufPrint(buffer, "0Cmp{d:0>18}", .{n}) catch unreachable;
        return buffer;
    }

    pub const Options = struct {
        unit: []const u8 = "$,.METRE.",
        walls: u32 = 3,
        /// Offset added to every Express ID (pure renumbering).
        shift: u64 = 0,
        wall_name: ?[]const u8 = null,
        fire_rating: []const u8 = "EI60",
        xdim: []const u8 = "4.",
        wall1_x: []const u8 = "1.",
        wall1_parent: u64 = 41,
        wall1_type: []const u8 = "IFCWALL",
        reverse_containment: bool = false,
        containment_guid: u32 = 50,
        drop_wall3: bool = false,
        extra_wall: bool = false,
        owner_time: []const u8 = "1700000000",
        timestamp: []const u8 = "2026-11-23T00:00:00",
        property_unit: []const u8 = "$",
        implicit_length: []const u8 = "0.3",
        contained_walls: []const u32 = &.{ 1, 2, 3 },
        /// Wall 1's material (an anonymous membership target), or none.
        material: ?[]const u8 = null,
        extra_records: []const u8 = "",
    };

    pub fn source(allocator: std.mem.Allocator, o: Options) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.print("ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('ViewDefinition [DesignTransferView]'),'2;1');\nFILE_NAME('cmp.ifc','{s}',(''),(''),'','','');\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n", .{o.timestamp});
        const s = o.shift;
        var g: [22]u8 = undefined;
        try w.print("#{d}=IFCPROJECT('{s}',#{d},'P',$,$,$,$,(#{d}),#{d});\n", .{ 1 + s, guid(&g, 1), 2 + s, 20 + s, 10 + s });
        try w.print("#{d}=IFCOWNERHISTORY(#{d},#{d},$,.ADDED.,$,$,$,{s});\n", .{ 2 + s, 3 + s, 4 + s, o.owner_time });
        try w.print("#{d}=IFCPERSONANDORGANIZATION(#{d},#{d},$);\n#{d}=IFCAPPLICATION(#{d},'1','cmp','cmp');\n#{d}=IFCPERSON($,'U',$,$,$,$,$,$);\n#{d}=IFCORGANIZATION($,'O',$,$,$);\n", .{ 3 + s, 5 + s, 6 + s, 4 + s, 6 + s, 5 + s, 6 + s });
        try w.print("#{d}=IFCUNITASSIGNMENT((#{d},#{d},#{d}));\n#{d}=IFCSIUNIT(*,.LENGTHUNIT.,{s});\n#{d}=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);\n#{d}=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);\n#{d}=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n", .{ 10 + s, 11 + s, 12 + s, 13 + s, 11 + s, o.unit, 12 + s, 13 + s, 14 + s });
        try w.print("#{d}=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#{d},$);\n#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);\n#{d}=IFCCARTESIANPOINT((0.,0.,0.));\n#{d}=IFCDIRECTION((0.,0.,1.));\n", .{ 20 + s, 21 + s, 21 + s, 22 + s, 22 + s, 23 + s });
        try w.print("#{d}=IFCSITE('{s}',#{d},'Site',$,$,#{d},$,$,.ELEMENT.,$,$,$,$,$);\n#{d}=IFCLOCALPLACEMENT($,#{d});\n", .{ 30 + s, guid(&g, 30), 2 + s, 31 + s, 31 + s, 21 + s });
        try w.print("#{d}=IFCRELAGGREGATES('{s}',#{d},$,$,#{d},(#{d}));\n", .{ 32 + s, guid(&g, 32), 2 + s, 1 + s, 30 + s });
        try w.print("#{d}=IFCBUILDINGSTOREY('{s}',#{d},'L1',$,$,#{d},$,$,.ELEMENT.,0.);\n#{d}=IFCLOCALPLACEMENT(#{d},#{d});\n", .{ 40 + s, guid(&g, 40), 2 + s, 41 + s, 41 + s, 31 + s, 21 + s });
        try w.print("#{d}=IFCRELAGGREGATES('{s}',#{d},$,$,#{d},(#{d}));\n", .{ 42 + s, guid(&g, 42), 2 + s, 30 + s, 40 + s });
        var k: u32 = 1;
        const walls = o.walls + @intFromBool(o.extra_wall);
        while (k <= walls) : (k += 1) {
            if (k == 3 and o.drop_wall3) continue;
            const b: u64 = 100 + 10 * @as(u64, k) + s;
            const name = if (k == 1 and o.wall_name != null) o.wall_name.? else try std.fmt.allocPrint(allocator, "Wall {d}", .{k});
            defer if (!(k == 1 and o.wall_name != null)) allocator.free(name);
            const type_name = if (k == 1) o.wall1_type else "IFCWALL";
            if (k == 1) try w.print("#{d}=IFCCARTESIANPOINT(({s},0.,0.));\n", .{ b + 4, o.wall1_x }) else try w.print("#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));\n", .{ b + 4, k });
            try w.print("#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);\n#{d}=IFCLOCALPLACEMENT(#{d},#{d});\n", .{ b + 3, b + 4, b + 1, if (k == 1) o.wall1_parent + s else 41 + s, b + 3 });
            try w.print("#{d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{s},0.3);\n#{d}=IFCEXTRUDEDAREASOLID(#{d},#{d},#{d},3.);\n", .{ b + 7, if (k == 1) o.xdim else "4.", b + 6, b + 7, 21 + s, 23 + s });
            try w.print("#{d}=IFCSHAPEREPRESENTATION(#{d},'Body','SweptSolid',(#{d}));\n#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ b + 5, 20 + s, b + 6, b + 2, b + 5 });
            try w.print("#{d}={s}('{s}',#{d},'{s}',$,$,#{d},#{d},$,$);\n", .{ b, type_name, guid(&g, 100 + 10 * k), 2 + s, name, b + 1, b + 2 });
        }
        try w.print("#{d}=IFCRELCONTAINEDINSPATIALSTRUCTURE('{s}',#{d},$,$,(", .{ 50 + s, guid(&g, o.containment_guid), 2 + s });
        var first = true;
        const order = o.contained_walls;
        var index: usize = 0;
        while (index < order.len) : (index += 1) {
            const wall = if (o.reverse_containment) order[order.len - 1 - index] else order[index];
            if (wall == 3 and o.drop_wall3) continue;
            try w.print("{s}#{d}", .{ if (first) "" else ",", 100 + 10 * @as(u64, wall) + s });
            first = false;
        }
        try w.print("),#{d});\n", .{40 + s});
        try w.print("#{d}=IFCPROPERTYSET('{s}',#{d},'Pset_WallCommon',$,(#{d},#{d}));\n", .{ 60 + s, guid(&g, 60), 2 + s, 61 + s, 62 + s });
        try w.print("#{d}=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('{s}'),$);\n#{d}=IFCPROPERTYSINGLEVALUE('Width',$,IFCLENGTHMEASURE({s}),{s});\n", .{ 61 + s, o.fire_rating, 62 + s, o.implicit_length, o.property_unit });
        try w.print("#{d}=IFCRELDEFINESBYPROPERTIES('{s}',#{d},$,$,(#{d},#{d}),#{d});\n", .{ 63 + s, guid(&g, 63), 2 + s, 110 + s, 120 + s, 60 + s });
        if (o.material) |m| try w.print("#{d}=IFCMATERIAL('{s}',$,$);\n#{d}=IFCRELASSOCIATESMATERIAL('{s}',#{d},$,$,(#{d}),#{d});\n", .{ 70 + s, m, 72 + s, guid(&g, 72), 2 + s, 110 + s, 70 + s });
        try w.writeAll(o.extra_records);
        try w.writeAll("ENDSEC;\nEND-ISO-10303-21;\n");
        return out.toOwnedSlice();
    }
};

/// Two pinned views and their borrows for one comparison.
pub const Pair = struct {
    snapshots: [2]*pin.Snapshot,
    borrows: [2]pin.Borrow,

    pub fn init(left: *Model, right: *Model) !Pair {
        var self: Pair = undefined;
        self.snapshots = .{ try left.acquire(), try right.acquire() };
        self.borrows = .{ try pin.Borrow.begin(self.snapshots[0]), try pin.Borrow.begin(self.snapshots[1]) };
        return self;
    }
    pub fn initSnapshots(left: *pin.Snapshot, right: *pin.Snapshot) !Pair {
        var self: Pair = undefined;
        left.retain();
        right.retain();
        self.snapshots = .{ left, right };
        self.borrows = .{ try pin.Borrow.begin(left), try pin.Borrow.begin(right) };
        return self;
    }
    pub fn run(self: *Pair, request: compare.Request) !*compare.Result {
        return compare.compare(a, .{ .borrow = &self.borrows[0] }, .{ .borrow = &self.borrows[1] }, request);
    }
    pub fn runWithCensus(self: *Pair, request: compare.Request) !*compare.Result {
        const Cache = struct {
            census: ?compare.engine.Census = null,

            fn get(context: *anyopaque, borrow: *const pin.Borrow, table: *const compare.evidence.TypeTable, control: @import("compare/control.zig").Control, abort: ?compare.engine.AbortEndpoints) !*const compare.engine.Census {
                const cache: *@This() = @ptrCast(@alignCast(context));
                if (cache.census == null) cache.census = try compare.engine.buildCensus(a, borrow, table, control, abort);
                return &cache.census.?;
            }
        };
        var cache: Cache = .{};
        defer if (cache.census) |*census| census.deinit(a);
        return compare.compare(a, .{ .borrow = &self.borrows[0], .census = .{ .context = &cache, .get = Cache.get } }, .{ .borrow = &self.borrows[1] }, request);
    }
    pub fn deinit(self: *Pair) void {
        for (&self.borrows) |*b| b.end();
        for (self.snapshots) |s| s.releaseLocked();
    }
};

pub fn openModel(bytes: []const u8, identity: u64) !*Model {
    return Model.open(a, bytes, identity);
}

/// Compare two sources opened in independent owners.
pub fn compareSources(left: []const u8, right: []const u8, request: compare.Request) !*compare.Result {
    const l = try openModel(left, 1);
    defer l.deinit();
    const r = try openModel(right, 2);
    defer r.deinit();
    var pair = try Pair.init(l, r);
    defer pair.deinit();
    return pair.run(request);
}

/// The deterministic content: summary without endpoint identity and every
/// page of entries and products at `rows` per page, cursors stripped.
pub fn content(allocator: std.mem.Allocator, result: *const compare.Result, rows: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try result.writeSummary(&out.writer, true);
    for ([_]compare.Result.PageKind{ .entries, .products }) |kind| {
        var cursor: ?[]u8 = null;
        defer if (cursor) |c| allocator.free(c);
        while (true) {
            var page: std.Io.Writer.Allocating = .init(allocator);
            defer page.deinit();
            try result.page(&page.writer, kind, .{}, rows, cursor);
            const bytes = page.written();
            const at = std.mem.lastIndexOf(u8, bytes, ",\"next\":").?;
            try out.writer.writeByte('\n');
            try out.writer.writeAll(bytes[0..at]);
            if (cursor) |c| allocator.free(c);
            cursor = null;
            const rest = bytes[at + ",\"next\":".len ..];
            if (std.mem.startsWith(u8, rest, "null")) break;
            cursor = try allocator.dupe(u8, rest[1..std.mem.indexOfScalarPos(u8, rest, 1, '"').?]);
        }
    }
    return out.toOwnedSlice();
}

pub fn summary(allocator: std.mem.Allocator, result: *const compare.Result) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try result.writeSummary(&out.writer, false);
    return out.toOwnedSlice();
}

fn fixture(o: Fixture.Options) ![]u8 {
    return Fixture.source(a, o);
}

test "compare: identical and renumbered files have no changes" {
    const before = try fixture(.{});
    defer a.free(before);
    const same = try compareSources(before, before, .{});
    defer same.destroy();
    try t.expectEqual(@as(usize, 0), same.entryCount());
    try t.expectEqual(@as(usize, 0), same.products.items.len);
    try t.expectEqual(compare.result.Status.complete, same.status);
    try t.expectEqual(same.counts.roots[0], same.counts.paired);

    // Pure renumbering (every ID shifted, containment SET reversed) and a
    // re-spelled real are comparable and unchanged.
    const renumbered = try fixture(.{ .shift = 1000, .reverse_containment = true, .xdim = "4.00E+0" });
    defer a.free(renumbered);
    const result = try compareSources(before, renumbered, .{});
    defer result.destroy();
    try t.expectEqual(@as(usize, 0), result.entryCount());
    try t.expectEqual(@as(usize, 0), result.products.items.len);
    // Identical content bytes, whatever the Express IDs.
    const x = try content(a, same, 50);
    defer a.free(x);
    const y = try content(a, result, 50);
    defer a.free(y);
    try t.expectEqualStrings(x, y);
}

/// Native golden v1: the content bytes (summary without endpoint identity,
/// then every entry and product page at two rows per page) of a fixed pair.
/// The C3 bindings, the C1b worker and the CLI must reproduce this file.
pub const golden_v1 = @embedFile("compare/golden/v1-walls.json");

pub fn goldenPair(allocator: std.mem.Allocator) ![2][]u8 {
    const before = try Fixture.source(allocator, .{ .material = "Concrete" });
    errdefer allocator.free(before);
    const after = try Fixture.source(allocator, .{ .shift = 1000, .wall_name = "Renamed", .fire_rating = "EI90", .xdim = "4.5", .wall1_x = "1.25", .contained_walls = &.{ 1, 2 }, .extra_wall = true, .material = "Brick" });
    return .{ before, after };
}

test "compare: native golden v1" {
    const pair = try goldenPair(a);
    defer for (pair) |bytes| a.free(bytes);
    const result = try compareSources(pair[0], pair[1], .{});
    defer result.destroy();
    const text = try content(a, result, 2);
    defer a.free(text);
    try t.expectEqualStrings(golden_v1, text);
    // The committed sources the C1b worker test replays.
    try t.expectEqualStrings(@embedFile("compare/golden/v1-walls-before.ifc.txt"), pair[0]);
    try t.expectEqualStrings(@embedFile("compare/golden/v1-walls-after.ifc.txt"), pair[1]);
    // The same content through edited views over one base, fast and full.
    const model = try Model.open(a, pair[0], 61);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    const other = try Model.open(a, pair[1], 62);
    defer other.deinit();
    var swapped = try Pair.init(other, model);
    defer swapped.deinit();
    const reverse = try swapped.run(.{});
    defer reverse.destroy();
    // Swapping the inputs swaps additions and removals.
    try t.expectEqual(result.counts.added, reverse.counts.removed);
    try t.expectEqual(result.counts.removed, reverse.counts.added);
    try t.expectEqual(result.products.items.len, reverse.products.items.len);
}

test "compare: a changed reference reports the nested attribute and its source" {
    const action = "#90=IFCSTRUCTURALPOINTACTION('0Cmp000000000000000090',$,'Crane',$,$,$,$,#91,.GLOBAL_COORDS.,.F.);\n";
    const before = try fixture(.{ .extra_records = action ++ "#91=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-10.,$,$,$);\n" });
    defer a.free(before);
    const after = try fixture(.{ .extra_records = action ++ "#91=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-25.,$,$,$);\n" });
    defer a.free(after);
    const result = try compareSources(before, after, .{});
    defer result.destroy();
    try t.expectEqual(1, result.entries.items.len);
    const entry = result.entries.items[0];
    try t.expectEqualStrings("AppliedLoad", entry.attribute.?.name);
    try t.expectEqual(2, entry.path.len);
    try t.expectEqual(3, entry.path[1].attribute);
    try t.expectEqual(91, entry.source.?.from);
    try t.expectEqual(3, entry.source.?.attribute);
    try t.expectEqualStrings("-10.", entry.before.?.step);
    try t.expectEqualStrings("-25.", entry.after.?.step);
}
