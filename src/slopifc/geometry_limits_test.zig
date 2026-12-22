//! An engine limit must not cost a model the elements that have nothing to do
//! with it.
const std = @import("std");
const native = @import("native_geometry.zig");
const prepared = @import("geom/prepared_geometry.zig");
const diagnostics = @import("geom/diagnostics.zig");
const batches = @import("geometry_batches.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;

const testing = std.testing;
const gpa = testing.allocator;
const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_coordinate_to_origin |
    prepared.prepare_flag_subtract_openings | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

const header =
    \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
    \\#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);#3=IFCDIRECTION((0.,0.,1.));
    \\#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
    \\#6=IFCUNITASSIGNMENT((#5));#7=IFCPROJECT('p',$,$,$,$,$,$,(#4),#6);
    \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,5.,0.2);#11=IFCEXTRUDEDAREASOLID(#10,#2,#3,3.);
    \\#12=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#11));#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
    \\
;

/// A model as text. Its walls share the body `#13`.
const Model = struct {
    out: std.Io.Writer.Allocating,

    fn init() !Model {
        var model: Model = .{ .out = .init(gpa) };
        errdefer model.out.deinit();
        try model.out.writer.writeAll(header);
        return model;
    }

    fn deinit(self: *Model) void {
        self.out.deinit();
    }

    fn add(self: *Model, comptime format: []const u8, values: anytype) !void {
        try self.out.writer.print(format, values);
    }

    /// `count` turned walls in a square of 200 m around a place given in km.
    fn walls(self: *Model, first: usize, count: usize, x: f64, y: f64) !void {
        return self.placed("IFCWALL", first, count, x, y);
    }

    fn placed(self: *Model, comptime kind: []const u8, first: usize, count: usize, x: f64, y: f64) !void {
        for (first..first + count) |i| {
            const n = 100 + 10 * i;
            const angle = @as(f64, @floatFromInt(i)) * 0.7;
            const dx = @as(f64, @floatFromInt(i * 37 % 200)) * 1.0007;
            const dy = @as(f64, @floatFromInt(i * 71 % 200)) * 0.9993;
            try self.add("#{d}=IFCCARTESIANPOINT(({d:.4},{d:.4},0.));#{d}=IFCDIRECTION(({d:.9},{d:.9},0.));", .{ n, x * 1000 + dx, y * 1000 + dy, n + 1, @cos(angle), @sin(angle) });
            try self.add("#{d}=IFCAXIS2PLACEMENT3D(#{d},#3,#{d});#{d}=IFCLOCALPLACEMENT($,#{d});#{d}=" ++ kind ++ "('{d}',$,$,$,$,#{d},#13,$,$);\n", .{ n + 2, n, n + 1, n + 3, n + 2, n + 4, i, n + 3 });
        }
    }

    fn load(self: *Model) !IfcFile {
        try self.out.writer.writeAll("ENDSEC;END-ISO-10303-21;");
        var file = IfcFile.init(gpa, "limits.ifc");
        errdefer file.deinit();
        try file.loadFromBytes(self.out.written());
        return file;
    }
};

const Outcome = struct { emitted: u64, left_out: u64, origin: [3]f64 };

/// One result for every thread count, with the reasons in `report`.
fn prepare(file: *IfcFile, report: *diagnostics.Report) !Outcome {
    return prepareScopes(file, report, flags);
}

fn prepareScopes(file: *IfcFile, report: *diagnostics.Report, scopes: u32) !Outcome {
    var first: ?Outcome = null;
    for ([_]u32{ 1, 4 }) |workers| {
        report.* = .{ .records = report.records };
        var result = try native.prepare(gpa, file, scopes, .{ .report = report, .execution = .{ .workers = workers } });
        defer result.render_storage.deinit(gpa);
        const outcome: Outcome = .{ .emitted = result.products.emitted, .left_out = result.products.left_out, .origin = result.render_storage.model_origin[0..3].* };
        if (first) |expected| try testing.expectEqual(expected, outcome) else first = outcome;
    }
    return first.?;
}

test "a stray product does not cost the others their place" {
    for ([_]f64{ 20, 100, 5000 }) |far| for ([_]bool{ false, true }) |stray_first| {
        var model = try Model.init();
        defer model.deinit();
        try model.walls(0, if (stray_first) 1 else 80, if (stray_first) 0 else far, if (stray_first) 0 else far / 2);
        try model.walls(if (stray_first) 1 else 80, if (stray_first) 80 else 1, if (stray_first) far else 0, if (stray_first) far / 2 else 0);
        var file = try model.load();
        defer file.deinit();
        var records: [4]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .records = &records };
        const outcome = try prepare(&file, &report);
        try testing.expect(outcome.emitted >= 80);
        try testing.expect(@abs(outcome.origin[0] - far * 1000) < 200);
        if (outcome.left_out != 0) {
            try testing.expectEqual(1, report.stored_count);
            try testing.expectEqual(.render_precision, records[0].detail);
            try testing.expectEqual(@as(u64, if (stray_first) 104 else 904), records[0].product_id);
        }

        // Each batch has its own origin, so a batch without the stray never moves it.
        const it = try batches.Iterator.create(gpa, &file, flags, null, .{ .target_bytes = 16 << 10 }, null, &.{});
        defer it.destroy();
        while (try it.next()) |batch| batch.destroy();
        try testing.expect(it.products.emitted >= 80);
    };
}

test "the midpoint stays while it keeps as many products as any other origin" {
    // Two products 100 km apart, both on coordinates that binary32 stores.
    var model = try Model.init();
    defer model.deinit();
    for ([_]usize{ 0, 100000 }, 0..) |x, i| {
        const n = 100 + 10 * i;
        try model.add("#{d}=IFCCARTESIANPOINT(({d}.,0.,0.));#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);#{d}=IFCLOCALPLACEMENT($,#{d});#{d}=IFCWALL('{d}',$,$,$,$,#{d},#13,$,$);\n", .{ n, x, n + 1, n, n + 2, n + 1, n + 3, i, n + 2 });
    }
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const outcome = try prepare(&file, &report);
    try testing.expectEqual(2, outcome.emitted);
    try testing.expectEqual(50000, outcome.origin[0]);
}

test "distant openings do not move the origin away from the building" {
    var model = try Model.init();
    defer model.deinit();
    try model.walls(0, 10, 0, 0);
    try model.placed("IFCOPENINGELEMENT", 10, 30, 100, 0);
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const both = try prepareScopes(&file, &report, flags | prepared.prepare_flag_scope_void);
    try testing.expectEqual(10, both.emitted);
    try testing.expectEqual(30, both.left_out);
    try testing.expectEqual((try prepare(&file, &report)).origin, both.origin);
    // Openings alone have an origin of their own.
    const openings = try prepareScopes(&file, &report, flags & ~prepared.prepare_flag_scope_building | prepared.prepare_flag_scope_void);
    try testing.expectEqual(30, openings.emitted);
}

test "the fullest part of a scattered model keeps its place" {
    // No median of these three sites lies near any product.
    var model = try Model.init();
    defer model.deinit();
    try model.walls(0, 30, 0, 100);
    try model.walls(30, 40, 100, 0);
    try model.walls(70, 30, 0, 0);
    var file = try model.load();
    defer file.deinit();
    var report: diagnostics.Report = .{};
    const outcome = try prepare(&file, &report);
    try testing.expectEqual(40, outcome.emitted);
    try testing.expectEqual(60, outcome.left_out);
    try testing.expect(@abs(outcome.origin[0] - 100000) < 200 and @abs(outcome.origin[1]) < 200);
}
